import Testing

@testable import ToggleDeck

struct DesktopIconsTests {
  private enum Preference: CaseIterable {
    case on, off, missing

    var result: ShellResult {
      switch self {
      case .on: ShellResult(status: 0, out: "1")
      case .off: ShellResult(status: 0, out: "0")
      case .missing: ShellResult(status: 1, out: "", err: "The domain/default pair does not exist")
      }
    }
  }

  private static func read(
    _ spec: ToggleSpec, desktop: ShellResult, hidden: ShellResult, verifying: Bool = false
  ) -> ToggleState {
    ToggleEngine.read(spec, verifyingWrite: verifying) { command in
      switch command {
      case "/usr/bin/defaults read com.apple.finder CreateDesktop": return desktop
      case "/usr/bin/defaults read com.apple.WindowManager StandardHideDesktopIcons": return hidden
      default:
        Issue.record("Unexpected read: \(command)")
        return ShellResult(status: -1, out: "")
      }
    }
  }

  @Test(arguments: Preference.allCases, Preference.allCases)
  private func visibilityAndWriteVerification(desktop: Preference, hidden: Preference) throws {
    let spec = try #require(Catalog.byID["showDesktopIcons"])
    let fresh = Self.read(spec, desktop: desktop.result, hidden: hidden.result)
    #expect(fresh.supported && !fresh.stale)
    #expect(fresh.isOn == (desktop != .off && hidden != .on))

    let verified = Self.read(spec, desktop: desktop.result, hidden: hidden.result, verifying: true)
    for requested in [false, true] {
      let confirms =
        ToggleEngine.verificationError(spec, requested: requested, actual: verified) == nil
      #expect(confirms == (desktop == .on && hidden == (requested ? .off : .on)))
    }
  }

  @Test
  func invalidOrDeniedPreferenceMakesTheControlUnavailable() throws {
    let spec = try #require(Catalog.byID["showDesktopIcons"])
    let invalid = ShellResult(status: 0, out: "unexpected")
    let denied = ShellResult(status: 1, out: "", err: "Operation not permitted")
    for failure in [invalid, denied] {
      for (desktop, hidden) in [(failure, Preference.off.result), (Preference.on.result, failure)] {
        #expect(!Self.read(spec, desktop: desktop, hidden: hidden).supported)
        let verified = Self.read(spec, desktop: desktop, hidden: hidden, verifying: true)
        for request in [false, true] {
          #expect(ToggleEngine.verificationError(spec, requested: request, actual: verified) != nil)
        }
      }
    }
  }

  @Test
  func offWriteFailsVerificationIfFinderDisabledItsDesktop() async {
    var writes: [Bool] = []
    var errors: [String] = []
    let environment = CLI.Environment(
      read: { Self.read($0, desktop: Preference.on.result, hidden: Preference.off.result) },
      write: { _, on in
        writes.append(on)
        return nil
      },
      verify: { spec, requested in
        await ToggleEngine.verify(spec, requested: requested, delay: 0) { spec, verifying in
          Self.read(
            spec, desktop: Preference.off.result, hidden: Preference.on.result, verifying: verifying
          )
        }
      },
      restart: { _ in Issue.record("Unexpected service restart") }, restartsEnabled: { false },
      out: { _ in Issue.record("Reported success after partial write") }, err: { errors.append($0) }
    )

    #expect(await CLI.set("showDesktopIcons", "0", env: environment) == 5)
    #expect(writes == [false])
    #expect(errors.first?.contains("Could not confirm") == true)
  }

  @MainActor
  @Test
  func automaticRefreshKeepsAnOffWriteFailureWhileFinderIsDisabled() async {
    let engine = ToggleEngine(
      reader: { spec, verifying in
        Self.read(
          spec, desktop: Preference.off.result, hidden: Preference.on.result, verifying: verifying)
      }, writer: { _, _ in "Finder refused the write." }, verificationDelay: 0)
    let id = "showDesktopIcons"
    await engine.refresh(id)
    await engine.set(id, on: false)
    await engine.refresh(id, clearError: false)
    let refreshed = engine.state(id)
    #expect(refreshed.supported && !refreshed.isOn)
    #expect(refreshed.error != nil && refreshed.positionUnconfirmed)
    await engine.refresh(id)
    await engine.refresh(id, clearError: false)
    #expect(engine.state(id).error == nil && engine.state(id).positionUnconfirmed)
    let scene = DeckScene(name: "Hide icons", targets: [SceneTarget(id: id, on: false)])
    #expect(SceneStore.pendingChanges(scene, engine: engine) == scene.targets)
  }
}
