import Foundation

// Surface each error's `description` through `localizedDescription` for the UI.
extension ProcessRunnerError: LocalizedError {
    public var errorDescription: String? { description }
}

extension ToolInstallError: LocalizedError {
    public var errorDescription: String? { description }
}

extension FileFetcherError: LocalizedError {
    public var errorDescription: String? { description }
}

extension YtDlpRelease.ResolveError: LocalizedError {
    public var errorDescription: String? { description }
}

extension DownloadError: LocalizedError {
    public var errorDescription: String? { description }
}

extension VideoMetadata.DecodeError: LocalizedError {
    public var errorDescription: String? { description }
}

extension IngestError: LocalizedError {
    public var errorDescription: String? { description }
}

extension ExportError: LocalizedError {
    public var errorDescription: String? { description }
}
