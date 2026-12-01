import AppKit
import ScreenCaptureKit
import SwiftUI

enum PNGExport {
  enum Failure: LocalizedError {
    case capture(String, Error? = nil)
    case write(String, Error)

    var errorDescription: String? {
      switch self {
      case .capture(let path, let cause):
        return "Could not render \(path)" + (cause.map { ": \($0.localizedDescription)" } ?? ".")
      case .write(let path, let cause):
        return "Could not write \(path): \(cause.localizedDescription)"
      }
    }
  }

  static func write(_ image: NSBitmapImageRep, to path: String) throws {
    try write(image.representation(using: .png, properties: [:]), to: path)
  }

  static func write(_ png: Data?, to path: String) throws {
    guard let png, !png.isEmpty else { throw Failure.capture(path) }
    do {
      try png.write(to: URL(fileURLWithPath: path), options: .atomic)
    } catch {
      throw Failure.write(path, error)
    }
  }

  @MainActor
  static func exitStatus(_ render: () async throws -> Void) async -> Int32 {
    do {
      try await render()
      return 0
    } catch {
      FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
      return 1
    }
  }
}

/// Renders the dropdown and the settings window into PNGs without needing a
/// click, a menu bar, or Screen Recording permission. Used to check layout
/// after a UI change: `ToggleDeck --render /tmp/deck`.
@MainActor
enum RenderTest {
  @MainActor
  private final class SampleApp: NSObject, ManagedApplication {
    let processIdentifier: pid_t
    let localizedName: String?
    let icon: NSImage?
    let bundleURL: URL? = nil
    let isTerminated = false

    init(pid: pid_t, name: String, symbol: String) {
      processIdentifier = pid
      localizedName = name
      icon = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    }

    func activate(options: NSApplication.ActivationOptions) -> Bool { false }
    func terminate() -> Bool { false }
    func forceTerminate() -> Bool { false }
  }

  static func run(prefix: String) async throws {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.appearance = NSAppearance(named: .aqua)

    let settingsModel = AppSettings.preview()
    let engine = ToggleEngine.preview()
    let cursor = CursorColorController.preview()
    let pointer = PointerController.preview()
    let audio = AudioController.preview()
    let shortcut = GlobalShortcutController.preview()
    var working = DeckScene(name: "Deep Work")
    working.targets = [
      SceneTarget(id: "darkMode", on: false), SceneTarget(id: "nightShift", on: true),
      SceneTarget(id: "wifi", on: true),
    ]
    let scenes = SceneStore.preview([.presenting, working])

    // Real windows, parked offscreen, so SwiftUI's .task and .searchable
    // behave as they do in the shipping app.
    // The dropdown sizes itself, so its window follows the fitting size
    // rather than a hardcoded frame.
    func dropdownWindow(_ specs: [ToggleSpec], dark: Bool = false) -> NSWindow {
      makeSelfSizingWindow(
        NSHostingView(
          rootView: DropdownView(
            engine: engine, settings: settingsModel, cursor: cursor, pointer: pointer,
            audio: audio, scenes: scenes, onOpenSettings: {}, onQuit: {}, previewSpecs: specs,
            offscreen: true
          )
          .environment(\.colorScheme, dark ? .dark : .light)), dark: dark)
    }
    func pane(_ section: SettingsSection, dark: Bool = false) -> NSWindow {
      // The shipping window, so the capture shows its title bar inset.
      makeWindow(
        size: SettingsWindow.defaultSize,
        view: NSHostingView(
          rootView: SettingsView(
            initialSection: section, engine: engine, settings: settingsModel, cursor: cursor,
            pointer: pointer, audio: audio, shortcut: shortcut, scenes: scenes
          ).environment(\.colorScheme, dark ? .dark : .light)), dark: dark,
        window: SettingsWindow.make(title: "ToggleDeck Settings"))
    }

    let pinned = Catalog.defaultPinned.compactMap { Catalog.byID[$0] }
    let sampleApps = [
      SampleApp(pid: 101, name: "Sample Browser", symbol: "globe"),
      SampleApp(pid: 102, name: "Sample Editor", symbol: "pencil"),
      SampleApp(pid: 103, name: "Sample Notes", symbol: "note.text"),
    ]
    let apps = AppDropdownModel(runningApplications: { sampleApps })
    func combinedWindow(_ tab: DeckTab, dark: Bool = false) -> NSWindow {
      let tabs = DeckTabState(store: nil)
      tabs.tab = tab
      return makeSelfSizingWindow(
        NSHostingView(
          rootView: DeckRootView(
            tabs: tabs, apps: apps,
            switches: { topChrome in
              DropdownView(
                engine: engine, settings: settingsModel, cursor: cursor, pointer: pointer,
                audio: audio, scenes: scenes, onOpenSettings: {}, onQuit: {},
                previewSpecs: pinned, offscreen: true, topChrome: topChrome)
            },
            onClose: {}
          )
          .background(DeckStyle.panelFallback)
          .environment(\.colorScheme, dark ? .dark : .light)), dark: dark)
    }
    let dropdowns = [
      ("dropdown", dropdownWindow(pinned)),
      ("dropdown-dark", dropdownWindow(pinned, dark: true)),
      ("tabs-switches", combinedWindow(.switches)),
      ("tabs-apps", combinedWindow(.apps)),
      ("tabs-apps-dark", combinedWindow(.apps, dark: true)),
    ]
    let fixed = [
      // Same view fed the whole catalog, to exercise the column wrap.
      ("dropdown-wide", dropdownWindow(Catalog.all)),
      ("settings", pane(.dropdown)),
      ("all", pane(.all)),
      ("general", pane(.general)),
      ("scenes", pane(.scenes)),
      ("scenes-dark", pane(.scenes, dark: true)),
      ("cursor", pane(.cursor)),
      ("sound", pane(.sound)),
      ("category", pane(.category(.display))),
      ("settings-dark", pane(.dropdown, dark: true)),
      ("cursor-dark", pane(.cursor, dark: true)),
      // A popover cannot be captured from its parent window, so its content
      // is hosted on its own at the width the popover gives it.
      (
        "cursor-popover",
        makeSelfSizingWindow(
          NSHostingView(
            rootView: CursorColorPicker(cursor: cursor, pointer: pointer)
              .environment(\.colorScheme, .light)))
      ),
      (
        "sound-popover",
        makeSelfSizingWindow(
          NSHostingView(
            rootView: AudioControls(audio: audio, onOpenSettings: {})
              .environment(\.colorScheme, .light)))
      ),
    ]

    // Let the first refresh land so fittingSize is meaningful, then settle
    // the content at its final size. The resize happens before the long
    // settle, not after: SwiftUI re-renders text into a resized offscreen
    // backing store lazily, and capturing right after a resize yields a
    // frame with the switches drawn but the labels missing.
    settle(seconds: 3)
    // Only the pinned dropdowns are re-sized. Resizing the full-width
    // window is what drops its text from the capture, and its initial
    // fitting size is already correct, so it is left alone.
    for (_, window) in dropdowns {
      guard let view = window.contentView else { continue }
      view.layoutSubtreeIfNeeded()
      let fit = view.fittingSize
      if fit.height > 1, fit.width > 1, abs(fit.height - view.bounds.height) > 2 {
        window.setContentSize(fit)
        view.needsDisplay = true
      }
    }
    settle(seconds: 3)

    let all = dropdowns + fixed
    for (name, window) in all {
      let path = "\(prefix)-\(name).png"
      if #available(macOS 26.0, *), window.styleMask.contains(.fullSizeContentView) {
        try await captureSettingsWindow(window, to: path)
      } else {
        try capture(window, to: path)
      }
    }
    try PNGExport.write(IconGenerator.png(size: 1024), to: "\(prefix)-icon.png")
    try PNGExport.write(marks(), to: "\(prefix)-marks.png")
    print("wrote \(all.count + 2) PNGs under \(prefix)-")
  }

  /// The menu bar glyph on light and dark bars at 1x, 2x and 4x, plain and
  /// with the Keep Awake badge, next to the app icon at Dock and Finder sizes.
  private static func marks() -> Data? {
    let width = 720
    let height = 160
    guard
      let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: width * 2, pixelsHigh: height * 2,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
      let context = NSGraphicsContext(bitmapImageRep: rep)
    else { return nil }
    rep.size = NSSize(width: width, height: height)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    defer { NSGraphicsContext.restoreGraphicsState() }
    for (row, dark) in [false, true].enumerated() {
      let bar = NSRect(x: 0, y: CGFloat(height) - CGFloat(row + 1) * 80, width: 440, height: 80)
      (dark ? NSColor(white: 0.13, alpha: 1) : NSColor(white: 0.93, alpha: 1)).setFill()
      bar.fill()
      var x: CGFloat = 16
      for zoom: CGFloat in [1, 2, 4] {
        for awake in [false, true] {
          let glyph = DialGlyph.statusItemImage(keepAwake: awake)
          let tinted = NSImage(size: glyph.size, flipped: false) { rect in
            glyph.draw(in: rect)
            (dark ? NSColor.white : NSColor.black).set()
            rect.fill(using: .sourceAtop)
            return true
          }
          let size = 16 * zoom
          tinted.draw(in: NSRect(x: x, y: bar.midY - size / 2, width: size, height: size))
          x += size + 12
        }
      }
    }
    var x: CGFloat = 460
    for px in [32, 64, 128] {
      guard let data = IconGenerator.png(size: px * 2), let icon = NSImage(data: data)
      else { return nil }
      let size = CGFloat(px)
      icon.draw(in: NSRect(x: x, y: (CGFloat(height) - size) / 2, width: size, height: size))
      x += size + 8
    }
    return rep.representation(using: .png, properties: [:])
  }

  private static func settle(seconds: TimeInterval) {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
      RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }
  }

  /// Mirrors how NSPopover sizes its content view controller. The window is
  /// resized again after layout settles; this is only a starting frame.
  private static func makeSelfSizingWindow(_ view: NSView, dark: Bool = false) -> NSWindow {
    let fitting = view.fittingSize
    let size = NSSize(width: max(fitting.width, 200), height: max(fitting.height, 120))
    return makeWindow(size: size, view: view, dark: dark)
  }

  private static func makeWindow(
    size: NSSize, view: NSView, dark: Bool = false, window: NSWindow? = nil
  ) -> NSWindow {
    let window =
      window
      ?? NSWindow(
        contentRect: NSRect(origin: .zero, size: size),
        styleMask: [.titled, .resizable],
        backing: .buffered, defer: false)
    // Pin the appearance: an offscreen window inherits no effective
    // appearance, which resolves selection materials to flat black.
    let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    window.appearance = appearance
    window.contentView = view
    view.appearance = appearance
    window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
    window.makeKeyAndOrderFront(nil)
    window.displayIfNeeded()
    return window
  }

  /// The native Settings sidebar uses compositor-backed glass on macOS 26+.
  /// AppKit's view cache omits its contents. A single-window capture includes
  /// those layers and the title bar without requesting access to other apps.
  @available(macOS 26.0, *)
  private static func captureSettingsWindow(_ window: NSWindow, to path: String) async throws {
    let image: CGImage
    do {
      let content = try await SCShareableContent.currentProcess
      guard
        let ownWindow = content.windows.first(where: {
          $0.windowID == CGWindowID(window.windowNumber)
            && $0.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier
        })
      else { throw PNGExport.Failure.capture(path) }
      let configuration = SCStreamConfiguration()
      configuration.showsCursor = false
      configuration.ignoreShadowsSingleWindow = true
      configuration.width = Int(window.frame.width)
      configuration.height = Int(window.frame.height)
      image = try await SCScreenshotManager.captureImage(
        contentFilter: SCContentFilter(desktopIndependentWindow: ownWindow),
        configuration: configuration)
    } catch let failure as PNGExport.Failure {
      throw failure
    } catch {
      throw PNGExport.Failure.capture(path, error)
    }
    try PNGExport.write(NSBitmapImageRep(cgImage: image), to: path)
  }

  /// Known limit: on a window as wide as the all-196 case (~1800pt), text
  /// drops out of the capture and only the AppKit switches survive — SwiftUI
  /// renders labels into CALayers that `cacheDisplay` does not traverse at
  /// that size. The frame is still usable for checking column structure and
  /// row placement, which is what the wide render is for. `dataWithPDF` was
  /// tried as an alternative and is worse: it loses everything but the search
  /// placeholder.
  private static func capture(_ window: NSWindow, to path: String) throws {
    guard let content = window.contentView else { throw PNGExport.Failure.capture(path) }
    content.layoutSubtreeIfNeeded()
    // display(), not displayIfNeeded(): a resize drops the backing store,
    // and a conditional redraw then captures empty text layers.
    content.display()
    guard let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else {
      throw PNGExport.Failure.capture(path)
    }
    content.cacheDisplay(in: content.bounds, to: rep)
    try PNGExport.write(rep, to: path)
  }
}
