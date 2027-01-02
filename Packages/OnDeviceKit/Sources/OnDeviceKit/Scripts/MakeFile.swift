import Foundation

/// Un `Makefile` letto come fa GNU Make: variabili, funzioni, condizioni e regole. Ciò che non si conosce è un errore, mai ignorato.
final class MakeFile {
    struct Variable {
        var text: String
        /// Il valore è già definitivo (`:=`).
        var isSimple: Bool
        var origin: Origin
    }
    enum Origin: Int { case standard, environment, file, command, automatic }

    struct Rule {
        var targets: [String]
        var needs: [String]
        /// Devono esistere, ma non contano se sono più recenti.
        var orderOnly: [String]
        var recipe: [String]
        /// `oggetti: %.o: %.c`: il modello con cui ricavare la parte variabile.
        var stem: String?
    }

    let shell: ShellInterpreter
    let streams: ShellStreams
    private(set) var variables: [String: Variable] = [:]
    private(set) var exported = Set<String>()
    private(set) var rules: [Rule] = [], patterns: [Rule] = []
    /// `bersaglio: NOME = valore`.
    private(set) var own: [(target: String, name: String, op: String, text: String)] = []
    private(set) var phony = Set<String>()
    private(set) var goal: String?
    private var isSilentAll = false
    /// Vero quando il file si legge soltanto per sapere che cosa sa creare: `$(shell)` non esegue niente.
    private let isDry: Bool
    private var depth = 0
    /// Le variabili di cui si sta calcolando il valore.
    private var open = Set<String>()

    init(shell: ShellInterpreter, streams: ShellStreams, isDry: Bool = false) {
        self.shell = shell; self.streams = streams; self.isDry = isDry
        for (name, text) in ["CC": "cc", "CXX": "c++", "CPP": "$(CC) -E", "AR": "ar", "ARFLAGS": "rv", "AS": "as", "LD": "ld", "RM": "rm -f", "MAKE": "make", "SHELL": "/bin/sh", "MAKE_VERSION": "3.81", "MAKEFILE_LIST": "", "MAKELEVEL": "0",
                             "COMPILE.c": "$(CC) $(CFLAGS) $(CPPFLAGS) $(TARGET_ARCH) -c", "COMPILE.cc": "$(CXX) $(CXXFLAGS) $(CPPFLAGS) $(TARGET_ARCH) -c", "COMPILE.S": "$(CC) $(ASFLAGS) $(CPPFLAGS) -c", "COMPILE.m": "$(CC) $(OBJCFLAGS) $(CPPFLAGS) -c"] {
            variables[name] = Variable(text: text, isSimple: false, origin: .standard)
        }
        for (name, text) in shell.environmentForPrograms where !["SHELL", "MAKEFLAGS", "PWD"].contains(name) { variables[name] = Variable(text: text, isSimple: true, origin: .environment) }
        variables["CURDIR"] = Variable(text: shell.folder.path, isSimple: true, origin: .standard)
    }

    func set(_ name: String, _ text: String, origin: Origin = .command, isExported: Bool = true) {
        variables[name] = Variable(text: text, isSimple: origin != .command, origin: origin)
        if isExported { exported.insert(name) }
    }
    /// Cambia una variabile solo mentre si esegue `body`.
    func with<T>(_ changes: [String: Variable], _ body: () throws -> T) rethrows -> T {
        let before = changes.keys.map { ($0, variables[$0]) }
        for (name, value) in changes { variables[name] = value }
        defer { for (name, value) in before { variables[name] = value } }
        return try body()
    }

    // MARK: Lettura

    func include(_ path: String, isOptional: Bool = false) throws -> Bool {
        guard let data = shell.files.read(shell.url(path)) else {
            if isOptional { return false }
            throw ShellUnsupported(detail: "make: il file \(path), che non esiste")
        }
        variables["MAKEFILE_LIST"]!.text += " " + path
        try read(String(decoding: data, as: UTF8.self))
        return true
    }

    private func read(_ text: String) throws {
        depth += 1
        defer { depth -= 1 }
        guard depth < 50 else { throw ShellUnsupported(detail: "make: file che si includono all'infinito") }
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var index = 0
        /// Le regole a cui appartengono le righe con una tabulazione; vuoto se non si è dopo una regola.
        var current: [(isPattern: Bool, index: Int)] = [], hasRule = false
        /// Una voce per ogni `ifeq` aperto: se il ramo vale, se uno precedente valeva già, se vale ciò che lo contiene.
        var branches: [(isOn: Bool, wasOn: Bool, outer: Bool)] = []

        while index < lines.count {
            var line = lines[index]
            index += 1
            if line.hasPrefix("\t"), hasRule {
                while Self.continues(line), index < lines.count { line += "\n" + (lines[index].hasPrefix("\t") ? String(lines[index].dropFirst()) : lines[index]); index += 1 }
                if branches.allSatisfy(\.isOn) { for place in current { if place.isPattern { patterns[place.index].recipe.append(String(line.dropFirst())) } else { rules[place.index].recipe.append(String(line.dropFirst())) } } }
                continue
            }
            while Self.continues(line), index < lines.count {
                line = String(line.dropLast()).trimmingEnd() + " " + lines[index].trimmingCharacters(in: .whitespaces)
                index += 1
            }
            line = Self.withoutComment(line)
            let plain = line.trimmingCharacters(in: .whitespaces)
            guard !plain.isEmpty else { continue }
            let (word, rest) = Self.firstWord(plain)

            switch word {
            case "ifeq", "ifneq", "ifdef", "ifndef":
                let outer = branches.last?.isOn ?? true, isOn = outer ? try condition(word, rest) : false
                branches.append((isOn, isOn, outer))
                continue
            case "else":
                guard let last = branches.popLast() else { throw ShellUnsupported(detail: "make: else senza ifeq") }
                let (next, more) = Self.firstWord(rest), isFree = last.outer && !last.wasOn
                let isOn = rest.isEmpty ? isFree : isFree ? try condition(next, more) : false
                branches.append((isOn, last.wasOn || isOn, last.outer))
                continue
            case "endif":
                guard branches.popLast() != nil else { throw ShellUnsupported(detail: "make: endif senza ifeq") }
                continue
            default: break
            }
            let isOn = branches.last?.isOn ?? true
            if word == "define" || (word == "override" && rest.hasPrefix("define ")) {
                var name = word == "define" ? rest : Self.firstWord(rest).1, body: [String] = [], level = 1, op = "="
                while index < lines.count {
                    let next = Self.firstWord(lines[index].trimmingCharacters(in: .whitespaces)).0
                    if next == "define" { level += 1 } else if next == "endef" { level -= 1 }
                    index += 1
                    if level == 0 { break }
                    body.append(lines[index - 1])
                }
                for known in [":=", "+=", "?=", "="] where name.hasSuffix(known) { name = String(name.dropLast(known.count)).trimmingCharacters(in: .whitespaces); op = known; break }
                if isOn { try assign(try expand(name), op, body.joined(separator: "\n"), origin: .file) }
                continue
            }
            guard isOn else { continue }

            switch word {
            case "include", "-include", "sinclude":
                for path in try words(rest) {
                    let found = path.contains(where: { "*?[".contains($0) }) ? shell.files.glob(path, in: shell.folder) : [path]
                    for path in found { _ = try include(path, isOptional: word != "include") }
                }
                hasRule = false
                continue
            case "export" where Self.assignment(rest) == nil:
                if rest.isEmpty { exported.formUnion(variables.filter { $0.value.origin == .file }.keys) } else { exported.formUnion(try words(rest)) }
                continue
            case "unexport": exported.subtract(try words(rest)); continue
            case "vpath": throw ShellUnsupported(detail: "make: vpath")
            default: break
            }
            var body = plain, isExport = false
            while true { let (first, more) = Self.firstWord(body); guard first == "export" || first == "override", Self.assignment(more) != nil else { break }; isExport = isExport || first == "export"; body = more }
            if let found = Self.assignment(body) {
                let name = try expand(found.name).trimmingCharacters(in: .whitespaces)
                // Gli spazi in fondo, anche prima di un commento, fanno parte del valore.
                try assign(name, found.op, found.text + line.reversed().prefix { $0 == " " || $0 == "\t" }, origin: .file)
                if isExport { exported.insert(name) }
                if name == "VPATH", !found.text.isEmpty { throw ShellUnsupported(detail: "make: VPATH") }
                hasRule = false
                continue
            }
            // Una riga fatta solo di `$(eval …)` o `$(info …)` non lascia niente.
            guard let colon = Self.colon(body) else {
                let text = try expand(body)
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                if Self.colon(text) != nil || Self.assignment(text) != nil { try read(text); continue }
                throw ShellUnsupported(detail: "make: la riga \"\(plain.prefix(80))\"")
            }
            current = try rule(body, colon)
            hasRule = true
        }
        guard branches.isEmpty else { throw ShellUnsupported(detail: "make: ifeq senza endif") }
    }

    /// Aggiunge una regola e dice dove vanno le sue righe di comandi.
    private func rule(_ text: String, _ colon: String.Index) throws -> [(Bool, Int)] {
        let targets = try words(String(text[..<colon]))
        var rest = String(text[text.index(after: colon)...])
        if rest.hasPrefix(":") { throw ShellUnsupported(detail: "make: una regola con ::") }
        if let found = Self.assignment(rest) {
            let name = try expand(found.name).trimmingCharacters(in: .whitespaces), value = found.op == ":=" ? try expand(found.text) : found.text
            for target in targets { own.append((target, name, found.op, value)) }
            return []
        }
        var recipe: [String] = []
        if let semicolon = Self.find(";", in: rest) { recipe = [String(rest[rest.index(after: semicolon)...]).trimmingCharacters(in: .whitespaces)]; rest = String(rest[..<semicolon]) }
        rest = try expand(rest)
        var stemPattern: String?
        if let second = Self.colon(rest) { stemPattern = rest[..<second].trimmingCharacters(in: .whitespaces); rest = String(rest[rest.index(after: second)...]) }
        let parts = rest.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map { Self.split(String($0)) }
        let needs = parts.first ?? [], orderOnly = parts.count > 1 ? parts[1] : []

        switch targets.first {
        case ".PHONY": phony.formUnion(needs); return []
        case ".SILENT": if needs.isEmpty { isSilentAll = true }; return []
        case ".SUFFIXES", ".PRECIOUS", ".INTERMEDIATE", ".SECONDARY", ".DELETE_ON_ERROR", ".NOTPARALLEL", ".EXPORT_ALL_VARIABLES", ".IGNORE", ".LOW_RESOLUTION_TIME", ".DEFAULT":
            guard targets[0] != ".IGNORE", targets[0] != ".DEFAULT" else { throw ShellUnsupported(detail: "make: \(targets[0])") }
            if targets[0] == ".EXPORT_ALL_VARIABLES" { exported.formUnion(variables.filter { $0.value.origin == .file }.keys) }
            return []
        case ".ONESHELL", ".SECONDEXPANSION", ".POSIX": throw ShellUnsupported(detail: "make: \(targets[0])")
        default: break
        }
        guard !targets.isEmpty else { return [] }
        if stemPattern == nil, targets.contains(where: { $0.contains("%") }) {
            patterns.append(Rule(targets: targets, needs: needs, orderOnly: orderOnly, recipe: recipe))
            return [(true, patterns.count - 1)]
        }
        func files(_ list: [String]) -> [String] {
            list.flatMap { name -> [String] in
                guard name.contains(where: { "*?[".contains($0) }) else { return [name] }
                let found = shell.files.glob(name, in: shell.folder)
                return found.isEmpty ? [name] : found
            }
        }
        if goal == nil { goal = targets.first { !$0.hasPrefix(".") || $0.contains("/") } }
        return try files(targets).map { target in
            var rule = Rule(targets: [target], needs: needs, orderOnly: orderOnly, recipe: recipe)
            if let stemPattern {
                guard let stem = Self.stem(target, stemPattern) else { throw ShellUnsupported(detail: "make: \(target), che non corrisponde a \(stemPattern)") }
                rule.stem = stem
                rule.needs = needs.map { Self.fill($0, stem) }
                rule.orderOnly = orderOnly.map { Self.fill($0, stem) }
            }
            rule.needs = files(rule.needs)
            rules.append(rule)
            return (false, rules.count - 1)
        }
    }

    private func condition(_ word: String, _ text: String) throws -> Bool {
        switch word {
        case "ifdef", "ifndef": return !(variables[try expand(text).trimmingCharacters(in: .whitespaces)]?.text ?? "").isEmpty == (word == "ifdef")
        case "ifeq", "ifneq":
            var first = "", second = ""
            if text.hasPrefix("("), text.hasSuffix(")") {
                let inner = String(text.dropFirst().dropLast()), parts = Self.arguments(inner, limit: 2)
                guard parts.count == 2 else { throw ShellUnsupported(detail: "make: \(word) \(text)") }
                (first, second) = (parts[0].trimmingEnd(), String(parts[1].drop { $0 == " " || $0 == "\t" }))
            } else {
                var rest = text[...], parts: [String] = []
                while let quote = rest.first, quote == "\"" || quote == "'" {
                    guard let end = rest.dropFirst().firstIndex(of: quote) else { break }
                    parts.append(String(rest[rest.index(after: rest.startIndex)..<end]))
                    rest = rest[rest.index(after: end)...].drop { $0 == " " }
                }
                guard parts.count == 2, rest.isEmpty else { throw ShellUnsupported(detail: "make: \(word) \(text)") }
                (first, second) = (parts[0], parts[1])
            }
            return try (expand(first) == expand(second)) == (word == "ifeq")
        default: throw ShellUnsupported(detail: "make: else \(word)")
        }
    }

    private func assign(_ name: String, _ op: String, _ text: String, origin: Origin) throws {
        guard !name.isEmpty, !name.contains(where: \.isWhitespace) else { throw ShellUnsupported(detail: "make: la variabile \"\(name.prefix(60))\"") }
        // Ciò che si scrive sulla riga di comando vince.
        if let old = variables[name], old.origin == .command { return }
        variables[name] = try Self.result(op, text, old: variables[name], origin: origin) { try self.expand($0) } shell: { try self.capture($0) }
        if name == ".DEFAULT_GOAL" { goal = try expand("$(.DEFAULT_GOAL)").trimmingCharacters(in: .whitespaces) }
    }

    static func result(_ op: String, _ text: String, old: Variable?, origin: Origin, expand: (String) throws -> String, shell: (String) throws -> String) throws -> Variable? {
        switch op {
        case ":=", "::=": return Variable(text: try expand(text), isSimple: true, origin: origin)
        case "?=": return old ?? Variable(text: text, isSimple: false, origin: origin)
        case "!=": return Variable(text: try shell(try expand(text)), isSimple: true, origin: origin)
        case "+=":
            guard var old, old.origin != .standard || !old.text.isEmpty else { return Variable(text: text, isSimple: false, origin: origin) }
            let more = old.isSimple ? try expand(text) : text
            old.text += (old.text.isEmpty ? "" : " ") + more
            old.origin = origin
            return old
        default: return Variable(text: text, isSimple: false, origin: origin)
        }
    }

    // MARK: Espansione

    func words(_ text: String) throws -> [String] { Self.split(try expand(text)) }
    var isSilent: Bool { isSilentAll }

    func expand(_ text: String) throws -> String {
        guard text.contains("$") else { return text }
        depth += 1
        defer { depth -= 1 }
        guard depth < 200 else { throw ShellUnsupported(detail: "make: una variabile che contiene se stessa") }
        var out = "", rest = text[...]
        while let dollar = rest.firstIndex(of: "$") {
            out += rest[..<dollar]
            rest = rest[rest.index(after: dollar)...]
            guard let open = rest.first else { break }
            if open == "$" { out += "$"; rest.removeFirst(); continue }
            guard open == "(" || open == "{" else { rest.removeFirst(); out += try value(String(open)); continue }
            guard let end = Self.close(rest, open) else { throw ShellUnsupported(detail: "make: una parentesi non chiusa") }
            out += try reference(String(rest[rest.index(after: rest.startIndex)..<end]))
            rest = rest[rest.index(after: end)...]
        }
        return out + rest
    }

    private func value(_ name: String) throws -> String {
        guard let variable = variables[name] else {
            // `$(@D)` e `$(@F)`: la cartella e il nome.
            if name.count == 2, let kind = name.last, kind == "D" || kind == "F", let base = variables[String(name.first!)] { return Self.split(base.text).map { kind == "D" ? Self.folder($0, slash: false) : Self.name($0) }.joined(separator: " ") }
            return ""
        }
        return variable.isSimple || variable.origin == .automatic ? variable.text : try opening(name) { try expand(variable.text) }
    }

    /// Una variabile che contiene se stessa non finirebbe mai: `make` si ferma.
    private func opening(_ name: String, _ body: () throws -> String) throws -> String {
        guard open.insert(name).inserted else { throw MakeStop(message: "Recursive variable `\(name)' references itself (eventually).  Stop.") }
        defer { open.remove(name) }
        return try body()
    }

    private func reference(_ inner: String) throws -> String {
        if let space = inner.firstIndex(where: { $0 == " " || $0 == "\t" }), Self.functions.contains(String(inner[..<space])) {
            return try call(String(inner[..<space]), String(inner[space...].drop { $0 == " " || $0 == "\t" }))
        }
        let text = try expand(inner)
        // `$(SORGENTI:.c=.o)`.
        if let colon = text.firstIndex(of: ":"), let equal = text[colon...].firstIndex(of: "=") {
            var from = String(text[text.index(after: colon)..<equal]), to = String(text[text.index(after: equal)...])
            if !from.contains("%") { from = "%" + from; to = "%" + to }
            return Self.split(try value(String(text[..<colon]))).map { Self.substitute($0, from, to) }.joined(separator: " ")
        }
        return try value(text)
    }

    private static let functions: Set<String> = ["subst", "patsubst", "strip", "findstring", "filter", "filter-out", "sort", "word", "wordlist", "words", "firstword", "lastword", "dir", "notdir", "suffix", "basename", "addsuffix", "addprefix",
                                                 "join", "wildcard", "realpath", "abspath", "if", "or", "and", "foreach", "call", "value", "eval", "origin", "flavor", "shell", "error", "warning", "info", "file", "let", "guile", "intcmp"]

    private func call(_ name: String, _ text: String) throws -> String {
        let limits = ["subst": 3, "patsubst": 3, "findstring": 2, "filter": 2, "filter-out": 2, "word": 2, "wordlist": 3, "addsuffix": 2, "addprefix": 2, "join": 2, "if": 3, "foreach": 3, "or": .max, "and": .max, "call": .max]
        let raw = Self.arguments(text, limit: limits[name] ?? 1)
        func argument(_ index: Int) throws -> String { guard index < raw.count else { throw ShellUnsupported(detail: "make: $(\(name) \(text.prefix(60)))") }; return try expand(raw[index]) }
        func list(_ index: Int) throws -> [String] { Self.split(try argument(index)) }
        func number(_ index: Int) throws -> Int { guard let value = Int(try argument(index).trimmingCharacters(in: .whitespaces)) else { throw ShellUnsupported(detail: "make: $(\(name) \(text.prefix(60)))") }; return value }
        func join(_ words: [String]) -> String { words.joined(separator: " ") }

        switch name {
        case "subst": let from = try argument(0), to = try argument(1), text = try argument(2); return from.isEmpty ? text + to : text.replacingOccurrences(of: from, with: to)
        case "patsubst": let from = try argument(0).trimmingCharacters(in: .whitespaces), to = try argument(1).trimmingCharacters(in: .whitespaces); return join(try list(2).map { Self.substitute($0, from, to) })
        case "strip": return join(try list(0))
        case "findstring": let wanted = try argument(0); return try argument(1).contains(wanted) || wanted.isEmpty ? wanted : ""
        case "filter", "filter-out": let shapes = try list(0); return join(try list(1).filter { word in shapes.contains { $0.contains("%") ? Self.stem(word, $0) != nil : $0 == word } == (name == "filter") })
        case "sort": return join(Set(try list(0)).sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) })
        case "word": let index = try number(0), words = try list(1); return index > 0 && index <= words.count ? words[index - 1] : ""
        case "wordlist": let first = max(1, try number(0)), last = try number(1), words = try list(2); return first > last ? "" : join(Array(words.dropFirst(first - 1).prefix(last - first + 1)))
        case "words": return "\(try list(0).count)"
        case "firstword": return try list(0).first ?? ""
        case "lastword": return try list(0).last ?? ""
        case "dir": return join(try list(0).map { Self.folder($0, slash: true) })
        case "notdir": return join(try list(0).map(Self.name))
        case "suffix": return join(try list(0).compactMap { Self.dot($0).map { word, dot in String(word[dot...]) } })
        case "basename": return join(try list(0).map { word in Self.dot(word).map { String($0.0[..<$0.1]) } ?? word })
        case "addsuffix": let more = try argument(0); return join(try list(1).map { $0 + more })
        case "addprefix": let more = try argument(0); return join(try list(1).map { more + $0 })
        case "join": let a = try list(0), b = try list(1); return join((0..<max(a.count, b.count)).map { ($0 < a.count ? a[$0] : "") + ($0 < b.count ? b[$0] : "") })
        case "wildcard":
            return join(try list(0).flatMap { shape in shape.contains(where: { "*?[".contains($0) }) ? shell.files.glob(shape, in: shell.folder) : shell.files.exists(shell.url(shape)) ? [shape] : [] })
        case "realpath", "abspath": return join(try list(0).map(shell.url).filter { name == "abspath" || shell.files.exists($0) }.map(\.path))
        case "if":
            let isOn = !(try argument(0).trimmingCharacters(in: .whitespaces)).isEmpty
            return isOn ? try argument(1) : raw.count > 2 ? try argument(2) : ""
        case "or": for index in raw.indices { let value = try argument(index).trimmingCharacters(in: .whitespaces); if !value.isEmpty { return value } }; return ""
        case "and": var last = ""; for index in raw.indices { last = try argument(index).trimmingCharacters(in: .whitespaces); if last.isEmpty { return "" } }; return last
        case "foreach":
            guard raw.count == 3 else { throw ShellUnsupported(detail: "make: foreach") }
            let variable = try argument(0).trimmingCharacters(in: .whitespaces)
            return join(try list(1).map { word in try with([variable: Variable(text: word, isSimple: true, origin: .automatic)]) { try expand(raw[2]) } })
        case "call":
            let function = try argument(0).trimmingCharacters(in: .whitespaces), values = try raw.indices.dropFirst().map(argument)
            var changes = ["0": Variable(text: function, isSimple: true, origin: .automatic)]
            for index in 1..<max(10, values.count + 1) { changes["\(index)"] = Variable(text: index <= values.count ? values[index - 1] : "", isSimple: true, origin: .automatic) }
            if Self.functions.contains(function) { return try call(function, values.joined(separator: ",").replacingOccurrences(of: "$", with: "$$")) }
            return try with(changes) { try expand(variables[function]?.text ?? "") }
        case "value": return variables[try argument(0).trimmingCharacters(in: .whitespaces)]?.text ?? ""
        case "eval": try read(try expand(text)); return ""
        case "origin": return variables[try argument(0).trimmingCharacters(in: .whitespaces)].map { ["default", "environment", "file", "command line", "automatic"][$0.origin.rawValue] } ?? "undefined"
        case "flavor": return variables[try argument(0).trimmingCharacters(in: .whitespaces)].map { $0.isSimple ? "simple" : "recursive" } ?? "undefined"
        case "shell": return try capture(try expand(text))
        case "error": if isDry { return "" }; throw MakeStop(message: "\(try expand(text)).  Stop.")
        case "warning": if !isDry { streams.error.write(try expand(text) + "\n") }; return ""
        case "info": if !isDry { streams.output.write(try expand(text) + "\n") }; return ""
        default: throw ShellUnsupported(detail: "make: $(\(name) …)")
        }
    }

    /// Ciò che un comando scrive, su una riga sola.
    private func capture(_ command: String) throws -> String {
        guard !isDry else { return "" }
        let output = ShellOutput()
        _ = try shell.child(["sh", "-c", command], ShellStreams(input: ShellInput(), output: output, error: streams.error))
        var text = String(decoding: output.data, as: UTF8.self)
        while text.hasSuffix("\n") { text.removeLast() }
        return text.replacingOccurrences(of: "\n", with: " ")
    }

    // MARK: Testo

    static func split(_ text: String) -> [String] { text.split { $0 == " " || $0 == "\t" || $0 == "\n" }.map(String.init) }

    private static func firstWord(_ text: String) -> (String, String) {
        guard let space = text.firstIndex(where: { $0 == " " || $0 == "\t" }) else { return (text, "") }
        return (String(text[..<space]), text[space...].trimmingCharacters(in: .whitespaces))
    }

    /// Una barra rovesciata in fondo; due sono una barra vera.
    private static func continues(_ line: String) -> Bool { line.hasSuffix("\\") && line.reversed().prefix { $0 == "\\" }.count % 2 == 1 }

    private static func withoutComment(_ line: String) -> String {
        guard line.contains("#") else { return line }
        var out = "", isEscaped = false
        for c in line {
            if c == "#" { if isEscaped { out.removeLast(); out.append(c); isEscaped = false; continue }; break }
            isEscaped = c == "\\" && !isEscaped
            out.append(c)
        }
        return out
    }

    /// La parentesi che chiude quella con cui inizia `text`.
    private static func close(_ text: Substring, _ open: Character) -> String.Index? {
        let end: Character = open == "(" ? ")" : "}"
        var level = 0
        for index in text.indices { if text[index] == open { level += 1 } else if text[index] == end { level -= 1; if level == 0 { return index } } }
        return nil
    }

    /// Divide gli argomenti di una funzione; l'ultimo tiene le virgole in più.
    private static func arguments(_ text: String, limit: Int) -> [String] {
        var parts: [String] = [], current = "", level = 0
        for c in text {
            if c == "(" || c == "{" { level += 1 } else if c == ")" || c == "}" { level -= 1 }
            if c == ",", level == 0, parts.count + 1 < limit { parts.append(current); current = "" } else { current.append(c) }
        }
        return parts + [current]
    }

    /// Il primo `wanted` fuori dalle variabili.
    private static func find(_ wanted: Character, in text: String) -> String.Index? {
        var level = 0, previous: Character = " "
        for index in text.indices {
            let c = text[index]
            if (c == "(" || c == "{"), previous == "$" || level > 0 { level += 1 } else if (c == ")" || c == "}"), level > 0 { level -= 1 } else if c == wanted, level == 0 { return index }
            previous = c
        }
        return nil
    }
    private static func colon(_ text: String) -> String.Index? { find(":", in: text) }

    private static func assignment(_ text: String) -> (name: String, op: String, text: String)? {
        guard let equal = find("=", in: text) else { return nil }
        var name = String(text[..<equal]), op = "="
        if let last = name.last, ":?+!".contains(last) { name.removeLast(); op = String(last) + "="; while op == ":=", name.hasSuffix(":") { name.removeLast() } }
        name = name.trimmingCharacters(in: .whitespaces)
        // `bersaglio: NOME = valore` è una regola.
        guard !name.isEmpty, colon(name) == nil, !name.replacingOccurrences(of: #"\$[({][^)}]*[)}]"#, with: "", options: .regularExpression).contains(where: \.isWhitespace) else { return nil }
        return (name, op, String(text[text.index(after: equal)...].drop { $0 == " " || $0 == "\t" }))
    }

    static func stem(_ word: String, _ pattern: String) -> String? {
        guard let percent = pattern.firstIndex(of: "%") else { return word == pattern ? "" : nil }
        let before = pattern[..<percent], after = pattern[pattern.index(after: percent)...]
        guard word.count >= before.count + after.count, word.hasPrefix(before), word.hasSuffix(after) else { return nil }
        return String(word.dropFirst(before.count).dropLast(after.count))
    }
    static func fill(_ pattern: String, _ stem: String) -> String {
        guard let percent = pattern.firstIndex(of: "%") else { return pattern }
        return pattern[..<percent] + stem + pattern[pattern.index(after: percent)...]
    }
    private static func substitute(_ word: String, _ from: String, _ to: String) -> String { stem(word, from).map { from.contains("%") ? fill(to, $0) : to } ?? word }
    static func folder(_ path: String, slash: Bool) -> String {
        guard let last = path.lastIndex(of: "/") else { return slash ? "./" : "." }
        return slash ? String(path[...last]) : last == path.startIndex ? "/" : String(path[..<last])
    }
    static func name(_ path: String) -> String { path.lastIndex(of: "/").map { String(path[path.index(after: $0)...]) } ?? path }
    private static func dot(_ path: String) -> (String, String.Index)? {
        guard let dot = path.lastIndex(of: "."), !path[dot...].contains("/") else { return nil }
        return (path, dot)
    }
}

/// `make` si ferma e dice perché.
struct MakeStop: Error { let message: String }

private extension String {
    func trimmingEnd() -> String { var text = self; while let last = text.last, last == " " || last == "\t" { text.removeLast() }; return text }
}
