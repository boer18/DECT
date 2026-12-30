import AppKit
import Foundation

// Native vector rendering of Assets/AppIcon.svg, aligned to the Skillhub & PMTGAB macOS icon design system:
// 820x820 rounded macOS squircle tile + soft drop shadow + 3-card diagonal cascade + crisp spreadsheet glyph.
let output = CommandLine.arguments[1]
let size = 1024

func srgb(_ red: Int, _ green: Int, _ blue: Int, alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255, blue: CGFloat(blue) / 255, alpha: alpha)
}

let bitmap = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: size,
    pixelsHigh: size,
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
)!

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)!

// 1. Soft macOS tile drop shadow matching Skillhub & PMTGAB
let shadow = NSShadow()
shadow.shadowColor = srgb(14, 44, 96, alpha: 0.24)
shadow.shadowBlurRadius = 42
shadow.shadowOffset = NSSize(width: 0, height: -25)
shadow.set()

// 2. Signature 820x820 macOS squircle tile with -57deg vibrant Apple Sky-Azure gradient
let tile = NSBezierPath(roundedRect: NSRect(x: 102, y: 114, width: 820, height: 820), xRadius: 178, yRadius: 178)
NSGradient(starting: srgb(57, 155, 250), ending: srgb(18, 96, 218))!.draw(in: tile, angle: -57)
NSShadow().set()

// 3. Exact 3-card diagonal cascade matching Skillhub & PMTGAB geometry (360x238, r=48)
let cards: [(Int, CGFloat, CGFloat, NSColor)] = [
    (0, 298, 345, srgb(142, 201, 255)),
    (1, 341, 407, srgb(204, 231, 255)),
    (2, 384, 469, srgb(248, 251, 255))
]

for (index, x, y, tint) in cards {
    let card = NSBezierPath(roundedRect: NSRect(x: x, y: y, width: 360, height: 238), xRadius: 48, yRadius: 48)
    tint.setFill()
    card.fill()

    if index == 2 {
        // Airy, minimal rounded-pill spreadsheet grid centered inside the crisp white front card
        let gx = x + 66
        let gw: CGFloat = 228
        let gap: CGFloat = 13
        let leftW: CGFloat = 76
        let rightW: CGFloat = gw - leftW - gap

        // Top header bar (deep brand azure)
        srgb(22, 108, 226).setFill()
        NSBezierPath(roundedRect: NSRect(x: gx, y: y + 150, width: gw, height: 36), xRadius: 12, yRadius: 12).fill()

        // Row 1 (medium-deep key cell + medium value cell)
        srgb(54, 146, 246).setFill()
        NSBezierPath(roundedRect: NSRect(x: gx, y: y + 100, width: leftW, height: 37), xRadius: 11, yRadius: 11).fill()
        srgb(92, 173, 252).setFill()
        NSBezierPath(roundedRect: NSRect(x: gx + leftW + gap, y: y + 100, width: rightW, height: 37), xRadius: 11, yRadius: 11).fill()

        // Row 2 (medium key cell + soft progressive value cell)
        srgb(92, 173, 252).setFill()
        NSBezierPath(roundedRect: NSRect(x: gx, y: y + 50, width: leftW, height: 37), xRadius: 11, yRadius: 11).fill()
        srgb(148, 204, 255).setFill()
        NSBezierPath(roundedRect: NSRect(x: gx + leftW + gap, y: y + 50, width: rightW, height: 37), xRadius: 11, yRadius: 11).fill()
    }
}

NSGraphicsContext.restoreGraphicsState()
try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: output))
