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

        return [standard, ultraFine, fine, optimal, draft, extraDraft, strength, speed, supports, vase, adaptive]
    }
}
