import Foundation
import SliceKit

/// Preset for a plain layer-height tier. Top/bottom layer counts keep roughly 1 mm of solid skin.
private func tier(id: String, name: String, layer: Double, firstLayer: Double,
                  top: Int, bottom: Int, outerWall: Double, innerWall: Double,
                  topSurface: Double) -> ProcessProfile {
    var p = ProcessProfile(id: id, name: name)
    p.layerHeight = layer
    p.firstLayerHeight = firstLayer
    p.topLayers = top
    p.bottomLayers = bottom
    p.outerWallSpeed = outerWall
    p.innerWallSpeed = innerWall
    p.topSurfaceSpeed = topSurface
    return p
}

/// Print profile for the Original Prusa MK3S family, from Prusa's "@MK3" PrusaSlicer profiles.
private func mk3s(id: String, name: String, layer: Double, top: Int, bottom: Int,
                  outerWall: Double, innerWall: Double, sparse: Double, pattern: InfillPattern,
                  width: Double = 0.45, outerWidth: Double = 0.45, support: Double = 50) -> ProcessProfile {
    var p = ProcessProfile(id: id, name: name)
    p.layerHeight = layer
    p.firstLayerHeight = 0.2
    p.lineWidth = width
    p.outerWallLineWidth = outerWidth
    p.infillLineWidth = width
    p.firstLayerLineWidth = 0.42
    p.wallCount = 2
    p.topLayers = top
    p.bottomLayers = bottom
    p.infillDensity = 15
    p.infillPattern = pattern
    p.infillOverlap = 15
    // Prusa's profiles turn the small-area rule off (PrusaSlicer's own default is 70 mm²) and keep
    // the vertical shells on.
    p.solidInfillBelowArea = 0
    p.ensureVerticalShells = true
    p.elephantFootCompensation = 0.2
    p.firstLayerSpeed = 20
    p.outerWallSpeed = outerWall
    p.innerWallSpeed = innerWall
    p.sparseInfillSpeed = sparse
    p.solidInfillSpeed = 80
    p.topSurfaceSpeed = 40
    p.bridgeSpeed = 25
    p.supportSpeed = support
    p.travelSpeed = 180
    p.defaultAcceleration = 1000
    p.outerWallAcceleration = 800
    p.firstLayerAcceleration = 800
    p.travelAcceleration = 1000
    p.skirtLoops = 1
    p.skirtDistance = 2
    return p
}

extension ProfileLibrary {
    static func buildProcesses() -> [ProcessProfile] {
        // Default first.
        let standard = tier(id: "std-020", name: "0.20 mm Standard", layer: 0.20, firstLayer: 0.20,
                            top: 5, bottom: 4, outerWall: 60, innerWall: 100, topSurface: 60)

        let ultraFine = tier(id: "ultrafine-008", name: "0.08 mm Ultra Fine", layer: 0.08, firstLayer: 0.20,
                             top: 10, bottom: 8, outerWall: 40, innerWall: 70, topSurface: 40)
        let fine = tier(id: "fine-012", name: "0.12 mm Fine", layer: 0.12, firstLayer: 0.20,
                        top: 8, bottom: 6, outerWall: 50, innerWall: 80, topSurface: 50)
        let optimal = tier(id: "optimal-016", name: "0.16 mm Optimal", layer: 0.16, firstLayer: 0.20,
                           top: 6, bottom: 5, outerWall: 60, innerWall: 100, topSurface: 60)
        let draft = tier(id: "draft-024", name: "0.24 mm Draft", layer: 0.24, firstLayer: 0.24,
                         top: 4, bottom: 3, outerWall: 60, innerWall: 100, topSurface: 60)
        var extraDraft = tier(id: "extradraft-028", name: "0.28 mm Extra Draft", layer: 0.28, firstLayer: 0.28,
                              top: 4, bottom: 3, outerWall: 60, innerWall: 100, topSurface: 60)
        extraDraft.wallCount = 2

        var strength = standard
        strength.id = "strength-020"
        strength.name = "0.20 mm Strength"
        strength.wallCount = 5
        strength.topLayers = 6
        strength.bottomLayers = 5
        strength.infillDensity = 30
        strength.infillPattern = .gyroid
        strength.infillOverlap = 25

        var speed = standard
        speed.id = "speed-020"
        speed.name = "0.20 mm Speed"
        speed.wallCount = 2
        speed.topLayers = 4
        speed.bottomLayers = 3
        speed.infillDensity = 10
        speed.infillPattern = .lines
        speed.firstLayerSpeed = 50
        speed.outerWallSpeed = 150
        speed.innerWallSpeed = 250
        speed.sparseInfillSpeed = 300
        speed.solidInfillSpeed = 250
        speed.topSurfaceSpeed = 150
        speed.supportSpeed = 150
        speed.travelSpeed = 500
        speed.defaultAcceleration = 8000
        speed.outerWallAcceleration = 5000
        speed.travelAcceleration = 10000

        var supports = standard
        supports.id = "supports-020"
        supports.name = "0.20 mm Supports"
        supports.supportEnabled = true
        supports.supportStyle = .normal

        var vase = standard
        vase.id = "vase"
        vase.name = "Spiral Vase"
        vase.spiralVase = true
        vase.wallCount = 1
        vase.topLayers = 0
        vase.bottomLayers = 4
        vase.infillDensity = 0
        vase.outerWallSpeed = 50
        vase.adhesionType = .skirt

        var adaptive = standard
        adaptive.id = "adaptive"
        adaptive.name = "Adaptive Quality"
        adaptive.adaptiveLayers = true
        adaptive.adaptiveMinHeight = 0.08
        adaptive.adaptiveMaxHeight = 0.28
        adaptive.topLayers = 6
        adaptive.bottomLayers = 5

        // Original Prusa MK3S / MK3S+ (Prusa's 0.15mm QUALITY, 0.20mm QUALITY and 0.30mm DRAFT @MK3).
        let mk3sFine = mk3s(id: "mk3s-quality-015", name: "0.15 mm Quality @MK3S", layer: 0.15, top: 6, bottom: 5,
                            outerWall: 25, innerWall: 45, sparse: 80, pattern: .grid)
        let mk3sQuality = mk3s(id: "mk3s-quality-020", name: "0.20 mm Quality @MK3S", layer: 0.20, top: 5, bottom: 4,
                               outerWall: 25, innerWall: 45, sparse: 80, pattern: .gyroid)
        let mk3sDraft = mk3s(id: "mk3s-draft-030", name: "0.30 mm Draft @MK3S", layer: 0.30, top: 4, bottom: 3,
                             outerWall: 35, innerWall: 50, sparse: 85, pattern: .grid,
                             width: 0.5, outerWidth: 0.6, support: 45)

        return [standard, ultraFine, fine, optimal, draft, extraDraft, strength, speed, supports, vase, adaptive,
                mk3sFine, mk3sQuality, mk3sDraft]
    }
}
