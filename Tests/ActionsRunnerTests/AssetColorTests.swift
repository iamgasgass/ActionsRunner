@testable import OnDeviceKit
import UIKit
import XCTest

/// I colori letti dal motore sono quelli che Xcode mette nel catalogo compilato: `Colori.xcassets` è nel bundle di queste prove.
@MainActor final class AssetColorTests: XCTestCase {
    func testReadsColorsLikeXcode() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Colori.xcassets")
        let catalog = AssetCatalog(folder, root: folder), space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.extendedSRGB))
        XCTAssertGreaterThan(catalog.colors.count, 15)
        func numbers(_ color: UIColor) throws -> [CGFloat] {
            try XCTUnwrap(color.cgColor.converted(to: space, intent: .relativeColorimetric, options: nil)?.components)
        }
        for color in catalog.colors.sorted(by: { $0.name < $1.name }) {
            guard case .rgb(let red, let green, let blue, let alpha, let isP3) = color.light else { XCTFail(color.name); continue }
            let ours = try numbers(isP3 ? UIColor(displayP3Red: red, green: green, blue: blue, alpha: alpha) : UIColor(red: red, green: green, blue: blue, alpha: alpha))
            let theirs = try numbers(XCTUnwrap(UIColor(named: color.name, in: Bundle(for: Self.self), compatibleWith: nil), color.name))
            func text(_ values: [CGFloat]) -> String { values.map { String(format: "%.3f", $0) }.joined(separator: " ") }
            print("ONDEVICE colore \(color.name): nostro \(text(ours)) · Xcode \(text(theirs))")
            XCTAssertTrue(ours.count == theirs.count && zip(ours, theirs).allSatisfy { abs($0 - $1) < 0.006 }, "\(color.name): nostro \(text(ours)) · Xcode \(text(theirs))")
        }
    }
}
