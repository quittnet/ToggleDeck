import Foundation
import Testing

struct InstallScriptTests {
  private var root: URL {
    URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
  }

  /// Lines of code, without comments, so a comment may still name a command.
  private func commands() throws -> [String] {
    let script = try String(contentsOf: root.appendingPathComponent("install.sh"), encoding: .utf8)
    return script.split(separator: "\n").map {
      $0.trimmingCharacters(in: .whitespaces)
    }.filter { !$0.hasPrefix("#") }
  }

  private func runShell(_ script: String, _ arguments: [String] = []) throws -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/bash")
    process.arguments = ["-ec", script, "installer-test"] + arguments
    process.currentDirectoryURL = root
    process.standardOutput = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    return process.terminationStatus
  }

  private func withFixture(_ test: (URL) throws -> Void) throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try test(directory)
  }

  @Test
  func testInstallerNeverLoadsTheLoginItemIntoTheCurrentSession() throws {
    // A RunAtLoad job loaded now is started by launchd, outside LaunchServices,
    // so the app opened afterwards runs a second time.
    for line in try commands() {
      #expect(!line.contains("launchctl bootstrap"), Comment(rawValue: line))
      #expect(!line.contains("launchctl load"), Comment(rawValue: line))
      #expect(!line.contains("launchctl kickstart"), Comment(rawValue: line))
    }
  }

  @Test
  func testInstallerStartsTheAppOnceAndStillWritesTheLoginItem() throws {
    let lines = try commands()
    #expect(lines.filter { $0 == "open \"$APP\"" }.count == 1)
    let preflight = try #require(
      lines.firstIndex(of: #"validate_toggledeck_login_agent_destination "$PLIST""#))
    let stop = try #require(lines.firstIndex(of: #"bash "$SCRIPT_DIR/stop_toggle_deck.sh""#))
    #expect(preflight < stop)
    #expect(lines[..<preflight].last == #"if [ "$WITH_LOGIN_ITEM" -eq 1 ]; then"#)
    #expect(lines.contains { $0.hasPrefix("write_toggledeck_login_agent ") })
    #expect(lines.contains(#"rename_toggledeck_item "$LOGIN_DRAFT" "$PLIST" replace"#))
  }

  @Test
  func testLoginAgentPreflightRejectsDirectoryAndSymlinkWithoutChangingEither() throws {
    try withFixture { directory in
      let real = directory.appendingPathComponent("existing-directory")
      let link = directory.appendingPathComponent("com.user.toggledeck.plist")
      try FileManager.default.createDirectory(at: real, withIntermediateDirectories: false)
      try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
      for destination in [real, link] {
        let status = try runShell(
          #"source ./install_support.sh; validate_toggledeck_login_agent_destination "$1""#,
          [destination.path])
        #expect(status == 1)
      }
      #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == real.path)
      #expect(try FileManager.default.contentsOfDirectory(atPath: real.path).isEmpty)
    }
  }

  @Test
  func testLoginAgentRenamesOntoTheExactPath() throws {
    try withFixture { directory in
      let draft = directory.appendingPathComponent("draft")
      let destination = directory.appendingPathComponent("agent.plist")
      let publish = #"source ./install_support.sh; rename_toggledeck_item "$1" "$2" replace"#
      let paths = [draft.path, destination.path]
      for value in ["created", "replaced"] {
        try Data(value.utf8).write(to: draft)
        try #require(try runShell(publish, paths) == 0)
        #expect(try String(contentsOf: destination, encoding: .utf8) == value)
        #expect(!FileManager.default.fileExists(atPath: draft.path))
      }
      // The destination can become a directory after the installer checks it.
      let collision = directory.appendingPathComponent("collision")
      try FileManager.default.createDirectory(at: collision, withIntermediateDirectories: false)
      try Data("staged".utf8).write(to: draft)
      #expect(try runShell(publish, [draft.path, collision.path]) != 0)
      #expect(try FileManager.default.contentsOfDirectory(atPath: collision.path).isEmpty)
      #expect(try String(contentsOf: draft, encoding: .utf8) == "staged")
      #expect(try runShell(publish, [draft.path + "-missing", destination.path]) != 0)
      #expect(try String(contentsOf: destination, encoding: .utf8) == "replaced")

      // A late symlink can be replaced, but its target must never receive the draft.
      let link = directory.appendingPathComponent("late-link")
      try FileManager.default.createSymbolicLink(at: link, withDestinationURL: collision)
      try #require(try runShell(publish, [draft.path, link.path]) == 0)
      #expect(try String(contentsOf: link, encoding: .utf8) == "staged")
      #expect(try FileManager.default.contentsOfDirectory(atPath: collision.path).isEmpty)
    }
  }

  @Test
  func testLoginAgentRoundTripsXMLCharacters() throws {
    try withFixture { directory in
      let path = directory.appendingPathComponent("agent.plist")
      let binary = #"/Volumes/Work & Home <Dev>/"ToggleDeck""#
      let status = try runShell(
        #"source ./install_support.sh; write_toggledeck_login_agent "$1" "$2""#,
        [path.path, binary])
      try #require(status == 0)
      let data = try Data(contentsOf: path)
      let plist = try #require(
        try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
      #expect(plist["ProgramArguments"] as? [String] == [binary])
      #expect(plist["RunAtLoad"] as? Bool == true)
      #expect(plist["KeepAlive"] as? Bool == false)
    }
  }

  @Test
  func testStoppingWaitsAndReportsATimeout() throws {
    let shell = """
      reads=0
      running_reads=$1
      pgrep() {
        [ "$*" = "-u $(id -u) -x ToggleDeck" ] || exit 90
        reads=$((reads + 1))
        [ "$reads" -le "$running_reads" ]
      }
      pkill() { [ "$*" = "-u $(id -u) -x ToggleDeck" ] || exit 90; }
      sleep() { :; }
      source ./stop_toggle_deck.sh
      """
    #expect(try runShell(shell, ["3"]) == 0)
    #expect(try runShell(shell, ["200"]) == 1)
  }

  @Test
  func testProcessLookupFailurePreventsReplacement() throws {
    let status = try runShell(
      """
      pgrep() { return 3; }
      pkill() { exit 90; }
      source ./stop_toggle_deck.sh
      """)
    #expect(status == 3)
  }

  @Test
  func testBundleExchangeKeepsTheCurrentPathAndPreservesThePreviousBundle() throws {
    try withFixture { directory in
      let stage = directory.appendingPathComponent("stage")
      let app = directory.appendingPathComponent("ToggleDeck.app")
      let backups = directory.appendingPathComponent("backups")
      for bundle in [stage, app] {
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
      }
      try Data("new".utf8).write(to: stage.appendingPathComponent("version"))
      try Data("old".utf8).write(to: app.appendingPathComponent("version"))
      let arguments = [stage.path, app.path, backups.path]
      let interrupted = try runShell(
        """
        source ./install_support.sh
        rename_toggledeck_item() { exit 130; }
        publish_toggledeck_bundle "$1" "$2" "$3"
        """, arguments)
      #expect(interrupted == 130)
      let liveVersion = app.appendingPathComponent("version")
      #expect(try String(contentsOf: liveVersion, encoding: .utf8) == "old")
      let preserved = try FileManager.default.contentsOfDirectory(
        at: backups, includingPropertiesForKeys: nil)
      let backupDirectory = try #require(preserved.first)
      let stagedBackup = backupDirectory.appendingPathComponent("ToggleDeck.app")
      let stagedVersion = stagedBackup.appendingPathComponent("version")
      #expect(try String(contentsOf: stagedVersion, encoding: .utf8) == "new")

      let completed = try runShell(
        #"source ./install_support.sh; publish_toggledeck_bundle "$1" "$2" "$3""#,
        [stagedBackup.path, app.path, backups.path])
      try #require(completed == 0)
      #expect(try String(contentsOf: liveVersion, encoding: .utf8) == "new")
      let versions = try FileManager.default.contentsOfDirectory(
        at: backups, includingPropertiesForKeys: nil
      )
      .map { $0.appendingPathComponent("ToggleDeck.app/version") }
      .filter { FileManager.default.fileExists(atPath: $0.path) }
      let backupVersions = try versions.map { try String(contentsOf: $0, encoding: .utf8) }
      #expect(backupVersions == ["old"])
    }
  }
}
