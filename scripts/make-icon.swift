// Draws the Jarvis app icon (dark tile, glowing cyan reactor rings) as a 1024×1024 PNG.
// Usage: swift scripts/make-icon.swift <output.png>
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let size = 1024
let out = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "AppIcon.png")

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

let space = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
let full = CGFloat(size)
let center = CGPoint(x: full / 2, y: full / 2)

// Tile: macOS icon grid — 824pt body inside a 1024 canvas, continuous-ish corner radius.
let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
let tilePath = CGPath(roundedRect: tile, cornerWidth: 185, cornerHeight: 185, transform: nil)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: rgb(0x000000, 0.5))
ctx.addPath(tilePath)
ctx.setFillColor(rgb(0x05080C))
ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(tilePath)
ctx.clip()
// Soft radial lift behind the reactor.
let lift = CGGradient(colorsSpace: space, colors: [rgb(0x0F2A36), rgb(0x0B1219), rgb(0x05080C)] as CFArray,
                      locations: [0, 0.45, 1])!
ctx.drawRadialGradient(lift, startCenter: center, startRadius: 0, endCenter: center, endRadius: 460, options: [])

func ring(radius: CGFloat, width: CGFloat, color: CGColor, glow: CGFloat, dash: [CGFloat]? = nil) {
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: glow, color: rgb(0x29D3FF, 0.9))
    ctx.setStrokeColor(color)
    ctx.setLineWidth(width)
    if let dash { ctx.setLineDash(phase: 0, lengths: dash) }
    ctx.addEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
    ctx.strokePath()
    ctx.restoreGState()
}

ring(radius: 300, width: 10, color: rgb(0x1A6E85), glow: 18)
ring(radius: 252, width: 22, color: rgb(0x29D3FF, 0.85), glow: 40, dash: [70, 28])
ring(radius: 180, width: 14, color: rgb(0x29D3FF), glow: 36)

// Glowing core.
let core = CGGradient(colorsSpace: space,
                      colors: [rgb(0xFFFFFF), rgb(0xD8F3FF), rgb(0x29D3FF, 0.9), rgb(0x29D3FF, 0)] as CFArray,
                      locations: [0, 0.25, 0.55, 1])!
ctx.drawRadialGradient(core, startCenter: center, startRadius: 0, endCenter: center, endRadius: 130, options: [])
ctx.restoreGState()

// Thin rim so the tile reads on dark Docks.
ctx.addPath(tilePath)
ctx.setStrokeColor(rgb(0x29D3FF, 0.25))
ctx.setLineWidth(3)
ctx.strokePath()

let image = ctx.makeImage()!
let dest = CGImageDestinationCreateWithURL(out as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(dest, image, nil)
guard CGImageDestinationFinalize(dest) else { fatalError("could not write \(out.path)") }
print("wrote \(out.path)")
