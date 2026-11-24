import AppKit
import Testing

@testable import ToggleDeck

@MainActor
@Suite
struct StatusItemClickTests {
  private func mouse(_ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags = []) -> NSEvent? {
    NSEvent.mouseEvent(
      with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
      context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
  }

  @Test
  func testOnlyRealSecondaryMouseClicksOpenTheContextMenu() {
    #expect(AppDelegate.isSecondaryClick(mouse(.rightMouseUp)))
    #expect(AppDelegate.isSecondaryClick(mouse(.rightMouseDown)))
    #expect(AppDelegate.isSecondaryClick(mouse(.leftMouseDown, .control)))
    #expect(!AppDelegate.isSecondaryClick(mouse(.leftMouseDown)))
    #expect(!AppDelegate.isSecondaryClick(nil), "An action with no event opens the dropdown.")

    // VoiceOver presses carry Control-Option; a key event is never a click.
    let voiceOverKey = NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: [.control, .option], timestamp: 0,
      windowNumber: 0, context: nil, characters: " ", charactersIgnoringModifiers: " ",
      isARepeat: false, keyCode: 49)
    #expect(!AppDelegate.isSecondaryClick(voiceOverKey))
  }
}
