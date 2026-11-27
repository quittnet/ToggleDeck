import Foundation

/// The global mute switch of the owner's codex-spinner sound hook, which both Claude Code and Codex run.
/// While the marker file exists, the hook skips every session's sound; desktop banners still appear.
/// ToggleDeck installs none of this: the control is opt-in, and unavailable unless this Mac's hook settings
/// run that script.
enum HookSounds {
  /// The script whose hooks read the marker, as the hook settings name it.
  static let script = "codex-spinner/notification_hook.py"
  /// Shell words for the hook settings files that may run the script.
  static let settings = ["\"$HOME/.codex/hooks.json\"", "\"$HOME/.claude/settings.json\""]
  static let marker = "\"$HOME/.codex/notification-mute-all\""

  static let unavailableNote = "Unavailable · needs the codex-spinner sound hook"

  /// "true" while muted and "false" otherwise. Exit 69 when no hook settings run the script reads as
  /// unavailable. A directory at the marker path does not mute the hook, so it reads as off.
  static var read: String {
    "for f in \(settings.joined(separator: " ")); do "
      + "if /usr/bin/grep -qsF '\(script)' \"$f\"; then "
      + "if [ -f \(marker) ]; then echo true; else echo false; fi; exit 0; fi; done; exit 69"
  }

  /// Writes the marker atomically, so the hook never reads a half-written file.
  static var on: String {
    "/bin/mkdir -p \"$HOME/.codex\" && /usr/bin/printf 'muted\\n' > \"$HOME/.codex/.notification-mute-all.$$\" "
      + "&& /bin/mv -f \"$HOME/.codex/.notification-mute-all.$$\" \(marker)"
  }

  /// Removes only a file: a directory at that path is left alone.
  static var off: String { "if [ -f \(marker) ]; then /bin/rm -f \(marker); fi" }
}
