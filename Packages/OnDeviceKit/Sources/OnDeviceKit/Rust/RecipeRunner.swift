import Foundation

/// Crea un framework eseguendo lo script del progetto, come si farebbe su un Mac, su una copia che resta: la volta dopo si ricompila solo ciò che è cambiato.
struct RecipeRunner {
    let root: URL
    /// Dove restano la copia del progetto e i file intermedi.
    let work: URL
    let commands: CompilerCommands
    let report: ProjectBuilder.Report
    var cargo = CargoLog()
    /// La copia del progetto in cui lavora lo script.
    var copy: URL { work.appendingPathComponent("progetto", isDirectory: true) }

    static func canRun(_ recipe: BinaryRecipe?) -> Bool { recipe.map { $0.goal != nil || $0.usesRust && RustRuntime.isAvailable } ?? false }
    /// Da cambiare quando i programmi intermedi vanno rifatti, o quando il motore sa fare cose nuove: ciò che non era riuscito si riprova.
    private static let engine = "3"
    /// Per ricordare che non è riuscita: se cambiano i sorgenti o il motore si riprova.
    static let keyPrefix = "ricetta:"
    static func key(_ recipe: BinaryRecipe, in root: URL) -> String { "\(keyPrefix)\(recipe.script):\(engine):\(fingerprint(recipe, in: root))" }

    /// Cambia quando cambiano lo script o i pacchetti in Rust: le cartelle con un `Cargo.toml`, con tutto ciò che contengono.
    static func fingerprint(_ recipe: BinaryRecipe, in root: URL) -> String {
        let files = FileTree.allFiles(in: root).filter { !$0.0.hasPrefix(".git/") }
        // Di un Makefile non si sa quali file leggerà: contano tutti quelli che un compilatore può leggere.
        if recipe.goal != nil {
            let used = files.filter { path, url in path == recipe.script || ["c", "m", "mm", "cc", "cpp", "cxx", "s", "S"].contains(url.pathExtension) || ["h", "hpp", "hh", "inc", "def", "mk", "sh", "py"].contains(url.pathExtension) }
            return SourceDigest.compute(files: used.map { ($0.0, (try? Data(contentsOf: $0.1, options: .alwaysMapped)) ?? Data()) }, salt: ["ricetta make 1"])
        }
        let crates = files.map(\.0).filter { ($0 as NSString).lastPathComponent == "Cargo.toml" }.map { String($0.dropLast("Cargo.toml".count)) }
        let used = files.filter { path, _ in
            (path == recipe.script || crates.contains { path.hasPrefix($0) }) && !path.split(separator: "/").contains { $0 == "target" || $0 == ".DS_Store" || $0.hasSuffix(".xcframework") }
        }
        return SourceDigest.compute(files: used.map { ($0.0, (try? Data(contentsOf: $0.1, options: .alwaysMapped)) ?? Data()) }, salt: ["ricetta 1", RustToolchain.version])
    }

    static let environment = ["HOME": "/Users/runner", "USER": "runner", "PATH": "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin", "SHELL": "/bin/bash", "TMPDIR": "/tmp/", "LANG": "en_US.UTF-8", "CI": "true"]

    /// Crea una libreria con il Makefile del progetto. Si rifà solo ciò che è cambiato, come su un Mac.
    /// - prepared: file che il progetto non ha, come gli header di altre librerie.
    func make(_ recipe: BinaryRecipe, goal: String, prepared: [URL]) throws -> URL {
        let fm = FileManager.default, temporary = work.appendingPathComponent("tmp", isDirectory: true), top = ProjectPaths.canonical(root)
        try? fm.removeItem(at: temporary)
        try fm.createDirectory(at: temporary, withIntermediateDirectories: true)
        let folder = copy.appendingPathComponent(recipe.script).deletingLastPathComponent()
        let expected = (goal.hasPrefix(top + "/") ? copy.appendingPathComponent(String(goal.dropFirst(top.count + 1))) : folder.appendingPathComponent(goal)).standardizedFileURL
        // Ciò che si crea qui non va preso da com'era quando è stato preparato.
        let product = ProjectPaths.relative(expected, to: copy), extra = prepared.flatMap { FileTree.allFiles(in: $0) }.filter { $0.0 != product }
        // Un Makefile spesso non dice da quali header dipende un file, e non si accorge se cambiano le sue opzioni: in quei casi si riparte da zero.
        let shared = (FileTree.allFiles(in: root).filter { !$0.0.hasPrefix(".git/") } + extra).filter { path, url in
            ["h", "hpp", "hh", "hxx", "inc", "def", "mk"].contains(url.pathExtension) || MakeTool.fileNames.contains(url.lastPathComponent)
        }.sorted { $0.0 < $1.0 }
        let stamp = work.appendingPathComponent("motore"), state = SourceDigest.compute(files: shared.map { ($0.0, (try? Data(contentsOf: $0.1, options: .alwaysMapped)) ?? Data()) }, salt: [Self.engine, commands.env.compilerID, commands.env.sdkVersion])
        if (try? String(contentsOf: stamp, encoding: .utf8)) != state { try? fm.removeItem(at: copy); try state.write(to: stamp, atomically: true, encoding: .utf8) }
        try sync(to: copy, extra: extra)

        let files = ShellFiles(copyOf: ShellFiles(root: root, shadow: work.appendingPathComponent("modifiche", isDirectory: true), writable: [], temporary: temporary), at: copy)
        files.compiler = commands
        let output = ShellOutput(), problems = ShellOutput(), name = expected.lastPathComponent
        let shell = ShellInterpreter(files: files, folder: folder, environment: Self.environment), streams = ShellStreams(input: ShellInput(), output: output, error: problems)
        func log() { report(.log(String(decoding: (output.data + problems.data).suffix(32 << 10), as: UTF8.self).trimmingCharacters(in: .newlines))) }
        let code: Int32
        do { code = try shell.child(["make", goal.hasPrefix(top + "/") ? expected.path : goal], streams) } catch let error as ShellUnsupported { log(); throw OnDeviceError("qui non so eseguire \(error.detail)") }
        guard code == 0 else {
            log()
            let lines = String(decoding: problems.data, as: UTF8.self).split(separator: "\n").map(String.init)
            throw OnDeviceError((lines.first { $0.contains("error:") } ?? lines.last).map { LogText.short($0) } ?? "errore \(code)")
        }
        guard fm.fileExists(atPath: expected.path) else { throw OnDeviceError("make è finito senza errori, ma non ha creato \(name)") }
        return expected
    }

    /// Errori della connessione, non del progetto: riprovando può andare.
    struct Offline: Error {}
    private static func isAboutTheNetwork(_ log: String) -> Bool {
        ["Could not resolve host", "Couldn't resolve host", "network failure", "spurious network error", "Couldn't connect to server", "Timeout was reached", "failed to download from", "SSL connect error"].contains { log.localizedCaseInsensitiveContains($0) }
    }

    /// Restituisce il framework creato, dentro alla copia.
    /// - path: dove il progetto se lo aspetta, relativo alla radice.
    func run(_ recipe: BinaryRecipe, name: String, path: String) throws -> URL {
        let copy = copy, temporary = work.appendingPathComponent("tmp", isDirectory: true), fm = FileManager.default
        try? fm.removeItem(at: temporary)
        try fm.createDirectory(at: temporary, withIntermediateDirectories: true)
        // Ciò che ha collegato una versione diversa del motore cargo lo riuserebbe senza accorgersene.
        let stamp = work.appendingPathComponent("motore")
        if (try? String(contentsOf: stamp, encoding: .utf8)) != Self.engine { try? fm.removeItem(at: copy); try Self.engine.write(to: stamp, atomically: true, encoding: .utf8) }
        try sync(to: copy)
        let expected = copy.appendingPathComponent(path)
        // Quello vecchio non deve passare per nuovo.
        try? fm.removeItem(at: expected)

        let files = ShellFiles(copyOf: ShellFiles(root: root, shadow: work.appendingPathComponent("modifiche", isDirectory: true), writable: [], temporary: temporary), at: copy)
        let report = report, cargo = cargo
        files.rust = RustCommands(commands: commands) { line in cargo.take(line).forEach(report) }
        let script = copy.appendingPathComponent(recipe.script), output = ShellOutput(), problems = ShellOutput()
        guard let text = try? String(contentsOf: script, encoding: .utf8) else { throw OnDeviceError("Non trovo \(recipe.script).") }
        var environment = Self.environment
        environment.merge(recipe.environment) { $1 }
        let shell = ShellInterpreter(files: files, folder: copy, environment: environment)
        shell.isZsh = text.prefix { $0 != "\n" }.contains("zsh")
        shell.name = script.path
        func log() { let text = String(decoding: output.data.suffix(16 << 10), as: UTF8.self).trimmingCharacters(in: .newlines); if !text.isEmpty { report(.log(text)) } }
        let code: Int32
        do { code = try shell.run(try ShellParser.parse(text), streams: ShellStreams(input: ShellInput(), output: output, error: problems)) } catch let error as ShellUnsupported {
            log()
            throw OnDeviceError("\(recipe.script): qui non so eseguire \(error.detail).")
        }
        log()
        let messages = String(decoding: problems.data.suffix(8 << 10), as: UTF8.self)
        if code != 0, Self.isAboutTheNetwork(messages) { throw Offline() }
        guard code == 0 else {
            // Quelli di cargo si sono già visti: qui ci sono anche quelli dello script.
            let last = messages.split(separator: "\n").last.map(String.init)
            if let last { report(.log(last)) }
            let part = cargo.crate.map { " compilando \($0.name)\($0.version.map { " \($0)" } ?? "")" } ?? ""
            throw OnDeviceError("\((recipe.script as NSString).lastPathComponent) è finito con l'errore \(code)\(part)\((cargo.reason ?? last.map { LogText.short($0) }).map { ":\n\($0)" } ?? ".")")
        }
        if fm.fileExists(atPath: expected.path) { return expected }
        // Alcuni script lo lasciano altrove, e un passaggio successivo lo sposta.
        guard let found = FileTree.items(in: copy, root: copy).first(where: { $0.1.lastPathComponent == name }) else { throw OnDeviceError("\(recipe.script) è finito senza errori, ma non ha creato \(name).") }
        return found.1
    }

    /// Porta nella copia i file cambiati e toglie quelli cancellati. Le date restano quelle vere: cargo le usa per capire che cosa ricompilare.
    private func sync(to copy: URL, extra: [(String, URL)] = []) throws {
        let fm = FileManager.default, note = work.appendingPathComponent("elenco")
        try fm.createDirectory(at: copy, withIntermediateDirectories: true)
        let own = FileTree.allFiles(in: root).filter { path, _ in !path.hasPrefix(".git/") }, ownNames = Set(own.map(\.0)), files = own + extra.filter { !ownNames.contains($0.0) }, names = Set(files.map(\.0))
        let before = (try? String(contentsOf: note, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
        for path in before where !names.contains(path) { try? fm.removeItem(at: copy.appendingPathComponent(path)) }
        for (path, url) in files {
            let target = copy.appendingPathComponent(path), new = try fm.attributesOfItem(atPath: url.path), old = try? fm.attributesOfItem(atPath: target.path)
            let date = new[.modificationDate] as? Date ?? Date()
            if let old, old[.size] as? Int == new[.size] as? Int, abs((old[.modificationDate] as? Date ?? .distantPast).timeIntervalSince(date)) < 0.001 { continue }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: target)
            try fm.copyItem(at: url, to: target)
            if new[.type] as? FileAttributeType != .typeSymbolicLink { try fm.setAttributes([.modificationDate: date], ofItemAtPath: target.path) }
        }
        try names.sorted().joined(separator: "\n").write(to: note, atomically: true, encoding: .utf8)
    }
}
