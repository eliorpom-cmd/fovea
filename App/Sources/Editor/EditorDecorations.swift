// Fovea — a native WYSIWYG markdown editor. Copyright (C) 2026 Elior Pommier.
// Licensed under the GNU GPL v3 or later. See LICENSE.
import AppKit

/// What is **drawn** rather than written.
///
/// # Why this layer exists
///
/// Masking `- ` makes the dash disappear, but doesn't make any
/// bullet appear. And §3.1 forbids inserting even a single character into the buffer:
/// a `•` added to the text would end up in the file.
///
/// The way out is to **draw behind the text**. The bullet, the blockquote
/// bar, the horizontal rule and the code block background don't exist
/// anywhere in the document: they're marks applied by the editor, the same
/// way a caret is.
///
/// The code block background gains quality this way too. A `.backgroundColor`
/// applied character by character produces a jagged fringe that stops at the
/// last character of each line; drawn instead, it's a clean rounded rectangle
/// that covers the whole column.
struct EditorDecoration {

    enum Kind: Equatable {
        /// Vertical bar to the left of a blockquote.
        case quoteBar
        /// Bullet or number of a list item, drawn in the indent.
        case listMarker(String)
        /// Checkbox of a task list.
        case checkbox(checked: Bool)
        /// Horizontal rule from a `---`.
        case rule
        /// The hairline that closes a level-1 or level-2 heading.
        case headingRule
        /// Rounded background of a code block.
        case codeBackground
        /// An image rendered inline (§4.4).
        case image(source: String, alt: String)
        /// Rounded background of a run of inline code.
        case inlineCode
        /// One of a table's horizontal rules (§2.6). `drop` lowers it so the
        /// text falls in the middle of its row: see
        /// `MarkdownRenderer.rowRuleOffset`.
        case tableRule(TableRule, width: CGFloat, drop: CGFloat)
        /// The cells of a row whose text wraps: see `WrappedTable`.
        case tableRow(WrappedTableRow)
        /// The vertical rules between columns, spanning the full height of the
        /// table. The x-coordinates come from `TableLayout`, the same one that
        /// applied the kerning: the rules therefore land exactly between the
        /// columns, not beside them.
        case tableColumns(x: [CGFloat], drop: CGFloat)

        /// Marks that introduce an item and belong next to its first line,
        /// however many lines the item wraps onto.
        var sitsOnFirstLine: Bool {
            switch self {
            case .listMarker, .checkbox: true
            default: false
            }
        }

        /// Marks placed from the column's edge and the indent of the blocks
        /// around them, whatever the text they rest on does: a revealed `## `
        /// or a hidden cell must not move a rule.
        var hangsFromTheColumn: Bool {
            switch self {
            case .tableRule, .tableColumns, .tableRow, .image: true
            default: false
            }
        }
    }

    /// One row of a wrapped table, ready to draw.
    struct WrappedTableRow: Equatable {
        var table: WrappedTable
        var index: Int

        nonisolated static func == (a: Self, b: Self) -> Bool { false }
    }

    /// Where a horizontal rule sits within the range that carries it.
    ///
    /// # What changed, and why
    ///
    /// There used to be only three — top, under the header, bottom — on the
    /// grounds that "a full frame with vertical lines would look like a spreadsheet
    /// in the middle of a text". The intent was good, the result
    /// wasn't: without separation, the cells **aren't visible**. Three
    /// columns aligned with nothing between them read like three lists
    /// placed side by side, not like a table.
    ///
    /// The grid is therefore complete — a rule under every row, one between
    /// every column — but drawn in the separator color, at 10%:
    /// enough to structure, too little to add noise. Discretion is achieved
    /// through the weight of the line, not its absence.
    enum TableRule: Equatable {
        /// At the top of the first row.
        case top
        /// In the middle of the delimiter row, whose height has been reduced
        /// to make exactly this much room for it. Bolder than the others.
        case header
        /// Under a content row.
        case row
        /// Under the last row.
        case bottom
    }

    var kind: Kind
    /// The text range the mark relies on to find its position.
    var range: NSRange
    /// Indent of the blocks the mark sits in, in points.
    var indent: CGFloat
}

extension EditorDecoration {

    /// Builds decorations from the detected constructs.
    ///
    /// - Parameter revealed: the constructs the caret touches.
    ///
    /// # The rule: a drawn mark **replaces** a masked source
    ///
    /// A mark exists only because its syntax is hidden. As soon as the
    /// source reappears, the mark must therefore disappear, otherwise the screen
    /// shows the same thing twice — and that was the case: a list item
    /// under the caret showed `• - An item`, the bullet drawn by the editor
    /// right next to the file's dash. See also the bullet and dash of a
    /// horizontal rule, whose drawn line used to strike through the reappeared `---`.
    ///
    /// Two exceptions, and they're justified: a blockquote's bar and a
    /// code block's background **replace** nothing — they frame a block, and
    /// that block exists just as much under the caret as anywhere else.
    @MainActor
    static func build(from spans: [SyntaxSpan],
                      in storage: NSTextStorage,
                      typography: EditorTypography,
                      availableWidth: CGFloat? = nil,
                      revealed: Set<Int> = []) -> [EditorDecoration] {
        let text = storage.mutableString
        var decorations: [EditorDecoration] = []
        for (index, span) in spans.enumerated() {
            let isRevealed = revealed.contains(index)
            switch span.kind {
            // The grid goes away under the caret like any other mark: what is
            // shown then is the source, in a font whose columns are not the
            // grid's, and the rules used to run through the words.
            case .table(let table?) where !isRevealed:
                decorations.append(contentsOf: grid(for: table, span: span, in: storage, typography: typography,
                                                    availableWidth: availableWidth))
            case .blockQuote:
                decorations.append(EditorDecoration(kind: .quoteBar,
                                                    range: span.range,
                                                    indent: typography.indent(for: span)))

            case .listItem(let marker) where !isRevealed:
                decorations.append(EditorDecoration(
                    kind: .listMarker(symbol(for: marker)),
                    range: span.content,
                    indent: typography.indent(for: span)))

            case .taskItem(_, let checked) where !isRevealed:
                decorations.append(EditorDecoration(
                    kind: .checkbox(checked: checked),
                    range: span.content,
                    indent: typography.indent(for: span)))

            case .thematicBreak where !isRevealed:
                decorations.append(EditorDecoration(kind: .rule, range: span.range,
                                                    indent: typography.indent(for: span)))

            // The rule under `#` and `##`, the one every preview draws. It
            // stays under the caret: like the blockquote's bar and the code
            // block's background, it **replaces** no syntax — it separates
            // two sections, and they are just as separate while being
            // edited.
            //
            // It is carried by the heading's *content*, not by its range: a
            // `setext` heading's range includes the `===` row underneath,
            // and a rule hung from the bottom of that would land a line
            // lower than the title it closes.
            case .heading(let level) where level <= 2:
                decorations.append(EditorDecoration(kind: .headingRule,
                                                    range: span.content,
                                                    indent: typography.indent(for: span)))

            case .codeBlock:
                decorations.append(EditorDecoration(kind: .codeBackground,
                                                    range: span.range,
                                                    indent: typography.indent(for: span)))

            case .inlineCode:
                decorations.append(EditorDecoration(kind: .inlineCode, range: span.content, indent: 0))

            // An inline image isn't drawn: there's no reserved
            // space to put it in. See `MarkdownRenderer.isBlockImage`.
            case .image(let source, let alt)
                where !isRevealed && MarkdownRenderer.isBlockImage(span, in: text):
                decorations.append(EditorDecoration(kind: .image(source: source, alt: alt),
                                                    range: span.range,
                                                    indent: typography.indent(for: span)))

            default:
                break
            }
        }
        return decorations
    }

    /// Does this construct have a drawn mark that depends on its reveal
    /// state?
    ///
    /// Used by the caret-movement cycle, which must rebuild the
    /// decoration layer only when it has actually changed — this is
    /// the app's most frequent operation (§9).
    static func hasRevealDependentMark(_ kind: SyntaxSpan.Kind) -> Bool {
        switch kind {
        case .table, .listItem, .taskItem, .thematicBreak, .image: true
        default: false
        }
    }

    /// A table's grid, or nothing when there is no room for one — in which
    /// case the render shows the source, which must not be framed as a grid.
    @MainActor
    private static func grid(for table: MarkdownTable, span: SyntaxSpan,
                             in storage: NSTextStorage,
                             typography: EditorTypography,
                             availableWidth: CGFloat?) -> [EditorDecoration] {
        // The same width used to apply the kerning: two different
        // measurements would give rules that land beside the columns.
        let renderer = MarkdownRenderer(typography: typography, availableWidth: availableWidth)
        guard let grid = renderer.grid(for: table, span: span, in: storage),
              let first = table.rows.first, let last = table.rows.last else { return [] }

        let indent = typography.indent(for: span)
        let width: CGFloat
        let drop: CGFloat
        let separators: [CGFloat]
        var decorations: [EditorDecoration] = []
        switch grid {
        case .inline(let layout):
            width = layout.width
            drop = MarkdownRenderer.rowRuleOffset(typography)
            // The rules between columns, **plus the two edges**. Without them the grid
            // was open on the left and right: the horizontal rules
            // stopped in mid-air, and a table read like underlined
            // lines rather than a box.
            separators = (0..<table.columnCount).compactMap { layout.separatorX(before: $0) }
                + [0, (width - 1).rounded()]
        case .wrapped(let layout):
            width = layout.width
            // The row has the height of its cells, which carry their own air.
            drop = 0
            separators = layout.separators
            for (index, row) in table.rows.enumerated() where index < layout.rows.count {
                decorations.append(EditorDecoration(kind: .tableRow(WrappedTableRow(table: layout, index: index)),
                                                    range: row.line, indent: indent))
            }
        }

        decorations += [
            EditorDecoration(kind: .tableRule(.top, width: width, drop: drop), range: first.line, indent: indent),
            EditorDecoration(kind: .tableRule(.header, width: width, drop: drop), range: table.delimiter, indent: indent),
            EditorDecoration(kind: .tableRule(.bottom, width: width, drop: drop), range: last.line, indent: indent),
        ]
        // A rule under every row except the last — the bottom rule is
        // already there, and two lines at the same spot are visible.
        for row in table.rows.dropFirst().dropLast() {
            decorations.append(EditorDecoration(kind: .tableRule(.row, width: width, drop: drop),
                                                range: row.line, indent: indent))
        }
        decorations.append(EditorDecoration(kind: .tableColumns(x: separators, drop: drop),
                                            range: NSRange(location: first.line.location,
                                                           length: last.line.upperBound - first.line.location),
                                            indent: indent))
        return decorations
    }

    /// A bulleted list's bullet is always `•`, whatever character it's
    /// written with: `-`, `*` and `+` mean the same thing, and rendering three
    /// different symbols would suggest three different lists.
    ///
    /// A numbered list's number, on the other hand, is the one from the file, not
    /// one the editor would recalculate: a document where the author wrote `1.` on
    /// every line must read exactly as they wrote it.
    private static func symbol(for marker: SyntaxSpan.ListMarker) -> String {
        switch marker {
        case .bullet: "•"
        case .ordered(let number, let delimiter): "\(number)\(delimiter)"
        }
    }
}

// MARK: - Drawing

@MainActor
struct DecorationPainter {

    var typography: EditorTypography
    /// The document's location, to resolve relative image paths.
    var documentURL: URL?

    /// The x a bullet or a number is hung from.
    ///
    /// Normally the item's text. But in `1. > Quote`, the quote pushes that
    /// text one `quoteIndent` further right: the number stays with its item,
    /// otherwise it lands on the quote's bar.
    static func markerAnchor(textX: CGFloat, itemX: CGFloat) -> CGFloat {
        min(textX, itemX)
    }

    /// Draws the marks in the view, behind the text.
    ///
    /// - Parameter dirtyRect: in view coordinates. Off-screen marks
    ///   are discarded before any position calculation, which is the expensive part.
    func draw(_ decorations: [EditorDecoration],
              in view: NSTextView,
              dirtyRect: NSRect) {
        guard let layout = view.textLayoutManager,
              let content = view.textContentStorage else { return }

        let origin = view.textContainerOrigin
        // What marks span is the text's own width: the container's, minus the
        // padding TextKit keeps on each side of a line.
        let padding = view.textContainer?.lineFragmentPadding ?? 0
        let left = origin.x + padding
        let width = max(0, (view.textContainer?.size.width ?? view.bounds.width) - padding * 2)
        let onScreen = characterRange(coveredBy: dirtyRect, in: view, layout: layout, content: content)

        for decoration in decorations {
            guard touches(decoration.range, onScreen) else { continue }
            if decoration.kind == .inlineCode {
                // Inside a wrapped table, the text is hidden and the cells
                // draw their own.
                if let storage = view.textStorage,
                   MarkerMask.isMasked(storage, at: decoration.range.location) { continue }
                for frame in lineFrames(of: decoration.range, layout: layout, content: content) {
                    paintInlineCode(at: frame.offsetBy(dx: origin.x, dy: origin.y), font: font(at: decoration.range, in: view),
                                    right: left + width)
                }
                continue
            }
            guard let frame = boundingFrame(of: decoration.range, layout: layout, content: content,
                                            firstLineOnly: decoration.kind.sitsOnFirstLine) else { continue }
            var placed = frame.offsetBy(dx: origin.x, dy: origin.y)
            if decoration.kind.hangsFromTheColumn { placed.origin.x = left + decoration.indent }
            // Vertically only: a mark spans the column while the text it
            // rests on, hidden, has next to no width.
            guard placed.maxY >= dirtyRect.minY - Self.overflow, placed.minY <= dirtyRect.maxY + Self.overflow
            else { continue }
            if case .listMarker = decoration.kind {
                placed.origin.x = Self.markerAnchor(textX: placed.minX, itemX: left + decoration.indent)
            }
            paint(decoration, at: placed, left: left, width: width, containerLeft: origin.x)
        }
    }

    /// How far a mark can reach past the line that carries it: the rule under
    /// a heading, the padding of a code block.
    private static let overflow: CGFloat = 40

    private func font(at range: NSRange, in view: NSTextView) -> NSFont {
        guard let storage = view.textStorage, range.location < storage.length else { return typography.inlineCode }
        return storage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont ?? typography.inlineCode
    }

    /// The background of inline code, one box per line it wraps onto.
    ///
    /// As tall as the letters, not as the line: the surplus of line spacing
    /// sits above the text, and a background that filled it floated over the
    /// word instead of framing it.
    private func paintInlineCode(at frame: NSRect, font: NSFont, right: CGFloat) {
        let height = (font.ascender - font.descender).rounded(.up) + 2
        let x = frame.minX - 2
        let box = NSRect(x: x, y: frame.maxY - height + 1,
                         width: min(frame.maxX + 2, right) - x, height: height)
        guard box.width > 0 else { return }
        Theme.NS.fillInlineCode.setFill()
        NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).fill()
    }

    /// - Parameters:
    ///   - frame: the position of the carrying text, **in view coordinates**.
    ///   - left: the left edge of the text column, in the same coordinates.
    ///     What spans the column is placed from it and from the decoration's
    ///     indent, never from the text: mixing the two once drew the rules of
    ///     a wide window entirely in its left margin.
    ///   - width: the width of the text column.
    ///   - containerLeft: the left edge of the text container, one line
    ///     padding before `left`.
    private func paint(_ decoration: EditorDecoration, at frame: NSRect,
                       left: CGFloat, width columnWidth: CGFloat, containerLeft: CGFloat) {
        /// The band the column leaves to the blocks around the mark.
        let span = (x: left + decoration.indent, width: max(0, columnWidth - decoration.indent))

        switch decoration.kind {
        case .quoteBar:
            // The text is inset by `indent`; the bar is placed a third of the way into
            // that space, which leaves it air on both sides.
            //
            // **The height isn't that of the frame.** With line spacing
            // greater than 1, TextKit adds all of its surplus **above** the
            // text: a line's rectangle therefore starts well above
            // the first letter, and the bar overshot by that much — very visible
            // on a single-line blockquote, where there's nothing to
            // catch the eye. That surplus is removed at the top; at the bottom, the frame
            // already stops at the descender.
            let leading = max(0, typography.lineHeight - (typography.body.ascender - typography.body.descender))
            //
            // **The x is taken from the column, not from the text.** A quote
            // always starts at the column's edge, but the text it carries
            // doesn't: a list inside a quote pushes its items further right,
            // and a bar placed relative to them followed them — straight
            // under the bullets.
            //
            // Inside a list item, the quote starts at the item's text, and the
            // bar moves along with it: only the part of `indent` that belongs to
            // the quote itself is split in thirds.
            let bar = NSRect(x: containerLeft + typography.quoteBarX(indent: decoration.indent),
                             y: frame.minY + leading,
                             width: 2,
                             height: max(1, frame.height - leading))
            Theme.NS.quoteBar.setFill()
            NSBezierPath(roundedRect: bar, xRadius: 1, yRadius: 1).fill()

        case .listMarker(let symbol):
            let attributes: [NSAttributedString.Key: Any] = [
                .font: typography.body,
                // A number is content, and a bullet is what makes a list one:
                // at the marker's 28 % they all but vanished on a bright
                // screen.
                .foregroundColor: Theme.NS.labelSecondary,
            ]
            let size = (symbol as NSString).size(withAttributes: attributes)
            // Right-aligned against the gap: two-digit numbers then stay
            // aligned with single-digit ones, which is the only way to
            // make a ten-item list readable.
            // Aligned by the **bottom**, not centered in the line box.
            // With line spacing greater than 1, TextKit adds its surplus
            // above the text: centering the bullet in the box would make it
            // float noticeably higher than the line it introduces.
            let point = NSPoint(x: frame.minX - size.width - typography.listMarkerGap,
                                y: frame.maxY - size.height)
            (symbol as NSString).draw(at: point, withAttributes: attributes)

        case .checkbox(let checked):
            let box = checkboxBox(at: frame)
            let side = box.width
            let path = NSBezierPath(roundedRect: box, xRadius: 3, yRadius: 3)
            if checked {
                Theme.NS.label.setFill()
                path.fill()
                // The check mark is drawn in negative within the filled square: no
                // color, only contrast (§7).
                //
                // Y-coordinates go downward: `NSTextView` is a
                // flipped view, and a path read as going "upward" would draw an
                // upside-down chevron there. The check mark's bottom point is therefore the one
                // with the **largest** y-coordinate.
                let check = NSBezierPath()
                check.move(to: NSPoint(x: box.minX + side * 0.24, y: box.minY + side * 0.52))
                check.line(to: NSPoint(x: box.minX + side * 0.43, y: box.minY + side * 0.72))
                check.line(to: NSPoint(x: box.maxX - side * 0.22, y: box.minY + side * 0.30))
                check.lineWidth = max(1.5, side * 0.14)
                check.lineCapStyle = .round
                check.lineJoinStyle = .round
                Theme.NS.window.setStroke()
                check.stroke()
            } else {
                Theme.NS.labelTertiary.setStroke()
                path.lineWidth = 1.5
                path.stroke()
            }

        case .rule:
            // The rule spans the whole column, not the width of the three
            // invisible dashes it rests on.
            let rule = NSRect(x: span.x, y: frame.midY - 0.5, width: span.width, height: 1)
            Theme.NS.separator.setFill()
            NSBezierPath(rect: rule).fill()

        case .headingRule:
            // Halfway down the air reserved by `headingRuleSpacing`: against
            // the title it would read as an underline of the words, against
            // the paragraph below it would read as that paragraph's ceiling.
            // In the middle, it belongs to neither and separates both.
            let rule = NSRect(x: span.x,
                              y: (frame.maxY + typography.headingRuleSpacing / 2).rounded(),
                              width: span.width, height: 1)
            Theme.NS.separator.setFill()
            NSBezierPath(rect: rule).fill()

        case .image(let source, let alt):
            paint(image: source, alt: alt, at: frame, columnWidth: span.width)

        case .tableRule(let position, let width, let drop):
            // The header rule is bolder than the others: it's the one that
            // separates the titles from the data, and it's the separation a
            // prose table needs most.
            let y: CGFloat = switch position {
            case .top: frame.minY + drop
            case .header: (frame.midY - 0.5).rounded() + drop
            case .row, .bottom: frame.maxY - 1 + drop
            }
            // The width is that of the **grid**, not that of the text
            // column: a rule that runs to the right edge around a three-word
            // table frames nothing, it underlines empty space.
            let rule = NSRect(x: frame.minX, y: y, width: width, height: 1)
            (position == .header ? Theme.NS.labelTertiary : Theme.NS.separator).setFill()
            NSBezierPath(rect: rule).fill()

        case .tableColumns(let positions, let drop):
            // Shifted the same way as the horizontal rules, otherwise the grid comes
            // apart by half a line height at every crossing.
            Theme.NS.separator.setFill()
            for x in positions {
                NSBezierPath(rect: NSRect(x: (frame.minX + x).rounded(), y: frame.minY + drop,
                                          width: 1, height: frame.height)).fill()
            }

        case .tableRow(let row):
            for column in row.table.columnOrigins.indices {
                let box = row.table.frame(ofColumn: column, inRow: row.index)
                row.table.rows[row.index].cells[column]
                    .draw(with: box.offsetBy(dx: frame.minX, dy: frame.maxY - row.table.rows[row.index].height),
                          options: [.usesLineFragmentOrigin, .usesFontLeading])
            }

        case .inlineCode:
            break // one box per line: see `paintInlineCode`

        case .codeBackground:
            let padding = typography.bodySize * 0.5
            let box = NSRect(x: span.x,
                             y: frame.minY - padding,
                             width: span.width,
                             height: frame.height + padding * 2)
            Theme.NS.fillQuaternary.setFill()
            NSBezierPath(roundedRect: box,
                         xRadius: Theme.Radius.codeBlock,
                         yRadius: Theme.Radius.codeBlock).fill()
        }
    }

    /// Draws the image, or its missing-image frame.
    ///
    /// The space has already been reserved via `minimumLineHeight` on the paragraph:
    /// this just paints into it.
    private func paint(image source: String, alt: String, at frame: NSRect, columnWidth: CGFloat) {
        switch ImageStore.shared.entry(for: source, relativeTo: documentURL) {
        case .loaded(let image, let animated):
            let size = ImageStore.displaySize(of: image, columnWidth: columnWidth)
            let box = NSRect(x: frame.minX, y: frame.minY, width: size.width, height: size.height)
            NSGraphicsContext.current?.imageInterpolation = .high
            // `.sourceOver`, not `.copy`: an image with an alpha channel must
            // composite over the background, not replace it with transparency.
            // `respectFlipped`: the text view's coordinates go downward, and
            // without it the image is drawn upside down.
            image.draw(in: box, from: .zero, operation: .sourceOver, fraction: 1,
                       respectFlipped: true, hints: nil)
            // §6: only the first frame is drawn. Stating this avoids
            // suggesting the animation is broken.
            if animated { paintTag("Animated", in: box) }

        case .oversized(let thumbnail, let bytes):
            // The file exists: labeling it "not found" would be wrong.
            let size = thumbnail.map { ImageStore.displaySize(of: $0, columnWidth: columnWidth) }
                ?? NSSize(width: min(columnWidth, 420), height: ImageStore.missingPlaceholderHeight - 8)
            let box = NSRect(x: frame.minX, y: frame.minY, width: size.width, height: size.height)
            if let thumbnail {
                NSGraphicsContext.current?.imageInterpolation = .high
                thumbnail.draw(in: box, from: .zero, operation: .sourceOver, fraction: 1,
                               respectFlipped: true, hints: nil)
            }
            paintTag("\(bytes / (1024 * 1024)) MB — preview", in: box)

        case .missing:
            // §6: an outlined frame with the path, and never an empty space
            // that would suggest a bug in the editor.
            let box = NSRect(x: frame.minX, y: frame.minY,
                             width: min(columnWidth, 420),
                             height: ImageStore.missingPlaceholderHeight - 8)
            let path = NSBezierPath(roundedRect: box, xRadius: Theme.Radius.card, yRadius: Theme.Radius.card)
            path.lineWidth = 1
            Theme.NS.separator.setStroke()
            path.stroke()

            // An address on the network isn't missing, it is not fetched.
            let state = ImageStore.isRemote(source) ? "Remote image" : "Image not found"
            let title = alt.isEmpty ? state : "\(state) — \(alt)"
            draw(title, in: box, at: 8, font: typography.uiFont(size: 12, weight: .medium),
                 color: Theme.NS.labelSecondary)
            draw(source, in: box, at: 26, font: typography.uiFont(size: 11, weight: .regular),
                 color: Theme.NS.labelTertiary)
        }
    }

    /// A discreet pill in the bottom-left corner of an image.
    ///
    /// Placed on the image, not beside it: it describes that specific image, and a
    /// line of text underneath would shift everything that follows.
    private func paintTag(_ text: String, in box: NSRect) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: typography.uiFont(size: 10, weight: .medium),
            .foregroundColor: Theme.NS.window,
        ]
        let size = (text as NSString).size(withAttributes: attributes)
        let padding: CGFloat = 5
        let pill = NSRect(x: box.minX + 8,
                          y: box.maxY - size.height - padding * 2 - 8,
                          width: size.width + padding * 2,
                          height: size.height + padding)
        Theme.NS.label.withAlphaComponent(0.72).setFill()
        NSBezierPath(roundedRect: pill, xRadius: 4, yRadius: 4).fill()
        (text as NSString).draw(at: NSPoint(x: pill.minX + padding, y: pill.minY + padding / 2),
                                withAttributes: attributes)
    }

    private func draw(_ text: String, in box: NSRect, at offset: CGFloat,
                      font: NSFont, color: NSColor) {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingMiddle
        (text as NSString).draw(
            in: NSRect(x: box.minX + 12, y: box.minY + offset, width: box.width - 24, height: 18),
            withAttributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
    }

    /// A task item's checkbox, placed to the left of its text.
    ///
    /// Aligned by the **bottom** of the line, not centered in its box: with
    /// line spacing greater than 1, TextKit adds its surplus above the
    /// text, and a centered box would float above the line it
    /// introduces. The extra hair's-width removed compensates for the descender.
    ///
    /// A single definition, because it has two readers: the drawing, and the
    /// click that checks it (§2.5). Two copies would have diverged at the first
    /// line-spacing change, and the box would have stopped responding where
    /// it appears.
    func checkboxBox(at frame: NSRect) -> NSRect {
        let side = typography.bodySize * 0.8
        return NSRect(x: frame.minX - side - typography.listMarkerGap,
                      y: frame.maxY - side - typography.bodySize * 0.22,
                      width: side, height: side)
    }

    /// The displayed checkboxes, with the range of the task each one carries.
    ///
    /// The hit area is widened by a few points around the drawing: a
    /// box is thirteen points to a side at the default size, and aiming for
    /// thirteen points with the mouse isn't an experience worth inflicting on anyone.
    /// It's used both for the click **and** the pointer, which must respond to exactly
    /// the same surface: a pointer that changes without the click doing anything is
    /// worse than no pointer at all.
    ///
    /// Only **visible** boxes are computed, for the same reason as
    /// the drawing: asking for a box's position lays out the portion of the
    /// document it's in. What the mouse can't reach has
    /// no hit zone to place anyway: `resetCursorRects` only cares
    /// about the visible field, and a click never lands anywhere else.
    func checkboxTargets(among decorations: [EditorDecoration],
                         in view: NSTextView) -> [(range: NSRange, box: NSRect)] {
        guard let layout = view.textLayoutManager, let content = view.textContentStorage else { return [] }
        let origin = view.textContainerOrigin
        let onScreen = characterRange(coveredBy: view.visibleRect, in: view,
                                      layout: layout, content: content)

        return decorations.compactMap { decoration in
            guard case .checkbox = decoration.kind, touches(decoration.range, onScreen),
                  let frame = boundingFrame(of: decoration.range, layout: layout, content: content,
                                            firstLineOnly: true)
            else { return nil }
            let box = checkboxBox(at: frame.offsetBy(dx: origin.x, dy: origin.y))
            return (decoration.range, box.insetBy(dx: -5, dy: -5))
        }
    }

    /// The task whose box is under this point, in view coordinates.
    func task(at point: NSPoint, among decorations: [EditorDecoration],
              in view: NSTextView) -> NSRange? {
        checkboxTargets(among: decorations, in: view).first { $0.box.contains(point) }?.range
    }

    /// The character range covered by a band of the view.
    ///
    /// # The bug this calculation fixes
    ///
    /// The drawing loop did discard off-screen marks — but
    /// **after** asking for their position. And asking for a range's position
    /// forces TextKit 2 to lay it out, and there's one mark per
    /// list item, per blockquote and per code block in the document. Painting the
    /// background therefore laid out the **entire** document, on every
    /// drawing pass, from inside that very pass.
    ///
    /// Measured on 40,000 words: the laid-out height went from 634 points
    /// — just the visible screen — to 35,160 during drawing, in 56 ms. The text
    /// view was therefore resizing itself in the middle of its own display, the
    /// scroll view was catching up, and the text jumped under the caret. The
    /// same calculation re-run after a keystroke cost 283 ms: the keystroke invalidates
    /// the layout, and the next drawing pass redid it entirely.
    ///
    /// The band is taken in view coordinates and converted to a character
    /// range via the fragments bordering it — something the viewport's layout
    /// has already computed, so it's free. A mark whose range doesn't
    /// touch it now costs nothing at all.
    ///
    /// - Returns: `nil` when the band can't be resolved, in which case
    ///   nothing is discarded: a slow drawing pass is better than no drawing at all.
    private func characterRange(coveredBy band: NSRect,
                                in view: NSTextView,
                                layout: NSTextLayoutManager,
                                content: NSTextContentStorage) -> NSRange? {
        // Enough to cover how far a mark overflows its carrying text:
        // the space above a heading, the margin of a code block background.
        // A block that crosses the band, on the other hand, is retained by its range — it
        // covers the visible characters — regardless of its height.
        let margin: CGFloat = 120
        let origin = view.textContainerOrigin
        let top = max(0, band.minY - origin.y - margin)
        let bottom = max(0, band.maxY - origin.y + margin)

        guard let first = layout.textLayoutFragment(for: CGPoint(x: 0, y: top)) else { return nil }
        let end = layout.textLayoutFragment(for: CGPoint(x: 0, y: bottom))?.rangeInElement.endLocation
            ?? content.documentRange.endLocation

        let start = content.offset(from: content.documentRange.location,
                                   to: first.rangeInElement.location)
        let finish = content.offset(from: content.documentRange.location, to: end)
        guard start != NSNotFound, finish != NSNotFound, finish >= start else { return nil }
        return NSRange(location: start, length: finish - start)
    }

    /// Do the two ranges touch, bounds inclusive?
    ///
    /// `NSIntersectionRange` doesn't work here: a mark's range can be
    /// empty — a list item with no text — and an empty intersection would discard it
    /// even though it is in fact on screen.
    private func touches(_ range: NSRange, _ band: NSRange?) -> Bool {
        guard let band else { return true }
        return range.location <= band.upperBound && band.location <= range.upperBound
    }

    /// The link under this point in a wrapped table, in view coordinates.
    /// Its text is drawn, so the view itself finds nothing there.
    func link(at point: NSPoint, among decorations: [EditorDecoration], in view: NSTextView) -> URL? {
        guard let layout = view.textLayoutManager, let content = view.textContentStorage else { return nil }
        let origin = view.textContainerOrigin
        let onScreen = characterRange(coveredBy: view.visibleRect, in: view, layout: layout, content: content)
        for decoration in decorations {
            guard case .tableRow(let row) = decoration.kind, touches(decoration.range, onScreen),
                  let frame = boundingFrame(of: decoration.range, layout: layout, content: content) else { continue }
            let left = origin.x + (view.textContainer?.lineFragmentPadding ?? 0) + decoration.indent
            let top = origin.y + frame.maxY - row.table.rows[row.index].height
            if let link = row.table.link(at: NSPoint(x: point.x - left, y: point.y - top), inRow: row.index) {
                return link
            }
        }
        return nil
    }

    /// The rectangle of a range on each line it covers.
    private func lineFrames(of range: NSRange, layout: NSTextLayoutManager,
                            content: NSTextContentStorage) -> [NSRect] {
        guard range.length > 0,
              let start = content.location(content.documentRange.location, offsetBy: range.location),
              let end = content.location(start, offsetBy: range.length),
              let textRange = NSTextRange(location: start, end: end) else { return [] }
        var frames: [NSRect] = []
        layout.enumerateTextSegments(in: textRange, type: .standard, options: []) { _, frame, _, _ in
            frames.append(frame)
            return true
        }
        return frames
    }

    /// Bounding rectangle of a range, in text container coordinates.
    /// - Parameter firstLineOnly: stop at the first line fragment. A bullet,
    ///   a number or a checkbox belongs to the **first** line of its item:
    ///   they are bottom-aligned on the frame they get, and the union of an
    ///   item that wraps ends on its last line, so the bullet used to sit next
    ///   to the end of the sentence instead of its start.
    private func boundingFrame(of range: NSRange,
                               layout: NSTextLayoutManager,
                               content: NSTextContentStorage,
                               firstLineOnly: Bool = false) -> NSRect? {
        guard range.length >= 0,
              let start = content.location(content.documentRange.location, offsetBy: range.location),
              let end = content.location(start, offsetBy: range.length),
              let textRange = NSTextRange(location: start, end: end) else { return nil }

        var union: NSRect?
        layout.enumerateTextSegments(in: textRange, type: .standard, options: []) { _, frame, _, _ in
            union = union.map { $0.union(frame) } ?? frame
            return !firstLineOnly
        }
        return union
    }
}
