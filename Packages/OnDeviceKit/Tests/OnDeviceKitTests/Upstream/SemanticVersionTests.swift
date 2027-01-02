// SPDX-License-Identifier: Apache-2.0
// Derivato dai test di AgentKit (Blackpaw Studio), vedi NOTICE.

import Testing
@testable import OnDeviceKit

@Suite struct SemanticVersionTests {
    func v(_ text: String) -> SemanticVersion { SemanticVersion(tag: text)! }

    @Test(arguments: ["1.2.3", "v1.2.3", "0.0.1", "10.20.30", "1.0.0-beta", "2.11.0-beta2", "v1.0.0-rc.1", "1.0.0-x-y.0"])
    func parsesPlainAndVPrefixedTags(tag: String) {
        #expect(SemanticVersion(tag: tag) != nil)
    }

    @Test(arguments: ["1.0.0-", "1.0.0-beta..1", "1.0.0-be ta", "1.0.0-beta/../..", "1.0.0-01", "1.0.0-è", "1.0.0-beta+5", "release-1", "1.2", "1", "v", "", "1.2.3.4", "1.2.3+build", "1.-2.3", "01.2.3x", "V1.2.3", " 1.2.3"])
    func ignoresEverythingElse(tag: String) {
        #expect(SemanticVersion(tag: tag) == nil)
    }

    @Test func ordersNumericallyNotLexically() {
        #expect(v("1.10.0") > v("1.9.0"))
        #expect(v("2.0.0") > v("1.99.99"))
        #expect(v("v1.2.3") == v("1.2.3"))
    }

    @Test func ordersPrereleasesAsSemVerDoes() {
        let sorted = ["1.0.0-1", "1.0.0-2", "1.0.0-10", "1.0.0-alpha", "1.0.0-alpha.1", "1.0.0-alpha.beta", "1.0.0-beta", "1.0.0-beta.2", "1.0.0-beta.11", "1.0.0-rc.1", "1.0.0", "1.0.1-a", "1.0.1"]
        #expect(sorted.reversed().map(v).sorted().map(\.description) == sorted)
    }

    @Test func prereleasesAreAcceptedOnlyWhenAskedFor() {
        let all = ["1.0.0", "1.5.0-beta", "1.5.0", "2.0.0-beta.1", "2.0.0-beta.2"].map(v)
        #expect(VersionRequirement.upToNextMajor(from: v("1.0.0")).newest(in: all) == v("1.5.0"))
        #expect(VersionRequirement.range(v("1.0.0"), upTo: v("3.0.0"), inclusive: false).newest(in: all) == v("1.5.0"))
        #expect(VersionRequirement.upToNextMajor(from: v("2.0.0-beta.1")).newest(in: all) == v("2.0.0-beta.2"))
        #expect(VersionRequirement.upToNextMajor(from: v("1.5.0-beta")).newest(in: all) == v("1.5.0"))
        #expect(VersionRequirement.exact(v("1.5.0-beta")).newest(in: all) == v("1.5.0-beta"))
        #expect(!VersionRequirement.upToNextMajor(from: v("1.5.0-beta")).contains(v("2.0.0-beta.1")))
        // Chi chiede solo versioni definitive non si accontenta di una beta, neanche se la chiede un altro.
        let releases = VersionRequirement.range(v("1.0.0"), upTo: v("3.0.0"), inclusive: false)
        #expect(releases.intersection(.exact(v("2.0.0-beta.1"))) == nil)
        #expect(releases.intersection(.upToNextMajor(from: v("1.5.0-beta")))?.newest(in: all) == v("1.5.0"))
        #expect(VersionRequirement.parse("exact: 2.0.0-beta.1") == .exact(v("2.0.0-beta.1")))
        #expect(VersionRequirement.parse(VersionRequirement.upToNextMajor(from: v("2.0.0-beta.1")).syntax) == .upToNextMajor(from: v("2.0.0-beta.1")))
    }

    @Test func readsVersionsAsProjectsWriteThem() {
        #expect(SemanticVersion(written: "2.11.0-beta2") == v("2.11.0-beta2"))
        #expect(SemanticVersion(written: "1.2") == v("1.2.0"))
        #expect(SemanticVersion(written: "3") == v("3.0.0"))
        #expect(SemanticVersion(written: "1.2.3+45") == v("1.2.3"))
        #expect(SemanticVersion(written: "ultima") == nil)
    }

    @Test func requirementSyntaxes() {
        #expect(VersionRequirement.parse("1.2.3") == .exact(v("1.2.3")))
        #expect(VersionRequirement.parse("v1.2.3") == .exact(v("1.2.3")))
        #expect(VersionRequirement.parse("exact: 1.2.3") == .exact(v("1.2.3")))
        #expect(VersionRequirement.parse("from: 1.2.0") == .upToNextMajor(from: v("1.2.0")))
        #expect(VersionRequirement.parse(" from:1.2.0 ") == .upToNextMajor(from: v("1.2.0")))
        #expect(VersionRequirement.parse("upToNextMinor: 1.2.0") == .upToNextMinor(from: v("1.2.0")))
        #expect(VersionRequirement.parse("1.0.0..<2.0.0") == .range(v("1.0.0"), upTo: v("2.0.0"), inclusive: false))
        #expect(VersionRequirement.parse("1.0.0...2.0.0") == .range(v("1.0.0"), upTo: v("2.0.0"), inclusive: true))
        for bad in ["", "latest", "from: 1.2", "main", "1.0.0..<", "2.0.0..<1.0.0", "from:"] {
            #expect(VersionRequirement.parse(bad) == nil, "accepted \(bad)")
        }
    }

    @Test func fromFollowsSwiftPMUpToNextMajor() {
        let zero = VersionRequirement.upToNextMajor(from: v("0.3.0"))
        #expect(zero.contains(v("0.9.9")))
        #expect(!zero.contains(v("1.0.0")))
        #expect(!zero.contains(v("0.2.9")))
        let minor = VersionRequirement.upToNextMinor(from: v("1.2.0"))
        #expect(minor.contains(v("1.2.9")) && !minor.contains(v("1.3.0")))
    }

    @Test func exactAndClosedRangesIncludeTheirEnds() {
        #expect(VersionRequirement.exact(v("1.2.3")).contains(v("1.2.3")))
        #expect(!VersionRequirement.exact(v("1.2.3")).contains(v("1.2.4")))
        let closed = VersionRequirement.range(v("1.0.0"), upTo: v("2.0.0"), inclusive: true)
        #expect(closed.contains(v("2.0.0")))
    }

    @Test func intersectionNarrowsAndDetectsEmpty() {
        let a = VersionRequirement.upToNextMajor(from: v("1.0.0"))
        let b = VersionRequirement.upToNextMajor(from: v("1.4.0"))
        #expect(a.intersection(b) == b)
        #expect(a.intersection(.upToNextMajor(from: v("2.0.0"))) == nil)
        #expect(a.intersection(.exact(v("1.5.0"))) == .exact(v("1.5.0")))
        #expect(a.intersection(.exact(v("2.0.0"))) == nil)
        // Touching at an excluded end is empty; at an included end it is the single version.
        let upper = VersionRequirement.range(v("0.5.0"), upTo: v("1.0.0"), inclusive: false)
        #expect(upper.intersection(.exact(v("1.0.0"))) == nil)
        let closed = VersionRequirement.range(v("0.5.0"), upTo: v("1.0.0"), inclusive: true)
        #expect(closed.intersection(.upToNextMajor(from: v("1.0.0"))) == .exact(v("1.0.0")))
    }

    @Test func picksTheNewestSatisfyingVersion() {
        let all = ["1.0.0", "1.4.2", "1.9.0", "2.0.0", "2.1.0"].map(v)
        #expect(VersionRequirement.upToNextMajor(from: v("1.0.0")).newest(in: all) == v("1.9.0"))
        #expect(VersionRequirement.exact(v("1.4.2")).newest(in: all) == v("1.4.2"))
        #expect(VersionRequirement.upToNextMajor(from: v("3.0.0")).newest(in: all) == nil)
        #expect(VersionRequirement.any.newest(in: all) == v("2.1.0"))
    }

    @Test func descriptionsReadNaturally() {
        #expect(VersionRequirement.exact(v("1.2.3")).description == "1.2.3")
        #expect(VersionRequirement.upToNextMajor(from: v("1.2.0")).description == "1.2.0 ..< 2.0.0")
        #expect(VersionRequirement.range(v("1.0.0"), upTo: v("2.0.0"), inclusive: true).description == "1.0.0 ... 2.0.0")
        #expect(VersionRequirement.any.description == "qualsiasi versione")
    }
}

@Suite struct VersionRequirementSyntaxTests {
    func v(_ text: String) -> SemanticVersion { SemanticVersion(tag: text)! }

    @Test func syntaxRoundTripsThroughParse() {
        let all: [VersionRequirement] = [
            .exact(v("1.2.3")), .upToNextMajor(from: v("1.2.0")), .upToNextMajor(from: v("0.3.0")), .upToNextMinor(from: v("1.2.0")),
            .range(v("1.0.0"), upTo: v("2.0.0"), inclusive: true), .range(v("1.0.0"), upTo: v("1.5.0"), inclusive: false),
        ]
        for requirement in all { #expect(VersionRequirement.parse(requirement.syntax) == requirement, "\(requirement.syntax)") }
        #expect(VersionRequirement.upToNextMajor(from: v("1.2.0")).syntax == "from: 1.2.0")
        #expect(VersionRequirement.exact(v("1.2.3")).syntax == "exact: 1.2.3")
    }
}
