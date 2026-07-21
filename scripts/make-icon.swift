// Renders the txoko app icon (same design the app draws for its dock tile at
// runtime): flat rounded gradient tile, white speech bubble, "#" punched out.
// Usage: swift scripts/make-icon.swift <out.png> [size]
import AppKit

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png"
let size = CommandLine.arguments.count > 2 ? Int(CommandLine.arguments[2]) ?? 1024 : 1024
let s = CGFloat(size)

let image = NSImage(size: NSSize(width: s, height: s), flipped: false) { rect in
    // macOS icon grid: content sits inside ~10% margins with continuous corners.
    let inset = rect.insetBy(dx: s * 0.05, dy: s * 0.05)
    let tile = NSBezierPath(roundedRect: inset, xRadius: s * 0.21, yRadius: s * 0.21)
    let top = NSColor(calibratedHue: 0.58, saturation: 0.68, brightness: 0.78, alpha: 1)
    let bottom = NSColor(calibratedHue: 0.62, saturation: 0.74, brightness: 0.58, alpha: 1)
    NSGradient(starting: top, ending: bottom)?.draw(in: tile, angle: -90)

    // Speech bubble
    let b = inset.insetBy(dx: s * 0.16, dy: s * 0.20)
    let bubbleRect = NSRect(x: b.minX, y: b.minY + s * 0.10, width: b.width, height: b.height - s * 0.06)
    let bubble = NSBezierPath(roundedRect: bubbleRect, xRadius: s * 0.14, yRadius: s * 0.14)
    let tail = NSBezierPath()
    tail.move(to: NSPoint(x: bubbleRect.minX + s * 0.14, y: bubbleRect.minY + s * 0.02))
    tail.line(to: NSPoint(x: bubbleRect.minX + s * 0.10, y: bubbleRect.minY - s * 0.09))
    tail.line(to: NSPoint(x: bubbleRect.minX + s * 0.30, y: bubbleRect.minY + s * 0.02))
    tail.close()
    NSColor.white.setFill()
    bubble.fill()
    tail.fill()

    // '#' punched through the bubble
    let font = NSFont.systemFont(ofSize: s * 0.34, weight: .bold)
    let text = "#" as NSString
    let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.black]
    let ts = text.size(withAttributes: attrs)
    NSGraphicsContext.current?.cgContext.setBlendMode(.destinationOut)
    text.draw(at: NSPoint(x: bubbleRect.midX - ts.width / 2, y: bubbleRect.midY - ts.height / 2),
              withAttributes: attrs)
    NSGraphicsContext.current?.cgContext.setBlendMode(.normal)
    return true
}

guard let tiff = image.tiffRepresentation,
      let rep = NSBitmapImageRep(data: tiff),
      let png = rep.representation(using: .png, properties: [:]) else {
    fputs("render failed\n", stderr)
    exit(1)
}
try! png.write(to: URL(fileURLWithPath: out))
print("wrote \(out) (\(size)x\(size))")
