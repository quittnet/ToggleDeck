import Foundation
import Testing

@testable import ToggleDeck

@MainActor
struct PreferenceConfirmationTests {
  private enum Setting: CaseIterable {
    case tapOn, tapOff, squareCorners, naturalScrolling

    var desired: Bool { self == .tapOn || self == .naturalScrolling }

    func spec(in domain: String) -> ToggleSpec {
      let id: String
      let backend: Backend
      switch self {
      case .tapOn, .tapOff:
        id = "tapToClick"
        backend = .multiDefaults([
          DefaultsBacking(domain: domain, key: "Primary"),
          DefaultsBacking(domain: domain, key: "Companion", value: .intMap(on: 1, off: 0)),
        ])
      case .squareCorners:
        id = "squareWindowCorners"
        backend = .defaults(
          DefaultsBacking(domain: domain, key: "Radius", value: .floatOverride(on: 1)))
      case .naturalScrolling:
        id = "naturalScrolling"
        backend = .defaults(DefaultsBacking(domain: domain, key: "Scrolling"))
      }
      return ToggleSpec(
        id: id, title: id, detail: "", category: .input, backend: backend,
        systemDefault: self == .naturalScrolling)
    }

    func seed(_ store: UserDefaults) {
      switch self {
      case .tapOn:
        store.set(true, forKey: "Primary")
        store.set(0, forKey: "Companion")
      case .tapOff:
        store.set(false, forKey: "Primary")
        store.set(2, forKey: "Companion")
      case .squareCorners:
        store.set(1.5, forKey: "Radius")
      case .naturalScrolling:
        break  // An unwritten ordinary key displays its system default.
      }
      store.synchronize()
    }
  }

  @Test
  func numericBackingsRequireAnExactStoredValueToConfirm() {
    for raw in [NSNumber(value: 2), NSNumber(value: 0.5), NSNumber(value: -1)] {
      #expect(PrefValue.boolean.isOn(raw, verifyingWrite: true) == nil)
      #expect(PrefValue.invertedBoolean.isOn(raw, verifyingWrite: true) == nil)
      #expect(PrefValue.intMap(on: 1, off: 0).isOn(raw, verifyingWrite: true) == nil)
    }
    for raw in [NSNumber(value: 0), NSNumber(value: 1)] {
      #expect(PrefValue.boolean.isOn(raw, verifyingWrite: true) == raw.boolValue)
      #expect(PrefValue.invertedBoolean.isOn(raw, verifyingWrite: true) == !raw.boolValue)
      #expect(PrefValue.intMap(on: 1, off: 0).isOn(raw, verifyingWrite: true) == raw.boolValue)
    }
  }

  @Test(arguments: Setting.allCases, [false, true])
  private func failedWriteStaysUnconfirmedUntilCorrected(
    setting: Setting, recoverWithScene: Bool
  ) async throws {
    let domain = "com.user.toggledeck.tests.confirmation.\(UUID().uuidString)"
    let store = try #require(UserDefaults(suiteName: domain))
    defer { store.removePersistentDomain(forName: domain) }
    setting.seed(store)
    let spec = setting.spec(in: domain)
    let id = spec.id
    let desired = setting.desired
    let target = SceneTarget(id: id, on: desired)
    let scene = DeckScene(name: "Match", targets: [target])
    let capture = DeckScene(name: "Capture", targets: [SceneTarget(id: id, on: !desired)])
    let scenes = SceneStore.preview([scene, capture])
    let engine = ToggleEngine(
      reader: { _, verifying in ToggleEngine.read(spec, verifyingWrite: verifying) },
      writer: { _, on in ToggleEngine.performWriteForCLI(spec, on: on) }, verificationDelay: 0)

    await engine.refresh(id)
    #expect(engine.state(id).isOn == desired)
    #expect(SceneStore.isActive(scene, engine: engine))
    await scenes.apply(scene, engine: engine)
    #expect(
      !engine.state(id).canConfirmWrite,
      "Applying an already-matching scene leaves the preferences alone.")

    // Simulate a successful command whose writes did not persist.
    await engine.set(id, on: desired, using: { _, _ in nil })
    #expect(engine.state(id).error != nil)
    await engine.refresh(id, clearError: false)
    let refreshed = engine.state(id)
    #expect(refreshed.isOn == desired && refreshed.supported && !refreshed.stale)
    #expect(refreshed.error != nil && refreshed.positionUnconfirmed)
    #expect(!SceneStore.isActive(scene, engine: engine))
    #expect(SceneStore.pendingChanges(scene, engine: engine) == [target])

    await engine.refresh(id, clearError: true)
    #expect(engine.state(id).error == nil && engine.banner == nil)
    #expect(engine.state(id).positionUnconfirmed)
    await engine.refresh(id, clearError: false)
    #expect(engine.state(id).error == nil && engine.state(id).positionUnconfirmed)
    #expect(!SceneStore.isActive(scene, engine: engine))
    #expect(SceneStore.pendingChanges(scene, engine: engine) == [target])
    await scenes.capture(capture.id, engine: engine)
    #expect(scenes.scenes[1].targets == capture.targets)

    if recoverWithScene {
      await scenes.apply(scene, engine: engine)
    } else {
      #expect(ToggleEngine.performWriteForCLI(spec, on: desired) == nil)
      await engine.refresh(id, clearError: false)
    }
    let corrected = engine.state(id)
    #expect(corrected.error == nil && !corrected.positionUnconfirmed && corrected.canConfirmWrite)
    #expect(SceneStore.isActive(scene, engine: engine))
    await scenes.capture(capture.id, engine: engine)
    #expect(scenes.scenes[1].targets == [target])
  }

  @Test(arguments: [false, true])
  func conclusiveOppositePositionRetiresDismissedRepair(supersedingWrite: Bool) async throws {
    let domain = "com.user.toggledeck.tests.confirmation.\(UUID().uuidString)"
    let store = try #require(UserDefaults(suiteName: domain))
    defer { store.removePersistentDomain(forName: domain) }
    let spec = Setting.squareCorners.spec(in: domain)
    let engine = ToggleEngine(
      reader: { _, verifying in ToggleEngine.read(spec, verifyingWrite: verifying) },
      writer: { _, on in ToggleEngine.performWriteForCLI(spec, on: on) }, verificationDelay: 0)

    Setting.squareCorners.seed(store)
    await engine.refresh(spec.id)
    await engine.set(spec.id, on: false, using: { _, _ in nil })
    await engine.refresh(spec.id)
    #expect(engine.state(spec.id).positionUnconfirmed && engine.state(spec.id).error == nil)

    if supersedingWrite {
      await engine.set(spec.id, on: true)
    } else {
      #expect(ToggleEngine.performWriteForCLI(spec, on: true) == nil)
      await engine.refresh(spec.id, clearError: false)
    }
    #expect(engine.state(spec.id).isOn && !engine.state(spec.id).positionUnconfirmed)

    Setting.squareCorners.seed(store)
    await engine.refresh(spec.id, clearError: false)
    let state = engine.state(spec.id)
    #expect(!state.canConfirmWrite && !state.positionUnconfirmed && state.error == nil)
  }
}
