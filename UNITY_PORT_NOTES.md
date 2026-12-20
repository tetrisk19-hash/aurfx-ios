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

## 6. TwixtorEffect.cs `Render`, two-frame blend (~line 160) + AurFXTwix.cs `FeedTwixtor`
- During export only (`FeedTwixtor(export: true)`), when both frames are present and
  0 < blend < 1: build the in-between frame with the RIFE model instead of the flow shader:
  `rife ??= AiRife.Create(w, h)` (keep it and three `rife.Frame()` textures cached per size),
  `rife.Grab(tex[a], fA); rife.Grab(tex[b], fB); rife.Between(fA, fB, blend, fMid); Graphics.Blit(fMid, dst); return;`
- If `AiRife.Create` returns null (device can't run it), keep the flow shader.
- The editor preview uses RIFE too (fix 10 below).

## 7. Comp panel title / comp header: shorten long names
- In `BuildPanel` (panel title from the layer name) cut names longer than 18 characters to
  17 + "…"; in the comp info header (`CompPathName(...)`) cut at 26 characters the same way.
  This keeps long layer names from pushing the panel's X button off to the side.

## 8. Comp auto-fits its clips (called at the start of `AutoSaveTick`)
- 0.4 s after the last edit (`lastChangeT` changed), when not playing, not exporting, and at
  the root comp (`compStack.Count == 0`): take the largest `outPoint` (< 1e8) of the media
  layers (videoSource, precomp, audio, or a non-empty imageUrl). If it differs from the comp
  duration by more than half a frame, call `SetDuration(thatValue)`. Run once per `lastChangeT`.
- The automatic fit keeps the timeline zoom: it saves `viewSpan`/`viewStart` before `SetDuration` (which resets them
  to fit-all) and puts them back (start clamped to the new length), then `BuildRuler` + `UpdateZoomUI`.

## 9. AurFXPanels.cs `Gate` (~line 968): export preview scrub bar
- The direction check `|dx| > |dy| * 1.2` gave diagonal drags to the page scroll. Skip that
  check when `gateCtrl.parent == seeBar` (the export preview scrub track), so a drag that starts
  there always scrubs.

## 10. TwixtorEffect.cs `Render`: RIFE in the editor preview too
- Use RIFE whenever both frames exist (`V_0 >= 0`, `V_1 >= 0`, different) and 0 < blend < 1, for
  ctxMode 2 (export or paused preview) and ctxMode 1 (preview playing). Same frames/blend as the flow shader.
- Keep two cached models: full size (export + paused preview) and a small one for playback.
  Playback: Blit both frames to small RTs (start at 0.5x size), RIFE there, Blit the result to dst.
  Track the time between calls; if it stays above 1/14 s for ~1.5 s, step down 0.5x -> 0.34x -> 0.25x ->
  off (flow shader). Dispose the old AiRife when its size changes.

## 11. AurFXKeys.cs flow editor: Auto Jugg behind the "jugg shake" graph preset
- Tapping the built-in "jugg shake" preset card (`DisplayClass605_3.b__24`, Assembly-CSharp__4.cpp) opens a
  menu: "Auto Jugg: selected clip", "Auto Jugg: all clips", "Just apply the graph" (the old tap), Cancel.
  Each option is a copy of the card's closure with a marker name, run through `b__27` (normally Delete).
- `AurJuggRun` (Assembly-CSharp__1.cpp, before `ApplyHit`), per video/precomp clip:
  1. Raw video clip: Twixtor (Frame Number mode; Frame Num keyed 0 at the clip's in point and the last
     frame at out - 1 frame; Input Frame Rate 20 with In FPS is Out FPS off; Contrast/Edge Enhance;
     Motion Weighted Blend; Inverse w/ Smart Blend), then `PrecomposeSelected`.
     Already a precomp: inner video clips without Twixtor get the same Twixtor.
  2. Time remap on (start + end keys, end on the last frame), "warp" graph on every segment.
  3. Adjustment layer "Jugg Shake" from 3 frames before the clip to its end, with S_Shake:
     Amplitude 0 (in - 3 frames), 1-2 (in), 0 (out - 2 frames, or in + half the clip when it's longer than 1 s);
     "jugg shake in" graph on the first two keys, "jugg shake" on the last two.
     Random Seed, Frequency 3-4, X/Y 250-350 px and Z 50-100 px (divided by the comp width, the app's unit).
- The old `ApplyHit` version was removed: no button calls `ApplyHit`.

## 12. Lag fixes for the RIFE Twixtor preview, and the S_Shake seed
- Paused preview: the editor redraws every 0.1-0.5 s, and each redraw ran full-size RIFE again for every
  Twixtor layer. `AurTwixRifeCached` (Assembly-CSharp__11.cpp) keeps each layer's last RIFE frame (up to 6
  layers) and reuses it while the frame ids (`TwixtorEffect.id`) and position match. A new paused frame within
  0.3 s of the last one (scrubbing) uses the small model, and the next redraw shows the full-size frame.
- Playback: the slowdown check measured the time between calls, which is ~0 between layers drawn in the same
  frame, so it never stepped down. It now measures once per `Time.frameCount`, steps down after 0.6 s below
  20 fps, and starts at 0.34 scale.
- S_Shake `RandComp`: `seed * 17.31 * 131.7` with seeds in the thousands loses float precision and the shake
  goes flat/wrong; the seed is wrapped with `fmodf(seed, 1000)`. Auto Jugg picks seeds 0.000-1.000 like
  Sapphire in AE.
- Model pool (`AurRifeGo`, 3 models kept by size, least recently used replaced): with one full-size and one
  small model, clips of different sizes (and scrub vs playback scale) rebuilt the model on almost every frame
  (reloads the weights, reallocates every buffer): very slow export, freezes, and likely the crashes.
- Scrub detection fixed: it now only counts a *different* frame requested within 0.3 s; before, the redraw
  every 0.12 s counted as scrubbing forever, so the paused preview never got the full-size frame.
- `AurJuggRun` ignores repeat taps within 1 s of the last run (taps queued while the app was busy).

## 13. S_Shake Seed like AE, Auto Jugg re-run
- S_Shake Seed: 0-1, default 0.123 (Sapphire style). The shake math uses seed x 1000; a seed above 1 (old
  0-100000 projects) is read as before and, unless keyframed, rewritten once to N/1000 so the shake is unchanged.
  `AurFXController.Fmt` shows a 3rd decimal for values under 1 when needed.
- Auto Jugg on a clip that already has its "Jugg Shake" adjustment layer (same in/out) re-randomizes that layer
  instead of adding another; Twixtor/precomp/time remap were already skipped when present.

## 14. Fill snap leaving top/bottom bars
- `PictureRect` took the clip's shape from its current texture and fell back to the full frame when there was
  none (frame not decoded at that moment, often the clip inside a precomp), so Fill snapped to scale ~1 and left
  bars. It now remembers each layer's last known texture size (128 layers) and uses that.
- `FillRect` on a precomp uses the inner clip's rect; it now also multiplies by the inner clip's own scale, so
  Fill on a jugg precomp of an already-filled clip doesn't zoom twice.

## 15. Layer menu: Copy / Cut / Paste Layer, Un-precompose
- Added after "Duplicate" in `OpenLayerMenu` and `QuickLayerMenu` (`AurLayerMenuItems`, Assembly-CSharp__1.cpp).
  Each row's Action is a stand-alone `DisplayClass605_3` with marker "\x01L<op>" and the layer index in ff.Item2
  (`AurMenuAction`, Assembly-CSharp__4.cpp); `b__27` -> `AurJuggPick` -> `AurLayerCmd`.
- Copy: `ProjectIO.Snapshot` of a temporary comp holding just that layer (nested precomps come along), kept in a
  rooted string, so it pastes into any comp or project. Cut = Copy + `DeleteSelected`.
- Paste: `ProjectIO.FromSnapshot` into a scratch Timeline (the comp's length/fps/size/markers stay), layers
  inserted above the layer the menu was opened on; one undo step. Times are kept as copied; parenting is dropped.
- Un-precompose: the precomp layer is replaced by its inner layers in order, shifted by
  `InnerTime(in) - in` with `ShiftLayer`; the precomp layer's own effects/time remap/transform are dropped.

## 16. Auto Jugg end key + export scrub bar scroll

- Auto Jugg shake end key is now counted in whole frames from the clip start: 0 at 2 frames before
  the end (clips over 2 s: about half the clip). It is at least 1 frame after the start, so it can never
  merge with the start key on short clips. The shake layer is stretched to hold the end key, a missing
  end key is re-added, and "jugg shake" always goes on the last two keys.
- Export preview scrub bar: while a finger is on it (and ~2 s after lifting) the enclosing ScrollView's
  offset is pinned every frame (AurPinStart/Tick/End in `Assembly-CSharp__1.cpp`, hooked from GateBegin,
  Update and the drag router), so a diagonal drag no longer scrolls the page. The Gate check now walks
  ancestors to find the bar.
- Real cause of the missing end key: precomp layers have outPoint 1e9 ("runs forever"), so the end key
  landed at ~53,000,000 s. Auto Jugg now takes the clip end from the precomp's inner clips (capped by
  the comp's duration) and re-uses/fixes shake layers left open-ended by the old bug.

## 17. Slow export

Exports yield every frame and move `timeline.time`, so `Update` redrew the editor preview at each
export frame; since the preview uses RIFE for Twixtor, every export frame ran RIFE twice (the preview
copy missing the cache each time). `FeedTwixtor` now sets `g_aurTwixPreviewBusy` for editor redraws
while `exporting`, and `AurTwixRife`/`AurTwixRifeCached` skip RIFE then (flow shader for the hidden
preview). The export's own Twixtor frames still use full-size RIFE.

## 18. Auto Jugg high freq

The jugg shake card's sheet adds "Auto Jugg high freq: selected clip / all clips" (markers `\x01JH`,
`\x01JI` → `AurJuggRun` modes 3/4). Same as Auto Jugg but S_Shake Frequency is random 7.5–8.5 and the
Overall Amplitude start key is 2–3 instead of 1–2.

## 19. Export reads big videos in order; clean startup logo

- `AurStill` (AurPhone.mm) gave every exact frame request to `AVAssetImageGenerator` with zero tolerance:
  each one decodes from the previous keyframe at full size (~10 s per export frame on big clips). Now
  requests that move forward (export, remap playback) go through one `AVAssetReader` on a video
  composition (rotation + size like `AurReel`) that reads on through the file, keeping the current, next
  and two previous pictures. Backward jumps / far jumps restart the reader; random scrubs still use the
  generator; any reader failure falls back to the generator for good.
- Logo: `Resources/AurFX/logo` (RGBA32, 2304x1080, 4x5 frames, in `resources.assets.resS` at offset 0)
  redrawn as a white Inter Bold "AurFX" that fades/settles in while a thin line draws under it. Home shows
  the last frame and no longer loops the animation; the opening cover is #121212.

## 20. AuraFX rename, new logo, export frame fight

- **Name**: the app shows as AuraFX (Info.plist display name, permission texts, in-app messages,
  IPA name). The bundle ID `com.aurfx.app`, the `.aurfx` project extension and the `AurFX/`
  resource paths stay, so installs update in place and old projects open.
- **Logo**: `Resources/AurFX/logo` is now 2304x2160 RGBA32, a 4 x 10 grid of 576x216 frames
  (40 frames). The header in `resources.assets` (path_id 91) was patched in place (height, image
  size, stream size); the pixels are at offset 0 of `resources.assets.resS`, bottom row first.
  `OpeningLogo` plays them at 40 fps, moves up from 1.05 s and lands at 1.9 s; the home logo
  shows frame 39. The mark is the Varela Round "A" with a blue crossbar; the icon matches.
- **Export**: while exporting, `Update` skips its per-video preview sync. It asked the same
  clips for other frames (Twixtor stills, scrub, seek) so the export's frame was rarely ready
  and each frame waited out the 300-frame guard (about 10 s a frame).
- **Export, plain video layers**: every video layer now gets its frames from the in-order reader
  (`SeekForExport(..., oneByOne: true)`). Plain layers used the VideoPlayer, which seeked for each
  exported frame. Hidden video layers are skipped (they drew nothing but were still waited for).
  A live readout toast shows seconds per frame, AI time, video wait and stuck frames every 3 s.
- **Export passes**: each frame repeats up to 24 passes while `TwixMore` says a Twixtor layer still
  lacks its two frames. It checked every Twixtor layer in the project, including hidden ones and
  clips outside their in/out, which never draw and never get frames, so every frame ran all 24.
  `TwixtorEffect.Render` now records the effects drawn in the current pass (`AurTwixDrawn`,
  pass id bumped at each pass start) and `TwixMore` only waits for those.
- **Export paused notification**: `AurExportState(on, progress)` (AurPhone.mm) is called every
  frame from `AurExportWatch`. Leaving the app during an export posts a local notification
  ("Export paused … at N%"); it is removed when the app comes back. Permission is asked at the
  first export. `UserNotifications.framework` was added to the Xcode project next to Speech.
- **Instant cached frames**: `AurStill ask:` answers at once when the picture is already decoded
  (the last few frames), and `Still` shows it in the same call, saving a frame of waiting per pass.
- **Same-picture frames skip RIFE**: before the AI in-between, `AurSameFrames` shrinks both
  Twixtor frames to 128x72 and compares them; if no channel differs by more than 2 (black,
  frozen or duplicate frames) frame a is copied straight through and RIFE is not run.
- **Export log**: while an export runs, `Documents/AuraFX_export_log.txt` (Files app) lists per frame
  what each video asked for (`E`/`V` lines), what the frame reader returned (`S`/`G`/`H`) and the
  Twixtor pairs (`T`). It is rewritten by each export.
- **Stale export frames**: four failed stills while editing (`scrubFails >= 4`) moved a video to the
  video player for good, and in an export that player kept showing one stale frame (clip 1 stuck on
  frame 462; earlier, clip 2 showing another part of its file). The export now resets `scrubFails`
  for every video when it starts, so all of them use the frame reader.
- **Export scrub bar, touch**: `BindDragSlider`'s PointerDown ignored a touch until the drag router
  set `on` (after a level enough move), so the page's ScrollView scrolled first. For the export
  preview bar (`AurSeeOwns`, the controller kept in `g_aurSeeCtrl` by `BuildSee`) a touch now takes
  the mouse path: jump to the finger, capture the pointer, stop propagation. The page never sees it.
- **Longer opening**: the 40-frame logo swipe plays at 30 fps (1.33 s), the full logo holds until
  2.3 s, moves up to the home spot over 1 s and lands at 3.35 s (was 40 fps, move at 1.05 s, land 1.9 s).

## 21. Export survives leaving or closing the app

- `AurVideoExporter.mm` (now ARC) writes the video in parts under Application Support/AuraFXExport.
  The open part is finished on WillResignActive / DidEnterBackground (inside a background task) and
  every 240 frames; the next frame opens a new part. Finished parts are listed in `resume.json`
  (key = project name, a hash of Documents/**/<name>.json, size, fps, codec, bitrate; total output frames).
- `AurExpResumeFrom(totalOutFrames)` (called where the export loop sets f = 0) returns the output
  frames already written by an unfinished export of the same, unchanged project; the loop starts at
  the matching comp frame (`f`, `done`, `sent`, readout). srcAcc now starts from the frame's own time.
- `AurExpStop(0)` closes the last part and joins the parts (AVMutableComposition, passthrough export);
  a cancel deletes the parts. Frame readers (`AurStill wake`) restart after the app comes back.

## 22. Preset audit: Directional Blur direction
- Audit of all 1002 built-in presets against the effects: every preset key maps to a parameter (S_Shake axis
  names and "Color N R/G/B" are built by helpers; kit effects take their names in KitEffect's cctor lambdas).
  Angle conventions checked: Drop Shadow (via LayerStyles.Behind, 135 = down-right) and Linear Wipe match AE.
- Directional Blur was the one that was wrong: the bundled presets store Direction a quarter turn off (x shakes,
  x slides and "x directional blur" say 0, y ones say 90) while the shader, like AE, blurs vertically at 0.
  `AurAeFix` (Assembly-CSharp__1.cpp, called from ApplyAeNow on each plain value) adds 90 to it, except for the
  two Cyxfilms x/y blur presets that were already stored the AE way. Layers that got a preset before this keep
  their old value; re-apply the preset to fix them.
- Known approximations left as they are: S_TextureFlux/Spots/Cells/ChromaSpiral are simple kit stand-ins
  (8 presets) and ignore their colour/frequency/seed values.

## 23. Lighter idle preview
- `EnsureOutput`: when not exporting, the preview target is capped at the screen's pixel size
  (min(Screen.w/compW, Screen.h/compH), only when below 1). Effects scale with the target size, so the look
  is unchanged; export still renders full size.
- `Update`: the idle re-render that picks up late video/RIFE frames (every 0.12 s with retimed layers, 0.5 s
  otherwise) backs off to every 2 s once nothing has changed for 3 s.

## 24. Preset fixes: squashed keyframes, twitch, fisheye, ripple

- **Squashed keyframes** (`AeKeys` / `AeSpan` in `Assembly-CSharp__1.cpp`): some imported presets have every key within 0.025 s, so they snapped instantly. The fix spreads those keys 2 frames apart (4 frames apart when there are only 2 keys) at 30 fps. Affects 22 presets, including the sukefx zoom in/out, slides, skew shake and fisheye.
- **Twitch** (`TwitchEffect_Render`, `__11`): the time is stepped (8–30 Hz from Speed) and slide is ×3, so it jumps in discrete random hits instead of a soft wobble.
- **Fisheye** (`SFisheyeEffect_Render`, `__11`): a pre-scaled blit plus the inverse amount. The center now magnifies and the corners stay fixed; negative values pinch.
- **BCC Ripple Dissolve** (`KitEffect_Render`, mode 13, `__10`): Height ×0.3, so the ripples stay smooth instead of folding into noise.

## 25. Stability and preset ranges
- `EffectParam_ValueAt` (`__7`): a NaN, infinite or larger-than-1e30 value (from a key or an expression) falls back to the static value, so a bad value can't turn the frame black.
- Constructor ranges were widened where presets went past them: 4-Color Gradient points ±20, S_Shake Seed up to 10, Optics Compensation FOV ±2, Deep Glow Threshold 0–1000, CC Lens Size 1–1000, Motion Tile Center ±20, Transform Skew Axis ±36000, Fractal Noise Scale min 1.
- `SShakeEffect_RandComp`: old-seed migration now only applies at seed ≥ 10.

## 26. UI and timeline
- Startup swipe (`__3` OpeningLogo): starts 0.75 s after launch at 22 fps, so the app fade-in no longer covers half of it.
- Playhead follow (`UpdatePlayhead`, `__1`): while playing, the timeline scrolls so the playhead stays centered.
- Composition Settings (`PanelComp`): size buttons 1920×1080, 1080×1920, 1440×1080, 1080×1080, 1080×1350, 3840×2160 and Swap W↔H. They use DisplayClass1003_0.b__6 with `ar = -(w*4096+h)`.
- Scale W / Scale H (`Layer` ctor `__8`, `Composition_Inverse` `__7`, `BuildTwirlRows`): separate width/height scale on top of Scale, like AE.
- Fill snap (`AurNoBars` in `__1`): samples the clip at 96×96 and trims black bars before filling.
- Export preview bar: `GateBegin` and BindDragSlider lock page scrolling as soon as the finger lands on it (`AurSeeLock`), like the other sliders.

## 27. Split Scenes
- `AurPhone.mm` `AurScenesStart` / `AurScenesPoll`: reads a 48×27 frame grid on a background thread and marks a hard cut where the colour histogram and pixel difference jump well above the recent average.
- `__1` `AurSceneBegin` / `AurSceneTick` (from `TimelinePanTick`): splits the selected clip at each cut via `DuplicateAt`. The button is "Split Scenes" in the layer panel; Undo takes it back.

## 28. Text effects
- `AurTextFx` (`__1`): keyframes the layer at the playhead. Aggressive: Stretch In, Slam, Flicker, Shake Hit, Squash Pop, Drop In, Stretch Out, Glitch Jump. Soft: Soft Rise, Soft Zoom, Swing In, Blur Fade, Breathe, Fade Out, Float, Pulse Beat. Buttons use DisplayClass1003_0.b__6 with `ar = -(k+1)/1000`.
- "Next word here" (k = 50): a "Word Reveal" text animator (opacity 0) whose Range Start steps one word forward, with hold keys, each time it is tapped.

## 29. AI beat detector
- Model: "Beat This!" small (Foscarin, Schlüter, Widmer, ISMIR 2024; MIT licence, github.com/CPJKU/beat_this), checkpoint `small0`.
  Its weights are exported to fp16 in `Data/Raw/AuraFX/beatnet.bin` (4.2 MB, format `ABN1`: count, then per tensor name, dims and fp16 data; the `model.` prefix is dropped, as are BN counters and rotary freqs).
- `Libraries/Plugins/iOS/AurBeatNet.h`: a C++ port of the whole pipeline.
  - Log-mel spectrogram: 22050 Hz, FFT 1024, hop 441, 128 slaney mels from 30 to 11000 Hz, log1p(1000·x).
  - Network: frontend (stem conv, three blocks of frequency and time attention with conv), six RoFormer layers, then the sum head.
  - Long audio runs in 1500-frame chunks with a 6-frame border, earliest chunk wins.
  - Peak picking: ±3-frame max with logit > 0, adjacent peaks merged, sub-frame parabola refinement; downbeats snap to the nearest beat.
  - Matrix multiplies use Accelerate `cblas_sgemm` (Accelerate.framework added to the Xcode project).
- `AurPhone.mm` `AurBeatAI` loads the model once and runs it.
- `BeatDetector_Run` (`__7`) → `AurBeatAIApply`: after the classic detector, AI beats replace `beats`. `bpm` = 60 / median interval, and `bar` = the beat phase (mod 4) where most downbeats land. Classic `hits` (onsets) are kept. Below 78 BPM, in-between beats are added (half-time reads). If the model is missing or fails, the classic result stays.
- Checked offline on synthetic tracks: 140 BPM, 92 BPM with swing, soft chords at 120 BPM, and bass-boosted/clipped versions. Tempo was correct and beats were within about 15 ms.
- Tested on a real bass-boosted edit audio (38.7 s, clipped drop decoding at about 2× full scale). The raw peaks were uneven in the drop. Two fixes:
  - Level: the input is scaled so the 90th-percentile 0.1 s RMS sits at 0.07 (about -23 dBFS).
  - Beat grid: beats come from a dynamic-programming grid over the beat probabilities (Ellis 2007). The tempo comes from autocorrelation weighted towards 125 BPM, with tightness 100. Beats are kept only within 1.5 beats of some activity.
  - Result: 136.4 BPM with 100% of intervals on the grid (was about 60% in the drop). The synthetic tests are unchanged, and phonk now reads 130 directly.

## 30. Auto Captions: Whisper, one layer per line
- `AurPhone.mm` `HearAll` tries Whisper first (`HearWhisper`) and falls back to Apple's `SFSpeechRecognizer` only if the model is missing or Whisper fails.
  - whisper.cpp v1.9.6 (MIT, headers in `Libraries/Plugins/iOS/whisper/`), model ggml `small-q5_1` (multilingual) at `Data/Raw/AuraFX/whisper-small.bin`.
  - Context: Metal when possible, DTW word times (`WHISPER_AHEADS_SMALL`, flash attention off as DTW requires).
  - Audio: mono, 16 kHz, clipped audio brought back to full scale. Decoding: beam size 3, language from the caption language (first two letters, else auto).
  - Words: tokens are joined into words at leading spaces, with punctuation attached to the word before. Start = DTW time, length = until the next word (0.08–1.2 s).
  - Segments that are likely music hallucinations are dropped: no-speech probability > 0.6 with mean log-probability < -1, or mean log-probability < -1.6.
- Build: the workflow builds whisper.cpp for iOS arm64 with CMake (Xcode generator, Metal embedded, BLAS through Accelerate, deployment target 16.4) and joins the libraries into `Libraries/whisper/libwhisper_all.a` with libtool. It also downloads the model from Hugging Face. Both are cached under key `whisper-v1.9.6-small-q5_1-r1`. UnityFramework links the library through `OTHER_LDFLAGS`.
- `AddCaptions` → `AurCapSplit` (`__1`): each caption line (words up to one marked `e`) becomes its own text layer.
  - Each layer gets its own `CaptionTrack` holding only that line's words (built by `AurCapWords` in `__5`) and the same style. Its text is the line, its name is "Captions N · words…", and it uses the same size, position and stroke.
  - In/out: from 0.05 s before the first word until the next line starts (at most 0.7 s after the last word).
  - At most 80 layers; longer tracks group lines together.

## 30. Hand-animated startup logo (120 fps)
- `Resources/AurFX/logo` cells 0–11 (were the old 40-frame swipe) now hold single parts, each at its finished spot in
  the 576x216 logo frame: 0 A left stroke, 1 A right leg (white at 53% alpha), 2 blue crossbar, 3–7 u r a F X,
  8 dot, 9 ring, 10 tapered speed streak, 11 sparkle. Frame 39 (home logo) has its A redrawn from the same parts so the
  hand-off matches exactly. Cells 12–38 are empty.
- `AurIntroBuild` / `AurIntroTick` (`__1`, before `OpeningLogo`): 33 Images (parts + particles) placed with
  left/top/width/height, `rotate` and `tintColor` alpha every frame. ~5.4 s: sparkle + ring, crossbar swipes in as a
  stretched streak with speed lines, A stroke drops and squashes (floor shockwave + sparks), leg swings in, u r a F X hop
  out from behind the A with squash-and-stretch and sparkle winks, F jumps / X spins, shine sweep with a wave through
  the letters, breathe, dip, then the parts fly home one after another with overshoot while the backdrop fades.
- `OpeningLogo` b__0 (`__3`) only calls `AurIntroTick`; the scheduler runs every frame (was every 16 ms).
  `Application.targetFrameRate` is 120 during the intro and back to 60 after; Info.plist
  `CADisableMinimumFrameDurationOnPhone` = true so ProMotion iPhones can run at 120.

## Transitions on cuts (layer menu → "Transitions on cuts", layer panel → "Transitions")
CapCut-style panel (`AurTrShow`/`AurTrApply` in `Assembly-CSharp__1.cpp`, ops `t`/`u`/`v` in `AurLayerCmd`).
- Length: 2 / 4 / 6 / 8 / 12 frames, centred on the cut (half before, half after).
- Apply to: every cut (every clip in/out point, de-duplicated, excluding comp start/end) or only the cuts between the markers around the playhead.
- Transition: the selected adjustment layer (copied onto each cut), an empty adjustment layer, or one of 18 keyed presets:
  Flash, Dip to Black, Zoom In Blur, Zoom Out Blur, Zoom Punch, Whip Left/Right/Up, Spin Blur, Shake, RGB Split,
  Glitch, Blur, Invert, Strobe, Fisheye Pop, Pixelate, Glow Flash.
- Presets are adjustment layers with per-frame keys peaking on the cut; one undo step; duplicates on the same span are skipped.

## Speed and stability: tap guard, 120 fps UI, low memory
- **Tap guard** (`AurTapRun` in `Assembly-CSharp__1.cpp`; the Tap pointer-up lambda in `__3` calls it). It ignores a tap
  if its button is no longer on screen (its sheet or panel was rebuilt), if another action is running, if an action
  already ran this frame, or if the last one was under 60 ms ago. The action runs inside try/catch: on an error it is
  logged, the timeline and inspector are re-synced (dirty flags), and a toast says "That didn't work, try again"
  instead of the UI getting stuck or the app closing.
- **Frame rate** (`AurFrameTick`, called at the top of `Update`): 120 fps while touching or within 2.5 s of the last
  touch or tap; 60 fps when idle, playing or exporting. The opening logo keeps its own 120 fps. At 120 fps the
  preview render is capped at about 60 per second (a check at `IL_09f3`), so the GPU load stays the same.
- **Low memory**: `applicationDidReceiveMemoryWarning` (`Classes/UnityAppController.mm`) sets `g_aurLowMem`; the next
  frame runs `il2cpp_gc_collect(2)`.

## Download card (AurPhone.mm `Hud*`)
- A native card at the top of the screen that stays up for the whole download, shown for YouTube links, other
  video links and HLS streams, the Auto Captions speech model, and Photos/iCloud items that take more than about
  0.75 s.
- It has a title, a wrapping detail line (MB done of total, speed, time left), a live bar with percent (it slides
  while the size is unknown) and a spinner. When done it shows a green check and hides after 1.6 s. On failure it
  shows an orange warning and the reason, can be tapped away, and hides after 5–9 s. Touches pass through it while
  it works.
- YouTube (`AurYouTube.swift`) reports `"\x01label\tbytes\ttotal"` every 250 ms; the live bytes come from
  `session.getAllTasks`. Steps such as "Finding the video…" show as plain status.
- These download messages no longer go to the Unity toast. The Unity toast now wraps long text inside its background
  (`AurLabelWrap` in `UnityEngine.UIElementsModule__10.cpp`: white-space normal, max-width 88 %, height auto, centred).

## Crash after deleting clips again and again (video player pool)
- `DeleteSelected` pauses the deleted clip's VideoLayerSource and parks it in `videoPool` (its sound in `audioPool`)
  so Undo can reuse it. Only `Restore` (undo/redo) and `DisposeFootage` (closing the project) ever emptied the pools,
  so every deleted clip kept a video decoder and its frame textures. Repeating "Move to playhead, then Delete" made
  iOS run out of decoders and memory, and the app was closed.
- Fix: `AurPoolTrim` (`Assembly-CSharp__1.cpp`, run every frame from `AurFrameTick`) keeps the 2 newest parked
  players (and 4 sounds) and destroys older ones (oldest first). On a memory warning it keeps none. Undo of
  an older delete just opens a new player.

## Two-finger layer selection (delete many layers at once)
- `AurMultiTick` (`Assembly-CSharp__1.cpp`, run every frame from `AurFrameTick`) reads the native touches
  (`AurTouchPoll`). Two fingers held still (within 14 pt) on the layer-name column for 0.35 s start a selection.
  Dragging up or down picks every row between the start row and the row under the fingers (`reorderRows` gives the
  row → layer index map). Picked rows get a purple inline background (`AurRowMark` in `UIElementsModule__10`).
- While dragging, the tracks ScrollView is held at its offset and auto-scrolls within 44 pt of the top or bottom
  edge. Taps (`AurTapRun`) and the TapHold long press/tap (`__3` b__5 and b__2) are ignored (`AurMultiBusy`).
- When the fingers lift, a sheet titled "N layers selected" offers "Delete N layers" (op `M`: one `PushUndo`, then
  `DeleteSelected` for each, highest index first, with `g_aurUndoMute`) or Cancel (op `m`). Closing the sheet clears
  the selection.

## Reference edits: Saitama CC, Saitama Pan, Thin Type / Big Flash / 3D Italic text
- Colour: `LutEffect.Builtin` (`__10`) look 15 "Saitama" (17^3, red fastest): contrast on brightness
  (smoothstep .22-.80 of 0.6 luma + 0.4 max channel, so saturated reds/blues stay bright), colour put back
  mostly in the mids (skin and the yellow suit go pale cream like the edit), red-leaning dark mids, deep
  blues, slightly warm highlights. Checked on official One Punch Man art against frames of the Saitama edit.
  Effect Presets gets "Saitama CC" once (`AurFxPresetsSeeded`, `__1b`, flag
  `aur.saitamaCCAdded`): Apply Color LUT (Saitama) + Chromatic Aberration 1.2 + Add Grain 6/1.5.
- Pan: `ClipAnim` loop 8 "Saitama Pan" (`AurSaitamaPan`, `__7`): scale x1.14, a steady drift over the clip
  (9% of the frame across, 3% down; less on clips under 0.5 s) plus handheld jitter (Perlin, 11 Hz, ±0.8% x,
  ±0.6% y, ±0.4° roll). Measured with phase correlation: ~4-5 px a frame of drift and ±3 px jitter at 768 px.
- Text: caption animations 17-19 and Add Text Animator presets 7-9 (animator names "Thin Type", "Big Flash",
  "3D Italic"). Captions use Word by Word timing (`CaptionTrack.At` maps 16-19 to 6). `AurTxStyle` (`__8`)
  tells which style a text uses. `AurTxLookApply` (`__1`) sets the look when picked.
  - Thin Type: "Helvetica Neue Thin Italic", white capitals, 3.5% of the frame; each word lands with a
    one-frame sideways glitch; the line flickers out.
  - Big Flash: "Helvetica Neue Thin", inverted (difference) capitals, 75% width x 2.4 tall, 16% of the frame;
    captions show one word at a time, centred (`AurTxWordShift`). Solid for ~45% of the word, then on/off
    each frame, growing 10%, gone on its last frame.
  - 3D Italic: "Avenir Next Condensed" italic, 90% width, tilted +5° (`AurSkewSet` rotation), 6% of the frame.
    A word lands stretched 2.2-3.8x sideways for one frame; random one-frame blinks; blank last frame. The extruded
    side is the five glyph copies (`AurTxExtrude`), stepped down-right in dark navy and pushed back in z (the
    MAE/Glyph shader is in the Transparent queue, so they draw behind the letter).
  - `AurTxOSFont` (`TextLook.Load`) loads these three names through `Font.CreateDynamicFontFromOSFont(string[])`
    with fallbacks (exact face, lighter/near faces, then the family).

## Export: Pause instead of Cancel

- The export button now says **Pause** while exporting (both export coroutines, `__5` ExportRoutine and `__6` iOSExportRoutine, set it at start).
- Tap handler `b__183_19` (`__1d`) calls `AurExportTap` (`__1`) instead of setting `cancelExport`:
  - exporting → `g_aurExportPaused = true`, label "Resume", toast;
  - paused → sheet "Export paused": **Resume export** (`\x01Le`) and a red **Cancel export** (`\x01Lk`), handled at the top of `AurLayerCmd` by `AurExportResume`.
- Both export `MoveNext`s start with a check: while `g_aurExportPaused` and still exporting, they yield `null` without advancing a frame. The flag clears itself when the export ends or is cancelled.

## Text: real Bold cut (Times New Roman Bold etc.)

- `TextSource_SetFont` (`__8`): when Bold is on (the text panel's **B**, or the caption style's bold) and the font has a bundled bold cut (`kAurBoldPairs`: Times New Roman, Montserrat, Poppins, Cinzel, Lemon Milk), it loads the bold font instead (e.g. Times New Roman Bold = bundled Tinos-Bold).
- `TextSource_get_Face` drops the faux-bold bit when the font was swapped, so the letters are not doubled up.
- Flicker Stretch ignores faux bold, so before this its **B** did nothing; now it switches to the bold cut, which matches the reference's heavy caption letters.

## Text: crisp + lossless zoom

- `AurTxFilmRender` (`__8`, used by `TextSource_Film`): the glyph camera renders into a pooled 2x texture, then that is blitted down into the text's own RT (2x2 average), which smooths the stair-steps on squeezed (Flicker Stretch) glyphs. Comps over 2048 px on a side skip the 2x.
- `AurCS` (`__8`) replaces the four `TextMesh.characterSize` sites. It picks the glyph atlas size (`fontSize` 128 / 256 / 512) from how many on-screen pixels an em covers (`g_aurCsPx`), and divides characterSize by the same factor so the world size stays the same. Metrics still use 128.
- Lossless zoom: `AurTxZoomUpdate` (called in `TextSource_Update` before Layout) asks `AurTxLayerZoom` (`__7`) how much the layer is blown up on screen: the largest stretch of `Composition_MapAt`, limited so the visible part fits, times 0.8 slack, in ~9% steps, max 8x. It then zooms the text camera (ortho 5/z), centred on the content point at the frame centre. A camera change forces a re-render. `Composition_PlaceAt` reads the camera back (`AurTxCamZoom`) and undoes it: `M *= z`, `t = z*(t - C) + 0.5`.
- Layers with enabled effects, a mask or layer styles use no zoom window (effects work on the whole layer). Instead `AurTxLayerZoom` returns `hires` k (on-screen stretch in quarter steps, max 8), and `AurTxZoomUpdate` rebuilds the text RT at k x comp size, capped at 4096 a side. `EnsureTarget` accepts such a same-shape copy (`AurTxRtFits`). `Composition_RenderLayer` sizes its three layer buffers from the text RT (`AurTxLayerDesc`), so BlitSource, effects, mask and styles all run at k x. Effects stay the right size because they scale pixel amounts by `Effect.Px` (= texture width / comp width). PlaceAt needs nothing extra (uv mapping).
- Text-look stroke and shadow sizes are scaled by z and k in Film (`V_0`).

## Crash in big / fast-cut projects (video player hard cap)
- `AurVidTick` only closed players outside a protected window (~4 s ahead, 2 s behind the playhead while playing), and opened every clip within 2.5 s ahead. In a fast-cut edit (many short clips) that kept 20-30 `VideoPlayer`s open with their decoders and frame textures, and iOS killed the app during playback or editing.
- `AurVidTickCapped` (`__1`, replaces the `AurVidTick` call in `Update`): at most `kAurVidMax` = 8 players are open, 4 for 20 s after a memory warning (`AurVidLowMem`, called from `AurFrameTick`). Clips are ranked by `AurVidDist`: 0 while on screen, seconds until the clip starts, and twice the seconds since it ended. It opens the nearest wanted clips first (two a tick). At the cap, it swaps out the furthest open player only if the new clip is nearer. It never closes a clip that is on screen or selected. The old "over 6 and outside the window" trim still runs.
- `AurVidSkip` (non-fresh `AttachVideo`, e.g. project load) refuses past 8 open players unless the clip is on screen.

## Render preview + quick preview resolution (editor menu → Preview)

- **Render preview** (`AurRenderPreview`, Assembly-CSharp__1.cpp; op `\x01Lr`): like AE's RAM preview. It sets
  `g_aurRP` with a range of 6 s from the playhead (the last 6 s when the playhead is at the end), opens the export
  screen and starts `iOSExportRoutine`. While `g_aurRP` is set the routine uses that range, the preview resolution
  (short side at most 720 px), 8 Mbps H.264, no AI upscale or AI frame rate, and writes `temporaryCachePath/aurfx_rpreview.mp4`.
  `FinishPhoneVideo` still muxes the project's audio for the range, then skips the AI pass and the Photos save.
  The export screen's player (`SeeExport`) plays the result; `lastExportPath` is not changed. `FinishIOSExport`
  clears `g_aurRP`; the real Export button and clip export also clear it. Refused while an export is running or paused.
- `AurVideoExporter.mm`: an output named `aurfx_rpreview*` keeps its parts in `AuraFXExport/Preview` and never resumes,
  so it can't delete the parts of a paused or unfinished real export.
- **Preview resolution** (op `\x01Lq`): cycles `previewScale` Full → Half → Quarter, `SavePrefs`, toast. This is the same
  setting as Preferences → Preview → Resolution (playback already renders at half of it).

## sukefx ripple presets: AE-style Ripple (no keyframes)
- `AurAePresetFix` (`__1c`, called from LoadAePresets) swaps the JSON of "sukefx ripple 1" / "sukefx ripple 2" for the
  Ripple effect alone (Radius 1, Wave Width 50/85, Wave Height 25/20, Wave Speed 1). Ripple moves by itself on the comp
  clock like AE's, so the presets need no keyframes. The "missing" note is cleared.

## Code scan fixes (Dec 2026)
- UTF-16 to UTF-8 (`AurBkU8`, the scene-name copy in `AurSceneBegin` in `__1`, `AurCapU8` in `__7`): a high surrogate is only
  joined with the next char when that one really is a low surrogate (a stray one no longer eats the next letter).
- Un-precompose (`AurLayerCmd` 'U'): no longer limited to 256 layers (the rest were dropped with the precomp).
- `AurYouTube.swift` download: when the server ignores the byte range and sends the whole file (HTTP 200) after
  pieces were written, the file starts over instead of getting the whole file appended.
- `AurPhone.mm` `AurExpLogOpen`: reopens the export log under the same lock the writers use.

## Preset read-through fixes (all 1002 presets read one by one)
- `AurAePresetFix` (`__1c`): "all in one twitch edit main zoom in" and "Slide 6 - k4nfe" were exported with key times
  (and the small handle values that go with them) 1000x too small, so the zoom / slide happened in the first frames.
  Their JSON is replaced with the same keys at the timing of their twins ("...main zoom out": 0.25/0.55/0.92 s, twitch
  0.28 s; "Slide 7": 0.52 s). The "missing" note is kept.
- `AurAeFix` (all four `__1*` copies; the `__1c` one is used by ApplyAeNow): a negative Brightness & Contrast "Contrast" is
  halved. The shader is AE's legacy formula, where -100 gives flat gray; the presets (Cyxfilms grainy cc, Cyxfilms tvd grainy
  cc, jugg cc 1 2nd adj at -100, and a few at -5/-15) were made in AE's normal mode.
- Also in `AurAePresetFix` (table `kFix`): "aesthetic zoom out 3" now goes 110 -> 100 (it zoomed in); "repilus! (or your
  name)" was empty and marked unusable (state 2): it gets Bevel & Emboss + Drop Shadow from its "with gradient" twin, state 0,
  note cleared; "brontwix1" moves from Other to Twixtor. The squashed sukefx tracks and "Wom aesthetic shake" get real lengths
  from their own pack instead of the 2/4-frame spread: brightness fades 0.2 s, directional blur 0.2, fisheye warp 0.5, ghost 0.3,
  main zoom in/out 0.25, random twitch shake out 0.33 (its twin), skew shake 0.2/0.27/0.33 (like y skew shake), wave warp
  height 0.2, x/y slide in 1/2 0.09 (like the slide outs), zoom in 2 0.13 (like zoom out 2), Wom aesthetic shake x26
  (0.29/0.35/0.72 s, like the Kit Kat y shake). Handle values that were squashed with the times are scaled the same way.

## Expressions: more AE functions (`__7`, before `Parser_ParseIdent`)
- `AurExFunc` runs before the built-in `CallFunc`, `AurExIdent` before the built-in name switch. Added functions:
  `valueAtTime(t)` (the property's own keys/static value at t, without the expression), `velocity()`/`speed()`,
  `easeIn`/`easeOut` (AE's 3- and 5-argument forms), `smoothstep(e0,e1,x)`, `noise(x)`, `atan`, `atan2`, `asin`, `acos`,
  `exp`, `log`, `sign`, `mod`, `fract`, `lerp(a,b,k)`, `timeToFrames(t)`, `framesToTime(f)`, `gaussRandom(...)`.
  Names: `fps`/`frameRate`, `frame`, `frameDuration`, `numKeys`, `velocity`, `speed`, `false`. Built-ins still cover
  time, value, wiggle, loopIn/loopOut (cycle/pingpong/offset/continue), linear, ease, random, seedRandom, clamp, min/max,
  sin/cos/tan, sqrt, pow, abs, floor/ceil/round, posterizeTime, degreesToRadians/radiansToDegrees, thisComp.duration, PI, e.

## Audio to keyframes: the `audio` expression
- `AudioLayerSource.BuildPeaks` (`__6`, at IL_0065, where the clip's samples are already read) calls `AurAmpBuild`
  (`AurPhone.mm`): an RMS envelope at 60 values/s, 0.15 s release, scaled so the clip's loudest moment is 1.
- `AurAmpTick` (`__1`, called from `Update` next to `AurVidTickCapped`) re-lists every visible, unmuted audio layer of
  the open comp (in/out point, source offset, volume 0..1) with `AurAmpPlace`.
- Expressions (`__7`): `audio` / `audioAmp` = loudness at the current time (the loudest audible layer, 0..1);
  `audioAt(t)` / `audio(t)` at another time. E.g. Scale `value + audio*30`, Exposure `audio*2`,
  S_Shake Amplitude `audioAt(time-0.05)*1.5`. Precomp-inner audio layers are not counted (only the open comp's).

## Frame Blending (layer menu, Assembly-CSharp__1*.cpp)
- `AurFrameBlendMode(c, layer)` (all four `__1*` copies): 0 off, 1 Frame Mix, 2 Pixel Motion, read from an enabled
  "Twixtor (Flow Smoothing)" effect's "Frame Interp".
- Layer menu (`AurLayerMenuItems`, video/precomp layers): "Frame Blending: <mode>" item, op `\x01LB`.
- `AurLayerCmd` op 'B' cycles Off -> Frame Mix (adds Twixtor at Speed 100%, In FPS is Out FPS, Frame Interp 1)
  -> Pixel Motion (Frame Interp 2) -> Off (disables the effect). An existing Twixtor keeps its other settings.
  C# port: a `frameBlend` layer option that adds/updates the same Twixtor effect.

## Replace Clip + Pick the part (layer menu, Assembly-CSharp__1*.cpp, AurPhone.mm)
- Layer menu on video clips: "Replace Clip" (op 'R') and "Pick the part" (op 'y').
- 'R' remembers the layer (`g_aurRepl`, GC handle), arms `g_aurReplArm` and opens the video picker (`ImportVideo`).
  `WebPick` calls `AurReplWebPick()` first (drops a stale request when the pick isn't ours).
- `OnWebFilePicked` (video branch, __1b) calls `AurReplTake(c, url)` before making a new layer: PushUndo,
  `AurVidRelease`, new `videoUrl`, `sourceOffset = 0`, `AurVidOpen`; in/out, effects, keys and name stay.
- "Pick the part" sheet (op 'Y'): start / end, +-1 s, +-5 frames, +-1 frame, jump 25/50/75%; sets `sourceOffset`
  clamped to 0..(clip length - layer span*speed), seeks to the layer's in point. Clip length from
  `AurClipDuration` (AVURLAsset, AurPhone.mm).
- "Pick the part" now uses a drag slider ("Starts at", 0..clip length - span, shown in seconds) plus +-1 frame and Done.
  The slider is the Quick panel's `QSlider` on a stand-in EffectParam `g_aurReplP`; its closures
  (`U3CU3Ec__DisplayClass972_0` b__0/b__1/b__2, Assembly-CSharp__5.cpp) check `AurReplIsP(p)` first and then
  read/write the layer's `sourceOffset` (`AurReplApply`: clamp, ScrubVideo for a live frame). Reopening from
  the layer menu pushes one undo step.

- Pick the part, CapCut-style panel (`AurReplShow` and `AurPick*` in `Assembly-CSharp__1.cpp`): a filmstrip of the
  new clip (`AurClipStrip` in AurPhone.mm: 10 frames in 3:5 cells, one JPEG made on a background queue, loaded with
  `ReadThumb` once `AurClipStripDone`), a gold box around the part that plays (dimmed outside), a white playhead in
  it, a Play/Pause button (AurIcon "play"/"pause") that loops the part, a playhead bar, -/+ 1 frame and Done.
  App colours from AurFX.uss (#0d0d0d, #262626, #343434, #3b8eea, #d9a441, #ededed, #a0a0a0, #6e6e6e).
- Elements are built in C++ with inline styles (`AurStBox/Bg/Border/Flex/Margin/Pad/Text/Clip/Img`, extern "C" in
  `UnityEngine.UIElementsModule__10.cpp`; -1e9 = leave a length alone). They ignore picking: touches come from the
  controller's drag router, which listens on the root's trickle-down phase (`BindDragRouting` b__815_0..3 in
  `Assembly-CSharp__1d.cpp` call `AurPickDown/Move/Up` first and stop the event), so no ScrollView ever sees a touch
  that starts on the strip, bar or buttons and the page can't scroll.
- Strip: a touch on the white line (box at least 44 px wide) drags the playhead; a touch on the gold box (grab
  area at least 36 px) drags it; a touch elsewhere pans a zoomed strip; taps do nothing. Two fingers on the strip
  pinch-zoom it (`AurPickView`: `vs`/`vl`, from the whole clip down to 1.25x the part or 12 frames; the time under
  the fingers stays put). The picture is an inner `film` element placed by its own range (`filmT0`/`filmL`), so it
  stretches while zooming; 0.3 s after the view settles `AurClipStrip(..., t0, t1)` makes a new one for the view
  plus half a view each side (10-30 cells). -/+ 1 frame move the box one comp frame; the view follows the box.
- iOS sends a mouse event along with each touch (the router itself drops mouse events within 0.08 s of a touch).
  The panel used to take that copy for a second finger and start a pinch mid-pan, so panning jumped or went the
  wrong way. The hooks now pass `mouse`; once any touch has been seen, mouse events on the panel are swallowed.
  Also: pinch clamps the zoom before placing the view (no sideways slide at the limits), a drag pushed past an end
  re-bases so reversing moves at once, and lifting one finger of a pinch lets the other pan on.
- Still zoomed on one finger: the same touch can reach the router twice (same pointer id). A down whose id is
  already held is now swallowed, and a pinch needs the second finger more than 24 px from the first. Scrubbing pauses playback. `AurPickTick` (from
  `AurExportWatch`, every frame) loops playback inside the layer, loads the strip, and ends the session when the
  sheet closes (`sheetGen` changed), the layer is gone or an export starts.
## Crash + memory log (AurCrashLog.mm, new; added to the Xcode project with -fobjc-arc)
- Ring of the last 80 actions ("crumbs"); every 2 s a background timer writes Documents/CrashLogs/state.txt
  (memory footprint + peak, video players, layers, playing/exporting, main-thread freeze time, crumbs).
- Signal (SEGV/BUS/ABRT/ILL/FPE/TRAP) and uncaught NSException handlers write crash.txt (addresses, image
  base/slide, crumbs) and then chain to the previous handlers.
- A "running" flag file is removed when the app goes to the background; if it is still there at launch, the
  last session died on screen (crash, memory kill or watchdog) and an alert offers to share the report.
- Crumbs from the app: AurLayerCmd ops (__1), Toast / ShowSheet / OnWebFilePicked (__1b), and
  `AurCrashStat` once a second from Update (__1) for play/pause, export, open video players.
- The build uploads a `symbols` artifact (nm of UnityFramework) to turn crash addresses into function names.

## Bottom bar spam guard (OnChip, Assembly-CSharp__1c.cpp)
- `OnChip` (every bottom-bar chip: Effects, Presets, Comp, Add, Duplicate, Delete, Text, ...) ignores a tap within
  0.25 s of the previous chip tap and logs "bottom bar: <chip>" to the crash log. Spamming the chips rebuilt
  panels / switched tools / added layers (each with a fresh video player) many times a second and closed the app.
  C# port: a 0.25 s realtime check at the top of `OnChip`.

## Beat sync + Sequence Layers (Assembly-CSharp__1*.cpp)
- Transitions panel ("Transitions on cuts & beats"): new scope "Every beat" (`g_aurTrScope == 2`, op u idx 202):
  `AurTrBeats` takes every timeline marker (Mark Beats writes them there), sorted, de-duplicated within 1.5 frames,
  at most 400, as the "cut" times, so every transition preset (flash, zoom, shake, glitch, Deep Glow...) lands on
  every beat. Layer menu label updated in all four `AurLayerMenuItems` copies.
- Two-finger selection panel: "Sequence layers" / "Sequence with 5-frame overlap" (op 'S', idx = overlap frames):
  `AurMsSequence` orders the picked layers by start time, keeps the first, and `ShiftLayer`s (moves with keys) each
  next one to start at the previous end minus the overlap, on a frame. One undo step.

## Hits detector (Mark Beats > Every hit)
- `ios/Libraries/Plugins/iOS/AurHits.h`, called through `AurHits()` in `AurPhone.mm`, from `AurHitsApply` in
  `BeatDetector_Run` (Assembly-CSharp__7.cpp) right after the AI beats. It replaces `BeatResult.hits`.
- Tuned on a real edit (every flash in the gojo/toji edit matched against its song): editors cut to new bass notes
  (808s starting) with an attack, not to every drum hit and not to the beat grid. Bass rise (40-160 Hz, per bin, any
  key) + attack rises (200-800, 800-3000, 3000-9000 Hz); only the loud part of the song; the drop is put on its
  first attack (a crash before the bass); at least 0.15 s apart; gaps of 1-2.5 s get one hit (not for Fewer).
- On that edit: Normal finds 27 of the 30 cuts within 2 frames with 3 extra, ~20 ms timing error.
- Three amounts (fewer / normal / more) are kept in `g_aurHitSets` (__7). The beat sheet (BeatSheet, __1) has a
  "Hit amount" section: op 'H' in AurLayerCmd sets `g_aurHitDensity` and re-marks Every hit (way 4) on the layer
  and result the sheet was opened with (kept with GC handles, `AurBsSave`).

## Auto Twitch / Auto Aesthetic (layer menu)
- `AurAutoRun/AurAutoFlip/AurAutoSheet` in `Assembly-CSharp__1.cpp` (after `AurLToast`); layer ops W/Z (sheet), w/z (run, idx -1 = all clips), F (flip).
- Twitch: "all in one twitch edit main zoom in/out". Aesthetic: "Creed twixtor main" + "Creed Zoom in 2"/"Creed Zoom Out 2". Applied via `ApplyAeNow` at the clip's inPoint, then `AurAutoFit` stretches every new keyframe so the preset spans the whole clip (effects named *Shake* keep their timing).
- Twitch: shakes get a fixed 0.9167 s length (`kAurTwitchShake`, the zoom-out preset's), because the zoom-in preset's shake keys came through squashed.
- Zoom alternates in/out in timeline order. Added effects are tagged `aurz:<T|A><I|O>` (twixtor `aurx:A`) so Flip zoom swaps one clip and a re-run replaces them. One undo per run (`g_aurUndoMute`).
- Menu items live in the inline `AurLayerMenuItems` (identical in __1/__1b/__1c/__1d).
- Depth-based zoom direction was tested (MiDaS, Depth Anything V2) and dropped: unreliable on animation.
- Zoom direction from camera motion (0 MB, Apple's optical flow): `AurZoomAsk/AurZoomGot/AurZoomDrop` at the end of
  `AurVision.mm`. Auto first puts the alternating zooms on, then asks about each video clip (source range from
  sourceOffset + length x speed); `AurAutoZoomTick` (from AurExportWatch) switches a clip's zoom when the answer is
  clear and the clip still has the zoom Auto gave it (no hand flip meanwhile), inside the run's undo step, and toasts a
  summary. Rule (tuned on BBB, Blender films, JJK + MHA scenepacks; 32 frames over the first 1.6 s at 392x224):
  camera zoom |total| > 5 % with fit > 0.2 before the first cut, else steady push (diff < 15, |s| < 1 %/frame,
  median x 31 > 1 %, 90 % same sign), else unsure. The flow's sign/scale is calibrated once on a picture zoomed 4 %.
  Apple subject mask + Video Depth Anything were tested too and left out (1 right, 2 wrong on hidden cuts; ~50 MB).

## Unfinished exports: kept after a kill, offered on launch and on the home page
- `AurVideoExporter.mm`: a part also closes after 12 s with >= 15 frames (slow exports used to lose up to 240 frames when
  iOS killed the app for memory). The resume key no longer holds the project fingerprint; `resume.json` stores `stem` and
  `sig` (re-taken at every part close and 2 s after leaving the app), and a resume needs the key and the current sig to match.
- `AurExpPending(stem, cap, &frac)` (1 = resumable, 2 = project changed since) and `AurExpDiscard()`.
- `Assembly-CSharp__1.cpp`: `AurExportWatch` shows the "Unfinished export" sheet once, 6 s after launch (`AurExportOffer`):
  Resume (`\x01LE`: OpenProject, then 3 s later OpenExport + iOSExportRoutine), Discard (`\x01LK`), Later.
  `AurHomeExportBtn` (called from RefreshHome after the grid is cleared) puts a button above the project grid that opens
  the same sheet (`\x01LO`).

- Resume fix: opening the export screen saves the project, which changed the fingerprint the saved parts were
  matched by, so a tapped Resume always started over. Resume now calls `AurExpForceResume()` (only when the popup's
  check said the project is unchanged): the next real export takes the parts if the project name, size, fps and
  codec match, whatever the bitrate, fingerprint or length. The export toasts "Export resumed at N%", or
  "Couldn't resume (reason)" from `AurExpWhy()`; the export log has an "R offer check" line.

## Comp panel: Trim start / end to playhead
- Two buttons after "Trim to content" in PanelComp (`Assembly-CSharp__1c.cpp`), op `\x01LT` idx 0/1 → `AurCompTrim`
  (`Assembly-CSharp__1.cpp`). Start: ShiftLayer(-t) on every layer of the open comp, markers move (ones before 0 removed),
  SetDuration(dur - t), playhead to 0. End: SetDuration(t). Playhead snapped to a frame. One undo.

## Text layers sleep when not drawn (memory)
- A memory-kill report: 3.3 GB, 131 layers, the main thread freezing 1-4 s per frame during export. Every TextSource kept
  `rt` + `dressed` (comp size or larger) and ran its full Update (layout, glyph camera render) every frame, drawn or not.
- `Assembly-CSharp__8.cpp`: `AurTxNapTouch` (top of `get_Current`, which every text layer's sourceProvider calls when the comp
  draws it) records the frame/time and, if the text was asleep, runs its Update right there so it is drawn before use.
  `AurTxNapCheck` (top of `Update`): not drawn for 60 frames and 1.5 s → Release() both RTs (they re-create on use),
  `drawnLook` invalidated, `needRender` set, and Update is skipped while asleep. `OnDestroy` drops the entry.
- `AurTxStats` → `AurCrashStat2` → the crash report's state shows "text layers drawn A of B".

### Pick the part: lag + faster filmstrip
- Moving the box/playhead set `timelineDirty` on every touch event (full RebuildTimeline each time). Now the part's
  change is remembered (`offMoved`) and the timeline is rebuilt once in `AurPickEnd`.
- Touch moves only set `wantDraw` / `wantFrame`; `AurPickFlush` (start of `AurPickTick`, and on lift) does one seek and
  one redraw per frame. `seekT` skips seeking to the frame already shown.
- Filmstrip: settles after 0.12 s (was 0.3), a newer view replaces a request in flight, a quick picture of just the
  view comes first and then the wider one, and no request when the loaded picture already covers the view at about
  one cell per strip cell. `AurClipStrip` runs on one serial queue, keeps the opened AVURLAsset between requests and
  decodes all times with `generateCGImagesAsynchronouslyForTimes`.

## Track Motion reads the plain clip (AurFXPro2.cs TrackRun, Assembly-CSharp__6.cpp)
- `AurTrackRenderClipOnly` replaces the coroutine's `Composition_Render` call: while a frame is read for the tracker,
  every other layer is hidden (adjustment layers included) and the tracked clip's effects are off; all of it is
  restored right after. Its transform still applies, so the points stay in comp space for Steady the clip / nulls / text.
  Before, an adjustment layer's shakes, flashes and zooms were in the picture the tracker followed and threw it off.

## Undo safety net: every change can be undone (Assembly-CSharp__1.cpp, AurNetCatchUp)

Undo restores snapshots (ProjectIO.Snapshot) that each edit pushes with PushUndo. Edits that forgot to, and results
that land later (captions, imports, AI clips), had no undo step. The net keeps a copy of the project as of the last
check and checks again:
- around every tap (AurTapRun), unless a touch is already being watched;
- for touches/drags: when the first finger goes down (root trickle-down pointer-down in BindScrollLock, plus the
  frame tick) and two frames after the last finger lifts, so sliders, timeline/viewer drags and the tap inside count;
- when the app goes quiet after a change (no change for 15 frames, not playing), for things that finish on their own.

If the project changed but the undo/redo stacks didn't (same root comp too), the copy becomes the undo step. A new
step, undo/redo, or another project just refreshes the copy. MarkDirty bumps `g_aurDirtyN`, so nothing is snapshotted
while nothing changes. While a scene split or the Auto run's zoom check is still editing, the net stays out and starts
over when they finish (they make their own step). `g_aurUndoMute` is reset after every tap, so an error in a muted
multi-step edit can't leave PushUndo switched off.
