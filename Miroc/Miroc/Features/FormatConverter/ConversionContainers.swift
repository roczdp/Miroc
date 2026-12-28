import Foundation

nonisolated enum ConversionContainers {
    static func le<T: FixedWidthInteger>(_ value: T) -> Data { var value = value.littleEndian; return withUnsafeBytes(of: &value) { Data($0) } }
    static func be<T: FixedWidthInteger>(_ value: T) -> Data { var value = value.bigEndian; return withUnsafeBytes(of: &value) { Data($0) } }
    static func webP(_ encoded: Data, metadata: [(String, Data)], width: Int, height: Int) throws -> Data {
        guard !metadata.isEmpty else { return encoded }
        guard encoded.count >= 20 else { throw ConversionError.message("Invalid WebP stream.") }
        var chunks = Data(); var existing = Data(); var flags: UInt8 = 0
        var offset = 12
        while offset + 8 <= encoded.count {
            let tag = String(data: encoded[offset..<offset + 4], encoding: .ascii) ?? ""
            let length = Int(encoded[offset + 4]) | Int(encoded[offset + 5]) << 8 | Int(encoded[offset + 6]) << 16 | Int(encoded[offset + 7]) << 24
            let end = offset + 8 + length + (length % 2)
            guard end <= encoded.count else { throw ConversionError.message("Invalid WebP chunk.") }
            if tag == "VP8X" { if length >= 1 { flags = encoded[offset + 8] } }
            else if tag != "ICCP" && tag != "EXIF" { existing.append(encoded[offset..<end]); if tag == "ALPH" || tag == "VP8L" { flags |= 0x10 } }
            offset = end
        }
        if metadata.contains(where: { $0.0 == "ICCP" }) { flags |= 0x20 }
        if metadata.contains(where: { $0.0 == "EXIF" }) { flags |= 0x08 }
        func chunk(_ tag: String, _ payload: Data) -> Data { var data = Data(tag.utf8); data.append(le(UInt32(payload.count))); data.append(payload); if payload.count % 2 == 1 { data.append(0) }; return data }
        var extended = Data([flags, 0, 0, 0])
        extended.append(le(UInt32(width - 1)).prefix(3)); extended.append(le(UInt32(height - 1)).prefix(3))
        chunks.append(chunk("VP8X", extended))
        for (tag, data) in metadata where tag == "ICCP" { chunks.append(chunk(tag, data)) }
        chunks.append(existing)
        for (tag, data) in metadata where tag != "ICCP" { chunks.append(chunk(tag, data)) }
        var result = Data("RIFF".utf8); result.append(le(UInt32(chunks.count + 4))); result.append(Data("WEBP".utf8)); result.append(chunks); return result
    }

    static func syncSafe(_ value: Int) -> Data { Data([UInt8((value >> 21) & 127), UInt8((value >> 14) & 127), UInt8((value >> 7) & 127), UInt8(value & 127)]) }
    static func id3(tags: [String: String], artwork: Data?) -> Data {
        var frames = Data()
        let ids = ["title": "TIT2", "artist": "TPE1", "album": "TALB", "date": "TDRC", "comment": "COMM", "track": "TRCK", "tracknumber": "TRCK", "genre": "TCON"]
        func append(_ id: String, _ data: Data) { frames.append(Data(id.utf8)); frames.append(syncSafe(data.count)); frames.append(contentsOf: [0, 0]); frames.append(data) }
        for (key, value) in tags.sorted(by: { $0.key < $1.key }) {
            guard let id = ids[key] else { continue }
            var data = Data([3]); if key == "comment" { data.append(Data("eng\0".utf8)) }; data.append(Data(value.utf8)); append(id, data)
        }
        if let artwork { var data = Data([3]); data.append(Data("image/jpeg\0".utf8)); data.append(contentsOf: [3, 0]); data.append(artwork); append("APIC", data) }
        guard !frames.isEmpty else { return Data() }
        var header = Data([0x49, 0x44, 0x33, 4, 0, 0]); header.append(syncSafe(frames.count)); header.append(frames); return header
    }
    static func vorbisComments(_ tags: [String: String]) -> Data {
        let vendor = Data("Miroc".utf8)
        var data = le(UInt32(vendor.count)); data.append(vendor); data.append(le(UInt32(tags.count)))
        for (key, value) in tags.sorted(by: { $0.key < $1.key }) {
            let bytes = Data("\(key.uppercased())=\(value)".utf8); data.append(le(UInt32(bytes.count))); data.append(bytes)
        }
        return data
    }
    static func readFLACPicture(_ url: URL) throws -> Data? {
        let file = try FileHandle(forReadingFrom: url); defer { try? file.close() }
        guard try file.read(upToCount: 4) == Data("fLaC".utf8) else { return nil }
        while let header = try file.read(upToCount: 4), header.count == 4 {
            let size = Int(header[1]) << 16 | Int(header[2]) << 8 | Int(header[3])
            if header[0] & 127 == 6 { return try file.read(upToCount: size) }
            try file.seek(toOffset: try file.offset() + UInt64(size))
            if header[0] & 128 != 0 { break }
        }
        return nil
    }
    static func readComments(_ input: URL) throws -> [String: String] {
        let file = try FileHandle(forReadingFrom: input); defer { try? file.close() }
        let magic = try file.read(upToCount: 4) ?? Data()
        var comment: Data?
        if magic == Data("fLaC".utf8) {
            while true {
                guard let header = try file.read(upToCount: 4), header.count == 4 else { break }
                let length = Int(header[1]) << 16 | Int(header[2]) << 8 | Int(header[3])
                guard let block = try file.read(upToCount: length), block.count == length else { break }
                if header[0] & 127 == 4 { comment = block; break }
                if header[0] & 128 != 0 { break }
            }
        } else if magic == Data("OggS".utf8) {
            try file.seek(toOffset: 0)
            var packet = Data()
            while let header = try file.read(upToCount: 27), header.count == 27 {
                let count = Int(header[26])
                guard let segments = try file.read(upToCount: count), segments.count == count else { break }
                for length in segments {
                    packet.append(try file.read(upToCount: Int(length)) ?? Data())
                    guard packet.count < 32 * 1024 * 1024 else { return [:] }
                    if length < 255 {
                        if packet.starts(with: Data("OpusTags".utf8)) { comment = packet.dropFirst(8); break }
                        packet = Data()
                    }
                }
                if comment != nil { break }
            }
        }
        guard let comment else { return [:] }
        let bytes = [UInt8](comment); var position = 0
        func number() -> Int? {
            guard position + 4 <= bytes.count else { return nil }
            let value = Int(bytes[position]) | Int(bytes[position + 1]) << 8 | Int(bytes[position + 2]) << 16 | Int(bytes[position + 3]) << 24
            position += 4; return value
        }
        guard let vendor = number(), position + vendor <= bytes.count else { return [:] }; position += vendor
        guard let count = number(), count <= 100000 else { return [:] }
        var tags: [String: String] = [:]
        for _ in 0..<count {
            guard let size = number(), size <= bytes.count - position else { break }
            if let string = String(bytes: bytes[position..<position + size], encoding: .utf8), let separator = string.firstIndex(of: "=") {
                tags[String(string[..<separator]).lowercased()] = String(string[string.index(after: separator)...])
            }
            position += size
        }
        return tags
    }
    static func picture(_ bytes: Data, width: Int, height: Int) -> Data {
        let mime = Data("image/jpeg".utf8)
        var data = be(UInt32(3)); data.append(be(UInt32(mime.count))); data.append(mime); data.append(be(UInt32(0)))
        data.append(be(UInt32(width))); data.append(be(UInt32(height))); data.append(be(UInt32(24))); data.append(be(UInt32(0))); data.append(be(UInt32(bytes.count))); data.append(bytes); return data
    }
    static func flacMetadata(_ input: URL, tags: [String: String], picture: Data?) throws {
        let reader = try FileHandle(forReadingFrom: input); defer { try? reader.close() }
        guard try reader.read(upToCount: 4) == Data("fLaC".utf8) else { throw ConversionError.message("Invalid FLAC stream.") }
        var blocks: [(UInt8, Data)] = []
        while true {
            guard let header = try reader.read(upToCount: 4), header.count == 4 else { throw ConversionError.message("Invalid FLAC metadata.") }
            let size = Int(header[1]) << 16 | Int(header[2]) << 8 | Int(header[3])
            guard let bytes = try reader.read(upToCount: size), bytes.count == size else { throw ConversionError.message("Invalid FLAC metadata block.") }
            let type = header[0] & 127
            if type != 4 && type != 6 { blocks.append((type, bytes)) }
            if header[0] & 128 != 0 { break }
        }
        blocks.append((4, vorbisComments(tags)))
        if let picture { blocks.append((6, picture)) }
        let staging = input.deletingLastPathComponent().appendingPathComponent(".Miroc-tags-\(UUID()).flac")
        defer { try? FileManager.default.removeItem(at: staging) }
        FileManager.default.createFile(atPath: staging.path, contents: nil)
        let writer = try FileHandle(forWritingTo: staging); defer { try? writer.close() }
        try writer.write(contentsOf: Data("fLaC".utf8))
        for (i, block) in blocks.enumerated() {
            guard block.1.count < 0x1000000 else { throw ConversionError.message("Metadata exceeds the FLAC block size limit.") }
            var header = Data([block.0 | (i == blocks.count - 1 ? 128 : 0)]); header.append(be(UInt32(block.1.count)).suffix(3))
            try writer.write(contentsOf: header); try writer.write(contentsOf: block.1)
        }
        while let chunk = try reader.read(upToCount: 1024 * 1024), !chunk.isEmpty { try Task.checkCancellation(); try writer.write(contentsOf: chunk) }
        try writer.close(); _ = try FileManager.default.replaceItemAt(input, withItemAt: staging)
    }
}

nonisolated struct OggOpusWriter {
    let file: FileHandle
    let serial = UInt32.random(in: 1...UInt32.max)
    var sequence: UInt32 = 0
    mutating func packet(_ bytes: Data, granule: UInt64, first: Bool = false, last: Bool = false) throws {
        var offset = 0
        // One packet can span pages (large cover art); continuation pages use granule -1.
        let lacing = [UInt8](repeating: 255, count: bytes.count / 255) + [UInt8(bytes.count % 255)]
        for start in stride(from: 0, to: lacing.count, by: 255) {
            let segments = Array(lacing[start..<min(start + 255, lacing.count)])
            let final = start + segments.count == lacing.count
            var page = Data("OggS".utf8); page.append(0)
            page.append((start > 0 ? 1 : 0) | (first && start == 0 ? 2 : 0) | (last && final ? 4 : 0))
            page.append(ConversionContainers.le(final ? granule : UInt64.max)); page.append(ConversionContainers.le(serial)); page.append(ConversionContainers.le(sequence)); page.append(contentsOf: [0, 0, 0, 0]); page.append(UInt8(segments.count)); page.append(contentsOf: segments)
            let size = segments.reduce(0) { $0 + Int($1) }; page.append(bytes[offset..<offset + size]); offset += size
            var crc: UInt32 = 0
            for byte in page { crc ^= UInt32(byte) << 24; for _ in 0..<8 { crc = crc & 0x80000000 != 0 ? (crc << 1) ^ 0x04c11db7 : crc << 1 } }
            page.replaceSubrange(22..<26, with: ConversionContainers.le(crc))
            try file.write(contentsOf: page); sequence &+= 1
        }
    }
}
