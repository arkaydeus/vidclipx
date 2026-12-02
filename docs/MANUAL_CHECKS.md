# Manual checks

Checks that need the live network, real sites or real players, so they aren't part of the
automated tests (see SPEC §9 and §12). Run them before a release and after changes to the
area they cover. Record anything that fails in an issue, or in
[DECISIONS.md](DECISIONS.md) if a fallback is shipped.

Start the app with `make run`. Tools must be ready (first-run Tools sheet).

## Automated live check (optional)

`cd Packages/VidClipXCore && VIDCLIPX_NETWORK_TESTS=1 swift test --filter LiveDownloadNetworkTests`
downloads a short YouTube video with the real managed tools and checks the file, sidecars and
library listing. Set `VIDCLIPX_TEST_VIDEO_URL` to try another site.

## M1 — Download

### YouTube
- [ ] Paste a YouTube URL into the toolbar field and press Return. The Download sheet shows
      "Getting video info…", then the title, thumbnail, duration and a quality picker.
- [ ] The picker lists only heights the video has (e.g. 2160p/1440p/1080p/720p/480p…), plus
      Best and Audio only. Each entry names its codec, e.g. "1080p · H.264",
      "2160p · VP9 (needs preview proxy)" or "2160p · AV1 (needs preview proxy)".
- [ ] The picker starts on 1080p (or the closest lower height). Change Settings → Downloads →
      Default quality to 720p, paste again, and check it starts on 720p.
- [ ] Download at 1080p. The sidebar shows the download with a progress bar, percent, speed and
      time left, then "Merging audio and video…". When finished, the item appears in the
      Library section with its thumbnail, title and duration, and is selected.
- [ ] In Finder, the library folder (`~/Movies/VidClipX` by default) contains
      `<title> [<id>].mp4`, `<title> [<id>].info.json` and `<title> [<id>].jpg`, and no
      `.vidclipx-partial` folder or `.part` files.
- [ ] Download at 2160p on a 4K video: the file is VP9 or AV1 as labelled (in an MP4 or MKV),
      not 1080p H.264.
- [ ] Download "Audio only": an `.m4a` file appears in the library.
- [ ] Drag a YouTube link from Safari or Chrome (the address bar or a link on a page) onto the
      window. The window shows a blue outline while dragging, and the Download sheet opens.

### Other sites
- [ ] Repeat a 720p or Best download from one or two other sites (e.g. Vimeo, a news site
      with embedded video). The picker reflects that site's formats.

### Cancel and one-at-a-time
- [ ] Start a long download, then click the ⓧ in the sidebar row. It shows "Cancelling…",
      then disappears within a few seconds. In Activity Monitor, no `yt-dlp` or
      `ffmpeg` process is left running. No partial files remain in the library folder.
- [ ] Start a long download, then paste another URL. An alert asks whether to cancel the
      current download or wait.
  - [ ] **Wait:** the first download continues; the sidebar row shows "Next: <site>". When it
        finishes, the Download sheet opens for the second URL.
  - [ ] **Cancel Current Download:** the first download stops and is cleaned up, then the
        Download sheet opens for the second URL.

### Errors
- [ ] Paste text that isn't a URL (e.g. `hello`): a short "That isn’t a video address" message.
- [ ] Paste a URL for a private or removed video: the error sheet shows yt-dlp's stderr
      verbatim, with Copy Details, and no update hint.
- [ ] Paste an unsupported page (e.g. `https://example.com`): yt-dlp's "Unsupported URL" error
      is shown verbatim.
- [ ] If a site is currently broken in the pinned yt-dlp (or simulate by pinning an old yt-dlp),
      the error sheet adds the "update yt-dlp in Settings → Tools" hint and
      "Open Tools Settings…" opens Settings on the Tools tab.

### Settings
- [ ] Settings → Downloads → Choose… a different library folder. The sidebar switches to that
      folder's contents, and the next download is saved there.
- [ ] Quit and relaunch: the chosen folder and default quality are kept. "Use Default" returns
      to `~/Movies/VidClipX`.
- [ ] Library items: right-click → Show in Finder, and the detail view's Show in Finder and
      Open Original Page buttons work.
