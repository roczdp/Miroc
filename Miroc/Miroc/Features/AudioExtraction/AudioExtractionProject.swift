import Foundation

nonisolated enum ExtractionFormat: String, Codable, CaseIterable, Identifiable, Sendable {
    case copy, aac, alac, mp3, wav
    var id: Self { self }
    var title: String {
        switch self {
        case .copy: "Stream Copy Demux"
        case .aac: "AAC (.m4a)"
        case .alac: "ALAC (.m4a)"
        case .mp3: "MP3 (.mp3)"
        case .wav: "WAV (.wav)"
        }
    }
}

nonisolated struct ExtractionTrack: Codable, Identifiable, Sendable {
    var id: Int32
    var number: Int
    var name: String
    var codec: String
    var sampleRate: Double
    var channels: Int
    var bitrate: Double
    var language: String
    var duration: Double
    var summary: String {
        [codec.uppercased(), "\((sampleRate / 1000).formatted()) kHz", "\(channels) ch",
         bitrate > 0 ? "\(Int(bitrate / 1000)) kbps" : "", language == "und" ? "" : language]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }
    var copyExtension: String { ["aac", "aach", "aacp", "alac"].contains(codec) ? "m4a" : "mov" }
}

nonisolated struct ExtractionSource: Codable, Sendable {
    var identity = UUID()
    var url: URL
    var bookmark: Data?
    var duration: Double
    var bytes: Int64
    var tracks: [ExtractionTrack]
    var resolvedURL: URL { EditFiles.resolve(url, bookmark: bookmark) }
}

extension ExtractionSource {
    private enum CodingKeys: String, CodingKey { case identity, url, bookmark, duration, bytes, tracks }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        identity = try values.decodeIfPresent(UUID.self, forKey: .identity) ?? UUID()
        url = try values.decode(URL.self, forKey: .url)
        bookmark = try values.decodeIfPresent(Data.self, forKey: .bookmark)
        duration = try values.decode(Double.self, forKey: .duration)
        bytes = try values.decode(Int64.self, forKey: .bytes)
        tracks = try values.decode([ExtractionTrack].self, forKey: .tracks)
    }
}

nonisolated struct ExtractionSettings: Codable, Equatable, Sendable {
    var start = 0.0
    var end = 0.0
    var format = ExtractionFormat.copy
    var bitrate = 256
    var sampleRate = 0.0
    var channels = 0
    var fadeIn = false
    var fadeOut = false
    var fadeInDuration = 1.5
    var fadeOutDuration = 2.0
    var fadeInCurve = 1.0
    var fadeOutCurve = 1.0
    var normalize = false
    var targetLUFS = -23.0
    var duration: Double { max(0, end - start) }
    var processesAudio: Bool { fadeIn || fadeOut || normalize }
    var effectiveFormat: ExtractionFormat { format == .copy && processesAudio ? .aac : format }
    func fileExtension(track: ExtractionTrack) -> String {
        switch effectiveFormat {
        case .copy: track.copyExtension
        case .aac, .alac: "m4a"
        case .mp3: "mp3"
        case .wav: "wav"
        }
    }
    func envelope(at time: Double) -> Float {
        var gain = 1.0
        if fadeIn { gain *= pow(min(1, max(0, time / max(0.001, fadeInDuration))), fadeInCurve) }
        if fadeOut { gain *= pow(min(1, max(0, (duration - time) / max(0.001, fadeOutDuration))), fadeOutCurve) }
        return Float(gain)
    }
}

nonisolated struct AudioExtractionProject: Codable, Identifiable, Sendable {
    var version = 1
    var id = UUID()
    var name: String
    var createdAt = Date()
    var modifiedAt = Date()
    var source: ExtractionSource?
    var selectedTrackIDs: Set<Int32> = []
    var previewTrackID: Int32?
    var settings = ExtractionSettings()
    var playhead = 0.0
    var zoom = 1.0
    var loops = false
    var volume = 0.8
    var outputDirectory: URL?
    var outputBookmark: Data?
    var outputName = ""
    var resultURLs: [URL] = []
    var resultBookmarks: [Data] = []
}

nonisolated struct AudioExtractionPaths: Sendable {
    var projects: URL
    var caches: URL
    static func application() throws -> Self {
        let fm = FileManager.default
        let bundle = Bundle.main.bundleIdentifier ?? "com.MyMirocDev.Miroc"
        return Self(projects: try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true).appendingPathComponent(bundle).appendingPathComponent("AudioExtractionProjects"),
                    caches: try fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true).appendingPathComponent(bundle).appendingPathComponent("AudioExtractionProjects"))
    }
    func directory(_ id: UUID) -> URL { projects.appendingPathComponent(id.uuidString) }
    func cache(_ id: UUID) -> URL { caches.appendingPathComponent(id.uuidString) }
}

nonisolated enum ExtractionError: LocalizedError {
    case message(String)
    var errorDescription: String? { switch self { case .message(let text): text } }
}

nonisolated enum ExtractionFiles {
    static func stem(_ name: String) -> String {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let extensions = ["m4a", "mp3", "wav", "mov", "aac", "alac"]
        return extensions.contains((value as NSString).pathExtension.lowercased()) ? (value as NSString).deletingPathExtension : value
    }
    static func validName(_ name: String) -> Bool {
        let value = stem(name)
        return !value.isEmpty && value != "." && value != ".." && !value.contains("/") && !value.contains(":") && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
    static func destinations(_ project: AudioExtractionProject, directory: URL) throws -> [URL] {
        guard validName(project.outputName), let source = project.source else { throw ExtractionError.message(String(localized: "Enter a valid output filename.")) }
        let tracks = source.tracks.filter { project.selectedTrackIDs.contains($0.id) }
        guard !tracks.isEmpty else { throw ExtractionError.message(String(localized: "Select at least one audio track.")) }
        return try tracks.map { track in
            let suffix = tracks.count > 1 ? "-track-\(track.number)" : ""
            let output = directory.appendingPathComponent(stem(project.outputName) + suffix + "." + project.settings.fileExtension(track: track))
            let input = source.resolvedURL
            let inputID = try? input.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier as? NSObject
            let outputID = try? output.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier as? NSObject
            guard input.resolvingSymlinksInPath().standardizedFileURL != output.resolvingSymlinksInPath().standardizedFileURL,
                  inputID == nil || inputID != outputID else { throw ExtractionError.message(String(localized: "Choose a different filename to protect the source file.")) }
            return output
        }
    }
    static func timecode(_ seconds: Double) -> String {
        let milliseconds = Int((max(0, seconds.isFinite ? seconds : 0) * 1000).rounded())
        return String(format: "%02d:%02d:%02d.%03d", milliseconds / 3_600_000, milliseconds / 60_000 % 60, milliseconds / 1000 % 60, milliseconds % 1000)
    }
}
