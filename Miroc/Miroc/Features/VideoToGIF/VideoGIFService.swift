import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Keep sandbox access alive for the player and all decoding tasks.
nonisolated final class VideoSource: @unchecked Sendable {
    let url: URL
    let id = UUID()
    private let hasAccess: Bool

    init(url: URL) {
        self.url = url
        hasAccess = url.startAccessingSecurityScopedResource()
    }

    deinit {
        if hasAccess { url.stopAccessingSecurityScopedResource() }
    }
}

nonisolated struct VideoMetadata: Codable, Sendable {
    let duration: Double
    let width: Int
    let height: Int
    let fps: Double

    var frameRates: [Double] {
        var rates = stride(from: 5.0, through: fps, by: 5).map { $0 }
        if let last = rates.last, abs(last - fps) < 0.001 {
            rates[rates.count - 1] = fps
        } else {
            rates.append(fps)
        }
        return rates
    }

    var fullCrop: GIFCrop { GIFCrop(x: 0, y: 0, width: width, height: height) }
}

nonisolated struct GIFClip: Codable, Equatable, Sendable {
    static let maximumFrames = 300
    let start: Double
    let end: Double
    let fps: Double

    var frameCount: Int {
        guard start.isFinite, end.isFinite, fps.isFinite, end > start, fps > 0 else { return 0 }
        let count = ceil((end - start) * fps - 0.000001)
        return Int(min(count, Double(Int.max / 2)))
    }

    func sampleTimes() throws -> [Double] {
        guard start >= 0, frameCount > 0 else { throw VideoGIFError.invalidRange }
        guard frameCount <= Self.maximumFrames else { throw VideoGIFError.tooManyFrames }
        return (0..<frameCount).map { start + Double($0) / fps }
    }
}

nonisolated enum GIFPlaybackMode: String, Codable, CaseIterable, Sendable {
    case fixed, preserveDuration

    var titleKey: String {
        switch self {
        case .fixed: "Fixed frame interval"
        case .preserveDuration: "Keep clip duration"
        }
    }
}

/// The single timing authority for both preview players and the encoder.
/// GIF delays are integer centiseconds. Keep the existing 20 ms compatibility floor.
nonisolated struct GIFTimeline: Equatable, Sendable {
    let ticks: [Int]
    let ends: [Int]
    var totalTicks: Int { ends.last ?? 0 }
    var duration: Double { Double(totalTicks) / 100 }
    var delays: [Double] { ticks.map { Double($0) / 100 } }

    init(clip: GIFClip, frames: [GIFFrame], mode: GIFPlaybackMode) {
        var idealEnd = 0.0
        var encodedEnd = 0
        var ticks: [Int] = []
        var ends: [Int] = []
        for (index, frame) in frames.enumerated() {
            let seconds: Double
            switch mode {
            case .fixed:
                seconds = min(1 / clip.fps, max(0, clip.end - frame.requestedTime))
            case .preserveDuration:
                // Include the leading gap in the first retained frame's hold time.
                let start = index == 0 ? clip.start : frame.requestedTime
                let end = index + 1 < frames.count ? frames[index + 1].requestedTime : clip.end
                seconds = max(0, end - start)
            }
            idealEnd += seconds * 100
            let delay = max(2, Int(idealEnd.rounded()) - encodedEnd)
            ticks.append(delay)
            encodedEnd += delay
            ends.append(encodedEnd)
        }
        self.ticks = ticks
        self.ends = ends
    }

    func frameIndex(at seconds: Double) -> Int {
        guard !ends.isEmpty, seconds.isFinite else { return 0 }
        let tick = max(0, min(Double(totalTicks) - 0.000001, seconds * 100))
        return ends.firstIndex { Double($0) > tick } ?? ends.count - 1
    }
}

nonisolated struct GIFFrame: Identifiable, @unchecked Sendable {
    let id: Int
    let requestedTime: Double
    let actualTime: Double
    let thumbnail: CGImage
}

nonisolated struct GIFCrop: Codable, Equatable, Sendable {
    var x: Int
    var y: Int
    var width: Int
    var height: Int

    var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    func isValid(in metadata: VideoMetadata) -> Bool {
        x >= 0 && y >= 0 && width > 0 && height > 0
            && width <= metadata.width && height <= metadata.height
            && x <= metadata.width - width && y <= metadata.height - height
    }
}

nonisolated struct GIFExportSettings: Equatable, Sendable {
    let crop: GIFCrop
    let scale: Double
    let mode: GIFPlaybackMode
    var width: Int { max(1, Int((Double(crop.width) * scale / 100).rounded(.down))) }
    var height: Int { max(1, Int((Double(crop.height) * scale / 100).rounded(.down))) }
}

nonisolated struct GIFResult: Codable, Sendable {
    let url: URL
    let byteCount: Int
    let width: Int
    let height: Int
    let frameCount: Int
    let duration: Double
}

nonisolated enum VideoGIFError: Error {
    case invalidVideo, invalidRange, tooManyFrames, noFrames, invalidCrop, encodingFailed

    var messageKey: String {
        switch self {
        case .invalidVideo: "This file does not contain a readable video track."
        case .invalidRange: "Choose an end time after the start time, within the video."
        case .tooManyFrames: "This selection exceeds 300 frames. Shorten the clip or lower the frame rate."
        case .noFrames: "Select at least one frame to create a GIF."
        case .invalidCrop: "Keep the crop inside the video and choose a scale above 0% and at most 100%."
        case .encodingFailed: "The GIF could not be created. Try fewer frames or a smaller size."
        }
    }
}

/// Decoding, cropping, encoding and file writes run outside the UI actor.
actor VideoGIFService {
    typealias Progress = @Sendable (Double) async -> Void

    func inspect(_ source: VideoSource) async throws -> VideoMetadata {
        let asset = AVURLAsset(url: source.url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw VideoGIFError.invalidVideo
        }
        let duration = try await asset.load(.duration).seconds
        let size = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let nominalFPS = Double(try await track.load(.nominalFrameRate))
        let minimumFrameDuration = try await track.load(.minFrameDuration).seconds
        let fps = nominalFPS.isFinite && nominalFPS > 0 ? nominalFPS
            : (minimumFrameDuration.isFinite && minimumFrameDuration > 0 ? 1 / minimumFrameDuration : 0)
        let bounds = CGRect(origin: .zero, size: size).applying(transform)
        guard duration.isFinite, duration > 0, abs(bounds.width) >= 1, abs(bounds.height) >= 1,
              fps.isFinite, fps > 0 else { throw VideoGIFError.invalidVideo }
        try Task.checkCancellation()
        return VideoMetadata(duration: duration, width: Int(abs(bounds.width).rounded()),
                             height: Int(abs(bounds.height).rounded()), fps: fps)
    }

    func extract(_ source: VideoSource, clip: GIFClip, progress: Progress) async throws -> [GIFFrame] {
        let times = try clip.sampleTimes()
        let generator = imageGenerator(source, longEdge: 400)
        defer { generator.cancelAllCGImageGeneration() }
        var frames: [GIFFrame] = []
        for (index, time) in times.enumerated() {
            try Task.checkCancellation()
            let result = try await generator.image(at: CMTime(seconds: time, preferredTimescale: 60000))
            try Task.checkCancellation()
            // Variable-rate footage can map adjacent sample times to the same source frame.
            if frames.last.map({ abs($0.actualTime - result.actualTime.seconds) > 0.000001 }) ?? true {
                frames.append(GIFFrame(id: index, requestedTime: time, actualTime: result.actualTime.seconds,
                                       thumbnail: result.image))
            }
            await progress(Double(index + 1) / Double(times.count))
        }
        guard !frames.isEmpty else { throw VideoGIFError.noFrames }
        return frames
    }

    func encode(_ source: VideoSource, clip: GIFClip, frames: [GIFFrame],
                settings: GIFExportSettings, directory: URL? = nil, progress: Progress) async throws -> GIFResult {
        _ = try clip.sampleTimes()
        guard !frames.isEmpty, frames.count <= GIFClip.maximumFrames else { throw VideoGIFError.noFrames }
        let metadata = try await inspect(source)
        guard settings.crop.isValid(in: metadata), settings.scale.isFinite,
              settings.scale > 0, settings.scale <= 100 else { throw VideoGIFError.invalidCrop }
        let timeline = GIFTimeline(clip: clip, frames: frames, mode: settings.mode)
        guard timeline.ticks.allSatisfy({ $0 <= 65535 }) else { throw VideoGIFError.invalidRange }
        try Task.checkCancellation()
        let folder = directory ?? FileManager.default.temporaryDirectory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("Miroc-\(UUID()).gif")
        var completed = false
        defer { if !completed { try? FileManager.default.removeItem(at: url) } }
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString,
                                                               frames.count, nil) else {
            throw VideoGIFError.encodingFailed
        }
        CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary:
            [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let generator = imageGenerator(source, longEdge: nil)
        defer { generator.cancelAllCGImageGeneration() }
        for (index, frame) in frames.enumerated() {
            try Task.checkCancellation()
            let result = try await generator.image(at: CMTime(seconds: frame.actualTime, preferredTimescale: 60000))
            try Task.checkCancellation()
            try autoreleasepool {
                let image = try Self.render(result.image, metadata: metadata, settings: settings)
                let delay = Double(timeline.ticks[index]) / 100
                CGImageDestinationAddImage(destination, image, [kCGImagePropertyGIFDictionary: [
                    kCGImagePropertyGIFDelayTime: delay,
                    kCGImagePropertyGIFUnclampedDelayTime: delay
                ]] as CFDictionary)
            }
            await progress(Double(index + 1) / Double(frames.count + 1))
        }
        try Task.checkCancellation()
        guard CGImageDestinationFinalize(destination) else { throw VideoGIFError.encodingFailed }
        try Task.checkCancellation()
        let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        await progress(1)
        try Task.checkCancellation()
        completed = true
        return GIFResult(url: url, byteCount: bytes, width: settings.width, height: settings.height,
                         frameCount: frames.count, duration: timeline.duration)
    }

    /// Restore exact saved frame identities, even when the draft clip has changed.
    func restoreFrames(_ records: [GIFProjectFrame], source: VideoSource?, cache: URL) async throws -> [GIFFrame] {
        let generator = source.map { imageGenerator($0, longEdge: 400) }
        defer { generator?.cancelAllCGImageGeneration() }
        var restored: [GIFFrame] = []
        for record in records {
            try Task.checkCancellation()
            let file = cache.appendingPathComponent("frame-\(record.id).png")
            let image: CGImage
            if let data = CGImageSourceCreateWithURL(file as CFURL, nil),
               let cached = CGImageSourceCreateImageAtIndex(data, 0, nil) {
                image = cached
            } else if let generator {
                image = try await generator.image(at: CMTime(seconds: record.actualTime, preferredTimescale: 60000)).image
            } else { continue }
            restored.append(GIFFrame(id: record.id, requestedTime: record.requestedTime,
                                     actualTime: record.actualTime, thumbnail: image))
        }
        return restored
    }

    func cacheFrames(_ frames: [GIFFrame], in directory: URL) throws {
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for frame in frames {
            try Task.checkCancellation()
            let url = directory.appendingPathComponent("frame-\(frame.id).png")
            guard let target = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                throw VideoGIFError.encodingFailed
            }
            CGImageDestinationAddImage(target, frame.thumbnail, nil)
            guard CGImageDestinationFinalize(target) else { throw VideoGIFError.encodingFailed }
        }
    }

    nonisolated static func render(_ image: CGImage, metadata: VideoMetadata,
                                  settings: GIFExportSettings) throws -> CGImage {
        let ratioX = Double(image.width) / Double(metadata.width)
        let ratioY = Double(image.height) / Double(metadata.height)
        let crop = settings.crop.rect.applying(CGAffineTransform(scaleX: ratioX, y: ratioY))
        guard let cropped = image.cropping(to: crop),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: settings.width, height: settings.height,
                bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw VideoGIFError.encodingFailed
        }
        context.interpolationQuality = .high
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: settings.width, height: settings.height))
        guard let output = context.makeImage() else { throw VideoGIFError.encodingFailed }
        return output
    }

    func save(_ result: GIFResult, to destination: URL) throws {
        let access = destination.startAccessingSecurityScopedResource()
        defer { if access { destination.stopAccessingSecurityScopedResource() } }
        try Task.checkCancellation()
        let data = try Data(contentsOf: result.url, options: .mappedIfSafe)
        try Task.checkCancellation()
        try data.write(to: destination, options: .atomic)
    }

    private func imageGenerator(_ source: VideoSource, longEdge: Int?) -> AVAssetImageGenerator {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: source.url))
        generator.appliesPreferredTrackTransform = true
        if let longEdge { generator.maximumSize = CGSize(width: longEdge, height: longEdge) }
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return generator
    }
}
