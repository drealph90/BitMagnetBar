import AppKit
import CoreGraphics

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: make_icon <output.icns>\n", stderr)
    exit(1)
}

let outputPath = CommandLine.arguments[1]

func renderIconPNG(pixelSize: Int) throws -> Data {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: pixelSize,
        height: pixelSize,
        bitsPerComponent: 8,
        bytesPerRow: pixelSize * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw NSError(domain: "make_icon", code: 1)
    }

    let scale = CGFloat(pixelSize) / 1024.0
    ctx.scaleBy(x: scale, y: scale)

    let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
    NSGraphicsContext.current = nsCtx

    let inset: CGFloat = 64
    let iconRect = NSRect(x: inset, y: inset, width: 1024 - inset * 2, height: 1024 - inset * 2)
    let squircle = NSBezierPath(roundedRect: iconRect, xRadius: 210, yRadius: 210)

    NSGraphicsContext.saveGraphicsState()
    squircle.addClip()

    let bgGradient = NSGradient(colors: [
        NSColor(calibratedRed: 0.08, green: 0.11, blue: 0.18, alpha: 1.0),
        NSColor(calibratedRed: 0.13, green: 0.21, blue: 0.36, alpha: 1.0),
        NSColor(calibratedRed: 0.10, green: 0.33, blue: 0.48, alpha: 1.0)
    ])!
    bgGradient.draw(in: iconRect, angle: 60)

    let glowCenter = NSPoint(x: 512, y: 560)
    let glowGradient = NSGradient(colors: [
        NSColor(calibratedRed: 0.25, green: 0.78, blue: 0.96, alpha: 0.30),
        NSColor(calibratedRed: 0.25, green: 0.78, blue: 0.96, alpha: 0.0)
    ])!
    glowGradient.draw(fromCenter: glowCenter, radius: 20, toCenter: glowCenter, radius: 420, options: [])

    for (r, alpha) in [(290.0, 0.18), (370.0, 0.12)] {
        let arc = NSBezierPath()
        arc.lineWidth = 10
        arc.appendArc(withCenter: NSPoint(x: 512, y: 630), radius: r, startAngle: 25, endAngle: 155, clockwise: false)
        NSColor(calibratedRed: 0.55, green: 0.90, blue: 1.0, alpha: alpha).setStroke()
        arc.stroke()
    }

    let magnetPath = NSBezierPath()
    magnetPath.lineWidth = 104
    magnetPath.lineCapStyle = .butt
    magnetPath.lineJoinStyle = .round
    magnetPath.move(to: NSPoint(x: 342, y: 660))
    magnetPath.line(to: NSPoint(x: 342, y: 440))
    magnetPath.appendArc(withCenter: NSPoint(x: 512, y: 440), radius: 170, startAngle: 180, endAngle: 0, clockwise: false)
    magnetPath.line(to: NSPoint(x: 682, y: 660))

    let shadow = NSShadow()
    shadow.shadowColor = NSColor(calibratedWhite: 0, alpha: 0.45)
    shadow.shadowOffset = NSSize(width: 0, height: -14)
    shadow.shadowBlurRadius = 28
    shadow.set()

    NSColor(calibratedRed: 0.93, green: 0.96, blue: 1.0, alpha: 1.0).setStroke()
    magnetPath.stroke()

    NSShadow().set()
    let tipGradient = NSGradient(colors: [
        NSColor(calibratedRed: 0.28, green: 0.80, blue: 0.98, alpha: 1.0),
        NSColor(calibratedRed: 0.18, green: 0.58, blue: 0.92, alpha: 1.0)
    ])!
    let leftTip = NSBezierPath(roundedRect: NSRect(x: 290, y: 654, width: 104, height: 84), xRadius: 14, yRadius: 14)
    let rightTip = NSBezierPath(roundedRect: NSRect(x: 630, y: 654, width: 104, height: 84), xRadius: 14, yRadius: 14)
    tipGradient.draw(in: leftTip, angle: 90)
    tipGradient.draw(in: rightTip, angle: 90)

    let nodeDot = NSBezierPath(ovalIn: NSRect(x: 472, y: 650, width: 80, height: 80))
    NSColor(calibratedRed: 0.35, green: 0.92, blue: 0.72, alpha: 1.0).setFill()
    nodeDot.fill()

    NSGraphicsContext.restoreGraphicsState()

    let rim = NSBezierPath(roundedRect: iconRect.insetBy(dx: 2, dy: 2), xRadius: 208, yRadius: 208)
    rim.lineWidth = 4
    NSColor(calibratedWhite: 1.0, alpha: 0.16).setStroke()
    rim.stroke()

    guard let cgImage = ctx.makeImage() else {
        throw NSError(domain: "make_icon", code: 2)
    }
    let rep = NSBitmapImageRep(cgImage: cgImage)
    guard let pngData = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "make_icon", code: 3)
    }
    return pngData
}

func appendUInt32BE(_ data: inout Data, _ value: UInt32) {
    var be = value.bigEndian
    withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
}

let entries: [(String, Int)] = [
    ("icp4", 16),
    ("icp5", 32),
    ("ic11", 32),
    ("icp6", 64),
    ("ic12", 64),
    ("ic07", 128),
    ("ic13", 256),
    ("ic08", 256),
    ("ic14", 512),
    ("ic09", 512),
    ("ic10", 1024)
]

var body = Data()
for (tag, px) in entries {
    let png = try renderIconPNG(pixelSize: px)
    body.append(contentsOf: tag.utf8)
    appendUInt32BE(&body, UInt32(8 + png.count))
    body.append(png)
}

var icns = Data("icns".utf8)
appendUInt32BE(&icns, UInt32(8 + body.count))
icns.append(body)

try icns.write(to: URL(fileURLWithPath: outputPath))
