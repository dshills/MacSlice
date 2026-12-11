import AppKit
import SliceIO
import SliceKit
import SwiftUI
import XCTest

/// Base class for tests that need the app's state. Every test starts on an empty preferences domain,
/// emptied again afterwards, so nothing here reads or changes what the real app has saved.
@MainActor
class AppTestCase: XCTestCase {
    /// Never the app's own domain (`com.macslice.app`). One name for every test, so the scheme runs
    /// these tests one at a time (`parallelizable: false` in project.yml).
    private static let suiteName = "com.macslice.app.tests"
    private(set) var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        defaults = try XCTUnwrap(UserDefaults(suiteName: Self.suiteName))
        defaults.removePersistentDomain(forName: Self.suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: Self.suiteName)
        defaults = nil
        try await super.tearDown()
    }

    /// Emptying a domain leaves an empty file in ~/Library/Preferences; once the class is done, let
    /// the preferences daemon finish writing it and then remove it.
    override class func tearDown() {
        CFPreferencesAppSynchronize(suiteName as CFString)
        Thread.sleep(forTimeInterval: 0.3)
        let file = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Preferences/\(suiteName).plist")
        try? FileManager.default.removeItem(at: file)
        super.tearDown()
    }

    /// A fresh app state on the built-in default profiles. Slicing after every change is off unless a
    /// test asks for it, so a test decides when the plate is sliced.
    func makeState(autoSlice: Bool = false) -> AppState {
        let state = AppState(defaults: defaults)
        state.autoSlice = autoSlice
        state.switchToPreviewAfterSlicing = false
        return state
    }

    /// Puts one of the built-in shapes on the plate and returns its id.
    @discardableResult
    func addShape(_ id: String = "cube", to state: AppState, file: StaticString = #filePath, line: UInt = #line) throws -> UUID {
        let info = try XCTUnwrap(Primitives.catalog.first { $0.id == id }, "no built-in shape \(id)", file: file, line: line)
        let mesh = info.make()
        state.addMeshes([mesh.name.isEmpty ? mesh.renamed(info.name) : mesh], actionName: "Add \(info.name)")
        return try XCTUnwrap(state.project.objects.last?.id, file: file, line: line)
    }

    /// Lays a view out in a window that is never shown, the way the ledger hosts it.
    func host<V: View>(_ view: V, state: AppState, width: CGFloat = 320, height: CGFloat = 700, dark: Bool = true) -> HostedView {
        HostedView(AnyView(view.environmentObject(state).defaultAppStorage(defaults)),
                   size: CGSize(width: width, height: height), dark: dark)
    }
}

/// A SwiftUI view laid out off screen.
@MainActor
final class HostedView {
    let hosting: NSHostingView<AnyView>
    private let window: NSWindow
    let size: CGSize

    init(_ root: AnyView, size: CGSize, dark: Bool) {
        self.size = size
        hosting = NSHostingView(rootView: AnyView(root.frame(width: size.width, height: size.height)))
        window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless],
                          backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = hosting
        settle()
    }

    /// Lets `onAppear`, preference changes and published updates land, then lays out again.
    func settle(for seconds: TimeInterval = 0.05) {
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        hosting.layoutSubtreeIfNeeded()
    }

    /// What the view draws, one pixel per point.
    func bitmap() throws -> NSBitmapImageRep {
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        return rep
    }

    /// Every accessibility element in the view, outermost first. SwiftUI only builds its accessibility
    /// tree once something asks for it, which is what the first line does.
    func accessibilityElements() -> [AccessibilityElement] {
        NSApplication.shared.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        settle()
        var found: [AccessibilityElement] = []
        var seen = Set<ObjectIdentifier>()
        func walk(_ any: Any, parentRole: String, depth: Int) {
            guard depth < 80, let object = any as? NSObject, seen.insert(ObjectIdentifier(object)).inserted else { return }
            let element = AccessibilityElement(object: object, parentRole: parentRole)
            found.append(element)
            let selector = #selector(NSAccessibilityProtocol.accessibilityChildren)
            guard object.responds(to: selector), let children = object.perform(selector)?.takeUnretainedValue() as? [Any] else { return }
            for child in children { walk(child, parentRole: element.role, depth: depth + 1) }
        }
        walk(hosting, parentRole: "", depth: 0)
        return found
    }

    /// Every piece of text the view exposes to assistive technology, in reading order.
    func accessibleText() -> [String] {
        accessibilityElements().flatMap { [$0.label, $0.value, $0.title] }.filter { !$0.isEmpty }
    }

    /// The first element with this role whose label, title or value is `name`.
    func element(_ role: String, named name: String, file: StaticString = #filePath, line: UInt = #line) throws -> AccessibilityElement {
        try XCTUnwrap(accessibilityElements().first { $0.role == role && $0.names.contains(name) },
                      "no \(role) named “\(name)”", file: file, line: line)
    }
}

/// One node of a view's accessibility tree.
@MainActor
struct AccessibilityElement {
    let object: NSObject
    let role: String
    let label: String
    let value: String
    let title: String
    let frame: CGRect
    /// Role of the element this one sits in ("" at the top).
    let parentRole: String

    init(object: NSObject, parentRole: String) {
        self.object = object
        self.parentRole = parentRole
        // Read through the Objective-C selectors: a SwiftUI label can come back as an attributed
        // string, which the Swift-typed accessors cannot bridge.
        func text(_ selector: Selector) -> String {
            guard object.responds(to: selector), let raw = object.perform(selector)?.takeUnretainedValue() else { return "" }
            if let string = raw as? String { return string }
            if let attributed = raw as? NSAttributedString { return attributed.string }
            return ""
        }
        role = text(#selector(NSAccessibilityProtocol.accessibilityRole))
        label = text(#selector(NSAccessibilityProtocol.accessibilityLabel))
        value = text(#selector(NSAccessibilityProtocol.accessibilityValue))
        title = text(#selector(NSAccessibilityProtocol.accessibilityTitle))
        // Screen coordinates; the window is never shown and sits at the origin, so x is the distance
        // from the view's leading edge.
        frame = (object.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue ?? .zero
    }

    var names: [String] { [label, title, value].filter { !$0.isEmpty } }
    var name: String { names.first ?? "" }

    /// Does what a click on the element does.
    func press(file: StaticString = #filePath, line: UInt = #line) {
        let selector = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
        guard object.responds(to: selector) else {
            return XCTFail("\(role) “\(name)” cannot be pressed", file: file, line: line)
        }
        _ = object.perform(selector)
    }
}

extension NSBitmapImageRep {
    /// The pixel at a point measured from the top-left corner, as 0–255 sRGB-ish components.
    func rgb(x: Int, y: Int) -> [Int] {
        guard let c = colorAt(x: x, y: y) else { return [] }
        return [c.redComponent, c.greenComponent, c.blueComponent].map { Int(($0 * 255).rounded()) }
    }

    /// How many different colours a coarse grid of samples finds: 1 means nothing was drawn.
    func distinctColours(step: Int = 4) -> Int {
        var colours = Set<[Int]>()
        for y in stride(from: 0, to: pixelsHigh, by: step) {
            for x in stride(from: 0, to: pixelsWide, by: step) { colours.insert(rgb(x: x, y: y)) }
        }
        return colours.count
    }
}
