// SPDX-License-Identifier: Apache-2.0
// Derivato da AgentKit 0.4.1 (Blackpaw Studio). Modificato: posizioni, interpolazioni e direttive, vedi NOTICE.

import Foundation

struct ManifestToken: Equatable {
    enum Kind: Equatable {
        case identifier(String)
        case string([Piece])
        case number(String)
        case punct(String)
        /// `#if`, `#elseif`, `#else`, `#endif`, `#error` con il resto della riga.
        case directive(String, rest: String)
    }

    enum Piece: Equatable {
        case text(String)
        /// Il contenuto di `\( … )`.
        case code([ManifestToken])
    }

    let kind: Kind
    let line: Int
    /// Prima del token c'è un a capo, o almeno uno spazio.
    let afterNewline: Bool
    let afterSpace: Bool
}

/// Divide un Package.swift nei suoi elementi. I commenti spariscono.
struct ManifestLexer {
    private let chars: [Character]
    private var i = 0
    private var line: Int
    private let depth: Int

    private init(_ chars: [Character], line: Int, depth: Int) { self.chars = chars; self.line = line; self.depth = depth }

    static func tokens(_ source: String) throws -> [ManifestToken] { try tokens(Array(source), line: 1, depth: 0) }

    private static func tokens(_ chars: [Character], line: Int, depth: Int) throws -> [ManifestToken] {
        guard depth < 16 else { throw PackageManifestError.unreadable("riga \(line): stringhe troppo annidate") }
        var lexer = ManifestLexer(chars, line: line, depth: depth), out: [ManifestToken] = []
        while let token = try lexer.next() { out.append(token) }
        return out
    }

    private func fail(_ detail: String) -> PackageManifestError { .unreadable("riga \(line): \(detail)") }
    private func peek(_ offset: Int = 0) -> Character? { i + offset < chars.count ? chars[i + offset] : nil }
    private func has(_ text: String) -> Bool {
        var at = i
        for c in text {
            guard at < chars.count, chars[at] == c else { return false }
            at += 1
        }
        return true
    }
    private mutating func advance(_ count: Int = 1) {
        for _ in 0..<count where i < chars.count {
            if chars[i].isNewline { line += 1 }
            i += 1
        }
    }

    private static let operators = ["...", "..<", "===", "!==", "||", "&&", "==", "!=", ">=", "<=", "+=", "-=", "*=", "??", "->", "~="]

    private mutating func next() throws -> ManifestToken? {
        let start = i, startLine = line
        try skipTrivia()
        guard let c = peek() else { return nil }
        let here = line, newline = line > startLine || start == 0, space = i > start || start == 0
        func token(_ kind: ManifestToken.Kind) -> ManifestToken { ManifestToken(kind: kind, line: here, afterNewline: newline, afterSpace: space) }

        if c == "#" {
            var hashes = 0
            while peek(hashes) == "#" { hashes += 1 }
            if peek(hashes) == "\"" {
                advance(hashes)
                return token(.string(try string(hashes: hashes)))
            }
            // `#/espressione/#`: nessun valore da manifest dipende da qui, quindi basta saltarla.
            if peek(hashes) == "/" {
                let end = "/" + String(repeating: "#", count: hashes)
                advance(hashes + 1)
                while !has(end) { guard peek() != nil else { throw fail("espressione regolare non chiusa") }; advance() }
                advance(end.count)
                return token(.identifier("#regex"))
            }
            advance()
            let name = word()
            guard ["if", "elseif", "else", "endif", "error", "warning", "sourceLocation"].contains(name) else { return token(.identifier("#" + name)) }
            var rest = ""
            while let ch = peek(), !ch.isNewline, !has("//"), !has("/*") { rest.append(ch); advance() }
            return token(.directive(name, rest: rest.trimmingCharacters(in: .whitespaces)))
        }
        if c == "\"" { return token(.string(try string(hashes: 0))) }
        if c == "`" {
            advance()
            let name = word()
            guard peek() == "`" else { throw fail("nome non chiuso") }
            advance()
            return token(.identifier(name))
        }
        if c.isLetter || c == "_" || c == "$" { return token(.identifier(word())) }
        if c.isNumber {
            var text = ""
            while let ch = peek(), ch.isNumber || ch == "_" || ch.isLetter || (ch == "." && peek(1)?.isNumber == true) {
                if ch != "_" { text.append(ch) }
                advance()
            }
            return token(.number(text))
        }
        for op in Self.operators where has(op) {
            advance(op.count)
            return token(.punct(op))
        }
        advance()
        return token(.punct(String(c)))
    }

    private mutating func word() -> String {
        var name = ""
        while let ch = peek(), ch.isLetter || ch.isNumber || ch == "_" || ch == "$" { name.append(ch); advance() }
        return name
    }

    private mutating func skipTrivia() throws {
        while let c = peek() {
            if c.isWhitespace { advance() }
            else if has("//") { while let ch = peek(), !ch.isNewline { advance() } }
            else if has("/*") {
                var level = 0
                repeat {
                    if has("/*") { level += 1; advance(2) }
                    else if has("*/") { level -= 1; advance(2) }
                    else if peek() == nil { throw fail("commento non chiuso") }
                    else { advance() }
                } while level > 0
            } else { return }
        }
    }

    // MARK: Stringhe

    /// Una stringa a partire dalle virgolette: prima se ne trova la fine, poi si leggono le sequenze speciali.
    private mutating func string(hashes: Int) throws -> [ManifestToken.Piece] {
        let first = line, pad = String(repeating: "#", count: hashes), multiline = has("\"\"\"")
        let raw = try body(closing: (multiline ? "\"\"\"" : "\"") + pad, escape: "\\" + pad, multiline: multiline)
        return try Self.pieces(multiline ? Self.dedent(raw) : raw, escape: Array("\\" + pad), line: first, depth: depth)
    }

    private mutating func body(closing: String, escape: String, multiline: Bool, nesting: Int = 0) throws -> [Character] {
        guard nesting < 16 else { throw fail("stringhe troppo annidate") }
        advance(multiline ? 3 : 1)
        let start = i
        while !has(closing) {
            guard let c = peek(), multiline || !c.isNewline else { throw fail("stringa non chiusa") }
            guard has(escape) else { advance(); continue }
            advance(escape.count)
            guard peek() == "(" else { advance(); continue }
            // Dentro a `\( … )` ci possono essere altre stringhe, con le loro parentesi.
            var level = 0
            repeat {
                switch peek() {
                case nil: throw fail("stringa non chiusa")
                case "(": level += 1; advance()
                case ")": level -= 1; advance()
                case "\"":
                    let inner = has("\"\"\"")
                    _ = try body(closing: inner ? "\"\"\"" : "\"", escape: "\\", multiline: inner, nesting: nesting + 1)
                default: advance()
                }
            } while level > 0
        }
        let end = i
        advance(closing.count)
        return Array(chars[start..<end])
    }

    /// Le stringhe su più righe perdono il primo a capo e il rientro della riga che le chiude.
    private static func dedent(_ raw: [Character]) -> [Character] {
        var lines = raw.split(omittingEmptySubsequences: false) { $0.isNewline }.map(Array.init)
        if lines.first?.allSatisfy(\.isWhitespace) == true { lines.removeFirst() }
        guard let last = lines.last else { return [] }
        let indent = last.prefix { $0 == " " || $0 == "\t" }.count
        if last.allSatisfy(\.isWhitespace) { lines.removeLast() }
        return Array(lines.map { $0.dropFirst(min(indent, $0.prefix { $0 == " " || $0 == "\t" }.count)) }.joined(separator: ["\n"]))
    }

    private static func pieces(_ raw: [Character], escape: [Character], line: Int, depth: Int) throws -> [ManifestToken.Piece] {
        var out: [ManifestToken.Piece] = [], text = ""
        var lexer = ManifestLexer(raw, line: line, depth: depth)
        let mark = String(escape)
        while let c = lexer.peek() {
            guard lexer.has(mark) else { text.append(c); lexer.advance(); continue }
            lexer.advance(escape.count)
            guard let e = lexer.peek() else { break }
            if e == "(" {
                let start = lexer.i + 1, from = lexer.line
                var level = 0
                repeat {
                    switch lexer.peek() {
                    case nil: throw lexer.fail("stringa non chiusa")
                    case "(": level += 1; lexer.advance()
                    case ")": level -= 1; lexer.advance()
                    case "\"":
                        let inner = lexer.has("\"\"\"")
                        _ = try lexer.body(closing: inner ? "\"\"\"" : "\"", escape: "\\", multiline: inner)
                    default: lexer.advance()
                    }
                } while level > 0
                if !text.isEmpty { out.append(.text(text)); text = "" }
                out.append(.code(try tokens(Array(raw[start..<(lexer.i - 1)]), line: from, depth: depth + 1)))
                continue
            }
            lexer.advance()
            switch e {
            case "n": text.append("\n")
            case "t": text.append("\t")
            case "r": text.append("\r")
            case "0": text.append("\0")
            case "u" where lexer.peek() == "{":
                lexer.advance()
                var hex = ""
                while let h = lexer.peek(), h != "}" { hex.append(h); lexer.advance() }
                lexer.advance()
                guard let code = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(code) else { throw lexer.fail("carattere \\u{\(hex)} non valido") }
                text.unicodeScalars.append(scalar)
            // `\` a fine riga: l'a capo non fa parte della stringa.
            case _ where e.isNewline: break
            default: text.append(e)
            }
        }
        if !text.isEmpty || out.isEmpty { out.append(.text(text)) }
        return out
    }
}
