@preconcurrency import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Picks which frame each filmstrip tile shows.
///
/// Tiles show frames on a power-of-two grid of the source frames, so zooming in only adds
/// frames between the ones already cached, and zooming out reuses a subset of them.
public enum Filmstrip {
    /// The largest power of two that is at most the number of frames one tile covers (min 1).
    public static func frameStep(tileSeconds: Double, rate: FrameRate) -> Int64 {
        let frames = tileSeconds * rate.framesPerSecond
        guard frames.isFinite, frames >= 2 else { return 1 }
        var step: Int64 = 1
        while Double(step * 2) <= frames, step < (1 << 40) { step *= 2 }
        return step
    }

    /// The frame for a tile starting at `seconds` (drawing position), clamped to the source.
    public static func frame(forTileAt seconds: Double, step: Int64, rate: FrameRate, lastFrame: Int64) -> Int64 {
        frame(forTileAt: seconds, step: step, grid: FrameGrid(rate: rate), lastFrame: lastFrame)
    }

    public static func frame(forTileAt seconds: Double, step: Int64, grid: FrameGrid, lastFrame: Int64) -> Int64 {
        let frame = grid.frame(at: CMTime(seconds: max(0, seconds), preferredTimescale: 1_000_000_000))
        let snapped = (frame / max(1, step)) * max(1, step)
        return min(max(0, lastFrame), snapped)
    }
}

/// Filmstrip thumbnails from `AVAssetImageGenerator`, cached as JPEGs on disk (spec §4.4).
public actor ThumbnailCache {
    public nonisolated let maximumHeight: Int
    private let directory: URL
    private let grid: FrameGrid
    private let generator: AVAssetImageGenerator
    private var inFlight: [Int64: Task<CGImage, any Error>] = [:]

    public init(media: URL, directory: URL, grid: FrameGrid, maximumHeight: Int = 120) {
        self.maximumHeight = maximumHeight
        self.directory = directory.appending(path: "h\(maximumHeight)", directoryHint: .isDirectory)
        self.grid = grid
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: media))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maximumHeight * 4, height: maximumHeight)
        // Exact frames, so a cached thumbnail is the same whichever zoom level asked for it.
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        self.generator = generator
    }

    public nonisolated func fileURL(forFrame frame: Int64) -> URL {
        directory.appending(path: "\(frame).jpg")
    }

    /// The thumbnail for `frame`, from disk when cached.
    public func image(forFrame frame: Int64) async throws -> CGImage {
        if let task = inFlight[frame] { return try await task.value }
        let task = Task { try await self.load(frame) }
        inFlight[frame] = task
        defer { inFlight[frame] = nil }
        return try await task.value
    }

    private func load(_ frame: Int64) async throws -> CGImage {
        let url = fileURL(forFrame: frame)
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
           let image = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            return image
        }
        let image = try await generate(at: grid.seekTime(forFrame: frame).cmTime)
        try Task.checkCancellation()
        Self.write(image, to: url)
        return image
    }

    private func generate(at time: CMTime) async throws -> CGImage {
        try await withCheckedThrowingContinuation { continuation in
            generator.generateCGImageAsynchronously(for: time) { image, _, error in
                if let image {
                    continuation.resume(returning: image)
                } else {
                    continuation.resume(throwing: error ?? CocoaError(.fileReadCorruptFile))
                }
            }
        }
    }

    private static func write(_ image: CGImage, to url: URL) {
        let sizeDirectory = url.deletingLastPathComponent()
        let thumbnails = sizeDirectory.deletingLastPathComponent()
        // A previous source's loader must not recreate an evicted media cache entry.
        try? FileManager.default.createDirectory(at: thumbnails, withIntermediateDirectories: false)
        try? FileManager.default.createDirectory(at: sizeDirectory, withIntermediateDirectories: false)
        let partial = sizeDirectory.appending(path: ".\(UUID().uuidString).jpg")
        guard let destination = CGImageDestinationCreateWithURL(partial as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { return }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.75] as CFDictionary)
        if CGImageDestinationFinalize(destination) {
            if rename(partial.path, url.path) != 0 { try? FileManager.default.removeItem(at: partial) }
        } else {
            try? FileManager.default.removeItem(at: partial)
        }
    }
}
