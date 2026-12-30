import Foundation

/// Crea un framework eseguendo lo script del progetto, come si farebbe su un Mac, su una copia che resta: la volta dopo si ricompila solo ciò che è cambiato.
struct RecipeRunner {
    let root: URL
    /// Dove restano la copia del progetto e i file intermedi.
    let work: URL
    let commands: CompilerCommands
    let report: ProjectBuilder.Report

    static func canRun(_ recipe: BinaryRecipe?) -> Bool { recipe?.usesRust == true && RustRuntime.isAvailable }
    static func key(_ recipe: BinaryRecipe) -> String { "ricetta:\(recipe.script)" }

    /// Restituisce il framework creato, dentro alla copia.
    /// - path: dove il progetto se lo aspetta, relativo alla radice.
    func run(_ recipe: BinaryRecipe, name: String, path: String) throws -> URL {
        let copy = work.appendingPathComponent("progetto", isDirectory: true), temporary = work.appendingPathComponent("tmp", isDirectory: true), fm = FileManager.default
        try? fm.removeItem(at: temporary)
        try fm.createDirectory(at: temporary, withIntermediateDirectories: true)
        try sync(to: copy)
        let expected = copy.appendingPathComponent(path)
        // Quello vecchio non deve passare per nuovo.
        try? fm.removeItem(at: expected)

        let files = ShellFiles(copyOf: ShellFiles(root: root, shadow: work.appendingPathComponent("modifiche", isDirectory: true), writable: [], temporary: temporary), at: copy)
        let report = report
        files.rust = RustCommands(commands: commands) { line in if !line.trimmingCharacters(in: .whitespaces).isEmpty { report(.log(line)) } }
        let script = copy.appendingPathComponent(recipe.script), output = ShellOutput()
        guard let text = try? String(contentsOf: script, encoding: .utf8) else { throw OnDeviceError("Non trovo \(recipe.script).") }
        var environment = ["HOME": "/Users/runner", "USER": "runner", "PATH": "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin", "SHELL": "/bin/bash", "TMPDIR": "/tmp/", "LANG": "en_US.UTF-8", "CI": "true"]
        environment.merge(recipe.environment) { $1 }
        let shell = ShellInterpreter(files: files, folder: copy, environment: environment)
        shell.isZsh = text.prefix { $0 != "\n" }.contains("zsh")
        shell.name = script.path
        func log() { let text = String(decoding: output.data.suffix(16 << 10), as: UTF8.self).trimmingCharacters(in: .newlines); if !text.isEmpty { report(.log(text)) } }
        let code: Int32
        do { code = try shell.run(try ShellParser.parse(text), streams: ShellStreams(input: ShellInput(), output: output, error: ShellOutput())) } catch let error as ShellUnsupported {
            log()
            throw OnDeviceError("\(recipe.script): qui non so eseguire \(error.detail).")
        }
        log()
        guard code == 0 else { throw OnDeviceError("\(recipe.script) è finito con l'errore \(code): il motivo è nel log.") }
        if fm.fileExists(atPath: expected.path) { return expected }
        // Alcuni script lo lasciano altrove, e un passaggio successivo lo sposta.
        guard let found = FileTree.items(in: copy, root: copy).first(where: { $0.1.lastPathComponent == name }) else { throw OnDeviceError("\(recipe.script) è finito senza errori, ma non ha creato \(name).") }
        return found.1
    }

    /// Porta nella copia i file cambiati e toglie quelli cancellati. Le date restano quelle vere: cargo le usa per capire che cosa ricompilare.
    private func sync(to copy: URL) throws {
        let fm = FileManager.default, note = work.appendingPathComponent("elenco")
        try fm.createDirectory(at: copy, withIntermediateDirectories: true)
        let files = FileTree.allFiles(in: root).filter { path, _ in !path.hasPrefix(".git/") }, names = Set(files.map(\.0))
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
