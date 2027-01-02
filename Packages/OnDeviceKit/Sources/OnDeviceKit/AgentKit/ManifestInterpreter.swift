// SPDX-License-Identifier: Apache-2.0
// Derivato da AgentKit 0.4.1 (Blackpaw Studio). Modificato: messaggi in italiano, vedi NOTICE.

import Foundation

/// Legge il `Package` creato dal manifest e ne fa un `PackageManifest`, con le condizioni su piattaforma e configurazione già
/// valutate. Guarda solo gli argomenti che conosce; uno scritto male è `unreadable`.
struct ManifestInterpreter {
    private let source: String
    private let host: ManifestHost
    private let toolsVersion: SemanticVersion
    /// I trait attivi senza che nessuno li chieda.
    private var traits: Set<String> = []

    init(source: String, host: ManifestHost = ManifestHost()) throws {
        self.source = source
        self.host = host
        toolsVersion = try Self.toolsVersion(of: source)
    }

    /// Gli alberi del manifest si visitano in modo ricorsivo: lo stack di un'attività non basta per quelli più complessi.
    func manifest() throws -> PackageManifest {
        final class Box: @unchecked Sendable { var result: Result<PackageManifest, Error>? }
        let box = Box(), done = DispatchSemaphore(value: 0), me = self
        let thread = Thread {
            box.result = Result {
                var me = me
                return try me.build(ManifestRuntime.package(from: ManifestParser.parse(source: me.source, host: me.host, tools: me.toolsVersion), host: me.host).fields)
            }
            done.signal()
        }
        thread.stackSize = 32 << 20
        thread.start()
        done.wait()
        return try box.result!.get()
    }

    // MARK: Tools version

    /// The version in `swift-tools-version`, even one newer than this compiler; nil when it can't be read.
    static func declaredToolsVersion(of source: String) -> SemanticVersion? { (try? readToolsVersion(of: source))?.version }

    private static func toolsVersion(of source: String) throws -> SemanticVersion {
        let (version, text) = try readToolsVersion(of: source)
        guard version <= ManifestLimits.maxToolsVersion else { throw PackageManifestError.needsNewerSwift(tools: text) }
        return version
    }

    private static func readToolsVersion(of source: String) throws -> (version: SemanticVersion, text: String) {
        // Di norma è la prima riga, ma qualche pacchetto ha un `import` prima.
        let comments = source.split(whereSeparator: \.isNewline).lazy.map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.hasPrefix("//") }
        guard let body = comments.map({ $0.dropFirst(2).trimmingCharacters(in: .whitespaces) }).first(where: { $0.hasPrefix("swift-tools-version") }) else {
            throw PackageManifestError.unreadable("manca la riga swift-tools-version")
        }
        var rest = body.dropFirst("swift-tools-version".count).drop { $0 == ":" || $0 == " " }
        let digits = rest.prefix { $0.isNumber || $0 == "." }
        rest = digits
        let parts = digits.split(separator: ".").map { Int($0) }
        guard (1...3).contains(parts.count), !parts.contains(nil) else { throw PackageManifestError.unreadable("swift-tools-version non valida") }
        let n = parts.compactMap { $0 } + [0, 0]
        return (SemanticVersion(n[0], n[1], parts.count == 3 ? n[2] : 0), parts.count >= 2 ? "\(n[0]).\(n[1])" : "\(n[0])")
    }

    // MARK: Build

    private mutating func build(_ args: [ManifestField]) throws -> PackageManifest {
        let name = try string(args.value("name"))
        let products = try array(args.value("products")).map(product)
        let dependencies = try array(args.value("dependencies")).map(dependency)
        traits = try enabledTraits(args.value("traits"))
        let targets = try array(args.value("targets")).map(target)
        let modeExpr = args.value("swiftLanguageModes") ?? args.value("swiftLanguageVersions")
        let modes = try modeExpr.map { try array($0).map(languageMode) } ?? []
        var manifest = PackageManifest(name: name, toolsVersion: toolsVersion, defaultLocalization: try defaultLocalization(args.value("defaultLocalization")),
                               products: products, dependencies: dependencies,
                               targets: targets, languageMode: modes.max())
        manifest.cStandard = try args.value("cLanguageStandard").map(clangStandard)
        manifest.cxxStandard = try args.value("cxxLanguageStandard").map(clangStandard)
        return manifest
    }

    private func fail(_ detail: String) -> PackageManifestError { .unreadable(detail) }

    // MARK: Valori

    private func known(_ value: ManifestValue?) throws -> ManifestValue {
        guard let value else { throw fail("manca un argomento") }
        if case .unknown(let why) = value { throw fail(why) }
        return value
    }

    private func string(_ e: ManifestValue?) throws -> String {
        guard case .string(let value) = try known(e) else { throw fail("serve un testo") }
        return value
    }

    private func array(_ e: ManifestValue?) throws -> [ManifestValue] {
        guard let e else { return [] }
        guard case .array(let items) = try known(e) else { throw fail("serve un elenco") }
        return items
    }

    private func strings(_ e: ManifestValue?) throws -> [String] { try array(e).map { try string($0) } }

    /// `.nome(argomenti)` → ("nome", argomenti); `.nome` → ("nome", []).
    private func call(_ e: ManifestValue) throws -> (name: String, args: [ManifestField]) {
        guard case .node(let node) = try known(e) else { throw fail("valore non riconosciuto") }
        return (node.kind, node.fields)
    }

    /// I trait predefiniti, con quelli che attivano a catena.
    private func enabledTraits(_ e: ManifestValue?) throws -> Set<String> {
        var enables: [String: [String]] = [:]
        for item in try array(e) {
            if case .string(let name) = item { enables[name] = []; continue }
            let (kind, args) = try call(item)
            enables[kind == "default" ? "default" : try string(args.value("name") ?? args.first?.value)] = try strings(args.value("enabledTraits"))
        }
        var found: Set<String> = [], queue = ["default"]
        while let name = queue.popLast() { for next in enables[name] ?? [] where found.insert(next).inserted { queue.append(next) } }
        return found
    }

    // MARK: Products and dependencies

    private func product(_ e: ManifestValue) throws -> PackageManifest.Product {
        let (kind, args) = try call(e)
        let k: PackageManifest.Product.Kind
        switch kind {
        case "library": k = .library
        case "executable": k = .executable
        case "plugin": k = .plugin
        default: throw fail("prodotto sconosciuto .\(kind)")
        }
        return PackageManifest.Product(name: try string(args.value("name")), kind: k, targets: try strings(args.value("targets")))
    }

    private func dependency(_ e: ManifestValue) throws -> PackageManifest.Dependency {
        let (kind, args) = try call(e)
        var result = try dependency(kind, args)
        result.name = try args.value("name").map { try string($0) }
        return result
    }

    private func dependency(_ kind: String, _ args: [ManifestField]) throws -> PackageManifest.Dependency {
        guard kind == "package" else { throw fail("dipendenza sconosciuta .\(kind)") }
        if let path = args.value("path") {
            // Il percorso serve a `LocalPackages`, che trasforma la dipendenza in un pacchetto del progetto.
            return .init(url: LocalPackages.pathPrefix + (try string(path)), requirement: .unsupported("è una dipendenza locale che non si riesce a trovare"))
        }
        if args.value("id") != nil {
            return .init(url: "", requirement: .unsupported("usa un registro di pacchetti, non supportato"))
        }
        let url = try string(args.value("url"))
        for label in ["branch", "revision"] {
            if let value = args.value(label) { return .init(url: url, requirement: .reference(try string(value), isRevision: label == "revision")) }
        }
        if let from = args.value("from") { return .init(url: url, requirement: .versions(.upToNextMajor(from: try version(from)))) }
        if let exact = args.value("exact") { return .init(url: url, requirement: .versions(.exact(try version(exact)))) }
        guard let spec = args.first(where: { $0.label == nil })?.value else {
            throw fail("dipendenza senza versione")
        }
        return .init(url: url, requirement: .versions(try requirement(spec)))
    }

    /// A version literal.
    private func version(_ e: ManifestValue?) throws -> SemanticVersion {
        // `"1.2.3"`, `Version("1.2.3")` e `Version(1, 2, 3)`.
        var text = ""
        if case .node(let node)? = e {
            let numbers = node.fields.compactMap { if case .integer(let number) = $0.value { String(number) } else { nil } }
            text = numbers.count >= 3 ? numbers.prefix(3).joined(separator: ".") : try string(node.fields.first?.value)
        } else { text = try string(e) }
        guard text.filter({ $0 == "." }).count >= 2, let v = SemanticVersion(written: text) else { throw fail("versione non valida \(text)") }
        return v
    }

    private func requirement(_ e: ManifestValue) throws -> VersionRequirement {
        switch try known(e) {
        case .range(let l, let op, let r):
            let lower = try version(l), upper = try version(r)
            let range = VersionRequirement.range(lower, upTo: upper, inclusive: op == "...")
            guard !range.isEmpty else { throw fail("intervallo di versioni vuoto") }
            return range
        case let call:
            let (kind, args) = try self.call(call)
            switch kind {
            case "branch", "revision":
                guard case .versions(let found) = PackageManifest.Dependency.Requirement.reference(try string(args.first?.value), isRevision: kind == "revision") else { throw fail("valore non valido per .\(kind)") }
                return found
            case "upToNextMajor": return .upToNextMajor(from: try version(args.value("from")))
            case "upToNextMinor": return .upToNextMinor(from: try version(args.value("from")))
            case "exact": return .exact(try version(args.first?.value))
            default: throw fail("versione sconosciuta .\(kind)")
            }
        }
    }

    // MARK: Targets

    private func target(_ e: ManifestValue) throws -> PackageManifest.Target {
        let (kindName, args) = try call(e)
        let kind: PackageManifest.Target.Kind
        switch kindName {
        case "target": kind = .regular
        case "executableTarget": kind = .executable
        case "testTarget": kind = .test
        case "binaryTarget": kind = .binary
        case "macro": kind = .macro
        case "plugin": kind = .plugin
        case "systemLibrary": kind = .systemLibrary
        default: throw fail("target sconosciuto .\(kindName)")
        }
        var settings = try self.settings(from: try array(args.value("swiftSettings")))
        // Il compilatore conosce i trait attivi come condizioni.
        settings.flags += traits.sorted().map { ["-D\($0)"] }
        let (resources, unsupportedRules) = try resourceRules(args.value("resources"))
        settings.unsupported += unsupportedRules
        var result = PackageManifest.Target(
            name: try string(args.value("name")), kind: kind,
            dependencies: try array(args.value("dependencies")).compactMap(targetDependency),
            path: try args.value("path").map { try string($0) },
            exclude: try strings(args.value("exclude")),
            sources: try args.value("sources").map { try strings($0) },
            resources: resources,
            publicHeadersPath: try args.value("publicHeadersPath").map { try string($0) },
            hasCSettings: !(try array(args.value("cSettings")) + array(args.value("cxxSettings"))).isEmpty,
            plugins: try array(args.value("plugins")).map(plugin).filter { !BuildPlugins.onlyChecks($0.name) },
            settings: settings)
        for (label, list) in [("cSettings", \PackageManifest.ClangSettings.c), ("cxxSettings", \.cxx)] {
            for item in try array(args.value(label)) { try addClangSetting(item, to: &result.clang, flags: list) }
        }
        if kind == .binary {
            result.binaryURL = try args.value("url").map { try string($0) }
            result.checksum = try args.value("checksum").map { try string($0) }
        }
        for item in try array(args.value("linkerSettings")) { try addLinkerSetting(item, to: &result.linker) }
        return result
    }

    /// `.plugin(name: "X", package: "Y")`, oppure solo il nome.
    private func plugin(_ e: ManifestValue) throws -> PackageManifest.PluginUse {
        if let name = try? string(e) { return .init(name: name, package: nil) }
        let (_, args) = try call(e)
        return .init(name: try string(args.value("name")), package: try args.value("package").map { try string($0) })
    }

    private func applies(_ args: [ManifestField]) throws -> Bool {
        guard let condition = args.last(where: { call(ifCondition: $0.value) }) else { return true }
        return try evaluate(condition: condition.value)
    }

    private func addClangSetting(_ item: ManifestValue, to settings: inout PackageManifest.ClangSettings, flags: WritableKeyPath<PackageManifest.ClangSettings, [String]>) throws {
        let (kind, args) = try call(item)
        guard try applies(args) else { return }
        let first = args.first { $0.label == nil && !call(ifCondition: $0.value) }?.value
        switch kind {
        case "define":
            let value = try args.value("to").map { "=\(try string($0))" } ?? "=1"
            settings[keyPath: flags].append("-D\(try string(first))\(value)")
        case "headerSearchPath": settings.headerSearchPaths.append(try string(first))
        case "unsafeFlags": settings[keyPath: flags] += try strings(first)
        case "treatAllWarnings", "treatWarning", "enableWarning", "disableWarning": break
        default: throw fail("impostazione sconosciuta .\(kind)")
        }
    }

    private func addLinkerSetting(_ item: ManifestValue, to settings: inout PackageManifest.LinkerSettings) throws {
        let (kind, args) = try call(item)
        guard try applies(args) else { return }
        let first = args.first { $0.label == nil && !call(ifCondition: $0.value) }?.value
        switch kind {
        case "linkedLibrary": settings.libraries.append(try string(first))
        case "linkedFramework": settings.frameworks.append(try string(first))
        case "unsafeFlags":
            let options = LinkerOptions(try strings(first))
            settings.libraries += options.libraries
            settings.frameworks += options.frameworks + options.weakFrameworks
        default: throw fail("impostazione sconosciuta .\(kind)")
        }
    }

    /// `.c11`, `.gnu17`, `.cxx20`, `.gnucxx2b`, `.iso9899_1999`.
    private func clangStandard(_ e: ManifestValue) throws -> String {
        try call(e).name.replacingOccurrences(of: "gnucxx", with: "gnu++").replacingOccurrences(of: "cxx", with: "c++").replacingOccurrences(of: "iso9899_", with: "iso9899:")
    }

    /// `.process("Resources")`, anche con `localization:`, `.copy("data")` ed `.embedInCode("file")`.
    private func resourceRules(_ e: ManifestValue?) throws -> (rules: [PackageManifest.ResourceRule], unsupported: [String]) {
        var rules: [PackageManifest.ResourceRule] = []
        var unsupported: [String] = []
        for item in try array(e) {
            let (kind, args) = try call(item)
            switch kind {
            case "process" where args.contains(where: { $0.label == "localization" }):
                let path = try string(args.first { $0.label == nil }?.value), place = try call(args.value("localization") ?? item).name
                rules.append(.localized(path, isBase: place == "base"))
            case "embedInCode": rules.append(.embedInCode(try string(args.first { $0.label == nil }?.value)))
            case "process": rules.append(.process(try string(args.first { $0.label == nil }?.value)))
            case "copy": rules.append(.copy(try string(args.first { $0.label == nil }?.value)))
            default: unsupported.append("usa la regola .\(kind) per le risorse, non supportata")
            }
        }
        return (rules, unsupported)
    }

    /// `"en"`, `.init("en")` or `LanguageTag("en")`.
    private func defaultLocalization(_ e: ManifestValue?) throws -> String? {
        guard let e else { return nil }
        if case .node(let node) = try known(e) { let args = node.fields; return try string(args.first { $0.label == nil }?.value) }
        return try string(e)
    }

    /// nil when the dependency's platform condition excludes iOS.
    private func targetDependency(_ e: ManifestValue) throws -> PackageManifest.TargetDependency? {
        if case .string(let name) = try known(e) { return .byName(name) }
        let (kind, args) = try call(e)
        if let condition = args.value("condition"), try !evaluate(condition: condition) { return nil }
        switch kind {
        case "target", "targetItem": return .target(try string(args.value("name")))
        case "byName", "byNameItem": return .byName(try string(args.value("name")))
        case "product", "productItem": return .product(name: try string(args.value("name")), package: try string(args.value("package")))
        default: throw fail("dipendenza sconosciuta .\(kind)")
        }
    }

    // MARK: Settings

    private func settings(from items: [ManifestValue]) throws -> PackageManifest.Settings {
        var result = PackageManifest.Settings()
        for item in items {
            let (kind, args) = try call(item)
            let unconditional = args.filter { $0.label == nil }
            if let condition = args.last(where: { call(ifCondition: $0.value) }) , try !evaluate(condition: condition.value) { continue }
            switch kind {
            case "define":
                result.flags.append(["-D\(try string(unconditional.first?.value))"])
            case "enableUpcomingFeature":
                result.flags.append(["-enable-upcoming-feature", try string(unconditional.first?.value)])
            case "enableExperimentalFeature":
                result.flags.append(["-enable-experimental-feature", try string(unconditional.first?.value)])
            case "swiftLanguageMode", "swiftLanguageVersion":
                guard let mode = unconditional.first?.value else { throw fail("manca la versione del linguaggio") }
                result.languageMode = try languageMode(mode)
            case "unsafeFlags":
                var words = try strings(unconditional.first?.value)
                if let at = words.firstIndex(of: "-swift-version"), at + 1 < words.count {
                    result.languageMode = words[at + 1].hasPrefix("6") ? 6 : 5
                    words.removeSubrange(at...(at + 1))
                }
                let (options, unknown) = SwiftModuleOptions.other(words)
                result.flags += options.conditions.map { ["-D\($0)"] } + (options.flags.isEmpty ? [] : [options.flags])
                if let first = unknown.first { result.unsupported.append("usa unsafeFlags con \(first)") }
            case "interoperabilityMode":
                if let mode = unconditional.first?.value, try call(mode).name == "Cxx" { result.flags.append([SwiftModuleOptions.cxxInterop]) }
            case "defaultIsolation":
                let isMainActor: Bool
                if case .type("MainActor")? = unconditional.first?.value { isMainActor = true } else { isMainActor = false }
                result.flags.append(["-default-isolation", isMainActor ? "MainActor" : "nonisolated"])
            case "strictMemorySafety", "treatAllWarnings", "treatWarning", "enableWarning", "disableWarning":
                break
            default: throw fail("impostazione sconosciuta .\(kind)")
            }
        }
        return result
    }

    private func call(ifCondition e: ManifestValue) -> Bool {
        if case .node(let node) = e { return node.kind == "when" }
        return false
    }

    /// `.when(platforms: [.iOS, …], configuration: .debug)` per iOS e la configurazione che si compila.
    private func evaluate(condition e: ManifestValue) throws -> Bool {
        let (kind, args) = try call(e)
        guard kind == "when" else { throw fail("condizione sconosciuta .\(kind)") }
        if let platforms = args.value("platforms") {
            let names = try array(platforms).map { try call($0).name }
            if !names.contains(host.platform) { return false }
        }
        if let configuration = args.value("configuration"), try call(configuration).name != host.configuration { return false }
        if let wanted = args.value("traits"), try traits.isDisjoint(with: strings(wanted)) { return false }
        return true
    }

    /// `.v5`, `.v6`, `.v4_2`, `.version("5")`: only 5 and 6 exist on the bundled compiler, so older modes map to 5.
    private func languageMode(_ e: ManifestValue) throws -> Int {
        if case .integer(let number) = e { return number >= 6 ? 6 : 5 }
        let (kind, args) = try call(e)
        switch kind {
        case "v6": return 6
        case "v5", "v4", "v4_2", "v3": return 5
        case "version":
            let text = try string(args.first?.value)
            return text.hasPrefix("6") ? 6 : 5
        default: throw fail("versione del linguaggio sconosciuta .\(kind)")
        }
    }
}

private extension Array where Element == ManifestField {
    /// L'ultimo valore scritto; `nil` vale come se l'argomento non ci fosse.
    func value(_ label: String) -> ManifestValue? { first { $0.label == label }.flatMap { $0.value.isNull ? nil : $0.value } }
}
