import AppKit
import SwiftUI

/// Keeps a single editor open and discards its draft when the window closes.
@MainActor
final class WidgetManager: NSObject, NSWindowDelegate {
  /// Window retained while the user is editing placements.
  private var window: NSWindow?

  /// Brings the existing draft forward or creates one from the current configuration.
  func present(
    title: String, rows: [WidgetPlacementDraft], model: EasyBarPresentationModel,
    widgetsPath: String, save: @escaping ([WidgetPlacementDraft]) -> String?
  ) {
    if let window {
      window.deminiaturize(nil)
      window.makeKeyAndOrderFront(nil)
      NSApp.activate()
      return
    }

    let editor = WidgetManagerView(
      rows: rows, model: model, widgetsPath: widgetsPath, save: save,
      close: { [weak self] in self?.close() })
    let host = NSHostingController(rootView: editor)
    host.sizingOptions = [.minSize]
    let window = NSWindow(contentViewController: host)
    window.title = "\(title) — Manage Widgets"
    window.isReleasedWhenClosed = false
    window.delegate = self
    window.setContentSize(NSSize(width: 620, height: 530))
    window.center()
    self.window = window
    window.makeKeyAndOrderFront(nil)
    NSApp.activate()
  }

  /// Closes the editor on cancellation, successful save, or application shutdown.
  func close() {
    window?.close()
  }

  /// Releases the hosting controller when the user closes the window.
  func windowWillClose(_ notification: Notification) {
    window = nil
  }
}

/// Edits a local copy of built-in settings independently from live widget updates.
struct WidgetManagerView: View {
  /// Unsaved edits for the widgets supported by this frontend.
  @State var rows: [WidgetPlacementDraft]
  /// Runtime data observed only by the live list.
  let model: EasyBarPresentationModel
  /// Configured location of user-authored Lua widgets.
  let widgetsPath: String
  /// Returns a user-facing error or nil after scheduling the reload.
  let save: ([WidgetPlacementDraft]) -> String?
  /// Dismisses the draft without further writes.
  let close: () -> Void
  /// Switches between the editable draft and the live runtime snapshot.
  @State private var showActive = false
  /// Most recent persistence or conflict error.
  @State private var error: String?

  /// Presents placement controls and the live runtime inventory in separate views.
  var body: some View {
    VStack(spacing: 14) {
      if !rows.isEmpty {
        Picker("Widgets", selection: $showActive) {
          Text("Built-in Widgets").tag(false)
          Text("Active Widgets").tag(true)
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .frame(maxWidth: 320)
      }

      if showActive || rows.isEmpty {
        ActiveWidgetsView(model: model)
      } else {
        placements
      }

      if let error {
        Text(error).foregroundStyle(.red).frame(maxWidth: .infinity, alignment: .leading)
      }

      HStack {
        Button("Open Widgets Folder") {
          if !NSWorkspace.shared.open(URL(fileURLWithPath: widgetsPath, isDirectory: true)) {
            error = "Could not open \(widgetsPath)."
          }
        }
        Spacer()
        Button("Cancel", action: close).keyboardShortcut(.cancelAction)
        Button("Save") {
          error = save(rows)
          if error == nil { close() }
        }
        .keyboardShortcut(.defaultAction)
        .disabled(!canSave)
      }
    }
    .padding()
    .frame(minWidth: 540, minHeight: 360)
  }

  /// Requires valid input and at least one actual placement change.
  private var canSave: Bool {
    rows.allSatisfy { $0.edits != nil } && rows.contains { $0.edits?.isEmpty == false }
  }

  /// Keeps the editing order fixed while the user adjusts sort values.
  private var placements: some View {
    VStack(alignment: .leading) {
      Text("Lower order numbers come first within a region or group.")
        .foregroundStyle(.secondary)
      HStack(spacing: 14) {
        Text("Widget")
        Spacer()
        Text("Position").frame(width: 110)
        Text("Order").frame(width: 80, alignment: .trailing)
      }
      .font(.caption.weight(.semibold))
      .foregroundStyle(.secondary)
      .padding(.horizontal, 12)
      List($rows) { $row in
        HStack(spacing: 14) {
          Toggle(row.title, isOn: $row.enabled)
          Spacer()
          if let group = row.group {
            Text("Group: \(group)").foregroundStyle(.secondary)
          } else {
            Picker("Position", selection: $row.position) {
              ForEach(WidgetPosition.allCases, id: \.self) { position in
                Text(position.rawValue.capitalized).tag(position)
              }
            }
            .labelsHidden()
            .accessibilityLabel("\(row.title) position")
            .frame(width: 110)
          }
          TextField("Order", text: $row.order)
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.trailing)
            .accessibilityLabel("\(row.title) order")
            .frame(width: 80)
        }
        .padding(.vertical, 3)
      }
      if rows.contains(where: { $0.edits == nil }) {
        Text("Enter a whole number for each order.").foregroundStyle(.red)
      }
    }
    .padding()
  }
}

/// Displays top-level runtime widgets without constructing additional widget views.
private struct ActiveWidgetsView: View {
  /// Current top-level widget identities and placement hints.
  @ObservedObject var model: EasyBarPresentationModel

  /// Shows the applied layout independently of the pending draft.
  var body: some View {
    VStack(alignment: .leading) {
      Text("Live layout before unsaved changes. macOS controls native menu bar placement.")
        .foregroundStyle(.secondary)
      Table(model.widgets) {
        TableColumn("Widget", value: \.id)
        TableColumn("Position") { Text($0.position.rawValue.capitalized) }
        TableColumn("Order") { Text(String($0.order)) }
      }
      .overlay {
        if model.widgets.isEmpty {
          ContentUnavailableView("No active widgets", systemImage: "menubar.rectangle")
        }
      }
    }
    .padding()
  }
}
