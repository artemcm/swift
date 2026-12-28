# exit_status.py - Print a command's exit status -*- python -*-
#
# This source file is part of the Swift.org open source project
#
# Copyright (c) 2026 Apple Inc. and the Swift project authors
# Licensed under Apache License v2.0 with Runtime Library Exception
#
# See https://swift.org/LICENSE.txt for license information
# See https://swift.org/CONTRIBUTORS.txt for the list of Swift project authors

# Runs a command with stdout and stderr passed through, then prints its exit
# status on stdout, so that a test can check the status with FileCheck.
# --file-size-limit=N runs the command with files limited to N bytes and
# SIGXFSZ ignored, so that a write past the limit fails with EFBIG (a
# program that handles SIGXFSZ itself, as LLVM's tools do, sees it first),
# and with LLVM_DISABLE_SYMBOLIZATION set, since LLVM's stack dump for the
# signal symbolizes through a temporary file, whose write would end the run.
#
# Usage: exit_status.py [--file-size-limit=N] COMMAND [ARGS...]

import os
import subprocess
import sys

command = sys.argv[1:]
limit = None
if command and command[0].startswith("--file-size-limit="):
    limit = int(command.pop(0).split("=", 1)[1])


def limit_file_size():
    import resource
    import signal
    resource.setrlimit(resource.RLIMIT_FSIZE, (limit, limit))
    signal.signal(signal.SIGXFSZ, signal.SIG_IGN)


if limit is None:
    result = subprocess.run(command)
else:
    result = subprocess.run(command, preexec_fn=limit_file_size,
                            env={**os.environ, "LLVM_DISABLE_SYMBOLIZATION": "1"})
sys.stdout.flush()
print(f"exit status: {result.returncode}")
