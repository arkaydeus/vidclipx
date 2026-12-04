# Manual checks

Checks that need the live network, real sites or real players, so they aren't part of the
automated tests (see SPEC §9 and §12). Run them before a release and after changes to the
area they cover. Record anything that fails in an issue, or in
[DECISIONS.md](DECISIONS.md) if a fallback is shipped.

Start the app with `mise run run`. Tools must be ready (first-run Tools sheet).

## Toolbar insets

- [ ] On macOS 15, confirm the empty URL field has a visible rounded border.
- [ ] On macOS 26 or later, capture the empty URL row. Compare the gap from the capsule's
      leading edge to the placeholder with the gap from Download to its trailing edge. The
      gaps should look even, with a single outline around the capsule.
- [ ] On macOS 26 or later, open a synthetic clip and start an H.264 re-encode. Capture the
      toolbar during and after the export at the same window size. Compare the leading gaps
      from the capsule edge to the spinner and to Reveal in Finder. Check that Cancel and
      Dismiss have the same gap before Export in their respective states.

## Automated live check (optional)

`cd Packages/VidClipXCore && VIDCLIPX_NETWORK_TESTS=1 swift test --filter LiveDownloadNetworkTests`
downloads a short YouTube video with the real managed tools and checks the file, sidecars and
library listing. Set `VIDCLIPX_TEST_VIDEO_URL` to try another site.

## Offline pinned-tool checks

With the pinned managed tools already installed, run
`cd Packages/VidClipXCore && VIDCLIPX_PINNED_FIXTURES=1 swift test --filter PinnedDownloadFixtureTests`
to check format selection, merge progress and audio extraction using local fixtures.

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
      Library section with its thumbnail, title and duration, is selected, and opens in the editor.
- [ ] In Finder, the library folder (`~/Movies/VidClipX` by default) contains
      `<title> [<id>].mp4`, `<title> [<id>].info.json` and `<title> [<id>].jpg`, and no
      `.vidclipx-partial` folder or `.part` files.
- [ ] Choose 2160p on a 4K video whose H.264 formats top out at 1080p. The picker shows
      “2160p max · 1080p · H.264” and the downloaded file is 1080p H.264. Choose Best to get
      yt-dlp’s preferred 4K format and verify its codec matches the label.
- [ ] Download “Audio only” from a combined MP4 with AAC. The library shows an audio file
      with no video track.
- [ ] Download the same video twice. Both copies appear, and the first still opens.
- [ ] Quit with Cmd-Q during a download. VidClipX exits after removing the job directory
      and stopping yt-dlp and ffmpeg.
- [ ] Drag a YouTube link from Safari or Chrome (the address bar or a link on a page) onto the
      window. The window shows a blue outline while dragging, and the Download sheet opens.

### Other sites
- [ ] Repeat a 720p or Best download from one or two other sites (e.g. Vimeo, a news site
      with embedded video). The picker reflects that site's formats.

### Cancel and one-at-a-time
- [ ] Start a long download, then click the ⓧ in the sidebar row. It shows "Cancelling…",
      then disappears within a few seconds. In Activity Monitor, no `yt-dlp` or
      `ffmpeg` process is left running. No partial files remain in the library folder.
- [ ] Start a long download and reinstall a tool in Settings. The progress row and Cancel
      button remain accessible during maintenance and after a failed reinstall.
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
- [ ] Library items: right-click → Show in Finder and Open Original Page work, and so do the
      inspector's Show in Finder and Original Page buttons (the M1 detail view became the
      inspector in M2).

## M2 — Ingest and preview

Real-world files and interactive checks. `mise run test` and `mise run test-app` cover synthetic
H.264, HEVC, VP9 and AV1 sources. Keep Activity Monitor open to watch for leftover `ffmpeg` processes.

### Opening files
- [ ] File → Open… (⌘O) an H.264 MP4 from YouTube. The inspector says "Preview: Original file".
- [ ] Open an HEVC `.mov` from an iPhone. It previews directly, and the picture is the right way up.
- [ ] Download a video whose best formats are VP9 or AV1 (pick "2160p · VP9 (needs preview proxy)"
      or Best). With the editor empty, the finished download opens with "Creating preview proxy…",
      a progress bar and a percentage.
- [ ] While a proxy is being made, click Cancel. The editor returns to "No Video Open", no `ffmpeg`
      is left running, and `~/Library/Caches/VidClipX/media/<key>/` has no `.partial` file.
- [ ] Open the same VP9/AV1 file again. It opens at once, reusing the proxy, filmstrip and waveform.
- [ ] Open an MKV with H.264 and Opus audio (for example, a yt-dlp merge that fell back to MKV).
      It shows "Remuxing to MP4…" briefly, then plays with sound. The original file's modification
      date in Finder is unchanged.
- [ ] Drag a video file from Finder onto the window. It opens. Drag a YouTube link: the Download
      sheet opens instead.
- [ ] File → Open Recent lists the files opened above, newest first. Choosing one opens it, and
      Clear Menu empties the list. The list survives a relaunch.
- [ ] Click a download in the Library sidebar. It opens in the editor, and the inspector shows its
      title, uploader and Original Page link. Opening a file outside the library clears the sidebar
      selection.
- [ ] Touch a previously opened file (`touch file.webm`) and open it again. The proxy is rebuilt.
- [ ] Open a text file renamed to `.mp4`. The editor shows "Couldn’t Open…" with ffprobe's message
      and Try Again / Close buttons.

### Player and keyboard (click the video or timeline first)
- [ ] Space plays and pauses. Repeated L presses double the speed up to the item's forward rate
      limit. J plays backwards at the supported rates, and K stops.
- [ ] ← and → step exactly one frame (the timecode's frame field changes by one, and testsrc-style
      frame counters advance by one). ⇧← and ⇧→ move one second. Home and End go to the first and
      last frame.
- [ ] Hold → to step repeatedly. The picture keeps up, with no backlog after releasing the key.
- [ ] Drag the playhead quickly across a long 4K proxy and a long 1080p H.264 file. The picture
      follows smoothly. When paused, it settles on the frame under the pointer. During playback,
      it resumes from there unless the scrub ends at the endpoint in the playback direction.
- [ ] With the URL field focused, Space types a space; after clicking the video, Space plays.

### Timeline
- [ ] The filmstrip fills in as thumbnails load. Orange keyframe ticks appear below the ruler, and
      the waveform matches loud and quiet passages.
- [ ] Pinch on the trackpad zooms around the pointer. View → Zoom In/Out (⌘+/⌘−) zoom around the
      playhead, and Zoom to Fit shows the whole edited clip. At full zoom, a nominal frame interval
      is about 48 points wide and the playhead band spans the displayed frame's actual interval.
- [ ] Two-finger swipe and the mouse wheel scroll the timeline sideways. While playing, the view
      pages to keep the playhead visible.
- [ ] Quit (⌘Q) while a proxy is being made. VidClipX exits after stopping ffmpeg.


## M3 — Editing

`mise run test` and `mise run test-app` cover normalization, undo, composition timing and the gain tap
(including +12 dB boosts and fades rendered offline and metered in a real AVPlayer). These checks
are about hearing and seeing the result. Use a file with speech or music, and headphones.

*Since 2026-12-03 the Ranges and Edited preview checks below are superseded by
[Editing model: scissors, delete and the ripple timeline](#editing-model-scissors-delete-and-the-ripple-timeline-2026-12-03):
a video opens as one section, I/O cut out a section instead of adding a range, and there is no
Source/Edited toggle. The Audio checks still apply, to normal playback.*

### Ranges (superseded 2026-12-03)
- [ ] Open a video, click the picture, move to a frame and press I, move later and press O. A
      blue bar appears in the timeline's range lane from the in frame to the end of the out frame,
      and the inspector lists it as range 1 with matching timecodes.
- [ ] Press I with no O: a yellow in mark shows on the timeline and in the inspector. Escape clears it.
- [ ] Add a range overlapping an existing one: they merge into one.
- [ ] Put the playhead inside a range and press ⌘B: it splits at the playhead into two ranges.
- [ ] Select a range (click it in the lane or the list) and press Delete: it is removed.
- [ ] Hover a range edge in the lane: the pointer becomes a resize cursor. Drag it: the edge
      moves frame by frame, the picture follows it, and it stops at the neighbouring range.
- [ ] Edit → Undo (⌘Z) and Redo (⇧⌘Z) step back and forth through add, split, delete, edge drags,
      gain and fade changes. The menu names each step ("Undo Add Range", "Undo Change Gain"…).
      A whole drag undoes in one step. Typing in the URL field still undoes typing there.

### Edited preview (superseded 2026-12-03)
- [ ] With two or more ranges, choose Edited in the toolbar. "Edited preview · N ranges" appears
      above the picture. Playback plays only the kept ranges, in timeline order, with no gaps, and
      the timeline playhead jumps over the removed parts.
- [ ] → and ← step through the kept frames only. Home and End go to the first and last kept frame.
- [ ] Choose Source: the whole file plays again from the same source frame.
- [ ] Delete every range while in Edited: the preview switches back to Source.

### Audio
- [ ] Raise Master gain to +12 dB on quiet material. It gets clearly louder (not
      capped at the original level), and the meter reaches the red zone if it clips.
- [ ] Set one range to −∞ (drag its gain fully left): that range is silent, the others play.
- [ ] Give one range +6 dB: only that range is louder.
- [ ] Play across a join of two ranges from different parts of the file. There is no click.
      Set Settings → Editing → Fade length to 500 ms: the join audibly fades out and in.
      Set it back to 20 ms.
- [ ] Turn on Custom fade-in for one range and set 1000 ms: only that range fades in slowly.
- [ ] The meter in the edit bar moves during playback, and falls back to empty a few seconds
      after stopping.


## M4 — Export (re-encode)

`mise run test` covers the ffmpeg arguments for every option and runs real H.264 and HEVC exports of
synthetic sources (frame order, gains, fades, durations, `avc1`/`hvc1` tags, VP9 and AV1 originals).
These checks are about playback in real players. Use a downloaded video with speech or music.

### Export sheet
- [ ] With no range, the toolbar's Export button and File → Export… (⌘E) are disabled. Add a range:
      both enable.
- [ ] Open the sheet on a VP9 or AV1 source. Format is H.264, Resolution is "Source (W×H)", Quality is
      Constant quality 65, Frame rate is Source, Container is MP4. Passthrough is greyed out with
      "needs H.264 or HEVC video" under it. (Since M5, H.264/HEVC sources default to Passthrough;
      choose H.264 to check the re-encode options.)
- [ ] On a 1080p source, 1440p and 2160p are disabled; on a 30 fps source, 50 and 60 fps are disabled.
- [ ] Click Export…: the save panel opens in `<library>/Exports` (created if it didn't exist) with
      "<title> (clip).mp4". Switch Container to MOV first: the name ends in `.mov`.

### Running an export
- [ ] Export a 3–4 range edit of a long (10+ minute) video. The toolbar shows "Exporting N%" rising
      steadily, and the editor keeps playing and editing meanwhile.
- [ ] Start another export of a long video and click the toolbar's ✕. It shows "Cancelling…", then the
      Export button returns. The Exports folder has no new file and no hidden `.vidclipx-partial` staging directory
      (`ls -a`), and no `ffmpeg` is left in Activity Monitor.
- [ ] When an export finishes, click Reveal in Finder: Finder opens with the file selected.
- [ ] Export over an existing file (accept Replace in the save panel), then cancel halfway: the old
      file is still there and intact.
- [ ] Quit (⌘Q) during an export: VidClipX quits after stopping ffmpeg, and no partial file remains.

### Playback (H.264, then HEVC)
- [ ] The H.264 MP4 plays in QuickTime Player, Safari and Chrome, with only the kept ranges, in order,
      and sound in sync at the start and end of each range.
- [ ] Joins between ranges don't click. With a 500 ms fade, each join audibly fades out and in, the
      same as playback in the editor.
- [ ] A range at −∞ is silent and one at +6 dB is louder, matching playback in the editor.
- [ ] The HEVC export (MP4 and MOV) plays in QuickTime Player and Safari. Finder's Get Info shows HEVC.
- [ ] In Safari, scrubbing the MP4 before it has fully loaded works (faststart).
- [ ] Export from a VP9 or AV1 download (one that used a preview proxy) at 1080p: the picture is
      sharper than the proxy preview, because export reads the original.
- [ ] Export a portrait (phone) video at 720p: the result is 720 wide and upright.

## M5 — Export (passthrough / smart render)

`mise run test` runs the passthrough corpus: synthetic H.264 (Constrained Baseline, Main, High; MP4,
MOV and MKV with Opus) and HEVC (Main, Main 10; MP4) sources whose frames carry their own number.
It checks every frame on both sides of every cut, bit-exact copied frames, frame count, duration,
`avc1`/`hvc1` tags and A/V sync, and decodes each output with AVFoundation as well as ffmpeg.
These checks are about real sources and real players. Use an H.264 YouTube download (1080p) and an
HEVC video from an iPhone.

### Export sheet
- [ ] On an H.264 or HEVC source, the sheet opens with Passthrough selected. Resolution, Quality and
      Frame rate are hidden; the note says the video is copied and only frames near cuts re-encoded.
- [ ] With default settings (default fade length, all gains at 0 dB, no per-range fade overrides), the
      note says "Audio is copied unchanged when packet timing allows. Passthrough skips default
      fades." Set a range's gain or an explicit per-range fade and it says "Audio encoded to AAC:
      gain/fade adjustments"; for an Opus or Vorbis
      source it says the codec can't be copied. For a video-only source, the note omits audio.
      (Since the passthrough follow-up, 2026-12-03: the default fade no longer counts.)
- [ ] Open a VP9 or AV1 source: Passthrough is disabled with its reason and H.264 is selected. Open the
      H.264 source again: Passthrough is selected again.

### Running a passthrough export
- [ ] Export 3–4 ranges of a long (10+ minute) H.264 video with cuts away from keyframes. It finishes
      much faster than an H.264 re-encode of the same ranges, the toolbar shows "Checking…" near the
      end, and Reveal in Finder shows the file.
- [ ] Cancel a passthrough export of a long video halfway: no file and no hidden `.vidclipx-partial`
      directory remains in the Exports folder (`ls -a`).
- [ ] Open the Export sheet for the iPhone HEVC video with cuts away from keyframes, Passthrough
      selected. Before Export is pressed, the sheet shows a notice that HEVC cuts must be on keyframes
      to export without re-encoding, and a required choice: Snap to keyframes (selected, with "cuts
      move by up to … s") or Full re-encode (HEVC). Export with Snap: a slightly longer clip is copied
      losslessly and no dialog appears afterwards. Export again with Full re-encode: the exact cuts are
      exported as HEVC, again with no dialog. Switching the format to H.264 or HEVC hides the notice.
- [ ] Keep just a short HEVC range between two keyframes. The sheet offers the same choice. Snap
      copies the whole GOP, and Full re-encode exports the original short range.
- [ ] Move every cut of the HEVC video onto keyframes (or open an H.264 source): no notice is shown and
      Export behaves as before.
- [ ] If you have an H.264 High 10 (or 4:2:2 / 4:4:4) source, cut it away from keyframes: the sheet
      shows the same choice, with a notice naming the profile VideoToolbox can't encode.
- [ ] Export an open-GOP HEVC source (x265's default) with every cut on a keyframe: validation fails
      after encoding and the "Passthrough can't export this clip accurately" dialog is still offered.

### Playback of passthrough outputs
- [ ] The H.264 passthrough MP4 plays in QuickTime Player, Safari and Chrome without a glitch, freeze
      or green frame at any cut, and the picture at each cut matches the editor's playback frame for frame
      (step with ←/→ in QuickTime around each join).
- [ ] The same export as MOV plays in QuickTime Player.
- [ ] The re-encoded frames next to each cut look the same as the copied ones (no visible quality jump).
- [ ] With default settings (no gains, no per-range fades; the default fade doesn't apply in
      Passthrough), the sound stays in sync at the start and end of every range (watch lips at the
      last range), and Get Info shows the source's audio codec (AAC): the audio was copied.
- [ ] An H.264 or HEVC re-encode of the same ranges still fades in and out over the default fade
      length at each join, as playback in the editor does.
- [ ] The snapped HEVC export plays in QuickTime Player and Safari, starting and ending on keyframes.
- [ ] For a portrait source with display rotation, the snapped export stays portrait. An H.264
      export with cuts away from keyframes also stays portrait at every join.
- [ ] Scrubbing the passthrough MP4 in Safari before it has fully loaded works (faststart).

## M6 — Projects, autosave and settings

`mise run test` covers the project format (round trip, schema version, damaged files), finding a
moved source and the autosave store. `mise run test-app` covers Save/Save As/Open, relinking, autosave
across a simulated relaunch, recent projects, the default export preset and the yt-dlp version
override with a stand-in download server. The app tests also exercise the two Finder delivery
handlers with a tool-readiness change and the empty editor's Open action with a stand-in picker.
The manual checks below use the real app, Finder and network.

### End-to-end pass (download → edit → export → save project → reopen)
- [ ] Settings → Downloads: choose a new library folder and set Default quality to 720p. Settings →
      Editing: set Fade length to 50 ms. Settings → Export: set Default format to Passthrough and
      Container to MP4. Quit and relaunch: every value is kept.
- [ ] Paste a YouTube URL. The Download sheet starts on 720p (or the closest lower height). Download
      it: the file appears in the new library folder and opens in the editor.
- [ ] Cut the video into sections (I/O, or Scissors) and delete some so three sections remain. Give
      one +4 dB and another −∞, set master gain to −2 dB, and give one section a 500 ms custom
      fade-in. The edit bar (or its Fades popover) shows "Edge fades 50 ms".
- [ ] Export… opens with Passthrough selected (H.264 source). Switch to HEVC + MOV, export, and play
      the result in QuickTime Player: only the kept ranges, with the gains and fades.
- [ ] File → Save (⌘S): the save panel suggests `<title>.vidclipx` in `<library>/Projects`. Save it.
      The window title shows the project's name, and the Library sidebar shows it under Recent
      Projects. Open the file in a text editor: it's JSON with `schemaVersion`, `source` (`path` and
      `bookmark`), `edit` and `export`.
- [ ] Change master gain, then File → Save again: no panel appears and the file's `masterGain`
      changes. File → Save As… (⇧⌘S) saves a second copy and the title follows it.
- [ ] Open another video from the Library, then click the project under Recent Projects. The first
      video opens with exactly the same ranges, gains, fades and master gain, and Export… opens with
      HEVC + MOV.
- [ ] Quit VidClipX. In Finder, double-click the `.vidclipx` file: VidClipX launches and opens the
      project. Finder's Get Info shows "VidClipX Project" as the kind and VidClipX as "Open with".
- [ ] With the project open, delete a range, then double-click the project in Finder again: the
      saved ranges come back without reopening the video, and Edit → Undo Open Project returns to
      the edit with the range deleted.
- [ ] In an empty editor, click Open… and select a `.vidclipx` project. Open Export, then
      double-click a second project in Finder. Confirm that the first project's sheet closes.

### Autosave
- [ ] Open a video (not a project), add two ranges and change the Export sheet's format, then
      quit with ⌘Q immediately. Relaunch and open the same video from the Library: the ranges and
      export choices are back, with nothing to undo. Repeat opening it from File → Open… and from
      File → Open Recent.
- [ ] `ls ~/Library/Application\ Support/VidClipX/Autosave` shows one `.vidclipx` per edited source.
- [ ] Open a video you have never edited: it starts as one section covering the whole video, with
      the Settings export preset, and nothing is written to the Autosave folder until you edit it.
- [ ] Replace an edited video with a different file of the same name (or re-encode it in place) and
      open it: it starts as one whole section, not the old edit.
- [ ] Open a project or autosave saved before 2026-12-03 (with ranges marked by I/O): its sections
      come back exactly as saved, gaps included; the timeline shows them end to end.

### Relink
- [ ] Rename the project's source in Finder (same disk) and open the project: it opens without
      asking, and the project's `path` now names the renamed file.
- [ ] Copy the source to another disk (or another folder, then delete the original) and open the
      project from Recent Projects. An alert names the missing file and offers Locate… and Cancel.
      Cancel leaves the editor as it was. Locate… opens a panel in the original folder (if it still
      exists); choose the copy: the edit is restored, and reopening the project doesn't ask again.
- [ ] From the Locate… panel, choose a corrupt media file. Reopen the project and confirm it
      still offers Locate…. Repeat by cancelling a long ingest after choosing a replacement.
- [ ] Make the project's folder read-only (`chmod a-w <folder>`), move its source away again and
      relink: the edit opens and an alert says the project couldn't be updated and suggests Save As….
      Restore the folder's permissions afterwards.
- [ ] Delete a project file in Finder, then click it under Recent Projects: an error explains it
      can't be opened and it disappears from the list. Right-click a recent project → Show in Finder
      and Remove from Recent Projects work.
- [ ] Open a project saved by a newer VidClipX (edit `schemaVersion` to 99): an alert says it
      needs a newer version.

### Settings → Tools: yt-dlp version
- [ ] Settings → Tools shows each tool's installed version, and "Using the bundled yt-dlp
      2026.11.23."
- [ ] Enter the newest release from github.com/yt-dlp/yt-dlp/releases and click Install. It shows
      "Checking … SHA2-256SUMS…", then the yt-dlp row downloads, verifies and becomes Ready with the
      new version, and the summary says it's used instead of the bundled one. A new download works.
      In Activity Monitor (or `ps`), the running `yt-dlp` is under
      `~/Library/Application Support/VidClipX/tools/yt-dlp/<new version>/`.
- [ ] Quit and relaunch: Settings → Tools still shows the custom version.
- [ ] Enter `9999.01.01`: an error says the release wasn't found, and the version in use is unchanged.
      Enter `latest`: an error says it isn't a yt-dlp version.
- [ ] Click Restore Default: the row goes back to 2026.11.23 and downloads use it again.

## Editing model: scissors, delete and the ripple timeline (2026-12-03)

`mise run test` covers the edited ↔ source mapping, hit-testing, split, marks and trims;
`mise run test-app` covers the editor's whole-section start, scissors, delete, marks, edge drags,
the empty state and undo. These checks are about the look and feel. Use a video with speech or
music, and click the picture first so the editor has focus.

### Starting state and transport
- [ ] Open a video you have never edited. The timeline shows one section (bar "1") across the
      whole video, and File → Export… (⌘E) is available at once.
- [ ] The transport bar has Scissors and Delete (trash) buttons right of the play controls.
      Hovering shows "Split at Playhead (⌘B)" and "Delete Section (⌫ Delete)". The toolbar has
      no Source/Edited toggle and the Clip menu has no Preview items.
- [ ] Below the timecode, "Source HH:MM:SS:FF" shows the same frame in the original video.

### Scissors, selection and delete
- [ ] Move the playhead into the section and click Scissors: the section splits at the playhead
      into two numbered sections with a divider, and the right one is highlighted. ⌘B does the
      same. With the playhead on a cut, Scissors is disabled. Playback doesn't stutter or reload.
- [ ] Click a section in the timeline (filmstrip, waveform or bar): it is highlighted through
      every row, the playhead moves to the click, and the edit bar shows "Section N" with its
      gain and fades.
- [ ] Press Delete (and, separately, Forward Delete ⌦ on an extended keyboard): the selected
      section disappears and the rest close up with no gap. Play across where it was: the deleted
      part is skipped, and the source timecode jumps.
- [ ] With nothing selected, Delete removes the section under the playhead. The trash button does
      the same.
- [ ] With the URL field focused, Delete and ⌘⌫ edit the text only; no section is deleted.
- [ ] Edit → Undo Delete Section (⌘Z) brings the section back in place; Redo removes it again.

### Playing the edited clip
- [ ] Space, J/K/L, ←/→, ⇧←/⇧→, Home and End move only through the kept sections. End goes to
      the last kept frame, Home to the first; the timecode counts the edited clip.
- [ ] Gain and fades are heard in normal playback, and the meter moves.

### I/O marks
- [ ] Press I at one frame and O at a later one: the timeline is cut at both points and the
      section between them is selected. Delete removes it. Edit → Undo (once) restores it; a
      second Undo ("Undo Mark Section") removes both cuts.
- [ ] Mark across an existing cut: both sections between the marks are selected, the edit bar
      says "2 sections selected", and Delete removes both as one step.
- [ ] Press I, then Escape: the yellow mark disappears.

### Edge drags
- [ ] Delete a middle section, then drag the end edge of the section before the cut to the
      right. The picture shows the source frame at the edge while dragging, the deleted frames
      come back, and the edge stops where the next section starts.
- [ ] Drag a start edge to the left: deleted frames before it come back, up to the previous
      section. Drag an edge inward: the section gets shorter, never below one frame.
- [ ] After each drag, playback continues from the edge frame and one Undo reverts the whole drag.
- [ ] Zoom in (⌘+) and drag an edge: the edge stays under the pointer. After the drag the zoom
      level is kept; at Zoom to Fit the clip fits again.

### Everything deleted
- [ ] Delete every section. The timeline and picture say "All sections deleted." The picture
      offers Restore Whole Video and shows the Undo shortcut. Transport and Export are disabled.
- [ ] Undo: the section returns and the playhead is where it was.
- [ ] Quit and reopen the video: it opens with no sections, as it was autosaved. Restore Whole
      Video brings back one full-length section and enables Export. Undo returns to the empty edit.

## Layout (2026-12-04)

### Edit bar
- [ ] Open a video. Between the transport and the timeline the edit bar shows Master gain, its
      value and stepper, and the level meter. The transport no longer has a meter.
- [ ] Click a section on the timeline. The edit bar shows "Section N" (hover: its timecodes and
      length), Gain, and either Fade in/Fade out inline (wide window) or a Fades button whose
      popover has both. Changing each one is heard in playback, and Edit → Undo names the step
      ("Undo Change Section Gain", "Undo Change Fade In").
- [ ] Open an audio project saved with a fade length different from Settings → Editing and
      narrow the window. With no section selected, and with two selected, the bar still shows
      "Edge fades N ms" with the project's value; clicking it opens Settings → Editing.
- [ ] Turn on a custom fade-in, click into its millisecond field and press Backspace, ← and →,
      and Space. The text edits; the section is not deleted, the playhead doesn't move and
      playback doesn't start. Click the video and press Space: playback toggles as before.
- [ ] With VoiceOver on and two sections, move into the Timeline: "Section 1" and "Section 2"
      are buttons. Activate Section 2: it is selected, the playhead moves to its start and the
      edit bar shows its gain and fades.
- [ ] Mark across a cut: "2 sections selected" and Delete Sections; Delete removes both.
- [ ] Press I: "In at … — press O at the section’s last frame" appears in the bar in yellow.
- [ ] Drag the window to its narrowest. The edit bar wraps onto a second row; no control is cut
      off and nothing scrolls sideways. Widen it again: it returns to one row.
- [ ] Quit and reopen the video: gains and fades set from the edit bar were autosaved.

### Inspector
- [ ] With a tall window, Source and Video (with an Audio group) are stacked with no tab control.
- [ ] Open a download (title, uploader, Original Page) and make the window as short as it goes.
      A Source | Video picker appears and shows one group. Pick Video, close and reopen the
      inspector or open another file: Video is still chosen. Quit and relaunch: Source again.
- [ ] Scroll over the panel with a trackpad and a mouse wheel (System Settings → Appearance →
      Show scroll bars: Always): it scrolls when content overflows and never shows a scroll bar.

### Toolbar colour
- [ ] On macOS 26 or later, in light and in dark mode, the toolbar strip above the editor, the
      Library sidebar and the inspector are one colour, top to bottom. Hide each sidebar in turn:
      the strip still matches. Check with the window active and inactive.
- [ ] On macOS 15, the toolbar strip matches the sidebar and the window looks normal.
- [ ] In Console, filter on category `SidebarGlass`: on macOS 26 or later there is no "isn't
      available" or "didn't apply" message (if there is, the strip has fallen back to plain glass).
