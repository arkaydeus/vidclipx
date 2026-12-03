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
verbatim and adds the hint with a button to Settings → Tools. A yt-dlp version override UI
does not exist yet (see SPEC §11).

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
  `thumbnails/h120/<frame>.jpg`. The version hash covers the format version, the resolved path,
  the size and the mtime in nanoseconds. Opening a changed file therefore misses the cache.
  Older versions of that path are removed after a successful replacement.
- ffmpeg writes to a unique `.partial` file. Ingest publishes it after indexing, preview
  validation and a final check of the source fingerprint. Failure and cancellation wait for
  tool exit and remove any staged output before returning.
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
  identity, gain and fade-in, and takes the fade-out of whichever range ends last. Adjacent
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
  undo step, and undo keeps the current Settings value. A range can override either edge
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
- The timeline keeps showing the whole source in both modes. In Edited mode the playhead shows the
  source frame being played, and scrubbing into a gap jumps to the start of the next range. The
  transport shows the source timecode, plus the position in the edited clip.
- Gain and fades are applied in an `MTAudioProcessingTap` on the composition's audio track. It
  evaluates master × range gain × the fade ramps for each sample from the tap's reported time
  range, and is not limited to `AVAudioMix` volume's 0–1 range. Changing a gain or fade updates
  the tap at once. Changing range timing rebuilds the composition, after a drag ends, keeping the
  playhead and playback.
- The Source preview plays the full file without gain or fades. Both modes use the same audio
  track, preferring the first track enabled by the container. The Source tap runs at unity, so
  the level meter works in both modes.
- The toolbar toggle (and Clip → Preview, ⇧⌘E) needs at least one range. Deleting the last range
  returns to Source. If the composition can't be built or played, the editor falls back to Source
  and shows why above the picture.

### Level meter
- The tap records each buffer's peak after gain. The meter shows left and right peaks on a
  −60…+6 dBFS scale and falls 24 dB per second. It is red above 0 dBFS, where the output clips.
  It appears in the transport bar and in the inspector's Audio section.

### Keys and menus
- I, O, Escape (clear marks) and Delete/Forward Delete (delete the selected range, or the one
  under the playhead) work while the editor has focus, through the same `TransportCommand`
  mapping as the transport keys. The Clip menu lists them without key equivalents, so typing in
  the URL field isn't affected. Split at Playhead is ⌘B. Delete Range has no menu key
  equivalent, because ⌘⌫ deletes to the start of the line in the URL field.
- I and O add a range once both are set. The out point is inclusive: the frame under the playhead
  is the last kept frame. Setting an out point before the in point (or the reverse) starts over
  with just the new mark.
- In the timeline's range lane, clicking a range selects it, and dragging within 5 points of an
  edge trims that edge. When two ranges touch, the side the pointer is on wins. In the Source
  preview the picture follows the dragged edge.
