// Fovea — a native WYSIWYG markdown editor. Copyright (C) 2026 Elior Pommier.
// Licensed under the GNU GPL v3 or later. See LICENSE.
import AppKit
import XCTest
@testable import Fovea

/// Whole gestures, typed key by key in a real editor: what ends up in the
/// file is what is checked.
@MainActor
final class TypingGestureTests: XCTestCase {

    private func editor(_ text: String, caretAfter anchor: String? = nil) -> EditorController {
        let controller = EditorController(typography: .default)
        controller.scrollView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        controller.setText(text)
        let source = text as NSString
        let caret = anchor.map { source.range(of: $0).upperBound } ?? source.length
        controller.textView.setSelectedRange(NSRange(location: caret, length: 0))
        return controller
    }

    private func type(_ keys: String, in controller: EditorController) {
        for key in keys {
            switch key {
            case "\n": controller.textView.insertNewline(nil)
            case "\t": controller.textView.insertTab(nil)
            default: controller.textView.insertText(String(key), replacementRange: NSRange(location: NSNotFound, length: 0))
            }
        }
    }

    private func result(of keys: String, in text: String = "", after anchor: String? = nil) -> String {
        let controller = editor(text, caretAfter: anchor)
        type(keys, in: controller)
        return controller.text
    }

    private func select(_ target: String, in controller: EditorController) {
        controller.textView.setSelectedRange((controller.text as NSString).range(of: target))
    }

    // MARK: - Closing halves that shouldn't be there

    func testAStarAndASpaceIsABullet() {
        XCTAssertEqual(result(of: "* item"), "* item")
        XCTAssertEqual(result(of: "2 * 3"), "2 * 3")
        XCTAssertEqual(result(of: "an *italic* word"), "an *italic* word")
        XCTAssertEqual(result(of: "a **bold** word"), "a **bold** word")
    }

    func testOneTildeMeansAbout() {
        XCTAssertEqual(result(of: "~5 euros"), "~5 euros")
        XCTAssertEqual(result(of: "~~gone~~ here"), "~~gone~~ here")
    }

    // MARK: - Code blocks

    func testTheLanguageIsTypedOnTheFence() {
        XCTAssertEqual(result(of: "```js\nconst a"), "```js\nconst a\n```")
        XCTAssertEqual(result(of: "~~~\nplain"), "~~~\nplain\n~~~")
    }

    func testAListInsideCodeIsNotContinued() {
        XCTAssertEqual(result(of: "\nb", in: "```yaml\n- a\n```", after: "- a"), "```yaml\n- a\nb\n```")
    }

    // MARK: - Return

    func testAQuoteContinuesThenEnds() {
        XCTAssertEqual(result(of: "\nmore", in: "> quote"), "> quote\n> more")
        XCTAssertEqual(result(of: "\n\nout", in: "> quote"), "> quote\n\nout")
        XCTAssertEqual(result(of: "\nb", in: "> - a"), "> - a\n> - b")
        XCTAssertEqual(result(of: "\nb", in: "> > a"), "> > a\n> > b")
    }

    func testCuttingAnItemLeavesNoSpaceBehind() {
        XCTAssertEqual(result(of: "\n", in: "- alpha beta", after: "alpha"), "- alpha\n- beta")
    }

    func testReturnOverASelectionContinuesTheList() {
        let controller = editor("- one two three")
        select("two", in: controller)
        type("\n", in: controller)
        XCTAssertEqual(controller.text, "- one \n- three")
    }

    func testInsertingANumberMovesTheNextOnes() {
        XCTAssertEqual(result(of: "\nnew", in: "1. a\n2. b\n   - sub\n3. c", after: "a"),
                       "1. a\n2. new\n3. b\n   - sub\n4. c")
        XCTAssertEqual(result(of: "\nnew", in: "1. a\n1. b", after: "a"), "1. a\n2. new\n1. b",
                       "A list that doesn't count is left as written")
    }

    // MARK: - Tab

    func testANumberedItemNestsUnderTheOneAbove() {
        XCTAssertEqual(result(of: "\t", in: "1. a\n2. b"), "1. a\n   2. b")
        XCTAssertEqual(result(of: "\t", in: "- a\n  - b"), "- a\n  - b", "As deep as it can go")
    }

    func testTabMovesEverySelectedItemAndItsChildren() {
        let controller = editor("- a\n- b\n- c\n  - d\n- e")
        select("b\n- c", in: controller)
        controller.textView.insertTab(nil)
        XCTAssertEqual(controller.text, "- a\n  - b\n  - c\n    - d\n- e")
        controller.textView.insertBacktab(nil)
        XCTAssertEqual(controller.text, "- a\n- b\n- c\n  - d\n- e")
    }

    // MARK: - Delete

    func testBackspaceInAQuoteJoinsTheLineAbove() {
        let controller = editor("> a\n> b\n> c", caretAfter: "\n> ")
        controller.textView.deleteBackward(nil)
        XCTAssertEqual(controller.text, "> ab\n> c")
    }

    // MARK: - Bold

    func testBoldGoesAroundTheWordsOnly() {
        for (text, selection, expected) in [
            ("one word here", "word ", "one **word** here"),
            ("one\n\ntwo", "one\n\ntwo", "**one**\n\n**two**"),
            ("- one\n- two", "- one\n- two", "- **one**\n- **two**"),
            ("# Title", "# Title", "# **Title**"),
        ] {
            let controller = editor(text)
            select(selection, in: controller)
            controller.wrapSelection(with: "**")
            XCTAssertEqual(controller.text, expected)
            controller.wrapSelection(with: "**")
            XCTAssertEqual(controller.text, text, "And the same shortcut takes it off")
        }
    }

    func testBoldInsideAWordTakesTheWord() {
        let controller = editor("one word here", caretAfter: "wo")
        controller.wrapSelection(with: "**")
        XCTAssertEqual(controller.text, "one **word** here")
        XCTAssertEqual(controller.textView.selectedRange(), NSRange(location: 8, length: 0))
        controller.wrapSelection(with: "**")
        XCTAssertEqual(controller.text, "one word here")
    }

    func testTheShortcutLeavesTheBoldItOpened() {
        let controller = editor("")
        controller.wrapSelection(with: "**")
        type("bold", in: controller)
        controller.wrapSelection(with: "**")
        type(" then", in: controller)
        XCTAssertEqual(controller.text, "**bold** then")
    }

    // MARK: - Headings

    func testAHeadingGoesAfterTheBullet() {
        for (text, expected) in [("- item", "- ## item"), ("> quote", "> ## quote"), ("Title\n===", "## Title")] {
            let controller = editor(text, caretAfter: "e")
            controller.setHeadingLevel(2)
            XCTAssertEqual(controller.text, expected)
        }
    }

    // MARK: - Paste

    func testWindowsLineEndingsAreNotPasted() {
        let controller = editor("")
        controller.textView.insertPasted("a\r\nb\rc")
        XCTAssertEqual(controller.text, "a\nb\nc")
        controller.textView.insertPasted("*")
        XCTAssertEqual(controller.text, "a\nb\nc*", "A pasted star opens nothing")
    }

    func testCodeEditorColoursAreNotFormatting() {
        let html = """
        <meta charset='utf-8'><div style="color: #ccc;font-family: Menlo, monospace;white-space: pre;">\
        <div><span>some notes</span></div></div>
        """
        XCTAssertTrue(PasteConversion.comesFromACodeEditor(Data(html.utf8), type: .html))
        XCTAssertFalse(PasteConversion.comesFromACodeEditor(Data("<pre>code</pre>".utf8), type: .html))
    }
}
