// SPDX-License-Identifier: Apache-2.0
// Derivato da AgentKit 0.4.1 (Blackpaw Studio). Modificato: messaggi in italiano, vedi NOTICE.

import Foundation

public struct PackageExtraction: Equatable, Sendable {
    /// Commit id from the archive's global pax header, when there is one (GitHub's codeload writes it).
    public let commit: String?
    /// Entries that were not written: hard links, devices, fifos and the symlinks that lead out of the package or nowhere.
    public let skipped: [String]
}

/// Unpacks a `.tar.gz` package archive into a fresh directory, all or nothing.
public enum PackageArchive {
    /// Extracts to `.<name>.tmp-<uuid>` beside `destination`, then renames it into place (replacing any existing
    /// destination). A failure removes the temp directory and leaves `destination` untouched.
    public static func extract(archive: URL, to destination: URL, limits: PackageLimits = .standard) throws -> PackageExtraction {
        let fm = FileManager.default
        let attributes = try? fm.attributesOfItem(atPath: archive.path)
        guard let size = (attributes?[.size] as? NSNumber)?.intValue else { throw PackageArchiveError.io("l'archivio non c'è") }
        guard size <= limits.compressedBytes else { throw PackageArchiveError.tooLarge }
        let data: Data
        do { data = try Data(contentsOf: archive, options: .mappedIfSafe) } catch { throw PackageArchiveError.io(error.localizedDescription) }

        let parent = destination.deletingLastPathComponent()
        let temp = parent.appendingPathComponent(".\(destination.lastPathComponent).tmp-\(UUID().uuidString)")
        do {
            try fm.createDirectory(at: temp, withIntermediateDirectories: true)
            let writer = ExtractionSink(root: temp)
            let reader = TarReader(sink: writer, maxEntries: limits.entries)
            try GzipInflater.inflate(data, maxOutput: limits.extractedBytes) { try reader.feed($0) }
            try reader.finish()
            try writer.checkLayout()
            try writer.resolveLinks(maxEntries: limits.entries)
            if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
            try fm.moveItem(at: temp, to: destination)
            return PackageExtraction(commit: writer.commit, skipped: writer.skipped)
        } catch {
            try? fm.removeItem(at: temp)
            if let error = error as? PackageArchiveError { throw error }
            throw PackageArchiveError.io(error.localizedDescription)
        }
    }
}

/// Writes entries below `root`, stripping the single top-level folder and refusing any path that could leave `root`.
private final class ExtractionSink: TarSink {
    private let root: URL
    private var topLevel: String?
    private var handle: FileHandle?
    private(set) var commit: String?
    private(set) var skipped: [String] = []
    private var wroteAnything = false
    private var links: [(path: String, target: String)] = []

    init(root: URL) { self.root = root }

    func globalComment(_ comment: String) {
        let trimmed = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count >= 7, trimmed.allSatisfy(\.isHexDigit) { commit = trimmed.lowercased() }
    }

    func begin(_ entry: TarEntry) throws {
        let components = try Self.components(of: entry.path)
        let top = components[0]
        if let topLevel, topLevel != top { throw PackageArchiveError.badLayout }
        topLevel = top
        let rest = Array(components.dropFirst())
        if rest.isEmpty {
            // The top-level folder itself. A bare file at the top is not a layout we accept.
            if entry.kind == .file { throw PackageArchiveError.badLayout }
            return
        }
        let relative = rest.joined(separator: "/")
        switch entry.kind {
        case .skipped:
            if let link = entry.link { links.append((relative, link)) } else { skipped.append(relative) }
        case .directory:
            do { try FileManager.default.createDirectory(at: root.appendingPathComponent(relative), withIntermediateDirectories: true) }
            catch { throw PackageArchiveError.io(error.localizedDescription) }
            wroteAnything = true
        case .file:
            let url = root.appendingPathComponent(relative)
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                FileManager.default.createFile(atPath: url.path, contents: nil)
                handle = try FileHandle(forWritingTo: url)
            } catch { throw PackageArchiveError.io(error.localizedDescription) }
            wroteAnything = true
        }
    }

    func write(_ bytes: ArraySlice<UInt8>) throws {
        do { try handle?.write(contentsOf: Data(bytes)) } catch { throw PackageArchiveError.io(error.localizedDescription) }
    }

    func end() throws {
        try? handle?.close()
        handle = nil
    }

    func checkLayout() throws {
        guard topLevel != nil, wroteAnything || !skipped.isEmpty || !links.isEmpty else { throw PackageArchiveError.badLayout }
    }

    /// Crea i collegamenti simbolici quando tutto il resto è al suo posto, e solo se restano dentro al pacchetto. Quello a un
    /// file diventa il file stesso, come lo vede SwiftPM; quello a una cartella resta un collegamento.
    func resolveLinks(maxEntries: Int) throws {
        let fm = FileManager.default
        guard links.count <= maxEntries else { throw PackageArchiveError.tooManyEntries }
        var waiting = links, before = -1
        // Un collegamento può passare da un altro: si riprova finché se ne risolve qualcuno.
        while !waiting.isEmpty, waiting.count != before {
            before = waiting.count
            waiting = waiting.filter { link in
                guard let target = Self.resolve(link.target, from: link.path), target != link.path else { return true }
                let from = root.appendingPathComponent(target), to = root.appendingPathComponent(link.path)
                // Passando da un collegamento già creato non si deve uscire, né tornare in una cartella che contiene questo.
                let base = ProjectPaths.canonical(root), real = ProjectPaths.canonical(from)
                var isDirectory: ObjCBool = false
                guard real.hasPrefix(base + "/"), fm.fileExists(atPath: from.path, isDirectory: &isDirectory), !fm.fileExists(atPath: to.path),
                      !(ProjectPaths.canonical(to.deletingLastPathComponent()) + "/").hasPrefix(real + "/") else { return true }
                do {
                    try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if isDirectory.boolValue { try fm.createSymbolicLink(atPath: to.path, withDestinationPath: link.target) }
                    // Lo stesso file con due nomi, e non una copia: così clang non legge due volte un header.
                    else if (try? fm.linkItem(atPath: real, toPath: to.path)) == nil { try fm.copyItem(atPath: real, toPath: to.path) }
                    return false
                } catch { return true }
            }
        }
        skipped += waiting.map(\.path)
    }

    /// Il percorso nel pacchetto a cui porta `target` visto da `path`; nil se è assoluto o esce.
    static func resolve(_ target: String, from path: String) -> String? {
        guard !target.isEmpty, !target.hasPrefix("/"), !target.contains("\0") else { return nil }
        var parts = path.split(separator: "/").dropLast().map(String.init)
        for part in target.split(separator: "/") where part != "." {
            if part == ".." { guard parts.popLast() != nil else { return nil } } else { parts.append(String(part)) }
        }
        return parts.isEmpty ? nil : parts.joined(separator: "/")
    }

    /// Splits `path` into components, refusing absolute paths, `..`, `.`, empty components (except one trailing slash)
    /// and NUL.
    static func components(of path: String) throws -> [String] {
        var text = path
        if text.hasSuffix("/") { text.removeLast() }
        guard !text.isEmpty, !text.hasPrefix("/"), !text.contains("\0") else { throw PackageArchiveError.unsafePath(path) }
        let parts = text.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { throw PackageArchiveError.unsafePath(path) }
        return parts
    }
}
