# Build decisions

Decisions taken while building VidClipX, newest milestone last. Product decisions agreed
with the user are in [SPEC.md §12](SPEC.md#12-decisions-2026-12-02); this log records the
technical choices made during implementation, including any fallback shipped under the
blocker policy.

## M1 — Download (2026-12-02)

No blocker-policy fallbacks were needed in M1.

### Codec preference across the height cap

An explicit height is a ceiling. At or below that ceiling, the selector checks H.264,
HEVC, then other codecs, including combined streams in each tier. The picker shows the
actual selected height alongside the ceiling when they differ. It uses yt-dlp's sorted
format list to break ties and prefers m4a, then AAC in another container, for separate
audio. Best uses the tracks reported by `yt-dlp -J` for `bv*+ba/b`. Audio only uses a
separate audio track when available and extracts audio from a combined format otherwise.

### `--ffmpeg-location` is a symlink directory
yt-dlp finds `ffprobe` next to `ffmpeg`, but the tool manager installs them in separate
versioned folders. Each invocation points `--ffmpeg-location` at
`~/Library/Caches/VidClipX/ffmpeg-location/<hash>/`, which holds symlinks to the managed
`ffmpeg` and `ffprobe`. It is recreated automatically if the caches are cleared, and a new
pin gets a new directory. Other always-on flags: `--ignore-config` (a user's yt-dlp config
can't change behaviour), `--no-playlist`, `--color never`, and `--cache-dir` inside
VidClipX's caches.

### Download file names and publication

yt-dlp writes `media.%(ext)s` inside the job directory. After a successful exit, VidClipX
validates the reported file and publishes it under `<title> [<id>].<ext>`. The title cap
is 200 bytes after filename normalization and can shrink further to fit the target volume's
component limit with the ID and sidecar suffixes. Long or sanitized IDs get a hash suffix.
A repeat download keeps the earlier copy and escapes the collision with a numbered suffix
after the title.

### Staging and cancellation

Every job uses its own working directory at `<library>/.vidclipx-partial/<uuid>`. Media
and sidecars stay there until publication. Cancellation sends SIGTERM and then SIGKILL
after 3 seconds if needed. VidClipX waits for the process group to exit before removing the
job directory. App termination waits for the same cleanup. At launch, VidClipX removes
unlocked UUID directories that have been idle for at least a day, which allows time for
work left by an abrupt termination to settle.

### Progress parsing
`--progress-template` prints raw numbers (downloaded/total/estimated bytes, speed, ETA,
fragment index/count, codecs) separated by `|`, rather than yt-dlp's formatted
`_percent_str`, which can contain padding and colour codes. Post-processor steps (merging,
thumbnail conversion) get their own template. Progress is read from both output streams.
`--print after_move:filepath` reports the staged output path on stdout.

### "Wait" in the one-download-at-a-time prompt
"Wait" keeps the current download running and holds the new URL; when the current download
finishes, fails or is cancelled, metadata lookup starts for the waiting URL. A successful
download keeps ownership until the library refresh finishes. Only one waiting URL is held,
and accepting Wait for a later URL replaces it.

### Extractor-breakage hint
A failure is treated as "update yt-dlp" when stderr contains yt-dlp's own "please report this
issue"/"latest version" wording or known breakage signs (unable to extract, nsig/signature
or challenge failures, HTTP 403, no formats found). The error sheet always shows stderr
verbatim and adds the hint with a button to Settings → Tools, where a newer yt-dlp release can
be installed (built in M6, see below).

### Library listing
The sidebar scans the top level of the library folder for media files and reads each one's
`<name>.info.json` and `<name>.jpg` (or `.webp`/`.png`). Files without sidecars still appear,
titled from the file name. It rescans on launch, when the folder setting changes, when the
app becomes active, and after each download. The core type is `LibraryVideo` because SwiftUI
already has a `LibraryItem`.

## M2 — Ingest and preview (2026-12-02)

No blocker-policy fallbacks were needed in M2. The choices below were made during the build.

### How a source is previewed
ffprobe's container (`format_name`), stream codecs, and AVFoundation playability decide the plan:
- **Direct:** playable H.264 or HEVC in MP4/MOV, including QuickTime movies with PCM audio.
  Audio-only MP3, WAV, AIFF and CAF files and compatible M4A files can also play directly.
- **Remux:** H.264/HEVC in other containers (MKV, WebM, TS, FLV, …) or when AVFoundation
  rejects the original MP4/MOV. The video is stream-copied into an MP4, and HEVC is
  retagged `hvc1`. Audio is copied when Apple players can decode it. Otherwise (Opus, Vorbis,
  FLAC, …) it is encoded to AAC with `aac_at`, because AVPlayer can't play those in MP4.
  The video stays lossless, and only the preview's audio is converted. Export reads the original.
- **Proxy:** every other video codec (VP9, AV1, VP8, MPEG-4, …) is encoded with
  `h264_videotoolbox -q:v 65` and a keyframe about every half second (`-g ⌈fps/2⌉`) so scrubbing
  stays responsive. `-fps_mode passthrough` and the input timebase preserve frame spacing.
  Sources larger than 1920 px on their long side are scaled down to fit. `-allow_sw 1` lets
  VideoToolbox fall back to its software encoder when no hardware encoder exists. Audio-only
  previews copy compatible codecs into MP4 and encode other codecs to AAC.
- As a safety net, a file planned as direct that `AVURLAsset.isPlayable` rejects is remuxed
  (H.264/HEVC) or proxied instead.
- ffmpeg's WebM muxer refuses H.264 and HEVC, so the remux integration tests use MKV. A `.webm`
  holding those codecs is in the same Matroska family and takes the same path.

### Keyframe index and time model
- ffprobe packet flags identify source keyframes without decoding. The index retains raw PTS in
  the source stream's timebase for smart render in M5. The timeline offsets them by the difference
  between the first presented video sample in the source and in the preview.
- `AVAssetReader` indexes the preview's compressed video samples in asset presentation order.
  Playback and scrubbing use those boundaries, including variable frame intervals and any delay
  before the first video frame. Frame seeks and thumbnails target the interior of the selected
  interval with zero tolerance.
- ffprobe's base rate or average rate supplies the nominal rate for display. Non-drop timecode
  counts frames at the rounded nominal rate. Audio-only sources step on a 30 fps grid and clamp
  seeks to the playable duration.

### Caches
- `~/Library/Caches/VidClipX/media/<path hash>-<version hash>/` holds `ingest.json` (fingerprint,
  ffprobe output, plan, keyframe index), `preview.mp4` (remux or proxy), `waveform.peaks` and
  `thumbnails/h120/<frame>.jpg`. The version hash covers the format version, resolved path, file
  identity (device and inode), size and modification time. Opening a changed file therefore
  misses the cache. The metadata change time (ctime) is left out, so permission and extended
  attribute changes keep the cache.
  Older versions of that path are removed after a successful replacement. Pruning skips entries
  another ingest is still staging a preview in.
- ffmpeg writes to a unique `.partial` file. Ingest publishes it after indexing, preview
  validation and a final check of source identity, size and modification time. Failure and
  cancellation wait for tool exit and remove any staged output before returning.
- There is no size limit or eviction yet; macOS may purge Caches under disk pressure.

### Waveform and filmstrip
- Peaks are read from the preview file (what the player plays) with `AVAssetReader` as float PCM
  at the native sample rate. Each peak is the loudest sample across all channels in about
  1/200 s of preview presentation time. Uncovered buckets stay silent. The file is `VCXPEAK2`
  followed by the sample rate, samples per peak and count (little-endian `UInt32`), then one byte
  per peak.
- Filmstrip tiles show frames on a power-of-two grid of source frames, so zooming in adds
  frames between the cached ones and zooming out reuses them. Thumbnails are generated at exact
  frames (zero tolerance), 120 px high, saved as JPEG, kept in memory (600 images), and loaded at
  most three at a time, newest request first.

### Editor and opening files
- Keyboard shortcuts reach the editor two ways. A SwiftUI `onKeyPress` on the focused editor
  handles them after a file opens. After a click, the AppKit player and timeline views become
  first responder and handle them through the same `TransportCommand` mapping. ⌘+/⌘− are
  View menu items, and ⌘= also zooms when the editor has focus.
- J/K/L: each L press doubles the forward rate up to 8×, and J does the same in reverse. Pressing
  the opposite key restarts at 1×, and K stops. When the item can't play in reverse, J stops
  playback; rates above 2× are capped when fast playback isn't supported.
- Dragging the playhead pauses playback, seeks with zero tolerance, and keeps only the newest
  target while a seek is in flight. Playback resumes after the final seek when the selected
  frame has room to play in the saved direction.
- VidClipX isn't a document app, so File → Open Recent is its own list (ten files, in user
  defaults), recorded when a file opens successfully.
- Selecting a Library item opens it in the editor. The M1 detail view's information (title,
  uploader, original page, Show in Finder) moved to the inspector and the row's context menu.
  The Library selection follows the open file.
- A finished download opens in the editor when there is no pending open or edit history to
  preserve. Otherwise it appears in the Library for the user to open. Quitting during an ingest
  waits for ffmpeg/ffprobe to stop and for partial files to be removed, the same as a download.

## M3 — Editing (2026-12-03)

No blocker-policy fallbacks were needed in M3. Gains above 0 dB work through an
`MTAudioProcessingTap`, as the spec intended. The choices below were made during the build.

### Edit model
- `EditModel` (in `VidClipXCore`) is Codable, with a `version` field (currently 1) for projects
  and autosave in M6. Times are `RationalTime` values, the package's Codable form of `CMTime`.
  They are stored in lowest terms, so the model round-trips exactly. Gains are dB numbers;
  −∞ (mute) is encoded as the string `"-inf"` because JSON has no infinity.
- Keep-ranges are half-open: `start` is the first kept frame's start, and `end` is the start of
  the frame after the last kept one (or the end of the source). Edit points are on the preview's
  frame boundaries (its actual presentation times), so they match what the player shows.
- Normalization snaps each edge to the nearest boundary inside the source, drops empty ranges,
  sorts by start and merges overlapping ranges. A merged range keeps the earlier range's
  identity, gain and fade-in, and takes the fade-out of whichever range ends last. If starts are
  equal, the existing range keeps its identity, gain and fade-in when a range is added. Adjacent
  ranges (one ends where the next starts) stay separate, which is what a split produces.
- Adding a range that overlaps others merges them. Dragging an edge stops at the neighbouring
  range and keeps a range at least one frame long, so drags never merge ranges.
- Splitting keeps the gain on both halves. The left half keeps the fade-in override and the
  right half the fade-out override.
- Master and per-range gains are limited to +12 dB. The master slider goes down to −60 dB, then
  −∞. The range slider goes down to −40 dB, then −∞.

### Fades
- Every range fades in at its start and out at its end, including the joins a split creates.
  Each fade is linear, matching ffmpeg's default `afade` curve, which export uses in M4. A fade
  is at most half its range, so fade-in and fade-out never overlap.
- The default length (20 ms) is set in Settings → Editing (0–1000 ms) and is stored in the edit
  so export and saved projects use the same value. It's a preference, so changing it is not an
  undo step, and undo keeps the current Settings value (since M6, the open edit's default fade,
  which differs only after restoring a project or autosave). A range can override either edge
  (0–10 s).

### Undo
- Each edit replaces the whole `EditModel` and registers the previous one on the window's
  undo manager. The editor takes that undo manager from SwiftUI's environment, so Edit → Undo/Redo
  and ⌘Z/⇧⌘Z work through the standard responder chain. Each edit is its own undo group. A drag
  (a range edge, or a gain slider) is one undo step. Opening another source clears the editor's
  undo history.

### Edited preview
- The Edited preview is an `AVMutableComposition` of the preview file (the original, remux or
  proxy) with each kept range inserted in order. Each track covers only the part of a range it
  has. The player gets a frame grid built from the kept frames, so stepping, J/K/L and seeks work
  on the joined clip exactly as they do on the source.
- ~~The timeline keeps showing the whole source in both modes. In Edited mode the playhead shows the
  source frame being played, and scrubbing into a gap jumps to the start of the next range. The
  transport shows the source timecode, plus the position in the edited clip.~~ *Superseded
  2026-12-03 (Editing model): the timeline shows only the kept sections, end to end, and the
  transport shows the edited position with the source timecode below.*
- Gain and fades are applied in an `MTAudioProcessingTap` on the composition's audio track. It
  evaluates master × range gain × the fade ramps for each sample from the tap's reported time
  range, and is not limited to `AVAudioMix` volume's 0–1 range. Changing a gain or fade updates
  the tap at once. Changing range timing rebuilds the composition, after a drag ends, keeping the
  playhead and playback.
- The Source preview plays the full file without gain or fades. Both modes use the same audio
  track, preferring the first track enabled by the container. The Source tap runs at unity, so
  the level meter works in both modes. *Since 2026-12-03 the source plays only during the first
  build for a whole-source edit. Trims and edited-preview failures show paused source frames.*
- ~~The toolbar toggle (and Clip → Preview, ⇧⌘E) needs at least one range. Deleting the last range
  returns to Source.~~ *Superseded 2026-12-03: the Source/Edited toggle and ⇧⌘E are removed; the
  player is empty with no sections.* If the composition can't be built or played, the editor
  shows a paused kept frame and the reason above the picture, with an action to retry.

### Level meter
- The tap records each buffer's peak after gain. The meter shows left and right peaks on a
  −60…+6 dBFS scale and falls 24 dB per second. It is red above 0 dBFS, where the output clips.
  It appears in the edit bar under the transport, next to master gain (since 2026-12-04; see
  [Layout](#layout-2026-12-04)).

### Keys and menus
- I, O, Escape (clear marks) and Delete/Forward Delete (delete the selected range, or the one
  under the playhead) work while the editor has focus, through the same `TransportCommand`
  mapping as the transport keys. The Clip menu lists them without key equivalents, so typing in
  the URL field isn't affected. Split at Playhead is ⌘B. Delete Range has no menu key
  equivalent, because ⌘⌫ deletes to the start of the line in the URL field.
- ~~I and O add a range once both are set.~~ *Superseded 2026-12-03: I and O cut at both points
  and select the section between.* The out point is inclusive: the frame under the playhead
  is the last frame of the section. Setting an out point before the in point (or the reverse)
  starts over with just the new mark.
- In the timeline's range lane, clicking a range selects it, and dragging within 5 points of an
  edge trims that edge. When two ranges touch, the side the pointer is on wins. In the Source
  preview the picture follows the dragged edge. *Since 2026-12-03 a click anywhere below the
  ruler selects the section and moves the playhead, and edges are dragged on the ripple timeline
  (see Editing model).*

## M4 — Export, re-encode (2026-12-03)

No blocker-policy fallbacks were needed in M4. H.264 and HEVC exports use the VideoToolbox
encoders as the spec intended. The choices below were made during the build.

### Planner and runner
- `ExportPlanner` (in `VidClipXCore`) is a pure function from the source, the edit and the export
  options to ffmpeg's arguments, so every option is unit-tested. `ExportEngine` runs the managed
  ffmpeg through `ProcessRunner`, reads `-progress pipe:1`, and publishes the result.
- Each keep-range is its own `-i` of the **original** file, opened with `-ss` one second before the
  range and `-t` half a second past it. ffmpeg then seeks to each range instead of decoding the
  whole source up to the last range, which matters for a short clip near the end of a long video.
  The cut itself is made by the filters, not by the seek.
- Video range boundaries are mapped from the preview’s frame positions to the original packet
  timestamps when the indexes correspond. The fallback converts the aligned edit times to source
  ticks. ffmpeg trims in the original video timebase and places the frames at the cumulative
  duration of the preceding ranges. This preserves tight VFR boundaries and single-frame cuts.
- Audio is trimmed against the same source timeline, aligned to the start of each kept range, and
  padded to the planned range length. After joining the video and audio ranges, the planner applies
  master gain, optional scaling and frame-rate conversion, and sets the encoder pixel format.

### Audio
- Fades are ffmpeg's default linear `afade` (`tri`), with the same lengths the Edited preview uses:
  each range's override or the default, at most half the range. A fade of zero is left out.
- Gains are linear `volume` factors (−∞ dB is `volume=0`). Unity gains are left out; a master gain
  of 0 dB is `anull`.
- Audio is AAC through AudioToolbox (`aac_at`), 192 kbit/s for mono and stereo and 384 kbit/s for
  more channels. For direct QuickTime playback, ingest matches the preview’s enabled audio track
  to the original stream ID. For remux and proxy playback, export uses the original stream mapped
  into that preview. Leading and trailing gaps stay silent, with fades measured from the edit edges.

### Video options
- **Resolution** is named by the short side (`1080p` is 1920×1080 or 1080×1920), so portrait video
  works and 90° rotation doesn't matter. A target at or above the source's short side adds no
  `scale` at all; otherwise `scale` uses `min(input, target)` on the short side and `-2` on the
  other, after ffmpeg's autorotation, so it can't upscale either. The sheet disables sizes above
  the source. Odd source sizes are cropped to even ones for 4:2:0.
- **Frame rate**: Source by default. A fixed rate below the source adds `fps=`; a rate at or above
  it is ignored (never raised), and the sheet disables rates above the source.
- **Quality**: constant quality is `-q:v` 1–100 (default 65); target bitrate is `-b:v`, with a
  suggestion by output size (8 Mbit/s for 1080p, 40 for 2160p).
- H.264 uses `-profile:v high` and 8-bit 4:2:0. HEVC uses `-tag:v hvc1` and `main`, or `main10`
  with `p010le` for 10-bit (or higher) sources. Colour tags pass through from the source.
- A keyframe about every two seconds (`-g`) keeps the clip seekable in browsers. `-allow_sw 1` lets
  VideoToolbox use its software encoder on a Mac without the hardware one (e.g. a VM) rather than fail.
- MP4 gets `-movflags +faststart`; MOV doesn't. Global metadata is kept (`-map_metadata 0`), and
  chapters are dropped (`-map_chapters -1`) because they would no longer match the cut.

### Files, progress and cancellation
- ffmpeg writes into a short, private `.vidclipx-<UUID>.vidclipx-partial` directory beside the
  destination. VidClipX checks source identity, size and modification time before encoding and
  before publication. It refuses any destination that identifies the source file. Publication
  uses an exclusive rename for a vacant path and verifies the original approved file when
  replacing an existing one.
  If the destination changed, the user has to choose it again.
- A directory lock protects running exports during cleanup. A later export in the same folder
  removes abandoned encoder output. If a concurrent write prevents restoration during publication,
  the error gives the location of the displaced file so it can be recovered.
- Progress is `out_time_us` over the kept duration, reported at the end of each ffmpeg progress
  block (`progress=continue`), held at 99% until the file is published. Speed gives the time left.
- Cancel sends SIGTERM, then SIGKILL after 3 seconds (the `ProcessRunner` default). Quitting waits
  for a running export to stop and clean up, like downloads and ingest.

### App
- The toolbar has an Export button (and File → Export…, ⌘E) once a source has at least one range.
  The sheet offers Format (H.264, HEVC, Passthrough), Resolution, Quality, Frame rate and Container.
  **Passthrough is listed but disabled with a reason** until M5 (superseded in M5: Passthrough is
  now available for H.264/HEVC sources and is their default): "Passthrough (smart render) is
  available in a later update" for H.264/HEVC sources, and "Passthrough needs H.264 or HEVC video.
  This source is VP9." for others. So the default preset in M4 is H.264, Source resolution, constant
  quality, MP4, rather than the Passthrough default in SPEC §12, which M5 brings in.
- The sheet's choices persist while the app runs (not across launches); options a new source
  can't use (a larger size or a higher frame rate) fall back to Source when the sheet opens.
  (Superseded in M6: each source keeps its own choices, autosaved with its edit, and a source
  without saved choices starts at the default preset from Settings → Export.)
- "Export…" opens a save panel each time, prefilled with `<title> (clip).mp4` (or `.mov`) in
  `<library>/Exports`, which is created if missing. The title is the download's info-JSON title
  for Library items, otherwise the file name without its extension. `/` and `:` become `-`, and the
  title is capped at 200 bytes.
- One export runs at a time, in the background, on a snapshot of the source and edit taken when the
  sheet opened. The editor stays usable, and opening another file doesn't affect the export. The
  toolbar shows the percentage with a Cancel button, then "Reveal in Finder" when it finishes.
  Failures show an alert with ffmpeg's error output when available.
- Exports go to `<library>/Exports`, a subfolder, so they don't appear in the Library sidebar, which
  scans only the top level.

## M5 — Export, passthrough / smart render (2026-12-03)

Passthrough follows SPEC §6. Two blocker-policy fallbacks were shipped; both are listed first.

### Blocker-policy fallbacks shipped
- **HEVC with cuts away from keyframes.** An HEVC export can't mix copied video with video
  re-encoded at the cuts. The `hvc1` tag that Apple players require keeps parameter sets
  (VPS/SPS/PPS) only in the sample description: ffmpeg's MP4/MOV muxer strips the in-band copies
  for `hvc1`, and Apple's decoder ignores them anyway. AVAssetReader stops with "Cannot Decode" at
  the first copied frame, even when the copied segments keep their own parameter sets in-band. The
  `hev1` tag keeps them, but AVFoundation doesn't play `hev1` at all. VideoToolbox can't be told to
  emit the source's parameter sets or different IDs. So an HEVC passthrough whose plan has both
  copied and re-encoded segments stops before encoding and shows the fallback dialog: **Snap to
  Keyframes** or **Full Re-encode (HEVC)**. *(Superseded 2026-12-03: the Export sheet detects this
  up front and asks before Export; see "Passthrough follow-up" below.)* HEVC exports whose cuts are all on keyframes (or end at
  the end of the file) are copied losslessly and pass the corpus, Main and Main 10.
- **Profiles VideoToolbox can't encode.** Re-encoded cuts must match the source, and VideoToolbox
  encodes H.264 only in Baseline, Main, High and Extended profiles with 8-bit 4:2:0, and HEVC in
  Main (4:2:0) and Main 10 (4:2:0). Other sources (H.264 High 10, High 4:2:2, High 4:4:4, 4:2:2/4:4:4
  pixel formats, HEVC Range Extensions) get the same dialog when a cut needs re-encoding. Cuts on
  keyframes still copy losslessly. *(Superseded 2026-12-03: asked in the Export sheet instead of a
  dialog; see below.)*
- **Open-GOP sources** (for example x265's default `open-gop=1`) aren't a blocker for the corpus, but
  they fail validation: a copied run of GOPs loses the leading pictures that belong to the next
  keyframe. Validation reports the missing frames and shows the dialog. Snapping hits the same
  problem, so a full re-encode is the reliable choice for such sources.

### Corpus results
Synthetic CFR sources (`testsrc2` with the frame number drawn as a 10-bit pattern, 440 Hz sine),
four ranges each: head + copied GOP + tail, a range with no keyframe, a range starting on a keyframe,
and a range running to the end of the file. All checks run in `mise run test`
(`SmartRenderIntegrationTests`).

| Source | Result |
| --- | --- |
| H.264 Constrained Baseline, 24 fps, GOP 12, MP4 + AAC | Passes: frames at every cut, copied frames bit-exact, 1 frame duration, frame count, `avc1`, A/V sync, AVFoundation decode; audio copied |
| H.264 Main, 25 fps, GOP 10, 2 B-frames, MP4 + AAC | Passes as above; with −6 dB and fades the audio is encoded once to AAC |
| H.264 High, 29.97 fps, GOP 15, 3 B-frames, BT.709, MP4 + AAC | Passes as above; keyframe-aligned ranges into MOV copy losslessly |
| H.264 High, 24 fps, GOP 12, MKV + Opus | Passes; Opus is encoded to AAC |
| HEVC Main, 24 fps, GOP 12 (closed), MP4 + AAC | Cuts off keyframes: fallback dialog (above). Snapped: passes, all frames bit-exact, `hvc1`, AVFoundation decode |
| HEVC Main 10, 24 fps, GOP 12 (closed), MP4 + AAC | Same as HEVC Main; output stays `yuv420p10le` |
| HEVC Main, open GOP | Validation fails (frames lost) and the fallback is offered |

### Segment planning
- `SmartRenderPlanner` works on the source's raw presentation timestamps (the keyframe index from
  M2) and maps them to the edit timeline with the same packet map M4 uses. Per range `[first, limit)`:
  `K1` is the first keyframe at or after `first`, `Kn` the last keyframe at or before `limit`. The
  head `[first, K1)` and tail `[Kn, limit)` are re-encoded and `[K1, Kn)` copied.
- The end of the stream counts as a keyframe boundary, as does a range end that falls exactly on a
  keyframe: nothing after it depends on the frames before it, so there is no tail. This is the
  end-of-range counterpart of "no head when `a` is a keyframe".
- A range with no keyframe is re-encoded whole. A range with exactly one keyframe and no later
  boundary has nothing to copy; its head and tail are one re-encoded segment.

### Re-encoded cuts
- VideoToolbox (`h264_videotoolbox`/`hevc_videotoolbox`) with the source's profile, its level (H.264;
  the next level VideoToolbox offers when it has no exact match, for example 3.0 for a High 1.3
  source), the source's pixel format (`yuv420p` or `p010le`), its colour primaries, transfer, matrix and
  range when ffprobe reports them (set on the frames with `setparams`, because this ffmpeg takes the
  encoder's colour tags from the frames and ignores `-color_primaries` and the like), no scaling, and the source's own frame timestamps
  (`-fps_mode passthrough`). Autorotation is disabled to keep the cuts in the same coded orientation
  as the copied frames. Constant quality 80 keeps the re-encoded frames close to the copied ones.
- The cuts are encoded without B-frames. Their decode timestamps are moved back by the copied
  segments' decode delay (`setts=dts=DTS-…`), measured from the first packet of each copied
  MPEG-TS segment. Decode timestamps then keep increasing across every join. Measuring the copies,
  rather than the source, also works for Matroska, which reports no decode timestamp after a seek.

### Copying and joining
- Copied segments are read with `-copyts` and a `noise` bitstream filter that drops every packet
  presented outside `[K1, Kn)` and every packet decoded after the keyframe at `Kn` (its decode
  timestamp comes from ffprobe at that keyframe). Thresholds sit half a timebase tick before each
  timestamp, so floating-point packet times can't land on them.
- Every segment is an MPEG-TS file, so each carries its parameter sets in-band from
  `h264_mp4toannexb`/`hevc_mp4toannexb` or the encoder. An ffconcat list gives each file its exact
  length, and the concat demuxer joins them with `-c copy` into MP4 (with `+faststart`) or MOV,
  tagged `avc1` or `hvc1`. ffprobe reads the original track's display matrix before rendering, and
  the remux restores its rotation on the joined video track. The source input supplies global
  metadata, and chapters are dropped as in M4.
- For H.264 with `avc1`, the MP4 muxer keeps the in-band SPS/PPS. Apple's decoder honours them, so
  the copied middle decodes with its own parameter sets. The corpus checks this with AVAssetReader.

### Audio
- Copied (spec §12) when no gain or fade applies (master and range gains at 0 dB and every effective
  fade 0 ms) and the codec is AAC, ALAC, MP3, AC-3 or E-AC-3. With the default 20 ms fades the audio
  is therefore encoded unless the fades are set to 0. *(Superseded 2026-12-03: passthrough ignores
  the default fade, so default settings copy the audio; see below.)*
- Copying uses whole packets. ffprobe lists the packets around each range. Each range starts at the
  packet nearest its start and takes packets until one more would overshoot the joined video by
  more than half a packet. The joins therefore stay within half a packet (10.7 ms for 48 kHz AAC)
  of the video, with no drift across ranges. Each range's packets are copied into a QuickTime file
  (which keeps the stream's timebase and takes every copyable codec), and those files are joined by
  a second ffconcat list.
- If any range isn't covered by contiguous packets, the audio is encoded instead. That happens
  when it starts late, has a gap, or ends early anywhere except at the end of the source's audio,
  where up to two packets of shortfall are accepted because encoders often end the audio a few
  milliseconds before the video.
- Otherwise the audio is encoded once to AAC over the joined timeline by the M4 planner without
  video: the same gains, linear fades, silence padding and `aac_at` bitrates.

### Validation and fallbacks
- Every passthrough output is decoded with `ffprobe -count_frames` before publication. It must
  decode without errors, with exactly the planned number of frames (or within one frame of the
  duration when the source has no frame index). Its video duration must be within one frame of the
  edit, and it must keep the source codec with the `avc1`/`hvc1` tag, source dimensions and exact
  display matrix. Transforms that cannot be restored by setting rotation alone, such as a mirrored
  matrix, fail validation and offer Full Re-encode. Its audio must start and end with the video,
  within one frame (encoded audio) or two audio packets (copied audio).
- A failed check, a blocker found while planning, or a segment or join failure throws
  `passthroughNeedsFallback` with the reason and available tool diagnostics. (Since 2026-12-03 the
  sheet resolves planning blockers before Export, so in practice the dialog follows only failures
  found after encoding.) Cancellation and
  destination or filesystem errors follow their usual handling. The staged
  file is removed and the app shows "Passthrough can't export this clip accurately" with the reason
  and three choices.
  - **Snap to Keyframes** widens each range to the keyframe at or before its start and the keyframe
    at or after its end (or the end of the video), merging ranges that come to overlap. It retries
    passthrough, which then copies everything. It only changes the export; the editor's ranges stay
    as they are. A snap must move a cut, preserve all kept video and produce a nonempty copy-only
    plan.
  - **Full Re-encode** retries the same destination with the M4 preset in the source's codec
    (HEVC for HEVC, H.264 otherwise), the original cut points and the selected container.
  - **Cancel**.
- Progress: copying, audio, re-encoding and joining fill the bar to 90%, weighted by media length
  (copies count 5%, audio copies 2%, the AAC encode 10%, the join 5%). The toolbar then shows
  "Checking…" while ffprobe decodes the result. Intermediate files live in a `work` folder inside
  the export's private staging directory. It is removed with the staging directory, including by
  the abandoned-export cleanup.

### App
- The default preset is Passthrough for H.264/HEVC sources and H.264 otherwise (SPEC §12). The sheet
  remembers the last mode chosen. A VP9 source shows H.264 without forgetting a Passthrough
  preference, and the next H.264 source opens with Passthrough again.
- With Passthrough selected, the sheet hides Resolution, Quality and Frame rate, which only apply to
  re-encodes. Its note gives the AAC or conditional audio-copy behaviour and omits audio for
  video-only sources. *(Superseded 2026-12-03: the note names the passthrough audio case; see below.)*

## M6 — Projects, autosave and settings (2026-12-03)

No blocker-policy fallbacks were needed in M6. The choices below were made during the build.

### Project file
- A `.vidclipx` file is pretty-printed JSON with sorted keys: `schemaVersion` (currently 1),
  `source`, `edit` (the M3 `EditModel`: ranges, gains, fades, master gain and the default fade)
  and `export` (the Export sheet's `ExportOptions`). An app refuses a project with a newer
  `schemaVersion`, and a damaged one, with a message; overlapping or unordered ranges are
  rejected rather than silently merged. `Project`, `ProjectSource` and `AutosaveStore` are in
  `VidClipXCore` with unit tests; encoding is stable, so an unchanged project rewrites the same
  bytes.
- `source` holds the resolved absolute `path`, `bookmark` data (a plain bookmark with no security
  scope, since the app isn't sandboxed), and the file's `size` and modification time
  (`modified`, to the nanosecond) when it was saved.
- The type `com.arktech.vidclipx.project` (conforming to `public.json`) is exported in
  `App/Resources/Info.plist`, with a document type that makes VidClipX its owner, so Finder shows
  and opens `.vidclipx` files with it. `project.yml` is unchanged. Because VidClipX isn't a
  document app (SPEC §12), the app delegate's `application(_:open:)` receives the files and
  holds them until the window's models and verified ffmpeg and ffprobe paths are ready. The window
  sends SwiftUI's `onOpenURL` deliveries through the same queue. The app has one editor, so the
  latest file request takes precedence and duplicate deliveries during an open are coalesced.
- The default export preset is saved as its own Settings value; a saved project's `export`
  restores the choices made for that source exactly, including a mode the source can't use
  (the sheet still shows H.264 for it).

### Finding the source (relink)
- Opening a project resolves the bookmark first, which follows moves and renames on the same
  volume, then the saved path. A candidate counts only when it is a regular file outside the
  Trash with the saved size and modification time. When the bookmark finds the file somewhere
  new, the project file is rewritten with the new reference once the source can play.
- When neither works (the file was deleted, copied to another disk, or changed), an alert says
  which file is missing or changed and offers Locate…. The chosen file becomes the project's
  source (new bookmark, path, size and time) after the app verifies it can play. A failed or
  cancelled open leaves the project file intact. The edit opens normalized against the new
  file's frames. If the project can't be rewritten (for example, it is read-only), the edit still
  opens and the alert suggests Save As….

### Opening, saving and the window
- File → Open… and the empty editor's Open button accept media files and projects. Opening a
  project replaces the open source after its autosave. If the source is already open and unchanged,
  the project's edit replaces the current one as an undoable "Open Project" step.
- File → Save writes to the project the open source came from or was last saved to; without
  one it acts as Save As…, which suggests `<title>.vidclipx` in `<library>/Projects` (created on
  demand; the sidebar scans only the library's top level for media). The window title shows the
  project's name while its source is open. Save checks that the source still matches the file
  version the editor opened.
- Recent projects (ten, newest first, in user defaults) are listed in the Library sidebar above
  the downloads and in File → Open Recent above recent files. A project that no longer exists is
  removed from the list when opened. Clear Menu clears both lists.
- Explicit saves are for sharing and archiving (SPEC §12), and provide a recovery option if an
  autosave write fails.

### Autosave
- Each source has one hidden project, `~/Library/Application Support/VidClipX/Autosave/<path
  hash>.vidclipx`, named with the same hash of the resolved path as the source's cache entries.
  Normal autosave restoration checks the size and modification time recorded for that path.
  It ignores permission and extended attribute changes. A replacement with the same size and
  modification time can still match an autosave.
- Changes to the edit or to the Export sheet's choices are written one second after the last
  change, so drags and typing write once. Replacing or closing the source and quitting write any
  pending change immediately. If the write fails, the snapshot stays in memory. Switching,
  closing, and quitting then offer Retry, Save As, Discard Changes, or Cancel. Opening a source
  doesn't write anything; opening a project writes its state as the source's autosave, so
  reopening the source shows the same edit.
- Restoring isn't an edit: it isn't on the undo stack and doesn't block a finished download from
  opening (the edit it replaces is autosaved first).
- A restored edit keeps its own default fade (from the project or autosave), so the editor is
  restored exactly; the edit bar shows that value. Changing Settings → Editing → Fade length
  still applies to the open edit, as in M3. Ordinary edit undo keeps the current default fade.
  Undo and redo of a same-source project replacement restore the respective project's fade.

### Settings
- Downloads (library folder, default quality) and Editing (fade length) are unchanged from M1 and
  M3. The new Export tab sets the default preset's format (Passthrough when available, otherwise
  H.264; or H.264; or HEVC) and container; re-encodes start at the source's resolution and frame
  rate with constant quality 65. The preset applies to sources without saved choices; each
  source then keeps its own. The sheet adapts unavailable choices for display and closes when
  the editor switches sources or projects.

### yt-dlp version (SPEC §3)
- Settings → Tools → yt-dlp version takes a release name (`2026.11.23` or `2026.11.23.1`). VidClipX
  downloads that release's `SHA2-256SUMS`, takes the checksum listed for `yt-dlp_macos`, and installs
  the asset through the normal tool manager (checksum verified, smoke-tested with `--version`) beside
  the pinned version. On success the resolved spec (version, URL, checksum) is saved in user
  defaults and replaces the pinned yt-dlp in the manifest at every launch, without fetching the
  checksums again; downloads started afterwards use it. A failed check or install keeps the version
  that was in use and shows why.
- Restore Default (or entering the bundled version) verifies the pinned yt-dlp, reinstalling it
  if needed, before switching and clearing the override. If it fails, the override remains active.
  Installed versions stay on disk so a running download keeps its executable. Local editing and
  export use ffmpeg and ffprobe independently of the downloader's readiness.

## Passthrough follow-up (2026-12-03)

Two decisions the user made on the M5 passthrough export (SPEC §12), plus the implementation
choices below. No blocker-policy fallbacks were needed.

### Q1: blocked plans are decided in the Export sheet
- `SmartRenderPlanner.plan(source:edit:)` returns the segments and a `SmartRenderBlocker` (kind
  and message). The engine calls it and still refuses a blocked plan; the sheet calls
  `SmartRenderPlanner.check(source:edit:)`, which wraps the same `plan` call, so the two can't
  disagree. Blocked means: any HEVC plan with a re-encoded segment, including a range inside one
  GOP (message starts
  "HEVC cuts must be on keyframes to export without re-encoding"), or any re-encoded segment when
  `SmartRenderEncoder.matching` rejects the source's profile or pixel format (the message names
  the profile, for example "H.264 High 10", or the pixel format).
- The check runs when the sheet opens. The sheet's request is a snapshot of the edit taken at that
  point and the sheet is modal, so the edit can't change while it is open. The check doesn't
  depend on the other options; the notice shows only while Passthrough is selected.
- The sheet and post-export dialog offer Snap to keyframes when it moves a cut, preserves every
  kept range and produces a nonempty copy-only plan. Otherwise Full re-encode uses the original
  cut points. The sheet rounds up the largest move of any range edge to its keyframe
  (`largestSnapShift`), measured before overlapping ranges merge.
- Export runs the chosen strategy directly. Snap starts a passthrough of the snapped edit (export
  only; the editor's ranges are unchanged). If that export then fails validation, the existing
  dialog offers only Full Re-encode, as after a snap retry in M5. Full re-encode uses the same
  preset as the dialog's Full Re-encode: the source's codec (HEVC for HEVC, H.264 otherwise) at
  the source's size and frame rate with constant quality 65, the original cut points and the
  selected container.
- The post-export dialog still covers validation failures (for example open GOP), segment and join
  errors.

### Q2: no default fades in passthrough
- `SmartRenderPlanner.passthroughEdit` sets the edit's default fade to 0; the engine applies it to
  the whole passthrough job, so both the copy decision and the AAC encode (when a gain or override
  forces one) leave out the default fade. Per-range overrides above 0 and any non-zero master or
  range gain still apply. An explicit 0 ms override is not an adjustment.
- `SmartRenderPlanner.passthroughAudio` returns the case the sheet's note names: eligible to copy, encoded for
  adjustments, or encoded because the codec can't be copied. When the codec can't be copied, that
  reason is shown even if there are also adjustments, because removing them wouldn't allow a copy.
  `canCopyAudio` now means the same as `passthroughAudio == .copy`.
- The sheet says audio is copied when packet timing allows and that default fades are skipped.
  The engine encodes eligible audio when its packets don't cover a range (late start, a gap, or
  an early end away from the end of the stream).
- The re-encode planner and the Edited preview are unchanged and keep the default fades.

### Tests
- `SmartRenderPlannerTests` cover the plan/blocker pairing, the sheet check (snap offered, distance,
  no snap when it can't help, unblocked plans) and the passthrough audio cases.
- The passthrough corpus (`SmartRenderIntegrationTests`) now builds its edits with the editor's
  default 20 ms fade: the H.264 corpus copies the audio packets unchanged under default settings, a
  gain plus a fade-out override encodes once to AAC with no fade-in at the first cut and the
  override's fade at the end, and a master gain alone encodes without the default fade.
- `ExportModelTests` cover the HEVC notice with Snap and with Full re-encode (no dialog), the
  unsupported H.264 profiles, unblocked plans, the only-re-encode case, a failed snap still offering
  Full Re-encode, and the audio notes.

## Editing model: scissors, delete and the ripple timeline (2026-12-03)

The user chose an iMovie-style editing model (SPEC §4.4, §4.5, §12 "Editing model"). No
blocker-policy fallback was needed: multi-selection for marks across a cut shipped as asked.

### Starting state
- `EditorModel.show` restores the session's saved edit; with none, it uses
  `EditModel.wholeSource(in:defaultFade:)`: one range from the first frame boundary to the end of
  the source. It is the initial state, not an undo step, and the project model treats it as the
  unsaved baseline, so opening a source still writes no autosave until something changes.
- A source with a nonzero first presentation time starts its section at the first frame, so the
  edited clip starts there too.
- The `EditModel` JSON and the project/autosave schema are unchanged; old projects and autosaves
  restore exactly, including an empty edit.

### Mapping (VidClipXCore)
- `EditedLayout` lays the sections end to end and maps edited ↔ source frames and times, the
  drawing positions of sections, keyframes and waveform pieces, and hit-testing (an edge within
  reach, or the section under the pointer; on a shared cut the side the pointer is on wins).
  It has no per-frame table, so the timeline and transport can build it on every update.
  `EditedTimeline` (the player's frame grid) is now built from it.
- Positions underneath stay source frames: the playhead is the player's source frame mapped into
  the current layout, and pending in/out marks are stored as source frames. A position in a
  deleted part maps to the start of the next section, so the playhead lands there after a delete.
- `EditModel.split(atEditedFrame:)`, `markSection(fromSourceFrame:throughSourceFrame:)` (and its
  edited-frame form) and `trimEdge(_:ofRange:from:by:)` are the edit operations on the ripple
  timeline, with unit tests.

### Player
- During the first build of a whole-source edit, the source preview drives the picture and
  transport. The edited composition replaces it, keeping the frame and playback. For a saved
  cut, the player waits for the edited composition.
- A split or a mark leaves the same frames in the same order (`EditedLayout.keptSpans`), so the
  loaded composition is kept and only its timeline and gain envelope change; no reload or
  flicker. Deletes and trims unload the previous item while the composition rebuilds.
- With no sections the player is emptied (the playhead's source frame is remembered), the
  timeline and the picture show "All sections deleted.", and Export is disabled. Undo builds
  the clip again at the remembered frame. **Restore Whole Video** also works after reopening
  an empty saved edit and can be undone in one step.
- If the composition can't be built or played, the source shows a paused kept frame with the
  reason above the picture. **Retry Preview** rebuilds the composition for the existing edit.

### Timeline
- The canvas draws the layout: ruler in edited time; keyframes, waveform and filmstrip mapped
  section by section (filmstrip tiles start at each section's start, so a tile never mixes two
  sections); numbered section bars; a divider at each cut; selected sections tinted and outlined
  through every row.
- Edge drags report the pointer's movement since the grab (`TimelineRangeDrag.moved(by:)`); the
  editor applies it to the edge's source position when the drag began. Inward drags trim as in
  M3; outward drags recover deleted source up to the neighbouring section (`moveEdge` clamps).
  A start edge stays in place on the ripple timeline while its content slides, as in other
  ripple editors.
- While an edge is dragged the player shows the source at the edge frame (the composition can't
  follow until it is rebuilt) and the composition is rebuilt when the drag ends, one undo step.
- While an edge is dragged only the canvas width changes, so the edge stays under the pointer.
  When the drag ends, or after other edits, a zoomed-in timeline keeps its scale and a fitted one
  fits again.

### Selection, keys and wording
- The selection is a set of sections (`selectedRangeIDs`). A click, split or edge drag selects
  one; marking across a cut selects every section between, and Delete removes them all as one
  undo step ("Delete Sections"). The edit bar shows gain and fades when one section is
  selected, and a Delete button for several (the inspector did until 2026-12-04).
- Scissors and Delete sit in the transport bar next to the play controls, with tooltips "Split
  at Playhead (⌘B)" and "Delete Section (⌫ Delete)". Delete and Forward Delete still map to
  `TransportCommand.deleteRange` only while the editor has focus, so the URL field is unaffected.
- User-facing text says "section" (menus, edit bar, undo action names such as "Split Section",
  "Mark Section", "Adjust Section", the export summary). Code names (`KeepRange`, `ranges`,
  `TransportCommand.deleteRange`) are unchanged.

### Tests
- `EditedLayoutTests` (VidClipXCore): whole-source start, edited ↔ source mapping for frames,
  times and drawing, hit-testing, split at an edited frame, delete closing up, marks (including
  across a cut) and ripple trims.
- `EditingTests` (app): whole-section open, scissors without a reload, delete and ripple with
  steps and Home/End in the edited clip, I/O marking, edge trims both ways, the empty state and
  undo, build and playback failures, and timeline clicks and drags.
- `EditorFixture(startsEmpty:)` keeps the old empty start for tests that build their own
  sections; `EditorFixture.neverBuild` keeps the player on the source for tests about source
  playback and replacement.

## Layout (2026-12-04)

Editing controls moved under the video, the inspector became details only, and the toolbar now
matches the sidebars. Behaviour (editing, undo, autosave, export, downloads) is unchanged.

### Edit bar
- A compact bar between the transport and the timeline, in the editor's own background. It holds
  master gain and the level meter, the selected section's number, gain and fade-in/out (reusing
  `GainControl` and `FadeControl`, so undo names and accessibility labels are unchanged), "N
  sections selected" with Delete Sections, and the I/O mark hint while a mark is pending.
- It picks the widest arrangement that fits on one row (`ViewThatFits`): everything inline; then
  the "Edge fades … Change…" item shortened to one **Edge fades N ms** button; then the selected
  section's fades behind a **Fades** popover. When even that is too wide it wraps whole groups
  onto more rows (`EditBarLayout`), never scrolling or clipping. Every group is a single line, so
  measuring at small widths can't make the bar tall.
- The edge-fade default is always in the bar when the source has audio, so a restored project's
  saved value (which can differ from the app preference) can be read and changed with nothing or
  several sections selected (review fix, 2026-12-04). It is its own group, so it wraps on its own.
- **Keyboard:** the editor's shortcuts (Space, arrows, J/K/L, I/O, Delete…) are handled on the
  player, which takes focus when clicked or when a video opens, and by the timeline's own key
  handler. Before this change the whole editor column was the focus target, which would have put
  the edit bar's fade field, sliders and steppers inside it, so Delete in the fade field could
  delete the section (review fix, 2026-12-04).
- The transport's level meter moved into the edit bar rather than showing twice. That lowered the
  editor's minimum width by about 100 pt. The player's minimum height went from 200 to 140 pt so
  a wrapped edit bar still fits at the window's minimum height.
- **The section list was dropped.** The timeline shows numbered sections, Scissors and Delete are
  in the transport, Mark In/Out and Clear are in the Clip menu (and I, O, Escape), and the
  transport shows the edited clip's end timecode. The selected section's first and last frames
  and length, which the list showed, are the tooltip on "Section N" in the edit bar. In place of
  the list's rows for VoiceOver, each section drawn on the timeline is an accessibility button
  ("Section N", with its source timecodes as help) that selects it and moves the playhead to its
  start, like clicking it (review fix, 2026-12-04).
- "Gain and fades apply to playback and export." is now the master group's tooltip.

### Inspector
- Two groups of details: **Source** and **Video** (the audio stream is an "Audio" group inside
  Video). The panel measures the stacked details at its own width (a hidden copy in the
  background) and compares that with its height (`InspectorLayout.isStacked`): stacked with no
  picker when they fit, otherwise a segmented Source | Video picker with one shown. The choice
  is kept in memory for the run (`InspectorTab.remembered`).
- The details are a `ScrollView` with `.scrollIndicators(.never)` rather than a grouped `Form`: a
  form has no natural height to measure, and `.hidden` still shows scroll bars on macOS when a
  mouse is connected. Rows are `LabeledContent` in `GroupBox`es, label left and value right;
  long values wrap.

### Toolbar colour
- **Why it differed:** on macOS 26 and later `NavigationSplitView`'s Library sidebar and the
  inspector are Liquid Glass panels (`NSGlassEffectView`) that reach the top of the window. The
  title bar over the editor is a scroll-edge strip (`NSScrollPocket`) drawn over the window's
  opaque content background, and that strip also covered the top of the inspector. Measured on
  macOS 27: dark sidebar (36, 37, 52) vs toolbar (38, 39, 46); light (242, 242, 243) vs white.
- **Fix:** `.toolbarBackgroundVisibility(.hidden, for: .windowToolbar)` removes the strip, so the
  inspector's own glass shows at its top. Above the editor, `titlebarMatchesSidebars()` fills the
  title bar's safe area with the same glass as the sidebars. After the fix every sampled point
  (sidebar, toolbar over the editor and over the inspector) reads the same in both appearances.
- AppKit gives split-view sidebars a dedicated glass variant (18 for the sidebar, 19 for the
  inspector) that has no public API; a public `NSGlassEffectView` is lighter (50, 51, 60 in dark).
  The editor's strip sets that variant through key-value coding (`SidebarGlassVariant`) only when
  `NSGlassEffectView` has both `set_variant:` and `_variant`. KVC then calls those accessors
  directly, so it can't raise the undefined-key exception Swift can't catch. It reads the value
  back and logs (category `SidebarGlass`) when the variant is missing or doesn't apply. The strip
  then falls back to plain glass. `LayoutTests` fails on an OS where the variant no longer applies,
  so a macOS update that removes it shows up in the tests instead of as a silent colour change. Public alternatives tried: `.toolbarBackground`
  styles, `NSVisualEffectView` materials (they depend on what is behind the window) and
  `.containerBackground(.thinMaterial, for: .window)` (close, but tints the whole editor and still
  doesn't match). Before macOS 26 the strip is the behind-window `.sidebar` material that sidebars
  use there.

### Known limits
- At the window's minimum width (820 pt) with both sidebars open, the editor still needs about
  590 pt for the transport bar, so the split view is wider than the window and the outer columns
  are cut off, as before this change. The edit bar itself fits. Fixing that needs a narrower
  transport or a larger minimum window width, which this change doesn't make.

### Tests
- `LayoutTests` (app): edit bar row wrapping, the stacked-or-tabbed decision and remembered tab,
  and that the edit bar fits 480 pt with a section selected, a custom fade and a pending mark,
  growing taller instead of wider, and with two sections selected. A hosted inspector shows no
  picker when tall and the picker when short, and a Video choice carries over to a new
  inspector. Timeline sections are accessible buttons that select their section and follow
  deletes. The glass variant is guarded and still applies on the OS under test.

## Source change checks (2026-12-15)

- Changing permissions or writing an extended attribute advanced ctime and reproduced the
  export failure. Ingest, export, project saves and reuse of an open source now compare resolved
  path, device, inode, size and nanosecond mtime. A replacement still fails even if size and
  mtime match. A same-inode rewrite that preserves both cannot be detected by this check.
- The cache key and record comparison leave out ctime too (cache format 5). With ctime in the
  key, a metadata change between sessions rebuilt proxies, and two overlapping ingests of one
  file across a permission change used different keys, so the first to publish pruned the
  other's staged preview. Format 4 entries are pruned the next time their path is ingested.
  Pruning also keeps any entry another ingest is still staging.
- A source that can't be read when exporting (moved, deleted, volume disconnected) reports
  that it can't be found, not that it was modified, and offers no Reopen.
- If the failed export's source is still open, **Reopen** loads the current version and keeps
  the live edit. The playhead and pending in and out points move by time, so a different frame
  rate keeps them on the same moments. A successful reload autosaves the edit against the new
  version. Reopen keeps the current session, its edit and its autosave untouched when the path
  now resolves to another file (whose autosave the edit would replace), when the new version
  ends before part of a kept section (allowing one frame), or when reading it fails. The export
  alert stays up if the editor declines to replace the source.
