import Foundation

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
    case warning(String)
    case diagnostics([Diagnostic])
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

    static func file(_ folders: BuildFolders) -> URL { folders.root.appendingPathComponent("in-progress.json") }

    static func write(project: String, step: String, in folders: BuildFolders) {
        try? JSONEncoder().encode(BuildMarker(project: project, step: step)).write(to: file(folders), options: .atomic)
    }

    static func clear(_ folders: BuildFolders) { try? FileManager.default.removeItem(at: file(folders)) }

    /// L'ultima compilazione interrotta dalla chiusura dell'app, se c'è. La lettura la cancella.
    public static func takeInterrupted(_ folders: BuildFolders) -> BuildMarker? {
        defer { clear(folders) }
        return (try? Data(contentsOf: file(folders))).flatMap { try? JSONDecoder().decode(BuildMarker.self, from: $0) }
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

    public init(project: AppProject, target: String, configuration: String, platform: BuildPlatform = .device, sdkVersion: String? = nil, workID: String, output: URL,
                binaries: BinaryStore? = nil) {
        self.project = project; self.target = target; self.configuration = configuration; self.platform = platform
        self.sdkVersion = sdkVersion; self.workID = workID; self.output = output; self.binaries = binaries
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

    public func messageText() -> String {
        switch self {
        case .compiler(let module, let errors):
            errors == 1 ? "\(module): 1 errore di compilazione." : errors > 1 ? "\(module): \(errors) errori di compilazione." : "\(module): il compilatore ha segnalato un errore, vedi il log."
        case .toolCrashed(let module, let code): "\(module): il compilatore non è partito (codice \(code))."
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
        defer { BuildMarker.clear(folders) }
        report(.stage(.prepare))
        let missing = layout.missingParts()
        guard missing.isEmpty else { throw OnDeviceError("Questa copia dell'app non contiene il compilatore completo (manca \(missing.joined(separator: ", "))).") }
        try folders.resetIfMoved()
        try checkSpace()
        let work = folders.work(request.workID)
        let logs = work.appendingPathComponent("logs", isDirectory: true)
        try? FileManager.default.removeItem(at: logs)
        var job = try BuildJob(request: request, work: work, tools: ToolRunner(toolchain: toolchain, logs: logs), folders: folders,
                               compilerID: compilerID, report: report)
        try job.prepare(layout)
        try await job.buildPackages(source)
        try Task.checkCancellation()
        try job.convertAssets()
        try Task.checkCancellation()
        try job.compile()
        try Task.checkCancellation()
        try job.link()
        return try job.package()
    }

    private func checkSpace() throws {
        let values = try? folders.root.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        if let free = values?.volumeAvailableCapacity, free > 0, free < Self.minFreeBytes {
            throw OnDeviceError("Spazio insufficiente: servono almeno \(Self.minFreeBytes >> 20) MB liberi.")
        }
    }
}
