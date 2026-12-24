import Foundation

/// Legge un `project.yml` di XcodeGen. Il testo YAML lo interpreta l'app (`parse`), che ha già un lettore completo.
struct XcodeGenReader {
    typealias Parser = (String) throws -> Node

    private let spec: Node
    private let base: URL
    private let root: URL
    private let configuration: String

    init(file: URL, root: URL, configuration: String, parse: Parser) throws {
        self.root = root
        self.configuration = configuration
        base = file.deletingLastPathComponent()
        spec = try Self.load(file, root: root, parse: parse, depth: 0)
        guard spec["targets"]?.dictionary != nil else { throw OnDeviceError("\(file.lastPathComponent) non definisce alcun target.") }
    }

    func read(path: String) throws -> AppProject {
        var result = AppProject(source: .xcodeGen(path), root: root)
        result.packages = packages()
        for (name, raw) in (spec["targets"]?.dictionary ?? [:]).sorted(by: { $0.key < $1.key }) {
            let target = Self.applyTemplates(to: raw, name: name, templates: spec["targetTemplates"]?.dictionary ?? [:])
            guard Self.isForIOS(target) else { continue }
            result.targets.append(try read(target, name: name))
        }
        return result
    }

    // MARK: Caricamento e fusione

    private static func load(_ file: URL, root: URL, parse: Parser, depth: Int) throws -> Node {
        guard depth < 8, ProjectPaths.isInside(file, root: root) else { throw OnDeviceError("include non valido: \(file.lastPathComponent).") }
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { throw OnDeviceError("\(file.lastPathComponent) non è leggibile.") }
        let own = try parse(text)
        var merged = Node.dictionary([:])
        let includes = own["include"]?.array ?? own["include"].map { [$0] } ?? []
        for include in includes {
            // Una variabile d'ambiente non definita lascia l'include disattivato, come in XcodeGen.
            if let enable = include["enable"], !(enable.bool ?? false) { continue }
            guard let path = include["path"]?.string ?? include.string else { continue }
            let url = file.deletingLastPathComponent().appendingPathComponent(path)
            var part = try load(url, root: root, parse: parse, depth: depth + 1)
            let folder = (path as NSString).deletingLastPathComponent
            if !folder.isEmpty, include["relativePaths"]?.bool ?? true { part = prefix(part, with: folder) }
            merged = merge(merged, part)
        }
        return merge(merged, own)
    }

    /// I percorsi di un file incluso sono relativi alla sua cartella.
    private static func prefix(_ node: Node, with folder: String) -> Node {
        func path(_ node: Node?) -> Node? { node?.string.map { .string($0.hasPrefix("/") ? $0 : "\(folder)/\($0)") } }
        func edit(_ node: Node?, _ key: String, _ change: (Node) -> Node?) -> Node? {
            guard var values = node?.dictionary, let old = values[key], let new = change(old) else { return node }
            values[key] = new
            return .dictionary(values)
        }
        func source(_ item: Node) -> Node { item.string != nil ? path(item) ?? item : edit(item, "path") { path($0) } ?? item }
        func target(_ item: Node) -> Node {
            var out = item
            out = edit(out, "sources") { $0.array.map { .array($0.map(source)) } ?? source($0) } ?? out
            out = edit(out, "info") { edit($0, "path") { path($0) } } ?? out
            out = edit(out, "configFiles") { $0.dictionary.map { .dictionary($0.mapValues { path($0) ?? $0 }) } } ?? out
            return out
        }
        var out = node
        for key in ["targets", "targetTemplates"] { out = edit(out, key) { $0.dictionary.map { .dictionary($0.mapValues(target)) } } ?? out }
        out = edit(out, "packages") { $0.dictionary.map { .dictionary($0.mapValues { edit($0, "path") { path($0) } ?? $0 }) } } ?? out
        out = edit(out, "configFiles") { $0.dictionary.map { .dictionary($0.mapValues { path($0) ?? $0 }) } } ?? out
        return out
    }

    /// Dizionari fusi in profondità, elenchi concatenati, `chiave:REPLACE` sostituisce.
    static func merge(_ old: Node, _ new: Node) -> Node {
        guard case .dictionary(var result) = old, case .dictionary(let added) = new else {
            if case .array(let a) = old, case .array(let b) = new { return .array(a + b) }
            return new
        }
        for (rawKey, value) in added {
            if rawKey.hasSuffix(":REPLACE") { result[String(rawKey.dropLast(8))] = value; continue }
            result[rawKey] = result[rawKey].map { merge($0, value) } ?? value
        }
        return .dictionary(result)
    }

    private static func applyTemplates(to target: Node, name: String, templates: [String: Node], depth: Int = 0) -> Node {
        guard depth < 8 else { return target }
        var merged = Node.dictionary([:])
        for template in target["templates"]?.strings ?? [] {
            if let found = templates[template] { merged = merge(merged, applyTemplates(to: found, name: name, templates: templates, depth: depth + 1)) }
        }
        var attributes = (target["templateAttributes"]?.dictionary ?? [:]).compactMapValues(\.string)
        attributes["target_name"] = name
        return replace(merge(merged, target)) { attributes[$0] }
    }

    /// `${NOME}`: sul dispositivo non ci sono variabili d'ambiente utili, quindi valgono solo gli attributi dei modelli.
    private static func replace(_ node: Node, _ lookup: (String) -> String?) -> Node {
        switch node {
        case .string(let text):
            guard text.contains("${") else { return node }
            var out = text
            for name in text.components(separatedBy: "${").dropFirst().compactMap({ $0.split(separator: "}").first.map(String.init) }) {
                if let value = lookup(name) { out = out.replacingOccurrences(of: "${\(name)}", with: value) }
            }
            return .string(out)
        case .array(let items): return .array(items.map { replace($0, lookup) })
        case .dictionary(let values): return .dictionary(values.mapValues { replace($0, lookup) })
        default: return node
        }
    }

    // MARK: Target

    private static func isForIOS(_ target: Node) -> Bool {
        let platforms = (target["platform"]?.strings ?? []) + (target["supportedDestinations"]?.strings ?? [])
        return platforms.contains { ["ios", "auto"].contains($0.lowercased()) }
    }

    private static func kind(_ type: String?) -> ProjectTarget.Kind {
        switch type ?? "" {
        case "application", "application.on-demand-install-capable": .app
        case "framework", "framework.static", "library.static", "library.dynamic": .library
        case let type where type.contains("extension"): .appExtension
        default: .other
        }
    }

    private func read(_ target: Node, name: String) throws -> ProjectTarget {
        var result = ProjectTarget(name: name, kind: Self.kind(target["type"]?.string))
        result.settings = settings(of: target, name: name)
        result.infoProperties = target["info"]?["properties"]?.dictionary ?? [:]
        if let path = target["info"]?["path"]?.string, result.settings["INFOPLIST_FILE"] == nil {
            result.settings.pushDefaults(["INFOPLIST_FILE": path])
        }
        let sources = target["sources"]?.array ?? target["sources"].map { [$0] } ?? []
        for source in sources { addSource(source, to: &result, infoPlist: result.settings["INFOPLIST_FILE"]) }
        for dependency in target["dependencies"]?.array ?? [] { add(dependency, to: &result) }
        for key in ["preBuildScripts", "prebuildScripts", "postCompileScripts", "postBuildScripts", "postbuildScripts"] {
            for script in target[key]?.array ?? [] { result.scripts.append(script["name"]?.string ?? "Run Script") }
        }
        for plugin in target["buildToolPlugins"]?.array ?? [] { result.scripts.append(plugin["plugin"]?.string ?? "plugin") }
        return result
    }

    private func addSource(_ source: Node, to target: inout ProjectTarget, infoPlist: String?) {
        guard let path = source.string ?? source["path"]?.string else { return }
        let url = base.appendingPathComponent(path).standardizedFileURL
        guard ProjectPaths.isInside(url, root: root), FileManager.default.fileExists(atPath: url.path) else { return }
        let phase = source["buildPhase"]?.string
        guard phase != "none", phase != "headers", source["buildPhase"]?.dictionary == nil else { return }
        let isResource = phase == "resources"
        guard ProjectPaths.isDirectory(url) else { target.files.add(url, root: root, forceResource: isResource); return }
        if source["type"]?.string == "folder" { target.files.addFolder(url, as: source["name"]?.string ?? url.lastPathComponent, root: root); return }
        if FileTree.packages.contains(url.pathExtension.lowercased()) { target.files.add(url, root: root, forceResource: isResource); return }

        let excludes = (source["excludes"]?.strings ?? []).map(Glob.init), includes = (source["includes"]?.strings ?? []).map(Glob.init)
        let plist = infoPlist.map { base.appendingPathComponent($0).standardizedFileURL.path }
        let items = FileTree.items(in: url, root: root) { relative in !excludes.contains { $0.matches(relative) } }
        for (relative, item) in items where includes.isEmpty || includes.contains(where: { $0.matches(relative) }) {
            if item.standardizedFileURL.path != plist { target.files.add(item, root: root, forceResource: isResource) }
        }
    }

    private func add(_ dependency: Node, to target: inout ProjectTarget) {
        let platforms = (dependency["platformFilter"]?.strings ?? []) + (dependency["platforms"]?.strings ?? [])
        guard platforms.isEmpty || platforms.contains(where: { ["ios", "all"].contains($0.lowercased()) }) else { return }
        if let other = dependency["target"]?.string {
            target.dependencies.append(other)
        } else if let package = dependency["package"]?.string {
            let products = dependency["products"]?.strings ?? [dependency["product"]?.string ?? package]
            target.products += products.map { .init(name: $0, package: package) }
        } else if let sdk = dependency["sdk"]?.string {
            if let library = XcodeProjectReader.systemLibrary(sdk) { target.systemLibraries.append(library); return }
            guard sdk.hasSuffix(".framework") else { return }
            let name = ((sdk as NSString).lastPathComponent as NSString).deletingPathExtension
            if dependency["weak"]?.bool ?? false { target.weakFrameworks.append(name) } else { target.frameworks.append(name) }
        } else if let binary = dependency["framework"]?.string {
            target.binaries.append(BinaryReference(url: base.appendingPathComponent(binary).standardizedFileURL))
        } else if let name = dependency["carthage"]?.string {
            let file = (name as NSString).pathExtension.isEmpty ? name + ".xcframework" : name
            target.binaries.append(BinaryReference(url: base.appendingPathComponent("Carthage/Build/\(file)").standardizedFileURL))
        }
    }

    // MARK: Impostazioni

    private func settings(of target: Node, name: String) -> BuildSettings {
        var result = BuildSettings()
        func push(_ values: [String: String]) { if !values.isEmpty { result.push(values, configuration: configuration) } }

        var defaults = ProjectDefaults.settings(target: name, project: spec["name"]?.string ?? "Project", directory: base, configuration: configuration)
        // Valori che XcodeGen aggiunge da sé.
        defaults["TARGETED_DEVICE_FAMILY"] = "1,2"
        defaults["ASSETCATALOG_COMPILER_APPICON_NAME"] = "AppIcon"
        if configuration.lowercased().contains("debug") { defaults["SWIFT_ACTIVE_COMPILATION_CONDITIONS"] = "DEBUG" }
        if let prefix = spec["options"]?["bundleIdPrefix"]?.string {
            defaults["PRODUCT_BUNDLE_IDENTIFIER"] = prefix + "." + name.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") ? String($0) : "-" }.joined()
        }
        if let language = spec["options"]?["developmentLanguage"]?.string { defaults["DEVELOPMENT_LANGUAGE"] = language }
        push(defaults)
        if let version = iosVersion(spec["options"]?["deploymentTarget"]) { push(["IPHONEOS_DEPLOYMENT_TARGET": version]) }

        for owner in [spec, target] {
            if let file = owner["configFiles"]?.dictionary.flatMap({ ProjectDefaults.pick(configuration, among: $0.sorted { $0.key < $1.key }) { $0.key } })?.value.string {
                push(BuildSettings.xcconfig(at: base.appendingPathComponent(file), root: root))
            }
            if owner == target, let version = iosVersion(owner["deploymentTarget"]) { push(["IPHONEOS_DEPLOYMENT_TARGET": version]) }
            for level in Self.levels(owner["settings"], groups: spec["settingGroups"]?.dictionary ?? [:], configuration: configuration, depth: 0) { push(level) }
        }
        return result
    }

    private func iosVersion(_ node: Node?) -> String? { node?["iOS"]?.string ?? node?.string }

    /// `settings:` può essere un elenco diretto di valori o divisa in `base`, `configs` e `groups`.
    private static func levels(_ settings: Node?, groups: [String: Node], configuration: String, depth: Int) -> [[String: String]] {
        guard depth < 8, let settings, let values = settings.dictionary else { return [] }
        guard values["base"]?.dictionary != nil || values["configs"]?.dictionary != nil || values["groups"] != nil else {
            return [values.compactMapValues(\.setting)]
        }
        var result: [[String: String]] = []
        for group in settings["groups"]?.strings ?? [] { result += levels(groups[group], groups: groups, configuration: configuration, depth: depth + 1) }
        result.append((settings["base"]?.dictionary ?? [:]).compactMapValues(\.setting))
        for (name, config) in (settings["configs"]?.dictionary ?? [:]).sorted(by: { $0.key < $1.key }) where matches(name, configuration) {
            result += levels(config, groups: groups, configuration: configuration, depth: depth + 1)
        }
        return result
    }

    private static func matches(_ name: String, _ configuration: String) -> Bool {
        configuration.lowercased() == name.lowercased() || configuration.lowercased().contains(name.lowercased())
    }

    // MARK: Pacchetti

    private func packages() -> [PackageReference] {
        var result: [PackageReference] = []
        for (name, package) in (spec["packages"]?.dictionary ?? [:]).sorted(by: { $0.key < $1.key }) {
            if let path = package["path"]?.string {
                result.append(.init(name: name, location: .local(base.appendingPathComponent(path).standardizedFileURL)))
                continue
            }
            guard let url = package["url"]?.string ?? package["github"]?.string.map({ "https://github.com/\($0)" }) else { continue }
            result.append(.init(name: name, location: .remote(url: url, requirement: Self.requirement(package))))
        }
        for path in spec["localPackages"]?.strings ?? [] {
            result.append(.init(name: (path as NSString).lastPathComponent, location: .local(base.appendingPathComponent(path).standardizedFileURL)))
        }
        return result
    }

    private static func requirement(_ package: Node) -> PackageManifest.Dependency.Requirement {
        let kinds: [(String, String)] = [("branch", "branch"), ("revision", "revision"), ("exactVersion", "exactVersion"), ("version", "exactVersion"),
                                         ("minorVersion", "upToNextMinorVersion"), ("from", "upToNextMajorVersion"), ("majorVersion", "upToNextMajorVersion")]
        for (key, kind) in kinds {
            if let value = package[key]?.string { return PackageNames.requirement(kind: kind, minimum: value, maximum: nil) }
        }
        return PackageNames.requirement(kind: "versionRange", minimum: package["minVersion"]?.string, maximum: package["maxVersion"]?.string)
    }
}
