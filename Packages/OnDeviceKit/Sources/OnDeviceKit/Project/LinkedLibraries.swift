import Foundation

/// Le librerie del progetto che Xcode collega con le impostazioni, e non con una voce della fase di collegamento:
/// `OTHER_LDFLAGS = -lmotore` insieme a `LIBRARY_SEARCH_PATHS = ../build/ios`.
///
/// Di solito le crea uno script, quindi possono mancare: diventano librerie del progetto come le altre, così si sa prima di
/// compilare che cosa manca e da dove può arrivare.
extension AppProject {
    mutating func addLinkedLibraries() {
        let produced = Set(targets.filter { $0.kind == .library }.flatMap { [$0.name, $0.productName, $0.moduleName] })
        let pods = podFrameworks()
        for index in targets.indices {
            let found = linkedLibraries(of: targets[index], produced: produced, podFrameworks: pods).filter { new in !targets[index].binaries.contains { ProjectPaths.canonical($0.url) == ProjectPaths.canonical(new.url) } }
            targets[index].binaries += found
        }
    }

    private func linkedLibraries(of target: ProjectTarget, produced: Set<String>, podFrameworks: [(String, URL)]) -> [BinaryReference] {
        let options = LinkerOptions(target.settings.words("OTHER_LDFLAGS")), base = target.settings["SRCROOT"].map { URL(fileURLWithPath: $0) } ?? root
        var result: [BinaryReference] = []
        func exists(_ url: URL) -> Bool {
            FileManager.default.fileExists(atPath: url.path) && ProjectPaths.isInside(url, root: root) || ProjectPaths.prepared(url, root: root, overlay: overlay) != nil
        }
        /// Cerca nelle cartelle indicate; se non c'è ma lo può fornire solo il progetto, ricorda dove dovrebbe stare.
        func add(_ name: String, files: [String], in folders: [URL], isOwn: Bool) {
            guard !result.contains(where: { $0.linkedAs == name }) else { return }
            let places = folders.flatMap { folder in files.map { folder.appendingPathComponent($0) } }
            if let place = places.first(where: exists) { result.append(BinaryReference(url: place, linkedAs: name)) }
            else if isOwn, let first = folders.first { result.append(BinaryReference(url: first.appendingPathComponent(files[0]), linkedAs: name, alternatives: Array(places.dropFirst()))) }
        }
        let folders = folders("LIBRARY_SEARCH_PATHS", of: target, base: base)
        for name in options.libraries { add(name, files: ["lib\(name).a", "lib\(name).dylib"], in: folders, isOwn: !SystemLibraries.isKnown(name) && !produced.contains(name) && !name.hasPrefix("swift")) }
        let frameworks = self.folders("FRAMEWORK_SEARCH_PATHS", of: target, base: base)
        for name in options.frameworks + options.weakFrameworks { add("\(name).framework", files: ["\(name).framework"], in: frameworks, isOwn: false) }
        // I framework già pronti di CocoaPods: lì uno script li estrae dagli `.xcframework`, che si possono usare come sono.
        for (name, url) in podFrameworks where !result.contains(where: { $0.linkedAs == "\(name).framework" || $0.linkedAs == name }) {
            if options.frameworks.contains(name) || options.weakFrameworks.contains(name) { result.append(BinaryReference(url: url, linkedAs: "\(name).framework")) }
            else if options.libraries.contains(name) { result.removeAll { $0.linkedAs == name }; result.append(BinaryReference(url: url, linkedAs: name)) }
        }
        for file in options.files {
            let url = ClangOptions.url(file.path, from: base)
            guard ProjectPaths.canonical(url).hasPrefix(ProjectPaths.canonical(root) + "/") else { continue }
            result.append(BinaryReference(url: url, linkedAs: file.path, isWhole: file.isWhole))
        }
        return result
    }

    /// Gli `.xcframework` in `Pods`, con il nome del framework o della libreria che contengono.
    private func podFrameworks() -> [(String, URL)] {
        guard case .xcodeProject(let path) = source else { return [] }
        let folder = root.appendingPathComponent(path).deletingLastPathComponent().appendingPathComponent("Pods")
        let places = [(folder, root)] + (overlay.flatMap { other in ProjectPaths.prepared(folder, root: root, overlay: other).map { [($0, other)] } } ?? [])
        guard let (real, base) = places.first(where: { ProjectPaths.isDirectory($0.0) }) else { return [] }
        return FileTree.items(in: real, root: base).filter { $0.1.pathExtension == "xcframework" }.flatMap { _, url -> [(String, URL)] in
            let slices = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
            let names = Set(slices.flatMap { (try? FileManager.default.contentsOfDirectory(atPath: $0.path)) ?? [] }.compactMap { name -> String? in
                let file = name as NSString
                return file.pathExtension == "framework" ? file.deletingPathExtension : file.pathExtension == "a" && file.hasPrefix("lib") ? String(file.deletingPathExtension.dropFirst(3)) : nil
            })
            return names.sorted().map { ($0, url) }
        }
    }

    /// Le cartelle del progetto elencate in un'impostazione, anche se non esistono ancora. `cartella/**` comprende quelle che contiene.
    private func folders(_ key: String, of target: ProjectTarget, base: URL) -> [URL] {
        target.settings.words(key).flatMap { word -> [URL] in
            let isRecursive = word.hasSuffix("/**"), path = isRecursive ? String(word.dropLast(3)) : word
            guard !path.isEmpty, !path.hasPrefix("iphoneos/"), !path.contains("$") else { return [] }
            let folder = ClangOptions.url(path, from: base)
            guard (ProjectPaths.canonical(folder) + "/").hasPrefix(ProjectPaths.canonical(root) + "/") else { return [] }
            guard isRecursive else { return [folder] }
            return [folder] + Set([folder, ProjectPaths.prepared(folder, root: root, overlay: overlay)].compactMap { $0 }.flatMap { real in
                FileTree.files(in: real, root: overlay.map { ProjectPaths.isInside(real, root: $0) ? $0 : root } ?? root).map { folder.appendingPathComponent(($0.0 as NSString).deletingLastPathComponent) }
            }.map(\.standardizedFileURL)).subtracting([folder]).sorted { $0.path < $1.path }
        }
    }

    /// Le cartelle di header del progetto che non esistono: le crea lo script che crea le librerie.
    func missingHeaderFolders(of target: ProjectTarget) -> [String] {
        let base = target.settings["SRCROOT"].map { URL(fileURLWithPath: $0) } ?? root
        return ["HEADER_SEARCH_PATHS", "USER_HEADER_SEARCH_PATHS", "SYSTEM_HEADER_SEARCH_PATHS", "SWIFT_INCLUDE_PATHS"].flatMap { folders($0, of: target, base: base) }
            .filter { !FileManager.default.fileExists(atPath: $0.path) }.map { ProjectPaths.relative($0, to: root) }.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }
}
