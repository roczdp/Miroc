import CoreGraphics
import Darwin
import Foundation

nonisolated struct EditMedia: Codable, Sendable {
    var url: URL
    var bookmark: Data?
    var duration: Double
    var width = 0
    var height = 0
    var fps = 30.0
    var bitrate = 0.0
    var hasAudio = false
    var resolvedURL: URL { EditFiles.resolve(url, bookmark: bookmark) }
}

/// Coordinates are normalized, with the origin at the displayed video's top left.
nonisolated struct EditCrop: Codable, Equatable, Sendable {
    var x = 0.0
    var y = 0.0
    var width = 1.0
    var height = 1.0

    func pixels(width sourceWidth: Int, height sourceHeight: Int) -> CGRect {
        let w = max(2, Int((width * Double(sourceWidth)).rounded(.down)) / 2 * 2)
        let h = max(2, Int((height * Double(sourceHeight)).rounded(.down)) / 2 * 2)
        let left = min(max(0, Int((x * Double(sourceWidth)).rounded(.down)) / 2 * 2), sourceWidth - w)
        let top = min(max(0, Int((y * Double(sourceHeight)).rounded(.down)) / 2 * 2), sourceHeight - h)
        return CGRect(x: left, y: top, width: w, height: h)
    }

    static func fitted(ratio: Double, sourceWidth: Int, sourceHeight: Int) -> Self {
        let sourceRatio = Double(sourceWidth) / Double(max(1, sourceHeight))
        if sourceRatio > ratio {
            let width = ratio / sourceRatio
            return Self(x: (1 - width) / 2, width: width)
        }
        let height = sourceRatio / ratio
        return Self(y: (1 - height) / 2, height: height)
    }
}

nonisolated struct EditSubtitle: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var start: Double
    var end: Double
    var text: String
}

nonisolated struct VideoEditSettings: Codable, Equatable, Sendable {
    var start = 0.0
    var end = 0.0
    var speed = 1.0
    var preservePitch = true
    var gainDB = 0.0
    var muteOriginal = false
    var mixOriginal = false
    var crop = EditCrop()
    var aspect = "Original"
    var burnSubtitles = true
    var subtitleFont = "Helvetica Neue"
    var subtitleSize = 36.0
    var subtitleAlignment = "center"
    var sizeLimitMB = 80.0
    var duration: Double { max(0, end - start) / max(0.5, speed) }
}

nonisolated struct VideoEditProject: Codable, Identifiable, Sendable {
    var version = 1
    var id = UUID()
    var name: String
    var createdAt = Date()
    var modifiedAt = Date()
    var source: EditMedia?
    var audio: EditMedia?
    var subtitleName: String?
    // Store the imported text in the project so subtitle edits never modify the original.
    var srt = ""
    var settings = VideoEditSettings()
    var playhead = 0.0
    var canvasZoom = 1.0
    var timelineZoom = 1.0
    var resultURL: URL?
    var resultBookmark: Data?
    var outputURL: URL?
    var outputBookmark: Data?
    var outputName: String?
}

nonisolated struct VideoEditPaths: Sendable {
    var projects: URL
    var caches: URL
    static func application() throws -> Self {
        let fm = FileManager.default
        let identifier = Bundle.main.bundleIdentifier ?? "com.MyMirocDev.Miroc"
        return Self(projects: try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true).appendingPathComponent(identifier).appendingPathComponent("VideoEditProjects"),
                    caches: try fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true).appendingPathComponent(identifier).appendingPathComponent("VideoEditProjects"))
    }
    func directory(_ id: UUID) -> URL { projects.appendingPathComponent(id.uuidString) }
    func cache(_ id: UUID) -> URL { caches.appendingPathComponent(id.uuidString) }
}

nonisolated enum VideoEditError: LocalizedError {
    case message(String)
    case saveExportFailed(URL, String)
    var errorDescription: String? {
        switch self {
        case .message(let text): text
        case .saveExportFailed(_, let message): message
        }
    }
}

nonisolated enum EditFiles {
    // Save only through the selected file. Atomic replacement would need permission
    // for sibling paths, so keep the old bytes in the app cache for rollback instead.
    static func saveExport(_ result: URL, to destination: URL) throws {
        try Task.checkCancellation()
        let fm = FileManager.default
        let existed = fm.fileExists(atPath: destination.path)
        let recoveryDirectory = result.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Recovery-\(UUID())")
        let backup = recoveryDirectory.appendingPathComponent(destination.lastPathComponent)
        var keepBackup = false
        defer { if !keepBackup { try? fm.removeItem(at: recoveryDirectory) } }
        if existed {
            try fm.createDirectory(at: recoveryDirectory, withIntermediateDirectories: true)
            try fm.copyItem(at: destination, to: backup)
        }
        let output: FileHandle
        if existed { output = try FileHandle(forWritingTo: destination) }
        else {
            let descriptor = destination.withUnsafeFileSystemRepresentation { path in
                path.map { Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR) } ?? -1
            }
            guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        }
        defer { try? output.close() }
        do {
            try copyBytes(from: result, to: output, cancellable: true)
            try output.close()
        } catch {
            if existed {
                do {
                    try output.seek(toOffset: 0)
                    try copyBytes(from: backup, to: output, cancellable: false)
                } catch {
                    keepBackup = true
                    throw VideoEditError.message(String(localized: "Saving failed and the previous file could not be restored. Its backup is in the application cache:") + "\n" + backup.path)
                }
            } else { try? fm.removeItem(at: destination) }
            throw error
        }
    }
    private static func copyBytes(from source: URL, to output: FileHandle, cancellable: Bool) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        var count: UInt64 = 0
        while true {
            if cancellable { try Task.checkCancellation() }
            guard let data = try input.read(upToCount: 1_048_576), !data.isEmpty else { break }
            try output.write(contentsOf: data)
            count += UInt64(data.count)
        }
        if cancellable { try Task.checkCancellation() }
        try output.truncate(atOffset: count)
        try output.synchronize()
    }
    static func bookmark(_ url: URL, readOnly: Bool = true) throws -> Data {
        try url.bookmarkData(options: readOnly ? [.withSecurityScope, .securityScopeAllowOnlyReadAccess] : [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
    }
    static func resolve(_ url: URL, bookmark: Data?) -> URL {
        guard let bookmark else { return url }
        var stale = false
        return (try? URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)) ?? url
    }
    static func timecode(_ seconds: Double, fps: Double = 30) -> String {
        let value = seconds.isFinite ? max(0, seconds) : 0
        return String(format: "%02d:%02d:%02d.%02d", Int(value) / 3600, Int(value) / 60 % 60, Int(value) % 60, Int((value - floor(value)) * max(1, fps)))
    }
    static func parseSRT(_ text: String) throws -> [EditSubtitle] {
        let normalized = text.replacingOccurrences(of: "\u{FEFF}", with: "").replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        if normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return [] }
        let lines = normalized.components(separatedBy: "\n")
        var entries: [EditSubtitle] = []
        var index = 0
        func timestamp(_ text: String) throws -> Double {
            let parts = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".").components(separatedBy: ":")
            guard parts.count == 3, let h = Double(parts[0]), let m = Double(parts[1]), let s = Double(parts[2]),
                  h.isFinite, m.isFinite, s.isFinite, h >= 0, m >= 0, m < 60, s >= 0, s < 60 else {
                throw VideoEditError.message(String(localized: "Invalid SRT timecode. Use HH:MM:SS,mmm."))
            }
            return h * 3600 + m * 60 + s
        }
        while index < lines.count {
            if lines[index].trimmingCharacters(in: .whitespaces).isEmpty { index += 1; continue }
            if Int(lines[index].trimmingCharacters(in: .whitespaces)) != nil { index += 1 }
            guard index < lines.count else { throw VideoEditError.message(String(localized: "The SRT file contains an incomplete cue.")) }
            let range = lines[index].components(separatedBy: "-->")
            guard range.count == 2 else { throw VideoEditError.message(String(localized: "The SRT file contains an invalid cue.")) }
            let start = try timestamp(range[0]), end = try timestamp(range[1])
            guard end > start else { throw VideoEditError.message(String(localized: "Subtitle end times must follow start times.")) }
            index += 1
            var body: [String] = []
            while index < lines.count && !lines[index].trimmingCharacters(in: .whitespaces).isEmpty { body.append(lines[index]); index += 1 }
            guard !body.isEmpty else { throw VideoEditError.message(String(localized: "The SRT file contains an empty cue.")) }
            entries.append(EditSubtitle(start: start, end: end, text: body.joined(separator: "\n")))
        }
        return entries.sorted { $0.start < $1.start }
    }
    static func outputCues(_ cues: [EditSubtitle], settings: VideoEditSettings) -> [EditSubtitle] {
        cues.compactMap { cue in
            let start = max(cue.start, settings.start), end = min(cue.end, settings.end)
            guard end > start else { return nil }
            return EditSubtitle(start: (start - settings.start) / settings.speed, end: (end - settings.start) / settings.speed, text: cue.text)
        }
    }
}
