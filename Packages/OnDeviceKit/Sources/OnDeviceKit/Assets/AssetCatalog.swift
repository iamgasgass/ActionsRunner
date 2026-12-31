import Foundation

/// Il contenuto di un `.xcassets`, letto dai suoi `Contents.json`: `AssetCompiler` ne fa un `Assets.car`.
struct AssetCatalog: Sendable {
    /// Per cosa vale una variante. Ciò che manca vale per tutto.
    struct Traits: Hashable, Sendable {
        enum Appearance: Int, Sendable { case any, dark, highContrast, highContrastDark, light, highContrastLight, tinted = 10 }
        var idiom = "universal"
        /// Il tipo di schermo, per esempio `retina4`.
        var subtype: String?
        var scale: Int?
        var appearance = Appearance.any
        var isP3 = false
        var width: String?, height: String?
        var isRightToLeft: Bool?
        var locale: String?
        var isDark: Bool { appearance == .dark }
    }

    struct Image: Equatable, Sendable {
        struct Insets: Equatable, Sendable { var top = 0.0, left = 0.0, bottom = 0.0, right = 0.0 }
        /// Come un'immagine si allarga: i bordi restano uguali, il centro no.
        struct Slicing: Equatable, Sendable {
            let mode: String
            let insets: Insets
            let centerMode: String
            let centerWidth: Double, centerHeight: Double
        }
        struct Variant: Equatable, Sendable {
            let file: URL
            var traits = Traits()
            var slicing: Slicing?
            var alignment: Insets?
            var isDark: Bool { traits.isDark }
        }
        enum Intent: Sendable { case automatic, original, template }
        let name: String
        var variants: [Variant]
        var intent = Intent.automatic
        var preservesVector = false
        /// L'atlante di SpriteKit di cui fa parte.
        var atlas: String?
        var isTemplate: Bool { intent == .template }
        var hasDarkVariant: Bool { variants.contains(where: \.isDark) }
    }

    struct Color: Equatable, Sendable {
        /// I numeri di `actool` per gli spazi di colore.
        enum Space: UInt32, Sendable { case sRGB = 1, gray, displayP3, extendedSRGB, extendedLinearSRGB, extendedGray }
        enum Value: Equatable, Sendable {
            case components([Double], Space)
            /// Un colore di sistema, per esempio `systemBlueColor`.
            case system(String)
        }
        struct Variant: Equatable, Sendable {
            let value: Value
            var traits = Traits()
        }
        let name: String
        var variants: [Variant]
    }

    /// Un file qualunque, che l'app legge con `NSDataAsset`.
    struct DataItem: Equatable, Sendable {
        let name: String
        var variants: [(file: URL, type: String?, traits: Traits)]
        static func == (a: Self, b: Self) -> Bool { a.name == b.name && a.variants.map(\.file) == b.variants.map(\.file) }
    }

    /// Un simbolo disegnato come quelli di SF Symbols.
    struct Symbol: Equatable, Sendable {
        let name: String
        var variants: [Image.Variant]
    }

    struct Icon: Equatable, Sendable {
        struct Item: Equatable, Sendable {
            let file: URL
            let idiom: String
            let points: Double
            let scale: Int
            let appearance: Traits.Appearance
            /// Un'unica immagine da cui ricavare tutte le misure.
            let isMaster: Bool
        }
        let name: String
        let items: [Item]
    }

    private(set) var images: [Image] = []
    private(set) var colors: [Color] = []
    private(set) var icons: [Icon] = []
    private(set) var data: [DataItem] = []
    private(set) var symbols: [Symbol] = []
    /// I documenti `.icon` di Icon Composer.
    private(set) var composed: [URL] = []
    private(set) var warnings: [String] = []

    private let root: URL

    init(_ catalog: URL, root: URL) {
        self.root = root
        if catalog.pathExtension == "icon" { composed.append(catalog) } else { visit(catalog, namespace: "", depth: 0) }
    }

    private mutating func visit(_ folder: URL, namespace: String, atlas: String? = nil, depth: Int) {
        guard depth < 12, ProjectPaths.isInside(folder, root: root) else { return }
        for name in ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() where !name.hasPrefix(".") {
            let url = folder.appendingPathComponent(name)
            guard ProjectPaths.isDirectory(url), ProjectPaths.isInside(url, root: root) else { continue }
            let plain = (name as NSString).deletingPathExtension, asset = namespace + plain
            func inside(_ label: String) -> String { (contents(url)["properties"]?["provides-namespace"]?.bool ?? false) ? "\(namespace)\(label)/" : namespace }
            switch url.pathExtension {
            case "imageset": addImage(asset, url, atlas: atlas)
            case "colorset": addColor(asset, url)
            case "appiconset": addIcon(plain, url)
            case "dataset": addData(asset, url)
            case "symbolset": addSymbol(asset, url)
            case "spriteatlas": visit(url, namespace: inside(plain), atlas: asset, depth: depth + 1)
            case "launchimage", "imagestack", "brandassets", "solidimagestack", "complicationset": continue
            case "textureset", "cubetextureset", "mipmapset", "arresourcegroup", "stickerpack", "stickersiconset":
                warnings.append("\(asset): gli elementi .\(url.pathExtension) dei cataloghi non sono supportati sul dispositivo.")
            // Come `actool`, un'estensione sconosciuta fa parte del nome di una cartella normale.
            default: visit(url, namespace: inside(name), atlas: atlas, depth: depth + 1)
            }
        }
    }

    private func contents(_ folder: URL) -> Node {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("Contents.json")), data.count < 4 << 20,
              let json = try? JSONSerialization.jsonObject(with: data) else { return .null }
        return Node(json: json)
    }

    private static func appearance(_ item: Node) -> Traits.Appearance? {
        guard let appearances = item["appearances"]?.array, !appearances.isEmpty else { return .any }
        var luminosity: String?, isHigh = false
        for one in appearances {
            switch (one["appearance"]?.string, one["value"]?.string) {
            case ("luminosity", let value?): luminosity = value
            case ("contrast", "high"): isHigh = true
            case ("contrast", _): continue
            default: return nil
            }
        }
        return switch luminosity {
        case nil: isHigh ? .highContrast : .any
        case "dark": isHigh ? .highContrastDark : .dark
        case "light": isHigh ? .highContrastLight : .light
        case "tinted": .tinted
        default: nil
        }
    }

    /// Nil se la variante non riguarda iPhone e iPad.
    private static func traits(_ item: Node) -> Traits? {
        let idiom = item["idiom"]?.string ?? "universal"
        guard ["universal", "iphone", "ipad", "car"].contains(idiom), let appearance = appearance(item) else { return nil }
        var result = Traits(idiom: idiom, subtype: item["subtype"]?.string, appearance: appearance, isP3: item["display-gamut"]?.string == "display-P3")
        result.scale = item["scale"]?.string.flatMap { Int($0.dropLast()) }
        result.width = item["width-class"]?.string
        result.height = item["height-class"]?.string
        result.isRightToLeft = item["language-direction"]?.string.map { $0 == "right-to-left" }
        result.locale = item["locale"]?.string
        return result
    }

    private func file(_ item: Node, in folder: URL) -> URL? {
        guard let name = item["filename"]?.string, AssetName.isPlainName(name) else { return nil }
        let url = folder.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) && ProjectPaths.isInside(url, root: root) ? url : nil
    }

    private static func number(_ node: Node?) -> Double { node?.double ?? 0 }

    private static func insets(_ node: Node?) -> Image.Insets? {
        node.map { .init(top: number($0["top"]), left: number($0["left"]), bottom: number($0["bottom"]), right: number($0["right"])) }
    }

    /// Le varianti in ordine, senza doppioni: `actool` tiene la prima.
    private func variants(_ list: Node?, in folder: URL) -> [Image.Variant] {
        var result: [Image.Variant] = []
        for item in list?.array ?? [] {
            guard let file = file(item, in: folder), let traits = Self.traits(item), !result.contains(where: { $0.traits == traits }) else { continue }
            var variant = Image.Variant(file: file, traits: traits, alignment: Self.insets(item["alignment-insets"]))
            if let resizing = item["resizing"], let mode = resizing["mode"]?.string {
                let center = resizing["center"]
                variant.slicing = .init(mode: mode, insets: Self.insets(resizing["cap-insets"]) ?? .init(), centerMode: center?["mode"]?.string ?? "stretch",
                                        centerWidth: Self.number(center?["width"]), centerHeight: Self.number(center?["height"]))
            }
            result.append(variant)
        }
        return result
    }

    private mutating func addImage(_ name: String, _ folder: URL, atlas: String?) {
        let contents = contents(folder), variants = variants(contents["images"], in: folder), properties = contents["properties"]
        guard !variants.isEmpty else { return }
        let intent: Image.Intent = switch properties?["template-rendering-intent"]?.string { case "template": .template; case "original": .original; default: .automatic }
        images.append(Image(name: name, variants: variants, intent: intent, preservesVector: properties?["preserves-vector-representation"]?.bool ?? false, atlas: atlas))
    }

    private mutating func addSymbol(_ name: String, _ folder: URL) {
        let variants = variants(contents(folder)["symbols"], in: folder)
        if !variants.isEmpty { symbols.append(Symbol(name: name, variants: variants)) }
    }

    private mutating func addData(_ name: String, _ folder: URL) {
        let variants = (contents(folder)["data"]?.array ?? []).compactMap { item -> (file: URL, type: String?, traits: Traits)? in
            guard let file = file(item, in: folder), let traits = Self.traits(item) else { return nil }
            return (file, item["universal-type-identifier"]?.string, traits)
        }
        if !variants.isEmpty { data.append(DataItem(name: name, variants: variants)) }
    }

    private mutating func addColor(_ name: String, _ folder: URL) {
        var variants: [Color.Variant] = []
        for item in contents(folder)["colors"]?.array ?? [] {
            guard let color = item["color"], let value = Self.color(color), let traits = Self.traits(item), !variants.contains(where: { $0.traits == traits }) else { continue }
            variants.append(.init(value: value, traits: traits))
        }
        // Un set senza colori (come l'AccentColor predefinito) vale "nessun colore".
        if !variants.isEmpty { colors.append(Color(name: name, variants: variants)) }
    }

    private static func color(_ node: Node) -> Color.Value? {
        if let reference = node["reference"]?.string {
            return reference.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) ? .system(reference) : nil
        }
        guard let parts = node["components"] else { return nil }
        // Come `actool`, provato con `Colori.xcassets`: vale anche per la trasparenza, che se manca è zero.
        func component(_ key: String) -> Double? {
            guard let text = parts[key]?.string?.trimmingCharacters(in: .whitespaces) else { return nil }
            if text.lowercased().hasPrefix("0x") {
                let digits = text.dropFirst(2)
                // "0x1" è "0x11".
                return Int(digits.count == 1 ? digits + digits : digits, radix: 16).map { Double($0) / 255 }
            }
            // "128" è su base 255, "0.5" e "1.000" sono frazioni.
            guard let value = Double(text), value.isFinite else { return nil }
            return text.contains(".") ? Double(Float(value)) : value / 255
        }
        let alpha = component("alpha") ?? 0, name = node["color-space"]?.string
        // Senza uno spazio di colore vale Display P3.
        let space: Color.Space = switch name {
        case "srgb": .sRGB
        case "gray-gamma-22": .gray
        case "extended-srgb": .extendedSRGB
        case "extended-linear-srgb": .extendedLinearSRGB
        case "extended-gray": .extendedGray
        default: .displayP3
        }
        if let white = component("white") { return .components([white, alpha], space == .extendedGray ? space : .gray) }
        guard let red = component("red"), let green = component("green"), let blue = component("blue") else { return nil }
        return .components([red, green, blue, alpha], space)
    }

    private mutating func addIcon(_ name: String, _ folder: URL) {
        let items = (contents(folder)["images"]?.array ?? []).compactMap { item -> Icon.Item? in
            let idiom = item["idiom"]?.string ?? "universal", platform = item["platform"]?.string
            guard let file = file(item, in: folder), let appearance = Self.appearance(item), ["universal", "iphone", "ipad", "car", "ios-marketing"].contains(idiom), platform == nil || platform == "ios" else { return nil }
            let points = item["size"]?.string.flatMap { Double($0.prefix { $0 != "x" }) } ?? 1024
            return Icon.Item(file: file, idiom: idiom, points: points, scale: item["scale"]?.string.flatMap { Int($0.dropLast()) } ?? 1, appearance: appearance, isMaster: idiom == "universal" && points == 1024)
        }
        if !items.isEmpty { icons.append(Icon(name: name, items: items)) }
    }
}

extension Node {
    init(json: Any) {
        switch json {
        case let value as String: self = .string(value)
        case let value as [Any]: self = .array(value.map(Node.init(json:)))
        case let value as [String: Any]: self = .dictionary(value.mapValues(Node.init(json:)))
        case let value as NSNumber:
            #if canImport(Darwin)
            let isBool = CFGetTypeID(value) == CFBooleanGetTypeID()
            #else
            let isBool = value.objCType.pointee == 99  // "c"
            #endif
            self = isBool ? .bool(value.boolValue) : .number(value.doubleValue)
        default: self = .null
        }
    }
}
