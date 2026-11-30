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
    guard let data, let decoded = try? JSONDecoder().decode([DeckScene].self, from: data)
    else { return [] }
    return decoded.map { scene in
      var seen = Set<String>()
      var cleaned = scene
      cleaned.targets = scene.targets.filter {
        Catalog.byID[$0.id] != nil && seen.insert($0.id).inserted
      }
      return cleaned
    }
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
  func capture(_ sceneID: UUID, engine: ToggleEngine) {
    guard let index = scenes.firstIndex(where: { $0.id == sceneID }) else { return }
    for (position, target) in scenes[index].targets.enumerated() {
      guard let on = Self.confirmedPosition(target.id, engine: engine) else { continue }
      scenes[index].targets[position].on = on
    }
  }

  // MARK: Applying

  private static func confirmedPosition(_ id: String, engine: ToggleEngine) -> Bool? {
    let state = engine.state(id)
    guard Catalog.byID[id] != nil, state.supported, !state.stale, !state.busy,
      !state.positionUnconfirmed
    else { return nil }
    return state.isOn
  }

  /// Switches available to write whose confirmed position differs from the scene's.
  static func pendingChanges(_ scene: DeckScene, engine: ToggleEngine) -> [SceneTarget] {
    scene.targets.filter { target in
      guard let on = confirmedPosition(target.id, engine: engine) else { return false }
      return on != target.on
    }
  }

  /// True when every switch the scene sets is confirmed in place.
  static func isActive(_ scene: DeckScene, engine: ToggleEngine) -> Bool {
    !scene.targets.isEmpty
      && scene.targets.allSatisfy { confirmedPosition($0.id, engine: engine) == $0.on }
  }

  func apply(_ scene: DeckScene, engine: ToggleEngine) async {
    guard applying == nil else { return }
    applying = scene.id
    defer { applying = nil }
    let bannerRevision = engine.bannerRevision

    // Confirm unread positions and cached fallbacks before planning writes.
    for target in scene.targets {
      let state = engine.state(target.id)
      guard state.stale || state.positionUnconfirmed else { continue }
      await engine.refresh(target.id, clearError: false)
    }
    let changes = Self.pendingChanges(scene, engine: engine)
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
    let unchanged = Self.unchangedTargets(scene, engine: engine)
    let includesUnconfirmedPosition = unchanged.contains {
      let state = engine.state($0.id)
      return state.busy || state.positionUnconfirmed
    }
    let message = Self.unchangedMessage(
      scene, unchanged: unchanged, includesUnconfirmedPosition: includesUnconfirmedPosition)
    engine.reportSceneResult(message, for: scene.id, since: bannerRevision)
  }

  /// The scene's switches without a confirmed match.
  static func unchangedTargets(_ scene: DeckScene, engine: ToggleEngine) -> [SceneTarget] {
    scene.targets.filter { confirmedPosition($0.id, engine: engine) != $0.on }
  }

  static func unchangedMessage(
    _ scene: DeckScene, unchanged: [SceneTarget], includesUnconfirmedPosition: Bool = false
  ) -> String? {
    guard !unchanged.isEmpty else { return nil }
    let names = unchanged.map { Catalog.byID[$0.id]?.title ?? $0.id }
    let listed =
      names.count <= 2
      ? names.joined(separator: " and ")
      : "\(names[0]), \(names[1]) and \(names.count - 2) more"
    let total = scene.targets.count
    let result = includesUnconfirmedPosition ? "not confirmed" : "not changed"
    return
      "\(scene.name): \(unchanged.count) of \(total) \(total == 1 ? "switch" : "switches") \(result) (\(listed))."
  }
}
