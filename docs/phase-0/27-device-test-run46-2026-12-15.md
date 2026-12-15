# Device test run 46 — 2026-12-15 — findings and priority reset

## What was tested

- **Stack tip:** `dcb6be2` (build `22d6255` base + 724 patches; Unit 639
  `639-netsurf-grid-abspos-child` — grid `align-content`/`align-items`/
  `align-self` for abspos children).
- `VitaBrowser-ext.vpk` (VBRW00002, **primary**): SHA256 `e31bb950b0c234…`
- `VitaBrowser.vpk` (VBRW00001, fallback): SHA256 `5fd0fe6f8abdfe79…`
- `nsvita.elf`: SHA256 `b2136331da9a1006…`. Full sums in
  `SHA256SUMS-run46.txt`.
- Receiver: `receive-results.bat` on 192.168.10.131; results in
  `results/net-20261215-210252-403a4cae` (autotest + BBC/reddit/HN) and
  `net-20261215-212710-91479766` (Google/GitHub/YouTube).
- Autotest started **manually** (hold SELECT, press SQUARE — the guide's
  auto-start claim was false; see the corrected run-46 guide on the GDoc).

## Headline verdict

**Zero rendering regressions; the browser's real-world ceiling is now
interactivity, not layout.** The full 721-page autotest completed all five
passes clean, and 28 of 32 comparable reference plots are byte-identical
(the 4 differences are data-dependent app-UI pages — history entries,
clip width — not rendering; the 4 NET pages have no reference by design).
Unit 639's grid plot is byte-identical to reference on hardware.

The manual tour of six real sites then showed the product is stuck one
layer up: **pages mostly render, but a large class of clicks does nothing,
and heavy JS pages (GitHub) take 2+ minutes and then die of the JS
deadline.** The load-time problem is CPU (JS execution + layout rebuild
churn), not network.

## Autotest regression (pass/fail, 18-page set × 5 passes)

| pass | config | gpu/frame | cpu/frame | page load avg |
|------|--------|-----------|-----------|---------------|
| A | boot clocks, stencil clip | 85 ms | 4 ms | 2421 ms |
| B | GPU 222, stencil clip | 16 ms | 3 ms | 1988 ms |
| C | boot clocks, CPU clip | 10 ms | 3 ms | 1936 ms |
| D | ARM 444 / bus 222 / GPU 222, CPU clip | 4 ms | 2 ms | 1653 ms |
| N | network pages, GPU 222, CPU clip | 3 ms | 2 ms | 2609 ms |

All interaction-pass pages (IN-*) executed: links, forms, searchfield,
downloads, history, settings, find, zoom, shadow-taps. `autotest.done`
present. No crash, no stall > 2 min on any page.

**Regression plots: 28 identical / 4 benign-differ / 4 no-reference.**
Unit 639 (L3-grid) verified on hardware.

## Manual site tour (user notes + receiver log evidence)

| site | load (log) | result |
|------|-----------|--------|
| news.ycombinator.com | **3.1 s** | clean; links, article, login all work. The benchmark of "good" |
| m.youtube.com | ~23 s | renders well; **search bar click does nothing**; Shorts = black screen + text, no video (expected: no video decode) |
| www.google.com | 14.8–14.9 s | renders well; **search submit crashed the browser** (session 1, log ends at the submit); session 2: search → bot `/sorry` page, CAPTCHA iframe never fetched (11 fetches total, no recaptcha host) |
| www.bbc.com | 34.5 s home / 26.9 s article | renders with photo/text placement issues; **top-left menu icon dead** (9 taps at page y≈211–231, no navigation, no event); one "form can not be submitted" |
| old.reddit.com | **68.2 s** | redirects to /login; very laggy to navigate; "email me a one-time link" button does nothing (JS button → `GADGET_BUTTON` no-op) |
| github.com | **128.4 s** | top bar only; **landing-page JS hit the 420 s deadline and was aborted** (`MS qjs: DEADLINE hit, aborting script`, stack in `landing-pages-*.js`); menu icon → "button can not be activated" |

## Root causes (evidence-backed)

### R1 — `GADGET_BUTTON` dispatches nothing (the #1 interactivity hole)

`content/handlers/html/interaction.c:1466`: a plain `<button>`/
`<input type=button>` click sets a status string and **stops** — no click
event reaches the page JS. Every site that drives its UI with JS buttons
is affected: BBC menu, GitHub menu, YouTube search, reddit email-link.
This is why "the page renders but nothing happens" is the dominant
failure the user sees.

### R2 — form submission gives up when the form isn't associated

`interaction.c:1356–1381` already carries the VitaBrowser patch that
re-associates script-inserted controls (`vb_form_for_node`) — it works for
the React login case, but when it fails the control reports "form can not
be submitted" (BBC, YouTube search). The fallback search needs to be
wider (nearest `<form>` ancestor in the DOM, not just the association
map).

### R3 — heavy JS pages die of the deadline, then stay half-dead

GitHub's landing bundle ran past the 420 s qjs budget and was aborted
mid-`init()`. The page is left half-initialized: network "Done" at
128 s, JS dead, buttons inert. Two separate problems: (a) the budget is
per-task and a legitimate 2-minute page loses; (b) after the abort the
frontend does nothing to make the partially-built DOM usable.

### R4 — slowness is CPU, not network

GitHub: **48.1 s** and **31.3 s** silent gaps between fetch events (no
network in flight — pure engine work), plus **9,169** `MS LIFE rebuild`
events in the whole session, 6,930 of them the same diagnostic
("a structural rule's context is not this parent") — the conservative
rebuild path is firing far more often than the rule changes that need it.
Google: 106 fetches in 17 s with a 6.7 s processing gap. BBC: 34.5 s for a
page whose fetches are fast — same pattern. **Prioritizing "load speed"
means prioritizing JS execution cost and layout-rebuild churn.**

### R5 — the Google search crash (session 1) is undiagnosed

Log ends at the submit (t≈1415 s), no assert, no `psp2core-*.psp2dmp`
recovered. Session 2's identical action lands on the bot page instead, so
the crash is input/state-dependent. **Top repro target** — needs a
controlled repro and a dump kept on the Vita.

### R6 — bot detection is a wall for search-class sites

Google serves `/sorry` + recaptcha to this client. The CAPTCHA iframe
never fetched (11 fetches, no recaptcha host) — likely the iframe's JS
never ran. Even if it did, passing recaptcha is out of scope; treat as a
known limitation and optimize for sites that don't bot-gate.

## Updated development priorities (owner directive 2026-12-15)

**"Render and interact with critical stuff first. Then load speed. Then
efficiency."**

### P0 — Interaction (critical pages usable end-to-end)

1. **U-next: `GADGET_BUTTON` must dispatch a DOM click to page JS**
   (fire the click event on the button node, mirror what
   `GADGET_SUBMIT`/link clicks already do). Acceptance: BBC top-left menu
   opens its drawer; GitHub top nav menu opens; YouTube search button
   submits; reddit "email me a one-time link" triggers its fetch. This
   single fix addresses 4 of 6 manual-tour failures.
2. **Widen the form-association fallback** in `GADGET_SUBMIT` (nearest
   `<form>` ancestor walk). Acceptance: BBC forms and the YouTube search
   form submit; "form can not be submitted" disappears from the tour.
3. **Google-search-crash repro + dump**: scripted repro (load google.com,
   focus search, type, submit) in the sim and on device; if it reproduces,
   capture `psp2core-*.psp2dmp` + ELF and triage before anything else
   touches the fetch/JS path.
4. **After a JS deadline abort, keep the DOM interactive**: re-run the
   click-dispatch path (P0.1) so partially-built pages remain usable
   instead of inert.

### P1 — Load speed (critical pages under 10 s)

5. **Profile the 48 s / 31 s GitHub CPU gaps** with per-phase timers
   (parse / JS / rebuild / paint) — first instrument, then fix the biggest
   bucket. HN at 3.1 s proves the target is reachable.
6. **Cut `MS LIFE rebuild` churn**: 6,930 identical "structural rule's
   context" rebuilds per session is the over-eager-conservative signal.
   Tighten the sibling/context invalidation so rebuilds track actual rule
   changes. Target: ≥75% reduction on the GitHub page, measured in the
   autotest log.
7. **BBC + old.reddit under 15 s**: after 5–6 land, re-measure; expect a
   large share of their 34/68 s to vanish with the rebuild + JS work.
   Remaining gap → per-resource accounting (fonts, images) on the same
   timers.

### P2 — Efficiency (headroom for P0/P1 to compose)

8. Heap at Done: 90.4/109.2 MiB (Google), 91.7/92.8 MiB (GitHub) — fine on
   the 288 MiB ext VPK, but track the trend each run; alert in the
   autotest when > 85% of the arena.
9. Keep the llcache budget (heap/8) behavior from units 489/490 intact;
   no new per-fetch copies (watch the unit-478 regression).
10. Image placement fidelity (BBC "photo/text location issues"): after
    P0/P1, do a dedicated image-box pass — measure against the reference
    plot set, not by eye.

### Out of scope (recorded, not dropped)

- **Video playback** (YouTube Shorts black screen): no decode path exists
  on the Vita for this workload; explicitly out of phase 0.
- **CAPTCHA/bot-gate passing** (Google recaptcha): out of scope; the goal
  is "don't crash, degrade gracefully to the bot page".
- **Passing heavy-SPA sites fully** (GitHub interactivity beyond the top
  bar): R3 + P0.4 get the page usable; full SPA parity is not a phase-0
  goal.

## Next device test (run 47) checklist

1. P0.1/P0.2 units landed; sim gate green on the IN-* interaction pages
   (they now exercise real buttons and forms).
2. Add to the autotest: a **click-verification** step per IN page — assert
   the click produced a URL change / DOM change, not just that the click
   was delivered (catches the "button no-op" class in CI, not on hardware).
3. Add GitHub + m.youtube.com to the **network pass** (currently 2 pages)
   so the 128 s / 23 s numbers are tracked run-to-run in `pass N summary`.
4. Keep `receive-results.bat` running before launch; start the autotest
   with SELECT+SQUARE; on any crash keep the `psp2core-*.psp2dmp`.
5. Re-run the six-site manual tour unchanged (BBC, old.reddit, HN,
   Google, GitHub, YouTube) — same notes format — so the before/after is
   directly comparable.
