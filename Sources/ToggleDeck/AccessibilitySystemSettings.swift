import AppKit
import CoreFoundation
import Darwin

struct PointerSettings: Equatable, Sendable {
  let scale: Double
  let shakeToFind: Bool

  static let standard = PointerSettings(scale: 1, shakeToFind: true)
  static let supportedScale = 1.0...4.0
  static func isValidScale(_ value: Double) -> Bool {
    value.isFinite && supportedScale.contains(value)
  }

  var isValid: Bool { Self.isValidScale(scale) }
  var percentLabel: String { "\(Int((scale * 100).rounded()))%" }

  func matches(_ other: PointerSettings) -> Bool {
    abs(scale - other.scale) <= 0.0001 && shakeToFind == other.shakeToFind
  }
}

/// An edit carries only the field the user changed.
enum PointerChange: Sendable {
  case scale(Double)
  case shakeToFind(Bool)

  var isValid: Bool {
    switch self {
    case .scale(let scale): return PointerSettings.isValidScale(scale)
    case .shakeToFind: return true
    }
  }

  func applying(to settings: PointerSettings) -> PointerSettings {
    switch self {
    case .scale(let value): return PointerSettings(scale: value, shakeToFind: settings.shakeToFind)
    case .shakeToFind(let value): return PointerSettings(scale: settings.scale, shakeToFind: value)
    }
  }

  func matches(_ settings: PointerSettings) -> Bool {
    switch self {
    case .scale(let value): return abs(settings.scale - value) <= 0.0001
    case .shakeToFind(let value): return settings.shakeToFind == value
    }
  }
}

enum AccessibilitySettingKind: Sendable {
  case reduceMotion
  case reduceTransparency
  case shakePointer
}

/// Guarded native settings functions used by Apple's Accessibility pane.
/// Writes require both saved preference and actual system-state confirmation.
enum AccessibilitySystemSettings {
  private static let lock = NSRecursiveLock()
  private static let api = API()
  private static var domain: CFString { "com.apple.universalaccess" as CFString }

  // Protected preference writes can first require an asynchronous macOS
  // approval retry. Give that write time to finish before restoring the old
  // value, and keep flushing pending changes while checking the saved plist.
  private static let verificationAttempts = 200

  private static let saveError =
    "macOS could not save this accessibility setting. Enable Full Disk Access for the current ToggleDeck app, then quit and reopen it. You can also change it in Accessibility Display settings."

  static func read(_ kind: AccessibilitySettingKind) -> Bool? {
    lock.lock()
    defer { lock.unlock() }
    guard let api, api.setter(for: kind) != nil else { return nil }
    _ = synchronize(kind)
    return current(kind, using: api)
  }

  static func write(_ kind: AccessibilitySettingKind, enabled: Bool) -> String? {
    lock.lock()
    defer { lock.unlock() }
    if kind == .shakePointer { _ = synchronize(kind) }
    guard let api, let setter = api.setter(for: kind),
      let previous = current(kind, using: api)
    else { return "This control is unavailable. Open Accessibility Display settings." }
    if previous == enabled,
      kind != .shakePointer || savedBooleanMatches(kind, enabled: enabled)
    {
      return nil
    }
    guard canReadSavedPreferences(for: kind) else { return saveError }
    setter(enabled ? 1 : 0)
    guard synchronize(kind) else {
      return failure(saveError, restored: restore(kind, previous: previous, using: api))
    }
    for attempt in 0..<verificationAttempts {
      if attempt > 0 { _ = synchronize(kind) }
      if current(kind, using: api) == enabled, savedBooleanMatches(kind, enabled: enabled) {
        return nil
      }
      if attempt + 1 < verificationAttempts { usleep(50_000) }
    }
    return failure(saveError, restored: restore(kind, previous: previous, using: api))
  }

  static func readPointer() -> PointerSettings? {
    lock.lock()
    defer { lock.unlock() }
    guard let api, api.hasPointerControls else { return nil }
    _ = synchronizeScale()
    _ = synchronize(.shakePointer)
    return currentPointer(using: api)
  }

  static func writePointer(_ change: PointerChange) -> String? {
    switch change {
    case .shakeToFind(let enabled):
      return write(.shakePointer, enabled: enabled)
    case .scale(let scale):
      guard change.isValid else { return "Choose a pointer size between 100% and 400%." }
      lock.lock()
      defer { lock.unlock() }
      _ = synchronizeScale()
      guard let api, let setter = api.setScale, let previous = currentScale(using: api) else {
        return "Pointer size is unavailable. Open Pointer Settings to change it."
      }
      // A rejected preference write can leave WindowServer at the chosen size.
      // A retry is complete only when that value is also saved on disk.
      if abs(previous - scale) <= 0.0001, savedScaleMatches(scale) { return nil }
      guard (try? PersistedAccessibilityPreferences.load(domain: .universalAccess)) != nil else {
        return saveError
      }
      guard saveScale(scale, setter: setter, using: api) else {
        return failure(saveError, restored: saveScale(previous, setter: setter, using: api))
      }
      return nil
    }
  }

  private static func current(_ kind: AccessibilitySettingKind, using api: API) -> Bool? {
    switch kind {
    case .reduceMotion: return NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    case .reduceTransparency: return NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
    case .shakePointer:
      guard api.connection() != 0, let getter = api.getShake else { return nil }
      return getter() != 0
    }
  }

  private static func currentPointer(using api: API) -> PointerSettings? {
    guard let scale = currentScale(using: api), let getShake = api.getShake else { return nil }
    return PointerSettings(scale: scale, shakeToFind: getShake() != 0)
  }

  private static func currentScale(using api: API) -> Double? {
    let connection = api.connection()
    guard connection != 0, let getter = api.getLiveScale else { return nil }
    var scale: Float = 0
    guard getter(connection, &scale) == 0, PointerSettings.isValidScale(Double(scale))
    else { return nil }
    return Double(scale)
  }

  // CFPreferences can retain an optimistic in-process value after macOS rejects
  // a protected write. Read the saved plist independently before reporting success.
  private static func savedScaleMatches(_ requested: Double) -> Bool {
    guard let saved = try? PersistedAccessibilityPreferences.load(domain: .universalAccess) else {
      return false
    }
    return saved.scaleMatches(requested)
  }

  private static func savedBooleanMatches(_ kind: AccessibilitySettingKind, enabled: Bool) -> Bool {
    let domain: PersistedAccessibilityPreferences.Domain
    let key: String
    let expected: Bool
    switch kind {
    case .reduceMotion:
      domain = .universalAccess
      key = "reduceMotion"
      expected = enabled
    case .reduceTransparency:
      domain = .universalAccess
      key = "reduceTransparency"
      expected = enabled
    case .shakePointer:
      // SkyLight stores the inverse flag in the user's global preferences.
      domain = .global
      key = "CGDisableCursorLocationMagnification"
      expected = !enabled
    }
    guard let saved = try? PersistedAccessibilityPreferences.load(domain: domain) else {
      return false
    }
    return saved.booleanMatches(key: key, expected: expected, default: false)
  }

  private static func canReadSavedPreferences(for kind: AccessibilitySettingKind) -> Bool {
    let domain: PersistedAccessibilityPreferences.Domain =
      kind == .shakePointer ? .global : .universalAccess
    return (try? PersistedAccessibilityPreferences.load(domain: domain)) != nil
  }

  private static func synchronize(_ kind: AccessibilitySettingKind) -> Bool {
    switch kind {
    case .reduceMotion, .reduceTransparency: return CFPreferencesAppSynchronize(domain)
    case .shakePointer:
      return CFPreferencesSynchronize(
        kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }
  }

  private static func synchronizeScale() -> Bool {
    CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
  }

  private static func failure(_ message: String, restored: Bool) -> String {
    restored
      ? message
      : message
        + " The previous setting could not be confirmed as restored. Check Accessibility Display settings."
  }

  private static func restore(
    _ kind: AccessibilitySettingKind, previous: Bool, using api: API
  ) -> Bool {
    api.setter(for: kind)?(previous ? 1 : 0)
    var saved = synchronize(kind)
    for attempt in 0..<verificationAttempts {
      if attempt > 0 { saved = synchronize(kind) }
      if saved, current(kind, using: api) == previous,
        savedBooleanMatches(kind, enabled: previous)
      {
        return true
      }
      if attempt + 1 < verificationAttempts { usleep(50_000) }
    }
    return false
  }

  private static func saveScale(_ scale: Double, setter: API.SetScale, using api: API) -> Bool {
    setter(scale)
    // UACursorSetScale updates WindowServer but can skip saving when its cache
    // already contains the requested size. Confirm the native and on-disk values.
    CFPreferencesSetValue(
      "mouseDriverCursorSize" as CFString, NSNumber(value: scale), domain,
      kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    for attempt in 0..<verificationAttempts {
      if synchronizeScale(), let actual = currentScale(using: api),
        abs(actual - scale) <= 0.0001, savedScaleMatches(scale)
      {
        return true
      }
      if attempt + 1 < verificationAttempts { usleep(50_000) }
    }
    return false
  }

  private final class API: @unchecked Sendable {
    typealias GetBoolean = @convention(c) () -> UInt8
    typealias SetBoolean = @convention(c) (UInt8) -> Void
    typealias SetScale = @convention(c) (Double) -> Void
    typealias GetConnection = @convention(c) () -> UInt32
    typealias GetLiveScale = @convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32

    let setMotion: SetBoolean?
    let setTransparency: SetBoolean?
    let getShake: GetBoolean?
    let setShake: SetBoolean?
    let setScale: SetScale?
    let getConnection: GetConnection?
    let getLiveScale: GetLiveScale?

    var hasPointerControls: Bool {
      getShake != nil && setShake != nil && setScale != nil
        && getConnection != nil && getLiveScale != nil
    }

    init?() {
      let services = dlopen(
        "/System/Library/Frameworks/ApplicationServices.framework/Versions/A/Frameworks/HIServices.framework/HIServices",
        RTLD_LAZY | RTLD_LOCAL)
      let access = dlopen(
        "/System/Library/PrivateFrameworks/UniversalAccess.framework/UniversalAccess",
        RTLD_LAZY | RTLD_LOCAL)
      let graphics = dlopen(
        "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY | RTLD_LOCAL)
      guard services != nil || access != nil else { return nil }
      setMotion = Self.function(services, "_AXInterfaceSetReduceMotionEnabled", SetBoolean.self)
      setTransparency = Self.function(
        services, "_AXInterfaceSetReduceTransparencyEnabled", SetBoolean.self)
      getShake = Self.function(access, "UAFindMyCursorIsEnabled", GetBoolean.self)
      setShake = Self.function(access, "UAFindMyCursorSetEnabled", SetBoolean.self)
      setScale = Self.function(access, "UACursorSetScale", SetScale.self)
      getConnection = Self.function(graphics, "SLSMainConnectionID", GetConnection.self)
      getLiveScale = Self.function(graphics, "SLSGetCursorScale", GetLiveScale.self)
      // Keep framework handles loaded for the lifetime of these function pointers.
    }

    func connection() -> UInt32 { getConnection?() ?? 0 }

    func setter(for kind: AccessibilitySettingKind) -> SetBoolean? {
      switch kind {
      case .reduceMotion: return setMotion
      case .reduceTransparency: return setTransparency
      case .shakePointer: return setShake
      }
    }

    private static func function<T>(
      _ handle: UnsafeMutableRawPointer?, _ name: String, _ type: T.Type
    ) -> T? {
      guard let handle, let pointer = dlsym(handle, name) else { return nil }
      return unsafeBitCast(pointer, to: type)
    }
  }
}
