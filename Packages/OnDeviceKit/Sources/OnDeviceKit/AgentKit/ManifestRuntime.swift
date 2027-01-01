import Foundation

/// Esegue un Package.swift già letto. Non tocca niente fuori dal manifest: di file può solo chiedere se esistono, e solo nella
/// cartella del pacchetto. Le variabili d'ambiente risultano tutte assenti, come su un computer appena installato.
final class ManifestRuntime {
    private enum Flow { case normal, exit(ManifestValue), stop, next, fallThrough }
    private struct Raised: Error { let value: ManifestValue }

    /// Limiti per un manifest che non finirebbe mai o che riempirebbe la memoria.
    private static let maxSteps = 5_000_000, maxCalls = 250, maxItems = 1_000_000

    private let host: ManifestHost
    private let root = ManifestScope(parent: nil)
    private var types: [String: [ManifestType]] = [:]
    private var order: [String] = []
    private var statics: [String: ManifestValue] = [:]
    /// Le funzioni in esecuzione, dall'esterno all'interno.
    private var running: [ManifestFunction] = []
    private var steps = 0, calls = 0, line = 1
    private var package: ManifestNode?

    private init(host: ManifestHost) { self.host = host }

    /// L'ultimo `Package(…)` creato, come fa SwiftPM.
    static func package(from statements: [ManifestStatement], host: ManifestHost) throws -> ManifestNode {
        let runtime = ManifestRuntime(host: host)
        // Le funzioni salvate nelle variabili tengono in vita l'ambiente che le contiene.
        defer { runtime.root.variables = [:]; runtime.statics = [:] }
        do { _ = try runtime.run(statements, in: runtime.root) } catch is Raised { throw runtime.fail("il manifest si ferma con un errore") }
        guard let package = runtime.package else { throw PackageManifestError.unreadable("non crea nessun Package") }
        return package
    }

    private func fail(_ detail: String) -> PackageManifestError { .unreadable("riga \(line): \(detail)") }
    private func unknown(_ detail: String) -> ManifestValue { .unknown("riga \(line): \(detail)") }

    private func step() throws {
        steps += 1
        if steps > Self.maxSteps { throw fail("il manifest non finisce mai") }
    }

    private func checked(_ value: ManifestValue) throws -> ManifestValue {
        switch value {
        case .array(let items) where items.count > Self.maxItems: throw fail("elenco troppo lungo")
        case .string(let text) where text.utf8.count > Self.maxItems: throw fail("testo troppo lungo")
        default: return value
        }
    }

    private func truth(_ value: ManifestValue) throws -> Bool {
        switch value {
        case .bool(let value): return value
        case .unknown(let why): throw PackageManifestError.unreadable(why)
        default: throw fail("serve un valore vero o falso")
        }
    }

    /// Le strutture si copiano quando si assegnano.
    private func copy(_ value: ManifestValue) -> ManifestValue {
        guard case .node(let node) = value, node.isCopied else { return value }
        return .node(ManifestNode(type: node.type, kind: node.kind, fields: node.fields, isCopied: true))
    }

    // MARK: Istruzioni

    private func run(_ statements: [ManifestStatement], in scope: ManifestScope) throws -> Flow {
        // Funzioni e tipi si possono usare prima della riga che li dichiara.
        for statement in statements {
            switch statement.kind {
            case .function(let function): scope.functions[function.name, default: []].append(function)
            case .type(let type): declare(type, in: "")
            case .computed(let name, let type, let body): scope.computed[name] = (type, body)
            default: break
            }
        }
        for statement in statements {
            let flow = try run(statement, in: scope)
            if case .normal = flow { continue }
            return flow
        }
        return .normal
    }

    private func declare(_ type: ManifestType, in outer: String) {
        let name = outer.isEmpty ? type.name : "\(outer).\(type.name)"
        if types[name] == nil { order.append(name) }
        types[name, default: []].append(type)
        for inner in type.nested { declare(inner, in: name) }
    }

    /// Il tipo che `name` indica visto da `context`: prima quelli annidati in esso, poi quelli di tutti.
    private func known(_ name: String, from context: String? = nil) -> String {
        var outer = context ?? ""
        while !outer.isEmpty {
            if types["\(outer).\(name)"] != nil { return "\(outer).\(name)" }
            outer = outer.contains(".") ? String(outer[..<outer.lastIndex(of: ".")!]) : ""
        }
        if types[name] != nil || name.hasPrefix("[") { return name }
        let nested = order.filter { $0.hasSuffix(".\(name)") }
        return nested.count == 1 ? nested[0] : name
    }

    /// I tipi di PackageDescription e quelli comuni: di questi si sa che un membro non scritto nel manifest è già definito.
    private static let standardTypes: Set<String> = ["Package", "Package.Dependency", "Target", "Target.Dependency", "Target.PluginUsage", "Product", "Platform", "SupportedPlatform", "Resource", "Version", "Trait",
                                                     "SwiftSetting", "CSetting", "CXXSetting", "LinkerSetting", "BuildSettingCondition", "TargetDependencyCondition", "BuildConfiguration", "SwiftLanguageMode", "SwiftVersion",
                                                     "CLanguageStandard", "CXXLanguageStandard", "LanguageTag", "String", "Int", "Bool"]

    private static func element(of type: String) -> String { type.hasPrefix("[") && !type.contains(":") ? String(type.dropFirst().dropLast()) : type.hasPrefix("Set<") ? String(type.dropFirst(4).dropLast()) : "" }

    private static let settings = ["swiftSettings": "[SwiftSetting]", "cSettings": "[CSetting]", "cxxSettings": "[CXXSetting]", "linkerSettings": "[LinkerSetting]"]

    /// Il tipo dell'argomento `label` di `kind` (`target`, `Package`…), oppure della proprietà con quel nome: decide a quale tipo appartiene `.nome`.
    private static func expected(_ label: String?, of kind: String) -> String {
        if let found = label.flatMap({ settings[$0] }) { return found }
        switch label {
        case "name", "path", "url", "checksum", "publicHeadersPath", "package", "pkgConfig", "id": return "String"
        case "exclude", "sources", "swiftFlags": return "[String]"
        case "dependencies": return kind == "Package" ? "[Package.Dependency]" : "[Target.Dependency]"
        case "targets": return kind == "Package" ? "[Target]" : "[String]"
        case "products": return "[Product]"
        case "resources": return "[Resource]"
        case "plugins": return "[Target.PluginUsage]"
        case "platforms": return kind == "Package" ? "[SupportedPlatform]" : "[Platform]"
        case "condition": return ["target", "product", "byName"].contains(kind) ? "TargetDependencyCondition" : "BuildSettingCondition"
        case "configuration": return "BuildConfiguration"
        case nil where ["define", "unsafeFlags", "linkedLibrary", "linkedFramework", "headerSearchPath", "enableUpcomingFeature", "enableExperimentalFeature", "interoperabilityMode", "swiftLanguageMode", "defaultIsolation"].contains(kind): return "?"
        default: return ""
        }
    }

    private func block(_ statements: [ManifestStatement], in scope: ManifestScope) throws -> Flow { try run(statements, in: ManifestScope(parent: scope)) }

    private func run(_ statement: ManifestStatement, in scope: ManifestScope) throws -> Flow {
        try step()
        line = statement.line
        switch statement.kind {
        case .function, .type, .computed: break
        case .expression(let expression): _ = try evaluate(expression, in: scope)
        case .binding(let pattern, let type, let expression):
            guard let expression else {
                if case .bind(let name) = pattern { scope.variables[name] = .init(type.hasSuffix("?") ? .null : unknown("\(name) non ha ancora un valore"), type: type) }
                break
            }
            let type = type.isEmpty ? Self.inferred(expression) : ManifestParser.normalized(type), value = try coerce(evaluate(expression, in: scope, as: type), to: type)
            guard try match(pattern, copy(value), in: scope, type: type) else { throw fail("assegnazione non riconosciuta") }
        case .assign(let target, let op, let expression):
            var wanted = ""
            switch target {
            case .name(let name): wanted = variableType(name, in: scope)
            case .member(let base, let name): if case .node(let node) = try evaluate(base, in: scope) { wanted = ManifestParser.normalized(stored(name, of: node)?.type ?? Self.expected(name, of: node.kind)) }
            default: break
            }
            let value = try evaluate(expression, in: scope, as: wanted)
            if op == "=" { try assign(target, copy(value), in: scope) } else {
                try assign(target, combine(evaluate(target, in: scope), String(op.dropLast()), value), in: scope)
            }
        case .when(let branches, let otherwise):
            for branch in branches {
                let inner = ManifestScope(parent: scope)
                if try holds(branch.conditions, in: inner) { return try run(branch.body, in: inner) }
            }
            if let otherwise { return try block(otherwise, in: scope) }
        case .require(let conditions, let otherwise):
            if try !holds(conditions, in: scope) { return try block(otherwise, in: scope) }
        case .each(let pattern, let sequence, let filter, let body):
            for item in try items(evaluate(sequence, in: scope)) {
                try step()
                let inner = ManifestScope(parent: scope)
                guard try match(pattern, copy(item), in: inner) else { continue }
                if let filter, try !truth(evaluate(filter, in: inner)) { continue }
                switch try run(body, in: inner) {
                case .exit(let value): return .exit(value)
                case .stop: return .normal
                default: break
                }
            }
        case .loop(let conditions, let body):
            while true {
                try step()
                let inner = ManifestScope(parent: scope)
                guard try holds(conditions, in: inner) else { break }
                switch try run(body, in: inner) {
                case .exit(let value): return .exit(value)
                case .stop: return .normal
                default: break
                }
            }
        case .repeated(let body, let condition):
            repeat {
                try step()
                switch try block(body, in: scope) {
                case .exit(let value): return .exit(value)
                case .stop: return .normal
                default: break
                }
            } while try truth(evaluate(condition, in: scope))
        case .select(let subject, let cases):
            let flow = try select(subject, cases, in: scope) { try run($0, in: $1) }
            if case .stop = flow { return .normal }
            return flow
        case .exit(let expression): return .exit(try expression.map { try evaluate($0, in: scope, as: resultType(in: scope)) } ?? .null)
        case .stop: return .stop
        case .next: return .next
        case .fallThrough: return .fallThrough
        case .attempt(let body, let rescue):
            do { return try block(body, in: scope) } catch let error as Raised {
                guard let rescue else { throw error }
                let inner = ManifestScope(parent: scope)
                inner.variables["error"] = .init(error.value)
                return try run(rescue, in: inner)
            }
        case .raise(let expression): throw Raised(value: try evaluate(expression, in: scope))
        }
        return .normal
    }

    /// `var impostazioni = target.cSettings ?? []` ha il tipo di `cSettings`.
    private static func inferred(_ expression: ManifestExpr) -> String {
        switch expression {
        case .member(_, let name): settings[name] ?? ""
        case .binary(let left, "??", _): inferred(left)
        default: ""
        }
    }

    private func variableType(_ name: String, in scope: ManifestScope) -> String {
        var at: ManifestScope? = scope
        while let here = at {
            if let box = here.variables[name] { return ManifestParser.normalized(box.type) }
            at = here.parent
        }
        return ""
    }

    private func resultType(in scope: ManifestScope) -> String {
        var at: ManifestScope? = scope
        while let here = at {
            if let result = here.result { return result }
            at = here.parent
        }
        return ""
    }

    private func holds(_ conditions: [ManifestStatement.Condition], in scope: ManifestScope) throws -> Bool {
        for condition in conditions {
            switch condition {
            case .test(let expression): if try !truth(evaluate(expression, in: scope)) { return false }
            case .match(let pattern, let expression):
                let value = try evaluate(expression, in: scope)
                if case .unknown(let why) = value { throw PackageManifestError.unreadable(why) }
                if try !match(pattern, copy(value), in: scope) { return false }
            }
        }
        return true
    }

    private func select(_ subject: ManifestExpr, _ cases: [ManifestStatement.Case], in scope: ManifestScope, _ body: ([ManifestStatement], ManifestScope) throws -> Flow) throws -> Flow {
        let value = try evaluate(subject, in: scope)
        if case .unknown(let why) = value { throw PackageManifestError.unreadable(why) }
        for (index, item) in cases.enumerated() {
            let inner = ManifestScope(parent: scope)
            let found = try item.patterns.isEmpty || item.patterns.contains { pattern, condition in
                guard try match(pattern, value, in: inner) else { return false }
                return try condition.map { try truth(evaluate($0, in: inner)) } ?? true
            }
            guard found else { continue }
            var flow = try body(item.body, inner), at = index + 1
            while case .fallThrough = flow, at < cases.count { flow = try body(cases[at].body, ManifestScope(parent: scope)); at += 1 }
            return flow
        }
        return .normal
    }

    /// Confronta `value` con il modello e crea le variabili che contiene.
    private func match(_ pattern: ManifestPattern, _ value: ManifestValue, in scope: ManifestScope, type: String = "") throws -> Bool {
        switch pattern {
        case .any: return true
        case .bind(let name):
            scope.variables[name] = .init(value, type: type)
            return true
        case .some(let inner): return try !value.isNull && match(inner, value, in: scope)
        case .tuple(let parts):
            guard case .tuple(let fields) = value, fields.count == parts.count else { return false }
            for (part, field) in zip(parts, fields) where try !match(part.pattern, field.value, in: scope) { return false }
            return true
        case .enumCase(let name, let parts):
            if name == "none" || name == "some", case .node = value {} else if name == "none" { return value.isNull }
            guard case .node(let node) = value else { return false }
            guard [node.kind, Self.targetTypes[node.kind]].contains(name) || name.hasSuffix("Item") && name.dropLast(4) == node.kind else { return false }
            for (index, part) in parts.enumerated() {
                let field = part.label.flatMap { node[$0] } ?? (node.fields.indices.contains(index) ? node.fields[index].value : .null)
                if try !match(part.pattern, field, in: scope) { return false }
            }
            return true
        case .value(let expression):
            let wanted = try evaluate(expression, in: scope)
            if case .range = wanted, case .integer(let number) = value { return try inside(wanted, number) }
            guard let same = ManifestValue.equal(wanted, value) else { throw fail("confronto non possibile") }
            return same
        case .type(let name): return is_(value, name)
        }
    }

    // MARK: Assegnazioni

    private func assign(_ target: ManifestExpr, _ value: ManifestValue, in scope: ManifestScope) throws {
        switch target {
        case .name("_"): return
        case .name(let name):
            var at: ManifestScope? = scope
            while let here = at {
                if let box = here.variables[name] { box.value = try coerce(value, to: box.type); return }
                if let receiver = here.receiver {
                    if name == "self" { receiver.value = value; return }
                    if case .node(let node) = receiver.value, node[name] != nil || stored(name, of: node) != nil {
                        node[name] = try coerce(value, to: stored(name, of: node)?.type ?? "")
                        return
                    }
                }
                at = here.parent
            }
            throw fail("\(name) non esiste")
        case .member(let base, let name):
            switch try evaluate(base, in: scope) {
            case .node(let node): node[name] = try coerce(value, to: stored(name, of: node)?.type ?? "")
            case .type(let type): statics["\(type).\(name)"] = value
            case .null: return
            case .unknown(let why): throw PackageManifestError.unreadable(why)
            case .tuple(var fields):
                guard let at = fields.firstIndex(where: { $0.label == name }) ?? Int(name), fields.indices.contains(at) else { throw fail("\(name) non esiste") }
                fields[at].value = value
                try assign(base, .tuple(fields), in: scope)
            default: throw fail("\(name) non si può modificare")
            }
        case .index(let base, let arguments):
            guard let first = arguments.first else { throw fail("indice mancante") }
            let key = try evaluate(first.value, in: scope)
            switch (try evaluate(base, in: scope), key) {
            case (.array(var items), .integer(let at)):
                guard items.indices.contains(at) else { throw fail("indice fuori dall'elenco") }
                items[at] = value
                try assign(base, .array(items), in: scope)
            case (.dictionary(var pairs), _):
                let at = pairs.firstIndex { ManifestValue.equal($0.key, key) == true }
                if value.isNull { if let at { pairs.remove(at: at) } } else if let at { pairs[at].value = value } else { pairs.append((key, value)) }
                try assign(base, .dictionary(pairs), in: scope)
            case (.null, _): return
            default: throw fail("assegnazione non riconosciuta")
            }
        case .tuple(let targets):
            guard case .tuple(let fields) = value, fields.count == targets.count else { throw fail("assegnazione non riconosciuta") }
            for (target, field) in zip(targets, fields) { try assign(target.value, field.value, in: scope) }
        default: throw fail("assegnazione non riconosciuta")
        }
    }

    // MARK: Espressioni

    /// `type` è il tipo atteso dal contesto, vuoto se non si conosce; `?` se si sa solo che è un caso di PackageDescription.
    private func evaluate(_ expression: ManifestExpr, in scope: ManifestScope, as type: String = "") throws -> ManifestValue {
        try step()
        switch expression {
        case .integer(let value): return .integer(value)
        case .double(let value): return .double(value)
        case .bool(let value): return .bool(value)
        case .null: return .null
        case .string(let pieces):
            var out = ""
            for piece in pieces {
                switch piece {
                case .text(let text): out += text
                case .code(let code):
                    let value = try evaluate(code, in: scope)
                    if case .unknown = value { return value }
                    guard let text = value.text else { return unknown("testo che non si può comporre") }
                    out += text
                }
            }
            return try checked(.string(out))
        case .array(let items):
            let inner = type == "?" ? type : Self.element(of: type)
            return .array(try items.map { copy(try evaluate($0, in: scope, as: inner)) })
        case .dictionary(let pairs): return .dictionary(try pairs.map { (try evaluate($0, in: scope), try evaluate($1, in: scope)) })
        case .tuple(let items): return .tuple(try fields(items, in: scope))
        case .name(let name): return try lookUp(name, in: scope)
        case .reference(let name): return try lookUp(name, in: scope)
        case .implicit(let name): return try implicit(name, as: type)
        // In `.a.b` anche `.a` appartiene al tipo atteso.
        case .member(let base, let name): return try member(name, of: evaluate(base, in: scope, as: Self.startsImplicit(base) ? type : ""))
        case .index(let base, let arguments): return try subscripted(evaluate(base, in: scope), fields(arguments, in: scope))
        case .call(let callee, let arguments, let at):
            let before = line
            line = at
            defer { line = before }
            return try call(callee, arguments, in: scope, as: type)
        case .not(let inner):
            let value = try evaluate(inner, in: scope)
            if case .unknown = value { return value }
            return .bool(try !truth(value))
        case .negative(let inner):
            switch try evaluate(inner, in: scope) {
            case .integer(let value): return .integer(0 &- value)
            case .double(let value): return .double(-value)
            default: return unknown("segno meno non previsto")
            }
        case .binary(let left, let op, let right):
            let isComparison = op == "==" || op == "!=", a = try evaluate(left, in: scope, as: isComparison ? "" : type)
            switch op {
            case "&&":
                if case .bool(false) = a { return a }
                let b = try evaluate(right, in: scope)
                if case .bool(false) = b { return b }
                if case .unknown = a { return a }
                if case .unknown = b { return b }
                return .bool(try truth(a) && truth(b))
            case "||":
                if case .bool(true) = a { return a }
                let b = try evaluate(right, in: scope)
                if case .bool(true) = b { return b }
                if case .unknown = a { return a }
                if case .unknown = b { return b }
                return .bool(try truth(a) || truth(b))
            case "??": return a.isNull ? try evaluate(right, in: scope, as: type) : a
            default:
                var wanted = type
                if isComparison {
                    switch a {
                    case .string: wanted = "String"
                    case .node(let node): wanted = node.type ?? "?"
                    default: wanted = ""
                    }
                }
                return try combine(a, op, evaluate(right, in: scope, as: wanted))
            }
        case .range(let low, let op, let high): return .range(try low.map { try evaluate($0, in: scope) }, op, try high.map { try evaluate($0, in: scope) })
        case .ternary(let condition, let yes, let no): return try evaluate(truth(evaluate(condition, in: scope)) ? yes : no, in: scope, as: type)
        case .closure(let code):
            guard let arrow = type.range(of: "->", options: .backwards) else { return .function([ManifestClosure(code, in: scope)]) }
            return .function([ManifestClosure(ManifestFunction(name: "", parameters: code.parameters, result: String(type[arrow.upperBound...]), body: code.body, isStatic: false), in: scope)])
        case .statement(let statement): return try value(of: [statement], in: scope, as: type)
        case .attempt(let inner): do { return try evaluate(inner, in: scope, as: type) } catch is Raised { return .null }
        case .cast(let inner, let type, let isTest):
            let value = try evaluate(inner, in: scope)
            if isTest { return .bool(is_(value, type)) }
            return try coerce(value, to: type)
        case .keyPath(let names):
            let body = names.reduce(ManifestExpr.name("$0")) { .member($0, $1) }
            let parameter = ManifestFunction.Parameter(label: nil, name: "$0", type: "", isVariadic: false, standard: nil)
            return .function([ManifestClosure(ManifestFunction(name: "", parameters: [parameter], result: "", body: [.init(line: line, kind: .expression(body))], isStatic: false), in: root)])
        }
    }

    private func fields(_ arguments: [ManifestArgument], in scope: ManifestScope, type: (Int, ManifestArgument) -> String = { _, _ in "" }) throws -> [ManifestField] {
        try arguments.enumerated().map { .init(label: $1.label, value: try evaluate($1.value, in: scope, as: type($0, $1))) }
    }

    private static func startsImplicit(_ expression: ManifestExpr) -> Bool {
        switch expression {
        case .implicit: true
        case .member(let base, _), .call(let base, _, _): startsImplicit(base)
        default: false
        }
    }

    private func combine(_ a: ManifestValue, _ op: String, _ b: ManifestValue) throws -> ManifestValue {
        if case .unknown = a { return a }
        if case .unknown = b { return b }
        switch (a, op, b) {
        case (_, "==", _), (_, "!=", _), (_, "===", _), (_, "!==", _):
            guard let same = ManifestValue.equal(a, b) else { return unknown("confronto non possibile") }
            return .bool(same == (op.first == "="))
        case (.array(let x), "+", .array(let y)): return try checked(.array(x + y))
        case (.array(let x), "+", .null), (.null, "+", .array(let x)): return .array(x)
        case (.array(let x), "-", .array(let y)): return .array(x.filter { item in !y.contains { ManifestValue.equal($0, item) == true } })
        case (.string(let x), "+", .string(let y)): return try checked(.string(x + y))
        case (.string(let x), "<", .string(let y)): return .bool(x < y)
        case (.string(let x), ">", .string(let y)): return .bool(x > y)
        case (.string(let x), "<=", .string(let y)): return .bool(x <= y)
        case (.string(let x), ">=", .string(let y)): return .bool(x >= y)
        case (.integer(let x), _, .integer(let y)):
            switch op {
            case "+": return .integer(x &+ y)
            case "-": return .integer(x &- y)
            case "*": return .integer(x &* y)
            case "/" where y != 0: return .integer(x / y)
            case "%" where y != 0: return .integer(x % y)
            case "<": return .bool(x < y)
            case ">": return .bool(x > y)
            case "<=": return .bool(x <= y)
            case ">=": return .bool(x >= y)
            default: break
            }
        case (.range, "~=", .integer(let y)): return .bool(try inside(a, y))
        default: break
        }
        // Un operatore definito nel manifest.
        let arguments = [ManifestField(label: nil, value: a), ManifestField(label: nil, value: b)]
        if let found = root.functions[op]?.first(where: { bind(arguments, to: $0) != nil }) { return try invoke(ManifestClosure(found, in: root), arguments) }
        for name in order {
            if let found = functions(op, of: name, isStatic: true).first(where: { bind(arguments, to: $0) != nil }) { return try invoke(ManifestClosure(found, in: root), arguments, type: name) }
        }
        return unknown("operazione \(op) non prevista")
    }

    private func inside(_ range: ManifestValue, _ number: Int) throws -> Bool {
        guard case .range(let low, let op, let high) = range else { return false }
        if case .integer(let low)? = low, number < low { return false }
        if case .integer(let high)? = high { return op == "..." ? number <= high : number < high }
        return true
    }

    private func items(_ value: ManifestValue) throws -> [ManifestValue] {
        switch value {
        case .array(let items): return items
        case .null: return []
        case .dictionary(let pairs): return pairs.map { .tuple([.init(label: "key", value: $0.key), .init(label: "value", value: $0.value)]) }
        case .string(let text): return text.map { .string(String($0)) }
        case .range(.integer(let low)?, let op, .integer(let high)?):
            guard [low, high].allSatisfy({ $0 > Int.min / 4 && $0 < Int.max / 4 }) else { throw fail("intervallo non valido") }
            let end = op == "..." ? high + 1 : high
            guard end >= low, end - low <= Self.maxItems else { throw fail("intervallo non valido") }
            return (low..<end).map { .integer($0) }
        case .type(let name):
            return try types[name]?.flatMap(\.cases).map { try enumCase($0.name, of: name) } ?? { throw fail("\(name) non è un elenco") }()
        case .unknown(let why): throw PackageManifestError.unreadable(why)
        default: throw fail("serve un elenco")
        }
    }

    private func is_(_ value: ManifestValue, _ type: String) -> Bool {
        switch (value, ManifestParser.normalized(type)) {
        case (.string, "String"), (.integer, "Int"), (.bool, "Bool"): true
        case (.array, let name), (.dictionary, let name): name.hasPrefix("[")
        case (.node(let node), let name): node.type == name || node.kind == name
        default: false
        }
    }

    // MARK: Nomi

    private func lookUp(_ name: String, in scope: ManifestScope) throws -> ManifestValue {
        var at: ManifestScope? = scope
        while let here = at {
            if let box = here.variables[name] { return box.value }
            if let found = here.computed[name] { return try nested { try value(of: found.body, in: ManifestScope(parent: here), as: found.type) } }
            if let found = here.functions[name] { return .function(found.map { ManifestClosure($0, in: here) }) }
            if let receiver = here.receiver {
                if name == "self" { return receiver.value }
                if let found = try ownMember(name, of: receiver.value) { return found }
                if case .node(let node) = receiver.value, node.type == nil, Self.targetTypes[node.kind] != nil, name == "type" || Self.targetFields.contains(name) { return try member(name, of: receiver.value) }
            }
            if let type = here.type {
                if name == "Self" { return .type(type) }
                // Si vedono anche i membri dei tipi che contengono questo.
                var outer = type
                while true {
                    if let found = try staticMember(name, of: outer) { return found }
                    guard let dot = outer.lastIndex(of: "."), !Self.standardTypes.contains(outer) else { break }
                    outer = String(outer[..<dot])
                }
            }
            at = here.parent
        }
        switch name {
        case "#filePath", "#file": return .string((host.directory ?? URL(fileURLWithPath: "/")).appendingPathComponent("Package.swift").path)
        case "#line": return .integer(line)
        default: return types[name] != nil || name.first?.isUppercase == true ? .type(known(name, from: contextType(in: scope))) : unknown("\(name) non è disponibile")
        }
    }

    private func contextType(in scope: ManifestScope) -> String? {
        var at: ManifestScope? = scope
        while let here = at {
            if let type = here.type { return type }
            at = here.parent
        }
        return nil
    }

    /// Le dichiarazioni di un tipo scritto nel manifest, estensioni comprese.
    private func stored(_ name: String, of node: ManifestNode) -> (type: String, value: ManifestExpr?)? {
        guard let type = node.type else { return nil }
        for part in types[type] ?? [] { if let found = part.stored.first(where: { $0.name == name }) { return (found.type, found.value) } }
        return nil
    }

    private func functions(_ name: String, of type: String, isStatic: Bool) -> [ManifestFunction] {
        (types[type] ?? []).flatMap { $0.functions[name] ?? [] }.filter { $0.isStatic == isStatic }
    }

    /// I tipi del manifest in cui cercare i membri di un valore.
    private func candidates(_ value: ManifestValue) -> [String] {
        switch value {
        case .array: order.filter { $0.hasPrefix("[") || ["Array", "Sequence", "Collection", "RangeReplaceableCollection", "MutableCollection", "BidirectionalCollection"].contains($0) }
        case .dictionary: ["Dictionary"]
        case .string: ["String", "StringProtocol"]
        case .integer: ["Int"]
        case .bool: ["Bool"]
        case .null: ["Optional"]
        case .node(let node): node.type.map { [$0] } ?? order.filter { name in
            // Di un valore di PackageDescription non si conosce il tipo esatto: valgono le estensioni, e le enumerazioni che hanno quel caso.
            let parts = types[name] ?? []
            return parts.allSatisfy { $0.form == nil } && !["Array", "String", "Dictionary", "Int", "Bool"].contains(name) && !name.hasPrefix("[") || parts.contains { $0.cases.contains { $0.name == node.kind } }
        }
        default: []
        }
    }

    /// Un membro scritto nel manifest, o un campo di un oggetto.
    private func ownMember(_ name: String, of value: ManifestValue) throws -> ManifestValue? {
        if case .node(let node) = value, let found = node[name] { return found }
        for type in candidates(value) {
            for part in types[type] ?? [] {
                if let found = part.computed[name] {
                    return try nested { try self.value(of: found.body, in: ManifestScope(parent: root, receiver: .init(value), type: type), as: found.type) }
                }
            }
            let found = functions(name, of: type, isStatic: false)
            if !found.isEmpty {
                let scope = ManifestScope(parent: root, receiver: .init(value), type: type)
                return .function(found.map { ManifestClosure($0, in: scope) })
            }
            if name == "rawValue", case .node(let node) = value, let item = types[type]?.flatMap(\.cases).first(where: { $0.name == node.kind }) {
                return try item.raw.map { try evaluate($0, in: root) } ?? .string(item.name)
            }
        }
        return nil
    }

    private func staticMember(_ name: String, of type: String) throws -> ManifestValue? {
        let key = "\(type).\(name)"
        if let value = statics[key] { return value }
        for part in types[type] ?? [] {
            if let found = part.statics[name] {
                guard let expression = found.value else { return .null }
                let wanted = found.type == "Self" ? type : ManifestParser.normalized(found.type)
                let value = try nested { try coerce(evaluate(expression, in: ManifestScope(parent: root, type: type), as: wanted), to: wanted) }
                statics[key] = value
                return value
            }
            if let found = part.staticComputed[name] { return try nested { try value(of: found.body, in: ManifestScope(parent: root, type: type), as: found.type == "Self" ? type : found.type) } }
            if part.cases.contains(where: { $0.name == name }) { return try enumCase(name, of: type) }
        }
        let found = functions(name, of: type, isStatic: true)
        return found.isEmpty || name == "init" ? nil : .function(found.map { ManifestClosure($0, in: ManifestScope(parent: root, type: type)) })
    }

    private func enumCase(_ name: String, of type: String) throws -> ManifestValue { .node(ManifestNode(type: type, kind: name, isCopied: true)) }

    /// I tipi in cui cercare `.nome`: quello atteso, oppure tutti se non si conosce.
    private func owners(as type: String) -> [String] {
        let name = known(ManifestParser.normalized(type))
        if type == "?" { return [] }
        if types[name] != nil || Self.standardTypes.contains(name) { return [name] }
        if name.hasPrefix("[") { return name.contains(":") ? ["Dictionary"] : [name, "Array"] }
        return order
    }

    /// `.nome`: un membro statico di un tipo del manifest, altrimenti un caso di PackageDescription.
    private func implicit(_ name: String, as type: String) throws -> ManifestValue {
        for owner in owners(as: type) {
            if types["\(owner).\(name)"] != nil { return .type("\(owner).\(name)") }
            guard let found = try staticMember(name, of: owner) else { continue }
            if case .function = found { continue }
            if type.isEmpty, case .node(let node) = found, node.type == owner, node.kind == name, node.fields.isEmpty { return .node(ManifestNode(kind: name)) }
            return found
        }
        return .node(ManifestNode(kind: name))
    }

    // MARK: Membri

    private static let targetTypes = ["target": "regular", "executableTarget": "executable", "testTarget": "test", "systemLibrary": "system", "binaryTarget": "binary", "macro": "macro", "plugin": "plugin"]
    private static let targetFields: Set<String> = ["name", "path", "url", "sources", "resources", "exclude", "dependencies", "publicHeadersPath", "cSettings", "cxxSettings", "swiftSettings", "linkerSettings", "checksum", "plugins"]
    /// I campi che in PackageDescription sono elenchi vuoti, e non assenti, quando non si scrivono.
    private static let emptyLists: Set<String> = ["targets", "dependencies", "products", "exclude", "traits"]

    private func member(_ name: String, of value: ManifestValue) throws -> ManifestValue {
        if let found = try ownMember(name, of: value) { return found }
        if name == "self" { return value }
        switch value {
        case .null, .unknown: return value
        case .type(let type): return try typeMember(name, of: type)
        case .tuple(let fields):
            if let found = fields.first(where: { $0.label == name })?.value { return found }
            guard let at = Int(name), fields.indices.contains(at) else { return unknown("\(name) non esiste") }
            return fields[at].value
        case .range(let low, _, let high): return (name == "lowerBound" ? low : name == "upperBound" ? high : nil) ?? unknown("\(name) non è previsto")
        case .node(let node):
            if node.kind == "URL", case .string(let path)? = node.fields.first?.value {
                let url = URL(fileURLWithPath: path)
                switch name {
                case "path", "relativePath", "absoluteString": return .string(path)
                case "lastPathComponent": return .string(url.lastPathComponent)
                case "pathExtension": return .string(url.pathExtension)
                default: return unknown("\(name) non è previsto")
                }
            }
            if let type = Self.targetTypes[node.kind] {
                if name == "type" { return .node(ManifestNode(kind: type)) }
                if name == "isTest" { return .bool(type == "test") }
            }
            if name == "rawValue" { return .string(node.kind) }
            if node.type != nil { return unknown("\(name) non esiste") }
            return Self.emptyLists.contains(name) ? .array([]) : .null
        case .string(let text):
            switch name {
            case "count": return .integer(text.count)
            case "isEmpty": return .bool(text.isEmpty)
            case "description": return value
            case "first": return text.first.map { .string(String($0)) } ?? .null
            case "last": return text.last.map { .string(String($0)) } ?? .null
            case "capitalized": return .string(text.capitalized)
            case "isWhitespace": return .bool(!text.isEmpty && text.allSatisfy(\.isWhitespace))
            case "isNewline": return .bool(!text.isEmpty && text.allSatisfy(\.isNewline))
            default: break
            }
        case .integer, .double, .bool: if name == "description" { return .string(value.text ?? "") }
        case .dictionary(let pairs):
            switch name {
            case "keys": return .array(pairs.map(\.key))
            case "values": return .array(pairs.map(\.value))
            case "count": return .integer(pairs.count)
            case "isEmpty": return .bool(pairs.isEmpty)
            case "first": return try items(value).first ?? .null
            default: break
            }
        case .array(let list):
            switch name {
            case "count", "endIndex": return .integer(list.count)
            case "startIndex": return .integer(0)
            case "isEmpty": return .bool(list.isEmpty)
            case "first": return list.first ?? .null
            case "last": return list.last ?? .null
            case "lazy": return value
            case "indices": return .range(.integer(0), "..<", .integer(list.count))
            default: break
            }
        case .function: break
        }
        return unknown("\(name) non è previsto")
    }

    private func typeMember(_ name: String, of type: String) throws -> ManifestValue {
        if let found = try staticMember(name, of: type) { return found }
        switch (type, name) {
        case ("ProcessInfo", "processInfo"), ("FileManager", "default"): return .type(type)
        case ("ProcessInfo", "environment"), ("Context", "environment"): return .dictionary([])
        case ("Context", "gitInformation"): return .null
        case ("Context", "packageDirectory"), ("FileManager", "currentDirectoryPath"): return .string(host.directory?.path ?? "/")
        case ("CommandLine", "arguments"): return .array([])
        case (_, "allCases") where types[type] != nil: return .array(try items(.type(type)))
        default: break
        }
        // `Target.Dependency` è un tipo, `Platform.linux` un valore.
        if types["\(type).\(name)"] != nil || name.first?.isUppercase == true { return .type(type == "PackageDescription" ? name : known("\(type).\(name)")) }
        return .node(ManifestNode(kind: name))
    }

    private func subscripted(_ base: ManifestValue, _ arguments: [ManifestField]) throws -> ManifestValue {
        guard let key = arguments.first?.value else { throw fail("indice mancante") }
        switch (base, key) {
        case (.null, _), (.unknown, _): return base
        case (_, .unknown): return key
        case (.dictionary(let pairs), _):
            return pairs.first { ManifestValue.equal($0.key, key) == true }?.value ?? arguments.first { $0.label == "default" }?.value ?? .null
        case (.array(let items), .integer(let at)):
            guard items.indices.contains(at) else { throw fail("indice fuori dall'elenco") }
            return items[at]
        case (.array(let list), .range): return .array(try list.enumerated().filter { try inside(key, $0.offset) }.map(\.element))
        default: return unknown("indice non previsto")
        }
    }

    // MARK: Chiamate

    /// Le funzioni annidate e le proprietà che si richiamano a vicenda hanno un limite, per non finire lo stack.
    private func nested(_ body: () throws -> ManifestValue) throws -> ManifestValue {
        calls += 1
        defer { calls -= 1 }
        guard calls <= Self.maxCalls else { throw fail("troppe chiamate una dentro l'altra") }
        return try body()
    }

    /// Abbina gli argomenti ai parametri; nil se la funzione non si può chiamare così. Il valore è nil dove serve quello predefinito.
    private func bind(_ arguments: [ManifestField], to function: ManifestFunction) -> [ManifestValue?]? {
        var rest = arguments[...], out: [ManifestValue?] = []
        for parameter in function.parameters {
            if parameter.isVariadic {
                var list: [ManifestValue] = []
                if let first = rest.first, first.label == parameter.label {
                    list.append(first.value); rest = rest.dropFirst()
                    while let next = rest.first, next.label == nil { list.append(next.value); rest = rest.dropFirst() }
                }
                out.append(.array(list))
            } else if let first = rest.first, first.label == parameter.label { out.append(first.value); rest = rest.dropFirst() }
            else if let first = rest.first, first.label == nil, rest.count == 1, case .function = first.value, parameter.type.contains("->") { out.append(first.value); rest = rest.dropFirst() }
            else if parameter.standard != nil { out.append(nil) }
            else { return nil }
        }
        return rest.isEmpty ? out : nil
    }

    private func invoke(_ closure: ManifestClosure, _ arguments: [ManifestField], type: String? = nil, receiver: ManifestScope.Box? = nil, outputs: ((String, ManifestValue) throws -> Void)? = nil) throws -> ManifestValue {
        let code = closure.code
        var values = bind(arguments, to: code)
        if values == nil, code.name.isEmpty {
            // Una chiusura con più parametri riceve le parti della tupla; una senza parametri ignora gli argomenti.
            if code.parameters.count > 1, arguments.count == 1, case .tuple(let parts) = arguments[0].value, parts.count == code.parameters.count { values = parts.map(\.value) }
            else if arguments.count >= code.parameters.count { values = arguments.prefix(code.parameters.count).map(\.value) }
        }
        guard let values else { throw fail("argomenti non previsti per \(code.name.isEmpty ? "la funzione" : code.name)") }
        if !code.name.isEmpty { running.append(code) }
        defer { if !code.name.isEmpty { running.removeLast() } }
        return try nested {
            let scope = ManifestScope(parent: closure.scope, receiver: receiver, type: type)
            scope.result = code.result == "Self" ? type ?? "" : ManifestParser.normalized(code.result)
            for (parameter, value) in zip(code.parameters, values) {
                let value = try value ?? evaluate(parameter.standard ?? .null, in: scope, as: parameter.type)
                scope.variables[parameter.name] = .init(copy(try coerce(value, to: parameter.type)), type: parameter.type)
            }
            let result = try coerce(self.value(of: code.body, in: scope, as: scope.result ?? ""), to: scope.result ?? "")
            if let outputs { for parameter in code.parameters { if let box = scope.variables[parameter.name] { try outputs(parameter.name, box.value) } } }
            return result
        }
    }

    /// Il valore di un corpo: quello di `return`, o dell'unica espressione che contiene.
    private func value(of body: [ManifestStatement], in scope: ManifestScope, as type: String = "") throws -> ManifestValue {
        if scope.result == nil, !type.isEmpty { scope.result = ManifestParser.normalized(type) }
        if body.count == 1 {
            line = body[0].line
            switch body[0].kind {
            case .expression(let expression): return try evaluate(expression, in: scope, as: type)
            case .when(let branches, let otherwise):
                for branch in branches {
                    let inner = ManifestScope(parent: scope)
                    if try holds(branch.conditions, in: inner) { return try value(of: branch.body, in: inner, as: type) }
                }
                return try otherwise.map { try value(of: $0, in: ManifestScope(parent: scope), as: type) } ?? .null
            case .select(let subject, let cases):
                let flow = try select(subject, cases, in: scope) { body, inner in
                    if case .fallThrough? = body.last?.kind { return .fallThrough }
                    return .exit(try value(of: body, in: inner, as: type))
                }
                if case .exit(let value) = flow { return value }
                return .null
            default: break
            }
        }
        if case .exit(let value) = try run(body, in: scope) { return value }
        return .null
    }

    /// La prima funzione che accetta queste etichette, con gli argomenti calcolati secondo i tipi dei suoi parametri.
    private func choose(_ functions: [ManifestFunction], _ arguments: [ManifestArgument], in scope: ManifestScope) throws -> (function: ManifestFunction, values: [ManifestField])? {
        // Per scegliere bastano le etichette: gli argomenti si calcolano una volta sola, dopo.
        let marks = arguments.enumerated().map { index, argument -> ManifestField in
            switch argument.value {
            case .closure, .keyPath: .init(label: argument.label, value: .function([]))
            default: .init(label: argument.label, value: .integer(index))
            }
        }
        for function in functions {
            guard let bound = bind(marks, to: function) else { continue }
            let types = zip(function.parameters, bound).reduce(into: [Int: String]()) { result, pair in
                if case .integer(let index)? = pair.1 { result[index] = pair.0.type }
                if case .array(let list)? = pair.1, pair.0.isVariadic { for case .integer(let index) in list { result[index] = pair.0.type } }
            }
            let values = try fields(arguments, in: scope) { index, argument in
                if let type = types[index] { return ManifestParser.normalized(type) }
                return function.parameters.first { $0.type.contains("->") && ($0.label == argument.label || argument.label == nil) }?.type ?? ""
            }
            return (function, values)
        }
        return nil
    }

    private func call(_ callee: ManifestExpr, _ arguments: [ManifestArgument], in scope: ManifestScope, as type: String) throws -> ManifestValue {
        // `&nome` riporta nella variabile il valore che le ha dato la funzione.
        func run(_ closures: [ManifestClosure], type: String? = nil, receiver: ManifestScope.Box? = nil) throws -> ManifestValue? {
            var found: ManifestClosure?, values: [ManifestField] = []
            if let choice = try choose(closures.map(\.code), arguments, in: scope) {
                found = closures.first { $0.code === choice.function }
                values = choice.values
            } else if closures.count == 1, closures[0].code.name.isEmpty {
                found = closures[0]
                values = try fields(arguments, in: scope)
            }
            guard let found else { return nil }
            let references = arguments.enumerated().compactMap { index, argument -> (Int, String)? in if case .reference(let name) = argument.value { (index, name) } else { nil } }
            return try invoke(found, values, type: type ?? found.scope.type, receiver: receiver) { name, value in
                for (index, target) in references where found.code.parameters.indices.contains(index) && found.code.parameters[index].name == name { try self.assign(.name(target), value, in: scope) }
            }
        }
        /// Una funzione di PackageDescription, o il costruttore di un suo tipo.
        func standard(_ kind: String) throws -> [ManifestField] { try fields(arguments, in: scope) { Self.expected($1.label, of: kind) } }
        func statics(_ name: String, of type: String) -> [ManifestClosure] {
            // Dentro a `static func define(…)`, `.define(…)` è quella di PackageDescription e non di nuovo la stessa.
            functions(name, of: type, isStatic: true).filter { $0 !== running.last }.map { ManifestClosure($0, in: ManifestScope(parent: root, type: type)) }
        }

        switch callee {
        case .name(let name):
            let found = try lookUp(name, in: scope)
            // Dentro a `extension Target` si può scrivere `target(…)` senza il punto.
            let isStandard = contextType(in: scope).map { type in Self.standardTypes.contains { $0 != "String" && (type == $0 || type.hasPrefix($0 + ".")) } } ?? false
            switch found {
            case .function(let closures):
                if let result = try run(closures) { return result }
                if isStandard { return .node(ManifestNode(kind: name, fields: try standard(name))) }
                throw fail("argomenti non previsti per \(name)")
            case .type(let type): return try construct(type, arguments, in: scope)
            case .unknown:
                if Self.builtins.contains(name), let result = try builtin(name, fields(arguments, in: scope)) { return result }
                return isStandard ? .node(ManifestNode(kind: name, fields: try standard(name))) : found
            default: return unknown("\(name) non è una funzione")
            }
        case .implicit(let name):
            if name != "init" { for owner in owners(as: type) { if let result = try run(statics(name, of: owner), type: owner) { return result } } }
            else if !type.isEmpty, type != "?" { return try construct(known(ManifestParser.normalized(type)), arguments, in: scope) }
            return .node(ManifestNode(kind: name, fields: try standard(name)))
        case .member(let base, let name):
            let target = try evaluate(base, in: scope, as: Self.startsImplicit(base) ? type : "")
            if case .type(let owner) = target {
                if name == "init" { return try construct(owner, arguments, in: scope) }
                if let result = try run(statics(name, of: owner), type: owner) { return result }
                if let found = try staticMember(name, of: owner), case .function(let closures) = found, let result = try run(closures, type: owner) { return result }
                if name.first?.isUppercase == true { return try construct(owner == "PackageDescription" ? name : known("\(owner).\(name)"), arguments, in: scope) }
                if owner == "FileManager" { return fileManager(name, try fields(arguments, in: scope)) }
                let isOwn = types[owner]?.contains { !$0.cases.isEmpty } == true
                return .node(ManifestNode(type: isOwn ? owner : nil, kind: name, fields: try standard(name), isCopied: isOwn))
            }
            // I metodi scritti nel manifest; quelli che modificano `self` riportano il nuovo valore nella variabile.
            for owner in candidates(target) {
                let found = functions(name, of: owner, isStatic: false).map { ManifestClosure($0, in: root) }, receiver = ManifestScope.Box(target)
                guard !found.isEmpty, let result = try run(found, type: owner, receiver: receiver) else { continue }
                if case .node = target {} else if ManifestValue.equal(target, receiver.value) == false { try assign(base, receiver.value, in: scope) }
                return result
            }
            if case .node(let node) = target, case .function(let closures)? = node[name], let result = try run(closures) { return result }
            // Il tipo degli elementi: quello della variabile o della proprietà che si modifica, o quello atteso come risultato.
            var inner = ""
            switch base {
            case .name(let variable): inner = Self.element(of: variableType(variable, in: scope))
            case .member(let owner, let property): if case .node(let node) = try evaluate(owner, in: scope) { inner = Self.element(of: ManifestParser.normalized(stored(property, of: node)?.type ?? Self.expected(property, of: node.kind))) }
            default: break
            }
            let values = try fields(arguments, in: scope) { _, argument in
                switch name {
                case "append", "insert", "contains", "remove": return argument.label == "contentsOf" ? "[\(inner)]" : inner
                case "map" where type.hasPrefix("["), "compactMap" where type.hasPrefix("["): return "->" + Self.element(of: type)
                case "flatMap" where type.hasPrefix("["): return "->" + type
                default: return ""
                }
            }
            if let changed = try mutate(target, name, values) {
                try assign(base, changed.value, in: scope)
                return changed.result
            }
            return try method(name, of: target, values)
        default:
            switch try evaluate(callee, in: scope, as: arguments.isEmpty && !type.isEmpty ? "->" + type : "") {
            case .function(let closures): return try run(closures) ?? unknown("chiamata non riconosciuta")
            case .type(let type): return try construct(type, arguments, in: scope)
            // `[String]()` e `[String: Int]()`
            case .array, .dictionary(_) where arguments.isEmpty:
                if case .dictionary = callee { return .dictionary([]) }
                return .array([])
            case .unknown(let why): return .unknown(why)
            default: return unknown("chiamata non riconosciuta")
            }
        }
    }

    private func construct(_ type: String, _ arguments: [ManifestArgument], in scope: ManifestScope) throws -> ManifestValue {
        let own = functions("init", of: type, isStatic: true)
        if let choice = try choose(own, arguments, in: scope) { return try construct(type, choice.values) }
        let stored = (types[type] ?? []).flatMap(\.stored)
        return try construct(type, fields(arguments, in: scope) { _, argument in
            if let found = stored.first(where: { $0.name == argument.label }) { return ManifestParser.normalized(found.type) }
            return Self.expected(argument.label, of: type)
        })
    }

    /// Dà a un valore il tipo scritto accanto: serve a `.init(…)` e ai casi delle enumerazioni del manifest.
    private func coerce(_ value: ManifestValue, to type: String) throws -> ManifestValue {
        guard !type.isEmpty, type != "?" else { return value }
        let type = ManifestParser.normalized(type)
        switch value {
        case .array(let items) where type.hasPrefix("[") && !type.contains(":"):
            let inner = known(Self.element(of: type))
            guard types[inner] != nil else { return value }
            return .array(try items.map { try coerce($0, to: inner) })
        case .array(let items) where type.hasPrefix("Set<"): return .array(unique(items))
        // `let x: (url: String, range: Range<Version>)` dà i nomi alle parti.
        case .tuple(let parts) where type.hasPrefix("(") && type.contains(":"):
            var level = 0, names: [String] = [], word = ""
            for c in type.dropFirst() {
                if "(<[".contains(c) { level += 1 } else if ")>]".contains(c) { level -= 1 }
                if c == ":", level == 0 { names.append(word) }
                word = c == "," && level == 0 ? "" : word + String(c)
            }
            return names.count == parts.count ? .tuple(zip(names, parts).map { .init(label: $0, value: $1.value) }) : value
        case .node(let node) where node.type == nil:
            let name = known(type)
            if node.kind == "init" { return try construct(name, node.fields) }
            guard let parts = types[name] else { return value }
            return parts.contains { $0.cases.contains { $0.name == node.kind } } ? .node(ManifestNode(type: name, kind: node.kind, fields: node.fields, isCopied: true)) : value
        default: return value
        }
    }

    private func unique(_ items: [ManifestValue]) -> [ManifestValue] {
        var seen: Set<String> = [], out: [ManifestValue] = []
        for item in items {
            if let text = item.text { if seen.insert(text).inserted { out.append(item) } } else if !out.contains(where: { ManifestValue.equal($0, item) == true }) { out.append(item) }
        }
        return out
    }

    private func construct(_ type: String, _ values: [ManifestField]) throws -> ManifestValue {
        if let parts = types[type], let form = parts.compactMap(\.form).first {
            for function in functions("init", of: type, isStatic: true) where bind(values, to: function) != nil {
                let node = ManifestNode(type: type, kind: type, isCopied: form != "class" && form != "actor")
                for item in parts.flatMap(\.stored) { if let value = item.value { node[item.name] = try coerce(evaluate(value, in: root), to: item.type) } else if item.type.hasSuffix("?") { node[item.name] = .null } }
                let receiver = ManifestScope.Box(.node(node))
                // Nei costruttori i campi si possono assegnare anche se non hanno ancora un valore.
                _ = try invoke(ManifestClosure(function, in: root), values, type: type, receiver: receiver)
                return receiver.value
            }
            if form == "enum", values.count == 1, values[0].label == "rawValue" {
                for item in parts.flatMap(\.cases) {
                    let raw = try item.raw.map { try evaluate($0, in: root) } ?? .string(item.name)
                    if ManifestValue.equal(raw, values[0].value) == true { return try enumCase(item.name, of: type) }
                }
                return .null
            }
            let node = ManifestNode(type: type, kind: type, isCopied: form != "class" && form != "actor")
            var rest = values[...]
            for item in parts.flatMap(\.stored) {
                if let first = rest.first, first.label == item.name || (first.label == nil && item.type.contains("->")) { node[item.name] = try coerce(copy(first.value), to: item.type); rest = rest.dropFirst() }
                else if let value = item.value { node[item.name] = try coerce(evaluate(value, in: ManifestScope(parent: root, type: type)), to: item.type) }
                else if item.type.hasSuffix("?") { node[item.name] = .null }
                else { throw fail("manca \(item.name) per \(type)") }
            }
            guard rest.isEmpty else { throw fail("argomenti non previsti per \(type)") }
            return .node(node)
        }
        for function in functions("init", of: type, isStatic: true) where bind(values, to: function) != nil {
            let receiver = ManifestScope.Box(.null)
            _ = try invoke(ManifestClosure(function, in: root), values, type: type, receiver: receiver)
            return receiver.value
        }
        let first = values.first?.value
        if case .unknown? = first, type != "Package" { return first! }
        switch type {
        case "Package":
            let node = ManifestNode(kind: "Package", fields: values)
            package = node
            return .node(node)
        case "String":
            switch values.first?.label {
            // Un testo che viene dal sistema. L'unico che un manifest chiede è il programma che lo sta leggendo.
            case "cString"?: return first!.isNull ? unknown("testo che qui non c'è") : .string("/usr/bin/xcodebuild")
            case "contentsOf"?, "contentsOfFile"?:
                var path = first!
                if case .node(let node) = path, let inner = node.fields.first?.value { path = inner }
                guard case .string(let text) = path, case .bool(true) = fileManager("fileExists", [.init(label: nil, value: path)]), let directory = host.directory,
                      let data = try? Data(contentsOf: text.hasPrefix("/") ? URL(fileURLWithPath: text) : directory.appendingPathComponent(text)), data.count <= Self.maxItems else {
                    throw Raised(value: .string("file non trovato"))
                }
                return .string(String(decoding: data, as: UTF8.self))
            default: break
            }
            if values.first?.label == "repeating", case .string(let text)? = first, case .integer(let count)? = values.last?.value {
                guard count >= 0, count <= Self.maxItems, text.utf8.count * count <= Self.maxItems else { throw fail("testo troppo lungo") }
                return .string(String(repeating: text, count: count))
            }
            return first.map { value in value.text.map { .string($0) } ?? unknown("testo che non si può comporre") } ?? .string("")
        case "Int":
            switch first {
            case .string(let text)?: return Int(text).map { .integer($0) } ?? .null
            case .integer?: return first!
            case .double(let value)? where abs(value) < 1e15: return .integer(Int(value))
            default: return unknown("numero non previsto")
            }
        case "Bool":
            guard case .string(let text)? = first else { return first ?? .bool(false) }
            return Bool(text).map { .bool($0) } ?? .null
        case "Array", "Set", "ArraySlice":
            if values.first?.label == "repeating", case .integer(let count)? = values.last?.value {
                guard (0...Self.maxItems).contains(count) else { throw fail("elenco troppo lungo") }
                return .array(Array(repeating: first!, count: count))
            }
            let list = try first.map(items) ?? []
            return .array(type == "Set" ? unique(list) : list)
        case "Dictionary":
            if values.first?.label == "grouping", case .function(let by)? = values.last?.value, let by = by.first {
                var out: [(key: ManifestValue, value: ManifestValue)] = []
                for item in try items(first!) {
                    let key = try invoke(by, [.init(label: nil, value: item)])
                    if let at = out.firstIndex(where: { ManifestValue.equal($0.key, key) == true }), case .array(let list) = out[at].value { out[at].value = .array(list + [item]) } else { out.append((key, .array([item]))) }
                }
                return .dictionary(out)
            }
            return .dictionary(try first.map(items)?.compactMap { item in item.fields.flatMap { $0.count == 2 ? ($0[0].value, $0[1].value) : nil } } ?? [])
        case "Optional": return first ?? .null
        case "URL": return .node(ManifestNode(kind: "URL", fields: values.first.map { [.init(label: nil, value: $0.value)] } ?? []))
        case "Range", "ClosedRange":
            guard case .tuple(let bounds)? = first, bounds.count == 2 else { return unknown("intervallo non previsto") }
            return .range(bounds[0].value, type == "Range" ? "..<" : "...", bounds[1].value)
        default: return .node(ManifestNode(kind: type, fields: values))
        }
    }

    private static let builtins: Set<String> = ["print", "debugPrint", "assert", "precondition", "setbuf", "fputs", "exit", "fatalError", "preconditionFailure", "assertionFailure", "getenv", "min", "max", "zip"]

    private func builtin(_ name: String, _ values: [ManifestField]) throws -> ManifestValue? {
        switch name {
        case "print", "debugPrint", "assert", "precondition", "setbuf", "fputs", "exit": return .null
        case "fatalError", "preconditionFailure", "assertionFailure":
            if case .string(let text)? = values.first?.value { throw fail("il manifest si ferma: \(text)") }
            throw fail("il manifest si ferma con un errore")
        case "getenv": return .null
        case "min", "max":
            let list = values.compactMap { if case .integer(let number) = $0.value { number } else { nil } }
            return list.count == values.count ? (name == "min" ? list.min() : list.max()).map { .integer($0) } : nil
        case "zip" where values.count == 2:
            return .array(try zip(items(values[0].value), items(values[1].value)).map { .tuple([.init(label: nil, value: $0), .init(label: nil, value: $1)]) })
        default: return nil
        }
    }

    /// Solo domande sui file del pacchetto: tutto il resto del disco risulta vuoto.
    private func fileManager(_ name: String, _ values: [ManifestField]) -> ManifestValue {
        guard name == "fileExists" || name == "contentsOfDirectory" || name == "isReadableFile" || name == "isExecutableFile", case .string(let path)? = values.first?.value else { return unknown("FileManager.\(name) non è previsto") }
        let missing: ManifestValue = name == "contentsOfDirectory" ? .null : .bool(false)
        guard let directory = host.directory?.standardizedFileURL else { return missing }
        let url = (path.hasPrefix("/") ? URL(fileURLWithPath: path) : directory.appendingPathComponent(path)).standardizedFileURL
        guard url.path == directory.path || ProjectPaths.isInside(url, root: directory) else { return missing }
        if name == "contentsOfDirectory" { return (try? FileManager.default.contentsOfDirectory(atPath: url.path)).map { .array($0.sorted().map { .string($0) }) } ?? .null }
        return .bool(FileManager.default.fileExists(atPath: url.path))
    }

    // MARK: Metodi

    /// I metodi che cambiano il valore su cui si chiamano.
    private func mutate(_ target: ManifestValue, _ name: String, _ values: [ManifestField]) throws -> (value: ManifestValue, result: ManifestValue)? {
        let first = values.first
        func position(_ value: ManifestValue?) -> Int? { if case .integer(let at)? = value { at } else { nil } }
        if case .unknown(let why) = target, ["append", "insert", "remove", "removeAll"].contains(name) { throw PackageManifestError.unreadable(why) }
        switch target {
        case .array(var list):
            switch (name, first?.label) {
            case ("append", nil): list.append(copy(first?.value ?? .null))
            case ("append", "contentsOf"?), ("formUnion", _): list += try items(first!.value); if name == "formUnion" { list = unique(list) }
            case ("insert", nil) where values.count == 1:
                guard let item = first?.value else { return nil }
                if !list.contains(where: { ManifestValue.equal($0, item) == true }) { list.append(item) }
            case ("insert", nil), ("insert", "contentsOf"?):
                guard let at = position(values.last?.value), (0...list.count).contains(at) else { throw fail("indice fuori dall'elenco") }
                list.insert(contentsOf: first?.label == nil ? [first!.value] : try items(first!.value), at: at)
            case ("remove", "at"?):
                guard let at = position(first?.value), list.indices.contains(at) else { throw fail("indice fuori dall'elenco") }
                let removed = list.remove(at: at)
                return (.array(list), removed)
            case ("remove", nil):
                guard let at = list.firstIndex(where: { ManifestValue.equal($0, first!.value) == true }) else { return (target, .null) }
                let removed = list.remove(at: at)
                return (.array(list), removed)
            case ("removeAll", nil) where values.isEmpty || position(first?.value) != nil: list = []
            case ("removeAll", "keepingCapacity"?): list = []
            case ("removeAll", _):
                guard case .function(let test)? = first?.value, let test = test.first else { return nil }
                list = try list.filter { try !truth(invoke(test, [.init(label: nil, value: $0)])) }
            case ("removeFirst", nil), ("removeLast", nil), ("popLast", nil):
                let count = position(first?.value) ?? 1
                if list.isEmpty, name == "popLast" { return (target, .null) }
                guard count >= 0, count <= list.count else { throw fail("elenco troppo corto") }
                let removed = name == "removeFirst" ? list.first : list.last
                if name == "removeFirst" { list.removeFirst(count) } else { list.removeLast(count) }
                return (.array(list), removed ?? .null)
            case ("sort", _): return (try method("sorted", of: target, values), .null)
            case ("reverse", nil): list.reverse()
            default: return nil
            }
            return (try checked(.array(list)), .null)
        case .dictionary(var pairs):
            switch name {
            case "removeValue", "updateValue":
                let key = values.first { $0.label == "forKey" }?.value ?? .null, at = pairs.firstIndex { ManifestValue.equal($0.key, key) == true }
                let old = at.map { pairs[$0].value } ?? .null
                if name == "removeValue" { if let at { pairs.remove(at: at) } } else if let at { pairs[at].value = first!.value } else { pairs.append((key, first!.value)) }
                return (.dictionary(pairs), old)
            case "removeAll": return (.dictionary([]), .null)
            case "merge": return (try method("merging", of: target, values), .null)
            default: return nil
            }
        case .string(let text):
            guard name == "append", case .string(let other)? = first?.value else { return nil }
            return (try checked(.string(text + other)), .null)
        default: return nil
        }
    }

    private func method(_ name: String, of target: ManifestValue, _ values: [ManifestField]) throws -> ManifestValue {
        let first = values.first?.value
        if target.isNull { return target }
        if case .unknown? = first { return first! }
        func run(_ arguments: ManifestValue...) throws -> ManifestValue {
            guard case .function(let closures)? = values.last?.value, let closure = closures.first else { throw fail("manca la funzione per \(name)") }
            return try invoke(closure, arguments.map { .init(label: nil, value: $0) })
        }
        var hasFunction = false
        if case .function? = values.last?.value { hasFunction = true }

        switch target {
        case .null, .unknown: return target
        case .function: break
        // Un manifest non può avviare programmi: chi lo prova sa già che può andare male.
        case .node(let node) where node.kind == "Process" && ["run", "launch"].contains(name): throw Raised(value: .string("nessun programma"))
        case .node(let node) where node.kind == "URL":
            guard case .string(let path)? = node.fields.first?.value else { return unknown("indirizzo non previsto") }
            let url = URL(fileURLWithPath: path)
            func made(_ url: URL) -> ManifestValue { .node(ManifestNode(kind: "URL", fields: [.init(label: nil, value: .string(url.path))])) }
            if name == "deletingLastPathComponent" { return made(url.deletingLastPathComponent()) }
            if name.hasPrefix("append"), case .string(let part)? = first { return made(url.appendingPathComponent(part)) }
            return name == "path" ? .string(path) : unknown("\(name) non è previsto")
        case .string(let text):
            var other = ""
            if case .string(let value)? = first { other = value }
            switch name {
            case "hasPrefix": return .bool(text.hasPrefix(other))
            case "hasSuffix": return .bool(text.hasSuffix(other))
            case "contains" where !hasFunction: return .bool(other.isEmpty || text.contains(other))
            case "lowercased": return .string(text.lowercased())
            case "uppercased": return .string(text.uppercased())
            case "split" where values.first?.label == "whereSeparator":
                var parts = [""]
                for c in text { if try truth(run(.string(String(c)))) { parts.append("") } else { parts[parts.count - 1].append(c) } }
                return .array(parts.filter { !$0.isEmpty }.map { .string($0) })
            case "split", "components":
                guard !other.isEmpty else { return unknown("\(name) non è previsto") }
                let parts = text.components(separatedBy: other)
                return .array((name == "split" ? parts.filter { !$0.isEmpty } : parts).map { .string($0) })
            case "replacingOccurrences", "replacing":
                guard values.count == 2, case .string(let new) = values[1].value, !other.isEmpty else { return unknown("\(name) non è previsto") }
                return try checked(.string(text.replacingOccurrences(of: other, with: new)))
            case "trimmingCharacters": return .string(text.trimmingCharacters(in: .whitespacesAndNewlines))
            case "appending": return .string(text + other)
            case "dropFirst", "dropLast", "prefix", "suffix":
                var count = 1
                if case .integer(let value)? = first { count = max(0, value) } else if first != nil { return unknown("\(name) non è previsto") }
                return .string(name == "dropFirst" ? String(text.dropFirst(count)) : name == "dropLast" ? String(text.dropLast(count)) : name == "prefix" ? String(text.prefix(count)) : String(text.suffix(count)))
            case "map", "flatMap": return try run(target)
            default: return unknown("\(name) non è previsto")
            }
        case .integer, .double, .bool, .node, .tuple, .type:
            // `map` su un valore opzionale presente.
            return name == "map" || name == "flatMap" ? try run(target) : unknown("\(name) non è previsto")
        case .dictionary(let pairs) where ["mapValues", "compactMapValues", "filter", "merging"].contains(name):
            switch name {
            case "filter": return .dictionary(try zip(pairs, items(target)).filter { try truth(run($0.1)) }.map(\.0))
            case "merging":
                guard case .dictionary(let others)? = first else { return unknown("merging non è previsto") }
                var out = pairs
                for pair in others {
                    if let at = out.firstIndex(where: { ManifestValue.equal($0.key, pair.key) == true }) { out[at].value = try run(out[at].value, pair.value) } else { out.append(pair) }
                }
                return .dictionary(out)
            default: return .dictionary(try pairs.map { ($0.key, try run($0.value)) }.filter { name == "mapValues" || !$0.1.isNull })
            }
        case .array, .dictionary, .range: break
        }

        if case .range = target, name == "contains", case .integer(let number)? = first { return .bool(try inside(target, number)) }
        let list = try items(target)
        switch name {
        case "map": return .array(try list.map { try run($0) })
        case "compactMap": return .array(try list.map { try run($0) }.filter { !$0.isNull })
        case "flatMap": return .array(try list.flatMap { item -> [ManifestValue] in
            let found = try run(item)
            if case .array(let inner) = found { return inner }
            return found.isNull ? [] : [found]
        })
        case "filter": return .array(try list.filter { try truth(run($0)) })
        case "forEach": for item in list { _ = try run(item) }; return .null
        case "reduce":
            guard case .function(let closures)? = values.last?.value, let closure = closures.first, var result = first else { return unknown("reduce non è previsto") }
            for item in list {
                let arguments = [ManifestField(label: nil, value: result), ManifestField(label: nil, value: item)]
                if values.first?.label == "into" {
                    let name = closure.code.parameters.first?.name
                    _ = try invoke(closure, arguments) { if $0 == name { result = $1 } }
                } else { result = try invoke(closure, arguments) }
            }
            return result
        case "contains", "allSatisfy":
            if hasFunction { return .bool(name == "contains" ? try list.contains { try truth(run($0)) } : try list.allSatisfy { try truth(run($0)) }) }
            return .bool(list.contains { ManifestValue.equal($0, first ?? .null) == true })
        case "first", "last":
            let order = name == "first" ? list : list.reversed()
            return try order.first { try truth(run($0)) } ?? .null
        case "firstIndex", "lastIndex":
            let found = try hasFunction ? list.firstIndex { try truth(run($0)) } : list.firstIndex { ManifestValue.equal($0, first ?? .null) == true }
            return found.map { .integer($0) } ?? .null
        case "sorted":
            if hasFunction { return .array(try list.sorted { try truth(run($0, $1)) }) }
            return .array(try list.sorted { try truth(combine($0, "<", $1)) })
        case "reversed": return .array(list.reversed())
        case "enumerated": return .array(list.enumerated().map { .tuple([.init(label: "offset", value: .integer($0.offset)), .init(label: "element", value: $0.element)]) })
        case "joined":
            if list.contains(where: { if case .array = $0 { true } else { false } }) { return try checked(.array(list.flatMap { (try? items($0)) ?? [] })) }
            var separator = ""
            if case .string(let text)? = first { separator = text }
            return try checked(.string(list.compactMap(\.text).joined(separator: separator)))
        case "dropFirst", "dropLast", "prefix", "suffix":
            var count = 1
            if case .integer(let value)? = first { count = max(0, value) } else if first != nil { return unknown("\(name) non è previsto") }
            return .array(name == "dropFirst" ? Array(list.dropFirst(count)) : name == "dropLast" ? Array(list.dropLast(count)) : name == "prefix" ? Array(list.prefix(count)) : Array(list.suffix(count)))
        case "union": return .array(unique(list + (try first.map(items) ?? [])))
        case "intersection", "subtracting":
            let other = try first.map(items) ?? []
            return .array(list.filter { item in other.contains { ManifestValue.equal($0, item) == true } == (name == "intersection") })
        case "isSubset", "isSuperset", "isDisjoint":
            let other = try first.map(items) ?? [], has = { (all: [ManifestValue], item: ManifestValue) in all.contains { ManifestValue.equal($0, item) == true } }
            return .bool(name == "isSubset" ? list.allSatisfy { has(other, $0) } : name == "isSuperset" ? other.allSatisfy { has(list, $0) } : !list.contains { has(other, $0) })
        case "min", "max":
            let sorted = try list.sorted { try truth(combine($0, "<", $1)) }
            return (name == "min" ? sorted.first : sorted.last) ?? .null
        default: return unknown("\(name) non è previsto")
        }
    }
}
