#!/usr/bin/env swift
// Renders the PuggleDB app icon at every size macOS needs.
// Usage: swift Tools/make-icons.swift PuggleDB/Resources/Assets.xcassets/AppIcon.appiconset
import AppKit

let arguments = Array(CommandLine.arguments.dropFirst())
let outputFolder = URL(fileURLWithPath: arguments.first ?? ".")
/// A second argument picks another body color, for trying alternatives: teal (aqua, the default), slate or cyan.
let palette = arguments.dropFirst().first ?? "teal"
/// A third argument picks the database's style: blue (the logo's blue, white symbols) or white (blue symbols).
let style = arguments.dropFirst(2).first ?? "blue"

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

/// The body's gradient (top, bottom), its base fill and the shade its shadows take.
let bodyColors: (top: UInt32, bottom: UInt32, base: UInt32, shade: UInt32) = switch palette {
case "cyan": (0xE0F6FF, 0xA6DEF5, 0xC3EAFA, 0x0B5A80)
case "slate": (0xEEF2F7, 0xC3CEDC, 0xD8E0EA, 0x2B3A4E)
default: (0xDDF6F6, 0x9FDFE0, 0xBDEBEC, 0x0E5A5E)
}

/// The database's colors: the side's gradient (light, dark), the top, the rims between its tiers and the symbols.
let drum: (side: (UInt32, UInt32), top: (UInt32, UInt32), rim: UInt32, symbol: UInt32) = switch style {
case "white": ((0xFFFFFF, 0xE6EEF6), (0xF4F9FE, 0xDCEBF8), 0xB9D3EA, 0x1E8FE0)
default: ((0x46BDF5, 0x1489D8), (0x9ADCFA, 0x5CC2F4), 0x0E74BF, 0xFFFFFF)
}

func shadow(_ hex: UInt32, _ alpha: CGFloat, blur: CGFloat, y: CGFloat) -> NSShadow {
    let shadow = NSShadow()
    shadow.shadowColor = color(hex, alpha)
    shadow.shadowBlurRadius = blur
    shadow.shadowOffset = NSSize(width: 0, height: y)
    return shadow
}

/// Draws the icon in a 1024x1024 design space with a top-left origin.
func drawIcon() {
    // Body: a light rounded square on the macOS icon grid (824pt body, 100pt margin).
    let body = NSRect(x: 100, y: 100, width: 824, height: 824)
    let bodyPath = NSBezierPath(roundedRect: body, xRadius: 186, yRadius: 186)
    NSGraphicsContext.saveGraphicsState()
    shadow(bodyColors.shade, 0.30, blur: 22, y: -10).set()
    color(bodyColors.base).setFill()
    bodyPath.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(starting: color(bodyColors.top), ending: color(bodyColors.bottom))!.draw(in: bodyPath, angle: 90)

    // The database: a drum of three tiers, its top an ellipse, seen from a little above.
    let left: CGFloat = 300, right: CGFloat = 780
    let top: CGFloat = 236, bottom: CGFloat = 790
    let lip: CGFloat = 66 // half the height of each ellipse
    let width = right - left
    let tierHeight = (bottom - top) / 3

    func ellipse(centerY: CGFloat) -> NSRect {
        NSRect(x: left, y: centerY - lip, width: width, height: lip * 2)
    }
    // The drum's side: both edges, closed by the bottom ellipse's front half (the top ellipse covers the rest).
    let side = NSBezierPath()
    side.move(to: NSPoint(x: left, y: top))
    for point in halfEllipsePoints(in: ellipse(centerY: bottom), front: true) { side.line(to: point) }
    side.line(to: NSPoint(x: right, y: top))
    side.close()

    NSGraphicsContext.saveGraphicsState()
    shadow(bodyColors.shade, 0.32, blur: 24, y: -12).set()
    color(drum.side.1).setFill()
    side.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(colors: [color(drum.side.1), color(drum.side.0), color(drum.side.0), color(drum.side.1)],
               atLocations: [0, 0.28, 0.62, 1], colorSpace: .sRGB)!.draw(in: side, angle: 0)

    // Rims between the tiers: a darker band that follows each tier's front curve.
    for tier in 1..<3 {
        let y = top + tierHeight * CGFloat(tier)
        let rim = halfEllipse(in: ellipse(centerY: y), front: true)
        rim.lineWidth = 16
        color(drum.rim, 0.9).setStroke()
        rim.stroke()
        let gleam = halfEllipse(in: ellipse(centerY: y + 14), front: true)
        gleam.lineWidth = 6
        color(0xFFFFFF, style == "white" ? 0.9 : 0.35).setStroke()
        gleam.stroke()
    }

    // The top.
    let lid = NSBezierPath(ovalIn: ellipse(centerY: top))
    NSGradient(starting: color(drum.top.0), ending: color(drum.top.1))!.draw(in: lid, angle: -90)
    lid.lineWidth = 6
    color(drum.rim, 0.55).setStroke()
    lid.stroke()

    // The symbols on the middle tier, as on the logo: a table and a pair of braces.
    let middle = top + tierHeight * 1.5 + 22
    let symbolColor = color(drum.symbol)
    symbolColor.setStroke()
    symbolColor.setFill()
    let table = NSRect(x: 462, y: middle - 64, width: 146, height: 124)
    let frame = NSBezierPath(roundedRect: table, xRadius: 16, yRadius: 16)
    frame.lineWidth = 16
    frame.stroke()
    NSBezierPath(roundedRect: NSRect(x: table.minX, y: table.minY, width: table.width, height: 40),
                 xRadius: 16, yRadius: 16).fill()
    NSRect(x: table.minX, y: table.minY + 20, width: table.width, height: 20).fill()
    let grid = NSBezierPath()
    grid.move(to: NSPoint(x: table.minX + 52, y: table.minY + 36))
    grid.line(to: NSPoint(x: table.minX + 52, y: table.maxY))
    grid.move(to: NSPoint(x: table.minX, y: table.minY + 82))
    grid.line(to: NSPoint(x: table.maxX, y: table.minY + 82))
    grid.lineWidth = 12
    grid.stroke()
    let braces = NSAttributedString(string: "{}", attributes: [
        .font: NSFont.systemFont(ofSize: 128, weight: .heavy),
        .foregroundColor: symbolColor,
    ])
    let bracesSize = braces.size()
    braces.draw(at: NSPoint(x: 624, y: middle - bracesSize.height / 2 - 2))

    // Paw print badge on the left, overlapping the database's lower-left corner, as on every PuggleSoft icon.
    let center = NSPoint(x: 322, y: 724)
    let pads: [NSRect] = [
        NSRect(x: center.x - 92, y: center.y - 30, width: 184, height: 150),
        NSRect(x: center.x - 152, y: center.y - 112, width: 70, height: 88),
        NSRect(x: center.x - 82, y: center.y - 168, width: 72, height: 92),
        NSRect(x: center.x + 10, y: center.y - 168, width: 72, height: 92),
        NSRect(x: center.x + 82, y: center.y - 112, width: 70, height: 88),
    ]
    NSGraphicsContext.saveGraphicsState()
    shadow(0x7C2D12, 0.25, blur: 12, y: -6).set()
    NSColor.white.setFill()
    for pad in pads { NSBezierPath(ovalIn: pad.insetBy(dx: -18, dy: -18)).fill() }
    NSGraphicsContext.restoreGraphicsState()
    color(0xFFB020).setFill()
    for pad in pads { NSBezierPath(ovalIn: pad).fill() }
}

/// Points along half of the ellipse in `rect`, from left to right: the front (lower, nearer) half or the back half.
func halfEllipsePoints(in rect: NSRect, front: Bool) -> [NSPoint] {
    let steps = 96
    return (0...steps).map { step in
        let angle = CGFloat.pi * CGFloat(step) / CGFloat(steps)
        return NSPoint(x: rect.midX - cos(angle) * rect.width / 2,
                       y: rect.midY + (front ? 1 : -1) * sin(angle) * rect.height / 2)
    }
}

/// Half of the ellipse in `rect` as an open path, from left to right.
func halfEllipse(in rect: NSRect, front: Bool) -> NSBezierPath {
    let path = NSBezierPath()
    for (index, point) in halfEllipsePoints(in: rect, front: front).enumerated() {
        if index == 0 { path.move(to: point) } else { path.line(to: point) }
    }
    return path
}

func render(size: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    let context = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = context
    context.imageInterpolation = .high
    let transform = NSAffineTransform()
    transform.translateX(by: 0, yBy: CGFloat(size))
    transform.scaleX(by: CGFloat(size) / 1024, yBy: -CGFloat(size) / 1024)
    transform.concat()
    drawIcon()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

try! FileManager.default.createDirectory(at: outputFolder, withIntermediateDirectories: true)
let sizes: [(points: Int, scale: Int)] = [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)]
var images: [[String: String]] = []
for (points, scale) in sizes {
    let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
    try! render(size: points * scale).write(to: outputFolder.appendingPathComponent(name))
    images.append(["idiom": "mac", "size": "\(points)x\(points)", "scale": "\(scale)x", "filename": name])
}
let contents: [String: Any] = ["images": images, "info": ["author": "xcode", "version": 1]]
let json = try! JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
try! json.write(to: outputFolder.appendingPathComponent("Contents.json"))
print("Wrote \(sizes.count) icons to \(outputFolder.path)")
