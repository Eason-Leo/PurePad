import AppKit
import CoreGraphics
import Foundation

/// Pure-vector generator for the minimalist PurePad macOS app icon:
/// - Transparent outer canvas with standard Apple macOS icon safe-area margins
/// - Crisp pure white squircle card (#FFFFFF) with subtle macOS elevation shadow
/// - Centered 2x2 rounded-square grid: soft cool light gray (#D9DFE7) + top-right Apple Blue (#007AFF)
/// - Zero unnecessary glare or glass noise; razor-sharp antialiased rendering at every iconset size
func renderPurePadIconPNG(pixelSize: Int, to url: URL) throws {
    let size = CGFloat(pixelSize)
    guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(
            data: nil,
            width: pixelSize,
            height: pixelSize,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          ) else {
        throw NSError(domain: "PurePadIconGen", code: 1)
    }

    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high
    ctx.clear(CGRect(x: 0, y: 0, width: size, height: size))

    // Standard Apple macOS icon safe-area inset (~9.8% margin on each side -> 824x824 body in 1024x1024 canvas)
    let inset = size * 0.098
    let cardRect = CGRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
    let cornerRadius = cardRect.width * 0.225
    let cardPath = CGPath(roundedRect: cardRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

    // 1. Soft macOS elevation shadow + pure white squircle body
    ctx.saveGState()
    if pixelSize >= 32 {
        ctx.setShadow(
            offset: CGSize(width: 0, height: -size * 0.014),
            blur: size * 0.032,
            color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.16)
        )
    }
    ctx.addPath(cardPath)
    ctx.setFillColor(CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // Whisper-subtle hairline edge so the pure white squircle remains crisp on white Finder backgrounds
    ctx.saveGState()
    ctx.addPath(cardPath)
    ctx.setStrokeColor(CGColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.055))
    ctx.setLineWidth(max(0.75, size * 0.0025))
    ctx.strokePath()
    ctx.restoreGState()

    // 2. Centered 2x2 minimalist rounded-square grid
    let gridPadding = cardRect.width * 0.192
    let gap = cardRect.width * 0.072
    let tileSize = (cardRect.width - gridPadding * 2 - gap) * 0.5
    let tileRadius = tileSize * 0.22

    // Soft cool light gray (#D9DFE7) & crisp Apple Blue (#007AFF)
    let softGray = CGColor(srgbRed: 217.0 / 255.0, green: 223.0 / 255.0, blue: 231.0 / 255.0, alpha: 1.0)
    let appleBlue = CGColor(srgbRed: 0.0, green: 122.0 / 255.0, blue: 1.0, alpha: 1.0)

    // CoreGraphics origin is bottom-left:
    // row 0 = bottom row, row 1 = top row; col 0 = left, col 1 = right
    for row in 0..<2 {
        for col in 0..<2 {
            let x = cardRect.minX + gridPadding + CGFloat(col) * (tileSize + gap)
            let y = cardRect.minY + gridPadding + CGFloat(row) * (tileSize + gap)
            let tileRect = CGRect(x: x, y: y, width: tileSize, height: tileSize)
            let tilePath = CGPath(roundedRect: tileRect, cornerWidth: tileRadius, cornerHeight: tileRadius, transform: nil)

            let isTopRight = (row == 1 && col == 1)
            ctx.addPath(tilePath)
            ctx.setFillColor(isTopRight ? appleBlue : softGray)
            ctx.fillPath()
        }
    }

    guard let cgImage = ctx.makeImage() else {
        throw NSError(domain: "PurePadIconGen", code: 2)
    }
    let rep = NSBitmapImageRep(cgImage: cgImage)
    rep.size = NSSize(width: pixelSize, height: pixelSize)
    guard let pngData = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "PurePadIconGen", code: 3)
    }
    try pngData.write(to: url, options: .atomic)
}

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: swift make_icon.swift <output_dir>\n", stderr)
    exit(1)
}

let outputDir = URL(fileURLWithPath: CommandLine.arguments[1])
let iconsetDir = outputDir.appendingPathComponent("AppIcon.iconset")
let fm = FileManager.default
try? fm.removeItem(at: iconsetDir)
try fm.createDirectory(at: iconsetDir, withIntermediateDirectories: true)

let specs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

for (filename, px) in specs {
    try renderPurePadIconPNG(pixelSize: px, to: iconsetDir.appendingPathComponent(filename))
}

print("Generated PurePad iconset at \(iconsetDir.path)")
