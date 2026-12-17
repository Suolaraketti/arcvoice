import AppKit
import CoreGraphics

let S: CGFloat = 1024
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: Int(S), height: Int(S), bitsPerComponent: 8, bytesPerRow: 0, space: space,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
// Work in a top-left origin, 100 units across.
ctx.translateBy(x: 0, y: S); ctx.scaleBy(x: S / 100, y: -S / 100)

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: space, components: [CGFloat((hex >> 16) & 0xFF) / 255, CGFloat((hex >> 8) & 0xFF) / 255, CGFloat(hex & 0xFF) / 255, a])!
}
func gradient(_ stops: [(CGFloat, CGColor)]) -> CGGradient {
    CGGradient(colorsSpace: space, colors: stops.map { $0.1 } as CFArray, locations: stops.map { $0.0 })!
}

// Paper: blush, lighter where the light falls.
ctx.setFillColor(rgb(0xF4D3DA)); ctx.fill(CGRect(x: 0, y: 0, width: 100, height: 100))
ctx.drawRadialGradient(gradient([(0, rgb(0xFDF1F1)), (0.55, rgb(0xF8DFE3)), (1, rgb(0xEFC3CD))]),
                       startCenter: CGPoint(x: 42, y: 30), startRadius: 0, endCenter: CGPoint(x: 50, y: 50), endRadius: 78,
                       options: [.drawsAfterEndLocation])

// A little larger, about its own middle.
ctx.translateBy(x: 50, y: 52); ctx.scaleBy(x: 1.13, y: 1.13); ctx.translateBy(x: -50, y: -53)

// The heart: two pages of an open book. Each half is its own page.
func half(_ sign: CGFloat) -> CGPath {
    let p = CGMutablePath()
    func x(_ v: CGFloat) -> CGFloat { 50 + sign * v }
    p.move(to: CGPoint(x: x(0), y: 37.5))
    p.addCurve(to: CGPoint(x: x(30), y: 43), control1: CGPoint(x: x(8), y: 22.5), control2: CGPoint(x: x(30), y: 23.5))
    p.addCurve(to: CGPoint(x: x(0), y: 82), control1: CGPoint(x: x(30), y: 60.5), control2: CGPoint(x: x(10), y: 70.5))
    p.closeSubpath()
    return p
}
let heart = CGMutablePath(); heart.addPath(half(-1)); heart.addPath(half(1))

// Its shadow on the paper.
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -3.2 * S / 100), blur: 6 * S / 100, color: rgb(0x7A2546, 0.34))
ctx.addPath(heart); ctx.setFillColor(rgb(0x8E2F52)); ctx.fillPath()
ctx.restoreGState()

// Pages: berry, a little lighter toward the top left.
ctx.saveGState(); ctx.addPath(heart); ctx.clip()
ctx.drawLinearGradient(gradient([(0, rgb(0xAE4470)), (0.5, rgb(0x93315A)), (1, rgb(0x74213F))]),
                       start: CGPoint(x: 28, y: 24), end: CGPoint(x: 68, y: 84), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
// The gutter: pages dip toward the spine.
ctx.drawLinearGradient(gradient([(0, rgb(0x4E1228, 0)), (0.5, rgb(0x4E1228, 0.42)), (1, rgb(0x4E1228, 0))]),
                       start: CGPoint(x: 43.5, y: 0), end: CGPoint(x: 56.5, y: 0), options: [])
ctx.drawLinearGradient(gradient([(0, rgb(0xFFFFFF, 0)), (1, rgb(0xFFFFFF, 0.10))]),
                       start: CGPoint(x: 50, y: 0), end: CGPoint(x: 22, y: 0), options: [.drawsAfterEndLocation])
ctx.restoreGState()

// The spine.
ctx.setStrokeColor(rgb(0xFBE6EA, 0.92)); ctx.setLineWidth(1.5); ctx.setLineCap(.round)
ctx.move(to: CGPoint(x: 50, y: 40.5)); ctx.addLine(to: CGPoint(x: 50, y: 77.5)); ctx.strokePath()

// Lines of text, following the curve of each page.
ctx.setStrokeColor(rgb(0xFBE6EA, 0.78)); ctx.setLineWidth(1.55)
for (i, y) in [44.5, 51.5, 58.5].enumerated() {
    let y = CGFloat(y)
    let reach: CGFloat = [20.5, 19.5, 15.5][i]
    for sign in [CGFloat(-1), 1] {
        ctx.move(to: CGPoint(x: 50 + sign * 5.2, y: y + 1.6))
        ctx.addQuadCurve(to: CGPoint(x: 50 + sign * reach, y: y - 0.6), control: CGPoint(x: 50 + sign * (reach * 0.55), y: y - 1.4))
    }
    ctx.strokePath()
}

let image = ctx.makeImage()!
let rep = NSBitmapImageRep(cgImage: image)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
