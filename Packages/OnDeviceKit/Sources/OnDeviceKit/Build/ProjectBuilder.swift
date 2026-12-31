import Foundation
import OnDeviceRun

public enum BuildStage: String, Sendable, CaseIterable, Codable {
    case prepare, packages, resources, compile, link, package

    public var title: String {
        switch self {
        case .prepare: "Preparazione"
        case .packages: "Pacchetti Swift"
        case .resources: "Risorse"
        case .compile: "Compilazione"
        case .link: "Collegamento"
        case .package: "Creazione dell'IPA"
        }
    }
}

public enum BuildEvent: Sendable {
    case stage(BuildStage)
    case log(String)
    /// Righe che servono solo a capire un errore: stanno nel log condiviso e non sullo schermo.
    case detail(String)
    case warning(String)
    case diagnostics([Diagnostic])
    /// La compilazione non è riuscita, e questi file potrebbero esserne la causa.
    case leftovers([BuildLeftover])
}

/// Le cartelle usate dal motore. Tutto ciò che contengono si può cancellare.
public struct BuildFolders: Sendable {
    public let root: URL
    public init(root: URL) { self.root = root.standardizedFileURL }

    var packages: URL { root.appendingPathComponent("Packages", isDirectory: true) }
    var moduleCaches: URL { root.appendingPathComponent("ModuleCaches", isDirectory: true) }
    var packageProducts: URL { root.appendingPathComponent("PackageProducts", isDirectory: true) }
    func work(_ id: String) -> URL { root.appendingPathComponent("Work", isDirectory: true).appendingPathComponent(id, isDirectory: true) }

    /// I moduli compilati contengono percorsi assoluti. Il contenitore dell'app può cambiare posto (aggiornamenti, LiveContainer):
    /// in quel caso si riparte da zero.
    func resetIfMoved() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let note = root.appendingPathComponent(".location")
        guard (try? String(contentsOf: note, encoding: .utf8)) != root.path else { return }
        for folder in [moduleCaches, packageProducts, root.appendingPathComponent("Work")] { try? fm.removeItem(at: folder) }
        try root.path.write(to: note, atomically: true, encoding: .utf8)
    }
}

/// Segna una compilazione in corso. Il compilatore gira dentro l'app: se esaurisce la memoria, si chiude tutta l'app e al
/// riavvio questo file è l'unica traccia.
public struct BuildMarker: Codable, Sendable {
    public let project: String
    public let step: String
    /// Le ultime righe del registro: a che punto era e, se si è chiusa per un errore, dove.
    public var log: String?
    /// Vero se si è chiusa per un errore. Altrimenti di solito è iOS, per la memoria.
    public var isCrash: Bool { log?.contains(ODRUN_CRASHED) == true }

    static func file(_ folders: BuildFolders) -> URL { folders.root.appendingPathComponent("in-progress.json") }

    static func write(project: String, step: String, in folders: BuildFolders) {
        try? JSONEncoder().encode(BuildMarker(project: project, step: step)).write(to: file(folders), options: .atomic)
        BuildLog.open(log(folders))
        BuildLog.note("\(project) · \(step)")
    }

    private static func log(_ folders: BuildFolders) -> URL { folders.root.appendingPathComponent("registro.txt") }

    static func clear(_ folders: BuildFolders) {
        BuildLog.close()
        for file in [file(folders), log(folders)] { try? FileManager.default.removeItem(at: file) }
    }

    /// L'ultima compilazione interrotta dalla chiusura dell'app, se c'è. La lettura la cancella.
    public static func takeInterrupted(_ folders: BuildFolders) -> BuildMarker? {
        defer { clear(folders) }
        var marker = (try? Data(contentsOf: file(folders))).flatMap { try? JSONDecoder().decode(BuildMarker.self, from: $0) }
        marker?.log = (try? Data(contentsOf: log(folders))).map { String(decoding: $0.suffix(8 << 10), as: UTF8.self) }
        return marker
    }
}

/// Dove stanno i moduli compilati di un progetto. L'app e le sue estensioni condividono quelli uguali.
final class ModuleFolders {
    private let root: URL
    private var used = Set<String>()

    init(root: URL) { self.root = root }

    func folder(_ module: String, context: String) -> URL {
        let name = "\(module)-\(context.prefix(12))"
        used.insert(name)
        return root.appendingPathComponent(name, isDirectory: true)
    }

    /// Le cartelle di un modulo, in tutte le sue versioni.
    func folders(of module: String) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []).filter { url in
            let name = url.lastPathComponent
            return name.hasPrefix(module + "-") && name.count == module.count + 13
        }
    }

    /// Dopo una compilazione completa, le versioni che nessuno ha usato non servono più.
    func prune() {
        for url in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] where !used.contains(url.lastPathComponent) {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

public struct BuildRequest: Sendable {
    public var project: AppProject
    public var target: String
    public var configuration: String
    public var platform: BuildPlatform
    /// nil: l'SDK più recente installato.
    public var sdkVersion: String?
    /// Identifica la cartella di lavoro, riusata tra una compilazione e l'altra.
    public var workID: String
    public var output: URL
    /// Framework binari creati o importati per questo progetto.
    public var binaries: BinaryStore?
    /// Ciò che è stato preparato su GitHub per questo progetto.
    public var prepared: PreparedStore?
    /// Il progetto prima che gli script ne cambiassero i file.
    var original: AppProject?

    public init(project: AppProject, target: String, configuration: String, platform: BuildPlatform = .device, sdkVersion: String? = nil, workID: String, output: URL,
                binaries: BinaryStore? = nil, prepared: PreparedStore? = nil) {
        self.project = project; self.target = target; self.configuration = configuration; self.platform = platform
        self.sdkVersion = sdkVersion; self.workID = workID; self.output = output; self.binaries = binaries; self.prepared = prepared
    }
}

public struct BuildOutput: Equatable, Sendable {
    public let ipa: URL
    public let bundleIdentifier: String
    public let displayName: String
    public let version: String
    /// La cartella `.app` usata per l'IPA; viene sostituita alla compilazione successiva.
    public let app: URL
}

public enum BuildFailure: MessageDescribing, Equatable {
    case compiler(module: String, errors: Int)
    case toolCrashed(module: String, code: Int32)
    case linker(String)
    /// Framework binari usati dal progetto che non ci sono.
    case missingBinaries([MissingBinary])
    /// File che il progetto elenca e che non ci sono.
    case missingFiles([String])

    public func messageText() -> String {
        switch self {
        case .compiler(let module, let errors):
            errors == 1 ? "\(module): 1 errore di compilazione." : errors > 1 ? "\(module): \(errors) errori di compilazione." : "\(module): il compilatore ha segnalato un errore, vedi il log."
        case .toolCrashed(let module, let code): "\(module): il compilatore non è partito (codice \(code))."
        case .missingFiles(let files):
            "\(files.count == 1 ? "Manca" : "Mancano") \(files.prefix(5).joined(separator: ", "))\(files.count > 5 ? ", …" : ""). Se li crea uno script del progetto, preparali su GitHub."
        case .linker(let detail): "Collegamento non riuscito: \(detail)"
        case .missingBinaries(let missing):
            "\(missing.count == 1 ? "Manca" : "Mancano") \(missing.map(\.name).joined(separator: ", ")): \(missing.count == 1 ? "non è" : "non sono") nel progetto. "
                + (missing.allSatisfy { $0.recipe != nil } ? "Si \(missing.count == 1 ? "crea" : "creano") una volta sola su GitHub, oppure si \(missing.count == 1 ? "importa" : "importano") da uno zip."
                   : "\(missing.count == 1 ? "Importalo" : "Importali") da uno zip.")
        }
    }
}

/// Compila un progetto in un IPA, tutto dentro al processo dell'app.
public struct ProjectBuilder: Sendable {
    public typealias Report = @Sendable (BuildEvent) -> Void

    private let toolchain: Toolchain
    private let layout: ToolchainLayout
    private let folders: BuildFolders
    private let source: any PackageSource
    private let compilerID: String
    private let report: Report
    private static let minFreeBytes = 400 << 20

    public init(toolchain: Toolchain, layout: ToolchainLayout, folders: BuildFolders, source: any PackageSource, compilerID: String, report: @escaping Report) {
        self.toolchain = toolchain; self.layout = layout; self.folders = folders; self.source = source; self.compilerID = compilerID; self.report = report
    }

    public func build(_ request: BuildRequest) async throws -> BuildOutput {
        do { return try await make(request) } catch {
            if !(error is CancellationError) { report(.leftovers(leftovers(request, after: OnDeviceError.describe(error)))) }
            throw error
        }
    }

    /// Ciò che si può togliere qualunque sia l'errore. I passi che sanno che cosa non hanno compilato lo dicono da sé, prima.
    private func leftovers(_ request: BuildRequest, after message: String) -> [BuildLeftover] {
        let imported = (request.binaries?.installed ?? []).map(\.name).filter { message.contains(($0 as NSString).deletingPathExtension) }
        return (imported.compactMap { name in
            request.binaries?.url(name).map { BuildLeftover(name, "Il framework tenuto da parte: poi si crea o si importa di nuovo.", [$0]) }
        } + [.everything(of: request.workID, in: folders)]).filter(\.exists)
    }

    private func make(_ request: BuildRequest) async throws -> BuildOutput {
        defer { BuildMarker.clear(folders) }
        report(.stage(.prepare))
        let missing = layout.missingParts()
        guard missing.isEmpty else { throw OnDeviceError("Questa copia dell'app non contiene il compilatore completo (manca \(missing.joined(separator: ", "))).") }
        try folders.resetIfMoved()
        try checkSpace()
        let work = folders.work(request.workID)
        guard var app = request.project.targets.first(where: { $0.name == request.target }) else { throw OnDeviceError("Il target \(request.target) non esiste.") }
        guard app.kind == .app else { throw OnDeviceError("\(app.name) non è un'app.") }
        let logs = work.appendingPathComponent("logs", isDirectory: true)
        try? FileManager.default.removeItem(at: logs)
        try buildRecipes(request, app: app, work: work, logs: logs)
        // Gli script vengono per primi: possono creare i sorgenti.
        var request = request
        let scripts = try ScriptRunner(request: request, work: work, report: report)
        let used = try ([app] + request.project.extensions(of: app).filter(\.canBeCompiledHere)).flatMap { try request.project.libraries(for: $0) + [$0] }.reduce(into: [ProjectTarget]()) { list, next in if !list.contains(where: { $0.name == next.name }) { list.append(next) } }
        scripts.skipFinalScripts(of: used.filter { $0.kind == .library })
        request.original = request.project
        request.project = try scripts.beforeCompile(request.project.aggregates(of: used) + used)
        app = request.project.targets.first { $0.name == app.name } ?? app
        defer { scripts.remember() }
        let tools = try ToolRunner(toolchain: toolchain, logs: logs)
        let products = ModuleFolders(root: work.appendingPathComponent("modules", isDirectory: true))
        var job = BuildJob(request: request, target: app, work: work, tools: tools, folders: folders, products: products, scripts: scripts, compilerID: compilerID, report: report)
        do { try job.prepare(layout) } catch let error as BuildFailure {
            if case .missingFiles(let files) = error { scripts.missing = files } else if case .missingBinaries(let items) = error { scripts.missing = items.flatMap { item in used.flatMap(\.binaries).filter { $0.name == item.name }.map { ProjectPaths.relative($0.url, to: request.project.root) } } }
            throw error
        }
        // Prima le estensioni: sono piccole, e un errore si scopre senza aspettare tutta l'app.
        var extensions: [BuildJob.Bundle] = []
        for target in job.extensions {
            report(.log("Estensione \(target.name)"))
            var part = BuildJob(request: request, target: target, work: work.appendingPathComponent("extensions/\(target.name)", isDirectory: true), tools: tools, folders: folders, products: products, scripts: scripts,
                                compilerID: compilerID) { event in if case .stage = event {} else { report(event) } }
            try part.prepare(layout)
            try await run(&part)
            extensions.append(try part.bundle())
        }
        try await run(&job)
        products.prune()
        return try job.package(extensions)
    }

    /// Crea i framework che il progetto ricava da codice Rust: quelli che mancano, e quelli creati qui da sorgenti che poi sono cambiati.
    private func buildRecipes(_ request: BuildRequest, app: ProjectTarget, work: URL, logs: URL) throws {
        guard let store = request.binaries, RustRuntime.isAvailable else { return }
        let project = request.project, used = try ([app] + project.extensions(of: app).filter(\.canBeCompiledHere)).flatMap { try project.libraries(for: $0) + [$0] }
        var seen = Set<String>()
        for binary in used.flatMap(\.binaries) where seen.insert(binary.name).inserted {
            let place = project.locate(binary, store: store), old = store.source(of: binary.name)
            guard place == nil || old != nil && place == store.url(binary.name), let recipe = BinaryRecipe.find(for: binary.name, in: project.root), RecipeRunner.canRun(recipe) else { continue }
            let source = RecipeRunner.fingerprint(recipe, in: project.root), path = ProjectPaths.relative(binary.url, to: project.root), missing = binary
            guard place == nil || old != source else { continue }
            try Task.checkCancellation()
            report(.log("Creo \(missing.name) con \(recipe.script): la prima volta può richiedere molto tempo."))
            BuildMarker.write(project: request.project.targets.first { $0.name == request.target }?.name ?? request.target, step: missing.name, in: folders)
            let env = try layout.environment(platform: request.platform, sdkVersion: request.sdkVersion, minOS: DeploymentTarget.minimum, moduleCaches: folders.moduleCaches, compilerID: compilerID)
            let tools = try ToolRunner(toolchain: toolchain, logs: logs)
            let commands = CompilerCommands(env: env, clang: { tools.clang([$0], label: "rust-c").first ?? ToolResult(exitCode: 1, log: "") }, link: { tools.link($0, label: "rust-link") }, scratch: work.appendingPathComponent("rust-tmp", isDirectory: true))
            let folder = work.appendingPathComponent("rust", isDirectory: true), log = CargoLog()
            let runner = RecipeRunner(root: request.project.root, work: folder, commands: commands, report: report, cargo: log)
            do {
                try store.install(try runner.run(recipe, name: missing.name, path: path), as: missing.name)
                try store.setSource(source, of: missing.name)
            } catch is RecipeRunner.Offline {
                throw OnDeviceError("Per creare \(missing.name) servono pacchetti da scaricare: controlla la connessione e riprova.")
            } catch {
                if !(error is CancellationError) {
                    let place = RustRuntime.current
                    report(.leftovers(BuildLeftover.rust(script: recipe.script, crate: log.crate, work: folder, copy: runner.copy, home: place?.home, standard: place?.archive == nil ? nil : place?.root, isStandardDamaged: log.isStandardDamaged)))
                }
                if !(error is CancellationError) { request.prepared?.markScripts((request.prepared?.failedScripts ?? []).union([RecipeRunner.key(recipe, in: project.root)])) }
                throw error
            }
            report(.log("\(missing.name) è pronto: resta per le prossime compilazioni."))
        }
    }

    /// Traduce in anticipo i moduli di sistema più usati, che altrimenti rallentano di minuti la prima compilazione.
    /// Restano nella cache: con lo stesso compilatore e lo stesso SDK la seconda volta non fa niente.
    public func prepareSystemModules(platform: BuildPlatform = .device) throws {
        defer { BuildMarker.clear(folders) }
        try folders.resetIfMoved()
        try checkSpace()
        let env = try layout.environment(platform: platform, sdkVersion: nil, minOS: DeploymentTarget.minimum, moduleCaches: folders.moduleCaches, compilerID: compilerID)
        let note = URL(fileURLWithPath: env.moduleCachePath).appendingPathComponent("prepared"), key = SourceDigest.compute(files: [], salt: [env.compilerID, env.sdk, env.resourceDir])
        guard (try? String(contentsOf: note, encoding: .utf8)) != key else { return }
        let work = folders.work("system-modules")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let source = work.appendingPathComponent("Moduli.swift")
        try "import Foundation\nimport SwiftUI\nimport UIKit\n".write(to: source, atomically: true, encoding: .utf8)
        BuildMarker.write(project: "Moduli di sistema", step: "SwiftUI", in: folders)
        let arguments = try BuildArgs.project(sources: [source], moduleName: "Moduli", options: SwiftModuleOptions(), isLibrary: true, env: env, importPaths: [], clangFlags: [],
                                              objectOut: work.appendingPathComponent("Moduli.o").path)
        let result = try ToolRunner(toolchain: toolchain, logs: work.appendingPathComponent("logs", isDirectory: true)).frontend(arguments, label: "moduli")
        guard result.succeeded else { throw OnDeviceError("I moduli di sistema non si compilano: \(result.log.prefix(500))") }
        try key.write(to: note, atomically: true, encoding: .utf8)
    }

    /// Dai pacchetti all'eseguibile.
    private func run(_ job: inout BuildJob) async throws {
        try await job.buildPackages(source)
        try Task.checkCancellation()
        try job.convertAssets()
        try Task.checkCancellation()
        try job.compile()
        try Task.checkCancellation()
        try job.link()
        try Task.checkCancellation()
    }

    private func checkSpace() throws {
        let values = try? folders.root.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        if let free = values?.volumeAvailableCapacity, free > 0, free < Self.minFreeBytes {
            throw OnDeviceError("Spazio insufficiente: servono almeno \(Self.minFreeBytes >> 20) MB liberi.")
        }
    }
}
