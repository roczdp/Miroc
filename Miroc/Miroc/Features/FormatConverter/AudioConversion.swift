import AVFoundation
import AudioToolbox
import Accelerate
import ImageIO

nonisolated struct ConversionAudioTags: @unchecked Sendable {
    var values: [String: String] = [:]
    var artwork: Data?
    var picture: Data?
    var items: [AVMetadataItem] = []
}

extension ConversionService {
    func audioTags(_ url: URL) async -> ConversionAudioTags {
        let asset = AVURLAsset(url: url)
        let items = (try? await asset.load(.commonMetadata)) ?? []
        var tags = ConversionAudioTags()
        tags.items = (try? await asset.load(.metadata)) ?? []
        for item in items {
            if item.commonKey == .commonKeyArtwork, let data = try? await item.load(.dataValue),
               let input = CGImageSourceCreateWithData(data as CFData, nil),
               let image = CGImageSourceCreateThumbnailAtIndex(input, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 1600] as CFDictionary) {
                let jpeg = NSMutableData()
                if let writer = CGImageDestinationCreateWithData(jpeg, "public.jpeg" as CFString, 1, nil) {
                    CGImageDestinationAddImage(writer, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
                    if CGImageDestinationFinalize(writer) { tags.artwork = jpeg as Data; tags.picture = ConversionContainers.picture(jpeg as Data, width: image.width, height: image.height) }
                }
            }
            if let key = item.commonKey?.rawValue, let value = try? await item.load(.stringValue) {
                switch key { case "title", "artist", "albumName", "creationDate", "description", "type":
                    tags.values[["albumName": "album", "creationDate": "date", "description": "comment", "type": "genre"][key] ?? key] = value
                default: break }
            }
        }
        for item in tags.items {
            if item.identifier == .iTunesMetadataTrackNumber || item.identifier == .id3MetadataTrackNumber {
                if let value = try? await item.load(.stringValue) { tags.values["tracknumber"] = value }
                else if let data = try? await item.load(.dataValue), data.count >= 4 { tags.values["tracknumber"] = String(Int(data[2]) << 8 | Int(data[3])) }
            }
        }
        if let picture = try? ConversionContainers.readFLACPicture(url) { setPicture(picture, tags: &tags) }
        if let comments = try? ConversionContainers.readComments(url) {
            for (key, value) in comments {
                if key == "metadata_block_picture", let picture = Data(base64Encoded: value) {
                    setPicture(picture, tags: &tags)
                } else { tags.values[key == "track" ? "tracknumber" : key] = value }
            }
        }
        if let track = tags.values.removeValue(forKey: "track") { tags.values["tracknumber"] = track }
        return tags
    }

    private func setPicture(_ picture: Data, tags: inout ConversionAudioTags) {
        tags.picture = picture
        let bytes = [UInt8](picture)
        func read32(_ position: Int) -> Int { guard position >= 0, position + 4 <= bytes.count else { return 0 }; return Int(bytes[position]) << 24 | Int(bytes[position+1]) << 16 | Int(bytes[position+2]) << 8 | Int(bytes[position+3]) }
        let descPosition = 8 + read32(4)
        guard descPosition <= bytes.count - 4 else { return }
        let sizePosition = descPosition + 4 + read32(descPosition) + 16
        guard sizePosition <= bytes.count - 4 else { return }
        let size = read32(sizePosition), start = sizePosition + 4
        guard size <= bytes.count - start else { return }
        let raw = Data(bytes[start..<start+size])
        guard let image = CGImageSourceCreateWithData(raw as CFData, nil), let decoded = CGImageSourceCreateImageAtIndex(image, 0, nil) else { return }
        let jpeg = NSMutableData()
        if let dest = CGImageDestinationCreateWithData(jpeg, "public.jpeg" as CFString, 1, nil) { CGImageDestinationAddImage(dest, decoded, nil); if CGImageDestinationFinalize(dest) { tags.artwork = jpeg as Data } }
    }

    /// Bounded, streaming resampling. The consumer may suspend for pause/backpressure.
    func audioPCM(_ url: URL, rate: Double, channels: Int, control: ConversionControl,
                  consume: (AVAudioPCMBuffer, Double) async throws -> Void) async throws {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: AVAudioChannelCount(channels), interleaved: false),
              let converter = AVAudioConverter(from: file.processingFormat, to: format),
              let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192),
              let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else { throw ConversionError.message("The selected sample rate or channel layout is unsupported.") }
        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        var ended = false
        while true {
            try await control.checkpoint()
            var callbackError: Error?
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { requested, state in
                if ended || file.framePosition >= file.length { ended = true; state.pointee = .endOfStream; return nil }
                do {
                    try file.read(into: input, frameCount: min(min(requested, input.frameCapacity), AVAudioFrameCount(min(Int64(input.frameCapacity), file.length - file.framePosition))))
                    if input.frameLength == 0 { ended = true; state.pointee = .endOfStream; return nil }
                    state.pointee = .haveData; return input
                } catch { callbackError = error; state.pointee = .noDataNow; return nil }
            }
            if let callbackError { throw callbackError }
            if let error { throw error }
            if output.frameLength > 0 { try await consume(output, min(1, Double(file.framePosition) / Double(max(1, file.length)))) }
            if status == .endOfStream { break }
            if status == .error { throw ConversionError.message("Audio decoding failed.") }
        }
    }

    func waveform(_ source: ConversionSource, cache: URL, bins: Int = 16384) async throws -> [Float] {
        let url = source.resolvedURL
        let grant = url.startAccessingSecurityScopedResource(); defer { if grant { url.stopAccessingSecurityScopedResource() } }
        if let data = try? Data(contentsOf: cache), let values = try? JSONDecoder().decode([Float].self, from: data), values.count == bins { return values }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192) else { throw ConversionError.message("Cannot allocate waveform buffer.") }
        var peaks = [Float](repeating: 0, count: bins)
        while file.framePosition < file.length {
            try Task.checkCancellation()
            let start = file.framePosition
            try file.read(into: buffer, frameCount: AVAudioFrameCount(min(8192, file.length - start)))
            guard let values = buffer.floatChannelData, buffer.frameLength > 0 else { break }
            for i in 0..<Int(buffer.frameLength) {
                let bin = min(bins - 1, Int((start + Int64(i)) * Int64(bins) / max(1, file.length)))
                for channel in 0..<Int(buffer.format.channelCount) { peaks[bin] = max(peaks[bin], abs(values[channel][i])) }
            }
        }
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(peaks).write(to: cache, options: .atomic)
        return peaks
    }

    func exportAudio(_ url: URL, to output: URL, source: ConversionSource, settings: ConversionSettings,
                     control: ConversionControl, progress: @escaping Progress) async throws {
        guard ["flac", "alac", "aac", "mp3", "opus", "wav", "aiff"].contains(settings.audioFormat), [16, 24].contains(settings.bitDepth), (0...8).contains(settings.compression), (32...320).contains(settings.audioKbps) else { throw ConversionError.message("Invalid audio encoding settings.") }
        let rate = settings.audioFormat == "opus" ? 48000 : (settings.sampleRate > 0 ? settings.sampleRate : source.sampleRate)
        let channels = settings.channels > 0 ? settings.channels : source.channels
        guard [1, 2].contains(channels), rate >= 8000, rate <= 192000 else { throw ConversionError.message("Choose mono or stereo and a sample rate between 8 and 192 kHz.") }
        let tags = settings.preserveMetadata ? await audioTags(url) : ConversionAudioTags()
        var gain: Float = 1
        if settings.normalize {
            var meter = ConversionLoudnessMeter(channels: channels)
            try await audioPCM(url, rate: 48000, channels: channels, control: control) { buffer, fraction in
                meter.process(buffer)
                await progress(.init(fraction: fraction * 0.3, phase: "Analyzing loudness…"))
            }
            gain = meter.gain(target: -16, peakDB: -1)
        }
        let start = Date()
        let base = settings.normalize ? 0.3 : 0
        let total = settings.normalize ? 0.64 : 0.94
        func report(_ fraction: Double) async {
            let elapsed = max(0.01, Date().timeIntervalSince(start))
            await progress(.init(fraction: base + fraction * total, phase: "Encoding audio…", unitsPerSecond: fraction * Double(source.bytes) / elapsed,
                                 remaining: fraction > 0.01 ? elapsed * (1 - fraction) / fraction : nil))
        }
        if settings.audioFormat == "mp3" {
            let create = try ExtraCodecs.shared.symbol("miroc_mp3_create", as: ExtraCodecs.MP3Create.self)
            let encode = try ExtraCodecs.shared.symbol("miroc_mp3_encode", as: ExtraCodecs.MP3Encode.self)
            let flush = try ExtraCodecs.shared.symbol("miroc_mp3_flush", as: ExtraCodecs.Flush.self)
            let destroy = try ExtraCodecs.shared.symbol("miroc_mp3_destroy", as: ExtraCodecs.Destroy.self)
            guard let encoder = create(Int32(rate), Int32(channels), Int32(settings.audioKbps)) else { throw ConversionError.message("MP3 does not support these encoding settings.") }
            defer { destroy(encoder) }
            FileManager.default.createFile(atPath: output.path, contents: ConversionContainers.id3(tags: tags.values, artwork: tags.artwork))
            let file = try FileHandle(forWritingTo: output); defer { try? file.close() }; try file.seekToEnd()
            var bytes = [UInt8](repeating: 0, count: 32768)
            try await audioPCM(url, rate: rate, channels: channels, control: control) { buffer, fraction in
                applyGain(buffer, gain: gain)
                let planes = buffer.floatChannelData!
                let count = encode(encoder, planes[0], planes[channels - 1], Int32(buffer.frameLength), &bytes, Int32(bytes.count))
                guard count >= 0 else { throw ConversionError.message("MP3 encoding failed.") }
                try file.write(contentsOf: Data(bytes.prefix(Int(count)))); await report(fraction)
            }
            let count = flush(encoder, &bytes, Int32(bytes.count)); guard count >= 0 else { throw ConversionError.message("MP3 finalization failed.") }
            try file.write(contentsOf: Data(bytes.prefix(Int(count)))); try file.close()
        } else if settings.audioFormat == "flac", ExtraCodecs.shared.available {
            let create = try ExtraCodecs.shared.symbol("miroc_flac_create", as: ExtraCodecs.FLACCreate.self)
            let encode = try ExtraCodecs.shared.symbol("miroc_flac_encode", as: ExtraCodecs.FLACEncode.self)
            let finish = try ExtraCodecs.shared.symbol("miroc_flac_finish", as: ExtraCodecs.FLACFinish.self)
            let destroy = try ExtraCodecs.shared.symbol("miroc_flac_destroy", as: ExtraCodecs.Destroy.self)
            guard let encoder = output.path.withCString({ create($0, Int32(rate), Int32(channels), Int32(settings.bitDepth), Int32(settings.compression)) }) else { throw ConversionError.message("FLAC does not support these settings.") }
            defer { destroy(encoder) }
            let fullScale = Double((1 << (settings.bitDepth - 1)) - 1)
            try await audioPCM(url, rate: rate, channels: channels, control: control) { buffer, fraction in
                applyGain(buffer, gain: gain)
                var samples = [Int32](repeating: 0, count: Int(buffer.frameLength) * channels)
                for frame in 0..<Int(buffer.frameLength) { for c in 0..<channels { samples[frame * channels + c] = Int32((Double(min(1, max(-1, buffer.floatChannelData![c][frame]))) * fullScale).rounded()) } }
                guard encode(encoder, samples, Int32(buffer.frameLength)) == 0 else { throw ConversionError.message("FLAC encoding failed.") }
                await report(fraction)
            }
            guard finish(encoder) == 0 else { throw ConversionError.message("FLAC finalization failed.") }
            if settings.preserveMetadata { try ConversionContainers.flacMetadata(output, tags: tags.values, picture: tags.picture) }
        } else if settings.audioFormat == "opus" {
            try await exportOpus(url, to: output, channels: channels, kbps: settings.audioKbps, gain: gain, tags: tags, control: control, report: report)
        } else {
            let formatID: AudioFormatID = switch settings.audioFormat { case "flac": kAudioFormatFLAC; case "alac": kAudioFormatAppleLossless; case "aac": kAudioFormatMPEG4AAC; default: kAudioFormatLinearPCM }
            var dictionary: [String: Any] = [AVFormatIDKey: formatID, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels]
            if formatID == kAudioFormatLinearPCM {
                dictionary[AVLinearPCMBitDepthKey] = settings.bitDepth; dictionary[AVLinearPCMIsFloatKey] = false
                dictionary[AVLinearPCMIsBigEndianKey] = settings.audioFormat == "aiff"; dictionary[AVLinearPCMIsNonInterleaved] = false
            } else if formatID == kAudioFormatMPEG4AAC { dictionary[AVEncoderBitRateKey] = settings.audioKbps * 1000 }
            else { dictionary[AVEncoderBitDepthHintKey] = settings.bitDepth }
            let file = try AVAudioFile(forWriting: output, settings: dictionary, commonFormat: .pcmFormatFloat32, interleaved: false)
            defer { file.close() }
            try await audioPCM(url, rate: rate, channels: channels, control: control) { buffer, fraction in
                applyGain(buffer, gain: gain); try file.write(from: buffer); await report(fraction)
            }
            file.close()
            if settings.preserveMetadata {
                if settings.audioFormat == "flac" { try ConversionContainers.flacMetadata(output, tags: tags.values, picture: tags.picture) }
                else if settings.audioFormat == "aac" || settings.audioFormat == "alac" { try await tagM4A(output, tags: tags, control: control) }
                else { try appendPCMMetadata(output, tags: tags, aiff: settings.audioFormat == "aiff") }
            }
        }
        try Task.checkCancellation()
        let check = try AVAudioFile(forReading: output)
        guard check.length > 0, abs(check.fileFormat.sampleRate - rate) < 1, check.fileFormat.channelCount == channels else { throw ConversionError.message("The converted audio could not be verified.") }
    }

    func tagM4A(_ url: URL, tags: ConversionAudioTags, control: ConversionControl) async throws {
        guard !tags.items.isEmpty || !tags.values.isEmpty || tags.artwork != nil else { return }
        let asset = AVURLAsset(url: url)
        guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else { throw ConversionError.message("Cannot preserve audio metadata.") }
        var metadata: [AVMetadataItem] = []
        let mapping: [String: AVMetadataIdentifier] = ["title": .commonIdentifierTitle, "artist": .commonIdentifierArtist, "album": .commonIdentifierAlbumName, "date": .commonIdentifierCreationDate, "comment": .commonIdentifierDescription, "genre": .commonIdentifierType]
        for (key, value) in tags.values { if let identifier = mapping[key] { let item = AVMutableMetadataItem(); item.identifier = identifier; item.value = value as NSString; metadata.append(item) } }
        if let artwork = tags.artwork { let item = AVMutableMetadataItem(); item.identifier = .commonIdentifierArtwork; item.value = artwork as NSData; item.dataType = kCMMetadataBaseDataType_JPEG as String; metadata.append(item) }
        if let track = tags.values["tracknumber"], let number = Int(track.split(separator: "/")[0]), number > 0, number <= 65535 {
            let item = AVMutableMetadataItem(); item.identifier = .iTunesMetadataTrackNumber; item.value = Data([0, 0, UInt8(number >> 8), UInt8(number & 255), 0, 0, 0, 0]) as NSData; metadata.append(item)
        }
        exporter.metadata = metadata
        let staging = url.deletingLastPathComponent().appendingPathComponent(".Miroc-tags-\(UUID()).m4a")
        defer { try? FileManager.default.removeItem(at: staging) }
        try await exporter.export(to: staging, as: .m4a)
        try Task.checkCancellation(); _ = try FileManager.default.replaceItemAt(url, withItemAt: staging)
    }

    func appendPCMMetadata(_ url: URL, tags: ConversionAudioTags, aiff: Bool) throws {
        let bytes = ConversionContainers.id3(tags: tags.values, artwork: tags.artwork); guard !bytes.isEmpty else { return }
        let file = try FileHandle(forUpdating: url); defer { try? file.close() }
        var end = try file.seekToEnd()
        if end % 2 == 1 { try file.write(contentsOf: Data([0])); end += 1 }
        try file.write(contentsOf: Data((aiff ? "ID3 " : "id3 ").utf8))
        try file.write(contentsOf: aiff ? ConversionContainers.be(UInt32(bytes.count)) : ConversionContainers.le(UInt32(bytes.count)))
        try file.write(contentsOf: bytes); if bytes.count % 2 == 1 { try file.write(contentsOf: Data([0])) }
        let size = try file.seekToEnd()
        guard size - 8 <= UInt32.max else { throw ConversionError.message("Use FLAC or ALAC for audio files larger than 4 GB.") }
        try file.seek(toOffset: 4); try file.write(contentsOf: aiff ? ConversionContainers.be(UInt32(size - 8)) : ConversionContainers.le(UInt32(size - 8)))
    }

    func exportOpus(_ url: URL, to output: URL, channels: Int, kbps: Int, gain: Float, tags: ConversionAudioTags,
                    control: ConversionControl, report: (Double) async -> Void) async throws {
        let create = try ExtraCodecs.shared.symbol("miroc_opus_create", as: ExtraCodecs.OpusCreate.self)
        let encode = try ExtraCodecs.shared.symbol("miroc_opus_encode", as: ExtraCodecs.OpusEncode.self)
        let delay = try ExtraCodecs.shared.symbol("miroc_opus_preskip", as: ExtraCodecs.OpusDelay.self)
        let destroy = try ExtraCodecs.shared.symbol("miroc_opus_destroy", as: ExtraCodecs.Destroy.self)
        guard let encoder = create(Int32(channels), Int32(kbps * 1000)) else { throw ConversionError.message("Cannot initialize Opus encoder.") }
        defer { destroy(encoder) }
        let preSkip = Int(delay(encoder))
        FileManager.default.createFile(atPath: output.path, contents: nil)
        let file = try FileHandle(forWritingTo: output); defer { try? file.close() }
        var ogg = OggOpusWriter(file: file)
        var header = Data("OpusHead".utf8); header.append(contentsOf: [1, UInt8(channels)]); header.append(ConversionContainers.le(UInt16(preSkip))); header.append(ConversionContainers.le(UInt32(48000))); header.append(contentsOf: [0, 0, 0])
        try ogg.packet(header, granule: 0, first: true)
        var comments = tags.values
        if let picture = tags.picture { comments["METADATA_BLOCK_PICTURE"] = picture.base64EncodedString() }
        var commentPacket = Data("OpusTags".utf8); commentPacket.append(ConversionContainers.vorbisComments(comments)); try ogg.packet(commentPacket, granule: 0)
        var pending: [Float] = []; var totalFrames = 0; var encodedFrames = 0
        var packet = [UInt8](repeating: 0, count: 4096)
        func writePacket(_ samples: [Float], final: Bool, granule: UInt64) throws {
            let count = samples.withUnsafeBufferPointer { encode(encoder, $0.baseAddress!, 960, &packet, Int32(packet.count)) }
            guard count > 0 else { throw ConversionError.message("Opus encoding failed.") }
            try ogg.packet(Data(packet.prefix(Int(count))), granule: granule, last: final)
        }
        try await audioPCM(url, rate: 48000, channels: channels, control: control) { buffer, fraction in
            applyGain(buffer, gain: gain)
            totalFrames += Int(buffer.frameLength)
            for i in 0..<Int(buffer.frameLength) { for c in 0..<channels { pending.append(buffer.floatChannelData![c][i]) } }
            while pending.count > (960 + preSkip) * channels {
                try await control.checkpoint()
                let samples = Array(pending.prefix(960 * channels)); pending.removeFirst(960 * channels)
                encodedFrames += 960; try writePacket(samples, final: false, granule: UInt64(encodedFrames))
            }
            await report(fraction)
        }
        pending.append(contentsOf: repeatElement(0, count: preSkip * channels))
        while !pending.isEmpty {
            try await control.checkpoint()
            let count = min(960 * channels, pending.count)
            var samples = Array(pending.prefix(count)); pending.removeFirst(count)
            samples.append(contentsOf: repeatElement(0, count: 960 * channels - samples.count))
            encodedFrames += 960
            try writePacket(samples, final: pending.isEmpty, granule: UInt64(pending.isEmpty ? totalFrames + preSkip : encodedFrames))
        }
        try file.close()
    }
}

nonisolated private func applyGain(_ buffer: AVAudioPCMBuffer, gain: Float) {
    guard gain != 1, let planes = buffer.floatChannelData else { return }
    var scalar = gain
    for c in 0..<Int(buffer.format.channelCount) { vDSP_vsmul(planes[c], 1, &scalar, planes[c], 1, vDSP_Length(buffer.frameLength)) }
}

/// BS.1770 K-weighting at 48 kHz, 400 ms blocks / 100 ms hop with absolute and relative gates.
nonisolated struct ConversionLoudnessMeter {
    struct Biquad {
        let b: (Double, Double, Double); let a: (Double, Double)
        var z1 = 0.0; var z2 = 0.0
        mutating func sample(_ x: Double) -> Double { let y = b.0 * x + z1; z1 = b.1 * x - a.0 * y + z2; z2 = b.2 * x - a.1 * y; return y }
    }
    var shelves: [Biquad]
    var filters: [Biquad]
    var powers: [Double] = []
    var ring = [Double](repeating: 0, count: 19200)
    var position = 0; var frames = 0; var running = 0.0
    var peak: Float = 0
    init(channels: Int) {
        shelves = Array(repeating: Biquad(b: (1.53512485958697, -2.69169618940638, 1.19839281085285), a: (-1.69065929318241, 0.73248077421585)), count: channels)
        filters = Array(repeating: Biquad(b: (1, -2, 1), a: (-1.99004745483398, 0.99007225036621)), count: channels)
    }
    mutating func process(_ buffer: AVAudioPCMBuffer) {
        guard let planes = buffer.floatChannelData else { return }
        for i in 0..<Int(buffer.frameLength) {
            var power = 0.0
            for c in 0..<shelves.count { let value = planes[c][i]; peak = max(peak, abs(value)); let filtered = filters[c].sample(shelves[c].sample(Double(value))); power += filtered * filtered }
            running += power - ring[position]; ring[position] = power; position = (position + 1) % ring.count; frames += 1
            if frames >= ring.count && frames % 4800 == 0 { powers.append(max(0, running / Double(ring.count))) }
        }
    }
    func gain(target: Double, peakDB: Double) -> Float {
        var blocks = powers
        if blocks.isEmpty && frames > 0 { blocks = [max(0, running / Double(min(frames, ring.count)))] }
        func loudness(_ power: Double) -> Double { -0.691 + 10 * log10(max(1e-20, power)) }
        let absolute = blocks.filter { loudness($0) >= -70 }
        guard !absolute.isEmpty, peak > 0 else { return 1 }
        let relative = loudness(absolute.reduce(0, +) / Double(absolute.count)) - 10
        let gated = absolute.filter { loudness($0) >= relative }
        guard !gated.isEmpty else { return 1 }
        let integrated = loudness(gated.reduce(0, +) / Double(gated.count))
        return Float(min(pow(10, (target - integrated) / 20), pow(10, peakDB / 20) / Double(peak)))
    }
}
