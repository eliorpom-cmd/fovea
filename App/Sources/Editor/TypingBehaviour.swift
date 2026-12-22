// Fovea — a native WYSIWYG markdown editor. Copyright (C) 2026 Elior Pommier.
// Licensed under the GNU GPL v3 or later. See LICENSE.
import Foundation

/// What happens while typing (§2.5).
///
/// A WYSIWYG editor is judged as much by what happens under the fingers as
/// by what it displays. This whole file is **pure**: it takes a text, a
/// selection and a key, and returns the edit to apply. No AppKit, so it's
/// entirely testable without launching a UI.
enum TypingBehaviour {

    /// An edit to apply to the buffer.
    struct Edit: Equatable {
        var range: NSRange
        var replacement: String
        /// Where to place the caret next, as an absolute offset **after**
        /// the edit.
        var caret: Int
        /// The action's name in the Undo menu. `nil` groups it with the
        /// keystroke in progress instead of opening its own step.
        var undoName: String?
        /// Length of the selection to leave after the edit. Zero, the usual
        /// case, places a plain caret; it's wrapping a selection that needs
        /// to preserve it.
        var selectionLength: Int = 0
    }

    // MARK: - Newline inside a list or a quote

    /// `⏎` on an item creates the next item at the same level. `⏎` on an
    /// empty item exits the list and removes the marker (§2.5). A blockquote
    /// follows the same two rules, and so does a list inside one.
    ///
    /// - Returns: `nil` when the key should keep its usual behavior.
    static func newline(in text: String, selection: NSRange) -> Edit? {
        let units = Array(text.utf16)
        guard selection.upperBound <= units.count else { return nil }
        let line = lineRange(units, containing: selection.location)

        if selection.length == 0, let inside = enteringFence(units, line: line, caret: selection.location) {
            return Edit(range: NSRange(location: selection.location, length: 0),
                        replacement: "", caret: inside, undoName: nil)
        }

        let quote = quotePrefix(units, line: line)
        let rest = NSRange(location: line.location + quote, length: line.length - quote)
        let item = listPrefix(units, line: rest)
        guard item != nil || quote > 0 else { return nil }
        let contentStart = item?.upperBound ?? rest.location

        // **Before the marker, `⏎` stays a `⏎`.**
        //
        // The caret can land right at the start of the line: the reveal rule
        // lets it enter the `- `, and `⌘←` sends it there. Continuation used
        // to apply anyway: the result was `- - item`, a bullet added in front
        // of the one that hadn't actually been left. What's wanted here is a
        // blank line above, which is the ordinary behavior.
        guard selection.location >= contentStart else { return nil }

        // Nothing after the marker. `⏎` exits.
        //
        // **Removing the marker alone isn't enough to exit.** The line, now
        // empty, stays attached to the previous item, and the first word
        // typed next becomes a *lazy continuation* in the CommonMark sense:
        // `- item\ntext` files `text` **inside** the bullet. The list looked
        // left, but the file said otherwise, and proved it the next time it
        // was reopened elsewhere. A blank line above is needed, unless there
        // is already one, or the item was the document's first line.
        let isEmpty = (contentStart..<line.upperBound).allSatisfy { isSpace(units[$0]) }
        if selection.length == 0, isEmpty {
            // Out of the list first, then out of the quote, one level at a
            // time.
            let kept = item != nil ? quote : outerQuote(units, line: line, prefix: quote)
            let outer = slice(units, NSRange(location: line.location, length: kept))
            let separator = needsBlankLineAbove(units, line: line) ? "\n" + outer : ""
            let start = line.location + kept
            return Edit(range: NSRange(location: start, length: line.upperBound - start),
                        replacement: separator,
                        caret: start + separator.utf16.count,
                        undoName: item != nil ? "Exit List" : "Exit Quote")
        }

        let lead = slice(units, NSRange(location: line.location, length: quote))
        let next = lead + (item.map { continuation(units, prefix: $0) } ?? "")
        // The space between the two halves of a cut sentence would open the
        // new line: `-  beta`.
        var end = selection.upperBound
        while end < units.count, isSpace(units[end]) { end += 1 }
        let caret = selection.location + 1 + next.utf16.count

        // The items below take the number after: without it, inserting one in
        // the middle of a list left two number twos.
        var replacement = "\n" + next
        if quote == 0, let item, let number = orderedNumber(units, item: item) {
            let below = lineRange(units, containing: end)
            if let shifted = renumbering(units, after: below, indent: leadingSpaces(units, line: line),
                                         from: number + 1) {
                replacement += slice(units, NSRange(location: end, length: below.upperBound - end)) + shifted.text
                end = shifted.end
            }
        }
        return Edit(range: NSRange(location: selection.location, length: end - selection.location),
                    replacement: replacement, caret: caret, undoName: nil)
    }

    /// `⏎` at the end of an opening fence goes **into** the block when its
    /// empty line is already waiting there, rather than adding another.
    private static func enteringFence(_ units: [UInt16], line: NSRange, caret: Int) -> Int? {
        guard caret == line.upperBound, let mark = fenceMark(units, line: line),
              line.upperBound < units.count else { return nil }
        let inside = lineRange(units, containing: line.upperBound + 1)
        guard inside.length == 0, inside.upperBound < units.count else { return nil }
        let closing = lineRange(units, containing: inside.upperBound + 1)
        guard fenceMark(units, line: closing) == mark,
              (closing.location..<closing.upperBound).allSatisfy({ units[$0] == mark || isSpace(units[$0]) })
        else { return nil }

        // Is it the opening one? The fence that closes a block can also be
        // followed by a blank line and another block.
        var isOpen = false
        var cursor = 0
        while cursor < line.location {
            let previous = lineRange(units, containing: cursor)
            if fenceMark(units, line: previous) == mark { isOpen.toggle() }
            cursor = previous.upperBound + 1
        }
        return isOpen ? nil : inside.location
    }

    private static func fenceMark(_ units: [UInt16], line: NSRange) -> UInt16? {
        var offset = line.location
        while offset < line.upperBound, units[offset] == 32 { offset += 1 }
        guard offset + 2 < line.upperBound, units[offset] == 96 || units[offset] == 126,
              units[offset + 1] == units[offset], units[offset + 2] == units[offset] else { return nil }
        return units[offset]
    }

    /// The items that follow a new one, each moved up by one.
    ///
    /// Only a list that counts is renumbered: one written `1. 1. 1.` is
    /// legal, meant, and left alone (§5).
    private static func renumbering(_ units: [UInt16], after line: NSRange, indent: Int,
                                    from first: Int) -> (text: String, end: Int)? {
        var text = ""
        var pending = ""
        var end: Int?
        var expected = first
        var cursor = line.upperBound
        while cursor < units.count {
            let next = lineRange(units, containing: cursor + 1)
            let depth = leadingSpaces(units, line: next)
            if depth == indent, let item = listPrefix(units, line: next),
               orderedNumber(units, item: item) == expected {
                let digits = String(expected).utf16.count
                let tail = NSRange(location: next.location + indent + digits, length: next.length - indent - digits)
                text += pending + "\n" + String(repeating: " ", count: indent) + String(expected + 1) + slice(units, tail)
                pending = ""
                expected += 1
                end = next.upperBound
            } else if next.length > 0, depth > indent || units[next.location] == 9 {
                // What the item above contains.
                pending += "\n" + slice(units, next)
            } else {
                break
            }
            cursor = next.upperBound
        }
        return end.map { (text, $0) }
    }

    /// The number an ordered item is written with.
    private static func orderedNumber(_ units: [UInt16], item: NSRange) -> Int? {
        let digits = slice(units, item).drop { $0 == " " || $0 == "\t" }.prefix { $0.isNumber }
        return Int(digits)
    }

    /// The next item's marker: the same indentation, the same bullet, and
    /// the next number for an ordered list. A checked box starts over
    /// unchecked: no one wants ten already-done tasks created at once.
    private static func continuation(_ units: [UInt16], prefix: NSRange) -> String {
        let raw = String(decoding: units[prefix.location..<(prefix.location + prefix.length)], as: UTF16.self)
        let indent = String(raw.prefix { $0 == " " || $0 == "\t" })
        let body = raw.dropFirst(indent.count)

        if let checkbox = body.range(of: "[ ]") ?? body.range(of: "[x]") ?? body.range(of: "[X]") {
            let bullet = body[body.startIndex..<checkbox.lowerBound]
            return indent + bullet + "[ ] "
        }
        let digits = body.prefix { $0.isNumber }
        if let number = Int(digits), let delimiter = body.dropFirst(digits.count).first {
            return "\(indent)\(number + 1)\(delimiter) "
        }
        return raw
    }

    // MARK: - Indentation

    /// `⇥` and `⇧⇥` inside a list change its level. Elsewhere, tab stays tab.
    ///
    /// Every selected item moves, and what they contain moves with them: an
    /// item indented alone would become the sibling of its own children.
    ///
    /// **By how much is read from the list, not fixed at two spaces.** An
    /// item is nested once it reaches the *text* of the one above: two
    /// columns after a `- `, but three after a `1. `. With two everywhere, a
    /// numbered list never nested at all.
    static func indent(in text: String, selection: NSRange, outdent: Bool) -> Edit? {
        let units = Array(text.utf16)
        guard selection.upperBound <= units.count else { return nil }
        let first = lineRange(units, containing: selection.location)
        guard let origin = itemStart(units, line: first) else { return nil }

        // The selected lines, then the ones nested under the last of them.
        var lines = [first]
        while let last = lines.last, last.upperBound < selection.upperBound {
            let next = lineRange(units, containing: last.upperBound + 1)
            // A selection that stops at the very start of a line doesn't
            // include it.
            if next.location == selection.upperBound { break }
            lines.append(next)
        }
        let shallowest = lines.compactMap { itemStart(units, line: $0)?.indent }.min() ?? origin.indent
        while let last = lines.last, last.upperBound < units.count {
            let next = lineRange(units, containing: last.upperBound + 1)
            let depth = indentation(units, line: next)
            guard next.length > depth.quote + depth.width, depth.width > shallowest else { break }
            lines.append(next)
        }

        let above = itemsAbove(units, line: first, quote: origin.quote)
        let usesTabs = origin.usesTab
        let step: Int
        if outdent {
            guard origin.indent > 0 else { return nil }
            let parent = above.first { $0.indent < origin.indent }
            step = usesTabs ? 1 : min(origin.indent, origin.indent - (parent?.indent ?? max(0, origin.indent - 2)))
        } else if let sibling = above.first(where: { $0.indent <= origin.indent }), !usesTabs {
            step = sibling.indent + sibling.markerWidth - origin.indent
            // Already as deep as it can go: one more step would turn the
            // item into a block of code.
            guard step > 0 else {
                return Edit(range: NSRange(location: selection.location, length: 0), replacement: "",
                            caret: selection.location, undoName: nil, selectionLength: selection.length)
            }
        } else {
            step = usesTabs ? 1 : 2
        }

        let whole = NSRange(location: first.location, length: lines[lines.count - 1].upperBound - first.location)
        var replacement = ""
        var start = selection.location
        var end = selection.upperBound
        for (index, line) in lines.enumerated() {
            if index > 0 { replacement += "\n" }
            let depth = indentation(units, line: line)
            let head = line.location + depth.quote
            replacement += slice(units, NSRange(location: line.location, length: depth.quote))
            if outdent {
                let removed = min(step, depth.count)
                replacement += slice(units, NSRange(location: head + removed, length: line.upperBound - head - removed))
                start -= max(0, min(selection.location, head + removed) - head)
                end -= max(0, min(selection.upperBound, head + removed) - head)
            } else {
                // A blank line stays blank.
                let added = line.length > depth.quote + depth.count
                    ? String(repeating: usesTabs ? "\t" : " ", count: step) : ""
                replacement += added + slice(units, NSRange(location: head, length: line.upperBound - head))
                if selection.location >= head { start += added.count }
                if selection.upperBound >= head { end += added.count }
            }
        }
        return Edit(range: whole, replacement: replacement, caret: start,
                    undoName: outdent ? "Outdent" : "Indent",
                    selectionLength: max(0, end - start))
    }

    private struct Item {
        var quote: Int
        var indent: Int
        /// The bullet or the number, and its space. The checkbox isn't part
        /// of it: what follows an item aligns after the bullet.
        var markerWidth: Int
        var usesTab: Bool
    }

    private static func itemStart(_ units: [UInt16], line: NSRange) -> Item? {
        let depth = indentation(units, line: line)
        let rest = NSRange(location: line.location + depth.quote, length: line.length - depth.quote)
        guard let prefix = listPrefix(units, line: rest) else { return nil }
        var width = 0
        while prefix.location + depth.count + width < prefix.upperBound,
              units[prefix.location + depth.count + width] != 32 { width += 1 }
        return Item(quote: depth.quote, indent: depth.width, markerWidth: width + 1,
                    usesTab: depth.count > 0 && units[rest.location] == 9)
    }

    /// The blanks at the start of a line, after its `>` if it has any.
    private static func indentation(_ units: [UInt16], line: NSRange) -> (quote: Int, count: Int, width: Int) {
        let quote = quotePrefix(units, line: line)
        var count = 0
        var width = 0
        while quote + count < line.length, isSpace(units[line.location + quote + count]) {
            width += units[line.location + quote + count] == 9 ? 4 : 1
            count += 1
        }
        return (quote, count, width)
    }

    /// The items above this line in the same list, nearest first.
    private static func itemsAbove(_ units: [UInt16], line: NSRange, quote: Int) -> [Item] {
        var result: [Item] = []
        var cursor = line.location
        var blanks = 0
        while cursor > 0 {
            let previous = lineRange(units, containing: cursor - 1)
            cursor = previous.location
            let depth = indentation(units, line: previous)
            guard previous.length > depth.quote + depth.count else {
                blanks += 1
                continue
            }
            if let item = itemStart(units, line: previous) {
                result.append(item)
                if item.indent == 0 { break }
            } else if depth.width == 0, blanks > 0 {
                // Text at the margin, past a blank line: the list starts
                // below it.
                break
            }
            blanks = 0
        }
        return result
    }

    // MARK: - Insert a link

    /// Places `[text](url)` around the selection.
    ///
    /// The URL comes from the pasteboard when it holds one: that's the real
    /// gesture, an address gets copied from a browser, the app is switched
    /// back to, and the word gets selected. Otherwise the parentheses are
    /// left empty and the caret lands inside them, right where there's
    /// nothing left to do but paste.
    ///
    /// Without a selection, the caret goes **between the brackets**: the text
    /// gets written first, the address after.
    static func link(in text: String, selection: NSRange, url: String?) -> Edit {
        let units = Array(text.utf16)
        let label = selection.length > 0 && selection.upperBound <= units.count
            ? slice(units, selection)
            : ""
        let destination = url ?? ""
        // The caret goes where there's still something left to write: the
        // text if it's missing, the address if that's missing, and after the
        // link once it's complete, the only case where the sentence can be
        // picked back up.
        let caret = switch (label.isEmpty, destination.isEmpty) {
        case (true, _):      selection.location + 1
        case (false, true):  selection.location + label.utf16.count + 3
        case (false, false): selection.location + label.utf16.count + destination.utf16.count + 4
        }

        return Edit(range: selection,
                    replacement: "[\(label)](\(destination))",
                    caret: caret,
                    undoName: "Insert Link")
    }

    /// Does the pasteboard contain something that looks like an address?
    ///
    /// Deliberately literal: a scheme, or a `www.`. Guessing more broadly
    /// would paste any sentence copied between a link's parentheses, which is
    /// more painful to undo than to type.
    static func looksLikeURL(_ candidate: String) -> Bool {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return false }
        return trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://")
            || trimmed.hasPrefix("mailto:") || trimmed.hasPrefix("www.")
    }

    // MARK: - Toggle a task

    /// Checks or unchecks a task item's box.
    ///
    /// # Why this is a function and not a line in the view layer
    ///
    /// The checkbox is **drawn**: it exists nowhere in the file, where there
    /// is only `- [ ] `. Clicking it can't therefore "check" anything by
    /// itself: a character in the buffer must be rewritten, at the right
    /// spot, on the undo stack, without moving the caret.
    ///
    /// Only one character changes, never the whole line: `[x]` renders as a
    /// lowercase `x`, but a `[X]` already written unchecks without being
    /// normalized: §5 applies to what the app itself edits too.
    ///
    /// - Parameters:
    ///   - marker: the item's marker, `- [ ] ` as a single unit.
    ///   - caret: the current selection, left as is: checking a task must
    ///     not send the caret elsewhere in the document.
    static func toggleTask(in text: String, marker: NSRange, caret: Int) -> Edit? {
        let units = Array(text.utf16)
        guard marker.location >= 0, marker.upperBound <= units.count, marker.length >= 3 else { return nil }

        let open = UInt16(UnicodeScalar("[").value)
        let close = UInt16(UnicodeScalar("]").value)
        for index in marker.location..<(marker.upperBound - 2)
        where units[index] == open && units[index + 2] == close {
            let isChecked = units[index + 1] == UInt16(UnicodeScalar("x").value)
                || units[index + 1] == UInt16(UnicodeScalar("X").value)
            return Edit(range: NSRange(location: index + 1, length: 1),
                        replacement: isChecked ? " " : "x",
                        caret: caret,
                        undoName: isChecked ? "Uncheck Task" : "Check Task")
        }
        return nil
    }

    // MARK: - Recognition while typing

    /// The constructs recognized when the space following their marker is
    /// typed: `# `, `- `, `> `, `1. `.
    ///
    /// There is actually **nothing to do**: the marker is already in the
    /// text, the parser sees it, and the rendering follows on the next
    /// cycle. This function exists only to say which ones are recognized,
    /// and so the test can verify it instead of assuming it.
    ///
    /// This is a direct benefit of §3.1: when the source text is the source
    /// of truth, "recognition while typing" isn't a feature, it's a
    /// consequence.
    static func recognizesConstruct(onLine line: String) -> Bool {
        let trimmed = line.drop { $0 == " " || $0 == "\t" }
        if trimmed.hasPrefix("> ") { return true }
        if let first = trimmed.first, "-*+".contains(first), trimmed.dropFirst().hasPrefix(" ") { return true }
        if trimmed.hasPrefix("#") {
            let hashes = trimmed.prefix { $0 == "#" }
            return hashes.count <= 6 && trimmed.dropFirst(hashes.count).hasPrefix(" ")
        }
        let digits = trimmed.prefix { $0.isNumber }
        if !digits.isEmpty {
            let rest = trimmed.dropFirst(digits.count)
            if let delimiter = rest.first, delimiter == "." || delimiter == ")" {
                return rest.dropFirst().hasPrefix(" ")
            }
        }
        return false
    }

    // MARK: - Auto-pairing

    /// The pairs inserted while typing.
    ///
    /// The apostrophe `'` is **deliberately absent** from this set. In
    /// French it is a letter within the word, as in *l'app*, *aujourd'hui*,
    /// and no safeguard catches a pair placed there: MarkText gets by with
    /// "not after an alphanumeric character," which still lets *'Bonjour*
    /// through. The cost of leaving it out is nil; the cost of getting it
    /// wrong is a corrected keystroke on every word.
    static let pairs: [Character: Character] = [
        "(": ")", "[": "]", "{": "}", "\"": "\"",
        "*": "*", "_": "_", "`": "`", "~": "~",
    ]

    /// The markdown markers among the pairs: the ones that must never open
    /// in the middle of a word, or `2*3` would drop a phantom asterisk and
    /// `snake_case` would turn italic.
    private static let markdownPairs: Set<Character> = ["*", "_", "`", "~"]

    /// The characters that retyping **steps over** instead of doubling.
    private static let steppedOver: Set<Character> = [")", "]", "}", "\"", "*", "_", "`", "~"]

    /// What can follow the caret without preventing a closing character from
    /// being placed. A pair opened in the middle of a word would almost
    /// always be wrong.
    private static let permissiveNeighbours: Set<Character> = [")", "]", "}", "\"", ",", ";", ":", ".", "!", "?", "…", "»"]

    /// What typing a character should produce, when it isn't simply itself.
    ///
    /// Three gestures in one, in this order:
    ///
    /// 1. **wrap** — with text selected, typing `(` or `*` wraps the
    ///    selection instead of deleting it. The selection is kept on the
    ///    same text, which allows chaining `*` then `*` to go from italic to
    ///    bold;
    /// 2. **step over** — retyping the closing character that's already to
    ///    the right of the caret moves past it instead of writing a second
    ///    one;
    /// 3. **place the closing character**, if and only if it doesn't split a
    ///    word.
    ///
    /// - Parameter insideCode: the caret is inside code, a block or inline
    ///   `code`. Markdown markers have no meaning there; parentheses do.
    /// - Returns: `nil` when the key should insert normally.
    static func autoPair(typing character: Character, in text: String,
                         selection: NSRange, insideCode: Bool) -> Edit? {
        guard character == " " || pairs[character] != nil || steppedOver.contains(character) else { return nil }
        let units = Array(text.utf16)
        guard selection.location >= 0, selection.upperBound <= units.count else { return nil }
        if character == " " {
            return insideCode ? nil : droppingClosing(units, selection: selection)
        }
        let forbidden = insideCode && markdownPairs.contains(character)

        if selection.length > 0 {
            guard let closing = pairs[character], !forbidden else { return nil }
            return Edit(range: selection,
                        replacement: String(character) + slice(units, selection) + String(closing),
                        caret: selection.location + 1,
                        undoName: "Wrap",
                        selectionLength: selection.length)
        }

        let caret = selection.location
        let next = caret < units.count ? symbol(units[caret]) : nil
        let previous = caret > 0 ? symbol(units[caret - 1]) : nil

        // Does a markdown marker open, or does it close?
        //
        // The question isn't settled by the preceding character: in
        // `**bold|**` as in `an *|*`, typing `*` sees the same thing around
        // the caret. What tells them apart is the word **before the run of
        // markers**, `bold` on one side, a space on the other. So the run is
        // walked back before judging.
        let isMarkdown = markdownPairs.contains(character)
        var opens = true
        if isMarkdown {
            var start = caret
            while start > 0, symbol(units[start - 1]) == character { start -= 1 }
            if let before = start > 0 ? symbol(units[start - 1]) : nil, before.isLetter || before.isNumber {
                opens = false
            }
        }

        if let next, next == character, steppedOver.contains(character), !(isMarkdown && opens) {
            return Edit(range: NSRange(location: caret, length: 0), replacement: "",
                        caret: caret + 1, undoName: nil)
        }

        guard let closing = pairs[character], !forbidden, previous != "\\", opens else { return nil }
        if character == "~" {
            // One tilde means "about": `~5 euros`. Only the second makes it
            // strikethrough, and places both closing ones.
            guard previous == "~", next != "~", caret < 2 || symbol(units[caret - 2]) != "~" else { return nil }
            guard next == nil || next!.isWhitespace || permissiveNeighbours.contains(next!) else { return nil }
            return Edit(range: NSRange(location: caret, length: 0), replacement: "~~~",
                        caret: caret + 1, undoName: nil)
        }
        // The closing character just placed counts as a boundary: that's
        // what lets `*` then `*` produce `**|**` instead of running into its
        // own neighbor.
        guard next == nil || next!.isWhitespace || next! == character
                || permissiveNeighbours.contains(next!) else { return nil }

        return Edit(range: NSRange(location: caret, length: 0),
                    replacement: String(character) + String(closing),
                    caret: caret + 1, undoName: nil)
    }

    /// A space right after an opening `*` says it wasn't one: it's a bullet,
    /// `* item`, or a multiplication, `2 * 3`. The closing half that was
    /// placed for it goes away, instead of trailing at the end of the line.
    private static func droppingClosing(_ units: [UInt16], selection: NSRange) -> Edit? {
        let caret = selection.location
        guard selection.length == 0, caret > 0, caret < units.count,
              units[caret - 1] == 42 || units[caret - 1] == 95 else { return nil }
        let mark = units[caret - 1]
        var before = 0
        while caret - before > 0, units[caret - before - 1] == mark { before += 1 }
        var after = 0
        while caret + after < units.count, units[caret + after] == mark { after += 1 }
        guard before == after, caret + after == units.count || !isWordUnit(units[caret + after]) else { return nil }
        return Edit(range: NSRange(location: caret, length: after), replacement: " ",
                    caret: caret + 1, undoName: nil)
    }

    /// A line's third backtick opens a **block**, not a third inline
    /// `code`.
    ///
    /// Without this special case, auto-pairing doubled every keystroke and
    /// markdown's most common gesture didn't work:
    ///
    /// | keystroke | buffer |
    /// |---|---|
    /// | 1 | `` `|` `` |
    /// | 2 | `` ``|`` `` |
    /// | 3 | ` ```|``` ` |
    ///
    /// Three keystrokes, six characters, and no block. Stepping over
    /// couldn't catch it: at the start of a line, a run of markers **always**
    /// opens, which is what lets `*` then `*` produce bold, so the third
    /// backtick doubled just like the first two.
    ///
    /// So the exact shape the first two keystrokes produced is recognized,
    /// four backticks with the caret in the middle, at the start of a line,
    /// and it's replaced with the fence, its blank line, and its closing
    /// fence. The caret stays at the end of the fence, where the language is
    /// written; `⏎` then enters the block (see `enteringFence`). It used to
    /// land inside at once, and the `js` everyone types there became the
    /// first line of the code.
    static func codeFence(typing character: Character, in text: String, selection: NSRange) -> Edit? {
        guard character == "`" || character == "~", selection.length == 0 else { return nil }
        let units = Array(text.utf16)
        let caret = selection.location
        let backtick = character.utf16.first!
        guard caret >= 2, caret + 2 <= units.count,
              units[caret - 1] == backtick, units[caret - 2] == backtick,
              units[caret] == backtick, units[caret + 1] == backtick else { return nil }

        // A fence opens a line. Elsewhere, in the middle of a sentence,
        // three backticks aren't a block, and the pair is left to do its
        // job.
        let line = lineRange(units, containing: caret)
        let indent = caret - 2 - line.location
        guard indent >= 0, indent <= 3,
              (line.location..<(caret - 2)).allSatisfy({ units[$0] == UInt16(UnicodeScalar(" ").value) })
        else { return nil }

        let fence = String(repeating: character, count: 3)
        return Edit(range: NSRange(location: caret - 2, length: 4),
                    replacement: "\(fence)\n\n\(fence)",
                    caret: caret - 2 + 3,
                    undoName: "Code Block")
    }

    // MARK: - The same gestures, after the fact (dead keys)

    /// `autoPair`'s decision, made **after** the character has been written.
    ///
    /// # Why this second door exists
    ///
    /// On a French keyboard, the grave accent and the tilde are **dead
    /// keys**: the character doesn't arrive raw, it concludes a composition.
    /// `insertText(_:replacementRange:)` then receives it with marked text
    /// and a replacement range, and the two guards that protect the
    /// composition, a closing character cannot be slipped in the middle of
    /// an accent in progress, turned it away **silently**.
    ///
    /// Result measured on the author's keyboard: `(`, `*`, `*`, `"` does
    /// produce `(**"**)`, but three grave accents produce three grave
    /// accents. `` `code` `` never closed, neither did `~~strikethrough~~`,
    /// and promotion to a code block never fired once.
    ///
    /// The composition, though, must be committed by the view before
    /// anything else is touched. So it's left to write, and caught
    /// afterward: the character is already at `caret - 1`, and the three
    /// gestures are replayed on that state.
    ///
    /// - Parameter caret: the position **after** the character that was just
    ///   written.
    static func autoPairAfterTyping(_ character: Character, in text: String,
                                    caret: Int, insideCode: Bool) -> Edit? {
        guard let closing = pairs[character], caret > 0 else { return nil }
        guard !(insideCode && markdownPairs.contains(character)) else { return nil }
        let units = Array(text.utf16)
        guard caret <= units.count, symbol(units[caret - 1]) == character else { return nil }

        // The neighborhood from **before** the keystroke: what followed the
        // caret is now at `caret`, what preceded it is at `caret - 2`.
        let next = caret < units.count ? symbol(units[caret]) : nil
        let previous = caret >= 2 ? symbol(units[caret - 2]) : nil

        let isMarkdown = markdownPairs.contains(character)
        var opens = true
        if isMarkdown {
            var start = caret - 1
            while start > 0, symbol(units[start - 1]) == character { start -= 1 }
            if let before = start > 0 ? symbol(units[start - 1]) : nil, before.isLetter || before.isNumber {
                opens = false
            }
        }

        // Step over: the character that was just written duplicates the
        // closing character that was already there. Ours is removed and we
        // move past it.
        if let next, next == character, steppedOver.contains(character), !(isMarkdown && opens) {
            return Edit(range: NSRange(location: caret - 1, length: 1),
                        replacement: "", caret: caret, undoName: nil)
        }

        guard previous != "\\", opens else { return nil }
        guard next == nil || next!.isWhitespace || next! == character
                || permissiveNeighbours.contains(next!) else { return nil }
        if character == "~" {
            guard previous == "~", next != "~", caret < 3 || symbol(units[caret - 3]) != "~" else { return nil }
            return Edit(range: NSRange(location: caret, length: 0), replacement: "~~", caret: caret, undoName: nil)
        }
        // Place the closing character behind the caret, which doesn't move.
        return Edit(range: NSRange(location: caret, length: 0),
                    replacement: String(closing), caret: caret, undoName: nil)
    }

    /// `codeFence`, after the fact: see `autoPairAfterTyping`.
    ///
    /// The recognized shape is the one the first two keystrokes left behind,
    /// **plus** the third backtick already written: five backticks, the
    /// caret after the third.
    static func codeFenceAfterTyping(_ character: Character, in text: String, caret: Int) -> Edit? {
        guard character == "`" || character == "~", caret >= 3 else { return nil }
        let units = Array(text.utf16)
        let backtick = character.utf16.first!
        guard caret + 2 <= units.count,
              (caret - 3..<caret).allSatisfy({ units[$0] == backtick }),
              units[caret] == backtick, units[caret + 1] == backtick else { return nil }

        let line = lineRange(units, containing: caret)
        let indent = caret - 3 - line.location
        guard indent >= 0, indent <= 3,
              (line.location..<(caret - 3)).allSatisfy({ units[$0] == UInt16(UnicodeScalar(" ").value) })
        else { return nil }

        let fence = String(repeating: character, count: 3)
        return Edit(range: NSRange(location: caret - 3, length: 5),
                    replacement: "\(fence)\n\n\(fence)",
                    caret: caret,
                    undoName: "Code Block")
    }

    /// `⌫` between the two halves of a pair deletes both of them.
    ///
    /// Without this, backing out of a parenthesis that wasn't wanted leaves
    /// its twin orphaned, and that's the most common complaint made about
    /// editors that pair without knowing how to undo it.
    static func deletingPair(in text: String, selection: NSRange) -> Edit? {
        guard selection.length == 0, selection.location > 0 else { return nil }
        let units = Array(text.utf16)
        guard selection.location < units.count,
              let opener = symbol(units[selection.location - 1]),
              let closing = pairs[opener],
              symbol(units[selection.location]) == closing else { return nil }
        return Edit(range: NSRange(location: selection.location - 1, length: 2), replacement: "",
                    caret: selection.location - 1, undoName: nil)
    }

    /// The character of a UTF-16 code unit, when it is one entirely on its
    /// own. Half of a surrogate pair can never be one of our delimiters, all
    /// ASCII: returning `nil` is enough.
    private static func symbol(_ unit: UInt16) -> Character? {
        guard let scalar = UnicodeScalar(unit) else { return nil }
        return Character(scalar)
    }

    // MARK: - Wrapping via a shortcut

    /// `⌘B`, `⌘I` and friends: wraps the selection, or **removes** the
    /// formatting if it's already there (§2.5).
    ///
    /// A selection made by hand rarely stops where the format can: it takes
    /// the space after the word, the bullet of the line, or three paragraphs
    /// at once. `**word **` and a bold that crosses a blank line are not
    /// bold — two stray asterisks end up in the file instead. So the markers
    /// go around the words, line by line.
    static func wrap(_ text: String, selection: NSRange, with marker: String) -> Edit {
        let units = Array(text.utf16)
        guard selection.length > 0 else { return wrapCaret(units, at: selection.location, with: marker) }

        var pieces: [NSRange] = []
        var cursor = selection.location
        while cursor < selection.upperBound {
            let line = lineRange(units, containing: cursor)
            let content = line.location + blockPrefix(units, line: line)
            var start = max(cursor, content)
            var end = min(selection.upperBound, line.upperBound)
            while start < end, isSpace(units[start]) { start += 1 }
            while end > start, isSpace(units[end - 1]) { end -= 1 }
            if end > start { pieces.append(NSRange(location: start, length: end - start)) }
            cursor = line.upperBound + 1
        }
        guard let first = pieces.first, let last = pieces.last else {
            return Edit(range: NSRange(location: selection.location, length: 0), replacement: "",
                        caret: selection.location, undoName: nil, selectionLength: selection.length)
        }
        if pieces.count == 1 { return wrapPiece(units, first, with: marker) }

        // Several lines: they're all formatted, unless they already all are.
        let edits = pieces.map { wrapPiece(units, $0, with: marker) }
        let removing = edits.allSatisfy { $0.undoName == "Remove Formatting" }
        let start = min(edits[0].range.location, first.location)
        var replacement = ""
        var position = start
        for (piece, edit) in zip(pieces, edits) {
            let isFormatted = edit.undoName == "Remove Formatting"
            guard removing || !isFormatted else { continue }
            replacement += slice(units, NSRange(location: position, length: edit.range.location - position))
            replacement += edit.replacement
            position = max(edit.range.upperBound, piece.location)
        }
        let end = max(position, last.upperBound)
        replacement += slice(units, NSRange(location: position, length: end - position))
        return Edit(range: NSRange(location: start, length: end - start), replacement: replacement,
                    caret: start, undoName: removing ? "Remove Formatting" : "Format",
                    selectionLength: replacement.utf16.count)
    }

    /// `⌘B` with nothing selected.
    private static func wrapCaret(_ units: [UInt16], at caret: Int, with marker: String) -> Edit {
        let length = marker.utf16.count
        let mark = marker.utf16.first
        var following = 0
        while caret + following < units.count, units[caret + following] == mark { following += 1 }

        // At the end of what's formatted, the shortcut leaves it: `⌘B`, a
        // word, `⌘B` again is how bold is typed everywhere else.
        if following == length || (following == 3 && length < 3 && mark != 96),
           caret > 0, !isSpace(units[caret - 1]), units[caret - 1] != 10, units[caret - 1] != mark {
            return Edit(range: NSRange(location: caret, length: 0), replacement: "",
                        caret: caret + length, undoName: nil)
        }

        // Inside a word, it's the word that is meant: the four asterisks
        // used to be dropped in the middle of it.
        var start = caret
        while start > 0, isWordUnit(units[start - 1]) { start -= 1 }
        var end = caret
        while end < units.count, isWordUnit(units[end]) { end += 1 }
        guard start < caret, caret < end else {
            return wrapPiece(units, NSRange(location: caret, length: 0), with: marker)
        }
        var edit = wrapPiece(units, NSRange(location: start, length: end - start), with: marker)
        edit.caret += caret - start
        edit.selectionLength = 0
        return edit
    }

    /// Wraps or unwraps a range known to hold nothing but words.
    private static func wrapPiece(_ units: [UInt16], _ selection: NSRange, with marker: String) -> Edit {
        let length = marker.utf16.count

        // The markers are part of the selection: `⌘A` takes them too.
        if selection.length > length * 2 {
            let inner = NSRange(location: selection.location + length, length: selection.length - length * 2)
            if slice(units, NSRange(location: selection.location, length: length)) == marker,
               slice(units, NSRange(location: inner.upperBound, length: length)) == marker,
               encloses(units, inner, marker: marker, length: length),
               !slice(units, inner).contains(marker) {
                return Edit(range: selection, replacement: slice(units, inner), caret: selection.location,
                            undoName: "Remove Formatting", selectionLength: inner.length)
            }
        }

        // Already wrapped: it gets removed, rather than stacking a second
        // level.
        //
        // # What the comparison alone missed
        //
        // It looked at the `length` characters on each side and stopped
        // there. Around `**word**`, `⌘I` therefore read a `*` on the left
        // and a `*` on the right, the inner halves of the bold, concluded
        // "already italic," and **removed the bold**: `⌘B` then `⌘I` gave
        // `*word*` instead of `***word***`. The Format menu's most common
        // gesture was destroying what the previous gesture had just placed.
        //
        // What decides, then, is the **length of the run** of asterisks, not
        // its first characters: two asterisks are bold, three are both at
        // once, and a run of any other length isn't ours.
        let before = NSRange(location: selection.location - length, length: length)
        let after = NSRange(location: selection.upperBound, length: length)
        if before.location >= 0, after.upperBound <= units.count,
           slice(units, before) == marker, slice(units, after) == marker,
           encloses(units, selection, marker: marker, length: length) {
            let whole = NSRange(location: before.location, length: length * 2 + selection.length)
            return Edit(range: whole,
                        replacement: slice(units, selection),
                        caret: before.location,
                        undoName: "Remove Formatting",
                        selectionLength: selection.length)
        }

        let inner = slice(units, selection)
        return Edit(range: selection,
                    replacement: marker + inner + marker,
                    // On a plain caret, the caret is placed **between** the
                    // markers: the request was for bold to write in bold,
                    // not to drop two asterisks and go looking for where to
                    // type.
                    //
                    // With a selection, it is **kept on the same text**, as
                    // typing a `*` over a selection already does (see
                    // `autoPair`). Without this, `⌘B` then `⌘I` would be
                    // impossible: the first key would undo the selection the
                    // second one needed, and the two paths to the same
                    // gesture wouldn't behave the same way.
                    caret: selection.location + length,
                    undoName: "Format",
                    selectionLength: selection.length)
    }

    /// Is the run of markers surrounding the selection really **the one
    /// being removed**, rather than a longer one it's merely a fragment of?
    ///
    /// Two lengths qualify for removal:
    ///
    /// - `length` exactly: `*word*` for `⌘I`, `**word**` for `⌘B`;
    /// - three, for the asterisk family: `***word***` carries bold **and**
    ///   italic, and each of the two shortcuts must be able to remove its
    ///   own share without taking the other with it.
    ///
    /// Any other length means the selection is bordered by a different
    /// format: it then gets stacked, which is the gesture that was asked
    /// for.
    private static func encloses(_ units: [UInt16], _ selection: NSRange,
                                 marker: String, length: Int) -> Bool {
        guard let symbol = marker.utf16.first else { return false }
        var leading = 0
        while selection.location - leading - 1 >= 0,
              units[selection.location - leading - 1] == symbol { leading += 1 }
        var trailing = 0
        while selection.upperBound + trailing < units.count,
              units[selection.upperBound + trailing] == symbol { trailing += 1 }

        guard leading == trailing else { return false }
        let combinable = marker.allSatisfy { $0 == "*" || $0 == "_" }
        return leading == length || (combinable && leading == 3 && length < 3)
    }

    /// Changes a heading's level, or removes it when `level` is 0.
    ///
    /// The `#` go **after** a bullet or a `>`: before them, the line stops
    /// being an item and shows its dash as text.
    static func setHeadingLevel(_ level: Int, in text: String, selection: NSRange) -> Edit {
        let units = Array(text.utf16)
        let line = lineRange(units, containing: selection.location)
        let quote = quotePrefix(units, line: line)
        let rest = NSRange(location: line.location + quote, length: line.length - quote)
        let start = listPrefix(units, line: rest)?.upperBound ?? rest.location
        let content = NSRange(location: start, length: line.upperBound - start)
        let existing = headingPrefix(units, line: content)
        var replacement = level == 0 ? "" : String(repeating: "#", count: level) + " "
        let delta = replacement.utf16.count - existing
        var range = NSRange(location: start, length: existing)

        // A heading underlined with `===`: the underline goes with the old
        // level, or it would stay there as a line of text.
        if existing == 0, content.length > 0, line.upperBound < units.count {
            let below = lineRange(units, containing: line.upperBound + 1)
            let marks = slice(units, below).trimmingCharacters(in: .whitespaces)
            if marks.count > 1, Set(marks) == ["="] || Set(marks) == ["-"] {
                replacement += slice(units, content)
                range = NSRange(location: start, length: below.upperBound - start)
            }
        }
        return Edit(range: range,
                    replacement: replacement,
                    caret: max(start, selection.location + delta),
                    undoName: level == 0 ? "Body" : "Heading \(level)")
    }

    // MARK: - Joining lines

    /// `⌫` at the start of a quoted line joins it to the one above.
    ///
    /// Removing the format, as for bold, took the `>` off **every** line of
    /// the quote. That is still what happens on its first line, where there
    /// is nothing to join.
    static func joiningQuote(in text: String, selection: NSRange) -> Edit? {
        let units = Array(text.utf16)
        guard selection.length == 0, selection.location <= units.count else { return nil }
        let line = lineRange(units, containing: selection.location)
        let quote = quotePrefix(units, line: line)
        guard quote > 0, selection.location == line.location + quote, line.location > 0 else { return nil }
        let above = lineRange(units, containing: line.location - 1)
        guard quotePrefix(units, line: above) > 0 else { return nil }
        return Edit(range: NSRange(location: above.upperBound, length: selection.location - above.upperBound),
                    replacement: "", caret: above.upperBound, undoName: nil)
    }

    // MARK: - Line parsing

    /// The range of the line containing `location`, terminator excluded.
    static func lineRange(_ units: [UInt16], containing location: Int) -> NSRange {
        let newline = UInt16(UnicodeScalar("\n").value)
        var start = min(location, units.count)
        while start > 0, units[start - 1] != newline { start -= 1 }
        var end = start
        while end < units.count, units[end] != newline { end += 1 }
        return NSRange(location: start, length: end - start)
    }

    /// The list item marker at the start of a line, indentation and
    /// checkbox included.
    static func listPrefix(_ units: [UInt16], line: NSRange) -> NSRange? {
        let space = UInt16(UnicodeScalar(" ").value)
        let tab = UInt16(UnicodeScalar("\t").value)
        let bullets: Set<UInt16> = [UInt16(UnicodeScalar("-").value),
                                    UInt16(UnicodeScalar("*").value),
                                    UInt16(UnicodeScalar("+").value)]
        var offset = 0
        while offset < line.length, units[line.location + offset] == space || units[line.location + offset] == tab {
            offset += 1
        }
        guard offset < line.length else { return nil }

        let first = units[line.location + offset]
        if bullets.contains(first) {
            offset += 1
        } else if isDigit(first) {
            while offset < line.length, isDigit(units[line.location + offset]) { offset += 1 }
            guard offset < line.length else { return nil }
            let delimiter = units[line.location + offset]
            guard delimiter == UInt16(UnicodeScalar(".").value)
                    || delimiter == UInt16(UnicodeScalar(")").value) else { return nil }
            offset += 1
        } else {
            return nil
        }

        // The space after the marker is part of it. Without it, `-text`,
        // which isn't a list, would be mistaken for an item.
        guard offset < line.length, units[line.location + offset] == space else { return nil }
        offset += 1

        // The checkbox is inseparable from the bullet: `- [x] ` as one unit.
        if offset + 2 < line.length,
           units[line.location + offset] == UInt16(UnicodeScalar("[").value),
           units[line.location + offset + 2] == UInt16(UnicodeScalar("]").value) {
            offset += 3
            if offset < line.length, units[line.location + offset] == space { offset += 1 }
        }
        return NSRange(location: line.location, length: offset)
    }

    private static func headingPrefix(_ units: [UInt16], line: NSRange) -> Int {
        let hash = UInt16(UnicodeScalar("#").value)
        let space = UInt16(UnicodeScalar(" ").value)
        var offset = 0
        while offset < line.length, units[line.location + offset] == hash, offset < 6 { offset += 1 }
        guard offset > 0 else { return 0 }
        if offset < line.length, units[line.location + offset] == space { offset += 1 }
        return offset
    }

    private static func leadingSpaces(_ units: [UInt16], line: NSRange) -> Int {
        let space = UInt16(UnicodeScalar(" ").value)
        var count = 0
        while count < line.length, units[line.location + count] == space { count += 1 }
        return count
    }

    /// Does the line above carry text?
    ///
    /// True only if there is one **and** it isn't already blank: that's
    /// exactly the case where exiting a list must insert a blank line to cut
    /// off the lazy continuation.
    private static func needsBlankLineAbove(_ units: [UInt16], line: NSRange) -> Bool {
        guard line.location > 0 else { return false }
        let previous = lineRange(units, containing: line.location - 1)
        // A quote's blank line is a `>` alone.
        return (quotePrefix(units, line: previous)..<previous.length).contains {
            !isSpace(units[previous.location + $0])
        }
    }

    /// The `> ` at the start of a line, however many there are.
    static func quotePrefix(_ units: [UInt16], line: NSRange) -> Int {
        var length = 0
        while true {
            var offset = length
            while offset < line.length, offset - length < 3, units[line.location + offset] == 32 { offset += 1 }
            guard offset < line.length, units[line.location + offset] == 62 else { return length }
            offset += 1
            if offset < line.length, units[line.location + offset] == 32 { offset += 1 }
            length = offset
        }
    }

    /// The same, one level less.
    private static func outerQuote(_ units: [UInt16], line: NSRange, prefix: Int) -> Int {
        var end = prefix
        while end > 0, units[line.location + end - 1] != 62 { end -= 1 }
        return end > 0 ? quotePrefix(units, line: NSRange(location: line.location, length: end - 1)) : 0
    }

    /// Everything before the words of a line: `>`, bullet, checkbox, `#`.
    private static func blockPrefix(_ units: [UInt16], line: NSRange) -> Int {
        var length = quotePrefix(units, line: line)
        if let item = listPrefix(units, line: NSRange(location: line.location + length, length: line.length - length)) {
            length += item.length
        }
        let rest = NSRange(location: line.location + length, length: line.length - length)
        let heading = headingPrefix(units, line: rest)
        // `#tag` isn't a heading.
        if heading > 0, units[rest.location + heading - 1] == 32 { length += heading }
        return length
    }

    private static func isSpace(_ unit: UInt16) -> Bool { unit == 32 || unit == 9 }

    private static func isWordUnit(_ unit: UInt16) -> Bool {
        // Half of a pair is half of an emoji or of a rare ideogram.
        guard let scalar = UnicodeScalar(unit) else { return false }
        return CharacterSet.alphanumerics.contains(scalar)
    }

    private static func isDigit(_ unit: UInt16) -> Bool { unit >= 48 && unit <= 57 }

    private static func slice(_ units: [UInt16], _ range: NSRange) -> String {
        guard range.location >= 0, range.upperBound <= units.count, range.length >= 0 else { return "" }
        return String(decoding: units[range.location..<range.upperBound], as: UTF16.self)
    }
}
