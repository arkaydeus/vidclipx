// Draws the placeholder VidClipX app icon (a film strip and scissors on a rounded-rect
// gradient) as a 1024×1024 PNG. `scripts/make-icon.sh` runs this and builds the asset
// catalog from it. Replace the asset catalog when a designed icon is ready.
//
// Usage: swift scripts/make-icon.swift <output.png>

import AppKit

let arguments = CommandLine.arguments
guard arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: make-icon.swift <output.png>\n".utf8))
    exit(64)
}
let outputURL = URL(fileURLWithPath: arguments[1])

let side = 1024
guard let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
) else { fatalError("Could not create bitmap") }
rep.size = NSSize(width: side, height: side)

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let context = NSGraphicsContext.current!.cgContext

func color(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
    NSColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
        green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255,
        alpha: alpha
    )
}

// macOS icon grid: an 824-pt body centred on a 1024-pt canvas, with a soft drop shadow.
let body = NSRect(x: 100, y: 100, width: 824, height: 824)
let bodyPath = NSBezierPath(roundedRect: body, xRadius: 185, yRadius: 185)

context.saveGState()
let shadow = NSShadow()
shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
shadow.shadowOffset = NSSize(width: 0, height: -12)
shadow.shadowBlurRadius = 28
shadow.set()
color(0x2A1B5C).setFill()
bodyPath.fill()
context.restoreGState()

// Background gradient.
context.saveGState()
bodyPath.addClip()
NSGradient(colors: [color(0x5B3DF5), color(0xC2338A), color(0xFF7A45)],
           atLocations: [0, 0.6, 1], colorSpace: .sRGB)!
    .draw(in: body, angle: -55)
// Soft top highlight.
NSGradient(colors: [NSColor.white.withAlphaComponent(0.22), NSColor.white.withAlphaComponent(0)])!
    .draw(in: NSRect(x: body.minX, y: body.midY, width: body.width, height: body.height / 2), angle: -90)
context.restoreGState()

// Film strip: a dark band, tilted, with sprocket holes and three frames, clipped to the body.
context.saveGState()
bodyPath.addClip()
context.translateBy(x: 512, y: 420)
context.rotate(by: -12 * .pi / 180)
let strip = NSRect(x: -560, y: -140, width: 1120, height: 280)
context.saveGState()
let stripShadow = NSShadow()
stripShadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
stripShadow.shadowOffset = NSSize(width: 0, height: -10)
stripShadow.shadowBlurRadius = 24
stripShadow.set()
color(0x17132B).setFill()
NSBezierPath(roundedRect: strip, xRadius: 28, yRadius: 28).fill()
context.restoreGState()

color(0xF4F1FF, alpha: 0.95).setFill()
var holeX = strip.minX + 34
while holeX + 40 < strip.maxX - 20 {
    for holeY in [strip.maxY - 56, strip.minY + 24] {
        NSBezierPath(roundedRect: NSRect(x: holeX, y: holeY, width: 40, height: 32),
                     xRadius: 8, yRadius: 8).fill()
    }
    holeX += 72
}
let frameWidth: CGFloat = 250
let frameGap: CGFloat = 26
let framesWidth = frameWidth * 3 + frameGap * 2
for index in 0..<3 {
    let frame = NSRect(
        x: -framesWidth / 2 + CGFloat(index) * (frameWidth + frameGap),
        y: -78, width: frameWidth, height: 156
    )
    let tint = index == 1 ? color(0xFFB36B) : color(0x7C6BFF)
    NSGradient(colors: [tint, tint.blended(withFraction: 0.45, of: .black)!])!
        .draw(in: NSBezierPath(roundedRect: frame, xRadius: 14, yRadius: 14), angle: -90)
}
// Dashed cut lines between frames.
NSColor.white.setStroke()
for index in 1...2 {
    let x = -framesWidth / 2 + CGFloat(index) * (frameWidth + frameGap) - frameGap / 2
    let cut = NSBezierPath()
    cut.move(to: NSPoint(x: x, y: strip.minY - 40))
    cut.line(to: NSPoint(x: x, y: strip.maxY + 40))
    cut.lineWidth = 8
    cut.setLineDash([22, 14], count: 2, phase: 0)
    cut.lineCapStyle = .round
    cut.stroke()
}
context.restoreGState()

// Scissors glyph, top right.
let configuration = NSImage.SymbolConfiguration(pointSize: 250, weight: .semibold)
    .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
if let scissors = NSImage(systemSymbolName: "scissors", accessibilityDescription: nil)?
    .withSymbolConfiguration(configuration) {
    let size = scissors.size
    context.saveGState()
    let glyphShadow = NSShadow()
    glyphShadow.shadowColor = NSColor.black.withAlphaComponent(0.4)
    glyphShadow.shadowOffset = NSSize(width: 0, height: -8)
    glyphShadow.shadowBlurRadius = 18
    glyphShadow.set()
    scissors.draw(in: NSRect(x: 640 - size.width / 2, y: 735 - size.height / 2,
                             width: size.width, height: size.height))
    context.restoreGState()
}

NSGraphicsContext.restoreGraphicsState()

guard let png = rep.representation(using: .png, properties: [:]) else {
    fatalError("Could not encode PNG")
}
try png.write(to: outputURL)
