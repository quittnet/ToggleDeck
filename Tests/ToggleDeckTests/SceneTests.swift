import Foundation
import Testing

@testable import ToggleDeck

@MainActor
@Suite
struct SceneTests {
  private func withStore(_ body: (UserDefaults) -> Void) {
    let suite = "com.user.toggledeck.tests.\(UUID().uuidString)"
    let store = UserDefaults(suiteName: suite)!
    defer { store.removePersistentDomain(forName: suite) }
    body(store)
  }

  @Test
  func testScenesPersistAcrossLaunches() {
    withStore { store in
      let first = SceneStore(store: store)
      let scene = first.add(.presenting)
      first.scenes[0].name = "Demo"
      let second = SceneStore(store: store)
      #expect(second.scenes.count == 1)
      #expect(second.scenes[0].id == scene.id)
      #expect(second.scenes[0].name == "Demo")
      #expect(second.scenes[0].targets == DeckScene.presenting.targets)
    }
  }

  @Test
  func testDecodeDropsRetiredAndRepeatedSwitches() throws {
    let saved = [
      DeckScene(
        name: "Old",
        targets: [
          SceneTarget(id: "darkMode", on: true), SceneTarget(id: "retiredSwitch", on: true),
          SceneTarget(id: "darkMode", on: false),
        ])
    ]
    let decoded = SceneStore.decode(try JSONEncoder().encode(saved))
    #expect(decoded.first?.targets == [SceneTarget(id: "darkMode", on: true)])
    #expect(SceneStore.decode(Data("not json".utf8)).isEmpty)
    #expect(SceneStore.decode(nil).isEmpty)
  }

  @Test
  func testNewScenesGetUniqueNames() {
    let scenes = SceneStore.preview()
    scenes.add()
    scenes.add()
    scenes.remove(scenes.scenes[0].id)
    scenes.add()
    #expect(scenes.scenes.map(\.name) == ["Scene 2", "Scene 3"])
  }

  @Test
  func testApplySetsOnlyListedSwitchesAndThenReadsActive() async {
    let engine = ToggleEngine.preview(states: [
      "darkMode": ToggleState(isOn: false, stale: false),
      "nightShift": ToggleState(isOn: true, stale: false),
      "showHiddenFiles": ToggleState(isOn: false, stale: false),
    ])
    let scene = DeckScene(
      name: "Evening",
      targets: [SceneTarget(id: "darkMode", on: true), SceneTarget(id: "nightShift", on: true)])
    let scenes = SceneStore.preview([scene])
    #expect(!SceneStore.isActive(scene, engine: engine))
    #expect(SceneStore.pendingChanges(scene, engine: engine).map(\.id) == ["darkMode"])

    await scenes.apply(scene, engine: engine)
    #expect(engine.state("darkMode").isOn)
    #expect(engine.state("nightShift").isOn)
    #expect(!engine.state("showHiddenFiles").isOn, "A switch outside the scene is untouched.")
    #expect(SceneStore.isActive(scene, engine: engine))
    #expect(scenes.applying == nil)
    #expect(engine.banner == nil, "A scene that fully applied reports nothing.")
  }

  @Test
  func testPartialSceneReportsTheSwitchesItCouldNotChange() async {
    let engine = ToggleEngine.preview(states: [
      "darkMode": ToggleState(isOn: false, stale: false),
      "trueTone": ToggleState(isOn: false, supported: false, stale: false),
    ])
    let scene = DeckScene(
      name: "Mixed",
      targets: [SceneTarget(id: "darkMode", on: true), SceneTarget(id: "trueTone", on: true)])
    await SceneStore.preview([scene]).apply(scene, engine: engine)
    #expect(engine.state("darkMode").isOn)
    let trueTone = Catalog.byID["trueTone"]!.title
    #expect(engine.banner == "Mixed: 1 of 2 switches not changed (\(trueTone)).")
  }

  @Test
  func testSceneCannotConfirmAnOptimisticPositionAndRetryClearsItsWarning() async {
    let backend = SceneBackend()
    let engine = backend.makeEngine()
    await engine.refresh("wifi")
    let on = DeckScene(name: "Online", targets: [SceneTarget(id: "wifi", on: true)])
    let off = DeckScene(name: "Offline", targets: [SceneTarget(id: "wifi", on: false)])
    let scenes = SceneStore.preview([on, off])

    await backend.holdNextWiFiVerification()
    let write = Task { await engine.set("wifi", on: true) }
    await backend.waitUntilHeld()
    #expect(engine.state("wifi").isOn && engine.state("wifi").busy)
    #expect(!SceneStore.isActive(on, engine: engine))
    #expect(SceneStore.pendingChanges(off, engine: engine).isEmpty)
    scenes.capture(off.id, engine: engine)
    #expect(scenes.scenes[1].targets == off.targets)

    await scenes.apply(on, engine: engine)
    let wiFi = Catalog.byID["wifi"]!.title
    #expect(engine.banner == "Online: 1 of 1 switch not confirmed (\(wiFi)).")
    #expect(scenes.applying == nil)
    await backend.release()
    await write.value
    #expect(SceneStore.isActive(on, engine: engine))
    #expect(engine.banner != nil)

    await scenes.apply(on, engine: engine)
    #expect(engine.banner == nil)
  }

  @Test(arguments: [false, true])
  func testSceneReadsTheActualPositionAfterAFailedWrite(verificationFails: Bool) async {
    let backend = SceneBackend()
    let engine = backend.makeEngine()
    await engine.refresh("wifi")
    let on = DeckScene(name: "Online", targets: [SceneTarget(id: "wifi", on: true)])
    let off = DeckScene(name: "Offline", targets: [SceneTarget(id: "wifi", on: false)])
    let scenes = SceneStore.preview([on, off])

    if verificationFails {
      await backend.setWiFiVerificationReadable(false)
    } else {
      await backend.setWriteFailure("wifi", true)
    }
    await engine.set("wifi", on: true)
    let fallback = engine.state("wifi")
    #expect(!fallback.isOn && fallback.supported && !fallback.stale && !fallback.busy)
    #expect(fallback.error != nil)
    #expect(!SceneStore.isActive(off, engine: engine))
    scenes.capture(on.id, engine: engine)
    #expect(scenes.scenes[0].targets == on.targets)

    // The failed write can leave the real position different from the cache.
    await backend.setWriteFailure("wifi", false)
    await backend.setWiFiVerificationReadable(true)
    await scenes.apply(off, engine: engine)
    #expect(SceneStore.isActive(off, engine: engine))
    let attemptedWrites = await backend.wifiWrites
    #expect(attemptedWrites == (verificationFails ? 2 : 1))
  }

  @Test(arguments: [false, true])
  func testSceneResultPreservesAnUnrelatedNewerWarning(partial: Bool) async {
    let backend = SceneBackend()
    let engine = backend.makeEngine()
    await engine.refresh("wifi")
    await engine.refresh("bluetooth")
    var scene = DeckScene(name: "Online", targets: [SceneTarget(id: "wifi", on: true)])
    if partial { scene.targets.append(SceneTarget(id: "retiredSwitch", on: true)) }
    let scenes = SceneStore.preview([scene])

    await backend.setWriteFailure("wifi", true)
    await scenes.apply(scene, engine: engine)
    #expect(engine.banner?.hasPrefix("Online:") == true)

    await backend.setWriteFailure("wifi", false)
    await backend.holdNextWiFiVerification()
    let retry = Task { [scene] in await scenes.apply(scene, engine: engine) }
    await backend.waitUntilHeld()
    await backend.setWriteFailure("bluetooth", true)
    await engine.set("bluetooth", on: true)
    let controlWarning = engine.banner
    #expect(controlWarning?.hasPrefix("Bluetooth:") == true)

    await backend.release()
    await retry.value
    #expect(engine.banner == controlWarning)
    #expect(SceneStore.isActive(scene, engine: engine) == !partial)
  }

  @Test
  func testOnlyExplicitRefreshClearsSceneWarning() async {
    let backend = SceneBackend()
    let engine = backend.makeEngine()
    await engine.refresh("wifi")
    await backend.setWriteFailure("wifi", true)
    let scene = DeckScene(name: "Online", targets: [SceneTarget(id: "wifi", on: true)])
    await SceneStore.preview([scene]).apply(scene, engine: engine)
    let warning = engine.banner
    #expect(warning?.hasPrefix("Online:") == true)

    await engine.refreshAll()
    #expect(engine.banner == warning)
    await engine.refreshAll(clearError: true)
    #expect(engine.banner == nil)
  }

  @Test
  func testUnchangedMessageShortensLongLists() {
    let ids = ["darkMode", "nightShift", "trueTone", "dockAutohide"]
    let scene = DeckScene(name: "Big", targets: ids.map { SceneTarget(id: $0, on: true) })
    let message = SceneStore.unchangedMessage(scene, unchanged: scene.targets)
    let first = Catalog.byID["darkMode"]!.title
    let second = Catalog.byID["nightShift"]!.title
    #expect(message == "Big: 4 of 4 switches not changed (\(first), \(second) and 2 more).")
    #expect(SceneStore.unchangedMessage(scene, unchanged: []) == nil)
  }

  @Test
  func testUnsupportedSwitchIsSkippedAndKeepsSceneInactive() {
    let engine = ToggleEngine.preview(states: [
      "darkMode": ToggleState(isOn: true, stale: false),
      "trueTone": ToggleState(isOn: false, supported: false, stale: false),
    ])
    let scene = DeckScene(
      name: "Mixed",
      targets: [SceneTarget(id: "darkMode", on: true), SceneTarget(id: "trueTone", on: true)])
    #expect(SceneStore.pendingChanges(scene, engine: engine).isEmpty)
    #expect(!SceneStore.isActive(scene, engine: engine))
    #expect(!SceneStore.isActive(DeckScene(name: "Empty"), engine: engine))
  }

  @Test
  func testAddedSwitchFlipsAndCaptureCopiesCurrentPositions() {
    let engine = ToggleEngine.preview(states: [
      "darkMode": ToggleState(isOn: true, stale: false),
      "dockAutohide": ToggleState(isOn: false, stale: false),
    ])
    let scenes = SceneStore.preview([DeckScene(name: "Test")])
    let id = scenes.scenes[0].id
    scenes.addTarget("darkMode", to: id, engine: engine)
    scenes.addTarget("darkMode", to: id, engine: engine)
    scenes.addTarget("notASwitch", to: id, engine: engine)
    scenes.addTarget("dockAutohide", to: id, engine: engine)
    #expect(
      scenes.scenes[0].targets == [
        SceneTarget(id: "darkMode", on: false), SceneTarget(id: "dockAutohide", on: true),
      ])

    scenes.capture(id, engine: engine)
    #expect(
      scenes.scenes[0].targets == [
        SceneTarget(id: "darkMode", on: true), SceneTarget(id: "dockAutohide", on: false),
      ])
    scenes.removeTarget("darkMode", from: id)
    #expect(scenes.scenes[0].targets.map(\.id) == ["dockAutohide"])
  }
}

private actor SceneBackend {
  private var values: [String: Bool] = [:]
  private var failing: Set<String> = []
  private var wiFiVerificationReadable = true
  private var holdWiFiVerification = false
  private var held: CheckedContinuation<Void, Never>?
  private var waiter: CheckedContinuation<Void, Never>?
  private(set) var wifiWrites = 0

  @MainActor
  func makeEngine() -> ToggleEngine {
    ToggleEngine(
      reader: { spec, verifying in await self.read(spec.id, verifying: verifying) },
      writer: { spec, on in await self.write(spec.id, on: on) }, verificationDelay: 0)
  }

  func setWriteFailure(_ id: String, _ fail: Bool) {
    if fail { failing.insert(id) } else { failing.remove(id) }
  }

  func setWiFiVerificationReadable(_ readable: Bool) { wiFiVerificationReadable = readable }

  func holdNextWiFiVerification() { holdWiFiVerification = true }

  func waitUntilHeld() async {
    if held != nil { return }
    await withCheckedContinuation { waiter = $0 }
  }

  func release() {
    held?.resume()
    held = nil
  }

  private func read(_ id: String, verifying: Bool) async -> ToggleState {
    let on = values[id, default: false]
    if id == "wifi", verifying, !wiFiVerificationReadable {
      return ToggleState(supported: false, stale: false)
    }
    if id == "wifi", verifying, holdWiFiVerification {
      holdWiFiVerification = false
      await withCheckedContinuation {
        held = $0
        waiter?.resume()
        waiter = nil
      }
    }
    return ToggleState(isOn: on, stale: false)
  }

  private func write(_ id: String, on: Bool) -> String? {
    if id == "wifi" { wifiWrites += 1 }
    if failing.contains(id) { return "macOS blocked the change." }
    values[id] = on
    return nil
  }
}
