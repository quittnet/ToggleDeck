import Foundation
import Testing

@testable import ToggleDeck

@MainActor
@Suite
struct PinnedMigrationTests {
  private func withStore(_ body: (UserDefaults) -> Void) {
    let suite = "com.user.toggledeck.tests.\(UUID().uuidString)"
    let store = UserDefaults(suiteName: suite)!
    defer { store.removePersistentDomain(forName: suite) }
    body(store)
  }

  private func settings(_ store: UserDefaults) -> AppSettings {
    AppSettings(store: store, manageLoginItem: false)
  }

  private func version(_ store: UserDefaults) -> Int? {
    store.object(forKey: AppSettings.pinnedSchemaVersionKey) as? Int
  }

  @Test
  func testLegacyDefaultIsUpgradedOnceThenRemovalSticks() {
    withStore { store in
      store.set(Catalog.version26DefaultPinned, forKey: "pinned")
      let first = settings(store)
      #expect(first.pinned == Catalog.defaultPinned)
      #expect(version(store) == AppSettings.currentPinnedSchemaVersion)

      first.togglePin("squareWindowCorners")
      #expect(!first.pinned.contains("squareWindowCorners"))
      let second = settings(store)
      #expect(!second.pinned.contains("squareWindowCorners"))
      #expect(second.pinned == first.pinned)
    }
  }

  @Test
  func testOldDefaultListsAreKeptAtCurrentVersion() {
    let custom = Catalog.previousDefaultPinned + ["trueTone"]
    for saved in [Catalog.versionTwoDefaultPinned, Catalog.version26DefaultPinned, custom] {
      withStore { store in
        store.set(saved, forKey: "pinned")
        store.set(
          AppSettings.currentPinnedSchemaVersion, forKey: AppSettings.pinnedSchemaVersionKey)
        #expect(settings(store).pinned == saved)
        #expect(settings(store).pinned == saved)
      }
    }
  }

  @Test
  func testCleanupIsUnconditionalAtCurrentVersion() {
    #expect(
      AppSettings.migratedPins(
        ["wifi", "capsLockEscape", "darkMode", "wifi"],
        schemaVersion: AppSettings.currentPinnedSchemaVersion) == ["wifi", "darkMode"])
    #expect(
      AppSettings.migratedPins([], schemaVersion: AppSettings.currentPinnedSchemaVersion) == [])
    #expect(
      AppSettings.migratedPins(
        ["capsLockEscape"], schemaVersion: AppSettings.currentPinnedSchemaVersion)
        == Catalog.defaultPinned)
  }

  @Test
  func testEmptyListSurvivesRelaunch() {
    withStore { store in
      store.set([String](), forKey: "pinned")
      store.set(AppSettings.currentPinnedSchemaVersion, forKey: AppSettings.pinnedSchemaVersionKey)
      #expect(settings(store).pinned.isEmpty)
      #expect(settings(store).pinned.isEmpty)
    }
  }

  @Test
  func testFreshStoreGetsDefaultAndCurrentVersion() {
    withStore { store in
      #expect(settings(store).pinned == Catalog.defaultPinned)
      #expect(version(store) == AppSettings.currentPinnedSchemaVersion)
    }
  }
}

@Suite
struct LoginItemTests {
  private func withLocation(
    path: String = "/Applications/ToggleDeck",
    _ body: (LoginItem.Location) throws -> Void
  ) rethrows {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("toggledeck-login-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    try body(
      LoginItem.Location(
        directory: root.appendingPathComponent("LaunchAgents"), executablePath: path))
  }

  private func readPlist(_ location: LoginItem.Location) throws -> [String: Any] {
    let data = try Data(contentsOf: location.plistURL)
    return try #require(
      try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
  }

  @Test
  func testEnablingCreatesValidPlistAndMissingDirectory() throws {
    try withLocation { location in
      #expect(!FileManager.default.fileExists(atPath: location.directory.path))
      try LoginItem.set(true, at: location)
      #expect(LoginItem.isEnabled(at: location))
      let plist = try readPlist(location)
      #expect(plist["Label"] as? String == "com.user.toggledeck")
      #expect(plist["ProgramArguments"] as? [String] == [location.executablePath])
      #expect(plist["RunAtLoad"] as? Bool == true)
      #expect(plist["KeepAlive"] as? Bool == false)
    }
  }

  @Test
  func testEnablingAgainRewritesStalePath() throws {
    try withLocation { location in
      var stale = location
      stale.executablePath = "/old/build/ToggleDeck"
      try LoginItem.set(true, at: stale)
      #expect(!LoginItem.isEnabled(at: location))
      try LoginItem.set(true, at: location)
      let plist = try readPlist(location)
      #expect(plist["ProgramArguments"] as? [String] == [location.executablePath])
    }
  }

  @Test
  func testMalformedAgentCanBeRepaired() throws {
    try withLocation(path: "/Volumes/Work & Home/ToggleDeck") { location in
      try FileManager.default.createDirectory(
        at: location.directory, withIntermediateDirectories: true)
      try Data("<plist><string>Work & Home</string></plist>".utf8).write(to: location.plistURL)
      #expect(!LoginItem.isEnabled(at: location))
      try LoginItem.set(true, at: location)
      #expect(LoginItem.isEnabled(at: location))
      let plist = try readPlist(location)
      #expect(plist["ProgramArguments"] as? [String] == [location.executablePath])
    }
  }

  @MainActor
  @Test
  func testSettingsRefreshMirrorsExternalAgentChangesWithoutWriting() throws {
    try withLocation { location in
      let suite = "com.user.toggledeck.tests.\(UUID().uuidString)"
      let store = try #require(UserDefaults(suiteName: suite))
      defer { store.removePersistentDomain(forName: suite) }
      let settings = AppSettings(store: store, loginItemLocation: location)
      #expect(!settings.launchAtLogin)

      try LoginItem.set(true, at: location)
      var plist = try readPlist(location)
      plist["Comment"] = "Preserve external edits"
      let externalData = try PropertyListSerialization.data(
        fromPropertyList: plist, format: .binary, options: 0)
      try externalData.write(to: location.plistURL)
      settings.refreshLaunchAtLogin()
      #expect(settings.launchAtLogin)
      #expect(try Data(contentsOf: location.plistURL) == externalData)

      let malformed = Data("unrecognized agent".utf8)
      try malformed.write(to: location.plistURL)
      settings.refreshLaunchAtLogin()
      #expect(!settings.launchAtLogin)
      #expect(try Data(contentsOf: location.plistURL) == malformed)

      try externalData.write(to: location.plistURL)
      settings.refreshLaunchAtLogin()
      #expect(settings.launchAtLogin)
      try FileManager.default.removeItem(at: location.plistURL)
      settings.refreshLaunchAtLogin()
      #expect(!settings.launchAtLogin)
      #expect(!FileManager.default.fileExists(atPath: location.plistURL.path))
    }
  }

  @MainActor
  @Test
  func testSettingsReportsWriteAndRemoveFailuresAndClearsFeedbackAfterRetry() throws {
    try withLocation { location in
      let suite = "com.user.toggledeck.tests.\(UUID().uuidString)"
      let store = try #require(UserDefaults(suiteName: suite))
      defer { store.removePersistentDomain(forName: suite) }
      let settings = AppSettings(store: store, loginItemLocation: location)
      let fm = FileManager.default

      // A regular file occupying the directory path prevents agent creation.
      try fm.createDirectory(
        at: location.directory.deletingLastPathComponent(),
        withIntermediateDirectories: true)
      try Data().write(to: location.directory)
      settings.launchAtLogin = true
      #expect(!settings.launchAtLogin)
      settings.refreshLaunchAtLogin()
      #expect(settings.loginItemError?.contains("enable launch at login") == true)
      #expect(settings.loginItemError?.contains("LaunchAgents") == true)

      try fm.removeItem(at: location.directory)
      settings.launchAtLogin = true
      #expect(settings.launchAtLogin)
      #expect(settings.loginItemError == nil)

      // An immutable agent remains readable and active when removal fails.
      try fm.setAttributes([.immutable: true], ofItemAtPath: location.plistURL.path)
      defer { try? fm.setAttributes([.immutable: false], ofItemAtPath: location.plistURL.path) }
      settings.launchAtLogin = false
      #expect(settings.launchAtLogin)
      #expect(settings.loginItemError?.contains("disable launch at login") == true)

      try fm.setAttributes([.immutable: false], ofItemAtPath: location.plistURL.path)
      settings.launchAtLogin = false
      #expect(!settings.launchAtLogin)
      #expect(settings.loginItemError == nil)
    }
  }

  @Test
  func testDisablingRemovesFileAndIsHarmlessWhenAbsent() throws {
    try withLocation { location in
      try LoginItem.set(false, at: location)
      #expect(!LoginItem.isEnabled(at: location))
      try LoginItem.set(true, at: location)
      try LoginItem.set(false, at: location)
      #expect(!LoginItem.isEnabled(at: location))
      #expect(!FileManager.default.fileExists(atPath: location.plistURL.path))
    }
  }
}
