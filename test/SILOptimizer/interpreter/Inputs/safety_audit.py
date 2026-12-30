# safety_audit.py - Audit the SIL interpreter's strict safety -*- python -*-
#
# This source file is part of the Swift.org open source project
#
# Copyright (c) 2026 Apple Inc. and the Swift project authors
# Licensed under Apache License v2.0 with Runtime Library Exception
#
# See https://swift.org/LICENSE.txt for license information
# See https://swift.org/CONTRIBUTORS.txt for the list of Swift project authors

# Checks that the SIL interpreter stays strictly safe Swift 6.
#
# The compiler enforces most of it: SwiftCompilerSources/Sources/SILInterpreter
# compiles with -strict-memory-safety in the Swift 6 language mode and with
# -warnings-as-errors. This script checks what the compiler allows:
#
#   1. The sources acknowledge no unsafety and use no escape hatch: no
#      `unsafe` or `@unsafe`, `@unchecked Sendable`, `nonisolated(unsafe)`,
#      `try!`, `as!`, `String(format:)`, unsafe pointers, or `unsafeBitCast`;
#      no `@_silgen_name`, `@_cdecl` or `@_extern`, which bind a symbol
#      to a signature the compiler cannot check, so that a call through one
#      passes strict memory safety unchecked; and no force unwrap (a postfix
#      `!`, or an implicitly unwrapped optional type), which crashes the
#      compiler where a stop would report what the interpreter cannot do.
#      `!=`, `!==`, a prefix `!`, and a `!` in a comment or in a string's
#      text pass (a string's interpolations are code, and are checked), and
#      so do `preconditionFailure` and `fatalError` on states the code rules
#      out.
#   2. They import only the modules below the interpreter, plus SILBridging in
#      Decoder.swift alone, and name no bridging type (`Bridged...`).
#   3. The two builds agree: the SWIFT_FLAGS of the module's CMakeLists.txt
#      and the `silInterpreterSettings` of SwiftCompilerSources/Package.swift
#      give the same compiler flags, and CMake passes every required one.
#      A `-Werror <group>` may instead be in CMake's
#      WARNING_GROUPS_AS_ERRORS_IF_KNOWN, passed only to a compiler that
#      defines the group, and is then left out of Package.swift.
#   4. Every source file of the module is in its CMakeLists.txt's SOURCES:
#      SwiftPM, this audit, and the coverage tools read every file in the
#      directory, so a file CMake leaves out would be checked, and built by
#      SwiftPM, but not compiled into the compiler CMake builds. (A SOURCES
#      entry with no file stops the CMake build by itself.)
#
# Usage: safety_audit.py SWIFT_SOURCE_ROOT
# Prints "safety audit: clean", or each violation, and exits 1.

import pathlib
import re
import sys

root = pathlib.Path(sys.argv[1]) / "SwiftCompilerSources"
module = root / "Sources" / "SILInterpreter"

# The settings RemotePi's packages use, as swiftc flags.
REQUIRED_FLAGS = [
    ("-swift-version", "6"),
    ("-strict-memory-safety",),
    ("-enable-upcoming-feature", "NonisolatedNonsendingByDefault"),
    ("-enable-upcoming-feature", "ExistentialAny"),
    ("-enable-upcoming-feature", "MemberImportVisibility"),
    ("-enable-upcoming-feature", "InternalImportsByDefault"),
    ("-enable-upcoming-feature", "InferIsolatedConformances"),
    ("-default-isolation", "nonisolated"),
    ("-warnings-as-errors",),
    ("-Werror", "OperatorCausesAllocation"),
]

# What `code_only` puts in place of a regex literal, which only it can write
# (it blanks comments), so that a rule reports it.
REGEX = "/*regex*/"

FORBIDDEN = [
    (r"\bunsafe\b", "`unsafe` or `@unsafe`"),
    (r"@unchecked\b", "`@unchecked`"),
    (r"\btry!", "`try!`"),
    (r"\bas!", "`as!`"),
    (r"String\(\s*format:", "`String(format:)`"),
    (r"\bUnsafe\w*Pointer\b", "an unsafe pointer type"),
    (r"\bunsafeBitCast\b", "`unsafeBitCast`"),
    (r"@_silgen_name\b", "`@_silgen_name`"),
    (r"@_cdecl\b", "`@_cdecl`"),
    (r"@_extern\b", "`@_extern`"),
    # SE-0495's spelling of `@_cdecl`, and a claim about a function's effects
    # that the optimizer trusts and the compiler does not check.
    (r"@c\b", "`@c`"),
    (r"@_effects\b", "`@_effects`"),
    # A postfix `!`: after a name, a call, a subscript, a trailing closure, a
    # generic type, a backticked name, or an optional chain.
    (r"[\w)\]}>`?](?<!\btry)(?<!\bas)!(?!=)", "a force unwrap"),
    (r"\bBridged\w*", "a bridging type"),
    (re.escape(REGEX), "a regex literal, which the audit does not read"),
]

ALLOWED_IMPORTS = {"Basic", "AST", "SIL"}
BRIDGING_IMPORTS = {"Decoder.swift": {"SILBridging"}}

violations = []


# Where a bare `/` starts a regex literal rather than dividing: after one of
# these characters or keywords, or at a line's start.
# The parser lexes a `/` as a regex literal where it expects an operand
# (`Lexer::tryLexRegexLiteral`): after an operator, an opening delimiter, a
# separator, the line's start, or a keyword, but not after a name, a
# literal, or a closing delimiter, where it divides. The keywords are those
# of `include/swift/AST/TokenKinds.def`, but for the ones that are values or
# a name's part, and the contextual ones that begin an expression. A
# keyword before a `/` that no expression can follow just makes the audit
# report a regex literal, never hide code.
KEYWORDS = {
    "associatedtype", "class", "deinit", "enum", "extension", "fileprivate", "func", "import",
    "internal", "let", "operator", "precedencegroup", "private", "protocol", "public", "static",
    "struct", "subscript", "typealias", "var", "as", "is", "rethrows", "throws", "try", "inout",
    "break", "case", "catch", "continue", "default", "defer", "do", "else", "fallthrough", "for",
    "guard", "if", "in", "repeat", "return", "switch", "throw", "where", "while",
    "await", "yield", "then", "consume", "discard", "unsafe",
}
REGEX_AFTER = set("([{,=:;!&|?^~+-*%<>") | {""} | KEYWORDS


def code_before(out):
    """The last word or character of code on the scan's line so far, or ""
    at the line's start."""
    tail = []
    for piece in reversed(out):
        tail.append(piece)
        if "\n" in piece or len(tail) > 64:
            break
    line = "".join(reversed(tail)).split("\n")[-1].rstrip()
    m = re.search(r"(\w+|\S)$", line)
    return m.group(1) if m else ""


def code_only(text):
    """The text with comments and the text of string literals blanked, line
    by line. Single-line, multi-line (`\"\"\"`) and raw (`#"`) literals are
    known; the code of a literal's interpolations is kept, since it is code.
    A regex literal becomes `REGEX`: the audit does not read inside one, so
    a regex rule reports it rather than let a quote in it hide code. A raw
    identifier (`` `a "name" here` ``, SE-0451) is kept as it is, so that
    the rules read it, and nothing in it opens a literal or a comment."""
    out = []
    i, n = 0, len(text)
    literal_start = re.compile(r'(#*)("""|")')
    extended_regex = re.compile(r"(#+)/")
    # What the scan is in, innermost last: ["code", open parentheses], the
    # outermost entry being the file's code and the others interpolations;
    # or ["string", number of #s, multi-line].
    stack = [["code", 0]]
    comments = 0
    while i < n:
        c = text[i]
        top = stack[-1]
        # What may begin at text[i] in code, probed only at a character
        # that can begin it (without assignment expressions, which the
        # Python 3.6 that the build requires lacks).
        in_code = not comments and top[0] == "code"
        raw_end = raw_identifier_end(text, i) if in_code and c == "`" else None
        extended = extended_regex.match(text, i) if in_code and c == "#" else None
        bare_end = (bare_regex_end(text, i) if in_code and c == "/" and is_regex_start(text, i, out)
                    else None)
        literal = literal_start.match(text, i) if in_code and c in '#"' else None
        if c == "\n":
            out.append("\n")
            # A single-line literal ends on its line, and so does all in it,
            # unless the newline is in a multi-line literal inside it (in an
            # interpolation), which the lexer allows: the innermost literal
            # decides.
            for k in range(len(stack) - 1, -1, -1):
                if stack[k][0] == "string":
                    if not stack[k][2]:
                        del stack[k:]
                    break
            i += 1
        elif comments:
            if text.startswith("*/", i):
                comments -= 1
                i += 2
            elif text.startswith("/*", i):
                comments += 1
                i += 2
            else:
                i += 1
        elif top[0] == "string":
            close = ('"""' if top[2] else '"') + "#" * top[1]
            escape = "\\" + "#" * top[1]
            if text.startswith(close, i):
                stack.pop()
                out.append('""')
                i += len(close)
            elif text.startswith(escape + "(", i):
                stack.append(["code", 1])
                out.append("(")
                i += len(escape) + 1
            elif text.startswith(escape, i):
                # An escaped character; a newline, which continues a
                # multi-line literal's line, still counts as one.
                i += len(escape)
                if i < n and text[i] != "\n":
                    i += 1
            else:
                i += 1
        elif text.startswith("//", i):
            j = text.find("\n", i)
            i = n if j < 0 else j
        elif text.startswith("/*", i):
            comments += 1
            i += 2
        elif raw_end is not None:
            out.append(text[i:raw_end])
            i = raw_end
        elif extended:
            close = "/" + extended.group(1)
            end = text.find(close, extended.end())
            end = n if end < 0 else end + len(close)
            out.append(REGEX + "\n" * text.count("\n", i, end))
            i = end
        elif bare_end is not None:
            out.append(REGEX)
            i = bare_end
        elif literal:
            stack.append(["string", len(literal.group(1)), literal.group(2) == '"""'])
            i = literal.end()
        else:
            if c == "(":
                top[1] += 1
            elif c == ")" and len(stack) > 1:
                top[1] -= 1
                if top[1] == 0:
                    stack.pop()
            out.append(c)
            i += 1
    return "".join(out).split("\n")


def is_regex_start(text, i, out):
    """Whether the `/` at text[i] may begin a bare regex literal: where an
    operand may begin (`REGEX_AFTER`), and not before a space or tab, which
    the lexer bans at a regex's start, or a comment."""
    return i + 1 < len(text) and text[i + 1] not in " \t\n/*" and code_before(out) in REGEX_AFTER


def raw_identifier_end(text, i):
    """The index past the raw identifier at text[i] == '`', which ends at the
    next backtick on its line, or None if none does."""
    line_end = text.find("\n", i)
    end = text.find("`", i + 1, len(text) if line_end < 0 else line_end)
    return None if end < 0 else end + 1


def bare_regex_end(text, i):
    """The index past the bare regex literal `/.../` at text[i], which ends on
    its line, or None if no `/` ends one there."""
    j = i + 1
    while j < len(text) and text[j] != "\n":
        if text[j] == "\\":
            j += 2
            continue
        if text[j] == "/":
            return j + 1
        j += 1
    return None


# 1 and 2: the sources.
# An import starts a line or follows a `;`, and may span lines.
IMPORT = re.compile(r"(?:^|;)\s*(?:(?:public|package|internal|private|fileprivate)\s+)?"
                    r"(?:@\w+(?:\([^)]*\))?\s+)*import\s+"
                    r"(?:(?:typealias|struct|class|enum|protocol|let|var|func)\s+)?(\w+)", re.M)

for path in sorted(module.glob("*.swift")):
    lines = code_only(path.read_text())
    for number, line in enumerate(lines, start=1):
        where = f"{path.name}:{number}"
        for pattern, what in FORBIDDEN:
            if re.search(pattern, line):
                violations.append(f"{where}: {what}")
    code = "\n".join(lines)
    allowed = ALLOWED_IMPORTS | BRIDGING_IMPORTS.get(path.name, set())
    for m in IMPORT.finditer(code):
        if m.group(1) not in allowed:
            number = code.count("\n", 0, m.start(1)) + 1
            violations.append(f"{path.name}:{number}: import of {m.group(1)}")

# 3: the two builds' settings.
def cmake_arguments():
    """The add_swift_compiler_module arguments, by keyword."""
    text = "\n".join(line.split("#")[0]
                     for line in (module / "CMakeLists.txt").read_text().split("\n"))
    m = re.search(r"add_swift_compiler_module\((.*?)\)", text, re.S)
    if not m:
        violations.append("CMakeLists.txt: no add_swift_compiler_module")
        return {}
    arguments, keyword = {}, None
    for word in m.group(1).split()[1:]:
        if re.fullmatch(r"[A-Z][A-Z_]+", word):
            keyword = word
            arguments.setdefault(keyword, [])
        elif keyword:
            arguments[keyword].append(word)
    return arguments


def flags_of_cmake(arguments):
    if "SWIFT_FLAGS" not in arguments:
        violations.append("CMakeLists.txt: no SWIFT_FLAGS")
    words = arguments.get("SWIFT_FLAGS", [])
    flags = []
    with_value = {"-swift-version", "-enable-upcoming-feature", "-default-isolation", "-Werror"}
    i = 0
    while i < len(words):
        if words[i] in with_value and i + 1 < len(words):
            flags.append((words[i], words[i + 1]))
            i += 2
        else:
            flags.append((words[i],))
            i += 1
    return flags


def flags_of_package():
    text = (root / "Package.swift").read_text()
    m = re.search(r"let silInterpreterSettings: \[SwiftSetting\] = \[(.*?)\n\]", text, re.S)
    if not m:
        violations.append("Package.swift: no silInterpreterSettings")
        return []
    flags = []
    for setting in re.findall(r"\.\w+\([^)]*\)", m.group(1)):
        patterns = [
            (r'\.swiftLanguageMode\(\.v(\d+)\)', lambda g: ("-swift-version", g[0])),
            (r'\.strictMemorySafety\(\)', lambda g: ("-strict-memory-safety",)),
            (r'\.enableUpcomingFeature\("(\w+)"\)', lambda g: ("-enable-upcoming-feature", g[0])),
            (r'\.defaultIsolation\(nil\)', lambda g: ("-default-isolation", "nonisolated")),
            (r'\.defaultIsolation\(MainActor\.self\)', lambda g: ("-default-isolation", "MainActor")),
            (r'\.treatAllWarnings\(as: \.error\)', lambda g: ("-warnings-as-errors",)),
            (r'\.treatWarning\("(\w+)", as: \.error\)', lambda g: ("-Werror", g[0])),
        ]
        for pattern, flag in patterns:
            mm = re.fullmatch(pattern, setting)
            if mm:
                flags.append(flag(mm.groups()))
                break
        else:
            violations.append(f"Package.swift: setting without a known flag: {setting}")
    return flags


arguments = cmake_arguments()
cmake = flags_of_cmake(arguments)
if_known = [("-Werror", group) for group in arguments.get("WARNING_GROUPS_AS_ERRORS_IF_KNOWN", [])]
package = flags_of_package()
for flag in sorted(set(cmake) - set(package)):
    violations.append(f"only in CMakeLists.txt: {' '.join(flag)}")
for flag in sorted(set(package) - set(cmake)):
    violations.append(f"only in Package.swift: {' '.join(flag)}")
for flag in REQUIRED_FLAGS:
    if flag not in cmake and flag not in if_known:
        violations.append(f"not passed by CMake: {' '.join(flag)}")

# 4: CMake's sources.
listed = set(arguments.get("SOURCES", []))
for path in sorted(module.glob("*.swift")):
    if path.name not in listed:
        violations.append(f"CMakeLists.txt: {path.name} is not in SOURCES, so the CMake build leaves it out")

if violations:
    for v in violations:
        print(f"safety audit: {v}")
    sys.exit(1)
print("safety audit: clean")
