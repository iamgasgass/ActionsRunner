// SPDX-License-Identifier: Apache-2.0
// Derivato da AgentKit 0.4.1 (Blackpaw Studio). Modificato: messaggi in italiano, vedi NOTICE.

import Foundation

/// `owner/repo` on GitHub, lowercased (GitHub treats both parts case-insensitively).
public struct PackageIdentity: Hashable, Sendable, CustomStringConvertible {
    public let owner: String
    public let repo: String

    public init(owner: String, repo: String) { self.owner = owner.lowercased(); self.repo = repo.lowercased() }

    public var id: String { "\(owner)/\(repo)" }

    /// Owner and repo are single path components of letters, digits, `.`, `_` and `-` (never `.` or `..`): the only names
    /// the source cache will build a directory from.
    public var isSafeName: Bool { Self.isSafeComponent(owner) && Self.isSafeComponent(repo) }

    static func isSafeComponent(_ text: String) -> Bool {
        !text.isEmpty && text != "." && text != ".." && text.utf8.count <= 100
            && text.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)) }
    }
    public var canonicalURL: String { "https://github.com/\(owner)/\(repo)" }
    public var description: String { id }
}

public struct PackageTag: Equatable, Hashable, Sendable {
    public let name: String
    public let version: SemanticVersion
    public let commit: String?

    public init(name: String, version: SemanticVersion, commit: String?) { self.name = name; self.version = version; self.commit = commit }

    /// A commit picked by branch or revision; its id is also its name.
    public static func commit(_ id: String) -> PackageTag { PackageTag(name: id.lowercased(), version: SemanticVersion(0, 0, 0), commit: id.lowercased()) }
    public static func isCommit(_ name: String) -> Bool { name.count == 40 && name.allSatisfy { $0.isASCII && $0.isHexDigit } }

    /// Only a release tag or a commit id may become a folder name or part of a URL.
    var isSafeName: Bool { SemanticVersion(tag: name) != nil || Self.isCommit(name) }
    var isCommit: Bool { Self.isCommit(name) }
    /// For the log.
    var title: String { isCommit ? "commit \(name.prefix(8))" : name }
}

public enum PackageSourceError: Error, Equatable, Sendable, MessageDescribing {
    case notGitHub(String)
    case noReleases(PackageIdentity)
    case noBranch(PackageIdentity, String)
    case notFound(PackageIdentity)
    case rateLimited
    case tooLarge
    case timedOut
    case badResponse
    case network(String)
    case cancelled
    /// A name that isn't a plain owner, repo or release tag, so it can't be used as a cache folder.
    case unsafeName(String)

    public var message: String { messageText() }

    public func messageText() -> String {
        let text = switch self {
        case .notGitHub(let text):
            "Sono supportati solo i pacchetti su GitHub (https://github.com/<proprietario>/<repo>); trovato \"\(String(text.prefix(80)))\"."
        case .noReleases(let id):
            "\(id.description) non ha tag di versione come 1.2.3."
        case .noBranch(let id, let branch):
            "\(id.description) non ha un branch \(String(branch.prefix(80)))."
        case .notFound(let id):
            "\(id.description) non trovato su GitHub (il repository è pubblico o accessibile con il tuo token?)."
        case .rateLimited:
            "Limite di richieste di GitHub raggiunto. Collega un token in Impostazioni o riprova più tardi."
        case .tooLarge:
            "Il pacchetto è troppo grande (limite 60 MB compresso)."
        case .timedOut:
            "GitHub non ha risposto in tempo."
        case .badResponse:
            "Risposta di GitHub inattesa."
        case .network(let detail):
            "Impossibile raggiungere GitHub: \(detail)"
        case .cancelled:
            "Annullato."
        case .unsafeName(let text):
            "\"\(String(text.prefix(60)))\" non è un proprietario, nome o versione di pacchetto valido."
        }
        return text
    }
}

/// Where package versions and sources come from.
public protocol PackageSource: Sendable {
    /// Release tags (plain semver only), with their commits when known.
    func tags(of identity: PackageIdentity) async throws -> [PackageTag]
    /// Downloads the source archive of `tag` to `file`.
    func archive(of identity: PackageIdentity, tag: PackageTag, to file: URL) async throws
    /// The commit a branch points at.
    func commit(of identity: PackageIdentity, branch: String) async throws -> String
    /// Downloads a prebuilt framework's archive.
    func artifact(at url: URL, to file: URL) async throws
}

public extension PackageSource {
    func commit(of identity: PackageIdentity, branch: String) async throws -> String { throw PackageSourceError.notFound(identity) }
    func artifact(at url: URL, to file: URL) async throws { throw PackageSourceError.badResponse }
}

public enum PackageURL {
    /// Accepts `https://github.com/<owner>/<repo>[.git][/]` and nothing else.
    public static func normalize(_ text: String) throws -> PackageIdentity {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let bad = PackageSourceError.notGitHub(trimmed)
        guard let c = URLComponents(string: trimmed), c.scheme?.lowercased() == "https", c.host?.lowercased() == "github.com",
              c.user == nil, c.password == nil, c.port == nil, c.query == nil, c.fragment == nil,
              !trimmed.contains("%") else { throw bad }
        var parts = c.path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.first == "" else { throw bad }
        parts.removeFirst()
        if parts.last == "" { parts.removeLast() }
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { throw bad }
        var repo = parts[1]
        if repo.lowercased().hasSuffix(".git") { repo.removeLast(4) }
        guard isOwner(parts[0]), isRepo(repo) else { throw bad }
        return PackageIdentity(owner: parts[0], repo: repo)
    }

    public static func isOwner(_ s: String) -> Bool {
        s.count <= 39 && !s.hasPrefix("-") && !s.hasSuffix("-") && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    public static func isRepo(_ s: String) -> Bool {
        s.count <= 100 && s != "." && s != ".." && !s.lowercased().hasSuffix(".git")
            && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == ".") }
    }
}
