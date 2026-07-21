import Foundation

/// Composer autocomplete: detects an in-progress @mention/#channel token at the
/// cursor and splices the accepted completion back in. Pure string logic so the
/// plain-executable tests can cover it.
public enum Composing {
    public struct Token: Equatable, Sendable {
        public enum Kind: Equatable, Sendable { case mention, channel }
        public var kind: Kind
        /// Text typed after the trigger, lowercased for filtering. May be empty.
        public var query: String
        /// Character offset of the @/# trigger.
        public var start: Int
        public init(kind: Kind, query: String, start: Int) {
            self.kind = kind; self.query = query; self.start = start
        }
    }

    /// Token whose last character sits just before `cursor` (character offset;
    /// nil = end of text). Mirrors the parser's boundary rule: the trigger must
    /// open at start-of-text or after a non-word character.
    public static func activeToken(in text: String, cursor: Int? = nil) -> Token? {
        let chars = Array(text)
        let end = min(cursor ?? chars.count, chars.count)
        guard end > 0 else { return nil }
        func isTokenChar(_ c: Character) -> Bool {
            c.isLetter || c.isNumber || c == "_" || c == "-"
        }
        var i = end - 1
        var run = 0
        while i >= 0, run < 64, isTokenChar(chars[i]) { i -= 1; run += 1 }
        guard i >= 0, chars[i] == "@" || chars[i] == "#" else { return nil }
        if i > 0 {
            let prev = chars[i - 1]
            if prev.isLetter || prev.isNumber || prev == "_" { return nil }
        }
        return Token(kind: chars[i] == "@" ? .mention : .channel,
                     query: String(chars[(i + 1)..<end]).lowercased(),
                     start: i)
    }

    /// Replace the active token with `value` (plus a trailing space so the
    /// construct closes at a boundary). Returns the new text and cursor offset.
    public static func accept(_ token: Token, with value: String, in text: String,
                              cursor: Int? = nil) -> (text: String, cursor: Int) {
        let chars = Array(text)
        let end = min(cursor ?? chars.count, chars.count)
        guard token.start >= 0, token.start < end else { return (text, end) }
        let inserted = (token.kind == .mention ? "@" : "#") + value + " "
        let out = String(chars[0..<token.start]) + inserted + String(chars[end...])
        return (out, token.start + inserted.count)
    }
}
