import Foundation

/// Fa trovare gli header del progetto ai sorgenti in C e Objective-C, al bridging header e a chi importa un framework interno.
///
/// Xcode crea header map e cartelle `.framework`; qui si fa lo stesso con collegamenti agli header veri, così un file incluso per
/// due strade resta un solo file.
struct ProjectHeaders {
    struct Library { let target: ProjectTarget; let headers: [URL] }

    private let folder: URL
    private let libraries: [Library]
    private let all: [URL]
    let isEmpty: Bool

    /// - targets: i framework interni usati, poi l'app.
    init(project: AppProject, targets: [ProjectTarget], folder: URL) {
        self.folder = folder
        libraries = targets.dropLast().compactMap { target in
            let headers = target.files.publicHeaders.isEmpty ? target.files.headers : target.files.publicHeaders
            return headers.isEmpty && target.files.native.isEmpty ? nil : Library(target: target, headers: headers)
        }
        all = [project.scripted, project.root, project.overlay].compactMap { $0 }.flatMap { root in FileTree.items(in: root, root: root) { !ProjectLoader.isSkipped($0) }.map(\.1) }
            .filter(NativeLanguage.isHeader)
        isEmpty = all.isEmpty && !targets.contains { !$0.files.native.isEmpty }
    }

    private var frameworks: URL { folder.appendingPathComponent("Frameworks", isDirectory: true) }
    private func framework(_ target: ProjectTarget) -> URL { frameworks.appendingPathComponent("\(target.productName).framework", isDirectory: true) }

    /// L'impronta di tutti gli header: chi li usa va ricompilato quando cambiano.
    func digest() -> String {
        isEmpty ? "" : SourceDigest.compute(files: all.map { ($0.path, (try? Data(contentsOf: $0)) ?? Data()) }, salt: [])
    }

    /// Crea le cartelle dei framework, ancora senza l'interfaccia Objective-C del codice Swift.
    func prepare() throws {
        let fm = FileManager.default
        try? fm.removeItem(at: folder)
        guard !isEmpty else { return }
        try fm.createDirectory(at: frameworks, withIntermediateDirectories: true)
        for library in libraries {
            let headers = framework(library.target).appendingPathComponent("Headers", isDirectory: true)
            try fm.createDirectory(at: headers, withIntermediateDirectories: true)
            for header in library.headers {
                let link = headers.appendingPathComponent(header.lastPathComponent)
                if (try? fm.attributesOfItem(atPath: link.path)) == nil { try fm.createSymbolicLink(at: link, withDestinationURL: header) }
            }
            try writeModuleMap(library, swiftHeader: nil)
        }
    }

    /// Aggiunge al framework l'header generato dal compilatore Swift.
    func add(swiftHeader: URL, of target: ProjectTarget) throws {
        guard let library = libraries.first(where: { $0.target.name == target.name }) else { return }
        let link = framework(target).appendingPathComponent("Headers/\(swiftHeader.lastPathComponent)")
        try? FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: swiftHeader)
        try writeModuleMap(library, swiftHeader: swiftHeader.lastPathComponent)
    }

    /// Il codice Swift vede gli header solo dal bridging header o dal modulo di un framework.
    func areVisible(to options: SwiftModuleOptions) -> Bool { !isEmpty && (options.bridgingHeader != nil || !libraries.isEmpty) }

    /// Vero se il codice Swift di `target` vede anche il suo Objective-C attraverso il modulo del framework.
    func hasUnderlyingModule(_ target: ProjectTarget) -> Bool { libraries.contains { $0.target.name == target.name && !$0.headers.isEmpty } }

    private func writeModuleMap(_ library: Library, swiftHeader: String?) throws {
        let target = library.target, module = target.moduleName, folder = framework(target).appendingPathComponent("Modules", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var text: String
        if let custom = target.settings["MODULEMAP_FILE"], !custom.isEmpty,
           let own = try? String(contentsOf: ClangOptions.url(custom, from: URL(fileURLWithPath: target.settings["SRCROOT"] ?? "/")), encoding: .utf8) {
            text = own
        } else {
            let umbrella = library.headers.contains { $0.lastPathComponent == "\(target.productName).h" }
            let contents = umbrella ? ["umbrella header \"\(target.productName).h\""] : library.headers.map { "header \"\($0.lastPathComponent)\"" }
            text = "framework module \(module) {\n" + contents.map { "  \($0)\n" }.joined() + "  export *\n" + (umbrella ? "  module * { export * }\n" : "") + "}\n"
        }
        if let swiftHeader { text += "\nmodule \(module).Swift {\n  header \"\(swiftHeader)\"\n  requires objc\n}\n" }
        let file = folder.appendingPathComponent("module.modulemap")
        if (try? String(contentsOf: file, encoding: .utf8)) != text { try text.write(to: file, atomically: true, encoding: .utf8) }
    }

    /// Argomenti di clang con cui `target` trova gli header. `generated`: la cartella con la sua interfaccia Objective-C;
    /// `system`: dove stanno gli header di sistema cercati per ultimi, che vengono comunque prima di quelli che il progetto non elenca.
    func searchArguments(for target: ProjectTarget, generated: URL?, system: [String]) throws -> [String] {
        guard !isEmpty else { return [] }
        var entries: [(name: String, path: String)] = target.files.headers.map { ($0.lastPathComponent, $0.path) }
        // Gli header di un altro framework si leggono dal suo modulo, o le stesse dichiarazioni arriverebbero due volte.
        for library in libraries where library.target.name != target.name {
            entries += library.headers.map { ($0.lastPathComponent, "\(library.target.productName)/\($0.lastPathComponent)") }
        }
        // `Modulo/X.h` verso un header non pubblico.
        for library in libraries {
            let shown = Set(library.headers)
            entries += library.target.files.headers.filter { !shown.contains($0) }.map { ("\(library.target.productName)/\($0.lastPathComponent)", $0.path) }
        }
        entries += target.files.headers.filter { header in !libraries.contains { $0.headers.contains(header) } }.map { ("\(target.productName)/\($0.lastPathComponent)", $0.path) }
        let map = folder.appendingPathComponent("\(target.moduleName).hmap")
        try HeaderMap.data(entries).write(to: map)
        // Gli altri header del repository valgono solo se non se ne trova uno altrove: la mappa non distingue le maiuscole, e il `String.h`
        // di una libreria prenderebbe il posto di `<string.h>`.
        let others = folder.appendingPathComponent("altri.hmap")
        try HeaderMap.data(all.map { ($0.lastPathComponent, $0.path) }).write(to: others)
        return ["-iquote", map.path, "-I", map.path] + system + ["-idirafter", others.path] + (generated.map { ["-I", $0.path] } ?? []) + ["-F", frameworks.path]
    }
}
