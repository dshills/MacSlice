import AppKit
import MetalKit
import SwiftUI

/// MTKView that draws on demand and forwards input to its `ViewportController`.
final class ViewportMTKView: MTKView, MTKViewDelegate {
    weak var controller: ViewportController?

    override init(frame frameRect: CGRect, device: MTLDevice?) {
        super.init(frame: frameRect, device: device)
        colorPixelFormat = MetalRenderer.colorFormat
        depthStencilPixelFormat = MetalRenderer.depthFormat
        sampleCount = MetalRenderer.sampleCount
        clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        clearDepth = 1
        clearStencil = 0
        isPaused = true
        enableSetNeedsDisplay = true
        autoResizeDrawable = true
        framebufferOnly = true
        preferredFramesPerSecond = 120
        layer?.isOpaque = true
        delegate = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    // MARK: MTKViewDelegate

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        notifyResize()
    }

    func draw(in view: MTKView) {
        controller?.draw(in: view)
    }

    // MARK: Layout / appearance

    private func notifyResize() {
        controller?.viewDidResize(to: bounds.size, backingScale: window?.backingScaleFactor ?? 2)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        notifyResize()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        notifyResize()
        controller?.refreshAppearance()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        notifyResize()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        controller?.refreshAppearance()
    }

    // MARK: Input

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    private func point(_ event: NSEvent) -> CGPoint {
        convert(event.locationInWindow, from: nil)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        controller?.mouseDown(at: point(event), button: 0, modifiers: event.modifierFlags, clickCount: event.clickCount)
    }
    override func mouseDragged(with event: NSEvent) { controller?.mouseDragged(to: point(event)) }
    override func mouseUp(with event: NSEvent) { controller?.mouseUp(at: point(event)) }

    override func rightMouseDown(with event: NSEvent) {
        controller?.mouseDown(at: point(event), button: 1, modifiers: event.modifierFlags, clickCount: event.clickCount)
    }
    override func rightMouseDragged(with event: NSEvent) { controller?.mouseDragged(to: point(event)) }
    override func rightMouseUp(with event: NSEvent) { controller?.mouseUp(at: point(event)) }

    override func otherMouseDown(with event: NSEvent) {
        controller?.mouseDown(at: point(event), button: 2, modifiers: event.modifierFlags, clickCount: event.clickCount)
    }
    override func otherMouseDragged(with event: NSEvent) { controller?.mouseDragged(to: point(event)) }
    override func otherMouseUp(with event: NSEvent) { controller?.mouseUp(at: point(event)) }

    // Mouse-moved events drive the paint brush cursor.
    private var hoverArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseMoved(with event: NSEvent) { controller?.mouseMoved(to: point(event)) }
    override func mouseEntered(with event: NSEvent) { controller?.mouseMoved(to: point(event)) }
    override func mouseExited(with event: NSEvent) { controller?.mouseExited() }

    override func scrollWheel(with event: NSEvent) {
        controller?.scroll(dx: Float(event.scrollingDeltaX), dy: Float(event.scrollingDeltaY),
                           precise: event.hasPreciseScrollingDeltas, modifiers: event.modifierFlags, at: point(event))
    }

    override func magnify(with event: NSEvent) {
        controller?.magnify(by: Float(event.magnification), at: point(event))
    }

    override func smartMagnify(with event: NSEvent) {
        controller?.frameAll(objectsOnly: true)
    }
}

/// SwiftUI wrapper around the Metal view driven by a `ViewportController`.
public struct ViewportView: NSViewRepresentable {
    private let controller: ViewportController

    public init(controller: ViewportController) {
        self.controller = controller
    }

    public func makeNSView(context: Context) -> NSView {
        controller.makeView()
    }

    public func updateNSView(_ nsView: NSView, context: Context) {}
}
