#!/usr/bin/env python3
"""VitaBrowser scorecard: real sites, measured against real Chrome.

Every site in sites.tsv is loaded twice: in the Vita simulator (the same
frontend and engine as the VPK) and in headless Chromium at the Vita's
960x544 with the Vita's user agent. Per site:

  state    loaded / timeout / crash (a crash scores 0)
  time     seconds to "Done" in the simulator
  errors   distinct JS exceptions in the engine log (Chrome's page errors
           shown beside them: the page's own noise is not our bug)
  text     recall of Chrome's visible words: of the 400 most frequent
           words Chrome shows, the share our document holds
  visual   first-screen similarity: structure (where the ink is, 16 px
           blocks) and tone (8 px block means), 0..1
  score    100 * (0.15 loaded + 0.45 text + 0.40 visual)

Scores are only comparable run to run on the same machine and day (live
sites change), so a run also writes the reference it used; --reuse-ref
keeps Chrome's side fixed while the browser changes.

A site's optional fourth sites.tsv column lists hosts (comma-separated,
subdomains included) blocked on BOTH sides: the simulator's user
blocklist.txt and a request abort in Chromium. It is for third-party
overlays whose arrival races the screenshot or is sampled at random.
BBC's consent dialog (cdn.privacy-mgmt.com) loaded in Chrome every time
but in the simulator only sometimes, and its "Help us improve!" survey
invite (edigitalsurvey.com) picks a random share of visits, so the same
build scored anywhere from ~75 to ~90 run to run. Wikipedia's fundraising
banner (meta.wikimedia.org Special:BannerLoader) is likewise shown to a
random share. Host blocking cannot reach first-party experiments; mobile
Wikipedia's occasional image carousel (Chrome side) remains.

Usage:
  tools/scorecard/scorecard.py --out DIR [--only a,b] [--reuse-ref DIR]
      [--jobs 4] [--settle 15000] [--baseline DIR/scores.json]
      [--host-fonts]

Reference captures use only the fonts the Vita ships (unit 695): the
reference Chromium is launched with FONTCONFIG_FILE pointing at a
rendering of tools/scorecard/fonts.conf whose only <dir> holds symlinks
to the 14 faces of frontends/vita/text.c face_files[]. Page font lists
naming "Ubuntu" therefore fall back to DejaVu Sans, as they do on the
Vita, instead of picking up the host's Ubuntu. Web fonts (@font-face)
still load: Chromium fetches them directly, fontconfig only sees
system fonts. --host-fonts turns this off for comparison runs.

Needs: an nsvita-sim build (tools/run-vita-sim.sh or the simbuild), the
simulator's app0: tree ($WORK/vita-sim/run/app0:), python3 + numpy, and
playwright (Chromium) for the reference side.
"""

import argparse
import concurrent.futures
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import time
import zlib

import tempfile

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
WORK = os.environ.get("WORK", os.path.expanduser("<WORK>/vitabrowser-work"))
SIM = os.path.join(WORK, "applytest/upstream/netsurf/nsvita-sim")
BLOCK = {}	# site name -> hosts blocked on both sides (sites.tsv col 4)
APP0 = os.path.join(WORK, "vita-sim/run/app0:")
UA = ("Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 (KHTML, like "
      "Gecko) Chrome/140.0.0.0 Mobile Safari/537.36")
W, H = 960, 544
# the simulator's frame: a 20 px title bar on top, a 22 px HUD below.
# Both are translucent OVERLAYS drawn over the page (draw_overlay in
# frontends/vita/main.c): page row y is frame row y, as in Chrome's
# 960x544 shot. So the same rows, 20..522, are compared on both sides
# (2026-12-21: Chrome's rows 0..502 were compared before, every page
# 20 px out of line, which the 16 px ink blocks punish hard).
SIM_TOP, SIM_BOTTOM = 20, 522

# Text extraction, the same function on both sides. Our engine may lack
# innerText; textContent then stands in (it over-counts script text, which
# can only raise recall, never lower it).
TEXT_JS = r"""
(function () {
  var b = document.body; if (!b) return '';
  var t = '';
  try { t = b.innerText; } catch (e) { }
  if (typeof t !== 'string' || !t) { try { t = b.textContent || ''; } catch (e) { t = ''; } }
  return String(t).replace(/\s+/g, ' ').slice(0, 30000);
})()
"""

SIM_EVAL_JS = r"""
setTimeout(function () {
  var t = """ + TEXT_JS.strip() + r""";
  var n = Math.ceil(t.length / 240);
  console.log('VBTXTN ' + n + ' ' + t.length + ' ' + location.href);
  for (var i = 0; i < n; i++) console.log('VBTXT' + i + ' ' + t.slice(i * 240, i * 240 + 240));
}, 10);
"""


# ---- PNG (8-bit RGB/RGBA, non-interlaced) ------------------------------

def read_png(path):
    with open(path, "rb") as f:
        data = f.read()
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError("not a PNG: " + path)
    pos, idat, w = 8, [], None
    while pos < len(data):
        n, typ = struct.unpack(">I4s", data[pos:pos + 8])
        body = data[pos + 8:pos + 8 + n]
        if typ == b"IHDR":
            w, h, depth, ctype, _, _, inter = struct.unpack(">IIBBBBB", body)
            if depth != 8 or ctype not in (2, 6) or inter:
                raise ValueError("unsupported PNG %s" % path)
            bpp = 3 if ctype == 2 else 4
        elif typ == b"IDAT":
            idat.append(body)
        elif typ == b"IEND":
            break
        pos += 12 + n
    raw = zlib.decompress(b"".join(idat))
    stride = w * bpp
    out = np.zeros((h, stride), dtype=np.uint8)
    prev = np.zeros(stride, dtype=np.int32)
    for y in range(h):
        ft = raw[y * (stride + 1)]
        line = np.frombuffer(raw, dtype=np.uint8, count=stride,
                             offset=y * (stride + 1) + 1).astype(np.int32)
        if ft == 0:
            cur = line
        elif ft == 2:
            cur = (line + prev) & 0xff
        else:
            cur = np.zeros(stride, dtype=np.int32)
            for i in range(stride):
                a = cur[i - bpp] if i >= bpp else 0
                b = prev[i]
                c = prev[i - bpp] if i >= bpp else 0
                if ft == 1:
                    p = a
                elif ft == 3:
                    p = (a + b) >> 1
                else:
                    pa, pb, pc = abs(b - c), abs(a - c), abs(a + b - 2 * c)
                    p = a if pa <= pb and pa <= pc else (b if pb <= pc else c)
                cur[i] = (line[i] + p) & 0xff
        out[y] = cur
        prev = cur
    img = out.reshape(h, w, bpp)[:, :, :3]
    return img


def gray(img):
    return (0.299 * img[:, :, 0] + 0.587 * img[:, :, 1] +
            0.114 * img[:, :, 2]).astype(np.float32)


def blocks(g, s):
    h, w = (g.shape[0] // s) * s, (g.shape[1] // s) * s
    return g[:h, :w].reshape(h // s, s, w // s, s)


def visual_similarity(ours, ref):
    """0..1: where the ink is (IoU of 16 px blocks that are not flat
    background) and the tone (8 px block means)."""
    a, b = gray(ours), gray(ref)
    h = min(a.shape[0], b.shape[0])
    a, b = a[:h, :W], b[:h, :W]
    ta, tb = blocks(a, 8).mean(axis=(1, 3)), blocks(b, 8).mean(axis=(1, 3))
    tone = 1.0 - float(np.abs(ta - tb).mean()) / 255.0
    ia = blocks(a, 16).std(axis=(1, 3)) > 6.0
    ib = blocks(b, 16).std(axis=(1, 3)) > 6.0
    union = np.logical_or(ia, ib).sum()
    iou = float(np.logical_and(ia, ib).sum()) / union if union else 1.0
    return round(0.6 * iou + 0.4 * tone, 3)


# ---- words ------------------------------------------------------------

WORD = re.compile(r"[a-z0-9À-ɏ]{3,}")


def top_words(text, n=400):
    counts = {}
    for w in WORD.findall(text.lower()):
        counts[w] = counts.get(w, 0) + 1
    return [w for w, _ in sorted(counts.items(), key=lambda kv: -kv[1])[:n]]


def recall(ref_text, our_text):
    ref = top_words(ref_text)
    if not ref:
        return None
    ours = set(WORD.findall(our_text.lower()))
    return round(sum(1 for w in ref if w in ours) / len(ref), 3)


# ---- the simulator side -----------------------------------------------

ERR_RE = re.compile(r"(unhandled rejection|THREW|timer exc|job exc|"
                    r"exec module done ok=0|LIFE js exc|script exc|"
                    r"handler exc|qjs FATAL)")
DONE_RE = re.compile(r"gw status: Done \((\d+(?:\.\d+)?)s\)")
JSERR_RE = re.compile(r"(TypeError|ReferenceError|SyntaxError|RangeError|"
                      r"InternalError): [^\[|]{0,80}")


# how long the script's "ready" may wait past the settle (patch 435)
READY_MAX_MS = 60000
_HAS = {}


def sim_has(sim, words):
    """Whether this nsvita-sim knows a script command, told by what it
    prints: an older binary exits 7 on an unknown command, so A/B runs
    against one leave it out."""
    if (sim, words) not in _HAS:
        try:
            with open(sim, "rb") as f:
                _HAS[sim, words] = words in f.read()
        except OSError:
            _HAS[sim, words] = False
    return _HAS[sim, words]


def retain_latest(out_root, keep=10):
    """Drop old run dirs in out_root, keeping the last `keep` units.

    Run dirs are named by unit: c21-NNN (census) or NNN (A/B arms).
    Anything else (arms, bin, ...) is untouched. A no-op while there are
    at most `keep` units, so a fresh score root loses nothing."""
    units = {}
    for entry in os.listdir(out_root):
        p = os.path.join(out_root, entry)
        if not os.path.isdir(p):
            continue
        m = re.fullmatch(r"(?:c\d+-)?(\d+)", entry)
        if m:
            units[entry] = int(m.group(1))
    if len(units) <= keep:
        return
    cutoff = max(units.values()) - (keep - 1)
    for entry in sorted(e for e, u in units.items() if u < cutoff):
        shutil.rmtree(os.path.join(out_root, entry), ignore_errors=True)


def remote_port_base():
    """Base of the simulator's remote-control ports, one per job slot.

    The old fixed 45300 + slot collided with pi sandbox 1's httpd (45300)
    and with every other sandbox running a scorecard at the same time
    (2026-12-22: a sandbox gate failed on "cannot listen"). A sandbox's
    env.sh exports REMOTE_PORT; the gate uses REMOTE_PORT+1..+8 and
    run-page.sh +9, so a sandbox takes +10..+19 (jobs <= 10). Outside a
    sandbox (main tree) 46100 + slot, a range nothing else uses.
    """
    rp = os.environ.get("REMOTE_PORT")
    if rp and rp.isdigit():
        return int(rp) + 10
    return 46100


def run_sim(outdir, name, url, slot, settle, timeout, sim=None,
            env_extra=None):
    """Load one site in the simulator (sim: the nsvita-sim binary, default
    SIM) under outdir/sim/name and read its logs."""
    sim = sim or SIM
    d = os.path.join(outdir, "sim", name)
    shutil.rmtree(d, ignore_errors=True)
    data = os.path.join(d, "ux0:data", "VitaBrowser")
    os.makedirs(data)
    os.makedirs(os.path.join(d, "shots"))
    shutil.copytree(APP0, os.path.join(d, "app0:"))
    with open(os.path.join(data, "netlog.cfg"), "w") as f:
        f.write("off\n")
    if BLOCK.get(name):
        with open(os.path.join(data, "blocklist.txt"), "w") as f:
            f.write("".join(h + "\n" for h in BLOCK[name]))
    evaljs = os.path.join(d, "text.js")
    with open(evaljs, "w") as f:
        f.write(SIM_EVAL_JS)
    script = os.path.join(d, "script.txt")
    with open(script, "w") as f:
        # settle: at least `settle` ms and ~1 s without a frame; ready: the
        # page's content is also current (READY/DONE), up to READY_MAX_MS
        # more. Without it guardian, ready ~15.2 s in, met a 15 s settle
        # with no content: "sim eval: content missing", text 0 (patch 428).
        ready = ("ready %d\n" % READY_MAX_MS) if sim_has(
            sim, b"script: ready after") else ""
        # done: loaded, which a script to run needs (unit 817: wpblog, 16.2 s
        # in, was only READY: "sim eval: ... FAILED", text 0)
        if sim_has(sim, b"script: done after"):
            ready += "done 30000\n"
        f.write("settle %d\n%seval %s\nsettle 1500\nshot first\nquit\n"
                % (settle, ready, evaljs))
    env = dict(os.environ, VITA_SIM_SCRIPT=script, VITA_CSSGAP="1",
               # unit 858: every line; relstat, speedstat and profile count them
               VITA_ENGINE_LOG=os.environ.get("VITA_ENGINE_LOG", "full"),
               VITA_SIM_OUT=os.path.join(d, "shots"),
               VITA_SIM_REMOTE_PORT=str(remote_port_base() + slot))
    if env_extra:           # profile.py: LD_PRELOAD=sprof.so, SPROF_OUT
        env.update(env_extra)
    t0 = time.time()
    with open(os.path.join(d, "out.log"), "w") as log:
        try:
            p = subprocess.run([sim, url], cwd=d, env=env, stdout=log,
                               stderr=subprocess.STDOUT, timeout=timeout)
            rc = p.returncode
        except subprocess.TimeoutExpired:
            rc = "timeout"
    wall = round(time.time() - t0, 1)
    res = {"rc": rc, "wall": wall}
    out = open(os.path.join(d, "out.log"), errors="replace").read()
    crashed = rc not in (0, "timeout") or any(
        m in out for m in ("Assertion", "Segmentation", "dumped core"))
    res["state"] = "crash" if crashed else ("timeout" if rc == "timeout"
                                            else "loaded")
    done, title = None, ""
    try:
        for line in open(os.path.join(data, "log.txt"), errors="replace"):
            m = DONE_RE.search(line)
            if m and done is None:
                done = float(m.group(1))
            if "gw title: " in line:
                title = line.split("gw title: ", 1)[1].strip()
    except OSError:
        pass
    res["done_s"], res["title"] = done, title
    m = re.search(r"vitasim: script: ready (after (\d+) ms|timed out)", out)
    res["ready_ms"] = (int(m.group(2)) if m and m.group(2) else
                       "timeout" if m else None)
    chunks, errs, gaps, jsgaps = {}, set(), set(), set()
    try:
        for line in open(os.path.join(data, "netsurf.log"), errors="replace"):
            m = re.match(r"MS \[js\] VBTXT(\d+) (.*)", line.rstrip("\n"))
            if m:
                chunks[int(m.group(1))] = m.group(2)
                continue
            g = re.match(r"MS CSSGAP (\w+) ([^:]+): ?(.*)", line)
            if g:
                val = g.group(3).strip()
                head = re.split(r"[ (,]", val, 1)[0] if val else ""
                gaps.add("%s %s: %s" % (g.group(1), g.group(2), head))
                continue
            if ERR_RE.search(line):
                errs.add(line.strip()[:160])
                j = JSERR_RE.search(line)
                if j:
                    jsgaps.add(re.sub(r"'[^']*'", "'…'", j.group(0))[:90])
    except OSError:
        pass
    res["text"] = "".join(chunks[i] for i in sorted(chunks))
    res["errors"] = len(errs)
    res["cssgaps"] = sorted(gaps)
    res["jsgaps"] = sorted(jsgaps)
    res["error_samples"] = sorted(errs)[:5]
    shot = os.path.join(d, "shots", "first.png")
    res["shot"] = shot if os.path.isfile(shot) else None
    # app0: is the sim's input payload (res/fonts + testpages, ~19M per
    # site), not evidence: drop it after the run so a dump carries only
    # what the run produced (shots, logs, state, data).
    shutil.rmtree(os.path.join(d, "app0:"), ignore_errors=True)
    return res


def rescore_text(outdir, name):
    chunks = {}
    path = os.path.join(outdir, "sim", name, "ux0:data", "VitaBrowser",
                        "netsurf.log")
    for line in open(path, errors="replace"):
        m = re.match(r"MS \[js\] VBTXT(\d+) (.*)", line.rstrip("\n"))
        if m:
            chunks[int(m.group(1))] = m.group(2)
    return "".join(chunks[i] for i in sorted(chunks))


# ---- the Chrome side --------------------------------------------------

def _blocker(hosts):
    """A Playwright route handler aborting requests to hosts (and their
    subdomains), as the simulator's blocklist matches them."""
    def handle(route):
        host = route.request.url.split("/")[2].split(":")[0].lower()
        if any(host == h or host.endswith("." + h) for h in hosts):
            route.abort()
        else:
            route.continue_()
    return handle


# ---- Vita fonts for the reference (unit 695) ---------------------------

# frontends/vita/text.c face_files[], in order. The reference browser
# sees exactly these faces and no others (fonts.conf).
FACE_FILES = ("DejaVuSans.ttf", "DejaVuSans-Oblique.ttf",
              "DejaVuSans-Bold.ttf", "DejaVuSans-BoldOblique.ttf",
              "DejaVuSerif.ttf", "DejaVuSerif-Italic.ttf",
              "DejaVuSerif-Bold.ttf", "DejaVuSerif-BoldItalic.ttf",
              "DejaVuSansMono.ttf", "DejaVuSansMono-Oblique.ttf",
              "DejaVuSansMono-Bold.ttf", "DejaVuSansMono-BoldOblique.ttf",
              "DroidSansFallbackFull.ttf", "NanumGothic-Regular.ttf")


def find_face_files():
    """{basename: path} for each shipped face found on this host.

    $WORK/fonts first (the shipped bundle, where DroidSansFallbackFull
    and NanumGothic-Regular live -- they are not in the system font
    directories), then a walk of /usr/share/fonts. A face not found is
    simply absent from the staged set; the caller reports it."""
    roots = [os.path.join(WORK, "fonts"), "/usr/share/fonts"]
    found = {}
    for base in FACE_FILES:
        for root in roots:
            p = os.path.join(root, base)
            if os.path.isfile(p):
                found[base] = p
                break
            if root == "/usr/share/fonts":
                for dirpath, _, files in os.walk(root):
                    if base in files:
                        found[base] = os.path.join(dirpath, base)
                        break
            if base in found:
                break
    return found


def make_vita_fonts_conf():
    """Stage the shipped faces and render fonts.conf for them.

    Returns (conf_path, staging_dir, found, missing). The caller owns
    staging_dir: Chromium must be closed before it is removed."""
    found = find_face_files()
    stage = tempfile.mkdtemp(prefix="scfonts-")
    for base, path in found.items():
        os.symlink(path, os.path.join(stage, base))
    with open(os.path.join(HERE, "fonts.conf")) as f:
        conf = f.read().replace("@@STAGE@@", stage)
    conf_path = os.path.join(stage, "fonts.conf")
    with open(conf_path, "w") as f:
        f.write(conf)
    # Validate loudly: a malformed fonts.conf makes fontconfig fall
    # back to the system config, silently restoring the host fonts
    # (this happened once -- an illegal "--" inside an XML comment).
    if shutil.which("fc-match"):
        env = dict(os.environ, FONTCONFIG_FILE=conf_path)
        try:
            r = subprocess.run(["fc-match", "Ubuntu"], env=env,
                               capture_output=True, text=True, timeout=30)
            ok = r.returncode == 0 and os.path.basename(
                r.stdout.split(":", 1)[0].strip()) in found
        except (OSError, subprocess.TimeoutExpired):
            ok = False
        if not ok:
            shutil.rmtree(stage, ignore_errors=True)
            raise RuntimeError(
                "generated fonts.conf failed fc-match validation: %s"
                % conf_path)
    return conf_path, stage, found, [b for b in FACE_FILES
                                     if b not in found]


def run_chrome(refdir, sites, settle_ms, host_fonts=False):
    from playwright.sync_api import sync_playwright
    os.makedirs(refdir, exist_ok=True)
    out = {}
    stage = None
    launch_env = None
    if host_fonts:
        fonts_info = {"mode": "host"}
    else:
        conf_path, stage, found, missing = make_vita_fonts_conf()
        if missing:
            print("fonts: shipped face(s) not found on host, "
                  "staged without them: %s" % ", ".join(missing),
                  file=sys.stderr)
        launch_env = dict(os.environ, FONTCONFIG_FILE=conf_path)
        fonts_info = {"mode": "vita", "faces": found,
                      "missing": missing}
        print("fonts: reference uses Vita faces only (%d/%d, "
              "FONTCONFIG_FILE=%s)" % (len(found), len(FACE_FILES),
                                        conf_path), flush=True)
    try:
        with sync_playwright() as pw:
            b = pw.chromium.launch(env=launch_env) if launch_env else \
                pw.chromium.launch()
            for tier, name, url in sites:
                # the Vita is a touch screen without a mouse, and sites ask (unit 838)
                ctx = b.new_context(viewport={"width": W, "height": H}, has_touch=True,
                                    user_agent=UA, locale="en-IE")
                ctx.add_cookies([{"name": "SOCS", "value": "CAI", "domain": d,
                                  "path": "/"} for d in (".google.com",
                                                         ".youtube.com")])
                if BLOCK.get(name):
                    ctx.route("**/*", _blocker(BLOCK[name]))
                p = ctx.new_page()
                errors = []
                p.on("pageerror", lambda e: errors.append(str(e)[:160]))
                r = {"ok": False}
                try:
                    p.goto(url, wait_until="load", timeout=45000)
                    p.wait_for_timeout(min(settle_ms, 6000))
                    p.screenshot(path=os.path.join(refdir, name + ".png"))
                    r = {"ok": True, "title": p.title(),
                         "text": p.evaluate(TEXT_JS), "errors": len(errors)}
                except Exception as e:  # noqa: BLE001 -- recorded, not fatal
                    r = {"ok": False, "why": str(e)[:200]}
                out[name] = r
                ctx.close()
            b.close()
    finally:
        if stage:
            shutil.rmtree(stage, ignore_errors=True)
    with open(os.path.join(refdir, "ref.json"), "w") as f:
        json.dump(out, f)
    # Which fonts the reference saw: a --reuse-ref run inherits this
    # file's mode, so it must travel with the reference.
    with open(os.path.join(refdir, "fonts.json"), "w") as f:
        json.dump(fonts_info, f, indent=1)
    return out


# ---- report -------------------------------------------------------------

# A bot wall is not a rendering result: on Chrome's side it makes the
# reference unusable (the site is left out of the tier means), on ours it
# is reported as "blocked" (WS-F), not as a layout failure.
WALL = re.compile(r"(just a moment|unusual traffic|verify you are (a )?human|"
                  r"are you a robot|captcha|access denied|attention required|"
                  r"please enable (js|javascript)|welcome to reddit|"
                  r"if this persists, please email us|blocked by network security)",
                  re.I)


def is_wall(title, text):
    return bool(WALL.search(title or "")) or (
        len(text or "") < 1500 and bool(WALL.search(text or "")))


def score(res, ref, name, refdir):
    rr = ref.get(name, {})
    res["ref_state"] = ("missing" if not rr.get("ok") else
                        "blocked" if is_wall(rr.get("title"), rr.get("text"))
                        else "ok")
    if res["state"] == "loaded" and is_wall(res.get("title"), res.get("text")):
        res["state"] = "blocked"
    if res["state"] == "crash":
        res.update(text_recall=0.0, visual=0.0, score=0.0)
        return
    if res["ref_state"] == "blocked":
        rr = {}
    res["text_recall"] = recall(rr.get("text", ""), res["text"]) \
        if rr.get("ok") else None
    refpng = os.path.join(refdir, name + ".png")
    res["visual"] = None
    if res["shot"] and os.path.isfile(refpng):
        ours = read_png(res["shot"])[SIM_TOP:SIM_BOTTOM]
        chrome = read_png(refpng)[SIM_TOP:SIM_BOTTOM]
        res["visual"] = visual_similarity(ours, chrome)
    loaded = {"loaded": 1.0, "timeout": 0.5}.get(res["state"], 0.0)
    t = res["text_recall"] if res["text_recall"] is not None else loaded
    v = res["visual"] if res["visual"] is not None else t
    res["score"] = round(100 * (0.15 * loaded + 0.45 * t + 0.40 * v), 1)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True)
    ap.add_argument("--sites", default=os.path.join(HERE, "sites.tsv"))
    ap.add_argument("--only", default="")
    ap.add_argument("--reuse-ref", default="")
    ap.add_argument("--jobs", type=int, default=4)
    ap.add_argument("--settle", type=int, default=15000)
    ap.add_argument("--timeout", type=int, default=240)
    ap.add_argument("--baseline", default="")
    ap.add_argument("--sim", default="",
                    help="nsvita-sim binary to score (default: the staged "
                         "applytest build; an arms/NNN binary scores an old "
                         "unit against the same reference without swapping "
                         "the staged build)")
    ap.add_argument("--host-fonts", action="store_true",
                    help="reference Chromium with the host's full font "
                         "set instead of only the Vita's faces (unit 695); "
                         "for comparison runs")
    ap.add_argument("--rescore", action="store_true",
                    help="recompute scores of an existing --out run")
    a = ap.parse_args()

    sites = []
    for line in open(a.sites):
        if line.strip() and not line.startswith("#"):
            cols = line.rstrip("\n").split("\t")
            tier, name, url = cols[:3]
            sites.append((tier.strip(), name.strip(), url.strip()))
            if len(cols) > 3 and cols[3].strip():
                BLOCK[name.strip()] = [h.strip().lower() for h in
                                       cols[3].split(",") if h.strip()]
    if a.only:
        keep = set(a.only.split(","))
        sites = [s for s in sites if s[1] in keep]
    # the simulator runs in each site's directory: a relative --out made
    # its script path unreadable ("vitasim: cannot open script", every
    # site a crash)
    a.out = os.path.abspath(a.out)
    os.makedirs(a.out, exist_ok=True)

    refdir = a.reuse_ref or os.path.join(a.out, "ref")
    # a run's directory names its reference too (DIR/ref). A --reuse-ref
    # without a ref.json is an error: it used to take a fresh reference and
    # write it into that directory -- into another run's, when given one.
    if a.reuse_ref and not os.path.isfile(os.path.join(refdir, "ref.json")):
        if os.path.isfile(os.path.join(refdir, "ref", "ref.json")):
            refdir = os.path.join(refdir, "ref")
        else:
            ap.error("--reuse-ref %s: no ref.json there or in its ref/" % refdir)
    if a.reuse_ref:
        ref = json.load(open(os.path.join(refdir, "ref.json")))
    else:
        ref = run_chrome(refdir, sites, a.settle, a.host_fonts)

    results = {}
    if a.rescore:
        prev = json.load(open(os.path.join(a.out, "scores.json")))
        for tier, name, url in sites:
            r = dict(prev[name])
            try:
                r["text"] = rescore_text(a.out, name)
            except OSError:
                r["text"] = ""
            score(r, ref, name, refdir)
            results[name] = r
    with concurrent.futures.ThreadPoolExecutor(a.jobs) as ex:
        futs = {} if a.rescore else {
            ex.submit(run_sim, a.out, name, url, i % a.jobs, a.settle,
                      a.timeout, a.sim or None): (tier, name, url)
            for i, (tier, name, url) in enumerate(sites)}
        for fu in concurrent.futures.as_completed(futs):
            tier, name, url = futs[fu]
            r = fu.result()
            r.update(tier=tier, url=url)
            score(r, ref, name, refdir)
            results[name] = r
            print("%-14s %-8s ref %-7s %5s  text %-5s visual %-5s err %-3s %s" % (
                name, r["state"], r["ref_state"], r["score"], r["text_recall"],
                r["visual"], r["errors"], (r["title"] or "")[:40]),
                flush=True)

    base = json.load(open(a.baseline)) if a.baseline else {}
    lines = ["# VitaBrowser scorecard", "",
             "| tier | site | state | ref | score | Δ | text | visual | JS err (Chrome) | Done s |",
             "|---|---|---|---|---|---|---|---|---|---|"]
    tiers = {}
    for tier, name, url in sites:
        r = results[name]
        rr = ref.get(name, {})
        b = base.get(name, {}).get("score")
        delta = "" if b is None else "%+.1f" % (r["score"] - b)
        if r["ref_state"] == "ok" or r["state"] == "crash":
            tiers.setdefault(tier, []).append(r["score"])
        lines.append("| %s | [%s](%s) | %s | %s | %s | %s | %s | %s | %s (%s) | %s |" % (
            tier, name, url, r["state"], r["ref_state"], r["score"], delta,
            r["text_recall"],
            r["visual"], r["errors"], rr.get("errors", "-"), r["done_s"]))
    lines += ["", "| tier | mean score |", "|---|---|"]
    allv = []
    for tier, v in tiers.items():
        allv += v
        lines.append("| %s | %.1f |" % (tier, sum(v) / len(v)))
    lines.append("| **all** | **%.1f** |" % (sum(allv) / len(allv)))
    with open(os.path.join(a.out, "scorecard.md"), "w") as f:
        f.write("\n".join(lines) + "\n")
    # the gap census: each dropped CSS declaration / JS error message,
    # ranked by how many sites hit it
    for key, title in (("cssgaps", "CSS declarations dropped"),
                       ("jsgaps", "JavaScript errors")):
        count = {}
        for name, r in results.items():
            for g in r.get(key, []):
                count.setdefault(g, []).append(name)
        rows = sorted(count.items(), key=lambda kv: (-len(kv[1]), kv[0]))
        with open(os.path.join(a.out, key + ".md"), "w") as f:
            f.write("# %s, by number of sites\n\n| sites | gap | where |\n"
                    "|---|---|---|\n" % title)
            for g, names in rows:
                f.write("| %d | `%s` | %s |\n" % (len(names), g.replace("|", "\\|"),
                                                   ", ".join(sorted(names))))
    slim = {k: {kk: vv for kk, vv in v.items() if kk != "text"}
            for k, v in results.items()}
    with open(os.path.join(a.out, "scores.json"), "w") as f:
        json.dump(slim, f, indent=1)
    print("\n".join(lines[-(len(tiers) + 3):]))
    # retention: the score root keeps the last 10 units' run dirs only
    retain_latest(os.path.dirname(a.out))


if __name__ == "__main__":
    sys.exit(main())
