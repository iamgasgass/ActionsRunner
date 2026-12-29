import Foundation

/// Una fase di build che esegue uno script.
struct BuildScript: Equatable, Sendable {
    let name: String
    var shell = "/bin/sh"
    /// nil se il file che lo contiene non si legge.
    var text: String?
    var inputs: [String] = []
    var outputs: [String] = []
    var inputLists: [String] = []
    var outputLists: [String] = []
    /// Viene dopo la compilazione, quando l'app esiste già.
    var isAfterCompile = false
    var onlyInstalling = false

    /// Identifica lo script per ricordare se qui si riesce a eseguirlo.
    var id: String { SourceDigest.compute(files: [], salt: [name, shell, text ?? ""]) }

    var isZsh: Bool { ["/bin/zsh", "/usr/bin/env zsh", "zsh"].contains(shell) }

    /// Il programma, se la shell e la sintassi sono tra quelle che si sanno eseguire.
    func parse() throws -> ShellNode {
        if let program = shell.split(separator: " ").last.map(String.init), PythonTool.isPython(program) {
            guard PythonRuntime.isAvailable, let text else { throw ShellUnsupported(detail: shell) }
            return try ShellParser.parse("python3 - <<'FINE_DEL_PROGRAMMA'\n\(text)\nFINE_DEL_PROGRAMMA\n")
        }
        guard ["/bin/sh", "/bin/bash", "/usr/bin/env bash", "/usr/bin/env sh", "sh", "bash"].contains(shell) || isZsh else { throw ShellUnsupported(detail: shell) }
        guard let text else { throw ShellUnsupported(detail: "un file che non trovo") }
        return try ShellParser.parse(text)
    }
}

/// Esegue gli script di un progetto durante una compilazione.
final class ScriptRunner {
    /// Da aumentare quando l'interprete impara altro: ciò che prima non riusciva va riprovato.
    static let version = 4

    private let request: BuildRequest
    private let report: ProjectBuilder.Report
    private let folder: URL
    private let files: ShellFiles
    /// Ciò che qui non si è riuscito a fare.
    private var failed = Set<String>()
    /// File che nessuno script ha creato, come percorsi relativi.
    var missing: [String] = []
    private let fm = FileManager.default

    init(request: BuildRequest, work: URL, report: @escaping ProjectBuilder.Report) throws {
        self.request = request; self.report = report
        folder = work.appendingPathComponent("scripts", isDirectory: true)
        try? fm.removeItem(at: folder)
        files = ShellFiles(root: request.project.root, shadow: folder.appendingPathComponent("files", isDirectory: true), overlay: request.project.overlay, writable: [], temporary: folder.appendingPathComponent("tmp", isDirectory: true))
        files.pythonSteps = request.project.workflow?.pythonPackages(in: request.project.root) ?? []
        for name in ["files", "tmp"] { try fm.createDirectory(at: folder.appendingPathComponent(name, isDirectory: true), withIntermediateDirectories: true) }
    }

    private func products(_ target: ProjectTarget) -> URL { folder.appendingPathComponent("Build/Products/\(target.name)/\(request.configuration)-\(request.platform.sdkName)", isDirectory: true) }
    private func derived(_ target: ProjectTarget) -> URL { folder.appendingPathComponent("Build/Intermediates/\(target.name)", isDirectory: true) }

    // MARK: Fasi

    /// Gli script che preparano i sorgenti. Restituisce il progetto con i file creati o cambiati.
    func beforeCompile(_ targets: [ProjectTarget]) throws -> AppProject {
        for target in targets {
            let scripts = target.scripts.filter { !$0.isAfterCompile }
            guard !scripts.isEmpty else { continue }
            let products = products(target), derived = derived(target)
            for folder in [derived, products, products.appendingPathComponent(target.wrapperName)] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
            files.writable = [derived, products]
            for script in scripts { try run(script, target: target, products: products, executable: nil) }
        }
        return try project()
    }

    /// Gli script che lavorano sull'app già composta in `bundle`. Vero se ne è stato eseguito qualcuno.
    func afterCompile(_ target: ProjectTarget, bundle: URL) throws -> Bool {
        // Ciò che gli script precedenti hanno già messo nell'app.
        let early = products(target).appendingPathComponent(target.wrapperName)
        var changed = false
        for (path, url) in FileTree.allFiles(in: early) where path != "Info.plist" && !fm.fileExists(atPath: bundle.appendingPathComponent(path).path) {
            try fm.createDirectory(at: bundle.appendingPathComponent(path).deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: url, to: bundle.appendingPathComponent(path))
            changed = true
        }
        let scripts = target.scripts.filter(\.isAfterCompile)
        guard !scripts.isEmpty else { return changed }
        let derived = derived(target), products = bundle.deletingLastPathComponent()
        try fm.createDirectory(at: derived, withIntermediateDirectories: true)
        files.writable = [derived, products]
        for script in scripts { if try run(script, target: target, products: products, executable: bundle.appendingPathComponent(target.productName)) { changed = true } }
        return changed
    }

    /// Un framework qui non ha una cartella sua: i suoi script finali non troverebbero ciò che cercano.
    func skipFinalScripts(of libraries: [ProjectTarget]) {
        for library in libraries { for script in library.scripts where script.isAfterCompile && isWanted(script) { miss(script, "lavora sul framework \(library.name) già compilato") } }
    }

    /// Ricorda com'è andata, così l'app sa che cosa proporre di preparare su GitHub.
    func remember() { request.prepared?.markScripts(failed.union(missing.map { Self.key(missing: $0) })) }
    static func key(missing path: String) -> String { "file:\(path)" }

    // MARK: Esecuzione

    /// "Solo per le installazioni": Xcode li esegue quando crea un archivio.
    private func isWanted(_ script: BuildScript) -> Bool { !script.onlyInstalling || request.project.workflow?.isArchiving ?? false }

    private func miss(_ script: BuildScript, _ reason: String) {
        guard failed.insert(script.id).inserted else { return }
        // Con l'app preparata su GitHub il suo risultato c'è già.
        let manifest = request.prepared?.manifest
        let isCovered = manifest?.hasApp == true && manifest?.target == request.target && ([manifest!.app] + manifest!.extensions.values).contains { $0.scripts.contains(script.name) }
        let text = "Script di build \"\(script.name)\" non eseguito: \(reason)."
        report(isCovered ? .log(text + " Uso ciò che è stato preparato su GitHub.") : .warning(text + " Se cambia l'app, preparala su GitHub."))
    }

    @discardableResult private func run(_ script: BuildScript, target: ProjectTarget, products: URL, executable: URL?) throws -> Bool {
        try Task.checkCancellation()
        guard isWanted(script) else { report(.log("Script \"\(script.name)\" saltato: serve solo per gli archivi.")); return false }
        guard !(script.text ?? "?").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        report(.log("Eseguo lo script \"\(script.name)\" di \(target.name)…"))
        let undo = try files.snapshot(in: folder.appendingPathComponent("prima", isDirectory: true))
        defer { try? fm.removeItem(at: folder.appendingPathComponent("prima")) }
        let output = ShellOutput(), log: () -> Void = { [report] in
            let text = String(decoding: output.data.suffix(64 << 10), as: UTF8.self).trimmingCharacters(in: .newlines)
            if !text.isEmpty { report(.log(text)) }
        }
        do {
            files.undefined = []
            files.skipped = []
            let environment = try environment(script, target: target, products: products), program = try script.parse()
            let shell = ShellInterpreter(files: files, folder: URL(fileURLWithPath: environment["SRCROOT"] ?? request.project.root.path), environment: environment)
            shell.isZsh = script.isZsh
            let code = try shell.run(program, streams: ShellStreams(input: ShellInput(), output: output, error: output))
            log()
            guard code == 0 else { try undo(); miss(script, "è finito con l'errore \(code), vedi il log"); return false }
            if !files.skipped.isEmpty { report(.log("Saltati perché non cambiano l'app: \(files.skipped.sorted().joined(separator: ", ")).")) }
            let undefined = files.undefined.filter { $0.first?.isUppercase ?? false }
            if !undefined.isEmpty { report(.log("Variabili che qui non hanno un valore: \(undefined.sorted().joined(separator: ", ")).")) }
            return true
        } catch let error as ShellUnsupported {
            log()
            try undo()
            miss(script, "qui non so eseguire \(error.detail)")
            return false
        } catch { try? undo(); throw error }
    }

    /// Le variabili che Xcode dà agli script.
    private func environment(_ script: BuildScript, target: ProjectTarget, products: URL) throws -> [String: String] {
        let settings = target.settings, project = request.project, derived = derived(target), wrapper = target.wrapperName, sdk = request.platform.sdkName
        var values = project.workflow?.variables ?? [:]
        for key in settings.keys { values[key] = settings[key] }
        let own = [
            "ACTION": "build", "CONFIGURATION": request.configuration, "PLATFORM_NAME": sdk, "EFFECTIVE_PLATFORM_NAME": "-\(sdk)", "SDK_NAME": sdk, "ARCHS": "arm64", "CURRENT_ARCH": "arm64", "NATIVE_ARCH": "arm64", "PLATFORM_FAMILY_NAME": "iOS",
            "SUPPORTED_PLATFORMS": "iphoneos iphonesimulator", "TARGET_NAME": target.name, "TARGETNAME": target.name, "WRAPPER_NAME": wrapper, "FULL_PRODUCT_NAME": wrapper, "WRAPPER_EXTENSION": (wrapper as NSString).pathExtension,
            "EXECUTABLE_NAME": target.productName, "EXECUTABLE_PATH": "\(wrapper)/\(target.productName)", "EXECUTABLE_FOLDER_PATH": wrapper, "CONTENTS_FOLDER_PATH": wrapper, "UNLOCALIZED_RESOURCES_FOLDER_PATH": wrapper, "INFOPLIST_PATH": "\(wrapper)/Info.plist",
            "FRAMEWORKS_FOLDER_PATH": "\(wrapper)/Frameworks", "PLUGINS_FOLDER_PATH": "\(wrapper)/PlugIns", "PRODUCT_MODULE_NAME": target.moduleName, "PRODUCT_BUNDLE_IDENTIFIER": target.bundleIdentifier ?? "",
            "TARGET_BUILD_DIR": products.path, "BUILT_PRODUCTS_DIR": products.path, "CONFIGURATION_BUILD_DIR": products.path, "CODESIGNING_FOLDER_PATH": products.appendingPathComponent(wrapper).path, "DWARF_DSYM_FOLDER_PATH": products.path,
            "DWARF_DSYM_FILE_NAME": "\(wrapper).dSYM", "BUILD_DIR": folder.appendingPathComponent("Build/Products").path, "BUILD_ROOT": folder.appendingPathComponent("Build/Products").path, "SYMROOT": folder.appendingPathComponent("Build/Products").path,
            "OBJROOT": folder.appendingPathComponent("Build/Intermediates").path, "PROJECT_TEMP_DIR": derived.path, "TARGET_TEMP_DIR": derived.path, "TEMP_DIR": derived.path, "DERIVED_FILE_DIR": derived.path, "DERIVED_SOURCES_DIR": derived.path,
            "HOME": "/Users/runner", "USER": "runner", "PATH": "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin", "SHELL": "/bin/bash", "TMPDIR": "/tmp/", "LANG": "en_US.US-ASCII", "CODE_SIGNING_ALLOWED": settings["CODE_SIGNING_ALLOWED"] ?? "NO",
            "CODE_SIGNING_REQUIRED": settings["CODE_SIGNING_REQUIRED"] ?? "NO", "EXPANDED_CODE_SIGN_IDENTITY": "-", "ENABLE_USER_SCRIPT_SANDBOXING": "NO",
        ]
        values.merge(own) { $1 }
        if case .xcodeProject(let path) = project.source { values["PROJECT_FILE_PATH"] = project.root.appendingPathComponent(path).path }
        for (kind, paths) in [("INPUT", script.inputs), ("OUTPUT", script.outputs)] {
            values["SCRIPT_\(kind)_FILE_COUNT"] = "\(paths.count)"
            for (index, path) in paths.enumerated() { values["SCRIPT_\(kind)_FILE_\(index)"] = absolute(settings.expand(path), settings) }
        }
        for (kind, paths) in [("INPUT", script.inputLists), ("OUTPUT", script.outputLists)] {
            values["SCRIPT_\(kind)_FILE_LIST_COUNT"] = "\(paths.count)"
            for (index, path) in paths.enumerated() {
                // Lo script riceve l'elenco con le variabili già sostituite.
                let list = derived.appendingPathComponent("\(kind)-\(script.id.prefix(8))-\(index).xcfilelist")
                let text = files.read(URL(fileURLWithPath: absolute(settings.expand(path), settings))).map { String(decoding: $0, as: UTF8.self) } ?? ""
                try text.split(separator: "\n").map { settings.expand(String($0)) }.joined(separator: "\n").write(to: list, atomically: true, encoding: .utf8)
                values["SCRIPT_\(kind)_FILE_LIST_\(index)"] = list.path
            }
        }
        return values
    }

    private func absolute(_ path: String, _ settings: BuildSettings) -> String { path.hasPrefix("/") ? path : (settings["SRCROOT"] ?? request.project.root.path) + "/" + path }

    // MARK: Progetto

    /// Il progetto con i file degli script al posto di quelli originali.
    private func project() throws -> AppProject {
        var project = request.project
        let changed = FileTree.allFiles(in: files.shadow)
        guard !changed.isEmpty || !files.removed.isEmpty else { return project }
        project.scripted = files.shadow
        if !changed.isEmpty { report(.log("File creati o cambiati dagli script: \(changed.prefix(8).map(\.0).joined(separator: ", "))\(changed.count > 8 ? " e altri \(changed.count - 8)" : "").")) }
        func current(_ url: URL) throws -> URL? {
            guard let found = files.locate(url) else { return nil }
            // Un catalogo cambiato in parte serve tutto intero.
            if ProjectPaths.isDirectory(found), ProjectPaths.isInside(found, root: files.shadow) { try complete(url, found) }
            return found
        }
        for index in project.targets.indices {
            var target = project.targets[index]
            for list in [\TargetFiles.swift, \.assetCatalogs, \.native, \.headers, \.publicHeaders, \.uncompilable, \.interfaces, \.dataModels] { target.files[keyPath: list] = try target.files[keyPath: list].compactMap(current) }
            target.files.flags = try target.files.flags.reduce(into: [:]) { if let url = try current($1.key) { $0[url.standardizedFileURL] = $1.value } }
            let before = target.files.resources
            target.files.resources = try before.compactMap { item in try current(item.url).map { .init(destination: item.destination, url: $0) } }
            // File nuovi accanto a quelli di una cartella copiata intera.
            for (path, url) in changed {
                let original = request.project.root.appendingPathComponent(path), folder = ProjectPaths.canonical(original.deletingLastPathComponent())
                guard !fm.fileExists(atPath: original.path), let near = before.first(where: { $0.destination.contains("/") && !$0.destination.hasSuffix(".lproj/\($0.url.lastPathComponent)") && ProjectPaths.canonical($0.url.deletingLastPathComponent()) == folder }) else { continue }
                target.files.resources.append(.init(destination: (near.destination as NSString).deletingLastPathComponent + "/" + original.lastPathComponent, url: url))
            }
            for url in target.missing + target.awaited { if let found = files.locate(url) { target.files.add(found, root: files.shadow) } }
            target.missing.removeAll { files.exists($0) }
            project.targets[index] = target
        }
        return project
    }

    private func complete(_ url: URL, _ found: URL) throws {
        for name in files.list(url) {
            let inner = url.appendingPathComponent(name), copy = found.appendingPathComponent(name)
            if ProjectPaths.isDirectory(copy) { try complete(inner, copy) } else if !fm.fileExists(atPath: copy.path) { _ = try files.copy(inner, to: inner) }
        }
    }
}
