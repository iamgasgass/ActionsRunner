import Foundation

/// Lo stato della compilazione di un'app o di una sua estensione. I passi vanno chiamati nell'ordine usato da `ProjectBuilder`.
struct BuildJob {
    private struct Module {
        var target: ProjectTarget
        let sourceRoot: URL
        var options: SwiftModuleOptions
        var catalogs: [AssetCatalog] = []
        var generated: [URL] = []
        var binaries: [ResolvedBinary] = []
        /// Le cartelle in cui cercare header e moduli, secondo le impostazioni.
        var paths: [String] = []
        var linker = LinkerOptions()
        var clang = ClangOptions()
    }

    private let request: BuildRequest
    private let app: ProjectTarget
    private let work: URL
    private let tools: ToolRunner
    private let folders: BuildFolders
    private let products: ModuleFolders
    private let scripts: ScriptRunner
    private let compilerID: String
    private let report: ProjectBuilder.Report

    /// Framework interni in ordine di dipendenza, poi l'app.
    private var modules: [Module] = []
    private var env: BuildEnvironment!
    private var packages = PackageBuildPlan(steps: [])
    private var assets = AssetCompiler.Output()
    private var objects: [String] = []
    /// I valori da cui si ricavano le azioni per Comandi Rapidi, di ogni modulo.
    private var constants: [URL] = []
    /// Le azioni di un modulo non si sono potute leggere.
    private var missesIntents = false
    private var headers: ProjectHeaders!
    /// Lingue usate dai sorgenti nativi: decidono le librerie da collegare.
    private var usesCxx = false, usesObjectiveC = false
    /// Le estensioni da compilare e mettere nell'app.
    private(set) var extensions: [ProjectTarget] = []
    /// Come sono adesso i file da cui dipende ciò che è stato preparato su GitHub.
    private var current = PreparationRequest.Part()
    private var isExtension: Bool { app.kind == .appExtension }
    private var executable: URL { work.appendingPathComponent("link/app") }

    init(request: BuildRequest, target: ProjectTarget, work: URL, tools: ToolRunner, folders: BuildFolders, products: ModuleFolders, scripts: ScriptRunner, compilerID: String, report: @escaping ProjectBuilder.Report) {
        self.request = request; app = target; self.work = work; self.tools = tools; self.folders = folders; self.products = products
        self.scripts = scripts; self.compilerID = compilerID; self.report = report
    }

    private func warn(_ text: String) { report(.warning(text)) }
    private func mark(_ step: String) { BuildMarker.write(project: app.name, step: step, in: folders) }

    // MARK: Preparazione

    mutating func prepare(_ layout: ToolchainLayout) throws {
        let project = request.project
        let targets = try project.libraries(for: app) + [app]
        if !isExtension {
            for warning in project.warnings { warn(warning) }
            // Prima di tutto: senza un file la compilazione fallirebbe comunque, ma dopo minuti e con un errore oscuro.
            let all = project.extensions(of: app)
            extensions = all.filter(\.canBeCompiledHere)
            let used = try targets + extensions.flatMap { try project.libraries(for: $0) + [$0] }
            let missing = project.missingBinaries(in: used, store: request.binaries)
            guard missing.isEmpty else { throw BuildFailure.missingBinaries(missing) }
            let files = used.flatMap(\.missing).map { ProjectPaths.relative($0, to: project.root) }
            guard files.isEmpty else { throw BuildFailure.missingFiles(files.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }) }
            // Degli script si è già detto, uno per uno.
            for gap in (request.original ?? project).gaps(for: app.name, binaries: request.binaries, prepared: request.prepared) where gap.kind != .scripts {
                warn(gap.isOutdated ? "Cambiato dopo la preparazione su GitHub: \(gap.message)." : "Non incluso nell'app: \(gap.message). Preparalo su GitHub per averlo.")
            }
        }
        current = try fingerprint(app)
        // I target del progetto si collegano con i loro file, anche quando le impostazioni li nominano come librerie.
        let compiled = Set(project.targets.filter { $0.kind == .library }.flatMap { [$0.productName, $0.moduleName] })
        for target in targets {
            try checkSupported(target)
            let sourceRoot = target.settings["SRCROOT"].map { URL(fileURLWithPath: $0) } ?? request.project.root
            let options = SwiftModuleOptions(settings: target.settings, configuration: request.configuration, sourceRoot: sourceRoot,
                                             root: request.project.root, warn: { warn("\(target.name): \($0)") })
            var module = Module(target: target, sourceRoot: sourceRoot, options: options)
            // Con questa opzione il compilatore ricrea da zero tutti i moduli di sistema, minuti di lavoro. Serve solo a chi distingue
            // le estensioni nelle annotazioni di disponibilità: il collegamento la usa comunque.
            if isExtension, target.name == app.name, Self.sources(of: target, contain: "ApplicationExtension\\b") { module.options.flags.append("-application-extension") }
            if target.files.dataModels.contains(where: { !ResourceCompiler.supports($0) }), let prepared = request.prepared, reference?.part.resources == current.resources { module.generated = prepared.derivedSources(for: target) }
            module.binaries = try target.binaries.compactMap { reference in
                guard let url = request.project.locate(reference, store: request.binaries) else { return nil }
                var binary = try ResolvedBinary(url, platform: request.platform)
                if reference.isOnlyEmbedded { binary.linkArguments = binary.onlyEmbedded }
                if reference.isWhole { binary.linkArguments = ["-force_load", binary.binary.path] }
                return binary
            }
            module.linker = LinkerOptions(target.settings.words("OTHER_LDFLAGS"))
            // Quelle del progetto sono già tra i suoi framework.
            let own = Set(target.binaries.compactMap(\.linkedAs))
            module.linker.libraries.removeAll(where: own.contains)
            module.linker.libraries.removeAll(where: compiled.contains)
            for list in [\LinkerOptions.frameworks, \.weakFrameworks] { module.linker[keyPath: list].removeAll { own.contains("\($0).framework") || compiled.contains($0) } }
            if !module.linker.ignored.isEmpty { warn("\(target.name): opzioni del linker ignorate: \(module.linker.ignored.joined(separator: " ")).") }
            modules.append(module)
        }
        headers = ProjectHeaders(project: project, targets: targets, folder: work.appendingPathComponent("headers", isDirectory: true))
        let wanted = app.settings["IPHONEOS_DEPLOYMENT_TARGET"] ?? DeploymentTarget.minimum
        env = try layout.environment(platform: request.platform, sdkVersion: request.sdkVersion, minOS: wanted, moduleCaches: folders.moduleCaches, compilerID: compilerID)
        if env.minOS.compare(wanted, options: .numeric) == .orderedDescending, env.minOS != wanted + ".0" {
            warn("Il progetto supporta iOS \(wanted), ma sul dispositivo la versione minima è iOS \(env.minOS).")
        }
        let others = [project.scripted, project.overlay].compactMap { $0 }
        for index in modules.indices {
            let module = modules[index]
            modules[index].paths = ClangOptions.searchPaths(settings: module.target.settings, sourceRoot: module.sourceRoot, root: project.root, sdk: env.sdk, others: others)
        }
        for index in modules.indices where !modules[index].target.files.native.isEmpty {
            let module = modules[index], name = module.target.name
            modules[index].clang = ClangOptions(settings: module.target.settings, configuration: request.configuration, sourceRoot: module.sourceRoot, root: project.root, sdk: env.sdk, others: others,
                                                warn: { warn("\(name): \($0)") })
            modules[index].clang.perFile = module.target.files.flags
        }
        report(.log("\(ToolchainInfo.displayVersion) · SDK iOS \(env.sdkVersion) · \(env.triple) · \(request.configuration)"))
    }

    /// Conta il progetto com'era prima degli script, lo stesso su cui si basa la preparazione.
    private func fingerprint(_ target: ProjectTarget) throws -> PreparationRequest.Part {
        let project = request.original ?? request.project, target = project.targets.first { $0.name == target.name } ?? target
        return project.fingerprint(target, try project.libraries(for: target) + [target])
    }

    private func checkSupported(_ target: ProjectTarget) throws {
        // Un framework può essere fatto di soli header.
        guard !target.files.swift.isEmpty || !target.files.native.isEmpty || (target.kind == .library && !target.files.headers.isEmpty) else {
            throw OnDeviceError("\(target.name) non contiene codice da compilare.")
        }
    }

    /// L'app compilata su GitHub da cui prendere ciò che qui non si può creare.
    private var reference: ReferenceApp? {
        guard let store = request.prepared, let manifest = store.manifest, manifest.hasApp == true, manifest.target == request.target, manifest.platform == request.platform.sdkName,
              let part = manifest.part(app) else { return nil }
        guard isExtension else { return ReferenceApp(root: store.app, part: part, current: current) }
        return ReferenceApp(root: store.app.appendingPathComponent(folder(for: app)), part: part, current: current)
    }

    private func folder(for target: ProjectTarget) -> String { "\(target.isExtensionKit ? "Extensions" : "PlugIns")/\(target.wrapperName)" }

    // MARK: Pacchetti

    mutating func buildPackages(_ source: any PackageSource) async throws {
        let plugins = modules.flatMap(\.target.plugins)
        let products = (modules.flatMap(\.target.products) + plugins).reduce(into: [ProjectTarget.Product]()) { if !$0.contains($1) { $0.append($1) } }
        guard !products.isEmpty else { return }
        report(.stage(.packages))
        var imports = modules.reduce(into: Set<String>()) { $0.formUnion($1.target.imports) }
        // Dagli header di Objective-C non si ricava con certezza quali moduli servono: si compilano tutti i prodotti del target.
        let native = Set(modules.filter { !$0.target.files.native.isEmpty }.flatMap(\.target.products).map(\.name))
        let report = report
        let workspace = PackageWorkspace(project: request.project, store: PackageSourceStore(root: folders.packages, configuration: request.configuration), source: source) { progress in
            switch progress {
            case .resolving: report(.log("Risolvo le versioni dei pacchetti…"))
            case .downloading(let id): report(.log("Scarico \(LocalPackages.clean(id))…"))
            case .checking: break
            }
        }
        let inputs = try await workspace.resolve(products, imports: imports)
        for input in inputs { report(.log("\(input.manifest.name) \(LocalPackages.isLocal(input.identity) ? "(locale)" : input.tag.title)")) }
        try Task.checkCancellation()
        do {
            let artifacts = BinaryArtifacts(root: folders.packages.appendingPathComponent(".binaries", isDirectory: true), source: source)
            let sdk = URL(fileURLWithPath: env.sdk), platform = request.platform, folder = folders.packageProducts, minOS = env.minOS
            let convert: PackageBuildPlan.Convert = { target, package, key in
                let output = try ResourceCompiler.compile(package: target.compiled, root: package, module: target.target.moduleName, hasSwift: target.kind == .swift,
                                                          headers: FileTree.files(in: target.directory, root: package).map(\.1).filter(NativeLanguage.isHeader), sdk: sdk, minOS: minOS, platform: platform,
                                                          into: folder.appendingPathComponent("resources-\(key)", isDirectory: true))
                for warning in output.warnings { report(.warning("\(target.target.name): \(warning)")) }
                return output
            }
            let names = Set(plugins.map(\.name)), declared = Set(products.map(\.name))
            var graph = try PackageBuildPlan.graph(imports: imports, products: native, declared: declared, plugins: names, packages: inputs), generated: [PackageBuildPlan.Node: PackageBuildPlan.Generated] = [:]
            if let first = graph {
                // I plugin scrivono dei sorgenti: vengono prima di tutto.
                var used: [Int: [PackageBuildPlan.Node]] = [:]
                for index in modules.indices {
                    used[index] = try modules[index].target.plugins.map { item in
                        guard let node = PackageBuildPlan.plugin(named: item.name, package: item.package, in: first) else { throw OnDeviceError("Nessun pacchetto del progetto fornisce il plugin \(item.name).") }
                        return node
                    }
                }
                let build: (PackageBuildPlan) throws -> Void = { [self] plan in try self.build(plan) }
                var stage = PluginStage(graph: first, project: request.project, env: env.packageBuild, cacheRoot: folders.packageProducts, work: work.appendingPathComponent("plugins", isDirectory: true),
                                        artifacts: artifacts, convert: convert, report: report, build: build)
                try await stage.run(try PackageBuildPlan.pluginTasks(first, plugins: used.sorted { $0.key < $1.key }.flatMap(\.value)))
                for (index, nodes) in used.sorted(by: { $0.key < $1.key }) {
                    for node in nodes {
                        let files = try await stage.run(node, on: modules[index].target)
                        for file in files.sources + files.resources { modules[index].target.files.add(file, root: file.deletingLastPathComponent()) }
                    }
                }
                // Ciò che è stato scritto può usare altri pacchetti.
                let all = modules.reduce(into: Set<String>()) { $0.formUnion($1.target.imports) }
                if all != imports {
                    imports = all
                    graph = try PackageBuildPlan.graph(imports: imports, products: native, declared: declared, plugins: names, packages: inputs)
                    if let graph { stage.graph = graph; try await stage.run(try PackageBuildPlan.pluginTasks(graph, plugins: [])) }
                }
                generated = stage.generated
            }
            var binaries: [PackageBuildPlan.BinaryTarget: ResolvedBinary] = [:]
            for item in try PackageBuildPlan.binaryTargets(imports: imports, products: native, declared: declared, packages: inputs) {
                let url = try await artifacts.locate(item.target, package: item.package.directory) { report(.log("Scarico il framework \(item.target.name)…")) }
                binaries[item.key] = try ResolvedBinary(url, platform: request.platform)
            }
            if let graph { packages = try PackageBuildPlan.make(graph, generated: generated, binaries: binaries, env: env.packageBuild, cacheRoot: folders.packageProducts, convert: convert) }
        }
        catch let error as MessageDescribing { throw OnDeviceError(LocalPackages.clean(error.messageText())) }
        try build(packages)
    }

    /// Compila i moduli dei pacchetti che non sono già pronti.
    private func build(_ packages: PackageBuildPlan) throws {
        // I pacchetti si compilano ottimizzati anche in Debug: restano in cache e il codice generico è molto più veloce.
        let env = env!, tools = tools, folders = folders, app = app.name, threads = tools.threads
        let runner = PackageBuildRunner(moduleArguments: { try BuildArgs.package($0, env: env, optimize: true, threads: threads) }, compile: { step, arguments in
            BuildMarker.write(project: app, step: step.module, in: folders)
            let result = tools.frontend(arguments, label: step.module)
            return PackageCompileOutput(exitCode: result.exitCode, log: result.log)
        }, compileNative: { step in
            BuildMarker.write(project: app, step: step.module, in: folders)
            do {
                let output = try NativeCompiler(tools: tools, env: step.isHost ? env.host : env, folder: step.directory.appendingPathComponent("objects", isDirectory: true), salt: []).compile(step.sources, options: step.clang)
                try output.objects.map(\.path).joined(separator: "\n").write(to: step.objectList, atomically: true, encoding: .utf8)
                return PackageCompileOutput(exitCode: 0, log: output.log)
            } catch let error as NativeCompiler.Failure { return PackageCompileOutput(exitCode: error.exitCode, log: error.log) }
        }, linkMacro: { step, objects in
            let modules = step.linked + [step]
            let result = tools.link(BuildArgs.linkMacro(objects: objects, output: (step.programFile ?? step.macroFile).path, isProgram: step.program != nil, frameworks: unique(modules.flatMap(\.linker.frameworks)),
                                                        libraries: unique(modules.flatMap(\.linker.libraries) + (PackageBuildPlan(steps: modules).hasCxx ? ["c++"] : [])), env: env), label: step.module)
            return PackageCompileOutput(exitCode: result.exitCode, log: result.log)
        })
        if packages.steps.contains(where: { $0.kind == .macro || ($0.program != nil && $0.usesSyntax) }) {
            guard let gate = env.macroGate else { throw MacroFile.missing }
            try MacroHost.shared.prepare(gate: gate, server: env.pluginServerPath, libraries: env.pluginPath)
        }
        switch runner.run(packages, progress: { report(.log("Compilo \($0.module) (\($0.index)/\($0.total))…")) }) {
        case .built(_, let reused): if !reused.isEmpty { report(.log("Moduli già compilati: \(reused.joined(separator: ", ")).")) }
        case .setupFailed(let message): throw OnDeviceError(message)
        case .failed(let step, let code, let log):
            var suspects = [BuildLeftover("Modulo \(step.module)", "Si ricompila.", [step.directory])]
            if ProjectPaths.isInside(step.packageRoot, root: folders.packages) { suspects.append(.init("Sorgenti di \(step.package)", "Si riscaricano: serve Internet.", isSuspect: false, [step.packageRoot])) }
            throw failure(module: "\(step.package)/\(step.module)", code: code, log: log, root: step.packageRoot, suspects: suspects)
        }
    }

    // MARK: Risorse

    mutating func convertAssets() throws {
        report(.stage(.resources))
        for index in modules.indices {
            modules[index].catalogs = modules[index].target.files.assetCatalogs.map { AssetCatalog($0, root: request.project.owner(of: $0)) }
        }
        try compileModelsAndShaders()
        try convertBundles()
        // I framework interni sono nell'app: il catalogo è uno solo, e per i nomi uguali vale quello dell'app.
        let all = modules.reversed().flatMap(\.catalogs), settings = app.settings
        if all.isEmpty { return }
        report(.log("Compilo i cataloghi (\(all.count))…"))
        var options = AssetCompiler.Options(minOS: env.minOS, families: Set(InfoPlistBuilder.families(settings)), icon: isExtension ? nil : settings["ASSETCATALOG_COMPILER_APPICON_NAME"] ?? "AppIcon",
                                            accent: settings["ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME"])
        options.alternates = settings.isTrue("ASSETCATALOG_COMPILER_INCLUDE_ALL_APPICON_ASSETS") ? nil : Set(settings.words("ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES"))
        let output = try AssetCompiler(directory: work.appendingPathComponent("assets", isDirectory: true), options: options).compile(all)
        assets.files += output.files
        assets.info = output.info
        output.warnings.forEach(warn)
        for index in modules.indices where !modules[index].target.files.swift.isEmpty {
            let target = modules[index].target
            guard let source = AssetSymbols.source(modules[index].catalogs, symbolExtensions: target.settings.isTrue("ASSETCATALOG_COMPILER_GENERATE_SWIFT_ASSET_SYMBOL_EXTENSIONS")) else { continue }
            modules[index].generated.append(try ResourceCompiler.write(source, as: AssetSymbols.fileName, in: work.appendingPathComponent("generated/\(target.moduleName)", isDirectory: true)))
        }
    }

    /// Le risorse dei target che producono un `.bundle`, con ciò che se ne ricava.
    private mutating func convertBundles() throws {
        for bundle in modules.flatMap(\.target.bundles).reduce(into: [ProjectTarget.ResourceFolder]()) { list, next in if !list.contains(where: { $0.folder == next.folder }) { list.append(next) } } {
            let files = bundle.files, items = files.assetCatalogs + files.interfaces + files.dataModels + files.uncompilable
            let plain = files.resources.map { (path: $0.destination, url: $0.url) }
            var made: [(path: String, url: URL)] = []
            if !items.isEmpty {
                let output = try ResourceCompiler.compile(package: items, root: items.first.map { request.project.owner(of: $0) } ?? request.project.root, module: bundle.module, hasSwift: false, headers: [], sdk: URL(fileURLWithPath: env.sdk),
                                                          minOS: env.minOS, platform: request.platform, into: work.appendingPathComponent("generated/\(bundle.folder)", isDirectory: true))
                made = output.files
                output.warnings.forEach(warn)
            }
            assets.files += (plain + made).map { ("\(bundle.folder)/\($0.path)", $0.url) }
        }
    }

    /// Modelli Core Data di ogni modulo e shader Metal, che finiscono tutti in un'unica libreria.
    private mutating func compileModelsAndShaders() throws {
        for index in modules.indices {
            let target = modules[index].target, models = target.files.dataModels.filter { ResourceCompiler.supports($0) }
            guard !models.isEmpty else { continue }
            report(.log("Compilo i modelli Core Data di \(target.name)…"))
            // I sorgenti preparati su GitHub, se ci sono, comprendono tutte le entità.
            let output = try ResourceCompiler.compile(models: models, module: target.moduleName, sources: modules[index].generated.isEmpty && !target.files.swift.isEmpty,
                                                      into: work.appendingPathComponent("generated/\(target.moduleName)", isDirectory: true))
            assets.files += output.files
            modules[index].generated += output.sources
        }
        for target in modules.map(\.target) where !target.files.interfaces.isEmpty {
            // Le altre arrivano da ciò che è stato preparato su GitHub.
            let interfaces = target.files.interfaces.filter { ResourceCompiler.supports($0) }
            guard !interfaces.isEmpty else { continue }
            report(.log("Compilo le interfacce di \(target.name) (\(interfaces.count) file)…"))
            assets.files += try InterfaceFiles.compile(interfaces, module: target.moduleName, minOS: env.minOS, into: work.appendingPathComponent("generated/\(target.moduleName)-interfaces", isDirectory: true))
        }
        for index in modules.indices {
            let target = modules[index].target, models = target.files.uncompilable.filter { CoreMLCompiler.extensions.contains($0.pathExtension.lowercased()) }
            guard !models.isEmpty, CoreMLCompiler.isAvailable else { continue }
            report(.log("Compilo i modelli Core ML di \(target.name)…"))
            let output = try CoreMLCompiler.compile(models, sources: !target.files.swift.isEmpty && target.settings["COREML_CODEGEN_LANGUAGE"] != "None",
                                                    into: work.appendingPathComponent("generated/\(target.moduleName)-ml", isDirectory: true))
            assets.files += output.files
            modules[index].generated += output.sources
        }
        let users = modules.filter { $0.target.files.uncompilable.contains { $0.pathExtension.lowercased() == "metal" } }
        let shaders = users.flatMap(\.target.files.uncompilable).filter { $0.pathExtension.lowercased() == "metal" }
        guard !shaders.isEmpty, MetalCompiler.isAvailable(for: request.platform) else { return }
        report(.log("Compilo gli shader Metal (\(shaders.count) file)…"))
        let library = work.appendingPathComponent(ResourceCompiler.libraryName)
        do {
            try MetalCompiler.compile(shaders, headers: users.flatMap(\.target.files.headers), sdk: URL(fileURLWithPath: env.sdk),
                                      macros: MetalCompiler.macros(users.flatMap { $0.target.settings.words("MTL_PREPROCESSOR_DEFINITIONS") }),
                                      fastMath: !users.contains { $0.target.settings["MTL_FAST_MATH"] == "NO" }, to: library)
            assets.files.append((ResourceCompiler.libraryName, library))
        } catch let error as MetalCompiler.Failure { throw failure(module: "Metal", code: 1, log: error.log, root: request.project.root) }
        catch { warn("Shader Metal non inclusi: \(OnDeviceError.describe(error))") }
    }

    // MARK: Compilazione

    mutating func compile() throws {
        report(.stage(.compile))
        try headers.prepare()
        let headerDigest = headers.digest()
        var importPaths = packages.appImportPaths, salts = packages.digestSalt + modules.flatMap(\.binaries).map(\.stamp)
        // Ciò che i sorgenti C e Objective-C possono importare: delle parti in Swift conta solo l'interfaccia.
        var nativeSalts = salts + [headerDigest]
        // Un modulo interno può esporre i tipi di un framework binario: serve anche a chi lo importa.
        var binaryFlags: [String] = []
        for (index, module) in modules.enumerated() {
            try Task.checkCancellation()
            let name = module.target.moduleName, isLibrary = index < modules.count - 1
            guard !modules[..<index].contains(where: { $0.target.moduleName == name }) else { throw OnDeviceError("Due target producono lo stesso modulo \(name).") }
            let interface = work.appendingPathComponent("interfaces/\(name)", isDirectory: true)
            binaryFlags += module.binaries.flatMap(\.importFlags)
            let needsInterface = modules[index...].contains { !$0.target.files.native.isEmpty }
            let search = try headers.searchArguments(for: module.target, generated: needsInterface ? interface : nil, system: BuildArgs.otherHeaders(env))
            if !module.target.files.swift.isEmpty {
                let seesHeaders = headers.areVisible(to: module.options)
                var clangFlags = (seesHeaders ? search : []).flatMap { ["-Xcc", $0] } + module.paths.flatMap { ["-Xcc", $0] }
                if isLibrary, headers.hasUnderlyingModule(module.target) { clangFlags.append("-import-underlying-module") }
                let print = try compileSwift(module, isLibrary: isLibrary, importPaths: &importPaths, clangFlags: binaryFlags + packages.appClangFlags + packages.appMacroFlags + clangFlags,
                                           interface: needsInterface ? interface : nil, salts: salts + (seesHeaders ? [headerDigest] : []))
                if let print { salts.append(print) }
            }
            if !module.target.files.native.isEmpty { try compileNative(module, search: search + binaryFlags + packages.clangArguments, salts: nativeSalts) }
            for (path, file) in FileTree.allFiles(in: interface) where isLibrary && needsInterface { nativeSalts.append(SourceDigest.compute(files: [(path, try Data(contentsOf: file))], salt: [])) }
        }
    }

    /// Restituisce l'impronta di ciò che il modulo offre agli altri: se non cambia, chi lo importa non va ricompilato.
    private mutating func compileSwift(_ module: Module, isLibrary: Bool, importPaths: inout [String], clangFlags: [String], interface: URL?, salts: [String]) throws -> String? {
        let name = module.target.moduleName, sources = module.target.files.swift + module.generated, env = env!, paths = importPaths, target = module
        let header = interface.map { $0.appendingPathComponent(Self.plainName(module.target.settings["SWIFT_OBJC_INTERFACE_HEADER_NAME"]) ?? "\(name)-Swift.h") }
        func arguments(_ job: SwiftJob) throws -> [String] {
            try BuildArgs.swift(job, sources: sources, moduleName: name, options: target.options, isLibrary: isLibrary, env: env, importPaths: paths, clangFlags: clangFlags)
        }
        // La cartella dipende dal contesto: un framework interno compilato per un'estensione serve così com'è anche all'app.
        let own = try arguments(.interface(module: "", header: header?.path)).filter { !$0.hasSuffix(".swift") }
        let context = SourceDigest.compute(files: [], salt: own + module.generated.map(\.path) + salts + [env.compilerID])
        let folder = products.folder(name, context: context)
        var compiler = SwiftModuleCompiler(tools: tools, name: name, folder: folder, sources: sources, incremental: !module.options.optimize, header: header, emitsModule: isLibrary,
                                           context: context, arguments: arguments)
        compiler.progress = { [report] count in report(.log(count == sources.count ? "Compilo \(name) (\(count) file)…" : "Compilo \(name): \(count) file su \(sources.count)…")) }
        mark(name)
        do {
            let output = try compiler.compile()
            if output.compiled == 0 { report(.log("\(name): nessuna modifica.")) }
            objects += output.objects
            let diagnostics = DiagnosticsParser.parse(log: output.log, snapshotDir: request.project.root.path)
            if !diagnostics.isEmpty { report(.diagnostics(diagnostics)) }
        } catch let error as SwiftModuleCompiler.Failure { throw failure(module: name, code: error.exitCode, log: error.log, root: request.project.root, suspects: compiled(name)) }
        if let header { try headers.add(swiftHeader: header, of: module.target) }
        try extractConstants(name, sources: sources, context: context, arguments: arguments)
        guard isLibrary else { return nil }
        importPaths.append(folder.path)
        return SourceDigest.compute(files: [(name, try Data(contentsOf: compiler.module))], salt: [])
    }

    /// Chiede al compilatore i valori delle azioni per Comandi Rapidi. Il modulo si è già compilato: un errore qui non ferma niente.
    private mutating func extractConstants(_ name: String, sources: [URL], context: String, arguments: (SwiftJob) throws -> [String]) throws {
        let files = sources.filter { (try? String(contentsOf: $0, encoding: .utf8)).map(AppIntentsMetadata.mayDescribeActions) ?? false }
        // Quelle preparate da Xcode, se sono ancora valide, comprendono anche le frasi per Siri.
        guard !files.isEmpty, current.intents.isEmpty || reference?.part.intents != current.intents else { return }
        let folder = work.appendingPathComponent("intents/\(name)", isDirectory: true), note = folder.appendingPathComponent("key"), fm = FileManager.default
        // Un tipo può dipendere da qualunque file del modulo.
        let key = SourceDigest.compute(files: try sources.map { ($0.path, try Data(contentsOf: $0)) }, salt: [context])
        let outputs = files.map { folder.appendingPathComponent(SwiftModuleCompiler.stem($0) + ".json") }
        if (try? String(contentsOf: note, encoding: .utf8)) != key || !outputs.allSatisfy({ fm.fileExists(atPath: $0.path) }) {
            report(.log("Leggo le azioni per Comandi Rapidi di \(name)…"))
            try? fm.removeItem(at: folder)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let protocols = folder.appendingPathComponent("protocols.json")
            try JSONEncoder().encode(AppIntentsMetadata.protocols).write(to: protocols)
            let result = tools.frontend(try arguments(.constants(zip(files, outputs).map { ($0.path, $1.path) }, protocols: protocols.path)), label: "\(name)-intents")
            guard result.succeeded, outputs.allSatisfy({ fm.fileExists(atPath: $0.path) }) else {
                report(.log(result.log))
                missesIntents = true
                return missIntents("il compilatore non le ha lette")
            }
            try key.write(to: note, atomically: true, encoding: .utf8)
        }
        constants += outputs
    }

    /// Le azioni non si possono descrivere qui: da adesso l'app propone di prepararle su GitHub.
    private func missIntents(_ reason: String) {
        warn("Azioni per Comandi Rapidi e Siri non incluse: \(reason). Preparale su GitHub per averle.")
        request.prepared?.markIntents(current.intents, reason: reason)
    }

    /// Le frasi delle scorciatoie per Siri. Senza, le scorciatoie ci sono comunque.
    private func siriFiles(_ metadata: Data, _ info: [String: Any]) throws -> [(String, Data)] {
        guard !isExtension, let identifier = info["CFBundleIdentifier"] as? String, let name = (info["CFBundleDisplayName"] ?? info["CFBundleName"]) as? String else { return [] }
        let phrases = try SiriPhrases(metadata: metadata, bundleIdentifier: identifier, appName: name, language: info["CFBundleDevelopmentRegion"] as? String ?? "en",
                                      lists: URL(fileURLWithPath: env.resourceDir).appendingPathComponent("siri", isDirectory: true))
        return try phrases?.files() ?? []
    }

    /// `Metadata.appintents`, se l'app o l'estensione ha azioni.
    private func intentFiles(_ info: [String: Any]) -> [(path: String, url: URL)] {
        guard !constants.isEmpty else { return [] }
        do {
            let metadata = try AppIntentsMetadata(values: constants.map { try Data(contentsOf: $0) })
            guard !metadata.isEmpty else { return [] }
            let files = try metadata.write(into: work.appendingPathComponent("intents/\(AppIntentsMetadata.folder)", isDirectory: true)) { [self] in try siriFiles($0, info) }
            if !missesIntents { request.prepared?.clearIntents(current.intents) }
            if !metadata.actions.isEmpty { report(.log("Azioni per Comandi Rapidi: \(metadata.actions.count).")) }
            return files
        } catch let error as AppIntentsMetadata.Unsupported { missIntents("non so descrivere \(error.detail)") } catch { missIntents(OnDeviceError.describe(error)) }
        return []
    }

    private mutating func compileNative(_ module: Module, search: [String], salts: [String]) throws {
        let name = module.target.moduleName, sources = module.target.files.native
        var options = module.clang
        options.search = search + options.search
        // Il codice di un framework non deve importare il modulo del framework stesso.
        if options.modules { options.common.append("-fmodule-name=\(name)") }
        if isExtension, module.target.name == app.name { options.common.append("-fapplication-extension") }
        mark(name)
        var compiler = NativeCompiler(tools: tools, env: env, folder: work.appendingPathComponent("native/\(name)", isDirectory: true), salt: options.modules ? salts : [])
        compiler.progress = { [report] done, total in report(.log("Compilo \(name): C e Objective-C (\(done + 1)/\(total))…")) }
        do {
            let output = try compiler.compile(sources, options: options)
            if output.compiled == 0 { report(.log("\(name): C e Objective-C, nessuna modifica.")) }
            objects += output.objects.map(\.path)
            usesCxx = usesCxx || output.usesCxx
            usesObjectiveC = usesObjectiveC || output.usesObjectiveC
            let diagnostics = DiagnosticsParser.parse(log: output.log, snapshotDir: request.project.root.path)
            if !diagnostics.isEmpty { report(.diagnostics(diagnostics)) }
        } catch let error as NativeCompiler.Failure {
            throw failure(module: name, code: error.exitCode, log: error.log, root: request.project.root, suspects: compiled(name))
        }
    }

    private static func plainName(_ text: String?) -> String? { text.flatMap { !$0.isEmpty && !$0.contains("/") && !$0.contains("\"") ? $0 : nil } }

    private func compiled(_ module: String) -> [BuildLeftover] { [.init("File compilati di \(module)", "Si ricompila solo questa parte.", products.folders(of: module))] }

    /// - suspects: i file intermedi del modulo, che potrebbero essere rovinati.
    private func failure(module: String, code: Int32, log: String, root: URL, suspects: [BuildLeftover] = []) -> BuildFailure {
        // I moduli di sistema già tradotti sono in comune fra tutti: rifarli richiede minuti, quindi solo se se ne parla.
        let system = [".pcm", ".swiftmodule'", "malformed", "module cache", "could not build module", "failed to build module"].contains { log.contains($0) }
        report(.leftovers((suspects + (system ? [.init("Moduli di sistema già tradotti", "Si rifanno alla prossima compilazione: può richiedere qualche minuto.", isSuspect: suspects.isEmpty, [URL(fileURLWithPath: env.moduleCachePath)])] : [])).filter(\.exists)))
        // Percorsi brevi: quello del contenitore, soprattutto in LiveContainer, occupa mezzo schermo.
        let prefixes = [root.path, root.resolvingSymlinksInPath().path].flatMap { ["/private\($0)/", "\($0)/"] }
        report(.log(prefixes.reduce(log) { $0.replacingOccurrences(of: $1, with: "") }))
        guard code != ToolRunner.setupError else { return .toolCrashed(module: module, code: code) }
        let diagnostics = DiagnosticsParser.parse(log: log, snapshotDir: root.path)
        report(.diagnostics(diagnostics))
        return .compiler(module: module, errors: diagnostics.filter { $0.severity == .error }.count)
    }

    // MARK: Collegamento e IPA

    func link() throws {
        report(.stage(.link))
        mark("collegamento")
        try? FileManager.default.removeItem(at: executable)
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        let targets = modules.map(\.target)
        let options = modules.map(\.linker), binaries = modules.flatMap(\.binaries) + packages.binaries
        let weak = unique(targets.flatMap(\.weakFrameworks) + options.flatMap(\.weakFrameworks))
        let interop = try cxxInteropLibraries()
        let system = try SystemLibraries(sdk: URL(fileURLWithPath: env.sdk), platform: request.platform).arguments(
            for: targets.flatMap(\.systemLibraries) + options.flatMap(\.libraries) + packages.libraries + (usesCxx || packages.usesCxx || !interop.isEmpty ? ["c++"] : []) + (usesObjectiveC ? ["objc"] : []), symbols: undefinedSymbols(binaries),
            folder: work.appendingPathComponent("system-libraries", isDirectory: true), warn: warn)
        var flags = unique(options.flatMap(\.flags))
        if app.settings.isTrue("DEAD_CODE_STRIPPING"), !flags.contains("-dead_strip") { flags.append("-dead_strip") }
        // Come fa Xcode nelle versioni da distribuire: con una libreria grande i simboli raddoppierebbero l'eseguibile.
        if !request.configuration.lowercased().contains("debug") { flags += ["-S", "-x"] }
        if isExtension, !app.isExtensionKit { flags += ["-e", "_NSExtensionMain", "-framework", "Foundation"] }
        let extra = flags + binaries.reduce(into: [[String]]()) { if !$0.contains($1.linkArguments) { $0.append($1.linkArguments) } }.flatMap { $0 } + system + interop
        let arguments = BuildArgs.link(objects: objects + packages.objectPaths, output: executable.path, extra: extra,
                                       frameworks: unique(targets.flatMap(\.frameworks) + options.flatMap(\.frameworks) + packages.frameworks + (usesObjectiveC ? ["Foundation"] : [])).filter { !weak.contains($0) && Self.isPlain($0) },
                                       weakFrameworks: weak.filter(Self.isPlain), isExtension: isExtension, env: env)
        let result = tools.link(arguments, label: "link")
        guard result.succeeded, FileManager.default.fileExists(atPath: executable.path) else {
            // Questi due framework contengono solo header: che qui manchino non c'entra con l'errore.
            report(.log(result.log.split(separator: "\n").filter { line in !["UIUtilities", "CoreAudioTypes"].contains { line.hasSuffix("auto-linked framework not found for -framework \($0)") } }.joined(separator: "\n")))
            report(.leftovers([BuildLeftover("File collegati di \(app.name)", "Si ricompila l'app; i pacchetti restano.", [executable.deletingLastPathComponent(), work.appendingPathComponent("system-libraries")] + modules.flatMap { products.folders(of: $0.target.moduleName) })].filter(\.exists)))
            let line = result.log.split(whereSeparator: \.isNewline).first { $0.contains("error:") } ?? "vedi il log."
            throw BuildFailure.linker(line.replacingOccurrences(of: "ld64.lld: error: ", with: "").replacingOccurrences(of: "error: ", with: ""))
        }
    }

    private func cxxInteropLibraries() throws -> [String] {
        guard modules.contains(where: { $0.options.flags.contains(SwiftModuleOptions.cxxInterop) }) || packages.steps.contains(where: { !$0.isHost && $0.settings.contains(SwiftModuleOptions.cxxInterop) }) else { return [] }
        guard !env.cxxInterop.isEmpty else { throw OnDeviceError("In questa versione dell'app mancano le librerie con cui Swift usa il codice C++.") }
        return env.cxxInterop
    }

    private static func sources(of target: ProjectTarget, contain pattern: String) -> Bool {
        target.files.swift.contains { (try? String(contentsOf: $0, encoding: .utf8))?.range(of: pattern, options: .regularExpression) != nil }
    }

    /// Ciò che il progetto e i suoi framework si aspettano di trovare nelle librerie di sistema.
    private func undefinedSymbols(_ binaries: [ResolvedBinary]) -> Set<String> {
        var all = MachOFile.Symbols()
        for url in (objects + packages.objectPaths).map({ URL(fileURLWithPath: $0) }) + binaries.map(\.binary) {
            guard let symbols = try? MachOFile(url).symbols() else { continue }
            all.undefined.formUnion(symbols.undefined)
            all.defined.formUnion(symbols.defined)
        }
        return all.undefined.subtracting(all.defined)
    }

    private static func isPlain(_ name: String) -> Bool { !name.isEmpty && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") } }

    struct Bundle {
        let target: ProjectTarget
        let url: URL
        let info: [String: Any]
        /// Librerie dinamiche che usa: stanno nell'app, che le condivide.
        let libraries: [URL]
    }

    /// Compone la cartella dell'app o dell'estensione.
    func bundle() throws -> Bundle {
        let executableName = app.productName, reference = reference, own = assets.files.map(\.path)
        func hasStoryboard(_ name: String) -> Bool {
            if own.contains(where: { $0.split(separator: "/").contains { $0 == "\(name).storyboardc" || $0 == "\(name).nib" } }) { return true }
            guard let root = reference?.root else { return false }
            return FileTree.allFiles(in: root).contains { path, _ in path.split(separator: "/").contains { $0 == "\(name).storyboardc" || $0 == "\(name).nib" } }
        }
        var info = try InfoPlistBuilder(target: app, sourceRoot: modules.last!.sourceRoot, root: request.project.root, overlay: request.project.overlay, scripted: request.project.scripted, executableName: executableName,
                                        minOS: env.minOS, sdkVersion: env.sdkVersion, platform: request.platform, hasStoryboard: hasStoryboard,
                                        resources: URL(fileURLWithPath: env.resourceDir), sdk: URL(fileURLWithPath: env.sdk)).build(assets: assets.info, warn: warn)
        if let reference { info = reference.complete(info) }
        let bundle = work.appendingPathComponent("app/\(app.wrapperName)", isDirectory: true)
        try? FileManager.default.removeItem(at: bundle.deletingLastPathComponent())
        try FileManager.default.createDirectory(at: bundle.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Un catalogo di testi che non si riesce a compilare va segnalato, non ignorato: `assemble` lancia un errore.
        try GuestBundleAssembler.assemble(executable: executable, executableName: executableName, infoPlist: info, assets: resources(executableName: executableName, info: info),
                                          resourceBundles: packages.resourceBundles, into: bundle)
        if isExtension { info = try finish(bundle, info) }
        return Bundle(target: app, url: bundle, info: info, libraries: (modules.flatMap(\.binaries) + packages.binaries).compactMap(\.embed))
    }

    /// Gli ultimi script possono cambiare qualunque file, anche `Info.plist`.
    private func finish(_ bundle: URL, _ info: [String: Any]) throws -> [String: Any] {
        guard try scripts.afterCompile(app, bundle: bundle) else { return info }
        guard let data = try? Data(contentsOf: bundle.appendingPathComponent("Info.plist")), let new = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              FileManager.default.fileExists(atPath: bundle.appendingPathComponent(app.productName).path) else { throw OnDeviceError("Uno script di build ha lasciato \(app.name) senza eseguibile o con un Info.plist non valido.") }
        return new
    }

    func package(_ extensions: [Bundle]) throws -> BuildOutput {
        report(.stage(.package))
        let own = try bundle(), bundle = own.url, fm = FileManager.default
        for library in own.libraries + extensions.flatMap(\.libraries) { try BinaryEmbedder.embed(library, into: bundle) }
        let identifier = own.info["CFBundleIdentifier"] as? String ?? ""
        for item in extensions {
            if let inner = item.info["CFBundleIdentifier"] as? String, !inner.hasPrefix(identifier + ".") {
                warn("L'identificativo dell'estensione \(item.target.name) (\(inner)) deve iniziare con \(identifier): iOS rifiuterebbe l'app.")
            }
            let target = bundle.appendingPathComponent(folder(for: item.target))
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: item.url, to: target)
        }
        let info = try finish(bundle, own.info)
        if let store = request.prepared, let manifest = store.manifest, var reference {
            reference.modules = Set(manifest.modules)
            reference.ownExtensions = Set(extensions.map(\.target.wrapperName))
            reference.allExtensions = Set(request.project.extensions(of: app).map(\.wrapperName))
            var added = try reference.complete(bundle, executable: app.productName, warn: warn)
            for item in extensions {
                guard let part = manifest.part(item.target) else { continue }
                let path = folder(for: item.target)
                added += try ReferenceApp(root: store.app.appendingPathComponent(path), part: part, current: fingerprint(item.target))
                    .complete(bundle.appendingPathComponent(path), executable: item.target.productName, warn: warn).map { "\(path)/\($0)" }
            }
            if !added.isEmpty {
                let groups = added.map { path in path.contains("/") ? String(path.prefix { $0 != "/" }) + "/" : path }.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
                report(.log("Aggiunti \(added.count) file preparati su GitHub: \(groups.prefix(12).joined(separator: ", "))\(groups.count > 12 ? ", …" : "")"))
            }
        }
        try Data("APPL????".utf8).write(to: bundle.appendingPathComponent("PkgInfo"))

        let name = (info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String) ?? app.name
        try fm.createDirectory(at: request.output, withIntermediateDirectories: true)
        let ipa = request.output.appendingPathComponent("\(Self.fileName(app.name)).ipa")
        try Self.writeIPA(bundle, to: ipa)
        return BuildOutput(ipa: ipa, bundleIdentifier: identifier, displayName: name.isEmpty ? app.name : name,
                           version: "\(info["CFBundleShortVersionString"] ?? "1.0") (\(info["CFBundleVersion"] ?? "1"))", app: bundle)
    }

    /// Le risorse dell'app e dei framework interni, che finiscono tutte nella cartella dell'app perché il codice è collegato staticamente.
    private func resources(executableName: String, info: [String: Any]) -> [(path: String, url: URL)] {
        var result: [(path: String, url: URL)] = []
        var taken = Set<String>()
        let project = modules.reversed().flatMap { $0.target.files.resources.map { (path: $0.destination, url: $0.url) } }
        for file in project + assets.files + intentFiles(info) {
            let parts = file.path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard parts.count <= AssetPath.maxDepth, parts.allSatisfy(AssetName.isPlainName), !AssetPath.isReservedTopLevel(parts[0], executableName: executableName) else {
                warn("Risorsa \(file.path) non inclusa: il nome è riservato o non valido.")
                continue
            }
            // Il file system dell'iPhone distingue le maiuscole, ma quello di chi apre l'IPA può non farlo.
            guard taken.insert(file.path.lowercased()).inserted else { warn("Più risorse si chiamano \(file.path): uso la prima."); continue }
            result.append(file)
        }
        return result
    }

    private static func fileName(_ text: String) -> String {
        let name = String(text.map { $0 == "/" || $0 == ":" || $0 == "\\" || $0.unicodeScalars.contains { $0.value < 0x20 } ? "-" : $0 }.prefix(100))
        return name.isEmpty || name.hasPrefix(".") ? "App" + name : name
    }

    private static func writeIPA(_ bundle: URL, to ipa: URL) throws {
        let prefix = "Payload/\(bundle.lastPathComponent)/", executable = bundle.deletingPathExtension().lastPathComponent
        var entries: [ZipWriter.Entry] = [.directory("Payload"), .directory(prefix)]
        var folders = Set<String>()
        for (relative, url) in FileTree.allFiles(in: bundle) {
            var parts = relative.split(separator: "/").dropLast(), missing: [String] = []
            while !parts.isEmpty, folders.insert(parts.joined(separator: "/")).inserted { missing.append(parts.joined(separator: "/")); parts.removeLast() }
            entries += missing.reversed().map { .directory(prefix + $0) }
            entries.append(.file(prefix + relative, url: url, executable: relative == executable || FileManager.default.isExecutableFile(atPath: url.path)))
        }
        do { try ZipWriter.write(entries, to: ipa, limits: ZipLimits(maxFileBytes: 1 << 30, maxTotalBytes: 3 << 30)) } catch ZipWriter.ZipError.tooLarge { throw OnDeviceError("L'app è troppo grande per creare l'IPA sul dispositivo.") }
    }
}

private func unique(_ names: [String]) -> [String] { names.reduce(into: []) { if !$0.contains($1) { $0.append($1) } } }
