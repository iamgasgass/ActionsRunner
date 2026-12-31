@testable import OnDeviceKit
import SwiftUI
import XCTest

/// Ciò che iOS legge dai cataloghi del motore è ciò che legge da quelli di Xcode, pixel per pixel.
@MainActor final class AssetColorTests: XCTestCase {
    private var temp: URL!

    override func setUp() async throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("cataloghi-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: temp) }

    private func bundle(_ name: String, car: URL) throws -> Bundle {
        let folder = temp.appendingPathComponent("\(name).bundle")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: car, to: folder.appendingPathComponent("Assets.car"))
        try (["CFBundleIdentifier": "it.prova.\(name)", "CFBundlePackageType": "BNDL", "CFBundleDevelopmentRegion": "en"] as NSDictionary).write(to: folder.appendingPathComponent("Info.plist"))
        return try XCTUnwrap(Bundle(url: folder))
    }

    private func compile(_ catalog: AssetCatalog, _ name: String) throws -> Bundle {
        let output = try AssetCompiler(directory: temp.appendingPathComponent("car-\(name)")).compile([catalog])
        XCTAssertEqual(output.warnings, [], name)
        return try bundle("nostro-\(name)", car: XCTUnwrap(output.files.first { $0.path == "Assets.car" }?.url))
    }

    /// Gli elenchi di Xcode per Siri e la versione dichiarata in `Info.plist`, copiati nell'app.
    func testToolchainHasXcodeLists() throws {
        let resources = URL(fileURLWithPath: try OnDeviceTestSupport.layout().environment(platform: .device, sdkVersion: nil, minOS: "17.0", moduleCaches: temp, compilerID: "test").resourceDir)
        let keys = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: resources.appendingPathComponent("xcode.json")))
        XCTAssertEqual(Set(keys.keys), ["BuildMachineOSBuild", "DTCompiler", "DTXcode", "DTXcodeBuild", "DTPlatformBuild", "DTSDKBuild", "sdk"])
        XCTAssertFalse(keys.values.contains(""), "\(keys)")
        let metadata = Data(#"{"autoShortcuts": [{"actionIdentifier": "Apri", "phraseTemplates": [{"key": "Apri ${applicationName}"}]}], "actions": {"Apri": {"title": {"key": "Apri"}}}}"#.utf8)
        for language in ["en", "it", "zh_CN", "ja"] {
            let phrases = try XCTUnwrap(try SiriPhrases(metadata: metadata, bundleIdentifier: "it.prova", appName: "Demo", language: language, lists: resources.appendingPathComponent("siri")), language)
            print("ONDEVICE frasi \(language): \(phrases.intents[0].samples) \(phrases.negatives.count) \(phrases.negatives.prefix(3))")
            XCTAssertGreaterThan(phrases.intents[0].samples.count, 1)
            XCTAssertEqual((phrases.intents[0].samples + phrases.negatives).filter { $0.contains("{") || $0.contains("$") }, [], language)
        }
    }

    func testColorsMatchXcode() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Colori.xcassets")
        let catalog = AssetCatalog(folder, root: folder)
        XCTAssertGreaterThan(catalog.colors.count, 15)
        try compareColors(catalog, ours: compile(catalog, "Colori"), theirs: Bundle(for: Self.self))
    }

    private func compareColors(_ catalog: AssetCatalog, ours: Bundle, theirs: Bundle) throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.extendedSRGB))
        for color in catalog.colors.sorted(by: { $0.name < $1.name }) {
            for style in [UIUserInterfaceStyle.light, .dark] {
                func text(_ bundle: Bundle) -> String {
                    let traits = UITraitCollection(userInterfaceStyle: style)
                    guard let found = UIColor(named: color.name, in: bundle, compatibleWith: traits)?.resolvedColor(with: traits).cgColor else { return "assente" }
                    return (found.converted(to: space, intent: .relativeColorimetric, options: nil)?.components ?? []).map { String(format: "%.4f", $0) }.joined(separator: " ")
                }
                XCTAssertEqual(text(ours), text(theirs), "\(color.name) \(style.rawValue)")
            }
        }
    }

    /// I pixel, disegnati alla dimensione naturale o a quella data.
    private func pixels(_ image: UIImage, _ size: CGSize? = nil) -> (width: Int, bytes: [UInt8]) {
        let size = size ?? image.size, format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.preferredRange = .standard
        let drawn = UIGraphicsImageRenderer(size: size, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        guard let source = drawn.cgImage else { return (0, []) }
        var bytes = [UInt8](repeating: 0, count: source.width * source.height * 4)
        let context = CGContext(data: &bytes, width: source.width, height: source.height, bitsPerComponent: 8, bytesPerRow: source.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        context?.draw(source, in: CGRect(x: 0, y: 0, width: source.width, height: source.height))
        return (source.width, bytes)
    }

    private func describe(_ image: UIImage) -> String {
        "\(image.size) @\(image.scale) \(image.renderingMode.rawValue) \(image.capInsets) \(image.resizingMode.rawValue) \(image.alignmentRectInsets) \(image.isSymbolImage) \(image.cgImage == nil) \(image.flipsForRightToLeftLayoutDirection)"
    }

    private func compare(_ name: String, _ ours: UIImage?, _ theirs: UIImage?, tolerance: Int, stretched: Bool = true) {
        guard let ours, let theirs else { XCTAssertTrue(ours == nil && theirs == nil, "\(name): nostra \(ours == nil ? "assente" : "presente")"); return }
        XCTAssertEqual(describe(ours), describe(theirs), name)
        print("ONDEVICE confronto \(name) \(describe(ours))")
        for size in stretched ? [nil, CGSize(width: 150, height: 130)] : [nil] {
            let a = pixels(ours, size), b = pixels(theirs, size)
            guard a.bytes.count == b.bytes.count, a.width == b.width else { XCTFail("\(name): \(a.width) e \(b.width) pixel"); continue }
            var worst = 0, visible = false
            for index in a.bytes.indices { worst = max(worst, abs(Int(a.bytes[index]) - Int(b.bytes[index]))); visible = visible || b.bytes[index] != 0 }
            XCTAssertTrue(visible, "\(name): vuota")
            XCTAssertLessThanOrEqual(worst, tolerance, "\(name) \(size.map { "\($0)" } ?? "naturale")")
        }
    }

    func testImagesMatchXcode() throws {
        guard let root = ProcessInfo.processInfo.environment["ONDEVICE_CATALOGS"].map(URL.init(fileURLWithPath:)) else { throw XCTSkip("servono i cataloghi compilati da Xcode") }
        var count = 0
        for name in ["base", "vettori", "colori", "atlante", "simboli", "dati", "foto", "taglio_s9", "taglio_t9", "taglio_s3o", "taglio_t3o", "taglio_s3v", "taglio_t3v", "taglio_senza"] {
            let source = root.appendingPathComponent("in/\(name).xcassets"), catalog = AssetCatalog(source, root: source.deletingLastPathComponent())
            let ours = try compile(catalog, name), theirs = try bundle("xcode-\(name)", car: root.appendingPathComponent("car/\(name)/Assets.car"))
            try compareColors(catalog, ours: ours, theirs: theirs)
            for image in catalog.images {
                // Xcode comprime questa con perdita, il motore no.
                let tolerance = image.name == "compressa" ? 12 : 6
                for style in [UIUserInterfaceStyle.light, .dark] {
                    print("ONDEVICE immagine \(name)/\(image.name) \(style.rawValue)")
                    for scale in [1.0, 2, 3] {
                        for direction in [UITraitEnvironmentLayoutDirection.leftToRight, .rightToLeft] {
                            let traits = UITraitCollection { $0.userInterfaceStyle = style; $0.displayScale = scale; $0.layoutDirection = direction; $0.userInterfaceIdiom = .phone }
                            compare("\(name)/\(image.name) \(style == .dark ? "scura" : "chiara") @\(Int(scale)) \(direction.rawValue)", UIImage(named: image.name, in: ours, compatibleWith: traits),
                                    UIImage(named: image.name, in: theirs, compatibleWith: traits), tolerance: tolerance)
                            count += 1
                        }
                    }
                }
                // SwiftUI cerca le immagini solo nei cataloghi compilati.
                print("ONDEVICE SwiftUI \(name)/\(image.name)")
                let own = ImageRenderer(content: SwiftUI.Image(image.name, bundle: ours)).uiImage, xcode = ImageRenderer(content: SwiftUI.Image(image.name, bundle: theirs)).uiImage
                compare("SwiftUI \(name)/\(image.name)", own, xcode, tolerance: tolerance, stretched: false)
            }
            for symbol in catalog.symbols {
                for weight in [UIImage.SymbolWeight.ultraLight, .light, .regular, .semibold, .heavy, .black] {
                    for size in [UIImage.SymbolScale.small, .medium, .large] {
                        let shape = UIImage.SymbolConfiguration(pointSize: 40, weight: weight, scale: size)
                        for (kind, color) in [("", nil), (" multicolore", UIImage.SymbolConfiguration.preferringMulticolor()), (" gerarchico", UIImage.SymbolConfiguration(hierarchicalColor: .systemGreen))] {
                            let full = color.map { shape.applying($0) } ?? shape
                            compare("\(symbol.name) \(weight.rawValue) \(size.rawValue)\(kind)", UIImage(named: symbol.name, in: ours, with: full), UIImage(named: symbol.name, in: theirs, with: full), tolerance: 6, stretched: false)
                            count += 1
                        }
                    }
                }
            }
            for item in catalog.data {
                let own = NSDataAsset(name: item.name, bundle: ours), xcode = NSDataAsset(name: item.name, bundle: theirs)
                XCTAssertNotNil(xcode, item.name)
                XCTAssertEqual(own?.data, xcode?.data, item.name)
                XCTAssertEqual(own?.typeIdentifier, xcode?.typeIdentifier, item.name)
            }
        }
        print("ONDEVICE confrontate \(count) immagini con Xcode")
        XCTAssertGreaterThan(count, 500)
    }
}
