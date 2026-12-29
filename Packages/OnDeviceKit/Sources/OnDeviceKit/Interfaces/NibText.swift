import Foundation

/// Etichette, campi di testo e caratteri.
extension NibBuilder {
    private static let alignments = ["left": 0, "center": 1, "right": 2, "justified": 3, "natural": 4]
    static let lineBreaks = ["wordWrap": 0, "wordWrapping": 0, "characterWrap": 1, "charWrapping": 1, "clip": 2, "clipping": 2, "headTruncation": 3, "tailTruncation": 4, "middleTruncation": 5]

    func font(_ element: Element?, size normal: Double = 17) throws -> NibValue {
        element?.ignore("key")
        let size = element?.number("pointSize") ?? normal
        if let style = element?["style"] {
            return cached("style \(style)") { made in
                made["UIFontName"] = string(".SFUI-Regular")
                made["UIIBTextStyle"] = string(style)
                finish(made, name: ".SFUI-Regular", size: 0, saved: Self.styleSizes[style] ?? 17, traits: 0)
            }
        }
        if let name = element?["name"] {
            _ = element?["family"]
            return cached("name \(name) \(size)") { made in
                made["UIFontName"] = string(name)
                finish(made, name: name, size: size, saved: size, traits: 0, isSystem: false)
            }
        }
        let type = element?["type"] ?? "system", weight = element?["weight"]
        return try system(type: type, weight: weight, size: size)
    }

    private static let styleSizes = ["UICTFontTextStyleBody": 14.0]

    private func cached(_ key: String, _ fill: (NibObject) throws -> Void) rethrows -> NibValue {
        if let known = fonts[key] { return .object(known) }
        let made = NibObject("UIFont")
        try fill(made)
        fonts[key] = made
        return .object(made)
    }

    private func finish(_ made: NibObject, name: String, size: Double, saved: Double, traits: Int, isSystem: Bool = true) {
        made["UIFontPointSize"] = .double(size)
        made["UIFontTextStyleForScaling"] = .null
        made["UIFontPointSizeForScaling"] = .double(0)
        made["UIFontMaximumPointSizeAfterScaling"] = .double(0)
        made["UIFontTraits"] = .integer(traits)
        made["UISystemFont"] = .bool(isSystem)
        made["NSName"] = string(name)
        made["NSSize"] = .double(saved)
    }

    private func system(type: String, weight: String?, size: Double) throws -> NibValue {
        guard type == "system", weight == nil else { throw InterfaceUnsupported(detail: "il carattere \(type) \(weight ?? "")") }
        let name = ".SFUI-Regular", usage = "CTFontRegularUsage"
        return cached("\(type) \(weight ?? "") \(size)") { made in
            made["UIFontName"] = string(name)
            made["UIFontDescriptor"] = .object(NibObject("UIFontDescriptor", [("UIFontDescriptorAttributes", .dictionary([(string("NSCTFontUIUsageAttribute"), string(usage)), (string("NSFontSizeAttribute"), double(size))])), ("UIFontDescriptorOptions", .integer(2147517444))]))
            finish(made, name: name, size: size, saved: size, traits: 0)
        }
    }

    private func text(_ element: Element) -> String? { element["text"] ?? element.children.first { $0.name == "string" && $0.attributes["key"] == "text" }.map { $0.ignore("key"); return $0.string } }

    func label(_ element: Element, _ object: NibObject) throws {
        if element.child("attributedText") != nil { throw InterfaceUnsupported(detail: "un testo formattato") }
        if let text = text(element) { object["UIText"] = localized(text, element, "text") } else { object["UIText"] = string("") }
        object["UIFont"] = try font(element.child("fontDescription"))
        var isPlain = true
        if let item = element.child("textColor"), case .object(let made) = try color(item) { object["UITextColor"] = .object(made); isPlain = false } else { object["UITextColor"] = systemColor("labelColor", [0, 1]) }
        if let item = element.child("highlightedColor"), case .object(let made) = try color(item) { object["UIHighlightedColor"] = .object(made) }
        if let item = element.child("shadowColor"), case .object(let made) = try color(item) { object["UIShadowColor"] = .object(made) }
        let shadow = element.child("shadowOffset")
        object["UIShadowOffset"] = .doubles([shadow?.number("width") ?? 0, shadow?.number("height") ?? -1])
        if element.bool("enabled") == false { object["UIEnabled"] = .bool(false) }
        if element.bool("highlighted") ?? false { object["UIHighlighted"] = .bool(true) }
        if let mode = try Self.lookup(element, "lineBreakMode", Self.lineBreaks), mode != 4 { object["UILineBreakMode"] = .integer(mode) }
        if let lines = element.integer("numberOfLines"), lines != 1 { object["UINumberOfLines"] = .integer(lines) }
        let baseline = try Self.lookup(element, "baselineAdjustment", ["alignBaselines": 0, "alignCenters": 1, "none": 2]) ?? 1
        if baseline != 0 { object["UIBaselineAdjustment"] = .integer(baseline) }
        if element.bool("adjustsFontSizeToFit") ?? true { object["UIAdjustsFontSizeToFit"] = .bool(true) }
        object["UITextAlignment"] = .integer(try Self.lookup(element, "textAlignment", Self.alignments) ?? 0)
        object["UIDisableUpdateTextColorOnTraitCollectionChange"] = .bool(!isPlain)
    }

    func textField(_ element: Element, _ object: NibObject) throws {
        try controlState(element, object)
        guard element.child("attributedText") == nil, element.child("attributedPlaceholder") == nil else { throw InterfaceUnsupported(detail: "un testo formattato") }
        object["UIFont"] = try font(element.child("fontDescription"), size: 12)
        if let text = element["placeholder"], !text.isEmpty { object["UIPlaceholder"] = localized(text, element, "placeholder") }
        object["UITextAlignment"] = .integer(try Self.lookup(element, "textAlignment", Self.alignments) ?? 0)
        if let text = text(element), !text.isEmpty { object["UIText"] = localized(text, element, "text") }
        object["UITextColor"] = systemColor("labelColor", [0, 1])
        if let item = element.child("textColor"), case .object(let made) = try color(item) { object["UITextColor"] = .object(made) }
        if let style = try Self.lookup(element, "borderStyle", ["none": 0, "line": 1, "bezel": 2, "roundedRect": 3]), style != 0 {
            object["UIBorderStyle"] = .integer(style)
            if style == 3 { object["UIRoundedRectBackgroundCornerRadius"] = .double(0) }
        }
        if element.bool("clearsOnBeginEditing") ?? false { object["UIClearsOnBeginEditing"] = .bool(true) }
        if element.bool("adjustsFontSizeToFit") ?? true { object["UIAdjustsFontSizeToFit"] = .bool(true) }
        if let size = element.number("minimumFontSize"), size != 0 { object["UIMinimumFontSize"] = .float(Float(size)) }
        if let mode = try Self.lookup(element, "clearButtonMode", ["never": 0, "whileEditing": 1, "unlessEditing": 2, "always": 3]), mode != 0 { object["UIClearButtonMode"] = .integer(mode) }
        object["UIClearButtonOffset"] = .doubles([3, 1])
        if let image = try image(element, "background") { object["UIBackground"] = image }
        if let image = try image(element, "disabledBackground") { object["UIDisabledBackground"] = image }
        try traits(element, object)
        object["UIDisableTextColorUpdateOnTraitCollectionChange"] = .bool(true)
    }

    func textView(_ element: Element, _ object: NibObject) throws {
        guard element.child("attributedText") == nil else { throw InterfaceUnsupported(detail: "un testo formattato") }
        guard let description = element.child("fontDescription") else { throw InterfaceUnsupported(detail: "una textView senza carattere") }
        let font = try font(description), alignment = try Self.lookup(element, "textAlignment", Self.alignments) ?? 0, content = localized(text(element) ?? "", element, "text")
        var attributes: [(NibValue, NibValue)] = []
        if let item = element.child("textColor"), case .object(let made) = try color(item) { object["UITextColor"] = .object(made); attributes.append((string("NSColor"), .object(made))) }
        attributes.append((string("NSFont"), font))
        attributes.append((string("NSParagraphStyle"), .object(NibObject("NSMutableParagraphStyle", [("NSAlignment", .integer(alignment == 1 ? 2 : alignment == 2 ? 1 : alignment)), ("NSTabStops", .null)]))))
        object["UIText"] = content
        object["UIAttributedText"] = .object(NibObject("NSAttributedString", [("NSString", content), ("NSAttributes", .dictionary(attributes))]))
        object["UIFont"] = font
        object["UITextAlignment"] = .integer(alignment)
        if element.bool("editable") == false { object["UIEditable"] = .bool(false) }
        if element.bool("selectable") == false { object["UISelectable"] = .bool(false) }
        if element.bool("allowsEditingTextAttributes") ?? false { object["UIAllowsEditingTextAttributes"] = .bool(true) }
        if let item = element.child("dataDetectorType") ?? element.child("dataDetectorTypes") {
            let bits = try bits_(item, ["phoneNumber": 1, "link": 2, "address": 4, "calendarEvent": 8, "shipmentTrackingNumber": 16, "flightNumber": 32, "lookupSuggestion": 64])
            if bits != 0 { object["UIDataDetectorTypes"] = .integer(bits) }
        }
        try traits(element, object)
        // Qui il valore di partenza è "frasi": si scrive quando è un altro.
        if case .integer(2)? = object["UIAutocapitalizationType"] { object["UIAutocapitalizationType"] = nil } else if object["UIAutocapitalizationType"] == nil { object["UIAutocapitalizationType"] = .integer(0) }
        object["UITextHighlightAttributes"] = .dictionary([(string("NSColor"), systemColor("systemBlueColor", [0, 0.5333333333, 1, 1])), (string("NSTextHighlightOutlineColor"), systemColor("secondarySystemFillColor", [0.4705882353, 0.4705882353, 0.5019607843, 0.16]))])
        object["UITextAllowsNumberPadPopover"] = .bool(true)
    }

    func table(_ element: Element, _ object: NibObject) throws { throw InterfaceUnsupported(detail: "tableView") }
}
