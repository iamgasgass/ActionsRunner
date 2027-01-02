import Foundation

/// I progetti da cui ne dipende un altro: quelli inseriti dentro (`projectReferences`), quelli dello stesso workspace e `Pods.xcodeproj`.
///
/// Xcode li compila insieme, anche quando la dipendenza non è scritta ma si deduce dal prodotto collegato.
struct LinkedProjects {
    /// Un target letto da un progetto, con i nomi del file che produce (`Alamofire.framework`).
    struct Produced { let products: [String]; let target: ProjectTarget }

    let root: URL
    let overlay: URL?
    let configuration: String

    /// Aggiunge a `project` i target degli altri progetti che servono ai suoi, e le dipendenze dedotte dai prodotti collegati.
    func complete(_ project: inout AppProject, at file: URL, own: [Produced], references: [URL]) {
        var known: [String: String] = [:], others: [Produced] = [], packages: [PackageReference] = []
        for item in own { for product in item.products { known[product] = known[product] ?? item.target.name } }
        func isUnknown(_ target: ProjectTarget) -> Bool {
            target.linkedProducts.contains { known[$0] == nil } || target.remoteDependencies.contains { name in !project.targets.contains { $0.name == name } }
        }
        if project.targets.contains(where: isUnknown) {
            var seen: Set<String> = [ProjectPaths.canonical(file)], pending = references + siblings(of: file)
            while !pending.isEmpty, seen.count < 40 {
                let next = ProjectPaths.onDisk(pending.removeFirst(), root: root)
                guard seen.insert(ProjectPaths.canonical(next)).inserted else { continue }
                // Quello preparato su GitHub sta in un'altra cartella.
                let places = [(next, root)] + (overlay.flatMap { other in ProjectPaths.prepared(next, root: root, overlay: other).map { [($0, other)] } } ?? [])
                guard let (url, base) = places.first(where: { ProjectPaths.isInside($0.0, root: $0.1) && ProjectPaths.isDirectory($0.0) }),
                      let reader = try? XcodeProjectReader(project: url, root: base, overlay: base == root ? overlay : nil, configuration: configuration) else { continue }
                let found = reader.produced()
                others += found
                packages += reader.packages()
                pending += reader.references()
                for item in found { for product in item.products { known[product] = known[product] ?? item.target.name } }
            }
        }
        // Solo ciò che serve: gli altri progetti hanno esempi e prove.
        let byName = Dictionary(others.map { ($0.target.name, $0.target) }, uniquingKeysWith: { first, _ in first })
        var index = 0, hasOthers = false
        while index < project.targets.count {
            defer { index += 1 }
            let target = project.targets[index]
            var needed = target.linkedProducts.compactMap { known[$0] } + target.remoteDependencies + target.dependencies
            needed = needed.reduce(into: []) { if $1 != target.name, !$0.contains($1) { $0.append($1) } }
            for name in needed {
                if !project.targets.contains(where: { $0.name == name }) {
                    guard let found = byName[name], found.kind != .app else { continue }
                    project.targets.append(found); hasOthers = true
                }
                if !target.dependencies.contains(name) { project.targets[index].dependencies.append(name) }
            }
        }
        if hasOthers { for package in packages where !project.packages.contains(package) { project.packages.append(package) } }
        addBundles(to: &project)
        pods(&project, base: file.deletingLastPathComponent(), known: Set(known.keys))
    }

    /// Gli altri progetti dei workspace che contengono questo.
    private func siblings(of file: URL) -> [URL] {
        let folder = file.deletingLastPathComponent(), pods = folder.appendingPathComponent("Pods/Pods.xcodeproj")
        var found = [pods], place = folder
        while ProjectPaths.isInside(place, root: root) {
            for name in ((try? FileManager.default.contentsOfDirectory(atPath: place.path)) ?? []).sorted() where name.hasSuffix(".xcworkspace") {
                let projects = Self.projects(of: place.appendingPathComponent(name))
                if projects.contains(where: { ProjectPaths.canonical($0) == ProjectPaths.canonical(file) }) { found += projects }
            }
            if ProjectPaths.canonical(place) == ProjectPaths.canonical(root) { break }
            place.deleteLastPathComponent()
        }
        return found
    }

    /// I progetti elencati in un workspace, anche dentro ai gruppi.
    static func projects(of workspace: URL) -> [URL] {
        guard let text = try? String(contentsOf: workspace.appendingPathComponent("contents.xcworkspacedata"), encoding: .utf8) else { return [] }
        let base = workspace.deletingLastPathComponent()
        var folders = [base], found: [URL] = [], rest = text[...]
        while let start = rest.firstIndex(of: "<") {
            rest = rest[start...]
            let tag = String(rest.prefix { $0 != ">" })
            rest = rest.dropFirst(tag.count)
            if tag.hasPrefix("</Group") { if folders.count > 1 { folders.removeLast() }; continue }
            guard tag.hasPrefix("<Group") || tag.hasPrefix("<FileRef"), let location = GitHubBuildFinder.Scheme.values("location", in: tag).first else { continue }
            let parts = location.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init), path = parts.last ?? ""
            let from = parts.first == "container" ? base : folders.last!
            let url = (parts.first == "absolute" ? URL(fileURLWithPath: path) : path.isEmpty ? from : from.appendingPathComponent(path)).standardizedFileURL
            if tag.hasPrefix("<Group") { if !tag.hasSuffix("/") { folders.append(url) } } else if url.pathExtension == "xcodeproj" { found.append(url) }
        }
        return found
    }

    /// I target che producono un `.bundle` di risorse: finisce nell'app di chi ne dipende.
    private func addBundles(to project: inout AppProject) {
        let bundles = Dictionary(project.targets.filter(\.isResourceBundle).map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        guard !bundles.isEmpty else { return }
        for index in project.targets.indices {
            for name in project.targets[index].dependencies {
                guard let bundle = bundles[name] else { continue }
                let folder = "\(bundle.productName).\(bundle.settings["WRAPPER_EXTENSION"] ?? "bundle")"
                project.targets[index].bundles.append(.init(folder: folder, files: bundle.files, module: bundle.moduleName))
            }
            project.targets[index].dependencies.removeAll { bundles[$0] != nil }
        }
    }

    // MARK: CocoaPods

    /// Ciò che CocoaPods affida ai suoi script: le risorse sciolte. Il resto (collegare e inserire i framework) lo fa il motore.
    private func pods(_ project: inout AppProject, base: URL, known: Set<String>) {
        guard FileManager.default.fileExists(atPath: base.appendingPathComponent("Podfile").path) else { return }
        for index in project.targets.indices {
            let scripts = project.targets[index].scripts.filter { $0.name.hasPrefix("[CP] ") }, settings = project.targets[index].settings
            project.targets[index].scripts.removeAll { $0.name.hasPrefix("[CP] ") }
            for list in scripts.filter({ $0.name.contains("Resources") }).flatMap(\.inputLists) {
                let url = ClangOptions.url(settings.expand(list), from: base)
                guard let place = located(url), let text = try? String(contentsOf: place, encoding: .utf8) else { continue }
                for line in text.split(whereSeparator: \.isNewline) where !line.contains("BUILT_PRODUCTS_DIR") && !line.contains("PODS_CONFIGURATION_BUILD_DIR") {
                    guard let file = located(ClangOptions.url(settings.expand(line.trimmingCharacters(in: .whitespaces)), from: base)) else { continue }
                    project.targets[index].files.add(file, root: ProjectPaths.isInside(file, root: root) ? root : overlay ?? root, forceResource: true)
                }
            }
            // Le librerie non ci sono: le scarica `pod install`, che si esegue sul Mac.
            if project.targets[index].linkedProducts.contains(where: { known.contains($0) == false && ($0.hasPrefix("Pods_") || $0.hasPrefix("libPods-")) }) {
                project.targets[index].missing.append(base.appendingPathComponent("Pods"))
            }
        }
    }

    private func located(_ url: URL) -> URL? {
        let url = ProjectPaths.onDisk(url, root: root)
        if ProjectPaths.isInside(url, root: root), FileManager.default.fileExists(atPath: url.path) { return url }
        return overlay.flatMap { ProjectPaths.prepared(url, root: root, overlay: $0) ?? (ProjectPaths.isInside(url, root: $0) && FileManager.default.fileExists(atPath: url.path) ? url : nil) }
    }
}
