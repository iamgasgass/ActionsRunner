import Foundation

/// Il formato `project.xcproj`, usato da Xcode 27 al posto di `project.pbxproj`: JSON con virgole finali e commenti.
///
/// Dice le stesse cose in un altro ordine (sono i file a elencare i target a cui appartengono), quindi si traduce negli oggetti di
/// `project.pbxproj` e si legge allo stesso modo. Segue la descrizione pubblicata da Apple in `apple/xcode-project-format`.
struct XcodeJSONProject {
    private var objects: [String: Node] = [:]
    private var count = 0
    private let base: URL
    /// Le fasi di ogni target, per trovare quella a cui appartiene un file.
    private var phases: [(id: String, target: String, kind: String, name: String?)] = []
    private var buildFiles: [String: [Node]] = [:]
    private var groups: [String: [Node]] = [:]
    private var packageIDs: [String: String] = [:]
    /// Gli oggetti dell'albero dei file, per percorso di nomi: le configurazioni li indicano così.
    private var references: [String: String] = [:]
    private var products: [String: String] = [:]

    /// Gli oggetti e l'identificatore del progetto.
    static func translate(_ text: String, base: URL) throws -> (objects: [String: Node], root: String) {
        let project = try RelaxedJSON.parse(text)
        guard project["targets"]?.array != nil || project["files"]?.array != nil else { throw OnDeviceError("project.xcproj non contiene un progetto valido.") }
        var me = XcodeJSONProject(base: base)
        me.build(project)
        return (me.objects, "project")
    }

    private init(base: URL) { self.base = base }

    private mutating func add(_ isa: String, id: String? = nil, _ values: [String: Node?]) -> String {
        count += 1
        // Gli identificatori scritti nel file servono solo a chi li cita: quelli dati qui non vi somigliano.
        let id = id ?? "#\(count)"
        var object = values.compactMapValues { $0 }
        object["isa"] = .string(isa)
        objects[id] = .dictionary(object)
        return id
    }

    private static func list(_ values: [String]) -> Node { .array(values.map(Node.string)) }

    // MARK: Progetto

    private mutating func build(_ project: Node) {
        for package in project["packages"]?.array ?? [] { addPackage(package) }
        let targets = project["targets"]?.array ?? []
        for target in targets { addPhases(target) }
        let children = (project["files"]?.array ?? []).map { addReference($0, path: "") }
        for product in project["imported-products"]?.array ?? [] { addImported(product) }
        let main = add("PBXGroup", ["children": Self.list(children), "sourceTree": .string("<group>")])
        let ids = targets.compactMap { target in target["name"]?.string.map { addTarget(target, name: $0, project: project) } }
        for (id, files) in buildFiles { if var phase = objects[id]?.dictionary { phase["files"] = .array(files); objects[id] = .dictionary(phase) } }
        let configurations = configurations(project, names: names(of: project), settings: project["build-settings"])
        _ = add("PBXProject", id: "project", ["mainGroup": .string(main), "buildConfigurationList": .string(configurations), "targets": Self.list(ids), "projectDirPath": .string("")])
    }

    private func names(of project: Node) -> [String] {
        let names = (project["configurations"]?.array ?? []).compactMap { $0.string ?? $0["name"]?.string }
        // Senza un nome riconosciuto vale quella predefinita, come con Xcode.
        guard let first = project["default-configuration"]?.string else { return names.isEmpty ? ["Release"] : names }
        return [first] + names.filter { $0 != first }
    }

    /// Le impostazioni sono scritte una volta sola: quelle di una configurazione hanno la condizione `[config=Nome]`.
    private mutating func configurations(_ owner: Node, key: String = "configurations", names: [String], settings: Node?) -> String {
        var files: [String: Node] = [:]
        for item in owner[key]?.array ?? [] { if let name = item["name"]?.string { files[name] = item["file"] } }
        let all = names.map { name -> String in
            var values: [String: Node] = ["name": .string(name), "buildSettings": settings ?? .dictionary([:])]
            if let file = files[name] {
                if let anchor = file["anchor"] {
                    values["baseConfigurationReferenceAnchor"] = reference(anchor).map(Node.string)
                    values["baseConfigurationReferenceRelativePath"] = .string(Self.components(file["relative-path"]).joined(separator: "/"))
                } else if let id = reference(file) { values["baseConfigurationReference"] = .string(id) }
            }
            return add("XCBuildConfiguration", values)
        }
        return add("XCConfigurationList", ["buildConfigurations": Self.list(all)])
    }

    /// Un percorso di nomi: una stringa, o un elenco se un nome contiene una barra.
    private static func components(_ node: Node?) -> [String] {
        if let text = node?.string { return text.split(separator: "/", omittingEmptySubsequences: false).map(String.init) }
        return (node?.array ?? []).compactMap { $0.string ?? $0["name"]?.string }
    }

    /// `id:…` o un percorso di nomi.
    private func reference(_ node: Node) -> String? {
        if let text = node.string, text.hasPrefix("id:") { return String(text.dropFirst(3)) }
        return references[Self.components(node).joined(separator: "\u{0}")]
    }

    // MARK: File

    /// `<SDK>/usr/lib/libz.tbd` → la base e il percorso.
    private static func location(_ path: String) -> (tree: String, path: String) {
        for (prefix, tree) in [("<PROJECT>/", "SOURCE_ROOT"), ("<PRODUCTS>/", "BUILT_PRODUCTS_DIR"), ("<SDK>/", "SDKROOT"), ("<DEVELOPER>/", "DEVELOPER_DIR")] where path.hasPrefix(prefix) {
            return (tree, String(path.dropFirst(prefix.count)))
        }
        if path.hasPrefix("<USER:"), let end = path.range(of: ">/") { return (String(path[path.index(path.startIndex, offsetBy: 6)..<end.lowerBound]), String(path[end.upperBound...])) }
        return (path.hasPrefix("/") || path.hasPrefix("~") ? "<absolute>" : "<group>", path.replacingOccurrences(of: "\\<", with: "<"))
    }

    private mutating func addReference(_ item: Node, path parent: String, folder: URL? = nil) -> String {
        let written = item["path"]?.string ?? "", location = Self.location(written), folder = folder ?? base
        let name = item["name"]?.string ?? (location.path as NSString).lastPathComponent, path = parent.isEmpty ? name : parent + "\u{0}" + name
        var values: [String: Node?] = ["sourceTree": .string(location.tree), "path": location.path.isEmpty ? nil : .string(location.path), "name": .string(name)]
        let here = (location.tree == "SOURCE_ROOT" ? base : folder).appendingPathComponent(location.path), kind = item["kind"]?.string ?? "file", id = item["id"]?.string
        func children(_ me: inout Self) -> Node { .array((item["children"]?.array ?? []).map { .string(me.addReference($0, path: path, folder: here)) }) }
        let result: String
        switch kind {
        case "group":
            values["children"] = children(&self)
            result = add("PBXGroup", id: id, values)
        case "variant-group":
            values["children"] = children(&self)
            result = add("PBXVariantGroup", id: id, values)
        case "version-group":
            values["children"] = children(&self)
            result = add("XCVersionGroup", id: id, values)
        case "folder":
            result = addFolder(item, id: id, values)
        default:
            // Una cartella senza tipo è un riferimento a cartella: si copia intera.
            let ext = (location.path as NSString).pathExtension.lowercased()
            let isFolder = item["type"] == nil && !FileTree.packages.contains(ext) && (ProjectPaths.isDirectory(here) || ext.isEmpty && !FileManager.default.fileExists(atPath: here.path))
            values[item["type"] == nil ? "lastKnownFileType" : "explicitFileType"] = item["type"] ?? (isFolder ? .string("folder") : nil)
            result = add("PBXFileReference", id: id, values)
        }
        if references[path] == nil { references[path] = result }
        if location.tree == "BUILT_PRODUCTS_DIR" { products[location.path] = result }
        if kind != "folder" && kind != "group" { for member in item["target-membership"]?.array ?? [] { addMember(member, reference: result) } }
        return result
    }

    /// Le proprietà di un file in una fase: piattaforme, opzioni e attributi.
    private static func properties(_ node: Node) -> [String: Node] {
        var values: [String: Node] = [:], settings: [String: Node] = [:], attributes: [String] = []
        if let platforms = node["platforms"] { values["platformFilters"] = platforms }
        if node["is-weak"]?.bool == true { attributes.append("Weak") }
        if let role = node["header-role"]?.string { attributes.append(role.capitalized) }
        if !attributes.isEmpty { settings["ATTRIBUTES"] = list(attributes) }
        if let flags = node["arguments"] { settings["COMPILER_FLAGS"] = flags }
        if !settings.isEmpty { values["settings"] = .dictionary(settings) }
        return values
    }

    private mutating func addMember(_ member: Node, reference: String) {
        guard let phase = phase(member["build-phase"] ?? member) else { return }
        buildFiles[phase, default: []].append(.string(add("PBXBuildFile", Self.properties(member).merging(["fileRef": .string(reference)]) { $1 })))
    }

    /// `App/copy/Embed Frameworks`, o senza il nome del target se è già noto.
    private func phase(_ node: Node, of target: String? = nil) -> String? {
        if let text = node.string, text.hasPrefix("id:") { return String(text.dropFirst(3)) }
        var parts = Self.components(node)
        if let target { parts.insert(target, at: 0) }
        guard parts.count >= 2 else { return nil }
        let found = phases.filter { $0.target == parts[0] && $0.kind == parts[1] }
        return (parts.count > 2 ? found.first { $0.name == parts[2] } : found.first { $0.name == nil } ?? found.first)?.id
    }

    private mutating func addFolder(_ item: Node, id: String?, _ values: [String: Node?]) -> String {
        var exceptions: [String] = []
        for item in item["membership-exceptions"]?.array ?? [] {
            let members = item["exclusions"] ?? item["inclusions"] ?? .array([])
            var platforms: [String: Node] = [:]
            if let values = item["platforms"]?.dictionary { platforms = values }
            let common: [String: Node?] = ["membershipExceptions": members, "platformFiltersByRelativePath": platforms.isEmpty ? nil : .dictionary(platforms)]
            if let target = item["target"]?.string {
                exceptions.append(add("PBXFileSystemSynchronizedBuildFileExceptionSet", common.merging([
                    "target": .string("target:" + target), "publicHeaders": item["public-headers"], "privateHeaders": item["private-headers"],
                    "additionalCompilerFlagsByRelativePath": item["compiler-flags"]]) { $1 }))
            } else if let phase = item["build-phase"].flatMap({ phase($0) }) {
                exceptions.append(add("PBXFileSystemSynchronizedGroupBuildPhaseMembershipExceptionSet", common.merging(["buildPhase": .string(phase)]) { $1 }))
            }
        }
        let result = add("PBXFileSystemSynchronizedRootGroup", id: id, values.merging(["exceptions": Self.list(exceptions), "explicitFolders": item["opaque-folders"]]) { $1 })
        for target in item["target-membership"]?.strings ?? [] { groups[target, default: []].append(.string(result)) }
        return result
    }

    // MARK: Target

    private mutating func addPhases(_ target: Node) {
        guard let name = target["name"]?.string else { return }
        let classes = ["compile-sources": "PBXSourcesBuildPhase", "frameworks": "PBXFrameworksBuildPhase", "resources": "PBXResourcesBuildPhase", "headers": "PBXHeadersBuildPhase",
                       "copy": "PBXCopyFilesBuildPhase", "script": "PBXShellScriptBuildPhase", "rez": "PBXRezBuildPhase", "apple-script": "PBXAppleScriptBuildPhase", "java-archive": "PBXJavaArchiveBuildPhase"]
        let places = ["root": "1", "executables-directory": "6", "resources-directory": "7", "frameworks-directory": "10", "shared-frameworks-directory": "11", "shared-support-directory": "12",
                      "plugins-directory": "13", "java-directory": "15", "build-products-directory": "16"]
        for phase in target["build-phases"]?.array ?? [] {
            guard let kind = phase.string ?? phase["kind"]?.string, let isa = classes[kind] else { continue }
            var values: [String: Node?] = ["name": phase["name"], "runOnlyForDeploymentPostprocessing": .string(phase["scope"]?.string == "install" ? "1" : "0")]
            if kind == "copy" {
                values["dstPath"] = phase["relative-path"] ?? .string("")
                values["dstSubfolderSpec"] = .string(phase["bundle-base-path"]?.string.flatMap { places[$0] } ?? "0")
            }
            if kind == "script" {
                for (key, other) in [("shell", "shellPath"), ("input-paths", "inputPaths"), ("output-paths", "outputPaths"), ("input-file-list-paths", "inputFileListPaths"), ("output-file-list-paths", "outputFileListPaths")] { values[other] = phase[key] }
                values["shellScript"] = phase["script"].map { .string($0.array.map { $0.compactMap(\.string).joined(separator: "\n") } ?? $0.string ?? "") }
            }
            phases.append((add(isa, id: phase["id"]?.string, values), name, kind, phase["name"]?.string))
        }
    }

    private static func isForIOS(_ node: Node?) -> Bool { node?["platforms"].map { $0.strings.isEmpty || $0.strings.contains("ios") } ?? true }

    private mutating func addTarget(_ target: Node, name: String, project: Node) -> String {
        var packageProducts: [String] = [], dependencies: [String] = []
        for member in target["package-product-members"]?.array ?? [] where Self.isForIOS(member["build-phase"]) { packageProducts.append(addProduct(member)) }
        for dependency in target["dependencies"]?.array ?? [] where Self.isForIOS(dependency) {
            switch dependency["kind"]?.string {
            case "package": dependencies.append(add("PBXTargetDependency", ["productRef": .string(addProduct(dependency))]))
            case "remoteTarget", "remote-target": dependencies.append(add("PBXTargetDependency", ["name": dependency["target"]]))
            default: if let other = dependency.string ?? dependency["target"]?.string { dependencies.append(add("PBXTargetDependency", ["target": .string("target:" + other)])) }
            }
        }
        let type = target["product-type"]?.string.map { "com.apple.product-type." + $0 } ?? target["full-product-type"]?.string
        let isNative = (target["kind"]?.string ?? "native") == "native"
        return add(isNative ? "PBXNativeTarget" : target["kind"]?.string == "aggregate" ? "PBXAggregateTarget" : "PBXLegacyTarget", id: "target:" + name, [
            "name": .string(name), "productType": type.map(Node.string), "buildPhases": Self.list(phases.filter { $0.target == name }.map(\.id)),
            "dependencies": Self.list(dependencies), "packageProductDependencies": Self.list(packageProducts), "fileSystemSynchronizedGroups": .array(groups[name] ?? []),
            "buildConfigurationList": .string(configurations(target, key: "specialized-configurations", names: names(of: project), settings: target["build-settings"])),
        ])
    }

    private mutating func addProduct(_ product: Node) -> String {
        let isPlugin = product["product-type"]?.string == "build-tool-plugin"
        return add("XCSwiftPackageProductDependency", ["package": product["package"]?.string.flatMap { packageIDs[$0] }.map(Node.string),
                                                       "productName": product["product-name"]?.string.map { .string((isPlugin ? "plugin:" : "") + $0) }])
    }

    private mutating func addImported(_ product: Node) {
        let path = product["name"]?.string ?? product["path"]?.string ?? ""
        let id = add("PBXReferenceProxy", ["path": .string(path), "sourceTree": .string("BUILT_PRODUCTS_DIR")])
        for member in product["target-membership"]?.array ?? [] { addMember(member, reference: id) }
    }

    // MARK: Pacchetti

    private mutating func addPackage(_ package: Node) {
        if let path = package["path"]?.string, package["kind"]?.string != "remote" {
            packageIDs[(path as NSString).lastPathComponent] = add("XCLocalSwiftPackageReference", ["relativePath": .string(Self.location(path).path), "traits": package["traits"]])
            return
        }
        guard let url = package["repository"]?.string else { return }
        let version = package["version"] ?? package
        var requirement: [String: Node] = [:]
        func set(_ kind: String, _ key: String, _ value: Node) { requirement = ["kind": .string(kind), key: value] }
        if let value = version["revision"] { set("revision", "revision", value) }
        else if let value = version["branch"] { set("branch", "branch", value) }
        else if let value = version["version"] { set("exactVersion", "version", value) }
        else if let value = version["up-to-next-minor-version"] { set("upToNextMinorVersion", "minimumVersion", value) }
        else if let value = version["up-to-next-major-version"] { set("upToNextMajorVersion", "minimumVersion", value) }
        else {
            let range = version["version-range"]?.string?.components(separatedBy: "..<") ?? []
            requirement = ["kind": .string("versionRange"), "minimumVersion": version["version-range-min"] ?? range.first.map(Node.string) ?? .null,
                           "maximumVersion": version["version-range-max"] ?? range.last.map(Node.string) ?? .null]
        }
        packageIDs[PackageNames.name(ofURL: url)] = add("XCRemoteSwiftPackageReference", ["repositoryURL": .string(url), "requirement": .dictionary(requirement), "traits": package["traits"]])
    }
}

/// JSON con ciò che Xcode accetta in più: commenti e virgole finali.
struct RelaxedJSON {
    private let bytes: [UInt8]
    private var at = 0

    static func parse(_ text: String) throws -> Node {
        var parser = RelaxedJSON(bytes: Array(text.utf8))
        if parser.bytes.starts(with: [0xEF, 0xBB, 0xBF]) { parser.at = 3 }
        let value = try parser.value(depth: 0)
        parser.skipSpace()
        guard parser.at == parser.bytes.count else { throw parser.fail("testo dopo la fine") }
        return value
    }

    private init(bytes: [UInt8]) { self.bytes = bytes }

    private func fail(_ what: String) -> OnDeviceError { OnDeviceError("project.xcproj non leggibile (\(what), riga \(bytes[..<min(at, bytes.count)].filter { $0 == 10 }.count + 1)).") }

    private mutating func skipSpace() {
        while at < bytes.count {
            if bytes[at] <= 0x20 { at += 1; continue }
            guard bytes[at] == UInt8(ascii: "/"), at + 1 < bytes.count else { return }
            if bytes[at + 1] == UInt8(ascii: "/") { while at < bytes.count, bytes[at] != 10 { at += 1 } }
            else if bytes[at + 1] == UInt8(ascii: "*") {
                at += 2
                while at + 1 < bytes.count, !(bytes[at] == UInt8(ascii: "*") && bytes[at + 1] == UInt8(ascii: "/")) { at += 1 }
                at = min(at + 2, bytes.count)
            } else { return }
        }
    }

    private mutating func take(_ scalar: Unicode.Scalar) -> Bool {
        skipSpace()
        guard at < bytes.count, bytes[at] == UInt8(ascii: scalar) else { return false }
        at += 1
        return true
    }

    private mutating func value(depth: Int) throws -> Node {
        skipSpace()
        guard at < bytes.count else { throw fail("file incompleto") }
        guard depth < 64 else { throw fail("troppi livelli") }
        if take("{") {
            var result: [String: Node] = [:]
            while !take("}") {
                skipSpace()
                guard at < bytes.count, bytes[at] == UInt8(ascii: "\"") else { throw fail("attesa una chiave") }
                let key = try text()
                guard take(":") else { throw fail("atteso \":\"") }
                result[key] = try value(depth: depth + 1)
                if !take(",") { guard take("}") else { throw fail("attesa una virgola") }; break }
            }
            return .dictionary(result)
        }
        if take("[") {
            var result: [Node] = []
            while !take("]") {
                result.append(try value(depth: depth + 1))
                if !take(",") { guard take("]") else { throw fail("attesa una virgola") }; break }
            }
            return .array(result)
        }
        if bytes[at] == UInt8(ascii: "\"") { return .string(try text()) }
        let start = at
        while at < bytes.count, !(bytes[at] <= 0x20), !",]}/:".utf8.contains(bytes[at]) { at += 1 }
        switch String(decoding: bytes[start..<at], as: UTF8.self) {
        case "true": return .bool(true)
        case "false": return .bool(false)
        case "null": return .null
        case let word: if let number = Double(word) { return .number(number) } else { at = start; throw fail("valore non valido") }
        }
    }

    private mutating func text() throws -> String {
        let start = at
        at += 1
        while at < bytes.count, bytes[at] != UInt8(ascii: "\"") { at += bytes[at] == UInt8(ascii: "\\") ? 2 : 1 }
        guard at < bytes.count else { at = start; throw fail("stringa non chiusa") }
        at += 1
        let raw = bytes[(start + 1)..<(at - 1)]
        guard raw.contains(UInt8(ascii: "\\")) else { return String(decoding: raw, as: UTF8.self) }
        // Le sequenze con la barra rovesciata, comprese le coppie di `\u`, le interpreta già Foundation.
        guard let string = try? JSONDecoder().decode([String].self, from: Data([UInt8(ascii: "[")] + bytes[start..<at] + [UInt8(ascii: "]")])).first else { throw fail("stringa non valida") }
        return string
    }
}
