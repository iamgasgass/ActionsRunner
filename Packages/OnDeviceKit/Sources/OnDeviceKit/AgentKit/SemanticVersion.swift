// SPDX-License-Identifier: Apache-2.0
// Derivato da AgentKit 0.4.1 (Blackpaw Studio). Modificato: messaggi in italiano, vedi NOTICE.

import Foundation

/// A version as written in a tag: `1.2.3` or `1.2.3-beta.2`, with an optional lowercase `v`. Build metadata and anything
/// else are ignored, so tags like `release-1` never get picked. Requirements decide when a pre-release is acceptable.
public struct SemanticVersion: Hashable, Comparable, Sendable, CustomStringConvertible {
    public let major: Int, minor: Int, patch: Int
    /// `beta`, `2` in `1.2.3-beta.2`; empty for a release.
    public let prerelease: [String]
    public var isPrerelease: Bool { !prerelease.isEmpty }

    public init(_ major: Int, _ minor: Int, _ patch: Int, prerelease: [String] = []) { self.major = major; self.minor = minor; self.patch = patch; self.prerelease = prerelease }

    /// A version as projects and manifests write it: missing numbers are zero and build metadata is dropped.
    public init?(written text: String) {
        let text = text.trimmingCharacters(in: .whitespaces).prefix { $0 != "+" }, dash = text.firstIndex(of: "-") ?? text.endIndex
        var core = String(text[..<dash])
        while core.split(separator: ".", omittingEmptySubsequences: false).count < 3 { core += ".0" }
        self.init(tag: core + text[dash...])
    }

    public init?(tag: String) {
        let text = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag, dash = text.firstIndex(of: "-") ?? text.endIndex
        var prerelease: [String] = []
        if dash < text.endIndex {
            prerelease = text[text.index(after: dash)...].split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard text.utf8.count <= 100, prerelease.allSatisfy({ part in
                // As in SemVer, a number has no leading zeros.
                !part.isEmpty && part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") } && !(part.count > 1 && part.hasPrefix("0") && part.allSatisfy(\.isNumber))
            }) else { return nil }
        }
        let parts = text[..<dash].split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        let numbers = parts.map { part -> Int? in
            guard !part.isEmpty, part.count <= 18, part.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            return Int(part)
        }
        guard let major = numbers[0], let minor = numbers[1], let patch = numbers[2] else { return nil }
        self.init(major, minor, patch, prerelease: prerelease)
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        let left = (lhs.major, lhs.minor, lhs.patch), right = (rhs.major, rhs.minor, rhs.patch)
        guard left == right else { return left < right }
        // A pre-release comes before its release. Numbers sort by value and before words; a longer list wins.
        guard lhs.isPrerelease, rhs.isPrerelease else { return lhs.isPrerelease && !rhs.isPrerelease }
        for (a, b) in zip(lhs.prerelease, rhs.prerelease) where a != b {
            let isNumber = [a, b].map { $0.allSatisfy(\.isNumber) }
            guard isNumber[0], isNumber[1] else { return isNumber[0] == isNumber[1] ? a < b : isNumber[0] }
            return a.count == b.count ? a < b : a.count < b.count
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }

    func hasSameNumbers(as other: SemanticVersion) -> Bool { (major, minor, patch) == (other.major, other.minor, other.patch) }

    public var description: String { "\(major).\(minor).\(patch)" + (isPrerelease ? "-" + prerelease.joined(separator: ".") : "") }
}

/// Which versions of a package are acceptable: a range with an inclusive lower bound and an upper bound that is
/// exclusive or inclusive. An exact version is the closed range `[v, v]`. `from: "0.3.0"` is `0.3.0 ..< 1.0.0`, as in SwiftPM.
public struct VersionRequirement: Hashable, Sendable, CustomStringConvertible {
    public let lower: SemanticVersion
    public let upper: SemanticVersion?
    public let isUpperInclusive: Bool
    /// As in SwiftPM, a range accepts pre-releases only when one of its ends is one.
    public let allowsPrereleases: Bool
    /// A branch or a full commit id: exactly that, whatever versions others ask for.
    public private(set) var reference: String?

    public static func reference(_ name: String) -> VersionRequirement {
        var result = any
        result.reference = name
        return result
    }

    /// Characters git allows in a branch, minus the ones that mean something in a URL.
    public static func isSafeReference(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 200 && !name.hasPrefix("-") && !name.hasPrefix("/") && !name.hasSuffix("/") && !name.contains("..") && !name.contains("//")
            && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-/+#@".contains($0)) }
    }

    private init(lower: SemanticVersion, upper: SemanticVersion?, inclusive: Bool, allowsPrereleases: Bool? = nil) {
        self.lower = lower; self.upper = upper; self.isUpperInclusive = inclusive
        self.allowsPrereleases = allowsPrereleases ?? (lower.isPrerelease || upper?.isPrerelease == true)
    }

    /// Every release.
    public static let any = VersionRequirement(lower: SemanticVersion(0, 0, 0), upper: nil, inclusive: false)

    public static func exact(_ version: SemanticVersion) -> VersionRequirement {
        VersionRequirement(lower: version, upper: version, inclusive: true)
    }

    public static func range(_ lower: SemanticVersion, upTo upper: SemanticVersion, inclusive: Bool) -> VersionRequirement {
        VersionRequirement(lower: lower, upper: upper, inclusive: inclusive)
    }

    public static func upToNextMajor(from version: SemanticVersion) -> VersionRequirement {
        .range(version, upTo: SemanticVersion(version.major + 1, 0, 0), inclusive: false)
    }

    public static func upToNextMinor(from version: SemanticVersion) -> VersionRequirement {
        .range(version, upTo: SemanticVersion(version.major, version.minor + 1, 0), inclusive: false)
    }

    public var isEmpty: Bool {
        guard let upper else { return false }
        return upper < lower || (upper == lower && !isUpperInclusive)
    }

    public func contains(_ version: SemanticVersion) -> Bool {
        guard version >= lower, !version.isPrerelease || allowsPrereleases else { return false }
        guard let upper else { return true }
        // `2.0.0-beta` sorts before `2.0.0`, but it is not part of `1.0.0 ..< 2.0.0`.
        if !isUpperInclusive, version.isPrerelease, !upper.isPrerelease, version.hasSameNumbers(as: upper) { return false }
        return isUpperInclusive ? version <= upper : version < upper
    }

    /// The versions acceptable to both, or nil when there are none.
    public func intersection(_ other: VersionRequirement) -> VersionRequirement? {
        // As in SwiftPM, a branch or commit wins over version ranges; two different ones can't both hold.
        if let reference { return other.reference == nil || other.reference == reference ? self : nil }
        if other.reference != nil { return other }
        let lower = max(self.lower, other.lower)
        let upper: SemanticVersion?
        let inclusive: Bool
        switch (self.upper, other.upper) {
        case (nil, nil): upper = nil; inclusive = false
        case (let a?, nil): upper = a; inclusive = isUpperInclusive
        case (nil, let b?): upper = b; inclusive = other.isUpperInclusive
        case (let a?, let b?):
            if a < b { upper = a; inclusive = isUpperInclusive }
            else if b < a { upper = b; inclusive = other.isUpperInclusive }
            else { upper = a; inclusive = isUpperInclusive && other.isUpperInclusive }
        }
        let allows = allowsPrereleases && other.allowsPrereleases
        let result = VersionRequirement(lower: lower, upper: upper, inclusive: inclusive, allowsPrereleases: allows)
        if let upper, upper == lower, upper.isPrerelease, !allows { return nil }
        return result.isEmpty ? nil : result
    }

    public func newest(in versions: [SemanticVersion]) -> SemanticVersion? {
        versions.filter(contains).max()
    }

    /// Reads the tool syntax: `1.2.3`, `exact: 1.2.3`, `from: 1.2.0`, `upToNextMinor: 1.2.0`, `1.0.0..<2.0.0`, `1.0.0...2.0.0`.
    public static func parse(_ text: String) -> VersionRequirement? {
        let text = text.trimmingCharacters(in: .whitespaces)
        func version(_ s: String) -> SemanticVersion? { SemanticVersion(tag: s.trimmingCharacters(in: .whitespaces)) }
        if let colon = text.firstIndex(of: ":") {
            guard let v = version(String(text[text.index(after: colon)...])) else { return nil }
            switch text[..<colon].trimmingCharacters(in: .whitespaces) {
            case "from", "upToNextMajor": return .upToNextMajor(from: v)
            case "upToNextMinor": return .upToNextMinor(from: v)
            case "exact": return .exact(v)
            default: return nil
            }
        }
        for (separator, inclusive) in [("...", true), ("..<", false)] {
            guard let r = text.range(of: separator) else { continue }
            guard let low = version(String(text[..<r.lowerBound])), let high = version(String(text[r.upperBound...])) else { return nil }
            let result = VersionRequirement.range(low, upTo: high, inclusive: inclusive)
            return result.isEmpty ? nil : result
        }
        return version(text).map(VersionRequirement.exact)
    }

    /// The tool syntax `parse` reads back: `from: 1.2.0`, `exact: 1.2.3`, `1.0.0..<1.5.0`, `1.0.0...2.0.0`.
    public var syntax: String {
        guard let upper else { return "from: \(lower)" }
        if upper == lower && isUpperInclusive { return "exact: \(lower)" }
        if !isUpperInclusive && upper == SemanticVersion(lower.major + 1, 0, 0) { return "from: \(lower)" }
        return "\(lower)\(isUpperInclusive ? "..." : "..<")\(upper)"
    }

    public var description: String {
        if let reference { return PackageTag.isCommit(reference) ? "commit \(reference.prefix(8))" : "branch \(reference)" }
        guard let upper else { return "qualsiasi versione" }
        if upper == lower && isUpperInclusive { return lower.description }
        return "\(lower) \(isUpperInclusive ? "..." : "..<") \(upper)"
    }
}
