import Foundation

/// Un costrutto o un comando che il dispositivo non sa eseguire: lo script non va eseguito a metà.
struct ShellUnsupported: Error, Equatable { let detail: String }

/// Un comando della shell, già analizzato.
indirect enum ShellNode {
    case simple(assignments: [ShellAssignment], words: [ShellWord], redirects: [ShellRedirect])
    case pipeline([ShellNode], negated: Bool)
    /// `a && b || c`: il primo comando, poi gli altri con il loro operatore.
    case chain(ShellNode, [(isAnd: Bool, node: ShellNode)])
    case list([ShellNode])
    case branch([(condition: ShellNode, body: ShellNode)], otherwise: ShellNode?)
    case loop(condition: ShellNode, until: Bool, body: ShellNode)
    case each(name: String, words: [ShellWord]?, body: ShellNode)
    case choice(ShellWord, [(patterns: [ShellWord], body: ShellNode)])
    case function(String, ShellNode)
    case subshell(ShellNode)
    case test([ShellWord])
    case arithmetic(ShellWord)
    case redirected(ShellNode, [ShellRedirect])
}

struct ShellAssignment { let name: String; let index: ShellWord?; let appends: Bool; let value: ShellWord; let list: [ShellWord]? }
struct ShellRedirect {
    enum Kind { case read, write, append, duplicate, both, text }
    let kind: Kind
    let descriptor: Int
    let target: ShellWord
}

struct ShellWord {
    indirect enum Part {
        case text(String, quoted: Bool)
        case quoted([Part])
        case parameter(Parameter)
        case command(ShellNode)
        case arithmetic([Part])
    }
    struct Parameter {
        enum Index { case all, joined, at(ShellWord) }
        var name: String
        var index: Index?
        var isLength = false
        var operation = ""
        var argument = ShellWord()
        var second: ShellWord?
    }
    var parts: [Part] = []
    /// Il testo, se non dipende da niente.
    var literal: String? {
        var out = ""
        for part in parts {
            switch part {
            case .text(let text, _): out += text
            case .quoted(let inner): guard let text = ShellWord(parts: inner).literal else { return nil }; out += text
            default: return nil
            }
        }
        return out
    }
    /// Il testo se è scritto senza virgolette, come serve per le parole chiave.
    var bare: String? { parts.count == 1 ? { if case .text(let text, false) = parts[0] { text } else { nil } }() : nil }
}

/// Analizza uno script per sh o bash.
struct ShellParser {
    private enum Token { case word(ShellWord), symbol(String), end }
    private let source: [Unicode.Scalar]
    private var position = 0
    private var ahead: Token?
    /// Testi `<<FINE` ancora da leggere, alla fine della riga.
    private var pending: [(id: Int, end: String, raw: Bool, strips: Bool)] = []
    private var documents: [Int: ShellWord] = [:]
    private var nextDocument = 0
    private var depth = 0

    static func parse(_ text: String) throws -> ShellNode {
        var parser = ShellParser(text)
        let node = try parser.list(until: [])
        guard case .end = try parser.peek() else { throw ShellUnsupported(detail: "un errore di sintassi") }
        return try parser.resolve(node)
    }

    private init(_ text: String) { source = Array(text.replacingOccurrences(of: "\r\n", with: "\n").unicodeScalars) }

    // MARK: Parole

    private var current: Unicode.Scalar? { position < source.count ? source[position] : nil }
    private func peekScalar(_ offset: Int = 1) -> Unicode.Scalar? { position + offset < source.count ? source[position + offset] : nil }
    private func starts(_ text: String) -> Bool { let all = Array(text.unicodeScalars); return position + all.count <= source.count && Array(source[position ..< position + all.count]) == all }
    private static func isName(_ c: Unicode.Scalar, first: Bool = false) -> Bool { c.isASCII && (c == "_" || c.properties.isAlphabetic || (!first && ("0" ... "9").contains(c))) }
    private static let special = Set("@*#?$!-".unicodeScalars)

    private mutating func peek() throws -> Token {
        if let ahead { return ahead }
        let token = try scan()
        ahead = token
        return token
    }
    @discardableResult private mutating func next() throws -> Token { let token = try peek(); ahead = nil; return token }

    private mutating func scan() throws -> Token {
        while let c = current {
            if c == " " || c == "\t" { position += 1 } else if c == "\\", peekScalar() == "\n" { position += 2 } else if c == "#" { while current != nil, current != "\n" { position += 1 } } else { break }
        }
        guard let c = current else {
            guard pending.isEmpty else { throw ShellUnsupported(detail: "un testo << senza fine") }
            return .end
        }
        if c == "\n" { position += 1; try readDocuments(); return .symbol("\n") }
        // Un numero attaccato a un reindirizzamento è un descrittore.
        if ("0" ... "9").contains(c), let after = peekScalar(), after == ">" || after == "<" {
            position += 1
            guard case .symbol(let symbol) = try scan() else { throw ShellUnsupported(detail: "un reindirizzamento") }
            return .symbol(String(c) + symbol)
        }
        for symbol in ["<<<", "<<-", "&>>", ";;", "&&", "||", ">>", "<<", ">&", "<&", "&>", ">|", "((", ";", "|", "&", "(", ")", "<", ">"] where starts(symbol) {
            if symbol == "<", peekScalar() == "(" { throw ShellUnsupported(detail: "<( )") }
            if symbol == ">", peekScalar() == "(" { throw ShellUnsupported(detail: ">( )") }
            position += symbol.unicodeScalars.count
            return .symbol(symbol)
        }
        return .word(try word { " \t\n;|&()<>".unicodeScalars.contains($0) })
    }

    /// Legge fino a un carattere fuori dalle virgolette per cui `stops` è vero, senza consumarlo.
    private mutating func word(inQuotes: Bool = false, _ stops: (Unicode.Scalar) -> Bool) throws -> ShellWord {
        var parts: [ShellWord.Part] = [], text = ""
        func isOpen(_ c: Unicode.Scalar) -> Bool { !stops(c) }
        func flush() { if !text.isEmpty { parts.append(.text(text, quoted: inQuotes)); text = "" } }
        while let c = current, isOpen(c) {
            switch c {
            case "\\":
                guard let after = peekScalar() else { text.unicodeScalars.append(c); position += 1; continue }
                position += 2
                if after == "\n" { continue }
                if inQuotes {
                    if !"$`\"\\".unicodeScalars.contains(after) { text += "\\" }
                    text.unicodeScalars.append(after)
                } else { flush(); parts.append(.text(String(after), quoted: true)) }
            case "'" where !inQuotes:
                flush()
                position += 1
                let start = position
                while current != nil, current != "'" { position += 1 }
                guard current != nil else { throw ShellUnsupported(detail: "virgolette non chiuse") }
                parts.append(.quoted([.text(string(start, position), quoted: true)]))
                position += 1
            case "\"" where !inQuotes:
                flush()
                position += 1
                let inner = try word(inQuotes: true) { $0 == "\"" }
                guard current == "\"" else { throw ShellUnsupported(detail: "virgolette non chiuse") }
                position += 1
                parts.append(.quoted(inner.parts))
            case "`":
                flush()
                position += 1
                var inner = ""
                while let c = current, c != "`" {
                    if c == "\\", let after = peekScalar(), "$`\\".unicodeScalars.contains(after) { inner.unicodeScalars.append(after); position += 2 } else { inner.unicodeScalars.append(c); position += 1 }
                }
                guard current != nil else { throw ShellUnsupported(detail: "virgolette non chiuse") }
                position += 1
                parts.append(.command(try Self.parse(inner)))
            case "$":
                if let part = try dollar(inQuotes: inQuotes) { flush(); parts.append(part) } else { text += "$"; position += 1 }
            default:
                text.unicodeScalars.append(c)
                position += 1
            }
        }
        flush()
        return ShellWord(parts: parts)
    }

    private func string(_ start: Int, _ end: Int) -> String { var out = ""; out.unicodeScalars.append(contentsOf: source[start ..< end]); return out }

    /// Ciò che segue `$`, o nil se è un dollaro qualunque.
    private mutating func dollar(inQuotes: Bool) throws -> ShellWord.Part? {
        guard let after = peekScalar() else { return nil }
        if after == "'", !inQuotes {
            position += 2
            var text = ""
            while let c = current, c != "'" {
                if c == "\\", let next = peekScalar() {
                    guard let value = ["n": "\n", "t": "\t", "r": "\r", "\\": "\\", "'": "'", "\"": "\"", "e": "\u{1B}"][String(next)] else { throw ShellUnsupported(detail: "$'\\\(next)'") }
                    text += value
                    position += 2
                } else { text.unicodeScalars.append(c); position += 1 }
            }
            position += 1
            return .quoted([.text(text, quoted: true)])
        }
        if starts("$((") {
            position += 3
            var level = 0
            let inner = try balanced(level: &level)
            return .arithmetic(inner)
        }
        if after == "(" {
            position += 2
            return .command(try nested())
        }
        if after == "{" { position += 2; return .parameter(try braces(inQuotes: inQuotes)) }
        if Self.isName(after, first: true) {
            position += 1
            let start = position
            while let c = current, Self.isName(c) { position += 1 }
            return .parameter(.init(name: string(start, position)))
        }
        if ("0" ... "9").contains(after) || Self.special.contains(after) { position += 2; return .parameter(.init(name: String(after))) }
        return nil
    }

    /// Il contenuto di `$(…)` fino alla parentesi che lo chiude.
    private mutating func nested() throws -> ShellNode {
        let saved = (ahead, pending)
        (ahead, pending) = (nil, [])
        let node = try list(until: [")"])
        guard case .symbol(")") = try next() else { throw ShellUnsupported(detail: "una parentesi non chiusa") }
        (ahead, pending) = saved
        return try resolve(node)
    }

    /// Un'espressione aritmetica fino a `))`.
    private mutating func balanced(level: inout Int) throws -> [ShellWord.Part] {
        var parts: [ShellWord.Part] = []
        while let c = current {
            if c == ")" {
                if level == 0 { guard peekScalar() == ")" else { throw ShellUnsupported(detail: "un'espressione aritmetica") }; position += 2; return parts }
                level -= 1
            } else if c == "(" { level += 1 }
            if c == "$", let part = try dollar(inQuotes: true) { parts.append(part); continue }
            if c == "\"" { position += 1; continue }
            parts.append(.text(String(c), quoted: true))
            position += 1
        }
        throw ShellUnsupported(detail: "un'espressione aritmetica")
    }

    private mutating func braces(inQuotes: Bool) throws -> ShellWord.Parameter {
        var result = ShellWord.Parameter(name: "")
        if current == "#", let after = peekScalar(), after != "}" { result.isLength = true; position += 1 }
        if current == "!" { throw ShellUnsupported(detail: "${!…}") }
        let start = position
        if let c = current, Self.special.contains(c) { position += 1 } else { while let c = current, Self.isName(c) { position += 1 } }
        result.name = string(start, position)
        guard !result.name.isEmpty else { throw ShellUnsupported(detail: "${…}") }
        if current == "[" {
            position += 1
            if starts("@]") || starts("*]") { result.index = current == "@" ? .all : .joined; position += 2 } else {
                result.index = .at(try word { $0 == "]" })
                guard current == "]" else { throw ShellUnsupported(detail: "un indice") }
                position += 1
            }
        }
        if current == "}" { position += 1; return result }
        guard !result.isLength else { throw ShellUnsupported(detail: "${#…}") }
        guard let operation = [":-", ":=", ":+", ":?", "%%", "##", "//", "/#", "/%", "-", "=", "+", "?", "%", "#", "/", ":"].first(where: starts) else { throw ShellUnsupported(detail: "${\(result.name)…}") }
        position += operation.unicodeScalars.count
        result.operation = operation
        let splits: Unicode.Scalar? = operation.hasPrefix("/") ? "/" : operation == ":" ? ":" : nil
        // Dentro alle virgolette gli apici singoli sono caratteri qualunque, tranne che nei modelli.
        let plain = inQuotes && ["-", "=", "+", "?"].contains(operation.last.map(String.init) ?? "")
        result.argument = try argument(plain: plain) { $0 == "}" || $0 == splits }
        if current == splits, splits != nil { position += 1; result.second = try argument(plain: false) { $0 == "}" } }
        guard current == "}" else { throw ShellUnsupported(detail: "${\(result.name)…}") }
        position += 1
        return result
    }

    private mutating func argument(plain: Bool, _ stops: (Unicode.Scalar) -> Bool) throws -> ShellWord {
        guard plain else { return try word(stops) }
        // "${a:-"b"}": le virgolette interne si possono ripetere.
        var parts: [ShellWord.Part] = []
        while let c = current, !stops(c) {
            if c == "\"" { position += 1; continue }
            let piece = try word(inQuotes: true) { $0 == "\"" || stops($0) }
            parts += piece.parts
        }
        return ShellWord(parts: parts)
    }

    private mutating func readDocuments() throws {
        for item in pending {
            var lines: [String] = [], closed = false
            while position < source.count {
                let start = position
                while current != nil, current != "\n" { position += 1 }
                var line = string(start, position)
                position += 1
                if item.strips { line = String(line.drop { $0 == "\t" }) }
                if line == item.end { closed = true; break }
                lines.append(line)
            }
            position = min(position, source.count)
            guard closed else { throw ShellUnsupported(detail: "un testo << senza fine") }
            let text = lines.map { $0 + "\n" }.joined()
            if item.raw { documents[item.id] = ShellWord(parts: [.text(text, quoted: true)]) } else {
                var inner = ShellParser(text)
                documents[item.id] = ShellWord(parts: [.quoted(try inner.word(inQuotes: true) { _ in false }.parts)])
            }
        }
        pending = []
    }

    // MARK: Comandi

    private mutating func isSymbol(_ symbols: Set<String>) throws -> Bool { if case .symbol(let s) = try peek() { symbols.contains(s) } else { false } }
    private mutating func keyword() throws -> String? { if case .word(let word) = try peek() { word.bare } else { nil } }
    private mutating func skipLines() throws { while try isSymbol(["\n"]) { try next() } }
    private mutating func expect(_ word: String) throws { guard try keyword() == word else { throw ShellUnsupported(detail: "un errore di sintassi (manca \(word))") }; try next() }

    private mutating func list(until ends: Set<String>) throws -> ShellNode {
        depth += 1
        defer { depth -= 1 }
        guard depth < 60 else { throw ShellUnsupported(detail: "troppi livelli") }
        var nodes: [ShellNode] = []
        while true {
            while try isSymbol(["\n", ";"]) { try next() }
            switch try peek() {
            case .end: return .list(nodes)
            case .symbol(let symbol) where ends.contains(symbol): return .list(nodes)
            case .word(let word) where word.bare.map(ends.contains) ?? false: return .list(nodes)
            default: break
            }
            nodes.append(try chain())
            if try isSymbol(["&"]) { throw ShellUnsupported(detail: "un comando in secondo piano (&)") }
            // `case … esac }`: dopo un costrutto la parola che chiude può seguire subito.
            if let word = try keyword(), ends.contains(word) { continue }
            guard try isSymbol(["\n", ";", ";;", ")"]) || { if case .end = try peek() { true } else { false } }() else { throw ShellUnsupported(detail: "un errore di sintassi") }
        }
    }

    private mutating func chain() throws -> ShellNode {
        let first = try pipeline()
        var rest: [(isAnd: Bool, node: ShellNode)] = []
        while try isSymbol(["&&", "||"]) {
            guard case .symbol(let symbol) = try next() else { break }
            try skipLines()
            rest.append((symbol == "&&", try pipeline()))
        }
        return rest.isEmpty ? first : .chain(first, rest)
    }

    private mutating func pipeline() throws -> ShellNode {
        var negated = false
        while try keyword() == "!" { try next(); negated.toggle() }
        var parts = [try command()]
        while try isSymbol(["|"]) { try next(); try skipLines(); parts.append(try command()) }
        return parts.count == 1 && !negated ? parts[0] : .pipeline(parts, negated: negated)
    }

    private mutating func command() throws -> ShellNode {
        let node: ShellNode
        if try isSymbol(["(("]) {
            guard case .symbol = try next() else { throw ShellUnsupported(detail: "((") }
            var level = 0
            node = .arithmetic(ShellWord(parts: try balanced(level: &level)))
        } else if try isSymbol(["("]) {
            try next()
            let body = try list(until: [")"])
            guard case .symbol(")") = try next() else { throw ShellUnsupported(detail: "una parentesi non chiusa") }
            node = .subshell(body)
        } else {
            switch try keyword() {
            case "if": node = try branch()
            case "while", "until":
                let until = try keyword() == "until"
                try next()
                let condition = try list(until: ["do"])
                node = .loop(condition: condition, until: until, body: try doBody())
            case "for": node = try each()
            case "case": node = try choice()
            case "{":
                try next()
                node = try list(until: ["}"])
                try expect("}")
            case "[[": node = try conditional()
            case "function":
                try next()
                guard case .word(let word) = try next(), let name = word.literal else { throw ShellUnsupported(detail: "function") }
                if try isSymbol(["("]) { try next(); guard case .symbol(")") = try next() else { throw ShellUnsupported(detail: "function") } }
                try skipLines()
                return .function(name, try command())
            case "select", "coproc", "time": throw ShellUnsupported(detail: try keyword() ?? "")
            default: return try simple()
            }
        }
        var redirects: [ShellRedirect] = []
        while let redirect = try redirect() { redirects.append(redirect) }
        return redirects.isEmpty ? node : .redirected(node, redirects)
    }

    private mutating func doBody() throws -> ShellNode {
        try expect("do")
        let body = try list(until: ["done"])
        try expect("done")
        return body
    }

    private mutating func branch() throws -> ShellNode {
        var branches: [(condition: ShellNode, body: ShellNode)] = [], otherwise: ShellNode?
        repeat {
            try next()
            let condition = try list(until: ["then"])
            try expect("then")
            branches.append((condition, try list(until: ["elif", "else", "fi"])))
        } while try keyword() == "elif"
        if try keyword() == "else" { try next(); otherwise = try list(until: ["fi"]) }
        try expect("fi")
        return .branch(branches, otherwise: otherwise)
    }

    private mutating func each() throws -> ShellNode {
        try next()
        guard case .word(let word) = try next(), let name = word.bare else { throw ShellUnsupported(detail: "for ((") }
        try skipLines()
        var words: [ShellWord]?
        if try keyword() == "in" {
            try next()
            words = []
            while case .word(let word) = try peek() { try next(); words!.append(word) }
        }
        while try isSymbol([";", "\n"]) { try next() }
        return .each(name: name, words: words, body: try doBody())
    }

    private mutating func choice() throws -> ShellNode {
        try next()
        guard case .word(let subject) = try next() else { throw ShellUnsupported(detail: "case") }
        try skipLines()
        try expect("in")
        var cases: [(patterns: [ShellWord], body: ShellNode)] = []
        while true {
            while try isSymbol(["\n"]) { try next() }
            if try keyword() == "esac" { try next(); return .choice(subject, cases) }
            if try isSymbol(["("]) { try next() }
            var patterns: [ShellWord] = []
            repeat {
                guard case .word(let pattern) = try next() else { throw ShellUnsupported(detail: "case") }
                patterns.append(pattern)
                if try isSymbol(["|"]) { try next() } else { break }
            } while true
            guard case .symbol(")") = try next() else { throw ShellUnsupported(detail: "case") }
            cases.append((patterns, try list(until: [";;", "esac"])))
            if try isSymbol([";;"]) { try next() }
        }
    }

    /// `[[ … ]]`: gli operatori restano parole senza virgolette.
    private mutating func conditional() throws -> ShellNode {
        try next()
        var words: [ShellWord] = []
        while true {
            switch try peek() {
            case .word(let word):
                try next()
                if word.bare == "]]" { return .test(words) }
                words.append(word)
                if word.bare == "=~" {
                    // Un'espressione regolare può contenere parentesi e barre senza virgolette.
                    while current == " " { position += 1 }
                    words.append(try self.word { $0 == " " || $0 == "\n" })
                }
            case .symbol(let symbol) where ["&&", "||", "(", ")", "<", ">"].contains(symbol): try next(); words.append(ShellWord(parts: [.text(symbol, quoted: false)]))
            case .symbol("\n"): try next()
            default: throw ShellUnsupported(detail: "[[ … ]]")
            }
        }
    }

    private mutating func redirect() throws -> ShellRedirect? {
        guard case .symbol(var symbol) = try peek() else { return nil }
        var descriptor: Int?
        if let first = symbol.first?.wholeNumberValue { descriptor = first; symbol.removeFirst() }
        let kind: ShellRedirect.Kind
        switch symbol {
        case ">", ">|": kind = .write
        case ">>": kind = .append
        case "<": kind = .read
        case ">&": kind = .duplicate
        case "&>": kind = .both
        case "<<", "<<-", "<<<": kind = .text
        case "<&", "&>>": throw ShellUnsupported(detail: symbol)
        default: return nil
        }
        try next()
        guard case .word(let target) = try next() else { throw ShellUnsupported(detail: "un reindirizzamento") }
        if symbol == "<<" || symbol == "<<-" {
            guard let end = target.literal else { throw ShellUnsupported(detail: "<<") }
            nextDocument += 1
            pending.append((nextDocument, end, target.bare == nil, symbol == "<<-"))
            // Se la riga è già finita (era il prossimo simbolo) il testo si legge comunque dopo l'a capo.
            return ShellRedirect(kind: .text, descriptor: 0, target: ShellWord(parts: [.text("\u{0}\(nextDocument)", quoted: true)]))
        }
        if symbol == "<<<" { return ShellRedirect(kind: .text, descriptor: 0, target: ShellWord(parts: [.quoted(target.parts), .text("\n", quoted: true)])) }
        return ShellRedirect(kind: kind, descriptor: descriptor ?? (kind == .read ? 0 : 1), target: target)
    }

    private mutating func simple() throws -> ShellNode {
        var assignments: [ShellAssignment] = [], words: [ShellWord] = [], redirects: [ShellRedirect] = []
        while true {
            if let redirect = try redirect() { redirects.append(redirect); continue }
            guard case .word(let word) = try peek() else {
                if words.count == 1, assignments.isEmpty, let name = words[0].bare, try isSymbol(["("]) {
                    try next()
                    guard case .symbol(")") = try next() else { throw ShellUnsupported(detail: "un errore di sintassi") }
                    try skipLines()
                    return .function(name, try command())
                }
                break
            }
            try next()
            // Dopo `export` e simili anche un'assegnazione è un argomento.
            if words.isEmpty, let assignment = try assignment(word) { assignments.append(assignment) } else { words.append(word) }
        }
        guard !assignments.isEmpty || !words.isEmpty || !redirects.isEmpty else { throw ShellUnsupported(detail: "un errore di sintassi") }
        return .simple(assignments: assignments, words: words, redirects: redirects)
    }

    private mutating func assignment(_ word: ShellWord) throws -> ShellAssignment? {
        guard case .text(let text, false)? = word.parts.first, let equal = text.firstIndex(of: "=") else { return nil }
        var name = String(text[..<equal]), index: ShellWord?
        let appends = name.hasSuffix("+")
        if appends { name.removeLast() }
        if name.hasSuffix("]"), let open = name.firstIndex(of: "[") { index = ShellWord(parts: [.text(String(name[name.index(after: open)...].dropLast()), quoted: true)]); name = String(name[..<open]) }
        guard let first = name.unicodeScalars.first, Self.isName(first, first: true), name.unicodeScalars.allSatisfy({ Self.isName($0) }) else { return nil }
        let rest = String(text[text.index(after: equal)...])
        let value = ShellWord(parts: (rest.isEmpty ? [] : [.text(rest, quoted: false)]) + word.parts.dropFirst())
        // `a=(uno due)`, solo se la parentesi è attaccata.
        if value.parts.isEmpty, current == "(", source[position - 1] == "=" {
            position += 1
            var list: [ShellWord] = []
            while true {
                try skipLines()
                if try isSymbol([")"]) { try next(); break }
                guard case .word(let item) = try next() else { throw ShellUnsupported(detail: "un elenco") }
                list.append(item)
            }
            return ShellAssignment(name: name, index: nil, appends: appends, value: value, list: list)
        }
        return ShellAssignment(name: name, index: index, appends: appends, value: value, list: nil)
    }

    // MARK: Testi <<

    /// Al posto dei segnaposto mette i testi, letti dopo i comandi che li usano.
    private func resolve(_ node: ShellNode) throws -> ShellNode {
        func fix(_ list: [ShellRedirect]) throws -> [ShellRedirect] {
            try list.map { item in
                guard case .text(let mark, true)? = item.target.parts.first, item.kind == .text, mark.hasPrefix("\u{0}") else { return item }
                guard let id = Int(mark.dropFirst()), let text = documents[id] else { throw ShellUnsupported(detail: "<< in $( )") }
                return ShellRedirect(kind: .text, descriptor: 0, target: text)
            }
        }
        switch node {
        case .simple(let a, let w, let r): return .simple(assignments: a, words: w, redirects: try fix(r))
        case .pipeline(let all, let negated): return .pipeline(try all.map(resolve), negated: negated)
        case .chain(let first, let rest): return .chain(try resolve(first), try rest.map { ($0.isAnd, try resolve($0.node)) })
        case .list(let all): return .list(try all.map(resolve))
        case .branch(let all, let otherwise): return .branch(try all.map { (try resolve($0.condition), try resolve($0.body)) }, otherwise: try otherwise.map(resolve))
        case .loop(let condition, let until, let body): return .loop(condition: try resolve(condition), until: until, body: try resolve(body))
        case .each(let name, let words, let body): return .each(name: name, words: words, body: try resolve(body))
        case .choice(let subject, let cases): return .choice(subject, try cases.map { ($0.patterns, try resolve($0.body)) })
        case .function(let name, let body): return .function(name, try resolve(body))
        case .subshell(let body): return .subshell(try resolve(body))
        case .redirected(let body, let list): return .redirected(try resolve(body), try fix(list))
        case .test, .arithmetic: return node
        }
    }
}
