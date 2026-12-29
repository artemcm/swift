#!/usr/bin/env python3
# inst_trace.py - Keep what an interpreter run executes -*- python -*-
#
# This source file is part of the Swift.org open source project
#
# Copyright (c) 2026 Apple Inc. and the Swift project authors
# Licensed under Apache License v2.0 with Runtime Library Exception
#
# See https://swift.org/LICENSE.txt for license information
# See https://swift.org/CONTRIBUTORS.txt for the list of Swift project authors
"""Run a tool as a test asks, then keep what an interpreter run of it executes.

In a coverage run of the interpreter's tests (lit --param
interp_coverage=DIR), lit.local.cfg puts this script in front of
%target-swift-frontend, %target-sil-opt, %swift_frontend_plain, and %silint:

  inst_trace.py [--max-lines N] [--max-seconds S] DIR TEST -- TOOL ARGS...

TOOL ARGS run first as given, with the test's stdin, stdout, and stderr,
and the script ends as they did (exit status, or the signal that killed
them), so the test sees the run it asked for. Then, if ARGS run the
interpreter (-interpret-sil, sil-opt's -sil-interpreter, or silint), they run
again for the trace: with -interpret-sil-trace=insts in place of the trace
options the test gave, and without the options that write a file (-o's
file is /dev/null; -sil-output-path, -Xllvm -save-sil=, and
-interpret-sil-stop-json= go), with no stdin, and stdout dropped. The
script reads the trace from stderr and writes DIR/<test>-<pid>-<n>.json:

  {"test": TEST, "args": the trace run's ARGS, "status": its exit status,
   "lines": trace lines read, "truncated": whether it was stopped,
   "ran": {"inst:<kind>": n, "builtin:<name>": n, "shim:<SIL name>": n}}

It stops reading after N lines (default 1,000,000) or S seconds (default
60), as in a loop that runs to the step limit, and kills the run: what ran
by then counts. An instruction line gives its kind, and a builtin's name as
the instruction spells it (add_Int64); a line that ends `// stopped` ran
too. A call a shim answers gives the shim's SIL name: the call line shows a
function's declaration name if it has one, so the name comes from the value
of the apply's callee, which the trace prints where the value is made (a
function_ref, a closure of one, a witness, a load, or a block argument).
"""
import argparse
import json
import os
import re
import signal
import subprocess
import sys
import threading
import time

STEP = re.compile(r"#\d+ ")
# Lines of events rather than instructions: each names a function with a
# quote or an @, as no instruction's operand does.
EVENT = re.compile(r"""(?:call|return|throw|yield|unwind|abort|resume) ['@]|out "|bb\d+\(""")
RESULTS = re.compile(r"(%[\w$.]+|\((?:%[\w$.]+(?:, )?)*\)) = ")
KIND = re.compile(r"[a-z_]+")
BUILTIN = re.compile(r'builtin "([^"]+)"')
APPLY = re.compile(r"(?:apply|try_apply|begin_apply)(?: \[[^\]]*\])* (%[\w$.]+)")
ARGUMENT = re.compile(r"(%[\w$.]+) = ")
CALL = re.compile(r"call ('[^']*'|@[^(]*)\(.*\[([^\]]*)\]$")


def function_of(value):
    """The SIL name of the function a traced value calls, or None."""
    value = value.strip()
    while value.startswith("closure of "):
        value = value[len("closure of "):]
    if value.startswith("witness "):
        value = value[len("witness "):]
    m = re.match(r"@([^\s,()\[\]]+)", value)
    return m.group(1) if m else None


def depth_and_event(line):
    """A trace line's call depth and event, or None if it is not one."""
    m = STEP.match(line)
    if not m:
        return None
    rest = line[max(7, m.end()):]
    event = rest.lstrip(" ")
    return (len(rest) - len(event)) // 2, event


class Trace:
    def __init__(self):
        self.ran = {}
        self.values = {}   # depth -> {SSA name: callee's SIL name}
        self.callee = {}   # depth -> the SIL name the last apply calls
        self.last = ("", [])  # the last instruction's text, and its keys

    def count(self, key):
        self.ran[key] = self.ran.get(key, 0) + 1
        self.last[1].append(key)

    def read(self, line):
        parsed = depth_and_event(line.rstrip("\n"))
        if not parsed:
            # An instruction the interpreter does not handle, or does not
            # handle in the form it has, is traced before it runs, and its
            # stop quotes it (`...: `<instruction>``): it did not run.
            text, keys = self.last
            if text and "cannot interpret program: " in line and line.rstrip().endswith("`" + text + "`"):
                for key in keys:
                    self.ran[key] -= 1
                    if not self.ran[key]:
                        del self.ran[key]
                self.last = ("", [])
            return
        depth, event = parsed
        if event.startswith("bb"):
            matches = list(ARGUMENT.finditer(event))
            for i, m in enumerate(matches):
                end = matches[i + 1].start() if i + 1 < len(matches) else len(event)
                name = function_of(event[m.end():end].rstrip(", )"))
                if name:
                    self.values.setdefault(depth, {})[m.group(1)] = name
            return
        if event.startswith("call "):
            m = CALL.match(event)
            if m and "shim" in m.group(2).split(", "):
                printed = m.group(1)
                name = printed[1:] if printed.startswith("@") else self.callee.get(depth)
                self.count("shim:" + (name or "?" + printed))
            # A body's frame starts one deeper.
            self.values.pop(depth + 1, None)
            self.callee.pop(depth + 1, None)
            return
        if EVENT.match(event):
            return
        if event.endswith("  // stopped"):
            event = event[: -len("  // stopped")]
        text, comment, value = event.rpartition("  // ")
        if not comment:
            text, value = event, ""
        results = RESULTS.match(text)
        body = text[results.end():] if results else text
        kind = KIND.match(body)
        if not kind:
            return
        self.last = (text, [])
        self.count("inst:" + kind.group(0))
        if kind.group(0) == "builtin":
            b = BUILTIN.match(body)
            if b:
                self.count("builtin:" + b.group(1))
        apply = APPLY.match(body)
        if apply:
            self.callee[depth] = self.values.get(depth, {}).get(apply.group(1))
        if results and not results.group(1).startswith("("):
            name = function_of(value)
            if name:
                self.values.setdefault(depth, {})[results.group(1)] = name


def interprets(tool, args):
    """Whether TOOL ARGS run the interpreter: swift-frontend -interpret-sil,
    sil-opt -sil-interpreter, or silint, which is swift-frontend
    -interpret-sil."""
    return ("-interpret-sil" in args or "-sil-interpreter" in args or
            "--driver-mode=silint" in args or os.path.basename(tool) == "silint")


def trace_arguments(args):
    """ARGS without the options that would make the trace run write or
    replace the files of the run it repeats (its record, its SIL, its
    output) or trace twice, in each spelling the tools take: swift-frontend's
    `-opt=value` and llvm::cl's `-opt value`, `-opt=value`, `--opt value`,
    and `--opt=value` in sil-opt."""
    out = []
    i = 0
    while i < len(args):
        arg = args[i]
        name, joined, _ = arg.partition("=")
        if name.startswith("--"):
            name = name[1:]
        if name in ("-interpret-sil-trace", "-interpret-sil-trace-function",
                    "-interpret-sil-stop-json", "-sil-output-path"):
            i += 1 if joined else 2
        elif arg == "-Xllvm" and i + 1 < len(args) and args[i + 1].startswith("-save-sil="):
            i += 2
        elif name == "-o":
            out += ["-o", os.devnull]
            i += 1 if joined else 2
        else:
            out.append(arg)
            i += 1
    return out + ["-interpret-sil-trace=insts"]


def keep_trace(directory, test, tool, args, max_lines, max_seconds):
    traced = trace_arguments(args)
    process = subprocess.Popen([tool] + traced, stdin=subprocess.DEVNULL,
                               stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    timer = threading.Timer(max_seconds, process.kill)
    timer.start()
    trace = Trace()
    lines = 0
    truncated = False
    started = time.monotonic()
    for raw in process.stderr:
        lines += 1
        trace.read(raw.decode("utf-8", "replace"))
        if lines >= max_lines or time.monotonic() - started > max_seconds:
            truncated = True
            process.kill()
            break
    process.stderr.close()
    status = process.wait()
    timer.cancel()
    # A killed run's trace stops where it was killed. (Windows has no
    # SIGKILL: its kill ends a process with status 1.)
    killed = getattr(signal, "SIGKILL", None)
    truncated = truncated or (killed is not None and status == -killed)
    os.makedirs(directory, exist_ok=True)
    name = "%s-%d-%d.json" % (os.path.basename(test), os.getpid(), time.monotonic_ns())
    with open(os.path.join(directory, name), "w") as f:
        json.dump({"test": test, "args": traced, "status": status, "lines": lines,
                   "truncated": truncated, "ran": trace.ran}, f, indent=1, sort_keys=True)
        f.write("\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--max-lines", type=int, default=1000000)
    parser.add_argument("--max-seconds", type=float, default=60)
    parser.add_argument("directory")
    parser.add_argument("test")
    parser.add_argument("command", nargs=argparse.REMAINDER)
    options = parser.parse_args()
    command = options.command[1:] if options.command[:1] == ["--"] else options.command
    if not command:
        parser.error("no command")
    status = subprocess.run(command).returncode
    if interprets(command[0], command[1:]):
        sys.stdout.flush()
        # The wrapped run's status stands whatever happens to its trace: a
        # directory that cannot take the trace (unwritable, full, or at a
        # file size limit the run inherits) is reported, and the trace lost.
        try:
            keep_trace(options.directory, options.test, command[0], command[1:],
                       options.max_lines, options.max_seconds)
        except OSError as error:
            sys.stderr.write("inst_trace.py: no trace kept: %s\n" % error)
    if status < 0:
        try:
            signal.signal(-status, signal.SIG_DFL)
        except (OSError, ValueError):
            pass  # SIGKILL and SIGSTOP have no handler to reset
        os.kill(os.getpid(), -status)
    sys.exit(status)


if __name__ == "__main__":
    main()
