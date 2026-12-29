# Scorecard log

Each entry: what changed, the scorecard before and after (same Chrome
reference, `--reuse-ref`), and the gaps it was chosen from. Method and
targets: `roadmap.md`. Tool: `tools/scorecard/scorecard.py`.

## 2026-10-13 — patches 283-285 (r58-285-fresh, fresh reference)

Forms submitted by the engine's own path (entries, charsets, submitters,
form="", file parts) -- nothing the scorecard's page loads exercise, so
the check is that nothing moved. On r56's reference (r58-285, five hours
old) the mean read 78.9: every drop was text recall on a live page (the
news fronts, Hacker News, Stack Overflow's newest, Google), every static
site identical -- the reference's age. Against a fresh one: mean
**83.6** (r56 83.6), JS error counts unchanged on every site; Wikipedia
+2.8 (r57's donation appeal gone, so its visual is back), wpblog -1.3
(its text, live), the Guardian and Stack Overflow -0.6 (visual), the rest
within 0.5. **r58-285-fresh is the baseline.**

## 2026-10-13 — patch 282 (r57-282-fresh, fresh reference)

Resource Timing: every page's fetches recorded, fetch() and XHR wrapped
-- scored against a fresh reference: mean **83.2** (r56 83.6), JS error
counts unchanged on every site. Wikipedia's r55 error ("unhandled
rejection: undefined", its sampled network probe) cannot show here
either way -- the probe runs on 1 in 10,000 page views and drew no pulse
in r56 or r57 -- so it was checked directly: Wikimedia's Probenet class
against the gate's server, 6 pulses read back, no errors (before: it
rejected on the first). The mean's fall is two live pages: Wikipedia
-3.4 (Chrome's reference got a "13 October" donation appeal; scored
against r56's reference our r57 page reads 1.000 text, 0.698 visual,
both above r56's own) and Hacker News -4.9 (two stories rotated between
the reference and our run). Old Reddit +1.1, Stack Overflow +1.1, the
rest within 0.5. **r56 stays the baseline**: r57's Wikipedia reference
carries the one-day appeal.

## 2026-10-13 — patch 281 (r56-281-fresh, fresh reference)

Timers clamped as HTML says and fired on time, and the autotest's
settle waiting for short-timer chains -- every page's event loop, so
scored against a fresh reference: mean **83.6** (r55 83.7), JS error
counts unchanged (Wikipedia's one from r55 gone: no network pulse drawn
this run); only Hacker News moved by more than 0.5 (-1.9, its live front
page: same stories, new scores, text 0.97 -> 0.94). Load times down where
timers carried the page (the Guardian 4.4 -> 1.1 s, GitHub 14.3 -> 9.8 s),
up nowhere by more than 0.5 s. r56 is the baseline.

## 2026-10-13 — patches 278-280 (r55-280-fresh, fresh reference)

Document, nodes and descriptors browser-shaped (window attributes as
accessors, style objects CSSStyleDeclarations, iframe / img with their
interface prototypes) -- every page sees these, so scored against a fresh
reference and compared with r54: mean **83.7** (r54 83.4); no site down
by more than 0.3; Wikipedia +3.9 (Chrome's app banner gone again from the
reference). One JS error more on Wikipedia, and not ours: the page drew
Wikimedia's sampled network-pulse measurement in this run (42 requests to
measure-esams.wikimedia.org, none in r52b / r54), whose promise rejects
with undefined -- most likely waiting for resource-timing entries the
engine does not record (a known gap). r55 is the baseline.

## 2026-10-13 — patches 273-277 (r54-277-fresh, fresh reference)

The platform-shape batch (window a Window, built-ins shaped, APIs on
the interface prototypes, Chromium's key order) touches every script,
so the build was scored against a fresh Chrome reference taken with it
and compared with r52b-272 (the 268-272 build on its own same-hour
reference): mean **83.4** (r52b 83.8). JS error counts unchanged on all
21 sites; every static / docs / jquery / wordpress / spa site identical.
The drops are on the reference side: Wikipedia's visual 0.698 -> 0.541
is Chrome's reference now opening with Wikipedia's "install the app"
banner (our render is pixel-identical to r52b's); rte / cnnlite are
live front pages, oldreddit and ddglite walled as before. Load times
within run-to-run noise. r54 is the baseline for the next change.

## 2026-10-13 — r52 re-scored: 268-272 on r51's reference (r52-272-r51ref)

The task said r52 on r51's reference, and r52-272 (06:56) predates the
polyfill's final edit, so the committed build (gate re-run green on it)
was scored again: simulator side fresh (r52b-272, 08:33), Chrome side
r51's (`--rescore` with `--reuse-ref r51-full-267-fresh/ref`).
Control: r51's own logs rescored the same way reproduce r51 exactly
(83.7, every site).

| site | r51 (267) | r52 on r51's ref | r52 on a ref taken with it (08:33) |
|---|---|---|---|
| rte | 84.2 | 74.0 | 84.5 |
| google | 79.7 | 67.4 | 79.9 |
| hackernews | 89.4 | 83.2 | 91.0 |
| bbc | 89.4 | 84.7 | 89.4 |
| guardian | 81.4 | 78.6 | 81.6 |
| stackoverflow | 85.9 | 84.9 | 86.3 |
| cnnlite | 88.8 | 88.3 | 88.2 |
| the other 14 | | identical | identical |
| **mean (tiers)** | **83.7** | **81.7** | **83.8** |

Every drop is text recall on a live page against a reference three hours
older than it (news front pages, Google's trending block); the same
simulator output against a reference taken alongside it scores at or
above r51 on each of those sites. Static, docs, wordpress, jquery, spa
and wiki sites are identical to the decimal, JS error counts unchanged.
**268-272 change nothing the scorecard sees** (r53's eight-site fresh
run says the same). Baselines: `r52-272-r51ref` with `--reuse-ref
r51-full-267-fresh`, or `r52b-272` with `--reuse-ref ref-0833-fresh`
for a reference from the same hour.

Tool fix with it: `--reuse-ref DIR` without a `DIR/ref.json` took a fresh
Chrome reference and wrote it into DIR -- given a run's directory
(r51-full-267-fresh, as the r51 entry below writes it), into that run's.
It now also accepts a run's directory (uses DIR/ref) and otherwise
stops with an error. Correction to the r53 entry: r51 did score rte
(84.2).

## 2026-10-13 — patches 268-272 scored, fresh Chrome reference (r53-272-freshref)

r52-272 scored the 268-272 stack on r51's reference (mean 82.4) just
before the polyfill's final edit (06:57) landed; r53 re-scores the
current build on a **fresh** Chrome reference, the eight sites of the
tiers 269-272 touch (wiki / news / forum / search / spa): mean
**84.7**, JS error counts unchanged (bbc 1, guardian 2, claude 1).

| site | r51 (267) | r53 (268-272) | note |
|---|---|---|---|
| hackernews | 89.4 | 92.2 | +2.8, live front page |
| bbc | 89.4 | 89.3 | |
| wikipedia | 87.9 | 87.9 | |
| guardian | 81.4 | 81.5 | |
| stackoverflow | 85.9 | 85.2 | -0.7, live question list |
| google | 79.7 | 79.7 | |
| claude | 75.4 | 75.4 | |
| rte | 84.2 | 86.2 | +2.0, live front page |

No site dropped more than 0.7 points and the set is live content:
268-272 (native-code built-ins, 100 us timers, honest screen / plugins /
permissions, getBattery from the hardware) regressed nothing the
scorecard can see -- expected, they are honesty fixes, not layout work.
r53 is the baseline for the next change (`--reuse-ref
r53-272-freshref`).

## 2026-10-13 — run 37 build, fresh Chrome reference (r51-full-267-fresh)

No engine change: the run 37 hand-off build (patches 168-267, restaged
from c7b26d1, full gate green) scored against a **fresh** Chrome
reference, as r49 asked -- its BBC and Hacker News references were two
days stale. All 21 sites loaded, JS error counts unchanged from r49;
oldreddit (ours and Chrome's both "Welcome to Reddit") and ddglite
(Chrome's side walled) stay out of the tier means as before.

| tier | r49 (r45 ref) | r51 (fresh ref) |
|---|---|---|
| static | 86.6 | 86.6 |
| wiki | 85.1 | 88.2 |
| news | 82.3 | 85.9 |
| forum | 79.9 | 87.7 |
| wordpress | 77.3 | 77.3 |
| jquery | 88.6 | 88.6 |
| docs | 82.3 | 82.3 |
| search | 78.6 | 79.7 |
| spa | 78.2 | 78.2 |
| **all** | **81.8** | **83.7** |

| site | r49 | r51 | note |
|---|---|---|---|
| hackernews | 75.3 | 89.4 | the stale reference: r50's fresh one gave 91.0; text 0.96 now (the front page turned over) |
| bbc | 80.4 | 89.4 | the stale reference (r49 checked 89.6 against a fresh one) |
| wikipedia | 81.6 | 87.9 | no fundraising banner this load (served at random) |
| cnnlite | 85.5 | 88.8 | live headlines |
| stackoverflow | 84.6 | 85.9 | still clears the challenge on the first load |
| guardian | 80.5 | 81.4 | |
| rte, google, ddglite, oldreddit | | +1.1 to +1.4 | live drift |

Seven references came back byte-identical to r45's (github, youtube,
claude, mdn, jquery, wpnews, archwiki): those pages have not changed, and
their scores are r49's to the digit. So the +1.9 mean is all reference
freshness and live content, not this build -- r51 is the baseline for
the next change (`--reuse-ref r51-full-267-fresh`).

## 2026-10-13 — patches 260-267: Cloudflare's challenge passes (r49-full-267)

Chosen from r45 (mean 80.1): the lowest tier was forum (54.9), and its
fixable site, Stack Overflow (18.2), never got past Cloudflare's "Just a
moment..." page. Six engine bugs in the challenge's path (260-265: blank
frame realm, Document.prototype methods, Navigation Timing, script form
submission, libcss !important operands, libdom form owner); two more found
when 262 regressed the Guardian (266: an edited or late stylesheet never
restyled the page; 267: a box-less iframe made during the load never
loaded). Full gate green first. Same Chrome reference as r45
(`--reuse-ref r45-full-259`).

| tier | r45 | r49 |
|---|---|---|
| forum | 54.9 | 79.9 |
| news | 84.9 | 82.3 |
| wiki | 88.2 | 85.1 |
| **all** | **80.1** | **81.8** |

| site | r45 | r49 | note |
|---|---|---|---|
| stackoverflow | 18.2 | 84.6 | the challenge passes in ~5 s; question list, sidebar |
| guardian | 80.8 | 80.5 | r46 (262, before 266): 70.2, unstyled; r47 (266): 73.1, no consent dialog; 267 restores it |
| wikipedia | 87.9 | 81.6 | its fundraising banner, served at random (both builds, 1 run in 2) |
| bbc | 89.5 | 80.4 | live text drift: fresh reference, 259 build 89.4 vs current 89.6 |
| hackernews | 91.5 | 75.3 | live text drift: fresh reference, 266 and 267 builds both 91.0 |
| google | 80.4 | 78.6 | trending topics drift |

The drops are the live sites moving against a two-day-old reference, each
checked by scoring the old and new builds against one fresh reference;
the only real change outside forum is Stack Overflow's. Next re-score
should take a fresh reference.

## 2026-10-12 — patch 259: Request bodies (not re-scored)

Request had no body readers (text / json / formData / arrayBuffer / blob
were not functions) and kept the raw body; now built on Response's body
code with Chromium's constructor rules (URL resolution, method
normalisation, body hand-off and use-once, clone). Gate JS-fetch-body
30/30 (Chromium 30/30). Not re-scored: no scored site reads a Request's
body on load.

## 2026-10-12 — patch 258: Response.formData() reads multipart (not re-scored)

Follow-on to 257: formData() on a multipart/form-data body (it took
url-encoded only), matching Chromium's parser case by case (files as
File, default text/plain, UTF-8 names, malformed bodies reject). Gate
JS-fetch-body 22/22 (Chromium 22/22). Not re-scored: no scored site reads
a multipart response on load.

## 2026-10-12 — patch 257: FormData sends files (not re-scored)

The gap run 34's hand-off noted: FormData file parts went empty (the
multipart encoder could only build text). Now a Blob of the parts, sent
as bytes through 256's path; append/set store Files and strings as
Chromium does; names escaped, CRLF line breaks. Gate JS-fetch-body 17/17
(Chromium 17/17; before, 12/17). Not re-scored: no scored site uploads on
load.

## 2026-10-12 — patches 255-256: hCaptcha run live; a crash and binary bodies (not re-scored)

WS-B: hCaptcha's hsw run on claude.ai/login in the simulator (docs/
wasm-hcaptcha-measurement.md step 3). hsw runs (~590 ms per frame on the
host); fixed on the way: 255, a NULL box-tree crash when a frame forced a
relayout mid-load (3 of 4 loads crashed), and 256, binary XHR / fetch
request bodies (sent as text, cut at NULs) and XHR responseType
arraybuffer / blob / json. The server then refuses hsw's answer
(`success: false`); stopped there. Gate JS-fetch-body 12/12 (was 4 checks;
Chromium 12/12). Not re-scored: neither change is aimed at what the
scorecard measures (first-load rendering); the gate covers 256, and 255
was checked on the live site (0 of 4 loads crashed after it).

## 2026-10-12 — patch 254: WebAssembly (not re-scored)

WS-B / WS-F: the second prerequisite in docs/wasm-hcaptcha-measurement.md.
wasm3 behind the WebAssembly API, long calls sliced (a frame every 200 ms,
CIRCLE stops), wasm time outside the script budget. Gate JS-wasm 15/15
(Chromium 15/15), gate exit 0 strict; tools/test-wasm.sh clean under ASan +
UBSan. Not re-scored: only claude.ai of the 21 sites probes for
WebAssembly, and its use (hCaptcha) is behind sign-in; the device run will
say how long hsw takes.

## 2026-10-12 — patch 253: late images stop stalling the page (not re-scored)

WS-C, the JS-reflow-stall item doc 10 left open: profiled (per-pass
timers, then tools/vita-sim/sprof.c), the stall was two whole-tree walks
per late-image relayout -- the earlier-abspos scan of patch 191 and the
text-selection labelling -- eight relayouts per four-image burst. Both
now exact and local: the page's longest gap 40-94 ms -> 16 ms (one idle
pass), relayout 5-9 ms -> 7 us. Gate exit 0 strict. No scorecard run:
the sites' Done-s measures the initial load, which this does not touch;
the device run (scrolling while images land) is where it shows.

## 2026-10-12 — patches 251-252: canvas draws; the simulator keeps time (not re-scored)

Tasks from doc 10's queue and the WebAssembly note's prerequisites:
(1) canvas 2D drawing, (2) the JS-fetch-stream "freeze" in the
simulator, (3) settle-deterministic flaky tests. No scorecard run: the
work was a platform feature and gate reliability, and none of the 21
sites was chosen for it (the canvas-drawing ones -- charts, captchas --
are not in the set). Details: doc 10, "Since run 30".

- 251: getContext('2d') draws (it was a no-op); a display:none <img>
  loads and holds window load. Gate JS-canvas-2d 22/22 (Chromium 22/22)
  + on-screen pixels; the raster is ASan + UBSan clean under
  tools/test-canvas-raster.sh.
- 252: the frontend's clocks are monotonic. WSL steps the wall clock
  +1.9 s every ~32 s; the autotest took that for 1.9 s of quiet and
  dumped pages mid-script (JS-fetch-stream in gate 250c/d, JS-class-stall
  in gate 251). Reproduced with a clock-stepping LD_PRELOAD shim: 2/6
  bad before, 6/6 good after.
- SIBINS steps 500 ms apart (they were exactly the 700 ms settle).
- Open: JS-reflow-stall check 3 sits at its 60 ms bound on this machine
  with or without 252 (four late images handled in one main-loop pass).

## 2026-10-11 09:31 — patches 249-250: images fire load; mean 79.8 -> 80.0

A/B on the same fresh Chrome references, run back to back: r43 (patches
to 250) against r44 (the 247 build, `sc.SIM` pointed at the copy of the
tested 247 tree). All 21 sites: 79.8 -> 80.0. wikipedia 85.1 -> 87.9
(visual 0.627 -> 0.698: its images now load the way its scripts wait
for), guardian 80.5 -> 81.1, hackernews 92.1 -> 92.7, youtube 76.9 ->
77.3, bbc 89.9 -> 89.7; the other 15 identical. Two regressions found on
the way and fixed before landing: github crashing 1 run in 6 (a cache
handle aborted mid-broadcast) and bbc out of heap 4 runs in 6 (element
load events reaching a self-re-adding window listener).

## 2026-10-11 06:02 — patches 244-246: the Guardian 74.1 -> 80.1

`--only guardian --reuse-ref r19-full-230/ref`, two runs: 80.1 / 80.1
(text 0.97, visual 0.353 -> 0.536). With 244 alone it was 70.1: the
consent frame that 244 loads ran its heap out and blanked the top of the
page. 246 fixes the cause (DOMPurify's captured getElementsByTagName
answered for the wrong document, doubling the frame's markup on each
sanitize) and sizes the late-linked frame, so the consent dialog is drawn
over the dimmed page as in Chromium's reference. Check runs r37 (r19
references) / r38 (fresh): github 81.8, youtube 76.9, claude 75.4, mdn
81.0, wikipedia 87.9 unchanged; hackernews 93.0, bbc 89.7, rte 83.2,
cnnlite 85.4 on fresh references (their r19-reference dips are the front
pages having moved since yesterday).

## 2026-10-11 01:18 — patches 242-243: github.com 64.7 -> 81.8

`--only github --reuse-ref r19-full-230/ref`, five runs: 81.8 / 81.8 /
81.8 / 81.8 / 65.8 (the last dumped its text before React filled the
commit messages), text 1.0, 0 JS errors (was 64.7, text 0.645, after 240
already 0 errors). The commit messages and the latest-commit box are
rendered by React once <react-app> is upgraded (242) and the page reaches
DONE (243). Check run r34/r35: no regression (bbc/wikipedia dips on r19's
stale reference vanish on fresh ones: 76.4 / 87.9; mdn 79.4 fresh, the
same with the Shadow DOM API disabled).

## 2026-10-10 22:55 — patches 231-236: YouTube and make.wordpress.org/core

Run `<WORK>/vitabrowser-work/score/r25-full-236` (all 21 sites, r19's Chrome
references), then `r26-fresh-hn-google` (fresh references for the two
sites whose content moves by the hour).

| site | r19 (230) | r25 (236) | |
|---|---|---|---|
| youtube | 0.0 (crash) | 76.9 | patch 231 |
| wpblog (make.wordpress.org/core) | 49.5 | **81.0** | text 0.30 -> 0.998; 233-236 |
| hackernews | 91.0 | 83.5 / **92.7** fresh | stale reference (front page moved) |
| google | 80.0 | 70.1 / **81.2** fresh | stale reference (trends moved) |
| every other site | | within +-0.7 | |

With the fresh hackernews/google scores the all-site mean (sites with a
usable reference) is **78.3** (r19: 72.4; r18 at patch 183: 73.6).
make.wordpress.org/core's posts are rendered by the o2 app in JS, and it
took four engine bugs to get there, each with a Chromium-verified gate:
the template in <script type="text/template"> read back escaped (233);
jquery.sonar's offsetParent loop never ending because body.offsetParent
was body (234); getComputedStyle answering nothing for a display:none
element, so jQuery's .show() did nothing (235); and libcss ranking the
style attribute with the leftover specificity of the last matched rule,
so "#content { display: none }" beat style="display:block" (236).

## 2026-10-10 22:20 — full 21-site scorecard, patches up to 230 (desktop)

Run `<WORK>/vitabrowser-work/score/r19-full-230` (all 21 sites, fresh Chrome
refs), against r18 (patch 183, also fresh refs; live sites moved in
between, so single-site deltas of a few points are noise). The first full
run since patch 183: the cloud sessions that wrote 184-229 could not reach
live sites.

| tier | r18 (183) | r19 (230) |
|---|---|---|
| static | 82.0 | 86.6 |
| wiki | 87.2 | 88.2 |
| news | 79.5 | 80.4 |
| forum | 54.1* | 54.4* |
| wordpress | 61.1 | 61.5 |
| jquery | 87.0 | 88.6 |
| docs | 81.8 | 82.2 |
| search | 81.3 | 80.0 |
| spa | 59.9 | 46.7 |
| **all** | **73.6** | **72.4** |

*forum = the two anti-bot walls (stackoverflow, old.reddit), as before.

Every tier but spa is level or up (search -1.3 is google moving 81.3 ->
80.0, within live-page noise; example.com 76.7 -> 89.9, rte +3.2,
hackernews +3.3). **spa's drop is one crash: m.youtube.com SIGSEGV 1.8 s
in** (37.0 at r18). Its scripts read history.length while the window's
first page was still parsing, before the page joins the session history,
and the length walk dereferenced the empty history (patch 136's getter;
fixed by patch 231). Re-scored (`r20-youtube-231`; a fresh Chrome reference taken
the same hour, its text identical to r19's -- the run was given r19's
run directory instead of its ref/ directory):
**youtube 76.9** (text 1.0, visual 0.423). With that, spa = 72.3 and
the all-site mean (sites with a usable Chrome reference, as the
tool counts it) = 76.5.

## 2026-09-30 10:35 — Patch 182: innerHTML no longer flips the document to quirks

Run `<WORK>/vitabrowser-work/score/r16-google-182` (google, fresh Chrome ref).
Before = `r14` (patches up to 181).

| site | before | after | text | visual | JS err |
|---|---|---|---|---|---|
| google | 64.8 | **81.2** | 0.658 → **1.0** | 0.505 → 0.530 | 0 → 0 |

Root cause: libdom's fragment (innerHTML) parser starts in the treebuilder's
"initial" insertion mode, sees no doctype, and asked for QUIRKS mode -- via
`set_quirks_mode()` -- on the *live page's* document. One `innerHTML` during
parse (google sets it before its header is parsed) turned the whole page
quirks; quirks matches class selectors case-insensitively, so og.css's
`.gb_E {position: absolute}` captured the account bar (class `gb_e`) and pulled
it out of the header's flex flow. Patch 182 makes `set_quirks_mode()` a no-op
for a fragment (a fragment is parsed in its context document's mode). Gate:
CSS-account-bar ACCTBAR 3/5 (cases 1-3 = the mode fix pass).

## 2026-09-30 10:55 — Patch 183: flex align-items: center, oversized item

Runs `<WORK>/vitabrowser-work/score/r17-183` (google) and `r17b-news-183` (news
tier), fresh Chrome refs. Before = the r16 tree (patch 182 only).

| site | before | after | text | visual | JS err |
|---|---|---|---|---|---|
| google | 81.2 | **81.3** | 1.0 | 0.53 | 0 |
| news tier | 77.9 | 77.2 | 1.0 | ~0.43 | 0-3 |

Root cause: a flex line's USED cross size was max(item cross); an item
taller than its fixed-height container (64px in 48px) grew the line to
64, cross_free_space became 0, and align-items: center degenerated to
flex-start (item pinned to the top, its bottom 16px past the row). CSS
Flexbox 9.4.5: with a definite container cross size the item does not
grow the line; centering uses the USED size, so the item overflows
equally both ways (md at -8, Sign-in 4-44) -- as Chromium does.
Guarded by available_cross != AUTO, so only fixed-height rows change.
Gate: ACCTBAR 3/5 -> **5/5**; FLEXHDR 6/6; full gate clean.

## 2026-09-30 11:20 — full 21-site scorecard, patches up to 183

Run `<WORK>/vitabrowser-work/score/r18-full-183` (all 21 sites, fresh Chrome
refs). Baseline for comparison = the patch-144 run at the top of this
file (all 65.3). Patches 182-183 introduced **no cross-site regression**:
every loaded site is at or above its baseline; the two forum "blocked"
states are external anti-bot (stackoverflow, old.reddit), not ours.

| tier | baseline (144) | now (183) |
|---|---|---|
| static | 81.3 | 82.0 |
| wiki | 83.7 | 87.2 |
| news | 75.7 | 79.5 |
| forum | 57.4 | 54.1* |
| wordpress | 51.5 | 61.1 |
| jquery | 86.9 | 87.0 |
| docs | 76.1 | 81.8 |
| search | 42.3 | **81.3** |
| spa | 36.4 | 59.9 |
| **all** | **65.3** | **73.6** |

*forum's drop is the two blocked sites, not a layout change (hackernews,
the one that loads, is 87.7).

`Done s` per tier (WS-C's outstanding measurement), mean over the loaded
sites: static 0.4, wiki 1.8, news 3.1, forum 0.8 (hackernews only),
wordpress 4.2, jquery 0.5, docs 1.4, search 1.3, spa 2.7. The two slowest
loaded pages are make.wordpress.org/core (5.9 s, 150+ scripts) and the
guardian (4.6 s) -- both script-DOM-change heavy, i.e. exactly the
WS-C incremental-reflow work.

## 2026-09-28 23:30 — baseline (patches up to 144)

Run `<WORK>/vitabrowser-work/score/base` (21 sites, reference from headless
Chromium at 960x544 with the Vita's UA).

| tier | mean |
|---|---|
| static | 81.3 |
| wiki | 83.7 |
| news | 75.7 |
| forum | 57.4 |
| wordpress | 51.5 |
| jquery | 86.9 |
| docs | 76.1 |
| search | 42.3 |
| spa | 36.4 |
| **all** | **65.3** |

Failures grouped by cause (worst first):

| cause | sites | stream | status |
|---|---|---|---|
| layout assert on `display: inline-grid` (crash) | github | WS-A | fixed, patch 147 |
| parser-blocking scripts fetched one at a time | wpblog (150+ scripts, never loaded) | WS-C | fixed, patch 148 |
| bot walls (Cloudflare "Just a moment", Reddit) | stackoverflow, oldreddit | WS-F | open |
| event dispatch: document/window in the wrong phase, defaultPrevented lost, every event bubbles | all script-heavy sites | WS-B1 | fixed, patches 145-146 |
| `opacity` reached background fills only | example.com (six languages at once), menus/tooltips everywhere | WS-A | fixed, patch 149 |
| `light-dark()` dropped | example.com background | WS-A | fixed, patch 149 |
| `new URL(location)` / `String(a)` = "[object Object]"; no `document.baseURI` | wikipedia, archwiki, python, mdn | WS-B3 | fixed, patch 153 |
| missing interface objects (`Document`, `DocumentType`, `Node.prototype.appendChild`...) | bbc, guardian, oldreddit, mdn | WS-B3 | fixed, patch 153 |
| references blocked for Chrome (not our bug) | ddglite | tool | excluded from means |

Tool fixes in this entry: bot-wall detection on both sides (a blocked
reference is left out of the tier means; a wall on our side is "blocked",
not a layout failure), `--rescore`, and the **gap census** (patches
150-151): every distinct CSS declaration libcss drops and every JS error
message, ranked by number of sites (`cssgaps.md`, `jsgaps.md`).

## 2026-09-29 ~03:30 — patches 145-157 (run `score/r2`, reference = base)

| tier | base | r2 |
|---|---|---|
| static | 81.3 | 82.0 |
| wiki | 83.7 | 83.8 |
| news | 75.7 | 71.4 * |
| forum | 57.4 | 49.1 * |
| wordpress | 51.5 | 64.6 |
| jquery | 86.9 | 86.9 |
| docs | 76.1 | 76.2 |
| search | 42.3 | 42.0 |
| spa | 36.4 | 58.7 |
| **all** | **65.3** | **68.5** |

\* **Stale reference, not a regression.** News and forum front pages change
hourly; against a fresh Chrome capture (`score/fresh-news`) Hacker News is
91.8, BBC 71.8, RTÉ 83.2, the Guardian 70.3 -- at or above base. **Rule:
news/forum sites need a fresh reference every run** (static/wiki/docs can
reuse one).

Gains: github 0 (crash) -> 67 (patch 147), wpblog 26 -> 53 (148),
old.reddit no longer segfaults leaving the page (155; it is a bot wall
either way). The census's top JS errors (`Invalid URL`, `prototype of
undefined`, WordPress `JSON.parse(script.text)`) are gone (153, 157).

Census, what is left at the top (cssgaps.md): per-corner
`border-*-radius` (10 sites; libcss has one radius -- needs 4 properties
through cascade and the painter), intrinsic widths (`fit-content` 8,
`max-content` 7: parser only, patch 158), `height: fit-content` (7, not
modelled), `backdrop-filter`, `cursor`, `-webkit-appearance`,
`color-scheme` (no visible effect here; ignore), `clip-path: inset` (6),
`grid-template-rows: 1fr` (5).

## 2026-09-29 ~21:30 — patches 158-166 (run `score/r3`, reference = base; `score/r3-fresh` for news/forum)

| tier | r2 | r3 | Done s r2 -> r3 |
|---|---|---|---|
| static | 82.0 | 82.0 | 0.30 -> 0.35 |
| wiki | 83.8 | 84.5 | 1.65 -> 1.75 |
| news | 71.4 | 75.8 * | 2.80 -> 2.45 |
| forum | 49.1 | 56.5 * | 0.77 -> 0.97 |
| wordpress | 64.6 | 64.7 | 4.35 -> 4.10 |
| jquery | 86.9 | 86.9 | 0.50 -> 0.50 |
| docs | 76.2 | 76.1 | 1.90 -> 1.40 |
| search | 42.0 | 40.9 | 0.95 -> 0.95 |
| spa | 58.7 | 58.6 | 3.00 -> 2.90 |
| **all** | **68.5** | **70.2** | |

\* Stale reference again (BBC +12, Hacker News +14 are the live pages
moving). Against a fresh Chrome capture (`r3-fresh` vs the r2-era
`fresh-news`) news and forum are flat: BBC 71.8 -> 72.0, RTE 83.2 -> 82.3,
Guardian 70.3 -> 71.3, Hacker News 91.8 -> 91.2.

**Load time did not move, and was not expected to.** Patches 159-166
(WS-C) remove stalls *after* a page has loaded -- module graphs loading
between frames, late images placed without a full layout, script text and
block changes rebuilt locally -- while `Done s` measures the initial load
on the host, where none of those costs was large. Per-site `Done s`
differences above (claude 4.9 -> 3.5, mdn 2.9 -> 1.6, github 3.1 -> 4.2) are
live-site variance: the fresh runs of the same news sites repeat the old
times. WS-C's effect is what its gates measure (main-loop gaps) and what
the device run will show (run 27).

Lowest tier: **search** (google 40.9: text recall 0.21; ddglite's
reference is blocked for Chrome). Next by the roadmap's rule: google.com's
main script error (hidden inside `_DumpException`), parked since r2.

---

## r4-google — the parked google main-script error, revisited (2026-09-29, post-166)

Single-site re-score of the search tier (`--only google --reuse-ref r3`) after
committing the configurable-bootstrap-decls patch (quickjs 04 + glue 167).
Full gate green first (run-vita-sim: interaction 31/31, Vita-pace 25/25, all
module/xfail suites pass), engine symbol `JS_SetGlobalDeclsConfigurable`
confirmed in the rebuilt libquickjs.a **and** the sim binary (not a stale
build).

| tier | site | score | Δ | text | visual |
|---|---|---|---|---|---|
| search | google | 40.8 | -0.1 | 0.184 | 0.439 |

Score and visible text are **flat** (40.9→40.8 is live-site noise; text recall
0.184 identical). But the log tells a different story — the patch **did**
move the failure:

- **r3 (pre):** google's main bundle dies *before its JS-error reporter
  boots* — 0 `jsel` beacons. It hard-fails on the `Object.defineProperty`
  wrap over a non-configurable host bootstrap global (the rAF-style polyfill
  trap).
- **r4 (post):** the bundle now **survives that wall and reports 3 JS
  errors** (`atyp=i jsel=2`), all landing at `$ra ({{0}}:307:407)` — a
  minified frame, one tailing through `<eval>` / `apply (native)`. A **second,
  deeper** wall is now the blocker.

Net: the bootstrap-decls fix is a genuine partial win — it removed the first
throw and let the bundle run further — but it did not change visible text
because a later `jsel=2` error kills the search UX before content paints. The
next investigation is decoding `$ra` at bundle column 307:407 (needs the
google main bundle's source map or a de-minified read of that frame). This is
parked WS-F/B2 territory, not a regression: nothing in the gate moved, load
time 1.7→2.1 s is noise.

## r5-google — the second wall (2026-09-30, patches 168-170)

`--only google --reuse-ref r3`, after the full gate went green (exit 0:
CSSOM 8/8, INNERTEXT 8/8, DOMSTALL 7/7, REFLOW 3/3, interaction 31/31).

| tier | site | score | Δ vs r4 | text | visual |
|---|---|---|---|---|---|
| search | google | 45.5 | +4.7 | 0.289 | 0.438 |

- The r4 errors (`$ra {{0}}:307:407`, 24 `error=` beacon lines in
  netsurf.log; `ysa 313:407`, error "zc", on the device in run 27) were
  google's `_F_installCss` CSSOM self-check against our stub
  `document.styleSheets`. With patch 168's CSSOM there are **0** beacons.
- The text gain is mostly a **measurement fix**: the scorecard reads
  `document.body.innerText`, which was `textContent` -- google keeps its
  `<style>` blocks in `<body>`, so our "visible text" was the first 30 KB
  of its CSS and none of the page's words counted. innerText is now the
  rendered text (patch 168). Every site's text is read the same way, and
  hidden/CSS text could only ever *raise* recall, so the next full re-score
  may move other sites' text down a little: that is the measurement getting
  honest, not a regression. Re-baseline all tiers before comparing.
- Still missing vs Chrome: the "Trending searches" list (built in the DOM,
  hidden until the component adds class `pne3Yd`, which it does only when
  its `/complete/search?client=mweb-insp` result has rows -- the XHR returns
  200 / 6.9 KB, so the response parse or callback is next) and the
  ALL / IMAGES header. Footer links read "PrivacyTerms": flex items are
  blockified in browsers, our innerText uses the unblockified display.

## r6-google — trending searches render (2026-09-30, patches 171-172)

`--only google --reuse-ref r3`, full gate green first (exit 0).

| tier | site | score | Δ vs r5 | text | visual |
|---|---|---|---|---|---|
| search | google | 52.3 | +6.8 | 0.421 | 0.459 |

The "Trending searches" list now renders (it was built in the DOM but
stayed hidden: the component's render threw inside Closure's HTML
sanitizer, and its try/catch swallowed it -- patch 171). 0 JS error
beacons. Most words still "missing" against the r3 reference are the
trends themselves -- live topics change daily (r3: "ireland citizenship
rules change", "monty don"; tonight: "wordle hints", "galway gaa") -- plus
footer words that run together ("PrivacyTerms": our innerText does not
yet treat flex items as blocks). A fresh Chrome reference would score the
trend text as matching.

r7-google (patch 173 on top, regression check): 55.9, text 0.50, visual
0.459, 0 JS errors -- no regression (the text change is the live trend
list moving against the r3 reference).


## sc666 — full 21-site run at 7c9132c, and a measurement fix (2026-12-21)

Fresh Chrome references, all 21 sites, master `7c9132c` (patches up to
666). **Measurement fix, not a browser change:** the visual metric
compared our frame's rows 20..522 with Chrome's rows 0..502. The
simulator's title bar and HUD are translucent overlays drawn over the
page (`draw_overlay`, frontends/vita/main.c), so page row y is frame row
y on both sides, and every comparison was 20 px out of line. The 16-px
ink blocks punish that hard: wordpress.org/news looked near-identical to
Chrome but scored visual 0.514. `tools/scorecard/scorecard.py` now
compares rows 20..522 on both sides. Checks:
- Best-offset scan (−4..24 px) per site: 15 of 21 sites line up best at
  0 ± 4 px. The ones that don't are real layout offsets, now listed as
  work: archwiki 14 px, python 16, github 10, textfiles 6, stackoverflow
  6 (its challenge page).
- Negative control: our frame against ANOTHER site's reference scores
  0.40-0.63 (wpblog vs wpnews 0.40, its own 0.981), so the corrected
  metric still separates pages.

Same run, both ways (`sc666` original, `sc666-aligned` rescored):

| tier | before fix | after fix |
|---|---|---|
| static | 89.3 | 92.9 |
| wiki | 89.3 | 91.4 |
| news | 86.4 | 91.5 |
| forum | 55.4 | 57.0 |
| wordpress | 78.9 | 94.8 |
| jquery | 88.4 | 94.3 |
| docs | 84.1 | 85.7 |
| search | 75.5 | 89.1 |
| spa | 82.2 | 86.6 |
| **all** | **81.6** | **87.0** |

All earlier visual numbers carry the same offset, so comparisons
before/after this entry need a `--rescore` of the older run first.
Phase 1 bar (every tier except spa ≥ 85): only **forum** fails —
stackoverflow serves Cloudflare's "Just a moment..." to us (Chrome
passes), and old.reddit blocks both sides (its reference is blocked
too). Lowest loaded visuals: github 0.626, python 0.664, youtube
0.672, mdn 0.673, archwiki 0.690, rte 0.714.

## 2026-12-21 (evening) — sc675: after units 668-672 and 675 (master 4fcf679)

Fresh Chrome references, all 21 sites, one run, binary = master at
`4fcf679` (`~/vitabrowser-work/score/sc675`). Compared with `sc666-aligned`
(same metric):

| tier | sc666 | sc675 |
|---|---|---|
| static | 92.9 | 92.7 |
| wiki | 91.4 | **94.7** |
| news | 91.5 | 89.6 |
| forum | 57.0 | 57.5 |
| wordpress | 94.8 | 93.7 |
| jquery | 94.3 | 94.0 |
| docs | 85.7 | **92.1** |
| search | 89.1 | **92.5** |
| spa | 86.6 | 87.5 |
| **all** | **87.0** | **87.8** |

Gains match the units: mdn 86.9 -> 95.7 (671 + 669), archwiki 87.6 -> 93.9
(669), python 84.5 -> 88.5 (668), rte 88.6 -> 93.7 and cnnlite 90.0 -> 93.9
(675: OneTrust dialogs paint), github 85.0 -> 87.6 (670).

Two drops, both looked at frame by frame:
- **guardian 93.2 -> 76.3** is not a regression: its Sourcepoint consent
  dialog renders as Chrome's centred modal in some runs and as a full-width
  bottom sheet in others, with the same binary (unit 676 investigates).
- **wpblog 94.1 -> 91.7 (visual 0.981 -> 0.922) is real.** An inline box's
  border and background span the whole line-height instead of the font's
  content area (Chrome at `16px/30px`: abbr top 5, height 20; ours top 0,
  height 31, on binaries both before and after 669). It was hidden while
  glyphs sat at `0.75 x line-height`; 669 put them at the correct
  half-leading position, so `<abbr>`'s dotted border-bottom now runs ~17 px
  under the word, across the next line. Queued as the next unit (P0).

Phase 1 bar: forum still fails (stackoverflow Cloudflare: needs blob: URLs,
unit 679, then Workers; old.reddit blocks Chrome too). Lowest loaded
visuals now: ddglite 0.371, guardian 0.410 (flip), youtube 0.667 (unit 673
in review: 0.922), github 0.690.

## 2026-12-21 (evening) -- batch 673-680 landed (sc-final, master 7f2741b)

Full 21-site run, fresh Chrome references
(`~/vitabrowser-work/score/sc-final`). Compared with sc675 (master 4fcf679,
this morning's run):

| tier | sc675 | sc-final |
|---|---|---|
| static | 92.7 | 92.7 |
| wiki | 94.7 | 94.7 |
| news | 89.6 | **93.6** |
| forum | 57.5 | 56.9 |
| wordpress | 93.7 | 93.7 |
| jquery | 94.0 | 94.0 |
| docs | 92.1 | 92.1 |
| search | 92.5 | 90.7 |
| spa | 87.5 | **90.9** |
| **all** | **87.8** | **89.0** |

Gains match the units: youtube 86.7 -> 97.2 (673: pre-layout measurement,
nested flex stretch, shadow ink), guardian 76.3 -> 93.3 (676: the consent
dialog is now Chrome's centred modal on every run -- the sc675 drop was its
iframe cascading at the 300x150 default size).

Drops, looked at against frames and earlier runs, none from the batch:
- google 92.5 -> 90.7 (visual 0.956 -> 0.887): the async "Trending searches"
  block is missing at shot time in some runs (same variance recorded for 677
  and 680).
- hackernews 94.7 -> 92.6, bbc 94.4 -> 93.1: live content churn (story order,
  headlines); no layout change between the units' base and fix arms.

Not visible in the score: 674 (GitHub header icons centred, single slanted
separator; github 87.4, its remaining gap is the `@layer` cascade), 677
(MDN search pill, GitHub relative dates, old.reddit login fields), 678
(wrapped inline rects), 679 (real `blob:` URLs; Stack Overflow's Cloudflare
check now stops at the missing Web Worker), 680 (wpblog's abbr underlines
under their words; the 16 px ink-block visual metric does not see them).

Phase 1 bar: only the forum tier fails (stackoverflow needs Workers;
old.reddit blocks Chrome too). Lowest loaded visuals: ddglite 0.402 (Chrome
reference blocked), github 0.684, claude 0.736, python 0.763.

## 2026-12-22 02:44 -- after units 684, 682, 685 (master b76bebd, fresh Chrome refs)

Run: `~/vitabrowser-work/score/sc685` (21 sites, fresh references).

| tier | sc-final | sc685 |
|---|---|---|
| static | 92.7 | 92.7 |
| wiki | 94.7 | 94.7 |
| news | 93.6 | **94.4** |
| forum | 56.9 | **90.0** |
| wordpress | 93.7 | **96.2** |
| jquery | 94.0 | 94.0 |
| docs | 92.1 | 92.1 |
| search | 90.7 | **99.1** |
| spa | 90.9 | 90.9 |
| **all** | **89.0** | **93.4** |

**Phase 1 bar met: every tier is at or above 85 for the first time.** The
forum tier was the last one failing.

Gain from the units: stackoverflow 21.3 -> 88.7 (visual 0.476 -> 0.747) --
the real "Newest Questions" page instead of Cloudflare's "Just a moment...".
Unit 685 (Blob accepts a Proxy-wrapped parts array, which the challenge's
precursor uses to build its worker) plus unit 682 (dedicated Web Workers).
Frame checked: the question list renders; its remaining gaps (OneTrust card
above the viewport, header scrollbar, no Ask Question button) are unit 688.

Not from the units -- live variance, checked against frames and earlier runs:
- google 90.7 -> 99.1: the async "Trending searches" block was present at shot
  time this run (its known variance, see the sc-final entry).
- wpblog 91.7 -> 96.9: text 0.885 -> 1.0, page content changed; visual identical
  (0.922).
- bbc 93.1 -> 96.0, rte +0.2, guardian +0.3, hackernews 92.6 -> 91.2: live
  content churn.

684 (GitHub post-load CSS 776 -> 550 ms) is a speed change; the score does not
measure it. Fifteen sites score exactly as in sc-final: deterministic pages.

Lowest loaded visuals: ddglite 0.402 (Chrome reference blocked), github 0.684
(@layer, unit 681), claude 0.736 (unit 683 landing next: 88.0 -> 89.4 in its
own check), stackoverflow 0.747 (unit 688), python 0.763 (font metrics).

## 2026-12-22 05:00 -- after units 683, 690, 686 (master 388a709, fresh Chrome refs)

Run: `~/vitabrowser-work/score/sc686` (21 sites, fresh references).
All **93.4 -> 93.5**; every tier still at or above 85 (forum 91.2, news 94.1,
spa 91.3, docs 92.2, search 98.9).

From the units:
- claude 88.0 -> 89.4 (visual 0.736 -> 0.771): 683 (app card, 40 px Download bar,
  one-line "Continue with Google", orange logo).
- python 88.5 -> 88.3 (visual 0.763 -> 0.758): 686 hyphenates English text
  (program-/ming, point-/ers); our wider fallback font breaks lines at other
  places than Chrome's, so new hyphens land where Chrome has none. Correct
  behaviour; the gap is the font, not hyphenation.
- 690 (navigator consistency) is not visible in the score.

Live variance, checked: bbc 96.0 -> 95.3, rte 94.0 -> 93.6, cnnlite 94.1 -> 94.0
were re-run with the pre-690/686 binary and the master binary in the same
minute against the sc686 references: identical (bbc 93.0, rte 93.6, cnnlite
94.0 both), so content churn. hackernews 91.2 -> 93.2, mdn +0.3,
stackoverflow +0.5, google -0.2: live content.

Lowest loaded visuals: ddglite 0.402 (Chrome reference blocked), github 0.684
(@layer, unit 681 held for its CSS cost), stackoverflow 0.746 (unit 688),
python 0.758 (font metrics), claude 0.771, example 0.776 (language variants).

## 2026-12-22 07:10 -- after units 688, 689, 692 (+693 page); NEW BASELINE: Vita-only reference fonts (unit 695)

Same binary for both runs (master ba30b75, copied to
`~/vitabrowser-work/score/bin/nsvita-sim.ba30b75`), fresh references each run:
- `sc692h` -- `--host-fonts`, the old method, comparable with every entry above;
- `sc692v` -- the NEW default: the reference Chromium sees only the 14 faces the
  Vita ships (unit 695). From now on entries use this mode.

| tier | sc686 (host) | sc692h (host) | **sc692v (Vita fonts)** |
|---|---|---|---|
| static | 92.7 | 92.6 | 92.1 |
| wiki | 94.7 | 94.7 | 94.8 |
| news | 94.1 | 94.2 | 95.0 |
| forum | 91.2 | 93.0 | 92.8 |
| wordpress | 96.2 | 96.2 | 96.2 |
| jquery | 94.0 | 94.0 | 94.0 |
| docs | 92.2 | 92.0 | 93.6 |
| search | 98.9 | 94.3 | 94.2 |
| spa | 91.3 | 91.3 | 91.3 |
| **all** | **93.5** | **93.5** | **93.8** |

From the units (host-fonts column, same method as sc686):
- stackoverflow 89.2 -> 91.7 (visual 0.746 -> 0.805): 688 (OneTrust banner no
  longer above the viewport, header Log in / Sign up, badge, chevron) and 692
  (More / Filter lose the UA-grey fill).
- 689 (link underlines on the baseline, full colour) is below the 16 px visual
  block size: wpblog/wpnews unchanged.

Live variance, not the units: google 98.9 -> 94.3 (its async "Trending searches"
block missing at shot time -- recorded in earlier entries), example (language
variants), bbc/rte/hackernews content churn; ddglite's reference is blocked.

From the reference change alone (sc692h -> sc692v, same binary): cnnlite 93.9 ->
97.4 (visual 0.848 -> 0.935) and python 88.3 -> 91.5 (0.758 -> 0.838) -- their font
lists name Ubuntu, which the host has and the Vita does not (unit 693's finding);
example 90.8 -> 89.7 (its language variant differs per visit). Every other site
within 0.4.

Lowest loaded visuals now (Vita fonts): ddglite 0.370 (reference blocked), github
0.684 (@layer -- needs native libcss, docs/libcss-cascade-layers-proposal.md),
example 0.742, claude 0.771, stackoverflow 0.806.

## 2026-12-28 -- patch 924 against patch 849, one Chromium reference

`s924` = the landed build 924, `x849n` = 849 against the same reference (`--reuse-ref`), Vita fonts.

| site | 849 | **924** | Done s, 849 | Done s, 924 |
|---|---|---|---|---|
| archwiki | 99.9 | **99.9** | 0.7 | 0.6 |
| bbc | 97.7 | **97.3** | 2.8 | 2.0 |
| claude | 98.1 | **99.3** | 0.6 | 0.6 |
| cnnlite | 98.8 | **98.8** | 0.3 | 0.3 |
| ddglite | 76.2 | **76.2** | 0.2 | 0.1 |
| example | 98.8 | **98.8** | 0.1 | 0.1 |
| github | 99.6 | **0.0** | 5.2 | - |
| google | 78.0 | **78.0** | 0.6 | 0.4 |
| guardian | 99.0 | **99.1** | 7.2 | 1.6 |
| hackernews | 96.4 | **97.1** | 0.8 | 0.7 |
| jquery | 99.2 | **99.2** | 1.2 | 0.2 |
| mdn | 99.2 | **99.2** | 0.8 | 0.3 |
| oldreddit | 50.0 | **26.3** | 0.1 | 0.4 |
| python | 97.6 | **97.6** | 0.5 | 0.2 |
| rte | 98.2 | **99.1** | 1.6 | 1.6 |
| stackoverflow | 98.7 | **98.8** | 0.8 | 0.5 |
| textfiles | 99.0 | **99.0** | 0.3 | 0.7 |
| wikipedia | 99.1 | **99.1** | 1.4 | 1.2 |
| wpblog | 99.7 | **99.7** | 7.1 | 3.7 |
| wpnews | 98.5 | **44.3** | 1.6 | 1.1 |
| youtube | 98.1 | **93.9** | 0.9 | 0.7 |

Two sites fell, and both are bugs of ours: **github** (crash; unit 929) and **wpnews** (text from freed memory since 861; unit 928). youtube 98.1 -> 93.9 is not one: in this load translucent things were a shade lighter (search field 243, not 242, which puts its edge below the ink threshold), probably a fade that had not ended; in two more loads of each build all four have the same colours. oldreddit is blocked in both. The other sites are within 1.2 points, and most are ready as soon or sooner (oldreddit and textfiles were not). One load per site and build, so single Done times are rough.

## 2026-12-28 -- patch 964 against 924 (same Chromium pictures, 17:46 to 17:52)

Averages as the script prints them (sites that block the browser left out): 924 **91.4**, 964 **98.1**; over all 21 rows 87.6 and 93.6.

| site | 924 | 964 | done 924 (s) | done 964 (s) |
|---|---|---|---|---|
| archwiki | 99.9 | **99.9** | 0.6 | 0.6 |
| bbc | 0.0 | **97.6** | - | 2.4 |
| claude | 99.3 | **99.3** | 0.4 | 0.6 |
| cnnlite | 98.9 | **98.9** | 0.2 | 0.3 |
| ddglite | 76.1 | **76.1** | 0.1 | 0.1 |
| example | 98.8 | **98.8** | 0.1 | 0.1 |
| github | 99.6 | **99.6** | 1.4 | 1.2 |
| google | 61.0 | **88.6** | 0.4 | 0.5 |
| guardian | 96.1 | **96.1** | 0.8 | 1.1 |
| hackernews | 94.4 | **95.5** | 0.8 | 0.7 |
| jquery | 99.2 | **99.2** | 0.2 | 0.2 |
| mdn | 99.2 | **99.2** | 0.3 | 0.3 |
| oldreddit | 26.3 | **26.3** | 10.9 | 0.1 |
| python | 97.6 | **97.6** | 0.2 | 0.2 |
| rte | 99.0 | **99.0** | 0.3 | 1.4 |
| stackoverflow | 98.6 | **98.6** | 0.3 | 0.3 |
| textfiles | 99.0 | **99.0** | 0.3 | 0.4 |
| wikipedia | 99.1 | **99.1** | 1.2 | 1.2 |
| wpblog | 99.7 | **99.7** | 3.7 | 3.5 |
| wpnews | 99.6 | **99.6** | 1.8 | 1.9 |
| youtube | 98.1 | **98.1** | 0.8 | 0.7 |

Most of the gain is one row. **bbc** ended 924 with a crash: a picture's entry pointed at a box that was gone (`html_rl_box_under`). 924 has loaded bbc before, so it comes and goes. 937 closed one such way, found by reading; whether it is this one is not proven. 964 loaded and left bbc 7 times without it. Without bbc the 20 other rows: 92.0 and 93.4, from google (61.0 to 88.6, its page differs from load to load) and hackernews. oldreddit blocks the browser (both).

**The first run of the day, on 963, had 0 for rte, guardian and stackoverflow**: a crash that 961 brought in, fixed in 964. After 964, 44 live sites were loaded and left under the address checker: no report but four int overflows in the layout, harmless.

## 2026-12-28 -- patch 970 against 964 (same Chromium pictures, 23:27 to 23:33)

Averages as the script prints them (sites that block the browser left out): 964 **97.4**, 970 **97.9**; over all 21 rows 92.8 and 93.4.

| site | 964 | 970 |
|---|---|---|
| archwiki | 99.9 | **99.9** |
| bbc | 97.5 | **96.6** |
| claude | 99.3 | **99.3** |
| cnnlite | 98.9 | **98.9** |
| ddglite | 76.1 | **76.2** |
| example | 98.8 | **98.8** |
| github | 99.6 | **99.6** |
| google | 79.8 | **89.0** |
| guardian | 96.1 | **96.1** |
| hackernews | 93.6 | **94.4** |
| jquery | 99.2 | **99.2** |
| mdn | 99.2 | **99.2** |
| oldreddit | 21.6 | **26.3** |
| python | 97.6 | **97.6** |
| rte | 97.7 | **97.7** |
| stackoverflow | 97.7 | **97.8** |
| textfiles | 99.0 | **99.0** |
| wikipedia | 99.1 | **99.1** |
| wpblog | 99.7 | **99.7** |
| wpnews | 99.6 | **99.6** |
| youtube | 98.1 | **98.1** |

**No gain is claimed.** The difference is google (79.8 and 89.0), whose page differs from load to load: the same 964 had 88.6 in the afternoon. hackernews and bbc (97.5 and 96.6) are live pages too, one load each. All other pages that load are within 0.1. No site crashed on either build. Units 965, 966 and 970 change selectors, the speed of sibling rules and a crash, none of which a first load of these sites shows.

## 2026-12-29 -- patch 975 against 970 (same Chromium pictures, 02:05 to 02:10, side by side)

Averages as the script prints them (sites that block the browser left out): 970 **97.5**, 975 **97.5**.

| site | 970 | 975 |
|---|---|---|
| archwiki | 99.9 | **99.9** |
| bbc | 97.5 | **97.5** |
| claude | 99.3 | **99.3** |
| cnnlite | 98.9 | **98.9** |
| ddglite | 76.1 | **76.1** |
| example | 98.8 | **98.8** |
| github | 99.6 | **99.6** |
| google | 79.7 | **79.7** |
| guardian | 96.1 | **96.1** |
| hackernews | 95.9 | **95.9** |
| jquery | 99.2 | **99.2** |
| mdn | 99.2 | **99.2** |
| oldreddit | 26.3 | **26.3** |
| python | 97.6 | **97.6** |
| rte | 97.8 | **97.8** |
| stackoverflow | 98.2 | **98.4** |
| textfiles | 99.0 | **99.0** |
| wikipedia | 99.1 | **99.1** |
| wpblog | 99.6 | **99.7** |
| wpnews | 99.6 | **99.6** |
| youtube | 98.1 | **98.1** |

**No site is worse, and no gain is claimed**: stackoverflow and wpblog differ by 0.1 to 0.2, one load each. Both runs ended without an error. oldreddit blocks the browser and Chromium alike. The two builds ran side by side for the first time (score2.sh), so load times of this run are not to be compared with earlier ones.

## 2026-12-29 -- patch 980 against 975 (same Chromium pictures, 05:59 to 06:04, side by side)

Averages as the script prints them (sites that block the browser left out): 975 **98.5**, 980 **98.0**. The difference is one site, google (99.9 and 89.8), and it is not the browser.

| site | 975 | 980 |
|---|---|---|
| archwiki | 99.9 | **99.9** |
| bbc | 97.5 | **97.5** |
| claude | 99.3 | **99.3** |
| cnnlite | 98.9 | **98.9** |
| ddglite | 76.1 | **76.1** |
| example | 98.8 | **98.8** |
| github | 99.6 | **99.6** |
| google | 99.9 | **89.8** |
| guardian | 98.4 | **98.4** |
| hackernews | 94.7 | **94.7** |
| jquery | 99.2 | **99.2** |
| mdn | 99.2 | **99.2** |
| oldreddit | 26.3 | **26.3** |
| python | 97.6 | **97.6** |
| rte | 99.3 | **99.3** |
| stackoverflow | 98.4 | **98.1** |
| textfiles | 99.0 | **99.0** |
| wikipedia | 99.1 | **99.1** |
| wpblog | 99.7 | **99.7** |
| wpnews | 99.6 | **99.6** |
| youtube | 93.9 | **93.9** |

**google.** The server sends two versions of its page: 3 of 24 fetched with curl have a shadow round the search box, the others a border, and all below it moves by a pixel or two. In this run Chromium and 975 got the usual one and 980 the other. In 24 further loads each, 975 never got it and 980 five times (three with the shadow, two smaller differences), so it was checked with saved pages: six of them, three of each kind, give the same picture to the pixel in 975 and 980.

**No gain and no loss is claimed.** Units 976 to 980 are about broken style sheets, rebuilds and memory, which a picture of a page's start does not show. stackoverflow differs by 0.3 (its list of questions changes). Both runs ended without an error. oldreddit blocks the browser and Chromium alike.

## 2026-12-29 -- patch 983 against 980 (same Chromium pictures, 07:47 to 07:52, side by side)

| site | 980 | 983 |
|---|---|---|
| **mean** | 97.5 | **98.5** |
| archwiki | 99.9 | **99.9** |
| bbc | 98.2 | **98.2** |
| claude | 99.3 | **99.3** |
| cnnlite | 98.9 | **98.9** |
| example | 98.8 | **98.8** |
| github | 99.6 | **99.6** |
| google | 80.4 | **99.9** |
| guardian | 98.3 | **98.3** |
| hackernews | 96.2 | **96.2** |
| jquery | 99.2 | **99.2** |
| mdn | 99.2 | **99.2** |
| python | 97.6 | **97.6** |
| rte | 99.3 | **99.3** |
| stackoverflow | 91.7 | **91.6** |
| textfiles | 99.0 | **99.0** |
| wikipedia | 99.1 | **99.1** |
| wpblog | 99.7 | **99.7** |
| wpnews | 99.6 | **99.6** |
| youtube | 98.1 | **98.1** |

**No gain and no loss is claimed.** Only google differs by more than 0.1: 80.4 in 980's run, 99.9 in 983's; the same build of 980 had 89.8 two hours earlier. Its server sends different pages (entry above). Units 981 to 983 are about components, freed memory and reads in a loop, which a picture of a page's start does not show. Both runs ended without an error. oldreddit and ddglite block Chromium.

## 2026-12-29 -- patch 994 against 983 (same Chromium pictures, 16:46 to 16:51, side by side)

| site | 983 | 994 |
|---|---|---|
| **mean** | 98.6 | **98.0** |
| archwiki | 99.9 | **99.9** |
| bbc | 98.1 | **98.1** |
| claude | 99.3 | **99.3** |
| cnnlite | 99.0 | **99.0** |
| example | 98.8 | **98.8** |
| github | 99.6 | **99.6** |
| google | 97.6 | **87.3** |
| guardian | 96.1 | **96.0** |
| hackernews | 96.2 | **96.2** |
| jquery | 99.2 | **99.2** |
| mdn | 99.2 | **99.2** |
| python | 97.6 | **97.6** |
| rte | 99.1 | **99.1** |
| stackoverflow | 98.1 | **97.7** |
| textfiles | 99.0 | **99.0** |
| wikipedia | 99.1 | **99.1** |
| wpblog | 99.6 | **99.7** |
| wpnews | 99.6 | **99.6** |
| youtube | 98.1 | **98.1** |

**No gain and no loss is claimed.** Only google differs by more than 0.4: 97.6 and 87.3. It sends two search boxes, one with a border and one with a shadow, two pixels lower; Chromium's picture has the first. Seven more runs each: 983 gave 92.1 to 99.9 and never met the second, 994 gave 82.3 to 97.6 and met it twice. The picture of 980 of 06:04 has the same second box to the grey value, so it is not of today's units. Units 984 to 994 are about events, forms and what a page does later, which a picture of its start does not show. Both runs ended without an error. oldreddit and ddglite block Chromium.
