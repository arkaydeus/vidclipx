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
