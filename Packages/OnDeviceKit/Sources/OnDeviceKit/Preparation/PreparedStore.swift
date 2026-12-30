import Foundation

/// Il risultato della preparazione fatta su GitHub, tenuto fuori dai file del progetto e riusato a ogni compilazione.
public struct PreparedStore: Sendable {
    public let folder: URL
    public init(folder: URL) { self.folder = folder.standardizedFileURL }

    private static let manifestName = "manifest.json"
    /// File da aggiungere a quelli del progetto, con gli stessi percorsi.
    var files: URL { folder.appendingPathComponent("files", isDirectory: true) }
    var app: URL { folder.appendingPathComponent("app", isDirectory: true) }

    public var manifest: PreparationRequest? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(Self.manifestName)),
              let value = try? JSONDecoder().decode(PreparationRequest.self, from: data), value.version == PreparationRequest.currentVersion else { return nil }
        return value
    }

    public var date: Date? {
        manifest == nil ? nil : (try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(Self.manifestName).path))?[.modificationDate] as? Date
    }

    /// Falso se su GitHub Xcode non ha prodotto l'app: ci sono solo i file preparati.
    public var hasApp: Bool { manifest?.hasApp == true }

    public func remove() throws { if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) } }

    public static func isPreparation(_ directory: URL) -> Bool { FileManager.default.fileExists(atPath: directory.appendingPathComponent(manifestName).path) }

    /// Sostituisce ciò che c'era con il contenuto di `directory`, che viene spostato.
    public func install(from directory: URL) throws {
        let candidate = PreparedStore(folder: directory), fm = FileManager.default
        guard let manifest = candidate.manifest else { throw OnDeviceError("Il file non contiene una preparazione di ActionsRunner valida.") }
        for path in manifest.files {
            let url = candidate.files.appendingPathComponent(path)
            guard ProjectPaths.isInside(url, root: candidate.files), fm.fileExists(atPath: url.path) else { throw OnDeviceError("La preparazione è incompleta: manca \(path).") }
            if TargetFiles.binary.contains(url.pathExtension.lowercased()) { _ = try ResolvedBinary(url, platform: manifest.platform == BuildPlatform.device.sdkName ? .device : .simulator) }
        }
        try fm.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try remove()
        try fm.moveItem(at: directory, to: folder)
        // La data dice quando è stata importata.
        try fm.setAttributes([.modificationDate: Date()], ofItemAtPath: folder.appendingPathComponent(Self.manifestName).path)
    }

    /// Accanto alla cartella, perché resti anche se la preparazione viene sostituita.
    private var intentsNote: URL { folder.deletingLastPathComponent().appendingPathComponent(folder.lastPathComponent + "-intents") }

    /// Ricorda che le azioni con questa impronta non si possono descrivere sul dispositivo, e perché.
    func markIntents(_ digest: String, reason: String) {
        try? FileManager.default.createDirectory(at: intentsNote.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? "\(Self.note(digest))\n\(reason)".write(to: intentsNote, atomically: true, encoding: .utf8)
    }

    /// Le azioni si sono descritte: l'avviso di una compilazione precedente non vale più.
    func clearIntents(_ digest: String) { if intentsProblem(digest) != nil { try? FileManager.default.removeItem(at: intentsNote) } }

    /// Perché le azioni con questa impronta non si sono potute descrivere, se è successo.
    func intentsProblem(_ digest: String) -> String? {
        guard !digest.isEmpty, let text = try? String(contentsOf: intentsNote, encoding: .utf8) else { return nil }
        let lines = text.split(separator: "\n", maxSplits: 1).map(String.init)
        return lines.first == Self.note(digest) ? (lines.count > 1 ? lines[1] : "AppIntents") : nil
    }
    /// Una versione nuova dell'app potrebbe saperne descrivere di più.
    private static func note(_ digest: String) -> String { "\(AppIntentsMetadata.version) \(digest)" }

    private var scriptsNote: URL { folder.deletingLastPathComponent().appendingPathComponent(folder.lastPathComponent + "-scripts") }

    /// Ricorda che cosa gli script non hanno potuto fare nell'ultima compilazione sul dispositivo.
    func markScripts(_ failed: Set<String>) {
        guard !failed.isEmpty else { try? FileManager.default.removeItem(at: scriptsNote); return }
        try? FileManager.default.createDirectory(at: scriptsNote.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? (["\(ScriptRunner.version)"] + failed.sorted()).joined(separator: "\n").write(to: scriptsNote, atomically: true, encoding: .utf8)
    }

    var failedScripts: Set<String> {
        let lines = (try? String(contentsOf: scriptsNote, encoding: .utf8))?.components(separatedBy: "\n") ?? []
        return lines.first == "\(ScriptRunner.version)" ? Set(lines.dropFirst()) : []
    }

    /// I sorgenti che Xcode ha generato dai modelli Core Data di un target.
    func derivedSources(for target: ProjectTarget) -> [URL] {
        let root = folder.appendingPathComponent("derived/\(target.name)", isDirectory: true)
        return FileTree.files(in: root, root: folder).map(\.1).filter { $0.pathExtension == "swift" }
    }
}

/// Completa un'app compilata sul dispositivo con ciò che solo Xcode ha potuto creare.
struct ReferenceApp {
    let root: URL
    let part: PreparationRequest.Part
    /// Lo stato di adesso del progetto, da confrontare con quello della preparazione.
    let current: PreparationRequest.Part
    /// Framework che qui sono già collegati nell'eseguibile.
    var modules: Set<String> = []
    /// Estensioni compilate qui (`Widget.appex`): si completano da sole.
    var ownExtensions: Set<String> = []
    /// Estensioni che il progetto ha adesso: quelle tolte non vanno riprese.
    var allExtensions: Set<String> = []

    private static let ignored: Set<String> = ["Info.plist", "PkgInfo", "_CodeSignature", "embedded.mobileprovision", "SC_Info"]
    private static let compiled: Set<String> = ["storyboardc", "nib", "mom", "momd", "omo", "cdm", "metallib", "mlmodelc", "intentdefinition", "reality"]

    /// Restituisce i percorsi aggiunti.
    func complete(_ bundle: URL, executable: String, warn: (String) -> Void) throws -> [String] {
        let fm = FileManager.default
        let sameAssets = part.assets == current.assets, sameIntents = part.intents == current.intents
        // Il confronto ignora le maiuscole, come il file system del Mac.
        let present = Set(FileTree.allFiles(in: bundle).map { $0.0.lowercased() }), outputs = Set(part.outputs)
        // Un modello Core Data creato qui vale per intero: un suo file di allora lo contraddirebbe.
        let models = Set(present.compactMap { path in path.split(separator: "/").first.map(String.init) }.filter { $0.hasSuffix(".momd") })
        // Lo stesso vale per uno storyboard: è una cartella intera.
        func storyboard(_ path: String) -> Substring? { path.lowercased().range(of: ".storyboardc/").map { path.lowercased()[..<$0.lowerBound] } }
        let storyboards = Set(present.compactMap(storyboard))
        var added: [String] = [], skippedIntents = false, usedOldResources = false
        for (path, url) in FileTree.allFiles(in: root) {
            let parts = path.split(separator: "/").map(String.init), name = parts[parts.count - 1]
            guard !Self.ignored.contains(parts[0]), path != executable, !present.contains(path.lowercased()), !outputs.contains(path), !models.contains(parts[0].lowercased()), !(storyboard(path).map(storyboards.contains) ?? false) else { continue }
            if parts.count > 1 {
                switch parts[0] {
                case "PlugIns", "Extensions": if ownExtensions.contains(parts[1]) || (parts[1].hasSuffix(".appex") && !allExtensions.contains(parts[1])) { continue }
                case "Frameworks": if modules.contains((parts[1] as NSString).deletingPathExtension) { continue }
                case AppIntentsMetadata.folder:
                    // Le frasi per Siri accompagnano le azioni solo se sono le stesse.
                    if !sameIntents, present.contains("\(AppIntentsMetadata.folder)/extract.actionsdata".lowercased()) { continue }
                    if !sameIntents { skippedIntents = true; continue }
                default: break
                }
            }
            // Immagini e colori cambiati dopo la preparazione: valgono quelli creati qui.
            if parts.count == 1, name == "Assets.car" || (name.hasPrefix("AppIcon") && name.hasSuffix(".png")), !sameAssets { continue }
            if part.resources != current.resources, parts.contains(where: { Self.compiled.contains(($0 as NSString).pathExtension) }) { usedOldResources = true }
            let target = bundle.appendingPathComponent(path)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let binary = try? MachOFile(url), binary.hasArm64 {
                // Lo zip di GitHub non conserva i permessi, e chi firma l'app non accetta i file universali.
                try binary.arm64Data().write(to: target)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
            } else { try fm.copyItem(at: url, to: target) }
            added.append(path)
        }
        if skippedIntents { warn("Le azioni per Comandi Rapidi e Siri sono cambiate dopo la preparazione e non sono incluse: preparale di nuovo su GitHub.") }
        if usedOldResources { warn("Storyboard, modelli o shader sono cambiati dopo la preparazione: l'app contiene la versione di allora. Preparali di nuovo su GitHub.") }
        return added
    }

    /// Le chiavi che Xcode, o uno script, ha aggiunto a `Info.plist` e che qui non ci sono.
    func complete(_ info: [String: Any]) -> [String: Any] {
        guard let data = try? Data(contentsOf: root.appendingPathComponent("Info.plist")),
              let reference = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return info }
        var result = info
        for (key, value) in reference where result[key] == nil && !part.infoKeys.contains(key) && !key.hasPrefix("LC") && !key.hasPrefix("ALT") && key != "CFBundleIcons" && key != "CFBundleIcons~ipad" {
            result[key] = value
        }
        guard part.assets == current.assets else { return result }
        // Con `Assets.car` iOS sceglie da sé l'aspetto dell'icona, se ne conosce il nome.
        for key in ["CFBundleIcons", "CFBundleIcons~ipad"] {
            guard let icons = reference[key] as? [String: Any] else { continue }
            var own = result[key] as? [String: Any] ?? [:]
            for (group, value) in icons {
                guard let theirs = value as? [String: Any] else { continue }
                if group == "CFBundleAlternateIcons" {
                    let mine = own[group] as? [String: Any] ?? [:]
                    own[group] = theirs.merging(mine) { reference, mine in ((reference as? [String: Any]) ?? [:]).merging((mine as? [String: Any]) ?? [:]) { _, mine in mine } }
                } else { own[group] = theirs.merging(own[group] as? [String: Any] ?? [:]) { _, mine in mine } }
            }
            result[key] = own
        }
        return result
    }
}
