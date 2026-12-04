# VidClipX

A native macOS app for downloading videos (yt-dlp), cutting them into a clip, adjusting
audio, and exporting H.264/HEVC with hardware encoding or passthrough. See
[docs/SPEC.md](docs/SPEC.md) for the spec and product decisions,
[docs/DECISIONS.md](docs/DECISIONS.md) for technical decisions made during the build, and
[docs/MANUAL_CHECKS.md](docs/MANUAL_CHECKS.md) for the live-network checklist.

## Development

Requires Xcode 27+ (Swift 6) and [mise](https://mise.jdx.dev). Project tasks are mise tasks
defined in `mise.toml`, which also pins the command-line tools the tasks and scripts use
(XcodeGen, GitHub CLI and Python). Xcode's tools (`xcodebuild`, `xcrun`, `swift`), `hdiutil`
and `codesign` come from macOS and Xcode and are not managed by mise.

```sh
mise trust                  # once per clone: allow mise to load this repo's mise.toml
mise install                # pinned XcodeGen, GitHub CLI and Python (or: mise run bootstrap)
mise tasks                  # list every task with its description
mise run project            # generate VidClipX.xcodeproj using the pinned XcodeGen
mise run run                # build and launch
mise run install            # build Release and install it into /Applications
mise run uninstall          # quit and remove the installed app (user data is kept)
mise run test               # VidClipXCore unit and media integration tests
mise run test-app           # app tests: tools, downloads, editor, editing, export and projects
mise run test-network       # download the real pinned tools into a temp dir and run them
mise run icon               # regenerate the placeholder app icon
mise run clean              # remove build outputs
```

`mise run build` and `mise run test-app` regenerate the Xcode project first, and `mise run run`
builds first.

To use VidClipX like any other app rather than from `build/DerivedData`, run `mise run install`.
It builds the Release configuration into `build/InstallDerivedData`, quits a running VidClipX,
and replaces `/Applications/VidClipX.app`. It restores the previous copy if the replacement
fails verification. The build is signed with the Developer ID certificate when it is in
the keychain and ad-hoc otherwise (fine on this Mac); it is not notarized. Flags:

- `--open` launches the app afterwards.
- `--from-release` installs the dmg from `build/release/` after checking the signer and
  notarization. It checks the dmg's SHA-256 when `manifest.txt` is present.
- `--user` installs into `~/Applications`. The task never uses sudo, so if `/Applications` isn't
  writable it stops and suggests `--user`.

`mise run uninstall` quits VidClipX and removes it from `/Applications` and `~/Applications`.
Use `mise run uninstall --user` to remove only the copy in `~/Applications`, including when
the shared copy is protected. Both commands keep user data and print where it is stored.

A live download check (real YouTube video, real managed tools) is opt-in:
`cd Packages/VidClipXCore && VIDCLIPX_NETWORK_TESTS=1 swift test --filter LiveDownloadNetworkTests`.

`VidClipX.xcodeproj` is generated and not committed; edit `project.yml` instead.

External tools (yt-dlp, ffmpeg, ffprobe, Deno) are not bundled. The app downloads the
versions pinned in `Packages/VidClipXCore/Sources/VidClipXCore/Resources/tools.json`, verifies
their SHA-256, and installs them into `~/Library/Application Support/VidClipX/tools`.

Opened files are previewed directly when AVFoundation can play them. Otherwise VidClipX
remuxes them or builds an H.264 preview proxy. Previews, keyframe indexes, waveforms and
thumbnails are cached in `~/Library/Caches/VidClipX/media`, keyed by the file's path, size and
modification time. The media integration tests (`mise run test`, `mise run test-app`) need the managed
ffmpeg/ffprobe installed (launch the app once), and are skipped otherwise.

In the editor, a newly opened video starts as one section covering all of it. The Scissors
button (⌘B) splits the section at the playhead, and Delete (the button or the Delete key) removes
the selected section; the timeline closes up and the player plays only what is left. I then O
cut out a section and select it. Section edges can be dragged to trim, or outward to recover
deleted frames, with master and per-section gain and edge fades. Every edit can be undone.
An empty edit offers **Restore Whole Video**, including after reopening a project or autosave.

Export (toolbar, or File → Export…, ⌘E) joins the kept sections into one file and always reads the
original (never the preview proxy), saving to `<library>/Exports` by default. For H.264 and HEVC
sources the default is Passthrough (smart render): the video between keyframes is copied and only
the frames near each cut are re-encoded. Passthrough results are checked with ffprobe before
saving. If Passthrough is blocked or fails validation, the app offers Full re-encode and offers
Snap to keyframes when it can preserve all kept frames by copying the video. The H.264 and HEVC
modes re-encode everything with the Mac's hardware encoder, with the gains and fades applied.

Downloads go to `~/Movies/VidClipX` by default (Settings → Downloads), named
`<title> [<id>].<ext>` with yt-dlp's info JSON and a jpg thumbnail beside each file.

Edits save themselves: each source's ranges, audio settings and export choices autosave to
`~/Library/Application Support/VidClipX/Autosave` and come back whenever that file is opened
again, from the Library, File → Open… or Open Recent. To share or archive an edit, File → Save
(⌘S) or Save As… (⇧⌘S) writes a `.vidclipx` project: versioned JSON that refers to the source file
(bookmark and path) rather than copying it. Projects open from File → Open…, Open Recent, the
Library sidebar's Recent Projects, a drop on the window or a double-click in Finder. If a
project's source has moved and can't be found, VidClipX asks you to locate it and updates the
project.

Settings holds the library folder and default download quality (Downloads), the default fade
length (Editing), the default export preset for new sources (Export: Passthrough when the source
allows it, otherwise H.264), the managed tools' versions (Tools), where you can also install a
newer yt-dlp release, verified against its `SHA2-256SUMS`, or go back to the bundled one, and
automatic updates (Updates).

## Releases

Release builds are Developer ID signed, notarized and stapled, and update themselves with
Sparkle from GitHub Releases. Debug builds are ad-hoc signed and need no certificate.

```sh
mise run bump x.y.z [build]   # set the version and increment (or set) the build number
mise run release              # signed, notarized dmg + update zip + signed appcast in build/release/
mise run publish              # upload them to a new GitHub release (run by hand)
```

See [docs/RELEASING.md](docs/RELEASING.md) for the one-time setup and the full checklist.
