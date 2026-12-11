import Foundation
import Metal
import CoreGraphics
import simd
import SliceKit

/// Everything needed to draw one frame. Value type so the same renderer serves the view and offscreen snapshots.
struct SceneState {
    var bed = BedConfig(width: 220, depth: 220, height: 250)
    var objects: [RenderObject] = []
    var mode: ViewportMode = .prepare
    var overhangEnabled = false
    var overhangAngle: Float = 45
    var camera = OrbitCamera()
    var toolpath: ToolpathBuffers?
    var layerRange: ClosedRange<Int>?
    var topProgress: Float = 1
    var visibleFeatures: Set<FeatureType> = Set(FeatureType.allCases.filter { $0.isExtrusion })
    var colorMode: ToolpathColorMode = .feature
    var isDark = false
    /// Linear RGB.
    var selectionColor = SIMD3<Float>(0.003, 0.235, 1.0)
    var backingScale: Float = 2
    /// Linear RGB per filament slot for the `.filament` colour mode (empty = built-in palette).
    var toolColors: [SIMD3<Float>] = []
    /// Brush cursor drawn on the hovered model while a paint tool is active.
    var brush: BrushCursor?
    /// Paint layer shown where a triangle carries both support and seam paint.
    var paintLayerOnTop: MeshPaint.Layer = .support

    struct BrushCursor: Equatable {
        var objectID: UUID
        var center: Vec3
        var radius: Float
        /// sRGB.
        var color: SIMD3<Float>
    }

    var sceneBounds: BoundingBox {
        var b = BoundingBox(min: Vec3(-12, -12, -1), max: Vec3(bed.width + 12, bed.depth + 12, bed.height))
        if mode == .prepare {
            for o in objects { b = b.union(o.mesh.bounds.transformed(by: o.transform)) }
        } else if let t = toolpath {
            b = b.union(t.bounds)
        }
        return b
    }

    func projection(aspect: Float) -> simd_float4x4 {
        let eye = camera.eye
        let fwd = camera.forward
        var maxD: Float = 0
        for c in sceneBounds.corners { maxD = max(maxD, simd_dot(c - eye, fwd)) }
        let far = max(maxD * 1.15 + 20, camera.distance * 1.5 + 50)
        let near = max(0.05, min(camera.distance * 0.03, far * 0.01))
        return OrbitCamera.perspective(fovY: camera.fovY, aspect: aspect, near: near, far: far)
    }

    func viewProjection(aspect: Float) -> simd_float4x4 {
        projection(aspect: aspect) * camera.viewMatrix()
    }

    func ray(atNDC ndc: SIMD2<Float>, aspect: Float) -> Ray {
        let inv = viewProjection(aspect: aspect).inverse
        let p0 = inv * SIMD4<Float>(ndc.x, ndc.y, 0, 1)
        let p1 = inv * SIMD4<Float>(ndc.x, ndc.y, 1, 1)
        let a = Vec3(p0.x, p0.y, p0.z) / p0.w
        let b = Vec3(p1.x, p1.y, p1.z) / p1.w
        return Ray(origin: a, direction: simd_normalize(b - a))
    }
}

final class MetalRenderer {
    static let colorFormat: MTLPixelFormat = .bgra8Unorm_srgb
    static let depthFormat: MTLPixelFormat = .depth32Float_stencil8
    static let sampleCount = 4

    let device: MTLDevice
    let queue: MTLCommandQueue

    private let bgPipeline: MTLRenderPipelineState
    private let bedPipeline: MTLRenderPipelineState
    private let meshPipeline: MTLRenderPipelineState
    private let shadowPipeline: MTLRenderPipelineState
    private let maskPipeline: MTLRenderPipelineState
    private let colorPipeline: MTLRenderPipelineState
    private let toolpathPipeline: MTLRenderPipelineState
    private let outlinePipeline: MTLRenderPipelineState
    private let helperPipeline: MTLRenderPipelineState
    private let helperMaskPipeline: MTLRenderPipelineState
    private let helperOutlinePipeline: MTLRenderPipelineState

    private let dsNone: MTLDepthStencilState
    private let dsDefault: MTLDepthStencilState
    private let dsNoWrite: MTLDepthStencilState
    private let dsBed: MTLDepthStencilState
    private let dsShadow: MTLDepthStencilState

    private let prismVertices: MTLBuffer
    private let prismIndices: MTLBuffer
    private let prismIndexCount: Int
    private let axesBuffer: MTLBuffer
    private let axesCount: Int
    private let nozzleBuffer: MTLBuffer
    private let nozzleCount: Int
    private var volumeBuffer: MTLBuffer?
    private var volumeCount = 0
    private var volumeKey: (BedConfig, Bool)?
    private var areasBuffer: MTLBuffer?
    private var areasCount = 0
    private var areasKey: BedConfig?

    private struct MeshGPU {
        let mesh: Mesh
        let buffer: MTLBuffer?
        let vertexCount: Int
    }
    private var meshCache: [ObjectIdentifier: MeshGPU] = [:]
    private var maskTexture: MTLTexture?
    private var helperMaskTexture: MTLTexture?

    /// Per-object paint marks on the GPU: one byte per triangle (support in bits 0–1, seam in bits 4–5).
    private struct PaintGPU {
        let support: [UInt8]
        let seam: [UInt8]
        let buffer: MTLBuffer
    }
    private var paintCache: [UUID: PaintGPU] = [:]
    private let dummyPaint: MTLBuffer

    init?(device: MTLDevice) {
        guard let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.queue = queue
        do {
            let lib = try device.makeLibrary(source: ShaderSource.source, options: nil)

            let meshVD = MTLVertexDescriptor()
            meshVD.attributes[0].format = .float3
            meshVD.attributes[0].offset = 0
            meshVD.attributes[0].bufferIndex = 0
            meshVD.attributes[1].format = .int1010102Normalized
            meshVD.attributes[1].offset = 12
            meshVD.attributes[1].bufferIndex = 0
            meshVD.attributes[2].format = .int1010102Normalized
            meshVD.attributes[2].offset = 16
            meshVD.attributes[2].bufferIndex = 0
            meshVD.layouts[0].stride = MeshVertexBuilder.stride

            let colorVD = MTLVertexDescriptor()
            colorVD.attributes[0].format = .float3
            colorVD.attributes[0].offset = 0
            colorVD.attributes[0].bufferIndex = 0
            colorVD.attributes[1].format = .float4
            colorVD.attributes[1].offset = 16
            colorVD.attributes[1].bufferIndex = 0
            colorVD.layouts[0].stride = MemoryLayout<ColorVertex>.stride

            func pipeline(_ label: String, _ vs: String, _ fs: String, vd: MTLVertexDescriptor? = nil,
                          blend: Bool = false, maskFormat: MTLPixelFormat? = nil) throws -> MTLRenderPipelineState {
                let d = MTLRenderPipelineDescriptor()
                d.label = label
                d.vertexFunction = lib.makeFunction(name: vs)
                d.fragmentFunction = lib.makeFunction(name: fs)
                d.vertexDescriptor = vd
                if let maskFormat {
                    d.colorAttachments[0].pixelFormat = maskFormat
                    d.rasterSampleCount = 1
                } else {
                    d.colorAttachments[0].pixelFormat = MetalRenderer.colorFormat
                    d.depthAttachmentPixelFormat = MetalRenderer.depthFormat
                    d.stencilAttachmentPixelFormat = MetalRenderer.depthFormat
                    d.rasterSampleCount = MetalRenderer.sampleCount
                }
                if blend {
                    let a = d.colorAttachments[0]!
                    a.isBlendingEnabled = true
                    a.rgbBlendOperation = .add
                    a.alphaBlendOperation = .add
                    a.sourceRGBBlendFactor = .sourceAlpha
                    a.destinationRGBBlendFactor = .oneMinusSourceAlpha
                    a.sourceAlphaBlendFactor = .one
                    a.destinationAlphaBlendFactor = .oneMinusSourceAlpha
                }
                return try device.makeRenderPipelineState(descriptor: d)
            }

            bgPipeline = try pipeline("bg", "bg_vertex", "bg_fragment")
            bedPipeline = try pipeline("bed", "bed_vertex", "bed_fragment", blend: true)
            meshPipeline = try pipeline("mesh", "mesh_vertex", "mesh_fragment", vd: meshVD)
            shadowPipeline = try pipeline("shadow", "shadow_vertex", "shadow_fragment", vd: meshVD, blend: true)
            maskPipeline = try pipeline("mask", "mesh_vertex", "mask_fragment", vd: meshVD, maskFormat: .r8Unorm)
            colorPipeline = try pipeline("color", "color_vertex", "color_fragment", vd: colorVD, blend: true)
            toolpathPipeline = try pipeline("toolpath", "tp_vertex", "tp_fragment")
            outlinePipeline = try pipeline("outline", "bg_vertex", "outline_fragment", blend: true)
            helperPipeline = try pipeline("helper", "mesh_vertex", "mesh_fragment", vd: meshVD, blend: true)
            helperMaskPipeline = try pipeline("helper mask", "mesh_vertex", "helper_mask_fragment", vd: meshVD,
                                              maskFormat: .rgba8Unorm)
            helperOutlinePipeline = try pipeline("helper outline", "bg_vertex", "helper_outline_fragment", blend: true)
        } catch {
            NSLog("SliceRender: shader/pipeline setup failed: \(error)")
            return nil
        }

        func depthState(compare: MTLCompareFunction, write: Bool, stencil: MTLStencilDescriptor? = nil) -> MTLDepthStencilState? {
            let d = MTLDepthStencilDescriptor()
            d.depthCompareFunction = compare
            d.isDepthWriteEnabled = write
            if let stencil {
                d.frontFaceStencil = stencil
                d.backFaceStencil = stencil
            }
            return device.makeDepthStencilState(descriptor: d)
        }
        let bedStencil = MTLStencilDescriptor()
        bedStencil.stencilCompareFunction = .always
        bedStencil.depthStencilPassOperation = .replace
        let shadowStencil = MTLStencilDescriptor()
        shadowStencil.stencilCompareFunction = .equal
        shadowStencil.depthStencilPassOperation = .incrementClamp
        guard let none = depthState(compare: .always, write: false),
              let def = depthState(compare: .less, write: true),
              let noWrite = depthState(compare: .lessEqual, write: false),
              let bed = depthState(compare: .less, write: true, stencil: bedStencil),
              let shadow = depthState(compare: .lessEqual, write: false, stencil: shadowStencil)
        else { return nil }
        dsNone = none
        dsDefault = def
        dsNoWrite = noWrite
        dsBed = bed
        dsShadow = shadow

        let prism = HelperGeometry.prismTemplate()
        let axes = HelperGeometry.axes()
        let nozzle = HelperGeometry.nozzle()
        guard let pv = device.makeBuffer(bytes: prism.vertices, length: prism.vertices.count * 16, options: .storageModeShared),
              let pi = device.makeBuffer(bytes: prism.indices, length: prism.indices.count * 2, options: .storageModeShared),
              let ab = device.makeBuffer(bytes: axes, length: axes.count * MemoryLayout<ColorVertex>.stride, options: .storageModeShared),
              let nb = device.makeBuffer(bytes: nozzle, length: nozzle.count * MemoryLayout<ColorVertex>.stride, options: .storageModeShared),
              let dp = device.makeBuffer(length: 16, options: .storageModeShared)
        else { return nil }
        dummyPaint = dp
        prismVertices = pv
        prismIndices = pi
        prismIndexCount = prism.indices.count
        axesBuffer = ab
        axesCount = axes.count
        nozzleBuffer = nb
        nozzleCount = nozzle.count
    }

    // MARK: Mesh cache

    /// Drops GPU buffers for meshes that are no longer in the scene.
    func pruneMeshCache(keeping objects: [RenderObject]) {
        let live = Set(objects.map { ObjectIdentifier($0.mesh) })
        meshCache = meshCache.filter { live.contains($0.key) }
        if !paintCache.isEmpty {
            let ids = Set(objects.map(\.id))
            paintCache = paintCache.filter { ids.contains($0.key) }
        }
    }

    private static func sameBytes(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        if a.isEmpty { return true }
        return a.withUnsafeBytes { pa in
            b.withUnsafeBytes { pb in
                pa.baseAddress == pb.baseAddress || memcmp(pa.baseAddress!, pb.baseAddress!, a.count) == 0
            }
        }
    }

    /// GPU copy of an object's paint marks, rebuilt only when the marks change. Nil when nothing is painted.
    private func paintBuffer(for o: RenderObject) -> MTLBuffer? {
        let n = o.mesh.triangleCount
        let support = o.paint.support.count == n ? o.paint.support : []
        let seam = o.paint.seam.count == n ? o.paint.seam : []
        guard n > 0, !(support.isEmpty && seam.isEmpty) else {
            if paintCache[o.id] != nil { paintCache[o.id] = nil }
            return nil
        }
        let cached = paintCache[o.id]
        if let cached, cached.buffer.length >= n,
           MetalRenderer.sameBytes(cached.support, support), MetalRenderer.sameBytes(cached.seam, seam) {
            return cached.buffer
        }
        let buffer: MTLBuffer
        if let cached, cached.buffer.length >= n {
            buffer = cached.buffer
        } else if let b = device.makeBuffer(length: max(n, 16), options: .storageModeShared) {
            b.label = "Paint marks"
            buffer = b
        } else {
            return nil
        }
        let dst = buffer.contents().bindMemory(to: UInt8.self, capacity: n)
        support.withUnsafeBufferPointer { sp in
            seam.withUnsafeBufferPointer { se in
                switch (sp.count == n, se.count == n) {
                case (true, true):
                    for i in 0..<n { dst[i] = (sp[i] & 3) | ((se[i] & 3) << 4) }
                case (true, false):
                    for i in 0..<n { dst[i] = sp[i] & 3 }
                case (false, true):
                    for i in 0..<n { dst[i] = (se[i] & 3) << 4 }
                default:
                    break
                }
            }
        }
        paintCache[o.id] = PaintGPU(support: support, seam: seam, buffer: buffer)
        return buffer
    }

    private func gpuMesh(for mesh: Mesh) -> MeshGPU {
        let key = ObjectIdentifier(mesh)
        if let m = meshCache[key] { return m }
        let built = MeshVertexBuilder.build(mesh: mesh)
        defer { built.bytes.deallocate() }
        var buffer: MTLBuffer?
        if built.vertexCount > 0 {
            buffer = device.makeBuffer(bytes: built.bytes, length: built.vertexCount * MeshVertexBuilder.stride,
                                       options: .storageModeShared)
            buffer?.label = "Mesh \(mesh.name)"
        }
        let m = MeshGPU(mesh: mesh, buffer: buffer, vertexCount: built.vertexCount)
        meshCache[key] = m
        return m
    }

    // MARK: Uniforms

    private func frameUniforms(scene: SceneState, pixelSize: (Int, Int)) -> [SIMD4<Float>] {
        let w = Float(max(pixelSize.0, 1)), h = Float(max(pixelSize.1, 1))
        let aspect = w / h
        let cam = scene.camera
        let view = cam.viewMatrix()
        let vp = scene.projection(aspect: aspect) * view
        let eye = cam.eye
        let right = cam.right, up = cam.up, back = -cam.forward
        let key = simd_normalize(-right * 0.45 + up * 0.62 + back * 0.64)
        let fill = simd_normalize(right * 0.80 + up * 0.12 + back * 0.55)

        func lin(_ r: Float, _ g: Float, _ b: Float) -> SIMD4<Float> {
            let c = srgbToLinear(SIMD3(r, g, b))
            return SIMD4(c.x, c.y, c.z, 1)
        }
        // Lathe viewport backdrop: a radial wash from `bgTop` at the centre to `bgBottom` at the edges
        // (#1B2029 → #12151B on Architectural Slate, #FAFBFD → #EEF1F5 on Swiss Drafting Paper).
        let bgTop = scene.isDark ? lin(0.106, 0.125, 0.161) : lin(0.980, 0.984, 0.992)
        let bgBottom = scene.isDark ? lin(0.071, 0.082, 0.106) : lin(0.933, 0.945, 0.961)
        let bedColor = scene.isDark ? lin(0.125, 0.146, 0.186) : lin(1.000, 1.000, 1.000)
        let gridColor = scene.isDark ? lin(0.215, 0.248, 0.305) : lin(0.800, 0.830, 0.875)

        var u: [SIMD4<Float>] = []
        u.reserveCapacity(64)
        u += [vp.columns.0, vp.columns.1, vp.columns.2, vp.columns.3]
        u += [view.columns.0, view.columns.1, view.columns.2, view.columns.3]
        u.append(SIMD4(eye.x, eye.y, eye.z, 1))
        u.append(SIMD4(w, h, 1 / w, 1 / h))
        u.append(SIMD4(key.x, key.y, key.z, 0))
        u.append(SIMD4(fill.x, fill.y, fill.z, 0))
        u.append(bgTop)
        u.append(bgBottom)
        u.append(SIMD4(scene.bed.width, scene.bed.depth, scene.bed.isCircular ? 1 : 0, scene.isDark ? 1 : 0))
        let overhangSin = sin(max(0, min(89.9, scene.overhangAngle)) * .pi / 180)
        let unitsPerPixel = 2 * tan(cam.fovY * 0.5) / h
        u.append(SIMD4(overhangSin, scene.overhangEnabled && scene.mode == .prepare ? 1 : 0, unitsPerPixel, eye.z < 0 ? 1 : 0))
        let range = scene.toolpath?.range(for: scene.colorMode) ?? 0...1
        let modeIndex: Float
        switch scene.colorMode {
        case .feature: modeIndex = 0
        case .speed: modeIndex = 1
        case .layerHeight: modeIndex = 2
        case .lineWidth: modeIndex = 3
        case .fan: modeIndex = 4
        case .flow: modeIndex = 5
        case .filament: modeIndex = 6
        }
        u.append(SIMD4(modeIndex, range.lowerBound, range.upperBound, 0))
        u.append(bedColor)
        u.append(gridColor)
        u.append(SIMD4(scene.selectionColor.x, scene.selectionColor.y, scene.selectionColor.z, max(1.5, 1.6 * scene.backingScale)))
        let shadowDir = simd_normalize(Vec3(0.30, 0.42, 1.0))
        u.append(SIMD4(shadowDir.x, shadowDir.y, shadowDir.z, scene.isDark ? 0.38 : 0.17))
        if let b = scene.brush, scene.mode == .prepare {
            let c = srgbToLinear(b.color)
            u.append(SIMD4(b.center.x, b.center.y, b.center.z, b.radius))
            u.append(SIMD4(c.x, c.y, c.z, 1))
        } else {
            u.append(.zero)
            u.append(.zero)
        }
        for (layer, mark) in [(MeshPaint.Layer.support, MeshPaint.Mark.enforce), (.support, .block),
                              (.seam, .enforce), (.seam, .block)] {
            let c = srgbToLinear(PaintPalette.color(layer: layer, mark: mark))
            u.append(SIMD4(c.x, c.y, c.z, 1))
        }
        u.append(SIMD4(scene.paintLayerOnTop == .seam ? 1 : 0, 0, 0, 0))
        for i in 0..<16 {
            if let f = FeatureType(rawValue: UInt8(i)) {
                let c = srgbToLinear(ToolpathPalette.color(for: f))
                u.append(SIMD4(c.x, c.y, c.z, scene.visibleFeatures.contains(f) ? 1 : 0))
            } else {
                u.append(.zero)
            }
        }
        let fallback = ToolpathPalette.defaultToolColors
        for i in 0..<ToolpathPalette.maxTools {
            let c = i < scene.toolColors.count ? scene.toolColors[i] : srgbToLinear(fallback[i % fallback.count])
            u.append(SIMD4(c.x, c.y, c.z, 1))
        }
        return u
    }

    private func objectUniforms(model: simd_float4x4, color: SIMD4<Float>, flags: SIMD4<Float>,
                                extra: SIMD4<Float> = .zero) -> [SIMD4<Float>] {
        let m3 = simd_float3x3(SIMD3(model.columns.0.x, model.columns.0.y, model.columns.0.z),
                               SIMD3(model.columns.1.x, model.columns.1.y, model.columns.1.z),
                               SIMD3(model.columns.2.x, model.columns.2.y, model.columns.2.z))
        let det = simd_determinant(m3)
        let n3 = abs(det) > 1e-12 ? m3.inverse.transpose : matrix_identity_float3x3
        return [model.columns.0, model.columns.1, model.columns.2, model.columns.3,
                SIMD4(n3.columns.0, 0), SIMD4(n3.columns.1, 0), SIMD4(n3.columns.2, 0), SIMD4(0, 0, 0, 1),
                color, flags, extra]
    }

    private func bind(_ enc: MTLRenderCommandEncoder, _ data: [SIMD4<Float>], index: Int) {
        data.withUnsafeBytes { raw in
            enc.setVertexBytes(raw.baseAddress!, length: raw.count, index: index)
            enc.setFragmentBytes(raw.baseAddress!, length: raw.count, index: index)
        }
    }

    // MARK: Drawing

    private func ensureMask(width: Int, height: Int) -> MTLTexture? {
        if let t = maskTexture, t.width == width, t.height == height { return t }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: width, height: height, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .private
        maskTexture = device.makeTexture(descriptor: d)
        maskTexture?.label = "Selection mask"
        return maskTexture
    }

    private func ensureHelperMask(width: Int, height: Int) -> MTLTexture? {
        if let t = helperMaskTexture, t.width == width, t.height == height { return t }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .private
        helperMaskTexture = device.makeTexture(descriptor: d)
        helperMaskTexture?.label = "Helper volume mask"
        return helperMaskTexture
    }

    private static func helperColor(_ o: RenderObject) -> SIMD3<Float> {
        srgbToLinear(PaintPalette.helperColor(for: o.role) ?? SIMD3(0.62, 0.64, 0.68))
    }

    /// Encodes the selection mask pass (if needed) and the main pass into `commandBuffer`.
    func encode(scene: SceneState, commandBuffer: MTLCommandBuffer, pass: MTLRenderPassDescriptor, pixelSize: (Int, Int)) {
        let frame = frameUniforms(scene: scene, pixelSize: pixelSize)
        let showObjects = scene.mode == .prepare
        let selected = showObjects ? scene.objects.filter { $0.isSelected } : []
        let below = scene.camera.eye.z < 0

        // --- selection mask
        var mask: MTLTexture?
        if !selected.isEmpty, let tex = ensureMask(width: max(pixelSize.0, 1), height: max(pixelSize.1, 1)) {
            let mp = MTLRenderPassDescriptor()
            mp.colorAttachments[0].texture = tex
            mp.colorAttachments[0].loadAction = .clear
            mp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            mp.colorAttachments[0].storeAction = .store
            if let enc = commandBuffer.makeRenderCommandEncoder(descriptor: mp) {
                enc.label = "Selection mask"
                enc.setRenderPipelineState(maskPipeline)
                bind(enc, frame, index: 1)
                enc.setVertexBuffer(dummyPaint, offset: 0, index: 4)
                for o in selected {
                    let g = gpuMesh(for: o.mesh)
                    guard let buf = g.buffer else { continue }
                    bind(enc, objectUniforms(model: o.transform, color: .zero, flags: .zero), index: 2)
                    enc.setVertexBuffer(buf, offset: 0, index: 0)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: g.vertexCount)
                }
                enc.endEncoding()
                mask = tex
            }
        }

        // --- helper volume mask (flat colour per volume, for their outlines)
        let eye = scene.camera.eye
        let helpers: [RenderObject] = showObjects
            ? scene.objects.filter { $0.isHelper }.sorted {
                simd_length_squared($0.mesh.bounds.transformed(by: $0.transform).center - eye)
                    > simd_length_squared($1.mesh.bounds.transformed(by: $1.transform).center - eye)
            }
            : []
        var helperMask: MTLTexture?
        if !helpers.isEmpty, let tex = ensureHelperMask(width: max(pixelSize.0, 1), height: max(pixelSize.1, 1)) {
            let mp = MTLRenderPassDescriptor()
            mp.colorAttachments[0].texture = tex
            mp.colorAttachments[0].loadAction = .clear
            mp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            mp.colorAttachments[0].storeAction = .store
            if let enc = commandBuffer.makeRenderCommandEncoder(descriptor: mp) {
                enc.label = "Helper volume mask"
                enc.setRenderPipelineState(helperMaskPipeline)
                bind(enc, frame, index: 1)
                enc.setVertexBuffer(dummyPaint, offset: 0, index: 4)
                for o in helpers {
                    let g = gpuMesh(for: o.mesh)
                    guard let buf = g.buffer else { continue }
                    let c = MetalRenderer.helperColor(o)
                    bind(enc, objectUniforms(model: o.transform, color: SIMD4(c.x, c.y, c.z, 1), flags: .zero), index: 2)
                    enc.setVertexBuffer(buf, offset: 0, index: 0)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: g.vertexCount)
                }
                enc.endEncoding()
                helperMask = tex
            }
        }

        // --- main pass
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.label = "Viewport"
        enc.setFrontFacing(.counterClockwise)
        enc.setCullMode(.none)
        bind(enc, frame, index: 1)
        enc.setVertexBuffer(dummyPaint, offset: 0, index: 4)
        let identityObj = objectUniforms(model: .identity, color: SIMD4(1, 1, 1, 1), flags: SIMD4(0, 0, 0, 1))

        enc.setDepthStencilState(dsNone)
        enc.setRenderPipelineState(bgPipeline)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)

        func drawBed() {
            enc.setRenderPipelineState(bedPipeline)
            if below {
                enc.setDepthStencilState(dsNoWrite)
            } else {
                enc.setDepthStencilState(dsBed)
                enc.setStencilReferenceValue(1)
            }
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        }

        // The parts of the plate the printer cannot print on, in the red of an object that is out of
        // bounds: tinted and striped, lying on the plate under everything else.
        func drawUnprintableAreas() {
            if areasKey == nil || areasKey! != scene.bed {
                let fill = srgbToLinear(SIMD3(0.78, 0.05, 0.04))
                let line = srgbToLinear(SIMD3(0.95, 0.30, 0.22))
                let verts = HelperGeometry.unprintableAreas(bed: scene.bed, fill: SIMD4(fill.x, fill.y, fill.z, 0.34),
                                                            line: SIMD4(line.x, line.y, line.z, 0.85))
                areasBuffer = verts.isEmpty ? nil : device.makeBuffer(bytes: verts, length: verts.count * MemoryLayout<ColorVertex>.stride,
                                                                      options: .storageModeShared)
                areasCount = verts.count
                areasKey = scene.bed
            }
            guard let vb = areasBuffer, areasCount > 0 else { return }
            enc.setRenderPipelineState(colorPipeline)
            enc.setDepthStencilState(dsNoWrite)
            bind(enc, identityObj, index: 2)
            enc.setVertexBuffer(vb, offset: 0, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: areasCount)
        }

        if !below {
            drawBed()
            drawUnprintableAreas()
        }

        if showObjects && !below && !scene.objects.isEmpty {
            enc.setRenderPipelineState(shadowPipeline)
            enc.setDepthStencilState(dsShadow)
            enc.setStencilReferenceValue(1)
            for o in scene.objects where !o.isHelper {
                let g = gpuMesh(for: o.mesh)
                guard let buf = g.buffer else { continue }
                bind(enc, objectUniforms(model: o.transform, color: .zero, flags: .zero), index: 2)
                enc.setVertexBuffer(buf, offset: 0, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: g.vertexCount)
            }
        }

        // axes
        enc.setDepthStencilState(dsDefault)
        enc.setRenderPipelineState(colorPipeline)
        bind(enc, objectUniforms(model: .identity, color: SIMD4(1, 1, 1, 1), flags: SIMD4(0, 0, 1, 1)), index: 2)
        enc.setVertexBuffer(axesBuffer, offset: 0, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: axesCount)

        if showObjects {
            enc.setRenderPipelineState(meshPipeline)
            for o in scene.objects where !o.isHelper {
                let g = gpuMesh(for: o.mesh)
                guard let buf = g.buffer else { continue }
                let paint = paintBuffer(for: o)
                let isBrushTarget = scene.brush?.objectID == o.id
                bind(enc, objectUniforms(model: o.transform,
                                         color: SIMD4(o.color.x, o.color.y, o.color.z, 1),
                                         flags: SIMD4(o.isSelected ? 1 : 0, o.isOutOfBounds ? 1 : 0, 0, 1),
                                         extra: SIMD4(0, isBrushTarget ? 1 : 0, paint != nil ? 1 : 0, 0)), index: 2)
                enc.setVertexBuffer(buf, offset: 0, index: 0)
                if let paint { enc.setVertexBuffer(paint, offset: 0, index: 4) }
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: g.vertexCount)
                if paint != nil { enc.setVertexBuffer(dummyPaint, offset: 0, index: 4) }
            }
            // Helper volumes: translucent, far to near, back faces before front faces.
            if !helpers.isEmpty {
                enc.setRenderPipelineState(helperPipeline)
                enc.setDepthStencilState(dsNoWrite)
                for o in helpers {
                    let g = gpuMesh(for: o.mesh)
                    guard let buf = g.buffer else { continue }
                    let c = MetalRenderer.helperColor(o)
                    bind(enc, objectUniforms(model: o.transform, color: SIMD4(c.x, c.y, c.z, 1),
                                             flags: SIMD4(o.isSelected ? 1 : 0, 0, 0, 0.30),
                                             extra: SIMD4(1, 0, 0, 0)), index: 2)
                    enc.setVertexBuffer(buf, offset: 0, index: 0)
                    let mirrored = simd_determinant(o.transform) < 0
                    enc.setCullMode(mirrored ? .back : .front)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: g.vertexCount)
                    enc.setCullMode(mirrored ? .front : .back)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: g.vertexCount)
                }
                enc.setCullMode(.none)
                enc.setDepthStencilState(dsDefault)
            }
        } else if let tp = scene.toolpath, let instances = tp.buffer, tp.layerCount > 0 {
            let lc = tp.layerCount
            let requested = scene.layerRange ?? 0...(lc - 1)
            let lo = max(0, min(lc - 1, requested.lowerBound))
            let hi = max(lo, min(lc - 1, requested.upperBound))
            let first = tp.layerStart[lo]
            let topStart = tp.layerStart[hi]
            let topCount = tp.layerStart[hi + 1] - topStart
            let progress = max(0, min(1, scene.topProgress))
            let end = topStart + (progress >= 1 ? topCount : Int((progress * Float(topCount)).rounded(.up)))
            if end > first {
                enc.setRenderPipelineState(toolpathPipeline)
                enc.setCullMode(.back)
                enc.setVertexBuffer(prismVertices, offset: 0, index: 0)
                enc.setVertexBuffer(instances, offset: 0, index: 3)
                enc.drawIndexedPrimitives(type: .triangle, indexCount: prismIndexCount, indexType: .uint16,
                                          indexBuffer: prismIndices, indexBufferOffset: 0,
                                          instanceCount: end - first, baseVertex: 0, baseInstance: first)
                enc.setCullMode(.none)
            }
            if progress < 1, let p = tp.endPosition(ofInstance: max(end - 1, topStart)) ?? tp.endPosition(ofInstance: end - 1) {
                enc.setRenderPipelineState(colorPipeline)
                bind(enc, objectUniforms(model: simd_float4x4(translation: p), color: SIMD4(1, 1, 1, 1),
                                         flags: SIMD4(0, 0, 1, 1)), index: 2)
                enc.setVertexBuffer(nozzleBuffer, offset: 0, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: nozzleCount)
            }
        }

        if below {
            drawBed()
            drawUnprintableAreas()
        }

        // build volume wireframe
        if volumeKey == nil || volumeKey! != (scene.bed, scene.isDark) {
            let a: Float = scene.isDark ? 0.30 : 0.42
            let c = scene.isDark ? srgbToLinear(SIMD3(0.545, 0.592, 0.667)) : srgbToLinear(SIMD3(0.357, 0.404, 0.478))
            let verts = HelperGeometry.volumeLines(bed: scene.bed, color: SIMD4(c.x, c.y, c.z, a))
            volumeBuffer = verts.isEmpty ? nil : device.makeBuffer(bytes: verts, length: verts.count * MemoryLayout<ColorVertex>.stride,
                                                                   options: .storageModeShared)
            volumeCount = verts.count
            volumeKey = (scene.bed, scene.isDark)
        }
        if let vb = volumeBuffer, volumeCount > 0 {
            enc.setRenderPipelineState(colorPipeline)
            enc.setDepthStencilState(dsNoWrite)
            bind(enc, identityObj, index: 2)
            enc.setVertexBuffer(vb, offset: 0, index: 0)
            enc.drawPrimitives(type: .line, vertexStart: 0, vertexCount: volumeCount)
        }

        if let helperMask {
            enc.setRenderPipelineState(helperOutlinePipeline)
            enc.setDepthStencilState(dsNone)
            enc.setFragmentTexture(helperMask, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        if let mask {
            enc.setRenderPipelineState(outlinePipeline)
            enc.setDepthStencilState(dsNone)
            enc.setFragmentTexture(mask, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        enc.endEncoding()
    }

    // MARK: Offscreen

    func snapshot(scene: SceneState, width: Int, height: Int) -> CGImage? {
        let w = max(16, min(width, 8192)), h = max(16, min(height, 8192))
        let msaa = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: MetalRenderer.colorFormat, width: w, height: h, mipmapped: false)
        msaa.textureType = .type2DMultisample
        msaa.sampleCount = MetalRenderer.sampleCount
        msaa.usage = .renderTarget
        msaa.storageMode = .private
        let resolve = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: MetalRenderer.colorFormat, width: w, height: h, mipmapped: false)
        resolve.usage = [.renderTarget, .shaderRead]
        #if arch(arm64)
        resolve.storageMode = .shared
        #else
        resolve.storageMode = .managed
        #endif
        let depth = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: MetalRenderer.depthFormat, width: w, height: h, mipmapped: false)
        depth.textureType = .type2DMultisample
        depth.sampleCount = MetalRenderer.sampleCount
        depth.usage = .renderTarget
        depth.storageMode = .private
        guard let msaaTex = device.makeTexture(descriptor: msaa),
              let resolveTex = device.makeTexture(descriptor: resolve),
              let depthTex = device.makeTexture(descriptor: depth),
              let cb = queue.makeCommandBuffer()
        else { return nil }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = msaaTex
        pass.colorAttachments[0].resolveTexture = resolveTex
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .multisampleResolve
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        pass.depthAttachment.texture = depthTex
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1
        pass.stencilAttachment.texture = depthTex
        pass.stencilAttachment.loadAction = .clear
        pass.stencilAttachment.storeAction = .dontCare
        pass.stencilAttachment.clearStencil = 0

        // The view's mask texture is sized for the drawable; use a private one for the snapshot.
        let savedMask = maskTexture
        let savedHelperMask = helperMaskTexture
        maskTexture = nil
        helperMaskTexture = nil
        encode(scene: scene, commandBuffer: cb, pass: pass, pixelSize: (w, h))
        maskTexture = savedMask
        helperMaskTexture = savedHelperMask
        #if !arch(arm64)
        if let blit = cb.makeBlitCommandEncoder() {
            blit.synchronize(resource: resolveTex)
            blit.endEncoding()
        }
        #endif
        cb.commit()
        cb.waitUntilCompleted()
        if cb.status == .error { return nil }

        let rowBytes = w * 4
        var pixels = [UInt8](repeating: 0, count: rowBytes * h)
        pixels.withUnsafeMutableBytes { raw in
            resolveTex.getBytes(raw.baseAddress!, bytesPerRow: rowBytes,
                                from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes,
                       space: space, bitmapInfo: info, provider: provider, decode: nil,
                       shouldInterpolate: false, intent: .defaultIntent)
    }
}
