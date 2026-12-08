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
