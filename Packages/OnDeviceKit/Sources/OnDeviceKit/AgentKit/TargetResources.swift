// SPDX-License-Identifier: Apache-2.0
// Derivato da AgentKit 0.4.1 (Blackpaw Studio). Modificato: messaggi in italiano, vedi NOTICE.

import Foundation

/// One file of a target's resource bundle: where it is, and where it lands inside `<Package>_<Target>.bundle`.
public struct ResolvedResource: Equatable, Sendable {
    public let source: URL
    /// A `/`-separated path relative to the bundle root, made of plain components.
    public let destination: String
    /// From a `.copy` rule (kept as it is) rather than `.process` (flattened, catalogs compiled).
    public let isCopy: Bool
    /// Finisce nel codice, e non nel bundle.
    var isEmbedded = false

    public init(source: URL, destination: String, isCopy: Bool) {
        self.source = source
        self.destination = destination
        self.isCopy = isCopy
    }
}

/// Reads a target's `resources:` rules into the files to ship. Package contents are untrusted and end up inside the
/// app, so this is strict: a rule path stays inside the package and has no hidden or `.`/`..` component; symbolic
/// links are followed only when they lead inside the package; hidden files are skipped; and nothing can land outside the bundle or on another file's path.
enum TargetResources {
    private static let maxDepth = 12
    private static let maxNameBytes = 255

    private struct Candidate {
        let source: URL
        let destination: String
        let isCopy: Bool
        var isEmbedded = false
        /// Path relative to the target folder, for messages.
        let origin: String
    }

    static func resolve(target: PackageManifest.Target, directory: URL, package: URL, defaultLocalization: String? = nil, limits: PackageLimits) throws -> [ResolvedResource] {
        guard target.hasResources else { return [] }
        func reject(_ reason: String) -> TargetRejection {
            TargetRejection(target: target.name, localized: reason)
        }
        var candidates: [Candidate] = []
        var bytes = 0
        for rule in target.resources {
            let (base, components) = try components(of: rule.path, in: directory, package: package, reject: reject)
            // Come SwiftPM, che avvisa soltanto.
            guard let root = try walkPath(components, from: base, package: package, reject: reject) else { continue }
            let (isDirectory, rootSize) = try kind(of: root, rule: rule.path, reject: reject)
            var isCopy = false, isEmbedded = false, folder: String?
            switch rule {
            case .copy: isCopy = true
            case .embedInCode: isEmbedded = true
            case .localized(_, let isBase):
                guard isBase || defaultLocalization != nil else { throw reject("usa la lingua principale per \(rule.path), ma il pacchetto non dichiara defaultLocalization") }
                folder = (isBase ? "Base" : defaultLocalization!) + ".lproj"
            case .process: break
            }
            let files: [(url: URL, relative: [String])]
            if isDirectory {
                files = try listFiles(in: root, prefix: components, package: package, rule: rule.path, reject: reject)
            } else {
                files = [(root, components)]
                bytes += rootSize
            }
            for file in files {
                let relative = file.relative
                let origin = relative.joined(separator: "/")
                if TargetValidator.covered(origin, by: target.exclude) { continue }
                if !isEmbedded, TargetValidator.isCompiled(origin) { continue }
                let name = relative.last!
                if !isCopy, !isEmbedded, name.hasSuffix(".swift") { throw reject("la risorsa \(origin) è codice, che si compila") }
                let destination: String
                if isCopy {
                    // `.copy("Data")` keeps `Data/…`; `.copy("one.json")` is just `one.json`.
                    destination = (isDirectory ? Array(relative.dropFirst(components.count - 1)) : [name]).joined(separator: "/")
                } else if let lproj = relative.dropLast().last(where: { $0.hasSuffix(".lproj") }) {
                    destination = lproj + "/" + name
                } else {
                    destination = (folder.map { $0 + "/" } ?? "") + name
                }
                for part in destination.split(separator: "/") where !isSafeName(String(part)) {
                    throw reject("la risorsa \(origin) ha un nome non ammesso nel bundle")
                }
                if isDirectory { bytes += (try? FileManager.default.attributesOfItem(atPath: file.url.path)[.size] as? Int) ?? 0 }
                candidates.append(Candidate(source: file.url, destination: destination, isCopy: isCopy, isEmbedded: isEmbedded, origin: origin))
                if candidates.count > limits.resourceFiles { throw reject("ha più di \(String(limits.resourceFiles)) file di risorse") }
                if bytes > limits.resourceBytes { throw reject("le sue risorse superano \(String(limits.resourceBytes >> 20)) MB") }
            }
        }
        try rejectClashes(candidates.filter { !$0.isEmbedded }, reject: reject)
        return candidates.sorted { $0.destination < $1.destination }
            .map { var file = ResolvedResource(source: $0.source, destination: $0.destination, isCopy: $0.isCopy); file.isEmbedded = $0.isEmbedded; return file }
    }

    // MARK: Paths

    /// The rule's path as components: relative, plain, and not hidden. A trailing `/` is allowed.
    /// `..` va bene se alla fine si resta nel pacchetto: RevenueCat scrive `../Sources/…` stando in `Sources`, PLzmaSDK `../resources/…`.
    private static func components(of path: String, in directory: URL, package: URL, reject: (String) -> TargetRejection) throws -> (URL, [String]) {
        var parts = path.components(separatedBy: "/")
        if parts.count > 1, parts.last == "" { parts.removeLast() }
        var start = directory
        if parts.contains(".."), !path.hasPrefix("/") {
            var full = directory.standardizedFileURL.pathComponents
            for part in parts { if part == ".." { if full.count > 1 { full.removeLast() } } else { full.append(part) } }
            for folder in [directory, package] {
                let base = folder.standardizedFileURL.pathComponents
                if full.count > base.count, full.starts(with: base), !directory.standardizedFileURL.pathComponents.starts(with: full) { start = folder; parts = Array(full.dropFirst(base.count)); break }
            }
        }
        let bad = path.hasPrefix("/") || parts.isEmpty
            || parts.contains { $0.isEmpty || $0 == "." || $0 == ".." || $0.hasPrefix(".") || !isSafeName($0) || $0.contains("\\") }
        guard !bad else { throw reject("il percorso di risorse \"\(path)\" non è interno al pacchetto") }
        return (start, parts)
    }

    /// Walks `components` below `directory`, following only the symbolic links that stay inside the package. nil: there is nothing there.
    private static func walkPath(_ components: [String], from directory: URL, package: URL, reject: (String) -> TargetRejection) throws -> URL? {
        var url = directory
        var walked: [String] = []
        for component in components {
            url.appendPathComponent(component)
            walked.append(component)
            guard let type = try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType else {
                return nil
            }
            if type == .typeSymbolicLink {
                guard let real = ProjectPaths.real(url, root: package) else { throw reject("il percorso di risorse \(walked.joined(separator: "/")) è un collegamento simbolico che esce dal pacchetto") }
                url = real
            }
        }
        return url
    }

    private static func kind(of url: URL, rule: String, reject: (String) -> TargetRejection) throws -> (isDirectory: Bool, size: Int) {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        switch attributes?[.type] as? FileAttributeType {
        case .typeDirectory?: return (true, 0)
        case .typeRegular?: return (false, (attributes?[.size] as? Int) ?? 0)
        default: throw reject("il percorso di risorse \(rule) non è un file né una cartella")
        }
    }

    /// Regular files below `root`, skipping hidden entries and links that leave the package, with their path relative to the target.
    private static func listFiles(in root: URL, prefix: [String], package: URL, rule: String,
                                  reject: (String) -> TargetRejection) throws -> [(url: URL, relative: [String])] {
        let found = FileTree.files(in: root, root: root, links: package).map { (path, url) in (url: ProjectPaths.real(url, root: package) ?? url, relative: prefix + path.components(separatedBy: "/")) }
        guard !found.contains(where: { $0.relative.count - prefix.count > maxDepth + 1 }) else { throw reject("la cartella di risorse \(rule) ha troppi livelli") }
        return found
    }

    // MARK: Checks

    /// One path component that is safe to create in an app bundle: no control characters, not too long, not empty.
    private static func isSafeName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= maxNameBytes && name != "." && name != ".."
            && !name.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F || $0 == "/" }
    }

    /// Two files that land on one path (compared ignoring case, as the volume does), or a file where another needs a folder.
    private static func rejectClashes(_ candidates: [Candidate], reject: (String) -> TargetRejection) throws {
        var byPath: [String: Candidate] = [:]
        for candidate in candidates {
            let key = candidate.destination.lowercased()
            if let other = byPath[key] {
                throw reject("le risorse \(other.origin) e \(candidate.origin) finirebbero entrambe in \(candidate.destination)")
            }
            byPath[key] = candidate
        }
        for candidate in candidates {
            let parts = candidate.destination.lowercased().split(separator: "/").map(String.init)
            for end in 1..<max(parts.count, 1) {
                if let file = byPath[parts[..<end].joined(separator: "/")] {
                    throw reject("la risorsa \(file.origin) occupa il posto della cartella richiesta da \(candidate.origin)")
                }
            }
        }
    }
}
