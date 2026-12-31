import Foundation

/// L'ultimo IPA creato per un'app: si può condividere e installare anche dopo aver chiuso ActionsRunner.
public struct BuiltApp: Codable, Equatable, Identifiable, Sendable {
    /// Il target da cui viene.
    public let target: String
    public let fileName: String
    public let displayName: String
    /// Assenti se di questa compilazione è rimasto solo il log.
    public var version: String?, bundleIdentifier: String?, configuration: String?
    public let date: Date
    public let size: Int64
    public var id: String { fileName }
}

/// Gli IPA creati da un progetto. I file stanno in una cartella comune, che si vede anche nell'app File: chi usa l'iPhone li può
/// cancellare o sostituire, e un altro progetto può crearne uno con lo stesso nome. Si propone solo quello che è ancora il suo.
public struct BuiltAppStore: Sendable {
    /// L'elenco del progetto.
    let file: URL
    /// Dove sono gli IPA.
    let folder: URL

    public init(file: URL, folder: URL) {
        self.file = file
        self.folder = folder
    }

    public func url(of app: BuiltApp) -> URL { folder.appendingPathComponent(app.fileName) }

    /// Quelli ancora presenti, dal più recente.
    public func apps() -> [BuiltApp] {
        saved().filter { app in
            guard let now = facts(app.fileName) else { return false }
            return now.size == app.size && abs(now.date.timeIntervalSince(app.date)) < 1
        }.sorted { $0.date > $1.date }
    }

    public func add(_ output: BuildOutput, target: String, configuration: String) {
        let name = output.ipa.lastPathComponent
        guard let now = facts(name) else { return }
        save(BuiltApp(target: target, fileName: name, displayName: output.displayName, version: output.version, bundleIdentifier: output.bundleIdentifier, configuration: configuration, date: now.date, size: now.size))
    }

    /// Le versioni precedenti di ActionsRunner scrivevano solo il log: se l'ultima compilazione è riuscita, dice qual è l'IPA.
    public func recover(from log: URL) {
        guard !FileManager.default.fileExists(atPath: file.path), let end = attributes(log)?.date, let old = LogFile.read(log, last: 20), old.isFinished, old.lines.last?.hasSuffix(": riuscita") == true,
              let name = old.lines.last(where: { $0.hasPrefix("Creato ") && $0.hasSuffix(".ipa") }).map({ String($0.dropFirst(7)) }), AssetName.isPlainName(name), let now = facts(name),
              // L'IPA è l'ultima cosa che si scrive prima della fine del log.
              (-2...120).contains(end.timeIntervalSince(now.date)) else { return }
        let target = String(name.dropLast(4))
        save(BuiltApp(target: target, fileName: name, displayName: target, date: now.date, size: now.size))
    }

    private func saved() -> [BuiltApp] { (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([BuiltApp].self, from: $0) }?.filter { AssetName.isPlainName($0.fileName) } ?? [] }

    private func save(_ app: BuiltApp) {
        // Se non si riesce a scrivere si perde solo la scorciatoia: l'IPA c'è.
        let all = saved().filter { $0.fileName != app.fileName } + [app]
        if let data = try? JSONEncoder().encode(all) { try? data.write(to: file, options: .atomic) }
    }

    private func facts(_ name: String) -> (date: Date, size: Int64)? { attributes(folder.appendingPathComponent(name)).flatMap { $0.size > 0 ? $0 : nil } }

    private func attributes(_ url: URL) -> (date: Date, size: Int64)? {
        guard let all = try? FileManager.default.attributesOfItem(atPath: url.path), all[.type] as? FileAttributeType == .typeRegular,
              let date = all[.modificationDate] as? Date, let size = (all[.size] as? NSNumber)?.int64Value else { return nil }
        return (date, size)
    }
}
