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
