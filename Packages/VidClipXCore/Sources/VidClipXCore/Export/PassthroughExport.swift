import Foundation

extension ExportEngine {
    /// One ffmpeg run of a passthrough export, weighted by how long it takes relative to the others.
    struct Step: Sendable {
        var failureContext: String
        var arguments: [String]
        /// The media length the step processes, for its progress.
        var duration: RationalTime
        var weight: Double
    }

    /// Runs a passthrough (smart render) export into `output` (spec §6) and validates it.
    /// Intermediate files live in `work`, which the caller removes.
    func runPassthrough(
        _ job: Job, output: URL, work: URL, progress: @escaping @Sendable (ExportProgress) -> Void
    ) async throws {
        let source = job.source
        // No default fades in passthrough (spec §12): only gains and per-range fade overrides
        // the user added change the audio, so it is usually copied.
        let edit = SmartRenderPlanner.passthroughEdit(job.edit)
        guard let ffprobe else {
            throw ExportError.modeUnavailable("Passthrough needs the managed ffprobe. Install it in Settings → Tools.")
        }
        guard let video = source.info.video, IngestPlanner.appleVideoCodecs.contains(video.codec) else {
            throw ExportError.modeUnavailable(ExportMode.passthrough.availability(for: source.info).reason ?? "Passthrough isn’t available.")
        }
        let codec: ExportCodec = video.codec == "hevc" ? .hevc : .h264
        // The Export sheet runs the same check and offers the fallbacks before Export is pressed.
        let plan = try SmartRenderPlanner.plan(source: source, edit: edit)
        if let blocker = plan.blocker {
            throw ExportError.passthroughNeedsFallback(blocker.message)
        }
        let segments = plan.segments
        let sourceProbe = try await probe(ffprobe, PassthroughCommands.sourceGeometryProbe(source, videoIndex: video.streamIndex))
        guard let geometry = PassthroughCommands.sourceGeometry(sourceProbe.stdout) else {
            throw ExportError.passthroughNeedsFallback("The dimensions or display transform of the original video couldn’t be read.")
        }
        let encoder = try? SmartRenderEncoder.matching(source.info).get()
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        progress(.starting)

        // The decode timestamp at the keyframe that ends each copied segment, so a copy stops
        // there in decode order too (MP4 and MOV report it; Matroska may not).
        let copies = segments.filter { $0.kind == .copy }
        let endOfStream = source.framePTS?.last.map { $0 + 1 }
        var limitDTS: [Int64: Int64] = [:]
        let limits = Set(copies.map(\.limitPTS)).intersection(source.keyframePTS).sorted()
        if !limits.isEmpty {
            let result = try await probe(ffprobe, PassthroughCommands.keyframeTimingProbe(limits, source: source))
            limitDTS = PassthroughCommands.parseKeyframeTiming(result.stdoutLines)
        }

        // Copies and audio run first; the re-encoded segments need the copied video's decode delay.
        var first: [Step] = []
        var second: [Step] = []
        var copiedFiles: [URL] = []
        var encoded: [(segment: SmartRenderSegment, file: URL)] = []
        var videoEntries: [(file: String, duration: RationalTime)] = []
        for (index, segment) in segments.enumerated() {
            let name = String(format: "video-%04d.ts", index)
            let file = work.appending(path: name)
            switch segment.kind {
            case .encode:
                guard encoder != nil else { throw ExportError.passthroughNeedsFallback("VideoToolbox can’t match the source.") }
                encoded.append((segment, file))
            case .copy:
                let dts = segment.limitPTS == endOfStream ? nil : limitDTS[segment.limitPTS]
                first.append(Step(
                    failureContext: "ffmpeg couldn’t copy a video segment.",
                    arguments: PassthroughCommands.copySegment(segment, source: source, limitDTS: dts, output: file),
                    duration: segment.duration, weight: segment.duration.seconds * 0.05
                ))
                copiedFiles.append(file)
            }
            videoEntries.append((name, segment.duration))
        }
        let videoList = work.appending(path: "video.ffconcat")
        try PassthroughCommands.concatList(videoEntries).write(to: videoList, atomically: false, encoding: .utf8)

        // Audio: copied whole packets per range, or one AAC encode with the gains and fade overrides.
        var audioInput = PassthroughCommands.AudioInput.none
        var audioTolerance = video.frameRate?.frameDuration.seconds ?? 1.0 / 30
        if let audio = source.info.audio {
            var runs: [SmartRenderPlanner.AudioRun]?
            let timeBase = source.info.probe.streams.first { $0.index == audio.streamIndex }?.timeBase.flatMap(MediaInfo.timeBase)
            if SmartRenderPlanner.canCopyAudio(source.info, edit: edit), let timeBase,
               let arguments = PassthroughCommands.audioPacketProbe(source: source, edit: edit) {
                let packets = PassthroughCommands.parseAudioPackets(try await probe(ffprobe, arguments).stdoutLines)
                runs = SmartRenderPlanner.audioRuns(packets: packets, timeBase: timeBase, spans: PassthroughCommands.audioSpans(source: source, edit: edit))
                if runs != nil, let longest = packets.map(\.duration).max() {
                    // Joins stay within half a packet; the end may be two packets short where the
                    // source's audio is.
                    audioTolerance = max(audioTolerance, 2 * PassthroughCommands.time(longest, timeBase).seconds)
                }
            }
            if let runs, let timeBase {
                var entries: [(file: String, duration: RationalTime)] = []
                for (index, run) in runs.enumerated() {
                    let name = String(format: "audio-%04d.mov", index)
                    guard let arguments = PassthroughCommands.copyAudio(run, source: source, timeBase: timeBase, output: work.appending(path: name)) else { continue }
                    let duration = PassthroughCommands.time(run.endPTS - run.firstPTS, timeBase)
                    first.append(Step(
                        failureContext: "ffmpeg couldn’t copy an audio segment.",
                        arguments: arguments, duration: duration, weight: duration.seconds * 0.02
                    ))
                    entries.append((name, duration))
                }
                let list = work.appending(path: "audio.ffconcat")
                try PassthroughCommands.concatList(entries).write(to: list, atomically: false, encoding: .utf8)
                audioInput = .concat(list)
            } else {
                let file = work.appending(path: "audio.m4a")
                let plan = try PassthroughCommands.encodeAudio(source: source, edit: edit, output: file)
                first.append(Step(
                    failureContext: "ffmpeg couldn’t encode the audio.",
                    arguments: plan.arguments, duration: plan.duration, weight: plan.duration.seconds * 0.1
                ))
                audioInput = .file(file)
            }
        }
        let remux = Step(
            failureContext: "ffmpeg couldn’t join the segments.",
            arguments: PassthroughCommands.remux(
                videoList: videoList, audio: audioInput, source: source, codec: codec, container: job.options.container,
                rotation: geometry.rotation, output: output
            ),
            duration: edit.duration, weight: edit.duration.seconds * 0.05
        )

        // Encoding and joining take 90% of the bar; decoding the result to check it, the rest.
        let encodeWeight = encoded.reduce(0) { $0 + $1.segment.duration.seconds }
        let total = max(first.reduce(0) { $0 + $1.weight } + encodeWeight + remux.weight, 1e-9)
        var done = 0.0
        func run(_ step: Step) async throws {
            let base = done
            let share = step.weight / total * 0.9
            try await runFFmpeg(step.arguments, duration: step.duration, passthroughFailure: step.failureContext) { fraction, speed in
                progress(ExportProgress(fraction: min(0.9, base + share * fraction), speed: speed))
            }
            done += share
        }
        for step in first { try await run(step) }

        // Re-encoded frames are decoded in presentation order. Move their decode timestamps back
        // by the copied video's decode delay so they keep increasing across every join.
        var dtsShift: Int64 = 0
        if let timeBase = video.timeBase, let encoder, !encoded.isEmpty {
            for file in copiedFiles {
                let lines = try await probe(ffprobe, PassthroughCommands.firstPacketProbe(file)).stdoutLines
                dtsShift = max(dtsShift, PassthroughCommands.decodeDelay(firstPacket: lines, timeBase: timeBase) ?? 0)
            }
            for (segment, file) in encoded {
                second.append(Step(
                    failureContext: "ffmpeg couldn’t encode a video cut.",
                    arguments: PassthroughCommands.encodeSegment(segment, source: source, encoder: encoder, dtsShift: dtsShift, output: file),
                    duration: segment.duration, weight: segment.duration.seconds
                ))
            }
        }
        for step in second + [remux] { try await run(step) }

        progress(ExportProgress(fraction: 0.9, stage: .validating))
        let frameCounts = segments.map(\.frameCount)
        let expectation = PassthroughCommands.Expectation(
            codec: video.codec, codecTag: codec == .hevc ? "hvc1" : "avc1",
            frameCount: frameCounts.contains(nil) ? nil : frameCounts.reduce(0) { $0 + ($1 ?? 0) },
            duration: edit.duration, frameDuration: video.frameRate?.frameDuration ?? RationalTime(value: 1, timescale: 30),
            hasAudio: source.info.audio != nil, audioTolerance: audioTolerance, geometry: geometry
        )
        let check: ProcessResult
        do {
            check = try await ProcessRunner.run(Command(ffprobe, PassthroughCommands.validationProbe(output)))
        } catch let error as ProcessRunnerError {
            throw ExportError.passthroughNeedsFallback("ffprobe couldn’t read the result (\(error.description)).")
        }
        try Task.checkCancellation()
        let problems = PassthroughCommands.problems(probeJSON: check.stdout, errors: check.stderrLines, expected: expectation)
        if !problems.isEmpty {
            throw ExportError.passthroughNeedsFallback(problems.joined(separator: " "))
        }
    }

    private func probe(_ ffprobe: URL, _ arguments: [String]) async throws -> ProcessResult {
        do {
            return try await ProcessRunner.run(Command(ffprobe, arguments))
        } catch let error as ProcessRunnerError {
            throw ExportError.ffmpegFailed(error.description)
        }
    }
}
