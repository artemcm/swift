#!/usr/bin/env python3
"""List the SIL interpreter's stop sites, and the test or note that covers each.

A stop site is a place in the interpreter module or its pass that ends a
run with a message of its own:

- a call of `limitation`, `programTrap`, `programAbort` or `undefinedResult`;
- a `MemoryError`, `BuiltinError`, `OperandError` or `DecodeError` made
  with a message, or an `UndefinedOperand` thrown (the decoder's catch
  gives it the text "operand defined outside the function");
- the text of an `.unsupported` op, the message of a `.trap` op, and that
  of a shim's `.fatalError`;
- the `else:` message of a `typeQuery`;
- a diagnostic the pass makes with a message of its own, rather than one
  that reports the engine's stop.

A message kept in a `static let` constant counts as the constant's text.
A site is covered by a test when a test under test/SILOptimizer/interpreter/
has a check line (a directive of one of the FileCheck prefixes its RUN lines
use, other than -NOT) containing the literal fragments of the site's
message, in order; where the message begins or ends with a word, the check
must too, so `trap` is not found in `trapped`. An engine stop's message is
looked for where a stop's message is shown: after `cannot interpret
program: ` or `interpreted program trapped: ` (and after a static
initializer's `static initializer of @<global>: `), or in a stop record's
`message: "` field, and right there if the message begins with its text,
so a word of it in another message or another record field does not count
(a diagnostic of the pass's own has its own text, and is looked for
anywhere in the line). A site no test reaches, or one whose message has no
literal words because it passes on a message made elsewhere, carries a code
note instead, on its line or in the comment lines just above it:

    // stop-coverage: <why no test reaches it>

A note that names a test file (name.sil, name.swift, or name.test) must name
one that exists.

Coverage is by message text: when two sites have the same text, a test of
either covers both, whatever their kinds (a limitation and a trap with the
same words cover each other), so a second site with the text of another
needs its own test to be checked; and a check counts on every host, though
a test that REQUIRES a platform runs only on that one.

Usage, with the root of a swift checkout:
  stop_coverage.py ROOT            one line per site, then the counts
  stop_coverage.py --missing ROOT  only the sites with neither a test nor a note
  stop_coverage.py -v ROOT         also the check line that covers each site

Exit status 1 if a site has neither; changes nothing. stop_coverage.test
runs it on this checkout.
"""
import argparse
import collections
import os
import re
import sys

SWIFT = ""  # the checkout's root, from the command line
MODULE = "SwiftCompilerSources/Sources/SILInterpreter"
PASS = "SwiftCompilerSources/Sources/Optimizer/ModulePasses/SILInterpreterPass.swift"
TESTS = "test/SILOptimizer/interpreter"
DIAGNOSTICS = "include/swift/AST/DiagnosticsSIL.def"

NOTE = re.compile(r"//\s*stop-coverage:\s*(.*\S)")
# Where an engine stop's message starts in a check line; a static
# initializer's stop puts its global before the message.
MESSAGE_START = re.compile(r'cannot interpret program: |interpreted program trapped: |message: "|'
                           r'static initializer of @\S+?: ')
NOTE_TEST = re.compile(r"\b([\w-]+\.(?:sil|swift|test))\b")
UNDEFINED_OPERAND = "operand defined outside the function"


class Site:
    def __init__(self, path, line, kind, tokens):
        self.path = path        # relative to the checkout
        self.line = line        # 1-based
        self.kind = kind
        self.tokens = tokens    # ("text", str) or ("hole", None), in order
        self.tests = []
        self.check = None       # the first check line that covers it
        self.note = None

    @property
    def fragments(self):
        """The literal pieces of the message that a check line must contain."""
        pieces = [text.strip() for kind, text in self.tokens if kind == "text"]
        return [p for p in pieces if re.search(r"[A-Za-z0-9]", p)]

    def pattern(self):
        """A regex that finds the fragments in order in a check line."""
        fragments = self.fragments
        if not fragments:
            return None
        starts = self.tokens[0][0] == "text" and self.tokens[0][1].strip() == fragments[0]
        ends = self.tokens[-1][0] == "text" and self.tokens[-1][1].strip() == fragments[-1]
        body = ".*?".join(re.escape(f) for f in fragments)
        if starts and re.match(r"\w", fragments[0]):
            body = r"\b" + body
        if ends and re.search(r"\w$", fragments[-1]):
            body += r"\b"
        return re.compile(body)

    def found_in(self, check):
        """Whether the check line shows the site's message."""
        pattern = self.pattern()
        if pattern is None:
            return False
        if self.kind == "diagnostic":
            return pattern.search(check) is not None
        fragments = self.fragments
        starts = self.tokens[0][0] == "text" and self.tokens[0][1].strip() == fragments[0]
        for m in MESSAGE_START.finditer(check):
            if (pattern.match(check, m.end()) if starts else pattern.search(check, m.end())):
                return True
        return False

    @property
    def shape(self):
        shown = "".join(text if kind == "text" else "\N{HORIZONTAL ELLIPSIS}" for kind, text in self.tokens)
        return shown or "\N{HORIZONTAL ELLIPSIS}"


# Swift source scanning: enough of the lexer to find calls' arguments and the
# string literals in them, with interpolations, nested literals, and comments.

def scan_string(text, i):
    """Parse the string literal starting at text[i] == '"'.

    Returns (index past the literal, tokens), where each token is
    ("text", literal text) or ("hole", None) for an interpolation.
    """
    assert text[i] == '"'
    if text.startswith('"""', i):
        raise ValueError("multi-line string literals are not supported")
    tokens, buf = [], []
    i += 1
    while i < len(text):
        c = text[i]
        if c == "\\":
            nxt = text[i + 1]
            if nxt == "(":
                if buf:
                    tokens.append(("text", "".join(buf)))
                    buf = []
                i = skip_balanced(text, i + 1)
                tokens.append(("hole", None))
                continue
            buf.append({"n": "\n", "t": "\t", "0": "\0"}.get(nxt, nxt))
            i += 2
            continue
        if c == '"':
            if buf:
                tokens.append(("text", "".join(buf)))
            return i + 1, tokens
        if c == "\n":
            raise ValueError("unterminated string literal")
        buf.append(c)
        i += 1
    raise ValueError("unterminated string literal")


def skip_comment(text, i):
    """The index past the comment that starts at text[i] (a `//` comment ends
    at its line's end; `/* */` comments nest), or i if none starts there."""
    if text.startswith("//", i):
        end = text.find("\n", i)
        return len(text) if end < 0 else end
    if not text.startswith("/*", i):
        return i
    depth, i = 1, i + 2
    while depth:
        if i >= len(text):
            raise ValueError("unterminated comment")
        if text.startswith("/*", i):
            depth, i = depth + 1, i + 2
        elif text.startswith("*/", i):
            depth, i = depth - 1, i + 2
        else:
            i += 1
    return i


def strip_comments(text):
    """The text with each comment outside a string literal made a space."""
    out, i = [], 0
    while i < len(text):
        if text[i] == '"':
            end, _ = scan_string(text, i)
            out.append(text[i:end])
            i = end
            continue
        end = skip_comment(text, i)
        if end != i:
            out.append(" ")
            i = end
            continue
        out.append(text[i])
        i += 1
    return "".join(out)


def skip_balanced(text, i):
    """The index past the bracket that closes the one at text[i]."""
    depth = 0
    while i < len(text):
        c = text[i]
        if c == '"':
            i, _ = scan_string(text, i)
            continue
        end = skip_comment(text, i)
        if end != i:
            i = end
            continue
        if c in "([{":
            depth += 1
        elif c in ")]}":
            depth -= 1
            if depth == 0:
                return i + 1
        i += 1
    raise ValueError("unbalanced brackets")


def split_arguments(args):
    """Split a call's argument text at its top-level commas."""
    parts, start, i, depth = [], 0, 0, 0
    while i < len(args):
        c = args[i]
        if c == '"':
            i, _ = scan_string(args, i)
            continue
        if c in "([{":
            depth += 1
        elif c in ")]}":
            depth -= 1
        elif c == "," and depth == 0:
            parts.append(args[start:i].strip())
            start = i + 1
        i += 1
    parts.append(args[start:].strip())
    return [p for p in parts if p]


def literal_tokens(expr, constants):
    """The tokens of the string literals in an expression, in order; code
    between literals becomes a hole. An expression that names a message
    constant gives the constant's tokens."""
    named = re.fullmatch(r"(?:\w+\.)?(\w+)", expr.strip())
    if named and named.group(1) in constants:
        return constants[named.group(1)]
    tokens, i, last = [], 0, 0
    while i < len(expr):
        if expr[i] == '"':
            if expr[last:i].strip(" +\n"):
                tokens.append(("hole", None))
            i, literal = scan_string(expr, i)
            tokens.extend(literal)
            last = i
            continue
        i += 1
    if expr[last:].strip(" +\n"):
        tokens.append(("hole", None))
    return tokens


def labeled(arguments, label):
    for argument in arguments:
        if argument.startswith(label + ":"):
            return argument[len(label) + 1:].strip()
    return None


def diagnostic_formats():
    """The format strings of the interpreter's diagnostics, by name."""
    with open(os.path.join(SWIFT, DIAGNOSTICS)) as f:
        text = f.read()
    return {name: fmt for name, fmt in
            re.findall(r"(?:ERROR|NOTE|WARNING)\((sil_interpreter_\w+),\s*none,\s*\"((?:[^\"\\]|\\.)*)\"", text)}


def message_constants(texts):
    """The `static let` string constants of the sources, by name."""
    constants = {}
    for text in texts:
        for m in re.finditer(r"\bstatic let (\w+)\s*=\s*(?=\")", text):
            _, tokens = scan_string(text, m.end())
            constants[m.group(1)] = tokens
    return constants


CALL = re.compile(r"(?<![\w.])(?:\w+\.)?(limitation|programTrap|programAbort|undefinedResult)\(|"
                  r"\b(MemoryError|BuiltinError|OperandError|DecodeError)\(|"
                  r"\b(UndefinedOperand)\(\)|"
                  r"\.(unsupported|trap|fatalError)\(|"
                  r"\b(typeQuery)\(|"
                  r"\.(diagnose)\(")


def find_sites(path, text, formats, constants):
    lines = text.split("\n")
    sites = []
    line, counted = 1, 0  # the line of text[counted]; matches come in order
    for m in CALL.finditer(text):
        kind = next(g for g in m.groups() if g)
        start = m.start()
        line += text.count("\n", counted, start)
        counted = start
        before = text[text.rfind("\n", 0, start) + 1:start]
        # A comment, unless the `//` is in a string literal.
        if "//" in re.sub(r'"(?:\\.|[^"\\])*"', '""', before) or re.search(r"\bfunc\s*$", before):
            continue  # a comment, or the function's own declaration
        if kind == "UndefinedOperand":
            sites.append(Site(path, line, kind, [("text", UNDEFINED_OPERAND)]))
            continue
        open_paren = m.end() - 1
        end = skip_balanced(text, open_paren)
        arguments = split_arguments(strip_comments(text[open_paren + 1:end - 1]))
        if kind in ("limitation", "programTrap", "programAbort", "undefinedResult"):
            message = arguments[0] if arguments else ""
        elif kind in ("MemoryError", "BuiltinError", "OperandError", "DecodeError", "typeQuery"):
            message = labeled(arguments, "else" if kind == "typeQuery" else "message")
            if message is None:
                continue  # not made with a message here
        elif kind in ("unsupported", "trap", "fatalError"):
            if not arguments or re.match(r"(let|var)\b", arguments[0]):
                continue  # a pattern, not a stop
            message = arguments[0]
        else:  # diagnose
            if path != PASS or not arguments:
                continue
            name = arguments[0].lstrip(".")
            if name not in ("sil_interpreter_no_main", "sil_interpreter_unsupported", "sil_interpreter_trap"):
                continue  # a note on a stop's frames
            if name == "sil_interpreter_no_main":
                pieces = re.split(r"%\d", formats[name])
                tokens = []
                for k, piece in enumerate(pieces):
                    if k:
                        tokens.append(("hole", None))
                    if piece:
                        tokens.append(("text", piece))
                sites.append(Site(path, line, "diagnostic", tokens))
                continue
            message = arguments[1] if len(arguments) > 1 else ""
            if message == "stop.message":
                continue  # reports the engine's stop, whose site is listed itself
            kind = "diagnostic"
        sites.append(Site(path, line, kind, literal_tokens(message, constants)))
    for site in sites:
        site.note = note_for(lines, site.line)
    return sites


def note_for(lines, line):
    """The stop-coverage note on a site's line or the comment lines above it."""
    m = NOTE.search(lines[line - 1])
    if m:
        return m.group(1)
    k = line - 2
    while k >= 0 and lines[k].strip().startswith("//"):
        m = NOTE.search(lines[k])
        if m:
            return m.group(1)
        k -= 1
    return None


# Tests: the check lines of each test file.

PREFIX_OPTION = re.compile(r"-?-check-prefix(?:es)?[= ]([A-Za-z0-9_,-]+)")
DIRECTIVE = re.compile(r"^\s*(?://|#|;)\s*([A-Z][A-Z0-9_]*(?:-[A-Z][A-Z0-9_]*)*?)"
                       r"(-NEXT|-SAME|-DAG|-LABEL|-EMPTY|-NOT|-COUNT-\d+)?:(.*)$")


def check_lines(path):
    with open(path) as f:
        lines = f.read().split("\n")
    prefixes = set()
    for line in lines:
        if "RUN:" in line and "FileCheck" in line:
            for segment in line.split("FileCheck")[1:]:
                segment = segment.split("|")[0]
                found = PREFIX_OPTION.findall(segment)
                if found:
                    for group in found:
                        prefixes.update(group.split(","))
                else:
                    prefixes.add("CHECK")
    checks = []
    for line in lines:
        m = DIRECTIVE.match(line)
        if not m or m.group(1) not in prefixes or m.group(2) == "-NOT":
            continue
        if m.group(2) == "-SAME" and checks:
            checks[-1] += " " + m.group(3).strip()
        else:
            checks.append(m.group(3).strip())
    return checks


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--missing", action="store_true", help="list only the sites with neither a test nor a note")
    parser.add_argument("-v", action="store_true", help="show the check line that covers each site")
    parser.add_argument("root", help="the root of the swift checkout")
    args = parser.parse_args()
    global SWIFT
    SWIFT = args.root

    formats = diagnostic_formats()
    module = os.path.join(SWIFT, MODULE)
    sources = sorted(os.path.join(MODULE, name) for name in os.listdir(module) if name.endswith(".swift"))
    texts = {}
    for path in sources + [PASS]:
        with open(os.path.join(SWIFT, path)) as f:
            texts[path] = f.read()
    constants = message_constants(texts[path] for path in sources)
    sites = []
    for path in sources + [PASS]:
        sites.extend(find_sites(path, texts[path], formats, constants))
    if len(sites) < 20:
        print(f"stop_coverage: found only {len(sites)} stop sites; has the source layout changed?")
        return 1

    tests_dir = os.path.join(SWIFT, TESTS)
    tests = {}
    for name in sorted(os.listdir(tests_dir)):
        path = os.path.join(tests_dir, name)
        if os.path.isfile(path) and name.endswith((".sil", ".swift", ".test")):
            tests[name] = check_lines(path)

    problems = []
    for site in sites:
        if site.fragments:
            for name, checks in tests.items():
                found = next((c for c in checks if site.found_in(c)), None)
                if found is not None:
                    site.tests.append(name)
                    if site.check is None:
                        site.check = found
        if site.note:
            for named in NOTE_TEST.findall(site.note):
                if named not in tests:
                    problems.append(f"{os.path.basename(site.path)}:{site.line}: the note names {named}, "
                                    f"which is not a test in {TESTS}")

    with_test = [s for s in sites if s.tests]
    with_note = [s for s in sites if not s.tests and s.note]
    neither = [s for s in sites if not s.tests and not s.note]
    for site in sites:
        if args.missing and (site.tests or site.note):
            continue
        if site.tests:
            more = f" (+{len(site.tests) - 1})" if len(site.tests) > 1 else ""
            covered = site.tests[0] + more
        elif site.note:
            covered = "note: " + site.note
        else:
            covered = "NOT COVERED" if site.fragments else "NOT COVERED (no literal words: needs a note)"
        print(f"{os.path.basename(site.path)}:{site.line}  {site.kind}  \"{site.shape}\"  {covered}")
        if args.v and site.check:
            print(f"    {site.check}")
    for problem in problems:
        print(f"- {problem}")
    # How many sites of each kind, so a test can see that none was lost.
    kinds = collections.Counter(site.kind for site in sites)
    print("stop_coverage: kinds: " + ", ".join(f"{kind} {kinds[kind]}" for kind in sorted(kinds)))
    print(f"stop_coverage: {len(sites)} sites: {len(with_test)} with a test, {len(with_note)} with a note, "
          f"{len(neither)} with neither")
    return 1 if neither or problems else 0


if __name__ == "__main__":
    sys.exit(main())
