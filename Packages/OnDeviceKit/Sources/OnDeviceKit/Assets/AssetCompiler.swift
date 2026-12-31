import Foundation

/// Trasforma i cataloghi in un `Assets.car` come quello di `actool`.
struct AssetCompiler {
    struct Options {
        var minOS = "17.0"
        /// 1 iPhone, 2 iPad.
        var families: Set<Int> = [1, 2]
        /// L'icona dell'app.
        var icon: String?
        /// Quelle che l'app può scegliere mentre è in uso; nil vuol dire tutte.
        var alternates: Set<String>? = []
        /// Il colore d'accento dell'app.
        var accent: String?
    }

    struct Output {
        var files: [(path: String, url: URL)] = []
        var warnings: [String] = []
        /// Le chiavi di `Info.plist` per l'icona, il colore d'accento e le lingue.
        var info: [String: Any] = [:]
    }

    static let fileName = "Assets.car"
    let directory: URL
    var options = Options()

    /// Una versione di una risorsa, prima di finire nel catalogo.
    struct Entry {
        var name: String
        var part: UInt16
        var element = CarArchive.element
        var key: CarArchive.Key = [:]
        var locale: String?
        var rendition: CarRendition
        var layers: [Layer] = []
        var link: Link?
        /// I pixel, per le immagini che possono stare in un atlante.
        var bitmap: CarBitmap?
    }

    func compile(_ catalogs: [AssetCatalog]) throws -> Output {
        try? FileManager.default.removeItem(at: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var output = Output(), archive = CarArchive()
        output.warnings = catalogs.flatMap(\.warnings)
        func unique<T>(_ items: [T], _ name: (T) -> String) -> [T] { var seen = Set<String>(); return items.filter { seen.insert(name($0)).inserted } }

        // Ogni risorsa si prepara per conto suo, in parallelo; poi si aggiungono in ordine.
        var jobs: [(label: String, run: () throws -> [Entry])] = []
        let images = unique(catalogs.flatMap(\.images), \.name)
        // Le immagini di un atlante si preparano insieme.
        for image in images where image.atlas == nil { jobs.append(("Immagine \(image.name)", { try Self.entries(image) })) }
        for color in unique(catalogs.flatMap(\.colors), \.name) { jobs.append(("Colore \(color.name)", { Self.entries(color) })) }
        for item in unique(catalogs.flatMap(\.data), \.name) { jobs.append(("Dati \(item.name)", { try Self.entries(item) })) }
        for symbol in unique(catalogs.flatMap(\.symbols), \.name) { jobs.append(("Simbolo \(symbol.name)", { try Self.entries(symbol) })) }

        for (name, members) in Dictionary(grouping: images.filter { $0.atlas != nil }, by: { $0.atlas! }).sorted(by: { $0.key < $1.key }) {
            jobs.append(("Atlante \(name)", { try Self.atlas(name, members) }))
        }

        let documents = unique(catalogs.flatMap(\.composed), { $0.deletingPathExtension().lastPathComponent })
        func isWanted(_ name: String) -> Bool { name == options.icon || options.alternates?.contains(name) ?? true }
        let composed = Set(documents.map { $0.deletingPathExtension().lastPathComponent })
        // Un documento di Icon Composer prende il posto dell'icona del catalogo con lo stesso nome.
        let icons = unique(catalogs.flatMap(\.icons), \.name).filter { isWanted($0.name) && !composed.contains($0.name) }
        for icon in icons { jobs.append(("Icona \(icon.name)", { try Self.entries(icon, families: options.families) })) }
        var layered: [String: IconDocument] = [:]
        for url in documents where isWanted(url.deletingPathExtension().lastPathComponent) {
            do {
                let document = try IconDocument(url)
                layered[document.name] = document
                jobs.append(("Icona \(document.name)", { try document.entries(families: options.families) }))
                output.warnings += document.warnings
            } catch { output.warnings.append("Icona \(url.lastPathComponent): \(OnDeviceError.describe(error))") }
        }

        for (job, result) in zip(jobs, Self.parallel(jobs.map(\.run))) {
            switch result {
            case .success(let entries): Self.add(entries, to: &archive)
            case .failure(let error): output.warnings.append("\(job.label): \(OnDeviceError.describe(error))")
            }
        }
        if !archive.isEmpty {
            let url = directory.appendingPathComponent(Self.fileName)
            try archive.data(minOS: options.minOS).write(to: url)
            output.files.append((Self.fileName, url))
        }
        let present = Set(icons.map(\.name)).union(layered.keys), main = options.icon.flatMap { name in present.contains(name) ? name : nil }
        var sizes: [String] = []
        if let main {
            do { sizes = try looseIcons(main, icon: icons.first { $0.name == main }, document: layered[main], into: &output) } catch {
                let text = "Icona \(main): \(OnDeviceError.describe(error))"
                if !output.warnings.contains(text) { output.warnings.append(text) }
            }
        }
        let locales = images.flatMap(\.variants).compactMap(\.traits.locale)
        output.info = info(main: main, sizes: sizes, alternates: present.subtracting(main.map { [$0] } ?? []))
        if let accent = options.accent, catalogs.contains(where: { $0.colors.contains { $0.name == accent } }) { output.info["NSAccentColorName"] = accent }
        if !locales.isEmpty { output.info["CFBundleLocalizations"] = Set(locales).sorted() }
        return output
    }

    private static func add(_ entries: [Entry], to archive: inout CarArchive) {
        for entry in entries {
            var key = entry.key
            if let locale = entry.locale { key[.localization] = archive.localization(locale) }
            var rendition = entry.rendition
            let references = references(entry, &archive)
            if !references.isEmpty { rendition.metadata.insert(contentsOf: references, at: rendition.metadata.firstIndex { ![1001, 1003].contains($0.type) } ?? 0) }
            archive.add(rendition, name: entry.name, part: entry.part, element: entry.element, key)
        }
        // Il numero della parte di un'icona è sempre quello dell'immagine; un simbolo porta con sé la versione minima.
        for entry in entries where ![CarArchive.Part.spriteAtlas].contains(entry.part) && entry.element == CarArchive.element {
            let part = switch entry.part {
            case CarArchive.Part.iconSizes: CarArchive.Part.icon
            case CarArchive.Part.vector, CarArchive.Part.symbol: CarArchive.Part.image
            default: entry.part
            }
            archive.addFacet(entry.name, part: part, extra: entry.key[.deploymentTarget].flatMap { entry.part == CarArchive.Part.symbol ? [(.deploymentTarget, $0)] : nil } ?? [])
        }
        for entry in entries where entry.part == CarArchive.Part.spriteAtlas { archive.addFacet(entry.name, part: nil, element: CarArchive.atlasElement) }
    }

    private static func parallel<T>(_ jobs: [() throws -> T]) -> [Result<T, Error>] {
        var results = [Result<T, Error>?](repeating: nil, count: jobs.count)
        let lock = NSLock(), workers = min(jobs.count, max(1, min(4, ProcessInfo.processInfo.activeProcessorCount)))
        var next = 0
        DispatchQueue.concurrentPerform(iterations: workers) { _ in
            while true {
                lock.lock(); let index = next; next += 1; lock.unlock()
                guard index < jobs.count else { return }
                // Una foto grande occupa decine di MB: si libera subito.
                let result = pool { Result { try jobs[index]() } }
                lock.lock(); results[index] = result; lock.unlock()
            }
        }
        return results.map { $0! }
    }

    private static func pool<T>(_ body: () -> T) -> T {
        #if canImport(Darwin)
        return autoreleasepool(invoking: body)
        #else
        return body()
        #endif
    }

    // MARK: Info.plist e PNG sciolti

    /// iOS cerca nel bundle anche questi file, per le versioni che non leggono l'icona dal catalogo: `actool` li mette sempre.
    private func looseIcons(_ name: String, icon: AssetCatalog.Icon?, document: IconDocument?, into output: inout Output) throws -> [String] {
        var sizes: [String] = []
        for (family, size, points, suffix) in [(1, "60x60", 60.0, "@2x"), (2, "76x76", 76.0, "@2x~ipad")] where options.families.contains(family) {
            let file = "\(name)\(size)\(suffix).png", url = directory.appendingPathComponent(file)
            guard try write(icon, document, points: points, idiom: family == 1 ? "iphone" : "ipad", to: url) else { continue }
            output.files.append((file, url))
            sizes.append(size)
        }
        return sizes
    }

    private func write(_ icon: AssetCatalog.Icon?, _ document: IconDocument?, points: Double, idiom: String, to url: URL) throws -> Bool {
        #if canImport(ImageIO)
        let side = Int(points * 2)
        if let document { try AssetPixels.writeIcon(try document.flattened(.any), side: side, to: url); return true }
        let items = (icon?.items ?? []).filter { $0.appearance == .any }
        guard let item = items.first(where: { $0.points == points && $0.scale == 2 && [idiom, "universal"].contains($0.idiom) }) ?? items.max(by: { $0.points * Double($0.scale) < $1.points * Double($1.scale) }) else { return false }
        try AssetPixels.writeIcon(try AssetPixels.load(item.file), side: side, to: url)
        return true
        #else
        return false
        #endif
    }

    private func info(main: String?, sizes: [String], alternates: Set<String>) -> [String: Any] {
        var result: [String: Any] = [:]
        for (family, key) in [(1, "CFBundleIcons"), (2, "CFBundleIcons~ipad")] where options.families.contains(family) {
            var icons: [String: Any] = [:]
            if let main { icons["CFBundlePrimaryIcon"] = ["CFBundleIconFiles": sizes.filter { family == 2 || $0 != "76x76" }.map { main + $0 }, "CFBundleIconName": main] }
            if !alternates.isEmpty { icons["CFBundleAlternateIcons"] = Dictionary(uniqueKeysWithValues: alternates.map { ($0, ["CFBundleIconName": $0]) }) }
            if !icons.isEmpty { result[key] = icons }
        }
        return result
    }

    // MARK: Immagini

    static func key(_ traits: AssetCatalog.Traits, scale: Int) -> CarArchive.Key {
        var key: CarArchive.Key = [.scale: UInt16(scale), .appearance: UInt16(traits.appearance.rawValue)]
        key[.idiom] = switch traits.idiom { case "iphone": 1; case "ipad": 2; case "car": 4; case "ios-marketing": 6; default: 0 }
        key[.subtype] = subtype(traits.subtype)
        if traits.isP3 { key[.gamut] = 1 }
        key[.direction] = traits.isRightToLeft.map { $0 ? 4 : 5 } ?? 0
        func size(_ value: String?) -> UInt16 { switch value { case "compact": 1; case "regular": 2; default: 0 } }
        key[.widthClass] = size(traits.width)
        key[.heightClass] = size(traits.height)
        return key
    }

    /// L'altezza dello schermo in punti (`retina4`) o in pixel (`2436h`).
    private static func subtype(_ name: String?) -> UInt16 {
        guard let name else { return 0 }
        return name == "retina4" ? 568 : UInt16(name.prefix { $0.isNumber }) ?? 0
    }

    static func entries(_ image: AssetCatalog.Image) throws -> [Entry] {
        // Una sola direzione vuol dire che nell'altra l'immagine si specchia.
        let directions = Set(image.variants.map(\.traits.isRightToLeft)), isMirrored = directions.count == 1 && directions.first! != nil
        var flags: CarRendition.Flags = switch image.intent { case .automatic: .automatic; case .template: .template; case .original: [] }
        if isMirrored { flags.insert(.mirrored) }
        return try image.variants.flatMap { variant -> [Entry] in
            let file = variant.file, name = file.lastPathComponent
            func pixels(_ bitmap: CarBitmap, scale: Int, flags: CarRendition.Flags, factor: Double = 1, wide: Bool = false) -> Entry {
                var result = entry(rendition(bitmap, scale: scale, flags: flags, factor: factor), scale: scale, wide: wide)
                if image.atlas != nil, !wide, !bitmap.isWide { result.bitmap = geometry(bitmap, factor: factor).0 }
                return result
            }
            func entry(_ rendition: CarRendition, scale: Int, part: UInt16 = CarArchive.Part.image, wide: Bool = false) -> Entry {
                var key = key(variant.traits, scale: scale)
                if wide { key[.gamut] = 1 }
                return Entry(name: image.name, part: part, key: key, locale: variant.traits.locale, rendition: rendition)
            }
            func geometry(_ bitmap: CarBitmap, factor: Double = 1) -> (CarBitmap, CarGeometry) {
                var geometry = CarGeometry(width: bitmap.width, height: bitmap.height, slicing: variant.slicing, factor: factor)
                if let insets = variant.alignment { geometry.insets = .init(top: insets.top * factor, left: insets.left * factor, bottom: insets.bottom * factor, right: insets.right * factor) }
                return (CarGeometry.apply(variant.slicing, to: bitmap, factor: factor), geometry)
            }
            func rendition(_ bitmap: CarBitmap, scale: Int, flags: CarRendition.Flags, factor: Double = 1) -> CarRendition {
                let (pixels, geometry) = geometry(bitmap, factor: factor)
                return CarRendition(bitmap: pixels, geometry: geometry, name: name, scale: scale, flags: flags)
            }
            switch file.pathExtension.lowercased() {
            case let type where type == "svg" || type == "pdf":
                var list: [Entry] = [], kind = flags
                kind.insert(.vector)
                if image.preservesVector { kind.insert(.preservesVector) }
                // Il disegno resta nel catalogo, da ingrandire quando serve; se non si riesce a disegnarlo adesso basta lui.
                let source = CarRendition(name: name, layout: CarRendition.Layout.vector, flags: .vector, format: type == "svg" ? "SVG " : "PDF ", metadata: [CarRendition.composition(opacity: 1), CarRendition.orientation()],
                                          body: CarRendition.raw(try Data(contentsOf: file), compressible: type == "svg"))
                list.append(entry(source, scale: image.preservesVector ? 1 : 0, part: image.preservesVector ? CarArchive.Part.vector : CarArchive.Part.image))
                for scale in variant.traits.scale.map({ [$0] }) ?? [1, 2, 3] { list.append(pixels(try AssetPixels.vector(file, scale: scale), scale: scale, flags: kind, factor: Double(scale))) }
                return list
            case let type where ["jpg", "jpeg", "heic", "heif"].contains(type) && variant.slicing == nil && image.atlas == nil:
                let info = try AssetPixels.info(file), scale = variant.traits.scale ?? 1, isHEIF = type.hasPrefix("he")
                guard info.isRGB else { return try raster() }
                // iOS legge da sé questi formati: decodificarli occuperebbe molto di più.
                var geometry = CarGeometry(width: info.width, height: info.height)
                if let insets = variant.alignment { geometry.insets = insets }
                let raw = CarRendition(name: name, layout: CarRendition.Layout.onePart, flags: flags, scale: scale, format: isHEIF ? "HEIF" : "JPEG",
                                       metadata: geometry.metadata + [CarRendition.composition(opacity: 1), CarRendition.orientation(info.orientation)], body: CarRendition.raw(try Data(contentsOf: file)))
                var result = entry(raw, scale: scale)
                if isHEIF { result.key[.deploymentTarget] = 2 }
                return [result]
            default: return try raster()
            }
            func raster() throws -> [Entry] {
                let scale = variant.traits.scale ?? 1, (standard, wide) = try AssetPixels.bitmaps(file)
                if variant.traits.isP3 { return [pixels(wide ?? standard, scale: scale, flags: flags)] }
                return [pixels(standard, scale: scale, flags: flags)] + (wide.map { [pixels($0, scale: scale, flags: flags, wide: true)] } ?? [])
            }
        }
    }

    // MARK: Colori

    static func entries(_ color: AssetCatalog.Color) -> [Entry] {
        color.variants.map { variant in
            let rendition = CarRendition(name: color.name, layout: CarRendition.Layout.color, metadata: [CarRendition.composition(opacity: 0), CarRendition.orientation()],
                                         body: body(variant.value, isDark: variant.traits.isDark))
            return Entry(name: color.name, part: CarArchive.Part.color, key: key(variant.traits, scale: 1), locale: variant.traits.locale, rendition: rendition)
        }
    }

    static func body(_ value: AssetCatalog.Color.Value, isDark: Bool = false) -> Data {
        func components(_ numbers: [Double], _ space: UInt32) -> Data {
            numbers.reduce(into: Data("RLOC".utf8) + CarRendition.words([1, Int(space), numbers.count])) { $0.append(little: $1.bitPattern) }
        }
        switch value {
        case .components(let numbers, let space): return components(numbers, space.rawValue)
        case .system(let name):
            // iOS cerca il colore per nome; questi componenti valgono solo se non lo conosce.
            let known = SystemColor.components(name, isDark: isDark), space = known.count == 2 ? AssetCatalog.Color.Space.gray : .sRGB
            return components(known, space.rawValue | 0x100) + Data("RLOC".utf8) + CarRendition.words([1, name.utf8.count]) + Data(name.utf8)
        }
    }

    // MARK: Icone

    /// Le icone con ogni misura disegnata a parte, oppure con un'unica immagine da 1024 da cui iOS ricava le altre.
    static func entries(_ icon: AssetCatalog.Icon, families: Set<Int>) throws -> [Entry] {
        typealias Item = AssetCatalog.Icon.Item
        struct Slot: Hashable { let idiom: UInt16, subtype: UInt16, points: Double, scale: Int, appearance: Int }
        var slots: [(slot: Slot, item: Item)] = [], seen = Set<Slot>()
        func add(_ item: Item, idiom: UInt16, subtype: UInt16 = 0, points: Double, scale: Int) {
            let slot = Slot(idiom: idiom, subtype: subtype, points: points, scale: scale, appearance: item.appearance.rawValue)
            if seen.insert(slot).inserted { slots.append((slot, item)) }
        }
        for item in icon.items {
            let idioms: [UInt16] = switch item.idiom { case "iphone": [1]; case "ipad": [2]; case "car": [4]; case "ios-marketing": [6]; default: [1, 2] }
            for idiom in idioms where idiom > 2 || families.contains(Int(idiom)) {
                add(item, idiom: idiom, points: item.points, scale: item.scale)
                // Gli iPhone con schermo da 1792 pixel usano l'icona grande a densità doppia.
                if idiom == 1, item.points == 60, item.scale == 3, !item.isMaster { add(item, idiom: 1, subtype: 1792, points: 90, scale: 2) }
            }
        }
        guard !slots.isEmpty else { return [] }
        let sizes = Set(slots.map(\.slot.points)).sorted(), indexes = Dictionary(uniqueKeysWithValues: sizes.enumerated().map { ($1, $0 + 1) })
        var entries: [Entry] = [], decoded: [URL: CarRendition] = [:]
        for (slot, item) in slots {
            var rendition = try decoded[item.file] ?? CarRendition(bitmap: AssetPixels.bitmaps(item.file).standard, name: item.file.lastPathComponent, scale: slot.scale)
            decoded[item.file] = rendition
            rendition.scale = slot.scale
            entries.append(Entry(name: icon.name, part: CarArchive.Part.icon,
                                 key: [.appearance: UInt16(slot.appearance), .scale: UInt16(slot.scale), .idiom: slot.idiom, .subtype: slot.subtype, .dimension2: UInt16(indexes[slot.points]!)], rendition: rendition))
        }
        return entries + holders(icon.name, slots.map { ($0.slot.idiom, $0.slot.subtype, $0.slot.points, indexes[$0.slot.points]!) })
    }

    /// Per ogni dispositivo, l'elenco delle misure disponibili.
    static func holders(_ name: String, _ sizes: [(idiom: UInt16, subtype: UInt16, points: Double, index: Int)]) -> [Entry] {
        struct Device: Hashable { let idiom: UInt16, subtype: UInt16 }
        return Dictionary(grouping: sizes, by: { Device(idiom: $0.idiom, subtype: $0.subtype) }).map { device, sizes in
            let list = Dictionary(sizes.map { ($0.index, Int($0.points)) }) { first, _ in first }.sorted { $0.key < $1.key }
            let body = Data("SISM".utf8) + CarRendition.words([1, list.count] + list.flatMap { [$0.value, $0.value, $0.key] })
            return Entry(name: name, part: CarArchive.Part.iconSizes, key: [.scale: 1, .idiom: device.idiom, .subtype: device.subtype],
                         rendition: CarRendition(name: name, layout: CarRendition.Layout.iconSizes, metadata: [CarRendition.composition(opacity: 0), CarRendition.orientation()], body: body))
        }.sorted { ($0.key[.idiom]!, $0.key[.subtype]!) < ($1.key[.idiom]!, $1.key[.subtype]!) }
    }
}
