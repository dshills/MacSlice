import SwiftUI
import SliceIO
import SliceKit
import SliceRender

struct ContentView: View {
    @EnvironmentObject private var state: AppState
    @EnvironmentObject private var mcp: MCPController
    @Environment(\.undoManager) private var undoManager
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @AppStorage("ui.showInspector") private var showInspector = true

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 230, ideal: 260, max: 360)
        } detail: {
            ViewportContainer()
                .inspector(isPresented: $showInspector) {
                    InspectorView()
                        .inspectorColumnWidth(min: 300, ideal: 336, max: 460)
                }
        }
        .documentWindowChrome()
        .navigationSubtitle(state.windowSubtitle)
        .toolbar {
            MainToolbar(state: state, mcp: mcp, showInspector: $showInspector)
        }
        .background(WindowAccessor { window in
            if state.mainWindow !== window { state.mainWindow = window }
        })
        .onAppear { state.undoManager = undoManager }
        .calibrationSheet()
        .onChange(of: undoManager) { _, newValue in state.undoManager = newValue }
        .alert(state.alert?.title ?? "", isPresented: alertBinding, presenting: state.alert) { _ in
            Button("OK", role: .cancel) {}
        } message: { info in
            Text(info.message)
        }
    }

    private var alertBinding: Binding<Bool> {
        Binding(get: { state.alert != nil }, set: { if !$0 { state.alert = nil } })
    }
}

// MARK: - Toolbar

struct MainToolbar: ToolbarContent {
    @ObservedObject var state: AppState
    @ObservedObject var mcp: MCPController
    @Binding var showInspector: Bool

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button {
                state.presentImportPanel()
            } label: {
                Label("Import", systemImage: "plus")
            }
            .help("Import STL, OBJ or 3MF models (⌘I)")

            Menu {
                ForEach(Primitives.catalog) { info in
                    Button {
                        state.addPrimitive(info)
                    } label: {
                        Label(info.name, systemImage: info.symbol)
                    }
                }
                Divider()
                HelperVolumeMenus(state: state)
            } label: {
                Label("Add Shape", systemImage: "cube")
            }
            .help("Add a built-in shape or test part")
        }

        ToolbarItemGroup(placement: .secondaryAction) {
            Button {
                state.arrange()
            } label: {
                Label("Arrange", systemImage: "square.grid.2x2")
            }
            .help("Arrange all objects on the build plate (⇧⌘A)")
            .disabled(state.project.objects.isEmpty)

            Button {
                state.layFlat()
            } label: {
                Label("Lay Flat", systemImage: "arrow.down.to.line")
            }
            .help("Rotate the selection onto its best face (⌘L)")
            .disabled(state.selection.isEmpty && state.project.objects.count != 1)

            Button {
                state.duplicateSelection()
            } label: {
                Label("Duplicate", systemImage: "plus.square.on.square")
            }
            .help("Duplicate the selection (⌘D)")
            .disabled(state.selection.isEmpty)

            Button {
                state.deleteSelection()
            } label: {
                Label("Delete", systemImage: "trash")
            }
            .help("Delete the selection (⌫)")
            .disabled(state.selection.isEmpty)

            PaintToolbarMenu(state: state)
        }

        ToolbarItem(placement: .principal) {
            Picker("Workspace", selection: $state.mode) {
                Label("Prepare", systemImage: "cube.transparent").tag(ViewportMode.prepare)
                Label("Preview", systemImage: "square.3.layers.3d").tag(ViewportMode.preview)
            }
            .pickerStyle(.segmented)
            .labelStyle(.titleOnly)
            .frame(minWidth: 190)
            .help("Prepare models (⌘1) or preview the sliced tool paths (⌘2)")
        }

        ToolbarItemGroup(placement: .primaryAction) {
            AIStatusButton(mcp: mcp)

            SliceToolbarControl(state: state)

            Button {
                state.exportGCode()
            } label: {
                Label("Export G-code", systemImage: "square.and.arrow.up")
            }
            .help(state.canExportGCode ? "Export G-code (⌘E)" : "Slice first to export G-code")
            .disabled(!state.canExportGCode)

            SendToPrinterButton(state: state)

            Button {
                showInspector.toggle()
            } label: {
                Label("Settings", systemImage: "sidebar.trailing")
            }
            .help("Show or hide print settings")
        }
    }
}

private struct SliceToolbarControl: View {
    @ObservedObject var state: AppState

    var body: some View {
        if state.isSlicing {
            HStack(spacing: 8) {
                ProgressView(value: state.sliceProgress)
                    .progressViewStyle(.circular)
                    .controlSize(.small)
                Text("\(Int((state.sliceProgress * 100).rounded()))%")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 34, alignment: .trailing)
                Button {
                    state.cancelSlice()
                } label: {
                    Label("Cancel", systemImage: "xmark.circle.fill")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .help("Cancel slicing (⌘.)")
                .accessibilityLabel("Cancel slicing")
            }
            .padding(.horizontal, 6)
        } else {
            Button {
                state.sliceNow()
            } label: {
                Label(state.isSliceCurrent ? "Sliced" : "Slice",
                      systemImage: state.isSliceCurrent ? "checkmark.circle.fill" : "square.stack.3d.up.fill")
                    .labelStyle(.titleAndIcon)
            }
            .buttonStyle(.borderedProminent)
            .tint(state.isSliceCurrent ? .green : .accentColor)
            .help(state.isSliceCurrent ? "The slice is up to date. Click to slice again (⌘R)" : "Slice the build plate (⌘R)")
            .disabled(!state.hasPrintableObjects)
        }
    }
}

/// Small "AI" capsule showing whether the MCP server is reachable, pulsing on tool calls.
private struct AIStatusButton: View {
    @ObservedObject var mcp: MCPController
    @State private var showPopover = false
    @State private var pulse = false

    var body: some View {
        Button {
            showPopover.toggle()
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(mcp.isRunning ? Color.green : Color.secondary.opacity(0.5))
                    .frame(width: 7, height: 7)
                    .scaleEffect(pulse ? 1.9 : 1)
                    .shadow(color: pulse ? .green.opacity(0.9) : .clear, radius: pulse ? 5 : 0)
                Image(systemName: "sparkles")
                Text("AI")
                    .font(.callout.weight(.medium))
            }
            .padding(.horizontal, 4)
        }
        .help(mcp.isRunning ? "AI integration is on — \(mcp.endpointURL)" : "AI integration is off")
        .accessibilityLabel(mcp.isRunning ? "AI integration on" : "AI integration off")
        .onChange(of: mcp.activityCount) { _, _ in
            withAnimation(.easeOut(duration: 0.15)) { pulse = true }
            withAnimation(.easeIn(duration: 0.6).delay(0.2)) { pulse = false }
        }
        .popover(isPresented: $showPopover, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                Label(mcp.isRunning ? "MCP server running" : "MCP server off",
                      systemImage: mcp.isRunning ? "checkmark.circle.fill" : "pause.circle")
                    .font(.headline)
                    .foregroundStyle(mcp.isRunning ? .green : .secondary)
                if mcp.isRunning {
                    Text(mcp.endpointURL)
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                }
                if let error = mcp.lastError {
                    Text(error).font(.callout).foregroundStyle(.red)
                }
                Divider()
                if let date = mcp.lastActivityDate {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Last activity · \(date.formatted(date: .omitted, time: .standard))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(mcp.lastActivity)
                            .font(.callout)
                            .lineLimit(3)
                    }
                } else {
                    Text("No AI activity yet. Connect an assistant such as Claude and ask it to slice a model.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                SettingsLink {
                    Text("AI Integration Settings…")
                }
            }
            .padding(14)
            .frame(width: 300, alignment: .leading)
        }
    }
}
