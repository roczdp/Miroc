import Foundation

nonisolated struct AudiobookSource: Codable, Identifiable, Sendable {
    var id = UUID()
    var url: URL
    var bookmark: Data?
    var title: String
    var duration: Double = 0
    var sampleRate: Double = 0
    var channels: Int = 0
    var size: Int64 = 0
    var issue: String?
    var isSilent = false
    var analyzed = false
    var fingerprint: String = ""
    var bitrate: Int?
    var trackNumber: Int?
    var codec: String?
    var isValid: Bool { issue == nil && duration > 0 }
}

nonisolated enum AudiobookSourceSort: String, Codable, CaseIterable, Sendable {
    case fileName, trackNumber, duration, size
    var title: String {
        switch self {
        case .fileName: "File name"
        case .trackNumber: "Track number"
        case .duration: "Duration"
        case .size: "Size"
        }
    }
}

nonisolated struct AudiobookChapter: Codable, Identifiable, Sendable, Equatable {
    var id = UUID()
    var title: String
    var start: Double
}

nonisolated struct AudiobookMarker: Codable, Identifiable, Sendable {
    var id = UUID()
    var title: String
    var time: Double
}

nonisolated enum AudiobookPreset: String, Codable, CaseIterable, Sendable {
    case compact, standard, drama
    var bitrate: Int { switch self { case .compact: 64000; case .standard: 96000; case .drama: 160000 } }
    var channels: Int { self == .drama ? 2 : 1 }
    var title: String { switch self { case .compact: "Voice · Mono 64 kbps"; case .standard: "Standard · Mono 96 kbps"; case .drama: "Drama · Stereo 160 kbps" } }
}

nonisolated struct AudiobookMetadata: Codable, Sendable, Equatable {
    var title = ""
    var author = ""
    var narrator = ""
    var year = ""
    var summary = ""
}

nonisolated struct AudiobookResult: Codable, Sendable {
    var url: URL
    var bookmark: Data?
    var size: Int64
    var duration: Double
    var chapterCount: Int
    var audioSignature: String
    var chapterSignature: String
}

nonisolated struct AudiobookProject: Codable, Identifiable, Sendable {
    var version = 1
    var id = UUID()
    var name: String
    var createdAt = Date()
    var modifiedAt = Date()
    var step = 1
    var sources: [AudiobookSource] = []
    var naturalSort = true
    var sourceSort: AudiobookSourceSort?
    var chapters: [AudiobookChapter] = []
    var markers: [AudiobookMarker] = []
    var metadata = AudiobookMetadata()
    var coverFile: String?
    var preset = AudiobookPreset.standard
    var normalize = false
    var metadataOnly = false
    var outputDirectory: URL?
    var outputBookmark: Data?
    var outputName = "Audiobook.m4b"
    var result: AudiobookResult?
    var duration: Double { sources.filter(\.isValid).reduce(0) { $0 + $1.duration } }
    var mixedFormats: Bool {
        let valid = sources.filter(\.isValid)
        return Set(valid.map(\.sampleRate)).count > 1 || Set(valid.map(\.channels)).count > 1
    }
    var audioSignature: String {
        sources.map { "\($0.id)|\($0.fingerprint)|\($0.duration)" }.joined(separator: ";")
            + "|\(preset.rawValue)|\(normalize)"
    }
    var chapterSignature: String { chapters.map { "\($0.start)|\($0.title)" }.joined(separator: ";") }
    var canUpdateMetadata: Bool {
        guard let result else { return false }
        return result.audioSignature == audioSignature && result.chapterSignature == chapterSignature
    }
}

nonisolated struct AudiobookPaths: Sendable {
    var projects: URL
    var caches: URL
    static func application() throws -> Self {
        let fm = FileManager.default
        let bundle = Bundle.main.bundleIdentifier ?? "com.MyMirocDev.Miroc"
        return Self(projects: try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent(bundle).appendingPathComponent("AudiobookProjects"),
            caches: try fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent(bundle).appendingPathComponent("AudiobookProjects"))
    }
    func directory(_ id: UUID) -> URL { projects.appendingPathComponent(id.uuidString) }
    func cache(_ id: UUID) -> URL { caches.appendingPathComponent(id.uuidString) }
}

nonisolated enum AudiobookError: LocalizedError {
    case message(String)
    var errorDescription: String? { switch self { case .message(let value): value } }
}

nonisolated enum AudiobookFiles {
    static func bookmark(_ url: URL, readOnly: Bool = true) throws -> Data {
        try url.bookmarkData(options: readOnly ? [.withSecurityScope, .securityScopeAllowOnlyReadAccess] : [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
    }
    static func resolve(_ url: URL, bookmark: Data?) -> URL {
        guard let bookmark else { return url }
        var stale = false
        return (try? URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)) ?? url
    }
    static func cleanTitle(_ value: String) -> String {
        let spaced = value.replacingOccurrences(of: "_", with: " ")
        let clean = spaced.replacingOccurrences(of: #"^\s*(?:\d+[\s.、_\-]+)+"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? spaced : clean
    }
}
