import Foundation

nonisolated struct GIFProject: Codable, Identifiable, Sendable {
    var version = 1
    var id = UUID()
    var name: String
    var createdAt = Date()
    var modifiedAt = Date()
    var sourceURL: URL?
    var sourceBookmark: Data?
    var state = GIFProjectState()
}

/// Only reproducible images live in Caches; all editing decisions live in this snapshot.
nonisolated struct GIFProjectState: Codable, Sendable {
    var metadata: VideoMetadata?
    var start = 0.0
    var end = 5.0
    var fps = 10.0
    var sampledClip: GIFClip?
    var frames: [GIFProjectFrame] = []
    var thumbnailCacheID = UUID()
    var selectedIDs: Set<Int> = []
    var appliedIDs: Set<Int> = []
    var playbackMode: GIFPlaybackMode = .fixed
    var appliedMode: GIFPlaybackMode = .fixed
    var crop = GIFCrop(x: 0, y: 0, width: 1, height: 1)
    var scale = 100.0
    var locksAspectRatio = false
    var step = 1
    var focusedIndex = 0
    var selectionInterval = 2
    var undoSelection: Set<Int>?
    var savedURL: URL?
    var preview: GIFResult?
}

nonisolated struct GIFProjectFrame: Codable, Sendable {
    let id: Int
    let requestedTime: Double
    let actualTime: Double
}

nonisolated struct GIFProjectPaths: Sendable {
    let projects: URL
    let caches: URL

    static func application() throws -> Self {
        let manager = FileManager.default
        let identifier = Bundle.main.bundleIdentifier ?? "com.MyMirocDev.Miroc"
        return Self(
            projects: try manager.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                      appropriateFor: nil, create: true)
                .appendingPathComponent(identifier).appendingPathComponent("Projects"),
            caches: try manager.url(for: .cachesDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true)
                .appendingPathComponent(identifier).appendingPathComponent("Projects"))
    }

    func directory(_ id: UUID) -> URL { projects.appendingPathComponent(id.uuidString) }
    func document(_ id: UUID) -> URL { directory(id).appendingPathComponent("project.json") }
    func cache(_ id: UUID) -> URL { caches.appendingPathComponent(id.uuidString) }
}
