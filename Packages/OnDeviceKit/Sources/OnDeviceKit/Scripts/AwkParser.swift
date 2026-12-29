import Foundation

/// Legge un programma di `awk`.
struct AwkParser {
    private enum Token: Equatable { case number(Double), text(String), regex(String), name(String), call(String), word(String), symbol(String), newline, end }

    private static let words: Set<String> = ["BEGIN", "END", "function", "func", "if", "else", "while", "for", "do", "break", "continue", "next", "nextfile", "exit", "return", "delete", "in", "getline", "print", "printf"]
    private static let builtins: Set<String> = ["length", "substr", "index", "split", "sub", "gsub", "match", "sprintf", "sin", "cos", "atan2", "exp", "log", "sqrt", "int", "rand", "srand", "tolower", "toupper", "system", "close", "fflush"]

    private var tokens: [Token] = []
    private var position = 0
    /// Dentro `print …`, `>` indica un file; dentro `for (x in y)`, `in` non è un confronto.
    private var stopsAtGreater = false, stopsAtIn = false
    private var functions = Set<String>()

    private static func failure(_ detail: String) -> ShellUnsupported { ShellUnsupported(detail: "awk: \(detail)") }

    static func unescape(_ text: String) -> String {
        var out = "", rest = Array(text)[...]
        while let c = rest.popFirst() {
            guard c == "\\", let next = rest.popFirst() else { out.append(c); continue }
            if let known: Character = ["n": "\n", "t": "\t", "r": "\r", "\\": "\\", "\"": "\"", "/": "/", "a": "\u{7}", "b": "\u{8}", "f": "\u{C}", "v": "\u{B}"][next] { out.append(known) } else if "01234567".contains(next) {
                var digits = String(next)
                while digits.count < 3, let c = rest.first, "01234567".contains(c) { digits.append(c); rest.removeFirst() }
                out.unicodeScalars.append(Unicode.Scalar(UInt8(truncatingIfNeeded: Int(digits, radix: 8)!)))
            } else { out += "\\\(next)" }
        }
        return out
    }

    // MARK: Parole

    init(_ source: String) throws {
        let all = Array(source)
        var index = 0
        func isRegexPlace() -> Bool {
            switch tokens.last {
            case .number, .text, .regex, .name, .call: false
            case .symbol(let symbol): ![")", "]", "$", "++", "--"].contains(symbol)
            case .word(let word): word != "getline"
            default: true
            }
        }
        while index < all.count {
            let c = all[index]
            if c == " " || c == "\t" || c == "\r" { index += 1; continue }
            if c == "\\", index + 1 < all.count, all[index + 1] == "\n" { index += 2; continue }
            if c == "#" { while index < all.count, all[index] != "\n" { index += 1 }; continue }
            if c == "\n" { tokens.append(.newline); index += 1; continue }
            if c == "\"" {
                var text = ""
                index += 1
                while index < all.count, all[index] != "\"" {
                    if all[index] == "\\", index + 1 < all.count { if all[index + 1] != "\n" { text += "\\\(all[index + 1])" }; index += 2 } else { text.append(all[index]); index += 1 }
                }
                guard index < all.count else { throw Self.failure("un testo non chiuso") }
                index += 1
                tokens.append(.text(Self.unescape(text)))
                continue
            }
            if c == "/", isRegexPlace() {
                var text = "", isInside = false
                index += 1
                while index < all.count, all[index] != "/" || isInside {
                    guard all[index] != "\n" else { throw Self.failure("un'espressione regolare non chiusa") }
                    if all[index] == "\\", index + 1 < all.count { text += all[index + 1] == "/" ? "/" : "\\\(all[index + 1])"; index += 2; continue }
                    if all[index] == "[" { isInside = true } else if all[index] == "]" { isInside = false }
                    text.append(all[index])
                    index += 1
                }
                index += 1
                tokens.append(.regex(text))
                continue
            }
            if c.isNumber && c.isASCII || c == "." && index + 1 < all.count && all[index + 1].isNumber {
                let rest = String(all[index ..< min(all.count, index + 60)])
                guard let match = rest.prefixMatch(of: #/(?:[0-9]+\.?[0-9]*|\.[0-9]+)(?:[eE][-+]?[0-9]+)?/#), let number = Double(match.0) else { throw Self.failure("un numero") }
                tokens.append(.number(number))
                index += match.0.count
                continue
            }
            if c.isLetter || c == "_" {
                var name = ""
                while index < all.count, all[index].isLetter || all[index].isNumber || all[index] == "_" { name.append(all[index]); index += 1 }
                if Self.words.contains(name) { tokens.append(.word(name == "func" ? "function" : name)) } else if index < all.count, all[index] == "(", !Self.builtins.contains(name) { tokens.append(.call(name)) } else if Self.builtins.contains(name) { tokens.append(.call(name)) } else { tokens.append(.name(name)) }
                continue
            }
            let three = String(all[index ..< min(all.count, index + 3)]), two = String(three.prefix(2))
            if three == "**=" { tokens.append(.symbol("^=")); index += 3; continue }
            if ["&&", "||", "==", "!=", "<=", ">=", "++", "--", "+=", "-=", "*=", "/=", "%=", "^=", "!~", ">>", "**"].contains(two) { tokens.append(.symbol(two == "**" ? "^" : two)); index += 2; continue }
            guard "{}()[];,+-*/%^!<>|?:~$=".contains(c) else { throw Self.failure("il carattere \(c)") }
            tokens.append(.symbol(String(c)))
            index += 1
        }
        tokens.append(.end)
    }

    private var token: Token { tokens[position] }
    private mutating func take(_ symbol: String) -> Bool { guard token == .symbol(symbol) else { return false }; position += 1; return true }
    private mutating func take(word: String) -> Bool { guard token == .word(word) else { return false }; position += 1; return true }
    private mutating func expect(_ symbol: String) throws { guard take(symbol) else { throw Self.failure("manca \(symbol)") } }
    private mutating func skipLines() { while token == .newline { position += 1 } }
    private mutating func skipEnds() { while token == .newline || token == .symbol(";") { position += 1 } }

    // MARK: Regole

    mutating func program() throws -> AwkInterpreter.Program {
        var program = AwkInterpreter.Program()
        for (index, token) in tokens.enumerated() where token == .word("function") { if case .call(let name) = tokens[index + 1] { functions.insert(name) } else if case .name(let name) = tokens[index + 1] { functions.insert(name) } }
        skipEnds()
        while token != .end {
            if take(word: "function") {
                let name: String
                switch token { case .call(let text), .name(let text): name = text; default: throw Self.failure("una funzione") }
                position += 1
                try expect("(")
                var parameters: [String] = []
                while !take(")") { skipLines(); guard case .name(let parameter) = token else { throw Self.failure("una funzione") }; position += 1; parameters.append(parameter); _ = take(","); skipLines() }
                skipLines()
                program.functions[name] = (parameters, try block())
            } else {
                let pattern: AwkInterpreter.Pattern
                if take(word: "BEGIN") { pattern = .begin } else if take(word: "END") { pattern = .end } else if token == .symbol("{") { pattern = .always } else {
                    let first = try expression()
                    if take(",") { skipLines(); pattern = .range(first, try expression()) } else { pattern = .test(first) }
                }
                program.rules.append((pattern, token == .symbol("{") ? try block() : nil))
            }
            skipEnds()
        }
        return program
    }

    private mutating func block() throws -> AwkInterpreter.Statement {
        try expect("{")
        var all: [AwkInterpreter.Statement] = []
        skipEnds()
        while !take("}") { guard token != .end else { throw Self.failure("manca }") }; all.append(try statement()); skipEnds() }
        return .block(all)
    }

    private mutating func finish() throws {
        if token == .symbol(";") || token == .newline { position += 1; return }
        guard token == .symbol("}") || token == .end else { throw Self.failure("la sintassi") }
    }

    private mutating func body() throws -> AwkInterpreter.Statement { skipLines(); if take(";") { return .block([]) }; return try statement() }

    private mutating func simple() throws -> AwkInterpreter.Statement {
        if take(word: "delete") {
            guard case .name(let name) = token else { throw Self.failure("delete") }
            position += 1
            return .delete(name, take("[") ? try list(until: "]") : nil)
        }
        for word in ["print", "printf"] where take(word: word) {
            stopsAtGreater = true
            defer { stopsAtGreater = false }
            var values: [AwkInterpreter.Expression] = []
            let start = position
            if token == .symbol("(") {
                // `print (a, b)` è un elenco, `print (a)(b)` no.
                position += 1
                stopsAtGreater = false
                values = try list(until: ")")
                stopsAtGreater = true
                switch token { case .newline, .end, .symbol(";"), .symbol("}"), .symbol(">"), .symbol(">>"), .symbol("|"): break; default: position = start; values = [] }
            }
            if values.isEmpty {
                switch token {
                case .newline, .end, .symbol(";"), .symbol("}"), .symbol(">"), .symbol(">>"), .symbol("|"): break
                default: repeat { skipLines(); values.append(try expression()) } while take(",")
                }
            }
            var target: (String, AwkInterpreter.Expression)?
            for symbol in [">", ">>"] where take(symbol) { target = (symbol, try joined()) }
            guard token != .symbol("|") else { throw Self.failure("un comando dopo |") }
            return word == "print" ? .print(values, to: target) : .printf(values, to: target)
        }
        return .expression(try expression())
    }

    private mutating func statement() throws -> AwkInterpreter.Statement {
        if token == .symbol("{") { return try block() }
        if take(word: "if") {
            try expect("(")
            let test = try expression()
            try expect(")")
            let yes = try body(), mark = position
            skipEnds()
            guard take(word: "else") else { position = mark; return .test(test, yes, nil) }
            return .test(test, yes, try body())
        }
        if take(word: "while") { try expect("("); let test = try expression(); try expect(")"); return .loop(test, try body()) }
        if take(word: "do") {
            let inner = try body()
            skipEnds()
            guard take(word: "while") else { throw Self.failure("do") }
            try expect("(")
            let test = try expression()
            try expect(")")
            try finish()
            return .until(inner, test)
        }
        if take(word: "for") {
            try expect("(")
            if case .name(let name) = token, tokens[position + 1] == .word("in"), case .name(let list) = tokens[position + 2], tokens[position + 3] == .symbol(")") { position += 4; return .each(name, in: list, try body()) }
            let start = take(";") ? nil : try simple()
            if start != nil { try expect(";") }
            skipLines()
            let test = token == .symbol(";") ? nil : try expression()
            try expect(";")
            skipLines()
            let step = token == .symbol(")") ? nil : try simple()
            try expect(")")
            return .count(start, test, step, try body())
        }
        let result: AwkInterpreter.Statement
        var isOver: Bool { [.newline, .end, .symbol(";"), .symbol("}")].contains(token) }
        if take(word: "next") { result = .next } else if take(word: "nextfile") { result = .nextFile } else if take(word: "break") { result = .breaks } else if take(word: "continue") { result = .continues } else if take(word: "exit") { result = .exit(isOver ? nil : try expression()) } else if take(word: "return") { result = .returns(isOver ? nil : try expression()) } else { result = try simple() }
        try finish()
        return result
    }

    // MARK: Espressioni

    private mutating func list(until symbol: String) throws -> [AwkInterpreter.Expression] {
        var all: [AwkInterpreter.Expression] = []
        skipLines()
        while !take(symbol) { all.append(try inside()); skipLines(); if !take(",") { try expect(symbol); break }; skipLines() }
        return all
    }

    /// Tra parentesi `>` torna a essere un confronto.
    private mutating func inside() throws -> AwkInterpreter.Expression {
        let old = stopsAtGreater
        stopsAtGreater = false
        defer { stopsAtGreater = old }
        return try expression()
    }

    private static func isTarget(_ expression: AwkInterpreter.Expression) -> Bool { switch expression { case .variable, .field, .element: true; default: false } }

    private mutating func expression() throws -> AwkInterpreter.Expression {
        let left = try choice()
        for symbol in ["=", "+=", "-=", "*=", "/=", "%=", "^="] where token == .symbol(symbol) {
            let operation = String(symbol.dropLast())
            position += 1
            skipLines()
            if Self.isTarget(left) { return .assign(left, operation, try expression()) }
            // `a && b = c` assegna solo l'ultimo termine.
            switch left {
            case .and(let a, let b) where Self.isTarget(b): return .and(a, .assign(b, operation, try expression()))
            case .or(let a, let b) where Self.isTarget(b): return .or(a, .assign(b, operation, try expression()))
            case .unary("!", let b) where Self.isTarget(b): return .unary("!", .assign(b, operation, try expression()))
            default: throw Self.failure("un'assegnazione")
            }
        }
        return left
    }

    private mutating func choice() throws -> AwkInterpreter.Expression {
        let test = try or()
        guard take("?") else { return test }
        skipLines()
        let yes = try expression()
        skipLines()
        try expect(":")
        skipLines()
        return .choice(test, yes, try expression())
    }
    private mutating func or() throws -> AwkInterpreter.Expression { var left = try and(); while take("||") { skipLines(); left = .or(left, try and()) }; return left }
    private mutating func and() throws -> AwkInterpreter.Expression { var left = try membership(); while take("&&") { skipLines(); left = .and(left, try membership()) }; return left }
    private mutating func membership() throws -> AwkInterpreter.Expression {
        var left = try match()
        while take(word: "in") { guard case .name(let name) = token else { throw Self.failure("in") }; position += 1; left = .contains([left], name) }
        return left
    }
    private mutating func match() throws -> AwkInterpreter.Expression {
        var left = try comparison()
        while true {
            if take("~") { left = .match(left, try comparison(), isNegated: false) } else if take("!~") { left = .match(left, try comparison(), isNegated: true) } else { return left }
        }
    }
    private mutating func comparison() throws -> AwkInterpreter.Expression {
        let left = try joined()
        for symbol in ["<", "<=", "==", "!=", ">", ">="] where token == .symbol(symbol) && !(symbol == ">" && stopsAtGreater) { position += 1; return .binary(symbol, left, try joined()) }
        guard token != .symbol("|") || stopsAtGreater else { throw Self.failure("un comando con |") }
        return left
    }

    private mutating func joined() throws -> AwkInterpreter.Expression {
        var left = try sum()
        while true {
            switch token {
            case .number, .text, .regex, .name, .call, .symbol("$"), .symbol("!"), .symbol("("), .symbol("-"), .symbol("+"), .symbol("++"), .symbol("--"): left = .joined(left, try sum())
            default: return left
            }
        }
    }
    private mutating func sum() throws -> AwkInterpreter.Expression {
        var left = try product()
        while true { if take("+") { left = .binary("+", left, try product()) } else if take("-") { left = .binary("-", left, try product()) } else { return left } }
    }
    private mutating func product() throws -> AwkInterpreter.Expression {
        var left = try unary()
        while true {
            if take("*") { left = .binary("*", left, try unary()) } else if take("/") { left = .binary("/", left, try unary()) } else if take("%") { left = .binary("%", left, try unary()) } else { return left }
        }
    }
    private mutating func unary() throws -> AwkInterpreter.Expression {
        for symbol in ["!", "-", "+"] where take(symbol) { return .unary(symbol, try unary()) }
        return try power()
    }
    private mutating func power() throws -> AwkInterpreter.Expression {
        let base = try changed()
        guard take("^") else { return base }
        if take("-") { return .binary("^", base, .unary("-", try power())) }
        return .binary("^", base, try power())
    }
    private mutating func changed() throws -> AwkInterpreter.Expression {
        for (symbol, by) in [("++", 1.0), ("--", -1.0)] where take(symbol) { let target = try primary(); guard Self.isTarget(target) else { throw Self.failure(symbol) }; return .change(target, by: by, isPrefix: true) }
        let value = try primary()
        if Self.isTarget(value) { for (symbol, by) in [("++", 1.0), ("--", -1.0)] where take(symbol) { return .change(value, by: by, isPrefix: false) } }
        return value
    }

    private mutating func primary() throws -> AwkInterpreter.Expression {
        let now = token
        position += 1
        switch now {
        case .number(let number): return .number(number)
        case .text(let text): return .text(text)
        case .regex(let source): return .regex(source)
        case .symbol("$"):
            if take("++") { return .field(.change(try primary(), by: 1, isPrefix: true)) }
            if take("--") { return .field(.change(try primary(), by: -1, isPrefix: true)) }
            if take("-") { return .field(.unary("-", try primary())) }
            return .field(try primary())
        case .symbol("("):
            let all = try list(until: ")")
            if all.count == 1 { return .group(all[0]) }
            guard take(word: "in"), case .name(let name) = token else { throw Self.failure("un elenco") }
            position += 1
            return .contains(all, name)
        case .symbol("-"): return .unary("-", try power())
        case .symbol("+"): return .unary("+", try power())
        case .symbol("!"): return .unary("!", try unary())
        case .word("getline"):
            var target: AwkInterpreter.Expression?
            switch token { case .name, .symbol("$"): target = try primary(); default: break }
            return .getline(into: target, from: take("<") ? try primary() : nil)
        case .call(let name):
            if Self.builtins.contains(name) {
                guard take("(") else { guard name == "length" else { throw Self.failure(name) }; return .call(name, []) }
                return .call(name, try list(until: ")"))
            }
            guard functions.contains(name) else { throw Self.failure("la funzione \(name)") }
            try expect("(")
            return .function(name, try list(until: ")"))
        case .name(let name): return take("[") ? .element(name, try list(until: "]")) : .variable(name)
        default: throw Self.failure("la sintassi")
        }
    }
}
