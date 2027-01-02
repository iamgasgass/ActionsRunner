import Foundation

/// Un progetto letto dal disco, pronto per essere compilato sul dispositivo.
public struct AppProject: Sendable {
    public enum Source: Hashable, Sendable {
        case xcodeGen(String)
        case xcodeProject(String)
        /// Nessun file di progetto: i sorgenti sono stati trovati cercando `@main`.
        case files
    }

    public let source: Source
    public let root: URL
    public var targets: [ProjectTarget] = []
    var packages: [PackageReference] = []
    public var warnings: [String] = []
    /// Il workflow che compila il progetto su GitHub, e il Mac che usa.
    var workflow: BuildWorkflow?
    var runner: String?
    /// Il nome scritto nel file di progetto.
    var name: String?
    /// File preparati su GitHub, da aggiungere a quelli di `root` con gli stessi percorsi.
    var overlay: URL?
    /// File creati o cambiati dagli script di questa compilazione, con gli stessi percorsi.
    var scripted: URL?

    /// Librerie create dal motore con il Makefile del progetto in questa compilazione: dove dovrebbero stare, e dove sono.
    var made: [String: URL] = [:]

    /// La cartella a cui appartiene un file: il progetto, i file preparati o quelli degli script.
    func owner(of url: URL) -> URL { [scripted, overlay].compactMap { $0 }.first { ProjectPaths.isInside(url, root: $0) } ?? root }

    public var apps: [ProjectTarget] { targets.filter { $0.kind == .app } }

    /// I framework binari che `target` usa e che non sono né nel progetto né in `store`.
    public func missingBinaries(for target: String, store: BinaryStore?) -> [MissingBinary] {
        var pending = [target], seen = Set<String>(), used: [ProjectTarget] = []
        while let name = pending.popLast() {
            guard seen.insert(name).inserted, let found = targets.first(where: { $0.name == name }), found.name == target || found.kind == .library else { continue }
            used.append(found)
            pending += found.dependencies
        }
        return missingBinaries(in: used, store: store)
    }

    func missingBinaries(in used: [ProjectTarget], store: BinaryStore?) -> [MissingBinary] {
        used.flatMap(\.binaries).filter { locate($0, store: store) == nil }.reduce(into: []) { list, binary in
            if !list.contains(where: { $0.name == binary.name }) { list.append(MissingBinary(name: binary.name, recipe: BinaryRecipe.find(for: binary, in: root))) }
        }
    }

    /// Prima il file del progetto, poi il più recente tra quello preparato su GitHub e quello importato a mano.
    func locate(_ binary: BinaryReference, store: BinaryStore?) -> URL? {
        if let made = made[ProjectPaths.canonical(binary.url)] { return made }
        let places = [binary.url] + binary.alternatives
        if let created = places.lazy.compactMap({ ProjectPaths.prepared($0, root: root, overlay: scripted) }).first { return created }
        if let own = places.first(where: { FileManager.default.fileExists(atPath: $0.path) && ProjectPaths.isInside($0, root: root) }) { return own }
        let imported = AssetName.isPlainName(binary.name) ? store?.url(binary.name) : nil
        guard let overlay, let prepared = places.lazy.compactMap({ ProjectPaths.prepared($0, root: root, overlay: overlay) }).first else { return imported }
        if let imported, let date = store?.date(binary.name), date > PreparedStore(folder: overlay.deletingLastPathComponent()).date ?? .distantPast { return imported }
        return prepared
    }

    /// Come mostrarlo nell'interfaccia.
    public var sourceDescription: String {
        switch source {
        case .xcodeGen(let path), .xcodeProject(let path): path
        case .files: "file sorgenti"
        }
    }
}

public struct ProjectTarget: Sendable, Identifiable {
    public enum Kind: Equatable, Sendable {
        case app, library, appExtension
        /// Non produce niente: raccoglie script da eseguire prima di chi ne dipende.
        case aggregate
        case other
    }

    /// Un file da copiare nell'app e il suo percorso relativo nel bundle.
    struct Resource: Equatable, Sendable { let destination: String; let url: URL }
    struct Product: Equatable, Sendable { let name: String; let package: String? }

    public let name: String
    public let kind: Kind
    var files = TargetFiles()
    var settings = BuildSettings()
    /// Proprietà di `Info.plist` scritte nel file di progetto (XcodeGen); quelle del file indicato da `INFOPLIST_FILE` si aggiungono dopo.
    var infoProperties: [String: Node] = [:]
    var products: [Product] = []
    var dependencies: [String] = []
    /// Framework di sistema richiesti esplicitamente (nome senza estensione) e quelli collegati come opzionali.
    var frameworks: [String] = []
    var weakFrameworks: [String] = []
    /// Fasi di build che eseguono script.
    var scripts: [BuildScript] = []
    /// Plugin dei pacchetti che scrivono una parte del target durante la compilazione.
    var plugins: [Product] = []
    /// File che il progetto elenca ma che non ci sono: di solito li crea uno script.
    var missing: [URL] = []
    /// File facoltativi che non ci sono: entrano nell'app se uno script li crea.
    var awaited: [URL] = []
    /// File di configurazione assenti: spesso contengono dati privati e il progetto si compila anche senza.
    var missingConfigurations: [URL] = []
    /// Cartelle di sorgenti: ciò che uno script vi aggiunge fa parte del target.
    var folders: [URL] = []
    /// Estensione basata su ExtensionKit: va in `Extensions/` e parte da `main`.
    var isExtensionKit = false
    /// Framework e librerie già compilate che il progetto collega.
    var binaries: [BinaryReference] = []
    /// Librerie di sistema aggiunte alla fase di collegamento, come `c++` o `z`.
    var systemLibraries: [String] = []
    /// Prodotti di altri target che collega (`Alamofire.framework`), e i target di altri progetti da cui dipende.
    var linkedProducts: [String] = []
    var remoteDependencies: [String] = []
    /// Cartelle `.bundle` di risorse create da altri target.
    var bundles: [ResourceFolder] = []
    var isResourceBundle = false

    struct ResourceFolder: Sendable { let folder: String; let files: TargetFiles; let module: String }

    public var id: String { name }
    public var bundleIdentifier: String? { settings["PRODUCT_BUNDLE_IDENTIFIER"].flatMap { $0.isEmpty ? nil : $0 } }
    public var swiftFileCount: Int { files.swift.count }
    /// File in C, C++ e Objective-C.
    public var nativeFileCount: Int { files.native.count }
    /// Memoria che serve al compilatore, in MB. Misurata: 3,6 MB di sorgenti SwiftUI in un modulo ne usano circa 1650 in Debug e 1950 in Release.
    public func estimatedMemory(configuration: String) -> Int {
        let bytes = files.swift.reduce(0) { $0 + (((try? FileManager.default.attributesOfItem(atPath: $1.path))?[.size] as? NSNumber)?.intValue ?? 0) }
        return 500 + Int(Double(bytes) / 1_048_576 * (configuration == "Debug" ? 320 : 405))
    }
    var moduleName: String { BuildSettings.moduleName(settings["PRODUCT_MODULE_NAME"] ?? settings["PRODUCT_NAME"] ?? name) }

    init(name: String, kind: Kind) { self.name = name; self.kind = kind }
}

struct PackageReference: Equatable, Sendable {
    enum Location: Equatable, Sendable {
        case remote(url: String, requirement: PackageManifest.Dependency.Requirement)
        case local(URL)
    }
    /// Il nome con cui i target lo indicano.
    let name: String
    let location: Location
}

/// I file di un target divisi per uso.
struct TargetFiles: Sendable {
    var swift: [URL] = []
    var resources: [ProjectTarget.Resource] = []
    var assetCatalogs: [URL] = []
    /// Sorgenti in C, C++, Objective-C e assembly.
    var native: [URL] = []
    var headers: [URL] = []
    /// Header che un framework mostra a chi lo usa; vuoto se il progetto non lo dice.
    var publicHeaders: [URL] = []
    /// Opzioni di compilazione dei singoli file.
    var flags: [URL: [String]] = [:]
    /// Sorgenti che solo Xcode sa tradurre (Metal, Core ML, ...).
    var uncompilable: [URL] = []
    var interfaces: [URL] = []
    var dataModels: [URL] = []

    enum Role { case swift, native, header, xcodeOnly, catalog, interface, dataModel, resource, folder, ignored }

    private static let xcodeOnly: Set<String> = ["metal", "intentdefinition", "mlmodel", "mlpackage", "rcproject"]
    private static let ignored: Set<String> = ["pch", "modulemap", "xcconfig", "entitlements", "xcodeproj", "xcworkspace",
                                              "playground", "docc", "swp", "orig", "xctestplan", "apinotes", "gyb", "storekit"]
    /// Cartelle da copiare intere, come fa Xcode.
    static let bundles: Set<String> = ["bundle", "scnassets", "spriteatlas", "momd", "mlmodelc"]
    static let binary: Set<String> = ["framework", "xcframework", "a", "dylib", "tbd"]

    static func role(of url: URL) -> Role {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "swift": return .swift
        case "xcassets", "icon": return .catalog
        case "storyboard", "xib": return .interface
        case "xcdatamodeld", "xcdatamodel", "xcmappingmodel": return .dataModel
        case _ where xcodeOnly.contains(ext): return .xcodeOnly
        case _ where NativeLanguage(url) != nil: return .native
        case "def": return .ignored
        case _ where NativeLanguage.isHeader(url): return .header
        case _ where ignored.contains(ext) || binary.contains(ext): return .ignored
        case _ where bundles.contains(ext): return .folder
        default: return url.lastPathComponent.hasPrefix(".") ? .ignored : .resource
        }
    }

    /// Aggiunge un file (o una cartella che va trattata come un file unico). `forceResource` vale per la fase "Copy Bundle Resources".
    mutating func add(_ url: URL, root: URL, forceResource: Bool = false) {
        guard ProjectPaths.isInside(url, root: root) else { return }
        switch Self.role(of: url) {
        case .swift where !forceResource: append(url, to: \.swift)
        case .native where !forceResource: append(url, to: \.native)
        case .header where !forceResource: append(url, to: \.headers)
        case .xcodeOnly: append(url, to: \.uncompilable)
        case .catalog: append(url, to: \.assetCatalogs)
        case .interface: append(url, to: \.interfaces)
        case .dataModel: append(url, to: \.dataModels)
        case .folder: addFolder(url, as: url.lastPathComponent, root: root)
        case .ignored where !forceResource: return
        case .resource, .ignored, .swift, .native, .header:
            guard url.lastPathComponent != "Info.plist", !Self.binary.contains(url.pathExtension.lowercased()) else { return }
            // Le lingue restano nella loro cartella; tutto il resto finisce alla radice dell'app, come con Xcode.
            let parent = url.deletingLastPathComponent().lastPathComponent
            addResource(url, as: parent.hasSuffix(".lproj") ? "\(parent)/\(url.lastPathComponent)" : url.lastPathComponent)
        }
    }

    /// Un riferimento a cartella: si copia mantenendo la struttura.
    mutating func addFolder(_ folder: URL, as name: String, root: URL) {
        for (relative, url) in FileTree.files(in: folder, root: root) { addResource(url, as: "\(name)/\(relative)") }
    }

    private mutating func addResource(_ url: URL, as destination: String) {
        guard !resources.contains(where: { $0.destination == destination && $0.url == url }) else { return }
        resources.append(.init(destination: destination, url: url))
    }

    /// Un file messo in una cartella precisa dell'app da una fase "Copy Files".
    mutating func copy(_ url: URL, into folder: String, root: URL) {
        let name = folder.isEmpty ? url.lastPathComponent : "\(folder)/\(url.lastPathComponent)"
        guard ProjectPaths.isInside(url, root: root), !Self.binary.contains(url.pathExtension.lowercased()) else { return }
        if ProjectPaths.isDirectory(url) { addFolder(url, as: name, root: root) } else { addResource(url, as: name) }
    }

    /// `EXCLUDED_SOURCE_FILE_NAMES` e `INCLUDED_SOURCE_FILE_NAMES`: modelli sul nome del file o sul suo percorso.
    mutating func exclude(_ excluded: [String], including included: [String], from base: URL) {
        guard !excluded.isEmpty else { return }
        func matcher(_ patterns: [String]) -> (URL) -> Bool {
            let globs = patterns.map { (glob: Glob($0), isPath: $0.contains("/"), isAbsolute: $0.hasPrefix("/")) }
            return { url in globs.contains { $0.glob.matches(!$0.isPath ? url.lastPathComponent : $0.isAbsolute ? url.path : ProjectPaths.relative(url, to: base)) } }
        }
        let isExcluded = matcher(excluded), isIncluded = matcher(included)
        func isOut(_ url: URL) -> Bool { isExcluded(url) && !isIncluded(url) }
        for list in [\TargetFiles.swift, \.assetCatalogs, \.native, \.uncompilable, \.interfaces, \.dataModels] { self[keyPath: list].removeAll(where: isOut) }
        resources.removeAll { isOut($0.url) }
    }

    mutating func addPublicHeader(_ url: URL) { append(url, to: \.publicHeaders) }

    private mutating func append(_ url: URL, to list: WritableKeyPath<TargetFiles, [URL]>) {
        let url = url.standardizedFileURL
        if !self[keyPath: list].contains(url) { self[keyPath: list].append(url) }
    }
}

/// Visita delle cartelle del progetto, saltando file nascosti e collegamenti simbolici. Nei pacchetti si seguono quelli che restano nel pacchetto (`links`), come fa SwiftPM.
enum FileTree {
    private static let maxFiles = 50_000
    private static let maxDepth = 40
    /// Cartelle che contano come un solo elemento.
    static let packages: Set<String> = Set(["xcassets", "icon", "xcdatamodeld", "xcdatamodel", "xcmappingmodel", "xcodeproj", "xcworkspace", "playground",
                                        "docc", "framework", "xcframework", "mlpackage", "rcproject"]).union(TargetFiles.bundles)

    /// Tutti i file sotto `directory`, con il percorso relativo.
    static func files(in directory: URL, root: URL, links: URL? = nil, descend: (String) -> Bool = { _ in true }) -> [(String, URL)] {
        var found: [(String, URL)] = []
        walk(directory, root: root, links: links, stopAtPackages: false, descend: descend) { found.append(($0, $1)); return true }
        return found
    }

    /// Tutti i file di una cartella creata dal motore, compresi quelli il cui nome inizia con un punto.
    static func allFiles(in directory: URL) -> [(String, URL)] {
        guard let names = try? FileManager.default.subpathsOfDirectory(atPath: directory.path) else { return [] }
        return names.sorted().map { ($0, directory.appendingPathComponent($0)) }.filter { !ProjectPaths.isDirectory($0.1) }
    }

    /// File e "pacchetti" (cataloghi, bundle, ...) sotto `directory`. `descend` decide se entrare in una cartella.
    static func items(in directory: URL, root: URL, links: URL? = nil, where include: (String) -> Bool = { _ in true }) -> [(String, URL)] {
        var found: [(String, URL)] = []
        walk(directory, root: root, links: links, stopAtPackages: true) { relative, url in
            guard include(relative) else { return false }
            if !ProjectPaths.isDirectory(url) || packages.contains(url.pathExtension.lowercased()) { found.append((relative, url)) }
            return true
        }
        return found
    }

    /// `visit` riceve ogni file (e ogni cartella, se `stopAtPackages`) e risponde se scendere.
    private static func walk(_ directory: URL, root: URL, links: URL?, stopAtPackages: Bool, descend: (String) -> Bool = { _ in true }, visit: (String, URL) -> Bool) {
        guard ProjectPaths.isInside(directory, root: root) else { return }
        var count = 0
        // Le cartelle vere aperte adesso: un collegamento a una di queste girerebbe in tondo.
        var open = [ProjectPaths.canonical(directory.resolvingSymlinksInPath())]
        func go(_ folder: URL, _ prefix: String, _ depth: Int) {
            guard depth < maxDepth, let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
            for name in names.sorted() where !name.hasPrefix(".") {
                guard count < maxFiles else { return }
                let url = folder.appendingPathComponent(name), relative = prefix + name
                var type = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
                if type == .typeSymbolicLink {
                    guard let links, ProjectPaths.isInside(url, root: links), FileManager.default.fileExists(atPath: url.path) else { continue }
                    type = ProjectPaths.isDirectory(url) ? .typeDirectory : .typeRegular
                    count += 1
                }
                if type == .typeDirectory {
                    let real = links == nil ? "" : ProjectPaths.canonical(url.resolvingSymlinksInPath())
                    guard links == nil || !open.contains(real) else { continue }
                    open.append(real)
                }
                defer { if type == .typeDirectory { open.removeLast() } }
                switch type {
                case .typeRegular?:
                    count += 1
                    _ = visit(relative, url)
                case .typeDirectory?:
                    if stopAtPackages {
                        if visit(relative, url), !packages.contains(url.pathExtension.lowercased()) { go(url, relative + "/", depth + 1) }
                    } else if descend(relative) {
                        go(url, relative + "/", depth + 1)
                    }
                default: continue
                }
            }
        }
        go(directory, "", 0)
    }
}
