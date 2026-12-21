# Checks the on-demand mandatory pipeline against the legacy one, from the
# -Xllvm -sil-print-pass-name output of the same compile on both paths.
#
# usage: on_demand_pass_order_check.py LEGACY_LOG ONDEMAND_LOG OMITTED...
#
# Each log's mandatory diagnostic stage is reduced to its pass slots, in slot
# order. After the on-demand replacements are mapped back to the passes they
# replace, the on-demand slots must be a subsequence of the legacy slots, and
# the legacy passes that do not run on demand must be exactly OMITTED. A pass
# that upstream moves, adds, or removes in the legacy pipeline breaks one of
# the two checks (Knowledge/Gotchas.md G-21 in the project docs).

import re
import sys

LEGACY_STAGE = 'Mandatory Diagnostic Passes + Enabling Optimization Passes'
ONDEMAND_STAGE = 'Function-Only Mandatory Diagnostic Passes'
REPLACED = {
    'OnDemandMandatoryInlining': 'MandatoryInlining',
    'OnDemandInlineAlwaysInlining': 'InlineAlwaysInlining',
    'OnDemandSILLinker': 'MandatorySILLinker',
    'OnDemandAllocBoxToStack': 'MandatoryAllocBoxToStack',
}
RUN = re.compile(r'^\s+Run .*?, stage (.*?), pass (\d+): (\w+) ')


def slots(path, stage):
    found = {}
    for line in open(path):
        m = RUN.match(line)
        if m and m.group(1) == stage:
            found.setdefault(int(m.group(2)), m.group(3))
    if not found:
        sys.exit('%s: no passes of stage %r' % (path, stage))
    return [found[i] for i in sorted(found)]


legacy = slots(sys.argv[1], LEGACY_STAGE)
ondemand = [REPLACED.get(p, p) for p in slots(sys.argv[2], ONDEMAND_STAGE)]
expected_omitted = sorted(sys.argv[3:])

i = 0
omitted = []
for p in legacy:
    if i < len(ondemand) and ondemand[i] == p:
        i += 1
    else:
        omitted.append(p)
status = 0
if i != len(ondemand):
    print('out of legacy order on demand: ' + ' '.join(ondemand[i:]))
    status = 1
if sorted(omitted) != expected_omitted:
    print('omitted on demand: ' + ' '.join(sorted(omitted)))
    print('expected omitted:  ' + ' '.join(expected_omitted))
    status = 1
if status == 0:
    print('pass order: %d legacy slots, %d on demand, %d omitted'
          % (len(legacy), len(ondemand), len(omitted)))
sys.exit(status)
