import AppKit
import Testing

@testable import ToggleDeck

@MainActor
struct IconGeneratorTests {
  @Test func convertsAllSizesAndReplacesExistingOutput() throws {
    try withDirectory { directory in
      let output = directory.appendingPathComponent("user's icon.icns")
      try Data("old".utf8).write(to: output)
      try IconGenerator.export(to: output)
      #expect(
        try FileManager.default.contentsOfDirectory(atPath: directory.path) == [
          output.lastPathComponent
        ])

      let decoded = directory.appendingPathComponent("decoded.iconset")
      let result = Shell.run(
        "/usr/bin/iconutil -c iconset \(Shell.quote(output.path)) -o \(Shell.quote(decoded.path))")
      try #require(result.ok, "\(result.message)")
      for size in [16, 32, 128, 256, 512] {
        for scale in [1, 2] {
          let file = "icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"
          let rep = try #require(
            NSBitmapImageRep(data: Data(contentsOf: decoded.appendingPathComponent(file))))
          #expect(rep.pixelsWide == size * scale)
          #expect(rep.pixelsHigh == size * scale)
        }
      }
    }
  }

  @Test func imageWriteFailureStopsBeforeConversionAndCleansUp() throws {
    try withDirectory { directory in
      let output = directory.appendingPathComponent("output.icns")
      do {
        try IconGenerator.export(to: output) { iconset in
          let collision = iconset.appendingPathComponent("icon_32x32.png")
          try FileManager.default.createDirectory(at: collision, withIntermediateDirectories: false)
          try IconGenerator.writeImages(to: iconset)
        }
        Issue.record("Export succeeded after a PNG could not be written")
      } catch PNGExport.Failure.write(let path, _) {
        #expect(path.hasSuffix("/icon_32x32.png"))
      }
      #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }
  }

  @Test func invalidIconsetReportsConverterStderrAndPreservesPriorIcon() throws {
    try withDirectory { directory in
      let output = directory.appendingPathComponent("keep.icns")
      try IconGenerator.export(to: output)
      let original = try Data(contentsOf: output)
      do {
        try IconGenerator.export(to: output) { _ in }
        Issue.record("Converting an empty iconset succeeded")
      } catch {
        #expect(error.localizedDescription.contains("iconutil exited with status"))
        #expect(error.localizedDescription.contains("AppIcon.iconset"))
      }
      #expect(try Data(contentsOf: output) == original)
      #expect(
        try FileManager.default.contentsOfDirectory(atPath: directory.path) == [
          output.lastPathComponent
        ])
    }
  }

  private func withDirectory(_ body: (URL) throws -> Void) throws {
    let fm = FileManager.default
    let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: directory) }
    try body(directory)
  }
}
