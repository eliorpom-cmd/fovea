// Fovea — a native WYSIWYG markdown editor. Copyright (C) 2026 Elior Pommier.
// Licensed under the GNU GPL v3 or later. See LICENSE.
import AppKit

/// A table too wide for the text column, with its cells wrapped.
///
/// # Why a second kind of grid
///
/// `TableLayout` places the cells with kerning, on the text itself: a row is
/// one line of text, so it can't wrap, and a table wider than the column fell
/// back to its source. That is most real tables — three columns of short
/// sentences are enough — and the source of a wide table, wrapped by the
/// window, is the least readable thing the app could show.
///
/// Here the row's text is hidden, its line is given the height the wrapped
/// cells need, and the cells are **drawn** into it: exactly what an image does
/// (`ImageStore`), and for the same reason. Not a character is added to the
/// buffer (§3.1), and the caret entering the table brings its source back.
@MainActor
struct WrappedTable {

    struct Row {
        var cells: [NSAttributedString]
        var height: CGFloat
    }

    /// The x-coordinate and width of each column's text.
    var columnOrigins: [CGFloat]
    var columnWidths: [CGFloat]
    var gutter: CGFloat
    var width: CGFloat
    /// Air above and below the text of a row.
    var padding: CGFloat
    var rows: [Row]

    /// Rules between columns, and the two edges.
    var separators: [CGFloat] {
        [0] + columnOrigins.dropFirst().map { ($0 - gutter / 2).rounded() } + [(width - 1).rounded()]
    }

    /// The layout of a table, or `nil` when the column is too narrow to give
    /// each of its columns a few letters. Its source is shown then.
    static func measure(_ table: MarkdownTable, in text: NSString,
                        typography: EditorTypography, available: CGFloat) -> WrappedTable? {
        guard table.columnCount > 0, let first = table.rows.first, let last = table.rows.last,
              last.line.upperBound <= text.length else { return nil }
        let source = NSRange(location: first.line.location, length: last.line.upperBound - first.line.location)
        let key = Cache.Key(source: text.substring(with: source), typography: typography, available: available)
        if let hit = Cache.shared.tables[key] { return hit }

        let renderer = MarkdownRenderer(typography: typography)
        let cells = table.rows.enumerated().map { index, row in
            (0..<table.columnCount).map { column -> NSAttributedString in
                guard column < row.cells.count else { return NSAttributedString() }
                return renderer.cellText(text.substring(with: row.cells[column].content),
                                         isHeader: index == 0, alignment: table.alignment(of: column))
            }
        }

        let gutter = (typography.bodySize * 1.25).rounded()
        let room = available - gutter * CGFloat(table.columnCount)
        let natural = (0..<table.columnCount).map { column in
            cells.map { $0[column].size().width.rounded(.up) + 1 }.max() ?? 0
        }
        guard let widths = share(room, between: natural, atLeast: typography.bodySize * 3) else {
            Cache.shared.store(nil, for: key)
            return nil
        }

        var origins: [CGFloat] = []
        var cursor = gutter / 2
        for width in widths {
            origins.append(cursor)
            cursor += width + gutter
        }
        let padding = (typography.bodySize * 0.4).rounded()
        let line = (typography.body.ascender - typography.body.descender).rounded(.up)
        let rows = cells.map { row in
            let heights = zip(row, widths).map { height(of: $0, width: $1) }
            return Row(cells: row, height: max(line, heights.max() ?? 0) + padding * 2)
        }
        let result = WrappedTable(columnOrigins: origins, columnWidths: widths, gutter: gutter,
                                  width: cursor - gutter / 2, padding: padding, rows: rows)
        Cache.shared.store(result, for: key)
        return result
    }

    /// Splits the room between the columns: the ones that fit in an equal
    /// share keep their natural width, the others divide what is left.
    static func share(_ room: CGFloat, between natural: [CGFloat], atLeast minimum: CGFloat) -> [CGFloat]? {
        var widths = natural
        var open = Set(natural.indices)
        var left = room
        while !open.isEmpty {
            let equal = left / CGFloat(open.count)
            let fitting = open.filter { natural[$0] <= equal }
            guard fitting.isEmpty else {
                for column in fitting { left -= natural[column] }
                open.subtract(fitting)
                continue
            }
            guard equal >= minimum else { return nil }
            for column in open { widths[column] = equal.rounded(.down) }
            return widths
        }
        // Everything fits: what is left goes to the columns equally, as it
        // does in a grid that didn't need wrapping.
        let extra = (left / CGFloat(max(1, natural.count))).rounded(.down)
        return widths.map { $0 + max(0, extra) }
    }

    /// Where a cell's text goes, from the top left corner of its row.
    func frame(ofColumn column: Int, inRow row: Int) -> NSRect {
        NSRect(x: columnOrigins[column], y: padding,
               width: columnWidths[column], height: rows[row].height - padding * 2)
    }

    /// The link under a point of a row, if there is one.
    func link(at point: NSPoint, inRow row: Int) -> URL? {
        guard let column = columnOrigins.indices.first(where: {
            frame(ofColumn: $0, inRow: row).contains(point)
        }) else { return nil }
        let frame = frame(ofColumn: column, inRow: row)
        let storage = NSTextStorage(attributedString: rows[row].cells[column])
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: frame.width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        let local = NSPoint(x: point.x - frame.minX, y: point.y - frame.minY)
        let glyph = layout.glyphIndex(for: local, in: container)
        guard storage.length > 0,
              layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container).contains(local)
        else { return nil }
        return storage.attribute(.link, at: layout.characterIndexForGlyph(at: glyph),
                                 effectiveRange: nil) as? URL
    }

    private static func height(of text: NSAttributedString, width: CGFloat) -> CGFloat {
        guard text.length > 0 else { return 0 }
        return text.boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude),
                                 options: [.usesLineFragmentOrigin, .usesFontLeading]).height.rounded(.up)
    }

    /// The decorations are rebuilt on every keystroke, for every table of the
    /// document: measuring wrapped text that often would not hold (§9).
    @MainActor
    final class Cache {
        static let shared = Cache()

        struct Key: Hashable {
            var source: String
            var typography: EditorTypography
            var available: CGFloat
        }

        fileprivate var tables: [Key: WrappedTable?] = [:]

        fileprivate func store(_ table: WrappedTable?, for key: Key) {
            // Typing in a table leaves one entry per keystroke behind.
            if tables.count > 200 { tables.removeAll(keepingCapacity: true) }
            tables[key] = .some(table)
        }

        func clear() { tables.removeAll() }
    }
}
