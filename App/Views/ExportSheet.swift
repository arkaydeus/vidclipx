import SwiftUI
import VidClipXCore

/// The Export sheet (spec §4.7, §7): mode, resolution, quality, frame rate and container.
/// Resolution, quality and frame rate apply to re-encodes; Passthrough keeps the source's.
/// When Passthrough can't be smart-rendered as planned, a notice asks for Snap to keyframes or
/// a full re-encode before Export (§6, §12). "Export…" asks where to save, then the export runs
/// in the background.
struct ExportSheet: View {
    @Environment(ExportModel.self) private var export

    var body: some View {
        if let request = export.request {
            content(request)
        }
    }

    private func content(_ request: ExportModel.Request) -> some View {
        @Bindable var export = export
        let info = request.source.info
        let video = info.video
        return VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Export Clip").font(.headline)
                Text(summary(request))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Form {
                Picker("Format", selection: $export.options.mode) {
                    ForEach(ExportMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                            .disabled(!export.availability(of: mode).isAvailable)
                    }
                }
                .pickerStyle(.radioGroup)
                if let reason = export.availability(of: .passthrough).reason {
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let blocked = export.blockedPassthrough {
                    blockedNotice(blocked)
                }

                if video != nil, export.options.mode != .passthrough {
                    Picker("Resolution", selection: $export.options.resolution) {
                        ForEach(ExportResolution.allCases) { resolution in
                            Text(title(of: resolution, video: video)).tag(resolution)
                                .disabled(!resolution.isAvailable(sourceShortSide: video?.shortSide))
                        }
                    }

                    Picker("Quality", selection: qualityMode) {
                        Text("Constant quality").tag(true)
                        Text("Target bitrate").tag(false)
                    }
                    .pickerStyle(.segmented)
                    qualityControl

                    Picker("Frame rate", selection: $export.options.frameRate) {
                        Text(video?.frameRate.map { "Source (\($0.displayString))" } ?? "Source").tag(ExportFrameRate.source)
                        ForEach(ExportFrameRate.standard, id: \.self) { rate in
                            Text(rate.displayString).tag(ExportFrameRate.fixed(rate))
                                .disabled(!ExportFrameRate.fixed(rate).isAvailable(sourceRate: video?.frameRate))
                        }
                    }
                }

                Picker("Container", selection: $export.options.container) {
                    ForEach(ExportContainer.allCases) { container in
                        Text(container.title).tag(container)
                    }
                }
            }
            .formStyle(.columns)

            Text(Self.explanation(
                request, mode: export.options.mode, blocked: export.blockedPassthrough, strategy: export.effectiveBlockedStrategy
            ))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { export.dismissSheet() }
                    .keyboardShortcut(.cancelAction)
                Button("Export…") { export.chooseDestinationAndExport() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!export.availability(of: export.options.mode).isAvailable)
            }
        }
        .padding(22)
        .frame(width: 480)
    }

    // MARK: Blocked passthrough

    /// Why Passthrough can't smart-render this edit, and the required choice of what to do instead.
    @ViewBuilder private func blockedNotice(_ blocked: ExportModel.BlockedPassthrough) -> some View {
        @Bindable var export = export
        Label {
            Text(blocked.blocker.message)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
        }
        .font(.callout)
        Picker("Export as", selection: $export.blockedStrategy) {
            if blocked.canSnap {
                Text(Self.title(of: .snapToKeyframes, blocked: blocked)).tag(ExportModel.BlockedStrategy.snapToKeyframes)
            }
            Text(Self.title(of: .fullReencode, blocked: blocked)).tag(ExportModel.BlockedStrategy.fullReencode)
        }
        .pickerStyle(.radioGroup)
        if let message = Self.snapUnavailableMessage(blocked) {
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    static func snapUnavailableMessage(_ blocked: ExportModel.BlockedPassthrough) -> String? {
        blocked.canSnap ? nil : "Snapping to keyframes can’t copy all kept video losslessly."
    }

    static func title(
        of strategy: ExportModel.BlockedStrategy, blocked: ExportModel.BlockedPassthrough, locale: Locale = .current
    ) -> String {
        switch strategy {
        case .snapToKeyframes:
            "Snap to keyframes (lossless; cuts move by up to \(seconds(blocked.largestSnapShift, locale: locale)))"
        case .fullReencode:
            "Full re-encode (\(blocked.reencodeMode.title), original cut points)"
        }
    }

    /// Round up so the displayed distance bounds the actual cut movement.
    private static func seconds(_ time: RationalTime, locale: Locale) -> String {
        let value = time.seconds
        return value.formatted(.number.precision(.fractionLength(value < 0.1 ? 2 : 1)).rounded(rule: .up).locale(locale)) + " s"
    }

    // MARK: Quality

    private var qualityMode: Binding<Bool> {
        Binding(
            get: { export.options.quality.isConstantQuality },
            set: { constant in
                guard constant != export.options.quality.isConstantQuality else { return }
                export.options.quality = constant
                    ? .default
                    : .bitrate(kilobits: ExportQuality.suggestedBitrate(shortSide: outputShortSide))
            }
        )
    }

    @ViewBuilder private var qualityControl: some View {
        switch export.options.quality {
        case let .constantQuality(value):
            LabeledContent("Constant quality") {
                HStack {
                    Slider(
                        value: Binding(
                            get: { Double(value) },
                            set: { export.options.quality = .constantQuality(Int($0.rounded())) }
                        ),
                        in: Double(ExportQuality.qualityRange.lowerBound)...Double(ExportQuality.qualityRange.upperBound)
                    ) {
                        EmptyView()
                    } minimumValueLabel: {
                        Text("Smaller").font(.caption)
                    } maximumValueLabel: {
                        Text("Better").font(.caption)
                    }
                    Text("\(value)")
                        .monospacedDigit()
                        .frame(width: 30, alignment: .trailing)
                }
            }
        case let .bitrate(kilobits):
            LabeledContent("Target bitrate") {
                HStack {
                    TextField(
                        "Mbit/s",
                        value: Binding(
                            get: { Double(kilobits) / 1000 },
                            set: { export.setTargetBitrate(megabits: $0) }
                        ),
                        format: .number.precision(.fractionLength(0...2))
                    )
                    .frame(width: 70)
                    .multilineTextAlignment(.trailing)
                    Text("Mbit/s").foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: Text

    private var outputShortSide: Int? {
        let source = export.request?.source.info.video?.shortSide
        guard let target = export.options.resolution.shortSide else { return source }
        return source.map { min($0, target) } ?? target
    }

    private func title(of resolution: ExportResolution, video: MediaInfo.Video?) -> String {
        guard resolution == .source else { return resolution.title }
        if let width = video?.width, let height = video?.height { return "Source (\(width)×\(height))" }
        return resolution.title
    }

    /// The note under the form: what the export does with the video and the audio. A blocked
    /// passthrough describes the chosen strategy: Snap keeps the passthrough audio rule, Full
    /// re-encode the re-encode rule (default fades apply).
    static func explanation(
        _ request: ExportModel.Request, mode: ExportMode,
        blocked: ExportModel.BlockedPassthrough? = nil, strategy: ExportModel.BlockedStrategy? = nil
    ) -> String {
        let info = request.source.info
        let passthrough = mode == .passthrough && strategy != .fullReencode
        var sentences: [String] = []
        switch (mode, strategy) {
        case (.passthrough, .snapToKeyframes?):
            sentences.append("Copies the original video losslessly, with each cut moved to a keyframe for this export only.")
        case (.passthrough, .fullReencode?):
            let codec = blocked?.reencodeMode.title ?? ExportModel.reencodeMode(for: request.source).title
            sentences.append("Re-encodes the whole clip in \(codec) at the original cut points with the Mac’s hardware encoder.")
        case (.passthrough, nil):
            sentences.append("Copies the original video and re-encodes only the frames near each cut, with the Mac’s hardware encoder matched to the source.")
        default:
            sentences.append("Reads the original file and encodes with the Mac’s hardware encoder.")
        }
        if passthrough {
            let edit = strategy == .snapToKeyframes ? blocked?.snappedEdit ?? request.edit : request.edit
            if let note = passthroughAudioNote(SmartRenderPlanner.passthroughAudio(info, edit: edit)) {
                sentences.append(note)
            }
            sentences.append("The result is checked before it is saved.")
        } else {
            if info.audio != nil { sentences.append("The audio is encoded to AAC with your gains and fades.") }
            sentences.append("MP4 files are optimised for streaming.")
        }
        return sentences.joined(separator: " ")
    }

    /// Which passthrough audio case applies (spec §12): no default fades in Passthrough.
    static func passthroughAudioNote(_ audio: PassthroughAudio) -> String? {
        switch audio {
        case .none: nil
        case .copy: "Audio is copied unchanged when packet timing allows. Passthrough skips default fades."
        case .encodeAdjustments: "Audio encoded to AAC: gain/fade adjustments."
        case let .encodeCodec(codec): "Audio encoded to AAC: \(ExportMode.displayName(ofCodec: codec)) can’t be copied."
        }
    }

    private func summary(_ request: ExportModel.Request) -> String {
        let count = request.edit.ranges.count
        var parts = [
            count == 1 ? "1 section" : "\(count) sections",
            MediaFormatting.clock(request.edit.duration.seconds, includesMilliseconds: true) ?? "",
        ]
        if let video = request.source.info.video {
            parts.append("from \(ExportMode.displayName(ofCodec: video.codec))")
        }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ") + " — \(request.title)"
    }
}

/// The toolbar's Export button, with the running export's progress and Cancel, or the finished
/// export's Reveal in Finder.
struct ExportToolbarView: View {
    /// Space between custom toolbar content (the export progress, the URL field) and the ends
    /// of its Liquid Glass capsule, so nothing touches the rounded edges.
    static let capsuleInset: CGFloat = 10
    /// The inset a standard toolbar button (Reveal in Finder, Download) already draws around
    /// its content, so padding beside one is reduced by this much to keep insets even.
    static let toolbarButtonInset: CGFloat = 5

    @Environment(ExportModel.self) private var export

    var body: some View {
        HStack(spacing: 8) {
            if let running = export.running {
                HStack(spacing: 6) {
                    if let fraction = running.progress.fraction {
                        ProgressView(value: fraction)
                            .progressViewStyle(.circular)
                            .controlSize(.small)
                        Text(
                            export.isCancelling ? "Cancelling…"
                                : export.isValidating ? "Checking…" : "Exporting \(Int((fraction * 100).rounded(.down)))%"
                        )
                        .monospacedDigit()
                    } else {
                        ProgressView().controlSize(.small)
                        Text(export.isCancelling ? "Cancelling…" : "Exporting…")
                    }
                    Button("Cancel Export", systemImage: "xmark.circle.fill") { export.cancel() }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .disabled(export.isCancelling)
                        .help("Stop the export and delete the partial file")
                }
                .padding(.horizontal, Self.capsuleInset)
                .help(running.destination.lastPathComponent)
            } else if let url = export.finishedURL {
                HStack(spacing: 6) {
                    Button("Reveal in Finder", systemImage: "magnifyingglass") { export.revealInFinder() }
                        .help("Show \(url.lastPathComponent) in Finder")
                    Button("Dismiss", systemImage: "xmark.circle.fill") { export.clearFinished() }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help("Hide the export status")
                }
                // Reveal in Finder is a standard toolbar button that already sits at the running
                // status's inset from the capsule's end; only Dismiss needs the gap before Export.
                .padding(.trailing, Self.capsuleInset)
            }
            Button("Export", systemImage: "square.and.arrow.up") { export.showSheet() }
                .disabled(!export.canExport)
                .help(export.isExporting ? "An export is running" : "Export the kept sections as one clip (⌘E)")
        }
    }
}
