import Foundation
import SliceKit

/// Entry point of the slicing pipeline.
public enum SliceEngine {
    /// Slices all visible objects with the given settings. Thread-safe and blocking — call off the main thread.
    /// - Parameters:
    ///   - progress: called from arbitrary threads with a stage label and overall fraction.
    ///   - isCancelled: polled frequently; when it returns true the call throws `SliceError.cancelled`.
    public static func slice(objects: [SceneObject],
                             settings: PrintSettings,
                             progress: @escaping @Sendable (SliceProgress) -> Void = { _ in },
                             isCancelled: @escaping @Sendable () -> Bool = { false }) throws -> SliceResult {
        try SlicePipeline(objects: objects, settings: settings, progress: progress, isCancelled: isCancelled).run()
    }
}

public enum GCodeWriter {
    /// Renders the planned moves as G-code for the printer flavor in `result.settings`.
    public static func gcode(for result: SliceResult) -> String {
        GCodeEmitter(result: result).emit()
    }
}
