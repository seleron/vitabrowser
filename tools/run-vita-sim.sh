#!/bin/sh
# Run the Vita frontend on the build machine (no Vita hardware).
#
# Builds frontends/vita with VITA_HOST_SIM=YES -- the same sources as the
# cross build, host compiler, against the host-built patched engine -- and
# links it to tools/vita-sim/vitasim.c, a stand-in vitaSDK that rasterises
# vita2d calls in software and scripts the pad. The real device paths are
# kept: the run directory holds a directory literally named "app0:", so
# "app0:/testpages/L1-layout-basics.html" resolves on Linux exactly as it
# will on the Vita, through the frontend's own file-path table.
#
# Each bundled test page is opened in turn (the frontend's R-trigger
# handler) and its settled frame is written to $OUT/shots/page-NN.png, in
# the order of vita_test_pages[] in frontends/vita/main.c. A second run
# drives the frontend's own autotest (SQUARE), which writes the same
# ux0:data/VitaBrowser/ log and plot dumps as a Vita does; they are copied
# to $OUT/reference/ for diffing against a device run.
# See docs/phase-0/09-vita-frontend.md.
#
# Usage: WORK=<WORK>/vitabrowser-work tools/run-vita-sim.sh
#        (after tools/build-patched.sh: needs its host engine prefix)
set -e
# Under set -e a failing `a && b` list only stops the script when its LAST
# command fails, so a multi-part check that fails early would pass silently:
# every such check ends in `|| fail`.
# Unit 742: with GATE_KEEP_GOING=1 a failed check does not end the run: the
# checks after it still run, so one gate shows every failure. The run ends
# with exit status 1 all the same (at the very end of this script).
# FAILS is set once the main autotest run is over; before that, stop.
FAILS=
fail() {
	echo "  FAILED: $*"
	[ -n "${GATE_KEEP_GOING:-}" ] && [ -n "$FAILS" ] || exit 1
	echo "$*" >> "$FAILS"
}
# The local servers and the netlog receiver run in the background; a run
# that stops early (a crash, a failed check) must not leave them behind, or
# the next run's frontend finds a stale receiver on its port and mirrors
# to it instead.
HTTPD=; RX=; BG_JOBS=; SIDE_JOBS=
# Unit 403: the background runs (bg_forms, bg_slow below) record their
# httpd and simulator PIDs in $OUT/*.pids; a gate that stops early takes
# them down too.
# killtree PID...: a job, and before it everything it started (a simulator is a
# grandchild of its job, and it holds the lock below as long as it runs)
killtree() {
	local kt
	for kt in "$@"; do
		killtree $(ps -o pid= --ppid "$kt" 2>/dev/null)
		kill "$kt" 2>/dev/null || true
	done
}
trap 'killtree $SIDE_JOBS; kill $HTTPD $RX $BG_JOBS $(cat "$OUT"/*.pids 2>/dev/null) 2>/dev/null || true' EXIT
# The Vita's LAN listener (vita/remote.c) takes 8080 on the device; here
# that port may be taken, so the simulator's listener moves.
export VITA_SIM_REMOTE_PORT="${REMOTE_PORT:-31790}"
# Unit 858: the checks count lines of the engine log: all of them, none held back.
export VITA_ENGINE_LOG="${VITA_ENGINE_LOG:-full}"
ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORK="${WORK:-$HOME/vitabrowser-work}"
NS="$WORK/applytest/upstream/netsurf"
P="$WORK/applytest/prefix"
OUT="${OUT:-$WORK/vita-sim}"
# One run at a time: a run wipes $OUT's snaps / reference / run dirs as it
# starts, and two at once destroy each other (2026-12-05: a second gate
# started 16 minutes into another wiped its snapshots; the second then
# failed on the first's netlog port). The lock is held until this shell
# exits.
exec 9>"$WORK/vita-sim.lock"
if ! flock -n 9; then
	echo "FAILED: another tools/run-vita-sim.sh holds $WORK/vita-sim.lock -- wait for it" >&2
	# the trap above reads $OUT/*.pids: those are the other run's jobs
	trap - EXIT
	exit 4
fi
PAGES="${PAGES:-18}"

[ -f "$NS/frontends/vita/main.c" ] || { echo "no $NS/frontends/vita -- run tools/build-patched.sh"; exit 2; }
[ -f "$P/lib/pkgconfig/libcss.pc" ] || { echo "no host engine at $P -- run tools/build-patched.sh"; exit 2; }

mkdir -p "$OUT/shots" "$OUT/run"
# The frontend draws text with FreeType from app0:/res/fonts (vita/text.c).
[ -f "$WORK/fonts/DejaVuSans.ttf" ] || WORK="$WORK" "$ROOT/tools/fetch-fonts.sh"
# ...with the Vita's FreeType release, so text measures as on the device,
# and its curl + mbedTLS and CA bundle, so HTTPS verifies as on the device.
WORK="$WORK" "$ROOT/tools/build-host-freetype.sh"
WORK="$WORK" "$ROOT/tools/build-host-curl.sh"
WORK="$WORK" "$ROOT/tools/fetch-certs.sh"
# ...and QuickJS-ng (tools/build-quickjs.sh), whose probe the autotest runs.
WORK="$WORK" "$ROOT/tools/build-quickjs.sh" host
rm -f "$OUT"/shots/*.png

# The frontend's renderer and text engine, on their own (a 2 s host test:
# the plotter against monkey's contract, recorded streams, and text.c with
# the real FreeType and fonts). Not part of the gate until unit 649 found
# unit 648 had broken its build unnoticed. Both halves must report, and
# report every check passed.
echo "== renderer + text engine (tools/test-vita-renderer.sh) =="
OUT="$OUT/renderer-test" WORK="$WORK" "$ROOT/tools/test-vita-renderer.sh" \
	> "$OUT/renderer-test.log" 2>&1 \
	|| { tail -20 "$OUT/renderer-test.log"; fail "tools/test-vita-renderer.sh (log: $OUT/renderer-test.log)"; }
RT=$(grep -E '^[0-9]+/[0-9]+ checks passed$' "$OUT/renderer-test.log" || true)
echo "$RT" | sed 's/^/  /'
[ "$(echo "$RT" | grep -c .)" = 2 ] \
	&& [ -z "$(echo "$RT" | awk -F'[/ ]' '$1 != $2')" ] \
	|| fail "tools/test-vita-renderer.sh: want two all-passed summaries (plotter, text)"

echo "== stand-in SDK =="
gcc -std=c99 -D_DEFAULT_SOURCE -O2 -g -Wall -Wextra -Wno-unused-parameter -Werror \
	-I"$ROOT/tools/vita-stub" \
	-c "$ROOT/tools/vita-sim/vitasim.c" -o "$OUT/vitasim.o"
rm -f "$OUT/libvitasim.a"
ar rcs "$OUT/libvitasim.a" "$OUT/vitasim.o"

# libparserutils as the Vita builds it (tools/build-vita.sh): without the
# iconv input filter, since the stand-in libc has no iconv either. Kept in
# its own prefix, searched first, so the host nsmonkey build is untouched.
# If this overlay ever stops being linked, no page can load in the
# simulator -- the run below fails loudly rather than passing by accident.
echo "== libparserutils overlay (WITHOUT_ICONV_FILTER) =="
OV="$OUT/overlay"
rm -rf "$OV"
# Built from a private copy: the staged tree's object directory belongs to
# the host nsmonkey build, and make would happily reinstall its iconv objects.
rm -rf "$OUT/src-parserutils"
cp -r "$WORK/applytest/upstream/libparserutils" "$OUT/src-parserutils"
rm -rf "$OUT"/src-parserutils/build-*
( cd "$OUT/src-parserutils" && \
  CFLAGS="-I$ROOT/compat -include macsurf_lib_decls.h -DWITHOUT_ICONV_FILTER" \
  PKG_CONFIG_PATH="$P/lib/pkgconfig" \
  make install PREFIX="$OV" NSSHARED="$P/share/netsurf-buildsystem" \
    WARNFLAGS=-Wall > "$OUT/overlay.log" 2>&1 ) \
  || { echo "  overlay FAILED"; grep -m3 error "$OUT/overlay.log"; exit 1; }
if nm "$OV/lib/libparserutils.a" | grep -q " U iconv_open"; then
	echo "  overlay still uses iconv"; exit 1
fi

echo "== frontends/vita, host simulator build =="
# Same core flags as tools/build-patched.sh's nsmonkey build.
export PKG_CONFIG_PATH="$WORK/host-curl/lib/pkgconfig:$WORK/host-freetype/lib/pkgconfig:$WORK/host-brotli/lib/pkgconfig:$OV/lib/pkgconfig:$P/lib/pkgconfig"
export CFLAGS="-I$P/include/libutf8proc -I$ROOT/compat \
-include macsurf_core_decls.h -Wno-error=unused-variable -Wno-error=comment -Wno-error=nested-externs -Wno-error=redundant-decls -Wno-error=missing-prototypes -Wno-error=implicit-function-declaration -Wno-error=int-conversion -DVITABROWSER_ENGINE_TRACE"
rm -f "$NS/nsvita-sim"	# the overlay changed under it; force the relink
# The overlay's -L must come first on the link line. PKG_CONFIG_PATH order
# is not enough: pkgconf (1.8, Ubuntu 24.04) emits the engine prefix's -L
# before the overlay's, so the link took the prefix's iconv libparserutils,
# whose iconv_open always fails against the stand-in libc -- every page
# died with BADENCODING and the L1-vs-NET comparisons below passed on two
# blank pages. LDFLAGS from the environment is kept by the frontend
# Makefile's `+=`, ahead of everything pkg-config adds.
export LDFLAGS="-L$OV/lib${LDFLAGS:+ $LDFLAGS}"
( cd "$NS" && make TARGET=vita VITA_HOST_SIM=YES \
	VITA_SIM_INCLUDE="$ROOT/tools/vita-stub" VITA_SIM_LIB="$OUT/libvitasim.a" \
	VITA_SIM_QUICKJS="$WORK/host-quickjs" \
	-j4 > "$OUT/build.log" 2>&1 ) \
  || { echo "  build FAILED"; grep -m8 -E ' error: |Werror=|undefined reference|\*\*\*' "$OUT/build.log"; exit 1; }
echo "  nsvita-sim ok"

echo "== app0: bundle =="
A="$OUT/run/app0:"
rm -rf "$A"
mkdir -p "$A/res" "$A/testpages"
rm -rf "$OUT/run/ux0:data"
mkdir -p "$OUT/run/ux0:data/VitaBrowser"
# No network mirror for the screenshot run (and it tests netlog.cfg "off").
echo off > "$OUT/run/ux0:data/VitaBrowser/netlog.cfg"
for f in default.css quirks.css adblock.css internal.css Messages \
	 welcome.html credits.html licence.html blocklist.txt; do
	cp -L "$NS/frontends/vita/res/$f" "$A/res/$f"
done
cp "$ROOT"/testpages/pages/* "$A/testpages/"

# The network pages' servers (tools/vita-sim/httpd.py): a throwaway test CA,
# a certificate for 127.0.0.1 signed by it, and a rogue self-signed one.
# The simulator's ca-bundle.pem is Mozilla's plus the test CA.
T="$OUT/tls"
rm -rf "$T"; mkdir -p "$T"
( cd "$T" && \
  openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.pem \
    -days 30 -subj "/CN=VitaBrowser simulator test CA" \
    -addext "basicConstraints=critical,CA:TRUE" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" && \
  openssl req -newkey rsa:2048 -nodes -keyout leaf.key -out leaf.csr \
    -subj "/CN=127.0.0.1" && \
  printf 'subjectAltName=IP:127.0.0.1,DNS:localhost\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n' > leaf.ext && \
  openssl x509 -req -in leaf.csr -CA ca.pem -CAkey ca.key -CAcreateserial \
    -out leaf.pem -days 30 -extfile leaf.ext && \
  openssl req -x509 -newkey rsa:2048 -nodes -keyout rogue.key -out rogue.pem \
    -days 30 -subj "/CN=127.0.0.1" -addext "subjectAltName=IP:127.0.0.1" \
  ) > "$OUT/tls.log" 2>&1 || { echo "  test certificates FAILED"; cat "$OUT/tls.log"; exit 1; }
cat "$WORK/certs/ca-bundle.pem" "$T/ca.pem" > "$A/res/ca-bundle.pem"
mkdir -p "$A/res/fonts"
cp "$WORK"/fonts/*.ttf "$WORK"/fonts/LICENSE-*.txt "$A/res/fonts/"
# Unit 548: the fallback faces' coverage table in the frontend must be the
# shipped fonts' own charmaps -- regenerate it from them and compare.
gcc -O2 -o "$OUT/gen-font-coverage" "$ROOT/tools/gen-font-coverage.c" \
	$(PKG_CONFIG_PATH="$WORK/host-freetype/lib/pkgconfig:$WORK/host-brotli/lib/pkgconfig" pkg-config --cflags --libs --static freetype2) \
	&& "$OUT/gen-font-coverage" "$WORK/fonts" "$OUT/font_coverage.h" \
		DroidSansFallbackFull.ttf NanumGothic-Regular.ttf 2>/dev/null \
	&& cmp -s "$OUT/font_coverage.h" "$NS/frontends/vita/font_coverage.h" \
	|| { echo "  frontends/vita/font_coverage.h is not the shipped fonts' coverage (tools/gen-font-coverage.c)"; exit 1; }

echo "== run: $PAGES pages (in the background; checked after the autotest) =="
# Started on the first test page (the Vita starts on its home page), so
# page-00.png is L1 as before. Patch 666 (gate time): it runs beside the
# autotest, in its own run directory with its own LAN-listener port (it
# used to hold $OUT/run, 21 s before anything else could start).
SR="$OUT/shotrun"
rm -rf "$SR"; mkdir -p "$SR/ux0:data/VitaBrowser"
ln -s "$OUT/run/app0:" "$SR/app0:"
echo off > "$SR/ux0:data/VitaBrowser/netlog.cfg"
( cd "$SR" && VITA_SIM_OUT="$OUT/shots" VITA_SIM_PAGES="$PAGES" \
	VITA_SIM_REMOTE_PORT=$((VITA_SIM_REMOTE_PORT + 9)) \
	exec timeout 300 "$NS/nsvita-sim" file:///app0:/testpages/L1-layout-basics.html \
	> "$SR/stdout.log" 2>&1 ) &
SHOT_JOB=$!
echo "$SHOT_JOB" > "$OUT/shotrun.pids"

# A window's first page joins its session history only when it is ready,
# and its scripts may read history.length while it parses: that walked the
# empty history (m.youtube.com, SIGSEGV; patch 231). Started ON the page,
# so it is the window's first; the page puts the length in its title.
echo "== history.length while a window's first page parses =="
HF="$OUT/histfirst"
rm -rf "$HF"; mkdir -p "$HF/ux0:data/VitaBrowser"
cp -r "$A" "$HF/"
echo off > "$HF/ux0:data/VitaBrowser/netlog.cfg"
hrc=0
( cd "$HF" && VITA_SIM_OUT="$HF" VITA_SIM_PAGES=1 \
	timeout 120 "$NS/nsvita-sim" file:///app0:/testpages/JS-history-first.html \
	> "$HF/stdout.log" 2>&1 ) || hrc=$?
hft=$(sed -n 's/.*gw title: \(HISTFIRST .*\)/\1/p' "$HF/ux0:data/VitaBrowser/log.txt" 2>/dev/null | tail -1)
echo "  JS-history-first: exit $hrc, title ${hft:-none} (Chromium: HISTFIRST 1)"
[ "$hrc" -eq 0 ] && [ "$hft" = "HISTFIRST 1" ] || fail "history.length on a window's first page"

# Unit 403 (gate efficiency): the scriptless form submissions and the
# Vita's-pace autotest share nothing with the main autotest while they run
# (own directories, own httpd and LAN-listener ports; their checks read the
# main run's dumps only after both finish), so they start here and are
# waited for at their own sections. GATE_SERIAL=1 runs them in place, one
# after another, as before. HP is the main run's httpd port (set below).
HP="${HTTPD_PORT:-31700}"
# The background runs' TCP ports sit BELOW Linux's ephemeral range
# (32768-60999 here): a listener inside it can lose its port to any
# outgoing connection that happens to be using it as a local port at that
# moment (the frontend's listener has SO_REUSEADDR, which covers TIME_WAIT,
# not live sockets). Seen: "remote: cannot listen on :45182, errno 98" and
# the slow run's interaction 45/52. The main run's own ports (31700-31702,
# 31790-31799) moved down as well in unit 742: 45280 and 45180 were lost
# that way in two gates of one day.
SLOW_HP="${SLOW_HTTPD_PORT:-31290}"; SLOW_REMOTE="${SLOW_REMOTE_PORT:-31182}"
FORMS_HP="${FORMS_HTTPD_PORT:-31300}"; FORMS_REMOTE="${FORMS_REMOTE_PORT:-31183}"
# bind_note DIR: say so when a run's LAN listener could not bind (its
# remote-control steps then fail and the summary alone does not say why)
bind_note() {
	grep -h "remote: cannot listen" "$1/ux0:data/VitaBrowser/log.txt" 2>/dev/null | \
		sed 's/^\[[^]]*\] /  LISTENER: /' || true
}
# bg_forms: the scriptless form submissions' run (checked at its section).
# Own httpd port and LAN-listener port: it may run beside the main autotest
# (unit 403).
bg_forms() {
	FS="$OUT/forms"
	rm -rf "$FS"; mkdir -p "$FS/ux0:data/VitaBrowser"
	cp -r "$OUT/run/app0:" "$FS/"
	echo off > "$FS/ux0:data/VitaBrowser/netlog.cfg"
	FU="$FS/q\"uote é.dat"
	printf 'upload line 1\r\nline 2\n\000\001\376\377 end' > "$FU"
	FB="http://127.0.0.1:$FORMS_HP"
	printf 'settle 3000\ntap 160 65\nsettle 3000\nnav %s/HTML-multipart-form.html\nsettle 3000\ntap 160 135\nsettle 3000\nnav %s/HTML-multipart-1252.html\nsettle 3000\ntap 160 65\nsettle 3000\nnav %s/HTML-multipart-upload.html\nsettle 3000\ntap 160 65\nsettle 1500\ntap 160 135\nsettle 3000\n' \
		"$FB" "$FB" "$FB" > "$FS/script.txt"
	for c in img imgnoname nosub submit button values; do
		printf 'nav %s/JS-form-submitters.html?%s\nsettle 3000\n' "$FB" "$c" >> "$FS/script.txt"
	done
	# Patch 289: a tapped Send button and a tapped link whose target is an
	# iframe (one with no src, one display:none) load there; the page stays
	# and its title lists what arrived (was: the result replaced the page)
	printf 'nav %s/JS-form-target.html?tap\nsettle 3000\ntap 160 65\nsettle 2000\ntap 160 135\nsettle 3000\n' "$FB" >> "$FS/script.txt"
	# Unit 640: scrolled down, taps on a pinned sticky header's button,
	# text field, click-handler <div> and link-wrapped <button>, and on a
	# pinned bottom bar's button (JS-sticky-tap.html; the page scrolls
	# itself 300 ms after load)
	printf 'nav %s/JS-sticky-tap.html\nsettle 3000\ntap 60 30\nsettle 1000\ntap 250 30\nsettle 1000\ntap 450 30\nsettle 1000\ntap 600 30\nsettle 2000\ntap 660 520\nsettle 2000\n' "$FB" >> "$FS/script.txt"
	# Unit 641: a submit button's form owner -- form="nope" (no owner:
	# no submit), a type-less button in no form (a plain button), and
	# form="fo" outside its form (submits it) (JS-form-owner-tap.html)
	printf 'nav %s/JS-form-owner-tap.html\nsettle 3000\ntap 70 30\nsettle 1500\ntap 220 30\nsettle 1500\ntap 370 30\nsettle 3000\n' "$FB" >> "$FS/script.txt"
	# Unit 663: MouseEvent clientX/Y are viewport coordinates -- the
	# target is tapped at the same document point (250,640) un-scrolled
	# and after the page scrolls itself to 400 (viewport 250,240),
	# with offset 40,30 from its padding edge both times
	# (JS-event-coords.html)
	printf 'nav %s/JS-event-coords.html\nsettle 3000\ntap 250 640\nsettle 1500\ntap 250 240\nsettle 1500\n' "$FB" >> "$FS/script.txt"
	# Unit 664: hit testing follows paint order -- an abspos button
	# with no z-index over a later in-flow block, a z-index:-1 button
	# under one, two abspos elements with no z-index, and a
	# z-index:1 abspos under a later relative z-index:auto block
	# (JS-hit-order.html)
	printf 'nav %s/JS-hit-order.html\nsettle 3000\ntap 120 70\nsettle 1000\ntap 120 170\nsettle 1000\ntap 150 290\nsettle 1000\ntap 130 380\nsettle 1000\ntap 120 450\nsettle 2000\n' "$FB" >> "$FS/script.txt"
	# Unit 642: "hello world" typed in one keyboard entry into a field
	# whose first `input` rebuilds it and makes <html> fixed
	# (JS-type-rebuild.html). Last: the typed text stays armed for every
	# later text field tapped.
	printf 'nav %s/JS-type-rebuild.html\nsettle 3000\ntype hello world\ntap 200 45\nsettle 3000\n' "$FB" >> "$FS/script.txt"
	# Unit 643: a 12 s CPU burn while the page parses finishes (the load
	# budget), one 33 s after load is still stopped at 8 s
	# (JS-load-budget.html; about 55 s, in this background run)
	printf 'nav %s/JS-load-budget.html\nsettle 60000\n' "$FB" >> "$FS/script.txt"
	# Unit 646: location.hash = "searching" stays in the document, reads
	# back at once, scrolls to its element and fires hashchange
	# (JS-location-hash.html; YouTube's search button)
	printf 'nav %s/JS-location-hash.html\nsettle 3000\n' "$FB" >> "$FS/script.txt"
	# Unit 647: a viewport question asked inside another broadcast's
	# walk is answered (an iframe's media queries see its own width)
	printf 'nav %s/JS-viewport-media.html\nsettle 4000\n' "$FB" >> "$FS/script.txt"
	# Unit 648: @font-face web fonts (woff over http, woff in a data:
	# URL), matched by family and unicode-range
	printf 'nav %s/JS-webfont.html\nsettle 4000\n' "$FB" >> "$FS/script.txt"
	# Unit 649: a variable WOFF2 (Brotli), drawn at two weights
	printf 'nav %s/JS-webfont-woff2.html\nsettle 4000\n' "$FB" >> "$FS/script.txt"
	# Patch 671: a variable font's opsz axis follows the font size
	printf 'nav %s/CSS-webfont-var.html\nsettle 4000\n' "$FB" >> "$FS/script.txt"
	# Unit 700: a placeholder goes with the first key and comes back when
	# the field is emptied (\b is the backspace key), in a text field and
	# a wrapped textarea; then one set by script on an idle page
	# (CSS-700-placeholder.html)
	printf 'nav %s/CSS-700-placeholder.html\nsettle 3000\ntype ab\ntap 100 45\nsettle 1000\nshot ph700-typed\ntype \b\b\ntap 100 45\nsettle 1500\nshot ph700-emptied\ntype ab\ntap 100 300\nsettle 1000\nshot ph700-atyped\ntype \b\b\ntap 100 300\nsettle 1000\nshot ph700-aemptied\n' "$FB" >> "$FS/script.txt"
	# Unit 703: :focus / :focus-visible / :focus-within follow
	# element.focus() / blur() and taps, only on the element itself;
	# form.reset() restores defaults and fires reset; a script-set value
	# fires input, a typed key fires input and change on blur. Scripts
	# are the ones the agent verified page by page (notes/f-*)
	printf 'nav %s/FORM-703-focus.html\nsettle 2500\n' "$FB" >> "$FS/script.txt"
	printf 'nav %s/FORM-703-focus-tap.html\nsettle 1500\ntap 100 60\nsettle 900\nshot t1\ntype q\ntap 340 60\nsettle 900\ntap 580 60\nsettle 900\ntap 800 300\nsettle 900\ntype xy\ntap 100 140\nsettle 900\ntap 340 140\nsettle 900\ntap 100 220\nsettle 900\nshot t7\ntap 100 60\nsettle 900\nshot t8\n' "$FB" >> "$FS/script.txt"
	printf 'nav %s/FORM-703-value.html\nsettle 2500\n' "$FB" >> "$FS/script.txt"
	printf 'nav %s/FORM-703-type.html\nsettle 1500\ntype ab\ntap 100 60\nsettle 900\ntap 800 300\nsettle 900\ntype cd\ntap 340 60\nsettle 900\ntap 800 300\nsettle 900\ntap 595 60\nsettle 900\ntype ef\ntap 100 160\nsettle 900\ntap 800 300\nsettle 900\ntap 340 160\nsettle 900\n' "$FB" >> "$FS/script.txt"
	printf 'nav %s/FORM-703-reset.html\nsettle 2500\n' "$FB" >> "$FS/script.txt"
	printf 'nav %s/FORM-703-more.html\nsettle 3000\ntap 100 420\nsettle 900\ntap 340 420\nsettle 900\n' "$FB" >> "$FS/script.txt"
	printf 'nav %s/FORM-703-reach.html\nsettle 3500\n' "$FB" >> "$FS/script.txt"
	# Unit 965: a typed character takes the placeholder away and a backspace
	# brings it back, in the rule for the label beside it
	printf 'nav %s/JS-965-formstate-tap.html\nsettle 3000\ntype a\ntap 110 45\nsettle 1500\ntype \b\ntap 110 45\nsettle 3000\n' "$FB" >> "$FS/script.txt"
	# Unit 971: a tap on a checkbox and on a radio changes the state only
	printf 'nav %s/JS-971-defattr-tap.html\nsettle 2500\ntap 110 45\nsettle 1500\ntap 110 175\nsettle 2500\n' "$FB" >> "$FS/script.txt"
	# Unit 833: taps on what is drawn in shadow trees
	printf 'nav %s/JS-833-taps.html\nsettle 3000\ntap 250 65\nsettle 1000\ntap 250 165\nsettle 1000\ntap 250 265\nsettle 1000\ntap 250 365\nsettle 1500\n' "$FB" >> "$FS/script.txt"
	# Unit 835: taps on the buttons of popovers and dialogs, beside them; back
	printf 'nav %s/JS-835-taps.html\nsettle 2500\ntap 50 60\nsettle 250\ntap 90 235\nsettle 250\ntap 400 250\nsettle 250\ntap 50 60\nsettle 250\ntap 90 235\nsettle 250\ntap 600 450\nsettle 250\ntap 50 60\nsettle 250\ntap 90 285\nsettle 250\ntap 290 60\nsettle 250\ntap 170 60\nsettle 250\ntap 480 300\nsettle 250\ntap 300 60\nsettle 250\ntap 170 60\nsettle 250\ntap 400 240\nsettle 250\ntap 410 60\nsettle 250\ntap 530 60\nsettle 250\ntap 50 60\nsettle 250\ntap 50 60\nsettle 250\ntap 700 300\nsettle 250\ntap 170 60\nsettle 250\npress L\nsettle 250\ntap 50 60\nsettle 250\ntap 90 235\nsettle 250\npress L\nsettle 250\npress L\nsettle 250\nsettle 800\n' "$FB" >> "$FS/script.txt"
	# Unit 932: a form a hidden and then removed field was in
	printf 'nav %s/JS-932-form-gone.html\nsettle 2500\ntap 100 250\nsettle 2000\n' "$FB" >> "$FS/script.txt"
	echo quit >> "$FS/script.txt"
	python3 "$ROOT/tools/vita-sim/httpd.py" --dir "$ROOT/testpages/pages" \
		--http "$FORMS_HP" > "$OUT/httpd-forms.log" 2>&1 &
	echo $! > "$OUT/forms.pids"
	sleep 1
	# Unit 930: each page is there before the script goes on (the server's
	# answer took 3.4 s once, and the tap went to the page before)
	sed -i '/^nav /a done 60000' "$FS/script.txt"
	# Gate speed: 306 s one after the other, nearly all of it waiting. The pages
	# do not depend on each other but for the text armed by "type", which each
	# part sets before its first tap on a field, so the script is cut into three
	# at two "nav" lines and each part has a simulator (and a card) of its own.
	# Their logs, in the script's order, are the log the checks read. GATE_SERIAL=1:
	# one after the other, the same three parts.
	awk -v d="$FS" 'BEGIN { p = 1 }
		/^nav .*\/JS-load-budget\.html$/ { p = 2; c++ }
		/^nav .*\/CSS-700-placeholder\.html$/ { p = 3; c++ }
		!f[p]++ && p > 1 { print "done 60000" > (d "/script" p ".txt") }
		{ print > (d "/script" p ".txt") }
		END { for (p = 1; p < 3; p++) print "quit" > (d "/script" p ".txt"); exit c != 2 }' \
		"$FS/script.txt" || { echo "the forms script is not in three parts"; return 1; }
	fpid=
	for fp in 1 2 3; do
		fd="$FS/part$fp"; mkdir -p "$fd/ux0:data/VitaBrowser"
		ln -s "$FS/app0:" "$fd/app0:"
		echo off > "$fd/ux0:data/VitaBrowser/netlog.cfg"
		( cd "$fd" && VITA_SIM_UPLOAD="$FU" VITA_SIM_SCRIPT="$FS/script$fp.txt" \
			VITA_SIM_OUT="$fd" VITA_SIM_REMOTE_PORT=$((FORMS_REMOTE + fp - 1)) \
			exec timeout 360 "$NS/nsvita-sim" \
			"$FB/HTML-multipart-form.html" > "$fd/stdout.log" 2>&1 ) &
		fpid="$fpid $!"; echo $! >> "$OUT/forms.pids"
		[ "${GATE_SERIAL:-0}" != 1 ] || wait $! || true
	done
	f_rc=0
	for fp in $fpid; do wait $fp || f_rc=$?; done
	kill $(head -1 "$OUT/forms.pids") 2>/dev/null || true
	rm -f "$OUT/forms.pids"
	for fp in 1 2 3; do
		cat "$FS/part$fp/ux0:data/VitaBrowser/log.txt" >> "$FS/ux0:data/VitaBrowser/log.txt" || f_rc=98
		cat "$FS/part$fp/ux0:data/VitaBrowser/netsurf.log" >> "$FS/ux0:data/VitaBrowser/netsurf.log" || f_rc=98
		cat "$FS/part$fp/stdout.log" >> "$FS/stdout.log"
		cp "$FS/part$fp"/*.png "$FS/" 2>/dev/null || true
	done
	echo $f_rc > "$FS/rc"
}
# bg_slow: the Vita's-pace autotest's run (checked at its section). Own
# httpd port and LAN-listener port; its dumps are compared with the main
# run's only after both finish (unit 403).
bg_slow() {
	S2="$OUT/slow"
	rm -rf "$S2"; mkdir -p "$S2/ux0:data/VitaBrowser"
	cp -r "$OUT/run/app0:" "$S2/"
	echo off > "$S2/ux0:data/VitaBrowser/netlog.cfg"
	python3 "$ROOT/tools/vita-sim/httpd.py" --dir "$ROOT/testpages/pages" \
		--http "$SLOW_HP" > "$OUT/httpd-slow.log" 2>&1 &
	echo $! > "$OUT/slow.pids"
	echo "NET-http-local http://127.0.0.1:$SLOW_HP/L1-layout-basics.html" \
		> "$S2/ux0:data/VitaBrowser/nettest.txt"
	mkdir -p "$S2/snaps"
	( cd "$S2" && VITA_SIM_SLOW_MS=40 VITA_SIM_TEXT_UNBATCHED=1 VITA_SIM_AUTOTEST=1 \
		VITA_SIM_SNAP="$S2/snaps" VITA_SIM_REMOTE_PORT=$SLOW_REMOTE \
		exec timeout 1200 "$NS/nsvita-sim" > "$S2/stdout.log" 2>&1 ) &
	echo $! >> "$OUT/slow.pids"
	s_rc=0; wait $! || s_rc=$?
	kill $(head -1 "$OUT/slow.pids") 2>/dev/null || true
	rm -f "$OUT/slow.pids"
	echo $s_rc > "$S2/rc"
}

# bg_slow937: unit 937 -- pages of the seeded slow server
# (tools/vita-sim/slowserve.py): pieces of any size with pauses, what they
# load in any order, scripts that change them meanwhile. Each checks its own
# texts, and that a rebuild of its body leaves every rectangle where it was.
SEEDS937="1 2 6 10 13 15 16 17 20 22 23 24 73 216 303"	# the last three: unit 947
bg_slow937() {
	S9="$OUT/slow937"
	rm -rf "$S9"; mkdir -p "$S9"
	P9="${SLOW937_PORT:-31760}"
	python3 "$ROOT/tools/vita-sim/slowserve.py" "$P9" > "$S9/server.log" 2>&1 &
	SP9=$!; sleep 1
	i=0; wave9=""
	for s9 in $SEEDS937; do
		i=$((i + 1))
		D9="$S9/s$s9"; mkdir -p "$D9/ux0:data/VitaBrowser"
		ln -s "$OUT/run/app0:" "$D9/app0:"; echo off > "$D9/ux0:data/VitaBrowser/netlog.cfg"
		printf 'seen 1 60000 gw title: L9 \nwait 300\nquit\n' > "$D9/s.txt"
		( r9=0; cd "$D9" && VITA_ENGINE_LOG=full VITA_SIM_SCRIPT="$D9/s.txt" \
			VITA_SIM_OUT="$D9" VITA_SIM_REMOTE_PORT=$((P9 + i)) \
			timeout 90 "$NS/nsvita-sim" "http://127.0.0.1:$P9/page?seed=$s9" \
			> "$D9/out" 2>&1 || r9=$?; echo $r9 > "$D9/rc" ) &
		wave9="$wave9 $!"
		if [ $((i % 6)) -eq 0 ]; then wait $wave9 || true; wave9=""; fi
	done
	[ -z "$wave9" ] || wait $wave9 || true
	kill $SP9 2>/dev/null || true
}

# Gate speed: every other simulator run of this script (a tap run, a full card, a
# server of its own ...) used to stand where it is checked, one after the other
# behind the autotest: 2.5 minutes of waiting with the machine idle. Each is a
# function side_NAME now, in a run directory and on ports of its own as before.
# They run beside the autotest, one after the other (card752, the longest, beside
# them), and side_wait NAME at the place of the check waits for that run's end.
# A run that stops half way is a failure of its own. GATE_SERIAL=1: in place.
side_run() {	# NAME...
	for sd in "$@"; do
		# not in an || list: set -e must hold inside the run
		( set -e; "side_$sd" ) > "$OUT/side/$sd.log" 2>&1 &
		sdp=$!; echo $sdp > "$OUT/side-$sd.pids"
		sdr=0; wait $sdp || sdr=$?
		rm -f "$OUT/side-$sd.pids"
		echo $sdr > "$OUT/side/$sd.rc.tmp"; mv "$OUT/side/$sd.rc.tmp" "$OUT/side/$sd.rc"
	done
}
# is one of these jobs still running? (kill -0 with several fails in sh as soon as one has ended: then the waits
# below ended with it, and a side run not yet done read as stopped half way)
any_alive() {
	for aj in "$@"; do if kill -0 "$aj" 2>/dev/null; then return 0; fi; done
	return 1
}
side_wait() {	# NAME
	if [ "${GATE_SERIAL:-0}" = 1 ]; then side_run "$1"; fi
	while [ ! -f "$OUT/side/$1.rc" ] && any_alive $SIDE_JOBS; do sleep 0.2; done
	[ "$(cat "$OUT/side/$1.rc" 2>/dev/null)" = 0 ] || {
		tail -5 "$OUT/side/$1.log" 2>/dev/null | sed 's/^/  /'
		fail "the run of $1 stopped half way (exit $(cat "$OUT/side/$1.rc" 2>/dev/null || echo none))"
	}
}
side_toast698() {
TM="$OUT/toast698"; rm -rf "$TM"; mkdir -p "$TM/ux0:data/VitaBrowser"
cp -r "$OUT/run/app0:" "$TM/"; echo off > "$TM/ux0:data/VitaBrowser/netlog.cfg"
printf 'settle 2000\npress SELECT CROSS\nwait 700\nshot during\nwait 4000\nshot after\nquit\n' > "$TM/script.txt"
( cd "$TM" && VITA_SIM_SCRIPT="$TM/script.txt" VITA_SIM_OUT="$TM" VITA_SIM_REMOTE_PORT="${TOAST_REMOTE_PORT:-31186}" \
	timeout 60 "$NS/nsvita-sim" file:///app0:/testpages/CSS-698-line-height.html > "$TM/stdout.log" 2>&1 ) || true
}
side_card752() {
card752() {	# CASE LAN-PORT
	local d="$OUT/card752/$1" v rx
	v="$d/ux0:data/VitaBrowser"; mkdir -p "$v"
	cp -r "$OUT/run/app0:" "$d/"
	echo "127.0.0.1:$(($2 + 10))" > "$v/netlog.cfg"
	printf 'press SELECT SQUARE\nwait 12000\nshot warn\npress CROSS\nwait 700\nshot read\nquit\n' > "$d/script.txt"
	case $1 in
	eio) ln -s /proc/self/mem "$v/03-L3-grid.plot" ;;
	ro) : > "$v/log.txt"; : > "$v/netsurf.log"; chmod 555 "$v" "$d/ux0:data" ;;
	path) ln -s nowhere/x "$v/02-L2-macsurf-css.plot" ;;
	esac
	python3 "$ROOT/tools/vita-netlog.py" --port $(($2 + 10)) --bind 127.0.0.1 \
		--out "$d/net" --quiet --timeout 60 > "$d/rx.log" 2>&1 & rx=$!
	sleep 1
	( cd "$d" && VITA_SIM_SCRIPT="$d/script.txt" VITA_SIM_OUT="$d" VITA_SIM_REMOTE_PORT=$2 \
		timeout 60 "$NS/nsvita-sim" file:///app0:/testpages/L1-layout-basics.html > "$d/stdout.log" 2>&1 ) || true
	kill -INT $rx 2>/dev/null || true; wait $rx 2>/dev/null || true
	chmod -R u+w "$v" "$d/ux0:data" 2>/dev/null || true
}
if [ -d "$OUT/card752" ]; then chmod -R u+w "$OUT/card752" 2>/dev/null || true; rm -rf "$OUT/card752"; fi
cd752p="${CARD_REMOTE_PORT:-31220}"
cd752j=
for c in eio ro path; do card752 $c $cd752p & cd752j="$cd752j $!"; cd752p=$((cd752p + 1)); done
wait $cd752j || true
}
side_quit728() {
# a port of its own: the main autotest has $HP while this runs
Q7P="${Q728_PORT:-31350}"
q728="$OUT/quit-728"; rm -rf "$q728"; mkdir -p "$q728/ux0:data/VitaBrowser"
cp -r "$OUT/run/app0:" "$q728/"
echo off > "$q728/ux0:data/VitaBrowser/netlog.cfg"
printf 'settle 1200\nquit\n' > "$q728/script.txt"
cat > "$q728/stall.py" <<'PY'
import http.server, socketserver, sys, time
T = {'p': 'image/png', 'j': 'text/javascript'}
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(s):
        slow = s.path.startswith('/slow')
        b = b' ' * 20000 if slow else b'<!DOCTYPE html><title>stall</title><img src="/slow1.p" width=10 height=10><script async src="/slow2.j"></script>'
        s.send_response(200)
        s.send_header('Content-Type', T[s.path[-1]] if slow else 'text/html')
        s.send_header('Content-Length', '200000' if slow else str(len(b)))
        s.end_headers()
        try:
            s.wfile.write(b)
            s.wfile.flush()
            if slow:
                time.sleep(15)
        except OSError:
            pass
class S(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True
S(('127.0.0.1', int(sys.argv[1])), H).serve_forever()
PY
python3 "$q728/stall.py" "$Q7P" > "$q728/server.log" 2>&1 &
q728h=$!
sleep 1
q728rc=0
( cd "$q728" && VITA_SIM_SCRIPT="$q728/script.txt" VITA_SIM_OUT="$q728" VITA_SIM_REMOTE_PORT=$((Q7P + 1)) \
	timeout 60 "$NS/nsvita-sim" "http://127.0.0.1:$Q7P/" > "$q728/stdout.log" 2>&1 ) || q728rc=$?
kill $q728h 2>/dev/null || true
echo $q728rc > "$q728/rc"
}
side_tap813() {
tap813() {	# CASE PORT PAGE SCRIPT
	local d="$OUT/tap813/$1"
	mkdir -p "$d/ux0:data/VitaBrowser"; cp -r "$OUT/run/app0:" "$d/"
	echo off > "$d/ux0:data/VitaBrowser/netlog.cfg"
	printf '%b\nquit\n' "$4" > "$d/script.txt"
	( cd "$d" && VITA_SIM_SCRIPT="$d/script.txt" VITA_SIM_OUT="$d" VITA_SIM_REMOTE_PORT=$2 \
		timeout 60 "$NS/nsvita-sim" "file:///app0:/testpages/$3" > "$d/stdout.log" 2>&1 ) || true
}
rm -rf "$OUT/tap813"; j813=
p813=${TAP813_REMOTE_PORT:-31240}
t813="settle 2600\ntap 60"
tap813 parts $p813 JS-813-fragments.html 'settle 6500' & j813="$j813 $!"
tap813 false $((p813 + 1)) JS-813-taps.html "$t813 20\nsettle 800" & j813="$j813 $!"
tap813 part $((p813 + 2)) JS-813-taps.html "$t813 60\nsettle 800" & j813="$j813 $!"
tap813 top $((p813 + 3)) JS-813-taps.html "$t813 100\nsettle 800" & j813="$j813 $!"
tap813 query $((p813 + 4)) JS-813-taps.html "$t813 140\nsettle 2600" & j813="$j813 $!"
tap813 both $((p813 + 5)) JS-813-taps.html "$t813 180\nsettle 800" & j813="$j813 $!"
tap813 label $((p813 + 6)) JS-813-taps.html "$t813 220\nsettle 800" & j813="$j813 $!"
tap813 back $((p813 + 7)) JS-813-taps.html "$t813 60\nsettle 800\npress L\nsettle 800" & j813="$j813 $!"
tap813 typed $((p813 + 9)) JS-813-taps.html 'settle 2600\nnav file:///app0:/testpages/JS-813-taps.html#x\nsettle 800' & j813="$j813 $!"
tap813 coded $((p813 + 10)) 'JS-813-taps.html#%C3%A9' 'settle 2600' & j813="$j813 $!"
tap813 return $((p813 + 11)) JS-813-taps.html "$t813 60\nsettle 800\nnav file:///app0:/testpages/L1-layout-basics.html\nsettle 900\npress L\nsettle 900" & j813="$j813 $!"
tap813 branch $((p813 + 12)) L1-layout-basics.html "settle 900\nnav file:///app0:/testpages/L4-flex.html\nsettle 900\npress L\nsettle 900\nnav file:///app0:/testpages/JS-813-taps.html\nsettle 2600" & j813="$j813 $!"
tap813 stay $((p813 + 8)) 'JS-813-taps.html#x' 'settle 600\ndrag 480 200 480 500\nsettle 2600' & j813="$j813 $!"
wait $j813 || true
}
side_log858() {
d858="$OUT/log858"; rm -rf "$d858"; mkdir -p "$d858/ux0:data/VitaBrowser"; cp -r "$OUT/run/app0:" "$d858/"
echo off > "$d858/ux0:data/VitaBrowser/netlog.cfg"; printf 'settle 1500\nquit\n' > "$d858/script.txt"
( cd "$d858" && VITA_ENGINE_LOG=on VITA_SIM_SCRIPT="$d858/script.txt" VITA_SIM_OUT="$d858" VITA_SIM_REMOTE_PORT=${P858:-31236} \
	timeout 60 "$NS/nsvita-sim" file:///app0:/testpages/JS-858-repeats.html > "$d858/stdout.log" 2>&1 ) || true
}
side_card860() {
d860="$OUT/card860"; rm -rf "$d860"; mkdir -p "$d860/ux0:data/VitaBrowser" "$d860/www"; ln -s "$OUT/run/app0:" "$d860/app0:"; cp "$ROOT"/testpages/pages/JS-860-* "$d860/www/"
echo off > "$d860/ux0:data/VitaBrowser/netlog.cfg"; j860="$d860/ux0:data/VitaBrowser/jscache"
run860() { # name, ms to wait
	printf 'settle %s\nquit\n' "$2" > "$d860/script.txt"
	( cd "$d860" && VITA_SIM_SCRIPT="$d860/script.txt" VITA_SIM_OUT="$d860" VITA_SIM_REMOTE_PORT=${P860:-31237} timeout 60 "$NS/nsvita-sim" "file://$d860/www/JS-860-card.html" > "$d860/$1.out" 2>&1 ) || true
	mv "$d860/ux0:data/VitaBrowser/netsurf.log" "$d860/$1.log" 2>/dev/null || true
	echo "$1: $(grep -o 'title: SC860.*' "$d860/$1.log" | tail -1 | cut -c15-), $(grep -c 'script cache: 1 scripts' "$d860/$1.log" || true) from the card, $(grep 'script cache: written' "$d860/$1.log" | grep -vc 'written, [0-9][0-9][0-9] KiB' || true) written, $(grep -c 'is damaged' "$d860/$1.log" || true) damaged"
}
{ run860 first 3400; run860 again 600
  f860=$(ls "$j860"/*.qbc 2>/dev/null | grep -v 'builtin.qbc' | head -1); python3 - "$f860" <<'PY'
import sys
b=bytearray(open(sys.argv[1],'rb').read()); b[len(b)//2]^=0x55; open(sys.argv[1],'wb').write(b)
PY
  run860 damaged 600; head -c 3000 "$f860" > "$f860.x"; mv "$f860.x" "$f860"; run860 short 600; run860 anew 3400
  sed -i "s/'a global let'/'A GLOBAL LET'/" "$d860/www/JS-860-lib.js"; run860 changed 600; } > "$d860/result" 2>&1
}
side_full861() {
d861="$OUT/full861"; rm -rf "$d861"; mkdir -p "$d861/ux0:data/VitaBrowser" "$d861/www"; ln -s "$OUT/run/app0:" "$d861/app0:"
echo off > "$d861/ux0:data/VitaBrowser/netlog.cfg"; p861=${P861:-31238}
gcc -shared -fPIC -O2 -o "$d861/memcap.so" "$ROOT/tools/vita-sim/memcap.c" -ldl
for m861 in objects elements inner canvases loop; do cp "$ROOT/testpages/pages/JS-861-full.html" "$d861/www/JS-861-full-$m861.html"; done
python3 - "$d861/www" "$((p861 + 1))" <<'PY'
import sys
w, port = sys.argv[1:]
row = '<div class=c%d><b>row %d</b> <i>text</i></div>\n'
body = ''.join(row % (i % 200, i) for i in range(30000))
open(w + '/big.html', 'w').write('<!DOCTYPE html><title>FM861: big</title><body>' + body * 20)
for i in range(4):	# its script never comes: it is left while it loads
	open(w + '/left%d.html' % i, 'w').write('<!DOCTYPE html><title>left</title><body>' + body +
		'<script src="http://127.0.0.1:%s/never%d.js"></script>' % (port, i))
for i in range(2):
	open(w + '/small%d.html' % i, 'w').write('<!DOCTYPE html><title>small</title><body><p>small<script>document.title = "FM861: small " + (6 * 13)</script>')
PY
python3 -c 'import socket, sys, time
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", int(sys.argv[1]))); s.listen(64); time.sleep(180)' "$((p861 + 1))" & l861=$!
run861() { # name, MiB of heap, first page; the script on stdin
	mkdir -p "$d861/$1"; cat > "$d861/$1/script.txt"; ln -sfn "$d861/app0:" "$d861/$1/app0:"; cp -r "$d861/ux0:data" "$d861/$1/"
	( cd "$d861/$1" && LD_PRELOAD="$d861/memcap.so" VITA_SIM_HEAP_MB=$2 VITA_ENGINE_LOG=on VITA_SIM_SCRIPT="$d861/$1/script.txt" VITA_SIM_OUT="$d861/$1" \
		VITA_SIM_REMOTE_PORT=$4 timeout 150 "$NS/nsvita-sim" "file://$d861/www/$3" > "$d861/$1/out" 2>&1; echo "ended $?" > "$d861/$1/rc" ) || true
}
w861="file://$d861/www"
{ n861=0; for m861 in elements inner canvases loop big; do n861=$((n861 + 1)); echo "seen $n861 45000 the page is gone, reserve back"; case $m861 in big) echo "nav $w861/big.html";; *) echo "nav $w861/JS-861-full-$m861.html";; esac; done
  printf 'seen 6 45000 the page is gone, reserve back\nnav %s/small0.html\nwait 300\ndone 5000\nsettle 100\nquit\n' "$w861"; } | run861 full 160 JS-861-full-objects.html $p861 &
{ for m861 in 1 2 3; do printf 'wait 1200\nnav %s/left%s.html\n' "$w861" $m861; done; printf 'wait 1200\nnav %s/small0.html\nwait 700\ndone 5000\nwait 600\nnav %s/small1.html\nwait 300\ndone 5000\nquit\n' "$w861" "$w861"; } | run861 left 2000 left0.html $((p861 + 2)) &
wait %% 2>/dev/null || true; wait $! 2>/dev/null || true
while kill -0 $l861 2>/dev/null && ! { [ -s "$d861/full/rc" ] && [ -s "$d861/left/rc" ]; }; do sleep 0.2; done; kill $l861 2>/dev/null || true
}
side_fail862() {
d862="$OUT/fail862"; rm -rf "$d862"; mkdir -p "$d862"
run862() { # number
	w="$d862/$1"; mkdir -p "$w/ux0:data/VitaBrowser"; ln -s "$OUT/run/app0:" "$w/app0:"; echo off > "$w/ux0:data/VitaBrowser/netlog.cfg"; printf 'settle 200\nquit\n' > "$w/script.txt"
	( cd "$w" && VITA_QJS_FAIL=$((150 + $1 % 4 * 280)):$1 VITA_ENGINE_LOG=on VITA_SIM_SCRIPT="$w/script.txt" VITA_SIM_OUT="$w" VITA_SIM_REMOTE_PORT=$((${P862:-31250} + $1)) \
		timeout 60 "$NS/nsvita-sim" file:///app0:/testpages/JS-862-natives.html > "$w/out" 2>&1; echo "ended $?" > "$w/rc" ) || true
}
for i862 in 1 2 3 4 5 6 7 8 9 10 11 12; do run862 $i862 & p862="${p862:-} $!"; done; wait $p862
}
side_once864() {
d864="$OUT/once864"; rm -rf "$d864"; mkdir -p "$d864/ux0:data/VitaBrowser"; ln -s "$OUT/run/app0:" "$d864/app0:"; echo off > "$d864/ux0:data/VitaBrowser/netlog.cfg"; p864=${P864:-31270}
cat > "$d864/server.py" <<'PY'
import collections, email.utils, http.server, json, sys, time
page = open(sys.argv[2], 'rb').read(); count = collections.Counter()
class H(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    disable_nagle_algorithm = True
    def log_message(self, *a): pass
    def do_GET(self):
        n = self.path.split('?')[0].split('/')[-1]; h = {}
        if n == 'JS-864-once.html': b, t = page, 'text/html'
        elif '/864/' not in self.path: b, t = b'', 'text/plain'
        elif n == 'counts': b, t = json.dumps(count).encode(), 'application/json'
        else:
            count[n] += 1; b, t = b'x', 'text/plain'
            if n.endswith('.js'): b, t = b'window.ran = (window.ran || 0) + 1;', 'text/javascript'
            if n.endswith('.css'): b, t = b'h1 { color: rgb(1, 2, 3) }', 'text/css'
            if n.endswith('.svg'): b, t = b'<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20"><rect width="20" height="20"/></svg>', 'image/svg+xml'
            if n == 'there.svg': b, t = b'<svg xmlns="http://www.w3.org/2000/svg" width="30" height="20"/>', 'image/svg+xml'
            if n == 'nocache.js': h = {'Cache-Control': 'no-cache'}
            elif n != 'ping': h = {'Age': '5000', 'Last-Modified': email.utils.formatdate(time.time() - 10800, usegmt=True)}
        self.send_response(302 if n == 'moved' else 200)
        if n == 'moved': self.send_header('Location', 'there.svg')
        for k, v in dict(h, **{'Content-Type': t, 'Content-Length': str(len(b))}).items(): self.send_header(k, v)
        self.end_headers(); self.wfile.write(b)
class S(http.server.ThreadingHTTPServer): daemon_threads = True
S(('127.0.0.1', int(sys.argv[1])), H).serve_forever()
PY
timeout 80 python3 "$d864/server.py" $p864 "$ROOT/testpages/pages/JS-864-once.html" > "$d864/server.log" 2>&1 & l864=$!; sleep 0.7
printf 'wait 100\ndone 10000\nsettle 1500\nquit\n' > "$d864/script.txt"
( cd "$d864" && VITA_ENGINE_LOG=on VITA_SIM_SCRIPT="$d864/script.txt" VITA_SIM_OUT="$d864" VITA_SIM_REMOTE_PORT=$((p864 + 1)) timeout 60 "$NS/nsvita-sim" "http://127.0.0.1:$p864/JS-864-once.html" > "$d864/out" 2>&1 ) || true
# ... and a page that fails while it loads is followed by the error page, whose style sheets it has just used
f864="$d864/fail"; mkdir -p "$f864/ux0:data/VitaBrowser"; ln -s "$OUT/run/app0:" "$f864/app0:"; echo off > "$f864/ux0:data/VitaBrowser/netlog.cfg"
( cd "$f864" && VITA_SIM_SCRIPT="$d864/script.txt" VITA_SIM_OUT="$f864" VITA_SIM_REMOTE_PORT=$((p864 + 2)) timeout 60 "$NS/nsvita-sim" "file://$ROOT/testpages/pages/CSS-select-fail.html" > "$f864/out" 2>&1 ) || true
kill $l864 2>/dev/null || true
}
side_maps865() {
m865="$OUT/maps865"; rm -rf "$m865"; mkdir -p "$m865/ux0:data/VitaBrowser"; ln -s "$OUT/run/app0:" "$m865/app0:"; echo off > "$m865/ux0:data/VitaBrowser/netlog.cfg"
printf 'settle 1200\ntap 50 90\nsettle 300\ntap 150 90\nsettle 300\ntap 80 180\nsettle 300\ntap 150 190\nsettle 300\ntap 320 140\nsettle 300\ntap 540 140\nsettle 300\nshot a\nquit\n' > "$m865/script.txt"
c865=0; ( cd "$m865" && VITA_SIM_SCRIPT="$m865/script.txt" VITA_SIM_OUT="$m865" VITA_SIM_REMOTE_PORT=${P865:-31280} timeout 60 "$NS/nsvita-sim" "file://$ROOT/testpages/pages/JS-865-maps.html" > "$m865/out" 2>&1 ) || c865=$?
echo $c865 > "$m865/rc"
}
side_late868() {
l868="$OUT/late868"; rm -rf "$l868"; mkdir -p "$l868/ux0:data/VitaBrowser"; ln -s "$OUT/run/app0:" "$l868/app0:"; echo off > "$l868/ux0:data/VitaBrowser/netlog.cfg"; p868=${P868:-31310}
python3 "$ROOT/tools/vita-sim/httpd.py" --dir "$ROOT/testpages/pages" --http $p868 > "$l868/server.log" 2>&1 & s868=$!; sleep 0.7
printf 'wait 100\ndone 10000\nseen 1 8000 passed\nquit\n' > "$l868/script.txt"
c868=0; ( cd "$l868" && VITA_SIM_SCRIPT="$l868/script.txt" VITA_SIM_OUT="$l868" VITA_SIM_REMOTE_PORT=$((p868 + 1)) timeout 60 "$NS/nsvita-sim" "http://127.0.0.1:$p868/JS-868-late-sheet.html" > "$l868/out" 2>&1 ) || c868=$?
kill $s868 2>/dev/null || true
echo $c868 > "$l868/rc"
}
side_h2_869() {
q869="$OUT/h2-869"; rm -rf "$q869"; mkdir -p "$q869/ux0:data/VitaBrowser"; ln -s "$OUT/run/app0:" "$q869/app0:"; echo off > "$q869/ux0:data/VitaBrowser/netlog.cfg"; p869=${P869:-31320}
node "$ROOT/tools/vita-sim/h2d.js" $p869 "$T/leaf.pem" "$T/leaf.key" "$ROOT/testpages/pages/JS-869-h2.html" > "$q869/server.log" 2>&1 & l869=$!; sleep 0.7
printf 'wait 100\ndone 15000\nseen 1 12000 silent\nshot a\nquit\n' > "$q869/script.txt"
( cd "$q869" && VITA_ENGINE_LOG=on VITA_SIM_SCRIPT="$q869/script.txt" VITA_SIM_OUT="$q869" VITA_SIM_REMOTE_PORT=$((p869 + 3)) timeout 60 "$NS/nsvita-sim" "https://127.0.0.1:$p869/" > "$q869/out" 2>&1 ) || true
kill $l869 2>/dev/null || true
}
side_late873() {
q873="$OUT/late-873"; rm -rf "$q873"; mkdir -p "$q873/ux0:data/VitaBrowser"; ln -s "$OUT/run/app0:" "$q873/app0:"; echo off > "$q873/ux0:data/VitaBrowser/netlog.cfg"; p873=${P873:-31340}
python3 "$ROOT/tools/vita-sim/lateconn.py" $p873 7.5 "$ROOT/testpages/pages/JS-873-late.html" > "$q873/server.log" 2>&1 & l873=$!; sleep 0.7
printf 'wait 100\ndone 15000\nquit\n' > "$q873/script.txt"
( cd "$q873" && VITA_ENGINE_LOG=on VITA_SIM_SCRIPT="$q873/script.txt" VITA_SIM_OUT="$q873" VITA_SIM_REMOTE_PORT=$((p873 + 1)) timeout 60 "$NS/nsvita-sim" "http://127.0.0.1:$p873/" > "$q873/out" 2>&1 ) || true
kill $l873 2>/dev/null || true
}
side_setup876() {
q876="$OUT/setup-876"; rm -rf "$q876"; mkdir -p "$q876/ux0:data/VitaBrowser"; ln -s "$OUT/run/app0:" "$q876/app0:"; echo off > "$q876/ux0:data/VitaBrowser/netlog.cfg"
printf '%s\n' 'settle 900' 'settle 3500' 'wait 200' 'quit' > "$q876/s1"; printf '%s\n' 'settle 900' 'quit' > "$q876/s2"
start876() {
	rm -f "$q876/ux0:data/VitaBrowser/netsurf.log" "$q876/ux0:data/VitaBrowser/log.txt"
	( cd "$q876" && VITA_ENGINE_LOG=full VITA_SIM_SCRIPT="$q876/$1" VITA_SIM_OUT="$q876" VITA_SIM_REMOTE_PORT=${P876:-31342} timeout 60 "$NS/nsvita-sim" "file://$ROOT/testpages/pages/JS-875-shape.html" > "$q876/out" 2>&1 ) || true
	l876="$q876/ux0:data/VitaBrowser/netsurf.log"; r876="$(grep -aho 'gw title: F875: [0-9].*' "$q876/ux0:data/VitaBrowser/"*.log "$q876/out" | tail -1), $(grep -ao 'LIFE script cache: .*' "$l876" | sed 's/^LIFE script cache: //; s/ in [0-9]* us//; s/ux0:.*\///; s/[0-9]* KiB/n KiB/; s/^[0-9]* setup/n setup/' | tr '\n' ';')"
	u876=$(sed -n 's/.*LIFE vita_polyfill: \([0-9]*\) us.*/\1/p' "$l876" | head -1)
}
b876="$q876/ux0:data/VitaBrowser/jscache/builtin.qbc"
start876 s1; r876a=$r876 u876a=$u876
start876 s2; r876b=$r876 u876b=$u876
[ ! -f "$b876" ] || printf 'XXXX' | dd of="$b876" bs=1 seek=400000 conv=notrunc 2>/dev/null
start876 s2
for v876 in r876a u876a r876b u876b r876; do eval "printf '%s\n' \"\$$v876\""; done > "$q876/results"
}
side_imports878() {
q878="$OUT/imports-878"; rm -rf "$q878"; mkdir -p "$q878/ux0:data/VitaBrowser"; ln -s "$OUT/run/app0:" "$q878/app0:"; echo off > "$q878/ux0:data/VitaBrowser/netlog.cfg"; p878=${P878:-31344}
python3 "$ROOT/tools/vita-sim/modsrv.py" $p878 100 "$ROOT/testpages/pages/JS-878-imports.html" > "$q878/server.log" 2>&1 & l878=$!; sleep 0.7
printf 'wait 100\ndone 15000\nsettle 4000\nquit\n' > "$q878/script.txt"
( cd "$q878" && VITA_ENGINE_LOG=full VITA_SIM_SCRIPT="$q878/script.txt" VITA_SIM_OUT="$q878" VITA_SIM_REMOTE_PORT=$((p878 + 1)) timeout 60 "$NS/nsvita-sim" "http://127.0.0.1:$p878/" > "$q878/out" 2>&1 ) || true
kill $l878 2>/dev/null || true; wait $l878 2>/dev/null || true
}
side_check879() {
q879="$OUT/check-879"; rm -rf "$q879"; mkdir -p "$q879/ux0:data/VitaBrowser"; ln -s "$OUT/run/app0:" "$q879/app0:"; echo off > "$q879/ux0:data/VitaBrowser/netlog.cfg"
printf 'settle 3000\nquit\n' > "$q879/s"
( cd "$q879" && VITA_LAYOUT_CHECK=1 VITA_ENGINE_LOG=full VITA_SIM_SCRIPT="$q879/s" VITA_SIM_OUT="$q879" VITA_SIM_REMOTE_PORT=${P879:-31346} timeout 60 "$NS/nsvita-sim" "file://$ROOT/testpages/pages/JS-879-kept.html" > "$q879/out" 2>&1 ) || true
}
side_session962() {
rm -rf "$OUT/run/session962"
timeout 150 python3 "$ROOT/tools/vita-sim/session.py" gate --bin "$NS/nsvita-sim" --out "$OUT/run/session962" --timeout 140 > "$OUT/session962.log" 2>&1 || true
}
side_late964() {
L9="$OUT/late964"; rm -rf "$L9"; mkdir -p "$L9/ux0:data/VitaBrowser"; cp -r "$A" "$L9/"; echo off > "$L9/ux0:data/VitaBrowser/netlog.cfg"
u964=file:///app0:/testpages/JS-964-late-script.html
printf 'done 9000\nsettle 1500\nnav %s?type\ndone 9000\nsettle 1500\ntype typed\ntap 100 26\nsettle 1000\ntap 457 89\nsettle 1500\nnav %s?send\ndone 9000\nsettle 1800\nquit\n' \
	$u964 $u964 > "$L9/script.txt"
lrc=0
( cd "$L9" && VITA_SIM_SCRIPT="$L9/script.txt" VITA_SIM_OUT="$L9" VITA_SIM_REMOTE_PORT="${LATE_REMOTE_PORT:-31224}" \
	timeout 90 "$NS/nsvita-sim" $u964 > "$L9/stdout.log" 2>&1 ) || lrc=$?
echo $lrc > "$L9/rc"
}
SIDE_JOBS=; rm -rf "$OUT/side"; mkdir -p "$OUT/side"
FORMS_JOB=; SLOW_JOB=; SLOW937_JOB=
if [ "${GATE_SERIAL:-0}" != 1 ]; then
	bg_forms > "$OUT/bg-forms.log" 2>&1 & FORMS_JOB=$!
	bg_slow > "$OUT/bg-slow.log" 2>&1 & SLOW_JOB=$!
	bg_slow937 > "$OUT/bg-slow937.log" 2>&1 & SLOW937_JOB=$!
	side_run card752 & SIDE_JOBS=$!
	side_run toast698 quit728 tap813 log858 card860 full861 fail862 once864 maps865 late868 h2_869 late873 setup876 imports878 check879 session962 late964 & SIDE_JOBS="$SIDE_JOBS $!"
	BG_JOBS="$FORMS_JOB $SLOW_JOB $SLOW937_JOB $SIDE_JOBS"
	echo "  (forms + Vita's-pace runs started in the background: jobs $BG_JOBS)"
fi

echo "== autotest run (reference dumps) =="
rm -rf "$OUT/run/ux0:data/VitaBrowser" "$OUT/reference" "$OUT/snaps" "$OUT/net"
# the download gate checks this run's file, not one an earlier run left.
# ux0:download is made a plain FILE: every VPK is a safe eboot, which cannot
# create ux0:download/ (hardware run 27, errno 2), so the simulator takes
# the device's path -- the fallback to ux0:data/VitaBrowser/downloads/.
rm -rf "$OUT/run/ux0:download"
: > "$OUT/run/ux0:download"
if ss -Hlun 2>/dev/null | grep -q ":${NETLOG_PORT:-45199} "; then
	fail "something already listens on UDP ${NETLOG_PORT:-45199} (a stale receiver?)"
fi
mkdir -p "$OUT/snaps" "$OUT/run/ux0:data/VitaBrowser"
# The network mirror (frontends/vita/netlog.c) goes to a receiver on this
# machine: the same code path as on the Vita after a receiver answers.
NETLOG_PORT="${NETLOG_PORT:-45199}"
echo "127.0.0.1:$NETLOG_PORT" > "$OUT/run/ux0:data/VitaBrowser/netlog.cfg"
# Pass N's network pages: the same page as 01 over http, over https with a
# trusted certificate, and over https with a rogue one.
HP="${HTTPD_PORT:-31700}"
cat > "$OUT/run/ux0:data/VitaBrowser/nettest.txt" <<NET
NET-http-local http://127.0.0.1:$HP/L1-layout-basics.html
NET-https-local https://127.0.0.1:$((HP + 1))/L1-layout-basics.html
NET-https-rogue https://127.0.0.1:$((HP + 2))/L1-layout-basics.html
NET-js-fetch-http http://127.0.0.1:$HP/JS-fetch.html
NET-js-fetch-https https://127.0.0.1:$((HP + 1))/JS-fetch.html
NET-dns-name http://localhost:$HP/L1-layout-basics.html
NET-dns-hang http://dead.sim-hang:$HP/L1-layout-basics.html
# Unit 679: blob: URLs (createObjectURL registry + fetcher), over http
# so the URL format check sees a real http origin. After the dns pages:
# their gate check hardcodes the plot file's page number (24).
NET-js-blob-url http://127.0.0.1:$HP/JS-blob-url.html
# Unit 682: dedicated Workers (blob:/http: scripts, postMessage both
# ways, importScripts, timers, onerror, terminate/close, cap) and the
# 50-cycle create/terminate leak probe, over http.
NET-js-worker http://127.0.0.1:$HP/JS-worker.html
NET-js-worker-leak http://127.0.0.1:$HP/JS-worker-leak.html
# Unit 682 Review 1: workers left alive at navigation (BBC shape) and
# a worker that allocates until the 16 MiB cap fails.
NET-js-worker-teardown http://127.0.0.1:$HP/JS-worker-teardown.html
NET-js-worker-oom http://127.0.0.1:$HP/JS-worker-oom-probe.html
# Unit 685: Blob parts is a WebIDL sequence (Proxy-wrapped array,
# arguments object, array-like), not only a true Array. Same http origin.
NET-js-blob-parts http://127.0.0.1:$HP/JS-blob-parts.html
# Unit 690: navigator fields must agree with the UA in use (product
# Gecko, productSub/vendor per UA family, doNotTrack null,
# hardwareConcurrency 3, same value in a Dedicated Worker). The page
# derives expectations from navigator.userAgent, so it passes under
# any UA preset. Same http origin.
NET-js-navigator-consistency http://127.0.0.1:$HP/JS-navigator-consistency.html
# Patch 696: QC follow-ups (sibling terminate, uppercase
# cross-origin, Blob huge length, Blob parts normal).
NET-js-worker-qc696 http://127.0.0.1:$HP/JS-worker-qc696.html
NET-js-module-tls https://127.0.0.1:$((HP + 1))/JS-module-tls.html
CSS-ovf file:///app0:/testpages/CSS-overflow-viewport.html
CSS-space file:///app0:/testpages/CSS-inline-space.html
IMG-svg file:///app0:/testpages/IMG-svg.html
CSS-mask file:///app0:/testpages/CSS-mask-icon.html
CSS-bgsizepct file:///app0:/testpages/CSS-background-size-pct.html
CSS-iswhere file:///app0:/testpages/CSS-is-where.html
CSS-bigsheet file:///app0:/testpages/CSS-rewrite-bigsheet.html
CSS-shadow file:///app0:/testpages/CSS-box-shadow.html
CSS-shadow-ink file:///app0:/testpages/CSS-shadow-ink.html
CSS-color file:///app0:/testpages/CSS-modern-color.html
CSS-spacing file:///app0:/testpages/CSS-spacing.html
CSS-overflow-x file:///app0:/testpages/CSS-overflow-x.html
CSS-inline-grid file:///app0:/testpages/CSS-inline-grid.html
CSS-opacity file:///app0:/testpages/CSS-opacity-group.html
CSS-opacity-image file:///app0:/testpages/CSS-opacity-image.html
CSS-isolation file:///app0:/testpages/CSS-isolation.html
CSS-svg-viewbox file:///app0:/testpages/CSS-svg-viewbox.html
CSS-svg-smooth-quad file:///app0:/testpages/CSS-svg-smooth-quad.html
CSS-bg-layers-svg file:///app0:/testpages/CSS-bg-layers-svg.html
CSS-svg-arc-flags file:///app0:/testpages/CSS-svg-arc-flags.html
CSS-img-webp file:///app0:/testpages/CSS-img-webp.html
CSS-svg-fill-inherit file:///app0:/testpages/CSS-svg-fill-inherit.html
CSS-svg-child-css file:///app0:/testpages/CSS-svg-child-css.html
CSS-svg-stroke file:///app0:/testpages/CSS-svg-stroke.html
CSS-svg-aa file:///app0:/testpages/CSS-svg-aa.html
CSS-flex-column-automin file:///app0:/testpages/CSS-flex-column-automin.html
JS-style-invalid file:///app0:/testpages/JS-style-invalid.html
CSS-border-radius file:///app0:/testpages/CSS-border-radius.html
JS-float-insert file:///app0:/testpages/JS-float-insert.html
CSS-float-insert-ref file:///app0:/testpages/CSS-float-insert-ref.html
JS-float-insert-one file:///app0:/testpages/JS-float-insert-one.html
CSS-float-insert-one-ref file:///app0:/testpages/CSS-float-insert-one-ref.html
JS-table-cell-text file:///app0:/testpages/JS-table-cell-text.html
CSS-table-cell-text-ref file:///app0:/testpages/CSS-table-cell-text-ref.html
JS-table-cell-float file:///app0:/testpages/JS-table-cell-float.html
CSS-table-cell-float-ref file:///app0:/testpages/CSS-table-cell-float-ref.html
JS-remove-controls file:///app0:/testpages/JS-remove-controls.html
CSS-remove-controls-ref file:///app0:/testpages/CSS-remove-controls-ref.html
JS-table-cell-class file:///app0:/testpages/JS-table-cell-class.html
CSS-table-cell-class-ref file:///app0:/testpages/CSS-table-cell-class-ref.html
JS-style-attr file:///app0:/testpages/JS-style-attr.html
CSS-style-attr-ref file:///app0:/testpages/CSS-style-attr-ref.html
JS-flex-restyle file:///app0:/testpages/JS-flex-restyle.html
CSS-flex-restyle-ref file:///app0:/testpages/CSS-flex-restyle-ref.html
JS-flex-items file:///app0:/testpages/JS-flex-items.html
CSS-flex-items-ref file:///app0:/testpages/CSS-flex-items-ref.html
JS-flex-leaf file:///app0:/testpages/JS-flex-leaf.html
CSS-flex-leaf-ref file:///app0:/testpages/CSS-flex-leaf-ref.html
JS-only-child file:///app0:/testpages/JS-only-child.html
CSS-only-child-ref file:///app0:/testpages/CSS-only-child-ref.html
JS-sib-not file:///app0:/testpages/JS-sib-not.html
CSS-sib-not-ref file:///app0:/testpages/CSS-sib-not-ref.html
JS-struct-ctx file:///app0:/testpages/JS-struct-ctx.html
CSS-struct-ctx-ref file:///app0:/testpages/CSS-struct-ctx-ref.html
JS-nth-type file:///app0:/testpages/JS-nth-type.html
CSS-nth-type-ref file:///app0:/testpages/CSS-nth-type-ref.html
JS-cdp file:///app0:/testpages/JS-cdp.html
CSS-cdp-ref file:///app0:/testpages/CSS-cdp-ref.html
JS-kept-table file:///app0:/testpages/JS-kept-table.html
CSS-kept-table-ref file:///app0:/testpages/CSS-kept-table-ref.html
JS-attr-scan file:///app0:/testpages/JS-attr-scan.html
CSS-attr-scan-ref file:///app0:/testpages/CSS-attr-scan-ref.html
JS-attr-index file:///app0:/testpages/JS-attr-index.html
CSS-attr-index-ref file:///app0:/testpages/CSS-attr-index-ref.html
JS-attr-seed file:///app0:/testpages/JS-attr-seed.html
CSS-attr-seed-ref file:///app0:/testpages/CSS-attr-seed-ref.html
JS-cpenv-drop file:///app0:/testpages/JS-cpenv-drop.html
CSS-cpenv-drop-ref file:///app0:/testpages/CSS-cpenv-drop-ref.html
JS-font-fallback file:///app0:/testpages/JS-font-fallback.html
JS-style-shared file:///app0:/testpages/JS-style-shared.html
CSS-style-shared-ref file:///app0:/testpages/CSS-style-shared-ref.html
JS-gcs-retain file:///app0:/testpages/JS-gcs-retain.html
CSS-gcs-retain-ref file:///app0:/testpages/CSS-gcs-retain-ref.html
JS-img-scratch file:///app0:/testpages/JS-img-scratch.html
CSS-img-scratch-ref file:///app0:/testpages/CSS-img-scratch-ref.html
CSS-big-inline file:///app0:/testpages/CSS-big-inline.html
CSS-big-inline-ref file:///app0:/testpages/CSS-big-inline-ref.html
CSS-light-dark-one file:///app0:/testpages/CSS-light-dark-one.html
CSS-light-dark-one-ref file:///app0:/testpages/CSS-light-dark-one-ref.html
JS-geom-batch-dedupe file:///app0:/testpages/JS-geom-batch-dedupe.html
JS-data-img file:///app0:/testpages/JS-data-img.html
CSS-revert-lazy file:///app0:/testpages/CSS-revert-lazy.html
CSS-revert-lazy-ref file:///app0:/testpages/CSS-revert-lazy-ref.html
CSS-visited-memo file:///app0:/testpages/CSS-visited-memo.html
CSS-visited-memo-ref file:///app0:/testpages/CSS-visited-memo-ref.html
CSS-revert-many file:///app0:/testpages/CSS-revert-many.html
CSS-revert-many-ref file:///app0:/testpages/CSS-revert-many-ref.html
JS-cpenv-varfree file:///app0:/testpages/JS-cpenv-varfree.html
CSS-cpenv-varfree-ref file:///app0:/testpages/CSS-cpenv-varfree-ref.html
CSS-select-fail file:///app0:/testpages/CSS-select-fail.html
JS-cpvar-memo file:///app0:/testpages/JS-cpvar-memo.html
CSS-cpvar-memo-ref file:///app0:/testpages/CSS-cpvar-memo-ref.html
JS-data-url-mime file:///app0:/testpages/JS-data-url-mime.html
JS-svg-img file:///app0:/testpages/JS-svg-img.html
JS-svg-vb file:///app0:/testpages/JS-svg-vb.html
JS-selector-engine file:///app0:/testpages/JS-selector-engine.html
JS-sheet-order file:///app0:/testpages/JS-sheet-order.html
CSS-sheet-order-ref file:///app0:/testpages/CSS-sheet-order-ref.html
JS-style-inplace file:///app0:/testpages/JS-style-inplace.html
CSS-style-inplace-ref file:///app0:/testpages/CSS-style-inplace-ref.html
JS-regex-prefilter file:///app0:/testpages/JS-regex-prefilter.html
CSS-regex-prefilter-ref file:///app0:/testpages/CSS-regex-prefilter-ref.html
JS-map-hash file:///app0:/testpages/JS-map-hash.html
CSS-map-hash-ref file:///app0:/testpages/CSS-map-hash-ref.html
JS-is-depth file:///app0:/testpages/JS-is-depth.html
CSS-is-depth-ref file:///app0:/testpages/CSS-is-depth-ref.html
JS-where-subject file:///app0:/testpages/JS-where-subject.html
CSS-where-subject-ref file:///app0:/testpages/CSS-where-subject-ref.html
JS-batch-layout file:///app0:/testpages/JS-batch-layout.html
CSS-batch-layout-ref file:///app0:/testpages/CSS-batch-layout-ref.html
JS-struct-outer file:///app0:/testpages/JS-struct-outer.html
CSS-struct-outer-ref file:///app0:/testpages/CSS-struct-outer-ref.html
JS-gains-box file:///app0:/testpages/JS-gains-box.html
CSS-gains-box-ref file:///app0:/testpages/CSS-gains-box-ref.html
JS-text-join file:///app0:/testpages/JS-text-join.html
CSS-text-join-ref file:///app0:/testpages/CSS-text-join-ref.html
JS-timer-burst file:///app0:/testpages/JS-timer-burst.html
CSS-timer-burst-ref file:///app0:/testpages/CSS-timer-burst-ref.html
JS-mutobs-match file:///app0:/testpages/JS-mutobs-match.html
CSS-mutobs-match-ref file:///app0:/testpages/CSS-mutobs-match-ref.html
JS-doc-tree file:///app0:/testpages/JS-doc-tree.html
CSS-doc-tree-ref file:///app0:/testpages/CSS-doc-tree-ref.html
JS-flex-in-table file:///app0:/testpages/JS-flex-in-table.html
CSS-flex-in-table-ref file:///app0:/testpages/CSS-flex-in-table-ref.html
JS-visited-frag file:///app0:/testpages/JS-visited-frag.html
CSS-visited-frag-ref file:///app0:/testpages/CSS-visited-frag-ref.html
JS-id-detached file:///app0:/testpages/JS-id-detached.html
CSS-id-detached-ref file:///app0:/testpages/CSS-id-detached-ref.html
JS-alloc-pool file:///app0:/testpages/JS-alloc-pool.html
CSS-alloc-pool-ref file:///app0:/testpages/CSS-alloc-pool-ref.html
JS-gen-empty file:///app0:/testpages/JS-gen-empty.html
CSS-gen-empty-ref file:///app0:/testpages/CSS-gen-empty-ref.html
JS-gen-empty-sib file:///app0:/testpages/JS-gen-empty-sib.html
CSS-gen-empty-sib-ref file:///app0:/testpages/CSS-gen-empty-sib-ref.html
JS-counters-local file:///app0:/testpages/JS-counters-local.html
CSS-counters-local-ref file:///app0:/testpages/CSS-counters-local-ref.html
JS-bg-objects file:///app0:/testpages/JS-bg-objects.html
CSS-bg-objects-ref file:///app0:/testpages/CSS-bg-objects-ref.html
JS-objects-relink file:///app0:/testpages/JS-objects-relink.html
CSS-objects-relink-ref file:///app0:/testpages/CSS-objects-relink-ref.html
JS-attr-noop file:///app0:/testpages/JS-attr-noop.html
JS-block-subtree file:///app0:/testpages/JS-block-subtree.html
CSS-block-subtree-ref file:///app0:/testpages/CSS-block-subtree-ref.html
JS-mixed-siblings file:///app0:/testpages/JS-mixed-siblings.html
CSS-mixed-siblings-ref file:///app0:/testpages/CSS-mixed-siblings-ref.html
JS-late-append file:///app0:/testpages/JS-late-append.html
CSS-late-append-ref file:///app0:/testpages/CSS-late-append-ref.html
JS-late-append-struct file:///app0:/testpages/JS-late-append-struct.html
CSS-late-append-struct-ref file:///app0:/testpages/CSS-late-append-struct-ref.html
JS-struct-scoped file:///app0:/testpages/JS-struct-scoped.html
CSS-struct-scoped-ref file:///app0:/testpages/CSS-struct-scoped-ref.html
JS-struct-dir file:///app0:/testpages/JS-struct-dir.html
CSS-struct-dir-ref file:///app0:/testpages/CSS-struct-dir-ref.html
JS-struct-hits file:///app0:/testpages/JS-struct-hits.html
CSS-struct-hits-ref file:///app0:/testpages/CSS-struct-hits-ref.html
JS-leaf-insert file:///app0:/testpages/JS-leaf-insert.html
CSS-leaf-insert-ref file:///app0:/testpages/CSS-leaf-insert-ref.html
JS-style-sib-local file:///app0:/testpages/JS-style-sib-local.html
CSS-style-sib-local-ref file:///app0:/testpages/CSS-style-sib-local-ref.html
JS-style-sib-risk file:///app0:/testpages/JS-style-sib-risk.html
CSS-style-sib-risk-ref file:///app0:/testpages/CSS-style-sib-risk-ref.html
JS-sib-unreadable file:///app0:/testpages/JS-sib-unreadable.html
CSS-sib-unreadable-ref file:///app0:/testpages/CSS-sib-unreadable-ref.html
JS-sib-universal file:///app0:/testpages/JS-sib-universal.html
CSS-sib-universal-ref file:///app0:/testpages/CSS-sib-universal-ref.html
JS-class-unnamed file:///app0:/testpages/JS-class-unnamed.html
CSS-class-unnamed-ref file:///app0:/testpages/CSS-class-unnamed-ref.html
JS-class-unnamed-attr file:///app0:/testpages/JS-class-unnamed-attr.html
CSS-class-unnamed-attr-ref file:///app0:/testpages/CSS-class-unnamed-attr-ref.html
JS-sheet-noop file:///app0:/testpages/JS-sheet-noop.html
CSS-sheet-noop-ref file:///app0:/testpages/CSS-sheet-noop-ref.html
JS-inline-mid file:///app0:/testpages/JS-inline-mid.html
CSS-inline-mid-ref file:///app0:/testpages/CSS-inline-mid-ref.html
JS-attr-restyle file:///app0:/testpages/JS-attr-restyle.html
CSS-attr-restyle-ref file:///app0:/testpages/CSS-attr-restyle-ref.html
JS-domparser-svg file:///app0:/testpages/JS-domparser-svg.html
CSS-domparser-svg-ref file:///app0:/testpages/CSS-domparser-svg-ref.html
JS-root-noop file:///app0:/testpages/JS-root-noop.html
CSS-root-noop-ref file:///app0:/testpages/CSS-root-noop-ref.html
JS-float-marker file:///app0:/testpages/JS-float-marker.html
CSS-float-marker-ref file:///app0:/testpages/CSS-float-marker-ref.html
JS-style-detach-noop file:///app0:/testpages/JS-style-detach-noop.html
CSS-style-detach-noop-ref file:///app0:/testpages/CSS-style-detach-noop-ref.html
JS-flex-below file:///app0:/testpages/JS-flex-below.html
CSS-flex-below-ref file:///app0:/testpages/CSS-flex-below-ref.html
JS-control-restyle file:///app0:/testpages/JS-control-restyle.html
CSS-control-restyle-ref file:///app0:/testpages/CSS-control-restyle-ref.html
JS-control-js file:///app0:/testpages/JS-control-js.html
CSS-control-js-ref file:///app0:/testpages/CSS-control-js-ref.html
JS-content-whole file:///app0:/testpages/JS-content-whole.html
CSS-content-whole-ref file:///app0:/testpages/CSS-content-whole-ref.html
JS-reflect-proto file:///app0:/testpages/JS-reflect-proto.html
JS-style-noop file:///app0:/testpages/JS-style-noop.html
JS-sib-func file:///app0:/testpages/JS-sib-func.html
CSS-sib-func-ref file:///app0:/testpages/CSS-sib-func-ref.html
JS-block-oc2 file:///app0:/testpages/JS-block-oc2.html
CSS-block-oc2-ref file:///app0:/testpages/CSS-block-oc2-ref.html
JS-struct-hidden file:///app0:/testpages/JS-struct-hidden.html
CSS-struct-hidden-ref file:///app0:/testpages/CSS-struct-hidden-ref.html
JS-control-inert file:///app0:/testpages/JS-control-inert.html
CSS-control-inert-ref file:///app0:/testpages/CSS-control-inert-ref.html
JS-block-whole file:///app0:/testpages/JS-block-whole.html
CSS-block-whole-ref file:///app0:/testpages/CSS-block-whole-ref.html
JS-detach-convert file:///app0:/testpages/JS-detach-convert.html
CSS-detach-convert-ref file:///app0:/testpages/CSS-detach-convert-ref.html
JS-detach-root file:///app0:/testpages/JS-detach-root.html
CSS-detach-root-ref file:///app0:/testpages/CSS-detach-root-ref.html
JS-where-scope file:///app0:/testpages/JS-where-scope.html
CSS-where-scope-ref file:///app0:/testpages/CSS-where-scope-ref.html
JS-struct-case file:///app0:/testpages/JS-struct-case.html
CSS-struct-case-ref file:///app0:/testpages/CSS-struct-case-ref.html
JS-root-scope file:///app0:/testpages/JS-root-scope.html
CSS-root-scope-ref file:///app0:/testpages/CSS-root-scope-ref.html
JS-root-var file:///app0:/testpages/JS-root-var.html
CSS-root-var-ref file:///app0:/testpages/CSS-root-var-ref.html
JS-sheet-scope2 file:///app0:/testpages/JS-sheet-scope2.html
CSS-sheet-scope2-ref file:///app0:/testpages/CSS-sheet-scope2-ref.html
JS-sheet-remove-scope file:///app0:/testpages/JS-sheet-remove-scope.html
CSS-sheet-remove-scope-ref file:///app0:/testpages/CSS-sheet-remove-scope-ref.html
JS-textdecode file:///app0:/testpages/JS-textdecode.html
CSS-textdecode-ref file:///app0:/testpages/CSS-textdecode-ref.html
JS-flex-own file:///app0:/testpages/JS-flex-own.html
CSS-flex-own-ref file:///app0:/testpages/CSS-flex-own-ref.html
JS-media-new file:///app0:/testpages/JS-media-new.html
CSS-media-new-ref file:///app0:/testpages/CSS-media-new-ref.html
JS-block-blocks file:///app0:/testpages/JS-block-blocks.html
CSS-block-blocks-ref file:///app0:/testpages/CSS-block-blocks-ref.html
JS-join-lines file:///app0:/testpages/JS-join-lines.html
CSS-join-lines-ref file:///app0:/testpages/CSS-join-lines-ref.html
JS-sheet-inplace file:///app0:/testpages/JS-sheet-inplace.html
CSS-sheet-inplace-ref file:///app0:/testpages/CSS-sheet-inplace-ref.html
JS-class-sib-parent file:///app0:/testpages/JS-class-sib-parent.html
CSS-class-sib-parent-ref file:///app0:/testpages/CSS-class-sib-parent-ref.html
JS-empty-sib-parent file:///app0:/testpages/JS-empty-sib-parent.html
CSS-empty-sib-parent-ref file:///app0:/testpages/CSS-empty-sib-parent-ref.html
JS-rm-objects file:///app0:/testpages/JS-rm-objects.html
CSS-rm-objects-ref file:///app0:/testpages/CSS-rm-objects-ref.html
JS-inline-block-inner file:///app0:/testpages/JS-inline-block-inner.html
CSS-inline-block-inner-ref file:///app0:/testpages/CSS-inline-block-inner-ref.html
JS-new-nonplain file:///app0:/testpages/JS-new-nonplain.html
CSS-new-nonplain-ref file:///app0:/testpages/CSS-new-nonplain-ref.html
JS-sheet-pending file:///app0:/testpages/JS-sheet-pending.html
CSS-sheet-pending-ref file:///app0:/testpages/CSS-sheet-pending-ref.html
JS-root-restyle file:///app0:/testpages/JS-root-restyle.html
CSS-root-restyle-ref file:///app0:/testpages/CSS-root-restyle-ref.html
JS-restyle-mixed-parent file:///app0:/testpages/JS-restyle-mixed-parent.html
CSS-restyle-mixed-parent-ref file:///app0:/testpages/CSS-restyle-mixed-parent-ref.html
JS-detached-attr file:///app0:/testpages/JS-detached-attr.html
CSS-detached-attr-ref file:///app0:/testpages/CSS-detached-attr-ref.html
JS-unhide-removal file:///app0:/testpages/JS-unhide-removal.html
CSS-unhide-removal-ref file:///app0:/testpages/CSS-unhide-removal-ref.html
JS-over-coalesce file:///app0:/testpages/JS-over-coalesce.html
CSS-over-coalesce-ref file:///app0:/testpages/CSS-over-coalesce-ref.html
JS-sib-root-attr file:///app0:/testpages/JS-sib-root-attr.html
CSS-sib-root-attr-ref file:///app0:/testpages/CSS-sib-root-attr-ref.html
JS-root-struct file:///app0:/testpages/JS-root-struct.html
CSS-root-struct-ref file:///app0:/testpages/CSS-root-struct-ref.html
JS-mixed-anon file:///app0:/testpages/JS-mixed-anon.html
CSS-mixed-anon-ref file:///app0:/testpages/CSS-mixed-anon-ref.html
JS-img-inert-attr file:///app0:/testpages/JS-img-inert-attr.html
CSS-img-inert-attr-ref file:///app0:/testpages/CSS-img-inert-attr-ref.html
JS-sib-noparent file:///app0:/testpages/JS-sib-noparent.html
CSS-sib-noparent-ref file:///app0:/testpages/CSS-sib-noparent-ref.html
JS-restyle-odd-parent file:///app0:/testpages/JS-restyle-odd-parent.html
CSS-restyle-odd-parent-ref file:///app0:/testpages/CSS-restyle-odd-parent-ref.html
JS-count-flex file:///app0:/testpages/JS-count-flex.html
CSS-count-flex-ref file:///app0:/testpages/CSS-count-flex-ref.html
JS-id-sib file:///app0:/testpages/JS-id-sib.html
CSS-id-sib-ref file:///app0:/testpages/CSS-id-sib-ref.html
JS-unmeasured-ib file:///app0:/testpages/JS-unmeasured-ib.html
CSS-unmeasured-ib-ref file:///app0:/testpages/CSS-unmeasured-ib-ref.html
JS-root-pos file:///app0:/testpages/JS-root-pos.html
CSS-root-pos-ref file:///app0:/testpages/CSS-root-pos-ref.html
CSS-style-noop-ref file:///app0:/testpages/CSS-style-noop-ref.html
JS-sib-tail file:///app0:/testpages/JS-sib-tail.html
CSS-sib-tail-ref file:///app0:/testpages/CSS-sib-tail-ref.html
JS-flex-buttons file:///app0:/testpages/JS-flex-buttons.html
CSS-flex-buttons-ref file:///app0:/testpages/CSS-flex-buttons-ref.html
JS-head-attr file:///app0:/testpages/JS-head-attr.html
CSS-head-attr-ref file:///app0:/testpages/CSS-head-attr-ref.html
JS-class-churn file:///app0:/testpages/JS-class-churn.html
CSS-class-churn-ref file:///app0:/testpages/CSS-class-churn-ref.html
JS-object-rebuild file:///app0:/testpages/JS-object-rebuild.html
CSS-object-rebuild-ref file:///app0:/testpages/CSS-object-rebuild-ref.html
JS-style-detach file:///app0:/testpages/JS-style-detach.html
CSS-style-detach-ref file:///app0:/testpages/CSS-style-detach-ref.html
NET-js-link-detach http://127.0.0.1:$HP/NET-js-link-detach.html
CSS-link-detach-ref file:///app0:/testpages/CSS-link-detach-ref.html
NET-js-link-preload http://127.0.0.1:$HP/NET-js-link-preload.html
CSS-link-preload-ref file:///app0:/testpages/CSS-link-preload-ref.html
CSS-svg-reltq file:///app0:/testpages/CSS-svg-reltq.html
IMG-standalone file:///app0:/testpages/opimg-20.png
CSS-census file:///app0:/testpages/CSS-census.html
CSS-intrinsic file:///app0:/testpages/CSS-intrinsic-width.html
JS-event-order file:///app0:/testpages/JS-event-order.html
JS-capture-target file:///app0:/testpages/JS-capture-target.html
JS-event-phase file:///app0:/testpages/JS-event-phase.html
JS-apis file:///app0:/testpages/JS-apis.html
JS-module file:///app0:/testpages/JS-module.html
JS-module-http http://127.0.0.1:$HP/JS-module.html
JS-xrealm file:///app0:/testpages/JS-xrealm.html
JS-popup file:///app0:/testpages/JS-popup.html
JS-scriptload file:///app0:/testpages/JS-scriptload.html
CSS-fill-alpha file:///app0:/testpages/CSS-fill-alpha.html
JS-big-strings file:///app0:/testpages/JS-big-strings.html
JS-url-fuzz file:///app0:/testpages/JS-url-fuzz.html
JS-img-empty-src file:///app0:/testpages/JS-img-empty-src.html
CSS-image-stride file:///app0:/testpages/CSS-image-stride.html
CSS-svg-smooth-curve file:///app0:/testpages/CSS-svg-smooth-curve.html
JS-match-media file:///app0:/testpages/JS-match-media.html
CSS-svg-shrink-fit file:///app0:/testpages/CSS-svg-shrink-fit.html
CSS-line-start-space file:///app0:/testpages/CSS-line-start-space.html
CSS-table-height file:///app0:/testpages/CSS-table-height.html
CSS-line-height-zero file:///app0:/testpages/CSS-line-height-zero.html
CSS-nowrap-inline file:///app0:/testpages/CSS-nowrap-inline.html
CSS-inline-wrap-rect file:///app0:/testpages/CSS-inline-wrap-rect.html
CSS-list-markers file:///app0:/testpages/CSS-list-markers.html
CSS-float-stacking file:///app0:/testpages/CSS-float-stacking.html
CSS-all-shorthand file:///app0:/testpages/CSS-all-shorthand.html
CSS-flex-replaced-max file:///app0:/testpages/CSS-flex-replaced-max.html
CSS-svg-img-maxwidth file:///app0:/testpages/CSS-svg-img-maxwidth.html
JS-table-api file:///app0:/testpages/JS-table-api.html
JS-zindex-computed file:///app0:/testpages/JS-zindex-computed.html
JS-computed-style-early file:///app0:/testpages/JS-computed-style-early.html
JS-compat-mode file:///app0:/testpages/JS-compat-mode.html
CSS-dir-attribute file:///app0:/testpages/CSS-dir-attribute.html
CSS-attr-case-flag file:///app0:/testpages/CSS-attr-case-flag.html
CSS-flex-pseudo file:///app0:/testpages/CSS-flex-pseudo.html
CSS-justify-content-keywords file:///app0:/testpages/CSS-justify-content-keywords.html
CSS-align-keywords file:///app0:/testpages/CSS-align-keywords.html
CSS-grid-stretch file:///app0:/testpages/CSS-grid-stretch.html
CSS-align-overflow-position file:///app0:/testpages/CSS-align-overflow-position.html
CSS-grid-rows-sheet file:///app0:/testpages/CSS-grid-rows-sheet.html
CSS-grid-fr-rows file:///app0:/testpages/CSS-grid-fr-rows.html
CSS-grid-rows-keywords file:///app0:/testpages/CSS-grid-rows-keywords.html
CSS-grid-minmax-rows file:///app0:/testpages/CSS-grid-minmax-rows.html
IMG-svg-intrinsic-size file:///app0:/testpages/IMG-svg-intrinsic-size.html
JS-canvas-draw-svg file:///app0:/testpages/JS-canvas-draw-svg.html
CSS-box-shadow-blur file:///app0:/testpages/CSS-box-shadow-blur.html
CSS-flex-min-height file:///app0:/testpages/CSS-flex-min-height.html
JS-data-url-cap file:///app0:/testpages/JS-data-url-cap.html
CSS-grid-row-sizing file:///app0:/testpages/CSS-grid-row-sizing.html
CSS-grid-auto-rows file:///app0:/testpages/CSS-grid-auto-rows.html
CSS-grid-stretch-nested file:///app0:/testpages/CSS-grid-stretch-nested.html
CSS-grid-auto-margins file:///app0:/testpages/CSS-grid-auto-margins.html
CSS-flex-specified-min file:///app0:/testpages/CSS-flex-specified-min.html
CSS-transform-scale-zero file:///app0:/testpages/CSS-transform-scale-zero.html
CSS-offcanvas-calc file:///app0:/testpages/CSS-offcanvas-calc.html
JS-computed-logical-props file:///app0:/testpages/JS-computed-logical-props.html
CSS-flex-gap-intrinsic file:///app0:/testpages/CSS-flex-gap-intrinsic.html
CSS-flex-shorthand-basis file:///app0:/testpages/CSS-flex-shorthand-basis.html
CSS-grid-content-tracks file:///app0:/testpages/CSS-grid-content-tracks.html
CSS-grid-implicit-columns file:///app0:/testpages/CSS-grid-implicit-columns.html
HTML-noscript-no-box file:///app0:/testpages/HTML-noscript-no-box.html
CSS-svg-intrinsic-attrs file:///app0:/testpages/CSS-svg-intrinsic-attrs.html
CSS-mask-image-tint file:///app0:/testpages/CSS-mask-image-tint.html
HTML-button-pseudo file:///app0:/testpages/HTML-button-pseudo.html
CSS-minmax-height-pct file:///app0:/testpages/CSS-minmax-height-pct.html
tf631 file:///app0:/testpages/tf631.html
CSS-object-position-keywords file:///app0:/testpages/CSS-object-position-keywords.html
IMG-late-redraw file:///app0:/testpages/IMG-late-redraw.html
IMG-gif-animate file:///app0:/testpages/IMG-gif-animate.html
IMG-gif-loop file:///app0:/testpages/IMG-gif-loop.html
CSS-object-position-4value file:///app0:/testpages/CSS-object-position-4value.html
CSS-object-position-overflow file:///app0:/testpages/CSS-object-position-overflow.html
CSS-flex-abspos-inline file:///app0:/testpages/CSS-flex-abspos-inline.html
CSS-grid-abspos-child file:///app0:/testpages/CSS-grid-abspos-child.html
CSS-svg-pct-height file:///app0:/testpages/CSS-svg-pct-height.html
CSS-674-flexstretch file:///app0:/testpages/CSS-674-flexstretch.html
CSS-674-flexcenter file:///app0:/testpages/CSS-674-flexcenter.html
CSS-674-pseudo-last file:///app0:/testpages/CSS-674-pseudo-last.html
CSS-674-crumb file:///app0:/testpages/CSS-674-crumb.html
CSS-674-separator file:///app0:/testpages/CSS-674-separator.html
CSS-674-separator-ib file:///app0:/testpages/CSS-674-separator-ib.html
CSS-674-tallest-ib file:///app0:/testpages/CSS-674-tallest-ib.html
CSS-674-heading file:///app0:/testpages/CSS-674-heading.html
CSS-674-themevar file:///app0:/testpages/CSS-674-themevar.html
CSS-hyphens file:///app0:/testpages/CSS-hyphens.html
CSS-688-fixed-maxheight file:///app0:/testpages/CSS-688-fixed-maxheight.html
CSS-688-flex-hidden file:///app0:/testpages/CSS-688-flex-hidden.html
CSS-688-badge file:///app0:/testpages/CSS-688-badge.html
CSS-688-zindex file:///app0:/testpages/CSS-688-zindex.html
SVG-674-currentcolor file:///app0:/testpages/SVG-674-currentcolor.html
CSS-683-varcalc file:///app0:/testpages/CSS-683-varcalc.html
CSS-683-pxcalc file:///app0:/testpages/CSS-683-pxcalc.html
CSS-692-var-inherit file:///app0:/testpages/CSS-692-var-inherit.html
CSS-692-calc-radius file:///app0:/testpages/CSS-692-calc-radius.html
CSS-683-cds-host file:///app0:/testpages/CSS-683-cds-host.html
CSS-683-cds-served file:///app0:/testpages/CSS-683-cds-served.html
CSS-683-served-has file:///app0:/testpages/CSS-683-served-has.html
CSS-683-consent-media file:///app0:/testpages/CSS-683-consent-media.html
CSS-cascade-layers file:///app0:/testpages/CSS-cascade-layers.html
CSS-694-layer-primary file:///app0:/testpages/CSS-694-layer-primary.html
CSS-696-layer-edges file:///app0:/testpages/CSS-696-layer-edges.html
# Unit 691 (jquery.com home): pull/push float pair, header sprite
# duplication, rgba nav panel, typesense-minibar search icon, and the
# download-button icon. See notes/691 in the unit working copy.
CSS-691-features file:///app0:/testpages/CSS-691-features.html
CSS-691-gnav file:///app0:/testpages/CSS-691-gnav.html
CSS-691-nav file:///app0:/testpages/CSS-691-nav.html
CSS-691-search file:///app0:/testpages/CSS-691-search.html
CSS-691-download file:///app0:/testpages/CSS-691-download.html
CSS-700-placeholder file:///app0:/testpages/CSS-700-placeholder.html
JS-699-sib-reach file:///app0:/testpages/JS-699-sib-reach.html
JS-699-sib-mixed file:///app0:/testpages/JS-699-sib-mixed.html
CSS-701-shadow-scroll file:///app0:/testpages/CSS-701-shadow-scroll.html
CSS-701-text-alpha file:///app0:/testpages/CSS-701-text-alpha.html
CSS-701-shadow-corners file:///app0:/testpages/CSS-701-shadow-corners.html
DOM-702-adjacent file:///app0:/testpages/DOM-702-adjacent.html
DOM-702-context file:///app0:/testpages/DOM-702-context.html
CSS-698-line-height file:///app0:/testpages/CSS-698-line-height.html
CSS-705-linebreak file:///app0:/testpages/CSS-705-linebreak.html
CSS-707-strokes file:///app0:/testpages/CSS-707-strokes.html
CSS-709-values file:///app0:/testpages/CSS-709-values.html
CSS-710-justify-items file:///app0:/testpages/CSS-710-justify-items.html
CSS-711-fill-rule file:///app0:/testpages/CSS-711-fill-rule.html
CSS-691b-invert file:///app0:/testpages/CSS-691b-invert.html
CSS-706-bidi file:///app0:/testpages/CSS-706-bidi.html
JS-713-title file:///app0:/testpages/JS-713-title.html
JS-714-srcset file:///app0:/testpages/JS-714-srcset.html
JS-715-source-track file:///app0:/testpages/JS-715-source-track.html
JS-704-struct-bound file:///app0:/testpages/JS-704-struct-bound.html
CSS-704-struct-bound-ref file:///app0:/testpages/CSS-704-struct-bound-ref.html
JS-704-struct-wide file:///app0:/testpages/JS-704-struct-wide.html
CSS-704-struct-wide-ref file:///app0:/testpages/CSS-704-struct-wide-ref.html
JS-704-nested-marks file:///app0:/testpages/JS-704-nested-marks.html
CSS-704-nested-marks-ref file:///app0:/testpages/CSS-704-nested-marks-ref.html
JS-708-remeasure file:///app0:/testpages/JS-708-remeasure.html
JS-708-thrash file:///app0:/testpages/JS-708-thrash.html
FORM-716-unowned file:///app0:/testpages/FORM-716-unowned.html
CSS-718-baseline file:///app0:/testpages/CSS-718-baseline.html
CSS-718-decoration file:///app0:/testpages/CSS-718-decoration.html
CSS-729-line-through-glyph file:///app0:/testpages/CSS-729-line-through-glyph.html
JS-723-sib-parent file:///app0:/testpages/JS-723-sib-parent.html
CSS-723-sib-parent-ref file:///app0:/testpages/CSS-723-sib-parent-ref.html
JS-723-hidden file:///app0:/testpages/JS-723-hidden.html
CSS-723-hidden-ref file:///app0:/testpages/CSS-723-hidden-ref.html
CSS-719-trailing-br file:///app0:/testpages/CSS-719-trailing-br.html
JS-720-element-scroll file:///app0:/testpages/JS-720-element-scroll.html
CSS-721-sticky file:///app0:/testpages/CSS-721-sticky.html
CSS-721-clip file:///app0:/testpages/CSS-721-clip.html
CSS-726-line-box file:///app0:/testpages/CSS-726-line-box.html
CSS-726-line-box-quirks file:///app0:/testpages/CSS-726-line-box-quirks.html
CSS-726-img-no-src file:///app0:/testpages/CSS-726-img-no-src.html
CSS-727-drops file:///app0:/testpages/CSS-727-drops.html
FORM-730-size file:///app0:/testpages/FORM-730-size.html
FORM-730-state file:///app0:/testpages/FORM-730-state.html
FORM-730-look file:///app0:/testpages/FORM-730-look.html
CSS-733-overfull-line file:///app0:/testpages/CSS-733-overfull-line.html
CSS-734-words file:///app0:/testpages/CSS-734-words.html
CSS-736-spaces file:///app0:/testpages/CSS-736-spaces.html
CSS-738-thickness file:///app0:/testpages/CSS-738-thickness.html
CSS-741-calc-font-size file:///app0:/testpages/CSS-741-calc-font-size.html
CSS-740-monospace file:///app0:/testpages/CSS-740-monospace.html
CSS-744-layer-first file:///app0:/testpages/CSS-744-layer-first.html
CSS-742-calc file:///app0:/testpages/CSS-742-calc.html
CSS-742-divide file:///app0:/testpages/CSS-742-divide.html
JS-737-float-restyle file:///app0:/testpages/JS-737-float-restyle.html
CSS-737-float-restyle-ref file:///app0:/testpages/CSS-737-float-restyle-ref.html
NET-js-737-moves http://127.0.0.1:$HP/JS-737-moves.html
NET-css-737-moves-ref http://127.0.0.1:$HP/CSS-737-moves-ref.html
QC-753-followups file:///app0:/testpages/QC-753-followups.html
QC-889-followups file:///app0:/testpages/QC-889-followups.html
CSS-732-computed-style file:///app0:/testpages/CSS-732-computed-style.html
JS-732-computed-object file:///app0:/testpages/JS-732-computed-object.html
JS-731-window-names file:///app0:/testpages/JS-731-window-names.html
JS-style-border-names file:///app0:/testpages/JS-style-border-names.html
CSS-747-static-position file:///app0:/testpages/CSS-747-static-position.html
CSS-749-flex-place file:///app0:/testpages/CSS-749-flex-place.html
HTML-724-page file:///app0:/testpages/HTML-724-page.html
HTML-724-fragment file:///app0:/testpages/HTML-724-fragment.html
HTML-724-elements file:///app0:/testpages/HTML-724-elements.html
HTML-724-document file:///app0:/testpages/HTML-724-document.html
HTML-725-name file:///app0:/testpages/HTML-725-name.html
CSS-750-grid file:///app0:/testpages/CSS-750-grid.html
JS-743-write file:///app0:/testpages/JS-743-write.html
JS-743-late file:///app0:/testpages/JS-743-late.html
JS-757-inserted-script file:///app0:/testpages/JS-757-inserted-script.html
JS-758-microtasks file:///app0:/testpages/JS-758-microtasks.html
JS-759-token-list file:///app0:/testpages/JS-759-token-list.html
JS-760-first-measure file:///app0:/testpages/JS-760-first-measure.html
JS-760-quirks file:///app0:/testpages/JS-760-quirks.html
JS-761-client-rects file:///app0:/testpages/JS-761-client-rects.html
JS-762-srcdoc file:///app0:/testpages/JS-762-srcdoc.html
NET-frame-go http://127.0.0.1:$HP/JS-763-frame-go.html
NET-made-frames http://127.0.0.1:$HP/JS-764-made-frames.html
JS-765-made-documents file:///app0:/testpages/JS-765-made-documents.html
JS-766-xml file:///app0:/testpages/JS-766-xml.html
JS-767-sheets-now file:///app0:/testpages/JS-767-sheets-now.html
JS-768-links file:///app0:/testpages/JS-768-links.html
JS-769-shadow-styles file:///app0:/testpages/JS-769-shadow-styles.html
JS-770-env-release file:///app0:/testpages/JS-770-env-release.html
JS-771-early-measure file:///app0:/testpages/JS-771-early-measure.html
JS-771-timer-measure file:///app0:/testpages/JS-771-timer-measure.html
JS-772-lone-controls file:///app0:/testpages/JS-772-lone-controls.html
JS-773-body-height file:///app0:/testpages/JS-773-body-height.html
JS-773-body-height-quirks file:///app0:/testpages/JS-773-body-height-quirks.html
JS-774-parse-measure file:///app0:/testpages/JS-774-parse-measure.html
JS-774-parse-quirks file:///app0:/testpages/JS-774-parse-quirks.html
JS-775-late-charset file:///app0:/testpages/JS-775-late-charset.html
JS-775-late-utf8 file:///app0:/testpages/JS-775-late-utf8.html
JS-776-cell-height file:///app0:/testpages/JS-776-cell-height.html
NET-sheet-wait http://127.0.0.1:$HP/parts/JS-777-sheet-wait.html
NET-late-charset-parts http://127.0.0.1:$HP/parts/JS-777-late-charset-parts.html
JS-778-grid-names file:///app0:/testpages/JS-778-grid-names.html
JS-779-grid-tracks file:///app0:/testpages/JS-779-grid-tracks.html
JS-780-style-object file:///app0:/testpages/JS-780-style-object.html
CSS-781-gradients file:///app0:/testpages/CSS-781-gradients.html
CSS-782-shadows file:///app0:/testpages/CSS-782-shadows.html
JS-782-hit-refs file:///app0:/testpages/JS-782-hit-refs.html
JS-782-hit-once file:///app0:/testpages/JS-782-hit-once.html
JS-783-transforms file:///app0:/testpages/JS-783-transforms.html
CSS-783-move file:///app0:/testpages/CSS-783-move.html
CSS-784-margins file:///app0:/testpages/CSS-784-margins.html
CSS-784-space file:///app0:/testpages/CSS-784-space.html
CSS-785-borders file:///app0:/testpages/CSS-785-borders.html
JS-786-ratio file:///app0:/testpages/JS-786-ratio.html
JS-787-flex file:///app0:/testpages/JS-787-flex.html
JS-788-margins file:///app0:/testpages/JS-788-margins.html
CSS-789-parts file:///app0:/testpages/CSS-789-parts.html
JS-790-pointer file:///app0:/testpages/JS-790-pointer.html
JS-791-clamp file:///app0:/testpages/JS-791-clamp.html
CSS-791-dots file:///app0:/testpages/CSS-791-dots.html
CSS-792-comments file:///app0:/testpages/CSS-792-comments.html
JS-793-nowrap file:///app0:/testpages/JS-793-nowrap.html
JS-794-margins file:///app0:/testpages/JS-794-margins.html
JS-794-sizes file:///app0:/testpages/JS-794-sizes.html
JS-795-generated file:///app0:/testpages/JS-795-generated.html
CSS-795-painted file:///app0:/testpages/CSS-795-painted.html
JS-796-table-padding file:///app0:/testpages/JS-796-table-padding.html
JS-797-text-transform file:///app0:/testpages/JS-797-text-transform.html
JS-798-filter file:///app0:/testpages/JS-798-filter.html
CSS-798-filter file:///app0:/testpages/CSS-798-filter.html
CSS-798-root file:///app0:/testpages/CSS-798-root.html
JS-799-clearfix file:///app0:/testpages/JS-799-clearfix.html
JS-799-below file:///app0:/testpages/JS-799-below.html
JS-800-contents file:///app0:/testpages/JS-800-contents.html
JS-801-inline-blocks file:///app0:/testpages/JS-801-inline-blocks.html
JS-802-balance file:///app0:/testpages/JS-802-balance.html
JS-803-tables file:///app0:/testpages/JS-803-tables.html
JS-803-tables-quirks file:///app0:/testpages/JS-803-tables-quirks.html
CSS-803-tables-painted file:///app0:/testpages/CSS-803-tables-painted.html
JS-804-has file:///app0:/testpages/JS-804-has.html
JS-804-has-changes file:///app0:/testpages/JS-804-has-changes.html
JS-804-has-sheets file:///app0:/testpages/JS-804-has-sheets.html
CSS-804-has-drawn file:///app0:/testpages/CSS-804-has-drawn.html
JS-805-selectors file:///app0:/testpages/JS-805-selectors.html
HTML-806-quirks file:///app0:/testpages/HTML-806-quirks.html
HTML-806-margins file:///app0:/testpages/HTML-806-margins.html
JS-807-left-open file:///app0:/testpages/JS-807-left-open.html
JS-808-clip file:///app0:/testpages/JS-808-clip.html
JS-808-text-shadow file:///app0:/testpages/JS-808-text-shadow.html
CSS-808-clip file:///app0:/testpages/CSS-808-clip.html
CSS-808-text-shadow file:///app0:/testpages/CSS-808-text-shadow.html
JS-809-inline file:///app0:/testpages/JS-809-inline.html
JS-809-inline-local file:///app0:/testpages/JS-809-inline-local.html
JS-809-clear file:///app0:/testpages/JS-809-clear.html
JS-809-early-float file:///app0:/testpages/JS-809-early-float.html
CSS-809-inline-painted file:///app0:/testpages/CSS-809-inline-painted.html
JS-810-items file:///app0:/testpages/JS-810-items.html
CSS-810-floats file:///app0:/testpages/CSS-810-floats.html
CSS-811-svg-inline file:///app0:/testpages/CSS-811-svg-inline.html
CSS-811-svg-image file:///app0:/testpages/CSS-811-svg-image.html
CSS-811-svg-page file:///app0:/testpages/CSS-811-svg-page.html
JS-812-scroll-bars file:///app0:/testpages/JS-812-scroll-bars.html
CSS-812-bars file:///app0:/testpages/CSS-812-bars.html
JS-813-return-false file:///app0:/testpages/JS-813-return-false.html
JS-814-container file:///app0:/testpages/JS-814-container.html
CSS-814-container file:///app0:/testpages/CSS-814-container.html
JS-815-events http://127.0.0.1:$HP/JS-815-events.html
JS-815-nodes http://127.0.0.1:$HP/JS-815-nodes.html
JS-815-reflect http://127.0.0.1:$HP/JS-815-reflect.html
JS-815-gc http://127.0.0.1:$HP/JS-815-gc.html
JS-816-sheet-race http://127.0.0.1:$HP/JS-816-sheet-race.html
JS-817-oom http://127.0.0.1:$HP/JS-817-oom.html
JS-817-nav http://127.0.0.1:$HP/JS-817-nav.html
HTML-818-column-items file:///app0:/testpages/HTML-818-column-items.html
HTML-819-flex-content-width file:///app0:/testpages/HTML-819-flex-content-width.html
HTML-820-font-size-zero file:///app0:/testpages/HTML-820-font-size-zero.html
HTML-821-justify file:///app0:/testpages/HTML-821-justify.html
HTML-822-nowrap-line file:///app0:/testpages/HTML-822-nowrap-line.html
CSS-823-underline-gaps file:///app0:/testpages/CSS-823-underline-gaps.html
HTML-824-beside-floats file:///app0:/testpages/HTML-824-beside-floats.html
HTML-825-unseen-letters file:///app0:/testpages/HTML-825-unseen-letters.html
JS-826-var-order file:///app0:/testpages/JS-826-var-order.html
CSS-827-keywords file:///app0:/testpages/CSS-827-keywords.html
CSS-828-lengths file:///app0:/testpages/CSS-828-lengths.html
HTML-829-defaults file:///app0:/testpages/HTML-829-defaults.html
CSS-830-lines file:///app0:/testpages/CSS-830-lines.html
CSS-831-stacks file:///app0:/testpages/CSS-831-stacks.html
CSS-832-synthetic file:///app0:/testpages/CSS-832-synthetic.html
JS-833-event-path file:///app0:/testpages/JS-833-event-path.html
JS-833-listeners file:///app0:/testpages/JS-833-listeners.html
JS-834-focus file:///app0:/testpages/JS-834-focus.html
JS-834-focus-css file:///app0:/testpages/JS-834-focus-css.html
JS-834-focus-scroll file:///app0:/testpages/JS-834-focus-scroll.html
JS-834-autofocus file:///app0:/testpages/JS-834-autofocus.html
CSS-834-hidden-shadow file:///app0:/testpages/CSS-834-hidden-shadow.html
CSS-834-focus-shadow file:///app0:/testpages/CSS-834-focus-shadow.html
JS-835-dialog file:///app0:/testpages/JS-835-dialog.html
JS-835-dialog-focus file:///app0:/testpages/JS-835-dialog-focus.html
CSS-835-top-layer file:///app0:/testpages/CSS-835-top-layer.html
CSS-835-backdrop file:///app0:/testpages/CSS-835-backdrop.html
CSS-835-top-picture file:///app0:/testpages/CSS-835-top-picture.html
JS-836-timer-order file:///app0:/testpages/JS-836-timer-order.html
JS-837-no-body file:///app0:/testpages/JS-837-no-body.html
JS-838-match-media file:///app0:/testpages/JS-838-match-media.html
CSS-838-media file:///app0:/testpages/CSS-838-media.html
JS-839-svg-dom file:///app0:/testpages/JS-839-svg-dom.html
JS-840-levels file:///app0:/testpages/JS-840-levels.html
JS-841-linked-sheets file:///app0:/testpages/JS-841-linked-sheets.html
CSS-842-svg-fit file:///app0:/testpages/CSS-842-svg-fit.html
JS-842-many-faces file:///app0:/testpages/JS-842-many-faces.html
JS-843-block-align file:///app0:/testpages/JS-843-block-align.html
JS-844-position-axes file:///app0:/testpages/JS-844-position-axes.html
CSS-845-svg-paint file:///app0:/testpages/CSS-845-svg-paint.html
JS-846-early-floats file:///app0:/testpages/JS-846-early-floats.html
JS-847-line-over file:///app0:/testpages/JS-847-line-over.html
JS-848-font-face file:///app0:/testpages/JS-848-font-face.html
JS-848-font-set file:///app0:/testpages/JS-848-font-set.html
JS-848-other-page file:///app0:/testpages/JS-848-other-page.html
JS-849-turned-rects file:///app0:/testpages/JS-849-turned-rects.html
JS-849-skewed file:///app0:/testpages/JS-849-skewed.html
CSS-849-turned file:///app0:/testpages/CSS-849-turned.html
JS-849-turned-hits file:///app0:/testpages/JS-849-turned-hits.html
JS-855-queries file:///app0:/testpages/JS-855-queries.html
JS-856-table-rows file:///app0:/testpages/JS-856-table-rows.html
JS-857-moved file:///app0:/testpages/JS-857-moved.html
JS-858-repeats file:///app0:/testpages/JS-858-repeats.html
JS-859-hyphens file:///app0:/testpages/JS-859-hyphens.html
JS-860-card file:///app0:/testpages/JS-860-card.html
JS-861-full file:///app0:/testpages/JS-861-full.html
JS-862-natives file:///app0:/testpages/JS-862-natives.html
JS-863-dataset file:///app0:/testpages/JS-863-dataset.html
JS-864-once file:///app0:/testpages/JS-864-once.html
JS-865-maps file:///app0:/testpages/JS-865-maps.html
JS-867-siblings file:///app0:/testpages/JS-867-siblings.html
JS-868-late-sheet file:///app0:/testpages/JS-868-late-sheet.html
JS-869-h2 file:///app0:/testpages/JS-869-h2.html
JS-871-far file:///app0:/testpages/JS-871-far.html
CSS-871-far-ref file:///app0:/testpages/CSS-871-far-ref.html
JS-871-full file:///app0:/testpages/JS-871-full.html
JS-870-ids file:///app0:/testpages/JS-870-ids.html
JS-872-select file:///app0:/testpages/JS-872-select.html
JS-873-late file:///app0:/testpages/JS-873-late.html
JS-874-late-charset file:///app0:/testpages/JS-874-late-charset.html
JS-875-shape file:///app0:/testpages/JS-875-shape.html
JS-877-names file:///app0:/testpages/JS-877-names.html
JS-878-imports file:///app0:/testpages/JS-878-imports.html
JS-879-kept file:///app0:/testpages/JS-879-kept.html
JS-880-marker file:///app0:/testpages/JS-880-marker.html
JS-881-in-place file:///app0:/testpages/JS-881-in-place.html
JS-882-changes file:///app0:/testpages/JS-882-changes.html
JS-882-random file:///app0:/testpages/JS-882-random.html
JS-883-observed file:///app0:/testpages/JS-883-observed.html
JS-884-in-view file:///app0:/testpages/JS-884-in-view.html
JS-885-prompt file:///app0:/testpages/JS-885-prompt.html
JS-886-root-style file:///app0:/testpages/JS-886-root-style.html
JS-887-torn file:///app0:/testpages/JS-887-torn.html
JS-887-random file:///app0:/testpages/JS-887-random.html
JS-888-inherit file:///app0:/testpages/JS-888-inherit.html
JS-888-random file:///app0:/testpages/JS-888-random.html
JS-890-empty file:///app0:/testpages/JS-890-empty.html
JS-891-modules file:///app0:/testpages/JS-891-modules.html
JS-893-parse file:///app0:/testpages/JS-893-parse.html
JS-893-of-type file:///app0:/testpages/JS-893-of-type.html
JS-893-empty-style file:///app0:/testpages/JS-893-empty-style.html
JS-894-class-moved file:///app0:/testpages/JS-894-class-moved.html
JS-895-class-deeper file:///app0:/testpages/JS-895-class-deeper.html
QC-896-followups file:///app0:/testpages/QC-896-followups.html
JS-897-corrections file:///app0:/testpages/JS-897-corrections.html
JS-897-brackets file:///app0:/testpages/JS-897-brackets.html
JS-898-hidden-sibling file:///app0:/testpages/JS-898-hidden-sibling.html
JS-902-generated file:///app0:/testpages/JS-902-generated.html
JS-904-many-selectors file:///app0:/testpages/JS-904-many-selectors.html
NET-js-906-left-loading http://127.0.0.1:$HP/JS-906-left-loading.html
JS-907-overflow file:///app0:/testpages/JS-907-overflow.html
JS-908-block-height file:///app0:/testpages/JS-908-block-height.html
JS-909-exceptions file:///app0:/testpages/JS-909-exceptions.html
NET-js-913 http://127.0.0.1:$HP/JS-913-many-contents.html
NET-js-914 http://127.0.0.1:$HP/JS-914-left-running.html
NET-js-915 http://127.0.0.1:$HP/JS-915-text-observed.html
NET-js-916 http://127.0.0.1:$HP/JS-916-frames-taken-out.html
NET-js-919 http://127.0.0.1:$HP/JS-919-many-items.html
NET-js-920 http://127.0.0.1:$HP/JS-920-many-at-once.html
NET-js-928 http://127.0.0.1:$HP/grow-page
JS-922-left-over file:///app0:/testpages/JS-922-left-over.html
JS-922-shadow-random file:///app0:/testpages/JS-922-shadow-random.html
JS-923-selector-c file:///app0:/testpages/JS-923-selector-c.html
JS-923-first-match file:///app0:/testpages/JS-923-first-match.html
JS-929-build-cut-short file:///app0:/testpages/JS-929-build-cut-short.html
JS-930-take-records file:///app0:/testpages/JS-930-take-records.html
NET-js-930 http://127.0.0.1:$HP/JS-930-replace-frames.html
JS-931-suspended file:///app0:/testpages/JS-931-suspended.html
JS-932-removed-elements file:///app0:/testpages/JS-932-removed-elements.html
NET-js-932 http://127.0.0.1:$HP/JS-932-random.html
NET-js-933v http://127.0.0.1:$HP/JS-933-vectors.html
NET-js-933u http://127.0.0.1:$HP/JS-933-usual.html
NET-js-935a http://127.0.0.1:$HP/JS-935-attributes.html
NET-js-935p http://127.0.0.1:$HP/JS-935-pictures.html?loop
NET-js-936 http://127.0.0.1:$HP/JS-936-deep.html
NET-js-938g http://127.0.0.1:$HP/JS-938-let-go.html
NET-js-938k http://127.0.0.1:$HP/JS-938-kept.html
NET-js-938m http://127.0.0.1:$HP/JS-938-after-many.html
NET-js-939 http://127.0.0.1:$HP/JS-939-collect.html
NET-js-941 http://127.0.0.1:$HP/JS-941-frame-listeners.html
JS-942-batches http://127.0.0.1:$HP/JS-942-batches.html
JS-943-scroll-lock http://127.0.0.1:$HP/JS-943-scroll-lock.html
JS-944-sheets-in-the-parse http://127.0.0.1:$HP/JS-944-sheets-in-the-parse.html
JS-945-root-style http://127.0.0.1:$HP/JS-945-root-style.html
JS-946-read-selectors http://127.0.0.1:$HP/JS-946-read-selectors.html
JS-947-pictures-late http://127.0.0.1:$HP/JS-947-pictures-late.html
JS-948-pictures-cut http://127.0.0.1:$HP/JS-948-pictures-cut.html
JS-951-select-in-flex http://127.0.0.1:$HP/JS-951-select-in-flex.html
JS-952-formdata http://127.0.0.1:$HP/JS-952-formdata.html
JS-953-style-text http://127.0.0.1:$HP/JS-953-style-text.html
JS-954-frame-attributes http://127.0.0.1:$HP/JS-954-frame-attributes.html
JS-955-resize http://127.0.0.1:$HP/JS-955-resize.html
JS-955-intersection http://127.0.0.1:$HP/JS-955-intersection.html
JS-955-site http://127.0.0.1:$HP/JS-955-site.html
JS-956-css-text http://127.0.0.1:$HP/JS-956-css-text.html
JS-957-has-reach http://127.0.0.1:$HP/JS-957-has-reach.html
JS-959-font-scope http://127.0.0.1:$HP/JS-959-font-scope.html
JS-960-cut-files file:///app0:/testpages/JS-960-cut-files.html
JS-961-s1 file:///app0:/testpages/JS-961-calls.html?seed=1&steps=600
JS-961-s2 file:///app0:/testpages/JS-961-calls.html?seed=2&steps=600
JS-961-s3 file:///app0:/testpages/JS-961-calls.html?seed=3&steps=600
JS-961-found file:///app0:/testpages/JS-961-found.html
JS-961-grid file:///app0:/testpages/JS-961-grid.html
JS-961-attrnode file:///app0:/testpages/JS-961-attrnode.html
JS-961-clone file:///app0:/testpages/JS-961-clone.html
JS-961-event file:///app0:/testpages/JS-961-event.html
JS-961-media file:///app0:/testpages/JS-961-media.html
JS-963-sheets http://127.0.0.1:$HP/JS-963-sheets.html
JS-964-late-script file:///app0:/testpages/JS-964-late-script.html
JS-965-formstate file:///app0:/testpages/JS-965-formstate.html
JS-965-notnot file:///app0:/testpages/JS-965-notnot.html
JS-966-local file:///app0:/testpages/JS-966-local.html
JS-966-random file:///app0:/testpages/JS-966-random.html?from=1&n=6
JS-966-chains file:///app0:/testpages/JS-966-chains.html?from=110&n=30
JS-970-bare-item file:///app0:/testpages/JS-970-bare-item.html
JS-971-attrs file:///app0:/testpages/JS-971-attrs.html
JS-971-defattr file:///app0:/testpages/JS-971-defattr.html
JS-971-domgaps file:///app0:/testpages/JS-971-domgaps.html
JS-972-local file:///app0:/testpages/JS-972-local.html
JS-972-random file:///app0:/testpages/JS-972-random.html?from=1&n=6
JS-972-timing file:///app0:/testpages/JS-972-timing.html
JS-973-inline-flex file:///app0:/testpages/JS-973-inline-flex.html
JS-972-text file:///app0:/testpages/JS-972-text.html
JS-975-range file:///app0:/testpages/JS-975-range.html
JS-975-lines file:///app0:/testpages/JS-975-lines.html
JS-975-random file:///app0:/testpages/JS-975-random.html
JS-975-probe-margin file:///app0:/testpages/JS-975-probe-margin.html
JS-975-probe-padding file:///app0:/testpages/JS-975-probe-padding.html
JS-975-le25 file:///app0:/testpages/JS-975-le25.html
JS-825-range-rects file:///app0:/testpages/JS-825-range-rects.html
JS-976-broken file:///app0:/testpages/JS-976-broken.html
JS-976-recover file:///app0:/testpages/JS-976-recover.html
JS-977-noselector file:///app0:/testpages/JS-977-noselector.html
JS-978-local file:///app0:/testpages/JS-978-local.html
JS-978-random file:///app0:/testpages/JS-978-random.html?from=1&n=6
JS-978-timing file:///app0:/testpages/JS-978-timing.html
JS-978-shadow file:///app0:/testpages/JS-978-shadow.html
JS-979-text-goes file:///app0:/testpages/JS-979-text-goes.html
JS-980-own-content file:///app0:/testpages/JS-980-own-content.html
JS-981-left file:///app0:/testpages/JS-981-left.html
JS-982-frames-dropped file:///app0:/testpages/JS-982-frames-dropped.html
JS-983-cheap file:///app0:/testpages/JS-983-cheap.html
JS-983-dear file:///app0:/testpages/JS-983-dear.html
JS-983-dear-busy file:///app0:/testpages/JS-983-dear.html?blocks=1000&busy=5&rounds=6
QC-984-followups file:///app0:/testpages/QC-984-followups.html
JS-985-observe-again file:///app0:/testpages/JS-985-observe-again.html
JS-986-tallpercent file:///app0:/testpages/JS-986-tallpercent.html
JS-987-canvas-off file:///app0:/testpages/JS-987-canvas.html?off
JS-987-canvas-none file:///app0:/testpages/JS-987-canvas.html?none
JS-987-canvas-root file:///app0:/testpages/JS-987-canvas.html?root
JS-987-canvas-under file:///app0:/testpages/JS-987-canvas.html?under
JS-987-canvas-new file:///app0:/testpages/JS-987-canvas.html?new
JS-988-abort-any file:///app0:/testpages/JS-988-abort-any.html
JS-989-forms file:///app0:/testpages/JS-989-forms.html
JS-989-handlers file:///app0:/testpages/JS-989-handlers.html
JS-990-late-events file:///app0:/testpages/JS-990-late-events.html
JS-991-transitions file:///app0:/testpages/JS-991-transitions.html
JS-991-frame file:///app0:/testpages/JS-991-frame.html
JS-991-in-handlers file:///app0:/testpages/JS-991-in-handlers.html
JS-992-attrns file:///app0:/testpages/JS-992-attrns.html
JS-992-marks file:///app0:/testpages/JS-992-marks.html
JS-992-range file:///app0:/testpages/JS-992-range.html
JS-993-inert file:///app0:/testpages/JS-993-inert.html
NET-js-994 http://127.0.0.1:$HP/JS-994-import-left.html
QC-995-followups file:///app0:/testpages/QC-995-followups.html
JS-996-fadein file:///app0:/testpages/JS-996-fadein.html
JS-996-toast file:///app0:/testpages/JS-996-toast.html
JS-1003-pseudo file:///app0:/testpages/JS-1003-pseudo.html
NET-js-1001 http://127.0.0.1:$HP/JS-1001-import.html
NET-js-1001-chain http://127.0.0.1:$HP/JS-1001-import-chain.html
JS-1001-import-ring file:///app0:/testpages/JS-1001-import-ring.html
JS-1001-qc995 file:///app0:/testpages/JS-1001-qc995.html
NET-js-1001-held http://127.0.0.1:$HP/JS-1001-held.html
JS-1007-hidden-image file:///app0:/testpages/JS-1007-hidden-image.html
JS-1008-many-classes file:///app0:/testpages/JS-1008-many-classes.html
JS-1005-float-margin file:///app0:/testpages/JS-1005-float-margin.html
SVG-683-varfill file:///app0:/testpages/SVG-683-varfill.html
CSS-689-welcome file:///app0:/testpages/CSS-689-welcome.html
CSS-689-underline file:///app0:/testpages/CSS-689-underline.html
CSS-689-underline-split file:///app0:/testpages/CSS-689-underline-split.html
CSS-693-onetrust-font file:///app0:/testpages/CSS-693-onetrust-font.html
CSS-697-blank-selector file:///app0:/testpages/CSS-697-blank-selector.html
NET-js-streaming http://127.0.0.1:$HP/JS-streaming.html
NET-js-streaming-https https://127.0.0.1:$((HP + 1))/JS-streaming.html
NET-js-fetch-stream http://127.0.0.1:$HP/JS-fetch-stream.html
NET-js-fetch-stream-https https://127.0.0.1:$((HP + 1))/JS-fetch-stream.html
NET-js-fetch-headers http://127.0.0.1:$HP/JS-fetch-headers.html
NET-js-fetch-headers-https https://127.0.0.1:$((HP + 1))/JS-fetch-headers.html
NET-js-history-http http://127.0.0.1:$HP/JS-history.html
NET-js-history-https https://127.0.0.1:$((HP + 1))/JS-history.html
NET-js-storage-http http://127.0.0.1:$HP/JS-storage.html
NET-js-storage-https https://127.0.0.1:$((HP + 1))/JS-storage.html
NET-js-mutation-http http://127.0.0.1:$HP/JS-mutation.html
NET-js-mutation-https https://127.0.0.1:$((HP + 1))/JS-mutation.html
NET-js-fetch-body-http http://127.0.0.1:$HP/JS-fetch-body.html
NET-js-fetch-body-https https://127.0.0.1:$((HP + 1))/JS-fetch-body.html
NET-js-frame-local http://127.0.0.1:$HP/JS-frame-local.html
NET-js-interfaces http://127.0.0.1:$HP/JS-interfaces.html
NET-js-module-async http://127.0.0.1:$HP/JS-module-async.html
NET-js-module-static-async http://127.0.0.1:$HP/JS-module-static-async.html
NET-js-module-dedupe http://127.0.0.1:$HP/JS-module-dedupe.html
NET-js-lazyimg http://127.0.0.1:$HP/JS-lazyimg.html
NET-js-reflow-stall http://127.0.0.1:$HP/JS-reflow-stall.html
NET-js-parse-tail http://127.0.0.1:$HP/JS-parse-tail.html
NET-js-dom-stall http://127.0.0.1:$HP/JS-dom-stall.html
NET-js-batch-burst http://127.0.0.1:$HP/JS-batch-burst.html
NET-js-attr-local http://127.0.0.1:$HP/JS-attr-local.html
NET-js-sheet-census http://127.0.0.1:$HP/JS-sheet-census.html
NET-js-style-absorb http://127.0.0.1:$HP/JS-style-absorb.html
NET-js-sheet-scope http://127.0.0.1:$HP/JS-sheet-scope.html
NET-js-sheet-scope-unb http://127.0.0.1:$HP/JS-sheet-scope-unb.html
NET-js-sheet-scope-quirks http://127.0.0.1:$HP/JS-sheet-scope-quirks.html
NET-js-cssom http://127.0.0.1:$HP/JS-cssom.html
NET-js-cssom-190 http://127.0.0.1:$HP/JS-cssom-190.html
NET-js-abspos191 http://127.0.0.1:$HP/JS-abspos191.html
NET-js-innertext http://127.0.0.1:$HP/JS-innertext.html
NET-js-sanitize http://127.0.0.1:$HP/JS-sanitize.html
NET-js-class-stall http://127.0.0.1:$HP/JS-class-stall.html
NET-js-block-class-stall http://127.0.0.1:$HP/JS-block-class-stall.html
NET-js-block-class-sibling http://127.0.0.1:$HP/JS-block-class-sibling.html
NET-css-sibling-class http://127.0.0.1:$HP/CSS-sibling-class.html
NET-js-list-nested-stall http://127.0.0.1:$HP/JS-list-nested-stall.html
NET-js-list-structural http://127.0.0.1:$HP/JS-list-structural.html
NET-js-block-sibling-insert http://127.0.0.1:$HP/JS-block-sibling-insert.html
NET-js-has193 http://127.0.0.1:$HP/JS-has193.html
NET-js-flex-stretch-maxheight http://127.0.0.1:$HP/JS-flex-stretch-maxheight.html
NET-js-flex195 http://127.0.0.1:$HP/JS-flex195.html
NET-js-appearance196 http://127.0.0.1:$HP/JS-appearance196.html
NET-js-selectors http://127.0.0.1:$HP/JS-selectors.html
NET-js-chardata http://127.0.0.1:$HP/JS-chardata.html
NET-css-flex-header http://127.0.0.1:$HP/CSS-flex-header.html
NET-css-archwiki-margin-collapse http://127.0.0.1:$HP/CSS-archwiki-margin-collapse.html
NET-css-archwiki-sitenotice http://127.0.0.1:$HP/CSS-archwiki-sitenotice.html
NET-css-archwiki-titlebar http://127.0.0.1:$HP/CSS-archwiki-titlebar.html
NET-css-archwiki-header-lineheight http://127.0.0.1:$HP/CSS-archwiki-header-lineheight.html
NET-css-mix-baseline http://127.0.0.1:$HP/CSS-mix-baseline.html
NET-css-pivot-stretch http://127.0.0.1:$HP/CSS-pivot-stretch.html
NET-js-prelayout-measure http://127.0.0.1:$HP/JS-prelayout-measure.html
NET-css-inline-content-area http://127.0.0.1:$HP/CSS-inline-content-area.html
NET-css-account-bar http://127.0.0.1:$HP/CSS-account-bar.html
NET-css-appearance http://127.0.0.1:$HP/CSS-appearance.html
NET-css-gcs-props http://127.0.0.1:$HP/CSS-gcs-props.html
NET-css-flex-gap http://127.0.0.1:$HP/CSS-flex-gap.html
NET-css-table-caption http://127.0.0.1:$HP/CSS-table-caption.html
NET-js-inline-rect http://127.0.0.1:$HP/JS-inline-rect.html
NET-html-hidden-details http://127.0.0.1:$HP/HTML-hidden-details.html
NET-css-flow-root http://127.0.0.1:$HP/CSS-flow-root.html
NET-css-fixed-maxheight http://127.0.0.1:$HP/CSS-fixed-maxheight.html
NET-css-grid-autofill http://127.0.0.1:$HP/CSS-grid-autofill.html
NET-js-img-shared-release http://127.0.0.1:$HP/JS-img-shared-release.html
NET-css-img-shared-release-ref http://127.0.0.1:$HP/CSS-img-shared-release-ref.html
NET-css-grid-named-var http://127.0.0.1:$HP/CSS-grid-named-var.html
NET-css-grid-fr-minmax http://127.0.0.1:$HP/CSS-grid-fr-minmax.html
NET-css-calc-negative http://127.0.0.1:$HP/CSS-calc-negative.html
NET-css-grid-var-crosssheet http://127.0.0.1:$HP/CSS-grid-var-crosssheet.html
NET-css-grid-nested-padding http://127.0.0.1:$HP/CSS-grid-nested-padding.html
NET-css-flex-min-width-explicit http://127.0.0.1:$HP/CSS-flex-min-width-explicit.html
NET-css-grid-uniform-placement http://127.0.0.1:$HP/CSS-grid-uniform-placement.html
NET-css-grid-inline-placement http://127.0.0.1:$HP/CSS-grid-inline-placement.html
NET-css-grid-item-offsets http://127.0.0.1:$HP/CSS-grid-item-offsets.html
NET-js-style-setters http://127.0.0.1:$HP/JS-style-setters.html
NET-js-empty-text-nodes http://127.0.0.1:$HP/JS-empty-text-nodes.html
NET-css-viewport-units http://127.0.0.1:$HP/CSS-viewport-units.html
NET-css-line-clamp http://127.0.0.1:$HP/CSS-line-clamp.html
NET-css-ch-unit http://127.0.0.1:$HP/CSS-ch-unit.html
NET-css-nesting http://127.0.0.1:$HP/CSS-nesting.html
NET-js-computed-alpha http://127.0.0.1:$HP/JS-computed-alpha.html
NET-css-media-features http://127.0.0.1:$HP/CSS-media-features.html
NET-css-iframe-media-resize http://127.0.0.1:$HP/CSS-iframe-media-resize.html
NET-css-iframe-media-resize-d http://127.0.0.1:$HP/CSS-iframe-media-resize-d.html
NET-css-line-height-normal http://127.0.0.1:$HP/CSS-line-height-normal.html
NET-js-crypto-subtle http://127.0.0.1:$HP/JS-crypto-subtle.html
NET-css-supports-absent http://127.0.0.1:$HP/CSS-supports-absent.html
NET-css-svg-size http://127.0.0.1:$HP/CSS-svg-size.html
NET-html-progress-meter http://127.0.0.1:$HP/HTML-progress-meter.html
NET-html-embed-placeholders http://127.0.0.1:$HP/HTML-embed-placeholders.html
NET-css-letter-spacing http://127.0.0.1:$HP/CSS-letter-spacing.html
NET-css-inline-block-space http://127.0.0.1:$HP/CSS-inline-block-space.html
NET-html-fieldset-legend http://127.0.0.1:$HP/HTML-fieldset-legend.html
NET-html-range-color http://127.0.0.1:$HP/HTML-range-color.html
NET-js-nan-constants http://127.0.0.1:$HP/JS-nan-constants.html
NET-html-checkbox-size http://127.0.0.1:$HP/HTML-checkbox-size.html
NET-html-control-margins http://127.0.0.1:$HP/HTML-control-margins.html
NET-css-inline-block-space-font http://127.0.0.1:$HP/CSS-inline-block-space-font.html
NET-css-fractional-spacing http://127.0.0.1:$HP/CSS-fractional-spacing.html
NET-html-legend-reset http://127.0.0.1:$HP/HTML-legend-reset.html
NET-js-innerhtml-raw http://127.0.0.1:$HP/JS-innerhtml-raw.html
NET-js-offsetparent http://127.0.0.1:$HP/JS-offsetparent.html
NET-js-computed-unboxed http://127.0.0.1:$HP/JS-computed-unboxed.html
NET-css-inline-outranks http://127.0.0.1:$HP/CSS-inline-outranks.html
NET-js-import-meta http://127.0.0.1:$HP/JS-import-meta.html
NET-js-importmap http://127.0.0.1:$HP/JS-importmap.html
NET-js-custom-elements http://127.0.0.1:$HP/JS-custom-elements.html
NET-js-shadow-events http://127.0.0.1:$HP/JS-shadow-events.html
NET-js-attr-names http://127.0.0.1:$HP/JS-attr-names.html
NET-js-slot-api http://127.0.0.1:$HP/JS-slot-api.html
NET-js-shadow-upgrade http://127.0.0.1:$HP/JS-shadow-upgrade.html
NET-js-shadow-draw http://127.0.0.1:$HP/JS-shadow-draw.html
NET-js-innerhtml-leading http://127.0.0.1:$HP/JS-innerhtml-leading.html
NET-js-charcodeat http://127.0.0.1:$HP/JS-charcodeat.html
NET-js-array-concat http://127.0.0.1:$HP/JS-array-concat.html
NET-js-perfobserver http://127.0.0.1:$HP/JS-perfobserver.html
NET-js-template-text http://127.0.0.1:$HP/JS-template-text.html
NET-js-selector-list-long http://127.0.0.1:$HP/JS-selector-list-long.html
NET-js-attach-shadow http://127.0.0.1:$HP/JS-attach-shadow.html
NET-css-late-link http://127.0.0.1:$HP/CSS-late-link.html
NET-js-xorigin-frame http://127.0.0.1:$HP/JS-xorigin-frame.html
NET-js-scratch-doc http://127.0.0.1:$HP/JS-scratch-doc.html
NET-js-scratch-qsa http://127.0.0.1:$HP/JS-scratch-qsa.html
NET-js-frame-xdoc http://127.0.0.1:$HP/JS-frame-xdoc.html
NET-js-frame-document http://127.0.0.1:$HP/JS-frame-document.html
NET-js-mo-delivery http://127.0.0.1:$HP/JS-mo-delivery.html
NET-js-form-shadow http://127.0.0.1:$HP/JS-form-shadow.html
NET-js-form-shadow-chain http://127.0.0.1:$HP/JS-form-shadow-chain.html
NET-js-element-instanceof http://127.0.0.1:$HP/JS-element-instanceof.html
NET-js-node-names http://127.0.0.1:$HP/JS-node-names.html
NET-js-image-load http://127.0.0.1:$HP/JS-image-load.html
NET-js-canvas-2d http://127.0.0.1:$HP/JS-canvas-2d.html
NET-js-wasm http://127.0.0.1:$HP/JS-wasm.html
NET-js-frame-realm http://127.0.0.1:$HP/JS-frame-realm.html
NET-js-polyfill-once http://127.0.0.1:$HP/JS-polyfill-once.html
NET-js-form-submit http://127.0.0.1:$HP/JS-form-submit.html
NET-css-important-operands http://127.0.0.1:$HP/CSS-important-operands.html
NET-css-style-edit http://127.0.0.1:$HP/CSS-style-edit.html
NET-js-xorigin-frame-early http://127.0.0.1:$HP/JS-xorigin-frame-early.html
NET-js-builtins-native http://127.0.0.1:$HP/JS-builtins-native.html
NET-js-perf-timing http://127.0.0.1:$HP/JS-perf-timing.html
NET-js-device-honest http://127.0.0.1:$HP/JS-device-honest.html
NET-js-window-proto http://127.0.0.1:$HP/JS-window-proto.html
NET-js-builtin-shape http://127.0.0.1:$HP/JS-builtin-shape.html
NET-js-api-protos http://127.0.0.1:$HP/JS-api-protos.html
NET-js-window-order http://127.0.0.1:$HP/JS-window-order.html
NET-js-document-shape http://127.0.0.1:$HP/JS-document-shape.html
NET-js-node-shape http://127.0.0.1:$HP/JS-node-shape.html
NET-js-descriptors http://127.0.0.1:$HP/JS-descriptors.html
NET-js-timer-nesting http://127.0.0.1:$HP/JS-timer-nesting.html
NET-js-resource-timing http://127.0.0.1:$HP/JS-resource-timing.html
NET-js-form-values http://127.0.0.1:$HP/JS-form-values.html
NET-js-form-named http://127.0.0.1:$HP/JS-form-named.html
NET-js-form-walk-cost http://127.0.0.1:$HP/JS-form-walk-cost.html
NET-js-form-target http://127.0.0.1:$HP/JS-form-target.html
NET-js-link-click http://127.0.0.1:$HP/JS-link-click.html
NET-js-block-oc-insert http://127.0.0.1:$HP/JS-block-oc-insert.html
NET-js-frames-local http://127.0.0.1:$HP/JS-frames-local.html
NET-css-frames-local-ref http://127.0.0.1:$HP/CSS-frames-local-ref.html
NET-js-flex-frame http://127.0.0.1:$HP/JS-flex-frame.html
NET-css-flex-frame-ref http://127.0.0.1:$HP/CSS-flex-frame-ref.html
NET-js-block-frame http://127.0.0.1:$HP/JS-block-frame.html
NET-css-block-frame-ref http://127.0.0.1:$HP/CSS-block-frame-ref.html
NET-js-sheet-inflight http://127.0.0.1:$HP/NET-js-sheet-inflight.html
NET-css-sheet-inflight-ref http://127.0.0.1:$HP/CSS-sheet-inflight-ref.html
NET-js-sheet-wait http://127.0.0.1:$HP/NET-js-sheet-wait.html
NET-css-sheet-wait-ref http://127.0.0.1:$HP/CSS-sheet-wait-ref.html
NET-js-sheet-gen http://127.0.0.1:$HP/NET-js-sheet-gen.html
NET-css-sheet-gen-ref http://127.0.0.1:$HP/CSS-sheet-gen-ref.html
NET-js-removal-loading http://127.0.0.1:$HP/NET-js-removal-loading.html
NET-css-removal-loading-ref http://127.0.0.1:$HP/CSS-removal-loading-ref.html
NET-js-charref http://127.0.0.1:$HP/JS-charref.html
NET-css-calc-nested http://127.0.0.1:$HP/CSS-calc-nested.html
NET-css-not-list http://127.0.0.1:$HP/CSS-not-list.html
NET-css-var-order http://127.0.0.1:$HP/CSS-var-order.html
NET-css-font-size-calc http://127.0.0.1:$HP/CSS-font-size-calc.html
NET-js-url-opaque-path http://127.0.0.1:$HP/JS-url-opaque-path.html
NET-css-var-font-family http://127.0.0.1:$HP/CSS-var-font-family.html
NET-css-var-line-height http://127.0.0.1:$HP/CSS-var-line-height.html
NET-css-flex-auto-min-max http://127.0.0.1:$HP/CSS-flex-auto-min-max.html
NET-css-flex-blockify http://127.0.0.1:$HP/CSS-flex-blockify.html
NET-css-flex-item-width-contrib http://127.0.0.1:$HP/CSS-flex-item-width-contrib.html
NET-css-outline-alpha http://127.0.0.1:$HP/CSS-outline-alpha.html
NET
# Unit 403: GATE_REUSE_AUTOTEST=1 skips this run when every input is what
# the last PASSING gate's run had (autotest_key: the simulator binary, the
# app0: bundle, the network page list, the two helper servers, the settle
# knobs and this block itself), and restores that run's output instead --
# every check below still evaluates it. Off by default: a plain gate always
# runs it. A fresh run is cached only when the whole gate exits 0 (at the
# end), so a flaky failure is never frozen in. The bundle's ca-bundle.pem is
# Mozilla's plus this run's freshly made test CA, so it is keyed by the
# Mozilla file instead.
autotest_key() {
	{ sha256sum "$NS/nsvita-sim" | cut -c1-64
	  ( cd "$OUT/run/app0:" && find . -type f ! -path ./res/ca-bundle.pem | LC_ALL=C sort | \
	    while IFS= read -r f; do sha256sum "$f"; done )
	  sha256sum "$WORK/certs/ca-bundle.pem" "$ROOT/tools/vita-sim/httpd.py" \
		"$ROOT/tools/vita-netlog.py" | cut -c1-64
	  cat "$OUT/run/ux0:data/VitaBrowser/nettest.txt" "$OUT/run/ux0:data/VitaBrowser/netlog.cfg"
	  echo "${VITA_SETTLE_EXTRA_MS:-7000} ${NETLOG_LATE:-15} $VITA_SIM_REMOTE_PORT"
	  sed -n '/^# AUTOTEST RUN BEGIN/,/^# AUTOTEST RUN END/p' "$0"
	} | sha256sum | cut -c1-16
}
AC="$OUT/autotest-cache"; AKEY=; AFRESH=
[ "${GATE_REUSE_AUTOTEST:-0}" = 1 ] && AKEY=$(autotest_key)
if [ -n "$AKEY" ] && [ -f "$AC/$AKEY/ok" ]; then
	echo "  autotest: inputs unchanged (key $AKEY), reusing the last passing gate's run (GATE_REUSE_AUTOTEST=1)"
	rm -rf "$OUT/run/ux0:data/VitaBrowser" "$OUT/snaps" "$OUT/net" "$OUT/mirror-ref"
	cp -r "$AC/$AKEY/VitaBrowser" "$OUT/run/ux0:data/VitaBrowser"
	cp -r "$AC/$AKEY/mirror-ref" "$OUT/mirror-ref"
	cp -r "$AC/$AKEY/snaps" "$OUT/snaps"
	cp -r "$AC/$AKEY/net" "$OUT/net"
	cp "$AC/$AKEY/httpd.log" "$AC/$AKEY/netlog-receiver.log" "$OUT/"
else
# AUTOTEST RUN BEGIN
	python3 "$ROOT/tools/vita-sim/httpd.py" --dir "$ROOT/testpages/pages" \
		--http "$HP" --https $((HP + 1)) "$T/leaf.pem" "$T/leaf.key" \
		--https-bad $((HP + 2)) "$T/rogue.pem" "$T/rogue.key" \
		> "$OUT/httpd.log" 2>&1 &
	HTTPD=$!
	# The receiver starts LATE, as it did not start at all in hardware run 6:
	# 15 s into the autotest, with log lines and dumps already sent to nobody.
	# When it answers the next hello, the frontend re-sends this launch's files
	# (vita/diag.c catch_up), so the mirror must still come out complete.
	( sleep "${NETLOG_LATE:-15}"; exec python3 "$ROOT/tools/vita-netlog.py" \
		--port "$NETLOG_PORT" --bind 127.0.0.1 --out "$OUT/net" --quiet \
		--exit-when-done --timeout 1700 ) > "$OUT/netlog-receiver.log" 2>&1 &
	# (patch 425's gate: the receiver's timeout was 1000 s from its late
	# start; the run below may take its full 1200 s -- ~950 s of autotest
	# with this page list, more on a loaded machine -- and twice the
	# mirror lost the run's last lines and autotest.done to the
	# receiver's exit. It still exits as soon as the run is done.)
	# (patch 447: 1600 s for the run, 1700 for the receiver, with vitasim's
	# MAX_POLLS 100000 -- the main autotest used ~1025 of the old ~1180.)
	RX=$!
	# patch 411: the engine log is not capped mid-run (16 MiB capped it
	# at page 267 of 277), and the run has room past 900 s (886 s with
	# 277 pages)
	# Patch 666 (gate time): GATE_SHARDS=K (default 8) runs the network
	# pages (pass N: 85% of the gate's wall time with the machine idle --
	# every page waits on the wall clock to settle) as K worker processes
	# beside the main one (VITA_SIM_SHARD, frontends/vita/main.c), each a
	# contiguous range of the page list after a warm-up load of the page
	# before it (some pages depend on their predecessor: NET-js-sheet-gen
	# on NET-js-sheet-inflight's slow sheet), in its own run directory with
	# its own LAN-listener port (and its own httpd: below). The ranges are cut to equal time from the last run's page times
	# ($WORK/autotest-page-times.txt; equal page counts without it). The
	# main process keeps passes A-D, the netlog mirror, the interaction
	# pass and the probes. tools/vita-sim/merge-shards.py then folds the
	# workers' dumps and log lines into this run's directory in page
	# order, so every check below reads what a single process writes.
	# GATE_SHARDS=0: the old single run. Measured at patch 666 (24 cores):
	# whole gate 1514 s serial, 198 s with 8 workers, 180 s with 12 (the
	# main process's own 125 s is then the longest leg).
	# Worker 1 shares the main httpd (its range holds NET-js-fetch-http/
	# -https, whose requests the JS-fetch check counts on :$HP / :$HP+1);
	# every other worker gets its own httpd (http, https, rogue https on
	# three ports from SHARD_HTTPD_BASE, below the ephemeral range like the
	# background runs') and a page list pointing at it, because httpd's
	# /fetch-count is per server process: JS-lazyimg counts its own image
	# GETs there, and later pages fetching the same images at the same
	# time would be counted too.
	# a sandbox's httpd port (45300 and up) moves its shards' ports along
	SHB=30000; [ "$HP" -lt 45280 ] || SHB=$((30000 + (HP - 45280) * 5))
	SHB="${SHARD_HTTPD_BASE:-$SHB}"
	[ "$SHB" -ge 1024 ] 2>/dev/null || SHB=30000
	GS="${GATE_SHARDS:-8}"; MSH=; WDIRS=; WPIDS=; WHTTPD=
	if [ "$GS" -gt 0 ]; then
		MSH=main
		rm -rf "$OUT/shards"; mkdir -p "$OUT/shards"
		k=0
		for rg in $(python3 "$ROOT/tools/vita-sim/merge-shards.py" plan \
				"$OUT/run/ux0:data/VitaBrowser/nettest.txt" \
				"$WORK/autotest-page-times.txt" "$GS"); do
			k=$((k + 1))
			d="$OUT/shards/w$k"
			mkdir -p "$d/ux0:data"
			ln -s "$OUT/run/app0:" "$d/app0:"
			cp -r "$OUT/run/ux0:data/VitaBrowser" "$d/ux0:data/"
			echo off > "$d/ux0:data/VitaBrowser/netlog.cfg"
			if [ "$k" -gt 1 ]; then
				wp=$((SHB + 3 * (k - 2)))
				python3 "$ROOT/tools/vita-sim/httpd.py" --dir "$ROOT/testpages/pages" \
					--http "$wp" --https $((wp + 1)) "$T/leaf.pem" "$T/leaf.key" \
					--https-bad $((wp + 2)) "$T/rogue.pem" "$T/rogue.key" \
					> "$d/httpd.log" 2>&1 &
				WHTTPD="$WHTTPD $!"
				sed -i -e "s#:$((HP + 2))/#:$((wp + 2))/#g" \
					-e "s#:$((HP + 1))/#:$((wp + 1))/#g" \
					-e "s#:$HP/#:$wp/#g" "$d/ux0:data/VitaBrowser/nettest.txt"
			fi
			( cd "$d" && VITA_SIM_SHARD="$rg" VITA_SIM_AUTOTEST=1 \
				VITA_SIM_SNAP="$OUT/snaps" \
				VITA_SIM_REMOTE_PORT=$((VITA_SIM_REMOTE_PORT + k)) \
				VITA_SETTLE_EXTRA_MS="${VITA_SETTLE_EXTRA_MS:-7000}" \
				VITA_SIM_ENGINE_LOG_CAP=256 VB_CPENV_LOG=1 VB_BCTX_LOG=1 \
				exec timeout 1600 "$NS/nsvita-sim" > "$d/stdout.log" 2>&1 ) &
			WPIDS="$WPIDS $!"
			WDIRS="$WDIRS $d/ux0:data/VitaBrowser"
		done
		echo "$WHTTPD $WPIDS" > "$OUT/shards.pids"
		sleep 1	# the workers' httpds listening
	fi
	( cd "$OUT/run" && VITA_SIM_SHARD="$MSH" VITA_SIM_AUTOTEST=1 VITA_SIM_SNAP="$OUT/snaps" \
		VITA_SETTLE_EXTRA_MS="${VITA_SETTLE_EXTRA_MS:-7000}" \
		VITA_SIM_ENGINE_LOG_CAP=256 VB_CPENV_LOG=1 VB_BCTX_LOG=1 \
		VB_HYPH_SELFTEST="$ROOT/testpages/pages/hyphens686-words.txt" \
		timeout 1600 "$NS/nsvita-sim" )
	wrc=0
	for p in $WPIDS; do wait "$p" || wrc=$?; done
	kill $WHTTPD 2>/dev/null || true
	rm -f "$OUT/shards.pids"
	cat "$OUT"/shards/w*/httpd.log >> "$OUT/httpd.log" 2>/dev/null || true
	wait $RX || true
	# what the netlog mirror is compared with: the main process's own
	# files (the workers mirror nothing)
	rm -rf "$OUT/mirror-ref"
	cp -r "$OUT/run/ux0:data/VitaBrowser" "$OUT/mirror-ref"
	if [ "$GS" -gt 0 ]; then
		for d in $WDIRS; do
			[ -f "$d/autotest.done" ] || { tail -5 "${d%/ux0:data/VitaBrowser}/stdout.log"; \
				fail "autotest shard worker ${d%/ux0:data/VitaBrowser} did not finish (exit $wrc)"; }
		done
		python3 "$ROOT/tools/vita-sim/merge-shards.py" \
			--times "$WORK/autotest-page-times.txt" \
			--expect "$(grep -c '] net page [0-9]*: ' "$OUT/run/ux0:data/VitaBrowser/log.txt")" \
			"$OUT/run/ux0:data/VitaBrowser" $WDIRS || fail "merging the autotest shards"
	fi
	kill $HTTPD 2>/dev/null || true
# AUTOTEST RUN END
	if [ -n "$AKEY" ]; then
		# staged now (later sections read but do not write these); moved
		# into the cache only if the gate passes
		rm -rf "$OUT/autotest-fresh"; mkdir -p "$OUT/autotest-fresh"
		cp -r "$OUT/run/ux0:data/VitaBrowser" "$OUT/snaps" "$OUT/net" \
			"$OUT/mirror-ref" \
			"$OUT/httpd.log" "$OUT/netlog-receiver.log" "$OUT/autotest-fresh/"
		AFRESH=1
	fi
fi
cp -r "$OUT/run/ux0:data/VitaBrowser" "$OUT/reference"
rm -f "$OUT/reference/netlog.cfg" "$OUT/reference/nettest.txt"
# Every nettest.txt line must reach the autotest: past the frontend's
# VITA_NET_PAGES_MAX the rest are dropped with only a log line, and the
# dropped pages' gates then fail as "no summary" (JS-lazyimg, 2026-09-29).
if grep -q 'nettest.txt: [0-9]* pages ignored' "$OUT/reference/log.txt"; then
	grep -h 'nettest.txt: [0-9]* pages ignored' "$OUT/reference/log.txt" | sed 's/^/  /'
	fail "network page list longer than VITA_NET_PAGES_MAX (frontends/vita/main.c)"
fi
ls "$OUT/reference" | head -40

# Patch 666: the page run (started before the autotest, in the background)
echo "== run: $PAGES pages (screenshots) =="
s_rc=0; wait "$SHOT_JOB" || s_rc=$?
rm -f "$OUT/shotrun.pids"
cat "$SR/stdout.log"
[ "$s_rc" -eq 0 ] || fail "the $PAGES-page run exited $s_rc"
ls "$OUT"/shots
# Every page must have parsed. With the wrong libparserutils linked (see
# LDFLAGS above) each one fails with BADENCODING and draws nothing, and
# the later comparisons of blank against blank would pass. (A symbol
# check cannot tell: NetSurf's utils/utf8.c references iconv itself.)
NSLOG="$SR/ux0:data/VitaBrowser/netsurf.log"
[ -f "$NSLOG" ] || fail "no netsurf.log from the page run"
nfail=$(grep -c 'hlcache content create FAILED' "$NSLOG" || true)
[ "$nfail" -eq 0 ] || fail "$nfail contents failed to create (parser/charset?)"

# The autotest renders every page once per pass (frontends/vita/main.c
# vita_passes[]). Clocks do nothing here, but the clip modes must not change
# a pixel: pass C (CPU clipping) against pass A (the stencil per clip).
# A page whose frames differ even between A and B -- the same clip mode;
# clocks do nothing here -- changes over time by itself (PM-animation's
# rotation is driven by the animation clock), so it cannot be compared and
# is reported as such.
echo "== clip modes, pixel for pixel =="
same=0; diff=0; timed=0
for a in "$OUT"/snaps/A-*.png; do
	page=${a##*/A-}
	if ! cmp -s "$a" "$OUT/snaps/B-$page"; then
		timed=$((timed + 1)); echo "  time-varying, skipped: $page"
	elif cmp -s "$a" "$OUT/snaps/C-$page"; then same=$((same + 1))
	else diff=$((diff + 1)); echo "  DIFFERS: $page"; fi
done
echo "  CPU clip vs stencil clip: $same identical, $diff differ, $timed time-varying"
[ "$diff" -eq 0 ] && [ "$same" -gt 0 ] || fail "clip modes"

# Every file the frontend wrote must have arrived over the network,
# byte for byte, with no datagram lost.
echo "== network mirror (netlog) =="
NET=$(ls -d "$OUT"/net/net-* 2>/dev/null | tail -1)
[ -n "$NET" ] || { echo "  no boot reached the receiver"; cat "$OUT/netlog-receiver.log"; exit 1; }
same=0; bad=0
for f in "$OUT"/mirror-ref/*; do
	n=${f##*/}
	# What the mirror carries: dumps, logs, markers (not LocalStorage/,
	# the home page, bookmarks or the cookie jar).
	case "$n" in *.plot|log.txt|netsurf.log|autotest.done) ;; *) continue ;; esac
	if cmp -s "$f" "$NET/$n"; then same=$((same + 1))
	# netsurf.log is mirrored up to 4 MiB (diag.c ENGINE_NET_CAP) while
	# the card goes on to 16: past that, the mirror must be its start.
	elif [ "$n" = netsurf.log ] && [ -f "$NET/$n" ] && \
		[ "$(stat -c %s "$NET/$n")" -ge 4194304 ] && \
		cmp -s -n "$(stat -c %s "$NET/$n")" "$f" "$NET/$n"; then
		same=$((same + 1))
		echo "  netsurf.log: first $(stat -c %s "$NET/$n") of $(stat -c %s "$f") bytes mirrored (the 4 MiB cap)"
	else bad=$((bad + 1)); echo "  DIFFERS or missing: $n"; fi
done
grep -E '^datagrams' "$NET/receiver.txt" | sed 's/^/  /'
echo "  mirror vs memory card: $same identical, $bad differ"
[ "$bad" -eq 0 ] && grep -q 'received, 0 lost' "$NET/receiver.txt" && \
	! grep -qE 'INCOMPLETE|MISMATCH' "$NET/receiver.txt" || fail "network mirror"

# curl + mbedTLS: the page fetched over http and over https (trusted
# certificate) must plot exactly as the bundled file does; the rogue
# certificate must be refused.
echo "== network pages (curl + mbedTLS) =="
R="$OUT/reference"
# Patch 666 (gate time): every page's engine-log lines, split once
# (tools/vita-sim/split-pages.py). pgseg NAME prints exactly what the
# page-range awk over "$R/netsurf.log" printed -- the lines after each
# "page N/M NAME: navigate" up to the next page's -- without reading the
# 90 MB log again for each of the 165 checks that ask.
rm -rf "$OUT/pageseg"
python3 "$ROOT/tools/vita-sim/split-pages.py" "$R/netsurf.log" "$OUT/pageseg" \
	|| fail "splitting the engine log by page"
pgseg() { cat "$OUT/pageseg/$1" 2>/dev/null || true; }
# alone: the other runs of this script have ended, and for up to a minute this waits
# until at least half of the machine's cores had nothing to do for two seconds
idle_half() {
	awk '/^cpu / { b[FNR != NR] = $5 + $6; t = 0; for (i = 2; i <= NF; i++) t += $i; a[FNR != NR] = t }
		END { exit !(a[1] > a[0] && (b[1] - b[0]) / (a[1] - a[0]) >= 0.5) }' "$1" "$2"
}
alone() {
	while kill -0 "${FORMS_JOB:-0x}" 2>/dev/null || kill -0 "${SLOW_JOB:-0x}" 2>/dev/null ||
		any_alive $SIDE_JOBS; do sleep 1; done
	al=0
	while [ $al -lt 30 ]; do
		cat /proc/stat > "$OUT/stat.a"; sleep 2; cat /proc/stat > "$OUT/stat.b"
		! idle_half "$OUT/stat.a" "$OUT/stat.b" || return 0
		al=$((al + 1))
	done
}
# late_again PAGE LATE: a page that measures host time and whose title is, from its
# first letter to its last, LATE (a pattern): every answer right, only the time over
# the page's limit. It is loaded ONCE more, alone, by a fresh worker, and that load's
# log takes the first one's place for the check below it. The limit is the page's own
# and does not move: a real slowdown is late twice. A crash, a wrong answer or no
# result is none of this: it fails at once. (JS-872-select: 191 ms in the median of
# 96 gates, limit 330, but 341 and 680 beside other work.)
late_again() {
	la_t=$(pgseg "$1" | grep -ao 'gw title: .*' | tail -1)
	printf '%s\n' "$la_t" | grep -qx "gw title: $2" || return 0
	la_u=$(sed -n "s/^$1 //p" "$OUT/run/ux0:data/VitaBrowser/nettest.txt" | head -1)
	[ -n "$la_u" ] || return 0
	echo "  $1: ${la_t#gw title: }: only the time -- measured once more, alone"
	alone
	la_d="$OUT/late-again/$1"; rm -rf "$la_d"; mkdir -p "$la_d/ux0:data/VitaBrowser"
	ln -s "$OUT/run/app0:" "$la_d/app0:"
	echo off > "$la_d/ux0:data/VitaBrowser/netlog.cfg"
	echo "$1 $la_u" > "$la_d/ux0:data/VitaBrowser/nettest.txt"
	( cd "$la_d" && VITA_SIM_SHARD=0-0 VITA_SIM_AUTOTEST=1 VITA_SIM_ENGINE_LOG_CAP=256 \
		VITA_SETTLE_EXTRA_MS="${VITA_SETTLE_EXTRA_MS:-7000}" \
		timeout 120 "$NS/nsvita-sim" > "$la_d/stdout.log" 2>&1 ) || \
		{ echo "  $1 again: the run ended with an error"; return 0; }
	python3 "$ROOT/tools/vita-sim/split-pages.py" "$la_d/ux0:data/VitaBrowser/netsurf.log" "$la_d/seg" > /dev/null
	la_t=$(grep -ao 'gw title: .*' "$la_d/seg/$1" 2>/dev/null | tail -1)
	echo "  $1 again: ${la_t:-no result}"
	[ -z "$la_t" ] || cp "$la_d/seg/$1" "$OUT/pageseg/$1"
}
FAILS="$OUT/failed-checks.txt"; : > "$FAILS"	# see fail()
body() { tail -n +2 "$1"; }	# line 1 names the dump
body "$R/01-L1-layout-basics.plot" > "$OUT/l1.body"
nbad=0
for n in 19-NET-http-local 20-NET-https-local; do
	if [ -f "$R/$n.plot" ] && body "$R/$n.plot" | cmp -s - "$OUT/l1.body"; then
		echo "  $n: plots as 01-L1-layout-basics"
	else
		echo "  $n: DIFFERS from 01-L1-layout-basics (or missing)"; nbad=$((nbad + 1))
	fi
done
# NetSurf's refusal is its certificate query page, titled "Privacy error".
rogue_title=$(sed -n '/page 21\/[0-9]* NET-https-rogue: navigate/,/NET-https-rogue settled/p' \
	"$R/log.txt" | sed -n 's/.*gw title: //p' | tail -1)
# ...and it says why (patch 237: with mbedTLS it always said "An unknown
# error occurred while processing the certificate").
rogue_why=$(grep -o 'STR The certificate is self signed\.' "$R/21-NET-https-rogue.plot" 2>/dev/null | head -1)
echo "  21-NET-https-rogue reason: ${rogue_why:-MISSING (not \"The certificate is self signed.\")}"
if [ -f "$R/21-NET-https-rogue.plot" ] && [ "$rogue_title" = "Privacy error" ] && \
   [ -n "$rogue_why" ] && \
   ! body "$R/21-NET-https-rogue.plot" | cmp -s - "$OUT/l1.body"; then
	echo "  21-NET-https-rogue: refused (\"$rogue_title\" page)"
else
	echo "  21-NET-https-rogue: LOADED OR MISSING"; nbad=$((nbad + 1))
fi
grep -E 'pass N summary' "$R/log.txt" | sed 's/^/  /'
grep -m1 'curl_version' "$R/netsurf.log" | sed 's/.*curl_version /  libcurl: /'
[ "$nbad" -eq 0 ]

# Scripts on a page (testpages/pages/JS-dom.html, through MacSurf's DOM
# bridge): every row turns PASS only if its script ran and the result was
# laid out, so the dump must carry the full count.
echo "== JavaScript on a page (JS-dom) =="
js_sum=$(sed -n 's/.*STR \(JS: [0-9]*\/[0-9]* passed\).*/\1/p' "$R/16-JS-dom.plot" | head -1)
echo "  16-JS-dom: ${js_sum:-no summary line (script did not run?)}"
grep -o 'STR [0-9]* [^:]*: waiting' "$R/16-JS-dom.plot" | sed 's/^STR /  still waiting: /'
[ "$js_sum" = "JS: 13/13 passed" ]

# fetch() and XMLHttpRequest (MacSurf's macos9_js_fetch.c on NetSurf's fetch
# layer): the same page over file: (bundled), http and https (curl +
# mbedTLS), each 5/5 only with real response bodies, and the local server
# must have seen the requests.
echo "== fetch() / XMLHttpRequest (JS-fetch) =="
jsf_bad=0
for n in 17-JS-fetch 22-NET-js-fetch-http 23-NET-js-fetch-https; do
	r=$(sed -n 's/.*STR \(JS fetch: [0-9]*\/[0-9]* passed\).*/\1/p' "$R/$n.plot" 2>/dev/null | head -1)
	echo "  $n: ${r:-no summary line}"
	[ "$r" = "JS fetch: 5/5 passed" ] || jsf_bad=$((jsf_bad + 1))
done
for port in "$HP" $((HP + 1)); do
	c=$(grep -c "httpd $port \"GET /fetch-data.json" "$OUT/httpd.log")
	echo "  server :$port saw $c fetch-data.json requests"
	[ "$c" -ge 4 ] || jsf_bad=$((jsf_bad + 1))
done
[ "$jsf_bad" -eq 0 ]

# blob: URLs (unit 679): URL.createObjectURL registers the Blob's bytes
# in the C registry and the blob fetcher serves them, so <script>,
# <img>, fetch() and XHR all load them; revokeObjectURL makes fetch()
# reject and <img> error. The page logs its result.
blobseg=$(pgseg NET-js-blob-url)
blobr=$(printf '%s\n' "$blobseg" | sed -n 's/.*\[js\] \(BLOBURL: [0-9]*\/[0-9]* passed.*\)/\1/p' | head -1)
echo "  JS-blob-url: ${blobr:-no result} (BLOBURL: 10/10 passed)"
[ "$blobr" = "BLOBURL: 10/10 passed" ] || fail "blob: URLs (createObjectURL / blob fetcher / revokeObjectURL)"

# dedicated Workers (unit 682): JS-worker.html (14 checks) and the
# 50-cycle leak probe; the engine WORKER stats must end live=0.
workerseg=$(pgseg NET-js-worker)
workerr=$(printf '%s\n' "$workerseg" | sed -n 's/.*\[js\] \(WORKER: [0-9]*\/[0-9]* passed.*\)/\1/p' | head -1)
echo "  JS-worker: ${workerr:-no result} (WORKER: 14/14 passed)"
[ "$workerr" = "WORKER: 14/14 passed" ] || fail "dedicated Workers (new Worker(url) / postMessage / importScripts / timers / onerror / terminate / close)"
leakseg=$(pgseg NET-js-worker-leak)
leakr=$(printf '%s\n' "$leakseg" | sed -n 's/.*\[js\] \(WORKERLEAK: [0-9]*\/[0-9]* cycles passed.*\)/\1/p' | head -1)
echo "  JS-worker-leak: ${leakr:-no result} (WORKERLEAK: 50/50 cycles passed)"
[ "$leakr" = "WORKERLEAK: 50/50 cycles passed" ] || fail "worker create/terminate leak probe (50 cycles)"
wkstats=$(printf '%s\n' "$leakseg" | grep -o 'WORKER stats: created=[0-9]* terminated=[0-9]* leaked_main_obj=[0-9]* live=[0-9]*' | tail -1)
echo "  JS-worker-leak engine stats: ${wkstats:-no stats line}"
case "$wkstats" in *live=0) ;; *) fail "worker leak probe: engine WORKER stats do not end at live=0";; esac
qc696seg=$(pgseg NET-js-worker-qc696)
qc696r=$(printf '%s\n' "$qc696seg" | sed -n 's/.*\[js\] \(QC696: [0-9]*\/[0-9]* passed.*\)/\1/p' | head -1)
echo "  JS-worker-qc696: ${qc696r:-no result} (QC696: 4/4 passed)"
[ "$qc696r" = "QC696: 4/4 passed" ] || fail "patch 696 QC follow-ups (sibling terminate / uppercase cross-origin / Blob length cap / Blob parts normal)"
# Unit 682 Review 1: JS-worker-teardown.html leaves three workers alive
# (closure-capturing handlers, a running setInterval, a pending http
# postMessage) and the next navigation must drop them all, freeing the
# dup'd main-side Worker objects. drop_owner runs in js_newthread, so
# the page navigates itself to JS-worker-teardown-after.html (gate685),
# so the stats lines land in this page's own segment in any shard. A disarmed drop_owner reports leaked_main_obj>0 (and
# aborts at JS_FreeRuntime), even when live=0.
tseg=$(pgseg NET-js-worker-teardown)
tdarm=$(printf '%s\n' "$tseg" | sed -n 's/.*\[js\] \(WORKERTEARDOWN: armed.*\)/\1/p' | head -1)
echo "  JS-worker-teardown: ${tdarm:-no result} (WORKERTEARDOWN: armed)"
[ -n "${tdarm}" ] || fail "worker teardown probe: page did not arm its workers"
tdafter=$(printf '%s\n' "$tseg" | grep -c 'WORKERTEARDOWN: after page loaded' || true)
echo "  JS-worker-teardown: navigated away itself ${tdafter} (1 or more)"
[ "${tdafter:-0}" -ge 1 ] || fail "worker teardown probe: page did not navigate away (stats would not be in its segment)"
tdstats=$(printf '%s\n' "$tseg" | grep -o 'WORKER stats: created=[0-9]* terminated=[0-9]* leaked_main_obj=[0-9]* live=[0-9]*' | tail -1)
echo "  JS-worker-teardown engine stats: ${tdstats:-no stats line}"
case "$tdstats" in *leaked_main_obj=0*live=0) ;; *) fail "worker teardown: drop_owner did not free all main-side Worker objects (live=0, leaked_main_obj=0 required)";; esac
# Unit 682 Review 1: a worker allocating until the 16 MiB cap throws
# must surface as worker.onerror and leave the page able to run a
# fresh worker.
omseg=$(pgseg NET-js-worker-oom)
omr=$(printf '%s\n' "$omseg" | sed -n 's/.*\[js\] \(OOMPROBE: [0-9]*\/[0-9]* passed.*\)/\1/p' | head -1)
echo "  JS-worker-oom-probe: ${omr:-no result} (OOMPROBE: 2/2 passed)"
[ "$omr" = "OOMPROBE: 2/2 passed" ] || fail "worker OOM: allocation failure inside a worker must surface as onerror and not take the page down"

# Blob parts sequences (unit 685): qjs_blob_ctor used JS_IsArray(), which
# does not punch through Proxies, so the Proxy-wrapped array the
# Cloudflare precursor passes as parts threw and the challenge never
# built its Worker. The page logs its result; 17/19 (bare array-like
# without @@iterator is accepted here, Chromium rejects it -- a
# superset, not the guarded behaviour).
# Navigator consistency (unit 690): one source of truth in C
# (macsurf_qjs.c / worker.c), matching the UA in use.
navseg=$(pgseg NET-js-navigator-consistency)
navr=$(printf '%s\n' "$navseg" | sed -n 's/.*\[js\] \(NAVCONS: [0-9]*\/[0-9]* passed.*\)/\1/p' | head -1)
echo "  JS-navigator-consistency: ${navr:-no result} (NAVCONS: 8/8 passed)"
[ "$navr" = "NAVCONS: 8/8 passed" ] || fail "navigator consistency (product/productSub/vendor per UA, doNotTrack null, hardwareConcurrency 3 main+worker)"

blobpseg=$(pgseg NET-js-blob-parts)
blobpr=$(printf '%s\n' "$blobpseg" | sed -n 's/.*\[js\] \(BLOB: [0-9]*\/[0-9]* passed.*\)/\1/p' | head -1)
echo "  JS-blob-parts: ${blobpr:-no result} (BLOB: 17/19 passed)"
[ "$blobpr" = "BLOB: 17/19 passed" ] || fail "Blob parts sequences (Proxy / arguments / array-like)"

# Streaming transport (Patch 131, S5/B1): XHR progress (readyState 2/3,
# onprogress) and a real EventSource over the local server's /sse and
# /progress-stream endpoints. Each row of JS-streaming.html turns PASS only
# on real mid-transfer delivery / real SSE events.
echo "== streaming: XHR progress + EventSource (JS-streaming) =="
jss_bad=0
for f in "$R"/*NET-js-streaming*.plot; do
	[ -f "$f" ] || { echo "  missing: $f"; jss_bad=$((jss_bad + 1)); continue; }
	n=${f##*/}
	r=$(sed -n 's/.*STR \(JS streaming: [0-9]*\/[0-9]* passed\).*/\1/p' "$f" | head -1)
	echo "  $n: ${r:-no summary line (script did not run?)}"
	grep -o 'STR [0-9]* [^:]*: \(waiting\|FAIL\).*' "$f" | sed 's/^STR /  /'
	[ "$r" = "JS streaming: 7/7 passed" ] || jss_bad=$((jss_bad + 1))
done
[ "$(ls "$R"/*NET-js-streaming*.plot 2>/dev/null | wc -l)" -eq 2 ] || jss_bad=$((jss_bad + 1))
[ "$jss_bad" -eq 0 ]

# Streaming fetch() bodies (Patch 132, B1 part 2): Response.body as a
# ReadableStream fed while the response arrives -- getReader, for await,
# a character split across chunks, SSE parsed from a body, pipeThrough a
# TextDecoderStream, abort mid-stream, clone/json/arrayBuffer.
echo "== streaming fetch() bodies (JS-fetch-stream) =="
jfs_bad=0
for f in "$R"/*NET-js-fetch-stream*.plot; do
	[ -f "$f" ] || { echo "  missing: $f"; jfs_bad=$((jfs_bad + 1)); continue; }
	n=${f##*/}
	r=$(sed -n 's/.*STR \(JS fetch stream: [0-9]*\/[0-9]* passed\).*/\1/p' "$f" | head -1)
	echo "  $n: ${r:-no summary line (script did not run?)}"
	grep -o 'STR [0-9]* [^:]*: \(waiting\|FAIL\).*' "$f" | sed 's/^STR /  /'
	[ "$r" = "JS fetch stream: 8/8 passed" ] || jfs_bad=$((jfs_bad + 1))
done
[ "$(ls "$R"/*NET-js-fetch-stream*.plot 2>/dev/null | wc -l)" -eq 2 ] || jfs_bad=$((jfs_bad + 1))
[ "$jfs_bad" -eq 0 ]

# fetch() resolves at the header block (Patch 135): /slow-headers sends a
# complete header block, waits 2 s, then the body. The page asserts the
# promise resolved >= 1 s before the first body byte, that status/headers
# were available at resolve time, and that the body reader stayed pending
# until bytes arrived.
echo "== fetch() resolves at headers (JS-fetch-headers) =="
jfh_bad=0
for f in "$R"/*NET-js-fetch-headers*.plot; do
	[ -f "$f" ] || { echo "  missing: $f"; jfh_bad=$((jfh_bad + 1)); continue; }
	n=${f##*/}
	r=$(sed -n 's/.*STR \(JS fetch headers: [0-9]*\/[0-9]* passed\).*/\1/p' "$f" | head -1)
	echo "  $n: ${r:-no summary line (script did not run?)}"
	grep -o 'STR [0-9]* [^:]*: \(waiting\|FAIL\).*' "$f" | sed 's/^STR /  /'
	[ "$r" = "JS fetch headers: 3/3 passed" ] || jfh_bad=$((jfh_bad + 1))
done
[ "$(ls "$R"/*NET-js-fetch-headers*.plot 2>/dev/null | wc -l)" -eq 2 ] || jfh_bad=$((jfh_bad + 1))
[ "$jfh_bad" -eq 0 ]

# History API Phase B (Patch 136): pushState/replaceState keep a real
# same-document session stack; back()/forward()/go() walk it with popstate;
# history.length/state are joint with the native history; location reflects
# the shown URL; cross-origin pushState throws SecurityError. The page waits
# for each popstate (unit 813; Chromium passes it too); over HTTP and HTTPS.
echo "== history pushState phase B (JS-history) =="
jh_bad=0
for f in "$R"/*NET-js-history*.plot; do
	[ -f "$f" ] || { echo "  missing: $f"; jh_bad=$((jh_bad + 1)); continue; }
	n=${f##*/}
	r=$(sed -n 's/.*STR \(JS history: [0-9]*\/[0-9]* passed\).*/\1/p' "$f" | head -1)
	echo "  $n: ${r:-no summary line (script did not run?)}"
	grep -o 'STR [0-9]* [^:]*: \(waiting\|FAIL\).*' "$f" | sed 's/^STR /  /'
	# The page appends " FAILS: <names>" to the summary when red; surface it.
	sed -n 's/.*STR \(JS history: [0-9]*\/[0-9]* passed FAILS: .*\)/\1/p' "$f" | head -1 | sed 's/^/  /'
	[ "$r" = "JS history: 30/30 passed" ] || jh_bad=$((jh_bad + 1))
done
[ "$(ls "$R"/*NET-js-history*.plot 2>/dev/null | wc -l)" -eq 2 ] || jh_bad=$((jh_bad + 1))
[ "$jh_bad" -eq 0 ]

# Web Storage (localStorage per-origin persistence via __storageSave /
# __storageLoad; sessionStorage per-page in-memory) and MutationObserver
# (records queued by native mutation, delivered async). Both pages are
# async (mutation delivery, storage is sync but the page ticks), checked
# over HTTP and HTTPS.
echo "== storage + mutation observer (JS-storage, JS-mutation) =="
sm_bad=0
for f in "$R"/*NET-js-storage*.plot "$R"/*NET-js-mutation*.plot; do
	[ -f "$f" ] || { echo "  missing: $f"; sm_bad=$((sm_bad + 1)); continue; }
	n=${f##*/}
	r=$(sed -n 's/.*STR \(JS \(storage\|mutation\): [0-9]*\/[0-9]* passed\).*/\1/p' "$f" | head -1)
	echo "  $n: ${r:-no summary line (script did not run?)}"
	grep -o 'STR [0-9]* [^:]*: \(waiting\|FAIL\).*' "$f" | sed 's/^STR /  /'
	sed -n 's/.*STR \(JS \(storage\|mutation\): [0-9]*\/[0-9]* passed FAILS: .*\)/\1/p' "$f" | head -1 | sed 's/^/  /'
	case "$n" in
		*storage*) [ "$r" = "JS storage: 15/15 passed" ] || sm_bad=$((sm_bad + 1)) ;;
		*mutation*) [ "$r" = "JS mutation: 7/7 passed" ] || sm_bad=$((sm_bad + 1)) ;;
	esac
done
[ "$(ls "$R"/*NET-js-storage*.plot "$R"/*NET-js-mutation*.plot 2>/dev/null | wc -l)" -eq 4 ] || sm_bad=$((sm_bad + 1))
[ "$sm_bad" -eq 0 ]

# Fetch/XHR request bodies (Patch 140; binary bodies and responseType 256; FormData files 257; multipart formData() 258; Request bodies 259): URLSearchParams serializes to
# x-www-form-urlencoded, FormData text fields to multipart. The /echo
# endpoint returns the raw body for verification.
echo "== fetch request bodies (JS-fetch-body) =="
fb_bad=0
for f in "$R"/*NET-js-fetch-body*.plot; do
	[ -f "$f" ] || { echo "  missing: $f"; fb_bad=$((fb_bad + 1)); continue; }
	n=${f##*/}
	r=$(sed -n 's/.*STR \(JS fetch body: [0-9]*\/[0-9]* passed\).*/\1/p' "$f" | head -1)
	echo "  $n: ${r:-no summary line (script did not run?)}"
	grep -o 'STR [0-9]* [^:]*: \(waiting\|FAIL\).*' "$f" | sed 's/^STR /  /'
	sed -n 's/.*STR \(JS fetch body: [0-9]*\/[0-9]* passed FAILS: .*\)/\1/p' "$f" | head -1 | sed 's/^/  /'
	[ "$r" = "JS fetch body: 30/30 passed" ] || fb_bad=$((fb_bad + 1))
done
[ "$(ls "$R"/*NET-js-fetch-body*.plot 2>/dev/null | wc -l)" -eq 2 ] || fb_bad=$((fb_bad + 1))
[ "$fb_bad" -eq 0 ]

# Event dispatch order (Patch 145/146: capture -> target -> bubble with
# document and window in the right phases, one defaultPrevented, no
# bubbling for non-bubbling events), display: inline-grid as an inline
# box (Patch 147: github.com crashed), group opacity + light-dark()
# (Patch 149; checked in the plot: hidden text must not be drawn).
echo "== event order, inline-grid, group opacity =="
eo=$(ls "$R"/*-JS-event-order.plot 2>/dev/null | head -1)
eor=$(sed -n 's/.*STR \(EVORDER: [0-9]*\/[0-9]* passed\).*/\1/p' "$eo" 2>/dev/null | head -1)
echo "  JS-event-order: ${eor:-no summary}"
[ -n "$eo" ] && grep -o 'STR [0-9]* [^:]*: .*(want.*' "$eo" | sed 's/^STR /  /'
# Capture listener on the event's own target (Patch 291): fires once at
# AT_TARGET even when the target also carries a non-capture registration.
ct=$(ls "$R"/*-JS-capture-target.plot 2>/dev/null | head -1)
ctr=$(sed -n 's/.*STR \(CAPTGT: [0-9]*\/[0-9]* passed\).*/\1/p' "$ct" 2>/dev/null | head -1)
echo "  JS-capture-target: ${ctr:-no summary}"
[ -n "$ct" ] && grep -o 'STR [0-9]* [^:]*: .*(want.*' "$ct" | sed 's/^STR /  /'
# eventPhase and the window steps of a document dispatch (Patch 298):
# a fresh event reads phase 0; document.dispatchEvent runs capture at
# window, at-target at document, bubble at window, honouring
# stopPropagation; the native element path is unchanged.
ep=$(ls "$R"/*-JS-event-phase.plot 2>/dev/null | head -1)
epr=$(sed -n 's/.*STR \(EVPHASE: [0-9]*\/[0-9]* passed\).*/\1/p' "$ep" 2>/dev/null | head -1)
echo "  JS-event-phase: ${epr:-no summary}"
[ -n "$ep" ] && grep -o 'STR [0-9]* [^:]*: .*(want.*' "$ep" | sed 's/^STR /  /'
ig=$(ls "$R"/*-CSS-inline-grid.plot 2>/dev/null | head -1)
igr=$(sed -n 's/.*STR \(INLINEGRID: [0-9]*\/[0-9]* passed\).*/\1/p' "$ig" 2>/dev/null | head -1)
echo "  CSS-inline-grid: ${igr:-no summary}"
op=$(ls "$R"/*-CSS-opacity.plot 2>/dev/null | head -1)
op_shown=$(grep -c 'STR SHOWNMARK' "$op" 2>/dev/null || true)
op_half=$(grep -c 'STR HALFMARK' "$op" 2>/dev/null || true)
op_hidden=$(grep -c 'HIDDENSPANMARK\|HIDDENBLOCKMARK' "$op" 2>/dev/null || true)
op_ldbox=$(awk '/PLOT RECT/ { if ($8 - $4 == 200 && $10 - $6 == 30) n++ } END { print n+0 }' "$op" 2>/dev/null)
# Patch 311: partial group opacity reaches text runs -- the plotter appends
# the fixes49 OPAQUE bucket to non-solid TEXT lines (.5 -> 2, .25 -> 1).
op_half_op2=$(grep -c 'STR HALFMARK OPAQUE 2\( ALPHA [0-9]*\)\?$' "$op" 2>/dev/null || true)
op_outer_op3=$(grep -c 'STR OUTERMARK OPAQUE 3\( ALPHA [0-9]*\)\?$' "$op" 2>/dev/null || true)
op_nested_op1=$(grep -c 'STR NESTEDMARK OPAQUE 1\( ALPHA [0-9]*\)\?$' "$op" 2>/dev/null || true)
op_shown_opaque=$(grep -c 'STR SHOWNMARK.*OPAQUE' "$op" 2>/dev/null || true)
# Patch 314: partial group opacity reaches borders -- RECT sides of the
# 120-wide solid border (120x6 top/bottom, 6x32 sides) carry OPAQUE 2
# inside .half and no token outside; the double border's 8 POLYGONs and
# the dashed border's 4 sides (bitmaps since unit 785) likewise; the rgba(0,0,0,0.5) border is
# OPAQUE 2 standalone (colour alpha) and OPAQUE 1 inside .half (folded).
op_brect_h=$(awk '/PLOT RECT/ { if ($8 - $4 == 120 && $10 - $6 == 6 && /OPAQUE 2/) n++ } END { print n+0 }' "$op" 2>/dev/null)
op_brect_s=$(awk '/PLOT RECT/ { if ($8 - $4 == 6 && $10 - $6 == 32 && /OPAQUE 2/) n++ } END { print n+0 }' "$op" 2>/dev/null)
op_brect_ctl=$(awk '/PLOT RECT/ { if ($8 - $4 == 120 && $10 - $6 == 6 && !/OPAQUE/) n++ } END { print n+0 }' "$op" 2>/dev/null)
op_bdbl_op2=$(grep -c 'PLOT POLYGON.*OPAQUE 2' "$op" 2>/dev/null || true)
op_bdbl_all=$(grep -c 'PLOT POLYGON' "$op" 2>/dev/null || true)
# The dashed border's sides (unit 785): 116x3 and 3x20 bitmaps.
op_bdash_op2=$(grep -c 'PLOT BITMAP .* WIDTH \(116 HEIGHT 3\|3 HEIGHT 20\) OPAQUE 2\( ALPHA [0-9]*\)\?$' "$op" 2>/dev/null || true)
op_bdash_all=$(grep -c 'PLOT BITMAP .* WIDTH \(116 HEIGHT 3\|3 HEIGHT 20\)\( \|$\)' "$op" 2>/dev/null || true)
# Patch 325: the checked checkbox inside .half paints its 13x13 base RECT,
# four bevel LINEs and two tick LINEs at OPAQUE 2; the control outside
# paints the same seven ops with no token.
op_cbrect_op2=$(awk '/PLOT RECT/ { if ($8 - $4 == 13 && $10 - $6 == 13 && /OPAQUE 2( ALPHA [0-9]+)?$/) n++ } END { print n+0 }' "$op" 2>/dev/null)
op_cbrect_ctl=$(awk '/PLOT RECT/ { if ($8 - $4 == 13 && $10 - $6 == 13 && !/OPAQUE/) n++ } END { print n+0 }' "$op" 2>/dev/null)
op_cbline_op2=$(awk '/PLOT LINE/ { dx = $8 - $4; dy = $10 - $6; if (dx < 0) dx = -dx; if (dy < 0) dy = -dy; if (dx < 20 && dy < 20 && /OPAQUE 2( ALPHA [0-9]+)?$/) n++ } END { print n+0 }' "$op" 2>/dev/null)
op_cbline_all=$(awk '/PLOT LINE/ { dx = $8 - $4; dy = $10 - $6; if (dx < 0) dx = -dx; if (dy < 0) dy = -dy; if (dx < 20 && dy < 20) n++ } END { print n+0 }' "$op" 2>/dev/null)
op_balpha_op2=$(awk '/PLOT RECT/ { if ($8 - $4 == 100 && $10 - $6 == 6 && /OPAQUE 2/) n++ } END { print n+0 }' "$op" 2>/dev/null)
op_balpha_op1=$(awk '/PLOT RECT/ { if ($8 - $4 == 100 && $10 - $6 == 6 && /OPAQUE 1/) n++ } END { print n+0 }' "$op" 2>/dev/null)
# Patch 315 (doc 24 stage 1): bitmaps carry the composed group opacity in
# their flags -- the 20x20 no-repeat tile and the 16x16 tile repeated in
# both axes (blend mode set too) inside .half trace OPAQUE 2 and draw 1:1
# through the tint entry; the repeat control outside traces none. The
# radio's 2 DISCs + 2 ARCs and the inline SVG's PATH inside .half carry
# OPAQUE 2, the controls none. Pixels from the autotest snapshot: blue
# tile 127,127,255; red tiles 255,127,127 (first tile and the last row
# and column -- every tile faded); red control 255,0,0.
op_bg1=$(grep -c 'PLOT BITMAP .* WIDTH 20 HEIGHT 20 OPAQUE 2\( ALPHA [0-9]*\)\?$' "$op" 2>/dev/null || true)
op_bgrep_op2=$(grep -c 'PLOT BITMAP .* WIDTH 16 HEIGHT 16 OPAQUE 2\( ALPHA [0-9]*\)\?$' "$op" 2>/dev/null || true)
op_bgrep_ctl=$(grep -c 'PLOT BITMAP .* WIDTH 16 HEIGHT 16$' "$op" 2>/dev/null || true)
op_disc_op2=$(grep -c 'PLOT DISC .* OPAQUE 2\( ALPHA [0-9]*\)\?$' "$op" 2>/dev/null || true)
op_disc_all=$(grep -c 'PLOT DISC' "$op" 2>/dev/null || true)
op_arc_op2=$(grep -c 'PLOT ARC .* OPAQUE 2\( ALPHA [0-9]*\)\?$' "$op" 2>/dev/null || true)
op_arc_all=$(grep -c 'PLOT ARC' "$op" 2>/dev/null || true)
op_path_op2=$(grep -c 'PLOT PATH .* OPAQUE 2\( ALPHA [0-9]*\)\?$' "$op" 2>/dev/null || true)
op_path_all=$(grep -c 'PLOT PATH' "$op" 2>/dev/null || true)
# Unit 730: the tick box and the radio button are paths now, 5 a group, and
# all of the half-transparent group carry OPAQUE 2; no RECT, LINE, DISC or ARC.
op_px=
op_snap=$(ls "$OUT"/snaps/N-*-CSS-opacity.png 2>/dev/null | head -1)
op_b20=$(grep -a -m1 -o 'PLOT BITMAP X [0-9]* Y [0-9]* WIDTH 20 HEIGHT 20 OPAQUE 2' "$op" 2>/dev/null || true)
op_b16=$(grep -a -m1 -o 'PLOT BITMAP X [0-9]* Y [0-9]* WIDTH 16 HEIGHT 16 OPAQUE 2' "$op" 2>/dev/null || true)
op_b16c=$(grep -a -m1 'PLOT BITMAP X [0-9]* Y [0-9]* WIDTH 16 HEIGHT 16$' "$op" 2>/dev/null | grep -o 'BITMAP X [0-9]* Y [0-9]*' || true)
if [ -n "$op_snap" ] && [ -n "$op_b20" ] && [ -n "$op_b16" ] && [ -n "$op_b16c" ]; then
	op_x20=$(echo "$op_b20" | awk '{print $4}'); op_y20=$(echo "$op_b20" | awk '{print $6}')
	op_x16=$(echo "$op_b16" | awk '{print $4}'); op_y16=$(echo "$op_b16" | awk '{print $6}')
	op_xc=$(echo "$op_b16c" | awk '{print $3}'); op_yc=$(echo "$op_b16c" | awk '{print $5}')
	op_px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$op_snap" \
		$((op_x20 + 10)),$((op_y20 + 10)) $((op_x16 + 8)),$((op_y16 + 8)) \
		$((op_x16 + 60)),$((op_y16 + 28)) $((op_xc + 8)),$((op_yc + 8)) | \
		awk '{printf "%s,%s,%s ", $2, $3, $4}')
fi
echo "  CSS-opacity: shown ${op_shown:-0} (1), half ${op_half:-0} (1), hidden ${op_hidden:-?} (0), light-dark box fills ${op_ldbox:-0} (>=1), half-text OPAQUE 2 ${op_half_op2:-?} (1), outer-text OPAQUE 3 ${op_outer_op3:-?} (1), nested-text OPAQUE 1 ${op_nested_op1:-?} (1), shown-text solid ${op_shown_opaque:-?} (0), half-border RECT ${op_brect_h:-?}/${op_brect_s:-?} (2/2), solid-border RECT ${op_brect_ctl:-?} (2), double-border POLYGON ${op_bdbl_op2:-?}/${op_bdbl_all:-?} (8/16), dashed-border sides ${op_bdash_op2:-?}/${op_bdash_all:-?} (4/8), alpha-border OPAQUE 2/1 ${op_balpha_op2:-?}/${op_balpha_op1:-?} (2/2), bg-tile OPAQUE 2 ${op_bg1:-?} (1), bg-repeat OPAQUE 2/solid ${op_bgrep_op2:-?}/${op_bgrep_ctl:-?} (1/1), radio DISC ${op_disc_op2:-?}/${op_disc_all:-?} (0/0), radio ARC ${op_arc_op2:-?}/${op_arc_all:-?} (0/0), checkbox RECT OPAQUE 2/solid ${op_cbrect_op2:-?}/${op_cbrect_ctl:-?} (0/0), checkbox LINE ${op_cbline_op2:-?}/${op_cbline_all:-?} (0/0), svg, box and radio PATH ${op_path_op2:-?}/${op_path_all:-?} (6/12), image pixels ${op_px:-none} (127,127,255 255,127,127 255,127,127 255,0,0)"
# Patch 319 (doc 24 stage 2): <img> fades with its opacity group, per
# image format the build decodes. CSS-opacity-image gives each blue
# fixture its own intrinsic size (png 20, gif 22, svg 24, bmp 26, ico 28,
# jpeg 30): at 1:1 inside .half each traces OPAQUE 2 (the tint entry), at
# 2x (40/44/48/52/56/60) OPAQUE 2 through the pre-multiplied scaled path;
# the SVG's PATHs likewise (2 faded + 1 solid control -- one PATH per
# <img>: the svg.c reformat no longer stacks the shapes). Controls (png 20
# and 40, jpeg 30) trace no token; the png inside opacity:0 (34) is not
# plotted; a 1x1 png stretched to 30x10 inside .half is image.c's 1x1
# RECT shortcut, OPAQUE 2 (control 32x10 solid); a background scaled
# 20 -> 36 and a 16 -> 24 background repeated in x, both inside .half,
# trace OPAQUE 2. Pixels from the autotest snapshot, at each leg's centre
# (positions from the trace): faded blue 127,127,255 (jpeg 127,127,254),
# solid 0,0,255 (jpeg 0,0,254), both background tiles 255,127,127, and
# white where the opacity:0 png sits. The standalone image document
# (IMG-standalone, opimg-20.png) must paint solid: one BITMAP 20x20, no
# OPAQUE token anywhere, centre 0,0,255.
echo "== image opacity (CSS-opacity-image, IMG-standalone) =="
oi=$(ls "$R"/*-CSS-opacity-image.plot 2>/dev/null | head -1)
oi_snap=$(ls "$OUT"/snaps/N-*-CSS-opacity-image.png 2>/dev/null | head -1)
oi_bad=
oi_n() { grep -c "$1" "$oi" 2>/dev/null || true; }
# one count per leg: "WIDTHxHEIGHT/suffix want"
for leg in 20/2/1 22/2/1 26/2/1 28/2/1 30/2/1 40/2/1 44/2/1 52/2/1 56/2/1 60/2/1 \
	   36/2/1 24/2/1 20/s/1 40/s/1 30/s/1 34/a/0; do
	w=${leg%%/*}; k=${leg#*/}; k=${k%/*}; want=${leg##*/}
	case "$k" in
		2) got=$(oi_n "PLOT BITMAP .* WIDTH $w HEIGHT $w OPAQUE 2\( ALPHA [0-9]*\)\?\$") ;;
		s) got=$(oi_n "PLOT BITMAP .* WIDTH $w HEIGHT $w\$") ;;
		a) got=$(oi_n "PLOT BITMAP .* WIDTH $w HEIGHT $w") ;;
	esac
	[ "${got:-x}" = "$want" ] || oi_bad="$oi_bad bitmap$w/$k=${got:-none}"
done
oi_path2=$(oi_n 'PLOT PATH .* OPAQUE 2\( ALPHA [0-9]*\)\?$'); oi_path=$(oi_n 'PLOT PATH')
[ "$oi_path2" = 2 ] && [ "$oi_path" = 3 ] || oi_bad="$oi_bad path=$oi_path2/$oi_path"
oi_r1=$(awk '/^PLOT RECT/ && $8 - $4 == 30 && $10 - $6 == 10 && / OPAQUE 2( ALPHA [0-9]+)?$/ { n++ } END { print n+0 }' "$oi" 2>/dev/null || true)
oi_r1c=$(awk '/^PLOT RECT/ && $8 - $4 == 32 && $10 - $6 == 10 && !/OPAQUE/ { n++ } END { print n+0 }' "$oi" 2>/dev/null || true)
[ "$oi_r1" = 1 ] && [ "$oi_r1c" = 1 ] || oi_bad="$oi_bad rect1x1=$oi_r1/$oi_r1c"
# Sample points, in a fixed order: the faded legs, the solid controls,
# the 1x1 pair, the background tiles, the opacity:0 spot.
oi_pts=
oi_c() {	# centre of the first BITMAP of size $1 with suffix $2 (+dx $3)
	grep -a -m1 -E "^PLOT BITMAP X [0-9]+ Y [0-9]+ WIDTH $1 HEIGHT $1$2( ALPHA [0-9]+)?\$" "$oi" 2>/dev/null | \
		awk -v dx="${3:-0}" '{ printf "%d,%d ", $4 + int($8 / 2) + dx, $6 + int($10 / 2) }'
}
oi_svg() {	# centre of the clip box before the Nth PATH with suffix $2
	awk -v want="$1" -v suf="$2" '/^PLOT CLIP/ { cx = int(($4 + $8) / 2); cy = int(($6 + $10) / 2) }
		/^PLOT PATH/ { s = ($0 ~ / OPAQUE 2( ALPHA [0-9]+)?$/) ? "2" : "s"; if (s == suf && ++n == want) { printf "%d,%d ", cx, cy; exit } }' "$oi" 2>/dev/null
}
if [ -n "$oi" ] && [ -n "$oi_snap" ]; then
	for w in 20 22 26 28 30 40 44 52 56 60; do oi_pts="$oi_pts$(oi_c $w ' OPAQUE 2')"; done
	oi_pts="$oi_pts$(oi_svg 1 2)$(oi_svg 2 2)"
	for w in 20 40 30; do oi_pts="$oi_pts$(oi_c $w '')"; done
	oi_pts="$oi_pts$(oi_svg 1 s)"
	oi_pts="$oi_pts$(awk '/^PLOT RECT/ && $8 - $4 == 30 && $10 - $6 == 10 && / OPAQUE 2( ALPHA [0-9]+)?$/ { printf "%d,%d %d,%d ", ($4 + $8) / 2, ($6 + $10) / 2, $4 - 23, $6 + 17; exit }' "$oi")"
	oi_pts="$oi_pts$(awk '/^PLOT RECT/ && $8 - $4 == 32 && $10 - $6 == 10 && !/OPAQUE/ { printf "%d,%d ", ($4 + $8) / 2, ($6 + $10) / 2; exit }' "$oi")"
	oi_pts="$oi_pts$(oi_c 36 ' OPAQUE 2')$(oi_c 24 ' OPAQUE 2')$(oi_c 24 ' OPAQUE 2' 24)"
	oi_px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$oi_snap" $oi_pts | \
		awk '{printf "%s,%s,%s ", $2, $3, $4}' || true)
fi
# faded: png gif bmp ico jpeg (1:1), the same at 2x, svg 1:1 + 2x;
# solid: png 20, png 40, jpeg, svg; 1x1 faded + the opacity:0 spot;
# 1x1 control; background scaled, repeat tile 1, tile 2.
oi_want="127,127,255 127,127,255 127,127,255 127,127,255 127,127,254 127,127,255 127,127,255 127,127,255 127,127,255 127,127,254 127,127,255 127,127,255 0,0,255 0,0,255 0,0,254 0,0,255 127,127,255 255,255,255 0,0,255 127,127,255 255,127,127 255,127,127 "
[ "${oi_px:-none}" = "$oi_want" ] || oi_bad="$oi_bad pixels"
echo "  CSS-opacity-image: counts ${oi_bad:+FAIL$oi_bad}${oi_bad:-ok} (16 bitmap legs, PATH ${oi_path2:-?}/${oi_path:-?} (2/3), 1x1 RECT ${oi_r1:-?}/${oi_r1c:-?} (1/1))"
echo "  pixels ${oi_px:-none}"
echo "  want   $oi_want"
sa=$(ls "$R"/*-IMG-standalone.plot 2>/dev/null | head -1)
sa_snap=$(ls "$OUT"/snaps/N-*-IMG-standalone.png 2>/dev/null | head -1)
sa_bm=$(grep -c 'PLOT BITMAP .* WIDTH 20 HEIGHT 20$' "$sa" 2>/dev/null || true)
sa_op=$(grep -c 'OPAQUE' "$sa" 2>/dev/null || true)
sa_px=
[ -n "$sa_snap" ] && sa_px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$sa_snap" \
	$(grep -a -m1 -o 'PLOT BITMAP X [0-9]* Y [0-9]* WIDTH 20 HEIGHT 20$' "$sa" | awk '{ printf "%d,%d", $4 + 10, $6 + 10 }') | \
	awk '{printf "%s,%s,%s", $2, $3, $4}' || true)
echo "  IMG-standalone: BITMAP 20x20 solid ${sa_bm:-?} (1), OPAQUE tokens ${sa_op:-?} (0), centre ${sa_px:-none} (0,0,255)"
[ -n "$oi" ] && [ -z "$oi_bad" ] && [ "${sa_bm:-0}" = 1 ] && [ "${sa_op:-1}" = 0 ] && \
	[ "$sa_px" = "0,0,255" ] || fail "image opacity (doc 24 stage 2)"

ifp=$(ls "$R"/*NET-js-interfaces.plot 2>/dev/null | head -1)
ifr=$(sed -n 's/.*STR \(IFACES: [0-9]*\/[0-9]* passed\).*/\1/p' "$ifp" 2>/dev/null | head -1)
echo "  JS-interfaces: ${ifr:-no summary}"
[ -n "$ifp" ] && { grep -o 'STR [0-9]* [0-9] .* FAIL.*' "$ifp" | sed 's/^STR /  /' || true; }
cnp=$(ls "$R"/*-CSS-census.plot 2>/dev/null | head -1)
cnr=$(sed -n 's/.*STR \(CENSUS: [0-9]*\/[0-9]* passed\).*/\1/p' "$cnp" 2>/dev/null | head -1)
echo "  CSS-census: ${cnr:-no summary}"
[ -n "$cnp" ] && { grep -o 'STR [0-9]* [0-9] .* FAIL' "$cnp" | sed 's/^STR /  /' || true; }
inp=$(ls "$R"/*-CSS-intrinsic.plot 2>/dev/null | head -1)
inr=$(sed -n 's/.*STR \(INTRINSIC: [0-9]*\/[0-9]* passed\).*/\1/p' "$inp" 2>/dev/null | head -1)
echo "  CSS-intrinsic: ${inr:-no summary}"
map=$(ls "$R"/*NET-js-module-async.plot 2>/dev/null | head -1)
mar=$(sed -n 's/.*STR \(MODASYNC: [0-9]*\/[0-9]* passed\).*/\1/p' "$map" 2>/dev/null | head -1)
echo "  JS-module-async: ${mar:-no summary}"
[ -n "$map" ] && { grep -o 'STR [0-9]* [0-9] .* FAIL' "$map" | sed 's/^STR /  /' || true; }
# Patch 160: static module graphs (external + inline) load between frames,
# and inline modules run in document order with the deferred scripts.
msp=$(ls "$R"/*NET-js-module-static-async.plot 2>/dev/null | head -1)
msr=$(sed -n 's/.*STR \(MODSTATIC: [0-9]*\/[0-9]* passed\).*/\1/p' "$msp" 2>/dev/null | head -1)
echo "  JS-module-static-async: ${msr:-no summary}"
[ -n "$msp" ] && { grep -o 'STR [0-9]* [0-9] .* FAIL' "$msp" | sed 's/^STR /  /' || true; }
# Patch 161: one fetch and one evaluation per module URL across parallel
# loads (static graph, import() twice, module script + import(), same src
# twice); the page asks httpd for its own GET counts (/fetch-count).
mdp=$(ls "$R"/*NET-js-module-dedupe.plot 2>/dev/null | head -1)
mdr=$(sed -n 's/.*STR \(MODDUP: [0-9]*\/[0-9]* passed\).*/\1/p' "$mdp" 2>/dev/null | head -1)
echo "  JS-module-dedupe: ${mdr:-no summary}"
[ -n "$mdp" ] && { grep -o 'STR [0-9]* [0-9] .* FAIL' "$mdp" | sed 's/^STR /  /' || true; }
# Patch 162: the viewport-gated lazy-image drain (fixes738's queue, wired
# into the Vita frontend after every frame). The page proves it with
# httpd /fetch-count: at load only the 10-image eager budget is fetched;
# scrolling brings the six below-the-fold images in exactly once;
# scrolling back refetches nothing (16 GETs total). Read from the -bottom
# dump: checks 2-4 run after the autotest's scroll to the bottom.
lzp=$(ls "$R"/*NET-js-lazyimg-bottom.plot 2>/dev/null | head -1)
lzr=$(sed -n 's/.*STR \(LAZYIMG: [0-9]*\/[0-9]* passed\).*/\1/p' "$lzp" 2>/dev/null | head -1)
echo "  JS-lazyimg: ${lzr:-no summary}"
[ -n "$lzp" ] && { grep -o 'STR [0-9]* [0-9] .* FAIL' "$lzp" | sed 's/^STR /  /' || true; }
[ "$inr" = "INTRINSIC: 5/5 passed" ] && \
[ "$cnr" = "CENSUS: 5/5 passed" ] && \
[ "$mdr" = "MODDUP: 5/5 passed" ] && \
[ "$msr" = "MODSTATIC: 5/5 passed" ] && \
[ "$mar" = "MODASYNC: 4/4 passed" ] && \
# Patch 163: a late image re-lays out only its own lines (WS-C2b). The
# page measures the main loop while four images land at the bottom of a
# 5000-paragraph page (full layout 50-75 ms here); the engine's log for
# that page must show only local relayouts, each under a frame (16 ms).
rsp=$(ls "$R"/*NET-js-reflow-stall-bottom.plot 2>/dev/null | head -1)
rsr=$(sed -n 's/.*STR \(REFLOW: [0-9]*\/[0-9]* passed\).*/\1/p' "$rsp" 2>/dev/null | head -1)
if [ -z "$rsr" ]; then
	rsp=$(ls "$R"/*NET-js-reflow-stall.plot 2>/dev/null | head -1)
	rsr=$(sed -n 's/.*STR \(REFLOW: [0-9]*\/[0-9]* passed\).*/\1/p' "$rsp" 2>/dev/null | head -1)
fi
echo "  JS-reflow-stall: ${rsr:-no summary}"
[ -n "$rsp" ] && { grep -o 'STR [0-9]* [0-9] .* FAIL' "$rsp" | sed 's/^STR /  /' || true; }
rsl=$(pgseg NET-js-reflow-stall)
rs_local=$(printf '%s\n' "$rsl" | grep -c 'LIFE relayout local: [+-][0-9]* px in' || true)
rs_full=$(printf '%s\n' "$rsl" | grep -c 'LIFE relayout local: full reflow instead' || true)
rs_max=$(printf '%s\n' "$rsl" | sed -n 's/.*LIFE relayout local: [+-][0-9]* px in \([0-9]*\) us.*/\1/p' | sort -n | tail -1)
echo "  JS-reflow-stall engine: ${rs_local} local relayouts (longest ${rs_max:-?} us), ${rs_full} fell back to full"
# Patch 164: the last 64 characters of a 4097-4160-byte document or
# stylesheet were dropped (libparserutils without iconv): the page's only
# script and its stylesheet's last rule sit there.
ptp=$(ls "$R"/*NET-js-parse-tail.plot 2>/dev/null | head -1)
ptr=$(sed -n 's/.*STR \(PARSETAIL: [0-9]*\/[0-9]* passed\).*/\1/p' "$ptp" 2>/dev/null | head -1)
echo "  JS-parse-tail: ${ptr:-no summary}"
# CSSOM (Patch 168): styleSheets / cssRules parsed from the sheet's text,
# Google's sentinel check, insertRule / deleteRule / rule.style restyling.
csp=$(ls "$R"/*NET-js-cssom.plot 2>/dev/null | head -1)
csr=$(sed -n 's/.*STR \(CSSOM: [0-9]*\/[0-9]* passed\).*/\1/p' "$csp" 2>/dev/null | head -1)
echo "  JS-cssom: ${csr:-no summary}"
[ -n "$csp" ] && grep -o 'STR [0-9] [^"]*FAIL' "$csp" | sed 's/^STR /  /'
# CSSOM Patch 190: lost-update race and read-only cssRules (separate page
# to avoid interfering with the layout-sensitive checks above).
c190p=$(ls "$R"/*NET-js-cssom-190.plot 2>/dev/null | head -1)
c190r=$(sed -n 's/.*STR \(CSSOM190: [0-9]*\/[0-9]* passed\).*/\1/p' "$c190p" 2>/dev/null | head -1)
echo "  JS-cssom-190: ${c190r:-no summary}"
[ -n "$c190p" ] && grep -o 'STR [0-9] [^"]*FAIL' "$c190p" | sed 's/^STR /  /'
# Patch 191: bottom-anchored abspos in an earlier sibling moves when the
# containing block grows/shrinks via the local relayout path.
a191p=$(ls "$R"/*NET-js-abspos191.plot 2>/dev/null | head -1)
a191r=$(sed -n 's/.*STR \(ABSPOS191: [0-9]*\/[0-9]* passed\).*/\1/p' "$a191p" 2>/dev/null | head -1)
echo "  JS-abspos191: ${a191r:-no summary}"
[ -n "$a191p" ] && grep -o 'STR [0-9] [^"]*FAIL' "$a191p" | sed 's/^STR /  /'
# Patch 201: <caption> is a table-wide block above/below the grid.
c201p=$(ls "$R"/*NET-css-table-caption.plot 2>/dev/null | head -1)
c201r=$(sed -n 's/.*STR \(CAPTION201: [0-9]*\/[0-9]* passed\).*/\1/p' "$c201p" 2>/dev/null | head -1)
echo "  CSS-table-caption: ${c201r:-no summary}"
[ -n "$c201p" ] && grep -o 'STR [0-9] [^"]*FAIL' "$c201p" | sed 's/^STR /  /'
# Patch 202: an inline element's rect / offset size is its fragments' union.
i202p=$(ls "$R"/*NET-js-inline-rect.plot 2>/dev/null | head -1)
i202r=$(sed -n 's/.*STR \(INLINERECT: [0-9]*\/[0-9]* passed\).*/\1/p' "$i202p" 2>/dev/null | head -1)
echo "  JS-inline-rect: ${i202r:-no summary}"
[ -n "$i202p" ] && grep -o 'STR [0-9] [^"]*FAIL' "$i202p" | sed 's/^STR /  /'
# Patch 203: [hidden] / closed dialog / template / closed details hidden;
# summary click toggles; dialog show/close.
h203p=$(ls "$R"/*NET-html-hidden-details.plot 2>/dev/null | head -1)
h203r=$(sed -n 's/.*STR \(HIDDEN203: [0-9]*\/[0-9]* passed\).*/\1/p' "$h203p" 2>/dev/null | head -1)
echo "  HTML-hidden-details: ${h203r:-no summary}"
[ -n "$h203p" ] && grep -o 'STR [0-9] [^"]*FAIL' "$h203p" | sed 's/^STR /  /'
# Patch 204: display: flow-root is a block formatting context root.
f204p=$(ls "$R"/*NET-css-flow-root.plot 2>/dev/null | head -1)
f204r=$(sed -n 's/.*STR \(FLOWROOT204: [0-9]*\/[0-9]* passed\).*/\1/p' "$f204p" 2>/dev/null | head -1)
echo "  CSS-flow-root: ${f204r:-no summary}"
[ -n "$f204p" ] && grep -o 'STR [0-9] [^"]*FAIL' "$f204p" | sed 's/^STR /  /'
# Patch 675: a fixed box's percentage max-height resolves against the
# viewport (its containing block), not its parent -- OneTrust's banner
# inside the 0-height #onetrust-consent-sdk was clamped to height 0.
fm675p=$(ls "$R"/*NET-css-fixed-maxheight.plot 2>/dev/null | head -1)
fm675r=$(sed -n 's/.*STR \(FIXMAX675: [0-9]*\/[0-9]* passed\).*/\1/p' "$fm675p" 2>/dev/null | head -1)
echo "  CSS-fixed-maxheight: ${fm675r:-no summary}"
[ -n "$fm675p" ] && grep -o 'STR [0-9] [^"]*FAIL' "$fm675p" | sed 's/^STR /  /'
[ "$fm675r" = "FIXMAX675: 5/5 passed" ] || fail "fixed percentage max-height against the viewport (675)"
# Patch 206: grid auto-fill/auto-fit by container width; spaced grid-area.
g206p=$(ls "$R"/*NET-css-grid-autofill.plot 2>/dev/null | head -1)
g206r=$(sed -n 's/.*STR \(GRIDFILL206: [0-9]*\/[0-9]* passed\).*/\1/p' "$g206p" 2>/dev/null | head -1)
echo "  css-grid-autofill: ${g206r:-no summary}"
[ -n "$g206p" ] && grep -o 'STR [0-9] [^"]*FAIL' "$g206p" | sed 's/^STR /  /'
# Patch 207: svh/lvh/dvh (etc.) viewport units; lh resolves.
v207p=$(ls "$R"/*NET-css-viewport-units.plot 2>/dev/null | head -1)
v207r=$(sed -n 's/.*STR \(VUNITS207: [0-9]*\/[0-9]* passed\).*/\1/p' "$v207p" 2>/dev/null | head -1)
echo "  css-viewport-units: ${v207r:-no summary}"
[ -n "$v207p" ] && grep -o 'STR [0-9] [^"]*FAIL' "$v207p" | sed 's/^STR /  /'
# Patch 208: -webkit-line-clamp clamps the box to N lines.
l208p=$(ls "$R"/*NET-css-line-clamp.plot 2>/dev/null | head -1)
l208r=$(sed -n 's/.*STR \(CLAMP208: [0-9]*\/[0-9]* passed\).*/\1/p' "$l208p" 2>/dev/null | head -1)
echo "  css-line-clamp: ${l208r:-no summary}"
[ -n "$l208p" ] && grep -o 'STR [0-9] [^"]*FAIL' "$l208p" | sed 's/^STR /  /'
# Patch 210: 1ch is 0.5em when the "0" glyph is not measured.
c210p=$(ls "$R"/*NET-css-ch-unit.plot 2>/dev/null | head -1)
c210r=$(sed -n 's/.*STR \(CHUNIT210: [0-9]*\/[0-9]* passed\).*/\1/p' "$c210p" 2>/dev/null | head -1)
echo "  css-ch-unit: ${c210r:-no summary}"
[ -n "$c210p" ] && grep -o 'STR [0-9] [^"]*FAIL' "$c210p" | sed 's/^STR /  /'
# Patch 211: CSS nesting is flattened by the CSS rewrite.
n211p=$(ls "$R"/*NET-css-nesting.plot 2>/dev/null | head -1)
n211r=$(sed -n 's/.*STR \(NEST211: [0-9]*\/[0-9]* passed\).*/\1/p' "$n211p" 2>/dev/null | head -1)
echo "  css-nesting: ${n211r:-no summary}"
[ -n "$n211p" ] && grep -o 'STR [0-9] [^"]*FAIL' "$n211p" | sed 's/^STR /  /'
# Patch 212: getComputedStyle keeps colour alpha; alpha rounds.
a212p=$(ls "$R"/*NET-js-computed-alpha.plot 2>/dev/null | head -1)
a212r=$(sed -n 's/.*STR \(ALPHA212: [0-9]*\/[0-9]* passed\).*/\1/p' "$a212p" 2>/dev/null | head -1)
echo "  js-computed-alpha: ${a212r:-no summary}"
[ -n "$a212p" ] && grep -o 'STR [0-9] [^"]*FAIL' "$a212p" | sed 's/^STR /  /'
# Patch 213: discrete media features answer for the Vita.
m213p=$(ls "$R"/*NET-css-media-features.plot 2>/dev/null | head -1)
m213r=$(sed -n 's/.*STR \(MQFEAT213: [0-9]*\/[0-9]* passed\).*/\1/p' "$m213p" 2>/dev/null | head -1)
echo "  css-media-features: ${m213r:-no summary}"
[ -n "$m213p" ] && grep -o 'STR [0-9] [^"]*FAIL' "$m213p" | sed 's/^STR /  /'
# Patch 676: an iframe resized after layout re-evaluates @media
# (width) rules instead of keeping the styles cascaded at its first
# size (the Sourcepoint consent dialog's sheet instead of modal).
m676p=$(ls "$R"/*NET-css-iframe-media-resize.plot 2>/dev/null | head -1)
m676r=$(sed -n 's/.*STR \(IFRAMEMEDIA676: [0-9]*\/[0-9]* passed\).*/\1/p' "$m676p" 2>/dev/null | head -1)
echo "  css-iframe-media-resize: ${m676r:-no summary}"
[ -n "$m676p" ] && grep -o 'STR [0-9]* [^"]*FAIL' "$m676p" | sed 's/^STR /  /'
# Patch 676 Review 1: the log must show a MEDIA676 reconvert for a
# breakpoint-crossing resize (iframe B, 300 -> 960, cascaded at
# 300) and none whose old and new widths are both above the child's
# 659px breakpoint (iframe C, 960 -> 900: no reconvert), and no
# gave-up.
m676seg=$(pgseg NET-css-iframe-media-resize)
m676reconv=$(printf '%s\n' "$m676seg" | grep -c 'MEDIA676 reconvert' || true)
m676wide=$(printf '%s\n' "$m676seg" | awk '/MEDIA676 reconvert/ { match($0, /MEDIA676 reconvert ([0-9]+) x [0-9]+ -> ([0-9]+) x/, a); if (a[1] > 659 && a[2] > 659) n++ } END { print n+0 }')
m676gaveup=$(printf '%s\n' "$m676seg" | grep -c 'MEDIA676 gave up' || true)
# Patch 681: iframe E (range syntax, resized only after the child
# confirms narrow) must reconvert exactly once. The A/B reconvert
# total is timing-dependent -- the cascade can already be wide, the
# layout correct, with zero reconverts (reproduced on clean 318c304:
# 6/6 passed, reconverts=0, gate failed) -- so E carries the
# deterministic reconvert requirement, by tag.
m676ecount=$(printf '%s\n' "$m676seg" | grep -c 'MEDIA676 reconvert.*tag=E' || true)
echo "  css-iframe-media-resize: MEDIA676 reconverts=${m676reconv} tag=E=${m676ecount} non-crossing=${m676wide} gave-up=${m676gaveup}"
# Patch 676 Review 2: a box-less (300x150) cross-origin iframe
# resized to 960px, then five parent relayouts, must reconvert
# exactly once -- the reconvert cascades with the reformat size,
# not with GETDIMS' stale 300x150, which looped (youtube: 9).
m676dp=$(ls "$R"/*NET-css-iframe-media-resize-d.plot 2>/dev/null | head -1)
m676dr=$(sed -n 's/.*STR \(IFRAMEMEDIAD676: [0-9]*\/[0-9]* passed\).*/\1/p' "$m676dp" 2>/dev/null | head -1)
echo "  css-iframe-media-resize-d: ${m676dr:-no summary}"
[ -n "$m676dp" ] && grep -o 'STR [0-9]* [^"]*FAIL' "$m676dp" | sed 's/^STR /  /'
m676dseg=$(pgseg NET-css-iframe-media-resize-d)
m676dcount=$(printf '%s\n' "$m676dseg" | grep -c 'MEDIA676 reconvert.*tag=D' || true)
m676dgaveup=$(printf '%s\n' "$m676dseg" | grep -c 'MEDIA676 gave up' || true)
echo "  css-iframe-media-resize-d: tag=D MEDIA676 reconverts=${m676dcount} gave-up=${m676dgaveup}"
# Patch 214: line-height: normal is the font's own (1.164).
l214p=$(ls "$R"/*NET-css-line-height-normal.plot 2>/dev/null | head -1)
l214r=$(sed -n 's/.*STR \(LINEH214: [0-9]*\/[0-9]* passed\).*/\1/p' "$l214p" 2>/dev/null | head -1)
echo "  css-line-height-normal: ${l214r:-no summary}"
[ -n "$l214p" ] && grep -o 'STR [0-9] [^"]*FAIL' "$l214p" | sed 's/^STR /  /'
# Patch 215: crypto.subtle digest + HMAC.
s215p=$(ls "$R"/*NET-js-crypto-subtle.plot 2>/dev/null | head -1)
s215r=$(sed -n 's/.*STR \(SUBTLE215: [0-9]*\/[0-9]* passed\).*/\1/p' "$s215p" 2>/dev/null | head -1)
echo "  js-crypto-subtle: ${s215r:-no summary}"
[ -n "$s215p" ] && grep -o 'STR [0-9] [^"]*FAIL' "$s215p" | sed 's/^STR /  /'
# Patch 216: @supports knows the properties we lack.
u216p=$(ls "$R"/*NET-css-supports-absent.plot 2>/dev/null | head -1)
u216r=$(sed -n 's/.*STR \(SUPABS216: [0-9]*\/[0-9]* passed\).*/\1/p' "$u216p" 2>/dev/null | head -1)
echo "  css-supports-absent: ${u216r:-no summary}"
[ -n "$u216p" ] && grep -o 'STR [0-9] [^"]*FAIL' "$u216p" | sed 's/^STR /  /'
# Patch 217: inline svg auto sizes from the viewBox ratio.
v217p=$(ls "$R"/*NET-css-svg-size.plot 2>/dev/null | head -1)
v217r=$(sed -n 's/.*STR \(SVGSIZE217: [0-9]*\/[0-9]* passed\).*/\1/p' "$v217p" 2>/dev/null | head -1)
echo "  css-svg-size: ${v217r:-no summary}"
[ -n "$v217p" ] && grep -o 'STR [0-9] [^"]*FAIL' "$v217p" | sed 's/^STR /  /'
# Patch 218: <progress> / <meter> bars.
p218p=$(ls "$R"/*NET-html-progress-meter.plot 2>/dev/null | head -1)
p218r=$(sed -n 's/.*STR \(PROGRESS218: [0-9]*\/[0-9]* passed\).*/\1/p' "$p218p" 2>/dev/null | head -1)
echo "  html-progress-meter: ${p218r:-no summary}"
[ -n "$p218p" ] && grep -o 'STR [0-9] [^"]*FAIL' "$p218p" | sed 's/^STR /  /'
# Patch 219: unloaded iframes / video keep their size.
e219p=$(ls "$R"/*NET-html-embed-placeholders.plot 2>/dev/null | head -1)
e219r=$(sed -n 's/.*STR \(EMBED219: [0-9]*\/[0-9]* passed\).*/\1/p' "$e219p" 2>/dev/null | head -1)
echo "  html-embed-placeholders: ${e219r:-no summary}"
[ -n "$e219p" ] && grep -o 'STR [0-9] [^"]*FAIL' "$e219p" | sed 's/^STR /  /'
# Patch 220: letter-spacing / word-spacing measured and drawn.
s220p=$(ls "$R"/*NET-css-letter-spacing.plot 2>/dev/null | head -1)
s220r=$(sed -n 's/.*STR \(SPACING220: [0-9]*\/[0-9]* passed\).*/\1/p' "$s220p" 2>/dev/null | head -1)
echo "  css-letter-spacing: ${s220r:-no summary}"
[ -n "$s220p" ] && grep -o 'STR [0-9] [^"]*FAIL' "$s220p" | sed 's/^STR /  /'
# Patches 326/327: math functions nest (clamp(24px, calc(100vw / 18),
# 80px)), a divisor may be followed by whitespace, and viewport/absolute
# units scale exactly (10vw = innerWidth/10, 45pt = 60px).
c326p=$(ls "$R"/*NET-css-calc-nested.plot 2>/dev/null | head -1)
c326r=$(sed -n 's/.*STR \(CALCNEST326: [0-9]*\/[0-9]* passed\).*/\1/p' "$c326p" 2>/dev/null | head -1)
echo "  css-calc-nested: ${c326r:-no summary}"
[ -n "$c326p" ] && grep -o 'STR [0-9]* [^"]*FAIL' "$c326p" | sed 's/^STR /  /'
# Patch 328: :not() takes a selector list (compound, list, complex).
n328p=$(ls "$R"/*NET-css-not-list.plot 2>/dev/null | head -1)
n328r=$(sed -n 's/.*STR \(NOTLIST328: [0-9]*\/[0-9]* passed\).*/\1/p' "$n328p" 2>/dev/null | head -1)
echo "  css-not-list: ${n328r:-no summary}"
[ -n "$n328p" ] && grep -o 'STR [0-9]* [^"]*FAIL' "$n328p" | sed 's/^STR /  /'
# Patch 329: a var() declaration competes at its own cascade position.
v329p=$(ls "$R"/*NET-css-var-order.plot 2>/dev/null | head -1)
v329r=$(sed -n 's/.*STR \(VARORDER329: [0-9]*\/[0-9]* passed\).*/\1/p' "$v329p" 2>/dev/null | head -1)
echo "  css-var-order: ${v329r:-no summary}"
[ -n "$v329p" ] && grep -o 'STR [0-9]* [^"]*FAIL' "$v329p" | sed 's/^STR /  /'
# Patch 330: a calc font-size that loses the cascade leaves the winner's
# calc expression alone.
f330p=$(ls "$R"/*NET-css-font-size-calc.plot 2>/dev/null | head -1)
f330r=$(sed -n 's/.*STR \(FSCALC330: [0-9]*\/[0-9]* passed\).*/\1/p' "$f330p" 2>/dev/null | head -1)
echo "  css-font-size-calc: ${f330r:-no summary}"
[ -n "$f330p" ] && grep -o 'STR [0-9]* [^"]*FAIL' "$f330p" | sed 's/^STR /  /'
# Patch 331: a flex item's automatic minimum is capped by its max-width.
f331p=$(ls "$R"/*NET-css-flex-auto-min-max.plot 2>/dev/null | head -1)
f331r=$(sed -n 's/.*STR \(FLEXAUTOMIN331: [0-9]*\/[0-9]* passed\).*/\1/p' "$f331p" 2>/dev/null | head -1)
echo "  css-flex-auto-min-max: ${f331r:-no summary}"
[ -n "$f331p" ] && grep -o 'STR [0-9]* [^"]*FAIL' "$f331p" | sed 's/^STR /  /'
# Patch 333: display:inline children of flex/grid containers blockify.
b333p=$(ls "$R"/*NET-css-flex-blockify.plot 2>/dev/null | head -1)
b333r=$(sed -n 's/.*STR \(FLEXBLOCKIFY333: [0-9]*\/[0-9]* passed\).*/\1/p' "$b333p" 2>/dev/null | head -1)
echo "  css-flex-blockify: ${b333r:-no summary}"
[ -n "$b333p" ] && grep -o 'STR [0-9]* [^"]*FAIL' "$b333p" | sed 's/^STR /  /'
# Patch 334: a flex item's specified width is its max-content contribution.
c334p=$(ls "$R"/*NET-css-flex-item-width-contrib.plot 2>/dev/null | head -1)
c334r=$(sed -n 's/.*STR \(FLEXCONTRIB334: [0-9]*\/[0-9]* passed\).*/\1/p' "$c334p" 2>/dev/null | head -1)
echo "  css-flex-item-width-contrib: ${c334r:-no summary}"
[ -n "$c334p" ] && grep -o 'STR [0-9]* [^"]*FAIL' "$c334p" | sed 's/^STR /  /'
# Patch 336: grid line names are not tracks; var() in
# grid-template-columns expands from this sheet (rem/em as 16px px).
g336p=$(ls "$R"/*NET-css-grid-named-var.plot 2>/dev/null | head -1)
g336r=$(sed -n 's/.*STR \(GRIDNAMES336: [0-9]*\/[0-9]* passed\).*/\1/p' "$g336p" 2>/dev/null | head -1)
echo "  css-grid-named-var: ${g336r:-no summary}"
[ -n "$g336p" ] && grep -o 'STR [0-9]* [^"]*FAIL' "$g336p" | sed 's/^STR /  /'
# Patch 337: fr sizing honours minmax floors as max(N, share); minmax(0, N)
# grows toward N before fr tracks share the rest.
g337p=$(ls "$R"/*NET-css-grid-fr-minmax.plot 2>/dev/null | head -1)
g337r=$(sed -n 's/.*STR \(GRIDFR337: [0-9]*\/[0-9]* passed\).*/\1/p' "$g337p" 2>/dev/null | head -1)
echo "  css-grid-fr-minmax: ${g337r:-no summary}"
[ -n "$g337p" ] && grep -o 'STR [0-9]* [^"]*FAIL' "$g337p" | sed 's/^STR /  /'
# Patches 338/339: mixed-sign calc() sums are exact; padding never negative.
c339p=$(ls "$R"/*NET-css-calc-negative.plot 2>/dev/null | head -1)
c339r=$(sed -n 's/.*STR \(CALCNEG339: [0-9]*\/[0-9]* passed\).*/\1/p' "$c339p" 2>/dev/null | head -1)
echo "  css-calc-negative: ${c339r:-no summary}"
[ -n "$c339p" ] && grep -o 'STR [0-9]* [^"]*FAIL' "$c339p" | sed 's/^STR /  /'
# Patch 340: grid track var() from another sheet; keyword tracks keep the
# list. Patches 341/342: nested grids do not inherit tracks; grid padding.
x340p=$(ls "$R"/*NET-css-grid-var-crosssheet.plot 2>/dev/null | head -1)
x340r=$(sed -n 's/.*STR \(GRIDXSHEET340: [0-9]*\/[0-9]* passed\).*/\1/p' "$x340p" 2>/dev/null | head -1)
echo "  css-grid-var-crosssheet: ${x340r:-no summary}"
[ -n "$x340p" ] && grep -o 'STR [0-9]* [^"]*FAIL' "$x340p" | sed 's/^STR /  /'
n341p=$(ls "$R"/*NET-css-grid-nested-padding.plot 2>/dev/null | head -1)
n341r=$(sed -n 's/.*STR \(GRIDNEST341: [0-9]*\/[0-9]* passed\).*/\1/p' "$n341p" 2>/dev/null | head -1)
echo "  css-grid-nested-padding: ${n341r:-no summary}"
[ -n "$n341p" ] && grep -o 'STR [0-9]* [^"]*FAIL' "$n341p" | sed 's/^STR /  /'
# Patch 345: an explicit min-width turns off the flex automatic minimum;
# a definite flex-basis 0 stays 0.
m345p=$(ls "$R"/*NET-css-flex-min-width-explicit.plot 2>/dev/null | head -1)
m345r=$(sed -n 's/.*STR \(FLEXMINW345: [0-9]*\/[0-9]* passed\).*/\1/p' "$m345p" 2>/dev/null | head -1)
echo "  css-flex-min-width-explicit: ${m345r:-no summary}"
[ -n "$m345p" ] && grep -o 'STR [0-9]* [^"]*FAIL' "$m345p" | sed 's/^STR /  /'
# Patch 347: BBC's grids -- calc max-width, repeat(24, 1fr), grid item
# sizing and margins, per-axis placement.
u347p=$(ls "$R"/*NET-css-grid-uniform-placement.plot 2>/dev/null | head -1)
u347r=$(sed -n 's/.*STR \(GRIDUNI347: [0-9]*\/[0-9]* passed\).*/\1/p' "$u347p" 2>/dev/null | head -1)
echo "  css-grid-uniform-placement: ${u347r:-no summary}"
[ -n "$u347p" ] && grep -o 'STR [0-9]* [^"]*FAIL' "$u347p" | sed 's/^STR /  /'
# Patch 348: grid placement in style="" and element.style.
i348p=$(ls "$R"/*NET-css-grid-inline-placement.plot 2>/dev/null | head -1)
i348r=$(sed -n 's/.*STR \(GRIDINL348: [0-9]*\/[0-9]* passed\).*/\1/p' "$i348p" 2>/dev/null | head -1)
echo "  css-grid-inline-placement: ${i348r:-no summary}"
[ -n "$i348p" ] && grep -o 'STR [0-9]* [^"]*FAIL' "$i348p" | sed 's/^STR /  /'
# Patch 349: grid items' margins/borders, outer-height alignment, the
# container's definite height.
o349p=$(ls "$R"/*NET-css-grid-item-offsets.plot 2>/dev/null | head -1)
o349r=$(sed -n 's/.*STR \(GRIDOFS349: [0-9]*\/[0-9]* passed\).*/\1/p' "$o349p" 2>/dev/null | head -1)
echo "  css-grid-item-offsets: ${o349r:-no summary}"
[ -n "$o349p" ] && grep -o 'STR [0-9]* [^"]*FAIL' "$o349p" | sed 's/^STR /  /'
# Patch 351: element.style setters for every supported property.
s351p=$(ls "$R"/*NET-js-style-setters.plot 2>/dev/null | head -1)
s351r=$(sed -n 's/.*STR \(STYLESET351: [0-9]*\/[0-9]* passed\).*/\1/p' "$s351p" 2>/dev/null | head -1)
echo "  js-style-setters: ${s351r:-no summary}"
[ -n "$s351p" ] && grep -o 'STR [0-9]* [^"]*FAIL' "$s351p" | sed 's/^STR /  /'
# Patch 353: empty text nodes render nothing.
e353p=$(ls "$R"/*NET-js-empty-text-nodes.plot 2>/dev/null | head -1)
e353r=$(sed -n 's/.*STR \(EMPTYTXT353: [0-9]*\/[0-9]* passed\).*/\1/p' "$e353p" 2>/dev/null | head -1)
echo "  js-empty-text-nodes: ${e353r:-no summary}"
[ -n "$e353p" ] && grep -o 'STR [0-9]* [^"]*FAIL' "$e353p" | sed 's/^STR /  /'
# Patch 335: outlines honour their colour's alpha and the group opacity.
# The four sides (unit 785) of the outlines of five 200x20 boxes: the two
# transparent ones draw nothing, the 50% one and the one inside opacity:.5
# trace OPAQUE 2, the opaque one no token.
o335p=$(ls "$R"/*NET-css-outline-alpha.plot 2>/dev/null | head -1)
o335all=$(awk '/^PLOT RECT/ && (($8 - $4 == 200 && $10 - $6 == 2) || ($8 - $4 == 2 && $10 - $6 == 24)) { n++ } END { print n + 0 }' "$o335p" 2>/dev/null)
o335op2=$(awk '/^PLOT RECT/ && (($8 - $4 == 200 && $10 - $6 == 2) || ($8 - $4 == 2 && $10 - $6 == 24)) && /OPAQUE 2( ALPHA [0-9]+)?$/ { n++ } END { print n + 0 }' "$o335p" 2>/dev/null)
echo "  css-outline-alpha: outline rects ${o335all:-?} (12), OPAQUE 2 ${o335op2:-?} (8)"
# Patch 332: isolation: isolate creates a stacking context. The z-index:-1
# fill inside the isolated button paints black over its card; the control
# (isolation: auto) is covered by its card (white, and culled from the
# plot), as in Chromium. Pixels from the snapshot, 18px left of and 20px
# above each button's text mark (inside its fill).
i332p=$(ls "$R"/*-CSS-isolation.plot 2>/dev/null | head -1)
i332s=$(ls "$OUT"/snaps/N-*-CSS-isolation.png 2>/dev/null | head -1)
i332a=$(grep -a -o 'PLOT TEXT X [0-9]* Y [0-9]* STR ISOMARK' "$i332p" 2>/dev/null | awk '{ print $4 - 18 "," $6 - 20; exit }')
i332b=$(grep -a -o 'PLOT TEXT X [0-9]* Y [0-9]* STR CTLMARK' "$i332p" 2>/dev/null | awk '{ print $4 - 18 "," $6 - 20; exit }')
i332px=
if [ -n "$i332s" ] && [ -n "$i332a" ] && [ -n "$i332b" ]; then
	i332px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$i332s" \
		"$i332a" "$i332b" | awk '{printf "%s,%s,%s ", $2, $3, $4}')
fi
echo "  css-isolation: isolated fill / control ${i332px:-none} (0,0,0 255,255,255)"
# Unit 572: fills draw their exact alpha -- black at rgba alpha .02 .05 .1
# .15 .2 .25 .3 .5 .75 1 on white, then opacity groups .1 .2 .3; the red
# channel of each swatch's centre is 255 * (1 - alpha), within 1. Before
# 572: 255 for .02, 191 for every one of .05-.3 (fixes49's buckets).
fa572s=$(ls "$OUT"/snaps/N-*-CSS-fill-alpha.png 2>/dev/null | head -1)
fa572px=
fa572bad=
if [ -n "$fa572s" ]; then
	fa572px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$fa572s" \
		40,50 120,50 200,50 280,50 360,50 440,50 520,50 600,50 680,50 760,50 \
		40,130 120,130 200,130 | awk '{printf "%s ", $2}')
	fa572bad=$(echo "$fa572px" | awk '{ split("250 242 230 217 204 191 179 128 64 0 230 204 179", w, " ")
		n = 0; for (i = 1; i <= 13; i++) { d = $i - w[i]; if (d < 0) d = -d; if (d > 1 || $i == "") n++ }
		print n }')
fi
echo "  css-fill-alpha: swatch reds ${fa572px:-none}(250 242 230 217 204 191 179 128 64 0 230 204 179, within 1); off by more ${fa572bad:-?} (0)"
# Patch 343: inline SVG viewBox applies (scaled, negative min-y, 960-unit
# Material box). Fixed layout; snapshot pixels.
v343s=$(ls "$OUT"/snaps/N-*-CSS-svg-viewbox.png 2>/dev/null | head -1)
v343px=
if [ -n "$v343s" ]; then
	v343px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$v343s" \
		36,66 12,42 24,106 24,170 24,140 | \
		awk '{printf "%s,%s,%s ", $2, $3, $4}')
fi
echo "  css-svg-viewbox: ${v343px:-none} (255,0,0 238,238,238 255,0,0 255,0,0 238,238,238)"
# Patch 344: relative t / q in inline SVG paths (libsvgtiny reflection).
q344s=$(ls "$OUT"/snaps/N-*-CSS-svg-smooth-quad.png 2>/dev/null | head -1)
q344px=
if [ -n "$q344s" ]; then
	q344px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$q344s" \
		72,72 72,46 24,50 | awk '{printf "%s,%s,%s ", $2, $3, $4}')
fi
echo "  css-svg-smooth-quad: ${q344px:-none} (255,0,0 238,238,238 255,0,0)"
# Patch 352: layered backgrounds keep the top layer; SVG viewBox honours
# preserveAspectRatio (HN's vote arrows).
b352s=$(ls "$OUT"/snaps/N-*-CSS-bg-layers-svg.png 2>/dev/null | head -1)
b352px=
if [ -n "$b352s" ]; then
	b352px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$b352s" \
		20,30 4,30 20,80 4,80 20,54 | awk '{printf "%s,%s,%s ", $2, $3, $4}')
fi
echo "  css-bg-layers-svg: ${b352px:-none} (153,153,153 255,255,255 153,153,153 255,255,255 255,255,255)"
# Patch 354: SVG arc flags without separators (YouTube's icons).
a354s=$(ls "$OUT"/snaps/N-*-CSS-svg-arc-flags.png 2>/dev/null | head -1)
a354px=
if [ -n "$a354s" ]; then
	a354px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$a354s" \
		24,64 24,51 4,44 | awk '{printf "%s,%s,%s ", $2, $3, $4}')
fi
echo "  css-svg-arc-flags: ${a354px:-none} (255,0,0 255,0,0 255,255,255)"
# Patch 355: WebP images decode (bbc.com story images).
w355s=$(ls "$OUT"/snaps/N-*-CSS-img-webp.png 2>/dev/null | head -1)
w355px=
if [ -n "$w355s" ]; then
	w355px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$w355s" \
		10,60 30,60 | awk '{printf "%s,%s,%s ", $2, $3, $4}')
fi
echo "  css-img-webp: ${w355px:-none} (255,0,0 0,0,255)"
# Patch 356: inline SVG takes the CSS fill it inherits.
f356s=$(ls "$OUT"/snaps/N-*-CSS-svg-fill-inherit.png 2>/dev/null | head -1)
f356px=
if [ -n "$f356s" ]; then
	f356px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$f356s" \
		20,60 20,92 20,124 20,156 20,188 20,220 | awk '{printf "%s,%s,%s ", $2, $3, $4}')
fi
echo "  css-svg-fill-inherit: ${f356px:-none} (255,0,0 0,0,255 255,128,0 0,170,0 255,255,255 0,0,255)"
# Patch 357: page CSS reaches inline SVG children.
c357s=$(ls "$OUT"/snaps/N-*-CSS-svg-child-css.png 2>/dev/null | head -1)
c357px=
if [ -n "$c357s" ]; then
	c357px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$c357s" \
		20,60 20,92 20,124 20,156 20,188 20,220 20,252 | awk '{printf "%s,%s,%s ", $2, $3, $4}')
fi
echo "  css-svg-child-css: ${c357px:-none} (255,136,0 0,170,0 255,255,255 255,136,0 255,0,255 0,170,0 255,0,255)"
# Patch 358: CSS stroke / stroke-width on inline SVG.
s358s=$(ls "$OUT"/snaps/N-*-CSS-svg-stroke.png 2>/dev/null | head -1)
s358px=
if [ -n "$s358s" ]; then
	s358px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$s358s" \
		8,72 24,72 8,128 12,184 8,240 | awk '{printf "%s,%s,%s ", $2, $3, $4}')
fi
echo "  css-svg-stroke: ${s358px:-none} (255,0,0 255,255,255 0,170,0 0,0,255 255,255,255)"
# Patch 359: antialiased SVG path fills -- a half-covered diagonal pixel
# and a 1px bar straddling two columns read 127 grey, as background and
# inline (the old centre-sampled filler drew one column solid, one empty).
a359s=$(ls "$OUT"/snaps/N-*-CSS-svg-aa.png 2>/dev/null | head -1)
a359px=
if [ -n "$a359s" ]; then
	a359px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$a359s" \
		5,75 35,45 10,50 60,60 61,60 10,98 60,108 61,108 | awk '{printf "%s,%s,%s ", $2, $3, $4}')
fi
echo "  css-svg-aa: ${a359px:-none} (0,0,0 255,255,255 127,127,127 127,127,127 127,127,127 127,127,127 127,127,127 127,127,127)"
# Patch 360: a column flex container counts its `flex: 1` item's content
# (the automatic minimum), so the footer after it stays below (google.com's
# search form was under its footer); getComputedStyle().flexGrow answers
# instead of overflowing the stack.
f360s=$(ls "$OUT"/snaps/N-*-CSS-flex-column-automin.png 2>/dev/null | head -1)
f360px=
if [ -n "$f360s" ]; then
	f360px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$f360s" \
		10,50 10,70 10,150 10,170 10,190 | awk '{printf "%s,%s,%s ", $2, $3, $4}')
fi
echo "  css-flex-column-automin: ${f360px:-none} (0,0,255 0,170,0 0,170,0 255,0,0 0,170,0)"
# Patch 361: el.style ignores a NaN/undefined write-back (an authored
# width:200px stays 200px wide) and reads the authored style attribute
# (style="display:none" reads 'none', so the toggle shows it).
s361s=$(ls "$OUT"/snaps/N-*-JS-style-invalid.png 2>/dev/null | head -1)
s361px=
if [ -n "$s361s" ]; then
	s361px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$s361s" \
		150,50 300,50 150,70 | awk '{printf "%s,%s,%s ", $2, $3, $4}')
fi
echo "  js-style-invalid: ${s361px:-none} (0,170,0 255,255,255 0,170,0)"
# Patch 363: rounded corners -- the four corners (shorthand, longhands,
# logical names), a solid one-colour border as a ring, a mixed border
# (round since unit 785), a translucent ring.
r363s=$(ls "$OUT"/snaps/N-*-CSS-border-radius.png 2>/dev/null | head -1)
r363px=
if [ -n "$r363s" ]; then
	r363px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$r363s" \
		12,42 60,70 122,42 122,97 232,42 280,41 280,70 342,42 360,60 \
		452,42 547,42 562,42 610,41 | awk '{printf "%s,%s,%s ", $2, $3, $4}')
fi
echo "  css-border-radius: ${r363px:-none} (255,255,255 0,170,0 255,255,255 0,170,0 255,255,255 0,0,255 0,170,0 255,255,255 0,170,0 255,255,255 0,170,0 255,255,255 127,127,255)"
# Patch 346: libsvgtiny staged, its relative t / q fixed at source -- the
# same wave through the <img> path, no serializer rewrite.
r346s=$(ls "$OUT"/snaps/N-*-CSS-svg-reltq.png 2>/dev/null | head -1)
r346px=
if [ -n "$r346s" ]; then
	r346px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$r346s" \
		72,72 72,46 24,50 | awk '{printf "%s,%s,%s ", $2, $3, $4}')
fi
r346p=$(ls "$R"/*-CSS-svg-reltq.plot 2>/dev/null | head -1)
r346n=$(grep -c '^PLOT PATH' "$r346p" 2>/dev/null || true)
r346o=$(grep -c '^PLOT PATH .* OPAQUE' "$r346p" 2>/dev/null || true)
echo "  css-svg-reltq: dip/hump/background ${r346px:-none} (255,0,0 238,238,238 255,0,0), ${r346n:-0} paths drawn (>=1), ${r346o:-0} OPAQUE (0)"
# Patch 221: the space after inline-blocks / replaced boxes.
i221p=$(ls "$R"/*NET-css-inline-block-space.plot 2>/dev/null | head -1)
i221r=$(sed -n 's/.*STR \(IBSPACE221: [0-9]*\/[0-9]* passed\).*/\1/p' "$i221p" 2>/dev/null | head -1)
echo "  css-inline-block-space: ${i221r:-no summary}"
[ -n "$i221p" ] && grep -o 'STR [0-9] [^"]*FAIL' "$i221p" | sed 's/^STR /  /'
# Patch 222: fieldset / legend geometry.
f222p=$(ls "$R"/*NET-html-fieldset-legend.plot 2>/dev/null | head -1)
f222r=$(sed -n 's/.*STR \(FIELDSET222: [0-9]*\/[0-9]* passed\).*/\1/p' "$f222p" 2>/dev/null | head -1)
echo "  html-fieldset-legend: ${f222r:-no summary}"
[ -n "$f222p" ] && grep -o 'STR [0-9] [^"]*FAIL' "$f222p" | sed 's/^STR /  /'
# Patch 223: range / color inputs as widgets.
r223p=$(ls "$R"/*NET-html-range-color.plot 2>/dev/null | head -1)
r223r=$(sed -n 's/.*STR \(RANGECOL223: [0-9]*\/[0-9]* passed\).*/\1/p' "$r223p" 2>/dev/null | head -1)
echo "  html-range-color: ${r223r:-no summary}"
[ -n "$r223p" ] && grep -o 'STR [0-9] [^"]*FAIL' "$r223p" | sed 's/^STR /  /'
# quickjs patch 05: NaN / Infinity constants.
ncp=$(ls "$R"/*NET-js-nan-constants.plot 2>/dev/null | head -1)
ncr=$(sed -n 's/.*STR \(NANCONST: [0-9]*\/[0-9]* passed\).*/\1/p' "$ncp" 2>/dev/null | head -1)
echo "  js-nan-constants: ${ncr:-no summary}"
[ -n "$ncp" ] && grep -o 'STR [0-9] [^"]*FAIL' "$ncp" | sed 's/^STR /  /'
# Patch 224: checkbox / radio size.
c224p=$(ls "$R"/*NET-html-checkbox-size.plot 2>/dev/null | head -1)
c224r=$(sed -n 's/.*STR \(CHECKBOX224: [0-9]*\/[0-9]* passed\).*/\1/p' "$c224p" 2>/dev/null | head -1)
echo "  html-checkbox-size: ${c224r:-no summary}"
[ -n "$c224p" ] && grep -o 'STR [0-9] [^"]*FAIL' "$c224p" | sed 's/^STR /  /'
# Patch 225: no margin on form controls.
m225p=$(ls "$R"/*NET-html-control-margins.plot 2>/dev/null | head -1)
m225r=$(sed -n 's/.*STR \(CTLMARGIN225: [0-9]*\/[0-9]* passed\).*/\1/p' "$m225p" 2>/dev/null | head -1)
echo "  html-control-margins: ${m225r:-no summary}"
[ -n "$m225p" ] && grep -o 'STR [0-9] [^"]*FAIL' "$m225p" | sed 's/^STR /  /'
# Patch 226: the space after inline-blocks in the surrounding font.
i226p=$(ls "$R"/*NET-css-inline-block-space-font.plot 2>/dev/null | head -1)
i226r=$(sed -n 's/.*STR \(IBFONT226: [0-9]*\/[0-9]* passed\).*/\1/p' "$i226p" 2>/dev/null | head -1)
echo "  css-inline-block-space-font: ${i226r:-no summary}"
[ -n "$i226p" ] && grep -o 'STR [0-9] [^"]*FAIL' "$i226p" | sed 's/^STR /  /'
# Patch 227: fractional letter- / word-spacing.
f227p=$(ls "$R"/*NET-css-fractional-spacing.plot 2>/dev/null | head -1)
f227r=$(sed -n 's/.*STR \(FRACSP227: [0-9]*\/[0-9]* passed\).*/\1/p' "$f227p" 2>/dev/null | head -1)
echo "  css-fractional-spacing: ${f227r:-no summary}"
[ -n "$f227p" ] && grep -o 'STR [0-9] [^"]*FAIL' "$f227p" | sed 's/^STR /  /'
# Patch 228: the legend lifted from its fieldset's own border / padding.
l228p=$(ls "$R"/*NET-html-legend-reset.plot 2>/dev/null | head -1)
l228r=$(sed -n 's/.*STR \(LEGEND228: [0-9]*\/[0-9]* passed\).*/\1/p' "$l228p" 2>/dev/null | head -1)
echo "  html-legend-reset: ${l228r:-no summary}"
[ -n "$l228p" ] && grep -o 'STR [0-9] [^"]*FAIL' "$l228p" | sed 's/^STR /  /'
# Patches 238-240 (github.com) share this loop: import.meta.url, import
# maps, custom element constructors + document.firstElementChild +
# PerformanceObserver entry lists.
# Patches 233-236 (make.wordpress.org's o2 app): a raw-text element's own
# innerHTML unescaped (233), offsetParent / offsetTop per CSSOM View (234),
# getComputedStyle for an element with no box (235), inline style outranks
# author rules whatever matched last (236, libcss).
o2_bad=
for g in "js-innerhtml-raw IHRAW 6" "js-offsetparent OFFPARENT 8" \
	 "js-computed-unboxed UNBOXED 7" "css-inline-outranks INLINE236 4" \
	 "js-import-meta IMPORTMETA 4" "js-importmap IMPORTMAP 4" \
	 "js-custom-elements CUSTOMEL 9" "js-shadow-events SHADOWEV 9" "js-attr-names ATTRNAME 7" "js-slot-api SLOTAPI 8" "js-shadow-upgrade SHADOWCE 8" "js-shadow-draw SHADOWDRAW 9" "js-innerhtml-leading IHLEAD 6" "js-charcodeat CHARCODE 8" "js-array-concat CONCAT 10" "js-perfobserver PERFOBS 2" \
	 "js-template-text TPLTEXT 4" "js-selector-list-long LONGLIST 4" \
	 "js-attach-shadow SHADOW 7" "css-late-link LATELINK 3" \
	 "js-xorigin-frame XFRAME 9" "js-scratch-doc SCRATCHDOC 6" \
	 "js-scratch-qsa SCRATCHQSA 6" "js-frame-xdoc XDOC 4" "js-frame-document XDOC2 10" \
	 "js-mo-delivery MODELIV 6" \
	 "js-form-shadow FORMSHADOW 6" \
	 "js-form-shadow-chain FSHADOW2 10" \
	 "js-element-instanceof INSTOF 6" "js-node-names NODENAME 8" \
	 "js-image-load IMGLOAD 11" "js-canvas-2d CANVAS251 22" \
	 "js-wasm WASM254 15" "js-frame-realm REALM 11" \
	 "css-important-operands IMPORTANT264 3" \
	 "css-style-edit STYLEEDIT 4" "css-gcs-props GCSPROPS 9" \
	 "css-flex-gap FLEXGAP 5" \
	 "js-xorigin-frame-early XEARLY 3" \
	 "js-builtins-native BUILTIN 8" "js-perf-timing PERFTIME 10" \
	 "js-device-honest DEVICE 6" "js-window-proto WINPROTO 6" \
	 "js-builtin-shape BSHAPE 8" "js-api-protos APIPROTO 7" \
	 "js-window-order WINORDER 5" "js-document-shape DOCSHAPE 6" \
	 "js-node-shape NODESHAPE 6" "js-descriptors DESCRIPTORS 7" \
	 "js-timer-nesting TIMERNEST 4" "js-resource-timing RESTIMING 9" \
	 "js-form-values FORMVAL 8" "js-form-named FORMNAMED 7" \
	 "js-form-target FORMTARGET 5" "js-charref CHARREF 6" \
	 "js-link-click LINKCLICK 5" "js-block-oc-insert OCINS 7" \
	 "js-polyfill-once POLYONCE 7" "js-url-opaque-path URLPATH 24" "css-var-font-family VARFF 5" "css-var-line-height VARLH 4"; do
	set -- $g
	gp=$(ls "$R"/*NET-$1.plot 2>/dev/null | head -1)
	gr=$(sed -n "s/.*STR \($2: [0-9]*\/[0-9]* passed\).*/\1/p" "$gp" 2>/dev/null | head -1)
	echo "  $1: ${gr:-no summary}"
	[ -n "$gp" ] && grep -o 'STR [0-9] [^"]*FAIL' "$gp" | sed 's/^STR /  /'
	[ "$gr" = "$2: $3/$3 passed" ] || o2_bad="$o2_bad $1"
done
# Patches 263 + 265: a form a script builds is submitted by a hidden submit
# button's click(), with its fields -- the page's dump is the gate httpd's
# /echo answer, the request body: three pre-checks passed, the submit
# event fired, the fields encoded. Before: nothing was submitted (263), or
# an empty body (265).
fsp=$(ls "$R"/*NET-js-form-submit.plot 2>/dev/null | head -1)
fsr=$(grep -a -o 'res=passed3of3&ev=fired&k=v+1' "$fsp" 2>/dev/null | head -1)
echo "  js-form-submit: ${fsr:-no echoed body (the form was not submitted)}"
[ "$fsr" = "res=passed3of3&ev=fired&k=v+1" ] || o2_bad="$o2_bad js-form-submit"
# Unit 544: a navigation's realm runs vita_polyfill once (it ran in the
# reset build and again when js_newthread wired the document). The page
# and its frame check the polyfill's surfaces (POLYONCE above); the engine
# log shows one run per document realm: 2 (before 544, 5; up to unit 712,
# 3, one for the frame's document-less heap).
poseg=$(pgseg NET-js-polyfill-once)
pon=$(printf '%s\n' "$poseg" | grep -c "LIFE vita_polyfill: [0-9]* us" || true)
pod=$(printf '%s\n' "$poseg" | grep -c "qjs: thread document wired" || true)
pof=$(printf '%s\n' "$poseg" | grep -c "LIFE vita_polyfill: deferred to the thread's document wiring" || true)
echo "  js-polyfill-once: polyfill runs ${pon} for ${pod} document realm(s) (2; runs = realms), ${pof} deferred from the build (2)"
[ "${pod:-0}" -eq 2 ] && [ "${pon:-0}" -eq 2 ] && [ "${pof:-0}" -eq 2 ] || o2_bad="$o2_bad js-polyfill-once-count"
# Patch 251: the page's own canvas reaches the screen -- its bitmap is
# plotted at the canvas's size, and the autotest's snapshot shows the
# drawing there (the disc's blue at its centre, the yellow ground near a
# corner). Before 251 nothing was plotted at all.
cvp=$(ls "$R"/*NET-js-canvas-2d.plot 2>/dev/null | head -1)
cvb=$(grep -a -m1 -o 'PLOT BITMAP X [0-9]* Y [0-9]* WIDTH 240 HEIGHT 80' "$cvp" 2>/dev/null || true)
cvs=$(ls "$OUT"/snaps/N-*-NET-js-canvas-2d.png 2>/dev/null | head -1)
cvpx=
if [ -n "$cvb" ] && [ -n "$cvs" ]; then
	set -- $cvb
	cvpx=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$cvs" \
		$(($4 + 40)),$(($6 + 40)) $(($4 + 230)),$(($6 + 5)) | \
		awk '{printf "%s,%s,%s ", $2, $3, $4}')
fi
echo "  js-canvas-2d on screen: ${cvb:-no canvas bitmap plotted}; pixels ${cvpx:-none}"
[ "$cvpx" = "0,85,170 255,204,0 " ] || o2_bad="$o2_bad js-canvas-2d-screen"
# Patch 254: JS-wasm's two long calls (about 5 s each) are sliced -- the
# frontend draws a frame every 200 ms of them (log: "wasm: a call ran N ms,
# M frames drawn during it"); without slicing the page sat frozen.
wsl=$(awk '/page [0-9]*\/[0-9]* NET-js-wasm: navigate/ {on=1; next}
	on && /page [0-9]*\/[0-9]* [^ ]*: navigate/ {on=0}
	on' "$R/log.txt" 2>/dev/null | grep -o 'wasm: a call ran [0-9]* ms, [0-9]* frames' || true)
wsn=$(printf '%s\n' "$wsl" | grep -c 'frames' || true)
wsf=$(printf '%s\n' "$wsl" | sed -n 's/.*ms, \([0-9]*\) frames/\1/p' | sort -n | head -1)
echo "  js-wasm slicing: ${wsn} long calls, fewest frames in one: ${wsf:-none}"
[ "${wsn:-0}" -ge 2 ] && [ "${wsf:-0}" -ge 10 ] || o2_bad="$o2_bad js-wasm-slices"
# innerText (Patch 168): the rendered text, not textContent.
itp=$(ls "$R"/*NET-js-innertext.plot 2>/dev/null | head -1)
itr=$(sed -n 's/.*STR \(INNERTEXT: [0-9]*\/[0-9]* passed\).*/\1/p' "$itp" 2>/dev/null | head -1)
echo "  JS-innertext: ${itr:-no summary}"
[ -n "$itp" ] && grep -o 'STR [0-9] [^"]*FAIL[^"]*' "$itp" | sed 's/^STR /  /'
# Sanitizer primitives (Patch 171): attributes, TreeWalker, NodeIterator,
# Range.createContextualFragment, XMLSerializer, Closure's sanitize loop.
szp=$(ls "$R"/*NET-js-sanitize.plot 2>/dev/null | head -1)
szr=$(sed -n 's/.*STR \(SANITIZE: [0-9]*\/[0-9]* passed\).*/\1/p' "$szp" 2>/dev/null | head -1)
echo "  JS-sanitize: ${szr:-no summary}"
[ -n "$szp" ] && grep -a 'FAIL (want' "$szp" | sed 's/.*STR /  /' | cut -c1-160
# Class changes (Patch 173): a class set on an inline-level element among
# 5000 paragraphs rebuilds its block only; the page times it, the engine
# log must show the local rebuilds (and the block-level one declined).
csp2=$(ls "$R"/*NET-js-class-stall*.plot 2>/dev/null)
clr=$(sed -n 's/.*STR \(CLASSSTALL: [0-9]*\/[0-9]* passed\).*/\1/p' $csp2 2>/dev/null | head -1)
cll=$(pgseg NET-js-class-stall | grep -c 'LIFE rebuild local: rebuilt and laid out' || true)
echo "  JS-class-stall: ${clr:-no summary}; ${cll} class changes rebuilt locally"
[ -n "$csp2" ] && grep -aho 'STR [0-9] [^"]*FAIL' $csp2 | sort -u | sed 's/^STR /  /'
# (each page writes its summary once, at the end: it is in whichever of
# the page's two dumps -- top, -bottom -- was taken after that)
# Block class changes (Patch 174): a paragraph's own class rebuilds that
# block alone and places it back (engine log: "block restyled"); with a
# sibling combinator in the page CSS it must decline to the full rebuild,
# and the following siblings must still restyle (JS-block-class-sibling).
bcp=$(ls "$R"/*NET-js-block-class-stall*.plot 2>/dev/null)
bcr=$(sed -n 's/.*STR \(BLOCKCLASS: [0-9]*\/[0-9]* passed\).*/\1/p' $bcp 2>/dev/null | head -1)
bcl=$(grep -c 'LIFE rebuild local: block restyled [-+]' "$R/netsurf.log" || true)
bsp=$(ls "$R"/*NET-js-block-class-sibling*.plot 2>/dev/null)
bsr=$(sed -n 's/.*STR \(BLOCKSIB: [0-9]*\/[0-9]* passed\).*/\1/p' $bsp 2>/dev/null | head -1)
# Patch 197: count the post-186 decline message. Patch 174's string
# ("page CSS has sibling combinators") was removed by patch 186, which
# split it into precise/conservative variants logged inside
# html_rl_class_sibling_risk plus ONE call-site line per decline,
# "class change may move a sibling selector". The requirement is
# unchanged (>= 3 sibling-risk declines); only the matched log text
# tracks the engine's current wording. Without this the counter is
# permanently 0 and the check can never pass (root cause B of the
# 2026-10-02 cluster bisect).
# Patch 448: a sibling risk now rebuilds the parent; either answer counts.
bsd=$(grep -c 'declined (class change may move a sibling selector)\|a sibling selector can match on the class attribute: the parent' "$R/netsurf.log" || true)
echo "  JS-block-class-stall: ${bcr:-no summary}; ${bcl} blocks restyled locally"
echo "  JS-block-class-sibling: ${bsr:-no summary}; ${bsd} declined for sibling combinators"
# Precise sibling risk (Patch 186): unrelated sibling CSS stays local,
# genuine +/~ risks decline and restyle siblings, :has(+ ...) declines.
s186p=$(ls "$R"/*NET-css-sibling-class*.plot 2>/dev/null)
s186r=$(sed -n 's/.*STR \(SIB186: [0-9]*\/[0-9]* passed\).*/\1/p' $s186p 2>/dev/null | head -1)
s186d=$(grep -c 'sibling risk (class change moves a sibling selector)' "$R/netsurf.log" || true)
s186c=$(grep -c 'sibling risk (page CSS needs conservative sibling check)' "$R/netsurf.log" || true)
echo "  CSS-sibling-class: ${s186r:-no summary}; ${s186d} precise declines, ${s186c} conservative declines"
[ -n "$bcp" ] && grep -aho 'STR [0-9] [^"]*FAIL' $bcp | sort -u | sed 's/^STR /  /'
# Lists and nested blocks (Patch 176): a list item or a block of blocks a
# script adds or removes is built alone and the page laid out once (no
# full box-tree rebuild): markers renumbered, margins collapsed through.
lnp=$(ls "$R"/*NET-js-list-nested-stall*.plot 2>/dev/null)
lnr=$(sed -n 's/.*STR \(LISTNEST: [0-9]*\/[0-9]* passed\).*/\1/p' $lnp 2>/dev/null | head -1)
lnl=$(grep -c 'LIFE rebuild local: blocks rebuilt ([0-9]* added, [0-9]* removed), full layout (a list item or nested blocks)' "$R/netsurf.log" || true)
echo "  JS-list-nested-stall: ${lnr:-no summary}; ${lnl} list/nested changes built alone"
# Patch 364: a block holding images or form controls a script inserts is
# built alone and the page laid out once (JS-block-oc-insert's two
# inserts); before, each was a full box-tree rebuild.
ocl=$(grep -c 'LIFE rebuild local: blocks rebuilt ([0-9]* added, [0-9]* removed), full layout (new block holds images or form controls)' "$R/netsurf.log" || true)
echo "  JS-block-oc-insert: ${ocl} image/control blocks built alone (2 or more)"
[ "${ocl:-0}" -ge 2 ] || fail "image/control blocks built alone"
# Patch 365: floats a script inserts or removes among blocks are placed
# where the DOM has them (built alone, page laid out once). Each page
# must render as the same final DOM written statically, row for row (one
# insert: before, the float drew below the last block; eight inserts,
# moves and a removal), and the engine log must show the float path.
fl_rows() {
	fa=$(ls "$OUT"/snaps/N-*-"$1".png 2>/dev/null | head -1)
	fb=$(ls "$OUT"/snaps/N-*-"$2".png 2>/dev/null | head -1)
	if [ -n "$fa" ] && [ -n "$fb" ]; then
		python3 "$ROOT/tools/vita-sim/png-rows-diff.py" "$fa" "$fb"
	else
		echo missing
	fi
}
flr1=$(fl_rows JS-float-insert-one CSS-float-insert-one-ref)
flr8=$(fl_rows JS-float-insert CSS-float-insert-ref)
fll=$(grep -c 'LIFE rebuild local: blocks rebuilt ([0-9]* added, [0-9]* removed), full layout (\(a float\|floats\) among the blocks)' "$R/netsurf.log" || true)
echo "  JS-float-insert: rows differing from the static page: one $flr1 (0), eight $flr8 (0); ${fll} float changes built alone (4 or more)"
[ "$flr1" = 0 ] && [ "$flr8" = 0 ] && [ "${fll:-0}" -ge 4 ] ||
	fail "script floats placed as the static page"
# Patch 366: a script changing a table cell's text rebuilds the cell's
# content and lays the page out once (before: a full box-tree rebuild).
# The ten-step page renders row for row as the same steps run at parse
# time, and the engine log shows the cell path.
tcr=$(fl_rows JS-table-cell-text CSS-table-cell-text-ref)
tcl=$(grep -c 'LIFE rebuild local: rebuilt, full layout (a table cell)' "$R/netsurf.log" || true)
echo "  JS-table-cell-text: rows differing from the parse-time build $tcr (0); ${tcl} cell changes rebuilt alone (5 or more)"
[ "$tcr" = 0 ] && [ "${tcl:-0}" -ge 5 ] || fail "table cell text rebuilt alone"
# Patch 367: the same for a cell holding floats (before: a full rebuild,
# its float list made it "not one line container of plain content").
tfr=$(fl_rows JS-table-cell-float CSS-table-cell-float-ref)
tfl=$(grep -c 'LIFE rebuild local: rebuilt, full layout (a table cell with floats)' "$R/netsurf.log" || true)
echo "  JS-table-cell-float: rows differing from the parse-time build $tfr (0); ${tfl} cell-with-float changes rebuilt alone (5 or more)"
[ "$tfr" = 0 ] && [ "${tfl:-0}" -ge 5 ] || fail "table cell with floats rebuilt alone"
# Patch 368: a block holding form controls a script removes is unlinked
# locally, its controls released (before: a full rebuild). The page also
# changes a table cell's own class (still the full rebuild) and renders
# row for row as the same steps run at parse time.
rcr=$(fl_rows JS-remove-controls CSS-remove-controls-ref)
rcl=$(grep -c "LIFE rebuild local: removed block's controls released" "$R/netsurf.log" || true)
echo "  JS-remove-controls: rows differing from the parse-time build $rcr (0); ${rcl} control blocks removed locally (3 or more)"
[ "$rcr" = 0 ] && [ "${rcl:-0}" -ge 3 ] || fail "control blocks removed locally"
# Patch 369: a class change on a table cell's own box builds the cell's
# table again (before: a full rebuild); the nine-step page renders row for
# row as the same steps run at parse time.
tkr=$(fl_rows JS-table-cell-class CSS-table-cell-class-ref)
tkl=$(grep -c "LIFE rebuild local: table restyled, full layout (a cell's own class)" "$R/netsurf.log" || true)
echo "  JS-table-cell-class: rows differing from the parse-time build $tkr (0); ${tkl} cell class changes restyled with their table (5 or more)"
[ "$tkr" = 0 ] && [ "${tkl:-0}" -ge 5 ] || fail "cell class changes restyle the table"
# Patch 370: a style attribute change restyles locally, as a class change
# (before: always a full rebuild); the eleven-step page renders row for
# row as the same steps run at parse time.
sar=$(fl_rows JS-style-attr CSS-style-attr-ref)
# (Patch 511: in place, or no change at all, is local too)
sal=$(grep -c "LIFE rebuild local: style attribute change, as a class change\|LIFE rebuild local: style attribute change, the box restyled in place\|LIFE rebuild local: style attribute change restyles nothing" "$R/netsurf.log" || true)
echo "  JS-style-attr: rows differing from the parse-time build $sar (0); ${sal} style attribute changes taken locally (8 or more)"
[ "$sar" = 0 ] && [ "${sal:-0}" -ge 8 ] || fail "style attribute changes taken locally"
# Patch 372: a class or style change on a flex or grid container's own
# box builds the container again on its own and lays the page out whole
# (before: a full rebuild). The twelve-step page renders row for row as
# the same steps run at parse time; one made inline-flex and a class a
# sibling rule sees still take the full rebuild. Patch 375: a container
# holding an image is restyled alone too, its object entry carried over.
fxr=$(fl_rows JS-flex-restyle CSS-flex-restyle-ref)
fxl=$(grep -c "LIFE rebuild local: flex or grid box restyled, full layout" "$R/netsurf.log" || true)
fxo=$(grep -c "LIFE rebuild local: objects re-pointed [1-9]" "$R/netsurf.log" || true)
fxi=$(grep -c "LIFE rebuild local: restyled flex or grid box is no longer a block-level box here" "$R/netsurf.log" || true)
echo "  JS-flex-restyle: rows differing from the parse-time build $fxr (0); ${fxl} flex/grid containers restyled alone (8 or more); objects carried over ${fxo} (1 or more); declined: made inline ${fxi} (1 or more)"
[ "$fxr" = 0 ] && [ "${fxl:-0}" -ge 8 ] && [ "${fxo:-0}" -ge 1 ] &&
	[ "${fxi:-0}" -ge 1 ] || fail "flex and grid containers restyled alone"
# Patch 502: elements inserted into or removed from a block-level flex box
# are placed alone, as blocks are, and the page laid out whole (before:
# the box built again whole). Sixteen steps -- appends, inserts at the
# start and middle, removals, a column box, a :nth-child rule (its
# siblings restyled), a + sibling rule, an inline item, a moved item and a
# run of text (those three: the box built again whole), a display:none
# item, a wrapping box, order:-1, a nested flex item, a box emptied and
# refilled -- render row for row as the same steps at parse time.
fir=$(fl_rows JS-flex-items CSS-flex-items-ref)
fip=$(grep -c "LIFE rebuild local: a flex box's items in or out" "$R/netsurf.log" || true)
fiw=$(grep -c "LIFE rebuild local: a flex or grid box's child list the local path declined, the box built again whole" "$R/netsurf.log" || true)
echo "  JS-flex-items: rows differing from the parse-time build $fir (0); ${fip} flex item changes placed alone (8 or more); fallbacks to the whole box ${fiw} (3 or more)"
[ "$fir" = 0 ] && [ "${fip:-0}" -ge 8 ] && [ "${fiw:-0}" -ge 3 ] ||
	fail "flex items placed alone"
# Patch 503: an <img> or <iframe> into a flex box is placed alone too (the
# builder blockifies it); eight steps render row for row as at parse time
flr=$(fl_rows JS-flex-leaf CSS-flex-leaf-ref)
flseg=$(pgseg JS-flex-leaf)
flp=$(printf '%s\n' "$flseg" | grep -c "LIFE rebuild local: a flex box's items in or out" || true)
flw=$(printf '%s\n' "$flseg" | grep -c "child list the local path declined, the box built again whole" || true)
echo "  JS-flex-leaf: rows differing from the parse-time build $flr (0); leaf changes placed alone ${flp} (6 or more); built whole ${flw} times (0; before unit 978 the <input>)"
[ "$flr" = 0 ] && [ "${flp:-0}" -ge 6 ] && [ "${flw:-1}" = 0 ] || fail "flex leaf items placed alone"
# Patch 504: an :only-child / :only-of-type rule cannot flip a child when
# the parent has two or more children now and two or more with boxes from
# before; the real flips (one child gaining a sibling, two losing one, a
# new <script> + <div> into a single child) are still restyled. Six steps
# render row for row as at parse time.
ocr=$(fl_rows JS-only-child CSS-only-child-ref)
ocseg=$(pgseg JS-only-child)
ocn=$(printf '%s\n' "$ocseg" | grep -c "LIFE rebuild local: an :only-\* rule cannot flip here" || true)
ocf=$(printf '%s\n' "$ocseg" | grep -c "LIFE rebuild local: structural change: [0-9]* matching siblings\{0,1\} restyled alone\|LIFE rebuild local: structural change: the parent's subtree rebuilt" || true)
echo "  JS-only-child: rows differing from the parse-time build $ocr (0); :only-* rules ruled out ${ocn} (2 or more); real flips restyled ${ocf} (3 or more)"
[ "$ocr" = 0 ] && [ "${ocn:-0}" -ge 2 ] && [ "${ocf:-0}" -ge 3 ] || fail ":only-* rules that cannot flip"
# Patch 505: a sibling combinator inside :not() / :is() / :where() is read as
# a rule of the sheet (it made the whole sheet conservative): its real risks
# are answered (since unit 966 by styling alone what the rule reaches, not by
# the whole parent), and an unrelated insert is placed locally. Six steps
# render row for row as at parse time.
snr=$(fl_rows JS-sib-not CSS-sib-not-ref)
snseg=$(pgseg JS-sib-not)
snc=$(printf '%s\n' "$snseg" | grep -c "conservative sibling check" || true)
snp=$(printf '%s\n' "$snseg" | grep -c "sibling rule may reach" || true)
snl=$(printf '%s\n' "$snseg" | grep -c "LIFE rebuild local: blocks placed\|LIFE rebuild local: blocks rebuilt" || true)
echo "  JS-sib-not: rows differing from the parse-time build $snr (0); conservative-sheet checks ${snc} (0); real risks, styled alone ${snp} (4 or more); placed locally ${snl} (2 or more)"
[ "$snr" = 0 ] && [ "${snc:-1}" -eq 0 ] && [ "${snp:-0}" -ge 4 ] && [ "${snl:-0}" -ge 2 ] || fail "sibling combinators inside :not() / :is() / :where()"
# Patch 506: a structural rule's parent (">") or ancestor (" ") context is
# kept; a parent that cannot satisfy it has no hits, while the matching
# boxes' flips are still restyled. Five steps render row for row as at
# parse time.
scr=$(fl_rows JS-struct-ctx CSS-struct-ctx-ref)
scseg=$(pgseg JS-struct-ctx)
# (unit 645: one line a check, "(xN)" rules ruled out: the counts summed)
scx=$(printf '%s\n' "$scseg" | sed -n "s/.*LIFE rebuild local: a structural rule's context is not this parent (x\\([0-9]*\\)).*/\\1/p" | awk '{s+=$1} END {print s+0}')
sch=$(printf '%s\n' "$scseg" | grep -c "LIFE rebuild local: structural check: a structural rule matches a sibling" || true)
echo "  JS-struct-ctx: rows differing from the parse-time build $scr (0); contexts ruled out ${scx} (2 or more); real flips found ${sch} (3 or more)"
[ "$scr" = 0 ] && [ "${scx:-0}" -ge 2 ] && [ "${sch:-0}" -ge 3 ] || fail "structural rules' parent and ancestor context"
# Patch 507: on an insertion, a typeless :*-of-type rule can flip only a
# child of a tag that went in; a <span> among <p>s and <div>s reaches none,
# while new <p>s / <div>s and a removal still find their flips. Four steps
# render row for row as at parse time.
ntr=$(fl_rows JS-nth-type CSS-nth-type-ref)
ntseg=$(pgseg JS-nth-type)
ntx=$(printf '%s\n' "$ntseg" | grep -c "LIFE rebuild local: a typeless :\*-of-type rule cannot reach" || true)
nth=$(printf '%s\n' "$ntseg" | grep -c "LIFE rebuild local: structural check: a structural rule matches a sibling" || true)
echo "  JS-nth-type: rows differing from the parse-time build $ntr (0); typeless :*-of-type ruled out ${ntx} (2 or more); real flips found ${nth} (3 or more)"
[ "$ntr" = 0 ] && [ "${ntx:-0}" -ge 2 ] && [ "${nth:-0}" -ge 3 ] || fail "typeless :*-of-type rules on insertions"
# Patch 508: node.compareDocumentPosition() is libdom's tree-order compare
# (siblings both ways, ancestors, the document, text, detached nodes, a
# null argument, a 48-node sort); every answer renders as written in.
cdr=$(fl_rows JS-cdp CSS-cdp-ref)
echo "  JS-cdp: rows differing from the written-in answers $cdr (0)"
[ "$cdr" = 0 ] || fail "compareDocumentPosition answers"
# Patch 509: a box a local builder keeps for the full reconvert (its new
# boxes fetched an object) is normalised: under a display: table box, its
# table again. The page's <html> carries data-vb-reformat-queued (sim-only
# hook): it is laid out, every width measured again, just before the full
# reconvert -- without the fix that asserted in layout_minmax_table, as
# Wikipedia's #toc did.
ktr=$(fl_rows JS-kept-table CSS-kept-table-ref)
ktseg=$(pgseg JS-kept-table)
ktn=$(printf '%s\n' "$ktseg" | grep -c "LIFE rebuild local: kept box in a table, the table normalised again$" || true)
kth=$(printf '%s\n' "$ktseg" | grep -c "LIFE test hook: a reformat before the full reconvert" || true)
# (Patch 526: the flex box in the table is placed in its old anonymous
# cell now -- no decline, so no kept box and no full reconvert on this
# page; that answer counts too. 509's path keeps its code, not this page.)
# (Unit 972: the box's new item is placed alone, the table is not touched.)
ktp=$(printf '%s\n' "$ktseg" | grep -c "placed in its old anonymous cell\|a flex box's items in or out" || true)
echo "  JS-kept-table: rows differing from the parse-time build $ktr (0); kept box's table normalised ${ktn}, reformat before the full reconvert ${kth} (1 or more each), or placed in its old cell or its item alone ${ktp} (1 or more)"
[ "$ktr" = 0 ] && { { [ "${ktn:-0}" -ge 1 ] && [ "${kth:-0}" -ge 1 ]; } || [ "${ktp:-0}" -ge 1 ]; } || fail "a kept box is normalised before the full reconvert"
# Patch 510: the scan for "can a sheet select on this attribute" reads
# escapes as CSS does (utility-class sheets), skips empty sheets, and finds
# an attribute beside :hover / :active / :focus inert. data-quiet is inert,
# data-other unreferenced (no restyle for either); data-live and the
# escape-spelled data-esc restyle. Four steps render row for row as at
# parse time.
asr=$(fl_rows JS-attr-scan CSS-attr-scan-ref)
asseg=$(pgseg JS-attr-scan)
asi=$(printf '%s\n' "$asseg" | grep -c "LIFE rebuild local: \[data-quiet\] in a sheet only beside :hover / :active / :focus" || true)
asl=$(printf '%s\n' "$asseg" | grep -c "LIFE rebuild local: data-live attribute change, as a class change" || true)
ase=$(printf '%s\n' "$asseg" | grep -c "LIFE rebuild local: data-esc attribute change, as a class change" || true)
asq=$(printf '%s\n' "$asseg" | grep -c "LIFE rebuild local: data-quiet attribute change\|LIFE rebuild local: data-other attribute change" || true)
echo "  JS-attr-scan: rows differing from the parse-time build $asr (0); inert beside a dynamic pseudo-class ${asi} (1 or more); live / escaped restyled ${asl} / ${ase} (1 / 1 or more); quiet ones restyled ${asq} (0)"
[ "$asr" = 0 ] && [ "${asi:-0}" -ge 1 ] && [ "${asl:-0}" -ge 1 ] && [ "${ase:-0}" -ge 1 ] && [ "${asq:-1}" -eq 0 ] || fail "attribute scan: escapes, empty sheets, dynamic pseudo-classes"
# Unit 545: patch 310's attribute scan reads each sheet version once into
# an index of the attribute names its selectors use; every name is then
# answered from it (was: the whole text again for each new name). The
# decisions are 510's / 511's, unchanged (544 arm: the same 6 restyles, 2
# inert lines, nothing for the unreferenced names). Indexes: one per sheet
# version with text -- the UA default sheet, the 300 KB <link> (until patch
# 768 the parse listed it twice, slots 4 and 6, as 537 saw on
# stackoverflow, and the index is keyed per handle: 5), the cases' <style>, and
# the late wildcard sheet D (an escape beyond ASCII); the empty <style> is
# skipped. lang is restyled since unit 946, which selects :lang() (p:lang(fr)).
air=$(fl_rows JS-attr-index CSS-attr-index-ref)
aiseg=$(pgseg JS-attr-index)
aix=$(printf '%s\n' "$aiseg" | grep -c "LIFE rebuild local: attribute index of sheet " || true)
aif=$(printf '%s\n' "$aiseg" | grep -c "LIFE rebuild local: attribute index of sheet [0-9]*: full" || true)
air2=$(printf '%s\n' "$aiseg" | grep -c "LIFE rebuild local: \(data-live\|data-esc\|title\|checked\|data-ns\|data-late\|lang\) attribute change, as a class change" || true)
aiq=$(printf '%s\n' "$aiseg" | grep -c "LIFE rebuild local: \(data-c\|data-s\|data-v\|data-other[1-6]\) attribute change" || true)
aii=$(printf '%s\n' "$aiseg" | grep -c "LIFE rebuild local: \[\(data-quiet\|style\)\] in a sheet only beside :hover" || true)
echo "  JS-attr-index: rows $air (0); indexes built ${aix} (4), full ${aif} (0); restyled ${air2} (7); unreferenced restyled ${aiq} (0); inert ${aii} (2)"
[ "$air" = 0 ] && [ "${aix:-0}" -eq 4 ] && [ "${aif:-1}" -eq 0 ] && [ "${air2:-0}" -eq 7 ] && [ "${aiq:-1}" -eq 0 ] && [ "${aii:-0}" -eq 2 ] || fail "attribute index: one scan per sheet version, same answers"
# Unit 546: jsQuery's native candidates carry the subject's plain attribute
# names as presence tests ([name]): a subject of attribute tests alone
# seeded "*", every element tested in JS each call. Every answer agrees
# with the polyfill's matcher over every element (no seed); the page logs
# 50 calls of an absent attribute over 50 of an absent class -- 545 arm
# 4.24, 546 0.87. Unit 872 made both faster, the class more (0.9 over 0.5 ms:
# 1.6 to 2.0; every element in JS would be 12 over 0.5). Under 4.
asp=$(ls "$R"/*-JS-attr-seed.plot 2>/dev/null | head -1)
ass=$(sed -n 's/.*STR \(ATTRSEED: [0-9]*\/[0-9]* passed\).*/\1/p' "$asp" 2>/dev/null | tail -1)
asr2=$(fl_rows JS-attr-seed CSS-attr-seed-ref)
asseg2=$(pgseg JS-attr-seed)
asq2=$(printf '%s\n' "$asseg2" | sed -n 's/.*ATTRSEED ratio \([0-9.]*\).*/\1/p' | head -1)
echo "  JS-attr-seed: ${ass:-no summary (script did not run?)}, rows $asr2 (0); absent attribute / absent class time ${asq2:-none} (under 4)"
[ "$ass" = "ATTRSEED: 8/8 passed" ] && [ "$asr2" = 0 ] && [ -n "$asq2" ] && awk -v q="$asq2" 'BEGIN { exit !(q < 4) }' || fail "attribute presence in jsQuery's seed"
# Unit 547 (libcss): a finalised custom-property environment drops its own
# bindings that equal what the parent chain gives, and trims its arrays
# (stackoverflow 45 -> 7 MB). Rows: copies of the root's values, the same
# under an override, var() chains per level, an invalid binding shadowing,
# 20 variables, and a root change after load that a component's dropped
# copy must survive. The engine logs each environment that dropped
# bindings when VB_CPENV_LOG is set (the main autotest run above): 546
# arm 0 lines, 547 12.
cpr=$(fl_rows JS-cpenv-drop CSS-cpenv-drop-ref)
cpseg=$(pgseg JS-cpenv-drop)
cpd=$(printf '%s\n' "$cpseg" | grep -c "LIFE custom properties: [0-9]* of [0-9]* own bindings dropped" || true)
echo "  JS-cpenv-drop: rows $cpr (0); environments that dropped inherited copies ${cpd} (6 or more)"
[ "$cpr" = 0 ] && [ "${cpd:-0}" -ge 6 ] || fail "custom property copies of the inherited values dropped"
# Unit 548: a fallback face is opened only for a code point in its own
# charmap (DroidSansFallbackFull 4.0 MB, NanumGothic 2.1 MB read whole
# when opened). JS-font-fallback draws Hanzi / kana / Hangul (the faces
# still answer) and two code points in neither, which the log names
# (547 arm: no such line).
ffd=$(grep -c "font: U+1F9A4 is in no fallback face's coverage, none opened" "$R/log.txt" || true)
ffp=$(grep -c "font: U+E0FF is in no fallback face's coverage, none opened" "$R/log.txt" || true)
echo "  JS-font-fallback: U+1F9A4 / U+E0FF skipped without opening a fallback face ${ffd} / ${ffp} (1 / 1)"
[ "${ffd:-0}" -ge 1 ] && [ "${ffp:-0}" -ge 1 ] || fail "fallback faces opened only for code points they map"
# Unit 549 (RAM): element.style's 85 property accessors made once and
# shared (still own, enumerable accessors on each style object). Rows 1-7
# are the per-element version's answers (548 arm 7/8); row 8 -- two style
# objects share one getter -- is the change.
ssp=$(ls "$R"/*-JS-style-shared.plot 2>/dev/null | head -1)
sss=$(sed -n 's/.*STR \(STYLESHARE: [0-9]*\/[0-9]* passed\).*/\1/p' "$ssp" 2>/dev/null | tail -1)
ssr=$(fl_rows JS-style-shared CSS-style-shared-ref)
echo "  JS-style-shared: ${sss:-no summary (script did not run?)}, rows $ssr (0)"
[ "$sss" = "STYLESHARE: 8/8 passed" ] && [ "$ssr" = 0 ] || fail "element.style accessors shared"
# Unit 550 (RAM): getComputedStyle's result no longer holds a method
# closed over itself (a cycle, freed only at a navigation boundary).
# Rows 1-4 the old answers; row 5: 3000 dropped results grow the script
# heap by under 1 MB (performance.memory; 549 arm 9.9 MB, 550 0).
grp=$(ls "$R"/*-JS-gcs-retain.plot 2>/dev/null | head -1)
grs=$(sed -n 's/.*STR \(GCSRETAIN: [0-9]*\/[0-9]* passed\).*/\1/p' "$grp" 2>/dev/null | tail -1)
grr=$(fl_rows JS-gcs-retain CSS-gcs-retain-ref)
grseg=$(pgseg JS-gcs-retain)
grg=$(printf '%s\n' "$grseg" | sed -n 's/.*GCSRETAIN heap grew \([0-9-]*\) bytes.*/\1/p' | tail -1)
echo "  JS-gcs-retain: ${grs:-no summary (script did not run?)}, rows $grr (0); heap growth over 3000 dropped results ${grg:-none} bytes (under 1048576)"
[ "$grs" = "GCSRETAIN: 5/5 passed" ] && [ "$grr" = 0 ] || fail "getComputedStyle results freed when dropped"
# Unit 551 (RAM): an image URL's attribute copies (a whole srcset) go in a
# context freed after the URL is made, not on the page's box context.
# JS-img-scratch rebuilds an image with a ~20 KB srcset 40 times; with
# VB_BCTX_LOG (the main run above) the engine logs the box context after
# each image URL. Old code: 21 -> 751 KiB; 551: 3 -> 4 KiB. Growth under 64.
isr=$(fl_rows JS-img-scratch CSS-img-scratch-ref)
isseg=$(pgseg JS-img-scratch)
isn=$(printf '%s\n' "$isseg" | grep -c "LIFE image url: box context [0-9]* KiB" || true)
is1=$(printf '%s\n' "$isseg" | sed -n 's/.*LIFE image url: box context \([0-9]*\) KiB.*/\1/p' | head -1)
is2=$(printf '%s\n' "$isseg" | sed -n 's/.*LIFE image url: box context \([0-9]*\) KiB.*/\1/p' | tail -1)
echo "  JS-img-scratch: rows $isr (0); image URLs resolved ${isn} (20 or more); box context ${is1:-?} -> ${is2:-?} KiB (growth under 64)"
[ "$isr" = 0 ] && [ "${isn:-0}" -ge 20 ] && [ -n "$is1" ] && [ $(( ${is2:-0} - ${is1:-0} )) -lt 64 ] || fail "image URL scratch freed, not kept on the box context"
# Unit 552: the sheet rewrite cache takes sheets up to 2 MB (was 512 KB),
# within a 3 MB budget. CSS-big-inline's ~570 KB inline sheet (changed by
# the rewrite: an @layer block) is processed twice; the second must come
# from the cache (551: rewritten both times, 18 + 19 ms). Unit 893: the
# boxes stay when little comes after them, so the page may now process
# the big sheet only once -- that is better, and also passes.
bir=$(fl_rows CSS-big-inline CSS-big-inline-ref)
biseg=$(pgseg CSS-big-inline)
bih=$(printf '%s\n' "$biseg" | grep -c "css rewrite: 574332 bytes from the cache" || true)
bia=$(printf '%s\n' "$biseg" | grep -c "css rewrite: 574332 -> " || true)
bif=$(( ${bia:-0} - ${bih:-0} ))	# each hit also logs its (cheap) "N -> M" line
echo "  CSS-big-inline: rows $bir (0); the 570 KB sheet from the cache ${bih} (1 or more), rewritten ${bif} time(s) (1)"
[ "$bir" = 0 ] && { [ "${bih:-0}" -ge 1 ] || [ "$bia" = 1 ]; } || fail "big sheets' rewrites cached"
# Unit 554: the sheet rewrite, ~3x faster with byte-identical output, and
# bounded: its census / light-dark() / @media calc() passes re-run the
# chain until nothing changes, and a one-argument light-dark() never
# stopped -- the stack overflowed (552 arm: this page crashes the
# browser). Past 16 nested runs those passes are skipped.
ldr=$(fl_rows CSS-light-dark-one CSS-light-dark-one-ref)
echo "  CSS-light-dark-one: rows $ldr (0) -- the page loads (552: a crash)"
[ "$ldr" = 0 ] || fail "the sheet rewrite stops on a one-argument light-dark()"
# Unit 556: a coalesced batch (464) under an element whose class or style
# also changed in the batch is answered after that change; its whole
# rebuild holds the coalesced root, which is then not built again
# (wikipedia: <body>'s class change after 129 Cite labels, -86 ms a load).
# The page's rows prove the forced read equals the scheduler's batch;
# they run over ~6 s of timer steps (past the first settle's frame), so
# the page logs its result and the gate reads it from the log.
gdseg=$(pgseg JS-geom-batch-dedupe)
gdr=$(printf '%s\n' "$gdseg" | sed -n 's/.*\[js\] \(GEOMDUP: [0-9]*\/[0-9]* passed.*\)/\1/p' | head -1)
gds=$(printf '%s\n' "$gdseg" | grep -c "built whole earlier in the batch: nothing to rebuild" || true)
echo "  JS-geom-batch-dedupe: ${gdr:-no result} (GEOMDUP: 5/5 passed); coalesced rebuilds skipped ${gds} (3 or more; 554: 0)"
[ "$gdr" = "GEOMDUP: 5/5 passed" ] && [ "${gds:-0}" -ge 3 ] || fail "a coalesced root inside a whole rebuild is not built again"
# Unit 557: a data: URL under 256 bytes in an <img> loads (MacSurf's
# fixes168b took it for a lazy-load spacer and dropped it when no
# data-src followed: no fetch, no replaced box). The page logs its result.
diseg=$(pgseg JS-data-img)
dir=$(printf '%s\n' "$diseg" | sed -n 's/.*\[js\] \(DATAIMG: [0-9]*\/[0-9]* passed.*\)/\1/p' | head -1)
echo "  JS-data-img: ${dir:-no result} (DATAIMG: 11/11 passed)"
[ "$dir" = "DATAIMG: 11/11 passed" ] || fail "data: URL images in <img>"
# Unit 558: style selection. 'revert' snapshots are taken only once a
# pass meets a winning 'revert' (it starts over with them: SELSTAT redo),
# and node_is_visited's answer for the element being selected is
# computed once per selection (SELSTAT vmemo). SELSTAT is cumulative and
# logged at each load's box + cascade done: a page's count is its last
# line minus the last line before it: the warm-up's (SHARDWARM, see
# merge-shards.py) when a worker's range begins at the page (unit 945).
selstat_delta() {
	awk -v pg="$1" -v f="$2" '
	function val(s,   m) { if (match(s, " " f "=[0-9]+")) { m = substr(s, RSTART + length(f) + 2, RLENGTH - length(f) - 2); return m + 0 } return -1 }
	$0 ~ " page [0-9]+/[0-9]+ " pg ": navigate" { on = 1; next }
	on && / page [0-9]+\/[0-9]+ [^ ]+: navigate/ { on = 0; done = 1 }
	/SHARDWARM SELSTAT / { v = val($0); if (v >= 0 && !on && !done) before = v; next }
	/LIFE SELSTAT / { v = val($0); if (v < 0) next; if (on) last = v; else if (!done) before = v }
	END { if (last == "") print "none"; else print last - (before == "" ? 0 : before) }' "$R/netsurf.log"
}
rlr=$(fl_rows CSS-revert-lazy CSS-revert-lazy-ref)
rur=$(selstat_delta CSS-revert-lazy redo)
vmr=$(fl_rows CSS-visited-memo CSS-visited-memo-ref)
vmh=$(selstat_delta CSS-visited-memo vmemo)
echo "  CSS-revert-lazy: rows $rlr (0); revert redos $rur (1 or more; 557: no SELSTAT)"
echo "  CSS-visited-memo: rows $vmr (0); visited answers from the memo $vmh (1 or more)"
[ "$rlr" = 0 ] && [ "$rur" != none ] && [ "${rur:-0}" -ge 1 ] || fail "revert snapshots taken only when a revert wins"
[ "$vmr" = 0 ] && [ "$vmh" != none ] && [ "${vmh:-0}" -ge 1 ] || fail ":visited answered once per selection"
# Unit 559: once a context's revert redos are 1 in 8 (after 32
# selections) its selections take the snapshots up front. 80 reverted
# list items: 558 redoes all 80; 559 ~28 redos, the rest eager.
rmr=$(fl_rows CSS-revert-many CSS-revert-many-ref)
rme=$(selstat_delta CSS-revert-many eager)
rmd=$(selstat_delta CSS-revert-many redo)
echo "  CSS-revert-many: rows $rmr (0); eager selections $rme (1 or more), redos $rmd (under 80; 558: 80)"
[ "$rmr" = 0 ] && [ "$rme" != none ] && [ "${rme:-0}" -ge 1 ] && [ "$rmd" != none ] && [ "${rmd:-80}" -lt 80 ] || fail "revert snapshots up front once redos are frequent"
# Unit 560: a custom-property binding holding no var() substitutes to
# itself, so it is not copied before 547's drop; only the bindings that
# stay get their own copy. The page's after-load root change and ten rows
# must render as the ref; VB_CPENV_LOG lines "560: ... var-free bindings
# dropped uncopied" in its segment (559: none).
cvr=$(fl_rows JS-cpenv-varfree CSS-cpenv-varfree-ref)
cvseg=$(pgseg JS-cpenv-varfree)
cvn=$(printf '%s\n' "$cvseg" | grep -c "LIFE custom properties 560: [0-9]* of [0-9]* var-free bindings dropped uncopied" || true)
echo "  JS-cpenv-varfree: rows $cvr (0); var-free bindings dropped uncopied in ${cvn} environments (6 or more; 559: 0)"
[ "$cvr" = 0 ] && [ "${cvn:-0}" -ge 6 ] || fail "var-free custom properties not copied before the drop"
# Unit 561: a failing css_select_style no longer frees the parent's bloom.
# The sim hook (data-vb-selfail) fails one selection; before 561 the run
# aborted on heap corruption here (the whole autotest stops). Now: the
# hook fired and the page settled (NetSurf's BoxConvert error page).
sfseg=$(pgseg CSS-select-fail)
sfh=$(printf '%s\n' "$sfseg" | grep -c "LIFE selfail: a selection made to fail" || true)
sfs=$(printf '%s\n' "$sfseg" | grep -c "settled" || true)
echo "  CSS-select-fail: selection failed by the hook ${sfh} (1), page settled after it ${sfs} (1 or more)"
[ "${sfh:-0}" = 1 ] && [ "${sfs:-0}" -ge 1 ] || fail "a failed style selection leaves the parent's bloom alone"
# Unit 562: a var() consumer's parse is memoised on its declaration, keyed
# by the substituted tokens' values (type + interned text): a hit reuses
# the parsed value; the cascade still applies it per element. SELSTAT
# varhit counts the hits (561: no such field).
cmr=$(fl_rows JS-cpvar-memo CSS-cpvar-memo-ref)
cmh=$(selstat_delta JS-cpvar-memo varhit)
echo "  JS-cpvar-memo: rows $cmr (0); var() consumer parses from the memo $cmh (20 or more)"
[ "$cmr" = 0 ] && [ "$cmh" != none ] && [ "${cmh:-0}" -ge 20 ] || fail "var() consumer parses memoised"
# Unit 563: the data: fetcher -- no overread for a type shorter than
# ";base64" (ASan evidence: 562 heap-buffer-overflow at data.c:204, 563
# clean), and Content-Type kept for a long type (562: 5/6, row 5 type
# null). The page logs its result.
dmseg=$(pgseg JS-data-url-mime)
dmr=$(printf '%s\n' "$dmseg" | sed -n 's/.*\[js\] \(DATAMIME: [0-9]*\/[0-9]* passed.*\)/\1/p' | head -1)
echo "  JS-data-url-mime: ${dmr:-no result} (DATAMIME: 6/6 passed)"
[ "$dmr" = "DATAMIME: 6/6 passed" ] || fail "data: URL types: short ones read in bounds, long ones kept"
# Unit 564: an SVG <img> got no intrinsic size when box construction took
# over its early (box-less) fetch: no reformat, 0 x 0, nothing drawn (the
# first <img> of each SVG URL -- most logos and icons). Reformatted to the
# box (or the 300 x 150 default) at hand-over; new Image() too. The page
# logs its result (563: 1/7).
svseg=$(pgseg JS-svg-img)
svr=$(printf '%s\n' "$svseg" | sed -n 's/.*\[js\] \(SVGIMG: [0-9]*\/[0-9]* passed.*\)/\1/p' | head -1)
echo "  JS-svg-img: ${svr:-no result} (SVGIMG: 8/8 passed)"
[ "$svr" = "SVGIMG: 8/8 passed" ] || fail "SVG images get their intrinsic size"
# Unit 573: strings over 1 MiB are kept. MacSurf's recycled-struct guards
# (libdom string.c, libwapcaplet) read every one as "": a 1.1 MB inline
# script never ran, a 1.2 MB data: <img> had no src (and fetched its own
# page), a 1.1 MB inline sheet, a 1.5 MB setAttribute, a 1.2 MB text node
# and a 1.2 MB data: new Image() were all empty. 572: 0/7.
big573seg=$(pgseg JS-big-strings)
big573r=$(printf '%s\n' "$big573seg" | sed -n 's/.*\[js\] \(BIGSTR: [0-9]*\/[0-9]* passed.*\)/\1/p' | head -1)
big573g=$(printf '%s\n' "$big573seg" | grep -c 'fixes446[fg]\|fixes569 LEN' || true)
echo "  JS-big-strings: ${big573r:-no result} (BIGSTR: 7/7 passed); length guards hit ${big573g:-?} (0)"
[ -n "$big573seg" ] && printf '%s\n' "$big573seg" | grep -o '\[js\] BIGSTR [0-9] FAIL.*' | sed 's/^/  /'
[ "$big573r" = "BIGSTR: 7/7 passed" ] && [ "${big573g:-1}" = 0 ] || fail "strings over 1 MiB"
# Unit 574: nsurl_create / nsurl_join size their buffers by the bytes that
# can be escaped (were 3x / 4x the longest section) and normalise a dot-free
# path in place; box_extract_link sizes for its spaces. The URLs must not
# change: 4000 seeded random relative / absolute URLs (spaces, quotes, <>,
# non-ASCII, %, dot segments, data:, up to 3000 characters) through
# new URL() and a.href, checksummed. -984580591 from 573 to 840. Unit 841:
# one of them is malformed (//']-...), and a.href gives it as it is written,
# as Chromium does; it was "". The sum of all others is unchanged.
urlf574seg=$(pgseg JS-url-fuzz)
urlf574r=$(printf '%s\n' "$urlf574seg" | sed -n 's/.*\[js\] URLFUZZ: sum \(-*[0-9]*\).*/\1/p' | head -1)
echo "  JS-url-fuzz: checksum ${urlf574r:-no result} (1123170633)"
[ "$urlf574r" = "1123170633" ] || fail "URL normalisation changed (JS-url-fuzz)"
# Unit 575: an <img> with an empty / white-space src fetches nothing. It
# joined to this page, which was fetched as an image, refused (text/html)
# and aborted -- a snapshot of the whole page source each time. Five such
# images (parsed "", "   ", newline; setAttribute ""; new Image() " "):
# 574 5 self-fetches, 575 0; complete true / naturalWidth 0 on both.
ie575seg=$(pgseg JS-img-empty-src)
ie575r=$(printf '%s\n' "$ie575seg" | sed -n 's/.*\[js\] \(IMGEMPTY: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
ie575f=$(printf '%s\n' "$ie575seg" | grep 'LIFE UNACCEPT' | grep -c 'accepted=8 .*url=file:///app0:/testpages/JS-img-empty-src.html' || true)
echo "  JS-img-empty-src: ${ie575r:-no result} (IMGEMPTY: 5/5 passed); fetches of the page itself ${ie575f:-?} (0)"
[ -n "$ie575seg" ] && printf '%s\n' "$ie575seg" | grep -o '\[js\] IMGEMPTY [0-9] FAIL.*' | sed 's/^/  /'
[ "$ie575r" = "IMGEMPTY: 5/5 passed" ] && [ "${ie575f:-1}" = 0 ] || fail "blank img src fetches nothing"
# Unit 576: GIF / BMP / ICO of a width that is not a multiple of 8 draw
# unsheared. Vita bitmaps pad rows to 8 px; libnsgif (no get_rowspan) and
# libnsbmp wrote packed rows. 101 x 40 stripes, 5 px red / 5 px blue: rows
# 1, 5, 39 at x = 2 (red) and 7 (blue), GIF / BMP / ICO. 575: every row
# shifted 3 px per row (row 39 past the decoded data: white).
st576s=$(ls "$OUT"/snaps/N-*-CSS-image-stride.png 2>/dev/null | head -1)
st576px=
if [ -n "$st576s" ]; then
	st576pts=
	for st576ox in 10 130 250; do for st576y in 1 5 39; do for st576x in 2 7; do
		st576pts="$st576pts $((st576ox + st576x)),$((30 + st576y))"
	done; done; done
	st576px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$st576s" $st576pts | \
		awk '{printf "%s,%s,%s ", $2, $3, $4}')
fi
st576want="255,0,0 0,0,255 255,0,0 0,0,255 255,0,0 0,0,255 255,0,0 0,0,255 255,0,0 0,0,255 255,0,0 0,0,255 255,0,0 0,0,255 255,0,0 0,0,255 255,0,0 0,0,255 "
echo "  CSS-image-stride: gif / bmp / ico stripes ${st576px:-none}"
[ "$st576px" = "$st576want" ] || fail "GIF / BMP / ICO rows at the bitmap's stride"
# Unit 577: an s / S after an s / S reflects the right control point
# (libsvgtiny stored y2 in cubic_x). Google's 9-dot icon path (left, at
# 10,30) against nine circles (right, at 300,30), 240 px = 24 units: each
# dot sampled at its centre, 14 px in on four sides and 24 px out on four
# diagonals; the halves must match and the circles read black in / white
# out (81 points each). 576: the path's dots are hooks.
sc577s=$(ls "$OUT"/snaps/N-*-CSS-svg-smooth-curve.png 2>/dev/null | head -1)
sc577l=; sc577r=; sc577ok=no
if [ -n "$sc577s" ]; then
	sc577pts=
	for sc577cy in 90 150 210; do for sc577cx in 70 130 190; do
		for sc577d in 0,0 14,0 -14,0 0,14 0,-14 17,17 -17,17 17,-17 -17,-17; do
			sc577pts="$sc577pts $((sc577cx + ${sc577d%,*})),$((sc577cy + ${sc577d#*,}))"
		done
	done; done
	sc577l=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$sc577s" $sc577pts | awk '{printf "%s ", ($2 < 128) ? "B" : "W"}')
	sc577rp=$(for sc577p in $sc577pts; do echo "$((${sc577p%,*} + 290)),${sc577p#*,}"; done)
	sc577r=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$sc577s" $sc577rp | awk '{printf "%s ", ($2 < 128) ? "B" : "W"}')
	sc577want=$(for sc577i in 1 2 3 4 5 6 7 8 9; do printf 'B B B B B W W W W '; done)
	[ "$sc577l" = "$sc577r" ] && [ "$sc577r" = "$sc577want" ] && sc577ok=yes
fi
echo "  CSS-svg-smooth-curve: path dots match the circles ${sc577ok} (yes)"
[ "$sc577ok" = yes ] || { echo "    path:    $sc577l"; echo "    circles: $sc577r"; fail "SVG smooth curve after a smooth curve"; }
# Unit 578: matchMedia answers through libcss's @media matcher, and that
# matcher reads query lists and `not` right. 14 matchMedia rows (Chromium
# 14/14 at 960 x 544: orientation, compound, ranges, `not`, em, print,
# lists) + 4 @media rules (screen, print / print, screen / not all and
# (max-width / min-width)). 577: 9/18.
mm578seg=$(pgseg JS-match-media)
mm578r=$(printf '%s\n' "$mm578seg" | sed -n 's/.*\[js\] \(MQ578: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  JS-match-media: ${mm578r:-no result} (MQ578: 18/18 passed)"
[ -n "$mm578seg" ] && printf '%s\n' "$mm578seg" | grep -o '\[js\] MQ578 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$mm578r" = "MQ578: 18/18 passed" ] || fail "matchMedia / @media lists and not"
# Unit 579: a ratio-only SVG <img> (viewBox, no width / height) adds
# nothing to a shrink-to-fit container's min / max-content width: a float
# / inline-block around it is 0 wide and it is 0 x 0 (Chromium); with text
# the inline-block is the text's width and the image fills it. 578: 2/5
# (the containers took its natural 300 px).
sk579seg=$(pgseg CSS-svg-shrink-fit)
sk579r=$(printf '%s\n' "$sk579seg" | sed -n 's/.*\[js\] \(SHRINK579: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-svg-shrink-fit: ${sk579r:-no result} (SHRINK579: 5/5 passed)"
[ -n "$sk579seg" ] && printf '%s\n' "$sk579seg" | grep -o '\[js\] SHRINK579 [0-9] FAIL.*' | sed 's/^/  /'
[ "$sk579r" = "SHRINK579: 5/5 passed" ] || fail "ratio-only SVG in a shrink-to-fit container"
# Unit 580: a space at the start of a line is collapsed away when the text
# sits in an inline (<font>): BRAVO / CHARLIE start where DELTA (plain)
# does, ECHO (in a td) where FOX does; the space between two inline
# elements stays: SITEA (space in <i>) where SITEB (space between),
# within 2 px (the space is italic in one, upright in the other; without
# it SITEA would be ~5 px left).
# 579: BRAVO, CHARLIE, ECHO one space right.
ls580p=$(ls "$R"/*-CSS-line-start-space.plot 2>/dev/null | head -1)
ls580x() { sed -n "s/^PLOT TEXT X \([0-9-]*\) Y [0-9-]* STR $1.*/\1/p" "$ls580p" 2>/dev/null | head -1; }
ls580r="BRAVO $(ls580x LSBRAVO) CHARLIE $(ls580x LSCHARLIE) DELTA $(ls580x LSDELTA) ECHO $(ls580x LSECHO) FOX $(ls580x LSFOX) SITEA $(ls580x LSSITEA) SITEB $(ls580x LSSITEB) TA $(ls580x LSTA)"
echo "  CSS-line-start-space: text X $ls580r (BRAVO = CHARLIE = DELTA, ECHO = FOX, SITEA = SITEB +-2 > TA)"
ls580ok=no
if [ -n "$(ls580x LSDELTA)" ] && [ -n "$(ls580x LSSITEB)" ] && [ -n "$(ls580x LSTA)" ] && \
   [ "$(ls580x LSBRAVO)" = "$(ls580x LSDELTA)" ] && [ "$(ls580x LSCHARLIE)" = "$(ls580x LSDELTA)" ] && \
   [ "$(ls580x LSECHO)" = "$(ls580x LSFOX)" ] && \
   [ $(( $(ls580x LSSITEA) - $(ls580x LSSITEB) )) -le 2 ] && [ $(( $(ls580x LSSITEB) - $(ls580x LSSITEA) )) -le 2 ] && \
   [ "$(ls580x LSSITEA)" -gt "$(ls580x LSTA)" ]; then ls580ok=yes; fi
[ "$ls580ok" = yes ] || fail "space at the start of a line in an inline"
# Unit 581: table heights -- the height attribute (dropped), the quirks
# percentage height (body = viewport less its margins), height as the
# border box, spare height distributed to the rows (content centred,
# rows in proportion; a rowspan table keeps the old way). Chromium 6/6,
# 580 0/6.
th581seg=$(pgseg CSS-table-height)
th581r=$(printf '%s\n' "$th581seg" | sed -n 's/.*\[js\] \(TBLH581: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-table-height: ${th581r:-no result} (TBLH581: 6/6 passed)"
[ -n "$th581seg" ] && printf '%s\n' "$th581seg" | grep -o '\[js\] TBLH581 [0-9] FAIL.*' | sed 's/^/  /'
[ "$th581r" = "TBLH581: 6/6 passed" ] || fail "table height attribute / quirks percentage / rows"
# Unit 670: line-height below the font size is honoured, not floored at
# the font size (GitHub's file-list header: height: 0 !important +
# line-height: 0 !important + font-size: 0 !important on its row). And a
# nowrap text box after a zero-width inline start box is forced in, not
# left for the next line (GitHub's commit-message <a> came out 3 lines
# tall). Chromium 11/11 + 9/9 (Review 1: +2 mid-line nowrap checks),
# 669 3/11 + 1/7.
lh670seg=$(pgseg CSS-line-height-zero)
lh670r=$(printf '%s\n' "$lh670seg" | sed -n 's/.*\[js\] \(LH670: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-line-height-zero: ${lh670r:-no result} (LH670: 11/11 passed)"
[ -n "$lh670seg" ] && printf '%s\n' "$lh670seg" | grep -o '\[js\] LH670 [0-9] FAIL.*' | sed 's/^/  /'
[ "$lh670r" = "LH670: 11/11 passed" ] || fail "line-height: 0 / below-font-size line-heights"
nw670seg=$(pgseg CSS-nowrap-inline)
nw670r=$(printf '%s\n' "$nw670seg" | sed -n 's/.*\[js\] \(NW670: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-nowrap-inline: ${nw670r:-no result} (NW670: 9/9 passed)"
[ -n "$nw670seg" ] && printf '%s\n' "$nw670seg" | grep -o '\[js\] NW670 [0-9] FAIL.*' | sed 's/^/  /'
[ "$nw670r" = "NW670: 9/9 passed" ] || fail "white-space: nowrap through inline elements"
# Unit 678: an inline element whose text wrapped to the next line
# reported line 1's rect (the zero-width inline-start box stayed on
# line 1). layout_line() now takes trailing zero-width inline-start
# boxes with the box left for the next line. Chromium 10/10, base
# 5/10 (only the no-wrap controls passed).
iwr678seg=$(pgseg CSS-inline-wrap-rect)
iwr678r=$(printf '%s\n' "$iwr678seg" | sed -n 's/.*\[js\] \(IWR678: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-inline-wrap-rect: ${iwr678r:-no result} (IWR678: 11/11 passed)"
[ -n "$iwr678seg" ] && printf '%s\n' "$iwr678seg" | grep -o '\[js\] IWR678 [0-9] FAIL.*' | sed 's/^/  /'
[ "$iwr678r" = "IWR678: 11/11 passed" ] || fail "inline rect of a wrapped inline element"
# Unit 674: GitHub repo header. A stretched nested flex container's
# relayout kept the stretched height (header icons centred, not at
# y 0), a content:none pseudo-element generates no box (no extra
# breadcrumb separator), a border takes the box transform (separator
# slants), and a childless inline-block hangs on the line baseline.
# Chromium: FS674 6/6 (incl. the two-level column tab), FC674 6/6,
# PL674 4/4, CR674 5/5, HD674 4/4, TV674 5/5. CR674's checks 1-2
# (crumb colour) need cascade layers (patch 696): the unlayered dark
# rule must beat the layered link rule. Checks 3-5 (bold via var,
# ::after advance, :last-child content:none) guard fixes here.
fs674seg=$(pgseg CSS-674-flexstretch)
fs674r=$(printf '%s\n' "$fs674seg" | sed -n 's/.*\[js\] \(FS674: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-674-flexstretch: ${fs674r:-no result} (FS674: 6/6 passed)"
[ -n "$fs674seg" ] && printf '%s\n' "$fs674seg" | grep -o '\[js\] FS674 [0-9] FAIL.*' | sed 's/^/  /'
[ "$fs674r" = "FS674: 6/6 passed" ] || fail "flex stretch relayout keeps the stretched height"
fc674seg=$(pgseg CSS-674-flexcenter)
fc674r=$(printf '%s\n' "$fc674seg" | sed -n 's/.*\[js\] \(FC674: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-674-flexcenter: ${fc674r:-no result} (FC674: 6/6 passed)"
[ -n "$fc674seg" ] && printf '%s\n' "$fc674seg" | grep -o '\[js\] FC674 [0-9] FAIL.*' | sed 's/^/  /'
[ "$fc674r" = "FC674: 6/6 passed" ] || fail "flex align-items: center in a 52px row"
pl674seg=$(pgseg CSS-674-pseudo-last)
pl674r=$(printf '%s\n' "$pl674seg" | sed -n 's/.*\[js\] \(PL674: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-674-pseudo-last: ${pl674r:-no result} (PL674: 4/4 passed)"
[ -n "$pl674seg" ] && printf '%s\n' "$pl674seg" | grep -o '\[js\] PL674 [0-9] FAIL.*' | sed 's/^/  /'
[ "$pl674r" = "PL674: 4/4 passed" ] || fail "content: none suppresses a pseudo-element"
cr674seg=$(pgseg CSS-674-crumb)
cr674r=$(printf '%s\n' "$cr674seg" | sed -n 's/.*\[js\] \(CR674: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-674-crumb: ${cr674r:-no result} (CR674: 5/5 passed)"
[ -n "$cr674seg" ] && printf '%s\n' "$cr674seg" | grep -o '\[js\] CR674 [0-9] FAIL.*' | sed 's/^/  /'
[ "$cr674r" = "CR674: 5/5 passed" ] || fail "breadcrumb crumb: layered link colour, bold via var, ::after advance, last-child content:none"
# Unit 686: hyphens:auto for English (Liang en-US patterns),
# the -webkit-hyphens alias, and &shy; with hyphens:manual. No
# hyphenation without a language (lang="" / none), for lang=fr
# (English-only patterns), for hyphens:none, or for a 4-letter
# word; 5 letters with 2 before / 3 after breaks. Chromium
# (notes/chrome_probe*.py): hyphenation 60px vs none 20px,
# &shy; manual 80px vs none 20px, paragraph auto 320 vs none 340.
hy686seg=$(pgseg CSS-hyphens)
hy686r=$(printf '%s\n' "$hy686seg" | sed -n 's/.*\[js\] \(HY686: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-hyphens: ${hy686r:-no result} (HY686: 12/12 passed)"
[ -n "$hy686seg" ] && printf '%s\n' "$hy686seg" | grep -o '\[js\] HY686 [0-9] FAIL.*' | sed 's/^/  /'
[ "$hy686r" = "HY686: 12/12 passed" ] || fail "hyphens:auto (English, -webkit- alias) and &shy; manual"
# Unit 686 Review 1: break POSITIONS, not just heights. The main
# autotest run set VB_HYPH_SELFTEST, so on its first hyphens:auto
# attempt the engine logged `HY686 word <word> <hyphenated>` for
# every word in hyphens686-words.txt via vb_run_breaks/vb_mark_word.
# Compare exactly against the pyphen reference (notes/
# gen_hyphens_words.py). This is what catches `> 0` for odd-only
# and prefix-applied digits, which the height checks above cannot.
hy686w_rc=0
python3 - "$R/netsurf.log" "$ROOT/testpages/pages/hyphens686-reference.txt" > "$OUT/hy686-words.txt" <<'PY' || hy686w_rc=$?
import re, sys
expected = {}
for line in open(sys.argv[2], encoding='utf-8'):
    line = line.rstrip('\n')
    if line:
        w, hyph = line.split('\t')
        expected[w] = hyph
got, dups = {}, []
for line in open(sys.argv[1], encoding='utf-8', errors='replace'):
    m = re.search(r'HY686 word (\S+) (\S+)', line)
    if m:
        if m.group(1) in got:
            dups.append(m.group(1))
        got[m.group(1)] = m.group(2)
bad = [(w, h, got.get(w)) for w, h in expected.items() if got.get(w) != h]
extra = sorted(set(got) - set(expected))
print(f"HY686 words: {len(expected) - len(bad)}/{len(expected)} passed")
for w, h, g in bad[:20]:
    print(f'  HY686 word FAIL {w}: want {h} got {g}')
if extra:
    print(f'  HY686 word extra: {extra[:20]}')
if dups:
    print(f'  HY686 word duplicates: {dups[:20]}')
sys.exit(0 if not bad and not extra and not dups else 1)
PY
sed 's/^/  /' "$OUT/hy686-words.txt"
[ "$hy686w_rc" = 0 ] || fail "hyphens word-list: engine breaks vs pyphen reference (log: $OUT/hy686-words.txt)"
# Unit 691 (jquery.com home): five defects, one test page each.
# features: pull-four / push-eight float pair keeps its row (layout.c
# relative-offset unit fix). gnav: header sprite floats paint once, at
# their DOM-parent origin (redraw.c hrb_child_origin). nav: rgba panel
# composites over the blue body (knockout.c opacity guard). search:
# typesense-minibar input metrics + ::before magnifier (positioned
# paint pass + background /size shorthand rewrite + SVG background
# DONE redraw). download: flex icon span paints its / 100% 100%
# background. Chromium-verified JS expectations (notes/probe_chrome.py).
f691seg=$(pgseg CSS-691-features)
f691r=$(printf '%s\n' "$f691seg" | sed -n 's/.*\[js\] \(JQ691F: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-691-features: ${f691r:-no result} (JQ691F: 8/8 passed)"
[ -n "$f691seg" ] && printf '%s\n' "$f691seg" | grep -o '\[js\] JQ691F [0-9] FAIL.*' | sed 's/^/  /'
[ "$f691r" = "JQ691F: 8/8 passed" ] || fail "pull-four/push-eight float pair keeps its row"
g691seg=$(pgseg CSS-691-gnav)
g691r=$(printf '%s\n' "$g691seg" | sed -n 's/.*\[js\] \(JQ691G: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-691-gnav: ${g691r:-no result} (JQ691G: 5/5 passed)"
[ -n "$g691seg" ] && printf '%s\n' "$g691seg" | grep -o '\[js\] JQ691G [0-9] FAIL.*' | sed 's/^/  /'
[ "$g691r" = "JQ691G: 5/5 passed" ] || fail "header sprite floats paint once at their origin"
n691seg=$(pgseg CSS-691-nav)
n691r=$(printf '%s\n' "$n691seg" | sed -n 's/.*\[js\] \(JQ691N: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-691-nav: ${n691r:-no result} (JQ691N: 4/4 passed)"
[ -n "$n691seg" ] && printf '%s\n' "$n691seg" | grep -o '\[js\] JQ691N [0-9] FAIL.*' | sed 's/^/  /'
[ "$n691r" = "JQ691N: 4/4 passed" ] || fail "rgba nav panel computes over the blue body"
s691seg=$(pgseg CSS-691-search)
s691r=$(printf '%s\n' "$s691seg" | sed -n 's/.*\[js\] \(JQ691S: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-691-search: ${s691r:-no result} (JQ691S: 4/4 passed)"
[ -n "$s691seg" ] && printf '%s\n' "$s691seg" | grep -o '\[js\] JQ691S [0-9] FAIL.*' | sed 's/^/  /'
[ "$s691r" = "JQ691S: 4/4 passed" ] || fail "typesense-minibar search input metrics"
d691seg=$(pgseg CSS-691-download)
d691r=$(printf '%s\n' "$d691seg" | sed -n 's/.*\[js\] \(JQ691D: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-691-download: ${d691r:-no result} (JQ691D: 3/3 passed)"
[ -n "$d691seg" ] && printf '%s\n' "$d691seg" | grep -o '\[js\] JQ691D [0-9] FAIL.*' | sed 's/^/  /'
[ "$d691r" = "JQ691D: 3/3 passed" ] || fail "download-button icon span paints its background"
# Unit 691 pixel checks: sprite only at its true y (not duplicated one
# banner-height lower), nav panel dark-blue not light grey, search
# magnifier dark glyph, download icon black.
g691s=$(ls "$OUT"/snaps/N-*-CSS-691-gnav.png 2>/dev/null | head -1)
if [ -n "$g691s" ]; then
	g691px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$g691s" 110,70 110,123 | awk '{printf "%s,%s,%s ", $2, $3, $4}')
	echo "  css-691-gnav: ${g691px:-none} (255,255,0 255,255,255)"
	[ "$g691px" = "255,255,0 255,255,255 " ] || fail "header sprite paints once, not duplicated"
fi
n691s=$(ls "$OUT"/snaps/N-*-CSS-691-nav.png 2>/dev/null | head -1)
if [ -n "$n691s" ]; then
	n691px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$n691s" 60,21 | awk '{printf "%s,%s,%s", $2, $3, $4}')
	echo "  css-691-nav: ${n691px:-none} (5,86,141)"
	[ "$n691px" = "5,86,141" ] || fail "rgba nav panel composites over the blue body"
fi
s691s=$(ls "$OUT"/snaps/N-*-CSS-691-search.png 2>/dev/null | head -1)
if [ -n "$s691s" ]; then
	s691px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$s691s" 17,74 | awk '{printf "%s,%s,%s", $2, $3, $4}')
	echo "  css-691-search: magnifier ${s691px:-none} (dark glyph, not 7,105,173)"
	[ "$s691px" != "7,105,173" ] || fail "search magnifier icon paints"
fi
d691s=$(ls "$OUT"/snaps/N-*-CSS-691-download.png 2>/dev/null | head -1)
if [ -n "$d691s" ]; then
	d691px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$d691s" 17,80 | awk '{printf "%s,%s,%s", $2, $3, $4}')
	echo "  css-691-download: icon ${d691px:-none} (0,0,0)"
	[ "$d691px" = "0,0,0" ] || fail "download-button icon paints"
fi
# Unit 674 pixel checks: the separator ::after (rotated border) and a
# real inline-block bar, both in text lines -- slanted, 11px tall,
# hanging on the baseline, not straight and not top-aligned
# (y 20..30): y 25..35 as in Chromium, .9 px of it from the translateY
# (.0625em was no move before unit 742). Grey is rgb(89,99,110).
# Unit 849: the slanted ones have smooth edges, as in Chromium, a little lighter
# (114,122,132 and 177,182,187 there).
sep674s=$(ls "$OUT"/snaps/N-*-CSS-674-separator.png 2>/dev/null | head -1)
sep674v=
if [ -n "$sep674s" ]; then
	sep674v=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$sep674s" 80,25 77,35 80,34 77,25 279,24 279,34 280,29 279,22 279,36 80,22 | awk '{printf "%s,%s,%s ", $2, $3, $4}')
fi
echo "  CSS-674-separator: [${sep674v}] ([168,173,179 208,211,214 255,255,255 255,255,255 89,99,110 89,99,110 255,255,255 255,255,255 255,255,255 255,255,255 ])"
[ "$sep674v" = "168,173,179 208,211,214 255,255,255 255,255,255 89,99,110 89,99,110 255,255,255 255,255,255 255,255,255 255,255,255 " ] || fail "breadcrumb separator: rotated border, baseline-aligned, 11px tall"
sepib674s=$(ls "$OUT"/snaps/N-*-CSS-674-separator-ib.png 2>/dev/null | head -1)
sepib674v=
if [ -n "$sepib674s" ]; then
	sepib674v=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$sepib674s" 80,25 77,35 280,25 277,35 278,25 280,34 279,22 279,36 80,22 77,24 | awk '{printf "%s,%s,%s ", $2, $3, $4}')
fi
echo "  CSS-674-separator-ib: [${sepib674v}] ([168,173,179 208,211,214 168,173,179 208,211,214 255,255,255 255,255,255 255,255,255 255,255,255 255,255,255 255,255,255 ])"
[ "$sepib674v" = "168,173,179 208,211,214 168,173,179 208,211,214 255,255,255 255,255,255 255,255,255 255,255,255 255,255,255 255,255,255 " ] || fail "inline-block separator: rotated border, baseline-aligned, 11px tall"
# Unit 674: currentColor in inline SVG resolves from the CSS colour
# (header icons are not dim by colour -- they were misplaced). Five
# white forms, one orange control (255,136,0).
svg674s=$(ls "$OUT"/snaps/N-*-SVG-674-currentcolor.png 2>/dev/null | head -1)
svg674v=
if [ -n "$svg674s" ]; then
	svg674v=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$svg674s" 20,60 20,92 20,124 20,156 20,188 20,220 | awk '{printf "%s,%s,%s ", $2, $3, $4}')
fi
echo "  SVG-674-currentcolor: [${svg674v}] ([255,255,255 255,255,255 255,255,255 255,255,255 255,255,255 255,136,0 ])"
[ "$svg674v" = "255,255,255 255,255,255 255,255,255 255,255,255 255,255,255 255,136,0 " ] || fail "inline SVG fill=currentColor"
hd674seg=$(pgseg CSS-674-heading)
hd674r=$(printf '%s\n' "$hd674seg" | sed -n 's/.*\[js\] \(HD674: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-674-heading: ${hd674r:-no result} (HD674: 4/4 passed, in isolation)"
[ -n "$hd674seg" ] && printf '%s\n' "$hd674seg" | grep -o '\[js\] HD674 [0-9] FAIL.*' | sed 's/^/  /'
[ "$hd674r" = "HD674: 4/4 passed" ] || fail "heading font shorthand via nested var()"
tv674seg=$(pgseg CSS-674-themevar)
tv674r=$(printf '%s\n' "$tv674seg" | sed -n 's/.*\[js\] \(TV674: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-674-themevar: ${tv674r:-no result} (TV674: 5/5 passed)"
[ -n "$tv674seg" ] && printf '%s\n' "$tv674seg" | grep -o '\[js\] TV674 [0-9] FAIL.*' | sed 's/^/  /'
[ "$tv674r" = "TV674: 5/5 passed" ] || fail "double-attribute theme var selectors"
# Unit 683 (claude.ai/login): var(--name, calc()) custom definitions,
# px/rem calc() folding in line-height/border-radius, the :not() :has()
# drop, and var()/url() SVG fills. Chromium-verified; consent-media
# asserts the Vita coarse-pointer profile (Chrome: 2/4 by design).
dv683seg=$(pgseg CSS-683-varcalc)
dv683r=$(printf '%s\n' "$dv683seg" | sed -n 's/.*\[js\] \(DV683: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-683-varcalc: ${dv683r:-no result} (DV683: 5/5 passed)"
[ -n "$dv683seg" ] && printf '%s\n' "$dv683seg" | grep -o '\[js\] DV683 [0-9] FAIL.*' | sed 's/^/  /'
[ "$dv683r" = "DV683: 5/5 passed" ] || fail "var(--name, calc()) custom definition substitution"
pc683seg=$(pgseg CSS-683-pxcalc)
pc683r=$(printf '%s\n' "$pc683seg" | sed -n 's/.*\[js\] \(PC683: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-683-pxcalc: ${pc683r:-no result} (PC683: 5/5 passed)"
[ -n "$pc683seg" ] && printf '%s\n' "$pc683seg" | grep -o '\[js\] PC683 [0-9] FAIL.*' | sed 's/^/  /'
[ "$pc683r" = "PC683: 5/5 passed" ] || fail "px/rem calc() folding in line-height/border-radius"
# Unit 692 (Stack Overflow buttons): var() fallbacks with whitespace
# after the comma (bare-keyword fallbacks such as inherit), and
# border-radius calc() through cross-sheet var() definitions, nested
# calc() and multi-value forms. CSS-692-invalid-order is NOT gated:
# its cause is libcss's css__cp_env_finalise single-pass order (see
# notes/libcss-proposal.md); the page stays as the proposal's test.
vi692seg=$(pgseg CSS-692-var-inherit)
vi692r=$(printf '%s\n' "$vi692seg" | sed -n 's/.*\[js\] \(VI692: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-692-var-inherit: ${vi692r:-no result} (VI692: 7/7 passed)"
[ -n "$vi692seg" ] && printf '%s\n' "$vi692seg" | grep -o '\[js\] VI692 [0-9] FAIL.*' | sed 's/^/  /'
[ "$vi692r" = "VI692: 7/7 passed" ] || fail "var() fallback with whitespace before a bare-keyword fallback (inherit)"
cr692seg=$(pgseg CSS-692-calc-radius)
cr692r=$(printf '%s\n' "$cr692seg" | sed -n 's/.*\[js\] \(CR692: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-692-calc-radius: ${cr692r:-no result} (CR692: 17/17 passed)"
[ -n "$cr692seg" ] && printf '%s\n' "$cr692seg" | grep -o '\[js\] CR692 [0-9] FAIL.*' | sed 's/^/  /'
[ "$cr692r" = "CR692: 17/17 passed" ] || fail "border-radius calc() via cross-sheet var(), nested calc() and multi-value forms"
ch683seg=$(pgseg CSS-683-cds-host)
ch683r=$(printf '%s\n' "$ch683seg" | sed -n 's/.*\[js\] \(CH683: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-683-cds-host: ${ch683r:-no result} (CH683: 6/6 passed)"
[ -n "$ch683seg" ] && printf '%s\n' "$ch683seg" | grep -o '\[js\] CH683 [0-9] FAIL.*' | sed 's/^/  /'
[ "$ch683r" = "CH683: 6/6 passed" ] || fail "cds-button host size via var(--name, calc()) and calc() line-height/radius"
cs683seg=$(pgseg CSS-683-cds-served)
cs683r=$(printf '%s\n' "$cs683seg" | sed -n 's/.*\[js\] \(CS683: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-683-cds-served: ${cs683r:-no result} (CS683: 5/5 passed)"
[ -n "$cs683seg" ] && printf '%s\n' "$cs683seg" | grep -o '\[js\] CS683 [0-9] FAIL.*' | sed 's/^/  /'
[ "$cs683r" = "CS683: 5/5 passed" ] || fail "cds-button served button stretch (custom props, negative margins)"
sv683seg=$(pgseg CSS-683-served-has)
sv683r=$(printf '%s\n' "$sv683seg" | sed -n 's/.*\[js\] \(SV683: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-683-served-has: ${sv683r:-no result} (SV683: 2/2 passed)"
[ -n "$sv683seg" ] && printf '%s\n' "$sv683seg" | grep -o '\[js\] SV683 [0-9] FAIL.*' | sed 's/^/  /'
[ "$sv683r" = "SV683: 2/2 passed" ] || fail ":has() dropped from multi-argument :not() on a custom element"
cm683seg=$(pgseg CSS-683-consent-media)
cm683r=$(printf '%s\n' "$cm683seg" | sed -n 's/.*\[js\] \(CM683: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-683-consent-media: ${cm683r:-no result} (CM683: 4/4 passed, coarse-pointer profile)"
[ -n "$cm683seg" ] && printf '%s\n' "$cm683seg" | grep -o '\[js\] CM683 [0-9] FAIL.*' | sed 's/^/  /'
[ "$cm683r" = "CM683: 4/4 passed" ] || fail "consent flex-basis rows at 640px (coarse-pointer profile)"
# Unit 697 (claude.ai): a class, id or escaped class named like a property
# (.font-display:not(...), .transition:not(...)) is not a declaration; read as
# one, the rule lost its '{' and the sheet's next rule went with it.
bs697seg=$(pgseg CSS-697-blank-selector)
bs697r=$(printf '%s\n' "$bs697seg" | sed -n 's/.*\[js\] \(BS697: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-697-blank-selector: ${bs697r:-no result} (BS697: 26/26 passed)"
[ -n "$bs697seg" ] && printf '%s\n' "$bs697seg" | grep -o '\[js\] BS697 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$bs697r" = "BS697: 26/26 passed" ] || fail "a class/id named like a property is rewritten as a declaration (rule and the next one lost)"
# Unit 700: placeholders. The script checks what a page can see; the
# placeholders themselves (runs of U+2588) are read as pixels, Chromium's
# values (its 126 is our 127 at opacity .5).
ph700seg=$(pgseg CSS-700-placeholder)
ph700r=$(printf '%s\n' "$ph700seg" | sed -n 's/.*\[js\] \(PH700: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-700-placeholder: ${ph700r:-no result} (PH700: 7/7 passed)"
[ -n "$ph700seg" ] && printf '%s\n' "$ph700seg" | grep -o '\[js\] PH700 [0-9] FAIL.*' | sed 's/^/  /'
[ "$ph700r" = "PH700: 7/7 passed" ] || fail "::placeholder rules and the placeholder attribute, as script sees them"
ph700s=$(ls "$OUT"/snaps/N-*-CSS-700-placeholder.png 2>/dev/null | head -1)
ph700px() {	# WHAT WANT POINT... : the snapshot's colours at the points
	ph700what=$1; ph700want=$2; shift 2; ph700got=
	[ -n "$ph700s" ] && ph700got=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$ph700s" "$@" | awk '{printf "%s,%s,%s ", $2, $3, $4}')
	echo "  CSS-700-placeholder $ph700what: ${ph700got:-none} ($ph700want)"
	[ "$ph700got" = "$ph700want " ] || fail "placeholder pixels: $ph700what"
}
ph700px "default colour (text, search on blue, password, email, number, tel, unknown type)" \
	"117,117,117 117,117,117 117,117,117 117,117,117 117,117,117 117,117,117 117,117,117" \
	40,45 280,45 520,45 760,45 40,420 520,420 760,420
ph700px "none over a value, in a date field, after a script value, once removed" \
	"255,255,255 255,255,255 255,255,255 255,255,255" 40,95 330,95 520,295 760,295
ph700px "set by script, back when a script empties the value" \
	"117,117,117 117,117,117" 520,95 760,95
ph700px "author colour (var, -webkit-input-, own --tw var, currentcolor, transparent)" \
	"180,239,255 200,0,0 0,0,200 0,136,0 255,255,255" 40,145 280,145 760,145 280,195 520,195
ph700px "opacity .5, half currentcolor, group opacity" \
	"127,127,127 127,127,127 127,127,127" 520,145 40,195 760,245
ph700px "lists, specificity, nesting, class set by script, descendant ::placeholder" \
	"120,0,120 117,117,117 0,128,128 200,100,0 0,0,255 90,0,0" 760,195 40,245 280,245 520,245 40,370 280,420
ph700px "textarea: wrapped, newline; clipped to the content box" \
	"117,117,117 117,117,117 255,255,255 117,117,117 117,117,117 255,255,255" 40,292 40,312 280,292 280,312 280,370 400,370
# Unit 699: a selector that can never match here (":where(:has(...))", every
# branch dropped; github's DataTable rule) no longer makes its whole sheet
# conservative, and an ":empty + / ~" rule counts only for an element its
# compound names. Each case ends with the geometry of a copy built at parse
# time; the counts say who rebuilt the parent: exactly the two class changes
# and the two :empty flips a rule does name, none "conservatively".
xx699seg=$(pgseg JS-699-sib-reach)
xx699r=$(printf '%s\n' "$xx699seg" | sed -n 's/.*\[js\] \(XX699: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
xx699c=$(printf '%s\n' "$xx699seg" | grep -c "sibling risk (page CSS needs conservative sibling check)" || true)
xx699p=$(printf '%s\n' "$xx699seg" | grep -c "a sibling selector can match on the class attribute: the parent, built again whole" || true)
xx699e=$(printf '%s\n' "$xx699seg" | grep -c "a sibling rule tests :empty: the parent, built again whole" || true)
echo "  JS-699-sib-reach: ${xx699r:-no result} (XX699: 6/6 passed); conservative checks ${xx699c} (0), parents rebuilt for a class ${xx699p} (2), for :empty ${xx699e} (2)"
[ -n "$xx699seg" ] && printf '%s\n' "$xx699seg" | grep -o '\[js\] XX699 [0-9] FAIL.*' | sed 's/^/  /'
[ "$xx699r" = "XX699: 6/6 passed" ] && [ "${xx699c:-1}" -eq 0 ] && [ "${xx699p:-0}" -eq 2 ] && [ "${xx699e:-0}" -eq 2 ] || fail "what a sibling rule reaches (never-matching :has() lists, :empty)"
# ...and a list with a live branch beside the dropped one, or a rule after a
# comment naming :has(), still restyles the sibling.
xm699seg=$(pgseg JS-699-sib-mixed)
xm699r=$(printf '%s\n' "$xm699seg" | sed -n 's/.*\[js\] \(XM699: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  JS-699-sib-mixed: ${xm699r:-no result} (XM699: 3/3 passed)"
[ -n "$xm699seg" ] && printf '%s\n' "$xm699seg" | grep -o '\[js\] XM699 [0-9] FAIL.*' | sed 's/^/  /'
[ "$xm699r" = "XM699: 3/3 passed" ] || fail "a sibling rule with a dropped :has() branch and a live one"
# Unit 701 (claude.ai): a box-shadow is not scrollable overflow. Chromium
# 10/10, before 3/10. The bars are drawn, not scriptable: snapshot reds at
# the shadowed box's right and bottom edge and a child ring (no bars: 221
# 221 180; before 249 249 76), then the tall and wide controls, which keep
# their bars (not the box's 221).
so701seg=$(pgseg CSS-701-shadow-scroll)
so701r=$(printf '%s\n' "$so701seg" | sed -n 's/.*\[js\] \(SO701: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
so701s=$(ls "$OUT"/snaps/N-*-CSS-701-shadow-scroll.png 2>/dev/null | head -1)
so701px=
[ -n "$so701s" ] && so701px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$so701s" \
	172,80 100,112 372,112 576,60 650,116 | awk '{printf "%s ", $2}')
echo "  CSS-701-shadow-scroll: ${so701r:-no result} (SO701: 10/10 passed); reds ${so701px:-none}(221 221 180, then two bars, not 221)"
[ -n "$so701seg" ] && printf '%s\n' "$so701seg" | grep -o '\[js\] SO701 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$so701r" = "SO701: 10/10 passed" ] || fail "box-shadow counted as scrollable overflow"
echo "$so701px" | awk '{ exit !(NF == 5 && $1 == 221 && $2 == 221 && $3 == 180 && $4 != 221 && $5 != 221) }' || fail "scrollbars from a box-shadow (or none on real overflow)"
# Unit 701: text and its underline paint at their colour's alpha. Full-block
# glyphs, snapshot reds, Chromium's values within 2: black .6, white .57 on
# #303030, #000, #666, .5 in an opacity .5 group, transparent, transparent
# under background-clip:text (block, inline: must stay visible), inherited
# .6, an input's text, an underline at .5, an opaque underline.
# Before: 0 255 0 102 127 0 0 0 0 0 0 0. The script part is a control.
ta701seg=$(pgseg CSS-701-text-alpha)
ta701r=$(printf '%s\n' "$ta701seg" | sed -n 's/.*\[js\] \(TA701: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
ta701s=$(ls "$OUT"/snaps/N-*-CSS-701-text-alpha.png 2>/dev/null | head -1)
ta701px=
[ -n "$ta701s" ] && ta701px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$ta701s" \
	36,70 136,70 236,70 336,70 436,70 536,70 636,70 836,70 736,70 36,170 240,189 440,189 | awk '{printf "%s ", $2}')
ta701bad=$(echo "$ta701px" | awk '{ split("102 165 0 102 191 255 0 0 102 102 127 0", w, " ")
	n = 0; for (i = 1; i <= 12; i++) { d = $i - w[i]; if (d < 0) d = -d; if (d > 2 || $i == "") n++ }
	print n }')
echo "  CSS-701-text-alpha: ${ta701r:-no result} (TA701: 4/4 passed); reds ${ta701px:-none}(102 165 0 102 191 255 0 0 102 102 127 0, within 2); off by more ${ta701bad:-?} (0)"
[ "$ta701r" = "TA701: 4/4 passed" ] || fail "computed colour alpha"
[ "$ta701bad" = 0 ] || fail "text colour alpha not painted"
# Unit 701: a box-shadow ring follows the box's rounded corners. Snapshot
# reds, Chromium's values within 2 (points in the page's comment); before,
# a square ring: 255 0 0 255 255 127 127 0 255 0 255 255 0 255 0 0 0 255.
sc701seg=$(pgseg CSS-701-shadow-corners)
sc701r=$(printf '%s\n' "$sc701seg" | sed -n 's/.*\[js\] \(SC701: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
sc701s=$(ls "$OUT"/snaps/N-*-CSS-701-shadow-corners.png 2>/dev/null | head -1)
sc701px=
[ -n "$sc701s" ] && sc701px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$sc701s" \
	63,63 44,44 150,50 150,110 303,63 286,49 400,170 541,61 552,72 640,65 640,110 \
	150,250 150,350 150,265 288,228 285,225 525,225 640,280 | awk '{printf "%s ", $2}')
sc701bad=$(echo "$sc701px" | awk '{ split("0 255 0 255 127 255 127 255 0 0 255 255 0 255 0 255 0 255", w, " ")
	n = 0; for (i = 1; i <= 18; i++) { d = $i - w[i]; if (d < 0) d = -d; if (d > 2 || $i == "") n++ }
	print n }')
echo "  CSS-701-shadow-corners: ${sc701r:-no result} (SC701: 4/4 passed); reds ${sc701px:-none}; off by more than 2: ${sc701bad:-?} (0)"
[ "$sc701r" = "SC701: 4/4 passed" ] || fail "shadow-corners layout"
[ "$sc701bad" = 0 ] || fail "box-shadow around rounded corners"
# Unit 702: nodes land where after() / before() / append() / prepend() /
# replaceWith() / insertAdjacent*() put them, several at once and in order
# (example.com's paragraphs were reversed: base 9/30); markup is parsed for
# the element it goes into (rows, cells, options, SVG shapes, templates:
# base 10/26). Row texts are in the pages; Chromium passes all of them.
for dp702 in "DOM-702-adjacent DA702 30" "DOM-702-context FC702 26"; do
	set -- $dp702
	dp702seg=$(pgseg "$1")
	dp702r=$(printf '%s\n' "$dp702seg" | sed -n "s/.*\[js\] \($2: [0-9]*\/[0-9]* passed\).*/\1/p" | tail -1)
	echo "  $1: ${dp702r:-no result} ($2: $3/$3 passed)"
	[ -n "$dp702seg" ] && printf '%s\n' "$dp702seg" | grep -o "\[js\] $2 [0-9]* FAIL.*" | sed 's/^/  /'
	[ "$dp702r" = "$2: $3/$3 passed" ] || fail "$1: nodes or markup a script inserts"
done
# Unit 698: fractional line heights (13px x 1.30769 is a 17px line, three
# 22.4px lines are 67px), `normal` from rounded ascent + descent, and the
# HTML standard's user-agent block margins. Check numbers are in the page.
xx698seg=$(pgseg CSS-698-line-height)
xx698r=$(printf '%s\n' "$xx698seg" | sed -n 's/.*\[js\] \(XX698: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-698-line-height: ${xx698r:-no result} (XX698: 19/19 passed)"
[ -n "$xx698seg" ] && printf '%s\n' "$xx698seg" | grep -o '\[js\] XX698 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$xx698r" = "XX698: 19/19 passed" ] || fail "fractional line heights and user-agent block margins"
# Unit 698: a timed message (SELECT+CROSS: 1.5 s) leaves an idle page. Its
# panel covers 190,245 while it shows; before, it stayed until something
# else repainted.
TM="$OUT/toast698"
side_wait toast698
tm698=$(for s in during after; do python3 "$ROOT/tools/vita-sim/png-pixel.py" "$TM/$s.png" 190,245 2>/dev/null | awk '{printf "%s,%s,%s ", $2, $3, $4}'; done)
echo "  timed message on an idle page: ${tm698:-none} (32,32,32 255,255,255 )"
[ "$tm698" = "32,32,32 255,255,255 " ] || fail "a timed message leaves an idle page"
# Patch 752: the first failed save is the last one (vita/card.c). Three
# autotests side by side, each on a card with one fault: "eio" refuses the
# third page's dump half way (the test stops there, the warning covers
# 118,300 until CROSS, no later file appears); "ro" takes no new file (the
# test does not start); "path" has one bad path on a good card (the test
# goes on). After a failure the reason goes out over the network only, so
# the log is read at a receiver.
side_wait card752
cd752bad=
for c in eio ro path; do
	d="$OUT/card752/$c"; v="$d/ux0:data/VitaBrowser"
	first=$(cat "$d"/net/*/log.txt 2>/dev/null | grep -c 'card: FIRST FAILED SAVE' || true)
	stop=$(cat "$d"/net/*/log.txt 2>/dev/null | grep -o 'autotest: STOPPED\|autotest: not started' | tr '\n' ' ' || true)
	px=$(for s in warn read; do python3 "$ROOT/tools/vita-sim/png-pixel.py" "$d/$s.png" 118,300 2>/dev/null | awk '{printf "%s,%s,%s ", $2, $3, $4}'; done)
	later=$(ls "$v" 2>/dev/null | grep -c '^0[4-6]-.*plot$\|^cookies$\|^urldb$\|^card-check' || true)
	[ "$later" -eq 0 ] && later=no || later=some
	red=no; case "$px" in "192,32,32 "*) red=yes ;; esac
	gone=yes; case "$px" in *" 192,32,32 ") gone=no ;; esac
	got="$first failure, ${stop:-ran on }| warning $red, closed $gone | $later later files"
	case $c in
	eio) want="1 failure, autotest: STOPPED | warning yes, closed yes | no later files" ;;
	ro) want="1 failure, autotest: not started | warning yes, closed yes | no later files" ;;
	path) want="0 failure, ran on | warning no, closed yes | some later files" ;;
	esac
	echo "  memory card, $c: $got"
	[ "$got" = "$want" ] || { echo "    wanted: $want"; cd752bad="$cd752bad $c"; }
done
[ -z "$cd752bad" ] || fail "a failed save must stop the writing and the autotest:$cd752bad"
# Unit 705: a line may end without a space -- after a hyphen, between
# ideographs, and not before closing punctuation (UAX #14, measured from
# Chromium by tools/gen-linebreak-table.py). CSS-705-linebreak puts every
# case in a box 0 px wide, so each piece is a line of 10 px: 55/55, base
# 13/49 on the first version. Then line widths and shrink-to-fit.
lb705seg=$(pgseg CSS-705-linebreak)
lb705r=$(printf '%s\n' "$lb705seg" | sed -n 's/.*\[js\] \(LB705: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  CSS-705-linebreak: ${lb705r:-no result} (LB705: 55/55 passed)"
[ -n "$lb705seg" ] && printf '%s\n' "$lb705seg" | grep -o '\[js\] LB705 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$lb705r" = "LB705: 55/55 passed" ] || fail "line breaks without a space"
# Unit 707: SVG strokes keep their fractional width and take their cap,
# join and miter limit (libsvgtiny, plot_style, vita/pathstroke.c), and
# <use> copies move by x/y and transform and take the use's paint.
# CSS-707-strokes samples every row's discriminating pixels.
s707s=$(ls "$OUT"/snaps/N-*-CSS-707-strokes.png 2>/dev/null | head -1)
s707px=
if [ -n "$s707s" ]; then
	s707px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$s707s" \
		24,72 24,70 24,73 24,69 24,126 24,125 24,130 24,124 \
		24,176 6,176 4,176 6,221 \
		24,268 24,270 24,258 24,316 24,318 24,320 \
		24,364 24,366 24,368 32,428 32,416 12,428 | \
		awk '{printf "%s,%s,%s ", $2, $3, $4}')
fi
echo "  CSS-707-strokes: ${s707px:-none} (255,0,0 255,191,191 255,191,191 255,255,255 255,0,0 255,127,127 255,127,127 255,255,255 0,0,255 0,0,255 255,255,255 0,0,255 255,0,0 255,0,0 255,255,255 255,255,255 255,0,0 255,0,0 255,255,255 255,255,255 255,0,0 0,0,255 255,255,255 255,255,255)"
[ "$s707px" = "255,0,0 255,191,191 255,191,191 255,255,255 255,0,0 255,127,127 255,127,127 255,255,255 0,0,255 0,0,255 255,255,255 0,0,255 255,0,0 255,0,0 255,255,255 255,255,255 255,0,0 255,0,0 255,255,255 255,255,255 255,0,0 0,0,255 255,255,255 255,255,255 " ] || fail "SVG stroke width, cap, join or use"
# Unit 709: values libcss dropped with the whole declaration. Each row has an
# earlier, different value that a dropped one leaves standing. The ring is
# outline-style: auto, read from the snapshot (its top edge, and its inside).
vl709seg=$(pgseg CSS-709-values)
vl709r=$(printf '%s\n' "$vl709seg" | sed -n 's/.*\[js\] \(VL709: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  CSS-709-values: ${vl709r:-no result} (VL709: 62/62 passed)"
[ -n "$vl709seg" ] && printf '%s\n' "$vl709seg" | grep -o '\[js\] VL709 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$vl709r" = "VL709: 62/62 passed" ] || fail "CSS values browsers accept"
s709=$(ls "$OUT"/snaps/N-*-CSS-709-values.png 2>/dev/null | head -1)
s709px=
[ -n "$s709" ] && s709px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$s709" 880,37 880,60 880,32 | awk '{printf "%s,%s,%s ", $2, $3, $4}')
echo "  CSS-709-values ring: ${s709px:-none} (255,0,0 255,255,255 255,255,255)"
[ "$s709px" = "255,0,0 255,255,255 255,255,255 " ] || fail "outline-style: auto"
# Unit 710: justify-items / justify-self place the item in its cell and leave
# the text in it alone. Lefts of 28 boxes and 2 with !important (Chromium's).
ji710seg=$(pgseg CSS-710-justify-items)
ji710r=$(printf '%s\n' "$ji710seg" | sed -n 's/.*\[js\] \(JI710: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  CSS-710-justify-items: ${ji710r:-no result} (JI710: 30/30 passed)"
[ -n "$ji710seg" ] && printf '%s\n' "$ji710seg" | grep -o '\[js\] JI710 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$ji710r" = "JI710: 30/30 passed" ] || fail "justify-items sets text-align"
# Unit 711: SVG fill-rule. The middle of eight shapes, and the ring around it:
# evenodd attribute, none, style, from <g>, nonzero inside an evenodd <g>, a
# hole by winding, a star, and the first one as a background image.
s711=$(ls "$OUT"/snaps/N-*-CSS-711-fill-rule.png 2>/dev/null | head -1)
s711px=
[ -n "$s711" ] && s711px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$s711" 20,60 5,45 80,60 140,60 125,45 200,60 260,60 320,60 380,60 380,43 440,60 425,45 | awk '{printf "%s,%s,%s ", $2, $3, $4}')
s711w="255,255,255 255,0,0 255,0,0 255,255,255 255,0,0 255,255,255 255,0,0 255,255,255 255,255,255 255,1,1 255,255,255 0,0,255 "
echo "  CSS-711-fill-rule: ${s711px:-none} ($s711w)"
[ "$s711px" = "$s711w" ] || fail "SVG fill-rule"
# Unit 712: the polyfill does not run, and fail, in a realm with no document.
pf712n=$(ls "$OUT/pageseg" 2>/dev/null | wc -l)
pf712e=$(cat "$OUT"/pageseg/* 2>/dev/null | grep -ac 'no setter for property' || true)
echo "  polyfill errors over $pf712n pages: $pf712e (0)"
[ "$pf712n" -gt 100 ] && [ "$pf712e" = 0 ] || fail "polyfill in a realm with no document"
# Unit 713: a title written after load reaches the window ("gw title") and
# the URL's record; one set after pushState reaches the window only.
ti713seg=$(pgseg JS-713-title)
ti713r=$(printf '%s\n' "$ti713seg" | sed -n 's/.*\[js\] \(TI713: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
ti713w=$(printf '%s\n' "$ti713seg" | grep -o 'gw title: T713 [a-z]*' | uniq | sed 's/.*T713 //' | tr '\n' ' ')
echo "  JS-713-title: ${ti713r:-no result}, titles ${ti713w:-none} (TI713: 8/8 passed, titles one two three four five moved)"
[ -n "$ti713seg" ] && printf '%s\n' "$ti713seg" | grep -o '\[js\] TI713 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$ti713r$ti713w" = "TI713: 8/8 passedone two three four five moved " ] || fail "a title set after load"
# Unit 714: complete, naturalWidth, currentSrc of an image from a srcset.
ss714seg=$(pgseg JS-714-srcset)
ss714r=$(printf '%s\n' "$ss714seg" | sed -n 's/.*\[js\] \(SS714: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-714-srcset: ${ss714r:-no result} (SS714: 13/13 passed)"
[ -n "$ss714seg" ] && printf '%s\n' "$ss714seg" | grep -o '\[js\] SS714 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$ss714r" = "SS714: 13/13 passed" ] || fail "state of a srcset image"
# Unit 715 (scoped): <source> and <track> are void in "in body".
st715seg=$(pgseg JS-715-source-track)
st715r=$(printf '%s\n' "$st715seg" | sed -n 's/.*\[js\] \(ST715: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-715-source-track: ${st715r:-no result} (ST715: 13/13 passed)"
[ -n "$st715seg" ] && printf '%s\n' "$st715seg" | grep -o '\[js\] ST715 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$st715r" = "ST715: 13/13 passed" ] || fail "<source>/<track> void in in-body"
# Unit 691b (scoped): filter: invert() on an SVG background image.
# Middle pixel of each 40px box (x = 20 + 60k, y = 60), plus the
# stroke pixel of the white-fill/black-stroke box (380, 42).
s691b=$(ls "$OUT"/snaps/N-*-CSS-691b-invert.png 2>/dev/null | head -1)
s691bpx=
[ -n "$s691b" ] && s691bpx=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$s691b" 20,60 80,60 140,60 200,60 260,60 320,60 380,60 380,42 440,60 500,60 | awk '{printf "%s,%s,%s ", $2, $3, $4}')
s691bw="0,0,0 255,255,255 0,0,0 128,128,128 128,128,128 0,255,255 0,0,0 255,255,255 255,255,255 255,255,255 "
echo "  CSS-691b-invert: ${s691bpx:-none} ($s691bw)"
[ "$s691bpx" = "$s691bw" ] || fail "filter: invert() on an SVG background"
# Unit 706 (scoped): text-align-last start/end are direction-relative
# (rtl start = right, rtl end = left). The transform itself (UAX #9
# order, Arabic joining) is checked by the host text-engine test.
bi706seg=$(pgseg CSS-706-bidi)
bi706r=$(printf '%s\n' "$bi706seg" | sed -n 's/.*\[js\] \(BI706: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  CSS-706-bidi: ${bi706r:-no result} (BI706: 4/4 passed)"
[ -n "$bi706seg" ] && printf '%s\n' "$bi706seg" | grep -o '\[js\] BI706 [0-9]* FAIL.*' | head -10
[ "$bi706r" = "BI706: 4/4 passed" ] || fail "text-align-last start/end in rtl"
# Unit 704a: which children a structural rule can reach. A rule in :has() never
# matches here; ":is(.a .b):last-child", ":is(.a .b)>:not(:last-child)" and
# ".l>:not([x],:last-child)" name their element or its parent. Each was read as
# "any child of any parent" (github: one element inserted in <body> built the
# page again). Boxes: every one ends as its copy built at parse time; the counts
# say how: the old last child alone (3), the parent whole only for the rule that
# reaches more than eight (1).
sb704seg=$(pgseg JS-704-struct-bound)
sb704r=$(printf '%s\n' "$sb704seg" | sed -n 's/.*\[js\] \(XB704: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
sb704p=$(printf '%s\n' "$sb704seg" | grep -c "structural change: the parent's subtree rebuilt" || true)
sb704a=$(printf '%s\n' "$sb704seg" | grep -c "structural change: 1 matching sibling restyled alone" || true)
sb704d=$(fl_rows JS-704-struct-bound CSS-704-struct-bound-ref)
echo "  JS-704-struct-bound: ${sb704r:-no result} (XB704: 6/6 passed); parents built whole ${sb704p} (1), siblings restyled alone ${sb704a} (3); rows differing from the parse-time build ${sb704d} (0)"
[ -n "$sb704seg" ] && printf '%s\n' "$sb704seg" | grep -o '\[js\] XB704 [0-9] FAIL.*' | sed 's/^/  /'
[ "$sb704r" = "XB704: 6/6 passed" ] && [ "${sb704p:-0}" -eq 1 ] && [ "${sb704a:-0}" -eq 3 ] && [ "$sb704d" = 0 ] || fail "what a structural rule reaches (:has(), nested :is(), a later branch of :not())"
# ...and where the wide answer, or another element, is the right one: the
# compound that flips is not the outer one's, a sibling follows the group (past
# a comment, a list's comma), a list names two compounds.
sw704seg=$(pgseg JS-704-struct-wide)
sw704r=$(printf '%s\n' "$sw704seg" | sed -n 's/.*\[js\] \(XW704: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
sw704p=$(printf '%s\n' "$sw704seg" | grep -c "structural change: the parent's subtree rebuilt" || true)
sw704d=$(fl_rows JS-704-struct-wide CSS-704-struct-wide-ref)
echo "  JS-704-struct-wide: ${sw704r:-no result} (XW704: 6/6 passed); parents built whole ${sw704p} (4); rows differing from the parse-time build ${sw704d} (0)"
[ -n "$sw704seg" ] && printf '%s\n' "$sw704seg" | grep -o '\[js\] XW704 [0-9] FAIL.*' | sed 's/^/  /'
[ "$sw704r" = "XW704: 6/6 passed" ] && [ "${sw704p:-0}" -eq 4 ] && [ "$sw704d" = 0 ] || fail "structural rules whose flip reaches further than their outer compound"
# Unit 704b: a batch answers a change on an element before the changes inside
# it, and those are then in its rebuild: 9 of them on this page (7 before
# unit 951, which rebuilds what holds a select). Not the element's own (3, 4),
# nor one outside (1), nor those in what cannot be rebuilt (7, a file input).
nm704seg=$(pgseg JS-704-nested-marks)
nm704r=$(printf '%s\n' "$nm704seg" | sed -n 's/.*\[js\] \(XN704: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
nm704c=$(printf '%s\n' "$nm704seg" | sed -n 's/.*LIFE rebuild local: \([0-9]*\) changes* inside a subtree built whole earlier in the batch.*/\1/p' | awk '{s+=$1} END {print s+0}')
nm704d=$(fl_rows JS-704-nested-marks CSS-704-nested-marks-ref)
echo "  JS-704-nested-marks: ${nm704r:-no result} (XN704: 7/7 passed); changes answered by their ancestor's rebuild ${nm704c} (9); rows differing from the parse-time build ${nm704d} (0)"
[ -n "$nm704seg" ] && printf '%s\n' "$nm704seg" | grep -o '\[js\] XN704 [0-9] FAIL.*' | sed 's/^/  /'
[ "$nm704r" = "XN704: 7/7 passed" ] && [ "${nm704c:-0}" -eq 9 ] && [ "$nm704d" = 0 ] || fail "nested changes in one batch: the outer one first, the inner ones in it"
# Unit 708: a script that changes the page and measures it again and again in
# one run gets the answers of the page as it is then, not of its first
# measurement; and one that never stops doing so is held to a time limit.
rm708seg=$(pgseg JS-708-remeasure)
rm708r=$(printf '%s\n' "$rm708seg" | sed -n 's/.*\[js\] \(RM708: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  JS-708-remeasure: ${rm708r:-no result} (RM708: 185/185 passed)"
[ -n "$rm708seg" ] && printf '%s\n' "$rm708seg" | grep -o '\[js\] RM708 [0-9]* FAIL.*' | head -20 | sed 's/^/  /'
[ "$rm708r" = "RM708: 185/185 passed" ] || fail "sizes read after a later DOM change in the same run of script"
th708seg=$(pgseg JS-708-thrash)
th708r=$(printf '%s\n' "$th708seg" | sed -n 's/.*\[js\] \(TH708: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  JS-708-thrash: ${th708r:-no result} (TH708: 7/7 passed)"
[ -n "$th708seg" ] && printf '%s\n' "$th708seg" | grep -o '\[js\] TH708 \([0-9]* FAIL\|time\).*' | head -20 | sed 's/^/  /'
[ "$th708r" = "TH708: 7/7 passed" ] || fail "the time limit on layouts forced by measuring"
# QC 723: invalid @layer names dropped (not unlayered), match-parent,
# env() unknown safe-area fallback, placeholder var() expansion cap,
# tr/tbody innerHTML unwrapping its own tag, fragment prepend.
qc753seg=$(pgseg QC-753-followups)
qc753r=$(printf '%s\n' "$qc753seg" | sed -n 's/.*\[js\] \(QC753: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  QC-753-followups: ${qc753r:-no result} (QC753: 23/23 passed)"
[ -n "$qc753seg" ] && printf '%s\n' "$qc753seg" | grep -o '\[js\] QC753 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$qc753r" = "QC753: 23/23 passed" ] || fail "QC 753 follow-ups for units 696-752"
qc753s=$(ls "$OUT"/snaps/N-*-QC-753-followups.png 2>/dev/null | head -1)
qc753px=
[ -n "$qc753s" ] && qc753px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$qc753s" 40,415 | awk '{printf "%s,%s,%s", $2, $3, $4}')
echo "  QC-723 placeholder pixel: ${qc753px:-none} (0,0,255)"
[ "$qc753px" = "0,0,255" ] || fail "placeholder var() expansion cap / later colour"
# QC 753: filter: invert(-1) is invalid and drops; the black SVG
# background at (320,420) must stay black, not invert to white.
qc753inv=
[ -n "$qc753s" ] && qc753inv=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$qc753s" 320,420 | awk '{printf "%s,%s,%s", $2, $3, $4}')
echo "  QC-753 invert(-1) pixel: ${qc753inv:-none} (0,0,0)"
[ "$qc753inv" = "0,0,0" ] || fail "filter: invert(-1) dropped"

# QC 889: follow-ups for units 732-888 (recursion caps, outline
# thin/thick, imagemap overflow, shadow-cycle dispatch, paint caps).
qc889seg=$(pgseg QC-889-followups)
qc889r=$(printf '%s\n' "$qc889seg" | sed -n 's/.*\[js\] \(QC889: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  QC-889-followups: ${qc889r:-no result} (QC889: 14/14 passed)"
[ -n "$qc889seg" ] && printf '%s\n' "$qc889seg" | grep -o '\[js\] QC889 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$qc889r" = "QC889: 14/14 passed" ] || fail "QC 889 follow-ups for units 732-888"

# Unit 716: values written to controls outside a form, and to one without a box.
un716seg=$(pgseg FORM-716-unowned)
un716r=$(printf '%s\n' "$un716seg" | sed -n 's/.*\[js\] \(UN716: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  FORM-716-unowned: ${un716r:-no result} (UN716: 6/6 passed)"
[ -n "$un716seg" ] && printf '%s\n' "$un716seg" | grep -o '\[js\] UN716 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$un716r" = "UN716: 6/6 passed" ] || fail "values of controls outside a form"
# Unit 718: baselines and content heights of four fonts at 20 sizes in 8 line
# heights; then the ink of a bold and a web font H, first and last row and out.
s718r=$(pgseg CSS-718-baseline | sed -n 's/.*\[js\] \(BL718: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
s718=$(ls "$OUT"/snaps/N-*-CSS-718-baseline.png 2>/dev/null | head -1)
s718px=
[ -n "$s718" ] && s718px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$s718" 18,54 18,55 18,83 18,84 16,114 16,115 16,143 16,144 | awk '{printf "%s ", ($3 < 200) ? "ink" : "-"}')
echo "  CSS-718-baseline: ${s718r:-no result}, ink ${s718px:-none} (BL718: 80/80 passed, ink - ink ink - - ink ink - )"
pgseg CSS-718-baseline | grep -o '\[js\] BL718 .* FAIL.*' | head -5 | sed 's/^/  /' || true
[ "$s718r$s718px" = "BL718: 80/80 passed- ink ink - - ink ink - " ] || fail "text baselines"
# Its decoration lines: underline, line-through, overline and a 3 px underline
# at 9 font sizes; the red rows are Chromium's, the rows above and below blank.
s718d=$(ls "$OUT"/snaps/N-*-CSS-718-decoration.png 2>/dev/null | head -1)
s718on=0; s718off=0
if [ -n "$s718d" ]; then
	s718on=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$s718d" \
		25,45 25,76 25,110 25,146 25,147 25,186 25,187 25,231 25,232 25,233 25,286 25,287 25,288 25,289 25,347 25,348 25,349 25,350 25,411 25,412 25,413 25,414 255,40 255,69 255,102 255,138 255,139 255,175 255,176 255,218 255,219 255,220 255,270 255,271 255,272 255,273 255,328 255,329 255,330 255,331 255,391 255,392 255,393 255,394 485,32 485,59 485,91 485,124 485,125 485,160 485,161 485,198 485,199 485,200 485,243 485,244 485,245 485,246 485,298 485,299 485,300 485,301 485,359 485,360 485,361 485,362 715,46 715,47 715,48 715,77 715,78 715,79 715,111 715,112 715,113 715,147 715,148 715,149 715,186 715,187 715,188 715,231 715,232 715,233 715,286 715,287 715,288 715,346 715,347 715,348 715,410 715,411 715,412 | awk '$2 == 255 && $3 == 0 && $4 == 0 { n++ } END { print n + 0 }')
	s718off=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$s718d" \
		25,44 25,46 25,75 25,77 25,109 25,111 25,145 25,148 25,185 25,188 25,230 25,234 25,285 25,290 25,346 25,351 25,410 25,415 255,39 255,41 255,68 255,70 255,101 255,103 255,137 255,140 255,174 255,177 255,217 255,221 255,269 255,274 255,327 255,332 255,390 255,395 485,31 485,33 485,58 485,60 485,90 485,92 485,123 485,126 485,159 485,162 485,197 485,201 485,242 485,247 485,297 485,302 485,358 485,363 715,45 715,49 715,76 715,80 715,110 715,114 715,146 715,150 715,185 715,189 715,230 715,234 715,285 715,289 715,345 715,349 715,409 715,413 | awk '$2 == 255 && $3 == 255 && $4 == 255 { n++ } END { print n + 0 }')
fi
echo "  CSS-718-decoration: $s718on of 93 line rows red, $s718off of 72 rows beside them blank"
[ "$s718on/$s718off" = "93/72" ] || fail "text decoration lines"
# Unit 729: line-through paints over the glyphs (patch 729). The 718 page
# is blank text, so this reads pixels where H stems cross the line.
s729d=$(ls "$OUT"/snaps/N-*-CSS-729-line-through-glyph.png 2>/dev/null | head -1)
s729on=0
if [ -n "$s729d" ]; then
	s729on=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$s729d" \
		12,44 13,44 12,45 13,45 27,44 42,45 51,44 52,45 | awk '$2 == 255 && $3 == 0 && $4 == 0 { n++ } END { print n + 0 }')
fi
echo "  CSS-729-line-through-glyph: $s729on of 8 stem-crossing pixels red"
[ "$s729on" = "8" ] || fail "line-through over the glyphs"
# Unit 723: a sibling rule keeps the parent or ancestor it names (github's
# ".prc-FormControl>:not(label)+*" was read as "any element + any element").
# Every box ends as its copy built at parse time; what a rule
# reaches is styled alone (the whole parent before unit 966), not in the three
# boxes no rule names: 11 child-list changes; 2 class changes build the parent.
sp723seg=$(pgseg JS-723-sib-parent)
sp723r=$(printf '%s\n' "$sp723seg" | sed -n 's/.*\[js\] \(XP723: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
sp723p=$(printf '%s\n' "$sp723seg" | grep -c 'sibling rule may reach' || true)
sp723w=$(printf '%s\n' "$sp723seg" | grep -c 'child-list change: the parent, built again whole' || true)
sp723c=$(printf '%s\n' "$sp723seg" | grep -c 'can match on the class attribute: the parent, built again whole' || true)
sp723d=$(fl_rows JS-723-sib-parent CSS-723-sib-parent-ref)
echo "  JS-723-sib-parent: ${sp723r:-no result} (XP723: 17/17 passed); child-list changes styled alone ${sp723p} (11), parents built whole for one ${sp723w} (0), for a class ${sp723c} (2); rows differing from the parse-time build ${sp723d} (0)"
[ -n "$sp723seg" ] && printf '%s\n' "$sp723seg" | grep -o '\[js\] XP723 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$sp723r" = "XP723: 17/17 passed" ] && [ "${sp723p:-0}" -eq 11 ] && [ "${sp723w:-1}" -eq 0 ] && [ "${sp723c:-0}" -eq 2 ] && [ "$sp723d" = 0 ] || fail "the parent a sibling rule names"
# Unit 723b: a change inside an element that is and stays display: none
# rebuilds nothing (11 changes here; 10 before unit 935), and shows once the element does; one
# moved in from where it showed leaves the page. Unit 737 marks the parent
# such an element leaves, so its box goes in place: before, both moves were
# declined and the whole page was built again (9 changes, 2 declines).
hd723seg=$(pgseg JS-723-hidden)
hd723r=$(printf '%s\n' "$hd723seg" | sed -n 's/.*\[js\] \(XH723: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
hd723n=$(printf '%s\n' "$hd723seg" | grep -c 'below a hidden element, nothing to rebuild' || true)
hd723m=$(printf '%s\n' "$hd723seg" | grep -c 'an element moved from where it showed into a hidden one' || true)
hd723d=$(fl_rows JS-723-hidden CSS-723-hidden-ref)
echo "  JS-723-hidden: ${hd723r:-no result} (XH723: 21/21 passed); changes answered with nothing ${hd723n} (11), moves in that were declined ${hd723m} (0); rows differing from the parse-time build ${hd723d} (0)"
[ -n "$hd723seg" ] && printf '%s\n' "$hd723seg" | grep -o '\[js\] XH723 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$hd723r" = "XH723: 21/21 passed" ] && [ "${hd723n:-0}" -eq 11 ] && [ "${hd723m:-1}" -eq 0 ] && [ "$hd723d" = 0 ] || fail "changes inside a hidden element"
# Unit 719: heights of 37 blocks, and where the line after starts, with a <br> at the end of an inline element.
s719r=$(pgseg CSS-719-trailing-br | sed -n 's/.*\[js\] \(BR719: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  CSS-719-trailing-br: ${s719r:-no result} (BR719: 39/39 passed)"
pgseg CSS-719-trailing-br | grep -o '\[js\] BR719 FAIL.*' | head -8 | sed 's/^/  /' || true
[ "$s719r" = "BR719: 39/39 passed" ] || fail "a <br> at the end of an inline element"
# Unit 720: an element's own scroll position, its events, scrollIntoView(); then
# the painted place of a block in a scroller whose content has grown.
s720r=$(pgseg JS-720-element-scroll | sed -n 's/.*\[js\] \(ES720: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
s720p=$(ls "$OUT"/snaps/N-*-JS-720-element-scroll.png 2>/dev/null | head -1)
[ -n "$s720p" ] && s720p=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$s720p" 20,110 20,125 20,135 20,145 | awk '{printf "%s%s,%s,%s", s, $2, $3, $4; s=" "}')
echo "  JS-720-element-scroll: ${s720r:-no result} (ES720: 41/41 passed); [$s720p] (238,238,238 0,170,0 0,170,0 238,238,238)"
pgseg JS-720-element-scroll | grep -o '\[js\] ES720 [0-9]* FAIL.*' | head -8 | sed 's/^/  /' || true
[ "$s720r" = "ES720: 41/41 passed" ] || fail "scrolling elements from scripts"
[ "$s720p" = "238,238,238 0,170,0 0,170,0 238,238,238" ] || fail "a scroller's painted place when its content grows"
# Unit 721: where 12 sticky boxes are in 6 scroll states, their offsetTop, their
# neighbours in flex and grid rows; what is painted in and over them; the clip
# of boxes with a z-index, painted and hit.
s721r=$(pgseg CSS-721-sticky | sed -n 's/.*\[js\] \(ST721: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
s721h=$(pgseg CSS-721-clip | sed -n 's/.*\[js\] \(CL721 hits passed\).*/\1/p' | tail -1)
s721px() { python3 "$ROOT/tools/vita-sim/png-pixel.py" "$1" $2 | awk '{printf "%s%s,%s,%s", s, $2, $3, $4; s=" "}'; }
s721a=$(ls "$OUT"/snaps/N-*-CSS-721-sticky.png 2>/dev/null | head -1)
s721b=$(ls "$OUT"/snaps/N-*-CSS-721-clip.png 2>/dev/null | head -1)
[ -n "$s721a" ] && s721a=$(s721px "$s721a" "12,59 32,59 52,59 90,59")
[ -n "$s721b" ] && s721b=$(s721px "$s721b" "30,30 80,30 320,30 400,70 440,70 640,30 690,30 750,30 800,30 20,195 860,135 860,160")
echo "  CSS-721-sticky: ${s721r:-no result} (ST721: 108/108 passed); in it [$s721a]"
echo "  CSS-721-clip: ${s721h:-no result} (CL721 hits passed); [$s721b]"
{ pgseg CSS-721-sticky; pgseg CSS-721-clip; } | grep -o '\[js\] \(ST721\|CL721\) FAIL.*' | head -8 | sed 's/^/  /' || true
[ "$s721r$s721h" = "ST721: 108/108 passedCL721 hits passed" ] || fail "position: sticky"
[ "$s721a" = "255,0,0 0,0,255 255,0,255 0,170,0" ] || fail "what is painted in a sticky box"
[ "$s721b" = "255,0,0 255,255,255 255,0,0 255,0,0 255,255,255 255,0,0 255,255,255 255,0,0 255,255,255 0,0,255 0,0,255 238,238,0" ] || fail "clipping of boxes with a z-index"
# Unit 728: quit while a picture and a script hang half way through. Both
# downloads are ended before the fetchers close (before: the script was not, and
# about 1 quit in 17 ended in an assertion).
q728="$OUT/quit-728"
side_wait quit728
q728rc=$(cat "$q728/rc" 2>/dev/null || echo 99)
q728s=$(grep -c 'GET /slow' "$q728/server.log" || true)
q728a=$(grep -ach 'active users at quit' "$q728/ux0:data/VitaBrowser/netsurf.log" || true)
echo "  quit while downloading: exit $q728rc, $q728s downloads open, ${q728a:-?} fetchers left with one (0, 2, 0)"
[ "$q728rc/$q728s/$q728a" = 0/2/0 ] || fail "downloads not ended when the program closes"
# Unit 726: the height of 156 lines and the place of every box on them, as in Chromium; the same without a doctype; pictures without a source.
s726b=$(pgseg CSS-726-line-box | sed -n 's/.*\[js\] \(LB726: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  CSS-726-line-box: ${s726b:-no result} (LB726: 156/156 passed)"
pgseg CSS-726-line-box | grep -o '\[js\] LB726 .*FAIL.*' | head -8 | sed 's/^/  /' || true
[ "$s726b" = "LB726: 156/156 passed" ] || fail "line boxes: CSS-726-line-box"
s726q=$(pgseg CSS-726-line-box-quirks | sed -n 's/.*\[js\] \(LQ726: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  CSS-726-line-box-quirks: ${s726q:-no result} (LQ726: 156/156 passed)"
pgseg CSS-726-line-box-quirks | grep -o '\[js\] LQ726 .*FAIL.*' | head -8 | sed 's/^/  /' || true
[ "$s726q" = "LQ726: 156/156 passed" ] || fail "line boxes: CSS-726-line-box-quirks"
s726s=$(pgseg CSS-726-img-no-src | sed -n 's/.*\[js\] \(IS726: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  CSS-726-img-no-src: ${s726s:-no result} (IS726: 40/40 passed)"
pgseg CSS-726-img-no-src | grep -o '\[js\] IS726 .*FAIL.*' | head -8 | sed 's/^/  /' || true
[ "$s726s" = "IS726: 40/40 passed" ] || fail "line boxes: CSS-726-img-no-src"
# Unit 727: declarations browsers apply and this engine dropped whole --
# text-decoration shorthands and line, colour functions, grid, aspect-ratio,
# background, box-shadow, borders and friends, read back through the style.
s727=$(pgseg CSS-727-drops | sed -n 's/.*\[js\] \(DR727: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  CSS-727-drops: ${s727:-no result} (DR727: 88/88 passed)"
pgseg CSS-727-drops | grep -o '\[js\] DR727 .*FAIL.*' | head -8 | sed 's/^/  /' || true
[ "$s727" = "DR727: 88/88 passed" ] || fail "dropped declarations: CSS-727-drops"
# Unit 730: form controls as Chromium has them: 49 rows of controls in lines,
# flex rows, grids and tables, their places and sizes; :enabled and :disabled,
# the type property, colours and box-sizing; pixels of how they are painted
# (ticked box, radio button, green box, disabled tick, colour well, disabled
# field, file button, drop-down, border-shades of a yellow field and button).
s730a=$(pgseg FORM-730-size | sed -n 's/.*\[js\] \(FS730: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
s730b=$(pgseg FORM-730-state | sed -n 's/.*\[js\] \(FD730: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
s730c=$(ls "$OUT"/snaps/N-*-FORM-730-look.png 2>/dev/null | head -1)
[ -n "$s730c" ] && s730c=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$s730c" 40,144 69,147 393,131 340,144 15,265 296,144 428,144 320,72 183,32 144,32 | awk '{printf "%s%s,%s,%s", s, $2, $3, $4; s=" "}')
echo "  FORM-730-size: ${s730a:-no result} (FS730: 49/49 passed)"
echo "  FORM-730-state: ${s730b:-no result} (FD730: 35/35 passed)"
echo "  FORM-730-look: [$s730c]"
{ pgseg FORM-730-size; pgseg FORM-730-state; } | grep -o '\[js\] \(FS730\|FD730\) .*FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$s730a$s730b" = "FS730: 49/49 passedFD730: 35/35 passed" ] || fail "form controls: size, place or state"
[ "$s730c" = "0,117,255 0,117,255 0,128,0 208,208,208 255,0,0 250,250,250 239,239,239 255,255,255 255,204,0 255,204,0" ] || fail "form controls: look"
# Unit 734: lines and tags, measured against Chromium: no empty line after
# something wider than its line, no line end inside a word because a tag starts
# or ends there, one space however many tags it goes through.
s734a=$(pgseg CSS-733-overfull-line | sed -n 's/.*\[js\] \(OL733: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
s734b=$(pgseg CSS-734-words | sed -n 's/.*\[js\] \(WT734: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
s734c=$(pgseg CSS-736-spaces | sed -n 's/.*\[js\] \(SP736: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  CSS-733-overfull-line: ${s734a:-no result} (OL733: 43/43 passed)"
echo "  CSS-734-words: ${s734b:-no result} (WT734: 44/44 passed)"
echo "  CSS-736-spaces: ${s734c:-no result} (SP736: 49/49 passed)"
{ pgseg CSS-733-overfull-line; pgseg CSS-734-words; pgseg CSS-736-spaces; } | grep -o '\[js\] \(OL733\|WT734\|SP736\) .*FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$s734a$s734b$s734c" = "OL733: 43/43 passedWT734: 44/44 passedSP736: 49/49 passed" ] || fail "lines, words and spaces across tags"
# Unit 738: 0 is a thickness, any other number without a unit is not, and rem
# is 16px (727 left these without a row).
td738=$(pgseg CSS-738-thickness | sed -n 's/.*\[js\] \(TD738: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  CSS-738-thickness: ${td738:-no result} (TD738: 9/9 passed)"
pgseg CSS-738-thickness | grep -o '\[js\] TD738 .*FAIL.*' | head -8 | sed 's/^/  /' || true
[ "$td738" = "TD738: 9/9 passed" ] || fail "text-decoration-thickness: 0, rem"
# Five parts of unit 727 show in no row of CSS-727-drops, only in what it
# paints: outline: auto (520,49), a background-size in em (662,70), the
# -webkit- name of it (720,70), -webkit-focus-ring-color (920,49) and
# fill: transparent (770,70; 750,70 is the red half beside it).
s738=$(ls "$OUT"/snaps/N-*-CSS-727-drops.png 2>/dev/null | head -1)
s738px=
[ -n "$s738" ] && s738px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$s738" 520,49 662,70 720,70 920,49 750,70 770,70 | awk '{printf "%s,%s,%s ", $2, $3, $4}')
echo "  CSS-727-drops painted: ${s738px:-none} (255,0,0 0,255,0 255,255,255 16,16,16 255,0,0 255,255,255)"
[ "$s738px" = "255,0,0 0,255,0 255,255,255 16,16,16 255,0,0 255,255,255 " ] || fail "dropped declarations: what CSS-727-drops paints"
# Unit 741: em and % in a calculated font size are of the parent's (they were
# of the element's own: endless recursion, the browser crashed).
s741=$(pgseg CSS-741-calc-font-size | sed -n 's/.*\[js\] \(CF741: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  CSS-741-calc-font-size: ${s741:-no result} (CF741: 66/66 passed)"
[ "$s741" = "CF741: 66/66 passed" ] || fail "em in a calculated font size"
# Unit 740: text whose only family is monospace has browsers' smaller size
# (13px for 16px), unless the size comes from a length; <font face>.
s740=$(pgseg CSS-740-monospace | sed -n 's/.*\[js\] \(MS740: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  CSS-740-monospace: ${s740:-no result} (MS740: 98/98 passed)"
pgseg CSS-740-monospace | grep -o '\[js\] MS740 .*FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$s740" = "MS740: 98/98 passed" ] || fail "the size of monospace text"
# Unit 744: rules ahead of a sheet's first @layer, and sheets without one. (The
# parser's layer was uninitialised: 34/40 with MALLOC_PERTURB_=254, which a run
# without it does not show.)
s744=$(pgseg CSS-744-layer-first | sed -n 's/.*\[js\] \(LF744: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  CSS-744-layer-first: ${s744:-no result} (LF744: 40/40 passed)"
[ "$s744" = "LF744: 40/40 passed" ] || fail "rules ahead of the first cascade layer"
# Unit 745: 60 <style> elements are loaded without a frame's wait for each
# (2 s before); 1 s leaves room for a busy machine.
s745=$(pgseg CSS-744-layer-first | sed -n 's/.*phases load: .* idle \([0-9]*\), .*CSS-744-layer-first.*/\1/p' | tail -1)
echo "  CSS-744-layer-first: waited ${s745:-no result} ms while loading 60 style elements (1000 or less)"
[ -n "$s745" ] && [ "$s745" -le 1000 ] || fail "waiting between the steps of a load"

# Unit 742: values made with calc() / min() / max() / clamp() / round() that
# were dropped or resolved to nothing. Rows are rectangles; what only shows
# in paint is read from the frame: transforms (85,46 119,68 357,69 387,128),
# background-position (605,58 703,78 752,35), a radius in em (867,66),
# z-index (35,128) and a background-size in em (227,110).
c742=$(pgseg CSS-742-calc | sed -n 's/.*\[js\] \(C742: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  CSS-742-calc: ${c742:-no result} (C742: 80/80 passed)"
pgseg CSS-742-calc | grep -o '\[js\] C742 .*FAIL.*' | head -8 | sed 's/^/  /' || true
[ "$c742" = "C742: 80/80 passed" ] || fail "calculated values in layout"
s742=$(ls "$OUT"/snaps/N-*-CSS-742-calc.png 2>/dev/null | head -1)
s742px=
[ -n "$s742" ] && s742px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$s742" 85,46 119,68 357,69 605,58 703,78 752,35 867,66 35,128 227,110 387,128 | awk '{printf "%s,%s,%s ", $2, $3, $4}')
echo "  CSS-742-calc painted: ${s742px:-none}"
[ "$s742px" = "0,0,255 0,0,255 0,0,255 255,0,0 255,0,0 255,0,0 238,238,238 0,0,255 255,0,0 0,0,255 " ] || fail "calculated values: what CSS-742-calc paints"
# A division by zero in calc() ended the browser (unit 742): it is infinity.
d742=$(pgseg CSS-742-divide | sed -n 's/.*\[js\] \(D742: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  CSS-742-divide: ${d742:-no result} (D742: 8/8 passed)"
[ "$d742" = "D742: 8/8 passed" ] || fail "calc() with a division by zero"
# Unit 737a: a block turned into a float (or inline) in one batch with an
# earlier change that asks for a layout: the float's empty box stayed in the
# tree and the layout aborted the browser (rte.ie). No page may leave such a
# box to the layout's safe path (its line in the log).
fr737seg=$(pgseg JS-737-float-restyle)
fr737r=$(printf '%s\n' "$fr737seg" | sed -n 's/.*\[js\] \(XF737: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
fr737g=$(printf '%s\n' "$fr737seg" | grep -c 'is no longer a block-level box here, full reconvert' || true)
fr737e=$(printf '%s\n' "$fr737seg" | grep -c 'a float box with no content' || true)
fr737d=$(fl_rows JS-737-float-restyle CSS-737-float-restyle-ref)
echo "  JS-737-float-restyle: ${fr737r:-no result} (XF737: 9/9 passed); restyles given up on ${fr737g} (at least 1), empty floats laid out ${fr737e} (0); rows differing from the parse-time build ${fr737d} (0)"
[ -n "$fr737seg" ] && printf '%s\n' "$fr737seg" | grep -o '\[js\] XF737 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$fr737r" = "XF737: 9/9 passed" ] && [ "${fr737g:-0}" -ge 1 ] && [ "${fr737e:-1}" -eq 0 ] && [ "$fr737d" = 0 ] || fail "a block restyled into a float"
# Unit 737b: appendChild() and insertBefore() of a node that is on the page
# mark the parent it leaves: it showed in both places (12 of 22 before). The
# first rows of the page are a frame whose move is made from the page.
# Over http: a file: page cannot reach its frame's document.
mv737seg=$(pgseg NET-js-737-moves)
mv737r=$(printf '%s\n' "$mv737seg" | sed -n 's/.*\[js\] \(XM737: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
mv737d=$(fl_rows NET-js-737-moves NET-css-737-moves-ref)
echo "  JS-737-moves: ${mv737r:-no result} (XM737: 22/22 passed); rows differing from the parse-time build ${mv737d} (0)"
[ -n "$mv737seg" ] && printf '%s\n' "$mv737seg" | grep -o '\[js\] XM737 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$mv737r" = "XM737: 22/22 passed" ] && [ "$mv737d" = 0 ] || fail "an element moved on the page"
# Unit 732: getComputedStyle answers from the style, in Chromium's words: 361
# values of 57 elements; then the object itself (live, read-only, "" outside
# the document, pseudo-elements, what libraries read). Before 732: 160 and 8.
for gcs in CSS-732-computed-style:361 JS-732-computed-object:45; do
	gcsp=${gcs%%:*}; gcsn=${gcs##*:}
	gcsr=$(pgseg "$gcsp" | sed -n 's/.*\[js\] \(XX732: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
	echo "  $gcsp: ${gcsr:-no result} (XX732: $gcsn/$gcsn passed)"
	pgseg "$gcsp" | grep -o '\[js\] XX732 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
	[ "$gcsr" = "XX732: $gcsn/$gcsn passed" ] || fail "getComputedStyle ($gcsp)"
done
# Unit 731: named access on the window: `menu` is <div id=menu>, a frame's name
# its window, two of a name a collection; what window has goes first, and an
# undeclared name throws. Chromium 208/208; before 731: 70. A global a script
# makes with window.x = is not a name it asked for (no WANTLOW line).
wnr=$(pgseg JS-731-window-names | sed -n 's/.*\[js\] \(NA731: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-731-window-names: ${wnr:-no result} (NA731: 208/208 passed)"
pgseg JS-731-window-names | grep -o '\[js\] NA731 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$wnr" = "NA731: 208/208 passed" ] || fail "window names (JS-731-window-names)"
wnl=$(pgseg JS-731-window-names | grep -c 'LIFE WANTLOW newglobal2 ' || true)
[ "$wnl" = 0 ] || fail "window names: an assignment is logged as a missing name"
# el.style.borderTopWidth and its like (four sides, four corners) are names of
# the style object, and CSS.supports knows the sides. Before: 13 of 38.
sbn=$(pgseg JS-style-border-names | sed -n 's/.*\[js\] \(BN731: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-style-border-names: ${sbn:-no result} (BN731: 38/38 passed)"
pgseg JS-style-border-names | grep -o '\[js\] BN731 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$sbn" = "BN731: 38/38 passed" ] || fail "border names of the style object"
# Unit 747: absolutely positioned boxes without left/right or top/bottom:
# rtl, justify-content, align-items, grids; the height of an empty grid.
s747=$(pgseg CSS-747-static-position | sed -n 's/.*gw title: \(SP747 [0-9]*\/[0-9]*\).*/\1/p' | tail -1)
echo "  CSS-747-static-position: ${s747:-no result} (SP747 348/348)"
pgseg CSS-747-static-position | grep -o '\[js\] SP747 row.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$s747" = "SP747 348/348" ] || fail "static position of absolutely positioned boxes"
# Unit 749: where flex containers put their items: free space of either sign,
# reversed directions, rtl, wrap-reverse, auto margins across, column items.
s749=$(pgseg CSS-749-flex-place | sed -n 's/.*gw title: \(FP749 [0-9]*\/[0-9]*\).*/\1/p' | tail -1)
echo "  CSS-749-flex-place: ${s749:-no result} (FP749 358/358)"
pgseg CSS-749-flex-place | grep -o '\[js\] FP749 row.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$s749" = "FP749 358/358" ] || fail "places of flex items"
# Units 724 and 725: the parser builds the tree a current browser builds.
# Every row is markup and the tree Chromium 151 makes of it: a page parsed
# from the network (PM724, with some script checks), innerHTML in 64 kinds of
# element (PT724), every element name in the same 18 places (PE724) and whole
# documents through DOMParser (PD724). NM725 is a page with "<https://...>" in
# its text: before, an error page. Before both units: PM724 19/53, PT724
# 371/502, PE724 0/139, PD724 46/1312.
for p724 in "HTML-724-page PM724 53" "HTML-724-fragment PT724 502" \
	"HTML-724-elements PE724 139" "HTML-724-document PD724 1312" \
	"HTML-725-name NM725 4"; do
	set -- $p724
	seg724=$(pgseg "$1")
	r724=$(printf '%s\n' "$seg724" | sed -n "s/.*\[js\] \($2: [0-9]*\/[0-9]* passed\).*/\1/p" | tail -1)
	echo "  $1: ${r724:-no result} ($2: $3/$3 passed)"
	[ -n "$seg724" ] && printf '%s\n' "$seg724" | grep -o "\[js\] $2 [0-9]* FAIL.*" | head -20 | cut -c1-300 | sed 's/^/  /'
	[ "$r724" = "$2: $3/$3 passed" ] || fail "parsed tree ($1)"
done
# Unit 750: grids: placement, track sizes, alignment, rtl, and grids of 300 and
# 3000 items (more than 256 ended the browser).
s750=$(pgseg CSS-750-grid | sed -n 's/.*gw title: \(GR750 [0-9]*\/[0-9]*\).*/\1/p' | tail -1)
echo "  CSS-750-grid: ${s750:-no result} (GR750 517/517)"
pgseg CSS-750-grid | grep -o '\[js\] GR750 row.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$s750" = "GR750 517/517" ] || fail "grid layout"
# Unit 743: document.write goes into the parser where the script stands
# (Chromium 67/67; before 6), and writes after the parse stay at the end of
# <body> (our own behaviour: browsers blank the page).
for dw in JS-743-write:PT743:67 JS-743-late:PT743L:6; do
	dwp=${dw%%:*}; dwn=${dw##*:}; dwt=${dw#*:}; dwt=${dwt%%:*}
	dwr=$(pgseg "$dwp" | sed -n "s/.*\($dwt: [0-9]*\/[0-9]* passed\).*/\1/p" | tail -1)
	echo "  $dwp: ${dwr:-no result} ($dwt: $dwn/$dwn passed)"
	pgseg "$dwp" | grep -o "\[js\] $dwt.*FAIL.*" | head -8 | cut -c1-300 | sed 's/^/  /' || true
	[ "$dwr" = "$dwt: $dwn/$dwn passed" ] || fail "document.write ($dwp)"
done
# Unit 757: a script that a script inserts can change the document, runs once and
# is document.currentScript while it runs (Chromium 145/145).
r757=$(pgseg JS-757-inserted-script | sed -n 's/.*\(IS757: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-757-inserted-script: ${r757:-no result} (IS757: 145/145 passed)"
pgseg JS-757-inserted-script | grep -o '\[js\] IS757 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r757" = "IS757: 145/145 passed" ] || fail "inserted scripts (JS-757-inserted-script)"
# Unit 758: microtasks run when a script, timer or listener ends, what nobody
# catches reaches window.onerror, setTimeout takes text (Chromium 28/28).
r758=$(pgseg JS-758-microtasks | sed -n 's/.*\(MT758: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-758-microtasks: ${r758:-no result} (MT758: 28/28 passed)"
pgseg JS-758-microtasks | grep -o '\[js\] MT758 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r758" = "MT758: 28/28 passed" ] || fail "microtasks and uncaught errors (JS-758-microtasks)"
# Unit 759: classList, relList, sandbox and output.htmlFor are DOMTokenLists
# (Chromium 83/83).
r759=$(pgseg JS-759-token-list | sed -n 's/.*\(TL759: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-759-token-list: ${r759:-no result} (TL759: 83/83 passed)"
pgseg JS-759-token-list | grep -o '\[js\] TL759 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r759" = "TL759: 83/83 passed" ] || fail "DOMTokenList (JS-759-token-list)"
# Unit 760: sizes while DOMContentLoaded's listeners run, also after changes made
# there, and the page's own size at any time (Chromium 36/36 and 9/9).
r760=$(pgseg JS-760-first-measure | sed -n 's/.*\(FM760: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
q760=$(pgseg JS-760-quirks | sed -n 's/.*\(FQ760: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-760-first-measure: ${r760:-no result} (FM760: 36/36 passed)"
echo "  JS-760-quirks: ${q760:-no result} (FQ760: 9/9 passed)"
{ pgseg JS-760-first-measure; pgseg JS-760-quirks; } | grep -o '\[js\] F[MQ]760 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r760" = "FM760: 36/36 passed" ] && [ "$q760" = "FQ760: 9/9 passed" ] || fail "first measurements (JS-760-first-measure, JS-760-quirks)"
# Unit 761: getClientRects() has a rect for each line of a wrapped inline and none
# for what is not displayed (Chromium 36/36).
r761=$(pgseg JS-761-client-rects | sed -n 's/.*\(CR761: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-761-client-rects: ${r761:-no result} (CR761: 36/36 passed)"
pgseg JS-761-client-rects | grep -o '\[js\] CR761 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r761" = "CR761: 36/36 passed" ] || fail "client rects (JS-761-client-rects)"
# Unit 762: <iframe srcdoc>, parsed and made by a script: base URL, origin, sandbox,
# and no page can make up the address such a frame loads (Chromium 19/19).
r762=$(pgseg JS-762-srcdoc | sed -n 's/.*\(SD762: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-762-srcdoc: ${r762:-no result} (SD762: 19/19 passed)"
pgseg JS-762-srcdoc | grep -o '\[js\] SD762 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r762" = "SD762: 19/19 passed" ] || fail "iframe srcdoc (JS-762-srcdoc)"
# Unit 763: a frame that has loaded goes elsewhere (src, srcdoc, contentWindow.location);
# window[i], event.source and what a frame window says (Chromium 43/43). Over http: a
# file has no origin, so no access to its frames.
r763=$(pgseg NET-frame-go | sed -n 's/.*\(FG763: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  NET-frame-go: ${r763:-no result} (FG763: 43/43 passed)"
pgseg NET-frame-go | grep -o '\[js\] FG763 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r763" = "FG763: 43/43 passed" ] || fail "frame navigation and windows (NET-frame-go)"
# Unit 764: an iframe that a script made, with a src of this origin, loads its page
# (Chromium 14/14). Over http: a file has no origin.
r764=$(pgseg NET-made-frames | sed -n 's/.*\(MF764: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  NET-made-frames: ${r764:-no result} (MF764: 14/14 passed)"
pgseg NET-made-frames | grep -o '\[js\] MF764 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r764" = "MF764: 14/14 passed" ] || fail "frames made by scripts (NET-made-frames)"
# Unit 765: the documents of DOMParser, createHTMLDocument, createDocument and
# cloneNode are Documents; isEqualNode() (Chromium 40/40).
r765=$(pgseg JS-765-made-documents | sed -n 's/.*\(MD765: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-765-made-documents: ${r765:-no result} (MD765: 40/40 passed)"
pgseg JS-765-made-documents | grep -o '\[js\] MD765 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r765" = "MD765: 40/40 passed" ] || fail "documents made by scripts (JS-765-made-documents)"
# Unit 766: XML documents: DOMParser, XMLHttpRequest.responseXML, XMLSerializer,
# selectors and names (Chromium 47/47).
r766=$(pgseg JS-766-xml | sed -n 's/.*\(XM766: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-766-xml: ${r766:-no result} (XM766: 47/47 passed)"
pgseg JS-766-xml | grep -o '\[js\] XM766 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r766" = "XM766: 47/47 passed" ] || fail "XML documents (JS-766-xml)"
# Unit 767: a new or edited <style>, CSSOM edits and adoptedStyleSheets count
# for what the same script measures next (Chromium 41/41).
r767=$(pgseg JS-767-sheets-now | sed -n 's/.*\(SH767: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-767-sheets-now: ${r767:-no result} (SH767: 41/41 passed)"
pgseg JS-767-sheets-now | grep -o '\[js\] SH767 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r767" = "SH767: 41/41 passed" ] || fail "sheets a script puts in (JS-767-sheets-now)"
# Unit 768: <link> and <style> as scripts use them: load and error events, media,
# disabled, rel and href changed later, preload that becomes a sheet (Chromium 42/42).
r768=$(pgseg JS-768-links | sed -n 's/.*\(LK768: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-768-links: ${r768:-no result} (LK768: 42/42 passed)"
pgseg JS-768-links | grep -o '\[js\] LK768 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r768" = "LK768: 42/42 passed" ] || fail "links and sheets as scripts use them (JS-768-links)"
# Unit 769: the style sheets of shadow trees: :host, ::slotted(), ::part(), <link>,
# adoptedStyleSheets, changes of them (Chromium 65/65).
r769=$(pgseg JS-769-shadow-styles | sed -n 's/.*\(SS769: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-769-shadow-styles: ${r769:-no result} (SS769: 65/65 passed)"
pgseg JS-769-shadow-styles | grep -o '\[js\] SS769 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r769" = "SS769: 65/65 passed" ] || fail "the sheets of shadow trees (JS-769-shadow-styles)"
# Unit 770: custom properties after the tree of boxes was built again many times
# (each tree gives them back; Chromium 6/6).
r770=$(pgseg JS-770-env-release | sed -n 's/.*\(EV770: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-770-env-release: ${r770:-no result} (EV770: 6/6 passed)"
pgseg JS-770-env-release | grep -o '\[js\] EV770 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r770" = "EV770: 6/6 passed" ] || fail "custom properties after rebuilds (JS-770-env-release)"
# Unit 771: deferred scripts, modules and timers measure before DOMContentLoaded, and
# what they changed is in the page (Chromium 38/38 and 7/7).
r771=$(pgseg JS-771-early-measure | sed -n 's/.*\(EM771: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-771-early-measure: ${r771:-no result} (EM771: 38/38 passed)"
pgseg JS-771-early-measure | grep -o '\[js\] EM771 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r771" = "EM771: 38/38 passed" ] || fail "sizes before DOMContentLoaded (JS-771-early-measure)"
r771=$(pgseg JS-771-timer-measure | sed -n 's/.*\(TM771: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-771-timer-measure: ${r771:-no result} (TM771: 7/7 passed)"
pgseg JS-771-timer-measure | grep -o '\[js\] TM771 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r771" = "TM771: 7/7 passed" ] || fail "sizes in a timer before DOMContentLoaded (JS-771-timer-measure)"
# Unit 772: controls without a form hidden and shown 20 times: their values, sizes and
# clicks are right after it (Chromium 13/13).
r772=$(pgseg JS-772-lone-controls | sed -n 's/.*\(LC772: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-772-lone-controls: ${r772:-no result} (LC772: 13/13 passed)"
pgseg JS-772-lone-controls | grep -o '\[js\] LC772 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r772" = "LC772: 13/13 passed" ] || fail "controls without a form (JS-772-lone-controls)"
# Unit 773: the height of <body> and <html> on a short page, with blocks put in and taken
# out, in standards and in quirks mode (Chromium 42/42 on both).
r773=$(pgseg JS-773-body-height | sed -n 's/.*\(BH773: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-773-body-height: ${r773:-no result} (BH773: 42/42 passed)"
pgseg JS-773-body-height | grep -o '\[js\] BH773 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r773" = "BH773: 42/42 passed" ] || fail "height of a short page's body (JS-773-body-height)"
r773=$(pgseg JS-773-body-height-quirks | sed -n 's/.*\(BQ773: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-773-body-height-quirks: ${r773:-no result} (BQ773: 42/42 passed)"
pgseg JS-773-body-height-quirks | grep -o '\[js\] BQ773 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r773" = "BQ773: 42/42 passed" ] || fail "height of a short page's body in quirks mode (JS-773-body-height-quirks)"
# Unit 774: scripts in the body measure what is parsed so far (Chromium 24/24 and 6/6).
r774=$(pgseg JS-774-parse-measure | sed -n 's/.*\(PM774: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-774-parse-measure: ${r774:-no result} (PM774: 24/24 passed)"
pgseg JS-774-parse-measure | grep -o '\[js\] PM774 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r774" = "PM774: 24/24 passed" ] || fail "measurements while the page is being parsed (JS-774-parse-measure)"
r774=$(pgseg JS-774-parse-quirks | sed -n 's/.*\(PQ774: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-774-parse-quirks: ${r774:-no result} (PQ774: 6/6 passed)"
pgseg JS-774-parse-quirks | grep -o '\[js\] PQ774 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r774" = "PQ774: 6/6 passed" ] || fail "measurements in the parse in quirks mode (JS-774-parse-quirks)"
# Unit 775: a <meta charset> after a script that had to be loaded; the page never loaded
# (Chromium 9/9 and 4/4).
r775=$(pgseg JS-775-late-charset | sed -n 's/.*\(LC775: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-775-late-charset: ${r775:-no result} (LC775: 9/9 passed)"
pgseg JS-775-late-charset | grep -o '\[js\] LC775 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r775" = "LC775: 9/9 passed" ] || fail "an encoding told after a script (JS-775-late-charset)"
r775=$(pgseg JS-775-late-utf8 | sed -n 's/.*\(LU775: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-775-late-utf8: ${r775:-no result} (LU775: 4/4 passed)"
pgseg JS-775-late-utf8 | grep -o '\[js\] LU775 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r775" = "LU775: 4/4 passed" ] || fail "UTF-8 told late (JS-775-late-utf8)"
# Unit 776: a table cell keeps its height when it has been painted (Chromium 21/21).
r776=$(pgseg JS-776-cell-height | sed -n 's/.*\(CH776: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-776-cell-height: ${r776:-no result} (CH776: 21/21 passed)"
pgseg JS-776-cell-height | grep -o '\[js\] CH776 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r776" = "CH776: 21/21 passed" ] || fail "heights of table cells once painted (JS-776-cell-height)"
# Unit 777: a script that measures waits for the sheets before it (served slowly; Chromium 8/8 and 1/1).
r777=$(pgseg NET-sheet-wait | sed -n 's/.*\(SW777: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  NET-sheet-wait: ${r777:-no result} (SW777: 8/8 passed)"
pgseg NET-sheet-wait | grep -o '\[js\] SW777 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r777" = "SW777: 8/8 passed" ] || fail "measurements with sheets on their way (NET-sheet-wait)"
r777=$(pgseg NET-late-charset-parts | sed -n 's/.*\(PC777: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  NET-late-charset-parts: ${r777:-no result} (PC777: 1/1 passed)"
pgseg NET-late-charset-parts | grep -o '\[js\] PC777 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r777" = "PC777: 1/1 passed" ] || fail "an encoding told late in a page that comes in parts (NET-late-charset-parts)"
# Unit 778: grid areas and lines by name, looked up in the item's own grid (Chromium 21/21).
r778=$(pgseg JS-778-grid-names | sed -n 's/.*\(GN778: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-778-grid-names: ${r778:-no result} (GN778: 21/21 passed)"
pgseg JS-778-grid-names | grep -o '\[js\] GN778 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r778" = "GN778: 21/21 passed" ] || fail "grid areas and lines by name (JS-778-grid-names)"
# Unit 779: lists of tracks of every kind, grid-template and grid (Chromium 49/49).
r779=$(pgseg JS-779-grid-tracks | sed -n 's/.*\(GT779: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-779-grid-tracks: ${r779:-no result} (GT779: 49/49 passed)"
pgseg JS-779-grid-tracks | grep -o '\[js\] GT779 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r779" = "GT779: 49/49 passed" ] || fail "lists of grid tracks (JS-779-grid-tracks)"
# Unit 780: element.style and a rule's style: values checked and in one form, longhands and
# shorthands from each other, items, el.style = text, rules changed in the parse (Chromium 976/976).
r780=$(pgseg JS-780-style-object | sed -n 's/.*\(SO780: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-780-style-object: ${r780:-no result} (SO780: 976/976 passed)"
pgseg JS-780-style-object | grep -o '\[js\] SO780 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r780" = "SO780: 976/976 passed" ] || fail "the style object (JS-780-style-object)"
# Unit 781: gradients and backgrounds of several layers: what getComputedStyle() says of them, and
# points of the picture against Chromium's (tools/vita-sim/samples-781.txt, each colour within 10).
r781=$(pgseg CSS-781-gradients | sed -n 's/.*\(BG781: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  CSS-781-gradients: ${r781:-no result} (BG781: 449/449 passed)"
pgseg CSS-781-gradients | grep -o '\[js\] BG781 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r781" = "BG781: 449/449 passed" ] || fail "backgrounds with layers (CSS-781-gradients)"
s781=$(ls "$OUT"/snaps/N-*-CSS-781-gradients.png 2>/dev/null | head -1)
p781=
if [ -n "$s781" ]; then
	p781=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$s781" $(cut -d' ' -f1 "$ROOT/tools/vita-sim/samples-781.txt") | \
		paste -d' ' - "$ROOT/tools/vita-sim/samples-781.txt" | \
		awk '{ bad = 0; for (i = 2; i <= 4; i++) { d = $i - $(i + 4); if (d > 10 || d < -10) bad = 1 }
			if (bad) printf " %s=%s,%s,%s", $1, $2, $3, $4; else n++ } END { printf "|%d of %d", n, NR }')
fi
echo "  CSS-781-gradients points: ${p781##*|}${p781%%|*} (517 of 517)"
[ "$p781" = "|517 of 517" ] || fail "gradients drawn (CSS-781-gradients)"
# Unit 782: blurred shadows: points of the picture against Chromium's (tools/vita-sim/samples-782.txt,
# each colour within 10); elementFromPoint() does not give away references (it crashed the page
# after, so a page has to come after JS-782-hit-once).
s782=$(ls "$OUT"/snaps/N-*-CSS-782-shadows.png 2>/dev/null | head -1)
p782=
if [ -n "$s782" ]; then
	p782=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$s782" $(cut -d' ' -f1 "$ROOT/tools/vita-sim/samples-782.txt") | \
		paste -d' ' - "$ROOT/tools/vita-sim/samples-782.txt" | \
		awk '{ bad = 0; for (i = 2; i <= 4; i++) { d = $i - $(i + 4); if (d > 10 || d < -10) bad = 1 }
			if (bad) printf " %s=%s,%s,%s", $1, $2, $3, $4; else n++ } END { printf "|%d of %d", n, NR }')
fi
echo "  CSS-782-shadows points: ${p782##*|}${p782%%|*} (692 of 692)"
[ "$p782" = "|692 of 692" ] || fail "blurred shadows drawn (CSS-782-shadows)"
for t in "JS-782-hit-refs HR782 12/12" "JS-782-hit-once HO782 1/1"; do
	set -- $t
	r782=$(pgseg $1 | sed -n "s/.*\($2: [0-9]*\/[0-9]* passed\).*/\1/p" | tail -1)
	echo "  $1: ${r782:-no result} ($2: $3 passed)"
	[ "$r782" = "$2: $3 passed" ] || fail "elementFromPoint and its nodes ($1)"
done
# Unit 783: transforms: matrices, rectangles, offsets, hits and scroll sizes as Chromium's, before
# and after a script changes them; points of the picture (tools/vita-sim/samples-783.txt, within 10).
r783=$(pgseg JS-783-transforms | sed -n 's/.*\(TR783: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-783-transforms: ${r783:-no result} (TR783: 127/127 passed)"
pgseg JS-783-transforms | grep -o '\[js\] TR783 FAIL.*' | head -8 | cut -c1-200 | sed 's/^/  /' || true
[ "$r783" = "TR783: 127/127 passed" ] || fail "transforms (JS-783-transforms)"
s783=$(ls "$OUT"/snaps/N-*-CSS-783-move.png 2>/dev/null | head -1)
p783=
if [ -n "$s783" ]; then
	p783=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$s783" $(cut -d' ' -f1 "$ROOT/tools/vita-sim/samples-783.txt") | \
		paste -d' ' - "$ROOT/tools/vita-sim/samples-783.txt" | \
		awk '{ bad = 0; for (i = 2; i <= 4; i++) { d = $i - $(i + 4); if (d > 10 || d < -10) bad = 1 }
			if (bad) printf " %s=%s,%s,%s", $1, $2, $3, $4; else n++ } END { printf "|%d of %d", n, NR }')
fi
echo "  CSS-783-move points: ${p783##*|}${p783%%|*} (1357 of 1357)"
[ "$p783" = "|1357 of 1357" ] || fail "transforms drawn (CSS-783-move)"
# Unit 784: margins that collapse round absolutely positioned boxes, as Chromium's; a line in such a
# box is as long as the same line elsewhere.
r784=$(pgseg CSS-784-margins | sed -n 's/.*\(MO784: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  CSS-784-margins: ${r784:-no result} (MO784: 56/56 passed)"
pgseg CSS-784-margins | grep -o '\[js\] MO784 FAIL.*' | head -8 | cut -c1-200 | sed 's/^/  /' || true
[ "$r784" = "MO784: 56/56 passed" ] || fail "margins round absolute boxes (CSS-784-margins)"
r784=$(pgseg CSS-784-space | sed -n 's/.*\(SA784: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  CSS-784-space: ${r784:-no result} (SA784: 24/24 passed)"
[ "$r784" = "SA784: 24/24 passed" ] || fail "spaces in absolute boxes (CSS-784-space)"
# Unit 785: borders and outlines: dashes, dots, double lines, round corners with sides that differ,
# inline boxes; points of the picture (tools/vita-sim/samples-785.txt, within 10 of Chromium's).
s785=$(ls "$OUT"/snaps/N-*-CSS-785-borders.png 2>/dev/null | head -1)
p785=
if [ -n "$s785" ]; then
	p785=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$s785" $(cut -d' ' -f1 "$ROOT/tools/vita-sim/samples-785.txt") | \
		paste -d' ' - "$ROOT/tools/vita-sim/samples-785.txt" | \
		awk '{ bad = 0; for (i = 2; i <= 4; i++) { d = $i - $(i + 4); if (d > 10 || d < -10) bad = 1 }
			if (bad) printf " %s=%s,%s,%s", $1, $2, $3, $4; else n++ } END { printf "|%d of %d", n, NR }')
fi
echo "  CSS-785-borders points: ${p785##*|}${p785%%|*} (2729 of 2729)"
[ "$p785" = "|2729 of 2729" ] || fail "border and outline styles (CSS-785-borders)"
# Unit 786: aspect-ratio in blocks, flex, grid, absolutely positioned boxes and pictures; the size of
# videos, canvases and iframes (Chromium's sizes, 126/126).
r786=$(pgseg JS-786-ratio | sed -n 's/.*\(AR786: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-786-ratio: ${r786:-no result} (AR786: 126/126 passed)"
pgseg JS-786-ratio | grep -o '\[js\] AR786 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r786" = "AR786: 126/126 passed" ] || fail "sizes by aspect-ratio (JS-786-ratio)"
# Unit 787: how flex rows share out the space, pictures as wide as a part of their column (Chromium's
# sizes, within 1px).
r787=$(pgseg JS-787-flex | sed -n 's/.*\(FX787: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-787-flex: ${r787:-no result} (FX787: 100/100 passed)"
pgseg JS-787-flex | grep -o '\[js\] FX787 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r787" = "FX787: 100/100 passed" ] || fail "sharing out a flex line (JS-787-flex)"
# Unit 788: margins of the first and last child of a box with a height, min-height or ratio
# (Chromium's places).
r788=$(pgseg JS-788-margins | sed -n 's/.*\(MG788: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-788-margins: ${r788:-no result} (MG788: 130/130 passed)"
pgseg JS-788-margins | grep -o '\[js\] MG788 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r788" = "MG788: 130/130 passed" ] || fail "margins in boxes with a height (JS-788-margins)"
# Unit 789: the properties translate, rotate and scale: getComputedStyle() and places as Chromium's, and
# points of the picture (tools/vita-sim/samples-789.txt, within 10 of Chromium's).
r789=$(pgseg CSS-789-parts | sed -n 's/.*\(TP789: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
s789=$(ls "$OUT"/snaps/N-*-CSS-789-parts.png 2>/dev/null | head -1)
p789=
if [ -n "$s789" ]; then
	p789=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$s789" $(cut -d' ' -f1 "$ROOT/tools/vita-sim/samples-789.txt") | \
		paste -d' ' - "$ROOT/tools/vita-sim/samples-789.txt" | \
		awk '{ bad = 0; for (i = 2; i <= 4; i++) { d = $i - $(i + 4); if (d > 10 || d < -10) bad = 1 }
			if (bad) printf " %s=%s,%s,%s", $1, $2, $3, $4; else n++ } END { printf "|%d of %d", n, NR }')
fi
echo "  CSS-789-parts: ${r789:-no result} (TP789: 71/71 passed); points ${p789##*|}${p789%%|*} (3108 of 3108)"
pgseg CSS-789-parts | grep -o '\[js\] TP789 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r789" = "TP789: 71/71 passed" ] && [ "$p789" = "|3108 of 3108" ] || fail "translate, rotate and scale (CSS-789-parts)"
# Unit 790: who takes a click (document.elementFromPoint()): pointer-events inherited and given back,
# hidden wrappers, inline elements, as Chromium.
r790=$(pgseg JS-790-pointer | sed -n 's/.*\(PE790: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-790-pointer: ${r790:-no result} (PE790: 36/36 passed)"
pgseg JS-790-pointer | grep -o '\[js\] PE790 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r790" = "PE790: 36/36 passed" ] || fail "pointer events (JS-790-pointer)"
# Unit 791: -webkit-line-clamp: sizes and getComputedStyle() as Chromium's; and what is drawn of lines
# that are cut, with "..." after it.
r791=$(pgseg JS-791-clamp | sed -n 's/.*\(LC791: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
p791=$(ls "$R"/*-CSS-791-dots.plot 2>/dev/null | head -1)
t791=
[ -z "$p791" ] || t791=$(sed -n 's/^PLOT TEXT X [-0-9]* Y [-0-9]* STR //p' "$p791" | sed 's/ OPAQUE .*//; s/ *$//' | tr '\n' '|')
w791='A plain line of text|…|Short|A padded line of t|…|With|bold words|…|Ends exactly|her|…|T|…|Spaced letters to|…|Centred line of te|…|Ünïcödé täxt thät|…|Visible overflow has no marker at all|Inter|…|of long|words|Flex item with a|…|x|Half visible text th|…|Cell with a long t|…|Large tex|…|One|Two|…|A line in a box that a script makes wider|'
echo "  JS-791-clamp: ${r791:-no result} (LC791: 50/50 passed); lines drawn: $([ "$t791" = "$w791" ] && echo right || echo "$t791")"
pgseg JS-791-clamp | grep -o '\[js\] LC791 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r791" = "LC791: 50/50 passed" ] && [ "$t791" = "$w791" ] || fail "line clamp and ellipsis (JS-791-clamp, CSS-791-dots)"
# Unit 792: comments in style sheets and style attributes, with names of properties, braces and quotes.
r792=$(pgseg CSS-792-comments | sed -n 's/.*\(CM792: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  CSS-792-comments: ${r792:-no result} (CM792: 35/35 passed)"
pgseg CSS-792-comments | grep -o '\[js\] CM792 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r792" = "CM792: 35/35 passed" ] || fail "comments in style sheets (CSS-792-comments)"
# Unit 793: lines with pictures, inline-blocks and controls where white-space keeps them together.
r793=$(pgseg JS-793-nowrap | sed -n 's/.*\(NW793: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-793-nowrap: ${r793:-no result} (NW793: 116/116 passed)"
pgseg JS-793-nowrap | grep -o '\[js\] NW793 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r793" = "NW793: 116/116 passed" ] || fail "nowrap beside pictures and inline-blocks (JS-793-nowrap)"
# Unit 794: margins at the bottom of boxes; box-sizing, negative margins and the spare width of tables.
r794=$(pgseg JS-794-margins | sed -n 's/.*\(MB794: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
s794=$(pgseg JS-794-sizes | sed -n 's/.*\(SZ794: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-794-margins: ${r794:-no result} (MB794: 767/767 passed); JS-794-sizes: ${s794:-no result} (SZ794: 668/668 passed)"
{ pgseg JS-794-margins; pgseg JS-794-sizes; } | grep -oE '\[js\] (MB|SZ)794 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r794" = "MB794: 767/767 passed" ] && [ "$s794" = "SZ794: 668/668 passed" ] || fail "sizes of boxes (JS-794-margins, JS-794-sizes)"
# Unit 795: generated content: sizes and places as Chromium's, as built and after changes by a script; and
# points of the picture (tools/vita-sim/samples-795.txt, within 10 of Chromium's).
r795=$(pgseg JS-795-generated | sed -n 's/.*\(GC795: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
s795=$(ls "$OUT"/snaps/N-*-CSS-795-painted.png 2>/dev/null | head -1)
p795=
if [ -n "$s795" ]; then
	p795=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$s795" $(cut -d' ' -f1 "$ROOT/tools/vita-sim/samples-795.txt") | \
		paste -d' ' - "$ROOT/tools/vita-sim/samples-795.txt" | \
		awk '{ bad = 0; for (i = 2; i <= 4; i++) { d = $i - $(i + 4); if (d > 10 || d < -10) bad = 1 }
			if (bad) printf " %s=%s,%s,%s", $1, $2, $3, $4; else n++ } END { printf "|%d of %d", n, NR }')
fi
echo "  JS-795-generated: ${r795:-no result} (GC795: 1027/1027 passed); points ${p795##*|}${p795%%|*} (2874 of 2874)"
pgseg JS-795-generated | grep -o '\[js\] GC795 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r795" = "GC795: 1027/1027 passed" ] && [ "$p795" = "|2874 of 2874" ] || fail "generated content (JS-795-generated, CSS-795-painted)"
# Unit 796: the padding, border and box-sizing of tables; sizes and places as Chromium's.
r796=$(pgseg JS-796-table-padding | sed -n 's/.*\(TP796: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-796-table-padding: ${r796:-no result} (TP796: 1067/1067 passed)"
pgseg JS-796-table-padding | grep -o '\[js\] TP796 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r796" = "TP796: 1067/1067 passed" ] || fail "padding of tables (JS-796-table-padding)"
# Unit 797: text-transform beyond ASCII, and where words begin for capitalize: widths against the text typed out.
r797=$(pgseg JS-797-text-transform | sed -n 's/.*\(TT797: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-797-text-transform: ${r797:-no result} (TT797: 198/198 passed)"
pgseg JS-797-text-transform | grep -o '\[js\] TT797 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r797" = "TT797: 198/198 passed" ] || fail "text-transform beyond ASCII (JS-797-text-transform)"
# Unit 798: filter: the computed values, and points of a picture with filters over all that can be drawn
# (tools/vita-sim/samples-798.txt, within 3 of Chromium's).
r798=$(pgseg JS-798-filter | sed -n 's/.*\(FJ798: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
s798=$(ls "$OUT"/snaps/N-*-CSS-798-filter.png 2>/dev/null | head -1)
p798=
if [ -n "$s798" ]; then
	p798=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$s798" $(cut -d' ' -f1 "$ROOT/tools/vita-sim/samples-798.txt") | \
		paste -d' ' - "$ROOT/tools/vita-sim/samples-798.txt" | \
		awk '{ bad = 0; for (i = 2; i <= 4; i++) { d = $i - $(i + 4); if (d > 3 || d < -3) bad = 1 }
			if (bad) printf " %s=%s,%s,%s", $1, $2, $3, $4; else n++ } END { printf "|%d of %d", n, NR }')
fi
r798s=$(ls "$OUT"/snaps/N-*-CSS-798-root.png 2>/dev/null | head -1)
r798p=
[ -z "$r798s" ] || r798p=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$r798s" 500,300 150,90 | awk '{ printf "%s,%s,%s ", $2, $3, $4 }')
echo "  CSS-798-root: ${r798p:-none}(0,51,255 255,255,0)"
[ "$r798p" = "0,51,255 255,255,0 " ] || fail "filter on the root (CSS-798-root)"
echo "  JS-798-filter: ${r798:-no result} (FJ798: 57/57 passed); CSS-798-filter points ${p798##*|}${p798%%|*} (503 of 503)"
pgseg JS-798-filter | grep -o '\[js\] FJ798 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r798" = "FJ798: 57/57 passed" ] && [ "$p798" = "|503 of 503" ] || fail "filter (JS-798-filter, CSS-798-filter)"
# Unit 799: spaces at the ends of generated content; boxes below the screen that ended the redraw (a sticky bar and a
# positioned box are painted after them); and no page of this run has a redraw that failed.
r799=$(pgseg JS-799-clearfix | sed -n 's/.*\(CX799: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
s799=$(ls "$OUT"/snaps/N-*-JS-799-below.png 2>/dev/null | head -1)
p799=
[ -z "$s799" ] || p799=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$s799" 600,55 325,125 | awk '{ printf "%s,%s,%s ", $2, $3, $4 }')
f799=$(grep -al REDRAWFAIL "$OUT"/pageseg/* 2>/dev/null | wc -l)
echo "  JS-799-clearfix: ${r799:-no result} (CX799: 1455/1455 passed); JS-799-below ${p799:-none}(0,170,0 221,0,0); pages with a redraw that failed: $f799 (0)"
pgseg JS-799-clearfix | grep -o '\[js\] CX799 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$f799" = 0 ] || grep -a REDRAWFAIL "$OUT"/pageseg/* | head -5 | cut -c1-250
[ "$r799" = "CX799: 1455/1455 passed" ] && [ "$p799" = "0,170,0 221,0,0 " ] && [ "$f799" = 0 ] || fail "lost content (JS-799-clearfix, JS-799-below, REDRAWFAIL)"
# Unit 800: the children of nested display: contents boxes in grid and flex containers.
r800=$(pgseg JS-800-contents | sed -n 's/.*\(DC800: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-800-contents: ${r800:-no result} (DC800: 696/696 passed)"
pgseg JS-800-contents | grep -o '\[js\] DC800 FAIL.*' | head -8 | cut -c1-200 | sed 's/^/  /' || true
[ "$r800" = "DC800: 696/696 passed" ] || fail "children of display: contents (JS-800-contents)"
# Unit 801: rectangles of inlines with block boxes in them.
r801=$(pgseg JS-801-inline-blocks | sed -n 's/.*\(IB801: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-801-inline-blocks: ${r801:-no result} (IB801: 490/490 passed)"
pgseg JS-801-inline-blocks | grep -o '\[js\] IB801 FAIL.*' | head -8 | cut -c1-200 | sed 's/^/  /' || true
[ "$r801" = "IB801: 490/490 passed" ] || fail "inlines around blocks (JS-801-inline-blocks)"
# Unit 802: text-wrap: balance.
r802=$(pgseg JS-802-balance | sed -n 's/.*\(TW802: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-802-balance: ${r802:-no result} (TW802: 298/298 passed)"
pgseg JS-802-balance | grep -o '\[js\] .*FAIL.*' | head -8 | cut -c1-200 | sed 's/^/  /' || true
[ "$r802" = "TW802: 298/298 passed" ] || fail "text-wrap: balance (JS-802-balance)"
# Unit 803: tables: sizes and places as Chromium's, also in quirks mode, and
# points of the picture (tools/vita-sim/samples-803.txt, within 10 of Chromium's).
r803=$(pgseg JS-803-tables | sed -n 's/.*\(TABLES: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
s803=$(ls "$OUT"/snaps/N-*-CSS-803-tables-painted.png 2>/dev/null | head -1)
p803=
if [ -n "$s803" ]; then
	p803=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$s803" $(cut -d' ' -f1 "$ROOT/tools/vita-sim/samples-803.txt") | \
		paste -d' ' - "$ROOT/tools/vita-sim/samples-803.txt" | \
		awk '{ bad = 0; for (i = 2; i <= 4; i++) { d = $i - $(i + 4); if (d > 10 || d < -10) bad = 1 }
			if (bad) printf " %s=%s,%s,%s", $1, $2, $3, $4; else n++ } END { printf "|%d of %d", n, NR }')
fi
echo "  JS-803-tables: ${r803:-no result} (TABLES: 6231/6231 passed); points ${p803##*|}${p803%%|*} (138 of 138)"
pgseg JS-803-tables | grep -o '\[js\] TABLES FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r803" = "TABLES: 6231/6231 passed" ] && [ "$p803" = "|138 of 138" ] || fail "tables (JS-803-tables, CSS-803-tables-painted)"
q803=$(pgseg JS-803-tables-quirks | sed -n 's/.*\(TABLESQ: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-803-tables-quirks: ${q803:-no result} (TABLESQ: 237/237 passed)"
[ "$q803" = "TABLESQ: 237/237 passed" ] || fail "tables in quirks mode (JS-803-tables-quirks)"
# Unit 804: :has(): what it matches, after changes of the document, and with sheets that come and go.
r804a=$(pgseg JS-804-has | sed -n 's/.*\(HS804: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
r804b=$(pgseg JS-804-has-changes | sed -n 's/.*\(HD804: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
r804c=$(pgseg JS-804-has-sheets | sed -n 's/.*\(HT804: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-804-has: ${r804a:-no result} (104/104), JS-804-has-changes: ${r804b:-no result} (1176/1176), JS-804-has-sheets: ${r804c:-no result} (47/47)"
for p in JS-804-has JS-804-has-changes JS-804-has-sheets; do pgseg $p | grep -o '\[js\] .*FAIL.*' | head -8 | cut -c1-200 | sed 's/^/  /' || true; done
[ "$r804a" = "HS804: 104/104 passed" ] && [ "$r804b" = "HD804: 1176/1176 passed" ] && [ "$r804c" = "HT804: 47/47 passed" ] || fail ":has() (JS-804-has, JS-804-has-changes, JS-804-has-sheets)"
s804=$(ls "$OUT"/snaps/N-*-CSS-804-has-drawn.png 2>/dev/null | head -1)
p804=$([ -z "$s804" ] || python3 "$ROOT/tools/vita-sim/png-pixel.py" "$s804" 300,20 300,70 300,120 300,170 300,220 | cut -d' ' -f2- | tr '\n' '|')
echo "  CSS-804-has-drawn: ${p804:-no picture} (0 0 255|0 0 255|0 0 255|255 255 255|255 255 255|)"
[ "$p804" = "0 0 255|0 0 255|0 0 255|255 255 255|255 255 255|" ] || fail ":has() after changes nobody looks at (CSS-804-has-drawn)"
# Unit 805: selectors that go back for a farther ancestor or sibling.
r805=$(pgseg JS-805-selectors | sed -n 's/.*\(SB805: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-805-selectors: ${r805:-no result} (SB805: 137/137 passed)"
pgseg JS-805-selectors | grep -o '\[js\] .*FAIL.*' | head -8 | cut -c1-200 | sed 's/^/  /' || true
[ "$r805" = "SB805: 137/137 passed" ] || fail "selectors that go back (JS-805-selectors)"
# Unit 806: quirks mode, and margins past inlines with nothing in them.
q806=$(pgseg HTML-806-quirks | sed -n 's/.*\(Q806: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
m806=$(pgseg HTML-806-margins | sed -n 's/.*\(M806: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  HTML-806-quirks: ${q806:-no result} (Q806: 604/604 passed); HTML-806-margins: ${m806:-no result} (M806: 504/504 passed)"
{ pgseg HTML-806-quirks; pgseg HTML-806-margins; } | grep -o '\[js\] [QM]806 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$q806" = "Q806: 604/604 passed" ] && [ "$m806" = "M806: 504/504 passed" ] || fail "quirks mode, margins (HTML-806-quirks, HTML-806-margins)"
# Unit 807: what a value, a style attribute or a sheet leaves open ends with it; calc() in scripts.
cl807=$(pgseg JS-807-left-open | sed -n 's/.*\(CL807: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-807-left-open: ${cl807:-no result} (CL807: 285/285 passed)"
pgseg JS-807-left-open | grep -o '\[js\] CL807 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$cl807" = "CL807: 285/285 passed" ] || fail "values left open, calc() in scripts (JS-807-left-open)"
# Unit 808: clip-path and text-shadow: values, taps, and points of the pictures (Chromium's; samples-808-*.txt).
r808=$(pgseg JS-808-clip | sed -n 's/.*\(JSCLIP: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
t808=$(pgseg JS-808-text-shadow | sed -n 's/.*\(JSTSH: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
pts808() {	# PAGE SAMPLES TOLERANCE
	pg808=$(ls "$OUT"/snaps/N-*-$1.png 2>/dev/null | head -1)
	[ -n "$pg808" ] || return 0
	python3 "$ROOT/tools/vita-sim/png-pixel.py" "$pg808" $(cut -d' ' -f1 "$ROOT/tools/vita-sim/$2") | paste -d' ' - "$ROOT/tools/vita-sim/$2" | \
		awk -v t=$3 '{ bad = 0; for (i = 2; i <= 4; i++) { d = $i - $(i + 4); if (d > t || d < -t) bad = 1 }
			if (!bad) n++; else if (b++ < 6) printf " %s=%s,%s,%s", $1, $2, $3, $4 } END { printf "|%d of %d", n, NR }'
}
p808=$(pts808 CSS-808-clip samples-808-clip.txt 3)
s808=$(pts808 CSS-808-text-shadow samples-808-text-shadow.txt 3)
b808=$(pts808 CSS-808-text-shadow samples-808-text-shadow-soft.txt 14)
echo "  JS-808-clip: ${r808:-no result} (JSCLIP: 1085/1085 passed), JS-808-text-shadow: ${t808:-no result} (JSTSH: 39/39 passed)"
echo "  CSS-808-clip: ${p808:-no picture} (1955 of 1955), CSS-808-text-shadow: ${s808:-no picture} (315 of 315), blurred ${b808:-no picture} (905 of 905)"
{ pgseg JS-808-clip; pgseg JS-808-text-shadow; } | grep -o '\[js\] .*FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r808" = "JSCLIP: 1085/1085 passed" ] && [ "$t808" = "JSTSH: 39/39 passed" ] || fail "clip-path, text-shadow (JS-808-clip, JS-808-text-shadow)"
[ "$p808" = "|1955 of 1955" ] && [ "$s808" = "|315 of 315" ] && [ "$b808" = "|905 of 905" ] || fail "clip-path, text-shadow: pictures (CSS-808-clip, CSS-808-text-shadow)"
# Unit 809: inline tables, tables as items, relative inlines round blocks, margins at cleared boxes, a float before the
# first layout.
a809=$(pgseg JS-809-inline | sed -n 's/.*\(IL: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
l809=$(pgseg JS-809-inline-local | sed -n 's/.*\(ILL: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
c809=$(pgseg JS-809-clear | sed -n 's/.*\(CL809: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
e809=$(pgseg JS-809-early-float | grep -c 'EF809: ok' || true)
echo "  JS-809-inline: ${a809:-no result} (IL: 11986/11986 passed), -local: ${l809:-no result} (ILL: 184/184 passed); JS-809-clear: ${c809:-no result} (CL809: 222/222 passed); JS-809-early-float: $e809 (1 or more)"
{ pgseg JS-809-inline; pgseg JS-809-inline-local; pgseg JS-809-clear; } | grep -E -o '\[js\] (IL|ILL|CL809) FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$a809" = "IL: 11986/11986 passed" ] && [ "$l809" = "ILL: 184/184 passed" ] && [ "$c809" = "CL809: 222/222 passed" ] && [ "$e809" -ge 1 ] || fail "inline tables, cleared boxes (JS-809-inline, JS-809-inline-local, JS-809-clear, JS-809-early-float)"
# Unit 810: floats in stacking contexts (points of the picture, Chromium's), white space between items.
i810=$(pgseg JS-810-items | sed -n 's/.*\(IT810: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
f810=$(pts808 CSS-810-floats samples-810.txt 3)
echo "  JS-810-items: ${i810:-no result} (IT810: 366/366 passed); CSS-810-floats: ${f810##*|} (1525 of 1525)$(echo "${f810%%|*}" | cut -c1-200)"
pgseg JS-810-items | grep -o '\[js\] IT810 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$i810" = "IT810: 366/366 passed" ] && [ "${f810##*|}" = "1525 of 1525" ] || fail "floats in stacking contexts, white space between items (JS-810-items, CSS-810-floats)"
# Unit 811: SVG pictures: points of Chromium's, in svg elements, in images, and with the page's CSS around them.
a811=$(pts808 CSS-811-svg-inline samples-811-inline.txt 6)
b811=$(pts808 CSS-811-svg-image samples-811-image.txt 6)
c811=$(pts808 CSS-811-svg-page samples-811-page.txt 6)
echo "  CSS-811-svg-inline: ${a811:-no picture} (2224 of 2224), CSS-811-svg-image: ${b811:-no picture} (2224 of 2224), CSS-811-svg-page: ${c811:-no picture} (640 of 640)"
[ "$a811" = "|2224 of 2224" ] && [ "$b811" = "|2224 of 2224" ] && [ "$c811" = "|640 of 640" ] || fail "SVG pictures (CSS-811-svg-inline, CSS-811-svg-image, CSS-811-svg-page)"
# Unit 812: scroll bars take no room (sizes and scroll extents are Chromium's), and what they look like (by hand).
s812=$(pgseg JS-812-scroll-bars | sed -n 's/.*\(SB812: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
b812=$(pts808 CSS-812-bars samples-812.txt 3)
echo "  JS-812-scroll-bars: ${s812:-no result} (SB812: 1161/1161 passed); CSS-812-bars: ${b812:-no picture} (88 of 88)"
pgseg JS-812-scroll-bars | grep -o '\[js\] SB812 FAIL.*' | head -5 | cut -c1-300 | sed 's/^/  /' || true
[ "$s812" = "SB812: 1161/1161 passed" ] && [ "$b812" = "|88 of 88" ] || fail "scroll bars (JS-812-scroll-bars, CSS-812-bars)"
# Unit 813: what a handler returns; links and history within the page, by script and by taps.
s813=$(pgseg JS-813-return-false | sed -n 's/.*\(RF813: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-813-return-false: ${s813:-no result} (RF813: 148/148 passed)"
pgseg JS-813-return-false | grep -o '\[js\] RF813 FAIL.*' | head -5 | cut -c1-300 | sed 's/^/  /' || true
[ "$s813" = "RF813: 148/148 passed" ] || fail "what handlers return (JS-813-return-false)"
side_wait tap813
got813=$(grep -ao 'FR813: [0-9]*/[0-9]* passed' "$OUT/tap813/parts/ux0:data/VitaBrowser/netsurf.log" | tail -1 || true)
echo "  JS-813-fragments: ${got813:-no result} (FR813: 30/30 passed)"
grep -ao '\[js\] FR813 FAIL.*' "$OUT/tap813/parts/ux0:data/VitaBrowser/netsurf.log" | head -5 | cut -c1-300 | sed 's/^/  /' || true
[ "$got813" = "FR813: 30/30 passed" ] || fail "links within the page (JS-813-fragments)"
bad813=
while IFS='|' read -r c want; do
	l="$OUT/tap813/$c/ux0:data/VitaBrowser/netsurf.log"
	got="$(grep -ac '\[js\] TP813 load ' "$l" || true) $(grep -ao '\[js\] TP813 .*' "$l" | tail -1 | cut -c12- || true)"
	echo "  JS-813-taps $c: $got ($want)"
	[ "$got" = "$want" ] || bad813="$bad813 $c"
done <<'W813'
false|1 after n1 [] y0 len1 - false false
part|1 after n0 [#x] y1740 len2 x true false
top|1 after n0 [#] y0 len2 - false false
query|2 end n0 [?q=2#x] y1740 len2 x true false
both|1 after n1 [#x] y1740 len2 x true false
label|1 after n0 [] y0 len1 - false true
back|1 hash n0 [] y0 len2 - false false
typed|1 hash n0 [#x] y1740 len2 x true false
coded|1 end n0 [#%C3%A9] y3280 len1 é false false
return|2 load n0 [#x] y1740 len2 x true false
branch|1 end n0 [] y0 len2 - false false
stay|1 end n0 [#x] y1440 len1 x true false
W813
u813=$(grep -a 'gw url' "$OUT/tap813/part/ux0:data/VitaBrowser/log.txt" | tail -1 | sed 's/.*html//' || true)
echo "  JS-813-taps part, the window's address: ${u813:-none} (#x)"
[ "$u813" = "#x" ] || bad813="$bad813 address"
[ -z "$bad813" ] || fail "taps on links within the page:$bad813"
# Unit 814: container queries: what @container rules and cq units come to (values and points are Chromium's).
s814=$(pgseg JS-814-container | sed -n 's/.*\(CQ814: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
b814=$(pts808 CSS-814-container samples-814.txt 3)
echo "  JS-814-container: ${s814:-no result} (CQ814: 915/915 passed); CSS-814-container: ${b814:-no picture} (406 of 406)"
pgseg JS-814-container | grep -o '\[js\] .*WANTED.*\|\[js\] CQ814 FAIL.*' | head -5 | cut -c1-300 | sed 's/^/  /' || true
[ "$s814" = "CQ814: 915/915 passed" ] && [ "$b814" = "|406 of 406" ] || fail "container queries (JS-814-container, CSS-814-container)"
# Unit 815: script errors that stop real sites (wanted values are Chromium's; JS-815-gc fills the script heap with cycles).
e815=
for p815 in events:39 nodes:99 reflect:3182 gc:6; do
	r815=$(pgseg JS-815-${p815%:*} | sed -n 's/.*[A-Z]\{4\}: \([0-9]*\/[0-9]*\) passed.*/\1/p' | tail -1)
	echo "  JS-815-${p815%:*}: ${r815:-no result} (${p815#*:}/${p815#*:})"
	[ "$r815" = "${p815#*:}/${p815#*:}" ] || { e815=1; pgseg JS-815-${p815%:*} | grep -o '\[js\] .*FAIL.*' | head -4 | cut -c1-300 | sed 's/^/  /' || true; }
done
[ -z "$e815" ] || fail "script errors (JS-815-events, -nodes, -reflect, -gc)"
# Unit 816: a page whose last style sheet comes below a script that measures, and the network next to a stream of style elements.
s816=$(pgseg JS-816-sheet-race | sed -n 's/.*\(SR816: [a-z ]*\).*/\1/p' | tail -1)
echo "  JS-816-sheet-race: ${s816:-no result} (SR816: loaded in time)"
[ "$s816" = "SR816: loaded in time" ] || fail "a page waits for ever (JS-816-sheet-race)"
# Unit 817: script memory runs out in a frame, a worker and the page, and a page is opened from one that has none left.
o817=$(pgseg JS-817-oom | sed -n 's/.*\(JS-817-oom: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
n817=$(pgseg JS-817-nav | sed -n 's/.*\(JS-817-nav: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  ${o817:-JS-817-oom: no result} (8/8); ${n817:-JS-817-nav: no result} (10/10)"
[ "$o817" = "JS-817-oom: 8/8 passed" ] && [ "$n817" = "JS-817-nav: 10/10 passed" ] || fail "script memory runs out (JS-817-oom, JS-817-nav)"
# Unit 818: items of a column, and per cent heights in flex and grid items (rectangles are Chromium's).
s818=$(pgseg HTML-818-column-items | sed -n 's/.*\(CI818: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  HTML-818-column-items: ${s818:-no result} (CI818: 249/249 passed)"
pgseg HTML-818-column-items | grep -o '\[js\] FAIL .*' | head -5 | cut -c1-300 | sed 's/^/  /' || true
[ "$s818" = "CI818: 249/249 passed" ] || fail "heights of column items (HTML-818-column-items)"
# Unit 819: the width of a flex container for its content (sizes are Chromium's).
s819=$(pgseg HTML-819-flex-content-width | sed -n 's/.*\(CI819: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  HTML-819-flex-content-width: ${s819:-no result} (CI819: 838/838 passed)"
pgseg HTML-819-flex-content-width | grep -o '\[js\] FAIL .*' | head -5 | cut -c1-300 | sed 's/^/  /' || true
[ "$s819" = "CI819: 838/838 passed" ] || fail "content widths of flex containers (HTML-819-flex-content-width)"
# Unit 820: text of size 0 (rectangles are Chromium's).
s820=$(pgseg HTML-820-font-size-zero | sed -n 's/.*\(CI820: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  HTML-820-font-size-zero: ${s820:-no result} (CI820: 195/195 passed)"
pgseg HTML-820-font-size-zero | grep -o '\[js\] FAIL .*' | head -5 | cut -c1-300 | sed 's/^/  /' || true
[ "$s820" = "CI820: 195/195 passed" ] || fail "text of size 0 (HTML-820-font-size-zero)"
# Unit 821: justified lines (rectangles are Chromium's).
s821=$(pgseg HTML-821-justify | sed -n 's/.*\(CI821: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  HTML-821-justify: ${s821:-no result} (CI821: 426/426 passed)"
pgseg HTML-821-justify | grep -o '\[js\] FAIL .*' | head -5 | cut -c1-300 | sed 's/^/  /' || true
[ "$s821" = "CI821: 426/426 passed" ] || fail "justified lines (HTML-821-justify)"
# Unit 822: lines that do not wrap (rectangles are Chromium's).
s822=$(pgseg HTML-822-nowrap-line | sed -n 's/.*\(CI822: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  HTML-822-nowrap-line: ${s822:-no result} (CI822: 488/488 passed)"
pgseg HTML-822-nowrap-line | grep -o '\[js\] FAIL .*' | head -5 | cut -c1-300 | sed 's/^/  /' || true
[ "$s822" = "CI822: 488/488 passed" ] || fail "lines that do not wrap (HTML-822-nowrap-line)"
# Unit 823: lines under text go on under the spaces between elements (points are Chromium's).
b823=$(pts808 CSS-823-underline-gaps samples-823.txt 3)
echo "  CSS-823-underline-gaps: ${b823:-no picture} (2264 of 2264)"
[ "$b823" = "|2264 of 2264" ] || fail "underlines (CSS-823-underline-gaps)"
# Unit 824: boxes beside floats (rectangles are Chromium's).
s824=$(pgseg HTML-824-beside-floats | sed -n 's/.*\(CI824: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  HTML-824-beside-floats: ${s824:-no result} (CI824: 2623/2623 passed)"
pgseg HTML-824-beside-floats | grep -o '\[js\] FAIL .*' | head -5 | cut -c1-300 | sed 's/^/  /' || true
[ "$s824" = "CI824: 2623/2623 passed" ] || fail "boxes beside floats (HTML-824-beside-floats)"
# Unit 825: characters that are not seen (rectangles are Chromium's).
s825=$(pgseg HTML-825-unseen-letters | sed -n 's/.*\(CI825: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  HTML-825-unseen-letters: ${s825:-no result} (CI825: 982/982 passed)"
pgseg HTML-825-unseen-letters | grep -o '\[js\] FAIL .*' | head -5 | cut -c1-300 | sed 's/^/  /' || true
[ "$s825" = "CI825: 982/982 passed" ] || fail "characters that are not seen (HTML-825-unseen-letters)"
# ...and with such characters in it a line of text looks as it does without them (the next line of the page, 32 px further down)
f825=$(ls "$OUT"/snaps/N-*-HTML-825-unseen-letters.png 2>/dev/null | head -1)
r825=$(python3 - "$ROOT/tools/vita-sim/png-rows-diff.py" "$f825" 2>/dev/null <<'PY' | tail -1
import importlib.util, sys
m = importlib.util.spec_from_file_location("d", sys.argv[1]); d = importlib.util.module_from_spec(m)
a, sys.argv = sys.argv[2], sys.argv[:1] + [sys.argv[2], sys.argv[2]]
m.loader.exec_module(d)
r = d.rows(a)
print("|%d other rows, %d with text" % (sum(r[y] != r[y + 32] for y in range(26, 52)), sum(len(set(r[y][1:])) > 1 for y in range(26, 52))))
PY
)
echo "  the same without them: ${r825:-no picture} (0 other rows)"
case "$r825" in *"|0 other rows, "[1-9]*) ;; *) fail "characters that are not seen are drawn (HTML-825-unseen-letters)";; esac
# Unit 826: custom properties in any order (rectangles are Chromium's).
s826=$(pgseg JS-826-var-order | sed -n 's/.*\(CI826: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-826-var-order: ${s826:-no result} (CI826: 292/292 passed)"
pgseg JS-826-var-order | grep -o '\[js\] FAIL .*' | head -5 | cut -c1-300 | sed 's/^/  /' || true
[ "$s826" = "CI826: 292/292 passed" ] || fail "custom properties in any order (JS-826-var-order)"
# Unit 827: border keywords, link colours, hsl(), @supports (values are Chromium's).
s827=$(pgseg CSS-827-keywords | sed -n 's/.*\(CI827: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  CSS-827-keywords: ${s827:-no result} (CI827: 501/501 passed)"
pgseg CSS-827-keywords | grep -o '\[js\] FAIL .*' | head -5 | cut -c1-300 | sed 's/^/  /' || true
[ "$s827" = "CI827: 501/501 passed" ] || fail "border keywords, link colours, hsl(), @supports (CSS-827-keywords)"
# Unit 828: lengths in em, fractions above and below, scale3d() (values are Chromium's).
s828=$(pgseg CSS-828-lengths | sed -n 's/.*\(CI828: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  CSS-828-lengths: ${s828:-no result} (CI828: 439/439 passed)"
pgseg CSS-828-lengths | grep -o '\[js\] FAIL .*' | head -5 | cut -c1-300 | sed 's/^/  /' || true
[ "$s828" = "CI828: 439/439 passed" ] || fail "lengths in em, fractions above and below, scale3d() (CSS-828-lengths)"
# Unit 829: elements without a style, text whose lines never end, negative margins (values are Chromium's).
s829=$(pgseg HTML-829-defaults | sed -n 's/.*\(CI829: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  HTML-829-defaults: ${s829:-no result} (CI829: 221/221 passed)"
pgseg HTML-829-defaults | grep -o '\[js\] FAIL .*' | head -5 | cut -c1-300 | sed 's/^/  /' || true
[ "$s829" = "CI829: 221/221 passed" ] || fail "elements without a style (HTML-829-defaults)"
# ...and the page's 33 list markers are where Chromium draws them, in its sizes (left,top,width,height in cells of 80x60)
f829=$(ls "$OUT"/snaps/N-*-HTML-829-defaults.png 2>/dev/null | head -1)
r829=$(python3 - "$ROOT/tools/vita-sim/png-rows-diff.py" "$f829" 2>/dev/null <<'PY' | tail -1
import importlib.util, sys
m = importlib.util.spec_from_file_location("d", sys.argv[1]); d = importlib.util.module_from_spec(m)
a, sys.argv = sys.argv[2], sys.argv[:1] + [sys.argv[2], sys.argv[2]]
m.loader.exec_module(d)
r = d.rows(a); b = (len(r[0]) - 1) // 960
W = "27,4,3,3 27,4,3,3 26,3,5,5 26,8,4,4 26,8,4,4 25,7,6,6 25,20,4,4 25,20,4,4 24,19,6,6 25,4,4,4 25,4,4,4 24,3,6,6 23,7,5,5 23,7,5,5 22,6,7,7 22,12,6,6 22,12,6,6 21,11,8,8 21,20,6,6 21,20,6,6 20,19,8,8 19,7,7,7 19,7,7,7 18,6,9,9 16,13,9,9 16,13,9,9 15,12,11,11 13,21,10,10 13,21,10,10 12,20,12,12 9,18,12,12 9,18,12,12 8,17,14,14".split()
def box(x0, y0):
    p = [(x, y) for y in range(60) for x in range(80) if sum(r[y0 + y][1 + b * (x0 + x):][:3]) < 735]
    if not p: return "none"
    x, y = [q[0] for q in p], [q[1] for q in p]
    return "%d,%d,%d,%d" % (min(x), min(y), max(x) - min(x) + 1, max(y) - min(y) + 1)
G = [box(20 + i * 80, 320 + k * 60) for i in range(11) for k in range(3)]
print("|%d of 33 %s" % (sum(g == w for g, w in zip(G, W)), " ".join(g + "!" + w for g, w in zip(G, W) if g != w)[:200]))
PY
)
echo "  its list markers: ${r829:-no picture} (33 of 33)"
case "$r829" in "|33 of 33 "*) ;; *) fail "list markers are not drawn as in Chromium (HTML-829-defaults)";; esac
# Unit 830: text in lines whose height has a fraction (values are Chromium's).
s830=$(pgseg CSS-830-lines | sed -n 's/.*\(CI830: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  CSS-830-lines: ${s830:-no result} (CI830: 240/240 passed)"
pgseg CSS-830-lines | grep -o '\[js\] FAIL .*' | head -5 | cut -c1-300 | sed 's/^/  /' || true
[ "$s830" = "CI830: 240/240 passed" ] || fail "text in lines whose height has a fraction (CSS-830-lines)"
# Unit 831: blocks after lines whose height has a fraction (values are Chromium's).
s831=$(pgseg CSS-831-stacks | sed -n 's/.*\(CI831: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  CSS-831-stacks: ${s831:-no result} (CI831: 121/121 passed)"
pgseg CSS-831-stacks | grep -o '\[js\] FAIL .*' | head -5 | cut -c1-300 | sed 's/^/  /' || true
[ "$s831" = "CI831: 121/121 passed" ] || fail "blocks after lines whose height has a fraction (CSS-831-stacks)"
# Unit 832: bold and italic made from a regular face, nearest weights (values and points are Chromium's).
s832=$(pgseg CSS-832-synthetic | sed -n 's/.*\(SY832: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  CSS-832-synthetic: ${s832:-no result} (SY832: 82/82 passed)"
pgseg CSS-832-synthetic | grep -o '\[js\] FAIL .*' | head -5 | cut -c1-300 | sed 's/^/  /' || true
[ "$s832" = "SY832: 82/82 passed" ] || fail "weights of web fonts (CSS-832-synthetic)"
p832=$(pts808 CSS-832-synthetic samples-832.txt 40)
echo "  its letters: ${p832:-no picture} (5034 of 5034)"
[ "$p832" = "|5034 of 5034" ] || fail "bold and slanted letters are not as in Chromium (CSS-832-synthetic)"
# Unit 833: the path of events through shadow trees, and what addEventListener promises (values are Chromium's).
ev833() {	# page, prefix, count
	r833=$(pgseg $1 | sed -n "s/.*\($2: [0-9]*\/[0-9]* passed\).*/\1/p" | tail -1)
	echo "  $1: ${r833:-no result} ($2: $3/$3 passed)"
	pgseg $1 | grep -o '\[js\] FAIL .*' | head -5 | cut -c1-300 | sed 's/^/  /' || true
	[ "$r833" = "$2: $3/$3 passed" ] || fail "events and their listeners ($1)"
}
ev833 JS-833-event-path EP833 121
ev833 JS-833-listeners LS833 13
# Unit 834: focus and shadow trees (values are Chromium's).
fo834() {	# page, prefix, count
	r834=$(pgseg $1 | sed -n "s/.*\($2: [0-9]*\/[0-9]* passed\).*/\1/p" | tail -1)
	echo "  $1: ${r834:-no result} ($2: $3/$3 passed)"
	pgseg $1 | grep -o '\[js\] FAIL .*' | head -5 | cut -c1-300 | sed 's/^/  /' || true
	[ "$r834" = "$2: $3/$3 passed" ] || fail "focus ($1)"
}
fo834 JS-834-focus FO834 50
fo834 JS-834-focus-css FC834 17
fo834 JS-834-focus-scroll FS834 17
fo834 JS-834-autofocus AF834 8
fo834 CSS-834-hidden-shadow HS834 8
fo834 CSS-834-focus-shadow CF834 20
# Unit 835: dialogs, popovers, the top layer (values and points are Chromium's).
dl835() {	# page, prefix, count
	r835=$(pgseg $1 | sed -n "s/.*\($2: [0-9]*\/[0-9]* passed\).*/\1/p" | tail -1)
	echo "  $1: ${r835:-no result} ($2: $3/$3 passed)"
	pgseg $1 | grep -o '\[js\] FAIL .*' | head -5 | cut -c1-300 | sed 's/^/  /' || true
	[ "$r835" = "$2: $3/$3 passed" ] || fail "dialogs and popovers ($1)"
}
dl835 JS-835-dialog DP835 80
dl835 JS-835-dialog-focus DF835 10
dl835 CSS-835-top-layer TL835 8
dl835 CSS-835-backdrop BD835 4
p835=$(pts808 CSS-835-top-picture samples-835.txt 4)
echo "  CSS-835-top-picture: ${p835:-no picture} (990 of 990)"
[ "$p835" = "|990 of 990" ] || fail "the top layer is not drawn as in Chromium (CSS-835-top-picture)"
# Unit 836: timers run in the order they are due (values are Chromium's).
t836=$(pgseg JS-836-timer-order | sed -n 's/.*\(TO836: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-836-timer-order: ${t836:-no result} (TO836: 9/9 passed)"
pgseg JS-836-timer-order | grep -o '\[js\] FAIL .*' | head -9 | cut -c1-300 | sed 's/^/  /' || true
[ "$t836" = "TO836: 9/9 passed" ] || fail "timers do not run in order (JS-836-timer-order)"
# Unit 837: document.body is null until there is one (values are Chromium's).
n837=$(pgseg JS-837-no-body | sed -n 's/.*\(NB837: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-837-no-body: ${n837:-no result} (NB837: 31/31 passed)"
pgseg JS-837-no-body | grep -o '\[js\] FAIL .*' | head -9 | cut -c1-300 | sed 's/^/  /' || true
[ "$n837" = "NB837: 31/31 passed" ] || fail "document.body before there is one (JS-837-no-body)"
# Unit 838: media queries (values are Chromium's, on a touch screen).
mq838() {	# page, prefix, count
	r838=$(pgseg $1 | sed -n "s/.*\($2: [0-9]*\/[0-9]* passed\).*/\1/p" | tail -1)
	echo "  $1: ${r838:-no result} ($2: $3/$3 passed)"
	pgseg $1 | grep -o '\[js\] FAIL .*' | head -9 | cut -c1-300 | sed 's/^/  /' || true
	[ "$r838" = "$2: $3/$3 passed" ] || fail "media queries ($1)"
}
mq838 JS-838-match-media MM838 95
mq838 CSS-838-media MS838 133
# Unit 839: the interfaces of SVG elements (values are Chromium's).
r839=$(pgseg JS-839-svg-dom | sed -n "s/.*\(SD839: [0-9]*\/[0-9]* passed\).*/\1/p" | tail -1)
echo "  JS-839-svg-dom: ${r839:-no result} (SD839: 163/163 passed)"
pgseg JS-839-svg-dom | grep -o '\[js\] FAIL .*' | head -9 | cut -c1-300 | sed 's/^/  /' || true
[ "$r839" = "SD839: 163/163 passed" ] || fail "the interfaces of SVG elements"
# Unit 840: every DOM member at its level (values are Chromium's).
r840=$(pgseg JS-840-levels | sed -n "s/.*\(LV840: [0-9]*\/[0-9]* passed\).*/\1/p" | tail -1)
echo "  JS-840-levels: ${r840:-no result} (LV840: 195/195 passed)"
pgseg JS-840-levels | grep -o '\[js\] FAIL .*' | head -9 | cut -c1-300 | sed 's/^/  /' || true
[ "$r840" = "LV840: 195/195 passed" ] || fail "every DOM member at its level"
# Unit 841: the rules of a linked sheet (values are Chromium's).
r841=$(pgseg JS-841-linked-sheets | sed -n "s/.*\(LS841: [0-9]*\/[0-9]* passed\).*/\1/p" | tail -1)
echo "  JS-841-linked-sheets: ${r841:-no result} (LS841: 59/59 passed)"
pgseg JS-841-linked-sheets | grep -o '\[js\] FAIL .*' | head -9 | cut -c1-300 | sed 's/^/  /' || true
[ "$r841" = "LS841: 59/59 passed" ] || fail "the rules of a linked sheet"
# Unit 842: object-fit of SVG images (the colours at 200 points are Chromium's), and many web font faces.
s842=$(ls "$OUT"/snaps/N-*-CSS-842-svg-fit.png 2>/dev/null | head -1)
v842=
if [ -n "$s842" ]; then
	v842=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$s842" $(awk 'BEGIN { split("22,37 35,14 48,45 66,75", d, " "); for (r = 0; r < 5; r++) for (j = 0; j < 2; j++) for (i = 0; i < 5; i++) for (k = 1; k < 5; k++) { split(d[k], q, ","); print (i*90 + j*460 + q[1]) "," (r*90 + 40 + q[2]) } }') | awk '{c="?"; if ($2 > 150 && $3 < 60) c="R"; else if ($3 > 120 && $2 < 60) c="G"; else if ($4 > 240) c="b"; printf "%s", c}')
fi
w842=GbRbGbRbGGRRGbRbGbRbGbRbbbbRRRRRbbbRbbbRbGRbbGRbGGRRbGRbbGRbbGRbbbbRRRRRbbbRbbbRGbRbGbRbGGRRGbbbGbbbGbRbbbbRRRRRbbbRbbbRGGRRGGRRGGRRGGRRGGRRGGRRGGRRGGRRGGRRGGRRGGRRGGRRGGRRGGRRGGRRGGRRGGRRGGRRGGRRGGRR
echo "  CSS-842-svg-fit: $([ "$v842" = "$w842" ] && echo 200 points as in Chromium || echo "[$v842]")"
[ "$v842" = "$w842" ] || fail "object-fit of SVG images"
r842=$(pgseg JS-842-many-faces | sed -n "s/.*\(MF842: [0-9]*\/[0-9]* passed\).*/\1/p" | tail -1)
echo "  JS-842-many-faces: ${r842:-no result} (MF842: 5/5 passed)"
pgseg JS-842-many-faces | grep -o '\[js\] FAIL .*' | head -9 | cut -c1-300 | sed 's/^/  /' || true
[ "$r842" = "MF842: 5/5 passed" ] || fail "many web font faces"
# Unit 843: align-content of blocks, stale hyphens (values are Chromium's).
r843=$(pgseg JS-843-block-align | sed -n "s/.*\(BA843: [0-9]*\/[0-9]* passed\).*/\1/p" | tail -1)
echo "  JS-843-block-align: ${r843:-no result} (BA843: 52/52 passed)"
pgseg JS-843-block-align | grep -o '\[js\] FAIL .*' | head -9 | cut -c1-300 | sed 's/^/  /' || true
[ "$r843" = "BA843: 52/52 passed" ] || fail "align-content of blocks"
# Unit 844: background-position-x and -y (values are Chromium's).
r844=$(pgseg JS-844-position-axes | sed -n "s/.*\(PA844: [0-9]*\/[0-9]* passed\).*/\1/p" | tail -1)
echo "  JS-844-position-axes: ${r844:-no result} (PA844: 60/60 passed)"
pgseg JS-844-position-axes | grep -o '\[js\] FAIL .*' | head -9 | cut -c1-300 | sed 's/^/  /' || true
[ "$r844" = "PA844: 60/60 passed" ] || fail "background-position-x and -y"
# Unit 845: the paint of inline SVG from the page's CSS, at 53 points (values are Chromium's).
s845=$(ls "$OUT"/snaps/N-*-CSS-845-svg-paint.png 2>/dev/null | head -1)
w845="0,170,0 0,170,0 0,170,0 0,170,0 255,255,255 170,0,170 0,136,136 0,0,0 255,127,127 127,127,127 136,68,0 255,255,255 127,191,127 170,0,0 170,0,0 0,170,0 0,170,0 0,170,0 0,170,0 0,170,0 0,170,0 255,255,255 0,0,255 170,0,170 0,170,0 0,170,0 0,170,0 0,170,0 0,170,0 255,136,0 0,170,0 0,0,0 255,255,255 255,255,255 0,0,0 0,0,0 0,0,0 255,255,255 255,0,0 0,0,0 255,255,255 170,0,0 255,0,255 255,170,0 0,153,0 170,0,0 170,0,0 0,136,170 255,136,0 136,0,68 170,0,0 255,255,255 255,255,255"
v845="no picture"
[ -n "$s845" ] && v845=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$s845" 24,54 72,54 120,54 168,54 216,54 264,54 312,54 360,54 408,54 456,54 504,54 552,54 600,54 648,54 696,54 744,54 792,54 840,54 888,54 936,54 198,54 194,54 24,106 72,106 24,158 72,158 120,158 168,158 216,158 264,158 24,210 24,274 24,251 5,255 72,274 72,252 126,268 126,245 100,268 24,326 24,303 24,374 72,374 120,374 168,374 216,374 264,374 324,454 372,454 420,454 468,454 2,274 104,268 | awk -v w="$w845" 'BEGIN { split(w, e, " ") }
	{ split(e[NR], c, ","); for (k = 1; k < 4; k++) { d = $(k + 1) - c[k]; if (d > 6 || d < -6) { printf "%s is %s,%s,%s not %s; ", $1, $2, $3, $4, e[NR]; break } } }')
echo "  CSS-845-svg-paint: ${v845:-as in Chromium}"
[ -z "$v845" ] || fail "the paint of inline SVG"
# Unit 846: floats with clear at the start of a line (values are Chromium's).
r846=$(pgseg JS-846-early-floats | sed -n "s/.*\(EF846: [0-9]*\/[0-9]* passed\).*/\1/p" | tail -1)
echo "  JS-846-early-floats: ${r846:-no result} (EF846: 27/27 passed)"
pgseg JS-846-early-floats | grep -o '\[js\] FAIL .*' | head -9 | cut -c1-300 | sed 's/^/  /' || true
[ "$r846" = "EF846: 27/27 passed" ] || fail "floats at the start of a line"
# Unit 847: text goes on after an absolute block (values are Chromium's).
r847=$(pgseg JS-847-line-over | sed -n "s/.*\(LO847: [0-9]*\/[0-9]* passed\).*/\1/p" | tail -1)
echo "  JS-847-line-over: ${r847:-no result} (LO847: 54/54 passed)"
pgseg JS-847-line-over | grep -o '\[js\] FAIL .*' | head -9 | cut -c1-300 | sed 's/^/  /' || true
[ "$r847" = "LO847: 54/54 passed" ] || fail "a line over an absolute block"
# Unit 848: fonts that scripts load (values are Chromium's).
r848a=$(pgseg JS-848-font-face | sed -n "s/.*\(FF848: [0-9]*\/[0-9]* passed\).*/\1/p" | tail -1)
echo "  JS-848-font-face: ${r848a:-no result} (FF848: 29/29 passed)"
pgseg JS-848-font-face | grep -o '\[js\] FAIL .*' | head -9 | cut -c1-300 | sed 's/^/  /' || true
[ "$r848a" = "FF848: 29/29 passed" ] || fail "new FontFace()"
r848b=$(pgseg JS-848-font-set | sed -n "s/.*\(FS848: [0-9]*\/[0-9]* passed\).*/\1/p" | tail -1)
echo "  JS-848-font-set: ${r848b:-no result} (FS848: 24/24 passed)"
pgseg JS-848-font-set | grep -o '\[js\] FAIL .*' | head -9 | cut -c1-300 | sed 's/^/  /' || true
[ "$r848b" = "FS848: 24/24 passed" ] || fail "document.fonts"
r848c=$(pgseg JS-848-other-page | sed -n "s/.*\(OP848: [0-9]*\/[0-9]* passed\).*/\1/p" | tail -1)
echo "  JS-848-other-page: ${r848c:-no result} (OP848: 4/4 passed)"
pgseg JS-848-other-page | grep -o '\[js\] FAIL .*' | head -9 | cut -c1-300 | sed 's/^/  /' || true
[ "$r848c" = "OP848: 4/4 passed" ] || fail "one page's fonts on the next"
# Unit 849: what is turned, mirrored, skewed or scaled unevenly, with all that is in it (values are Chromium's).
r849a=$(pgseg JS-849-turned-rects | sed -n "s/.*\(TR849: [0-9]*\/[0-9]* passed\).*/\1/p" | tail -1)
echo "  JS-849-turned-rects: ${r849a:-no result} (TR849: 70/70 passed)"
pgseg JS-849-turned-rects | grep -o '\[js\] FAIL .*' | head -9 | cut -c1-300 | sed 's/^/  /' || true
[ "$r849a" = "TR849: 70/70 passed" ] || fail "where turned boxes are"
r849b=$(pgseg JS-849-skewed | sed -n "s/.*\(SK849: [0-9]*\/[0-9]* passed\).*/\1/p" | tail -1)
echo "  JS-849-skewed: ${r849b:-no result} (SK849: 43/43 passed)"
pgseg JS-849-skewed | grep -o '\[js\] FAIL .*' | head -9 | cut -c1-300 | sed 's/^/  /' || true
[ "$r849b" = "SK849: 43/43 passed" ] || fail "where skewed boxes are"
r849c=$(pgseg JS-849-turned-hits | sed -n "s/.*\(TH849: [0-9]*\/[0-9]* passed\).*/\1/p" | tail -1)
echo "  JS-849-turned-hits: ${r849c:-no result} (TH849: 62/62 passed)"
pgseg JS-849-turned-hits | grep -o '\[js\] FAIL .*' | head -9 | cut -c1-300 | sed 's/^/  /' || true
[ "$r849c" = "TH849: 62/62 passed" ] || fail "what is in turned boxes"
s849=$(ls "$OUT"/snaps/N-*-CSS-849-turned.png 2>/dev/null | head -1)
w849="0,170,0 170,0,0 0,170,0 170,0,0 0,170,0 170,0,0 0,170,0 170,0,0 0,170,0 170,0,0 0,170,0 170,0,0 0,170,0 170,0,0 0,170,0 170,0,0 0,170,0 170,0,0 170,0,0 0,170,0 170,0,0 0,170,0 0,170,0 170,0,0 204,204,204 0,0,170 170,0,0 204,204,204 238,238,238 0,0,170 238,238,238 0,170,0 170,0,0 0,0,170 170,0,0 0,170,0 0,0,170 170,0,0 0,170,0 0,0,170 170,0,0 0,0,170 126,126,212 170,0,0 238,238,238 0,0,170 170,0,0 0,0,170 170,0,0 238,238,238 170,0,0 204,204,204 204,204,204 170,0,0 204,204,204 170,0,0 204,204,204 170,0,0 204,204,204 170,0,0 204,204,204 170,0,0 204,204,204 170,0,0 204,204,204 170,0,0 20,20,20 20,20,20 20,20,20 20,20,20 20,20,20 20,20,20 20,20,20 20,20,20 20,20,20 20,20,20 20,20,20 20,20,20 20,20,20 20,20,20 20,20,20"
v849="no picture"
# (the last 15 are in letters, which are as dark as in Chromium or not)
[ -n "$s849" ] && v849=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$s849" 27,24 45,24 103,34 109,24 177,52 215,24 265,34 255,42 337,52 375,24 425,34 415,42 497,52 535,24 581,36 609,24 659,44 697,40 745,24 747,48 809,32 823,44 897,50 935,42 185,107 263,107 297,101 271,121 347,107 347,153 419,129 507,93 525,93 505,123 583,103 577,113 599,135 659,107 665,99 659,121 747,99 753,139 903,117 33,173 19,187 115,167 187,201 199,205 267,197 267,219 347,183 345,199 427,183 427,197 507,197 505,217 593,203 603,191 665,213 685,183 755,209 775,177 807,199 835,193 905,217 925,213 16,261 53,258 87,254 213,264 238,256 260,259 415,268 443,266 473,258 605,266 608,308 612,277 712,253 747,260 789,258 | awk -v w="$w849" 'BEGIN { split(w, e, " ") }
	{ split(e[NR], c, ","); for (k = 1; k < 4; k++) { d = $(k + 1) - c[k]; m = NR > 66 ? 70 : 6; if (d > m || d < -m) { printf "%s is %s,%s,%s not %s; ", $1, $2, $3, $4, e[NR]; break } } }')
echo "  CSS-849-turned: ${v849:-as in Chromium}"
[ -z "$v849" ] || fail "what is drawn turned"
# Unit 855: selector lists in document order, long element names, UTF-8 and the base address without a walk in script (values are Chromium's but the count of steps).
r855=$(pgseg JS-855-queries | sed -n "s/.*\(Q855: [0-9]*\/[0-9]* passed\).*/\1/p" | tail -1)
echo "  JS-855-queries: ${r855:-no result} (Q855: 35/35 passed)"
pgseg JS-855-queries | grep -o '\[js\] Q855 FAIL .*' | head -9 | cut -c1-300 | sed 's/^/  /' || true
[ "$r855" = "Q855: 35/35 passed" ] || fail "selector lists, long names and UTF-8"
# Unit 856: rows, cells and bodies of tables changed by script (values are Chromium's); the page is built again whole once at most.
r856=$(pgseg JS-856-table-rows | sed -n "s/.*\(TR856: [0-9]*\/[0-9]* passed\).*/\1/p" | tail -1)
f856=$(pgseg JS-856-table-rows | grep -c 'LIFE BATCHCAUSE' || true)
echo "  JS-856-table-rows: ${r856:-no result} (TR856: 30/30 passed), $f856 full rebuilds (1 or fewer)"
pgseg JS-856-table-rows | grep -o '\[js\] FAIL .*' | head -9 | cut -c1-300 | sed 's/^/  /' || true
[ "$r856" = "TR856: 30/30 passed" ] && [ "$f856" -le 1 ] || fail "tables changed by script"
# Unit 857: boxes moved, turned, faded and coloured by their style attribute (values are Chromium's), without a layout each time.
r857=$(pgseg JS-857-moved | sed -n "s/.*\(MV857: [0-9]*\/[0-9]* passed\).*/\1/p" | tail -1)
p857=$(pgseg JS-857-moved | grep -c 'the box restyled in place, only painted' || true)
echo "  JS-857-moved: ${r857:-no result} (MV857: 27/27 passed), $p857 only painted (45 or more)"
pgseg JS-857-moved | grep -o '\[js\] FAIL .*' | head -9 | cut -c1-300 | sed 's/^/  /' || true
[ "$r857" = "MV857: 27/27 passed" ] && [ "$p857" -ge 45 ] || fail "boxes moved by a script"
# Unit 858: a page that moves a box 3,000 times, says 5,000 things and sets its title 200 times, with the log as it is on the console.
d858="$OUT/log858"
side_wait log858
e858="$d858/ux0:data/VitaBrowser/netsurf.log"; g858="$d858/ux0:data/VitaBrowser/log.txt"
t858=$(grep -o 'gw title: LR858.*' "$g858" 2>/dev/null | tail -1)
m858=$(grep -c 'in place, only painted' "$e858" 2>/dev/null || true); s858=$(grep -c '\[js\] said ' "$e858" 2>/dev/null || true)
h858=$(grep -c 'most are held back now' "$e858" 2>/dev/null || true); c858=$(grep -c 'content/llcache.c' "$e858" 2>/dev/null || true)
k858=$(( $(cat "$e858" "$g858" 2>/dev/null | wc -c) / 1024 ))
echo "  JS-858-repeats: ${t858:-no result} (gw title: LR858: 3000 moves); logged: $m858 moves (300 to 310), $s858 things said (2900 to 3010), $h858 times that lines are held back (4 or more), $c858 steps of the cache (0), $k858 KiB (400 or less)"
[ "$t858" = "gw title: LR858: 3000 moves" ] && [ "${m858:-0}" -ge 300 ] && [ "$m858" -le 310 ] && [ "${s858:-0}" -ge 2900 ] && [ "$s858" -le 3010 ] && [ "${h858:-0}" -ge 4 ] && [ "$c858" = 0 ] && [ "$k858" -le 400 ] || fail "the logs of a page that repeats itself"
# Unit 859: a long paragraph with automatic hyphens (1.4 s before; the breaks of 2,628 words are checked at CSS-hyphens).
late_again JS-859-hyphens 'HY859: heights as they should be, 3200 words laid out too slowly: [0-9]* ms'
t859=$(pgseg JS-859-hyphens | sed -n 's/.*\[js\] \(HY859: .*\) ([0-9.]* ms, \([0-9.]* ms\)).*/\1; \2/p' | tail -1)
echo "  JS-859-hyphens: ${t859:-no result} (HY859: heights as they should be, 3200 words laid out in less than 600 ms)"
case "$t859" in "HY859: heights as they should be, 3200 words laid out in less than 600 ms;"*) ;; *) fail "a long paragraph with hyphens" ;; esac
# Unit 860: a script from the card, compiled: the page opened with an empty card, again, with the kept file damaged, cut short, and with the script changed. Not counted: the setup scripts of unit 876, some hundred KiB.
d860="$OUT/card860"
side_wait card860
sed 's/^/  JS-860-card: /' "$d860/result"
s860='32 things, 419a4939'
diff - "$d860/result" > "$d860/diff" <<EOT || fail "scripts kept compiled on the card"
first: $s860, 0 from the card, 1 written, 0 damaged
again: $s860, 1 from the card, 0 written, 0 damaged
damaged: $s860, 0 from the card, 0 written, 1 damaged
short: $s860, 0 from the card, 0 written, 0 damaged
anew: $s860, 0 from the card, 1 written, 0 damaged
changed: 32 things, 478e5a39, 0 from the card, 0 written, 0 damaged
EOT
# Unit 861: pages that need more memory than there is, one after the other in a heap of 160 MiB, then an ordinary one; and pages left while they load.
d861="$OUT/full861"
side_wait full861
f861="$d861/full/ux0:data/VitaBrowser/log.txt"; e861="$d861/left/ux0:data/VitaBrowser/log.txt"
c861=$(grep -ac 'the page is closed for the error page -> 0' "$f861" 2>/dev/null || true); b861=$(grep -ac 'the page is gone, reserve back' "$f861" 2>/dev/null || true)
t861=$(grep -ao 'title: FM861.*' "$f861" 2>/dev/null | tail -1); k861=$(grep -a 'mem\[page done\]' "$e861" 2>/dev/null | tail -1 | sed 's/.*heap in use \([0-9]*\) KiB.*/\1/')
echo "  JS-861-full: six pages that fill the heap: $c861 closed for an error page (6), the memory back $b861 times (6), then \"${t861:-nothing}\" (title: FM861: small 78), $(cat "$d861/full/rc" 2>/dev/null) (ended 0); four pages left while they load: ${k861:-?} KiB in use after them (45000 or less)"
[ "$c861" = 6 ] && [ "$b861" = 6 ] && [ "$t861" = "title: FM861: small 78" ] && [ "$(cat "$d861/full/rc")" = "ended 0" ] && [ "${k861:-99999}" -le 45000 ] || fail "pages that need more memory than there is"
# Unit 862: the engine's functions when a script gets no memory: twelve times with other allocations refused, one in 150 to one in 1000.
d862="$OUT/fail862"
side_wait fail862
e862=$(cat "$d862"/*/rc | grep -c '^ended 0$' || true); t862=$(cat "$d862"/*/ux0:data/VitaBrowser/log.txt | grep -ac 'title: NM862: [0-9]* calls, [0-9]* wrong, some threw' || true)
echo "  JS-862-natives: allocations refused: $e862 of 12 runs ended as they should (12), $t862 pages came to their end all the same (4 or more)"
[ "$e862" = 12 ] && [ "${t862:-0}" -ge 4 ] || fail "the engine's functions when a script gets no memory"
# Unit 863: dataset, all of it (values are Chromium's).
r863=$(pgseg JS-863-dataset | sed -n "s/.*\(DS863: [0-9]*\/[0-9]* passed\).*/\1/p" | tail -1)
echo "  JS-863-dataset: ${r863:-no result} (DS863: 27/27 passed)"
pgseg JS-863-dataset | grep -o '\[js\] DS863 FAIL .*' | head -9 | cut -c1-300 | sed 's/^/  /' || true
[ "$r863" = "DS863: 27/27 passed" ] || fail "dataset"
# Unit 864: a page whose files are stale when they arrive fetches each once; 60 small fetches one after the other do not wait for a clock.
d864="$OUT/once864"; f864="$d864/fail"
side_wait once864
t864=$(grep -ao 'title: ON864.*' "$d864/ux0:data/VitaBrowser/log.txt" 2>/dev/null | tail -1); w864='title: ON864: 5 scripts ran, 10 files, 2 moved pictures, each fetched once, 60 answers in time'
echo "  JS-864-once: ${t864:-no result} (${w864#title: }); $(grep -ao 'ON864 60 fetches took.*' "$d864/ux0:data/VitaBrowser/netsurf.log" 2>/dev/null | tail -1)"
[ "$t864" = "$w864" ] || fail "a page's files fetched once, without naps"
e864=$(grep -ao 'title: .*' "$f864/ux0:data/VitaBrowser/log.txt" 2>/dev/null | tail -1); echo "  a page that fails: ${e864:-no title}"
[ "$e864" = "title: Error occurred fetching page" ] || fail "the error page after a page that failed"
# Unit 865: image maps: tapped after the page was laid out again four times (each time the table of maps was used after it was freed)
m865="$OUT/maps865"
side_wait maps865
c865=$(cat "$m865/rc" 2>/dev/null || echo 99)
t865=$(grep -ao 'title: MAPS865.*' "$m865/ux0:data/VitaBrowser/log.txt" 2>/dev/null | tail -1); w865='title: MAPS865: rect circle poly star rest, 4 rebuilds, 90,90,10,10'
echo "  JS-865-maps: ends with $c865, ${t865:-no title} (${w865#title: })"
[ "$c865" = 0 ] && [ "$t865" = "$w865" ] || fail "image maps"
# Unit 867: 16000 rows with a class each: laid out in time by their number, not its square
late_again JS-867-siblings 'SB867: 7/7 colours, laid out late, [0-9]* ms'
r867=$(pgseg JS-867-siblings | grep -o 'gw title: SB867.*' | tail -1)
echo "  JS-867-siblings: ${r867:-no result} (gw title: SB867: 7/7 colours, laid out in time); $(pgseg JS-867-siblings | grep -o 'SB867 took.*' | tail -1)"
[ "$r867" = "gw title: SB867: 7/7 colours, laid out in time" ] || fail "a long list of rows with a class each"
# Unit 868: a script adds a style sheet that takes a second and measures at once, when the page is parsed: the browser ended
l868="$OUT/late868"
side_wait late868
c868=$(cat "$l868/rc" 2>/dev/null || echo 99)
t868=$(grep -ao 'title: LS868.*' "$l868/ux0:data/VitaBrowser/log.txt" 2>/dev/null | tail -1)
echo "  JS-868-late-sheet: ends with $c868, ${t868:-no title} (LS868: 5/5 passed)"
[ "$c868" = 0 ] && [ "${t868%% }" = "title: LS868: 5/5 passed" ] || fail "measuring while a style sheet is on its way"
# Unit 869: HTTP/2: the parts of a page and its modules on one connection; servers without it, and one that turns it away; one whose first connection is not answered
q869="$OUT/h2-869"
side_wait h2_869
t869=$(grep -ao 'title: H869.*' "$q869/ux0:data/VitaBrowser/log.txt" 2>/dev/null | tail -1); w869='title: H869: 24 scripts, 13 modules, 36 pictures, 3000000 bytes; HTTP/2: nearly all in 2 connections; without: 0 and 6; refused: asked again, 6; silent: 5 in time'
echo "  JS-869-h2: ${t869:-no title} (${w869#title: })"
[ "$t869" = "$w869" ] || fail "HTTP/2"
# Unit 871: far down, far to the right, small tiles; and more on a screen than the frame has memory for
r871=$(fl_rows JS-871-far CSS-871-far-ref); n871=$(pgseg JS-871-far | grep -o 'JS-871-far: cpu [0-9]* ms, gpu [0-9]* ms, [0-9]* calls' | grep -o '[0-9]* calls' | sort -n | tail -1)
f871=$(pgseg JS-871-full | grep -c 'JS-871-full has more to draw than fits' || true)
echo "  JS-871-far: rows $r871 (0), at most ${n871:-no} (fewer than 200 calls); JS-871-full: left something out $f871 times (1)"
[ "$r871" = 0 ] && n871=${n871% calls} && [ "${n871:-999}" -lt 200 ] && [ "$f871" = 1 ] || fail "a full frame, small tiles or far away boxes"
# Unit 870: getElementById, 38 cases (values are Chromium's), and 12000 lookups among 20000 elements
late_again JS-870-ids 'ID870: 38/38, 12000 lookups late: [0-9]* ms'
r870=$(pgseg JS-870-ids | grep -o 'gw title: ID870.*' | tail -1)
echo "  JS-870-ids: ${r870:-no result} (gw title: ID870: 38/38, 12000 lookups in time); $(pgseg JS-870-ids | grep -o 'ID870 took.*' | tail -1)"
pgseg JS-870-ids | grep -o '\[js\] ID870 FAIL .*' | head -9 | cut -c1-300 | sed 's/^/  /' || true
[ "$r870" = "gw title: ID870: 38/38, 12000 lookups in time" ] || fail "getElementById"
# Unit 872: querySelector(All), 119 cases (values are Chromium's); 400 questions about 20000 elements: 150 ms, 545 before
late_again JS-872-select 'QSA872: 119/119, 400 questions late: [0-9]* ms'
r872=$(pgseg JS-872-select | grep -o 'gw title: QSA872.*' | tail -1)
echo "  JS-872-select: ${r872:-no result} (gw title: QSA872: 119/119, 400 questions in time); $(pgseg JS-872-select | grep -o 'QSA872 took.*' | tail -1)"
pgseg JS-872-select | grep -o '\[js\] QSA872 FAIL .*' | head -9 | cut -c1-300 | sed 's/^/  /' || true
[ "$r872" = "gw title: QSA872: 119/119, 400 questions in time" ] || fail "querySelectorAll"
# Unit 873: a connection attempt without an answer for 7.5 s: a new one after 3 s comes through at 8 s (the first one would at 11 s)
q873="$OUT/late-873"
side_wait late873
t873=$(grep -ao 'title: C873.*' "$q873/ux0:data/VitaBrowser/log.txt" 2>/dev/null | tail -1); a873=$(sed -n 's/^asked after \([0-9]*\).*/\1/p' "$q873/server.log" | head -1)
echo "  JS-873-late: ${t873:-no title}, asked after ${a873:-?} s (C873: the page is here, 7 to 9 s)"
[ "$t873" = "title: C873: the page is here" ] && [ "${a873:-99}" -ge 7 ] && [ "$a873" -le 9 ] || fail "a connection attempt without an answer"
# Unit 874: <meta charset> after 1024 bytes: the page starts over in a new realm
r874=$(pgseg JS-874-late-charset | grep -o 'gw title: C874.*' | tail -1)
echo "  JS-874-late-charset: ${r874:-no result} (gw title: C874: 11/11)"
pgseg JS-874-late-charset | grep -o '\[js\] C874 FAIL .*' | head -9 | cut -c1-300 | sed 's/^/  /' || true
[ "$r874" = "gw title: C874: 11/11" ] || fail "a page that starts over"
! pgseg JS-874-late-charset | grep -a 'qjs vita_polyfill: ' || fail "the polyfill over itself"
# Unit 875: built-in functions: no prototype, no constructor, named, 25 cases (values are Chromium's); few stand-ins
r875=$(pgseg JS-875-shape | grep -o 'gw title: F875.*' | tail -1); s875=$(pgseg JS-875-shape | grep -ao 'functions shaped, [0-9]* stand-ins' | grep -o '[0-9]*' | sort -n | tail -1)
echo "  JS-875-shape: ${r875:-no result} (gw title: F875: 25/25); ${s875:-?} stand-ins (fewer than 60)"
pgseg JS-875-shape | grep -o '\[js\] F875 FAIL .*' | head -9 | cut -c1-300 | sed 's/^/  /' || true
[ "$r875" = "gw title: F875: 25/25" ] && [ "${s875:-99}" -lt 60 ] || fail "the shape of built-in functions"
# Unit 876: the setup scripts' bytecode is kept on the card. Three starts with one card: the first writes it, the second
# reads it, the third finds it damaged, says so and compiles. The page is the same each time.
q876="$OUT/setup-876"
side_wait setup876
{ read -r r876a; read -r u876a; read -r r876b; read -r u876b; read -r r876; } < "$q876/results" || true
echo "  setup scripts: first start: $r876a polyfill ${u876a:-?} us; second: $r876b ${u876b:-?} us; damaged file: $r876"
k876="gw title: F875: 25/25"
[ "$r876a" = "$k876, written, n KiB;" ] && [ "$r876b" = "$k876, n setup scripts, n KiB, read;" ] && [ "$r876" = "$k876, builtin.qbc is damaged, not used;" ] || fail "the setup scripts' bytecode on the card"
[ "${u876b:-99999999}" -lt "${u876a:-0}" ] || fail "setup scripts read from the card are no faster than compiled"
# Unit 877: names in scripts with 10, 30 and 300 variables: closures, blocks, with, eval, parameters, modules (values are Chromium's)
r877=$(pgseg JS-877-names | grep -o 'gw title: N877.*' | tail -1)
echo "  JS-877-names: ${r877:-no result} (gw title: N877: 79/79)"
pgseg JS-877-names | grep -o '\[js\] N877 FAIL .*' | head -9 | cut -c1-300 | sed 's/^/  /' || true
[ "$r877" = "gw title: N877: 79/79" ] || fail "names in scripts with many of them"
# Unit 878: sixty import()s at once, each module 100 ms away: the browser goes on meanwhile
q878="$OUT/imports-878"
side_wait imports878
t878=$(grep -aho 'title: I878.*' "$q878/ux0:data/VitaBrowser/log.txt" "$q878/ux0:data/VitaBrowser/netsurf.log" 2>/dev/null | tail -1); n878=$(sed -n 's/^\([0-9]*\) connections, 61 modules$/\1/p' "$q878/server.log")
w878=$(grep -ac 'LIFE module graph: \|LIFE module fetched with the page waiting' "$q878/ux0:data/VitaBrowser/netsurf.log" || true); g878=${t878##*pause }; g878=${g878% ms}
echo "  JS-878-imports: ${t878:-no title} (all there, under 400); ${n878:-?} connections for 61 modules (8 or fewer); loads with the page waiting ${w878:-?} (0)"
[ "${t878%%,*}" = "title: I878: all there" ] && [ "${n878:-99}" -le 8 ] && [ "${w878:-1}" = 0 ] && [ "$g878" -lt 400 ] || fail "many import()s at once"
# Unit 879: layouts that are kept. A tree of all kinds of boxes, changed at random, is laid out as a copy that is built anew;
# and in a start of its own every layout is made again without what was kept, and must be the same.
r879=$(pgseg JS-879-kept | grep -o 'gw title: K879.*' | tail -1)
echo "  JS-879-kept: ${r879:-no result} (gw title: K879: 72/72); $(pgseg JS-879-kept | grep -o 'K879 10 changes.*' | tail -1)"
[ "$r879" = "gw title: K879: 72/72" ] || fail "places after changes to a page whose layouts are kept"
q879="$OUT/check-879"
side_wait check879
l879="$q879/ux0:data/VitaBrowser/netsurf.log"
n879=$(grep -c 'LIFE layout checked' "$l879" || true); s879=$(grep -c 'LIFE layout checked.*the same' "$l879" || true)
k879=$(sed -n 's/.*LIFE layout checked: \([0-9]*\) boxes, [0-9]* layouts kept with \([0-9]*\) boxes.*/\1 \2/p' "$l879" | awk '{n += $1; k += $2} END {print n ? int(100 * k / n) : 0}')
echo "  JS-879-kept, each layout made again in full: $n879 (100 or more), the same $s879; $k879 % of the boxes kept (40 or more)"
[ "$n879" -ge 100 ] && [ "$s879" = "$n879" ] && [ "$k879" -ge 40 ] || fail "layouts that are kept"
# Unit 880: list items restyled in place, the freed memory used again: their markers have the new style
r880=$(pgseg JS-880-marker | grep -o 'gw title: K880.*' | tail -1)
echo "  JS-880-marker: ${r880:-no result} (gw title: K880: 60/60)"
[ "$r880" = "gw title: K880: 60/60" ] || fail "list items restyled in place"
# Unit 881: one thing changed at a time, each box where it is in a copy built anew
r881=$(pgseg JS-881-in-place | grep -o 'gw title: K881:.*' | tail -1)
echo "  JS-881-in-place: ${r881:-no result} (gw title: K881: 100/100)"
[ "$r881" = "gw title: K881: 100/100" ] || fail "boxes changed in place"
# Unit 882: changed while not in the page, :empty, grids in tables, lines with floats that never ended
r882=$(pgseg JS-882-changes | grep -o 'gw title: C882:.*' | tail -1)
echo "  JS-882-changes: ${r882:-no result} (gw title: C882: 25/25)"
[ "$r882" = "gw title: C882: 25/25" ] || fail "changes to what is not in the page"
r882b=$(pgseg JS-882-random | grep -o 'gw title: R882:.*' | tail -1)
echo "  JS-882-random: ${r882b:-no result} (gw title: R882: 110/110)"
[ "$r882b" = "gw title: R882: 110/110" ] || fail "random changes to all kinds of boxes"
# Unit 883: what is observed is measured once, together
seg883=$(pgseg JS-883-observed); r883=$(echo "$seg883" | grep -o 'gw title: O883:.*' | tail -1); l883=$(echo "$seg883" | grep -c 'LIFE reformat #')
echo "  JS-883-observed: ${r883:-no result}, $l883 layouts (gw title: O883: 404/404, at most 12)"
[ "$r883" = "gw title: O883: 404/404" ] && [ "$l883" -le 12 ] || fail "observers measure together"
# Unit 884: IntersectionObserver tells what is in view, again when that changes
r884=$(pgseg JS-884-in-view | grep -o 'gw title: V884:.*' | tail -1)
echo "  JS-884-in-view: ${r884:-no result} (gw title: V884: 46/46)"
[ "$r884" = "gw title: V884: 46/46" ] || fail "IntersectionObserver"
# Unit 885: what a script changes after it has measured shows at once
seg885=$(pgseg JS-885-prompt)
r885=$(echo "$seg885" | sed -n 's/.*DIAG \[ *\([0-9.]*\)\] gw title: P885: \(step 12\|12\/12\) *$/\1 \2/p' | awk '/step 12/ && !a {a = $1} /12\/12/ && !b {b = $1} END {if (a && b) printf "%d", (b - a) * 1000}')
echo "  JS-885-prompt: the last change drawn ${r885:-?} ms after the one before (200 by the script, at most 600; it was 1000)"
[ -n "$r885" ] && [ "$r885" -le 600 ] || fail "a change after a measurement shows late"
# Unit 886: a style attribute on <html> restyles only who can see it
seg886=$(pgseg JS-886-root-style)
r886=$(echo "$seg886" | grep -o 'gw title: S886:.*' | tail -1)
own886=$(echo "$seg886" | grep -c 'root change: the root restyled in place')
var886=$(echo "$seg886" | grep -c 'root change: custom properties, scoped to')
echo "  JS-886-root-style: ${r886:-no result} (gw title: S886: 42/42); the root alone $own886 times (at least 10), by variables $var886 times (at least 5)"
[ "$r886" = "gw title: S886: 42/42" ] && [ "$own886" -ge 10 ] && [ "$var886" -ge 5 ] || fail "a change of the style of <html>"
# Unit 887: changes of one turn, one of them given up half way; a rebuilt block with a new list item
r887=$(pgseg JS-887-torn | grep -o 'gw title: T887:.*' | tail -1)
s887=$(pgseg JS-887-random | grep -o 'gw title: R887:.*' | tail -1)
echo "  JS-887-torn: ${r887:-no result} (gw title: T887: 27/27); JS-887-random: ${s887:-no result} (gw title: R887: 0 wrong)"
[ "$r887" = "gw title: T887: 27/27" ] && [ "$s887" = "gw title: R887: 0 wrong" ] || fail "a tree changed half way"
# Unit 888: an element whose style attribute changes keeps the custom properties of its parents
r888=$(pgseg JS-888-inherit | grep -o 'gw title: I888:.*' | tail -1)
s888=$(pgseg JS-888-random | grep -o 'gw title: R887:.*' | tail -1)
echo "  JS-888-inherit: ${r888:-no result} (gw title: I888: 18/18); JS-888-random: ${s888:-no result} (gw title: R887: 0 wrong)"
[ "$r888" = "gw title: I888: 18/18" ] && [ "$s888" = "gw title: R887: 0 wrong" ] || fail "custom properties after a style attribute"
# Unit 890: an empty inline element keeps its size when it is drawn
r890=$(pgseg JS-890-empty | grep -o 'gw title: E890:.*' | tail -1)
echo "  JS-890-empty: ${r890:-no result} (gw title: E890: 9/9)"
[ "$r890" = "gw title: E890: 9/9" ] || fail "the size of an empty inline element"
# Unit 891: the heap is not walked after every module script
seg891=$(pgseg JS-891-modules)
r891=$(echo "$seg891" | grep -o 'gw title: M891:.*' | tail -1)
walks891=$(echo "$seg891" | grep -c 'LIFE module memory:')
echo "  JS-891-modules: ${r891:-no result} (gw title: M891: 30/30); the heap was walked $walks891 times (1 to 10, for 31 modules)"
[ "$r891" = "gw title: M891: 30/30" ] && [ "$walks891" -ge 1 ] && [ "$walks891" -le 10 ] || fail "walks over the heap after module scripts"
# Unit 893: boxes made while the page is parsed stay, if little comes after them
seg893=$(pgseg JS-893-parse)
r893=$(echo "$seg893" | grep -o 'gw title: P893:.*' | tail -1)
o893=$(pgseg JS-893-of-type | grep -o 'gw title: O893:.*' | tail -1)
s893=$(pgseg JS-893-empty-style | grep -o 'gw title: S893:.*' | tail -1)
stay893=$(echo "$seg893" | grep -c 'LIFE early boxes: they stay')
echo "  JS-893-parse: ${r893:-no result} (gw title: P893: 21/21); the boxes stayed $stay893 times (at least 10); JS-893-of-type: ${o893:-no result} (gw title: O893: 5/5); JS-893-empty-style: ${s893:-no result} (gw title: S893: 21/21)"
[ "$r893" = "gw title: P893: 21/21" ] && [ "$o893" = "gw title: O893: 5/5" ] && [ "$s893" = "gw title: S893: 21/21" ] && [ "$stay893" -ge 10 ] || fail "boxes made during the parse"
# Unit 894: class changes that only paint are painted only, as style
# attribute changes are since unit 857. 40 toggles: 24 (transform,
# opacity, background colour) paint only; background-position takes
# the in place restyle; width / display changes take the ordinary
# path and the rows still match.
r894=$(pgseg JS-894-class-moved | sed -n "s/.*\(MV894: [0-9]*\/[0-9]* passed\).*/\1/p" | tail -1)
p894=$(pgseg JS-894-class-moved | grep -c 'the box restyled in place' || true)
echo "  JS-894-class-moved: ${r894:-no result} (MV894: 45/45 passed), $p894 only painted (24 or more)"
pgseg JS-894-class-moved | grep -o '\[js\] FAIL .*' | head -9 | cut -c1-300 | sed 's/^/  /' || true
[ "$r894" = "MV894: 45/45 passed" ] && [ "${p894:-0}" -ge 24 ] || fail "class changes painted only"
# Unit 895: a class change whose rule reaches a deeper element
seg895=$(pgseg JS-895-class-deeper)
r895=$(echo "$seg895" | grep -o 'gw title: C895:.*' | tail -1)
own895=$(echo "$seg895" | grep -c 'class change, the box restyled in place')
echo "  JS-895-class-deeper: ${r895:-no result} (gw title: C895: right); $own895 changes answered on the element alone (exactly the 16 that have only a rule of their own)"
[ "$r895" = "gw title: C895: right" ] && [ "$own895" -eq 16 ] || fail "class changes that reach deeper elements"
# QC 896: follow-ups to 893-895 (complex :is()/:where() arguments, nested
# rules behind string braces, [|class~=..], twin <style> disable,
# :first-of-type without a tag)
r896=$(pgseg QC-896-followups | grep -o 'gw title: QC896:.*' | tail -1)
echo "  QC-896-followups: ${r896:-no result} (gw title: QC896: 7/7)"
[ "$r896" = "gw title: QC896: 7/7" ] || fail "QC 896 follow-ups to 893-895"
# Unit 897: corrections to the QC patches 889 and 896
r897=$(pgseg JS-897-corrections | grep -o 'gw title: C897:.*' | tail -1)
b897=$(pgseg JS-897-brackets | grep -o 'gw title: B897:.*' | tail -1)
echo "  JS-897: ${r897:-no result} (gw title: C897: 7/7); ${b897:-no result} (gw title: B897: right)"
[ "$r897" = "gw title: C897: 7/7" ] && [ "$b897" = "gw title: B897: right" ] || fail "corrections to the QC patches 889 and 896"
# unit 898: an element without a box is taken out from before one that a + or ~ rule styles for it
r898=$(pgseg JS-898-hidden-sibling | grep -o 'gw title: H898:.*' | tail -1)
echo "  JS-898-hidden-sibling: ${r898:-no result} (gw title: H898: 80/80)"
[ "$r898" = "gw title: H898: 80/80" ] || fail "a hidden element taken out before a sibling rule's element"
# unit 902: blocks in and out beside the boxes of ::before and ::after
r902=$(pgseg JS-902-generated | grep -o 'gw title: C902:.*' | tail -1)
echo "  JS-902-generated: ${r902:-no result} (gw title: C902: 224/224)"
[ "$r902" = "gw title: C902: 224/224" ] || fail "a block in or out beside a ::before or ::after"
n902=$(pgseg JS-902-generated | grep -c 'LIFE rebuild local: blocks placed')
echo "  JS-902-generated: $n902 blocks placed alone (12 or more)"
[ "$n902" -ge 12 ] || fail "a block beside a clearfix has its whole parent built again"
# unit 904: many selectors in one query, against the same ones asked one by one; and what 132 cost for three elements
r904=$(pgseg JS-904-many-selectors | grep -o 'gw title: Q904:.*' | tail -1)
echo "  JS-904-many-selectors: ${r904:-no result} (gw title: Q904: 300/300)"
[ "$r904" = "gw title: Q904: 300/300" ] || fail "many selectors in one query"
c904=$(pgseg JS-904-many-selectors | sed -n 's/.*904 COST 1 found, \([0-9.]*\) ms.*/\1/p' | tail -1)
echo "  JS-904-many-selectors: ${c904:-no} ms a call of 132 selectors for 3 elements (under 0.2; 0.32 before)"
awk -v c="${c904:-9}" 'BEGIN{exit !(c<0.2)}' || fail "132 selectors asked of three elements are slow"
# unit 906: frames with a <template> that are left while they load. The browser crashed (libdom ended the document twice), so without the fix this page and what comes after it in its run are missing
r906=$(pgseg NET-js-906-left-loading | grep -o 'gw title: L906:.*' | tail -1)
echo "  NET-js-906-left-loading: ${r906:-no result} (gw title: L906: 12/12)"
[ "$r906" = "gw title: L906: 12/12" ] || fail "a document with a template, left while it loads"
# unit 907: a space after a float whose width nobody had measured (INT_MAX) was added to a line's smallest width
r907=$(pgseg JS-907-overflow | grep -o 'gw title: C907:.*' | tail -1)
echo "  JS-907-overflow: ${r907:-no result} (gw title: C907: 4/4)"
[ "$r907" = "gw title: C907: 4/4" ] || fail "an unmeasured space after a float"
# unit 908: a block keeps its height when a script changes what is in it (and trials 715 and 735 of JS-882-random)
r908=$(pgseg JS-908-block-height | grep -o 'gw title: C908:.*' | tail -1)
echo "  JS-908-block-height: ${r908:-no result} (gw title: C908: 17/17)"
[ "$r908" = "gw title: C908: 17/17" ] || fail "a block keeps a wrong height after a script's change"
# unit 909: what real sites threw here and not in Chromium: a frame's first document, storage.getDirectory, connection's events
r909=$(pgseg JS-909-exceptions | sed -n 's/.*\(C909: [0-9]*\/[0-9]* passed\).*/\1/p' | tail -1)
echo "  JS-909-exceptions: ${r909:-no result} (C909: 32/32 passed)"
pgseg JS-909-exceptions | grep -o '\[js\] C909 FAIL.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r909" = "C909: 32/32 passed" ] || fail "exceptions of real sites (JS-909-exceptions)"
# unit 913: a page of more than 256 contents, and what is loaded after them
r913=$(pgseg NET-js-913 | grep -o 'gw title: L913:.*' | tail -1)
echo "  NET-js-913 (JS-913-many-contents): ${r913:-no result} (gw title: L913: 9/9)"
pgseg NET-js-913 | grep -o '\[js\] L913 BAD.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r913" = "gw title: L913: 9/9" ] || fail "a page of more than 256 contents, and what is loaded after them (JS-913-many-contents)"
# unit 914: the scripts of a page that has been left
r914=$(pgseg NET-js-914 | grep -o 'gw title: L914:.*' | tail -1)
echo "  NET-js-914 (JS-914-left-running): ${r914:-no result} (gw title: L914: 11/11)"
pgseg NET-js-914 | grep -o '\[js\] L914 BAD.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r914" = "gw title: L914: 11/11" ] || fail "the scripts of a page that has been left (JS-914-left-running)"
# unit 915: textContent and its observers
r915=$(pgseg NET-js-915 | grep -o 'gw title: L915:.*' | tail -1)
echo "  NET-js-915 (JS-915-text-observed): ${r915:-no result} (gw title: L915: 16/16)"
pgseg NET-js-915 | grep -o '\[js\] L915 BAD.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r915" = "gw title: L915: 16/16" ] || fail "textContent and its observers (JS-915-text-observed)"
# unit 916: frames that are taken out of the page
r916=$(pgseg NET-js-916 | grep -o 'gw title: L916:.*' | tail -1)
echo "  NET-js-916 (JS-916-frames-taken-out): ${r916:-no result} (gw title: L916: 18/18)"
pgseg NET-js-916 | grep -o '\[js\] L916 BAD.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r916" = "gw title: L916: 18/18" ] || fail "frames that are taken out of the page (JS-916-frames-taken-out)"
# unit 919: flex containers of more than 512 items
r919=$(pgseg NET-js-919 | grep -o 'gw title: L919:.*' | tail -1)
echo "  NET-js-919 (JS-919-many-items): ${r919:-no result} (gw title: L919: 28/28)"
pgseg NET-js-919 | grep -o '\[js\] L919 BAD.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r919" = "gw title: L919: 28/28" ] || fail "flex containers of more than 512 items (JS-919-many-items)"
# unit 920: many requests, messages and changes at once
r920=$(pgseg NET-js-920 | grep -o 'gw title: L920:.*' | tail -1)
echo "  NET-js-920 (JS-920-many-at-once): ${r920:-no result} (gw title: L920: 13/13)"
pgseg NET-js-920 | grep -o '\[js\] L920 BAD.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r920" = "gw title: L920: 13/13" ] || fail "many requests, messages and changes at once (JS-920-many-at-once)"
# unit 922: what a script's changes left wrong, most of it in shadow hosts
r922=$(pgseg JS-922-left-over | grep -o 'gw title: C922:.*' | tail -1)
echo "  JS-922-left-over: ${r922:-no result} (gw title: C922: 30/30)"
[ "$r922" = "gw title: C922: 30/30" ] || fail "a light child in or out of a slot (JS-922-left-over)"
n922=$(pgseg JS-922-left-over | grep -c 'the host built again whole')
echo "  JS-922-left-over: $n922 host rebuilds for the changes that draw (5)"
[ "$n922" = 5 ] || fail "a shadow host built again for a light child that is not drawn"
s922=$(pgseg JS-922-shadow-random | grep -o 'gw title: L922:.*' | tail -1)
echo "  JS-922-shadow-random: ${s922:-no result} (gw title: L922: 120/120)"
[ "$s922" = "gw title: L922: 120/120" ] || fail "a changed shadow host is not like one built anew (JS-922-shadow-random)"
# unit 924: ... and the second attempt is made after 3 s (its count was not set: 6 s, or never)
r924=$(grep -aoh 'no connection in [0-9]* ms, attempt [0-9]*' "$q873/ux0:data/VitaBrowser/netsurf.log" 2>/dev/null | head -1)
echo "  JS-873-late: ${r924:-no second attempt} (no connection in 3000 ms or a little more, attempt 2)"
echo "$r924" | grep -q '^no connection in 3[0-4][0-9][0-9] ms, attempt 2$' || fail "the second connection attempt is not made after 3 s"
# unit 923: the C selector matcher against the JS oracle (each selector
# asked as written and with :not(:lang(zz-nolang)), which C refuses),
# and the same in quirks mode in a frame
r923=$(pgseg JS-923-selector-c | grep -o 'gw title: C923:.*' | tail -1)
echo "  JS-923-selector-c: ${r923:-no result} (gw title: C923: 16529/16529 frame: Q923Q: 55/55)"
awk -v r="${r923:-}" 'BEGIN{ n=split(r,a," "); ok=1; if(n<7||a[4]!~/^[0-9]+\/[0-9]+$/) ok=0; else {split(a[4],b,"/"); if(b[1]!=b[2]||b[1]+0<2000) ok=0;} if(a[5]!="frame:"||a[6]!="Q923Q:"||a[7]!="55/55") ok=0; exit !(ok) }' || fail "C selector matcher disagrees with the JS oracle"
f923=$(pgseg JS-923-first-match | grep -o 'gw title: L923:.*' | tail -1)
echo "  JS-923-first-match: ${f923:-no result} (gw title: L923: 392/392)"
[ "$f923" = "gw title: L923: 392/392" ] || fail "querySelector does not give the first match, or null (JS-923-first-match)"
# unit 928: a page that goes on coming while a script in it waits for a style sheet
r928=$(pgseg NET-js-928 | grep -o 'gw title: L928:.*' | tail -1)
echo "  NET-js-928 (httpd.py /grow-page): ${r928:-no result} (gw title: L928: 8500/8500 lines, 8505 elements)"
[ "$r928" = "gw title: L928: 8500/8500 lines, 8505 elements" ] || fail "a page that goes on coming while a script in it waits (/grow-page)"
# unit 929: a script measures while the first boxes are being made
r929=$(pgseg JS-929-build-cut-short | grep -o 'gw title: L929:.*' | tail -1)
echo "  JS-929-build-cut-short: ${r929:-no result} (gw title: L929: 6/6)"
pgseg JS-929-build-cut-short | grep -o '\[js\] L929 BAD.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r929" = "gw title: L929: 6/6" ] || fail "a script measures while the first boxes are being made (JS-929-build-cut-short)"
# unit 930: MutationObserver.takeRecords(), a record's siblings, replaceChild
r930=$(pgseg JS-930-take-records | grep -o 'gw title: L930:.*' | tail -1)
s930=$(pgseg NET-js-930 | grep -o 'gw title: L930:.*' | tail -1)
echo "  JS-930-take-records: ${r930:-no result} (gw title: L930: 73/73); NET-js-930 (JS-930-replace-frames): ${s930:-no result} (gw title: L930: 23/23)"
{ pgseg JS-930-take-records; pgseg NET-js-930; } | grep -o '\[js\] L930 BAD.*' | head -8 | cut -c1-300 | sed 's/^/  /' || true
[ "$r930" = "gw title: L930: 73/73" ] || fail "takeRecords() and a record's siblings (JS-930-take-records)"
[ "$s930" = "gw title: L930: 23/23" ] || fail "replaceChild, and the records of frames and other observers (JS-930-replace-frames)"
# Unit 931: closures over functions stopped at an await or a yield, after collections (values are Chromium's; without the fix: a crash)
r931=$(pgseg JS-931-suspended | grep -o 'gw title: L931.*' | tail -1)
echo "  JS-931-suspended: ${r931:-no result} (gw title: L931: 18/18)"
pgseg JS-931-suspended | grep -o 'BAD931 .*' | sort -u | head -9 | cut -c1-300 | sed 's/^/  /' || true
[ "$r931" = "gw title: L931: 18/18" ] || fail "closures over suspended functions"
# unit 932: elements taken out of the page are freed, and none that is still needed
r932=$(pgseg JS-932-removed-elements | grep -o 'gw title: L932:.*' | tail -1)
n932=$(pgseg NET-js-932 | grep -o 'gw title: L932R:.*' | tail -1)
f932=$(pgseg JS-932-removed-elements | sed -n 's/.*LIFE wrappers: .* outside the page, \([0-9]*\) freed.*/\1/p' | awk '{ n += $1 } END { print n + 0 }')
echo "  JS-932-removed-elements: ${r932:-no result} (gw title: L932: 28/28), $f932 elements freed (20000 or more); NET-js-932 (JS-932-random): ${n932:-no result} (gw title: L932R: all of 4370 nodes 10036 looks)"
[ "$r932" = "gw title: L932: 28/28" ] || fail "elements scripts can still reach are kept whole (JS-932-removed-elements)"
[ "$f932" -ge 20000 ] || fail "elements taken out of the page are freed (JS-932-removed-elements)"
[ "$n932" = "gw title: L932R: all of 4370 nodes 10036 looks" ] || fail "random changes with elements freed in between (JS-932-random)"
# unit 933: crypto.subtle: published vectors, and the calls libraries make, in the page and in a worker
v933=$(pgseg NET-js-933v | grep -o 'gw title: L933V: [0-9]*/[0-9]*' | tail -1)
u933=$(pgseg NET-js-933u | grep -o 'gw title: L933: .*' | tail -1)
echo "  NET-js-933v (JS-933-vectors): ${v933:-no result} (gw title: L933V: 41/41); NET-js-933u (JS-933-usual): ${u933:-no result} (gw title: L933: page 66/66, worker 66/66)"
[ "$v933" = "gw title: L933V: 41/41" ] || fail "crypto.subtle against published vectors (JS-933-vectors)"
[ "$u933" = "gw title: L933: page 66/66, worker 66/66" ] || fail "crypto.subtle as libraries call it (JS-933-usual)"
# Unit 935: attributes changed alone in a turn, broken pictures and new addresses (values are Chromium's; before: 41/51 and 4/26)
for p935 in "a L935: 51/51" "p L935P: 26/26"; do
	r935=$(pgseg NET-js-935${p935%% *} | grep -o 'gw title: L935.*' | tail -1)
	echo "  NET-js-935${p935%% *}: ${r935:-no result} (gw title: ${p935#* })"
	pgseg NET-js-935${p935%% *} | grep -o 'BAD935P* .*' | sort -u | head -9 | cut -c1-300 | sed 's/^/  /' || true
	[ "$r935" = "gw title: ${p935#* }" ] || fail "attributes and pictures changed by a script (935${p935%% *})"
done
# Unit 936: very deep trees, parsed and built by scripts (depths and places are Chromium's; before: 21/37 and 20 s)
r936=$(pgseg NET-js-936 | grep -o 'gw title: L936.*' | tail -1)
echo "  NET-js-936: ${r936:-no result} (gw title: L936: 37/37)"
pgseg NET-js-936 | grep -o 'R936 BAD .*' | sort -u | head -9 | cut -c1-300 | sed 's/^/  /' || true
[ "$r936" = "gw title: L936: 37/37" ] || fail "very deep trees (JS-936-deep)"

# Unit 938: elements that were used in 41 ways and forgotten are freed (before: 27), and what is still to work does (Chromium: the same)
# (m: also after a frame of 20000 elements, whose number the next collection waited for)
for p938 in "g L938: 41/41" "k L938K: 19/19" "m L938M: 1 freed"; do
	r938=$(pgseg NET-js-938${p938%% *} | grep -o 'gw title: L938.*' | tail -1)
	echo "  NET-js-938${p938%% *}: ${r938:-no result} (gw title: ${p938#* })"
	[ "$r938" = "gw title: ${p938#* }" ] || fail "elements let go, or kept (938${p938%% *})"
done
# Unit 939: values after collections in 24 kinds of script; two of them unregister tokens that were never freed (Chromium: the same)
r939=$(pgseg NET-js-939 | grep -o 'gw title: L939.*' | tail -1)
echo "  NET-js-939: ${r939:-no result} (gw title: L939: 24/24)"
[ "$r939" = "gw title: L939: 24/24" ] || fail "what the script engine collects (JS-939-collect)"
# Unit 941: listeners of a page while frames come and go (Chromium: the same)
r941=$(pgseg NET-js-941 | grep -o 'gw title: L941.*' | tail -1)
echo "  NET-js-941: ${r941:-no result} (gw title: L941: 11/11)"
[ "$r941" = "gw title: L941: 11/11" ] || fail "listeners of a page with frames (JS-941-frame-listeners)"
# Unit 942: what a turn of scripts causes, once (Chromium: the same values)
r942=$(pgseg JS-942-batches | grep -o 'gw title: L942.*' | tail -1)
n942=$(pgseg JS-942-batches | grep -c 'inside a subtree built whole earlier in the batch, nothing more')
echo "  JS-942-batches: ${r942:-no result} (gw title: L942: 17/17), $n942 batches with changes already covered (1 or more)"
[ "$r942" = "gw title: L942: 17/17" ] || fail "attributes, child lists and custom elements in a batch (JS-942-batches)"
[ "$n942" -ge 1 ] || fail "changes in a block that was built again are not left out (JS-942-batches)"
# Unit 943: a class on <html> that changes a few boxes only (Chromium: the same values)
r943=$(pgseg JS-943-scroll-lock | grep -o 'gw title: L943.*' | tail -1)
n943=$(pgseg JS-943-scroll-lock | grep -c 'boxes took their new style where they are')
echo "  JS-943-scroll-lock: ${r943:-no result} (gw title: L943: 44/44), $n943 restyles in place (20 or more)"
[ "$r943" = "gw title: L943: 44/44" ] || fail "a class on the root element (JS-943-scroll-lock)"
[ "$n943" -ge 20 ] || fail "a scroll lock builds the page again (JS-943-scroll-lock)"
# Unit 944: scripts that measure between style sheets, in the parse (Chromium: the same values)
r944=$(pgseg JS-944-sheets-in-the-parse | grep -o 'gw title: L944.*' | tail -1)
n944=$(pgseg JS-944-sheets-in-the-parse | grep -c 'LIFE early boxes: made anew' || true)
w944=$(pgseg JS-944-sheets-in-the-parse | grep -c 'do not hold this cascade, every element walked' || true)
echo "  JS-944-sheets-in-the-parse: ${r944:-no result} (gw title: L944: 15/15), boxes made anew $n944 times (3 or fewer), all elements walked $w944 times (0)"
[ "$r944" = "gw title: L944: 15/15" ] || fail "measuring between style sheets (JS-944-sheets-in-the-parse)"
[ "$n944" -le 3 ] || fail "each style sheet in the parse builds the page again (JS-944-sheets-in-the-parse)"
[ "$w944" = 0 ] || fail "early boxes that stayed: their style sheets are forgotten (JS-944-sheets-in-the-parse)"
# Unit 945: rules for <html> itself, by a class and by a sheet (Chromium: the same values)
r945=$(pgseg JS-945-root-style | grep -o 'gw title: L945.*' | tail -1)
n945=$(pgseg JS-945-root-style | grep -c 'LIFE rebuild local: .* scoped to' || true)
echo "  JS-945-root-style: ${r945:-no result} (gw title: L945: 66/66), $n945 scoped walks (40 or more)"
[ "$r945" = "gw title: L945: 66/66" ] || fail "rules for the root element (JS-945-root-style)"
[ "$n945" -ge 40 ] || fail "a rule for the root element cascades every element (JS-945-root-style)"
# Unit 946: :lang(), selectors that are none and hex escapes beside + and ~ (Chromium: the same values)
r946=$(pgseg JS-946-read-selectors | grep -o 'gw title: L946.*' | tail -1)
n946=$(pgseg JS-946-read-selectors | grep -c 'LIFE rebuild local: conservative sheet' || true)
echo "  JS-946-read-selectors: ${r946:-no result} (gw title: L946: 25/25), $n946 sheets not read (1: the invalid part of an :is())"
[ "$r946" = "gw title: L946: 25/25" ] || fail ":lang(), invalid selectors or hex escapes (JS-946-read-selectors)"
[ "$n946" -le 1 ] || fail "the sibling check gives up on a sheet (JS-946-read-selectors)"
# Unit 947: pictures that fail or arrive late (Chromium: the same values)
r947=$(pgseg JS-947-pictures-late | grep -o 'gw title: L947.*' | tail -1)
echo "  JS-947-pictures-late: ${r947:-no result} (gw title: L947: 30/30)"
[ "$r947" = "gw title: L947: 30/30" ] || fail "text of broken pictures, or the size of one that was there (JS-947-pictures-late)"
# Unit 948: pictures cut off by leaving their page: the next page gets its connections, no bitmap stays
r948=$(pgseg JS-948-pictures-cut | grep -o 'gw title: L948.*' | tail -1)
# the largest rise from a count to a later one (unit 952: it was the highest less
# the lowest, and the bitmaps of the pages before go in the middle of this one)
b948=$(pgseg JS-948-pictures-cut | grep -o 'bitmaps\[page done\]: [0-9]*' | sed 's/.*: //' | awk 'NR == 1 || $1 < lo { lo = $1 } $1 - lo > up { up = $1 - lo } { v = $1 } NR == 1 { f = $1 } END { print NR ? up + 0 : 999, f + 0, v + 0 }')
set -- $b948; g948=${1:-999}
echo "  JS-948-pictures-cut: ${r948:-no result} (gw title: L948: ok), bitmaps at first ${2:-?}, at last ${3:-?}, largest rise $g948 (12 or less)"
[ "$r948" = "gw title: L948: ok" ] || fail "pictures of a page that was left hold the connections (JS-948-pictures-cut)"
[ "$g948" -le 12 ] || fail "bitmaps of pictures cut off stay (JS-948-pictures-cut)"
# Unit 951: a <select> in a flex box that is restyled (Chromium: 14/14); the whole page was built again
r951=$(pgseg JS-951-select-in-flex | grep -o 'gw title: L951.*' | tail -1)
n951=$(pgseg JS-951-select-in-flex | grep -c 'declined (restyled flex or grid box holds controls' || true)
echo "  JS-951-select-in-flex: ${r951:-no result} (gw title: L951: 14/14), whole rebuilds for the control $n951 (0)"
[ "$r951" = "gw title: L951: 14/14" ] || fail "a select in a restyled flex box (JS-951-select-in-flex)"
[ "$n951" -eq 0 ] || fail "a select has the whole page built again (JS-951-select-in-flex)"
# Unit 952: new FormData(form) as the form would be sent (Chromium: 21/21)
r952=$(pgseg JS-952-formdata | grep -o 'gw title: L952.*' | tail -1)
echo "  JS-952-formdata: ${r952:-no result} (gw title: L952: 21/21)"
[ "$r952" = "gw title: L952: 21/21" ] || fail "new FormData(form) (JS-952-formdata)"
# Unit 953: the text of a <style> changed by a script (Chromium: 81/81); each step is compared with the page built again
r953=$(pgseg JS-953-style-text | grep -o 'gw title: L953.*' | tail -1)
n953=$(pgseg JS-953-style-text | grep -c 'selector subject(s) of the rules that differ' || true)
echo "  JS-953-style-text: ${r953:-no result} (gw title: L953: 81/81), $n953 changes looked at by their rules (30 or more)"
[ "$r953" = "gw title: L953: 81/81" ] || fail "a style element with other text (JS-953-style-text)"
[ "$n953" -ge 30 ] || fail "a style element with other text cascades every element (JS-953-style-text)"
# Unit 954: attributes, classes and focus of a frame (Chromium: 50/50); the whole page was built again
r954=$(pgseg JS-954-frame-attributes | grep -o 'gw title: L954.*' | tail -1)
n954=$(pgseg JS-954-frame-attributes | grep -c "a frame's change restyles nothing" || true)
d954=$(pgseg JS-954-frame-attributes | grep -c 'declined (restyled flex or grid box holds controls' || true)
echo "  JS-954-frame-attributes: ${r954:-no result} (gw title: L954: 50/50), $n954 answered with nothing (20 or more), whole rebuilds for the frame $d954 (6 at most)"
[ "$r954" = "gw title: L954: 50/50" ] || fail "attributes of a frame (JS-954-frame-attributes)"
[ "$n954" -ge 20 ] || fail "a frame's title is not seen to change nothing (JS-954-frame-attributes)"
[ "$d954" -le 6 ] || fail "a frame has the whole page built again (JS-954-frame-attributes)"
# Unit 955: observers of sizes and of what is in view (Chromium: the same numbers)
for p955 in "resize L955R: 50/50" "intersection L955I: 38/38" "site L955S: 4/4"; do
	n955="JS-955-${p955%% *}"; w955="gw title: ${p955#* }"
	r955=$(pgseg "$n955" | grep -o 'gw title: L955.*' | tail -1)
	echo "  $n955: ${r955:-no result} ($w955)"
	[ "$r955" = "$w955" ] || fail "ResizeObserver and IntersectionObserver ($n955)"
done
# Unit 956: rules after braces that are none, and after <!-- --> (Chromium: 50/50)
r956=$(pgseg JS-956-css-text | grep -o 'gw title: L956.*' | tail -1)
echo "  JS-956-css-text: ${r956:-no result} (gw title: L956: 50/50)"
[ "$r956" = "gw title: L956: 50/50" ] || fail "rules after url(a}b), strings, <!-- --> or an empty @font-face (JS-956-css-text)"
# Unit 957: a :has() is asked again only when a change can reach it: 91 answers right after a change (Chromium: the same),
# and of 28 tests at most half are asked for a <p> added, given an attribute and removed (before: all)
r957=$(pgseg JS-957-has-reach | grep -o 'gw title: L957.*' | tail -1)
n957=$(pgseg JS-957-has-reach | sed -n '/L957 marks begin/,/L957 marks end/p' | grep -o 'LIFE has: [0-9]* of [0-9]* :has() tests asked' | awk '{ n++; if ($3 * 2 > $5) bad++ } END { print (n >= 100 && !bad) ? "few" : "too many (" bad + 0 " of " n + 0 ")" }')
echo "  JS-957-has-reach: ${r957:-no result}, asked again: $n957 (gw title: L957: 91/91, few)"
[ "$r957" = "gw title: L957: 91/91" ] && [ "$n957" = few ] || fail "a :has() after a change, or asked too often (JS-957-has-reach)"
# Unit 959: a page's kept layouts go by its own web fonts: 9 answers (Chromium: the same), and after a frame got its font,
# and after faces the page does not use, a change keeps the 200 items (before: laid out again)
r959=$(pgseg JS-959-font-scope | grep -o 'gw title: L959.*' | tail -1)
k959=$(pgseg JS-959-font-scope | grep -oE 'L959 (two|three) (begin|end)|LIFE layout kept: .*\(960x[0-9]*\)' | awk '/begin/ { on = 1; next } / end/ { on = 0; next } on { n++; if ($7 + 0 >= 3000) k++ } END { print (n >= 2 && k == n) ? "kept" : "laid out again (" k + 0 " of " n + 0 ")" }')
echo "  JS-959-font-scope: ${r959:-no result}, $k959 (gw title: L959: 9/9, kept)"
[ "$r959" = "gw title: L959: 9/9" ] && [ "$k959" = kept ] || fail "a frame's web fonts and the page's layout (JS-959-font-scope)"
# Unit 960: pictures from cut off and absurd files are drawn or left out, 16 answers (Chromium: the same); two GIFs with a frame and no picture ended the browser
r960=$(pgseg JS-960-cut-files | grep -o 'gw title: L960.*' | tail -1)
echo "  JS-960-cut-files: ${r960:-no result} (gw title: L960: 16/16)"
pgseg JS-960-cut-files | grep -o 'L960 BAD.*' | head -5 | cut -c1-200 | sed 's/^/  /' || true
[ "$r960" = "gw title: L960: 16/16" ] || fail "pictures from cut off files (JS-960-cut-files)"
# Unit 961: random calls to everything a page can call, three seeds of 600 steps, and a page for each fault they found
for s961 in 1 2 3; do
	r961=$(pgseg JS-961-s$s961 | grep -o 'gw title: L961:.*' | tail -1)
	echo "  JS-961-s$s961: ${r961:-no result} (gw title: L961: seed $s961 done, 600 steps)"
	[ "$r961" = "gw title: L961: seed $s961 done, 600 steps" ] || fail "random calls to what a page can call, seed $s961 (JS-961-calls)"
done
for t961 in "found|L961F: 18/18|the lists of the DOM are not arrays" "grid|L961G: 6/6|a line of a grid given on one side" "attrnode|L961A: 5/5|setAttribute on what is no element" "clone|L961C: 2/2|a template in its own content" "event|L961E: 5/5|an event called without new" "media|L961M: done|random media queries"; do
	p961=${t961%%|*}; w961=${t961#*|}; w961=${w961%|*}
	r961=$(pgseg JS-961-$p961 | grep -o 'gw title: L961.*' | tail -1)
	echo "  JS-961-$p961: ${r961:-no result} (gw title: $w961)"
	[ "$r961" = "gw title: $w961" ] || fail "${t961##*|} (JS-961-$p961)"
done
# Unit 962: one browser, 20 pages three times over, back and forward in between: the third round needs what the second did
# (0.5 MiB more; before: 66 MiB more, and a picture kept for each page)
side_wait session962
grep '^gate:' "$OUT/session962.log" | sed 's/^/  session: /' || true
grep -q '^gate: PASS$' "$OUT/session962.log" || fail "one browser, 20 pages three times over (tools/vita-sim/session.py)"
# Unit 963: no rule is lost after a value with a ; } or ! in a string, comment or url(), and text fields without a font size: 25 answers (Chromium: the same)
r963=$(pgseg JS-963-sheets | grep -o 'gw title: L963.*' | tail -1)
echo "  JS-963-sheets: ${r963:-no result} (gw title: L963: 25/25)"
pgseg JS-963-sheets | grep -o 'L963 BAD.*' | head -5 | cut -c1-200 | sed 's/^/  /' || true
[ "$r963" = "gw title: L963: 25/25" ] || fail "values with a ; } or ! in a string, and text fields without a font size (JS-963-sheets)"
# Unit 964: script files that arrive when the page is there; the fields stay those of its boxes. One browser: the page, text
# typed by hand and sent, sent by script, then the end. The build before went down on the way (fields freed under their boxes)
r964=$(pgseg JS-964-late-script | grep -o 'gw title: L964.*' | tail -1)
echo "  JS-964-late-script: ${r964:-no result} (gw title: L964: 8/8)"
pgseg JS-964-late-script | grep -o 'L964 FAIL.*' | head -5 | cut -c1-200 | sed 's/^/  /' || true
[ "$r964" = "gw title: L964: 8/8" ] || fail "form fields and a late script (JS-964-late-script)"
L9="$OUT/late964"
side_wait late964
lrc=$(cat "$L9/rc" 2>/dev/null || echo 99)
l964=$(grep -ho 'gw title: L964: .*' "$L9/ux0:data/VitaBrowser/log.txt" 2>/dev/null | uniq | sed 's/gw title: L964: //; s/$/,/' | tr '\n' ' ')
echo "  one browser, typed and sent: exit $lrc, ${l964:-no result}(8/8, 1/1 typed, 1/1 set)"
grep -ho 'L964 FAIL.*' "$L9/ux0:data/VitaBrowser/netsurf.log" 2>/dev/null | sort -u | head -5 | cut -c1-200 | sed 's/^/  /' || true
[ "$lrc" -eq 0 ] && [ "$l964" = "8/8, 1/1 typed, 1/1 set, " ] || \
	fail "a page with a form and late scripts is typed in, sent and left (late964)"
# Unit 965: :required / :optional / :read-only / :read-write / :placeholder-shown by Chromium's answers, and :not() in
# :not(), 24 deep in a sheet: five class changes took 20 s (each level was read twice)
for t965 in "formstate|L965F: 98/98|the state of form fields in selectors" "notnot|L965N: 100/100|:not() in :not()"; do
	p965=${t965%%|*}; w965=${t965#*|}; w965=${w965%|*}
	r965=$(pgseg JS-965-$p965 | grep -o 'gw title: L965.*' | tail -1)
	echo "  JS-965-$p965: ${r965:-no result} (gw title: $w965)"
	pgseg JS-965-$p965 | grep -o 'BAD965.*' | head -5 | cut -c1-200 | sed 's/^/  /' || true
	[ "$r965" = "gw title: $w965" ] || fail "${t965##*|} (JS-965-$p965)"
done
# Unit 966: an element put in or taken out beside others under sibling rules: what the rules reach is styled again alone,
# and all ends as in a copy built anew: 20 cases, 36 random changes, 240 random changes under random chains of + and ~
for t966 in "local|L966: 20/20" "random|L966R: 36/36" "chains|L966C: 240/240"; do
	p966=${t966%%|*}
	r966=$(pgseg JS-966-$p966 | grep -o 'gw title: L966.*' | tail -1)
	echo "  JS-966-$p966: ${r966:-no result} (gw title: ${t966#*|})"
	pgseg JS-966-$p966 | grep -o 'L966C FAIL.*' | sort -u | head -3 | cut -c1-200 | sed 's/^/  /' || true
	[ "$r966" = "gw title: ${t966#*|}" ] || fail "a change beside sibling rules is not like one built anew (JS-966-$p966)"
done
h966=$(pgseg JS-966-local | grep -c 'sibling rule may reach' || true)
w966=$(pgseg JS-966-local | grep -c 'child-list change: the parent, built again whole' || true)
echo "  JS-966-local: $h966 times styled alone (4), $w966 times the parent built whole (0)"
[ "$h966" = 4 ] && [ "$w966" = 0 ] || fail "a sibling rule builds the whole parent (JS-966-local)"
# Unit 970: a child with display: contents put into a flex box while an earlier change of the batch still waits for its layout. The
# browser ended (a line of text lay bare in the flex box); 10 cases, each like a copy built at once
r970=$(pgseg JS-970-bare-item | grep -o 'gw title: L970: .*' | tail -1)
g970=$(pgseg JS-970-bare-item | grep -c 'flex item built where it cannot be placed' || true)
k970=$(pgseg JS-970-bare-item | grep -c 'LIFE rebuild local: kept box normalised' || true)
echo "  JS-970-bare-item: ${r970:-no result} (gw title: L970: 20/20); given up $g970 (5 or more), the box put in order $k970 (as often)"
[ "$r970" = "gw title: L970: 20/20" ] && [ "${g970:-0}" -ge 5 ] && [ "${k970:-0}" -ge "$g970" ] || fail "a display: contents child in a flex box, with a layout waiting"
# Unit 971: the attribute is what the page wrote, the state is what the control shows; Attr nodes and
# customElements.define by Chromium's answers
for t971 in "defattr|L971: 84/84|attributes and state are separate" "attrs|L971A: 41/41|Attr nodes, element names, a field whose type changes" "domgaps|L971G: 27/27|getAttributeNode and customElements.define"; do
	p971=${t971%%|*}; w971=${t971#*|}; w971=${w971%|*}
	r971=$(pgseg JS-971-$p971 | grep -o 'gw title: L971.*' | tail -1)
	echo "  JS-971-$p971: ${r971:-no result} (gw title: $w971)"
	[ "$r971" = "gw title: $w971" ] || fail "${t971##*|} (JS-971-$p971)"
done
# Unit 972: a small change in a flex or grid box restyles what it reaches, not the whole box: 37 cases and 48 random
# changes, each like a copy built at once (bare text: JS-972-text, with unit 973)
for t972 in "local|L972: 37/37" "random|L972R: 48/48" "timing|L972 timing: done"; do
	p972=${t972%%|*}
	r972=$(pgseg JS-972-$p972 | grep -o 'gw title: L972.*' | tail -1)
	echo "  JS-972-$p972: ${r972:-no result} (gw title: ${t972#*|})"
	pgseg JS-972-$p972 | grep -o 'L972R FAIL.*' | sort -u | head -3 | cut -c1-200 | sed 's/^/  /' || true
	[ "$r972" = "gw title: ${t972#*|}" ] || fail "a small change in a flex or grid box is not like one built anew (JS-972-$p972)"
done
h972=$(pgseg JS-972-local | grep -c "a flex box's items in or out" || true)
s972=$(pgseg JS-972-local | grep -c 'sibling rule may reach' || true)
w972=$(pgseg JS-972-local | grep -c 'the box built again whole' || true)
echo "  JS-972-local: $h972 times placed alone (8+, before: 0), $s972 times a sibling rule restyled alone (5+, before: 4), $w972 times the box built whole (2 at most, before: 9)"
[ "$h972" -ge 8 ] && [ "$s972" -ge 5 ] && [ "$w972" -le 2 ] || fail "a flex or grid box is built again whole for a small change (JS-972-local)"
# Unit 973: a block filled anew with an inline flex box that holds bare text ended the browser (every build tested, 849 on)
r973=$(pgseg JS-973-inline-flex | grep -o 'gw title: L973: .*' | tail -1)
echo "  JS-973-inline-flex: ${r973:-no result} (gw title: L973: 10/10)"
[ "$r973" = "gw title: L973: 10/10" ] || fail "an inline flex box with bare text put into a page"
# Unit 972's page for bare text in and beside flex and grid boxes: 105 changes; it needs 973 too
r972t=$(pgseg JS-972-text | grep -o 'gw title: L972T: .*' | tail -1)
echo "  JS-972-text: ${r972t:-no result} (gw title: L972T: 105/105)"
pgseg JS-972-text | grep -o 'BAD972 .*' | sort -u | head -3 | cut -c1-200 | sed 's/^/  /' || true
[ "$r972t" = "gw title: L972T: 105/105" ] || fail "bare text in a flex or grid box after a small change (JS-972-text)"
# Unit 975: no sum with the width of a box that has none yet, no page ends the browser with such a box, and a Range's
# rectangles are its text's: in display: contents, over lines, with white space the page does not show
for t975 in "range|L975: 50/50" "lines|L975W: 47/47" "random|R975: seed 1 done" "probe-margin|975-margin: 20" "probe-padding|975-padding: 212" "le25|ok JS-975-le25"; do
	p975=${t975%%|*}
	r975=$(pgseg JS-975-$p975 | grep -o 'gw title: .*975.*' | tail -1)
	echo "  JS-975-$p975: ${r975:-no result} (gw title: ${t975#*|})"
	pgseg JS-975-$p975 | grep -o 'L975 FAIL .*' | sort -u | head -5 | cut -c1-200 | sed 's/^/  /' || true
	[ "$r975" = "gw title: ${t975#*|}" ] || fail "widths not known yet, or the rectangles of a Range (JS-975-$p975)"
done
u975=$(grep -c 'LAYOUT box without a width' "$R/netsurf.log" || true)
echo "  boxes the layout gave no width, on all pages: $u975 (0)"
[ "${u975:-1}" = 0 ] || fail "a box without a width in the layout"
# 3,810 ranges with Chromium's rectangles (unit 825's page): 120 were right before; what is left: DOC975
r825=$(pgseg JS-825-range-rects | grep -o 'gw title: CI825: [0-9]*/3810' | tail -1); r825=${r825#gw title: CI825: }
echo "  JS-825-range-rects: ${r825:-no result} (3524 of 3810 or more)"
[ "${r825%/*}" -ge 3524 ] 2>/dev/null || fail "the rectangles of a Range against Chromium's (JS-825-range-rects)"
# Unit 976: style sheets with one mistake each: which of the three rules beside it hold (values are Chromium's); @media in @media
r976=$(pgseg JS-976-broken | grep -o 'gw title: B976: .*' | tail -1); s976=$(pgseg JS-976-recover | grep -o 'gw title: L976: .*' | tail -1)
echo "  JS-976-broken: ${r976:-no result} (gw title: B976: 75/75); JS-976-recover: ${s976:-no result} (gw title: L976: 14/14)"
pgseg JS-976-broken | grep -o '\[js\] B976 FAIL .*' | sort -u | head -9 | cut -c1-200 | sed 's/^/  /' || true
[ "$r976" = "gw title: B976: 75/75" ] && [ "$s976" = "gw title: L976: 14/14" ] || fail "style sheets with a mistake (JS-976-broken, JS-976-recover)"
# Unit 977: rules without a selector, stray text at the end of group rules, two-sided shorthands with !important or three values (Chromium: the same)
r977=$(pgseg JS-977-noselector | grep -o 'gw title: N977: .*' | tail -1)
echo "  JS-977-noselector: ${r977:-no result} (gw title: N977: 73/73)"
pgseg JS-977-noselector | grep -o '\[js\] N977 FAIL .*' | sort -u | head -9 | cut -c1-200 | sed 's/^/  /' || true
[ "$r977" = "gw title: N977: 73/73" ] || fail "rules without a selector, or two-sided shorthands (JS-977-noselector)"
# Unit 978: a batch of more than 16 children in or out, and a form control put at the end, are placed alone: each like a copy built at once
for t978 in "local|L978: 22/22" "random|L978R: 48/48" "timing|L978 timing: done" "shadow|S978: 1209 1049 1040 960 240 969 9"; do
	p978=${t978%%|*}
	r978=$(pgseg JS-978-$p978 | grep -o 'gw title: [LS]978.*' | tail -1)
	echo "  JS-978-$p978: ${r978:-no result} (gw title: ${t978#*|})"
	pgseg JS-978-$p978 | grep -o 'L978R FAIL.*' | sort -u | head -3 | cut -c1-200 | sed 's/^/  /' || true
	[ "$r978" = "gw title: ${t978#*|}" ] || fail "a batch of changes or a form control at the end is not like one built anew (JS-978-$p978)"
done
h978=$(pgseg JS-978-local | grep -c "leaf element appended at the end" || true)
n978=$(pgseg JS-978-local | grep -cE "blocks rebuilt \((200|30) added|items in or out \((200|30) added" || true)
w978=$(pgseg JS-978-local | grep -c 'the box built again whole' || true)
s978=$(pgseg JS-978-shadow | grep -c 'blocks rebuilt (0 added, 40 removed)' || true)
echo "  JS-978-local: $h978 times a form control placed alone (9+, before: 0), $n978 times a batch of 30 or 200 (2+, before: 0), $w978 times the box built whole (3 at most, before: 10); JS-978-shadow: 40 out beside a shadow host placed alone $s978 times (1)"
[ "$h978" -ge 9 ] && [ "$n978" -ge 2 ] && [ "$w978" -le 3 ] && [ "$s978" = 1 ] || fail "a batch of changes or a form control at the end still builds the whole box (JS-978-local, JS-978-shadow)"
# Unit 979: the elements after a bare text that goes out of a flex box are freed (before: 0 of 20, and the page stayed too)
r979=$(pgseg JS-979-text-goes | grep -o 'gw title: T979: .*' | tail -1)
echo "  JS-979-text-goes: ${r979:-no result} (gw title: T979: flex freed)"
[ "$r979" = "gw title: T979: flex freed" ] || fail "the node after a bare text is never freed (JS-979-text-goes)"
# Unit 980: a node is not put into the content of a template it holds or is; 20 cases, the errors as in Chromium (before: 3)
r980=$(pgseg JS-980-own-content | grep -o 'gw title: H980: .*' | tail -1)
echo "  JS-980-own-content: ${r980:-no result} (gw title: H980: 20/20)"
pgseg JS-980-own-content | grep -o '\[js\] H980 FAIL .*' | sort -u | head -5 | cut -c1-200 | sed 's/^/  /' || true
[ "$r980" = "gw title: H980: 20/20" ] || fail "a template in its own content, or the errors of the insertions (JS-980-own-content)"
# Unit 981: connectedCallback / disconnectedCallback counts for 15 ways in and out, dirname in FormData; as in Chromium (before: 22 of 38)
r981=$(pgseg JS-981-left | grep -o 'gw title: L981: .*' | tail -1)
echo "  JS-981-left: ${r981:-no result} (gw title: L981: 38/38)" | cut -c1-400
[ "$r981" = "gw title: L981: 38/38" ] || fail "custom elements that leave the page, or dirname in form data (JS-981-left)"
# Unit 982: blocks and tables restyled in place whose new boxes hold a frame and are given up, with a layout owed; before, freed
# boxes were read (only a checker build sees that; here: the ways are taken, and the frames are right)
r982=$(pgseg JS-982-frames-dropped | grep -o 'gw title: L982: .*' | tail -1)
n982=$(pgseg JS-982-frames-dropped | grep -cE 'restyled (element is no longer a block|table is no longer a table here|block failed to build|table failed to build)' || true)
echo "  JS-982-frames-dropped: ${r982:-no result} (gw title: L982: 40/40), rebuilds given up: $n982 (16)" | cut -c1-400
[ "$r982" = "gw title: L982: 40/40" ] && [ "$n982" -ge 16 ] || fail "frames in boxes a rebuild gives up (JS-982-frames-dropped)"
# Unit 983: cheap layouts (a box restyled in place) read back right past the 125 ms of unit 708 (before: 5224/9000); dear ones
# (a page of 4,000 blocks) stop as before, also with 5 ms of script before each and in the sixth run of script (without QJS_GEOM_CHEAP_ONE: 2,009 ms)
r983=$(pgseg JS-983-cheap | grep -o 'CP983: [0-9]*/[0-9]* passed' | tail -1)
echo "  JS-983-cheap: ${r983:-no result} (CP983: 9000/9000 passed)"
[ "$r983" = "CP983: 9000/9000 passed" ] || fail "sizes read back after cheap changes (JS-983-cheap)"
# QC 984: follow-ups to 897-983 (clearfix stale line, inline attr() ::after,
# __vitaSubtle hidden, own+::after together, root own+::after, @keyframes
# sheet diff, FormData expando, RO re-observe box, shallow canvas clone,
# replaceChild argc, huge nth, font-size:0 space beside a float)
r984=$(pgseg QC-984-followups | grep -o 'gw title: QC984:.*' | tail -1)
echo "  QC-984-followups: ${r984:-no result} (gw title: QC984: 15/15)"
[ "$r984" = "gw title: QC984: 15/15" ] || fail "QC 984 follow-ups to 897-983"
for t983 in JS-983-dear JS-983-dear-busy; do
	m983=$(pgseg $t983 | sed -n 's/.*DR983: 200 in \([0-9]*\) ms, final 700.*/\1/p' | tail -1)
	echo "  $t983: 200 layouts in ${m983:-?} ms, final 700 (1200 at most)"
	[ -n "$m983" ] && [ "$m983" -le 1200 ] || fail "dear layouts stop as before ($t983)"
done
# Unit 985: observe() again with the same box is no news (984 reported it for ever, when a callback observes again); with another box it is
r985=$(pgseg JS-985-observe-again | grep -o 'gw title: L985:.*' | tail -1)
echo "  JS-985-observe-again: ${r985:-no result} (gw title: L985: 5/5)"
[ "$r985" = "gw title: L985: 5/5" ] || fail "ResizeObserver.observe() again (JS-985-observe-again)"
# Unit 986: percentages of boxes over 20,971 px long (the product ran over 32 bits: width: 100% of 25,000 px was 0), and a slider's track of 3000 %
r986=$(pgseg JS-986-tallpercent | grep -o 'gw title: L986:.*' | tail -1)
echo "  JS-986-tallpercent: ${r986:-no result} (gw title: L986: 76/76)"
[ "$r986" = "gw title: L986: 76/76" ] || fail "percentages of long boxes (JS-986-tallpercent)"
# Unit 987: a background taken off <body> or <html> by a script goes from the page; what is under it (<body>'s own) comes
for t987 in off:255,255,255 none:255,255,255 root:255,255,255 under:0,0,255 new:0,0,255; do
	s987=$(ls "$OUT"/snaps/N-*-JS-987-canvas-${t987%%:*}.png 2>/dev/null | head -1)
	v987=
	[ -z "$s987" ] || v987=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$s987" 900,500 900,40 2>/dev/null | awk '{printf "%s,%s,%s ", $2, $3, $4}')
	echo "  JS-987-canvas-${t987%%:*}: ${v987:-no picture} (${t987#*:} twice)"
	[ "$v987" = "${t987#*:} ${t987#*:} " ] || fail "the colour under the page after a change (JS-987-canvas-${t987%%:*}: ${v987:-no picture})"
done
# Unit 988: AbortSignal.any(), abort's errors as DOMExceptions, onabort in its place, checkVisibility(), scheduler
r988=$(pgseg JS-988-abort-any | grep -o 'gw title: L988:.*' | tail -1)
echo "  JS-988-abort-any: ${r988:-no result} (gw title: L988: 48/48)"
[ "$r988" = "gw title: L988: 48/48" ] || fail "AbortSignal.any, checkVisibility, scheduler (JS-988-abort-any)"
# Unit 989: what a form field says of its value (setRangeText, stepUp, valueAsDate, validity, :invalid), and the handlers elements have
for t989 in "JS-989-forms L989: 89/89" "JS-989-handlers H989: 484/484"; do
	r989=$(pgseg ${t989%% *} | grep -o "gw title: ${t989#* }.*\|gw title: [LH]989:.*" | tail -1)
	echo "  ${t989%% *}: ${r989:-no result} (gw title: ${t989#* })"
	[ "$r989" = "gw title: ${t989#* }" ] || fail "form values and handlers (${t989%% *})"
done
# Unit 990: events that never came: slotchange, scrollend, toggle of <details>, BroadcastChannel's, PerformanceObserver's
r990=$(pgseg JS-990-late-events | grep -o "gw title: L990: .*" | tail -1)
echo "  JS-990-late-events: ${r990:-no result} (gw title: L990: 39/39)"
[ "$r990" = "gw title: L990: 39/39" ] || fail "events that never came (JS-990-late-events)"
# Unit 991: transitionrun, transitionstart, transitionend, transitioncancel
r991=$(pgseg JS-991-transitions | grep -o "gw title: L991: .*" | tail -1)
echo "  JS-991-transitions: ${r991:-no result} (gw title: L991: 28/28)"
[ "$r991" = "gw title: L991: 28/28" ] || fail "transition events (JS-991-transitions)"
f991=$(pgseg JS-991-frame | grep -o "gw title: F991: .*" | tail -1)
echo "  JS-991-frame: ${f991:-no result}"
echo "$f991" | grep -q "24 frames came and went, heard .*message.*slotchange.*toggle" || fail "frames that go in the middle of events (JS-991-frame)"
h991=$(pgseg JS-991-in-handlers | grep -o "gw title: H991: .*" | tail -1)
echo "  JS-991-in-handlers: ${h991:-no result} (gw title: H991: done)"
[ "$h991" = "gw title: H991: done" ] || fail "handlers of transition events that change the page (JS-991-in-handlers)"
# Unit 992: attributes with a namespace keep their full name (before: the page did not end); two guards from held work: many changes in one turn, a Range over text in display: contents
for t992 in "JS-992-attrns 89/89" "JS-992-marks 14/14" "JS-992-range 65/65"; do
	r992=$(pgseg ${t992%% *} | grep -o "gw title: L992: .*" | tail -1)
	echo "  ${t992%% *}: ${r992:-no result} (gw title: L992: ${t992#* })" | cut -c1-400
	[ "$r992" = "gw title: L992: ${t992#* }" ] || fail "attributes with a namespace, many changes at once, Range in display: contents (${t992%% *})"
done
# Unit 993: inert as a property, for taps and Tab, and a modal dialog inside an inert part (before: 15/23)
i993=$(pgseg JS-993-inert | grep -o "gw title: L993: .*" | tail -1)
echo "  JS-993-inert: ${i993:-no result} (gw title: L993: 23/23)" | cut -c1-400
[ "$i993" = "gw title: L993: 23/23" ] || fail "inert parts of a page (JS-993-inert)"
# Unit 994: frames taken out while their style sheet waits for its @import (the leak itself shows only in the checker build)
i994=$(pgseg NET-js-994 | grep -o 'gw title: I994: .*' | tail -1)
echo "  NET-js-994 (JS-994-import-left): ${i994:-no result} (gw title: I994: 2/2, left 2)"
[ "$i994" = "gw title: I994: 2/2, left 2" ] || fail "frames left while their style sheet waits for its @import (JS-994-import-left)"
# Patch 995: QC follow-ups to 985-994 (handlers past 16, namespace tables, slotchange on host, validity, transition cancelable, percent clamp)
r995=$(pgseg QC-995-followups | grep -o 'gw title: QC995:.*' | tail -1)
echo "  QC-995-followups: ${r995:-no result} (gw title: QC995: 25/25)"
[ "$r995" = "gw title: QC995: 25/25" ] || fail "QC follow-ups to 985-994 (QC-995-followups)"
# Unit 1002: three values of patch 995 put right; its rows are in QC-995-followups, JS-991-transitions and JS-990-late-events
# Unit 996: an animation with fill-mode forwards or both leaves its element with its final keyframe (css/anim_end.h)
f996=$(pgseg JS-996-fadein | grep -o "gw title: L996: .*" | tail -1)
echo "  JS-996-fadein: ${f996:-no result} (gw title: L996: 79/79)" | cut -c1-400
[ "$f996" = "gw title: L996: 79/79" ] || fail "what an animation ends on (JS-996-fadein)"
t996=$(pgseg JS-996-toast | grep -o "gw title: T996: .*" | tail -1)
echo "  JS-996-toast: ${t996:-no result} (gw title: T996: 7/7)" | cut -c1-400
[ "$t996" = "gw title: T996: 7/7" ] || fail "what an animation hides only after some seconds (JS-996-toast)"
# Unit 1003: ::before and ::after have custom properties and ended animations of their own; animated elements in others
p1003=$(pgseg JS-1003-pseudo | grep -o "gw title: L1003: .*" | tail -1)
echo "  JS-1003-pseudo: ${p1003:-no result} (gw title: L1003: 76/76)" | cut -c1-400
[ "$p1003" = "gw title: L1003: 76/76" ] || fail "custom properties and animations of pseudo-elements (JS-1003-pseudo)"
# Unit 1001: a slow @import in a frame does not stop the page (gaps), and the frame's scripts run after it, in order (before: gaps 2)
i1001=$(pgseg NET-js-1001 | grep -o 'gw title: I1001: .*' | tail -1); w1001="gw title: I1001: gaps 0, early 3, same ext rgb(1, 2, 3), w, in rgb(1, 2, 3), v, end | in rgb(1, 2, 3), v, end"
echo "  NET-js-1001 (JS-1001-import): ${i1001:-no result} ($w1001)"
[ "$i1001" = "$w1001" ] || fail "a slow @import in a frame stops the page around it, or the frame's scripts do not wait for it (JS-1001-import)"
# Unit 1001: sheets that import each other (before: the page never came), and an @import that cannot be fetched leaves the rest of its sheet
r1001=$(pgseg JS-1001-import-ring | grep -o 'gw title: R1001: .*' | tail -1)
echo "  JS-1001-import-ring: ${r1001:-no result} (gw title: R1001: abcdefgh rgb(4, 5, 6))"
[ "$r1001" = "gw title: R1001: abcdefgh rgb(4, 5, 6)" ] || fail "style sheets that import each other, or an @import that cannot be fetched (JS-1001-import-ring)"
# Unit 1001: a script that measures after sheets four deep has them, soon (before: 3 s and nothing), and frames that share sheets on their way all report
c1001=$(pgseg NET-js-1001-chain | grep -o 'gw title: C1001: .*' | tail -1)
echo "  NET-js-1001-chain (JS-1001-import-chain): ${c1001:-no result} (gw title: C1001: 1111 quick, frames 6/6)"
[ "$c1001" = "gw title: C1001: 1111 quick, frames 6/6" ] || fail "a script waits in vain for sheets that import sheets, or frames that share them do not report (JS-1001-import-chain)"
# Unit 1001: a frame whose parser stands at a script is taken elsewhere or out: that script never runs (before: BAD-gone BAD-nav)
h1001=$(pgseg NET-js-1001-held | grep -o 'gw title: H1001: .*' | tail -1)
echo "  NET-js-1001-held (JS-1001-held): ${h1001:-no result} (gw title: H1001: nav-new ran-ex ran-in stay, left nav stay)"
[ "$h1001" = "gw title: H1001: nav-new ran-ex ran-in stay, left nav stay" ] || fail "a frame left while its scripts wait for a style sheet (JS-1001-held)"
# Unit 1001: slotchange stops at its shadow root, radio groups without a name and of a button that has left
q1001=$(pgseg JS-1001-qc995 | grep -o 'gw title: Q1001: .*' | tail -1); w1001="gw title: Q1001: S inner:OS IH:OS outer:OS / inner:IS R a1+a2+a4 none a1+a2 true true"
echo "  JS-1001-qc995: ${q1001:-no result} ($w1001)"
[ "$q1001" = "$w1001" ] || fail "slotchange or radio groups other than in Chromium (JS-1001-qc995)"
# Unit 1007: a page that is measured early does not wait for its hidden images
p1007=$(pgseg JS-1007-hidden-image | grep -o "gw title: H1007: .*" | tail -1)
echo "  JS-1007-hidden-image: ${p1007:-no result} (gw title: H1007: 7/7)" | cut -c1-400
[ "$p1007" = "gw title: H1007: 7/7" ] || fail "a hidden image at the end of the parse of a measured page (JS-1007-hidden-image)"
# Unit 1008: more than 16 classes changed on <html> at once (the leak it had shows in the checker build only)
m1008=$(pgseg JS-1008-many-classes | grep -o "gw title: M1008: .*" | tail -1)
echo "  JS-1008-many-classes: ${m1008:-no result} (gw title: M1008: 7/7)"
[ "$m1008" = "gw title: M1008: 7/7" ] || fail "many classes changed on the root element at once (JS-1008-many-classes)"
# Unit 1005: a margin above a box that begins with a float, and a clearfix after it
p1005=$(pgseg JS-1005-float-margin | grep -o "gw title: L1005: .*" | tail -1)
echo "  JS-1005-float-margin: ${p1005:-no result} (gw title: L1005: 94/94)" | cut -c1-400
[ "$p1005" = "gw title: L1005: 94/94" ] || fail "margins above a box that begins with a float (JS-1005-float-margin)"
# Patch 696: cascade layers in libcss. CL681: order of layers beats
# specificity, unlayered beats layered, sublayers, two sheets,
# !important in reverse. DV694: claude.ai's button label. LE696:
# specificity inside a layer, style attribute, hints, @media-dependent
# order, custom properties, anonymous layers, @import layer(), a sheet
# added by script. Chromium 16/16, 8/8, 27/27; before 696: 4, 5, 12.
for lyr in CSS-cascade-layers:CL681:16 CSS-694-layer-primary:DV694:8 \
		CSS-696-layer-edges:LE696:27; do
	lyrp=${lyr%%:*}; lyrn=${lyr##*:}; lyrt=${lyr#*:}; lyrt=${lyrt%%:*}
	lyrseg=$(pgseg "$lyrp")
	lyrr=$(printf '%s\n' "$lyrseg" | sed -n "s/.*\[js\] \($lyrt: [0-9]*\/[0-9]* passed\).*/\1/p" | head -1)
	echo "  $lyrp: ${lyrr:-no result} ($lyrt: $lyrn/$lyrn passed)"
	[ -n "$lyrseg" ] && printf '%s\n' "$lyrseg" | grep -o "\[js\] $lyrt [0-9]* FAIL.*" | sed 's/^/  /'
	[ "$lyrr" = "$lyrt: $lyrn/$lyrn passed" ] || fail "cascade layers ($lyrp)"
done
sg683seg=$(pgseg SVG-683-varfill)
sg683r=$(printf '%s\n' "$sg683seg" | sed -n 's/.*\[js\] \(SG683: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  SVG-683-varfill: ${sg683r:-no result} (SG683: 4/4 passed)"
[ -n "$sg683seg" ] && printf '%s\n' "$sg683seg" | grep -o '\[js\] SG683 [0-9] FAIL.*' | sed 's/^/  /'
[ "$sg683r" = "SG683: 4/4 passed" ] || fail "inline SVG var()/url() fill geometry"
# Painted pixels: logo1 --cds-clay defined on :root (= fallback colour),
# logo2 undefined (fallback), logo3 defined as #00ff00 in a wrapper
# (green, as in Chromium, since unit 845; the check used to hold the
# fallback colour, a gap), app icon url(#gradient), centre white
# rect. Unit 811: the gradient is one now (Chromium: 217,115,81); it was
# painted flat in its second stop, 219,104,67.
sg683s=$(ls "$OUT"/snaps/N-*-SVG-683-varfill.png 2>/dev/null | head -1)
sg683px=
if [ -n "$sg683s" ]; then
	sg683px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$sg683s" \
		24,24 24,72 24,120 8,152 16,160 | awk '{printf "%s,%s,%s ", $2, $3, $4}')
fi
echo "  SVG-683-varfill pixels: ${sg683px:-none} (217,119,87 217,119,87 0,255,0 218,115,82 250,249,245)"
[ "$sg683px" = "217,119,87 217,119,87 0,255,0 218,115,82 250,249,245 " ] || fail "inline SVG var() fill paints the property or its fallback, url() gradient paints"
# Unit 689 (make.wordpress.org): the "Hide welcome box" chevron is a
# ::after with overflow:auto on a shrink-to-fit inline-block; the
# scrollbar reserve must not shrink its content area (one line, h 25).
wl689seg=$(pgseg CSS-689-welcome)
wl689r=$(printf '%s\n' "$wl689seg" | sed -n 's/.*\[js\] \(WL689: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-689-welcome: ${wl689r:-no result} (WL689: 4/4 passed)"
[ -n "$wl689seg" ] && printf '%s\n' "$wl689seg" | grep -o '\[js\] WL689 [0-9] FAIL.*' | sed 's/^/  /'
[ "$wl689r" = "WL689: 4/4 passed" ] || fail "welcome toggle chevron stays on the button's line (overflow:auto shrink-to-fit)"
# Unit 693 (lite.cnn.com OneTrust banner): computed font-sizes are
# correct -- title 1.2em/1.3, text+buttons 0.813em (the later rule
# beating 0.88em/1.4) against the 16px #onetrust-banner-sdk. The
# live wrap difference is font-family resolution (host Chrome:
# Ubuntu; Vita: DejaVu Sans), not font-size; this page pins the
# cascade so a future em regression is caught. Chromium-verified
# 8/8; ours 8/8 (JS bridge reports integer px).
ot693seg=$(pgseg CSS-693-onetrust-font)
ot693r=$(printf '%s\n' "$ot693seg" | sed -n 's/.*\[js\] \(OT693: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-693-onetrust-font: ${ot693r:-no result} (OT693: 8/8 passed)"
[ -n "$ot693seg" ] && printf '%s\n' "$ot693seg" | grep -o '\[js\] OT693 [0-9] FAIL.*' | sed 's/^/  /'
[ "$ot693r" = "OT693: 8/8 passed" ] || fail "OneTrust em font-sizes (title 1.2em, text/buttons 0.813em over 16px)"
# Unit 689: text-decoration underline anchored on the glyph baseline
# (not 0.9 x line height), full decoration colour (no 50% background
# blend), one run across word spaces. Snapshot: 16px/30px link at
# padding-top 40; underline row y=61 in full rgb(56,88,233), rows
# 60/62 background, as in Chromium (62 until unit 718); the offset is the
# generic from-font default (~1/8em), text-underline-offset is a
# libcss gap -- notes/libcss-proposal.md.
wl689us=$(ls "$OUT"/snaps/N-*-CSS-689-underline.png 2>/dev/null | head -1)
wl689uv=
if [ -n "$wl689us" ]; then
	wl689uv=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$wl689us" \
		10,61 30,61 60,61 80,61 100,61 130,61 160,61 190,61 60,60 60,62 | awk '{printf "%s,%s,%s ", $2, $3, $4}')
fi
echo "  CSS-689-underline: [${wl689uv}] ([56,88,233 56,88,233 56,88,233 56,88,233 56,88,233 56,88,233 56,88,233 56,88,233 255,255,255 255,255,255 ])"
[ "$wl689uv" = "56,88,233 56,88,233 56,88,233 56,88,233 56,88,233 56,88,233 56,88,233 56,88,233 255,255,255 255,255,255 " ] || fail "underline baseline-anchored, full colour, continuous"
# Unit 689 (Review 1): one run across a soft-wrap split. The live
# "patches needing testing" is a single text node; layout split it
# at a word boundary during a narrow first layout and a relayout
# at full width put both fragments on one line, so per-BOX_TEXT
# runs left the split space un-underlined. The page starts at
# 180px and JS widens it to 600px; the split space is x 133..136
# at y=62 (4px, as live x 757..760). With both run loops disarmed
# those four samples are background; restored, all blue.
wl689ss=$(ls "$OUT"/snaps/N-*-CSS-689-underline-split.png 2>/dev/null | head -1)
wl689sv=
if [ -n "$wl689ss" ]; then
	wl689sv=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$wl689ss" \
		10,61 30,61 60,61 80,61 100,61 130,61 132,61 133,61 134,61 135,61 136,61 137,61 160,61 190,61 134,60 134,62 | awk '{printf "%s,%s,%s ", $2, $3, $4}')
fi
echo "  CSS-689-underline-split: [${wl689sv}] ([56,88,233 x14, 255,255,255 x2 ])"
[ "$wl689sv" = "56,88,233 56,88,233 56,88,233 56,88,233 56,88,233 56,88,233 56,88,233 56,88,233 56,88,233 56,88,233 56,88,233 56,88,233 56,88,233 56,88,233 255,255,255 255,255,255 " ] || fail "underline continuous across a soft-wrap split (split space x 133..136)"
# Unit 688: Stack Overflow layout. OneTrust fixed banner clamped by
# max-height moves with the clamp (SO688); a flex item whose children
# are all display:none is 0 wide, not the container width (SO688F);
# a baseline-aligned inline-block with content (the .s-btn--badge with
# -100% margins) hangs on the line baseline (SO688B); a z-indexed
# ::after inside a <button> is hoisted (CSS-688-zindex pixels).
fm688seg=$(pgseg CSS-688-fixed-maxheight)
fm688r=$(printf '%s\n' "$fm688seg" | sed -n 's/.*\[js\] \(SO688: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-688-fixed-maxheight: ${fm688r:-no result} (SO688: 6/6 passed)"
[ -n "$fm688seg" ] && printf '%s\n' "$fm688seg" | grep -o '\[js\] SO688 [0-9] FAIL.*' | sed 's/^/  /'
[ "$fm688r" = "SO688: 6/6 passed" ] || fail "bottom-anchored fixed box moves with the max-height clamp"
fh688seg=$(pgseg CSS-688-flex-hidden)
fh688r=$(printf '%s\n' "$fh688seg" | sed -n 's/.*\[js\] \(SO688F: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-688-flex-hidden: ${fh688r:-no result} (SO688F: 5/5 passed)"
[ -n "$fh688seg" ] && printf '%s\n' "$fh688seg" | grep -o '\[js\] SO688F [0-9] FAIL.*' | sed 's/^/  /'
[ "$fh688r" = "SO688F: 5/5 passed" ] || fail "flex item with only display:none children is 0 wide"
b688seg=$(pgseg CSS-688-badge)
b688r=$(printf '%s\n' "$b688seg" | sed -n 's/.*\[js\] \(SO688B: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-688-badge: ${b688r:-no result} (SO688B: 3/3 passed)"
[ -n "$b688seg" ] && printf '%s\n' "$b688seg" | grep -o '\[js\] SO688B [0-9] FAIL.*' | sed 's/^/  /'
[ "$b688r" = "SO688B: 3/3 passed" ] || fail "badge inline-block with -100% margins aligns on the line baseline"
z688s=$(ls "$OUT"/snaps/N-*-CSS-688-zindex.png 2>/dev/null | head -1)
z688v=
if [ -n "$z688s" ]; then
	z688v=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$z688s" 104,41 104,46 | awk '{printf "%s,%s,%s ", $2, $3, $4}')
fi
echo "  CSS-688-zindex: [${z688v}] ([59,64,69 221,221,221 ])"
[ "$z688v" = "59,64,69 221,221,221 " ] || fail "z-indexed ::after inside a button paints"
# Unit 674 Review 2: a childless inline-block that itself sets the
# line height (rte.ie's lead <img> in an overflow:hidden container)
# must stay at the line top -- the unguarded 0.75*used_height
# baseline hang moved it up 48px and clipped 48px off its bottom.
# Chromium: IB674 6/6. Without the Review 2 guard: IB674 1/6 passed
# (offsets -48 on rows 1, 2, 4, 5, 6).
ib674seg=$(pgseg CSS-674-tallest-ib)
ib674r=$(printf '%s\n' "$ib674seg" | sed -n 's/.*\[js\] \(IB674: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-674-tallest-ib: ${ib674r:-no result} (IB674: 8/8 passed)"
[ -n "$ib674seg" ] && printf '%s\n' "$ib674seg" | grep -o '\[js\] IB674 [0-9] FAIL.*' | sed 's/^/  /'
[ "$ib674r" = "IB674: 8/8 passed" ] || fail "childless inline-block that sets the line height stays at the line top"
# Unit 582: list markers. Since unit 829 disc, circle and square are drawn as
# shapes: the first thing drawn after each item's text (HTML-829-defaults has
# their places and sizes).
lm582p=$(ls "$R"/*-CSS-list-markers.plot 2>/dev/null | head -1)
lm582m() {	# what is drawn after the item whose text starts with $1
	awk -v w="$1" '/^PLOT / && !/^PLOT CLIP/ { if (hit) { print $2; exit } if ($0 ~ ("STR " w)) hit = 1 }' "$lm582p" 2>/dev/null
}
lm582="$(lm582m LMDISC) $(lm582m LMBIG) $(lm582m LMCIRCLE) $(lm582m LMSQUARE) $(lm582m LMNUM)"
echo "  CSS-list-markers: disc, big, circle, square, number: $lm582 (PATH PATH PATH RECT TEXT)"
[ "$lm582" = "PATH PATH PATH RECT TEXT" ] || fail "list markers are not drawn as shapes"
# Unit 583: a float inside a hoisted stacking context (relative + z-index)
# whose float container is outside it paints with that stacking context:
# its yellow content shows over the row's blue (582: blue). Controls: no
# z-index, static content. Chromium: yellow, yellow, yellow.
fs583s=$(ls "$OUT"/snaps/N-*-CSS-float-stacking.png 2>/dev/null | head -1)
fs583px=
if [ -n "$fs583s" ]; then
	fs583px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$fs583s" 200,30 200,80 200,130 | \
		awk '{printf "%s,%s,%s ", $2, $3, $4}')
fi
echo "  CSS-float-stacking: ${fs583px:-none}(255,255,0 255,255,0 255,255,0)"
[ "$fs583px" = "255,255,0 255,255,0 255,255,0 " ] || fail "float inside a hoisted stacking context"
# Unit 584: the `all` shorthand (inherit / initial / unset / revert on every
# property but direction / unicode-bidi). Chromium 6/6, 583 0/6.
all584seg=$(pgseg CSS-all-shorthand)
all584r=$(printf '%s\n' "$all584seg" | sed -n 's/.*\[js\] \(ALL584: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-all-shorthand: ${all584r:-no result} (ALL584: 6/6 passed)"
[ -n "$all584seg" ] && printf '%s\n' "$all584seg" | grep -o '\[js\] ALL584 [0-9] FAIL.*' | sed 's/^/  /'
[ "$all584r" = "ALL584: 6/6 passed" ] || fail "the all shorthand"
# Unit 585: an image flex item keeps the width its flex row resolved
# (max-width:100% in a 24px flex button: 24 x 24, was the natural 80 x 80).
# Chromium 5/5, 584 3/5. Unit 588 adds the column flex rows (the main
# size used to be the natural height: 24 x 80): Chromium 7/7, 587 5/7.
fm585seg=$(pgseg CSS-flex-replaced-max)
fm585r=$(printf '%s\n' "$fm585seg" | sed -n 's/.*\[js\] \(FXMAX585: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-flex-replaced-max: ${fm585r:-no result} (FXMAX585: 7/7 passed)"
[ -n "$fm585seg" ] && printf '%s\n' "$fm585seg" | grep -o '\[js\] FXMAX585 [0-9] FAIL.*' | sed 's/^/  /'
[ "$fm585r" = "FXMAX585: 7/7 passed" ] || fail "image flex item keeps its flex width"
# Unit 586: an SVG <img> sized by CSS (max-width, width) keeps its ratio --
# svg_reformat reports the root's own size, and a height:auto box took it
# (an 80 x 80 icon at width 40 came out 40 x 80). Chromium 5/5, 585 4/5.
sm586seg=$(pgseg CSS-svg-img-maxwidth)
sm586r=$(printf '%s\n' "$sm586seg" | sed -n 's/.*\[js\] \(SVGMAX586: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-svg-img-maxwidth: ${sm586r:-no result} (SVGMAX586: 5/5 passed)"
[ -n "$sm586seg" ] && printf '%s\n' "$sm586seg" | grep -o '\[js\] SVGMAX586 [0-9] FAIL.*' | sed 's/^/  /'
[ "$sm586r" = "SVGMAX586: 5/5 passed" ] || fail "SVG img sized by CSS keeps its ratio"
# Unit 587: the table DOM (rows, tBodies, tHead, tFoot, caption, cells,
# rowIndex, sectionRowIndex, cellIndex, insertRow / insertCell / deleteRow
# / deleteCell / createTHead / createTBody). Chromium 20/20, 586 0/20.
tb587seg=$(pgseg JS-table-api)
tb587r=$(printf '%s\n' "$tb587seg" | sed -n 's/.*\[js\] \(TABLE587: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  JS-table-api: ${tb587r:-no result} (TABLE587: 20/20 passed)"
[ -n "$tb587seg" ] && printf '%s\n' "$tb587seg" | grep -o '\[js\] TABLE587 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$tb587r" = "TABLE587: 20/20 passed" ] || fail "the table DOM"
# Unit 589: getComputedStyle(el).zIndex is the integer, not libcss's
# css_fixed (z-index:5 read 5120). Chromium 8/8, 588 3/8.
zx589seg=$(pgseg JS-zindex-computed)
zx589r=$(printf '%s\n' "$zx589seg" | sed -n 's/.*\[js\] \(ZIDX589: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  JS-zindex-computed: ${zx589r:-no result} (ZIDX589: 8/8 passed)"
[ -n "$zx589seg" ] && printf '%s\n' "$zx589seg" | grep -o '\[js\] ZIDX589 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$zx589r" = "ZIDX589: 8/8 passed" ] || fail "computed zIndex is an integer"
# Unit 590: getComputedStyle before the page's selection context exists
# (a deferred script) answers from the loaded sheets, not initial values.
# Chromium 8/8, 589 1/8.
ea590seg=$(pgseg JS-computed-style-early)
ea590r=$(printf '%s\n' "$ea590seg" | sed -n 's/.*\[js\] \(EARLY590: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  JS-computed-style-early: ${ea590r:-no result} (EARLY590: 8/8 passed)"
[ -n "$ea590seg" ] && printf '%s\n' "$ea590seg" | grep -o '\[js\] EARLY590 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$ea590r" = "EARLY590: 8/8 passed" ] || fail "computed style before the page's selection context"
# Unit 591: document.compatMode is the document's mode -- BackCompat on
# this doctype-less page, CSS1Compat in its <!doctype html> iframe.
# Chromium 4/4, 590 3/4.
cm591seg=$(pgseg JS-compat-mode)
cm591r=$(printf '%s\n' "$cm591seg" | sed -n 's/.*\[js\] \(COMPAT591: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  JS-compat-mode: ${cm591r:-no result} (COMPAT591: 4/4 passed)"
[ -n "$cm591seg" ] && printf '%s\n' "$cm591seg" | grep -o '\[js\] COMPAT591 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$cm591r" = "COMPAT591: 4/4 passed" ] || fail "document.compatMode"
# Unit 592: the dir attribute sets direction (UA sheet), computed
# direction answers from the cascade, textAlign's initial is "start".
# Chromium 10/10, 591 4/10.
dr592seg=$(pgseg CSS-dir-attribute)
dr592r=$(printf '%s\n' "$dr592seg" | sed -n 's/.*\[js\] \(DIR592: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-dir-attribute: ${dr592r:-no result} (DIR592: 10/10 passed)"
[ -n "$dr592seg" ] && printf '%s\n' "$dr592seg" | grep -o '\[js\] DIR592 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$dr592r" = "DIR592: 10/10 passed" ] || fail "the dir attribute and computed direction"
# Unit 593: the attribute selector's `i` flag parses (the rule was
# dropped); `s` stays invalid, as in Chromium. Chromium 7/7, 592 2/7.
cf593seg=$(pgseg CSS-attr-case-flag)
cf593r=$(printf '%s\n' "$cf593seg" | sed -n 's/.*\[js\] \(FLAG593: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-attr-case-flag: ${cf593r:-no result} (FLAG593: 7/7 passed)"
[ -n "$cf593seg" ] && printf '%s\n' "$cf593seg" | grep -o '\[js\] FLAG593 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$cf593r" = "FLAG593: 7/7 passed" ] || fail "the attribute selector's i flag"
# Unit 594: ::before / ::after of flex and grid containers are generated
# (blockified items). Chromium 8/8, 593 2/8.
fp594seg=$(pgseg CSS-flex-pseudo)
fp594r=$(printf '%s\n' "$fp594seg" | sed -n 's/.*\[js\] \(FLEXPS594: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-flex-pseudo: ${fp594r:-no result} (FLEXPS594: 8/8 passed)"
[ -n "$fp594seg" ] && printf '%s\n' "$fp594seg" | grep -o '\[js\] FLEXPS594 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$fp594r" = "FLEXPS594: 8/8 passed" ] || fail "flex and grid containers' pseudo-elements"
# Unit 595: justify-content start / end / left / right / normal /
# stretch parse; a grid stretches auto tracks only for normal / stretch.
# Chromium 11/11, 594 5/11.
jc595seg=$(pgseg CSS-justify-content-keywords)
jc595r=$(printf '%s\n' "$jc595seg" | sed -n 's/.*\[js\] \(JC595: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-justify-content-keywords: ${jc595r:-no result} (JC595: 11/11 passed)"
[ -n "$jc595seg" ] && printf '%s\n' "$jc595seg" | grep -o '\[js\] JC595 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$jc595r" = "JC595: 11/11 passed" ] || fail "justify-content keywords"
# Unit 598: align-content / align-items / align-self start / end / normal
# parse. normal maps to the STRETCH computed value (the spec's computed
# value for these properties in flex and grid). Flex proves the values
# reach layout (all align-self values consumed); grid align-content end /
# start discriminates (fixes270). Grid align-items/align-self untestable
# until the grid track-sizing gap lands (next unit); grid align-content
# normal/stretch expect 40 (auto tracks stretch, spec-conforming -- same
# rule as unit 595).
# Chromium 12/12; 597 with a STALE prefix (598 libcss not compiled in)
# scored 5/16 on the original 16-check page; v2 with the fresh prefix
# scored 10/12 (normal/stretch expectations corrected 10 -> 40).
ak598seg=$(pgseg CSS-align-keywords)
ak598r=$(printf '%s\n' "$ak598seg" | sed -n 's/.*\[js\] \(AK598: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-align-keywords: ${ak598r:-no result} (AK598: 12/12 passed)"
[ -n "$ak598seg" ] && printf '%s\n' "$ak598seg" | grep -o '\[js\] AK598 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$ak598r" = "AK598: 12/12 passed" ] || fail "align-content / align-items / align-self keywords"
# Unit 599: grid items stretch to their cell (align stretch / normal),
# and the grid in-cell start / end / center AK598 left out.
# Chromium 12/12, 598 7/12.
gs599seg=$(pgseg CSS-grid-stretch)
gs599r=$(printf '%s\n' "$gs599seg" | sed -n 's/.*\[js\] \(GST599: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-grid-stretch: ${gs599r:-no result} (GST599: 12/12 passed)"
[ -n "$gs599seg" ] && printf '%s\n' "$gs599seg" | grep -o '\[js\] GST599 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$gs599r" = "GST599: 12/12 passed" ] || fail "grid items stretch to their cell"
# Unit 600: safe / unsafe before a position keyword in align-content /
# align-items / align-self / justify-content; invalid elsewhere.
# Chromium 12/12, 599 4/12.
ov600seg=$(pgseg CSS-align-overflow-position)
ov600r=$(printf '%s\n' "$ov600seg" | sed -n 's/.*\[js\] \(OVP600: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-align-overflow-position: ${ov600r:-no result} (OVP600: 12/12 passed)"
[ -n "$ov600seg" ] && printf '%s\n' "$ov600seg" | grep -o '\[js\] OVP600 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$ov600r" = "OVP600: 12/12 passed" ] || fail "safe / unsafe overflow-position keywords"
# Unit 601: grid-template-rows from a sheet without grid-template-columns
# is converted (the rows rewrite ran only after a columns change).
# Chromium 8/8, 600 1/8.
rs601seg=$(pgseg CSS-grid-rows-sheet)
rs601r=$(printf '%s\n' "$rs601seg" | sed -n 's/.*\[js\] \(GRS601: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-grid-rows-sheet: ${rs601r:-no result} (GRS601: 8/8 passed)"
[ -n "$rs601seg" ] && printf '%s\n' "$rs601seg" | grep -o '\[js\] GRS601 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$rs601r" = "GRS601: 8/8 passed" ] || fail "grid-template-rows from a sheet without columns"
# Unit 602: fr row tracks (definite height: share the free height;
# auto height: largest content per fr), auto row tracks not 1fr.
# Chromium 8/8, 601 2/8.
fr602seg=$(pgseg CSS-grid-fr-rows)
fr602r=$(printf '%s\n' "$fr602seg" | sed -n 's/.*\[js\] \(FRR602: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-grid-fr-rows: ${fr602r:-no result} (FRR602: 8/8 passed)"
[ -n "$fr602seg" ] && printf '%s\n' "$fr602seg" | grep -o '\[js\] FRR602 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$fr602r" = "FRR602: 8/8 passed" ] || fail "fr row tracks"
# Unit 603: keyword row tracks stay content-sized after 602 (mdn drew
# blank), an `auto`-first row list parses, fr rows fill min-height.
# Chromium 8/8, 602 3/8.
rk603seg=$(pgseg CSS-grid-rows-keywords)
rk603r=$(printf '%s\n' "$rk603seg" | sed -n 's/.*\[js\] \(RKW603: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-grid-rows-keywords: ${rk603r:-no result} (RKW603: 8/8 passed)"
[ -n "$rk603seg" ] && printf '%s\n' "$rk603seg" | grep -o '\[js\] RKW603 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$rk603r" = "RKW603: 8/8 passed" ] || fail "keyword row tracks and the min-height fill"
# Unit 604: minmax() row tracks keep floor and max (auto or fr), also
# inside repeat(). Chromium 10/10, 603 1/10.
mm604seg=$(pgseg CSS-grid-minmax-rows)
mm604r=$(printf '%s\n' "$mm604seg" | sed -n 's/.*\[js\] \(MMR604: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-grid-minmax-rows: ${mm604r:-no result} (MMR604: 10/10 passed)"
[ -n "$mm604seg" ] && printf '%s\n' "$mm604seg" | grep -o '\[js\] MMR604 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$mm604r" = "MMR604: 10/10 passed" ] || fail "minmax() row tracks"
# Unit 605: an SVG image's intrinsic size -- the missing side from the
# viewBox ratio, em sizes. Chromium 10/10, 604 5/10.
sv605seg=$(pgseg IMG-svg-intrinsic-size)
sv605r=$(printf '%s\n' "$sv605seg" | sed -n 's/.*\[js\] \(SVS605: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  IMG-svg-intrinsic-size: ${sv605r:-no result} (SVS605: 10/10 passed)"
[ -n "$sv605seg" ] && printf '%s\n' "$sv605seg" | grep -o '\[js\] SVS605 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$sv605r" = "SVS605: 10/10 passed" ] || fail "SVG image intrinsic size"
# Unit 606: canvas drawImage / createPattern of an SVG <img> draws it
# (rasterised from its diagram). Chromium 11/11, 605 3/11.
cs606seg=$(pgseg JS-canvas-draw-svg)
cs606r=$(printf '%s\n' "$cs606seg" | sed -n 's/.*\[js\] \(CSVG606: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  JS-canvas-draw-svg: ${cs606r:-no result} (CSVG606: 11/11 passed)"
[ -n "$cs606seg" ] && printf '%s\n' "$cs606seg" | grep -o '\[js\] CSVG606 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$cs606r" = "CSVG606: 11/11 passed" ] || fail "canvas drawImage of an SVG"
# Unit 611: a blurred box-shadow falls off (Gaussian edge), shows its
# offset and follows border-radius; a transparent box keeps no shadow
# under it. Snapshot greys (R) vs Chromium's: below the rounded box at
# +2 / +8 / +16 px 181 / 221 / 252 (607: 241 / 241 / 255, a flat ring).
bs611s=$(ls "$OUT"/snaps/N-*-CSS-box-shadow-blur.png 2>/dev/null | head -1)
bs611ok=no; bs611v=
if [ -n "$bs611s" ]; then
	bs611v=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$bs611s" 140,162 140,168 140,176 400,162 140,76 60,164 320,164 140,300 | awk '{printf "%s ", $2}')
	set -- $bs611v
	if [ $# -eq 8 ] && [ "$1" -le 200 ] && [ "$2" -ge 205 ] && [ "$2" -le 235 ] && \
	   [ "$3" -ge 245 ] && [ "$1" -lt "$2" ] && [ "$2" -lt "$3" ] && [ "$4" -le 200 ] && \
	   [ "$5" -gt $(($1 + 30)) ] && [ "$6" -ge $(($7 + 5)) ] && [ "$8" -ge 250 ]; then
		bs611ok=yes
	fi
fi
echo "  CSS-box-shadow-blur: falloff, offset, rounding ${bs611ok} (yes) [${bs611v}]"
[ "$bs611ok" = yes ] || fail "blurred box-shadow"
# Unit 612: an auto-height flex container's min-height in alignment
# (row: the line's cross size; column: the main size flex-grow and
# justify-content share). Chromium 10/10, 611 3/10.
fm612seg=$(pgseg CSS-flex-min-height)
fm612r=$(printf '%s\n' "$fm612seg" | sed -n 's/.*\[js\] \(FMH612: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-flex-min-height: ${fm612r:-no result} (FMH612: 10/10 passed)"
[ -n "$fm612seg" ] && printf '%s\n' "$fm612seg" | grep -o '\[js\] FMH612 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$fm612r" = "FMH612: 10/10 passed" ] || fail "flex min-height in alignment"
# Unit 607: the payload of a data: URL is capped at 2 MiB (WebKit's
# kDataURLLimit); over it the fetcher refuses with an error, as a browser
# refuses a corrupt image. Rows 2, 5 and 7 pass only with the cap (before,
# the oversized payloads loaded / resolved in full); 1, 3, 4, 6 and 8 are
# guards against an over-eager cap.
dc607seg=$(pgseg JS-data-url-cap)
dc607r=$(printf '%s\n' "$dc607seg" | sed -n 's/.*\[js\] \(DCAP607: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  JS-data-url-cap: ${dc607r:-no result} (DCAP607: 8/8 passed)"
[ -n "$dc607seg" ] && printf '%s\n' "$dc607seg" | grep -o '\[js\] DCAP607 [0-9]* FAIL.*' | sed 's/^/  /'
[ "$dc607r" = "DCAP607: 8/8 passed" ] || fail "data: URL length cap"
# Unit 614: grid row track sizing -- percentage rows (definite height:
# that share; auto height: auto, then resolved against it) and minmax()
# rows with a fixed maximum (max(L, M) px, items do not resize them),
# plus in-cell align-items / align-self. Expected values are Chromium's;
# 613 passes 3/12.
grz614seg=$(pgseg CSS-grid-row-sizing)
grz614r=$(printf '%s\n' "$grz614seg" | sed -n 's/.*\[js\] \(GRZ614: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-grid-row-sizing: ${grz614r:-no result} (GRZ614: 12/12 passed)"
[ -n "$grz614seg" ] && printf '%s\n' "$grz614seg" | grep -o '\[js\] GRZ614 FAIL.*' | sed 's/^/  /'
[ "$grz614r" = "GRZ614: 12/12 passed" ] || fail "grid row track sizing"
# Unit 615: grid-auto-rows (implicit rows: px, minmax(N, auto), a cycle,
# fr, %), a nested grid not on its ancestor's rows, and minified
# grid-template-rows / grid-auto-rows. Chromium's values; 614 passes 2/12.
gar615seg=$(pgseg CSS-grid-auto-rows)
gar615r=$(printf '%s\n' "$gar615seg" | sed -n 's/.*\[js\] \(GAR615: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-grid-auto-rows: ${gar615r:-no result} (GAR615: 12/12 passed)"
[ -n "$gar615seg" ] && printf '%s\n' "$gar615seg" | grep -o '\[js\] GAR615 FAIL.*' | sed 's/^/  /'
[ "$gar615r" = "GAR615: 12/12 passed" ] || fail "grid-auto-rows"
# Unit 616: a stretched grid item that is a grid is laid out again at its
# stretched height (auto / fr / % rows, align-content, three levels, in a
# row flex, set height and % width guards). Chromium's values; 615 4/12.
gsn616seg=$(pgseg CSS-grid-stretch-nested)
gsn616r=$(printf '%s\n' "$gsn616seg" | sed -n 's/.*\[js\] \(GSN616: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-grid-stretch-nested: ${gsn616r:-no result} (GSN616: 12/12 passed)"
[ -n "$gsn616seg" ] && printf '%s\n' "$gsn616seg" | grep -o '\[js\] GSN616 FAIL.*' | sed 's/^/  /'
[ "$gsn616r" = "GSN616: 12/12 passed" ] || fail "stretched nested grid"
# Unit 617: auto margins on grid items take the cell's free space before
# justify-self / align-self (both axes, spans, fit-content width, guards).
# Chromium's values; 616 passes 1/12.
gam617seg=$(pgseg CSS-grid-auto-margins)
gam617r=$(printf '%s\n' "$gam617seg" | sed -n 's/.*\[js\] \(GAM617: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-grid-auto-margins: ${gam617r:-no result} (GAM617: 12/12 passed)"
[ -n "$gam617seg" ] && printf '%s\n' "$gam617seg" | grep -o '\[js\] GAM617 FAIL.*' | sed 's/^/  /'
[ "$gam617r" = "GAM617: 12/12 passed" ] || fail "grid auto margins"
# Unit 618: a row flex item's automatic minimum is capped by its specified
# width in main-axis placement (images, a block item, rte's all: unset
# button, box-sizing, %, a long word; auto width / min-width / wide
# guards). Chromium's values; 617 passes 3/12.
fsm618seg=$(pgseg CSS-flex-specified-min)
fsm618r=$(printf '%s\n' "$fsm618seg" | sed -n 's/.*\[js\] \(FSM618: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-flex-specified-min: ${fsm618r:-no result} (FSM618: 12/12 passed)"
[ -n "$fsm618seg" ] && printf '%s\n' "$fsm618seg" | grep -o '\[js\] FSM618 FAIL.*' | sed 's/^/  /'
[ "$fsm618r" = "FSM618: 12/12 passed" ] || fail "flex specified-size minimum"
# Unit 619: a zero transform scale paints nothing (scaleX(0), scale(0),
# scaleY(0), a scaleX(0) ::after underline, a child of a scale(0) box),
# while scaleX(0.5), scaleX(-1), no transform and a scaleX(1) underline
# still paint. Blue channel: 0 = the red box painted, 255 = white page.
# Chromium: w w w R w R R w R w. 618 painted all five blank points.
tsz619s=$(ls "$OUT"/snaps/N-*-CSS-transform-scale-zero.png 2>/dev/null | head -1)
tsz619v=
if [ -n "$tsz619s" ]; then
	tsz619v=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$tsz619s" 60,50 60,80 60,110 60,140 20,140 20,170 20,200 60,242 60,272 60,300 | awk '{printf "%s ", ($4 == 0 ? "R" : ($4 == 255 ? "w" : "?"))}')
fi
echo "  CSS-transform-scale-zero: [${tsz619v}] ([w w w R w R R w R w ])"
[ "$tsz619v" = "w w w R w R R w R w " ] || fail "zero transform scale"
# Unit 668: calc() inside translate*() (docs.python.org's mobile
# sidebar: translateX(calc(-100% - 10px))). libcss's -macsurf-transform
# parser takes no calc, so the declaration was dropped and the panel
# painted over the page. css_rewrite folds calc() in translate args to
# the single dimension/percentage the parser accepts. Rows a-i: hidden
# / shifted / mixed / Y / two-arg (see the page header); row g is the
# mixed pct+px case (its px were dropped before unit 742). Row j: same calc in an
# inline style= (inline call site). Row k: 40-deep nesting, over the
# fold's depth limit of 16, so left unchanged and unshifted (R).
occ668s=$(ls "$OUT"/snaps/N-*-CSS-offcanvas-calc.png 2>/dev/null | head -1)
occ668v=
if [ -n "$occ668s" ]; then
	occ668v=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$occ668s" 30,50 100,50 30,90 100,90 30,130 130,130 30,170 195,170 30,210 50,210 30,250 130,250 100,290 30,305 30,330 30,380 30,365 150,380 30,410 100,410 30,450 100,450 | awk '{printf "%s ", ($4 == 0 ? "R" : ($4 == 255 ? "w" : "?"))}')
fi
echo "  CSS-offcanvas-calc: [${occ668v}] ([w w w w R w R w w R R w R R w R w w w w R R ])"
[ "$occ668v" = "w w w w R w R w w R R w R R w R w w w w R R " ] || fail "calc() in translate*()"
# Unit 620: getComputedStyle answers logical properties (padding / margin
# / inset / border inline & block sides, shorthands, rtl, inline / block
# sizes) and the offsets, min / max sizes and border widths under them.
# Chromium's values; 619 passes 0/12.
lgp620seg=$(pgseg JS-computed-logical-props)
lgp620r=$(printf '%s\n' "$lgp620seg" | sed -n 's/.*\[js\] \(LGP620: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  JS-computed-logical-props: ${lgp620r:-no result} (LGP620: 12/12 passed)"
[ -n "$lgp620seg" ] && printf '%s\n' "$lgp620seg" | grep -o '\[js\] LGP620 FAIL.*' | sed 's/^/  /'
[ "$lgp620r" = "LGP620: 12/12 passed" ] || fail "computed logical properties"
# Unit 621: a row flex's intrinsic widths include its column gaps, and a
# block-level abspos child takes no share of justify-content or a gap.
# Chromium's values; 620 passes 4/12.
fgi621seg=$(pgseg CSS-flex-gap-intrinsic)
fgi621r=$(printf '%s\n' "$fgi621seg" | sed -n 's/.*\[js\] \(FGI621: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-flex-gap-intrinsic: ${fgi621r:-no result} (FGI621: 12/12 passed)"
[ -n "$fgi621seg" ] && printf '%s\n' "$fgi621seg" | grep -o '\[js\] FGI621 FAIL.*' | sed 's/^/  /'
[ "$fgi621r" = "FGI621: 12/12 passed" ] || fail "flex gaps in intrinsic width / abspos justify-content"
# Unit 622: the flex shorthand's omitted flex-grow is 1 (`flex: 300px` is
# 1 1 300px; `none` stays 0 0 auto). Chromium's values; 621 passes 6/12.
fsb622seg=$(pgseg CSS-flex-shorthand-basis)
fsb622r=$(printf '%s\n' "$fsb622seg" | sed -n 's/.*\[js\] \(FSB622: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-flex-shorthand-basis: ${fsb622r:-no result} (FSB622: 12/12 passed)"
[ -n "$fsb622seg" ] && printf '%s\n' "$fsb622seg" | grep -o '\[js\] FSB622 FAIL.*' | sed 's/^/  /'
[ "$fsb622r" = "FSB622: 12/12 passed" ] || fail "flex shorthand omitted grow"
# Unit 623: min-content / max-content grid columns (content-sized, no
# stretch), fr refit with placed items, an inline <svg>'s min-content.
# Chromium's values; 622 passes 4/12.
gct623seg=$(pgseg CSS-grid-content-tracks)
gct623r=$(printf '%s\n' "$gct623seg" | sed -n 's/.*\[js\] \(GCT623: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-grid-content-tracks: ${gct623r:-no result} (GCT623: 12/12 passed)"
[ -n "$gct623seg" ] && printf '%s\n' "$gct623seg" | grep -o '\[js\] GCT623 FAIL.*' | sed 's/^/  /'
[ "$gct623r" = "GCT623: 12/12 passed" ] || fail "grid content-sized columns"
# Unit 624: implicit grid columns (areas with no column list, grid-column
# past the template) and the auto-placement cursor after a column-placed
# item. Chromium's values; 623 passes 4/12.
gic624seg=$(pgseg CSS-grid-implicit-columns)
gic624r=$(printf '%s\n' "$gic624seg" | sed -n 's/.*\[js\] \(GIC624: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-grid-implicit-columns: ${gic624r:-no result} (GIC624: 12/12 passed)"
[ -n "$gic624seg" ] && printf '%s\n' "$gic624seg" | grep -o '\[js\] GIC624 FAIL.*' | sed 's/^/  /'
[ "$gic624r" = "GIC624: 12/12 passed" ] || fail "implicit grid columns"
# Unit 625: with scripting enabled a <noscript> gets no box (no border /
# background painted, no room taken), and stays in the DOM as raw text.
# Chromium's values; 624 passes 5/12.
nsb625seg=$(pgseg HTML-noscript-no-box)
nsb625r=$(printf '%s\n' "$nsb625seg" | sed -n 's/.*\[js\] \(NSB625: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  HTML-noscript-no-box: ${nsb625r:-no result} (NSB625: 12/12 passed)"
[ -n "$nsb625seg" ] && printf '%s\n' "$nsb625seg" | grep -o '\[js\] NSB625 FAIL.*' | sed 's/^/  /'
[ "$nsb625r" = "NSB625: 12/12 passed" ] || fail "noscript gets no box"
# Unit 626: an inline <svg>'s width / height attributes are its intrinsic
# size with CSS auto / auto; a block-level svg is sized as replaced.
# Chromium's values (the logo pattern exact since unit 650; 626 checked it
# within 2px); 625 passes 3/12.
sia626seg=$(pgseg CSS-svg-intrinsic-attrs)
sia626r=$(printf '%s\n' "$sia626seg" | sed -n 's/.*\[js\] \(SIA626: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-svg-intrinsic-attrs: ${sia626r:-no result} (SIA626: 12/12 passed)"
[ -n "$sia626seg" ] && printf '%s\n' "$sia626seg" | grep -o '\[js\] SIA626 FAIL.*' | sed 's/^/  /'
[ "$sia626r" = "SIA626: 12/12 passed" ] || fail "svg intrinsic size from attributes"
# Unit 650: an svg's percentage height through its ratio, in the
# min / max-content pass too (Chromium's values)
sph650seg=$(pgseg CSS-svg-pct-height)
sph650r=$(printf '%s\n' "$sph650seg" | sed -n 's/.*\[js\] \(SPH650: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-svg-pct-height: ${sph650r:-no result} (SPH650: 10/10 passed)"
[ -n "$sph650seg" ] && printf '%s\n' "$sph650seg" | grep -o '\[js\] SPH650 FAIL.*' | sed 's/^/  /'
[ "$sph650r" = "SPH650: 10/10 passed" ] || fail "svg percentage height through its ratio"
# Unit 627: a CSS mask paints the element's background colour through an
# SVG mask (white / blue / no colour / mask-image: none / colour after the
# mask rule, and the corners outside each). Chromium's RGB at each point;
# 626 drew every mask black.
mit627s=$(ls "$OUT"/snaps/N-*-CSS-mask-image-tint.png 2>/dev/null | head -1)
mit627v=
if [ -n "$mit627s" ]; then
	mit627v=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$mit627s" 30,60 22,52 70,60 62,52 110,60 150,60 190,60 182,52 | awk '{printf "%s,%s,%s ", $2, $3, $4}')
fi
echo "  CSS-mask-image-tint: [${mit627v}]"
[ "$mit627v" = "255,255,255 30,30,30 0,0,255 30,30,30 30,30,30 0,160,0 255,0,0 30,30,30 " ] || fail "mask-image tint"
# Unit 628: a <button>'s ::before / ::after are generated (not an
# <input>'s), and an inline-block's text pseudo-element goes inside it.
# Widths compared within the engine; Chromium 12/12, 627 6/12.
btp628seg=$(pgseg HTML-button-pseudo)
btp628r=$(printf '%s\n' "$btp628seg" | sed -n 's/.*\[js\] \(BTP628: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  HTML-button-pseudo: ${btp628r:-no result} (BTP628: 12/12 passed)"
[ -n "$btp628seg" ] && printf '%s\n' "$btp628seg" | grep -o '\[js\] BTP628 FAIL.*' | sed 's/^/  /'
[ "$btp628r" = "BTP628: 12/12 passed" ] || fail "button / inline-block pseudo-elements"
# Unit 629: percentage min-height / max-height resolve against the
# containing block (the consent-overlay pattern centres), and a definite
# flex height is clamped before alignment. Chromium's values; 628 9/12.
# Unit 630: + an empty block's min-height (px, %, over a height) and no
# margin collapse through it; a min-height parent still collapses its
# top margin with its first child's. 17 checks; 629 13/17.
mmh629seg=$(pgseg CSS-minmax-height-pct)
mmh629r=$(printf '%s\n' "$mmh629seg" | sed -n 's/.*\[js\] \(MMH629: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-minmax-height-pct: ${mmh629r:-no result} (MMH629: 17/17 passed)"
[ -n "$mmh629seg" ] && printf '%s\n' "$mmh629seg" | grep -o '\[js\] MMH629 FAIL.*' | sed 's/^/  /'
[ "$mmh629r" = "MMH629: 17/17 passed" ] || fail "percentage min / max-height, empty-block min-height"
# Unit 631: transform-origin. Two points per row of tf631 (R = red paints,
# w = white): one inside Chromium's transformed extent, one inside the
# old centre-pivot extent -- default, 0% 0%, 100% 100%, left, right
# center, top left, bottom right, 20px 0, 2em 0, center, inline style,
# -webkit-, 3 values, the ::after underline, rotate(90deg) about 0 0.
# 630 matched 4/30 (the two centre rows).
tf631s=$(ls "$OUT"/snaps/N-*-tf631.png 2>/dev/null | head -1)
tf631v=
if [ -n "$tf631s" ]; then
	tf631v=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$tf631s" 40,50 90,50 30,90 85,90 55,130 110,130 30,170 85,170 55,210 110,210 30,245 85,255 110,335 55,315 35,370 88,370 35,410 88,410 40,450 90,450 555,50 610,50 530,90 585,90 555,130 610,130 530,182 590,182 710,350 770,310 | awk '{printf "%s ", ($4 == 0 ? "R" : ($4 == 255 ? "w" : "?"))}')
fi
echo "  tf631: [${tf631v}] ([w R R w w R R w w R R w R w R w R w w R w R R w w R R w R w ])"
[ "$tf631v" = "w R R w w R R w w R R w R w R w R w w R w R R w w R R w R w " ] || fail "transform-origin"
# Unit 632: object-position. Two points per image (R red, B blue, w white):
# none in 120x60 -- default, left, right, left top, top left, right
# bottom, bottom right, left 100%, 10px top, 25% 75%, center bottom, a
# stylesheet `right top`; cover in 60x60 (red | blue halves) -- left,
# right, 30% 50%. Chromium's screenshot; 631 6/30.
op632s=$(ls "$OUT"/snaps/N-*-CSS-object-position-keywords.png 2>/dev/null | head -1)
op632v=
if [ -n "$op632s" ]; then
	op632v=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$op632s" 80,70 30,70 180,70 230,70 430,70 380,70 480,45 530,85 630,45 680,85 880,95 830,55 130,185 80,145 180,185 230,145 335,135 390,175 510,182 510,138 670,160 630,160 780,160 820,160 50,250 75,250 230,275 230,235 430,225 380,265 | awk '{c="?"; if ($2 > 200 && $3 < 60 && $4 < 60) c="R"; else if ($2 < 60 && $3 < 60 && $4 > 200) c="B"; else if ($2 > 200 && $3 > 200 && $4 > 200) c="w"; printf "%s ", c}')
fi
echo "  CSS-object-position-keywords: [${op632v}] ([R w R w R w R w R w R w R w R w R w R w R R B B R B R w R w ])"
[ "$op632v" = "R w R w R w R w R w R w R w R w R w R w R R B B R B R w R w " ] || fail "object-position keywords"
# Unit 633: an image landing inside another content's broadcast walk
# paints -- its REDRAW was dropped by the reentrancy guard. The three late
# images (R B R) and an early one (R); 632 left the late ones white.
lr633s=$(ls "$OUT"/snaps/N-*-IMG-late-redraw.png 2>/dev/null | head -1)
lr633v=
if [ -n "$lr633s" ]; then
	lr633v=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$lr633s" 30,150 170,150 230,150 40,60 | awk '{c="?"; if ($2 > 200 && $3 < 60 && $4 < 60) c="R"; else if ($2 < 60 && $3 < 60 && $4 > 200) c="B"; else if ($2 > 200 && $3 > 200 && $4 > 200) c="w"; printf "%s ", c}')
fi
echo "  IMG-late-redraw: [${lr633v}] ([R B R R ])"
[ "$lr633v" = "R B R R " ] || fail "late image redraw"
# Unit 634: animated images animate (rate-limited). anim634.gif plays once,
# red then blue: both copies (40x40, stretched 80x40) end blue; 633 left
# them on the first frame, red.
an634s=$(ls "$OUT"/snaps/N-*-IMG-gif-animate.png 2>/dev/null | head -1)
an634v=
if [ -n "$an634s" ]; then
	an634v=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$an634s" 40,60 140,60 | awk '{c="?"; if ($2 > 200 && $3 < 60 && $4 < 60) c="R"; else if ($2 < 60 && $3 < 60 && $4 > 200) c="B"; else if ($2 > 200 && $3 > 200 && $4 > 200) c="w"; printf "%s ", c}')
fi
echo "  IMG-gif-animate: [${an634v}] ([B B ])"
[ "$an634v" = "B B " ] || fail "animated image"
# Unit 635: a page whose only activity is a looping GIF settles (its
# animation-only frames are not counted); the snapshot shows the image on
# either frame (A). 634 never settled there.
lp635s=$(ls "$OUT"/snaps/N-*-IMG-gif-loop.png 2>/dev/null | head -1)
lp635v=
if [ -n "$lp635s" ]; then
	lp635v=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$lp635s" 40,60 | awk '{c="?"; if (($2 > 200 && $3 < 60 && $4 < 60) || ($2 < 60 && $3 < 60 && $4 > 200)) c="A"; else if ($2 > 200 && $3 > 200 && $4 > 200) c="w"; printf "%s ", c}')
fi
echo "  IMG-gif-loop: [${lp635v}] ([A ])"
[ "$lp635v" = "A " ] || fail "looping animation settles"
# Unit 636: object-position's 4-value form -- right 10px bottom 5px (both
# orders), right 25% bottom 50%, left 10px top 5px, right 10px top 0; and
# the invalid 3-value right 10px top (centred). Chromium; 635 2/12.
op636s=$(ls "$OUT"/snaps/N-*-CSS-object-position-4value.png 2>/dev/null | head -1)
op636v=
if [ -n "$op636s" ]; then
	op636v=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$op636s" 120,90 65,60 270,90 215,60 415,70 365,70 485,48 540,70 720,45 665,85 830,70 870,70 | awk '{c="?"; if ($2 > 200 && $3 < 60 && $4 < 60) c="R"; else if ($2 < 60 && $3 < 60 && $4 > 200) c="B"; else if ($2 > 200 && $3 > 200 && $4 > 200) c="w"; printf "%s ", c}')
fi
echo "  CSS-object-position-4value: [${op636v}] ([R w R w R w R w R w R w ])"
[ "$op636v" = "R w R w R w R w R w R w " ] || fail "object-position 4-value"
# Unit 637: object-position offsets past the box hang off it, cut at the
# box: -20px 0, 100px 30px, right -10px bottom -10px, 150% (entirely
# outside), cover -50% 0 and 150% 0, and 200px 0 (past the old +-128
# storage). Chromium; 636 6/14.
op637s=$(ls "$OUT"/snaps/N-*-CSS-object-position-overflow.png 2>/dev/null | head -1)
op637v=
if [ -n "$op637s" ]; then
	op637v=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$op637s" 30,60 50,60 280,85 260,85 420,90 405,90 580,70 530,70 665,70 635,70 785,70 815,70 240,150 160,150 | awk '{c="?"; if ($2 > 200 && $3 < 60 && $4 < 60) c="R"; else if ($2 < 60 && $3 < 60 && $4 > 200) c="B"; else if ($2 > 200 && $3 > 200 && $4 > 200) c="w"; printf "%s ", c}')
fi
echo "  CSS-object-position-overflow: [${op637v}] ([R w R w R w w w R w B w R w ])"
[ "$op637v" = "R w R w R w w w R w B w R w " ] || fail "object-position overflow"
# Unit 638: an inline abspos child of a flex is not a flex item (it was
# wrapped in an implied item and shared justify-content / gap).
# Chromium's values; 637 5/12.
fai638seg=$(pgseg CSS-flex-abspos-inline)
fai638r=$(printf '%s\n' "$fai638seg" | sed -n 's/.*\[js\] \(FAI638: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-flex-abspos-inline: ${fai638r:-no result} (FAI638: 12/12 passed)"
[ -n "$fai638seg" ] && printf '%s\n' "$fai638seg" | grep -o '\[js\] FAI638 FAIL.*' | sed 's/^/  /'
[ "$fai638r" = "FAI638: 12/12 passed" ] || fail "inline abspos flex child"
# Unit 639: an abspos child of a grid takes no cell; its static position
# is the padding edge (grid is the containing block) or the content edge
# (an ancestor is). Chromium's values; 638 2/12.
gac639seg=$(pgseg CSS-grid-abspos-child)
gac639r=$(printf '%s\n' "$gac639seg" | sed -n 's/.*\[js\] \(GAC639: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
echo "  CSS-grid-abspos-child: ${gac639r:-no result} (GAC639: 12/12 passed)"
[ -n "$gac639seg" ] && printf '%s\n' "$gac639seg" | grep -o '\[js\] GAC639 FAIL.*' | sed 's/^/  /'
[ "$gac639r" = "GAC639: 12/12 passed" ] || fail "grid abspos child"
# Unit 565: an SVG <img> with a viewBox and no absolute width / height has
# a ratio and no natural size: width:auto takes the containing block's
# width (block and inline), height from the ratio; naturalWidth is 300 x
# 150 fitted to the ratio. The page logs its result (564: 1/11).
vbseg=$(pgseg JS-svg-vb)
vbr=$(printf '%s\n' "$vbseg" | sed -n 's/.*\[js\] \(SVGVB: [0-9]*\/[0-9]* passed.*\)/\1/p' | head -1)
echo "  JS-svg-vb: ${vbr:-no result} (SVGVB: 11/11 passed)"
[ "$vbr" = "SVGVB: 11/11 passed" ] || fail "viewBox-only SVG images fill their container"
# Unit 567: the native selector engine -- interned attribute names,
# per-element facts read once per query, compounds cleared as used,
# querySelector stops at the first match; and the shapes it could only
# approximate (combinators without spaces, 5+ compounds or classes, long
# names) are left to jsQuery (565: a 37-character custom tag found
# nothing). Every answer is checked in order against the polyfill's
# matcher over every element. The page logs its result (565: 8/9).
seseg=$(pgseg JS-selector-engine)
ser=$(printf '%s\n' "$seseg" | sed -n 's/.*\[js\] \(SELENG: [0-9]*\/[0-9]* passed.*\)/\1/p' | head -1)
echo "  JS-selector-engine: ${ser:-no result} (SELENG: 9/9 passed); $(printf '%s\n' "$seseg" | sed -n 's/.*\[js\] SELENG ratio \(.*\)/\1/p' | head -1)"
[ "$ser" = "SELENG: 9/9 passed" ] || fail "selector engine answers in order, exact"
# Unit 569: module scripts fetched on a new TLS connection verify against
# the real CA store (fetch_get_blocking's handles had no SSL context
# function: since patch 477 they carried a placeholder CA only).
mtseg=$(pgseg NET-js-module-tls)
mtr=$(printf '%s\n' "$mtseg" | sed -n 's/.*\[js\] \(MODTLS: [0-9]*\/[0-9]* passed\).*/\1/p' | head -1)
mtc=$(printf '%s\n' "$mtseg" | grep -c "SSL peer certificate or SSH remote key was not OK" || true)
echo "  NET-js-module-tls: ${mtr:-no result} (MODTLS: 1/1 passed); certificate failures ${mtc} (0)"
[ "$mtr" = "MODTLS: 1/1 passed" ] && [ "${mtc:-1}" = 0 ] || fail "module scripts on a new TLS connection verify"
# Unit 571: author sheets enter the selection context in document order
# (they went in the order their entries were made: a <style> a script
# inserts before a <link> won over it). 569: 24 rows differ.
sor=$(fl_rows JS-sheet-order CSS-sheet-order-ref)
echo "  JS-sheet-order: rows $sor (0)"
[ "$sor" = 0 ] || fail "sheets cascade in document order"
# Unit 568: answers memoised on libdom's tree generation (rows 6-8 change
# the tree between calls and check fresh arrays); a repeated query on an
# unchanged tree is a memo hit: repeat/fresh under 0.5 (567: 0.97-0.99).
serr=$(printf '%s\n' "$seseg" | sed -n 's/.*\[js\] SELENG ratio .* repeat\/fresh \([0-9.]*\) .*/\1/p' | head -1)
echo "  JS-selector-engine (568 memo): repeat/fresh ${serr:-?} (under 0.5)"
[ -n "$serr" ] && awk -v r="$serr" 'BEGIN { exit !(r < 0.5) }' || fail "repeated selector queries answered from the memo"
# Patch 511: a style attribute change that can reach nothing below the
# element is taken by its box in place (a padding; a [style] subject
# rule); one that changes an inherited property, the custom properties,
# or a child's style keeps the rebuild. Six steps render row for row as
# at parse time.
sir=$(fl_rows JS-style-inplace CSS-style-inplace-ref)
siseg=$(pgseg JS-style-inplace)
sip=$(printf '%s\n' "$siseg" | grep -c "LIFE rebuild local: style attribute change, the box restyled in place" || true)
sid=$(printf '%s\n' "$siseg" | grep -c "LIFE rebuild local: style in place: declined (an inherited property changes)\|LIFE rebuild local: style in place: declined (its custom properties change)\|LIFE rebuild local: style in place: declined (a child's style changes)" || true)
echo "  JS-style-inplace: rows differing from the parse-time build $sir (0); restyled in place ${sip} (2 or more); inherited / custom property / child declines ${sid} (3 or more)"
[ "$sir" = 0 ] && [ "${sip:-0}" -ge 2 ] && [ "${sid:-0}" -ge 3 ] || fail "style attribute changes restyled in place"
# Unit 512 (QuickJS patch 11): an unanchored regexp search tries the
# pattern only where the code unit can begin a match. Every global match
# of 22 patterns over 14 strings agrees with a sticky-flag emulation (no
# prefilter): the page writes the count and the verdict, the reference
# has them written in.
rpr=$(fl_rows JS-regex-prefilter CSS-regex-prefilter-ref)
echo "  JS-regex-prefilter: rows differing from the written-in verdict $rpr (0)"
[ "$rpr" = 0 ] || fail "regexp first-unit prefilter"
# Unit 543 (QuickJS patch 13): Map / Set / WeakMap key hashes mixed, so
# number and object keys spread over the buckets (every small integer
# key fell in one). Every case agrees with a SameValueZero model (page
# rows written in by the reference); the page logs 4000 integer keys'
# time over 4000 string keys' -- one chain before (~26 on the host),
# ~1 mixed. The ratio must be under 4.
mhr=$(fl_rows JS-map-hash CSS-map-hash-ref)
mhseg=$(pgseg JS-map-hash)
mhq=$(printf '%s\n' "$mhseg" | sed -n 's/.*MAPHASH ratio \([0-9.]*\).*/\1/p' | head -1)
echo "  JS-map-hash: rows differing from the written-in verdict $mhr (0); int-key / string-key time ${mhq:-none} (under 4)"
[ "$mhr" = 0 ] && [ -n "$mhq" ] && awk -v q="$mhq" 'BEGIN { exit !(q < 4) }' || fail "Map / Set key hashing"
# Patch 513: 511's "[style] only in a selector's subject" reads
# parenthesis depth. ":is([style], .x) .c" is no subject [style] (511 read
# the comma as the selector's end: the grandchild kept its old style), so
# that page's style changes keep the rebuild; WordPress core's
# "html :where([style^=border-color], ...)" is the subject's (in place).
# Also an inline-block restyled in place, a box-less element that stays
# box-less (nothing), one that gets a box (rebuilt).
idr=$(fl_rows JS-is-depth CSS-is-depth-ref)
idseg=$(pgseg JS-is-depth)
idp=$(printf '%s\n' "$idseg" | grep -c "LIFE rebuild local: style attribute change, the box restyled in place" || true)
wsr=$(fl_rows JS-where-subject CSS-where-subject-ref)
wsseg=$(pgseg JS-where-subject)
wsp=$(printf '%s\n' "$wsseg" | grep -c "LIFE rebuild local: style attribute change, the box restyled in place" || true)
wsn=$(printf '%s\n' "$wsseg" | grep -c "LIFE rebuild local: style attribute change on an element without a box that stays without one" || true)
wsd=$(printf '%s\n' "$wsseg" | grep -c "LIFE rebuild local: style in place: declined (an element without a box would get one)" || true)
echo "  JS-is-depth: rows $idr (0); restyled in place $idp (0). JS-where-subject: rows $wsr (0); in place ${wsp} (3 or more); box-less stays box-less ${wsn} (1 or more); box-less gets a box ${wsd} (1 or more)"
[ "$idr" = 0 ] && [ "${idp:-1}" -eq 0 ] && [ "$wsr" = 0 ] && [ "${wsp:-0}" -ge 3 ] && [ "${wsn:-0}" -ge 1 ] && [ "${wsd:-0}" -ge 1 ] || fail "[style] subject read through parentheses"
# Patch 515: a batch of marks is laid out once, at its end (was: once per
# answered mark). Three steps of several changes each, one reading
# offsetHeight after its changes (the flush answers the batch, laid out
# once): rows 0 against the same steps at parse time, the heights read
# written in; at least two batches fold layouts.
blr=$(fl_rows JS-batch-layout CSS-batch-layout-ref)
blseg=$(pgseg JS-batch-layout)
blf=$(printf '%s\n' "$blseg" | grep -c "LIFE rebuild local: one layout for the batch" || true)
echo "  JS-batch-layout: rows differing from the parse-time build $blr (0); batches laid out once with layouts folded ${blf} (2 or more)"
[ "$blr" = 0 ] && [ "${blf:-0}" -ge 2 ] || fail "one layout per batch"
# Patch 519: a structural pseudo-class inside :not() / :is() keeps its
# outer compound's parent / ancestor context (506 kept it for plain
# compounds): appends and inserts outside the context have no hits, the
# real flips are still restyled; rows 0 against parse time.
sor=$(fl_rows JS-struct-outer CSS-struct-outer-ref)
soseg=$(pgseg JS-struct-outer)
sox=$(printf '%s\n' "$soseg" | sed -n "s/.*LIFE rebuild local: a structural rule's context is not this parent (x\\([0-9]*\\)).*/\\1/p" | awk '{s+=$1} END {print s+0}')	# unit 645: summed
soh=$(printf '%s\n' "$soseg" | grep -c "LIFE rebuild local: structural check: a structural rule matches a sibling" || true)
echo "  JS-struct-outer: rows differing from the parse-time build $sor (0); contexts ruled out ${sox} (2 or more); real flips found ${soh} (3 or more)"
[ "$sor" = 0 ] && [ "${sox:-0}" -ge 2 ] && [ "${soh:-0}" -ge 3 ] || fail "structural rules inside :not() keep their context"
# Patch 520: an element an id change gives a box is placed in its parent
# (flex and block) as an insertion, not its parent restyled whole; rows 0.
gbr=$(fl_rows JS-gains-box CSS-gains-box-ref)
gbseg=$(pgseg JS-gains-box)
gbp=$(printf '%s\n' "$gbseg" | grep -c "an element gets a box, placed in its parent" || true)
echo "  JS-gains-box: rows differing from the parse-time build $gbr (0); new boxes placed in their parents ${gbp} (2 or more)"
[ "$gbr" = 0 ] && [ "${gbp:-0}" -ge 2 ] || fail "an element that gains a box placed in its parent"
# Patch 521: parsed text joins the Text node before it (character
# references, CR/LF, comments, innerHTML, title, textarea, a script between,
# 5000 references in a run); the answers read from the DOM, row for row
# against the answers written in.
tjr=$(fl_rows JS-text-join CSS-text-join-ref)
echo "  JS-text-join: rows differing from the answers written in $tjr (0)"
[ "$tjr" = 0 ] || fail "parsed text joins the Text node before it"
# Patch 522: 1050 callbacks queued in one task (700 timeouts, every 7th
# cleared; 300 setImmediate; 50 rAF) all run, in order, none cleared; the
# arena grows instead of evicting (no "arena FULL" in the page's segment).
tbr=$(fl_rows JS-timer-burst CSS-timer-burst-ref)
tbseg=$(pgseg JS-timer-burst)
tbe=$(printf '%s\n' "$tbseg" | grep -c "arena FULL" || true)
echo "  JS-timer-burst: rows differing from the answers written in $tbr (0); timers evicted ${tbe} (0)"
[ "$tbr" = 0 ] && [ "${tbe:-1}" -eq 0 ] || fail "a burst of timers past 256 all run"
# Patch 524: MutationObserver records matched by one walk per record (native)
# -- what each observer receives, row for row against Chromium's answers
# (subtree or not, attributeFilter, two registrations' old value, the
# document, characterData, creation order, a disconnect from an earlier
# callback, records from before observe(), 40 targets).
mor=$(fl_rows JS-mutobs-match CSS-mutobs-match-ref)
echo "  JS-mutobs-match: rows differing from Chromium's answers $mor (0)"
[ "$mor" = 0 ] || fail "MutationObserver records matched as Chromium"
# Patch 525: the document's own child list (childNodes, first/lastChild,
# doctype, comment append / insert / remove / replace, the errors, the
# MutationObserver records), row for row against Chromium's answers.
dtr=$(fl_rows JS-doc-tree CSS-doc-tree-ref)
echo "  JS-doc-tree: rows differing from Chromium's answers $dtr (0)"
[ "$dtr" = 0 ] || fail "the document's child list as Chromium"
# Patch 526: a flex box rebuilt whole in a display: table element is placed
# in its old anonymous cell (3), no full reconvert; rows 0.
fitr=$(fl_rows JS-flex-in-table CSS-flex-in-table-ref)
fitseg=$(pgseg JS-flex-in-table)
fitp=$(printf '%s\n' "$fitseg" | grep -c "placed in its old anonymous cell" || true)
fitf=$(printf '%s\n' "$fitseg" | grep -c "LIFE BATCHCAUSE cause=" || true)
echo "  JS-flex-in-table: rows differing from the parse-time build $fitr (0); placed in the old cell ${fitp} (2 or more); full reconverts ${fitf} (0)"
[ "$fitr" = 0 ] && [ "${fitp:-0}" -ge 2 ] && [ "${fitf:-1}" -eq 0 ] || fail "a flex box rebuilt in a table placed in its old cell"
# Patch 527: a mark made before the first box build is dropped (the head
# script's class on <html>); rows 0. (Fragment links unvisited: file: pages
# never enter the history, so only http pages show it -- wikipedia.)
vfr=$(fl_rows JS-visited-frag CSS-visited-frag-ref)
vfseg=$(pgseg JS-visited-frag)
vfb=$(printf '%s\n' "$vfseg" | grep -c "a change before the first box build, nothing to rebuild" || true)
echo "  JS-visited-frag: rows differing from the parse-time build $vfr (0); marks before the first build dropped ${vfb} (1 or more)"
[ "$vfr" = 0 ] && [ "${vfb:-0}" -ge 1 ] || fail "a mark before the first box build is dropped"
# Patch 529: an id change on an element out of the document by the batch
# (jQuery's selector support test) is nothing to rebuild -- no
# whole-document walk; rows 0.
idr=$(fl_rows JS-id-detached CSS-id-detached-ref)
idseg=$(pgseg JS-id-detached)
ido=$(printf '%s\n' "$idseg" | grep -c "id change on an element outside the document, nothing to rebuild" || true)
idw=$(printf '%s\n' "$idseg" | grep -c "id change on an element with no box, the document re-cascaded" || true)
echo "  JS-id-detached: rows differing from the parse-time build $idr (0); outside the document ${ido} (1 or more); whole-document walks ${idw} (0)"
[ "$idr" = 0 ] && [ "${ido:-0}" -ge 1 ] && [ "${idw:-1}" -eq 0 ] || fail "an id change outside the document rebuilds nothing"
# Patch 530: QuickJS's small blocks from the pool -- allocation-heavy JS
# answers as Chromium does (rows 0), and the pool was used (blocks reused,
# logged at each heap's teardown).
apr=$(fl_rows JS-alloc-pool CSS-alloc-pool-ref)
apu=$(grep -c "LIFE qjs pool: [1-9][0-9]* blocks reused" "$R/netsurf.log" || true)
echo "  JS-alloc-pool: rows differing from Chromium's answers $apr (0); heaps that reused pool blocks ${apu} (1 or more)"
[ "$apr" = 0 ] && [ "${apu:-0}" -ge 1 ] || fail "QuickJS's small-block pool"
# Patch 373: a change in a block with ::before/::after, or content
# arriving in an empty block, builds the block again on its own (before:
# a full rebuild, "block is not one line container"). Both pages render
# row for row as the same steps at parse time; a sibling rule testing
# :empty and a counting block (patch 374: its own ::before increments a
# counter) keep the full rebuild.
ger=$(fl_rows JS-gen-empty CSS-gen-empty-ref)
ges=$(fl_rows JS-gen-empty-sib CSS-gen-empty-sib-ref)
gel=$(grep -c "LIFE rebuild local: \(a block with generated content\|content in an empty block\), the block built again" "$R/netsurf.log" || true)
# Patch 471: the :empty rule's parent rebuild (450) now passes the
# parent's counting when its counters enter it at 0 and its counting is
# unchanged -- the decline or that rebuild both count; rows 0 decides.
gee=$(grep -c "LIFE rebuild local: declined (a sibling rule tests :empty)\|a sibling rule tests :empty: the parent, built again whole" "$R/netsurf.log" || true)
gec=$(grep -c "LIFE rebuild local: declined (the restyled block takes part in counting)" "$R/netsurf.log" || true)
echo "  JS-gen-empty: rows differing from the parse-time build $ger (0), sibling/counter page $ges (0); ${gel} blocks built again (8 or more); :empty sibling rule declined or its parent rebuilt ${gee} (1 or more), counting block ${gec} (1 or more)"
[ "$ger" = 0 ] && [ "$ges" = 0 ] && [ "${gel:-0}" -ge 8 ] &&
	[ "${gee:-0}" -ge 1 ] && [ "${gec:-0}" -ge 1 ] ||
	fail "generated-content and empty blocks built again"
# Patch 374: on a page that shows a counter, local builds go on unless
# the rebuilt subtree takes part in counting (before: 369/372/373
# declined on any counter in page CSS, and the line path never checked).
# The nine-step page renders row for row as the same steps at parse time;
# its five non-counting changes are taken locally, a numbered heading, a
# line holding a span that shows or increments the counter, and a flex
# holding a counting item keep the full rebuild.
k374r=$(fl_rows JS-counters-local CSS-counters-local-ref)
k374l=$(pgseg JS-counters-local |
	grep -c "LIFE rebuild local: \(rebuilt and laid out\|flex or grid box restyled\|table restyled\|.*the block built again\)" || true)
k374b=$(grep -c "LIFE rebuild local: declined (the restyled block takes part in counting)" "$R/netsurf.log" || true)
k374n=$(grep -c "LIFE rebuild local: declined (the line takes part in counting)" "$R/netsurf.log" || true)
# Patch 471: a counting flex box is now rebuilt alone when its counters
# enter it at 0 and its counting is unchanged (or given up when it
# changed): either line, or the decline, counts as the flex case handled
k374f=$(grep -c "LIFE rebuild local: declined (the restyled flex or grid box takes part in counting)\|restyled box counts, its counting unchanged\|restyled box's counting changed, full reconvert" "$R/netsurf.log" || true)
k374o=$(grep -c "LIFE rebuild local: declined (a counter shown in page CSS)\|could reach outside its \(table\|flex\)" "$R/netsurf.log" || true)
echo "  JS-counters-local: rows differing from the parse-time build $k374r (0); ${k374l} changes built locally on the page (5 or more); counting declines: block ${k374b}, line ${k374n}, flex (declined or 471) ${k374f} (1 or more each); page-wide counter declines ${k374o} (0)"
[ "$k374r" = 0 ] && [ "${k374l:-0}" -ge 5 ] && [ "${k374b:-0}" -ge 1 ] &&
	[ "${k374n:-0}" -ge 1 ] && [ "${k374f:-0}" -ge 1 ] && [ "${k374o:-0}" = 0 ] ||
	fail "counters across a local build"
# Patch 374, objects: a local rebuild never frees a box an object entry
# points at (a CSS background image too: the entry's load callback and the
# full reconvert's relink read o->box -- rte crashed there). The page
# renders row for row as the same steps at parse time; the backgrounded
# line declines, the plain ones stay local. Patch 375: the backgrounded
# track is restyled alone, its entries moved to the new boxes.
k374bgr=$(fl_rows JS-bg-objects CSS-bg-objects-ref)
k374bgf=$(grep -c "LIFE rebuild local: declined (an object (a background) is in the restyled flex or grid box)\|declined (restyled flex or grid box holds objects" "$R/netsurf.log" || true)
# Patch 474: the backgrounded line's block is now built again whole (its
# objects relinked, 375) instead of declining -- either counts; rows 0
# says the background is still drawn
k374bgl=$(grep -c "LIFE rebuild local: declined (an object (a background) is in the line)\|an object (a background) is in the line, the block built again whole" "$R/netsurf.log" || true)
echo "  JS-bg-objects: rows differing from the parse-time build $k374bgr (0); flex declines on objects ${k374bgf} (0, patch 375); backgrounded line declined or its block rebuilt ${k374bgl} (1 or more)"
[ "$k374bgr" = 0 ] && [ "${k374bgf:-0}" = 0 ] && [ "${k374bgl:-0}" -ge 1 ] ||
	fail "local rebuilds keep the boxes objects point at"
# Patch 375: a restyled flex, block or table holding images or background
# images is rebuilt alone, its object entries moved to the new boxes
# (before: declined). The page renders row for row as the same steps at
# parse time -- every image still drawn -- with four changes local.
k375r=$(fl_rows JS-objects-relink CSS-objects-relink-ref)
k375l=$(pgseg JS-objects-relink |
	grep -c "LIFE rebuild local: \(flex or grid box restyled\|block restyled\|table restyled\|\(style attribute\|class\) change, the box restyled in place\)" || true)
# (Patch 511: the first step's style change keeps the box and its objects
# -- restyled in place, nothing to relink -- and counts as local; since
# unit 895 so does a class change.)
k375o=$(grep -c "LIFE rebuild local: objects re-pointed [1-9]" "$R/netsurf.log" || true)
echo "  JS-objects-relink: rows differing from the parse-time build $k375r (0); ${k375l} changes rebuilt locally on the page (4 or more); ${k375o} rebuilds re-pointed objects (2 or more)"
[ "$k375r" = 0 ] && [ "${k375l:-0}" -ge 4 ] && [ "${k375o:-0}" -ge 2 ] ||
	fail "objects carried over by local rebuilds"
# Patch 376: a class or style change on a block holding more than text
# (child blocks, images) builds the block again whole and lays the page
# out once (before: "restyled element is not a plain block of text", a
# full rebuild). The page renders row for row as the same steps at parse
# time; a list and a block holding a float keep the full rebuild.
k376r=$(fl_rows JS-block-subtree CSS-block-subtree-ref)
k376l=$(pgseg JS-block-subtree |
	grep -c "LIFE rebuild local: block subtree restyled\|LIFE rebuild local: \(style attribute\|class\) change, the box restyled in place" || true)
# (Patch 511: the style steps whose change reaches nothing below are
# restyled in place -- local too; rows 0 says they lay out right.)
k376d=$(grep -c "LIFE rebuild local: declined (restyled block holds floats or list markers)" "$R/netsurf.log" || true)
# (Patch 420: the list and the block holding a float are restyled alone
# too now -- 7 subtrees, no float/marker declines.)
echo "  JS-block-subtree: rows differing from the parse-time build $k376r (0); ${k376l} block subtrees restyled on the page (7 or more); floats/markers declines ${k376d} (0)"
[ "$k376r" = 0 ] && [ "${k376l:-0}" -ge 7 ] && [ "${k376d:-1}" -eq 0 ] ||
	fail "non-plain blocks restyled alone"
# Patch 684: an inert attribute change that no selector uses outside a
# subject compound and that leaves the element's style as it is answers
# as a no-op, not a sibling-risk parent rebuild (GitHub: 441-781
# re-selections saved per change). The page's title is Chromium-verified
# (PASS with all six computed colours). The counters bite where the
# title cannot: the data-probe value-only change still renders right
# without patch 684 but takes the parent rebuild (no-op count 0);
# the three sibling controls ([data-sib] + #sib2, [data-sib2] ~ #sib3,
# [aria-expanded] + .menu) change only a following sibling's match, so
# dropping the non-subject guard in html_rl_attr_change_noop no-ops
# them and the title FAILs; and data-y inside :has() must not no-op
# either (patch 684 Review 1: :has() is not subject-only), even
# though this libcss never matches :has() so #hasnext's colour cannot
# be asserted in the title -- hence 6 rebuilds, one per control.
k684t=$(sed -n 's/.*gw title: \(684 PASS.*\)/\1/p' "$R/log.txt" | tail -1)
k684n=$(pgseg JS-attr-noop |
	grep -c "names no selector and leaves the style as it is" || true)
k684r=$(pgseg JS-attr-noop | grep -c "block subtree restyled" || true)
k684y=$(pgseg JS-attr-noop |
	grep -c "data-y attribute change names no selector" || true)
echo "  JS-attr-noop: title '${k684t:-MISSING}'; attr no-ops ${k684n} (1 or more); parent rebuilds for the six controls ${k684r} (6 or more); data-y no-ops ${k684y} (0)"
[ -n "$k684t" ] && [ "${k684n:-0}" -ge 1 ] && [ "${k684r:-0}" -ge 6 ] && [ "${k684y:-1}" -eq 0 ] ||
	fail "inert attribute change not answered as a no-op"
# Patch 377: blocks inserted into or removed from a parent that also
# holds flex/grid/table boxes, inline content or a <script> are placed
# locally and the page laid out whole (before: "parent holds more than
# blocks", a full rebuild). The page renders row for row as the same steps
# at parse time; a block that would split a line, a removal that would
# join two lines and a removed inline element keep the full rebuild.
k377r=$(fl_rows JS-mixed-siblings CSS-mixed-siblings-ref)
k377l=$(pgseg JS-mixed-siblings |
	grep -c "LIFE rebuild local: blocks rebuilt ([0-9]* added, [0-9]* removed), full layout (\(flex, grid or table\|inline content\) among the blocks)" || true)
k377s=$(grep -c "LIFE rebuild local: declined (new block would split a line)" "$R/netsurf.log" || true)
# Patch 444: the removal that joins two lines is now built again whole
# (k377j counts that, in this page's window; a join decline anywhere fails)
k377j=$(pgseg JS-mixed-siblings |
	grep -c "LIFE rebuild local: a removal joining two lines, built again whole" || true)
k377jd=$(grep -c "LIFE rebuild local: declined (removal would join two lines)" "$R/netsurf.log" || true)
k377e=$(grep -c "LIFE rebuild local: declined (inline content among the blocks lost an element)" "$R/netsurf.log" || true)
k377f=$(grep -c "LIFE rebuild local: new box normalised as a \(flex or grid\|table\)" "$R/netsurf.log" || true)
echo "  JS-mixed-siblings: rows differing from the parse-time build $k377r (0); ${k377l} block changes placed among mixed siblings (5 or more); declined: split ${k377s}, inline element lost ${k377e} (1 or more each); joining removal built whole ${k377j} (1 or more), join declines ${k377jd} (0); new flex boxes ${k377f} (1 or more)"
[ "$k377r" = 0 ] && [ "${k377l:-0}" -ge 5 ] && [ "${k377s:-0}" -ge 1 ] &&
	[ "${k377j:-0}" -ge 1 ] && [ "${k377jd:-1}" -eq 0 ] && [ "${k377e:-0}" -ge 1 ] && [ "${k377f:-0}" -ge 1 ] ||
	fail "block changes among mixed siblings"
# Patch 378: a child-list change that adds or removes no element with a
# box (a <script> appended to <body> or <html>) needs no rebuild, and an
# <iframe> or <img> appended at the end is built alone (before: full
# rebuilds, "new element is not a plain block"). Both pages render row for
# row as the same steps at parse time; a <script> that takes a <p>'s
# :first-child keeps the full rebuild, as does an <iframe> mid-page.
# Patch 404: that :first-child match is now answered by rebuilding the
# parent's subtree (405: or by restyling the matching sibling alone); the
# guard is counted where it fires (its structural check line) and must be
# answered by one of the paths, still row for row.
k378r=$(fl_rows JS-late-append CSS-late-append-ref)
k378s=$(fl_rows JS-late-append-struct CSS-late-append-struct-ref)
k378n=$(grep -c "LIFE rebuild local: child list changed only in elements with no box" "$R/netsurf.log" || true)
k378a=$(grep -c "LIFE rebuild local: an iframe or image appended at the end, built alone" "$R/netsurf.log" || true)
k378g=$(pgseg JS-late-append-struct |
	grep -c "LIFE rebuild local: structural check: a structural rule matches a sibling" || true)
k378h=$(pgseg JS-late-append-struct |
	grep -c "LIFE rebuild local: structural change: the parent's subtree rebuilt\|LIFE rebuild local: structural change: [0-9]* matching siblings\{0,1\} restyled alone\|LIFE rebuild local: declined (structural selectors or counters in page CSS)" || true)
echo "  JS-late-append: rows differing from the parse-time build $k378r (0), :first-child page $k378s (0); ${k378n} child-list changes needing no rebuild (2 or more); ${k378a} iframes/images appended alone (2 or more); :first-child guard ${k378g} (1 or more), answered ${k378h} (1 or more)"
[ "$k378r" = 0 ] && [ "$k378s" = 0 ] && [ "${k378n:-0}" -ge 2 ] &&
	[ "${k378a:-0}" -ge 2 ] && [ "${k378g:-0}" -ge 1 ] && [ "${k378h:-0}" -ge 1 ] ||
	fail "late appends and boxless child-list changes"
# Patch 379: the structural/counter check is scoped to the parent's
# children (before: page-wide, patch 192). On a page with :nth-child,
# :first-of-type, :first-child and counters, a block into an unreached box,
# a <script> and a <div> among first-of-type paragraphs stay local; an
# <li> into the striped list, a <p> among the paragraphs and the counting
# headings decline. Renders row for row as the same steps at parse time.
k379r=$(fl_rows JS-struct-scoped CSS-struct-scoped-ref)
k379seg=$(pgseg JS-struct-scoped)
k379l=$(printf '%s\n' "$k379seg" | grep -c "LIFE rebuild local: blocks placed\|LIFE rebuild local: child list changed only" || true)
k379s=$(printf '%s\n' "$k379seg" | grep -c "LIFE rebuild local: structural check: a structural rule matches a sibling" || true)
k379c=$(printf '%s\n' "$k379seg" | grep -c "declined (a removed block takes part in counting)\|building a new block takes part in counting" || true)
echo "  JS-struct-scoped: rows differing from the parse-time build $k379r (0); ${k379l} changes local on the page (3 or more); structural rule matches ${k379s} (2 or more); counting ${k379c} (2 or more)"
[ "$k379r" = 0 ] && [ "${k379l:-0}" -ge 3 ] && [ "${k379s:-0}" -ge 2 ] &&
	[ "${k379c:-0}" -ge 2 ] || fail "structural check scoped to the parent"
# Patch 380: a structural rule counting earlier siblings flips only after
# a change, one counting later siblings only before it, and :first-child /
# :last-child only for the child that is or was first or last. youtube's
# shape: a bare :first-child rule with <iframe>s and <script>s appended at
# the end. Renders row for row as the same steps at parse time; four
# changes local, three declined (two positional, a <script> removal
# whole).
k380r=$(fl_rows JS-struct-dir CSS-struct-dir-ref)
k380seg=$(pgseg JS-struct-dir)
k380l=$(printf '%s\n' "$k380seg" | grep -c "LIFE rebuild local: blocks rebuilt\|LIFE rebuild local: blocks placed\|LIFE rebuild local: child list changed only" || true)
k380p=$(printf '%s\n' "$k380seg" | grep -c "LIFE rebuild local: structural range positional" || true)
k380w=$(printf '%s\n' "$k380seg" | grep -c "LIFE rebuild local: structural range whole" || true)
# Patch 404: the structural matches are answered by rebuilding the
# parent's subtree, not the page (#box's new first child, #ps's new last
# child; <body>'s two removed scripts) -- still row for row as the
# parse-time build. Patch 405 answers #box's and #ps's by restyling the
# flipped sibling alone; either answer counts.
k404s=$(printf '%s\n' "$k380seg" | grep -c "LIFE rebuild local: structural change: the parent's subtree rebuilt\|LIFE rebuild local: structural change: [0-9]* matching siblings\{0,1\} restyled alone" || true)
echo "  JS-struct-dir: rows differing from the parse-time build $k380r (0); ${k380l} changes local on the page (5 or more); declines: positional ${k380p} (2 or more), whole range ${k380w} (1 or more); structural matches answered locally ${k404s} (2 or more)"
[ "$k380r" = 0 ] && [ "${k380l:-0}" -ge 5 ] && [ "${k380p:-0}" -ge 2 ] &&
	[ "${k380w:-0}" -ge 1 ] && [ "${k404s:-0}" -ge 2 ] || fail "structural check by direction"
# Patch 405: a structural match on a bounded compound with no sibling
# combinator after it restyles only the matching siblings -- in containers
# holding an <iframe> and a text field, where 404's whole-parent rebuild
# declines. Row for row as the parse-time build; the "+" case (an .item
# inserted first, .item:first-child + .item) still takes the full rebuild
# (patch 198's sibling check declines it before any narrowing).
k405r=$(fl_rows JS-struct-hits CSS-struct-hits-ref)
k405seg=$(pgseg JS-struct-hits)
k405n=$(printf '%s\n' "$k405seg" | grep -c "LIFE rebuild local: structural change: [0-9]* matching siblings\{0,1\} restyled alone" || true)
k405d=$(printf '%s\n' "$k405seg" | grep -c "LIFE rebuild local: declined (" || true)
k406l=$(printf '%s\n' "$k405seg" | grep -c "restyled alone in [0-9]* us ([0-9]* so far), leaf boxes in place" || true)
# Patch 406: the <iframe> under #c5 > :last-child is restyled in place,
# and the quoted-attribute compound stays bounded (restyled alone).
# Patch 446: the "+" case (an .item inserted first, .item:first-child +
# .item) builds the parent again whole, its frame handed over (428),
# instead of declining into the full rebuild.
k405p=$(printf '%s\n' "$k405seg" | grep -c "LIFE rebuild local: sibling rule may reach" || true)	# unit 966: styled alone
echo "  JS-struct-hits: rows differing from the parse-time build $k405r (0); matching siblings restyled alone ${k405n} (6 or more); leaf boxes restyled in place ${k406l} (1 or more); sibling-combinator case: styled alone ${k405p} (1 or more), declines ${k405d} (0)"
[ "$k405r" = 0 ] && [ "${k405n:-0}" -ge 6 ] && [ "${k406l:-0}" -ge 1 ] && [ "${k405p:-0}" -ge 1 ] && [ "${k405d:-1}" -eq 0 ] || fail "structural matches restyled alone"
# Patch 407: a leaf element (an image, an iframe, a form control) inserted
# between blocks is built alone and given a line of its own; an image next
# to inline text still takes the full rebuild. Row for row as the
# parse-time build.
k407r=$(fl_rows JS-leaf-insert CSS-leaf-insert-ref)
k407seg=$(pgseg JS-leaf-insert)
k407a=$(printf '%s\n' "$k407seg" | grep -c "LIFE rebuild local: a leaf element inserted between blocks, built alone" || true)
k407m=$(printf '%s\n' "$k407seg" | grep -c "LIFE rebuild local: leaf element placed in a line of its own" || true)
k407d=$(printf '%s\n' "$k407seg" | grep -c "LIFE rebuild local: declined (" || true)
# (Patch 425: the image next to inline text no longer declines -- its
# block is built again whole.)
k407w=$(printf '%s\n' "$k407seg" | grep -c "new content is not plain inline, the block built again whole" || true)
echo "  JS-leaf-insert: rows differing from the parse-time build $k407r (0); leaves built alone ${k407a} (6 or more), moved into a line of their own ${k407m} (4 or more); next to inline text: block built whole ${k407w} (1 or more), declined ${k407d}"
[ "$k407r" = 0 ] && [ "${k407a:-0}" -ge 6 ] && [ "${k407m:-0}" -ge 4 ] && [ "${k407w:-0}" -ge 1 ] || fail "leaf elements inserted between blocks"
# Patch 408: on the page's flex container, a <script> appended and an
# inert attribute set need no rebuild (were: "nearest box is not a block").
k408c=$(printf '%s\n' "$k407seg" | grep -c "LIFE rebuild local: child list changed only in elements with no box" || true)
# (Patch 425: the earlier image step no longer takes a full rebuild, the
# timing moves, and the aria-expanded mark arrives alone: a render
# decline, no rebuild either -- both answers count.)
k408a=$(printf '%s\n' "$k407seg" | grep -c "LIFE rebuild local: attribute on a box that is not a block, nothing to rebuild\|LIFE render decline slot=[0-9]* kind=1 " || true)
echo "  JS-leaf-insert (flex container): box-less child-list no-op ${k408c} (1 or more); inert attribute no-op ${k408a} (1 or more)"
[ "${k408c:-0}" -ge 1 ] && [ "${k408a:-0}" -ge 1 ] || fail "flex container child list and inert attribute"
# Patch 409: on a sheet patch 186 gives up on (.q:hover + .q), style
# attribute changes decline only for a + or ~ after a [style] selector:
# the escaped-class / descendant-[style] page takes them locally, the
# [style*="display: none"] + p page still declines (its <p> turns red);
# both row for row as their parse-time builds. (Patch 410: the page list
# may hold 384.)
k409lr=$(fl_rows JS-style-sib-local CSS-style-sib-local-ref)
k409rr=$(fl_rows JS-style-sib-risk CSS-style-sib-risk-ref)
k409lseg=$(pgseg JS-style-sib-local)
k409rseg=$(pgseg JS-style-sib-risk)
k409l=$(printf '%s\n' "$k409lseg" | grep -c "LIFE rebuild local: style attribute change, as a class change" || true)
k409ld=$(printf '%s\n' "$k409lseg" | grep -c "declined (a sibling selector can match on the style attribute)" || true)
k409rd=$(printf '%s\n' "$k409rseg" | grep -c "declined (a sibling selector can match on the style attribute)" || true)
# Patch 445: the risk page's change (its <p> turns red through
# [style*="display: none"] + p) builds the parent again whole instead
k409rp=$(printf '%s\n' "$k409rseg" | grep -c "a sibling selector can match on the style attribute: the parent, built again whole" || true)
echo "  JS-style-sib: local page rows $k409lr (0), style changes local ${k409l} (3 or more), style-sibling declines ${k409ld} (0); risk page rows $k409rr (0), parent rebuilt ${k409rp} (1 or more), declines ${k409rd} (0)"
[ "$k409lr" = 0 ] && [ "$k409rr" = 0 ] && [ "${k409l:-0}" -ge 3 ] && [ "${k409ld:-1}" -eq 0 ] &&
	[ "${k409rp:-0}" -ge 1 ] && [ "${k409rd:-1}" -eq 0 ] || fail "style attribute changes on a sheet the sibling scan gave up on"
# Patch 412: a selector the sibling parser cannot read but with no + ~
# :empty :has() leaves the sheet precise -- JS-sib-unreadable's inserts
# and removal are placed locally; the style-sib-risk page, whose sheet
# keeps an unreadable "+" selector, still declines its block insert.
k412r=$(fl_rows JS-sib-unreadable CSS-sib-unreadable-ref)
k412seg=$(pgseg JS-sib-unreadable)
k412l=$(printf '%s\n' "$k412seg" | grep -c "LIFE rebuild local: blocks placed\|LIFE rebuild local: blocks rebuilt" || true)
k412d=$(printf '%s\n' "$k412seg" | grep -c "declined (sibling combinator may restyle on insert/remove)" || true)
# Patch 446: the style-sib-risk page's block insert (its sheet keeps an
# unreadable "+" selector) builds the parent again whole instead
k412n=$(printf '%s\n' "$k409rseg" | grep -c "LIFE rebuild local: sibling rule may reach" || true)	# unit 966: styled alone
k412nd=$(printf '%s\n' "$k409rseg" | grep -c "declined (sibling combinator may restyle on insert/remove)" || true)
echo "  JS-sib-unreadable: rows $k412r (0), block changes local ${k412l} (3 or more), sibling declines ${k412d} (0); style-sib-risk block insert: styled alone ${k412n} (1 or more), declined ${k412nd} (0)"
[ "$k412r" = 0 ] && [ "${k412l:-0}" -ge 3 ] && [ "${k412d:-1}" -eq 0 ] && [ "${k412n:-0}" -ge 1 ] && [ "${k412nd:-1}" -eq 0 ] || fail "unreadable selectors without sibling syntax"
# Patch 413: a bare *, a comment before @font-face, a plain pseudo-class
# in a left compound no longer make the sheet conservative -- the block
# inserted into .u is placed locally -- while the .a inserted after the
# first-child .a still declines (broad matches of both cannot be compared).
k413r=$(fl_rows JS-sib-universal CSS-sib-universal-ref)
k413seg=$(pgseg JS-sib-universal)
k413l=$(printf '%s\n' "$k413seg" | grep -c "LIFE rebuild local: blocks placed\|LIFE rebuild local: blocks rebuilt" || true)
k413d=$(printf '%s\n' "$k413seg" | grep -c "declined (sibling combinator may restyle on insert/remove)" || true)
# Patch 446: the .a insert builds the parent again whole (was a decline)
k413p=$(printf '%s\n' "$k413seg" | grep -c "LIFE rebuild local: sibling rule may reach" || true)	# unit 966: styled alone
# (Patch 416: :has() never matches in this libcss, so .hb:has(> .hx) is
# dropped from the sibling scan -- the .hx insert is placed locally now;
# its border never showed, in the parse-time page either.)
echo "  JS-sib-universal: rows $k413r (0), block changes local ${k413l} (2 or more), the .a insert: styled alone ${k413p} (1), declined ${k413d} (0)"
[ "$k413r" = 0 ] && [ "${k413l:-0}" -ge 2 ] && [ "${k413p:-0}" -eq 1 ] && [ "${k413d:-1}" -eq 0 ] || fail "universal, font-face comment, plain left pseudo, :has(> x)"
# Patch 414: class changes whose tokens no selector names restyle nothing
# (<html>, <body>, a div: 4); .dark on <html>, .md\3a hide and a [class*=]
# class still restyle -- those three are never answered as no-ops.
k414r=$(fl_rows JS-class-unnamed CSS-class-unnamed-ref)
k414seg=$(pgseg JS-class-unnamed)
k414n=$(printf '%s\n' "$k414seg" | grep -c "class change names no selector" || true)
k414ar=$(fl_rows JS-class-unnamed-attr CSS-class-unnamed-attr-ref)
k414aseg=$(pgseg JS-class-unnamed-attr)
k414an=$(printf '%s\n' "$k414aseg" | grep -c "class change names no selector" || true)
echo "  JS-class-unnamed: rows $k414r (0), class changes answered as no-ops ${k414n} (4); [class*=] page rows $k414ar (0), no-ops ${k414an} (0)"
[ "$k414r" = 0 ] && [ "${k414n:-0}" -eq 4 ] && [ "$k414ar" = 0 ] && [ "${k414an:-1}" -eq 0 ] || fail "class changes no selector names"
# Patch 415: sheet marks no longer make the batch coarse. A sheet that
# matches nothing, alone and beside a paragraph's new text, restyles
# nothing (2); a class change with the still-pending sheet that styles it,
# and a sheet that restyles the paragraphs, took the full rebuild (the
# re-cascade declined, 2). Patch 447: those two are restyled in place.
k415r=$(fl_rows JS-sheet-noop CSS-sheet-noop-ref)
k415seg=$(pgseg JS-sheet-noop)
k415n=$(printf '%s\n' "$k415seg" | grep -c "sheet change restyles nothing" || true)
k415d=$(printf '%s\n' "$k415seg" | grep -c "sheet change: declined (an element's style changes" || true)
k415i=$(printf '%s\n' "$k415seg" | grep -c "sheet change: [0-9]* element(s) restyled in place" || true)
echo "  JS-sheet-noop: rows $k415r (0), sheet batches restyling nothing ${k415n} (1 or more), restyled in place ${k415i} (1 or more), re-cascade declines ${k415d} (0)"
[ "$k415r" = 0 ] && [ "${k415n:-0}" -ge 1 ] && [ "${k415i:-0}" -ge 1 ] && [ "${k415d:-1}" -eq 0 ] || fail "sheet batches that restyle nothing"
# Patch 416: plain inline elements between blocks are built alone and
# moved into a line of their own (2), one appended after a block gets a
# line at the end (1); a span holding an image still declines (1).
k416r=$(fl_rows JS-inline-mid CSS-inline-mid-ref)
k416seg=$(pgseg JS-inline-mid)
k416m=$(printf '%s\n' "$k416seg" | grep -c "an inline element inserted between blocks, built alone" || true)
k416e=$(printf '%s\n' "$k416seg" | grep -c "an inline element appended at the end, built alone" || true)
k416p=$(printf '%s\n' "$k416seg" | grep -c "leaf element placed in a line of its own" || true)
# patch 457: the image span builds the parent again whole (was a decline)
k416d=$(printf '%s\n' "$k416seg" | grep -c "declined (new element is not a plain block\|a new element that is not a plain block: the parent" || true)
echo "  JS-inline-mid: rows $k416r (0), between blocks ${k416m} (2), lines of their own ${k416p} (2), appended ${k416e} (1), image span declined or its parent rebuilt ${k416d} (1)"
[ "$k416r" = 0 ] && [ "${k416m:-0}" -eq 2 ] && [ "${k416p:-0}" -ge 2 ] && [ "${k416e:-0}" -eq 1 ] && [ "${k416d:-0}" -ge 1 ] || fail "inline elements between blocks"
# Patch 417: attributes a sheet can see, re-selected as a class change:
# data-state, aria-pressed, data-x (3) restyled locally; an attribute on a
# <style> renders nothing (1); data-y (a sibling rule) declines (1); the
# id change keeps the kind decline -- two full rebuilds on the page
# (445: one; 472: none).
k417r=$(fl_rows JS-attr-restyle CSS-attr-restyle-ref)
k417seg=$(pgseg JS-attr-restyle)
k417a=$(printf '%s\n' "$k417seg" | grep -c "attribute change, as a class change" || true)
k417n=$(printf '%s\n' "$k417seg" | grep -c "attribute on an element that renders nothing" || true)
k417d=$(printf '%s\n' "$k417seg" | grep -c "declined (a sibling selector can match on the data-y attribute)" || true)
# Patch 445: data-y (a sibling rule) builds the parent again whole; only
# the id change keeps its full rebuild
k417p=$(printf '%s\n' "$k417seg" | grep -c "a sibling selector can match on the data-y attribute: the parent, built again whole" || true)
k417f=$(printf '%s\n' "$k417seg" | grep -c "LIFE BATCHCAUSE cause=" || true)
# Patch 472: the page's sheet has no sibling rule naming an id, so the
# id change on a boxed element is re-selected locally too -- no full
# rebuild on the page any more
k417i=$(printf '%s\n' "$k417seg" | grep -c "id change on an element with a box, no sibling rule names an id" || true)
echo "  JS-attr-restyle: rows $k417r (0), re-selected ${k417a} (3 or more), renders nothing ${k417n} (1), sibling parent rebuilt ${k417p} (1), sibling declines ${k417d} (0), boxed id changes local ${k417i} (1), full rebuilds ${k417f} (0)"
[ "$k417r" = 0 ] && [ "${k417a:-0}" -ge 3 ] && [ "${k417n:-0}" -eq 1 ] && [ "${k417p:-0}" -eq 1 ] && [ "${k417d:-1}" -eq 0 ] && [ "${k417i:-0}" -ge 1 ] && [ "${k417f:-1}" -eq 0 ] || fail "attributes a sheet can see"
# Patch 418: DOMParser's image/svg+xml document element is the <svg> (a
# text/html one keeps <html>); appended between blocks it is placed
# locally (417's replaced leaf), no full rebuild.
k418r=$(fl_rows JS-domparser-svg CSS-domparser-svg-ref)
k418p=$(ls "$R"/*-JS-domparser-svg.plot 2>/dev/null | head -1)
k418s=$(sed -n 's/.*STR \(DOMPARSER: [0-9]*\/[0-9]* passed\).*/\1/p' "$k418p" 2>/dev/null | head -1)
k418seg=$(pgseg JS-domparser-svg)
k418l=$(printf '%s\n' "$k418seg" | grep -c "a leaf element inserted between blocks, built alone" || true)
k418f=$(printf '%s\n' "$k418seg" | grep -c "LIFE BATCHCAUSE cause=" || true)
echo "  JS-domparser-svg: ${k418s:-no summary}; rows $k418r (0), svg placed locally ${k418l} (1), full rebuilds ${k418f} (0)"
[ "$k418s" = "DOMPARSER: 3/3 passed" ] && [ "$k418r" = 0 ] && [ "${k418l:-0}" -ge 1 ] && [ "${k418f:-1}" -eq 0 ] || fail "DOMParser svg document element"
# Patch 419: root changes that re-cascade to the same styles rebuild
# nothing (js-ready, data-theme=light: 2); the dark class, which restyles
# the body, declined into the full rebuild (1); patch 451: it is restyled
# in place (the body), no decline.
k419r=$(fl_rows JS-root-noop CSS-root-noop-ref)
k419seg=$(pgseg JS-root-noop)
k419n=$(printf '%s\n' "$k419seg" | grep -c "root change restyles nothing" || true)
k419d=$(printf '%s\n' "$k419seg" | grep -c "root change: declined (an element's style changes" || true)
k419i=$(printf '%s\n' "$k419seg" | grep -c "root change: [0-9]* element(s) restyled in place" || true)
echo "  JS-root-noop: rows $k419r (0), root changes restyling nothing ${k419n} (2), restyled in place ${k419i} (1), declined ${k419d} (0)"
[ "$k419r" = 0 ] && [ "${k419n:-0}" -eq 2 ] && [ "${k419i:-0}" -ge 1 ] && [ "${k419d:-1}" -eq 0 ] || fail "root changes that restyle nothing"
# Patch 420: blocks holding floats or list markers restyled whole (the
# float block, two list items, a list: 4 or more), none declined for it.
k420r=$(fl_rows JS-float-marker CSS-float-marker-ref)
k420seg=$(pgseg JS-float-marker)
k420l=$(printf '%s\n' "$k420seg" | grep -c "block subtree restyled, full layout\|block restyled" || true)
k420d=$(printf '%s\n' "$k420seg" | grep -c "holds floats or list markers\|holds a list marker image" || true)
k420f=$(printf '%s\n' "$k420seg" | grep -c "LIFE BATCHCAUSE cause=" || true)
echo "  JS-float-marker: rows $k420r (0), restyled ${k420l} (4 or more), float/marker declines ${k420d} (0), full rebuilds ${k420f} (0)"
[ "$k420r" = 0 ] && [ "${k420l:-0}" -ge 4 ] && [ "${k420d:-1}" -eq 0 ] && [ "${k420f:-1}" -eq 0 ] || fail "blocks holding floats or list markers"
# Patch 421: a removed <style> whose rules match nothing: the re-cascade
# without it keeps every style, so the class change after it is local
# (no "detached stylesheet pruned" decline, no full rebuild). The 388-390
# pages, whose removed sheets do matter, keep their declines above.
k421r=$(fl_rows JS-style-detach-noop CSS-style-detach-noop-ref)
k421seg=$(pgseg JS-style-detach-noop)
k421n=$(printf '%s\n' "$k421seg" | grep -c "sheet removal restyles nothing" || true)
k421d=$(printf '%s\n' "$k421seg" | grep -c "declined (detached stylesheet pruned)" || true)
k421f=$(printf '%s\n' "$k421seg" | grep -c "LIFE BATCHCAUSE cause=" || true)
echo "  JS-style-detach-noop: rows $k421r (0), removals restyling nothing ${k421n} (1), pruned declines ${k421d} (0), full rebuilds ${k421f} (0)"
[ "$k421r" = 0 ] && [ "${k421n:-0}" -ge 1 ] && [ "${k421d:-1}" -eq 0 ] && [ "${k421f:-1}" -eq 0 ] || fail "a removed sheet that matched nothing"
# Patch 422: changes below a flex or grid box (a hidden item shown, in a
# flex and a grid container; the flex container's own text) rebuild the
# container whole: 2 or more, no "nearest box" declines, no full rebuild.
k422r=$(fl_rows JS-flex-below CSS-flex-below-ref)
k422seg=$(pgseg JS-flex-below)
k422b=$(printf '%s\n' "$k422seg" | grep -c "a change below a flex or grid box" || true)
k422d=$(printf '%s\n' "$k422seg" | grep -c "declined (nearest box is not a block)" || true)
k422f=$(printf '%s\n' "$k422seg" | grep -c "LIFE BATCHCAUSE cause=" || true)
# The last step (a block made display:inline beside another block's
# restyle) declines into the one full rebuild, its dropped inline run
# freed whole (the tree stays sound for the batch's other marks).
k422i=$(printf '%s\n' "$k422seg" | grep -c "no longer a block-level box here" || true)
echo "  JS-flex-below: rows $k422r (0), containers rebuilt ${k422b} (2 or more), nearest-box declines ${k422d} (0), made-inline drops ${k422i} (1), full rebuilds ${k422f} (1)"
[ "$k422r" = 0 ] && [ "${k422b:-0}" -ge 2 ] && [ "${k422d:-1}" -eq 0 ] && [ "${k422i:-0}" -ge 1 ] && [ "${k422f:-0}" -eq 1 ] || fail "changes below a flex or grid box"
# Patch 423: containers holding stateful controls (a form's and orphan
# ones) and a flex submit button restyle locally, the values kept (rows
# as the parse-time page): 3 restyles, no controls declines, no full
# rebuild.
k423r=$(fl_rows JS-control-restyle CSS-control-restyle-ref)
k423seg=$(pgseg JS-control-restyle)
k423l=$(printf '%s\n' "$k423seg" | grep -c "flex or grid box restyled\|block subtree restyled" || true)
k423d=$(printf '%s\n' "$k423seg" | grep -c "holds controls or frames" || true)
k423f=$(printf '%s\n' "$k423seg" | grep -c "LIFE BATCHCAUSE cause=" || true)
# (The first step sets the values: an input's own value mark may take one
# full rebuild -- not the restyles, which come after it.)
echo "  JS-control-restyle: rows $k423r (0), restyled ${k423l} (3), controls declines ${k423d} (0), full rebuilds ${k423f} (1 at most)"
[ "$k423r" = 0 ] && [ "${k423l:-0}" -ge 3 ] && [ "${k423d:-1}" -eq 0 ] && [ "${k423f:-2}" -le 1 ] || fail "stateful controls through a restyle"
# Patch 424: a script's .checked / .value after layout repaints the control
# from its element (checkbox, the radio pair, the text field): row for row
# as the parse-time page, the syncs in the log, no full rebuild.
k424r=$(fl_rows JS-control-js CSS-control-js-ref)
k424seg=$(pgseg JS-control-js)
k424s=$(printf '%s\n' "$k424seg" | grep -c "LIFE control [a-z]* synced from its element" || true)
k424f=$(printf '%s\n' "$k424seg" | grep -c "LIFE BATCHCAUSE cause=" || true)
echo "  JS-control-js: rows $k424r (0), controls synced ${k424s} (3 or more), full rebuilds ${k424f} (0)"
[ "$k424r" = 0 ] && [ "${k424s:-0}" -ge 3 ] && [ "${k424f:-1}" -eq 0 ] || fail "a script's checked and value repainted"
# Patch 425: blocks given an image, child blocks, a custom element are
# built again whole (3), no full rebuild, row for row as parse time.
k425r=$(fl_rows JS-content-whole CSS-content-whole-ref)
k425seg=$(pgseg JS-content-whole)
k425w=$(printf '%s\n' "$k425seg" | grep -c "new content is not plain inline, the block built again whole" || true)
k425f=$(printf '%s\n' "$k425seg" | grep -c "LIFE BATCHCAUSE cause=" || true)
echo "  JS-content-whole: rows $k425r (0), blocks built whole ${k425w} (3), full rebuilds ${k425f} (0)"
[ "$k425r" = 0 ] && [ "${k425w:-0}" -ge 3 ] && [ "${k425f:-1}" -eq 0 ] || fail "non-inline new content built whole"
# Patch 426: accessors read through the standard prototypes
# (Reflect.get(Node.prototype, 'parentElement', el) and 23 more) equal the
# direct reads and claude's ancestor walk ends; a microtask that loops
# forever is stopped by the job deadline and the run goes on.
k426p=$(ls "$R"/*-JS-reflect-proto.plot 2>/dev/null | head -1)
k426s=$(sed -n 's/.*STR \(REFLECTPROTO: [0-9]*\/[0-9]* passed\).*/\1/p' "$k426p" 2>/dev/null | head -1)
k426seg=$(pgseg JS-reflect-proto)
k426i=$(printf '%s\n' "$k426seg" | grep -c "LIFE job exc: InternalError: interrupted" || true)
echo "  JS-reflect-proto: ${k426s:-no summary}; endless microtask stopped ${k426i} (1)"
[ "$k426s" = "REFLECTPROTO: 25/25 passed" ] && [ "${k426i:-0}" -ge 1 ] || fail "prototype accessors and the job deadline"
# Patch 427: style attribute changes on an inline-block that leave its
# style as it is need no rebuild (3); the color change still takes one.
k427r=$(fl_rows JS-style-noop CSS-style-noop-ref)
k427seg=$(pgseg JS-style-noop)
# (Patch 513: an inline-block now reaches 511's in-place path first, which
# answers the same changes "restyles nothing (the element's style is the
# same)" -- no rebuild either way.)
k427n=$(printf '%s\n' "$k427seg" | grep -c "style attribute change leaves the style as it is\|style attribute change restyles nothing (the element's style is the same)" || true)
k427f=$(printf '%s\n' "$k427seg" | grep -c "LIFE BATCHCAUSE cause=" || true)
# patch 448: the colour change on the inline-block goes up to its line
# (was: "non-inline, non-block box" and the full rebuild)
echo "  JS-style-noop: rows $k427r (0), style changes needing no rebuild ${k427n} (3 or more), full rebuilds ${k427f} (0)"
[ "$k427r" = 0 ] && [ "${k427n:-0}" -ge 3 ] && [ "${k427f:-1}" -eq 0 ] || fail "style changes that leave the style as it is"
# Patch 427 (unit 2): :not() / :is() / :where() in a left compound keep the
# sheet precise: the insert and the #m class change are local; the .off and
# .w class changes decline precisely (two full rebuilds), never conservatively.
# Patch 448: those two precise risks rebuild the parent instead (no full
# rebuild).
k427br=$(fl_rows JS-sib-func CSS-sib-func-ref)
k427bseg=$(pgseg JS-sib-func)
k427bc=$(printf '%s\n' "$k427bseg" | grep -c "sibling risk (page CSS needs conservative sibling check)" || true)
k427bm=$(printf '%s\n' "$k427bseg" | grep -c "sibling risk (class change moves a sibling selector)" || true)
k427bp=$(printf '%s\n' "$k427bseg" | grep -c "a sibling selector can match on the class attribute: the parent" || true)
k427bf=$(printf '%s\n' "$k427bseg" | grep -c "LIFE BATCHCAUSE cause=local" || true)
echo "  JS-sib-func: rows $k427br (0), conservative risks ${k427bc} (0), precise class risks ${k427bm} (2 or more), parent rebuilds ${k427bp} (2 or more), full rebuilds after a decline ${k427bf} (0)"
[ "$k427br" = 0 ] && [ "${k427bc:-1}" -eq 0 ] && [ "${k427bm:-0}" -ge 2 ] && [ "${k427bp:-0}" -ge 2 ] && [ "${k427bf:-1}" -eq 0 ] || fail ":not() / :is() / :where() in sibling rules"
# Patch 428: a flex container holding a frame is restyled alone, the frame
# carried over to its new box (twice: shown, then hidden), and the page
# renders row for row as the same steps run at parse time.
k428r=$(fl_rows NET-js-flex-frame NET-css-flex-frame-ref)
k428seg=$(pgseg NET-js-flex-frame)
k428h=$(printf '%s\n' "$k428seg" | grep -c "frames handed to the new boxes" || true)
k428x=$(printf '%s\n' "$k428seg" | grep -c "flex or grid box restyled, full layout" || true)
k428d=$(printf '%s\n' "$k428seg" | grep -c "declined (restyled flex or grid box holds controls or frames)" || true)
echo "  NET-js-flex-frame: rows $k428r (0), container restyled alone ${k428x} (3 or more), frames handed over ${k428h} (2 or more), frame declines ${k428d} (0)"
[ "$k428r" = 0 ] && [ "${k428x:-0}" -ge 3 ] && [ "${k428h:-0}" -ge 2 ] && [ "${k428d:-1}" -eq 0 ] || fail "frames carried over in a restyled flex container"
# Patch 429: a new block holding an iframe (one nested a level down) is
# built alone, like a block holding images (364), and the page renders
# row for row as the same steps run at parse time.
k429r=$(fl_rows NET-js-block-frame NET-css-block-frame-ref)
k429seg=$(pgseg NET-js-block-frame)
k429l=$(printf '%s\n' "$k429seg" | grep -c "LIFE rebuild local: blocks rebuilt" || true)
k429d=$(printf '%s\n' "$k429seg" | grep -c "declined (new element is not a plain block" || true)
echo "  NET-js-block-frame: rows $k429r (0), blocks with frames built locally ${k429l} (2 or more), not-plain declines ${k429d} (0)"
[ "$k429r" = 0 ] && [ "${k429l:-0}" -ge 2 ] && [ "${k429d:-1}" -eq 0 ] || fail "new blocks holding frames built locally"
# Patch 430: a new block holding a fieldset (with its legend) or custom
# elements is built alone, the page renders row for row as at parse time.
k430r=$(fl_rows JS-block-oc2 CSS-block-oc2-ref)
k430seg=$(pgseg JS-block-oc2)
k430l=$(printf '%s\n' "$k430seg" | grep -c "LIFE rebuild local: blocks rebuilt" || true)
k430d=$(printf '%s\n' "$k430seg" | grep -c "declined (new element is not a plain block" || true)
k430f=$(printf '%s\n' "$k430seg" | grep -c "LIFE BATCHCAUSE cause=local" || true)
echo "  JS-block-oc2: rows $k430r (0), blocks built locally ${k430l} (2 or more), not-plain declines ${k430d} (0), full rebuilds after a decline ${k430f} (0)"
[ "$k430r" = 0 ] && [ "${k430l:-0}" -ge 2 ] && [ "${k430d:-1}" -eq 0 ] && [ "${k430f:-1}" -eq 0 ] || fail "new blocks holding a fieldset or custom elements built locally"
# Patch 431: matching siblings with no box that stay hidden (a <script>, a
# <style>, a hidden <div>) no longer decline the structural restyle.
k431r=$(fl_rows JS-struct-hidden CSS-struct-hidden-ref)
k431seg=$(pgseg JS-struct-hidden)
k431h=$(printf '%s\n' "$k431seg" | grep -c "restyled alone in [0-9]* us ([0-9]* so far), hidden ones still hidden" || true)
k431d=$(printf '%s\n' "$k431seg" | grep -c "declined (structural selectors or counters" || true)
k431f=$(printf '%s\n' "$k431seg" | grep -c "LIFE BATCHCAUSE cause=local" || true)
echo "  JS-struct-hidden: rows $k431r (0), hidden siblings skipped ${k431h} (1 or more), structural declines ${k431d} (0), full rebuilds after a decline ${k431f} (0)"
[ "$k431r" = 0 ] && [ "${k431h:-0}" -ge 1 ] && [ "${k431d:-1}" -eq 0 ] && [ "${k431f:-1}" -eq 0 ] || fail "hidden matching siblings in a structural restyle"
# Patch 432: a sheet pruned while in flight (or a failed one) no longer
# holds the sheet-change walk up: the <style> removal restyles nothing and
# no full rebuild follows.
k432r=$(fl_rows NET-js-sheet-inflight NET-css-sheet-inflight-ref)
k432seg=$(pgseg NET-js-sheet-inflight)
k432n=$(printf '%s\n' "$k432seg" | grep -c "sheet removal restyles nothing" || true)
k432w=$(printf '%s\n' "$k432seg" | grep -c "declined (a sheet is still loading or changing)" || true)
k432f=$(printf '%s\n' "$k432seg" | grep -c "LIFE BATCHCAUSE cause=local" || true)
echo "  NET-js-sheet-inflight: rows $k432r (0), removals restyling nothing ${k432n} (1 or more), still-loading declines ${k432w} (0), full rebuilds after a decline ${k432f} (0)"
[ "$k432r" = 0 ] && [ "${k432n:-0}" -ge 1 ] && [ "${k432w:-1}" -eq 0 ] && [ "${k432f:-1}" -eq 0 ] || fail "sheets pruned in flight or failed hold no sheet change up"
# Patch 442: a sheet change while another sheet is in flight waits for the
# sheets to settle (before: "a sheet is still loading or changing" and the
# full rebuild); the slow sheet's mark joins it and the re-cascade finds no
# style changed: no full rebuild of any cause in the page's window.
k442r=$(fl_rows NET-js-sheet-wait NET-css-sheet-wait-ref)
k442seg=$(pgseg NET-js-sheet-wait)
# patch 455: the batch is answered at once against the live cascade (a
# full rebuild during the load would cascade that same context); either
# that or 442's wait counts
k442w=$(printf '%s\n' "$k442seg" | grep -c "LIFE sheet wait: a sheet is still loading or changing, the batch waits\|sheet change: a sheet is still loading, against the live cascade" || true)
k442n=$(printf '%s\n' "$k442seg" | grep -c "sheet change restyles nothing" || true)
k442f=$(printf '%s\n' "$k442seg" | grep -c "LIFE BATCHCAUSE cause=" || true)
echo "  NET-js-sheet-wait: rows $k442r (0), batches waiting for a sheet or answered against the live cascade ${k442w} (1 or more), sheet changes restyling nothing ${k442n} (1 or more), full rebuilds ${k442f} (0)"
[ "$k442r" = 0 ] && [ "${k442w:-0}" -ge 1 ] && [ "${k442n:-0}" -ge 1 ] && [ "${k442f:-1}" -eq 0 ] || fail "sheet changes wait for a sheet in flight"
# Patch 443: a sheet that lands while another is in flight (then a layout
# read: the synchronous flush, which cannot wait) is answered with no
# rebuild -- the selection context is refreshed only once every sheet has
# settled, and the box tree holds its generation; before: "a sheet is still
# loading or changing" and the full rebuild.
k443r=$(fl_rows NET-js-sheet-gen NET-css-sheet-gen-ref)
k443seg=$(pgseg NET-js-sheet-gen)
k443n=$(printf '%s\n' "$k443seg" | grep -c "the boxes hold the current cascade -- nothing to rebuild until it settles" || true)
k443d=$(printf '%s\n' "$k443seg" | grep -c "declined (a sheet is still loading or changing)" || true)
k443f=$(printf '%s\n' "$k443seg" | grep -c "LIFE BATCHCAUSE cause=" || true)
echo "  NET-js-sheet-gen: rows $k443r (0), sheet changes answered against the held cascade ${k443n} (1 or more), still-loading declines ${k443d} (0), full rebuilds ${k443f} (0)"
[ "$k443r" = 0 ] && [ "${k443n:-0}" -ge 1 ] && [ "${k443d:-1}" -eq 0 ] && [ "${k443f:-1}" -eq 0 ] || fail "sheet changes while a sheet is in flight, against the held cascade"
# Patch 453: a <style> removed while another sheet is in flight is
# answered against the live context (the held cascade minus the removed
# sheet): its elements restyled in place, no "still loading" decline, no
# full rebuild; rows as the static page with the sheet never there.
k453r=$(fl_rows NET-js-removal-loading NET-css-removal-loading-ref)
k453seg=$(pgseg NET-js-removal-loading)
k453l=$(printf '%s\n' "$k453seg" | grep -c "sheet removal: a sheet is still loading, against the live cascade" || true)
k453i=$(printf '%s\n' "$k453seg" | grep -c "sheet removal: [0-9]* element(s) restyled in place\|sheet removal restyles nothing" || true)
k453d=$(printf '%s\n' "$k453seg" | grep -c "sheet removal: declined" || true)
k453f=$(printf '%s\n' "$k453seg" | grep -c "LIFE BATCHCAUSE cause=" || true)
echo "  NET-js-removal-loading: rows $k453r (0), against the live cascade ${k453l} (1), answered ${k453i} (1), removal declines ${k453d} (0), full rebuilds ${k453f} (0)"
[ "$k453r" = 0 ] && [ "${k453l:-0}" -ge 1 ] && [ "${k453i:-0}" -ge 1 ] && [ "${k453d:-1}" -eq 0 ] && [ "${k453f:-1}" -eq 0 ] || fail "a sheet removed while another loads, against the live cascade"
# Patch 433: an inert attribute (aria-*, data-*, role) on a form control's
# box that is not a block rebuilds nothing. Patch 468: a control's box is
# replaced, so html_reconvert_local_attr answers it first ("attribute on an
# object's box") -- either line counts.
k433r=$(fl_rows JS-control-inert CSS-control-inert-ref)
k433seg=$(pgseg JS-control-inert)
k433n=$(printf '%s\n' "$k433seg" | grep -c "attribute on a box that is not a block, nothing to rebuild\|attribute on an object's box, nothing to rebuild" || true)
k433d=$(printf '%s\n' "$k433seg" | grep -c "declined (nearest box is not a block)" || true)
k433f=$(printf '%s\n' "$k433seg" | grep -c "LIFE BATCHCAUSE cause=local" || true)
echo "  JS-control-inert: rows $k433r (0), inert attributes on controls needing no rebuild ${k433n} (2 or more), nearest-box declines ${k433d} (0), full rebuilds after a decline ${k433f} (0)"
[ "$k433r" = 0 ] && [ "${k433n:-0}" -ge 2 ] && [ "${k433d:-1}" -eq 0 ] && [ "${k433f:-1}" -eq 0 ] || fail "inert attributes on form controls"
# Patch 434: a change inside a block that is not one line of plain content
# (a display:block <button>, an <li> with its marker) builds the block again
# whole, the page renders row for row as at parse time.
k434r=$(fl_rows JS-block-whole CSS-block-whole-ref)
k434seg=$(pgseg JS-block-whole)
k434w=$(printf '%s\n' "$k434seg" | grep -c "not one line of plain content, built again whole" || true)
k434d=$(printf '%s\n' "$k434seg" | grep -c "declined (block is not one line container of plain content)" || true)
k434f=$(printf '%s\n' "$k434seg" | grep -c "LIFE BATCHCAUSE cause=local" || true)
echo "  JS-block-whole: rows $k434r (0), blocks built again whole ${k434w} (2 or more), one-line declines ${k434d} (0), full rebuilds after a decline ${k434f} (0)"
[ "$k434r" = 0 ] && [ "${k434w:-0}" -ge 2 ] && [ "${k434d:-1}" -eq 0 ] && [ "${k434f:-1}" -eq 0 ] || fail "blocks that are not one line of plain content built again whole"
# Patch 437: a script removes inline subtrees while the first box
# conversion walks them (the page's timers run between its 100-node
# slices). The walk stops where it left the document (before: a NULL
# dereference, or guardian's box_add_child 'parent' assert), closes the
# inlines it left open and asks for a full rebuild; the page renders row
# for row as the same DOM written statically. The race fired on 8 of 8
# direct loads; the 434 binary segfaults on this page.
k437r=$(fl_rows JS-detach-convert CSS-detach-convert-ref)
k437seg=$(pgseg JS-detach-convert)
k437s=$(printf '%s\n' "$k437seg" | grep -c "LIFE box: conversion walk left the document" || true)
echo "  JS-detach-convert: rows $k437r (0), walks stopped outside the document ${k437s} (1 or more)"
[ "$k437r" = 0 ] && [ "${k437s:-0}" -ge 1 ] || fail "a conversion walk whose subtree a script removed"
# Patch 535: the script removes the very node the first build walks to
# next (4000 leaf blocks, all removed in the 45th timer tick, mid-build;
# patch 537 -- 535's removal from the end, 100 a tick, missed the walk
# once in a full autotest). A node with no parent was taken for the root
# element and built as a second root box -- the one that became the
# layout -- leaving the real tree detached (bbc: freed later under the
# object walks, a segfault 1 load in 6). The walk now stops where it left
# the document. The 532 binary stopped there 0 times in 4 loads; 535, 4
# of 4.
k535r=$(fl_rows JS-detach-root CSS-detach-root-ref)
k535seg=$(pgseg JS-detach-root)
k535s=$(printf '%s\n' "$k535seg" | grep -c "LIFE box: conversion walk left the document" || true)
echo "  JS-detach-root: rows $k535r (0), walks stopped outside the document ${k535s} (1 or more)"
[ "$k535r" = 0 ] && [ "${k535s:-0}" -ge 1 ] || fail "a removed node taken for the root by the first build"
# Patch 536: :is() / :where() arguments read where the local path scopes
# a change. A structural rule's context ":where(.wrap) > :last-child"
# skips parents that are no .wrap; ":where(.a) + :where(.b)" needs an .a
# before a .b, so a plain <div> inserted among plain ones is placed alone
# (535: its parent built again whole). The .a inserted before a .b, the
# comma list ":is(.x, .y) + p" and ":not(.z) + .q" still rebuild their
# parent (3). WordPress's sheets: wpblog's <body> was built again whole
# for each of 5 inserted <div>s.
k536r=$(fl_rows JS-where-scope CSS-where-scope-ref)
k536seg=$(pgseg JS-where-scope)
k536c=$(printf '%s\n' "$k536seg" | sed -n "s/.*LIFE rebuild local: a structural rule's context is not this parent (x\\([0-9]*\\)).*/\\1/p" | awk '{s+=$1} END {print s+0}')	# unit 645: summed
k536p=$(printf '%s\n' "$k536seg" | grep -c "LIFE rebuild local: blocks placed (1 added, 0 removed)" || true)
k536w=$(printf '%s\n' "$k536seg" | grep -c "LIFE rebuild local: sibling rule may reach" || true)	# unit 966: styled alone
k536f=$(printf '%s\n' "$k536seg" | grep -c "LIFE BATCHCAUSE" || true)
echo "  JS-where-scope: rows $k536r (0), contexts not the parent ${k536c} (1 or more), plain insert placed alone ${k536p} (1 or more), changes a sibling rule sees, styled alone ${k536w} (3), full rebuilds ${k536f} (0)"
[ "$k536r" = 0 ] && [ "${k536c:-0}" -ge 1 ] && [ "${k536p:-0}" -ge 1 ] && [ "${k536w:-0}" -eq 3 ] && [ "${k536f:-1}" -eq 0 ] || fail ":is() / :where() arguments in the local path's scope"
# Patch 537: the structural sheet scan tests its tokens only at ':' and
# 'c' / 'C' (stackoverflow's 830 KB sheet: 32 -> 2.7 ms a scan). The
# tokens are still found in any case: ".l > DIV:LAST-CHILD" moves its red
# to the appended <div> (the old last child restyled alone), and the page
# renders row for row as its static ref.
k537r=$(fl_rows JS-struct-case CSS-struct-case-ref)
k537seg=$(pgseg JS-struct-case)
k537h=$(printf '%s\n' "$k537seg" | grep -c "LIFE rebuild local: structural change: 1 matching sibling restyled alone" || true)
echo "  JS-struct-case: rows $k537r (0), uppercase :LAST-CHILD sibling restyled alone ${k537h} (1 or more)"
[ "$k537r" = 0 ] && [ "${k537h:-0}" -ge 1 ] || fail "structural tokens found in any case"
# Patch 538: a class change on <html> re-cascades only the root and the
# elements a selector naming the changed class could reach (subject
# compounds): "rs-on" scoped to 3 subjects, 3 elements re-cascaded, 604
# outside the scope, #c1 restyled in place. "rs-two" (a subject the root
# matches) walked every element until unit 945: it changes nothing that is
# inherited, so it is scoped as well (JS-945-root-style has those that are
# not). A skipped element's libcss data is reset:
# a filler given class "later" afterwards still matches
# "html.rs-on .later" (without the reset: 20 rows wrong). stackoverflow's
# root class change: 1411 elements, 88 ms -> 2 elements.
k538r=$(fl_rows JS-root-scope CSS-root-scope-ref)
k538seg=$(pgseg JS-root-scope)
k538s=$(printf '%s\n' "$k538seg" | grep -c "LIFE rebuild local: root change: scoped to" || true)
k538o=$(printf '%s\n' "$k538seg" | grep -c "LIFE rebuild local: root change: [0-9]* elements outside the scope" || true)
k538i=$(printf '%s\n' "$k538seg" | grep -c "LIFE rebuild local: root change: 1 element(s) restyled in place (3 elements re-cascaded" || true)
echo "  JS-root-scope: rows $k538r (0), scoped root changes ${k538s} (2), walks with elements outside the scope ${k538o} (2), #c1 restyled in place by the scoped walk ${k538i} (1)"
[ "$k538r" = 0 ] && [ "${k538s:-0}" -eq 2 ] && [ "${k538o:-0}" -eq 2 ] && [ "${k538i:-0}" -eq 1 ] || fail "a root class change's walk scoped"
# Patch 539: custom properties through the whole-document walk. A class
# on <html> sets --v / --w (the root's computed style unchanged), and a
# <style> added later sets --v on #late: the boxes whose style stays take
# the new custom property environment, so the var() users restyled below
# them read the new values (538: 50 rows wrong). An inline --v set by
# script on a <div> was already right (511's decline).
k539r=$(fl_rows JS-root-var CSS-root-var-ref)
k539seg=$(pgseg JS-root-var)
k539e=$(printf '%s\n' "$k539seg" | grep -c "LIFE rebuild local: root change: [0-9]* boxes took a new custom property environment" || true)
k539s=$(printf '%s\n' "$k539seg" | grep -c "LIFE rebuild local: sheet change: [0-9]* boxes took a new custom property environment" || true)
# patch 541: the sheet change walk is scoped to the added sheet's subject
# (#late): an element whose environment changes is a hit there, restyled
# with its subtree -- either answer hands the new --v down
k541v=$(printf '%s\n' "$k539seg" | grep -c "LIFE rebuild local: sheet change: 1 element(s) restyled in place (2 elements re-cascaded" || true)
[ "${k539s:-0}" -eq 0 ] && [ "${k541v:-0}" -eq 1 ] && k539s=1
echo "  JS-root-var: rows $k539r (0), root change environments handed down ${k539e} (1), sheet change ${k539s} (1)"
[ "$k539r" = 0 ] && [ "${k539e:-0}" -eq 1 ] && [ "${k539s:-0}" -eq 1 ] || fail "custom properties through the whole-document walk"
# Patch 540: css_custom_env_equal compares parent environments by content.
# The sheet change sets --v on #late only: 1 box takes a new environment
# (539: 12 -- equal content under another parent object counted as a
# change), and the one in-place style decline left is the inline --v.
k540s=$(printf '%s\n' "$k539seg" | grep -c "LIFE rebuild local: sheet change: 1 boxes took a new custom property environment" || true)
[ "${k540s:-0}" -eq 0 ] && [ "${k541v:-0}" -eq 1 ] && k540s=1	# patch 541
k540d=$(printf '%s\n' "$k539seg" | grep -c "LIFE rebuild local: style in place: declined (its custom properties change)" || true)
echo "  JS-root-var: sheet change hands down to exactly 1 box ${k540s} (1), custom-property in-place declines ${k540d} (1)"
[ "${k540s:-0}" -eq 1 ] && [ "${k540d:-0}" -eq 1 ] || fail "custom property environments compared by content"
# Patch 541: a sheet change's walk against the sheets the boxes were
# cascaded with (entry index + version uid, and the media inputs). A
# <link>ed sheet found settled at a later <head> change is the one added:
# the walk re-cascades its selectors' subjects only (2 elements, 204
# outside), .added-x restyled in place; a sheet styling <html> (a subject
# the root matches) is scoped as well since unit 945. (The walk skipped outright -- no
# sheet added or gone -- is stackoverflow's: 1383 elements, 96 ms.)
k541r=$(fl_rows JS-sheet-scope2 CSS-sheet-scope2-ref)
k541seg=$(pgseg JS-sheet-scope2)
k541s=$(printf '%s\n' "$k541seg" | grep -c "LIFE rebuild local: sheet change: scoped to 1 selector subject(s) of the added sheet(s)" || true)
k541i=$(printf '%s\n' "$k541seg" | grep -c "LIFE rebuild local: sheet change: 1 element(s) restyled in place (2 elements re-cascaded" || true)
k541o=$(printf '%s\n' "$k541seg" | grep -c "LIFE rebuild local: sheet change: [0-9]* elements outside the scope" || true)
echo "  JS-sheet-scope2: rows $k541r (0), walks scoped to an added sheet ${k541s} (2), .added-x restyled in place with 2 elements re-cascaded ${k541i} (1), walks with elements outside the scope ${k541o} (2)"
[ "$k541r" = 0 ] && [ "${k541s:-0}" -eq 2 ] && [ "${k541i:-0}" -eq 1 ] && [ "${k541o:-0}" -eq 2 ] || fail "a sheet change's walk against the boxes' sheets"
# Patch 542 (unit 655): the mirror of 541 for REMOVALS -- a <style> and a
# <link> removed after layout, styling elements (inherited properties,
# descendant and sibling selectors, a cascade fallback). The removal
# walks scoped to the removed sheet's selector subjects (not the whole
# document); a removed subject matching the root, and an unbounded (*)
# subject, decline and walk all. (The link's own content is released
# on DOM removal, so its scan falls back to the full walk -- correct,
# just unscoped; the scoped path is proven by the <style> removal.)
k542r=$(fl_rows JS-sheet-remove-scope CSS-sheet-remove-scope-ref)
k542seg=$(pgseg JS-sheet-remove-scope)
k542s=$(printf '%s\n' "$k542seg" | grep -c "LIFE rebuild local: sheet removal: scoped to [0-9]* selector subject(s) of the removed sheet(s)" || true)
k542d=$(printf '%s\n' "$k542seg" | grep -c "LIFE rebuild local: sheet removal: a removed subject matches the root, walking all" || true)
k542u=$(printf '%s\n' "$k542seg" | grep -c "LIFE rebuild local: sheet removal: a removed selector cannot be scoped, walking all" || true)
echo "  JS-sheet-remove-scope: rows $k542r (0), removals scoped to the removed sheet's subjects ${k542s} (>=1), root-match declines ${k542d} (>=1), unbounded declines ${k542u} (>=1)"
[ "$k542r" = 0 ] && [ "${k542s:-0}" -ge 1 ] && [ "${k542d:-0}" -ge 1 ] && [ "${k542u:-0}" -ge 1 ] || fail "a sheet removal's walk against the boxes' sheets"
# Patch 438: the child list of an inline-block <button> (its block built
# again whole), innerHTML / text set on a flex box itself and a boxed
# child appended to one (the flex box built again whole); before:
# "nearest box is not a block" / "a flex or grid box's child list changed
# in elements with a box" and the full rebuild. Each step is flushed alone
# by a layout read (see 433).
k438r=$(fl_rows JS-flex-own CSS-flex-own-ref)
k438seg=$(pgseg JS-flex-own)
k438w=$(printf '%s\n' "$k438seg" | grep -c "the box built again whole" || true)
k438d=$(printf '%s\n' "$k438seg" | grep -c "declined (nearest box is not a block)\|declined (a flex or grid box's child list changed" || true)
# patch 502: the boxed <div> appended to the flex row is placed alone now
k438p=$(printf '%s\n' "$k438seg" | grep -c "LIFE rebuild local: a flex box's items in or out" || true)
k438f=$(printf '%s\n' "$k438seg" | grep -c "LIFE BATCHCAUSE cause=local" || true)
echo "  JS-flex-own: rows $k438r (0), flex boxes built again whole ${k438w} (2 or more), flex item appended and placed alone ${k438p} (1 or more; patch 502), nearest-box / flex child-list declines ${k438d} (0), full rebuilds after a decline ${k438f} (0)"
[ "$k438r" = 0 ] && [ "${k438w:-0}" -ge 2 ] && [ "${k438p:-0}" -ge 1 ] && [ "${k438d:-1}" -eq 0 ] && [ "${k438f:-1}" -eq 0 ] || fail "flex boxes and inline-blocks built again whole"
# Patch 439: a <div> holding a <video> and one holding a <dl> inserted
# between blocks are built alone (media tags as images, description lists
# as lists), a custom element inserted into a flex box builds the box again
# whole; before: "new element is not a plain block, list item or block of
# blocks" and the full rebuild. Each step flushed alone (see 433).
k439r=$(fl_rows JS-media-new CSS-media-new-ref)
k439seg=$(pgseg JS-media-new)
k439b=$(printf '%s\n' "$k439seg" | grep -c "LIFE rebuild local: blocks rebuilt (1 added" || true)
k439w=$(printf '%s\n' "$k439seg" | grep -c "child list the local path declined, the box built again whole" || true)
k439d=$(printf '%s\n' "$k439seg" | grep -c "declined (new element is not a plain block" || true)
k439f=$(printf '%s\n' "$k439seg" | grep -c "LIFE BATCHCAUSE cause=local" || true)
echo "  JS-media-new: rows $k439r (0), new blocks built alone ${k439b} (2), flex boxes built again whole ${k439w} (1), new-element declines ${k439d} (0), full rebuilds after a decline ${k439f} (0)"
[ "$k439r" = 0 ] && [ "${k439b:-0}" -ge 2 ] && [ "${k439w:-0}" -ge 1 ] && [ "${k439d:-1}" -eq 0 ] && [ "${k439f:-1}" -eq 0 ] || fail "new media and list blocks, custom elements into flex boxes"
# Patch 440: a boxed block moved among its siblings (twice) builds the
# block of blocks again whole -- before, the box-less no-op answered it
# "nothing to rebuild" and the boxes stayed in the old order (wrong rows
# unless a later full rebuild repaired them) -- and a <head> <script>'s
# text renders nothing (before: "no inserted or removed block found" and
# the full rebuild). Each step flushed alone (see 433).
k440r=$(fl_rows JS-block-blocks CSS-block-blocks-ref)
k440seg=$(pgseg JS-block-blocks)
k440w=$(printf '%s\n' "$k440seg" | grep -c "a block of blocks with no block in or out, built again whole" || true)
k440h=$(printf '%s\n' "$k440seg" | grep -c "a change inside <head>, nothing rendered" || true)
k440n=$(printf '%s\n' "$k440seg" | grep -c "child list changed only in elements with no box" || true)
k440d=$(printf '%s\n' "$k440seg" | grep -c "declined (no inserted or removed block found)" || true)
k440f=$(printf '%s\n' "$k440seg" | grep -c "LIFE BATCHCAUSE cause=local" || true)
echo "  JS-block-blocks: rows $k440r (0), blocks of blocks built again whole ${k440w} (2), head changes answered ${k440h} (1 or more), moves taken as no-ops ${k440n} (0), no-block declines ${k440d} (0), full rebuilds after a decline ${k440f} (0)"
[ "$k440r" = 0 ] && [ "${k440w:-0}" -ge 2 ] && [ "${k440h:-0}" -ge 1 ] && [ "${k440n:-1}" -eq 0 ] && [ "${k440d:-1}" -eq 0 ] && [ "${k440f:-1}" -eq 0 ] || fail "moved blocks and head changes"
# Patch 444: removing a block between two runs of inline content builds
# the parent again whole (one line, as a full build makes); before:
# "removal would join two lines" and the full rebuild.
k444r=$(fl_rows JS-join-lines CSS-join-lines-ref)
k444seg=$(pgseg JS-join-lines)
k444w=$(printf '%s\n' "$k444seg" | grep -c "a removal joining two lines, built again whole" || true)
k444d=$(printf '%s\n' "$k444seg" | grep -c "declined (removal would join two lines)" || true)
k444f=$(printf '%s\n' "$k444seg" | grep -c "LIFE BATCHCAUSE cause=local" || true)
echo "  JS-join-lines: rows $k444r (0), joining removals built again whole ${k444w} (2), join declines ${k444d} (0), full rebuilds after a decline ${k444f} (0)"
[ "$k444r" = 0 ] && [ "${k444w:-0}" -ge 2 ] && [ "${k444d:-1}" -eq 0 ] && [ "${k444f:-1}" -eq 0 ] || fail "removals that join two lines"
# Patch 447: a sheet that restyles a few elements re-cascades in place:
# the walk collects them (at most 8, their subtrees skipped), installs the
# fresh context and restyles each through the class-change paths -- a
# block, a sibling-rule target, an inline span, a block of blocks, a
# ::before, flex items. Ten list items are more than 8: the full rebuild.
k447r=$(fl_rows JS-sheet-inplace CSS-sheet-inplace-ref)
k447seg=$(pgseg JS-sheet-inplace)
k447i=$(printf '%s\n' "$k447seg" | grep -c "sheet change: [0-9]* element(s) restyled in place" || true)
k447e=$(printf '%s\n' "$k447seg" | sed -n 's/.*sheet change: \([0-9]*\) element(s) restyled in place.*/\1/p' | awk '{n+=$1} END {print n+0}')
k447m=$(printf '%s\n' "$k447seg" | grep -c "declined (more than 8 elements' styles change" || true)
k447d=$(printf '%s\n' "$k447seg" | grep -c "sheet change: declined (an element's style changes\|declined (an element restyled in place declined)" || true)
echo "  JS-sheet-inplace: rows $k447r (0), batches restyled in place ${k447i} (3 or more) holding ${k447e} elements (5 or more), more-than-8 declines ${k447m} (1), other re-cascade declines ${k447d} (0)"
[ "$k447r" = 0 ] && [ "${k447i:-0}" -ge 3 ] && [ "${k447e:-0}" -ge 5 ] && [ "${k447m:-0}" -ge 1 ] && [ "${k447d:-1}" -eq 0 ] || fail "sheet changes restyled in place"
# Patch 448: a class change a sibling rule can see rebuilds the parent (a
# block, a flex box: 2); class / attribute changes on an inline-block span
# and a button go up to their line or block; no full rebuild.
k448r=$(fl_rows JS-class-sib-parent CSS-class-sib-parent-ref)
k448seg=$(pgseg JS-class-sib-parent)
k448p=$(printf '%s\n' "$k448seg" | grep -c "a sibling selector can match on the class attribute: the parent" || true)
k448d=$(printf '%s\n' "$k448seg" | grep -c "declined (class change may move a sibling selector)\|declined (class change on an element with a non-inline" || true)
k448f=$(printf '%s\n' "$k448seg" | grep -c "LIFE BATCHCAUSE cause=" || true)
echo "  JS-class-sib-parent: rows $k448r (0), parent rebuilds ${k448p} (2), class declines ${k448d} (0), full rebuilds ${k448f} (0)"
[ "$k448r" = 0 ] && [ "${k448p:-0}" -ge 2 ] && [ "${k448d:-1}" -eq 0 ] && [ "${k448f:-1}" -eq 0 ] || fail "class changes a sibling rule sees; inline-block classes"
# Patch 450: a change that flips a block's :empty where a + / ~ rule tests
# :empty builds the parent again whole (a line emptied, an empty block
# filled: blocks; a flex item emptied: the flex box) -- no full rebuild.
k450r=$(fl_rows JS-empty-sib-parent CSS-empty-sib-parent-ref)
k450seg=$(pgseg JS-empty-sib-parent)
k450p=$(printf '%s\n' "$k450seg" | grep -c "a sibling rule tests :empty: the parent" || true)
k450d=$(printf '%s\n' "$k450seg" | grep -c "declined (a sibling rule tests :empty)" || true)
k450f=$(printf '%s\n' "$k450seg" | grep -c "LIFE BATCHCAUSE cause=" || true)
echo "  JS-empty-sib-parent: rows $k450r (0), parent rebuilds ${k450p} (3), :empty declines ${k450d} (0), full rebuilds ${k450f} (0)"
[ "$k450r" = 0 ] && [ "${k450p:-0}" -ge 3 ] && [ "${k450d:-1}" -eq 0 ] && [ "${k450f:-1}" -eq 0 ] || fail "an :empty flip a sibling rule sees: the parent"
# Patch 454: removing a block that holds objects (an <img>, a background)
# builds the parent again whole, its objects re-pointed or retired (375);
# a removed frame keeps the full rebuild (371's JS-frames-local check).
k454r=$(fl_rows JS-rm-objects CSS-rm-objects-ref)
k454seg=$(pgseg JS-rm-objects)
k454p=$(printf '%s\n' "$k454seg" | grep -c "a removed block holds objects: the parent" || true)
k454o=$(printf '%s\n' "$k454seg" | grep -c "objects re-pointed [0-9]* (in flight [0-9]*), retired [1-9]" || true)
k454d=$(printf '%s\n' "$k454seg" | grep -c "declined (removed block holds objects or frames)" || true)
k454f=$(printf '%s\n' "$k454seg" | grep -c "LIFE BATCHCAUSE cause=" || true)
echo "  JS-rm-objects: rows $k454r (0), parent rebuilds ${k454p} (1 or more), with objects retired ${k454o} (1 or more), object declines ${k454d} (0), full rebuilds ${k454f} (0)"
[ "$k454r" = 0 ] && [ "${k454p:-0}" -ge 1 ] && [ "${k454o:-0}" -ge 1 ] && [ "${k454d:-1}" -eq 0 ] && [ "${k454f:-1}" -eq 0 ] || fail "a removed block holding objects: the parent"
# Patch 456: a block or flex box built again whole inside an inline-block
# or inline-flex box builds the enclosing block again whole (2), no full
# rebuild.
k456r=$(fl_rows JS-inline-block-inner CSS-inline-block-inner-ref)
k456seg=$(pgseg JS-inline-block-inner)
k456e=$(printf '%s\n' "$k456seg" | grep -c "a box in an inline-level box: the enclosing" || true)
k456d=$(printf '%s\n' "$k456seg" | grep -c "declined (restyled flex or grid box is not in a block)" || true)
k456f=$(printf '%s\n' "$k456seg" | grep -c "LIFE BATCHCAUSE cause=" || true)
echo "  JS-inline-block-inner: rows $k456r (0), enclosing blocks built again whole ${k456e} (2), not-in-a-block declines ${k456d} (0), full rebuilds ${k456f} (0)"
[ "$k456r" = 0 ] && [ "${k456e:-0}" -ge 2 ] && [ "${k456d:-1}" -eq 0 ] && [ "${k456f:-1}" -eq 0 ] || fail "a box in an inline-level box: the enclosing block"
# Patch 457: a new element none of the local shapes builds (a <table>, an
# <a> holding a <div>, a custom element, an inline <svg>) builds the parent
# again whole; no "not a plain block" decline, no full rebuild.
k457r=$(fl_rows JS-new-nonplain CSS-new-nonplain-ref)
k457seg=$(pgseg JS-new-nonplain)
k457p=$(printf '%s\n' "$k457seg" | grep -c "a new element that is not a plain block: the parent" || true)
k457d=$(printf '%s\n' "$k457seg" | grep -c "declined (new element is not a plain block" || true)
k457f=$(printf '%s\n' "$k457seg" | grep -c "LIFE BATCHCAUSE cause=" || true)
echo "  JS-new-nonplain: rows $k457r (0), parent rebuilds ${k457p} (1 or more), not-plain declines ${k457d} (0), full rebuilds ${k457f} (0)"
[ "$k457r" = 0 ] && [ "${k457p:-0}" -ge 1 ] && [ "${k457d:-1}" -eq 0 ] && [ "${k457f:-1}" -eq 0 ] || fail "a new element that is not a plain block: the parent"
# Patch 458: a sheet change while a <style>'s text update is pending is
# walked against the live cascade (the full reconvert would cascade it as
# it is), no still-loading decline, no full rebuild.
# Unit 767: a <style>'s text no longer waits when a script measures, so the
# page's last step has a <link> on its way, and then the boxes hold the
# current cascade already: that branch counts too.
k458r=$(fl_rows JS-sheet-pending CSS-sheet-pending-ref)
k458seg=$(pgseg JS-sheet-pending)
k458l=$(printf '%s\n' "$k458seg" | grep -c "sheet change: a sheet is still loading\(, against the live cascade\| or changing, the boxes hold the current cascade\)" || true)
k458d=$(printf '%s\n' "$k458seg" | grep -c "sheet change: declined (a sheet is still loading" || true)
k458f=$(printf '%s\n' "$k458seg" | grep -c "LIFE BATCHCAUSE cause=" || true)
echo "  JS-sheet-pending: rows $k458r (0), while one is loading ${k458l} (1 or more), still-loading declines ${k458d} (0), full rebuilds ${k458f} (0)"
[ "$k458r" = 0 ] && [ "${k458l:-0}" -ge 1 ] && [ "${k458d:-1}" -eq 0 ] && [ "${k458f:-1}" -eq 0 ] || fail "a sheet change while a text update is pending"
# Patch 459: a sheet removal and a class on <html> that change only the
# root's own (non-inherited) style restyle the root in place (2), the page
# laid out whole; no root-style decline, no full rebuild.
k459r=$(fl_rows JS-root-restyle CSS-root-restyle-ref)
k459seg=$(pgseg JS-root-restyle)
k459i=$(printf '%s\n' "$k459seg" | grep -c "the root restyled in place" || true)
k459d=$(printf '%s\n' "$k459seg" | grep -c "declined (an element's style changes, HTML" || true)
k459f=$(printf '%s\n' "$k459seg" | grep -c "LIFE BATCHCAUSE cause=" || true)
echo "  JS-root-restyle: rows $k459r (0), roots restyled in place ${k459i} (2), root-style declines ${k459d} (0), full rebuilds ${k459f} (0)"
[ "$k459r" = 0 ] && [ "${k459i:-0}" -ge 2 ] && [ "${k459d:-1}" -eq 0 ] && [ "${k459f:-1}" -eq 0 ] || fail "the root restyled in place"
# Patch 460: a class change on a plain block whose parent holds loose text
# or a list marker builds the block again whole where it is (2), no
# "parent holds more than blocks" decline, no full rebuild.
k460r=$(fl_rows JS-restyle-mixed-parent CSS-restyle-mixed-parent-ref)
k460seg=$(pgseg JS-restyle-mixed-parent)
k460w=$(printf '%s\n' "$k460seg" | grep -c "restyled block's parent holds more than blocks, the block built again whole" || true)
k460d=$(printf '%s\n' "$k460seg" | grep -c "declined (restyled block's parent holds more than blocks)" || true)
k460f=$(printf '%s\n' "$k460seg" | grep -c "LIFE BATCHCAUSE cause=" || true)
echo "  JS-restyle-mixed-parent: rows $k460r (0), blocks built again whole ${k460w} (2), mixed-parent declines ${k460d} (0), full rebuilds ${k460f} (0)"
[ "$k460r" = 0 ] && [ "${k460w:-0}" -ge 2 ] && [ "${k460d:-1}" -eq 0 ] && [ "${k460f:-1}" -eq 0 ] || fail "a restyled block in a mixed parent built again whole"
# Patch 461: marks on an element changed and removed in the same task are
# answered once it is detached: nothing to rebuild (2), its removal placed
# locally; no full rebuild.
k461r=$(fl_rows JS-detached-attr CSS-detached-attr-ref)
k461seg=$(pgseg JS-detached-attr)
k461o=$(printf '%s\n' "$k461seg" | grep -c "a change outside the document, nothing to rebuild" || true)
k461f=$(printf '%s\n' "$k461seg" | grep -c "LIFE BATCHCAUSE cause=" || true)
echo "  JS-detached-attr: rows $k461r (0), changes outside the document answered ${k461o} (1 or more), full rebuilds ${k461f} (0)"
[ "$k461r" = 0 ] && [ "${k461o:-0}" -ge 1 ] && [ "${k461f:-1}" -eq 0 ] || fail "changes outside the document need no rebuild"
# Patch 462: a sheet removal that un-hides a <div> and a <span> restyles
# their parents in place (2), no "would get one" decline, no full rebuild.
k462r=$(fl_rows JS-unhide-removal CSS-unhide-removal-ref)
k462seg=$(pgseg JS-unhide-removal)
# (Patch 520: the new box placed in its parent, as an insertion, is the
# same answer, made smaller.)
k462p=$(printf '%s\n' "$k462seg" | grep -c "an element gets a box, its parent restyled\|an element gets a box, placed in its parent" || true)
k462d=$(printf '%s\n' "$k462seg" | grep -c "declined (an element without a box would get one" || true)
k462f=$(printf '%s\n' "$k462seg" | grep -c "LIFE BATCHCAUSE cause=" || true)
echo "  JS-unhide-removal: rows $k462r (0), parents restyled for a new box ${k462p} (2), would-get-one declines ${k462d} (0), full rebuilds ${k462f} (0)"
[ "$k462r" = 0 ] && [ "${k462p:-0}" -ge 2 ] && [ "${k462d:-1}" -eq 0 ] && [ "${k462f:-1}" -eq 0 ] || fail "an element a removed sheet un-hides: its parent restyled"
# Patch 464: a batch of 129+ distinct marks -- a <head> mark first, then
# 140 removals and 20 class changes under #list -- coalesces its body marks
# under #list (the head mark kept) and builds its block again whole; no
# "over" full rebuild.
k464r=$(fl_rows JS-over-coalesce CSS-over-coalesce-ref)
k464seg=$(pgseg JS-over-coalesce)
k464c=$(printf '%s\n' "$k464seg" | grep -c "LIFE over: [0-9]* marks coalesced under <div>.*, 1 in <head> kept" || true)
k464w=$(printf '%s\n' "$k464seg" | grep -c "coalesced marks: their common block, built again whole" || true)
k464f=$(printf '%s\n' "$k464seg" | grep -c "LIFE BATCHCAUSE cause=" || true)
echo "  JS-over-coalesce: rows $k464r (0), batches coalesced with the head mark kept ${k464c} (1), common blocks built again whole ${k464w} (1), full rebuilds ${k464f} (0)"
[ "$k464r" = 0 ] && [ "${k464c:-0}" -ge 1 ] && [ "${k464w:-0}" -ge 1 ] && [ "${k464f:-1}" -eq 0 ] || fail "a batch of 129+ marks coalesced under their common block"
# Patch 465: an attribute a sibling rule can see, on the root (data-r on
# <html>) and on a last child (#last's data-t), reaches no later sibling:
# answered locally; #mid's data-t (a <p> after it) still builds the parent
# again whole (445); no full rebuild.
k465r=$(fl_rows JS-sib-root-attr CSS-sib-root-attr-ref)
k465seg=$(pgseg JS-sib-root-attr)
k465n=$(printf '%s\n' "$k465seg" | grep -c "but nothing with a box follows the element" || true)
k465p=$(printf '%s\n' "$k465seg" | grep -c "a sibling selector can match on the data-t attribute: the parent, built again whole" || true)
k465f=$(printf '%s\n' "$k465seg" | grep -c "LIFE BATCHCAUSE cause=" || true)
echo "  JS-sib-root-attr: rows $k465r (0), sibling risks reaching nothing ${k465n} (2), parent rebuilds ${k465p} (1), full rebuilds ${k465f} (0)"
[ "$k465r" = 0 ] && [ "${k465n:-0}" -ge 2 ] && [ "${k465p:-0}" -ge 1 ] && [ "${k465f:-1}" -eq 0 ] || fail "a sibling-rule attribute on the root or a last child answered locally"
# Patch 466: a <template> inserted before <head> (a child-list change on
# the root a sibling rule can see) and its id set in the same batch (an
# id on an element with no box): both answered by the whole-document walk,
# no full rebuild.
k466r=$(fl_rows JS-root-struct CSS-root-struct-ref)
k466seg=$(pgseg JS-root-struct)
k466s=$(printf '%s\n' "$k466seg" | grep -c "sibling change at the root: [0-9]* element(s) restyled in place" || true)
k466i=$(printf '%s\n' "$k466seg" | grep -c "id change on an element with no box, the document re-cascaded" || true)
k466f=$(printf '%s\n' "$k466seg" | grep -c "LIFE BATCHCAUSE cause=" || true)
echo "  JS-root-struct: rows $k466r (0), root sibling changes restyled in place ${k466s} (1), box-less id changes re-cascaded ${k466i} (1), full rebuilds ${k466f} (0)"
[ "$k466r" = 0 ] && [ "${k466s:-0}" -ge 1 ] && [ "${k466i:-0}" -ge 1 ] && [ "${k466f:-1}" -eq 0 ] || fail "the root's child list and a box-less id answered by the document walk"
# Patch 467: an append and a removal in a parent holding an anonymous
# table (a display: table-cell child among the blocks) build the parent
# again whole; no "parent holds more than blocks" decline, no full rebuild.
k467r=$(fl_rows JS-mixed-anon CSS-mixed-anon-ref)
k467seg=$(pgseg JS-mixed-anon)
k467w=$(printf '%s\n' "$k467seg" | grep -c "a child-list change among more than blocks: the parent, built again whole" || true)
k467d=$(printf '%s\n' "$k467seg" | grep -c "declined (parent holds more than blocks)" || true)
k467f=$(printf '%s\n' "$k467seg" | grep -c "LIFE BATCHCAUSE cause=" || true)
echo "  JS-mixed-anon: rows $k467r (0), parents built again whole ${k467w} (1 or more), declines ${k467d} (0), full rebuilds ${k467f} (0)"
[ "$k467r" = 0 ] && [ "${k467w:-0}" -ge 1 ] && [ "${k467d:-1}" -eq 0 ] && [ "${k467f:-1}" -eq 0 ] || fail "a child-list change among more than blocks builds the parent again whole"
# Patch 468: inert attributes no sheet can see (data-atf, data-iml,
# aria-hidden) on a display:block <img>, in a structural batch: nothing to
# rebuild; no "not one line container" decline, no full rebuild.
k468r=$(fl_rows JS-img-inert-attr CSS-img-inert-attr-ref)
k468seg=$(pgseg JS-img-inert-attr)
k468n=$(printf '%s\n' "$k468seg" | grep -c "attribute on an object's box, nothing to rebuild" || true)
k468d=$(printf '%s\n' "$k468seg" | grep -c "declined (block is not one line container of plain content)" || true)
k468f=$(printf '%s\n' "$k468seg" | grep -c "LIFE BATCHCAUSE cause=" || true)
echo "  JS-img-inert-attr: rows $k468r (0), inert attributes on the object's box ${k468n} (3), declines ${k468d} (0), full rebuilds ${k468f} (0)"
[ "$k468r" = 0 ] && [ "${k468n:-0}" -ge 3 ] && [ "${k468d:-1}" -eq 0 ] && [ "${k468f:-1}" -eq 0 ] || fail "inert attributes on an object's box answered with nothing to rebuild"
# Patch 469: aria-expanded (a sibling rule opens the menu after it) on a
# <button> whose parent <li> is display: contents in a flex <ul>: the
# nearest flex box above the parent built again whole; no full rebuild.
k469r=$(fl_rows JS-sib-noparent CSS-sib-noparent-ref)
k469seg=$(pgseg JS-sib-noparent)
k469w=$(printf '%s\n' "$k469seg" | grep -c "a sibling rule's reach: the nearest \(block\|flex or grid box\) above the parent" || true)
k469d=$(printf '%s\n' "$k469seg" | grep -c "declined (a sibling selector can match on the aria-expanded attribute)" || true)
k469f=$(printf '%s\n' "$k469seg" | grep -c "LIFE BATCHCAUSE cause=" || true)
echo "  JS-sib-noparent: rows $k469r (0), nearest box above the parent built again whole ${k469w} (1), declines ${k469d} (0), full rebuilds ${k469f} (0)"
[ "$k469r" = 0 ] && [ "${k469w:-0}" -ge 1 ] && [ "${k469d:-1}" -eq 0 ] && [ "${k469f:-1}" -eq 0 ] || fail "a sibling-rule attribute under a parent with no box"
# Patch 470: class changes on a block in a table cell, a floated block and
# a block in an inline-block, and a text change in a floated block with a
# ::before: built again whole where they are (the cell)
# or with their enclosing block; no "restyled block's parent is not a
# block" decline, no full rebuild.
k470r=$(fl_rows JS-restyle-odd-parent CSS-restyle-odd-parent-ref)
k470seg=$(pgseg JS-restyle-odd-parent)
k470c=$(printf '%s\n' "$k470seg" | grep -c "restyled block in a table cell, built again whole" || true)
k470e=$(printf '%s\n' "$k470seg" | grep -c "restyled block in a float or inline-level box, the enclosing block built again whole" || true)
k470d=$(printf '%s\n' "$k470seg" | grep -c "declined (restyled block's parent is not a block)" || true)
k470f=$(printf '%s\n' "$k470seg" | grep -c "LIFE BATCHCAUSE cause=" || true)
echo "  JS-restyle-odd-parent: rows $k470r (0), cell blocks ${k470c} (1), float / inline-block enclosing rebuilds ${k470e} (3), declines ${k470d} (0), full rebuilds ${k470f} (0)"
[ "$k470r" = 0 ] && [ "${k470c:-0}" -ge 1 ] && [ "${k470e:-0}" -ge 3 ] && [ "${k470d:-1}" -eq 0 ] && [ "${k470f:-1}" -eq 0 ] || fail "a restyled block whose parent is a cell, a float or an inline-block"
# Patch 471: a counting flex box restyled -- a recolour (counting
# unchanged, the counter its items show entering it at 0) rebuilt alone; doubled increments (counting
# changed) given up into the full rebuild; the counter after it right.
k471r=$(fl_rows JS-count-flex CSS-count-flex-ref)
k471seg=$(pgseg JS-count-flex)
k471u=$(printf '%s\n' "$k471seg" | grep -c "restyled box counts, its counting unchanged (shown counters enter it at 0)" || true)
k471c=$(printf '%s\n' "$k471seg" | grep -c "restyled box's counting changed, full reconvert" || true)
k471d=$(printf '%s\n' "$k471seg" | grep -c "declined (the restyled flex or grid box takes part in counting)" || true)
echo "  JS-count-flex: rows $k471r (0), counting unchanged rebuilt alone ${k471u} (1), counting changed given up ${k471c} (1), declines ${k471d} (0)"
[ "$k471r" = 0 ] && [ "${k471u:-0}" -ge 1 ] && [ "${k471c:-0}" -ge 1 ] && [ "${k471d:-1}" -eq 0 ] || fail "a counting flex box restyled with its counting unchanged"
# Patch 472: an id a sibling rule watches (#on + p) set on a boxed <div>:
# the parent built again whole; no decline, no full rebuild.
k472r=$(fl_rows JS-id-sib CSS-id-sib-ref)
k472seg=$(pgseg JS-id-sib)
k472p=$(printf '%s\n' "$k472seg" | grep -c "a sibling selector can match on the id attribute: the parent" || true)
k472d=$(printf '%s\n' "$k472seg" | grep -c "declined (an id change" || true)
k472f=$(printf '%s\n' "$k472seg" | grep -c "LIFE BATCHCAUSE cause=" || true)
echo "  JS-id-sib: rows $k472r (0), parent rebuilt for a sibling-watched id ${k472p} (1), declines ${k472d} (0), full rebuilds ${k472f} (0)"
[ "$k472r" = 0 ] && [ "${k472p:-0}" -ge 1 ] && [ "${k472d:-1}" -eq 0 ] && [ "${k472f:-1}" -eq 0 ] || fail "an id a sibling rule watches, on a boxed element"
# Patch 473: 441's guard, run on purpose -- the simulator's test hook
# leaves inline-blocks carrying data-vb-unmeasured unmeasured; line layout
# measures them (441) and names them (449). One at load, one appended.
k473r=$(fl_rows JS-unmeasured-ib CSS-unmeasured-ib-ref)
k473seg=$(pgseg JS-unmeasured-ib)
k473h=$(printf '%s\n' "$k473seg" | grep -c "test hook: an inline-block left unmeasured" || true)
k473g=$(printf '%s\n' "$k473seg" | grep -c "an inline-block with no min/max widths, measured in line layout" || true)
k473p=$(printf '%s\n' "$k473seg" | grep -ci "LIFE layout: the inline-block: <span" || true)
echo "  JS-unmeasured-ib: rows $k473r (0), hook left unmeasured ${k473h} (2 or more), 441's guard measured ${k473g} (2 or more), 449's probe named ${k473p} (2 or more)"
[ "$k473r" = 0 ] && [ "${k473h:-0}" -ge 2 ] && [ "${k473g:-0}" -ge 2 ] && [ "${k473p:-0}" -ge 2 ] || fail "441's unmeasured inline-block guard, run by the test hook"
# Patch 475: a sheet that makes <html> position: relative restyles the
# root in place (static / relative are the same to box construction); no
# root-style decline, no full rebuild.
k475r=$(fl_rows JS-root-pos CSS-root-pos-ref)
k475seg=$(pgseg JS-root-pos)
k475i=$(printf '%s\n' "$k475seg" | grep -c "the root restyled in place" || true)
k475d=$(printf '%s\n' "$k475seg" | grep -c "declined (an element's style changes, HTML" || true)
k475f=$(printf '%s\n' "$k475seg" | grep -c "LIFE BATCHCAUSE cause=" || true)
echo "  JS-root-pos: rows $k475r (0), roots restyled in place ${k475i} (1), root-style declines ${k475d} (0), full rebuilds ${k475f} (0)"
[ "$k475r" = 0 ] && [ "${k475i:-0}" -ge 1 ] && [ "${k475d:-1}" -eq 0 ] && [ "${k475f:-1}" -eq 0 ] || fail "the root made position: relative, restyled in place"
# Patch 478: two <img> share one slow URL and the first is removed while the
# fetch is pending -- its handle leaves without aborting (and snapshotting)
# the shared object: one llcache object for the URL (477: three), the
# second image still drawn (rows 0). Its URL is its own (?shared478): an
# image this page left fresh in llcache would load CSS-late-link's /slow/
# image at once and finish that page before its late sheet (gate478).
k478r=$(fl_rows NET-js-img-shared-release NET-css-img-shared-release-ref)
k478seg=$(pgseg NET-js-img-shared-release)
k478o=$(printf '%s\n' "$k478seg" | grep -c "Created object .*/slow/lazyimg-01.png?shared478" || true)
echo "  NET-js-img-shared-release: rows $k478r (0), llcache objects for the shared slow image ${k478o} (1)"
[ "$k478r" = 0 ] && [ "${k478o:-0}" -eq 1 ] || fail "a shared fetch released without a snapshot copy"
# Patch 381: on a sheet patch 198 cannot analyse (a pseudo-class in a
# sibling rule's left compound), changes at the parent's tail -- appends
# with only box-less tags after them, removals of the last -- skip the
# sibling-combinator check (nothing boxed follows); :empty still counts.
# Renders row for row as the same steps at parse time; four changes take
# the tail path, a first insertion and an :empty fill decline.
k381r=$(fl_rows JS-sib-tail CSS-sib-tail-ref)
k381seg=$(pgseg JS-sib-tail)
k381t=$(printf '%s\n' "$k381seg" | grep -c "LIFE rebuild local: sibling check at the tail" || true)
k381l=$(printf '%s\n' "$k381seg" | grep -c "LIFE rebuild local: blocks rebuilt\|LIFE rebuild local: child list changed only" || true)
# Patch 446: the first insertion builds the parent again whole (it
# declined); patch 450: so does the :empty fill -- both counted
k381d=$(printf '%s\n' "$k381seg" | grep -c "declined (sibling combinator may restyle on insert/remove)\|declined (a sibling rule tests :empty)\|sibling rule may reach\|tests :empty: the parent, built again whole" || true)	# unit 966: the first insertion styled alone
echo "  JS-sib-tail: rows differing from the parse-time build $k381r (0); ${k381t} tail checks (3 or more), ${k381l} changes local (4 or more), ${k381d} declines or answers for a sibling rule (2 or more)"
[ "$k381r" = 0 ] && [ "${k381t:-0}" -ge 3 ] && [ "${k381l:-0}" -ge 4 ] &&
	[ "${k381d:-0}" -ge 2 ] || fail "sibling check at the tail"
# Patch 382: a flex container (or a block holding more than text) whose
# subtree holds buttons is rebuilt alone, its controls handed to the new
# boxes (box construction finds them by element). Renders row for row as
# the same steps at parse time; the rebuilt button still clicks; a flex
# holding a typed text field keeps the full rebuild.
k382r=$(fl_rows JS-flex-buttons CSS-flex-buttons-ref)
k382seg=$(pgseg JS-flex-buttons)
k382h=$(printf '%s\n' "$k382seg" | grep -c "LIFE rebuild local: restyled box's controls handed to the new boxes" || true)
k382d=$(printf '%s\n' "$k382seg" | grep -c "LIFE rebuild local: declined (restyled flex or grid box holds controls or frames)" || true)
# (Patch 423: the typed text field is rebuilt too now, its value read
# back from the DOM -- no stateful-control decline.)
echo "  JS-flex-buttons: rows differing from the parse-time build $k382r (0); ${k382h} rebuilds handing controls over (2 or more); stateful-control declines ${k382d} (0)"
[ "$k382r" = 0 ] && [ "${k382h:-0}" -ge 2 ] && [ "${k382d:-1}" -eq 0 ] ||
	fail "buttons handed to rebuilt boxes"
# Patch 383: a child-list change on <head> needs no rebuild (a sheet that
# arrives marks for itself), nor an inert attribute (data-*, aria-*,
# role...) on a block of blocks. Renders row for row as the same steps at
# parse time -- the <style> appended to <head> still applies.
k383r=$(fl_rows JS-head-attr CSS-head-attr-ref)
k383seg=$(pgseg JS-head-attr)
k383h=$(printf '%s\n' "$k383seg" | grep -c "LIFE rebuild local: <head>'s children changed, nothing rendered" || true)
k383a=$(printf '%s\n' "$k383seg" | grep -c "LIFE rebuild local: attribute on a block of blocks, nothing to rebuild" || true)
echo "  JS-head-attr: rows differing from the parse-time build $k383r (0); ${k383h} <head> changes needing no rebuild (3 or more); ${k383a} inert attributes (2 or more)"
[ "$k383r" = 0 ] && [ "${k383h:-0}" -ge 3 ] && [ "${k383a:-0}" -ge 2 ] ||
	fail "head changes and inert attributes need no rebuild"
# Patch 385: fixes1135's cap defers class churn instead of dropping it.
# Four class changes 600 ms apart: the span's is local, the paragraph's
# three are full rebuilds and the third is past the cap. Before 385 it
# was dropped (14 stale rows); now it waits for its window and the page
# renders row for row as the same changes at parse time.
k385r=$(fl_rows JS-class-churn CSS-class-churn-ref)
k385seg=$(pgseg JS-class-churn)
k385d=$(printf '%s\n' "$k385seg" | grep -c "LIFE cosmetic rebuild deferred" || true)
k385l=$(printf '%s\n' "$k385seg" | grep -c "LIFE rebuild local: rebuilt and laid out" || true)
echo "  JS-class-churn: rows differing from the parse-time build $k385r (0); ${k385d} class rebuilds deferred past the cap (1 or more); ${k385l} answered locally (1 or more)"
[ "$k385r" = 0 ] && [ "${k385d:-0}" -ge 1 ] && [ "${k385l:-0}" -ge 1 ] ||
	fail "class churn past the cap is deferred, not dropped"
# Patch 386: <object>/<embed> survive a full rebuild. Three full
# rebuilds (one after an <object>'s block is removed) against a STATIC
# reference of the final state. Before 386 every object drew blank
# (180 rows); the relink retired the new tree's own entries.
k386r=$(fl_rows JS-object-rebuild CSS-object-rebuild-ref)
k386seg=$(pgseg JS-object-rebuild)
k386k=$(printf '%s\n' "$k386seg" | grep -c "LIFE full rebuild kept [0-9]* new object/embed entries" || true)
echo "  JS-object-rebuild: rows differing from the static final state $k386r (0); ${k386k} full rebuilds keeping the new tree's objects (2 or more)"
[ "$k386r" = 0 ] && [ "${k386k:-0}" -ge 2 ] ||
	fail "objects and embeds survive a full rebuild"
# Patch 388: the in-sim test 387's entry asked for -- a <style> that
# leaves the DOM during the page's lifetime stops cascading. The page
# inserts and removes two sheets (parse-time #sA, script-inserted
# #sB); each removal is a <head> no-op (383), so a class toggle on
# the watched paragraph forces the rebuild whose up-front prune must
# drop the detached entry -- the local path declines, the full
# reconvert paints without the sheet. Final state vs the static
# reference, row for row; the declines must be in the page's log.
# (The 387 walk read a removed node's cut chain as attached -- 388
# ends it on the document's type; without that fix both boxes stay
# red and the rows differ.)
k388r=$(fl_rows JS-style-detach CSS-style-detach-ref)
k388seg=$(pgseg JS-style-detach)
# patch 451: a removal that restyles a few elements is answered in place
k388d=$(printf '%s\n' "$k388seg" | grep -c "LIFE rebuild local: declined (detached stylesheet pruned)\|sheet removal: [0-9]* element(s) restyled in place" || true)
k388p=$(printf '%s\n' "$k388seg" | grep -c "WORK reconvert: pruned" || true)
echo "  JS-style-detach: rows differing from the static final state $k388r (0); ${k388d} pruned-sheet answers, declined or restyled in place (2 or more); full-reconvert prunes $k388p"
[ "$k388r" = 0 ] && [ "${k388d:-0}" -ge 2 ] ||
fail "a removed <style> stops cascading"
# Patch 389: a <link> that leaves the DOM stops cascading too. The
# 387/388 prune could not see a link's entry (created with node ==
# NULL), so a removed <link> kept cascading through every rebuild.
# 389 gives the entry its element and checks the sheet's content
# object: a settled sheet is released at the prune; a sheet removed
# mid-flight keeps its handle in the slot for the fetch's callback
# (whose lookup-by-handle would trip its assert on a NULLed slot).
# The page removes #b1's settled sheet and #b2's /slow/ sheet before
# it lands; the class toggle forces the rebuild whose up-front prune
# drops both. Final state vs the static reference, row for row.
k389r=$(fl_rows NET-js-link-detach CSS-link-detach-ref)
k389seg=$(pgseg NET-js-link-detach)
# patch 451: a removal that restyles a few elements is answered in place
k389d=$(printf '%s\n' "$k389seg" | grep -c "LIFE rebuild local: declined (detached stylesheet pruned)\|sheet removal: [0-9]* element(s) restyled in place" || true)
k389p=$(printf '%s\n' "$k389seg" | grep -c "WORK reconvert: pruned" || true)
k389s=$(sed -n 's/.*STR \(LINKDETACH: [0-9]*\/[0-9]* passed\).*/\1/p' "$(ls "$R"/*NET-js-link-detach*.plot 2>/dev/null | head -1)" 2>/dev/null | head -1)
echo "  NET-js-link-detach: rows differing from the static final state $k389r (0); ${k389d} pruned-sheet answers, declined or restyled in place (1 or more); full-reconvert prunes $k389p; ${k389s:-no summary}"
[ "$k389r" = 0 ] && [ "${k389d:-0}" -ge 1 ] && [ "$k389s" = "LINKDETACH: 3/3 passed" ] ||
fail "a removed <link> stops cascading"
# Unit 390: census -- a <link rel=preload as=stylesheet> never cascades:
# the rel check in html_css_process_link (strcasestr(rel, "stylesheet"))
# returns before any fetch, so no sheet entry exists and the 387/388/389
# prune has nothing to see. A real stylesheet with the same URL takes the
# normal path: it cascades after the page is DONE, and once it leaves the
# DOM the prune drops it. b1 stays blue through the whole preload phase,
# goes red only while the real sheet lives, blue again after its removal
# (the class toggle forces the rebuild whose up-front prune drops it).
# Final state vs the static reference, row for row.
k390r=$(fl_rows NET-js-link-preload CSS-link-preload-ref)
k390seg=$(pgseg NET-js-link-preload)
# patch 451: a removal that restyles a few elements is answered in place
k390d=$(printf '%s\n' "$k390seg" | grep -c "LIFE rebuild local: declined (detached stylesheet pruned)\|sheet removal: [0-9]* element(s) restyled in place" || true)
k390p=$(printf '%s\n' "$k390seg" | grep -c "WORK reconvert: pruned" || true)
k390s=$(sed -n 's/.*STR \(LINKPRELOAD: [0-9]*\/[0-9]* passed\).*/\1/p' "$(ls "$R"/*NET-js-link-preload*.plot 2>/dev/null | head -1)" 2>/dev/null | head -1)
echo "  NET-js-link-preload: rows differing from the static final state $k390r (0); ${k390d} pruned-sheet answers, declined or restyled in place (1 or more); full-reconvert prunes $k390p; ${k390s:-no summary}"
[ "$k390r" = 0 ] && [ "${k390d:-0}" -ge 1 ] && [ "$k390s" = "LINKPRELOAD: 3/3 passed" ] ||
fail "a preload never cascades; the same-URL stylesheet does, and prunes"
# Patch 371: a page with frames takes the local paths too (before: every
# change refused, "page has frames"). Its eleven steps render row for row
# as the same steps run at parse time; on that page the changes above and
# below the frame are rebuilt locally (laid out whole: a frame after the
# change keeps the relayout from moving it); a removed frame -- in a
# removed block, or below a line's top level in an inline-block -- still
# takes the full rebuild.
frr=$(fl_rows NET-js-frames-local NET-css-frames-local-ref)
frl=$(pgseg NET-js-frames-local |
	grep -c "LIFE rebuild local: \(rebuilt\|block restyled\|blocks rebuilt\)" || true)
frd=$(grep -c "LIFE rebuild local: declined (old content has a frame)" "$R/netsurf.log" || true)
frb=$(grep -c "LIFE rebuild local: declined (removed block holds objects or frames)" "$R/netsurf.log" || true)
frn=$(grep -c "LIFE rebuild local: declined (page has frames)" "$R/netsurf.log" || true)
echo "  JS-frames-local: rows differing from the parse-time build $frr (0); ${frl} changes rebuilt locally on the page (7 or more); frame declines: in a line ${frd} (1 or more), in a removed block ${frb} (1 or more); 'page has frames' ${frn} (0)"
[ "$frr" = 0 ] && [ "${frl:-0}" -ge 7 ] && [ "${frd:-0}" -ge 1 ] &&
	[ "${frb:-0}" -ge 1 ] && [ "${frn:-0}" = 0 ] ||
	fail "changes on a page with frames taken locally"
[ -n "$lnp" ] && grep -aho 'STR [0-9] [^"]*FAIL' $lnp | sort -u | sed 's/^STR /  /'
# Structural/counter lists (Patch 192): inserting/removing a list item on a
# page whose CSS uses :nth-child() or CSS counters declines the local path
# (following siblings would keep stale styles/counter text) and a removed
# item's marker box is freed.
lsp=$(ls "$R"/*NET-js-list-structural*.plot 2>/dev/null)
lsr=$(sed -n 's/.*STR \(LISTSTRUCT: [0-9]*\/[0-9]* passed\).*/\1/p' $lsp 2>/dev/null | head -1)
# patch 379: the counter cases decline as the counting subtrees they are
lsd=$(grep -c 'LIFE rebuild local: declined (structural selectors or counters in page CSS)\|LIFE rebuild local: declined (a removed block takes part in counting)\|LIFE rebuild local: building a new block takes part in counting' "$R/netsurf.log" || true)
lsm=$(grep -c 'box_free: freed list marker' "$R/netsurf.log" || true)
echo "  JS-list-structural: ${lsr:-no summary}; ${lsd} structural/counter declines, ${lsm} markers freed"
[ -n "$lsp" ] && grep -aho 'STR [0-9] [^"]*FAIL' $lsp | sort -u | sed 's/^STR /  /'
# Sibling insert/remove (Patch 198): inserting or removing a block that can
# move a following sibling's match through a + / ~ rule (or flip the
# parent's :empty / an ancestor's :has) declines the local path; the test
# page asserts the sibling's computed colour actually changed (on the local
# path it would stay stale). The engine log must show the declines.
sbp=$(ls "$R"/*NET-js-block-sibling-insert*.plot 2>/dev/null)
sbr=$(sed -n 's/.*STR \(SIBINS: [0-9]*\/[0-9]* passed\).*/\1/p' $sbp 2>/dev/null | head -1)
# Patch 446: those changes build the parent again whole now (the page's
# own SIBINS assertions still check the siblings' computed colours);
# sbd counts the parent rebuilds in the page's window, sbdd any decline
sbd=$(pgseg NET-js-block-sibling-insert |
	grep -c 'LIFE rebuild local: sibling rule may reach' || true)	# unit 966: styled alone
sbdd=$(grep -c 'LIFE rebuild local: declined (sibling combinator may restyle on insert/remove)' "$R/netsurf.log" || true)
echo "  JS-block-sibling-insert: ${sbr:-no summary}; ${sbd} insert/remove sibling changes, styled alone (2 or more); ${sbdd} sibling declines anywhere"
[ -n "$sbp" ] && grep -aho 'STR [0-9] [^"]*FAIL' $sbp | sort -u | sed 's/^STR /  /'
# :has() gaps (Patch 193): sibling-lead multi-part relative selectors match
# descendants of following siblings; element.querySelectorAll(':scope')
# includes the element; nested :has() and :has() with pseudo-classes.
h9p=$(ls "$R"/*NET-js-has193*.plot 2>/dev/null)
h9r=$(sed -n 's/.*STR \(HAS193: [0-9]*\/[0-9]* passed\).*/\1/p' $h9p 2>/dev/null | head -1)
echo "  JS-has193: ${h9r:-no summary}"
[ -n "$h9p" ] && grep -aho 'STR [0-9] [^"]*FAIL' $h9p | sort -u | sed 's/^STR /  /'
# Flex stretch vs max-height (Patch 194): stretched nested flex/grid items
# keep a valid max-height clamp; stretch restoration still applies without
# max-height and does not over-clamp a larger max-height.
smp=$(ls "$R"/*NET-js-flex-stretch-maxheight*.plot 2>/dev/null)
smr=$(sed -n 's/.*STR \(STRMAX194: [0-9]*\/[0-9]* passed\).*/\1/p' $smp 2>/dev/null | head -1)
echo "  JS-flex-stretch-maxheight: ${smr:-no summary}"
[ -n "$smp" ] && grep -aho 'STR [0-9] [^"]*FAIL' $smp | sort -u | sed 's/^STR /  /'
# Flex centering single-line only (Patch 195): patch 183's oversized-item
# centering applies to single-line flex; multi-line uses per-line cross size.
f95p=$(ls "$R"/*NET-js-flex195*.plot 2>/dev/null)
f95r=$(sed -n 's/.*STR \(FLEX195: [0-9]*\/[0-9]* passed\).*/\1/p' $f95p 2>/dev/null | head -1)
echo "  JS-flex195: ${f95r:-no summary}"
[ -n "$f95p" ] && grep -aho 'STR [0-9] [^"]*FAIL' $f95p | sort -u | sed 's/^STR /  /'
# webkit-appearance (Patch 196): canonical legacy keywords parse (all ->
# auto); gcs.webkitAppearance and getPropertyValue('-webkit-appearance')
# answer; el.style.webkitAppearance get/set round-trips.
a96p=$(ls "$R"/*NET-js-appearance196*.plot 2>/dev/null)
a96r=$(sed -n 's/.*STR \(APPEAR196: [0-9]*\/[0-9]* passed\).*/\1/p' $a96p 2>/dev/null | head -1)
echo "  JS-appearance196: ${a96r:-no summary}"
[ -n "$a96p" ] && grep -aho 'STR [0-9] [^"]*FAIL' $a96p | sort -u | sed 's/^STR /  /'
# Selectors (Patch 178): matches / closest / querySelector(All) against
# Chromium's answers for 85 cases (JS-selectors.html carries them).
slp=$(ls "$R"/*NET-js-selectors*.plot 2>/dev/null)
slr=$(sed -n 's/.*STR \(SELECTORS: [0-9]*\/[0-9]* passed\).*/\1/p' $slp 2>/dev/null | head -1)
echo "  JS-selectors: ${slr:-no summary}"
[ "$slr" = "SELECTORS: 89/89 passed" ] || { [ -n "$slp" ] && grep -aho 'STR [^"]*(want[^"]*' $slp | head -3 | sed 's/^STR /  /'; }
# Character data (Patch 179): a detached text node's data set no longer
# crashes libdom; CharacterData edits; characterData mutation records.
cdp=$(ls "$R"/*NET-js-chardata*.plot 2>/dev/null)
cdr=$(sed -n 's/.*STR \(CHARDATA: [0-9]*\/[0-9]* passed\).*/\1/p' $cdp 2>/dev/null | head -1)
echo "  JS-chardata: ${cdr:-no summary}"
[ -n "$cdp" ] && grep -aho 'STR [0-9] [^"]*FAIL' $cdp | sort -u | sed 's/^STR /  /'
# Flex header (Patch 180): google's header reduced -- flex: 1 0 auto grows
# (libcss shorthand), a nested flex container stretches, a flex container
# is not collapsed through, calc() line-height, border-box min-height.
fhp=$(ls "$R"/*NET-css-flex-header*.plot 2>/dev/null)
fhr=$(sed -n 's/.*STR \(FLEXHDR: [0-9]*\/[0-9]* passed\).*/\1/p' $fhp 2>/dev/null | head -1)
echo "  CSS-flex-header: ${fhr:-no summary}"
[ -n "$fhp" ] && grep -aho 'STR [0-9] [^"]*FAIL' $fhp | sort -u | sed 's/^STR /  /'
# Patch 669 (ArchWiki): margin collapsing stops at a padded parent and is
# not applied twice; a child's net-negative margins shrink its parent's
# intrinsic width; line-height >> font-size centres the baseline on the
# half-leading. Four reduced pages: deep-margin collapse, the sitenotice
# chain, the titlebar flex row, and the 45px header line-height.
mc669p=$(ls "$R"/*NET-css-archwiki-margin-collapse*.plot 2>/dev/null | head -1)
mc669r=$(sed -n 's/.*STR \(MARGCOL: [0-9]*\/[0-9]* passed\).*/\1/p' "$mc669p" 2>/dev/null | head -1)
echo "  CSS-archwiki-margin-collapse: ${mc669r:-no summary}"
[ -n "$mc669p" ] && grep -aho 'STR [0-9] [^"]*FAIL' "$mc669p" | sort -u | sed 's/^STR /  /'
# QC 681: verdict enforced, not just echoed.
[ "$mc669r" = "MARGCOL: 3/3 passed" ] || fail "archwiki margin-collapse ${mc669r:-no summary}"
sn669p=$(ls "$R"/*NET-css-archwiki-sitenotice*.plot 2>/dev/null | head -1)
sn669r=$(sed -n 's/.*STR \(NOTICE: [0-9]*\/[0-9]* passed\).*/\1/p' "$sn669p" 2>/dev/null | head -1)
echo "  CSS-archwiki-sitenotice: ${sn669r:-no summary}"
[ -n "$sn669p" ] && grep -aho 'STR [0-9] [^"]*FAIL' "$sn669p" | sort -u | sed 's/^STR /  /'
# QC 681: verdict enforced, not just echoed.
[ "$sn669r" = "NOTICE: 3/3 passed" ] || fail "archwiki sitenotice ${sn669r:-no summary}"
tb669p=$(ls "$R"/*NET-css-archwiki-titlebar*.plot 2>/dev/null | head -1)
tb669r=$(sed -n 's/.*STR \(TITLEBAR: [0-9]*\/[0-9]* passed\).*/\1/p' "$tb669p" 2>/dev/null | head -1)
echo "  CSS-archwiki-titlebar: ${tb669r:-no summary}"
[ -n "$tb669p" ] && grep -aho 'STR [0-9] [^"]*FAIL' "$tb669p" | sort -u | sed 's/^STR /  /'
# QC 681: verdict enforced, not just echoed.
[ "$tb669r" = "TITLEBAR: 4/4 passed" ] || fail "archwiki titlebar ${tb669r:-no summary}"
hl669p=$(ls "$R"/*NET-css-archwiki-header-lineheight*.plot 2>/dev/null | head -1)
hl669r=$(sed -n 's/.*STR \(HDR45: [0-9]*\/[0-9]* passed\).*/\1/p' "$hl669p" 2>/dev/null | head -1)
echo "  CSS-archwiki-header-lineheight: ${hl669r:-no summary}"
[ -n "$hl669p" ] && grep -aho 'STR [0-9] [^"]*FAIL' "$hl669p" | sort -u | sed 's/^STR /  /'
# QC 681: verdict enforced, not just echoed.
[ "$hl669r" = "HDR45: 2/2 passed" ] || fail "archwiki header-lineheight ${hl669r:-no summary}"
# The header baseline is paint, not a rect: pixel check on the snapshot.
# (692,29) is ink (153,153,153) and (692,38) background (51,51,51) with
# the half-leading baseline; the old 0.75*line_height baseline paints
# the other way round.
hl669s=$(ls "$OUT"/snaps/N-*-NET-css-archwiki-header-lineheight.png 2>/dev/null | head -1)
hl669px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$hl669s" 692,29 692,38 2>/dev/null | awk '{printf "%s ", $2}')
echo "  CSS-archwiki-header-lineheight pixels: ${hl669px:-none} (153 51)"
[ "${hl669px:-none}" = "153 51 " ] || fail "archwiki header-lineheight baseline pixels ${hl669px:-none}"
# Mixed font sizes in one line (Patch 669, Review 1): the small and
# big 'xxxx' runs must share a baseline -- their ink bottoms (the
# 'x' bottom sits on the baseline) must agree within 1px in both
# paragraphs. JS cannot see the paint baseline, so scan the
# snapshot: first two ink runs per column (the third run is the
# page's own summary paragraph). Chromium: 64/64 and 150/150.
mx669p=$(ls "$R"/*NET-css-mix-baseline*.plot 2>/dev/null | head -1)
mx669r=$(sed -n 's/.*STR \(MIX: [0-9]*\/[0-9]* passed\).*/\1/p' "$mx669p" 2>/dev/null | head -1)
echo "  CSS-mix-baseline: ${mx669r:-no summary}"
[ -n "$mx669p" ] && grep -aho 'STR [0-9] [^"]* FAIL' "$mx669p" | sort -u | sed 's/^STR /  /'
# QC 681: verdict enforced, not just echoed.
[ "$mx669r" = "MIX: 3/3 passed" ] || fail "mix-baseline ${mx669r:-no summary}"
mx669s=$(ls "$OUT"/snaps/N-*-NET-css-mix-baseline.png 2>/dev/null | head -1)
mx669px=$(python3 - "$mx669s" <<'PY' 2>/dev/null
import sys, struct, zlib
def decode(path):
    data = open(path, 'rb').read()
    pos, idat, w, h = 8, b'', 0, 0
    while pos < len(data):
        n, typ = struct.unpack('>I4s', data[pos:pos+8])
        body = data[pos+8:pos+8+n]
        if typ == b'IHDR':
            w, h, depth, ctype = struct.unpack('>IIBB', body[:10])
            bpp = 3 if ctype == 2 else 4
        elif typ == b'IDAT':
            idat += body
        pos += 12 + n
    raw, stride, rows, prev = zlib.decompress(idat), w*bpp, [], None
    for y in range(h):
        f, line = raw[y*(stride+1)], bytearray(raw[y*(stride+1)+1:(y+1)*(stride+1)])
        for i in range(stride):
            a = line[i-bpp] if i >= bpp else 0
            b = prev[i] if prev else 0
            c = prev[i-bpp] if prev and i >= bpp else 0
            if f == 1: line[i] = (line[i]+a) & 255
            elif f == 2: line[i] = (line[i]+b) & 255
            elif f == 3: line[i] = (line[i]+(a+b)//2) & 255
            elif f == 4:
                p = a+b-c; pa, pb, pc = abs(p-a), abs(p-b), abs(p-c)
                line[i] = (line[i]+(a if pa<=pb and pa<=pc else b if pb<=pc else c)) & 255
        rows.append(line); prev = line
    return rows, bpp
rows, bpp = decode(sys.argv[1])
def bottoms(x0, x1):
    runs, start = [], None
    for y in range(20, 522):
        dark = any(all(v < 128 for v in rows[y][x*bpp:x*bpp+3]) for x in range(x0, x1+1))
        if dark and start is None: start = y
        if not dark and start is not None: runs.append((start, y-1)); start = None
    if start is not None: runs.append((start, 521))
    return [r[1] for r in runs[:2]]
small, big = bottoms(12, 40), bottoms(85, 160)
print('small %s big %s' % (small, big))
print('ok' if len(small) == 2 and len(big) == 2 and all(abs(a-b) <= 1 for a, b in zip(small, big)) else 'FAIL')
PY
)
mx669ok=$(printf '%s\n' "$mx669px" | tail -1)
echo "  CSS-mix-baseline ink bottoms: ${mx669px:-none} (want equal within 1px)"
[ "${mx669ok:-none}" = "ok" ] || fail "mix-baseline ink bottoms ${mx669px:-none}"
# Pivot stretch (Patch 673): a row-flex item that is itself a flex
# container stretches to the row's cross size and the stretched height
# is definite for the relayout, so justify-content:center centres the
# icon+title group (YouTube's pivot bar).
pvp=$(ls "$R"/*NET-css-pivot-stretch*.plot 2>/dev/null | head -1)
pvr=$(sed -n 's/.*STR \(PIVOT: [0-9]*\/[0-9]* passed\).*/\1/p' "$pvp" 2>/dev/null | head -1)
echo "  CSS-pivot-stretch: ${pvr:-no summary}"
[ -n "$pvp" ] && grep -aho 'STR [0-9] [^"]*FAIL' "$pvp" | sort -u | sed 's/^STR /  /'
[ "$pvr" = "PIVOT: 3/3 passed" ] || fail "nested flex item stretch (Patch 673)"
# Pre-layout measure (Patch 673): a getBoundingClientRect declined
# before any box exists latches, and one synthetic resize after the
# first layout lets the page re-measure against real geometry.
prm=$(ls "$R"/*NET-js-prelayout-measure*.plot 2>/dev/null | head -1)
prr=$(sed -n 's/.*STR \(PRELAYOUT: [0-9]*\/[0-9]* passed\).*/\1/p' "$prm" 2>/dev/null | head -1)
echo "  JS-prelayout-measure: ${prr:-no summary}"
[ -n "$prm" ] && grep -aho 'STR [0-9] [^"]*FAIL' "$prm" | sort -u | sed 's/^STR /  /'
[ "$prr" = "PRELAYOUT: 2/2 passed" ] || fail "pre-layout geometry latch / resize (Patch 673)"
# Shadow ink (Patch 673): a shadowed box that is the only descendant
# of its ancestors paints to offset + spread + blur. Pixel samples at
# x=480 below the card's bottom edge (y=192): y=208 and y=210 are
# grey, not white -- the half-blur ink clip cut the falloff at y=206.
si_snap=$(ls "$OUT"/snaps/N-*-CSS-shadow-ink.png 2>/dev/null | head -1)
si_px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$si_snap" 480,208 480,210 2>/dev/null | awk '{printf "%s,%s,%s ", $2, $3, $4}')
echo "  CSS-shadow-ink: pixels [${si_px:-none}] (grey, grey)"
si_ok=1
[ -n "$si_snap" ] || si_ok=0
set -- $si_px; [ $# -eq 2 ] || si_ok=0
# Patch 681: grey and bounded, not any red channel < 255 (black
# text or the HUD passed the old check).
for si_v in $si_px; do
	si_r=${si_v%%,*}; si_rest=${si_v#*,}; si_g=${si_rest%%,*}; si_b=${si_rest#*,}
	[ "$si_r" = "$si_g" ] && [ "$si_g" = "$si_b" ] && [ "$si_r" -ge 200 ] && [ "$si_r" -lt 255 ] || si_ok=0
done
[ "$si_ok" = 1 ] || fail "box-shadow ink extent (Patch 673)"
# Patch 680: a non-replaced inline's border/background/rect is its
# content area (own font ascent + descent), not the line-height;
# line box heights are unchanged. 8 getBoundingClientRect checks
# (abbr, span background, padding+border, larger font, 16px/10px,
# <a> background, nested inlines, div heights) plus a pixel check:
# the #p5 link's yellow background spans snapshot rows 111..129, as
# in Chromium (105..123 before unit 726, which makes the line with the
# 32px text above it 6 px higher), not 106..135.
ic680p=$(ls "$R"/*NET-css-inline-content-area*.plot 2>/dev/null | head -1)
ic680r=$(sed -n 's/.*STR \(INLCA: [0-9]*\/[0-9]* passed\).*/\1/p' "$ic680p" 2>/dev/null | head -1)
echo "  CSS-inline-content-area: ${ic680r:-no summary}"
[ -n "$ic680p" ] && grep -aho 'STR [0-9] [^"]* FAIL' "$ic680p" | sort -u | sed 's/^STR /  /'
[ "$ic680r" = "INLCA: 8/8 passed" ] || fail "inline content-area rects ${ic680r:-none}"
ic680s=$(ls "$OUT"/snaps/N-*-NET-css-inline-content-area.png 2>/dev/null | head -1)
ic680px=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$ic680s" 26,110 26,112 26,129 26,130 2>/dev/null | awk '{printf "%s ", $3}')
echo "  CSS-inline-content-area link pixels: ${ic680px:-none} (want 255 204 204 255)"
[ "${ic680px:-none}" = "255 204 204 255 " ] || fail "inline content-area link pixels ${ic680px:-none}"
# Account bar (Patch 182): a script innerHTML on a standards-mode page
# must not switch the page into quirks; the absolutely-positioned
# sign-in button stays top-right, live class matching stays case-sensitive.
abp=$(ls "$R"/*NET-css-account-bar*.plot 2>/dev/null)
abr=$(sed -n 's/.*STR \(ACCTBAR: [0-9]*\/[0-9]* passed\).*/\1/p' $abp 2>/dev/null | head -1)
echo "  CSS-account-bar: ${abr:-no summary}"
[ -n "$abp" ] && grep -aho 'STR [0-9] [^"]*FAIL' $abp | sort -u | sed 's/^STR /  /'
# Appearance (Patch 184): -webkit-appearance is read as appearance and the
# legacy widget values (button/textfield/...) compute to auto; an unknown
# value drops. Six getComputedStyle cases (Chromium's answers).
app=$(ls "$R"/*NET-css-appearance*.plot 2>/dev/null)
appr=$(sed -n 's/.*STR \(APPEAR: [0-9]*\/[0-9]* passed\).*/\1/p' $app 2>/dev/null | head -1)
echo "  CSS-appearance: ${appr:-no summary}"
[ -n "$app" ] && grep -aho 'STR [0-9] [^"]*FAIL' $app | sort -u | sed 's/^STR /  /'
[ -n "$ptp" ] && { grep -o 'STR [0-9]* [0-9] .* FAIL' "$ptp" | sed 's/^STR /  /' || true; }
# Patch 165: a script's text change rebuilds and lays out only its block
# (html_reconvert_local): three text edits on a 5000-paragraph page, each
# < 60 ms of stall, and the engine log shows them done locally.
# Patch 166: the same for a paragraph inserted, appended and removed
# (layout_relayout_block): placed locally, < 60 ms each.
dsp=$(ls "$R"/*NET-js-dom-stall-bottom.plot 2>/dev/null | head -1)
dsr=$(sed -n 's/.*STR \(DOMSTALL: [0-9]*\/[0-9]* passed\).*/\1/p' "$dsp" 2>/dev/null | head -1)
if [ -z "$dsr" ]; then
	dsp=$(ls "$R"/*NET-js-dom-stall.plot 2>/dev/null | head -1)
	dsr=$(sed -n 's/.*STR \(DOMSTALL: [0-9]*\/[0-9]* passed\).*/\1/p' "$dsp" 2>/dev/null | head -1)
fi
echo "  JS-dom-stall: ${dsr:-no summary}"
[ -n "$dsp" ] && { grep -o 'STR [0-9]* [0-9] .* FAIL' "$dsp" | sed 's/^STR /  /' || true; }
dsl=$(pgseg NET-js-dom-stall)
ds_local=$(printf '%s\n' "$dsl" | grep -c 'LIFE rebuild local: rebuilt and laid out' || true)
ds_blocks=$(printf '%s\n' "$dsl" | grep -c 'LIFE rebuild local: blocks placed' || true)
echo "  JS-dom-stall engine: ${ds_local} text changes rebuilt locally, ${ds_blocks} block changes placed locally"
# Patch 309 (doc 20 stage 1): the 120-mark burst must trip the guard --
# with 200 paragraphs the initial-conversion budget is smaller than the
# burst's local cost, so the guard fires (guard=1) and the rest takes one
# full reconvert. The stage-0 census showed the innerHTML batch's full
# reconvert (local=1); the burst adds the guard trip. Both mechanisms are
# exercised: local answers where cheap, guard where expensive.
# Patch 376: the innerHTML batch (200 paragraphs into the empty #big) is
# now built locally -- 373's empty-block route meets 376's subtree rebuild
# -- so the guard trip is the only full reconvert left (total=1, local=0);
# the page still reads back BATCHBURST 3/3 from its own DOM.
# Patch 452: past the budget the guard decides on the marks LEFT (cost per
# answered mark x marks left vs the budget; it trips at twice the budget
# whatever is left). gate452 showed what this check really read: the
# FULLCAUSE line in the burst's window is printed at the navigation reset
# INTO it, so it is the previous page's census -- NET-js-dom-stall's, whose
# batch trips the guard (1 answered, 17 left, expected ~740 ms against a
# ~12 ms budget). The 120-mark burst itself is answered locally (cheap since
# 376) and never reaches its budget. So: dom-stall's own window holds a
# "tripped" decision, the census read in the burst's window says guard=1,
# and the burst needs no full reconvert of its own.
bbseg=$(pgseg NET-js-batch-burst)
dsseg=$(pgseg NET-js-dom-stall)
bbl=$(printf '%s\n' "$bbseg" | grep -a 'LIFE FULLCAUSE' | tail -1)
bbt=$(printf '%s\n' "$dsseg" | grep -a -c 'LIFE guard: tripped' || true)
bbf=$(printf '%s\n' "$bbseg" | grep -a -c 'LIFE BATCHCAUSE cause=' || true)
bbc=$(grep -a -c 'LIFE guard: past the budget' "$R/netsurf.log" || true)
echo "  JS-batch-burst census (JS-dom-stall's): ${bbl:-no FULLCAUSE}; dom-stall guard trips ${bbt} (1 or more), burst full reconverts ${bbf} (0); guard continued past the budget ${bbc} times in the run"
case "$bbl" in
	*"total=1 over=0 nonode=0 kind=0 local=0 two=0 guard=1"*)
		[ "${bbt:-0}" -ge 1 ] && [ "${bbf:-1}" -eq 0 ] ||
			o2_bad="$o2_bad js-batch-burst-census";;
	*) o2_bad="$o2_bad js-batch-burst-census";;
esac
# Patch 313: on the attr-local page, the load innerHTML batch commits a
# local-cause full reconvert and the setAttribute batch (9 data-x
# answered locally, 1 data-flag whose attribute a used sheet references)
# commits a kind-cause full reconvert via try_local's kind gate.
# BATCHCAUSE is logged synchronously at each flush, inside the page's
# own window -- unlike the patch-308 census, which prints at the next
# navigation reset and can split a page's causes across two windows.
acl=$(pgseg NET-js-attr-local | grep -a 'LIFE BATCHCAUSE cause=' || true)
acl_kind=$(printf '%s\n' "$acl" | grep -c 'cause=kind' || true)
acl_local=$(printf '%s\n' "$acl" | grep -c 'cause=local' || true)
# Patch 417: the data-flag change (a used sheet selects on it) is no
# longer a kind decline: it is re-selected as a class change, locally.
acl_flag=$(pgseg NET-js-attr-local | grep -a -c 'data-flag attribute change, as a class change' || true)
# Patch 440: the load innerHTML batch (ten <div>s into #host, written while
# the page parses, so their boxes exist before the flush) was "no inserted
# or removed block found" and the local-cause full reconvert; #host is now
# built again whole (a block of blocks with no block in or out).
acl_whole=$(pgseg NET-js-attr-local | grep -a -c 'a block of blocks with no block in or out, built again whole' || true)
# Patch 527: that innerHTML is written while the page parses, before the
# first box build begins -- the build reads it, its mark is dropped ("a
# change before the first box build"): nothing to build again. Either
# answer counts.
acl_pre=$(pgseg NET-js-attr-local | grep -a -c 'a change before the first box build, nothing to rebuild' || true)
echo "  JS-attr-local batch causes: kind=${acl_kind} (0) local=${acl_local} (0); block of blocks built again whole ${acl_whole} or its mark dropped before the first build ${acl_pre} (1 or more); data-flag re-selected ${acl_flag} (1)"
[ "$acl_kind" -eq 0 ] && [ "$acl_local" -eq 0 ] && { [ "${acl_whole:-0}" -ge 1 ] || [ "${acl_pre:-0}" -ge 1 ]; } && [ "${acl_flag:-0}" -ge 1 ] || o2_bad="$o2_bad js-attr-local-batchcause"
# Patch 316 (doc 23 stage 1): the sheet census. Each committed full
# reconvert of a nodeless batch logs which stylesheet entries marked it
# ("LIFE SHEETCAUSE sheets=N", synchronous, inside the page's window).
# The census page edits one <style> (a sheets=1 batch), then two in one
# task (sheets=2), and checks both restyles landed.
scc=$(pgseg NET-js-sheet-census | grep -a 'LIFE SHEETCAUSE sheets=' || true)
scc_one=$(printf '%s\n' "$scc" | grep -c 'sheets=1$' || true)
scc_multi=$(printf '%s\n' "$scc" | grep -c 'sheets=[2-9]' || true)
# Patch 320 gate fix: read the BOTTOM dump. The page is now taller than
# the screen (7000 px spacer, like JS-attr-local), so the autotest takes
# the bottom pass, whose 7 s settle window covers the 1500 ms legs (this
# engine's JS timers run ~450 ms late; the top dump -- taken ~700 ms after
# the first leg's repaint -- shows the initial state).
scp=$(ls "$R"/*NET-js-sheet-census-bottom.plot 2>/dev/null | head -1)
scr=$(sed -n 's/.*STR \(SHEETCENSUS: [0-9]*\/[0-9]* passed\).*/\1/p' "$scp" 2>/dev/null | head -1)
# Patch 318 (doc 23 piece A): the marks carry the sheet's identity --
# the one-sheet edit's batch logs "SHEETID single", the two-sheet task's
# "SHEETID multi", and step 3 (one <style> edited twice 150 ms apart,
# the second before the first's batch flushed) "SHEETID stale": the
# first mark's modification counter no longer matches at the flush.
sci=$(pgseg NET-js-sheet-census | grep -a 'LIFE SHEETID ' || true)
sci_single=$(printf '%s\n' "$sci" | grep -c 'SHEETID single' || true)
sci_multi=$(printf '%s\n' "$sci" | grep -c 'SHEETID multi' || true)
sci_stale=$(printf '%s\n' "$sci" | grep -c 'SHEETID stale' || true)
echo "  JS-sheet-census: ${scr:-no summary}; sheet causes single=${scc_one} multi=${scc_multi}; identity single=${sci_single} multi=${sci_multi} stale=${sci_stale}"
# Patch 417: step 3's arming attribute (data-arm, which the sheet names)
# is answered locally now, not by a kind full rebuild that held the first
# edit's batch past the second edit: each edit may get its own batch (two
# "single" identities, counters 3 and 4) instead of one "stale" one.
[ "$scr" = "SHEETCENSUS: 3/3 passed" ] && [ "$scc_one" -ge 1 ] && [ "$scc_multi" -ge 1 ] && \
	[ "$sci_single" -ge 1 ] && [ "$sci_multi" -ge 1 ] && \
	{ [ "$sci_stale" -ge 1 ] || [ "$sci_single" -ge 3 ]; } || o2_bad="$o2_bad js-sheet-census"
# Patch 320 (doc 23 B0): a <style> edit's own precise mark is answered
# with no rebuild while the <style> has no box, so each edit costs only
# the sheet's batch. The page edits four sheets (textContent, CSSOM
# insertRule, a text node's data, and one beside a paragraph edit in the
# same task): all four restyle, the paragraph's new text is painted, at
# least four marks are absorbed, and every full reconvert in the page's
# window is a sheet batch (before 320: 4 local + 4 nonode).
sab=$(pgseg NET-js-style-absorb || true)
sab_abs=$(printf '%s\n' "$sab" | grep -a -c 'LIFE STYLETEXT absorbed' || true)
sab_full=$(printf '%s\n' "$sab" | grep -a -c 'LIFE BATCHCAUSE cause=' || true)
sab_sheet=$(printf '%s\n' "$sab" | grep -a -c 'LIFE BATCHCAUSE cause=nonode' || true)
# patch 447: a sheet batch restyled in place is not a full reconvert; it
# logs SHEETINPLACE (and the sheet census lines) instead
sab_inp=$(printf '%s\n' "$sab" | grep -a -c 'LIFE SHEETINPLACE' || true)
# Patch 320 gate fix: the BOTTOM dump (tall page, 7 s bottom-settle
# window; see the sheet-census note above).
sap=$(ls "$R"/*NET-js-style-absorb-bottom.plot 2>/dev/null | head -1)
sar=$(sed -n 's/.*STR \(STYLEABS: [0-9]*\/[0-9]* passed\).*/\1/p' "$sap" 2>/dev/null | head -1)
sam=$(grep -c 'STR MIXED-AFTER' "$sap" 2>/dev/null || true)
echo "  JS-style-absorb: ${sar:-no summary}; absorbed=${sab_abs} full=${sab_full} (sheet batches ${sab_sheet}), restyled in place ${sab_inp}; paragraph painted=${sam:-0}"
[ "$sar" = "STYLEABS: 4/4 passed" ] && [ "${sam:-0}" -ge 1 ] && [ "$sab_abs" -ge 4 ] && \
	[ $((sab_full + sab_inp)) -ge 1 ] && [ "$sab_full" -eq "$sab_sheet" ] || o2_bad="$o2_bad js-style-absorb"
# Patch 321 (doc 23 B1): the reach census, census only. Every
# single-identified current sheet batch logs "LIFE SHEETREACH bounded
# changed=K anchors=A roots=R walked=N" or "... unbounded reason=<cause>";
# the navigation reset prints "LIFE SHEETREACHCENSUS". Three pages, one
# <style> edit per leg, each leg also asserting its restyle (bottom dump,
# 7000 px spacer as at 320). The per-leg lines must match in order (walked
# is reported, not compared). A page's census line is printed at the NEXT
# page's navigation reset, so it is read from the following page's window;
# no-source=0 there means every first edit found the old sheet's source.
sr_lines() {
	pgseg "$1" | grep -a 'LIFE SHEETREACH \(un\)\{0,1\}bounded' |
		sed 's/.*LIFE SHEETREACH //; s/ walked=[0-9]*//' | paste -sd';' -
}
sr_walked() {
	pgseg "$1" | sed -n 's/.*LIFE SHEETREACH bounded.* walked=\([0-9]*\).*/\1/p' | paste -sd',' -
}
sr_census() {
	awk -v p="$1" '$0 ~ "page [0-9]+/[0-9]+ " p ": navigate" {st=1; next}
		st == 1 && /page [0-9]+\/[0-9]+ [^ ]*: navigate/ {st=2; next}
		st == 2 && /page [0-9]+\/[0-9]+ [^ ]*: navigate/ {exit}
		st == 2 && /LIFE SHEETREACHCENSUS / {sub(/.*LIFE SHEETREACHCENSUS /, ""); print; exit}' \
		"$R/netsurf.log" 2>/dev/null
}
sr_check() {	# page summary-expected lines-expected census-expected
	srp=$(ls "$R"/*"$1"-bottom.plot 2>/dev/null | head -1)
	srs=$(sed -n 's/.*STR \(SHEETSCOPE[-A-Z]*: [0-9]*\/[0-9]* passed\).*/\1/p' "$srp" 2>/dev/null | head -1)
	srl=$(sr_lines "$1"); src=$(sr_census "$1")
	echo "  ${1#NET-}: ${srs:-no summary}; reach: ${srl:-none} (walked $(sr_walked "$1"))"
	echo "    census: ${src:-none}"
	[ "$srs" = "$2" ] && [ "$srl" = "$3" ] && [ "$src" = "$4" ] || o2_bad="$o2_bad ${1#NET-}"
}
sr_check NET-js-sheet-scope "SHEETSCOPE: 5/5 passed" \
	"bounded changed=1 anchors=1 roots=3;bounded changed=1 anchors=1 roots=2;unbounded reason=unanchored;bounded changed=1 anchors=1 roots=1;bounded changed=2 anchors=1 roots=1" \
	"bounded=4 unbounded=1 at-rule=0 counter=0 nesting=0 escape=0 unanchored=1 too-many=0 admission=0 no-source=0"
sr_check NET-js-sheet-scope-unb "SHEETSCOPE-UNB: 5/5 passed" \
	"unbounded reason=at-rule;unbounded reason=counter;unbounded reason=nesting;unbounded reason=at-rule;unbounded reason=unanchored" \
	"bounded=0 unbounded=5 at-rule=2 counter=1 nesting=1 escape=0 unanchored=1 too-many=0 admission=0 no-source=0"
sr_check NET-js-sheet-scope-quirks "SHEETSCOPE-Q: 3/3 passed" \
	"bounded changed=1 anchors=1 roots=1;unbounded reason=admission;unbounded reason=admission" \
	"bounded=1 unbounded=2 at-rule=0 counter=0 nesting=0 escape=0 unanchored=0 too-many=0 admission=2 no-source=0"
# Patch 532: the census runs only where the document asks
# (data-vb-sheet-census on <html>, as the three pages above do): a <style>
# edited on a page that does not ask is not scanned -- no SHEETREACH line.
sr_off=$(sr_lines NET-css-style-edit)
echo "  css-style-edit (no data-vb-sheet-census): reach lines '${sr_off}' (none)"
[ -z "$sr_off" ] || o2_bad="$o2_bad sheet-census-off"
# Patch 322: a DOM walk past a <form> no longer runs the named-control
# search per member read (patch 305 wraps Node / Element members for
# forms; theguardian.com spent ~130 s of CPU in one timer). The page times
# 20 attribute-selector queries (the polyfill's JS walk) over ~2000
# elements with forms and named images -- ~3.7 s before 322, ~0.3 s after,
# bound 1500 ms on the monotonic clock -- and keeps 305's semantics (a
# control named firstChild still shadows; document named access). Bottom
# dump: the summary sits below a 7000 px spacer, as on the 320 pages.
# Patch 323 adds leg 4: the members every node shares are not 305's form
# wrappers (they moved into the form-only Proxy layer). Patch 324 adds leg
# 5: the cached named check follows attach / rename / remove.
fwp=$(ls "$R"/*NET-js-form-walk-cost-bottom.plot 2>/dev/null | head -1)
fwr=$(sed -n 's/.*STR \(FORMWALK: [0-9]*\/[0-9]* passed\).*/\1/p' "$fwp" 2>/dev/null | head -1)
fwt=$(sed -n 's/.*STR 1 attribute query x20 with forms present: \([0-9]*\) ms.*/\1/p' "$fwp" 2>/dev/null | head -1)
echo "  JS-form-walk-cost: ${fwr:-no summary}; 20 queries ${fwt:-?} ms"
[ -n "$fwp" ] && grep -o 'STR [0-9] [^"]*FAIL' "$fwp" | sed 's/^STR /  /'
[ "$fwr" = "FORMWALK: 5/5 passed" ] || o2_bad="$o2_bad js-form-walk-cost"
# Patch 188: step 7 is the span:empty{display:none} + comment-child probe
# (use-after-free repro): the count went 7 -> 8.
# GATE_TIMING_SOFT=1: REFLOW's check 3 is a wall-clock bound (longest
# main-loop gap); on a loaded VM one host hiccup fails it in most runs,
# and this combined check then stops the gate before the sections below
# (frames, window services, interaction pass, downloads, real-site
# layout, web APIs, the Vita-pace run) ever run. With the knob, 2/3 with
# only check 3 failing is accepted, and said so. Off by default.
# soft_pass RESULT EXPECTED "PLOTS" N: RESULT is EXPECTED, or, with
# GATE_TIMING_SOFT=1, one short of it with check N -- a wall-clock "gap"
# bound -- its only failure (said so). The structural counts beside each
# use stay strict.
soft_pass() {
	[ "$1" = "$2" ] && return 0
	[ "${GATE_TIMING_SOFT:-0}" = 1 ] || return 1
	sp_name=${2%%:*}; sp_total=${2#*/}; sp_total=${sp_total%% *}
	[ "$1" = "$sp_name: $((sp_total - 1))/$sp_total passed" ] || return 1
	grep -h -o 'STR [0-9] [^"]*FAIL' $3 2>/dev/null | grep -q "^STR $4 .*gap" || return 1
	grep -h -o 'STR [0-9] [^"]*FAIL' $3 2>/dev/null | grep -v "^STR $4 " | grep -q . && return 1
	echo "  $sp_name: only timing check $4 failed -- accepted, GATE_TIMING_SOFT=1"
	return 0
}
# The three "stall" pages' last row is a median of host wall-clock gaps, taken
# while the forms and Vita's-pace runs of this script (and whatever else the
# host does) share the CPU: 90-99 ms against a bound of 100 on an idle one,
# 119-128 in three runs of 2026-12-22 whose engine time was the same. When
# that row is the only one that fails, the page is measured ONCE more, alone in
# a fresh simulator after those jobs have ended, and must pass whole; the
# bound does not move, so a real slowdown fails twice. So is a page that was
# left before its result (gate 884: they end 6.8 s after their load, with a
# pause of a second before that, and are left after 7), with 15 s to end in.
# (So are DOMSTALL's row 8, and FRAMELOCAL's row 6, "300 links in N ms": 1200 ms by
# the timers' own 4 ms each, 1240-1270 measured, limit 1500.)
# timing_again RESULT NAME PLOTS ROW PAGE-ID PAGE [WORD, default gap]: prints the result to judge
timing_again() {
	ta_x=${VITA_SETTLE_EXTRA_MS:-7000}
	ta_n=${3:+$(grep -h -o 'STR [0-9] [^"]*\(FAIL\|(too slow)\)' $3 2>/dev/null | sort -u)}
	ta_t=${1#*/}; ta_t=${ta_t%% *}
	if [ -z "$1" ]; then
		ta_x=15000
		echo "  $2: left before its result -- measuring once more, alone" >&2
	elif [ "$1" != "$2: $((ta_t - 1))/$ta_t passed" ] 2>/dev/null || \
	   [ "$(printf '%s\n' "$ta_n" | grep -c .)" -ne 1 ] || \
	   ! printf '%s\n' "$ta_n" | grep -q "^STR $4 .*${7:-gap}"; then
		echo "$1"; return 0
	else
		echo "  $2: only timing row $4 failed (${ta_n#STR }) -- measuring once more, alone" >&2
	fi
	alone
	ta_d="$OUT/timing-again"
	rm -rf "$ta_d"; mkdir -p "$ta_d/ux0:data/VitaBrowser"
	cp -r "$OUT/run/app0:" "$ta_d/"
	echo off > "$ta_d/ux0:data/VitaBrowser/netlog.cfg"
	echo "$5 http://127.0.0.1:$HP/$6" > "$ta_d/ux0:data/VitaBrowser/nettest.txt"
	python3 "$ROOT/tools/vita-sim/httpd.py" --dir "$ROOT/testpages/pages" \
		--http "$HP" > "$OUT/httpd-again.log" 2>&1 &
	ta_h=$!
	sleep 1
	( cd "$ta_d" && VITA_SIM_SHARD=0-0 VITA_SIM_AUTOTEST=1 \
		VITA_SETTLE_EXTRA_MS="$ta_x" \
		timeout 900 "$NS/nsvita-sim" > "$ta_d/stdout.log" 2>&1 ) || true
	kill $ta_h 2>/dev/null || true
	ta_p=$(find "$ta_d" -name "*$5*.plot" 2>/dev/null)
	ta_r=$(sed -n "s/.*STR \($2: [0-9]*\/[0-9]* passed\).*/\1/p" $ta_p /dev/null | head -1)
	echo "  $2 again: ${ta_r:-no summary}; $(grep -h -o "STR $4 [^\"]*" $ta_p /dev/null | sort -u | head -1 | sed 's/^STR //')" >&2
	echo "${ta_r:-$1}"
}
clr=$(timing_again "$clr" CLASSSTALL "$csp2" 7 NET-js-class-stall JS-class-stall.html)
bcr=$(timing_again "$bcr" BLOCKCLASS "$bcp" 7 NET-js-block-class-stall JS-block-class-stall.html)
lnr=$(timing_again "$lnr" LISTNEST "$lnp" 7 NET-js-list-nested-stall JS-list-nested-stall.html)
[ -z "$dsr" ] || dsr=$(timing_again "$dsr" DOMSTALL "$dsp" 8 NET-js-dom-stall JS-dom-stall.html)
# The longest local relayout is host wall-clock too. Under
# GATE_TIMING_SOFT=1 a run over the 16 ms bound is measured once more --
# the reflow page alone, in a fresh simulator -- and the bound applies to
# that second measurement (said so). The bound itself never moves: a real
# slowdown fails both runs. (Was: up to 2x accepted outright.)
if [ "${GATE_TIMING_SOFT:-0}" = 1 ] && [ "${rs_max:-99999}" -ge 16000 ] && \
   [ "${rs_local:-0}" -ge 4 ] && [ "${rs_full:-1}" -eq 0 ]; then
	echo "  REFLOW: longest local relayout ${rs_max} us over 16000 -- measuring once more"
	S3="$OUT/reflow-retry"
	rm -rf "$S3"; mkdir -p "$S3/ux0:data/VitaBrowser"
	cp -r "$OUT/run/app0:" "$S3/"
	echo off > "$S3/ux0:data/VitaBrowser/netlog.cfg"
	echo "NET-js-reflow-stall http://127.0.0.1:$HP/JS-reflow-stall.html" \
		> "$S3/ux0:data/VitaBrowser/nettest.txt"
	python3 "$ROOT/tools/vita-sim/httpd.py" --dir "$ROOT/testpages/pages" \
		--http "$HP" > "$OUT/httpd-retry.log" 2>&1 &
	HTTPD=$!
	sleep 1
	( cd "$S3" && VITA_SIM_AUTOTEST=1 \
		VITA_SETTLE_EXTRA_MS="${VITA_SETTLE_EXTRA_MS:-7000}" \
		timeout 900 "$NS/nsvita-sim" > "$S3/stdout.log" 2>&1 ) || true
	kill $HTTPD 2>/dev/null || true
	rsl2=$(awk '/page [0-9]*\/[0-9]* NET-js-reflow-stall: navigate/ {on=1; next}
		on && /page [0-9]*\/[0-9]* [^ ]*: navigate/ {on=0}
		on' "$S3/ux0:data/VitaBrowser/netsurf.log" 2>/dev/null)
	rs_local2=$(printf '%s\n' "$rsl2" | grep -c 'LIFE relayout local: [+-][0-9]* px in' || true)
	rs_full2=$(printf '%s\n' "$rsl2" | grep -c 'LIFE relayout local: full reflow instead' || true)
	rs_max2=$(printf '%s\n' "$rsl2" | sed -n 's/.*LIFE relayout local: [+-][0-9]* px in \([0-9]*\) us.*/\1/p' | sort -n | tail -1)
	echo "  REFLOW retry: ${rs_local2} local relayouts (longest ${rs_max2:-?} us), ${rs_full2} fell back to full"
	if [ "${rs_local2:-0}" -ge 4 ] && [ "${rs_full2:-1}" -eq 0 ] && \
	   [ "${rs_max2:-99999}" -lt 16000 ]; then
		rs_max=$rs_max2
		echo "  REFLOW: second measurement under 16000 -- accepted, GATE_TIMING_SOFT=1"
	fi
fi
rs_ok=no
[ "$rsr" = "REFLOW: 3/3 passed" ] && rs_ok=yes
if [ "$rs_ok" = no ] && [ "${GATE_TIMING_SOFT:-0}" = 1 ] && \
   [ "$rsr" = "REFLOW: 2/3 passed" ] && [ -n "$rsp" ] && \
   grep -o 'STR [^"]*' "$rsp" | sed 's/^STR //' | tr '\n' ' ' | \
	grep -q '3 no stall:.* FAIL' && \
   ! grep -q 'STR [12] [^"]*FAIL' "$rsp"; then
	rs_ok=soft
	echo "  REFLOW: only the timing check (3) failed -- accepted, GATE_TIMING_SOFT=1"
fi
# The page checks collected in o2_bad are one link of the compound chain
# below, whose fail label names only its last group -- so a TIMERNEST miss
# read "event order / inline-grid / group opacity" (gate-320, gate382).
# Fail on them first, by name.
[ -z "$o2_bad" ] || fail "page checks:$o2_bad"

soft_pass "$dsr" "DOMSTALL: 8/8 passed" "$dsp" 8 && [ "${ds_local:-0}" -ge 3 ] && \
[ "${ds_blocks:-0}" -ge 3 ] && \
[ "$ptr" = "PARSETAIL: 2/2 passed" ] && \
[ "$csr" = "CSSOM: 8/8 passed" ] && \
[ "$c190r" = "CSSOM190: 2/2 passed" ] && \
[ "$a191r" = "ABSPOS191: 2/2 passed" ] && \
[ "$c201r" = "CAPTION201: 8/8 passed" ] && \
[ "$i202r" = "INLINERECT: 6/6 passed" ] && \
[ "$h203r" = "HIDDEN203: 9/9 passed" ] && \
[ "$f204r" = "FLOWROOT204: 4/4 passed" ] && \
[ "$g206r" = "GRIDFILL206: 8/8 passed" ] && \
[ "$v207r" = "VUNITS207: 4/4 passed" ] && \
[ "$l208r" = "CLAMP208: 4/4 passed" ] && \
[ "$c210r" = "CHUNIT210: 2/2 passed" ] && \
[ "$n211r" = "NEST211: 6/6 passed" ] && \
[ "$a212r" = "ALPHA212: 4/4 passed" ] && \
[ "$m213r" = "MQFEAT213: 4/4 passed" ] && \
[ "$m676r" = "IFRAMEMEDIA676: 8/8 passed" ] && [ "$m676ecount" = "1" ] && [ "$m676wide" = "0" ] && [ "$m676gaveup" = "0" ] && [ "$m676dr" = "IFRAMEMEDIAD676: 2/2 passed" ] && [ "$m676dcount" = "1" ] && [ "$m676dgaveup" = "0" ] && \
[ "$l214r" = "LINEH214: 3/3 passed" ] && \
[ "$s215r" = "SUBTLE215: 5/5 passed" ] && \
[ "$u216r" = "SUPABS216: 3/3 passed" ] && \
[ "$v217r" = "SVGSIZE217: 5/5 passed" ] && \
[ "$p218r" = "PROGRESS218: 5/5 passed" ] && \
[ "$e219r" = "EMBED219: 4/4 passed" ] && \
[ "$s220r" = "SPACING220: 3/3 passed" ] && \
[ "$c326r" = "CALCNEST326: 11/11 passed" ] && \
[ "$n328r" = "NOTLIST328: 10/10 passed" ] && \
[ "$v329r" = "VARORDER329: 9/9 passed" ] && \
[ "$f330r" = "FSCALC330: 3/3 passed" ] && \
[ "$f331r" = "FLEXAUTOMIN331: 5/5 passed" ] && \
[ "$b333r" = "FLEXBLOCKIFY333: 6/6 passed" ] && \
[ "$c334r" = "FLEXCONTRIB334: 5/5 passed" ] && \
[ "$g336r" = "GRIDNAMES336: 4/4 passed" ] && \
[ "$g337r" = "GRIDFR337: 5/5 passed" ] && \
[ "$c339r" = "CALCNEG339: 5/5 passed" ] && \
[ "$x340r" = "GRIDXSHEET340: 4/4 passed" ] && \
[ "$n341r" = "GRIDNEST341: 4/4 passed" ] && \
[ "$m345r" = "FLEXMINW345: 3/3 passed" ] && \
[ "$u347r" = "GRIDUNI347: 9/9 passed" ] && \
[ "$i348r" = "GRIDINL348: 8/8 passed" ] && \
[ "$o349r" = "GRIDOFS349: 7/7 passed" ] && \
[ "$s351r" = "STYLESET351: 6/6 passed" ] && \
[ "$e353r" = "EMPTYTXT353: 7/7 passed" ] && \
[ "${o335all:-0}" -eq 12 ] && [ "${o335op2:-0}" -eq 8 ] && \
[ "$i332px" = "0,0,0 255,255,255 " ] && \
[ "${fa572bad:-1}" = "0" ] && \
[ "$v343px" = "255,0,0 238,238,238 255,0,0 255,0,0 238,238,238 " ] && \
[ "$q344px" = "255,0,0 238,238,238 255,0,0 " ] && \
[ "$b352px" = "153,153,153 255,255,255 153,153,153 255,255,255 255,255,255 " ] && \
[ "$a354px" = "255,0,0 255,0,0 255,255,255 " ] && \
[ "$w355px" = "255,0,0 0,0,255 " ] && \
[ "$f356px" = "255,0,0 0,0,255 255,128,0 0,170,0 255,255,255 0,0,255 " ] && \
[ "$c357px" = "255,136,0 0,170,0 255,255,255 255,136,0 255,0,255 0,170,0 255,0,255 " ] && \
[ "$s358px" = "255,0,0 255,255,255 0,170,0 0,0,255 255,255,255 " ] && \
[ "$a359px" = "0,0,0 255,255,255 127,127,127 127,127,127 127,127,127 127,127,127 127,127,127 127,127,127 " ] && \
[ "$f360px" = "0,0,255 0,170,0 0,170,0 255,0,0 0,170,0 " ] && \
[ "$s361px" = "0,170,0 255,255,255 0,170,0 " ] && \
[ "$r363px" = "255,255,255 0,170,0 255,255,255 0,170,0 255,255,255 0,0,255 0,170,0 255,255,255 0,170,0 255,255,255 0,170,0 255,255,255 127,127,255 " ] && \
[ "$r346px" = "255,0,0 238,238,238 255,0,0 " ] && [ "${r346n:-0}" -ge 1 ] && [ "${r346o:-0}" -eq 0 ] && \
[ "$i221r" = "IBSPACE221: 5/5 passed" ] && \
[ "$f222r" = "FIELDSET222: 5/5 passed" ] && \
[ "$r223r" = "RANGECOL223: 4/4 passed" ] && \
[ "$ncr" = "NANCONST: 4/4 passed" ] && \
[ "$c224r" = "CHECKBOX224: 4/4 passed" ] && \
[ "$m225r" = "CTLMARGIN225: 3/3 passed" ] && \
[ "$i226r" = "IBFONT226: 4/4 passed" ] && \
[ "$f227r" = "FRACSP227: 4/4 passed" ] && \
[ "$l228r" = "LEGEND228: 4/4 passed" ] && [ -z "$o2_bad" ] && \
[ "$itr" = "INNERTEXT: 9/9 passed" ] && \
[ "$szr" = "SANITIZE: 7/7 passed" ] && \
soft_pass "$clr" "CLASSSTALL: 7/7 passed" "$csp2" 7 && [ "${cll:-0}" -ge 5 ] && \
soft_pass "$bcr" "BLOCKCLASS: 7/7 passed" "$bcp" 7 && [ "${bcl:-0}" -ge 6 ] && \
[ "$bsr" = "BLOCKSIB: 3/3 passed" ] && [ "${bsd:-0}" -ge 3 ] && \
soft_pass "$lnr" "LISTNEST: 7/7 passed" "$lnp" 7 && [ "${lnl:-0}" -ge 6 ] && \
[ "$lsr" = "LISTSTRUCT: 6/6 passed" ] && [ "${lsd:-0}" -ge 4 ] && [ "${lsm:-0}" -ge 1 ] && \
[ "$sbr" = "SIBINS: 4/4 passed" ] && [ "${sbd:-0}" -ge 2 ] && \
[ "$h9r" = "HAS193: 6/6 passed" ] && \
[ "$smr" = "STRMAX194: 4/4 passed" ] && \
[ "$f95r" = "FLEX195: 4/4 passed" ] && \
[ "$a96r" = "APPEAR196: 22/22 passed" ] && \
[ "$slr" = "SELECTORS: 89/89 passed" ] && \
[ "$abr" = "ACCTBAR: 5/5 passed" ] && \
[ "$appr" = "APPEAR: 6/6 passed" ] && \
[ "$cdr" = "CHARDATA: 5/5 passed" ] && \
[ "$fhr" = "FLEXHDR: 6/6 passed" ] && \
[ "$rs_ok" != no ] && [ "${rs_local:-0}" -ge 4 ] && \
[ "${rs_full:-1}" -eq 0 ] && [ "${rs_max:-99999}" -lt 16000 ] && \
[ "$lzr" = "LAZYIMG: 4/4 passed" ] && \
[ "$ifr" = "IFACES: 9/9 passed" ] && \
[ "$eor" = "EVORDER: 5/5 passed" ] && [ "$ctr" = "CAPTGT: 7/7 passed" ] && [ "$epr" = "EVPHASE: 9/9 passed" ] && [ "$igr" = "INLINEGRID: 4/4 passed" ] && \
	[ "${op_shown:-0}" -ge 1 ] && [ "${op_half:-0}" -ge 1 ] && [ "${op_hidden:-1}" -eq 0 ] && \
	[ "${op_ldbox:-0}" -ge 1 ] && [ "${op_half_op2:-0}" -eq 1 ] && \
	[ "${op_outer_op3:-0}" -eq 1 ] && [ "${op_nested_op1:-0}" -eq 1 ] && \
	[ "${op_shown_opaque:-1}" -eq 0 ] && \
	[ "${op_brect_h:-0}" -eq 2 ] && [ "${op_brect_s:-0}" -eq 2 ] && \
	[ "${op_brect_ctl:-0}" -eq 2 ] && \
	[ "${op_bdbl_op2:-0}" -eq 8 ] && [ "${op_bdbl_all:-0}" -eq 16 ] && \
	[ "${op_bdash_op2:-0}" -eq 4 ] && [ "${op_bdash_all:-0}" -eq 8 ] && \
	[ "${op_balpha_op2:-0}" -eq 2 ] && [ "${op_balpha_op1:-0}" -eq 2 ] && \
	[ "${op_bg1:-0}" -eq 1 ] && [ "${op_bgrep_op2:-0}" -eq 1 ] && [ "${op_bgrep_ctl:-0}" -eq 1 ] && \
	[ "${op_disc_op2:-1}" -eq 0 ] && [ "${op_disc_all:-1}" -eq 0 ] && \
	[ "${op_arc_op2:-1}" -eq 0 ] && [ "${op_arc_all:-1}" -eq 0 ] && \
	[ "${op_cbrect_op2:-1}" -eq 0 ] && [ "${op_cbrect_ctl:-1}" -eq 0 ] && \
	[ "${op_cbline_op2:-1}" -eq 0 ] && [ "${op_cbline_all:-1}" -eq 0 ] && \
	[ "${op_path_op2:-0}" -eq 6 ] && [ "${op_path_all:-0}" -eq 12 ] && \
	[ "$op_px" = "127,127,255 255,127,127 255,127,127 255,0,0 " ] || fail "event order / inline-grid / group opacity"

# Script-made frames (Patch 143) and timer chains (Patch 141): a same-
# origin or blank frame a script makes fires load and has a same-realm
# contentWindow with eval (Google's BotGuard runs in one); a cross-origin
# one gets no made-up window (patch 267: it is fetched, and fires load when
# the fetch ends, failed or not, as in Chromium); 300 chained
# setTimeout(fn, 1) finish quickly.
echo "== script-made frames + timer chains (JS-frame-local) =="
fl=$(ls "$R"/*NET-js-frame-local.plot 2>/dev/null | head -1)
flr=$(sed -n 's/.*STR \(FRAMELOCAL: [0-9]*\/[0-9]* passed\).*/\1/p' "$fl" 2>/dev/null | head -1)
echo "  JS-frame-local: ${flr:-no summary line (script did not run?)}"
[ -z "$flr" ] || flr=$(timing_again "$flr" FRAMELOCAL "$fl" 6 NET-js-frame-local JS-frame-local.html 'timer chain')
[ -n "$fl" ] && grep -o 'STR [0-9]* [^:]*: waiting.*' "$fl" | sed 's/^STR /  /'
[ "$flr" = "FRAMELOCAL: 6/6 passed" ] || fail "script-made frames / timer chains"

# The bridge's window services (MACSURF_WINDOW_SERVICES, vita/js_platform.c):
# JS-window navigates itself three times (relative location.href,
# location.replace, history.back) carrying its state in localStorage, then
# checks scrolling, the viewport, title and dialogs. It only reaches its
# summary if all of that works, in every one of the autotest's passes.
echo "== window services (JS-window) =="
jsw=$(sed -n 's/.*STR \(JS window: [0-9]*\/[0-9]* passed\).*/\1/p' "$R/18-JS-window.plot" | head -1)
echo "  18-JS-window: ${jsw:-no summary line}"
grep -o 'STR [0-9]* [^:]*: \(waiting\|FAIL\).*' "$R/18-JS-window.plot" | sed 's/^STR /  /'
grep -E 'js nav: ' "$R/log.txt" | head -4 | sed 's/^\[[^]]*\] /  /'
ls "$R/LocalStorage/" 2>/dev/null | sed 's/^/  storage file: /'
[ "$jsw" = "JS window: 11/11 passed" ] && \
	[ "$(grep -c 'JS-window row 7 passed' "$R/netsurf.log")" -ge 4 ] && \
	ls "$R"/LocalStorage/l_*.json > /dev/null || fail "JS-window"

# Name lookup off the main thread (vita/resolve.c, curl_resolve.h). Hardware
# run 11: with a DNS server that never answered, curl's blocking lookup froze
# the whole browser for 30 s per page. localhost goes through the worker and
# CURLOPT_RESOLVE and must plot as the file does; a *.sim-hang name takes the
# Vita's worst case (2 s x 2) and fails -- meanwhile the main loop must keep
# running (its once-a-second load status lines), and the page must end.
echo "== name lookup off the main thread =="
dbad=0
if [ -f "$R/24-NET-dns-name.plot" ] && body "$R/24-NET-dns-name.plot" | cmp -s - "$OUT/l1.body"; then
	echo "  24-NET-dns-name: plots as 01-L1-layout-basics"
else
	echo "  24-NET-dns-name: DIFFERS (or missing)"; dbad=$((dbad + 1))
fi
grep -E 'dns: (localhost|dead\.sim-hang)' "$R/log.txt" | sed 's/^\[[^]]*\] /  /'
nstat=$(grep -c 'load status NET-dns-hang' "$R/log.txt")
echo "  main loop ran through the hanging lookup: $nstat status lines"
grep -E 'page NET-dns-hang (settled|did not settle)' "$R/log.txt" | sed 's/^\[[^]]*\] /  /' | cut -c1-120
grep -q 'dns: localhost -> 127.0.0.1' "$R/log.txt" || dbad=$((dbad + 1))
grep -q 'dns: dead\.sim-hang -> FAILED' "$R/log.txt" || dbad=$((dbad + 1))
[ "$nstat" -ge 3 ] || dbad=$((dbad + 1))
grep -q 'page NET-dns-hang settled' "$R/log.txt" || dbad=$((dbad + 1))
[ "$dbad" -eq 0 ] || fail "name lookup"

# Patch 283: forms submitted by the engine's own form path -- tapped, as
# without script (multipart, url-encoded, a windows-1252 page, a file
# upload), and by script with each kind of submitter. One session taps
# each Send button (the upload's file comes from VITA_SIM_UPLOAD: the Vita
# has no file chooser, the simulator's file_gadget_open takes it); the
# gate server's /form-check answers "FORMCHECK <case> ok <digest>" for a
# well-formed body, the digest every entry byte for byte (not the
# boundary). Each must be Chromium's for the same form (tools/vita-sim/
# httpd.py; Chromium given the same file, 2026-10-13). Before 283:
# multipart lines LF, names' line breaks %0A, _charset_ its own value, no
# dirname entry, a disabled fieldset's control sent, a form="" control
# missing, the first submit button sent with no submitter, an image
# submitter abandoning the submission, windows-1252 "?" for the euro and
# for what it lacks, an unknown file type sent as text/plain. Patch 287
# ("values"): what a script set -- a textarea's value, a select's value,
# an option selected -- is what is sent; a drop-down with two options
# marked sends the last (it sent both).
echo "== scriptless form submissions =="
if [ "${GATE_SERIAL:-0}" = 1 ]; then bg_forms; else wait $FORMS_JOB || true; fi
# Unit 937: the pages of the seeded slow server (bg_slow937 above)
if [ "${GATE_SERIAL:-0}" = 1 ]; then bg_slow937; else wait $SLOW937_JOB || true; fi
n937=0; w937=0
for s9 in $SEEDS937; do
	w937=$((w937 + 1)); D9="$OUT/slow937/s$s9"
	t9=$(grep -ao 'gw title: L9 .*' "$D9/ux0:data/VitaBrowser/log.txt" 2>/dev/null | tail -1)
	case "$(cat "$D9/rc" 2>/dev/null) $t9" in
	"0 gw title: L9 ok"*) n937=$((n937 + 1));;
	*) echo "  slow937: seed $s9: rc $(cat "$D9/rc" 2>/dev/null) ${t9:-no result}";;
	esac
done
echo "  slow937: $n937 of $w937 slow pages keep their texts and their layout"
[ "$n937" = "$w937" ] || fail "pages of the seeded slow server (unit 937)"
FS="$OUT/forms"; FU="$FS/q\"uote é.dat"
frc=$(cat "$FS/rc" 2>/dev/null || echo 99)
bind_note "$FS"
fgot=$(sed -n 's/.*gw title: \(FORMCHECK .*\)/\1/p' "$FS/ux0:data/VitaBrowser/log.txt" 2>/dev/null | uniq)
fbad=
for w in "multipart ok fcd2da030618" "urlencoded ok 7e9ed1917f53" \
	 "w1252 ok 01804f0f31bf" "upload ok a866dd8b3405" \
	 "img ok f147644a4326" "imgnoname ok 9663aca848e0" \
	 "nosub ok 22de21b23e38" "submit ok 22de21b23e38" \
	 "button ok 0ded7fa40b3c" "values ok 6c222d589e0b"; do
	set -- $w
	g=$(printf '%s\n' "$fgot" | grep "^FORMCHECK $1 " | tail -1)
	echo "  $1: ${g:-no submission} (Chromium: FORMCHECK $w)"
	[ "$g" = "FORMCHECK $w" ] || fbad="$fbad $1"
done
ftap=$(sed -n 's/.*gw title: \(FORMTARGET tap .*\)/\1/p' "$FS/ux0:data/VitaBrowser/log.txt" 2>/dev/null | tail -1)
echo "  target: ${ftap:-no tapped submission arrived} (Chromium: FORMTARGET tap tapped,link)"
[ "$ftap" = "FORMTARGET tap tapped,link" ] || fbad="$fbad target"
# Unit 640: a tap on a pinned sticky box reaches what is painted there,
# and a form-less <button> inside a link follows the link (Chromium's
# order of arrivals; 639: every tap went to the content under the bars)
fstk=$(sed -n 's/.*gw title: \(STICKYTAP .*\)/\1/p' "$FS/ux0:data/VitaBrowser/log.txt" 2>/dev/null | tail -1)
echo "  sticky taps: ${fstk:-no result} (Chromium: STICKYTAP menu,input,div,nested,accept)"
[ "$fstk" = "STICKYTAP menu,input,div,nested,accept" ] || fbad="$fbad sticky-tap"
# Unit 641: form owner by form="id" (over the ancestor; none when no
# <form> has the id); a submit button with no owner is a plain button,
# with no "can not be submitted" / "can not be activated" warning
fown=$(sed -n 's/.*gw title: \(FORMOWNER .*\)/\1/p' "$FS/ux0:data/VitaBrowser/log.txt" 2>/dev/null | tail -1)
echo "  form owner taps: ${fown:-no result} (Chromium: FORMOWNER nope-click,plain,owner)"
[ "$fown" = "FORMOWNER nope-click,plain,owner" ] || fbad="$fbad form-owner"
# Unit 663: clientY is viewport-relative (pageY - clientY == scrollY),
# pageX/Y stay document coordinates, offset is from the padding edge
fec=$(sed -n 's/.*gw title: \(EVCOORDS .*\)/\1/p' "$FS/ux0:data/VitaBrowser/log.txt" 2>/dev/null | tail -1)
echo "  event coordinates: ${fec:-no result} (want EVCOORDS ok client=250,240 page=250,640 offset=40,30)"
[ "$fec" = "EVCOORDS ok client=250,240 page=250,640 offset=40,30" ] || fbad="$fbad event-coords"
# Unit 664: hit testing follows paint order (CSS 2.1 Appendix E):
# positioned z-index:auto above in-flow blocks, negative z-index
# below them, document order among equals, z-index:1 above auto
fhit=$(sed -n 's/.*gw title: \(HITORDER .*\)/\1/p' "$FS/ux0:data/VitaBrowser/log.txt" 2>/dev/null | tail -1)
echo "  hit-test paint order: ${fhit:-no result} (Chromium: HITORDER ok a b c d e)"
[ "$fhit" = "HITORDER ok a b c d e" ] || fbad="$fbad hit-order"
# Unit 833: each listener on the way through a shadow tree gets the same event,
# with the target its own tree may see
ftap=$(sed -n 's/.*gw title: \(TAPS833 .*\)/\1/p' "$FS/ux0:data/VitaBrowser/log.txt" 2>/dev/null | tail -1)
echo "  taps in shadow trees: ${ftap:-no result} (Chromium: TAPS833 4 of 4)"
[ "$ftap" = "TAPS833 4 of 4" ] || fbad="$fbad shadow-taps"
# Unit 835: what opens and closes popovers and dialogs by taps, and who has focus
dtap=$(sed -n 's/.*gw title: \(TAPS835 .* of .*\)/\1/p' "$FS/ux0:data/VitaBrowser/log.txt" 2>/dev/null | tail -1)
echo "  taps on dialogs and popovers: ${dtap:-no result} (Chromium: TAPS835 25 of 25)"
[ "$dtap" = "TAPS835 25 of 25" ] || fbad="$fbad dialog-taps"
g932=$(sed -n 's/.*gw title: \(L932G: .*\)/\1/p' "$FS/ux0:data/VitaBrowser/log.txt" 2>/dev/null | tail -1)
echo "  a form a hidden and then removed field was in: ${g932:-no result} (Chromium: L932G: sent a)"
[ "$g932" = "L932G: sent a" ] || fbad="$fbad gone-field"
fwarn=$(grep -c 'gw status: Warning: \(form\|button\) can not be' "$FS/ux0:data/VitaBrowser/log.txt" 2>/dev/null || true)
echo "  form / button warnings in the tap run: ${fwarn:-0} (want 0)"
[ "${fwarn:-0}" -eq 0 ] || fbad="$fbad form-warning"
# Unit 642: every key lands, and the rebuild inside the key does not
# crash (641: SIGSEGV at the first key)
ftr=$(sed -n 's/.*gw title: \(TYPEREBUILD \[.*\)/\1/p' "$FS/ux0:data/VitaBrowser/log.txt" 2>/dev/null | tail -1)
echo "  typing into a field its input handler rebuilds: ${ftr:-no result} (Chromium: TYPEREBUILD [hello world] 11)"
[ "$ftr" = "TYPEREBUILD [hello world] 11" ] || fbad="$fbad type-rebuild"
# Unit 700: typing takes the placeholder away, emptying brings it back
fph7=
for s in typed:100,45 emptied:100,45 emptied:760,295 atyped:100,292 atyped:100,312 aemptied:100,292 aemptied:100,312; do
	[ -f "$FS/ph700-${s%%:*}.png" ] || continue
	fph7="$fph7$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$FS/ph700-${s%%:*}.png" "${s#*:}" | awk '{printf "%s ", $2}')"
done
fph7k=$(grep -o '\[js\] PH700T \(def\|area\) \[[^]]*\]' "$FS/ux0:data/VitaBrowser/netsurf.log" 2>/dev/null | sed 's/.*PH700T //' | tr -d '\n')
echo "  placeholder while typing: ${fph7:-no result}(255 117 117 255 255 117 117) keys: ${fph7k:-none}"
[ "$fph7" = "255 117 117 255 255 117 117 " ] || fbad="$fbad placeholder-typing"
[ "$fph7k" = "def [a]def [ab]def [a]def []area [a]area [ab]area [a]area []" ] || fbad="$fbad placeholder-keys"
# Unit 703: focus state, value events and reset (Chromium's counts)
f703ok=1
for want in "FO703: 26/26 passed" "FT703: 9/9 passed" "VA703: 14/14 passed" "TY703: 6/6 passed" "RE703: 20/20 passed"; do
	grep -qF "$want" "$FS/ux0:data/VitaBrowser/netsurf.log" 2>/dev/null || { echo "  FORM-703: missing $want"; f703ok=0; }
done
echo "  FORM-703 focus/value/type/reset: ${f703ok:-0} (FO703 26/26, FT703 9/9, VA703 14/14, TY703 6/6, RE703 20/20)"
[ "$f703ok" = 1 ] || fbad="$fbad form-703"
f703m=$(sed -n 's/.*gw title: \(MO703: [0-9]*\/[0-9]* passed\).*/\1/p' "$FS/ux0:data/VitaBrowser/log.txt" 2>/dev/null | tail -1)
echo "  FORM-703-more: ${f703m:-no result} (Chromium: MO703: 15/15 passed)"
[ "$f703m" = "MO703: 15/15 passed" ] || fbad="$fbad form-703-more"
f703r=$(sed -n 's/.*gw title: \(RC703: [0-9]*\/[0-9]* passed\).*/\1/p' "$FS/ux0:data/VitaBrowser/log.txt" 2>/dev/null | tail -1)
echo "  FORM-703-reach: ${f703r:-no result} (Chromium: RC703: 6/6 passed)"
[ "$f703r" = "RC703: 6/6 passed" ] || fbad="$fbad form-703-reach"
f971t=$(sed -n 's/.*gw title: \(L971T: [0-9]*\/[0-9]*\).*/\1/p' "$FS/ux0:data/VitaBrowser/log.txt" 2>/dev/null | tail -1)
echo "  JS-971-defattr-tap: ${f971t:-no result} (L971T: 2/2)"
[ "$f971t" = "L971T: 2/2" ] || fbad="$fbad form-971-tap"
f965t=$(sed -n 's/.*gw title: \(L965T: [0-9]*\/[0-9]*\).*/\1/p' "$FS/ux0:data/VitaBrowser/log.txt" 2>/dev/null | tail -1)
echo "  JS-965-formstate-tap: ${f965t:-no result} (L965T: 2/2)"
[ "$f965t" = "L965T: 2/2" ] || fbad="$fbad form-965-tap"
# Unit 643: init during load gets 30 s; a settled page keeps 8 s
# (Chromium has no deadline: early=done late=done)
flb=$(sed -n 's/.*gw title: \(LOADBUDGET early=.*\)/\1/p' "$FS/ux0:data/VitaBrowser/log.txt" 2>/dev/null | tail -1)
echo "  JS budget while loading / settled: ${flb:-no result} (want LOADBUDGET early=done late=aborted)"
[ "$flb" = "LOADBUDGET early=done late=aborted" ] || fbad="$fbad load-budget"
# Unit 644: the phase line of JS-load-budget's load charges its 12 s
# parse-time burn to js, not to the parser running the script
fph=$(grep 'phases load: .*JS-load-budget.html' "$FS/ux0:data/VitaBrowser/log.txt" 2>/dev/null | tail -1)
fphj=$(printf '%s\n' "$fph" | sed -n 's/.* = js \([0-9]*\),.*/\1/p')
fphp=$(printf '%s\n' "$fph" | sed -n 's/.*, parse \([0-9]*\),.*/\1/p')
echo "  phases of JS-load-budget's load: js ${fphj:-?} ms (11000 or more), parse ${fphp:-?} ms (under 1000)"
[ "${fphj:-0}" -ge 11000 ] && [ "${fphp:-99999}" -lt 1000 ] || fbad="$fbad phases"
# Unit 646: a fragment set from script (Chromium's answer)
flh=$(sed -n 's/.*gw title: \(LOCHASH .*\)/\1/p' "$FS/ux0:data/VitaBrowser/log.txt" 2>/dev/null | tail -1)
echo "  location.hash set from script: ${flh:-no result} (Chromium: LOCHASH set,read:#searching,hc:#searching,scrolled alive=yes)"
[ "$flh" = "LOCHASH set,read:#searching,hc:#searching,scrolled alive=yes" ] || fbad="$fbad location-hash"
# Unit 647: GETDIMS answered inside a walk (Chromium's answer)
fvp=$(sed -n 's/.*gw title: \(VPMEDIA .*\)/\1/p' "$FS/ux0:data/VitaBrowser/log.txt" 2>/dev/null | tail -1)
echo "  viewport for media queries: ${fvp:-no result} (Chromium: VPMEDIA vh=inner frame=2)"
[ "$fvp" = "VPMEDIA vh=inner frame=2" ] || fbad="$fbad viewport-media"
# Unit 648: text set in the page's @font-face faces (Chromium's widths),
# and the subset no text on the page uses never fetched
fwf=$(sed -n 's/.*gw title: \(WEBFONT .*\)/\1/p' "$FS/ux0:data/VitaBrowser/log.txt" 2>/dev/null | tail -1)
fwc=$(grep -c 'Retrieve [^ ]*JS-webfont-cyr' "$FS/ux0:data/VitaBrowser/netsurf.log" 2>/dev/null || true)
echo "  web fonts: ${fwf:-no result}, unused subset fetched ${fwc:-?}x (Chromium: WEBFONT wide=yes icon=yes, 0x)"
[ "$fwf" = "WEBFONT wide=yes icon=yes" ] && [ "${fwc:-1}" = 0 ] || fbad="$fbad webfont"
# Unit 649: WOFF2 read, and the weight axis applied (Chromium's widths)
fw2=$(sed -n 's/.*gw title: \(WEBFONT2 .*\)/\1/p' "$FS/ux0:data/VitaBrowser/log.txt" 2>/dev/null | tail -1)
echo "  WOFF2 + variable weight: ${fw2:-no result} (Chromium: WEBFONT2 w400=yes w700=yes)"
[ "$fw2" = "WEBFONT2 w400=yes w700=yes" ] || fbad="$fbad webfont-woff2"
# Patch 671: Inter at 40px draws at opsz 32 (clamped), not the 14 default --
# 626px here, 619 in Chromium, 698 at opsz 14, 718 in DejaVu
fwv=$(sed -n 's/.*gw title: \(WEBFONTVAR .*\)/\1/p' "$FS/ux0:data/VitaBrowser/log.txt" 2>/dev/null | tail -1)
echo "  webfont opsz: ${fwv:-no result} (Chromium: WEBFONTVAR 3/3 passed)"
[ "$fwv" = "WEBFONTVAR 3/3 passed" ] || fbad="$fbad webfont-var"
[ "$frc" -eq 0 ] && [ -z "$fbad" ] || fail "form submissions:$fbad (exit $frc)"

# The controls, scripted (vita/interact.c, after pass N): taps, the
# pointer, back / forward, drag scrolling, zoom, blocked hosts, a form
# filled in, a typed URL, a URL pushed to the LAN listener, the cookie jar,
# home. Every step is checked by the frontend itself.
echo "== interaction pass (browsing controls) =="
grep -E 'interact: [0-9]+ .*: (PASS|FAIL)' "$R/log.txt" | sed 's/^\[[^]]*\] /  /' | cut -c1-140
isum=$(sed -n 's/.*interact: \([0-9]*\/[0-9]*\) passed.*/\1/p' "$R/log.txt" | tail -1)
echo "  interaction: ${isum:-no summary} passed"
iblk=$(sed -n 's/.*STR \(IN block: [0-9]*\/[0-9]* passed\).*/\1/p' "$R/IN-block.plot" 2>/dev/null | head -1)
echo "  IN-block dump: ${iblk:-missing}"
grep -h 'font: .* batched draws' "$R/log.txt" | tail -1 | sed 's/^\[[^]]*\] /  /'
grep -c '<a href="https://' "$R/home.html" | sed 's/^/  home page bookmarks: /'
# A download (vita/download.c): the tap saves to ux0:data/VitaBrowser/
# downloads/ (ux0:download/ is out of a safe eboot's reach; see above), and
# the saved file must be byte-for-byte the bundled target -- not truncated,
# not renamed to " (2)", not the page itself.
echo "== downloads (ux0:data/VitaBrowser/downloads/, ux0:download/ refused) =="
DLSAVED="$OUT/run/ux0:data/VitaBrowser/downloads/vita-test.bin"
echo "  saved: $DLSAVED ($(stat -c %s "$DLSAVED" 2>/dev/null || echo missing) bytes, target 1024)"
if [ -f "$DLSAVED" ] && cmp -s "$DLSAVED" "$ROOT/testpages/pages/IN-download-target.bin"; then
	echo "  vita-test.bin: byte-identical to the bundled target"
else
	echo "  vita-test.bin: DIFFERS from the target (or missing)"; fail "downloads"
fi
grep -E 'download: (saved|FAILED)' "$R/log.txt" | sed 's/^\[[^]]*\] /  /' | cut -c1-120
grep -q 'download: cannot make ux0:download' "$R/log.txt" || fail "downloads: ux0:download was not refused first"
[ -n "$isum" ] && [ "${isum%/*}" = "${isum#*/}" ] && \
	[ "$iblk" = "IN block: 2/2 passed" ] && [ -f "$R/IN-zoom125.plot" ] && \
	[ -f "$R/IN-form-sent.plot" ] && \
	grep -q 'a submit whose click rebuilds the page: PASS' "$R/log.txt" && \
	[ "$(grep -c '<a href="https://' "$R/home.html")" -ge 5 ] || fail "interaction pass"

# Layout found on real sites (docs/phase-0/11), as regression pages among
# pass N's: body's overflow goes to the viewport (patch 56: the page must be
# far taller than the screen), and a space leading an inline's text keeps
# its width (patch 57: each word lands where its space-outside twin does).
echo "== real-site layout regressions =="
ext=$(sed -n 's/.*page CSS-ovf settled: .*extent 960x\([0-9]*\).*/\1/p' "$R/log.txt" | head -1)
echo "  CSS-ovf: page height ${ext:-?} (the screen is 544)"
sp=$(ls "$R"/*-CSS-space.plot 2>/dev/null | head -1)
xpos() { sed -n "s/^PLOT TEXT X \([0-9]*\) Y [0-9]* STR $1\$/\1/p" "$sp" | head -1; }
b1=$(xpos BRAVO1); b2=$(xpos BRAVO2); c1=$(xpos CHARLIE1); c2=$(xpos CHARLIE2)
echo "  CSS-space: BRAVO at x $b1 / $b2, CHARLIE at x $c1 / $c2"
# SVG (libsvgtiny + libdom's expat binding): the logo and the CSS icon draw
# as paths, and the logo's alt text -- drawn only if the image is refused --
# never appears.
sv=$(ls "$R"/*-IMG-svg.plot 2>/dev/null | head -1)
npath=$(grep -c '^PLOT PATH' "$sv" 2>/dev/null || true)
# Neither SVG page sets opacity, so no path may carry an OPAQUE token: a
# token here is a skipped or faded draw. Patch 315 let svg.c's
# uninitialised path style through, and gate 318 traced IMG-svg's paths
# OPAQUE 0 (not drawn) while the count above still read 5 (fixed in 319).
npath_op=$(grep -c '^PLOT PATH .* OPAQUE' "$sv" 2>/dev/null || true)
echo "  IMG-svg: ${npath:-0} paths drawn, ${npath_op:-?} with an OPAQUE token (0)$(grep -q LOGO-NOT-DRAWN "$sv" 2>/dev/null && echo ', ALT TEXT SHOWN')"
# mask-image icons (patch 60): the four masked spans draw their SVG icon,
# not a 24x24 block; only the unmasked one (mask-image: none) does. Unit 727
# added `/ size` to the background shorthand, so the -webkit-mask shorthand
# span draws its icon too (2 blocks before 727).
mk=$(ls "$R"/*-CSS-mask.plot 2>/dev/null | head -1)
# PLOT RECT X0 x0 Y0 y0 X1 x1 Y1 y1
nblk=$(awk '/^PLOT RECT/ { if ($8 - $4 == 24 && $10 - $6 == 24) n++ } END { print n + 0 }' "$mk" 2>/dev/null)
mpath_op=$(grep -c '^PLOT PATH .* OPAQUE' "$mk" 2>/dev/null || true)
echo "  CSS-mask: $nblk solid 24x24 blocks (1 expected: the unmasked span), ${mpath_op:-?} icon paths with an OPAQUE token (0)"
[ "$nblk" = 1 ] && [ "${mpath_op:-1}" = 0 ] || fail "mask-image icons"
# background-size percentages (patches 89, 90): each of the five 300x200 boxes
# with the 100x50 image draws its background at the sized tile; the
# no-repeat boxes each emit one PLOT BITMAP of exactly that size.
bp=$(ls "$R"/*-CSS-bgsizepct.plot 2>/dev/null | head -1)
nb1=$(grep -c "^PLOT BITMAP X .* Y .* WIDTH 300 HEIGHT 200$" "$bp" 2>/dev/null || true)
nb2=$(grep -c "^PLOT BITMAP X .* Y .* WIDTH 150 HEIGHT 100$" "$bp" 2>/dev/null || true)
nb3=$(grep -c "^PLOT BITMAP X .* Y .* WIDTH 450 HEIGHT 225$" "$bp" 2>/dev/null || true)
nb4=$(grep -c "^PLOT BITMAP X .* Y .* WIDTH 99 HEIGHT 50$" "$bp" 2>/dev/null || true)
echo "  CSS-bgsizepct: 100%=$nb1 50%=$nb2 150%=$nb3 33%x25%=$nb4 (1 each expected)"
[ "${nb1:-0}" = 1 ] && [ "${nb2:-0}" = 1 ] && [ "${nb3:-0}" = 1 ] && [ "${nb4:-0}" = 1 ] || fail "background-size percentages"
# The 320x200 gradient box at 50% 50% is two tiles high (unit 781: by its
# pixels; they were counted by the stripes the gradient was drawn in). Down
# x=775, reds are 0, green and blue Chromium's within 6.
bgs781s=$(ls "$OUT"/snaps/N-*-CSS-bgsizepct.png 2>/dev/null | head -1)
bgs781=
[ -z "$bgs781s" ] || bgs781=$(python3 "$ROOT/tools/vita-sim/png-pixel.py" "$bgs781s" \
	775,232 775,280 775,327 775,333 775,380 775,427 | awk '{ printf "%s,%s,%s ", $2, $3, $4 }')
bgs781n=$(echo "$bgs781" | awk '{ split("0,134,201 0,101,152 0,70,105 0,134,201 0,101,152 0,70,105", w, " "); n = 0
	for (i = 1; i <= 6; i++) { split($i, a, ","); split(w[i], b, ","); bad = $i == ""
		for (k = 1; k <= 3; k++) { d = a[k] - b[k]; if (d > 6 || d < -6) bad = 1 }
		if (!bad) n++ } print n }')
echo "  CSS-bgsizepct gradient: ${bgs781:-none} $bgs781n of 6 as Chromium's (6)"
[ "$bgs781n" = 6 ] || fail "background-size percentage gradient"
# :is() / :where() (patch 91): each case that matches draws one 10px-high
# block of its own width; 105 must not match, 198-199 must lose; 197
# (:not(:where())) matches since patch 328.
iw=$(ls "$R"/*-CSS-iswhere.plot 2>/dev/null | head -1)
iws=$(awk '/^PLOT RECT/ && $10 - $6 == 10 && $8 - $4 < 300 { print $8 - $4 }' "$iw" 2>/dev/null | sort -n | tr '\n' ' ')
echo "  CSS-iswhere: block widths [$iws] (101 102 103 104 106 107 108 109 197 expected)"
[ "$iws" = "101 102 103 104 106 107 108 109 197 " ] || fail ":is() / :where()"
# CSS rewrite on a big sheet (patch 92): inset expands, and calc(1 * -1)
# folds to an integer so flex order moves the 122-wide item first.
bs=$(ls "$R"/*-CSS-bigsheet.plot 2>/dev/null | head -1)
bsf=$(awk '/^PLOT RECT/ && $8 - $4 == 333 && $10 - $6 == 44 { n++ } END { print n + 0 }' "$bs" 2>/dev/null)
bsa=$(awk '/^PLOT RECT/ && $8 - $4 == 111 && $10 - $6 == 12 { print $4; exit }' "$bs" 2>/dev/null)
bsb=$(awk '/^PLOT RECT/ && $8 - $4 == 122 && $10 - $6 == 12 { print $4; exit }' "$bs" 2>/dev/null)
echo "  CSS-bigsheet: inset fill $bsf (1 expected); order: 122-wide at x=${bsb:-?}, 111-wide at x=${bsa:-?} (122 first expected)"
[ "$bsf" = 1 ] && [ -n "$bsa" ] && [ -n "$bsb" ] && [ "$bsb" -lt "$bsa" ] || fail "CSS rewrite on a big sheet"
# box-shadow lists, rings, spread; sub-pixel, translucent and rounded
# borders (patches 96, 97, 99, 100). rects W H [BUCKET]: how many PLOT RECTs
# of that size, at that opacity bucket (none = solid).
rects() {
	awk -v w="$2" -v h="$3" -v b="${4:-}" '/^PLOT RECT/ && $8 - $4 == w &&
		$10 - $6 == h && ((b == "" && NF == 10) || $12 == b) { n++ }
		END { print n + 0 }' "$1" 2>/dev/null
}
bxplot=$(ls "$R"/*-CSS-shadow.plot 2>/dev/null | head -1)
bxs1=$(rects "$bxplot" 222 1); bxs2=$(rects "$bxplot" 239 3); bxs3=$(rects "$bxplot" 244 2)
bxs4=$(rects "$bxplot" 255 1 2); bxs5=$(awk '/^PLOT RECT/ && $8 - $4 == 266 && $10 - $6 <= 2 { n++ } END { print n + 0 }' "$bxplot" 2>/dev/null)
bxb1=$(rects "$bxplot" 277 1); bxb2=$(rects "$bxplot" 288 1 2)
# patch 363: b2's rounded border is one ring path at bucket 2, not bands
bxb2r=$(grep -c '^PLOT PATH VERTICIES [0-9]* WIDTH [0-9.]* OPAQUE 2\( ALPHA [0-9]*\)\?$' "$bxplot" 2>/dev/null || true)
echo "  CSS-shadow: ring $bxs1, spread $bxs2, list+initial $bxs3, hsl(from) ring $bxs4 (2 each); invalid $bxs5 (0)"
# (MacSurf's old rounded-box frame was a stroke, and the plot stream records
# fills only, so its absence is not checkable here. Patch 363: a rounded
# box's solid one-colour border is one ring path -- bxb2r -- and the square
# bands bxb2 are gone.)
echo "  CSS-shadow borders: 0.5px $bxb1 (2), rounded 50% ring paths $bxb2r (1), square bands $bxb2 (0)"
[ "$bxs1" = 2 ] && [ "$bxs2" = 2 ] && [ "$bxs3" = 2 ] && [ "$bxs4" = 2 ] && [ "$bxs5" = 0 ] &&
	[ "$bxb1" = 2 ] && [ "$bxb2r" = 1 ] && [ "$bxb2" = 0 ] ||
	fail "box-shadow / borders"
# Modern colour syntax and at-rules (patches 94, 95, 98, 99): each block
# drawn once, at the expected opacity bucket.
clplot=$(ls "$R"/*-CSS-color.plot 2>/dev/null | head -1)
clres=""
for clspec in 101:2 102:1 103: 104:3 105: 106: 107: 108: 109:; do
	clres="$clres $(rects "$clplot" "${clspec%%:*}" 10 "${clspec#*:}")"
done
echo "  CSS-color: blocks at the expected opacity [$clres ] (9 x 1)"
[ "$clres" = " 1 1 1 1 1 1 1 1 1" ] || fail "modern colour syntax / at-rules"
# Tailwind's spacing layer (patches 101-108): gap calc, :root,:host
# variables, @supports for absent features, inline calc, flex buttons,
# abs children of flex containers, border-radius vs bottom, @media width.
spplot=$(ls "$R"/*-CSS-spacing.plot 2>/dev/null | head -1)
spx() { awk -v w="$1" -v h="$2" '/^PLOT RECT/ && $8 - $4 == w && $10 - $6 == h { print $4, $6; exit }' "$spplot" 2>/dev/null; }
read -r spa1 spa2 spb1 spb2 <<SPEOF
$(spx 31 10) $(spx 32 10)
SPEOF
spgap=$(( ${spb1:-0} - ${spa1:-0} ))
sph=""
for spw in 141 142 143 144 145; do
	sph="$sph $(awk -v w=$spw '/^PLOT RECT/ && $8 - $4 == w { print $10 - $6; exit }' "$spplot" 2>/dev/null)"
done
read -r spc1 spc2 spd1 spd2 <<SPEOF
$(spx 198 1) $(spx 37 10)
SPEOF
spbx=$(( ${spd1:-0} - ${spc1:-0} )); spby=$(( ${spd2:-0} - ${spc2:-0} ))
echo "  CSS-spacing: gap $spgap (51); :host var $(rects "$spplot" 120 11) (1); iOS @supports $(rects "$spplot" 133 11)/$(rects "$spplot" 333 11) (1/0)"
echo "  CSS-spacing: inline calc heights [$sph ] ([ 2 4 6 8 10 ]); button child at +$spbx,+$spby (80|81,15)"
# Patch 363: a rounded box (107's radius+bottom one) is drawn as a path,
# clipped to its border box: count it by that clip.
rpaths() {
	awk -v w="$2" -v h="$3" '/^PLOT CLIP/ { cw = $8 - $4; ch = $10 - $6 }
		/^PLOT PATH/ && cw == w && ch == h { n++ }
		END { print n + 0 }' "$1" 2>/dev/null
}
sprb=$(( $(rects "$spplot" 11 36) + $(rpaths "$spplot" 11 36) ))
echo "  CSS-spacing: abs in flex $(rects "$spplot" 170 50) (1); radius+bottom $sprb (1); @media $(rects "$spplot" 188 11)/$(rects "$spplot" 88 11) (1/0)"
# Round 10: range-syntax media queries -- (width>=350px) and the double
# range apply at the 960-wide viewport, (width>=961px) must not.
echo "  CSS-spacing: range media $(rects "$spplot" 251 11)/$(rects "$spplot" 253 11) (1/1); width>=961px $(rects "$spplot" 252 11) (0)"
[ "$spgap" = 51 ] && [ "$(rects "$spplot" 120 11)" = 1 ] &&
	[ "$(rects "$spplot" 133 11)" = 1 ] && [ "$(rects "$spplot" 333 11)" = 0 ] &&
	[ "$sph" = " 2 4 6 8 10" ] && { [ "$spbx" = 80 ] || [ "$spbx" = 81 ]; } &&
	[ "$spby" = 15 ] && [ "$(rects "$spplot" 170 50)" = 1 ] &&
	[ "$sprb" = 1 ] && [ "$(rects "$spplot" 188 11)" = 1 ] &&
	[ "$(rects "$spplot" 88 11)" = 0 ] &&
	[ "$(rects "$spplot" 251 11)" = 1 ] && [ "$(rects "$spplot" 253 11)" = 1 ] &&
	[ "$(rects "$spplot" 252 11)" = 0 ] || fail "spacing / calc / layout"
# No horizontal overflow (patches 64, 65): an unbreakable URL in break-word
# text, and a min-width button in Minerva's header arrangement.
xw=$(sed -n 's/.*page CSS-overflow-x settled: .*extent \([0-9]*\)x.*/\1/p' "$R/log.txt" | head -1)
echo "  CSS-overflow-x: page width ${xw:-?} (the screen is 960)"
[ "$xw" = 960 ] || fail "horizontal overflow"

# The web platform census (patch 73) and ES modules (patches 71, 72): from
# app0: through the module loader's file path, and over http through
# fetch_get_blocking's curl transfers.
echo "== web APIs and ES modules =="
ap=$(ls "$R"/*-JS-apis.plot 2>/dev/null | head -1)
apis=$(sed -n 's/.*STR \(APIS: [0-9]*\/[0-9]* present\).*/\1/p' "$ap" 2>/dev/null | head -1)
beh=$(sed -n 's/.*STR \(behaviour: [0-9]*\/[0-9]* right\).*/\1/p' "$ap" 2>/dev/null | head -1)
echo "  JS-apis: ${apis:-no summary (script did not run?)}, ${beh:-no behaviour line}"
napi=$(echo "$apis" | sed -n 's/APIS: \([0-9]*\)\/.*/\1/p')
[ "${napi:-0}" -ge 172 ] && [ "$beh" = "behaviour: 10/10 right" ] || fail "web API census"
# Cross-realm frames (patch 126): an iframe is its own JS runtime; the two
# talk through postMessage, which crosses as JSON text only.
xp=$(ls "$R"/*-JS-xrealm.plot 2>/dev/null | head -1)
xs=$(sed -n 's/.*STR \(XREALM: [0-9]*\/[0-9]* passed\).*/\1/p' "$xp" 2>/dev/null | tail -1)
echo "  JS-xrealm: ${xs:-no summary (script did not run?)}"
[ "$xs" = "XREALM: 4/4 passed" ] || fail "cross-realm postMessage"
# Patch 542: TextDecoder.decode hands valid UTF-8 to the engine
# (__msUtf8Decode); invalid bytes still go through the polyfill's loop.
# Known answers for ASCII, multi-byte / emoji (also against the loop's),
# invalid bytes fatal and not, encoded surrogates / overlongs / above
# U+10FFFF (never taken as valid), BOM, characters split across stream
# chunks, utf-16le bytes below 0x80 and windows-1252.
tdp=$(ls "$R"/*-JS-textdecode.plot 2>/dev/null | head -1)
tds=$(sed -n 's/.*STR \(TEXTDECODE: [0-9]*\/[0-9]* passed\).*/\1/p' "$tdp" 2>/dev/null | tail -1)
tdr=$(fl_rows JS-textdecode CSS-textdecode-ref)
echo "  JS-textdecode: ${tds:-no summary (script did not run?)}, rows $tdr (0)"
[ "$tds" = "TEXTDECODE: 13/13 passed" ] && [ "$tdr" = 0 ] || fail "TextDecoder engine UTF-8 decode"
# window.open popups (patch 127) and script load events (patch 128).
for m in POPUP:JS-popup SCRIPTLOAD:JS-scriptload; do
	k=${m%%:*}; pg=${m#*:}
	pp=$(ls "$R"/*-"$pg".plot 2>/dev/null | head -1)
	ps=$(sed -n "s/.*STR \($k: [0-9]*\/[0-9]* passed\).*/\1/p" "$pp" 2>/dev/null | tail -1)
	echo "  $pg: ${ps:-no summary (script did not run?)}"
	[ "$ps" = "$k: 4/4 passed" ] || fail "$pg"
done
for m in JS-module JS-module-http; do
	mp=$(ls "$R"/*-"$m".plot 2>/dev/null | head -1)
	ms=$(sed -n 's/.*STR \(MODULES: [0-9]*\/[0-9]* passed\).*/\1/p' "$mp" 2>/dev/null | head -1)
	echo "  $m: ${ms:-no summary (module did not run?)}"
	[ "$ms" = "MODULES: 6/6 passed" ] || fail "ES modules ($m)"
done

[ -n "$ext" ] && [ "$ext" -gt 1500 ] && [ -n "$b1" ] && [ "$b1" = "$b2" ] && \
	[ -n "$c1" ] && [ "$c1" = "$c2" ] && [ "${npath:-0}" -ge 5 ] && \
	[ "${npath_op:-1}" = 0 ] && ! grep -q LOGO-NOT-DRAWN "$sv" || fail "real-site layout regressions"

# The network probe (frontends/vita/netprobe.c) before pass N: against the
# local servers every step must succeed, with curl's own verdict logged.
echo "== network probe =="
grep -E 'netprobe: (getaddrinfo .* ->|connect|curl)' "$R/log.txt" | sed 's/^\[[^]]*\] /  /' | cut -c1-150
grep -q 'netprobe: connect .*: connected' "$R/log.txt" && \
	[ "$(grep -c 'netprobe: curl .*: OK (0)' "$R/log.txt")" -eq 2 ] || fail "network probe"

# The QuickJS engine probe (frontends/vita/jsprobe.c) at the autotest's end.
echo "== QuickJS engine probe =="
grep -E 'js: (QuickJS|FAIL|engine|probe took)' "$R/log.txt" | sed 's/^\[[^]]*\] /  /'
grep -q 'js: probe took .*: \([0-9]*\)/\1 checks' "$R/log.txt" && \
	! grep -q 'js: FAIL' "$R/log.txt" || fail "QuickJS probe"


# The autotest again at the Vita's pace (tools/vita-sim VITA_SIM_SLOW_MS: every
# main-loop pass takes 40 ms longer, so loads take the device's 1-2 s while
# page timers stay wall-clock). Hardware run 12: JS-window passed here at
# full speed and failed on the Vita, because the autotest judged a page
# settled the moment its frameless load ended, before its own timers ran.
# Every bundled page must dump exactly as it did at full speed (bar the
# time-varying animation), and JS-window must finish in every pass.
# This run also draws text the old way, one quad per glyph
# (VITA_SIM_TEXT_UNBATCHED), so its frames must match the batched run's
# pixel for pixel: the check that caught batching drawing a "9" as an "A".
echo "== at the Vita's pace (VITA_SIM_SLOW_MS=40), text unbatched =="
if [ "${GATE_SERIAL:-0}" = 1 ]; then bg_slow; else wait $SLOW_JOB || true; fi
S2="$OUT/slow"
bind_note "$S2"
[ "$(cat "$S2/rc" 2>/dev/null || echo 99)" = 0 ] || fail "slow autotest run (exit $(cat "$S2/rc" 2>/dev/null || echo none))"
same=0; bad=0
for f in "$R"/[01][0-9]-*.plot; do
	n=${f##*/}
	case "$n" in 07-PM-animation*) continue ;; esac
	# [01]* meant the bundled pages (01-19) until the network list ran
	# past page 99: 100-* and up are network pages this run never
	# loads (it has only NET-http-local). Patch 379: the gate's own
	# pages ran past 99 too (JS-popup became 100-), so the glob takes
	# two-digit pages only -- the 01-19 this run loads.
	case "$n" in
	*-NET-*) [ -f "$S2/ux0:data/VitaBrowser/$n" ] || continue ;;
	esac
	if cmp -s "$f" "$S2/ux0:data/VitaBrowser/$n"; then same=$((same + 1))
	else bad=$((bad + 1)); echo "  DIFFERS at the Vita's pace: $n"; fi
done
echo "  bundled pages at the Vita's pace vs full speed: $same identical, $bad differ"
jsw_slow=$(grep -c 'JS-window row 7 passed' "$S2/ux0:data/VitaBrowser/netsurf.log")
echo "  JS-window finished in $jsw_slow of 4 passes"
psame=0; pbad=0
for f in "$OUT"/snaps/[ABCD]-*.png; do
	n=${f##*/}
	case "$n" in *PM-animation*) continue ;; esac
	if cmp -s "$f" "$S2/snaps/$n"; then psame=$((psame + 1))
	else pbad=$((pbad + 1)); echo "  PIXELS DIFFER, batched vs per glyph: $n"; fi
done
echo "  text batched vs one draw per glyph: $psame frames identical, $pbad differ"
[ "$pbad" -eq 0 ] && [ "$psame" -gt 0 ] || fail "text batching pixels"
isum_slow=$(sed -n 's/.*interact: \([0-9]*\/[0-9]*\) passed.*/\1/p' "$S2/ux0:data/VitaBrowser/log.txt" | tail -1)
echo "  interaction pass at the Vita's pace: ${isum_slow:-no summary} passed"
[ "$bad" -eq 0 ] && [ "$same" -gt 0 ] && [ "$jsw_slow" -ge 4 ] && \
	[ -n "$isum_slow" ] && [ "${isum_slow%/*}" = "${isum_slow#*/}" ] || fail "at the Vita's pace"

if [ -n "$FAILS" ] && [ -s "$FAILS" ]; then
	echo "== $(wc -l < "$FAILS") failed checks (GATE_KEEP_GOING) =="
	sed 's/^/  FAILED: /' "$FAILS"
	exit 1
fi

# Unit 403: every check passed. A fresh main autotest run made under
# GATE_REUSE_AUTOTEST=1 becomes the one cached run (the latest only).
if [ -n "$AFRESH" ]; then
	rm -rf "$AC"; mkdir -p "$AC"
	mv "$OUT/autotest-fresh" "$AC/$AKEY"
	: > "$AC/$AKEY/ok"
	echo "  autotest output cached for GATE_REUSE_AUTOTEST=1 (key $AKEY)"
fi
