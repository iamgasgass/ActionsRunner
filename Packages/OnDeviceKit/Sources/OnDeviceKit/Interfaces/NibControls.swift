import Foundation

/// Controlli, testi, elenchi e celle.
extension NibBuilder {
    private static let horizontal = ["center": 0, "left": 1, "right": 2, "fill": 3, "leading": 4, "trailing": 5], vertical = ["center": 0, "top": 1, "bottom": 2, "fill": 3]

    private static let webDetectors = ["none": 0, "phoneNumber": 1, "link": 2, "address": 4, "calendarEvent": 8, "trackingNumber": 16, "flightNumber": 32, "lookupSuggestion": 64, "all": 127]

    /// I valori comuni a tutti i controlli.
    func controlState(_ element: Element, _ object: NibObject, natural: Int = 0) throws {
        if element.bool("selected") ?? false { object["UISelected"] = .bool(true) }
        if element.bool("enabled") == false, element.name != "refreshControl" { object["UIDisabled"] = .bool(true) }
        if element.bool("highlighted") ?? false { object["UIHighlighted"] = .bool(true) }
        if let value = try Self.lookup(element, "contentHorizontalAlignment", Self.horizontal), value != natural { object["UIContentHorizontalAlignment"] = .integer(value) }
        if let value = try Self.lookup(element, "contentVerticalAlignment", Self.vertical), value != 0 { object["UIContentVerticalAlignment"] = .integer(value) }
    }

    /// Imposta un colore solo se c'è: `<nil>` lascia quello di UIKit.
    private func paint(_ element: Element, _ key: String, _ object: NibObject, _ name: String) throws { if let item = element.child(key) { let made = try color(item); if case .object = made { object[name] = made } } }

    func control(_ element: Element, _ object: NibObject) throws {
        try controlState(element, object)
        switch element.name {
        case "switch":
            object["UISwitchEnabled"] = .bool(element.bool("enabled") ?? true)
            if element.bool("on") ?? false { object["UISwitchOn"] = .bool(true) }
            try paint(element, "onTintColor", object, "UISwitchOnTintColor")
            try paint(element, "thumbTintColor", object, "UISwitchThumbTintColor")
            if let title = element["title"], !title.isEmpty { object["UISwitchTitle"] = localized(title, element, "title") }
            // Ha una dimensione sua: la cornice si rimette dopo averlo creato.
            if let frame = try Self.frame(element) { set(object, "frame", value(rect: frame)) }
        case "slider":
            if let value = element.number("value"), value != 0 { object["UIValue"] = .float(Float(value)) }
            if let value = element.number("minValue"), value != 0 { object["UIMinValue"] = .float(Float(value)) }
            if let value = element.number("maxValue"), value != 1 { object["UIMaxValue"] = .float(Float(value)) }
            if element.bool("continuous") == false { object["UIContinuous"] = .bool(false) }
            if let image = try image(element, "minimumValueImage") { object["UIMinimumValueImage"] = image }
            if let image = try image(element, "maximumValueImage") { object["UIMaximumValueImage"] = image }
            try paint(element, "minimumTrackTintColor", object, "UIMinimumTintColor")
            try paint(element, "maximumTrackTintColor", object, "UIMaximumTintColor")
            try paint(element, "thumbTintColor", object, "UIThumbTintColor")
            object["UIBehavioralStyle"] = .integer(0)
        case "stepper":
            for (key, name, normal) in [("value", "UIValue", 0.0), ("minimumValue", "UIMinimumValue", 0), ("maximumValue", "UIMaximumValue", 100), ("stepValue", "UIStepValue", 1)] { if let value = element.number(key), value != normal { object[name] = .double(value) } }
            if element.bool("continuous") == false { object["UIContinuous"] = .bool(false) }
            if element.bool("autorepeat") == false { object["UIAutorepeat"] = .bool(false) }
            if element.bool("wraps") ?? false { object["UIWraps"] = .bool(true) }
        case "progressView":
            if let value = element.number("progress"), value != 0 { object["UIProgress"] = .float(Float(value)) }
            if let style = try Self.lookup(element, "progressViewStyle", ["default": 0, "bar": 1]), style != 0 { object["UIProgressViewStyle"] = .integer(style) }
            try paint(element, "progressTintColor", object, "UIProgressProgressTintColor")
            try paint(element, "trackTintColor", object, "UIProgressTrackTintColor")
            if let image = try image(element, "progressImage") { object["UIProgressProgressImage"] = image }
            if let image = try image(element, "trackImage") { object["UIProgressTrackImage"] = image }
        case "activityIndicatorView":
            guard let style = try Self.lookup(element, "style", ["whiteLarge": 0, "white": 1, "gray": 2, "medium": 100, "large": 101]) else { throw InterfaceUnsupported(detail: "un indicatore senza stile") }
            object["UIActivityIndicatorViewStyle-Modern"] = .integer(style)
            object["UIActivityIndicatorViewStyle"] = .integer(style == 101 ? 0 : style == 100 ? 1 : style)
            if !(element.bool("hidesWhenStopped") ?? false) { object["UIHidesWhenStopped"] = .bool(false) }
            if element.bool("animating") ?? false { object["UIAnimating"] = .bool(true) } else if element.bool("hidesWhenStopped") ?? false { object["UIHidden"] = .bool(true) }
            if let item = element.child("color"), case .object(let made) = try color(item) {
                object["UIColor"] = .object(made)
                object["UITintColor"] = .object(made)
                object["UIDisableUpdateColorOnTraitCollectionChange"] = .bool(true)
            } else {
                object["UIColor"] = .null
                if object["UITintColor"] == nil, style >= 100 { object["UITintColor"] = systemColor("secondaryLabelColor", [0.2352941176, 0.2352941176, 0.262745098, 0.6]) }
            }
        case "pageControl":
            object["UINumberOfPages"] = .integer(element.integer("numberOfPages") ?? 0)
            object["UICurrentPage"] = .integer(element.integer("currentPage") ?? 0)
            if element.bool("hidesForSinglePage") ?? false { object["UIHideForSinglePage"] = .bool(true) }
            try paint(element, "currentPageIndicatorTintColor", object, "UICurrentPageIndicatorTintColor")
            try paint(element, "pageIndicatorTintColor", object, "UIPageIndicatorTintColor")
        case "segmentedControl": try segments(element, object)
        case "datePicker":
            if let style = try Self.lookup(element, "style", ["automatic": 0, "wheels": 1, "compact": 2, "inline": 3]), style != 0 { object["UIPickerStyle"] = .integer(style); if style == 2 { object["UIContentHorizontalAlignment"] = .integer(5) }
                // La ruota ha una dimensione sua.
                if style == 1, let frame = try Self.frame(element) { object["UIBounds"] = .doubles([0, 0, 320, 216]); object["UICenter"] = .doubles([frame[0] + 160, frame[1] + 108]) }
            }
            let mode = try Self.lookup(element, "datePickerMode", ["time": 0, "date": 1, "dateAndTime": 2, "countDownTimer": 3, "yearAndMonth": 4]) ?? 2
            if mode != 2 { object["UIDatePickerMode"] = .integer(mode) }
            for (key, name) in [("date", "UIDate"), ("minimumDate", "UIMinimumDate"), ("maximumDate", "UIMaximumDate")] { if let item = element.child(key), let time = item.number("timeIntervalSinceReferenceDate") { object[name] = .object(NibObject("NSDate", [("NS.time", .double(time))])); item.ignore("timeIntervalSince1970") } }
            if let interval = element.integer("minuteInterval"), interval != 1 { object["UIMinuteInterval"] = .integer(interval) } else if element.attributes["minuteInterval"] == nil, mode == 3 { object["UIMinuteInterval"] = .integer(0) }
            if let time = element.number("countDownDuration"), mode == 3 { object["UIDatePickerUseCurrentDateDuringDecoding"] = .bool(false); if time != 60 { object["UICountDownDuration"] = .float(60) } }
            if let use = element.bool("useCurrentDate") { object["UIDatePickerUseCurrentDateDuringDecoding"] = .bool(use) }
            if let name = element.child("locale")?["localeIdentifier"] { object["UILocale"] = .object(NibObject("NSLocale", [("NS.identifier", string(name))])) }
        case "pickerView": object["UIAllowSelectingCells"] = .bool(true); element.ignore("showsSelectionIndicator")
        case "searchBar": try searchBar(element, object)
        case "refreshControl":
            object["UIRefreshControlStyle"] = .integer(2)
            if element.bool("enabled") == false { object["UIDisabled"] = .bool(true) }
        case "colorWell":
            object["UIColorWellColor"] = try element.child("selectedColor").map(color) ?? .null
            object["UIColorWellSupportsAlpha"] = .bool(element.bool("supportsAlpha") ?? true)
            object["UIColorWellTitle"] = element["title"].map { localized($0, element, "title") } ?? .null
        case "pasteControl":
            object["UIPasteControlConfiguration"] = .object(NibObject("_UIImmutablePasteControlConfiguration", [("UIPasteControlConfigurationDisplayMode", .integer(0)), ("UIPasteControlConfigurationCornerStyle", .integer(-2)), ("UIPasteControlConfigurationBaseBackgroundColor", .null),
                                                                                                                 ("UIPasteControlConfigurationBaseForegroundColor", .null), ("UIPasteControlConfigurationImagePlacement", .integer(2)), ("UIPasteControlConfigurationCornerRadius", .float(0))]))
            object["UIPasteControlTarget"] = .null
        case "control": break
        default: throw InterfaceUnsupported(detail: "l'elemento \(element.name)")
        }
    }

    func systemColor(_ name: String, _ numbers: [Double]) -> NibValue {
        guard let element = try? InterfaceDocument(Data("<document><color systemColor=\"\(name)\" \(numbers.count == 2 ? "white=\"\(numbers[0])\"" : "red=\"\(numbers[0])\" green=\"\(numbers[1])\" blue=\"\(numbers[2])\"") alpha=\"\(numbers.last!)\" colorSpace=\"deviceRGB\"/></document>".utf8)).root.children.first else { return .null }
        return (try? color(element)) ?? .null
    }

    private func searchBar(_ element: Element, _ object: NibObject) throws {
        if element.bool("showsCancelButton") ?? false { object["UIShowsCancelButton"] = .bool(true) }
        if element.bool("showsScopeBar") ?? false { object["UIShowsScopeBar"] = .bool(true) }
        if element.bool("showsBookmarkButton") ?? false { object["UIShowsBookmarkButton"] = .bool(true) }
        if element.bool("showsSearchResultsButton") ?? false { object["UIShowsSearchResultsButton"] = .bool(true) }
        object["UISearchBarTranslucence"] = .integer(element.bool("translucent") == false ? 2 : 1)
        if let titles = element.first("scopeButtonTitles") { object["UIScopeButtonTitles"] = .array(titles.all("string").compactMap { if case .object(let text) = string($0.string) { text } else { nil } }) }
        if let text = element["prompt"] { object["UIPrompt"] = localized(text, element, "prompt") }
        object["UIText"] = localized(element["text"] ?? "", element, "text")
        if let text = element["placeholder"] { object["UIPlaceholder"] = localized(text, element, "placeholder") }
        try traits(element, object)
        if object["UIEnablesReturnKeyAutomatically"] == nil { object["UIEnablesReturnKeyAutomatically"] = .bool(false) }
        if object["UISecureTextEntry"] == nil { object["UISecureTextEntry"] = .bool(false) }
        if let style = try Self.lookup(element, "searchBarStyle", ["default": 0, "prominent": 1, "minimal": 2]), style != 0 { object["UISearchBarStyle"] = .integer(style) }
        if let style = try Self.lookup(element, "barStyle", ["default": 0, "black": 1, "blackTranslucent": 2]), style != 0 { object["UIBarStyle"] = .integer(style) }
        try paint(element, "barTintColor", object, "UIBarTintColor")
    }

    private func segments(_ element: Element, _ object: NibObject) throws {
        element.ignore("segmentControlStyle")
        let list = element.first("segments")?.all("segment") ?? []
        var made: [NibObject] = []
        for (index, item) in list.enumerated() {
            let segment = NibObject("UISegment", [("UIBounds", .doubles([0, 0, 0, 32])), ("UICenter", .doubles([0, 16])), ("UIDeepDrawRect", .bool(true))])
            if item.bool("enabled") == false { segment["UIUserInteractionDisabled"] = .bool(true) }
            segment["UIAutoresizeSubviews"] = .bool(true)
            segment["UIViewSemanticContentAttribute"] = .integer(0)
            segment["UIViewLargeContentStoredProperties"] = .null
            if let image = try image(item, "image") { segment["UISegmentInfo"] = image; _ = item["title"] } else {
                let title = item["title"] ?? "", id = element.attributes["id"] ?? ""
                segment["UISegmentInfo"] = context.isLocalized && !title.isEmpty ? .object(NibObject("NSLocalizableString", [("NS.bytes", .data(Data(title.utf8))), ("NSKey", string("\(id).segmentTitles[\(index)]")), ("NSDev", string(title))])) : string(title)
            }
            if let width = item.number("width"), width != 0 { segment["UISegmentWidth"] = .float(Float(width)) }
            guard item.child("contentOffset") == nil else { throw InterfaceUnsupported(detail: "un segmento spostato") }
            segment["UISegmentStyle"] = .integer(5)
            // Dove sta nella fila: primo, in mezzo, ultimo o da solo.
            let position = list.count == 1 ? (element.attributes["selectedSegmentIndex"] == nil ? 0 : 1) : index == 0 ? 0 : index == list.count - 1 ? 3 : 2
            if position != 0 { segment["UISegmentPosition"] = .integer(position) }
            made.append(segment)
        }
        // Il segmento scelto si disegna sopra agli altri.
        let chosen = element.integer("selectedSegmentIndex") ?? -1
        if !made.isEmpty { object["UISubviews"] = .array(made.enumerated().filter { $0.offset != chosen }.map(\.element) + (made.indices.contains(chosen) ? [made[chosen]] : []), mutable: true) }
        object["UIPointerInteractionEnabled"] = .bool(true)
        if element.bool("momentary") ?? false { object["UIMomentary"] = .bool(true) }
        object["UISegments"] = .array(made, mutable: true)
        if element.bool("apportionsSegmentWidthsByContent") ?? false { object["UIUseProportionalWidthSegments"] = .bool(true) }
        if case let index = element.integer("selectedSegmentIndex") ?? -1, index >= 0 || element.attributes["selectedSegmentIndex"] == nil { object["UISelectedSegmentIndex"] = .integer(index) }
        try paint(element, "selectedSegmentTintColor", object, "UISegmentedControlSelectedSegmentTintColor")
    }

    // MARK: Pulsanti e immagini

    func imageView(_ element: Element, _ object: NibObject) throws {
        if let image = try image(element, "image") { object["UIImage"] = image }
        if let image = try image(element, "highlightedImage") { object["UIHighlightedImage"] = image }
        if element.bool("highlighted") ?? false { object["UIHighlighted"] = .double(1) }
        if let configuration = element.child("preferredSymbolConfiguration") { object["UIPreferredSymbolConfiguration"] = try symbol(configuration) }
    }

    static let buttonTypes = ["custom": 0, "system": 1, "roundedRect": 1, "detailDisclosure": 2, "infoLight": 3, "infoDark": 4, "contactAdd": 5, "plain": 6, "close": 7]

    func button(_ element: Element, _ object: NibObject) throws {
        try controlState(element, object)
        let type = try Self.lookup(element, "buttonType", Self.buttonTypes) ?? 0, configuration = element.child("configuration").flatMap { item -> Element? in
            // Interface Builder non sa scrivere gli stili nati per SwiftUI e lascia un pulsante semplice.
            guard ["borderless", "borderedProminent", "bordered", "borderedTinted"].contains(item.attributes["style"]) else { return item }
            item.ignoreAll()
            return nil
        }
        element.ignore("lineBreakMode")
        let states: [(name: String, value: Int)] = [("normal", 0), ("highlighted", 1), ("disabled", 2), ("selected", 4), ("focused", 8)]
        var content: [(NibValue, NibValue)] = []
        for state in states {
            guard let item = element.children.first(where: { $0.name == "state" && $0.attributes["key"] == state.name }) else { continue }
            item.isUsed = true
            item.ignore("key")
            // Con una configurazione valgono solo i suoi valori.
            if element.child("configuration") != nil { item.ignoreAll(); continue }
            let made = NibObject("UIButtonContent")
            if let title = item["title"] ?? item.child("title")?.string, !title.isEmpty { made["UITitle"] = localized(title, element, "\(state.name)Title") }
            if let image = try image(item, "image") { made["UIImage"] = image }
            if let image = try image(item, "backgroundImage") { made["UIBackgroundImage"] = image }
            try paint(item, "titleColor", made, "UITitleColor")
            try paint(item, "titleShadowColor", made, "UIShadowColor")
            if let title = item.child("attributedTitle") { let text = try formatted(title, in: .other); if !text.text.isEmpty { made["UIAttributedTitle"] = text.value } }
            if let symbol = item.child("preferredSymbolConfiguration") { made["UIPreferredSymbolConfiguration"] = try self.symbol(symbol) }
            if !made.values.isEmpty { content.append((number(state.value), .object(made))) }
        }
        if !content.isEmpty { object["UIButtonStatefulContent"] = .dictionary(content, mutable: true) }
        if element.bool("reversesTitleShadowWhenHighlighted") ?? false { object["UIReversesTitleShadowWhenHighlighted"] = .bool(true) }
        if element.bool("showsTouchWhenHighlighted") ?? false { object["UIShowsTouchWhenHighlighted"] = .bool(true) }
        if element.bool("adjustsImageWhenHighlighted") ?? true { object["UIAdjustsImageWhenHighlighted"] = .bool(true) }
        if element.bool("adjustsImageWhenDisabled") ?? true { object["UIAdjustsImageWhenDisabled"] = .bool(true) }
        if type != 0 { object["UIButtonType"] = .integer(type) }
        if configuration == nil, let description = element.child("fontDescription") { object["UIFont"] = try font(description) } else { element.child("fontDescription")?.ignoreAll(); if configuration == nil, type <= 1, type == 1 || !content.isEmpty { object["UIFont"] = try font(nil, size: 15) } }
        for (key, name) in [("contentEdgeInsets", "UIContentEdgeInsets"), ("titleEdgeInsets", "UITitleEdgeInsets"), ("imageEdgeInsets", "UIImageEdgeInsets")] { if let item = element.child(key) { let numbers = insets(item); if numbers != [0, 0, 0, 0] { object[name] = .doubles(numbers) } } }
        if let size = element.child("titleShadowOffset") { object["UITitleShadowOffset"] = .doubles([size.number("width") ?? 0, size.number("height") ?? 0]) }
        if element.bool("showsMenuAsPrimaryAction") ?? false { object["UIContextMenuIsPrimary"] = .bool(true) }
        if let item = element.child("menu") { object["UIButtonMenu"] = .object(try menu(item, inBar: false)) }
        if element.bool("changesSelectionAsPrimaryAction") ?? false { object["UIButtonChangesSelectionAsPrimaryAction"] = .bool(true) }
        object["UIButtonConfiguration"] = try configuration.map { try buttonConfiguration($0, owner: element) } ?? .null
    }

    private func attributed(_ text: String, _ element: Element, _ property: String, attributes: [(NibValue, NibValue)]?) -> NibValue {
        let made = NibObject("NSAttributedString", [("NSString", localized(text, element, property))])
        if let attributes { made["NSAttributes"] = .dictionary(attributes) }
        return .object(made)
    }

    /// Lo stesso colore senza il nome con cui lo conosce il sistema.
    private static func withoutName(_ color: NibObject) -> NibObject { NibObject("UIColor", color.values.filter { !["UISystemColorName", "UIDynamicCatalogName", "UIDynamicCatalogUseNibBundle"].contains($0.key) }.map { ($0.key, $0.value) }) }

    private static let styles: [String: Int] = ["plain": 0, "gray": 1, "tinted": 2, "filled": 3]

    private func buttonConfiguration(_ element: Element, owner: Element) throws -> NibValue {
        guard let style = try Self.lookup(element, "style", Self.styles) else { throw InterfaceUnsupported(detail: "un pulsante senza stile") }
        let corner = try Self.lookup(element, "cornerStyle", ["fixed": -1, "dynamic": 0, "small": 1, "medium": 2, "large": 3, "capsule": 4]) ?? 0, size = try Self.lookup(element, "buttonSize", ["medium": 0, "small": 1, "mini": 2, "large": 3]) ?? 0
        func shade(_ key: String) throws -> NibValue { try element.child(key).map(color) ?? .null }
        let base = try shade("baseBackgroundColor"), front = try shade("baseForegroundColor"), clear = systemColor("clearColor", [0, 0]), zero = string("{0, 0, 0, 0}")
        // UIKit ricalcola lo sfondo da sé: questo è quello di partenza.
        let fill: NibValue = switch style {
        case 0: clear
        case 1: plainColor([0.47058823529411764, 0.47058823529411764, 0.5019607843137255, 0.16])
        case 2: plainColor([0, 0.5333333333333333, 1, 0.18])
        default: if case .object(let color) = base { .object(Self.withoutName(color)) } else { plainColor([0, 0.5333333333333333, 1, 1]) }
        }
        let background = NibObject("UIBackgroundConfiguration")
        func put(_ key: String, _ value: NibValue, custom: Bool = false) { background[key] = value; background["hasCustomized-\(key)"] = .bool(custom) }
        put("customView", .null)
        put("cornerRadius", .double(size == 1 || size == 2 ? 14 : corner == 0 ? (size == 3 ? 25 : 17) : size == 3 ? 8.75 : 5.949999999999999))
        put("maskedCorners", .integer(15))
        put("backgroundColor", fill)
        put("backgroundColorTransformerIdentifier", .integer(0))
        put("visualEffect", .null)
        put("visualEffectGroupName", .null)
        background["visualEffectblurClippingMode"] = .integer(0)
        put("image", .null)
        put("imageContentMode", .integer(0))
        put("backgroundInsets", zero)
        put("edgesAddingLayoutMarginsToBackgroundInsets", .integer(0))
        put("strokeColor", clear, custom: true)
        put("strokeColorTransformerIdentifier", .integer(0))
        put("strokeWidth", .double(1), custom: true)
        put("strokeOutset", .double(0))
        for key in ["strokeLocation", "defaultStyle", "defaultStyle_v2"] { background[key] = .integer(0) }
        if let item = element.child("background") {
            for (key, name) in [("backgroundColor", "backgroundColor"), ("strokeColor", "strokeColor")] { if let shade = item.child(key), case .object(let made) = try color(shade) { put(name, .object(made), custom: true) } }
            for key in ["cornerRadius", "strokeWidth", "strokeOutset"] { if let number = item.number(key) { put(key, .double(number), custom: true) } }
            if let image = try image(item, "image") { put("image", image, custom: true) }
            if let mode = try Self.lookup(item, "imageContentMode", Self.contentModes) { put("imageContentMode", .integer(mode), custom: true) }
        }

        func attributes(_ key: String) throws -> [(NibValue, NibValue)] { try element.child(key).map { [(string("NSFont"), try font($0))] } ?? [] }
        let title = element["title"] ?? "", subtitle = element["subtitle"] ?? "", made = NibObject("UIButtonConfiguration")
        made["UIButtonConfigurationButtonStyle"] = .integer(style)
        made["UIButtonConfigurationBackground"] = .object(background)
        made["UIButtonConfigurationCornerStyle"] = .integer(corner)
        made["UIButtonConfigurationButtonSize"] = .integer(size)
        made["UIButtonConfigurationMacIdiomStyle"] = .integer(0)
        made["UIButtonConfigurationBaseBackgroundColor"] = base
        made["UIButtonConfigurationBaseForegroundColor"] = front
        made["UIButtonConfigurationImage"] = try image(element, "image") ?? .null
        made["UIButtonConfigurationPreferredSymbolConfigurationForImage"] = try element.child("preferredSymbolConfigurationForImage").flatMap(symbol) ?? .null
        made["UIButtonConfigurationSymbolContentTransition"] = .null
        made["UIButtonConfigurationShowsActivityIndicator"] = .bool(element.bool("showsActivityIndicator") ?? false)
        let titleFont = try attributes("titleFontDescription"), subtitleFont = try attributes("subtitleFontDescription")
        /// Quello formattato, anche vuoto, vale più di quello semplice.
        func own(_ key: String) throws -> NibValue? { try element.child(key).map { try formatted($0, in: .other).value } }
        made["UIButtonConfigurationTitle"] = try own("attributedTitle") ?? attributed(title, owner, "configuration.title", attributes: title.isEmpty ? nil : titleFont)
        made["UIButtonConfigurationSubtitle"] = try own("attributedSubtitle") ?? attributed(subtitle, owner, "configuration.subtitle", attributes: subtitle.isEmpty ? nil : subtitleFont)
        if let item = element.child("contentInsets") { made["UIButtonConfigurationContentInset"] = string("{\(insets(item).map(Self.text).joined(separator: ", "))}") }
        made["UIButtonConfigurationImagePlacement"] = .integer(try Self.lookup(element, "imagePlacement", ["top": 1, "leading": 2, "bottom": 4, "trailing": 8]) ?? 2)
        made["UIButtonConfigurationImagePadding"] = .float(Float(element.number("imagePadding") ?? 0))
        made["UIButtonConfigurationTitlePadding"] = .float(Float(element.number("titlePadding") ?? 1))
        made["UIButtonConfigurationTitleAlignment"] = .integer(try Self.lookup(element, "titleAlignment", ["automatic": 0, "leading": 1, "center": 2, "trailing": 3]) ?? 0)
        return .object(made)
    }

    // MARK: Testi

    func traits(_ element: Element, _ object: NibObject) throws {
        guard let item = element.child("textInputTraits") else { return }
        let choice = ["default": 0, "no": 1, "yes": 2]
        for (key, name, table) in [("autocapitalizationType", "UIAutocapitalizationType", ["none": 0, "words": 1, "sentences": 2, "allCharacters": 3]), ("autocorrectionType", "UIAutocorrectionType", choice), ("spellCheckingType", "UISpellCheckingType", choice),
                                   ("keyboardAppearance", "UIKeyboardAppearance", ["default": 0, "alert": 1, "dark": 1, "light": 2]),
                                   ("keyboardType", "UIKeyboardType", ["default": 0, "alphabet": 1, "ASCIICapable": 1, "numbersAndPunctuation": 2, "URL": 3, "numberPad": 4, "phonePad": 5, "namePhonePad": 6, "emailAddress": 7, "decimalPad": 8, "twitter": 9, "webSearch": 10, "asciiCapableNumberPad": 11]),
                                   ("returnKeyType", "UIReturnKeyType", ["default": 0, "go": 1, "google": 2, "join": 3, "next": 4, "route": 5, "search": 6, "send": 7, "yahoo": 8, "done": 9, "emergencyCall": 10, "continue": 11]),
                                   ("smartInsertDeleteType", "UITextSmartInsertDeleteType", choice), ("smartQuotesType", "UITextSmartQuotesType", choice), ("smartDashesType", "UITextSmartDashesType", choice)] {
            if let value = try Self.lookup(item, key, table), value != (key == "autocapitalizationType" ? 2 : 0) || key == "autocapitalizationType" { object[name] = .integer(value) }
        }
        if item.bool("enablesReturnKeyAutomatically") ?? false { object["UIEnablesReturnKeyAutomatically"] = .bool(true) }
        if item.bool("secureTextEntry") ?? false { object["UISecureTextEntry"] = .bool(true) }
        if let type = item["textContentType"] { object["UITextContentType"] = string(type) }
        // Il testo suggerito segue la correzione automatica.
        if item.attributes["autocorrectionType"] == "no" { object["UITextInlinePredictionType"] = .integer(1) }
    }

    // MARK: Aree che scorrono

    func scroll(_ element: Element, _ object: NibObject) throws {
        func flag(_ key: String, _ name: String, _ normal: Bool, inverted: Bool = false) { if let value = element.bool(key), value != normal { object[name] = .bool(inverted ? !value : value) } }
        object["UIScrollViewIndicatorInsetAdjustmentBehavior"] = .integer(1)
        if let style = try Self.lookup(element, "indicatorStyle", ["default": 0, "black": 1, "white": 2]), style != 0 { object["UIIndicatorStyle"] = .integer(style) }
        flag("bounces", "UIBounceEnabled", true)
        flag("showsHorizontalScrollIndicator", "UIShowsHorizontalScrollIndicator", true)
        flag("showsVerticalScrollIndicator", "UIShowsVerticalScrollIndicator", true)
        flag("scrollEnabled", "UIScrollDisabled", true, inverted: true)
        flag("delaysContentTouches", "UIDelaysContentTouches", true)
        flag("canCancelContentTouches", "UICanCancelContentTouches", true)
        flag("pagingEnabled", "UIPagingEnabled", false)
        flag("alwaysBounceHorizontal", "UIAlwaysBounceHorizontal", false)
        flag("alwaysBounceVertical", "UIAlwaysBounceVertical", false)
        flag("directionalLockEnabled", "UIDirectionalLockEnabled", false)
        if element.bool("bouncesZoom") ?? true { object["UIBouncesZoom"] = .bool(true) }
        for (key, name) in [("minimumZoomScale", "UIMinimumZoomScale"), ("maximumZoomScale", "UIMaximumZoomScale")] { if let value = element.number(key), value != 1 { object[name] = .float(Float(value)) } }
        if let mode = try Self.lookup(element, "keyboardDismissMode", ["none": 0, "onDrag": 1, "interactive": 2, "onDragWithAccessory": 3, "interactiveWithAccessory": 4]), mode != 0 { object["UIKeyboardDismissMode"] = .integer(mode) }
        object["UIScrollViewContentInsetAdjustmentBehavior"] = .integer(try Self.lookup(element, "contentInsetAdjustmentBehavior", ["automatic": 0, "scrollableAxes": 1, "never": 2, "always": 3]) ?? 0)
        guard element.child("scrollIndicatorInsets") == nil, element.child("contentOffset") == nil else { throw InterfaceUnsupported(detail: "i margini del contenuto di \(element.name)") }
        // Interface Builder salta queste due misure.
        for key in ["contentSize", "contentInset"] { element.child(key)?.ignoreAll() }
    }

    func collection(_ element: Element, _ object: NibObject) throws {
        element.ignore("dataMode")
        if let item = element.child("collectionViewLayout") {
            let layout: NibObject
            switch item.name {
            case "collectionViewFlowLayout":
                layout = NibObject("UICollectionViewFlowLayout")
                func size(_ key: String) -> [Double]? { item.child(key).map { [$0.number("width") ?? 0, $0.number("height") ?? 0] } }
                if let value = item.number("minimumInteritemSpacing"), value != 10 { layout["UIInteritemSpacing"] = .float(Float(value)) }
                if let value = item.number("minimumLineSpacing"), value != 10 { layout["UILineSpacing"] = .float(Float(value)) }
                if let value = size("itemSize"), value != [50, 50] { layout["UIItemSize"] = .doubles(value) }
                if let value = size("headerReferenceSize"), value != [0, 0] { layout["UIHeaderReferenceSize"] = .doubles(value) }
                if let value = size("footerReferenceSize"), value != [0, 0] { layout["UIFooterReferenceSize"] = .doubles(value) }
                if let value = item.child("sectionInset").map(insets), value != [0, 0, 0, 0] { layout["UISectionInset"] = .doubles(value) }
                if let value = try Self.lookup(item, "scrollDirection", ["vertical": 0, "horizontal": 1]), value != 0 { layout["UIScrollDirection"] = .integer(value) }
                if item.bool("automaticEstimatedItemSize") ?? false { let most = "1.7976931348623157e+308"; set(layout, "estimatedItemSize", .object(NibObject("NSValue", [("NS.special", .integer(2)), ("NS.sizeval", string("{\(most), \(most)}"))]))) }
                if let value = size("estimatedItemSize"), value != [0, 0] { set(layout, "estimatedItemSize", self.value(size: value)) }
                // Interface Builder non conosce questi attributi e li salta.
                item.ignore("sectionHeadersPinToVisibleBounds", "sectionFootersPinToVisibleBounds")
            case "collectionViewLayout": layout = NibObject("UICollectionViewLayout")
            default: throw InterfaceUnsupported(detail: "la disposizione \(item.name)")
            }
            if let id = item.id { objects[id] = layout }
            swap(layout, item)
            try extras(item, layout)
            object["UICollectionLayout"] = .object(layout)
        }
        if element.bool("allowsSelection") == false { object["UIAllowsSelection"] = .bool(false) }
        element.ignore("allowsMultipleSelection")
        object["UIAllowsUserInitiatedMultipleSelection"] = .bool(true)
        var cells: [(String, NibObject, NibObject)] = [], extra: [(String, NibObject, NibObject)] = []
        for item in element.first("cells")?.children ?? [] { let made = try model(item); cells.append((item.attributes["reuseIdentifier"] ?? "", made.file, made.externals)) }
        for (key, kind) in [("sectionFooterView", "Footer"), ("sectionHeaderView", "Header")] { if let item = element.child(key) { let made = try model(item); extra.append(("UICollectionElementKindSection\(kind)/\(item.attributes["reuseIdentifier"] ?? "")", made.file, made.externals)) } }
        if element.children.contains(where: { $0.name == "cells" }) || !extra.isEmpty { object["UIDelegate"] = .null }
        for (list, key, name) in [(cells, "UICollectionViewCellPrototypeNibExternalObjects", "UICollectionViewCellNibDict"), (extra, "UICollectionViewSupplementaryViewPrototypeNibExternalObjects", "UICollectionViewSupplementaryViewNibDict")] where !list.isEmpty {
            object[key] = .dictionary(list.map { (string($0.0), .object($0.2)) }, mutable: true)
            object[name] = .dictionary(list.map { (string($0.0), .object($0.1)) }, mutable: true)
        }
        object["UICollectionViewPrefetchingEnabled"] = .bool(element.bool("prefetchingEnabled") ?? true)
        if let view = element.child("backgroundView") { object["UIBackgroundView"] = .object(try self.view(view)) }
    }

    func gridCell(_ element: Element, _ object: NibObject) throws {
        if let id = element["reuseIdentifier"] { object["UIReuseIdentifier"] = string(id) }
        guard element.name == "collectionViewCell" else { return }
        object["UISystemBackgroundView"] = .null
        object["UIContentConfigurationView"] = .null
        guard let item = element.child("contentView") else { throw InterfaceUnsupported(detail: "una cella nel formato di Xcode 10") }
        let isOld = item.attributes["id"] == nil
        let content = try view(item)
        if isOld {
            // Nel formato vecchio il contenuto è una vista qualsiasi: ne restano solo le viste dentro, e i vincoli con la cella sono con lui.
            for key in ["UIBackgroundColor", "UIClipsToBounds", "UIContentMode", "UIMultipleTouchEnabled"] { content[key] = nil }
            content["UIOpaque"] = .bool(true)
            if let id = element.id { oldCells[id] = content }
        }
        object["UISubviews"] = .array([content], mutable: true)
        object["UIContentView"] = .object(content)
        // Interface Builder salta queste viste.
        for key in ["backgroundView", "selectedBackgroundView"] { element.child(key)?.ignoreAll() }
        // Nei modelli dentro a uno storyboard basta la maschera.
        guard element.parent?.name != "cells" else { return }
        content["UIViewDoesNotTranslateAutoresizingMaskIntoConstraints"] = .bool(true)
        let name = string("UIIBSystemGenerated")
        // Il contenuto riempie la cella.
        object["UIViewAutolayoutConstraints"] = .array([5, 6, 3, 4].map { side in
            NibObject("NSLayoutConstraint", [("NSFirstItem", .object(object)), ("NSFirstAttributeV2", .integer(side)), ("NSFirstAttribute", .integer(side)), ("NSSecondItem", .object(content)), ("NSSecondAttributeV2", .integer(side)), ("NSSecondAttribute", .integer(side)),
                                             ("NSShouldBeArchived", .bool(true)), ("NSLayoutIdentifier", name)])
        }, mutable: true)
    }

    func cell(_ element: Element, _ object: NibObject) throws {
        if let id = element["reuseIdentifier"] { object["UIReuseIdentifier"] = string(id) }
        if let style = try Self.lookup(element, "style", ["IBUITableViewCellStyleDefault": 0, "IBUITableViewCellStyleValue1": 1, "IBUITableViewCellStyleValue2": 2, "IBUITableViewCellStyleSubtitle": 3]), style != 0 { object["UITableViewCellStyle"] = .integer(style) }
        let accessories = ["none": 0, "disclosureIndicator": 1, "detailDisclosureButton": 2, "checkmark": 3, "detailButton": 4]
        if let type = try Self.lookup(element, "accessoryType", accessories), type != 0 { object["UIAccessoryType"] = .integer(type) }
        if let type = try Self.lookup(element, "editingAccessoryType", accessories), type != 0 { object["UIEditingAccessoryType"] = .integer(type) }
        // Per come mostra il segno in modifica vale ciò che decide l'app.
        element.ignore("hidesAccessoryWhenEditing")
        if let style = try Self.lookup(element, "focusStyle", ["default": 0, "custom": 1]), style != 0 { object["UIFocusStyle"] = .integer(style) }
        if let style = try Self.lookup(element, "selectionStyle", ["none": 0, "blue": 1, "gray": 2, "default": 3]), style != 3 { object["UISelectionStyle"] = .integer(style) }
        object["UIIndentationWidth"] = .float(Float(element.number("indentationWidth") ?? 10))
        if let level = element.integer("indentationLevel"), level != 0 { object["UIIndentationLevel"] = .integer(level) }
        if element.bool("shouldIndentWhileEditing") == false { object["UIShouldIndentWhileEditing"] = .bool(false) }
        element.ignore("rowHeight")
        object["UISystemBackgroundView"] = .null
        object["UIContentConfigurationView"] = .null
        guard let item = element.child("contentView") else { throw InterfaceUnsupported(detail: "una cella senza contenuto") }
        item.ignore("tableViewCell")
        let content = try view(item), frame = try Self.frame(element) ?? [0, 0, 0, 0]
        // La riga che separa le celle, alta un punto.
        let line = NibObject("_UITableViewCellSeparatorView", [("UIBounds", .doubles([0, 0, frame[2] - 8, 1])), ("UICenter", .doubles([(frame[2] - 8) / 2 + 8, frame[3] - 0.5])), ("UIDeepDrawRect", .bool(true)), ("UIOpaque", .bool(true)), ("UIAutoresizeSubviews", .bool(true)),
                                                             ("UIViewSemanticContentAttribute", .integer(0)), ("UIViewLargeContentStoredProperties", .null)])
        object["UISubviews"] = .array([content, line], mutable: true)
        object["UIContentView"] = .object(content)
        for (key, name) in [("textLabel", "UITextLabel"), ("detailTextLabel", "UIDetailTextLabel"), ("imageView", "UIImageView")] {
            guard let id = element[key], let part = objects[id] else { object[name] = .null; continue }
            if part.type == "UILabel" { part.type = "UITableViewLabel" }
            object[name] = .object(part)
        }
        // Interface Builder salta queste viste.
        for key in ["backgroundView", "selectedBackgroundView", "accessoryView", "editingAccessoryView"] { element.child(key)?.ignoreAll() }
        if let item = element.child("separatorInset") { object["UISeparatorInset"] = .doubles(insets(item)) }
    }

    // MARK: Mappe e pagine web

    func map(_ element: Element, _ object: NibObject) throws {
        let type = try Self.lookup(element, "mapType", ["standard": 0, "satellite": 1, "hybrid": 2, "satelliteFlyover": 3, "hybridFlyover": 4, "mutedStandard": 5]) ?? 0
        object["MKDelegate"] = .null
        object["MKMapType"] = .integer(type)
        for (key, name, normal) in [("zoomEnabled", "MKZoomEnabled", true), ("scrollEnabled", "MKScrollEnabled", true), ("showsUserLocation", "MKShowsUserLocation", false), ("pitchEnabled", "MKPitchEnabled", true), ("rotateEnabled", "MKRotateEnabled", true), ("showsBuildings", "MKShowsBuildings", true),
                                    ("showsTraffic", "MKShowsTraffic", false), ("showsCompass", "MKShowsCompass", true), ("showsScale", "MKShowsScaleKey", false), ("showsPointsOfInterest", "MKShowsPointsOfInterest", true)] { object[name] = .bool(element.bool(key) ?? normal) }
        object["MKPointOfInterestFilter"] = .null
        let isStandard = type == 0 || type == 5, isFlat = type != 3 && type != 4
        let configuration = NibObject(isStandard ? "MKStandardMapConfiguration" : type == 1 || type == 3 ? "MKImageryMapConfiguration" : "MKHybridMapConfiguration",
                                      [("MKMapConfigurationElevationStyle", .integer(isFlat ? 0 : 1)), ("MKMapConfigurationShowsTraffic", object["MKShowsTraffic"]!), ("MKMapConfigurationShowsHiking", .bool(false)), ("MKMapConfigurationShowsTopographicFeatures", .bool(false)), ("MKMapConfigurationPointOfInterestFilter", .null)])
        if isStandard { configuration["MKStandardMapConfigurationEmphasisStyle"] = .integer(type == 5 ? 1 : 0) }
        object["MKPreferredConfiguration"] = .object(configuration)
        object["MKPitchButtonVisibility"] = .integer(1)
        object["MKShowsUserTrackingButton"] = .bool(false)
    }

    // MARK: Grafica

    /// Le viste di SceneKit, SpriteKit, Metal e OpenGL.
    func drawing(_ element: Element, _ object: NibObject) throws {
        func fill(_ values: [(String, NibValue)]) { for (key, value) in values { object[key] = value } }
        switch element.name {
        case "sceneKitView", "arscnView":
            if object["UIBackgroundColor"] == nil { object["UIBackgroundColor"] = systemColor("whiteColor", [1, 1]) }
            fill([("loops", .bool(element.bool("loops") ?? true)), ("playing", .bool(element.bool("playing") ?? false)), ("autoenablesDefaultLighting", .bool(element.bool("autoenablesDefaultLighting") ?? false)), ("jitteringEnabled", .bool(element.bool("jitteringEnabled") ?? false)),
                  ("temporalAntialiasingEnabled", .bool(element.bool("temporalAntialiasingEnabled") ?? false)), ("allowsCameraControl", .bool(element.bool("allowsCameraControl") ?? false)), ("backgroundColor", try element.child("backgroundColor").map(color) ?? .null), ("ibSceneName", element["sceneName"].map(string) ?? .null),
                  ("ibWantsMultisampling", .bool(element.bool("wantsMultisampling") ?? false)), ("ibPreferredRenderingAPI", .integer(0))])
        case "skView", "arskView":
            object["UIOpaque"] = .bool(true)
            fill([("_version", .integer(1)), ("_frame", .doubles(try Self.frame(element) ?? [0, 0, 0, 0])), ("_info", .dictionary([], mutable: true)), ("_scene", .null), ("_preferredFramesPerSecond", .integer(60)), ("_paused", .bool(false)), ("_asynchronous", .bool(true)),
                  ("_allowsTransparency", .bool(false)), ("_ignoresSiblingOrder", .bool(false)), ("_shouldCullNonVisibleNodes", .bool(true))])
        case "mtkView":
            fill([("MTKViewNumberColorPixelFormatsCoderKey", .integer(1)), ("MTKViewColorPixelFormatArrayCoderKey", .data(Data([80, 0, 0, 0, 0, 0, 0, 0]))), ("MTKViewDrawableAttachmentIndexCoderKey", .integer(0)), ("MTKViewColorPixelFormatCoderKey", .integer(80)), ("MTKViewDepthStencilPixelFormatCoderKey", .integer(252)),
                  ("MTKViewSampleCountCoderKey", .integer(1)), ("MTKViewClearColorCoderKey", .object(NibObject("NSData", [("NS.bytes", .data(Data(count: 32)))]))), ("MTKViewClearDepthCoderKey", .float(1)), ("MTKViewClearStencilCoderKey", .integer(0)), ("MTKViewPreferredFramesPerSecondCoderKey", .integer(60)),
                  ("MTKViewEnableSetNeedsDisplayCoderKey", .bool(false)), ("MTKViewPausedCoderKey", .bool(false)), ("MTKViewFramebufferOnlyCoderKey", .bool(true)), ("MTKViewPresentsWithTransactionCoderKey", .bool(false)), ("MTKViewAutoResizeDrawableCoderKey", .bool(true))])
        default:
            for part in ["ColorFormat", "DepthFormat", "StencilFormat", "Multisample"] { object["GLKViewDrawable\(part)CoderKey"] = .integer(0) }
            object["GLKViewEnableSetNeedsDisplayCoderKey"] = .bool(element.bool("enableSetNeedsDisplay") ?? true)
        }
    }

    func web(_ element: Element, _ object: NibObject) throws {
        let item = element.child("configuration"), empty = string("")
        let audio = item?.child("mediaTypesRequiringUserActionForPlayback"), preferences = item?.child("preferences")
        audio?.ignore("none", "audio", "video")
        let values = NibObject("WKWebViewConfiguration", [("processPool", .object(NibObject("WKProcessPool"))),
            ("preferences", .object(NibObject("WKPreferences", [("minimumFontSize", .double(preferences?.number("minimumFontSize") ?? 0)), ("javaScriptCanOpenWindowsAutomatically", .bool(preferences?.bool("javaScriptCanOpenWindowsAutomatically") ?? false)), ("javaScriptEnabled", .bool(preferences?.bool("javaScriptEnabled") ?? true)),
                                                               ("textInteractionEnabled", .bool(true)), ("shouldPrintBackgrounds", .bool(false))]))),
            ("userContentController", .object(NibObject("WKUserContentController"))), ("websiteDataStore", .object(NibObject("WKWebsiteDataStore", [("isDefaultDataStore", .bool(true))]))), ("suppressesIncrementalRendering", .bool(item?.bool("suppressesIncrementalRendering") ?? false)),
            ("applicationNameForUserAgent", item?["applicationNameForUserAgent"].map(string) ?? empty), ("allowsAirPlayForMediaPlayback", .bool(item?.bool("allowsAirPlayForMediaPlayback") ?? true)), ("drawsBackground", .bool(true)), ("dataDetectorTypes", .integer(try item?.child("dataDetectorTypes").map { try bits_($0, Self.webDetectors) } ?? 127)),
            ("allowsInlineMediaPlayback", .bool(item?.bool("allowsInlineMediaPlayback") ?? false)), ("allowsInlineMediaPlaybackAfterFullscreen", .bool(false)), ("mediaTypesRequiringUserActionForPlayback", .bool(false)), ("selectionGranularity", .integer(0)),
            ("allowsPictureInPictureMediaPlayback", .bool(item?.bool("allowsPictureInPictureMediaPlayback") ?? true)), ("ignoresViewportScaleLimits", .bool(false)), ("dragLiftDelay", .integer(0)), ("textInteractionGesturesEnabled", .bool(true)), ("longPressActionsEnabled", .bool(true)), ("systemPreviewEnabled", .bool(false)),
            ("shouldDecidePolicyBeforeLoadingQuickLookPreview", .bool(true)), ("scrollToTextFragmentMarkingEnabled", .bool(true)), ("multiRepresentationHEICInsertionEnabled", .bool(false)), ("scrollToTextFragmentIndicatorEnabled", .bool(true))])
        object["configuration"] = .object(values)
        object["allowsBackForwardNavigationGestures"] = .bool(element.bool("allowsBackForwardNavigationGestures") ?? false)
        object["customUserAgent"] = element["customUserAgent"].map(string) ?? empty
        object["allowsLinkPreview"] = .bool(element.bool("allowsLinkPreview") ?? true)
        object["findInteractionEnabled"] = .bool(false)
    }
}
