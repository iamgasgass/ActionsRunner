import Foundation
#if canImport(ImageIO)
import CoreGraphics
#endif

/// Un'icona a livelli di Icon Composer (`.icon`). iOS 26 la compone da sé; per le versioni prima c'è l'immagine già disegnata.
struct IconDocument {
    enum Fill: Hashable {
        case solid([Double], AssetCatalog.Color.Space)
        /// Una sfumatura ricavata da un colore solo.
        case automaticGradient([Double], AssetCatalog.Color.Space)
        case linear([Stop], start: [Double], stop: [Double])
        case systemLight, systemDark
    }
    struct Stop: Hashable { let color: [Double], space: AssetCatalog.Color.Space }

    struct Layer {
        let image: String
        var fill: Fill?
        var isGlass = true
        var blend = 0, opacity = 1.0
        var scale = 1.0, x = 0.0, y = 0.0

        /// Il quadrato in cui si disegna, su una tela di 1024 punti con l'origine in alto a sinistra.
        var frame: (x: Int, y: Int, side: Int) {
            let origin = (1024 - 1024 * scale) / 2
            return (Self.whole((origin + x).rounded(.down)), Self.whole((origin + y).rounded(.down)), Self.whole((1024 * scale).rounded(.up)))
        }
        private static func whole(_ value: Double) -> Int { value.isFinite ? Int(min(max(value, -100_000), 100_000)) : 0 }
    }

    struct Group {
        let name: String
        var layers: [Layer]
        var blend = 0, opacity = 1.0, blur = 0.0
        var isCombined = false, isSpecular = true
        var translucency = 0.3, shadow = 3, shadowOpacity = 0.5
    }

    struct Appearance { var background: Fill, groups: [Group] }

    static let side = 1024
    let name: String
    private(set) var warnings: [String] = []
    private let assets: URL
    private let appearances: [AssetCatalog.Traits.Appearance: Appearance]
    /// L'ordine di CoreUI: scura, chiara, colorata.
    private static let order: [AssetCatalog.Traits.Appearance] = [.dark, .light, .tinted]

    init(_ url: URL) throws {
        name = url.deletingPathExtension().lastPathComponent
        assets = url.appendingPathComponent("Assets")
        let file = url.appendingPathComponent("icon.json")
        guard let data = try? Data(contentsOf: file), data.count < 4 << 20, let json = try? JSONSerialization.jsonObject(with: data) else { throw OnDeviceError("icon.json non è leggibile.") }
        let root = Node(json: json)
        var result: [AssetCatalog.Traits.Appearance: Appearance] = [:], missing = Set<String>()
        for appearance in Self.order { result[appearance] = Self.read(root, appearance, assets: assets, missing: &missing) }
        guard (result[.light]?.groups.count ?? 0) <= 4 else { throw OnDeviceError("un'icona può avere al massimo quattro gruppi di livelli.") }
        appearances = result
        warnings = missing.sorted().map { "Icona \(url.lastPathComponent): manca l'immagine \($0)." }
    }

    // MARK: Lettura

    /// Il valore per un aspetto. `chiave-specializations` conta solo se il valore semplice manca.
    private static func value(_ node: Node, _ key: String, _ appearance: AssetCatalog.Traits.Appearance) -> Node? {
        if let value = node[key] { return value }
        let list = (node["\(key)-specializations"]?.array ?? []).filter { $0["idiom"]?.string == nil || $0["idiom"]?.string == "square" }
        let wanted = switch appearance { case .dark: "dark"; case .tinted: "tinted"; default: "light" }
        return (list.first { $0["appearance"]?.string == wanted } ?? list.first { $0["appearance"]?.string == nil })?["value"]
    }

    private static func read(_ root: Node, _ appearance: AssetCatalog.Traits.Appearance, assets: URL, missing: inout Set<String>) -> Appearance {
        let light = value(root, "fill", .light).map { fill($0) ?? .systemLight } ?? .solid([1, 1], .extendedGray)
        let ownDark = root["fill"] != nil ? nil : (root["fill-specializations"]?.array ?? []).first { $0["appearance"]?.string == "dark" }?["value"].flatMap(fill)
        var result = Appearance(background: appearance == .dark ? ownDark ?? .systemDark : light, groups: [])
        var count = 0
        for node in root["groups"]?.array ?? [] {
            func get(_ key: String) -> Node? { value(node, key, appearance) }
            func isHidden(_ node: Node, _ appearance: AssetCatalog.Traits.Appearance) -> Bool { value(node, "hidden", appearance)?.bool ?? false }
            // Ciò che è sempre nascosto non esiste; il resto diventa trasparente.
            if order.allSatisfy({ isHidden(node, $0) }) { continue }
            var layers: [Layer] = []
            for item in node["layers"]?.array ?? [] where !order.allSatisfy({ isHidden(item, $0) }) {
                guard let file = value(item, "image-name", appearance)?.string, !file.isEmpty else { continue }
                guard AssetName.isPlainName(file), FileManager.default.fileExists(atPath: assets.appendingPathComponent(file).path) else { missing.insert(file); continue }
                var layer = Layer(image: file)
                layer.fill = value(item, "fill", appearance).flatMap { ["automatic", "none"].contains($0.string) ? nil : fill($0) }
                // Una forma bianca al buio prende il colore dello sfondo, che diventa scuro.
                if appearance == .dark, ownDark == nil, item["fill-specializations"] == nil, case .solid(let color, _)? = layer.fill, color.allSatisfy({ $0 >= 1 }) { layer.fill = light }
                layer.isGlass = value(item, "glass", appearance)?.bool ?? true
                layer.blend = blend(value(item, "blend-mode", appearance))
                layer.opacity = isHidden(item, appearance) ? 0 : value(item, "opacity", appearance)?.double ?? 1
                (layer.scale, layer.x, layer.y) = position(value(item, "position", appearance))
                layers.append(layer)
            }
            guard !layers.isEmpty else { continue }
            var name = node["name"]?.string ?? ""
            if name.isEmpty || name.contains("/") || result.groups.contains(where: { $0.name == name }) { count += 1; name = count == 1 ? "Group" : "Group \(count)" }
            // La posizione del gruppo si applica a ogni suo livello.
            let (scale, x, y) = position(get("position"))
            for index in layers.indices { layers[index].x = layers[index].x * scale + x; layers[index].y = layers[index].y * scale + y; layers[index].scale *= scale }
            var group = Group(name: name, layers: layers)
            group.blend = blend(get("blend-mode"))
            group.opacity = isHidden(node, appearance) ? 0 : get("opacity")?.double ?? 1
            group.blur = get("blur-material")?.double ?? 0
            group.isCombined = get("lighting")?.string == "combined"
            group.isSpecular = get("specular")?.bool ?? true
            if let translucency = get("translucency") { group.translucency = translucency["enabled"]?.bool ?? true ? translucency["value"]?.double ?? 0.3 : 0 }
            if let shadow = get("shadow") {
                group.shadow = switch shadow["kind"]?.string { case "none": 0; case "layer-color": 2; default: 3 }
                group.shadowOpacity = shadow["opacity"]?.double ?? 0.5
            }
            result.groups.append(group)
        }
        return result
    }

    private static func blend(_ node: Node?) -> Int {
        ["normal": 0, "multiply": 1, "screen": 2, "overlay": 3, "darken": 4, "lighten": 5, "color-dodge": 6, "color-burn": 7, "soft-light": 8, "hard-light": 9, "plus-darker": 26, "plus-lighter": 27][node?.string ?? ""] ?? 0
    }

    private static func position(_ node: Node?) -> (scale: Double, x: Double, y: Double) {
        let move = node?["translation-in-points"]?.array?.compactMap(\.double) ?? []
        return (node?["scale"]?.double ?? 1, move.first ?? 0, move.count > 1 ? move[1] : 0)
    }

    private static func fill(_ node: Node) -> Fill? {
        if let text = node.string { return ["automatic": .systemLight, "system-light": .systemLight, "system-dark": .systemDark][text] }
        if let color = node["solid"]?.string.flatMap(stop) { return .solid(color.color, color.space) }
        if let color = node["automatic-gradient"]?.string.flatMap(stop) { return .automaticGradient(color.color, color.space) }
        guard let stops = node["linear-gradient"]?.array?.compactMap({ $0.string.flatMap(stop) }), let first = stops.first else { return nil }
        guard stops.count > 1 else { return .solid(first.color, first.space) }
        func point(_ key: String, _ standard: [Double]) -> [Double] {
            guard let point = node["orientation"]?[key], let x = point["x"]?.double, let y = point["y"]?.double else { return standard }
            return [x, y]
        }
        return .linear(stops, start: point("start", [0.5, 0]), stop: point("stop", [0.5, 1]))
    }

    /// `spazio:numeri`, per esempio `display-p3:0,1,0,0.5`.
    private static func stop(_ text: String) -> Stop? {
        let parts = text.split(separator: ":", maxSplits: 1)
        guard parts.count == 2 else { return nil }
        let numbers = parts[1].split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }.map { Double(Float($0)) }
        let space: AssetCatalog.Color.Space = switch parts[0] {
        case "srgb": .sRGB
        case "gray", "gray-gamma-22": .gray
        case "extended-gray": .extendedGray
        case "display-p3": .displayP3
        case "extended-linear-srgb": .extendedLinearSRGB
        default: .extendedSRGB
        }
        guard numbers.count == (space == .gray || space == .extendedGray ? 2 : 4) else { return nil }
        return Stop(color: numbers, space: space)
    }

    // MARK: Catalogo

    private static let dark = [Stop(color: [Double(Float(0.192)), 1], space: .gray), Stop(color: [Double(Float(0.078)), 1], space: .gray)]
    private static let light = [Stop(color: [1, 1], space: .gray), Stop(color: [Double(Float(0.925)), 1], space: .gray)]

    /// I riempimenti di un'icona, ognuno con il suo nome nel catalogo.
    private struct Palette {
        let prefix: String
        private(set) var entries: [AssetCompiler.Entry] = []
        private var names: [Fill: (name: String, part: UInt16)] = [:], colors = 0, gradients = 0

        init(prefix: String) { self.prefix = prefix }

        mutating func add(_ fill: Fill) -> (name: String, part: UInt16) {
            if let known = names[fill] { return known }
            let result: (name: String, part: UInt16)
            switch fill {
            case .solid(let color, let space):
                colors += 1
                result = ("\(prefix)/Color-\(colors)", CarArchive.Part.color)
                append(result, CarRendition.Layout.color, AssetCompiler.body(.components(color, space)))
            case .automaticGradient(let color, let space): result = gradient([Stop(color: color, space: space)], [0.5, 0], [0.5, 1], isLinear: false)
            case .linear(let stops, let start, let stop): result = gradient(stops, start, stop)
            case .systemLight: result = gradient(IconDocument.light, [0.5, 0], [0.5, 1], name: "system-light")
            case .systemDark: result = gradient(IconDocument.dark, [0.5, 0], [0.5, 1], name: "system-dark")
            }
            names[fill] = result
            return result
        }

        private mutating func gradient(_ stops: [Stop], _ start: [Double], _ stop: [Double], isLinear: Bool = true, name: String? = nil) -> (name: String, part: UInt16) {
            if name == nil { gradients += 1 }
            let result = ("\(prefix)/\(name ?? "Gradient-\(gradients)")", CarArchive.Part.gradient)
            var body = Data("ARGG".utf8) + CarRendition.words([stops.count, isLinear ? 1 : 0, 0]) + CarRendition.floats(start + stop)
            for (index, one) in stops.enumerated() {
                let color = add(.solid(one.color, one.space)).name
                body += CarRendition.floats([stops.count == 1 ? 0 : Double(index) / Double(stops.count - 1)]) + CarRendition.words([color.utf8.count + 1]) + Data(color.utf8) + Data([0])
            }
            append(result, CarRendition.Layout.gradient, body)
            return result
        }

        private mutating func append(_ target: (name: String, part: UInt16), _ layout: UInt16, _ body: Data) {
            entries.append(.init(name: target.name, part: target.part, key: [.scale: 1],
                                 rendition: CarRendition(name: target.name, layout: layout, metadata: [CarRendition.composition(opacity: 0), CarRendition.orientation()], body: body)))
        }
    }

    func entries(families: Set<Int>) throws -> [AssetCompiler.Entry] {
        typealias Entry = AssetCompiler.Entry
        let prefix = "\(name)_Assets", tail = [CarRendition.composition(opacity: 1), CarRendition.orientation()]
        var palette = Palette(prefix: prefix), stacks: [Entry] = [], images: [String: Entry] = [:]
        _ = palette.add(.solid([1, 1], .extendedGray))
        for appearance in Self.order {
            guard let look = appearances[appearance] else { continue }
            let key: CarArchive.Key = [.scale: 1, .appearance: UInt16(appearance.rawValue)], background = palette.add(look.background)
            // Dal basso verso l'alto, al contrario del documento.
            var stack = [AssetCompiler.Layer(name: background.name, part: background.part)], groups: [Entry] = []
            for group in look.groups.reversed() {
                let full = "\(name)/\(group.name)"
                var item = AssetCompiler.Layer(name: full, part: CarArchive.Part.iconGroup)
                (item.blend, item.opacity, item.kind, item.blur) = (group.blend, group.opacity, group.isCombined ? 0 : 2, group.blur)
                (item.isSpecular, item.translucency, item.shadow, item.shadowOpacity) = (group.isSpecular, group.translucency, group.shadow, group.shadowOpacity)
                stack.append(item)
                let layers = group.layers.reversed().map { layer -> AssetCompiler.Layer in
                    let target = "\(prefix)/\((layer.image as NSString).deletingPathExtension)", frame = layer.frame
                    if images[target] == nil { images[target] = image(layer.image, name: target) }
                    var item = AssetCompiler.Layer(name: target, part: CarArchive.Part.image)
                    (item.x, item.y, item.width, item.height) = (frame.x, frame.y, frame.side, frame.side)
                    (item.blend, item.opacity, item.kind) = (layer.blend, layer.opacity, layer.isGlass ? 1 : 0)
                    item.fill = layer.fill.map { palette.add($0).name } ?? ""
                    return item
                }
                groups.append(Entry(name: full, part: CarArchive.Part.iconGroup, key: key,
                                    rendition: CarRendition(name: "IconGroup", layout: CarRendition.Layout.iconGroup, scale: 1, format: "DATA", metadata: tail, body: CarRendition.raw(Data())), layers: layers))
            }
            stacks.append(Entry(name: name, part: CarArchive.Part.iconStack, key: key,
                                rendition: CarRendition(name: "\(name).iconstack", layout: CarRendition.Layout.iconStack, width: Self.side, height: Self.side, scale: 1, format: "DATA",
                                                        metadata: [tail[0], AssetCompiler.typeMetadata("public.layeredimage"), tail[1]], body: CarRendition.raw(Data())), layers: stack))
            stacks += groups
        }
        var result = stacks + images.values.sorted { $0.name < $1.name } + palette.entries
        // Il disegno completo, per iOS 18 e precedenti: senza, l'icona sarebbe vuota.
        let idioms = families.sorted().map(UInt16.init)
        #if canImport(ImageIO)
        for (appearance, look) in [(AssetCatalog.Traits.Appearance.any, AssetCatalog.Traits.Appearance.light), (.dark, .dark), (.tinted, .tinted)] {
            let rendition = CarRendition(bitmap: try bitmap(look), name: "\(name)1024x1024.png", scale: 1)
            for idiom in idioms { result.append(Entry(name: name, part: CarArchive.Part.icon, key: [.appearance: UInt16(appearance.rawValue), .scale: 1, .idiom: idiom, .dimension2: 1], rendition: rendition)) }
        }
        #endif
        result += AssetCompiler.holders(name, idioms.map { ($0, 0, Double(Self.side), 1) })
        return result
    }

    private func image(_ file: String, name: String) -> AssetCompiler.Entry? {
        let url = assets.appendingPathComponent(file), type = url.pathExtension.lowercased(), tail = [CarRendition.composition(opacity: 1), CarRendition.orientation()]
        if type == "svg", let data = try? Data(contentsOf: url) {
            return .init(name: name, part: CarArchive.Part.image, key: [.scale: 1], rendition: CarRendition(name: "image.svg", layout: CarRendition.Layout.vector, flags: .vector, format: "SVG ", metadata: tail,
                                                                                                            body: CarRendition.raw(data, compressible: true)))
        }
        guard let bitmap = try? AssetPixels.bitmaps(url).standard else { return nil }
        return .init(name: name, part: CarArchive.Part.image, key: [.scale: 1], rendition: CarRendition(bitmap: bitmap, name: "image.\(type)", scale: 1, flags: .automatic))
    }

    // MARK: Disegno

    #if canImport(ImageIO)
    func flattened(_ appearance: AssetCatalog.Traits.Appearance) throws -> CGImage {
        guard let image = AssetPixels.image(try bitmap(appearance == .any ? .light : appearance)) else { throw OnDeviceError("disegno dell'icona non riuscito.") }
        return image
    }

    /// L'icona piatta: colori, trasparenze e ombre, senza i riflessi del vetro che solo iOS 26 sa disegnare.
    private func bitmap(_ appearance: AssetCatalog.Traits.Appearance) throws -> CarBitmap {
        guard let look = appearances[appearance] else { throw OnDeviceError("aspetto dell'icona mancante.") }
        let side = CGFloat(Self.side), canvas = CGRect(x: 0, y: 0, width: side, height: side)
        return try AssetPixels.draw(width: Self.side, height: Self.side) { context in
            Self.paint(appearance == .tinted ? .systemDark : look.background, in: canvas, context)
            for group in look.groups.reversed() where group.opacity > 0 {
                context.saveGState()
                context.setAlpha(group.opacity)
                context.setBlendMode(Self.mode(group.blend))
                if group.shadow != 0, group.shadowOpacity > 0 { context.setShadow(offset: CGSize(width: 0, height: -8), blur: 20, color: CGColor(gray: 0, alpha: 0.4 * group.shadowOpacity)) }
                context.beginTransparencyLayer(auxiliaryInfo: nil)
                for layer in group.layers.reversed() where layer.opacity > 0 {
                    context.saveGState()
                    context.setAlpha(layer.opacity)
                    context.setBlendMode(Self.mode(layer.blend))
                    context.beginTransparencyLayer(auxiliaryInfo: nil)
                    let frame = layer.frame, rect = CGRect(x: frame.x, y: Self.side - frame.y - frame.side, width: frame.side, height: frame.side)
                    try draw(layer.image, in: rect, context)
                    if let fill = layer.fill { context.setBlendMode(.sourceIn); Self.paint(fill, in: rect, context) }
                    context.endTransparencyLayer()
                    context.restoreGState()
                }
                context.endTransparencyLayer()
                context.restoreGState()
            }
            // iOS colora da sé la versione monocromatica.
            if appearance == .tinted { context.setBlendMode(.saturation); context.setFillColor(gray: 0.5, alpha: 1); context.fill(canvas) }
        }
    }

    private func draw(_ file: String, in rect: CGRect, _ context: CGContext) throws {
        let url = assets.appendingPathComponent(file)
        context.saveGState()
        defer { context.restoreGState() }
        if ["svg", "pdf"].contains(url.pathExtension.lowercased()) {
            let drawing = try AssetPixels.VectorDrawing(url)
            guard drawing.size.width > 0, drawing.size.height > 0 else { return }
            let factor = min(rect.width / drawing.size.width, rect.height / drawing.size.height)
            context.translateBy(x: rect.midX - drawing.size.width * factor / 2, y: rect.midY - drawing.size.height * factor / 2)
            context.scaleBy(x: factor, y: factor)
            drawing.draw(in: context)
        } else {
            let image = try AssetPixels.load(url), factor = min(rect.width / CGFloat(image.width), rect.height / CGFloat(image.height))
            let size = CGSize(width: CGFloat(image.width) * factor, height: CGFloat(image.height) * factor)
            context.draw(image, in: CGRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2, width: size.width, height: size.height))
        }
    }

    private static func mode(_ value: Int) -> CGBlendMode { CGBlendMode(rawValue: Int32(value)) ?? .normal }

    private static func color(_ stop: Stop) -> CGColor {
        let space = switch stop.space {
        case .sRGB, .extendedSRGB: CGColorSpace.extendedSRGB
        case .gray, .extendedGray: CGColorSpace.extendedGray
        case .displayP3: CGColorSpace.displayP3
        case .extendedLinearSRGB: CGColorSpace.extendedLinearSRGB
        }
        return CGColor(colorSpace: CGColorSpace(name: space)!, components: stop.color.map { CGFloat($0) }) ?? CGColor(gray: 1, alpha: 1)
    }

    private static func paint(_ fill: Fill, in rect: CGRect, _ context: CGContext) {
        var colors: [CGColor], start = [0.5, 0.0], end = [0.5, 1.0]
        switch fill {
        case .solid(let color, let space): context.setFillColor(self.color(Stop(color: color, space: space))); context.fill(rect); return
        case .automaticGradient(let color, let space):
            // Dall'alto un po' più chiaro al colore scelto.
            let base = self.color(Stop(color: color, space: space)), sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
            let parts = base.converted(to: sRGB, intent: .defaultIntent, options: nil)?.components ?? [1, 1, 1, 1]
            colors = [CGColor(colorSpace: sRGB, components: parts.enumerated().map { $0 == 3 ? $1 : $1 + (1 - $1) * 0.25 }) ?? base, base]
        case .linear(let stops, let first, let last): (colors, start, end) = (stops.map(self.color), first, last)
        case .systemLight: colors = light.map(self.color)
        case .systemDark: colors = dark.map(self.color)
        }
        guard let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.extendedSRGB)!, colors: colors as CFArray, locations: nil) else { return }
        func point(_ value: [Double]) -> CGPoint { CGPoint(x: rect.minX + rect.width * value[0], y: rect.maxY - rect.height * value[1]) }
        context.saveGState()
        context.clip(to: rect)
        context.drawLinearGradient(gradient, start: point(start), end: point(end), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        context.restoreGState()
    }
    #endif
}
