import Foundation
import Testing

@testable import ToggleDeck

/// The opt-in switch for the codex-spinner sound hook's global mute marker.
struct HookSoundsTests {
  private let home: URL

  init() throws {
    home = FileManager.default.temporaryDirectory.appendingPathComponent(
      "toggledeck-hooks-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
  }

  private var marker: URL { home.appendingPathComponent(".codex/notification-mute-all") }

  /// Runs a command with this test's home in place of the real one.
  private func run(_ command: String) -> ShellResult {
    Shell.run("HOME='\(home.path)'; " + command)
  }

  private func read() -> Bool? { Parse.truthy(run(HookSounds.read)) }

  private func writeSettings(_ relativePath: String, _ text: String) throws {
    let file = home.appendingPathComponent(relativePath)
    try FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: file)
  }

  @Test
  func testSwitchIsOptInAndUnavailableWithoutTheHook() {
    defer { try? FileManager.default.removeItem(at: home) }
    let spec = Catalog.byID["muteHookSounds"]!
    #expect(spec.optIn && spec.unsupportedIfUnreadable)
    #expect(spec.category == .connections && spec.unavailableNote == HookSounds.unavailableNote)
    for defaults in [
      Catalog.defaultPinned, Catalog.version26DefaultPinned, Catalog.versionTwoDefaultPinned,
    ] {
      #expect(!defaults.contains("muteHookSounds"))
    }
    // No hook settings, or settings that name another script, leave the switch unavailable.
    #expect(run(HookSounds.read).status == 69 && read() == nil)
    try? writeSettings(
      ".claude/settings.json", #"{"command": "python3 notification_hook.py sound"}"#)
    #expect(read() == nil)
  }

  @Test
  func testMuteAndUnmuteFollowTheMarker() throws {
    defer { try? FileManager.default.removeItem(at: home) }
    try writeSettings(
      ".codex/hooks.json", #"{"command": "python3 '/x/codex-spinner/notification_hook.py' sound"}"#)
    #expect(read() == false)
    #expect(run(HookSounds.on).ok)
    #expect(try String(contentsOf: marker, encoding: .utf8) == "muted\n")
    #expect(read() == true)
    #expect(run(HookSounds.on).ok && read() == true)
    let leftovers = try FileManager.default.contentsOfDirectory(
      atPath: marker.deletingLastPathComponent().path)
    #expect(leftovers.sorted() == ["hooks.json", "notification-mute-all"])
    #expect(run(HookSounds.off).ok && read() == false)
    #expect(!FileManager.default.fileExists(atPath: marker.path))
    #expect(run(HookSounds.off).ok && read() == false)
  }

  @Test
  func testClaudeSettingsAloneEnableTheSwitchAndADirectoryIsNotAMute() throws {
    defer { try? FileManager.default.removeItem(at: home) }
    try writeSettings(
      ".claude/settings.json",
      #"{"command": "python3 \"/x/codex-spinner/notification_hook.py\" sound"}"#)
    #expect(read() == false)
    try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: true)
    #expect(read() == false)
    _ = run(HookSounds.off)
    var isDirectory: ObjCBool = false
    #expect(
      FileManager.default.fileExists(atPath: marker.path, isDirectory: &isDirectory)
        && isDirectory.boolValue)
  }

  /// Without its own icon the switch fell back to the Wi-Fi category glyph.
  @Test
  func testHookSwitchUsesBellIcons() throws {
    let spec = try #require(Catalog.all.first { $0.id == "muteHookSounds" })
    #expect(spec.menuSymbol(isOn: true) == "bell.slash.fill")
    #expect(spec.menuSymbol(isOn: false) == "bell.fill")
    #expect(spec.menuSymbol == "bell.slash.fill")
  }
}
