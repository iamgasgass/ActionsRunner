import Foundation

/// Che cosa contiene un file scelto a mano: una preparazione intera oppure dei framework già compilati.
public enum ImportedContent: Equatable, Sendable {
    case preparation(URL)
    case binaries([Binary])

    public struct Binary: Equatable, Sendable {
        public let url: URL
        /// Il nome con cui il progetto lo cerca (`Motore.xcframework`); vuoto se il file scelto ne contiene solo l'interno.
        public let name: String
    }

    private static let kinds: Set<String> = ["xcframework", "framework", "a", "dylib"]

    /// Cerca a qualunque profondità, anche dentro altri zip: GitHub mette in uno zip ciò che spesso lo è già.
    /// - name: il nome del file scelto, senza `.zip`.
    /// - scratch: una cartella in cui estrarre gli zip interni; deve restare finché il risultato non è stato installato.
    public static func find(in folder: URL, name: String, scratch: URL, unzip: (URL, URL) throws -> Void) throws -> ImportedContent {
        try find(in: folder, name: name, scratch: scratch, depth: 0, unzip: unzip) ?? .binaries([])
    }

    private static func find(in folder: URL, name: String, scratch: URL, depth: Int, unzip: (URL, URL) throws -> Void) throws -> ImportedContent? {
        if PreparedStore.isPreparation(folder) { return .preparation(folder) }
        // È stato scelto il framework stesso, non una cartella che lo contiene.
        if ["xcframework", "framework"].contains(folder.pathExtension.lowercased()) { return .binaries([.init(url: folder, name: folder.lastPathComponent)]) }
        if isInsideOfXCFramework(folder) { return .binaries([.init(url: folder, name: (name as NSString).pathExtension.lowercased() == "xcframework" ? name : "")]) }
        // `__MACOSX` contiene solo gli attributi dei file, con gli stessi nomi.
        let items = FileTree.items(in: folder, root: folder) { !$0.hasPrefix("__MACOSX") }.map(\.1)
        if let manifest = items.first(where: { $0.lastPathComponent == "manifest.json" && isPreparation($0.deletingLastPathComponent()) }) {
            return .preparation(manifest.deletingLastPathComponent())
        }
        let found = items.filter { kinds.contains($0.pathExtension.lowercased()) }.sorted { $0.pathComponents.count < $1.pathComponents.count }
        if !found.isEmpty { return .binaries(found.map { .init(url: $0, name: $0.lastPathComponent) }) }
        guard depth < 3 else { return nil }
        var all: [Binary] = []
        for (index, zip) in items.filter({ $0.pathExtension.lowercased() == "zip" }).prefix(20).enumerated() {
            let inner = scratch.appendingPathComponent("\(depth)-\(index)", isDirectory: true)
            try unzip(zip, inner)
            switch try find(in: inner, name: zip.deletingPathExtension().lastPathComponent, scratch: inner.appendingPathExtension("zip"), depth: depth + 1, unzip: unzip) {
            case .preparation(let url)?: return .preparation(url)
            case .binaries(let more)?: all += more
            case nil: continue
            }
        }
        return all.isEmpty ? nil : .binaries(all)
    }

    private static func isInsideOfXCFramework(_ folder: URL) -> Bool {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("Info.plist")) else { return false }
        return ((try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any])?["AvailableLibraries"] != nil
    }

    /// Un `manifest.json` qualunque non è una preparazione.
    private static func isPreparation(_ folder: URL) -> Bool { PreparedStore(folder: folder).manifest != nil }
}

extension BinaryStore {
    /// Installa, tra i framework trovati, quelli che servono al progetto.
    /// - used: i nomi che il progetto usa e non contiene, anche se sono già stati importati: così si possono aggiornare.
    /// - Returns: i nomi installati.
    @discardableResult
    public func install(_ found: [ImportedContent.Binary], for used: [String]) throws -> [String] {
        guard !found.isEmpty else { throw OnDeviceError("Nel file scelto non ci sono framework (.xcframework, .framework, .a, .dylib) né una preparazione di ActionsRunner.") }
        let names = found.map(\.name).filter { !$0.isEmpty }.joined(separator: ", ")
        guard !used.isEmpty else { throw OnDeviceError("Il progetto non ha bisogno di framework esterni, oppure li contiene già: \(names.isEmpty ? "quello del file" : names) non serve.") }
        var chosen = used.compactMap { name in found.first { $0.name.lowercased() == name.lowercased() }.map { (name, $0.url) } }
        // Zippato il contenuto invece della cartella, il nome si perde: va bene se il progetto ne usa uno solo.
        let xcframeworks = used.filter { $0.lowercased().hasSuffix(".xcframework") }
        if chosen.isEmpty, found.count == 1, found[0].name.isEmpty, xcframeworks.count == 1 { chosen = [(xcframeworks[0], found[0].url)] }
        guard !chosen.isEmpty else {
            throw OnDeviceError("Il file contiene \(names.isEmpty ? "un xcframework senza nome" : names), ma il progetto usa \(used.joined(separator: ", ")).")
        }
        for (name, url) in chosen { try install(url, as: name) }
        return chosen.map(\.0)
    }
}
