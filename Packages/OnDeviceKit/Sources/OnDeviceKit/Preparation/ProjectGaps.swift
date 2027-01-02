import CryptoKit
import Foundation

/// Qualcosa che su GitHub finisce nell'app e che il dispositivo da solo non può creare.
public struct ProjectGap: Equatable, Sendable, Identifiable {
    public enum Kind: String, Sendable {
        /// File usati dal progetto e creati dai suoi script: senza, non si compila.
        case files
        /// Framework che si creano qui e che l'ultima volta non sono riusciti: si può riprovare.
        case retry
        /// Script che qui non si riesce a eseguire, e plugin.
        case scripts
        /// Storyboard, modelli Core ML e simili.
        case resources
        /// Metadati delle azioni per Comandi Rapidi e Siri.
        case intents
        /// App per Apple Watch, App Clip e altri target che il motore non compila.
        case companions
    }

    public let kind: Kind
    public let names: [String]
    /// Era già stato preparato, ma da allora il progetto è cambiato.
    public let isOutdated: Bool

    public var id: String { kind.rawValue }
    public var isBlocking: Bool { kind == .files }

    public var title: String {
        switch kind {
        case .files: "File creati dagli script"
        case .retry: "Da creare di nuovo"
        case .scripts: "Script di build"
        case .resources: "Risorse compilate da Xcode"
        case .intents: "Azioni per Comandi Rapidi e Siri"
        case .companions: "App ed estensioni collegate"
        }
    }

    public var message: String {
        "\(title)\(names.isEmpty ? "" : ": " + names.prefix(4).joined(separator: ", ") + (names.count > 4 ? " e altri \(names.count - 4)" : ""))"
    }
}

/// Ciò che la preparazione deve raccogliere e lo stato del progetto quando è stata fatta. Torna con i file come `manifest.json`.
public struct PreparationRequest: Codable, Equatable, Sendable {
    /// L'app o una delle sue estensioni.
    struct Part: Codable, Equatable, Sendable {
        /// Ciò che il dispositivo crea da sé: se un giorno non lo crea più è perché è stato tolto dal progetto, quindi non va ripreso da qui.
        var outputs: [String] = []
        var infoKeys: [String] = []
        var scripts: [String] = []
        /// Impronte dei file da cui Xcode ricava qualcosa, per accorgersi quando cambiano.
        var assets = "", resources = "", intents = ""
    }

    static let currentVersion = 1
    var version = Self.currentVersion
    var target: String
    /// Il nome dell'app senza `.app`.
    var product: String
    var platform: String
    /// Percorsi relativi al progetto: file mancanti e cartelle di sorgenti in cui gli script possono aggiungerne.
    var files: [String]
    var folders: [String]
    /// File utili ma non indispensabili, come una configurazione con dati privati.
    var optional: [String]
    /// Gli altri posti in cui si può trovare un file di `files`.
    var alternatives: [String: [String]]?
    /// Cartelle di header creati insieme alle librerie.
    var headers: [String]?
    /// I moduli che sul dispositivo si collegano nell'app, mentre con Xcode possono essere framework separati.
    var modules: [String]
    var companions: [String]
    var app: Part
    /// Per nome dell'estensione (`Widget.appex`).
    var extensions: [String: Part]
    /// Scritti dalla raccolta.
    var hasApp: Bool?
    var missing: [String]?
}

extension AppProject {
    /// Le librerie del progetto da cui dipende `target`, dichiarate o soltanto importate, in ordine di dipendenza.
    func libraries(for target: ProjectTarget) throws -> [ProjectTarget] {
        let byName = Dictionary(targets.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let byModule = Dictionary(targets.filter { $0.kind == .library }.map { ($0.moduleName, $0) }, uniquingKeysWith: { first, _ in first })
        var ordered: [ProjectTarget] = [], path: [String] = []
        func visit(_ next: ProjectTarget) throws {
            guard !path.contains(next.name) else { throw OnDeviceError("I target dipendono l'uno dall'altro in modo circolare (\((path + [next.name]).joined(separator: " → "))).") }
            guard !ordered.contains(where: { $0.name == next.name }) else { return }
            path.append(next.name)
            defer { path.removeLast() }
            var needed = next.dependencies.compactMap { byName[$0] }.filter { $0.kind == .library }
            needed += next.imports.sorted().compactMap { byModule[$0] }.filter { library in library.name != next.name && !needed.contains { $0.name == library.name } }
            for library in needed { try visit(library) }
            if next.name != target.name { ordered.append(next) }
        }
        try visit(target)
        return ordered
    }

    func extensions(of target: ProjectTarget) -> [ProjectTarget] {
        target.dependencies.compactMap { name in targets.first { $0.name == name && $0.kind == .appExtension } }
    }

    /// I target di soli script da cui dipendono `targets`, nell'ordine in cui vanno eseguiti.
    func aggregates(of targets: [ProjectTarget]) -> [ProjectTarget] {
        var ordered: [ProjectTarget] = [], seen = Set<String>()
        func visit(_ names: [String]) {
            for name in names { if let found = self.targets.first(where: { $0.name == name && $0.kind == .aggregate }), seen.insert(name).inserted { visit(found.dependencies); ordered.append(found) } }
        }
        visit(targets.flatMap(\.dependencies))
        return ordered
    }

    /// Dipendenze che non sono librerie né estensioni compilabili qui: app per Apple Watch, App Clip, ...
    func companions(of target: ProjectTarget) -> [String] {
        target.dependencies.filter { name in
            guard let found = targets.first(where: { $0.name == name }) else { return true }
            return found.kind == .app || found.kind == .other || (found.kind == .appExtension && !found.canBeCompiledHere)
        }
    }

    /// - parts: `target`, le sue estensioni e tutte le librerie usate.
    private func parts(of target: ProjectTarget) throws -> [(target: ProjectTarget, modules: [ProjectTarget])] {
        try ([target] + extensions(of: target).filter(\.canBeCompiledHere)).map { ($0, try libraries(for: $0) + [$0]) }
    }

    /// I framework che si creano qui e che con questi sorgenti non sono riusciti. Il motivo può essere passeggero, o risolto da una versione nuova
    /// dell'app: non impediscono di riprovare.
    private func failedRecipes(_ parts: [(target: ProjectTarget, modules: [ProjectTarget])], binaries: BinaryStore?, failed: Set<String>) -> [String] {
        guard failed.contains(where: { $0.hasPrefix(RecipeRunner.keyPrefix) }) else { return [] }
        return parts.flatMap(\.modules).flatMap(\.binaries).filter { binary in
            guard locate(binary, store: binaries) == nil, let recipe = BinaryRecipe.find(for: binary, in: root), RecipeRunner.canRun(recipe) else { return false }
            return failed.contains(RecipeRunner.key(recipe, in: root))
        }.map(\.name)
    }

    private func missingFiles(_ parts: [(target: ProjectTarget, modules: [ProjectTarget])], binaries: BinaryStore?, canCreate: Bool = true) -> [String] {
        let modules = parts.flatMap(\.modules)
        let libraries = modules.flatMap(\.binaries).filter { binary in
            guard locate(binary, store: binaries) == nil else { return false }
            // Ciò che si crea qui non manca.
            return !(canCreate && RecipeRunner.canRun(BinaryRecipe.find(for: binary, in: root)))
        }.map(\.url)
        return (libraries + modules.flatMap(\.missing)).map { ProjectPaths.relative($0, to: root) }.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }

    /// I framework che `name` e le sue estensioni usano e che il progetto non contiene, importati o no.
    public func externalBinaries(for name: String) -> [String] {
        guard let target = targets.first(where: { $0.name == name }), let parts = try? parts(of: target) else { return [] }
        return parts.flatMap(\.modules).flatMap(\.binaries).filter { !(FileManager.default.fileExists(atPath: $0.url.path) && ProjectPaths.isInside($0.url, root: root)) && AssetName.isPlainName($0.name) }
            .map(\.name).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }

    /// Ciò che manca per avere un'app uguale a quella compilata su GitHub.
    public func gaps(for name: String, binaries: BinaryStore?, prepared: PreparedStore?) -> [ProjectGap] {
        guard let target = targets.first(where: { $0.name == name }), let parts = try? parts(of: target) else { return [] }
        let manifest = prepared?.manifest.flatMap { $0.target == name ? $0 : nil }, hasApp = manifest?.hasApp == true
        var gaps: [ProjectGap] = []
        func add(_ kind: ProjectGap.Kind, _ names: [String], _ isCovered: (PreparationRequest.Part, PreparationRequest.Part) -> Bool) {
            guard !names.isEmpty else { return }
            let covered = hasApp && parts.allSatisfy { part in
                let now = fingerprint(part.target, part.modules)
                return isCovered(manifest?.part(part.target) ?? .init(), now)
            }
            if !covered { gaps.append(.init(kind: kind, names: names.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }, isOutdated: hasApp)) }
        }
        let modules = parts.flatMap(\.modules), runners = aggregates(of: modules) + modules, failed = prepared?.failedScripts ?? []
        func isRunnable(_ script: BuildScript) -> Bool { !failed.contains(script.id) && (try? script.parse()) != nil }
        // Un file che manca può crearlo uno script: si sa solo dopo averci provato.
        let mayBeCreated = runners.contains { $0.scripts.contains { !$0.isAfterCompile && isRunnable($0) } }
        let files = missingFiles(parts, binaries: binaries).filter { !mayBeCreated || failed.contains(ScriptRunner.key(missing: $0)) }
        if !files.isEmpty { gaps.append(.init(kind: .files, names: files.map { ($0 as NSString).lastPathComponent }, isOutdated: false)) }
        let retries = failedRecipes(parts, binaries: binaries, failed: failed)
        if !retries.isEmpty { gaps.append(.init(kind: .retry, names: retries.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }, isOutdated: false)) }
        add(.scripts, runners.flatMap { module in module.scripts.filter { !isRunnable($0) }.map(\.name) }) { $0.scripts == $1.scripts }
        add(.resources, modules.flatMap(\.files.compiledByXcode).map(\.lastPathComponent)) { $0.resources == $1.resources }
        // Di solito le azioni si descrivono qui: si sa che manca qualcosa solo dopo averci provato.
        if let prepared { add(.intents, parts.compactMap { prepared.intentsProblem(fingerprint($0.target, $0.modules).intents) }) { $0.intents == $1.intents } }
        let companions = companions(of: target)
        if !companions.isEmpty, !(hasApp && Set(manifest?.companions ?? []).isSuperset(of: companions)) {
            gaps.append(.init(kind: .companions, names: companions, isOutdated: hasApp))
        }
        return gaps
    }

    /// Solo le parti che servono al confronto.
    func fingerprint(_ target: ProjectTarget, _ modules: [ProjectTarget]) -> PreparationRequest.Part {
        var part = PreparationRequest.Part()
        part.scripts = (aggregates(of: modules) + modules).flatMap { $0.scripts.map(\.name) + $0.plugins.map { "plugin:\($0.name)" } }
        part.assets = digest(modules.flatMap(\.files.assetCatalogs))
        part.resources = digest(modules.flatMap(\.files.compiledByXcode))
        part.intents = digest(modules.flatMap(\.files.swift).filter { (try? String(contentsOf: $0, encoding: .utf8)).map { ImportScanner.modules(in: [$0]).contains("AppIntents") } ?? false })
        return part
    }

    /// Impronta del contenuto di file e cartelle; vuota se non ce ne sono.
    private func digest(_ items: [URL]) -> String {
        // I file preparati non contano: quando è stata fatta la richiesta non c'erano.
        let items = items.filter { url in overlay.map { !ProjectPaths.isInside(url, root: $0) } ?? true }
        guard !items.isEmpty else { return "" }
        var hasher = SHA256()
        let files = items.flatMap { url in ProjectPaths.isDirectory(url) ? FileTree.allFiles(in: url).map(\.1) : [url] }
        for (path, url) in files.map({ (ProjectPaths.relative($0, to: root), $0) }).sorted(by: { $0.0 < $1.0 }) where url.lastPathComponent != ".DS_Store" {
            let data = (try? Data(contentsOf: url, options: .alwaysMapped)) ?? Data()
            hasher.update(data: Data("\(path)\0\(data.count)\0".utf8))
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Richiesta

    /// I file da aggiungere a una copia del progetto perché GitHub prepari ciò che manca. Il progetto va letto senza i file già preparati.
    public func preparationFiles(for name: String, binaries: BinaryStore?, platform: BuildPlatform = .device) throws -> [(path: String, text: String)] {
        guard let target = targets.first(where: { $0.name == name }) else { throw OnDeviceError("Il target \(name) non esiste.") }
        let request = try preparationRequest(for: target, binaries: binaries, platform: platform)
        let recipes = missingBinaries(for: name, store: binaries).compactMap(\.recipe).reduce(into: [BinaryRecipe]()) { if !$0.contains($1) { $0.append($1) } }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return [(BinaryRecipe.workflowPath, workflow?.preparation() ?? BuildWorkflow.standard(project: self, target: name, recipes: recipes, runner: self.runner)),
                (BuildWorkflow.requestPath, String(decoding: try encoder.encode(request), as: UTF8.self)), (BuildWorkflow.collectorPath, Collector.script)]
    }

    func preparationRequest(for target: ProjectTarget, binaries: BinaryStore?, platform: BuildPlatform) throws -> PreparationRequest {
        let parts = try parts(of: target)
        func describe(_ item: (target: ProjectTarget, modules: [ProjectTarget])) -> PreparationRequest.Part {
            var part = fingerprint(item.target, item.modules)
            let resources = item.modules.flatMap(\.files.resources).map { (path: $0.destination, url: $0.url) }
            let compiled = try? GuestBundleLocalization.compile(assets: resources)
            let shaders = item.modules.flatMap(\.files.uncompilable).contains { $0.pathExtension.lowercased() == "metal" && ResourceCompiler.supports($0) }
            part.outputs = Set((compiled?.copied.map(\.path) ?? resources.map(\.path)) + (compiled?.outputs.map(\.path) ?? []) + (shaders ? [ResourceCompiler.libraryName] : [])).sorted()
            let source = item.target.settings["SRCROOT"].map { URL(fileURLWithPath: $0) } ?? root
            let info = try? InfoPlistBuilder(target: item.target, sourceRoot: source, root: root, overlay: overlay, executableName: item.target.productName, minOS: "17.0",
                                             sdkVersion: "0", platform: platform, hasStoryboard: { _ in true }).build(assets: [:], warn: { _ in })
            part.infoKeys = info?.keys.sorted() ?? []
            return part
        }
        let modules = parts.flatMap(\.modules)
        return PreparationRequest(
            target: target.name, product: target.productName, platform: platform.sdkName, files: missingFiles(parts, binaries: binaries, canCreate: false),
            folders: Set(modules.flatMap(\.folders).map { ProjectPaths.canonical($0) == ProjectPaths.canonical(root) ? "" : ProjectPaths.relative($0, to: root) }).sorted(),
            optional: Set(modules.flatMap(\.missingConfigurations).map { ProjectPaths.relative($0, to: root) }).sorted(),
            alternatives: Dictionary(modules.flatMap(\.binaries).filter { !$0.alternatives.isEmpty }.map { (ProjectPaths.relative($0.url, to: root), $0.alternatives.map { ProjectPaths.relative($0, to: root) }) }, uniquingKeysWith: { first, _ in first }),
            headers: Set(modules.flatMap(missingHeaderFolders)).sorted(),
            modules: Set(modules.filter { $0.kind == .library }.map(\.productName)).sorted(), companions: companions(of: target),
            app: describe(parts[0]), extensions: Dictionary(parts.dropFirst().map { ($0.target.wrapperName, describe($0)) }, uniquingKeysWith: { first, _ in first }))
    }
}

extension PreparationRequest {
    func part(_ target: ProjectTarget) -> Part? { target.kind == .appExtension ? extensions[target.wrapperName] : app }
}

extension ProjectTarget {
    /// I moduli importati dal codice Swift. Chi scrive in Objective-C li importa in modi che dipendono dagli header.
    var imports: Set<String> { ImportScanner.modules(in: files.swift.compactMap { try? String(contentsOf: $0, encoding: .utf8) }) }

    /// Il nome dell'eseguibile, con soli caratteri ammessi in un nome di file.
    var productName: String {
        let text = settings["EXECUTABLE_NAME"] ?? name
        let safe = String(text.map { $0 == "/" || $0 == ":" || $0 == "\\" || $0.unicodeScalars.contains { $0.value < 0x20 } ? "-" : $0 }.prefix(100))
        return safe.isEmpty || safe.hasPrefix(".") ? "App" + safe : safe
    }
    var wrapperName: String { "\(productName).\(kind == .appExtension ? "appex" : "app")" }

    /// Falso per le estensioni senza codice (adesivi).
    var canBeCompiledHere: Bool { !files.swift.isEmpty || !files.native.isEmpty }
}

extension TargetFiles {
    /// File che Xcode trasforma in risorse dell'app e che qui non si sanno trasformare. La schermata di avvio si sostituisce da sé.
    var compiledByXcode: [URL] {
        (uncompilable + dataModels).filter { !ResourceCompiler.supports($0) } + interfaces.filter { !$0.lastPathComponent.lowercased().contains("launch") && !ResourceCompiler.supports($0) }
    }
}
