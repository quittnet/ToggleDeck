import Testing

@testable import ToggleDeck

struct BluetoothTests {
  private let succeeded = ShellResult(status: 0, out: "")
  private let failed = ShellResult(status: 1, out: "1")

  @Test
  func validProfilerStateSkipsFallback() {
    for (value, expected) in [("On", true), (" OFF\n", false)] {
      let state = Bridges.bluetoothState(profiler: ShellResult(status: 0, out: value)) {
        Issue.record("Unnecessary blueutil read")
        return nil
      }
      #expect(state == expected)
    }
  }

  @Test
  func fallbackRequiresAnExactSuccessfulPowerReading() {
    for profiler in [failed, succeeded, ShellResult(status: 0, out: "Offline")] {
      for (value, expected) in [("0", false), ("1\n", true)] {
        #expect(
          Bridges.bluetoothState(profiler: profiler) { ShellResult(status: 0, out: value) }
            == expected)
      }
      #expect(Bridges.bluetoothState(profiler: profiler) { failed } == nil)
      #expect(Bridges.bluetoothState(profiler: profiler) { nil } == nil)
    }
  }

  @Test(arguments: ["", "unknown", "10", "0\n1"])
  func malformedBlueutilOutputCannotConfirmAnOffWrite(_ output: String) throws {
    func read() -> Bool? {
      Bridges.bluetoothState(profiler: failed) { ShellResult(status: 0, out: output) }
    }
    #expect(read() == nil)
    let error = try #require(
      Bridges.changeBluetooth(
        to: false, helper: succeeded, blueutil: { succeeded },
        readAfterChange: { Bridges.waitForBluetooth(false, read: read, sleep: { _ in }) }))
    #expect(error.contains("System Settings"))
    #expect(!error.contains("install"))
  }

  @Test(arguments: [false, true])
  func oppositeReadbackAfterBothWritesIsReported(_ requested: Bool) throws {
    var fallbackWrites = 0
    var reads = 0
    let error = try #require(
      Bridges.changeBluetooth(
        to: requested, helper: succeeded,
        blueutil: {
          fallbackWrites += 1
          return succeeded
        },
        readAfterChange: {
          reads += 1
          return Bridges.waitForBluetooth(requested, read: { !requested }, sleep: { _ in })
        }))
    #expect(fallbackWrites == 1)
    #expect(reads == 2)
    #expect(error.contains(requested ? "still reads Off" : "still reads On"))
    #expect(!error.contains("install"))
  }

  @Test
  func confirmedNativeOrFallbackWriteSucceeds() {
    let native = Bridges.changeBluetooth(
      to: false, helper: succeeded,
      blueutil: {
        Issue.record("Unnecessary blueutil write")
        return nil
      }, readAfterChange: { false })
    #expect(native == nil)
    let fallback = Bridges.changeBluetooth(
      to: true, helper: failed, blueutil: { succeeded }, readAfterChange: { true })
    #expect(fallback == nil)
  }

  @Test
  func installAdviceIsOnlyShownForMissingBlueutil() throws {
    let absent = try #require(
      Bridges.changeBluetooth(
        to: true, helper: failed, blueutil: { nil }, readAfterChange: { true }))
    #expect(absent.contains("brew install blueutil"))
    let rejected = try #require(
      Bridges.changeBluetooth(
        to: true, helper: failed, blueutil: { failed }, readAfterChange: { true }))
    #expect(rejected.contains("System Settings"))
    #expect(!rejected.contains("install"))
  }
}
