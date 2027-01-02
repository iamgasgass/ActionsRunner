import Foundation

/// I file che uno script vede. Ciò che scrive nel progetto finisce in una cartella a parte: i sorgenti dell'utente non cambiano.
final class ShellFiles {
    let root: URL
    /// Le modifiche ai file del progetto, con gli stessi percorsi relativi.
    let shadow: URL
    /// File preparati su GitHub, che il progetto non ha.
    private let overlay: URL?
    /// Cartelle della compilazione, dove si scrive davvero.
    var writable: [URL]
    /// Sta al posto di `/tmp`.
    private let temporary: URL
    /// File del progetto cancellati, come percorsi relativi.
    private(set) var removed = Set<String>()
    /// Variabili usate senza un valore.
    var undefined = Set<String>()
    /// Comandi che non cambiano l'app, saltati.
    var skipped = Set<String>()
    /// I comandi con cui il workflow installa pacchetti di Python.
    var pythonSteps: [String] = []
    /// `cargo` e `rustup`, quando lo script crea una libreria in Rust.
    var rust: RustCommands?
    /// `clang`, `ar`, `libtool`… quando si lavora su una copia del progetto: leggono e scrivono i file dove sono davvero.
    var compiler: CompilerCommands?
    /// I sistemi per cui cargo non ha compilato, e i file che ne sarebbero derivati.
    var skippedTargets = Set<String>(), skippedOutputs = Set<String>()
    private let fm = FileManager.default

    init(root: URL, shadow: URL, overlay: URL? = nil, writable: [URL], temporary: URL) { self.root = root; self.shadow = shadow; self.overlay = overlay; self.writable = writable; self.temporary = temporary }

    /// Una vista su una copia del progetto, dove si scrive davvero.
    convenience init(copyOf other: ShellFiles, at copy: URL) {
        self.init(root: copy, shadow: other.shadow, writable: [copy] + other.writable, temporary: other.temporary)
        isDirect = true
    }
    var temporaryFolder: URL { temporary }
    /// Vero dentro a un programma Python: chi viene avviato da lì lavora sulla stessa copia e sullo stesso thread.
    private(set) var isDirect = false
    /// Vero per i plugin: leggono i file dove sono e scrivono solo nella loro cartella, quindi ai programmi non serve una copia.
    var isInPlace = false
    /// Altre cartelle che si possono leggere, come quelle degli strumenti di un plugin.
    var readable: [URL] = []

    private enum Place { case project(String), direct(URL), outside }

    private func place(_ url: URL) -> Place {
        var path = ProjectPaths.canonical(url)
        if path == "/tmp" || path.hasPrefix("/tmp/"), !([root, temporary] + writable).contains(where: { ProjectPaths.canonical($0).hasPrefix("/tmp/") && path.hasPrefix(ProjectPaths.canonical($0)) }) {
            path = ProjectPaths.canonical(temporary) + path.dropFirst(4)
        }
        for folder in writable + [temporary] {
            let base = ProjectPaths.canonical(folder)
            if path == base || path.hasPrefix(base + "/") { let url = URL(fileURLWithPath: path); return ProjectPaths.isInside(url, root: folder) ? .direct(url) : .outside }
        }
        let base = ProjectPaths.canonical(root)
        if path == base { return .project("") }
        return path.hasPrefix(base + "/") ? .project(String(path.dropFirst(base.count + 1))) : .outside
    }

    private func isRemoved(_ path: String) -> Bool {
        guard !removed.isEmpty else { return false }
        var path = path[...]
        while true {
            if removed.contains(String(path)) { return true }
            guard let slash = path.lastIndex(of: "/") else { return false }
            path = path[..<slash]
        }
    }

    /// Le versioni di un file del progetto, dalla più recente.
    private func versions(_ path: String) -> [URL] {
        let changed = path.isEmpty ? shadow : shadow.appendingPathComponent(path)
        var all = fm.fileExists(atPath: changed.path) ? [changed] : []
        guard !isRemoved(path) else { return all }
        for base in [root, overlay].compactMap({ $0 }) {
            let url = path.isEmpty ? base : base.appendingPathComponent(path)
            if fm.fileExists(atPath: url.path), ProjectPaths.isInside(url, root: base) { all.append(url) }
        }
        return all
    }

    /// Dove si trova davvero un file, se c'è.
    func locate(_ url: URL) -> URL? {
        switch place(url) {
        case .project(let path): versions(path).first
        case .direct(let url): fm.fileExists(atPath: url.path) ? url : nil
        case .outside: readable(url)
        }
    }

    private func readable(_ url: URL) -> URL? {
        readable.contains { ProjectPaths.isInside(url, root: $0) } && fm.fileExists(atPath: url.path) ? url : nil
    }

    func exists(_ url: URL) -> Bool { locate(url) != nil }
    func isFolder(_ url: URL) -> Bool { locate(url).map(ProjectPaths.isDirectory) ?? false }
    func isExecutable(_ url: URL) -> Bool { locate(url).map { fm.isExecutableFile(atPath: $0.path) } ?? false }
    func isLink(_ url: URL) -> Bool { locate(url).map { (try? fm.destinationOfSymbolicLink(atPath: $0.path)) != nil } ?? false }
    func date(_ url: URL) -> Date? { locate(url).flatMap { (try? fm.attributesOfItem(atPath: $0.path))?[.modificationDate] as? Date } }
    func read(_ url: URL) -> Data? { locate(url).flatMap { ProjectPaths.isDirectory($0) ? nil : try? Data(contentsOf: $0) } }

    /// I nomi in una cartella, compresi quelli nascosti.
    func list(_ url: URL) -> [String] {
        switch place(url) {
        case .direct(let url): return ((try? fm.contentsOfDirectory(atPath: url.path)) ?? []).sorted()
        case .outside: return readable(url).flatMap { try? fm.contentsOfDirectory(atPath: $0.path) }?.sorted() ?? []
        case .project(let path):
            guard let first = versions(path).first, ProjectPaths.isDirectory(first) else { return [] }
            var names = Set<String>()
            for folder in versions(path) {
                for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] where folder.path.hasPrefix(shadow.path) || !isRemoved(path.isEmpty ? name : "\(path)/\(name)") { names.insert(name) }
            }
            return names.sorted()
        }
    }

    // MARK: Scrittura

    /// Dove scrivere un file, con la cartella che lo contiene già pronta; nil se la cartella non esiste.
    private func target(_ url: URL) throws -> URL? {
        if case .outside = place(url) { throw ShellUnsupported(detail: "una scrittura fuori dal progetto (\(url.path))") }
        guard isFolder(url.deletingLastPathComponent()) else { return nil }
        switch place(url) {
        case .direct(let url): return url
        case .outside: return nil
        case .project(let path):
            guard !path.isEmpty, path != ".git", !path.hasPrefix(".git/") else { throw ShellUnsupported(detail: "una modifica al repository") }
            let target = shadow.appendingPathComponent(path)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            return target
        }
    }

    func write(_ data: Data, to url: URL) throws -> Bool {
        guard !isFolder(url), let target = try target(url) else { return false }
        let mode = locate(url).flatMap { (try? fm.attributesOfItem(atPath: $0.path))?[.posixPermissions] }
        try data.write(to: target)
        if let mode { try? fm.setAttributes([.posixPermissions: mode], ofItemAtPath: target.path) }
        return true
    }

    func makeFolder(_ url: URL, parents: Bool) throws -> Bool {
        if isFolder(url) { return parents }
        if parents, !isFolder(url.deletingLastPathComponent()), url.path != "/" {
            if case .outside = place(url) { throw ShellUnsupported(detail: "una scrittura fuori dal progetto (\(url.path))") }
            guard try makeFolder(url.deletingLastPathComponent(), parents: true) else { return false }
        }
        guard !exists(url), let target = try target(url) else { return false }
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        return true
    }

    func remove(_ url: URL) throws {
        switch place(url) {
        case .outside: throw ShellUnsupported(detail: "una modifica fuori dal progetto (\(url.path))")
        case .direct(let url): if fm.fileExists(atPath: url.path) || (try? fm.destinationOfSymbolicLink(atPath: url.path)) != nil { try fm.removeItem(at: url) }
        case .project(let path):
            guard !path.isEmpty, path != ".git", !path.hasPrefix(".git/") else { throw ShellUnsupported(detail: "una modifica al repository") }
            let changed = shadow.appendingPathComponent(path)
            if fm.fileExists(atPath: changed.path) { try fm.removeItem(at: changed) }
            if !versions(path).isEmpty { removed.insert(path) }
        }
    }

    /// Copia un file o una cartella intera. I file già presenti nella cartella di arrivo restano.
    /// - isNew: con la data di adesso, come fa `cp`: `make` e `find -newer` guardano quella.
    func copy(_ from: URL, to: URL, isNew: Bool = false) throws -> Bool {
        guard let source = locate(from) else { return false }
        if ProjectPaths.isDirectory(source) {
            let names = list(from)
            guard try makeFolder(to, parents: false) || isFolder(to) else { return false }
            for name in names { guard try copy(from.appendingPathComponent(name), to: to.appendingPathComponent(name), isNew: isNew) else { return false } }
            return true
        }
        guard !isFolder(to), let target = try target(to) else { return false }
        if target.path == source.path { return true }
        let temporary = target.deletingLastPathComponent().appendingPathComponent(".copia-\(UUID().uuidString)")
        try fm.copyItem(at: source.resolvingSymlinksInPath(), to: temporary)
        if isNew { try fm.setAttributes([.modificationDate: Date()], ofItemAtPath: temporary.path) }
        if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
        try fm.moveItem(at: temporary, to: target)
        return true
    }

    func setExecutable(_ url: URL, _ isOn: Bool) throws {
        guard let source = locate(url), !ProjectPaths.isDirectory(source), fm.isExecutableFile(atPath: source.path) != isOn else { return }
        guard case .direct(let target) = place(url) else {
            guard let target = try target(url) else { return }
            if target.path != source.path { try fm.copyItem(at: source, to: target) }
            return try fm.setAttributes([.posixPermissions: isOn ? 0o755 : 0o644], ofItemAtPath: target.path)
        }
        try fm.setAttributes([.posixPermissions: isOn ? 0o755 : 0o644], ofItemAtPath: target.path)
    }

    // MARK: Nomi con *

    /// I percorsi che corrispondono, scritti come il modello (relativi se lo era).
    func glob(_ pattern: String, in folder: URL) -> [String] {
        let isAbsolute = pattern.hasPrefix("/"), parts = pattern.split(separator: "/").map(String.init)
        var found = [isAbsolute ? "/" : ""]
        for (index, part) in parts.enumerated() {
            let hasPattern = part.replacingOccurrences(of: #"\\."#, with: "", options: .regularExpression).contains { "*?[".contains($0) }
            var next: [String] = []
            let shape = hasPattern ? ShellPattern(part) : nil, plain = part.replacingOccurrences(of: #"\\(.)"#, with: "$1", options: .regularExpression)
            for base in found {
                let url = base.hasPrefix("/") ? URL(fileURLWithPath: base) : folder.appendingPathComponent(base)
                let names = shape.map { shape in list(base.isEmpty ? folder : url).filter { ($0.hasPrefix(".") == part.hasPrefix(".")) && shape.matches($0) } } ?? [plain]
                for name in names {
                    let path = base + name
                    let place = path.hasPrefix("/") ? URL(fileURLWithPath: path) : folder.appendingPathComponent(path)
                    // Le parti senza modelli iniziali possono stare sopra al progetto.
                    guard index < parts.count - 1 ? !hasPattern || isFolder(place) : exists(place) else { continue }
                    next.append(path + (index < parts.count - 1 || pattern.hasSuffix("/") ? "/" : ""))
                }
            }
            found = next
        }
        return found
    }

    // MARK: Annullamento

    /// Ricorda com'è adesso tutto ciò che uno script può cambiare.
    func snapshot(in folder: URL) throws -> () throws -> Void {
        try? fm.removeItem(at: folder)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let before = removed, places = [shadow] + writable
        for (index, place) in places.enumerated() where fm.fileExists(atPath: place.path) { try fm.copyItem(at: place, to: folder.appendingPathComponent("\(index)")) }
        return { [self] in
            removed = before
            for (index, place) in places.enumerated() {
                let saved = folder.appendingPathComponent("\(index)")
                if fm.fileExists(atPath: place.path) { try fm.removeItem(at: place) }
                if fm.fileExists(atPath: saved.path) { try fm.moveItem(at: saved, to: place) }
            }
        }
    }
}
