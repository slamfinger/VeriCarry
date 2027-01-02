import Foundation
#if canImport(Compression)
import Compression
#endif

/// The ZIP layer of KNOWLEDGE_PACKAGE_SPEC §1.
///
/// Writer: deterministic store-only archive (method 0, entries sorted by path
/// UTF-8 bytes, timestamp fixed at 1980-01-01 00:00:00, no extra fields, no
/// comments, no directory entries). Same input → byte-identical output.
///
/// Reader: tolerates a compliant re-package — entry order, timestamps and the
/// compression method (0 store / 8 deflate) are not grounds for rejection,
/// extra fields/comments/ZIP64/directory entries are accepted and ignored —
/// while every rule that protects the payload is checked explicitly: path
/// rules, CRC32, declared sizes, local header vs central directory, encryption,
/// multi-disk, zip-bomb bounds, whitelist.
public enum Zip {
    public static let maxEntries = 5000
    public static let maxTotalBytes = 64 * 1024 * 1024
    public static let maxLineBytes = 1024 * 1024

    public static let fixedFiles: Set<String> = [
        "manifest.json",
        "overview.md",
        "knowledge/nodes.ndjson",
        "knowledge/relations.ndjson",
        "knowledge/briefs.ndjson",
        "provenance/sources.ndjson",
        "provenance/evidence.ndjson",
        "policy/permissions.json",
        "integrity/checksums.json",
        "integrity/signature.json"
    ]

    public static let integrityFiles: Set<String> = [
        "integrity/checksums.json",
        "integrity/signature.json"
    ]

    public struct Archive: Equatable {
        /// Non-directory entries, keyed by path (attachment paths included).
        public let files: [String: Data]
        /// Sorted attachment paths.
        public let attachmentPaths: [String]
    }

    // MARK: - Reading

    public static func readPackage(_ data: Data) throws -> Archive {
        let bytes = [UInt8](data)
        guard bytes.count >= 4 else {
            throw KnowledgePackageError(KPCode.structInvalidZIP, "not a ZIP archive")
        }
        // Local file header signature or the empty-archive EOCD signature.
        let isLocal = bytes[0] == 0x50 && bytes[1] == 0x4B && bytes[2] == 0x03 && bytes[3] == 0x04
        let isEmptyEOCD = bytes[0] == 0x50 && bytes[1] == 0x4B && bytes[2] == 0x05 && bytes[3] == 0x06
        guard isLocal || isEmptyEOCD else {
            throw KnowledgePackageError(KPCode.structInvalidZIP, "not a ZIP archive")
        }

        let eocd = try findEndOfCentralDirectory(bytes)
        let directory = try readCentralDirectory(bytes, eocd: eocd)

        if directory.count > maxEntries {
            throw KnowledgePackageError(KPCode.structLimit, "entry count \(directory.count) exceeds \(maxEntries)")
        }
        var declaredTotal = 0
        for entry in directory { declaredTotal += entry.uncompressedSize }
        if declaredTotal > maxTotalBytes {
            throw KnowledgePackageError(KPCode.structLimit, "total uncompressed size exceeds 64 MiB")
        }

        // Path rules, duplicates (case-insensitive after normalisation), encryption.
        var seenLowercase = Set<String>()
        for entry in directory {
            if !isValidPath(entry.name) {
                throw KnowledgePackageError(KPCode.structPath, "illegal entry path \(entry.name)")
            }
            let lowered = entry.name.lowercased()
            if seenLowercase.contains(lowered) {
                throw KnowledgePackageError(KPCode.structPath, "duplicate entry (case-insensitive) \(entry.name)")
            }
            seenLowercase.insert(lowered)
            if entry.flags & 0x0001 != 0 {
                throw KnowledgePackageError(KPCode.structInvalidZIP, "encrypted entry \(entry.name)")
            }
        }

        var files: [String: Data] = [:]
        var attachments: [String] = []

        for entry in directory {
            if entry.name.hasSuffix("/") { continue }

            let payload = try extract(entry, from: bytes)

            if fixedFiles.contains(entry.name) {
                // fixed file: nothing further here
            } else if let hex = attachmentHex(entry.name) {
                if KPDigest.sha256Hex(payload) != hex {
                    throw KnowledgePackageError(KPCode.structAttachmentSHA, "\(entry.name): sha256 segment does not match the bytes")
                }
                attachments.append(entry.name)
            } else {
                throw KnowledgePackageError(KPCode.structWhitelist, "path outside the whitelist: \(entry.name)")
            }

            if entry.name.hasSuffix(".ndjson") {
                let longest = longestLineLength(payload)
                if longest > maxLineBytes {
                    throw KnowledgePackageError(KPCode.structLimit, "\(entry.name): line of \(longest) bytes exceeds 1 MiB")
                }
            }
            files[entry.name] = payload
        }

        for name in fixedFiles where files[name] == nil {
            throw KnowledgePackageError(KPCode.structWhitelist, "required file missing: \(name)")
        }

        return Archive(files: files, attachmentPaths: attachments.sorted())
    }

    // MARK: Deterministic writer

    /// Deterministic ZIP writer (store only). The output is a pure function of
    /// `entries`: same paths and bytes → identical archive bytes.
    public static func writeDeterministic(_ entries: [(path: String, data: Data)]) -> Data {
        let sorted = entries.sorted { Array($0.path.utf8).lexicographicallyPrecedes(Array($1.path.utf8)) }
        var out: [UInt8] = []
        var offsets: [Int] = []

        for entry in sorted {
            offsets.append(out.count)
            let name = Array(entry.path.utf8)
            let payload = [UInt8](entry.data)
            let crc = crc32(payload)
            out += le32(0x04034b50)
            out += le16(20)                    // version needed to extract
            out += le16(0)                     // flags
            out += le16(0)                     // method: store
            out += le16(0)                     // mod time 00:00:00
            out += le16(0x0021)                // mod date 1980-01-01
            out += le32(crc)
            out += le32(UInt32(payload.count))
            out += le32(UInt32(payload.count))
            out += le16(UInt16(name.count))
            out += le16(0)                     // extra length
            out += name
            out += payload
        }

        let centralOffset = out.count
        for (index, entry) in sorted.enumerated() {
            let name = Array(entry.path.utf8)
            let payload = [UInt8](entry.data)
            let crc = crc32(payload)
            out += le32(0x02014b50)
            out += le16(20)                    // version made by
            out += le16(20)                    // version needed
            out += le16(0)
            out += le16(0)
            out += le16(0)
            out += le16(0x0021)
            out += le32(crc)
            out += le32(UInt32(payload.count))
            out += le32(UInt32(payload.count))
            out += le16(UInt16(name.count))
            out += le16(0)                     // extra
            out += le16(0)                     // comment
            out += le16(0)                     // disk start
            out += le16(0)                     // internal attributes
            out += le32(0)                     // external attributes
            out += le32(UInt32(offsets[index]))
            out += name
        }
        let centralSize = out.count - centralOffset

        out += le32(0x06054b50)
        out += le16(0)                          // disk number
        out += le16(0)                          // central directory disk
        out += le16(UInt16(sorted.count))
        out += le16(UInt16(sorted.count))
        out += le32(UInt32(centralSize))
        out += le32(UInt32(centralOffset))
        out += le16(0)
        return Data(out)
    }

    // MARK: - CRC32

    private static let crcTable: [UInt32] = (0..<256).map { index -> UInt32 in
        var c = UInt32(index)
        for _ in 0..<8 {
            c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1
        }
        return c
    }

    public static func crc32(_ bytes: [UInt8]) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            c = crcTable[Int((c ^ UInt32(byte)) & 0xFF)] ^ (c >> 8)
        }
        return c ^ 0xFFFF_FFFF
    }

    public static func crc32(_ data: Data) -> UInt32 {
        crc32([UInt8](data))
    }

    // MARK: - Central directory

    private struct Entry {
        let name: String
        let nameBytes: [UInt8]
        let flags: Int
        let method: Int
        let crc: UInt32
        let compressedSize: Int
        let uncompressedSize: Int
        let localOffset: Int
    }

    private static func findEndOfCentralDirectory(_ b: [UInt8]) throws -> Int {
        guard b.count >= 22 else {
            throw KnowledgePackageError(KPCode.structInvalidZIP, "ZIP is too short")
        }
        var i = b.count - 22
        while i >= 0 {
            if b[i] == 0x50 && b[i + 1] == 0x4B && b[i + 2] == 0x05 && b[i + 3] == 0x06 {
                let commentLength = u16(b, i + 20)
                if i + 22 + commentLength == b.count {
                    return i
                }
            }
            i -= 1
        }
        throw KnowledgePackageError(KPCode.structInvalidZIP, "end of central directory not found")
    }

    private static func readCentralDirectory(_ b: [UInt8], eocd: Int) throws -> [Entry] {
        let diskNumber = u16(b, eocd + 4)
        let directoryDisk = u16(b, eocd + 6)
        let entriesOnDisk = u16(b, eocd + 8)
        var totalEntries = u16(b, eocd + 10)
        var directorySize = Int(u32(b, eocd + 12))
        var directoryOffset = Int(u32(b, eocd + 16))
        let commentLength = u16(b, eocd + 20)
        if diskNumber != 0 || directoryDisk != 0 || entriesOnDisk != totalEntries {
            throw KnowledgePackageError(KPCode.structInvalidZIP, "multi-disk or split archive")
        }
        if commentLength != 0 { /* archive comment is allowed and ignored */ }

        if totalEntries == 0xFFFF || directorySize == 0xFFFF_FFFF || directoryOffset == 0xFFFF_FFFF {
            // ZIP64 end of central directory locator sits right before the EOCD.
            let locator = eocd - 20
            guard locator >= 0, u32(b, locator) == 0x07064b50 else {
                throw KnowledgePackageError(KPCode.structInvalidZIP, "ZIP64 locator missing")
            }
            let z64Offset = Int(u64(b, locator + 8))
            guard z64Offset >= 0, z64Offset + 56 <= b.count, u32(b, z64Offset) == 0x06064b50 else {
                throw KnowledgePackageError(KPCode.structInvalidZIP, "ZIP64 end of central directory missing")
            }
            let z64Disk = u32(b, z64Offset + 16)
            let z64DirectoryDisk = u32(b, z64Offset + 20)
            let z64EntriesOnDisk = u64(b, z64Offset + 24)
            let z64Total = u64(b, z64Offset + 32)
            if z64Disk != 0 || z64DirectoryDisk != 0 || z64EntriesOnDisk != z64Total {
                throw KnowledgePackageError(KPCode.structInvalidZIP, "multi-disk ZIP64 archive")
            }
            totalEntries = Int(z64Total)
            directorySize = Int(u64(b, z64Offset + 40))
            directoryOffset = Int(u64(b, z64Offset + 48))
        }

        guard directoryOffset >= 0, directoryOffset + directorySize <= b.count else {
            throw KnowledgePackageError(KPCode.structInvalidZIP, "central directory out of range")
        }

        var entries: [Entry] = []
        var pos = directoryOffset
        for _ in 0..<totalEntries {
            guard pos + 46 <= b.count, u32(b, pos) == 0x02014b50 else {
                throw KnowledgePackageError(KPCode.structInvalidZIP, "bad central directory entry signature")
            }
            let flags = u16(b, pos + 8)
            let method = u16(b, pos + 10)
            let crc = u32(b, pos + 16)
            var compressedSize = Int(u32(b, pos + 20))
            var uncompressedSize = Int(u32(b, pos + 24))
            let nameLength = u16(b, pos + 28)
            let extraLength = u16(b, pos + 30)
            let entryCommentLength = u16(b, pos + 32)
            let diskStart = u16(b, pos + 34)
            var localOffset = Int(u32(b, pos + 42))
            let entryEnd = pos + 46 + nameLength + extraLength + entryCommentLength
            guard entryEnd <= b.count else {
                throw KnowledgePackageError(KPCode.structInvalidZIP, "central directory entry truncated")
            }
            let nameBytes = Array(b[(pos + 46)..<(pos + 46 + nameLength)])
            let extra = Array(b[(pos + 46 + nameLength)..<(pos + 46 + nameLength + extraLength)])
            pos = entryEnd

            guard let name = String(bytes: nameBytes, encoding: .utf8) else {
                throw KnowledgePackageError(KPCode.structPath, "entry name is not UTF-8")
            }
            if diskStart != 0 && diskStart != 0xFFFF {
                throw KnowledgePackageError(KPCode.structInvalidZIP, "entry starts on another disk")
            }
            if compressedSize == 0xFFFF_FFFF || uncompressedSize == 0xFFFF_FFFF || localOffset == 0xFFFF_FFFF || diskStart == 0xFFFF {
                let fields = try zip64Fields(extra,
                                             wantUncompressed: uncompressedSize == 0xFFFF_FFFF,
                                             wantCompressed: compressedSize == 0xFFFF_FFFF,
                                             wantOffset: localOffset == 0xFFFF_FFFF,
                                             wantDisk: diskStart == 0xFFFF)
                if let value = fields.uncompressed { uncompressedSize = Int(value) }
                if let value = fields.compressed { compressedSize = Int(value) }
                if let value = fields.offset { localOffset = Int(value) }
                if let value = fields.disk, value != 0 {
                    throw KnowledgePackageError(KPCode.structInvalidZIP, "entry starts on another disk")
                }
            }
            entries.append(Entry(name: name,
                                 nameBytes: nameBytes,
                                 flags: flags,
                                 method: method,
                                 crc: crc,
                                 compressedSize: compressedSize,
                                 uncompressedSize: uncompressedSize,
                                 localOffset: localOffset))
        }
        return entries
    }

    // MARK: - Entry extraction

    private static func extract(_ entry: Entry, from b: [UInt8]) throws -> Data {
        let local = entry.localOffset
        guard local >= 0, local + 30 <= b.count else {
            throw KnowledgePackageError(KPCode.structInvalidZIP, "\(entry.name): local header out of range")
        }
        guard u32(b, local) == 0x04034b50 else {
            throw KnowledgePackageError(KPCode.structHeader, "\(entry.name): bad local file header signature")
        }
        let localFlags = u16(b, local + 6)
        let localCRC = u32(b, local + 14)
        var localCompressed = Int(u32(b, local + 18))
        var localUncompressed = Int(u32(b, local + 22))
        let nameLength = u16(b, local + 26)
        let extraLength = u16(b, local + 28)
        let dataStart = local + 30 + nameLength + extraLength
        guard dataStart <= b.count else {
            throw KnowledgePackageError(KPCode.structInvalidZIP, "\(entry.name): local header truncated")
        }
        let localName = Array(b[(local + 30)..<(local + 30 + nameLength)])
        if localName != entry.nameBytes {
            throw KnowledgePackageError(KPCode.structHeader, "\(entry.name): local header name differs from central directory")
        }
        if localCompressed == 0xFFFF_FFFF || localUncompressed == 0xFFFF_FFFF {
            let extra = Array(b[(local + 30 + nameLength)..<dataStart])
            let fields = try zip64Fields(extra,
                                         wantUncompressed: localUncompressed == 0xFFFF_FFFF,
                                         wantCompressed: localCompressed == 0xFFFF_FFFF,
                                         wantOffset: false,
                                         wantDisk: false)
            if let value = fields.uncompressed { localUncompressed = Int(value) }
            if let value = fields.compressed { localCompressed = Int(value) }
        }

        let usesDataDescriptor = (localFlags & 0x0008) != 0
        if !usesDataDescriptor {
            if localCRC != entry.crc
                || localCompressed != entry.compressedSize
                || localUncompressed != entry.uncompressedSize {
                throw KnowledgePackageError(KPCode.structHeader, "\(entry.name): local header disagrees with central directory")
            }
        }

        guard dataStart + entry.compressedSize <= b.count else {
            throw KnowledgePackageError(KPCode.structInvalidZIP, "\(entry.name): entry data out of range")
        }
        let compressed = Array(b[dataStart..<(dataStart + entry.compressedSize)])

        if usesDataDescriptor {
            try checkDataDescriptor(entry, at: dataStart + entry.compressedSize, in: b)
        }

        let payload: [UInt8]
        switch entry.method {
        case 0:
            if compressed.count != entry.uncompressedSize {
                throw KnowledgePackageError(KPCode.structHeader, "\(entry.name): stored size differs from the declared size")
            }
            payload = compressed
        case 8:
            payload = try inflate(compressed, expected: entry.uncompressedSize, name: entry.name)
        default:
            throw KnowledgePackageError(KPCode.structInvalidZIP, "\(entry.name): unsupported compression method \(entry.method)")
        }

        if payload.count != entry.uncompressedSize {
            throw KnowledgePackageError(KPCode.structHeader, "\(entry.name): actual size \(payload.count) != declared \(entry.uncompressedSize)")
        }
        if crc32(payload) != entry.crc {
            throw KnowledgePackageError(KPCode.structHeader, "\(entry.name): CRC32 mismatch")
        }
        return Data(payload)
    }

    private static func checkDataDescriptor(_ entry: Entry, at offset: Int, in b: [UInt8]) throws {
        guard offset + 12 <= b.count else {
            throw KnowledgePackageError(KPCode.structHeader, "\(entry.name): data descriptor missing")
        }
        var i = offset
        if u32(b, i) == 0x08074b50 { i += 4 }
        guard i + 12 <= b.count else {
            throw KnowledgePackageError(KPCode.structHeader, "\(entry.name): data descriptor truncated")
        }
        let crc = u32(b, i)
        let compressed = Int(u32(b, i + 4))
        let uncompressed = Int(u32(b, i + 8))
        if crc != entry.crc || compressed != entry.compressedSize || uncompressed != entry.uncompressedSize {
            throw KnowledgePackageError(KPCode.structHeader, "\(entry.name): data descriptor disagrees with central directory")
        }
    }

    private static func inflate(_ compressed: [UInt8], expected: Int, name: String) throws -> [UInt8] {
        if expected == 0 { return [] }
        #if canImport(Compression)
        var out = [UInt8](repeating: 0, count: expected)
        let written: Int = out.withUnsafeMutableBufferPointer { destination -> Int in
            guard let base = destination.baseAddress else { return 0 }
            return compressed.withUnsafeBufferPointer { source -> Int in
                guard let sourceBase = source.baseAddress else { return 0 }
                // Apple's COMPRESSION_ZLIB is a raw DEFLATE stream (no zlib
                // header/trailer), which is exactly what ZIP method 8 stores.
                return compression_decode_buffer(base, expected, sourceBase, compressed.count, nil, COMPRESSION_ZLIB)
            }
        }
        if written != expected {
            throw KnowledgePackageError(KPCode.structHeader, "\(name): deflate stream does not decode to the declared size")
        }
        return out
        #else
        throw KnowledgePackageError(KPCode.structInvalidZIP, "\(name): deflate is not available on this platform")
        #endif
    }

    // MARK: - Paths and helpers

    private static func isValidPath(_ name: String) -> Bool {
        var raw = name
        if raw.hasSuffix("/") {
            raw.removeLast()
            if raw.isEmpty { return false }
        }
        if raw.isEmpty { return false }
        for byte in raw.utf8 {
            let allowed = (byte >= 0x41 && byte <= 0x5A)
                || (byte >= 0x61 && byte <= 0x7A)
                || (byte >= 0x30 && byte <= 0x39)
                || byte == 0x2E || byte == 0x5F || byte == 0x2D || byte == 0x2F
            if !allowed { return false }
        }
        for part in raw.split(separator: "/", omittingEmptySubsequences: false) {
            if part.isEmpty || part == "." || part == ".." { return false }
        }
        return true
    }

    /// Returns the `<sha256-hex>` segment of `attachments/<64hex>/<slug>`, or
    /// nil when the path is not a well-formed attachment path.
    static func attachmentHex(_ name: String) -> String? {
        let prefix = "attachments/"
        guard name.hasPrefix(prefix) else { return nil }
        let rest = name.dropFirst(prefix.count)
        guard let slash = rest.firstIndex(of: "/") else { return nil }
        let hex = String(rest[..<slash])
        let slug = String(rest[rest.index(after: slash)...])
        guard hex.count == 64 else { return nil }
        for byte in hex.utf8 {
            switch byte {
            case 0x30...0x39, 0x61...0x66: continue
            default: return nil
            }
        }
        guard let first = slug.utf8.first else { return nil }
        guard (first >= 0x41 && first <= 0x5A) || (first >= 0x61 && first <= 0x7A) || (first >= 0x30 && first <= 0x39) else {
            return nil
        }
        for byte in slug.utf8.dropFirst() {
            let ok = (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
                || (byte >= 0x30 && byte <= 0x39) || byte == 0x2E || byte == 0x5F || byte == 0x2D
            if !ok { return nil }
        }
        return hex
    }

    private static func longestLineLength(_ data: Data) -> Int {
        var longest = 0
        var current = 0
        for byte in data {
            if byte == 0x0A {
                if current > longest { longest = current }
                current = 0
            } else {
                current += 1
            }
        }
        if current > longest { longest = current }
        return longest
    }

    private static func zip64Fields(_ extra: [UInt8],
                                    wantUncompressed: Bool,
                                    wantCompressed: Bool,
                                    wantOffset: Bool,
                                    wantDisk: Bool) throws -> (uncompressed: UInt64?, compressed: UInt64?, offset: UInt64?, disk: UInt32?) {
        var i = 0
        while i + 4 <= extra.count {
            let tag = u16(extra, i)
            let size = u16(extra, i + 2)
            let bodyStart = i + 4
            let bodyEnd = bodyStart + size
            guard bodyEnd <= extra.count else { break }
            if tag == 0x0001 {
                var j = bodyStart
                var uncompressed: UInt64?
                var compressed: UInt64?
                var offset: UInt64?
                var disk: UInt32?
                if wantUncompressed {
                    guard j + 8 <= bodyEnd else { throw KnowledgePackageError(KPCode.structInvalidZIP, "ZIP64 extra truncated") }
                    uncompressed = u64(extra, j); j += 8
                }
                if wantCompressed {
                    guard j + 8 <= bodyEnd else { throw KnowledgePackageError(KPCode.structInvalidZIP, "ZIP64 extra truncated") }
                    compressed = u64(extra, j); j += 8
                }
                if wantOffset {
                    guard j + 8 <= bodyEnd else { throw KnowledgePackageError(KPCode.structInvalidZIP, "ZIP64 extra truncated") }
                    offset = u64(extra, j); j += 8
                }
                if wantDisk {
                    guard j + 4 <= bodyEnd else { throw KnowledgePackageError(KPCode.structInvalidZIP, "ZIP64 extra truncated") }
                    disk = u32(extra, j); j += 4
                }
                return (uncompressed, compressed, offset, disk)
            }
            i = bodyEnd
        }
        throw KnowledgePackageError(KPCode.structInvalidZIP, "ZIP64 fields requested but the extra field is missing")
    }

    private static func u16(_ b: [UInt8], _ offset: Int) -> Int {
        Int(b[offset]) | Int(b[offset + 1]) << 8
    }

    private static func u32(_ b: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(b[offset]) | UInt32(b[offset + 1]) << 8 | UInt32(b[offset + 2]) << 16 | UInt32(b[offset + 3]) << 24
    }

    private static func u64(_ b: [UInt8], _ offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in (0..<8).reversed() {
            value = value << 8 | UInt64(b[offset + i])
        }
        return value
    }

    private static func le16(_ value: UInt16) -> [UInt8] {
        [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)]
    }

    private static func le32(_ value: UInt32) -> [UInt8] {
        [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF), UInt8((value >> 16) & 0xFF), UInt8((value >> 24) & 0xFF)]
    }
}
