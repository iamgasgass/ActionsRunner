import Foundation
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

// Dati, atlanti di SpriteKit e raccolte di livelli.

extension AssetCompiler {
    // MARK: Dati

    static func entries(_ item: AssetCatalog.DataItem) throws -> [Entry] {
        try item.variants.map { variant in
            let type = variant.type ?? typeIdentifier(variant.file)
            let rendition = CarRendition(name: "CoreStructuredImage", layout: CarRendition.Layout.data, scale: 1, format: "DATA",
                                         metadata: [CarRendition.composition(opacity: 1), typeMetadata(type), CarRendition.orientation()], body: CarRendition.raw(try Data(contentsOf: variant.file)))
            return Entry(name: item.name, part: CarArchive.Part.image, key: key(variant.traits, scale: 1), locale: variant.traits.locale, rendition: rendition)
        }
    }

    static func typeMetadata(_ type: String) -> (type: UInt32, value: Data) { (1005, CarRendition.words([type.utf8.count + 1, 0]) + Data(type.utf8) + Data([0])) }

    private static func typeIdentifier(_ url: URL) -> String {
        #if canImport(UniformTypeIdentifiers)
        if let type = UTType(filenameExtension: url.pathExtension), !type.identifier.hasPrefix("dyn.") { return type.identifier }
        #endif
        return ["json": "public.json", "txt": "public.plain-text", "xml": "public.xml", "plist": "com.apple.property-list"][url.pathExtension.lowercased()] ?? "public.data"
    }

    // MARK: Livelli

    /// Un elemento di una raccolta: un'immagine di un atlante, un livello o un gruppo di livelli.
    struct Layer {
        let name: String, part: UInt16
        /// La densità, se distingue l'elemento.
        var scale: Int?
        var x = 0, y = 0, width = 0, height = 0
        var blend = 0, opacity = 1.0
        /// Per un livello, 1 se è di vetro; per un gruppo, 2 se ogni livello ha i suoi riflessi.
        var kind = 0
        var blur = 0.0, fill = ""
        var isSpecular = false, translucency = 0.0, shadow = 0, shadowOpacity = 0.0

        init(name: String, part: UInt16, scale: Int? = nil) {
            self.name = name
            self.part = part
            self.scale = scale
        }
    }

    /// Un'immagine che sta dentro l'atlante `name`; il rettangolo parte in basso a sinistra.
    struct Link { let name: String, scale: Int, x: Int, y: Int, width: Int, height: Int, layout: UInt16 }

    private static func tokens(_ key: [(CarArchive.Attribute, UInt16)]) -> Data {
        key.reduce(into: Data()) { $0.append(little: $1.0.rawValue); $0.append(little: $1.1) } + Data(count: 4)
    }

    /// I metadati che citano altri elementi, con i numeri che hanno nel catalogo.
    static func references(_ entry: Entry, _ archive: inout CarArchive) -> [(type: UInt32, value: Data)] {
        if let link = entry.link {
            let key = tokens([(.element, CarArchive.atlasElement), (.part, CarArchive.Part.image), (.scale, UInt16(link.scale)), (.identifier, archive.identifier(for: link.name))])
            var value = Data("KLNI".utf8) + CarRendition.words([0, link.x, link.y, link.width, link.height])
            value.append(little: link.layout)
            value.append(little: UInt16(key.count))
            return [(1010, value + key)]
        }
        guard !entry.layers.isEmpty else { return [] }
        let words = CarRendition.words, start = words([entry.layers.count, 0])
        func float(_ value: Double) -> Data { CarRendition.floats([value]) }
        var frames = start, fills = start, effects = start, rest = start
        for layer in entry.layers {
            let key = tokens([(.element, CarArchive.element), (.part, layer.part)] + (layer.scale.map { [(.scale, UInt16($0))] } ?? []) + [(.identifier, archive.identifier(for: layer.name))])
            frames += words([0, layer.x, layer.y, layer.width, layer.height, layer.blend]) + float(layer.opacity) + words([key.count]) + key
            fills += words([layer.kind]) + float(layer.blur) + words([layer.fill.utf8.count + 1]) + Data(layer.fill.utf8) + Data([0])
            effects += words([layer.isSpecular ? 1 : 0]) + float(layer.translucency) + words([layer.shadow]) + float(layer.shadowOpacity) + words([0])
            rest += words([0, 0, 0])
        }
        return [(1012, frames), (1020, fills), (1021, effects), (1022, rest)]
    }

    // MARK: Atlanti

    /// Le immagini di un atlante stanno insieme in una sola, una per densità: SpriteKit le carica in una volta.
    static func atlas(_ name: String, _ images: [AssetCatalog.Image]) throws -> [Entry] {
        var result: [Entry] = [], sprites: [Int: [(entry: Entry, bitmap: CarBitmap)]] = [:]
        for entry in try images.flatMap(entries) {
            // Le varianti particolari restano immagini a sé.
            let isPlain = entry.locale == nil && entry.key.allSatisfy { $0.key == .scale || $0.value == 0 }
            if isPlain, let bitmap = entry.bitmap { sprites[entry.rendition.scale, default: []].append((entry, bitmap)) } else { result.append(entry) }
        }
        for (scale, members) in sprites.sorted(by: { $0.key < $1.key }) {
            let (sheet, places) = pack(members.map(\.bitmap))
            for (member, place) in zip(members, places) {
                var entry = member.entry
                entry.link = Link(name: name, scale: scale, x: place.x, y: place.y, width: member.bitmap.width, height: member.bitmap.height, layout: entry.rendition.layout)
                entry.rendition.layout = CarRendition.Layout.atlasMember
                entry.rendition.body = Data()
                entry.rendition.metadata.removeAll { $0.type == 1007 }
                result.append(entry)
            }
            var rendition = CarRendition(bitmap: sheet, name: "ZZZZExplicitlyPackedAsset-\(scale).0.0-gamut0", scale: scale)
            rendition.layout = CarRendition.Layout.atlas
            rendition.metadata = [(1001, CarRendition.words([1, 0, 0, 0, 0]))] + rendition.metadata.filter { ![1001, 1003].contains($0.type) }
            result.append(Entry(name: name, part: CarArchive.Part.image, element: CarArchive.atlasElement, key: [.scale: UInt16(scale)], rendition: rendition,
                                layers: members.map { Layer(name: $0.entry.name, part: CarArchive.Part.image, scale: scale) }))
        }
        let names = images.map(\.name).sorted()
        let list = names.reduce(into: CarRendition.words([names.count, 0])) { $0 += CarRendition.words([$1.utf8.count]) + Data($1.utf8) }
        result.append(Entry(name: name, part: CarArchive.Part.spriteAtlas, element: CarArchive.atlasElement, key: [.scale: 1],
                            rendition: CarRendition(name: "CoreStructuredImage", layout: CarRendition.Layout.spriteAtlas, scale: 1,
                                                    metadata: [CarRendition.composition(opacity: 0), CarRendition.orientation(), (1013, list)])))
        return result
    }

    /// Dispone le immagini a file, con due pixel di distanza. Le posizioni partono in basso a sinistra.
    static func pack(_ bitmaps: [CarBitmap]) -> (sheet: CarBitmap, places: [(x: Int, y: Int)]) {
        let gap = 2, area = bitmaps.reduce(0) { $0 + ($1.width + gap) * ($1.height + gap) }
        let limit = max(Int(Double(area).squareRoot()), bitmaps.map(\.width).max() ?? 0) + gap
        var tops = [(x: Int, y: Int)](repeating: (0, 0), count: bitmaps.count), x = gap, y = gap, row = 0, width = 0
        for index in bitmaps.indices.sorted(by: { (bitmaps[$0].height, $1) > (bitmaps[$1].height, $0) }) {
            let size = (width: bitmaps[index].width, height: bitmaps[index].height)
            if x > gap, x + size.width > limit { x = gap; y += row + gap; row = 0 }
            tops[index] = (x, y)
            x += size.width + gap
            row = max(row, size.height)
            width = max(width, x)
        }
        var sheet = CarBitmap(width: width, height: y + row + gap)
        for (bitmap, place) in zip(bitmaps, tops) { sheet.copy(bitmap, x: 0, y: 0, width: bitmap.width, height: bitmap.height, toX: place.x, toY: place.y) }
        return (sheet, zip(bitmaps, tops).map { ($1.x, sheet.height - $1.y - $0.height) })
    }
}

/// I colori di sistema citati nei cataloghi, con i valori che ha iOS.
enum SystemColor {
    /// Due numeri per un grigio, quattro per un colore.
    static func components(_ name: String, isDark: Bool) -> [Double] {
        let table: [String: ([Double], [Double])] = [
            "labelColor": ([0, 1], [1, 1]), "secondaryLabelColor": ([0.235, 0.235, 0.263, 0.6], [0.922, 0.922, 0.961, 0.6]),
            "tertiaryLabelColor": ([0.235, 0.235, 0.263, 0.3], [0.922, 0.922, 0.961, 0.3]), "quaternaryLabelColor": ([0.235, 0.235, 0.263, 0.18], [0.922, 0.922, 0.961, 0.16]),
            "systemBackgroundColor": ([1, 1], [0, 1]), "secondarySystemBackgroundColor": ([0.949, 0.949, 0.969, 1], [0.11, 0.11, 0.118, 1]),
            "tertiarySystemBackgroundColor": ([1, 1], [0.173, 0.173, 0.18, 1]), "systemGroupedBackgroundColor": ([0.949, 0.949, 0.969, 1], [0, 1]),
            "secondarySystemGroupedBackgroundColor": ([1, 1], [0.11, 0.11, 0.118, 1]), "tertiarySystemGroupedBackgroundColor": ([0.949, 0.949, 0.969, 1], [0.173, 0.173, 0.18, 1]),
            "separatorColor": ([0.235, 0.235, 0.263, 0.29], [0.329, 0.329, 0.345, 0.6]), "opaqueSeparatorColor": ([0.776, 0.776, 0.784, 1], [0.22, 0.22, 0.227, 1]),
            "linkColor": ([0, 0.478, 1, 1], [0.035, 0.518, 1, 1]), "systemBlueColor": ([0, 0.533, 1, 1], [0, 0.569, 1, 1]), "systemRedColor": ([1, 0.22, 0.235, 1], [1, 0.259, 0.271, 1]),
            "systemGreenColor": ([0.204, 0.78, 0.349, 1], [0.188, 0.82, 0.345, 1]), "systemOrangeColor": ([1, 0.553, 0.157, 1], [1, 0.573, 0.188, 1]),
            "systemYellowColor": ([1, 0.8, 0, 1], [1, 0.839, 0, 1]), "systemPinkColor": ([1, 0.176, 0.333, 1], [1, 0.216, 0.373, 1]), "systemPurpleColor": ([0.796, 0.188, 0.878, 1], [0.859, 0.204, 0.949, 1]),
            "systemIndigoColor": ([0.38, 0.333, 0.961, 1], [0.427, 0.486, 1, 1]), "systemTealColor": ([0, 0.765, 0.816, 1], [0, 0.824, 0.878, 1]), "systemCyanColor": ([0, 0.753, 0.91, 1], [0.235, 0.827, 0.996, 1]),
            "systemMintColor": ([0, 0.784, 0.702, 1], [0, 0.855, 0.765, 1]), "systemBrownColor": ([0.675, 0.498, 0.369, 1], [0.718, 0.541, 0.4, 1]),
            "systemGrayColor": ([0.557, 0.557, 0.576, 1], [0.557, 0.557, 0.576, 1]), "systemGray2Color": ([0.682, 0.682, 0.698, 1], [0.388, 0.388, 0.4, 1]), "systemGray3Color": ([0.78, 0.78, 0.8, 1], [0.282, 0.282, 0.29, 1]),
            "systemGray4Color": ([0.82, 0.82, 0.839, 1], [0.227, 0.227, 0.235, 1]), "systemGray5Color": ([0.898, 0.898, 0.918, 1], [0.173, 0.173, 0.18, 1]), "systemGray6Color": ([0.949, 0.949, 0.969, 1], [0.11, 0.11, 0.118, 1]),
        ]
        let known = table[name] ?? ([0, 1], [1, 1])
        return (isDark ? known.1 : known.0).map { Double(Float($0)) }
    }
}
