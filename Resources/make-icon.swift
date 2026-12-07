// Draws the app icon: a dark rounded square with three status lights.
import AppKit
let out = CommandLine.arguments[1]
for size in [16, 32, 64, 128, 256, 512, 1024] {
  let img = NSImage(size: NSSize(width: size, height: size))
  img.lockFocus()
  let s = CGFloat(size), inset = s * 0.09
  let rect = NSRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
  let bg = NSBezierPath(roundedRect: rect, xRadius: s * 0.2, yRadius: s * 0.2)
  NSGradient(colors: [NSColor(calibratedRed: 0.17, green: 0.16, blue: 0.24, alpha: 1), NSColor(calibratedRed: 0.07, green: 0.07, blue: 0.1, alpha: 1)])!.draw(in: bg, angle: -90)
  let colors: [NSColor] = [.systemGreen, .systemGreen, NSColor(white: 0.35, alpha: 1)]
  for (i, c) in colors.enumerated() {
    let y = rect.maxY - rect.height * (0.28 + CGFloat(i) * 0.24)
    let bar = NSRect(x: rect.minX + rect.width * 0.16, y: y - rect.height * 0.08, width: rect.width * 0.68, height: rect.height * 0.16)
    NSColor(white: 1, alpha: 0.08).setFill(); NSBezierPath(roundedRect: bar, xRadius: bar.height * 0.3, yRadius: bar.height * 0.3).fill()
    let d = bar.height * 0.42
    c.setFill(); NSBezierPath(ovalIn: NSRect(x: bar.minX + bar.height * 0.3, y: bar.midY - d / 2, width: d, height: d)).fill()
    NSColor(white: 1, alpha: 0.28).setFill()
    NSBezierPath(roundedRect: NSRect(x: bar.minX + bar.height * 0.95, y: bar.midY - bar.height * 0.07, width: bar.width * 0.5, height: bar.height * 0.14), xRadius: 2, yRadius: 2).fill()
  }
  img.unlockFocus()
  let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
  let png = rep.representation(using: .png, properties: [:])!
  for (scale, name) in [(1, "icon_\(size)x\(size).png"), (2, "icon_\(size/2)x\(size/2)@2x.png")] where !(scale == 2 && size < 32) && !(scale == 1 && size == 1024) {
    try! png.write(to: URL(fileURLWithPath: "\(out)/\(name)"))
  }
}
