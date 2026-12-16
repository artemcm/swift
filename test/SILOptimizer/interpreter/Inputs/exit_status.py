# Runs a command with stdout and stderr passed through, then prints its exit
# status on stdout, so that a test can check the status with FileCheck.
#
# Usage: exit_status.py COMMAND [ARGS...]

import subprocess
import sys

result = subprocess.run(sys.argv[1:])
sys.stdout.flush()
print(f"exit status: {result.returncode}")
