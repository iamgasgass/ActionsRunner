import Foundation

/// Lo stato della compilazione di un'app o di una sua estensione. I passi vanno chiamati nell'ordine usato da `ProjectBuilder`.
struct BuildJob {
    private struct Module {
        let target: ProjectTarget
        let sourceRoot: URL
        var options: SwiftModuleOptions
        var catalogs: [AssetCatalog] = []
        var generated: [URL] = []
        var binaries: [ResolvedBinary] = []
        var linker = LinkerOptions()
    }

    private let request: BuildRequest
    private let app: ProjectTarget
    private let work: URL
    private let tools: ToolRunner
    private let folders: BuildFolders
    private let compilerID: String
    private let report: ProjectBuilder.Report

    /// Framework interni in ordine di dipendenza, poi l'app.
    private var modules: [Module] = []
    private var env: BuildEnvironment!
    private var packages = PackageBuildPlan(steps: [])
    private var assets = AssetRenderer.Output()
    private var objects: [String] = []
    /// Le estensioni da compilare e mettere nell'app.
    private(set) var extensions: [ProjectTarget] = []
    /// Come sono adesso i file da cui dipende ciò che è stato preparato su GitHub.
    private var current = PreparationRequest.Part()
    private var isExtension: Bool { app.kind == .appExtension }
    private var executable: URL { work.appendingPathComponent("link/app") }

    init(request: BuildRequest, target: ProjectTarget, work: URL, tools: ToolRunner, folders: BuildFolders, compilerID: String, report: @escaping ProjectBuilder.Report) {
        self.request = request; app = target; self.work = work; self.tools = tools; self.folders = folders
        self.compilerID = compilerID; self.report = report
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
            for gap in project.gaps(for: app.name, binaries: request.binaries, prepared: request.prepared) {
                warn(gap.isOutdated ? "Cambiato dopo la preparazione su GitHub: \(gap.message)." : "Non incluso nell'app: \(gap.message). Preparalo su GitHub per averlo.")
            }
        }
        current = project.fingerprint(app, targets)
        for target in targets {
            try checkSupported(target)
            let sourceRoot = target.settings["SRCROOT"].map { URL(fileURLWithPath: $0) } ?? request.project.root
            let options = SwiftModuleOptions(settings: target.settings, configuration: request.configuration, sourceRoot: sourceRoot,
                                             root: request.project.root, warn: { warn("\(target.name): \($0)") })
            var module = Module(target: target, sourceRoot: sourceRoot, options: options)
            if isExtension, target.name == app.name { module.options.flags.append("-application-extension") }
            if !target.files.dataModels.isEmpty, let prepared = request.prepared, reference?.part.resources == current.resources { module.generated = prepared.derivedSources(for: target) }
            module.binaries = try target.binaries.compactMap { request.project.locate($0, store: request.binaries) }.map { try ResolvedBinary($0, platform: request.platform) }
            module.linker = LinkerOptions(target.settings.words("OTHER_LDFLAGS"))
            if !module.linker.ignored.isEmpty { warn("\(target.name): opzioni del linker ignorate: \(module.linker.ignored.joined(separator: " ")).") }
            modules.append(module)
        }
        let wanted = app.settings["IPHONEOS_DEPLOYMENT_TARGET"] ?? DeploymentTarget.minimum
        env = try layout.environment(platform: request.platform, sdkVersion: request.sdkVersion, minOS: wanted, moduleCaches: folders.moduleCaches, compilerID: compilerID)
        if env.minOS.compare(wanted, options: .numeric) == .orderedDescending, env.minOS != wanted + ".0" {
            warn("Il progetto supporta iOS \(wanted), ma sul dispositivo la versione minima è iOS \(env.minOS).")
        }
        report(.log("\(ToolchainInfo.displayVersion) · SDK iOS \(env.sdkVersion) · \(env.triple) · \(request.configuration)"))
    }

    private func checkSupported(_ target: ProjectTarget) throws {
        let files = target.files, root = request.project.root
        func names(_ urls: [URL]) -> String { urls.prefix(5).map { ProjectPaths.relative($0, to: root) }.joined(separator: ", ") + (urls.count > 5 ? ", …" : "") }
        let native = files.native
        guard native.isEmpty else {
            throw OnDeviceError("\(target.name) contiene codice C o Objective-C (\(names(native))): sul dispositivo si compila solo Swift. Usa il motore GitHub.")
        }
        guard !files.swift.isEmpty else { throw OnDeviceError("\(target.name) non contiene file Swift.") }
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
        let products = modules.flatMap(\.target.products).reduce(into: [ProjectTarget.Product]()) { if !$0.contains($1) { $0.append($1) } }
        guard !products.isEmpty else { return }
        report(.stage(.packages))
        let imports = modules.reduce(into: Set<String>()) { $0.formUnion($1.target.imports) }
        let report = report
        let workspace = PackageWorkspace(project: request.project, store: PackageSourceStore(root: folders.packages), source: source) { progress in
            switch progress {
            case .resolving: report(.log("Risolvo le versioni dei pacchetti…"))
            case .downloading(let id): report(.log("Scarico \(LocalPackages.clean(id))…"))
            case .checking: break
            }
        }
        let inputs = try await workspace.resolve(products, imports: imports)
        for input in inputs { report(.log("\(input.manifest.name) \(LocalPackages.isLocal(input.identity) ? "(locale)" : input.tag.name)")) }
        try Task.checkCancellation()
        do { packages = try PackageBuildPlan.make(imports: imports, packages: inputs, env: env.packageBuild, cacheRoot: folders.packageProducts) }
        catch let error as MessageDescribing { throw OnDeviceError(LocalPackages.clean(error.messageText())) }

        // I pacchetti si compilano ottimizzati anche in Debug: restano in cache e il codice generico è molto più veloce.
        let env = env!, tools = tools, folders = folders, app = app.name
        let runner = PackageBuildRunner(moduleArguments: { try BuildArgs.package($0, env: env, optimize: true) }, compile: { step, arguments in
            BuildMarker.write(project: app, step: step.module, in: folders)
            let result = tools.frontend(arguments, label: step.module)
            return PackageCompileOutput(exitCode: result.exitCode, log: result.log)
        })
        switch runner.run(packages, progress: { report(.log("Compilo \($0.module) (\($0.index)/\($0.total))…")) }) {
        case .built(_, let reused): if !reused.isEmpty { report(.log("Moduli già compilati: \(reused.joined(separator: ", ")).")) }
        case .setupFailed(let message): throw OnDeviceError(message)
        case .failed(let step, let code, let log): throw failure(module: "\(step.package)/\(step.module)", code: code, log: log, root: step.packageRoot)
        }
    }

    // MARK: Risorse

    mutating func convertAssets() throws {
        report(.stage(.resources))
        let iconName = app.settings["ASSETCATALOG_COMPILER_APPICON_NAME"] ?? "AppIcon"
        for index in modules.indices {
            modules[index].catalogs = modules[index].target.files.assetCatalogs.map { AssetCatalog($0, root: request.project.owner(of: $0)) }
        }
        let all = modules.reversed().flatMap(\.catalogs)
        if all.isEmpty { return }
        var icons = modules.last?.catalogs.map(\.icons).reduce(into: [:]) { $0.merge($1) { first, _ in first } } ?? [:]
        let icon = icons.removeValue(forKey: iconName)
        if !app.settings.isTrue("ASSETCATALOG_COMPILER_INCLUDE_ALL_APPICON_ASSETS") {
            let wanted = Set(app.settings.words("ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES"))
            icons = icons.filter { wanted.contains($0.key) }
        }
        assets = try AssetRenderer(directory: work.appendingPathComponent("assets", isDirectory: true)).render(all, icon: icon, alternates: icons)
        for warning in all.flatMap(\.warnings) + assets.warnings { warn(warning) }
        let accent = app.settings["ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME"]
        if all.contains(where: { $0.images.contains(where: \.hasDarkVariant) }), modules.contains(where: { Self.sources(of: $0.target, contain: #"UIImage\(named:"#) }) {
            warn("UIImage(named:) mostra sempre la variante chiara delle immagini: per l'aspetto scuro usa Image(\"nome\") o UIImage.nome.")
        }
        for index in modules.indices {
            let settings = modules[index].target.settings
            // Un `accentColor` definito dal progetto ha la precedenza.
            let ownAccent = Self.sources(of: modules[index].target, contain: #"(var|let)\s+accentColor\b"#)
            guard let source = AssetSymbols.source(own: modules[index].catalogs, all: all,
                                                   symbolExtensions: settings.isTrue("ASSETCATALOG_COMPILER_GENERATE_SWIFT_ASSET_SYMBOL_EXTENSIONS"),
                                                   accent: ownAccent ? nil : accent, isApp: !isExtension && index == modules.count - 1) else { continue }
            let folder = work.appendingPathComponent("generated/\(modules[index].target.moduleName)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent(AssetSymbols.fileName)
            try source.write(to: file, atomically: true, encoding: .utf8)
            modules[index].generated.append(file)
        }
    }

    // MARK: Compilazione

    mutating func compile() throws {
        report(.stage(.compile))
        var importPaths = packages.appImportPaths, salts = packages.digestSalt + modules.flatMap(\.binaries).map(\.stamp)
        // Un modulo interno può esporre i tipi di un framework binario: serve anche a chi lo importa.
        var binaryFlags: [String] = []
        for (index, module) in modules.enumerated() {
            try Task.checkCancellation()
            let name = module.target.moduleName, isLibrary = index < modules.count - 1
            guard !modules[..<index].contains(where: { $0.target.moduleName == name }) else { throw OnDeviceError("Due target producono lo stesso modulo \(name).") }
            let folder = work.appendingPathComponent("modules/\(name)", isDirectory: true)
            let object = folder.appendingPathComponent("\(name).o"), swiftmodule = folder.appendingPathComponent("\(name).swiftmodule"), note = folder.appendingPathComponent("key")
            let sources = module.target.files.swift + module.generated
            binaryFlags += module.binaries.flatMap(\.importFlags)
            let arguments = try BuildArgs.project(sources: sources, moduleName: name, options: module.options, isLibrary: isLibrary, env: env, importPaths: importPaths,
                                                  clangFlags: binaryFlags + packages.appClangFlags, objectOut: object.path, moduleOut: isLibrary ? swiftmodule.path : nil)
            let headers = try bridgingHeaders(module)
            let key = SourceDigest.compute(files: try (sources + headers).map { ($0.path, try Data(contentsOf: $0)) }, salt: arguments + salts + [env.compilerID])
            salts.append(key)
            objects.append(object.path)
            if isLibrary { importPaths.append(folder.path) }
            if (try? String(contentsOf: note, encoding: .utf8)) == key, FileManager.default.fileExists(atPath: object.path) {
                report(.log("\(name): nessuna modifica."))
                continue
            }
            try? FileManager.default.removeItem(at: folder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            report(.log("Compilo \(name) (\(sources.count) file)…"))
            mark(name)
            let result = tools.frontend(arguments, label: name)
            guard result.succeeded, FileManager.default.fileExists(atPath: object.path) else {
                throw failure(module: name, code: result.exitCode, log: result.log, root: request.project.root)
            }
            let diagnostics = DiagnosticsParser.parse(log: result.log, snapshotDir: request.project.root.path)
            if !diagnostics.isEmpty { report(.diagnostics(diagnostics)) }
            try key.write(to: note, atomically: true, encoding: .utf8)
        }
    }

    /// Il bridging header e gli header del progetto che potrebbe includere, per accorgersi quando cambiano.
    private func bridgingHeaders(_ module: Module) throws -> [URL] {
        guard module.options.bridgingHeader != nil else { return [] }
        return FileTree.items(in: request.project.root, root: request.project.root) { !ProjectLoader.isSkipped($0) }
            .map(\.1).filter { ["h", "pch"].contains($0.pathExtension) }
    }

    private func failure(module: String, code: Int32, log: String, root: URL) -> BuildFailure {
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
        func unique(_ names: [String]) -> [String] { names.reduce(into: []) { if !$0.contains($1) { $0.append($1) } } }
        let options = modules.map(\.linker), binaries = modules.flatMap(\.binaries)
        let weak = unique(targets.flatMap(\.weakFrameworks) + options.flatMap(\.weakFrameworks))
        let system = try SystemLibraries(sdk: URL(fileURLWithPath: env.sdk), platform: request.platform).arguments(
            for: targets.flatMap(\.systemLibraries) + options.flatMap(\.libraries), symbols: undefinedSymbols(binaries),
            folder: work.appendingPathComponent("system-libraries", isDirectory: true), warn: warn)
        var flags = unique(options.flatMap(\.flags))
        if app.settings.isTrue("DEAD_CODE_STRIPPING"), !flags.contains("-dead_strip") { flags.append("-dead_strip") }
        // Come fa Xcode nelle versioni da distribuire: con una libreria grande i simboli raddoppierebbero l'eseguibile.
        if !request.configuration.lowercased().contains("debug") { flags += ["-S", "-x"] }
        if isExtension, !app.isExtensionKit { flags += ["-e", "_NSExtensionMain", "-framework", "Foundation"] }
        let extra = flags + binaries.reduce(into: [[String]]()) { if !$0.contains($1.linkArguments) { $0.append($1.linkArguments) } }.flatMap { $0 } + system
        let arguments = BuildArgs.link(objects: objects + packages.objectPaths, output: executable.path, extra: extra,
                                       frameworks: unique(targets.flatMap(\.frameworks) + options.flatMap(\.frameworks)).filter { !weak.contains($0) && Self.isPlain($0) },
                                       weakFrameworks: weak.filter(Self.isPlain), isExtension: isExtension, env: env)
        let result = tools.link(arguments, label: "link")
        guard result.succeeded, FileManager.default.fileExists(atPath: executable.path) else {
            report(.log(result.log))
            let line = result.log.split(whereSeparator: \.isNewline).first { $0.contains("error:") } ?? "vedi il log."
            throw BuildFailure.linker(line.replacingOccurrences(of: "ld64.lld: error: ", with: "").replacingOccurrences(of: "error: ", with: ""))
        }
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
        let executableName = app.productName, reference = reference
        func hasStoryboard(_ name: String) -> Bool {
            guard let root = reference?.root else { return false }
            return FileTree.allFiles(in: root).contains { path, _ in path.split(separator: "/").contains { $0 == "\(name).storyboardc" || $0 == "\(name).nib" } }
        }
        var info = try InfoPlistBuilder(target: app, sourceRoot: modules.last!.sourceRoot, root: request.project.root, overlay: request.project.overlay, executableName: executableName,
                                        minOS: env.minOS, sdkVersion: env.sdkVersion, platform: request.platform, hasStoryboard: hasStoryboard).build(icon: assets.iconInfo, warn: warn)
        if let reference { info = reference.complete(info) }
        let bundle = work.appendingPathComponent("app/\(app.wrapperName)", isDirectory: true)
        try? FileManager.default.removeItem(at: bundle.deletingLastPathComponent())
        try FileManager.default.createDirectory(at: bundle.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Un catalogo di testi che non si riesce a compilare va segnalato, non ignorato: `assemble` lancia un errore.
        try GuestBundleAssembler.assemble(executable: executable, executableName: executableName, infoPlist: info, assets: resources(executableName: executableName),
                                          resourceBundles: packages.resourceBundles, into: bundle)
        return Bundle(target: app, url: bundle, info: info, libraries: modules.flatMap(\.binaries).compactMap(\.embed))
    }

    func package(_ extensions: [Bundle]) throws -> BuildOutput {
        report(.stage(.package))
        let own = try bundle(), bundle = own.url, info = own.info, fm = FileManager.default
        for library in own.libraries + extensions.flatMap(\.libraries) { try BinaryEmbedder.embed(library, into: bundle) }
        let identifier = info["CFBundleIdentifier"] as? String ?? ""
        for item in extensions {
            if let inner = item.info["CFBundleIdentifier"] as? String, !inner.hasPrefix(identifier + ".") {
                warn("L'identificativo dell'estensione \(item.target.name) (\(inner)) deve iniziare con \(identifier): iOS rifiuterebbe l'app.")
            }
            let target = bundle.appendingPathComponent(folder(for: item.target))
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: item.url, to: target)
        }
        if let store = request.prepared, let manifest = store.manifest, var reference {
            reference.modules = Set(manifest.modules)
            reference.ownExtensions = Set(extensions.map(\.target.wrapperName))
            reference.allExtensions = Set(request.project.extensions(of: app).map(\.wrapperName))
            var added = try reference.complete(bundle, executable: app.productName, warn: warn)
            for item in extensions {
                guard let part = manifest.part(item.target) else { continue }
                let modules = try request.project.libraries(for: item.target) + [item.target], path = folder(for: item.target)
                added += try ReferenceApp(root: store.app.appendingPathComponent(path), part: part, current: request.project.fingerprint(item.target, modules))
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
    private func resources(executableName: String) -> [(path: String, url: URL)] {
        var result: [(path: String, url: URL)] = []
        var taken = Set<String>()
        let project = modules.reversed().flatMap { $0.target.files.resources.map { (path: $0.destination, url: $0.url) } }
        for file in project + assets.files {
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
