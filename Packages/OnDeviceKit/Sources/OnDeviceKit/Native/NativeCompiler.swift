import Foundation

/// Compila i sorgenti C, C++, Objective-C e assembly di un modulo, più file insieme, rifacendo solo quelli cambiati.
struct NativeCompiler {
    struct Failure: Error { let exitCode: Int32; let log: String }

    let tools: ToolRunner
    let env: BuildEnvironment
    /// Dove mettere oggetti e note.
    let folder: URL
    /// Altri valori da cui dipende il risultato, come le chiavi dei moduli importati.
    let salt: [String]
    var progress: (_ done: Int, _ total: Int) -> Void = { _, _ in }

    /// Quanti file dare al compilatore a ogni chiamata, per ogni thread: tra una e l'altra si può annullare.
    private static let batch = 6

    struct Output { var objects: [URL] = []; var compiled = 0; var log = ""; var usesCxx = false; var usesObjectiveC = false }

    private struct Unit {
        let source: URL, language: NativeLanguage, object: URL, arguments: [String]
        var dependencies: URL { object.appendingPathExtension("d") }
        var note: URL { object.appendingPathExtension("key") }
    }

    func compile(_ sources: [URL], options: ClangOptions) throws -> Output {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let units = sources.compactMap { source -> Unit? in
            guard let language = NativeLanguage(source) else { return nil }
            let object = folder.appendingPathComponent("\(source.lastPathComponent)-\(SourceDigest.compute(files: [], salt: [source.path]).prefix(8)).o")
            return Unit(source: source, language: language, object: object,
                        arguments: BuildArgs.clang(source: source, language: language, options: options, env: env, object: object.path, dependencies: object.appendingPathExtension("d").path))
        }
        var output = Output(objects: units.map(\.object), usesCxx: units.contains { $0.language.isCxx }, usesObjectiveC: units.contains { $0.language.isObjectiveC })
        // Gli oggetti di file tolti dal progetto.
        let expected = Set(units.flatMap { [$0.object, $0.dependencies, $0.note] }.map(\.lastPathComponent))
        for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] where !expected.contains(name) { try? fm.removeItem(at: folder.appendingPathComponent(name)) }

        var digests: [String: String] = [:]
        let pending = units.filter { !isCurrent($0, &digests) }
        var done = 0
        while done < pending.count {
            try Task.checkCancellation()
            progress(done, pending.count)
            let units = Array(pending[done..<min(pending.count, done + Self.batch * tools.threads)])
            for unit in units { for file in [unit.note, unit.object] { try? fm.removeItem(at: file) } }
            let results = try run(units)
            for (unit, result) in zip(units, results) {
                output.log += result.log
                guard result.succeeded else { continue }
                try fingerprint(unit, &digests).map { try Data($0.utf8).write(to: unit.note) }
            }
            if let failed = results.first(where: { !$0.succeeded }) {
                throw Failure(exitCode: failed.exitCode, log: results.filter { !$0.succeeded }.map(\.log).joined())
            }
            done += units.count
        }
        output.compiled = pending.count
        return output
    }

    private func run(_ units: [Unit]) throws -> [ToolResult] {
        // Il clang incluso non ha l'assemblatore a sé: il testo, già passato dal preprocessore, si compila dentro a un file C.
        let assembly = units.filter { $0.language == .assembly }
        var failed: [URL: ToolResult] = [:]
        if !assembly.isEmpty {
            func text(_ unit: Unit) -> URL { unit.object.appendingPathExtension("i") }
            let results = tools.clang(assembly.map { unit in
                unit.arguments.filter { $0 != "-c" }.map { $0 == unit.object.path ? text(unit).path : $0 } + ["-E", "-P"]
            }, label: "asm")
            for (unit, result) in zip(assembly, results) {
                guard result.succeeded, let source = try? String(contentsOf: text(unit), encoding: .utf8) else { failed[unit.source] = result; continue }
                try Self.wrap(source).write(to: unit.object.appendingPathExtension("c"), atomically: true, encoding: .utf8)
            }
        }
        let ready = units.filter { failed[$0.source] == nil }
        let results = tools.clang(ready.map { unit in
            unit.language == .assembly ? BuildArgs.assembled(unit.object.path + ".c", env: env, object: unit.object.path) : unit.arguments
        }, label: ready.first?.source.lastPathComponent ?? "clang")
        for unit in assembly { for ext in ["i", "c"] { try? FileManager.default.removeItem(at: unit.object.appendingPathExtension(ext)) } }
        var next = results.makeIterator()
        return units.map { failed[$0.source] ?? next.next()! }
    }

    /// `testo` come assembly a livello di file.
    static func wrap(_ text: String) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true).map { line -> String in
            var out = "\""
            for scalar in line.unicodeScalars {
                switch scalar {
                case "\"", "\\": out += "\\"; out.unicodeScalars.append(scalar)
                case "\t": out += "\\t"
                case "\r": continue
                default: out.unicodeScalars.append(scalar)
                }
            }
            return out + "\\n\""
        }
        return "__asm__(\n\(lines.isEmpty ? "\"\"" : lines.joined(separator: "\n"))\n);\n"
    }

    // MARK: Cosa è cambiato

    private func isCurrent(_ unit: Unit, _ digests: inout [String: String]) -> Bool {
        guard FileManager.default.fileExists(atPath: unit.object.path), let note = try? String(contentsOf: unit.note, encoding: .utf8) else { return false }
        return fingerprint(unit, &digests) == note
    }

    /// Argomenti e contenuto del sorgente e degli header del progetto che include, secondo l'ultima compilazione.
    private func fingerprint(_ unit: Unit, _ digests: inout [String: String]) -> String? {
        guard let rule = try? String(contentsOf: unit.dependencies, encoding: .utf8) else { return nil }
        var parts = unit.arguments + salt + [env.compilerID]
        for path in Set(Self.dependencies(rule) + [unit.source.path]).sorted() {
            if digests[path] == nil {
                guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
                digests[path] = SourceDigest.compute(files: [("", data)], salt: [])
            }
            parts += [path, digests[path]!]
        }
        return SourceDigest.compute(files: [], salt: parts)
    }

    /// I file elencati in una regola di `make`: `oggetto: a.c b.h \`.
    static func dependencies(_ rule: String) -> [String] {
        guard let colon = rule.range(of: ": ") else { return [] }
        var files: [String] = [], current = "", iterator = rule[colon.upperBound...].makeIterator()
        func flush() { if !current.isEmpty { files.append(current); current = "" } }
        while let c = iterator.next() {
            switch c {
            case "\\":
                guard let next = iterator.next() else { break }
                if next == " " || next == "#" { current.append(next) } else if next.isNewline { flush() } else { current.append(c); current.append(next) }
            case "$": if let next = iterator.next() { current.append(next) }
            case _ where c.isWhitespace: flush()
            default: current.append(c)
            }
        }
        flush()
        return files
    }
}
