import Foundation
import simd
import SliceKit

/// 3MF reader: core spec meshes, components, build items with transforms, units, and the production
/// extension's `p:path` references to objects stored in other model parts (used by Bambu/Orca files).
enum ThreeMFCodec {
    struct Component {
        var path: String?
        var objectID: Int
        var transform: simd_float4x4
    }

    struct Object {
        var name: String?
        var type: String = "model"
        var vertices: [Vec3] = []
        var indices: [UInt32] = []
        var components: [Component] = []
    }

    struct Model {
        var unitScale: Float = 1
        var objects: [Int: Object] = [:]
        var objectOrder: [Int] = []
        var items: [Component] = []
    }

    static func parse(_ data: Data, name: String) throws -> [Mesh] {
        let zip = try ZipArchive(data: data)
        let rootEntry = zip.entry(named: "3D/3dmodel.model")
            ?? zip.entries.first { $0.name.lowercased().hasSuffix(".model") && !$0.name.lowercased().contains("/objects/") }
            ?? zip.entries.first { $0.name.lowercased().hasSuffix(".model") }
        guard let rootEntry else { throw MeshIOError.parse("3MF archive has no 3D model part") }
        let rootPath = ZipArchive.normalize(rootEntry.name)

        var models: [String: Model] = [:]
        func model(at path: String) -> Model? {
            let key = ZipArchive.normalize(path)
            if let m = models[key] { return m }
            guard let entry = zip.entry(named: key), let xml = try? zip.extract(entry) else { return nil }
            let m = parseModel(xml)
            models[key] = m
            return m
        }

        guard let root = model(at: rootPath) else { throw MeshIOError.parse("could not read the 3MF model part") }

        // Appends the geometry of an object (and its components, recursively) in model units.
        func collect(path: String, id: Int, transform: simd_float4x4, depth: Int,
                     vertices: inout [Vec3], indices: inout [UInt32], objectName: inout String?) {
            guard depth < 16, let m = model(at: path), let obj = m.objects[id] else { return }
            if objectName == nil, let n = obj.name, !n.isEmpty { objectName = n }
            if !obj.indices.isEmpty {
                let base = UInt32(vertices.count)
                let scaled = transform * simd_float4x4(scale: Vec3(repeating: m.unitScale / root.unitScale))
                vertices.reserveCapacity(vertices.count + obj.vertices.count)
                for v in obj.vertices { vertices.append(scaled.transformPoint(v)) }
                let count = UInt32(obj.vertices.count)
                indices.reserveCapacity(indices.count + obj.indices.count)
                var i = 0
                while i + 2 < obj.indices.count {
                    let a = obj.indices[i], b = obj.indices[i + 1], c = obj.indices[i + 2]
                    if a < count && b < count && c < count && a != b && b != c && a != c {
                        indices.append(base + a)
                        indices.append(base + b)
                        indices.append(base + c)
                    }
                    i += 3
                }
            }
            for comp in obj.components {
                collect(path: comp.path ?? path, id: comp.objectID, transform: transform * comp.transform,
                        depth: depth + 1, vertices: &vertices, indices: &indices, objectName: &objectName)
            }
        }

        var items = root.items
        if items.isEmpty {
            // No build section: treat every top-level model object as an item.
            var referenced = Set<Int>()
            for obj in root.objects.values {
                for c in obj.components where c.path == nil { referenced.insert(c.objectID) }
            }
            items = root.objectOrder
                .filter { !referenced.contains($0) }
                .map { Component(path: nil, objectID: $0, transform: matrix_identity_float4x4) }
        }

        let unit = simd_float4x4(scale: Vec3(repeating: root.unitScale))
        var built: [(vertices: [Vec3], indices: [UInt32], name: String?)] = []
        for item in items {
            var vertices: [Vec3] = []
            var indices: [UInt32] = []
            var objectName: String? = nil
            collect(path: item.path ?? rootPath, id: item.objectID, transform: unit * item.transform, depth: 0,
                    vertices: &vertices, indices: &indices, objectName: &objectName)
            if !indices.isEmpty { built.append((vertices, indices, objectName)) }
        }
        guard !built.isEmpty else { throw MeshIOError.empty }

        if built.count == 1 {
            return [Mesh(name: name, vertices: built[0].vertices, indices: built[0].indices)]
        }
        return built.enumerated().map { i, b in
            let label = (b.name?.isEmpty == false) ? b.name! : "\(name) \(i + 1)"
            return Mesh(name: label, vertices: b.vertices, indices: b.indices)
        }
    }

    // MARK: - XML

    private static func parseModel(_ xml: Data) -> Model {
        var model = Model()
        let bytes = nulTerminatedBytes(xml)
        let n = bytes.count - 1
        bytes.withUnsafeBufferPointer { buf in
            let p = buf.baseAddress!
            var s = XMLScanner(p: p, n: n)
            var current: Object? = nil
            var curVerts: [Vec3] = []
            var curIdx: [UInt32] = []
            var currentID = 0
            var inBuild = false
            while s.next() {
                if s.isEnd {
                    if s.nameIs("object"), var obj = current {
                        obj.vertices = curVerts
                        obj.indices = curIdx
                        curVerts = []
                        curIdx = []
                        if model.objects[currentID] == nil { model.objectOrder.append(currentID) }
                        model.objects[currentID] = obj
                        current = nil
                    } else if s.nameIs("build") {
                        inBuild = false
                    }
                    continue
                }
                if s.nameIs("vertex") {
                    guard current != nil else { continue }
                    let x = s.double("x") ?? 0, y = s.double("y") ?? 0, z = s.double("z") ?? 0
                    curVerts.append(Vec3(Float(x), Float(y), Float(z)))
                } else if s.nameIs("triangle") {
                    guard current != nil, let a = s.int("v1"), let b = s.int("v2"), let c = s.int("v3"),
                          a >= 0, b >= 0, c >= 0 else { continue }
                    curIdx.append(UInt32(truncatingIfNeeded: a))
                    curIdx.append(UInt32(truncatingIfNeeded: b))
                    curIdx.append(UInt32(truncatingIfNeeded: c))
                } else if s.nameIs("object") {
                    var obj = Object()
                    obj.name = s.string("name")
                    obj.type = s.string("type") ?? "model"
                    currentID = s.int("id") ?? 0
                    if s.selfClosing {
                        if model.objects[currentID] == nil { model.objectOrder.append(currentID) }
                        model.objects[currentID] = obj
                    } else {
                        current = obj
                    }
                } else if s.nameIs("component") {
                    guard current != nil, let id = s.int("objectid") else { continue }
                    current!.components.append(Component(path: s.string("path"), objectID: id, transform: s.transform("transform")))
                } else if s.nameIs("item") {
                    guard inBuild, let id = s.int("objectid") else { continue }
                    model.items.append(Component(path: s.string("path"), objectID: id, transform: s.transform("transform")))
                } else if s.nameIs("build") {
                    inBuild = !s.selfClosing
                } else if s.nameIs("model") {
                    switch (s.string("unit") ?? "millimeter").lowercased() {
                    case "micron": model.unitScale = 0.001
                    case "centimeter": model.unitScale = 10
                    case "inch": model.unitScale = 25.4
                    case "foot": model.unitScale = 304.8
                    case "meter": model.unitScale = 1000
                    default: model.unitScale = 1
                    }
                }
            }
        }
        return model
    }
}

/// Small forward-only XML tokenizer over a NUL-terminated UTF-8 buffer. Reports start/end tags with
/// attribute byte ranges; text content is ignored (3MF keeps all data in attributes).
struct XMLScanner {
    let p: UnsafePointer<UInt8>
    let n: Int
    var i = 0
    /// Local name (namespace prefix stripped) of the current tag.
    var nameStart = 0
    var nameEnd = 0
    var isEnd = false
    var selfClosing = false
    var attrs: [(ns: Int, ne: Int, vs: Int, ve: Int)] = []

    init(p: UnsafePointer<UInt8>, n: Int) {
        self.p = p
        self.n = n
        attrs.reserveCapacity(8)
    }

    mutating func next() -> Bool {
        while i < n {
            guard let lt = memchr(p + i, 0x3C, n - i) else { i = n; return false }
            i = p.distance(to: lt.assumingMemoryBound(to: UInt8.self)) + 1
            guard i < n else { return false }
            let c = p[i]
            if c == 0x3F { // <? ... ?>
                while i + 1 < n && !(p[i] == 0x3F && p[i + 1] == 0x3E) { i += 1 }
                i = min(n, i + 2)
                continue
            }
            if c == 0x21 { // <!-- --> , <![CDATA[ ]]> , <!DOCTYPE >
                if i + 2 < n && p[i + 1] == 0x2D && p[i + 2] == 0x2D {
                    i += 3
                    while i + 2 < n && !(p[i] == 0x2D && p[i + 1] == 0x2D && p[i + 2] == 0x3E) { i += 1 }
                    i = min(n, i + 3)
                } else if i + 7 < n && p[i + 1] == 0x5B {
                    while i + 2 < n && !(p[i] == 0x5D && p[i + 1] == 0x5D && p[i + 2] == 0x3E) { i += 1 }
                    i = min(n, i + 3)
                } else {
                    while i < n && p[i] != 0x3E { i += 1 }
                    i = min(n, i + 1)
                }
                continue
            }
            attrs.removeAll(keepingCapacity: true)
            selfClosing = false
            if c == 0x2F { // </name>
                isEnd = true
                i += 1
                readName()
                while i < n && p[i] != 0x3E { i += 1 }
                i = min(n, i + 1)
                return true
            }
            isEnd = false
            readName()
            while i < n {
                while i < n && isSpaceByte(p[i]) { i += 1 }
                guard i < n else { break }
                let ch = p[i]
                if ch == 0x3E { i += 1; break }
                if ch == 0x2F { selfClosing = true; i += 1; continue }
                let ns = i
                while i < n && p[i] != 0x3D && p[i] != 0x3E && p[i] != 0x2F && !isSpaceByte(p[i]) { i += 1 }
                let ne = i
                while i < n && isSpaceByte(p[i]) { i += 1 }
                if i < n && p[i] == 0x3D {
                    i += 1
                    while i < n && isSpaceByte(p[i]) { i += 1 }
                    if i < n && (p[i] == 0x22 || p[i] == 0x27) {
                        let q = p[i]
                        i += 1
                        let vs = i
                        while i < n && p[i] != q { i += 1 }
                        attrs.append((ns, ne, vs, i))
                        if i < n { i += 1 }
                    }
                } else if ne == ns {
                    i += 1 // malformed input: always make progress
                }
            }
            return true
        }
        return false
    }

    private mutating func readName() {
        nameStart = i
        while i < n && p[i] != 0x3E && p[i] != 0x2F && !isSpaceByte(p[i]) {
            if p[i] == 0x3A { nameStart = i + 1 } // strip namespace prefix
            i += 1
        }
        nameEnd = i
    }

    @inline(__always)
    private func equals(_ start: Int, _ end: Int, _ s: StaticString) -> Bool {
        end - start == s.utf8CodeUnitCount && memcmp(p + start, s.utf8Start, s.utf8CodeUnitCount) == 0
    }

    @inline(__always)
    func nameIs(_ s: StaticString) -> Bool {
        equals(nameStart, nameEnd, s)
    }

    /// Finds an attribute by local name (any namespace prefix).
    @inline(__always)
    private func find(_ s: StaticString) -> (vs: Int, ve: Int)? {
        for a in attrs {
            if equals(a.ns, a.ne, s) { return (a.vs, a.ve) }
        }
        let len = s.utf8CodeUnitCount
        for a in attrs where a.ne - a.ns > len + 1 {
            let start = a.ne - len
            if p[start - 1] == 0x3A && equals(start, a.ne, s) { return (a.vs, a.ve) }
        }
        return nil
    }

    func double(_ s: StaticString) -> Double? {
        guard let r = find(s) else { return nil }
        var j = r.vs
        guard let v = parseDouble(p, &j), j <= r.ve else { return nil }
        return v
    }

    func int(_ s: StaticString) -> Int? {
        guard let r = find(s) else { return nil }
        var j = r.vs
        while j < r.ve && isSpaceByte(p[j]) { j += 1 }
        var neg = false
        if j < r.ve && p[j] == 0x2D { neg = true; j += 1 }
        var value = 0
        var digits = 0
        while j < r.ve && p[j] >= 0x30 && p[j] <= 0x39 {
            value = value &* 10 &+ Int(p[j] - 0x30)
            digits += 1
            j += 1
        }
        return digits > 0 ? (neg ? -value : value) : nil
    }

    func string(_ s: StaticString) -> String? {
        guard let r = find(s) else { return nil }
        var text = String(decoding: UnsafeBufferPointer(start: p + r.vs, count: r.ve - r.vs), as: UTF8.self)
        if text.contains("&") {
            text = text.replacingOccurrences(of: "&lt;", with: "<")
                .replacingOccurrences(of: "&gt;", with: ">")
                .replacingOccurrences(of: "&quot;", with: "\"")
                .replacingOccurrences(of: "&apos;", with: "'")
                .replacingOccurrences(of: "&amp;", with: "&")
        }
        return text
    }

    /// 3MF affine transform: 12 numbers, row-major 4×3 for row vectors.
    func transform(_ s: StaticString) -> simd_float4x4 {
        guard let r = find(s) else { return matrix_identity_float4x4 }
        var v: [Float] = []
        v.reserveCapacity(12)
        var j = r.vs
        while v.count < 12, j < r.ve, let d = parseDouble(p, &j), j <= r.ve {
            v.append(Float(d))
        }
        guard v.count == 12 else { return matrix_identity_float4x4 }
        return simd_float4x4(columns: (
            SIMD4<Float>(v[0], v[1], v[2], 0),
            SIMD4<Float>(v[3], v[4], v[5], 0),
            SIMD4<Float>(v[6], v[7], v[8], 0),
            SIMD4<Float>(v[9], v[10], v[11], 1)))
    }
}
