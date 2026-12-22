// Fovea — a native WYSIWYG markdown editor. Copyright (C) 2026 Elior Pommier.
// Licensed under the GNU GPL v3 or later. See LICENSE.
import AppKit

/// The orchestrator: buffer, parser, rendering, selection.
///
/// There is **only one buffer**, and it holds the markdown text (§3.1). Everything
/// this controller does is decide which attributes are applied to it, and when.
@MainActor
final class EditorController: NSObject {

    let textView: EditorTextView
    let scrollView: NSScrollView

    private(set) var spans: [SyntaxSpan] = []
    private var revealed: Set<Int> = []
    /// Rebuilt on every parse, consulted on every caret move.
    private var spanIndex = SpanIndex([])

    /// What `NSTextStorage` reported since the last parse, so the typing cycle
    /// knows which block to re-parse. See `PendingEdit`.
    private var pendingEdit: PendingEdit?
    /// The `[ref]: https://…` lines, which a fragment is parsed with.
    private var linkDefinitions: [String] = []
    /// Is `linkDefinitions` all there is to know about them? Not when one is
    /// written inside a list or a quote, or carries on over the next line,
    /// nor when two share a name. The whole document is parsed then.
    private var knowsEveryDefinition = true
    /// The state of the images at the last render. See `refreshImages`.
    private var imageGeneration = ImageStore.shared.generation

    var typography: EditorTypography {
        didSet {
            keepingReadingPosition {
                rerenderEverything()
                applyColumnLayout()
            }
        }
    }

    /// The document's location, to resolve relatively-pathed images (§4.4). `nil`
    /// until the document has been saved.
    var documentURL: URL? {
        didSet {
            guard documentURL != oldValue else { return }
            ImageStore.shared.invalidate()
            rerenderEverything()
        }
    }

    /// Source mode (§4.2): the same buffer, without the styling layer.
    private(set) var isSourceMode = false

    /// Called after every text modification, so the document knows it is
    /// dirty. The parameter says whether an undo or a redo made it.
    var onTextChanged: ((Bool) -> Void)?

    // MARK: - Setup

    init(typography: EditorTypography? = nil) {
        self.typography = typography ?? AppSettings.shared.typography
        self.textView = EditorTextView.make()
        self.scrollView = NSScrollView()
        super.init()

        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = Theme.NS.window
        // §7: the app must disappear. A permanent scroller is chrome.
        scrollView.scrollerStyle = .overlay

        textView.delegate = self
        textView.textStorage?.delegate = self
        textView.handlesDeleteBackward = { [weak self] selection in
            guard let self else { return false }
            // **The construct before the pair.**
            //
            // The order used to be reversed, and it produced exactly the orphan
            // `deleteConstruct` exists to avoid: the caret can land *between the
            // two asterisks* of an opening marker — the marker is revealed there,
            // so the position is reachable — and `⌫` would see a `*|*` pair to
            // undo there. `**bold**` became `bold**`, a lone closing marker in
            // the middle of the sentence.
            //
            // Nothing is lost by the change: a freshly typed pair — `()`, an
            // empty `**` — is never a parsed construct, so `deleteConstruct` lets
            // it pass through.
            return deleteConstruct(at: selection)
                || deletePair(at: selection)
        }
        textView.handlesTyping = { [weak self] character in
            guard let self, !isSourceMode else { return false }
            // The third backtick first: without it, the auto-pairs double every
            // keystroke and ` ``` ` produces six.
            if apply(TypingBehaviour.codeFence(typing: character, in: text,
                                               selection: textView.selectedRange())) {
                return true
            }
            return apply(TypingBehaviour.autoPair(typing: character, in: text,
                                                  selection: textView.selectedRange(),
                                                  insideCode: isInsideCode(at: textView.selectedRange().location)))
        }
        // Catching up on dead keys: the same decision, made after the fact.
        // See `EditorTextView.insertText`.
        textView.handlesTypedCharacter = { [weak self] character in
            guard let self, !isSourceMode else { return }
            let selection = textView.selectedRange()
            guard selection.length == 0 else { return }
            let caret = selection.location
            if apply(TypingBehaviour.codeFenceAfterTyping(character, in: text, caret: caret)) { return }
            _ = apply(TypingBehaviour.autoPairAfterTyping(character, in: text, caret: caret,
                                                          insideCode: isInsideCode(at: max(0, caret - 1))))
        }
        textView.handlesNewline = { [weak self] in
            // In code, a dash is a dash.
            guard let self, !isInsideLiteralBlock(at: textView.selectedRange()) else { return false }
            return apply(TypingBehaviour.newline(in: text, selection: textView.selectedRange()))
        }
        textView.handlesIndent = { [weak self] outdent in
            guard let self else { return false }
            // Escaping a format comes before everything else: it is the gesture
            // that closes the loop opened by the auto-pairs.
            if !outdent, escapeFormat() { return true }
            guard !isInsideLiteralBlock(at: textView.selectedRange()) else { return false }
            return apply(TypingBehaviour.indent(in: text, selection: textView.selectedRange(), outdent: outdent))
        }

        textView.handlesPasteAsPlainText = { [weak self] in
            guard let self else { return false }
            return isSourceMode || isInsideCode(at: textView.selectedRange().location)
                || isInsideLiteralBlock(at: textView.selectedRange())
        }
        textView.handlesTaskToggle = { [weak self] content in
            self?.toggleTask(atContent: content) ?? false
        }
        textView.handlesFootnoteJump = { [weak self] index in
            self?.jumpBetweenFootnoteHalves(at: index) ?? false
        }
        textView.handlesAnchorJump = { [weak self] index in
            self?.jumpToAnchor(at: index) ?? false
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(appearanceChanged),
            name: .foveaAppearanceChanged, object: textView)
        NotificationCenter.default.addObserver(
            self, selector: #selector(settingsChanged),
            name: AppSettings.didChange, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowCameBack(_:)),
            name: NSWindow.didBecomeKeyNotification, object: nil)
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(didScroll(_:)),
            name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
            NotificationCenter.default.addObserver(
                self, selector: #selector(undoManagerDidFinish(_:)), name: name, object: nil)
        }
    }

    // MARK: - Content

    var text: String {
        textView.string
    }

    /// Length parsed and styled **before** the first paint.
    ///
    /// Enough for several screens at any font size; the rest waits for the next
    /// runloop turn. See `setText(_:)`.
    private static let firstPaintLength = 40_000

    func setText(_ newText: String) {
        guard let storage = textView.textStorage else { return }
        storage.beginEditing()
        storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: newText)
        storage.endEditing()
        // The initial replacement is not a user edit: it must neither mark the
        // document dirty nor enter the undo stack.
        textView.undoManager?.removeAllActions()
        pendingEdit = nil
        latchedLineStart = nil

        guard storage.length > Self.firstPaintLength else {
            rebuild()
            applyColumnLayout()
            return
        }

        // **Progressive opening.** Parsing and styling 600 pages before showing
        // anything cost more than a second, against a 500 ms budget (§9) — and
        // the user only needs the first screen.
        //
        // TextKit 2 already only lays out the viewport; what remained
        // proportional to the document was parsing and applying attributes. This
        // does just enough to paint, and the rest follows immediately after,
        // before the hand has even left the keyboard.
        let head = IncrementalParse.blockRange(
            in: storage.mutableString,
            around: NSRange(location: 0, length: Self.firstPaintLength))
        spans = MarkdownParser.parse(storage.mutableString.substring(with: head), offsetBy: head.location)
        spanIndex = SpanIndex(spans)
        render(in: head)
        applyColumnLayout()

        Task { @MainActor [weak self] in
            self?.rebuild()
        }
    }

    /// Parses and renders the whole document.
    func rebuild() {
        // Whatever was typed meanwhile is in the text this reads.
        pendingEdit = nil
        reparse()
        rerenderEverything()
    }

    // MARK: - Parsing and rendering

    private func reparse() {
        spans = MarkdownParser.parse(textView.string).spans
            .sorted { $0.range.location < $1.range.location }
        spanIndex = SpanIndex(spans)
        let text = textView.string as NSString
        linkDefinitions = spans.filter { $0.kind == .linkDefinition }.map { text.substring(with: $0.range) }
        knowsEveryDefinition = LinkDefinitions.areAllKnown(in: text, spans: spans, definitions: linkDefinitions)
    }

    /// Re-parses **only the touched block**, and falls back to the whole document
    /// when its meaning depends on it (see `IncrementalParse`).
    ///
    /// - Returns: the range to re-style.
    private func reparseIncrementally(editedRange: NSRange, delta: Int) -> NSRange {
        guard let storage = textView.textStorage else { return NSRange(location: 0, length: 0) }
        let whole = NSRange(location: 0, length: storage.length)

        let inserted = editedRange.length > 0 && editedRange.upperBound <= storage.length
            ? storage.mutableString.substring(with: editedRange)
            : ""
        // The known blocks are positioned in the text from before the edit.
        func moved(_ range: NSRange) -> NSRange {
            IncrementalParse.shift(range, editedRange: editedRange, delta: delta)
        }
        var literal: [NSRange] = []
        var extents: [NSRange] = []
        var definitions: [NSRange] = []
        for span in spans {
            switch span.kind {
            case .codeBlock, .htmlBlock, .frontMatter: literal.append(moved(span.range))
            case .listItem, .taskItem, .blockQuote, .table: extents.append(moved(span.layoutRange))
            case .linkDefinition: definitions.append(moved(span.range))
            default: break
            }
        }

        guard let scope = IncrementalParse.scope(in: storage.mutableString,
                                                 editedRange: editedRange,
                                                 inserted: inserted,
                                                 literalBlocks: literal,
                                                 extents: extents),
              // A definition gives their address to links anywhere in the
              // document: writing or erasing one concerns them all.
              !definitions.contains(where: { Self.touches($0, editedRange) }),
              storage.mutableString.range(of: "]:", options: .literal,
                                          range: storage.mutableString.lineRange(for: editedRange))
                  .location == NSNotFound else {
            reparse()
            return whole
        }

        let fragment = storage.mutableString.substring(with: scope)
        let fresh = MarkdownParser.parse(fragment, offsetBy: scope.location,
                                         definitions: linkDefinitions.joined(separator: "\n\n"))
        // Nor can one that the edit turned into ordinary text, by gluing it to
        // the paragraph above.
        let stillThere = definitions.allSatisfy { definition in
            NSIntersectionRange(definition, scope).length == 0
                || fresh.contains { $0.kind == .linkDefinition && $0.range == definition }
        }
        guard stillThere, knowsEveryDefinition,
              !changesWhatFollows(fresh, in: scope, of: storage, known: literal) else {
            reparse()
            return whole
        }
        spans = MarkdownParser.splice(spans, replacing: scope, with: fresh, delta: delta)
        spanIndex = SpanIndex(spans)
        return scope
    }

    /// Can what was just parsed not be cut from the rest of the document?
    ///
    /// Three constructs reach past any blank line: an unclosed fence, a raw
    /// HTML block — a comment runs to its `-->` wherever that is — and the
    /// metadata at the top of the file. Plus a link definition, whose links
    /// can be anywhere.
    private func changesWhatFollows(_ fresh: [SyntaxSpan], in scope: NSRange, of storage: NSTextStorage,
                                    known: [NSRange]) -> Bool {
        let reachesTheEnd = scope.upperBound >= storage.length
        if scope.location == 0, storage.mutableString.hasPrefix("---") { return true }
        return fresh.contains { span in
            switch span.kind {
            case .linkDefinition:
                return !linkDefinitions.contains(storage.mutableString.substring(with: span.range))
            case .codeBlock, .htmlBlock:
                // The block next door, which the edit left as it was.
                if known.contains(span.range) { return false }
                // A closing fence ends it whatever comes next.
                if case .codeBlock = span.kind, span.markers.count > 1,
                   span.markers.last?.upperBound == span.range.upperBound { return false }
                guard !reachesTheEnd, span.range.upperBound < scope.upperBound else { return !reachesTheEnd }
                let after = NSRange(location: span.range.upperBound, length: scope.upperBound - span.range.upperBound)
                return storage.mutableString.rangeOfCharacter(
                    from: CharacterSet.whitespacesAndNewlines.inverted, options: [], range: after)
                    .location == NSNotFound
            default:
                return false
            }
        }
    }

    /// The width **actually** offered to the text: the container's width, which
    /// `applyColumnLayout` has bounded to the available space. It is this width
    /// that must decide a table's geometry, not the settings' width.
    ///
    /// Minus the line fragment padding on both sides: the text starts one
    /// padding in from the container's edge and stops one padding before the
    /// other. Given the full width, a table started with the text and ran
    /// one padding past its right edge, beyond the heading rules and code
    /// backgrounds.
    private var renderedColumnWidth: CGFloat {
        guard let container = textView.textContainer, container.size.width > 0 else {
            return typography.columnWidth
        }
        return max(1, container.size.width - container.lineFragmentPadding * 2)
    }

    /// The width at the last render, to know when tables need to be repositioned.
    private var lastRenderedColumnWidth: CGFloat = 0
    /// The width of the window's content at the last layout.
    private var lastLaidOutWidth: CGFloat = 0

    /// Repositions **only the tables and images**, at the current width.
    ///
    /// A grid doesn't hold together through a constraint: it holds together
    /// through the kerning applied to its hidden `|` characters, which is to say
    /// through attributes frozen in the buffer. Changing the container's width
    /// therefore does not reposition it, and after a window resize the table used
    /// to keep the old width's geometry until the next keystroke that touched it.
    private func rerenderBoundedBlocks() {
        guard !isSourceMode, let storage = textView.textStorage, !spans.isEmpty else { return }
        // An image is bounded to the column too: its reserved height follows.
        let text = storage.mutableString
        let blocks = spans.filter { span in
            switch span.kind {
            case .table: true
            case .image: MarkdownRenderer.isBlockImage(span, in: text)
            default: false
            }
        }
        guard !blocks.isEmpty else { return }

        storage.beginEditing()
        for span in blocks { renderBlock(span, in: storage) }
        storage.endEditing()
        rebuildDecorations(storage)
    }

    /// Renders one block again from nothing, whole lines included.
    private func renderBlock(_ span: SyntaxSpan, in storage: NSTextStorage) {
        applyRenderer(to: storage, in: storage.mutableString.lineRange(for: span.range))
    }

    private func applyRenderer(to storage: NSTextStorage, in range: NSRange) {
        // Only the constructs that touch the range are re-passed; the range is
        // that of the edited block, not of the document.
        //
        // "Touch", boundaries included, rather than "intersect": an edit range
        // can be **empty** — deleting the document's last character leaves
        // one — and an empty intersection would then discard every construct.
        let touching = spans.enumerated().filter { Self.isAffected($0.element.layoutRange, by: range) }
        renderer.render(storage,
                        spans: touching.map(\.element),
                        revealed: Set(touching.indices.filter { revealed.contains(touching[$0].offset) }),
                        in: range)
    }

    private var renderer: MarkdownRenderer {
        MarkdownRenderer(typography: typography, documentURL: documentURL, availableWidth: renderedColumnWidth)
    }

    private func rebuildDecorations(_ storage: NSTextStorage) {
        textView.decorations = EditorDecoration.build(from: spans, in: storage,
                                                      typography: typography,
                                                      availableWidth: renderedColumnWidth,
                                                      revealed: revealed)
    }

    private func rerenderEverything() {
        guard let storage = textView.textStorage else { return }
        render(in: NSRange(location: 0, length: storage.length))
    }

    /// Applies attributes to a range, and only that range.
    ///
    /// The decorations, meanwhile, are always rebuilt in full: their computation
    /// only walks the list of constructs without touching the buffer, and it is
    /// negligible next to applying attributes.
    private func render(in range: NSRange) {
        guard let storage = textView.textStorage else { return }
        textView.showsSource = isSourceMode
        guard !isSourceMode else {
            renderSourceMode(storage)
            return
        }
        revealed = currentRevealedIndices()
        applyRenderer(to: storage, in: range)
        textView.typography = typography
        textView.documentURL = documentURL
        rebuildDecorations(storage)
    }

    /// Do the two ranges touch, boundaries included? An empty range touches
    /// another as soon as it is inside it or at its edge.
    static func touches(_ a: NSRange, _ b: NSRange) -> Bool {
        a.location <= b.upperBound && b.location <= a.upperBound
    }

    /// Does rendering this scope concern this block?
    ///
    /// Touching isn't enough: a block that starts right where the scope stops
    /// is not in it, and must be left alone. Rendered without the words it
    /// holds, the table below the paragraph being typed in lost the layout of
    /// its cells. Only an empty scope — what deleting the last character of
    /// the document leaves — has nothing but its edges.
    static func isAffected(_ block: NSRange, by scope: NSRange) -> Bool {
        guard scope.length > 0, block.length > 0 else { return touches(block, scope) }
        return NSIntersectionRange(block, scope).length > 0
    }

    /// The safety net (§4.2): the text as it is in the file, in a fixed-pitch
    /// font, without a single rendering attribute.
    private func renderSourceMode(_ storage: NSTextStorage) {
        let style = typography.sourceParagraphStyle()
        storage.beginEditing()
        storage.setAttributes([
            .font: typography.codeBlock,
            .foregroundColor: Theme.NS.label,
            .paragraphStyle: style,
        ], range: NSRange(location: 0, length: storage.length))
        storage.endEditing()
        // Source mode shows the file, not an interpretation: no drawn mark
        // belongs there.
        textView.decorations = []
    }

    /// Recomputes only the constructs whose reveal state has changed. This is the
    /// app's most frequent operation — an arrow key triggers it — and the only
    /// one that must stay under a millisecond regardless of document size.
    private func updateReveal() {
        guard !isSourceMode, let storage = textView.textStorage else { return }
        // The text has changed and the constructs haven't followed yet: the
        // selection moves before `textDidChange` is sent. Hiding markers at
        // positions from before the edit would hide words.
        guard pendingEdit == nil else { return }
        let next = currentRevealedIndices()
        guard next != revealed else { return }

        let changed = next.symmetricDifference(revealed)
        revealed = next
        applyReveal(of: changed, in: storage)

        // The drawn marks follow the reveal state: the bullet, the checkbox,
        // the rule and the table borders disappear when their source reappears
        // under the caret. The layer is only rebuilt when one of them is
        // affected — this path runs on every arrow key.
        let needsDecorations = changed.contains {
            $0 < spans.count && EditorDecoration.hasRevealDependentMark(spans[$0].kind)
        }
        if needsDecorations || changed.contains(where: { $0 < spans.count && isInsideATable(spans[$0]) }) {
            rebuildDecorations(storage)
        }
    }

    /// Shows or hides the markers of these constructs, per `revealed`.
    private func applyReveal(of changed: Set<Int>, in storage: NSTextStorage) {
        let constructs = changed.filter { $0 < spans.count }.sorted()
        guard !constructs.isEmpty else { return }
        storage.beginEditing()
        defer { storage.endEditing() }

        // A table goes from a grid to its source and back: its fonts, its
        // cells and its markers all change, and it is rendered again whole.
        // So is the one a revealed construct sits in, whose columns just
        // changed width.
        let tables = spans.filter { span in
            guard case .table = span.kind else { return false }
            return constructs.contains { NSIntersectionRange(spans[$0].range, span.range).length > 0 }
        }
        let renderer = self.renderer
        for index in constructs where !tables.contains(where: { NSIntersectionRange($0.range, spans[index].range).length > 0 }) {
            renderer.applyMarkers(storage, span: spans[index], revealed: revealed.contains(index))
        }
        for table in tables { renderBlock(table, in: storage) }
    }

    private func isInsideATable(_ span: SyntaxSpan) -> Bool {
        spans.contains { other in
            guard case .table = other.kind else { return false }
            return NSIntersectionRange(other.range, span.range).length > 0
        }
    }

    /// The line-scope latch: see `RevealPolicy`. The start of the line is
    /// retained rather than its spans, because incremental parsing renumbers
    /// the constructs — the start of the line, however, doesn't move while
    /// typing inside it.
    private var latchedLineStart: Int?

    private func currentRevealedIndices() -> Set<Int> {
        let selection = textView.selectedRange()
        let line = currentLineRange()
        if latchedLineStart != line.location { latchedLineStart = nil }

        // **Landing on a line shows what that line is made of.**
        //
        // The prefix rule — reveal when the caret touches the `#` itself —
        // was written against vertical navigation, where revealing on the
        // whole line made every heading passed through jump sideways. It
        // still holds there, and that is the case it was written for. But it
        // also governed the click, and there it read as a bug: an alpha
        // tester reported that the markers "only show on double click", and
        // they were exactly right — double-clicking the first word of a
        // heading puts the caret at the end of the `## `, the one position
        // on the line that touches the marker. Clicking anywhere else on
        // that same line showed nothing.
        //
        // A click, or a horizontal move, therefore latches the line at once.
        // What the rule protects is untouched: `↑` and `↓` still reveal
        // nothing, so nothing moves while reading.
        let aimed = textView.caretAimedAtLine && selection.length == 0
        let revealed = RevealPolicy.revealedIndices(index: spanIndex,
                                                    selection: selection,
                                                    lineRange: line,
                                                    linePrefixesLatched: latchedLineStart != nil || aimed)
        // The latch engages as soon as a prefix is revealed, and releases
        // itself on the next call made from a different line.
        latchedLineStart = revealed.contains { index in
            index < spanIndex.spans.count && spanIndex.spans[index].kind.revealScope == .wholeLine
        } ? line.location : nil
        return revealed
    }

    /// The range of the caret's line, terminator excluded.
    ///
    /// Computed directly on the buffer rather than read from a line table:
    /// `NSString.lineRange(for:)` costs the length of **one line**, where
    /// rebuilding the table cost the whole document — 1.7 ms per 10,000-word
    /// chunk, on every keystroke, for a single useful line.
    private func currentLineRange() -> NSRange {
        guard let storage = textView.textStorage else { return NSRange(location: 0, length: 0) }
        let caret = min(textView.selectedRange().location, storage.length)
        var line = storage.mutableString.lineRange(for: NSRange(location: caret, length: 0))
        // `lineRange(for:)` includes the terminator; §2.2 wants it excluded, or
        // a caret at the start of the next line would reveal the previous one.
        while line.length > 0 {
            let last = storage.mutableString.character(at: line.upperBound - 1)
            guard last == 10 || last == 13 else { break }
            line.length -= 1
        }
        return line
    }

    // MARK: - Column layout

    /// Centers the text column in the window (§7). The width is measured in
    /// characters on the actual font, not fixed in points, so it follows the
    /// choice of font and size.
    /// **Never call this from the typing cycle.**
    ///
    /// Rewriting `textContainerInset` and the container's size invalidates the
    /// layout of the *entire* document. Called on every keystroke, this single
    /// line used to cost more than parsing and rendering combined. It only
    /// needs to run when the available width or the typography changes: that
    /// is, on resize and in settings.
    func applyColumnLayout() {
        guard let container = textView.textContainer else { return }
        let available = scrollView.contentSize.width
        // **No measured space, no decision.**
        //
        // The scroll view has no size yet until it is inside a laid-out
        // window. The calculation that follows used to answer that with a
        // one-point-wide column — the old 240 floor masked it, giving a wrong
        // width rather than none. The next pass is waited for, since it is
        // coming anyway.
        guard available > 1 else { return }

        // **The column never exceeds the available space.**
        //
        // The calculation used to set a fixed 240-point floor and a fixed
        // 24-point margin. At the minimum window size,
        // only 200 points of width remain: the column overflowed, and since
        // the view isn't horizontally resizable, the text was cut off
        // outright.
        //
        // The margin yields before the column, and the column before
        // everything.
        let margin = min(Theme.Space.s24, available / 8)
        let column = max(1, min(typography.columnWidth, available - margin * 2))
        let inset = max(0, (available - column) / 2)
        let relayout = { [self] in
            lastLaidOutWidth = available
            textView.textContainerInset = NSSize(width: inset, height: Theme.Space.s64)
            container.size = NSSize(width: column, height: .greatestFiniteMagnitude)
            container.widthTracksTextView = false
        }

        // Tables don't follow on their own: see `rerenderBoundedBlocks()`. The cost
        // is only paid when the width has actually changed — this method is
        // called on every layout pass.
        guard abs(column - lastRenderedColumnWidth) > 0.5 else {
            relayout()
            return
        }
        keepingReadingPosition {
            relayout()
            lastRenderedColumnWidth = column
            rerenderBoundedBlocks()
        }
    }

    // MARK: - Reading position

    /// The first character on screen.
    var firstVisibleCharacter: Int {
        let visible = scrollView.documentVisibleRect
        return textView.characterIndexForInsertion(
            at: NSPoint(x: visible.minX + textView.textContainerInset.width + 1, y: visible.minY + 1))
    }

    private var isKeepingPosition = false

    /// The line at the top of the window, as of the last scroll.
    ///
    /// Asking when the window changes size is too late: AppKit has resized the
    /// view by then, and what is under the top edge is no longer what was
    /// being read.
    private var anchor: (character: Int, above: CGFloat)?

    @objc private func didScroll(_ notification: Notification) {
        guard !isKeepingPosition, scrollView.contentSize.width == lastLaidOutWidth else { return }
        updateAnchor()
    }

    private func updateAnchor() {
        let top = scrollView.documentVisibleRect.minY
        // At the top, there is nothing above to push the text down.
        guard top > Theme.Space.s64 else {
            anchor = nil
            return
        }
        let character = firstVisibleCharacter
        anchor = (character, max(0, top - (lineTop(of: character) ?? top)))
    }

    /// Runs a change that wraps the lines differently, and leaves the same
    /// text at the top of the window.
    ///
    /// The scroll position is a distance in points. Narrowing the window or
    /// enlarging the font makes everything above longer, and the paragraph
    /// being read went off the bottom of the screen.
    private func keepingReadingPosition(_ change: () -> Void) {
        guard !isKeepingPosition, let anchor else {
            change()
            return
        }
        isKeepingPosition = true
        change()
        scroll(toCharacter: anchor.character, above: anchor.above)
        isKeepingPosition = false
    }

    private func lineTop(of character: Int) -> CGFloat? {
        guard let layout = textView.textLayoutManager,
              let content = textView.textContentStorage,
              let location = content.location(content.documentRange.location, offsetBy: character),
              let fragment = layout.textLayoutFragment(for: location) else { return nil }
        let offset = layout.offsetInFragment(fragment, of: location)
        let line = fragment.textLineFragments.last { $0.characterRange.location <= offset }
        return fragment.layoutFragmentFrame.minY + (line?.typographicBounds.minY ?? 0) + textView.textContainerOrigin.y
    }

    /// Puts the line of this character at the top of the window.
    @discardableResult
    func scroll(toCharacter index: Int, above: CGFloat = 0) -> Bool {
        let clip = scrollView.contentView
        guard clip.bounds.height > 1, lineTop(of: index) != nil else { return false }

        // **`scrollRangeToVisible` first, and it is not redundant.**
        //
        // Setting the origin by hand is what puts the line at the *top* of
        // the viewport rather than merely on screen. But the origin is
        // clamped against `textView.frame.height`, and with TextKit 2 that
        // height is one screenful until the layout catches up: computing the
        // clamp straight away landed a document reopened at its end about a
        // third of the way down. Scrolling by range grows the frame first.
        textView.scrollRangeToVisible(NSRange(location: index, length: 0))
        // The heights of what hasn't been laid out are estimates. Going there
        // lays some of it out, which moves the line: so it is aimed at again
        // until it holds still.
        for _ in 0..<6 {
            textView.textLayoutManager?.textViewportLayoutController.layoutViewport()
            guard let target = lineTop(of: index) else { return false }
            let maximum = max(0, textView.frame.height - clip.bounds.height)
            let y = min(max(0, target + above), maximum)
            if abs(clip.bounds.origin.y - y) < 1 { break }
            clip.setBoundsOrigin(NSPoint(x: clip.bounds.origin.x, y: y))
        }
        scrollView.reflectScrolledClipView(clip)
        return true
    }

    // MARK: - Commands

    func toggleSourceMode() {
        let selection = textView.selectedRange()
        isSourceMode.toggle()
        rerenderEverything()

        // §6: the selection is kept, but **extended to the markers of its
        // constructs**. Selecting a bold word only selects the word — its `**`
        // were invisible. Switching to source without extending would leave a
        // selection that cuts a construct in two, and a `⌘X` would produce an
        // orphaned `**`.
        if isSourceMode, selection.length > 0 {
            textView.setSelectedRange(extendedToConstructs(selection))
        }
    }

    /// The selection widened to the inline constructs it touches.
    ///
    /// Inline constructs only: widening to blocks would jump the selection
    /// from a word to an entire chapter as soon as it is under a heading.
    private func extendedToConstructs(_ selection: NSRange) -> NSRange {
        var result = selection
        for span in spans where span.kind.revealScope == .innermostInline {
            guard NSIntersectionRange(span.range, selection).length > 0 else { continue }
            result = NSUnionRange(result, span.range)
        }
        let length = textView.textStorage?.length ?? 0
        return NSIntersectionRange(result, NSRange(location: 0, length: length))
    }

    /// Wraps the selection, or removes the formatting if it is already there
    /// (§2.5).
    func wrapSelection(with marker: String) {
        guard !isSourceMode else { return }
        _ = apply(TypingBehaviour.wrap(text, selection: textView.selectedRange(), with: marker))
    }

    func setHeadingLevel(_ level: Int) {
        guard !isSourceMode else { return }
        _ = apply(TypingBehaviour.setHeadingLevel(level, in: text, selection: textView.selectedRange()))
    }

    /// Places a link around the selection, the address coming from the
    /// pasteboard if it contains one.
    func insertLink() {
        guard !isSourceMode else { return }
        let pasted = NSPasteboard.general.string(forType: .string)
        let url = pasted.flatMap { TypingBehaviour.looksLikeURL($0) ? $0.trimmingCharacters(in: .whitespacesAndNewlines) : nil }
        _ = apply(TypingBehaviour.link(in: text, selection: textView.selectedRange(), url: url))
    }

    /// Checks or unchecks the task on the caret's line (`⌘⏎`).
    ///
    /// Clicking the checkbox would be enough for a sighted user. It is not
    /// enough for §8: a function that only exists with a mouse doesn't exist
    /// for anyone without one.
    @discardableResult
    func toggleTaskAtCaret() -> Bool {
        let caret = textView.selectedRange().location
        guard let index = spans.firstIndex(where: { span in
            guard case .taskItem = span.kind else { return false }
            return RevealPolicy.contains(span.range, caret)
        }) else { return false }
        return toggle(spans[index])
    }

    /// Checks or unchecks the task whose content is this range — the one the
    /// clicked decoration carries.
    private func toggleTask(atContent range: NSRange) -> Bool {
        guard let index = spans.firstIndex(where: { span in
            guard case .taskItem = span.kind else { return false }
            return span.content == range
        }) else { return false }
        return toggle(spans[index])
    }

    private func toggle(_ span: SyntaxSpan) -> Bool {
        guard !isSourceMode, let marker = span.markers.first else { return false }
        return apply(TypingBehaviour.toggleTask(in: text,
                                                marker: marker,
                                                caret: textView.selectedRange().location))
    }

    /// Applies an edit computed by `TypingBehaviour`.
    ///
    /// It goes through `shouldChangeText(in:replacementString:)`, which is
    /// what registers the undo in the view's `NSUndoManager` rather than in a
    /// parallel stack: a `⌘Z` undoes list continuation the same way it undoes
    /// a keystroke, without anything having been written for it.
    @discardableResult
    private func apply(_ edit: TypingBehaviour.Edit?) -> Bool {
        guard let edit, let storage = textView.textStorage,
              edit.range.upperBound <= storage.length else { return false }

        // An edit that changes no character only moves the caret — this is
        // the case of the closing marker being crossed. Sending it through
        // the undo stack would register a step that undoes nothing.
        let selection = { (caret: Int) in
            NSRange(location: min(caret, storage.length),
                    length: min(edit.selectionLength, storage.length - min(caret, storage.length)))
        }
        guard edit.range.length > 0 || !edit.replacement.isEmpty else {
            textView.setSelectedRange(selection(edit.caret))
            return true
        }

        guard textView.shouldChangeText(in: edit.range, replacementString: edit.replacement) else {
            return false
        }
        if let name = edit.undoName {
            textView.undoManager?.setActionName(name)
        }
        storage.replaceCharacters(in: edit.range, with: edit.replacement)
        textView.didChangeText()
        textView.setSelectedRange(selection(edit.caret))
        return true
    }

    /// `⌫` between the two halves of a pair deletes both of them.
    private func deletePair(at selection: NSRange) -> Bool {
        guard !isSourceMode else { return false }
        return apply(TypingBehaviour.deletingPair(in: text, selection: selection))
    }

    /// Is the caret inside code, where markdown markers don't apply? Goes
    /// through the index rather than the full list: the question is asked on
    /// every character typed (§9).
    private func isInsideCode(at location: Int) -> Bool {
        spanIndex.candidates(near: location, line: currentLineRange()).contains { index in
            guard index < spanIndex.spans.count else { return false }
            let span = spanIndex.spans[index]
            switch span.kind {
            case .inlineCode, .codeBlock:
                return NSLocationInRange(location, span.range)
            default:
                return false
            }
        }
    }

    /// Is the selection in the **content** of a code block, of raw HTML or of
    /// the metadata? The fence line itself doesn't count: `⏎` there enters
    /// the block.
    private func isInsideLiteralBlock(at selection: NSRange) -> Bool {
        spanIndex.candidates(near: selection.location, line: currentLineRange()).contains { index in
            guard index < spanIndex.spans.count else { return false }
            let span = spanIndex.spans[index]
            switch span.kind {
            case .codeBlock, .htmlBlock, .frontMatter:
                return selection.location >= span.content.location
                    && selection.location <= span.content.upperBound
                    && selection.location < span.range.upperBound
            default:
                return false
            }
        }
    }

    /// `⌘`+click on a footnote reference jumps to its other half.
    ///
    /// A footnote lives in two places: the `[^1]` reference in the flow of the
    /// text, and its `[^1]: …` definition down at the bottom. Linking them by
    /// mouse is what makes them usable: without it, checking a footnote
    /// requires scrolling the document, reading it, and then finding where one
    /// left off.
    ///
    /// The gesture is the same in both directions, and it is the one used for
    /// links: nothing new to learn.
    private func jumpBetweenFootnoteHalves(at index: Int) -> Bool {
        guard !isSourceMode else { return false }

        let identifier: String
        let goingToDefinition: Bool
        if let span = spans.first(where: { span in
            guard case .footnoteReference = span.kind else { return false }
            return NSLocationInRange(index, span.range)
        }), case .footnoteReference(let name) = span.kind {
            (identifier, goingToDefinition) = (name, true)
        } else if let span = spans.first(where: { span in
            guard case .footnoteDefinition = span.kind else { return false }
            // Only the label answers, not the note's text: otherwise, every
            // click inside a note being written would jump elsewhere.
            return span.markers.contains { NSLocationInRange(index, $0) }
                || NSLocationInRange(index, NSRange(location: span.range.location,
                                                    length: span.content.location - span.range.location))
        }), case .footnoteDefinition(let name) = span.kind {
            (identifier, goingToDefinition) = (name, false)
        } else {
            return false
        }

        let destination = spans.first { span in
            switch span.kind {
            case .footnoteDefinition(let name) where goingToDefinition: return name == identifier
            case .footnoteReference(let name) where !goingToDefinition: return name == identifier
            default: return false
            }
        }
        guard let destination else { return false }

        // The caret goes to the **content**, never to a marker: landing inside
        // a `[^` would reopen the syntax at the exact moment text is being
        // read.
        textView.setSelectedRange(NSRange(location: destination.content.location, length: 0))
        textView.scrollRangeToVisible(destination.range)
        textView.showFindIndicator(for: destination.range)
        return true
    }

    /// `⌘`+click on `[text](#a-heading)` scrolls to that heading.
    ///
    /// A README's table of contents is made of nothing but these, and until
    /// now it was the one link in the file that did nothing at all: an anchor
    /// has no URL to hand to the system, so the click fell through the
    /// opening path and stopped there. Someone reading a long README could
    /// reasonably conclude that the app did not do links.
    ///
    /// The slug computed here is GitHub's: lowercased, punctuation dropped,
    /// spaces turned into hyphens. Matching it exactly is what makes an
    /// anchor written for the rendered page land in the same place here.
    private func jumpToAnchor(at index: Int) -> Bool {
        guard !isSourceMode else { return false }

        // The innermost link containing the click: a link inside a list item
        // inside a quote must answer for itself, not for its container.
        let clicked = spans.filter { span in
            guard case .link = span.kind else { return false }
            return NSLocationInRange(index, span.range)
        }.min { $0.range.length < $1.range.length }
        guard let clicked, case .link(let destination) = clicked.kind,
              destination.hasPrefix("#") else { return false }

        let wanted = String(destination.dropFirst())
        let target = (wanted.removingPercentEncoding ?? wanted).lowercased()
        let text = textView.string as NSString
        let heading = spans.first { span in
            guard case .heading = span.kind, span.content.upperBound <= text.length else { return false }
            return Self.anchorSlug(text.substring(with: span.content)) == target
        }
        guard let heading else { return false }

        // Like a footnote jump: the caret lands on the content, never inside
        // a marker, and the destination is flashed so the eye finds it.
        textView.setSelectedRange(NSRange(location: heading.content.location, length: 0))
        textView.scrollRangeToVisible(heading.range)
        textView.showFindIndicator(for: heading.content)
        return true
    }

    /// A heading's anchor, the way GitHub computes it.
    ///
    /// Everything that is not a letter, a digit, a hyphen or an underscore is
    /// dropped, which is also what removes the `**` of a heading formatted in
    /// bold; a space becomes a hyphen. Two headings with the same text would
    /// need a `-1` suffix — that is left out on purpose: guessing wrong there
    /// scrolls to the wrong section, and doing nothing at least says so.
    static func anchorSlug(_ heading: String) -> String {
        var slug = ""
        for character in heading.lowercased() {
            if character.isLetter || character.isNumber || character == "-" || character == "_" {
                slug.append(character)
            } else if character == " " {
                slug.append("-")
            }
        }
        return slug
    }

    /// `⇥` placed right before the closing tag jumps over it.
    ///
    /// This is the exit from `**bold|**` without lifting the hand, and the
    /// exact counterpart of the auto-pairs: they place the closing marker,
    /// this crosses it. The condition is strict — the caret must be **at the
    /// end of the content**, not anywhere inside it — or `⇥` would stop
    /// indenting.
    private func escapeFormat() -> Bool {
        guard !isSourceMode else { return false }
        let selection = textView.selectedRange()
        guard selection.length == 0 else { return false }

        var innermost: NSRange?
        for index in spanIndex.candidates(near: selection.location, line: currentLineRange())
        where index < spanIndex.spans.count {
            let span = spanIndex.spans[index]
            guard span.kind.revealScope == .innermostInline,
                  span.content.upperBound == selection.location,
                  span.range.upperBound > selection.location else { continue }
            if innermost == nil || span.range.length < innermost!.length { innermost = span.range }
        }
        guard let innermost else { return false }
        textView.setSelectedRange(NSRange(location: innermost.upperBound, length: 0))
        return true
    }

    /// Deletes the entire construct when `⌫` would land on a marker (§2.5).
    /// Returns `false` to let `NSTextView` do its usual work in every other
    /// case.
    private func deleteConstruct(at selection: NSRange) -> Bool {
        guard !isSourceMode, selection.location > 0, let storage = textView.textStorage else { return false }
        let target = selection.location - 1

        // The targeted construct is the one whose marker contains the
        // position about to be deleted.
        //
        // Delimited blocks are excluded from this, and it is a safeguard, not
        // a simplification: their markers are the two fences of an entire
        // block. A `⌫` at the end of a  ```swift  line would have erased the
        // closing fence ten lines below, without anything showing it — and in
        // a table, it would have removed every `|` at once.
        guard let index = spans.firstIndex(where: { span in
            span.kind.revealScope != .wholeBlock
                && span.markers.contains { NSLocationInRange(target, $0) }
        }) else { return false }

        let span = spans[index]
        guard span.range.upperBound <= storage.length else { return false }
        if case .blockQuote = span.kind, apply(TypingBehaviour.joiningQuote(in: text, selection: selection)) {
            return true
        }

        // **A single edit, and it goes through `shouldChangeText`.**
        //
        // The previous version removed the markers one by one, directly in
        // the `NSTextStorage`, between a `beginUndoGrouping` and an
        // `endUndoGrouping`. But it isn't the group that registers an undo,
        // it's `shouldChangeText(in:replacementString:)`: the group was
        // therefore empty, and `⌘Z` did not restore the erased `**`. The
        // stack still said `canUndo`, though — the undo existed, it just
        // undid nothing, which is the worst of the two forms.
        //
        // Replacing the entire construct with just its content does the same
        // work in one edit, which the view can undo like a keystroke.
        let kept = withoutMarkers(span, in: storage)
        guard textView.shouldChangeText(in: span.range, replacementString: kept) else { return false }
        textView.undoManager?.setActionName("Remove Formatting")
        storage.replaceCharacters(in: span.range, with: kept)
        textView.didChangeText()

        // **The caret stays where it was**, minus what just disappeared in
        // front of it.
        //
        // It used to go to the start of the content. On `**word**`, `⌫` did
        // remove the bold, but sent the caret three characters back, in front
        // of the word: the next keystroke was written to the left of what had
        // just been unformatted. This was the app's most frequent bug, since
        // it triggered on every format removal.
        let removed = span.markers.reduce(0) { total, marker in
            total + max(0, min(marker.upperBound, selection.location) - marker.location)
        }
        let end = span.range.location + kept.utf16.count
        textView.setSelectedRange(NSRange(
            location: min(max(span.range.location, selection.location - removed), end),
            length: 0))
        return true
    }

    /// A construct's text, with its markers removed.
    private func withoutMarkers(_ span: SyntaxSpan, in storage: NSTextStorage) -> String {
        let text = storage.mutableString
        var kept = ""
        var cursor = span.range.location
        for marker in span.markers.sorted(by: { $0.location < $1.location }) {
            guard marker.location >= cursor, marker.upperBound <= span.range.upperBound else { continue }
            kept += text.substring(with: NSRange(location: cursor, length: marker.location - cursor))
            cursor = marker.upperBound
        }
        return kept + text.substring(with: NSRange(location: cursor,
                                                   length: span.range.upperBound - cursor))
    }

    // MARK: - Reactions

    private func handleTextChange(byUndoManager: Bool = false) {
        let length = textView.textStorage?.length ?? 0
        let edit = pendingEdit ?? PendingEdit(range: NSRange(location: 0, length: length), delta: 0)
        pendingEdit = nil

        // What was revealed, in the text from after the edit.
        let wasRevealed = revealed.filter { $0 < spans.count }.map { index in
            let span = spans[index]
            let range = IncrementalParse.shift(span.range, editedRange: edit.range, delta: edit.delta)
            return span.shifted(by: range.location - span.range.location)
        }
        let scope = reparseIncrementally(editedRange: edit.range, delta: edit.delta)
        render(in: scope)
        settleReveal(from: wasRevealed, outside: scope)
        // Only now: the parse finally matches the buffer.
        onTextChanged?(byUndoManager)
    }

    /// `⌘Z` and `⇧⌘Z` change the text without `textDidChange` ever being
    /// sent. Nothing was parsed again then: bold, bullets and hidden markers
    /// stayed at the positions they had before, over other words, until the
    /// next key.
    @objc private func undoManagerDidFinish(_ notification: Notification) {
        guard let manager = notification.object as? UndoManager, manager === textView.undoManager else { return }
        settlePendingEdit(byUndoManager: true)
    }

    private func settlePendingEdit(byUndoManager: Bool = false) {
        // An accent being composed isn't text yet.
        guard pendingEdit != nil, !textView.hasMarkedText() else { return }
        handleTextChange(byUndoManager: byUndoManager)
    }

    /// The edited block has just been rendered with the right markers. The
    /// rest of the document hasn't: an undo, or a checkbox ticked far from the
    /// caret, moves the caret and the edit in two different places, and a
    /// heading left that way kept its `##` on screen for good.
    private func settleReveal(from previous: [SyntaxSpan], outside scope: NSRange) {
        guard !isSourceMode, let storage = textView.textStorage else { return }
        var changed = Set<Int>()
        for index in revealed where !NSLocationInRange(spans[index].range.location, scope) {
            if !previous.contains(where: { $0.range == spans[index].range && $0.kind == spans[index].kind }) {
                changed.insert(index)
            }
        }
        for old in previous where !NSLocationInRange(old.range.location, scope) {
            if let index = spans.firstIndex(where: { $0.range == old.range && $0.kind == old.kind }),
               !revealed.contains(index) {
                changed.insert(index)
            }
        }
        guard !changed.isEmpty else { return }
        applyReveal(of: changed, in: storage)
        rebuildDecorations(storage)
    }

    /// Images may have been added or replaced while another app was in front.
    @objc private func windowCameBack(_ notification: Notification) {
        guard notification.object as? NSWindow === textView.window, textView.window != nil else { return }
        refreshImages()
    }

    func refreshImages() {
        ImageStore.shared.refresh()
        guard imageGeneration != ImageStore.shared.generation else { return }
        imageGeneration = ImageStore.shared.generation
        keepingReadingPosition { rerenderBoundedBlocks() }
    }

    @objc private func appearanceChanged() {
        // Colors already applied in the buffer were resolved at the moment
        // they were applied: a light/dark switch doesn't update them on its
        // own.
        rerenderEverything()
    }

    @objc private func settingsChanged() {
        // Fonts are cached by (family, size) pair: changing the font would
        // leave the old one in the cache.
        FontCache.shared.clear()

        // **Only re-render if the rendering actually changed.**
        //
        // A single notification warns of *any* settings change, and the
        // response used to be reassigning `typography`, whose `didSet`
        // re-applies attributes across the entire document. Toggling focus
        // mode, which is only a veil laid over the rendering, or changing the
        // word-count goal, which touches nothing at all, therefore cost a
        // full render: several hundred milliseconds on a long document, for
        // nothing.
        let settings = AppSettings.shared
        if typography != settings.typography {
            typography = settings.typography
        }
    }
}

// MARK: - NSTextViewDelegate

extension EditorController: NSTextViewDelegate {

    func textDidChange(_ notification: Notification) {
        handleTextChange()
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        // Before everything else: the caret must be somewhere writable, or
        // the rendering would be computed for a position that doesn't exist
        // on screen.
        updateReveal()
    }
}


// MARK: - NSTextStorageDelegate

extension EditorController: NSTextStorageDelegate {

    /// **Records** the modified range, without parsing anything here.
    ///
    /// This is the only place that knows precisely what changed —
    /// `textDidChange(_:)` doesn't say. But re-parsing from this callback
    /// would mean re-entering an edit that is still being processed, which is
    /// the surest way to corrupt `NSTextStorage`'s ranges. It is recorded, and
    /// the work happens on the next turn.
    nonisolated func textStorage(_ textStorage: NSTextStorage,
                                 didProcessEditing editedMask: NSTextStorageEditActions,
                                 range editedRange: NSRange,
                                 changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters) else { return }
        MainActor.assumeIsolated {
            let edit = PendingEdit(range: editedRange, delta: delta)
            pendingEdit = pendingEdit?.followed(by: edit) ?? edit
            // Whoever made the change, it is rendered: this does nothing when
            // `textDidChange` has already been sent by then.
            Task { @MainActor [weak self] in self?.settlePendingEdit() }
        }
    }
}

/// The part of the text modified since the last parse.
///
/// One `textDidChange` can follow **several** edits: "Replace All" makes one
/// per match, an undo replays a whole group. Only the last used to be kept —
/// the constructs of all the others stayed where they were before, and bold
/// or bullets landed on the wrong words until the next full parse.
struct PendingEdit: Equatable {
    /// In the text as it stands after the edit.
    var range: NSRange
    var delta: Int

    func followed(by next: PendingEdit) -> PendingEdit {
        let before = IncrementalParse.shift(range, editedRange: next.range, delta: next.delta)
        return PendingEdit(range: NSUnionRange(before, next.range), delta: delta + next.delta)
    }
}

private extension NSTextLayoutManager {
    /// Where a location falls inside its fragment, in characters.
    func offsetInFragment(_ fragment: NSTextLayoutFragment, of location: any NSTextLocation) -> Int {
        offset(from: fragment.rangeInElement.location, to: location)
    }
}
