import Foundation

/// txoko-text: the 10-construct message grammar (PROTOCOL.md §3).
/// Conformance is defined by shared/txoko-text-vectors.json — both the server's
/// TypeScript parser and this one must pass every vector.
public enum TxokoText {
    public enum Tag: String, Sendable {
        case text, b, i, s, c, cb, a, m, ch, q, li
    }
    public struct Segment: Equatable, Sendable {
        public var tag: Tag
        public var value: String
        public init(_ tag: Tag, _ value: String) { self.tag = tag; self.value = value }
    }

    public static func parse(_ input: String) -> [Segment] {
        let chars = Array(input)
        var segs: [Segment] = []
        var text = ""
        var i = 0

        func flush() {
            if !text.isEmpty { segs.append(Segment(.text, text)); text = "" }
        }
        func isWordChar(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" }
        // "boundary before": construct may open at start or after a non-word character.
        func boundaryBefore(_ idx: Int) -> Bool { idx == 0 || !isWordChar(chars[idx - 1]) }
        // "boundary after": construct must be followed by end or a non-word character.
        func boundaryAfter(_ idx: Int) -> Bool { idx >= chars.count || !isWordChar(chars[idx]) }
        func atLineStart(_ idx: Int) -> Bool { idx == 0 || chars[idx - 1] == "\n" }

        while i < chars.count {
            let c = chars[i]

            // Escapes
            if c == "\\", i + 1 < chars.count, "*_~`\\@#>-".contains(chars[i + 1]) {
                text.append(chars[i + 1]); i += 2; continue
            }

            // Line markers: "> " quote, "- " bullet — only at line start.
            if c == ">" || c == "-", atLineStart(i), i + 1 < chars.count, chars[i + 1] == " " {
                flush()
                segs.append(Segment(c == ">" ? .q : .li, String(c) + " "))
                i += 2
                continue
            }

            // Code block: ``` at line start, then \n, closed by \n``` at line end.
            if c == "`", atLineStart(i), i + 3 < chars.count,
               chars[i + 1] == "`", chars[i + 2] == "`", chars[i + 3] == "\n" {
                if let close = findCodeBlockClose(chars, from: i + 4) {
                    flush()
                    segs.append(Segment(.cb, String(chars[(i + 4)..<close])))
                    i = close + 4 // skip \n```
                    continue
                }
            }

            // Inline code: closing backtick on the same line, non-empty.
            if c == "`" {
                if let close = findInline(chars, from: i + 1, marker: "`"), close > i + 1 {
                    flush()
                    segs.append(Segment(.c, String(chars[(i + 1)..<close])))
                    i = close + 1
                    continue
                }
            }

            // Bold / italic / strikethrough
            if c == "*" || c == "_" || c == "~" {
                if boundaryBefore(i), i + 1 < chars.count, !chars[i + 1].isWhitespace,
                   let close = findEmphasisClose(chars, from: i + 1, marker: c), close > i + 1,
                   !chars[close - 1].isWhitespace, boundaryAfterEmphasis(chars, close + 1) {
                    flush()
                    segs.append(Segment(c == "*" ? .b : (c == "_" ? .i : .s), String(chars[(i + 1)..<close])))
                    i = close + 1
                    continue
                }
            }

            // Mention: @handle, [a-z0-9_]{2,32}
            if c == "@", boundaryBefore(i) {
                let run = takeRun(chars, from: i + 1, max: 32) { $0.isLowercase && $0.isASCII || ($0.isNumber && $0.isASCII) || $0 == "_" }
                if run >= 2, boundaryAfter(i + 1 + run) {
                    flush()
                    segs.append(Segment(.m, String(chars[(i + 1)..<(i + 1 + run)])))
                    i += 1 + run
                    continue
                }
            }

            // Channel ref: #name, [a-z0-9][a-z0-9-]{0,63}
            if c == "#", boundaryBefore(i), i + 1 < chars.count, isChanStart(chars[i + 1]) {
                var run = 1
                while i + 1 + run < chars.count, run < 64, isChanChar(chars[i + 1 + run]) { run += 1 }
                let after = i + 1 + run
                let afterOK = after >= chars.count || (!isWordChar(chars[after]) && chars[after] != "-")
                if afterOK {
                    flush()
                    segs.append(Segment(.ch, String(chars[(i + 1)..<after])))
                    i = after
                    continue
                }
            }

            // URL
            if c == "h", boundaryBefore(i), matchesURLPrefix(chars, at: i) {
                var j = i
                while j < chars.count, !chars[j].isWhitespace { j += 1 }
                var url = String(chars[i..<j])
                // Strip trailing punctuation; ')' only if the URL has no '('.
                while let last = url.last, ".,;:!?".contains(last) || (last == ")" && !url.contains("(")) {
                    url.removeLast()
                }
                if url.count > "https://".count {
                    flush()
                    segs.append(Segment(.a, url))
                    i += url.count
                    continue
                }
            }

            text.append(c)
            i += 1
        }
        flush()
        return segs
    }

    /// Human-readable plain text: markers stripped, mentions/channels keep
    /// their sigils. Used for notification bodies and previews.
    public static func plainText(_ input: String) -> String {
        var out = ""
        for seg in parse(input) {
            switch seg.tag {
            case .text, .b, .i, .s, .c, .cb, .a: out += seg.value
            case .m: out += "@\(seg.value)"
            case .ch: out += "#\(seg.value)"
            case .q: break
            case .li: out += "• "
            }
        }
        return out
    }

    /// Mentioned handles, in order, deduplicated.
    public static func mentionHandles(_ input: String) -> [String] {
        var seen = Set<String>()
        return parse(input).compactMap { seg in
            guard seg.tag == .m, !seen.contains(seg.value) else { return nil }
            seen.insert(seg.value)
            return seg.value
        }
    }

    // MARK: - helpers

    private static func isChanStart(_ c: Character) -> Bool {
        (c.isLowercase && c.isASCII) || (c.isNumber && c.isASCII)
    }
    private static func isChanChar(_ c: Character) -> Bool {
        isChanStart(c) || c == "-"
    }

    private static func matchesURLPrefix(_ chars: [Character], at i: Int) -> Bool {
        for p in ["https://", "http://"] {
            let pc = Array(p)
            if i + pc.count <= chars.count, Array(chars[i..<(i + pc.count)]) == pc { return true }
        }
        return false
    }

    private static func takeRun(_ chars: [Character], from: Int, max: Int, while pred: (Character) -> Bool) -> Int {
        var n = 0
        while from + n < chars.count, n < max, pred(chars[from + n]) { n += 1 }
        return n
    }

    private static func findInline(_ chars: [Character], from: Int, marker: Character) -> Int? {
        var j = from
        while j < chars.count {
            if chars[j] == "\n" { return nil }
            if chars[j] == marker { return j }
            j += 1
        }
        return nil
    }

    private static func findEmphasisClose(_ chars: [Character], from: Int, marker: Character) -> Int? {
        var j = from
        while j < chars.count {
            if chars[j] == "\n" { return nil }
            if chars[j] == marker { return j }
            j += 1
        }
        return nil
    }

    /// After a closing emphasis marker: end of input or a non-word character.
    private static func boundaryAfterEmphasis(_ chars: [Character], _ idx: Int) -> Bool {
        idx >= chars.count || !(chars[idx].isLetter || chars[idx].isNumber || chars[idx] == "_")
    }

    private static func findCodeBlockClose(_ chars: [Character], from: Int) -> Int? {
        // Find "\n```" where the ``` is followed by \n or end of input.
        // Returns the index of the \n (content ends just before it).
        var j = from
        while j + 3 < chars.count {
            if chars[j] == "\n", chars[j + 1] == "`", chars[j + 2] == "`", chars[j + 3] == "`" {
                let after = j + 4
                if after >= chars.count || chars[after] == "\n" { return j }
            }
            j += 1
        }
        return nil
    }
}
