import XCTest
import SliceKit
@testable import SliceProfiles

final class ProfileLibraryTests: XCTestCase {
    func testLibraryIsPopulatedWithUniqueIds() {
        XCTAssertGreaterThanOrEqual(ProfileLibrary.printers.count, 25)
        XCTAssertGreaterThanOrEqual(ProfileLibrary.filaments.count, 12)
        XCTAssertGreaterThanOrEqual(ProfileLibrary.processes.count, 11)
        XCTAssertEqual(Set(ProfileLibrary.printers.map(\.id)).count, ProfileLibrary.printers.count)
        XCTAssertEqual(Set(ProfileLibrary.filaments.map(\.id)).count, ProfileLibrary.filaments.count)
        XCTAssertEqual(Set(ProfileLibrary.processes.map(\.id)).count, ProfileLibrary.processes.count)
        XCTAssertEqual(Set(ProfileLibrary.printers.map(\.name)).count, ProfileLibrary.printers.count)
    }

    func testDefaultSettingsResolve() {
        let s = ProfileLibrary.defaultSettings
        XCTAssertEqual(s.printer.id, ProfileLibrary.printers[0].id)
        XCTAssertEqual(s.process.id, "std-020")
        XCTAssertEqual(s.process.layerHeight, 0.2, accuracy: 1e-9)
        XCTAssertEqual(s.filament.type, "PLA")
        XCTAssertEqual(s.resolvedLineWidth, 0.42, accuracy: 1e-9)
        XCTAssertNotEqual(s.printer.vendor, "Generic")
    }

    func testLookups() {
        for p in ProfileLibrary.printers { XCTAssertEqual(ProfileLibrary.printer(id: p.id), p) }
        for f in ProfileLibrary.filaments { XCTAssertEqual(ProfileLibrary.filament(id: f.id), f) }
        for p in ProfileLibrary.processes { XCTAssertEqual(ProfileLibrary.process(id: p.id), p) }
        XCTAssertNil(ProfileLibrary.printer(id: "nope"))
        XCTAssertNil(ProfileLibrary.filament(id: "nope"))
        XCTAssertNil(ProfileLibrary.process(id: "nope"))
    }

    func testVendorGroupingPreservesEveryPrinter() {
        let groups = ProfileLibrary.printersByVendor
        XCTAssertEqual(groups.flatMap(\.printers).map(\.id), ProfileLibrary.printers.map(\.id))
        XCTAssertEqual(Set(groups.map(\.vendor)).count, groups.count)
        for required in ["Bambu Lab", "Prusa", "Creality", "Voron", "Elegoo", "Anycubic", "Sovol", "Qidi", "FlashForge", "Generic"] {
            XCTAssertTrue(groups.contains { $0.vendor == required }, "missing vendor \(required)")
        }
    }

    func testPrintersArePlausible() {
        for p in ProfileLibrary.printers {
            XCTAssertFalse(p.name.isEmpty)
            XCTAssertFalse(p.vendor.isEmpty)
            XCTAssertTrue((100...500).contains(p.bedWidth), "\(p.id) width")
            XCTAssertTrue((100...500).contains(p.bedDepth), "\(p.id) depth")
            XCTAssertTrue((100...500).contains(p.maxHeight), "\(p.id) height")
            XCTAssertEqual(p.nozzleDiameter, 0.4, accuracy: 1e-9)
            XCTAssertTrue((0.3...6).contains(p.retractLength), "\(p.id) retraction")
            XCTAssertGreaterThanOrEqual(p.maxTravelSpeed, p.maxPrintSpeed, p.id)
            XCTAssertGreaterThanOrEqual(p.maxAcceleration, 500, p.id)
            XCTAssertFalse(p.startGCode.isEmpty, p.id)
            XCTAssertFalse(p.endGCode.isEmpty, p.id)
            XCTAssertTrue(p.startGCode.contains("G28"), "\(p.id) homes")
            XCTAssertTrue(p.startGCode.contains("{nozzle_temp_first_layer}"), p.id)
            XCTAssertTrue(p.startGCode.contains("{bed_temp_first_layer}"), p.id)
            XCTAssertTrue(p.endGCode.contains("M104 S0"), "\(p.id) turns the nozzle off")
            XCTAssertTrue(p.endGCode.contains("M84"), "\(p.id) releases motors")
            if p.bedShape == .circular { XCTAssertTrue(p.originAtCenter, p.id) }
        }
    }

    /// Every placeholder used in start/end G-code is one the engine documents.
    func testGCodePlaceholdersAreKnown() throws {
        let known: Set<String> = [
            "nozzle_temp", "nozzle_temp_first_layer", "bed_temp", "bed_temp_first_layer", "bed_width", "bed_depth",
            "max_z", "first_layer_height", "filament_type", "print_min_x", "print_min_y", "print_max_x",
            "print_max_y", "layer_count", "print_time", "nozzle_diameter", "lift_z", "park_z",
        ]
        let regex = try NSRegularExpression(pattern: "\\{([^}]*)\\}")
        for p in ProfileLibrary.printers {
            for text in [p.startGCode, p.endGCode] {
                let ns = text as NSString
                for m in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                    let name = ns.substring(with: m.range(at: 1))
                    XCTAssertTrue(known.contains(name), "\(p.id) uses unknown placeholder {\(name)}")
                }
            }
        }
    }

    /// Purge line and park moves must stay on the bed.
    func testStartAndEndMovesStayInsideTheBed() throws {
        let regex = try NSRegularExpression(pattern: "\\b([XY])(-?[0-9.]+)")
        // The MK3S's Y axis travels 4 mm in front of the print area; Prusa's intro line is drawn there at Y-3.
        let frontOverhang: [String: Double] = ["prusa-mk3s": 4]
        for p in ProfileLibrary.printers {
            let minX = p.originAtCenter ? -p.bedWidth / 2 : 0
            let minY = (p.originAtCenter ? -p.bedDepth / 2 : 0) - (frontOverhang[p.id] ?? 0)
            for text in [p.startGCode, p.endGCode] {
                var relative = false
                for rawLine in text.split(separator: "\n") {
                    let line = String(rawLine.split(separator: ";", omittingEmptySubsequences: false).first ?? "")
                    if line.hasPrefix("G91") { relative = true }
                    if line.hasPrefix("G90") { relative = false }
                    guard line.hasPrefix("G1"), !relative else { continue }
                    let ns = line as NSString
                    var x: Double?, y: Double?
                    for m in regex.matches(in: line, range: NSRange(location: 0, length: ns.length)) {
                        let v = try XCTUnwrap(Double(ns.substring(with: m.range(at: 2))))
                        if ns.substring(with: m.range(at: 1)) == "X" { x = v } else { y = v }
                    }
                    if let x { XCTAssertTrue(x >= minX && x <= minX + p.bedWidth, "\(p.id): X\(x) off the bed") }
                    if let y { XCTAssertTrue(y >= minY && y <= minY + p.bedDepth + (frontOverhang[p.id] ?? 0), "\(p.id): Y\(y) off the bed") }
                    if p.bedShape == .circular, let x, let y {
                        let cx = minX + p.bedWidth / 2, cy = minY + p.bedDepth / 2
                        let r = ((x - cx) * (x - cx) + (y - cy) * (y - cy)).squareRoot()
                        XCTAssertLessThanOrEqual(r, p.bedWidth / 2, "\(p.id): purge outside the round bed")
                    }
                }
            }
        }
    }

    func testFilamentsArePlausible() {
        for f in ProfileLibrary.filaments {
            XCTAssertFalse(f.name.isEmpty)
            XCTAssertTrue((180...320).contains(f.nozzleTemp), f.id)
            XCTAssertGreaterThanOrEqual(f.nozzleTempFirstLayer, f.nozzleTemp, f.id)
            XCTAssertTrue((0...120).contains(f.bedTemp), f.id)
            XCTAssertTrue((0.9...1.5).contains(f.density), f.id)
            XCTAssertTrue((1...40).contains(f.maxVolumetricSpeed), f.id)
            XCTAssertEqual(f.diameter, 1.75, accuracy: 1e-9)
            XCTAssertNotNil(f.colorHex.range(of: "^#[0-9A-Fa-f]{6}$", options: .regularExpression), f.id)
        }
        XCTAssertEqual(Set(ProfileLibrary.filaments.map(\.colorHex)).count, ProfileLibrary.filaments.count)
        let tpu = ProfileLibrary.filament(id: "tpu-95a")
        XCTAssertNotNil(tpu?.retractLengthOverride)
        XCTAssertLessThanOrEqual(tpu?.maxVolumetricSpeed ?? 99, 4)
    }

    func testProcessPresets() {
        let names = ProfileLibrary.processes.map(\.name)
        for expected in ["0.08 mm Ultra Fine", "0.12 mm Fine", "0.16 mm Optimal", "0.20 mm Standard", "0.24 mm Draft",
                         "0.28 mm Extra Draft", "0.20 mm Strength", "0.20 mm Speed", "0.20 mm Supports",
                         "Spiral Vase", "Adaptive Quality"] {
            XCTAssertTrue(names.contains(expected), "missing preset \(expected)")
        }
        XCTAssertEqual(names.first, "0.20 mm Standard")
        XCTAssertEqual(ProfileLibrary.process(id: "vase")?.spiralVase, true)
        XCTAssertEqual(ProfileLibrary.process(id: "vase")?.topLayers, 0)
        XCTAssertEqual(ProfileLibrary.process(id: "adaptive")?.adaptiveLayers, true)
        XCTAssertEqual(ProfileLibrary.process(id: "supports-020")?.supportEnabled, true)
        XCTAssertGreaterThan(ProfileLibrary.process(id: "strength-020")?.wallCount ?? 0,
                             ProfileLibrary.process(id: "std-020")?.wallCount ?? 0)
        for p in ProfileLibrary.processes {
            XCTAssertLessThanOrEqual(p.layerHeight, 0.4 * 0.75 + 1e-9, "\(p.id) too thick for a 0.4 nozzle")
            XCTAssertLessThan(p.adaptiveMinHeight, p.adaptiveMaxHeight, p.id)
        }
    }
}

final class SettingsSchemaTests: XCTestCase {
    private let skipped: Set<String> = ["id", "name", "vendor", "notes"]

    private func child(_ name: String, of value: Any) -> Any? {
        Mirror(reflecting: value).children.first { $0.label == name }?.value
    }

    private func categoryValue(_ category: SettingCategory, in s: PrintSettings) -> Any {
        switch category {
        case .printer: return s.printer
        case .filament: return s.filament
        case .process: return s.process
        }
    }

    func testKeysAreUniqueAndWellFormed() {
        let keys = SettingsSchema.all.map(\.key)
        XCTAssertEqual(Set(keys).count, keys.count)
        for d in SettingsSchema.all {
            XCTAssertTrue(d.key.hasPrefix(d.category.rawValue + "."), d.key)
            XCTAssertFalse(d.label.isEmpty, d.key)
            XCTAssertGreaterThan(d.help.count, 20, "\(d.key) needs real help text")
            XCTAssertFalse(d.group.isEmpty, d.key)
            XCTAssertNotNil(SettingsSchema.descriptor(for: d.key))
        }
        XCTAssertNil(SettingsSchema.descriptor(for: "process.nope"))
    }

    /// Every stored property of the three profiles has a descriptor, and every descriptor names a real property.
    func testEveryStoredPropertyHasADescriptor() {
        let s = ProfileLibrary.defaultSettings
        for category in SettingCategory.allCases {
            let props = Set(Mirror(reflecting: categoryValue(category, in: s)).children.compactMap(\.label))
                .subtracting(skipped)
            let described = Set(SettingsSchema.all.filter { $0.category == category }
                .map { String($0.key.dropFirst(category.rawValue.count + 1)) })
            XCTAssertEqual(props.subtracting(described), [], "\(category) properties without a descriptor")
            XCTAssertEqual(described.subtracting(props), [], "\(category) descriptors without a property")
        }
    }

    func testGroupsAreOrdered() {
        XCTAssertEqual(SettingsSchema.groups(in: .process), ["Quality", "Strength", "Speed", "Support", "Adhesion", "Travel", "Multi-material", "Output", "Calibration"])
        XCTAssertEqual(SettingsSchema.groups(in: .filament), ["Material", "Temperature", "Cooling", "Flow"])
        XCTAssertEqual(SettingsSchema.groups(in: .printer), ["Machine", "Limits", "Retraction", "G-code"])
        var total = 0
        for c in SettingCategory.allCases {
            for g in SettingsSchema.groups(in: c) {
                let ds = SettingsSchema.descriptors(in: c, group: g)
                XCTAssertFalse(ds.isEmpty)
                total += ds.count
            }
        }
        XCTAssertEqual(total, SettingsSchema.all.count)
    }

    func testBasicProcessViewIsShort() {
        let basic = SettingsSchema.all.filter { $0.category == .process && !$0.isAdvanced }
        XCTAssertTrue((10...16).contains(basic.count), "basic process settings: \(basic.count)")
        for key in ["process.layerHeight", "process.wallCount", "process.infillDensity", "process.infillPattern",
                    "process.supportEnabled", "process.adhesionType"] {
            XCTAssertTrue(basic.contains { $0.key == key }, "\(key) should be basic")
        }
    }

    /// A value different from the current one that is valid for the descriptor.
    private func alternative(for d: SettingDescriptor, current: SettingValue) -> SettingValue {
        switch d.kind {
        case .number(let lo, let hi, _):
            let mid = (lo + hi) / 2
            return .number(current == .number(mid) ? hi : mid)
        case .integer(let lo, let hi):
            let mid = (lo + hi) / 2
            return .integer(current == .integer(mid) ? hi : mid)
        case .toggle:
            return .bool(!(current.boolValue ?? false))
        case .choice(let choices):
            return .string(choices.first { .string($0.value) != current }!.value)
        case .text:
            return .string("test-\(d.key)")
        }
    }

    /// set → get round-trips, and the write lands on the property the key names.
    func testEveryDescriptorRoundTripsOntoItsProperty() throws {
        for d in SettingsSchema.all {
            var s = ProfileLibrary.defaultSettings
            let before = try XCTUnwrap(SettingsSchema.value(for: d.key, in: s), d.key)
            let target = alternative(for: d, current: before)
            XCTAssertNotEqual(before, target, d.key)
            try SettingsSchema.set(d.key, to: target, in: &s)
            XCTAssertEqual(SettingsSchema.value(for: d.key, in: s), target, d.key)

            let property = String(d.key.dropFirst(d.category.rawValue.count + 1))
            let raw = try XCTUnwrap(child(property, of: categoryValue(d.category, in: s)), d.key)
            switch target {
            case .number(let v):
                if let opt = raw as? Double? { XCTAssertEqual(opt, v, d.key) } else { XCTFail("\(d.key): not a Double") }
            case .integer(let v): XCTAssertEqual(raw as? Int, v, d.key)
            case .bool(let v): XCTAssertEqual(raw as? Bool, v, d.key)
            case .string(let v):
                if let str = raw as? String {
                    XCTAssertEqual(str, v, d.key)
                } else {
                    XCTAssertEqual(String(describing: raw), v, d.key)
                }
            }

            // Only that one setting changed.
            var restored = s
            try SettingsSchema.set(d.key, to: before, in: &restored)
            XCTAssertEqual(restored, ProfileLibrary.defaultSettings, d.key)
        }
    }

    /// Every built-in profile holds values the schema accepts.
    func testLibraryValuesAreWithinSchemaRanges() throws {
        var combos: [PrintSettings] = []
        let d = ProfileLibrary.defaultSettings
        for p in ProfileLibrary.printers { combos.append(PrintSettings(printer: p, filament: d.filament, process: d.process)) }
        for f in ProfileLibrary.filaments { combos.append(PrintSettings(printer: d.printer, filament: f, process: d.process)) }
        for p in ProfileLibrary.processes { combos.append(PrintSettings(printer: d.printer, filament: d.filament, process: p)) }
        for settings in combos {
            for desc in SettingsSchema.all {
                let v = try XCTUnwrap(SettingsSchema.value(for: desc.key, in: settings))
                var copy = settings
                XCTAssertNoThrow(try SettingsSchema.set(desc.key, to: v, in: &copy),
                                 "\(desc.key) = \(v) in \(settings.printer.id)/\(settings.filament.id)/\(settings.process.id)")
                XCTAssertEqual(copy, settings)
            }
        }
    }

    func testValidation() {
        var s = ProfileLibrary.defaultSettings
        let original = s
        XCTAssertThrowsError(try SettingsSchema.set("process.layerHeight", to: .number(5), in: &s))
        XCTAssertThrowsError(try SettingsSchema.set("process.layerHeight", to: .number(-0.1), in: &s))
        XCTAssertThrowsError(try SettingsSchema.set("process.layerHeight", to: .number(.nan), in: &s))
        XCTAssertThrowsError(try SettingsSchema.set("process.layerHeight", to: .string("0.2"), in: &s))
        XCTAssertThrowsError(try SettingsSchema.set("process.wallCount", to: .integer(0), in: &s))
        XCTAssertThrowsError(try SettingsSchema.set("process.wallCount", to: .number(2.5), in: &s))
        XCTAssertThrowsError(try SettingsSchema.set("process.infillPattern", to: .string("spaghetti"), in: &s))
        XCTAssertThrowsError(try SettingsSchema.set("process.supportEnabled", to: .integer(1), in: &s))
        XCTAssertThrowsError(try SettingsSchema.set("process.doesNotExist", to: .bool(true), in: &s)) { error in
            guard case SettingsError.unknownKey = error else { return XCTFail("wrong error: \(error)") }
        }
        XCTAssertEqual(s, original, "failed sets must not change anything")

        // Cross-type numeric acceptance.
        XCTAssertNoThrow(try SettingsSchema.set("process.infillDensity", to: .integer(40), in: &s))
        XCTAssertEqual(s.process.infillDensity, 40)
        XCTAssertNoThrow(try SettingsSchema.set("process.wallCount", to: .number(4), in: &s))
        XCTAssertEqual(s.process.wallCount, 4)
        XCTAssertNoThrow(try SettingsSchema.set("process.infillPattern", to: .string("gyroid"), in: &s))
        XCTAssertEqual(s.process.infillPattern, .gyroid)
        XCTAssertNotNil(SettingsError.unknownKey("x").errorDescription)
    }

    /// The advanced-feature settings are reachable the way MCP `set_settings` and the CLI reach them.
    func testAdvancedFeatureKeysAcceptJSON() throws {
        var s = ProfileLibrary.defaultSettings
        try SettingsSchema.set("process.calibration", json: "temperatureTower", in: &s)
        XCTAssertEqual(s.process.calibration, .temperatureTower)
        try SettingsSchema.set("process.calibration", json: "Retraction tower", in: &s)
        XCTAssertEqual(s.process.calibration, .retractionTower)
        XCTAssertThrowsError(try SettingsSchema.set("process.calibration", json: "bananaTower", in: &s))
        try SettingsSchema.set("process.calibration", json: "none", in: &s)
        XCTAssertEqual(s.process.calibration, CalibrationMode.none)

        try SettingsSchema.set("process.calibrationStep", json: -5, in: &s)
        XCTAssertEqual(s.process.calibrationStep, -5)
        try SettingsSchema.set("process.raftLayers", json: 3, in: &s)
        XCTAssertEqual(s.process.raftLayers, 3)
        try SettingsSchema.set("process.arcFitting", json: true, in: &s)
        XCTAssertTrue(s.process.arcFitting)
        try SettingsSchema.set("process.gapFill", json: "off", in: &s)
        XCTAssertFalse(s.process.gapFill)
        try SettingsSchema.set("process.purgeVolume", json: "90", in: &s)
        XCTAssertEqual(s.process.purgeVolume, 90)
        try SettingsSchema.set("printer.toolChangeGCode", json: "M600\nG4 S1", in: &s)
        XCTAssertEqual(s.printer.toolChangeGCode, "M600\nG4 S1")

        let values = SettingsSchema.allValues(in: s)
        XCTAssertEqual(values["process.calibration"], .string("none"))
        XCTAssertEqual(values["printer.toolChangeGCode"], .string("M600\nG4 S1"))
        for d in SettingsSchema.all where d.group == "Multi-material" || d.group == "Output" || d.group == "Calibration" {
            XCTAssertTrue(d.isAdvanced, "\(d.key) should be advanced")
        }
    }

    /// Extra filament slots are a list on `PrintSettings`, not a schema setting; `filament.*` keys reach them by slot.
    func testFilamentSlotAccess() throws {
        var s = ProfileLibrary.defaultSettings
        let petg = try XCTUnwrap(ProfileLibrary.filaments.first { $0.type == "PETG" })
        s.extraFilaments = [petg]
        let main = s.filament

        XCTAssertNil(SettingsSchema.descriptor(for: "filament.extraFilaments"))
        XCTAssertEqual(SettingsSchema.value(for: "filament.nozzleTemp", in: s, filamentSlot: 0), .number(main.nozzleTemp))
        XCTAssertEqual(SettingsSchema.value(for: "filament.nozzleTemp", in: s, filamentSlot: 1), .number(petg.nozzleTemp))
        XCTAssertNil(SettingsSchema.value(for: "filament.nozzleTemp", in: s, filamentSlot: 2))
        // Non-filament keys ignore the slot.
        XCTAssertEqual(SettingsSchema.value(for: "process.layerHeight", in: s, filamentSlot: 1),
                       .number(s.process.layerHeight))

        try SettingsSchema.set("filament.nozzleTemp", to: .number(245), in: &s, filamentSlot: 1)
        XCTAssertEqual(s.extraFilaments[0].nozzleTemp, 245)
        XCTAssertEqual(s.filament, main, "slot 0 must be untouched")
        try SettingsSchema.set("filament.colorHex", to: .string("#112233"), in: &s, filamentSlot: 1)
        XCTAssertEqual(s.filament(slot: 1).colorHex, "#112233")

        let before = s
        XCTAssertThrowsError(try SettingsSchema.set("filament.nozzleTemp", to: .number(9999), in: &s, filamentSlot: 1))
        XCTAssertThrowsError(try SettingsSchema.set("filament.nozzleTemp", to: .number(230), in: &s, filamentSlot: 2))
        XCTAssertEqual(s, before)

        // Writing through the plain API leaves the extra slots alone.
        try SettingsSchema.set("filament.nozzleTemp", to: .number(200), in: &s)
        XCTAssertEqual(s.extraFilaments, before.extraFilaments)
        try SettingsSchema.set("process.wallCount", to: .integer(5), in: &s, filamentSlot: 1)
        XCTAssertEqual(s.process.wallCount, 5)

        // Slots survive a save / load round trip.
        let data = try JSONEncoder().encode(s)
        let loaded = try XCTUnwrap(PrintSettings.decodeLenient(data, defaults: ProfileLibrary.defaultSettings))
        XCTAssertEqual(loaded.extraFilaments, s.extraFilaments)
    }

    func testRetractOverrideMapsZeroToNil() throws {
        var s = ProfileLibrary.defaultSettings
        XCTAssertNil(s.filament.retractLengthOverride)
        XCTAssertEqual(SettingsSchema.value(for: "filament.retractLengthOverride", in: s), .number(0))
        try SettingsSchema.set("filament.retractLengthOverride", to: .number(0.5), in: &s)
        XCTAssertEqual(s.filament.retractLengthOverride, 0.5)
        XCTAssertEqual(s.resolvedRetractLength, 0.5)
        try SettingsSchema.set("filament.retractLengthOverride", to: .integer(0), in: &s)
        XCTAssertNil(s.filament.retractLengthOverride)
        XCTAssertEqual(s.resolvedRetractLength, s.printer.retractLength)
    }

    func testJSONCoercion() throws {
        let json = try JSONSerialization.jsonObject(with: Data("""
            {"process.layerHeight": 0.16, "process.wallCount": 4, "process.supportEnabled": true,
             "process.infillPattern": "Gyroid", "process.infillDensity": "25", "filament.nozzleTemp": 230,
             "process.ironing": "yes"}
            """.utf8)) as! [String: Any]
        var s = ProfileLibrary.defaultSettings
        for (k, v) in json { try SettingsSchema.set(k, json: v, in: &s) }
        XCTAssertEqual(s.process.layerHeight, 0.16, accuracy: 1e-9)
        XCTAssertEqual(s.process.wallCount, 4)
        XCTAssertTrue(s.process.supportEnabled)
        XCTAssertEqual(s.process.infillPattern, .gyroid)
        XCTAssertEqual(s.process.infillDensity, 25)
        XCTAssertEqual(s.filament.nozzleTemp, 230)
        XCTAssertTrue(s.process.ironing)

        XCTAssertThrowsError(try SettingsSchema.set("process.wallCount", json: true, in: &s))
        XCTAssertThrowsError(try SettingsSchema.set("process.layerHeight", json: true, in: &s))
        XCTAssertThrowsError(try SettingsSchema.set("process.supportEnabled", json: "maybe", in: &s))
        XCTAssertThrowsError(try SettingsSchema.set("process.infillPattern", json: "spaghetti", in: &s))
        XCTAssertThrowsError(try SettingsSchema.set("nope.key", json: 1, in: &s))

        XCTAssertEqual(SettingValue(json: true as NSNumber), .bool(true))
        XCTAssertEqual(SettingValue(json: 3 as NSNumber), .integer(3))
        XCTAssertEqual(SettingValue(json: 0.25 as NSNumber), .number(0.25))
        XCTAssertEqual(SettingValue(json: "abc"), .string("abc"))
        XCTAssertNil(SettingValue(json: [1, 2]))
        XCTAssertEqual(SettingValue.number(0.2).description, "0.2")
        XCTAssertEqual(SettingValue.number(60).description, "60")
        XCTAssertEqual(SettingValue.bool(true).description, "true")

        let all = SettingsSchema.allValues(in: s)
        XCTAssertEqual(all.count, SettingsSchema.all.count)
        XCTAssertNoThrow(try JSONSerialization.data(withJSONObject: all.mapValues(\.jsonValue)))
    }
}
