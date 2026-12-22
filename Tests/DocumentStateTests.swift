// Fovea — a native WYSIWYG markdown editor. Copyright (C) 2026 Elior Pommier.
// Licensed under the GNU GPL v3 or later. See LICENSE.
import AppKit
import XCTest
@testable import Fovea

/// The document's "edited" state, which is what decides whether closing a
/// window asks to save — and whether a change made elsewhere is loaded.
@MainActor
final class DocumentStateTests: XCTestCase {

    private func open(_ text: String) throws -> (MarkdownDocument, EditorTextView, URL) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fovea-\(UUID().uuidString).md")
        try Data(text.utf8).write(to: url)
        let document = try MarkdownDocument(contentsOf: url, ofType: "net.daringfireball.markdown")
        document.makeWindowControllers()
        let controller = try XCTUnwrap(document.windowControllers.first as? DocumentWindowController)
        addTeardownBlock { @MainActor in
            document.updateChangeCount(.changeCleared)
            controller.window?.delegate = nil
            document.close()
            try? FileManager.default.removeItem(at: url)
        }
        return (document, controller.editor.textView, url)
    }

    private func type(_ text: String, in view: EditorTextView) async throws {
        view.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        try await settle()
    }

    private func settle() async throws { try await Task.sleep(for: .milliseconds(80)) }

    func testUndoingEverythingLeavesTheDocumentUnedited() async throws {
        let (document, view, _) = try open("Hello\n")
        XCTAssertFalse(document.isDocumentEdited)
        try await type("x", in: view)
        XCTAssertTrue(document.isDocumentEdited)
        view.undoManager?.undo()
        try await settle()
        XCTAssertEqual(view.string, "Hello\n")
        XCTAssertFalse(document.isDocumentEdited, "Nothing differs from the file any more")
    }

    func testTypingAfterASaveIsAChange() async throws {
        let (document, view, url) = try open("Hello\n")
        try await type("a", in: view)
        document.save(withDelegate: nil, didSave: nil, contextInfo: nil)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), view.string)
        XCTAssertFalse(document.isDocumentEdited)
        // Straight on, as when autosave falls in the middle of a word.
        try await type("b", in: view)
        XCTAssertTrue(document.isDocumentEdited)
        view.undoManager?.undo()
        try await settle()
        XCTAssertFalse(document.isDocumentEdited, "Back to what was saved")
        view.undoManager?.undo()
        try await settle()
        XCTAssertTrue(document.isDocumentEdited, "And past it, the file is ahead of the text")
    }

    func testAShortcutIsAChange() async throws {
        let (document, view, _) = try open("- [ ] task\n")
        view.setSelectedRange(NSRange(location: 8, length: 0))
        let controller = try XCTUnwrap(document.windowControllers.first as? DocumentWindowController)
        controller.editor.toggleTaskAtCaret()
        try await settle()
        XCTAssertEqual(view.string, "- [x] task\n")
        XCTAssertTrue(document.isDocumentEdited)
    }
}
