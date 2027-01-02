import Foundation

/// `INFOPLIST_PREPROCESS`: le direttive del C (`#if`, `#ifdef`, `#define`) in un Info.plist, con le definizioni di
/// `INFOPLIST_PREPROCESSOR_DEFINITIONS` e di `INFOPLIST_PREFIX_HEADER`.
struct PlistPreprocessor {
    private var macros: [String: String] = [:]

    init(definitions: [String]) {
        for item in definitions {
            let item = item.hasPrefix("-D") ? String(item.dropFirst(2)) : item, parts = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            if let name = parts.first, !name.isEmpty { macros[name] = parts.count > 1 ? parts[1] : "1" }
        }
    }

    /// - include: il testo di un file incluso, se fa parte del progetto.
    mutating func process(_ text: String, include: (String) -> String? = { _ in nil }, depth: Int = 0) throws -> String {
        var out: [String] = [], branches: [(runs: Bool, done: Bool)] = []
        for line in text.replacingOccurrences(of: "\\\n", with: " ").split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init) {
            let runs = branches.allSatisfy(\.runs), trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("#") else { if runs { out.append(replace(line)) }; continue }
            let body = trimmed.dropFirst().drop { $0 == " " || $0 == "\t" }, word = String(body.prefix { $0.isLetter })
            let rest = String(body.dropFirst(word.count)).replacingOccurrences(of: #"/\*.*?\*/|//.*$"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces)
            switch word {
            case "if", "ifdef", "ifndef":
                let holds = try !runs ? false : word == "if" ? evaluate(rest) : (macros[rest] != nil) == (word == "ifdef")
                branches.append((holds, holds))
            case "elif":
                guard let last = branches.popLast() else { throw Self.unbalanced }
                let isOpen = !last.done && branches.allSatisfy(\.runs), holds = try isOpen ? evaluate(rest) : false
                branches.append((holds, last.done || holds))
            case "else":
                guard let last = branches.popLast() else { throw Self.unbalanced }
                branches.append((!last.done, true))
            case "endif": guard branches.popLast() != nil else { throw Self.unbalanced }
            case "define" where runs:
                let name = String(rest.prefix { $0.isLetter || $0.isNumber || $0 == "_" })
                macros[name] = rest.dropFirst(name.count).trimmingCharacters(in: .whitespaces)
            case "undef" where runs: macros[rest] = nil
            case "include" where runs && depth < 8:
                if let inner = include(rest.trimmingCharacters(in: CharacterSet(charactersIn: "\"<>"))) { out.append(try process(inner, include: include, depth: depth + 1)) }
            case "error" where runs: throw OnDeviceError("Info.plist: \(rest)")
            default: break
            }
        }
        guard branches.isEmpty else { throw Self.unbalanced }
        return out.joined(separator: "\n")
    }

    private static let unbalanced = OnDeviceError("Nell'Info.plist una direttiva #if non è chiusa bene.")

    /// Sostituisce i nomi definiti, interi, nel testo.
    private func replace(_ line: String, depth: Int = 0) -> String {
        guard depth < 8, macros.keys.contains(where: line.contains) else { return line }
        var out = "", rest = Substring(line), changed = false
        while let first = rest.first {
            let word = rest.prefix { $0.isLetter || $0.isNumber || $0 == "_" }
            if word.isEmpty { out.append(first); rest = rest.dropFirst(); continue }
            if let value = macros[String(word)], value != word { out += value; changed = true } else { out += word }
            rest = rest.dropFirst(word.count)
        }
        return changed ? replace(out, depth: depth + 1) : out
    }

    // MARK: Espressioni

    private func evaluate(_ text: String) throws -> Bool {
        var tokens: [String] = [], rest = Substring(text)
        while let c = rest.first {
            let word = rest.prefix { $0.isLetter || $0.isNumber || $0 == "_" }
            if c.isWhitespace { rest = rest.dropFirst() } else if !word.isEmpty { tokens.append(String(word)); rest = rest.dropFirst(word.count) } else {
                let length = ["&&", "||", "==", "!=", "<=", ">="].contains(String(rest.prefix(2))) ? 2 : 1
                tokens.append(String(rest.prefix(length))); rest = rest.dropFirst(length)
            }
        }
        var at = 0
        func take(_ options: String...) -> String? { if at < tokens.count, options.contains(tokens[at]) { at += 1; return tokens[at - 1] }; return nil }
        func number(_ word: String, _ depth: Int = 0) -> Int {
            let digits = word.trimmingCharacters(in: CharacterSet(charactersIn: "uUlL"))
            if let value = digits.hasPrefix("0x") ? Int(digits.dropFirst(2), radix: 16) : Int(digits) { return value }
            return depth < 8 ? macros[word].map { number($0, depth + 1) } ?? 0 : 0
        }
        func primary() throws -> Int {
            guard at < tokens.count else { throw OnDeviceError("Nell'Info.plist la condizione \"\(text)\" non è completa.") }
            let token = tokens[at]; at += 1
            if token == "!" { return try primary() == 0 ? 1 : 0 }
            if token == "-" { return try -primary() }
            if token == "(" { let value = try or(); _ = take(")"); return value }
            guard token == "defined" else { return number(token) }
            let isOpen = take("(") != nil
            guard at < tokens.count else { return 0 }
            let name = tokens[at]; at += 1
            if isOpen { _ = take(")") }
            return macros[name] == nil ? 0 : 1
        }
        func sum() throws -> Int { var value = try primary(); while let op = take("+", "-") { let next = try primary(); value = op == "+" ? value &+ next : value &- next }; return value }
        func compare() throws -> Int {
            var left = try sum()
            while let op = take("==", "!=", "<", ">", "<=", ">=") {
                let right = try sum()
                let holds = switch op { case "==": left == right; case "!=": left != right; case "<": left < right; case ">": left > right; case "<=": left <= right; default: left >= right }
                left = holds ? 1 : 0
            }
            return left
        }
        func and() throws -> Int { var value = try compare(); while take("&&") != nil { let next = try compare(); value = value != 0 && next != 0 ? 1 : 0 }; return value }
        func or() throws -> Int { var value = try and(); while take("||") != nil { let next = try and(); value = value != 0 || next != 0 ? 1 : 0 }; return value }
        return try or() != 0
    }
}
