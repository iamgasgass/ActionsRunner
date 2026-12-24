// SPDX-License-Identifier: AGPL-3.0-or-later
// Derivato da Appwright / EditRunKit (Blackpaw Studio). Modificato: messaggi in italiano, vedi NOTICE.

import Foundation

/// The compiler runtime the linker needs (`libclang_rt.ios.a`) is an `ar` archive. A raw archive in the IPA trips
/// third-party signers that treat every file as Mach-O, so the bundle ships it lzfse-compressed and the first build
/// extracts it to a writable cache; only the link line points there (the frontend's `-resource-dir` stays the
/// read-only bundle folder, which holds only headers and modules).
///
/// The copy lives at `<cache>/ClangRuntime/<fingerprint>/<name>`, where the fingerprint is the SHA-256 of the
/// compressed bytes: a new app build with a different archive lands in a new folder and the old one is pruned.
/// The file is written to a temp name and renamed into place, so a crash leaves only an ignorable temp file.
public struct ClangRuntimeStore: Sendable {
    public enum Failure: Error, Equatable, MessageDescribing {
        case missing(String)
        case corrupt(String)
        /// The unpacked copy couldn't be written (full disk, unwritable cache).
        case unwritable(String)

        public func messageText() -> String {
            switch self {
            case .missing(let name): "in questa versione dell'app manca la libreria di supporto del linker (\(name))"
            case .corrupt(let name): "la libreria di supporto del linker (\(name)) è danneggiata"
            case .unwritable(let name): "impossibile salvare la libreria di supporto del linker (\(name)): libera spazio e riprova"
            }
        }
    }

    public static let folder = "ClangRuntime"
    public static let compressedSuffix = ".lzfse"
    private static let arMagic = Data("!<arch>\n".utf8)
    private static let tempMarker = ".tmp-"
    private static let fingerprintLength = 16

    /// The bundle's `ResourceDir`, which holds `<name>.lzfse`.
    public let bundled: URL
    /// A writable, purgeable folder (Caches): losing it only costs one re-extract.
    public let cache: URL

    public init(bundled: URL, cache: URL) {
        self.bundled = bundled
        self.cache = cache
    }

    /// The extracted archive for `name`, extracting it first when the current copy isn't there or isn't intact.
    public func path(for name: String) throws -> URL {
        let fm = FileManager.default
        let packedURL = bundled.appendingPathComponent(name + Self.compressedSuffix)
        guard let packed = try? Data(contentsOf: packedURL) else { throw Failure.missing(name) }
        let root = cache.appendingPathComponent(Self.folder, isDirectory: true)
        let fingerprint = String(MachOHash.sha256Hex(of: packed).prefix(Self.fingerprintLength))
        let directory = root.appendingPathComponent(fingerprint, isDirectory: true)
        let target = directory.appendingPathComponent(name)

        if Self.isIntact(target) {
            prune(root, keeping: fingerprint, fileManager: fm)
            return target
        }
        guard let archive = Self.unpack(packed),
              archive.starts(with: Self.arMagic) else { throw Failure.corrupt(name) }
        let temp = directory.appendingPathComponent("\(name)\(Self.tempMarker)\(UUID().uuidString)")
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try archive.write(to: temp)
            _ = try fm.replaceItemAt(target, withItemAt: temp)
        } catch {
            try? fm.removeItem(at: temp)
            throw Failure.unwritable(name)
        }
        prune(root, keeping: fingerprint, fileManager: fm)
        return target
    }

    private static func unpack(_ packed: Data) -> Data? {
        #if canImport(Darwin)
        try? (packed as NSData).decompressed(using: .lzfse) as Data
        #else
        nil  // LZFSE esiste solo sulle piattaforme Apple; altrove il pacchetto serve soltanto ai test.
        #endif
    }

    /// A non-empty file that starts with the `ar` magic: what an interrupted or damaged copy never is.
    private static func isIntact(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: arMagic.count)) == arMagic
    }

    /// Removes other builds' folders and any temp files a crashed extract left beside the current copy.
    private func prune(_ root: URL, keeping fingerprint: String, fileManager fm: FileManager) {
        for entry in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] where entry != fingerprint {
            try? fm.removeItem(at: root.appendingPathComponent(entry))
        }
        let current = root.appendingPathComponent(fingerprint)
        for entry in (try? fm.contentsOfDirectory(atPath: current.path)) ?? [] where entry.contains(Self.tempMarker) {
            try? fm.removeItem(at: current.appendingPathComponent(entry))
        }
    }
}
