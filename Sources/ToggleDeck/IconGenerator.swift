import AppKit

/// Draws the app icon at every macOS icon size.
/// Invoked by install.sh: `ToggleDeck --make-icon <path>.icns`.
@MainActor
enum IconGenerator {

  /// Big Sur onward: the rounded square occupies 824 of the 1024pt canvas
  /// with a 185.4pt corner radius. Everything here is expressed as a fraction
  /// of the canvas so each iconset size comes out identical.
  private enum Tile {
    static let inset: CGFloat = 100.0 / 1024.0
    static let corner: CGFloat = 185.4 / 1024.0
  }

  static func run(output: String) -> Int32 {
    do {
      try export(to: URL(fileURLWithPath: output))
      print("wrote \(output)")
      return 0
    } catch {
      FileHandle.standardError.write(
        Data("Could not export \(output): \(error.localizedDescription)\n".utf8))
      return 1
    }
  }

  static func export(
    to output: URL, writeImages: @MainActor (URL) throws -> Void = writeImages(to:)
  ) throws {
    let fm = FileManager.default
    // Keep the converted file on the destination volume for atomic publication.
    let staging = output.deletingLastPathComponent()
      .appendingPathComponent(".ToggleDeckIcon-\(UUID().uuidString)")
    guard mkdir(staging.path, 0o700) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    defer {
      do {
        try fm.removeItem(at: staging)
      } catch {
        FileHandle.standardError.write(
          Data("Could not remove \(staging.path): \(error.localizedDescription)\n".utf8))
      }
    }

    let iconset = staging.appendingPathComponent("AppIcon.iconset")
    try fm.createDirectory(at: iconset, withIntermediateDirectories: false)
    try writeImages(iconset)

    let converted = staging.appendingPathComponent("AppIcon.icns")
    let result = Shell.run(
      "/usr/bin/iconutil -c icns \(Shell.quote(iconset.path)) -o \(Shell.quote(converted.path))",
      timeout: 60)
    guard result.ok else {
      throw ConversionError(result: result)
    }
    guard rename(converted.path, output.path) == 0 else {
      throw POSIXError(.init(rawValue: errno) ?? .EIO)
    }
  }

  private struct ConversionError: LocalizedError {
    let result: ShellResult

    var errorDescription: String? {
      let detail = result.err.isEmpty ? result.out : result.err
      return "iconutil exited with status \(result.status)" + (detail.isEmpty ? "." : ": \(detail)")
    }
  }

  static func writeImages(to iconset: URL) throws {
    let sizes: [(px: Int, name: String)] = [
      (16, "icon_16x16"), (32, "icon_16x16@2x"),
      (32, "icon_32x32"), (64, "icon_32x32@2x"),
      (128, "icon_128x128"), (256, "icon_128x128@2x"),
      (256, "icon_256x256"), (512, "icon_256x256@2x"),
      (512, "icon_512x512"), (1024, "icon_512x512@2x"),
    ]

    for (px, name) in sizes {
      try PNGExport.write(png(size: px), to: iconset.appendingPathComponent("\(name).png").path)
    }
  }

  static func png(size: Int) -> Data? {
    let s = CGFloat(size)
    guard
      let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
    else { return nil }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    defer { NSGraphicsContext.restoreGraphicsState() }

    let canvas = NSRect(x: 0, y: 0, width: s, height: s)
    NSColor.clear.setFill()
    canvas.fill()

    let tile = canvas.insetBy(dx: s * Tile.inset, dy: s * Tile.inset)
    let corner = s * Tile.corner
    let tilePath = NSBezierPath(roundedRect: tile, xRadius: corner, yRadius: corner)
    NSGraphicsContext.saveGraphicsState()
    tilePath.addClip()
    DialGlyph.drawIcon(in: tile)
    NSGraphicsContext.restoreGraphicsState()

    // Hairline rim so the tile keeps an edge on a dark background.
    NSColor(white: 1, alpha: 0.10).setStroke()
    let rim = NSBezierPath(
      roundedRect: tile.insetBy(dx: 0.5, dy: 0.5), xRadius: corner, yRadius: corner)
    rim.lineWidth = max(1, s / 512)
    rim.stroke()

    return rep.representation(using: .png, properties: [:])
  }
}
