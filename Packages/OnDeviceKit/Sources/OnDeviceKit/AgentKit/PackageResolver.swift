// SPDX-License-Identifier: Apache-2.0
// Derivato da AgentKit 0.4.1 (Blackpaw Studio). Modificato: messaggi in italiano, vedi NOTICE.

import Foundation

/// What one package at one tag offers on this device.
public struct PackageInspection: Equatable, Sendable {
    public let manifest: PackageManifest
    /// Library products whose whole target closure can be built here.
    public let usableProducts: [String]
    /// Library products that can't be built, with the reason.
    public let unusableProducts: [String: String]
    /// Products of other packages the usable products need.
    public let external: [ExternalDependency]
    /// I programmi e i plugin che si possono compilare, con i prodotti di altri pacchetti che servono a ognuno.
    var programs: [String: [ExternalDependency]] = [:]

    public init(manifest: PackageManifest, usableProducts: [String], unusableProducts: [String: String], external: [ExternalDependency]) {
        self.manifest = manifest; self.usableProducts = usableProducts; self.unusableProducts = unusableProducts; self.external = external
    }
}

/// Network and disk behind the resolver: release tags, and a package's manifest and validation at a tag.
public protocol PackageInspecting: Sendable {
    func tags(of identity: PackageIdentity) async throws -> [PackageTag]
    func inspect(_ identity: PackageIdentity, tag: PackageTag) async throws -> PackageInspection
    /// What a branch or commit id stands for.
    func tag(of identity: PackageIdentity, reference: String) async throws -> PackageTag
}

public extension PackageInspecting {
    func tag(of identity: PackageIdentity, reference: String) async throws -> PackageTag { throw PackageSourceError.notFound(identity) }
}

public struct ResolvedPin: Equatable, Sendable {
    public let identity: PackageIdentity
    public let tag: PackageTag
    /// Packages this one needs, in the order its manifest lists them.
    public let dependencies: [PackageIdentity]
    public let products: [String]

    public init(identity: PackageIdentity, tag: PackageTag, dependencies: [PackageIdentity], products: [String]) {
        self.identity = identity; self.tag = tag; self.dependencies = dependencies; self.products = products
    }
}

public struct PackageResolution: Equatable, Sendable {
    /// Roots first, then what they need, breadth first.
    public let pins: [ResolvedPin]
    public init(pins: [ResolvedPin]) { self.pins = pins }
}

public enum PackageResolverError: Error, Equatable, Sendable, MessageDescribing {
    case conflict(package: String, first: String, second: String)
    case noMatchingVersion(package: String, requirement: String, available: [String])
    case tooManyPackages
    case unsupportedDependency(requirer: String, dependency: String, reason: String)
    case notGitHub(requirer: String, url: String)
    case unknownDependency(requirer: String, name: String)
    case noUsableProduct(package: String, reason: String)
    case productUnbuildable(requirer: String, dependency: String, product: String, reason: String)
    case didNotConverge

    public var message: String { messageText() }

    public func messageText() -> String {
        let text = switch self {
        case .conflict(let package, let first, let second):
            "Conflitto di versioni su \(package): \(first), ma \(second)."
        case .noMatchingVersion(let package, let requirement, let available):
            available.isEmpty
                ? "\(package) non ha versioni compatibili con \(requirement) (versioni: nessuna)."
                : "\(package) non ha versioni compatibili con \(requirement) (versioni: \(available.joined(separator: ", ")))."
        case .tooManyPackages:
            "Servirebbero più di \(String(PackageLimits.maxPackages)) pacchetti, il massimo per un progetto."
        case .unsupportedDependency(let requirer, let dependency, let reason):
            "\(requirer) dipende da \(dependency), ma \(reason)."
        case .notGitHub(let requirer, let url):
            "\(requirer) dipende da \(url): sono supportati solo i pacchetti su GitHub, GitLab e Bitbucket."
        case .unknownDependency(let requirer, let name):
            "\(requirer) richiede \(name), ma Package.swift non dice quale pacchetto lo fornisce."
        case .noUsableProduct(let package, let reason):
            "\(package) non ha nulla di compilabile sul dispositivo: \(reason)."
        case .productUnbuildable(let requirer, let dependency, let product, let reason):
            "\(requirer) richiede \(product) da \(dependency), che non si può compilare sul dispositivo: \(reason)."
        case .didNotConverge: "Impossibile stabilire le versioni dei pacchetti."
        }
        return text
    }

    /// The resolver's name for the project itself, among package ids.
    static let project = "il progetto"
}

/// Picks, for every package reachable from the roots, the newest tag that satisfies every requirement placed on it.
/// A requirement that invalidates an earlier pick re-picks and re-reads that package's dependencies; there is no
/// backtracking to an older tag of the requirer.
public struct PackageResolver: Sendable {
    public struct Root: Sendable {
        public let identity: PackageIdentity
        public let requirement: VersionRequirement
        /// I prodotti richiesti, che contano per i plugin.
        var products: Set<String> = []
        public init(identity: PackageIdentity, requirement: VersionRequirement) { self.identity = identity; self.requirement = requirement }
    }

    private static let maxPasses = 60

    private let inspector: any PackageInspecting
    private let maxPackages: Int

    public init(inspector: any PackageInspecting, maxPackages: Int = PackageLimits.maxPackages) {
        self.inspector = inspector; self.maxPackages = maxPackages
    }

    private struct Constraint { let requirer: String; let requirement: VersionRequirement; var products: Set<String> = [] }
    private struct Pick { let tag: PackageTag; let inspection: PackageInspection; let dependencies: [PackageIdentity]; let programs: Set<String> }

    public func resolve(roots: [Root]) async throws -> PackageResolution {
        var constraints: [PackageIdentity: [Constraint]] = [:]
        var order: [PackageIdentity] = []
        var picks: [PackageIdentity: Pick] = [:]
        var tagCache: [PackageIdentity: [PackageTag]] = [:]
        var references: [String: PackageTag] = [:]
        let rootIDs = roots.map(\.identity)
        for root in roots {
            if constraints[root.identity] == nil { order.append(root.identity) }
            constraints[root.identity, default: []].append(Constraint(requirer: PackageResolverError.project, requirement: root.requirement, products: root.products))
        }

        for _ in 0..<Self.maxPasses {
            var changed = false
            var index = 0
            while index < order.count {
                let id = order[index]; index += 1
                guard let active = constraints[id], !active.isEmpty else { continue }
                let requirement = try intersect(active, package: id)
                let tags: [PackageTag]
                if let reference = requirement.reference {
                    let key = "\(id.id) \(reference)"
                    if references[key] == nil { references[key] = try await inspector.tag(of: id, reference: reference) }
                    tags = [references[key]!]
                } else if let cached = tagCache[id] { tags = cached } else { tags = try await inspector.tags(of: id); tagCache[id] = tags }
                guard let tag = tags.filter({ requirement.contains($0.version) }).max(by: { $0.version < $1.version }) else {
                    throw PackageResolverError.noMatchingVersion(package: id.id, requirement: requirement.description,
                                                                available: tags.map(\.version).sorted().map(\.description))
                }
                let demanded = active.reduce(into: Set<String>()) { $0.formUnion($1.products) }
                if let pick = picks[id], pick.tag == tag, pick.programs == demanded.intersection(pick.inspection.programs.keys) { continue }
                let inspection = picks[id].flatMap { $0.tag == tag ? $0.inspection : nil }
                let inspected = if let inspection { inspection } else { try await inspector.inspect(id, tag: tag) }
                if rootIDs.contains(id), inspected.usableProducts.isEmpty, inspected.programs.isEmpty {
                    let reason = inspected.unusableProducts.sorted { $0.key < $1.key }.first?.value ?? "non ha librerie"
                    throw PackageResolverError.noUsableProduct(package: id.id, reason: reason)
                }
                let programs = demanded.intersection(inspected.programs.keys), wanted = try dependencies(of: id, inspection: inspected, programs: programs)
                for list in constraints.keys { constraints[list]?.removeAll { $0.requirer == id.id } }
                for (dependency, requirement, products) in wanted {
                    if constraints[dependency] == nil || constraints[dependency]!.isEmpty, !order.contains(dependency) { order.append(dependency) }
                    constraints[dependency, default: []].append(Constraint(requirer: id.id, requirement: requirement, products: products))
                }
                picks[id] = Pick(tag: tag, inspection: inspected, dependencies: wanted.map(\.0), programs: programs)
                changed = true
                if reachable(rootIDs, picks).count > maxPackages { throw PackageResolverError.tooManyPackages }
            }
            if !changed {
                let pins = reachable(rootIDs, picks).map { id -> ResolvedPin in
                    let pick = picks[id]!
                    return ResolvedPin(identity: id, tag: pick.tag, dependencies: pick.dependencies, products: pick.inspection.usableProducts + pick.inspection.programs.keys.sorted())
                }
                try verifyProducts(pins: pins, picks: picks)
                return PackageResolution(pins: pins)
            }
        }
        throw PackageResolverError.didNotConverge
    }

    // MARK: Pieces

    private func intersect(_ constraints: [Constraint], package: PackageIdentity) throws -> VersionRequirement {
        var accumulated = constraints[0].requirement
        for (index, constraint) in constraints.enumerated().dropFirst() {
            guard let next = accumulated.intersection(constraint.requirement) else {
                let earlier = constraints[..<index].first { $0.requirement.intersection(constraint.requirement) == nil } ?? constraints[0]
                throw PackageResolverError.conflict(
                    package: package.id,
                    first: "\(earlier.requirer) richiede \(earlier.requirement.description)",
                    second: "\(constraint.requirer) richiede \(constraint.requirement.description)")
            }
            accumulated = next
        }
        return accumulated
    }

    /// The packages `inspection`'s usable products need, with the requirement on each.
    private func dependencies(of id: PackageIdentity, inspection: PackageInspection, programs: Set<String>) throws -> [(PackageIdentity, VersionRequirement, Set<String>)] {
        var result: [(PackageIdentity, VersionRequirement, Set<String>)] = []
        for need in inspection.external + programs.sorted().flatMap({ inspection.programs[$0] ?? [] }) {
            let dependency = try match(need, in: inspection.manifest, requirer: id)
            let identity: PackageIdentity
            do { identity = try PackageURL.normalize(dependency.url) }
            catch { throw PackageResolverError.notGitHub(requirer: id.id, url: dependency.url) }
            guard case .versions(let requirement) = dependency.requirement else {
                guard case .unsupported(let reason) = dependency.requirement else { continue }
                throw PackageResolverError.unsupportedDependency(requirer: id.id, dependency: identity.id, reason: reason)
            }
            if let at = result.firstIndex(where: { $0.0 == identity }) { result[at].2.insert(need.product) } else { result.append((identity, requirement, [need.product])) }
        }
        return result
    }

    private func match(_ need: ExternalDependency, in manifest: PackageManifest, requirer: PackageIdentity) throws -> PackageManifest.Dependency {
        guard let found = manifest.dependency(for: need) else {
            throw PackageResolverError.unknownDependency(requirer: requirer.id, name: need.package ?? need.product)
        }
        return found
    }

    private func reachable(_ roots: [PackageIdentity], _ picks: [PackageIdentity: Pick]) -> [PackageIdentity] {
        var seen: [PackageIdentity] = []
        var queue = roots
        while !queue.isEmpty {
            let id = queue.removeFirst()
            guard !seen.contains(id), let pick = picks[id] else { continue }
            seen.append(id)
            queue += pick.dependencies
        }
        return seen
    }

    private func verifyProducts(pins: [ResolvedPin], picks: [PackageIdentity: Pick]) throws {
        for pin in pins {
            guard let pick = picks[pin.identity] else { continue }
            for need in pick.inspection.external + pick.programs.sorted().flatMap({ pick.inspection.programs[$0] ?? [] }) {
                guard let dependency = try? match(need, in: pick.inspection.manifest, requirer: pin.identity),
                      let identity = try? PackageURL.normalize(dependency.url), let dependencyPick = picks[identity] else { continue }
                if !dependencyPick.inspection.usableProducts.contains(need.product), !need.isHost || dependencyPick.inspection.programs[need.product] == nil {
                    let reason = dependencyPick.inspection.unusableProducts[need.product] ?? "non è una libreria"
                    throw PackageResolverError.productUnbuildable(requirer: pin.identity.id, dependency: identity.id,
                                                                  product: need.product, reason: reason)
                }
            }
        }
    }
}
