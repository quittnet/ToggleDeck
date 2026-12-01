import Darwin
import Foundation

/// The marker shared by sessions that run the codex-spinner sound hook.
struct HookSounds: Sendable {
  static let current = HookSounds(environment: ProcessInfo.processInfo.environment)
  static let unavailableNote = "Unavailable · needs the codex-spinner sound hook"

  private let codex: URL
  private let claude: URL
  private var marker: URL { codex.appendingPathComponent("notification-mute-all") }

  init(environment: [String: String]) {
    let home =
      environment["HOME"].map { URL(fileURLWithPath: $0) }
      ?? FileManager.default.homeDirectoryForCurrentUser
    func directory(_ key: String, fallback: String) -> URL {
      guard let path = environment[key], !path.isEmpty else {
        return home.appendingPathComponent(fallback)
      }
      if path == "~" { return home }
      if path.hasPrefix("~/") { return home.appendingPathComponent(String(path.dropFirst(2))) }
      return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    }
    codex = directory("CODEX_HOME", fallback: ".codex")
    claude = directory("CLAUDE_CONFIG_DIR", fallback: ".claude")
  }

  func read() -> Bool? {
    guard hasRegistration else { return nil }
    return isRegularFile(marker)
  }

  private var hasRegistration: Bool {
    [codex.appendingPathComponent("hooks.json"), claude.appendingPathComponent("settings.json")]
      .contains { file in
        guard isRegularFile(file), let data = try? Data(contentsOf: file),
          let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          json["disableAllHooks"] as? Bool != true,
          let events = json["hooks"] as? [String: Any]
        else { return false }
        for case let groups as [[String: Any]] in events.values {
          for group in groups {
            guard let hooks = group["hooks"] as? [[String: Any]] else { continue }
            for hook in hooks where hook["type"] as? String == "command" {
              if let command = hook["command"] as? String, Self.runsSoundHook(command) {
                return true
              }
            }
          }
        }
        return false
      }
  }

  /// Inspect the executable and arguments without evaluating any configured shell text.
  private static func runsSoundHook(_ command: String) -> Bool {
    var words = shellWords(command)[...]
    if words.first == "exec" { words = words.dropFirst() }
    if let first = words.first, (first as NSString).lastPathComponent == "env" {
      words = words.dropFirst()
    }
    if let first = words.first,
      (first as NSString).lastPathComponent.wholeMatch(of: /python(?:[0-9]+(?:\.[0-9]+)*)?/) != nil
    {
      words = words.dropFirst().drop { $0 == "--" || $0.wholeMatch(of: /-[BIuO]+/) != nil }
    }
    guard let script = words.first,
      script == "codex-spinner/notification_hook.py"
        || script.hasSuffix("/codex-spinner/notification_hook.py")
    else { return false }
    return words.dropFirst().first == "sound"
  }

  /// Split a simple command line, including quoted paths and backslash-escaped spaces.
  /// Redirections and shell operators terminate the invocation being inspected.
  private static func shellWords(_ command: String) -> [String] {
    var words: [String] = []
    var word = ""
    var quote: Character?
    var escaped = false
    for ch in command {
      if escaped {
        word.append(ch)
        escaped = false
      } else if ch == "\\", quote != "'" {
        escaped = true
      } else if let delimiter = quote {
        if ch == delimiter { quote = nil } else { word.append(ch) }
      } else if ch == "\"" || ch == "'" {
        quote = ch
      } else if "|&;<>\n".contains(ch) || (ch == "#" && word.isEmpty) {
        break
      } else if ch.isWhitespace {
        if !word.isEmpty { words.append(word) }
        word = ""
      } else {
        word.append(ch)
      }
    }
    guard quote == nil, !escaped else { return [] }
    if !word.isEmpty { words.append(word) }
    return words
  }

  private func isRegularFile(_ url: URL) -> Bool {
    var info = stat()
    return stat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
  }

  /// Atomic replacement targets the marker itself. unlink cannot remove a directory,
  /// including one swapped into place by another process after the type check.
  func write(_ muted: Bool) -> String? {
    guard hasRegistration else { return Self.unavailableNote }
    if muted {
      do {
        try FileManager.default.createDirectory(at: codex, withIntermediateDirectories: true)
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: marker.path, isDirectory: &isDirectory),
          isDirectory.boolValue
        {
          return "The mute marker is a directory."
        }
        try Data("muted\n".utf8).write(to: marker, options: .atomic)
      } catch {
        return "Could not write the mute marker. \(error.localizedDescription)"
      }
    } else if isRegularFile(marker), unlink(marker.path) != 0, errno != ENOENT {
      return "Could not remove the mute marker. \(String(cString: strerror(errno)))"
    }
    return nil
  }
}
