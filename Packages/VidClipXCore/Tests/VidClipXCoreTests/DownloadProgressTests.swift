import Foundation
import Testing
@testable import VidClipXCore

@Suite struct DownloadProgressTests {
    @Test func parsesPercentSpeedAndETA() throws {
        let event = YtDlpOutput.parse("[vidclipx:progress] downloading|1048576|4194304|NA|524288.5|6|NA|NA|avc1.640028|none")
        guard case let .progress(progress)? = event else {
            Issue.record("Expected progress, got \(String(describing: event))")
            return
        }
        #expect(progress.stage == .downloading(.video))
        #expect(progress.fraction == 0.25)
        #expect(progress.downloadedBytes == 1_048_576)
        #expect(progress.totalBytes == 4_194_304)
        #expect(progress.speed == 524_288.5)
        #expect(progress.eta == 6)
    }

    @Test func fallsBackToEstimatedTotalThenFragments() {
        let estimated = YtDlpOutput.parse("[vidclipx:progress] downloading|50|NA|200|NA|NA|NA|NA|none|opus")
        #expect(estimated == .progress(DownloadProgress(
            stage: .downloading(.audio), fraction: 0.25, downloadedBytes: 50, totalBytes: 200
        )))
        let fragments = YtDlpOutput.parse("[vidclipx:progress] downloading|NA|NA|NA|1000|12|3|12|NA|NA")
        #expect(fragments == .progress(DownloadProgress(
            stage: .downloading(.combined), fraction: 0.25, speed: 1000, eta: 12
        )))
    }

    @Test func finishedStreamIsComplete() {
        let event = YtDlpOutput.parse("[vidclipx:progress] finished|4096|4096|NA|NA|NA|NA|NA|vp9|opus")
        guard case let .progress(progress)? = event else {
            Issue.record("Expected progress")
            return
        }
        #expect(progress.fraction == 1)
        #expect(progress.eta == 0)
        #expect(progress.stage == .downloading(.combined))
    }

    @Test func clampsAndRejectsNonsense() {
        let over = YtDlpOutput.parse("[vidclipx:progress] downloading|500|100|NA|-3|inf|NA|NA|avc1|none")
        guard case let .progress(progress)? = over else {
            Issue.record("Expected progress")
            return
        }
        #expect(progress.fraction == 1)
        #expect(progress.speed == nil)
        #expect(progress.eta == nil)
        #expect(YtDlpOutput.parse("[vidclipx:progress] downloading|1|2") == nil)
        #expect(YtDlpOutput.parse("[download]  42.0% of 10.00MiB at 1.00MiB/s ETA 00:05") == nil)
        #expect(YtDlpOutput.parse("") == nil)
    }

    @Test func parsesPostprocessorsAndFinalPath() {
        #expect(YtDlpOutput.parse("[vidclipx:postprocess] started|Merger")
            == .progress(DownloadProgress(stage: .processing(postprocessor: "Merger"))))
        #expect(YtDlpOutput.parse("[vidclipx:postprocess] finished|Merger") == nil)
        #expect(YtDlpOutput.parse("[vidclipx:file] /Users/me/Movies/VidClipX/A | B [id].mp4")
            == .finishedFile("/Users/me/Movies/VidClipX/A | B [id].mp4"))
        #expect(YtDlpOutput.parse("[vidclipx:file] NA") == nil)
        #expect(DownloadProgress(stage: .processing(postprocessor: "Merger")).stageDescription == "Merging audio and video…")
    }

    /// The template fields and the parser must stay in step.
    @Test func templateHasTheFieldsTheParserExpects() {
        let template = YtDlpOutput.downloadProgressTemplate
        #expect(template.hasPrefix("download:[vidclipx:progress] "))
        #expect(template.split(separator: "|").count == 10)
        #expect(YtDlpOutput.postprocessProgressTemplate.hasPrefix("postprocess:[vidclipx:postprocess] "))
        #expect(YtDlpOutput.finalPathTemplate == "after_move:[vidclipx:file] %(filepath)s")
    }
}

@Suite struct MediaFormattingTests {
    @Test func formatsElapsedDurationWithMilliseconds() {
        #expect(MediaFormatting.clock(2, includesMilliseconds: true) == "0:02.000")
        #expect(MediaFormatting.clock(0.915, includesMilliseconds: true) == "0:00.915")
        #expect(MediaFormatting.clock(3_723.125, includesMilliseconds: true) == "1:02:03.125")
        #expect(MediaFormatting.clock(59.9996, includesMilliseconds: true) == "1:00.000")
    }

    @Test func formatsClockDurations() {
        #expect(MediaFormatting.clock(0) == "0:00")
        #expect(MediaFormatting.clock(187.4) == "3:07")
        #expect(MediaFormatting.clock(3723) == "1:02:03")
        #expect(MediaFormatting.clock(nil) == nil)
        #expect(MediaFormatting.clock(-1) == nil)
        #expect(MediaFormatting.clock(.infinity) == nil)
    }

    @Test func outOfRangeProgressSpeedIsOmitted() throws {
        let event = YtDlpOutput.parse("[vidclipx:progress] downloading|10|100|NA|1e30|NA|NA|NA|avc1|none")
        guard case let .progress(update)? = event else {
            Issue.record("Expected progress")
            return
        }
        #expect(MediaFormatting.progressLine(update) == "10%")
        #expect(MediaFormatting.clock(Double(Int.max)) == nil)
    }

    @Test func formatsProgressLines() {
        let progress = DownloadProgress(stage: .downloading(.video), fraction: 0.426, speed: 3_100_000, eta: 12)
        #expect(MediaFormatting.progressLine(progress) == "42% · 3.1 MB/s · 0:12 left")
        #expect(MediaFormatting.progressLine(DownloadProgress(stage: .downloading(.audio), fraction: 1, eta: 0)) == "100%")
        #expect(MediaFormatting.progressLine(.starting) == "")
    }
}
