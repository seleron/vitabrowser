# 28 — Per-phase timers: parse / JS / rebuild / paint (Unit 652 spec)

**Status:** spec for the next speed unit (queue P1 item 5, doc 27: "Profile
the 48 s / 31 s GitHub CPU gaps with per-phase timers (parse/JS/rebuild/
paint) — instrument first, then fix the largest bucket").

**Why this is a unit of its own:** doc 27 R4 established that the GitHub
slowness is CPU, not network: 48.1 s + 31.3 s of *silent gaps between fetch
events* (no network in flight — pure engine work), 9,169 `LIFE rebuild`
events per session (6,930 one identical diagnostic), plus a 420 s qjs DEADLINE
abort of the landing bundle. Every existing measurement is *count-based*
(rebuild lines, qjs script lines, per-frame paint ms). What is missing is the
one number that decides the next unit: **which phase owns the gap**. This
unit adds that. It is deliberately thin — instrumentation only, no fixes.
Unit 653+ fixes the largest bucket.

## 1. Phase model

| phase | definition | existing evidence |
|-------|-----------|-------------------|
| `parse` | wall time inside `html_process_data_inner` (hubbub feed → DOM) | none (only per-load totals) |
| `js` | wall time inside QuickJS execution: script runs + `macsurf_qjs_run_timers` pump | `qjs: DEADLINE hit` lines; per-heap pump count (macsurf_qjs.c:574) — no time |
| `rebuild` | wall time inside `html_reconvert_local_change` and the full reconvert (`macos9_reconvert` driver) | `LIFE rebuild` lines — per-call, no time |
| `paint` | per-frame plotter CPU (Vita) / draw time (sim) | **already measured**: `page_stats` frames + cpu/gpu ms (main.c:447), reported by `log_page_summary` |
| `unattr` | remainder: `load_total − Σ(exclusive buckets)` — event-loop glue, cache, timers, nothing else | the 48 s/31 s gaps, currently unattributable |

### 1.1 Exclusive time (nesting rule)

Phases nest: parse runs JS (script elements), JS runs rebuild (mutation
driven), rebuild runs paint (relayout → redraw). To keep the buckets a clean
partition, each clock delta is attributed to the **innermost** phase on the
stack at exit:

- `enter(p)`: push p, record t0 = vita_diag_ms().
- `exit(p)`: if stack top == p, delta = now − t0; `bucket[p] += delta`
  (exclusive); pop, t0 = now for the enclosing phase (its t0 is refreshed so
  it only counts time spent with it on top).
- `Σ exclusive buckets ≤ load_total` always; `unattr` = the rest.

Re-entrancy guard: stack depth cap 8; a push over the cap is ignored and
logged **once per page** (never per call — see logging policy below).

## 2. Design

### 2.1 Where the timer lives

`macsurf_diag.h` / the module behind it — the existing cross-module bridge
that `html.c` (line 103), `macsurf_qjs.c`, `macosurf_compat.c` and
`browser_window.c` already include. It compiles in both the sim build and the
Vita build, and it is the established home for exactly this kind of
engine-side diagnostic (the `MS LIFE` / `WORK reconvert` lines use the same
logging facility). No new include paths: `html.c` and `macsurf_qjs.c` already
have the header.

API (additions to `macsurf_diag.h`):

```c
enum msdiag_phase { MSDIAG_PARSE, MSDIAG_JS, MSDIAG_REBUILD };
void msdiag_phase_enter(enum msdiag_phase p);
void msdiag_phase_exit(enum msdiag_phase p);
void msdiag_phase_reset(void);                       /* nav start */
bool msdiag_phase_summary(char *buf, int buflen);    /* one formatted line */
```

- Accumulators: per phase `total_ms`, `calls`, `max_ms`.
- Wall clock: `vita_diag_ms()` (frontends/vita/diag.c:145) — already the
  established ms clock, present in both builds.
- Cost: 2 clock reads + a stack op per enter/exit. `vita_diag_ms()` is
  called on every frame summary today; the extra calls are microsecond-scale
  on A9 — negligible against 48 s gaps.

### 2.2 Instrumentation points (4, all in already-patched files)

| phase | site | notes |
|-------|------|-------|
| parse | `html_process_data_inner` (html.c:2539) enter/exit | the single feed entry; covers every chunk |
| js | script-run entry in `macsurf_qjs.c` (the `JS_Call` dispatch for page scripts) **and** `macsurf_qjs_run_timers` (macsurf_qjs.c:2587) enter/exit | two call sites, one file |
| rebuild | `html_reconvert_local_change` entry/exit + full-reconvert entry in the `macos9_reconvert` driver | the two paths the `LIFE` lines already prove are the hot ones |
| paint | **no new code** — `page_stats` already sums per-frame cpu ms; the summary line reports it from `log_page_summary` (main.c:445) | reuse |

### 2.3 The report line

One line per page, appended to `log_page_summary` (main.c:445, which already
fires on nav completion):

```
MS PHASES <page>: parse 1234ms x521(max 9ms) js 31204ms x88(max 2210ms)
rebuild 4980ms x1450(max 61ms) paint 210ms unattr 8100ms of 46150ms
top=js
```

- `x<N>` = call count, `(max Nms)` = worst single call — the call count
  cross-checks against the `LIFE` line counts (9,169 rebuild events on
  GitHub), the max single call pinpoints a monster call.
- `unattr` is a first-class output: if the gaps turn out to be unattributed
  event-loop time, that is itself the finding (and points at the queue/timer
  glue, not the four suspects).
- `top=` = largest exclusive bucket — the answer to "which phase to fix".

### 2.4 Logging policy (the unit-645 lesson)

One line per navigation, never per call. Per-call logging is how 6,930
identical lines burned flash writes and 7,160 lines in the simulator (unit
645, doc 27). The accumulators are the only per-call cost.

## 3. Verification plan

1. **Gate (sim, per-unit gate as always):** the gate page's autotest log
   shows an `MS PHASES` line; add it to the autotest expectations so a
   missing timer (regression) fails the gate. Sanity: `top` is one of the
   four phases; `Σ buckets + unattr == of` within ±1 frame.
2. **Measurement run (sim, live github.com):** full load; compare the four
   buckets against the known 48.1 s + 31.3 s silent gaps (doc 27 R4) and the
   420 s DEADLINE abort. Expected: `js` and/or `rebuild` dominate; `parse`
   small (static HTML); `paint` small (already measured low on static pages).
   If `unattr` dominates instead, the design note records that and the fix
   unit targets the event loop, not the four suspects.
3. **Device (run 48, when the tree and the Vita are free):** same page, same
   readout from the memory-card diag log — the sim numbers are the hypothesis,
   the device is the measurement (doc 27 §4: sim is not a substitute for the
   device verdict).

## 4. Explicit non-goals

- No fixes. No budget changes, no rebuild suppression, no qjs deadline
  change. Unit 653+ takes the largest bucket this unit identifies.
- No per-call logging. No new log files. No changes to the `LIFE` / `WORK`
  line formats (they stay for cross-reference).
- No core NetSurf API changes beyond the `macsurf_diag` bridge additions.

## 5. Queue position

After Unit 651 (Google focused-mode search field — owned by the watchdog
session as of 2026-12-16 11:55Z). The gate for 651 lands before this unit
touches the tree; if 651's fix itself changes rebuild/JS behaviour, the 652
baseline measurement runs *after* it so the buckets are measured on the
current tree.
