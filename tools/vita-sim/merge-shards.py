#!/usr/bin/env python3
"""merge-shards.py [--times FILE] [--expect N] MAIN WORKER...
                                       merge a sharded autotest into MAIN (patch 666)
   merge-shards.py plan NETTEST TIMES K  print K worker ranges for VITA_SIM_SHARD

The gate (tools/run-vita-sim.sh, GATE_SHARDS=K) runs the autotest as K+1
simulator processes (VITA_SIM_SHARD=main / A-B, frontends/vita/main.c): the main
process does passes A-D, the interaction pass and the probes; each worker
does one contiguous range of the network pages (pass N), after a warm-up load
of the page before its range. Each argument is a process's
ux0:data/VitaBrowser directory, workers in page order. This writes, into MAIN:

  log.txt, netsurf.log  main's lines up to its interaction pass, then worker
                        1's pass-N header (the network probe), then every
                        worker's per-page chunks IN PAGE ORDER, then each
                        worker's pass N summary, then main's remaining lines
                        -- the order a single process writes them in, so
                        the gate's per-page awk ranges read the same lines.
  NN-*.plot             the workers' dumps (each page keeps its own index).
  downloads/, jscache/, LocalStorage/   unioned (main's files win).

A page chunk starts at its "screen: AUTOTEST pass N page" line and runs to
the next one (or the worker's "pass N summary"). A worker's warm-up page (its
"screen: AUTOTEST shard warm-up" line up to its first page) is dropped, and so
are its dumps (warm-*.plot): since patch 672 the warm-up runs the whole
per-page flow, because the first page's NAV: DONE writes the audit block
(JSSYNC, the sheet censuses) that counts what the warm-up page did after it
loaded, and the gate reads that block in the first page's chunk. The warm-up's
last SELSTAT line is kept as a "SHARDWARM SELSTAT" line at the head of the
first page's chunk (unit 945): its counters go on through a process, and a page's
own count is its line minus the one before it (selstat_delta in the gate), which
was another worker's when a range began at the page. Exits
1, saying why, when a worker's log is missing its pass N or a page index
appears twice.

With TIMES (a file of "NAME SECONDS" lines) it also writes every merged page's
wall time there, which "plan" reads next time to cut the page list into K
ranges of about equal time (pages with no time yet count as the median);
without a TIMES file the ranges are equal page counts.
"""
import os
import re
import shutil
import sys

SCREEN = re.compile(r'screen: AUTOTEST pass N page \d+/\d+')
NAV = re.compile(r' page (\d+)/\d+ \S+: navigate')
PASS_N = re.compile(r'autotest pass N: ')
NAVNAME = re.compile(r' page \d+/\d+ (\S+): navigate')
REF = re.compile(r'-ref(-|$)')
WARM = re.compile(r'screen: AUTOTEST shard warm-up')
STAMP = re.compile(r'^(?:DIAG )?\[\s*([\d.]+)\]')
SELSTAT = re.compile(r'LIFE SELSTAT ')
SUMMARY_N = re.compile(r'pass N summary ')
INTERACT = re.compile(r'screen: AUTOTEST interaction')
LOGS = ('log.txt', 'netsurf.log')
SKIP = {'log.txt', 'netsurf.log', 'autotest.done', 'netlog.cfg', 'nettest.txt',
        'cookies', 'urldb', 'history.html', 'home.html', 'bookmarks.txt',
        'useragent.txt', 'settings.txt'}


def read(path):
    with open(path, 'rb') as f:
        return f.read().decode('latin-1').splitlines(keepends=True)


def first(lines, rx, start=0):
    for i in range(start, len(lines)):
        if rx.search(lines[i]):
            return i
    return None


def worker_parts(lines, name):
    """-> (header lines before the first page, [(index, chunk)], summaries)"""
    p = first(lines, PASS_N)
    if p is None:
        sys.exit(f'merge-shards: {name}: no "autotest pass N" line')
    s = first(lines, SUMMARY_N, p)
    end = s if s is not None else len(lines)
    starts = [i for i in range(p, end) if SCREEN.search(lines[i])]
    header = lines[p:starts[0]] if starts else lines[p:end]
    w = first(header, WARM)
    warm = []
    if w is not None:
        warm = [ln for ln in header[w:] if SELSTAT.search(ln)][-1:]
        header = header[:w]
    chunks = []
    for j, a in enumerate(starts):
        b = starts[j + 1] if j + 1 < len(starts) else end
        chunk = lines[a:b]
        idx = None
        for ln in chunk:
            m = NAV.search(ln)
            if m:
                idx = int(m.group(1))
                break
        if idx is None:
            sys.exit(f'merge-shards: {name}: a page chunk at line {a + 1} '
                     f'has no "page N/M NAME: navigate" line')
        if warm:
            chunk = [chunk[0], warm[0].replace('LIFE SELSTAT ', 'SHARDWARM SELSTAT ')] + chunk[1:]
            warm = []
        chunks.append((idx, chunk))
    summary = [lines[s]] if s is not None else []
    return header, chunks, summary


def chunk_times(chunks, end_line):
    """[(name, seconds)] from each chunk's first timestamp to the next's"""
    out = []
    stamps = []
    for idx, c in chunks:
        t = None
        name = None
        for ln in c:
            m = STAMP.match(ln)
            if m and t is None:
                t = float(m.group(1))
            n = NAVNAME.search(ln)
            if n and name is None:
                name = n.group(1)
        stamps.append((name, t))
    m = STAMP.match(end_line) if end_line else None
    tend = float(m.group(1)) if m else None
    for j, (name, t) in enumerate(stamps):
        t2 = stamps[j + 1][1] if j + 1 < len(stamps) else tend
        if name and t is not None and t2 is not None:
            out.append((name, round(t2 - t, 3)))
    return out


TIMES = []


def merge_log(main, workers, fname):
    mlines = read(os.path.join(main, fname))
    cut = first(mlines, INTERACT)
    if cut is None:
        cut = len(mlines)
    header, chunks, summaries = None, [], []
    for w in workers:
        h, c, s = worker_parts(read(os.path.join(w, fname)), f'{w}/{fname}')
        if header is None:
            header = h
        if fname == 'log.txt':
            TIMES.extend(chunk_times(c, s[0] if s else None))
        chunks += c
        summaries += s
    seen = {}
    for idx, _ in chunks:
        if idx in seen:
            sys.exit(f'merge-shards: {fname}: page {idx} loaded by two workers')
        seen[idx] = 1
    chunks.sort(key=lambda t: t[0])
    out = mlines[:cut] + (header or [])
    for _, c in chunks:
        out += c
    out += summaries + mlines[cut:]
    # QC 2026-12-21: return the merged log instead of writing it here.
    # main() validates --expect (and file collisions) for BOTH logs
    # before anything in MAIN is touched, so a failed merge leaves
    # the main run's logs exactly as they were.
    return len(chunks), ''.join(out).encode('latin-1')


def union_dir(src, dst):
    for root, _, files in os.walk(src):
        rel = os.path.relpath(root, src)
        os.makedirs(os.path.join(dst, rel), exist_ok=True)
        for fn in files:
            d = os.path.join(dst, rel, fn)
            if not os.path.exists(d):
                shutil.copy2(os.path.join(root, fn), d)


def net_names(nettest):
    names = []
    for ln in open(nettest, errors='replace'):
        if ln.startswith('#'):
            continue
        t = ln.split()
        if len(t) >= 2:
            names.append(t[0])
    return names


def plan(nettest, times, k):
    names = net_names(nettest)
    known = {}
    if os.path.exists(times):
        for ln in open(times):
            t = ln.split()
            if len(t) == 2:
                known[t[0]] = float(t[1])
    k = max(1, min(k, len(names)))
    if known:
        med = sorted(known.values())[len(known) // 2]
        w = [known.get(n, med) for n in names]
    else:
        w = [1.0] * len(names)
    # Unit 928: a page and the reference its picture is compared with
    # (the page after it) stay in one process: one pixel of a letter
    # comes out one step lighter in some processes than in others.
    units, i = [], 0                         # (first, last, seconds)
    while i < len(names):
        j = i
        while j + 1 < len(names) and REF.search(names[j + 1]):
            j += 1
        units.append((i, j, sum(w[i:j + 1])))
        i = j + 1

    # Gate speed: the gate waits for the longest worker, so the ranges are the
    # ones whose longest is shortest: the smallest limit that K ranges keep. A
    # range's time is its pages' and that of the page before it, which its
    # worker loads as its warm-up.
    def cut(limit):
        out, first, last, acc = [], None, None, 0.0
        for x, y, t in units:
            if first is not None and acc + t > limit:
                out.append((first, last))
                first = None
            if first is None:
                first, acc = x, (w[x - 1] if x else 0.0)
            last = y
            acc += t
        out.append((first, last))
        return out

    lo, hi = 0.0, 2 * sum(w) + 1.0
    for _ in range(50):
        mid = (lo + hi) / 2
        if len(cut(mid)) <= k:
            hi = mid
        else:
            lo = mid
    ranges = cut(hi)
    print(' '.join(f'{x}-{y}' for x, y in ranges))


def main():
    if len(sys.argv) == 5 and sys.argv[1] == 'plan':
        plan(sys.argv[2], sys.argv[3], int(sys.argv[4]))
        return
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    times_out, expect = None, None
    args = sys.argv[1:]
    while args and args[0] in ('--times', '--expect'):
        if args[0] == '--times':
            times_out = args[1]
        else:
            expect = int(args[1])
        args = args[2:]
    main_dir, workers = args[0], args[1:]
    merged = {f: merge_log(main_dir, workers, f) for f in LOGS}
    n = {f: k for f, (k, _) in merged.items()}
    # every pass N page loaded by exactly one worker: a worker that ends
    # early or skips a page must not merge into a shorter reference that
    # the per-page checks then partly read as missing.
    for f, k in n.items():
        if expect is not None and k != expect:
            sys.exit(f'merge-shards: {f}: {k} pages merged, '
                     f'{expect} in the page list')
    # A worker file main also wrote is a failure too: check before
    # writing anything, so no failure leaves MAIN half-merged.
    seen_files = set()
    for w in workers:
        for fn in os.listdir(w):
            if fn in SKIP or fn.startswith('warm-') or \
                    os.path.isdir(os.path.join(w, fn)):
                continue
            if os.path.exists(os.path.join(main_dir, fn)):
                sys.exit(f'merge-shards: {fn} written by main and a worker')
            if fn in seen_files:
                sys.exit(f'merge-shards: {fn} written by two workers')
            seen_files.add(fn)
    for f in LOGS:
        with open(os.path.join(main_dir, f), 'wb') as fh:
            fh.write(merged[f][1])
    files = 0
    for w in workers:
        for fn in os.listdir(w):
            src = os.path.join(w, fn)
            if fn in SKIP or fn.startswith('warm-'):
                continue
            if os.path.isdir(src):
                union_dir(src, os.path.join(main_dir, fn))
                continue
            dst = os.path.join(main_dir, fn)
            if os.path.exists(dst):
                sys.exit(f'merge-shards: {fn} written by main and a worker')
            shutil.copy2(src, dst)
            files += 1
    if times_out:
        with open(times_out, 'w') as f:
            for name, t in TIMES:
                f.write(f'{name} {t}\n')
    print(f'  merged {len(workers)} workers: {n["log.txt"]} pages in log.txt, '
          f'{n["netsurf.log"]} in netsurf.log, {files} files')


if __name__ == '__main__':
    main()
