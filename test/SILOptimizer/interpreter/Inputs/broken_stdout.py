# broken_stdout.py - Run a command whose stdout cannot be written -*- python -*-
#
# This source file is part of the Swift.org open source project
#
# Copyright (c) 2026 Apple Inc. and the Swift project authors
# Licensed under Apache License v2.0 with Runtime Library Exception
#
# See https://swift.org/LICENSE.txt for license information
# See https://swift.org/CONTRIBUTORS.txt for the list of Swift project authors

# Runs COMMAND with a stdout it cannot write: the null device opened for
# reading (`unwritable`), or a pipe whose reader has gone (`pipe`), with
# SIGPIPE's default action, as a shell runs it. Passes stderr through, then
# prints the command's exit status on stdout, as exit_status.py does.
#
# Usage: broken_stdout.py unwritable|pipe COMMAND [ARGS...]

import os
import subprocess
import sys

mode, command = sys.argv[1], sys.argv[2:]
if mode == "unwritable":
    stdout = os.open(os.devnull, os.O_RDONLY)
elif mode == "pipe":
    reader, stdout = os.pipe()
    os.close(reader)
else:
    sys.exit(f"unknown mode {mode}")
result = subprocess.run(command, stdout=stdout, restore_signals=True)
os.close(stdout)
sys.stdout.flush()
print(f"exit status: {result.returncode}")
