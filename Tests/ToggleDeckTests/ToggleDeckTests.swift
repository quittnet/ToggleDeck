import Foundation
import IOKit.pwr_mgt
import Testing

@testable import ToggleDeck

@Suite(.serialized)
struct ToggleDeckTests {
  @Test
  func testAllControlsFitOnLaptopAndDesktop() async {
    await MainActor.run {
      let items = Category.allCases.flatMap { category -> [DropdownLayout.Item] in
        [.header(category)]
          + Catalog.defaultSpecs.filter { $0.category == category }.map { .row($0) }
      }
      // Without the cursor and sound rows the toggles alone fit two columns
      // on a 752pt laptop; a shorter screen still wraps to three.
      for (size, columns) in [
        (CGSize(width: 1280, height: 752), 2), (CGSize(width: 1280, height: 640), 3),
        (CGSize(width: 1920, height: 1156), 2),
      ] {
        let result = DropdownLayout.pack(items, showDescriptions: false, screenSize: size)
        #expect(result.columns.count == columns)
        #expect(!(result.overflowed))
        let ids = result.columns.flatMap { $0 }.compactMap { item -> String? in
          if case .row(let spec) = item { return spec.id }
          return nil
        }
        #expect(ids.count == 23)
        #expect(Set(ids) == Set(Catalog.defaultPinned))
        for column in result.columns {
          var category: ToggleDeck.Category?
          for item in column {
            switch item {
            case .header(let value): category = value
            case .row(let spec): #expect(spec.category == category)
            case .cursorColor: #expect(category == .display)
            case .audioOutput: #expect(category == .connections)
            }
          }
        }
      }
    }
  }

  @Test
  func testDescriptionsScrollWithoutSplittingCategories() async {
    await MainActor.run {
      let items = Category.allCases.flatMap { category -> [DropdownLayout.Item] in
        [.header(category)]
          + Catalog.defaultSpecs.filter { $0.category == category }.map { .row($0) }
      }
      let result = DropdownLayout.pack(
        items, showDescriptions: true,
        screenSize: CGSize(width: 1280, height: 600))
      #expect(result.overflowed)
      #expect(result.width <= 1280)
      #expect(result.columns.flatMap { $0 }.count == 30)
    }
  }

  @Test
  func testFlatColumnsPreserveCustomOrder() async {
    await MainActor.run {
      let specs = Array(Catalog.defaultSpecs.reversed())
      let result = DropdownLayout.pack(
        specs.map { .row($0) }, showDescriptions: false,
        screenSize: CGSize(width: 1280, height: 752))
      let ids = result.columns.flatMap { $0 }.map(\.id)
      #expect(ids == specs.map { "r:\($0.id)" })
      #expect(!(result.overflowed))
    }
  }

  @Test
  func testSearchAndEmptyLayoutsStayCompact() async {
    await MainActor.run {
      let result = DropdownLayout.pack(
        [.row(Catalog.all[0])], showDescriptions: false,
        screenSize: CGSize(width: 1280, height: 752))
      #expect(result.columns.count == 1)
      #expect(result.width == 360)
      let empty = DropdownLayout.pack([], showDescriptions: false)
      #expect(!(empty.overflowed))
      #expect(empty.width == 360)
    }
  }

  @MainActor
  @Test
  func testPreviewChangesStayInMemory() async {
    let first = ToggleEngine.preview()
    let second = ToggleEngine.preview()
    let initial = first.state("wifi").isOn
    await first.set("wifi", on: !initial)
    await first.refreshAll()
    #expect(first.state("wifi").isOn == !initial)
    #expect(second.state("wifi").isOn == initial)
    #expect(first.banner == nil)
  }

  @Test
  func testCuratedCatalogHasOnlyEverydayControls() {
    // 23 pinned by default, plus the two opt-in Hammerspoon controls and Mute Hook Sounds.
    #expect(Catalog.all.count == 26)
    #expect(Catalog.byID.count == 26)
    #expect(Catalog.defaultPinned.count == 23)
    #expect(Set(Catalog.defaultPinned) == Set(Catalog.all.filter { !$0.optIn }.map(\.id)))
    #expect(
      Set(Catalog.all.filter(\.optIn).map(\.id)) == [
        "dockCommand", "screenshotClipboard", "muteHookSounds",
      ])
    for id in Catalog.defaultPinned { #expect(Catalog.byID[id] != nil) }
    for id in ["capsLockEscape", "autoSpellCheck", "firewall", "remoteLogin", "quarantineWarning"] {
      #expect(Catalog.byID[id] == nil)
    }
    for category in Category.allCases {
      #expect(Catalog.all.contains { $0.category == category })
    }
  }

  @Test
  func testNoDuplicateSinglePreferenceControls() {
    var keys = Set<String>()
    for spec in Catalog.all {
      if case .defaults(let backing) = spec.backend {
        #expect(
          keys.insert("\(backing.domain):\(backing.key):\(backing.scope)").inserted,
          Comment(rawValue: spec.id))
      }
    }
  }

  @Test
  func testDesktopItemsToggleKeepsFinderDesktopEnabled() throws {
    let spec = try #require(Catalog.byID["showDesktopIcons"])
    guard case .desktopIcons = spec.backend else {
      Issue.record("Desktop items must read both Finder and WindowManager")
      return
    }
    let on = DesktopIcons.writeCommand(on: true)
    let off = DesktopIcons.writeCommand(on: false)
    for command in [on, off] {
      #expect(command.contains("com.apple.finder CreateDesktop -bool true"))
    }
    #expect(on.contains("StandardHideDesktopIcons -bool false"))
    #expect(off.contains("StandardHideDesktopIcons -bool true"))
  }

  @Test
  func testDefaultMenuMigration() {
    #expect(AppSettings.migratedPins(nil) == Catalog.defaultPinned)
    #expect(AppSettings.migratedPins(Catalog.versionTwoDefaultPinned) == Catalog.defaultPinned)
    #expect(
      AppSettings.migratedPins(Array(Catalog.versionTwoDefaultPinned.reversed()))
        == Array(Catalog.versionTwoDefaultPinned.reversed()))
    #expect(AppSettings.migratedPins(Catalog.previousDefaultPinned) == Catalog.defaultPinned)
    #expect(
      AppSettings.migratedPins(Catalog.previousDefaultPinned + ["stageStripAutohide", "trueTone"])
        == Catalog.defaultPinned)
    #expect(AppSettings.migratedPins(["capsLockEscape"]) == Catalog.defaultPinned)
  }

  @Test
  func testCustomMenuMigrationPreservesOrderAndIntentionalEmptyMenu() {
    #expect(
      AppSettings.migratedPins(["wifi", "capsLockEscape", "darkMode", "wifi"]) == [
        "wifi", "darkMode",
      ])
    #expect(AppSettings.migratedPins([]) == [])
  }

  @Test
  func testBooleanArgumentsAreExplicit() {
    for value in ["1", "true", "ON", "yes", " true "] {
      #expect(CLI.parseBoolean(value) == true)
    }
    for value in ["0", "false", "OFF", "no", " false "] {
      #expect(CLI.parseBoolean(value) == false)
    }
    for value in ["banana", "", "2", "truth", "of"] { #expect(CLI.parseBoolean(value) == nil) }
  }

  @Test
  func testInvalidCLIInputIsRejectedBeforeAnyWrite() async {
    #expect(await CLI.set("darkMode", "banana") == 2)
    #expect(await CLI.set("capsLockEscape", "1") == 2)
  }

  @Test
  func testArgumentErrorsReportUsageExitCodeInsteadOfStartingTheApp() {
    #expect(CLI.argumentError("--get needs a setting id.") == 2)
  }

  @Test
  func testCLIRefusesProcessLocalKeepAwake() async {
    #expect(CLI.get("keepAwake") == 3)
    #expect(await CLI.set("keepAwake", "1") == 3)
    #expect(await CLI.set("keepAwake", "0") == 3)
  }

  @Test
  func testUnavailableReadBackIsAnErrorForEitherRequestedValue() throws {
    let spec = try #require(Catalog.byID["wifi"])
    for requested in [false, true] {
      let state = ToggleState(isOn: requested, supported: false, stale: false)
      #expect(ToggleEngine.verificationError(spec, requested: requested, actual: state) != nil)
    }
  }

  @Test
  func testVerificationAcceptsOnlyMatchingReadableState() throws {
    let spec = try #require(Catalog.byID["wifi"])
    let state = ToggleState(isOn: true, stale: false)
    #expect(ToggleEngine.verificationError(spec, requested: true, actual: state) == nil)
    #expect(ToggleEngine.verificationError(spec, requested: false, actual: state) != nil)
  }

  @Test
  func testFailedCommandsCannotBeParsedAsValidState() {
    #expect(Parse.truthy(ShellResult(status: 1, out: "true")) == nil)
    #expect(Parse.says("on", negative: "off")(ShellResult(status: 1, out: "on")) == nil)
    #expect(Parse.pmsetOptional(ShellResult(status: 0, out: "")) == nil)
  }

  @Test
  func testShellSeparatesOutputAndPreservesExitStatus() {
    let result = Shell.run("printf output; printf problem >&2; exit 7")
    #expect(result.out == "output")
    #expect(result.err == "problem")
    #expect(result.status == 7)
  }

  @Test
  func testShellDrainsMoreThanPipeCapacity() {
    let result = Shell.run("/usr/bin/head -c 262144 /dev/zero", timeout: 3)
    #expect(result.status == 0)
    #expect(result.out.utf8.count == 262144)
  }

  @Test
  func testDeadlineIncludesPipesHeldByBackgroundDescendant() {
    let start = ProcessInfo.processInfo.systemUptime
    let result = Shell.run("/bin/sleep 2 & printf done", timeout: 0.1)
    #expect(result.status == -2)
    #expect(ProcessInfo.processInfo.systemUptime - start < 0.8)
  }

  @Test
  func testDeadlineStillAppliesAfterOutputDescriptorsClose() {
    let start = ProcessInfo.processInfo.systemUptime
    let result = Shell.run("exec 1>&- 2>&-; /bin/sleep 2", timeout: 0.1)
    #expect(result.status == -2)
    #expect(ProcessInfo.processInfo.systemUptime - start < 0.8)
  }

  @Test
  func testConcurrentCommandsDoNotHoldOtherCommandsPipesOpen() async {
    let results = await withTaskGroup(of: ShellResult.self) { group in
      for i in 0..<12 {
        group.addTask { Shell.run("printf \(i)", timeout: 1) }
      }
      var values: [ShellResult] = []
      for await value in group { values.append(value) }
      return values
    }
    #expect(results.count == 12)
    #expect(results.allSatisfy { $0.status == 0 })
    #expect(Set(results.map(\.out)) == Set((0..<12).map(String.init)))
  }

  @Test
  func testKeepAwakeEnableIsIdempotentAndDisableReleasesBothAssertions() {
    let driver = FakePowerDriver()
    let controller = KeepAwakeController(driver: driver)
    #expect(!(controller.state.isOn))
    #expect(controller.set(true) == nil)
    #expect(controller.set(true) == nil)
    #expect(driver.active.count == 2)
    #expect(controller.set(false) == nil)
    #expect(!(controller.state.isOn))
    #expect(driver.active.isEmpty)
  }

  @Test
  func testKeepAwakeRollsBackPartialCreationFailure() {
    let driver = FakePowerDriver(failSecondCreate: true)
    let controller = KeepAwakeController(driver: driver)
    #expect(controller.set(true) != nil)
    #expect(!(controller.state.isOn))
    #expect(driver.active.isEmpty)
  }

  @Test
  func testKeepAwakeDoesNotReportSuccessAfterFailedRollback() {
    let driver = FakePowerDriver(failSecondCreate: true)
    driver.failedReleaseIDs = [1]
    let controller = KeepAwakeController(driver: driver)
    #expect(controller.set(true) != nil)
    #expect(controller.set(true) != nil)
    #expect(driver.active.count == 1)
    driver.failedReleaseIDs = []
    #expect(controller.set(false) == nil)
  }

  @Test
  func testKeepAwakeRetainsFailedReleasesForRetry() {
    let driver = FakePowerDriver()
    let controller = KeepAwakeController(driver: driver)
    #expect(controller.set(true) == nil)
    driver.failedReleaseIDs = [1, 2]
    #expect(controller.set(false) != nil)
    #expect(controller.state.isOn)
    #expect(controller.state.canConfirmWrite && !controller.state.positionUnconfirmed)
    driver.failedReleaseIDs = []
    #expect(controller.set(false) == nil)
    #expect(!(controller.state.isOn))
    #expect(controller.state.canConfirmWrite && !controller.state.positionUnconfirmed)
  }

  @MainActor
  @Test
  func testKeepAwakeExpiryRetainsFailedAssertionUntilStopIsRetried() async throws {
    let driver = FakePowerDriver()
    driver.failedReleaseIDs = [2]
    let controller = KeepAwakeController(driver: driver)
    let (timer, expiry) = AsyncStream<Void>.makeStream()
    let engine = ToggleEngine(
      reader: { _, _ in controller.state },
      writer: { _, on in controller.set(on) }, verificationDelay: 0,
      sleepForAwakeDuration: { duration in
        #expect(duration == .seconds(900))
        var ticks = timer.makeAsyncIterator()
        _ = await ticks.next()
      })
    await engine.refresh("keepAwake")
    await engine.keepAwake(for: 900)
    #expect(engine.keepAwakeUntil != nil)
    #expect(driver.active == [1, 2])

    expiry.finish()
    let timeout = ContinuousClock.now.advanced(by: .seconds(2))
    while engine.state("keepAwake").error == nil, ContinuousClock.now < timeout {
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(engine.keepAwakeUntil == nil)
    #expect(engine.state("keepAwake").isOn)
    #expect(engine.state("keepAwake").error?.contains("Try Stop again") == true)
    #expect(engine.state("keepAwake").positionUnconfirmed)
    #expect(driver.active == [2])

    driver.failedReleaseIDs = []
    await engine.set("keepAwake", on: false)
    #expect(driver.active.isEmpty)
    #expect(!engine.state("keepAwake").isOn)
    #expect(engine.state("keepAwake").error == nil)
    #expect(engine.banner == nil)
  }

  @MainActor
  @Test
  func testKeepAwakeFailedRollbackShowsRetainedAssertionAndAllowsStop() async {
    let driver = FakePowerDriver(failSecondCreate: true)
    driver.failedReleaseIDs = [1]
    let controller = KeepAwakeController(driver: driver)
    let engine = ToggleEngine(
      reader: { _, _ in controller.state },
      writer: { _, on in controller.set(on) }, verificationDelay: 0)
    await engine.refresh("keepAwake")
    await engine.keepAwake(for: 900)
    #expect(driver.active == [1])
    #expect(engine.state("keepAwake").isOn)
    #expect(engine.state("keepAwake").error?.contains("partially active") == true)
    #expect(engine.state("keepAwake").positionUnconfirmed)
    #expect(engine.keepAwakeUntil == nil)
    await engine.refresh("keepAwake", clearError: false)
    #expect(engine.state("keepAwake").error != nil)

    driver.failedReleaseIDs = []
    await engine.set("keepAwake", on: false)
    #expect(driver.active.isEmpty)
    #expect(!engine.state("keepAwake").isOn)
    #expect(engine.state("keepAwake").error == nil)
  }

  @Test
  func testKeepAwakeControllerCleanup() {
    let driver = FakePowerDriver()
    var controller: KeepAwakeController? = KeepAwakeController(driver: driver)
    #expect(controller?.set(true) == nil)
    controller = nil
    #expect(driver.active.isEmpty)
  }

  @MainActor
  @Test(arguments: [true, false])
  func testKeepAwakeSceneCannotConfirmOneAssertion(failedEnable: Bool) async {
    let id = "keepAwake"
    let driver = FakePowerDriver(failSecondCreate: failedEnable)
    let bridges = Bridges(keepAwake: KeepAwakeController(driver: driver))
    let engine = ToggleEngine(
      reader: { _, _ in bridges.read(.caffeinate) },
      writer: { _, on in bridges.write(.caffeinate, on: on) }, verificationDelay: 0)
    let on = DeckScene(name: "Awake", targets: [SceneTarget(id: id, on: true)])
    let off = DeckScene(name: "Sleep", targets: [SceneTarget(id: id, on: false)])
    let scenes = SceneStore.preview([on, off])
    let applied = failedEnable ? on : off
    if !failedEnable { await scenes.apply(on, engine: engine) }
    driver.failedReleaseIDs = [failedEnable ? 1 : 2]

    await scenes.apply(applied, engine: engine)
    #expect(driver.active.count == 1)
    #expect(engine.state(id).isOn && !engine.state(id).busy)
    #expect(!SceneStore.isActive(on, engine: engine))
    #expect(!SceneStore.isActive(off, engine: engine))
    #expect(engine.banner?.contains("not confirmed (Keep Awake)") == true)

    await engine.refresh(id, clearError: false)
    #expect(!SceneStore.isActive(on, engine: engine))
    #expect(engine.state(id).error != nil)
    await engine.refresh(id)
    #expect(SceneStore.pendingChanges(on, engine: engine) == on.targets)
    #expect(SceneStore.pendingChanges(off, engine: engine) == off.targets)
    await scenes.capture(off.id, engine: engine)
    #expect(scenes.scenes[1].targets == off.targets)
    #expect(engine.banner?.contains("Could not read Keep Awake") == true)

    await scenes.apply(on, engine: engine)
    #expect(driver.active.count == 1)
    #expect(!SceneStore.isActive(on, engine: engine))
    #expect(engine.banner?.contains("not confirmed (Keep Awake)") == true)

    driver.failedReleaseIDs = []
    await scenes.apply(off, engine: engine)
    #expect(driver.active.isEmpty)
    #expect(SceneStore.isActive(off, engine: engine))
    await scenes.apply(on, engine: engine)
    #expect(driver.active.count == 2)
    #expect(SceneStore.isActive(on, engine: engine))
    #expect(engine.banner == nil)
    await scenes.capture(off.id, engine: engine)
    #expect(scenes.scenes[1].targets == on.targets)
  }
}

/// Access is serialized by KeepAwakeController; tests inspect it after calls finish.
private final class FakePowerDriver: PowerAssertionDriver, @unchecked Sendable {
  var active = Set<IOPMAssertionID>()
  var failedReleaseIDs = Set<IOPMAssertionID>()
  private var nextID: IOPMAssertionID = 0
  private let failSecondCreate: Bool

  init(failSecondCreate: Bool = false) { self.failSecondCreate = failSecondCreate }

  func create(_ type: String) -> IOPMAssertionID? {
    nextID += 1
    if failSecondCreate && nextID == 2 { return nil }
    active.insert(nextID)
    return nextID
  }

  func release(_ id: IOPMAssertionID) -> Bool {
    if failedReleaseIDs.contains(id) { return false }
    active.remove(id)
    return true
  }
}
