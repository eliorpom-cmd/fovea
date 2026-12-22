// Fovea — a native WYSIWYG markdown editor. Copyright (C) 2026 Elior Pommier.
// Licensed under the GNU GPL v3 or later. See LICENSE.
import AppKit
import XCTest
@testable import Fovea

/// The incremental render against the full one.
///
/// Typing only re-parses the block it happens in. The one thing that must
/// hold, whatever is typed wherever, is that the result is the one a reload
/// of the file would give. Rather than guess which edits break that, this
/// makes a few hundred of them, always the same ones.
@MainActor
final class IncrementalRenderTests: XCTestCase {

    private struct Generator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state ^ (state >> 33)
        }
    }

    private static let source = """
    # Title with `code`

    A paragraph with **bold**, a [link](https://example.com), a [reference][ref] and \\*escaped\\*.

    Underlined
    ---
    right below

    - one
    - two

      second paragraph
      - nested

        ```swift
        let a = 1
        ```
    - > quoted

    1. first
       | x | y |
       |---|---|
       | 1 | 2 |
    2. second

    > quote
    > > deeper
    > - item
    >   more

    | a | b |
    |:-:|--:|
    | **c** | `d` |

    - [ ] todo
    - [x] done

    <div>

    html

    </div>

    <!-- a

    comment -->

    ```js
    const x = 1

    const y = 2
    ```

    Note[^1] and ![pic](nothing.png)

    [^1]: The note.

    ***

    Last words here.

    [ref]: https://example.org "Ref"
    """

    private static let pieces = ["a", " ", "\n", "\n\n", "*", "**", "`", "```\n", "#", "# ", "- ", "> ", "|", "  ",
                                 "1. ", "[", "](", "---\n", "===\n", "<!--", "-->", "<div>", "é", "👨‍👩‍👧", "\\", "[ref]: x\n", "~~"]

    private func makeEditor(_ text: String) -> EditorController {
        let controller = EditorController(typography: .default)
        controller.scrollView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        controller.setText(text)
        return controller
    }

    private func run(seed: UInt64, steps: Int) throws {
        var random = Generator(state: seed)
        let controller = makeEditor(Self.source)
        let view = controller.textView
        for step in 0..<steps {
            let text = view.string as NSString
            let before = text as String
            var range = NSRange(location: Int.random(in: 0...text.length, using: &random), length: 0)
            var piece = Self.pieces.randomElement(using: &random)!
            if Bool.random(using: &random) {
                range.length = min(Int.random(in: 1...12, using: &random), text.length - range.location)
                if Bool.random(using: &random) { piece = "" }
            }
            // Never half of an emoji: AppKit wouldn't let a keyboard do it.
            range = range.length > 0 ? text.rangeOfComposedCharacterSequences(for: range)
                : NSRange(location: text.length > range.location
                    ? text.rangeOfComposedCharacterSequence(at: range.location).location : range.location, length: 0)
            guard view.shouldChangeText(in: range, replacementString: piece) else { continue }
            view.textStorage?.replaceCharacters(in: range, with: piece)
            view.didChangeText()

            if let difference = differenceWithAFullRender(controller) {
                XCTFail("seed \(seed), step \(step): \(piece.debugDescription) over \(range) "
                        + "in …\(context(before, around: range))…: \(difference)")
                return
            }
        }
    }

    private func context(_ text: String, around range: NSRange) -> String {
        let source = text as NSString
        let start = max(0, range.location - 25)
        let end = min(source.length, range.upperBound + 25)
        return source.substring(with: NSRange(location: start, length: end - start)).debugDescription
    }

    private func differenceWithAFullRender(_ controller: EditorController) -> String? {
        let storage = controller.textView.textStorage!
        let incremental = NSAttributedString(attributedString: storage)
        let spans = Set(controller.spans.map(describe))
        let decorations = controller.textView.decorations.map(describe).sorted()
        controller.rebuild()
        let fresh = Set(controller.spans.map(describe))
        guard spans == fresh else {
            return "constructs left over \(spans.subtracting(fresh).sorted().prefix(3)), missing \(fresh.subtracting(spans).sorted().prefix(3))"
        }
        let redone = controller.textView.decorations.map(describe).sorted()
        guard decorations == redone else { return "decorations \(Set(decorations).symmetricDifference(redone).sorted().prefix(4))" }

        for index in 0..<storage.length {
            let old = incremental.attributes(at: index, effectiveRange: nil)
            let new = storage.attributes(at: index, effectiveRange: nil)
            for key in Set(old.keys).union(new.keys) where key.rawValue != "NSOriginalFont" {
                let (a, b) = (old[key] as? NSObject, new[key] as? NSObject)
                if a != b { return "attribute \(key.rawValue) at \(index) \(context(storage.string, around: NSRange(location: index, length: 0))): \(brief(a)) / \(brief(b))" }
            }
        }
        return nil
    }

    private func brief(_ value: NSObject?) -> String {
        guard let style = value as? NSParagraphStyle else { return String(String(describing: value).prefix(80)) }
        return "[\(style.firstLineHeadIndent) \(style.headIndent) \(style.lineHeightMultiple) \(style.minimumLineHeight) "
            + "\(style.paragraphSpacingBefore) \(style.paragraphSpacing) \(style.tailIndent) \(style.lineBreakMode.rawValue)]"
    }

    private func describe(_ span: SyntaxSpan) -> String {
        "\(span.range) \(span.layoutRange) \(span.indents) \(span.kind) \(span.markers) \(span.content) \(span.listLevel) \(span.quoteLevel)"
    }

    private func describe(_ decoration: EditorDecoration) -> String {
        // A drawn row holds its laid-out cells: its range is enough here.
        if case .tableRow = decoration.kind { return "\(decoration.range) row" }
        return "\(decoration.range) \(decoration.kind)"
    }

    func testRandomEditsMatchAFullRender() throws {
        for seed in UInt64(1)...16 { try run(seed: seed, steps: 30) }
    }

    /// Rendering twice changes nothing.
    func testRenderingIsStable() {
        XCTAssertNil(differenceWithAFullRender(makeEditor(Self.source)))
    }

    /// "Replace All" is several edits for a single notification.
    func testSeveralEditsAtOnce() throws {
        let controller = makeEditor(Self.source)
        let storage = try XCTUnwrap(controller.textView.textStorage)
        storage.beginEditing()
        storage.replaceCharacters(in: (storage.string as NSString).range(of: "Last words"), with: "The very last words")
        storage.endEditing()
        storage.beginEditing()
        storage.replaceCharacters(in: (storage.string as NSString).range(of: "**bold**"), with: "b")
        storage.endEditing()
        controller.textView.didChangeText()
        XCTAssertNil(differenceWithAFullRender(controller))
    }
}
