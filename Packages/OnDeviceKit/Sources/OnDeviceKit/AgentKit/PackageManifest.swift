// SPDX-License-Identifier: Apache-2.0
// Derivato da AgentKit 0.4.1 (Blackpaw Studio). Modificato: messaggi in italiano, vedi NOTICE.

import Foundation

/// The newest tools version the bundled compiler can honour.
public enum ManifestLimits {
    public static let maxToolsVersion = SemanticVersion(6, 4, 0)
}

public enum PackageManifestError: Error, Equatable, Sendable, MessageDescribing {
    case unreadable(String)
    case needsNewerSwift(tools: String)

    public var message: String { messageText() }

    public func messageText() -> String {
        let text = switch self {
        case .unreadable(let detail):
            "Impossibile leggere il Package.swift del pacchetto (\(detail))."
        case .needsNewerSwift(let tools):
            "Il pacchetto richiede uno Swift più recente (tools version \(tools); qui si arriva a \(String(ManifestLimits.maxToolsVersion.major)).\(String(ManifestLimits.maxToolsVersion.minor)))."
        }
        return text
    }
}

/// What a `Package.swift` declares, read by evaluating it. Platform and configuration conditions are already evaluated
/// for iOS and the configuration being built, so a dependency or setting that doesn't apply is not in the model.
public struct PackageManifest: Equatable, Sendable {
    public struct Product: Equatable, Sendable {
        public enum Kind: Equatable, Sendable { case library, executable, plugin }
        public let name: String
        public let kind: Kind
        public let targets: [String]
    }

    public struct Dependency: Equatable, Sendable {
        public enum Requirement: Equatable, Sendable {
            case versions(VersionRequirement)
            /// A branch, revision, local path or registry id: never buildable. The text says why.
            case unsupported(String)

            static func reference(_ name: String, isRevision: Bool) -> Requirement {
                guard VersionRequirement.isSafeReference(name) else { return .unsupported("è indicato con un nome non valido") }
                // Un commit abbreviato non si può scaricare: GitHub accetta solo quello completo.
                if isRevision, !PackageTag.isCommit(name) { return .unsupported("è indicato con una revisione abbreviata: serve il commit completo, di 40 caratteri") }
                return .versions(.reference(name))
            }
        }
        public let url: String
        public let requirement: Requirement
        /// Il nome scritto con `.package(name:url:…)`, con cui i target la indicano.
        var name: String?
    }

    public enum TargetDependency: Equatable, Sendable {
        case target(String)
        case product(name: String, package: String)
        /// A bare string: a target of this package, else a product of a dependency with that name.
        case byName(String)
    }

    public struct Settings: Equatable, Sendable {
        /// Frontend arguments, one array per flag, e.g. `["-DFOO"]` or `["-enable-upcoming-feature", "ExistentialAny"]`.
        public var flags: [[String]] = []
        public var languageMode: Int?
        /// Reasons the target can't be built (`unsafeFlags`, C++ interoperability).
        public var unsupported: [String] = []
        public init() {}
    }

    /// `cSettings` and `cxxSettings`, as clang flags.
    struct ClangSettings: Equatable, Sendable {
        var c: [String] = []
        var cxx: [String] = []
        /// Relative to the target's folder.
        var headerSearchPaths: [String] = []
    }

    struct LinkerSettings: Equatable, Sendable {
        var libraries: [String] = []
        var frameworks: [String] = []
    }

    /// A `resources:` rule of a target. An unknown rule is recorded as unsupported on the target's settings instead.
    public enum ResourceRule: Equatable, Sendable {
        /// Files flattened into the target's resource bundle (`.lproj` folders and catalogs are processed).
        case process(String)
        /// A directory or file copied as it is.
        case copy(String)
        /// Come `process`, ma ciò che non sta già in una cartella `.lproj` va in quella di base o della lingua principale.
        case localized(String, isBase: Bool)
        /// Il contenuto diventa una costante nel codice (`PackageResources.nome`), e non un file.
        case embedInCode(String)

        public var path: String {
            switch self { case .process(let path), .copy(let path), .localized(let path, _), .embedInCode(let path): path }
        }
    }

    /// Un plugin scritto in `plugins:`, con il pacchetto che lo fornisce se non è questo.
    struct PluginUse: Equatable, Hashable, Sendable {
        let name: String
        let package: String?
    }

    public struct Target: Equatable, Sendable {
        public enum Kind: Equatable, Sendable { case regular, executable, test, binary, macro, plugin, systemLibrary }
        public let name: String
        public let kind: Kind
        public let dependencies: [TargetDependency]
        public let path: String?
        public let exclude: [String]
        public let sources: [String]?
        public let resources: [ResourceRule]
        public var hasResources: Bool { !resources.isEmpty }
        public let publicHeadersPath: String?
        public let hasCSettings: Bool
        var clang = ClangSettings()
        var linker = LinkerSettings()
        /// For a binary target that isn't in the repository.
        var binaryURL: String?
        var checksum: String?
        /// I plugin di build che scrivono una parte dei sorgenti o delle risorse; quelli che controllano soltanto lo stile non ci sono.
        let plugins: [PluginUse]
        public var usesPlugins: Bool { !plugins.isEmpty }
        public var settings: Settings

        public var moduleName: String { PackageManifest.moduleName(for: name) }
    }

    public let name: String
    public let toolsVersion: SemanticVersion
    /// The package's `defaultLocalization` (`"en"` or `.init("en")`), when it sets one.
    public let defaultLocalization: String?
    public let products: [Product]
    public internal(set) var dependencies: [Dependency]
    public let targets: [Target]
    /// The highest of the package's `swiftLanguageModes` (or `swiftLanguageVersions`), when it lists any.
    public let languageMode: Int?
    /// `-std=` values for the package's C and C++ targets.
    var cStandard: String?
    var cxxStandard: String?

    public func target(named name: String) -> Target? { targets.first { $0.name == name } }

    /// I moduli che si possono importare avendo `product`: i suoi e quelli degli altri target del pacchetto da cui dipende.
    /// Firebase, per esempio, dà a FirebaseFirestore un target di facciata che porta il modulo vero.
    func modules(of product: Product) -> Set<String> {
        var seen = Set<String>(), queue = product.targets
        while let name = queue.popLast() {
            guard let target = target(named: name), seen.insert(name).inserted else { continue }
            for dependency in target.dependencies {
                switch dependency { case .target(let name), .byName(let name): queue.append(name); case .product: break }
            }
        }
        return Set(seen.map(Self.moduleName))
    }

    /// The dependency that provides `need`: the one `.product(name:package:)` names, else (for a bare product name)
    /// the only dependency. Matched the way SwiftPM names a dependency: last URL component, lowercased, without `.git`.
    public func dependency(for need: ExternalDependency) -> Dependency? {
        let wanted = (need.package ?? need.product).lowercased()
        if let found = dependencies.first(where: { $0.name?.lowercased() == wanted }) ?? dependencies.first(where: { Self.packageName(of: $0.url) == wanted }) { return found }
        return need.package == nil && dependencies.count == 1 ? dependencies[0] : nil
    }

    /// The name SwiftPM calls a dependency by: the last path component of its URL, without `.git`, lowercased.
    public static func packageName(of url: String) -> String {
        var name = url.split(separator: "/").last.map(String.init) ?? url
        if name.lowercased().hasSuffix(".git") { name.removeLast(4) }
        return name.lowercased()
    }

    /// The Swift language mode to compile `target` in: its own setting, else the package's, else by tools version.
    public func languageMode(for target: Target) -> Int {
        target.settings.languageMode ?? languageMode ?? (toolsVersion.major >= 6 ? 6 : 5)
    }

    /// The C99 identifier SwiftPM derives a module name from: non-alphanumerics become `_`, and a leading digit gets one.
    public static func moduleName(for targetName: String) -> String {
        var out = String(targetName.map { $0.isASCII && ($0.isLetter || $0.isNumber) || $0 == "_" ? $0 : "_" })
        if let first = out.first, first.isNumber { out = "_" + out }
        return out
    }

    /// Largest Package.swift read; real manifests are a few KB.
    public static let maxSourceBytes = 1 << 20

    public static func parse(_ source: String) throws -> PackageManifest { try parse(source, host: ManifestHost()) }

    static func parse(_ source: String, host: ManifestHost) throws -> PackageManifest {
        guard source.utf8.count <= maxSourceBytes else { throw PackageManifestError.unreadable("supera 1 MB") }
        return try ManifestInterpreter(source: source, host: host).manifest()
    }
}

/// Chooses which manifest file SwiftPM would read: the one named after this very compiler; else the highest
/// `Package@swift-X[.Y].swift` not above it, but only when it asks for newer tools than `Package.swift` does.
public enum ManifestSelector {
    /// - read: the text of a file, to compare the tools versions.
    public static func select(from fileNames: [String], read: (String) -> String?) -> String? {
        let current = ManifestLimits.maxToolsVersion
        var best: (version: SemanticVersion, name: String)?
        for name in fileNames {
            guard name.hasPrefix("Package@swift-"), name.hasSuffix(".swift") else { continue }
            let text = name.dropFirst("Package@swift-".count).dropLast(".swift".count)
            let parts = text.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
            guard (1...3).contains(parts.count), !parts.contains(nil) else { continue }
            if text == "\(current.major).\(current.minor)" || text == "\(current.major)" && !fileNames.contains("Package@swift-\(current.major).\(current.minor).swift") { return name }
            let numbers = parts.compactMap { $0 } + [0, 0]
            let version = SemanticVersion(numbers[0], numbers[1], parts.count == 3 ? numbers[2] : 0)
            guard version <= current else { continue }
            if best == nil || version > best!.version { best = (version, name) }
        }
        guard fileNames.contains("Package.swift") else { return best?.name }
        guard let best else { return "Package.swift" }
        func tools(_ name: String) -> SemanticVersion? { read(name).flatMap { ManifestInterpreter.declaredToolsVersion(of: $0) } }
        guard let main = tools("Package.swift") else { return best.name }
        return main > current || tools(best.name).map { $0 > main } ?? false ? best.name : "Package.swift"
    }
}
