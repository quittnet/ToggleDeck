import AppKit
import Testing

@testable import ToggleDeck

@MainActor
struct PreviewExportTests {
  @Test func writesDecodablePNGAndReportsFailedDestination() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let image = try #require(
      NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 3, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
      ))

    let destination = directory.appendingPathComponent("preview.png")
    try PNGExport.write(image, to: destination.path)
    let decoded = try #require(NSBitmapImageRep(data: Data(contentsOf: destination)))
    #expect(decoded.pixelsWide == 2)
    #expect(decoded.pixelsHigh == 3)

    for invalid in [nil, Data()] as [Data?] {
      do {
        try PNGExport.write(invalid, to: destination.path)
        Issue.record("An empty render must fail")
      } catch PNGExport.Failure.capture(let path, _) {
        #expect(path == destination.path)
      }
    }
    #expect(NSBitmapImageRep(data: try Data(contentsOf: destination))?.pixelsWide == 2)

    let missing = directory.appendingPathComponent("missing/preview.png")
    do {
      try PNGExport.write(image, to: missing.path)
      Issue.record("Writing to a missing directory must fail")
    } catch PNGExport.Failure.write(let path, _) {
      #expect(path == missing.path)
    }
    #expect(!FileManager.default.fileExists(atPath: missing.path))
  }
}
