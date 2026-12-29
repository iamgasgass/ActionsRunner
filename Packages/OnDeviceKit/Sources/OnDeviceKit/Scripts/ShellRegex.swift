import Foundation

/// Traduce le espressioni regolari di `sed` e `grep` in quelle di Foundation.
enum ShellRegex {
    static func make(_ pattern: String, extended isExtended: Bool, ignoreCase: Bool = false) throws -> NSRegularExpression {
        let text = isExtended ? try extended(pattern) : try basic(pattern)
        guard let regex = try? NSRegularExpression(pattern: text, options: ignoreCase ? [.caseInsensitive] : []) else { throw ShellUnsupported(detail: "l'espressione regolare \(pattern)") }
        return regex
    }

    /// In awk `\\` e `\n` valgono anche tra parentesi quadre.
    static func awk(_ pattern: String) throws -> NSRegularExpression {
        var out = "", rest = Array(pattern)[...]
        while let c = rest.popFirst() {
            switch c {
            case "\\":
                guard let next = rest.popFirst() else { throw ShellUnsupported(detail: "l'espressione regolare \(pattern)") }
                out += "ntrfv".contains(next) ? "\\\(next)" : NSRegularExpression.escapedPattern(for: String(next))
            case "[":
                var inner = "["
                var isFirst = true
                if rest.first == "^" { inner += "^"; rest.removeFirst() }
                while let c = rest.popFirst() {
                    if c == "]", !isFirst { break }
                    isFirst = false
                    if c == "\\", let next = rest.popFirst() { inner += "\\\(next)" } else if c == "[", rest.first == ":", let end = rest.firstIndex(of: "]") { inner += "[\(String(rest[rest.startIndex ..< end]))]"; rest = rest[(end + 1)...] } else if "[]&".contains(c) { inner += "\\\(c)" } else { inner.append(c) }
                }
                out += inner + "]"
            case "{" where !(rest.first?.isNumber ?? false), "}" where !out.contains("{"): out += "\\\(c)"
            case ".": out += "(?s:.)"
            default: out.append(c)
            }
        }
        guard let regex = try? NSRegularExpression(pattern: out) else { throw ShellUnsupported(detail: "l'espressione regolare \(pattern)") }
        return regex
    }

    static func extended(_ pattern: String) throws -> String {
        var out = "", rest = Array(pattern)[...]
        while let c = rest.popFirst() {
            switch c {
            case "[": out += try bracket(&rest)
            case "\\":
                guard let next = rest.popFirst() else { throw ShellUnsupported(detail: "l'espressione regolare \(pattern)") }
                out += escape(next)
            case "{" where !(rest.first?.isNumber ?? false): out += "\\{"
            default: out.append(c)
            }
        }
        return out
    }

    /// Nelle espressioni semplici gli operatori sono quelli preceduti da `\`.
    static func basic(_ pattern: String) throws -> String {
        var out = "", rest = Array(pattern)[...], isStart = true
        while let c = rest.popFirst() {
            let wasStart = isStart
            isStart = false
            switch c {
            case "[": out += try bracket(&rest)
            case "\\":
                guard let next = rest.popFirst() else { throw ShellUnsupported(detail: "l'espressione regolare \(pattern)") }
                if "(){}|+?".contains(next) { out.append(next); isStart = next == "(" || next == "|" } else { out += escape(next) }
            case "(", ")", "{", "}", "|", "+", "?": out += "\\\(c)"
            case "*" where wasStart: out += "\\*"
            case "^" where !wasStart: out += "\\^"
            case "^": out += "^"; isStart = true
            case "$" where !(rest.isEmpty || rest.starts(with: ["\\", ")"]) || rest.starts(with: ["\\", "|"])): out += "\\$"
            default: out.append(c)
            }
        }
        return out
    }

    private static func escape(_ c: Character) -> String {
        switch c {
        case "<", ">": "\\b"
        case "n", "t", "w", "W", "s", "S", "b", "B", "d", "D": "\\\(c)"
        case _ where c.isNumber: "\\\(c)"
        default: NSRegularExpression.escapedPattern(for: String(c))
        }
    }

    /// Un insieme tra parentesi quadre, dove `\` è un carattere come gli altri.
    private static func bracket(_ rest: inout ArraySlice<Character>) throws -> String {
        var out = "["
        if rest.first == "^" { out += "^"; rest.removeFirst() }
        var isFirst = true
        while let c = rest.popFirst() {
            if c == "]", !isFirst { return out + "]" }
            isFirst = false
            if c == "[", rest.first == ":" {
                guard let end = rest.firstIndex(of: "]"), end > rest.startIndex else { break }
                let name = String(rest[rest.startIndex ..< end])
                rest = rest[(end + 1)...]
                if name == ":<:" || name == ":>:" { guard rest.popFirst() == "]" else { break }; return "\\b" }
                out += "[\(name)]"
            } else if c == "\\", let next = rest.first, next == "n" || next == "t" { out += "\\\(next)"; rest.removeFirst() } else if "[]\\&".contains(c) { out += "\\\(c)" } else { out.append(c) }
        }
        throw ShellUnsupported(detail: "un'espressione regolare con [ non chiusa")
    }
}
