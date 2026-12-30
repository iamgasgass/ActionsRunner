import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Tag e archivi dei pacchetti da GitHub, e quelli pubblici da GitLab e Bitbucket. I repository pubblici si leggono senza credenziali e senza consumare il limite
/// dell'API; il token, se c'è, serve solo per quelli privati ed è inviato solo a `api.github.com`.
public struct GitHubPackageSource: PackageSource {
    private static let maxTagPages = 10
    private static let maxTagBytes = 16 << 20

    private let token: String?
    private let http: BoundedHTTP

    public init(token: String?) { self.init(token: token, configuration: .ephemeral) }

    init(token: String?, configuration: URLSessionConfiguration) {
        self.token = token.flatMap { $0.isEmpty ? nil : $0 }
        http = BoundedHTTP(configuration: configuration)
    }

    // MARK: Tag

    public func tags(of identity: PackageIdentity) async throws -> [PackageTag] {
        guard identity.isSafeName else { throw PackageSourceError.unsafeName(identity.id) }
        let tags: [PackageTag]
        do { tags = try await publicTags(of: identity) } catch PackageSourceError.notFound where token != nil && identity.isGitHub {
            tags = try await apiTags(of: identity)
        }
        guard !tags.isEmpty else { throw PackageSourceError.noReleases(identity) }
        return tags
    }

    /// Protocollo git v2, comando `ls-refs`: tutti i tag in una sola risposta.
    private func publicTags(of identity: PackageIdentity) async throws -> [PackageTag] {
        Self.unique(try await references(of: identity, prefix: "refs/tags/").compactMap { line in
            // "<oid> refs/tags/<nome>[ peeled:<oid>]"
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init)
            guard parts.count >= 2, parts[1].hasPrefix("refs/tags/") else { return nil }
            let peeled = parts.dropFirst(2).first { $0.hasPrefix("peeled:") }.map { String($0.dropFirst(7)) }
            return Self.tag(String(parts[1].dropFirst(10)), commit: peeled ?? parts[0])
        })
    }

    public func commit(of identity: PackageIdentity, branch: String) async throws -> String {
        guard identity.isSafeName, VersionRequirement.isSafeReference(branch) else { throw PackageSourceError.unsafeName(branch) }
        let name = "refs/heads/\(branch)"
        do {
            // Il prefisso può combaciare anche con branch dal nome più lungo.
            for line in try await references(of: identity, prefix: name) {
                let parts = line.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init)
                if parts.count >= 2, parts[1] == name { return parts[0] }
            }
            throw PackageSourceError.noBranch(identity, branch)
        } catch PackageSourceError.notFound where token != nil && identity.isGitHub {
            struct Reference: Decodable { struct Object: Decodable { let sha: String }; let object: Object }
            let path = branch.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(.init(charactersIn: "._-/"))) ?? branch
            let (data, status) = try await http.data(for: apiRequest("repos/\(identity.id)/git/ref/heads/\(path)"), limit: Self.maxTagBytes)
            try Self.check(status, identity: identity)
            guard let found = try? JSONDecoder().decode(Reference.self, from: data) else { throw PackageSourceError.badResponse }
            return found.object.sha
        }
    }

    private func references(of identity: PackageIdentity, prefix: String) async throws -> [String] {
        var request = URLRequest(url: URL(string: "\(identity.canonicalURL).git/git-upload-pack")!)
        request.httpMethod = "POST"
        request.setValue("version=2", forHTTPHeaderField: "Git-Protocol")
        request.setValue("application/x-git-upload-pack-request", forHTTPHeaderField: "Content-Type")
        request.setValue("application/x-git-upload-pack-result", forHTTPHeaderField: "Accept")
        request.httpBody = Data((PktLine.encode("command=ls-refs\n") + "0001" + PktLine.encode("peel\n")
            + PktLine.encode("ref-prefix \(prefix)\n") + "0000").utf8)
        let (data, status) = try await http.data(for: request, limit: Self.maxTagBytes)
        try Self.check(status, identity: identity)
        return try PktLine.decode(data)
    }

    private func apiTags(of identity: PackageIdentity) async throws -> [PackageTag] {
        struct Item: Decodable { struct Commit: Decodable { let sha: String }; let name: String; let commit: Commit }
        var result: [PackageTag] = []
        for page in 1...Self.maxTagPages {
            let request = apiRequest("repos/\(identity.id)/tags?per_page=100&page=\(page)")
            let (data, status) = try await http.data(for: request, limit: Self.maxTagBytes)
            try Self.check(status, identity: identity)
            guard let items = try? JSONDecoder().decode([Item].self, from: data) else { throw PackageSourceError.badResponse }
            result += items.compactMap { Self.tag($0.name, commit: $0.commit.sha) }
            if items.count < 100 { break }
        }
        return Self.unique(result)
    }

    private static func tag(_ name: String, commit: String) -> PackageTag? {
        SemanticVersion(tag: name).map { PackageTag(name: name, version: $0, commit: commit) }
    }

    /// `1.2.3` e `v1.2.3` sono la stessa versione: resta quella senza prefisso, come fa SwiftPM.
    private static func unique(_ tags: [PackageTag]) -> [PackageTag] {
        var best: [SemanticVersion: PackageTag] = [:]
        for tag in tags where best[tag.version].map({ tag.name.count < $0.name.count }) ?? true { best[tag.version] = tag }
        return best.values.sorted { $0.version < $1.version }
    }

    // MARK: Archivi

    public func archive(of identity: PackageIdentity, tag: PackageTag, to file: URL) async throws {
        guard identity.isSafeName, tag.isSafeName else { throw PackageSourceError.unsafeName(tag.name) }
        let limit = PackageLimits.standard.compressedBytes, reference = tag.isCommit ? tag.name : "refs/tags/\(tag.name)"
        let fixed = tag.commit.flatMap { PackageTag.isCommit($0) ? $0 : nil } ?? tag.name
        let address = switch identity.host {
        case PackageIdentity.gitLab: "\(identity.canonicalURL)/-/archive/\(fixed)/\(identity.repo).tar.gz"
        case PackageIdentity.bitbucket: "\(identity.canonicalURL)/get/\(fixed).tar.gz"
        default: "https://codeload.github.com/\(identity.id)/tar.gz/\(reference)"
        }
        var status = try await http.download(URLRequest(url: URL(string: address)!), to: file, limit: limit)
        if status == 404 || status == 401, token != nil, identity.isGitHub {
            status = try await http.download(apiRequest("repos/\(identity.id)/tarball/\(reference)"), to: file, limit: limit)
        }
        try Self.check(status, identity: identity)
    }

    /// Senza credenziali: l'indirizzo lo sceglie il pacchetto, e può essere di chiunque.
    public func artifact(at url: URL, to file: URL) async throws {
        let status = try await http.download(URLRequest(url: url), to: file, limit: BinaryArtifacts.maxBytes)
        guard status == 200 else { throw PackageSourceError.network("\(url.host ?? "il server") ha risposto \(status)") }
    }

    private func apiRequest(_ path: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://api.github.com/\(path)")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return request
    }

    private static func check(_ status: Int, identity: PackageIdentity) throws {
        switch status {
        case 200: return
        case 401, 404: throw PackageSourceError.notFound(identity)
        case 403 where !identity.isGitHub: throw PackageSourceError.notFound(identity)
        case 403, 429: throw PackageSourceError.rateLimited
        default: throw PackageSourceError.badResponse
        }
    }
}

/// Le righe con lunghezza del protocollo git.
enum PktLine {
    static func encode(_ line: String) -> String { String(format: "%04x", line.utf8.count + 4) + line }

    static func decode(_ data: Data) throws -> [String] {
        var lines: [String] = []
        var rest = data[...]
        while !rest.isEmpty {
            guard rest.count >= 4, let length = Int(String(decoding: rest.prefix(4), as: UTF8.self), radix: 16) else { throw PackageSourceError.badResponse }
            guard length >= 4 else { rest = rest.dropFirst(4); continue }  // flush, delimitatore, fine
            guard rest.count >= length else { throw PackageSourceError.badResponse }
            lines.append(String(decoding: rest.dropFirst(4).prefix(length - 4), as: UTF8.self))
            rest = rest.dropFirst(length)
        }
        return lines
    }
}

/// Richieste HTTP con un limite di byte, applicato mentre i dati arrivano. Nei reindirizzamenti verso un altro host il
/// token non viene inoltrato.
final class BoundedHTTP: @unchecked Sendable {
    private final class Job {
        let limit: Int
        let file: FileHandle?
        let done: (Result<(Data, Int), Error>) -> Void
        var data = Data()
        var received = 0
        var failure: Error?
        init(limit: Int, file: FileHandle?, done: @escaping (Result<(Data, Int), Error>) -> Void) { self.limit = limit; self.file = file; self.done = done }
    }

    private let lock = NSLock()
    private var jobs: [Int: Job] = [:]
    private var session: URLSession!

    init(configuration: URLSessionConfiguration) {
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 600
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: configuration, delegate: Relay(self), delegateQueue: queue)
    }

    deinit { session.finishTasksAndInvalidate() }

    func data(for request: URLRequest, limit: Int) async throws -> (Data, Int) { try await run(request, limit: limit, file: nil) }

    /// Scarica in `file` e restituisce lo stato HTTP; il corpo degli errori viene scartato dal chiamante insieme al file.
    func download(_ request: URLRequest, to file: URL, limit: Int) async throws -> Int {
        _ = FileManager.default.createFile(atPath: file.path, contents: nil)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        return try await run(request, limit: limit, file: handle).1
    }

    private func run(_ request: URLRequest, limit: Int, file: FileHandle?) async throws -> (Data, Int) {
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock { jobs[task.taskIdentifier] = Job(limit: limit, file: file) { continuation.resume(with: $0) } }
                task.resume()
                if Task.isCancelled { task.cancel() }
            }
        } onCancel: { task.cancel() }
    }

    fileprivate func received(_ data: Data, for task: URLSessionTask) {
        guard let job = lock.withLock({ jobs[task.taskIdentifier] }), job.failure == nil else { return }
        job.received += data.count
        do {
            guard job.received <= job.limit else { throw PackageSourceError.tooLarge }
            if let file = job.file { try file.write(contentsOf: data) } else { job.data.append(data) }
        } catch {
            job.failure = error
            task.cancel()
        }
    }

    fileprivate func finished(_ task: URLSessionTask, error: Error?) {
        guard let job = lock.withLock({ jobs.removeValue(forKey: task.taskIdentifier) }) else { return }
        if let failure = job.failure { job.done(.failure(failure)); return }
        if let error = error as? URLError {
            switch error.code {
            case .cancelled: job.done(.failure(CancellationError()))
            case .timedOut: job.done(.failure(PackageSourceError.timedOut))
            default: job.done(.failure(PackageSourceError.network(error.localizedDescription)))
            }
            return
        }
        if let error { job.done(.failure(PackageSourceError.network(error.localizedDescription))); return }
        job.done(.success((job.data, (task.response as? HTTPURLResponse)?.statusCode ?? 0)))
    }

    static func redirected(_ request: URLRequest, from old: URL?) -> URLRequest? {
        guard request.url?.scheme == "https" else { return nil }
        guard request.url?.host != old?.host else { return request }
        var request = request
        request.setValue(nil, forHTTPHeaderField: "Authorization")
        return request
    }

    /// La sessione trattiene il delegate: passando da qui, `BoundedHTTP` può essere rilasciato.
    private final class Relay: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        weak var owner: BoundedHTTP?
        init(_ owner: BoundedHTTP) { self.owner = owner }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) { owner?.received(data, for: dataTask) }
        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) { owner?.finished(task, error: error) }
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(BoundedHTTP.redirected(request, from: task.originalRequest?.url))
        }
    }
}
