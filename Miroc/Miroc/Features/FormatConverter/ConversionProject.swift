import Foundation
import AVFoundation
import ImageIO
import VideoToolbox

nonisolated enum ConversionKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case video, audio, image
    var id: Self { self }
    var title: String { switch self { case .video: "Video"; case .audio: "Audio"; case .image: "Image" } }
    var symbol: String { switch self { case .video: "film"; case .audio: "waveform"; case .image: "photo" } }
    var converterTitle: String { switch self { case .video: "Video Format Converter"; case .audio: "Audio Format Converter"; case .image: "Image Format Converter" } }
    var projectsTitle: String { switch self { case .video: "Video conversion projects"; case .audio: "Audio conversion projects"; case .image: "Image conversion projects" } }
    var emptyTitle: String { switch self { case .video: "No video conversion projects yet"; case .audio: "No audio conversion projects yet"; case .image: "No image conversion projects yet" } }
    var emptyDescription: String { switch self { case .video: "Create a project to convert a video."; case .audio: "Create a project to convert an audio file."; case .image: "Create a project to convert a photo or RAW image." } }
    var untitledProject: String { switch self { case .video: "Untitled video conversion project"; case .audio: "Untitled audio conversion project"; case .image: "Untitled image conversion project" } }
    var newProjectTitle: String { switch self { case .video: "New video conversion project"; case .audio: "New audio conversion project"; case .image: "New image conversion project" } }
    var windowID: String { "\(rawValue)-conversion-project" }
}

nonisolated struct ConversionSource: Codable, Sendable {
    var url: URL
    var bookmark: Data?
    var duration = 0.0
    var width = 0
    var height = 0
    var fps = 0.0
    var sampleRate = 0.0
    var channels = 0
    var bitDepth = 0
    var bitrate = 0
    var bytes: Int64 = 0
    var codec = ""
    var color = ""
    var hdr = false
    var raw = false
    var details = ""
    var resolvedURL: URL { ConversionFiles.resolve(url, bookmark: bookmark) }
    var codecDisplayName: String {
        // Keep the original identifier in project data and show its readable family/profile.
        let name: String
        switch codec {
        case "avc1", "avc2", "avc3", "avc4": name = "H.264"
        case "hvc1", "hev1": name = "HEVC / H.265"
        case "muxa": name = "HEVC / H.265 Alpha"
        case "av01": name = "AV1"
        case "vp08": name = "VP8"
        case "vp09": name = "VP9"
        case "mp4v": name = "MPEG-4 Part 2"
        case "mp2v": name = "MPEG-2 Video"
        case "mp1v": name = "MPEG-1 Video"
        case "jpeg", "dmb1": name = "Motion JPEG"
        case "apco": name = "Apple ProRes 422 Proxy"
        case "apcs": name = "Apple ProRes 422 LT"
        case "apcn": name = "Apple ProRes 422"
        case "apch": name = "Apple ProRes 422 HQ"
        case "ap4h": name = "Apple ProRes 4444"
        case "ap4x": name = "Apple ProRes 4444 XQ"
        case "aprn": name = "Apple ProRes RAW"
        case "aprh": name = "Apple ProRes RAW HQ"
        case "aac": name = "AAC"
        case "aach": name = "HE-AAC"
        case "aacp": name = "HE-AAC v2"
        case "alac": name = "Apple Lossless / ALAC"
        case "lpcm": name = "Linear PCM"
        case ".mp3": name = "MP3"
        case ".mp2": name = "MPEG Layer II"
        case ".mp1": name = "MPEG Layer I"
        case "flac": name = "FLAC"
        case "opus": name = "Opus"
        case "ac-3": name = "Dolby Digital / AC-3"
        case "ec-3": name = "Dolby Digital Plus / E-AC-3"
        default: return codec
        }
        return "\(name) (\(codec))"
    }
    var summary: String {
        var values = [codecDisplayName]
        if width > 0 { values.append("\(width) × \(height)") }
        if fps > 0 { values.append("\(fps.formatted(.number.precision(.fractionLength(0...3)))) fps") }
        if sampleRate > 0 { values.append("\((sampleRate / 1000).formatted()) kHz") }
        if bitDepth > 0 { values.append("\(bitDepth)-bit") }
        if channels > 0 { values.append("\(channels) ch") }
        if bitrate > 0 { values.append("\(bitrate / 1000) kbps") }
        if !color.isEmpty { values.append(color) }
        values.append(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
        return values.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
nonisolated struct ConversionSettings: Codable, Equatable, Sendable {
    var videoContainer = "mp4"
    var videoCodec = "hevc"
    var videoProfile = "main"
    var maxDimension = 0
    var fps = 0.0
    var bitratePreset = VideoBitratePreset.medium
    var hardware = true
    var hdrMode = "preserve"
    var videoAudio = "aac"
    var audioFormat = "flac"
    var sampleRate = 0.0
    var bitDepth = 24
    var audioKbps = 256
    var channels = 0
    var compression = 5
    var normalize = false
    var preserveMetadata = true
    var imageFormat = "heic"
    var colorSpace = "p3"
    var quality = 0.92
    var embedProfile = true
}
nonisolated struct ConversionWorkspace: Codable, Sendable {
    var source: ConversionSource?
    var settings = ConversionSettings()
    var outputDirectory: URL?
    var outputBookmark: Data?
    var outputName = ""
    var resultURL: URL?
    var resultBookmark: Data?
    var resultBytes: Int64?
    func fileExtension(for kind: ConversionKind) -> String {
        switch kind {
        case .video: settings.videoCodec == "prores" ? "mov" : settings.videoContainer
        case .audio:
            switch settings.audioFormat { case "aac", "alac": "m4a"; case "aiff": "aiff"; default: settings.audioFormat }
        case .image: settings.imageFormat == "jpeg" ? "jpg" : settings.imageFormat
        }
    }
}
nonisolated struct ConversionProject: Codable, Identifiable, Sendable {
    var version = 2
    var id = UUID()
    var name: String
    let kind: ConversionKind
    var createdAt = Date()
    var modifiedAt = Date()
    var workspace = ConversionWorkspace()
}
nonisolated struct ConversionPaths: Sendable {
    var projects: URL
    var caches: URL
    static func application() throws -> Self {
        let fm = FileManager.default
        let bundle = Bundle.main.bundleIdentifier ?? "com.MyMirocDev.Miroc"
        return Self(projects: try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true).appendingPathComponent(bundle).appendingPathComponent("ConversionProjectsV2"),
                    caches: try fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true).appendingPathComponent(bundle).appendingPathComponent("ConversionProjectsV2"))
    }
    func directory(_ id: UUID) -> URL { projects.appendingPathComponent(id.uuidString) }
    func cache(_ id: UUID) -> URL { caches.appendingPathComponent(id.uuidString) }
}
nonisolated enum ConversionError: LocalizedError {
    case message(String)
    var errorDescription: String? { switch self { case .message(let value): value } }
}
nonisolated enum ConversionFiles {
    static func bookmark(_ url: URL, readOnly: Bool = true) throws -> Data {
        try url.bookmarkData(options: readOnly ? [.withSecurityScope, .securityScopeAllowOnlyReadAccess] : [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
    }
    static func resolve(_ url: URL, bookmark: Data?) -> URL {
        guard let bookmark else { return url }
        var stale = false
        return (try? URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)) ?? url
    }
    static func fourCC(_ value: UInt32) -> String {
        String(bytes: [UInt8((value >> 24) & 255), UInt8((value >> 16) & 255), UInt8((value >> 8) & 255), UInt8(value & 255)], encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? "Unknown"
    }
    static func destination(workspace: ConversionWorkspace, kind: ConversionKind) throws -> URL {
        guard let directory = workspace.outputDirectory else { throw ConversionError.message("Choose an output folder.") }
        let name = workspace.outputName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains(":"), !name.contains("\0") else {
            throw ConversionError.message("Enter a valid output filename.")
        }
        let folder = resolve(directory, bookmark: workspace.outputBookmark)
        let ext = workspace.fileExtension(for: kind)
        let known = Set(["mp4", "mov", "m4a", "flac", "wav", "aiff", "mp3", "opus", "heic", "avif", "webp", "jpg", "jpeg", "png", "tiff"])
        let stem = known.contains((name as NSString).pathExtension.lowercased()) ? (name as NSString).deletingPathExtension : name
        let filename = stem + "." + ext
        let url = folder.appendingPathComponent(filename)
        if let source = workspace.source?.resolvedURL {
            guard url.resolvingSymlinksInPath().standardizedFileURL != source.resolvingSymlinksInPath().standardizedFileURL else {
                throw ConversionError.message("Choose a different filename to protect the source file.")
            }
            let sourceID = try? source.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier as? NSObject
            let outputID = try? url.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier as? NSObject
            if let sourceID, let outputID, sourceID == outputID { throw ConversionError.message("The output refers to the source file.") }
        }
        return url
    }
    static func commit(_ staging: URL, to destination: URL, replace: Bool) throws {
        try Task.checkCancellation()
        if FileManager.default.fileExists(atPath: destination.path) {
            guard replace else { throw ConversionError.message("The output file already exists. Choose another name or confirm replacement.") }
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: staging)
        } else { try FileManager.default.moveItem(at: staging, to: destination) }
    }
}

nonisolated struct ConversionCapabilities: Sendable {
    var videoCodecs: Set<String>
    var imageTypes: Set<String>
    var extras: Bool
    static func detect() -> Self {
        VTRegisterProfessionalVideoWorkflowVideoEncoders()
        var list: CFArray?
        _ = VTCopyVideoEncoderList(nil, &list)
        let codecs = (list as? [[String: Any]] ?? []).compactMap { ($0[kVTVideoEncoderList_CodecType as String] as? NSNumber).map { ConversionFiles.fourCC($0.uint32Value) } }
        return Self(videoCodecs: Set(codecs), imageTypes: Set(CGImageDestinationCopyTypeIdentifiers() as! [String]), extras: ExtraCodecs.shared.available)
    }
    func supportsVideo(_ codec: String) -> Bool {
        switch codec { case "h264": videoCodecs.contains("avc1"); case "hevc": videoCodecs.contains("hvc1"); case "prores": videoCodecs.contains("apcn"); case "av1": extras; default: false }
    }
    func supportsImage(_ format: String) -> Bool { format == "webp" ? extras : imageTypes.contains(Self.imageUTI(format)) }
    static func imageUTI(_ format: String) -> String { switch format { case "jpeg": "public.jpeg"; case "png": "public.png"; case "tiff": "public.tiff"; case "avif": "public.avif"; default: "public.heic" } }
}

/// Cooperative pause belongs to an in-process task; cancelled tasks always wake.
actor ConversionControl {
    private var paused = false
    func setPaused(_ value: Bool) { paused = value }
    func checkpoint() async throws {
        try Task.checkCancellation()
        while paused { try await Task.sleep(for: .milliseconds(50)); try Task.checkCancellation() }
    }
}
