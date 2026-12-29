import Foundation

/// Compila un modulo Swift del progetto.
///
/// Con le ottimizzazioni il modulo si traduce per intero, come in Xcode, ma il codice macchina si genera su più thread.
/// Senza, ogni file ha il suo oggetto: a ogni modifica si ritraducono solo i file cambiati e quelli che ne dipendono.
/// I risultati sostituiscono i precedenti solo quando tutto il modulo è riuscito.
struct SwiftModuleCompiler {
    struct Failure: Error { let exitCode: Int32; let log: String }

    struct Output {
        var objects: [String] = []
        var log = ""
        /// File tradotti in questa chiamata.
        var compiled = 0
    }

    struct State: Codable, Equatable {
        var context: String
        /// Impronta di ogni sorgente, per percorso.
        var sources: [String: String]
    }

    let tools: ToolRunner
    let name: String
    let folder: URL
    let sources: [URL]
    let incremental: Bool
    /// Dove mettere l'interfaccia per il codice Objective-C.
    var header: URL?
    let emitsModule: Bool
    /// Impronta di tutto ciò da cui dipende il modulo, tranne i sorgenti.
    let context: String
    let arguments: (SwiftJob) throws -> [String]
    var progress: (_ files: Int) -> Void = { _ in }

    var module: URL { folder.appendingPathComponent("\(name).swiftmodule") }
    private var fresh: URL { folder.appendingPathComponent("new", isDirectory: true) }
    private var note: URL { folder.appendingPathComponent("state.json") }

    /// Un nome per file che non dipende dalla posizione nell'elenco.
    static func stem(_ source: URL) -> String {
        let plain = String(source.deletingPathExtension().lastPathComponent.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "_" }.prefix(40))
        return "\(plain)-\(SourceDigest.compute(files: [], salt: [source.path]).prefix(10))"
    }

    func compile() throws -> Output {
        let fm = FileManager.default, paths = sources.map(\.path)
        let stems = Dictionary(sources.map { ($0.path, Self.stem($0)) }, uniquingKeysWith: { first, _ in first })
        func rules(_ path: String, in folder: URL) -> URL { folder.appendingPathComponent(stems[path]! + ".swiftdeps") }

        let state = State(context: context, sources: try Dictionary(sources.map { ($0.path, SourceDigest.compute(files: [("", try Data(contentsOf: $0))], salt: [])) }, uniquingKeysWith: { first, _ in first }))
        var output = Output(objects: paths.map { folder.appendingPathComponent(stems[$0]! + ".o").path })
        // Lo stato precedente vale solo se ci sono ancora tutti i suoi risultati.
        let old = (try? Data(contentsOf: note)).flatMap { try? JSONDecoder().decode(State.self, from: $0) }.flatMap { old in
            let results = [header, emitsModule ? module : nil].compactMap { $0 } + old.sources.keys.map { folder.appendingPathComponent(Self.stem(URL(fileURLWithPath: $0)) + ".o") }
            return old.context == context && results.allSatisfy { fm.fileExists(atPath: $0.path) } ? old : nil
        }
        if old == state { return output }

        try? fm.removeItem(at: fresh)
        try fm.createDirectory(at: fresh, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: fresh) }
        let newModule = fresh.appendingPathComponent(module.lastPathComponent), newHeader = header.map { _ in fresh.appendingPathComponent("header.h") }

        if incremental {
            // I grafi dell'ultima compilazione riuscita; se ne manca uno non si può sapere chi dipende da chi.
            var graphs: [String: SwiftDependencyGraph] = [:], changes: [String: Set<SwiftDependencyGraph.Key>] = [:]
            var pending = Set(paths)
            if let old {
                for path in old.sources.keys {
                    let file = folder.appendingPathComponent(Self.stem(URL(fileURLWithPath: path)) + ".swiftdeps")
                    graphs[path] = (try? Data(contentsOf: file)).flatMap(SwiftDependencyGraph.init)
                }
                if graphs.count == old.sources.count {
                    pending = Set(paths.filter { old.sources[$0] != state.sources[$0] })
                    for path in old.sources.keys where state.sources[path] == nil { changes[path] = Set(graphs[path]!.provided.keys) }
                    pending.formUnion(SwiftDependencyGraph.affected(by: changes, in: graphs).filter { state.sources[$0] != nil })
                    for path in changes.keys { graphs[path] = nil }
                } else { graphs = [:] }
            }
            var done = Set<String>()
            while !pending.isEmpty {
                let files = paths.filter(pending.contains)
                progress(files.count)
                let units = files.map { SwiftJob.Unit(source: $0, object: fresh.appendingPathComponent(stems[$0]! + ".o").path, dependencies: rules($0, in: fresh).path) }
                output.log += try run(.files(units))
                output.compiled += files.count
                done.formUnion(files)
                for path in files {
                    guard let graph = (try? Data(contentsOf: rules(path, in: fresh))).flatMap(SwiftDependencyGraph.init) else {
                        // Senza informazioni affidabili si traduce tutto il resto.
                        graphs = [:]
                        break
                    }
                    if let before = graphs[path] { changes[path] = graph.changes(from: before) } else { changes[path] = Set(graph.provided.keys) }
                    graphs[path] = graph
                }
                pending = (graphs.isEmpty ? Set(paths) : SwiftDependencyGraph.affected(by: changes, in: graphs)).subtracting(done)
            }
            // Si ricrea anche se nessun file è da tradurre: togliere un file cambia l'interfaccia.
            if emitsModule || header != nil { _ = try run(.interface(module: newModule.path, header: newHeader?.path)) }
        } else {
            progress(paths.count)
            // Il compilatore usa un thread per oggetto: con un oggetto solo non c'è niente da dividere.
            let objects = paths.map { fresh.appendingPathComponent(stems[$0]! + ".o").path }
            output.log = try run(.whole(objects: objects, threads: paths.count > 1 ? tools.threads : 0, module: emitsModule ? newModule.path : nil, header: newHeader?.path))
            output.compiled = paths.count
        }

        // Da qui in poi non può più fallire la compilazione: si sostituiscono i risultati, e solo alla fine lo stato.
        try? fm.removeItem(at: note)
        if let header, let newHeader {
            try fm.createDirectory(at: header.deletingLastPathComponent(), withIntermediateDirectories: true)
            try replace(header, with: newHeader)
        }
        for file in try fm.contentsOfDirectory(at: fresh, includingPropertiesForKeys: nil) { try replace(folder.appendingPathComponent(file.lastPathComponent), with: file) }
        let wanted = Set(stems.values)
        for file in try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) where ["o", "swiftdeps"].contains(file.pathExtension) && !wanted.contains(file.deletingPathExtension().lastPathComponent) {
            try fm.removeItem(at: file)
        }
        try JSONEncoder().encode(state).write(to: note, options: .atomic)
        return output
    }

    private func replace(_ target: URL, with file: URL) throws {
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: file, to: target)
    }

    private func run(_ job: SwiftJob) throws -> String {
        let result = tools.frontend(try arguments(job), label: name)
        guard result.succeeded, job.outputs.allSatisfy({ FileManager.default.fileExists(atPath: $0) }) else { throw Failure(exitCode: result.exitCode, log: result.log) }
        return result.log
    }
}

/// Una chiamata al compilatore Swift.
enum SwiftJob {
    struct Unit { let source, object, dependencies: String }

    /// Tutto il modulo insieme, un oggetto per sorgente (o uno solo).
    case whole(objects: [String], threads: Int, module: String?, header: String?)
    /// Solo alcuni file; gli altri si leggono per conoscerne le dichiarazioni.
    case files([Unit])
    /// Solo ciò che serve a chi importa il modulo.
    case interface(module: String, header: String?)
    /// I valori costanti scritti in alcuni file, senza produrre codice. `protocols` elenca di quali tipi interessano.
    case constants([(source: String, output: String)], protocols: String)

    var outputs: [String] {
        switch self {
        case .whole(let objects, _, let module, let header): objects + [module, header].compactMap { $0 }
        case .files(let units): units.flatMap { [$0.object, $0.dependencies] }
        case .interface(let module, let header): [module] + [header].compactMap { $0 }
        case .constants(let files, _): files.map(\.output)
        }
    }
}
