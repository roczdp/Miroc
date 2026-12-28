import AVFoundation
import CoreImage
import ImageIO
import UniformTypeIdentifiers

nonisolated struct ConversionImagePreview: @unchecked Sendable {
    let before: CGImage
    let after: CGImage
    let encodedBytes: Int
}
nonisolated struct ConversionProgress: Sendable {
    var fraction: Double
    var phase: String
    var unitsPerSecond = 0.0
    var remaining: Double?
}
nonisolated struct ConversionResult: Sendable {
    var url: URL
    var bytes: Int64
}

actor ConversionService {
    let imageContext = CIContext(options: [.cacheIntermediates: false])
    typealias Progress = @Sendable (ConversionProgress) async -> Void

    func validateImageSettings(_ settings: ConversionSettings) throws {
        guard settings.quality.isFinite, (0...1).contains(settings.quality), ["p3", "srgb"].contains(settings.colorSpace), ["jpeg", "png", "tiff", "heic", "avif", "webp"].contains(settings.imageFormat) else { throw ConversionError.message("Invalid image conversion settings.") }
    }
    func inspect(_ url: URL, kind: ConversionKind) async throws -> ConversionSource {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        try Task.checkCancellation()
        guard url.isFileURL else { throw ConversionError.message("Choose a local media file.") }
        var source = ConversionSource(url: url)
        source.bytes = Int64((try url.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0)
        source.bookmark = try ConversionFiles.bookmark(url)
        switch kind {
        case .image:
            guard let input = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(input, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0 else {
                throw ConversionError.message("This image cannot be decoded on this Mac.")
            }
            let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
            source.width = [5, 6, 7, 8].contains(orientation) ? height : width; source.height = [5, 6, 7, 8].contains(orientation) ? width : height
            source.bitDepth = properties[kCGImagePropertyDepth] as? Int ?? 8
            source.codec = url.pathExtension.uppercased()
            source.raw = UTType(filenameExtension: url.pathExtension)?.conforms(to: .rawImage) == true
            source.color = properties[kCGImagePropertyProfileName] as? String ?? ""
            let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
            let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
            var detail: [String] = []
            for key in [kCGImagePropertyTIFFMake, kCGImagePropertyTIFFModel] { if let text = tiff[key] as? String { detail.append(text) } }
            if let lens = exif[kCGImagePropertyExifLensModel] as? String { detail.append(lens) }
            if let mm = exif[kCGImagePropertyExifFocalLength] as? Double { detail.append("\(mm.formatted()) mm") }
            if let f = exif[kCGImagePropertyExifFNumber] as? Double { detail.append("ƒ/\(f.formatted())") }
            if let seconds = exif[kCGImagePropertyExifExposureTime] as? Double, seconds > 0 { detail.append(seconds < 1 ? "1/\(Int((1 / seconds).rounded())) s" : "\(seconds.formatted()) s") }
            if let iso = exif[kCGImagePropertyExifISOSpeedRatings] as? [Int], let first = iso.first { detail.append("ISO \(first)") }
            source.details = detail.joined(separator: " · ")
            _ = try decodedImage(url, raw: source.raw, maximum: 512)
        case .audio:
            let file = try AVAudioFile(forReading: url)
            source.sampleRate = file.fileFormat.sampleRate; source.channels = Int(file.fileFormat.channelCount)
            source.bitDepth = Int(file.fileFormat.streamDescription.pointee.mBitsPerChannel)
            source.duration = Double(file.length) / source.sampleRate
            source.codec = ConversionFiles.fourCC(file.fileFormat.streamDescription.pointee.mFormatID)
            guard source.duration.isFinite, source.duration > 0 else { throw ConversionError.message("The audio file is empty.") }
            source.bitrate = Int(Double(source.bytes) * 8 / source.duration)
        case .video:
            let asset = AVURLAsset(url: url)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw ConversionError.message("The file has no readable video track.") }
            let size = try await track.load(.naturalSize)
            let transform = try await track.load(.preferredTransform)
            let bounds = CGRect(origin: .zero, size: size).applying(transform)
            source.width = Int(abs(bounds.width).rounded()); source.height = Int(abs(bounds.height).rounded())
            source.fps = Double(try await track.load(.nominalFrameRate))
            source.duration = try await asset.load(.duration).seconds
            guard source.duration.isFinite, source.duration > 0, source.width > 0, source.height > 0 else { throw ConversionError.message("The video has invalid dimensions or duration.") }
            source.bitrate = Int(try await track.load(.estimatedDataRate))
            if let description = try await track.load(.formatDescriptions).first {
                source.codec = ConversionFiles.fourCC(CMFormatDescriptionGetMediaSubType(description))
                let extensions = (CMFormatDescriptionGetExtensions(description) as NSDictionary?) ?? [:]
                let primary = extensions[kCMFormatDescriptionExtension_ColorPrimaries] as? String ?? ""
                let transfer = extensions[kCMFormatDescriptionExtension_TransferFunction] as? String ?? ""
                source.hdr = transfer.contains("2084") || transfer.contains("HLG")
                source.color = [primary, source.hdr ? "HDR \(transfer)" : ""].filter { !$0.isEmpty }.joined(separator: " · ")
            }
            if let audio = try await asset.loadTracks(withMediaType: .audio).first,
               let desc = try await audio.load(.formatDescriptions).first,
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc) {
                source.sampleRate = asbd.pointee.mSampleRate; source.channels = Int(asbd.pointee.mChannelsPerFrame)
            }
        }
        try Task.checkCancellation()
        return source
    }

    func imagePreview(_ source: ConversionSource, settings: ConversionSettings) throws -> ConversionImagePreview {
        let url = source.resolvedURL
        let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
        let before = try decodedImage(url, raw: source.raw, maximum: 1600)
        let encoded = try encodedImage(before, sourceURL: url, settings: settings)
        guard let imageSource = CGImageSourceCreateWithData(encoded as CFData, nil),
              let after = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) else { throw ConversionError.message("The export preview could not be decoded.") }
        return ConversionImagePreview(before: before, after: after, encodedBytes: encoded.count)
    }

    func decodedImage(_ url: URL, raw: Bool, maximum: Int?) throws -> CGImage {
        try Task.checkCancellation()
        if raw {
            guard let filter = CIRAWFilter(imageURL: url), let original = filter.outputImage else { throw ConversionError.message("This camera RAW is not supported on this Mac.") }
            var image = original
            if let maximum, max(image.extent.width, image.extent.height) > Double(maximum) {
                let scale = Double(maximum) / max(image.extent.width, image.extent.height)
                image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            }
            guard let output = imageContext.createCGImage(image, from: image.extent, format: .RGBAh, colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)) else { throw ConversionError.message("The RAW image could not be rendered.") }
            return output
        }
        guard let input = CGImageSourceCreateWithURL(url as CFURL, nil) else { throw ConversionError.message("Cannot open image.") }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                      kCGImageSourceThumbnailMaxPixelSize: maximum ?? Int.max, kCGImageSourceShouldCacheImmediately: true]
        guard let image = CGImageSourceCreateThumbnailAtIndex(input, 0, options as CFDictionary) else { throw ConversionError.message("Cannot decode image.") }
        return image
    }

    func encodedImage(_ image: CGImage, sourceURL: URL, settings: ConversionSettings) throws -> Data {
        try validateImageSettings(settings)
        let colorSpace = CGColorSpace(name: settings.colorSpace == "p3" ? CGColorSpace.displayP3 : CGColorSpace.sRGB)!
        let ci = CIImage(cgImage: image)
        guard let converted = imageContext.createCGImage(ci, from: ci.extent, format: .RGBA8, colorSpace: colorSpace) else { throw ConversionError.message("Color conversion failed.") }
        var properties: [CFString: Any] = [:]
        if settings.preserveMetadata, let input = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
           let original = CGImageSourceCopyPropertiesAtIndex(input, 0, nil) as? [CFString: Any] {
            for key in [kCGImagePropertyExifDictionary, kCGImagePropertyGPSDictionary, kCGImagePropertyTIFFDictionary, kCGImagePropertyIPTCDictionary] { properties[key] = original[key] }
        }
        // Pixels are already oriented and converted. Never retain the original orientation/profile thumbnail.
        properties[kCGImagePropertyOrientation] = 1
        properties[kCGImagePropertyPixelWidth] = converted.width; properties[kCGImagePropertyPixelHeight] = converted.height
        if var tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] { tiff[kCGImagePropertyTIFFOrientation] = 1; properties[kCGImagePropertyTIFFDictionary] = tiff }
        if var exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            exif[kCGImagePropertyExifPixelXDimension] = converted.width; exif[kCGImagePropertyExifPixelYDimension] = converted.height
            exif[kCGImagePropertyExifColorSpace] = settings.colorSpace == "srgb" ? 1 : 65535
            properties[kCGImagePropertyExifDictionary] = exif
        }
        properties[kCGImageDestinationLossyCompressionQuality] = settings.quality
        if settings.imageFormat == "webp" { return try encodeWebP(converted, properties: properties, settings: settings) }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, ConversionCapabilities.imageUTI(settings.imageFormat) as CFString, 1, nil) else { throw ConversionError.message("This image encoder is unavailable.") }
        let outputImage: CGImage
        if settings.embedProfile { outputImage = converted }
        else {
            guard let untagged = converted.copy(colorSpace: CGColorSpaceCreateDeviceRGB()) else { throw ConversionError.message("Cannot remove color profile.") }
            outputImage = untagged
        }
        CGImageDestinationAddImage(destination, outputImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ConversionError.message("Image encoding failed.") }
        return data as Data
    }

    func encodeWebP(_ image: CGImage, properties: [CFString: Any], settings: ConversionSettings) throws -> Data {
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let ok = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height)); return true
        }
        guard ok else { throw ConversionError.message("Cannot prepare WebP pixels.") }
        // libwebp accepts straight-alpha RGBA.
        for i in stride(from: 0, to: pixels.count, by: 4) where pixels[i + 3] > 0 && pixels[i + 3] < 255 {
            let alpha = Int(pixels[i + 3]); for c in 0..<3 { pixels[i + c] = UInt8(min(255, Int(pixels[i + c]) * 255 / alpha)) }
        }
        let encode = try ExtraCodecs.shared.symbol("miroc_webp_encode", as: ExtraCodecs.WebPEncode.self)
        let free = try ExtraCodecs.shared.symbol("miroc_webp_free", as: ExtraCodecs.Free.self)
        var pointer: UnsafeMutablePointer<UInt8>?
        let size = pixels.withUnsafeBufferPointer { encode($0.baseAddress!, Int32(width), Int32(height), Int32(width * 4), Float(settings.quality * 100), &pointer) }
        guard let pointer, size > 0 else { throw ConversionError.message("WebP encoding failed.") }
        defer { free(pointer) }
        var chunks: [(String, Data)] = []
        if settings.embedProfile, let icc = colorSpace.copyICCData() { chunks.append(("ICCP", icc as Data)) }
        if settings.preserveMetadata {
            let metadata = NSMutableData()
            if let dest = CGImageDestinationCreateWithData(metadata, "public.tiff" as CFString, 1, nil) {
                let tinyContext = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                CGImageDestinationAddImage(dest, tinyContext.makeImage()!, properties as CFDictionary)
                if CGImageDestinationFinalize(dest) { chunks.append(("EXIF", metadata as Data)) }
            }
        }
        return try ConversionContainers.webP(Data(bytes: pointer, count: size), metadata: chunks, width: width, height: height)
    }

    func export(_ workspace: ConversionWorkspace, kind: ConversionKind, replace: Bool, control: ConversionControl, progress: @escaping Progress) async throws -> ConversionResult {
        guard let source = workspace.source else { throw ConversionError.message("Import a source file first.") }
        let input = source.resolvedURL
        let sourceAccess = input.startAccessingSecurityScopedResource()
        defer { if sourceAccess { input.stopAccessingSecurityScopedResource() } }
        guard let directory = workspace.outputDirectory else { throw ConversionError.message("Choose an output folder.") }
        let folder = ConversionFiles.resolve(directory, bookmark: workspace.outputBookmark)
        let outputAccess = folder.startAccessingSecurityScopedResource()
        defer { if outputAccess { folder.stopAccessingSecurityScopedResource() } }
        let destination = try ConversionFiles.destination(workspace: workspace, kind: kind)
        let staging = folder.appendingPathComponent(".Miroc-\(UUID()).\(workspace.fileExtension(for: kind))")
        defer { try? FileManager.default.removeItem(at: staging) }
        try await control.checkpoint()
        switch kind {
        case .image:
            await progress(.init(fraction: 0.05, phase: "Rendering image…"))
            let image = try decodedImage(input, raw: source.raw, maximum: nil)
            try Task.checkCancellation()
            await progress(.init(fraction: 0.45, phase: "Encoding image…"))
            let data = try encodedImage(image, sourceURL: input, settings: workspace.settings)
            try Task.checkCancellation()
            try data.write(to: staging)
            guard let check = CGImageSourceCreateWithURL(staging as CFURL, nil), CGImageSourceGetCount(check) > 0 else { throw ConversionError.message("The output image could not be verified.") }
        case .audio: try await exportAudio(input, to: staging, source: source, settings: workspace.settings, control: control, progress: progress)
        case .video: try await exportVideo(input, to: staging, source: source, settings: workspace.settings, control: control, progress: progress)
        }
        try Task.checkCancellation()
        await progress(.init(fraction: 0.99, phase: "Finishing…"))
        try ConversionFiles.commit(staging, to: destination, replace: replace)
        return ConversionResult(url: destination, bytes: Int64((try destination.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0))
    }
}
