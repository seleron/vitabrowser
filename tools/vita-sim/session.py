#!/usr/bin/env python3
"""One browser, many pages: a scripted session driver (unit 962).

Runs ONE nsvita-sim process through a script of N steps generated from a
seed, against two local servers started here:

    python3 httpd.py --dir testpages/pages --http PORT   (test pages)
    python3 slowserve.py PORT                            (/page?seed=N)

The script language is tools/vita-sim/vitasim.c's VITA_SIM_SCRIPT:
nav / wait / settle / done / tap / drag / press L|R (back / forward) / quit.

Modes
  run     random session: 40% slow-server pages, 60% test pages named
          JS- / HTML- / CSS- / IMG-; steps mix open, wait 0..1500 ms,
          scroll, tap, back, forward, reload and leaving while loading.
  growth  the SAME list of pages, round after round in one browser, each
          page waited for with `done` so the k-th `mem[page done]` line
          in the log is the k-th page visited. Reports heap and bitmaps
          per (round, page) and `phases load:` per URL.
  gate    the fixed 20-page / 3-round list with back and forward between
          rounds; exits non-zero unless the browser ends 0, the last
          title is the expected one, and round 3's heap / bitmaps at the
          same pages are within --margin KiB / --margin-bm live of
          round 2's.

Usage (from the repo root, after simbuild.sh):
    python3 tools/vita-sim/session.py run --seed 1 --steps 60 --out /tmp/s1
    python3 tools/vita-sim/session.py growth --pages a.html,b.html \
        --rounds 10 --out /tmp/g1
    python3 tools/vita-sim/session.py gate --out /tmp/gate962

The run directory is created under --out: ux0:data/VitaBrowser (netlog
off), an app0: symlink, script.txt, stdout.log and the engine log.
Extra environment (ASAN_OPTIONS etc.) passes through to the simulator.
"""

import argparse
import json
import os
import random
import re
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))

HEAP_RE = re.compile(r"mem\[page done\]: .*heap in use (\d+) KiB")
BM_RE = re.compile(r"bitmaps\[page done\]: (\d+) live, (\d+) KB")
PHASE_RE = re.compile(r"phases load: (\d+) ms = .*; (\S+)$")
TITLE_RE = re.compile(r"gw title: (.*)$")

# Gate list: 20 pages (a mix of the prefixes), 3 rounds, back and forward
# between rounds. The last page is JS-855-queries, whose title is
# deterministic and checked by the gate block.
GATE_PAGES = [
    "JS-855-queries.html",
    "HTML-multipart-form.html",
    "CSS-705-linebreak.html",
    "JS-859-hyphens.html",
    "IMG-svg.html",
    "JS-930-take-records.html",
    "CSS-683-varcalc.html",
    "JS-856-table-rows.html",
    "HTML-724-page.html",
    "CSS-750-grid.html",
    "JS-857-moved.html",
    "CSS-726-line-box.html",
    "CSS-721-sticky.html",
    "JS-864-once.html",
    "CSS-700-placeholder.html",
    "JS-867-siblings.html",
    "HTML-806-margins.html",
    "CSS-709-values.html",
    "JS-863-dataset.html",
    "JS-855-queries.html",
]
GATE_LAST_TITLE = "JS-855-queries"
# Margins: fixed build, four runs, round 3 vs round 2 mean heap diff
# 468-486 KiB (max 839) and mean bitmap diff 0 live; broken build
# (thumbnail fix taken out) gives mean heap 605 KiB, bitmaps 20 live.
# Heap margin is over four times the fixed mean; the broken bitmap
# diff is over twice the bitmap margin.
GATE_MARGIN_KIB = 2048
GATE_MARGIN_BM = 8
# Pages left behind are freed by a timer (hlcache_clean_pages, 300 ms).
# Without a wait it ran before the last page's reading in one round and
# after it in the next, now and then: 55 MB of "growth" (red gate of unit
# 977). Longer than the timer, so each round is read in the same state.
GATE_PAUSE_MS = 600


def free_port():
    import socket
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def wait_port(port, proc, timeout=10.0):
    import socket
    t0 = time.time()
    while time.time() - t0 < timeout:
        if proc.poll() is not None:
            raise RuntimeError("server on %d exited early" % port)
        try:
            socket.create_connection(("127.0.0.1", port), timeout=0.2).close()
            return
        except OSError:
            time.sleep(0.05)
    raise RuntimeError("server on %d never listened" % port)


class Servers:
    def __init__(self, http_port, slow_port):
        self.http_port = http_port
        self.slow_port = slow_port
        self.procs = []

    def __enter__(self):
        self.procs.append(subprocess.Popen(
            [sys.executable, "-B", os.path.join(HERE, "httpd.py"),
             "--dir", os.path.join(ROOT, "testpages", "pages"),
             "--http", str(self.http_port)],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))
        wait_port(self.http_port, self.procs[-1])
        self.procs.append(subprocess.Popen(
            [sys.executable, "-B", os.path.join(HERE, "slowserve.py"),
             str(self.slow_port)],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))
        wait_port(self.slow_port, self.procs[-1])
        return self

    def __exit__(self, *exc):
        for p in self.procs:
            if p.poll() is None:
                p.terminate()
        for p in self.procs:
            try:
                p.wait(timeout=5)
            except subprocess.TimeoutExpired:
                p.kill()


def run_sim(binpath, outdir, argv_url, script_lines, remote_port, timeout,
            env_extra=None):
    """Create the run dir, write the script, run one browser, return rc."""
    os.makedirs(os.path.join(outdir, "ux0:data", "VitaBrowser"),
                exist_ok=True)
    app0 = os.path.join(os.path.dirname(outdir), "app0:")
    if not os.path.exists(app0):
        # default: the gate's staged bundle next to the repo's parent
        cand = os.path.join(ROOT, "..", "vita-sim", "run", "app0:")
        if os.path.exists(cand):
            app0 = cand
    link = os.path.join(outdir, "app0:")
    if os.path.lexists(link):
        os.unlink(link)
    os.symlink(os.path.abspath(app0), link)
    with open(os.path.join(outdir, "ux0:data", "VitaBrowser",
                           "netlog.cfg"), "w") as f:
        f.write("off\n")
    script = os.path.join(outdir, "script.txt")
    with open(script, "w") as f:
        f.write("\n".join(script_lines) + "\nquit\n")
    env = dict(os.environ)
    env.update({
        "VITA_SIM_SCRIPT": script,
        "VITA_SIM_OUT": outdir,
        "VITA_SIM_REMOTE_PORT": str(remote_port),
        "VITA_ENGINE_LOG": env.get("VITA_ENGINE_LOG", "full"),
    })
    if env_extra:
        env.update(env_extra)
    with open(os.path.join(outdir, "stdout.log"), "wb") as stdout:
        try:
            rc = subprocess.run(
                [binpath, argv_url], cwd=outdir, env=env,
                stdout=stdout, stderr=subprocess.STDOUT,
                timeout=timeout).returncode
        except subprocess.TimeoutExpired:
            rc = 124
    return rc


def parse_log(outdir):
    """One entry per `phases load:` line, plus the last title.

    GW_EVENT_STOP_THROBBER (which prints mem[page done]) is broadcast
    repeatedly after a load, so the k-th mem line is NOT the k-th page.
    The heap / bitmaps used for a load are the last mem / bitmaps lines
    seen before its `phases load:` line and after the previous one.
    """
    log = os.path.join(outdir, "ux0:data", "VitaBrowser", "netsurf.log")
    entries = []
    last_heap = last_bm = None
    try:
        with open(log, errors="replace") as f:
            for line in f:
                m = HEAP_RE.search(line)
                if m:
                    last_heap = int(m.group(1))
                    continue
                m = BM_RE.search(line)
                if m:
                    last_bm = (int(m.group(1)), int(m.group(2)))
                    continue
                m = PHASE_RE.search(line)
                if m:
                    entries.append({"url": m.group(2),
                                    "ms": int(m.group(1)),
                                    "heap": last_heap,
                                    "bitmaps": last_bm})
                    last_heap = last_bm = None
    except OSError:
        pass
    title = None
    for name in ("log.txt", "netsurf.log"):
        try:
            with open(os.path.join(outdir, "ux0:data", "VitaBrowser",
                                   name), errors="replace") as f:
                for line in f:
                    m = TITLE_RE.search(line)
                    if m:
                        title = m.group(1).strip()
        except OSError:
            pass
    return {"loads": entries,
            "heap": [e["heap"] for e in entries if e["heap"] is not None],
            "bitmaps": [e["bitmaps"] for e in entries
                        if e["bitmaps"] is not None],
            "phases": [(e["ms"], e["url"]) for e in entries],
            "last_title": title}


def pick_pages(seed, n):
    rng = random.Random(seed)
    d = os.path.join(ROOT, "testpages", "pages")
    pool = sorted(f for f in os.listdir(d)
                  if re.match(r"(JS|HTML|CSS|IMG)-", f)
                  and f.endswith(".html") and os.path.isfile(
                      os.path.join(d, f)))
    return pool, rng


def gen_random(seed, steps, http_port, slow_port):
    """Return (argv_url, script_lines, urls_in_nav_order)."""
    pool, rng = pick_pages(seed, steps)
    http = "http://127.0.0.1:%d" % http_port
    slow = "http://127.0.0.1:%d" % slow_port

    def new_url():
        if rng.random() < 0.40:
            return "%s/page?seed=%d" % (slow, rng.randrange(1, 100000))
        return "%s/%s" % (http, rng.choice(pool))

    first = new_url()
    lines = ["done 60000", "settle 200"]
    navs = [first]
    current = first
    for _ in range(steps):
        r = rng.random()
        if r < 0.45:                       # open a page
            current = new_url()
            lines.append("nav %s" % current)
            lines.append("wait %d" % rng.randrange(0, 1501))
            lines.append("done 30000")
            lines.append("settle 100")
            navs.append(current)
        elif r < 0.55:                     # back
            lines.append("press L")
            lines.append("done 30000")
            lines.append("settle 100")
        elif r < 0.65:                     # forward
            lines.append("press R")
            lines.append("done 30000")
            lines.append("settle 100")
        elif r < 0.75:                     # reload: same URL again
            lines.append("nav %s" % current)
            lines.append("done 30000")
            lines.append("settle 100")
            navs.append(current)
        elif r < 0.85:                     # leave while loading
            lines.append("nav %s/page?seed=%d" %
                         (slow, rng.randrange(1, 100000)))
            lines.append("wait %d" % rng.randrange(50, 301))
            current = new_url()
            lines.append("nav %s" % current)
            lines.append("done 30000")
            lines.append("settle 100")
            navs.append(current)
        else:                              # scroll and tap
            lines.append("drag 480 400 480 %d" % rng.randrange(40, 200))
            lines.append("settle 100")
            lines.append("tap %d %d" % (rng.randrange(50, 900),
                                        rng.randrange(50, 480)))
            lines.append("settle 100")
    return first, lines, navs


def gen_growth(pages, rounds, http_port, back_forward=False, pause=0,
               slow_port=0, done_ms=30000):
    """The same pages, round after round. Returns (argv, lines, navs).

    With slow_port set, `pages` are slow-server seeds (int, or a
    'seed:N' string) and the URLs are /page?seed=N."""
    if slow_port:
        urls = ["http://127.0.0.1:%d/page?seed=%s" %
                (slow_port, p.split(":", 1)[-1]) for p in pages]
    else:
        urls = ["http://127.0.0.1:%d/%s" % (http_port, p) for p in pages]
    # No `settle` per page: it waits 60 idle main-loop passes (~1 s
    # each here) and `done` already waits for CONTENT_STATUS_DONE.
    lines = ["done %d" % done_ms]
    navs = [urls[0]]
    for rnd in range(rounds):
        for i, u in enumerate(urls):
            if not (rnd == 0 and i == 0):   # first page is argv
                lines.append("nav %s" % u)
                navs.append(u)
            lines.append("done %d" % done_ms)
            if pause:
                lines.append("wait %d" % pause)
        if back_forward and rnd < rounds - 1:
            lines.append("press L")
            lines.append("done %d" % done_ms)
            lines.append("press L")
            lines.append("done %d" % done_ms)
            lines.append("press R")
            lines.append("done %d" % done_ms)
            lines.append("press R")
            lines.append("done %d" % done_ms)
    return urls[0], lines, navs


def report(outdir, rc, navs, parsed, extra=None):
    summary = {"rc": rc, "navs": navs, "parsed": parsed}
    if extra:
        summary.update(extra)
    with open(os.path.join(outdir, "session.json"), "w") as f:
        json.dump(summary, f, indent=1)
    print("rc=%d last_title=%r loads=%d (heap %d, bitmaps %d)"
          % (rc, parsed["last_title"], len(parsed["loads"]),
             len(parsed["heap"]), len(parsed["bitmaps"])))
    return summary


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("mode", choices=["run", "growth", "gate", "slowgrowth"])
    ap.add_argument("--bin", default=os.path.join(
        ROOT, "..", "applytest", "upstream", "netsurf", "nsvita-sim"))
    ap.add_argument("--out", required=True)
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--steps", type=int, default=60)
    ap.add_argument("--pages", default=None, help="comma list for growth")
    ap.add_argument("--rounds", type=int, default=10)
    ap.add_argument("--http-port", type=int, default=0)
    ap.add_argument("--slow-port", type=int, default=0)
    ap.add_argument("--remote-port", type=int, default=0)
    ap.add_argument("--timeout", type=int, default=900)
    ap.add_argument("--pause", type=int, default=0,
                    help="wait MS after each done (growth only)")
    ap.add_argument("--done-ms", type=int, default=30000,
                    help="done timeout in growth modes")
    ap.add_argument("--margin-kib", type=int, default=GATE_MARGIN_KIB)
    ap.add_argument("--margin-bm", type=int, default=GATE_MARGIN_BM)
    a = ap.parse_args(argv)
    a.out = os.path.abspath(a.out)

    http_port = a.http_port or free_port()
    slow_port = a.slow_port or free_port()
    remote_port = a.remote_port or free_port()
    if a.mode == "run":
        argv_url, lines, navs = gen_random(a.seed, a.steps, http_port,
                                           slow_port)
    elif a.mode in ("growth", "slowgrowth"):
        if not a.pages:
            ap.error("%s needs --pages" % a.mode)
        argv_url, lines, navs = gen_growth(
            a.pages.split(","), a.rounds, http_port, pause=a.pause,
            slow_port=slow_port if a.mode == "slowgrowth" else 0,
            done_ms=a.done_ms)
    else:  # gate
        argv_url, lines, navs = gen_growth(GATE_PAGES, 3, http_port,
                                           back_forward=True,
                                           pause=GATE_PAUSE_MS)

    with Servers(http_port, slow_port):
        rc = run_sim(a.bin, a.out, argv_url, lines, remote_port, a.timeout)
    parsed = parse_log(a.out)
    summary = report(a.out, rc, navs, parsed,
                     {"mode": a.mode, "seed": a.seed,
                      "http_port": http_port, "slow_port": slow_port})

    if a.mode in ("growth", "slowgrowth"):
        pages = gen_growth_pages(a)
        print("round page heap KiB bitmaps live/KB phases ms")
        for k, e in enumerate(parsed["loads"]):
            print("%d %s %s %s %s" % (
                k // len(pages), e["url"].rsplit("/", 1)[-1],
                e["heap"], e["bitmaps"], e["ms"]))
        return 0 if rc == 0 else 1

    if a.mode == "gate":
        # Loads in order: 20 per round, plus 4 back/forward loads between
        # rounds (pages[-2], pages[-3], pages[-2], pages[-1]). Round 2
        # and round 3 are therefore not at fixed offsets, so walk the
        # expected sequence and take the matching load for each page.
        n = len(GATE_PAGES)
        loads = parsed["loads"]
        # Scan for the 20-page sequence three times, skipping any
        # loads in between (back/forward to a cached page fires
        # `phases load` only sometimes, and then for a page already
        # seen). Matching by page order keeps each round's entry
        # on that page.
        by_round = {0: [], 1: [], 2: []}
        li = 0
        for rnd in range(3):
            for want in GATE_PAGES:
                while li < len(loads) and \
                        loads[li]["url"].rsplit("/", 1)[-1] != want:
                    li += 1
                if li >= len(loads):
                    break
                by_round[rnd].append(loads[li])
                li += 1
        ok = rc == 0 and parsed["last_title"] == GATE_LAST_TITLE
        if all(len(by_round[r]) == n for r in by_round):
            dhs = [by_round[2][i]["heap"] - by_round[1][i]["heap"]
                   for i in range(n)]
            dbms = [by_round[2][i]["bitmaps"][0] -
                    by_round[1][i]["bitmaps"][0] for i in range(n)]
            # Means, not maxima: a 300 ms clean_pages sweep landing
            # between the rounds' measurements dips one page's
            # reading by megabytes (2631 KiB observed) without any
            # growth. Real growth lifts every page, so the mean
            # catches it and the dip does not.
            mean_h = sum(dhs) / len(dhs)
            mean_b = sum(dbms) / len(dbms)
            print("gate: round3 vs round2 mean heap diff %.0f KiB "
                  "(max %d, margin %d), mean bitmap diff %.1f live "
                  "(max %d, margin %d)" %
                  (mean_h, max(dhs), a.margin_kib, mean_b, max(dbms),
                   a.margin_bm))
            # Bitmap KB is not compared: a destroyed thumbnail's extent
            # stays ST_LIVE until the next frame retires it, so KB at
            # `page done` is 0 or one thumbnail (47 KB) either way.
            ok = ok and mean_h <= a.margin_kib and mean_b <= a.margin_bm
        else:
            print("gate: matched rounds %s, want %d each"
                  % ({r: len(v) for r, v in by_round.items()}, n))
            ok = False
        print("gate: last title %r (want %r)" %
              (parsed["last_title"], GATE_LAST_TITLE))
        print("gate: %s" % ("PASS" if ok else "FAIL"))
        return 0 if ok else 1
    return 0 if rc == 0 else 1


def gen_growth_pages(a):
    return GATE_PAGES if a.mode == "gate" else a.pages.split(",")


if __name__ == "__main__":
    sys.exit(main())
