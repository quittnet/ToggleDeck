import AppKit
import SwiftUI

/// Renders the dropdown and the settings window into PNGs without needing a
/// click, a menu bar, or Screen Recording permission. Used to check layout
/// after a UI change: `ToggleDeck --render /tmp/deck`.
@MainActor
enum RenderTest {

  static func run(prefix: String) {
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
    // The full panel with its tab bar. The Apps tab lists this Mac's real
    // running apps; reading them changes nothing.
    let apps = AppDropdownModel()
    func combinedWindow(_ tab: DeckTab, dark: Bool = false) -> NSWindow {
      let tabs = DeckTabState(store: UserDefaults(suiteName: "com.user.toggledeck.render")!)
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
    for (name, window) in all { capture(window, to: "\(prefix)-\(name).png") }
    try? IconGenerator.png(size: 1024)?.write(to: URL(fileURLWithPath: "\(prefix)-icon.png"))
    try? marks().write(to: URL(fileURLWithPath: "\(prefix)-marks.png"))
    print("wrote \(all.count + 2) PNGs under \(prefix)-")
  }

  /// The menu bar glyph on light and dark bars at 1x, 2x and 4x, plain and
  /// with the Keep Awake badge, next to the app icon at Dock and Finder sizes.
  private static func marks() -> Data {
    let width = 720
    let height = 160
    let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: width * 2, pixelsHigh: height * 2,
      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: width, height: height)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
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
      if let data = IconGenerator.png(size: px * 2), let icon = NSImage(data: data) {
        let size = CGFloat(px)
        icon.draw(in: NSRect(x: x, y: (CGFloat(height) - size) / 2, width: size, height: size))
        x += size + 8
      }
    }
    return rep.representation(using: .png, properties: [:]) ?? Data()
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

  /// Known limit: on a window as wide as the all-196 case (~1800pt), text
  /// drops out of the capture and only the AppKit switches survive — SwiftUI
  /// renders labels into CALayers that `cacheDisplay` does not traverse at
  /// that size. The frame is still usable for checking column structure and
  /// row placement, which is what the wide render is for. `dataWithPDF` was
  /// tried as an alternative and is worse: it loses everything but the search
  /// placeholder. Windows up to the settings panes' size capture in full.
  private static func capture(_ window: NSWindow, to path: String) {
    guard let content = window.contentView else { return }
    content.layoutSubtreeIfNeeded()
    // display(), not displayIfNeeded(): a resize drops the backing store,
    // and a conditional redraw then captures empty text layers.
    content.display()
    guard let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return }
    content.cacheDisplay(in: content.bounds, to: rep)
    guard let png = rep.representation(using: .png, properties: [:]) else { return }
    try? png.write(to: URL(fileURLWithPath: path))
  }
}
