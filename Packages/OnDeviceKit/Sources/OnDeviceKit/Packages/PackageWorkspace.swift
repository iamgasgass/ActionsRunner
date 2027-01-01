import Foundation

/// Risolve, scarica e verifica i pacchetti Swift di un target.
struct PackageWorkspace: Sendable {
    let project: AppProject
    let store: PackageSourceStore
    let source: any PackageSource
    let progress: @Sendable (PackageProgress) -> Void

    /// I pacchetti che servono ai `products` indicati. `imports` limita i controlli ai prodotti usati davvero dal codice.
    func resolve(_ products: [ProjectTarget.Product], imports: Set<String>) async throws -> [PackageBuildInput] {
        guard !products.isEmpty else { return [] }
        progress(.resolving)
        let local = try LocalPackages(project.packages.compactMap { if case .local(let url) = $0.location { url } else { nil } }, root: project.root, configuration: store.configuration)
        let roots = try roots(for: products, local: local)
        let pins = PackageResolvedFile.pins(in: project.root), commits = PackageResolvedFile.branches(in: project.root)
        do {
            let resolution = try await resolve(roots, local: local, preferred: pins, commits: commits)
            let inputs = try resolution.pins.map { try input(for: $0, local: local) }
            try check(products, imports: imports, inputs: inputs)
            return inputs
        } catch let error as MessageDescribing {
            throw OnDeviceError(LocalPackages.clean(error.messageText()))
        }
    }

    /// Prima con le versioni di `Package.resolved`; se non stanno insieme (file vecchio) si sceglie da capo.
    private func resolve(_ roots: [PackageResolver.Root], local: LocalPackages, preferred: [PackageIdentity: SemanticVersion], commits: [String: String]) async throws -> PackageResolution {
        func attempt(_ preferred: [PackageIdentity: SemanticVersion]) async throws -> PackageResolution {
            let inspector = WorkspaceInspector(remote: StorePackageInspector(source: source, store: store, progress: progress), local: local, preferred: preferred, commits: commits)
            return try await PackageResolver(inspector: inspector).resolve(roots: roots)
        }
        guard !preferred.isEmpty else { return try await attempt([:]) }
        do { return try await attempt(preferred) } catch is PackageResolverError { return try await attempt([:]) }
    }

    private func roots(for products: [ProjectTarget.Product], local: LocalPackages) throws -> [PackageResolver.Root] {
        var roots: [PackageResolver.Root] = []
        for product in products {
            let root = try root(for: product, local: local)
            if let at = roots.firstIndex(where: { $0.identity == root.identity }) { roots[at].products.insert(product.name) } else { roots.append(root); roots[roots.count - 1].products = [product.name] }
        }
        return roots
    }

    private func root(for product: ProjectTarget.Product, local: LocalPackages) throws -> PackageResolver.Root {
        func localRoot(_ identity: PackageIdentity) -> PackageResolver.Root { .init(identity: identity, requirement: .exact(LocalPackages.version)) }

        if let name = product.package, let reference = project.packages.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            switch reference.location {
            case .local(let url): return localRoot(LocalPackages.identity(of: url, root: project.root))
            case .remote(let url, let requirement):
                switch requirement {
                case .versions(let versions): return .init(identity: try PackageURL.normalize(url), requirement: versions)
                case .unsupported(let reason): throw OnDeviceError("Il pacchetto \(reference.name) \(reason).")
                }
            }
        }
        // Xcode non scrive di quale pacchetto locale è un prodotto: lo si cerca.
        let provider = local.packages.values.filter { package in package.manifest.products.contains { $0.name == product.name && $0.kind != .executable } }
            .min { $0.directory.path < $1.directory.path }
        guard let provider else { throw OnDeviceError("Nessun pacchetto del progetto fornisce \(product.name).") }
        return localRoot(provider.identity)
    }

    private func input(for pin: ResolvedPin, local: LocalPackages) throws -> PackageBuildInput {
        if let package = local.packages[pin.identity] {
            return PackageBuildInput(identity: pin.identity, tag: pin.tag, directory: package.directory, manifest: package.manifest,
                                     products: pin.products, dependencies: pin.dependencies)
        }
        guard let entry = store.existingEntry(for: pin.identity, tag: pin.tag) else { throw PackageSourceError.notFound(pin.identity) }
        return PackageBuildInput(identity: pin.identity, tag: pin.tag, directory: entry.directory, manifest: try store.manifest(in: entry.directory),
                                 products: pin.products, dependencies: pin.dependencies)
    }

    /// Un prodotto importato dal codice ma non compilabile qui: meglio dirlo subito, con il motivo.
    private func check(_ products: [ProjectTarget.Product], imports: Set<String>, inputs: [PackageBuildInput]) throws {
        let exposed = Set(inputs.flatMap { input in input.manifest.products.filter { input.products.contains($0.name) }.flatMap { $0.targets.map(PackageManifest.moduleName) } })
        for product in products where !inputs.contains(where: { $0.products.contains(product.name) }) {
            for input in inputs {
                guard let declared = input.manifest.products.first(where: { $0.name == product.name && $0.kind != .executable }) else { continue }
                if declared.kind == .plugin { _ = try TargetValidator.validate(manifest: input.manifest, root: input.directory, products: [product.name], isHost: true) }
                guard !imports.subtracting(exposed).isDisjoint(with: input.manifest.modules(of: declared)) else { continue }
                _ = try TargetValidator.validate(manifest: input.manifest, root: input.directory, products: [product.name])
            }
        }
    }
}

/// Instrada le richieste del risolutore tra pacchetti locali e GitHub, proponendo solo le versioni già fissate.
private struct WorkspaceInspector: PackageInspecting {
    let remote: StorePackageInspector
    let local: LocalPackages
    let preferred: [PackageIdentity: SemanticVersion]
    /// Il commit fissato da Xcode per ogni `proprietario/repo branch`.
    let commits: [String: String]

    func tag(of identity: PackageIdentity, reference: String) async throws -> PackageTag {
        try await remote.tag(of: identity, reference: commits["\(identity.id) \(reference)"] ?? reference)
    }

    func tags(of identity: PackageIdentity) async throws -> [PackageTag] {
        if local.packages[identity] != nil { return [LocalPackages.tag] }
        let tags = try await remote.tags(of: identity)
        guard let pinned = preferred[identity], let tag = tags.first(where: { $0.version == pinned }) else { return tags }
        return [tag]
    }

    func inspect(_ identity: PackageIdentity, tag: PackageTag) async throws -> PackageInspection {
        if let package = local.packages[identity] { return try StorePackageInspector.inspect(package.manifest, root: package.directory) }
        return try await remote.inspect(identity, tag: tag)
    }
}
