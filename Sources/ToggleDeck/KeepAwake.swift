import Foundation
import IOKit.pwr_mgt

protocol PowerAssertionDriver: Sendable {
  func create(_ type: String) -> IOPMAssertionID?
  func release(_ id: IOPMAssertionID) -> Bool
}

struct NativePowerAssertionDriver: PowerAssertionDriver {
  func create(_ type: String) -> IOPMAssertionID? {
    var id: IOPMAssertionID = 0
    let result = IOPMAssertionCreateWithName(
      type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
      "ToggleDeck Keep Awake" as CFString, &id)
    return result == kIOReturnSuccess ? id : nil
  }

  func release(_ id: IOPMAssertionID) -> Bool {
    IOPMAssertionRelease(id) == kIOReturnSuccess
  }
}

/// Assertions belong to this process. macOS releases them even after a crash
/// or SIGTERM, so there is no independent caffeinate child to leave running.
final class KeepAwakeController: @unchecked Sendable {
  private static let requiredTypes = [
    kIOPMAssertionTypePreventUserIdleDisplaySleep,
    kIOPMAssertionTypePreventUserIdleSystemSleep,
  ]
  private static let partialFailure =
    "Keep Awake is partially active. Turn it off before trying again."
  private let lock = NSLock()
  private let driver: any PowerAssertionDriver
  private var assertions: [IOPMAssertionID] = []

  init(driver: any PowerAssertionDriver = NativePowerAssertionDriver()) {
    self.driver = driver
  }

  var state: ToggleState {
    lock.lock()
    defer { lock.unlock() }
    // A remaining assertion must expose Stop, but only a complete pair represents On.
    let partial = !assertions.isEmpty && assertions.count != Self.requiredTypes.count
    return ToggleState(
      isOn: !assertions.isEmpty, stale: false, canConfirmWrite: !partial,
      positionUnconfirmed: partial)
  }

  func set(_ on: Bool) -> String? {
    lock.lock()
    defer { lock.unlock() }

    if !on {
      assertions = assertions.filter { !driver.release($0) }
      return assertions.isEmpty
        ? nil : "Keep Awake is still active. Try Stop again or quit ToggleDeck."
    }
    if !assertions.isEmpty {
      return assertions.count == Self.requiredTypes.count ? nil : Self.partialFailure
    }
    for type in Self.requiredTypes {
      guard let id = driver.create(type) else {
        assertions = assertions.filter { !driver.release($0) }
        return assertions.isEmpty ? "macOS could not enable Keep Awake." : Self.partialFailure
      }
      assertions.append(id)
    }
    return nil
  }

  deinit {
    for id in assertions { _ = driver.release(id) }
  }
}
