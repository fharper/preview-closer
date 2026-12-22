// Renders AppIcon.icns for Preview Closer.
// Run via ./make_icon.sh. Draws a document with a close badge, at every size
// the iconset needs.

import AppKit
import CoreGraphics
import Foundation

let canvas: CGFloat = 1024

func roundedPath(_ rect: CGRect, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

func draw(into ctx: CGContext) {
    let space = CGColorSpaceCreateDeviceRGB()
    func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
        CGColor(colorSpace: space, components: [r / 255, g / 255, b / 255, a])!
    }

    // ---- Background, blue gradient top to bottom.
    //
    // Drawn edge to edge, deliberately: macOS 26 masks a legacy .icns to its
    // own rounded container. Draw our own rounded plate here and it ends up
    // nested inside that one, a plate within a plate. Bleeding past the canvas
    // lets the system shape be the icon's shape. The overscan keeps the mask
    // from catching a transparent sliver at the corners.
    let bleed = CGRect(x: -40, y: -40, width: canvas + 80, height: canvas + 80)

    ctx.saveGState()
    ctx.addPath(CGPath(rect: bleed, transform: nil))
    ctx.clip()
    let bg = CGGradient(
        colorsSpace: space,
        colors: [rgb(90, 158, 255), rgb(30, 78, 200)] as CFArray,
        locations: [0, 1])!
    ctx.drawLinearGradient(
        bg,
        start: CGPoint(x: canvas / 2, y: bleed.maxY),
        end: CGPoint(x: canvas / 2, y: bleed.minY),
        options: [])
    ctx.restoreGState()

    // ---- Document sheet
    let fold: CGFloat = 130
    let doc = CGRect(x: 300, y: 250, width: 390, height: 500)
    let sheet = CGMutablePath()
    let r: CGFloat = 34
    sheet.move(to: CGPoint(x: doc.minX, y: doc.minY + r))
    sheet.addArc(
        tangent1End: CGPoint(x: doc.minX, y: doc.minY),
        tangent2End: CGPoint(x: doc.minX + r, y: doc.minY), radius: r)
    sheet.addLine(to: CGPoint(x: doc.maxX - r, y: doc.minY))
    sheet.addArc(
        tangent1End: CGPoint(x: doc.maxX, y: doc.minY),
        tangent2End: CGPoint(x: doc.maxX, y: doc.minY + r), radius: r)
    sheet.addLine(to: CGPoint(x: doc.maxX, y: doc.maxY - fold))  // up to the fold
    sheet.addLine(to: CGPoint(x: doc.maxX - fold, y: doc.maxY))  // diagonal
    sheet.addLine(to: CGPoint(x: doc.minX + r, y: doc.maxY))
    sheet.addArc(
        tangent1End: CGPoint(x: doc.minX, y: doc.maxY),
        tangent2End: CGPoint(x: doc.minX, y: doc.maxY - r), radius: r)
    sheet.closeSubpath()

    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -12), blur: 30,
        color: rgb(0, 0, 0, 0.22))
    ctx.addPath(sheet)
    ctx.setFillColor(rgb(255, 255, 255))
    ctx.fillPath()
    ctx.restoreGState()

    // Folded corner, shaded so the fold reads
    let corner = CGMutablePath()
    corner.move(to: CGPoint(x: doc.maxX - fold, y: doc.maxY))
    corner.addLine(to: CGPoint(x: doc.maxX - fold, y: doc.maxY - fold))
    corner.addLine(to: CGPoint(x: doc.maxX, y: doc.maxY - fold))
    corner.closeSubpath()
    ctx.addPath(corner)
    ctx.setFillColor(rgb(198, 214, 240))
    ctx.fillPath()

    // ---- Text lines on the sheet
    ctx.setFillColor(rgb(176, 192, 214))
    let lineX = doc.minX + 56
    let lineH: CGFloat = 34
    for (i, width) in [CGFloat(200), 278, 278].enumerated() {
        let y = doc.maxY - 190 - CGFloat(i) * 72
        ctx.addPath(roundedPath(CGRect(x: lineX, y: y, width: width, height: lineH), lineH / 2))
        ctx.fillPath()
    }

    // ---- Close badge, bottom-right
    let badge = CGPoint(x: 688, y: 322)
    let radius: CGFloat = 148

    ctx.setFillColor(rgb(255, 255, 255))
    ctx.addPath(
        CGPath(
            ellipseIn: CGRect(
                x: badge.x - radius - 26, y: badge.y - radius - 26,
                width: (radius + 26) * 2, height: (radius + 26) * 2),
            transform: nil))
    ctx.fillPath()

    ctx.setFillColor(rgb(255, 69, 58))
    ctx.addPath(
        CGPath(
            ellipseIn: CGRect(
                x: badge.x - radius, y: badge.y - radius,
                width: radius * 2, height: radius * 2),
            transform: nil))
    ctx.fillPath()

    ctx.setStrokeColor(rgb(255, 255, 255))
    ctx.setLineWidth(56)
    ctx.setLineCap(.round)
    let arm: CGFloat = 60
    ctx.move(to: CGPoint(x: badge.x - arm, y: badge.y - arm))
    ctx.addLine(to: CGPoint(x: badge.x + arm, y: badge.y + arm))
    ctx.move(to: CGPoint(x: badge.x - arm, y: badge.y + arm))
    ctx.addLine(to: CGPoint(x: badge.x + arm, y: badge.y - arm))
    ctx.strokePath()
}

func render(size: Int, to url: URL) {
    let s = CGFloat(size)
    guard
        let ctx = CGContext(
            data: nil, width: size, height: size,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else {
        fatalError("could not create context for \(size)")
    }
    ctx.interpolationQuality = .high
    ctx.scaleBy(x: s / canvas, y: s / canvas)
    draw(into: ctx)

    guard let image = ctx.makeImage() else { fatalError("no image at \(size)") }
    let rep = NSBitmapImageRep(cgImage: image)
    rep.size = NSSize(width: size, height: size)
    guard let png = rep.representation(using: .png, properties: [:]) else {
        fatalError("no png at \(size)")
    }
    try! png.write(to: url)
}

// MARK: - Write the iconset

let outDir = URL(
    fileURLWithPath: CommandLine.arguments.count > 1
        ? CommandLine.arguments[1]
        : "AppIcon.iconset")
try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

let entries: [(String, Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32),
    ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256),
    ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]
for (name, size) in entries {
    render(size: size, to: outDir.appendingPathComponent("\(name).png"))
}
print("wrote \(entries.count) sizes to \(outDir.path)")
