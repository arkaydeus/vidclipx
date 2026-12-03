import SwiftUI
import VidClipXCore

/// The Export sheet (spec §4.7, §7): mode, resolution, quality, frame rate and container.
/// Resolution, quality and frame rate apply to re-encodes; Passthrough keeps the source's.
/// "Export…" asks where to save, then the export runs in the background.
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

            Text(Self.explanation(request, mode: export.options.mode))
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

    static func explanation(_ request: ExportModel.Request, mode: ExportMode) -> String {
        let passthrough = mode == .passthrough
        var sentences = [passthrough
            ? "Copies the original video and re-encodes only the frames near each cut, with the Mac’s hardware encoder matched to the source."
            : "Reads the original file and encodes with the Mac’s hardware encoder."]
        if request.source.info.audio != nil {
            sentences.append(passthrough && SmartRenderPlanner.canCopyAudio(request.source.info, edit: request.edit)
                ? "Audio is copied when packet timing allows it, or encoded to AAC."
                : "The audio is encoded to AAC with your gains and fades.")
        }
        sentences.append(passthrough
            ? "The result is checked before it is saved."
            : "MP4 files are optimised for streaming.")
        return sentences.joined(separator: " ")
    }

    private func summary(_ request: ExportModel.Request) -> String {
        let count = request.edit.ranges.count
        var parts = [
            count == 1 ? "1 range" : "\(count) ranges",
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
            }
            Button("Export", systemImage: "square.and.arrow.up") { export.showSheet() }
                .disabled(!export.canExport)
                .help(export.isExporting ? "An export is running" : "Export the kept ranges as one clip (⌘E)")
        }
    }
}
