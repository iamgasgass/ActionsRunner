import Foundation

/// Un modello della shell (`*`, `?`, `[a-z]`), con `\` davanti ai caratteri da prendere alla lettera.
struct ShellPattern {
    private let regex: NSRegularExpression?

    /// - longest: per `##` e `%%`, che prendono il testo più lungo.
    init(_ pattern: String, anchoredStart: Bool = true, anchoredEnd: Bool = true, longest: Bool = true, crossesFolders: Bool = true) {
        let all = Array(pattern)
        var out = anchoredStart ? "\\A" : "", index = 0
        let any = crossesFolders ? "." : "[^/]"
        while index < all.count {
            let c = all[index]
            switch c {
            case "\\" where index + 1 < all.count: index += 1; out += NSRegularExpression.escapedPattern(for: String(all[index]))
            case "*": out += any + (longest ? "*" : "*?")
            case "?": out += any
            case "[":
                var end = index + 1
                if end < all.count, all[end] == "!" || all[end] == "^" { end += 1 }
                if end < all.count, all[end] == "]" { end += 1 }
                while end < all.count, all[end] != "]" { end += all[end] == "[" && end + 1 < all.count && all[end + 1] == ":" ? 2 : 1; if end < all.count, all[end] == ":", end + 1 < all.count, all[end + 1] == "]" { end += 2 } }
                if end < all.count {
                    var inner = String(all[(index + 1) ..< end])
                    let negated = inner.hasPrefix("!") || inner.hasPrefix("^")
                    if negated { inner.removeFirst() }
                    out += "[" + (negated ? "^" : "") + inner.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "&&", with: "&\\&") + "]"
                    index = end
                } else { out += "\\[" }
            default: out += NSRegularExpression.escapedPattern(for: String(c))
            }
            index += 1
        }
        regex = try? NSRegularExpression(pattern: out + (anchoredEnd ? "\\z" : ""), options: .dotMatchesLineSeparators)
    }

    func matches(_ text: String) -> Bool { range(in: text) != nil }
    func range(in text: String, from start: String.Index? = nil) -> Range<String.Index>? {
        regex?.firstMatch(in: text, options: [], range: NSRange((start ?? text.startIndex)..., in: text)).flatMap { Range($0.range, in: text) }
    }
    static func escaped(_ text: String) -> String { String(text.flatMap { "*?[]\\".contains($0) ? ["\\", $0] : [$0] }) }
}

/// Dove finisce ciò che un comando scrive.
final class ShellOutput {
    var data = Data()
    /// Un file da aggiornare alla fine del comando.
    var file: URL?
    func write(_ text: String) { data.append(contentsOf: text.utf8) }
    func write(_ more: Data) { data.append(more) }
}

/// Ciò che un comando legge. È condiviso, perché `while read` e i comandi al suo interno consumano lo stesso testo.
final class ShellInput {
    private let bytes: [UInt8]
    private var position = 0
    init(_ data: Data = Data()) { bytes = [UInt8](data) }
    /// Ciò che resta da leggere, senza consumarlo.
    var remaining: Data { Data(bytes[position...]) }
    func readAll() -> Data { defer { position = bytes.count }; return Data(bytes[position...]) }
    func read(until separator: UInt8) -> String? {
        guard position < bytes.count else { return nil }
        let end = bytes[position...].firstIndex(of: separator), text = bytes[position ..< (end ?? bytes.count)]
        position = end.map { $0 + 1 } ?? bytes.count
        return String(decoding: text, as: UTF8.self)
    }
    func readLine() -> (text: String, complete: Bool)? {
        guard position < bytes.count else { return nil }
        let end = bytes[position...].firstIndex(of: 10), line = bytes[position ..< (end ?? bytes.count)]
        position = end.map { $0 + 1 } ?? bytes.count
        return (String(decoding: line, as: UTF8.self), end != nil)
    }
}

struct ShellStreams {
    var input: ShellInput
    var output: ShellOutput
    var error: ShellOutput
}

/// Esegue uno script di sh o bash dentro al processo: iOS non permette di avviare programmi.
///
/// I comandi (`cp`, `sed`, `PlistBuddy`, …) sono scritti in Swift. Ciò che non si conosce è un errore `ShellUnsupported`, mai un comando saltato.
final class ShellInterpreter {
    private enum Flow: Error { case exit(Int32), returned(Int32), leave(Int), again(Int) }

    var variables: [String: [String]] = [:]
    private(set) var exported = Set<String>()
    private var functions: [String: ShellNode] = [:]
    private var arguments: [String] = []
    private var locals: [[String: [String]?]] = []
    private var readOnly = Set<String>()
    var folder: URL
    private var status: Int32 = 0
    private var exitsOnError = false, refusesUnset = false, watchesPipes = false
    /// Quando un errore non deve fermare lo script (condizioni, `||`).
    private var tolerance = 0
    private var steps = 0, level = 0
    let files: ShellFiles
    /// Il nome dello script, come `$0`.
    var name = "script"
    /// zsh non divide in parole le variabili e conta gli elenchi da 1.
    var isZsh = false
    /// Le variabili che sono elenchi: solo per zsh, dove `$nome` vale tutti gli elementi.
    private var arrays = Set<String>()

    init(files: ShellFiles, folder: URL, environment: [String: String]) {
        self.files = files; self.folder = folder
        for (key, value) in environment { variables[key] = [value]; exported.insert(key) }
        variables["PWD"] = [folder.path]
    }

    /// Una shell figlia: ciò che cambia non torna indietro.
    private func child() -> ShellInterpreter {
        let copy = ShellInterpreter(files: files, folder: folder, environment: [:])
        (copy.variables, copy.exported, copy.functions, copy.arguments, copy.readOnly, copy.name) = (variables, exported, functions, arguments, readOnly, name)
        (copy.exitsOnError, copy.refusesUnset, copy.watchesPipes, copy.tolerance, copy.status, copy.level) = (exitsOnError, refusesUnset, watchesPipes, tolerance, status, level + 1)
        (copy.isZsh, copy.arrays) = (isZsh, arrays)
        return copy
    }

    func run(_ script: ShellNode, arguments: [String] = [], streams: ShellStreams) throws -> Int32 { try DeepStack.run { try self.start(script, arguments, streams) } }

    private func start(_ script: ShellNode, _ arguments: [String], _ streams: ShellStreams) throws -> Int32 {
        self.arguments = arguments
        do { status = try execute(script, streams) } catch let flow as Flow {
            switch flow {
            case .exit(let code), .returned(let code): status = code
            case .leave, .again: break
            }
        }
        return status
    }

    // MARK: Programmi

    /// Le cartelle del PATH, poi quella dei programmi installati con pip.
    var searchPath: [URL] {
        let packages = PythonTool.packages(files)
        return (value("PATH") ?? "").split(separator: ":").map { url(String($0)) } + [packages, packages.appendingPathComponent("utente")].map { $0.appendingPathComponent("bin") }
    }
    /// Un programma del progetto o installato con pip, cercato come fa la shell.
    private func search(_ name: String) -> URL? {
        guard !name.contains("/"), !name.isEmpty else { return nil }
        return searchPath.lazy.map { $0.appendingPathComponent(name) }.first { self.files.isExecutable($0) && !self.files.isFolder($0) }
    }

    /// Quante shell ci sono sopra: un programma può avviarne altre.
    var depth: Int { level }
    func nest(_ level: Int) { self.level = level }
    var environmentForPrograms: [String: String] { Dictionary(environment + [("PWD", folder.path)], uniquingKeysWith: { $1 }) }

    // MARK: Comandi

    private func step() throws {
        steps += 1
        guard steps < 2_000_000, level < 60 else { throw ShellUnsupported(detail: "un ciclo senza fine") }
        if steps % 256 == 0 { try Cancellation.check() }
    }

    private func tolerating<T>(_ body: () throws -> T) rethrows -> T { tolerance += 1; defer { tolerance -= 1 }; return try body() }

    /// `set -e`: un errore non atteso chiude lo script.
    private func check(_ code: Int32) throws -> Int32 {
        status = code
        if code != 0, exitsOnError, tolerance == 0 { throw Flow.exit(code) }
        return code
    }

    @discardableResult private func execute(_ node: ShellNode, _ streams: ShellStreams) throws -> Int32 {
        try step()
        switch node {
        case .list(let nodes):
            var code: Int32 = 0
            for node in nodes { code = try execute(node, streams) }
            status = code
            return code
        case .simple(let assignments, let words, let redirects): return try check(try simple(assignments, words, redirects, streams))
        case .pipeline(let nodes, let negated):
            if nodes.count == 1 { let code = try tolerating { try execute(nodes[0], streams) }; status = code == 0 ? 1 : 0; return status }
            var input = streams.input, codes: [Int32] = []
            for (index, node) in nodes.enumerated() {
                let isLast = index == nodes.count - 1, output = isLast ? streams.output : ShellOutput()
                let inner = ShellStreams(input: input, output: output, error: streams.error)
                // In zsh l'ultimo comando può cambiare le variabili dello script.
                codes.append(try isZsh && isLast ? tolerating { try execute(node, inner) } : child().inside(node, inner))
                input = ShellInput(output.data)
            }
            let code = watchesPipes ? codes.last { $0 != 0 } ?? 0 : codes.last ?? 0
            if negated { status = code == 0 ? 1 : 0; return status }
            return try check(code)
        case .chain(let first, let rest):
            var code = try tolerating { try execute(first, streams) }
            for (index, item) in rest.enumerated() where (code == 0) == item.isAnd {
                code = index == rest.count - 1 ? try execute(item.node, streams) : try tolerating { try execute(item.node, streams) }
            }
            status = code
            return code
        case .branch(let branches, let otherwise):
            for item in branches where try tolerating({ try execute(item.condition, streams) }) == 0 { return try execute(item.body, streams) }
            status = 0
            return try otherwise.map { try execute($0, streams) } ?? 0
        case .loop(let condition, let until, let body):
            var code: Int32 = 0
            while try (tolerating { try execute(condition, streams) } == 0) != until { guard let next = try turn({ code = try execute(body, streams) }) else { continue }; if next { break } }
            status = code
            return code
        case .each(let name, let words, let body):
            var code: Int32 = 0
            for value in try words.map({ try $0.flatMap { try fields($0, streams) } }) ?? arguments {
                try set(name, [value])
                if let next = try turn({ code = try execute(body, streams) }), next { break }
            }
            status = code
            return code
        case .choice(let subject, let cases):
            let text = try string(subject, streams)
            for item in cases {
                for pattern in item.patterns where ShellPattern(try self.pattern(pattern, streams)).matches(text) { return try execute(item.body, streams) }
            }
            status = 0
            return 0
        case .function(let name, let body): functions[name] = body; status = 0; return 0
        case .subshell(let body): return try check(try child().inside(body, streams))
        case .test(let words): return try check(try conditional(words, streams) ? 0 : 1)
        case .arithmetic(let word): return try check(try arithmetic(try string(word, streams), streams) != 0 ? 0 : 1)
        case .redirected(let body, let redirects):
            guard let (inner, outputs) = try open(redirects, streams) else { return try check(1) }
            defer { close(outputs) }
            return try execute(body, inner)
        }
    }

    /// Un giro di un ciclo: vero se il ciclo finisce qui.
    private func turn(_ body: () throws -> Void) throws -> Bool? {
        try step()
        do { try body(); return nil } catch Flow.leave(let count) { if count > 1 { throw Flow.leave(count - 1) }; return true } catch Flow.again(let count) { if count > 1 { throw Flow.again(count - 1) }; return false }
    }

    private func inside(_ node: ShellNode, _ streams: ShellStreams) throws -> Int32 {
        guard level < 60 else { throw ShellUnsupported(detail: "troppi livelli") }
        do { return try execute(node, streams) } catch let flow as Flow { if case .exit(let code) = flow { return code }; if case .returned(let code) = flow { return code }; return 0 }
    }

    private func open(_ redirects: [ShellRedirect], _ streams: ShellStreams) throws -> (ShellStreams, [ShellOutput])? {
        var result = streams, opened: [ShellOutput] = []
        for item in redirects {
            let target = try string(item.target, streams)
            func assign(_ output: ShellOutput) throws {
                switch item.descriptor {
                case 1: result.output = output
                case 2: result.error = output
                default: throw ShellUnsupported(detail: "il descrittore \(item.descriptor)")
                }
            }
            switch item.kind {
            case .text: result.input = ShellInput(Data(target.utf8))
            case .read:
                guard item.descriptor == 0 else { throw ShellUnsupported(detail: "il descrittore \(item.descriptor)") }
                if target == "/dev/null" { result.input = ShellInput(); continue }
                guard let data = files.read(url(target)) else { streams.error.write("\(name): \(target): No such file or directory\n"); close(opened); return nil }
                result.input = ShellInput(data)
            case .duplicate:
                switch target {
                case "1": try assign(result.output)
                case "2": try assign(result.error)
                case "-": try assign(ShellOutput())
                default: throw ShellUnsupported(detail: ">&\(target)")
                }
            case .write, .append, .both:
                let output = ShellOutput()
                if target == "/dev/stderr" { try assign(result.error); continue }
                if target == "/dev/stdout" { try assign(result.output); continue }
                if target != "/dev/null" {
                    let file = url(target)
                    if item.kind == .append, let old = files.read(file) { output.data = old }
                    guard try files.write(output.data, to: file) else { streams.error.write("\(name): \(target): No such file or directory\n"); close(opened); return nil }
                    output.file = file
                    opened.append(output)
                }
                if item.kind == .both { result.output = output; result.error = output } else { try assign(output) }
            }
        }
        return (result, opened)
    }

    private func close(_ outputs: [ShellOutput]) { for output in outputs { if let file = output.file { _ = try? files.write(output.data, to: file) } } }

    private func simple(_ assignments: [ShellAssignment], _ words: [ShellWord], _ redirects: [ShellRedirect], _ streams: ShellStreams) throws -> Int32 {
        status = words.isEmpty ? 0 : status
        // Le dichiarazioni trattano `a=$b` come un'assegnazione: niente divisione in parole.
        let declares = words.first?.bare.map { ["export", "local", "readonly", "declare", "typeset"].contains($0) } ?? false
        let command = try words.flatMap { word in declares && Self.isAssignment(word) ? [try string(word, streams)] : try fields(word, streams) }
        guard let (inner, outputs) = try open(redirects, streams) else { return 1 }
        defer { close(outputs) }
        guard let first = command.first else {
            for item in assignments { try assign(item, streams) }
            return status
        }
        let rest = Array(command.dropFirst())
        // `NOME=valore comando`: vale solo per quel comando, che lo riceve come esportato.
        var saved: [String: [String]?] = [:]
        let before = exported
        for item in assignments {
            if saved[item.name] == nil { saved[item.name] = .some(variables[item.name]) }
            try assign(item, streams)
            exported.insert(item.name)
        }
        defer { if !saved.isEmpty { exported = before; for (name, value) in saved { variables[name] = value } } }
        if let function = functions[first] { return try call(function, rest, inner, name: first) }
        return try builtin(first, rest, inner)
    }

    private static func isAssignment(_ word: ShellWord) -> Bool {
        guard case .text(let text, false)? = word.parts.first, let equal = text.firstIndex(of: "=") else { return false }
        return text[..<equal].allSatisfy { $0 == "_" || $0.isLetter || $0.isNumber }
    }

    private func call(_ function: ShellNode, _ rest: [String], _ streams: ShellStreams, name: String) throws -> Int32 {
        let old = arguments, oldName = self.name
        arguments = rest
        if isZsh { self.name = name }
        locals.append([:])
        level += 1
        defer {
            level -= 1
            arguments = old
            self.name = oldName
            for (name, value) in locals.removeLast() { variables[name] = value }
        }
        do { return try execute(function, streams) } catch Flow.returned(let code) { return code }
    }

    // MARK: Variabili

    func value(_ name: String) -> String? { variables[name]?.first }
    func url(_ path: String) -> URL { URL(fileURLWithPath: path.hasPrefix("/") ? path : folder.path + "/" + path).standardizedFileURL }
    /// Un comando riceve solo le variabili esportate.
    var environment: [(String, String)] { exported.sorted().compactMap { name in value(name).map { (name, $0) } } }

    private func set(_ name: String, _ values: [String]) throws {
        guard !readOnly.contains(name) else { throw ShellUnsupported(detail: "una variabile di sola lettura") }
        variables[name] = values
    }

    private func assign(_ item: ShellAssignment, _ streams: ShellStreams) throws {
        if isZsh {
            guard !["path", "PATH", "fpath", "argv", "status"].contains(item.name) || item.list == nil && item.name == "PATH" else { throw ShellUnsupported(detail: "la variabile \(item.name) di zsh") }
            if item.list != nil { arrays.insert(item.name) } else if item.index == nil, !item.appends { arrays.remove(item.name) } else if arrays.contains(item.name), item.index == nil { throw ShellUnsupported(detail: "+= di zsh su un elenco") }
        }
        if let list = item.list { try set(item.name, (item.appends ? variables[item.name] ?? [] : []) + (try list.flatMap { try fields($0, streams) })); return }
        let text = try string(item.value, streams)
        var values = variables[item.name] ?? []
        let index = try item.index.map { Int(try arithmetic(try string($0, streams), streams)) - (isZsh ? 1 : 0) } ?? 0
        guard index >= 0, index <= values.count else { throw ShellUnsupported(detail: "un elenco con posizioni vuote") }
        let result = (item.appends && index < values.count ? values[index] : "") + text
        if index < values.count { values[index] = result } else { values.append(result) }
        try set(item.name, values)
    }

    // MARK: Espansione

    /// Un argomento in costruzione: il testo e lo stesso testo come modello per i nomi di file.
    private struct Field { var text = "", pattern = "", isPattern = false }

    func fields(_ word: ShellWord, _ streams: ShellStreams) throws -> [String] {
        var result: [String] = []
        for word in Self.alternatives(word) {
            for field in try split(word, streams) {
                // Il comando `[` non è un modello.
                if isZsh, field.text == "[" { result.append("["); continue }
                if isZsh, field.isPattern, field.pattern.contains("**") { throw ShellUnsupported(detail: "i nomi di file con ** di zsh") }
                let found = field.isPattern ? files.glob(field.pattern, in: folder) : []
                if isZsh, field.isPattern, found.isEmpty { streams.error.write("\(name): no matches found: \(field.text)\n"); throw Flow.exit(1) }
                result += found.isEmpty ? [field.text] : found
            }
        }
        return result
    }

    /// `{a,b}`: solo se è tutto scritto, senza virgolette.
    private static func alternatives(_ word: ShellWord) -> [ShellWord] {
        for (index, part) in word.parts.enumerated() {
            guard case .text(let text, false) = part, let open = text.firstIndex(of: "{"), let close = text[open...].firstIndex(of: "}") else { continue }
            let inner = text[text.index(after: open) ..< close]
            guard inner.contains(","), !inner.contains("{") else { continue }
            return inner.split(separator: ",", omittingEmptySubsequences: false).flatMap { choice -> [ShellWord] in
                var parts = Array(word.parts[..<index])
                parts.append(.text("\(text[..<open])\(choice)\(text[text.index(after: close)...])", quoted: false))
                parts += word.parts[(index + 1)...]
                return alternatives(ShellWord(parts: parts))
            }
        }
        return [word]
    }

    private func split(_ word: ShellWord, _ streams: ShellStreams) throws -> [Field] {
        var done: [Field] = [], current: Field?
        func add(_ text: String, quoted: Bool) {
            var field = current ?? Field()
            field.text += text
            if quoted { field.pattern += ShellPattern.escaped(text) } else { field.pattern += text; if text.contains(where: { "*?[".contains($0) }) { field.isPattern = true } }
            current = field
        }
        func addList(_ values: [String]) {
            for (index, value) in values.enumerated() {
                if index > 0 { if let field = current { done.append(field) }; current = nil }
                add(value, quoted: true)
            }
        }
        let separators = Set((value("IFS") ?? " \t\n").unicodeScalars), blanks = separators.intersection(" \t\n".unicodeScalars)
        func addSplit(_ text: String) {
            var piece = String.UnicodeScalarView(), wasBlank = false
            func finish() { if !piece.isEmpty { add(String(piece), quoted: false); piece = .init() } }
            for c in text.unicodeScalars {
                if blanks.contains(c) {
                    finish()
                    if let field = current { done.append(field); current = nil; wasBlank = true }
                } else if separators.contains(c) {
                    finish()
                    if current != nil || !wasBlank { done.append(current ?? Field()) }
                    current = nil
                    wasBlank = false
                } else { piece.append(c); wasBlank = false }
            }
            finish()
        }
        if isZsh { try checkZsh(word) }
        for (index, part) in word.parts.enumerated() {
            switch part {
            case .text(var text, let quoted):
                if index == 0, !quoted, text == "~" || text.hasPrefix("~/") { text = (value("HOME") ?? "~") + text.dropFirst() }
                add(text, quoted: quoted)
            case .quoted(let inner):
                if current == nil, !inner.contains(where: Self.isList) { current = Field() }
                for part in inner {
                    if case .parameter(let parameter) = part, Self.isList(part) { addList(try list(parameter, streams)) } else { add(try text(of: part, streams), quoted: true) }
                }
            case .parameter(let parameter) where Self.isList(part):
                for (index, value) in try list(parameter, streams).enumerated() { if index > 0, let field = current { done.append(field); current = nil }; addSplit(value) }
            case .parameter(let parameter) where isZsh:
                if parameter.index == nil, !parameter.isLength, parameter.operation.isEmpty, arrays.contains(parameter.name) { addList((variables[parameter.name] ?? []).filter { !$0.isEmpty }) } else {
                    let text = try text(of: part, streams)
                    if !text.isEmpty { add(text, quoted: true) }
                }
            default: addSplit(try text(of: part, streams))
            }
        }
        if let current { done.append(current) }
        return done
    }

    /// Scritture che zsh legge a modo suo.
    private func checkZsh(_ word: ShellWord) throws {
        if case .text(let text, false)? = word.parts.first, text.hasPrefix("="), text.count > 1 { throw ShellUnsupported(detail: "\(text) di zsh") }
        func check(_ parts: [ShellWord.Part]) throws {
            for (index, part) in parts.enumerated() {
                if case .quoted(let inner) = part { try check(inner) }
                guard case .parameter(let item) = part, item.index == nil else { continue }
                if ["status", "argv", "pipestatus", "path", "ZSH_VERSION", "BASH_SOURCE"].contains(item.name) { throw ShellUnsupported(detail: "la variabile \(item.name) di zsh") }
                if index + 1 < parts.count, case .text(let text, _) = parts[index + 1], text.hasPrefix("[") || text.hasPrefix(":") && text.dropFirst().first.map { "htreaAlu".contains($0) } ?? false { throw ShellUnsupported(detail: "$\(item.name)\(text) di zsh") }
            }
        }
        try check(word.parts)
    }

    private static func isList(_ part: ShellWord.Part) -> Bool {
        guard case .parameter(let item) = part, !item.isLength else { return false }
        if case .all? = item.index { return true }
        return item.name == "@"
    }

    private func list(_ item: ShellWord.Parameter, _ streams: ShellStreams) throws -> [String] {
        let values = item.name == "@" ? arguments : variables[item.name] ?? []
        switch item.operation {
        case "": return values
        case ":":
            let start = Int(try arithmetic(try string(item.argument, streams), streams)), shifted = item.name == "@" ? max(0, start - 1) : start
            guard start >= 0 else { throw ShellUnsupported(detail: "${…: -n}") }
            let rest = Array(values.dropFirst(shifted))
            return try item.second.map { Array(rest.prefix(Int(try arithmetic(try string($0, streams), streams)))) } ?? rest
        case "+", ":+": return values.isEmpty ? [] : try fields(ShellWord(parts: [.quoted(item.argument.parts)]), streams)
        case "-", ":-": return values.isEmpty ? try fields(item.argument, streams) : values
        default: return try values.map { try apply(item, to: $0, streams) }
        }
    }

    /// Il testo di una parola senza dividerla, come nelle assegnazioni.
    func string(_ word: ShellWord, _ streams: ShellStreams) throws -> String {
        var out = ""
        if isZsh { try checkZsh(word) }
        for (index, part) in word.parts.enumerated() {
            if index == 0, case .text(let text, false) = part, text == "~" || text.hasPrefix("~/") { out += (value("HOME") ?? "~") + text.dropFirst(); continue }
            if case .quoted(let inner) = part { for part in inner { out += try text(of: part, streams) } } else { out += try text(of: part, streams) }
        }
        return out
    }

    private func pattern(_ word: ShellWord, _ streams: ShellStreams) throws -> String {
        try word.parts.map { part in
            if case .quoted(let inner) = part { return ShellPattern.escaped(try inner.map { try text(of: $0, streams) }.joined()) }
            if case .text(let text, true) = part { return ShellPattern.escaped(text) }
            return try text(of: part, streams)
        }.joined()
    }

    private func text(of part: ShellWord.Part, _ streams: ShellStreams) throws -> String {
        switch part {
        case .text(let text, _): return text
        case .quoted(let inner): return try inner.map { try text(of: $0, streams) }.joined()
        case .arithmetic(let inner): return String(try arithmetic(try inner.map { try text(of: $0, streams) }.joined(), streams))
        case .command(let node):
            let output = ShellOutput(), shell = child()
            shell.tolerance = tolerance
            status = try shell.inside(node, ShellStreams(input: streams.input, output: output, error: streams.error))
            var data = output.data
            while data.last == 10 { data.removeLast() }
            return String(decoding: data, as: UTF8.self)
        case .parameter(let item):
            if Self.isList(part) { return try list(item, streams).joined(separator: " ") }
            return try parameter(item, streams)
        }
    }

    private func parameter(_ item: ShellWord.Parameter, _ streams: ShellStreams) throws -> String {
        var found: String?
        switch item.name {
        case "?": found = String(status)
        case "#": found = String(arguments.count)
        case "*", "@": found = arguments.joined(separator: value("IFS").map { String($0.prefix(1)) } ?? " ")
        case "$": found = "1"
        case "-": found = exitsOnError ? "e" : ""
        case "!": found = nil
        case "0": found = name
        default:
            if let position = Int(item.name) { found = position <= arguments.count ? arguments[position - 1] : nil } else if let index = item.index {
                let values = variables[item.name] ?? []
                switch index {
                case .all, .joined: if item.isLength { return String(values.count) }; found = values.isEmpty ? nil : values.joined(separator: " ")
                case .at(let word):
                    let position = Int(try arithmetic(try string(word, streams), streams)), real = position < 0 ? values.count + position : isZsh ? position - 1 : position
                    found = values.indices.contains(real) ? values[real] : nil
                }
            } else if isZsh, arrays.contains(item.name) {
                let values = variables[item.name] ?? []
                if item.isLength { return String(values.count) }
                guard item.operation.isEmpty else { throw ShellUnsupported(detail: "${\(item.name)\(item.operation)…} di zsh su un elenco") }
                found = values.joined(separator: " ")
            } else { found = variables[item.name]?.first }
        }
        if item.isLength { return String((item.name == "@" || item.name == "*" ? arguments.count : found?.count) ?? 0) }
        let isEmpty = found?.isEmpty ?? true
        switch item.operation {
        case ":-": return isEmpty ? try string(item.argument, streams) : found!
        case "-": return try found ?? string(item.argument, streams)
        case ":=", "=":
            if let found, item.operation == "=" || !isEmpty { return found }
            let text = try string(item.argument, streams)
            try set(item.name, [text])
            return text
        case ":+": return isEmpty ? "" : try string(item.argument, streams)
        case "+": return found == nil ? "" : try string(item.argument, streams)
        case ":?", "?":
            if let found, item.operation == "?" || !isEmpty { return found }
            let text = try string(item.argument, streams)
            streams.error.write("\(name): \(item.name): \(text.isEmpty ? "parameter null or not set" : text)\n")
            throw Flow.exit(127)
        default: break
        }
        if found == nil, refusesUnset, item.name != "!" {
            streams.error.write("\(name): \(item.name): unbound variable\n")
            throw Flow.exit(127)
        }
        if found == nil, item.operation.isEmpty { files.undefined.insert(item.name) }
        return try item.operation.isEmpty ? found ?? "" : apply(item, to: found ?? "", streams)
    }

    private func apply(_ item: ShellWord.Parameter, to text: String, _ streams: ShellStreams) throws -> String {
        let pattern = item.operation == ":" ? "" : try self.pattern(item.argument, streams)
        func replacement() throws -> String { try item.second.map { try string($0, streams) } ?? "" }
        switch item.operation {
        case "#", "##": return ShellPattern(pattern, anchoredEnd: false, longest: item.operation == "##").range(in: text).map { String(text[$0.upperBound...]) } ?? text
        case "%", "%%":
            // Il testo tolto va dalla fine: si prova da ogni punto di partenza.
            let starts = Array(text.indices) + [text.endIndex], whole = ShellPattern(pattern)
            let found = item.operation == "%%" ? starts.first { whole.matches(String(text[$0...])) } : starts.last { whole.matches(String(text[$0...])) }
            return found.map { String(text[..<$0]) } ?? text
        case "/", "//", "/#", "/%":
            guard !pattern.isEmpty else { return text }
            let search = ShellPattern(pattern, anchoredStart: item.operation == "/#", anchoredEnd: item.operation == "/%"), new = try replacement()
            var out = "", rest = text.startIndex
            while let range = search.range(in: text, from: rest), !range.isEmpty {
                out += text[rest ..< range.lowerBound] + new
                rest = range.upperBound
                if item.operation != "//" || rest == text.endIndex { break }
            }
            return out + text[rest...]
        case ":" where isZsh && item.argument.bare?.first?.isLetter ?? false:
            var out = text
            for letter in ([item.argument] + (item.second.map { [$0] } ?? [])).flatMap({ ($0.bare ?? "?").components(separatedBy: ":") }) {
                let path = out as NSString
                switch letter {
                case "h": out = path.contains("/") ? path.deletingLastPathComponent : "."
                case "t": out = path.lastPathComponent
                case "r": out = path.deletingPathExtension
                case "e": out = path.pathExtension
                case "a", "A": out = url(out).path
                case "l": out = out.lowercased()
                case "u": out = out.uppercased()
                default: throw ShellUnsupported(detail: "${\(item.name):\(letter)} di zsh")
                }
            }
            return out
        case ":":
            var start = Int(try arithmetic(try string(item.argument, streams), streams))
            if start < 0 { start = max(0, text.count + start) }
            let rest = text.dropFirst(start)
            guard let second = item.second else { return String(rest) }
            let length = Int(try arithmetic(try string(second, streams), streams))
            return String(length < 0 ? rest.dropLast(-length) : rest.prefix(length))
        default: throw ShellUnsupported(detail: "${\(item.name)\(item.operation)…}")
        }
    }

    // MARK: Aritmetica

    private func arithmetic(_ text: String, _ streams: ShellStreams) throws -> Int64 {
        var parser = ShellArithmetic(text) { [self] name in
            guard let text = value(name)?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return 0 }
            guard let number = ShellArithmetic.number(text) else { throw ShellUnsupported(detail: "l'espressione \(text)") }
            return number
        } set: { [self] in try set($0, [String($1)]) }
        return try parser.evaluate()
    }

    // MARK: [ ] e [[ ]]

    private func conditional(_ words: [ShellWord], _ streams: ShellStreams) throws -> Bool {
        var position = 0
        func bare(_ offset: Int = 0) -> String? { position + offset < words.count ? words[position + offset].bare : nil }
        func or() throws -> Bool { var result = try and(); while bare() == "||" { position += 1; let next = try and(); result = result || next }; return result }
        func and() throws -> Bool { var result = try one(); while bare() == "&&" { position += 1; let next = try one(); result = result && next }; return result }
        func one() throws -> Bool {
            guard position < words.count else { throw ShellUnsupported(detail: "[[ … ]]") }
            if bare() == "!" { position += 1; return try !one() }
            if bare() == "(" { position += 1; let result = try or(); guard bare() == ")" else { throw ShellUnsupported(detail: "[[ … ]]") }; position += 1; return result }
            if let flag = bare(), flag.hasPrefix("-"), flag.count == 2, position + 1 < words.count, !["==", "=", "!="].contains(bare(1) ?? "") {
                position += 2
                return try unary(flag, try string(words[position - 1], streams))
            }
            let left = try string(words[position], streams)
            position += 1
            guard let symbol = bare(), !["&&", "||", ")"].contains(symbol) else { return !left.isEmpty }
            guard position + 1 < words.count else { throw ShellUnsupported(detail: "[[ … ]]") }
            position += 2
            let right = words[position - 1]
            switch symbol {
            case "==", "=": return ShellPattern(try pattern(right, streams)).matches(left)
            case "!=": return !ShellPattern(try pattern(right, streams)).matches(left)
            case "=~":
                guard let regex = try? NSRegularExpression(pattern: try ShellRegex.extended(try string(right, streams))) else { throw ShellUnsupported(detail: "un'espressione regolare") }
                let match = regex.firstMatch(in: left, range: NSRange(left.startIndex..., in: left))
                variables["BASH_REMATCH"] = match.map { match in (0 ..< match.numberOfRanges).map { Range(match.range(at: $0), in: left).map { String(left[$0]) } ?? "" } }
                if isZsh { let found = variables.removeValue(forKey: "BASH_REMATCH"); if let found { variables["MATCH"] = [found[0]]; variables["match"] = Array(found.dropFirst()); arrays.insert("match") } }
                return match != nil
            case "<": return left < (try string(right, streams))
            case ">": return left > (try string(right, streams))
            default: return try binary(left, symbol, try string(right, streams))
            }
        }
        let result = try or()
        guard position == words.count else { throw ShellUnsupported(detail: "[[ … ]]") }
        return result
    }

    private func unary(_ flag: String, _ value: String) throws -> Bool {
        let file = url(value)
        switch flag {
        case "-n": return !value.isEmpty
        case "-z": return value.isEmpty
        case "-e", "-a": return !value.isEmpty && files.exists(file)
        case "-f": return !value.isEmpty && files.exists(file) && !files.isFolder(file)
        case "-d": return !value.isEmpty && files.isFolder(file)
        case "-s": return !value.isEmpty && (files.isFolder(file) || !(files.read(file) ?? Data()).isEmpty)
        case "-r", "-w": return !value.isEmpty && files.exists(file)
        case "-x": return !value.isEmpty && files.isExecutable(file)
        case "-L", "-h": return !value.isEmpty && files.isLink(file)
        case "-v": return variables[value] != nil
        case "-t": return false
        default: throw ShellUnsupported(detail: "test \(flag)")
        }
    }

    private func binary(_ left: String, _ symbol: String, _ right: String) throws -> Bool {
        switch symbol {
        case "=", "==": return left == right
        case "!=": return left != right
        case "-nt": return files.date(url(left)) ?? .distantPast > files.date(url(right)) ?? .distantPast
        case "-ot": return files.date(url(left)) ?? .distantPast < files.date(url(right)) ?? .distantPast
        default:
            guard let compare: (Int64, Int64) -> Bool = ["-eq": (==), "-ne": (!=), "-lt": (<), "-le": (<=), "-gt": (>), "-ge": (>=)][symbol] else { throw ShellUnsupported(detail: "test \(symbol)") }
            guard let a = Int64(left.trimmingCharacters(in: .whitespaces)), let b = Int64(right.trimmingCharacters(in: .whitespaces)) else { throw ShellUnsupported(detail: "un confronto tra numeri con \(left) e \(right)") }
            return compare(a, b)
        }
    }

    private func test(_ words: [String]) throws -> Bool {
        var position = 0
        func or() throws -> Bool { var result = try and(); while position < words.count, words[position] == "-o" { position += 1; let next = try and(); result = result || next }; return result }
        func and() throws -> Bool { var result = try one(); while position < words.count, words[position] == "-a" { position += 1; let next = try one(); result = result && next }; return result }
        func one() throws -> Bool {
            let left = words.count - position
            guard left > 0 else { throw ShellUnsupported(detail: "test") }
            if left >= 3, ["=", "==", "!=", "-eq", "-ne", "-lt", "-le", "-gt", "-ge", "-nt", "-ot"].contains(words[position + 1]) { position += 3; return try binary(words[position - 3], words[position - 2], words[position - 1]) }
            if words[position] == "!", left > 1 { position += 1; return try !one() }
            if left >= 2, words[position].hasPrefix("-"), words[position].count == 2 { position += 2; return try unary(words[position - 2], words[position - 1]) }
            position += 1
            return !words[position - 1].isEmpty
        }
        if words.isEmpty { return false }
        let result = try or()
        guard position == words.count else { throw ShellUnsupported(detail: "test") }
        return result
    }

    // MARK: Comandi interni

    static let builtins: Set<String> = [":", "true", "false", "echo", "printf", "cd", "pwd", "export", "unset", "readonly", "local", "declare", "typeset", "shift", "set", "exit", "return", "break", "continue", "test", "[",
                                        "read", "source", ".", "command", "which", "type", "hash", "exec", "env", "sh", "bash", "/bin/sh", "/bin/bash", "/usr/bin/env", "/usr/bin/xcrun", "sleep", "umask", "shopt", "eval", "xcrun", "zsh", "/bin/zsh", "setopt"]

    private func builtin(_ name: String, _ rest: [String], _ streams: ShellStreams) throws -> Int32 {
        func count() throws -> Int { guard let first = rest.first else { return 1 }; guard let number = Int(first), number > 0 else { throw ShellUnsupported(detail: name) }; return number }
        switch name {
        case ":", "true", "umask", "hash", "sleep": return 0
        case "false": return 1
        case "echo":
            var words = rest[...], newline = true, escapes = isZsh
            while let first = words.first, first == "-n" || first == "-e" || first == "-ne" || first == "-en" || first == "-E" { if first.contains("n") { newline = false }; if first.contains("e") { escapes = true }; if first == "-E" { escapes = false }; words.removeFirst() }
            let text = words.joined(separator: " ")
            streams.output.write((escapes ? ShellTools.unescape(text) : text) + (newline ? "\n" : ""))
            return 0
        case "printf": return try ShellTools.printf(rest, streams)
        case "cd":
            let words = rest.filter { $0 != "-P" && $0 != "-L" && $0 != "--" }, path = words.first ?? value("HOME") ?? "/"
            let target = path == "-" ? URL(fileURLWithPath: value("OLDPWD") ?? folder.path) : url(path)
            guard files.isFolder(target) else { streams.error.write("\(self.name): cd: \(path): No such file or directory\n"); return 1 }
            variables["OLDPWD"] = [folder.path]
            folder = target
            variables["PWD"] = [target.path]
            return 0
        case "pwd": streams.output.write(folder.path + "\n"); return 0
        case "export", "readonly", "local", "declare", "typeset":
            for word in rest {
                if word.hasPrefix("-"), word != "-" { guard ["-x", "-r", "-g", "-a"].contains(word) else { throw ShellUnsupported(detail: "\(name) \(word)") }; continue }
                let parts = word.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                if name == "local" || (name != "export" && name != "readonly" && !locals.isEmpty && !rest.contains("-g")) {
                    guard !locals.isEmpty else { throw ShellUnsupported(detail: "local") }
                    if locals[locals.count - 1][parts[0]] == nil { locals[locals.count - 1][parts[0]] = .some(variables[parts[0]]) }
                    if parts.count == 1 { variables[parts[0]] = nil }
                }
                if parts.count > 1 { try set(parts[0], [parts[1]]) }
                if name == "export" || rest.contains("-x") { exported.insert(parts[0]) }
                if name == "readonly" || rest.contains("-r") { readOnly.insert(parts[0]) }
            }
            // `local a=$(falso)` riesce comunque, come nella shell.
            return 0
        case "unset":
            for word in rest where word != "-v" { if word == "-f" { throw ShellUnsupported(detail: "unset -f") }; variables[word] = nil; exported.remove(word); functions[word] = nil }
            return 0
        case "shift":
            let number = try count()
            guard number <= arguments.count else { return 1 }
            arguments.removeFirst(number)
            return 0
        case "set": try set(options: rest); return 0
        case "shopt": throw ShellUnsupported(detail: "shopt")
        case "exit": throw Flow.exit(try rest.first.map { guard let code = Int32($0) else { throw ShellUnsupported(detail: "exit \($0)") }; return code & 255 } ?? status)
        case "return": throw Flow.returned(try rest.first.map { guard let code = Int32($0) else { throw ShellUnsupported(detail: "return \($0)") }; return code & 255 } ?? status)
        case "break": throw Flow.leave(try count())
        case "continue": throw Flow.again(try count())
        case "test": return try test(rest) ? 0 : 1
        case "[":
            guard rest.last == "]" else { throw ShellUnsupported(detail: "[ senza ]") }
            return try test(rest.dropLast()) ? 0 : 1
        case "read": return try read(rest, streams)
        case "source", ".":
            guard let path = rest.first else { return 2 }
            guard let data = files.read(url(path)) else { streams.error.write("\(self.name): \(path): No such file or directory\n"); return 1 }
            let old = arguments
            if rest.count > 1 { arguments = Array(rest.dropFirst()) }
            defer { arguments = old }
            level += 1
            defer { level -= 1 }
            do { return try execute(try ShellParser.parse(String(decoding: data, as: UTF8.self)), streams) } catch Flow.returned(let code) { return code }
        case "eval": return try execute(try ShellParser.parse(rest.joined(separator: " ")), streams)
        case "exec":
            guard !rest.isEmpty else { throw ShellUnsupported(detail: "exec con reindirizzamenti") }
            throw Flow.exit(try child().command(rest, streams))
        case "command", "which", "type":
            if name == "command", let first = rest.first, !first.hasPrefix("-") { return try builtin(first, Array(rest.dropFirst()), streams) }
            var code: Int32 = 0
            for word in rest where !word.hasPrefix("-") {
                if let place = try place(word) { streams.output.write(name == "type" ? "\(word) is \(place)\n" : place + "\n") } else {
                    if name == "type" { streams.error.write("\(self.name): type: \(word): not found\n") }
                    code = 1
                }
            }
            return code
        case "env", "/usr/bin/env":
            if rest.isEmpty { for (name, value) in environment { streams.output.write("\(name)=\(value)\n") }; return 0 }
            let shell = child()
            var words = rest[...]
            while let first = words.first, let equal = first.firstIndex(of: "="), !first.hasPrefix("-") { shell.variables[String(first[..<equal])] = [String(first[first.index(after: equal)...])]; shell.exported.insert(String(first[..<equal])); words.removeFirst() }
            return try shell.command(Array(words), streams)
        case "xcrun", "/usr/bin/xcrun":
            if let compiler = files.compiler { return try compile(compiler, name, rest, streams) }
            // Serve soltanto a dire dove sono gli strumenti di Apple, che qui non ci sono.
            guard rest.contains("--show-sdk-path"), let sdk = value("SDKROOT") else { throw ShellUnsupported(detail: "xcrun \(rest.first { !$0.hasPrefix("-") } ?? "")") }
            streams.output.write(sdk + "\n")
            return 0
        case "setopt":
            guard isZsh else { throw ShellUnsupported(detail: "setopt") }
            let known = ["errexit": "-e", "nounset": "-u"]
            for word in rest {
                let option = word.lowercased().replacingOccurrences(of: "_", with: "")
                if option == "pipefail" { watchesPipes = true } else if let flag = known[option] { try set(options: [flag]) } else { throw ShellUnsupported(detail: "setopt \(word)") }
            }
            return 0
        case "sh", "bash", "/bin/sh", "/bin/bash", "zsh", "/bin/zsh":
            var words = rest[...]
            let shell = child()
            (shell.isZsh, shell.arrays) = (name.hasSuffix("zsh"), [])
            // Uno script figlio vede solo le variabili esportate.
            shell.variables = Dictionary(uniqueKeysWithValues: environment.map { ($0, [$1]) })
            (shell.functions, shell.exitsOnError, shell.refusesUnset, shell.watchesPipes, shell.tolerance) = ([:], false, false, false, 0)
            shell.variables["PWD"] = [folder.path]
            while let first = words.first, first.hasPrefix("-"), first != "-c" { words.removeFirst(); try shell.set(options: [first]) }
            if words.first == "-c" {
                guard words.count > 1 else { return 2 }
                if words.count > 2 { shell.name = words[words.startIndex + 2] }
                return try shell.run(try ShellParser.parse(words[words.startIndex + 1]), arguments: Array(words.dropFirst(3)), streams: streams)
            }
            guard let path = words.first else { return try shell.run(try ShellParser.parse(String(decoding: streams.input.readAll(), as: UTF8.self)), streams: streams) }
            return try shell.script(path, Array(words.dropFirst()), streams)
        default: return try external(name, rest, streams)
        }
    }

    /// Un comando avviato da un altro, come fanno `find -exec` e `xargs`.
    func child(_ words: [String], _ streams: ShellStreams) throws -> Int32 { try DeepStack.run { try self.child().command(words, streams) } }

    private func command(_ words: [String], _ streams: ShellStreams) throws -> Int32 {
        guard let first = words.first else { return 0 }
        do { return try builtin(first, Array(words.dropFirst()), streams) } catch Flow.exit(let code) { return code }
    }

    /// Dove si trova un comando: nel progetto, tra quelli scritti qui, oppure da nessuna parte.
    private func place(_ name: String) throws -> String? {
        if name.contains("/") { return files.isExecutable(url(name)) || ShellTools.isKnown(name) ? name : nil }
        if functions[name] != nil || (Self.builtins.contains(name) && name != "xcrun") { return name }
        if ShellTools.isKnown(name) || files.rust != nil && RustCommands.names.contains(name) || files.compiler != nil && CompilerCommands.names.contains(name) { return "/usr/bin/\(name)" }
        if let found = search(name) { return found.path }
        // Senza un controllo di stile l'app è la stessa. Per gli altri, dire che mancano cambierebbe il risultato.
        guard ShellTools.isHarmless(name) else { throw ShellUnsupported(detail: "il comando \(name)") }
        return nil
    }

    private func external(_ name: String, _ rest: [String], _ streams: ShellStreams) throws -> Int32 {
        if let rust = files.rust, RustCommands.names.contains((name as NSString).lastPathComponent) { return try rust.run((name as NSString).lastPathComponent, rest, self, streams) }
        if let compiler = files.compiler, CompilerCommands.isKnown(name), !["uname", "xcrun"].contains((name as NSString).lastPathComponent) { return try compile(compiler, name, rest, streams) }
        if let code = try ShellTools.run(name, rest, self, streams) { return code }
        // Uno script del progetto, riconosciuto dalla prima riga.
        if name.contains("/"), files.locate(url(name)).map(ProjectPaths.isDirectory) == false { return try child().script(name, rest, streams, isCommand: true) }
        if name.contains("/"), !files.exists(url(name)) { streams.error.write("\(self.name): \(name): No such file or directory\n"); return 127 }
        if let found = search(name) { return try child().script(found.path, rest, streams, isCommand: true) }
        // Uno strumento che si installa a parte, o uno di Apple: non si può sapere che cosa avrebbe fatto.
        throw ShellUnsupported(detail: "il comando \((name as NSString).lastPathComponent)")
    }

    private func compile(_ compiler: CompilerCommands, _ name: String, _ rest: [String], _ streams: ShellStreams) throws -> Int32 {
        try Cancellation.check()
        // Per il Mac manca l'SDK: compilare per l'iPhone al suo posto darebbe un risultato sbagliato.
        if zip(rest, rest.dropFirst()).contains(where: { ["--sdk", "-sdk"].contains($0) && $1.hasPrefix("macosx") }) { throw ShellUnsupported(detail: "\((name as NSString).lastPathComponent) per il Mac") }
        let answer = compiler.run([name] + rest, folder: folder)
        streams.output.write(answer.output)
        streams.error.write(answer.error)
        return answer.code
    }

    private func script(_ path: String, _ rest: [String], _ streams: ShellStreams, isCommand: Bool = false) throws -> Int32 {
        guard let data = files.read(url(path)) else { streams.error.write("\(name): \(path): No such file or directory\n"); return 127 }
        if isCommand, ProgramRunner.isProgram(data) { return try ProgramTool.run(path, rest, self, streams) }
        let text = String(decoding: data, as: UTF8.self)
        // Se il percorso di Python è lungo, pip passa da sh: `#!/bin/sh`, poi una riga `'''exec' …` che per Python è un testo.
        if text.hasPrefix("#!"), text.prefix(while: { $0 != "\n" }).contains("python") || text.hasPrefix("#!/bin/sh\n'''exec'") {
            let venv = PythonTool.environment(of: url(path), files)
            // Al posto di `python3` in un ambiente virtuale c'è un file con questa sola riga.
            if text.hasPrefix("#!odk-python") { return try PythonTool.run(rest, self, streams, venv: venv) }
            return try venv.map { try PythonTool.run([path] + rest, self, streams, venv: $0) } ?? PythonTool.run([path] + rest, self, streams)
        }
        if text.hasPrefix("#!"), !Self.isShell(text) { throw ShellUnsupported(detail: "uno script in un altro linguaggio (\((path as NSString).lastPathComponent))") }
        if isCommand, !text.hasPrefix("#!"), data.prefix(4096).contains(0) { throw ShellUnsupported(detail: "il programma \((path as NSString).lastPathComponent)") }
        variables = Dictionary(uniqueKeysWithValues: environment.map { ($0, [$1]) })
        variables["PWD"] = [folder.path]
        if text.hasPrefix("#!") { isZsh = text.prefix { $0 != "\n" }.contains("zsh"); arrays = [] }
        if isCommand { (functions, exitsOnError, refusesUnset, watchesPipes, tolerance) = ([:], false, false, false, 0) }
        name = path
        for option in text.hasPrefix("#!") ? text.prefix(while: { $0 != "\n" }).split(separator: " ").dropFirst().map(String.init).filter({ $0.hasPrefix("-") }) : [] { try set(options: [option]) }
        return try run(try ShellParser.parse(text), arguments: rest, streams: streams)
    }

    static func isShell(_ text: String) -> Bool {
        let line = text.prefix { $0 != "\n" }
        return ["/sh", "/bash", "/zsh", " sh", " bash", " zsh"].contains { line.contains($0) }
    }

    private func set(options: [String]) throws {
        var words = options[...]
        while let word = words.first {
            words.removeFirst()
            if word == "--" { arguments = Array(words); return }
            guard word.hasPrefix("-") || word.hasPrefix("+"), word.count > 1 else { arguments = [word] + words; return }
            let isOn = word.hasPrefix("-")
            for flag in word.dropFirst() {
                switch flag {
                case "e": exitsOnError = isOn
                case "u": refusesUnset = isOn
                case "x", "v", "h", "l", "E": break
                case "o":
                    switch words.popFirst() {
                    case "errexit": exitsOnError = isOn
                    case "nounset": refusesUnset = isOn
                    case "pipefail": watchesPipes = isOn
                    case "xtrace", "verbose", "posix": break
                    case let other: throw ShellUnsupported(detail: "set -o \(other ?? "")")
                    }
                default: throw ShellUnsupported(detail: "set \(word)")
                }
            }
        }
    }

    private func read(_ rest: [String], _ streams: ShellStreams) throws -> Int32 {
        var names: [String] = [], raw = false
        for word in rest { if word == "-r" { raw = true } else if word.hasPrefix("-") { throw ShellUnsupported(detail: "read \(word)") } else { names.append(word) } }
        guard let line = streams.input.readLine() else { for name in names.isEmpty ? ["REPLY"] : names { try set(name, [""]) }; return 1 }
        let text = raw ? line.text : line.text.replacingOccurrences(of: "\\", with: "")
        if names.isEmpty { try set("REPLY", [text]); return line.complete ? 0 : 1 }
        let separators = value("IFS") ?? " \t\n", blanks = CharacterSet(charactersIn: separators).intersection(.whitespacesAndNewlines), all = CharacterSet(charactersIn: separators)
        var left = text.trimmingCharacters(in: blanks)[...]
        for (index, name) in names.enumerated() {
            if index == names.count - 1 { try set(name, [String(left)]); break }
            let end = left.unicodeScalars.firstIndex(where: all.contains) ?? left.endIndex
            try set(name, [String(left[..<end])])
            left = left[end...]
            var used = false
            while let c = left.unicodeScalars.first, blanks.contains(c) || (!used && all.contains(c)) { if !blanks.contains(c) { used = true }; left = left[left.unicodeScalars.index(after: left.startIndex)...] }
        }
        return line.complete ? 0 : 1
    }
}

/// `$(( … ))`: numeri interi, variabili, assegnazioni.
struct ShellArithmetic {
    private let text: [Character]
    private var position = 0
    private let get: (String) throws -> Int64
    private let set: (String, Int64) throws -> Void

    init(_ text: String, get: @escaping (String) throws -> Int64, set: @escaping (String, Int64) throws -> Void) { self.text = Array(text); self.get = get; self.set = set }

    static func number(_ text: String) -> Int64? {
        if text.hasPrefix("0x") || text.hasPrefix("0X") { return Int64(text.dropFirst(2), radix: 16) }
        if text.count > 1, text.hasPrefix("0") { return Int64(text, radix: 8) }
        return Int64(text)
    }

    mutating func evaluate() throws -> Int64 {
        skip()
        guard position < text.count else { return 0 }
        let value = try ternary()
        skip()
        guard position == text.count else { throw ShellUnsupported(detail: "l'espressione \(String(text))") }
        return value
    }

    private mutating func skip() { while position < text.count, text[position].isWhitespace { position += 1 } }
    private mutating func take(_ symbol: String, notBefore: String = "") -> Bool {
        skip()
        let all = Array(symbol), end = position + all.count
        guard end <= text.count, Array(text[position ..< end]) == all, end == text.count || !notBefore.contains(text[end]) else { return false }
        position = end
        return true
    }

    private mutating func ternary() throws -> Int64 {
        let condition = try level(0)
        guard take("?") else { return condition }
        let yes = try ternary()
        guard take(":") else { throw ShellUnsupported(detail: "l'espressione \(String(text))") }
        let no = try ternary()
        return condition != 0 ? yes : no
    }

    private static let levels: [[(symbol: String, notBefore: String)]] = [
        [("||", "")], [("&&", "")], [("|", "|=")], [("^", "=")], [("&", "&=")], [("==", ""), ("!=", "")], [("<=", ""), (">=", ""), ("<", "<"), (">", ">")], [("<<", "="), (">>", "=")], [("+", "+="), ("-", "-=")], [("*", "*="), ("/", "="), ("%", "=")],
    ]

    private mutating func level(_ index: Int) throws -> Int64 {
        guard index < Self.levels.count else { return try unary() }
        var left = try level(index + 1)
        search: while true {
            for item in Self.levels[index] where take(item.symbol, notBefore: item.notBefore) {
                let right = try level(index + 1)
                switch item.symbol {
                case "||": left = left != 0 || right != 0 ? 1 : 0
                case "&&": left = left != 0 && right != 0 ? 1 : 0
                case "|": left |= right
                case "^": left ^= right
                case "&": left &= right
                case "==": left = left == right ? 1 : 0
                case "!=": left = left != right ? 1 : 0
                case "<=": left = left <= right ? 1 : 0
                case ">=": left = left >= right ? 1 : 0
                case "<": left = left < right ? 1 : 0
                case ">": left = left > right ? 1 : 0
                case "<<": left <<= right
                case ">>": left >>= right
                case "+": left &+= right
                case "-": left &-= right
                case "*": left &*= right
                default:
                    guard right != 0 else { throw ShellUnsupported(detail: "una divisione per zero") }
                    left = item.symbol == "/" ? left / right : left % right
                }
                continue search
            }
            return left
        }
    }

    private mutating func unary() throws -> Int64 {
        if take("!", notBefore: "=") { return try unary() == 0 ? 1 : 0 }
        if take("~") { return ~(try unary()) }
        for (symbol, change) in [("++", Int64(1)), ("--", Int64(-1))] where take(symbol) { let name = try self.name(), value = try get(name) + change; try set(name, value); return value }
        if take("-") { return -(try unary()) }
        if take("+") { return try unary() }
        if take("(") { let value = try ternary(); guard take(")") else { throw ShellUnsupported(detail: "l'espressione \(String(text))") }; return value }
        skip()
        guard position < text.count else { throw ShellUnsupported(detail: "l'espressione \(String(text))") }
        if text[position].isNumber {
            let start = position
            while position < text.count, text[position].isLetter || text[position].isNumber { position += 1 }
            guard let value = Self.number(String(text[start ..< position])) else { throw ShellUnsupported(detail: "l'espressione \(String(text))") }
            return value
        }
        let name = try self.name()
        for (symbol, change) in [("++", Int64(1)), ("--", Int64(-1))] where take(symbol) { let value = try get(name); try set(name, value + change); return value }
        for symbol in ["+=", "-=", "*=", "/=", "%="] where take(symbol) {
            let right = try ternary(), left = try get(name)
            guard right != 0 || !["/=", "%="].contains(symbol) else { throw ShellUnsupported(detail: "una divisione per zero") }
            let value = symbol == "+=" ? left + right : symbol == "-=" ? left - right : symbol == "*=" ? left * right : symbol == "/=" ? left / right : left % right
            try set(name, value)
            return value
        }
        if take("=", notBefore: "=") { let value = try ternary(); try set(name, value); return value }
        return try get(name)
    }

    private mutating func name() throws -> String {
        skip()
        let start = position
        while position < text.count, text[position] == "_" || text[position].isLetter || text[position].isNumber { position += 1 }
        guard position > start else { throw ShellUnsupported(detail: "l'espressione \(String(text))") }
        return String(text[start ..< position])
    }
}
