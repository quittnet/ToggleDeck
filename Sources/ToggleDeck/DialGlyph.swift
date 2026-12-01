import AppKit

/// The app's mark: a gauge dial. A round knob with a pointer sits inside a
/// 270° arc, lit from its start up to the pointer.
///
/// Drawn rather than shipped as an asset so the menu bar template and the app
/// icon share one geometry at any size.
@MainActor
enum DialGlyph {

  /// Proportions of the glyph's square bounding box, so one routine serves a
  /// 16pt menu bar item and a 1024pt icon.
  private enum P {
    static let arcRadius: CGFloat = 0.43  // arc centerline, of width
    static let arcWidth: CGFloat = 0.11  // of width
    static let knobRadius: CGFloat = 0.27  // of width
    static let pointerWidth: CGFloat = 0.075  // of width
    /// The arc runs clockwise from lower left to lower right, open at the bottom.
    static let arcStart: CGFloat = 225
    static let arcEnd: CGFloat = -45
    /// Where the pointer rests: two thirds of the way along the arc.
    static let pointer: CGFloat = 45
  }

  /// Menu bar version: a template image, so macOS tints it for the light or
  /// dark menu bar and for the highlighted state.
  static func statusItemImage(keepAwake: Bool = false) -> NSImage {
    let size = NSSize(width: 16, height: 16)
    let image = NSImage(size: size, flipped: false) { _ in
      let rect = NSRect(origin: .zero, size: size)
      drawTemplate(in: rect)
      if keepAwake { drawAwakeBadge(in: rect) }
      return true
    }
    image.isTemplate = true
    image.accessibilityDescription =
      keepAwake ? "ToggleDeck: Keep Awake active" : "ToggleDeck"
    return image
  }

  /// One-color glyph. The unlit part of the arc is drawn at partial alpha,
  /// which template images keep, and the pointer is knocked out of the knob.
  static func drawTemplate(in rect: NSRect) {
    let g = Geometry(rect)
    NSColor.black.withAlphaComponent(0.38).setStroke()
    g.arc(from: P.pointer, to: P.arcEnd).stroke()
    NSColor.black.setStroke()
    g.arc(from: P.arcStart, to: P.pointer).stroke()
    NSColor.black.setFill()
    let knob = g.knob()
    knob.append(g.pointerPath())
    knob.windingRule = .evenOdd
    knob.fill()
  }

  /// The full-color app icon artwork, drawn into the rounded tile.
  static func drawIcon(in tile: NSRect) {
    // Deep indigo, lit from the top like other macOS icons.
    NSGradient(colors: [
      NSColor(srgbRed: 0.255, green: 0.200, blue: 0.620, alpha: 1),
      NSColor(srgbRed: 0.090, green: 0.075, blue: 0.250, alpha: 1),
    ])?.draw(in: tile, angle: -90)

    let size = tile.width * 0.64
    let rect = NSRect(
      x: tile.midX - size / 2, y: tile.midY - size / 2 - tile.height * 0.01,
      width: size, height: size)
    let g = Geometry(rect)

    // Unlit track.
    NSColor(white: 1, alpha: 0.16).setStroke()
    g.arc(from: P.pointer, to: P.arcEnd).stroke()

    // Lit arc: amber to orange, clipped to the stroke so the gradient follows it.
    NSGraphicsContext.saveGraphicsState()
    let lit = g.arc(from: P.arcStart, to: P.pointer)
    if let cg = NSGraphicsContext.current?.cgContext {
      cg.addPath(lit.cgPath)
      cg.setLineWidth(lit.lineWidth)
      cg.setLineCap(.round)
      cg.replacePathWithStrokedPath()
      cg.clip()
      NSGradient(colors: [
        NSColor(srgbRed: 1.000, green: 0.780, blue: 0.250, alpha: 1),
        NSColor(srgbRed: 1.000, green: 0.420, blue: 0.220, alpha: 1),
      ])?.draw(in: rect, angle: 0)
    }
    NSGraphicsContext.restoreGraphicsState()

    // Knob: a raised cream disc with a soft drop shadow and a top sheen.
    let knob = g.knob()
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor(white: 0, alpha: 0.45)
    shadow.shadowBlurRadius = size * 0.06
    shadow.shadowOffset = NSSize(width: 0, height: -size * 0.025)
    shadow.set()
    NSColor(srgbRed: 0.965, green: 0.945, blue: 0.910, alpha: 1).setFill()
    knob.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGraphicsContext.saveGraphicsState()
    knob.addClip()
    NSGradient(colors: [
      NSColor(white: 1, alpha: 0.55), NSColor(white: 1, alpha: 0),
    ])?.draw(in: knob.bounds, angle: -90)
    NSGraphicsContext.restoreGraphicsState()

    // Pointer, in the tile's indigo.
    NSColor(srgbRed: 0.180, green: 0.140, blue: 0.460, alpha: 1).setFill()
    g.pointerPath().fill()
  }

  /// A cup in the lower right, with a clear margin so it reads against the arc.
  private static func drawAwakeBadge(in rect: NSRect) {
    let badge = NSRect(x: rect.maxX - 7.5, y: rect.minY, width: 7.5, height: 7)
    NSGraphicsContext.current?.compositingOperation = .clear
    NSBezierPath(ovalIn: badge.insetBy(dx: -1, dy: -1)).fill()
    NSGraphicsContext.current?.compositingOperation = .sourceOver
    let config = NSImage.SymbolConfiguration(pointSize: 6, weight: .bold).applying(
      NSImage.SymbolConfiguration(paletteColors: [.black]))
    guard
      let cup = NSImage(systemSymbolName: "cup.and.saucer.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(config)
    else { return }
    cup.draw(in: badge, from: .zero, operation: .sourceOver, fraction: 1)
  }

  private struct Geometry {
    let center: NSPoint
    let width: CGFloat

    init(_ rect: NSRect) {
      center = NSPoint(x: rect.midX, y: rect.midY)
      width = min(rect.width, rect.height)
    }

    func arc(from start: CGFloat, to end: CGFloat) -> NSBezierPath {
      let path = NSBezierPath()
      path.appendArc(
        withCenter: center, radius: width * P.arcRadius, startAngle: start, endAngle: end,
        clockwise: true)
      path.lineWidth = width * P.arcWidth
      path.lineCapStyle = .round
      return path
    }

    func knob() -> NSBezierPath {
      let r = width * P.knobRadius
      return NSBezierPath(
        ovalIn: NSRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
    }

    /// A rounded bar from near the knob's center out toward its rim.
    func pointerPath() -> NSBezierPath {
      let r = width * P.knobRadius
      let w = max(width * P.pointerWidth, 1.2)
      let bar = NSRect(x: r * 0.18, y: -w / 2, width: r * 0.62, height: w)
      let path = NSBezierPath(roundedRect: bar, xRadius: w / 2, yRadius: w / 2)
      var t = AffineTransform(translationByX: center.x, byY: center.y)
      t.rotate(byDegrees: P.pointer)
      path.transform(using: t)
      return path
    }
  }
}
