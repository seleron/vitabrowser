# 28 — GitHub CPU-gap attribution via the unit-644 phase lines (Unit 652 spec)

**Status:** spec for the next speed unit (queue P1 item 5, doc 27: "Profile
the 48 s / 31 s GitHub CPU gaps with per-phase timers (parse/JS/rebuild/
paint) — instrument first, then fix the largest bucket").

**Corrected scope (2026-12-16 12:05Z):** the "instrument first" half of item 5
**already exists — unit 644** (`vb_phase.h` + `frontends/vita/js_platform.c`,
gate644). The core brackets parse / build / css / layout / rebuild / js /
paint / sched / idle / other with innermost-owns-clock accounting, and
`vita_phase_report()` (main.c:1368/1373/1376/1537) prints, per navigation:

```
DIAG [   2.185] phases load: 2137 ms = js 329, rebuild 3 (8 runs), layout 2,
css 5, build 0, parse 29, paint 14, sched 58, idle 1692, other 1 ms;
293 js entries; https://www.google.com/
```

(extracted from the u651 repro's own google.com load, 2026-12-16). Unit 652
is therefore **measurement + attribution, not new instrumentation**: run the
GitHub page, read the buckets, assign the 48.1 s / 31.3 s silent gaps (doc 27
R4) to phases. If a bucket is too coarse to act on (e.g. `js` needs to
separate the landing bundle from timer storms), that refinement is the
**fix unit's** job (653+), driven by what the attribution shows — not
pre-built.

## 1. Why this decides the next unit

Doc 27 R4: GitHub load = 128.4 s to Done with 48.1 s + 31.3 s of *silent
gaps between fetch events* (no network in flight — pure engine work), 9,169
`LIFE rebuild` events (6,930 one diagnostic), and a 420 s qjs DEADLINE abort
of the `landing-pages-*.js` bundle. Every current number is a *count* or a
*total*; the phase lines are the only thing that says **which phase owns the
gap**. The largest exclusive bucket is unit 653's target.

## 2. The run

### 2.1 Sim (first — it's the instrument bench)

Full `https://github.com/` load in the host simulator (same engine + Vita
frontend as the device; the `phases` lines are identical in format).
Standard repro scaffold (run dir + `ux0:data/VitaBrowser` + `netlog.cfg` off),
script: `ready <long>` → settle well past the DEADLINE abort → `quit`.
`VITA_SIM_MIN_MS` generous (the page's own JS runs past 420 s of *engine*
time; the sim wall clock is faster, but the run must cover load + 30 s
post-load so all three report points fire: `load`, `load so far`,
`30 s after load`).

Read from `ux0:data/VitaBrowser/netsurf.log`:
- `phases load: ...` — the load window (this is the 128 s attribution).
- `phases 30 s after load: ...` — post-load JS/rebuild churn (the page
  keeps running timers after Done; this is where a half-dead page bleeds).
- Cross-checks in the same log: `LIFE rebuild` counts (vs `rebuild (N runs)`
  in the phase line — they must agree, both count the local-change path),
  `qjs: DEADLINE hit` (confirm the landing bundle still aborts on this
  tree), `WORK reconvert` lines.

### 2.2 Device (run 48 — the verdict)

Same page, same readout, from the memory-card diag log. Sim numbers are the
hypothesis; the device is the measurement (doc 27 §4). Runs when the Vita is
in the user's hands for run 48 — the sim result lands first and shapes
run-48's script (which settle times, which extra page: the doc-27 §6 ask is
GitHub **+ m.youtube.com** on the network pass).

## 3. Expected outcome shapes (decide 653 from these)

| attribution | 653 target |
|---|---|
| `js` dominates the load window | the landing bundle: per-script breakdown of the `js` bucket (653 adds it, keyed to the script ids qjs already names in the DEADLINE line), budget/deadline work (doc 27 R3a) |
| `rebuild`/`layout`/`css`/`build` dominate | P1 item 6 directly — the rebuild-churn fix (≥75% target) comes first; the 9,169 LIFE events are its evidence |
| `sched`/`other`/unbracketed dominates | the event-loop/timer glue: the 400 ms reconvert debounce (macos9_reconvert), fetch polling cadence, idle handling |
| `idle` is large | not a bug — the page genuinely waits; then the gap is network/queueing after all and doc 27 R4's "CPU not network" gets re-tested on the device before any fix |

Record the attribution in doc 10 (unit 652 entry) with the exact `phases`
lines, and set the queue's next item to 653 = the table row that hit.

## 4. Explicit non-goals

- No new instrumentation in this unit (unit 644 ships it). No budget changes,
  no rebuild suppression, no deadline changes — 653+.
- No changes to the `LIFE`/`WORK`/`qjs` line formats.
- No device run in this unit if the Vita is not free — sim result + device
  script prep is a complete unit; run 48's device numbers are the follow-up
  confirmation (doc 27 §6).

## 5. Queue position

After Unit 651 (Google focused-mode search field — watchdog-owned as of
2026-12-16 11:55Z). Tree must be free (no in-flight 651 edits) before the
sim run so the buckets measure the current tree.

## 6. Sim run result (2026-12-16 15:07Z, Unit 652)

Run: `u652-measure` scaffold, `ready 300000` / `settle 120000` / shot /
quit, 137.7 s total, clean exit. Binary = the 13:51Z applytest build (it
carries the in-flight U651I redraw debug only — it does not touch the
phase brackets, so the buckets measure this tree).

**The phase lines** (`ux0:data/VitaBrowser/netsurf.log`):

```
DIAG [    10.513] phases load: 10461 ms = js 434, rebuild 114 (337 runs),
layout 27, css 1334, build 9, parse 42, paint 8, sched 1545, idle 6940,
other 2 ms; 482 js entries; https://github.com/

DIAG [    40.521] phases 30 s after load: 30008 ms = js 366,
rebuild 129 (279 runs), layout 170, css 1334, build 0, parse 0, paint
136, sched 58, idle 27805, other 6 ms; 746 js entries; https://github.com/

DIAG [   137.700] phases until quit: 97178 ms = js 15, rebuild 38
(3 runs), layout 0, css 318, build 0, parse 0, paint 5, sched 31,
idle 96737, other 30 ms; 13 js entries; -
```

Done fired at 10.460 s; host heap 131,457 KiB at Done.

**Cross-checks:**

- `qjs: DEADLINE hit`: **0**. The 420 s landing-bundle abort from run 46
  no longer happens on this tree.
- `WORK reconvert`: 0.
- `LIFE rebuild` lines: 1353 (10 sheet-change, 1343 local; 96 before the
  load line, 1257 after). The phase lines' run count (337 + 279 + 3 = 619)
  is a subset: the LIFE log also emits declined / no-op events that do not
  count as rebuild runs ("style attribute change restyles nothing" x25,
  "one layout for the batch" x43, "a change before the first box build,
  nothing to rebuild" x12, the sheet-change lines).
- Top why-strings: a block with generated content, built again (291);
  block subtree restyled, full layout (283 logged; the line's own
  counter reaches 326, first run 321,861 us); style attribute change,
  restyled in place (176); style attribute change as a class change (173).
- Observation for 653, not a finding: `css 1334` appears identically in
  the load and the 30 s windows — consistent with a full recascade per
  sheet change (the 10 sheet-change lines), not with 1.3 s of steady css
  work in each window.

**Attribution (table in section 3):** `idle` dominates both measured
windows (6940/10461 = 66.3% of load; 27805/30008 = 92.7% of the 30 s
window; 99.5% until quit). That is **row 4**: not a bug — the page
genuinely waits; doc 27 R4's "CPU not network" for the 48.1 s + 31.3 s
device gaps must be re-tested on the device before any fix. The largest
non-idle load buckets are `sched` 1545 ms (14.8%) and `css` 1334 ms
(12.7%) — row 3's event-loop/timer glue is the secondary candidate.
Rebuild is small (114 ms / 129 ms in the two windows): the rebuild-churn
fix (P1 item 6, >=75%) is **not** first from this evidence.

**Consequence for the queue:** 653 = the run-48 device verdict (doc 27
section 6: GitHub + m.youtube.com), re-testing the silent-gap attribution
on the Vita. Device is user-paced; the finalizer re-stages the run at
HEAD. Next sim-buildable unit: resume 651 (the in-flight U651I instrumented
build is already in place).
