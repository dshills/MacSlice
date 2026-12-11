import SwiftUI
import SliceMCP

struct PreferencesView: View {
    var body: some View {
        TabView {
            GeneralPreferences()
                .tabItem { Label("General", systemImage: "gearshape") }
            AIPreferences()
                .tabItem { Label("AI Integration", systemImage: "sparkles") }
            PrinterConnectionPreferences()
                .tabItem { Label("Printer Connection", systemImage: "network") }
        }
        .frame(width: 600)
    }
}

// MARK: - General

private struct GeneralPreferences: View {
    @EnvironmentObject private var state: AppState
    @State private var confirmReset = false

    var body: some View {
        Form {
            Section("Slicing") {
                Toggle("Auto-slice after changes", isOn: $state.autoSlice)
                Text("When a slice exists or the preview is showing, MacSlice re-slices in the background shortly after you change a setting.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Toggle("Switch to Preview when slicing finishes", isOn: $state.switchToPreviewAfterSlicing)
            }
            Section("View") {
                Toggle("Highlight overhangs that need support", isOn: $state.showOverhangs)
                Toggle("Show advanced settings", isOn: $state.showAdvancedSettings)
            }
            Section("Presets") {
                HStack {
                    Text("Restore the default printer, filament and process settings.")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Reset All Settings…") { confirmReset = true }
                }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Reset all print settings?", isPresented: $confirmReset) {
            Button("Reset", role: .destructive) { state.resetAllSettings() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your objects are kept. You can undo this from the Edit menu.")
        }
    }
}

// MARK: - AI

private struct AIPreferences: View {
    @EnvironmentObject private var mcp: MCPController
    @State private var portText = ""
    @State private var showTools = false

    var body: some View {
        Form {
            Section {
                Toggle("Let AI assistants control MacSlice", isOn: $mcp.isEnabled)
                Text("MacSlice includes a Model Context Protocol (MCP) server. When it is on, an assistant such as Claude can load models, arrange and orient them, change print settings, slice, read the results and export G-code. Everything it does appears live in this window and can be undone. The server only accepts connections from this Mac.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Server") {
                LabeledContent("Status") {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(mcp.isRunning ? Lathe.safe : Lathe.secondary.opacity(0.5))
                            .frame(width: 8, height: 8)
                        Text(mcp.isRunning ? "Running" : (mcp.isEnabled ? "Not running" : "Off"))
                    }
                }
                LabeledContent("Port") {
                    HStack(spacing: 6) {
                        TextField("Port", text: $portText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 80)
                            .multilineTextAlignment(.trailing)
                            .labelsHidden()
                            .onSubmit { applyPort() }
                        Button("Apply") { applyPort() }
                            .disabled(Int(portText) == mcp.port)
                        Button("Default") {
                            portText = String(MCPHTTPServer.defaultPort)
                            applyPort()
                        }
                        .disabled(mcp.port == Int(MCPHTTPServer.defaultPort))
                    }
                }
                if mcp.isRunning {
                    LabeledContent("Endpoint") {
                        Text(mcp.endpointURL)
                            .font(.callout.monospaced())
                            .textSelection(.enabled)
                    }
                }
                if let error = mcp.lastError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(Lathe.removed)
                        .font(.callout)
                }
                if let date = mcp.lastActivityDate {
                    LabeledContent("Last activity") {
                        Text("\(mcp.lastActivity) · \(date.formatted(date: .omitted, time: .standard))")
                            .lineLimit(1)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("Connect Claude Code") {
                Text("Run this once in Terminal while MacSlice is open. Claude Code then talks to the running app, so you can watch it work.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                snippet(mcp.claudeCodeCommand)
            }

            Section("Connect Claude Desktop or another MCP client") {
                Text("Add this to the client's MCP configuration. It starts MacSlice's bundled command-line slicer on demand — the app does not need to be open, and the assistant works on its own headless project.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                snippet(mcp.stdioConfigJSON)
                if !mcp.hasBundledCLI {
                    Label("The command-line tool was not found inside this copy of the app.", systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(Lathe.angular)
                }
            }

            Section {
                DisclosureGroup("Available tools (\(mcp.toolNames.count))", isExpanded: $showTools) {
                    Text(mcp.toolNames.joined(separator: "   "))
                        .font(.callout.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { portText = String(mcp.port) }
        .onChange(of: mcp.port) { _, newValue in portText = String(newValue) }
    }

    private func applyPort() {
        guard let value = Int(portText.trimmingCharacters(in: .whitespaces)) else {
            portText = String(mcp.port)
            return
        }
        mcp.setPort(value)
        portText = String(mcp.port)
    }

    private func snippet(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(text)
                .font(.callout.monospaced())
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            CopyButton(text: text)
        }
    }
}

// MARK: - Help

struct HelpView: View {
    private let mouse: [(String, String)] = [
        ("Drag", "Orbit the camera"),
        ("Right-drag or Shift-drag", "Pan"),
        ("Scroll or pinch", "Zoom"),
        ("Click", "Select an object (Shift or ⌘ adds to the selection)"),
        ("Drag a selected object", "Move it across the build plate"),
        ("Drop files on the window", "Import STL, OBJ or 3MF models"),
    ]
    private let keys: [(String, String)] = [
        ("⌘I", "Import models"),
        ("⌘R", "Slice"),
        ("⌘E", "Export G-code"),
        ("⌘1 / ⌘2", "Prepare / Preview"),
        ("⌘D", "Duplicate"),
        ("⌫", "Delete the selection"),
        ("⌘A", "Select all objects"),
        ("⌘L", "Lay flat"),
        ("⇧⌘A", "Arrange all"),
        ("↑ / ↓", "Step through layers in Preview (Shift = 10 layers)"),
        ("Space", "Play or pause the print animation in Preview"),
        ("⌘0 ⌘7 ⌘8 ⌘9", "Isometric, top, front, right view"),
        ("Esc", "Cancel slicing or clear the selection"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Getting started").font(.title3.weight(.semibold))
                Text("Add a model, pick your printer, filament and a process preset on the right, then press Slice. Preview shows exactly what will be printed, layer by layer. Export the G-code when you are happy with it.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            table(title: "Mouse and trackpad", rows: mouse)
            table(title: "Keyboard", rows: keys)
        }
        .padding(22)
        .frame(width: 520)
    }

    private func table(title: String, rows: [(String, String)]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 5) {
                ForEach(rows, id: \.0) { row in
                    GridRow {
                        Text(row.0)
                            .font(.callout.weight(.medium))
                            .gridColumnAlignment(.trailing)
                        Text(row.1)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}
