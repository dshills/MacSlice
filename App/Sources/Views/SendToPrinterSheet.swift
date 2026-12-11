import SwiftUI
import SliceNet

/// Toolbar button that opens the Send to Printer sheet.
struct SendToPrinterButton: View {
    @ObservedObject var state: AppState
    @State private var showSheet = false

    var body: some View {
        Button {
            showSheet = true
        } label: {
            Label("Send to Printer", systemImage: "paperplane")
        }
        .help(state.sendToPrinterHelp)
        .disabled(!state.canSendToPrinter)
        .sheet(isPresented: $showSheet) {
            SendToPrinterSheet(state: state)
        }
    }
}

@MainActor
final class PrinterSendModel: ObservableObject {
    enum Phase: Equatable {
        case ready
        case sending
        case done(PrintUploadResult)
        case failed(String)
    }

    @Published private(set) var phase: Phase = .ready
    @Published private(set) var progress = 0.0
    private var task: Task<Void, Never>?

    func send(from state: AppState, fileName: String, startPrint: Bool) {
        guard phase != .sending else { return }
        phase = .sending
        progress = 0
        let report: @Sendable (Double) -> Void = { [weak self] value in
            Task { @MainActor in self?.report(value) }
        }
        task = Task { [weak self] in
            do {
                let result = try await state.sendSliceToPrinter(fileName: fileName, startPrint: startPrint, progress: report)
                self?.phase = .done(result)
            } catch PrintHostError.cancelled {
                self?.phase = .ready
            } catch {
                self?.phase = .failed(error.localizedDescription)
            }
        }
    }

    func cancel() {
        task?.cancel()
    }

    private func report(_ value: Double) {
        guard phase == .sending else { return }
        progress = max(progress, value)
    }
}

struct SendToPrinterSheet: View {
    @ObservedObject var state: AppState
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = PrinterSendModel()
    @State private var fileName = ""
    @State private var startPrint = false

    private var isSending: Bool { model.phase == .sending }
    private var isDone: Bool { if case .done = model.phase { return true } else { return false } }
    private var remoteName: String { PrintHosts.sanitizedFileName(fileName) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "paperplane.fill")
                    .font(.title)
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Send to Printer").font(.headline)
                    Text(state.printHostDisplayName)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("File name").font(.callout).foregroundStyle(.secondary)
                TextField("File name", text: $fileName)
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .disabled(isSending || isDone)
                if remoteName != fileName, !fileName.isEmpty {
                    Text("Will be saved as \(remoteName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Toggle("Start printing after upload", isOn: $startPrint)
                    .disabled(isSending || isDone)
                if startPrint {
                    Label("The print starts as soon as the file arrives. Make sure the bed is clear and the right filament is loaded.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(Lathe.angular)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            status

            HStack {
                Spacer()
                if isDone {
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel", role: .cancel) {
                        if isSending { model.cancel() } else { dismiss() }
                    }
                    .keyboardShortcut(.cancelAction)
                    Button(startPrint ? "Send and Print" : "Send") {
                        model.send(from: state, fileName: remoteName, startPrint: startPrint)
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isSending || !state.canSendToPrinter)
                }
            }
        }
        .padding(20)
        .frame(width: 440)
        .interactiveDismissDisabled(isSending)
        .onAppear {
            fileName = state.suggestedGCodeName
            startPrint = state.printHost.startPrintAfterUpload
        }
        .onDisappear { model.cancel() }
    }

    @ViewBuilder
    private var status: some View {
        switch model.phase {
        case .ready:
            EmptyView()
        case .sending:
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: model.progress)
                Text(sendingCaption)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        case .done(let result):
            Label(result.printStarted ? "Uploaded \(result.remotePath) and started the print."
                                      : "Uploaded \(result.remotePath). Start the print at the printer when you are ready.",
                  systemImage: "checkmark.circle.fill")
                .foregroundStyle(Lathe.safe)
                .fixedSize(horizontal: false, vertical: true)
        case .failed(let message):
            Label(message, systemImage: "xmark.octagon.fill")
                .foregroundStyle(Lathe.removed)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }

    private var sendingCaption: String {
        if model.progress <= 0 { return "Preparing…" }
        if model.progress >= 0.99 { return "Waiting for the print server to store the file…" }
        return "Uploading… \(Int((model.progress * 100).rounded()))%"
    }
}
