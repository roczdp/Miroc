import Foundation

/// Appends a QuickTime chapter text track without moving existing audio samples.
/// Only the small movie atom is held in memory; media data is streamed unchanged.
nonisolated enum M4BContainer {
    struct Atom {
        var type: String
        var payload: Data
        var data: Data { box(type, payload) }
    }
    static func u16(_ n: UInt16) -> Data { var n = n.bigEndian; return Data(bytes: &n, count: 2) }
    static func u32(_ n: UInt32) -> Data { var n = n.bigEndian; return Data(bytes: &n, count: 4) }
    static func u64(_ n: UInt64) -> Data { var n = n.bigEndian; return Data(bytes: &n, count: 8) }
    static func number(_ data: Data, _ offset: Int, _ count: Int = 4) -> UInt64 {
        data.dropFirst(offset).prefix(count).reduce(0) { ($0 << 8) | UInt64($1) }
    }
    static func box(_ type: String, _ payload: Data) -> Data {
        u32(UInt32(payload.count + 8)) + Data(type.utf8) + payload
    }
    static func atoms(_ data: Data) throws -> [Atom] {
        var result: [Atom] = []; var offset = 0
        while offset < data.count {
            guard offset + 8 <= data.count else { throw AudiobookError.message("Invalid MP4 atom.") }
            let size = Int(number(data, offset))
            guard size >= 8, offset + size <= data.count else { throw AudiobookError.message("Unsupported MP4 atom size.") }
            let type = String(decoding: data[(offset + 4)..<(offset + 8)], as: UTF8.self)
            result.append(Atom(type: type, payload: data.subdata(in: (offset + 8)..<(offset + size))))
            offset += size
        }
        return result
    }
    static let matrix = u32(0x10000) + u32(0) + u32(0) + u32(0) + u32(0x10000) + u32(0) + u32(0) + u32(0) + u32(0x40000000)

    static func write(input: URL, output: URL, project: AudiobookProject, cover: Data?) throws {
        guard !project.chapters.isEmpty, project.duration > 0,
              project.chapters.count < 100_000 else { throw AudiobookError.message("Add valid chapters before packaging.") }
        let reader = try FileHandle(forReadingFrom: input)
        defer { try? reader.close() }
        let fileSize = try reader.seekToEnd()
        var offset: UInt64 = 0; var movie: Data?; var movieOffset: UInt64 = 0
        while offset + 8 <= fileSize {
            try reader.seek(toOffset: offset)
            let header = try reader.read(upToCount: 16) ?? Data()
            guard header.count >= 8 else { break }
            let short = number(header, 0)
            let size = short == 1 ? number(header, 8, 8) : (short == 0 ? fileSize - offset : short)
            let headerSize: UInt64 = short == 1 ? 16 : 8
            guard size >= headerSize, size <= fileSize - offset else { throw AudiobookError.message("Invalid MP4 container.") }
            if String(decoding: header[4..<8], as: UTF8.self) == "moov" {
                guard size < 128 * 1024 * 1024 else { throw AudiobookError.message("Movie metadata is too large.") }
                try reader.seek(toOffset: offset + headerSize)
                movie = try reader.read(upToCount: Int(size - headerSize)); movieOffset = offset
            }
            offset += size
        }
        guard let movie else { throw AudiobookError.message("The audio container has no movie metadata.") }
        var children = try atoms(movie)
        let tracks = try children.filter { $0.type == "trak" }.map { try atoms($0.payload) }
        let ids = tracks.compactMap { $0.first { $0.type == "tkhd" } }.map { atom in
            UInt32(number(atom.payload, atom.payload.first == 1 ? 20 : 12))
        }
        let chapterID = (ids.max() ?? 0) + 1
        let chapters = project.chapters.sorted { $0.start < $1.start }
        var samples = Data(); var sizes: [UInt32] = []; var durations: [UInt32] = []
        let scale = 1000.0
        for (index, chapter) in chapters.enumerated() {
            let end = index + 1 < chapters.count ? chapters[index + 1].start : project.duration
            guard chapter.start.isFinite, end.isFinite, chapter.start >= 0, end > chapter.start,
                  end * scale < Double(UInt32.max) else { throw AudiobookError.message("Invalid chapter boundaries.") }
            // QuickTime text defaults to MacRoman. The per-sample encoding
            // modifier explicitly selects Unicode (UTF-8) for Apple readers.
            let title = Data(String(chapter.title.prefix(14000)).utf8)
            let sample = u16(UInt16(title.count)) + title + box("encd", u32(0x100))
            sizes.append(UInt32(sample.count)); samples += sample
            durations.append(UInt32((end * scale).rounded()) - UInt32((chapter.start * scale).rounded()))
        }
        var movieScale: UInt64 = 1000
        for index in children.indices {
            if children[index].type == "mvhd" {
                movieScale = number(children[index].payload, children[index].payload.first == 1 ? 20 : 12)
                let last = children[index].payload.count - 4
                children[index].payload.replaceSubrange(last..<(last + 4), with: u32(chapterID + 1))
            }
            if children[index].type == "trak" {
                var parts = try atoms(children[index].payload)
                let isAudio = try parts.filter { $0.type == "mdia" }.contains { mdia in
                    try atoms(mdia.payload).contains { $0.type == "hdlr" && String(decoding: $0.payload.dropFirst(8).prefix(4), as: UTF8.self) == "soun" }
                }
                if isAudio {
                    if let ref = parts.firstIndex(where: { $0.type == "tref" }) {
                        var refs = try atoms(parts[ref].payload).filter { $0.type != "chap" }
                        refs.append(Atom(type: "chap", payload: u32(chapterID)))
                        parts[ref].payload = refs.reduce(Data()) { $0 + $1.data }
                    } else { parts.append(Atom(type: "tref", payload: box("chap", u32(chapterID)))) }
                    children[index].payload = parts.reduce(Data()) { $0 + $1.data }
                }
            }
        }
        let total = UInt32((project.duration * scale).rounded())
        var tkhd = u32(0x01000002) + u64(0) + u64(0) + u32(chapterID) + u32(0)
        tkhd += u64(UInt64((project.duration * Double(movieScale)).rounded())) + Data(repeating: 0, count: 16)
        tkhd += matrix + u32(0) + u32(0)
        let mdhd = box("mdhd", u32(0) + u32(0) + u32(0) + u32(1000) + u32(total) + u16(0x55c4) + u16(0))
        let hdlr = box("hdlr", u32(0) + u32(0) + Data("text".utf8) + Data(repeating: 0, count: 12) + Data("ChapterHandler\0".utf8))
        var entry = Data(repeating: 0, count: 6) + u16(1) + u32(1)
        entry += Data(repeating: 0, count: 16) + u16(0) + u16(1) + Data(repeating: 0, count: 6)
        entry += box("ftab", u16(1) + u16(1) + Data([0]))
        let stsd = box("stsd", u32(0) + u32(1) + box("text", entry))
        let stts = box("stts", u32(0) + u32(UInt32(durations.count)) + durations.reduce(Data()) { $0 + u32(1) + u32($1) })
        let stsc = box("stsc", u32(0) + u32(1) + u32(1) + u32(UInt32(sizes.count)) + u32(1))
        let stsz = box("stsz", u32(0) + u32(0) + u32(UInt32(sizes.count)) + sizes.reduce(Data()) { $0 + u32($1) })
        let co64 = box("co64", u32(0) + u32(1) + u64(fileSize + 8))
        let stbl = box("stbl", stsd + stts + stsc + stsz + co64)
        let gmin = box("gmin", u32(0) + u16(0x40) + u16(0x8000) + u16(0x8000) + u16(0x8000) + u32(0))
        let gmhd = box("gmhd", gmin + box("text", matrix))
        let dinf = box("dinf", box("dref", u32(0) + u32(1) + box("url ", u32(1))))
        let track = box("trak", box("tkhd", tkhd) + box("mdia", mdhd + hdlr + box("minf", gmhd + dinf + stbl)))
        // Remove previously generated chapter tracks on metadata updates.
        children = try children.filter { child in
            guard child.type == "trak" else { return child.type != "udta" }
            return try !atoms(child.payload).filter { $0.type == "mdia" }.contains { mdia in
                try atoms(mdia.payload).contains { $0.type == "hdlr" && String(decoding: $0.payload.dropFirst(8).prefix(4), as: UTF8.self) == "text" }
            }
        }
        var ilst = Data()
        func tag(_ bytes: [UInt8], _ text: String) {
            guard !text.isEmpty else { return }
            let payload = box("data", u32(1) + u32(0) + Data(text.utf8))
            ilst += u32(UInt32(payload.count + 8)) + Data(bytes) + payload
        }
        tag([0xa9, 0x6e, 0x61, 0x6d], project.metadata.title)
        tag([0xa9, 0x41, 0x52, 0x54], project.metadata.author)
        tag(Array("aART".utf8), project.metadata.author)
        tag([0xa9, 0x77, 0x72, 0x74], project.metadata.narrator)
        tag([0xa9, 0x64, 0x61, 0x79], project.metadata.year)
        tag(Array("desc".utf8), project.metadata.summary)
        ilst += box("stik", box("data", u32(21) + u32(0) + Data([2])))
        if let cover { ilst += box("covr", box("data", u32(13) + u32(0) + cover)) }
        let metaHandler = box("hdlr", u32(0) + u32(0) + Data("mdir".utf8) + Data("appl".utf8) + Data(repeating: 0, count: 9))
        let udta = box("udta", box("meta", u32(0) + metaHandler + box("ilst", ilst)))
        let newMovie = box("moov", children.reduce(Data()) { $0 + $1.data } + track + udta)
        FileManager.default.createFile(atPath: output.path, contents: nil)
        let writer = try FileHandle(forWritingTo: output)
        defer { try? writer.close() }
        try reader.seek(toOffset: 0)
        while let chunk = try reader.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation(); try writer.write(contentsOf: chunk)
        }
        try writer.seek(toOffset: movieOffset + 4); try writer.write(contentsOf: Data("free".utf8))
        try writer.seekToEnd(); try writer.write(contentsOf: box("mdat", samples)); try writer.write(contentsOf: newMovie)
    }
}
