import Foundation

nonisolated struct SizeExportSettings: Codable, Equatable, Sendable {
    var targetMB = 50.0
    var safetyPercent = 5.0
    var twoPass = true
    var reduceFPS = true
    var downscale = true
    var convertHEVC = true
    var codec = "h264"
    var audioKbps = 128
}

nonisolated struct SizeExportProject: Codable, Identifiable, Sendable {
    var version = 1
    var id = UUID()
    var name: String
    var createdAt = Date()
    var modifiedAt = Date()
    var source: ConversionSource?
    var settings = SizeExportSettings()
    var outputDirectory: URL?
    var outputBookmark: Data?
    var outputName: String?
    var resultURL: URL?
    var resultBookmark: Data?
    var resultBytes: Int64?
}

nonisolated struct SizeExportPaths: Sendable {
    var projects: URL
    var caches: URL
    static func application() throws -> Self {
        let paths = try VideoEditPaths.application()
        return Self(projects: paths.projects.deletingLastPathComponent().appendingPathComponent("SizeExportProjects"),
                    caches: paths.caches.deletingLastPathComponent().appendingPathComponent("SizeExportProjects"))
    }
    func directory(_ id: UUID) -> URL { projects.appendingPathComponent(id.uuidString) }
    func cache(_ id: UUID) -> URL { caches.appendingPathComponent(id.uuidString) }
}

nonisolated struct SizeExportPlan: Sendable {
    let effectiveBytes: Double
    let videoBps: Int
    let audioBps: Int
    let width: Int
    let height: Int
    let fps: Double
    let codec: String
    let changes: [String]
    let feasible: Bool
    let qualityWarning: Bool
    var totalBps: Int { videoBps + audioBps }
    let expectedBytes: Double

    init(source: ConversionSource?, settings: SizeExportSettings) {
        let duration = max(0.001, source?.duration ?? 1)
        effectiveBytes = settings.targetMB * 1_000_000 * (1 - settings.safetyPercent / 100)
        audioBps = (source?.channels ?? 0) > 0 ? settings.audioKbps * 1000 : 0
        // Reserve container overhead in addition to the user-selected safety margin.
        let available = effectiveBytes * 0.99 * 8 / duration - Double(audioBps)
        videoBps = Int(min(2_000_000_000, max(0, available)))
        feasible = source != nil && available >= 32_000
        var w = source?.width ?? 1920, h = source?.height ?? 1080
        var rate = max(1, source?.fps ?? 30)
        var selectedCodec = settings.codec
        var applied: [String] = []
        func threshold() -> Double {
            1_500_000 * (Double(w) * Double(h) / (1920 * 1080)) * (rate / 30) * (selectedCodec == "hevc" ? 0.65 : 1)
        }
        if Double(videoBps) < threshold(), settings.reduceFPS, rate > 30 {
            rate = 30; applied.append("Frame rate reduced to 30 fps")
        }
        if settings.downscale {
            for edge in [1920, 1280] where Double(videoBps) < threshold() && max(w, h) > edge {
                let scale = Double(edge) / Double(max(w, h))
                w = max(2, Int(Double(w) * scale / 2) * 2)
                h = max(2, Int(Double(h) * scale / 2) * 2)
                applied.append(edge == 1920 ? "Resolution reduced to 1080p" : "Resolution reduced to 720p")
            }
        }
        if Double(videoBps) < threshold(), settings.convertHEVC, selectedCodec != "hevc" {
            selectedCodec = "hevc"; applied.append("Codec switched to HEVC / H.265")
        }
        qualityWarning = source != nil && Double(videoBps) < threshold()
        width = max(2, w / 2 * 2); height = max(2, h / 2 * 2); fps = rate
        codec = selectedCodec; changes = applied
        expectedBytes = Double(videoBps + audioBps) * duration / 8 / 0.99
    }
}

@MainActor
enum SizeExportPreferences {
    static let safetyKey = "sizeExport.safetyPercent"
    static let directoryKey = "sizeExport.directory"
    static let bookmarkKey = "sizeExport.directoryBookmark"
    static var safetyPercent: Double {
        guard UserDefaults.standard.object(forKey: safetyKey) != nil else { return 5 }
        return min(20, max(0, UserDefaults.standard.double(forKey: safetyKey)))
    }
    static var directory: URL? {
        UserDefaults.standard.url(forKey: directoryKey).map { EditFiles.resolve($0, bookmark: UserDefaults.standard.data(forKey: bookmarkKey)) }
    }
    static func setDirectory(_ url: URL) throws {
        let grant = url.startAccessingSecurityScopedResource()
        defer { if grant { url.stopAccessingSecurityScopedResource() } }
        let bookmark = try EditFiles.bookmark(url, readOnly: false)
        UserDefaults.standard.set(url, forKey: directoryKey)
        UserDefaults.standard.set(bookmark, forKey: bookmarkKey)
    }
}
