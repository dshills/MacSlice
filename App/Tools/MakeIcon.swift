// Generates App/Resources/Assets.xcassets/AppIcon.appiconset.
// Run once from the repository root:  swift App/Tools/MakeIcon.swift App/Resources/Assets.xcassets
import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let assetRoot = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "App/Resources/Assets.xcassets"
let iconSet = assetRoot + "/AppIcon.appiconset"
let fm = FileManager.default
try fm.createDirectory(atPath: iconSet, withIntermediateDirectories: true)

let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: srgb, components: [
        CGFloat((hex >> 16) & 0xFF) / 255, CGFloat((hex >> 8) & 0xFF) / 255, CGFloat(hex & 0xFF) / 255, alpha,
    ])!
}

func mix(_ a: UInt32, _ b: UInt32, _ t: CGFloat) -> UInt32 {
    func ch(_ s: UInt32) -> UInt32 {
        let x = CGFloat((a >> s) & 0xFF), y = CGFloat((b >> s) & 0xFF)
        return UInt32(max(0, min(255, (x + (y - x) * t).rounded())))
    }
    return (ch(16) << 16) | (ch(8) << 8) | ch(0)
}

/// Rounded square in plan view, twisted by `angle`, projected isometrically around `center`.
func slabPath(center: CGPoint, side: CGFloat, angle: CGFloat) -> CGPath {
    let plan = CGRect(x: -side / 2, y: -side / 2, width: side, height: side)
    var t = CGAffineTransform(translationX: center.x, y: center.y)
        .scaledBy(x: 1, y: 0.5)
        .rotated(by: .pi / 4 + angle)
    return CGPath(roundedRect: plan, cornerWidth: side * 0.22, cornerHeight: side * 0.22, transform: &t)
}

func drawIcon(pixels: Int) -> CGImage {
    let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                        space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let k = CGFloat(pixels) / 1024
    ctx.scaleBy(x: k, y: k)
    ctx.setAllowsAntialiasing(true)
    ctx.interpolationQuality = .high

    // Body with soft drop shadow (macOS icon grid: 824 pt body inside 1024).
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let bodyPath = CGPath(roundedRect: body, cornerWidth: 186, cornerHeight: 186, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: CGColor(gray: 0, alpha: 0.38))
    ctx.addPath(bodyPath)
    ctx.setFillColor(rgb(0x10162E))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(bodyPath)
    ctx.clip()
    let bg = CGGradient(colorsSpace: srgb, colors: [rgb(0x31427F), rgb(0x1A2148), rgb(0x0B0E22)] as CFArray,
                        locations: [0, 0.55, 1])!
    ctx.drawLinearGradient(bg, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
    let glow = CGGradient(colorsSpace: srgb, colors: [rgb(0x5B8CFF, 0.42), rgb(0x5B8CFF, 0)] as CFArray,
                          locations: [0, 1])!
    ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 512, y: 330), startRadius: 0,
                           endCenter: CGPoint(x: 512, y: 330), endRadius: 430, options: [])

    // Build-plate ellipse.
    ctx.setFillColor(rgb(0x000000, 0.28))
    ctx.fillEllipse(in: CGRect(x: 200, y: 208, width: 624, height: 230))
    ctx.setStrokeColor(rgb(0x8FB0FF, 0.25))
    ctx.setLineWidth(3)
    ctx.strokeEllipse(in: CGRect(x: 200, y: 208, width: 624, height: 230))

    // Stacked, gently twisting layer slabs. Cool at the bottom, warm freshly-printed layer on top.
    let layers = 6
    let thickness: CGFloat = 40
    let pitch: CGFloat = 62
    for i in 0..<layers {
        let t = CGFloat(i) / CGFloat(layers - 1)
        let side = 318 - 54 * sin(t * .pi) * 0.9 + 26 * t
        let angle = t * 0.62
        let cy = 322 + CGFloat(i) * pitch
        let isTop = i == layers - 1
        let topColor: UInt32 = isTop ? 0xFF9F3D : mix(0x3D7BFF, 0x7FE3F2, t)
        let sideColor: UInt32 = isTop ? 0xC65A12 : mix(0x1D3FA8, 0x2F8FAF, t)

        // Extruded side: sweep the outline downwards.
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -6), blur: 14, color: CGColor(gray: 0, alpha: 0.35))
        ctx.addPath(slabPath(center: CGPoint(x: 512, y: cy - thickness), side: side, angle: angle))
        ctx.setFillColor(rgb(sideColor))
        ctx.fillPath()
        ctx.restoreGState()
        var dy = thickness
        while dy > 0 {
            ctx.addPath(slabPath(center: CGPoint(x: 512, y: cy - dy), side: side, angle: angle))
            ctx.setFillColor(rgb(mix(sideColor, 0x000000, 0.25 * dy / thickness)))
            ctx.fillPath()
            dy -= 1
        }

        // Top face with a diagonal sheen.
        let top = slabPath(center: CGPoint(x: 512, y: cy), side: side, angle: angle)
        ctx.saveGState()
        ctx.addPath(top)
        ctx.clip()
        let face = CGGradient(colorsSpace: srgb,
                              colors: [rgb(mix(topColor, 0xFFFFFF, 0.38), 0.97), rgb(topColor, 0.97)] as CFArray,
                              locations: [0, 1])!
        ctx.drawLinearGradient(face, start: CGPoint(x: 512 - side * 0.7, y: cy + side * 0.36),
                               end: CGPoint(x: 512 + side * 0.6, y: cy - side * 0.3), options: [])
        ctx.restoreGState()
        ctx.addPath(top)
        ctx.setStrokeColor(rgb(0xFFFFFF, isTop ? 0.55 : 0.32))
        ctx.setLineWidth(3)
        ctx.strokePath()
    }

    // Nozzle touching the top layer.
    let tip = CGPoint(x: 586, y: 322 + CGFloat(layers - 1) * pitch + 22)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -4), blur: 18, color: rgb(0xFFB45A, 0.9))
    let nozzle = CGMutablePath()
    nozzle.move(to: tip)
    nozzle.addLine(to: CGPoint(x: tip.x + 34, y: tip.y + 52))
    nozzle.addLine(to: CGPoint(x: tip.x + 34, y: tip.y + 96))
    nozzle.addLine(to: CGPoint(x: tip.x - 34, y: tip.y + 96))
    nozzle.addLine(to: CGPoint(x: tip.x - 34, y: tip.y + 52))
    nozzle.closeSubpath()
    ctx.addPath(nozzle)
    ctx.setFillColor(rgb(0xF4F7FF))
    ctx.fillPath()
    ctx.restoreGState()
    ctx.addPath(CGPath(roundedRect: CGRect(x: tip.x - 48, y: tip.y + 96, width: 96, height: 30),
                       cornerWidth: 8, cornerHeight: 8, transform: nil))
    ctx.setFillColor(rgb(0xC9D3F2))
    ctx.fillPath()

    // Top-edge highlight on the body.
    let sheen = CGGradient(colorsSpace: srgb, colors: [rgb(0xFFFFFF, 0.16), rgb(0xFFFFFF, 0)] as CFArray,
                           locations: [0, 1])!
    ctx.drawLinearGradient(sheen, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 700), options: [])
    ctx.restoreGState()

    ctx.addPath(bodyPath)
    ctx.setStrokeColor(rgb(0xFFFFFF, 0.14))
    ctx.setLineWidth(3)
    ctx.strokePath()

    return ctx.makeImage()!
}

func writePNG(_ image: CGImage, to path: String) throws {
    let url = URL(fileURLWithPath: path)
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw NSError(domain: "MakeIcon", code: 1)
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { throw NSError(domain: "MakeIcon", code: 2) }
}

let variants: [(points: Int, scale: Int)] = [
    (16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2),
]
var images: [[String: String]] = []
for v in variants {
    let px = v.points * v.scale
    let name = "icon_\(v.points)x\(v.points)\(v.scale == 2 ? "@2x" : "").png"
    try writePNG(drawIcon(pixels: px), to: iconSet + "/" + name)
    images.append([
        "idiom": "mac", "size": "\(v.points)x\(v.points)", "scale": "\(v.scale)x", "filename": name,
    ])
}
let contents: [String: Any] = ["images": images, "info": ["author": "xcode", "version": 1]]
try JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
    .write(to: URL(fileURLWithPath: iconSet + "/Contents.json"))

let root: [String: Any] = ["info": ["author": "xcode", "version": 1]]
try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
    .write(to: URL(fileURLWithPath: assetRoot + "/Contents.json"))

// Accent colour (system blue-ish, tuned for both appearances).
let accentDir = assetRoot + "/AccentColor.colorset"
try fm.createDirectory(atPath: accentDir, withIntermediateDirectories: true)
let accent: [String: Any] = [
    "colors": [[
        "idiom": "universal",
        "color": ["color-space": "srgb",
                  "components": ["red": "0.180", "green": "0.482", "blue": "1.000", "alpha": "1.000"]],
    ]],
    "info": ["author": "xcode", "version": 1],
]
try JSONSerialization.data(withJSONObject: accent, options: [.prettyPrinted, .sortedKeys])
    .write(to: URL(fileURLWithPath: accentDir + "/Contents.json"))
print("Wrote \(variants.count) icons to \(iconSet)")
