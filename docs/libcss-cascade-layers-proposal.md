<!-- IMPLEMENTED by patch 696 (2026-12-22), with a smaller design than the one
below: the rank lives in the unused top byte of the specificity, so prop_state
does not grow and css__outranks_existing still compares one integer; the source
rewrite leaves layer markers instead of the parser reading nested @layer blocks.
See "unit 696" in docs/phase-0/10-hardware-test-plan.md. Kept as the record.

Saved by the controller, 2026-12-22, from unit 681 (pi/layers, commit 9bb5688).
Unit 681 was NOT landed: its netsurf-side polyfill (selectors rewritten with
:not(#a#b...) boosts encoding the layer rank) gets GitHub's @layer cascade right
(CL681 16/16, GitHub visual 0.684 -> 0.830) but makes GitHub's css phase +53% at
load / +79% until quit, and boosting fewer rules cannot fix it (87% of GitHub's
rules need a boost). The branch pi/layers keeps the polyfill, its per-document
layer registry and its tests (CSS-cascade-layers.html, CSS-681-perdoc-*.html) for
reuse by a native implementation. This is the proposal for that implementation. -->

# Native @layer in libcss -- proposal (Patch 681, Review 2)

Status: proposal only. libcss is a shared library in this sandbox;
no libcss file was edited. The controller integrates libcss changes.
The netsurf-side polyfill in `content/handlers/css/css_rewrite.c`
(Patch 681, Review 2 selective boost) stays as the fallback until
this lands; with it, `CL681` is 16/16 and GitHub visual is 0.830,
but the css-phase cost on GitHub is still +53% (load) / +79%
(until-quit) against a no-@layer build, and +15% is not reachable
by boosting fewer rules (see REPORT.md "Review 2"). A native
implementation removes the `:not()` cost entirely and the frozen
step / late-sheet residuals below.

## Why native, not a better polyfill

`css_rewrite.c` rewrites every style rule's selector with a
`:not(#a#b#...)` boost encoding its layer rank. On GitHub
17,607 rules are rewritten, 15,318 (87.0%) still boosted after
Review 2's selective boost, because the lower layers contain
id selectors: any rule whose specificity is <= the lower layer's
maximum must be boosted, and most rules are. The fixed cost of
a `:not()` in a subject compound dominates (Review 1 microbench
`notes/mb5-*`/`mb6-*`); halving the boost size did not move the
css phase. Only not boosting at all -- i.e. comparing layer
rank natively -- removes that cost.

## Design

### 1. Parse `@layer` (no selector/text rewriting)

* `src/parse/parse.c`: `parseAtRule()` / `parseAtRuleEnd()` already
  emit `CSS_PARSER_START_ATRULE` / `CSS_PARSER_END_ATRULE` with the
  token vector. No new lexer work: `@layer` is an ATKEYWORD.
* `src/parse/language.c`: in the `CSS_PARSER_START_ATRULE` /
  `CSS_PARSER_END_ATRULE` handling, special-case the `layer`
  at-keyword:
  * prelude form `@layer a, b, c;` (terminated by `;`, no block):
    record the names, in order, in the sheet's layer-declaration
    list. This only fixes order; it creates no rules.
  * block form `@layer x { ... }`: push `x` (or the dotted
    join of the enclosing `@layer` stack) onto a parser-side
    layer-context stack; inner rules are parsed normally and
    tagged (below). Pop on `END_ATRULE`.
  * anonymous `@layer { ... }`: assign a synthetic, never-reused
    name for that block (e.g. an lwc_string `"\x01anon<N>"`),
    ordered by appearance.
  * malformed prelude (not an ident list): drop the block as
    today for unknown at-rules; do not abort the sheet.
* `@import ... layer(name)` / `layer(name1, name2)`:
  `css_rule_import` (`src/stylesheet.h`) gains the imported
  layer name(s). The imported sheet itself is parsed separately;
  at import-registration time (client: netsurf `css.c`) the
  name is recorded against the imported sheet (a `layer` field
  on `struct css_stylesheet`, or on the `css_rule_import` once
  the sheet is attached) so its top-level rules resolve as if
  wrapped in that layer. The imported sheet must not be
  relayered by a text pass.

### 2. Store the layer on each rule, resolve ranks at selection

* `src/stylesheet.h`: add `lwc_string *layer` (flattened,
  dotted, or NULL for unlayered) to `css_rule_selector`, and
  `lwc_string **layer_decls` + `uint32_t n_layer_decls` (the
  `@layer a, b;` statements, in sheet order) to
  `struct css_stylesheet`. Add a new rule type only if a
  `@layer` statement needs a node in `rule_list`; a sheet-level
  decl list is sufficient and simpler, since statements only
  fix order. (Check `src/stylesheet.c` destroy/free paths and
  `css__stylesheet_destroy` / rule cleanup for the new fields.)
* Do **not** assign a numeric rank at parse time. Sheets arrive
  in document order via `css_select_ctx_append_sheet()` /
  `css_select_ctx_insert_sheet()` (`src/select/select.c`), but
  a sheet may be parsed before an earlier-declared sheet
  finishes loading. Rank must be resolved against the whole
  context at selection time.
* `struct css_select_ctx` (`src/select/select.c`): add a
  layer-order table, built lazily on first selection for the
  context and invalidated on every sheet append/insert/remove
  (the three functions above already exist; hook them):
  walk `ctx->sheets` in array order; for each sheet, walk its
  `@layer` declarations and its rules' `layer` tags in sheet
  order; insert each name into the table, creating missing
  ancestors first and inserting a new name **immediately
  before its parent** (Cascade 5: sublayers precede parents).
  First appearance fixes position; re-mention is a no-op.
  Unlayered is not in the table; it is a sentinel rank above
  all layered ranks for normal declarations and below all
  layered ranks for `!important` (see below).
  Store `uint32_t layer_rank` per rule lazily in a small
  per-sheet cache keyed by the (sheet, layer string) pair, or
  resolve by lwc_string lookup in the table at each
  `match_selectors_in_sheet()` call -- the table is small
  (GitHub: 11 flattened layers); a linear scan is fine.
* `css_select_state` (`src/select/select.h`): add
  `int32_t current_layer_rank` (sentinel `CSS_LAYER_UNLAYERED`
  = e.g. `INT32_MAX`, or a separate `bool current_unlayered`),
  set from the matched rule's layer when
  `state->current_specificity` is set
  (`src/select/select.c:2663`, `match_selectors_in_sheet` /
  `match_selector_list`).

### 3. Compare layer rank in `css__outranks_existing`

`src/select/select.c:3562` `css__outranks_existing()` currently
compares origin, then importance, then specificity/seq
(`css__later_or_more_specific()` at :3551). Insert a layer
comparison **between importance and specificity**, only when
both the existing and the new declaration are author origin
and of the same importance (the branches that currently call
`css__later_or_more_specific`):

* normal declarations: higher rank wins; unlayered beats every
  layered rank regardless of specificity. If ranks differ,
  decide by rank and do not consult specificity.
* `!important` declarations: rank order **reverses** -- lower
  rank wins, unlayered loses to every layered rank.
* `prop_state` (`src/select/select.h:45`) gains a `layer_rank`
  field (e.g. `int32_t layer_rank`, -1 = unset; `prop_state`
  already stores `seq`, so one more field is in keeping).
  Record `state->current_layer_rank` into `existing->layer_rank`
  alongside `existing->specificity` at :3655.
* UA / user origins: no layers are expected; treat as
  unlayered on both sides so behaviour is unchanged. Inline
  styles (`CSS_ORIGIN_AUTHOR` inline, `css_select_style`
  `inline_style` path): treat as unlayered -- inline already
  wins by origin handling; keep the layer test author-only
  and inline ranks above layered for normal, below for
  `!important`, matching unlayered.
* `css__later_or_more_specific()` itself should stay a
  specificity/seq helper; add a separate
  `css__layer_outranks()` (normal vs !important) called from
  the two `css__later_or_more_specific` sites in the
  same-origin branch. `custom_properties.c` mirrors
  `css__outranks_existing` for custom properties (see its
  comments at :229/:2380): custom properties cascade by the
  same layer rules, so the mirror must take the same layer
  test, or `--*` set in a layer will outrank unlayered `--*`
  on specificity alone (this is exactly CR674 check 1's
  `var(--fgColor-default)` path).

### 4. Selector hashing / sorting

`select_from_sheet()` sorts selector hash chains by
specificity then seq (`src/select/select.c:2349, 2489`).
Layer rank must **not** be folded into that sort key for
matching order (rules of equal specificity must still be
visited in a deterministic order); the rank comparison in
`css__outranks_existing` is the only place it matters, and
it must run for every candidate, not just the last one
visited. Verify the hash chain visit order does not skip a
lower-rank rule after a higher-rank rule has set the prop:
`css__outranks_existing` returning false for the later,
lower-rank candidate must leave the existing value intact
(the current code already does this when it returns false).

## Files touched (libcss)

* `src/parse/parse.c` -- only if at-rule token handling needs a
  hook; expected: no change (START/END_ATRULE events suffice).
* `src/parse/language.c` -- `@layer` prelude/block handling,
  layer-context stack, tagging rules, `@import layer(...)`.
* `src/stylesheet.h`, `src/stylesheet.c` -- `layer` on
  `css_rule_selector`, decl list + import layer on
  `css_stylesheet` / `css_rule_import`, free paths.
* `src/select/select.h` -- `current_layer_rank` on
  `css_select_state`, `layer_rank` on `prop_state`.
* `src/select/select.c` -- layer-order table in
  `css_select_ctx`, invalidation on sheet add/remove,
  rank resolution at match time, `css__outranks_existing` /
  `css__layer_outranks()`.
* `src/parse/custom_properties.c` -- mirror the layer test.
* Tests: extend the existing libcss test suite with
  `CSS-cascade-layers.html`'s 16 checks (later layer beats
  earlier at lower specificity; unlayered beats layered;
  `@layer a, b;` fixes order; nested `a.b` before `a`;
  two sheets; unlayered in sheet 2 beats layered in sheet 1;
  `!important` reversal; anonymous layers; `@import layer(x)`).

## Netsurf side once this lands

Delete the `@layer` half of
`content/handlers/css/css_rewrite.c` (`macsurf__rewrite_layers*`,
`vb681_*`, the `layer_epoch` cache keying in `css.c` /
`hlcache` / `html/css.c` plumbing) and the `fixes273` `@layer`
flattening; keep `@supports` handling. The 681 test pages and
gate checks then test libcss directly. Expected: GitHub css
phase back to the no-@layer baseline (399 / 803 ms in the
Review 1 run), GitHub visual stays 0.830.

## Bounds carried over from the polyfill

* Layer count: the polyfill clamps ranks at 15; a native table
  has no such clamp (only memory).
* Frozen step / late-sheet residuals do not exist natively:
  rank is resolved from the whole context at selection time,
  not from the sheets known at rewrite time.
* `@import ... layer(x)`: only as good as the client recording
  the name at import registration; if the client drops it,
  imported rules stay unlayered -- log it, as the polyfill does.
