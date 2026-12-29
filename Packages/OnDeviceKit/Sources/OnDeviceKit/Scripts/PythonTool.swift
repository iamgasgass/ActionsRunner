import Foundation

/// `python3`: esegue i programmi con l'interprete vero.
///
/// Python apre i file da sé, quindi lavora su una copia del progetto: ciò che cambia si riporta indietro alla fine, e i sorgenti dell'utente restano com'erano.
enum PythonTool {
    static func isPython(_ name: String) -> Bool {
        let path = name as NSString
        guard !name.contains("/") || ["/usr/bin", "/usr/local/bin", "/opt/homebrew/bin"].contains(path.deletingLastPathComponent) else { return false }
        return path.lastPathComponent.range(of: #"\Apython(3(\.\d+)?)?\z"#, options: .regularExpression) != nil
    }

    /// Ciò che serve a rispondere a Python mentre gira.
    private final class Session {
        let files: ShellFiles
        let maps: (_ text: String) -> String
        let level: Int
        var problem: String?
        init(files: ShellFiles, level: Int, maps: @escaping (String) -> String) { self.files = files; self.level = level; self.maps = maps }

        func answer(_ request: [String: Any]) -> [String: Any] {
            func refuse(_ detail: String) -> [String: Any] { problem = problem ?? detail; return ["unsupported": detail] }
            switch request["kind"] as? String {
            case "unsupported": return refuse("\(request["name"] as? String ?? "un comando") in un programma Python")
            case "which":
                let output = ShellOutput(), name = request["name"] as? String ?? "", shell = ShellInterpreter(files: files, folder: files.root, environment: [:])
                do { return try shell.child(["which", name], ShellStreams(input: ShellInput(), output: output, error: ShellOutput())) == 0 ? ["path": String(decoding: output.data, as: UTF8.self).trimmingCharacters(in: .newlines)] : [:] } catch { return refuse(Self.detail(error)) }
            case "run":
                guard let words = request["words"] as? [String], let first = words.first else { return refuse("un comando vuoto") }
                let environment = request["environment"] as? [String: String] ?? [:], output = ShellOutput(), error = request["merged"] as? Bool == true ? output : ShellOutput()
                let shell = ShellInterpreter(files: files, folder: URL(fileURLWithPath: request["folder"] as? String ?? files.root.path), environment: environment)
                shell.nest(level + 1)
                let input = ShellInput((request["input"] as? String).flatMap { Data(base64Encoded: $0) } ?? Data()), streams = ShellStreams(input: input, output: output, error: error)
                do {
                    let code = try request["shell"] as? Bool == true ? shell.child(["/bin/sh", "-c", first] + ["sh"] + words.dropFirst(), streams) : shell.child(words, streams)
                    if code == 127, request["shell"] as? Bool != true, first.contains("/"), !files.exists(URL(fileURLWithPath: first, relativeTo: shell.folder)) { return ["missing": first] }
                    return ["code": Int(code), "output": output.data.base64EncodedString(), "error": error === output ? "" : error.data.base64EncodedString()]
                } catch { return refuse(Self.detail(error)) }
            default: return refuse("una richiesta di Python")
            }
        }
        private static func detail(_ error: Error) -> String { (error as? ShellUnsupported)?.detail ?? OnDeviceError.describe(error) }
    }

    static func run(_ arguments: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        guard PythonRuntime.isAvailable else { throw ShellUnsupported(detail: "il comando python3") }
        // MARK: Opzioni
        var words = arguments[...], kind = "input", name = "-", text = ""
        while let word = words.first {
            if word == "-c" || word == "-m" {
                guard words.count > 1 else { streams.error.write("Argument expected for the \(word) option\n"); return 2 }
                (kind, name, text) = word == "-c" ? ("text", "-c", words[words.startIndex + 1]) : ("module", words[words.startIndex + 1], "")
                words = words.dropFirst(2)
                break
            }
            if word == "-" { words = words.dropFirst(); break }
            if word == "-V" || word == "--version" { streams.output.write("Python 3.14.11\n"); return 0 }
            guard word.hasPrefix("-") else { (kind, name) = ("file", word); words = words.dropFirst(); break }
            words = words.dropFirst()
            // Opzioni che non cambiano ciò che fa il programma.
            if word == "-W" || word == "-X" { words = words.dropFirst(); continue }
            guard word.dropFirst().allSatisfy({ "uBIEsSObP".contains($0) }) || word.hasPrefix("-W") || word.hasPrefix("-X") else { throw ShellUnsupported(detail: "python3 \(word)") }
        }
        guard kind != "module" || !["pip", "venv", "ensurepip"].contains(name) else { throw ShellUnsupported(detail: "python3 -m \(name)") }

        // MARK: Copia del progetto
        let fm = FileManager.default, base = shell.files.temporaryFolder.appendingPathComponent("python-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        // Un programma avviato da un altro programma lavora già su una copia.
        let isDirect = shell.files.isDirect, original = shell.files.root.path, copy = isDirect ? shell.files.root : base.resolvingSymlinksInPath().appendingPathComponent("progetto/\(shell.files.root.lastPathComponent)", isDirectory: true)
        let before = isDirect ? [:] : try shell.files.materialize(in: copy)
        let names = Set([original, ProjectPaths.canonical(shell.files.root), shell.files.root.resolvingSymlinksInPath().path]).sorted { $0.count > $1.count }
        func inside(_ text: String) -> String {
            guard !isDirect else { return text }
            // Un segnaposto evita di sostituire due volte lo stesso percorso.
            return names.reduce(text) { $0.replacingOccurrences(of: $1, with: "\u{1}") }.replacingOccurrences(of: "\u{1}", with: copy.path)
        }
        func outside(_ data: Data) -> Data {
            guard !isDirect, data.range(of: Data(copy.path.utf8)) != nil, !data.prefix(4096).contains(0) else { return data }
            return Data(String(decoding: data, as: UTF8.self).replacingOccurrences(of: "/private" + copy.path, with: copy.path).replacingOccurrences(of: copy.path, with: original).utf8)
        }

        // MARK: Richiesta
        var environment = shell.environmentForPrograms.mapValues(inside)
        environment["TMPDIR"] = base.path + "/"
        let input = base.appendingPathComponent("input"), output = base.appendingPathComponent("output"), errors = streams.error === streams.output ? output : base.appendingPathComponent("errori"), request = base.appendingPathComponent("richiesta.json")
        // Da uno script si riceve il programma stesso, che si consuma per intero.
        try Data(inside(String(decoding: streams.input.remaining, as: UTF8.self)).utf8).write(to: input)
        for file in Set([output, errors]) { try Data().write(to: file) }
        let content: [String: Any] = ["folder": inside(shell.folder.path), "environment": environment, "kind": kind, "name": kind == "file" ? inside(name) : name, "arguments": words.map(inside), "text": inside(text), "input": input.path, "output": output.path, "error": errors.path]
        try JSONSerialization.data(withJSONObject: content).write(to: request)

        let session = Session(files: isDirect ? shell.files : ShellFiles(copyOf: shell.files, at: copy), level: shell.depth, maps: { $0 })
        let functions = try PythonRuntime.functions(), box = Unmanaged.passRetained(session)
        defer { box.release() }
        func call() -> Int32 {
            functions.run(functions.standard, request.path, { context, text in
                guard let context, let text else { return nil }
                let request = (try? JSONSerialization.jsonObject(with: Data(String(cString: text).utf8))) as? [String: Any] ?? [:]
                let answer = Unmanaged<Session>.fromOpaque(context).takeUnretainedValue().answer(request)
                return (try? JSONSerialization.data(withJSONObject: answer)).flatMap { strdup(String(decoding: $0, as: UTF8.self)) }
            }, box.toOpaque())
        }
        let code: Int32
        if isDirect { code = call() } else { code = try PythonThread.run(call, interrupt: functions.interrupt) }

        for (file, stream) in [(output, streams.output)] + (errors == output ? [] : [(errors, streams.error)]) { stream.write(outside((try? Data(contentsOf: file)) ?? Data())) }
        if let position = (try? String(contentsOf: URL(fileURLWithPath: input.path + ".letto"), encoding: .utf8)).flatMap({ Int($0) }), position > 0 { _ = streams.input.readAll() }
        if let problem = session.problem { throw ShellUnsupported(detail: problem) }
        guard code >= 0 else { throw ShellUnsupported(detail: "python3, che non parte") }
        if !isDirect { try shell.files.absorb(copy, before: before, transform: outside) }
        return code
    }
}

/// Il thread di Python: ha bisogno di più spazio di quelli normali, ed è uno solo.
private enum PythonThread {
    private static let turn = NSLock()

    static func run(_ work: @escaping () -> Int32, interrupt: () -> Void) throws -> Int32 {
        turn.lock()
        defer { turn.unlock() }
        let done = DispatchSemaphore(value: 0), result = Result()
        let thread = Thread { result.code = work(); done.signal() }
        thread.stackSize = 32 << 20
        thread.name = "python"
        thread.start()
        var isStopped = false
        while done.wait(timeout: .now() + 0.25) == .timedOut { if Task.isCancelled { isStopped = true; interrupt() } }
        if isStopped { throw CancellationError() }
        return result.code
    }
    private final class Result: @unchecked Sendable { var code: Int32 = -1 }
}

extension ShellFiles {
    struct Stamp: Equatable { let size: Int, date: Date, isExecutable: Bool }

    /// Tutti i file che gli script vedono, copiati in `folder`.
    func materialize(in folder: URL) throws -> [String: Stamp] {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        // La base si copia intera, che sull'iPhone non costa quasi nulla; poi si aggiunge ciò che è cambiato.
        func fill(_ source: URL, _ target: URL) throws {
            for name in list(source) where name != ".DS_Store" {
                try Task.checkCancellation()
                let url = source.appendingPathComponent(name), to = target.appendingPathComponent(name)
                guard let found = locate(url), !writable.contains(where: { ProjectPaths.canonical($0) == ProjectPaths.canonical(url) }) else { continue }
                if ProjectPaths.isDirectory(found) { try fm.createDirectory(at: to, withIntermediateDirectories: true); try fill(url, to) } else { try fm.copyItem(at: found.resolvingSymlinksInPath(), to: to) }
            }
        }
        try fill(root, folder)
        return Self.stamps(of: folder)
    }

    private static func stamps(of folder: URL) -> [String: Stamp] {
        let fm = FileManager.default
        var all: [String: Stamp] = [:]
        for case let path as String in fm.enumerator(atPath: folder.path) ?? .init() {
            guard let values = try? fm.attributesOfItem(atPath: folder.appendingPathComponent(path).path) else { continue }
            let isFolder = values[.type] as? FileAttributeType == .typeDirectory
            all[path + (isFolder ? "/" : "")] = Stamp(size: isFolder ? 0 : values[.size] as? Int ?? 0, date: isFolder ? .distantPast : values[.modificationDate] as? Date ?? .distantPast, isExecutable: !isFolder && (values[.posixPermissions] as? Int ?? 0) & 0o100 != 0)
        }
        return all
    }

    /// Riporta ciò che un programma ha cambiato nella copia.
    func absorb(_ folder: URL, before: [String: Stamp], transform: (Data) -> Data) throws {
        let after = Self.stamps(of: folder)
        func isCache(_ path: String) -> Bool { path.split(separator: "/").contains("__pycache__") }
        for path in before.keys.sorted() where after[path] == nil {
            let url = root.appendingPathComponent(path)
            if exists(url) { try remove(url) }
        }
        for path in after.keys.sorted() where before[path] != after[path] && !isCache(path) {
            let url = root.appendingPathComponent(path)
            if path.hasSuffix("/") { _ = try makeFolder(url, parents: true); continue }
            let source = folder.appendingPathComponent(path)
            guard ProjectPaths.isInside(source, root: folder), let data = try? Data(contentsOf: source) else { throw ShellUnsupported(detail: "un collegamento creato da Python (\(path))") }
            guard try write(transform(data), to: url) else { throw ShellUnsupported(detail: "\(path), che Python ha creato") }
            try setExecutable(url, after[path]!.isExecutable)
        }
    }
}
