import AppKit

let size: CGFloat = 1024
let out = CommandLine.arguments[1]
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: Int(size), height: Int(size), bitsPerComponent: 8, bytesPerRow: 0,
                    space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255, blue: CGFloat(hex & 0xff) / 255, alpha: a)
}
let orange = rgb(0xD97757), cream = rgb(0xF4EDE4)

// Background: warm dark diagonal gradient (iOS applies the rounded mask).
let bg = CGGradient(colorsSpace: cs, colors: [rgb(0x2E2722), rgb(0x16120F)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(bg, start: CGPoint(x: 0, y: size), end: CGPoint(x: size, y: 0), options: [])

// Soft glow behind the window.
let glow = CGGradient(colorsSpace: cs, colors: [rgb(0xD97757, 0.28), rgb(0xD97757, 0)] as CFArray, locations: [0, 1])!
ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 470, y: 450), startRadius: 0, endCenter: CGPoint(x: 470, y: 450), endRadius: 520, options: [])

// Centre the window and arcs as a group.
ctx.translateBy(x: -45, y: -35)

// Terminal window.
let win = CGRect(x: 150, y: 190, width: 640, height: 500)
let winPath = CGPath(roundedRect: win, cornerWidth: 92, cornerHeight: 92, transform: nil)
ctx.addPath(winPath); ctx.setFillColor(rgb(0x231D19)); ctx.fillPath()
ctx.addPath(winPath); ctx.setStrokeColor(orange); ctx.setLineWidth(34); ctx.strokePath()
// Title bar dots.
for (i, a) in [0.95, 0.6, 0.35].enumerated() {
    ctx.setFillColor(rgb(0xD97757, a))
    ctx.fillEllipse(in: CGRect(x: win.minX + 70 + CGFloat(i) * 64, y: win.maxY - 105, width: 38, height: 38))
}

// Prompt: chevron and cursor.
ctx.setStrokeColor(cream); ctx.setLineWidth(56); ctx.setLineCap(.round); ctx.setLineJoin(.round)
ctx.move(to: CGPoint(x: 268, y: 470)); ctx.addLine(to: CGPoint(x: 388, y: 385)); ctx.addLine(to: CGPoint(x: 268, y: 300))
ctx.strokePath()
ctx.move(to: CGPoint(x: 450, y: 300)); ctx.addLine(to: CGPoint(x: 600, y: 300)); ctx.strokePath()

// Signal arcs from the window's top-right corner: remote control.
let corner = CGPoint(x: 770, y: 710)
ctx.setStrokeColor(orange); ctx.setLineCap(.round)
for (i, r) in [70.0, 135.0, 200.0].enumerated() {
    ctx.setLineWidth(i == 0 ? 40 : 36)
    ctx.addArc(center: corner, radius: CGFloat(r), startAngle: .pi * 0.05, endAngle: .pi * 0.45, clockwise: false)
    ctx.strokePath()
}
ctx.setFillColor(orange); ctx.fillEllipse(in: CGRect(x: corner.x - 24, y: corner.y - 24, width: 48, height: 48))

let img = ctx.makeImage()!
let rep = NSBitmapImageRep(cgImage: img)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
