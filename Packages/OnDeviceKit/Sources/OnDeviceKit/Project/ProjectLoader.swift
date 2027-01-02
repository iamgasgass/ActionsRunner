import Foundation

/// Trova e legge i progetti contenuti in una cartella.
public struct ProjectLoader: Sendable {
    public typealias YAMLParser = @Sendable (String) throws -> Node

    private let root: URL
    private let overlay: URL?
    private let parseYAML: YAMLParser
    /// L'SDK con cui si compilerà: alcuni script scelgono le opzioni in base a ciò che contiene.
    private let sdkVersion: String?
    private let memo = Memo()

    /// Ciò che vale per tutte le letture: i file del progetto non cambiano mentre si legge.
    private final class Memo: @unchecked Sendable {
        private let lock = NSLock()
        private var candidates: [AppProject.Source]?, workflow: BuildWorkflow??, build: GitHubBuild??
        func value<T>(_ key: ReferenceWritableKeyPath<Memo, T?>, _ make: () -> T) -> T {
            if let known = lock.withLock({ self[keyPath: key] }) { return known }
            let value = make()
            lock.withLock { self[keyPath: key] = value }
            return value
        }
        static let candidates = \Memo.candidates, workflow = \Memo.workflow, build = \Memo.build
    }

    /// - prepared: i file creati su GitHub per questo progetto.
    public init(root: URL, prepared: PreparedStore? = nil, sdkVersion: String? = nil, parseYAML: @escaping YAMLParser) {
        self.root = root.standardizedFileURL; self.parseYAML = parseYAML; self.sdkVersion = sdkVersion
        overlay = prepared.flatMap { $0.manifest == nil || !ProjectPaths.isDirectory($0.files) ? nil : $0.files }
    }

    /// I file di progetto trovati, dal più vicino alla radice. Vuoto: si useranno i sorgenti sciolti.
    public func candidates() -> [AppProject.Source] { memo.value(Memo.candidates, findCandidates) }

    private func findCandidates() -> [AppProject.Source] {
        var found: [(depth: Int, order: Int, source: AppProject.Source)] = []
        for (relative, url) in FileTree.items(in: root, root: root, where: { !Self.isSkipped($0) }) {
            let depth = relative.split(separator: "/").count
            guard depth <= 5 else { continue }
            if url.pathExtension == "xcodeproj", ["project.pbxproj", "project.xcproj"].contains(where: { FileManager.default.fileExists(atPath: url.appendingPathComponent($0).path) }) {
                found.append((depth, 0, .xcodeProject(relative)))
            } else if ["project.yml", "project.yaml"].contains(url.lastPathComponent),
                      let text = try? String(contentsOf: url, encoding: .utf8), text.contains("targets") {
                found.append((depth, 1, .xcodeGen(relative)))
            }
        }
        return found.sorted { ($0.depth, $0.order) < ($1.depth, $1.order) }.map(\.source)
    }

    /// Che cosa compila GitHub, se un workflow del progetto lo dice.
    public func gitHubBuild() -> GitHubBuild? {
        memo.value(Memo.build) { workflow()?.command(in: root, sdkVersion: sdkVersion).flatMap { GitHubBuildFinder(root: root, candidates: candidates(), parse: parseYAML).find($0) } }
    }

    private func workflow() -> BuildWorkflow? { memo.value(Memo.workflow) { BuildWorkflow.find(in: root, parse: parseYAML) } }

    /// Legge `source`; senza, quello che compila GitHub o il primo progetto trovato che contiene un'app per iOS.
    public func load(_ source: AppProject.Source? = nil, configuration: String) throws -> AppProject {
        if let source { return try read(source, configuration: configuration) }
        var firstError: Error?
        let all = candidates(), preferred = gitHubBuild().map { [$0.source] } ?? []
        for candidate in preferred + all.filter({ !preferred.contains($0) }) {
            do {
                let project = try read(candidate, configuration: configuration)
                if !project.apps.isEmpty { return project }
            } catch { firstError = firstError ?? error }
        }
        do { return try read(.files, configuration: configuration) } catch { throw firstError ?? error }
    }

    private func read(_ source: AppProject.Source, configuration: String) throws -> AppProject {
        let workflow = workflow(), build = gitHubBuild().flatMap { $0.source == source ? $0 : nil }
        // "Release" qui vuol dire ottimizzata: se GitHub usa una configurazione con un altro nome, le impostazioni sono le sue.
        let isDebug = configuration.lowercased().contains("debug"), name = build?.configuration.flatMap { $0.lowercased().contains("debug") == isDebug ? $0 : nil } ?? configuration
        var project = try read(source, configuration: name, variables: workflow?.variables ?? [:])
        if let settings = build?.settings, !settings.isEmpty { for index in project.targets.indices { project.targets[index].settings.push(settings, configuration: name) } }
        project.workflow = workflow
        project.runner = BuildWorkflow.runner(in: root, parse: parseYAML)
        project.overlay = overlay
        for index in project.targets.indices {
            let settings = project.targets[index].settings
            project.targets[index].files.exclude(settings.words("EXCLUDED_SOURCE_FILE_NAMES"), including: settings.words("INCLUDED_SOURCE_FILE_NAMES"), from: settings["SRCROOT"].map { URL(fileURLWithPath: $0) } ?? root)
        }
        project.addLinkedLibraries()
        return project
    }

    private func read(_ source: AppProject.Source, configuration: String, variables: [String: String]) throws -> AppProject {
        switch source {
        case .xcodeProject(let path):
            return try XcodeProjectReader(project: root.appendingPathComponent(path), root: root, overlay: overlay, configuration: configuration).read(path: path)
        case .xcodeGen(let path):
            return try XcodeGenReader(file: root.appendingPathComponent(path), root: root, overlay: overlay, configuration: configuration, variables: variables, parse: parseYAML).read(path: path)
        case .files:
            return try LooseFilesReader(root: root, configuration: configuration).read()
        }
    }

    /// Dipendenze e prodotti di build che non fanno parte del progetto.
    static func isSkipped(_ relative: String) -> Bool {
        relative.split(separator: "/").contains { ["Pods", "Carthage", "node_modules", "DerivedData", "build", "__MACOSX", "checkouts"].contains(String($0)) }
    }
}

/// Progetti senza file di Xcode: una cartella con un `@main`, o un'app di Swift Playgrounds (`.swiftpm`).
private struct LooseFilesReader {
    let root: URL
    let configuration: String

    func read() throws -> AppProject {
        let items = FileTree.items(in: root, root: root) { !ProjectLoader.isSkipped($0) && !Self.isTest($0) }
        let mains = items.filter { $0.1.pathExtension == "swift" && Self.isEntryPoint($0.1) }
        guard let main = mains.min(by: { $0.0.split(separator: "/").count < $1.0.split(separator: "/").count }) else {
            throw OnDeviceError("Nessuna app iOS trovata: servono un .xcodeproj, un project.yml di XcodeGen o un file Swift con @main.")
        }
        // La cartella dell'app è quella del @main, o la cartella `.swiftpm`/con Package.swift che lo contiene.
        var folder = main.1.deletingLastPathComponent()
        var manifest: String?
        var probe = folder
        while ProjectPaths.isInside(probe, root: root) {
            if let text = try? String(contentsOf: probe.appendingPathComponent("Package.swift"), encoding: .utf8), text.contains("iOSApplication") {
                folder = probe; manifest = text; break
            }
            if probe.standardizedFileURL == root.standardizedFileURL { break }
            probe.deleteLastPathComponent()
        }
        let name = manifest.flatMap { Self.argument("name", in: $0) } ?? ((folder.lastPathComponent as NSString).deletingPathExtension)
        var target = ProjectTarget(name: name, kind: .app)
        for (relative, url) in FileTree.items(in: folder, root: root) where !ProjectLoader.isSkipped(relative) && !Self.isTest(relative) {
            if url.lastPathComponent != "Package.swift" { target.files.add(url, root: root) }
        }
        target.settings.push(ProjectDefaults.settings(target: name, project: name, directory: folder, configuration: configuration), configuration: configuration)
        let safe = String(name.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
        target.settings.push([
            "PRODUCT_BUNDLE_IDENTIFIER": manifest.flatMap { Self.argument("bundleIdentifier", in: $0) } ?? "com.example.\(safe)",
            "MARKETING_VERSION": manifest.flatMap { Self.argument("displayVersion", in: $0) } ?? "1.0",
            "CURRENT_PROJECT_VERSION": manifest.flatMap { Self.argument("bundleVersion", in: $0) } ?? "1",
            "GENERATE_INFOPLIST_FILE": "YES", "TARGETED_DEVICE_FAMILY": "1,2", "ASSETCATALOG_COMPILER_APPICON_NAME": "AppIcon",
            "SWIFT_ACTIVE_COMPILATION_CONDITIONS": configuration == "Debug" ? "DEBUG" : "",
        ], configuration: configuration)
        return AppProject(source: .files, root: root, targets: [target])
    }

    private static func isTest(_ relative: String) -> Bool {
        relative.split(separator: "/").contains { $0.hasSuffix("Tests") || $0 == "Tests" }
    }

    private static func isEntryPoint(_ url: URL) -> Bool {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return false }
        return text.split(whereSeparator: \.isNewline).contains { line in
            let line = line.drop { $0 == " " || $0 == "\t" }
            return line.hasPrefix("@main") || line.hasPrefix("@UIApplicationMain")
        }
    }

    private static func argument(_ name: String, in manifest: String) -> String? {
        guard let range = manifest.range(of: "\\b\(name):\\s*\"[^\"\\\\]+\"", options: .regularExpression) else { return nil }
        return manifest[range].split(separator: "\"", omittingEmptySubsequences: false).dropFirst().first.map(String.init)
    }
}
