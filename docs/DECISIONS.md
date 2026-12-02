# Build decisions

Decisions taken while building VidClipX, newest milestone last. Product decisions agreed
with the user are in [SPEC.md §12](SPEC.md#12-decisions-2026-12-02); this log records the
technical choices made during implementation, including any fallback shipped under the
blocker policy.

## M1 — Download (2026-12-02)

No blocker-policy fallbacks were needed in M1.

### Format selector: codec preference at the exact height first
The spec's selector shape (`bv*[height<=H][vcodec^=avc1]+ba[ext=m4a] / bv*[height<=H][vcodec^=hvc1]+ba / bv*[height<=H]+ba / b`)
ranks codec above height: on YouTube, where H.264 stops at 1080p, choosing 2160p would
download 1080p H.264. The picker is meant to label what you get (e.g. "2160p · VP9 (needs
preview proxy)"), so each height option generates:

```
bv*[height=H][vcodec~='^(avc|h264)']+ba[ext=m4a] / …+ba
/ bv*[height=H][vcodec~='^(hvc1|hev1|hevc|h265)']+ba[ext=m4a] / …+ba
/ bv*[height=H]+ba[ext=m4a] / …+ba
/ (the same three tiers with [height<=H])
/ b[height<=H] / b
```

The `height<=H` tiers keep the spec's chain as a fallback if the formats change between the
metadata fetch and the download. The codec filters use regexes so `avc3`, `hev1` and sites
that report `h264`/`h265` also match. Checked against a real 4K YouTube video with the
pinned yt-dlp: 2160p → AV1 + m4a, 1080p → H.264 (avc1) + m4a, audio only → m4a.

"Best" is yt-dlp's own `bv*+ba/b`. Its label is a prediction (highest resolution, then fps,
then yt-dlp's codec order AV1 > VP9 > HEVC > H.264). Audio-only (`ba[ext=m4a]/ba[acodec^=mp4a]/ba`)
is only offered when the site has separate audio streams.

### `--ffmpeg-location` is a symlink directory
yt-dlp finds `ffprobe` next to `ffmpeg`, but the tool manager installs them in separate
versioned folders. Each invocation points `--ffmpeg-location` at
`~/Library/Caches/VidClipX/ffmpeg-location/<hash>/`, which holds symlinks to the managed
`ffmpeg` and `ffprobe`. It is recreated automatically if the caches are cleared, and a new
pin gets a new directory. Other always-on flags: `--ignore-config` (a user's yt-dlp config
can't change behaviour), `--no-playlist`, `--color never`, and `--cache-dir` inside
VidClipX's caches.

### File names cap the title at 200 bytes
The output template is `%(title).200B [%(id)s].%(ext)s` rather than `%(title)s …`. Long titles
(especially with emoji) can otherwise exceed macOS's 255-byte file-name limit once
`[<id>].info.json` is added, which makes yt-dlp fail. Short titles are unaffected.

### Partial files and cancellation
Downloads use `--paths temp:<library>/.vidclipx-partial/<uuid>` so in-progress files never
appear in the library. On cancel, the process group gets SIGTERM, then SIGKILL after 3 s
(`ProcessRunner`). `ProcessRunner.stream` gained an `onExit` callback so the downloader can
wait until yt-dlp has really exited before it deletes the temp folder and any sidecars this
download created (files containing `[<id>]` that were not in the library before it
started). The UI shows "Cancelling…" until then, which also guarantees two yt-dlp downloads
never overlap.

### Progress parsing
`--progress-template` prints raw numbers (downloaded/total/estimated bytes, speed, ETA,
fragment index/count, codecs) separated by `|`, rather than yt-dlp's formatted
`_percent_str`, which can contain padding and colour codes. Post-processor steps (merging,
thumbnail conversion) get their own template, and `--print after_move:filepath` reports the
final path.

### "Wait" in the one-download-at-a-time prompt
"Wait" keeps the current download running and holds the new URL; when the current download
ends (finished, failed or cancelled), the new URL's Download sheet opens. Only one URL is
held — a later one replaces it — so this is not a download queue (out of scope for v1).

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
