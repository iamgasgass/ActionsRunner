// SPDX-License-Identifier: Apache-2.0
// Derivato da AgentKit 0.4.1 (Blackpaw Studio). Modificato: messaggi in italiano, vedi NOTICE.

import Foundation

/// One pinned package, extracted on disk, as the planner sees it.
public struct PackageBuildInput: Sendable {
    public let identity: PackageIdentity
    public let tag: PackageTag
    public let directory: URL
    public let manifest: PackageManifest
    /// Library products that can be built here (from the pin).
    public let products: [String]
    public let dependencies: [PackageIdentity]

    public init(identity: PackageIdentity, tag: PackageTag, directory: URL, manifest: PackageManifest,
                products: [String], dependencies: [PackageIdentity]) {
        self.identity = identity; self.tag = tag; self.directory = directory; self.manifest = manifest
        self.products = products; self.dependencies = dependencies
    }
}

public enum PackageBuildPlanError: Error, Equatable, Sendable, MessageDescribing {
    case rejected(TargetRejection)
    case missingPackage(requirer: String, name: String)
    case missingProduct(package: String, product: String)
    case cycle([String])
    case duplicateModule(String, [String])

    public var message: String { messageText() }

    public func messageText() -> String {
        let text: String
        switch self {
        case .rejected(let rejection): return rejection.messageText()
        case .missingPackage(let requirer, let name):
            text = "\(requirer) richiede \(name), che non è tra i pacchetti del progetto."
        case .missingProduct(let package, let product):
            text = "\(package) non ha una libreria \(product) compilabile sul dispositivo."
        case .cycle(let path):
            text = "I pacchetti dipendono l'uno dall'altro in modo circolare (\(path.joined(separator: " → ")))."
        case .duplicateModule(let module, let owners):
            text = "Più pacchetti forniscono un modulo di nome \(module) (\(owners.joined(separator: ", ")))."
        }
        return text
    }
}

/// One module to build: a Swift target compiled to a `.swiftmodule` and `.o`, or a header-only C shim whose
/// directory is a generated module map beside its headers.
public struct PackageBuildStep: Equatable, Sendable {
    /// The manifest's name for the package, for messages ("WordKit failed to compile").
    public let package: String
    public let identity: String
    public let tag: String
    public let module: String
    public let kind: ValidatedTarget.Kind
    public let key: String
    /// `<cache>/<key>/`: holds the products and the `.complete` marker.
    public let directory: URL
    /// The extracted package, for mapping diagnostics back to `<package>/<path>`.
    public let packageRoot: URL
    public let sources: [URL]
    /// A shim's headers, copied beside its module map.
    public let includeDirectory: URL?
    public let headers: [String]
    public let swiftVersion: Int
    /// Frontend flags from the target's `swiftSettings`.
    public let settings: [String]
    /// Directories of every module this one needs, transitively, in build order.
    public let importPaths: [String]
    /// `-Xcc` flags for every header-only C shim this one needs, transitively.
    public let clangFlags: [String]
    /// The target's resource bundle; its accessor is the last of `sources`, written by the runner before compiling.
    public var resourceBundle: ResourceBundleSpec?
    /// I file di `.embedInCode`: il sorgente con il loro contenuto si scrive prima di compilare.
    var embedded: [URL] = []
    /// Per un target C, C++ o Objective-C.
    var clang = ClangOptions()
    /// Il testo della mappa da creare; nil se il pacchetto ha la sua.
    var generatedModuleMap: String?
    var linker = PackageManifest.LinkerSettings()
    var binary: ResolvedBinary?
    /// Serve a una macro o a un plugin, non all'app.
    var isHost = false
    /// Il nome del programma da creare, se il modulo ne è uno.
    var program: String?
    /// Il programma è fatto di istruzioni, e non parte da un tipo con `@main`.
    var isScript = false
    /// Usa swift-syntax, che va caricato prima di eseguirlo.
    var usesSyntax = false
    /// Un sorgente che scrive l'app e non il pacchetto: nome e testo.
    var generatedSource: String?
    /// I moduli da mettere insieme a una macro o a un programma per poterli eseguire.
    var linked: [PackageBuildStep] = []

    /// La libreria che contiene una macro e ciò che le serve.
    var macroFile: URL { directory.appendingPathComponent("\(module).\(MacroFile.pathExtension)") }
    /// Il percorso finisce con il nome vero: alcuni programmi lo mostrano o lo cercano.
    var programFile: URL? { program.map { directory.appendingPathComponent("bin/\($0)") } }
    /// Ciò che si esegue qui ha tipi con un nome che dipende dal contenuto: quelli di prima restano in memoria finché l'app è aperta.
    var abiName: String? { isHost && (kind == .macro || kind == .swift) ? MacroFile.abiName(module: module, key: key) : nil }
    static func macroFlags(for steps: [PackageBuildStep]) -> [String] {
        steps.filter { $0.kind == .macro }.flatMap { ["-load-resolved-plugin", "\($0.macroFile.path)##\($0.module)"] }
    }
    /// Gli oggetti di un target C, uno per riga: i nomi dipendono dai sorgenti.
    var objectList: URL { directory.appendingPathComponent("objects.txt") }
    public var moduleFile: URL { directory.appendingPathComponent("\(module).swiftmodule") }
    public var objectFile: URL { directory.appendingPathComponent("\(module).o") }
    /// Generando il codice su più thread c'è un oggetto per sorgente: `Modulo.o`, `Modulo.1.o`, …
    static func object(_ index: Int, of path: String) -> String { index == 0 ? path : "\(path.dropLast(2)).\(index).o" }
    public var moduleMap: URL { directory.appendingPathComponent("module.modulemap") }
    public var marker: URL { directory.appendingPathComponent(".complete") }

    /// What a Swift step's compile takes.
    public var compile: PackageModuleCompile {
        var compile = PackageModuleCompile(sources: sources, moduleName: module, swiftVersion: swiftVersion, settings: settings + clangFlags,
                                           importPaths: importPaths, objectOut: objectFile.path, moduleOut: moduleFile.path)
        compile.isHost = isHost
        compile.abiName = abiName
        compile.isScript = isScript
        compile.packageName = (identity as NSString).lastPathComponent.lowercased()
        compile.usesMacros = clangFlags.contains("-load-resolved-plugin")
        return compile
    }

    /// The frontend argv for a Swift step: one call emits the module and the object. A shim has nothing to compile.
    public func arguments(_ moduleArguments: PackageModuleArguments) throws -> [String] {
        guard !sources.isEmpty else { throw PackageBuildStepError.noSources }
        return try moduleArguments(compile)
    }
}

/// The ordered modules a build needs from packages, and what the app's own compile and link take from them.
public struct PackageBuildPlan: Equatable, Sendable {
    /// Dependencies first.
    public let steps: [PackageBuildStep]

    public var isEmpty: Bool { steps.isEmpty }
    /// Argomenti di clang con cui i sorgenti C e Objective-C dell'app importano i pacchetti.
    var clangArguments: [String] { appClangFlags.filter { $0 != "-Xcc" } }
    /// I moduli che finiscono nell'app.
    private var shipped: [PackageBuildStep] { steps.filter { !$0.isHost } }
    var libraries: [String] { shipped.flatMap(\.linker.libraries) }
    var frameworks: [String] { shipped.flatMap(\.linker.frameworks) }
    /// Argomenti con cui il codice Swift dell'app usa le macro dei pacchetti.
    var appMacroFlags: [String] { PackageBuildStep.macroFlags(for: steps) }
    var usesCxx: Bool { PackageBuildPlan(steps: shipped).hasCxx }
    var hasCxx: Bool { steps.contains { $0.kind == .clang && $0.sources.contains { NativeLanguage($0)?.isCxx ?? false } } }
    private var swiftSteps: [PackageBuildStep] { shipped.filter { $0.kind == .swift } }
    /// `-I` directories for the app's compile.
    public var appImportPaths: [String] { swiftSteps.map(\.directory.path) }
    /// `-Xcc` flags for the app's compile: its imports' modules may expose a shim's headers.
    public var appClangFlags: [String] { shipped.filter { $0.kind != .swift }.flatMap(Self.clangFlags(for:)) }
    public var objectPaths: [String] { Self.objects(of: shipped) }
    static func objects(of steps: [PackageBuildStep]) -> [String] {
        steps.flatMap { step -> [String] in
            switch step.kind {
            case .swift, .macro: [step.objectFile.path] + step.sources.indices.dropFirst().map { PackageBuildStep.object($0, of: step.objectFile.path) }.filter(FileManager.default.fileExists)
            case .headerOnlyC, .binary: []
            case .clang: ((try? String(contentsOf: step.objectList, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
            }
        }
    }
    /// What the app's `SourceDigest` folds in so a package change invalidates the reused executable.
    public var digestSalt: [String] { steps.map(\.key) }
    /// The resource bundles to lay out in the app, in build order.
    public var resourceBundles: [ResourceBundleSpec] { shipped.compactMap(\.resourceBundle) }

    /// I framework già compilati da collegare e, se dinamici, da copiare nell'app.
    var binaries: [ResolvedBinary] { shipped.compactMap(\.binary) }

    static func clangFlags(for shim: PackageBuildStep) -> [String] {
        if let binary = shim.binary { return binary.importFlags }
        guard shim.kind == .clang, let include = shim.includeDirectory else {
            return ["-Xcc", "-fmodule-map-file=\(shim.moduleMap.path)", "-Xcc", "-I\(shim.directory.path)"]
        }
        let map = shim.generatedModuleMap == nil ? include.appendingPathComponent("module.modulemap") : shim.moduleMap
        return ["-Xcc", "-fmodule-map-file=\(map.path)", "-Xcc", "-I\(include.path)"]
    }
}

extension PackageBuildPlan {
    struct Node: Hashable, Sendable { let package: PackageIdentity; let target: String; let isHost: Bool }
    /// Un pacchetto può servire all'app, a una macro, o a tutte e due con prodotti diversi.
    fileprivate struct Use: Hashable { let package: PackageIdentity; let isHost: Bool }
    fileprivate struct Closure { let products: [String]; let validated: ValidatedClosure }

    /// Ciò che un plugin ha scritto per un target.
    struct Generated: Equatable, Sendable {
        var sources: [URL] = []
        var resources: [URL] = []
    }

    /// Un plugin da eseguire per un target, con i programmi che può usare.
    struct PluginTask: Hashable {
        /// nil se il target è del progetto e non di un pacchetto.
        let target: Node?
        let plugin: Node
    }
    /// Uno strumento a disposizione di un plugin: un programma da compilare o uno già pronto.
    enum Tool { case program(name: String, node: Node), binary(package: PackageBuildInput, target: PackageManifest.Target) }

    /// I pacchetti che servono, con le parti da compilare già controllate.
    struct Graph {
        fileprivate let closures: [Use: Closure]
        let byID: [PackageIdentity: PackageBuildInput]
        fileprivate let packages: [PackageBuildInput]
        fileprivate let order: [Node]
    }

    /// Plans the modules the app's `imports` reach through the pinned `packages`. Nothing imported means no steps.
    /// - products: prodotti da compilare anche se nessun file Swift li importa.
    /// - binaries: i framework dei `binaryTargets`, già sul disco.
    static func make(imports: Set<String>, products: Set<String> = [], packages: [PackageBuildInput], binaries: [BinaryTarget: ResolvedBinary], env: PackageBuildEnvironment,
                     cacheRoot: URL, accessorSource: @escaping @Sendable (String) -> String = { ResourceAccessor.source(bundleName: $0) }, convert: Convert? = nil) throws -> PackageBuildPlan {
        guard let graph = try graph(imports: imports, products: products, packages: packages) else { return PackageBuildPlan(steps: []) }
        return try make(graph, binaries: binaries, env: env, cacheRoot: cacheRoot, accessorSource: accessorSource, convert: convert)
    }

    /// - declared: tutti i prodotti scelti nel progetto, anche quelli che il codice non importa con il loro nome.
    /// - plugins: i plugin che usa il progetto stesso.
    static func graph(imports: Set<String>, products: Set<String>, declared: Set<String> = [], plugins: Set<String> = [], packages: [PackageBuildInput]) throws -> Graph? {
        guard let (closures, byID) = try plan(imports: imports, products: products, declared: declared, plugins: plugins, packages: packages) else { return nil }
        return Graph(closures: closures, byID: byID, packages: packages, order: try topologicalOrder(packages: packages, closures: closures, byID: byID))
    }

    /// - generated: ciò che i plugin hanno già scritto.
    /// - roots: compila questi programmi invece dei moduli dell'app.
    static func make(_ graph: Graph, roots: [Node]? = nil, generated: [Node: Generated] = [:], binaries: [BinaryTarget: ResolvedBinary] = [:], env: PackageBuildEnvironment, cacheRoot: URL,
                     accessorSource: @escaping @Sendable (String) -> String = { ResourceAccessor.source(bundleName: $0) }, convert: Convert? = nil) throws -> PackageBuildPlan {
        let order = try roots.map { try topologicalOrder(from: $0, closures: graph.closures, byID: graph.byID) } ?? graph.order
        return PackageBuildPlan(steps: try steps(for: order, closures: graph.closures, byID: graph.byID, generated: generated, binaries: binaries, env: env, cacheRoot: cacheRoot,
                                                 accessorSource: accessorSource, convert: convert))
    }

    // MARK: Plugin

    /// Il target di un plugin del progetto.
    static func plugin(named name: String, package: String?, in graph: Graph, packages: [PackageIdentity: String] = [:]) -> Node? {
        for input in graph.packages where package == nil || [input.manifest.name, input.identity.repo, packages[input.identity] ?? ""].contains(where: { $0.caseInsensitiveCompare(package!) == .orderedSame }) {
            if let target = input.manifest.products.first(where: { $0.name == name && $0.kind == .plugin })?.targets.first { return Node(package: input.identity, target: target, isHost: true) }
        }
        return package == nil ? nil : plugin(named: name, package: nil, in: graph)
    }

    /// I plugin da eseguire per compilare i moduli dell'app e i `plugins` del progetto, nell'ordine in cui vanno eseguiti:
    /// anche un programma usato da un plugin può avere una parte scritta da un altro.
    static func pluginTasks(_ graph: Graph, plugins: [Node]) throws -> [PluginTask] {
        var tasks: [PluginTask] = [], done = Set<Node>(), ready = Set<Node>(), running: [Node] = []
        func prepare(_ plugin: Node) throws {
            guard !ready.contains(plugin) else { return }
            if running.contains(plugin) { throw PackageBuildPlanError.cycle((running + [plugin]).map { "\($0.package.repo)/\($0.target)" }) }
            running.append(plugin)
            for tool in try tools(of: plugin, in: graph) { if case .program(_, let node) = tool { try visit(node) } }
            for node in try edges(of: plugin, byID: graph.byID, closures: graph.closures) { try visit(node) }
            running.removeLast()
            ready.insert(plugin)
        }
        func visit(_ node: Node) throws {
            guard done.insert(node).inserted else { return }
            for next in try edges(of: node, byID: graph.byID, closures: graph.closures) { try visit(next) }
            guard let package = graph.byID[node.package], let target = package.manifest.target(named: node.target) else { return }
            for use in target.plugins {
                let plugin: Node
                if use.package == nil, package.manifest.target(named: use.name)?.kind == .plugin { plugin = Node(package: node.package, target: use.name, isHost: true) } else {
                    let provider = try provider(of: ExternalDependency(product: use.name, package: use.package), for: package, byID: graph.byID)
                    guard let name = provider.manifest.products.first(where: { $0.name == use.name && $0.kind == .plugin })?.targets.first else {
                        throw PackageBuildPlanError.missingProduct(package: provider.manifest.name, product: use.name)
                    }
                    plugin = Node(package: provider.identity, target: name, isHost: true)
                }
                try prepare(plugin)
                tasks.append(PluginTask(target: node, plugin: plugin))
            }
        }
        for node in graph.order { try visit(node) }
        for plugin in plugins { try prepare(plugin); tasks.append(PluginTask(target: nil, plugin: plugin)) }
        return tasks
    }

    /// Gli strumenti da cui dipende un plugin, con i nomi con cui li chiede.
    static func tools(of plugin: Node, in graph: Graph) throws -> [Tool] {
        guard let package = graph.byID[plugin.package], let target = package.manifest.target(named: plugin.target) else { return [] }
        var tools: [Tool] = []
        func add(_ name: String, _ owner: PackageBuildInput, as shown: String) {
            guard let target = owner.manifest.target(named: name) else { return }
            switch target.kind {
            case .executable: tools.append(.program(name: shown, node: Node(package: owner.identity, target: name, isHost: true)))
            case .binary: tools.append(.binary(package: owner, target: target))
            default: break
            }
        }
        func product(_ need: ExternalDependency) throws {
            let provider = try provider(of: need, for: package, byID: graph.byID)
            for name in provider.manifest.products.first(where: { $0.name == need.product })?.targets ?? [] { add(name, provider, as: need.product) }
        }
        for dependency in target.dependencies {
            switch dependency {
            case .target(let name): add(name, package, as: name)
            case .byName(let name): if package.manifest.target(named: name) != nil { add(name, package, as: name) } else { try product(.init(product: name, package: nil)) }
            case .product(let name, let owner): try product(.init(product: name, package: owner))
            }
        }
        return tools
    }

    /// Ciò da cui un target dipende: target dello stesso pacchetto e prodotti di altri.
    static func needs(of node: Node, in graph: Graph) -> [(target: Node?, product: (name: String, package: PackageBuildInput)?)] {
        guard let package = graph.byID[node.package], let target = package.manifest.target(named: node.target) else { return [] }
        func product(_ name: String, _ owner: String?) -> (target: Node?, product: (name: String, package: PackageBuildInput)?)? {
            (try? provider(of: .init(product: name, package: owner), for: package, byID: graph.byID)).map { (nil, (name, $0)) }
        }
        func local(_ name: String) -> (target: Node?, product: (name: String, package: PackageBuildInput)?) { (Node(package: node.package, target: name, isHost: false), nil) }
        return target.dependencies.compactMap { dependency in
            switch dependency {
            case .target(let name): local(name)
            case .byName(let name): package.manifest.target(named: name) != nil ? local(name) : product(name, nil)
            case .product(let name, let owner): product(name, owner)
            }
        }
    }

    /// Trasforma le risorse di un target del pacchetto in `package`. `key` cambia quando cambia il loro contenuto.
    typealias Convert = (_ target: ValidatedTarget, _ package: URL, _ key: String) throws -> CompiledResources

    struct BinaryTarget: Hashable { let package: PackageIdentity; let name: String }

    /// I framework già compilati che servono, con il pacchetto che li indica.
    static func binaryTargets(imports: Set<String>, products: Set<String>, declared: Set<String> = [], packages: [PackageBuildInput]) throws -> [(key: BinaryTarget, target: PackageManifest.Target, package: PackageBuildInput)] {
        guard let (closures, _) = try plan(imports: imports, products: products, declared: declared, plugins: [], packages: packages) else { return [] }
        return packages.flatMap { package in
            (closures[Use(package: package.identity, isHost: false)]?.validated.targets ?? []).filter { $0.kind == .binary && !$0.isHost }.map { (BinaryTarget(package: package.identity, name: $0.target.name), $0.target, package) }
        }
    }

    public static func make(imports: Set<String>, products: Set<String> = [], packages: [PackageBuildInput], env: PackageBuildEnvironment,
                            cacheRoot: URL, accessorSource: @escaping @Sendable (String) -> String = { ResourceAccessor.source(bundleName: $0) }) throws -> PackageBuildPlan {
        try make(imports: imports, products: products, packages: packages, binaries: [:], env: env, cacheRoot: cacheRoot, accessorSource: accessorSource)
    }

    private static func plan(imports: Set<String>, products: Set<String>, declared: Set<String>, plugins: Set<String>, packages: [PackageBuildInput]) throws -> (closures: [Use: Closure], byID: [PackageIdentity: PackageBuildInput])? {
        let byID = Dictionary(packages.map { ($0.identity, $0) }, uniquingKeysWith: { first, _ in first })
        var wanted: [Use: [String]] = [:]
        for package in packages {
            for product in package.manifest.products where product.kind == .library && package.products.contains(product.name) {
                let modules = product.targets.compactMap { package.manifest.target(named: $0)?.moduleName }
                if products.contains(product.name) || modules.contains(where: imports.contains) { wanted[Use(package: package.identity, isHost: false), default: []].append(product.name) }
            }
            for product in package.manifest.products where product.kind == .plugin && plugins.contains(product.name) && package.products.contains(product.name) {
                wanted[Use(package: package.identity, isHost: true), default: []].append(product.name)
            }
        }
        // Moduli che nessun prodotto espone direttamente: li portano i prodotti scelti nel progetto, attraverso le loro dipendenze.
        let exposed = packages.flatMap { package in
            package.manifest.products.filter { $0.kind == .library && package.products.contains($0.name) }.flatMap { $0.targets.map(PackageManifest.moduleName) }
        }
        let hidden = imports.subtracting(exposed)
        if !hidden.isEmpty {
            for package in packages {
                let use = Use(package: package.identity, isHost: false)
                for product in package.manifest.products where product.kind == .library && package.products.contains(product.name) && declared.contains(product.name) {
                    guard wanted[use]?.contains(product.name) != true, !hidden.isDisjoint(with: package.manifest.modules(of: product)) else { continue }
                    wanted[use, default: []].append(product.name)
                }
            }
        }
        guard !wanted.isEmpty else { return nil }
        return (try settle(&wanted, byID: byID, order: packages.map(\.identity)), byID)
    }

    /// Adds the products other packages' closures need until nothing changes; returns each package's closure.
    private static func settle(_ wanted: inout [Use: [String]], byID: [PackageIdentity: PackageBuildInput],
                               order: [PackageIdentity]) throws -> [Use: Closure] {
        var closures: [Use: Closure] = [:]
        var changed = true
        while changed {
            changed = false
            for id in order.flatMap({ [Use(package: $0, isHost: false), Use(package: $0, isHost: true)] }) {
                guard let products = wanted[id], let package = byID[id.package], closures[id]?.products != products else { continue }
                let validated: ValidatedClosure
                do { validated = try TargetValidator.validate(manifest: package.manifest, root: package.directory, products: products, isHost: id.isHost) }
                catch let rejection as TargetRejection { throw PackageBuildPlanError.rejected(rejection) }
                closures[id] = Closure(products: products, validated: validated)
                for need in validated.external {
                    let provider = try provider(of: need, for: package, byID: byID)
                    guard provider.manifest.products.contains(where: { $0.name == need.product && ($0.kind == .library || need.isHost) }),
                          provider.products.contains(need.product) else {
                        throw PackageBuildPlanError.missingProduct(package: provider.manifest.name, product: need.product)
                    }
                    let use = Use(package: provider.identity, isHost: need.isHost)
                    if !(wanted[use] ?? []).contains(need.product) {
                        wanted[use, default: []].append(need.product)
                        changed = true
                    }
                }
            }
        }
        return closures
    }

    private static func provider(of need: ExternalDependency, for package: PackageBuildInput,
                                 byID: [PackageIdentity: PackageBuildInput]) throws -> PackageBuildInput {
        guard let dependency = package.manifest.dependency(for: need), let identity = try? PackageURL.normalize(dependency.url),
              let provider = byID[identity] else {
            throw PackageBuildPlanError.missingPackage(requirer: package.manifest.name, name: need.package ?? need.product)
        }
        return provider
    }

    /// The nodes each target needs: its package's local targets, and the targets of the products it takes from other packages.
    private static func edges(of node: Node, byID: [PackageIdentity: PackageBuildInput],
                              closures: [Use: Closure]) throws -> [Node] {
        guard let package = byID[node.package], let target = package.manifest.target(named: node.target) else { return [] }
        // Un plugin non contiene gli strumenti da cui dipende: li avvia.
        guard target.kind != .plugin else { return [] }
        var result: [Node] = []
        func local(_ name: String) { result.append(self.node(node.package, package, name, isHost: node.isHost)) }
        func external(_ need: ExternalDependency) throws {
            if node.isHost, SwiftSyntaxPackage.provides(need, in: package.manifest) { return }
            let provider = try provider(of: need, for: package, byID: byID)
            let product = provider.manifest.products.first { $0.name == need.product && $0.kind == .library }
            result += (product?.targets ?? []).map { self.node(provider.identity, provider, $0, isHost: node.isHost) }
        }
        for dependency in target.dependencies {
            switch dependency {
            case .target(let name): local(name)
            case .byName(let name):
                if package.manifest.target(named: name) != nil { local(name) }
                else { try external(ExternalDependency(product: name, package: nil)) }
            case .product(let name, let owner): try external(ExternalDependency(product: name, package: owner))
            }
        }
        return result
    }

    /// Una macro, e tutto ciò che le serve, gira qui e non nell'app.
    private static func node(_ identity: PackageIdentity, _ package: PackageBuildInput, _ target: String, isHost: Bool) -> Node {
        Node(package: identity, target: target, isHost: isHost || package.manifest.target(named: target)?.kind == .macro)
    }

    private static func validated(_ node: Node, _ closures: [Use: Closure]) -> ValidatedTarget? {
        for isHost in [node.isHost, false] {
            if let found = closures[Use(package: node.package, isHost: isHost)]?.validated.targets.first(where: { $0.target.name == node.target && $0.isHost == node.isHost }) { return found }
        }
        return nil
    }

    private static func topologicalOrder(packages: [PackageBuildInput], closures: [Use: Closure], byID: [PackageIdentity: PackageBuildInput]) throws -> [Node] {
        try topologicalOrder(from: packages.flatMap { package in
            (closures[Use(package: package.identity, isHost: false)]?.validated.targets ?? []).filter { !$0.isHost || $0.kind == .macro }
                .map { Node(package: package.identity, target: $0.target.name, isHost: $0.isHost) }
        }, closures: closures, byID: byID)
    }

    private static func topologicalOrder(from roots: [Node], closures: [Use: Closure], byID: [PackageIdentity: PackageBuildInput]) throws -> [Node] {
        var done = Set<Node>()
        var visiting: [Node] = []
        var order: [Node] = []
        func visit(_ node: Node) throws {
            if done.contains(node) { return }
            if let at = visiting.firstIndex(of: node) {
                throw PackageBuildPlanError.cycle((visiting[at...] + [node]).map { "\($0.package.repo)/\($0.target)" })
            }
            visiting.append(node)
            for next in try edges(of: node, byID: byID, closures: closures) { try visit(next) }
            visiting.removeLast()
            done.insert(node)
            order.append(node)
        }
        for root in roots { try visit(root) }
        return order
    }

    private static func steps(for order: [Node], closures: [Use: Closure], byID: [PackageIdentity: PackageBuildInput], generated written: [Node: Generated],
                              binaries: [BinaryTarget: ResolvedBinary], env: PackageBuildEnvironment, cacheRoot: URL,
                              accessorSource: (String) -> String, convert: Convert?) throws -> [PackageBuildStep] {
        var built: [Node: PackageBuildStep] = [:]
        var modules: [Bool: [String: String]] = [:]
        var steps: [PackageBuildStep] = []
        func kind(_ node: Node) -> PackageManifest.Target.Kind? { byID[node.package]?.manifest.target(named: node.target)?.kind }
        // I moduli che macro e plugin importano e che nessun pacchetto contiene.
        let forMacros = order.contains { kind($0) == .macro } ? [synthetic(SwiftSyntaxPackage.compilerPluginModule, SwiftSyntaxPackage.compilerPlugin, after: [], env: env, cacheRoot: cacheRoot)] : []
        var forPlugins: [PackageBuildStep] = []
        if order.contains(where: { kind($0) == .plugin }) {
            forPlugins = [synthetic(PluginAPI.module, PluginAPI.source, after: [], env: env, cacheRoot: cacheRoot)]
            forPlugins.append(synthetic(PluginAPI.xcodeModule, PluginAPI.xcodeSource, after: forPlugins, env: env, cacheRoot: cacheRoot))
        }
        steps += forMacros + forPlugins
        for node in order {
            guard let package = byID[node.package],
                  var validated = validated(node, closures) else { continue }
            let module = validated.target.moduleName
            if let owner = modules[node.isHost]?[module], owner != node.package.id {
                throw PackageBuildPlanError.duplicateModule(module, [owner, node.package.id].sorted())
            }
            modules[node.isHost, default: [:]][module] = node.package.id

            // Everything this module needs, transitively, in build order.
            var needed = Set<Node>()
            func collect(_ n: Node) throws { for e in try edges(of: n, byID: byID, closures: closures) where needed.insert(e).inserted { try collect(e) } }
            try collect(node)
            let all = order.filter(needed.contains).compactMap { built[$0] }
            // Ciò che serve alle macro usate da questo modulo non serve al modulo: del resto bastano le macro.
            let dependencies = all.filter { node.isHost ? $0.kind != .macro : !$0.isHost } + (!node.isHost ? [] : kind(node) == .plugin ? forPlugins : forMacros)
            let macros = all.filter { $0.kind == .macro }
            var settings = validated.target.settings.flags.flatMap { $0 }
            if settings.contains(SwiftModuleOptions.cxxInterop), let standard = package.manifest.cxxStandard { settings += ["-Xcc", "-std=\(standard)"] }
            let swiftVersion = package.manifest.languageMode(for: validated.target)
            var generated: [URL] = []
            if !validated.compiled.isEmpty {
                let inputs = validated.compiled.flatMap { ProjectPaths.isDirectory($0) ? FileTree.allFiles(in: $0).map(\.1) : [$0] } + validated.inputs.filter(NativeLanguage.isHeader)
                let key = SourceDigest.compute(files: try inputs.map { (name: ProjectPaths.relative($0, to: package.directory), contents: try Data(contentsOf: $0)) },
                                               salt: [node.package.id, node.target, env.compilerID, env.sdkVersion, env.triple])
                do {
                    guard let output = try convert?(validated, package.directory, key) else { throw OnDeviceError("contiene risorse che vanno compilate") }
                    generated = output.sources
                    let taken = Set(validated.resources.map { $0.destination.lowercased() })
                    validated.resources += output.files.filter { !taken.contains($0.path.lowercased()) }.map { ResolvedResource(source: $0.url, destination: $0.path, isCopy: true) }
                } catch { throw PackageBuildPlanError.rejected(TargetRejection(target: node.target, localized: OnDeviceError.describe(error))) }
            }
            let sources = written[node]?.sources ?? []
            if validated.kind == .swift || validated.kind == .macro { generated += sources.filter { $0.pathExtension.lowercased() == "swift" } }
            let native = validated.kind == .clang ? sources.filter { NativeLanguage($0) != nil } : []
            for file in written[node]?.resources ?? [] where !validated.resources.contains(where: { $0.destination.lowercased() == file.lastPathComponent.lowercased() }) {
                validated.resources.append(ResolvedResource(source: file, destination: file.lastPathComponent, isCopy: false))
            }
            let embedded = validated.resources.filter(\.isEmbedded).map(\.source)
            validated.resources.removeAll(where: \.isEmbedded)
            let bundle = try resourceBundle(of: validated, package: package, accessorSource: accessorSource)
            // Come Xcode e SwiftPM: molti pacchetti importano la loro parte in C solo dentro a `#if SWIFT_PACKAGE`.
            if validated.kind == .swift || validated.kind == .macro { settings = ["-DSWIFT_PACKAGE", "-DSWIFT_MODULE_RESOURCE_BUNDLE_\(bundle == nil ? "UN" : "")AVAILABLE"] + settings }
            // I sorgenti contano sempre: quelli di un pacchetto locale cambiano senza che cambi la versione.
            let binary = binaries[BinaryTarget(package: node.package, name: node.target)]
            let sourceFiles = try validated.inputs.map { (name: ProjectPaths.relative($0, to: package.directory), contents: try Data(contentsOf: $0)) }
                + (generated + sources.filter { !generated.contains($0) }).map { (name: "generato:" + $0.lastPathComponent, contents: try Data(contentsOf: $0)) }
                + embedded.map { (name: "nel codice:" + $0.lastPathComponent, contents: try Data(contentsOf: $0)) }
            let key = SourceDigest.compute(files: try resourceDigestFiles(validated) + sourceFiles, salt: [
                package.identity.id, package.tag.name, package.tag.commit ?? "-", validated.target.name,
                String(describing: validated.kind), validated.headers.joined(separator: ","),
                validated.clang.allArguments.joined(separator: "\n"), validated.moduleMap ?? "-", binary?.stamp ?? "-",
                env.compilerID, env.sdkVersion, env.triple, String(swiftVersion), settings.joined(separator: "\n"),
                bundle?.directoryName ?? "-", bundle?.accessorSource ?? "-", bundle?.defaultLocalization ?? "-",
            ] + (node.isHost ? ["macro", validated.isProgram ? node.target : "-"] : []) + macros.map(\.key) + dependencies.map(\.key))
            let directory = cacheRoot.appendingPathComponent(key), isSwift = validated.kind == .swift || validated.kind == .macro
            // Objective-C trova le sue risorse con SWIFTPM_MODULE_BUNDLE. In C e C++ non serve.
            let usesNativeAccessor = validated.kind == .clang && bundle != nil && (validated.sourceFiles + native).contains { NativeLanguage($0)?.isObjectiveC == true }
            var step = PackageBuildStep(
                package: package.manifest.name, identity: package.identity.id, tag: package.tag.name, module: module,
                kind: validated.kind, key: key, directory: directory, packageRoot: package.directory,
                sources: validated.sourceFiles + native + (isSwift ? generated : []) + (isSwift && !embedded.isEmpty ? [directory.appendingPathComponent(ResourceAccessor.embeddedName)] : [])
                    + (isSwift && bundle != nil ? [directory.appendingPathComponent(ResourceAccessor.fileName)] : [])
                    + (usesNativeAccessor ? [directory.appendingPathComponent(ResourceAccessor.nativeName + ".m")] : []),
                includeDirectory: validated.includeDirectory, headers: validated.headers,
                swiftVersion: swiftVersion, settings: settings,
                importPaths: dependencies.filter { $0.kind == .swift }.map(\.directory.path),
                clangFlags: dependencies.filter { $0.kind != .swift }.flatMap(PackageBuildPlan.clangFlags(for:)) + (isSwift ? PackageBuildStep.macroFlags(for: macros) : []))
            step.isHost = node.isHost
            if validated.kind == .macro || validated.isProgram { step.linked = dependencies }
            if node.isHost, validated.isProgram {
                step.program = node.target
                // Come SwiftPM: `main.swift` è una serie di istruzioni, e anche un file solo che non dichiara il punto di partenza.
                step.isScript = validated.target.kind == .executable && isSwift && (step.sources.contains { $0.lastPathComponent == "main.swift" }
                    || (step.sources.count == 1 && !((try? String(contentsOf: step.sources[0], encoding: .utf8)) ?? "").contains("@main")))
            }
            step.usesSyntax = node.isHost && (dependencies.contains(where: \.usesSyntax) || validated.target.dependencies.contains {
                switch $0 {
                case .byName(let name): package.manifest.target(named: name) == nil && SwiftSyntaxPackage.provides(.init(product: name, package: nil), in: package.manifest)
                case .product(let name, let owner): SwiftSyntaxPackage.provides(.init(product: name, package: owner), in: package.manifest)
                case .target: false
                }
            })
            if node.isHost, let bundle {
                // Il codice che gira qui cerca le sue risorse accanto a sé, e non nell'app.
                step.resourceBundle = ResourceBundleSpec(package: bundle.package, target: bundle.target, files: bundle.files, defaultLocalization: bundle.defaultLocalization,
                                                         accessorSource: ResourceAccessor.hostSource(folder: directory.appendingPathComponent(bundle.directoryName).path))
            } else { step.resourceBundle = bundle }
            step.linker = validated.target.linker
            step.binary = binary
            step.generatedModuleMap = validated.moduleMap
            step.clang = validated.clang
            step.embedded = isSwift ? embedded : []
            if usesNativeAccessor { step.clang.objectiveC += ["-include", directory.appendingPathComponent(ResourceAccessor.nativeName + ".h").path] }
            if validated.kind == .clang { step.clang.search = validated.clang.search + step.clangFlags.filter { $0 != "-Xcc" } }
            built[node] = step
            steps.append(step)
        }
        return steps
    }

    /// Un modulo il cui codice sta nell'app e non in un pacchetto.
    private static func synthetic(_ name: String, _ source: String, after: [PackageBuildStep], env: PackageBuildEnvironment, cacheRoot: URL) -> PackageBuildStep {
        let key = SourceDigest.compute(files: [(name: name, contents: Data(source.utf8))], salt: ["macro", env.compilerID, env.sdkVersion, env.triple] + after.map(\.key))
        let directory = cacheRoot.appendingPathComponent(key), file = directory.appendingPathComponent("\(name).swift")
        var step = PackageBuildStep(package: name, identity: "app/\(name)", tag: "-", module: name, kind: .swift, key: key, directory: directory, packageRoot: directory,
                                    sources: [file], includeDirectory: nil, headers: [], swiftVersion: 5, settings: [], importPaths: after.map(\.directory.path), clangFlags: [])
        step.isHost = true
        step.generatedSource = source
        return step
    }

    /// The bundle a target with resources ships. The names become a folder name in the app and are embedded in the
    /// accessor, so they must be plain.
    private static func resourceBundle(of validated: ValidatedTarget, package: PackageBuildInput,
                                       accessorSource: (String) -> String) throws -> ResourceBundleSpec? {
        guard !validated.resources.isEmpty else { return nil }
        let name = package.manifest.name
        guard TargetValidator.isSafeTargetName(name) else {
            throw PackageBuildPlanError.rejected(TargetRejection(target: validated.target.name,
                                                                              localized: "il nome del pacchetto non può essere usato come cartella"))
        }
        let bundle = ResourceBundleSpec(package: name, target: validated.target.name, files: validated.resources,
                                        defaultLocalization: package.manifest.defaultLocalization, accessorSource: "")
        return ResourceBundleSpec(package: name, target: bundle.target, files: bundle.files,
                                  defaultLocalization: bundle.defaultLocalization, accessorSource: accessorSource(bundle.directoryName))
    }

    /// The resource files as digest input: how each is laid out, and what it holds.
    private static func resourceDigestFiles(_ validated: ValidatedTarget) throws -> [(name: String, contents: Data)] {
        try validated.resources.map { file in
            guard let data = try? Data(contentsOf: file.source) else {
                throw PackageBuildPlanError.rejected(TargetRejection(target: validated.target.name,
                                                                              localized: "la risorsa \(file.destination) non è leggibile"))
            }
            return ((file.isCopy ? "copy:" : "process:") + file.destination, data)
        }
    }
}
