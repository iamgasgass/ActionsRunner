// SPDX-License-Identifier: Apache-2.0
// Derivato da AgentKit 0.4.1 (Blackpaw Studio). Modificato: messaggi in italiano, vedi NOTICE.

import Foundation

public struct TargetRejection: Error, Equatable, Sendable, MessageDescribing {
    public let target: String
    public let reason: String

    public init(target: String, reason: String) {
        self.target = target; self.reason = reason
    }

    init(target: String, localized text: String) {
        self.target = target; reason = text
    }

    public var message: String { messageText() }

    public func messageText() -> String {
        return "\(target) non si può compilare: \(reason)."
    }

    /// The rejection as a clause of another sentence, without its own full stop.
    func clause() -> String {
        return "\(target) non si può compilare: \(reason)"
    }
}

/// A target that passed validation, with the files to compile.
public struct ValidatedTarget: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case swift
        /// Header-only C: compiled by importing its headers through a generated module map, never by a C compiler.
        case headerOnlyC
        /// C, C++ o Objective-C, tradotto dal clang incluso.
        case clang
        /// Un framework già compilato.
        case binary
        /// Codice che gira durante la compilazione e ne scrive altro: non finisce nell'app.
        case macro
    }
    public let target: PackageManifest.Target
    public let kind: Kind
    public let directory: URL
    /// Swift files for a Swift target, sorted by path; empty for a C shim.
    public let sourceFiles: [URL]
    public let includeDirectory: URL?
    /// Header file names under `includeDirectory` (shim only), sorted.
    public let headers: [String]
    /// The files the target's `resources:` rules put in its resource bundle, sorted by destination.
    public var resources: [ResolvedResource] = []
    /// Cataloghi, modelli Core Data e shader: vanno trasformati prima di finire nel bundle.
    var compiled: [URL] = []
    var clang = ClangOptions()
    /// La mappa del modulo da creare; nil se il pacchetto ha la sua o non serve.
    var moduleMap: String?
    /// Tutti i file da cui dipende il risultato.
    var inputs: [URL] = []
    /// Serve a una macro o a un plugin, non all'app.
    var isHost = false
    /// Un programma da eseguire durante la compilazione.
    var isProgram: Bool { target.kind == .plugin || target.kind == .executable }
}

/// A product of another package that the closure needs.
public struct ExternalDependency: Equatable, Sendable {
    public let product: String
    /// The package named in `.product(name:package:)`; nil for a bare string that isn't a local target.
    public let package: String?
    /// Serve a una macro, non all'app.
    let isHost: Bool
    public init(product: String, package: String?) { self.init(product: product, package: package, isHost: false) }
    init(product: String, package: String?, isHost: Bool) { self.product = product; self.package = package; self.isHost = isHost }
}

public struct ValidatedClosure: Equatable, Sendable {
    /// The package's own targets the products need, dependencies first.
    public let targets: [ValidatedTarget]
    public let external: [ExternalDependency]
}

public enum TargetValidator {
    private static let sourceFolders = ["Sources", "Source", "src", "srcs"]
    private static func isNative(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: "/" + path)
        return NativeLanguage(url) != nil || NativeLanguage.isHeader(url)
    }
    private static let compiledFiles: Set<String> = ["metal", "mlmodel", "xib", "storyboard"]
    private static let compiledFolders: Set<String> = ["xcassets", "xcdatamodeld", "xcdatamodel", "mlpackage"]

    /// Validates the closure of targets reachable from the library `products` of `manifest`, whose sources are under `root`.
    public static func validate(manifest: PackageManifest, root: URL, products: [String],
                                limits: PackageLimits = .standard) throws -> ValidatedClosure {
        try validate(manifest: manifest, root: root, products: products, isHost: false, limits: limits)
    }

    /// - isHost: i prodotti servono a una macro o a un plugin di un altro pacchetto, e possono essere anche programmi.
    static func validate(manifest: PackageManifest, root: URL, products: [String], isHost: Bool,
                         limits: PackageLimits = .standard) throws -> ValidatedClosure {
        var order: [ValidatedTarget] = []
        var external: [ExternalDependency] = []
        var done: [Bool: Set<String>] = [:]
        var visiting: [String] = []

        func visit(_ name: String, isHost: Bool) throws {
            let isHost = isHost || [.macro, .plugin].contains(manifest.target(named: name)?.kind)
            if done[isHost]?.contains(name) == true { return }
            if visiting.contains(name) {
                throw TargetRejection(target: name, localized: "i target dipendono l'uno dall'altro in modo circolare (\((visiting + [name]).joined(separator: " → ")))")
            }
            guard let target = manifest.target(named: name) else {
                throw TargetRejection(target: name, localized: "non è dichiarato in Package.swift")
            }
            visiting.append(name)
            var validated = try validate(target, manifest: manifest, root: root, isHost: isHost, limits: limits)
            validated.isHost = isHost
            for dependency in target.dependencies {
                switch dependency {
                case .target(let local): try visit(local, isHost: isHost)
                case .byName(let n):
                    if manifest.target(named: n) != nil { try visit(n, isHost: isHost) } else { addExternal(.init(product: n, package: nil, isHost: isHost)) }
                case .product(let product, let package): addExternal(.init(product: product, package: package, isHost: isHost))
                }
            }
            // I plugin scrivono una parte del target: vanno eseguiti prima, con i programmi da cui dipendono.
            for plugin in target.plugins {
                if plugin.package == nil, manifest.target(named: plugin.name)?.kind == .plugin { try visit(plugin.name, isHost: true) }
                else { addExternal(.init(product: plugin.name, package: plugin.package, isHost: true)) }
            }
            visiting.removeLast()
            done[isHost, default: []].insert(name)
            order.append(validated)
        }
        func addExternal(_ e: ExternalDependency) {
            // Le macro usano lo swift-syntax incluso nell'app, qualunque versione chieda il pacchetto.
            if e.isHost, SwiftSyntaxPackage.provides(e, in: manifest) { return }
            if !external.contains(e) { external.append(e) }
        }

        for productName in products {
            guard let product = manifest.products.first(where: { $0.name == productName && ($0.kind == .library || isHost) }) else {
                throw TargetRejection(target: productName,
                                      localized: "\(manifest.name) non ha una libreria di nome \(productName)")
            }
            for name in product.targets { try visit(name, isHost: isHost) }
        }
        return ValidatedClosure(targets: order, external: external)
    }

    // MARK: One target

    private static func validate(_ target: PackageManifest.Target, manifest: PackageManifest, root: URL, isHost: Bool, limits: PackageLimits) throws -> ValidatedTarget {
        func reject(_ reason: String) -> TargetRejection {
            TargetRejection(target: target.name, localized: reason)
        }
        switch target.kind {
        case .regular, .macro, .plugin: break
        case .executable: if !isHost { throw reject("è un eseguibile, non una libreria") }
        case .test: throw reject("è un target di test")
        case .binary: return ValidatedTarget(target: target, kind: .binary, directory: root, sourceFiles: [], includeDirectory: nil, headers: [])
        case .systemLibrary: return try systemLibrary(target, directory: try sourceDirectory(of: target, root: root), reject: reject)
        }
        if let why = target.settings.unsupported.first { throw TargetRejection(target: target.name, reason: why) }

        let directory = try sourceDirectory(of: target, root: root)
        let files = try listFiles(in: directory, target: target)

        for file in files where isInterface(file) {
            if let problem = InterfaceFiles.problem(directory.appendingPathComponent(file)) { throw reject("contiene storyboard o xib che non si possono compilare sul dispositivo: \((file as NSString).lastPathComponent) (\(problem))") }
        }
        let compiled = compiledItems(in: directory, target: target)

        let resources = try TargetResources.resolve(target: target, directory: directory, defaultLocalization: manifest.defaultLocalization, limits: limits)

        let swift = files.filter { ($0 as NSString).pathExtension.lowercased() == "swift" }
        let native = files.filter(isNative)

        if !swift.isEmpty {
            // Un header isolato non conta: SwiftPM lo ignora.
            guard !native.contains(where: { NativeLanguage(URL(fileURLWithPath: "/" + $0)) != nil }) else { throw reject("mescola Swift e C, C++ o Objective-C nello stesso target") }
            let sources = swift.map { directory.appendingPathComponent($0) }
            var result = ValidatedTarget(target: target, kind: target.kind == .macro ? .macro : .swift, directory: directory, sourceFiles: sources, includeDirectory: nil, headers: [],
                                         resources: resources, inputs: sources)
            result.compiled = compiled
            return result
        }
        guard target.kind != .macro else { throw reject("è una macro senza codice Swift") }
        guard target.kind != .plugin else { throw reject("è un plugin di build senza codice Swift") }
        var result = try headerOnlyShim(target, directory: directory, native: native, reject: reject)
            ?? clang(target, manifest: manifest, directory: directory, native: native, reject: reject)
        result.resources = resources
        result.compiled = compiled
        return result
    }

    /// Solo una mappa del modulo su una libreria dell'SDK: non c'è niente da tradurre.
    private static func systemLibrary(_ target: PackageManifest.Target, directory: URL, reject: (String) -> TargetRejection) throws -> ValidatedTarget {
        let files = FileTree.files(in: directory, root: directory).map(\.1)
        guard files.contains(where: { $0.lastPathComponent == "module.modulemap" }) else { throw reject("è una libreria di sistema senza module.modulemap") }
        var result = ValidatedTarget(target: target, kind: .clang, directory: directory, sourceFiles: [], includeDirectory: directory, headers: [])
        result.inputs = files
        return result
    }

    /// Un target in C, C++ o Objective-C, con le stesse opzioni e la stessa mappa del modulo che userebbe SwiftPM.
    private static func clang(_ target: PackageManifest.Target, manifest: PackageManifest, directory: URL, native: [String],
                              reject: (String) -> TargetRejection) throws -> ValidatedTarget {
        let sources = native.map { directory.appendingPathComponent($0) }.filter { NativeLanguage($0) != nil }
        let include = directory.appendingPathComponent(target.publicHeadersPath ?? "include").standardizedFileURL
        guard ProjectPaths.isInside(include, root: directory) else { throw reject("la cartella degli header è fuori dal target") }
        guard !sources.isEmpty || ProjectPaths.isDirectory(include) else { throw reject("non contiene codice da compilare") }
        guard !include.path.contains(where: { $0 == "\"" || $0 == "\\" || $0.isNewline }) else { throw reject("il percorso degli header ha caratteri non ammessi") }

        let filter = ClangOptions.Filter(sourceRoot: directory, sdk: "")
        var options = ClangOptions()
        options.common = ["-O2", "-DSWIFT_PACKAGE=1", "-fmodule-name=\(target.moduleName)"]
        options.objectiveC = ["-fobjc-arc"]
        options.modules = true
        options.c = (manifest.cStandard.map { ["-std=\($0)"] } ?? []) + filter.apply(target.clang.c) { _ in }
        options.cxx = (manifest.cxxStandard.map { ["-std=\($0)"] } ?? []) + filter.apply(target.clang.cxx) { _ in }
        options.search = (["."] + target.clang.headerSearchPaths).dropFirst().map { "-I\(directory.appendingPathComponent($0).standardizedFileURL.path)" }
            + (ProjectPaths.isDirectory(include) ? ["-I\(include.path)"] : [])

        var result = ValidatedTarget(target: target, kind: .clang, directory: directory, sourceFiles: sources, includeDirectory: include, headers: [])
        result.clang = options
        result.moduleMap = moduleMap(for: target.moduleName, include: include)
        result.inputs = Array(Set((FileTree.files(in: directory, root: directory) + FileTree.files(in: include, root: directory)).map(\.1))
            .filter { isNative($0.path) || $0.pathExtension == "modulemap" }).sorted { $0.path < $1.path }
        return result
    }

    /// Le stesse regole di SwiftPM: la mappa del pacchetto, un header con il nome del modulo, oppure tutta la cartella.
    private static func moduleMap(for module: String, include: URL) -> String? {
        func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: include.appendingPathComponent(path).path) }
        if exists("module.modulemap") { return nil }
        let headers = FileTree.files(in: include, root: include).filter { NativeLanguage.isHeader($0.1) }
        // Sul Mac `s.h` risponderebbe anche al nome `S.h`: contano i nomi veri, come su iOS.
        let umbrella = ["\(module).h", "\(module)/\(module).h"].first { name in headers.contains { $0.0 == name } }
        let contents = headers.isEmpty ? "" : umbrella.map { "  umbrella header \"\(include.path)/\($0)\"\n  export *\n" } ?? "  umbrella \"\(include.path)\"\n  export *\n"
        return "module \(module) {\n\(contents)}\n"
    }

    /// nil se il target va compilato davvero.
    private static func headerOnlyShim(_ target: PackageManifest.Target, directory: URL, native: [String],
                                       reject: (String) -> TargetRejection) throws -> ValidatedTarget? {
        let cFiles = native.filter { ($0 as NSString).pathExtension.lowercased() == "c" }
        let headers = native.filter { ($0 as NSString).pathExtension.lowercased() == "h" }
        let allowedPublicPath = target.publicHeadersPath == nil || target.publicHeadersPath == "include"
        guard !target.hasCSettings, allowedPublicPath, !cFiles.isEmpty, !headers.isEmpty,
              native.count == cFiles.count + headers.count, headers.allSatisfy({ $0.hasPrefix("include/") }) else {
            return nil
        }
        for file in cFiles {
            guard let text = try? String(contentsOf: directory.appendingPathComponent(file), encoding: .utf8), onlyIncludes(text) else {
                return nil
            }
        }
        let names = headers.map { String($0.dropFirst("include/".count)) }.sorted()
        // Each name is written inside quotes in the generated module map, so it must not be able to close them, start a
        // new declaration or name a file outside the target.
        guard names.allSatisfy(isSafeHeaderPath) else {
            throw reject("un header ha un nome con caratteri non ammessi (solo lettere, cifre e . _ + -)")
        }
        return ValidatedTarget(target: target, kind: .headerOnlyC, directory: directory, sourceFiles: [],
                               includeDirectory: directory.appendingPathComponent("include"), headers: names,
                               inputs: native.map { directory.appendingPathComponent($0) })
    }

    private static let headerNameCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._+-")

    /// A header path relative to `include/`: `/`-separated components of `[A-Za-z0-9._+-]`, none empty, `.` or `..`.
    static func isSafeHeaderPath(_ path: String) -> Bool {
        let components = path.components(separatedBy: "/")
        return components.allSatisfy { part in
            !part.isEmpty && part != "." && part != ".."
                && part.unicodeScalars.allSatisfy { headerNameCharacters.contains($0) && $0.isASCII }
        }
    }

    /// A target name becomes a folder name under `Sources/`: one plain component, with no separators or control characters.
    static func isSafeTargetName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".."
            && !name.unicodeScalars.contains { $0 == "/" || $0 == "\\" || $0.value < 0x20 || $0.value == 0x7F }
    }

    /// True when `text` is nothing but `#include` lines, comments and blanks.
    static func onlyIncludes(_ text: String) -> Bool {
        var stripped = text
        while let open = stripped.range(of: "/*") {
            guard let close = stripped.range(of: "*/", range: open.upperBound..<stripped.endIndex) else { return false }
            stripped.replaceSubrange(open.lowerBound..<close.upperBound, with: " ")
        }
        return stripped.components(separatedBy: .newlines).allSatisfy { raw in
            let line = (raw.range(of: "//").map { String(raw[..<$0.lowerBound]) } ?? raw).trimmingCharacters(in: .whitespaces)
            if line.isEmpty { return true }
            guard line.hasPrefix("#") else { return false }
            let directive = line.dropFirst().trimmingCharacters(in: .whitespaces)
            return directive.hasPrefix("include") && directive.dropFirst("include".count).trimmingCharacters(in: .whitespaces).first.map { $0 == "\"" || $0 == "<" } == true
        }
    }

    // MARK: Files

    /// La cartella di un target, se c'è.
    static func directory(of target: PackageManifest.Target, root: URL) -> URL? { try? sourceDirectory(of: target, root: root) }

    private static func sourceDirectory(of target: PackageManifest.Target, root: URL) throws -> URL {
        let fm = FileManager.default
        let base = root.standardizedFileURL
        func contains(_ url: URL) -> Bool { url.standardizedFileURL.path == base.path || url.standardizedFileURL.path.hasPrefix(base.path + "/") }
        guard isSafeTargetName(target.name) else { throw TargetRejection(target: target.name, localized: "il suo nome non può essere usato come cartella") }
        if let path = target.path {
            let url = base.appendingPathComponent(path)
            guard contains(url) else { throw TargetRejection(target: target.name, localized: "il suo percorso esce dal pacchetto") }
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw TargetRejection(target: target.name, localized: "il percorso \(path) non esiste")
            }
            // La cartella può essere un collegamento a un'altra del pacchetto: si lavora su quella vera.
            let real = ProjectPaths.canonical(url.resolvingSymlinksInPath()), from = ProjectPaths.canonical(base.resolvingSymlinksInPath())
            guard real.hasPrefix(from + "/") else {
                guard real == from else { throw TargetRejection(target: target.name, localized: "il suo percorso esce dal pacchetto") }
                return url.standardizedFileURL
            }
            return base.appendingPathComponent(String(real.dropFirst(from.count + 1))).standardizedFileURL
        }
        for folder in target.kind == .plugin ? ["Plugins"] : sourceFolders {
            let url = base.appendingPathComponent(folder).appendingPathComponent(target.name)
            var isDirectory: ObjCBool = false
            guard contains(url) else { throw TargetRejection(target: target.name, localized: "la cartella dei sorgenti è fuori dal pacchetto") }
            if fm.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue { return url.standardizedFileURL }
        }
        throw TargetRejection(target: target.name,
                              localized: "manca la cartella dei sorgenti (cercata in \(target.kind == .plugin ? "Plugins" : "Sources")/\(target.name))")
    }

    /// Relative paths of the target's files, sorted, after `exclude` and `sources`; `.docc` folders and hidden files are skipped.
    private static func listFiles(in directory: URL, target: PackageManifest.Target) throws -> [String] {
        let fm = FileManager.default
        guard let walker = fm.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey],
                                         options: [.skipsHiddenFiles]) else { return [] }
        let base = directory.standardizedFileURL.resolvingSymlinksInPath().path
        // Ciò che si copia com'è non si compila, anche se è codice.
        let kept = target.resources.compactMap { rule -> String? in switch rule { case .copy, .embedInCode: rule.path; case .process, .localized: nil } }
        var files: [String] = []
        for case let url as URL in walker {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
            let resolved = url.standardizedFileURL.resolvingSymlinksInPath().path
            guard resolved.hasPrefix(base + "/") else { continue }
            let relative = String(resolved.dropFirst(base.count + 1))
            if values?.isDirectory == true && url.lastPathComponent.hasSuffix(".docc") { walker.skipDescendants(); continue }
            if values?.isDirectory == true && covered(relative, by: target.exclude) { walker.skipDescendants(); continue }
            guard values?.isRegularFile == true, values?.isSymbolicLink != true else { continue }
            if relative.components(separatedBy: "/").contains(where: { $0.hasSuffix(".docc") }) { continue }
            if covered(relative, by: target.exclude) { continue }
            if let sources = target.sources, !covered(relative, by: sources) { continue }
            if covered(relative, by: kept) { continue }
            files.append(relative)
        }
        return files.sorted()
    }

    static func covered(_ relative: String, by entries: [String]) -> Bool {
        entries.contains { entry in
            let e = entry.hasSuffix("/") ? String(entry.dropLast()) : entry
            return relative == e || relative.hasPrefix(e + "/")
        }
    }

    /// Un file di un catalogo o di un modello, oppure uno shader: SwiftPM li riconosce anche senza regole.
    static func isCompiled(_ relative: String) -> Bool {
        relative.split(separator: "/").dropLast().contains { compiledFolders.contains(($0 as NSString).pathExtension.lowercased()) } || compiledFiles.contains((relative as NSString).pathExtension.lowercased())
    }
    static func isInterface(_ relative: String) -> Bool { InterfaceFiles.extensions.contains((relative as NSString).pathExtension.lowercased()) }

    private static func compiledItems(in directory: URL, target: PackageManifest.Target) -> [URL] {
        FileTree.items(in: directory, root: directory) { !covered($0, by: target.exclude) && !$0.hasSuffix(".docc") }
            .filter { compiledFolders.contains($0.1.pathExtension.lowercased()) || compiledFiles.contains($0.1.pathExtension.lowercased()) }.map(\.1).sorted { $0.path < $1.path }
    }
}
