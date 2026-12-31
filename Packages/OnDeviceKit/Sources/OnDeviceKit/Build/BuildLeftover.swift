import Foundation

/// File che il motore tiene da parte per non rifarli e che, se sono rovinati, fanno fallire sempre la stessa compilazione. Rimuoverli è sempre
/// sicuro: si ricreano o si riscaricano. I file del progetto non ci finiscono mai.
public struct BuildLeftover: Equatable, Sendable, Identifiable {
    public let title: String
    /// Che cosa succede dopo averli tolti.
    public let detail: String
    /// Riguarda proprio ciò che non si è compilato.
    public let isSuspect: Bool
    let urls: [URL]
    public var id: String { title }

    init(_ title: String, _ detail: String, isSuspect: Bool = true, _ urls: [URL]) {
        self.title = title; self.detail = detail; self.isSuspect = isSuspect
        self.urls = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Quando non si sa che cosa sia rovinato, per esempio perché l'app si è chiusa.
    public static func everything(of workID: String, in folders: BuildFolders) -> BuildLeftover {
        .init("Tutti i file intermedi di questo progetto", "La prossima compilazione riparte da zero.", isSuspect: false, [folders.work(workID)])
    }

    /// Falso quando non c'è niente da togliere.
    public var exists: Bool { urls.contains { FileManager.default.fileExists(atPath: $0.path) } }

    public var bytes: Int64 {
        urls.reduce(0) { total, url in
            guard ProjectPaths.isDirectory(url) else { return total + Self.size(url) }
            let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey], options: [])
            return total + (files?.reduce(Int64(0)) { $0 + (($1 as? URL).map(Self.size) ?? 0) } ?? 0)
        }
    }
    private static func size(_ url: URL) -> Int64 {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), values.isRegularFile == true else { return 0 }
        return Int64(values.fileSize ?? 0)
    }

    /// Da chiamare solo quando nessuna compilazione è in corso.
    public func remove() throws {
        let fm = FileManager.default
        for url in urls where fm.fileExists(atPath: url.path) {
            // Prima cambia nome: se l'app si chiude a metà non resta una cartella piena solo in parte, che passerebbe per buona.
            let away = url.deletingLastPathComponent().appendingPathComponent(".tolto-\(UUID().uuidString)")
            do { try fm.moveItem(at: url, to: away); try fm.removeItem(at: away) } catch { if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) } }
        }
    }

    // MARK: Rust

    /// Ciò che può essere rovinato quando lo script di un framework in Rust non riesce.
    /// - copy: la copia del progetto in cui lavora cargo; home: dove cargo tiene i pacchetti scaricati; standard: la libreria standard.
    static func rust(script: String, crate: (name: String, version: String?)?, work: URL, copy: URL, home: URL?, standard: URL?, isStandardDamaged: Bool) -> [BuildLeftover] {
        var list: [BuildLeftover] = []
        if let crate {
            list.append(.init("\(crate.name)\(crate.version.map { " \($0)" } ?? "")", "Solo questo pacchetto: si riscarica e si ricompila.", files(of: crate, copy: copy, home: home)))
        }
        if isStandardDamaged, let standard { list.append(.init("Libreria standard di Rust", "Si estrae di nuovo dall'app.", [standard])) }
        list.append(.init("Tutto ciò che \((script as NSString).lastPathComponent) ha compilato", "Riparte da zero: la prossima volta richiede più tempo.", isSuspect: crate == nil && !isStandardDamaged, [work]))
        if let home { list.append(.init("Pacchetti scaricati da cargo", "Si riscaricano: serve Internet.", isSuspect: false, ["registry", "git"].map { home.appendingPathComponent($0, isDirectory: true) })) }
        return list.filter(\.exists)
    }

    /// I file compilati e quelli scaricati di un pacchetto di cargo.
    private static func files(of crate: (name: String, version: String?), copy: URL, home: URL?) -> [URL] {
        let fm = FileManager.default, library = crate.name.replacingOccurrences(of: "-", with: "_")
        func items(_ folder: URL) -> [URL] { (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] }
        var found: [URL] = []
        // `target`, `target/release`, `target/aarch64-apple-ios/release`: il segno di una cartella di compilazione è una di queste.
        func search(_ folder: URL, _ depth: Int) {
            for item in items(folder) where ProjectPaths.isDirectory(item) {
                switch item.lastPathComponent {
                case "build", ".fingerprint": found += items(item).filter { $0.lastPathComponent == crate.name || isVersion($0.lastPathComponent, of: crate.name) }
                case "deps": found += items(item).filter { file in [library, "lib" + library].contains { isVersion(file.deletingPathExtension().lastPathComponent, of: $0) } }
                default: if depth > 0 { search(item, depth - 1) }
                }
            }
        }
        func targets(_ folder: URL, _ depth: Int) {
            if fm.fileExists(atPath: folder.appendingPathComponent("CACHEDIR.TAG").path) { search(folder, 2) } else if depth > 0 {
                for item in items(folder) where (try? fm.attributesOfItem(atPath: item.path)[.type] as? FileAttributeType) == .typeDirectory { targets(item, depth - 1) }
            }
        }
        targets(copy, 6)
        if let home, let version = crate.version {
            for (kind, name) in [("src", "\(crate.name)-\(version)"), ("cache", "\(crate.name)-\(version).crate")] {
                found += items(home.appendingPathComponent("registry/\(kind)", isDirectory: true)).map { $0.appendingPathComponent(name) }
            }
        }
        return found
    }

    /// `nome-0123456789abcdef`, ma non `nome-altro-0123456789abcdef`.
    private static func isVersion(_ file: String, of name: String) -> Bool { file.hasPrefix(name + "-") && file.dropFirst(name.count + 1).allSatisfy(\.isHexDigit) }
}
