import AppKit
import Foundation

// MARK: - Objective-C shapes for the private brightness clients
//
// CoreBrightness is not a public framework, so the classes are reached through
// the ObjC runtime. Declaring the selectors as `@objc optional` lets Swift emit
// a `respondsToSelector:` check for free, which is what keeps this from
// crashing when Apple renames something in a future macOS.

@objc private protocol BlueLightProbe {
  @objc optional func setEnabled(_ enabled: Bool) -> Bool
  @objc optional func getBlueLightStatus(_ status: UnsafeMutableRawPointer) -> Bool
  @objc optional func setMode(_ mode: Int32) -> Bool
  @objc optional func supported() -> Bool
}

@objc private protocol TrueToneProbe {
  @objc optional func isTrueToneAvailable() -> Bool
  @objc optional func isTrueToneEnabled() -> Bool
  @objc optional func setTrueToneEnabled(_ enabled: Bool) -> Bool
  @objc optional func available() -> Bool
  @objc optional func enabled() -> Bool
  @objc optional func setEnabled(_ enabled: Bool) -> Bool
}

// MARK: - Bridges

/// Toggles that need a real API or a managed child process rather than a
/// preference write.
final class Bridges: @unchecked Sendable {
  static let shared = Bridges(keepAwake: KeepAwakeController())

  /// Guards every mutable field below. Bridges is a process-wide singleton
  /// reached from the main actor (cheap reads), from TaskGroup children
  /// (refreshAll), and from detached write tasks, all of which can overlap —
  /// the 20-second auto-refresh alone can land mid-write.
  private let lock = NSRecursiveLock()

  init(keepAwake: KeepAwakeController) {
    self.keepAwake = keepAwake
    // Force the dlopen-backed clients now. As `lazy var`s they are not
    // atomic, so a first touch racing between a main-actor read and a
    // detached write could initialise twice or observe a torn pointer.
    _ = ioBluetooth
    _ = blueLightClient
    _ = trueToneClient
  }

  // MARK: Bluetooth

  private lazy var ioBluetooth: UnsafeMutableRawPointer? =
    dlopen("/System/Library/Frameworks/IOBluetooth.framework/IOBluetooth", RTLD_LAZY)

  private typealias BTGetPower = @convention(c) () -> Int32
  private typealias BTSetPower = @convention(c) (Int32) -> Void

  private var blueutilPath: String? {
    Shell.firstBinary(["/opt/homebrew/bin/blueutil", "/usr/local/bin/blueutil"])
  }

  // IOBluetooth's power-state calls reach CoreBluetooth, and CoreBluetooth
  // does not return an error when TCC is unhappy — it calls abort(). That has
  // been observed on this macOS build even with NSBluetoothAlwaysUsageDescription
  // present in the bundle, so the call is never made in-process. Instead the
  // app re-executes itself with --bt-get / --bt-set: a TCC abort then kills a
  // throwaway child, and the parent sees a non-zero exit and falls back.

  enum BluetoothCommand: Equatable {
    case get
    case set(Bool)
  }

  /// Entry point for the child process. Runs the private call directly.
  static func runBluetoothHelper(_ command: BluetoothCommand) -> Int32 {
    guard let h = dlopen("/System/Library/Frameworks/IOBluetooth.framework/IOBluetooth", RTLD_LAZY)
    else { return 2 }

    switch command {
    case .get:
      guard let sym = dlsym(h, "IOBluetoothPreferenceGetControllerPowerState") else { return 2 }
      let get = unsafeBitCast(sym, to: BTGetPower.self)
      print(get() != 0 ? "1" : "0")
      return 0
    case .set(let on):
      guard let sym = dlsym(h, "IOBluetoothPreferenceSetControllerPowerState") else { return 2 }
      let set = unsafeBitCast(sym, to: BTSetPower.self)
      set(on ? 1 : 0)
      // Give the daemon a moment to apply before the process exits.
      usleep(500_000)
      return 0
    }
  }

  private var selfExecutable: String? {
    Bundle.main.executablePath ?? CommandLine.arguments.first
  }

  private func helper(_ arguments: String) -> ShellResult? {
    guard let exe = selfExecutable else { return nil }
    return Shell.run("\(Shell.quote(exe)) \(arguments)", timeout: 8)
  }

  /// Set by the last read. Reported by `bluetoothSupported()` so a refresh
  /// never costs an extra probe.
  private var bluetoothProbe: Bool?

  private func setBluetoothProbe(_ value: Bool) {
    lock.lock()
    bluetoothProbe = value
    lock.unlock()
  }

  func bluetoothSupported() -> Bool {
    lock.lock()
    let cached = bluetoothProbe
    lock.unlock()
    if let cached { return cached }
    return bluetoothIsOn() != nil
  }

  /// Reads through system_profiler rather than IOBluetooth. The private call
  /// spends ~3.5s bringing up the CoreBluetooth coordinator and drags TCC into
  /// the read path; this costs ~150ms and neither.
  func bluetoothIsOn() -> Bool? {
    let r = Shell.run(
      "/usr/sbin/system_profiler SPBluetoothDataType 2>/dev/null | /usr/bin/awk '/^[[:space:]]*State:/{sub(/^[^:]*:/, \"\"); print; exit}'",
      timeout: 8)
    let state = Self.bluetoothState(profiler: r) {
      blueutilPath.map { Shell.run("\(Shell.quote($0)) -p", timeout: 4) }
    }
    setBluetoothProbe(state != nil)
    return state
  }

  static func bluetoothState(profiler: ShellResult, blueutil: () -> ShellResult?) -> Bool? {
    func parse(_ result: ShellResult?, on: String, off: String) -> Bool? {
      guard let result, result.ok else { return nil }
      switch result.out.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
      case on: return true
      case off: return false
      default: return nil
      }
    }
    return parse(profiler, on: "on", off: "off") ?? parse(blueutil(), on: "1", off: "0")
  }

  /// Returns nil on success, or a human-readable reason on failure.
  func setBluetooth(_ on: Bool) -> String? {
    let power = on ? 1 : 0
    return Self.changeBluetooth(
      to: on, helper: helper("--bt-set \(power)"),
      blueutil: { blueutilPath.map { Shell.run("\(Shell.quote($0)) -p \(power)", timeout: 6) } },
      readAfterChange: { Self.waitForBluetooth(on, read: self.bluetoothIsOn) })
  }

  static func changeBluetooth(
    to on: Bool, helper: ShellResult?, blueutil: () -> ShellResult?, readAfterChange: () -> Bool?
  ) -> String? {
    if helper?.ok == true, readAfterChange() == on { return nil }
    let requested = on ? "On" : "Off"
    guard let result = blueutil() else {
      return
        "Could not confirm Bluetooth turned \(requested). Use System Settings or install the optional fallback with 'brew install blueutil'."
    }
    guard result.ok else {
      return "blueutil could not turn Bluetooth \(requested). Check Bluetooth in System Settings."
    }
    guard let actual = readAfterChange() else {
      return
        "Could not read the Bluetooth state after trying blueutil. Check Bluetooth in System Settings."
    }
    if actual == on { return nil }
    return
      "Bluetooth still reads \(actual ? "On" : "Off") after trying blueutil. Check Bluetooth in System Settings."
  }

  /// The radio can take a few seconds to settle after an accepted change. One
  /// check 300ms later reported failure for a change that then landed, so poll
  /// for about 3s (each read itself costs ~150ms). Return the last reading so
  /// feedback can distinguish an opposite state from an unavailable read.
  static func waitForBluetooth(
    _ on: Bool, attempts: Int = 8,
    read: () -> Bool?,
    sleep: (UInt32) -> Void = { _ = usleep($0) }
  ) -> Bool? {
    var lastReading: Bool?
    for _ in 0..<attempts {
      sleep(300_000)
      lastReading = read()
      if lastReading == on { break }
    }
    return lastReading
  }

  // MARK: Night Shift

  private lazy var coreBrightness: UnsafeMutableRawPointer? =
    dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_LAZY)

  private lazy var blueLightClient: BlueLightProbe? = {
    _ = coreBrightness
    guard let cls = NSClassFromString("CBBlueLightClient") as? NSObject.Type else { return nil }
    return unsafeBitCast(cls.init(), to: BlueLightProbe.self)
  }()

  func nightShiftSupported() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard let c = blueLightClient else { return false }
    return c.supported?() ?? true
  }

  /// Offset of the `enabled` flag inside CBBlueLightClient's private status
  /// struct.
  ///
  /// The struct is undocumented, but the ObjC type encoding of
  /// `getBlueLightStatus:` spells its layout exactly:
  ///
  ///     ^{?=BBBi{?={?=ii}{?=ii}}QB}
  ///      │  │││ └ int mode, Schedule{Time from; Time to}, uint64 flags, BOOL available
  ///      │  ││└ sunSchedulePermitted
  ///      │  │└ enabled          <- offset 1
  ///      │  └ active            <- offset 0
  ///
  /// Confirmed against the live framework: writing setEnabled: moves byte 1
  /// and never moves byte 0, which stays 1 regardless of state. Reading byte 0
  /// is what made every "turn Night Shift off" report failure.
  ///
  /// The value is still stored rather than hardcoded so that a future macOS
  /// reordering the struct self-corrects on the next write.
  private static let defaultNightShiftOffset = 1

  private var nightShiftOffset: Int {
    get {
      let v = UserDefaults.standard.object(forKey: "nightShiftEnabledOffset") as? Int
      // Anything outside the three leading BOOLs is a stale value from an
      // earlier build; fall back rather than trust it.
      guard let v, (0...2).contains(v) else { return Self.defaultNightShiftOffset }
      return v
    }
    set { UserDefaults.standard.set(newValue, forKey: "nightShiftEnabledOffset") }
  }

  private func blueLightStatusBytes() -> [UInt8]? {
    guard let client = blueLightClient else { return nil }
    // The struct measures 40 bytes today. Over-allocating well past that is
    // cheap insurance: if a future macOS grows it, a snug buffer would be a
    // heap overwrite rather than a wrong reading.
    let size = 256
    let buf = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 8)
    defer { buf.deallocate() }
    buf.initializeMemory(as: UInt8.self, repeating: 0, count: size)
    guard client.getBlueLightStatus?(buf) == true else { return nil }
    let p = buf.assumingMemoryBound(to: UInt8.self)
    return (0..<size).map { p[$0] }
  }

  func nightShiftIsOn() -> Bool? {
    lock.lock()
    defer { lock.unlock() }
    guard let bytes = blueLightStatusBytes() else { return nil }
    return bytes[nightShiftOffset] != 0
  }

  func setNightShift(_ on: Bool) -> String? {
    // Only the write needs the lock held across it. The settle delay below does
    // not, and a refresh reads Night Shift through this same lock from the main
    // actor, so sleeping inside it stalled the UI thread for 250ms.
    lock.lock()
    guard let client = blueLightClient else {
      lock.unlock()
      return "Night Shift is not available on this Mac."
    }
    let before = blueLightStatusBytes()

    // Deliberately no setMode() call. Mode is the user's schedule choice
    // (off / custom hours / sunset to sunrise); forcing it to 0 to make the
    // switch authoritative would silently discard a schedule they set in
    // System Settings. setEnabled alone turns Night Shift on and off.
    let accepted = client.setEnabled?(on) == true
    lock.unlock()
    guard accepted else { return "Night Shift rejected the change." }

    usleep(250_000)

    lock.lock()
    defer { lock.unlock() }

    // Recalibrate against reality: the field that *changed* and now equals
    // what we wrote is `enabled`. The previous condition tested
    // `before != want` instead of `before != after`, which can hold for a
    // byte that never moved, so a constant field could never be ruled out.
    if let before, let after = blueLightStatusBytes() {
      let want: UInt8 = on ? 1 : 0
      for candidate in 0...2 where after[candidate] == want && before[candidate] != after[candidate]
      {
        nightShiftOffset = candidate
        break
      }
    }
    return nil
  }

  // MARK: True Tone

  private lazy var trueToneClient: TrueToneProbe? = {
    _ = coreBrightness
    guard let cls = NSClassFromString("CBTrueToneClient") as? NSObject.Type else { return nil }
    return unsafeBitCast(cls.init(), to: TrueToneProbe.self)
  }()

  func trueToneSupported() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard let c = trueToneClient else { return false }
    if let a = c.isTrueToneAvailable?() { return a }
    if let a = c.available?() { return a }
    return false
  }

  func trueToneIsOn() -> Bool? {
    lock.lock()
    defer { lock.unlock() }
    guard let c = trueToneClient else { return nil }
    if let e = c.isTrueToneEnabled?() { return e }
    if let e = c.enabled?() { return e }
    return nil
  }

  func setTrueTone(_ on: Bool) -> String? {
    lock.lock()
    defer { lock.unlock() }
    guard let c = trueToneClient else { return "True Tone is not available on this display." }
    if c.setTrueToneEnabled?(on) == true { return nil }
    if c.setEnabled?(on) == true { return nil }
    return "True Tone rejected the change."
  }

  // MARK: Dark Mode

  func darkModeIsOn() -> Bool {
    // Use the synchronized preference path so verification sees changes made
    // by System Events instead of an earlier in-process cached appearance.
    let raw = Prefs.read(.global("AppleInterfaceStyle")) as? String
    return raw?.caseInsensitiveCompare("Dark") == .orderedSame
  }

  func setDarkMode(_ on: Bool) -> String? {
    let script =
      "tell application \"System Events\" to tell appearance preferences to set dark mode to \(on)"
    // The first change shows the Automation consent dialog and osascript
    // waits for the answer, so allow time for the user to read and choose.
    let r = Shell.run("/usr/bin/osascript -e \(Shell.quote(script))", timeout: 120)
    return Self.darkModeError(r)
  }

  static func darkModeError(_ result: ShellResult) -> String? {
    if result.ok { return nil }
    if result.status == -2 {
      return
        "macOS did not answer in time. If an Automation prompt is open, choose Allow, then try again."
    }
    let diagnostics = result.out + "\n" + result.err
    if diagnostics.contains("-1743") || diagnostics.lowercased().contains("not allowed") {
      return
        "Grant ToggleDeck permission to control System Events under Privacy & Security → Automation."
    }
    return result.message.isEmpty ? "Appearance change failed." : result.message
  }

  // MARK: Keep Awake

  private let keepAwake: KeepAwakeController

  func shutdown() { _ = keepAwake.set(false) }

  // MARK: Dispatch

  private func supported(_ bridge: Bridge) -> Bool {
    switch bridge {
    case .hookSounds: return true  // read() already checked the registration.
    case .bluetooth: return bluetoothSupported()
    case .nightShift: return nightShiftSupported()
    case .trueTone: return trueToneSupported()
    case .caffeinate: return true
    case .darkMode: return true
    case .reduceMotion: return AccessibilitySystemSettings.read(.reduceMotion) != nil
    case .reduceTransparency: return AccessibilitySystemSettings.read(.reduceTransparency) != nil
    }
  }

  func read(_ bridge: Bridge) -> ToggleState {
    let value: Bool?
    switch bridge {
    case .hookSounds: value = HookSounds.current.read()
    case .bluetooth: value = bluetoothIsOn()
    case .nightShift: value = nightShiftIsOn()
    case .trueTone: value = trueToneIsOn()
    case .caffeinate: return keepAwake.state
    case .darkMode: value = darkModeIsOn()
    case .reduceMotion: value = AccessibilitySystemSettings.read(.reduceMotion)
    case .reduceTransparency: value = AccessibilitySystemSettings.read(.reduceTransparency)
    }
    // Read before checking support so Bluetooth can reuse the same subprocess result.
    guard let value, supported(bridge) else { return ToggleState(supported: false, stale: false) }
    return ToggleState(isOn: value, stale: false)
  }

  func write(_ bridge: Bridge, on: Bool) -> String? {
    switch bridge {
    case .hookSounds: return HookSounds.current.write(on)
    case .bluetooth: return setBluetooth(on)
    case .nightShift: return setNightShift(on)
    case .trueTone: return setTrueTone(on)
    case .caffeinate: return keepAwake.set(on)
    case .darkMode: return setDarkMode(on)
    case .reduceMotion: return AccessibilitySystemSettings.write(.reduceMotion, enabled: on)
    case .reduceTransparency:
      return AccessibilitySystemSettings.write(.reduceTransparency, enabled: on)
    }
  }
}
