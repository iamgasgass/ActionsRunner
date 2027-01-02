import Foundation

/// Legge un `project.yml` di XcodeGen. Il testo YAML lo interpreta l'app (`parse`), che ha già un lettore completo.
struct XcodeGenReader {
    typealias Parser = (String) throws -> Node

    private let spec: Node
    private let base: URL
    private let root: URL
    private let overlay: URL?
    private let configuration: String

    /// - variables: le variabili d'ambiente con cui il progetto viene generato su GitHub.
    init(file: URL, root: URL, overlay: URL? = nil, configuration: String, variables: [String: String] = [:], parse: Parser) throws {
        self.root = root
        self.overlay = overlay
        self.configuration = configuration
        base = file.deletingLastPathComponent()
        spec = try Self.load(file, root: root, variables: variables, parse: parse, depth: 0)
        guard spec["targets"]?.dictionary != nil else { throw OnDeviceError("\(file.lastPathComponent) non definisce alcun target.") }
    }

    func read(path: String) throws -> AppProject {
        var result = AppProject(source: .xcodeGen(path), root: root)
        result.packages = packages()
        result.name = spec["name"]?.string
        for (name, raw) in (spec["targets"]?.dictionary ?? [:]).sorted(by: { $0.key < $1.key }) {
            let target = Self.applyTemplates(to: raw, name: name, templates: spec["targetTemplates"]?.dictionary ?? [:])
            guard Self.isForIOS(target) else { continue }
            result.targets.append(try read(target, name: name))
        }
        for (name, raw) in (spec["aggregateTargets"]?.dictionary ?? [:]).sorted(by: { $0.key < $1.key }) {
            var target = ProjectTarget(name: name, kind: .aggregate)
            target.settings = settings(of: raw, name: name)
            target.dependencies = raw["targets"]?.strings ?? []
            target.scripts = (raw["buildScripts"]?.array ?? []).map { script($0, isAfterCompile: false) }
            result.targets.append(target)
        }
        return result
    }

    // MARK: Caricamento e fusione

    private static func load(_ file: URL, root: URL, variables: [String: String], parse: Parser, depth: Int) throws -> Node {
        guard depth < 8, ProjectPaths.isInside(file, root: root) else { throw OnDeviceError("include non valido: \(file.lastPathComponent).") }
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { throw OnDeviceError("\(file.lastPathComponent) non è leggibile.") }
        let own = replace(try parse(text)) { variables[$0] }
        var merged = Node.dictionary([:])
        let includes = own["include"]?.array ?? own["include"].map { [$0] } ?? []
        for include in includes {
            // Una variabile d'ambiente non definita lascia l'include disattivato, come in XcodeGen.
            if let enable = include["enable"], !(enable.bool ?? false) { continue }
            guard let path = include["path"]?.string ?? include.string else { continue }
            let url = file.deletingLastPathComponent().appendingPathComponent(path)
            var part = try load(url, root: root, variables: variables, parse: parse, depth: depth + 1)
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

    /// `${NOME}`: variabili d'ambiente e attributi dei modelli. Un nome sconosciuto resta com'è.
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
        result.isExtensionKit = target["type"]?.string == "extensionkit-extension"
        result.settings = settings(of: target, name: name)
        result.infoProperties = target["info"]?["properties"]?.dictionary ?? [:]
        if let path = target["info"]?["path"]?.string, result.settings["INFOPLIST_FILE"] == nil {
            result.settings.pushDefaults(["INFOPLIST_FILE": path])
        }
        for file in [spec, target].compactMap(configurationFile).map({ ProjectPaths.onDisk(base.appendingPathComponent($0), root: root) }) where !FileManager.default.fileExists(atPath: file.path) {
            result.missingConfigurations.append(file)
        }
        let sources = target["sources"]?.array ?? target["sources"].map { [$0] } ?? []
        for source in sources { addSource(source, to: &result, infoPlist: result.settings["INFOPLIST_FILE"]) }
        for dependency in target["dependencies"]?.array ?? [] { add(dependency, to: &result) }
        for key in ["preBuildScripts", "prebuildScripts", "postCompileScripts", "postBuildScripts", "postbuildScripts"] {
            result.scripts += (target[key]?.array ?? []).map { script($0, isAfterCompile: key.hasPrefix("post")) }
        }
        for plugin in target["buildToolPlugins"]?.array ?? [] { let name = plugin["plugin"]?.string ?? "plugin"; if !BuildPlugins.onlyChecks(name) { result.plugins.append(.init(name: name, package: plugin["package"]?.string)) } }
        return result
    }

    private func script(_ script: Node, isAfterCompile: Bool) -> BuildScript {
        // Con `path` lo script sta in un file, che XcodeGen copia nel progetto.
        let file = script["path"]?.string.map { base.appendingPathComponent($0) }.flatMap { ProjectPaths.isInside($0, root: root) ? try? String(contentsOf: $0, encoding: .utf8) : nil }
        return BuildScript(name: script["name"]?.string ?? "Run Script", shell: script["shell"]?.string ?? "/bin/sh", text: script["script"]?.string ?? file, inputs: script["inputFiles"]?.strings ?? [],
                           outputs: script["outputFiles"]?.strings ?? [], inputLists: script["inputFileLists"]?.strings ?? [], outputLists: script["outputFileLists"]?.strings ?? [],
                           isAfterCompile: isAfterCompile, onlyInstalling: script["runOnlyWhenInstalling"]?.bool ?? false)
    }

    private func addSource(_ source: Node, to target: inout ProjectTarget, infoPlist: String?) {
        guard let path = source.string ?? source["path"]?.string else { return }
        let url = ProjectPaths.onDisk(base.appendingPathComponent(path), root: root)
        let phase = source["buildPhase"]?.string
        let copy = source["buildPhase"]?["copyFiles"]
        guard phase != "none", source["buildPhase"]?.dictionary == nil || ["wrapper", "resources"].contains(copy?["destination"]?.string), ProjectPaths.isInside(url, root: root) else { return }
        let exists = FileManager.default.fileExists(atPath: url.path), prepared = ProjectPaths.prepared(url, root: root, overlay: overlay)
        if exists { addSource(source, at: url, root: root, to: &target, infoPlist: infoPlist) }
        if let prepared, let overlay, !exists || ProjectPaths.isDirectory(url) { addSource(source, at: prepared, root: overlay, to: &target, infoPlist: infoPlist) }
        if !exists, prepared == nil { if source["optional"]?.bool ?? false { target.awaited.append(url) } else { target.missing.append(url) } }
        if exists, ProjectPaths.isDirectory(url) { target.folders.append(url) }
    }

    /// - root: la cartella a cui appartiene `url`: il progetto o i file preparati.
    private func addSource(_ source: Node, at url: URL, root: URL, to target: inout ProjectTarget, infoPlist: String?) {
        let phase = source["buildPhase"]?.string
        let isResource = phase == "resources"
        let flags = source["compilerFlags"].map { $0.array != nil ? $0.strings : BuildSettings.split($0.string ?? "") } ?? []
        let visibility = source["headerVisibility"]?.string
        func add(_ item: URL) {
            guard phase != "headers" || TargetFiles.role(of: item) == .header else { return }
            if let copy = source["buildPhase"]?["copyFiles"] { target.files.copy(item, into: target.settings.expand(copy["subpath"]?.string ?? ""), root: root); return }
            target.files.add(item, root: root, forceResource: isResource)
            if !flags.isEmpty, TargetFiles.role(of: item) == .native { target.files.flags[item.standardizedFileURL] = flags }
            if ["public", "private"].contains(visibility), TargetFiles.role(of: item) == .header { target.files.addPublicHeader(item) }
        }
        guard ProjectPaths.isDirectory(url) else { add(url); return }
        if source["type"]?.string == "folder" { target.files.addFolder(url, as: source["name"]?.string ?? url.lastPathComponent, root: root); return }
        if FileTree.packages.contains(url.pathExtension.lowercased()) { target.files.add(url, root: root, forceResource: isResource); return }

        let excludes = (source["excludes"]?.strings ?? []).map(Glob.init), includes = (source["includes"]?.strings ?? []).map(Glob.init)
        let plist = infoPlist.map { base.appendingPathComponent($0).standardizedFileURL.path }
        let items = FileTree.items(in: url, root: root) { relative in !excludes.contains { $0.matches(relative) } }
        for (relative, item) in items where includes.isEmpty || includes.contains(where: { $0.matches(relative) }) {
            // Un file che il progetto contiene ha la precedenza su quello preparato.
            if root != self.root, FileManager.default.fileExists(atPath: self.root.appendingPathComponent(ProjectPaths.relative(item, to: root)).path) { continue }
            if item.standardizedFileURL.path != plist { add(item) }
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
            target.binaries.append(BinaryReference(url: ProjectPaths.onDisk(base.appendingPathComponent(binary), root: root)))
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
        defaults.merge(["CLANG_ENABLE_MODULES": "YES", "CLANG_ENABLE_OBJC_ARC": "YES", "CLANG_ENABLE_OBJC_WEAK": "YES", "CLANG_CXX_LANGUAGE_STANDARD": "gnu++14",
                        "GCC_C_LANGUAGE_STANDARD": "gnu11"]) { $1 }
        if configuration.lowercased().contains("debug") {
            defaults.merge(["SWIFT_ACTIVE_COMPILATION_CONDITIONS": "DEBUG", "GCC_OPTIMIZATION_LEVEL": "0", "GCC_PREPROCESSOR_DEFINITIONS": "DEBUG=1"]) { $1 }
        }
        if let prefix = spec["options"]?["bundleIdPrefix"]?.string {
            defaults["PRODUCT_BUNDLE_IDENTIFIER"] = prefix + "." + name.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") ? String($0) : "-" }.joined()
        }
        if let language = spec["options"]?["developmentLanguage"]?.string { defaults["DEVELOPMENT_LANGUAGE"] = language }
        push(defaults)
        if let version = iosVersion(spec["options"]?["deploymentTarget"]) { push(["IPHONEOS_DEPLOYMENT_TARGET": version]) }

        for owner in [spec, target] {
            if let file = configurationFile(of: owner) {
                push(BuildSettings.xcconfig(at: base.appendingPathComponent(file), root: root, overlay: overlay))
            }
            if owner == target, let version = iosVersion(owner["deploymentTarget"]) { push(["IPHONEOS_DEPLOYMENT_TARGET": version]) }
            for level in Self.levels(owner["settings"], groups: spec["settingGroups"]?.dictionary ?? [:], configuration: configuration, depth: 0) { push(level) }
        }
        return result
    }

    private func configurationFile(of owner: Node) -> String? {
        owner["configFiles"]?.dictionary.flatMap { ProjectDefaults.pick(configuration, among: $0.sorted { $0.key < $1.key }) { $0.key } }?.value.string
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
                result.append(.init(name: name, location: .local(ProjectPaths.onDisk(base.appendingPathComponent(path), root: root))))
                continue
            }
            guard let url = package["url"]?.string ?? package["github"]?.string.map({ "https://github.com/\($0)" }) else { continue }
            result.append(.init(name: name, location: .remote(url: url, requirement: Self.requirement(package))))
        }
        for path in spec["localPackages"]?.strings ?? [] {
            result.append(.init(name: (path as NSString).lastPathComponent, location: .local(ProjectPaths.onDisk(base.appendingPathComponent(path), root: root))))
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
