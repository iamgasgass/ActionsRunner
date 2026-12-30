// SPDX-License-Identifier: Apache-2.0
// Derivato da AgentKit 0.4.1 (Blackpaw Studio). Modificato: messaggi in italiano, vedi NOTICE.

import Foundation

/// `owner/repo` on GitHub, GitLab or Bitbucket, lowercased (they treat both parts case-insensitively).
public struct PackageIdentity: Hashable, Sendable, CustomStringConvertible {
    public let owner: String
    public let repo: String
    public let host: String
    static let gitHub = "github.com", gitLab = "gitlab.com", bitbucket = "bitbucket.org"

    /// - owner: su GitLab può essere un gruppo dentro a un altro, `a/b`.
    public init(owner: String, repo: String, host: String = "github.com") { self.owner = owner.lowercased(); self.repo = repo.lowercased(); self.host = host.lowercased() }

    var isGitHub: Bool { host == Self.gitHub }
    /// Un proprietario di GitHub non può contenere punti: chi sta altrove non si confonde.
    public var id: String { isGitHub ? path : "\(host)/\(path)" }
    var path: String { "\(owner)/\(repo)" }

    /// Owner and repo are single path components of letters, digits, `.`, `_` and `-` (never `.` or `..`): the only names
    /// the source cache will build a directory from.
    public var isSafeName: Bool {
        let groups = owner.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        return [Self.gitHub, Self.gitLab, Self.bitbucket].contains(host) && (groups.count == 1 || host == Self.gitLab && groups.count <= 20)
            && groups.allSatisfy(Self.isSafeComponent) && Self.isSafeComponent(repo)
    }

    static func isSafeComponent(_ text: String) -> Bool {
        !text.isEmpty && text != "." && text != ".." && text.utf8.count <= 100
            && text.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)) }
    }
    public var canonicalURL: String { "https://\(host)/\(path)" }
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
            "Sono supportati solo i pacchetti su GitHub, GitLab e Bitbucket (https://github.com/<proprietario>/<repo>); trovato \"\(String(text.prefix(80)))\"."
        case .noReleases(let id):
            "\(id.description) non ha tag di versione come 1.2.3."
        case .noBranch(let id, let branch):
            "\(id.description) non ha un branch \(String(branch.prefix(80)))."
        case .notFound(let id):
            "\(id.description) non trovato\(id.isGitHub ? " su GitHub (il repository è pubblico o accessibile con il tuo token?)" : ": da \(id.host) si scaricano solo i repository pubblici")."
        case .rateLimited:
            "Limite di richieste di GitHub raggiunto. Collega un token in Impostazioni o riprova più tardi."
        case .tooLarge:
            "Il pacchetto è troppo grande (limite 60 MB compresso)."
        case .timedOut:
            "Il server dei pacchetti non ha risposto in tempo."
        case .badResponse:
            "Risposta inattesa dal server dei pacchetti."
        case .network(let detail):
            "Impossibile raggiungere il server dei pacchetti: \(detail)"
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
    /// Accepts `https://<host>/<owner>/<repo>[.git][/]` and the SSH forms of the same address, which are read over HTTPS.
    public static func normalize(_ text: String) throws -> PackageIdentity {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let bad = PackageSourceError.notGitHub(trimmed)
        if trimmed.hasPrefix("ssh://git@") { trimmed = "https://" + trimmed.dropFirst(10) }
        // git@host:proprietario/repo
        if trimmed.hasPrefix("git@"), let colon = trimmed.firstIndex(of: ":") { trimmed = "https://" + trimmed[..<colon].dropFirst(4) + "/" + trimmed[trimmed.index(after: colon)...] }
        guard let c = URLComponents(string: trimmed), c.scheme?.lowercased() == "https", let host = c.host?.lowercased(),
              [PackageIdentity.gitHub, PackageIdentity.gitLab, PackageIdentity.bitbucket].contains(host),
              c.user == nil, c.password == nil, c.port == nil, c.query == nil, c.fragment == nil,
              !trimmed.contains("%") else { throw bad }
        var parts = c.path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.first == "" else { throw bad }
        parts.removeFirst()
        if parts.last == "" { parts.removeLast() }
        guard parts.count == 2 || host == PackageIdentity.gitLab && parts.count > 2, parts.allSatisfy({ !$0.isEmpty }), var repo = parts.popLast() else { throw bad }
        if repo.lowercased().hasSuffix(".git") { repo.removeLast(4) }
        guard host == PackageIdentity.gitHub ? isOwner(parts[0]) : parts.allSatisfy(isRepo), isRepo(repo) else { throw bad }
        let identity = PackageIdentity(owner: parts.joined(separator: "/"), repo: repo, host: host)
        guard identity.isSafeName else { throw bad }
        return identity
    }

    public static func isOwner(_ s: String) -> Bool {
        s.count <= 39 && !s.hasPrefix("-") && !s.hasSuffix("-") && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    public static func isRepo(_ s: String) -> Bool {
        s.count <= 100 && s != "." && s != ".." && !s.lowercased().hasSuffix(".git")
            && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == ".") }
    }
}
