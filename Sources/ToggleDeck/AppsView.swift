import AppKit
import SwiftUI

/// The Apps tab: running apps with memory, open, quit, force quit, and restart.
@MainActor
struct AppsView: View {
  @ObservedObject var model: AppDropdownModel
  var width: CGFloat = AppsView.minimumWidth
  let onClose: () -> Void
  var onQuit: () -> Void = { NSApp.terminate(nil) }
  /// Space left for the list once the rest of the panel is counted; past it the list scrolls.
  var listHeightCap: CGFloat = .infinity

  static let minimumWidth: CGFloat = 360
  static let headerHeight: CGFloat = 44
  static let columnLabelHeight: CGFloat = 22
  static let footerHeight: CGFloat = 38
  /// Chrome around the list, excluding any status message.
  static var chrome: CGFloat { headerHeight + columnLabelHeight + footerHeight + 10 }
  /// The inset table style pads the list above and below its rows.
  private static let listPadding: CGFloat = 10
  static let minimumListHeight: CGFloat = listPadding + 3 * AppTableController.rowHeight

  static func naturalListHeight(rowCount: Int) -> CGFloat {
    listPadding + max(1, CGFloat(rowCount)) * AppTableController.rowHeight
      + (rowCount == 0 ? 46 : 0)
  }

  var body: some View {
    let selectionCount = model.checkedIDs.count
    VStack(spacing: 0) {
      header
      columnLabels
      AppListView(
        rows: model.visibleRows, memory: model.memoryMap,
        selectedIDs: Binding(get: { model.checkedIDs }, set: { model.checkedIDs = $0 }),
        isEnabled: !model.isRestarting,
        onOpen: { row in if model.activate(row: row) { onClose() } },
        onAction: { action, rows in performAppAction(action, rows: rows, model: model) },
        onClose: onClose
      )
      .frame(
        height: max(
          Self.minimumListHeight,
          min(Self.naturalListHeight(rowCount: model.rows.count), listHeightCap))
      )
      .overlay {
        if model.rows.isEmpty {
          VStack(spacing: 4) {
            Text("No running apps").font(.system(size: 13, weight: .medium))
            Text("Apps you open appear here.").font(DeckStyle.caption).foregroundStyle(.secondary)
          }
          .allowsHitTesting(false)
        }
      }
      .clipShape(DeckStyle.card)
      .deckCard(nativeGlass: true)
      .padding(.horizontal, DeckStyle.panelInset)

      if let status = model.status {
        HStack(alignment: .top, spacing: 8) {
          if model.isRestarting {
            ProgressView().controlSize(.small).accessibilityHidden(true)
          } else if status.isError {
            Image(systemName: "exclamationmark.triangle.fill")
              .foregroundStyle(DeckStyle.warning).accessibilityHidden(true)
          }
          Text(status.message)
            .lineLimit(3).help(status.message)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(status.isError ? "Error: \(status.message)" : status.message)
          Spacer(minLength: 0)
        }
        .font(DeckStyle.value)
        .padding(12)
        .deckCard(nativeGlass: true)
        .padding(.horizontal, DeckStyle.panelInset)
        .padding(.top, 8)
      }

      footer(selectionCount: selectionCount)
        .padding(.top, 10)
    }
    .frame(width: max(Self.minimumWidth, width))
    .onExitCommand(perform: onClose)
  }

  private var header: some View {
    HStack {
      Text("Running Apps").font(DeckStyle.cardTitle)
      Spacer()
      Menu {
        ForEach(AppAction.allCases, id: \.self) { action in
          Button(action.title) {
            performAppAction(action, rows: model.selectedRows, model: model)
          }
        }
        Divider()
        Button("Quit All Except Selected") { model.quitAllExceptSelected() }
          .disabled(!model.canQuitAllExceptSelected)
      } label: {
        Label("Actions", systemImage: "stop.circle")
          .font(.system(size: 12, weight: .medium))
          .padding(.horizontal, 11).frame(height: 26)
          .deckCapsule(nativeGlass: true)
      }
      .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
      .disabled(model.checkedIDs.isEmpty || model.isRestarting)
      .opacity(model.checkedIDs.isEmpty || model.isRestarting ? 0.5 : 1)
      .help("Quit, force quit, restart, or keep only selected apps")
      .accessibilityLabel("Actions for selected apps")
    }
    .padding(.leading, DeckStyle.panelInset + DeckStyle.rowInset)
    .padding(.trailing, DeckStyle.panelInset)
    .frame(height: Self.headerHeight)
  }

  private var columnLabels: some View {
    HStack {
      Text("App")
      Spacer()
      Text("Memory")
        .help(
          "Resident memory of the app and the processes it started. Helpers launched by macOS, such as XPC services, are not included. N/A means unavailable."
        )
    }
    .font(.system(size: 11, weight: .semibold))
    .foregroundStyle(.secondary)
    // Lines up with the icons and the memory figures inside the inset table.
    .padding(.horizontal, DeckStyle.panelInset + 24)
    .frame(height: Self.columnLabelHeight, alignment: .top)
  }

  private func footer(selectionCount: Int) -> some View {
    HStack(spacing: 6) {
      Text(
        selectionCount == 0
          ? "\(model.rows.count) \(model.rows.count == 1 ? "app" : "apps")"
          : "\(selectionCount) of \(model.rows.count) selected"
      )
      .monospacedDigit()
      Spacer(minLength: 0)
      Button {
        if let url = NSWorkspace.shared.urlForApplication(
          withBundleIdentifier: "com.apple.ActivityMonitor")
        {
          NSWorkspace.shared.openApplication(
            at: url, configuration: NSWorkspace.OpenConfiguration())
          onClose()
        }
      } label: {
        Text("Activity Monitor").font(.system(size: 12, weight: .medium))
          .padding(.horizontal, 11).frame(height: 26)
      }
      .buttonStyle(DeckButtonStyle()).clipShape(Capsule()).deckCapsule(nativeGlass: true)
      .help("Open Activity Monitor for more process details")
      Menu {
        Button("Select All") { model.checkedIDs = Set(model.rows.map(\.id)) }
          .disabled(model.rows.isEmpty || model.isRestarting)
        Button("Deselect All") { model.checkedIDs.removeAll() }
          .disabled(selectionCount == 0 || model.isRestarting)
        Divider()
        Button("Quit ToggleDeck", action: onQuit).disabled(model.isRestarting)
      } label: {
        Image(systemName: "ellipsis").font(.system(size: 13, weight: .medium))
          .foregroundStyle(.secondary).frame(width: 26, height: 26)
          .deckCapsule(nativeGlass: true)
      }
      .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
      .accessibilityLabel("More options")
      .help("Selection options and Quit ToggleDeck")
    }
    .font(DeckStyle.caption).foregroundStyle(.secondary)
    .padding(.leading, DeckStyle.panelInset + DeckStyle.rowInset)
    .padding(.trailing, DeckStyle.panelInset)
    .frame(height: Self.footerHeight)
    .overlay(alignment: .top) {
      Rectangle().fill(DeckStyle.separator).frame(height: 1).accessibilityHidden(true)
    }
  }
}

// MARK: - Tabs

enum DeckTab: String, CaseIterable, Identifiable {
  case switches, apps
  var id: String { rawValue }

  var title: String {
    switch self {
    case .switches: "Switches"
    case .apps: "Apps"
    }
  }

  var symbol: String {
    switch self {
    case .switches: "switch.2"
    case .apps: "square.grid.2x2"
    }
  }

  var shortcut: KeyEquivalent {
    switch self {
    case .switches: "1"
    case .apps: "2"
    }
  }
}

/// Remembers the last tab so the dropdown reopens where it was left.
@MainActor
final class DeckTabState: ObservableObject {
  static let defaultsKey = "dropdownTab"
  private let store: UserDefaults?

  static let widthKey = "dropdownSwitchesWidth"

  @Published var tab: DeckTab {
    didSet { store?.set(tab.rawValue, forKey: Self.defaultsKey) }
  }

  /// The Switches width, kept so the Apps tab matches it even when it opens first.
  @Published var switchesWidth: CGFloat {
    didSet { store?.set(Double(switchesWidth), forKey: Self.widthKey) }
  }

  init(store: UserDefaults? = .standard) {
    self.store = store
    tab = store?.string(forKey: Self.defaultsKey).flatMap(DeckTab.init(rawValue:)) ?? .switches
    switchesWidth = max(AppsView.minimumWidth, CGFloat(store?.double(forKey: Self.widthKey) ?? 0))
  }
}

struct DeckTabBar: View {
  @Binding var tab: DeckTab
  static let height: CGFloat = 30
  /// The bar plus the gap above it; the Switches layout counts this as chrome.
  static var chrome: CGFloat { DeckStyle.panelInset + height }

  var body: some View {
    HStack(spacing: 2) {
      ForEach(DeckTab.allCases) { item in
        let selected = item == tab
        Button {
          tab = item
        } label: {
          Label(item.title, systemImage: item.symbol)
            .font(.system(size: 12, weight: selected ? .semibold : .medium))
            .foregroundStyle(selected ? Color.primary : Color.secondary)
            .frame(maxWidth: .infinity).frame(height: Self.height - 6)
            .background(selected ? DeckStyle.focusFill : .clear, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(item.shortcut, modifiers: .command)
        .help("\(item.title) (Command-\(String(item.shortcut.character)))")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
      }
    }
    .padding(3)
    .frame(height: Self.height)
    .deckCapsule(nativeGlass: true)
    .padding(.horizontal, DeckStyle.panelInset)
    .padding(.top, DeckStyle.panelInset)
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Dropdown sections")
  }
}

/// The whole dropdown: the tab bar over Switches or Apps.
@MainActor
struct DeckRootView<Switches: View>: View {
  @ObservedObject var tabs: DeckTabState
  @ObservedObject var apps: AppDropdownModel
  let switches: (CGFloat) -> Switches
  let onClose: () -> Void
  var onQuit: () -> Void = { NSApp.terminate(nil) }
  var onSizeChange: (CGSize) -> Void = { _ in }
  /// Matching the Switches width keeps the panel from jumping sideways on a tab change.
  private var width: CGFloat { max(AppsView.minimumWidth, tabs.switchesWidth) }

  private var appsListCap: CGFloat {
    DropdownLayout.maxPopoverHeight() - DeckTabBar.chrome - AppsView.chrome
      - (apps.status == nil ? 0 : 76)
  }

  var body: some View {
    VStack(spacing: 0) {
      DeckTabBar(tab: $tabs.tab).frame(width: width)
      switch tabs.tab {
      case .switches:
        switches(DeckTabBar.chrome)
          .background {
            GeometryReader { geometry in
              Color.clear.task(id: geometry.size.width) {
                if geometry.size.width > 0, tabs.switchesWidth != geometry.size.width {
                  tabs.switchesWidth = geometry.size.width
                }
              }
            }
          }
      case .apps:
        AppsView(
          model: apps, width: width, onClose: onClose, onQuit: onQuit, listHeightCap: appsListCap)
      }
    }
    .fixedSize()
    .background {
      GeometryReader { geometry in
        Color.clear.task(id: geometry.size) { onSizeChange(geometry.size) }
      }
    }
  }
}
