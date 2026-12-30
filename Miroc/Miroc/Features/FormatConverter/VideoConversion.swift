import AVFoundation
import VideoToolbox
import CoreImage

extension ConversionService {
    func exportVideo(_ url: URL, to output: URL, source: ConversionSource, settings: ConversionSettings,
                     control: ConversionControl, targetBitrate: Int? = nil, progress: @escaping Progress) async throws {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw ConversionError.message("The source video track is missing.") }
        let formats = try await track.load(.formatDescriptions)
        guard let originalDescription = formats.first else { throw ConversionError.message("Invalid video description.") }
        let extensions = (CMFormatDescriptionGetExtensions(originalDescription) as NSDictionary?) ?? [:]
        let preserveHDR = source.hdr && settings.hdrMode == "preserve"
        if preserveHDR && settings.videoCodec == "h264" {
            throw ConversionError.message("Use HEVC Main 10, ProRes 422, or AV1 Main 10 to preserve HDR.")
        }
        let plan = VideoConversionPlan(source: source, settings: settings)
        let width = plan.width, height = plan.height, fps = plan.fps
        let bitrate = targetBitrate ?? plan.bitrate
        guard fps.isFinite, fps >= 1, fps <= 240 else { throw ConversionError.message("Invalid video frame rate or bitrate.") }
        if let bitrate = bitrate, !(1...2_000_000_000).contains(bitrate) {
            throw ConversionError.message("The source bitrate is too high. Choose High, Medium, or Low instead.")
        }
        guard ["h264", "hevc", "prores", "av1"].contains(settings.videoCodec), ["mp4", "mov"].contains(settings.videoContainer), ["aac", "alac", "none"].contains(settings.videoAudio), source.duration.isFinite else { throw ConversionError.message("Invalid video conversion settings.") }
        let deep = preserveHDR || settings.videoProfile == "main10"
        let reader = try AVAssetReader(asset: asset)
        let pixelType = deep ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let videoOutput = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: pixelType])
        videoOutput.alwaysCopiesSampleData = false
        reader.add(videoOutput)
        let writer = try AVAssetWriter(outputURL: output, fileType: settings.videoCodec == "prores" || settings.videoContainer == "mov" ? .mov : .mp4)
        let sourcePrimary = extensions[kCMFormatDescriptionExtension_ColorPrimaries] as? String ?? AVVideoColorPrimaries_ITU_R_709_2
        let sourceTransfer = extensions[kCMFormatDescriptionExtension_TransferFunction] as? String ?? AVVideoTransferFunction_ITU_R_709_2
        let sourceMatrix = extensions[kCMFormatDescriptionExtension_YCbCrMatrix] as? String ?? AVVideoYCbCrMatrix_ITU_R_709_2
        let primary = preserveHDR ? sourcePrimary : AVVideoColorPrimaries_ITU_R_709_2
        let transfer = preserveHDR ? sourceTransfer : AVVideoTransferFunction_ITU_R_709_2
        let matrix = preserveHDR ? sourceMatrix : AVVideoYCbCrMatrix_ITU_R_709_2
        var videoInput: AVAssetWriterInput?
        var adaptor: AVAssetWriterInputPixelBufferAdaptor?
        var av1: ConversionAV1Encoder?
        if settings.videoCodec == "av1" {
            av1 = try ConversionAV1Encoder(width: width, height: height, fps: fps, kbps: max(1, Int((Double(bitrate!) / 1000).rounded())), depth: deep ? 10 : 8, primary: preserveHDR ? 9 : 1, transfer: preserveHDR ? (sourceTransfer.contains("2084") ? 16 : 18) : 1, matrix: preserveHDR ? 9 : 1)
            let description = try av1!.description(primary: primary, transfer: transfer, matrix: matrix)
            videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: description)
        } else {
            let codec: AVVideoCodecType = switch settings.videoCodec { case "h264": .h264; case "prores": settings.videoProfile == "422hq" ? .proRes422HQ : .proRes422; default: .hevc }
            var compression: [String: Any] = [:]
            if settings.videoCodec != "prores" {
                compression[AVVideoAverageBitRateKey] = bitrate!
                compression[AVVideoExpectedSourceFrameRateKey] = fps
                compression[AVVideoMaxKeyFrameIntervalDurationKey] = 2
                compression[AVVideoProfileLevelKey] = settings.videoCodec == "h264" ? AVVideoProfileLevelH264HighAutoLevel : (deep ? kVTProfileLevel_HEVC_Main10_AutoLevel as String : kVTProfileLevel_HEVC_Main_AutoLevel as String)
            }
            var dictionary: [String: Any] = [AVVideoCodecKey: codec, AVVideoWidthKey: width, AVVideoHeightKey: height,
                AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: primary, AVVideoTransferFunctionKey: transfer, AVVideoYCbCrMatrixKey: matrix]]
            if !compression.isEmpty { dictionary[AVVideoCompressionPropertiesKey] = compression }
            dictionary[AVVideoEncoderSpecificationKey] = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: settings.hardware,
                                                           kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: settings.hardware]
            guard writer.canApply(outputSettings: dictionary, forMediaType: .video) else { throw ConversionError.message("This video encoder does not support the selected settings.") }
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: dictionary)
            adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: pixelType, kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height, kCVPixelBufferIOSurfacePropertiesKey as String: [:]])
            videoInput = input
        }
        guard let videoInput, writer.canAdd(videoInput) else { throw ConversionError.message("The selected codec cannot be stored in this container.") }
        writer.add(videoInput)
        var audioOutput: AVAssetReaderTrackOutput?
        var audioInput: AVAssetWriterInput?
        if settings.videoAudio != "none", let track = try await asset.loadTracks(withMediaType: .audio).first {
            let descriptions = try await track.load(.formatDescriptions)
            let asbd = descriptions.first.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee }
            let rate = asbd?.mSampleRate ?? 48000
            let channels = min(2, Int(asbd?.mChannelsPerFrame ?? 2))
            let out = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsNonInterleaved: false, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels])
            let audioID = settings.videoAudio == "alac" ? kAudioFormatAppleLossless : kAudioFormatMPEG4AAC
            var dictionary: [String: Any] = [AVFormatIDKey: audioID, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels]
            if audioID == kAudioFormatMPEG4AAC { dictionary[AVEncoderBitRateKey] = settings.audioKbps * 1000 }
            else { dictionary[AVEncoderBitDepthHintKey] = 16 }
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: dictionary)
            guard reader.canAdd(out), writer.canAdd(input) else { throw ConversionError.message("The selected audio codec cannot be used in this video container.") }
            reader.add(out); writer.add(input); audioOutput = out; audioInput = input
        }
        if settings.preserveMetadata { writer.metadata = (try? await asset.load(.commonMetadata)) ?? [] }
        guard writer.startWriting() else { throw writer.error ?? ConversionError.message("Could not start the video writer.") }
        writer.startSession(atSourceTime: .zero)
        guard reader.startReading() else { throw reader.error ?? ConversionError.message("Could not start the video reader.") }
        defer { if writer.status == .writing { writer.cancelWriting() }; reader.cancelReading() }
        let transform = try await track.load(.preferredTransform)
        let originalSize = try await track.load(.naturalSize)
        let transformedBounds = CGRect(origin: .zero, size: originalSize).applying(transform)
        let outputSpace: CGColorSpace = preserveHDR ? (CGColorSpace(name: sourceTransfer.contains("2084") ? CGColorSpace.itur_2100_PQ : CGColorSpace.itur_2100_HLG)!) : CGColorSpace(name: CGColorSpace.itur_709)!
        let start = Date()
        var currentVideo = videoOutput.copyNextSampleBuffer()
        var nextVideo = videoOutput.copyNextSampleBuffer()
        var nextAudio = audioOutput?.copyNextSampleBuffer()
        var frameIndex: Int64 = 0
        let frameCount = Int64(ceil(source.duration * fps))
        var videoDone = false; var audioDone = audioInput == nil
        var lastReport = Date.distantPast
        while !videoDone || !audioDone {
            try await control.checkpoint()
            guard writer.status == .writing else { throw writer.error ?? ConversionError.message("Video writing failed.") }
            var worked = false
            if !videoDone && videoInput.isReadyForMoreMediaData {
                let seconds = Double(frameIndex) / fps
                while let next = nextVideo, CMSampleBufferGetPresentationTimeStamp(next).seconds <= seconds {
                    currentVideo = next; nextVideo = videoOutput.copyNextSampleBuffer()
                }
                guard let sample = currentVideo, let sourceBuffer = CMSampleBufferGetImageBuffer(sample) else { throw reader.error ?? ConversionError.message("The video contains no decodable frames.") }
                let buffer: CVPixelBuffer
                if let pool = adaptor?.pixelBufferPool {
                    var allocated: CVPixelBuffer?; let status = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &allocated)
                    guard status == kCVReturnSuccess, let allocated else { throw ConversionError.message("Cannot allocate video pixel buffer.") }; buffer = allocated
                } else {
                    var allocated: CVPixelBuffer?
                    guard CVPixelBufferCreate(nil, width, height, pixelType, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &allocated) == kCVReturnSuccess, let allocated else { throw ConversionError.message("Cannot allocate AV1 pixel buffer.") }; buffer = allocated
                }
                var image = CIImage(cvPixelBuffer: sourceBuffer, options: source.hdr && !preserveHDR ? [.toneMapHDRtoSDR: true] : [:])
                image = image.transformed(by: transform).transformed(by: CGAffineTransform(translationX: -transformedBounds.minX, y: -transformedBounds.minY))
                image = image.transformed(by: CGAffineTransform(scaleX: Double(width) / max(1, image.extent.width), y: Double(height) / max(1, image.extent.height)))
                imageContext.render(image, to: buffer, bounds: CGRect(x: 0, y: 0, width: width, height: height), colorSpace: outputSpace)
                let time = CMTime(seconds: seconds, preferredTimescale: 600000)
                if let av1 {
                    try av1.send(buffer, index: frameIndex)
                    try await appendAV1Packets(av1, input: videoInput, writer: writer, control: control, finished: false)
                } else if adaptor?.append(buffer, withPresentationTime: time) != true { throw writer.error ?? ConversionError.message("Cannot encode video frame.") }
                frameIndex += 1; worked = true
                if frameIndex >= frameCount {
                    if let av1 { try av1.finish(); try await appendAV1Packets(av1, input: videoInput, writer: writer, control: control, finished: true) }
                    videoInput.markAsFinished(); videoDone = true
                }
            }
            if !audioDone, let audioInput, audioInput.isReadyForMoreMediaData {
                if let sample = nextAudio {
                    guard audioInput.append(sample) else { throw writer.error ?? ConversionError.message("Cannot encode audio track.") }
                    nextAudio = audioOutput?.copyNextSampleBuffer()
                } else { audioInput.markAsFinished(); audioDone = true }
                worked = true
            }
            if Date().timeIntervalSince(lastReport) > 0.15 {
                let fraction = min(0.96, Double(frameIndex) / Double(max(1, frameCount)) * 0.96)
                let elapsed = max(0.01, Date().timeIntervalSince(start)); lastReport = Date()
                await progress(.init(fraction: fraction, phase: settings.videoCodec == "av1" ? "Encoding AV1 · Software" : (settings.hardware ? "Encoding video · VideoToolbox hardware" : "Encoding video · Software"), unitsPerSecond: Double(frameIndex) / elapsed, remaining: fraction > 0.01 ? elapsed * (0.96 - fraction) / fraction : nil))
            }
            if !worked { try await Task.sleep(for: .milliseconds(3)) }
        }
        if reader.status == .failed { throw reader.error ?? ConversionError.message("Source decoding failed.") }
        writer.endSession(atSourceTime: CMTime(seconds: source.duration, preferredTimescale: 600000))
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? ConversionError.message("Video encoding did not complete.") }
        let result = AVURLAsset(url: output)
        guard let check = try await result.loadTracks(withMediaType: .video).first else { throw ConversionError.message("Output video track is missing.") }
        let size = try await check.load(.naturalSize)
        let duration = try await result.load(.duration).seconds
        guard Int(size.width) == width, Int(size.height) == height, abs(duration - source.duration) < max(0.2, 2 / fps) else { throw ConversionError.message("Output video dimensions or duration did not match the settings.") }
    }

    func appendAV1Packets(_ encoder: ConversionAV1Encoder, input: AVAssetWriterInput, writer: AVAssetWriter, control: ConversionControl, finished: Bool) async throws {
        while let sample = try encoder.receive(finished: finished) {
            while !input.isReadyForMoreMediaData {
                try await control.checkpoint()
                guard writer.status == .writing else { throw writer.error ?? ConversionError.message("AV1 writing failed.") }
                try await Task.sleep(for: .milliseconds(3))
            }
            guard input.append(sample) else { throw writer.error ?? ConversionError.message("Cannot write AV1 sample.") }
            if !finished { break }
        }
    }
}

nonisolated final class ConversionAV1Encoder {
    let handle: UnsafeMutableRawPointer
    let destroy: ExtraCodecs.Destroy
    let sendFrame: ExtraCodecs.AV1Send
    let getPacket: ExtraCodecs.AV1Receive
    let width: Int; let height: Int; let depth: Int; let fps: Double
    var format: CMVideoFormatDescription?
    var ended = false
    init(width: Int, height: Int, fps: Double, kbps: Int, depth: Int, primary: Int, transfer: Int, matrix: Int) throws {
        let create = try ExtraCodecs.shared.symbol("miroc_av1_create", as: ExtraCodecs.AV1Create.self)
        destroy = try ExtraCodecs.shared.symbol("miroc_av1_destroy", as: ExtraCodecs.Destroy.self)
        sendFrame = try ExtraCodecs.shared.symbol("miroc_av1_send", as: ExtraCodecs.AV1Send.self)
        getPacket = try ExtraCodecs.shared.symbol("miroc_av1_receive", as: ExtraCodecs.AV1Receive.self)
        guard let handle = create(Int32(width), Int32(height), Int32((fps * 1000).rounded()), 1000, Int32(kbps), Int32(depth), Int32(primary), Int32(transfer), Int32(matrix)) else { throw ConversionError.message("The AV1 encoder rejected these settings. AV1 requires dimensions of at least 64 × 64.") }
        self.handle = handle; self.width = width; self.height = height; self.fps = fps; self.depth = depth
    }
    deinit { destroy(handle) }
    func description(primary: String, transfer: String, matrix: String) throws -> CMVideoFormatDescription {
        let header = try ExtraCodecs.shared.symbol("miroc_av1_header", as: ExtraCodecs.AV1Header.self)
        var bytes = [UInt8](repeating: 0, count: 65536)
        let count = header(handle, &bytes, Int32(bytes.count))
        guard count > 0, count <= bytes.count else { throw ConversionError.message("Cannot retrieve AV1 sequence header.") }
        var config = Data([0x81, 0x13, depth == 10 ? 0x4c : 0x0c, 0])
        config.append(contentsOf: bytes.prefix(Int(count)))
        let ext: [String: Any] = [kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String: ["av1C": config],
                                 kCMFormatDescriptionExtension_ColorPrimaries as String: primary,
                                 kCMFormatDescriptionExtension_TransferFunction as String: transfer,
                                 kCMFormatDescriptionExtension_YCbCrMatrix as String: matrix,
                                 kCMFormatDescriptionExtension_Depth as String: 24]
        var description: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(allocator: nil, codecType: kCMVideoCodecType_AV1, width: Int32(width), height: Int32(height), extensions: ext as CFDictionary, formatDescriptionOut: &description)
        guard status == noErr, let description else { throw ConversionError.message("Cannot create AV1 format description.") }
        format = description; return description
    }
    func send(_ buffer: CVPixelBuffer, index: Int64) throws {
        CVPixelBufferLockBaseAddress(buffer, .readOnly); defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let sampleBytes = depth == 10 ? 2 : 1
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) / sampleBytes
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) / sampleBytes
        let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
        let chroma = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!.assumingMemoryBound(to: UInt8.self)
        var y = [UInt8](repeating: 0, count: width * height * sampleBytes)
        var u = [UInt8](repeating: 0, count: width * height / 4 * sampleBytes)
        var v = u
        if depth == 8 {
            for row in 0..<height { _ = y.withUnsafeMutableBytes { memcpy($0.baseAddress!.advanced(by: row * width), luma.advanced(by: row * yStride), width) } }
            for row in 0..<height / 2 { for col in 0..<width / 2 { u[row * width / 2 + col] = chroma[row * uvStride + col * 2]; v[row * width / 2 + col] = chroma[row * uvStride + col * 2 + 1] } }
        } else {
            y.withUnsafeMutableBytes { yb in u.withUnsafeMutableBytes { ub in v.withUnsafeMutableBytes { vb in
                let yy = yb.bindMemory(to: UInt16.self); let uu = ub.bindMemory(to: UInt16.self); let vv = vb.bindMemory(to: UInt16.self)
                let sourceY = UnsafeRawPointer(luma).assumingMemoryBound(to: UInt16.self), sourceUV = UnsafeRawPointer(chroma).assumingMemoryBound(to: UInt16.self)
                for row in 0..<height { for col in 0..<width { yy[row * width + col] = sourceY[row * yStride + col] >> 6 } }
                for row in 0..<height / 2 { for col in 0..<width / 2 { uu[row * width / 2 + col] = sourceUV[row * uvStride + col * 2] >> 6; vv[row * width / 2 + col] = sourceUV[row * uvStride + col * 2 + 1] >> 6 } }
            } } }
        }
        let status = y.withUnsafeMutableBufferPointer { yp in u.withUnsafeMutableBufferPointer { up in v.withUnsafeMutableBufferPointer { vp in sendFrame(handle, yp.baseAddress, up.baseAddress, vp.baseAddress, Int32(width), Int32(width / 2), index) } } }
        guard status == 0 else { throw ConversionError.message("AV1 frame encoding failed.") }
    }
    func finish() throws { guard sendFrame(handle, nil, nil, nil, 0, 0, 0) == 0 else { throw ConversionError.message("AV1 finalization failed.") } }
    func receive(finished: Bool) throws -> CMSampleBuffer? {
        if ended { return nil }
        var data: UnsafePointer<UInt8>?; var size: Int32 = 0; var pts: Int64 = 0; var key: Int32 = 0; var eos: Int32 = 0
        let status = getPacket(handle, &data, &size, &pts, &key, &eos, finished ? 1 : 0)
        guard status >= 0 else { throw ConversionError.message("Cannot retrieve AV1 packet.") }
        ended = eos != 0
        guard status > 0, let data, size > 0, let format else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: Int(size), blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: Int(size), flags: 0, blockBufferOut: &block) == noErr, let block else { throw ConversionError.message("Cannot allocate AV1 packet.") }
        CMBlockBufferReplaceDataBytes(with: data, blockBuffer: block, offsetIntoDestination: 0, dataLength: Int(size))
        var timing = CMSampleTimingInfo(duration: CMTime(seconds: 1 / fps, preferredTimescale: 600000), presentationTimeStamp: CMTime(seconds: Double(pts) / fps, preferredTimescale: 600000), decodeTimeStamp: .invalid)
        var sampleSize = Int(size); var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &sample) == noErr, let sample else { throw ConversionError.message("Cannot create AV1 sample.") }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary], let first = attachments.first { first[kCMSampleAttachmentKey_NotSync] = key == 0 }
        return sample
    }
}
