import SwiftTOMLEdit
import XCTest

@testable import EasyBarKit

final class WidgetPlacementDraftTests: XCTestCase {
  func testWritesOnlyChangedFields() {
    var row = WidgetPlacementDraft("cpu", "CPU", .init(enabled: true, position: .right, order: 10))
    XCTAssertEqual(row.edits, [])
    row.position = .center
    row.order = "-3"
    XCTAssertEqual(
      row.edits,
      [
        TOMLEdit(path: ["builtins", "cpu", "position"], value: .string("center")),
        TOMLEdit(path: ["builtins", "cpu", "order"], value: .integer(-3)),
      ])
  }

  func testInvalidOrderBlocksEvenAnEnabledChange() {
    var row = WidgetPlacementDraft("cpu", "CPU", .init(enabled: true, position: .right, order: 10))
    row.enabled = false
    row.order = ""
    XCTAssertNil(row.edits)
    row.order = String(Int.max) + "0"
    XCTAssertNil(row.edits)
  }

  func testGroupOwnsPositionAndConcurrentChangesAreDetected() {
    var row = WidgetPlacementDraft("cpu", "CPU", .init(enabled: true, position: .right, order: 10, group: "stats"))
    var source = row
    row.enabled = false
    row.position = .left
    XCTAssertEqual(row.edits, [TOMLEdit(path: ["builtins", "cpu", "enabled"], value: .bool(false))])
    XCTAssertTrue(row.matchesSource(source))
    source.order = "11"
    XCTAssertFalse(row.matchesSource(source))
  }
}
