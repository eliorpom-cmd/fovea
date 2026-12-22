// Fovea — a native WYSIWYG markdown editor. Copyright (C) 2026 Elior Pommier.
// Licensed under the GNU GPL v3 or later. See LICENSE.
import AppKit
import XCTest
@testable import Fovea

/// Changing the width of the window or the size of the text wraps every line
/// differently: what was being read must still be there afterwards.
@MainActor
final class ReadingAnchorTests: XCTestCase {

    private func makeWindow(_ text: String) -> (EditorController, NSWindow) {
        let controller = EditorController(typography: .default)
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 760, height: 600),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        controller.scrollView.frame = NSRect(x: 0, y: 0, width: 760, height: 600)
        window.contentView = controller.scrollView
        controller.setText(text)
        controller.rebuild()
        controller.applyColumnLayout()
        return (controller, window)
    }

    func testTheParagraphBeingReadStaysInPlace() {
        let text = (0..<200).map { "Paragraph \($0) " + String(repeating: "with some words to wrap ", count: 9) }
            .joined(separator: "\n\n")
        let (controller, window) = makeWindow(text)
        let start = (text as NSString).range(of: "Paragraph 90 ").location
        XCTAssertTrue(controller.scroll(toCharacter: start))
        let length = ("Paragraph 90 " as NSString).length + 24 * 9

        func isOnTop() -> Bool {
            let first = controller.firstVisibleCharacter
            return first >= start - 2 && first < start + length
        }
        XCTAssertTrue(isOnTop())
        for width in [430, 1300, 760] as [CGFloat] {
            controller.scrollView.setFrameSize(NSSize(width: width, height: 600))
            controller.applyColumnLayout()
            XCTAssertTrue(isOnTop(), "At \(width) points wide, the top is character \(controller.firstVisibleCharacter)")
        }
        controller.typography = EditorTypography(bodyFontName: nil, monoFontName: nil, bodySize: 24,
                                                 lineHeightMultiple: 1.5, columnWidthInCharacters: 68)
        XCTAssertTrue(isOnTop(), "With larger text, the top is character \(controller.firstVisibleCharacter)")
        window.close()
    }

    /// Room for the longest cell, and no word cut in two.
    func testAWideTableGivesRoomToItsLongestCells() throws {
        let widths = try XCTUnwrap(WrappedTable.share(500, between: [60, 80, 900], words: [60, 50, 70], atLeast: 48))
        XCTAssertLessThanOrEqual(widths.reduce(0, +), 500)
        XCTAssertGreaterThan(widths[2], 330)
        XCTAssertGreaterThanOrEqual(widths[1], 50)
        XCTAssertNil(WrappedTable.share(100, between: [90, 90, 90], words: [40, 40, 40], atLeast: 48))
    }
}
