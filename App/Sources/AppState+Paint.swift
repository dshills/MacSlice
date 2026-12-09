import Foundation
import SliceKit
import SliceRender

// Paint-on supports and seams: brush state, applying strokes to the document, undo.

/// Which brush is active in Prepare mode.
enum PaintTool: String, CaseIterable, Identifiable {
    case off, supports, seam

    var id: String { rawValue }

    /// The paint layer the tool writes to (nil when painting is off).
    var layer: MeshPaint.Layer? {
        switch self {
        case .off: return nil
        case .supports: return .support
        case .seam: return .seam
        }
    }

    var menuTitle: String {
        switch self {
        case .off: return "Off"
        case .supports: return "Paint Supports"
        case .seam: return "Paint Seam"
        }
    }

    var symbol: String {
        switch self {
        case .off: return "nosign"
        case .supports: return "square.stack.3d.up"
        case .seam: return "scissors"
        }
    }

    /// Label of a mark for this tool: supports are enforced or blocked, seams are preferred or avoided.
    func title(for mark: MeshPaint.Mark) -> String {
        switch (self, mark) {
        case (_, .none): return "Erase"
        case (.seam, .enforce): return "Prefer"
        case (.seam, .block): return "Avoid"
        case (_, .enforce): return "Enforce"
        case (_, .block): return "Block"
        }
    }

    func help(for mark: MeshPaint.Mark) -> String {
        switch (self, mark) {
        case (_, .none): return "Remove paint"
        case (.seam, .enforce): return "Put the seam on the painted faces"
        case (.seam, .block): return "Keep the seam away from the painted faces"
        case (_, .enforce): return "Always generate supports under the painted faces"
        case (_, .block): return "Never generate supports under the painted faces"
        }
    }

    var undoName: String { self == .seam ? "Paint Seam" : "Paint Supports" }
}

extension AppState {
    static let paintBrushRadiusRange: ClosedRange<Double> = 0.5...20

    /// True when the brush is live: a paint tool is chosen and the workspace is Prepare.
    var isPaintActive: Bool { paintTool != .off && mode == .prepare }

    /// Models that can be painted.
    var hasPaintableObjects: Bool {
        project.objects.contains { $0.role == .model && $0.isVisible }
    }

    /// True when any object carries paint on the active tool's layer.
    var hasPaintOnActiveLayer: Bool {
        guard let layer = paintTool.layer else { return false }
        return project.objects.contains { layer == .support ? $0.paint.hasSupportPaint : $0.paint.hasSeamPaint }
    }

    /// Pushes the brush to the viewport (called whenever the tool, mark or size changes).
    func paintSettingsDidChange() {
        guard let layer = paintTool.layer else {
            finishPaintStroke()
            viewport.setPaintBrush(nil)
            return
        }
        let radius = min(max(paintBrushRadius, Self.paintBrushRadiusRange.lowerBound), Self.paintBrushRadiusRange.upperBound)
        viewport.setPaintBrush(PaintBrush(layer: layer, mark: paintMark, radius: Float(radius)))
    }

    func handlePaintEvent(_ event: PaintEvent) {
        switch event {
        case .began:
            if paintStrokeSnapshot == nil { paintStrokeSnapshot = project }
        case .paint(let objectID, let triangles):
            guard let layer = paintTool.layer, !triangles.isEmpty else { return }
            if paintStrokeSnapshot == nil { paintStrokeSnapshot = project }
            let mark = paintMark
            applyTransientEdit { model in
                guard let i = model.objects.firstIndex(where: { $0.id == objectID }),
                      model.objects[i].role == .model else { return }
                model.objects[i].paint.set(mark, layer: layer, triangles: triangles,
                                           triangleCount: model.objects[i].mesh.triangleCount)
            }
        case .ended:
            finishPaintStroke()
        }
    }

    /// Turns the finished stroke into one undo step (and marks the document changed) if it altered anything.
    private func finishPaintStroke() {
        guard let snapshot = paintStrokeSnapshot else { return }
        paintStrokeSnapshot = nil
        // Erasing everything leaves arrays of zeros behind; store "unpainted" as empty again.
        let needsTidying = project.objects.contains {
            (!$0.paint.support.isEmpty && !$0.paint.hasSupportPaint) || (!$0.paint.seam.isEmpty && !$0.paint.hasSeamPaint)
        }
        if needsTidying {
            applyTransientEdit { model in
                for i in model.objects.indices {
                    if !model.objects[i].paint.hasSupportPaint { model.objects[i].paint.clear(.support) }
                    if !model.objects[i].paint.hasSeamPaint { model.objects[i].paint.clear(.seam) }
                }
            }
        }
        let before = Dictionary(snapshot.objects.map { ($0.id, $0.paint) }, uniquingKeysWith: { a, _ in a })
        let changed = project.objects.contains { before[$0.id] != $0.paint }
        guard changed else { return }
        commitTransientEdit(from: snapshot, actionName: paintTool == .off ? "Paint" : paintTool.undoName)
    }

    /// Removes all paint of the active tool's layer from every object.
    func clearPaint() {
        guard let layer = paintTool.layer else { return }
        edit(layer == .support ? "Clear Support Paint" : "Clear Seam Paint") { model in
            for i in model.objects.indices { model.objects[i].paint.clear(layer) }
        }
    }
}
