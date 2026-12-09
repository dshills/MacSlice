import AppKit
import Metal
import MetalKit
import ImageIO
import simd
import SliceKit

/// Owns the Metal renderer state. All methods are main-actor; they are cheap to call repeatedly
/// (GPU buffers are cached per mesh / per slice result and only uniforms change otherwise).
@MainActor
public final class ViewportController: ObservableObject {
    // MARK: Interaction callbacks (set by the app)

    /// Click on an object (or empty space → nil). `extend` is true with Shift/Command held.
    public var onSelect: ((_ id: UUID?, _ extend: Bool) -> Void)?
    /// Dragging selected objects across the bed. `delta` is the total world-space XY offset since the drag
    /// began; `finished` is true on mouse-up. The app applies the move and pushes updated objects back.
    public var onMoveSelection: ((_ delta: Vec3, _ finished: Bool) -> Void)?
    /// Brush strokes while a paint brush is set (see `setPaintBrush`). The app applies the brush's mark to the
    /// reported triangles and pushes the updated objects back with `setObjects`.
    public var onPaint: ((PaintEvent) -> Void)?

    /// Value range currently mapped onto the gradient for the non-feature colour modes (for the legend).
    @Published public private(set) var scalarRange: ClosedRange<Float> = 0...1
    /// True while tool path geometry for the latest `setToolpath` call is being built in the background.
    @Published public private(set) var isBuildingToolpath = false

    /// Forces light or dark rendering; nil follows the hosting view's appearance.
    public var prefersDarkAppearance: Bool? {
        didSet { refreshAppearance() }
    }

    let renderer: MetalRenderer?
    var scene = SceneState()
    weak var view: ViewportMTKView?
    /// View size in points (used for camera maths); snapshots use their own size.
    var viewSize = CGSize(width: 960, height: 640)

    private var autoFramed = true
    private var hasBed = false
    private var toolpathGeneration = 0
    private var pendingBuild: PendingToolpathBuild?
    private var animation: (from: OrbitCamera, to: OrbitCamera, start: CFTimeInterval, duration: Double)?
    private var animationTimer: Timer?
    private var press: Press?
    private let bvhCache = MeshBVHCache()
    /// Last known mouse position over the view (nil when outside), for the brush cursor.
    private var hoverPoint: CGPoint?
    /// The active paint brush; nil when painting is off.
    public private(set) var paintBrush: PaintBrush?

    public init() {
        if let device = MTLCreateSystemDefaultDevice() {
            renderer = MetalRenderer(device: device)
        } else {
            renderer = nil
        }
        var cam = scene.camera
        frameBed(&cam)
        scene.camera = cam
        refreshAppearance()
    }

    // MARK: Scene

    public func setBed(_ bed: BedConfig) {
        guard bed != scene.bed || !hasBed else { return }
        let first = !hasBed
        hasBed = true
        scene.bed = bed
        if first || autoFramed {
            var cam = scene.camera
            frameBed(&cam)
            if first { scene.camera = cam } else { animate(to: cam) }
            autoFramed = true
        }
        redraw()
    }

    public func setObjects(_ objects: [RenderObject]) {
        scene.objects = objects
        renderer?.pruneMeshCache(keeping: objects)
        bvhCache.prune(keeping: Set(objects.map { ObjectIdentifier($0.mesh) }))
        if paintBrush != nil {
            prewarmPicking()
            if let b = scene.brush, !objects.contains(where: { $0.id == b.objectID && !$0.isHelper }) {
                scene.brush = nil
            }
        }
        redraw()
    }

    public func setMode(_ mode: ViewportMode) {
        guard mode != scene.mode else { return }
        endPaintStroke()
        scene.mode = mode
        press = nil
        updateBrushCursor()
        redraw()
    }

    // MARK: Paint tools

    /// Turns painting on (non-nil) or off. While a brush is set in prepare mode, dragging on a model paints
    /// (reported through `onPaint`) instead of moving it; dragging from empty space or with the right button
    /// orbits, the middle button or Shift pans. A ring on the surface shows the brush footprint.
    public func setPaintBrush(_ brush: PaintBrush?) {
        guard brush != paintBrush else { return }
        if brush == nil { endPaintStroke() }
        paintBrush = brush
        if let brush {
            scene.paintLayerOnTop = brush.layer
            prewarmPicking()
        }
        updateBrushCursor()
        redraw()
    }

    /// Per-slot colours (linear RGB) for the `.filament` colour mode. Slots beyond the array use a built-in palette.
    public func setToolColors(_ colors: [SIMD3<Float>]) {
        guard scene.toolColors != colors else { return }
        scene.toolColors = colors
        redraw()
    }

    /// Brush query: the model surface under `point` (view coordinates, origin bottom-left) and that model's
    /// front-facing triangles within `radius` millimetres of the hit point. Helper volumes are ignored.
    /// Nil in preview mode or when no model is under the point. The first call for a mesh builds its
    /// acceleration structure (once); later calls take well under a millisecond.
    public func pickTriangles(at point: CGPoint, radius: Float) -> TrianglePick? {
        guard scene.mode == .prepare else { return nil }
        guard let hit = surfaceHit(ray(at: point), waitForBuild: true) else { return nil }
        return brushTriangles(around: hit, radius: radius)
    }

    /// Builds picking structures for every model in the background so the first brush stroke is instant.
    private func prewarmPicking() {
        for o in scene.objects where !o.isHelper { bvhCache.prewarm(o.mesh) }
    }

    /// Highlights faces needing support (steeper than `angle` degrees from vertical) in prepare mode.
    public func setOverhangHighlight(enabled: Bool, angle: Float) {
        scene.overhangEnabled = enabled
        scene.overhangAngle = angle
        redraw()
    }

    // MARK: Tool path preview

    /// Pass nil to clear. Geometry is built off the main thread; the view updates when ready.
    public func setToolpath(_ result: SliceResult?) {
        toolpathGeneration += 1
        let generation = toolpathGeneration
        guard let result, let renderer else {
            pendingBuild = nil
            scene.toolpath = nil
            isBuildingToolpath = false
            updateScalarRange()
            redraw()
            return
        }
        let pending = PendingToolpathBuild()
        pendingBuild = pending
        isBuildingToolpath = true
        let device = renderer.device
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let built = ToolpathBuilder.build(result: result, device: device)
            pending.finish(built)
            Task { @MainActor [weak self] in
                self?.consume(pending, generation: generation)
            }
        }
    }

    /// Layers (by index) to draw.
    public func setLayerRange(_ range: ClosedRange<Int>) {
        guard scene.layerRange != range else { return }
        scene.layerRange = range
        redraw()
    }

    /// 0…1 — how much of the top visible layer's moves to draw (1 = whole layer). Shows a nozzle marker when < 1.
    public func setTopLayerProgress(_ fraction: Float) {
        let f = max(0, min(1, fraction))
        guard scene.topProgress != f else { return }
        scene.topProgress = f
        redraw()
    }

    public func setVisibleFeatures(_ features: Set<FeatureType>) {
        guard scene.visibleFeatures != features else { return }
        scene.visibleFeatures = features
        redraw()
    }

    public func setColorMode(_ mode: ToolpathColorMode) {
        guard scene.colorMode != mode else { return }
        scene.colorMode = mode
        updateScalarRange()
        redraw()
    }

    // MARK: Camera

    public func setCamera(_ preset: CameraPreset, animated: Bool = true) {
        var cam = scene.camera
        let deg = Float.pi / 180
        switch preset {
        case .isometric: cam.yaw = -60 * deg; cam.pitch = 32 * deg
        case .top: cam.yaw = -90 * deg; cam.pitch = OrbitCamera.maxPitch
        case .bottom: cam.yaw = -90 * deg; cam.pitch = -OrbitCamera.maxPitch
        case .front: cam.yaw = -90 * deg; cam.pitch = 0
        case .back: cam.yaw = 90 * deg; cam.pitch = 0
        case .left: cam.yaw = 180 * deg; cam.pitch = 0
        case .right: cam.yaw = 0; cam.pitch = 0
        }
        frameBed(&cam)
        autoFramed = preset == .isometric
        go(to: cam, animated: animated)
    }

    /// Frames the bed, or the objects when `objectsOnly` is true.
    public func frameAll(objectsOnly: Bool = false, animated: Bool = true) {
        var cam = scene.camera
        var bounds = BoundingBox.empty
        if objectsOnly {
            if scene.mode == .preview { flushPendingBuild() }
            if scene.mode == .preview, let t = scene.toolpath, !t.bounds.isEmpty {
                bounds = t.bounds
            } else {
                for o in scene.objects { bounds = bounds.union(o.mesh.bounds.transformed(by: o.transform)) }
            }
        }
        if bounds.isEmpty {
            frameBed(&cam)
            autoFramed = true
        } else {
            cam.frame(bounds: bounds, aspect: aspect, margin: 1.35)
            autoFramed = false
        }
        go(to: cam, animated: animated)
    }

    /// Multiplies the camera distance (values < 1 zoom in).
    public func zoom(by factor: Float, animated: Bool = true) {
        var cam = scene.camera
        cam.distance = max(2, min(20000, cam.distance * factor))
        autoFramed = false
        go(to: cam, animated: animated)
    }

    // MARK: Capture

    /// Renders the current scene offscreen (works even when no view is attached). PNG data.
    public func snapshotPNG(width: Int, height: Int) -> Data? {
        guard let renderer else { return nil }
        flushPendingBuild()
        var s = scene
        s.backingScale = max(1, Float(height) / 540)
        if view == nil || autoFramed {
            // Re-fit for the snapshot's aspect ratio so headless captures are always well framed.
            let a = Float(max(width, 1)) / Float(max(height, 1))
            if autoFramed {
                s.camera.frame(bounds: bedFrameBounds(), aspect: a, margin: 1.10)
            }
        }
        guard let image = renderer.snapshot(scene: s, width: width, height: height) else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    // MARK: - Internals

    var aspect: Float {
        Float(max(viewSize.width, 1) / max(viewSize.height, 1))
    }

    func redraw() {
        view?.needsDisplay = true
    }

    private func bedFrameBounds() -> BoundingBox {
        let b = scene.bed
        let h = min(b.height, max(b.width, b.depth) * 0.22)
        return BoundingBox(min: Vec3(0, 0, 0), max: Vec3(b.width, b.depth, h))
    }

    private func frameBed(_ cam: inout OrbitCamera) {
        cam.frame(bounds: bedFrameBounds(), aspect: aspect, margin: 1.10)
    }

    private func consume(_ pending: PendingToolpathBuild, generation: Int) {
        guard generation == toolpathGeneration, pendingBuild === pending, let built = pending.result else { return }
        pendingBuild = nil
        scene.toolpath = built
        isBuildingToolpath = false
        updateScalarRange()
        redraw()
    }

    private func flushPendingBuild() {
        guard let pending = pendingBuild else { return }
        pending.wait()
        consume(pending, generation: toolpathGeneration)
    }

    private func updateScalarRange() {
        let r = scene.toolpath?.range(for: scene.colorMode) ?? 0...1
        if r != scalarRange { scalarRange = r }
    }

    func refreshAppearance() {
        let dark: Bool
        if let p = prefersDarkAppearance {
            dark = p
        } else if let v = view {
            dark = v.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        } else {
            dark = false
        }
        var accent = SIMD3<Float>(0.04, 0.52, 1.0)
        if let c = NSColor.controlAccentColor.usingColorSpace(.sRGB) {
            accent = SIMD3(Float(c.redComponent), Float(c.greenComponent), Float(c.blueComponent))
        }
        scene.isDark = dark
        scene.selectionColor = srgbToLinear(accent)
        redraw()
    }

    func viewDidResize(to size: CGSize, backingScale: CGFloat) {
        guard size.width > 1, size.height > 1 else { return }
        let changed = size != viewSize
        viewSize = size
        scene.backingScale = Float(backingScale)
        if changed && autoFramed && animation == nil {
            var cam = scene.camera
            frameBed(&cam)
            scene.camera = cam
        }
        redraw()
    }

    // MARK: Camera animation

    private func go(to cam: OrbitCamera, animated: Bool) {
        if animated && view?.window != nil {
            animate(to: cam)
        } else {
            stopAnimation()
            scene.camera = cam
            redraw()
        }
    }

    private func animate(to cam: OrbitCamera) {
        guard view?.window != nil else {
            scene.camera = cam
            redraw()
            return
        }
        animation = (scene.camera, cam, CACurrentMediaTime(), 0.38)
        if animationTimer == nil {
            let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.stepAnimation() }
            }
            RunLoop.main.add(timer, forMode: .common)
            animationTimer = timer
        }
    }

    private func stepAnimation() {
        guard let a = animation else {
            stopAnimation()
            return
        }
        let t = Float(min(1, (CACurrentMediaTime() - a.start) / a.duration))
        let eased = t < 0.5 ? 4 * t * t * t : 1 - powf(-2 * t + 2, 3) / 2
        scene.camera = OrbitCamera.interpolate(a.from, a.to, eased)
        redraw()
        if t >= 1 { stopAnimation() }
    }

    private func stopAnimation() {
        animation = nil
        animationTimer?.invalidate()
        animationTimer = nil
    }

    // MARK: Picking

    private func ndc(_ p: CGPoint) -> SIMD2<Float> {
        SIMD2(Float(p.x / max(viewSize.width, 1)) * 2 - 1, Float(p.y / max(viewSize.height, 1)) * 2 - 1)
    }

    func ray(at p: CGPoint) -> Ray {
        scene.ray(atNDC: ndc(p), aspect: aspect)
    }

    struct Hit {
        var id: UUID
        var point: Vec3
        var wasSelected: Bool
    }

    func pick(at p: CGPoint) -> Hit? {
        guard scene.mode == .prepare else { return nil }
        let ray = ray(at: p)
        // Nearest model and nearest helper volume are tracked separately (see below).
        var modelT = Float.greatestFiniteMagnitude, helperT = Float.greatestFiniteMagnitude
        var model: RenderObject?, helper: RenderObject?
        for o in scene.objects {
            let limit = o.isHelper ? helperT : modelT
            let wb = o.mesh.bounds.transformed(by: o.transform)
            guard let entry = wb.intersect(ray), entry < limit else { continue }
            let inv = o.transform.inverse
            let lo = inv.transformPoint(ray.origin)
            let ld = inv.transformDirection(ray.direction)
            let t: Float?
            if let bvh = bvhCache.ready(o.mesh) {
                t = bvh.nearestHit(origin: lo, direction: ld)?.t
            } else {
                t = ViewportController.intersect(mesh: o.mesh, origin: lo, direction: ld)
            }
            guard let t, t < limit else { continue }
            if o.isHelper {
                helperT = t
                helper = o
            } else {
                modelT = t
                model = o
            }
        }
        // Helper volumes are translucent and often enclose part of a model, so a click that reaches a model
        // selects the model. A volume wins when nothing printable is behind it, or when it is already
        // selected (so it can be grabbed and dragged wherever it is).
        let bestT: Float
        let best: RenderObject
        switch (model, helper) {
        case (nil, nil): return nil
        case (let m?, nil): (bestT, best) = (modelT, m)
        case (nil, let h?): (bestT, best) = (helperT, h)
        case (let m?, let h?):
            if helperT < modelT && h.isSelected { (bestT, best) = (helperT, h) } else { (bestT, best) = (modelT, m) }
        }
        return Hit(id: best.id, point: ray.at(bestT), wasSelected: best.isSelected)
    }

    struct SurfaceHit {
        var object: RenderObject
        var bvh: MeshBVH
        var t: Float
        var triangle: Int
        var point: Vec3
    }

    /// Nearest model surface along a world ray (helper volumes are transparent to the brush). With
    /// `waitForBuild` false, meshes whose acceleration structure is still being built are skipped.
    func surfaceHit(_ ray: Ray, waitForBuild: Bool) -> SurfaceHit? {
        var best: SurfaceHit?
        for o in scene.objects where !o.isHelper {
            let wb = o.mesh.bounds.transformed(by: o.transform)
            guard let entry = wb.intersect(ray), entry < (best?.t ?? .greatestFiniteMagnitude) else { continue }
            guard let bvh = waitForBuild ? bvhCache.get(o.mesh) : bvhCache.ready(o.mesh) else { continue }
            let inv = o.transform.inverse
            let lo = inv.transformPoint(ray.origin)
            let ld = inv.transformDirection(ray.direction)
            if let h = bvh.nearestHit(origin: lo, direction: ld), h.t < (best?.t ?? .greatestFiniteMagnitude) {
                best = SurfaceHit(object: o, bvh: bvh, t: h.t, triangle: h.triangle, point: ray.at(h.t))
            }
        }
        return best
    }

    /// The hit object's front-facing triangles that touch the sphere of `radius` around the hit point.
    func brushTriangles(around hit: SurfaceHit, radius: Float) -> TrianglePick {
        let o = hit.object
        let mesh = o.mesh
        let m = o.transform
        let inv = m.inverse
        let center = hit.point
        let eye = scene.camera.eye
        let r = max(radius, 0)
        // Conservative mesh-space box around the world-space sphere.
        var bmin = Vec3(repeating: .greatestFiniteMagnitude), bmax = Vec3(repeating: -.greatestFiniteMagnitude)
        for i in 0..<8 {
            let corner = center + Vec3(i & 1 == 0 ? -r : r, i & 2 == 0 ? -r : r, i & 4 == 0 ? -r : r)
            let q = inv.transformPoint(corner)
            bmin = simd_min(bmin, q)
            bmax = simd_max(bmax, q)
        }
        let eyeLocal = inv.transformPoint(eye)
        let facing: Float = simd_determinant(m) < 0 ? -1 : 1
        let r2 = r * r
        var triangles = [hit.triangle]
        var normal = Vec3(0, 0, 1)
        mesh.vertices.withUnsafeBufferPointer { v in
            mesh.indices.withUnsafeBufferPointer { idx in
                let ht = hit.triangle
                let ha = m.transformPoint(v[Int(idx[ht * 3])])
                let hb = m.transformPoint(v[Int(idx[ht * 3 + 1])])
                let hc = m.transformPoint(v[Int(idx[ht * 3 + 2])])
                let n = simd_cross(hb - ha, hc - ha)
                let l = simd_length(n)
                if l > 1e-20 {
                    normal = n / l
                    if simd_dot(normal, eye - center) < 0 { normal = -normal }
                }
                guard r > 0 else { return }
                hit.bvh.forEachTriangle(overlappingMin: bmin, max: bmax) { t in
                    if t == ht { return }
                    let a = v[Int(idx[t * 3])], b = v[Int(idx[t * 3 + 1])], c = v[Int(idx[t * 3 + 2])]
                    if simd_dot(simd_cross(b - a, c - a), eyeLocal - a) * facing <= 0 { return }
                    let q = closestPointOnTriangle(center, m.transformPoint(a), m.transformPoint(b), m.transformPoint(c))
                    if simd_length_squared(q - center) <= r2 { triangles.append(t) }
                }
            }
        }
        return TrianglePick(objectID: o.id, point: center, normal: normal, hitTriangle: hit.triangle, triangles: triangles)
    }

    // MARK: Brush cursor and strokes

    private var isPainting: Bool { paintBrush != nil && scene.mode == .prepare }

    /// Moves the brush ring to the model surface under the mouse (or hides it).
    private func updateBrushCursor() {
        var cursor: SceneState.BrushCursor?
        if let brush = paintBrush, scene.mode == .prepare, let p = hoverPoint,
           let hit = surfaceHit(ray(at: p), waitForBuild: false) {
            cursor = SceneState.BrushCursor(objectID: hit.object.id, center: hit.point, radius: brush.radius,
                                            color: PaintPalette.color(layer: brush.layer, mark: brush.mark))
        }
        if cursor != scene.brush {
            scene.brush = cursor
            redraw()
        }
    }

    func mouseMoved(to p: CGPoint) {
        hoverPoint = p
        if paintBrush != nil { updateBrushCursor() }
    }

    func mouseExited() {
        hoverPoint = nil
        if paintBrush != nil { updateBrushCursor() }
    }

    /// Paints along the mouse path from `from` to `to`, sampling often enough that fast drags leave no gaps.
    private func paintStroke(from: CGPoint, to: CGPoint, includeStart: Bool) {
        guard let brush = paintBrush else { return }
        let dx = to.x - from.x, dy = to.y - from.y
        let steps = max(1, min(48, Int((dx * dx + dy * dy).squareRoot() / 5)))
        var batchID: UUID?
        var batch: [Int] = []
        func flush() {
            if let id = batchID, !batch.isEmpty { onPaint?(.paint(objectID: id, triangles: batch)) }
            batch.removeAll(keepingCapacity: true)
        }
        for i in (includeStart ? 0...0 : 1...steps) {
            let f = CGFloat(i) / CGFloat(steps)
            let p = CGPoint(x: from.x + dx * f, y: from.y + dy * f)
            guard let pick = pickTriangles(at: p, radius: brush.radius) else { continue }
            if pick.objectID != batchID {
                flush()
                batchID = pick.objectID
            }
            batch.append(contentsOf: pick.triangles)
        }
        flush()
    }

    private func endPaintStroke() {
        if press?.kind == .paint {
            press = nil
            onPaint?(.ended)
        }
    }

    /// Nearest ray/triangle hit (Möller–Trumbore, two-sided). `direction` need not be normalised.
    nonisolated static func intersect(mesh: Mesh, origin: Vec3, direction: Vec3) -> Float? {
        let triCount = mesh.triangleCount
        guard triCount > 0 else { return nil }
        let chunk = 32768
        let chunks = (triCount + chunk - 1) / chunk
        var bests = [Float](repeating: .greatestFiniteMagnitude, count: chunks)
        mesh.vertices.withUnsafeBufferPointer { v in
            mesh.indices.withUnsafeBufferPointer { idx in
                bests.withUnsafeMutableBufferPointer { out in
                    let outPtr = out.baseAddress!
                    DispatchQueue.concurrentPerform(iterations: chunks) { ci in
                        var best = Float.greatestFiniteMagnitude
                        let lo = ci * chunk, hi = min(triCount, lo + chunk)
                        for t in lo..<hi {
                            let a = v[Int(idx[t * 3])]
                            let e1 = v[Int(idx[t * 3 + 1])] - a
                            let e2 = v[Int(idx[t * 3 + 2])] - a
                            let pv = simd_cross(direction, e2)
                            let det = simd_dot(e1, pv)
                            if abs(det) < 1e-12 { continue }
                            let invDet = 1 / det
                            let tv = origin - a
                            let u = simd_dot(tv, pv) * invDet
                            if u < 0 || u > 1 { continue }
                            let qv = simd_cross(tv, e1)
                            let w = simd_dot(direction, qv) * invDet
                            if w < 0 || u + w > 1 { continue }
                            let dist = simd_dot(e2, qv) * invDet
                            if dist > 1e-5 && dist < best { best = dist }
                        }
                        outPtr[ci] = best
                    }
                }
            }
        }
        let best = bests.min() ?? .greatestFiniteMagnitude
        return best < .greatestFiniteMagnitude ? best : nil
    }

    // MARK: Mouse interaction (called by the view; points are in view coordinates, origin bottom-left)

    private struct Press {
        enum Kind { case orbit, pan, object, empty, paint }
        var kind: Kind
        var start: CGPoint
        var last: CGPoint
        var moved = false
        var hitID: UUID?
        var wasSelected = false
        var extend = false
        var planeZ: Float = 0
        var startWorld = Vec3.zero
        var lastDelta = Vec3.zero
    }

    func mouseDown(at p: CGPoint, button: Int, modifiers: NSEvent.ModifierFlags, clickCount: Int) {
        stopAnimation()
        hoverPoint = p
        let shift = modifiers.contains(.shift)
        if button != 0 {
            // While painting, the left button belongs to the brush, so the right button orbits instead of panning.
            press = Press(kind: isPainting && button == 1 && !shift ? .orbit : .pan, start: p, last: p)
            return
        }
        if modifiers.contains(.option) {
            press = Press(kind: .orbit, start: p, last: p)
            return
        }
        if isPainting {
            if !shift, surfaceHit(ray(at: p), waitForBuild: true) != nil {
                press = Press(kind: .paint, start: p, last: p)
                onPaint?(.began)
                paintStroke(from: p, to: p, includeStart: true)
                updateBrushCursor()
            } else {
                // Empty space: navigate, and leave the selection alone.
                press = Press(kind: shift ? .pan : .orbit, start: p, last: p)
            }
            return
        }
        let extend = shift || modifiers.contains(.command)
        if let hit = pick(at: p) {
            if !hit.wasSelected { onSelect?(hit.id, extend) }
            var pr = Press(kind: shift ? .pan : .object, start: p, last: p)
            pr.hitID = hit.id
            pr.wasSelected = hit.wasSelected
            pr.extend = extend
            pr.planeZ = hit.point.z
            pr.startWorld = hit.point
            press = pr
        } else {
            if clickCount == 2 && !shift {
                frameAll(objectsOnly: true)
                press = nil
                return
            }
            press = Press(kind: shift ? .pan : .empty, start: p, last: p)
        }
    }

    func mouseDragged(to p: CGPoint) {
        guard var pr = press else { return }
        hoverPoint = p
        if pr.kind == .paint {
            paintStroke(from: pr.last, to: p, includeStart: false)
            pr.last = p
            pr.moved = true
            press = pr
            updateBrushCursor()
            return
        }
        if !pr.moved {
            let dx = p.x - pr.start.x, dy = p.y - pr.start.y
            if dx * dx + dy * dy < 9 { return }
            pr.moved = true
        }
        let dx = Float(p.x - pr.last.x), dy = Float(p.y - pr.last.y)
        pr.last = p
        switch pr.kind {
        case .orbit, .empty:
            orbit(dx: dx, dy: dy)
        case .pan:
            pan(dx: dx, dy: dy)
        case .object:
            let r = ray(at: p)
            if let t = r.intersectHorizontalPlane(z: pr.planeZ) {
                var delta = r.at(t) - pr.startWorld
                delta.z = 0
                let limit = max(scene.bed.width, scene.bed.depth) * 6
                let len = simd_length(delta)
                if len > limit { delta *= limit / len }
                pr.lastDelta = delta
                onMoveSelection?(delta, false)
            }
        case .paint:
            break
        }
        press = pr
    }

    func mouseUp(at p: CGPoint) {
        guard let pr = press else { return }
        press = nil
        switch pr.kind {
        case .object:
            if pr.moved {
                onMoveSelection?(pr.lastDelta, true)
            } else if pr.wasSelected, let id = pr.hitID {
                onSelect?(id, pr.extend)
            }
        case .empty:
            if !pr.moved && scene.mode == .prepare { onSelect?(nil, false) }
        case .pan:
            if !pr.moved, pr.wasSelected, let id = pr.hitID { onSelect?(id, true) }
        case .orbit:
            break
        case .paint:
            onPaint?(.ended)
        }
        hoverPoint = p
        if paintBrush != nil { updateBrushCursor() }
    }

    func scroll(dx: Float, dy: Float, precise: Bool, modifiers: NSEvent.ModifierFlags, at p: CGPoint) {
        stopAnimation()
        if precise {
            if modifiers.contains(.shift) {
                pan(dx: dx, dy: -dy)
            } else if modifiers.contains(.option) || modifiers.contains(.command) {
                zoom(factor: exp(-dy * 0.01), at: p)
            } else {
                orbit(dx: dx * 0.7, dy: -dy * 0.7)
            }
        } else {
            if abs(dx) > abs(dy) {
                pan(dx: dx * 8, dy: 0)
            } else {
                zoom(factor: exp(-dy * 0.12), at: p)
            }
        }
    }

    func magnify(by amount: Float, at p: CGPoint) {
        stopAnimation()
        zoom(factor: 1 / max(0.2, 1 + amount), at: p)
    }

    private func orbit(dx: Float, dy: Float) {
        scene.camera.yaw -= dx * 0.0075
        scene.camera.pitch -= dy * 0.0075
        scene.camera.clampPitch()
        autoFramed = false
        if paintBrush != nil { updateBrushCursor() }
        redraw()
    }

    private func pan(dx: Float, dy: Float) {
        let cam = scene.camera
        let s = 2 * cam.distance * tan(cam.fovY * 0.5) / Float(max(viewSize.height, 1))
        scene.camera.target -= cam.right * (dx * s) + cam.up * (dy * s)
        autoFramed = false
        if paintBrush != nil { updateBrushCursor() }
        redraw()
    }

    private func zoom(factor: Float, at p: CGPoint) {
        let cam = scene.camera
        let newDist = max(2, min(20000, cam.distance * factor))
        let f = newDist / cam.distance
        let r = ray(at: p)
        let denom = simd_dot(r.direction, cam.forward)
        if denom > 1e-4 {
            let t = simd_dot(cam.target - r.origin, cam.forward) / denom
            let anchor = r.at(t)
            scene.camera.target = anchor + (cam.target - anchor) * f
        }
        scene.camera.distance = newDist
        autoFramed = false
        if paintBrush != nil { updateBrushCursor() }
        redraw()
    }

    // MARK: View plumbing

    func makeView() -> NSView {
        guard let renderer else {
            let label = NSTextField(labelWithString: "Metal is not available on this Mac.")
            label.alignment = .center
            return label
        }
        let v = ViewportMTKView(frame: CGRect(origin: .zero, size: viewSize), device: renderer.device)
        v.controller = self
        view = v
        refreshAppearance()
        return v
    }

    func draw(in view: MTKView) {
        guard let renderer,
              let pass = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let cb = renderer.queue.makeCommandBuffer()
        else { return }
        let size = view.drawableSize
        renderer.encode(scene: scene, commandBuffer: cb, pass: pass, pixelSize: (Int(size.width), Int(size.height)))
        cb.present(drawable)
        cb.commit()
    }
}

/// Hand-off box for a background tool path build so the main thread can either receive it asynchronously
/// or block for it (snapshots).
final class PendingToolpathBuild: @unchecked Sendable {
    private let group = DispatchGroup()
    private let lock = NSLock()
    private var built: ToolpathBuffers?

    init() { group.enter() }

    func finish(_ b: ToolpathBuffers) {
        lock.lock()
        built = b
        lock.unlock()
        group.leave()
    }

    func wait() { group.wait() }

    var result: ToolpathBuffers? {
        lock.lock()
        defer { lock.unlock() }
        return built
    }
}
