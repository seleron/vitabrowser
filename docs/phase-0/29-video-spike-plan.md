# 29 — WS-G HTML5 video (H.264): feasibility spike plan (P2)

**Status:** spike plan, written 2026-12-16 ~12:30Z after a full-tree survey of
the video starting point. Roadmap item WS-G (P2, `docs/roadmap.md`): HTML5
video, scoped to H.264/MP4 only, feasibility spike first.

## 1. What the tree has today (surveyed, 2026-12-16)

- `content/handlers/image/video.{c,h}` (202 lines): a **GStreamer playbin2
  skeleton** from vanilla NetSurf — appsrc + playbin + TODOs, never finished
  upstream. GStreamer does not exist on Vita. **Dead code**, not wired into
  the Vita frontend.
- **No decoder of any kind** in the tree: no ffmpeg/libavcodec/h264/mpeg
  sources or build refs anywhere (full-tree survey).
- **No firmware media API surface**: `/home/seleron/vitasdk` is a custom
  SDK (sim + gdb + arm-vita-eabi toolchain) with an **empty psp2 header set**
  — no `sceMedia*`/`vshmediad`/`SceVideo` declarations, and none vendored in
  the repo.
- **Frame sink exists**: the Vita frontend renders through its own
  `frontends/vita/bitmap.h` + `window.h` abstraction — the same path the
  image handler blits JPEG/PNG through. Decoded frames have a place to land.

Conclusion: WS-G is **net-new decode capability**, not plumbing repair. The
question the spike must answer is *which decode path is real on this device*.

## 2. Candidate decode paths

| | A: firmware media engine (vshmediad, HW H.264) | B: userspace H.264 (libavcodec port, arm-vita-eabi) |
|---|---|---|
| perf | 720p+ trivial (dedicated HW) | 480p ~30fps plausible on A9; 720p marginal |
| unknowns | psp2 header set not in this SDK; firmware media context (npdrm app context) under HENkaku 3.65 — unverified | porting surface (libavutil/libavcodec armv7), memory budget, no HW accel |
| work to first frame | install psp2 headers, link firmware media lib, small driver | cross-build libavcodec, decoder glue |
| risk shape | binary all-or-nothing (SDK + context) | long pole but fully in our control |

## 3. Spike steps (ordered by cheapest-unknown-first)

1. **SDK probe (no device needed):** obtain the psp2 firmware header set for
   3.65 and land it in `vitasdk/include/psp2/`. If the media headers
   (`psp2/media/*`, `vshmediad`) exist for this fw, path A is alive; if the
   SDK for this fw predates/omits them, path A dies cheaply. (One day, no
   device.)
2. **Firmware context probe (device, folds into run 48):** on the Vita,
   confirm the media-engine context is reachable from our HENkaku app0
   (the media player's own app context). A 20-line C probe compiled against
   step-1 headers. If the context is granted, path A is green.
3. **Userspace decode probe (device, folds into run 48 if 2 fails;
   standalone otherwise):** cross-build a minimal libavcodec (h264 only,
   armv7), decode a 10 s 480p MP4 on-device, measure fps. If ≥ ~24 fps at
   480p, path B is green.
4. **Sink wiring (in-tree, decoder-independent — doable while 1–3 resolve):**
   replace the dead GStreamer skeleton with a `<video>` element path:
   decoded frame → `bitmap.h` blit, playback clock from the JS timer
   channel (the existing qjs timer infrastructure), no audio (P2 scope).
   Step 4 with a **test pattern** (generated frames, no decoder) proves the
   full page→screen path with zero decode dependency.

## 4. Verdict gates

- 1 green + 2 green → WS-G proceeds on **hardware decode**, 720p in scope.
- 1 or 2 fails, 3 green → WS-G proceeds on **userspace decode**, 480p cap
  documented.
- 1–3 all fail → WS-G demoted to P3 / parked with the evidence in doc 10.
- Step 4 (sink wiring) is worth doing regardless — it's the frame path the
  rest of the roadmap (and any future media) reuses.

## 5. Sequencing

P2 — after the P1 speed work (queue 652/653/…) lands its first fix. Steps 1
and 4 are tree/SDK-local and can interleave; 2 and 3 ride the next device
run (run 48) as extra script steps rather than a dedicated trip.
