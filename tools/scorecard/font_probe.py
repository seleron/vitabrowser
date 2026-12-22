#!/usr/bin/env python3
"""Prove the Vita-fonts reference config (unit 695) changes what
Chromium measures, and that web fonts still load.

Launches headless Chromium twice at the scorecard's 960x544 / UA:

  * host: no FONTCONFIG_FILE (the host's full font set)
  * vita: FONTCONFIG_FILE rendered by scorecard.make_vita_fonts_conf()
          (only the 14 faces the Vita ships; fonts.conf)

and measures, with canvas measureText at 16px, the width of one string
under several font-family lists. Under the Vita config "Ubuntu,
sans-serif" must measure exactly like "DejaVu Sans" and "sans-serif";
under the host config it must measure narrower (host Ubuntu-R.ttf).
The generics must map to their DejaVu families under both configs,
except that the host may pick other families for serif/monospace when
they are installed -- so only the Ubuntu/sans-serif assertions are
checked on the host side.

Web fonts: a tiny local HTTP server serves a real TTF (the host's
Ubuntu-R.ttf, found via fc-list) as an @font-face. document.fonts.load
must succeed and the ProbeWeb width must equal the host Ubuntu width
in BOTH modes -- a @font-face face is fetched by Chromium directly,
fontconfig never sees it, so the Vita config must not block it.

Exit 0 = all assertions hold. --config PATH substitutes PATH for the
generated Vita config (e.g. --config /etc/fonts/fonts.conf to prove
the probe bites: it then fails).
"""

import argparse
import functools
import http.server
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import scorecard  # noqa: E402

STRING = "The quick brown fox jumps over the lazy dog 1234567890"
CASES = [
    "Ubuntu, sans-serif",
    "DejaVu Sans",
    "sans-serif",
    "Cantarell, Ubuntu, Roboto, sans-serif",
    "Arial, sans-serif",
    "DejaVu Serif, serif",
    "Georgia, serif",
    "DejaVu Sans Mono, monospace",
    "Courier New, monospace",
]
MEASURE_JS = r"""
([string, cases]) => {
  var c = document.createElement('canvas').getContext('2d');
  var out = {};
  for (const fam of cases) {
    c.font = '16px ' + fam;
    out[fam] = c.measureText(string).width;
  }
  return out;
}
"""


def host_ubuntu_path():
    out = subprocess.run(["fc-list", "-f", "%{file}\n", ":family=Ubuntu"],
                         capture_output=True, text=True).stdout.splitlines()
    for line in out:
        if os.path.basename(line.strip()) == "Ubuntu-R.ttf":
            return line.strip()
    for line in out:
        if os.path.isfile(line.strip()):
            return line.strip()
    raise SystemExit("font_probe: no Ubuntu TTF found via fc-list")


def webfont_check(page, base_url):
    return page.evaluate(
        """async (base) => {
          var style = document.createElement('style');
          style.textContent = '@font-face { font-family: ProbeWeb; '
            + 'src: url(' + base + '/probe.ttf); }';
          document.head.appendChild(style);
          var loaded = await document.fonts.load('16px "ProbeWeb"');
          var ok = document.fonts.check('16px "ProbeWeb"');
          var c = document.createElement('canvas').getContext('2d');
          c.font = '16px "ProbeWeb"';
          return {loaded: loaded.length, check: ok,
                  width: c.measureText(%s).width};
        }""" % json.dumps(STRING), base_url)


def run_mode(pw, label, launch_env, web_base):
    b = pw.chromium.launch(env=launch_env) if launch_env else \
        pw.chromium.launch()
    try:
        ctx = b.new_context(viewport={"width": scorecard.W,
                                      "height": scorecard.H},
                            user_agent=scorecard.UA, locale="en-IE")
        p = ctx.new_page()
        p.set_content("<!doctype html><body></body>")
        widths = p.evaluate(MEASURE_JS, [STRING, CASES])
        web = webfont_check(p, web_base) if web_base else None
        ctx.close()
    finally:
        b.close()
    return {"widths": widths, "webfont": web}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", default="",
                    help="use this FONTCONFIG_FILE instead of the "
                         "generated Vita config (disarm check)")
    ap.add_argument("--json", default="",
                    help="also write the raw results JSON here")
    a = ap.parse_args()

    web_dir = tempfile.mkdtemp(prefix="fontprobe-web-")
    server = None
    try:
        ubuntu = host_ubuntu_path()
        os.symlink(ubuntu, os.path.join(web_dir, "probe.ttf"))
        class Handler(http.server.SimpleHTTPRequestHandler):
            def end_headers(self):
                # @font-face from another origin needs CORS
                self.send_header("Access-Control-Allow-Origin", "*")
                super().end_headers()
        handler = functools.partial(Handler, directory=web_dir)
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        web_base = "http://127.0.0.1:%d" % server.server_address[1]

        stage = None
        if a.config:
            vita_env = dict(os.environ, FONTCONFIG_FILE=a.config)
        else:
            conf, stage, found, missing = scorecard.make_vita_fonts_conf()
            print("vita config: %s (%d/%d faces, missing=%s)"
                  % (conf, len(found), len(scorecard.FACE_FILES), missing))
            vita_env = dict(os.environ, FONTCONFIG_FILE=conf)

        from playwright.sync_api import sync_playwright
        with sync_playwright() as pw:
            host = run_mode(pw, "host", None, web_base)
            vita = run_mode(pw, "vita", vita_env, web_base)
        if stage:
            shutil.rmtree(stage, ignore_errors=True)

        results = {"string": STRING, "host": host, "vita": vita,
                   "probe_ttf": ubuntu}
        if a.json:
            with open(a.json, "w") as f:
                json.dump(results, f, indent=1)

        def close(x, y):
            return abs(x - y) < 0.01

        v, h = vita["widths"], host["widths"]
        failures = []
        # Vita config: unknown families fall back to DejaVu Sans.
        for fam in ("Ubuntu, sans-serif",
                    "Cantarell, Ubuntu, Roboto, sans-serif",
                    "Arial, sans-serif"):
            if not close(v[fam], v["DejaVu Sans"]):
                failures.append("vita: %r width %.2f != DejaVu Sans %.2f"
                                % (fam, v[fam], v["DejaVu Sans"]))
            if not close(v[fam], v["sans-serif"]):
                failures.append("vita: %r width %.2f != sans-serif %.2f"
                                % (fam, v[fam], v["sans-serif"]))
        if not close(v["DejaVu Serif, serif"], v["Georgia, serif"]):
            failures.append("vita: serif families differ: %.2f vs %.2f"
                            % (v["DejaVu Serif, serif"], v["Georgia, serif"]))
        if not close(v["DejaVu Sans Mono, monospace"],
                     v["Courier New, monospace"]):
            failures.append("vita: monospace families differ: %.2f vs %.2f"
                            % (v["DejaVu Sans Mono, monospace"],
                               v["Courier New, monospace"]))
        # Host config: the premise -- Ubuntu really is narrower there.
        if not h["Ubuntu, sans-serif"] < h["DejaVu Sans"] - 1.0:
            failures.append("host: Ubuntu width %.2f not < DejaVu Sans %.2f"
                            % (h["Ubuntu, sans-serif"], h["DejaVu Sans"]))
        # Web fonts load in both modes and match the same TTF.
        for label, res in (("host", host), ("vita", vita)):
            w = res["webfont"]
            if not w or not w["check"] or w["loaded"] < 1:
                failures.append("%s: webfont did not load: %s" % (label, w))
            # Same TTF, but a downloaded @font-face face renders
            # through a different hinting path than a fontconfig
            # system font, so allow 2%: it must be near Ubuntu and
            # clearly not the DejaVu fallback.
            elif abs(w["width"] - h["Ubuntu, sans-serif"]) > 0.02 * h["Ubuntu, sans-serif"] \
                    or close(w["width"], h["DejaVu Sans"]):
                failures.append("%s: webfont width %.2f not near host Ubuntu %.2f (DejaVu %.2f)"
                                % (label, w["width"], h["Ubuntu, sans-serif"], h["DejaVu Sans"]))

        print(json.dumps(results, indent=1))
        if failures:
            print("FONT PROBE FAIL")
            for f_ in failures:
                print("  -", f_)
            return 1
        print("FONT PROBE PASS")
        return 0
    finally:
        if server:
            server.shutdown()
            server.server_close()
        shutil.rmtree(web_dir, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
