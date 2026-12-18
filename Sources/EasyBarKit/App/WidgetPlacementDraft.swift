import EasyBarShared
import SwiftTOMLEdit

/// One built-in's editable placement and the snapshot used to detect changes.
struct WidgetPlacementDraft: Identifiable {
  /// Stable TOML key under builtins.
  let id: String
  /// Name shared by the quick toggle and editor.
  let title: String
  /// Placement when editing began.
  private let original: Config.BuiltinWidgetPlacement
  /// Whether the runtime should load this widget.
  var enabled: Bool
  /// Requested bar region, unless inherited from a group.
  var position: WidgetPosition
  /// Uncommitted text so invalid input never silently reuses an older number.
  var order: String

  /// Builds an editable copy without changing the runtime snapshot.
  init(_ id: String, _ title: String, _ placement: Config.BuiltinWidgetPlacement) {
    self.id = id
    self.title = title
    original = placement
    enabled = placement.enabled
    position = placement.position
    order = String(placement.order)
  }

  /// Group membership is configured separately and controls the region.
  var group: String? { original.groupID }

  /// Returns only changed fields, rejecting incomplete or overflowing order values.
  var edits: [TOMLEdit]? {
    guard let number = Int(order) else { return nil }

    let path = ["builtins", id]
    var result: [TOMLEdit] = []
    if enabled != original.enabled {
      result.append(TOMLEdit(path: path + ["enabled"], value: .bool(enabled)))
    }
    if group == nil && position != original.position {
      result.append(TOMLEdit(path: path + ["position"], value: .string(position.rawValue)))
    }
    if number != original.order {
      result.append(TOMLEdit(path: path + ["order"], value: .integer(number)))
    }
    return result
  }

  /// Compares the original placement with the latest runtime values before saving.
  func matchesSource(_ current: Self) -> Bool {
    id == current.id && original.enabled == current.enabled
      && original.position == current.position && String(original.order) == current.order
      && group == current.group
  }
}

extension ConfigSnapshot.Builtins {
  /// Supplies the same supported widgets to both management surfaces.
  func widgetPlacements(for policy: EasyBarBuiltInSurfacePolicy) -> [WidgetPlacementDraft] {
    let calendarPlacement = calendar.placement
    let rows: [WidgetPlacementDraft] = [
      .init("spaces", "Spaces", spaces.placement),
      .init("inbox", "Inbox", inbox.placement),
      .init("privacy_spacer", "Privacy Spacer", privacySpacer.placement),
      .init("battery", "Battery", battery.placement),
      .init("wifi", "Wi-Fi", wifi.placement),
      .init(
        "calendar", "Calendar",
        .init(
          enabled: calendarPlacement.enabled, position: calendarPlacement.position,
          order: calendarPlacement.order, group: calendarPlacement.group)),
      .init("volume", "Volume", volume.placement),
      .init("front_app", "Front App", frontApp.placement),
      .init("aerospace_mode", "AeroSpace Mode", aerospaceMode.placement),
      .init("cpu", "CPU", cpu.placement),
      .init("time", "Time", time.placement),
      .init("date", "Date", date.placement),
    ]
    return rows.filter { policy.allows($0.id) }
  }
}
