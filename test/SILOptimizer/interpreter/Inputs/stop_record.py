# stop_record.py - Run the interpreter with a stop record, and print it -*- python -*-
#
# This source file is part of the Swift.org open source project
#
# Copyright (c) 2026 Apple Inc. and the Swift project authors
# Licensed under Apache License v2.0 with Runtime Library Exception
#
# See https://swift.org/LICENSE.txt for license information
# See https://swift.org/CONTRIBUTORS.txt for the list of Swift project authors

# Runs COMMAND with -interpret-sil-stop-json=RECORD added, passing its stdout
# and stderr through, then prints its exit status on stdout as
# exit_status.py does, and then the record, field by field as
# `name: value` in the record's order (each value as JSON, so null stays
# null; a location's file as its base name). Fails if the record is not one
# JSON object on one line with exactly the record's fields, if COMMAND run
# again without the option gives a different stdout, stderr, or exit
# status, or if the record of a stop does not hold the stop's diagnostic:
# its message, and a line of stderr that starts with its location as
# `file:line:column: ` (LLVM-style diagnostics show that).
#
# With --close-stdin, both runs have their stdin closed, so the first file
# COMMAND opens, such as the record's, takes descriptor 0.
#
# Usage: stop_record.py [--close-stdin] RECORD COMMAND [ARGS...]

import json
import os
import subprocess
import sys

FIELDS = ["kind", "category", "instruction", "builtin", "function",
          "location", "message", "status", "steps"]

arguments = sys.argv[1:]
close_stdin = arguments[0] == "--close-stdin"
if close_stdin:
    arguments = arguments[1:]
record_path, command = arguments[0], arguments[1:]
closing = (lambda: os.close(0)) if close_stdin else None


def run(arguments):
    # Not capture_output, which the Python 3.6 the build accepts lacks.
    return subprocess.run(arguments, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          preexec_fn=closing)


with_record = run(command + ["-interpret-sil-stop-json=" + record_path])
without = run(command)
sys.stdout.buffer.write(with_record.stdout)
sys.stderr.buffer.write(with_record.stderr)
sys.stdout.flush()
sys.stderr.flush()
for what in ("stdout", "stderr", "returncode"):
    if getattr(with_record, what) != getattr(without, what):
        sys.exit(f"stop_record.py: the option changes the {what}")
print(f"exit status: {with_record.returncode}")

with open(record_path) as f:
    text = f.read()
lines = text.split("\n")
if len(lines) != 2 or lines[1] != "":
    sys.exit(f"stop_record.py: the record is not one line: {text!r}")
record = json.loads(lines[0])
if list(record) != FIELDS:
    sys.exit(f"stop_record.py: fields {list(record)}, expected {FIELDS}")
if record["kind"] != "exit":
    stderr = with_record.stderr.decode("utf-8", errors="replace")
    if record["message"] not in stderr:
        sys.exit(f"stop_record.py: no diagnostic holds the message {record['message']!r}")
    location = record["location"]
    if location is not None:
        prefix = f"{location['file']}:{location['line']}:{location['column']}: "
        if not any(line.startswith(prefix) for line in stderr.splitlines()):
            sys.exit(f"stop_record.py: no diagnostic is at {prefix!r}")
for name in FIELDS:
    value = record[name]
    if name == "location" and value is not None:
        value = dict(value, file=os.path.basename(value["file"]))
    print(f"{name}: {json.dumps(value)}")
