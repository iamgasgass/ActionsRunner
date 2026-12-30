import Foundation

/// Esegue i plugin di build: compila il plugin e i programmi che usa, gli descrive il target, e fa eseguire i comandi che chiede.
struct PluginStage {
    typealias Node = PackageBuildPlan.Node

    /// Cambia se ciò che i plugin scrivono usa altri pacchetti.
    var graph: PackageBuildPlan.Graph
    let project: AppProject
    let env: PackageBuildEnvironment
    let cacheRoot: URL
    /// Dove i plugin scrivono. Resta tra una compilazione e l'altra, così ciò che non cambia non si rifà.
    let work: URL
    let artifacts: BinaryArtifacts
    let convert: PackageBuildPlan.Convert?
    let report: ProjectBuilder.Report
    /// Compila i passi di un piano.
    let build: (PackageBuildPlan) throws -> Void

    /// Ciò che i plugin hanno scritto per i target dei pacchetti.
    private(set) var generated: [Node: PackageBuildPlan.Generated] = [:]
    private var done = Set<PackageBuildPlan.PluginTask>()
    private var tools: [Node: [String: URL]] = [:]
    private var programs: [Node: URL] = [:]
    private let fm = FileManager.default

    init(graph: PackageBuildPlan.Graph, project: AppProject, env: PackageBuildEnvironment, cacheRoot: URL, work: URL, artifacts: BinaryArtifacts, convert: PackageBuildPlan.Convert?,
         report: @escaping ProjectBuilder.Report, build: @escaping (PackageBuildPlan) throws -> Void) {
        self.graph = graph; self.project = project; self.env = env; self.cacheRoot = cacheRoot; self.work = work; self.artifacts = artifacts; self.convert = convert
        self.report = report; self.build = build
    }

    /// I plugin usati dai pacchetti, uno dopo l'altro.
    mutating func run(_ tasks: [PackageBuildPlan.PluginTask]) async throws {
        for task in tasks {
            guard let target = task.target, let package = graph.byID[target.package], done.insert(task).inserted else { continue }
            try Task.checkCancellation()
            let input = try PluginInput.package(target, in: graph), files = try await run(task.plugin, on: target.target, id: target.package.id + (target.isHost ? "*" : ""), input: input, root: package.directory)
            generated[target, default: .init()].sources += files.sources
            generated[target, default: .init()].resources += files.resources
        }
    }

    /// Un plugin usato da un target del progetto.
    mutating func run(_ plugin: Node, on target: ProjectTarget) async throws -> PackageBuildPlan.Generated {
        try await run(plugin, on: target.name, id: "progetto", input: PluginInput.project(project, target: target), root: project.root)
    }

    // MARK: Un plugin

    private mutating func run(_ plugin: Node, on target: String, id: String, input: PluginInput, root: URL) async throws -> PackageBuildPlan.Generated {
        let available = try await prepare(plugin), name = plugin.target
        guard let program = programs[plugin] else { throw OnDeviceError("Il plugin \(name) non è stato compilato.") }
        guard ProgramRunner.isAvailable else { throw OnDeviceError("I plugin dei pacchetti si eseguono solo su un processore arm64.") }
        report(.log("Eseguo il plugin \(name) per \(target)…"))
        let folder = work.appendingPathComponent(String(SourceDigest.compute(files: [], salt: [id, target, plugin.package.id, name]).prefix(16)), isDirectory: true)
        let output = folder.appendingPathComponent("file", isDirectory: true), scratch = folder.appendingPathComponent("tmp", isDirectory: true)
        try? fm.removeItem(at: scratch)
        for url in [output, scratch] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
        defer { try? fm.removeItem(at: scratch) }

        var input = input
        input.work = output.path
        input.tools = available.mapValues(\.path)
        let request = scratch.appendingPathComponent("richiesta.json"), answer = scratch.appendingPathComponent("comandi.json")
        try JSONEncoder().encode(input).write(to: request)
        let result = try ProgramRunner.run(program, arguments: [request.path, answer.path], environment: [:], folder: root, scratch: scratch)
        let text = String(decoding: result.error + result.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.code == 0 else { throw OnDeviceError("Il plugin \(name) si è fermato su \(target): \(text.isEmpty ? "errore \(result.code)" : String(text.prefix(1500)))") }
        if !text.isEmpty { report(.log(text)) }
        let commands = try JSONDecoder().decode(PluginOutput.self, from: Data(contentsOf: answer)).commands
        let files = try run(commands, plugin: name, target: target, tools: available, root: root, output: output, scratch: scratch, stamps: folder.appendingPathComponent("fatti", isDirectory: true))
        report(.log("\(name): \(files.isEmpty ? "nessun file per \(target)" : files.map(\.lastPathComponent).prefix(6).joined(separator: ", ") + (files.count > 6 ? " e altri \(files.count - 6)" : "")).")); return sort(files)
    }

    private func sort(_ files: [URL]) -> PackageBuildPlan.Generated {
        var result = PackageBuildPlan.Generated()
        for file in files {
            if file.pathExtension.lowercased() == "swift" || NativeLanguage(file) != nil { result.sources.append(file) }
            else if !NativeLanguage.isHeader(file), file.pathExtension.lowercased() != "modulemap" { result.resources.append(file) }
        }
        return result
    }

    /// Compila il plugin e ciò che può avviare. Restituisce i suoi strumenti, con i nomi con cui li chiede.
    private mutating func prepare(_ plugin: Node) async throws -> [String: URL] {
        if let ready = tools[plugin] { return ready }
        var result: [String: URL] = [:], roots = [plugin], named: [(String, Node)] = []
        for tool in try PackageBuildPlan.tools(of: plugin, in: graph) {
            switch tool {
            case .program(let name, let node):
                roots.append(node)
                named += [(name, node), (node.target, node)]
            case .binary(let package, let target):
                let bundle = try await artifacts.locate(target, package: package.directory) { [report] in report(.log("Scarico lo strumento \(target.name)…")) }
                guard bundle.pathExtension.lowercased() == "artifactbundle" else { continue }
                for program in try BinaryArtifacts.programs(in: bundle) { result[program.name] = program.file }
            }
        }
        let plan = try PackageBuildPlan.make(graph, roots: roots, generated: generated, env: env, cacheRoot: cacheRoot, convert: convert)
        try build(plan)
        func file(_ node: Node) -> URL? { plan.steps.last { $0.identity == node.package.id && $0.program == node.target }?.programFile }
        for node in roots { programs[node] = file(node) }
        for (name, node) in named where result[name] == nil { result[name] = file(node) }
        tools[plugin] = result
        return result
    }

    // MARK: Comandi

    private func run(_ commands: [PluginOutput.Item], plugin: String, target: String, tools: [String: URL], root: URL, output: URL, scratch: URL, stamps: URL) throws -> [URL] {
        try fm.createDirectory(at: stamps, withIntermediateDirectories: true)
        let shadow = scratch.appendingPathComponent("scritti", isDirectory: true), temporary = scratch.appendingPathComponent("t", isDirectory: true)
        for url in [shadow, temporary] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
        let files = ShellFiles(root: root, shadow: shadow, writable: [output], temporary: temporary)
        files.isInPlace = true
        files.readable = [cacheRoot, artifacts.root, project.root] + graph.byID.values.map(\.directory)
        var wanted: [URL] = [], kept = Set<String>()
        // Chi legge ciò che un altro comando scrive viene dopo di lui.
        for command in try ordered(commands, plugin: plugin) {
            try Task.checkCancellation()
            let outputs = command.outputs.map { URL(fileURLWithPath: $0) }, folder = command.folder.map { URL(fileURLWithPath: $0, isDirectory: true) }
            for url in outputs + [folder].compactMap({ $0 }) where !ProjectPaths.isInside(url, root: output) { throw OnDeviceError("Il plugin \(plugin) vuole scrivere fuori dalla sua cartella: \(url.lastPathComponent).") }
            let stamp = try key(of: command, tools: tools), mark = stamps.appendingPathComponent(stamp)
            kept.insert(stamp)
            // Un comando che dichiara solo una cartella non dice che cosa legge: si esegue sempre.
            if folder != nil || !fm.fileExists(atPath: mark.path) || !outputs.allSatisfy({ fm.fileExists(atPath: $0.path) }) {
                try? fm.removeItem(at: mark)
                try execute(command, plugin: plugin, target: target, files: files, root: root)
                for url in outputs where !fm.fileExists(atPath: url.path) { throw OnDeviceError("Il comando \"\(command.title)\" del plugin \(plugin) non ha creato \(url.lastPathComponent).") }
                if folder == nil { try Data().write(to: mark) }
            }
            wanted += outputs + (folder.map { FileTree.allFiles(in: $0).map(\.1) } ?? [])
        }
        for old in (try? fm.contentsOfDirectory(atPath: stamps.path)) ?? [] where !kept.contains(old) { try? fm.removeItem(at: stamps.appendingPathComponent(old)) }
        return wanted.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }

    private func execute(_ command: PluginOutput.Item, plugin: String, target: String, files: ShellFiles, root: URL) throws {
        report(.log("\(target): \(command.title)"))
        for url in command.outputs.map({ URL(fileURLWithPath: $0).deletingLastPathComponent() }) + (command.folder.map { [URL(fileURLWithPath: $0, isDirectory: true)] } ?? []) { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
        let environment = ["PATH": "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin", "HOME": "/Users/runner", "TMPDIR": "/tmp/", "LANG": "en_US.UTF-8"].merging(command.environment) { $1 }
        let shell = ShellInterpreter(files: files, folder: root, environment: environment), log = ShellOutput()
        let code: Int32
        do { code = try shell.child([command.executable] + command.arguments, ShellStreams(input: ShellInput(), output: log, error: log)) } catch let error as ShellUnsupported {
            throw OnDeviceError("Il plugin \(plugin) usa qualcosa che qui non so eseguire: \(error.detail).")
        }
        let text = String(decoding: log.data.suffix(16 << 10), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard code == 0 else { throw OnDeviceError("Il comando \"\(command.title)\" del plugin \(plugin) è finito con l'errore \(code): \(text.suffix(1500))") }
        if !text.isEmpty { report(.log(text)) }
    }

    /// Cambia quando cambia qualcosa da cui dipende il risultato di un comando.
    private func key(of command: PluginOutput.Item, tools: [String: URL]) throws -> String {
        let inputs = command.inputs.filter { !ProjectPaths.isDirectory(URL(fileURLWithPath: $0)) }.map { (name: $0, contents: (try? Data(contentsOf: URL(fileURLWithPath: $0))) ?? Data()) }
            + command.inputs.filter { ProjectPaths.isDirectory(URL(fileURLWithPath: $0)) }.flatMap { FileTree.allFiles(in: URL(fileURLWithPath: $0, isDirectory: true)) }.map { (name: $0.0, contents: (try? Data(contentsOf: $0.1)) ?? Data()) }
        // Gli strumenti stanno in cartelle che cambiano nome quando cambia il contenuto.
        return SourceDigest.compute(files: inputs, salt: [command.executable] + command.arguments + ["-"] + command.environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" } + ["-"] + command.outputs + tools.values.map(\.path).sorted())
    }

    private func ordered(_ commands: [PluginOutput.Item], plugin: String) throws -> [PluginOutput.Item] {
        // I comandi preparatori vengono prima di tutti.
        var result = commands.filter { $0.folder != nil }, left = commands.filter { $0.folder == nil }
        while !left.isEmpty {
            let pending = Set(left.flatMap(\.outputs)), ready = left.filter { command in !command.inputs.contains { pending.contains($0) && !command.outputs.contains($0) } }
            guard !ready.isEmpty else { throw OnDeviceError("I comandi del plugin \(plugin) dipendono l'uno dall'altro in modo circolare.") }
            result += ready
            left.removeAll { command in !command.inputs.contains { pending.contains($0) && !command.outputs.contains($0) } }
        }
        return result
    }
}

/// I comandi che un plugin chiede di eseguire (vedi `PluginAPI`).
struct PluginOutput: Decodable {
    struct Item: Decodable {
        let name: String?
        let executable: String
        let arguments: [String]
        let environment: [String: String]
        let inputs: [String]
        let outputs: [String]
        /// Solo per i comandi preparatori: tutto ciò che c'è dentro fa parte del target.
        let folder: String?
        var title: String { name ?? (executable as NSString).lastPathComponent }
    }
    let commands: [Item]
}

/// Ciò che un plugin sa del pacchetto o del progetto (vedi `PluginAPI`).
struct PluginInput: Encodable {
    struct File: Encodable, Equatable { let path, type: String }
    struct Need: Encodable, Equatable { var target: String?, product: String? }
    struct Target: Encodable {
        let id, name, directory, type, kind, moduleName: String
        var files: [File] = [], dependencies: [Need] = [], conditions: [String] = [], libraries: [String] = [], frameworks: [String] = [], headers: [String] = []
        var publicHeaders: String?, artifact: String?, url: String?
    }
    struct Product: Encodable { let id, name, kind: String, targets: [String] }
    struct Package: Encodable { let id, name, directory: String, version: [Int], tag, commit, url: String?, dependencies, products, targets: [String] }
    struct XcodeTarget: Encodable { let name, product, kind: String, files: [File], dependencies: [String] }
    struct Project: Encodable { let name, directory: String, targets: [XcodeTarget] }

    var packages: [Package] = [], products: [Product] = [], targets: [Target] = []
    var package = "", target = ""
    var project: Project?
    var work = "", tools: [String: String] = [:]

    // MARK: Pacchetto

    static func package(_ node: PackageBuildPlan.Node, in graph: PackageBuildPlan.Graph) throws -> PluginInput {
        var input = PluginInput(), done = Set<String>()
        func id(_ package: PackageBuildInput, _ name: String) -> String { "\(package.identity.id)/\(name)" }
        func add(_ package: PackageBuildInput, _ target: PackageManifest.Target) {
            guard done.insert(id(package, target.name)).inserted else { return }
            var needs: [Need] = []
            for need in PackageBuildPlan.needs(of: .init(package: package.identity, target: target.name, isHost: false), in: graph) {
                if let next = need.target, let inner = package.manifest.target(named: next.target) { add(package, inner); needs.append(Need(target: id(package, next.target))) }
                if let (name, provider) = need.product, let found = provider.manifest.products.first(where: { $0.name == name && $0.kind != .plugin }) { add(provider, found); needs.append(Need(product: id(provider, name))) }
            }
            input.targets.append(describe(package, target, id: id(package, target.name), needs: needs))
        }
        func add(_ package: PackageBuildInput, _ product: PackageManifest.Product) {
            guard done.insert("prodotto " + id(package, product.name)).inserted else { return }
            for name in product.targets { if let target = package.manifest.target(named: name) { add(package, target) } }
            input.products.append(.init(id: id(package, product.name), name: product.name, kind: product.kind == .executable ? "executable" : "library", targets: product.targets.map { id(package, $0) }))
        }
        guard let own = graph.byID[node.package], own.manifest.target(named: node.target) != nil else { throw OnDeviceError("Il target \(node.target) non esiste.") }
        // Del pacchetto che usa il plugin si descrive tutto, degli altri ciò che gli serve.
        for target in own.manifest.targets where target.kind != .plugin { add(own, target) }
        for product in own.manifest.products where product.kind != .plugin { add(own, product) }
        let all = graph.byID.values.sorted { $0.identity.id < $1.identity.id }
        input.packages = all.map { package in
            let version = package.manifest.toolsVersion, prefix = package.identity.id + "/", isLocal = LocalPackages.isLocal(package.identity)
            return Package(id: package.identity.id, name: package.manifest.name, directory: package.directory.path, version: [version.major, version.minor, version.patch],
                           tag: isLocal ? nil : package.tag.name, commit: package.tag.commit, url: isLocal ? nil : package.identity.canonicalURL, dependencies: package.dependencies.map(\.id),
                           products: input.products.map(\.id).filter { $0.hasPrefix(prefix) }, targets: input.targets.map(\.id).filter { $0.hasPrefix(prefix) })
        }
        input.package = own.identity.id
        input.target = id(own, node.target)
        return input
    }

    private static func describe(_ package: PackageBuildInput, _ target: PackageManifest.Target, id: String, needs: [Need]) -> Target {
        let directory = TargetValidator.directory(of: target, root: package.directory) ?? package.directory
        let kind = switch target.kind { case .executable: "executable"; case .test: "test"; case .macro: "macro"; default: "generic" }
        if target.kind == .binary {
            let artifact = target.path.map { package.directory.appendingPathComponent($0).path } ?? package.directory.appendingPathComponent("\(target.name).xcframework").path
            return Target(id: id, name: target.name, directory: package.directory.path, type: "binary", kind: kind, moduleName: target.moduleName, artifact: artifact, url: target.binaryURL)
        }
        var files: [File] = [], hasSwift = false, hasNative = false
        for (path, url) in FileTree.items(in: directory, root: directory, where: { !TargetValidator.covered($0, by: target.exclude) }) {
            let isListed = target.sources.map { TargetValidator.covered(path, by: $0) } ?? true, type: String
            if url.pathExtension.lowercased() == "swift" { guard isListed else { continue }; hasSwift = true; type = "source" }
            else if NativeLanguage(url) != nil { guard isListed else { continue }; hasNative = true; type = "source" }
            else if NativeLanguage.isHeader(url) { type = "header" }
            else { type = target.resources.contains { TargetValidator.covered(path, by: [$0.path]) } || TargetValidator.isCompiled(path + "/x") || TargetValidator.isCompiled(path) ? "resource" : "unknown" }
            files.append(File(path: url.path, type: type))
        }
        let isNative = hasNative && !hasSwift
        var result = Target(id: id, name: target.name, directory: directory.path, type: target.kind == .systemLibrary ? "system" : isNative ? "clang" : "swift", kind: kind, moduleName: target.moduleName, files: files, dependencies: needs)
        result.conditions = isNative ? (target.clang.c + target.clang.cxx).filter { $0.hasPrefix("-D") }.map { String($0.dropFirst(2)) } : target.settings.flags.compactMap(\.first).filter { $0.hasPrefix("-D") }.map { String($0.dropFirst(2)) }
        result.libraries = target.linker.libraries
        result.frameworks = target.linker.frameworks
        result.headers = target.clang.headerSearchPaths
        if isNative { result.publicHeaders = directory.appendingPathComponent(target.publicHeadersPath ?? "include").path }
        return result
    }

    // MARK: Progetto

    static func project(_ project: AppProject, target: ProjectTarget) -> PluginInput {
        var input = PluginInput()
        input.target = target.name
        input.project = Project(name: project.name ?? project.root.lastPathComponent, directory: project.root.path, targets: project.targets.map { target in
            let files = target.files
            func list(_ urls: [URL], _ type: String) -> [File] { urls.map { File(path: $0.path, type: type) } }
            let all = list(files.swift + files.native, "source") + list(files.headers + files.publicHeaders, "header")
                + list(files.resources.map(\.url) + files.assetCatalogs + files.uncompilable + files.interfaces + files.dataModels, "resource")
            let kind = switch target.kind { case .app: "app"; case .library: "library"; case .appExtension: "extension"; default: "other" }
            return XcodeTarget(name: target.name, product: target.productName, kind: kind, files: all.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }, dependencies: target.dependencies)
        })
        return input
    }
}
