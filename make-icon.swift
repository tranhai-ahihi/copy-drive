import AppKit
let out = CommandLine.arguments[1]
for (pt, scale) in [(16,1),(16,2),(32,1),(32,2),(128,1),(128,2),(256,1),(256,2),(512,1),(512,2)] {
    let px = pt * scale, s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let box = NSRect(x: s*0.1, y: s*0.1, width: s*0.8, height: s*0.8)
    let path = NSBezierPath(roundedRect: box, xRadius: s*0.18, yRadius: s*0.18)
    NSGradient(starting: NSColor(red: 0.10, green: 0.42, blue: 0.36, alpha: 1), ending: NSColor(red: 0.16, green: 0.62, blue: 0.50, alpha: 1))!.draw(in: path, angle: 90)
    let cfg = NSImage.SymbolConfiguration(pointSize: s*0.36, weight: .medium).applying(.init(paletteColors: [.white]))
    let img = NSImage(systemSymbolName: "folder.fill.badge.plus", accessibilityDescription: nil)!.withSymbolConfiguration(cfg)!
    img.draw(in: NSRect(x: (s-img.size.width)/2, y: (s-img.size.height)/2, width: img.size.width, height: img.size.height))
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(out)/icon_\(pt)x\(pt)\(scale == 2 ? "@2x" : "").png"))
}
