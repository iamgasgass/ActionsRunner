import Foundation

/// Un programma già compilato avviato da uno script o da un plugin.
enum ProgramTool {
    static func run(_ path: String, _ arguments: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        let files = shell.files, fm = FileManager.default
        guard let program = files.locate(shell.url(path)) else { throw ShellUnsupported(detail: "il programma \(path)") }
        let base = files.temporaryFolder.appendingPathComponent("programma-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        let copy = try ProjectCopy(of: files, in: base)
        let folder = URL(fileURLWithPath: copy.inside(shell.folder.path)), environment = shell.environmentForPrograms.mapValues(copy.inside), words = arguments.map(copy.inside), input = streams.input.readAll()

        /// Il programma vede i suoi file nella copia; quello vero può stare nella cartella del progetto o in quella di un pacchetto.
        func start(_ file: URL, _ words: [String], input: Data) throws -> ProgramRunner.Outcome {
            let result = try ProgramRunner.run(file, arguments: words, environment: environment, folder: folder, input: input, scratch: base)
            streams.error.write(copy.outside(result.error))
            return result
        }
        let code: Int32
        if program.lastPathComponent.hasPrefix("protoc"), !program.lastPathComponent.hasPrefix("protoc-gen"), let protoc = ProtocTool(words) {
            code = try run(protoc, folder: folder, base: base, start: { try start(program, $0, input: Data()) }) { name, input in
                guard let plugin = files.locate(shell.url(name)) ?? (fm.fileExists(atPath: name) ? URL(fileURLWithPath: name) : nil) else { throw ShellUnsupported(detail: "il programma \(name)") }
                return try start(plugin, [], input: input)
            }
        } else {
            let result = try start(program, words, input: input)
            streams.output.write(copy.outside(result.output))
            code = result.code
        }
        try copy.finish()
        return code
    }

    private static func run(_ protoc: ProtocTool, folder: URL, base: URL, start: ([String]) throws -> ProgramRunner.Outcome, plugin: (String, Data) throws -> ProgramRunner.Outcome) throws -> Int32 {
        if protoc.hasOwnWork {
            let result = try start(protoc.rest + protoc.files)
            guard result.code == 0 else { return result.code }
        }
        let description = base.appendingPathComponent("descrizione.pb"), first = try start(protoc.describing(to: description.path))
        guard first.code == 0 else { return first.code }
        let descriptors = try Data(contentsOf: description)
        for output in protoc.outputs {
            let result = try plugin(output.program, try protoc.request(output, descriptors: descriptors, folder: folder))
            guard result.code == 0 else { return result.code }
            let answer = try ProtocTool.answer(result.output)
            if let error = answer.error { throw OnDeviceError("\(output.name): \(error)") }
            let target = URL(fileURLWithPath: output.folder, relativeTo: URL(fileURLWithPath: folder.path, isDirectory: true)).standardizedFileURL
            for file in answer.files {
                let url = target.appendingPathComponent(file.name).standardizedFileURL
                guard ProjectPaths.isInside(url, root: target) else { throw OnDeviceError("\(output.name): \(file.name) è fuori dalla cartella.") }
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try file.content.write(to: url)
            }
        }
        return 0
    }
}

/// La copia del progetto su cui lavora chi apre i file da sé, come Python e i programmi già compilati: alla fine si riporta indietro ciò che è cambiato,
/// e i sorgenti dell'utente restano com'erano.
struct ProjectCopy {
    let files: ShellFiles
    /// Dove si trova: la cartella vera, se la copia non serve.
    let root: URL
    private let isNeeded: Bool
    private let before: [String: ShellFiles.Stamp]
    private let original: String
    private let names: [String]

    init(of files: ShellFiles, in base: URL) throws {
        self.files = files
        isNeeded = !files.isDirect && !files.isInPlace
        original = files.root.path
        root = isNeeded ? base.resolvingSymlinksInPath().appendingPathComponent("progetto/\(files.root.lastPathComponent)", isDirectory: true) : files.root
        before = isNeeded ? try files.materialize(in: root) : [:]
        names = Set([original, ProjectPaths.canonical(files.root), files.root.resolvingSymlinksInPath().path]).sorted { $0.count > $1.count }
    }

    /// Un testo con i percorsi della copia.
    func inside(_ text: String) -> String {
        guard isNeeded else { return text }
        // Un segnaposto evita di sostituire due volte lo stesso percorso.
        return names.reduce(text) { $0.replacingOccurrences(of: $1, with: "\u{1}") }.replacingOccurrences(of: "\u{1}", with: root.path)
    }

    /// Un testo con i percorsi del progetto.
    func outside(_ data: Data) -> Data {
        guard isNeeded, data.range(of: Data(root.path.utf8)) != nil, !data.prefix(4096).contains(0) else { return data }
        return Data(String(decoding: data, as: UTF8.self).replacingOccurrences(of: "/private" + root.path, with: root.path).replacingOccurrences(of: root.path, with: original).utf8)
    }

    func finish() throws { if isNeeded { try files.absorb(root, before: before, transform: outside) } }
}
