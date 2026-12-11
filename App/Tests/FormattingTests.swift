import SwiftUI
import XCTest

/// The text in value pills and read-outs, and what a typed value is taken to mean.
final class FormattingTests: XCTestCase {
    // MARK: Value pills

    func testPillShowsTheUnitTheWayItIsRead() {
        XCTAssertEqual(PillText.display(20, decimals: 2, unit: "mm"), "20 mm")
        XCTAssertEqual(PillText.display(0.2, decimals: 2, unit: "mm"), "0.2 mm")
        XCTAssertEqual(PillText.display(15, decimals: 0, unit: "%"), "15%")
        XCTAssertEqual(PillText.display(45, decimals: 0, unit: "°"), "45°")
        XCTAssertEqual(PillText.display(210, decimals: 0, unit: "°C"), "210 °C")
        XCTAssertEqual(PillText.display(3, decimals: 0, unit: ""), "3")
    }

    func testPillRoundsToItsDecimals() {
        XCTAssertEqual(PillText.display(62.9758, decimals: 2, unit: "mm"), "62.98 mm")
        XCTAssertEqual(PillText.number(71.3200001, decimals: 2), "71.32")
        XCTAssertEqual(PillText.number(1.234, decimals: 1), "1.2")
    }

    func testPillShowsOneExtraDigitWhenAFineScrubLandsOnIt() {
        XCTAssertEqual(PillText.shownDecimals(for: 0.25, decimals: 1), 2)
        XCTAssertEqual(PillText.number(0.25, decimals: 1), "0.25")
        XCTAssertEqual(PillText.number(45.5, decimals: 0), "45.5")
        XCTAssertEqual(PillText.shownDecimals(for: 0.2, decimals: 1), 1)
        XCTAssertEqual(PillText.shownDecimals(for: 62.9758, decimals: 2), 2)
        XCTAssertEqual(PillText.shownDecimals(for: 3.5, decimals: -1), 1)
    }

    @MainActor
    func testLengthsAreCyanAndEverythingElseAmber() {
        for unit in ["mm", "mm²", "mm³", "m"] { XCTAssertEqual(Lathe.tint(forUnit: unit), Lathe.linear, unit) }
        for unit in ["%", "°", "°C", "mm/s", "s", ""] { XCTAssertEqual(Lathe.tint(forUnit: unit), Lathe.angular, unit) }
    }

    // MARK: Read-outs

    func testNumbersDropTrailingZeros() {
        XCTAssertEqual(Fmt.number(0.2), "0.2")
        XCTAssertEqual(Fmt.number(45), "45")
        XCTAssertEqual(Fmt.number(1.25), "1.25")
        XCTAssertEqual(Fmt.number(100, decimals: 0), "100")
        XCTAssertEqual(Fmt.number(-0.0001, decimals: 2), "0")
        XCTAssertEqual(Fmt.number(.nan), "–")
        XCTAssertEqual(Fmt.number(.infinity), "–")
    }

    func testDurations() {
        XCTAssertEqual(Fmt.duration(8), "8s")
        XCTAssertEqual(Fmt.duration(724), "12m 4s")
        XCTAssertEqual(Fmt.duration(4980), "1h 23m")
        XCTAssertEqual(Fmt.duration(29326), "8h 8m")
        XCTAssertEqual(Fmt.duration(-5), "0s")
        XCTAssertEqual(Fmt.compactDuration(4980), "1h23m")
        XCTAssertEqual(Fmt.compactDuration(724), "12m")
        XCTAssertEqual(Fmt.compactDuration(8), "8s")
    }

    func testFilamentLengthAndWeightChangeUnitAtAThousand() {
        XCTAssertEqual(Fmt.filamentLength(mm: 999), "999 mm")
        XCTAssertEqual(Fmt.filamentLength(mm: 5740), "5.74 m")
        XCTAssertEqual(Fmt.weight(grams: 17.34), "17.3 g")
        XCTAssertEqual(Fmt.weight(grams: 1500), "1.50 kg")
    }

    func testFileNamesLoseTheCharactersAFileNameCannotHold() {
        XCTAssertEqual(Fmt.sanitizedFileName("Gear v2"), "Gear_v2")
        XCTAssertEqual(Fmt.sanitizedFileName("a/b:c"), "a-b-c")
        XCTAssertEqual(Fmt.sanitizedFileName(""), "print")
    }

    func testStepDecidesHowManyDecimalsAFieldShows() {
        XCTAssertEqual(Fmt.decimals(forStep: 1), 1)
        XCTAssertEqual(Fmt.decimals(forStep: 0.1), 2)
        XCTAssertEqual(Fmt.decimals(forStep: 0.01), 3)
    }

    func testHexColours() throws {
        XCTAssertEqual(HexColor.components("#FF0000"), SIMD3<Float>(1, 0, 0))
        XCTAssertEqual(HexColor.components("00ff00"), SIMD3<Float>(0, 1, 0))
        XCTAssertNil(HexColor.components("#FFF"))
        XCTAssertNil(HexColor.components("not a colour"))
        XCTAssertEqual(HexColor.linear("#FFFFFF"), SIMD3<Float>(1, 1, 1))
        XCTAssertEqual(HexColor.linear("#808080").x, 0.2159, accuracy: 0.001)
    }

    // MARK: Typed values

    func testATypedNumberIsRead() {
        XCTAssertEqual(MathExpression.evaluate("12.5"), 12.5)
        XCTAssertEqual(MathExpression.evaluate("12,5"), 12.5)
        XCTAssertEqual(MathExpression.evaluate(" 20 "), 20)
        XCTAssertEqual(MathExpression.evaluate("-5"), -5)
        XCTAssertEqual(MathExpression.evaluate(".5"), 0.5)
    }

    func testATrailingUnitIsIgnored() {
        XCTAssertEqual(MathExpression.evaluate("12.5 mm"), 12.5)
        XCTAssertEqual(MathExpression.evaluate("40%"), 40)
        XCTAssertEqual(MathExpression.evaluate("210 °C"), 210)
    }

    func testSumsAreWorkedOutWithTheUsualPrecedence() throws {
        XCTAssertEqual(MathExpression.evaluate("10+5*2"), 20)
        XCTAssertEqual(MathExpression.evaluate("(10+5)*2"), 30)
        XCTAssertEqual(MathExpression.evaluate("10 ÷ 4"), 2.5)
        XCTAssertEqual(MathExpression.evaluate("3 × 4"), 12)
        XCTAssertEqual(MathExpression.evaluate("8 − 3"), 5)
        XCTAssertEqual(MathExpression.evaluate("2*-3"), -6)
        XCTAssertEqual(try XCTUnwrap(MathExpression.evaluate("71.32/2")), 35.66, accuracy: 1e-9)
    }

    func testSpacesInsideANumberAreIgnored() {
        XCTAssertEqual(MathExpression.evaluate("1 000"), 1000)
    }

    func testNonsenseIsRejectedRatherThanGuessed() {
        for text in ["", "abc", "(2", "2)", "1/0", "1..2", "*4", "2**3", "()"] {
            XCTAssertNil(MathExpression.evaluate(text), "“\(text)” should not be a value")
        }
    }
}
