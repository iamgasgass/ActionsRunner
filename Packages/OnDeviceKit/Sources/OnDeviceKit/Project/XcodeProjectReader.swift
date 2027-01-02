import Foundation

/// Legge target, file, impostazioni e pacchetti da `project.pbxproj`, o da `project.xcproj` (`XcodeJSONProject`).
struct XcodeProjectReader {
    private let objects: [String: Node]
    private let file: URL
    private let project: Node
    /// Cartella che contiene il `.xcodeproj`.
    private let base: URL
    private let root: URL
    private let overlay: URL?
    private let configuration: String
    private let projectName: String
    /// Percorso di ogni file e gruppo, calcolato risalendo i gruppi.
    private var parents: [String: String] = [:]

    init(project file: URL, root: URL, overlay: URL? = nil, configuration: String) throws {
        let json = file.appendingPathComponent("project.xcproj"), isJSON = FileManager.default.fileExists(atPath: json.path)
        let data = try Data(contentsOf: isJSON ? json : file.appendingPathComponent("project.pbxproj"))
        guard data.count < 64 << 20 else { throw OnDeviceError("\(file.lastPathComponent) è troppo grande.") }
        let tree: (objects: [String: Node]?, root: String?)
        if isJSON { tree = try XcodeJSONProject.translate(String(decoding: data, as: UTF8.self), base: file.deletingLastPathComponent().standardizedFileURL) } else {
            let old = try OpenStepParser.parse(String(decoding: data, as: UTF8.self))
            tree = (old["objects"]?.dictionary, old["rootObject"]?.string)
        }
        guard let objects = tree.objects, let id = tree.root, let project = objects[id] else {
            throw OnDeviceError("\(file.lastPathComponent) non contiene un progetto valido.")
        }
        self.objects = objects
        self.file = file
        self.project = project
        self.root = root
        self.overlay = overlay
        self.configuration = configuration
        projectName = file.deletingPathExtension().lastPathComponent
        base = file.deletingLastPathComponent().appendingPathComponent(project["projectDirPath"]?.string ?? "").standardizedFileURL
        for (id, object) in objects {
            for child in object["children"]?.strings ?? [] { parents[child] = id }
        }
    }

    func read(path: String) throws -> AppProject {
        var result = AppProject(source: .xcodeProject(path), root: root)
        result.packages = packages()
        result.name = projectName
        let own = produced()
        result.targets = own.map(\.target)
        LinkedProjects(root: root, overlay: overlay, configuration: configuration).complete(&result, at: file, own: own, references: references())
        return result
    }

    /// I target del progetto con il file che producono.
    func produced() -> [LinkedProjects.Produced] {
        (project["targets"]?.strings ?? []).compactMap { id in
            guard let target = objects[id], ["PBXNativeTarget", "PBXAggregateTarget"].contains(target["isa"]?.string) else { return nil }
            let read = read(target, id: id)
            let reference = target["productReference"]?.string.flatMap { objects[$0] }, type = target["productType"]?.string ?? ""
            // Il formato nuovo non scrive il prodotto: si ricava dal nome.
            let name: String? = (read.kind != .library ? nil : type.contains("library.static") ? "lib\(read.productName).a" : type.contains("library") ? "lib\(read.productName).dylib" : "\(read.productName).framework")
            return .init(products: [reference?["path"]?.string, reference?["name"]?.string, name].compactMap { $0.map { ($0 as NSString).lastPathComponent } }, target: read)
        }
    }

    /// I progetti inseriti in questo.
    func references() -> [URL] {
        let declared = (project["projectReferences"]?.array ?? []).compactMap { $0["ProjectRef"]?.string }
        let files = objects.filter { $0.value["isa"]?.string == "PBXFileReference" && ($0.value["path"]?.string ?? "").hasSuffix(".xcodeproj") }.keys.sorted()
        return (declared + files.filter { !declared.contains($0) }).compactMap { url(of: $0) }
    }

    // MARK: Target

    private func read(_ target: Node, id: String) -> ProjectTarget {
        let name = target["name"]?.string ?? "App"
        var result = ProjectTarget(name: name, kind: target["isa"]?.string == "PBXAggregateTarget" ? .aggregate : Self.kind(target["productType"]?.string))
        result.isResourceBundle = target["productType"]?.string == "com.apple.product-type.bundle"
        result.isExtensionKit = target["productType"]?.string == "com.apple.product-type.extensionkit-extension"
        result.settings = settings(of: target, name: name)
        for file in [project, target].compactMap({ chosenConfiguration(of: $0)?["baseConfigurationReference"]?.string.flatMap { url(of: $0) } }) {
            if !FileManager.default.fileExists(atPath: file.path), ProjectPaths.isInside(file, root: root) { result.missingConfigurations.append(file) }
        }
        var isCompiled = false
        for phaseID in target["buildPhases"]?.strings ?? [] {
            guard let phase = objects[phaseID] else { continue }
            let refs = (phase["files"]?.strings ?? []).compactMap { objects[$0] }
            switch phase["isa"]?.string {
            case "PBXSourcesBuildPhase": isCompiled = true; refs.forEach { add($0, to: &result, asResource: false) }
            case "PBXResourcesBuildPhase": refs.forEach { add($0, to: &result, asResource: true) }
            case "PBXHeadersBuildPhase": refs.forEach { addHeader($0, to: &result) }
            case "PBXCopyFilesBuildPhase" where ["10", "13"].contains(phase["dstSubfolderSpec"]?.string) || phase["dstPath"]?.string?.hasPrefix("$(EXTENSIONS_FOLDER_PATH)") == true:
                for ref in refs where appliesToIOS(ref) {
                    // Il prodotto di un altro target: Xcode lo compila anche se la dipendenza non è scritta.
                    if let product = ref["fileRef"]?.string.flatMap({ objects[$0] }), product["sourceTree"]?.string == "BUILT_PRODUCTS_DIR", let path = product["path"]?.string { result.linkedProducts.append((path as NSString).lastPathComponent) }
                    else if phase["dstSubfolderSpec"]?.string == "10" { embed(ref, in: &result) }
                }
            case "PBXCopyFilesBuildPhase":
                // Nella cartella dell'app (1) o tra le risorse (7), che su iOS è la stessa. Framework ed estensioni si inseriscono da sé.
                guard ["1", "7"].contains(phase["dstSubfolderSpec"]?.string), !(phase["runOnlyForDeploymentPostprocessing"]?.bool ?? false) else { break }
                for ref in refs { copy(ref, into: result.settings.expand(phase["dstPath"]?.string ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/")), of: &result) }
            case "PBXFrameworksBuildPhase": refs.forEach { link($0, to: &result) }
            case "PBXShellScriptBuildPhase":
                result.scripts.append(BuildScript(name: phase["name"]?.string ?? "Run Script", shell: phase["shellPath"]?.string ?? "/bin/sh", text: phase["shellScript"]?.string ?? "", inputs: phase["inputPaths"]?.strings ?? [],
                                                  outputs: phase["outputPaths"]?.strings ?? [], inputLists: phase["inputFileListPaths"]?.strings ?? [], outputLists: phase["outputFileListPaths"]?.strings ?? [],
                                                  isAfterCompile: isCompiled, onlyInstalling: phase["runOnlyForDeploymentPostprocessing"]?.bool ?? false))
            default: break
            }
        }
        for productID in target["packageProductDependencies"]?.strings ?? [] { addProduct(productID, to: &result) }
        for dependencyID in target["dependencies"]?.strings ?? [] {
            guard let dependency = objects[dependencyID], appliesToIOS(dependency) else { continue }
            if let other = dependency["target"]?.string.flatMap({ objects[$0] })?["name"]?.string { result.dependencies.append(other) }
            else if let other = dependency["targetProxy"]?.string.flatMap({ objects[$0] })?["remoteInfo"]?.string ?? dependency["name"]?.string, dependency["productRef"] == nil { result.remoteDependencies.append(other) }
            if let productID = dependency["productRef"]?.string { addProduct(productID, to: &result) }
        }
        addSynchronizedFolders(targetID: id, phases: target["buildPhases"]?.strings ?? [], owned: target["fileSystemSynchronizedGroups"]?.strings ?? [], to: &result)
        // Quelle anche collegate sono già nell'elenco.
        let linked = Set(result.binaries.filter { !$0.isOnlyEmbedded }.map(\.url))
        result.binaries.removeAll { $0.isOnlyEmbedded && linked.contains($0.url) }
        return result
    }

    private static func kind(_ productType: String?) -> ProjectTarget.Kind {
        switch productType ?? "" {
        case "com.apple.product-type.application", "com.apple.product-type.application.on-demand-install-capable": .app
        case "com.apple.product-type.framework", "com.apple.product-type.framework.static", "com.apple.product-type.library.static",
             "com.apple.product-type.library.dynamic": .library
        case let type where type.contains("extension"): .appExtension
        default: .other
        }
    }

    private func add(_ buildFile: Node, to target: inout ProjectTarget, asResource: Bool) {
        guard appliesToIOS(buildFile), let id = buildFile["fileRef"]?.string, let reference = objects[id] else { return }
        switch reference["isa"]?.string {
        case "PBXVariantGroup", "XCVersionGroup":
            if reference["isa"]?.string == "XCVersionGroup", let url = url(of: id) { target.files.add(url, root: root); return }
            for child in reference["children"]?.strings ?? [] {
                if let url = url(of: child) { add(url, to: &target, asResource: asResource) }
            }
        default:
            guard let url = url(of: id) else { return }
            let type = reference["lastKnownFileType"]?.string ?? reference["explicitFileType"]?.string ?? ""
            let prepared = type == "folder" && !FileManager.default.fileExists(atPath: url.path) ? overlay.flatMap { ProjectPaths.prepared(url, root: root, overlay: $0) } : nil
            if type == "folder", ProjectPaths.isDirectory(url) {
                target.files.addFolder(url, as: url.lastPathComponent, root: root)
            } else if let prepared, let overlay, ProjectPaths.isDirectory(prepared) {
                target.files.addFolder(prepared, as: url.lastPathComponent, root: overlay)
            } else {
                add(url, to: &target, asResource: asResource)
                if !asResource, let flags = buildFile["settings"]?["COMPILER_FLAGS"]?.string { target.files.flags[url.standardizedFileURL] = BuildSettings.split(flags) }
            }
        }
    }

    private func copy(_ buildFile: Node, into folder: String, of target: inout ProjectTarget) {
        guard appliesToIOS(buildFile), let url = buildFile["fileRef"]?.string.flatMap({ url(of: $0) }) else { return }
        copy(url, into: folder, of: &target)
    }

    private func copy(_ url: URL, into folder: String, of target: inout ProjectTarget) {
        guard ProjectPaths.isInside(url, root: root) else { return }
        if FileManager.default.fileExists(atPath: url.path) { target.files.copy(url, into: folder, root: root) } else if let overlay, let prepared = ProjectPaths.prepared(url, root: root, overlay: overlay) {
            target.files.copy(prepared, into: folder, root: overlay)
        } else { target.missing.append(url) }
    }

    /// "Embed Frameworks". I framework degli altri target e dei pacchetti si inseriscono da sé.
    private func embed(_ buildFile: Node, in target: inout ProjectTarget) {
        guard appliesToIOS(buildFile), let url = buildFile["fileRef"]?.string.flatMap({ url(of: $0) }) else { return }
        embed(url, in: &target)
    }

    private func embed(_ url: URL, in target: inout ProjectTarget) {
        guard TargetFiles.binary.contains(url.pathExtension.lowercased()), !target.binaries.contains(where: { $0.url == url }) else { return }
        target.binaries.append(BinaryReference(url: url, isOnlyEmbedded: true))
    }

    private func addHeader(_ buildFile: Node, to target: inout ProjectTarget) {
        guard appliesToIOS(buildFile), let url = buildFile["fileRef"]?.string.flatMap({ url(of: $0) }), FileManager.default.fileExists(atPath: url.path) else { return }
        target.files.add(url, root: root)
        // Anche quelli privati si possono includere, scrivendone il nome.
        if !Set(buildFile["settings"]?["ATTRIBUTES"]?.strings ?? []).isDisjoint(with: ["Public", "Private"]) { target.files.addPublicHeader(url) }
    }

    private func add(_ url: URL, to target: inout ProjectTarget, asResource: Bool) {
        guard !FileManager.default.fileExists(atPath: url.path), ProjectPaths.isInside(url, root: root) else { target.files.add(url, root: root, forceResource: asResource); return }
        if let overlay, let prepared = ProjectPaths.prepared(url, root: root, overlay: overlay) { target.files.add(prepared, root: overlay, forceResource: asResource); return }
        target.missing.append(url)
    }

    private func appliesToIOS(_ buildFile: Node) -> Bool {
        let filters = (buildFile["platformFilters"]?.strings ?? []) + (buildFile["platformFilter"]?.strings ?? [])
        return filters.isEmpty || filters.contains("ios")
    }

    private func link(_ buildFile: Node, to target: inout ProjectTarget) {
        guard appliesToIOS(buildFile) else { return }
        if let product = buildFile["productRef"]?.string { addProduct(product, to: &target); return }
        guard let id = buildFile["fileRef"]?.string, let reference = objects[id] else { return }
        let path = reference["path"]?.string ?? reference["name"]?.string ?? ""
        let name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        let isWeak = (buildFile["settings"]?["ATTRIBUTES"]?.strings ?? []).contains("Weak")
        switch reference["sourceTree"]?.string {
        case "BUILT_PRODUCTS_DIR": if !path.isEmpty { target.linkedProducts.append((path as NSString).lastPathComponent) }  // un altro target, anche di un altro progetto
        case "SDKROOT", "DEVELOPER_DIR":
            if path.hasSuffix(".framework") { if isWeak { target.weakFrameworks.append(name) } else { target.frameworks.append(name) } }
            else if let library = Self.systemLibrary(path) { target.systemLibraries.append(library) }
        default:
            if path.hasPrefix("System/Library/Frameworks/") { target.frameworks.append(name) }
            else if path.hasPrefix("usr/lib/"), let library = Self.systemLibrary(path) { target.systemLibraries.append(library) }
            else if !path.isEmpty, let url = url(of: id) { target.binaries.append(BinaryReference(url: url)) }
        }
    }

    /// `usr/lib/libc++.tbd` → `c++`.
    static func systemLibrary(_ path: String) -> String? {
        let file = (path as NSString).lastPathComponent as NSString
        guard ["tbd", "dylib"].contains(file.pathExtension), file.hasPrefix("lib") else { return nil }
        return String(file.deletingPathExtension.dropFirst(3))
    }

    private func addProduct(_ id: String, to target: inout ProjectTarget) {
        guard let product = objects[id], let raw = product["productName"]?.string else { return }
        // I plugin di build compaiono come "plugin:Nome".
        let package = product["package"]?.string.flatMap { objects[$0] }.flatMap(Self.packageName)
        guard !raw.hasPrefix("plugin:") else {
            let plugin = ProjectTarget.Product(name: String(raw.dropFirst(7)), package: package)
            if !BuildPlugins.onlyChecks(raw), !target.plugins.contains(plugin) { target.plugins.append(plugin) }
            return
        }
        let entry = ProjectTarget.Product(name: raw, package: package)
        if !target.products.contains(entry) { target.products.append(entry) }
    }

    /// Cartelle sincronizzate di Xcode 16: ogni file che contengono appartiene al target, salvo le eccezioni.
    private func addSynchronizedFolders(targetID: String, phases: [String], owned: [String], to target: inout ProjectTarget) {
        for (id, group) in objects.sorted(by: { $0.key < $1.key }) where group["isa"]?.string == "PBXFileSystemSynchronizedRootGroup" {
            var listed: Set<String> = [], visible: Set<String> = [], flags: [String: String] = [:], others: Set<String> = [], placed: [(phase: Node, members: [String])] = []
            for exceptionID in group["exceptions"]?.strings ?? [] {
                guard let set = objects[exceptionID] else { continue }
                // File destinati a una fase precisa, invece che a quella adatta al loro tipo.
                let phase = set["buildPhase"]?.string
                guard phase.map(phases.contains) ?? (set["target"]?.string == targetID) else { continue }
                for (path, platforms) in set["platformFiltersByRelativePath"]?.dictionary ?? [:] where !appliesToIOS(.dictionary(["platformFilters": platforms])) { others.insert(path) }
                if let phase { placed.append((objects[phase] ?? .null, set["membershipExceptions"]?.strings ?? [])); continue }
                listed.formUnion(set["membershipExceptions"]?.strings ?? [])
                visible.formUnion((set["publicHeaders"]?.strings ?? []) + (set["privateHeaders"]?.strings ?? []))
                flags.merge((set["additionalCompilerFlagsByRelativePath"]?.dictionary ?? [:]).compactMapValues(\.string)) { $1 }
            }
            // Per chi possiede la cartella le eccezioni sono file esclusi, per gli altri target sono i file inclusi.
            let isOwner = owned.contains(id)
            guard isOwner || !listed.isEmpty || !placed.isEmpty, let folder = url(of: id) else { continue }
            let explicit = group["explicitFolders"]?.strings ?? []
            func contains(_ set: Set<String>, _ path: String) -> Bool { set.contains(path) || set.contains { path.hasPrefix($0 + "/") } }
            let special = Set(placed.flatMap(\.members)).union(others)
            func isMember(_ path: String) -> Bool { contains(listed, path) != isOwner && !contains(special, path) }
            for (phase, members) in placed {
                for path in members where !contains(others, path) { place(folder.appendingPathComponent(path).standardizedFileURL, in: phase, of: &target) }
            }
            for (relative, url) in FileTree.items(in: folder, root: root) {
                if explicit.contains(where: { relative.hasPrefix($0 + "/") }) { continue }
                guard isMember(relative) else { continue }
                target.files.add(url, root: root)
                if visible.contains(relative) { target.files.addPublicHeader(url) }
                if let words = flags[relative] { target.files.flags[url.standardizedFileURL] = BuildSettings.split(words) }
            }
            if let overlay, let prepared = ProjectPaths.prepared(folder, root: root, overlay: overlay) {
                for (relative, url) in FileTree.items(in: prepared, root: overlay) where isMember(relative) {
                    if !FileManager.default.fileExists(atPath: folder.appendingPathComponent(relative).path) { target.files.add(url, root: overlay) }
                }
            }
            if isOwner {
                target.folders.append(folder)
                for path in explicit { target.files.addFolder(folder.appendingPathComponent(path), as: (path as NSString).lastPathComponent, root: root) }
            }
        }
    }

    /// Un file di una cartella sincronizzata assegnato a una fase precisa.
    private func place(_ url: URL, in phase: Node, of target: inout ProjectTarget) {
        switch phase["isa"]?.string {
        case "PBXSourcesBuildPhase": add(url, to: &target, asResource: false)
        case "PBXResourcesBuildPhase": add(url, to: &target, asResource: true)
        case "PBXFrameworksBuildPhase": target.binaries.append(BinaryReference(url: url))
        case "PBXCopyFilesBuildPhase":
            switch phase["dstSubfolderSpec"]?.string {
            case "10": embed(url, in: &target)
            case "1", "7": copy(url, into: target.settings.expand(phase["dstPath"]?.string ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/")), of: &target)
            default: break
            }
        default: break
        }
    }

    // MARK: Percorsi

    private func url(of id: String) -> URL? { place(of: id).map { ProjectPaths.onDisk($0, root: root) } }

    private func place(of id: String, depth: Int = 0) -> URL? {
        guard depth < 64, let object = objects[id] else { return nil }
        let path = object["path"]?.string
        switch object["sourceTree"]?.string ?? "<group>" {
        case "<absolute>", "SDKROOT", "DEVELOPER_DIR", "BUILT_PRODUCTS_DIR": return nil
        case "SOURCE_ROOT": return base.appendingPathComponent(path ?? "").standardizedFileURL
        default:
            let parent = parents[id].flatMap { place(of: $0, depth: depth + 1) } ?? base
            return path.map { parent.appendingPathComponent($0).standardizedFileURL } ?? parent
        }
    }

    // MARK: Impostazioni

    private func settings(of target: Node, name: String) -> BuildSettings {
        var result = BuildSettings()
        result.push(ProjectDefaults.settings(target: name, project: projectName, directory: base, configuration: configuration), configuration: configuration)
        for owner in [project, target] {
            guard let config = chosenConfiguration(of: owner) else { continue }
            // Le condizioni `[config=…]` si riferiscono al nome vero, che può essere "Debug Dev".
            let configuration = config["name"]?.string ?? configuration
            if let file = config["baseConfigurationReference"]?.string.flatMap({ url(of: $0) }) {
                result.push(BuildSettings.xcconfig(at: file, root: root, overlay: overlay), configuration: configuration)
            } else if let anchor = config["baseConfigurationReferenceAnchor"]?.string.flatMap({ url(of: $0) }),
                      let relative = config["baseConfigurationReferenceRelativePath"]?.string {
                result.push(BuildSettings.xcconfig(at: anchor.appendingPathComponent(relative), root: root, overlay: overlay), configuration: configuration)
            }
            result.push((config["buildSettings"]?.dictionary ?? [:]).compactMapValues(\.setting), configuration: configuration)
        }
        return result
    }

    private func chosenConfiguration(of owner: Node) -> Node? {
        guard let list = owner["buildConfigurationList"]?.string.flatMap({ objects[$0] }) else { return nil }
        let configs = (list["buildConfigurations"]?.strings ?? []).compactMap { objects[$0] }
        return ProjectDefaults.pick(configuration, among: configs) { $0["name"]?.string ?? "" }
    }

    // MARK: Pacchetti

    private static func packageName(_ reference: Node) -> String? {
        if let url = reference["repositoryURL"]?.string { return PackageNames.name(ofURL: url) }
        return reference["relativePath"]?.string.map { ($0 as NSString).lastPathComponent }
    }

    func packages() -> [PackageReference] {
        var result: [PackageReference] = []
        for (_, object) in objects.sorted(by: { $0.key < $1.key }) {
            switch object["isa"]?.string {
            case "XCRemoteSwiftPackageReference":
                guard let url = object["repositoryURL"]?.string else { continue }
                result.append(.init(name: PackageNames.name(ofURL: url), location: .remote(url: url, requirement: requirement(object["requirement"]))))
            case "XCLocalSwiftPackageReference":
                guard let path = object["relativePath"]?.string else { continue }
                result.append(.init(name: (path as NSString).lastPathComponent, location: .local(base.appendingPathComponent(path).standardizedFileURL)))
            default: continue
            }
        }
        // Prima di Xcode 15 i pacchetti locali erano semplici riferimenti a cartelle con un Package.swift.
        for (id, object) in objects.sorted(by: { $0.key < $1.key }) where object["isa"]?.string == "PBXFileReference" {
            guard let url = url(of: id), FileManager.default.fileExists(atPath: url.appendingPathComponent("Package.swift").path),
                  !result.contains(where: { $0.location == .local(url) }) else { continue }
            result.append(.init(name: url.lastPathComponent, location: .local(url)))
        }
        return result
    }

    private func requirement(_ node: Node?) -> PackageManifest.Dependency.Requirement {
        let kind = node?["kind"]?.string ?? ""
        // Branch e commit stanno nella chiave che ha il nome del tipo.
        return PackageNames.requirement(kind: kind, minimum: ["branch", "revision"].contains(kind) ? node?[kind]?.string : node?["minimumVersion"]?.string ?? node?["version"]?.string,
                                        maximum: node?["maximumVersion"]?.string)
    }
}

enum PackageNames {
    static func name(ofURL url: String) -> String {
        var name = (url.split(separator: "/").last.map(String.init) ?? url)
        if name.lowercased().hasSuffix(".git") { name.removeLast(4) }
        return name
    }

    static func requirement(kind: String, minimum: String?, maximum: String?) -> PackageManifest.Dependency.Requirement {
        func version(_ text: String?) -> SemanticVersion? { text.flatMap { SemanticVersion(written: $0) } }
        switch kind {
        case "branch", "revision": return .reference(minimum ?? "", isRevision: kind == "revision")
        default: break
        }
        guard let lower = version(minimum) else { return .unsupported("la versione richiesta non è leggibile") }
        switch kind {
        case "exactVersion": return .versions(.exact(lower))
        case "upToNextMinorVersion": return .versions(.upToNextMinor(from: lower))
        case "versionRange":
            guard let upper = version(maximum) else { return .unsupported("la versione richiesta non è leggibile") }
            return .versions(.range(lower, upTo: upper, inclusive: false))
        default: return .versions(.upToNextMajor(from: lower))
        }
    }
}

enum ProjectDefaults {
    static func settings(target: String, project: String, directory: URL, configuration: String) -> [String: String] {
        ["TARGET_NAME": target, "TARGETNAME": target, "PROJECT_NAME": project, "PROJECT": project, "CONFIGURATION": configuration,
         "PRODUCT_NAME": "$(TARGET_NAME)", "EXECUTABLE_NAME": "$(PRODUCT_NAME)", "PRODUCT_MODULE_NAME": "$(PRODUCT_NAME:c99extidentifier)",
         "SRCROOT": directory.path, "PROJECT_DIR": directory.path, "SOURCE_ROOT": directory.path,
         "PLATFORM_NAME": "iphoneos", "EFFECTIVE_PLATFORM_NAME": "-iphoneos", "SDK_NAME": "iphoneos", "ARCHS": "arm64",
         "PRODUCT_BUNDLE_PACKAGE_TYPE": "APPL", "DEVELOPMENT_LANGUAGE": "en", "SWIFT_VERSION": "5.0"]
    }

    /// La configurazione con il nome voluto, altrimenti una che lo contiene ("Debug Dev"), altrimenti la prima.
    static func pick<T>(_ wanted: String, among items: [T], name: (T) -> String) -> T? {
        items.first { name($0).caseInsensitiveCompare(wanted) == .orderedSame }
            ?? items.first { name($0).lowercased().contains(wanted.lowercased()) } ?? items.first
    }
}
