import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SliceIO
import SliceKit
import SliceProfiles

// Project files: New, Open, Open Recent, Save, Save As, the "save changes?" prompt and the window's
// document chrome. A project is a 3MF with MacSlice metadata (see `ProjectFile`); a 3MF without it
// is treated as models and imported into the current plate.

/// What the app knows about the project file behind the window.
struct DocumentState: Equatable {
    /// Where the project was opened from or last saved to; nil for an untitled plate.
    var url: URL?
    /// True when the plate or settings changed since the last save or open.
    var isEdited = false
    /// Bumped on every edit, so a save that finishes after a newer edit leaves the plate marked edited.
    var changeCount = 0
    /// Recently opened or saved projects, newest first.
    var recents: [URL] = []
}

/// Guards against stacking two "save changes?" prompts (⌘O pressed twice, say).
@MainActor private var documentPromptIsActive = false

/// The change count the user chose not to save when the window closed. Closing the last window
/// quits the app, and that quit must not ask the question they have just answered.
@MainActor private var discardedChangeCount: Int?

private let recentProjectsKey = "document.recentProjects"
private let maxRecentProjects = 10

extension AppState {
    static var projectContentType: UTType {
        UTType(filenameExtension: ProjectFile.fileExtension) ?? .data
    }

    // MARK: - Derived

    /// File name without extension, or "Untitled".
    var documentDisplayName: String {
        document.url.map { $0.deletingPathExtension().lastPathComponent } ?? "Untitled"
    }

    /// True when quitting, New or Open would lose work. An untitled, empty plate has nothing to
    /// lose: its settings are kept in the app's preferences anyway.
    var hasUnsavedChanges: Bool {
        document.isEdited && (document.url != nil || !project.objects.isEmpty)
    }

    var windowTitle: String {
        let name: String
        if document.url != nil || !project.objects.isEmpty {
            name = documentDisplayName
        } else {
            name = "MacSlice"
        }
        return hasUnsavedChanges ? name + " — Edited" : name
    }

    // MARK: - Hooks (called from AppState.swift)

    /// Every committed change to the plate or settings, including undo and redo, lands here.
    func noteDocumentEdited() {
        var d = document
        d.changeCount &+= 1
        d.isEdited = true
        document = d
    }

    func documentStateDidChange(from old: DocumentState) {
        if document.recents != old.recents {
            UserDefaults.standard.set(document.recents.map(\.path), forKey: recentProjectsKey)
        }
        syncDocumentWindow()
    }

    /// Edited dot in the close button and the proxy icon in the title bar.
    func syncDocumentWindow(_ window: NSWindow? = nil) {
        guard let window = window ?? mainWindow else { return }
        MainWindowCloseGuard.install(on: window)
        let edited = hasUnsavedChanges
        if window.isDocumentEdited != edited { window.isDocumentEdited = edited }
        if window.representedURL != document.url { window.representedURL = document.url }
    }

    nonisolated static func storedRecentDocuments() -> [URL] {
        let paths = UserDefaults.standard.stringArray(forKey: recentProjectsKey) ?? []
        return paths.prefix(maxRecentProjects)
            .filter { FileManager.default.fileExists(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }

    // MARK: - New

    func newDocument() {
        Task {
            guard await confirmCloseDocument() else { return }
            replaceProject(with: ProjectModel(objects: [], settings: project.settings))
            markClean(url: nil)
        }
    }

    // MARK: - Open

    func presentOpenPanel() {
        let panel = NSOpenPanel()
        panel.title = "Open"
        panel.message = "Open a MacSlice project, or choose models to add to the plate."
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = Self.importContentTypes
        if let folder = document.url?.deletingLastPathComponent() { panel.directoryURL = folder }
        Task {
            guard await run(panel) == .OK else { return }
            await open(panel.urls)
        }
    }

    /// Entry point for the Open panel, Open Recent, Finder double-clicks and files dropped on the
    /// Dock icon. The first MacSlice project among `urls` replaces the plate (after offering to save
    /// the current one); everything else is imported into the plate as models.
    func openFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        Task { await open(urls) }
    }

    func openRecentDocument(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            document.recents.removeAll { $0 == url }
            alert = AlertInfo(title: "The project could not be found",
                              message: "“\(url.lastPathComponent)” has been moved or deleted.")
            return
        }
        openFiles([url])
    }

    func clearRecentDocuments() {
        document.recents = []
        NSDocumentController.shared.clearRecentDocuments(nil)
    }

    private func open(_ urls: [URL]) async {
        var projectURL: URL?
        var models: [URL] = []
        for url in urls {
            if projectURL == nil, url.pathExtension.lowercased() == ProjectFile.fileExtension,
               await Self.isProjectFile(url) {
                projectURL = url
            } else {
                models.append(url)
            }
        }
        if let projectURL {
            guard await openProject(at: projectURL) else { return }
        }
        if !models.isEmpty { importFiles(models) }
    }

    private nonisolated static func isProjectFile(_ url: URL) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return false }
            return ProjectFile.isProject(data)
        }.value
    }

    private func openProject(at url: URL) async -> Bool {
        guard await confirmCloseDocument() else { return false }
        setBusyMessage("Opening \(url.lastPathComponent)…")
        // Settings the file does not have (it was saved by an older version) take the stock values.
        let defaults = ProfileLibrary.defaultSettings
        let outcome = await Task.detached(priority: .userInitiated) {
            Result { try ProjectFile.load(try Data(contentsOf: url, options: .mappedIfSafe), defaults: defaults) }
        }.value
        setBusyMessage(nil)
        switch outcome {
        case .success(let loaded):
            replaceProject(with: loaded)
            markClean(url: url)
            return true
        case .failure(let error):
            alert = AlertInfo(title: "Could not open “\(url.lastPathComponent)”", message: error.localizedDescription)
            return false
        }
    }

    // MARK: - Save

    func save() {
        Task { await saveDocument() }
    }

    func saveAs() {
        Task { await saveDocumentAs() }
    }

    /// Saves to the project's file, asking for a location first when it has none.
    @discardableResult
    func saveDocument() async -> Bool {
        guard let url = document.url else { return await saveDocumentAs() }
        return await write(to: url)
    }

    @discardableResult
    func saveDocumentAs() async -> Bool {
        let panel = makeSavePanel()
        guard await run(panel) == .OK, let url = panel.url else { return false }
        return await write(to: url)
    }

    private func makeSavePanel() -> NSSavePanel {
        let panel = NSSavePanel()
        panel.title = "Save Project"
        panel.allowedContentTypes = [Self.projectContentType]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = suggestedProjectName + "." + ProjectFile.fileExtension
        if let folder = document.url?.deletingLastPathComponent() { panel.directoryURL = folder }
        return panel
    }

    private var suggestedProjectName: String {
        if document.url != nil { return documentDisplayName }
        let models = project.objects.filter { $0.role == .model }
        guard let first = models.first else { return "Untitled" }
        return Fmt.sanitizedFileName(models.count == 1 ? first.name : "\(first.name) and \(models.count - 1) more")
    }

    private func write(to url: URL) async -> Bool {
        let snapshot = project
        let count = document.changeCount
        setBusyMessage("Saving \(url.lastPathComponent)…")
        let outcome = await Task.detached(priority: .userInitiated) {
            Result { try ProjectFile.data(for: snapshot).write(to: url, options: .atomic) }
        }.value
        setBusyMessage(nil)
        switch outcome {
        case .success:
            markClean(url: url, ifChangeCountIs: count)
            return true
        case .failure(let error):
            alert = AlertInfo(title: "Could not save “\(url.lastPathComponent)”", message: error.localizedDescription)
            return false
        }
    }

    /// Records `url` as the project's file. The plate stays marked edited when it changed while the
    /// save was running.
    private func markClean(url: URL?, ifChangeCountIs count: Int? = nil) {
        var d = document
        d.url = url
        if count == nil || d.changeCount == count { d.isEdited = false }
        if let url {
            d.recents = Array(([url] + d.recents.filter { $0 != url }).prefix(maxRecentProjects))
            NSDocumentController.shared.noteNewRecentDocumentURL(url)
        }
        document = d
    }

    // MARK: - Export

    /// A plain 3MF of the printed models for other slicers: no MacSlice settings, no helper volumes.
    func export3MF() {
        let snapshot = project
        guard !snapshot.printedObjects.isEmpty else {
            alert = AlertInfo(title: "Nothing to export", message: "Add a model to the build plate first.")
            return
        }
        let panel = NSSavePanel()
        panel.title = "Export 3MF"
        panel.message = "Exports the printed models only. Use Save to keep settings, modifiers and paint."
        panel.allowedContentTypes = [Self.projectContentType]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = Fmt.sanitizedFileName(
            snapshot.printedObjects.count == 1 ? snapshot.printedObjects[0].name : "MacSlice_plate") + ".3mf"
        Task {
            guard await run(panel) == .OK, let url = panel.url else { return }
            setBusyMessage("Exporting 3MF…")
            let outcome = await Task.detached(priority: .userInitiated) {
                Result { try MeshIO.threeMFData(for: snapshot).write(to: url, options: .atomic) }
            }.value
            setBusyMessage(nil)
            if case .failure(let error) = outcome {
                alert = AlertInfo(title: "Could not export 3MF", message: error.localizedDescription)
            }
        }
    }

    // MARK: - Save changes?

    /// Asks what to do with unsaved changes before the plate is replaced. Returns true when it is
    /// safe to go ahead (nothing to lose, saved, or the user chose not to save).
    func confirmCloseDocument() async -> Bool {
        guard hasUnsavedChanges else { return true }
        guard !documentPromptIsActive else { return false }
        documentPromptIsActive = true
        defer { documentPromptIsActive = false }

        let alert = makeSaveChangesAlert()
        let response: NSApplication.ModalResponse
        if let window = sheetWindow {
            response = await alert.beginSheetModal(for: window)
        } else {
            response = alert.runModal()
        }
        switch response {
        case .alertFirstButtonReturn: return await saveDocument()
        case .alertThirdButtonReturn: return true
        default: return false
        }
    }

    /// The window's close button, File ▸ Close and ⌘W all end up here. With unsaved changes the
    /// window stays open while a sheet asks what to do with them, and closes afterwards unless the
    /// user cancels or the save does not go through. Returns true when it may close right away.
    func mainWindowShouldClose(_ window: NSWindow) -> Bool {
        guard hasUnsavedChanges else { return true }
        Task {
            guard await confirmCloseDocument() else { return }
            // Still unsaved after a yes means "Don't Save".
            discardedChangeCount = hasUnsavedChanges ? document.changeCount : nil
            window.close()
        }
        return false
    }

    /// The same question when quitting. Synchronous and app-modal, so it also works after the
    /// window has been closed. Returns true when the app may quit.
    func confirmCloseDocumentBeforeQuit() -> Bool {
        guard hasUnsavedChanges else { return true }
        // Already answered with "Don't Save" when the window closed, and nothing changed since.
        if discardedChangeCount == document.changeCount, mainWindow?.isVisible != true { return true }
        guard !documentPromptIsActive else { return false }
        documentPromptIsActive = true
        defer { documentPromptIsActive = false }

        switch makeSaveChangesAlert().runModal() {
        case .alertFirstButtonReturn:
            var target = document.url
            if target == nil {
                let panel = makeSavePanel()
                guard panel.runModal() == .OK else { return false }
                target = panel.url
            }
            guard let url = target else { return false }
            do {
                try ProjectFile.data(for: project).write(to: url, options: .atomic)
                markClean(url: url)
                return true
            } catch {
                let failure = NSAlert()
                failure.alertStyle = .warning
                failure.messageText = "Could not save “\(url.lastPathComponent)”"
                failure.informativeText = error.localizedDescription
                failure.runModal()
                return false
            }
        case .alertThirdButtonReturn:
            return true
        default:
            return false
        }
    }

    private func makeSaveChangesAlert() -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Do you want to save the changes made to “\(documentDisplayName)”?"
        alert.informativeText = "Your changes will be lost if you don’t save them."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        let discard = alert.addButton(withTitle: "Don’t Save")
        discard.hasDestructiveAction = true
        return alert
    }

    // MARK: - Panels

    /// The main window when a sheet can be attached to it.
    private var sheetWindow: NSWindow? {
        guard let window = mainWindow, window.isVisible, window.attachedSheet == nil else { return nil }
        return window
    }

    private func run(_ panel: NSSavePanel) async -> NSApplication.ModalResponse {
        if let window = sheetWindow {
            return await panel.beginSheetModal(for: window)
        }
        return panel.runModal()
    }
}

// MARK: - Closing the window

/// SwiftUI owns the delegate of a `Window` scene's window and offers no "may this window close?"
/// hook. This object stands in front of SwiftUI's delegate, answers that one question and passes
/// every other delegate message straight through.
private final class MainWindowCloseGuard: NSObject, NSWindowDelegate {
    private static var associationKey: UInt8 = 0
    private weak var forwarded: NSWindowDelegate?

    /// Puts a guard on `window` unless it already has one. Safe to call often: if SwiftUI installs a
    /// new delegate later, the next call wraps that one.
    @MainActor
    static func install(on window: NSWindow) {
        if window.delegate is MainWindowCloseGuard { return }
        let closeGuard = MainWindowCloseGuard()
        closeGuard.forwarded = window.delegate
        // The window does not retain its delegate, so tie the guard's lifetime to the window.
        objc_setAssociatedObject(window, &associationKey, closeGuard, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        window.delegate = closeGuard
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard AppState.shared.mainWindowShouldClose(sender) else { return false }
        return forwarded?.windowShouldClose?(sender) ?? true
    }

    override func responds(to aSelector: Selector!) -> Bool {
        super.responds(to: aSelector) || (forwarded?.responds(to: aSelector) ?? false)
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        forwarded
    }
}

// MARK: - Window chrome

extension View {
    /// Titles the window after the project and keeps its proxy icon and edited dot up to date.
    func documentWindowChrome() -> some View {
        modifier(DocumentWindowChrome())
    }
}

private struct DocumentWindowChrome: ViewModifier {
    @EnvironmentObject private var state: AppState

    func body(content: Content) -> some View {
        content
            .navigationTitle(state.windowTitle)
            .background(WindowAccessor { window in
                state.syncDocumentWindow(window)
            })
    }
}
