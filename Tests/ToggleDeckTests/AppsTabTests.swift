import AppKit
import Foundation
import Testing

@testable import ToggleDeck

@MainActor
final class FakeApplication: NSObject, ManagedApplication {
  let processIdentifier: pid_t
  let localizedName: String?
  let icon: NSImage? = nil
  var bundleURL: URL?
  var isTerminated = false
  var acceptsQuit = true
  var acceptsActivation = true
  var quitCount = 0
  var forceQuitCount = 0
  var activationCount = 0

  init(pid: pid_t, name: String) {
    processIdentifier = pid
    localizedName = name
  }

  func activate(options: NSApplication.ActivationOptions) -> Bool {
    activationCount += 1
    return acceptsActivation
  }

  func terminate() -> Bool {
    quitCount += 1
    return acceptsQuit
  }

  func forceTerminate() -> Bool {
    forceQuitCount += 1
    return acceptsQuit
  }
}

@MainActor
@Suite
struct AppsTabTests {
  @Test
  func testModelAndMemory() {
    _ = NSApplication.shared
    let editor = FakeApplication(pid: 100, name: "Editor")
    var running: [any ManagedApplication] = [editor]
    let model = AppDropdownModel(runningApplications: { running })
    let editorRow = model.rows[0]
    model.checkedIDs.insert(editorRow.id)

    model.quit(rows: model.selectedRows, force: false)
    #expect(editor.quitCount == 1 && editor.forceQuitCount == 0)
    #expect(
      model.rows.count == 1 && model.selectedRows.count == 1,
      "A save prompt or cancelled quit must not hide or deselect a running app.")
    #expect(
      model.status?.message.contains("save prompt") == true && model.status?.isError == false)
    model.refreshApps()
    #expect(model.rows[0].id == editorRow.id, "Refresh must preserve a live app's selection.")

    editor.acceptsQuit = false
    model.quit(rows: model.selectedRows, force: false)
    #expect(model.status?.isError == true && model.status?.message.contains("Editor") == true)
    #expect(model.rows.count == 1 && model.selectedRows.count == 1)
    model.quit(rows: model.selectedRows, force: true)
    #expect(editor.forceQuitCount == 1 && model.status?.isError == true)

    editor.isTerminated = true
    let replacement = FakeApplication(pid: 100, name: "Replacement")
    running = [replacement]
    model.refreshApps()
    #expect(
      model.rows[0].id != editorRow.id && model.checkedIDs.isEmpty,
      "A reused PID must not inherit the old app's selection.")
    model.quit(rows: [editorRow], force: true)
    #expect(
      replacement.forceQuitCount == 0 && editor.forceQuitCount == 1,
      "A stale row must never quit a replacement process.")
    #expect(!model.activate(row: editorRow) && replacement.activationCount == 0)

    let replacementRow = model.rows[0]
    model.checkedIDs.insert(replacementRow.id)
    model.quit(rows: model.selectedRows, force: true)
    #expect(
      replacement.forceQuitCount == 1 && model.status?.isError == false && model.rows.count == 1)
    replacement.isTerminated = true
    running = []
    model.refreshApps()
    #expect(model.rows.isEmpty && model.checkedIDs.isEmpty)

    let first = FakeApplication(pid: 102, name: "Same Name")
    let second = FakeApplication(pid: 101, name: "Same Name")
    running = [first, second]
    model.refreshApps()
    #expect(
      model.visibleRows.map(\.pid) == [101, 102], "Equal names need a stable tie-breaker.")

    let sample = parseMemoryMB(
      "  101 1 1024\n102\t1\t2048\n999 1 99\n101 1 nope\n103 1 -12\n104 1 nan\n105 1 inf\n",
      for: [101, 102, 103, 104, 105])
    #expect(sample.count == 2 && sample[101] == 1.048576 && sample[102] == 2.097152)
    // 201 is an app with a helper (202) and a grandchild (203). 204 is an app
    // launched by 201 and keeps its own figure. 205 belongs to no app.
    let tree = parseMemoryMB(
      "1 0 10\n201 1 1000\n202 201 2000\n203 202 3000\n204 201 500\n205 1 7000\n206 204 250\n",
      for: [201, 204, 300])
    #expect(
      tree.count == 2 && tree[201] == 6.144 && tree[204] == 0.768,
      "Helpers count toward their nearest app ancestor only.")
    let cycle = parseMemoryMB("401 402 100\n402 401 100\n", for: [403])
    #expect(cycle.isEmpty, "A parent cycle must not hang or invent an app.")
    #expect(parseMemoryMB("", for: []).isEmpty)
    #expect(fetchMemoryMB(for: []) == [:])
    #expect(memoryLabel(megabytes: nil) == "N/A")
    #expect(memoryLabel(megabytes: .infinity) == "N/A")
    #expect(memoryLabel(megabytes: 0) == "0 MB")
    #expect(memoryLabel(megabytes: 0.5) == "<1 MB")
    #expect(memoryLabel(megabytes: 999) == "999 MB")
    #expect(memoryLabel(megabytes: 1000) == "1.0 GB")

    #expect(
      AppsView.naturalListHeight(rowCount: 25) == 10 + 25 * AppTableController.rowHeight)
    #expect(!confirmForceQuit(names: []))
  }

  @Test
  func testSampleOrdersKnownMemoryFirstAndPreservesSelection() async throws {
    let apps = [
      FakeApplication(pid: 501, name: "Alpha"),
      FakeApplication(pid: 502, name: "Zulu"),
      FakeApplication(pid: 503, name: "Absent"),
      FakeApplication(pid: 504, name: "Zero"),
    ]
    let model = AppDropdownModel(
      runningApplications: { apps }, sampleMemory: { _ in [501: 101, 502: 199, 504: 0] })
    model.checkedIDs = [model.rows[0].id]
    model.start()
    defer { model.stop() }
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(2)
    while model.memoryMap.isEmpty && clock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(model.memoryMap.count == 3)
    #expect(model.visibleRows.map(\.pid) == [502, 501, 504, 503])
    #expect(model.selectedRows.map(\.pid) == [501])
  }

  @Test
  func testQuitAllExceptSelected() {
    let kept = FakeApplication(pid: 501, name: "Keep")
    let closed = FakeApplication(pid: 502, name: "Close")
    let late = FakeApplication(pid: 503, name: "Opened Later")
    var running: [any ManagedApplication] = [kept, closed]
    let model = AppDropdownModel(runningApplications: { running })
    model.quitAllExceptSelected()
    #expect(kept.quitCount == 0 && closed.quitCount == 0)
    model.checkedIDs = Set(model.rows.map(\.id))
    #expect(!model.canQuitAllExceptSelected)
    model.quitAllExceptSelected()
    #expect(kept.quitCount == 0 && closed.quitCount == 0)
    model.checkedIDs = [model.rows.first { $0.pid == kept.processIdentifier }!.id]
    running.append(late)
    model.quitAllExceptSelected()
    #expect(kept.quitCount == 0 && closed.quitCount == 1 && late.quitCount == 1)
    #expect(running.allSatisfy { ($0 as! FakeApplication).forceQuitCount == 0 })
    #expect(model.selectedRows.count == 1 && model.rows.count == 3)
    #expect(model.status?.message.contains("save prompt") == true)
    kept.isTerminated = true
    running = [closed, late]
    model.quitAllExceptSelected()
    #expect(
      closed.quitCount == 1 && late.quitCount == 1,
      "If all selected apps closed, do not turn the action into Quit All.")
  }

  @Test
  func testNativeSelection() {
    let apps = [
      FakeApplication(pid: 301, name: "A Very Long Application Name That Must Remain Accessible"),
      FakeApplication(pid: 302, name: "Notes"),
      FakeApplication(pid: 303, name: "Safari"),
    ]
    let rows = apps.map { AppRow(application: $0) }
    let controller = AppTableController()
    let table = controller.tableView
    var selectionChanges: [Set<UUID>] = []
    var opened: [UUID] = []
    var dispatched: [(AppAction, [UUID])] = []
    var closed = false
    controller.onSelectionChanged = { selectionChanges.append($0) }
    controller.onOpen = { opened.append($0.id) }
    controller.onAction = { dispatched.append(($0, $1.map(\.id))) }
    table.onClose = { closed = true }
    controller.update(rows: rows, memory: [:], selectedIDs: [], isEnabled: true)
    #expect(selectionChanges.isEmpty)

    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 360, height: 200), styleMask: [.borderless],
      backing: .buffered, defer: false)
    window.contentView = controller.scrollView
    #expect(window.firstResponder === table)
    table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
    #expect(
      selectionChanges.last == [rows[0].id] && opened.isEmpty,
      "Selecting a row must not activate its application.")
    table.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: true)
    let selected: Set<UUID> = [rows[0].id, rows[2].id]
    #expect(selectionChanges.last == selected)

    let previousChanges = selectionChanges.count
    let reordered = [rows[2], rows[0], rows[1]]
    controller.update(rows: reordered, memory: [303: 1200], selectedIDs: selected, isEnabled: true)
    #expect(table.selectedRowIndexes == IndexSet([0, 1]))
    #expect(Set(controller.selectedRows.map(\.id)) == selected)
    #expect(
      selectionChanges.count == previousChanges,
      "Reconciliation must not feed a stale row-index selection back into the model.")
    let cell = controller.tableView(table, viewFor: table.tableColumns[0], row: 1) as! AppTableCell
    #expect(
      cell.textField?.stringValue == apps[0].localizedName && cell.toolTip == apps[0].localizedName)

    let focus = AppsFocusSentinel()
    controller.scrollView.addSubview(focus)
    #expect(window.makeFirstResponder(focus))
    controller.update(rows: reordered, memory: [303: 1300], selectedIDs: selected, isEnabled: true)
    #expect(
      window.firstResponder === focus && selectionChanges.count == previousChanges,
      "A memory refresh must preserve keyboard focus and selected identities.")

    table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
    let menu = table.menu!
    controller.menuWillOpen(menu)
    controller.update(rows: rows, memory: [:], selectedIDs: [rows[1].id], isEnabled: true)
    let forceItem = menu.items.first { $0.title == AppAction.forceQuit.title }!
    #expect(NSApp.sendAction(forceItem.action!, to: forceItem.target, from: forceItem))
    #expect(
      dispatched.count == 1 && dispatched[0].0 == .forceQuit && dispatched[0].1 == [rows[0].id],
      "An open menu must keep its original targets when the table refreshes.")

    let returnKey = keyEvent(code: 36, characters: "\r")
    table.keyDown(with: returnKey)
    #expect(opened == [rows[1].id])
    let selectAll = keyEvent(code: 0, characters: "a", modifiers: .command)
    #expect(table.performKeyEquivalent(with: selectAll))
    #expect(Set(controller.selectedRows.map(\.id)) == Set(rows.map(\.id)))
    table.keyDown(with: returnKey)
    #expect(opened.count == 1, "Return should only activate a single selected app.")
    table.keyDown(with: keyEvent(code: 53, characters: "\u{1b}"))
    #expect(closed)

    controller.update(rows: [rows[2]], memory: [:], selectedIDs: [rows[2].id], isEnabled: false)
    table.keyDown(with: returnKey)
    #expect(opened.count == 1 && !table.isEnabled)
    controller.update(rows: [], memory: [:], selectedIDs: [], isEnabled: true)
    #expect(table.numberOfRows == 0 && controller.selectedRows.isEmpty)
  }

  func keyEvent(code: UInt16, characters: String, modifiers: NSEvent.ModifierFlags = [])
    -> NSEvent
  {
    NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
      windowNumber: 0, context: nil, characters: characters,
      charactersIgnoringModifiers: characters,
      isARepeat: false, keyCode: code)!
  }

  @Test
  func testActionConfirmation() {
    let app = FakeApplication(pid: 400, name: "Editor")
    let model = AppDropdownModel(runningApplications: { [app] })
    var confirmations = 0
    let cancel: ([String], Bool) -> Bool = { names, _ in
      #expect(names == ["Editor"])
      confirmations += 1
      return false
    }
    performAppAction(.forceQuit, rows: model.rows, model: model, confirm: cancel)
    let restart = performAppAction(.restart, rows: model.rows, model: model, confirm: cancel)
    #expect(confirmations == 2 && app.forceQuitCount == 0 && restart == nil)
    performAppAction(.quit, rows: model.rows, model: model, confirm: cancel)
    #expect(
      app.quitCount == 1 && confirmations == 2,
      "A normal Quit should let the application handle its own save confirmation.")
    performAppAction(.forceQuit, rows: [], model: model, confirm: cancel)
    #expect(confirmations == 2)
    performAppAction(.forceQuit, rows: model.rows, model: model) { names, restart in
      #expect(names == ["Editor"] && !restart)
      return true
    }
    #expect(app.forceQuitCount == 1)
  }

  @Test
  func testDismissedRestartDoesNotReselectAppAfterTimeout() async {
    let app = FakeApplication(pid: 211, name: "Stuck App")
    app.bundleURL = URL(fileURLWithPath: "/Applications/Stuck.app")
    let model = AppDropdownModel(
      runningApplications: { [app] },
      reopenApplication: { _ in Issue.record("An app that did not exit must not reopen.") })
    model.checkedIDs = Set(model.rows.map(\.id))
    let restart = Task {
      await model.restart(rows: model.selectedRows, exitTimeout: .milliseconds(100))
    }
    while app.forceQuitCount == 0 { await Task.yield() }
    model.stop()
    await restart.value
    #expect(model.status?.message.contains("did not exit") == true)
    #expect(model.checkedIDs.isEmpty)
    #expect(model.rows.map(\.pid) == [211])
  }

  @Test
  func testRestart() async {
    let editor = FakeApplication(pid: 200, name: "Editor")
    let secondEditor = FakeApplication(pid: 201, name: "Editor")
    let stuck = FakeApplication(pid: 202, name: "Stuck App")
    let unbundled = FakeApplication(pid: 203, name: "Unbundled App")
    let refusing = FakeApplication(pid: 204, name: "Refusing App")
    let editorURL = URL(fileURLWithPath: "/Applications/Editor.app")
    editor.bundleURL = editorURL
    secondEditor.bundleURL = editorURL
    stuck.bundleURL = URL(fileURLWithPath: "/Applications/Stuck.app")
    refusing.bundleURL = URL(fileURLWithPath: "/Applications/Refusing.app")
    refusing.acceptsQuit = false

    var opened: [URL] = []
    var failToOpen = false
    let model = AppDropdownModel(
      runningApplications: { [editor, secondEditor, stuck, unbundled, refusing] },
      reopenApplication: { url in
        #expect(editor.isTerminated && secondEditor.isTerminated)
        if failToOpen { throw CocoaError(.fileNoSuchFile) }
        opened.append(url)
      }
    )
    let editorRows = Array(model.rows.prefix(2))
    let restart = Task { await model.restart(rows: editorRows) }
    while editor.forceQuitCount == 0 { await Task.yield() }
    #expect(model.isRestarting && opened.isEmpty && secondEditor.forceQuitCount == 1)
    model.stop()
    await model.restart(rows: editorRows)
    #expect(editor.forceQuitCount == 1 && secondEditor.forceQuitCount == 1)
    editor.isTerminated = true
    secondEditor.isTerminated = true
    await restart.value
    #expect(opened == [editorURL] && model.status?.isError == false && !model.isRestarting)

    await model.restart(rows: model.rows, exitTimeout: .zero)
    #expect(stuck.forceQuitCount == 1 && refusing.forceQuitCount == 1)
    #expect(unbundled.forceQuitCount == 0 && opened == [editorURL])
    #expect(model.status?.isError == true && !model.isRestarting)
    #expect(model.status?.message.contains("did not exit") == true)
    #expect(model.status?.message.contains("app bundle") == true)
    #expect(model.status?.message.contains("Could not force quit") == true)

    editor.isTerminated = false
    failToOpen = true
    model.refreshApps()
    let relaunch = Task { await model.restart(rows: [model.rows[0]]) }
    while editor.forceQuitCount == 1 { await Task.yield() }
    editor.isTerminated = true
    await relaunch.value
    #expect(model.status?.message.contains("Could not reopen Editor") == true)
  }
}

@MainActor
final class AppsFocusSentinel: NSView {
  override var acceptsFirstResponder: Bool { true }
}

@MainActor
@Suite
struct DeckTabTests {
  @Test
  func testTabIsRememberedAcrossLaunches() {
    let suite = "com.user.toggledeck.tests.\(UUID().uuidString)"
    let store = UserDefaults(suiteName: suite)!
    defer { store.removePersistentDomain(forName: suite) }
    #expect(DeckTabState(store: store).tab == .switches)
    DeckTabState(store: store).tab = .apps
    #expect(DeckTabState(store: store).tab == .apps)
    #expect(DeckTabState(store: store).switchesWidth == AppsView.minimumWidth)
    DeckTabState(store: store).switchesWidth = 708
    #expect(DeckTabState(store: store).switchesWidth == 708)
    store.set("retired", forKey: DeckTabState.defaultsKey)
    #expect(DeckTabState(store: store).tab == .switches)
  }
}
