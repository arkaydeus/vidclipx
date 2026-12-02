# VidClipX

A native macOS app for downloading videos (yt-dlp), cutting them into a clip, adjusting
audio, and exporting H.264/HEVC with hardware encoding or passthrough. See
[docs/SPEC.md](docs/SPEC.md).

## Development

Requires Xcode 27+ (Swift 6) and [mise](https://mise.jdx.dev) (pins XcodeGen).

```sh
mise install        # XcodeGen 2.46.0
make project        # generate VidClipX.xcodeproj using mise's pinned XcodeGen
make run            # build and launch
make test           # VidClipXCore unit tests
make test-app       # app tool setup and readiness tests
make test-network   # download the real pinned tools into a temp dir and run them
```

`VidClipX.xcodeproj` is generated and not committed; edit `project.yml` instead.

External tools (yt-dlp, ffmpeg, ffprobe, Deno) are not bundled. The app downloads the
versions pinned in `Packages/VidClipXCore/Sources/VidClipXCore/Resources/tools.json`, verifies
their SHA-256, and installs them into `~/Library/Application Support/VidClipX/tools`.

## Releases

Release builds are Developer ID signed, notarized and stapled, and update themselves with
Sparkle from GitHub Releases. Debug builds are ad-hoc signed and need no certificate.

```sh
make bump VERSION=x.y.z   # set the version and increment the build number
make release              # signed, notarized dmg + update zip + signed appcast in build/release/
make publish              # upload them to a new GitHub release (run by hand)
```

See [docs/RELEASING.md](docs/RELEASING.md) for the one-time setup and the full checklist.
