import AVFoundation
import ImageIO
import SwiftUI

/// One wall-clock transport for candidate, crop, simulated-output and encoded-output playback.
struct GIFPlaybackView: View {
    let source: VideoSource
    let metadata: VideoMetadata
    let frames: [GIFFrame]
    let timeline: GIFTimeline
    var crop: Binding<GIFCrop>?
    var locksAspectRatio = false
    var outputSettings: GIFExportSettings?
    var encodedURL: URL?

    @State private var isPlaying = true
    @State private var anchor = Date()
    @State private var offset = 0.0
    @State private var isSeeking = false
    @State private var resumeAfterSeek = false

    private var frameIDs: [Int] { frames.map(\.id) }

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.01, paused: !isPlaying || frames.isEmpty)) { context in
            let position = position(at: context.date)
            let index = min(max(0, frames.count - 1), timeline.frameIndex(at: position))
            VStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10).fill(.black.opacity(0.92))
                    if frames.indices.contains(index) {
                        GIFPlaybackImage(source: source, metadata: metadata, frame: frames[index],
                                         outputSettings: outputSettings, encodedURL: encodedURL, encodedIndex: index)
                        .overlay {
                            if let crop, crop.wrappedValue.isValid(in: metadata) {
                                GIFCropOverlay(crop: crop, metadata: metadata, locksAspectRatio: locksAspectRatio,
                                               onEditing: { pause() })
                            }
                        }
                        .aspectRatio(aspectRatio, contentMode: .fit)
                        .padding(10)
                    } else {
                        Text("Select at least one frame to preview.").foregroundStyle(.white.opacity(0.7))
                    }
                }
                .frame(height: crop == nil ? 230 : 290)
                HStack(spacing: 12) {
                    Button {
                        if isPlaying { pause() }
                        else { anchor = Date(); isPlaying = true }
                    } label: { Image(systemName: isPlaying ? "pause.fill" : "play.fill") }
                        .accessibilityLabel(isPlaying ? Text("Pause") : Text("Play"))
                        .disabled(frames.isEmpty)
                    Slider(value: Binding(get: { position }, set: { offset = $0; anchor = Date() }),
                           in: 0...max(0.01, timeline.duration)) { editing in
                        if editing {
                            resumeAfterSeek = isPlaying
                            pause()
                            isSeeking = true
                        } else {
                            isSeeking = false
                            if resumeAfterSeek {
                                anchor = Date()
                                isPlaying = true
                            }
                        }
                    }
                    .accessibilityLabel(Text("Playback timeline"))
                    .disabled(frames.isEmpty)
                    Text(verbatim: String(format: "%.2f / %.2f s", position, timeline.duration))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Text("\(frames.count) frames · \(timeline.duration, specifier: "%.2f") s")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .onChange(of: frameIDs) { _, _ in reset() }
        .onChange(of: timeline) { _, _ in reset() }
        .onReceive(NotificationCenter.default.publisher(for: NSText.didBeginEditingNotification)) { _ in
            if crop != nil { pause() }
        }
        .onChange(of: crop?.wrappedValue) { _, _ in if isPlaying { pause() } }
        .onChange(of: encodedURL) { _, _ in reset() }
        .onDisappear { pause() }
    }

    private var aspectRatio: CGFloat {
        if let outputSettings {
            return CGFloat(max(1, outputSettings.width)) / CGFloat(max(1, outputSettings.height))
        }
        return CGFloat(metadata.width) / CGFloat(metadata.height)
    }

    private func position(at date: Date) -> Double {
        guard timeline.duration > 0 else { return 0 }
        let time = offset + (isPlaying && !isSeeking ? max(0, date.timeIntervalSince(anchor)) : 0)
        if !isPlaying { return min(time, timeline.duration) }
        return time.truncatingRemainder(dividingBy: timeline.duration)
    }

    private func pause() {
        offset = position(at: Date())
        isPlaying = false
        anchor = Date()
    }

    private func reset() {
        offset = 0
        anchor = Date()
        isPlaying = !frames.isEmpty
    }
}

private struct GIFPreviewRequest: Equatable {
    let sourceID: UUID
    let settings: GIFExportSettings?
    let time: Double
    let encodedURL: URL?
    let encodedIndex: Int
}

/// A bounded cache avoids retaining hundreds of full-resolution decoded frames.
private actor GIFPreviewLoader {
    static let shared = GIFPreviewLoader()
    private let cache = NSCache<NSString, CGImage>()

    init() { cache.totalCostLimit = 64 * 1024 * 1024 }

    func image(source: VideoSource, metadata: VideoMetadata, settings: GIFExportSettings?, time: Double, encodedURL: URL?, index: Int) async throws -> CGImage {
        try Task.checkCancellation()
        let key = "\(source.id)|\(encodedURL?.absoluteString ?? "source")|\(encodedURL == nil ? time : Double(index))|\(String(describing: settings))" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        let image: CGImage
        if let encodedURL {
            guard let gif = CGImageSourceCreateWithURL(encodedURL as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let decoded = CGImageSourceCreateThumbnailAtIndex(gif, index, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: 1000,
                    kCGImageSourceShouldCacheImmediately: true
                  ] as CFDictionary) else { throw VideoGIFError.encodingFailed }
            image = decoded
        } else {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: source.url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 1000, height: 1000)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            defer { generator.cancelAllCGImageGeneration() }
            let decoded = try await generator.image(at: CMTime(seconds: time, preferredTimescale: 60000)).image
            if let settings {
                // Apply the actual output resolution; cap large display-only images to 1000 px.
                let previewScale = min(settings.scale, 100000 / Double(max(settings.crop.width, settings.crop.height)))
                image = try VideoGIFService.render(decoded, metadata: metadata,
                    settings: GIFExportSettings(crop: settings.crop, scale: previewScale, mode: settings.mode))
            } else { image = decoded }
        }
        try Task.checkCancellation()
        cache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
        return image
    }
}

private struct GIFPlaybackImage: View {
    let source: VideoSource
    let metadata: VideoMetadata
    let frame: GIFFrame
    let outputSettings: GIFExportSettings?
    let encodedURL: URL?
    let encodedIndex: Int
    @State private var decoded: CGImage?
    @State private var decodedRequest: GIFPreviewRequest?

    private var request: GIFPreviewRequest {
        GIFPreviewRequest(sourceID: source.id, settings: outputSettings, time: frame.actualTime, encodedURL: encodedURL,
                          encodedIndex: encodedURL == nil ? 0 : encodedIndex)
    }

    var body: some View {
        GeometryReader { geometry in
            let hasDecoded = decodedRequest == request && decoded != nil
            let image = hasDecoded ? decoded! : frame.thumbnail
            let imageCrop = outputSettings?.crop ?? metadata.fullCrop
            let isRenderedOutput = hasDecoded && (encodedURL != nil || outputSettings != nil)
            if isRenderedOutput {
                Image(decorative: image, scale: 1).resizable().interpolation(.high)
                    .frame(width: geometry.size.width, height: geometry.size.height)
            } else {
                let factorX = geometry.size.width / CGFloat(max(1, imageCrop.width))
                let factorY = geometry.size.height / CGFloat(max(1, imageCrop.height))
                Image(decorative: image, scale: 1).resizable().interpolation(.high)
                    .frame(width: CGFloat(metadata.width) * factorX, height: CGFloat(metadata.height) * factorY)
                    .offset(x: -CGFloat(imageCrop.x) * factorX, y: -CGFloat(imageCrop.y) * factorY)
            }
        }
        .clipped()
        .task(id: request) {
            let current = request
            do {
                let image = try await GIFPreviewLoader.shared.image(source: source, metadata: metadata, settings: outputSettings, time: frame.actualTime,
                                                                   encodedURL: encodedURL, index: encodedIndex)
                try Task.checkCancellation()
                decoded = image
                decodedRequest = current
            } catch { /* The matching extracted thumbnail remains visible during decoding. */ }
        }
    }
}

struct GIFCropOverlay: View {
    @Binding var crop: GIFCrop
    let metadata: VideoMetadata
    let locksAspectRatio: Bool
    let onEditing: () -> Void
    @State private var originalCrop: GIFCrop?

    var body: some View {
        GeometryReader { geometry in
            let sx = geometry.size.width / CGFloat(metadata.width)
            let sy = geometry.size.height / CGFloat(metadata.height)
            let rect = CGRect(x: CGFloat(crop.x) * sx, y: CGFloat(crop.y) * sy,
                              width: CGFloat(crop.width) * sx, height: CGFloat(crop.height) * sy)
            ZStack(alignment: .topLeading) {
                Path { path in
                    path.addRect(CGRect(origin: .zero, size: geometry.size))
                    path.addRect(rect)
                }
                .fill(.black.opacity(0.55), style: FillStyle(eoFill: true))
                .allowsHitTesting(false)
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .frame(width: max(1, rect.width), height: max(1, rect.height))
                    .overlay { Rectangle().stroke(.white, lineWidth: 1.5) }
                    .position(x: rect.midX, y: rect.midY)
                    .gesture(drag(edgeX: 0, edgeY: 0, sx: sx, sy: sy))
                ForEach(0..<8, id: \.self) { index in
                    let edge = edges[index]
                    let point = CGPoint(x: edge.0 < 0 ? rect.minX : (edge.0 > 0 ? rect.maxX : rect.midX),
                                        y: edge.1 < 0 ? rect.minY : (edge.1 > 0 ? rect.maxY : rect.midY))
                    RoundedRectangle(cornerRadius: 2).fill(.white)
                        .frame(width: edge.0 == 0 ? 20 : 10, height: edge.1 == 0 ? 20 : 10)
                        .overlay { RoundedRectangle(cornerRadius: 2).stroke(.black.opacity(0.5)) }
                        .frame(width: 24, height: 24).contentShape(Rectangle())
                        .position(point)
                        .gesture(drag(edgeX: edge.0, edgeY: edge.1, sx: sx, sy: sy))
                        .accessibilityLabel(Text("Resize crop handle \(index + 1)"))
                }
            }
        }
    }

    private var edges: [(Int, Int)] { [(-1,-1), (0,-1), (1,-1), (1,0), (1,1), (0,1), (-1,1), (-1,0)] }

    private func drag(edgeX: Int, edgeY: Int, sx: CGFloat, sy: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if originalCrop == nil { originalCrop = crop; onEditing() }
                guard let original = originalCrop else { return }
                let dx = Int((value.translation.width / max(0.0001, sx)).rounded())
                let dy = Int((value.translation.height / max(0.0001, sy)).rounded())
                if edgeX == 0 && edgeY == 0 {
                    crop = GIFCrop(x: max(0, min(metadata.width - original.width, original.x + dx)),
                                   y: max(0, min(metadata.height - original.height, original.y + dy)),
                                   width: original.width, height: original.height)
                    return
                }
                var left = original.x
                var top = original.y
                var right = original.x + original.width
                var bottom = original.y + original.height
                if edgeX < 0 { left = max(0, min(right - 1, left + dx)) }
                if edgeX > 0 { right = min(metadata.width, max(left + 1, right + dx)) }
                if edgeY < 0 { top = max(0, min(bottom - 1, top + dy)) }
                if edgeY > 0 { bottom = min(metadata.height, max(top + 1, bottom + dy)) }
                if locksAspectRatio {
                    let ratio = Double(original.width) / Double(original.height)
                    var width = Double(right - left)
                    var height = Double(bottom - top)
                    if edgeX == 0 { width = height * ratio }
                    else if edgeY == 0 { height = width / ratio }
                    else if abs(Double(dx) / Double(original.width)) >= abs(Double(dy) / Double(original.height)) {
                        height = width / ratio
                    } else { width = height * ratio }
                    let anchorX = edgeX < 0 ? Double(original.x + original.width) : (edgeX > 0 ? Double(original.x) : Double(original.x) + Double(original.width) / 2)
                    let anchorY = edgeY < 0 ? Double(original.y + original.height) : (edgeY > 0 ? Double(original.y) : Double(original.y) + Double(original.height) / 2)
                    let maxWidth = edgeX < 0 ? anchorX : (edgeX > 0 ? Double(metadata.width) - anchorX : 2 * min(anchorX, Double(metadata.width) - anchorX))
                    let maxHeight = edgeY < 0 ? anchorY : (edgeY > 0 ? Double(metadata.height) - anchorY : 2 * min(anchorY, Double(metadata.height) - anchorY))
                    let factor = min(1, maxWidth / max(1, width), maxHeight / max(1, height))
                    let w = max(1, Int((width * factor).rounded(.down)))
                    let h = max(1, Int((height * factor).rounded(.down)))
                    left = edgeX < 0 ? Int(anchorX) - w : (edgeX > 0 ? Int(anchorX) : Int((anchorX - Double(w) / 2).rounded()))
                    top = edgeY < 0 ? Int(anchorY) - h : (edgeY > 0 ? Int(anchorY) : Int((anchorY - Double(h) / 2).rounded()))
                    right = left + w
                    bottom = top + h
                }
                crop = GIFCrop(x: left, y: top, width: right - left, height: bottom - top)
            }
            .onEnded { _ in originalCrop = nil }
    }
}
