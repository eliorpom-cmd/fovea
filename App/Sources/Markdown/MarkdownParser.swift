// Fovea — a native WYSIWYG markdown editor. Copyright (C) 2026 Elior Pommier.
// Licensed under the GNU GPL v3 or later. See LICENSE.
import Foundation
import Markdown

/// Translates the source text into `SyntaxSpan`, never rewriting it.
///
/// The parser only serves to know **where** to place attributes. The AST is
/// consumed then discarded; it is never re-serialized, which is exactly what
/// guarantees the fidelity to the file promised in §5.
///
/// # What `swift-markdown` gives, and what has to be deduced
///
/// The library gives the full range of a node and the range of its content.
/// **The markers are the complement of one in the other**: it is the only
/// calculation this file performs, and it holds for bold as much as for
/// links.
///
/// A few nodes have no child that delimits their content (`InlineCode`,
/// `CodeBlock`, blockquote prefixes): their markers are then read directly
/// from the text, line by line.
struct MarkdownParser {

    /// The result of a parse: the constructs, and the conversion table used
    /// to locate them. The table is kept because the editor needs it on
    /// every caret movement, to know the current line without re-scanning
    /// the text.
    struct Result {
        var spans: [SyntaxSpan]
        var positions: SourcePositionMap
    }

    static func parse(_ text: String) -> Result {
        let positions = SourcePositionMap(text: text)
        let utf16 = Array(text.utf16)

        // The YAML front matter is stripped before cmark, which does not
        // know about it and would take the opening `---` for a horizontal
        // rule (§4.1).
        var spans: [SyntaxSpan] = []
        let bodyStart = frontMatter(in: text, positions: positions, into: &spans)

        let document = Document(parsing: text)
        var builder = Builder(positions: positions, utf16: utf16, bodyStart: bodyStart)
        builder.visit(document, depth: 0)

        // cmark ignores the front matter and reads its closing `---` as the
        // underline of a `setext` heading: without this filter, "title: …"
        // and "date: …" would display as large headings above the document.
        // Anything the AST places before the start of the body is therefore
        // discarded.
        spans.append(contentsOf: builder.spans.filter { $0.range.location >= bodyStart })

        // Footnotes are not parsed by `swift-markdown`: verified, `[^1]`
        // comes out as plain text. They are therefore detected by a custom
        // pass, the pattern being unambiguous (§4.1).
        let literal = builder.verbatimRanges + spans.filter { $0.kind == .frontMatter }.map(\.range)
        spans.append(contentsOf: Footnotes.scan(utf16: utf16, skippingCodeIn: literal))

        // Bare URLs, for the same reason and by the same means: the GFM
        // autolink extension is in `cmark-gfm` and not in what
        // `swift-markdown` exposes.
        //
        // What is off limits is only what would **contend for the same
        // characters**: a URL inside `[text](url)` belongs to that link, one
        // inside code is not an address. Not the blocks that merely contain
        // it — the first version handed over every span, and since a list
        // item's range covers its whole line, `- Bare: https://example.com`
        // claimed its own address away.
        let claimed = spans.compactMap { span -> NSRange? in
            switch span.kind {
            case .link, .image, .inlineCode, .codeBlock, .frontMatter: span.range
            default: nil
            }
        } + builder.verbatimRanges
        spans.append(contentsOf: Autolinks.scan(utf16: utf16, skipping: claimed))

        // Two more things cmark consumes without a word: the definitions of
        // reference links, and the backslashes that make a character literal.
        let definitions = LinkDefinitions.scan(utf16: utf16, skipping: literal)
        spans.append(contentsOf: definitions)
        let addresses = spans.flatMap { span -> [NSRange] in
            switch span.kind {
            case .link where span.markers.isEmpty: [span.range]
            case .link, .image: span.markers
            default: []
            }
        }
        spans.append(contentsOf: Escapes.scan(utf16: utf16,
                                              skipping: literal + addresses + definitions.map(\.range)))

        return Result(spans: spans, positions: positions)
    }

    // MARK: - Front matter

    /// Detects the YAML header and returns the UTF-16 offset where the body
    /// starts.
    ///
    /// The block must start on the very first line: a `---` further down in
    /// the document is a horizontal rule, and confusing the two would cut
    /// the rendering in half.
    private static func frontMatter(in text: String,
                                    positions: SourcePositionMap,
                                    into spans: inout [SyntaxSpan]) -> Int {
        guard text.hasPrefix("---\n") || text.hasPrefix("---\r\n") else { return 0 }

        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > 1 else { return 0 }

        for index in 1..<lines.count where lines[index] == "---" || lines[index] == "..." {
            let openRange = NSRange(location: 0, length: 3)
            let closeStart = positions.utf16Offset(line: index + 1, column: 1)
            let closeRange = NSRange(location: closeStart, length: 3)
            let end = closeStart + 3
            spans.append(SyntaxSpan(kind: .frontMatter,
                                    range: NSRange(location: 0, length: end),
                                    markers: [openRange, closeRange],
                                    content: NSRange(location: 4, length: max(0, closeStart - 4))))
            return end
        }
        return 0
    }

    // MARK: - AST traversal

    private struct Builder {
        let positions: SourcePositionMap
        let utf16: [UInt16]
        /// End of the front matter: everything before it is already handled.
        let bodyStart: Int

        var spans: [SyntaxSpan] = []
        /// Ranges where the text is literal: code and raw HTML. The custom
        /// passes that follow must ignore these, otherwise a `[^1]` inside a
        /// code block would become a footnote (§6).
        var verbatimRanges: [NSRange] = []

        /// A block other lines can belong to: a blockquote or a list item.
        ///
        /// The lines inside it open with its own syntax — a `>`, or as many
        /// spaces as the item's marker is wide — before the block they carry
        /// even starts. Every construct read line by line has to step over
        /// that first: a fence, a delimiter row or a second `>` was looked
        /// for at the start of the *line*, so nothing nested was ever found.
        private enum Container {
            case quote
            /// `width` is the indentation its following lines owe it;
            /// `contentStart` is where the content starts on its own line.
            case item(width: Int, firstLine: Int, contentStart: Int)
        }

        /// The blocks around the node being visited, outermost first.
        private var containers: [Container] = []
        /// The index, in `spans`, of the innermost of them.
        private var owner: Int?

        private var listLevel: Int {
            containers.reduce(0) { if case .item = $1 { $0 + 1 } else { $0 } }
        }
        private var quoteLevel: Int {
            containers.reduce(0) { if case .quote = $1 { $0 + 1 } else { $0 } }
        }

        init(positions: SourcePositionMap, utf16: [UInt16], bodyStart: Int) {
            self.positions = positions
            self.utf16 = utf16
            self.bodyStart = bodyStart
        }

        mutating func visit(_ markup: Markup, depth: Int) {
            let outerContainers = containers
            let outerOwner = owner
            defer {
                containers = outerContainers
                owner = outerOwner
            }
            switch markup {
            case let node as Heading:          emitHeading(node, depth: depth)
            case let node as Strong:           emitWrapping(node, kind: .strong, depth: depth)
            case let node as Emphasis:         emitWrapping(node, kind: .emphasis, depth: depth)
            case let node as Strikethrough:    emitWrapping(node, kind: .strikethrough, depth: depth)
            case let node as Link:             emitLink(node, depth: depth)
            case let node as Image:            emitImage(node, depth: depth)
            case let node as InlineCode:       emitInlineCode(node, depth: depth)
            case let node as CodeBlock:        emitCodeBlock(node, depth: depth)
            case let node as BlockQuote:       emitBlockQuote(node, depth: depth)
            case let node as ListItem:         emitListItem(node, depth: depth)
            case let node as ThematicBreak:    emitThematicBreak(node, depth: depth)
            case let node as Table:            emitTable(node, depth: depth)
            case let node as HTMLBlock:        emitHTML(node, kind: .htmlBlock, depth: depth)
            case let node as InlineHTML:       emitHTML(node, kind: .inlineHTML, depth: depth)
            case let node as Paragraph:        hideIndents(of: node, keepingText: false)
            default:                           break
            }

            // A table's cells are visited for their inline content, but the
            // grid itself is an attachment: traversal does not descend into
            // a code block, there is nothing markdown about what's inside.
            guard !(markup is CodeBlock) else { return }
            for child in markup.children {
                visit(child, depth: depth + 1)
            }
        }

        // MARK: Nodes whose content is delimited by a child

        /// The general case: the markers are what remains of the node's
        /// range once its content range has been removed from it.
        private mutating func emitWrapping(_ node: Markup, kind: SyntaxSpan.Kind, depth: Int) {
            guard let full = range(of: node), let inner = contentRange(of: node) else { return }
            spans.append(SyntaxSpan(kind: kind,
                                    range: full,
                                    markers: complement(of: inner, in: full),
                                    content: inner,
                                    depth: depth))
        }

        private mutating func emitHeading(_ node: Heading, depth: Int) {
            guard var full = range(of: node) else { return }
            // A `setext` heading (underlined with `===`) has no prefix: its
            // content starts at column 1. The complement is then empty at
            // the start and covers the underline row, which is correct.
            let inner = contentRange(of: node) ?? full
            // cmark only knows such a heading is over once it reads the next
            // line, and counts that one in when it isn't blank. It would be
            // hidden along with the underline: a whole line of text gone from
            // the screen.
            let titleEnd = NSMaxRange(lineRange(at: NSMaxRange(inner)))
            if titleEnd + 1 < NSMaxRange(full) {
                let end = NSMaxRange(lineRange(at: titleEnd + 1))
                full.length = min(NSMaxRange(full), end) - full.location
            }
            hideIndents(of: node, keepingText: false)
            spans.append(SyntaxSpan(kind: .heading(level: node.level),
                                    range: full,
                                    markers: complement(of: inner, in: full),
                                    content: inner,
                                    depth: depth, listLevel: listLevel, quoteLevel: quoteLevel))
        }

        private mutating func emitLink(_ node: Link, depth: Int) {
            guard let full = range(of: node) else { return }
            let inner = contentRange(of: node) ?? full
            spans.append(SyntaxSpan(kind: .link(destination: node.destination ?? ""),
                                    range: full,
                                    markers: complement(of: inner, in: full),
                                    content: inner,
                                    depth: depth))
        }

        private mutating func emitImage(_ node: Image, depth: Int) {
            guard let full = range(of: node) else { return }
            let inner = contentRange(of: node) ?? NSRange(location: full.location, length: 0)
            spans.append(SyntaxSpan(kind: .image(source: node.source ?? "", alt: node.plainText),
                                    range: full,
                                    markers: complement(of: inner, in: full),
                                    content: inner,
                                    depth: depth, listLevel: listLevel, quoteLevel: quoteLevel))
        }

        // MARK: Nodes whose content must be read from the text

        /// `InlineCode` has no child. The number of backticks is variable
        /// (``` ``x`` ``` is legal), so they are counted on both sides.
        private mutating func emitInlineCode(_ node: InlineCode, depth: Int) {
            guard let full = range(of: node) else { return }
            let ticks = countLeading(UInt16(UnicodeScalar("`").value), from: full.location, limit: full.length)
            guard ticks > 0, full.length > ticks * 2 else { return }
            let inner = NSRange(location: full.location + ticks, length: full.length - ticks * 2)
            spans.append(SyntaxSpan(kind: .inlineCode,
                                    range: full,
                                    markers: complement(of: inner, in: full),
                                    content: inner,
                                    depth: depth))
            verbatimRanges.append(full)
        }

        /// A fenced block has two delimiter lines; an indented block has
        /// none. The language is part of the opening line, so of the
        /// marker: it reveals along with it.
        private mutating func emitCodeBlock(_ node: CodeBlock, depth: Int) {
            guard let full = range(of: node) else { return }
            verbatimRanges.append(full)

            hideIndents(of: node, keepingText: true)

            let firstLine = lineRange(at: full.location)
            let opening = blockLine(firstLine)
            guard fenceLength(at: opening) >= 3 else {
                // Block indented by four spaces: no fence to hide, the
                // indentation *is* the content as the user wrote it. The
                // range starts at the line rather than after the first
                // line's indentation, or that line alone would be laid out
                // like prose.
                let whole = NSRange(location: opening.location, length: NSMaxRange(full) - opening.location)
                spans.append(SyntaxSpan(kind: .codeBlock(language: nil),
                                        range: whole, markers: [], content: whole, depth: depth,
                                        listLevel: listLevel, quoteLevel: quoteLevel))
                return
            }

            let end = NSMaxRange(full)
            var closing: NSRange?
            let last = lineRange(at: max(full.location, end - 1))
            if last.location > firstLine.location {
                let candidate = blockLine(last)
                if fenceLength(at: candidate) >= 3 { closing = candidate }
            }
            let contentStart = min(NSMaxRange(firstLine) + 1, end)
            let contentEnd = closing == nil ? end : max(contentStart, last.location)
            let content = NSRange(location: contentStart, length: contentEnd - contentStart)

            spans.append(SyntaxSpan(kind: .codeBlock(language: node.language),
                                    range: NSRange(location: opening.location, length: end - opening.location),
                                    markers: [opening, closing].compactMap { $0 },
                                    content: content,
                                    depth: depth, listLevel: listLevel, quoteLevel: quoteLevel))
        }

        /// The `>` repeats on every line: a marker is therefore needed per
        /// line, not a single one at the start of the block.
        private mutating func emitBlockQuote(_ node: BlockQuote, depth: Int) {
            guard let full = range(of: node) else { return }
            var markers: [NSRange] = []
            var cursor = full.location
            let end = full.location + full.length
            while cursor < end {
                let line = lineRange(at: cursor)
                if let prefix = quotePrefix(in: blockLine(line)) { markers.append(prefix) }
                cursor = line.location + line.length + 1
            }
            containers.append(.quote)
            let contentStart = markers.first.map { $0.location + $0.length } ?? full.location
            spans.append(SyntaxSpan(kind: .blockQuote(depth: depth),
                                    range: full,
                                    markers: markers,
                                    content: NSRange(location: contentStart,
                                                     length: max(0, end - contentStart)),
                                    depth: depth, listLevel: listLevel, quoteLevel: quoteLevel))
            owner = spans.count - 1
        }

        /// The marker of an item is everything that precedes its first
        /// content: the indentation, the bullet or the number, and for a
        /// task the checkbox — `- [x] ` as a single unit.
        private mutating func emitListItem(_ node: ListItem, depth: Int) {
            guard let full = range(of: node) else { return }
            let firstLine = lineRange(at: full.location)
            guard let marker = listMarker(in: NSRange(location: full.location,
                                                      length: NSMaxRange(firstLine) - full.location)) else { return }

            // The indentation in front of a nested item belongs to the block
            // around it.
            hideIndent(of: firstLine, upTo: full.location)
            let bullet = itemContentStart(from: full.location, line: firstLine)

            // An item with nothing written yet still is one: its marker is
            // the whole line. It used to be dropped, and showed as a bare `-`
            // among bullets. The same goes for an item whose content starts
            // on the next line.
            var contentStart = bullet
            if let inner = contentRange(of: node), inner.location <= NSMaxRange(firstLine) {
                contentStart = min(inner.location, NSMaxRange(firstLine))
                // A quote or a list opening on the item's own line starts at
                // its marker, which is where `inner` starts too.
                contentStart = max(contentStart, min(bullet, NSMaxRange(firstLine)))
            } else if node.checkbox != nil {
                contentStart = NSMaxRange(firstLine)
            }
            let markerStart = owner == nil ? firstLine.location : full.location
            let markerRange = NSRange(location: markerStart, length: contentStart - markerStart)

            let kind: SyntaxSpan.Kind = switch node.checkbox {
            case .checked:   .taskItem(marker: marker, checked: true)
            case .unchecked: .taskItem(marker: marker, checked: false)
            case nil:        .listItem(marker: marker)
            }

            // The retained range stops at the end of the **first** line: a
            // multi-line item must not reveal its marker when the caret is
            // three lines further down (§2.2, line-scoped).
            //
            // The layout, on the other hand, needs the whole item: see
            // `SyntaxSpan.blockRange`. Without it, continuation lines fell
            // back to the base style: they were drawn **to the left of their
            // own bullet**, and their source indentation showed up as blank
            // space in front of the text.
            // The layout range starts at the **line**, not at the marker.
            // cmark starts a nested item at its marker, after the source
            // indent; but a paragraph takes its style from its first
            // character, and those leading spaces kept the parent's style.
            // A nested item with children of its own was drawn at its
            // parent's level, bullet included.
            //
            // And it stops at the last line written. cmark gives an item the
            // blank lines after it or not depending on what comes next, which
            // made one blank line jump sideways while typing above it.
            var end = NSMaxRange(full)
            while end > NSMaxRange(firstLine), utf16[end - 1] == 10 || isBlank(utf16[end - 1]) { end -= 1 }
            let block = NSRange(location: firstLine.location,
                                length: max(0, end - firstLine.location))
            let outer = blockLine(firstLine).location
            containers.append(.item(width: max(1, bullet - outer),
                                    firstLine: firstLine.location,
                                    contentStart: bullet))
            spans.append(SyntaxSpan(kind: kind,
                                    range: firstLine,
                                    markers: [markerRange],
                                    content: NSRange(location: contentStart,
                                                     length: NSMaxRange(firstLine) - contentStart),
                                    depth: depth,
                                    blockRange: block.length > firstLine.length ? block : nil,
                                    listLevel: listLevel, quoteLevel: quoteLevel))
            owner = spans.count - 1
        }

        private mutating func emitThematicBreak(_ node: ThematicBreak, depth: Int) {
            guard let full = range(of: node) else { return }
            // From the rule's own start: inside a quote or an item, the
            // beginning of the line belongs to them.
            hideIndents(of: node, keepingText: false)
            let line = NSRange(location: full.location,
                               length: NSMaxRange(lineRange(at: full.location)) - full.location)
            spans.append(SyntaxSpan(kind: .thematicBreak,
                                    range: line,
                                    markers: [line],
                                    content: NSRange(location: line.location, length: 0),
                                    depth: depth, listLevel: listLevel, quoteLevel: quoteLevel))
        }

        /// The grid is read from the source rather than from the tree: cmark
        /// exposes neither the `|` nor the delimiter row, and those are
        /// precisely the characters that need to be hidden. See
        /// `MarkdownTable`.
        private mutating func emitTable(_ node: Table, depth: Int) {
            guard let full = range(of: node) else { return }
            hideIndents(of: node, keepingText: true)
            let table = MarkdownTable.scan(utf16: utf16, lines: lines(of: full).map(blockLine))
            spans.append(SyntaxSpan(kind: .table(table),
                                    range: full,
                                    markers: table?.markerRanges ?? [],
                                    content: full,
                                    depth: depth, listLevel: listLevel, quoteLevel: quoteLevel))
        }

        private mutating func emitHTML(_ node: Markup, kind: SyntaxSpan.Kind, depth: Int) {
            guard var full = range(of: node) else { return }
            // cmark leaves the line that closes a comment, `-->`, out of the
            // block's range, but not out of its text: the lines are counted
            // there.
            if let block = node as? HTMLBlock {
                let raw = block.rawHTML.hasSuffix("\n") ? block.rawHTML.dropLast() : block.rawHTML[...]
                var line = lineRange(at: full.location)
                for byte in raw.utf8 where byte == 10 && NSMaxRange(line) < utf16.count {
                    line = lineRange(at: NSMaxRange(line) + 1)
                }
                full.length = max(full.length, NSMaxRange(line) - full.location)
            }
            verbatimRanges.append(full)
            if kind == .htmlBlock { hideIndents(of: node, keepingText: true) }
            spans.append(SyntaxSpan(kind: kind, range: full, markers: [], content: full, depth: depth,
                                    listLevel: listLevel, quoteLevel: quoteLevel))
        }

        // MARK: Lines inside containers

        /// What is left of a line once the blocks around the current node
        /// have taken their part of it.
        private func blockLine(_ line: NSRange) -> NSRange {
            let start = stepInto(line).start
            return NSRange(location: start, length: NSMaxRange(line) - start)
        }

        /// Steps over the syntax of every enclosing block, and reports the
        /// indentation met on the way: the spaces a list item is owed.
        ///
        /// A line can stop short — `lazy` text carried on without its `>` or
        /// its spaces belongs to the block all the same. The walk then stays
        /// where it is.
        private func stepInto(_ line: NSRange) -> (start: Int, indents: [NSRange]) {
            let end = NSMaxRange(line)
            var position = line.location
            var indents: [NSRange] = []
            for container in containers {
                switch container {
                case .quote:
                    guard let prefix = quotePrefix(in: NSRange(location: position, length: end - position)) else {
                        return (position, indents)
                    }
                    position = NSMaxRange(prefix)
                case .item(let width, let firstLine, let contentStart):
                    if firstLine == line.location {
                        position = max(position, min(contentStart, end))
                        continue
                    }
                    let start = position
                    var columns = 0
                    while position < end, columns < width, isBlank(utf16[position]) {
                        columns += utf16[position] == 9 ? 4 - columns % 4 : 1
                        position += 1
                    }
                    if position > start {
                        indents.append(NSRange(location: start, length: position - start))
                    }
                    guard columns >= width else { return (position, indents) }
                }
            }
            return (position, indents)
        }

        /// Records the source indentation of a block's lines as syntax of the
        /// quote or item it sits in.
        ///
        /// - Parameter keepingText: true for a block whose own leading spaces
        ///   mean something — code, HTML. Only what the containers are owed
        ///   is hidden there: the rest is the author's indentation.
        private mutating func hideIndents(of node: Markup, keepingText: Bool) {
            guard owner != nil, let full = range(of: node) else { return }
            for line in lines(of: full) {
                if keepingText {
                    record(stepInto(line).indents)
                } else {
                    hideIndent(of: line, upTo: NSMaxRange(line))
                }
            }
        }

        /// Same, for one line, up to the first character that isn't a blank.
        private mutating func hideIndent(of line: NSRange, upTo limit: Int) {
            guard owner != nil else { return }
            let (start, indents) = stepInto(line)
            var end = start
            while end < limit, isBlank(utf16[end]) { end += 1 }
            // A line of blanks only separates two paragraphs: hidden, it
            // would lose its height and weld them together.
            guard end < NSMaxRange(line) else { return }
            record(indents + (end > start ? [NSRange(location: start, length: end - start)] : []))
        }

        private mutating func record(_ indents: [NSRange]) {
            guard let owner, !indents.isEmpty else { return }
            spans[owner].indents.append(contentsOf: indents)
        }

        /// The lines a range touches, whole, terminators excluded.
        private func lines(of range: NSRange) -> [NSRange] {
            var result: [NSRange] = []
            var cursor = range.location
            while cursor < NSMaxRange(range) {
                let line = lineRange(at: cursor)
                result.append(line)
                cursor = NSMaxRange(line) + 1
            }
            return result
        }

        private func isBlank(_ unit: UInt16) -> Bool { unit == 32 || unit == 9 }

        /// Where the content of an item starts: after its bullet or number,
        /// and the one to four spaces that follow. Beyond four, the extra
        /// ones already are the content — an indented code block.
        private func itemContentStart(from start: Int, line: NSRange) -> Int {
            let end = NSMaxRange(line)
            var offset = start
            while offset < end, !isBlank(utf16[offset]) { offset += 1 }
            var spaces = 0
            while offset + spaces < end, isBlank(utf16[offset + spaces]) { spaces += 1 }
            if offset + spaces == end || spaces > 4 { spaces = min(1, spaces) }
            return offset + spaces
        }

        /// How many backticks or tildes open this line, after up to three
        /// spaces.
        private func fenceLength(at line: NSRange) -> Int {
            var start = line.location
            while start < NSMaxRange(line), start - line.location < 3, utf16[start] == 32 { start += 1 }
            let room = NSMaxRange(line) - start
            return max(countLeading(UInt16(UnicodeScalar("`").value), from: start, limit: room),
                       countLeading(UInt16(UnicodeScalar("~").value), from: start, limit: room))
        }

        // MARK: Tools

        private func range(of markup: Markup) -> NSRange? {
            guard let source = markup.range else { return nil }
            let converted = positions.range(fromLine: source.lowerBound.line,
                                            fromColumn: source.lowerBound.column,
                                            toLine: source.upperBound.line,
                                            toColumn: source.upperBound.column)
            return converted.length > 0 ? converted : nil
        }

        /// The range that covers all of the node's children, so its content.
        private func contentRange(of markup: Markup) -> NSRange? {
            var lower: Int?
            var upper: Int?
            for child in markup.children {
                guard let childRange = range(of: child) else { continue }
                lower = min(lower ?? childRange.location, childRange.location)
                upper = max(upper ?? 0, childRange.location + childRange.length)
            }
            guard let lower, let upper, upper > lower else { return nil }
            return NSRange(location: lower, length: upper - lower)
        }

        /// What remains of `full` once `inner` has been removed from it: the markers.
        private func complement(of inner: NSRange, in full: NSRange) -> [NSRange] {
            var result: [NSRange] = []
            let leading = inner.location - full.location
            if leading > 0 {
                result.append(NSRange(location: full.location, length: leading))
            }
            let innerEnd = inner.location + inner.length
            let fullEnd = full.location + full.length
            if fullEnd > innerEnd {
                result.append(NSRange(location: innerEnd, length: fullEnd - innerEnd))
            }
            return result
        }

        private func countLeading(_ unit: UInt16, from location: Int, limit: Int) -> Int {
            var count = 0
            while count < limit, location + count < utf16.count, utf16[location + count] == unit {
                count += 1
            }
            return count
        }

        /// The range of the line containing `location`, terminator excluded.
        private func lineRange(at location: Int) -> NSRange {
            positions.lineRange(containing: location)
        }

        /// `> ` at the start of a line, optional space included.
        private func quotePrefix(in line: NSRange) -> NSRange? {
            let space = UInt16(UnicodeScalar(" ").value)
            let angle = UInt16(UnicodeScalar(">").value)
            var offset = 0
            while offset < line.length, offset < 3, utf16[line.location + offset] == space { offset += 1 }
            guard offset < line.length, utf16[line.location + offset] == angle else { return nil }
            offset += 1
            if offset < line.length, utf16[line.location + offset] == space { offset += 1 }
            return NSRange(location: line.location, length: offset)
        }

        /// Identifies the bullet or the number in an item's prefix.
        private func listMarker(in prefix: NSRange) -> SyntaxSpan.ListMarker? {
            let zero = UInt16(UnicodeScalar("0").value)
            let nine = UInt16(UnicodeScalar("9").value)
            let bullets: Set<UInt16> = [UInt16(UnicodeScalar("-").value),
                                        UInt16(UnicodeScalar("*").value),
                                        UInt16(UnicodeScalar("+").value)]
            var offset = 0
            while offset < prefix.length, utf16[prefix.location + offset] == UInt16(UnicodeScalar(" ").value) {
                offset += 1
            }
            guard offset < prefix.length else { return nil }

            let first = utf16[prefix.location + offset]
            if bullets.contains(first) {
                return .bullet(Character(UnicodeScalar(first)!))
            }
            guard first >= zero, first <= nine else { return nil }

            var number = 0
            while offset < prefix.length {
                let unit = utf16[prefix.location + offset]
                guard unit >= zero, unit <= nine else { break }
                number = number * 10 + Int(unit - zero)
                offset += 1
            }
            guard offset < prefix.length, let delimiter = UnicodeScalar(utf16[prefix.location + offset]) else {
                return nil
            }
            return .ordered(number: number, delimiter: Character(delimiter))
        }
    }
}
