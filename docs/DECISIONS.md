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
- A finished download opens in the editor. Quitting during an ingest waits for ffmpeg/ffprobe to
  stop and for partial files to be removed, the same as a download.
