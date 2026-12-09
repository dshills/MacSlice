import XCTest
import SliceKit
@testable import SliceProfiles

/// The parts of a plate a printer cannot print on: the data, its text form, how it is saved, and
/// where the built-in start sequences put their purge line.
final class UnprintableAreaTests: XCTestCase {
    private let library = ProfileLibrary.catalog

    /// bed_exclude_area of the OrcaSlicer machine profiles (see the source notes in Printers.swift),
    /// as rectangles x, y, width, depth from the front-left corner. A printer not listed has none.
    private let vendorAreas: [String: [BedRect]] = [
        "bambu-p1s": [BedRect(x: 0, y: 0, width: 18, depth: 28)],
        "bambu-x1c": [BedRect(x: 0, y: 0, width: 18, depth: 28)],
        "elegoo-centauri-carbon": [BedRect(x: 246, y: 0, width: 10, depth: 20)],
        "anycubic-kobra3": [BedRect(x: 0, y: 0, width: 2, depth: 255), BedRect(x: 253, y: 0, width: 2, depth: 255),
                            BedRect(x: 2, y: 0, width: 251, depth: 2), BedRect(x: 2, y: 253, width: 251, depth: 2)],
        "qidi-x-plus-4": [BedRect(x: 0, y: 302, width: 35, depth: 3), BedRect(x: 293, y: 0, width: 12, depth: 20)],
    ]

    func testPrinterAreasMatchTheVendorProfiles() throws {
        XCTAssertEqual(ProfileLibrary.printers.count, 28)
        for id in vendorAreas.keys { XCTAssertNotNil(ProfileLibrary.printer(id: id), id) }
        for p in ProfileLibrary.printers {
            XCTAssertEqual(p.unprintableRects, vendorAreas[p.id] ?? [], p.id)
            if vendorAreas[p.id] == nil { XCTAssertEqual(p.unprintableAreas, "", p.id) }
            // Every area lies on the bed.
            for r in p.unprintableRects {
                XCTAssertGreaterThanOrEqual(r.minX, 0, p.id)
                XCTAssertGreaterThanOrEqual(r.minY, 0, p.id)
                XCTAssertLessThanOrEqual(r.maxX, p.bedWidth, p.id)
                XCTAssertLessThanOrEqual(r.maxY, p.bedDepth, p.id)
            }
        }
        XCTAssertEqual(ProfileLibrary.printer(id: "bambu-p1s")?.unprintableAreas, "0,0,18,28")
        XCTAssertEqual(ProfileLibrary.printer(id: "qidi-x-plus-4")?.unprintableAreas, "0,302,35,3; 293,0,12,20")
    }

    func testTextFormParsesFormatsAndSkipsWhatItCannotRead() {
        XCTAssertEqual(BedRect.parse("0,0,18,28"), [BedRect(x: 0, y: 0, width: 18, depth: 28)])
        XCTAssertEqual(BedRect.parse(" 0, 302 ,35,3 ;293 0 12 20\n1.5,2,3,4.25;"),
                       [BedRect(x: 0, y: 302, width: 35, depth: 3), BedRect(x: 293, y: 0, width: 12, depth: 20),
                        BedRect(x: 1.5, y: 2, width: 3, depth: 4.25)])
        XCTAssertEqual(BedRect.parse(""), [])
        // Not four numbers, not numbers, or no area: skipped, the rest kept.
        XCTAssertEqual(BedRect.parse("1,2,3; a,b,c,d; 5,5,0,10; 5,5,10,-2; 1,2,3,4,5; 7,8,9,10"),
                       [BedRect(x: 7, y: 8, width: 9, depth: 10)])
        let rects = [BedRect(x: 0, y: 302, width: 35, depth: 3), BedRect(x: 1.5, y: 2, width: 3, depth: 4.25)]
        XCTAssertEqual(BedRect.format(rects), "0,302,35,3; 1.5,2,3,4.25")
        XCTAssertEqual(BedRect.parse(BedRect.format(rects)), rects)
        XCTAssertEqual(BedRect(x: 0, y: 0, width: 18, depth: 28).label, "X0–18 Y0–28 mm")

        // Areas are cut to the bed; one that lies off it is dropped.
        var p = PrinterProfile(id: "t", name: "t", vendor: "t")
        p.bedWidth = 100
        p.bedDepth = 80
        p.unprintableAreas = "-5,-5,15,15; 90,70,30,30; 200,0,10,10"
        XCTAssertEqual(p.unprintableRects, [BedRect(x: 0, y: 0, width: 10, depth: 10), BedRect(x: 90, y: 70, width: 10, depth: 10)])
    }

    func testTheFieldIsASettingThatCanBeReadAndSet() throws {
        let d = try XCTUnwrap(SettingsSchema.all.first { $0.key == "printer.unprintableAreas" })
        XCTAssertTrue(d.isAdvanced)
        var s = PrintSettings(printer: try XCTUnwrap(ProfileLibrary.printer(id: "bambu-a1")),
                              filament: ProfileLibrary.defaultSettings.filament, process: ProfileLibrary.defaultSettings.process)
        XCTAssertEqual(SettingsSchema.value(for: "printer.unprintableAreas", in: s), .string(""))
        try SettingsSchema.set("printer.unprintableAreas", to: .string("10,10,20,20"), in: &s)
        XCTAssertEqual(s.printer.unprintableRects, [BedRect(x: 10, y: 10, width: 20, depth: 20)])
    }

    // MARK: Saved settings

    private func settings(printer: String) throws -> PrintSettings {
        PrintSettings(printer: try XCTUnwrap(ProfileLibrary.printer(id: printer)),
                      filament: try XCTUnwrap(ProfileLibrary.filament(id: "pla")),
                      process: try XCTUnwrap(ProfileLibrary.process(id: "std-020")))
    }

    private func restore(references: JSONValue?, snapshot: JSONValue?) throws -> PrintSettings {
        try XCTUnwrap(SettingsArchive.restore(references: references, snapshot: snapshot,
                                              defaults: ProfileLibrary.defaultSettings, presets: library))
    }

    /// Format 2: the preset id plus what differs from the preset.
    func testAreasRoundTripInTheReferenceFormat() throws {
        // Untouched: nothing but the preset id is stored, and the areas come back from the preset.
        let plain = try settings(printer: "bambu-p1s")
        let refs = SettingsArchive.references(for: plain, presets: library)
        XCTAssertEqual(refs.object?["printer"], .object(["preset": .string("bambu-p1s")]))
        let stored = try XCTUnwrap(JSONValue(data: try XCTUnwrap(refs.data())))
        XCTAssertEqual(try restore(references: stored, snapshot: nil).printer.unprintableAreas, "0,0,18,28")

        // Edited: stored as the one difference, and read back.
        for (id, text) in [("bambu-p1s", "0,0,18,28; 100,100,10,10"), ("bambu-p1s", ""), ("prusa-mk3s", "5,5,10,10")] {
            var edited = try settings(printer: id)
            edited.printer.unprintableAreas = text
            let refs = SettingsArchive.references(for: edited, presets: library)
            XCTAssertEqual(refs.object?["printer"], .object(["preset": .string(id),
                                                             "changes": .object(["unprintableAreas": .string(text)])]))
            let stored = try XCTUnwrap(JSONValue(data: try XCTUnwrap(refs.data())))
            XCTAssertEqual(try restore(references: stored, snapshot: nil), edited, "\(id) \(text)")
        }
    }

    /// Format 1: every value of the profile, as the builds before references wrote it.
    func testAreasRoundTripInTheFullFormat() throws {
        // Written and read by this build.
        var edited = try settings(printer: "elegoo-centauri-carbon")
        edited.printer.unprintableAreas = "246,0,10,20; 0,0,5,5"
        let full = SettingsArchive.snapshot(of: edited)
        XCTAssertEqual(full.object?["printer"]?.object?["unprintableAreas"], .string("246,0,10,20; 0,0,5,5"))
        XCTAssertEqual(try restore(references: nil, snapshot: full), edited)

        // Saved by a build that did not have the field: the preset's areas apply.
        for id in ["bambu-p1s", "qidi-x-plus-4", "prusa-mk3s"] {
            let s = try settings(printer: id)
            var snapshot = try XCTUnwrap(SettingsArchive.snapshot(of: s).object)
            var printer = try XCTUnwrap(snapshot["printer"]?.object)
            XCTAssertNotNil(printer["unprintableAreas"])
            printer["unprintableAreas"] = nil
            snapshot["printer"] = .object(printer)
            let loaded = try restore(references: nil, snapshot: .object(snapshot))
            XCTAssertEqual(loaded.printer.unprintableAreas, s.printer.unprintableAreas, id)
            XCTAssertEqual(loaded, s, id)
        }
    }

    func testStoreKeepsEditedAreas() throws {
        let suite = "macslice.tests.areas.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var s = try settings(printer: "bambu-x1c")
        s.printer.unprintableAreas = "0,0,18,28; 200,200,20,20"
        let store = SettingsStore(defaults: defaults)
        store.save(s)
        XCTAssertEqual(store.load().printer.unprintableAreas, "0,0,18,28; 200,200,20,20")
        XCTAssertEqual(store.load(), s)
    }

    // MARK: Purge line

    /// The extruding moves of a start sequence, in bed coordinates (front-left origin).
    private func purgeMoves(_ p: PrinterProfile) -> [(a: SIMD2<Double>, b: SIMD2<Double>)] {
        let origin = SIMD2(p.originAtCenter ? p.bedWidth / 2 : 0, p.originAtCenter ? p.bedDepth / 2 : 0)
        var pos = SIMD2<Double>(0, 0)
        var out: [(SIMD2<Double>, SIMD2<Double>)] = []
        for raw in p.startGCode.split(separator: "\n") {
            let words = raw.prefix { $0 != ";" }.split(separator: " ")
            guard let cmd = words.first, cmd == "G1" || cmd == "G0" else { continue }
            var next = pos
            var e = 0.0
            for w in words.dropFirst() {
                guard let v = Double(w.dropFirst()) else { continue }
                switch w.first {
                case "X": next.x = v
                case "Y": next.y = v
                case "E": e = v
                default: break
                }
            }
            if e > 0, next != pos { out.append((pos + origin, next + origin)) }
            pos = next
        }
        return out
    }

    func testPurgeLineKeepsClearOfTheAreasOnEveryPrinter() throws {
        var checked = 0
        for p in ProfileLibrary.printers {
            let moves = purgeMoves(p)
            XCTAssertFalse(moves.isEmpty, "\(p.id) has a purge line")
            for area in p.unprintableRects {
                // At least 2 mm of bare plate between the line and the area.
                let keepOut = area.grown(by: 2)
                for m in moves {
                    XCTAssertFalse(keepOut.crosses(m.a, m.b, tolerance: 0), "\(p.id): purge \(m.a) → \(m.b) near \(area.label)")
                    checked += 1
                }
            }
        }
        XCTAssertGreaterThan(checked, 10)

        // The rule itself: along the front edge, 10 mm in, unless an area is in the way.
        let free = purgeLinePlacement(bedWidth: 220, bedDepth: 220, avoiding: [])
        XCTAssertEqual([free.x, free.y, free.length], [10, 5, 80])
        let corner = purgeLinePlacement(bedWidth: 256, bedDepth: 256, avoiding: [BedRect(x: 0, y: 0, width: 18, depth: 28)])
        XCTAssertEqual([corner.x, corner.y, corner.length], [28, 5, 80])
        // An area across the whole front: the line goes behind it.
        let strip = purgeLinePlacement(bedWidth: 200, bedDepth: 200, avoiding: [BedRect(x: 0, y: 0, width: 200, depth: 12)])
        XCTAssertEqual([strip.x, strip.y, strip.length], [10, 17, 80])
        // An area in the middle of the front edge: the line starts to its right.
        let middle = purgeLinePlacement(bedWidth: 200, bedDepth: 200, avoiding: [BedRect(x: 40, y: 0, width: 20, depth: 10)])
        XCTAssertEqual([middle.x, middle.y, middle.length], [70, 5, 80])
        // The printers without areas keep the line where it was.
        for id in ["bambu-a1", "creality-k1", "generic-marlin-220"] {
            let p = try XCTUnwrap(ProfileLibrary.printer(id: id))
            XCTAssertTrue(p.startGCode.contains("G1 X10 Y5 F9000 ; move to the purge line"), id)
        }
        XCTAssertTrue(try XCTUnwrap(ProfileLibrary.printer(id: "bambu-p1s")).startGCode.contains("G1 X28 Y5 F9000 ; move to the purge line"))
    }
}
