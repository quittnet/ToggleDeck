import Combine
import Foundation

/// One switch a scene sets, and the position it sets it to.
struct SceneTarget: Codable, Equatable, Sendable {
  var id: String
  var on: Bool
}

/// A named set of switch positions applied together from the menu.
/// Named `DeckScene` because SwiftUI already exports a `Scene` protocol.
struct DeckScene: Codable, Equatable, Identifiable, Sendable {
  var id = UUID()
  var name: String
  var targets: [SceneTarget] = []

  /// Switches this scene sets that the catalog still knows, without repeats.
  var specs: [ToggleSpec] { targets.compactMap { Catalog.byID[$0.id] } }

  func contains(_ id: String) -> Bool { targets.contains { $0.id == id } }

  /// Starter scene offered when the list is empty: a tidy screen for sharing.
  static var presenting: DeckScene {
    DeckScene(
      name: "Presenting",
      targets: [
        SceneTarget(id: "showDesktopIcons", on: false),
        SceneTarget(id: "dockAutohide", on: true),
        SceneTarget(id: "screenshotThumbnail", on: false),
        SceneTarget(id: "keepAwake", on: true),
      ])
  }
}

/// Saved scenes, persisted as JSON in ToggleDeck's own defaults.
@MainActor
final class SceneStore: ObservableObject {
  static let shared = SceneStore()
  static let storageKey = "scenes"

  private let store: UserDefaults?

  @Published var scenes: [DeckScene] { didSet { save() } }
  /// The scene being applied. Only one runs at a time.
  @Published private(set) var applying: UUID?
  @Published private(set) var capturing: UUID?
  var isBusy: Bool { applying != nil || capturing != nil }

  init(store: UserDefaults? = UserDefaults.standard) {
    self.store = store
    scenes = Self.decode(store?.data(forKey: Self.storageKey))
  }

  static func preview(_ scenes: [DeckScene] = []) -> SceneStore {
    let model = SceneStore(store: nil)
    model.scenes = scenes
    return model
  }

  /// Drops switches a newer build removed from the catalog, and repeats of
  /// one switch, so an old save can never write to an unknown control.
  nonisolated static func decode(_ data: Data?) -> [DeckScene] {
    guard let data, let decoded = try? JSONDecoder().decode([SavedRecord].self, from: data)
    else { return [] }
    var sceneIDs = Set<UUID>()
    return decoded.compactMap { record in
      guard var scene = record.scene, sceneIDs.insert(scene.id).inserted else { return nil }
      var seen = Set<String>()
      scene.targets = scene.targets.filter {
        Catalog.byID[$0.id] != nil && seen.insert($0.id).inserted
      }
      return scene
    }
  }

  /// Isolates a malformed record so unrelated saved scenes survive the next edit.
  private struct SavedRecord: Decodable {
    let scene: DeckScene?
    init(from decoder: Decoder) throws { scene = try? DeckScene(from: decoder) }
  }

  private func save() {
    guard let store, let data = try? JSONEncoder().encode(scenes) else { return }
    store.set(data, forKey: Self.storageKey)
  }

  // MARK: Editing

  @discardableResult
  func add(_ scene: DeckScene? = nil) -> DeckScene {
    let existing = Set(scenes.map(\.name))
    var number = scenes.count + 1
    while existing.contains("Scene \(number)") { number += 1 }
    let new = scene ?? DeckScene(name: "Scene \(number)")
    scenes.append(new)
    return new
  }

  func remove(_ id: UUID) { scenes.removeAll { $0.id == id } }

  /// Adds a switch set to the opposite of its confirmed position, or On if unknown.
  func addTarget(_ switchID: String, to sceneID: UUID, engine: ToggleEngine) {
    guard Catalog.byID[switchID] != nil,
      let index = scenes.firstIndex(where: { $0.id == sceneID }),
      !scenes[index].contains(switchID)
    else { return }
    let current = Self.confirmedPosition(switchID, engine: engine) ?? false
    scenes[index].targets.append(SceneTarget(id: switchID, on: !current))
  }

  func removeTarget(_ switchID: String, from sceneID: UUID) {
    guard let index = scenes.firstIndex(where: { $0.id == sceneID }) else { return }
    scenes[index].targets.removeAll { $0.id == switchID }
  }

  /// Copies the current position of each switch whose position is confirmed.
  func capture(_ sceneID: UUID, engine: ToggleEngine) async {
    guard !isBusy, let scene = scenes.first(where: { $0.id == sceneID }) else { return }
    capturing = sceneID
    defer { capturing = nil }
    let bannerRevision = engine.bannerRevision
    let read = await Self.refreshTargets(scene, engine: engine)
    guard let index = scenes.firstIndex(where: { $0.id == sceneID }) else { return }
    var targets = scenes[index].targets
    var unread: [SceneTarget] = []
    for position in targets.indices {
      let target = targets[position]
      guard scene.contains(target.id) else { continue }
      guard read.contains(target.id), let on = Self.confirmedPosition(target.id, engine: engine)
      else {
        unread.append(target)
        continue
      }
      targets[position].on = on
    }
    scenes[index].targets = targets
    let message =
      unread.isEmpty
      ? nil
      : "\(scene.name): Could not read \(Self.listedNames(unread)). Kept their saved positions."
    engine.reportSceneResult(message, for: sceneID, since: bannerRevision)
  }

  // MARK: Applying

  private static func availableState(_ id: String, engine: ToggleEngine) -> ToggleState? {
    let state = engine.state(id)
    guard Catalog.byID[id] != nil, state.supported, !state.stale, !state.busy else { return nil }
    return state
  }

  private static func confirmedPosition(_ id: String, engine: ToggleEngine) -> Bool? {
    guard let state = availableState(id, engine: engine), !state.positionUnconfirmed else {
      return nil
    }
    return state.isOn
  }

  /// An explicit scene action needs a fresh read even when the last poll succeeded.
  /// A later read or concurrent write can supersede one of these reads.
  private static func refreshTargets(_ scene: DeckScene, engine: ToggleEngine) async -> Set<String>
  {
    await withTaskGroup(of: String?.self, returning: Set<String>.self) { group in
      for target in scene.targets where Catalog.byID[target.id] != nil {
        group.addTask {
          // A menu-opening refresh can start after the scene read. Retry once
          // so an ordinary overlap does not force the user to apply twice.
          for _ in 0..<2 {
            if await engine.refresh(target.id, clearError: false) { return target.id }
          }
          return nil
        }
      }
      var read = Set<String>()
      for await id in group {
        if let id { read.insert(id) }
      }
      return read
    }
  }

  /// A partial write can need repair even when the visible switch already matches the scene.
  static func pendingChanges(_ scene: DeckScene, engine: ToggleEngine) -> [SceneTarget] {
    scene.targets.filter { target in
      guard let state = availableState(target.id, engine: engine) else { return false }
      if state.positionUnconfirmed { return !state.canConfirmWrite }
      return state.isOn != target.on
    }
  }

  /// True when every switch the scene sets is confirmed in place.
  static func isActive(_ scene: DeckScene, engine: ToggleEngine) -> Bool {
    !scene.targets.isEmpty
      && scene.targets.allSatisfy { confirmedPosition($0.id, engine: engine) == $0.on }
  }

  func apply(_ scene: DeckScene, engine: ToggleEngine) async {
    guard !isBusy else { return }
    applying = scene.id
    defer { applying = nil }
    let bannerRevision = engine.bannerRevision

    let read = await Self.refreshTargets(scene, engine: engine)
    let changes = Self.pendingChanges(scene, engine: engine).filter { read.contains($0.id) }
    let needsAdmin = Set(changes.filter { Catalog.byID[$0.id]?.needsAdmin == true }.map(\.id))

    // Ordinary writes run together, so their Dock or Finder restarts land in
    // one coalesced pass. Writes that ask for a password go one at a time,
    // after, so two authorization prompts never stack.
    await withTaskGroup(of: Void.self) { group in
      for target in changes where !needsAdmin.contains(target.id) {
        group.addTask { await engine.set(target.id, on: target.on, showErrorBanner: false) }
      }
    }
    for target in changes where needsAdmin.contains(target.id) {
      await engine.set(target.id, on: target.on, showErrorBanner: false)
    }

    // Recheck each target after the scene's writes have verified. A separate
    // write may still be in flight, and its optimistic position is provisional.
    let unchanged = scene.targets.filter {
      !read.contains($0.id) || Self.confirmedPosition($0.id, engine: engine) != $0.on
    }
    let includesUnconfirmedPosition = unchanged.contains {
      let state = engine.state($0.id)
      return state.busy || state.positionUnconfirmed
        || (Catalog.byID[$0.id] != nil && !read.contains($0.id))
    }
    let message = Self.unchangedMessage(
      scene, unchanged: unchanged, includesUnconfirmedPosition: includesUnconfirmedPosition)
    engine.reportSceneResult(message, for: scene.id, since: bannerRevision)
  }

  private static func listedNames(_ targets: [SceneTarget]) -> String {
    let names = targets.map { Catalog.byID[$0.id]?.title ?? $0.id }
    return names.count <= 2
      ? names.joined(separator: " and ")
      : "\(names[0]), \(names[1]) and \(names.count - 2) more"
  }

  static func unchangedMessage(
    _ scene: DeckScene, unchanged: [SceneTarget], includesUnconfirmedPosition: Bool = false
  ) -> String? {
    guard !unchanged.isEmpty else { return nil }
    let listed = listedNames(unchanged)
    let total = scene.targets.count
    let result = includesUnconfirmedPosition ? "not confirmed" : "not changed"
    return
      "\(scene.name): \(unchanged.count) of \(total) \(total == 1 ? "switch" : "switches") \(result) (\(listed))."
  }
}
