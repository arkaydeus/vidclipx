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
