import Foundation

/// I testi formattati: `<attributedString>` con dentro un pezzo per ogni stile.
extension NibBuilder {
    /// Un testo formattato e ciò che le viste copiano dal suo inizio.
    struct FormattedText {
        let text: String
        let value: NibValue
        let font: NibValue?
        let color: NibValue?
        let alignment: Int?
    }

    enum FormattedOwner { case label, field, other }

    /// Le misure dei caratteri di sistema quando non sono scritte.
    private static let systemSizes: [String: Double] = ["system": 13, "systemBold": 13, "smallSystem": 11, "smallSystemBold": 11, "miniSystem": 9, "cellTitle": 12, "toolTip": 11]
    private static let systemStyles: [String: String?] = ["system": nil, "smallSystem": nil, "miniSystem": nil, "cellTitle": nil, "toolTip": nil, "menu": nil, "label": nil, "controlContent": nil, "message": nil,
                                                          "systemBold": "bold", "smallSystemBold": "bold", "systemSemibold": "semibold", "systemUltraLight": "ultraLight", "systemThin": "thin", "systemLight": "light", "systemMedium": "medium", "systemHeavy": "heavy", "systemBlack": "black"]

    /// Interface Builder qui scrive i caratteri come sul Mac.
    private func macFont(_ element: Element) throws -> NibValue {
        element.ignore("key")
        guard let kind = element["metaFont"] else {
            guard let name = element["name"], let size = element.number("size") else { throw InterfaceUnsupported(detail: "un carattere senza nome in un testo formattato") }
            guard name.hasPrefix(".") else { return named(name, size) }
            guard name.hasPrefix(".SF") || name.hasPrefix(".AppleSystemUIFont") else { throw InterfaceUnsupported(detail: "il carattere \(name)") }
            let style = name.split(separator: "-").dropFirst().joined().lowercased(), end = name.hasPrefix(".AppleSystemUIFont") ? name.dropFirst(18).lowercased() : style
            if end.contains("italic") {
                guard ["italic", "regularitalic"].contains(end) else { throw InterfaceUnsupported(detail: "il carattere \(name)") }
                return try system(type: "italicSystem", size: size)
            }
            let known: [String: String?] = ["": nil, "regular": nil, "bold": "bold", "semibold": "semibold", "demi": "semibold", "medium": "medium", "light": "light", "thin": "thin", "ultralight": "ultraLight", "heavy": "heavy", "black": "black"]
            guard let weight = known[end] else { throw InterfaceUnsupported(detail: "il carattere \(name)") }
            return try system(weight: weight, size: size)
        }
        guard let size = element.number("size") ?? Self.systemSizes[kind] else { throw InterfaceUnsupported(detail: "il carattere \(kind) senza misura") }
        if kind == "user" { return named("Helvetica", size) }
        guard let weight = Self.systemStyles[kind] else { throw InterfaceUnsupported(detail: "il carattere \(kind)") }
        return try system(weight: weight, size: size)
    }

    private func paragraph(_ element: Element, in owner: FormattedOwner) throws -> (value: NibValue, alignment: Int) {
        let alignment = try Self.lookup(element, "alignment", ["left": 0, "center": 2, "right": 1, "justified": 3, "natural": 4]) ?? 4, made = NibObject("NSMutableParagraphStyle")
        // Le etichette usano sempre il loro modo di andare a capo.
        let lineBreak = try Self.lookup(element, "lineBreakMode", ["wordWrapping": 0, "charWrapping": 1, "clipping": 2, "truncatingHead": 3, "truncatingTail": 4, "truncatingMiddle": 5]) ?? 0
        if alignment != 0 { made["NSAlignment"] = .integer(alignment) }
        if owner == .label { made["NSLineBreakMode"] = .integer(4) } else if lineBreak != 0 { made["NSLineBreakMode"] = .integer(lineBreak) }
        for (key, name) in [("lineSpacing", "NSLineSpacing"), ("paragraphSpacing", "NSParagraphSpacing"), ("headIndent", "NSHeadIndent"), ("firstLineHeadIndent", "NSFirstLineHeadIndent"), ("tailIndent", "NSTailIndent"), ("minimumLineHeight", "NSMinLineHeight"), ("maximumLineHeight", "NSMaxLineHeight"),
                            ("lineHeightMultiple", "NSLineHeightMultiple"), ("paragraphSpacingBefore", "NSParagraphSpacingBefore"), ("hyphenationFactor", "NSHyphenationFactor")] {
            if let number = element.number(key), number != 0 { made[name] = .double(number) }
        }
        made["NSTabStops"] = .null
        if let direction = element["baseWritingDirection"], direction != "natural" { made["NSWritingDirection"] = .float(1) }
        if owner == .label { made["NSLineBreakStrategy"] = .integer(65535) }
        // Interface Builder non li mette nel file finito.
        element.ignore("key", "tighteningFactorForTruncation", "allowsDefaultTighteningForTruncation", "defaultTabInterval", "headerLevel", "usesDefaultHyphenation")
        element.children.forEach { $0.ignoreAll() }
        return (.object(made), [0: 0, 1: 2, 2: 1, 3: 3, 4: 4][alignment] ?? 4)
    }

    private func fragment(_ element: Element, in owner: FormattedOwner) throws -> (text: String, attributes: [String: NibValue], alignment: Int?) {
        var text = element["content"] ?? "", attributes: [String: NibValue] = [:], alignment: Int?
        if let content = element.child("content") {
            guard content.name == "string" || content.name == "mutableString", content["base64-UTF8"] == nil else { throw InterfaceUnsupported(detail: "un testo formattato con del testo codificato") }
            text = content.string
        }
        for item in element.first("attributes")?.children ?? [] {
            let key = item.key ?? ""
            item.isUsed = true
            switch (key, item.name) {
            case ("NSFont", _): attributes[key] = try macFont(item)
            case ("NSColor", _), ("NSBackgroundColor", _), ("NSStrokeColor", _): if case .object(let color) = try color(item) { attributes[key] = .object(color) }
            case ("NSParagraphStyle", _): let made = try paragraph(item, in: owner); attributes[key] = made.value; alignment = made.alignment
            case ("NSUnderline", "integer"), ("NSStrikethrough", "integer"), ("NSLigature", "integer"): attributes[key] = number(item.integer("value") ?? 0)
            case ("NSKern", _), ("NSBaselineOffset", _), ("NSStrokeWidth", _), ("NSObliqueness", _), ("NSExpansion", _): attributes[key] = double(item.number("value") ?? 0)
            // Interface Builder li mostra ma non li mette nel file finito.
            case ("NSLink", _), ("NSShadow", _), ("NSSuperScript", _), ("NSLanguage", _), ("NSOriginalFont", _): item.ignoreAll()
            default: throw InterfaceUnsupported(detail: "\(key) in un testo formattato")
            }
        }
        return (text, attributes, alignment)
    }

    func formatted(_ element: Element, in owner: FormattedOwner) throws -> FormattedText {
        guard element.name == "attributedString" else { throw InterfaceUnsupported(detail: "un testo formattato \(element.name)") }
        element.ignore("key")
        /// Due pezzi vicini con lo stesso stile sono uno solo.
        func identity(_ attributes: [String: NibValue]) -> [String] {
            attributes.sorted { $0.key < $1.key }.map { "\($0.key)=\(describe($0.value))" }
        }
        func describe(_ value: NibValue) -> String {
            guard case .object(let object) = value else { return "\(value)" }
            return "\(object.type){\(object.values.map { "\($0.key):\(describe($0.value))" }.joined(separator: ","))}"
        }
        var runs: [(length: Int, style: Int)] = [], styles: [(name: [String], attributes: [String: NibValue])] = [], text = "", first: [String: NibValue]?, alignment: Int?
        for item in element.all("fragment") {
            let part = try fragment(item, in: owner), name = identity(part.attributes), length = part.text.utf16.count
            guard length > 0 else { continue }
            if first == nil { first = part.attributes; alignment = part.alignment }
            text += part.text
            let style = styles.firstIndex { $0.name == name } ?? styles.count
            if style == styles.count { styles.append((name, part.attributes)) }
            if runs.last?.style == style { runs[runs.count - 1].length += length } else { runs.append((length, style)) }
        }
        // Con più stili le etichette e i campi aggiungono a tutti la loro ombra.
        if styles.count > 1, owner != .other {
            let shadow = NibValue.object(NibObject("NSShadow", [("NSShadowVert", .double(1)), ("NSShadowColor", .null)]))
            for index in styles.indices { styles[index].attributes["NSShadow"] = shadow }
        }
        let made = NibObject(owner == .label ? "NSMutableAttributedString" : "NSAttributedString")
        made["NSString"] = owner == .label ? .object(NibObject("NSMutableString", [("NS.bytes", .data(Data(text.utf8)))])) : string(text)
        let dictionaries = styles.map { style in NibValue.dictionary(style.attributes.sorted { $0.key < $1.key }.map { (string($0.key), $0.value) }) }
        if runs.count == 1 { made["NSAttributes"] = dictionaries[0] }
        if runs.count > 1 {
            made["NSAttributes"] = .array(dictionaries.compactMap { if case .object(let object) = $0 { object } else { nil } }, mutable: true)
            var data = Data()
            func put(_ number: Int) {
                var rest = number
                while rest > 127 { data.append(UInt8(rest & 127 | 128)); rest >>= 7 }
                data.append(UInt8(rest))
            }
            for run in runs { put(run.length); put(run.style) }
            made["NSAttributeInfo"] = .object(NibObject("NSMutableData", [("NS.bytes", .data(data))]))
        }
        return FormattedText(text: text, value: .object(made), font: first?["NSFont"], color: first?["NSColor"], alignment: alignment)
    }
}
