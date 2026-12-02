import SwiftUI
import VidClipXCore

/// First-run screen: explains and downloads the managed tools.
struct ToolsSetupView: View {
    @Environment(ToolsModel.self) private var tools

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Text("VidClipX needs a few tools")
                    .font(.title2.weight(.semibold))
                Text("""
                    VidClipX downloads pinned, checksum-verified copies of these open-source \
                    tools into its Application Support folder. Nothing is installed system-wide.
                    """)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let error = tools.configurationError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
            }

            VStack(spacing: 0) {
                ForEach(tools.rows) { row in
                    ToolRowView(row: row)
                        .padding(.vertical, 10)
                    if row.id != tools.rows.last?.id { Divider() }
                }
            }
            .padding(.horizontal, 14)
            .background(.background.secondary, in: .rect(cornerRadius: 10))

            HStack {
                Button("Show Folder") { tools.revealToolsFolder() }
                Spacer()
                if tools.isBusy { ProgressView().controlSize(.small) }
                Button(tools.hasFailures ? "Retry" : "Download Tools") {
                    Task { await tools.installMissing() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(tools.isBusy || tools.configurationError != nil)
            }
        }
        .padding(28)
        .frame(maxWidth: 560)
    }
}

/// One tool: name, pinned version and live status. Shared with Settings.
struct ToolRowView: View {
    let row: ToolsModel.Row
    var onReinstall: (() -> Void)?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.spec.id.displayName).font(.headline)
                Text(row.spec.version).font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            .frame(width: 110, alignment: .leading)

            status
                .frame(maxWidth: .infinity, alignment: .leading)

            if let onReinstall {
                Button("Reinstall", action: onReinstall)
                    .controlSize(.small)
            }
        }
    }

    @ViewBuilder private var status: some View {
        switch row.state {
        case .checking:
            Text("Checking…").foregroundStyle(.secondary)
        case .missing:
            Text("Not installed").foregroundStyle(.secondary)
        case let .installing(phase):
            InstallProgressView(phase: phase)
        case .installed:
            Label("Ready", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case let .invalid(reason):
            Label(reason, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        case let .failed(message):
            Label(message, systemImage: "xmark.octagon.fill")
                .foregroundStyle(.red)
                .textSelection(.enabled)
                .lineLimit(4)
        }
    }
}

private struct InstallProgressView: View {
    let phase: InstallPhase

    var body: some View {
        switch phase {
        case let .downloading(bytes, expected?) where expected > 0:
            ProgressView(value: Double(bytes), total: Double(expected)) {
                EmptyView()
            } currentValueLabel: {
                Text("\(Self.format(bytes)) of \(Self.format(expected))")
            }
        case let .downloading(bytes, _):
            labelled("Downloading… \(Self.format(bytes))")
        case .verifying:
            labelled("Verifying checksum…")
        case .extracting:
            labelled("Extracting…")
        case .testing:
            labelled("Testing…")
        case .finished:
            labelled("Finishing…")
        }
    }

    private func labelled(_ text: String) -> some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text(text).foregroundStyle(.secondary)
        }
    }

    private static func format(_ bytes: Int64) -> String {
        bytes.formatted(.byteCount(style: .file))
    }
}
