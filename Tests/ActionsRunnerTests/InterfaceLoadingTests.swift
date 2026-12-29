import MapKit
@testable import OnDeviceKit
import UIKit
import WebKit
import XCTest

/// Le interfacce compilate qui si aprono con UIKit e danno le stesse viste di quelle compilate da Xcode.
@MainActor final class InterfaceLoadingTests: XCTestCase {
    private static let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Packages/OnDeviceKit/Tests/OnDeviceKitTests/Fixtures/Interfacce")

    override func setUp() async throws {
        // Gli esempi hanno collegamenti verso proprietà che qui non esistono: si ignorano, invece di chiudere il test.
        let ignore: @convention(block) (NSObject, Any?, String) -> Void = { _, _, _ in }
        let selector = #selector(NSObject.setValue(_:forUndefinedKey:))
        class_replaceMethod(NSObject.self, selector, imp_implementationWithBlock(ignore), method_getTypeEncoding(class_getInstanceMethod(NSObject.self, selector)!))
        _ = (MKMapView.self, WKWebView.self)
    }

    private func views(_ data: Data) -> [String] {
        let roots = UINib(data: data, bundle: nil).instantiate(withOwner: NSObject()), window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        var out: [String] = []
        func number(_ value: CGFloat) -> String { String(format: "%.1f", value) }
        func describe(_ view: UIView, _ depth: Int) {
            var text = String(repeating: " ", count: depth) + "\(type(of: view)) \([view.frame.minX, view.frame.minY, view.frame.width, view.frame.height].map(number)) α\(number(view.alpha)) \(view.isHidden) \(view.contentMode.rawValue) \(view.tag) \(view.isUserInteractionEnabled) \(view.clipsToBounds) \(view.constraints.count)"
            text += " \(view.backgroundColor.map { "\($0.resolvedColor(with: view.traitCollection))" } ?? "-") \(view.contentHuggingPriority(for: .horizontal).rawValue) \(view.contentCompressionResistancePriority(for: .vertical).rawValue)"
            if let label = view as? UILabel { text += " «\(label.text ?? "")» \(label.font.fontName) \(label.font.pointSize) \(label.textAlignment.rawValue) \(label.numberOfLines)" }
            if let field = view as? UITextField { text += " «\(field.text ?? "")» \(field.placeholder ?? "") \(field.borderStyle.rawValue) \(field.keyboardType.rawValue)" }
            if let control = view as? UIControl { text += " \(control.isEnabled) \(control.isSelected) \(control.allControlEvents.rawValue)" }
            if let button = view as? UIButton { text += " «\(button.title(for: .normal) ?? "")» \(button.configuration.map { "\($0.title ?? "") \($0.buttonSize)" } ?? "-")" }
            if let stack = view as? UIStackView { text += " \(stack.axis.rawValue) \(stack.spacing) \(stack.alignment.rawValue) \(stack.distribution.rawValue) \(stack.arrangedSubviews.count)" }
            out.append(text)
            view.subviews.forEach { describe($0, depth + 1) }
        }
        for root in roots {
            guard let view = root as? UIView else { out.append("\(type(of: root))"); continue }
            window.addSubview(view)
            window.layoutIfNeeded()
            describe(view, 0)
            view.removeFromSuperview()
        }
        return out
    }

    func testUIKitReadsOurInterfaces() throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: Self.folder.path).filter { $0.hasSuffix(".xib") }.map { String($0.dropLast(4)) }.sorted()
        XCTAssertGreaterThan(names.count, 20)
        for name in names {
            print("ONDEVICE interfaccia \(name)")
            let source = try Data(contentsOf: Self.folder.appendingPathComponent(name + ".xib"))
            let mine = views(try InterfaceCompiler(source, module: "App", isLocalized: name == "Localizzata", minOS: "17.0").xib()), theirs = views(try Data(contentsOf: Self.folder.appendingPathComponent(name + ".nib")))
            XCTAssertFalse(theirs.isEmpty)
            for (a, b) in zip(mine, theirs) where a != b { XCTFail("\(name)\nnostra: \(a)\nXcode:  \(b)") }
            XCTAssertEqual(mine.count, theirs.count, name)
        }
    }
}
