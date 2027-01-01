import Foundation

/// I pacchetti Swift che stanno dentro al progetto. Il risolutore conosce solo repository di GitHub con versioni, quindi
/// ogni pacchetto locale riceve un'identità fittizia (`local--<impronta>/<cartella>`) con la sola versione 1.0.0.
struct LocalPackages: Sendable {
    struct Package: Sendable {
        let identity: PackageIdentity
        let directory: URL
        let manifest: PackageManifest
    }

    static let pathPrefix = "local:"
    static let version = SemanticVersion(1, 0, 0)
    static let tag = PackageTag(name: "1.0.0", version: version, commit: nil)
    private static let ownerPrefix = "local--"

    private(set) var packages: [PackageIdentity: Package] = [:]
    private let root: URL

    /// Legge `directories` e, a catena, i pacchetti locali da cui dipendono.
    init(_ directories: [URL], root: URL, configuration: String = "Debug") throws {
        self.root = root
        var queue = directories.map(\.standardizedFileURL)
        while let directory = queue.popLast() {
            let identity = Self.identity(of: directory, root: root)
            guard packages[identity] == nil else { continue }
            let name = ProjectPaths.relative(directory, to: root)
            guard ProjectPaths.isInside(directory, root: root) else { throw OnDeviceError("Il pacchetto locale \(name) è fuori dal progetto.") }
            let original: PackageManifest
            do { original = try PackageSourceStore(root: root, configuration: configuration).manifest(in: directory) } catch {
                throw OnDeviceError("Pacchetto locale \(name): \(OnDeviceError.describe(error))")
            }
            var manifest = original
            manifest.dependencies = original.dependencies.map { dependency -> PackageManifest.Dependency in
                guard dependency.url.hasPrefix(Self.pathPrefix) else { return dependency }
                let target = directory.appendingPathComponent(String(dependency.url.dropFirst(Self.pathPrefix.count))).standardizedFileURL
                queue.append(target)
                return .init(url: Self.identity(of: target, root: root).canonicalURL, requirement: .versions(.exact(Self.version)), name: dependency.name)
            }
            packages[identity] = Package(identity: identity, directory: directory, manifest: manifest)
        }
    }

    static func identity(of directory: URL, root: URL) -> PackageIdentity {
        let path = ProjectPaths.relative(directory, to: root)
        let digest = SourceDigest.compute(files: [], salt: [path]).prefix(12)
        let name = String(directory.lastPathComponent.map { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) ? $0 : "-" })
        return PackageIdentity(owner: ownerPrefix + digest, repo: name.isEmpty ? "package" : name)
    }

    static func isLocal(_ identity: PackageIdentity) -> Bool { identity.owner.hasPrefix(ownerPrefix) }

    /// Toglie le identità fittizie da un messaggio per l'utente.
    static func clean(_ message: String) -> String {
        message.replacingOccurrences(of: "https://github\\.com/\(ownerPrefix)[0-9a-f]{12}/|\(ownerPrefix)[0-9a-f]{12}/", with: "", options: .regularExpression)
    }
}

/// Le versioni fissate da Xcode in `Package.resolved`.
enum PackageResolvedFile {
    static func pins(in root: URL) -> [PackageIdentity: SemanticVersion] { first(in: root, parse) }

    /// I commit a cui sono fissati i branch: `proprietario/repo branch` → commit.
    static func branches(in root: URL) -> [String: String] { first(in: root, parseBranches) }

    private static func first<Key, Value>(in root: URL, _ parse: (Data) -> [Key: Value]) -> [Key: Value] {
        let files = candidates(in: root, depth: 0).sorted { ($0.pathComponents.count, $0.path) < ($1.pathComponents.count, $1.path) }
        for file in files {
            guard let data = try? Data(contentsOf: file), data.count < 4 << 20 else { continue }
            let pins = parse(data)
            if !pins.isEmpty { return pins }
        }
        return [:]
    }

    private static func list(_ data: Data) -> [[String: Any]] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        return (json["pins"] ?? (json["object"] as? [String: Any])?["pins"]) as? [[String: Any]] ?? []
    }

    static func parseBranches(_ data: Data) -> [String: String] {
        var result: [String: String] = [:]
        for pin in list(data) {
            guard let url = (pin["location"] ?? pin["repositoryURL"]) as? String, let identity = try? PackageURL.normalize(url), let state = pin["state"] as? [String: Any],
                  let branch = state["branch"] as? String, let commit = state["revision"] as? String, PackageTag.isCommit(commit) else { continue }
            result["\(identity.id) \(branch)"] = commit
        }
        return result
    }

    static func parse(_ data: Data) -> [PackageIdentity: SemanticVersion] {
        var result: [PackageIdentity: SemanticVersion] = [:]
        for pin in list(data) {
            guard let url = (pin["location"] ?? pin["repositoryURL"]) as? String, let identity = try? PackageURL.normalize(url),
                  let version = ((pin["state"] as? [String: Any])?["version"] as? String).flatMap({ SemanticVersion(tag: $0) }) else { continue }
            result[identity] = version
        }
        return result
    }

    private static func candidates(in folder: URL, depth: Int) -> [URL] {
        guard depth < 8, let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [] }
        var found: [URL] = []
        for name in names where !name.hasPrefix(".") && !ProjectLoader.isSkipped(name) {
            let url = folder.appendingPathComponent(name)
            if name == "Package.resolved" { found.append(url); continue }
            // Le cartelle interne dei pacchetti locali hanno il proprio file, che Xcode ignora: restano in fondo per profondità.
            guard (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType == .typeDirectory else { continue }
            found += candidates(in: url, depth: depth + 1)
        }
        return found
    }
}
