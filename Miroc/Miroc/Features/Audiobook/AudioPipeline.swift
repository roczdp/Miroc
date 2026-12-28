import AVFoundation
import Foundation
import CryptoKit
import UniformTypeIdentifiers

actor AudioPipeline {
    static let rate = 48000.0
    static let extensions: Set<String> = ["mp3", "m4a", "m4b", "aac", "wav", "aiff", "aif", "caf", "flac", "alac", "mp4", "wma", "ogg", "opus"]

    func discover(_ urls: [URL]) throws -> [URL] {
        var result: [URL] = []
        for url in urls {
            try Task.checkCancellation()
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                if let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
                    for case let file as URL in enumerator {
                        try Task.checkCancellation()
                        let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                        if values?.isRegularFile == true, values?.isSymbolicLink != true, Self.extensions.contains(file.pathExtension.lowercased()) { result.append(file) }
                    }
                }
            } else { result.append(url) }
        }
        return result
    }

    func inspect(_ url: URL, fallbackBookmark: Data? = nil) async throws -> AudiobookSource {
        try Task.checkCancellation()
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        var source = AudiobookSource(url: url, bookmark: (try? AudiobookFiles.bookmark(url)) ?? fallbackBookmark,
                                     title: AudiobookFiles.cleanTitle(url.deletingPathExtension().lastPathComponent))
        source.size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init) ?? 0
        do {
            let file = try AVAudioFile(forReading: url)
            source.duration = Double(file.length) / file.processingFormat.sampleRate
            source.sampleRate = file.fileFormat.sampleRate
            source.channels = Int(file.fileFormat.channelCount)
            guard source.duration.isFinite, source.duration > 0 else { throw AudiobookError.message("The audio file is empty.") }
            let asset = AVURLAsset(url: url)
            let format = file.fileFormat.streamDescription.pointee.mFormatID
            switch format {
            case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2: source.codec = "AAC"
            case kAudioFormatAppleLossless: source.codec = "ALAC"
            case kAudioFormatMPEGLayer3: source.codec = "MP3"
            case kAudioFormatLinearPCM: source.codec = "PCM"
            case kAudioFormatFLAC: source.codec = "FLAC"
            default: source.codec = url.pathExtension.uppercased()
            }
            if let track = try? await asset.loadTracks(withMediaType: .audio).first,
               let rate = try? await track.load(.estimatedDataRate), rate.isFinite, rate > 0 {
                source.bitrate = Int(rate.rounded())
            }
            if source.bitrate == nil, format == kAudioFormatLinearPCM {
                let description = file.fileFormat.streamDescription.pointee
                source.bitrate = Int(source.sampleRate) * Int(description.mBitsPerChannel) * source.channels
            }
            let tags = (try? await asset.load(.metadata)) ?? []
            if let item = tags.first(where: { $0.identifier == .iTunesMetadataTrackNumber || $0.identifier == .id3MetadataTrackNumber }) {
                if let number = try? await item.load(.numberValue), number.intValue > 0 { source.trackNumber = number.intValue }
                else if let text = try? await item.load(.stringValue), let number = Int(text.split(separator: "/").first.map(String.init) ?? ""), number > 0 { source.trackNumber = number }
                else if let data = try? await item.load(.dataValue), data.count >= 4 {
                    let bytes = Array(data); let number = Int(bytes[2]) << 8 | Int(bytes[3])
                    if number > 0 { source.trackNumber = number }
                }
            }
            let metadata = (try? await asset.load(.commonMetadata)) ?? []
            if let item = metadata.first(where: { $0.commonKey == .commonKeyTitle }), let title = try? await item.load(.stringValue), !title.isEmpty { source.title = title }
            source.fingerprint = try fingerprint(url, size: source.size)
        } catch is CancellationError { throw CancellationError() }
        catch { source.issue = error.localizedDescription }
        return source
    }

    func embeddedChapters(_ source: AudiobookSource) async -> [AudiobookChapter] {
        let url = AudiobookFiles.resolve(source.url, bookmark: source.bookmark)
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let asset = AVURLAsset(url: url)
        guard let groups = try? await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: ["zh-Hans", "en", "und"]) else { return [] }
        var result: [AudiobookChapter] = []
        for group in groups {
            let title = try? await group.items.first(where: { $0.commonKey == .commonKeyTitle })?.load(.stringValue)
            let start = group.timeRange.start.seconds
            if start.isFinite, start >= 0, start < source.duration { result.append(AudiobookChapter(title: title ?? source.title, start: start)) }
        }
        return result
    }

    private func fingerprint(_ url: URL, size: Int64) throws -> String {
        // Hash the entire compressed source in bounded blocks, so equal names and
        // coincidentally equal leading/trailing samples never discard valid audio.
        let file = try FileHandle(forReadingFrom: url); defer { try? file.close() }
        var hash = SHA256()
        while let data = try file.read(upToCount: 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation(); hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func analyze(_ source: AudiobookSource, cache: URL) throws -> Bool {
        let url = AudiobookFiles.resolve(source.url, bookmark: source.bookmark)
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let target = cache.appendingPathComponent("\(source.id).wave")
        let partial = cache.appendingPathComponent("\(source.id).partial")
        defer { try? FileManager.default.removeItem(at: partial) }
        FileManager.default.createFile(atPath: partial.path, contents: nil)
        let output = try FileHandle(forWritingTo: partial); defer { try? output.close() }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192) else { throw AudiobookError.message("Cannot allocate audio buffer.") }
        let bucketFrames = max(1, Int(file.processingFormat.sampleRate / 10))
        var peak: Float = 0; var totalPeak: Float = 0; var count = 0
        var pending: [Float] = []
        while true {
            try Task.checkCancellation()
            if file.framePosition >= file.length { break }
            try file.read(into: buffer, frameCount: AVAudioFrameCount(min(Int64(buffer.frameCapacity), file.length - file.framePosition)))
            guard buffer.frameLength > 0, let data = buffer.floatChannelData else { break }
            for frame in 0..<Int(buffer.frameLength) {
                for channel in 0..<Int(buffer.format.channelCount) { peak = max(peak, abs(data[channel][frame])) }
                count += 1
                if count == bucketFrames {
                    totalPeak = max(totalPeak, peak); pending.append(peak); peak = 0; count = 0
                }
            }
            if pending.count >= 1024 {
                try pending.withUnsafeBytes { try output.write(contentsOf: Data($0)) }; pending.removeAll(keepingCapacity: true)
            }
        }
        totalPeak = max(totalPeak, peak)
        if count > 0 { pending.append(peak) }
        try pending.withUnsafeBytes { try output.write(contentsOf: Data($0)) }
        try output.close()
        if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
        try FileManager.default.moveItem(at: partial, to: target)
        return totalPeak < 0.0001
    }

    func waveform(_ project: AudiobookProject, cache: URL, start: Double, end: Double, bins: Int = 700) throws -> [Float] {
        guard end > start, bins > 0 else { return [] }
        var result = [Float](repeating: 0, count: bins); var position = 0.0
        for source in project.sources where source.isValid {
            defer { position += source.duration }
            let lo = max(start, position); let hi = min(end, position + source.duration)
            guard hi > lo else { continue }
            let fileURL = cache.appendingPathComponent("\(source.id).wave")
            guard let file = try? FileHandle(forReadingFrom: fileURL) else { continue }
            defer { try? file.close() }
            let first = max(0, Int((lo - position) * 10)); let last = Int(ceil((hi - position) * 10))
            try file.seek(toOffset: UInt64(first * 4))
            // Read only visible data. At full-book zoom aggregate in small chunks.
            var index = first
            while index < last {
                try Task.checkCancellation()
                guard let data = try file.read(upToCount: min(4096, (last - index) * 4)), data.count >= 4 else { break }
                for byte in stride(from: 0, to: data.count - 3, by: 4) {
                    let value = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: byte, as: Float.self) }
                    let time = position + Double(index) / 10
                    let bin = min(bins - 1, max(0, Int((time - start) / (end - start) * Double(bins))))
                    result[bin] = max(result[bin], value); index += 1
                }
            }
        }
        return result
    }

    /// The converter and encoder retain only a few thousand PCM frames at once.
    private func convert(_ source: AudiobookSource, channels: Int, consume: (AVAudioPCMBuffer) throws -> Void) throws {
        let url = AudiobookFiles.resolve(source.url, bookmark: source.bookmark)
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Self.rate, channels: AVAudioChannelCount(channels), interleaved: false),
              let converter = AVAudioConverter(from: file.processingFormat, to: format),
              let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192),
              let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else { throw AudiobookError.message("Unsupported audio conversion.") }
        var readError: Error?
        while true {
            try Task.checkCancellation()
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { count, status in
                do {
                    guard file.framePosition < file.length else { status.pointee = .endOfStream; return nil }
                    try file.read(into: input, frameCount: AVAudioFrameCount(min(Int64(min(count, input.frameCapacity)), file.length - file.framePosition)))
                    status.pointee = input.frameLength > 0 ? .haveData : .endOfStream
                    return input.frameLength > 0 ? input : nil
                } catch { readError = error; status.pointee = .endOfStream; return nil }
            }
            if let readError { throw readError }
            if let error { throw error }
            if output.frameLength > 0 { try consume(output) }
            if status == .endOfStream { break }
            if status == .error { throw AudiobookError.message("Audio conversion failed.") }
        }
    }

    func export(_ project: AudiobookProject, directory: URL, cache: URL, cover: Data?, progress: @Sendable (Double, String) async -> Void) async throws -> AudiobookResult {
        guard !project.sources.isEmpty, project.sources.allSatisfy(\.isValid), project.duration > 0,
              !project.metadata.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              project.chapters.allSatisfy({ !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
              !project.chapters.isEmpty, abs(project.chapters[0].start) < 0.001 else { throw AudiobookError.message("Check the source files and chapters before exporting.") }
        let access = directory.startAccessingSecurityScopedResource()
        defer { if access { directory.stopAccessingSecurityScopedResource() } }
        let filename = URL(fileURLWithPath: project.outputName).lastPathComponent
        guard !filename.isEmpty, filename != ".m4b", !filename.hasPrefix("."), filename.lowercased().hasSuffix(".m4b") else { throw AudiobookError.message("Choose a valid .m4b file name.") }
        let destination = directory.appendingPathComponent(filename)
        let destinationPath = destination.resolvingSymlinksInPath().standardizedFileURL
        guard !project.sources.contains(where: { AudiobookFiles.resolve($0.url, bookmark: $0.bookmark).resolvingSymlinksInPath().standardizedFileURL == destinationPath }) else {
            throw AudiobookError.message("Choose an output path different from the original audio.")
        }
        let staging = directory.appendingPathComponent(".Miroc-\(UUID()).m4b")
        let taskDirectory = cache.appendingPathComponent("Export-\(UUID())")
        try FileManager.default.createDirectory(at: taskDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging); try? FileManager.default.removeItem(at: taskDirectory) }
        let encoded = taskDirectory.appendingPathComponent("audio.m4a")
        var input = encoded; var sourceAccess = false; var existingURL: URL?
        defer { if sourceAccess { existingURL?.stopAccessingSecurityScopedResource() } }
        if project.metadataOnly {
            guard project.canUpdateMetadata, let result = project.result else { throw AudiobookError.message("Audio or chapters changed. Use full packaging.") }
            let existing = AudiobookFiles.resolve(result.url, bookmark: result.bookmark)
            sourceAccess = existing.startAccessingSecurityScopedResource(); existingURL = existing
            guard FileManager.default.fileExists(atPath: existing.path) else { throw AudiobookError.message("Locate the previous output before updating metadata.") }
            input = existing
        } else {
            for source in project.sources {
                try Task.checkCancellation()
                let url = AudiobookFiles.resolve(source.url, bookmark: source.bookmark)
                let grant = url.startAccessingSecurityScopedResource()
                defer { if grant { url.stopAccessingSecurityScopedResource() } }
                guard try fingerprint(url, size: source.size) == source.fingerprint else { throw AudiobookError.message("A source file changed. Reimport it before exporting.") }
            }
            var gain: Float = 1
            let channels = project.preset.channels
            if project.normalize {
                var meter = LoudnessMeter(channels: channels)
                var completed = 0.0
                for source in project.sources {
                    try convert(source, channels: channels) { meter.process($0) }
                    completed += source.duration
                    await progress(completed / project.duration * 0.35, "Analyzing loudness…")
                }
                gain = meter.gain(target: channels == 1 ? -18 : -16)
            }
            let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: Self.rate,
                                          AVNumberOfChannelsKey: channels, AVEncoderBitRateKey: project.preset.bitrate]
            let writer = try AVAudioFile(forWriting: encoded, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            var completed = 0.0
            for source in project.sources {
                try convert(source, channels: channels) { buffer in
                    if gain != 1, let data = buffer.floatChannelData {
                        for channel in 0..<channels { for index in 0..<Int(buffer.frameLength) { data[channel][index] *= gain } }
                    }
                    try writer.write(from: buffer)
                }
                completed += source.duration
                await progress((project.normalize ? 0.35 : 0) + completed / project.duration * (project.normalize ? 0.5 : 0.85), "Encoding AAC…")
            }
            writer.close()
        }
        try Task.checkCancellation()
        await progress(0.9, "Writing chapters and metadata…")
        try M4BContainer.write(input: input, output: staging, project: project, cover: cover)
        let asset = AVURLAsset(url: staging)
        let actualDuration = try await asset.load(.duration).seconds
        let chapters = try await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: ["zh-Hans", "en", "und"])
        guard abs(actualDuration - project.duration) < 0.25, chapters.count == project.chapters.count else { throw AudiobookError.message("The output chapter or duration check failed. The previous output was kept.") }
        for (index, chapter) in chapters.enumerated() {
            let title = try await chapter.items.first(where: { $0.commonKey == .commonKeyTitle })?.load(.stringValue)
            guard title == project.chapters[index].title, abs(chapter.timeRange.start.seconds - project.chapters[index].start) < 0.002 else {
                throw AudiobookError.message("The output chapter title or boundary check failed.")
            }
        }
        try Task.checkCancellation()
        if FileManager.default.fileExists(atPath: destination.path) { _ = try FileManager.default.replaceItemAt(destination, withItemAt: staging) }
        else { try FileManager.default.moveItem(at: staging, to: destination) }
        let size = (try destination.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0
        await progress(1, "Completed")
        return AudiobookResult(url: destination, bookmark: try? AudiobookFiles.bookmark(destination, readOnly: false), size: Int64(size), duration: actualDuration, chapterCount: chapters.count, audioSignature: project.audioSignature, chapterSignature: project.chapterSignature)
    }
}

/// BS.1770 K-weighting, 400 ms blocks with 75% overlap and absolute/relative gates.
/// Gain also respects a -1 dBFS sample-peak ceiling (not a true-peak limiter).
nonisolated private struct LoudnessMeter {
    struct Filter {
        var b0: Double; var b1: Double; var b2: Double; var a1: Double; var a2: Double
        var x1 = 0.0; var x2 = 0.0; var y1 = 0.0; var y2 = 0.0
        mutating func apply(_ x: Double) -> Double {
            let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            x2 = x1; x1 = x; y2 = y1; y1 = y; return y
        }
    }
    var shelves: [Filter]
    var highpasses: [Filter]
    var energies: [Double] = []
    var recent: [Double] = []
    var sum = 0.0; var count = 0; var peak = 0.0
    init(channels: Int) {
        shelves = Array(repeating: Filter(b0: 1.53512485958697, b1: -2.69169618940638, b2: 1.19839281085285, a1: -1.69065929318241, a2: 0.73248077421585), count: channels)
        highpasses = Array(repeating: Filter(b0: 1, b1: -2, b2: 1, a1: -1.99004745483398, a2: 0.99007225036621), count: channels)
    }
    mutating func process(_ buffer: AVAudioPCMBuffer) {
        guard let data = buffer.floatChannelData else { return }
        for frame in 0..<Int(buffer.frameLength) {
            for channel in shelves.indices {
                let sample = Double(data[channel][frame]); peak = max(peak, abs(sample))
                let weighted = highpasses[channel].apply(shelves[channel].apply(sample)); sum += weighted * weighted
            }
            count += 1
            if count == 4800 {
                recent.append(sum / 4800); if recent.count > 4 { recent.removeFirst() }
                if recent.count == 4 { energies.append(recent.reduce(0, +) / 4) }
                sum = 0; count = 0
            }
        }
    }
    func gain(target: Double) -> Float {
        let absolute = pow(10, (-70 + 0.691) / 10)
        let gated = energies.filter { $0 > absolute }
        guard !gated.isEmpty, peak > 0 else { return 1 }
        let relative = gated.reduce(0, +) / Double(gated.count) * 0.1
        let final = gated.filter { $0 >= relative }
        let loudness = -0.691 + 10 * log10(final.reduce(0, +) / Double(final.count))
        return Float(min(pow(10, (target - loudness) / 20), pow(10, -1.0 / 20) / peak))
    }
}
