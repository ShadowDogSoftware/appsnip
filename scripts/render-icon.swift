import AppKit

// Draws the app icon at each native resolution. No web assets or icon fonts.
func render(_ pixels: Int) throws -> Data {
  guard
    let bitmap = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
      samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
      bytesPerRow: 0, bitsPerPixel: 0),
    let graphics = NSGraphicsContext(bitmapImageRep: bitmap)
  else { throw CocoaError(.fileWriteUnknown) }
  NSGraphicsContext.saveGraphicsState()
  defer { NSGraphicsContext.restoreGraphicsState() }
  NSGraphicsContext.current = graphics
  let context = graphics.cgContext
  let scale = CGFloat(pixels) / 1024
  context.scaleBy(x: scale, y: scale)
  let tile = NSBezierPath(
    roundedRect: NSRect(x: 96, y: 100, width: 832, height: 832),
    xRadius: 194, yRadius: 194)
  let top = NSColor(srgbRed: 0.04, green: 0.84, blue: 0.81, alpha: 1)
  let bottom = NSColor(srgbRed: 0.07, green: 0.28, blue: 0.92, alpha: 1)
  guard let gradient = NSGradient(starting: bottom, ending: top) else {
    throw CocoaError(.fileWriteUnknown)
  }
  gradient.draw(in: tile, angle: 62)
  context.setStrokeColor(NSColor.white.cgColor)
  context.setLineCap(.round)
  context.setLineWidth(54)
  for y in [335, 685] {
    context.strokeEllipse(in: CGRect(x: 210, y: y - 93, width: 186, height: 186))
  }
  context.move(to: CGPoint(x: 380, y: 392))
  context.addLine(to: CGPoint(x: 782, y: 718))
  context.move(to: CGPoint(x: 380, y: 626))
  context.addLine(to: CGPoint(x: 782, y: 300))
  context.strokePath()
  context.setFillColor(bottom.cgColor)
  context.fillEllipse(in: CGRect(x: 500, y: 491, width: 36, height: 36))
  guard let data = bitmap.representation(using: .png, properties: [:]) else {
    throw CocoaError(.fileWriteUnknown)
  }
  return data
}

let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
for side in [16, 32, 128, 256, 512] {
  for factor in 1...2 {
    let name = "icon_\(side)x\(side)" + (factor == 2 ? "@2x" : "") + ".png"
    try render(side * factor).write(to: directory.appendingPathComponent(name), options: .atomic)
  }
}
