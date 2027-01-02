import Foundation

/// Un elemento o un attributo di un'interfaccia che qui non si sa tradurre.
struct InterfaceUnsupported: LocalizedError, CustomStringConvertible {
    let detail: String
    var description: String { "non so tradurre " + detail }
    var errorDescription: String? { description }
}

/// Costruisce un file `.nib`: gli oggetti di primo livello, i loro collegamenti e i valori da impostare al caricamento.
final class NibBuilder {
    typealias Element = InterfaceDocument.Element

    let context: InterfaceContext
    private(set) var top: [NibObject] = []
    private(set) var all: [NibObject] = []
    /// Il contenuto delle celle scritte prima di Xcode 11, che prende i vincoli della cella.
    var oldCells: [String: NibObject] = [:]
    var connections: [NibObject] = []
    var keyValues: [NibObject] = []
    var accessibility: [NibObject] = []
    /// Gli oggetti già costruiti, con l'identificativo che hanno nel documento.
    var objects: [String: NibObject] = [:]
    /// Le viste a cui appartengono le aree di layout usate dai vincoli.
    var guides: [String: (owner: Element, key: String)] = [:]
    /// Gli oggetti che stanno in un altro file: qui li sostituisce un segnaposto, che UIKit riempie quando carica questo.
    var outside: ((String) -> NibObject?)?
    private(set) var externals: [(name: String, id: String, object: NibObject)] = []
    /// Le righe scritte a mano di una tabella.
    var rows: NibObject?
    /// Ciò che si scrive solo quando tutti gli altri oggetti esistono.
    var later: [() throws -> Void] = []
    var variations: [(object: NibObject, element: Element, root: NibObject)] = []
    private var strings: [String: NibObject] = [:]
    private var numbers: [Int: NibObject] = [:]
    private var colors: [String: NibObject] = [:], images: [String: NibObject] = [:]
    var fonts: [String: NibObject] = [:]

    init(_ context: InterfaceContext) {
        self.context = context
        for (id, name) in [("-1", "IBFilesOwner"), ("-2", "IBFirstResponder")] { let object = proxy(name); objects[id] = object; add(top: object) }
    }

    func proxy(_ name: String) -> NibObject { NibObject("UIProxyObject", [("UIProxiedObjectIdentifier", string(name))]) }
    func add(top object: NibObject) { top.append(object); add(object) }
    func add(_ object: NibObject) { if !all.contains(where: { $0 === object }) { all.append(object) } }

    func find(_ id: String) -> NibObject? {
        if let known = objects[id] { return known }
        guard let object = outside?(id) else { return nil }
        let name = "UpstreamPlaceholder-\(externals.count + 1)", made = proxy(name)
        externals.append((name, id, object))
        objects[id] = made
        top.insert(made, at: externals.count + 1)
        all.insert(made, at: externals.count + 1)
        return made
    }

    func outlet(_ name: String, _ source: NibObject, _ target: NibObject) -> NibObject { NibObject("UIRuntimeOutletConnection", [("UILabel", string(name)), ("UISource", .object(source)), ("UIDestination", .object(target))]) }

    /// Il modello di una cella è un file intero dentro a questo.
    func model(_ element: Element) throws -> (file: NibObject, externals: NibObject) {
        let inner = NibBuilder(context), file = NibObject("UINib", [("captureEnclosingNIBBundleOnDecode", .bool(true))]), table = NibObject("NSMutableDictionary", [("NSInlinedValue", .bool(true))])
        inner.outside = { [unowned self] id in find(id) }
        inner.add(top: try inner.view(element))
        later.append { [unowned self] in
            try inner.finish([element])
            file["archiveData"] = .object(NibObject("NSData", [("NS.bytes", .data(try inner.write()))]))
            for item in inner.externals { table.append(NibArchive.item, string(item.name)); table.append(NibArchive.item, .object(item.object)) }
        }
        return (file, table)
    }

    func write() throws -> Data {
        let none = NibValue.array([])
        func list(_ items: [NibObject]) -> NibValue { items.isEmpty ? none : .array(items) }
        let root = NibObject("NSObject", [("UINibTopLevelObjectsKey", list(top)), ("UINibObjectsKey", list(all)), ("UINibConnectionsKey", list(connections)), ("UINibVisibleWindowsKey", none), ("UINibAccessibilityConfigurationsKey", list(accessibility)),
                                          ("UINibTraitStorageListsKey", list(try traitStorages())), ("UINibKeyValuePairsKey", list(keyValues)), ("IBUINibLNEVersionKey", .integer(1))])
        return NibArchive.write(root, fallbacks: ["UIColor": ["NSColor"], "UIFont": ["NSFont"], "UITableViewCellContentView": ["UIView"]])
    }

    // MARK: Valori semplici

    func string(_ text: String) -> NibValue {
        if let known = strings[text] { return .object(known) }
        guard case .object(let made) = NibValue.string(text) else { return .null }
        strings[text] = made
        return .object(made)
    }
    func number(_ number: Int) -> NibValue {
        if let known = numbers[number] { return .object(known) }
        guard case .object(let made) = NibValue.number(number) else { return .null }
        numbers[number] = made
        return .object(made)
    }
    func double(_ number: Double) -> NibValue { .object(NibObject("NSNumber", [("NS.dblval", .double(number))])) }
    /// Un testo che chi usa l'app vede: se l'interfaccia ha delle traduzioni, si cerca anche in quelle.
    func localized(_ text: String, _ element: Element, _ property: String) -> NibValue {
        guard context.isLocalized, let id = element.attributes["id"], !text.isEmpty else { return string(text) }
        return .object(NibObject("NSLocalizableString", [("NS.bytes", .data(Data(text.utf8))), ("NSKey", string("\(id).\(property)")), ("NSDev", string(text))]))
    }

    /// La posizione di una vista. Xcode 8 la scriveva anche come distanza dai bordi (`frameInset`), con le misure accanto.
    static func frame(_ element: Element) throws -> [Double]? {
        if let frame = element.child("frame") { return try rect(frame) }
        guard let inset = element.child("frameInset") else { return nil }
        inset.ignoreAll()
        // Le viste esterne non hanno bordi a cui riferirsi.
        guard element.parent?.name != "objects" else { return nil }
        return [inset.number("minX") ?? 0, inset.number("minY") ?? 0, inset.number("width") ?? 0, inset.number("height") ?? 0]
    }

    static func rect(_ element: Element) throws -> [Double] {
        try ["x", "y", "width", "height"].map { key in
            guard let number = element.number(key) else { throw InterfaceUnsupported(detail: "la misura \(key) di \(element.name)") }
            return number
        }
    }
    static func text(_ number: Double) -> String {
        if number == number.rounded(), abs(number) < 1e15 { return String(Int(number)) }
        return "\(number)"
    }
    func value(rect: [Double]) -> NibValue { .object(NibObject("NSValue", [("NS.special", .integer(3)), ("NS.rectval", string("{{\(Self.text(rect[0])), \(Self.text(rect[1]))}, {\(Self.text(rect[2])), \(Self.text(rect[3]))}}"))])) }
    func value(size: [Double]) -> NibValue { .object(NibObject("NSValue", [("NS.special", .integer(2)), ("NS.sizeval", string("{\(Self.text(size[0])), \(Self.text(size[1]))}"))])) }
    func value(point: [Double]) -> NibValue { .object(NibObject("NSValue", [("NS.special", .integer(1)), ("NS.pointval", string("{\(Self.text(point[0])), \(Self.text(point[1]))}"))])) }

    func value(insets: [Double]) -> NibValue { .object(NibObject("NSValue", [("NS.special", .integer(11))] + zip(["top", "left", "bottom", "right"], insets).map { ("NS.edgeval.\($0)", .double($1)) })) }

    func set(_ object: NibObject, _ path: String, _ value: NibValue) { keyValues.append(NibObject("UINibKeyValuePair", [("UIObject", .object(object)), ("UIValue", value), ("UIKeyPath", string(path))])) }

    /// `customClass`: UIKit crea la classe dell'app al posto di quella scritta.
    func swap(_ object: NibObject, _ element: Element, original: String? = nil) {
        guard let name = context.className(element) else { return }
        let old = original ?? object.type
        guard name != old else { return }
        object.type = "UIClassSwapper"
        object["UIClassName"] = string(name)
        object["UIOriginalClassName"] = string(old)
    }

    // MARK: Colori

    func color(_ element: Element) throws -> NibValue {
        if element.name == "nil" { element.ignore("key"); return .null }
        guard element.name == "color" else { throw InterfaceUnsupported(detail: "il colore \(element.name)") }
        element.ignore("key")
        let color = NibObject("UIColor")
        if let name = element["name"] ?? element["systemColor"] ?? element["xcode11CocoaTouchSystemColor"] ?? element["cocoaTouchSystemColor"] {
            element.ignore("systemColor", "xcode11CocoaTouchSystemColor", "cocoaTouchSystemColor")
            let isNamed = element.attributes["name"] != nil, key = "\(isNamed)\(name)"
            element.ignore("red", "green", "blue", "white", "alpha", "colorSpace", "customColorSpace")
            if let known = colors[key] { return .object(known) }
            if isNamed { color["UIDynamicCatalogName"] = string(name); color["UIDynamicCatalogUseNibBundle"] = .bool(true) } else { color["UISystemColorName"] = string(name) }
            let stored = context.resource(isNamed ? "namedColor" : "systemColor", name)?.first("color") ?? (element.attributes["colorSpace"] != nil ? element : nil)
            // Un colore che non c'è: Interface Builder scrive questo al suo posto.
            components(try stored.map(Self.numbers) ?? (isNamed ? [0.329, 0.324, 0.478, 0.33].map { Double(Float($0)) } : [0, 1]), of: color)
            colors[key] = color
            return .object(color)
        }
        let numbers = try Self.numbers(element), key = numbers.map { "\($0)" }.joined(separator: " ")
        if let known = colors[key] { return .object(known) }
        // I colori che UIKit ha già pronti.
        if numbers == [0, 0] { color["UISystemColorName"] = string("clearColor") } else if (element.attributes["colorSpace"] == "calibratedWhite" || element.attributes["customColorSpace"] == "genericGamma22GrayColorSpace"), numbers == [1, 1] || numbers == [0, 1] { color["UISystemColorName"] = string(numbers[0] == 1 ? "whiteColor" : "blackColor") }
        components(numbers, of: color)
        colors[key] = color
        return .object(color)
    }

    func plainColor(_ numbers: [Double]) -> NibValue { let color = NibObject("UIColor"); components(numbers, of: color); return .object(color) }

    private func components(_ numbers: [Double], of color: NibObject) {
        let isGray = numbers.count == 2, names = isGray ? ["UIWhite", "UIAlpha"] : ["UIRed", "UIGreen", "UIBlue", "UIAlpha"]
        color["UIColorComponentCount"] = .integer(numbers.count)
        for (name, number) in zip(names, numbers) {
            color[name] = .float(Float(number))
            if Double(Float(number)) != number { color["\(name)-Double"] = .double(number) }
        }
        let shown = numbers.last == 1 ? numbers.dropLast() : numbers[...]
        color[isGray ? "NSWhite" : "NSRGB"] = .data(Data(shown.map { String(format: "%.3g", $0) }.joined(separator: " ").utf8))
        color["NSColorSpace"] = .integer(isGray ? 4 : 2)
    }

    /// I valori in sRGB, o il grigio, con la trasparenza alla fine.
    private static func numbers(_ element: Element) throws -> [Double] {
        element.isUsed = true
        let encode = { (x: Double) in x <= 0.0031308 ? 12.92 * x : 1.055 * pow(x, 1 / 2.4) - 0.055 }
        let alpha = element.number("alpha") ?? 1, space = (element["colorSpace"] ?? "", element["customColorSpace"] ?? "")
        if let white = element.number("white") {
            switch space {
            case ("calibratedWhite", _), ("custom", "calibratedWhite"): return [Double(Float(encode(pow(white, 1.8)))), alpha]
            case ("custom", "genericGamma22GrayColorSpace"), ("deviceWhite", _), ("deviceRGB", _), ("", _): return [white, alpha]
            default: throw InterfaceUnsupported(detail: "i colori \(space.0) \(space.1)")
            }
        }
        // Quasi uguale alla conversione di ColorSync, che usa il profilo di una stampante.
        if let black = element.number("black"), let inks = Optional(["cyan", "magenta", "yellow"].map({ element.number($0) ?? 0 })) { return inks.map { (1 - $0) * (1 - black) } + [alpha] }
        guard let red = element.number("red"), let green = element.number("green"), let blue = element.number("blue") else { throw InterfaceUnsupported(detail: "un colore in \(space.0) \(space.1)") }
        func convert(_ matrix: [[Double]], _ decode: (Double) -> Double) -> [Double] {
            let linear = [red, green, blue].map(decode)
            return matrix.map { row in Double(Float(encode(zip(row, linear).reduce(0) { $0 + $1.0 * $1.1 }))) } + [alpha]
        }
        switch space {
        case ("deviceRGB", _): return [red, green, blue].map { Double(Float($0)) } + [alpha]
        case ("custom", "sRGB"), ("custom", "extendedSRGB"): return [red, green, blue].map { ($0 * 1e10).rounded() / 1e10 } + [alpha]
        case ("calibratedRGB", _), ("custom", "calibratedRGB"): return convert([[1.02511903, -0.0263797, 0.00130102], [0.01955016, 0.94794496, 0.03251743], [-0.00179308, -0.00151531, 1.00301185]]) { pow($0, 1.8) }
        case ("custom", "displayP3"): return convert([[1.22483897, -0.224804492, 0], [-0.0420450466, 1.04206954, 0], [-0.0196478058, -0.0786470459, 1.09786726]]) { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
        case ("custom", "adobeRGB1998"): return convert([[1.39835574, -0.39835574, 0], [0, 1, 0], [0, -0.04292933, 1.04292933]]) { pow($0, 2.19921875) }
        default: throw InterfaceUnsupported(detail: "i colori \(space.0) \(space.1)")
        }
    }

    // MARK: Immagini

    /// `foto`, un'immagine dell'app, oppure un simbolo di sistema.
    func image(_ name: String, system: Bool, configuration: NibValue = .null, key: String = "") -> NibValue {
        let id = "\(system)\(name) \(key)"
        if let known = images[id] { return .object(known) }
        let size = system ? [0.0, 0.0] : [1.0, 1.0]
        let made = NibObject("UIImageNibPlaceholder", [("UIImageWidth", .float(Float(size[0]))), ("UIImageHeight", .float(Float(size[1]))), ("UIResourceName", string(name)), ("UISystemSymbolResourceName", system ? string(name) : .null),
                                                       ("UISymbolImageConfiguration", configuration), ("UIResourceCatalogName", .null)])
        images[id] = made
        return .object(made)
    }

    /// Un'immagine scritta come attributo (`image="foto" catalog="system"`) o come `imageReference`.
    func image(_ element: Element, _ key: String) throws -> NibValue? {
        if let name = element[key] { return image(name, system: element["catalog"] == "system") }
        guard let reference = element.child(key), reference.name == "imageReference" else { return nil }
        guard let name = reference["image"] else { throw InterfaceUnsupported(detail: "un'immagine senza nome") }
        let isSystem = reference["catalog"] == "system"
        let configuration = try symbol(reference), id = ["symbolScale", "scale", "weight", "pointSize", "textStyle", "renderingMode", "variableValue"].compactMap { reference.attributes[$0] }.joined(separator: "/")
        let found = image(name, system: isSystem, configuration: configuration ?? .null, key: id)
        if case .object(let made) = found {
            // Contano solo questi due: gli altri modi li riscrive il codice dell'app.
            if let mode = ["original": 1, "template": 2][reference["renderingMode"] ?? ""] { made["UIRenderingMode"] = .integer(mode) }
            if let value = reference.number("variableValue") { made["UIImageVariableValue"] = .double(value) }
        }
        return found
    }

    func symbol(_ element: Element) throws -> NibValue? {
        let configuration = NibObject("UIImageSymbolConfiguration")
        let scales = ["default": -1, "small": 1, "medium": 2, "large": 3], weights = ["unspecified": 0, "ultraLight": 1, "thin": 2, "light": 3, "regular": 4, "medium": 5, "semibold": 6, "bold": 7, "heavy": 8, "black": 9]
        if let text = element["symbolScale"] ?? element["scale"] { guard let scale = scales[text] else { throw InterfaceUnsupported(detail: "la scala \(text)") }; if scale > 0 || element.attributes["configurationType"] == "font" { configuration["UISymbolScale"] = .integer(scale) } }
        if element.name != "imageReference", let text = element["renderingMode"], text != "default" { throw InterfaceUnsupported(detail: "il modo \(text) dei simboli") }
        element.ignore("configurationType")
        if let size = element.number("pointSize") { configuration["UIPointSize"] = .float(Float(size)) }
        if let text = element["weight"] { guard let weight = weights[text] else { throw InterfaceUnsupported(detail: "il peso \(text)") }; if weight > 0 { configuration["UISymbolWeight"] = .integer(weight) } }
        // Del carattere contano lo stile o la misura, e il peso se non ce n'è uno scritto apposta.
        if let font = element.child("fontDescription") {
            font.ignore("key")
            var weight = font["weight"] ?? "regular"
            if let style = font["style"] {
                guard Self.styleSizes[style] != nil else { throw InterfaceUnsupported(detail: "lo stile \(style) dei simboli") }
                configuration["UITextStyle"] = string(style)
                if style == "UICTFontTextStyleHeadline" { weight = "semibold" }
            } else {
                let type = font["type"] ?? "system"
                guard font.attributes["name"] == nil, ["system", "boldSystem"].contains(type) else { throw InterfaceUnsupported(detail: "il carattere \(font.attributes["name"] ?? type) dei simboli") }
                configuration["UIPointSize"] = .float(Float(font.number("pointSize") ?? 17))
                if type == "boldSystem" { weight = "bold" }
            }
            guard let value = weights[weight] else { throw InterfaceUnsupported(detail: "il peso \(weight)") }
            if configuration["UISymbolWeight"] == nil { configuration["UISymbolWeight"] = .integer(value) }
        }
        return configuration.values.isEmpty ? nil : .object(configuration)
    }
}
