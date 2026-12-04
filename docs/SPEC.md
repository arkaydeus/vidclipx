# VidClipX — Product & Technical Spec (v1)

Status: draft for review · 2026-12-02 · decisions recorded in §12

## 1. Summary

VidClipX is a native macOS app for downloading videos (via yt-dlp), cutting them into
a single clip made of one or more kept ranges, adjusting audio, and exporting as
H.264 or HEVC using hardware encoding — or passing the original encoded video through
with frame-accurate "smart render" cuts.

## 2. Platform & distribution

| Item | Decision |
| --- | --- |
| Language / UI | Swift 6 (strict concurrency), SwiftUI + Observation, AppKit where needed (player view, timeline) |
| Minimum OS | macOS 15 |
| Architecture | Apple Silicon first (arm64); Intel not a v1 target |
| Distribution | Developer ID signed, notarized, hardened runtime, **not sandboxed** |
| App name | VidClipX |
| Bundle ID | `com.arktech.vidclipx` (decided 2026-12-02, §12) |
| Signing | The user's Developer ID certificate; notarization with the `orkestrator-notary` notarytool keychain profile (§12) |

## 3. External tools (managed, not bundled)

The app never ships third-party binaries. It downloads pinned versions on demand into
`~/Library/Application Support/VidClipX/tools/<tool>/<version>/` and verifies each
download against a SHA-256 checksum.

| Tool | Purpose | Source |
| --- | --- | --- |
| yt-dlp | Downloading and metadata | Official `yt-dlp_macos` release asset (GitHub); verified against the release's `SHA2-256SUMS` |
| ffmpeg + ffprobe | Merging and remuxing downloads, proxies, keyframe probing, export | Martin Riedl's static macOS arm64 **release** builds (`ffmpeg.martin-riedl.de`); separate `ffmpeg.zip` and `ffprobe.zip`, each with a published `.sha256` |
| Deno | JavaScript runtime that yt-dlp needs to solve YouTube challenges | Official `deno-aarch64-apple-darwin.zip` release asset (GitHub), with its `.sha256sum` |

### Initial pins (verified 2026-12-02)

| Tool | Version | URL | SHA-256 |
| --- | --- | --- | --- |
| yt-dlp | 2026.11.23 | `https://github.com/yt-dlp/yt-dlp/releases/download/2026.11.23/yt-dlp_macos` | `57654854886d0398a798895aadf5173e2749fbb5e249b9f3728022ab376e11fb` |
| ffmpeg | 9.1 | `https://ffmpeg.martin-riedl.de/download/macos/arm64/1795207104_9.1/ffmpeg.zip` | `1f66e9a690a7f1c9e60b012379f8869c11818d1797f45b21dbb2f2564ba61ae1` |
| ffprobe | 9.1 | `https://ffmpeg.martin-riedl.de/download/macos/arm64/1795207104_9.1/ffprobe.zip` | `6ef2df5f575042923a28537ab37adf936f28bf3e7b85de23a1447ed447ec1dbd` |
| Deno | 2.9.8 | `https://github.com/denoland/deno/releases/download/v2.9.8/deno-aarch64-apple-darwin.zip` | `9f0bf660393da2eaff044cdc7444cb08c73f235849b61d224d825a194ce7c98e` |

What was checked for each pin:
- **yt-dlp:** universal binary (arm64 + x86_64), minimum macOS 11, ad-hoc signed.
- **ffmpeg and ffprobe:** link only system frameworks (no Homebrew or other libraries),
  minimum macOS 12, signed with a Developer ID (Martin Riedl, KU3N25YGLU) with hardened
  runtime. They include `h264_videotoolbox`, `hevc_videotoolbox`, `aac_at` and the
  libdav1d/vp9 decoders, and hardware H.264 and HEVC test encodes produced valid
  `avc1` and `hvc1` MP4s.
- **Deno:** signed with a Developer ID (Deno Land Inc., 2H4KBF436B), minimum macOS 12.
- **Together:** `yt-dlp -J` against a YouTube video, using only these managed tools, returned
  formats up to 2160p. H.264 (avc1) went up to 1080p; above that only VP9/AV1 were offered.
- **ffmpeg URL stability:** the provider's versioned URLs include a build timestamp, and its
  release history goes back to 2022. A 2022 build (5.0) was still downloadable.

### Tool manager behaviour
- The pins live in a bundled manifest (`tools.json`), which records the tool, version, URL,
  sha256, archive type and binary path inside the archive.
- On launch the app checks each tool. Any tool that is missing or fails its checksum is
  downloaded with progress shown in a first-run or "Tools" sheet. Installs are atomic:
  download to a temp folder, verify, extract, `chmod +x`, then move into place.
- The app **always uses its own managed copies**, even when the tool is also on PATH,
  so behaviour is reproducible.
- Settings → Tools shows the installed versions. You can override the yt-dlp version,
  because YouTube changes often break older releases. A custom version is checked
  against that release's `SHA2-256SUMS`. The bundled default can be restored at any time.
- yt-dlp is always invoked with `--ffmpeg-location <managed>` and
  `--no-js-runtimes --js-runtimes deno:<managed path>`, so whatever happens to be
  installed on the system never changes which tools are used. It also gets
  `--ignore-config`, so a user's own yt-dlp config file can't change behaviour either.
  Because yt-dlp looks for `ffprobe` in the same directory as `ffmpeg`, `<managed>` is a
  small directory of symlinks to the two managed binaries, in
  `~/Library/Caches/VidClipX/ffmpeg-location/<hash of their paths>/`.
- Installed versions stay available so another window or app instance can keep
  using its pinned path.

> JS runtime: **Deno** (decided). yt-dlp (checked against 2026.10.26) supports deno, node,
> quickjs and bun. Deno is enabled by default and has the highest priority.

## 4. Features (v1)

### 4.1 Download
- Paste a URL, or drop one on the window.
- The app fetches metadata (`yt-dlp -J`) and shows the title, thumbnail, duration and a
  **quality picker** built from the formats that are actually available
  (e.g. 2160p / 1440p / 1080p / 720p / 480p / audio-only, plus "Best").
- A chosen height is a cap. At or below it the codec preference is **H.264 > HEVC >
  anything else**, including combined streams. For separate audio, prefer m4a, then AAC
  in another container, then the best remaining audio.
- The picker shows the codec and actual height, with the cap included when it differs
  (e.g. "2160p max · 1080p · H.264"). Best uses yt-dlp's own selected tracks. Audio only
  uses a separate audio stream when available and extracts audio from a combined stream otherwise.
- Progress (percent, speed, ETA) is parsed from `--newline --progress-template`. Downloads
  can be cancelled (SIGTERM, then SIGKILL).
- Output goes into a library folder that you can change in Settings (default
  `~/Movies/VidClipX`), named `<title> [<id>].<ext>`, with yt-dlp's info JSON and a jpg
  thumbnail beside it. All job files stay in a private directory under `.vidclipx-partial`
  until yt-dlp succeeds. VidClipX publishes the validated output with its sidecars, and
  removes the job directory on completion, cancellation or failure.
- Errors from yt-dlp are shown verbatim, with a hint to update yt-dlp when the failure
  looks like an extractor breakage.

### 4.2 Open local files
- File → Open, drag-and-drop onto the window, and recent files.

### 4.3 Media ingest & preview proxy
- Files AVFoundation can play (H.264/HEVC in MP4 or MOV) are previewed directly.
- H.264/HEVC inside MKV or WebM is losslessly **remuxed** to MP4.
- Other supported media (VP9, AV1 and so on) gets a **hardware-encoded H.264 preview proxy**
  (`h264_videotoolbox`). The original is always kept, and export always reads from it.
- Ingest also probes the original with ffprobe: streams, frame rate, duration and the
  **keyframe index**, which the timeline and smart render use. Local ingest accepts standalone
  video and audio files such as MP4, MOV, MKV, WebM, MPEG-TS, WAV, MP3 and FLAC. Playlists and
  other inputs that require opening separate media files are outside local ingest.

### 4.4 Player, scrubbing & timeline
- AVPlayer-based preview with frame-accurate seeking while paused and coalesced seeks
  while dragging.
- Transport: play/pause (space), J/K/L shuttle (repeat to go faster), ←/→ to step one
  frame, ⇧←/⇧→ to step one second, Home/End, and **Scissors** (split at the playhead, ⌘B) and
  **Delete** (delete the selected section, ⌫) buttons next to them. The timecode is the
  playhead's position in the edited clip, with the source timecode of the same frame below it.
- **Ripple timeline** (2026-12-03): the timeline shows the edited clip, the kept sections end to
  end in source order with no gaps and a divider at each cut. Deleting a section closes the gap.
  - a filmstrip of thumbnails (`AVAssetImageGenerator`, cached), tiled per section,
  - an audio waveform (peaks from `AVAssetReader`, cached to disk per source),
  - keyframe tick marks (from the ffprobe index),
  - the source caches mapped section by section into edited time (`EditedLayout`),
  - sections as numbered bars; clicking a section selects and highlights it and moves the
    playhead there; dragging a section edge trims it and snaps to frames,
  - zoom (pinch, ⌘+/⌘−) and scroll over the edited clip's length,
  - with every section deleted, an empty state with **Restore Whole Video** and an Undo hint
    when undo is available. Restoring the whole video is one undoable edit.
- The player plays the **edited clip**: the kept sections with the audio adjustments, built
  from an `AVMutableComposition` plus an `AVAudioMix`. The source can drive transport while the
  first composition builds for a whole-source edit. Timing changes unload stale playback and
  suspend playback, stepping, J/K/L and Home/End until the new composition is available. If a
  build or playback fails, the editor shows a paused kept frame and offers **Retry Preview**.
  There is no Source/Edited toggle (2026-12-03).

### 4.5 Cutting
- The edit is **one or more sections** (keep-ranges in source time). Export joins them in
  source order into one file. The interface calls them sections (2026-12-03).
- A newly opened video with no saved edit starts as **one section covering the whole video**,
  so Export works straight away. A restored autosave or project keeps exactly what was saved,
  including no sections at all.
- **Scissors** (⌘B) splits the section under the playhead at the frame boundary there and
  selects the right-hand part. **Delete** (the Delete or Forward Delete key while the editor has
  focus, or the transport button) removes the selected section, or the one under the playhead.
- **I/O mark a section**: I sets an in point and O an out point at the playhead. Once both are
  set, the timeline is cut at both points and the section between them is selected, so Delete
  removes it. Marks across a cut select every section between them. Escape clears the marks.
- Dragging a section edge inward trims it; dragging it outward recovers deleted source frames,
  up to the neighbouring section. Sections stay in source order and never overlap; the edit
  model normalizes them.
- Undo/redo for every edit through `UndoManager`; each split, delete, mark and drag is one step.

### 4.6 Audio
- **Master gain**, from −∞ to +12 dB, with a level meter during playback.
- **Per-range gain**, in dB.
- **Fades at range edges**: fade-in and fade-out with an adjustable length (default 20 ms)
  so joins don't click. Each range can override the global default. Passthrough exports don't
  apply the default length, only per-range overrides (§12).
- Waveform display (see 4.4).
- Planned for v2: loudness normalization (EBU R128 / target LUFS).

### 4.7 Export
| Mode | Video | Audio |
| --- | --- | --- |
| **H.264** | Hardware `h264_videotoolbox` | AAC |
| **HEVC** | Hardware `hevc_videotoolbox`, tagged `hvc1` for Apple compatibility | AAC |
| **Passthrough (smart render)** | Copies the original stream and re-encodes only near cut points (see §6) | Copied when there are no gains or per-range fades and the codec and packet timing allow it (see §12), otherwise AAC |

- Re-encode options: resolution (Source / 2160 / 1440 / 1080 / 720), quality as either
  constant quality (VideoToolbox `-q:v`) or a target bitrate, and frame rate (Source by default).
- Container: MP4 by default; MOV is optional.
- Passthrough is only offered when the source video codec is H.264 or HEVC. Otherwise it
  is shown disabled with the reason.
- Export runs in the background with progress parsed from ffmpeg `-progress pipe:1`, can be
  cancelled, and offers "Reveal in Finder" when it finishes.

### 4.8 Projects
- Save and restore a `.vidclipx` project: a JSON file holding a reference to the source
  file (bookmark data plus path), the ranges, audio settings and export settings.
- If the source file has moved, the app asks you to relink it.
- (Built in M6: the file has a schema version; the type is exported so Finder opens it in
  VidClipX; edits also autosave per source, see §12 and [DECISIONS.md](DECISIONS.md).)

## 5. Architecture

```mermaid
flowchart LR
  UI[SwiftUI views<br/>Library · Editor · Export · Settings] --> VM[@Observable models]
  VM --> Core[VidClipXCore package]
  Core --> TM[ToolManager]
  Core --> DL[Downloader<br/>yt-dlp]
  Core --> ING[Ingest<br/>ffprobe · remux · proxy]
  Core --> ED[EditModel<br/>ranges · audio]
  Core --> PRV[PreviewBuilder<br/>AVComposition + AudioMix]
  Core --> EXP[ExportEngine<br/>ffmpeg planner + runner]
  TM & DL & ING & EXP --> PR[ProcessRunner<br/>async lines · cancel]
```

- **Project layout:** an Xcode app target (UI, signing) plus a local Swift package,
  `VidClipXCore`, that holds all logic that doesn't need a UI, so it can be unit-tested
  with `swift test`.
- **Time model:** all times are stored as rational `CMTime` (value/timescale) and snapped to
  the source frame grid. Floating-point seconds are never used for edit points.
- **ProcessRunner:** an `async` wrapper around `Process` that streams stdout and stderr lines
  as `AsyncStream`, supports cancellation (SIGTERM → grace period → SIGKILL), and captures
  logs for diagnostics.
- **Export is ffmpeg-based for every mode.** This handles sources AVFoundation can't read
  (VP9/AV1 originals) and keeps a single pipeline. AVFoundation is used only for preview,
  thumbnails and the waveform.
  - The re-encode path uses `filter_complex`: per-range `trim`/`atrim`, `volume` and
    `afade`, then `concat`, then the VideoToolbox encoder.
- **Caches** (proxies, waveforms, thumbnails, keyframe indexes) live in
  `~/Library/Caches/VidClipX`, keyed by a hash of the source file's path, identity, size and version timestamps.

## 6. Smart render (passthrough) design

For each keep-range `[a, b]`, using the keyframe index:

1. `K1` is the first keyframe at or after `a`, and `Kn` is the last keyframe at or before `b`.
2. Head `[a, K1)`: re-encode with VideoToolbox, matching the source codec, profile, level,
   resolution, pixel format, colour tags and frame rate.
3. Middle `[K1, Kn)`: stream copy.
4. Tail `[Kn, b]`: re-encode, matched the same way.
5. Edge cases: if `a` is a keyframe there is no head. If the range has no keyframe inside it,
   the whole range is re-encoded.
6. All segments are joined with the concat demuxer (`-c copy`). Audio is handled separately:
   either cut-and-copied, or re-encoded once over the joined timeline when a gain or a per-range
   fade applies (the default fade length doesn't apply in passthrough, §12).

**Known risk:** a re-encoded segment's SPS/PPS (H.264) or VPS/SPS/PPS (HEVC) can differ from
the copied segment's. Some players fail or glitch when parameter sets change mid-stream.

Mitigations, in order:
1. Match the encoder parameters closely.
2. Join through an Annex-B / MPEG-TS intermediate so the parameter sets are carried in-band,
   then remux to MP4.
3. Validate the output with ffprobe after export.
4. If validation fails, offer a **full re-encode** and offer **Snap to keyframes** when it moves a
   cut, preserves all kept video and produces a copy-only plan.

When the plan itself can't be smart-rendered (an HEVC cut off a keyframe, or a cut that needs
re-encoding in a profile VideoToolbox can't encode), the Export sheet runs the same pure planner
before Export is pressed, says why, and asks for Snap to keyframes or a full re-encode up front
(§12).

This is the riskiest component. It gets its own milestone and test corpus.

## 7. UI outline

- **Window:** a sidebar (Library: downloads and recent projects) next to the editor
  and an inspector. The toolbar strip and both sidebars share one background (2026-12-04).
- **Editor:** the player, the transport (play controls, Scissors, Delete, zoom), an **edit bar**
  and the timeline, top to bottom. The edit bar holds master gain and the level meter, the
  selected section's number, gain and fade-in/out (or "N sections selected" and Delete), and the
  I/O mark hint. The project's edge-fade default (with a shortcut to Settings) stays in the bar at
  every width. It wraps rather than scrolling when the window is narrow. Sections are numbered on
  the timeline; there is no separate section list (2026-12-04). Each timeline section is a
  VoiceOver button that selects it. Editor shortcuts act while the player or timeline has focus;
  the edit bar's fields and controls keep their normal keyboard behaviour.
- **Inspector:** details only. **Source** (title, uploader, file, size, duration, preview plan,
  Show in Finder, Original Page) and **Video** (codec, size, frame rate, frames, keyframes, pixel
  format, and an Audio group for the audio stream). Both are stacked when they fit the panel's
  height; otherwise a Source | Video picker shows one at a time and is remembered while the app
  runs. The panel scrolls with no visible scroll bar (2026-12-04).
- **Toolbar:** a URL field + Download, and Export. The Source/Edited toggle was removed on 2026-12-03.
- **Sheets:** Download (metadata + quality picker), Export (mode, codec, resolution,
  quality, destination), Tools (first-run install / status).
- **Settings:** library folder, default quality, default export preset, fade length,
  tool versions.

## 8. Milestones

| # | Milestone | Done when |
| --- | --- | --- |
| M0 | Scaffold: Xcode app + `VidClipXCore`, ProcessRunner, ToolManager (yt-dlp, ffmpeg/ffprobe, deno) with checksum-verified installs | A clean machine reaches "tools ready" from first launch |
| M1 | Download: metadata, quality picker, progress, cancel | A YouTube URL downloads at the chosen quality into the library |
| M2 | Ingest + preview: open local files, remux/proxy, player, scrubbing, filmstrip, waveform, keyframe index | Downloaded and supported local files preview and scrub smoothly |
| M3 | Editing: ranges, I/O, split, undo, Edited preview, master/per-range gain, fades | The edited preview matches the intended output |
| M4 | Export (re-encode): H.264/HEVC with VideoToolbox, presets, progress | A multi-range export plays correctly in QuickTime and the browser |
| M5 | Export (smart render): planner, segment render, concat, validation, fallbacks | Frame-accurate passthrough passes the test corpus |
| M6 | Projects, settings polish, signing + notarization pipeline | A notarized build launches on a second Mac |

## 9. Testing

- **Unit tests** (`VidClipXCore`): format-selector generation, yt-dlp/ffmpeg progress parsing,
  range normalization, ffmpeg argument building, smart-render segment planning, and the
  manifest/checksum logic.
- **Integration tests:** synthetic sources generated with ffmpeg (`testsrc2` plus a sine
  tone) in H.264, HEVC and VP9, with known GOP sizes. Exports are checked with ffprobe for
  duration (±1 frame), frame count, codec tags and A/V sync. A frame-hash comparison at cut
  boundaries checks frame accuracy.
- **Manual checks:** real downloads (YouTube and one or two other sites) and playback in
  QuickTime, Safari and Chrome.

## 10. Out of scope for v1 (candidates for v2)

Loudness normalization · download queue and playlists · browser cookies for logged-in
content · separate-file-per-range export · ProRes · crop/resize/rotate · subtitles ·
multiple audio tracks · Intel builds.

## 11. Open items

- **ffmpeg provider risk:** martin-riedl.de is run by one person. If it disappears, the fallback
  is to mirror the pinned zips to our own GitHub release. Only the manifest URLs would change;
  the checksums stay the same.

## 12. Decisions (2026-12-02)

Product decisions settled with the user on 2026-12-02. Later milestones build on them.
Decisions settled later are marked with their date.
Decisions taken during the build itself are logged in [docs/DECISIONS.md](DECISIONS.md).

### Distribution
- **Bundle ID:** `com.arktech.vidclipx`.
- **Signing:** the user's existing Developer ID certificate; notarization with the
  `orkestrator-notary` notarytool keychain profile. Applied by the Release & Updates work.
- **App icon:** a placeholder for now (Release & Updates work).
- **Auto-update:** Sparkle 2 (Release & Updates work).

### App structure
- **One main window, one source open at a time.** Projects are opened and saved through the
  File menu; VidClipX is not a `DocumentGroup` app.
- **Autosave:** edits autosave to a hidden per-source project in Application Support, so
  reopening a source restores its ranges. Explicit `.vidclipx` saves are for sharing and
  archiving (built in M6).
- **Visual style:** the standard native macOS look (system materials, SF Symbols, follows
  light and dark mode).

### Download (M1)
- **Default library folder:** `~/Movies/VidClipX`, changeable in Settings.
- **File names.** VidClipX publishes `<title> [<id>].<ext>`, with info JSON and a JPG
  thumbnail beside it when available. Titles are capped at 200 bytes after normalization
  and shortened further when needed to fit the volume's filename limit, usually 255 bytes.
  Long or sanitized IDs get a hash suffix, and repeat downloads get a numbered suffix
  after the title so existing files are preserved.
- **Merge container:** MP4 when the chosen streams allow it, otherwise MKV
  (`--merge-output-format mp4/mkv`).
- **Default download quality:** 1080p, changeable in Settings.
- **One download at a time.** Starting another while one runs asks the user to cancel the
  current download or wait for it.
- **Library sidebar:** lists downloads by scanning the library folder (with their info JSON and
  thumbnail). Recent projects appear above the downloads (built in M6).
- Opening a downloaded file in the editor arrives in M2; in M1, selecting a library item shows
  its details and Show in Finder. (Built in M2: selecting a library item opens it in the editor,
  and its details are in the inspector; see [DECISIONS.md](DECISIONS.md).)

### Export
- **Destination:** a save panel each time, prefilled with `<title> (clip).mp4` in
  `<library>/Exports`.
- **Default preset:** Passthrough (smart render) when the source video is H.264 or HEVC,
  otherwise an H.264 (VideoToolbox) re-encode.
- **Passthrough audio:** copy the source audio when there are no audio adjustments, its packet
  timing covers the cuts, and the codec can be copied into the target container and played by
  Apple players (AAC, ALAC, MP3, AC-3, E-AC-3). Otherwise encode AAC.
- **No default fades in Passthrough (2026-12-03):** a Passthrough export treats the edit's
  default fade length as 0. Explicit per-range fade overrides above 0 and non-zero master or
  range gains still count as adjustments: the audio is then encoded once to AAC with them
  applied. H.264/HEVC re-encodes and editor playback keep the default fades. For copy-eligible
  audio, the Export sheet says "Audio is copied unchanged when packet timing allows. Passthrough
  skips default fades." It names the adjustments or incompatible codec when AAC is required
  up front.
- **Blocked passthrough is decided in the Export sheet (2026-12-03):** with Passthrough
  selected, the sheet runs the smart-render planner (the same pure code the export engine uses)
  on the edit. When the plan is blocked (an HEVC source with a cut off a keyframe, or a cut that
  needs re-encoding in a profile or pixel format VideoToolbox can't encode), it shows an inline
  notice saying why and offers **Full re-encode** in the source codec with the original cut
  points. This applies even to a short HEVC range contained in one GOP. **Snap to keyframes** is
  the default when it moves a cut, preserves all kept video and produces a nonempty copy-only
  plan. The sheet rounds the maximum cut movement up. Export runs the chosen strategy directly,
  with no dialog afterwards. Snap keeps the passthrough audio rule; Full re-encode uses the
  re-encode rule, so default fades apply. The post-export fallback dialog stays for failures found
  only after encoding: validation failures (for example open-GOP sources) and segment or join
  errors.

### Editing model (2026-12-03)
- **Whole-video start:** opening a source with no autosave or project state creates one section
  covering the whole source. This is the initial state, not an undo step. A restored autosave
  or project keeps exactly what was saved, including an empty edit.
- **Transport:** Scissors (split at playhead, ⌘B) and Delete (⌫) buttons sit next to the
  play/rewind controls, with tooltips naming their shortcuts. Delete and Forward Delete delete
  the selected section (or the one under the playhead) while the editor has focus; the URL field
  keeps its normal text behaviour.
- **Selection:** clicking a section on the timeline selects and highlights it.
- **Ripple timeline and player:** the timeline shows only the kept sections, end to end in
  source order. The player plays the edited clip when its preview is available, and the
  transport shows the source timecode of the current frame. Deleted material comes back
  with Undo or by dragging a section edge outward, up to the neighbouring section. With no
  sections left the editor offers **Restore Whole Video** and Export is disabled.
- **I/O:** I then O cut at both points and select the section between, as one undo step
  ("Mark Section").
- **Wording:** user-facing "range" became "section". Code names (`KeepRange`, `EditModel`)
  stay as they were.
- **Unchanged:** the `EditModel` JSON, the project and autosave schema, export, passthrough and
  the audio rules. Export still reads the keep-ranges.

### Process
- **Blocker policy:** if a technical wall is hit, ship the spec's fallback, record it in
  `docs/DECISIONS.md`, and keep going.
- **Testing:** automated tests use synthetic media (ffmpeg `testsrc2` plus a sine tone) and
  fixture yt-dlp output. Live-network checks (real YouTube and other sites; playback in
  QuickTime, Safari and Chrome) go on the manual checklist in
  [docs/MANUAL_CHECKS.md](MANUAL_CHECKS.md).
