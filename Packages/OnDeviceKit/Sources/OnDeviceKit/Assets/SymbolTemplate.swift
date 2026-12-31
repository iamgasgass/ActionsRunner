import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// Un simbolo esportato da SF Symbols: un SVG con lo stesso disegno in più pesi e dimensioni, tra linee guida.
struct SymbolTemplate {
    struct Glyph {
        /// Da 1 (Ultralight) a 9 (Black) e da 1 (piccolo) a 3 (grande), come in CoreUI.
        let weight: Int, size: Int
        /// Il disegno da solo, a 17 punti.
        let svg: String
        let width: Double, height: Double
        let baseline: Double, left: Double, right: Double
    }

    static let pointSize = 17.0
    static let weights = ["Ultralight", "Thin", "Light", "Regular", "Medium", "Semibold", "Bold", "Heavy", "Black"], sizes = ["S", "M", "L"]
    /// Quanto spazio in più, a sinistra e a destra, hanno le dimensioni media e grande in ogni peso.
    private static let extraSpace: [[(Double, Double)]] = [
        [(2.6862, 0.0837), (2.7113, 0.8421), (2.7601, 2.3228), (2.7971, 3.4423), (2.8077, 4.9856), (2.8158, 6.1687), (2.8265, 7.7291), (2.8421, 9.9928), (2.856, 12.0158)],
        [(6.2805, -0.3053), (6.3306, 1.2115), (6.4283, 4.173), (6.5023, 6.4121), (6.5695, 9.8639), (6.621, 12.5102), (6.6889, 16.0003), (6.7875, 21.0631), (6.8308, 24.2316)],
    ]
    let version: Double
    let capHeight: Double
    /// 1 se ha i colori, 2 se ha una gerarchia.
    let layers: Int
    let glyphs: [Glyph]

    init(_ data: Data, name: String) throws {
        let reader = Reader(), parser = XMLParser(data: data)
        parser.delegate = reader
        guard parser.parse(), let root = reader.root else { throw OnDeviceError("\(name) non è un SVG leggibile.") }
        var named: [String: Element] = [:]
        root.walk { if let id = $0.attributes["id"], named[id] == nil { named[id] = $0 } }
        func line(_ id: String, _ key: String) -> Double? { named[id]?.attributes[key].flatMap(Double.init) }
        let text = named["template-version"]?.text ?? ""
        let version = text.split { !($0.isNumber || $0 == ".") }.compactMap { Double($0.trimmingCharacters(in: ["."])) }.first ?? 1, unit = Self.pointSize / 100, base = line("Baseline-S", "y1") ?? 696
        capHeight = (base - (line("Capline-S", "y1") ?? base - 70.459)) * unit

        // Lo spazio ai lati di una variante disegnata, dai suoi margini o da quelli generici dei primi modelli.
        let shared = line("left-margin", "x1").flatMap { left in line("right-margin", "x1").map { (left, $0) } }
        func gaps(_ id: String) -> (left: Double, right: Double)? {
            guard let group = named[id] else { return nil }
            let own = line("left-margin-\(id)", "x1").flatMap { left in line("right-margin-\(id)", "x1").map { (left, $0) } }
            guard let (left, right) = own ?? (id.hasPrefix("Regular") ? shared : nil) else { return nil }
            let place = Matrix(group.attributes["transform"]), box = group.children.reduce(into: Box()) { $1.measure(place, into: &$0) }
            return box.isValid ? (box.minX - left, right - box.maxX) : nil
        }
        /// Le varianti senza margini li ricavano da quelle vicine, con le proporzioni che usa Xcode.
        func spacing(_ weight: Int, _ size: Int) -> (left: Double, right: Double) {
            if let own = gaps("\(Self.weights[weight])-\(Self.sizes[size])") { return own }
            guard let regular = gaps("Regular-S") ?? gaps("Regular-M") else { return (0, 0) }
            // Prima della versione 3 vale per tutte quello del peso normale.
            if version < 3 { return regular }
            let blend = [0, 0.2258, 0.6667, 1, 0.18, 0.318, 0.5, 0.764, 1][weight], first = weight < 4 ? gaps("Ultralight-S") ?? regular : regular, last = weight < 4 ? regular : gaps("Black-S") ?? regular
            let extra = size == 0 ? (0, 0) : Self.extraSpace[size - 1][weight]
            return (first.left + (last.left - first.left) * blend + extra.0, first.right + (last.right - first.right) * blend + extra.1)
        }

        let styles = Self.styles(root)
        var glyphs: [Glyph] = [], layers = 0
        for (sizeIndex, size) in Self.sizes.enumerated() {
            let baseline = line("Baseline-\(size)", "y1") ?? base + 430 * Double(sizeIndex)
            for (weightIndex, weight) in Self.weights.enumerated() {
                guard let group = named["\(weight)-\(size)"] else { continue }
                let transform = Matrix(group.attributes["transform"]), box = group.children.reduce(into: Box()) { $1.measure(transform, into: &$0) }
                guard box.isValid, transform.a > 0 else { continue }
                var used = Set<String>()
                let body = group.children.map { $0.render(styles, &used) }.joined()
                if used.contains(where: { $0.hasPrefix("multicolor") }) { layers |= 1 }
                if used.contains(where: { $0.hasPrefix("hierarchical") }) { layers |= 2 }
                let classes = used.filter { !$0.hasPrefix("SFSymbolsPreview") }.sorted().compactMap { name in styles[name].map { ".\(name){\($0)}" } }
                let space = spacing(weightIndex, sizeIndex)
                let width = (box.maxX - box.minX) * unit, height = (box.maxY - box.minY) * unit
                let matrix = "matrix(\(Self.text(transform.a * unit)) \(Self.text(transform.b * unit)) \(Self.text(transform.c * unit)) \(Self.text(transform.d * unit)) \(Self.text((transform.x - box.minX) * unit)) \(Self.text((transform.y - box.minY) * unit)))"
                let svg = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<svg version=\"1.1\" viewBox=\"0 0 \(Self.text(width)) \(Self.text(height))\">"
                    + (classes.isEmpty ? "" : "<defs><style>\(classes.joined())</style></defs>") + "<g id=\"s\" transform=\"\(matrix)\">\(body)</g></svg>\n"
                glyphs.append(Glyph(weight: weightIndex + 1, size: sizeIndex + 1, svg: svg, width: width, height: height,
                                    baseline: (box.maxY - baseline) * unit, left: space.left * unit, right: space.right * unit))
            }
        }
        guard glyphs.contains(where: { $0.weight == 4 }) else { throw OnDeviceError("\(name) non ha la variante Regular del simbolo.") }
        self.version = version
        self.glyphs = glyphs
        self.layers = layers
    }

    static func text(_ value: Double) -> String {
        var text = String(format: "%.5f", locale: Locale(identifier: "en_US_POSIX"), value)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text == "-0" ? "0" : text
    }

    private static func styles(_ root: Element) -> [String: String] {
        var css = ""
        root.walk { if $0.name == "style" { css += $0.text } }
        var result: [String: String] = [:]
        for rule in css.split(separator: "}") {
            let parts = rule.split(separator: "{", maxSplits: 1)
            guard parts.count == 2, let dot = parts[0].firstIndex(of: ".") else { continue }
            let body = parts[1].split(separator: ";").map { $0.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: ":") }.filter { !$0.isEmpty }
            result[parts[0][parts[0].index(after: dot)...].trimmingCharacters(in: .whitespacesAndNewlines)] = body.map { $0 + ";" }.joined()
        }
        return result
    }

    // MARK: Documento

    struct Box {
        var minX = Double.infinity, minY = Double.infinity, maxX = -Double.infinity, maxY = -Double.infinity
        var isValid: Bool { minX < maxX && minY <= maxY && minX.isFinite && maxX.isFinite && minY.isFinite && maxY.isFinite }
        mutating func add(_ x: Double, _ y: Double) { minX = min(minX, x); minY = min(minY, y); maxX = max(maxX, x); maxY = max(maxY, y) }
    }

    struct Matrix {
        var a = 1.0, b = 0.0, c = 0.0, d = 1.0, x = 0.0, y = 0.0

        init() {}

        init(_ text: String?) {
            for part in (text ?? "").split(separator: ")") {
                let pieces = part.split(separator: "(", maxSplits: 1)
                guard pieces.count == 2 else { continue }
                let numbers = pieces[1].split { $0 == " " || $0 == "," || $0.isNewline }.compactMap { Double($0) }
                var next = Matrix()
                switch pieces[0].trimmingCharacters(in: CharacterSet(charactersIn: ", \n\t")) {
                case "matrix" where numbers.count == 6: (next.a, next.b, next.c, next.d, next.x, next.y) = (numbers[0], numbers[1], numbers[2], numbers[3], numbers[4], numbers[5])
                case "translate" where !numbers.isEmpty: (next.x, next.y) = (numbers[0], numbers.count > 1 ? numbers[1] : 0)
                case "scale" where !numbers.isEmpty: (next.a, next.d) = (numbers[0], numbers.count > 1 ? numbers[1] : numbers[0])
                default: continue
                }
                self = joined(next)
            }
        }

        func joined(_ next: Matrix) -> Matrix {
            var out = Matrix()
            out.a = a * next.a + c * next.b; out.b = b * next.a + d * next.b
            out.c = a * next.c + c * next.d; out.d = b * next.c + d * next.d
            out.x = a * next.x + c * next.y + x; out.y = b * next.x + d * next.y + y
            return out
        }

        func apply(_ px: Double, _ py: Double) -> (Double, Double) { (a * px + c * py + x, b * px + d * py + y) }
    }

    final class Element {
        let name: String, attributes: [String: String]
        var children: [Element] = [], text = ""
        init(name: String, attributes: [String: String]) { self.name = name; self.attributes = attributes }

        func walk(_ body: (Element) -> Void) { body(self); children.forEach { $0.walk(body) } }

        private func number(_ key: String) -> Double { attributes[key].flatMap { Double($0.trimmingCharacters(in: CharacterSet(charactersIn: "px "))) } ?? 0 }

        func measure(_ parent: Matrix, into box: inout Box) {
            let matrix = attributes["transform"].map { parent.joined(Matrix($0)) } ?? parent
            func add(_ x: Double, _ y: Double) { let point = matrix.apply(x, y); box.add(point.0, point.1) }
            switch name {
            case "path": SVGPath.points(attributes["d"] ?? "", add)
            case "rect": for (x, y) in [(0.0, 0.0), (1, 0), (0, 1), (1, 1)] { add(number("x") + x * number("width"), number("y") + y * number("height")) }
            case "circle", "ellipse":
                let rx = name == "circle" ? number("r") : number("rx"), ry = name == "circle" ? rx : number("ry")
                for (x, y) in [(-1.0, -1.0), (1, 1)] { add(number("cx") + x * rx, number("cy") + y * ry) }
            case "line": add(number("x1"), number("y1")); add(number("x2"), number("y2"))
            case "polygon", "polyline":
                let numbers = SVGPath.numbers(attributes["points"] ?? "")
                for index in stride(from: 0, to: numbers.count - 1, by: 2) { add(numbers[index], numbers[index + 1]) }
            default: break
            }
            for child in children { child.measure(matrix, into: &box) }
        }

        /// L'elemento riscritto con le sole classi che servono e il colore della gerarchia, come fa Xcode.
        func render(_ styles: [String: String], _ used: inout Set<String>) -> String {
            guard ["g", "path", "rect", "circle", "ellipse", "line", "polygon", "polyline"].contains(name) else { return "" }
            var fill: String?
            let values = attributes.sorted { $0.key < $1.key }.compactMap { key, value -> String? in
                guard key != "id" else { return nil }
                var value = value
                if key == "class" {
                    let names = value.split(separator: " ").map(String.init).filter { !$0.hasPrefix("SFSymbolsPreview") }
                    used.formUnion(names)
                    if let style = names.first(where: { $0.hasPrefix("hierarchical") }).flatMap({ styles[$0] }), let range = style.range(of: "fill:") { fill = String(style[range.upperBound...].prefix { $0 != ";" }) }
                    value = names.joined(separator: " ")
                    if value.isEmpty { return nil }
                }
                return " \(key)=\"\(Self.escaped(value))\""
            }.joined()
            let paint = fill.flatMap { attributes["fill"] == nil ? " fill=\"\(Self.escaped($0))\"" : nil } ?? "", inner = children.map { $0.render(styles, &used) }.joined()
            return inner.isEmpty ? "<\(name)\(values)\(paint)/>" : "<\(name)\(values)\(paint)>\(inner)</\(name)>"
        }

        private static func escaped(_ text: String) -> String {
            text.split(whereSeparator: \.isWhitespace).joined(separator: " ").replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: "\"", with: "&quot;")
        }
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var root: Element?
        private var stack: [Element] = []

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
            let element = Element(name: name, attributes: attributes)
            stack.last?.children.append(element)
            if root == nil { root = element }
            stack.append(element)
            if stack.count > 200 { parser.abortParsing() }
        }
        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) { _ = stack.popLast() }
        func parser(_ parser: XMLParser, foundCharacters text: String) { stack.last?.text += text }
        func parser(_ parser: XMLParser, foundCDATA data: Data) { stack.last?.text += String(decoding: data, as: UTF8.self) }
    }
}

/// I punti di un tracciato SVG, compresi quelli di controllo: come `CGPath.boundingBox`.
enum SVGPath {
    static func numbers(_ text: String) -> [Double] {
        var scanner = Scanner(text), result: [Double] = []
        while let value = scanner.number() { result.append(value) }
        return result
    }

    private struct Scanner {
        private let bytes: [UInt8]
        private var index = 0
        init(_ text: String) { bytes = Array(text.utf8) }

        private mutating func skip() { while index < bytes.count, bytes[index] <= 32 || bytes[index] == UInt8(ascii: ",") { index += 1 } }

        mutating func command() -> UInt8? {
            skip()
            guard index < bytes.count, bytes[index] | 0x20 >= UInt8(ascii: "a"), bytes[index] | 0x20 <= UInt8(ascii: "z") else { return nil }
            index += 1
            return bytes[index - 1]
        }

        /// I due indicatori di un arco possono essere attaccati al numero dopo.
        mutating func flag() -> Double? {
            skip()
            guard index < bytes.count, bytes[index] == 48 || bytes[index] == 49 else { return nil }
            index += 1
            return Double(bytes[index - 1] - 48)
        }

        mutating func number() -> Double? {
            skip()
            let start = index
            var hasDot = false, hasDigit = false
            if index < bytes.count, bytes[index] == 43 || bytes[index] == 45 { index += 1 }
            while index < bytes.count {
                let byte = bytes[index]
                if byte >= 48, byte <= 57 { hasDigit = true } else if byte == 46, !hasDot { hasDot = true } else { break }
                index += 1
            }
            guard hasDigit else { index = start; return nil }
            if index < bytes.count, bytes[index] | 0x20 == UInt8(ascii: "e") {
                var end = index + 1
                if end < bytes.count, bytes[end] == 43 || bytes[end] == 45 { end += 1 }
                let digits = end
                while end < bytes.count, bytes[end] >= 48, bytes[end] <= 57 { end += 1 }
                if end > digits { index = end }
            }
            return Double(String(decoding: bytes[start..<index], as: UTF8.self))
        }
    }

    static func points(_ text: String, _ add: (Double, Double) -> Void) {
        var scanner = Scanner(text), x = 0.0, y = 0.0, startX = 0.0, startY = 0.0, controlX = 0.0, controlY = 0.0, last = UInt8(0), command = UInt8(0)
        func moved(_ values: [Double], _ relative: Bool) -> [Double] { values.enumerated().map { relative ? $1 + ($0 % 2 == 0 ? x : y) : $1 } }
        while true {
            if let next = scanner.command() { command = next } else if command == 0 || command | 0x20 == UInt8(ascii: "z") { return }
            let kind = Character(UnicodeScalar(command | 0x20)), relative = command & 0x20 != 0
            if kind == "z" { (x, y) = (startX, startY); last = command; continue }
            guard let count = ["m": 2, "l": 2, "h": 1, "v": 1, "c": 6, "s": 4, "q": 4, "t": 2, "a": 7][kind] else { return }
            var values: [Double] = []
            for index in 0..<count {
                guard let value = kind == "a" && (index == 3 || index == 4) ? scanner.flag() : scanner.number() else { return }
                values.append(value)
            }
            let previous = Character(UnicodeScalar(last | 0x20))
            switch kind {
            case "h": x = relative ? x + values[0] : values[0]; add(x, y)
            case "v": y = relative ? y + values[0] : values[0]; add(x, y)
            case "a":
                let end = moved([values[5], values[6]], relative)
                arc((x, y), (end[0], end[1]), rx: values[0], ry: values[1], angle: values[2], isLarge: values[3] != 0, isSweep: values[4] != 0, add)
                (x, y) = (end[0], end[1])
                add(x, y)
            default:
                let points = moved(values, relative)
                if kind == "s" || kind == "t" {
                    // Il primo punto di controllo è il simmetrico di quello precedente.
                    let smooth = kind == "s" ? "cs" : "qt"
                    (controlX, controlY) = smooth.contains(previous) ? (2 * x - controlX, 2 * y - controlY) : (x, y)
                    add(controlX, controlY)
                }
                for index in stride(from: 0, to: points.count, by: 2) { add(points[index], points[index + 1]) }
                if points.count >= 4 { (controlX, controlY) = (points[points.count - 4], points[points.count - 3]) }
                (x, y) = (points[points.count - 2], points[points.count - 1])
                if kind == "m" { (startX, startY) = (x, y) }
            }
            last = command
            // Dopo un "sposta" le altre coppie sono linee.
            if kind == "m" { command = relative ? UInt8(ascii: "l") : UInt8(ascii: "L") }
        }
    }

    private static func arc(_ from: (x: Double, y: Double), _ to: (x: Double, y: Double), rx: Double, ry: Double, angle: Double, isLarge: Bool, isSweep: Bool, _ add: (Double, Double) -> Void) {
        var rx = abs(rx), ry = abs(ry)
        guard rx > 0, ry > 0, from != to else { return }
        let phi = angle * .pi / 180, dx = (from.x - to.x) / 2, dy = (from.y - to.y) / 2
        let px = cos(phi) * dx + sin(phi) * dy, py = -sin(phi) * dx + cos(phi) * dy
        let excess = px * px / (rx * rx) + py * py / (ry * ry)
        if excess > 1 { rx *= excess.squareRoot(); ry *= excess.squareRoot() }
        let below = rx * rx * py * py + ry * ry * px * px, factor = below == 0 ? 0 : max(0, (rx * rx * ry * ry - below) / below).squareRoot() * (isLarge == isSweep ? -1 : 1)
        let cx = factor * rx * py / ry, cy = -factor * ry * px / rx
        let centerX = cos(phi) * cx - sin(phi) * cy + (from.x + to.x) / 2, centerY = sin(phi) * cx + cos(phi) * cy + (from.y + to.y) / 2
        let start = atan2((py - cy) / ry, (px - cx) / rx), end = atan2((-py - cy) / ry, (-px - cx) / rx)
        var sweep = end - start
        if isSweep, sweep < 0 { sweep += 2 * .pi } else if !isSweep, sweep > 0 { sweep -= 2 * .pi }
        for step in 0...64 {
            let theta = start + sweep * Double(step) / 64
            add(centerX + rx * cos(theta) * cos(phi) - ry * sin(theta) * sin(phi), centerY + rx * cos(theta) * sin(phi) + ry * sin(theta) * cos(phi))
        }
    }
}

extension AssetCompiler {
    static func entries(_ symbol: AssetCatalog.Symbol) throws -> [Entry] {
        let directions = Set(symbol.variants.map(\.traits.isRightToLeft)), isMirrored = directions.count == 1 && directions.first! != nil
        return try symbol.variants.flatMap { variant -> [Entry] in
            let name = variant.file.lastPathComponent, template = try SymbolTemplate(Data(contentsOf: variant.file), name: name)
            func key(_ weight: Int, _ size: Int) -> CarArchive.Key {
                var key = Self.key(variant.traits, scale: 1)
                key[.glyphWeight] = UInt16(weight)
                key[.glyphSize] = UInt16(size)
                key[.deploymentTarget] = 5
                return key
            }
            return template.glyphs.map { glyph in
                let space = [1.162109375, 1.482851505279541, 1.9139941930770874][template.version < 3 ? 0 : glyph.size - 1]
                let metrics = CarRendition.words([template.version >= 3 ? 7 : 3, Int(SymbolTemplate.pointSize)])
                    + CarRendition.floats([glyph.baseline, template.capHeight, template.version, glyph.left, space, glyph.right, space]) + CarRendition.words([0])
                let rendition = CarRendition(name: name, layout: CarRendition.Layout.symbol, flags: isMirrored ? [.vector, .mirrored] : .vector, scale: 1, format: "SVG ",
                                             metadata: [CarRendition.composition(opacity: 1), CarRendition.orientation(), (1018, metrics), (1019, CarRendition.words([1, 0, template.layers]))],
                                             body: CarRendition.raw(Data(glyph.svg.utf8), compressible: true))
                return Entry(name: symbol.name, part: CarArchive.Part.symbol, key: key(glyph.weight, glyph.size), locale: variant.traits.locale, rendition: rendition)
            }
        }
    }
}
