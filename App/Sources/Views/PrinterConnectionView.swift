import SwiftUI
import SliceNet

/// Settings ▸ Printer Connection: where the print server is, its API key, and a connection test.
struct PrinterConnectionPreferences: View {
    @EnvironmentObject private var state: AppState
    /// What is typed in the key field.
    @State private var keyDraft = ""
    /// What the Keychain holds for the current server.
    @State private var storedKey = ""
    @State private var keyError: String?
    @State private var test: TestState = .idle
    @State private var testTask: Task<Void, Never>?

    private enum TestState: Equatable {
        case idle
        case running
        case connected(String, ready: Bool)
        case failed(String)
    }

    private var config: PrintHostConfig { state.printHost }
    private var keyIsDirty: Bool { keyDraft != storedKey }
    private var addressLooksWrong: Bool {
        !config.address.trimmingCharacters(in: .whitespaces).isEmpty && !config.isConfigured
    }

    var body: some View {
        Form {
            Section {
                Picker("Print server", selection: $state.printHost.kind) {
                    ForEach(PrintHostKind.allCases) { kind in
                        Text(kind.displayName).tag(kind)
                    }
                }
                TextField("Address", text: $state.printHost.address, prompt: Text(config.kind.addressPlaceholder))
                    .autocorrectionDisabled()
                if addressLooksWrong {
                    Label("Enter a host name or IP address, optionally with a port.", systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(Lathe.angular)
                } else if let url = config.baseURL {
                    LabeledContent("Connects to") {
                        Text(url.absoluteString)
                            .font(.callout.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                Text("MacSlice can send sliced G-code straight to the print server that drives your printer. A Prusa MK3S is usually reached through OctoPrint or PrusaLink running on a Raspberry Pi.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("API key") {
                SecureField("API key", text: $keyDraft, prompt: Text(config.kind.requiresAPIKey ? "Required" : "Optional"))
                    .onSubmit { saveKey() }
                    .disabled(!config.isConfigured)
                HStack(spacing: 8) {
                    if let keyError {
                        Label(keyError, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(Lathe.removed)
                    } else if !config.isConfigured {
                        Text("Enter the address first.")
                            .foregroundStyle(.secondary)
                    } else if keyIsDirty {
                        Text("Not saved yet.")
                            .foregroundStyle(.secondary)
                    } else if !storedKey.isEmpty {
                        Label("Stored in your Keychain", systemImage: "lock.fill")
                            .foregroundStyle(.secondary)
                    } else {
                        Text(config.kind.requiresAPIKey ? "No key stored." : "No key stored — fine for most Klipper setups.")
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Remove") {
                        keyDraft = ""
                        saveKey()
                    }
                    .disabled(storedKey.isEmpty || !config.isConfigured)
                    Button("Save") { saveKey() }
                        .disabled(!keyIsDirty || !config.isConfigured)
                }
                .font(.callout)
                Text("\(config.kind.apiKeyHint) The key is kept in your Mac's Keychain, not in MacSlice's settings or project files.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Button("Test Connection") { runTest() }
                        .disabled(!config.isConfigured || test == .running)
                    testResult
                    Spacer(minLength: 0)
                }
            }

            Section("Sending") {
                Toggle("Turn on “Start printing after upload” by default", isOn: $state.printHost.startPrintAfterUpload)
                Text("Use Send to Printer in the toolbar once a slice is ready. Unless you turn this on, files are only uploaded and you start the print at the printer.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .task(id: config.keychainAccount) {
            // The key belongs to one server: follow the address as it is edited, without a Keychain
            // lookup per keystroke.
            testTask?.cancel()
            test = .idle
            keyError = nil
            try? await Task.sleep(nanoseconds: 350_000_000)
            if Task.isCancelled { return }
            let loaded = await state.printHostAPIKey(for: config)
            if Task.isCancelled { return }
            if !keyIsDirty { keyDraft = loaded }
            storedKey = loaded
        }
        .onChange(of: config.kind) { _, _ in test = .idle }
        .onDisappear { testTask?.cancel() }
    }

    @ViewBuilder
    private var testResult: some View {
        switch test {
        case .idle:
            EmptyView()
        case .running:
            ProgressView().controlSize(.small)
            Text("Connecting…").foregroundStyle(.secondary)
        case .connected(let summary, let ready):
            Label(summary, systemImage: ready ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(ready ? Lathe.safe : Lathe.angular)
                .fixedSize(horizontal: false, vertical: true)
        case .failed(let message):
            Label(message, systemImage: "xmark.octagon.fill")
                .foregroundStyle(Lathe.removed)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }

    private func saveKey() {
        let target = config
        let key = keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        keyDraft = key
        Task {
            do {
                try await state.setPrintHostAPIKey(key, for: target)
                if target.keychainAccount == config.keychainAccount { storedKey = key }
                keyError = nil
            } catch {
                keyError = error.localizedDescription
            }
        }
    }

    private func runTest() {
        let target = config
        let key = keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        testTask?.cancel()
        test = .running
        testTask = Task {
            // Test with what is typed, and keep it, so a passing test is what Send will use.
            if key != storedKey {
                do {
                    try await state.setPrintHostAPIKey(key, for: target)
                    storedKey = key
                    keyDraft = key
                    keyError = nil
                } catch {
                    keyError = error.localizedDescription
                }
            }
            let outcome = await state.testPrintHost(target, apiKey: key)
            if Task.isCancelled || target != config { return }
            switch outcome {
            case .success(let status):
                test = .connected("Connected to \(status.summary)", ready: status.isPrinterReady)
            case .failure(.cancelled):
                test = .idle
            case .failure(let error):
                test = .failed(error.localizedDescription)
            }
        }
    }
}
