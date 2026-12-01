import AppKit
import Combine
import SwiftUI

private final class DropdownPanel: NSPanel {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
}

private struct DropdownBackdrop: View {
  static let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(\.colorScheme) private var scheme

  var body: some View {
    if reduceTransparency {
      Self.shape.fill(DeckStyle.panelFallback)
    } else {
      #if compiler(>=6.2)
        if #available(macOS 26.0, *), contrast != .increased {
          // The material is drawn at full strength: any transparency here
          // shows the window behind unblurred, and its text then competes with
          // the labels. Blurred, the desktop still lends its color to the glass.
          PopoverMaterial()
            .overlay {
              Self.shape.fill(DeckStyle.panelFallback.opacity(scheme == .dark ? 0.18 : 0.06))
            }
        } else {
          PopoverMaterial()
        }
      #else
        PopoverMaterial()
      #endif
    }
  }
}

private struct PopoverMaterial: NSViewRepresentable {
  func makeNSView(context: Context) -> NSVisualEffectView {
    let view = NSVisualEffectView()
    view.material = .popover
    view.blendingMode = .behindWindow
    view.state = .active
    return view
  }

  func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
  private var statusItem: NSStatusItem!
  private var panel: DropdownPanel!
  private var settingsWindow: NSWindow?
  private var refreshTimer: Timer?
  /// Dismisses the popover on a click anywhere outside it.
  private var globalMonitor: Any?
  private var localMonitor: Any?
  /// The panel is non-activating, so ToggleDeck usually never becomes active
  /// and `applicationDidResignActive` never fires. Watching other apps
  /// activate catches Command-Tab and other keyboard switches.
  private var activationObserver: NSObjectProtocol?
  private var stateObservation: AnyCancellable?
  private let settingsRouter = SettingsRouter()
  private let dropdownSession = DropdownSession()
  private let tabState = DeckTabState()
  private lazy var appsModel = AppDropdownModel()
  private var tabObservation: AnyCancellable?

  func applicationDidFinishLaunching(_ notification: Notification) {
    NSApp.setActivationPolicy(.accessory)

    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    if let button = statusItem.button {
      button.image = DialGlyph.statusItemImage()
      button.image?.accessibilityDescription = "ToggleDeck"
      button.toolTip = "ToggleDeck · Mac controls and running apps"
      button.action = #selector(statusItemClicked(_:))
      button.target = self
      button.sendAction(on: [.leftMouseDown, .rightMouseUp])
    }

    panel = DropdownPanel(
      contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
      defer: false)
    panel.title = "ToggleDeck"
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.level = .statusBar
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]

    panel.contentView = NSHostingView(
      rootView: DeckRootView(
        tabs: tabState, apps: appsModel,
        switches: { [weak self] topChrome in
          DropdownView(
            onOpenSettings: { self?.openSettings() },
            onQuit: { NSApp.terminate(nil) },
            onOpenCursorSettings: { self?.showSettings(section: .cursor) },
            onOpenSoundSettings: { self?.showSettings(section: .sound) },
            onOpenSceneSettings: { self?.showSettings(section: .scenes) },
            onClose: { self?.closePopover() },
            session: self?.dropdownSession ?? DropdownSession(),
            topChrome: topChrome
          )
        },
        onClose: { [weak self] in self?.closePopover() },
        onSizeChange: { [weak self] size in
          guard let self, self.panel.isVisible else { return }
          self.resizePopover(to: size)
        }
      )
      .background { DropdownBackdrop().allowsHitTesting(false).accessibilityHidden(true) }
      .clipShape(DropdownBackdrop.shape)
    )

    // Sample running apps only while the Apps tab is on screen.
    tabObservation = tabState.$tab.dropFirst().sink { [weak self] tab in
      guard let self, self.panel.isVisible else { return }
      if tab == .apps {
        self.appsModel.start()
      } else {
        self.appsModel.stop()
      }
    }

    stateObservation = ToggleEngine.shared.$states
      .map { $0["keepAwake"]?.isOn == true }.removeDuplicates()
      .sink { [weak self] awake in
        guard let button = self?.statusItem.button else { return }
        button.image = DialGlyph.statusItemImage(keepAwake: awake)
        button.image?.isTemplate = true
        button.toolTip =
          awake ? "ToggleDeck · Keep Awake active" : "ToggleDeck · Mac controls and running apps"
      }
    Task { await ToggleEngine.shared.refreshAll() }
    GlobalShortcutController.shared.start { [weak self] in self?.togglePopover() }
    startRefreshTimer()

    if let i = CommandLine.arguments.firstIndex(of: "--diagnose-popover"),
      i + 1 < CommandLine.arguments.count
    {
      diagnosePopover(writingTo: CommandLine.arguments[i + 1])
    }
  }

  /// Opens the popover the same way a click does, then records where it
  /// actually landed. Checking the geometry beats guessing at it.
  private func diagnosePopover(writingTo path: String) {
    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
      guard let self, self.statusItem.button?.window != nil else { exit(1) }
      // The same path as a click, so the tab's own setup (such as app sampling) runs.
      self.togglePopover()

      DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
        var out = "Popover geometry\n"
        let screen = DropdownLayout.layoutScreen
        let visible = screen?.visibleFrame ?? .zero
        let full = screen?.frame ?? .zero
        out += "screen frame      : \(Self.fmt(full))\n"
        out += "screen visible    : \(Self.fmt(visible))\n"
        out += "max popover height: \(Int(DropdownLayout.maxPopoverHeight()))\n"

        if let view = self.panel.contentView {
          out +=
            "content fitting   : \(Int(view.fittingSize.width)) x \(Int(view.fittingSize.height))\n"
          out += "content bounds    : \(Self.fmt(view.bounds))\n"
        }
        out +=
          "popover contentSize: \(Int(self.panel.frame.width)) x \(Int(self.panel.frame.height))\n"

        if let win = self.panel.contentView?.window {
          let f = win.frame
          out += "popover window    : \(Self.fmt(f))\n"
          out += "window top edge   : \(Int(f.maxY))  (screen top \(Int(full.maxY)))\n"
          out +=
            "OFF SCREEN TOP    : \(f.maxY > full.maxY ? "YES, by \(Int(f.maxY - full.maxY))pt" : "no")\n"
          out +=
            "OFF SCREEN BOTTOM : \(f.minY < visible.minY ? "YES, by \(Int(visible.minY - f.minY))pt" : "no")\n"
        }
        if let b = self.statusItem.button, let w = b.window {
          out +=
            "status item frame : \(Self.fmt(w.convertToScreen(b.convert(b.bounds, to: nil))))\n"
        }

        try? out.write(toFile: path, atomically: true, encoding: .utf8)
        exit(0)
      }
    }
  }

  private static func fmt(_ r: NSRect) -> String {
    "x\(Int(r.minX)) y\(Int(r.minY)) w\(Int(r.width)) h\(Int(r.height))"
  }

  func applicationWillTerminate(_ notification: Notification) {
    refreshTimer?.invalidate()
    removeClickMonitors()
    stateObservation?.cancel()
    tabObservation?.cancel()
    GlobalShortcutController.shared.shutdown()
    ToggleEngine.shared.flushRestarts()
    Bridges.shared.shutdown()
  }

  // MARK: Status item

  @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
    // Control-click is the other canonical secondary click, and it arrives
    // as a left mouse event carrying the modifier rather than as .rightMouseUp.
    // Only a real mouse event counts: VoiceOver or keyboard activation can run
    // the action with a stale or modifier-carrying `currentEvent` (VoiceOver
    // holds Control-Option), and that must still open the dropdown.
    let isSecondary = Self.isSecondaryClick(NSApp.currentEvent)
    if isSecondary {
      showContextMenu()
    } else {
      togglePopover()
    }
  }

  static func isSecondaryClick(_ event: NSEvent?) -> Bool {
    guard let event else { return false }
    switch event.type {
    case .rightMouseDown, .rightMouseUp: return true
    case .leftMouseDown, .leftMouseUp: return event.modifierFlags.contains(.control)
    default: return false
    }
  }

  private func showContextMenu() {
    // The status button owns its events, so close the dropdown before opening its context menu.
    closePopover()

    let menu = NSMenu()
    menu.addItem(withTitle: "Customize Menu…", action: #selector(openSettings), keyEquivalent: ",")
      .target = self
    menu.addItem(withTitle: "Refresh", action: #selector(refreshNow), keyEquivalent: "r")
      .target = self
    menu.addItem(.separator())
    menu.addItem(
      withTitle: "Quit ToggleDeck", action: #selector(NSApplication.terminate(_:)),
      keyEquivalent: "q")

    statusItem.menu = menu
    statusItem.button?.performClick(nil)
    statusItem.menu = nil  // restore left-click popover behaviour
  }

  private func togglePopover() {
    if panel.isVisible {
      closePopover()
    } else {
      Task { await ToggleEngine.shared.refreshAll() }
      Task { await CursorColorController.shared.refresh(clearError: false) }
      Task { await PointerController.shared.refresh(clearError: false) }
      Task { await AudioController.shared.refresh(clearError: false) }
      dropdownSession.willOpen()
      showPopover()
    }
  }

  private func showPopover() {
    guard let screen = statusItem.button?.window?.screen, let view = panel.contentView else {
      return
    }
    if tabState.tab == .apps { appsModel.start() }
    DropdownLayout.anchorScreen = screen
    view.layoutSubtreeIfNeeded()
    resizePopover(to: view.fittingSize)
    panel.makeKeyAndOrderFront(nil)
    installClickMonitors()
  }

  /// Keep the top edge under the status item when filtering changes the panel size.
  private func resizePopover(to size: CGSize) {
    guard size.width > 0, size.height > 0, let button = statusItem.button,
      let window = button.window, let screen = window.screen
    else { return }
    let anchor = window.convertToScreen(button.convert(button.bounds, to: nil))
    let bounds = screen.visibleFrame.insetBy(dx: 4, dy: 4)
    let width = ceil(size.width)
    let height = min(ceil(size.height), bounds.height)
    let x = max(bounds.minX, min(anchor.midX - width / 2, bounds.maxX - width))
    let y = max(bounds.minY, min(anchor.minY, bounds.maxY) - height)
    let frame = NSRect(x: x, y: y, width: width, height: height)
    if panel.frame != frame { panel.setFrame(frame, display: true) }
  }

  private func installClickMonitors() {
    removeClickMonitors()
    // Settings belongs to this process, so the global monitor cannot see its clicks.
    localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
      [weak self] event in
      MainActor.assumeIsolated {
        if let self, let settings = self.settingsWindow, event.window === settings {
          self.closePopover()
        }
      }
      return event
    }
    globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
      [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        if let button = self.statusItem.button, let window = button.window {
          let frame = window.convertToScreen(button.convert(button.bounds, to: nil))
          if frame.contains(NSEvent.mouseLocation) { return }
        }
        self.closePopover()
      }
    }
    // Activation can settle a moment after the panel opens; ignore that
    // window so opening never immediately closes the panel.
    let openedAt = ContinuousClock.now
    activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
    ) { [weak self] note in
      let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
      let pid = app?.processIdentifier
      MainActor.assumeIsolated {
        // ToggleDeck activating itself (Settings, an auth prompt) is not a switch away.
        guard let self, pid != ProcessInfo.processInfo.processIdentifier,
          ContinuousClock.now - openedAt > .milliseconds(500)
        else { return }
        self.closePopover()
      }
    }
  }

  private func removeClickMonitors() {
    if let m = globalMonitor { NSEvent.removeMonitor(m) }
    globalMonitor = nil
    if let m = localMonitor { NSEvent.removeMonitor(m) }
    localMonitor = nil
    if let o = activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(o) }
    activationObserver = nil
  }

  private func closePopover() {
    appsModel.stop()
    panel.orderOut(nil)
    removeClickMonitors()
  }

  func applicationDidResignActive(_ notification: Notification) {
    if panel.isVisible { closePopover() }
  }

  @objc private func refreshNow() {
    Task {
      await CursorColorController.shared.refresh()
      await PointerController.shared.refresh()
      await AudioController.shared.refresh()
      await ToggleEngine.shared.refreshAll(clearError: true)
    }
  }

  // MARK: Settings window

  @objc func openSettings() {
    showSettings(section: .dropdown)
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool
  {
    openSettings()
    return true
  }

  /// Every entry point names its pane. Re-showing the window as it was left
  /// opened Customize on whatever pane was last open, such as Cursor.
  private func showSettings(section: SettingsSection) {
    closePopover()
    AppSettings.shared.refreshLaunchAtLogin()
    settingsRouter.request(section)

    if let window = settingsWindow {
      NSApp.activate(ignoringOtherApps: true)
      window.makeKeyAndOrderFront(nil)
      return
    }

    let window = SettingsWindow.make(title: "ToggleDeck Settings")
    window.contentViewController = NSHostingController(
      rootView: SettingsView(router: settingsRouter))
    window.center()
    window.setFrameAutosaveName("ToggleDeckSettings")
    settingsWindow = window

    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
  }

  // MARK: Background refresh

  /// System settings change outside ToggleDeck, so a visible window re-reads
  /// on a slow timer. Nothing polls while everything is closed.
  private func startRefreshTimer() {
    refreshTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self, AppSettings.shared.autoRefresh else { return }
        let windowVisible = self.settingsWindow?.isVisible ?? false
        guard self.panel.isVisible || windowVisible else { return }
        await CursorColorController.shared.refresh(clearError: false)
        await PointerController.shared.refresh(clearError: false)
        await AudioController.shared.refresh(clearError: false)
        await ToggleEngine.shared.refreshAll()
      }
    }
  }
}
