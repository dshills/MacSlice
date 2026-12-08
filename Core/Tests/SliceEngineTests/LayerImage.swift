import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import SliceKit

/// Debug renderer: draws layers of a slice result into a contact-sheet PNG.
enum LayerImage {
    static func color(_ f: FeatureType) -> (CGFloat, CGFloat, CGFloat) {
        switch f {
        case .outerWall: return (1.0, 0.55, 0.1)
        case .innerWall: return (0.95, 0.85, 0.2)
        case .sparseInfill: return (0.85, 0.2, 0.25)
        case .solidInfill: return (0.65, 0.35, 0.9)
        case .topSurface: return (1.0, 0.5, 0.6)
        case .bottomSurface: return (0.2, 0.75, 0.7)
        case .bridge: return (0.3, 0.55, 1.0)
        case .support: return (0.3, 0.85, 0.35)
        case .supportInterface: return (0.65, 1.0, 0.6)
        case .skirtBrim: return (0.5, 0.7, 0.75)
        case .ironing: return (0.3, 0.95, 1.0)
        default: return (0.5, 0.5, 0.5)
        }
    }

    static func write(_ result: SliceResult, layers: [Int], to url: URL, panel: Int = 700, travel: Bool = true) {
        let cols = min(layers.count, 3)
        let rows = (layers.count + cols - 1) / cols
        let w = cols * panel, h = rows * panel
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        ctx.setFillColor(CGColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        // common bounds
        var minX = Float.infinity, minY = Float.infinity, maxX = -Float.infinity, maxY = -Float.infinity
        for l in result.layers { for m in l.moves where m.feature.isExtrusion {
            minX = min(minX, m.x); maxX = max(maxX, m.x); minY = min(minY, m.y); maxY = max(maxY, m.y)
        } }
        let span = max(maxX - minX, maxY - minY) + 4
        let scale = CGFloat(panel) / CGFloat(span)
        for (k, li) in layers.enumerated() where li < result.layers.count && li >= 0 {
            let layer = result.layers[li]
            let ox = CGFloat((k % cols) * panel), oy = CGFloat((rows - 1 - k / cols) * panel)
            func pt(_ x: Float, _ y: Float) -> CGPoint {
                CGPoint(x: ox + (CGFloat(x - minX) + 2) * scale, y: oy + (CGFloat(y - minY) + 2) * scale)
            }
            var prev = pt(layer.start.x, layer.start.y)
            ctx.setLineCap(.round)
            for m in layer.moves {
                let p = pt(m.x, m.y)
                if m.feature.isExtrusion {
                    let c = color(m.feature)
                    ctx.setStrokeColor(CGColor(red: c.0, green: c.1, blue: c.2, alpha: 0.9))
                    ctx.setLineWidth(max(1, CGFloat(m.width) * scale * 0.82))
                    ctx.move(to: prev); ctx.addLine(to: p); ctx.strokePath()
                } else if m.feature == .travel && travel {
                    ctx.setStrokeColor(CGColor(red: 0.6, green: 0.6, blue: 0.7, alpha: 0.45))
                    ctx.setLineWidth(1)
                    ctx.move(to: prev); ctx.addLine(to: p); ctx.strokePath()
                } else if m.feature == .retract {
                    ctx.setFillColor(CGColor(red: 1, green: 0.2, blue: 1, alpha: 0.9))
                    ctx.fillEllipse(in: CGRect(x: p.x - 3, y: p.y - 3, width: 6, height: 6))
                }
                prev = p
            }
            ctx.setStrokeColor(CGColor(red: 0.3, green: 0.3, blue: 0.35, alpha: 1))
            ctx.setLineWidth(1)
            ctx.stroke(CGRect(x: ox, y: oy, width: CGFloat(panel), height: CGFloat(panel)))
        }
        guard let img = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, img, nil)
        CGImageDestinationFinalize(dest)
    }
}
