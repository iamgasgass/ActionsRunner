import Foundation

/// Il contenuto di un `.xcassets`, letto dai suoi `Contents.json`.
///
/// Sul dispositivo non c'è `actool`, quindi non si può produrre `Assets.car`: le immagini diventano PNG sciolti, che
/// `UIImage(named:)` e `Image(_:)` trovano comunque, e i colori diventano codice Swift.
struct AssetCatalog: Sendable {
    struct Image: Equatable, Sendable {
        struct Variant: Equatable, Sendable {
            let file: URL
            /// `universal`, `iphone` o `ipad`.
            let idiom: String
            let scale: Int?
            let isDark: Bool
        }
        let name: String
        var variants: [Variant]
        let isTemplate: Bool
        var hasDarkVariant: Bool { variants.contains(where: \.isDark) }
    }

    struct Color: Equatable, Sendable {
        enum Value: Equatable, Sendable {
            case rgb(red: Double, green: Double, blue: Double, alpha: Double, displayP3: Bool)
            /// Un colore di sistema, per esempio `systemBlueColor`.
            case system(String)
        }
        let name: String
        let light: Value
        let dark: Value?
    }

    private(set) var images: [Image] = []
    private(set) var colors: [Color] = []
    /// L'immagine più grande di ogni icona dell'app.
    private(set) var icons: [String: URL] = [:]
    private(set) var warnings: [String] = []

    private let root: URL

    init(_ catalog: URL, root: URL) {
        self.root = root
        if catalog.pathExtension == "icon" {
            warnings.append("\(catalog.lastPathComponent): le icone di Icon Composer non si possono convertire sul dispositivo.")
        } else {
            visit(catalog, namespace: "", depth: 0)
        }
    }

    private mutating func visit(_ folder: URL, namespace: String, depth: Int) {
        guard depth < 12, ProjectPaths.isInside(folder, root: root) else { return }
        for name in ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() where !name.hasPrefix(".") {
            let url = folder.appendingPathComponent(name)
            guard ProjectPaths.isDirectory(url), ProjectPaths.isInside(url, root: root) else { continue }
            let asset = namespace + (name as NSString).deletingPathExtension
            switch url.pathExtension {
            case "imageset": addImage(asset, url)
            case "colorset": addColor(asset, url)
            case "appiconset": addIcon((name as NSString).deletingPathExtension, url)
            case "":
                let provides = contents(url)["properties"]?["provides-namespace"]?.bool ?? false
                visit(url, namespace: provides ? "\(namespace)\(name)/" : namespace, depth: depth + 1)
            case "launchimage": continue
            default: warnings.append("\(asset): gli elementi .\(url.pathExtension) dei cataloghi non sono supportati sul dispositivo.")
            }
        }
    }

    private func contents(_ folder: URL) -> Node {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("Contents.json")), data.count < 4 << 20,
              let json = try? JSONSerialization.jsonObject(with: data) else { return .null }
        return Node(json: json)
    }

    private static func isDark(_ item: Node) -> Bool? {
        guard let appearances = item["appearances"]?.array, !appearances.isEmpty else { return false }
        let luminosity = appearances.filter { $0["appearance"]?.string == "luminosity" }.compactMap { $0["value"]?.string }
        // Le varianti ad alto contrasto si ignorano: nil.
        guard luminosity.count == appearances.count else { return nil }
        return luminosity == ["dark"] ? true : luminosity == ["light"] ? false : nil
    }

    private func file(_ item: Node, in folder: URL) -> URL? {
        guard let name = item["filename"]?.string, AssetName.isPlainName(name) else { return nil }
        let url = folder.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) && ProjectPaths.isInside(url, root: root) ? url : nil
    }

    private mutating func addImage(_ name: String, _ folder: URL) {
        let contents = contents(folder)
        var variants: [Image.Variant] = []
        for item in contents["images"]?.array ?? [] {
            guard let file = file(item, in: folder) else { continue }
            let idiom = item["idiom"]?.string ?? "universal"
            guard ["universal", "iphone", "ipad"].contains(idiom), let dark = Self.isDark(item) else { continue }
            // Le varianti per classi di dimensioni o tipi di schermo non hanno un equivalente tra i file sciolti.
            guard item["width-class"] == nil, item["height-class"] == nil, item["subtype"] == nil, item["display-gamut"]?.string != "display-P3" else { continue }
            let scale = item["scale"]?.string.flatMap { Int($0.dropLast()) }
            let variant = Image.Variant(file: file, idiom: idiom, scale: scale, isDark: dark)
            if !variants.contains(where: { $0.idiom == idiom && $0.scale == scale && $0.isDark == dark }) { variants.append(variant) }
        }
        guard !variants.isEmpty else { return }
        // Senza una variante normale quella scura vale sempre.
        if variants.allSatisfy(\.isDark) { variants = variants.map { .init(file: $0.file, idiom: $0.idiom, scale: $0.scale, isDark: false) } }
        images.append(Image(name: name, variants: variants, isTemplate: contents["properties"]?["template-rendering-intent"]?.string == "template"))
    }

    private mutating func addColor(_ name: String, _ folder: URL) {
        var light: Color.Value?, dark: Color.Value?
        for item in contents(folder)["colors"]?.array ?? [] where ["universal", "iphone", nil].contains(item["idiom"]?.string) {
            guard let color = item["color"], let value = Self.color(color), let isDark = Self.isDark(item) else { continue }
            if isDark { dark = value } else { light = light ?? value }
        }
        // Un set senza colori (come l'AccentColor predefinito) vale "nessun colore".
        guard let base = light ?? dark else { return }
        colors.append(Color(name: name, light: base, dark: dark))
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
            return text.contains(".") ? value : value / 255
        }
        let alpha = component("alpha") ?? 0, space = node["color-space"]?.string
        func encoded(_ value: Double) -> Double {
            guard space == "extended-linear-srgb" else { return value }
            let size = abs(value)
            return (value < 0 ? -1 : 1) * (size <= 0.0031308 ? size * 12.92 : 1.055 * pow(size, 1 / 2.4) - 0.055)
        }
        if let white = component("white") { return .rgb(red: white, green: white, blue: white, alpha: alpha, displayP3: false) }
        guard let red = component("red"), let green = component("green"), let blue = component("blue") else { return nil }
        // Senza uno spazio di colore vale Display P3.
        return .rgb(red: encoded(red), green: encoded(green), blue: encoded(blue), alpha: alpha, displayP3: space == nil || space == "display-p3")
    }

    private mutating func addIcon(_ name: String, _ folder: URL) {
        var best: (points: Double, url: URL)?
        for item in contents(folder)["images"]?.array ?? [] {
            guard let file = file(item, in: folder), Self.isDark(item) == false,
                  ["universal", "iphone", "ipad", "ios-marketing"].contains(item["idiom"]?.string ?? "universal") else { continue }
            let side = item["size"]?.string.flatMap { Double($0.prefix { $0 != "x" }) } ?? 0
            let scale = item["scale"]?.string.flatMap { Double($0.dropLast()) } ?? 1
            if best == nil || side * scale > best!.points { best = (side * scale, file) }
        }
        icons[name] = best?.url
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
