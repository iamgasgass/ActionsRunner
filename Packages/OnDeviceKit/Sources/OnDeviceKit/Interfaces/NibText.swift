import Foundation

/// Etichette, campi di testo e caratteri.
extension NibBuilder {
    private static let alignments = ["left": 0, "center": 1, "right": 2, "justified": 3, "natural": 4]
    static let lineBreaks = ["wordWrap": 0, "wordWrapping": 0, "characterWrap": 1, "charWrapping": 1, "clip": 2, "clipping": 2, "headTruncation": 3, "tailTruncation": 4, "middleTruncation": 5]

    func font(_ element: Element?, size normal: Double = 17) throws -> NibValue {
        element?.ignore("key")
        let size = element?.number("pointSize") ?? normal
        if let style = element?["style"] {
            let isBold = style == "UICTFontTextStyleHeadline", name = isBold ? ".SFUI-Semibold" : ".SFUI-Regular"
            return cached("style \(style)") { made in
                made["UIFontName"] = string(name)
                made["UIIBTextStyle"] = string(style)
                finish(made, name: name, size: 0, saved: Self.styleSizes[style] ?? 14, traits: isBold ? 2 : 0)
            }
        }
        if let name = element?["name"] {
            _ = element?["family"]
            return named(name, size)
        }
        return try system(type: element?["type"] ?? "system", weight: element?["weight"], size: size)
    }

    private static let styleSizes = ["Title0": 31.0, "Title1": 25, "Title2": 19, "Title3": 17, "Headline": 14, "Subhead": 12, "Body": 14, "Callout": 13, "Footnote": 12, "Caption1": 11, "Caption2": 11].reduce(into: [:]) { $0["UICTFontTextStyle" + $1.key] = $1.value }

    /// Le misure degli stili di testo quando chi usa il telefono non le ha cambiate.
    private static let realSizes = ["Title0": 34.0, "Title1": 28, "Title2": 22, "Title3": 20, "Headline": 17, "Subhead": 15, "Body": 17, "Callout": 16, "Footnote": 13, "Caption1": 12, "Caption2": 11].reduce(into: [:]) { $0["UICTFontTextStyle" + $1.key] = $1.value }

    func named(_ name: String, _ size: Double) -> NibValue {
        cached("name \(name) \(size)") { made in
            made["UIFontName"] = string(name)
            // I caratteri aggiunti dall'app si cercano solo per nome.
            guard !context.isCustomFont(name) else { return finish(made, name: name, size: size, saved: size, traits: 0, isSystem: false) }
            made["UIFontDescriptor"] = descriptor(.dictionary([(string("NSFontNameAttribute"), string(name)), (string("NSFontSizeAttribute"), double(size))]), options: 2147483648)
            let style = name.split(separator: "-").dropFirst().joined(), isBold = ["Bold", "Semibold", "Demi", "Heavy", "Black"].contains { style.contains($0) }
            finish(made, name: name, size: size, saved: size, traits: (isBold ? 2 : 0) + (style.contains("Italic") || style.contains("Oblique") ? 1 : 0), isSystem: false)
        }
    }

    private func descriptor(_ attributes: NibValue, options: Int = 2147517444) -> NibValue { .object(NibObject("UIFontDescriptor", [("UIFontDescriptorAttributes", attributes), ("UIFontDescriptorOptions", .integer(options))])) }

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

    private static let weights: [String: (name: String, usage: String, traits: Int)] = ["ultraLight": ("Ultralight", "UltraLight", 16), "thin": ("Thin", "Thin", 4), "light": ("Light", "Light", 8), "regular": ("Regular", "Regular", 0), "medium": ("Medium", "Medium", 0),
                                                                                       "semibold": ("Semibold", "Demi", 2), "heavy": ("Heavy", "Heavy", 2), "black": ("Black", "Black", 2)]

    func system(type: String = "system", weight: String? = nil, size: Double, options: Int = 2147517444) throws -> NibValue {
        let usage = "NSCTFontUIUsageAttribute", points = (string("NSFontSizeAttribute"), double(size))
        let name: String, attributes: NibValue, traits: Int
        switch (type, weight) {
        case ("boldSystem", _), ("system", "bold"):
            (name, traits) = (".SFUI-Bold", 2)
            attributes = .dictionary([(string(usage), string("CTFontEmphasizedUsage")), (string("NSCTFontUIUsageOverrideAttribute"), string("CTFontBoldUsage")), points], mutable: true)
        case ("italicSystem", _):
            (name, traits) = (".SFUI-RegularItalic", 1)
            attributes = .dictionary([(string("NSCTFontTraitsAttribute"), .dictionary([(string("NSCTFontSymbolicTrait"), number(1))])), (string(usage), string("CTFontObliqueUsage")), points])
        case ("system", let weight):
            guard let known = Self.weights[weight ?? "regular"] else { fallthrough }
            (name, traits) = (".SFUI-\(known.name)", known.traits)
            attributes = .dictionary([(string(usage), string("CTFont\(known.usage)Usage")), points])
        default: throw InterfaceUnsupported(detail: "il carattere \(type) \(weight ?? "")")
        }
        return cached("\(name) \(size) \(options)") { made in
            made["UIFontName"] = string(name)
            made["UIFontDescriptor"] = descriptor(attributes, options: options)
            finish(made, name: name, size: size, saved: size, traits: traits)
        }
    }

    private func text(_ element: Element) -> String? { element["text"] ?? element.children.first { $0.name == "string" && $0.attributes["key"] == "text" }.map { $0.ignore("key"); return $0.string } }

    func label(_ element: Element, _ object: NibObject) throws {
        let formatted = try formattedText(element, in: .label)
        if formatted != nil { element.ignore("text", "textAlignment"); element.child("fontDescription")?.ignoreAll(); element.child("textColor")?.ignoreAll() }
        if let formatted { object["UIText"] = string(formatted.text) } else if let text = text(element) { object["UIText"] = localized(text, element, "text") } else { object["UIText"] = .null }
        object["UIFont"] = try formatted.map { try $0.font ?? system(size: 17, options: 0) } ?? font(element.child("fontDescription"))
        var isPlain = formatted == nil && element.child("textColor") != nil
        if let formatted { object["UITextColor"] = formatted.color ?? systemColor("labelColor", [0, 1]) } else
        if let item = element.child("textColor"), case .object(let made) = try color(item) { object["UITextColor"] = .object(made); isPlain = false } else { object["UITextColor"] = systemColor("labelColor", [0, 1]) }
        if element.child("highlightedColor") == nil { object["UIHighlightedColor"] = systemColor("blackColor", [0, 1]) } else if let item = element.child("highlightedColor"), case .object(let made) = try color(item) { object["UIHighlightedColor"] = .object(made) }
        if let item = element.child("shadowColor"), case .object(let made) = try color(item) { object["UIShadowColor"] = .object(made) }
        let shadow = element.child("shadowOffset")
        object["UIShadowOffset"] = .doubles([shadow?.number("width") ?? 0, shadow?.number("height") ?? -1])
        if element.bool("enabled") == false { object["UIEnabled"] = .bool(false) }
        // Interface Builder salta questo attributo.
        element.ignore("highlighted")
        if let mode = try Self.lookup(element, "lineBreakMode", Self.lineBreaks), mode != 4 { object["UILineBreakMode"] = .integer(mode) }
        if let lines = element.integer("numberOfLines"), lines != 1 { object["UINumberOfLines"] = .integer(lines) }
        let baseline = try Self.lookup(element, "baselineAdjustment", ["alignBaselines": 0, "alignCenters": 1, "none": 2]) ?? 1
        if baseline != 0 { object["UIBaselineAdjustment"] = .integer(baseline) }
        if let width = element.number("preferredMaxLayoutWidth"), width != 0 { object["UIPreferredMaxLayoutWidth"] = .float(Float(width)) }
        if element.bool("adjustsFontSizeToFit") ?? true { object["UIAdjustsFontSizeToFit"] = .bool(true) }
        if element.bool("adjustsLetterSpacingToFitWidth") ?? false { object["UIAdjustsLetterSpacingToFitWidth"] = .bool(true) }
        if element.bool("adjustsFontForContentSizeCategory") ?? false { object["UIAdjustsFontForContentSizeCategory"] = .bool(true) }
        // La misura più piccola si può dare in punti o come parte di quella intera.
        let description = element.child("fontDescription"), full = description?["style"].flatMap { Self.realSizes[$0] } ?? description?.number("pointSize") ?? 17
        if let factor = element.number("minimumScaleFactor"), factor != 0 {
            object["UIMinimumFontSize"] = .float(Float(full * factor))
            object["UIMinimumScaleFactor"] = .float(Float(factor))
        } else if let size = element.number("minimumFontSize"), size != 0 {
            object["UIMinimumFontSize"] = .float(Float(size))
            object["UIMinimumScaleFactor"] = .float(Float(size / full))
        }
        object["UITextAlignment"] = .integer(try formatted.map { $0.alignment ?? 4 } ?? Self.lookup(element, "textAlignment", Self.alignments) ?? 0)
        if let formatted { object["UIAttributedText"] = formatted.value }
        object["UIDisableUpdateTextColorOnTraitCollectionChange"] = .bool(formatted == nil && !isPlain)
    }

    /// Un testo formattato non usato resta solo in Interface Builder.
    private func formattedText(_ element: Element, in owner: FormattedOwner) throws -> FormattedText? {
        // Scritto anche quando il testo è semplice.
        element.ignore("usesAttributedText")
        guard let item = element.child("attributedText") else { return nil }
        guard element.bool("usesAttributedText") ?? false else { item.ignoreAll(); return nil }
        return try formatted(item, in: owner)
    }

    func textField(_ element: Element, _ object: NibObject) throws {
        try controlState(element, object)
        // Interface Builder non mette nel file finito il suggerimento formattato.
        element.child("attributedPlaceholder")?.ignoreAll()
        element.ignore("attributedPlaceholder")
        let formatted = try formattedText(element, in: .field)
        if let formatted {
            element.ignore("text")
            element.child("fontDescription")?.ignoreAll()
            element.child("textColor")?.ignoreAll()
            object["UIFont"] = formatted.font
            object["UIAttributedText"] = formatted.value
        } else { object["UIFont"] = try font(element.child("fontDescription"), size: 12) }
        if let text = element["placeholder"], !text.isEmpty { object["UIPlaceholder"] = localized(text, element, "placeholder") }
        object["UITextAlignment"] = .integer(try Self.lookup(element, "textAlignment", Self.alignments) ?? 0)
        if let formatted { object["UIText"] = .object(NibObject("NSMutableString", [("NS.bytes", .data(Data(formatted.text.utf8)))])) } else if let text = text(element), !text.isEmpty { object["UIText"] = localized(text, element, "text") }
        object["UITextColor"] = formatted == nil ? systemColor("labelColor", [0, 1]) : formatted?.color
        if formatted == nil, let item = element.child("textColor"), case .object(let made) = try color(item) { object["UITextColor"] = .object(made) }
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
        object["UIDisableTextColorUpdateOnTraitCollectionChange"] = .bool(formatted == nil)
    }

    func textView(_ element: Element, _ object: NibObject) throws {
        if let formatted = try formattedText(element, in: .other) {
            element.ignore("text", "textAlignment")
            element.child("fontDescription")?.ignoreAll()
            element.child("textColor")?.ignoreAll()
            if !formatted.text.isEmpty { object["UIText"] = string(formatted.text); object["UIAttributedText"] = formatted.value }
            object["UIFont"] = formatted.font
            object["UITextColor"] = formatted.color ?? systemColor("labelColor", [0, 1])
            object["UITextAlignment"] = .integer(formatted.alignment ?? 4)
        } else {
            guard let description = element.child("fontDescription") else { throw InterfaceUnsupported(detail: "una textView senza carattere") }
            if element.bool("adjustsFontForContentSizeCategory") ?? false { object["UIAdjustsFontForContentSizeCategory"] = .bool(true) }
            let font = try font(description), alignment = try Self.lookup(element, "textAlignment", Self.alignments) ?? 0, content = localized(text(element) ?? "", element, "text")
            var attributes: [(NibValue, NibValue)] = []
            if let item = element.child("textColor"), case .object(let made) = try color(item) { object["UITextColor"] = .object(made); attributes.append((string("NSColor"), .object(made))) }
            attributes.append((string("NSFont"), font))
            let paragraph = NibObject("NSMutableParagraphStyle", alignment == 0 ? [] : [("NSAlignment", .integer(alignment == 1 ? 2 : alignment == 2 ? 1 : alignment))])
            paragraph["NSTabStops"] = .null
            attributes.append((string("NSParagraphStyle"), .object(paragraph)))
            object["UIText"] = content
            object["UIAttributedText"] = .object(NibObject("NSAttributedString", [("NSString", content), ("NSAttributes", .dictionary(attributes))]))
            object["UIFont"] = font
            object["UITextAlignment"] = .integer(alignment)
        }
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

    // MARK: Tabelle

    func table(_ element: Element, _ object: NibObject) throws {
        // Quella con gli angoli tondi è, per i sistemi vecchi, una tabella a gruppi.
        let style = try Self.lookup(element, "style", ["plain": 0, "grouped": 1, "insetGrouped": 2]) ?? 0
        if element.child("backgroundColor") == nil, style != 0 { object["UIBackgroundColor"] = systemColor("systemGroupedBackgroundColor", [0.9490196078, 0.9490196078, 0.968627451, 1]) }
        // In quella semplice lo sfondo ha un nome suo.
        if style == 0, element.child("backgroundColor")?.attributes["systemColor"] == "systemBackgroundColor" { object["UIBackgroundColor"] = systemColor("tableBackgroundColor", [1, 1]) }
        object["UITableViewStyle"] = .integer(style)
        object["UIStyle"] = .integer(min(style, 1))
        switch try Self.lookup(element, "separatorStyle", ["none": 0, "singleLine": 1, "default": 1, "singleLineEtched": 2]) ?? 1 {
        case 0: object["UISeparatorStyleIOS9AndLater"] = .integer(0)
        case let kind: object["UISeparatorStyle"] = .integer(kind); object["UISeparatorStyleIOS5AndLater"] = .integer(1)
        }
        object["UIPrefetchingEnabled"] = .bool(true)
        for (key, name, normal) in [("rowHeight", "UIRowHeight", 44.0), ("sectionHeaderHeight", "UISectionHeaderHeight", 28), ("sectionFooterHeight", "UISectionFooterHeight", 28), ("estimatedRowHeight", "UIEstimatedRowHeight", 0), ("estimatedSectionHeaderHeight", "UIEstimatedSectionHeaderHeight", 0),
                                    ("estimatedSectionFooterHeight", "UIEstimatedSectionFooterHeight", 0)] { object[name] = .float(Float(element.number(key) ?? normal)) }
        object["UIFillerRowHeight"] = .double(0)
        object["UISectionHeaderTopPadding"] = .double(-1)
        // Interface Builder salta questo attributo.
        element.ignore("sectionHeaderTopPadding", "dataMode", "separatorInsetReference", "showsSelectionImmediatelyOnTouchBegin")
        if element.bool("allowsSelection") == false { object["UIAllowsSelection"] = .bool(false) }
        for (key, name) in [("allowsSelectionDuringEditing", "UIAllowsSelectionDuringEditing"), ("allowsMultipleSelection", "UIAllowsMultipleSelection"), ("allowsMultipleSelectionDuringEditing", "UIAllowsMultipleSelectionDuringEditing")] where element.bool(key) ?? false { object[name] = .bool(true) }
        object["UIInsetsContentViewsToSafeArea"] = .bool((element.bool("insetsContentViewsToSafeArea") ?? element.bool("contentViewInsetsToSafeArea")) ?? true)
        for (key, name) in [("separatorColor", "UISeparatorColor"), ("sectionIndexColor", "UISectionIndexColor"), ("sectionIndexBackgroundColor", "UISectionIndexBackgroundColor"), ("sectionIndexTrackingBackgroundColor", "UISectionIndexTrackingBackgroundColor")] {
            if let item = element.child(key), case .object(let made) = try color(item) { object[name] = .object(made) }
        }
        if let count = element.integer("sectionIndexMinimumDisplayRowCount"), count != 0 { object["UISectionIndexMinimumDisplayRowCount"] = .integer(count) }
        // Testata e piede sono anche viste della tabella: prima il piede.
        var inner: [NibObject] = []
        for (key, name) in [("tableFooterView", "UITableFooterView"), ("tableHeaderView", "UITableHeaderView")] { if let item = element.child(key) { let made = try view(item); inner.append(made); object[name] = .object(made) } }
        if !inner.isEmpty { object["UISubviews"] = .array(inner, mutable: true) }
        element.child("backgroundView")?.ignoreAll()
        let models = try (element.first("prototypes")?.children ?? []).map { (string($0.attributes["reuseIdentifier"] ?? ""), try model($0)) }
        if !models.isEmpty {
            object["UITableViewCellPrototypeNibs"] = .dictionary(models.map { ($0.0, .object($0.1.file)) }, mutable: true)
            object["UITableViewCellPrototypeNibExternalObjects"] = .dictionary(models.map { ($0.0, .object($0.1.externals)) }, mutable: true)
        }
        if let sections = element.first("sections")?.all("tableViewSection") {
            rows = NibObject("UITableViewDataSource", [("UITableSections", .array(try sections.map { item in
                let section = NibObject("UITableViewSection")
                if let id = item.id { objects[id] = section }
                if let text = item["headerTitle"] { section["UITableSectionHeaderTitle"] = localized(text, item, "headerTitle") }
                if let text = item["footerTitle"] { section["UITableSectionFooterTitle"] = localized(text, item, "footerTitle") }
                section["UITableSectionRows"] = .array(try (item.first("cells")?.children ?? []).map { NibObject("UITableViewRow", [("UITableRowCell", .object(try view($0))), ("UITableRowHeight", .float(Float($0.number("rowHeight") ?? -1)))]) })
                return section
            }))])
        }
        if let item = element.child("separatorInset") { object["UISeparatorInset"] = .doubles(insets(item)) }
        object["UISeparatorInsetReference"] = .integer(0)
    }
}
