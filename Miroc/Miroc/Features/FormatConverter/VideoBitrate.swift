import Foundation

nonisolated enum VideoBitratePreset: String, Codable, CaseIterable, Sendable {
    case high, medium, low, source

    var title: String {
        switch self {
        case .high: "High"
        case .medium: "Medium"
        case .low: "Low"
        case .source: "Same as source"
        }
    }
}

/// Shared by the settings preview, size estimate and both video encoders.
nonisolated struct VideoConversionPlan: Sendable {
    let width: Int
    let height: Int
    let fps: Double
    let preset: VideoBitratePreset
    let bitrate: Int?

    init(source: ConversionSource, settings: ConversionSettings) {
        let scale = settings.maxDimension > 0
            ? min(1, Double(settings.maxDimension) / Double(max(1, max(source.width, source.height)))) : 1
        width = max(2, Int((Double(source.width) * scale / 2).rounded()) * 2)
        height = max(2, Int((Double(source.height) * scale / 2).rounded()) * 2)
        fps = settings.fps > 0 ? settings.fps : max(1, source.fps)
        preset = settings.bitratePreset == .source && source.bitrate <= 0 ? .medium : settings.bitratePreset
        if settings.videoCodec == "prores" {
            // ProRes bitrate is determined by its profile and frame dimensions/rate.
            bitrate = nil
        } else if preset == .source {
            // Track average, not the whole file's video + audio/container rate.
            bitrate = source.bitrate
        } else {
            // App quality policy: 1080p30 SDR H.264 at medium starts at 8 Mbps.
            // Sublinear scaling avoids starving smaller frames or overspending at high FPS.
            let pixels = Double(width) * Double(height) / (1920 * 1080)
            let frameRate = fps.isFinite ? min(240, max(1, fps)) : 30
            let codecFactor = settings.videoCodec == "h264" ? 1.0 : settings.videoCodec == "av1" ? 0.5 : 0.65
            let deep = settings.videoProfile == "main10" || (source.hdr && settings.hdrMode == "preserve")
            let base = max(250_000, 8_000_000 * pow(pixels, 0.85) * pow(frameRate / 30, 0.7) * codecFactor * (deep ? 1.2 : 1))
            let tier = preset == .high ? 1.6 : preset == .low ? 0.55 : 1.0
            // Stay within the bundled encoder's signed 32-bit bitrate interface.
            bitrate = Int(min(2_000_000_000, (base * tier / 1000).rounded() * 1000))
        }
    }
}
