# Fixes made in the generated iOS code (port these to the Unity project)

These were made while the Unity project was out of reach, by editing the IL2CPP C++ directly.
**The next export from Unity overwrites them**, so make the same changes in C# first.

## 1. AurFXLegacy.cs `EnableTimeRemap` (~line 204-230)
- Precomp branch: end key time/value = `max(in + 1/fps, min(SourceLen, max(l.outPoint, timeline.duration)) - 1/fps)`
  (was `max(in + 1/fps, min(l.outPoint, SourceLen))`). The end key sits on the last frame, as in AE,
  and turning remap off/on no longer shrinks the layer.
- Video branch: end = `max(endTime - 1/fps, in + 1/fps)` (was `max(endTime, in + 1/fps)`).

## 2. Layer.cs `RemapEnd` (~line 138-142)
- Return `lastKey.time + 1f / Mathf.Max(1, CompClock.Fps) - 0.0001f` (was `lastKey.time - 0.0001f`),
  so the last key's own frame is shown.

## 3. Layer.cs `InnerTime` (~line 169)
- Never round to whole frames: always return the exact remapped time (ignore `whole`).
  Rounding made slow parts of a remap repeat frames and kept Twixtor from blending.

## 4. AurFXiOSExport.cs per-frame loop (~line 92-108)
- At the top of each pass (before the `ExportFrame` loop), set `CompClock.Time/Fps` and call
  `RootComp.Evaluate(timeline.time)`, so Twixtor picks its two frames from this frame's remap.
- Pass limit `pass < 3` -> `pass < 24`.

## 5. AurFXTwix.cs `TwixMore` (~line 112-117)
- When the Twixtor effect has `ctxMode == 2`, test `Has(ctxA)` / `Has(ctxB)` (the pair it was
  actually fed) instead of recomputing the pair with `TwixPair`.

## Diagnostics
`AurTwixLog` / `AurTwixMark` in `AurPhone.mm` are now no-ops. The calls in the generated code
(TwixtorEffect.Render, export loop) go away by themselves when Unity regenerates it.
