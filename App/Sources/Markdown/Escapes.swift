// Fovea — a native WYSIWYG markdown editor. Copyright (C) 2026 Elior Pommier.
// Licensed under the GNU GPL v3 or later. See LICENSE.
import Foundation

/// Finds the backslashes that are syntax: `\*`, `\_`, `\|`, and the one that
/// ends a line on a hard break.
///
/// The parser applies them and says nothing about it: the character comes out
/// literal and the backslash is gone from the tree. On screen it was still
/// there, `2\_3` instead of `2_3` — and the app writes such backslashes itself
/// when it converts pasted text.
enum Escapes {

    /// - Parameter claimed: code, HTML, addresses. A backslash there is just
    ///   a backslash.
    static func scan(utf16: [UInt16], skipping claimed: [NSRange]) -> [SyntaxSpan] {
        let backslash = UInt16(UnicodeScalar("\\").value)
        var spans: [SyntaxSpan] = []
        var index = 0
        while index < utf16.count {
            guard utf16[index] == backslash, index + 1 < utf16.count else {
                index += 1
                continue
            }
            let next = utf16[index + 1]
            guard isPunctuation(next) || next == 10 else {
                index += 1
                continue
            }
            let marker = NSRange(location: index, length: 1)
            guard !claimed.contains(where: { NSIntersectionRange($0, marker).length > 0 }) else {
                index += 1
                continue
            }
            // At the end of a line there is nothing to make literal: the
            // construct is the backslash alone.
            let length = next == 10 ? 0 : 1
            spans.append(SyntaxSpan(kind: .escape,
                                    range: NSRange(location: index, length: 1 + length),
                                    markers: [marker],
                                    content: NSRange(location: index + 1, length: length)))
            index += 2
        }
        return spans
    }

    /// ASCII punctuation, the only thing CommonMark lets a backslash escape.
    private static func isPunctuation(_ unit: UInt16) -> Bool {
        (33...47).contains(unit) || (58...64).contains(unit)
            || (91...96).contains(unit) || (123...126).contains(unit)
    }
}

/// Finds the `[ref]: https://…` lines, which the parser consumes silently.
enum LinkDefinitions {

    static func scan(utf16: [UInt16], skipping claimed: [NSRange]) -> [SyntaxSpan] {
        var spans: [SyntaxSpan] = []
        var start = 0
        // A definition can't interrupt a paragraph: it follows a blank line,
        // another definition, or nothing at all.
        var canStart = true
        while start < utf16.count {
            var end = start
            while end < utf16.count, utf16[end] != 10 { end += 1 }
            let line = NSRange(location: start, length: end - start)
            if canStart, isDefinition(utf16, line),
               !claimed.contains(where: { NSIntersectionRange($0, line).length > 0 }) {
                spans.append(SyntaxSpan(kind: .linkDefinition, range: line, markers: [], content: line))
            } else {
                canStart = utf16[start..<end].allSatisfy { $0 == 32 || $0 == 9 }
            }
            start = end + 1
        }
        return spans
    }

    /// Does every `]:` of the document belong to one of these definitions?
    /// Code, HTML and footnotes aside, where it means something else.
    static func areAllKnown(in text: NSString, spans: [SyntaxSpan], definitions: [String]) -> Bool {
        let labels = definitions.map { $0.prefix { $0 != "]" }.lowercased() }
        guard Set(labels).count == labels.count else { return false }
        let known = spans.compactMap { span -> NSRange? in
            switch span.kind {
            case .linkDefinition, .codeBlock, .inlineCode, .htmlBlock, .frontMatter, .footnoteDefinition: span.range
            default: nil
            }
        }
        // Text glued under a definition can be its title, or undo it.
        for span in spans where span.kind == .linkDefinition && span.range.upperBound + 1 < text.length {
            let next = text.character(at: span.range.upperBound + 1)
            guard next == 10 || next == 91 else { return false }
        }
        var searched = NSRange(location: 0, length: text.length)
        while true {
            let found = text.range(of: "]:", options: .literal, range: searched)
            guard found.location != NSNotFound else { return true }
            guard known.contains(where: { NSLocationInRange(found.location, $0) }) else { return false }
            searched = NSRange(location: found.upperBound, length: text.length - found.upperBound)
        }
    }

    /// `[label]:` and something after it, behind at most three spaces.
    /// `[^label]:` is a footnote.
    private static func isDefinition(_ utf16: [UInt16], _ line: NSRange) -> Bool {
        var index = line.location
        let end = NSMaxRange(line)
        while index < end, index - line.location < 3, utf16[index] == 32 { index += 1 }
        guard index + 3 < end, utf16[index] == 91, utf16[index + 1] != 94, utf16[index + 1] != 93 else { return false }
        while index < end, utf16[index] != 93 { index += 1 }
        guard index + 1 < end, utf16[index + 1] == 58 else { return false }
        return utf16[(index + 2)..<end].contains { $0 != 32 && $0 != 9 }
    }
}
