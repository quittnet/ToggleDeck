import Foundation
import Testing

@testable import ToggleDeck

struct HookSoundsTests {
  private let home: URL

  init() throws {
    home = FileManager.default.temporaryDirectory.appendingPathComponent(
      "toggledeck-hooks-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
  }

  private var control: HookSounds { HookSounds(environment: ["HOME": home.path]) }
  private var marker: URL { home.appendingPathComponent(".codex/notification-mute-all") }

  private func writeSettings(_ relativePath: String, _ text: String) throws {
    let file = home.appendingPathComponent(relativePath)
    try FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: file)
  }

  private func registration(_ command: String, type: String = "command") throws -> String {
    let json = ["hooks": ["Stop": [["hooks": [["type": type, "command": command]]]]]]
    let data = try JSONSerialization.data(withJSONObject: json, options: .withoutEscapingSlashes)
    return String(decoding: data, as: UTF8.self)
  }

  @Test
  func testSwitchIsOptInAndUnavailableWithoutTheHook() throws {
    defer { try? FileManager.default.removeItem(at: home) }
    let spec = try #require(Catalog.byID["muteHookSounds"])
    #expect(spec.optIn && spec.unsupportedIfUnreadable)
    #expect(spec.category == .connections && spec.unavailableNote == HookSounds.unavailableNote)
    guard case .bridge(.hookSounds) = spec.backend else {
      Issue.record("The catalog should route writes through the hook bridge.")
      return
    }
    for defaults in [
      Catalog.defaultPinned, Catalog.version26DefaultPinned, Catalog.versionTwoDefaultPinned,
    ] {
      #expect(!defaults.contains("muteHookSounds"))
    }
    #expect(control.read() == nil)
    let script = "/x/codex-spinner/notification_hook.py"
    for config in [
      #"{"env":{"HOOK_SOURCE":"codex-spinner/notification_hook.py"}}"#,
      #"{"command":"python3 '/x/codex-spinner/notification_hook.py' sound"}"#,
      "{broken JSON: \(script)",
      try registration("python3 \(script) sound", type: "prompt"),
      try registration("python3 \(script) desktop"),
      try registration("echo \(script) sound"),
      try registration("python3 other.py \(script) sound"),
      try registration("python3 \(script).old sound"),
      try registration("python3 notification_hook.py sound"),
      try registration("python3 \(script) sound").replacingOccurrences(
        of: #"{"hooks":"#, with: #"{"disableAllHooks":true,"hooks":"#, options: .anchored),
    ] {
      try writeSettings(".claude/settings.json", config)
      #expect(control.read() == nil)
      #expect(control.write(true) != nil)
      #expect(!FileManager.default.fileExists(atPath: marker.path))
    }
  }

  @Test
  func testCodexRegistrationAndAtomicMarkerRoundTrip() throws {
    defer { try? FileManager.default.removeItem(at: home) }
    let config = try registration(
      "python3 '/x/folder name/codex-spinner/notification_hook.py' sound"
    )
    .replacingOccurrences(of: "/", with: #"\/"#)
    try writeSettings(".codex/hooks.json", config)
    #expect(control.read() == false)
    #expect(control.write(true) == nil)
    #expect(try String(contentsOf: marker, encoding: .utf8) == "muted\n")
    #expect(control.read() == true)
    #expect(control.write(true) == nil && control.read() == true)
    let leftovers = try FileManager.default.contentsOfDirectory(
      atPath: marker.deletingLastPathComponent().path)
    #expect(leftovers.sorted() == ["hooks.json", "notification-mute-all"])
    #expect(control.write(false) == nil && control.read() == false)
    #expect(!FileManager.default.fileExists(atPath: marker.path))
    #expect(control.write(false) == nil && control.read() == false)
  }

  @Test
  func testClaudeRegistrationAndDirectoryAtMarker() throws {
    defer { try? FileManager.default.removeItem(at: home) }
    let config = try registration(
      #"/usr/bin/env python3 "/x/folder name/codex-spinner/notification_hook.py" sound"#
    )
    .replacingOccurrences(of: #""Stop""#, with: #""Notification""#)
    try writeSettings(".claude/settings.json", config)
    try writeSettings(".codex/hooks.json", "broken")
    #expect(control.read() == false)
    try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: true)
    let sentinel = marker.appendingPathComponent("existing")
    try Data("keep".utf8).write(to: sentinel)
    #expect(control.read() == false)
    #expect(control.write(true)?.contains("directory") == true)
    #expect(control.write(false) == nil)
    #expect(try FileManager.default.contentsOfDirectory(atPath: marker.path) == ["existing"])
    #expect(try String(contentsOf: sentinel, encoding: .utf8) == "keep")
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: marker.deletingLastPathComponent().path)
        .sorted() == ["hooks.json", "notification-mute-all"])
  }

  @Test
  func testConfiguredHomesAndEscapedDirectCommand() throws {
    defer { try? FileManager.default.removeItem(at: home) }
    let configured = HookSounds(environment: [
      "HOME": home.path, "CODEX_HOME": "~/alternate codex",
      "CLAUDE_CONFIG_DIR": home.appendingPathComponent("alternate claude").path,
    ])
    let config = try registration(
      #"exec /sample/folder\ name/codex-spinner/notification_hook.py sound"#)
    try writeSettings(".codex/hooks.json", config)
    #expect(configured.read() == nil)
    try writeSettings("alternate claude/settings.json", config)
    #expect(configured.read() == false)
    #expect(configured.write(true) == nil)
    #expect(configured.read() == true)
    #expect(control.read() == false)
    #expect(!FileManager.default.fileExists(atPath: marker.path))
    try writeSettings("alternate claude/settings.json", "{}")
    try writeSettings("alternate codex/hooks.json", config)
    #expect(configured.read() == true)
    #expect(configured.write(false) == nil && configured.read() == false)
  }

  @Test
  func testHookSwitchUsesBellIcons() throws {
    let spec = try #require(Catalog.byID["muteHookSounds"])
    #expect(spec.menuSymbol(isOn: true) == "bell.slash.fill")
    #expect(spec.menuSymbol(isOn: false) == "bell.fill")
    #expect(spec.menuSymbol == "bell.slash.fill")
  }
}
