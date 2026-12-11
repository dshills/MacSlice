import SwiftUI
import SliceKit
import SliceProfiles
import SliceRender

/// What the lower half of the ledger shows.
enum LedgerTab: String, CaseIterable {
    /// The selection in Prepare, the print summary in Preview.
    case context
    case process, filament, printer

    var settingsCategory: SettingCategory? {
        switch self {
        case .context: return nil
        case .process: return .process
        case .filament: return .filament
        case .printer: return .printer
        }
    }
}

/// The left pane: what is on the plate (or, in Preview, what the tool paths are made of), the active
/// profiles, the selection or the settings, and the health card pinned to the bottom.
struct LedgerView: View {
    @EnvironmentObject private var state: AppState
    @AppStorage("ui.ledgerTab") private var storedTab = LedgerTab.process.rawValue
    @State private var tab: LedgerTab = .process
    /// The settings tab to go back to when the selection is cleared.
    @State private var settingsTab: LedgerTab = .process

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                top(maxHeight: max(110, geo.size.height * 0.36))
                Hairline()
                ProfileSection()
                Hairline()
                tabBar
                Group {
                    if let category = tab.settingsCategory {
                        SettingsLedger(category: category)
                    } else if state.mode == .preview, let result = state.sliceResult {
                        ScrollView {
                            PrintSummary(result: result, isCurrent: state.isSliceCurrent)
                        }
                        .scrollBounceBehavior(.basedOnSize)
                    } else {
                        ScrollView {
                            VStack(spacing: 0) {
                                TransformPanel()
                                ObjectPropertiesPanel()
                            }
                        }
                        .scrollBounceBehavior(.basedOnSize)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                HealthCard()
            }
        }
        .background(Lathe.ledger)
        .onAppear {
            let restored = LedgerTab(rawValue: storedTab) ?? .process
            settingsTab = restored == .context ? .process : restored
            tab = state.selection.isEmpty ? settingsTab : restored
        }
        .onChange(of: tab) { _, newValue in
            storedTab = newValue.rawValue
            if newValue != .context { settingsTab = newValue }
        }
        .onChange(of: state.selection.isEmpty) { _, isEmpty in
            // Picking something shows its numbers; letting go returns to the settings that were open.
            guard state.mode == .prepare else { return }
            if !isEmpty {
                tab = .context
            } else if tab == .context {
                tab = settingsTab
            }
        }
    }

    @ViewBuilder
    private func top(maxHeight: CGFloat) -> some View {
        if state.mode == .preview, let result = state.sliceResult {
            ToolpathLedger(result: result, viewport: state.viewport, maxHeight: maxHeight)
        } else {
            ObjectsLedger(maxHeight: maxHeight)
        }
    }

    private var tabBar: some View {
        Picker("Ledger section", selection: $tab) {
            Text(state.mode == .preview && state.sliceResult != nil ? "Print" : "Object").tag(LedgerTab.context)
            Text("Process").tag(LedgerTab.process)
            Text("Filament").tag(LedgerTab.filament)
            Text("Printer").tag(LedgerTab.printer)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .help("Show the selection, or the process, filament or printer settings")
    }
}

/// A scroll view that is only as tall as its content, up to `maxHeight`.
struct FittedScrollView<Content: View>: View {
    let maxHeight: CGFloat
    var minHeight: CGFloat = 0
    @ViewBuilder var content: Content
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        ScrollView {
            content
                .background(GeometryReader { geo in
                    Color.clear.preference(key: FittedHeightKey.self, value: geo.size.height.rounded(.up))
                })
        }
        .scrollBounceBehavior(.basedOnSize)
        .onPreferenceChange(FittedHeightKey.self) { height in
            if abs(height - contentHeight) > 0.5 { contentHeight = height }
        }
        .frame(height: min(maxHeight, max(minHeight, contentHeight)))
    }
}

private struct FittedHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

// MARK: - Health card

/// The card pinned to the bottom of the ledger: is this plate ready to print, and what will it cost.
/// Clicking it does the obvious next thing — slice, or open the preview.
struct HealthCard: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        let status = state.healthStatus
        let color = Self.color(for: status.tone)
        Button {
            perform(status.action)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                if let headline = status.headline {
                    Text(headline)
                        .font(Lathe.captionMono)
                        .monospacedDigit()
                        .foregroundStyle(Lathe.ink)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                HStack(spacing: 7) {
                    Circle()
                        .fill(color)
                        .frame(width: 7, height: 7)
                    Text(status.text)
                        .font(Lathe.captionMono)
                        .monospacedDigit()
                        .foregroundStyle(color)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Spacer(minLength: 4)
                    if state.isSlicing {
                        ProgressView(value: state.sliceProgress)
                            .progressViewStyle(.linear)
                            .tint(Lathe.angular)
                            .frame(width: 54)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Lathe.window, in: RoundedRectangle(cornerRadius: Lathe.pillRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Lathe.pillRadius, style: .continuous).strokeBorder(Lathe.hairline))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .allowsHitTesting(status.action != nil)
        .help(status.help)
        .padding(10)
        .accessibilityElement(children: .combine)
        .accessibilityLabel([status.headline, status.text].compactMap { $0 }.joined(separator: ". "))
        .animation(.easeInOut(duration: 0.18), value: state.isSlicing)
        .animation(.easeInOut(duration: 0.18), value: state.isSliceCurrent)
    }

    static func color(for tone: HealthStatus.Tone) -> Color {
        switch tone {
        case .neutral: return Lathe.secondary
        case .attention: return Lathe.angular
        case .good: return Lathe.safe
        case .bad: return Lathe.removed
        }
    }

    private func perform(_ action: HealthStatus.Action?) {
        switch action {
        case .cancelSlice: state.cancelSlice()
        case .slice: state.sliceNow()
        case .openPreview: state.mode = .preview
        case nil: break
        }
    }
}
