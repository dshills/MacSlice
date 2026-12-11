import AppKit
import SwiftUI
import SliceIO
import SliceRender

@main
struct MacSliceApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var state = AppState.shared
    @StateObject private var mcp = MCPController.shared

    var body: some Scene {
        Window("MacSlice", id: "main") {
            ContentView()
                .environmentObject(state)
                .environmentObject(mcp)
                .frame(minWidth: 1040, minHeight: 660)
        }
        .defaultSize(width: 1480, height: 920)
        .commands {
            AppCommands(state: state)
            CalibrationCommands(state: state)
        }

        Window("MacSlice Help", id: "help") {
            HelpView()
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        Settings {
            PreferencesView()
                .environmentObject(state)
                .environmentObject(mcp)
        }
    }
}

extension Notification.Name {
    /// A mouse button went down in a window; `userInfo["point"]` is where, in SwiftUI's global space.
    static let clickAway = Notification.Name("MacSlice.clickAway")
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var keyMonitor: Any?
    private var clickMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
        MCPController.shared.startIfEnabled()
        installKeyMonitor()
        installClickAwayMonitor()
        // Give the window a beat to appear so the undo manager and viewport are attached.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 300_000_000)
            AppState.shared.handleLaunchArguments()
        }
    }

    /// A click anywhere outside the text field being edited ends the edit, so a value pill or a
    /// rename field commits when the user clicks away instead of staying open.
    private func installClickAwayMonitor() {
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { event in
            guard let window = event.window, let content = window.contentView else { return event }
            // Value pills close themselves: they are told where the click landed, in the
            // top-left-origin coordinates SwiftUI calls `.global`.
            var point = content.convert(event.locationInWindow, from: nil)
            if !content.isFlipped { point.y = content.bounds.height - point.y }
            NotificationCenter.default.post(name: .clickAway, object: window, userInfo: ["point": point])

            // Any other text field gives up the keyboard, which commits it.
            guard let responder = window.firstResponder as? NSView else { return event }
            var field: NSView?
            if responder is NSTextField {
                field = responder
            } else if let editor = responder as? NSTextView, editor.isFieldEditor {
                var view: NSView? = editor
                while let current = view, !(current is NSTextField) { view = current.superview }
                field = view ?? editor
            }
            guard let field else { return event }
            let hit = content.superview?.hitTest(event.locationInWindow)
            if hit == nil || !hit!.isDescendant(of: field) {
                window.makeFirstResponder(nil)
            }
            return event
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        // A MacSlice project replaces the plate; anything else is imported into it.
        AppState.shared.openFiles(urls)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        AppState.shared.confirmCloseDocumentBeforeQuit() ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        MCPController.shared.stop()
    }

    /// Viewport-style shortcuts that must not steal keys from text fields.
    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let consumed = MainActor.assumeIsolated { AppDelegate.handleKeyDown(event) }
            return consumed ? nil : event
        }
    }

    /// Returns true when the event was handled and must not be delivered further.
    @MainActor
    private static func handleKeyDown(_ event: NSEvent) -> Bool {
        let state = AppState.shared
        guard let window = event.window, window === state.mainWindow else { return false }
        let responder = window.firstResponder
        if responder is NSText { return false }
        let inList = responder is NSTableView
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let plain = flags.subtracting([.numericPad, .function, .capsLock, .shift]).isEmpty

        switch event.keyCode {
        case 51 where plain, 117 where plain: // delete, forward delete
            guard !state.selection.isEmpty else { return false }
            state.deleteSelection()
            return true
        case 126 where plain && !inList, 125 where plain && !inList: // up / down
            guard state.mode == .preview, state.layerCount > 0 else { return false }
            let step = flags.contains(.shift) ? 10 : 1
            state.stepTopLayer(by: event.keyCode == 126 ? step : -step)
            return true
        case 49 where plain: // space
            guard state.mode == .preview, state.layerCount > 0 else { return false }
            state.togglePlayback()
            return true
        case 53 where plain: // escape
            if state.isSlicing {
                state.cancelSlice()
                return true
            }
            if !state.selection.isEmpty {
                state.selection = []
                return true
            }
            return false
        case 0 where flags.subtracting([.capsLock]) == .command: // ⌘A
            guard !state.project.objects.isEmpty else { return false }
            state.selectAll()
            return true
        default:
            return false
        }
    }
}

// MARK: - Menus

struct AppCommands: Commands {
    @AppStorage("ui.showLedger") private var showLedger = true
    @ObservedObject var state: AppState
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New") { state.newDocument() }
                .keyboardShortcut("n", modifiers: .command)
            Button("Open…") { state.presentOpenPanel() }
                .keyboardShortcut("o", modifiers: .command)
            Menu("Open Recent") {
                ForEach(state.document.recents, id: \.self) { url in
                    Button(url.lastPathComponent) { state.openRecentDocument(url) }
                }
                if !state.document.recents.isEmpty { Divider() }
                Button("Clear Menu") { state.clearRecentDocuments() }
                    .disabled(state.document.recents.isEmpty)
            }
            Divider()
            Button("Import…") { state.presentImportPanel() }
                .keyboardShortcut("i", modifiers: .command)
            Menu("Add Shape") {
                ForEach(Primitives.catalog) { info in
                    Button {
                        state.addPrimitive(info)
                    } label: {
                        Label(info.name, systemImage: info.symbol)
                    }
                }
                Divider()
                HelperVolumeMenus(state: state)
            }
        }

        CommandGroup(replacing: .saveItem) {
            // Replacing this group drops the system's Close item, so put it back. `performClose`
            // goes through the window's "should close?" check, which asks about unsaved changes.
            Button("Close") { (NSApp.keyWindow ?? NSApp.mainWindow ?? state.mainWindow)?.performClose(nil) }
                .keyboardShortcut("w", modifiers: .command)
            Button("Save") { state.save() }
                .keyboardShortcut("s", modifiers: .command)
            Button("Save As…") { state.saveAs() }
                .keyboardShortcut("s", modifiers: [.command, .shift])
            Divider()
            Menu("Export") {
                Button("G-code…") { state.exportGCode() }
                    .keyboardShortcut("e", modifiers: .command)
                    .disabled(!state.canExportGCode)
                Button(state.selection.isEmpty ? "Plate as STL…" : "Selection as STL…") { state.exportSTL() }
                    .keyboardShortcut("e", modifiers: [.command, .shift])
                    .disabled(state.project.objects.isEmpty)
                Button("Plate as 3MF…") { state.export3MF() }
                    .disabled(!state.hasPrintableObjects)
            }
        }

        CommandGroup(after: .pasteboard) {
            Divider()
            Button("Duplicate") { state.duplicateSelection() }
                .keyboardShortcut("d", modifiers: .command)
                .disabled(state.selection.isEmpty)
            Button("Delete Selected Objects") { state.deleteSelection() }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(state.selection.isEmpty)
            Button("Select All Objects") { state.selectAll() }
                .keyboardShortcut("a", modifiers: [.command, .option])
                .disabled(state.project.objects.isEmpty)
            Button("Deselect All") { state.selection = [] }
                .disabled(state.selection.isEmpty)
        }

        CommandGroup(before: .sidebar) {
            Button("Prepare") { state.mode = .prepare }
                .keyboardShortcut("1", modifiers: .command)
            Button("Preview") { state.mode = .preview }
                .keyboardShortcut("2", modifiers: .command)
            Divider()
            Menu("Camera") {
                Button("Isometric") { state.viewport.setCamera(.isometric) }
                    .keyboardShortcut("0", modifiers: .command)
                Button("Top") { state.viewport.setCamera(.top) }
                    .keyboardShortcut("7", modifiers: .command)
                Button("Front") { state.viewport.setCamera(.front) }
                    .keyboardShortcut("8", modifiers: .command)
                Button("Right") { state.viewport.setCamera(.right) }
                    .keyboardShortcut("9", modifiers: .command)
                Button("Back") { state.viewport.setCamera(.back) }
                Button("Left") { state.viewport.setCamera(.left) }
                Button("Bottom") { state.viewport.setCamera(.bottom) }
                Divider()
                Button("Frame Build Plate") { state.viewport.frameAll(objectsOnly: false) }
                    .keyboardShortcut("f", modifiers: [.command, .shift])
                Button("Frame Objects") { state.viewport.frameAll(objectsOnly: true) }
                    .keyboardShortcut("f", modifiers: [.command, .option])
                    .disabled(state.project.objects.isEmpty)
            }
            Toggle("Show Overhangs", isOn: $state.showOverhangs)
                .keyboardShortcut("h", modifiers: [.command, .shift])
            Toggle("Advanced Settings", isOn: $state.showAdvancedSettings)
            Toggle("Show Ledger", isOn: $showLedger)
                .keyboardShortcut("s", modifiers: [.command, .control])
            Divider()
            Picker("Paint", selection: $state.paintTool) {
                ForEach(PaintTool.allCases) { tool in
                    Text(tool.menuTitle).tag(tool)
                }
            }
            .pickerStyle(.inline)
            .disabled(state.mode != .prepare || (!state.hasPaintableObjects && state.paintTool == .off))
            Divider()
        }

        CommandMenu("Slice") {
            Button("Slice Now") { state.sliceNow() }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(!state.hasPrintableObjects)
            Button("Cancel Slicing") { state.cancelSlice() }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(!state.isSlicing)
            Toggle("Auto-slice After Changes", isOn: $state.autoSlice)
            Divider()
            Button("Arrange All") { state.arrange() }
                .keyboardShortcut("a", modifiers: [.command, .shift])
                .disabled(state.project.objects.isEmpty)
            Button("Lay Flat") { state.layFlat() }
                .keyboardShortcut("l", modifiers: .command)
                .disabled(state.project.objects.isEmpty)
            Button("Drop to Bed") { state.dropToBed() }
                .disabled(state.selection.isEmpty)
            Button("Centre on Bed") { state.centerOnBed() }
                .disabled(state.selection.isEmpty)
            Divider()
            Button("Show All Layers") { state.showAllLayers() }
                .disabled(state.layerCount == 0)
        }

        CommandGroup(replacing: .help) {
            Button("MacSlice Help") { openWindow(id: "help") }
                .keyboardShortcut("?", modifiers: .command)
        }
    }
}
