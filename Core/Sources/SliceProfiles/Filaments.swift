import Foundation
import SliceKit

private struct Cooling {
    var fan: Double
    var bridgeFan: Double
    var offLayers: Int
    var minLayerTime: Double
    /// Fan for short layers, the layer time under which the fan starts rising towards it, and the layer
    /// the fan reaches full strength on. The defaults leave the fan at `fan` on every layer.
    var maxFan: Double = 0
    var moreFanBelow: Double = 0
    var fullFanLayer: Int = 0
}

private func makeFilament(id: String, name: String, type: String, color: String,
                          density: Double, cost: Double,
                          nozzle: (Double, Double), bed: (Double, Double),
                          flow: Double, maxVolumetric: Double, cooling: Cooling,
                          minPrintSpeed: Double = 10,
                          retractOverride: Double? = nil,
                          pressureAdvance: Double = 0) -> FilamentProfile {
    var f = FilamentProfile(id: id, name: name, type: type)
    f.colorHex = color
    f.diameter = 1.75
    f.density = density
    f.costPerKg = cost
    f.nozzleTemp = nozzle.0
    f.nozzleTempFirstLayer = nozzle.1
    f.bedTemp = bed.0
    f.bedTempFirstLayer = bed.1
    f.flowRatio = flow
    f.maxVolumetricSpeed = maxVolumetric
    f.fanSpeed = cooling.fan
    f.bridgeFanSpeed = cooling.bridgeFan
    f.disableFanFirstLayers = cooling.offLayers
    f.minLayerTime = cooling.minLayerTime
    f.maxFanSpeed = cooling.maxFan
    f.fanBelowLayerTime = cooling.moreFanBelow
    f.fullFanSpeedLayer = cooling.fullFanLayer
    f.minPrintSpeed = minPrintSpeed
    f.pressureAdvance = pressureAdvance
    f.retractLengthOverride = retractOverride
    return f
}

extension ProfileLibrary {
    static func buildFilaments() -> [FilamentProfile] {
        let plaCooling = Cooling(fan: 100, bridgeFan: 100, offLayers: 1, minLayerTime: 6)
        return [
            makeFilament(id: "pla", name: "Generic PLA", type: "PLA", color: "#2E9BFF",
                         density: 1.24, cost: 20, nozzle: (215, 220), bed: (60, 60),
                         flow: 0.98, maxVolumetric: 15, cooling: plaCooling),
            makeFilament(id: "pla-plus", name: "Generic PLA+", type: "PLA", color: "#34C759",
                         density: 1.24, cost: 22, nozzle: (220, 225), bed: (60, 60),
                         flow: 0.98, maxVolumetric: 16, cooling: plaCooling),
            makeFilament(id: "pla-silk", name: "Generic Silk PLA", type: "PLA", color: "#E7B84B",
                         density: 1.27, cost: 26, nozzle: (225, 230), bed: (60, 60),
                         flow: 0.98, maxVolumetric: 8,
                         cooling: Cooling(fan: 100, bridgeFan: 100, offLayers: 1, minLayerTime: 8)),
            makeFilament(id: "pla-cf", name: "Generic PLA-CF", type: "PLA-CF", color: "#3A3A3C",
                         density: 1.30, cost: 35, nozzle: (225, 230), bed: (60, 60),
                         flow: 0.96, maxVolumetric: 12, cooling: plaCooling),
            makeFilament(id: "petg", name: "Generic PETG", type: "PETG", color: "#FF9F0A",
                         density: 1.27, cost: 22, nozzle: (240, 245), bed: (80, 80),
                         flow: 0.95, maxVolumetric: 10,
                         cooling: Cooling(fan: 50, bridgeFan: 80, offLayers: 3, minLayerTime: 8)),
            makeFilament(id: "petg-cf", name: "Generic PETG-CF", type: "PETG-CF", color: "#4A5568",
                         density: 1.29, cost: 38, nozzle: (250, 255), bed: (80, 80),
                         flow: 0.95, maxVolumetric: 10,
                         cooling: Cooling(fan: 40, bridgeFan: 70, offLayers: 3, minLayerTime: 8)),
            makeFilament(id: "abs", name: "Generic ABS", type: "ABS", color: "#FF453A",
                         density: 1.04, cost: 22, nozzle: (250, 255), bed: (100, 100),
                         flow: 0.95, maxVolumetric: 16,
                         cooling: Cooling(fan: 20, bridgeFan: 40, offLayers: 3, minLayerTime: 10)),
            makeFilament(id: "asa", name: "Generic ASA", type: "ASA", color: "#F2F2F7",
                         density: 1.07, cost: 28, nozzle: (255, 260), bed: (100, 100),
                         flow: 0.95, maxVolumetric: 14,
                         cooling: Cooling(fan: 25, bridgeFan: 50, offLayers: 3, minLayerTime: 10)),
            makeFilament(id: "tpu-95a", name: "Generic TPU 95A", type: "TPU", color: "#BF5AF2",
                         density: 1.21, cost: 32, nozzle: (225, 230), bed: (45, 45),
                         flow: 1.0, maxVolumetric: 3.5,
                         cooling: Cooling(fan: 80, bridgeFan: 100, offLayers: 1, minLayerTime: 8),
                         retractOverride: 0.5),
            makeFilament(id: "pa", name: "Generic PA (Nylon)", type: "PA", color: "#D9D2C5",
                         density: 1.12, cost: 45, nozzle: (265, 270), bed: (90, 90),
                         flow: 0.96, maxVolumetric: 8,
                         cooling: Cooling(fan: 20, bridgeFan: 40, offLayers: 3, minLayerTime: 10)),
            makeFilament(id: "pa-cf", name: "Generic PA-CF", type: "PA-CF", color: "#1C1C1E",
                         density: 1.15, cost: 70, nozzle: (280, 285), bed: (100, 100),
                         flow: 0.96, maxVolumetric: 8,
                         cooling: Cooling(fan: 15, bridgeFan: 40, offLayers: 3, minLayerTime: 10)),
            makeFilament(id: "pc", name: "Generic PC", type: "PC", color: "#64D2FF",
                         density: 1.20, cost: 40, nozzle: (270, 275), bed: (110, 110),
                         flow: 0.95, maxVolumetric: 10,
                         cooling: Cooling(fan: 15, bridgeFan: 30, offLayers: 3, minLayerTime: 10)),
            // Prusament, from Prusa's PrusaSlicer profiles for the MK3 family. Flow 0.95 stands in for Prusa's
            // extrusion multiplier 1.0 combined with `M221 S95`; pressure advance is the Linear Advance 1.5 K value.
            makeFilament(id: "prusament-pla", name: "Prusament PLA", type: "PLA", color: "#FA6831",
                         density: 1.24, cost: 27.99, nozzle: (215, 215), bed: (60, 60),
                         flow: 0.95, maxVolumetric: 15,
                         // PrusaResearch.ini [filament:*PLA*]: min and max fan 100, more fan below 100 s,
                         // slowdown below 12 s, fan off for 1 layer and full at layer 4.
                         cooling: Cooling(fan: 100, bridgeFan: 100, offLayers: 1, minLayerTime: 12,
                                          maxFan: 100, moreFanBelow: 100, fullFanLayer: 4),
                         minPrintSpeed: 15, pressureAdvance: 0.05),
            makeFilament(id: "prusament-petg", name: "Prusament PETG", type: "PETG", color: "#C8501E",
                         density: 1.27, cost: 29.99, nozzle: (250, 250), bed: (90, 85),
                         flow: 0.95, maxVolumetric: 8,
                         // PrusaResearch.ini [filament:*PET*] over *common*: fan 30 % rising to 50 % for
                         // layers under 20 s, slowdown below 15 s, fan off for 3 layers and full at layer 5.
                         cooling: Cooling(fan: 30, bridgeFan: 50, offLayers: 3, minLayerTime: 15,
                                          maxFan: 50, moreFanBelow: 20, fullFanLayer: 5),
                         minPrintSpeed: 15, retractOverride: 1.0, pressureAdvance: 0.08),
        ]
    }
}
