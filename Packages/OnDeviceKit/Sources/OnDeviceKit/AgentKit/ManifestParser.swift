// SPDX-License-Identifier: Apache-2.0
// Derivato da AgentKit 0.4.1 (Blackpaw Studio). Riscritto: legge tutte le istruzioni che servono a un Package.swift, vedi NOTICE.

import Foundation

/// Il computer su cui si valuta il manifest. SwiftPM lo esegue sul Mac che compila, non sul dispositivo di destinazione:
/// `#if os(macOS)` e `canImport(Darwin)` sono quindi veri, come in Xcode.
struct ManifestHost: Sendable {
    var system: Set<String> = ["macOS", "OSX"]
    var architecture = "arm64"
    var modules: Set<String> = ["Darwin", "Foundation", "PackageDescription", "CompilerPluginSupport", "Swift", "Dispatch", "ObjectiveC", "os", "AppKit", "SwiftUI", "Combine",
                                "CoreFoundation", "CryptoKit", "Security", "Metal", "CoreGraphics", "CoreML", "Accelerate", "AVFoundation", "XCTest", "Testing", "OSLog", "UniformTypeIdentifiers",
                                "FoundationModels", "NaturalLanguage", "Vision", "WebKit", "StoreKit", "CoreData", "CloudKit", "Network", "CoreImage", "QuartzCore", "MetalKit", "Observation", "SwiftData", "Synchronization"]
    var compiler = [6, 4, 2]
    /// La cartella del pacchetto, per `Context.packageDirectory` e `#filePath`.
    var directory: URL?
    /// La configurazione che si compila: `debug` o `release`.
    var configuration = "debug"
    /// La piattaforma per cui valgono le condizioni `.when(platforms:)`.
    var platform = "iOS"

    /// La condizione di un `#if`.
    func holds(_ condition: String, tools: SemanticVersion, line: Int) throws -> Bool {
        var parser = Condition(tokens: try ManifestLexer.tokens(condition).map(\.kind), host: self, tools: tools, line: line)
        let result = try parser.or(0)
        guard parser.at == parser.tokens.count else { throw parser.fail() }
        return result
    }

    private struct Condition {
        let tokens: [ManifestToken.Kind]
        let host: ManifestHost
        let tools: SemanticVersion
        let line: Int
        var at = 0

        func fail() -> PackageManifestError { .unreadable("riga \(line): condizione #if non riconosciuta") }
        mutating func accept(_ text: String) -> Bool {
            guard at < tokens.count, tokens[at] == .punct(text) else { return false }
            at += 1
            return true
        }
        mutating func or(_ depth: Int) throws -> Bool {
            var result = try and(depth)
            while accept("||") { let other = try and(depth); result = result || other }
            return result
        }
        mutating func and(_ depth: Int) throws -> Bool {
            var result = try unary(depth)
            while accept("&&") { let other = try unary(depth); result = result && other }
            return result
        }
        mutating func unary(_ depth: Int) throws -> Bool {
            guard depth < 32 else { throw fail() }
            if accept("!") { return try !unary(depth + 1) }
            if accept("(") {
                let result = try or(depth + 1)
                guard accept(")") else { throw fail() }
                return result
            }
            guard at < tokens.count, case .identifier(let name) = tokens[at] else { throw fail() }
            at += 1
            if name == "true" || name == "false" { return name == "true" }
            guard accept("(") else { return name == "DEBUG" }
            var arguments: [ManifestToken.Kind] = []
            while !accept(")") {
                guard at < tokens.count else { throw fail() }
                arguments.append(tokens[at]); at += 1
            }
            var word = ""
            if case .identifier(let first)? = arguments.first { word = first }
            switch name {
            case "os": return host.system.contains(word)
            case "arch": return word == host.architecture
            case "canImport": return host.modules.contains(word)
            case "swift", "compiler":
                guard arguments.count == 2, case .punct(let op) = arguments[0], case .number(let text) = arguments[1] else { throw fail() }
                let wanted = text.split(separator: ".").map { Int($0) ?? 0 }
                // Con tools version 5 il manifest si compila nella modalità di Swift 5, che si presenta come 5.10.
                let found = name == "swift" && tools.major < 6 ? [5, 10] : host.compiler
                let isOlder = found.lexicographicallyPrecedes(wanted) && !wanted.starts(with: found)
                if op == ">=" { return !isOlder }
                if op == "<" { return isOlder }
                throw fail()
            default: return false
            }
        }
    }
}

/// Trasforma gli elementi in istruzioni. Non esegue niente; ciò che non conosce è un errore con il numero di riga.
struct ManifestParser {
    /// L'annidamento più profondo di parentesi, blocchi e operatori concatenati. Gli alberi si visitano e si liberano in
    /// modo ricorsivo: il limite li tiene lontani dalla fine dello stack.
    static let maxDepth = 200

    private let tokens: [ManifestToken]
    private var p = 0
    private var depth = 0
    /// Falso nell'intestazione di `if`, `for` e `switch`, dove `{` apre il blocco e non una chiusura.
    private var allowsTrailing = true
    /// Il più alto `$n` visto in ogni chiusura aperta.
    private var anonymous: [Int] = []

    private init(tokens: [ManifestToken]) { self.tokens = tokens }

    static func parse(source: String, host: ManifestHost, tools: SemanticVersion) throws -> [ManifestStatement] {
        var parser = ManifestParser(tokens: try activeTokens(ManifestLexer.tokens(source), host: host, tools: tools))
        var out: [ManifestStatement] = []
        while parser.current != nil { try parser.statement(into: &out) }
        return out
    }

    /// Toglie i rami di `#if` che non valgono.
    private static func activeTokens(_ tokens: [ManifestToken], host: ManifestHost, tools: SemanticVersion) throws -> [ManifestToken] {
        var out: [ManifestToken] = [], stack: [(outer: Bool, taken: Bool, active: Bool)] = []
        for token in tokens {
            let active = stack.last?.active ?? true
            guard case .directive(let name, let rest) = token.kind else {
                if active { out.append(token) }
                continue
            }
            switch name {
            case "if":
                let holds = try active && host.holds(rest, tools: tools, line: token.line)
                stack.append((active, holds, holds))
            case "elseif", "else":
                guard var top = stack.popLast() else { throw PackageManifestError.unreadable("riga \(token.line): #\(name) senza #if") }
                top.active = try top.outer && !top.taken && (name == "else" || host.holds(rest, tools: tools, line: token.line))
                top.taken = top.taken || top.active
                stack.append(top)
            case "endif":
                guard stack.popLast() != nil else { throw PackageManifestError.unreadable("riga \(token.line): #endif senza #if") }
            case "error" where active: throw PackageManifestError.unreadable("riga \(token.line): #error\(rest)")
            default: break
            }
        }
        guard stack.isEmpty else { throw PackageManifestError.unreadable("#if senza #endif") }
        return out
    }

    // MARK: Elementi

    private func fail(_ detail: String) -> PackageManifestError {
        .unreadable("riga \((current ?? tokens.last)?.line ?? 1): \(detail)")
    }

    private var current: ManifestToken? { p < tokens.count ? tokens[p] : nil }
    private func kind(_ offset: Int = 0) -> ManifestToken.Kind? { p + offset < tokens.count ? tokens[p + offset].kind : nil }
    private func sees(_ text: String, at offset: Int = 0) -> Bool { kind(offset) == .punct(text) }
    private func seesWord(_ word: String, at offset: Int = 0) -> Bool { kind(offset) == .identifier(word) }

    private mutating func accept(_ text: String) -> Bool {
        guard sees(text) else { return false }
        p += 1
        return true
    }
    private mutating func acceptWord(_ word: String) -> Bool {
        guard seesWord(word) else { return false }
        p += 1
        return true
    }
    private mutating func expect(_ text: String) throws { guard accept(text) else { throw fail("manca \(text)") } }
    private mutating func identifier() throws -> String {
        guard case .identifier(let name)? = kind() else { throw fail("manca un nome") }
        p += 1
        return name
    }

    /// Un livello in più nell'albero; chi lo apre lo richiude.
    private mutating func descend() throws {
        depth += 1
        guard depth <= Self.maxDepth else { throw fail("troppi livelli annidati") }
    }

    // MARK: Istruzioni

    private static let modifiers: Set<String> = ["private", "fileprivate", "internal", "public", "package", "open", "static", "mutating", "nonmutating", "final", "lazy", "override",
                                                 "nonisolated", "indirect", "convenience", "required", "weak", "unowned"]

    private mutating func block() throws -> [ManifestStatement] {
        let (entry, trailing) = (depth, allowsTrailing)
        defer { depth = entry; allowsTrailing = trailing }
        try descend()
        allowsTrailing = true
        try expect("{")
        var out: [ManifestStatement] = []
        while !accept("}") {
            guard current != nil else { throw fail("blocco non chiuso") }
            try statement(into: &out)
        }
        return out
    }

    /// Attributi e modificatori prima di una dichiarazione; restituisce se c'era `static` o `class`.
    private mutating func skipModifiers() throws -> Bool {
        var isStatic = false
        while true {
            if accept("@") {
                _ = try identifier()
                while accept(".") { _ = try identifier() }
                if sees("("), current?.afterSpace == false { try skipBalanced() }
                continue
            }
            // `package` è sia un modificatore sia il nome più comune della variabile principale.
            guard case .identifier(let word)? = kind(), Self.modifiers.contains(word), case .identifier(let next)? = kind(1) ?? .punct(""),
                  Self.modifiers.contains(next) || Self.declarations.contains(next) else {
                if case .identifier(let word)? = kind(), Self.modifiers.contains(word), word != "package", sees("(", at: 1) { p += 1; try skipBalanced(); continue }
                if case .identifier(let word)? = kind(), Self.modifiers.contains(word), sees("@", at: 1) { p += 1; isStatic = isStatic || word == "static"; continue }
                if seesWord("class"), case .identifier(let next)? = kind(1), ["func", "var", "let"].contains(next) { p += 1; isStatic = true; continue }
                return isStatic
            }
            p += 1
            if word == "static" { isStatic = true }
        }
    }

    private static let declarations: Set<String> = ["let", "var", "func", "struct", "class", "enum", "extension", "protocol", "typealias", "init", "import", "case", "subscript", "actor"]

    private mutating func statement(into out: inout [ManifestStatement]) throws {
        while accept(";") {}
        guard let first = current else { return }
        if sees("}") { return }
        let line = first.line
        func add(_ kind: ManifestStatement.Kind) { out.append(ManifestStatement(line: line, kind: kind)) }
        let isStatic = try skipModifiers()
        guard case .identifier(let word)? = kind() else { return add(try simple()) }
        // Una parola chiave seguita da `=`, `.` o `(` è una variabile con quel nome.
        switch word {
        case "import":
            p += 1
            _ = try identifier()
            if case .identifier? = kind(), current?.afterNewline == false { p += 1 }
            while accept(".") { _ = try identifier() }
        case "let", "var": try binding(line: line, into: &out)
        case "func":
            p += 1
            add(.function(try function(isStatic: isStatic)))
        case "struct", "class", "enum", "extension", "actor":
            p += 1
            add(.type(try type(form: word)))
        case "protocol":
            p += 1
            while !sees("{") { guard current != nil else { throw fail("protocollo incompleto") }; p += 1 }
            try skipBalanced()
        case "typealias":
            p += 1
            _ = try identifier()
            try expect("=")
            _ = try typeName()
        case "if": add(try conditional())
        case "switch": add(try selection())
        case "guard":
            p += 1
            let conditions = try self.conditions()
            guard acceptWord("else") else { throw fail("manca else") }
            add(.require(conditions, otherwise: try block()))
        case "for":
            p += 1
            let pattern = try self.pattern(binds: !seesWord("case"))
            if sees(":") { p += 1; _ = try typeName() }
            guard acceptWord("in") else { throw fail("manca in") }
            let sequence = try header()
            let filter = acceptWord("where") ? try header() : nil
            add(.each(pattern, in: sequence, where: filter, try block()))
        case "while":
            p += 1
            let conditions = try self.conditions()
            add(.loop(conditions, try block()))
        case "repeat":
            p += 1
            let body = try block()
            guard acceptWord("while") else { throw fail("manca while") }
            add(.repeated(body, while: try expression()))
        case "return":
            p += 1
            if current == nil || sees("}") || sees(";") || (current?.afterNewline == true && !continuesAfterReturn) { add(.exit(nil)) } else { add(.exit(try expression())) }
        case "break", "continue", "fallthrough":
            p += 1
            add(word == "break" ? .stop : word == "continue" ? .next : .fallThrough)
        case "do" where sees("{", at: 1):
            p += 1
            let body = try block()
            var rescue: [ManifestStatement]?
            while acceptWord("catch") {
                while !sees("{") { guard current != nil else { throw fail("catch incompleto") }; p += 1 }
                let next = try block()
                rescue = rescue ?? next
            }
            add(.attempt(body, rescue: rescue))
        case "throw":
            p += 1
            add(.raise(try expression()))
        case "defer" where sees("{", at: 1), "subscript", "infix", "prefix", "postfix": throw fail("\(word) non è previsto in un Package.swift")
        default: add(try simple())
        }
    }

    /// `return` seguito a capo da un'espressione vale come se fosse sulla stessa riga, tranne per una nuova istruzione.
    private var continuesAfterReturn: Bool {
        switch kind() {
        case .identifier(let word)?: !Self.declarations.contains(word) && !["if", "for", "while", "guard", "return", "case", "default"].contains(word)
        case .punct(let text)?: text == "." || text == "[" || text == "("
        default: true
        }
    }

    private mutating func simple() throws -> ManifestStatement.Kind {
        let target = try expression()
        for op in ["=", "+=", "-=", "*="] where accept(op) { return .assign(target, op, try expression()) }
        return .expression(target)
    }

    private mutating func binding(line: Int, into out: inout [ManifestStatement]) throws {
        let isVariable = seesWord("var")
        p += 1
        repeat {
            let pattern = try self.pattern(binds: true)
            let type = accept(":") ? try typeName() : ""
            if accept("=") {
                out.append(ManifestStatement(line: line, kind: .binding(pattern, type: type, try expression())))
                if isVariable, sees("{") { try skipBalanced() }
            } else if isVariable, sees("{"), case .bind(let name) = pattern {
                out.append(ManifestStatement(line: line, kind: .computed(name, type: type, try accessor())))
            } else {
                out.append(ManifestStatement(line: line, kind: .binding(pattern, type: type, nil)))
            }
        } while accept(",")
    }

    /// Il corpo di una proprietà calcolata, con o senza `get`.
    private mutating func accessor() throws -> [ManifestStatement] {
        guard seesWord("get", at: 1), sees("{", at: 2) else { return try block() }
        p += 2
        let body = try block()
        if seesWord("set") {
            p += 1
            if sees("(") { try skipBalanced() }
            try skipBalanced()
        }
        try expect("}")
        return body
    }

    private mutating func function(isStatic: Bool, isInit: Bool = false) throws -> ManifestFunction {
        var name = "init"
        if !isInit {
            if case .identifier? = kind() { name = try identifier() } else {
                name = ""
                while case .punct(let text)? = kind(), text != "(" { name += text; p += 1 }
            }
        }
        if accept("?") || accept("!") {}
        if sees("<") { try skipGenerics() }
        let parameters = try self.parameters()
        while acceptWord("async") || acceptWord("throws") || acceptWord("rethrows") {}
        let result = accept("->") ? try typeName() : ""
        if seesWord("where") { while !sees("{") { guard current != nil else { throw fail("funzione incompleta") }; p += 1 } }
        return ManifestFunction(name: name, parameters: parameters, result: result, body: try block(), isStatic: isStatic)
    }

    private mutating func parameters() throws -> [ManifestFunction.Parameter] {
        try expect("(")
        var out: [ManifestFunction.Parameter] = []
        while !accept(")") {
            while accept("@") { _ = try identifier() }
            let first = try identifier()
            var name = first
            if case .identifier(let second)? = kind() { name = second; p += 1 }
            try expect(":")
            let type = try typeName(), isVariadic = accept("...")
            out.append(.init(label: first == "_" ? nil : first, name: name, type: type, isVariadic: isVariadic, standard: accept("=") ? try nested() : nil))
            if !accept(",") { try expect(")"); break }
        }
        return out
    }

    private mutating func type(form: String) throws -> ManifestType {
        let entry = depth
        defer { depth = entry }
        try descend()
        var name = Self.normalized(try typeName())
        while !sees("{") {
            guard current != nil else { throw fail("tipo incompleto") }
            // `extension Array where Element == Target` vale come `extension [Target]`.
            if name == "Array", acceptWord("where"), acceptWord("Element"), accept("==") { name = "[\(Self.normalized(try typeName()))]" } else { p += 1 }
        }
        let result = ManifestType(name: name, form: form == "extension" ? nil : form)
        p += 1
        while !accept("}") {
            guard let token = current else { throw fail("tipo non chiuso") }
            let isStatic = try skipModifiers()
            guard case .identifier(let word)? = kind() else { if accept(";") { continue }; throw fail("dichiarazione non riconosciuta") }
            switch word {
            case "let", "var":
                var found: [ManifestStatement] = []
                try binding(line: token.line, into: &found)
                for item in found {
                    switch item.kind {
                    case .binding(.bind(let name), let type, let value):
                        if isStatic { result.statics[name] = (type, value) } else { result.stored.append((name, type, value)) }
                    case .computed(let name, let type, let body):
                        if isStatic { result.staticComputed[name] = (type, body) } else { result.computed[name] = (type, body) }
                    default: throw fail("proprietà non riconosciuta")
                    }
                }
            case "func":
                p += 1
                let function = try self.function(isStatic: isStatic)
                result.functions[function.name, default: []].append(function)
            case "init":
                p += 1
                result.functions["init", default: []].append(try function(isStatic: true, isInit: true))
            case "case":
                p += 1
                repeat {
                    let name = try identifier()
                    if sees("(") { try skipBalanced() }
                    result.cases.append((name, accept("=") ? try nested() : nil))
                } while accept(",")
            case "struct", "class", "enum", "actor", "extension":
                p += 1
                result.nested.append(try type(form: word))
            case "typealias":
                p += 1
                _ = try identifier()
                try expect("=")
                _ = try typeName()
            default: throw fail("\(word) non riconosciuto")
            }
        }
        return result
    }

    private mutating func conditional() throws -> ManifestStatement.Kind {
        let entry = depth
        defer { depth = entry }
        var branches: [(conditions: [ManifestStatement.Condition], body: [ManifestStatement])] = []
        while true {
            p += 1
            try descend()
            let conditions = try self.conditions()
            branches.append((conditions, try block()))
            guard acceptWord("else") else { return .when(branches, otherwise: nil) }
            if !seesWord("if") { return .when(branches, otherwise: try block()) }
        }
    }

    private mutating func conditions() throws -> [ManifestStatement.Condition] {
        var out: [ManifestStatement.Condition] = []
        repeat {
            if seesWord("let") || seesWord("var") {
                p += 1
                let name = try identifier()
                if accept(":") { _ = try typeName() }
                // `if let x` da solo riprende la variabile con lo stesso nome.
                out.append(.match(.some(.bind(name)), accept("=") ? try header() : .name(name)))
            } else if acceptWord("case") {
                let pattern = try self.pattern(binds: false)
                try expect("=")
                out.append(.match(pattern, try header()))
            } else if seesWord("#available") || seesWord("#unavailable") {
                let isAvailable = seesWord("#available")
                p += 1
                try skipBalanced()
                out.append(.test(.bool(isAvailable)))
            } else { out.append(.test(try header())) }
        } while accept(",")
        return out
    }

    private mutating func selection() throws -> ManifestStatement.Kind {
        p += 1
        let subject = try header()
        try expect("{")
        var cases: [ManifestStatement.Case] = []
        while !accept("}") {
            if accept("@") { _ = try identifier() }
            var patterns: [(pattern: ManifestPattern, condition: ManifestExpr?)] = []
            if acceptWord("case") {
                repeat {
                    let pattern = try self.pattern(binds: false)
                    patterns.append((pattern, acceptWord("where") ? try nested() : nil))
                } while accept(",")
            } else if !acceptWord("default") { throw fail("manca case") }
            try expect(":")
            var body: [ManifestStatement] = []
            let trailing = allowsTrailing
            allowsTrailing = true
            while !seesWord("case") && !(seesWord("default") && sees(":", at: 1)) && !sees("}") && !(sees("@") && seesWord("unknown", at: 1)) {
                guard current != nil else { throw fail("switch non chiuso") }
                try statement(into: &body)
            }
            allowsTrailing = trailing
            cases.append(.init(patterns: patterns, body: body))
        }
        return .select(subject, cases)
    }

    // MARK: Modelli

    private mutating func pattern(binds: Bool) throws -> ManifestPattern {
        let entry = depth
        defer { depth = entry }
        try descend()
        var result: ManifestPattern
        if seesWord("let") || seesWord("var") { p += 1; result = try pattern(binds: true) }
        else if seesWord("case") { p += 1; result = try pattern(binds: false) }
        else if acceptWord("is") { result = .type(try typeName()) }
        else if sees("("), binds || isTuplePattern { result = .tuple(try patternList(binds: binds)) }
        else if sees("."), case .identifier(let name)? = kind(1), !sees(".", at: 2) {
            p += 2
            result = .enumCase(name, sees("(") ? try patternList(binds: binds) : [])
        } else if binds, case .identifier(let name)? = kind() {
            p += 1
            // `case let Tipo.caso(x)`
            if sees("."), case .identifier(let member)? = kind(1) {
                p += 2
                result = .enumCase(member, sees("(") ? try patternList(binds: true) : [])
            } else { result = name == "_" ? .any : .bind(name) }
        } else if seesWord("_") { p += 1; result = .any }
        else {
            let value = try nested()
            switch value {
            case .member(_, let name): result = .enumCase(name, [])
            default: result = .value(value)
            }
        }
        if sees("?"), current?.afterSpace == false { p += 1; result = .some(result) }
        return result
    }

    private var isTuplePattern: Bool {
        var level = 0, at = 0
        while let token = kind(at) {
            if token == .punct("(") { level += 1 }
            if token == .punct(")") { level -= 1; if level == 0 { return false } }
            if level == 1, token == .punct(",") { return true }
            at += 1
        }
        return false
    }

    private mutating func patternList(binds: Bool) throws -> [(label: String?, pattern: ManifestPattern)] {
        try expect("(")
        var out: [(label: String?, pattern: ManifestPattern)] = []
        while !accept(")") {
            var label: String?
            if case .identifier(let name)? = kind(), sees(":", at: 1) { label = name; p += 2 }
            out.append((label, try pattern(binds: binds)))
            if !accept(",") { try expect(")"); break }
        }
        return out
    }

    // MARK: Tipi

    /// Un solo modo di scrivere ogni tipo: `PackageDescription.Target?` → `Target`, `Array<String>` → `[String]`.
    static func normalized(_ type: String) -> String {
        var type = type.replacingOccurrences(of: "PackageDescription.", with: "").replacingOccurrences(of: "Swift.", with: "")
        while type.hasSuffix("?") { type.removeLast() }
        if type.hasPrefix("Array<"), type.hasSuffix(">") { type = "[" + normalized(String(type.dropFirst(6).dropLast())) + "]" }
        return type
    }

    private mutating func typeName() throws -> String {
        var out = ""
        while true {
            while accept("@") { _ = try identifier(); if sees("("), current?.afterSpace == false { try skipBalanced() } }
            if case .identifier(let word)? = kind(), ["inout", "some", "any", "borrowing", "consuming", "sending", "repeat", "each"].contains(word) { p += 1; continue }
            if sees("[") || sees("(") {
                let start = p
                try skipBalanced()
                out += tokens[start..<p].map(Self.text).joined()
            } else {
                out += try identifier()
                while true {
                    if sees("<") {
                        let start = p
                        try skipGenerics()
                        out += tokens[start..<p].map(Self.text).joined()
                    }
                    guard sees("."), case .identifier(let name)? = kind(1) else { break }
                    p += 2
                    out += "." + name
                }
            }
            while (sees("?") || sees("!")), current?.afterSpace == false { p += 1; out += "?" }
            if seesWord("throws") || seesWord("async") { p += 1 }
            guard sees("->") || sees("&") else { return out }
            out += sees("&") ? "&" : "->"
            p += 1
        }
    }

    private static func text(_ token: ManifestToken) -> String {
        switch token.kind {
        case .identifier(let text), .number(let text), .punct(let text): text
        default: ""
        }
    }

    private mutating func skipGenerics() throws {
        var level = 0
        repeat {
            guard current != nil else { throw fail("tipo generico non chiuso") }
            if sees("<") { level += 1 }
            if sees(">") { level -= 1 }
            p += 1
        } while level > 0
    }

    private mutating func skipBalanced() throws {
        var level = 0
        repeat {
            guard case let token? = kind() else { throw fail("parentesi non chiusa") }
            if [.punct("("), .punct("["), .punct("{")].contains(token) { level += 1 }
            if [.punct(")"), .punct("]"), .punct("}")].contains(token) { level -= 1 }
            p += 1
        } while level > 0
    }

    // MARK: Espressioni

    /// L'espressione nell'intestazione di un blocco: `{` non è una chiusura.
    private mutating func header() throws -> ManifestExpr {
        let before = allowsTrailing
        defer { allowsTrailing = before }
        allowsTrailing = false
        return try expression()
    }

    /// Fra parentesi le chiusure sono di nuovo ammesse.
    private mutating func nested() throws -> ManifestExpr {
        let before = allowsTrailing
        defer { allowsTrailing = before }
        allowsTrailing = true
        return try expression()
    }

    private mutating func expression() throws -> ManifestExpr {
        let entry = depth
        defer { depth = entry }
        try descend()
        let condition = try binary(0)
        guard sees("?"), current?.afterSpace == true else { return condition }
        p += 1
        let yes = try expression()
        try expect(":")
        return .ternary(condition, yes, try expression())
    }

    private static let precedence: [[String]] = [["||"], ["&&"], ["==", "!=", "<", ">", "<=", ">=", "===", "!==", "~="], ["??"], ["..<", "..."], ["+", "-"], ["*", "/", "%"]]

    private mutating func binary(_ level: Int) throws -> ManifestExpr {
        guard level < Self.precedence.count else { return try prefix() }
        if level == 4, sees("...") || sees("..<"), case .punct(let op)? = kind() {
            p += 1
            return .range(nil, op, try binary(5))
        }
        let entry = depth
        defer { depth = entry }
        var left = try binary(level + 1)
        while case .punct(let op)? = kind(), Self.precedence[level].contains(op) {
            // `-x` a capo è una nuova espressione, `a - b` no.
            if op == "-", current?.afterSpace == true, p + 1 < tokens.count, !tokens[p + 1].afterSpace { break }
            p += 1
            try descend()
            if level == 4 {
                let isOpen = sees(")") || sees("]") || sees(",") || sees("{") || current == nil || (current?.afterNewline ?? true)
                left = .range(left, op, isOpen ? nil : try binary(level + 1))
            } else if op == "??" { return .binary(left, op, try binary(level)) }
            else { left = .binary(left, op, try binary(level + 1)) }
        }
        if level == 4 {
            while true {
                if acceptWord("as") {
                    if sees("?") || sees("!") { p += 1 }
                    try descend()
                    left = .cast(left, type: try typeName(), isTest: false)
                } else if acceptWord("is") {
                    try descend()
                    left = .cast(left, type: try typeName(), isTest: true)
                } else { break }
            }
        }
        return left
    }

    private mutating func prefix() throws -> ManifestExpr {
        let entry = depth
        defer { depth = entry }
        try descend()
        if accept("!") { return .not(try prefix()) }
        if accept("-") { return .negative(try prefix()) }
        if accept("&") { return .reference(try identifier()) }
        if acceptWord("await") { return try prefix() }
        if seesWord("try") {
            p += 1
            if accept("?") { return .attempt(try expression()) }
            _ = accept("!")
            return try expression()
        }
        return try postfix()
    }

    private mutating func postfix() throws -> ManifestExpr {
        var expr = try primary()
        while let token = current {
            if sees("."), case let next? = kind(1) {
                p += 2
                try descend()
                switch next {
                case .identifier(let name): expr = .member(expr, name)
                // `$0.0.1`: il lettore dei numeri ha preso «0.1» tutto insieme.
                case .number(let text): for part in text.split(separator: ".") { expr = .member(expr, String(part)) }
                default: throw fail("membro non riconosciuto")
                }
            } else if sees("("), !token.afterNewline, let end = referenceEnd {
                // `funzione(_:)` è la funzione stessa, non una chiamata.
                p = end
            } else if sees("("), !token.afterNewline {
                let args = try arguments("(", ")") + trailingClosures()
                try descend()
                expr = .call(expr, args, line: token.line)
            } else if sees("["), !token.afterSpace {
                try descend()
                expr = .index(expr, try arguments("[", "]"))
            } else if sees("{"), allowsTrailing, !token.afterNewline, Self.isCallable(expr) {
                try descend()
                expr = .call(expr, try trailingClosures(), line: token.line)
            } else if sees("?") || sees("!"), !token.afterSpace {
                // Un valore assente si propaga da sé: non serve segnarlo.
                p += 1
            } else if sees("<"), !token.afterSpace, case .name(let name) = expr, name.first?.isUppercase == true, isGenericCall {
                try skipGenerics()
            } else { return expr }
        }
        return expr
    }

    /// La fine di `(_:nome:)`, se è quello che segue.
    private var referenceEnd: Int? {
        var at = 1
        while case .identifier? = kind(at), sees(":", at: at + 1) { at += 2 }
        return at > 1 && sees(")", at: at) ? p + at + 1 : nil
    }

    private static func isCallable(_ e: ManifestExpr) -> Bool {
        switch e {
        case .name, .member, .implicit: true
        default: false
        }
    }

    /// `Set<String>()`: dopo i parametri del tipo c'è una parentesi.
    private var isGenericCall: Bool {
        var level = 0, at = 0
        while case let token? = kind(at) {
            switch token {
            case .punct("<"): level += 1
            case .punct(">"): level -= 1
            case .identifier, .punct("."), .punct(","), .punct("["), .punct("]"), .punct(":"), .punct("?"): break
            default: return false
            }
            at += 1
            if level == 0 { return kind(at) == .punct("(") || kind(at) == .punct(".") }
        }
        return false
    }

    private mutating func primary() throws -> ManifestExpr {
        guard let token = current else { throw fail("il file finisce a metà di un'espressione") }
        switch token.kind {
        case .string(let pieces):
            p += 1
            return .string(try pieces.map { piece in
                switch piece {
                case .text(let text): return .text(text)
                case .code(let inner):
                    var parser = ManifestParser(tokens: inner)
                    parser.depth = depth
                    parser.anonymous = [0]
                    let value = try parser.expression()
                    if let last = anonymous.indices.last { anonymous[last] = max(anonymous[last], parser.anonymous[0]) }
                    return .code(value)
                }
            })
        case .number(let text):
            p += 1
            if let value = Int(text) { return .integer(value) }
            if text.hasPrefix("0x"), let value = Int(text.dropFirst(2), radix: 16) { return .integer(value) }
            guard let value = Double(text) else { throw fail("numero non riconosciuto") }
            return .double(value)
        case .identifier(let name):
            if name == "if" { return .statement(ManifestStatement(line: token.line, kind: try conditional())) }
            if name == "switch" { return .statement(ManifestStatement(line: token.line, kind: try selection())) }
            p += 1
            if name.hasPrefix("$"), let index = Int(name.dropFirst()), let last = anonymous.indices.last { anonymous[last] = max(anonymous[last], index + 1) }
            switch name {
            case "true": return .bool(true)
            case "false": return .bool(false)
            case "nil": return .null
            default: return .name(name)
            }
        case .punct("."):
            p += 1
            return .implicit(try identifier())
        case .punct("["):
            p += 1
            return try collection()
        case .punct("("):
            let items = try arguments("(", ")")
            return items.count == 1 && items[0].label == nil ? items[0].value : .tuple(items)
        case .punct("{"): return .closure(try closure())
        case .punct("\\"):
            p += 1
            if case .identifier? = kind() { _ = try typeName(); return .keyPath([]) }
            var names: [String] = []
            while accept(".") { names.append(try identifier()); _ = accept("?") }
            return .keyPath(names)
        case .punct(let text): throw fail("\(text) inatteso")
        case .directive(let name, _): throw fail("#\(name) inatteso")
        }
    }

    private mutating func collection() throws -> ManifestExpr {
        if accept(":") { try expect("]"); return .dictionary([]) }
        var items: [ManifestExpr] = [], pairs: [(ManifestExpr, ManifestExpr)] = []
        while !accept("]") {
            let item = try nested()
            if accept(":") { pairs.append((item, try nested())) } else { items.append(item) }
            if !accept(",") { try expect("]"); break }
        }
        guard items.isEmpty || pairs.isEmpty else { throw fail("elenco non riconosciuto") }
        return pairs.isEmpty ? .array(items) : .dictionary(pairs)
    }

    private mutating func arguments(_ open: String, _ close: String) throws -> [ManifestArgument] {
        try expect(open)
        var args: [ManifestArgument] = []
        while !accept(close) {
            var label: String?
            if case .identifier(let name)? = kind(), sees(":", at: 1) { label = name; p += 2 }
            args.append(ManifestArgument(label: label, value: try nested()))
            if !accept(",") { try expect(close); break }
        }
        return args
    }

    private mutating func trailingClosures() throws -> [ManifestArgument] {
        guard allowsTrailing, sees("{"), current?.afterNewline == false else { return [] }
        var out = [ManifestArgument(label: nil, value: .closure(try closure()))]
        while case .identifier(let name)? = kind(), sees(":", at: 1), sees("{", at: 2) {
            p += 2
            out.append(ManifestArgument(label: name, value: .closure(try closure())))
        }
        return out
    }

    private mutating func closure() throws -> ManifestFunction {
        let (entry, trailing) = (depth, allowsTrailing)
        defer { depth = entry; allowsTrailing = trailing }
        try descend()
        allowsTrailing = true
        try expect("{")
        var parameters: [ManifestFunction.Parameter] = []
        if let end = closureHeader {
            if sees("[") { try skipBalanced() }
            let isList = accept("(")
            while p < end, case .identifier(let name)? = kind() {
                p += 1
                let type = isList && accept(":") ? try typeName() : ""
                parameters.append(.init(label: nil, name: name, type: type, isVariadic: false, standard: nil))
                guard accept(",") else { break }
            }
            p = end + 1
        }
        anonymous.append(0)
        var body: [ManifestStatement] = []
        while !accept("}") {
            guard current != nil else { throw fail("chiusura non terminata") }
            try statement(into: &body)
        }
        let used = anonymous.removeLast()
        if parameters.isEmpty { parameters = (0..<min(used, 10)).map { .init(label: nil, name: "$\($0)", type: "", isVariadic: false, standard: nil) } }
        return ManifestFunction(name: "", parameters: parameters, result: "", body: body, isStatic: false)
    }

    /// La posizione di `in`, se la chiusura dichiara i parametri.
    private var closureHeader: Int? {
        var at = p, level = 0
        while at < tokens.count {
            switch tokens[at].kind {
            case .identifier("in") where level == 0: return at
            case .punct("("), .punct("["): level += 1
            case .punct(")"), .punct("]"): level -= 1; if level < 0 { return nil }
            case .identifier(let word) where level == 0 && (Self.declarations.contains(word) || ["for", "if", "return", "guard", "switch", "while", "try"].contains(word)): return nil
            case .identifier, .punct(","), .punct(":"), .punct("->"), .punct("."), .punct("?"), .punct("<"), .punct(">"), .punct("@"): break
            default: if level == 0 { return nil }
            }
            at += 1
        }
        return nil
    }
}
