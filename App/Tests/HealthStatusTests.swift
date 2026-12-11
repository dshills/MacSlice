import XCTest

/// What the health card says for each state of the plate.
final class HealthStatusTests: XCTestCase {
    private typealias Input = HealthStatus.Input

    private let slice = Input.Slice(time: 3011, filamentLength: 5740, filamentWeight: 17.3, layerCount: 83)

    private func ready(_ change: (inout Input) -> Void = { _ in }) -> Input {
        var input = Input(hasPrintableObjects: true, slice: slice, isSliceCurrent: true)
        change(&input)
        return input
    }

    func testEmptyPlateOffersNothing() {
        let status = HealthStatus.resolve(Input())
        XCTAssertEqual(status.text, "Empty plate")
        XCTAssertEqual(status.tone, .neutral)
        XCTAssertNil(status.headline)
        XCTAssertNil(status.action)
    }

    func testUnslicedPlateOffersToSlice() {
        let status = HealthStatus.resolve(Input(hasPrintableObjects: true))
        XCTAssertEqual(status.text, "Not sliced")
        XCTAssertEqual(status.tone, .attention)
        XCTAssertNil(status.headline)
        XCTAssertEqual(status.action, .slice)
    }

    func testSlicingShowsStageAndPercentAndOffersToCancel() {
        let status = HealthStatus.resolve(ready { $0.isSlicing = true; $0.progress = 0.294; $0.stage = "Generating walls" })
        XCTAssertEqual(status.text, "Generating walls · 29%")
        XCTAssertEqual(status.tone, .attention)
        XCTAssertEqual(status.action, .cancelSlice)
    }

    func testSlicingWithoutAStageSaysSlicing() {
        let status = HealthStatus.resolve(Input(isSlicing: true, hasPrintableObjects: true))
        XCTAssertEqual(status.text, "Slicing · 0%")
    }

    func testSlicingOutranksAnEarlierFailure() {
        let status = HealthStatus.resolve(ready { $0.isSlicing = true; $0.error = "boom" })
        XCTAssertEqual(status.action, .cancelSlice)
    }

    func testFailedSliceShowsTheErrorAndOffersToRetry() {
        let status = HealthStatus.resolve(ready { $0.error = "The model has no closed volume." })
        XCTAssertEqual(status.text, "Slice failed")
        XCTAssertEqual(status.tone, .bad)
        XCTAssertEqual(status.help, "The model has no closed volume.")
        XCTAssertEqual(status.action, .slice)
    }

    func testCurrentSliceIsGreenAndOpensThePreview() {
        let status = HealthStatus.resolve(ready())
        XCTAssertEqual(status.headline, "50m 11s · 5.74 m · 17.3 g")
        XCTAssertEqual(status.text, "Sliced · 83 layers · no warnings")
        XCTAssertEqual(status.tone, .good)
        XCTAssertEqual(status.action, .openPreview)
    }

    func testCurrentSliceDoesNothingWhenAlreadyPreviewing() {
        let status = HealthStatus.resolve(ready { $0.isPreviewing = true })
        XCTAssertEqual(status.text, "Sliced · 83 layers · no warnings")
        XCTAssertNil(status.action)
        XCTAssertEqual(status.help, "The slice is up to date.")
    }

    func testWarningsAreCountedAndListedInTheHelp() {
        let one = HealthStatus.resolve(ready { $0.slice?.warnings = ["Thin wall"] })
        XCTAssertEqual(one.text, "Sliced · 1 warning")
        XCTAssertEqual(one.tone, .attention)
        XCTAssertEqual(one.help, "Thin wall")

        let two = HealthStatus.resolve(ready { $0.slice?.warnings = ["Thin wall", "Steep overhang"] })
        XCTAssertEqual(two.text, "Sliced · 2 warnings")
        XCTAssertEqual(two.help, "Thin wall\nSteep overhang")
        XCTAssertEqual(two.action, .openPreview)
    }

    func testStaleSliceKeepsItsFiguresAndOffersToSliceAgain() {
        let status = HealthStatus.resolve(ready { $0.isSliceCurrent = false })
        XCTAssertEqual(status.headline, "50m 11s · 5.74 m · 17.3 g")
        XCTAssertEqual(status.text, "Out of date · slice again")
        XCTAssertEqual(status.tone, .attention)
        XCTAssertEqual(status.action, .slice)
    }

    func testObjectOutsideTheVolumeOutranksASliceButKeepsItsFigures() {
        let status = HealthStatus.resolve(ready { $0.outsideVolume = 1 })
        XCTAssertEqual(status.headline, "50m 11s · 5.74 m · 17.3 g")
        XCTAssertEqual(status.text, "1 object outside the build volume")
        XCTAssertEqual(status.tone, .bad)
        XCTAssertNil(status.action)
    }

    func testObjectsOutsideTheVolumeArePluralisedAndNeedNoSlice() {
        let status = HealthStatus.resolve(Input(hasPrintableObjects: true, outsideVolume: 3))
        XCTAssertEqual(status.text, "3 objects outside the build volume")
        XCTAssertNil(status.headline)
    }

    func testUnprintableAreaIsReportedAfterTheBuildVolume() {
        let one = HealthStatus.resolve(ready { $0.onUnprintableArea = 1 })
        XCTAssertEqual(one.text, "1 object on an unprintable area")
        XCTAssertEqual(one.tone, .bad)
        XCTAssertNil(one.action)
        XCTAssertNotNil(one.headline)

        XCTAssertEqual(HealthStatus.resolve(ready { $0.onUnprintableArea = 2 }).text, "2 objects on an unprintable area")
        XCTAssertEqual(HealthStatus.resolve(ready { $0.onUnprintableArea = 2; $0.outsideVolume = 1 }).text,
                       "1 object outside the build volume")
    }

    @MainActor
    func testEachToneHasItsLatheColour() {
        XCTAssertEqual(HealthCard.color(for: .neutral), Lathe.secondary)
        XCTAssertEqual(HealthCard.color(for: .attention), Lathe.angular)
        XCTAssertEqual(HealthCard.color(for: .good), Lathe.safe)
        XCTAssertEqual(HealthCard.color(for: .bad), Lathe.removed)
    }
}
