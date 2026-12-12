import Foundation

/// Splits a code block into the parts a reply paints in colour: keywords,
/// strings, comments and numbers. A plain single-pass scanner — enough for the
/// short snippets a model writes, never a parser. The segments cover the whole
/// code, in order, so nothing is lost or moved.
public enum CodeHighlight {

    public enum Kind: Equatable, Sendable { case plain, keyword, string, comment, number }

    public struct Segment: Equatable, Sendable {
        public let range: Range<String.Index>
        public let kind: Kind
    }

    public static func segments(_ code: String, language: String?) -> [Segment] {
        let lang = Language(language)
        var out: [Segment] = []
        var i = code.startIndex
        var plainStart: String.Index?

        func flushPlain(to end: String.Index) {
            if let s = plainStart, s < end { out.append(Segment(range: s..<end, kind: .plain)) }
            plainStart = nil
        }
        func emit(_ kind: Kind, _ r: Range<String.Index>) {
            flushPlain(to: r.lowerBound); out.append(Segment(range: r, kind: kind))
        }
        func lineEnd(from j: String.Index) -> String.Index {
            code[j...].firstIndex(where: \.isNewline) ?? code.endIndex
        }

        while i < code.endIndex {
            let ch = code[i]
            let rest = code[i...]
            // Comments.
            if let marker = lang.lineComments.first(where: { rest.hasPrefix($0) }), !marker.isEmpty {
                let end = lineEnd(from: i); emit(.comment, i..<end); i = end; continue
            }
            if lang.blockComments, rest.hasPrefix("/*") {
                let close = code.range(of: "*/", range: code.index(i, offsetBy: 2)..<code.endIndex)
                let end = close?.upperBound ?? code.endIndex
                emit(.comment, i..<end); i = end; continue
            }
            // Strings: triple quotes first, then single-line quotes with escapes.
            if lang.tripleQuotes, rest.hasPrefix("\"\"\"") || rest.hasPrefix("'''") {
                let q = String(rest.prefix(3))
                let close = code.range(of: q, range: code.index(i, offsetBy: 3)..<code.endIndex)
                let end = close?.upperBound ?? code.endIndex
                emit(.string, i..<end); i = end; continue
            }
            if lang.quotes.contains(ch) {
                var j = code.index(after: i)
                while j < code.endIndex, code[j] != ch, !code[j].isNewline {
                    if code[j] == "\\" { j = code.index(after: j); if j == code.endIndex { break } }
                    j = code.index(after: j)
                }
                let end = j < code.endIndex && code[j] == ch ? code.index(after: j) : j
                emit(.string, i..<end); i = end; continue
            }
            // Numbers, not the digits inside a name.
            if ch.isNumber, !(i > code.startIndex && isIdent(code[code.index(before: i)])) {
                var j = i
                while j < code.endIndex, code[j].isNumber || code[j] == "." || code[j] == "_"
                        || code[j].isHexDigit && rest.hasPrefix("0x") || code[j] == "x" && j == code.index(after: i) {
                    j = code.index(after: j)
                }
                if j < code.endIndex, isIdent(code[j]) { // 3px, 2nd: part of a word
                    if plainStart == nil { plainStart = i }
                    i = j; continue
                }
                emit(.number, i..<j); i = j; continue
            }
            // Words: a keyword, or plain.
            if isIdentStart(ch) {
                var j = i
                while j < code.endIndex, isIdent(code[j]) { j = code.index(after: j) }
                let word = String(code[i..<j])
                if lang.keywords.contains(word) { emit(.keyword, i..<j) }
                else if plainStart == nil { plainStart = i }
                i = j; continue
            }
            if plainStart == nil { plainStart = i }
            i = code.index(after: i)
        }
        flushPlain(to: code.endIndex)
        return out
    }

    private static func isIdentStart(_ c: Character) -> Bool { c.isLetter || c == "_" || c == "$" || c == "@" }
    private static func isIdent(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" || c == "$" }

    private struct Language {
        var keywords: Set<String> = []
        var lineComments: [String] = []
        var blockComments = false
        var quotes: Set<Character> = ["\"", "'"]
        var tripleQuotes = false

        init(_ name: String?) {
            switch (name ?? "").lowercased().trimmingCharacters(in: .whitespaces) {
            case "python", "py":
                keywords = ["and", "as", "assert", "async", "await", "break", "class", "continue", "def", "del",
                            "elif", "else", "except", "False", "finally", "for", "from", "global", "if", "import",
                            "in", "is", "lambda", "None", "nonlocal", "not", "or", "pass", "raise", "return",
                            "True", "try", "while", "with", "yield", "match", "case", "self"]
                lineComments = ["#"]; tripleQuotes = true
            case "javascript", "js", "jsx", "typescript", "ts", "tsx", "node":
                keywords = ["async", "await", "break", "case", "catch", "class", "const", "continue", "default",
                            "delete", "do", "else", "export", "extends", "false", "finally", "for", "from",
                            "function", "if", "import", "in", "instanceof", "interface", "let", "new", "null",
                            "of", "return", "static", "super", "switch", "this", "throw", "true", "try", "type",
                            "typeof", "undefined", "var", "void", "while", "yield"]
                lineComments = ["//"]; blockComments = true; quotes = ["\"", "'", "`"]
            case "swift":
                keywords = ["actor", "as", "async", "await", "break", "case", "catch", "class", "continue",
                            "default", "defer", "do", "else", "enum", "extension", "false", "for", "func",
                            "guard", "if", "import", "in", "init", "is", "let", "nil", "private", "protocol",
                            "public", "return", "self", "Self", "some", "static", "struct", "switch", "throw",
                            "throws", "true", "try", "var", "where", "while", "@MainActor"]
                lineComments = ["//"]; blockComments = true; quotes = ["\""]
            case "json", "jsonc":
                keywords = ["true", "false", "null"]; quotes = ["\""]
            case "bash", "sh", "zsh", "shell", "console":
                keywords = ["if", "then", "else", "elif", "fi", "for", "in", "do", "done", "while", "case", "esac",
                            "function", "return", "export", "local", "echo", "sudo", "cd"]
                lineComments = ["#"]
            case "go", "golang", "rust", "rs", "java", "kotlin", "kt", "c", "cpp", "c++", "csharp", "cs":
                keywords = ["break", "case", "class", "const", "continue", "default", "else", "enum", "false",
                            "fn", "for", "func", "if", "impl", "import", "let", "match", "mut", "new", "null",
                            "package", "private", "public", "return", "static", "struct", "switch", "true",
                            "try", "type", "use", "val", "var", "void", "while"]
                lineComments = ["//"]; blockComments = true
            case "sql":
                keywords = ["select", "from", "where", "and", "or", "insert", "into", "values", "update", "set",
                            "delete", "join", "left", "right", "on", "group", "by", "order", "limit", "as",
                            "SELECT", "FROM", "WHERE", "AND", "OR", "INSERT", "INTO", "VALUES", "UPDATE", "SET",
                            "DELETE", "JOIN", "LEFT", "RIGHT", "ON", "GROUP", "BY", "ORDER", "LIMIT", "AS"]
                lineComments = ["--"]; blockComments = true
            default:
                break   // strings and numbers only
            }
        }
    }
}
