import OnDeviceObjC
@testable import OnDeviceKit
import UIKit
import XCTest

/// Le interfacce compilate qui si aprono con UIKit e danno le stesse viste di quelle compilate da Xcode.
@MainActor final class InterfaceLoadingTests: XCTestCase {
    private static let samples = Result { () -> [String: Data] in
        let zip = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Packages/OnDeviceKit/Tests/OnDeviceKitTests/Fixtures/Interfacce/Interfacce.zip")
        let reader = try ZipReader(url: zip, limits: .init(maxEntries: 5000, maxDirectoryBytes: 4 << 20))
        var files: [String: Data] = [:]
        for entry in reader.entries { var data = Data(); try reader.read(entry) { data.append(contentsOf: $0) }; files[entry.name] = data }
        return files
    }

    override func setUp() async throws {
        // Gli esempi hanno collegamenti verso proprietà che qui non esistono: si ignorano, invece di chiudere il test.
        let ignore: @convention(block) (NSObject, Any?, String) -> Void = { _, _, _ in }
        let selector = #selector(NSObject.setValue(_:forUndefinedKey:))
        class_replaceMethod(NSObject.self, selector, imp_implementationWithBlock(ignore), method_getTypeEncoding(class_getInstanceMethod(NSObject.self, selector)!))
        // Un'app collega i framework delle viste che usa. Qui nessuno li nomina, quindi si caricano a mano.
        for name in ["ARKit", "AVKit", "GLKit", "MapKit", "MetalKit", "PDFKit", "SceneKit", "SpriteKit", "WebKit"] {
            XCTAssertNotNil(dlopen("/System/Library/Frameworks/\(name).framework/\(name)", RTLD_NOW), name)
        }
    }

    private func views(_ data: Data) -> [String] { views(UINib(data: data, bundle: nil).instantiate(withOwner: NSObject())) }

    private func views(_ roots: [Any]) -> [String] {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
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

    private func compare(_ name: String, _ mine: [String], _ theirs: [String]) {
        XCTAssertFalse(theirs.isEmpty, name)
        // La descrizione di un colore può contenere il suo indirizzo in memoria, che cambia ogni volta.
        func plain(_ text: String) -> String { Self.rounded(text.replacingOccurrences(of: "0x[0-9a-f]+", with: "0x", options: .regularExpression)) }
        for (a, b) in zip(mine, theirs) where plain(a) != plain(b) { XCTFail("\(name) · nostra: \(a) · Xcode: \(b)") }
        XCTAssertEqual(mine.count, theirs.count, name)
    }

    /// Le conversioni di ColorSync da altri spazi di colore, ricalcolate qui, differiscono dalla quarta cifra: molto meno di quanto si veda.
    private static func rounded(_ text: String) -> String {
        guard text.contains("ColorSpace") else { return text }
        return text.split(separator: " ", omittingEmptySubsequences: false).map { word in
            guard let point = word.firstIndex(of: "."), word.distance(from: point, to: word.endIndex) > 4, let number = Double(word) else { return String(word) }
            return String(format: "%.3f", number)
        }.joined(separator: " ")
    }

    func testUIKitReadsOurInterfaces() throws {
        let files = try Self.samples.get()
        for name in ["Barre", "Campi", "Cella", "CellaGriglia", "Collega", "Controlli", "Effetti", "Griglie", "Immagini", "Mappe", "Maschere", "Pile", "Pulsanti", "Scorri", "Segmenti", "Selettori",
                     "Testi", "Variazioni", "Vincoli", "Viste", "Web", "Misto", "MistoCampi", "MistoArea", "MistoPulsanti", "TrattoI", "TrattoS", "BarraD", "BarraM", "CarattereG", "CelleVecchie"] {
            print("ONDEVICE interfaccia \(name)")
            let source = try XCTUnwrap(files["in/\(name).xib"], name)
            compare(name, views(try InterfaceCompiler(source, module: "App", isLocalized: false, minOS: "17.0").xib()), views(try XCTUnwrap(files[name + ".nib"], name)))
        }
    }

    /// Apre tutte le schermate di uno storyboard compilato.
    private func screens(_ name: String, _ files: [String: Data]) throws -> [String] {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".bundle"), inside = folder.appendingPathComponent(name + ".storyboardc")
        for (path, data) in files {
            let url = inside.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        let story = UIStoryboard(name: name, bundle: try XCTUnwrap(Bundle(url: folder))), info = try PropertyListSerialization.propertyList(from: try XCTUnwrap(files["Info.plist"]), format: nil) as? [String: Any]
        var out: [String] = []
        func describe(_ controller: UIViewController, _ depth: Int) {
            controller.loadViewIfNeeded()
            out.append(String(repeating: " ", count: depth) + "\(type(of: controller)) «\(controller.title ?? "")» \(controller.navigationItem.title ?? "") \(controller.tabBarItem.title ?? "") \(controller.modalPresentationStyle.rawValue) \(controller.children.count)")
            controller.children.forEach { describe($0, depth + 1) }
        }
        for id in (info?["UIViewControllerIdentifiersToNibNames"] as? [String: String] ?? [:]).keys.sorted() {
            let controller = story.instantiateViewController(withIdentifier: id)
            describe(controller, 0)
            out += views([controller.view!])
        }
        // Senza schermate con un nome resta la prima, se c'è.
        if out.isEmpty, let first = story.instantiateInitialViewController() { describe(first, 0); out += views([first.view!]) }
        return out
    }

    func testUIKitReadsOurStoryboards() throws {
        let files = try Self.samples.get(), sources = files.keys.filter { $0.hasPrefix("in/") && $0.hasSuffix(".storyboard") && !$0.contains(".lproj/") }.sorted()
        XCTAssertGreaterThan(sources.count, 20)
        var refused: [String] = [], empty: [String] = []
        for source in sources {
            let name = (String(source.dropLast(11)) as NSString).lastPathComponent, folder = "\(name)/\(name).storyboardc/"
            print("ONDEVICE storyboard \(name)")
            let theirs = Dictionary(uniqueKeysWithValues: files.filter { $0.key.hasPrefix(folder) }.map { (String($0.key.dropFirst(folder.count)), $0.value) })
            let mine = Dictionary(uniqueKeysWithValues: try InterfaceCompiler(try XCTUnwrap(files[source]), module: "App", isLocalized: false, minOS: "17.0").storyboard().map { ($0.name, $0.data) })
            var ours: [String] = [], wanted: [String] = [], failure: Error?
            func reason(_ body: () throws -> Void) -> String? { odk_catch { do { try body() } catch { failure = error } } }
            let theirProblem = reason { wanted = try screens(name, theirs) }, myProblem = reason { ours = try screens(name, mine) }
            if let failure { throw failure }
            // Il messaggio contiene la cartella, che ha un nome a caso.
            func plain(_ text: String?) -> String? { text?.replacingOccurrences(of: "[0-9A-F-]{36}", with: "", options: .regularExpression) }
            XCTAssertEqual(plain(myProblem), plain(theirProblem), name)
            if let theirProblem {
                // Alcuni esempi servono solo a confrontare i file: UIKit non apre nemmeno quelli creati da Xcode.
                print("ONDEVICE storyboard \(name): UIKit rifiuta anche quello di Xcode (\(theirProblem))")
                refused.append(name)
            } else if wanted.isEmpty {
                // Non c'è niente da aprire, nemmeno in quello di Xcode.
                XCTAssertEqual(ours, [], name)
                empty.append(name)
            } else { compare(name, ours, wanted) }
        }
        XCTAssertLessThan(refused.count + empty.count, sources.count / 4, "\(refused) \(empty)")
    }
}
