import Foundation

/// Lo script del progetto che crea un framework binario.
///
/// Se nasce da codice Rust lo crea il motore (`RecipeRunner`). Per gli altri linguaggi lo si crea una volta su GitHub e poi si riusa.
public struct BinaryRecipe: Equatable, Sendable {
    /// Percorso dello script rispetto alla radice del progetto.
    public let script: String
    public let usesRust: Bool
    /// Variabili con cui lo script produce solo ciò che serve all'iPhone.
    let environment: [String: String]
    /// Il bersaglio da chiedere a `make`, quando a creare la libreria è il Makefile indicato in `script`.
    var goal: String?

    public static let branch = "actionsrunner-frameworks"
    public static let artifact = "actionsrunner-frameworks"
    public static let workflowPath = ".github/workflows/actionsrunner-frameworks.yml"

    /// Il Makefile con una regola apposta per questa libreria, oppure lo script che la crea.
    static func find(for binary: BinaryReference, in root: URL) -> BinaryRecipe? {
        make(for: [binary.url] + binary.alternatives, in: root) ?? find(for: binary.name, in: root)
    }

    private static func make(for places: [URL], in root: URL) -> BinaryRecipe? {
        let top = ProjectPaths.canonical(root)
        for place in places where place.pathExtension == "a" && ProjectPaths.canonical(place).hasPrefix(top + "/") {
            // La cartella della libreria di solito non c'è ancora: si guarda in quelle che la contengono.
            var folder = place.deletingLastPathComponent()
            while (ProjectPaths.canonical(folder) + "/").hasPrefix(top + "/") {
                if let name = MakeTool.fileNames.first(where: { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }) {
                    let nowhere = root.appendingPathComponent(".nessuna")
                    let files = ShellFiles(root: root, shadow: nowhere, writable: [], temporary: nowhere)
                    if let goal = MakeTool.goal(for: place, in: folder, files: files, environment: RecipeRunner.environment) {
                        return BinaryRecipe(script: ProjectPaths.relative(folder.appendingPathComponent(name), to: root), usesRust: false, environment: [:], goal: goal)
                    }
                }
                folder.deleteLastPathComponent()
            }
        }
        return nil
    }

    static func find(for name: String, in root: URL) -> BinaryRecipe? {
        guard isPlain(name) else { return nil }
        var best: (score: Int, recipe: BinaryRecipe)?
        for (relative, url) in FileTree.items(in: root, root: root, where: { !ProjectLoader.isSkipped($0) }) where ["sh", "bash", "zsh", "command"].contains(url.pathExtension) {
            guard let data = try? Data(contentsOf: url), data.count < 1 << 20, isPlain(relative) else { continue }
            let text = String(decoding: data, as: UTF8.self).split(separator: "\n").filter { !$0.drop { $0 == " " || $0 == "\t" }.hasPrefix("#") }.joined(separator: "\n")
            guard text.contains(name) || text.contains((name as NSString).deletingPathExtension) else { continue }
            // Lo script che crea il framework, non quelli che lo usano o lo richiamano.
            guard text.contains("-create-xcframework") || text.contains("lipo ") || text.contains("libtool ") else { continue }
            let score = (text.contains("-create-xcframework") ? 10 : 0) + (text.contains(name) ? 5 : 0) - relative.split(separator: "/").count
            guard score > best?.score ?? .min else { continue }
            let onlyDevice = text.contains("${SIMULATOR:-1}")
            best = (score, BinaryRecipe(script: relative, usesRust: text.contains("cargo "), environment: onlyDevice ? ["SIMULATOR": "0"] : [:]))
        }
        return best?.recipe
    }

    /// Nome e percorso finiscono in un workflow: solo caratteri innocui.
    private static func isPlain(_ text: String) -> Bool { text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "/._-+ ".contains($0)) } }
}

/// I framework importati a mano per un progetto, tenuti fuori dai suoi file.
public struct BinaryStore: Sendable {
    public let folder: URL
    public init(folder: URL) { self.folder = folder }

    public func url(_ name: String) -> URL? {
        let url = folder.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    public var installed: [(name: String, date: Date)] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted().map { name in
            let attributes = try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(name).path)
            return (name, attributes?[.modificationDate] as? Date ?? .distantPast)
        }
    }

    public func remove(_ name: String) throws { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }

    /// Copia un framework dopo averlo controllato.
    func install(_ source: URL, as name: String) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        // Il controllo usa il nome, che può essere diverso da quello del file scelto: va fatto sulla copia.
        let staging = folder.appendingPathComponent(".nuovo", isDirectory: true), staged = staging.appendingPathComponent(name), target = folder.appendingPathComponent(name)
        try? fm.removeItem(at: staging)
        defer { try? fm.removeItem(at: staging) }
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        try fm.copyItem(at: source, to: staged)
        _ = try ResolvedBinary(staged, platform: .device)
        try? fm.removeItem(at: target)
        try? fm.removeItem(at: folder.appendingPathComponent(".\(name).sorgenti"))
        try fm.moveItem(at: staged, to: target)
        // La copia conserva la data originale: qui interessa quando è stato importato.
        try fm.setAttributes([.modificationDate: Date()], ofItemAtPath: target.path)
    }

    /// Con quali sorgenti il motore ha creato un framework. Assente per quelli importati, che restano come sono.
    func source(of name: String) -> String? { try? String(contentsOf: folder.appendingPathComponent(".\(name).sorgenti"), encoding: .utf8) }
    func setSource(_ source: String, of name: String) throws { try source.write(to: folder.appendingPathComponent(".\(name).sorgenti"), atomically: true, encoding: .utf8) }

    func date(_ name: String) -> Date? { url(name).flatMap { (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.modificationDate] as? Date } }
}
