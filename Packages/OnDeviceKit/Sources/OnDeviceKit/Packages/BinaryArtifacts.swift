import CryptoKit
import Foundation

/// I framework già compilati che un pacchetto Swift indica con `binaryTarget`.
struct BinaryArtifacts: Sendable {
    /// Un archivio scaricato: la cartella è la sua impronta, quindi non può mai contenere altro.
    let root: URL
    let source: any PackageSource
    static let maxBytes = 1 << 30
    private static let maxExtracted = 3 << 30

    /// Il framework del target, scaricandolo se serve.
    func locate(_ target: PackageManifest.Target, package: URL, progress: () -> Void) async throws -> URL {
        if let path = target.path {
            let url = package.appendingPathComponent(path).standardizedFileURL
            guard ProjectPaths.isInside(url, root: package), FileManager.default.fileExists(atPath: url.path) else { throw OnDeviceError("\(target.name): manca \(path) nel pacchetto.") }
            return url.pathExtension.lowercased() == "zip" ? try unpack(url, name: target.name, digest: try Self.digest(of: url)) : url
        }
        guard let text = target.binaryURL, let url = URL(string: text), url.scheme?.lowercased() == "https", let checksum = target.checksum?.lowercased(),
              checksum.count == 64, checksum.allSatisfy(\.isHexDigit) else { throw OnDeviceError("\(target.name): l'indirizzo del framework binario non è valido.") }
        if let ready = existing(checksum, name: target.name) { return ready }
        progress()
        let fm = FileManager.default, scratch = root.appendingPathComponent(".tmp", isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        let file = scratch.appendingPathComponent(UUID().uuidString + ".zip")
        defer { try? fm.removeItem(at: file) }
        try await source.artifact(at: url, to: file)
        try Task.checkCancellation()
        guard try Self.digest(of: file) == checksum else { throw OnDeviceError("\(target.name): il file scaricato non corrisponde all'impronta scritta in Package.swift.") }
        return try unpack(file, name: target.name, digest: checksum)
    }

    private func existing(_ digest: String, name: String) -> URL? {
        let folder = root.appendingPathComponent(digest, isDirectory: true)
        return FileManager.default.fileExists(atPath: folder.appendingPathComponent(".complete").path) ? framework(in: folder, name: name) : nil
    }

    private func framework(in folder: URL, name: String) -> URL? {
        let found = Set(FileTree.allFiles(in: folder).compactMap { path, _ -> String? in
            let parts = path.split(separator: "/")
            return parts.firstIndex { $0.hasSuffix(".xcframework") || $0.hasSuffix(".artifactbundle") }.map { parts[...$0].joined(separator: "/") }
        }).sorted()
        return (found.first { ["\(name).xcframework", "\(name).artifactbundle"].contains(($0 as NSString).lastPathComponent) } ?? found.first).map { folder.appendingPathComponent($0, isDirectory: true) }
    }

    private func unpack(_ zip: URL, name: String, digest: String) throws -> URL {
        if let ready = existing(digest, name: name) { return ready }
        let fm = FileManager.default, folder = root.appendingPathComponent(digest, isDirectory: true)
        try? fm.removeItem(at: folder)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            let reader = try ZipReader(url: zip, limits: .init(maxEntries: 200_000, maxDirectoryBytes: 64 << 20))
            guard reader.entries.reduce(0, { $0 + $1.size }) <= Self.maxExtracted else { throw OnDeviceError("\(name): il framework binario è troppo grande.") }
            // Le parti per iPhone non hanno collegamenti simbolici: quelli delle versioni per Mac non servono.
            for entry in reader.entries where !entry.isDirectory && !entry.isSymlink {
                let target = folder.appendingPathComponent(entry.name).standardizedFileURL
                guard !entry.name.hasPrefix("/"), !entry.name.contains("\\"), !entry.name.contains("\0"), !entry.name.split(separator: "/").contains(".."), ProjectPaths.isInside(target, root: folder) else {
                    throw OnDeviceError("\(name): l'archivio contiene un percorso non sicuro.")
                }
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard fm.createFile(atPath: target.path, contents: nil) else { throw OnDeviceError("\(name): impossibile estrarre \(entry.name).") }
                let handle = try FileHandle(forWritingTo: target)
                defer { try? handle.close() }
                try reader.read(entry) { try handle.write(contentsOf: Data($0)) }
            }
            guard let result = framework(in: folder, name: name) else { throw OnDeviceError("\(name): l'archivio non contiene un xcframework né un artifactbundle.") }
            try Data().write(to: folder.appendingPathComponent(".complete"))
            return result
        } catch {
            try? fm.removeItem(at: folder)
            throw error is ZipReader.Failure ? OnDeviceError("\(name): l'archivio del framework binario non è leggibile.") : error
        }
    }

    /// I programmi contenuti in un `.artifactbundle`, nella versione per i Mac con processore Apple: iOS ha le stesse librerie di sistema.
    static func programs(in bundle: URL) throws -> [(name: String, file: URL)] {
        struct Info: Decodable {
            struct Variant: Decodable { let path: String; let supportedTriples: [String]? }
            struct Artifact: Decodable { let type: String; let variants: [Variant] }
            let artifacts: [String: Artifact]
        }
        guard let data = try? Data(contentsOf: bundle.appendingPathComponent("info.json")), let info = try? JSONDecoder().decode(Info.self, from: data) else {
            throw OnDeviceError("\(bundle.lastPathComponent): info.json non si legge.")
        }
        return try info.artifacts.sorted { $0.key < $1.key }.filter { $0.value.type == "executable" }.map { name, artifact in
            guard let variant = artifact.variants.first(where: { $0.supportedTriples?.contains { $0.hasPrefix("arm64-apple-macos") } ?? true }) else { throw OnDeviceError("\(name): il pacchetto non ha una versione per i processori Apple.") }
            let file = bundle.appendingPathComponent(variant.path).standardizedFileURL
            guard ProjectPaths.isInside(file, root: bundle), FileManager.default.fileExists(atPath: file.path) else { throw OnDeviceError("\(name): manca \(variant.path).") }
            return (name, file)
        }
    }

    static func digest(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let data = try handle.read(upToCount: 1 << 20), !data.isEmpty { hasher.update(data: data) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
