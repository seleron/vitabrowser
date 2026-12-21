#!/usr/bin/env python3
"""split-pages.py LOG OUTDIR -- one file per page name, in one pass (gate speed).

OUTDIR/NAME gets every line of LOG that the gate's page-range awk

    awk '/ page [0-9]+\\/[0-9]+ NAME: navigate/ {on=1; next}
         on && / page [0-9]+\\/[0-9]+ [^ ]+: navigate/ {on=0} on' LOG

prints: the lines after each "page N/M NAME: navigate" line, up to (not
including) the next "page N/M ANY: navigate" line -- every visit to NAME,
in order. tools/run-vita-sim.sh's pgseg NAME reads it: the same bytes, but
the 90 MB engine log is read once instead of once per check (165 checks,
about 25 s of the gate). Bytes are kept as they are (latin-1 round trip).
"""
import os
import re
import sys

NAV = re.compile(rb' page [0-9]+/[0-9]+ ([^ ]+): navigate')


def main():
    log, out = sys.argv[1], sys.argv[2]
    os.makedirs(out, exist_ok=True)
    segs = {}
    cur = None
    with open(log, 'rb') as f:
        for line in f:
            m = NAV.search(line)
            if m:
                cur = segs.setdefault(m.group(1), [])
                continue
            if cur is not None:
                cur.append(line)
    for name, lines in segs.items():
        n = name.decode('latin-1')
        if '/' in n or n.startswith('.'):
            continue
        with open(os.path.join(out, n), 'wb') as f:
            f.write(b''.join(lines))
    print(f'  page segments: {len(segs)} names from {log}')


if __name__ == '__main__':
    main()
