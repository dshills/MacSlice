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
        .overlay(alignment: .topLeading) {
            VStack(alignment: .leading, spacing: 10) {
                ViewportCaption(text: caption)
                if state.isPaintActive {
                    PaintPanel()
                        .transition(.move(edge: .leading).combined(with: .opacity))
                }
            }
            .padding(.leading, 14)
            .padding(.top, 12)
        }
        .overlay(alignment: .bottom) {
            // One row of docks along the bottom edge: the camera on the left, the transport bar centred
            // in what is left, so the two never collide in a narrow viewport.
            HStack(alignment: .bottom, spacing: 10) {
                ViewControls()
                Spacer(minLength: 0)
                if state.mode == .preview, let result = state.sliceResult {
                    TransportBar(result: result)
                        .frame(maxWidth: 520)
                        .opacity(state.isSliceCurrent ? 1 : 0.82)
                        .transition(.opacity)
                    Spacer(minLength: 0)
                }
            }
            .padding(14)
        }
        .overlay(alignment: .top) {
            StatusHUD()
                .padding(.top, 34)
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Lathe.linear, style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                    .background(Lathe.linear.opacity(0.07), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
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

    /// What the viewport is showing, in the corner where MacCad names its lens.
    private var caption: String {
        let printer = state.project.settings.printer
        if state.mode == .preview, let result = state.sliceResult, !result.layers.isEmpty {
            let top = result.layers.count - 1
            let index = min(max(0, state.layerHigh), top)
            let z = Fmt.number(Double(result.layers[index].z), decimals: 2)
            return "Toolpath · Layer \(index + 1) / \(top + 1) · Z \(z) mm"
        }
        let bed = "\(Fmt.number(printer.bedWidth, decimals: 0)) × \(Fmt.number(printer.bedDepth, decimals: 0)) × \(Fmt.number(printer.maxHeight, decimals: 0)) mm"
        return "\(state.mode == .preview ? "Toolpath" : "Plate") · \(printer.name) · \(bed)"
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
        GlassPanel(cornerRadius: 14, padding: 26) {
            VStack(spacing: 14) {
                Image(systemName: "square.and.arrow.down.on.square")
                    .font(.system(size: 40, weight: .light))
                    .foregroundStyle(Lathe.linear)
                    .symbolRenderingMode(.hierarchical)
                VStack(spacing: 4) {
                    Text("Drop STL, OBJ or 3MF files here")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Lathe.ink)
                    Text("or start with one of the built-in shapes")
                        .font(Lathe.rowFont)
                        .foregroundStyle(Lathe.secondary)
                }
                HStack(spacing: 10) {
                    Button {
                        state.presentImportPanel()
                    } label: {
                        Label("Import…", systemImage: "plus")
                    }
                    .buttonStyle(LatheProminentButtonStyle())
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
            .frame(minWidth: 320)
        }
        .transition(.opacity.combined(with: .scale(scale: 0.97)))
    }
}

// MARK: - Camera + display controls

private struct ViewControls: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        GlassPanel(cornerRadius: Lathe.dockRadius, padding: 5) {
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
                Rectangle().fill(Lathe.hairline).frame(width: 1, height: 16).padding(.horizontal, 3)
                OverlayIconButton(symbol: "arrow.up.left.and.arrow.down.right", label: "Frame the build plate") {
                    state.viewport.frameAll(objectsOnly: false)
                }
                OverlayIconButton(symbol: "scope", label: "Frame the objects") {
                    state.viewport.frameAll(objectsOnly: true)
                }
                if state.mode == .prepare {
                    Rectangle().fill(Lathe.hairline).frame(width: 1, height: 16).padding(.horizontal, 3)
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
                // Progress is on the health card and in the toolbar; the viewport stays clear.
                EmptyView()
            } else if let message = state.busyMessage {
                GlassPanel(padding: 9) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(message)
                            .font(Lathe.rowFont)
                            .foregroundStyle(Lathe.ink)
                    }
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            } else if let error = state.sliceError {
                GlassPanel(padding: 9) {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(Lathe.removed)
                        Text(error)
                            .font(Lathe.rowFont)
                            .foregroundStyle(Lathe.ink)
                            .lineLimit(3)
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
                GlassPanel(padding: 7) {
                    HStack(spacing: 8) {
                        Image(systemName: "clock.arrow.circlepath").foregroundStyle(Lathe.angular)
                        Text(state.sliceResult == nil ? "Not sliced yet" : "Preview is out of date")
                            .font(Lathe.rowFont)
                            .foregroundStyle(Lathe.ink)
                        Button("Slice") { state.sliceNow() }
                            .buttonStyle(LatheProminentButtonStyle())
                    }
                    .padding(.leading, 4)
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
        GlassPanel(padding: 12) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    LedgerHeader(title: tool.menuTitle, symbol: "paintbrush.pointed.fill")
                    Spacer(minLength: 8)
                    Button {
                        state.paintTool = .off
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(Lathe.secondary)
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
                            .font(Lathe.rowFont)
                            .foregroundStyle(Lathe.secondary)
                        Spacer()
                        ValuePill(text: "\(Fmt.number(state.paintBrushRadius * 2, decimals: 1)) mm")
                    }
                    Slider(value: $state.paintBrushRadius, in: AppState.paintBrushRadiusRange)
                        .controlSize(.small)
                        .accessibilityLabel("Brush radius")
                }

                HStack {
                    Button("Clear All") { state.clearPaint() }
                        .buttonStyle(LatheQuietButtonStyle())
                        .disabled(!state.hasPaintOnActiveLayer)
                        .help(tool == .seam ? "Remove all seam paint from every object" : "Remove all support paint from every object")
                    Spacer()
                }

                Text("Drag on a model to paint. To orbit, right-drag, scroll with two fingers, or drag empty space.")
                    .font(.system(size: 11))
                    .foregroundStyle(Lathe.secondary)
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
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(isOn ? Lathe.linear : Lathe.ink)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 5)
            .background(isOn ? Lathe.linear.opacity(0.16) : Lathe.ink.opacity(0.06),
                        in: RoundedRectangle(cornerRadius: Lathe.pillRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Lathe.pillRadius, style: .continuous)
                    .strokeBorder(isOn ? Lathe.linear : Color.clear, lineWidth: 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}
