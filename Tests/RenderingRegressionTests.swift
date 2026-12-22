// Fovea — a native WYSIWYG markdown editor. Copyright (C) 2026 Elior Pommier.
// Licensed under the GNU GPL v3 or later. See LICENSE.
import AppKit
import XCTest
@testable import Fovea

/// What the screen shows of a document: one test per defect once seen on a
/// real file.
@MainActor
final class RenderingRegressionTests: XCTestCase {

    private func editor(_ text: String, caret: Int? = nil, at url: URL? = nil) -> EditorController {
        let controller = EditorController(typography: .default)
        controller.scrollView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        controller.documentURL = url
        // The caret rests on a line of its own, away from what is tested.
        controller.setText(text + "\n\nend")
        let length = (controller.text as NSString).length
        controller.textView.setSelectedRange(NSRange(location: caret ?? length, length: 0))
        return controller
    }

    /// The characters left on screen, hidden markers taken out.
    private func visible(_ controller: EditorController) -> String {
        let storage = controller.textView.textStorage!
        var shown = ""
        for index in 0..<storage.length where !MarkerMask.isMasked(storage, at: index) {
            shown += (storage.string as NSString).substring(with: NSRange(location: index, length: 1))
        }
        return String(shown.dropLast(5))
    }

    private func attribute<T>(_ key: NSAttributedString.Key, of word: String, in controller: EditorController) -> T? {
        let storage = controller.textView.textStorage!
        return storage.attribute(key, at: (storage.string as NSString).range(of: word).location, effectiveRange: nil) as? T
    }

    // MARK: - Nothing disappears, nothing stays

    func testTheLineUnderAnUnderlinedHeadingIsShown() {
        XCTAssertEqual(visible(editor("Title\n-----\nfirst line\nsecond")), "Title\nfirst line\nsecond")
    }

    func testTheUnderlineLeavesNoGap() throws {
        let style: NSParagraphStyle = try XCTUnwrap(attribute(.paragraphStyle, of: "===", in: editor("Title\n===\n\ntext")))
        XCTAssertLessThanOrEqual(style.maximumLineHeight, 1)
        XCTAssertGreaterThan(style.maximumLineHeight, 0)
    }

    func testBackslashesAreHidden() {
        XCTAssertEqual(visible(editor("\\*not italic\\* and 2\\_3")), "*not italic* and 2_3")
        XCTAssertEqual(visible(editor("one\\\ntwo")), "one\ntwo")
        XCTAssertEqual(visible(editor("`a\\*b` c:\\dir")), "a\\*b c:\\dir", "Only where they escape something")
    }

    func testNestedSyntaxIsHidden() {
        XCTAssertEqual(visible(editor("> a\n> > b")), "a\nb")
        XCTAssertEqual(visible(editor("- > quoted")), "quoted")
        XCTAssertEqual(visible(editor("- a\n\n  ```js\n  let x\n  ```")), "a\n\n\nlet x\n")
        XCTAssertEqual(visible(editor("> ```\n> let x\n> ```")), "\nlet x\n")
        XCTAssertEqual(visible(editor("> - item\n>   more")), "item\nmore")
    }

    func testEveryLevelOfIndentationAddsUp() throws {
        let controller = editor("> > - deep\n\n- item\n\n  > quoted")
        let deep: NSParagraphStyle = try XCTUnwrap(attribute(.paragraphStyle, of: "> > - deep", in: controller))
        let typography = EditorTypography.default
        XCTAssertEqual(deep.headIndent, typography.quoteIndent * 2 + typography.listIndent(level: 0), accuracy: 0.5)
    }

    // MARK: - Tables

    func testATableIsAGridWhereverItIs() {
        for text in ["a | b\n---|---\n1 | 2", "> | a | b |\n> |---|---|\n> | 1 | 2 |", "- x\n\n  | a | b |\n  |---|---|\n  | 1 | 2 |"] {
            let controller = editor(text)
            XCTAssertFalse(visible(controller).contains("|"), text)
            XCTAssertTrue(controller.textView.decorations.contains { if case .tableRule = $0.kind { true } else { false } }, text)
        }
    }

    func testTheGridGoesAwayWhenTheSourceIsShown() {
        let text = "| **a** | b |\n|---|---|\n| 1 | 2 |"
        let controller = editor(text, caret: 3)
        XCTAssertEqual(visible(controller), text, "The markers inside the cells come back too")
        let isDrawn = controller.textView.decorations.contains {
            switch $0.kind {
            case .tableRule, .tableColumns, .tableRow: true
            default: false
            }
        }
        XCTAssertFalse(isDrawn)

        controller.textView.setSelectedRange(NSRange(location: (controller.text as NSString).length, length: 0))
        let font: NSFont? = attribute(.font, of: "1 |", in: controller)
        XCTAssertEqual(font?.isFixedPitch, false, "And leaving it brings the text's own font back")
    }

    // MARK: - Fonts and colours

    func testCodeInAHeadingIsAsBigAsTheHeading() throws {
        let font: NSFont = try XCTUnwrap(attribute(.font, of: "code", in: editor("# Title with `code`")))
        XCTAssertGreaterThan(font.pointSize, EditorTypography.default.bodySize)
    }

    func testATaskToDoUnderADoneOneIsNotDimmed() {
        let color: NSColor? = attribute(.foregroundColor, of: "todo", in: editor("- [x] done\n  - [ ] todo"))
        XCTAssertEqual(color, Theme.NS.label)
    }

    func testRawHTMLIsDimmed() {
        let color: NSColor? = attribute(.foregroundColor, of: "<div>", in: editor("<div>\n\ntext\n\n</div>"))
        XCTAssertNotEqual(color, Theme.NS.label)
    }

    func testACommentIsDimmedToItsLastLine() {
        let color: NSColor? = attribute(.foregroundColor, of: "-->", in: editor("<!-- one\n\ntwo\n-->\n\ntext"))
        XCTAssertNotNil(color)
        XCTAssertNotEqual(color, Theme.NS.label)
    }

    // MARK: - Images

    /// An image is drawn the way up it is.
    func testAnImageIsDrawnUpright() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fovea-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try write(top: NSColor(deviceRed: 1, green: 0, blue: 0, alpha: 1),
                  bottom: NSColor(deviceRed: 0, green: 0, blue: 1, alpha: 1), to: folder.appendingPathComponent("a.png"))

        let controller = editor("![flag](a.png)", at: folder.appendingPathComponent("doc.md"))
        let view = controller.textView
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 800, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = controller.scrollView
        controller.applyColumnLayout()
        controller.scrollView.layoutSubtreeIfNeeded()
        view.textLayoutManager?.textViewportLayoutController.layoutViewport()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.visibleRect))
        view.cacheDisplay(in: view.visibleRect, to: bitmap)
        let x = Int(view.textContainerOrigin.x + 60) * bitmap.pixelsWide / Int(view.visibleRect.width)
        let colors = (0..<bitmap.pixelsHigh).compactMap { bitmap.colorAt(x: x, y: $0)?.usingColorSpace(.deviceRGB) }
        let red = try XCTUnwrap(colors.firstIndex { $0.redComponent > 0.8 && $0.blueComponent < 0.4 })
        let blue = try XCTUnwrap(colors.firstIndex { $0.blueComponent > 0.8 && $0.redComponent < 0.4 })
        XCTAssertLessThan(red, blue, "The top of the image is at the top")
    }

    func testAnImageAddedLaterShowsUp() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fovea-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let document = folder.appendingPathComponent("doc.md")
        let controller = editor("![flag](a.png)", at: document)
        let before: NSParagraphStyle = try XCTUnwrap(attribute(.paragraphStyle, of: "![flag]", in: controller))

        try write(top: NSColor(deviceRed: 1, green: 0, blue: 0, alpha: 1),
                  bottom: NSColor(deviceRed: 0, green: 0, blue: 1, alpha: 1), to: folder.appendingPathComponent("a.png"))
        controller.refreshImages()
        let after: NSParagraphStyle = try XCTUnwrap(attribute(.paragraphStyle, of: "![flag]", in: controller))
        XCTAssertGreaterThan(after.minimumLineHeight, before.minimumLineHeight)
        guard case .loaded = ImageStore.shared.entry(for: "a.png", relativeTo: document) else {
            return XCTFail("The image is there now")
        }
    }

    private func write(top: NSColor, bottom: NSColor, to url: URL) throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 200, pixelsHigh: 200, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        for x in 0..<200 {
            for y in 0..<200 { bitmap.setColor(y < 100 ? top : bottom, atX: x, y: y) }
        }
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
    }

    // MARK: - Undo

    /// Undoing sends no `textDidChange`: the constructs stayed where they were.
    func testUndoRendersTheTextAgain() throws {
        let controller = editor("**bold** word")
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 800, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = controller.scrollView
        let view = controller.textView
        view.setSelectedRange(NSRange(location: 0, length: 0))
        view.insertText("some text ", replacementRange: NSRange(location: NSNotFound, length: 0))
        try XCTUnwrap(view.undoManager).undo()
        XCTAssertEqual(controller.text, "**bold** word\n\nend")
        XCTAssertEqual(controller.spans.first { $0.kind == .strong }?.range, NSRange(location: 0, length: 8))
        window.close()
    }
}
