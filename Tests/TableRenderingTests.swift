// Fovea — a native WYSIWYG markdown editor. Copyright (C) 2026 Elior Pommier.
// Licensed under the GNU GPL v3 or later. See LICENSE.
import XCTest
import AppKit
@testable import Fovea

/// The table grid, **measured against actual layout** (§2.6).
///
/// As with milestone 0, this checks x-coordinates, not intent: a column is
/// aligned if the caret placed at the start of each cell lands at exactly the
/// same x. That is the only assertion that makes sense here: the grid only
/// exists in the kerning of the `|`, and nothing in the buffer would say
/// whether it is straight.
@MainActor
final class TableRenderingTests: XCTestCase {

    /// TextKit rounds to the sub-pixel; the tolerance stays well below the
    /// width of the narrowest character.
    private let tolerance: CGFloat = 0.6

    // MARK: - The assertion that matters

    func testColumnsLineUpAcrossRows() throws {
        // The contents don't have the same length from one row to the next:
        // without a grid, the second column would sit at three different x-coordinates.
        let source = """
        | a | x |
        |---|---|
        | bbbb | y |
        | cc | z |
        """
        let view = try render(source)
        let xs = try ["x", "y", "z"].map { try caretX(atFirstOccurrenceOf: $0, in: source, view: view) }

        XCTAssertEqual(xs[0], xs[1], accuracy: tolerance, "The header row and the first row must align")
        XCTAssertEqual(xs[1], xs[2], accuracy: tolerance, "The rows must align with each other")
    }

    func testTheSecondColumnStartsAfterTheWidestCellOfTheFirst() throws {
        let source = """
        | a | x |
        |---|---|
        | bbbbbbbb | y |
        """
        let view = try render(source)
        let firstColumn = try caretX(atFirstOccurrenceOf: "a", in: source, view: view)
        let secondColumn = try caretX(atFirstOccurrenceOf: "x", in: source, view: view)
        let widest = try width(of: "bbbbbbbb", in: source, view: view)

        // Eight characters plus the gutter: the next column cannot
        // start before that, otherwise "bbbbbbbb" would overflow into it.
        XCTAssertGreaterThan(secondColumn - firstColumn, widest)
    }

    // MARK: - Alignments

    /// **A column is drawn from the edge its delimiter row declares.**
    ///
    /// The colons used to be parsed and then dropped, on the grounds that a
    /// grid whose columns each start somewhere different is harder to scan.
    /// That reasoning holds for a grid one designs and fails for a file one
    /// reads: `--:` exists to line figures up on the right, every other
    /// reader of that file does it, and Fovea did not — so the same table
    /// said two different things depending on where it was opened.
    func testEachColumnIsDrawnFromTheEdgeItsDelimiterDeclares() throws {
        let source = """
        | g | c | d |
        |---|:-:|--:|
        | 1 | 1 | 1 |
        | 1234 | 1234 | 1234 |
        """
        let view = try render(source)
        let short = "| 1 | 1 | 1 |"
        let long = "| 1234 | 1234 | 1234 |"

        let left = (try cellSpan(row: short, column: 0, in: source, view: view),
                    try cellSpan(row: long, column: 0, in: source, view: view))
        XCTAssertEqual(left.0.start, left.1.start, accuracy: tolerance,
                       "A `---` column stays flush left")

        let centre = (try cellSpan(row: short, column: 1, in: source, view: view),
                      try cellSpan(row: long, column: 1, in: source, view: view))
        XCTAssertEqual((centre.0.start + centre.0.end) / 2, (centre.1.start + centre.1.end) / 2,
                       accuracy: tolerance, "A `:-:` column is centred on the same axis")
        XCTAssertGreaterThan(centre.0.start, centre.1.start,
                             "The shorter cell must be pushed in from the left")

        let right = (try cellSpan(row: short, column: 2, in: source, view: view),
                     try cellSpan(row: long, column: 2, in: source, view: view))
        XCTAssertEqual(right.0.end, right.1.end, accuracy: tolerance,
                       "A `--:` column ends on the same edge")
    }

    /// The header follows its column like any other row: a title over a
    /// right-aligned column of figures sits on the right too, which is what
    /// makes the column read as one block.
    func testTheHeaderFollowsTheAlignmentOfItsColumn() throws {
        let source = """
        | left | count |
        |---|--:|
        | a | 1000 |
        """
        let view = try render(source)
        let header = try cellSpan(row: "| left | count |", column: 1, in: source, view: view)
        let body = try cellSpan(row: "| a | 1000 |", column: 1, in: source, view: view)
        XCTAssertEqual(header.end, body.end, accuracy: tolerance)
    }

    /// A grid with no alignment declared is exactly what it was before.
    func testAPlainDelimiterStillDrawsEverythingFromTheLeft() throws {
        let source = """
        | a | b |
        |---|---|
        | 1 | 2 |
        | 1234 | 5678 |
        """
        let view = try render(source)
        for column in 0..<2 {
            let short = try cellSpan(row: "| 1 | 2 |", column: column, in: source, view: view)
            let long = try cellSpan(row: "| 1234 | 5678 |", column: column, in: source, view: view)
            XCTAssertEqual(short.start, long.start, accuracy: tolerance,
                           "Column \(column) must start at the same x on both rows")
        }
    }

    func testACellIsNotGluedToItsRule() throws {
        // A little breathing room between the rule and the first letter: without
        // it, the grid reads like a table of numbers.
        let source = "| a | b |\n|---|---|\n| c | d |"
        let view = try render(source)
        let left = try caretX(at: 0, view: view)
        let text = try caretX(atFirstOccurrenceOf: "a", in: source, view: view)
        XCTAssertGreaterThan(text - left, 2, "Content keeps an indent relative to the edge")
    }

    // MARK: - Row height

    /// **An empty table stays a table.**
    ///
    /// Masked `|` measure a hundredth of a point: a row whose cells are all
    /// empty therefore had no natural height, and the line-spacing multiplier
    /// multiplied that nothingness. The table to fill in from "6 — Tables"
    /// collapsed to three stacked rules, with no row to place the caret in.
    func testAnEmptyTableKeepsClickableRows() throws {
        let full = try lineHeights(in: try render("| a | b |\n|---|---|\n| c | d |"))
        let empty = try lineHeights(in: try render("|  |  |\n|---|---|\n|  |  |"))

        XCTAssertEqual(empty.count, full.count)
        for (index, height) in empty.enumerated() {
            XCTAssertEqual(height, full[index], accuracy: tolerance,
                           "Empty row \(index) must be the height of a full row")
        }
    }

    /// The table occupies **the entire text column**.
    ///
    /// Sized to its content, a table that was just inserted, with every cell
    /// empty, collapsed to a 168-point rule in the middle of a column three
    /// times as wide: there was nowhere visible to click.
    func testATableFillsTheTextColumn() throws {
        let typography = EditorTypography.default
        for source in ["|  |  |  |\n|---|---|---|\n|  |  |  |",
                       "| a | b |\n|---|---|\n| c | d |",
                       "| Pitfall | Symptom | Fix |\n|---|---|---|\n| a | b | c |"] {
            let view = try render(source)
            let storage = try XCTUnwrap(view.textStorage)
            let table = try XCTUnwrap(firstTable(in: source))
            let layout = try XCTUnwrap(TableLayout.measure(table, in: storage,
                                                          typography: typography,
                                                          available: typography.columnWidth))
            XCTAssertEqual(layout.width, typography.columnWidth, accuracy: 3,
                           "The table must fill the entire column: \(source)")
        }
    }

    /// Stretching must not rescue a table that's too wide: that one has its
    /// cells wrapped, and the test is done on its **natural** width.
    func testAnOversizedTableIsStillRefusedBeforeStretching() throws {
        let source = """
        | A column with an endless title | A second one just as long | A third one to finish | And a fourth |
        |---|---|---|---|
        | a | b | c | d |
        """
        let storage = NSTextStorage(string: source, attributes: [.font: EditorTypography.default.body])
        let table = try XCTUnwrap(firstTable(in: source))
        XCTAssertNil(TableLayout.measure(table, in: storage,
                                         typography: .default,
                                         available: EditorTypography.default.columnWidth))
    }

    private func firstTable(in source: String) -> MarkdownTable? {
        for span in MarkdownParser.parse(source).spans {
            if case .table(let table?) = span.kind { return table }
        }
        return nil
    }

    // MARK: - The two states from §2.1

    func testPipesTakeNoWidthWhenTheCaretIsElsewhere() throws {
        let source = "| a | b |\n|---|---|\n| c | d |"
        let view = try render(source)
        let storage = try XCTUnwrap(view.textStorage)

        // The left border `|` of the first row.
        XCTAssertTrue(MarkerMask.isMasked(storage, at: 0))
        // The padding spaces too: it's the grid that provides the spacing.
        XCTAssertTrue(MarkerMask.isMasked(storage, at: 1))
        XCTAssertFalse(MarkerMask.isMasked(storage, at: 2), "\"a\" is content")
    }

    /// **The grid collapses to source under the caret** (§2.6).
    ///
    /// Grid while reading, source while editing. The app once wrote into the
    /// grid directly, with the `|` never reappearing, and paid for it with a
    /// second editor: the caret could land inside a masked marker, so every
    /// caret move had to be corrected after the fact and `⌫` at a cell
    /// boundary intercepted. That machinery is gone, which makes this reveal
    /// load-bearing rather than cosmetic — without it the buffer holds pipes,
    /// padding and a whole `|---|` row that nothing displays, and `⌫` deletes
    /// a character nobody can see.
    func testTheGridCollapsesToSourceUnderTheCaret() throws {
        let source = "| a | b |\n|---|---|\n| c | d |"
        let storage = try XCTUnwrap(render(source, caret: 2).textStorage)

        XCTAssertFalse(MarkerMask.isMasked(storage, at: 0), "The `|` must come back")
        XCTAssertNotNil(storage.attribute(.foveaRevealed, at: 0, effectiveRange: nil))
    }

    /// And the caret elsewhere draws the grid again.
    func testTheGridComesBackWhenTheCaretLeaves() throws {
        let source = "A paragraph.\n\n| a | b |\n|---|---|\n| c | d |"
        let storage = try XCTUnwrap(render(source, caret: 0).textStorage)

        let pipe = (source as NSString).range(of: "|").location
        XCTAssertTrue(MarkerMask.isMasked(storage, at: pipe), "The `|` must be hidden again")
    }

    func testTheDelimiterLineIsShorterThanARow() throws {
        // It shows nothing: its height is that of the rule it carries.
        let source = "| a |\n|---|\n| c |"
        let view = try render(source)
        let heights = try lineHeights(in: view)
        XCTAssertEqual(heights.count, 3)
        XCTAssertLessThan(heights[1], heights[0] * 0.9,
                          "The |---| line must be collapsed, not rendered as a row")
    }

    // MARK: - When there is no grid (§6)

    /// **A table the parser refuses shows every character it is made of.**
    ///
    /// A mistyped delimiter, a missing one, a row with the wrong number of
    /// cells: cmark does not see a table, so no span is produced and no grid
    /// is drawn. What must never happen is the app hiding something anyway —
    /// a `|` masked to zero width in a block it decided not to render would
    /// leave the author looking at text with holes in it and no way to tell.
    ///
    /// §6: no grid is drawn, the source stays displayed as is, and intent is
    /// never guessed at. This test is the "as is" half.
    func testAMalformedTableHidesNothing() throws {
        let malformed = [
            "| a | b |\n|---|--x--|\n| 1 | 2 |",     // a letter in the delimiter
            "| a | b |\n| 1 | 2 |",                   // no delimiter row
            "| a | b | c |\n|---|---|\n| 1 |",       // ragged column counts
            "|a|b|\n|--|\n|1|2|",                    // delimiter too short
        ]
        for source in malformed {
            // A paragraph first, so the caret sits outside: inside the block
            // everything reveals anyway and the test would prove nothing.
            let whole = "Some text.\n\n" + source
            let storage = try XCTUnwrap(render(whole, caret: 0).textStorage)
            let text = storage.mutableString

            for offset in 0..<text.length where text.character(at: offset) == UInt16(UnicodeScalar("|").value) {
                XCTAssertFalse(MarkerMask.isMasked(storage, at: offset),
                               "A `|` was hidden in a block that renders no grid: \(source)")
            }
            XCTAssertEqual(text as String, whole, "The buffer must still hold the source verbatim")
        }
    }

    /// **A table that draws no grid is shown in the fixed-pitch font.**
    ///
    /// When cmark refuses it, the source
    /// is what ends up on screen — and in the body font the pipes do not line
    /// up under each other, so the one thing worth seeing in a broken table,
    /// which cell went wrong, is the hardest thing to see. Monospaced is what
    /// `⌥⌘S` does, and it means the same thing here.
    func testATableWithNoGridIsMonospaced() throws {
        let lead = "Some text.\n\n"
        let mono = EditorTypography.default.codeBlock.fontName
        let body = EditorTypography.default.body.fontName

        let asSource = [
            lead + "| a | b |\n|---|--x--|\n| 1 | 2 |",                       // cmark sees no table
            lead + "| a | b |\n| 1 | 2 |",                                     // no delimiter row
        ]
        for source in asSource {
            let storage = try XCTUnwrap(render(source, caret: 0).textStorage)
            let pipe = (source as NSString).range(of: "|").location
            let font = storage.attribute(.font, at: pipe, effectiveRange: nil) as? NSFont
            XCTAssertEqual(font?.fontName, mono, "A table shown as source must be monospaced")
        }

        // And the two things that must NOT be caught by it.
        let grid = try XCTUnwrap(render(lead + "| a | b |\n|---|---|\n| 1 | 2 |", caret: 0).textStorage)
        let gridPipe = (lead + "|") .count - 1
        XCTAssertEqual((grid.attribute(.font, at: gridPipe, effectiveRange: nil) as? NSFont)?.fontName,
                       body, "A real grid keeps the body font")

        let prose = lead + "a | b is not a table\n\nmore text"
        let proseStorage = try XCTUnwrap(render(prose, caret: 0).textStorage)
        let prosePipe = (prose as NSString).range(of: "|").location
        XCTAssertEqual((proseStorage.attribute(.font, at: prosePipe, effectiveRange: nil) as? NSFont)?.fontName,
                       body, "One pipe in a sentence is a sentence")
    }

    func testAMalformedTableKeepsItsSourceIntact() throws {
        // No grid, no masking: intent is never guessed.
        let source = "| a | b |\n| x | y |\n| 1 | 2 |"
        let view = try render(source)
        let storage = try XCTUnwrap(view.textStorage)
        for offset in 0..<storage.length {
            XCTAssertFalse(MarkerMask.isMasked(storage, at: offset),
                           "Nothing should be masked at offset \(offset)")
        }
    }

    /// A table wider than the column used to fall back to its source: pipes,
    /// dashes and lines cut anywhere. Its cells wrap instead.
    func testATableTooWideForTheColumnWrapsItsCells() throws {
        let wide = String(repeating: "wide words ", count: 12)
        let source = "| \(wide) | \(wide) |\n|---|---|\n| a | b |"
        let view = try render(source)
        let storage = try XCTUnwrap(view.textStorage)

        XCTAssertTrue(MarkerMask.isMasked(storage, at: 0))
        let rows = EditorDecoration.build(from: MarkdownParser.parse(source).spans, in: storage,
                                          typography: .default).filter { if case .tableRow = $0.kind { true } else { false } }
        XCTAssertEqual(rows.count, 2, "The header and the row are both drawn")
        XCTAssertEqual(view.string, source)
    }

    // MARK: - The buffer is never touched (§3.1)

    func testRenderingATableAddsNoCharacter() throws {
        let source = "| a | b |\n|---|---|\n| c | d |"
        let view = try render(source)
        XCTAssertEqual(view.string, source,
                       "The grid is made of attributes alone: not a single character added")
    }

    // MARK: - Helpers

    private func render(_ source: String, caret: Int? = nil) throws -> EditorTextView {
        let view = EditorTextView.make()
        view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        view.textContainer?.size = NSSize(width: 860, height: CGFloat.greatestFiniteMagnitude)
        view.textContainer?.widthTracksTextView = false

        let storage = try XCTUnwrap(view.textStorage)
        storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: source)

        let parsed = MarkdownParser.parse(source)
        let revealed: Set<Int> = caret.map {
            RevealPolicy.revealedIndices(spans: parsed.spans,
                                         selection: NSRange(location: $0, length: 0),
                                         lineRange: parsed.positions.lineRange(containing: $0))
        } ?? []

        MarkdownRenderer(typography: .default)
            .render(storage, spans: parsed.spans, revealed: revealed,
                    in: NSRange(location: 0, length: storage.length))

        let layout = try XCTUnwrap(view.textLayoutManager)
        layout.ensureLayout(for: layout.documentRange)
        return view
    }

    private func caretX(at offset: Int, view: EditorTextView) throws -> CGFloat {
        let layout = try XCTUnwrap(view.textLayoutManager)
        let content = try XCTUnwrap(view.textContentStorage)
        let location = try XCTUnwrap(content.location(content.documentRange.location, offsetBy: offset))

        var x: CGFloat?
        layout.enumerateTextSegments(in: NSTextRange(location: location),
                                     type: .selection, options: []) { _, frame, _, _ in
            x = frame.origin.x
            return false
        }
        return try XCTUnwrap(x, "No segment at offset \(offset)")
    }

    private func caretX(atFirstOccurrenceOf needle: String, in source: String,
                        view: EditorTextView) throws -> CGFloat {
        let range = (source as NSString).range(of: needle)
        XCTAssertNotEqual(range.location, NSNotFound, "\"\(needle)\" not found")
        return try caretX(at: range.location, view: view)
    }

    /// X-coordinate of the first character of a cell, located by its source row.
    private func cellStart(row: String, column: Int, in source: String,
                           view: EditorTextView) throws -> CGFloat {
        let line = (source as NSString).range(of: row)
        XCTAssertNotEqual(line.location, NSNotFound, "Row \"\(row)\" not found")
        // `| a | b |`: the content of column n starts after the (n+1)th
        // `|` and its space.
        var offset = line.location
        var seen = 0
        while seen <= column, offset < line.upperBound {
            if (source as NSString).character(at: offset) == UInt16(UnicodeScalar("|").value) { seen += 1 }
            offset += 1
        }
        return try caretX(at: offset + 1, view: view)
    }

    /// X-coordinates of both ends of a cell's content, located by its source
    /// row. The padding and the `|` are masked, so the end of the content is
    /// where the space before the closing `|` sits.
    private func cellSpan(row: String, column: Int, in source: String,
                          view: EditorTextView) throws -> (start: CGFloat, end: CGFloat) {
        let text = source as NSString
        let line = text.range(of: row)
        XCTAssertNotEqual(line.location, NSNotFound, "Row \"\(row)\" not found")
        let pipe = UInt16(UnicodeScalar("|").value)

        var offset = line.location
        var seen = 0
        while seen <= column, offset < line.upperBound {
            if text.character(at: offset) == pipe { seen += 1 }
            offset += 1
        }
        let start = offset + 1
        var end = start
        while end < line.upperBound, text.character(at: end) != pipe { end += 1 }
        return (try caretX(at: start, view: view), try caretX(at: end - 1, view: view))
    }

    /// Rendered width of a fragment, measured between its two ends.
    private func width(of needle: String, in source: String, view: EditorTextView) throws -> CGFloat {
        let range = (source as NSString).range(of: needle)
        XCTAssertNotEqual(range.location, NSNotFound, "\"\(needle)\" not found")
        return try caretX(at: range.upperBound, view: view) - caretX(at: range.location, view: view)
    }

    private func lineHeights(in view: EditorTextView) throws -> [CGFloat] {
        let layout = try XCTUnwrap(view.textLayoutManager)
        var heights: [CGFloat] = []
        layout.enumerateTextLayoutFragments(from: layout.documentRange.location, options: []) { fragment in
            heights.append(fragment.layoutFragmentFrame.height)
            return true
        }
        return heights
    }
}
