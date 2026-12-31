import Foundation

/// Scrive un `Assets.car` con la stessa struttura di quelli di `actool`, da cui sono presi ordini e valori:
/// `OnDevice/riferimento` compila gli stessi cataloghi con Xcode e i test li confrontano.
struct CarArchive {
    /// Ciò che distingue una versione di una risorsa, con i numeri di CoreUI.
    enum Attribute: UInt16, CaseIterable {
        case appearance = 7, localization = 13, scale = 12, idiom = 15, subtype = 16, glyphWeight = 26, glyphSize = 27, dimension2 = 9, dimension1 = 8
        case deploymentTarget = 25, gamut = 24, direction = 4, widthClass = 20, heightClass = 21, identifier = 17, element = 1, part = 2

        /// Presenti in ogni catalogo; gli altri solo se servono.
        fileprivate var isAlwaysWritten: Bool { [.appearance, .localization, .scale, .idiom, .subtype, .identifier, .element, .part].contains(self) }
    }
    typealias Key = [Attribute: UInt16]

    enum Part {
        static let vector: UInt16 = 42, symbol: UInt16 = 59, spriteAtlas: UInt16 = 127, image: UInt16 = 181, color: UInt16 = 217, iconSizes: UInt16 = 218, icon: UInt16 = 220
        static let iconStack: UInt16 = 245, iconGroup: UInt16 = 246, gradient: UInt16 = 247
    }
    static let element: UInt16 = 85, atlasElement: UInt16 = 9

    static let appearanceNames: [UInt16: String] = [
        0: "UIAppearanceAny", 1: "UIAppearanceDark", 2: "UIAppearanceHighContrastAny", 3: "UIAppearanceHighContrastDark",
        4: "UIAppearanceLight", 5: "UIAppearanceHighContrastLight", 10: "ISAppearanceTintable",
    ]

    private struct Facet { let name: String, tokens: [(Attribute, UInt16)] }
    private var facets: [String: Facet] = [:]
    private var renditions: [Data: (key: Key, value: Data)] = [:]
    private var identifiers: [String: UInt16] = [:]
    private var usedIdentifiers: Set<UInt16> = [0]
    private var locales: [String: UInt16] = [:]

    var isEmpty: Bool { renditions.isEmpty }
    var names: [String] { facets.keys.sorted() }

    /// Il numero che nel catalogo rappresenta un nome, sempre lo stesso a parità di nomi già visti.
    mutating func identifier(for name: String) -> UInt16 {
        if let known = identifiers[name] { return known }
        var value = Self.hash(name)
        while !usedIdentifiers.insert(value).inserted { value = value >= 0x7FFF ? 1 : value + 1 }
        identifiers[name] = value
        return value
    }

    private static func hash(_ name: String) -> UInt16 { UInt16(name.utf8.reduce(UInt32(5381)) { $0 &* 33 &+ UInt32($1) } & 0x7FFF) }

    mutating func localization(_ code: String) -> UInt16 {
        if let known = locales[code] { return known }
        var value = max(1, Self.hash(code))
        while locales.values.contains(value) { value = value >= 0x7FFF ? 1 : value + 1 }
        locales[code] = value
        return value
    }

    /// Il primo elemento con un nome decide a cosa corrisponde.
    mutating func addFacet(_ name: String, part: UInt16?, element: UInt16 = CarArchive.element, extra: [(Attribute, UInt16)] = []) {
        guard facets[name] == nil else { return }
        let id = identifier(for: name)
        facets[name] = Facet(name: name, tokens: [(.element, element)] + (part.map { [(.part, $0)] } ?? []) + [(.identifier, id)] + extra)
    }

    /// Aggiunge una versione di `name`; una chiave già presente non cambia, come con `actool`.
    mutating func add(_ rendition: CarRendition, name: String, part: UInt16, element: UInt16 = CarArchive.element, _ key: Key = [:]) {
        var key = key
        key[.identifier] = identifier(for: name)
        key[.element] = element
        key[.part] = part
        let sorted = Self.encode(key, Attribute.allCases)
        if renditions[sorted] == nil { renditions[sorted] = (key, rendition.data()) }
    }

    private static func encode(_ key: Key, _ attributes: [Attribute]) -> Data {
        attributes.reduce(into: Data()) { $0.append(little: key[$1] ?? 0) }
    }

    func data(minOS: String) -> Data {
        let keys = renditions.values.map(\.key), attributes = Attribute.allCases.filter { attribute in attribute.isAlwaysWritten || keys.contains { ($0[attribute] ?? 0) != 0 } }
        var store = BOMStore()

        var header = Data("RATC".utf8)
        for value in [1011, 17, 0, UInt32(renditions.count)] { header.append(little: value) }
        header.append(text: "@(#)PROGRAM:CoreUI  PROJECT:CoreUI-1011.4 [LAR]", length: 128)
        header.append(text: "ActionsRunner", length: 256)
        header.append(Data(count: 16))
        for value: UInt32 in [0, 2, 1, 2] { header.append(little: value) }
        store.add(header, named: "CARHEADER")

        store.addTree(renditions.values.map { .init(key: Self.encode($0.key, attributes), value: $0.value) }, named: "RENDITIONS")

        store.addTree(facets.values.map { facet in
            var value = Data(count: 4)
            value.append(little: UInt16(facet.tokens.count))
            for (attribute, number) in facet.tokens { value.append(little: attribute.rawValue); value.append(little: number) }
            return .init(key: Data(facet.name.utf8), value: value)
        }, named: "FACETKEYS")

        let appearances = Set(keys.map { $0[.appearance] ?? 0 }).union([0])
        store.addTree(appearances.compactMap { value in Self.appearanceNames[value].map { .init(key: Data($0.utf8), value: Data(little: value)) } }, named: "APPEARANCEKEYS")
        if !locales.isEmpty { store.addTree(locales.map { .init(key: Data($0.key.utf8), value: Data(little: $0.value)) }, named: "LOCALIZATIONKEYS") }

        var format = Data("tmfk".utf8)
        format.append(little: UInt32(0))
        format.append(little: UInt32(attributes.count))
        for attribute in attributes { format.append(little: UInt32(attribute.rawValue)) }
        store.add(format, named: "KEYFORMAT")

        var metadata = Data("META".utf8) + Data(count: 252)
        for text in [minOS, "ios", "ActionsRunner"] { metadata.append(Data(count: 4)); metadata.append(text: text, length: 252) }
        store.add(metadata + Data(count: 4), named: "EXTENDED_METADATA")

        store.addTree(numbered: bitmapKeys(attributes), named: "BITMAPKEYS")
        return store.data()
    }

    /// Per ogni nome, quali valori hanno le sue versioni: CoreUI scarta così le ricerche inutili.
    private func bitmapKeys(_ attributes: [Attribute]) -> [(key: UInt32, value: Data)] {
        Dictionary(grouping: renditions.values.map(\.key), by: { $0[.identifier] ?? 0 }).filter { $0.key != 0 }.map { id, keys in
            var value = Data()
            for number in [1, 0, 4 * UInt32(attributes.count + 1), UInt32(attributes.count)] { value.append(little: number) }
            for attribute in attributes {
                let values = Set(keys.map { $0[attribute] ?? 0 })
                let mask: UInt32 = switch attribute {
                case .appearance, .identifier, .element, .part: .max
                // CoreUI li riassume con un calcolo suo: tutti i bit vogliono dire "cerca sempre".
                case .localization, .subtype: values == [0] ? 1 : .max
                default: values.reduce(0) { $0 | 1 << UInt32(min($1, 31)) }
                }
                value.append(little: mask)
            }
            return (UInt32(id), value)
        }
    }
}

/// Una versione di una risorsa: intestazione, metadati e contenuto.
struct CarRendition {
    enum Layout {
        static let onePart: UInt16 = 12, threeHorizontalTile: UInt16 = 20, threeHorizontalStretch: UInt16 = 21, threeVerticalTile: UInt16 = 23, threeVerticalStretch: UInt16 = 24
        static let nineTile: UInt16 = 30, nineStretch: UInt16 = 31, vector: UInt16 = 9, data: UInt16 = 1000, color: UInt16 = 1009, iconSizes: UInt16 = 1010
        static let symbol: UInt16 = 1017, iconStack: UInt16 = 1019, iconGroup: UInt16 = 1020, gradient: UInt16 = 1021, spriteAtlas: UInt16 = 1005
        static let atlasMember: UInt16 = 1003, atlas: UInt16 = 1004
    }
    struct Flags: OptionSet {
        let rawValue: UInt32
        static let vector = Flags(rawValue: 4), template = Flags(rawValue: 8), automatic = Flags(rawValue: 0x10), mirrored = Flags(rawValue: 0x40), preservesVector = Flags(rawValue: 0x100)
    }

    var name: String
    var layout: UInt16
    var flags: Flags = []
    var width = 0, height = 0
    /// 1, 2, 3; zero per ciò che non ha una densità.
    var scale = 0
    /// Quattro lettere, per esempio `ARGB`.
    var format = ""
    var colorSpace: UInt32 = 0
    var metadata: [(type: UInt32, value: Data)] = []
    var body = Data()

    func data() -> Data {
        var out = Data("ISTC".utf8)
        for value in [1, flags.rawValue, UInt32(width), UInt32(height), UInt32(scale * 100)] { out.append(little: value) }
        out.append(contentsOf: format.isEmpty ? [0, 0, 0, 0] : Array(format.utf8.reversed()))
        out.append(little: colorSpace)
        out.append(little: UInt32(0))
        out.append(little: layout)
        out.append(little: UInt16(0))
        out.append(text: name, length: 128)
        var table = Data()
        for (type, value) in metadata {
            table.append(little: type)
            table.append(little: UInt32(value.count))
            table.append(value)
        }
        for value in [UInt32(table.count), 1, 0, UInt32(body.count)] { out.append(little: value) }
        return out + table + body
    }

    // MARK: Metadati comuni

    static func words(_ values: [Int]) -> Data { values.reduce(into: Data()) { $0.append(little: UInt32(truncatingIfNeeded: $1)) } }
    static func floats(_ values: [Double]) -> Data { values.reduce(into: Data()) { $0.append(little: Float($1).bitPattern) } }

    /// Fusione e opacità.
    static func composition(opacity: Double) -> (type: UInt32, value: Data) { (1004, words([0]) + floats([opacity])) }
    static func orientation(_ value: Int = 1) -> (type: UInt32, value: Data) { (1006, words([value])) }

    /// Un file conservato com'è, compresso se conviene.
    static func raw(_ data: Data, compressible: Bool = false) -> Data {
        if compressible, data.count >= 512, let packed = LZFSE.compress(data), packed.count < data.count { return Data("DWAR".utf8) + words([1, packed.count]) + packed }
        return Data("DWAR".utf8) + words([0, data.count]) + data
    }
}

extension Data {
    init<T: FixedWidthInteger>(little value: T) { self.init(); append(little: value) }
}
