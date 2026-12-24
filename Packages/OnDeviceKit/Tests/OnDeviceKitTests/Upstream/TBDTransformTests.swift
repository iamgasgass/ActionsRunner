// SPDX-License-Identifier: AGPL-3.0-or-later
// Derivato dai test di Appwright / EditRunKit (Blackpaw Studio), vedi NOTICE.

import Foundation
import Testing
@testable import OnDeviceKit

@Suite struct TBDTransformTests {
    private struct Vector: Decodable { let input: String; let output: String }

    @Test func matchesPythonVectors() throws {
        let vectors = try JSONDecoder().decode([Vector].self, from: SDKFixture.data("tbd-vectors", "json"))
        #expect(vectors.count >= 8)
        for v in vectors {
            let got = TBDTransform.addArm64Targets(v.input)
            #expect(Array(got.unicodeScalars) == Array(v.output.unicodeScalars), "input: \(v.input)")
        }
    }
}
