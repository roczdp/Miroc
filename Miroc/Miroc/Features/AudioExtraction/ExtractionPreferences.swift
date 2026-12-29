import Foundation

@MainActor
enum ExtractionPreferences {
    static let formatKey = "extraction.defaultFormat"
    static let suffixKey = "extraction.filenameSuffix"
    static let directoryKey = "extraction.defaultDirectory"
    static let bookmarkKey = "extraction.defaultDirectoryBookmark"
    static var format: ExtractionFormat { ExtractionFormat(rawValue: UserDefaults.standard.string(forKey: formatKey) ?? "copy") ?? .copy }
    static var suffix: String {
        let value = UserDefaults.standard.string(forKey: suffixKey) ?? "_audio"
        return value.filter { $0 != "/" && $0 != ":" && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }
    }
    static var directory: URL? {
        UserDefaults.standard.url(forKey: directoryKey).map { EditFiles.resolve($0, bookmark: UserDefaults.standard.data(forKey: bookmarkKey)) }
    }
    static func setDirectory(_ url: URL) throws {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let bookmark = try EditFiles.bookmark(url, readOnly: false)
        UserDefaults.standard.set(url, forKey: directoryKey)
        UserDefaults.standard.set(bookmark, forKey: bookmarkKey)
    }
}
