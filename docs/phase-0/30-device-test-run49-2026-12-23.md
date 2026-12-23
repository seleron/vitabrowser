# Device test run 49 -- 2026-12-23

Stack tip: `c903fa6` (patch 751). Gates green: gate737.log, gate751.log,
both exit 0. Built by `tools/build-vita.sh` from the clean committed stack.

## VPK identity

• `VitaBrowser.vpk` (VBRW00001, default budget) -- SHA256 `b0badabfdfccb32d`
• `VitaBrowser-ext.vpk` (VBRW00002, 365 MiB budget) -- SHA256 `ac9cfafae60dd1ef`
• `nsvita.elf` -- SHA256 `3aeb3e4b1a9872ddfde` (crash-dump symbols)

Full sums in `SHA256SUMS-run49.txt` beside the VPKs. Archive:
`~/vitabrowser-work/hwtest-2026-12-23-run49/` (VPKs, elf, reference-dumps,
pages, sim).

## What changed since run 48 (19 Dec)

• **742 -- calc() actually computes.** `calc()`, `min()`, `max()`, `clamp()`
  now evaluate in margins, padding, line-height, flex, grid, transforms and
  more (they were dropped or came out as 0). Division by zero is infinity,
  not a crash. *Headline check: a page with `calc()` sizing should lay out
  at the computed size, not collapse.*
• **737 -- float restyles no longer abort.** A block restyled into a float
  and moves (`appendChild`/`insertBefore`) mark the old parent for rebuild.
  *Headline check: pages that restyle floats on load (rte.ie consent banner
  pattern) should not crash.*
• **729 -- line-through over the glyphs.** (Also 723 sibling rules, 734
  word breaking across tags, 738/741 font-size maths, 745 load pacing,
  746 `var()` indexing, 751 GCC-15 build fix -- sim-gated only.)
• Not in this build: 731/732/724/725/747/749 (finished, not yet gated) and
  743/750 (unfinished) -- still in Claude's sandboxes.

## Run procedure

1. PC first: start `receive-results.bat` on the PC (Vita on the same Wi-Fi).
   It catches every launch into a fresh `results\net-<date>-<time>-<boot>\`.
   If nothing arrives, check `ux0:data/VitaBrowser/netlog.cfg` on the Vita
   first -- a stale pinned PC IP silently breaks receive.
2. Install the VPK and launch the app. Run the autotest, then the manual
   site list: bbc, oldreddit, wpnews, wpblog, google, github, youtube.
   Write up what you see by eye for the 742/737 headline checks above.

## Controls (from `frontends/vita/main.c` + `vita/input.h`, verified 2026-12-23)

Browsing: touch tap = click, drag = scroll; left stick = pointer, CROSS
clicks; right stick / D-pad = scroll; L / R = back / forward; SQUARE =
zoom; TRIANGLE = URL or text; START = home; CIRCLE = HUD.

Test functions, SELECT held with: SQUARE = autotest (all pages settled,
timed and dumped, network pages, interaction pass, font metrics, memory
probe; "AUTOTEST DONE" when finished); CIRCLE = dump the current page's
plot stream; CROSS = screenshot; TRIANGLE = memory probe; L / R = previous
/ next test page; START = quit.

## Results

`C:\Users\seleron\Desktop\VitaBrowser-hwtest\results\net-*` -- read the
FRESH `net-*` dir (Vita FTP caches stale files). A run is complete only
when the user says so.
