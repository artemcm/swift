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
#
# Usage: exit_status.py COMMAND [ARGS...]

import subprocess
import sys

result = subprocess.run(sys.argv[1:])
sys.stdout.flush()
print(f"exit status: {result.returncode}")
