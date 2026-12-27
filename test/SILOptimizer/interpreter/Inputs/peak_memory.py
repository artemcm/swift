# peak_memory.py - Check that a command's memory does not grow -*- python -*-
#
# This source file is part of the Swift.org open source project
#
# Copyright (c) 2026 Apple Inc. and the Swift project authors
# Licensed under Apache License v2.0 with Runtime Library Exception
#
# See https://swift.org/LICENSE.txt for license information
# See https://swift.org/CONTRIBUTORS.txt for the list of Swift project authors

# Runs COMMAND with SMALL in place of `{}` in its arguments, then with
# LARGE, passing their stdout and stderr through, and fails if either fails
# or if the second run's peak resident memory exceeds the first's by more
# than LIMIT megabytes.
#
# Usage: peak_memory.py LIMIT SMALL LARGE COMMAND [ARGS...]

import resource
import subprocess
import sys

limit, small, large, command = (int(sys.argv[1]), sys.argv[2], sys.argv[3],
                                sys.argv[4:])


def run(value):
    result = subprocess.run([arg.replace("{}", value) for arg in command])
    if result.returncode != 0:
        sys.exit(f"{value}: exit status {result.returncode}")
    # The peak of the largest child waited for: bytes on Darwin, kilobytes
    # elsewhere.
    peak = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
    return peak if sys.platform == "darwin" else peak * 1024


small_peak = run(small)
large_peak = run(large)
growth = (large_peak - small_peak) / (1 << 20)
if growth > limit:
    sys.exit(f"peak memory grew by {growth:.0f} MB from {small} to {large}, "
             f"more than {limit} MB")
