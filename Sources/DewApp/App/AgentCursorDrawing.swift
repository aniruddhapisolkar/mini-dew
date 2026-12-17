import AppKit
import DewCore

/// What an agent's pointer looks like on a screenshot (`dew screen`; AgentCursorOverlay.swift's `AgentCursorDrawing`, on
/// Core Graphics): the box round its target (6 % fill, 2.5 pt brackets) and the dart on its point, white-edged.
@MainActor
enum AgentCursorDrawing {
  static func draw(_ cursor: AgentPresence.Cursor, color: NSColor, on image: CGImage) -> CGImage? {
    let width = image.width, height = image.height
    guard cursor.viewSize.width > 0, let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    // View points (top left) → image pixels (bottom left).
    let scale = CGFloat(width) / cursor.viewSize.width
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: scale, y: -scale)
    if let box = cursor.target {
      let frame = AgentPointingLayout.box(box), radius = min(8, frame.height / 2, frame.width / 2)
      context.addPath(CGPath(roundedRect: frame, cornerWidth: radius, cornerHeight: radius, transform: nil))
      context.setFillColor(color.withAlphaComponent(0.06).cgColor)
      context.fillPath()
      context.addPath(AgentShapes.brackets(in: frame, radius: radius))
      context.setStrokeColor(color.cgColor)
      context.setLineWidth(2.5)
      context.setLineCap(.round)
      context.setLineJoin(.round)
      context.strokePath()
    }
    if let tip = cursor.point {
      let arrow = AgentShapes.dart(at: tip)
      context.addPath(arrow)
      context.setFillColor(color.cgColor)
      context.fillPath()
      context.addPath(arrow)
      context.setStrokeColor(NSColor.white.cgColor)
      context.setLineWidth(AgentShapes.dartEdge)
      context.setLineJoin(.round)
      context.strokePath()
    }
    return context.makeImage()
  }
}
