import Foundation
import simd
import SliceKit

public enum MeshIOError: Error, LocalizedError {
    case unsupportedFormat(String)
    case parse(String)
    case empty

    public var errorDescription: String? {
        switch self {
        case .unsupportedFormat(let ext): return "Unsupported file format: \(ext)"
        case .parse(let why): return "Could not read the model: \(why)"
        case .empty: return "The file contains no geometry."
        }
    }
}

public enum MeshIO {
    /// Lower-case file extensions that `load` understands.
    public static let supportedExtensions = ["stl", "obj", "3mf"]

    /// Loads every object in the file. Meshes are returned in file coordinates (not centred), welded,
    /// and named after the file (plus an index/object name when the file holds several).
    public static func load(url: URL) throws -> [Mesh] {
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            throw MeshIOError.parse(error.localizedDescription)
        }
        return try load(data: data, fileExtension: url.pathExtension,
                        name: url.deletingPathExtension().lastPathComponent)
    }

    public static func load(data: Data, fileExtension: String, name: String) throws -> [Mesh] {
        let ext = fileExtension.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        let meshes: [Mesh]
        switch ext {
        case "stl": meshes = [try STLCodec.parse(data, name: name)]
        case "obj": meshes = [try OBJCodec.parse(data, name: name)]
        case "3mf": meshes = try ThreeMFCodec.parse(data, name: name)
        default: throw MeshIOError.unsupportedFormat(ext.isEmpty ? "(none)" : ext)
        }
        let nonEmpty = meshes.filter { $0.triangleCount > 0 }
        guard !nonEmpty.isEmpty else { throw MeshIOError.empty }
        return nonEmpty
    }

    /// Binary STL containing all meshes merged.
    public static func stlData(for meshes: [Mesh]) -> Data {
        STLCodec.binaryData(for: meshes)
    }
}

// MARK: - Shared byte helpers

/// Copies `data` into a NUL-terminated byte array so C number parsers can run on it safely.
func nulTerminatedBytes(_ data: Data) -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: data.count + 1)
    bytes.withUnsafeMutableBytes { dst in
        data.copyBytes(to: dst.bindMemory(to: UInt8.self).baseAddress!, count: data.count)
    }
    return bytes
}

@inline(__always)
func isSpaceByte(_ c: UInt8) -> Bool {
    c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D || c == 0x0B || c == 0x0C
}

/// Parses a floating-point number at `p[i]` (skipping leading whitespace), advancing `i` past it.
/// Returns nil when no number is present.
@inline(__always)
func parseDouble(_ p: UnsafePointer<UInt8>, _ i: inout Int) -> Double? {
    let start = UnsafeRawPointer(p + i).assumingMemoryBound(to: CChar.self)
    var end: UnsafeMutablePointer<CChar>? = nil
    let v = strtod(start, &end)
    guard let e = end, e != UnsafeMutablePointer(mutating: start) else { return nil }
    i += start.distance(to: UnsafePointer(e))
    return v
}

// MARK: - STL

enum STLCodec {
    static func parse(_ data: Data, name: String) throws -> Mesh {
        guard data.count >= 15 else { throw MeshIOError.parse("STL file is too short") }
        if data.count >= 84 {
            let declared = data.withUnsafeBytes { raw in
                Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 80, as: UInt32.self)))
            }
            // An exact size match is the only reliable binary test: many binary files start with "solid".
            if 84 + declared * 50 == data.count {
                return parseBinary(data, triangles: declared, name: name)
            }
        }
        if looksASCII(data) {
            let mesh = parseASCII(data, name: name)
            if mesh.triangleCount > 0 { return mesh }
        }
        guard data.count >= 84 else { throw MeshIOError.parse("STL file is truncated") }
        let declared = data.withUnsafeBytes { raw in
            Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 80, as: UInt32.self)))
        }
        let available = (data.count - 84) / 50
        let n = min(declared, available)
        guard n > 0 else { throw MeshIOError.parse("STL file contains no triangles") }
        return parseBinary(data, triangles: n, name: name)
    }

    private static func looksASCII(_ data: Data) -> Bool {
        let head = data.prefix(1024)
        guard let text = String(data: head, encoding: .ascii)?.lowercased() else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("solid") && (text.contains("facet") || text.contains("endsolid") || data.count < 84)
    }

    private static func parseBinary(_ data: Data, triangles n: Int, name: String) -> Mesh {
        var soup = [Vec3](repeating: .zero, count: n * 3)
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            soup.withUnsafeMutableBufferPointer { out in
                var off = 84 + 12 // skip header, count and the first facet normal
                for t in 0..<n {
                    var ok = true
                    for k in 0..<3 {
                        let b = off + k * 12
                        let x = Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: b, as: UInt32.self)))
                        let y = Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: b + 4, as: UInt32.self)))
                        let z = Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: b + 8, as: UInt32.self)))
                        if !(x.isFinite && y.isFinite && z.isFinite) { ok = false }
                        out[t * 3 + k] = Vec3(x, y, z)
                    }
                    if !ok {
                        // Collapse corrupt facets so welding discards them.
                        out[t * 3] = .zero
                        out[t * 3 + 1] = .zero
                        out[t * 3 + 2] = .zero
                    }
                    off += 50
                }
            }
        }
        return Mesh.welded(triangleSoup: soup, name: name)
    }

    private static func parseASCII(_ data: Data, name: String) -> Mesh {
        let bytes = nulTerminatedBytes(data)
        let n = bytes.count - 1
        var soup: [Vec3] = []
        soup.reserveCapacity(n / 60)
        bytes.withUnsafeBufferPointer { buf in
            let p = buf.baseAddress!
            var i = 0
            while i < n {
                while i < n && isSpaceByte(p[i]) { i += 1 }
                let start = i
                while i < n && !isSpaceByte(p[i]) { i += 1 }
                if i - start == 6,
                   p[start] | 0x20 == 0x76, p[start + 1] | 0x20 == 0x65, p[start + 2] | 0x20 == 0x72,
                   p[start + 3] | 0x20 == 0x74, p[start + 4] | 0x20 == 0x65, p[start + 5] | 0x20 == 0x78 {
                    guard let x = parseDouble(p, &i), let y = parseDouble(p, &i), let z = parseDouble(p, &i) else { continue }
                    soup.append(Vec3(Float(x), Float(y), Float(z)))
                }
            }
        }
        soup.removeLast(soup.count % 3)
        return Mesh.welded(triangleSoup: soup, name: name)
    }

    static func binaryData(for meshes: [Mesh]) -> Data {
        let total = meshes.reduce(0) { $0 + $1.triangleCount }
        var bytes = [UInt8](repeating: 0, count: 84 + total * 50)
        let header = Array("MacSlice binary STL".utf8)
        for (i, b) in header.enumerated() { bytes[i] = b }
        bytes.withUnsafeMutableBytes { raw in
            raw.storeBytes(of: UInt32(total).littleEndian, toByteOffset: 80, as: UInt32.self)
            var off = 84
            for mesh in meshes {
                for t in 0..<mesh.triangleCount {
                    let (a, b, c) = mesh.triangle(t)
                    var nrm = simd_cross(b - a, c - a)
                    let len = simd_length(nrm)
                    nrm = len > 0 ? nrm / len : .zero
                    for v in [nrm, a, b, c] {
                        raw.storeBytes(of: v.x.bitPattern.littleEndian, toByteOffset: off, as: UInt32.self)
                        raw.storeBytes(of: v.y.bitPattern.littleEndian, toByteOffset: off + 4, as: UInt32.self)
                        raw.storeBytes(of: v.z.bitPattern.littleEndian, toByteOffset: off + 8, as: UInt32.self)
                        off += 12
                    }
                    off += 2
                }
            }
        }
        return Data(bytes)
    }
}

// MARK: - OBJ

enum OBJCodec {
    static func parse(_ data: Data, name: String) throws -> Mesh {
        let bytes = nulTerminatedBytes(data)
        let n = bytes.count - 1
        var verts: [Vec3] = []
        var soup: [Vec3] = []
        var face: [Int] = []
        bytes.withUnsafeBufferPointer { buf in
            let p = buf.baseAddress!
            var i = 0
            while i < n {
                // Start of a line.
                while i < n && (p[i] == 0x20 || p[i] == 0x09) { i += 1 }
                if i + 1 < n && p[i] == 0x76 /* v */ && (p[i + 1] == 0x20 || p[i + 1] == 0x09) {
                    i += 1
                    let lineEnd = endOfLine(p, i, n)
                    var j = i
                    if let x = parseDouble(p, &j), j <= lineEnd,
                       let y = parseDouble(p, &j), j <= lineEnd,
                       let z = parseDouble(p, &j), j <= lineEnd {
                        verts.append(Vec3(Float(x), Float(y), Float(z)))
                    } else {
                        verts.append(.zero) // keep indices aligned
                    }
                    i = lineEnd
                } else if i + 1 < n && p[i] == 0x66 /* f */ && (p[i + 1] == 0x20 || p[i + 1] == 0x09) {
                    i += 1
                    face.removeAll(keepingCapacity: true)
                    while i < n && p[i] != 0x0A && p[i] != 0x0D {
                        while i < n && (p[i] == 0x20 || p[i] == 0x09) { i += 1 }
                        if i >= n || p[i] == 0x0A || p[i] == 0x0D { break }
                        var neg = false
                        if p[i] == 0x2D { neg = true; i += 1 } else if p[i] == 0x2B { i += 1 }
                        var value = 0
                        var digits = 0
                        while i < n && p[i] >= 0x30 && p[i] <= 0x39 {
                            value = value &* 10 &+ Int(p[i] - 0x30)
                            digits += 1
                            i += 1
                        }
                        // Skip texture / normal references.
                        while i < n && !isSpaceByte(p[i]) { i += 1 }
                        guard digits > 0 else { continue }
                        let idx = neg ? verts.count - value : value - 1
                        if idx >= 0 && idx < verts.count { face.append(idx) }
                    }
                    if face.count >= 3 {
                        for k in 1..<(face.count - 1) {
                            soup.append(verts[face[0]])
                            soup.append(verts[face[k]])
                            soup.append(verts[face[k + 1]])
                        }
                    }
                }
                i = endOfLine(p, i, n)
                while i < n && (p[i] == 0x0A || p[i] == 0x0D) { i += 1 }
            }
        }
        guard !soup.isEmpty else {
            throw verts.isEmpty ? MeshIOError.empty : MeshIOError.parse("OBJ file has vertices but no faces")
        }
        return Mesh.welded(triangleSoup: soup, name: name)
    }

    @inline(__always)
    private static func endOfLine(_ p: UnsafePointer<UInt8>, _ from: Int, _ n: Int) -> Int {
        var i = from
        while i < n && p[i] != 0x0A && p[i] != 0x0D { i += 1 }
        return i
    }
}
