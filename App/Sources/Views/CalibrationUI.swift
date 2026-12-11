import SwiftUI
import SliceIO
import SliceKit

// MARK: - Menu

/// The Calibration menu: one entry per built-in test print.
struct CalibrationCommands: Commands {
    @ObservedObject var state: AppState

    var body: some Commands {
        CommandMenu("Calibration") {
            ForEach(CalibrationKit.Test.allCases, id: \.self) { test in
                Button(CalibrationKit.title(test)) { state.startCalibration(test) }
            }
            Divider()
            Button("Turn Off Calibration Mode") { state.turnOffCalibration() }
                .disabled(!state.isCalibrationActive)
        }
    }
}

// MARK: - Describing the active sweep

extension ProcessProfile {
    /// "215 °C at the bottom, −5 °C every 10 mm", or nil when no calibration sweep is active.
    var calibrationSweepDescription: String? {
        guard calibration != .none else { return nil }
        let unit: String
        let decimals: Int
        switch calibration {
        case .none, .pressureAdvanceTower:
            unit = ""
            decimals = 3
        case .temperatureTower:
            unit = " °C"
            decimals = 0
        case .retractionTower:
            unit = " mm"
            decimals = 2
        case .flowTower:
            unit = " mm³/s"
            decimals = 1
        }
        let start = Fmt.number(calibrationStart, decimals: decimals)
        let step = Fmt.number(abs(calibrationStep), decimals: decimals)
        let sign = calibrationStep < 0 ? "−" : "+"
        let band = Fmt.number(calibrationBandHeight, decimals: 2)
        return "\(start)\(unit) at the bottom, \(sign)\(step)\(unit) every \(band) mm"
    }
}

// MARK: - Sheet

/// Explains the calibration print that was just set up and what to look for.
struct CalibrationSheet: View {
    @EnvironmentObject private var state: AppState
    @Environment(\.dismiss) private var dismiss
    let test: CalibrationKit.Test

    var body: some View {
        let process = state.project.settings.process
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "ruler")
                    .font(.system(size: 26, weight: .light))
                    .foregroundStyle(Lathe.linear)
                    .frame(width: 36)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(CalibrationKit.title(test))
                        .font(.title3.weight(.semibold))
                    Text("Calibration print is on the plate")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            Text(CalibrationKit.summary(test))
                .font(.body)
                .fixedSize(horizontal: false, vertical: true)

            if let sweep = process.calibrationSweepDescription {
                Label {
                    Text("\(process.calibration.displayName): \(sweep).")
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "chart.bar.xaxis")
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            }

            Text("Some process settings were changed for this test. Undo (⌘Z) restores the plate and the settings.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Slice Now") {
                    dismiss()
                    state.sliceNow()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!state.hasPrintableObjects)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

private struct CalibrationSheetModifier: ViewModifier {
    @ObservedObject private var presenter = CalibrationPresenter.shared
    @EnvironmentObject private var state: AppState

    func body(content: Content) -> some View {
        content.sheet(item: $presenter.notice) { notice in
            CalibrationSheet(test: notice.test)
                .environmentObject(state)
        }
    }
}

extension View {
    /// Presents the calibration summary sheet whenever a test has just been set up.
    func calibrationSheet() -> some View {
        modifier(CalibrationSheetModifier())
    }
}

// MARK: - Inspector banner

/// Reminder shown above the settings while a calibration sweep is active, since it changes every print.
struct CalibrationBanner: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        let process = state.project.settings.process
        if let sweep = process.calibrationSweepDescription {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "ruler")
                    .foregroundStyle(Lathe.angular)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Calibration: \(process.calibration.displayName)")
                        .font(.system(size: 12, weight: .semibold))
                    Text(sweep)
                        .font(.system(size: 11))
                        .foregroundStyle(Lathe.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                Button("Turn Off") { state.turnOffCalibration() }
                    .buttonStyle(LatheQuietButtonStyle(tint: Lathe.angular))
                    .help("Print normally again: stop changing the value up the print")
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Lathe.angular.opacity(0.10), in: RoundedRectangle(cornerRadius: Lathe.pillRadius, style: .continuous))
            .padding(.horizontal, 12)
            .padding(.top, 10)
        }
    }
}
