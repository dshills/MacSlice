import Foundation
import SliceKit
import SliceProfiles
import SliceEngine

/// What the MCP tools operate on. The app implements this over its live document (so AI edits appear
/// on screen); `HeadlessHost` implements it in memory for the command-line server.
public protocol ProjectHost: AnyObject, Sendable {
    /// Current document.
    func model() async -> ProjectModel
    /// Atomically mutates the document. The app applies this on the main actor with undo registration.
    func update<T: Sendable>(_ body: @Sendable (inout ProjectModel) throws -> T) async throws -> T
    /// Slices the current document (the app shows progress and switches to the preview).
    func slice() async throws -> SliceResult
    /// Most recent successful slice that still matches the document, if any.
    func lastSliceResult() async -> SliceResult?
    /// PNG of the 3D view (`preview` = tool paths instead of solid models). nil when rendering is unavailable.
    func renderPNG(width: Int, height: Int, preview: Bool) async -> Data?
}

/// In-memory host with no UI.
public final class HeadlessHost: ProjectHost, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: ProjectModel?
    private var revision = 0
    private var cached: (revision: Int, result: SliceResult)?

    /// - Parameter model: starting document; when nil an empty document with
    ///   `ProfileLibrary.defaultSettings` is created on first use.
    public init(model: ProjectModel? = nil) {
        self.storage = model
    }

    /// Must be called with `lock` held.
    private func currentLocked() -> ProjectModel {
        if let m = storage { return m }
        let m = ProjectModel(settings: ProfileLibrary.defaultSettings)
        storage = m
        return m
    }

    public func model() async -> ProjectModel {
        lock.withLock { currentLocked() }
    }

    public func update<T: Sendable>(_ body: @Sendable (inout ProjectModel) throws -> T) async throws -> T {
        try lock.withLock {
            var copy = currentLocked()
            let out = try body(&copy)
            storage = copy
            revision += 1
            cached = nil
            return out
        }
    }

    public func slice() async throws -> SliceResult {
        let (snapshot, rev) = lock.withLock { (currentLocked(), revision) }
        let cancelFlag = CancelFlag()
        let result: SliceResult = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<SliceResult, Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let r = try SliceEngine.slice(objects: snapshot.objects.filter { $0.isVisible },
                                                      settings: snapshot.settings,
                                                      progress: { _ in },
                                                      isCancelled: { cancelFlag.isSet })
                        cont.resume(returning: r)
                    } catch {
                        cont.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancelFlag.set()
        }
        lock.withLock {
            if revision == rev { cached = (rev, result) }
        }
        return result
    }

    public func lastSliceResult() async -> SliceResult? {
        lock.withLock {
            guard let c = cached, c.revision == revision else { return nil }
            return c.result
        }
    }

    public func renderPNG(width: Int, height: Int, preview: Bool) async -> Data? {
        nil
    }
}

final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var isSet: Bool { lock.withLock { flag } }
    func set() { lock.withLock { flag = true } }
}
