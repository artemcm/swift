#!/usr/bin/env python3
# inst_coverage.py - The tests that run each row the interpreter handles -*- python -*-
#
# This source file is part of the Swift.org open source project
#
# Copyright (c) 2026 Apple Inc. and the Swift project authors
# Licensed under Apache License v2.0 with Runtime Library Exception
#
# See https://swift.org/LICENSE.txt for license information
# See https://swift.org/CONTRIBUTORS.txt for the list of Swift project authors
"""List the tests that run each instruction kind, builtin, LLVM intrinsic,
and shim name the SIL interpreter handles.

  inst_coverage.py ROWS TRACES        the rows with neither a test nor a
                                      note, then the counts
  inst_coverage.py --all ROWS TRACES  also each row with its tests or note

ROWS has a row a line: a family (inst, builtin, intrinsic, or shim) and a
name, then, after ` -- `, a note saying why no test runs it; a shim name
that ends in `*` is a prefix of the names it answers; a line that starts
with `#` is a comment. TRACES is the directory where a coverage run of the
tests (lit --param interp_coverage=TRACES) kept its summaries, one per
interpreter run (inst_trace.py's). A test runs a row if one of its
summaries has the row's instruction kind; a builtin whose name is the row's
or starts with it and `_`, the longest such name of the builtin and
intrinsic rows (add_Int64 is add's, sadd_with_overflow_Int64 is
sadd_with_overflow's); or a shim answering the row's name (or a name it
starts, for a prefix).

Exit status 1 if a row has neither a test nor a note, or has both: a note
on a row a test runs is out of date. It also lists, without failing, what
ran that no row names (an instruction or builtin that stopped as not
handled, say) and how many runs were cut short. inst_coverage.test checks
it on a fixture.
"""
import argparse
import collections
import json
import os
import sys

FAMILIES = ("inst", "builtin", "intrinsic", "shim")


def fail(message):
    sys.exit("inst_coverage: " + message)


def read_rows(path):
    rows = collections.OrderedDict()  # (family, name) -> note
    with open(path) as f:
        for number, line in enumerate(f, 1):
            line = line.rstrip("\n")
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            entry, _, note = line.partition(" -- ")
            parts = entry.split()
            if len(parts) != 2 or parts[0] not in FAMILIES:
                fail("%s:%d: expected `<family> <name>[ -- <note>]`, family one of %s"
                     % (path, number, ", ".join(FAMILIES)))
            rows[(parts[0], parts[1])] = note.strip()
    return rows


def read_summaries(directory):
    names = sorted(n for n in os.listdir(directory) if n.endswith(".json"))
    if not names:
        fail("no summaries in %s: was it a coverage run (lit --param interp_coverage=%s)?"
             % (directory, directory))
    summaries = []
    for name in names:
        with open(os.path.join(directory, name)) as f:
            summaries.append(json.load(f))
    return summaries


def row_of(key, rows):
    family, _, name = key.partition(":")
    if family == "inst":
        return ("inst", name) if ("inst", name) in rows else None
    if family == "builtin":
        best = None
        for row in rows:
            if row[0] in ("builtin", "intrinsic") and \
                    (name == row[1] or name.startswith(row[1] + "_")) and \
                    (best is None or len(row[1]) > len(best[1])):
                best = row
        return best
    if family == "shim":
        for row in rows:
            if row[0] == "shim" and (name == row[1] or
                                     (row[1].endswith("*") and name.startswith(row[1][:-1]))):
                return row
    return None


def listed(tests, limit):
    tests = sorted(tests)
    shown = ", ".join(tests[:limit])
    return shown + (" (and %d more)" % (len(tests) - limit) if len(tests) > limit else "")


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--all", action="store_true", help="list every row")
    parser.add_argument("--tests", type=int, default=3, help="tests to name per row (default 3)")
    parser.add_argument("rows")
    parser.add_argument("traces")
    options = parser.parse_args()
    rows = read_rows(options.rows)
    summaries = read_summaries(options.traces)

    run_by = collections.defaultdict(set)
    unnamed = collections.defaultdict(set)
    for summary in summaries:
        test = os.path.basename(summary["test"])
        for key in summary["ran"]:
            row = row_of(key, rows)
            if row:
                run_by[row].add(test)
            else:
                unnamed[key].add(test)

    tested = noted = neither = stale = 0
    for (family, name), note in rows.items():
        tests = run_by.get((family, name))
        if tests and note:
            stale += 1
            print("%s %s: noted, but run by %s" % (family, name, listed(tests, options.tests)))
        elif tests:
            tested += 1
            if options.all:
                print("%s %s: %s" % (family, name, listed(tests, options.tests)))
        elif note:
            noted += 1
            if options.all:
                print("%s %s -- %s" % (family, name, note))
        else:
            neither += 1
            print("%s %s: neither a test nor a note" % (family, name))
    for key in sorted(unnamed):
        print("ran, but no row names it: %s (%s)" % (key, listed(unnamed[key], options.tests)))
    cut = sum(1 for s in summaries if s.get("truncated"))
    print("inst_coverage: %d rows: %d with a test, %d with a note, %d with neither, "
          "%d with both; %d runs read, %d cut short"
          % (len(rows), tested, noted, neither, stale, len(summaries), cut))
    sys.exit(1 if neither or stale else 0)


if __name__ == "__main__":
    main()
