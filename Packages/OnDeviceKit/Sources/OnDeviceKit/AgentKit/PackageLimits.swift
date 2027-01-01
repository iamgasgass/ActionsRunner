// SPDX-License-Identifier: Apache-2.0
// Derivato da AgentKit 0.4.1 (Blackpaw Studio). Modificato: messaggi in italiano, vedi NOTICE.

import Foundation

/// Size and count caps for package archives and projects.
public struct PackageLimits: Equatable, Sendable {
    public var compressedBytes: Int
    public var extractedBytes: Int
    public var entries: Int
    /// Files and bytes one target may ship as resources; they are copied into the app bundle.
    public var resourceFiles: Int
    public var resourceBytes: Int

    public init(compressedBytes: Int = 400 << 20, extractedBytes: Int = 2 << 30, entries: Int = 200_000,
                resourceFiles: Int = 20_000, resourceBytes: Int = 500 << 20) {
        self.compressedBytes = compressedBytes; self.extractedBytes = extractedBytes; self.entries = entries
        self.resourceFiles = resourceFiles; self.resourceBytes = resourceBytes
    }

    public static let standard = PackageLimits()
    /// Packages in one project's resolution, root and transitive.
    public static let maxPackages = 200
}

/// Why an archive was refused. Messages name the reason and never echo archive content beyond a path.
public enum PackageArchiveError: Error, Equatable, Sendable, MessageDescribing {
    case notGzip
    case unsupportedGzip(String)
    case truncated
    case corrupt(String)
    case tooLarge
    case tooManyEntries
    case badTar(String)
    case unsupportedTar(String)
    case unsafePath(String)
    case badLayout
    case io(String)

    public var message: String { messageText() }

    public func messageText() -> String {
        let text = switch self {
        case .notGzip:
            "Il pacchetto scaricato non è un archivio gzip."
        case .unsupportedGzip(let why):
            "L'archivio del pacchetto usa una funzione gzip non supportata (\(why))."
        case .truncated:
            "L'archivio del pacchetto è incompleto."
        case .corrupt(let why):
            "L'archivio del pacchetto è danneggiato (\(why))."
        case .tooLarge:
            "Il pacchetto è troppo grande (limite 400 MB compresso, 2 GB estratto)."
        case .tooManyEntries:
            "Il pacchetto ha troppi file (limite 200.000)."
        case .badTar(let why):
            "L'archivio del pacchetto non è valido (\(why))."
        case .unsupportedTar(let why):
            "L'archivio del pacchetto usa una funzione tar non supportata (\(why))."
        case .unsafePath(let path):
            "L'archivio del pacchetto contiene un percorso non sicuro (\(path))."
        case .badLayout:
            "L'archivio del pacchetto non ha un'unica cartella principale."
        case .io(let detail):
            "Impossibile estrarre il pacchetto: \(detail)"
        }
        return text
    }
}
