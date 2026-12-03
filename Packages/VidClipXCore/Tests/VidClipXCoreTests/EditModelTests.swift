import CoreMedia
import Foundation
import Testing
@testable import VidClipXCore

private let rate24 = FrameRate(numerator: 24, denominator: 1)!
/// 2 s at 24 fps: frames 0…47, end at 2 s.
private let bounds24 = EditBounds(grid: FrameGrid(rate: rate24, frameCount: 48), duration: RationalTime(value: 2, timescale: 1))

private func t(_ value: Int64, _ timescale: Int32) -> RationalTime { RationalTime(value: value, timescale: timescale) }
private func frame(_ n: Int64) -> RationalTime { bounds24.boundary(ofFrame: n) }

@Suite struct RationalTimeArithmeticTests {
    @Test func addsAndSubtractsExactly() {
        #expect(t(1, 24) + t(1, 50) == t(37, 600))
        #expect(t(1001, 30000) - t(1, 30) == t(1, 30000))
        #expect(t(1, 2) - t(1, 2) == .zero)
        #expect(t(3, 4) + t(-1, 4) == t(1, 2))
    }

    @Test func fallsBackToCoreMediaWhenTheExactResultDoesNotFit() {
        let sum = t(1, 2_147_483_647) + t(1, 2_147_483_646)
        #expect(abs(sum.seconds - (1 / 2_147_483_647.0 + 1 / 2_147_483_646.0)) < 1e-9)
    }

    @Test func roundsTypedSecondsToTheTimescale() {
        #expect(RationalTime(seconds: 0.02, timescale: 1000) == t(1, 50))
        #expect(RationalTime(seconds: 0.0204, timescale: 1000) == t(1, 50))
    }
}

@Suite struct EditBoundsTests {
    @Test func boundariesAreFrameStartsAndTheSourceEnd() {
        #expect(bounds24.lastFrame == 47)
        #expect(bounds24.end == t(2, 1))
        #expect(bounds24.boundary(ofFrame: 12) == t(1, 2))
        #expect(bounds24.boundary(ofFrame: 48) == t(2, 1))
        #expect(bounds24.boundary(ofFrame: 500) == t(2, 1))
        #expect(bounds24.boundary(ofFrame: -3) == .zero)
    }

    @Test func snapsToTheNearestBoundary() {
        #expect(bounds24.nearestBoundary(to: t(1, 2) + t(1, 100)) == t(1, 2))
        #expect(bounds24.nearestBoundary(to: t(1, 2) + t(3, 100)) == t(13, 24))
        // A tie goes to the earlier boundary.
        #expect(bounds24.nearestBoundary(to: t(1, 48)) == .zero)
        #expect(bounds24.nearestBoundary(to: t(-1, 1)) == .zero)
        #expect(bounds24.nearestBoundary(to: t(3, 1)) == t(2, 1))
    }

    @Test func aShortFinalFrameEndsAtTheDuration() {
        let bounds = EditBounds(grid: FrameGrid(rate: rate24, frameCount: 48), duration: t(1990, 1000))
        #expect(bounds.end == t(199, 100))
        #expect(bounds.boundary(ofFrame: 48) == t(199, 100))
        #expect(bounds.frame(atOrAfter: t(199, 100)) == 48)
    }

    @Test func variableFrameTimesAreTheGrid() {
        let grid = FrameGrid(rate: FrameRate(numerator: 10, denominator: 1)!, presentationTimes: [.zero, t(1, 10), t(9, 10)], videoEnd: t(1, 1))
        let bounds = EditBounds(grid: grid, duration: t(1, 1))
        #expect(bounds.lastFrame == 2)
        #expect(bounds.nearestBoundary(to: t(4, 10)) == t(1, 10))
        #expect(bounds.nearestBoundary(to: t(6, 10)) == t(9, 10))
        #expect(bounds.frame(atOrAfter: t(2, 10)) == 2)
    }
}

@Suite struct EditModelNormalizationTests {
    @Test func snapsSortsAndDropsEmptyRanges() {
        var edit = EditModel(ranges: [
            KeepRange(start: t(1, 1) + t(1, 100), end: t(3, 2)),
            KeepRange(start: t(1, 100), end: t(1, 2) - t(1, 100)),
            KeepRange(start: t(1, 1000), end: t(2, 1000)),
            KeepRange(start: t(3, 2), end: t(5, 1)),
        ])
        edit.normalize(in: bounds24)
        #expect(edit.ranges.map(\.start) == [.zero, t(1, 1), t(3, 2)])
        #expect(edit.ranges.map(\.end) == [t(1, 2), t(3, 2), t(2, 1)])
    }

    @Test func mergesOverlapsButKeepsAdjacentRangesApart() {
        let first = KeepRange(start: frame(0), end: frame(12), gain: Decibels(-3), fadeIn: t(1, 10), fadeOut: t(1, 100))
        let overlapping = KeepRange(start: frame(6), end: frame(20), gain: Decibels(6), fadeOut: t(1, 20))
        let contained = KeepRange(start: frame(8), end: frame(10))
        let adjacent = KeepRange(start: frame(20), end: frame(30))
        var edit = EditModel(ranges: [adjacent, contained, overlapping, first])
        edit.normalize(in: bounds24)
        #expect(edit.ranges.count == 2)
        let merged = edit.ranges[0]
        #expect(merged.id == first.id)
        #expect(merged.start == frame(0) && merged.end == frame(20))
        #expect(merged.gain == Decibels(-3))
        #expect(merged.fadeIn == t(1, 10))
        #expect(merged.fadeOut == t(1, 20))
        #expect(edit.ranges[1].id == adjacent.id)
    }

    @Test func normalizedRangesNeverOverlap() {
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            let ranges = (0..<Int.random(in: 0...8, using: &generator)).map { _ in
                KeepRange(
                    start: t(Int64.random(in: -500...2500, using: &generator), 1000),
                    end: t(Int64.random(in: -500...2500, using: &generator), 1000)
                )
            }
            let edit = EditModel(ranges: ranges).normalized(in: bounds24)
            for range in edit.ranges {
                #expect(range.start < range.end)
                #expect(range.start >= .zero && range.end <= bounds24.end)
                #expect(bounds24.nearestBoundary(to: range.start) == range.start)
                #expect(bounds24.nearestBoundary(to: range.end) == range.end)
            }
            for (a, b) in zip(edit.ranges, edit.ranges.dropFirst()) {
                #expect(a.end <= b.start)
            }
            // Idempotent.
            #expect(edit.normalized(in: bounds24) == edit)
        }
    }

    @Test func clampsGainsAndFades() {
        var edit = EditModel(
            ranges: [KeepRange(start: frame(0), end: frame(10), gain: Decibels(30), fadeIn: t(-1, 1), fadeOut: t(60, 1))],
            masterGain: Decibels(20), defaultFade: t(-5, 1000)
        )
        #expect(edit.masterGain == .maximum)
        #expect(edit.defaultFade == .zero)
        edit.normalize(in: bounds24)
        #expect(edit.ranges[0].gain == .maximum)
        #expect(edit.ranges[0].fadeIn == .zero)
        #expect(edit.ranges[0].fadeOut == EditModel.maximumFade)
    }
}

@Suite struct EditModelEditingTests {
    @Test func addingAContainedRangeWithTheSameStartPreservesItsAudioSettings() {
        let original = KeepRange(start: frame(6), end: frame(20), gain: Decibels(-5), fadeIn: t(1, 10))
        var edit = EditModel(ranges: [original])
        #expect(edit.addRange(frames: 6, through: 10, in: bounds24) == original.id)
        #expect(edit.ranges == [original])
        #expect(edit.addRange(frames: 6, through: 24, in: bounds24) == original.id)
        #expect(edit.ranges.first?.gain == original.gain)
        #expect(edit.ranges.first?.fadeIn == original.fadeIn)
        #expect(edit.ranges.first?.end == frame(25))
    }

    @Test func inclusiveFrameRangeClampsExtremeEndpointsBeforeAdvancing() {
        var edit = EditModel()
        edit.addRange(frames: .max, through: 6, in: bounds24)
        #expect(edit.ranges.first?.start == frame(6))
        #expect(edit.ranges.first?.end == bounds24.end)
    }

    @Test func addsARangeFromInAndOutFrames() throws {
        var edit = EditModel()
        let idResult = edit.addRange(frames: 30, through: 12, in: bounds24)
        let id = try #require(idResult)
        #expect(edit.ranges == [KeepRange(id: id, start: t(1, 2), end: t(31, 24))])
        // Through the last frame reaches the end of the source.
        edit.addRange(frames: 40, through: 47, in: bounds24)
        #expect(edit.ranges.last?.end == t(2, 1))
    }

    @Test func addingAnOverlappingRangeMergesIntoTheEarlierOne() throws {
        var edit = EditModel()
        let firstResult = edit.addRange(frames: 0, through: 11, in: bounds24)
        let first = try #require(firstResult)
        let merged = edit.addRange(frames: 6, through: 20, in: bounds24)
        #expect(merged == first)
        #expect(edit.ranges.count == 1)
        #expect(edit.ranges[0].end == frame(21))
    }

    @Test func splitsAtAFrameBoundary() throws {
        var edit = EditModel()
        let idResult = edit.addRange(frames: 0, through: 23, in: bounds24)
        let id = try #require(idResult)
        edit.setGain(Decibels(4), ofRange: id)
        edit.setFade(.start, ofRange: id, to: t(1, 10))
        edit.setFade(.end, ofRange: id, to: t(1, 5))
        let rightResult = edit.split(at: frame(10) + t(1, 1000), in: bounds24)
        let right = try #require(rightResult)
        #expect(edit.ranges.count == 2)
        let (a, b) = (edit.ranges[0], edit.ranges[1])
        #expect(a.id == id && b.id == right)
        #expect(a.start == frame(0) && a.end == frame(10))
        #expect(b.start == frame(10) && b.end == frame(24))
        #expect(a.gain == Decibels(4) && b.gain == Decibels(4))
        #expect(a.fadeIn == t(1, 10) && a.fadeOut == nil)
        #expect(b.fadeIn == nil && b.fadeOut == t(1, 5))
        #expect(edit.normalized(in: bounds24) == edit)
        // Splitting at an edge or outside any range does nothing.
        let atEdge = edit.split(at: frame(10), in: bounds24)
        let outside = edit.split(at: frame(30), in: bounds24)
        #expect(atEdge == nil && outside == nil)
    }

    @Test func removesARange() throws {
        var edit = EditModel()
        let idResult = edit.addRange(frames: 0, through: 5, in: bounds24)
        let id = try #require(idResult)
        let removed = edit.removeRange(id: id)
        let removedAgain = edit.removeRange(id: id)
        #expect(removed && !removedAgain)
        #expect(edit.isEmpty)
    }

    @Test func draggedEdgesSnapAndStopAtNeighboursAndOneFrame() throws {
        var edit = EditModel()
        let leftResult = edit.addRange(frames: 0, through: 9, in: bounds24)
        let left = try #require(leftResult)
        let rightResult = edit.addRange(frames: 20, through: 29, in: bounds24)
        let right = try #require(rightResult)

        edit.moveEdge(.end, ofRange: left, to: frame(14) + t(1, 100), in: bounds24)
        #expect(edit.range(id: left)?.end == frame(14))
        edit.moveEdge(.end, ofRange: left, to: frame(40), in: bounds24)
        #expect(edit.range(id: left)?.end == frame(20))
        edit.moveEdge(.start, ofRange: right, to: frame(2), in: bounds24)
        #expect(edit.range(id: right)?.start == frame(20))
        edit.moveEdge(.start, ofRange: right, to: frame(35), in: bounds24)
        #expect(edit.range(id: right)?.start == frame(29))
        edit.moveEdge(.end, ofRange: right, to: frame(10), in: bounds24)
        #expect(edit.range(id: right)?.end == frame(30))
        edit.moveEdge(.end, ofRange: right, to: t(9, 1), in: bounds24)
        #expect(edit.range(id: right)?.end == t(2, 1))
        edit.moveEdge(.start, ofRange: left, to: t(-1, 1), in: bounds24)
        #expect(edit.range(id: left)?.start == .zero)
        #expect(edit.normalized(in: bounds24) == edit)
    }

    @Test func effectiveFadesUseOverridesAndFitInsideTheRange() throws {
        var edit = EditModel()
        let idResult = edit.addRange(frames: 0, through: 1, in: bounds24)
        let id = try #require(idResult)
        let range = try #require(edit.range(id: id))
        #expect(edit.effectiveFadeIn(of: range) == EditModel.standardFade)
        edit.setFade(.end, ofRange: id, to: t(1, 1))
        // Two frames at 24 fps: at most one frame each side.
        #expect(edit.effectiveFadeOut(of: try #require(edit.range(id: id))) == t(1, 24))
        edit.setFade(.end, ofRange: id, to: nil)
        #expect(edit.range(id: id)?.fadeOut == nil)
        edit.setDefaultFade(t(1, 100))
        #expect(edit.effectiveFadeOut(of: try #require(edit.range(id: id))) == t(1, 100))
    }
}

@Suite struct EditModelCodingTests {
    @Test func decodingClampsGainAndFades() throws {
        let range = KeepRange(start: .zero, end: t(1, 1), gain: Decibels(50), fadeIn: t(-1, 1), fadeOut: t(100, 1))
        let encode = try JSONEncoder().encode(EditModel(ranges: [range]))
        var object = try #require(JSONSerialization.jsonObject(with: encode) as? [String: Any])
        object["masterGain"] = 50
        object["defaultFade"] = ["value": -1, "timescale": 1]
        let edit = try JSONDecoder().decode(EditModel.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(edit.masterGain == .maximum)
        #expect(edit.defaultFade == .zero)
        #expect(edit.ranges.first?.gain == .maximum)
        #expect(edit.ranges.first?.fadeIn == RationalTime.zero)
        #expect(edit.ranges.first?.fadeOut == EditModel.maximumFade)
    }

    @Test func decodingRejectsBackwardsUnsortedOverlappingAndDuplicateRanges() throws {
        let first = KeepRange(start: .zero, end: t(1, 1))
        let second = KeepRange(start: t(1, 1), end: t(2, 1))
        for ranges in [
            [KeepRange(start: t(2, 1), end: t(1, 1))],
            [second, first],
            [first, KeepRange(start: t(1, 2), end: t(2, 1))],
            [first, KeepRange(id: first.id, start: second.start, end: second.end)],
        ] {
            let data = try JSONEncoder().encode(EditModel(ranges: ranges))
            #expect(throws: DecodingError.self) { try JSONDecoder().decode(EditModel.self, from: data) }
        }
    }

    @Test func roundTripsExactly() throws {
        let edit = EditModel(
            ranges: [
                KeepRange(start: t(1001, 30000), end: t(1001, 1000), gain: Decibels(-3.7), fadeIn: t(1, 50), fadeOut: nil),
                KeepRange(start: t(2, 1), end: t(123_456_789, 12_288), gain: .silence, fadeIn: nil, fadeOut: t(7, 300)),
                KeepRange(start: t(11_000, 1), end: t(11_001, 1), gain: Decibels(11.999999999999998)),
            ],
            masterGain: .silence, defaultFade: t(3, 125)
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(edit)
        let decoded = try JSONDecoder().decode(EditModel.self, from: data)
        #expect(decoded == edit)
        #expect(try encoder.encode(decoded) == data)
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(json.contains(#""masterGain":"-inf""#))
        #expect(json.contains(#""version":1"#))

        let loud = EditModel(masterGain: Decibels(0.1 + 0.2))
        #expect(try JSONDecoder().decode(EditModel.self, from: encoder.encode(loud)).masterGain.value == 0.1 + 0.2)
    }

    @Test func rejectsNewerVersionsAndInvalidGains() throws {
        let newer = #"{"version":2,"ranges":[],"masterGain":0,"defaultFade":{"value":1,"timescale":50}}"#
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(EditModel.self, from: Data(newer.utf8)) }
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(Decibels.self, from: Data(#""loud""#.utf8)) }
        #expect(try JSONDecoder().decode(Decibels.self, from: Data("-6.5".utf8)) == Decibels(-6.5))
    }

    @Test func convertsDecibelsToLinearGain() {
        #expect(Decibels.unity.linear == 1)
        #expect(Decibels.silence.linear == 0)
        #expect(abs(Decibels(12).linear - 3.981) < 0.001)
        #expect(abs(Decibels(-6).linear - 0.501) < 0.001)
        #expect(Decibels(linear: 0) == .silence)
        #expect(abs(Decibels(linear: 2).value - 6.0206) < 0.0001)
        #expect(Decibels.silence.description == "−∞ dB")
        #expect(Decibels(3).description == "+3.0 dB")
        #expect(Decibels(-4.25).description == "−4.3 dB" || Decibels(-4.25).description == "−4.2 dB")
    }
}

@Suite struct EditedTimelineTests {
    func edit() -> EditModel {
        var edit = EditModel()
        edit.addRange(frames: 24, through: 35, in: bounds24)
        edit.addRange(frames: 6, through: 11, in: bounds24)
        return edit
    }

    @Test func joinsRangesInTimelineOrder() {
        let timeline = EditedTimeline(edit: edit(), bounds: bounds24)
        #expect(timeline.segments.map(\.firstSourceFrame) == [6, 24])
        #expect(timeline.segments.map(\.frameCount) == [6, 12])
        #expect(timeline.segments.map(\.compositionStart) == [.zero, t(1, 4)])
        #expect(timeline.duration == t(3, 4))
        #expect(timeline.frameCount == 18)
        #expect(timeline.grid.presentationTimes?.first == .zero)
        #expect(timeline.grid.presentationTimes?[6] == t(1, 4))
        #expect(timeline.grid.time(ofFrame: 18) == t(3, 4))
        #expect(timeline.grid.lastFrame(duration: timeline.duration) == 17)
    }

    @Test func mapsFramesBothWays() {
        let timeline = EditedTimeline(edit: edit(), bounds: bounds24)
        #expect(timeline.sourceFrame(forCompositionFrame: 0) == 6)
        #expect(timeline.sourceFrame(forCompositionFrame: 5) == 11)
        #expect(timeline.sourceFrame(forCompositionFrame: 6) == 24)
        #expect(timeline.sourceFrame(forCompositionFrame: 99) == 35)
        #expect(timeline.compositionFrame(forSourceFrame: 0) == 0)
        #expect(timeline.compositionFrame(forSourceFrame: 8) == 2)
        #expect(timeline.compositionFrame(forSourceFrame: 15) == 6)
        #expect(timeline.compositionFrame(forSourceFrame: 30) == 12)
        #expect(timeline.compositionFrame(forSourceFrame: 47) == 17)
        #expect(timeline.isKept(sourceFrame: 11) && !timeline.isKept(sourceFrame: 12))
    }

    @Test func mapsTimesBothWays() {
        let timeline = EditedTimeline(edit: edit(), bounds: bounds24)
        #expect(timeline.compositionTime(forSourceTime: t(1, 4)) == .zero)
        #expect(timeline.compositionTime(forSourceTime: t(5, 4)) == t(1, 2))
        #expect(timeline.compositionTime(forSourceTime: t(3, 4)) == nil)
        #expect(timeline.sourceTime(forCompositionTime: t(1, 4)) == t(1, 1))
        #expect(timeline.sourceTime(forCompositionTime: t(1, 8)) == t(3, 8))
        #expect(timeline.sourceTime(forCompositionTime: t(1, 1)) == nil)
    }

    @Test func anEmptyEditHasNoFrames() {
        let timeline = EditedTimeline(edit: EditModel(), bounds: bounds24)
        #expect(timeline.isEmpty)
        #expect(timeline.duration == .zero)
        #expect(timeline.sourceFrame(forCompositionFrame: 3) == 0)
    }

    @Test func envelopeCombinesMasterRangeGainAndFades() throws {
        var edit = edit()
        edit.setMasterGain(Decibels(6))
        let second = try #require(edit.ranges.last?.id)
        edit.setGain(Decibels(6), ofRange: second)
        edit.setFade(.start, ofRange: second, to: t(1, 10))
        let envelope = EditedTimeline(edit: edit, bounds: bounds24).envelope(for: edit)
        #expect(envelope.segments.count == 2)
        let first = envelope.segments[0]
        #expect(first.start == 0 && first.end == 0.25)
        #expect(abs(first.gain - Decibels(6).linear) < 1e-9)
        #expect(first.fadeIn == 0.02 && first.fadeOut == 0.02)
        let next = envelope.segments[1]
        #expect(abs(next.gain - Decibels(12).linear) < 1e-9)
        #expect(next.fadeIn == 0.1 && next.fadeOut == 0.02)
    }
}

@Suite struct AudioEnvelopeTests {
    let envelope = AudioEnvelope(segments: [
        .init(start: 0, end: 1, gain: 2, fadeIn: 0.1, fadeOut: 0.2),
        .init(start: 1, end: 2, gain: 0.5, fadeIn: 0, fadeOut: 0),
    ])

    @Test func rampsLinearlyAtEdges() {
        #expect(envelope.gain(at: 0) == 0)
        #expect(abs(envelope.gain(at: 0.05) - 1) < 1e-9)
        #expect(envelope.gain(at: 0.5) == 2)
        #expect(abs(envelope.gain(at: 0.9) - 1) < 1e-9)
        #expect(envelope.gain(at: 1.5) == 0.5)
        #expect(envelope.gain(at: 2.5) == 0)
        #expect(AudioEnvelope.passThrough.gain(at: 7) == 1)
    }

    @Test func appliesGainToInterleavedAndPlanarSamples() {
        // 10 Hz sample rate: samples at 0.05, 0.15, … 0.95 (centres).
        var interleaved = [Float](repeating: 0.25, count: 20)
        let peaks = interleaved.withUnsafeMutableBufferPointer { buffer in
            let base = buffer.baseAddress!
            return envelope.apply(channels: [base, base + 1], stride: 2, frameCount: 10, startTime: 0, sampleRate: 10)
        }
        #expect(interleaved[0] == 0.25)
        #expect(interleaved[2] == 0.5)
        #expect(abs(interleaved[18] - 0.125) < 1e-6)
        #expect(peaks == [0.5, 0.5])

        var left = [Float](repeating: -0.5, count: 4)
        var right = [Float](repeating: 0.1, count: 4)
        let planarPeaks = left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in
                envelope.apply(channels: [l.baseAddress!, r.baseAddress!], stride: 1, frameCount: 4, startTime: 1.2, sampleRate: 10)
            }
        }
        #expect(left == [-0.25, -0.25, -0.25, -0.25])
        #expect(planarPeaks == [0.25, 0.05])
    }

    @Test func unknownTimesPassAudioThroughForTheMeter() {
        var samples: [Float] = [0.3, -0.6]
        let peaks = samples.withUnsafeMutableBufferPointer { buffer in
            envelope.apply(channels: [buffer.baseAddress!], stride: 1, frameCount: 2, startTime: nil, sampleRate: 48000)
        }
        #expect(samples == [0.3, -0.6])
        #expect(peaks == [0.6])
    }
}

@Suite struct LevelMeterTests {
    @Test func holdsPeaksAndFallsTwentyFourDecibelsPerSecond() {
        let meter = LevelMeter()
        meter.record(peaks: [0.5, 0.25, 0.1], at: 10)
        #expect(meter.reading(at: 10) == LevelMeter.Reading(left: 0.5, right: 0.25))
        let later = meter.reading(at: 11)
        #expect(abs(Double(later.left) - 0.5 * Decibels(-24).linear) < 1e-6)
        // A quieter buffer doesn't drop the level faster than the fall rate.
        meter.record(peaks: [0.01, 0.01], at: 10.5)
        #expect(abs(Double(meter.reading(at: 10.5).left) - 0.5 * Decibels(-12).linear) < 1e-6)
        meter.record(peaks: [0.9], at: 10.6)
        #expect(meter.reading(at: 10.6) == LevelMeter.Reading(left: 0.9, right: 0.9))
        meter.reset()
        #expect(meter.reading() == .silent)
    }
}
