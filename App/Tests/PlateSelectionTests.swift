import XCTest

/// Clicks, modifier-clicks and arrow keys in the Plate Ledger.
final class PlateSelectionTests: XCTestCase {
    private let ids = (0..<5).map { _ in UUID() }

    private func click(_ index: Int, selection: [Int] = [], anchor: Int? = nil,
                       command: Bool = false, shift: Bool = false) -> PlateSelection.Outcome {
        PlateSelection.click(ids[index], in: ids, selection: Set(selection.map { ids[$0] }), anchor: anchor.map { ids[$0] },
                             command: command, shift: shift)
    }

    private func indices(_ outcome: PlateSelection.Outcome) -> [Int] {
        ids.indices.filter { outcome.selection.contains(ids[$0]) }
    }

    func testPlainClickSelectsOnlyThatLine() {
        let outcome = click(2, selection: [0, 1, 4], anchor: 0)
        XCTAssertEqual(indices(outcome), [2])
        XCTAssertEqual(outcome.anchor, ids[2])
    }

    func testCommandClickAddsALine() {
        let outcome = click(3, selection: [1], anchor: 1, command: true)
        XCTAssertEqual(indices(outcome), [1, 3])
        XCTAssertEqual(outcome.anchor, ids[3])
    }

    func testCommandClickRemovesASelectedLine() {
        let outcome = click(1, selection: [1, 3], anchor: 3, command: true)
        XCTAssertEqual(indices(outcome), [3])
    }

    func testCommandClickCanEmptyTheSelection() {
        XCTAssertEqual(indices(click(1, selection: [1], anchor: 1, command: true)), [])
    }

    func testShiftClickExtendsDownFromTheAnchor() {
        let outcome = click(3, selection: [1], anchor: 1, shift: true)
        XCTAssertEqual(indices(outcome), [1, 2, 3])
    }

    func testShiftClickExtendsUpFromTheAnchor() {
        XCTAssertEqual(indices(click(0, selection: [3], anchor: 3, shift: true)), [0, 1, 2, 3])
    }

    func testShiftClickKeepsTheAnchorSoTheRangeCanBeRedrawn() {
        let first = click(4, selection: [2], anchor: 2, shift: true)
        XCTAssertEqual(first.anchor, ids[2])
        let second = PlateSelection.click(ids[0], in: ids, selection: first.selection, anchor: first.anchor,
                                          command: false, shift: true)
        XCTAssertEqual(indices(second), [0, 1, 2])
    }

    func testShiftClickWithoutAnAnchorIsAPlainClick() {
        let outcome = click(3, selection: [], anchor: nil, shift: true)
        XCTAssertEqual(indices(outcome), [3])
        XCTAssertEqual(outcome.anchor, ids[3])
    }

    func testShiftClickFromADeletedAnchorIsAPlainClick() {
        let outcome = PlateSelection.click(ids[3], in: ids, selection: [], anchor: UUID(), command: false, shift: true)
        XCTAssertEqual(indices(outcome), [3])
    }

    func testCommandWinsWhenBothModifiersAreHeld() {
        XCTAssertEqual(indices(click(4, selection: [0], anchor: 0, command: true, shift: true)), [0, 4])
    }

    func testDownArrowFromNothingTakesTheFirstLine() {
        XCTAssertEqual(PlateSelection.step(1, in: ids, selection: [])?.selection, [ids[0]])
    }

    func testUpArrowFromNothingTakesTheLastLine() {
        XCTAssertEqual(PlateSelection.step(-1, in: ids, selection: [])?.selection, [ids[4]])
    }

    func testArrowsMoveOneLineAndSetTheAnchor() {
        let down = PlateSelection.step(1, in: ids, selection: [ids[1]])
        XCTAssertEqual(down, PlateSelection.Outcome(selection: [ids[2]], anchor: ids[2]))
        XCTAssertEqual(PlateSelection.step(-1, in: ids, selection: [ids[1]])?.selection, [ids[0]])
    }

    func testArrowsStopAtTheEnds() {
        XCTAssertEqual(PlateSelection.step(-1, in: ids, selection: [ids[0]])?.selection, [ids[0]])
        XCTAssertEqual(PlateSelection.step(1, in: ids, selection: [ids[4]])?.selection, [ids[4]])
    }

    func testArrowsLeaveAMultipleSelectionFromItsLowestLine() {
        XCTAssertEqual(PlateSelection.step(1, in: ids, selection: [ids[0], ids[2]])?.selection, [ids[3]])
        XCTAssertEqual(PlateSelection.step(-1, in: ids, selection: [ids[0], ids[2]])?.selection, [ids[1]])
    }

    func testArrowsDoNothingOnAnEmptyPlate() {
        XCTAssertNil(PlateSelection.step(1, in: [], selection: []))
    }
}
