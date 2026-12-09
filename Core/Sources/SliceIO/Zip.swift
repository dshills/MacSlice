import Foundation
import Compression

/// Minimal read-only ZIP reader (stored + deflate entries, no ZIP64, no encryption) — enough for 3MF.
struct ZipArchive {
    struct Entry {
        let name: String
        let method: UInt16
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
    }

    let data: Data
    private(set) var entries: [Entry] = []

    init(data: Data) throws {
        self.data = data
        let n = data.count
        guard n >= 22 else { throw MeshIOError.parse("not a ZIP archive") }
        // Locate the end-of-central-directory record (it may be followed by a comment).
        var eocd = -1
        let lowest = max(0, n - 22 - 65535)
        var i = n - 22
        while i >= lowest {
            if u32(i) == 0x0605_4b50 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { throw MeshIOError.parse("not a ZIP archive") }
        let count = Int(u16(eocd + 10))
        let cdOffset = Int(u32(eocd + 16))
        guard cdOffset != 0xFFFF_FFFF, count != 0xFFFF else { throw MeshIOError.parse("ZIP64 archives are not supported") }
        var off = cdOffset
        for _ in 0..<count {
            guard off + 46 <= n, u32(off) == 0x0201_4b50 else { throw MeshIOError.parse("corrupt ZIP directory") }
            let method = u16(off + 10)
            let csize = Int(u32(off + 20))
            let usize = Int(u32(off + 24))
            let nameLen = Int(u16(off + 28))
            let extraLen = Int(u16(off + 30))
            let commentLen = Int(u16(off + 32))
            let local = Int(u32(off + 42))
            guard off + 46 + nameLen <= n else { throw MeshIOError.parse("corrupt ZIP directory") }
            let name = data.withUnsafeBytes { raw in
                String(decoding: UnsafeRawBufferPointer(rebasing: raw[(off + 46)..<(off + 46 + nameLen)]), as: UTF8.self)
            }
            entries.append(Entry(name: name, method: method, compressedSize: csize, uncompressedSize: usize, localHeaderOffset: local))
            off += 46 + nameLen + extraLen + commentLen
        }
    }

    /// Case-insensitive lookup; a leading "/" is ignored.
    func entry(named name: String) -> Entry? {
        let key = ZipArchive.normalize(name)
        return entries.first { ZipArchive.normalize($0.name) == key }
    }

    static func normalize(_ name: String) -> String {
        var s = name.replacingOccurrences(of: "\\", with: "/").lowercased()
        while s.hasPrefix("/") { s.removeFirst() }
        return s
    }

    func extract(_ e: Entry) throws -> Data {
        let n = data.count
        let off = e.localHeaderOffset
        guard off + 30 <= n, u32(off) == 0x0403_4b50 else { throw MeshIOError.parse("corrupt ZIP entry \(e.name)") }
        let start = off + 30 + Int(u16(off + 26)) + Int(u16(off + 28))
        guard start + e.compressedSize <= n else { throw MeshIOError.parse("truncated ZIP entry \(e.name)") }
        if e.uncompressedSize == 0 { return Data() }
        switch e.method {
        case 0:
            return data.withUnsafeBytes { raw in
                Data(UnsafeRawBufferPointer(rebasing: raw[start..<(start + e.compressedSize)]))
            }
        case 8:
            var out = Data(count: e.uncompressedSize)
            let written = out.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) -> Int in
                data.withUnsafeBytes { (src: UnsafeRawBufferPointer) -> Int in
                    compression_decode_buffer(
                        dst.bindMemory(to: UInt8.self).baseAddress!, e.uncompressedSize,
                        src.bindMemory(to: UInt8.self).baseAddress! + start, e.compressedSize,
                        nil, COMPRESSION_ZLIB)
                }
            }
            guard written == e.uncompressedSize else { throw MeshIOError.parse("could not decompress \(e.name)") }
            return out
        default:
            throw MeshIOError.parse("unsupported ZIP compression method \(e.method)")
        }
    }

    private func u16(_ off: Int) -> UInt16 {
        data.withUnsafeBytes { UInt16(littleEndian: $0.loadUnaligned(fromByteOffset: off, as: UInt16.self)) }
    }

    private func u32(_ off: Int) -> UInt32 {
        data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: off, as: UInt32.self)) }
    }
}

// MARK: - Writer

/// Minimal ZIP writer: stored or deflate entries, CRC-32, central directory. No ZIP64, no encryption.
/// Output is deterministic (fixed timestamps), so identical input gives identical bytes.
struct ZipWriter {
    private struct Record {
        let name: [UInt8]
        let method: UInt16
        let crc: UInt32
        let compressedSize: Int
        let uncompressedSize: Int
        let offset: Int
    }

    private var out = Data()
    private var records: [Record] = []

    /// DOS date/time for 1980-01-01 00:00 — the earliest value the format can express.
    private static let dosTime: UInt16 = 0
    private static let dosDate: UInt16 = 0x0021

    init(capacity: Int = 0) {
        if capacity > 0 { out.reserveCapacity(capacity) }
    }

    /// Adds one file. With `compress` the payload is deflated unless that would make it larger.
    mutating func add(name: String, data: Data, compress: Bool = true) throws {
        try data.withUnsafeBytes { try add(name: name, raw: $0, compress: compress) }
    }

    /// Adds one file from a byte array without copying it into a `Data` first.
    mutating func add(name: String, bytes: [UInt8], compress: Bool = true) throws {
        try bytes.withUnsafeBytes { try add(name: name, raw: $0, compress: compress) }
    }

    private mutating func add(name: String, raw bytes: UnsafeRawBufferPointer, compress: Bool) throws {
        let nameBytes = Array(name.utf8)
        let count = bytes.count
        guard count < 0xFFFF_FFFF, nameBytes.count <= 0xFFFF, records.count < 0xFFFE else {
            throw MeshIOError.parse("\(name) is too large for a ZIP archive")
        }
        let crc = CRC32.checksum(bytes)
        var method: UInt16 = 0
        var payload: Data? = nil
        if compress, count > 64, let packed = ZipWriter.deflate(bytes), packed.count < count {
            method = 8
            payload = packed
        }
        let compressedSize = payload?.count ?? count
        let offset = out.count
        guard offset + compressedSize + nameBytes.count + 30 < 0xFFFF_FFFF else {
            throw MeshIOError.parse("the archive would exceed the 4 GB ZIP limit")
        }
        // Bit 11: the file name is UTF-8.
        let flags: UInt16 = nameBytes.contains { $0 >= 0x80 } ? 0x0800 : 0

        var header = [UInt8]()
        header.reserveCapacity(30 + nameBytes.count)
        ZipWriter.put32(&header, 0x0403_4b50)
        ZipWriter.put16(&header, 20)
        ZipWriter.put16(&header, flags)
        ZipWriter.put16(&header, method)
        ZipWriter.put16(&header, ZipWriter.dosTime)
        ZipWriter.put16(&header, ZipWriter.dosDate)
        ZipWriter.put32(&header, crc)
        ZipWriter.put32(&header, UInt32(compressedSize))
        ZipWriter.put32(&header, UInt32(count))
        ZipWriter.put16(&header, UInt16(nameBytes.count))
        ZipWriter.put16(&header, 0)
        header.append(contentsOf: nameBytes)
        out.append(contentsOf: header)
        if let payload {
            out.append(payload)
        } else if count > 0 {
            out.append(bytes.bindMemory(to: UInt8.self).baseAddress!, count: count)
        }
        records.append(Record(name: nameBytes, method: method, crc: crc, compressedSize: compressedSize,
                              uncompressedSize: count, offset: offset))
    }

    /// Writes the central directory and returns the finished archive. The writer is empty afterwards.
    mutating func finish() -> Data {
        let directoryOffset = out.count
        var dir = [UInt8]()
        for r in records {
            ZipWriter.put32(&dir, 0x0201_4b50)
            ZipWriter.put16(&dir, 20)          // version made by (2.0, MS-DOS attributes)
            ZipWriter.put16(&dir, 20)          // version needed
            ZipWriter.put16(&dir, r.name.contains { $0 >= 0x80 } ? 0x0800 : 0)
            ZipWriter.put16(&dir, r.method)
            ZipWriter.put16(&dir, ZipWriter.dosTime)
            ZipWriter.put16(&dir, ZipWriter.dosDate)
            ZipWriter.put32(&dir, r.crc)
            ZipWriter.put32(&dir, UInt32(r.compressedSize))
            ZipWriter.put32(&dir, UInt32(r.uncompressedSize))
            ZipWriter.put16(&dir, UInt16(r.name.count))
            ZipWriter.put16(&dir, 0)           // extra length
            ZipWriter.put16(&dir, 0)           // comment length
            ZipWriter.put16(&dir, 0)           // disk number
            ZipWriter.put16(&dir, 0)           // internal attributes
            ZipWriter.put32(&dir, 0)           // external attributes
            ZipWriter.put32(&dir, UInt32(r.offset))
            dir.append(contentsOf: r.name)
        }
        let directorySize = dir.count
        ZipWriter.put32(&dir, 0x0605_4b50)
        ZipWriter.put16(&dir, 0)
        ZipWriter.put16(&dir, 0)
        ZipWriter.put16(&dir, UInt16(records.count))
        ZipWriter.put16(&dir, UInt16(records.count))
        ZipWriter.put32(&dir, UInt32(directorySize))
        ZipWriter.put32(&dir, UInt32(directoryOffset))
        ZipWriter.put16(&dir, 0)
        out.append(contentsOf: dir)
        let archive = out
        out = Data()
        records = []
        return archive
    }

    /// Raw deflate stream (what ZIP method 8 stores). Returns nil when the data does not shrink.
    private static func deflate(_ src: UnsafeRawBufferPointer) -> Data? {
        let count = src.count
        guard count > 0, let base = src.bindMemory(to: UInt8.self).baseAddress else { return nil }
        // Anything that needs more room than the input is not worth compressing.
        let capacity = count
        let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        let written = compression_encode_buffer(dst, capacity, base, count, nil, COMPRESSION_ZLIB)
        guard written > 0 else {
            dst.deallocate()
            return nil
        }
        return Data(bytesNoCopy: dst, count: written, deallocator: .custom { p, _ in
            p.assumingMemoryBound(to: UInt8.self).deallocate()
        })
    }

    @inline(__always)
    private static func put16(_ a: inout [UInt8], _ v: UInt16) {
        a.append(UInt8(truncatingIfNeeded: v))
        a.append(UInt8(truncatingIfNeeded: v >> 8))
    }

    @inline(__always)
    private static func put32(_ a: inout [UInt8], _ v: UInt32) {
        a.append(UInt8(truncatingIfNeeded: v))
        a.append(UInt8(truncatingIfNeeded: v >> 8))
        a.append(UInt8(truncatingIfNeeded: v >> 16))
        a.append(UInt8(truncatingIfNeeded: v >> 24))
    }
}

/// CRC-32 (IEEE 802.3, the ZIP polynomial), slicing-by-8.
enum CRC32 {
    /// Eight 256-entry tables, flattened.
    private static let table: [UInt32] = {
        var t = [UInt32](repeating: 0, count: 8 * 256)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 { c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1) }
            t[i] = c
        }
        for i in 0..<256 {
            var c = t[i]
            for k in 1..<8 {
                c = t[Int(c & 0xFF)] ^ (c >> 8)
                t[k * 256 + i] = c
            }
        }
        return t
    }()

    static func checksum(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { checksum($0) }
    }

    static func checksum(_ raw: UnsafeRawBufferPointer) -> UInt32 {
        let n = raw.count
        guard n > 0 else { return 0 }
        return table.withUnsafeBufferPointer { t -> UInt32 in
            var crc: UInt32 = 0xFFFF_FFFF
            var i = 0
            while i + 8 <= n {
                let lo = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: i, as: UInt32.self)) ^ crc
                let hi = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: i + 4, as: UInt32.self))
                crc = t[7 * 256 + Int(lo & 0xFF)] ^ t[6 * 256 + Int((lo >> 8) & 0xFF)]
                    ^ t[5 * 256 + Int((lo >> 16) & 0xFF)] ^ t[4 * 256 + Int(lo >> 24)]
                    ^ t[3 * 256 + Int(hi & 0xFF)] ^ t[2 * 256 + Int((hi >> 8) & 0xFF)]
                    ^ t[1 * 256 + Int((hi >> 16) & 0xFF)] ^ t[Int(hi >> 24)]
                i += 8
            }
            while i < n {
                crc = t[Int((crc ^ UInt32(raw[i])) & 0xFF)] ^ (crc >> 8)
                i += 1
            }
            return crc ^ 0xFFFF_FFFF
        }
    }
}
