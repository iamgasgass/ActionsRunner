// SPDX-License-Identifier: Apache-2.0
// Derivato da AgentKit 0.4.1 (Blackpaw Studio). Modificato: messaggi in italiano, vedi NOTICE.

import Foundation

/// What the manager is doing, for the progress line.
public enum PackageProgress: Equatable, Sendable {
    case resolving
    case downloading(String)
    case checking(String)
}

/// Inspects packages from the on-device source cache, downloading what's missing: the real `PackageInspecting`.
struct StorePackageInspector: PackageInspecting {
    let source: any PackageSource
    let store: PackageSourceStore
    let progress: @Sendable (PackageProgress) -> Void

    func tags(of identity: PackageIdentity) async throws -> [PackageTag] { try await source.tags(of: identity) }

    func tag(of identity: PackageIdentity, reference: String) async throws -> PackageTag {
        guard VersionRequirement.isSafeReference(reference) else { throw PackageSourceError.unsafeName(reference) }
        if PackageTag.isCommit(reference) { return .commit(reference) }
        let commit = try await source.commit(of: identity, branch: reference)
        guard PackageTag.isCommit(commit) else { throw PackageSourceError.badResponse }
        return .commit(commit)
    }

    func inspect(_ identity: PackageIdentity, tag: PackageTag) async throws -> PackageInspection {
        if store.existingEntry(for: identity, tag: tag) == nil { progress(.downloading(identity.id)) }
        let entry = try await store.ensure(identity, tag: tag, from: source)
        progress(.checking(identity.id))
        let manifest: PackageManifest
        do { manifest = try store.manifest(in: entry.directory) } catch let error as PackageManifestError { throw OnDeviceError("\(identity.id): \(error.message)") }
        return try Self.inspect(manifest, root: entry.directory)
    }

    static func inspect(_ manifest: PackageManifest, root: URL) throws -> PackageInspection {
        var usable: [String] = []
        var unusable: [String: String] = [:]
        var external: [ExternalDependency] = []
        for product in manifest.products where product.kind == .library {
            do {
                let closure = try TargetValidator.validate(manifest: manifest, root: root, products: [product.name])
                usable.append(product.name)
                for need in closure.external where !external.contains(need) { external.append(need) }
            } catch let rejection as TargetRejection {
                let reason = rejection.clause()
                unusable[product.name] = reason
            }
        }
        // Programmi e plugin contano solo se qualcuno li usa: ciò che serve a loro si aggiunge allora.
        var programs: [String: [ExternalDependency]] = [:]
        for product in manifest.products where product.kind != .library {
            do { programs[product.name] = try TargetValidator.validate(manifest: manifest, root: root, products: [product.name], isHost: true).external }
            catch let rejection as TargetRejection { unusable[product.name] = rejection.clause() }
        }
        var result = PackageInspection(manifest: manifest, usableProducts: usable, unusableProducts: unusable, external: external)
        result.programs = programs
        return result
    }
}
