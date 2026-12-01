import Foundation
import SwiftUI

/// Owns the live state of every catalog entry: reads it, writes it, and verifies
/// that the write actually landed.
///
/// Verification is not optional politeness. Several domains (universalaccess,
/// Safari, TimeMachine) accept a `defaults write` and silently discard it unless
/// the app holds Full Disk Access, so the only honest way to report success is
/// to read the value back.
@MainActor
final class ToggleEngine: ObservableObject {
  static let shared = ToggleEngine(
    prepareMute: { await Task.detached { AudioSystem.prepareMute() }.value })

  @Published private(set) var states: [String: ToggleState] = [:]
  @Published private(set) var isRefreshing = false
  /// Most recent failure, surfaced as a banner.
  @Published var banner: String? {
    didSet {
      bannerSource = nil
      bannerRevision += 1
    }
  }

  private enum BannerSource: Equatable {
    case control(String)
    case scene(UUID)
  }

  private var bannerSource: BannerSource?
  private(set) var bannerRevision: UInt64 = 0

  private func showBanner(_ message: String, source: BannerSource) {
    banner = message
    bannerSource = source
  }

  /// Updates a scene's summary without replacing feedback published during its apply.
  func reportSceneResult(_ message: String?, for sceneID: UUID, since revision: UInt64) {
    if let message {
      guard banner == nil || bannerRevision == revision else { return }
      showBanner(message, source: .scene(sceneID))
    } else if bannerSource == .scene(sceneID), bannerRevision == revision {
      banner = nil
    }
  }

  private var pendingRestarts: Set<Service> = []
  private var restartWorkItem: DispatchWorkItem?
  /// Bumped on every scheduled restart so a superseded work item can tell it has
  /// been replaced and do nothing.
  private var restartGeneration = 0
  @Published private(set) var lastRefreshed: Date?
  @Published private(set) var keepAwakeUntil: Date?

  typealias Reader = @Sendable (ToggleSpec, Bool) async -> ToggleState
  typealias Writer = @Sendable (ToggleSpec, Bool) async -> String?
  private let isPreview: Bool
  private let reader: Reader?
  private let writer: Writer?
  private let verificationDelay: UInt64
  /// Advances when a read starts and when a write starts or finishes.
  private var revisions: [String: UInt64] = [:]
  /// Value the user last asked for. A later read that matches it retires the failure.
  private var requested: [String: Bool] = [:]
  /// Explicit Refresh can clear an existing failure on a read started after this revision.
  private var clearErrorAfterRevision: [String: UInt64] = [:]
  private let sleepForAwakeDuration: @Sendable (Duration) async throws -> Void
  private var awakeTask: Task<Void, Never>?
  /// Set when an explicit Refresh arrives while another pass is running.
  private var pendingExplicitRefresh = false

  init(
    preview: Bool = false, reader: Reader? = nil, writer: Writer? = nil,
    verificationDelay: UInt64 = 350_000_000, prepareMute: MuteReader? = nil,
    sleepForAwakeDuration: @escaping @Sendable (Duration) async throws -> Void = {
      try await Task.sleep(for: $0)
    }
  ) {
    self.prepareMute = prepareMute
    self.reader = reader
    self.writer = writer
    self.verificationDelay = verificationDelay
    self.sleepForAwakeDuration = sleepForAwakeDuration
    isPreview = preview
    for spec in Catalog.all {
      states[spec.id] =
        preview
        ? ToggleState(
          isOn: spec.systemDefault || ["wifi", "bluetooth", "nightShift"].contains(spec.id),
          stale: false)
        : ToggleState()
    }
  }

  /// A separate in-memory model for interaction tests. No system reads or writes.
  static func preview(states: [String: ToggleState] = [:], awakeUntil: Date? = nil) -> ToggleEngine
  {
    let engine = ToggleEngine(preview: true)
    engine.states.merge(states) { _, value in value }
    engine.keepAwakeUntil = awakeUntil
    return engine
  }

  func state(_ id: String) -> ToggleState { states[id] ?? ToggleState() }

  // MARK: - Mute Sound

  typealias MuteReader = @Sendable () async -> AudioMuteTarget?
  private let prepareMute: MuteReader?
  private var muteToggleInProgress = false
  private var pendingMuteRefresh = false

  /// The control supplies the selected position. A fresh read reconciles the
  /// displayed state if the output changed before its notification arrived.
  func setFromControl(_ id: String, on: Bool) async {
    guard id == "muteOutput", !isPreview else {
      await set(id, on: on)
      return
    }
    guard !muteToggleInProgress, !state(id).busy else { return }
    muteToggleInProgress = true
    defer { muteToggleInProgress = false }
    // Retry once if an overlapping refresh supersedes the click's read.
    for _ in 0..<2 {
      guard !Task.isCancelled, !state(id).busy else { return }
      if let prepareMute {
        let revision = beginRead(id)
        if let target = await prepareMute() {
          let live = ToggleState(isOn: target.isMuted, stale: false)
          guard storeRead(id, live, startedAt: revision) else { continue }
          guard !Task.isCancelled, target.isMuted != on else { return }
          await set(id, on: on, using: { _, value in await target.setMuted(value) })
          if state(id).error != nil { await refreshMuteOutput() }
          return
        }
      }
      // Some outputs support the catalog's software mute without exposing
      // writable HAL mute properties. Refresh that control before writing it.
      guard await refresh(id, clearError: false) else { continue }
      let current = state(id)
      guard !Task.isCancelled, current.supported, !current.stale, !current.busy, current.isOn != on
      else { return }
      await set(id, on: on)
      return
    }
  }

  func refreshMuteOutput() async {
    guard !isPreview else { return }
    if state("muteOutput").busy {
      pendingMuteRefresh = true
    } else {
      await refresh("muteOutput", clearError: false)
    }
  }

  private func finishMuteWrite() {
    guard pendingMuteRefresh else { return }
    pendingMuteRefresh = false
    Task { await refreshMuteOutput() }
  }

  // MARK: - Reading

  /// Reads one spec off the main actor. Pure with respect to app state.
  nonisolated static func read(
    _ spec: ToggleSpec, verifyingWrite: Bool = false,
    runShell: (String) -> ShellResult = { Shell.run($0, timeout: 5) }
  ) -> ToggleState {
    var st = ToggleState()
    st.stale = false

    switch spec.backend {
    case .defaults(let b):
      let value = Prefs.readBool(b, verifyingWrite: verifyingWrite)
      st.isOn = value ?? spec.systemDefault
      if verifyingWrite && value == nil { st.supported = false }

    case .multiDefaults(let backings):
      guard !backings.isEmpty else {
        st.supported = false
        return st
      }
      let values = backings.map { Prefs.readBool($0, verifyingWrite: verifyingWrite) }
      st.isOn = values[0] ?? spec.systemDefault
      if verifyingWrite && values.contains(where: { $0 == nil || $0 != st.isOn }) {
        st.supported = false
      }

    case .desktopIcons:
      return DesktopIcons.read(using: runShell)

    case .shell(let readCmd, _, _, _):
      return shellState(spec, result: runShell(readCmd), verifyingWrite: verifyingWrite)

    case .bridge(let bridge):
      // Read first, then ask about support: the Bluetooth bridge answers
      // both from a single subprocess, and asking the other way round
      // would spawn it twice.
      let bridges = Bridges.shared
      if let v = bridges.read(bridge), bridges.supported(bridge) {
        st.isOn = v
      } else {
        st.supported = false
      }
    }
    return st
  }

  /// Turns a shell-backed spec's read output into a state. Kept apart from
  /// `read` so the decision can be tested without running the command.
  nonisolated static func shellState(
    _ spec: ToggleSpec, result r: ShellResult, verifyingWrite: Bool = false
  ) -> ToggleState {
    var st = ToggleState()
    st.stale = false
    guard case .shell(let readCmd, _, _, let parse) = spec.backend else {
      st.supported = false
      return st
    }
    let parsed = (parse ?? Parse.truthy)(r)
    if let parsed {
      st.isOn = parsed
    } else if !verifyingWrite && !spec.unsupportedIfUnreadable
      && Self.isMissingPreference(command: readCmd, result: r)
    {
      st.isOn = spec.systemDefault
    } else if verifyingWrite || spec.unsupportedIfUnreadable || !r.ok {
      // -1 launch failure, -2 timeout: the command never produced an answer.
      st.supported = false
      st.isOn = spec.systemDefault
    } else {
      st.isOn = spec.systemDefault
    }
    return st
  }

  /// An absent defaults key is the documented system default, not missing hardware.
  /// Shares `Prefs.isMissingKeyError` so both paths accept every wording macOS
  /// has used for it, including the current "Could not find key".
  nonisolated static func isMissingPreference(command: String, result: ShellResult) -> Bool {
    command.hasPrefix("/usr/bin/defaults read ") && Prefs.isMissingKeyError(result)
  }

  /// True when the spec's read touches only in-process CFPreferences and can
  /// therefore run synchronously without measurable cost.
  private nonisolated static func isCheapRead(_ spec: ToggleSpec) -> Bool {
    switch spec.backend {
    case .defaults, .multiDefaults: return true
    case .bridge: return false
    case .shell, .desktopIcons: return false
    }
  }

  private func beginRead(_ id: String) -> UInt64 {
    revisions[id, default: 0] += 1
    return revisions[id, default: 0]
  }

  /// `clearError` lets a subsequent read dismiss existing failures after an explicit Refresh.
  func refreshAll(clearError: Bool = false) async {
    if clearError, case .scene = bannerSource { banner = nil }
    guard !isPreview else { return }
    if clearError {
      for (id, state) in states where state.error != nil {
        clearErrorAfterRevision[id] = revisions[id, default: 0]
      }
    }
    guard !isRefreshing else {
      // An explicit Refresh pressed while the dropdown's automatic pass is
      // still waiting on Bluetooth requests a new read of every control.
      // Repeated presses coalesce into one follow-up pass.
      if clearError { pendingExplicitRefresh = true }
      return
    }
    // Held across the follow-up pass too, so the spinner does not blink off
    // between the two.
    isRefreshing = true
    defer { isRefreshing = false }
    repeat {
      pendingExplicitRefresh = false
      await refreshPass()
    } while pendingExplicitRefresh
  }

  private func refreshPass() async {
    let cheap = reader == nil ? Catalog.all.filter { Self.isCheapRead($0) } : []
    let costly = Catalog.all.filter { spec in !cheap.contains { $0.id == spec.id } }

    for spec in cheap where !state(spec.id).busy {
      let revision = beginRead(spec.id)
      let value = Self.read(spec)
      storeRead(spec.id, value, startedAt: revision)
    }

    let reader = self.reader
    await withTaskGroup(of: (String, UInt64, ToggleState).self) { group in
      for spec in costly where !state(spec.id).busy {
        let revision = beginRead(spec.id)
        group.addTask {
          let value: ToggleState
          if let reader { value = await reader(spec, false) } else { value = Self.read(spec) }
          return (spec.id, revision, value)
        }
      }
      // Paint each result immediately. Bluetooth or a slow script must not
      // hold every other control in its initial loading state.
      for await (id, revision, value) in group {
        storeRead(id, value, startedAt: revision)
      }
    }
    lastRefreshed = Date()
  }

  @discardableResult
  func refresh(_ id: String, clearError: Bool = true) async -> Bool {
    guard let spec = Catalog.byID[id], !state(id).busy else { return false }
    if isPreview { return true }
    if clearError, state(id).error != nil {
      clearErrorAfterRevision[id] = revisions[id, default: 0]
    }
    let revision = beginRead(id)
    let reader = self.reader
    let value: ToggleState
    if let reader {
      value = await reader(spec, false)
    } else {
      value = await Task.detached { Self.read(spec) }.value
    }
    return storeRead(id, value, startedAt: revision)
  }

  /// Keeps a failed write visible until Refresh, or until the read matches it.
  @discardableResult
  private func storeRead(_ id: String, _ value: ToggleState, startedAt revision: UInt64) -> Bool {
    guard revision == revisions[id], !state(id).busy else { return false }
    var next = value
    let clearError = clearErrorAfterRevision[id].map { revision > $0 } ?? false
    let matched =
      value.supported && !value.stale && value.canConfirmWrite && requested[id] == value.isOn
    if clearError || matched {
      clearErrorAfterRevision[id] = nil
      next.error = nil
      requested[id] = nil
      if bannerSource == .control(id) { banner = nil }
    } else {
      next.error = state(id).error
      if next.error != nil, !value.canConfirmWrite { next.positionUnconfirmed = true }
    }
    states[id] = next
    return true
  }

  /// Timed sessions live in this process and never survive quitting the app.
  func keepAwake(for duration: TimeInterval?) async {
    guard !state("keepAwake").busy else { return }
    if let duration, !duration.isFinite || duration <= 0 { return }
    await set("keepAwake", on: true)
    guard state("keepAwake").isOn, state("keepAwake").error == nil else { return }
    awakeTask?.cancel()
    keepAwakeUntil = duration.map { Date().addingTimeInterval($0) }
    guard let duration, let deadline = keepAwakeUntil else { return }
    awakeTask = Task { [weak self, sleepForAwakeDuration] in
      do { try await sleepForAwakeDuration(.seconds(duration)) } catch { return }
      guard let self else { return }
      while self.state("keepAwake").busy {
        do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
      }
      guard self.keepAwakeUntil == deadline, !Task.isCancelled else { return }
      // The timer has fired even if macOS refuses to release an assertion.
      // Detach it before the write so clearing the deadline cannot cancel verification.
      self.awakeTask = nil
      self.keepAwakeUntil = nil
      await self.set("keepAwake", on: false)
    }
  }

  private func clearAwakeDeadline() {
    awakeTask?.cancel()
    awakeTask = nil
    keepAwakeUntil = nil
  }

  // MARK: - Writing

  func set(
    _ id: String, on: Bool, showErrorBanner: Bool = true, using writerOverride: Writer? = nil
  ) async {
    guard let spec = Catalog.byID[id] else { return }
    if isPreview {
      var value = state(id)
      guard value.supported, !value.busy, !value.stale else { return }
      value.isOn = on
      states[id] = value
      if id == "keepAwake" { clearAwakeDeadline() }
      return
    }
    var st = state(id)
    guard st.supported, !st.stale else { return }
    // One write per toggle at a time. Without this, a double-click on Keep
    // Awake starts two `caffeinate` processes — both see "not running", the
    // second overwrites the handle to the first, and the orphan holds its
    // power assertion for the life of the login session, so the Mac never
    // sleeps again. It also let two opposite writes race through separate
    // shells with nondeterministic ordering.
    guard !st.busy else { return }

    defer { if id == "muteOutput" { finishMuteWrite() } }
    revisions[id, default: 0] += 1
    requested[id] = on
    clearErrorAfterRevision[id] = nil

    // Show the new position immediately; correct it if the write is rejected.
    let previous = st.isOn
    st.isOn = on
    st.busy = true
    st.error = nil
    states[id] = st

    let outcome: String?
    if let writer = writerOverride ?? writer {
      outcome = await writer(spec, on)
    } else {
      outcome = await Task.detached { Self.performWrite(spec, on: on) }.value
    }

    if let failure = outcome {
      var s = state(id)
      s.isOn = previous
      s.busy = false
      s.error = failure
      s.positionUnconfirmed = true
      if id == "keepAwake" {
        // A failed rollback can leave one assertion active after an enable from Off.
        let actual = await reader?(spec, true) ?? Self.read(spec, verifyingWrite: true)
        if actual.supported, !actual.stale {
          s.isOn = actual.isOn
          s.positionUnconfirmed = false
        }
        // An active assertion alone cannot confirm that both were acquired.
        if on { requested[id] = nil }
      }
      revisions[id, default: 0] += 1
      states[id] = s
      if showErrorBanner { showBanner("\(spec.title): \(failure)", source: .control(id)) }
      return
    }

    scheduleRestarts(spec.restarts)

    // Re-read to confirm. Preference daemons and pmset apply asynchronously,
    // so give them a moment before checking.
    let verified = await Self.verify(
      spec, requested: on, delay: verificationDelay, reader: reader)

    var s = verified
    s.busy = false
    if let error = Self.verificationError(spec, requested: on, actual: verified) {
      s.error = error
      // A failed readback is not proof that supported hardware disappeared.
      // Keep the control retryable and retain the last known state if unreadable.
      if !verified.supported || verified.stale {
        s.supported = st.supported
        s.stale = false
        s.isOn = previous
        s.positionUnconfirmed = true
      }
      if !verified.canConfirmWrite { s.positionUnconfirmed = true }
      if showErrorBanner { showBanner("\(spec.title): \(error)", source: .control(id)) }
    }
    revisions[id, default: 0] += 1
    states[id] = s
    if s.error == nil {
      requested[id] = nil
      if bannerSource == .control(id) { banner = nil }
    }
    if id == "keepAwake", s.error == nil { clearAwakeDeadline() }
  }

  /// Poll without repeating the write. Daemons can report an old value briefly,
  /// including while a coalesced service restart is still pending.
  nonisolated static func verify(
    _ spec: ToggleSpec, requested: Bool, delay: UInt64 = 350_000_000,
    reader: Reader? = nil
  ) async -> ToggleState {
    var latest = ToggleState()
    let deadline = ContinuousClock.now.advanced(by: .seconds(4))
    for _ in 0..<12 {
      do { try await Task.sleep(nanoseconds: delay) } catch { break }
      if let reader {
        latest = await reader(spec, true)
      } else {
        latest = await Task.detached { Self.read(spec, verifyingWrite: true) }.value
      }
      if verificationError(spec, requested: requested, actual: latest) == nil { break }
      if ContinuousClock.now >= deadline { break }
    }
    return latest
  }

  nonisolated static func verificationError(
    _ spec: ToggleSpec, requested: Bool, actual: ToggleState
  ) -> String? {
    guard actual.supported, !actual.stale, actual.canConfirmWrite else {
      return "Could not confirm the change. Refresh the control or check System Settings."
    }
    return actual.isOn == requested ? nil : rejectionReason(spec)
  }

  /// Same write path the switches use, exposed for the `--set` CLI.
  nonisolated static func performWriteForCLI(_ spec: ToggleSpec, on: Bool) -> String? {
    performWrite(spec, on: on)
  }

  /// Returns nil on success, or a message describing the failure.
  private nonisolated static func performWrite(_ spec: ToggleSpec, on: Bool) -> String? {
    switch spec.backend {
    case .defaults(let b):
      return runWrite(
        Prefs.writeCommand(b, on: on), spec: spec,
        allowsMissingPreference: b.value.writeLiteral(on: on) == nil)

    case .multiDefaults(let backings):
      let cmd = backings.map { Prefs.writeCommand($0, on: on) }.joined(separator: " && ")
      return runWrite(cmd, spec: spec)

    case .desktopIcons:
      return runWrite(DesktopIcons.writeCommand(on: on), spec: spec)

    case .shell(_, let onCmd, let offCmd, _):
      return runWrite(on ? onCmd : offCmd, spec: spec)

    case .bridge(let bridge):
      return Bridges.shared.write(bridge, on: on)
    }
  }

  private nonisolated static func runWrite(
    _ command: String, spec: ToggleSpec, allowsMissingPreference: Bool = false
  ) -> String? {
    let result: ShellResult
    if spec.needsAdmin {
      result = LowPowerAuthorization.run(
        command, reason: "ToggleDeck needs your password to change \(spec.title).")
    } else {
      result = Shell.run(command, timeout: 20)
    }
    if result.status == -3 { return "cancelled at the password prompt." }
    if result.status == -2 { return "the command timed out." }
    // Deleting an already absent key is successful; verification still reads it back.
    if allowsMissingPreference && Prefs.isMissingKeyError(result) {
      return nil
    }
    if !result.ok {
      // `.message` because failures report on stderr, which is now a
      // separate stream from the stdout the parsers read.
      return humanize(result.message, spec: spec)
    }
    return nil
  }

  /// `defaults` reports permission problems as "Could not write domain …",
  /// which tells the user nothing actionable.
  private nonisolated static func humanize(_ output: String, spec: ToggleSpec) -> String {
    if output.contains("Could not write domain") {
      if output.contains("/Containers/") || spec.requires.contains(.fullDisk) {
        return
          "this app keeps its settings in a sandbox container. Give ToggleDeck Full Disk Access in System Settings → Privacy & Security."
      }
      return "macOS refused the write to that preference domain."
    }
    if output.lowercased().contains("not permitted") || output.contains("Operation not permitted") {
      return
        "macOS blocked the change. Check ToggleDeck permissions in System Settings → Privacy & Security."
    }
    return output.isEmpty ? "the command failed." : output
  }

  private nonisolated static func rejectionReason(_ spec: ToggleSpec) -> String {
    if spec.requires.contains(.fullDisk) {
      return
        "macOS discarded the write. Give ToggleDeck Full Disk Access in System Settings → Privacy & Security."
    }
    if spec.requires.contains(.logout) {
      return "written, but macOS will not report the new value until you log out and back in."
    }
    return "macOS did not accept the change."
  }

  // MARK: - Service restarts

  /// Flipping five Dock switches in a row should relaunch the Dock once, not
  /// five times, so restarts are coalesced into a single trailing pass.
  private func scheduleRestarts(_ services: [Service]) {
    guard !services.isEmpty, AppSettings.shared.restartServices else { return }
    pendingRestarts.formUnion(services)

    // `DispatchWorkItem.cancel()` does not stop the block from running, so the
    // generation is what makes this trailing: a superseded pass fires, sees a
    // newer generation, and returns without spawning anything.
    restartWorkItem?.cancel()
    restartGeneration += 1
    let generation = restartGeneration
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.restartGeneration == generation else { return }
      self.restartWorkItem = nil
      let due = self.pendingRestarts
      self.pendingRestarts.removeAll()
      guard !due.isEmpty else { return }
      let command = due.map(\.killCommand).joined(separator: "; ")
      Task.detached { Shell.run(command, timeout: 10) }
    }
    restartWorkItem = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
  }

  /// Applies any queued restart immediately, e.g. before the app quits.
  ///
  /// This runs inline rather than on a detached task: termination does not wait
  /// for one, so a queued restart would otherwise be dropped.
  func flushRestarts() {
    restartWorkItem?.cancel()
    restartWorkItem = nil
    restartGeneration += 1
    guard !pendingRestarts.isEmpty else { return }
    let command = pendingRestarts.map(\.killCommand).joined(separator: "; ")
    pendingRestarts.removeAll()
    Shell.run(command, timeout: 5)
  }
}
