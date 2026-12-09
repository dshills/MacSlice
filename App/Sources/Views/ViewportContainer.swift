import SwiftUI
import UniformTypeIdentifiers
import SliceIO
import SliceKit
import SliceRender

/// The 3D view plus every floating control layered on top of it.
struct ViewportContainer: View {
    @EnvironmentObject private var state: AppState
    @State private var isDropTargeted = false

    var body: some View {
        ZStack {
            ViewportView(controller: state.viewport)

            if state.project.objects.isEmpty {
                EmptyStateView()
            }

            if state.mode == .preview {
                PreviewOverlays(viewport: state.viewport)
            }
        }
        .overlay(alignment: .bottomLeading) {
            ViewControls()
                .padding(14)
        }
        .overlay(alignment: .top) {
            StatusHUD()
                .padding(.top, 14)
        }
        .overlay(alignment: .topLeading) {
            if state.isPaintActive {
                PaintPanel()
                    .padding(14)
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [10, 6]))
                    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .padding(10)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers)
        }
        .animation(.easeInOut(duration: 0.18), value: state.mode)
        .animation(.easeInOut(duration: 0.18), value: state.paintTool)
        .animation(.easeInOut(duration: 0.18), value: state.project.objects.isEmpty)
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !fileProviders.isEmpty else { return false }
        let group = DispatchGroup()
        let collector = URLCollector()
        for provider in fileProviders {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url { collector.add(url) }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            let urls = collector.urls
            Task { @MainActor in AppState.shared.importFiles(urls) }
        }
        return true
    }
}

private final class URLCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [URL] = []

    func add(_ url: URL) {
        lock.lock()
        storage.append(url)
        lock.unlock()
    }

    var urls: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

// MARK: - Empty state

private struct EmptyStateView: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        GlassPanel(cornerRadius: 20, padding: 28) {
            VStack(spacing: 14) {
                Image(systemName: "square.and.arrow.down.on.square")
                    .font(.system(size: 46, weight: .light))
                    .foregroundStyle(Color.accentColor)
                    .symbolRenderingMode(.hierarchical)
                VStack(spacing: 4) {
                    Text("Drop STL, OBJ or 3MF files here")
                        .font(.title3.weight(.semibold))
                    Text("or start with one of the built-in shapes")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 10) {
                    Button {
                        state.presentImportPanel()
                    } label: {
                        Label("Import…", systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)

                    Menu {
                        ForEach(Primitives.catalog) { info in
                            Button {
                                state.addPrimitive(info)
                            } label: {
                                Label(info.name, systemImage: info.symbol)
                            }
                        }
                    } label: {
                        Label("Add Sample Shape", systemImage: "cube")
                    }
                    .controlSize(.large)
                    .fixedSize()
                }
            }
            .frame(minWidth: 340)
        }
        .transition(.opacity.combined(with: .scale(scale: 0.97)))
    }
}

// MARK: - Camera + display controls

private struct ViewControls: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        GlassPanel(cornerRadius: 10, padding: 5) {
            HStack(spacing: 2) {
                OverlayIconButton(symbol: "cube", label: "Isometric view (⌘0)") {
                    state.viewport.setCamera(.isometric)
                }
                OverlayIconButton(symbol: "square.tophalf.filled", label: "Top view (⌘7)") {
                    state.viewport.setCamera(.top)
                }
                OverlayIconButton(symbol: "square.bottomhalf.filled", label: "Front view (⌘8)") {
                    state.viewport.setCamera(.front)
                }
                OverlayIconButton(symbol: "square.righthalf.filled", label: "Right view (⌘9)") {
                    state.viewport.setCamera(.right)
                }
                Divider().frame(height: 16).padding(.horizontal, 3)
                OverlayIconButton(symbol: "arrow.up.left.and.arrow.down.right", label: "Frame the build plate") {
                    state.viewport.frameAll(objectsOnly: false)
                }
                OverlayIconButton(symbol: "scope", label: "Frame the objects") {
                    state.viewport.frameAll(objectsOnly: true)
                }
                if state.mode == .prepare {
                    Divider().frame(height: 16).padding(.horizontal, 3)
                    OverlayIconButton(symbol: "exclamationmark.triangle",
                                      label: state.showOverhangs ? "Hide overhang highlighting" : "Highlight overhangs that need support",
                                      isOn: state.showOverhangs) {
                        state.showOverhangs.toggle()
                    }
                }
            }
        }
    }
}

// MARK: - Progress / status HUD

private struct StatusHUD: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        VStack(spacing: 8) {
            if state.isSlicing {
                GlassPanel(cornerRadius: 12, padding: 10) {
                    HStack(spacing: 10) {
                        ProgressView(value: state.sliceProgress)
                            .progressViewStyle(.linear)
                            .frame(width: 150)
                        Text(state.sliceStage.isEmpty ? "Slicing…" : state.sliceStage)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .frame(minWidth: 110, alignment: .leading)
                        Button {
                            state.cancelSlice()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Cancel slicing")
                        .accessibilityLabel("Cancel slicing")
                    }
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            } else if let message = state.busyMessage {
                GlassPanel(cornerRadius: 12, padding: 10) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(message).font(.callout)
                    }
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            } else if let error = state.sliceError {
                GlassPanel(cornerRadius: 12, padding: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(.red)
                        Text(error).font(.callout).lineLimit(3)
                        Button {
                            state.sliceError = nil
                        } label: {
                            Image(systemName: "xmark").font(.caption.weight(.bold))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Dismiss")
                    }
                    .frame(maxWidth: 420)
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            } else if state.mode == .preview && state.hasPrintableObjects && !state.isSliceCurrent {
                GlassPanel(cornerRadius: 12, padding: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: "clock.arrow.circlepath").foregroundStyle(.orange)
                        Text(state.sliceResult == nil ? "Not sliced yet" : "Preview is out of date")
                            .font(.callout)
                        Button("Slice") { state.sliceNow() }
                            .controlSize(.small)
                            .buttonStyle(.borderedProminent)
                    }
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: state.isSlicing)
        .animation(.easeInOut(duration: 0.2), value: state.busyMessage)
        .animation(.easeInOut(duration: 0.2), value: state.sliceError)
        .animation(.easeInOut(duration: 0.2), value: state.isSliceCurrent)
    }
}

// MARK: - Paint tools

/// Toolbar control choosing the paint tool: Off / Paint Supports / Paint Seam.
struct PaintToolbarMenu: View {
    @ObservedObject var state: AppState

    var body: some View {
        Menu {
            Picker("Paint", selection: $state.paintTool) {
                ForEach(PaintTool.allCases) { tool in
                    Label(tool.menuTitle, systemImage: tool.symbol).tag(tool)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Label("Paint", systemImage: state.paintTool == .off ? "paintbrush.pointed" : "paintbrush.pointed.fill")
        }
        .help("Paint where supports go, or where the seam goes, directly onto a model")
        .disabled(state.mode != .prepare || (!state.hasPaintableObjects && state.paintTool == .off))
    }
}

/// Floating brush controls shown in Prepare mode while a paint tool is active.
private struct PaintPanel: View {
    @EnvironmentObject private var state: AppState

    private static let marks: [MeshPaint.Mark] = [.enforce, .block, .none]

    var body: some View {
        let tool = state.paintTool
        GlassPanel(cornerRadius: 12, padding: 12) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "paintbrush.pointed.fill")
                        .foregroundStyle(Color.accentColor)
                    Text(tool.menuTitle)
                        .font(.headline)
                    Spacer(minLength: 8)
                    Button {
                        state.paintTool = .off
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Stop painting")
                    .accessibilityLabel("Stop painting")
                }

                Picker("Tool", selection: $state.paintTool) {
                    Text("Supports").tag(PaintTool.supports)
                    Text("Seam").tag(PaintTool.seam)
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                HStack(spacing: 6) {
                    ForEach(Self.marks, id: \.rawValue) { mark in
                        MarkButton(title: tool.title(for: mark),
                                   color: swatch(tool, mark),
                                   isErase: mark == .none,
                                   isOn: state.paintMark == mark,
                                   help: tool.help(for: mark)) {
                            state.paintMark = mark
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text("Brush size")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(Fmt.number(state.paintBrushRadius * 2, decimals: 1)) mm")
                            .font(.callout.monospacedDigit())
                    }
                    Slider(value: $state.paintBrushRadius, in: AppState.paintBrushRadiusRange)
                        .controlSize(.small)
                        .accessibilityLabel("Brush radius")
                }

                HStack {
                    Button("Clear All") { state.clearPaint() }
                        .controlSize(.small)
                        .disabled(!state.hasPaintOnActiveLayer)
                        .help(tool == .seam ? "Remove all seam paint from every object" : "Remove all support paint from every object")
                    Spacer()
                }

                Text("Drag on a model to paint. To orbit, right-drag, scroll with two fingers, or drag empty space.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(width: 228)
        }
    }

    private func swatch(_ tool: PaintTool, _ mark: MeshPaint.Mark) -> Color {
        Color(srgb: PaintPalette.color(layer: tool.layer ?? .support, mark: mark))
    }
}

private struct MarkButton: View {
    let title: String
    let color: Color
    let isErase: Bool
    let isOn: Bool
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if isErase {
                    Image(systemName: "eraser")
                        .font(.caption)
                } else {
                    Circle()
                        .fill(color)
                        .frame(width: 9, height: 9)
                }
                Text(title)
                    .font(.callout)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 5)
            .background(isOn ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06),
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(isOn ? Color.accentColor : Color.clear, lineWidth: 1.5)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}
