import Foundation

/// Le viste di UIKit: ogni attributo dell'XML diventa la chiave che UIKit legge.
extension NibBuilder {
    static func lookup(_ element: Element, _ attribute: String, _ table: [String: Int]) throws -> Int? {
        guard let text = element[attribute] else { return nil }
        guard let value = table[text] else { throw InterfaceUnsupported(detail: "\(attribute)=\"\(text)\" di \(element.name)") }
        return value
    }

    static let contentModes = ["scaleToFill": 0, "scaleAspectFit": 1, "scaleAspectFill": 2, "redraw": 3, "center": 4, "top": 5, "bottom": 6, "left": 7, "right": 8, "topLeft": 9, "topRight": 10, "bottomLeft": 11, "bottomRight": 12]
    /// Le classi che nascono con priorità diverse da quelle di Interface Builder.
    private static let huggingTags: Set<String> = ["switch", "slider", "stepper", "progressView", "activityIndicatorView", "pageControl", "segmentedControl", "pickerView", "searchBar", "navigationBar", "toolbar", "tabBar"]
    static let viewTypes = ["view": "UIView", "label": "UILabel", "button": "UIButton", "imageView": "UIImageView", "textField": "UITextField", "textView": "UITextView", "switch": "UISwitch", "slider": "UISlider", "stepper": "UIStepper", "progressView": "UIProgressView",
                            "activityIndicatorView": "UIActivityIndicatorView", "pageControl": "UIPageControl", "segmentedControl": "UISegmentedControl", "datePicker": "UIDatePicker", "pickerView": "UIPickerView", "searchBar": "UISearchBar", "stackView": "UIStackView",
                            "scrollView": "UIScrollView", "visualEffectView": "UIVisualEffectView", "tableView": "UITableView", "collectionView": "UICollectionView", "tableViewCell": "UITableViewCell", "collectionViewCell": "UICollectionViewCell",
                            "collectionReusableView": "UICollectionReusableView", "navigationBar": "UINavigationBar", "toolbar": "UIToolbar", "tabBar": "UITabBar", "mapView": "MKMapView", "wkWebView": "WKWebView", "containerView": "UIView", "refreshControl": "UIRefreshControl",
                            "tableViewCellContentView": "UITableViewCellContentView", "collectionViewCellContentView": "UIView", "control": "UIControl"]

    func view(_ element: Element) throws -> NibObject {
        element.isUsed = true
        guard let type = Self.viewTypes[element.name] else { throw InterfaceUnsupported(detail: "l'elemento \(element.name)") }
        let object = NibObject(type)
        if let id = element.id { objects[id] = object }
        try base(element, object)
        switch element.name {
        case "label": try label(element, object)
        case "button": try button(element, object)
        case "imageView": try imageView(element, object)
        case "textField": try textField(element, object)
        case "textView": try scroll(element, object); try textView(element, object)
        case "scrollView": try scroll(element, object)
        case "tableView": try scroll(element, object); try table(element, object)
        case "collectionView": try scroll(element, object); try collection(element, object)
        case "tableViewCell": try cell(element, object)
        case "collectionViewCell", "collectionReusableView": try gridCell(element, object)
        case "stackView": try stack(element, object)
        case "visualEffectView": try effect(element, object)
        case "navigationBar", "toolbar", "tabBar": try bar(element, object)
        case "mapView": try map(element, object)
        case "wkWebView": try web(element, object)
        case "view", "containerView", "tableViewCellContentView", "collectionViewCellContentView": break
        default: try control(element, object)
        }
        swap(object, element)
        try extras(element, object)
        return object
    }

    /// Attributi personalizzati e accessibilità, che valgono per qualunque oggetto.
    func extras(_ element: Element, _ object: NibObject) throws {
        for item in element.first("userDefinedRuntimeAttributes")?.all("userDefinedRuntimeAttribute") ?? [] {
            guard let path = item["keyPath"], let type = item["type"] else { throw InterfaceUnsupported(detail: "un attributo personalizzato") }
            func child(_ name: String) throws -> Element { guard let found = item.child("value"), found.name == name else { throw InterfaceUnsupported(detail: "l'attributo \(path)") }; return found }
            switch type {
            case "boolean": set(object, path, number(item.bool("value") ?? false ? 1 : 0))
            case "string":
                let text = item["value"] ?? item.child("value")?.string ?? item.first("string")?.string ?? ""
                set(object, path, string(text))
            case "number":
                guard let value = item.child("value"), let text = value["value"] else { throw InterfaceUnsupported(detail: "l'attributo \(path)") }
                if value.name == "integer", let number = Int(text) { set(object, path, self.number(number)) } else if let number = Double(text) { set(object, path, double(number)) } else { throw InterfaceUnsupported(detail: "l'attributo \(path)") }
            case "color": set(object, path, try color(try child("color")))
            case "point": let e = try child("point"); set(object, path, value(point: [e.number("x") ?? 0, e.number("y") ?? 0]))
            case "size": let e = try child("size"); set(object, path, value(size: [e.number("width") ?? 0, e.number("height") ?? 0]))
            case "rect": set(object, path, value(rect: try Self.rect(try child("rect"))))
            case "image": guard let name = item["value"] else { throw InterfaceUnsupported(detail: "l'attributo \(path)") }; set(object, path, image(name, system: item["catalog"] == "system" || context.isSystemImage(name)))
            case "nil": set(object, path, .null)
            default: throw InterfaceUnsupported(detail: "gli attributi personalizzati di tipo \(type)")
            }
        }
        if let item = element.child("accessibilityConfiguration") {
            let made = NibObject("UIRuntimeAccessibilityConfiguration", [("UIAccessibileObject", .object(object))])
            let own = item.attributes["id"] == nil ? element : item
            if let text = item["hint"] { made["UIAccessibilityHint"] = localized(text, own, "accessibilityHint") }
            if let text = item["identifier"] { made["UIAccessibilityIdentifier"] = string(text) }
            if let text = item["label"] { made["UIAccessibilityLabel"] = localized(text, own, "accessibilityLabel") }
            if let text = item["value"] { made["UIAccessibilityValue"] = localized(text, own, "accessibilityValue") }
            if let traits = item.child("traits") {
                let bits: [String: Int] = ["button": 1, "link": 2, "image": 4, "selected": 8, "playsSound": 16, "keyboardKey": 32, "staticText": 64, "summaryElement": 128, "notEnabled": 256, "updatesFrequently": 512, "searchField": 1024, "startsMediaSession": 2048, "adjustable": 4096,
                                           "allowsDirectInteraction": 8192, "causesPageTurn": 16384, "header": 65536]
                made["UIAccessibilityTraits"] = number(try bits_(traits, bits))
            }
            if let flag = item.child("isElement") { made["UIIsAccessibilityElement"] = number(flag.bool("value") ?? false ? 1 : 0) }
            accessibility.append(made)
        }
    }

    /// Attributi `nome="YES"` che si sommano.
    func bits_(_ element: Element, _ table: [String: Int]) throws -> Int {
        var sum = 0
        for name in element.attributes.keys where name != "key" {
            guard let bit = table[name] else { throw InterfaceUnsupported(detail: "\(name) di \(element.name)") }
            if element.bool(name) ?? false { sum |= bit }
        }
        return sum
    }

    static let masks = ["flexibleMinX": 1, "widthSizable": 2, "flexibleMaxX": 4, "flexibleMinY": 8, "heightSizable": 16, "flexibleMaxY": 32]

    func insets(_ element: Element) -> [Double] {
        if element.name == "directionalEdgeInsets" { return ["top", "leading", "bottom", "trailing"].map { element.number($0) ?? 0 } }
        if element.attributes["top"] != nil { return ["top", "left", "bottom", "right"].map { element.number($0) ?? 0 } }
        return ["minY", "minX", "maxY", "maxX"].map { element.number($0) ?? 0 }
    }

    private func base(_ element: Element, _ object: NibObject) throws {
        let frame = try element.child("frame").map(Self.rect) ?? [0, 0, 0, 0]
        object["UIBounds"] = .doubles([0, 0, frame[2], frame[3]])
        object["UICenter"] = .doubles([frame[0] + frame[2] / 2, frame[1] + frame[3] / 2])
        if let children = element.first("subviews")?.children, !children.isEmpty { object["UISubviews"] = .array(try children.map(view), mutable: true) }
        if let color = element.child("backgroundColor") { let made = try self.color(color); if case .object = made { object["UIBackgroundColor"] = made } }
        object["UIDeepDrawRect"] = .bool(true)
        if element.bool("opaque") ?? true { object["UIOpaque"] = .bool(true) }
        if element.bool("hidden") ?? false { object["UIHidden"] = .bool(true) }
        if let tag = element.integer("tag"), tag != 0 { object["UITag"] = .integer(tag) }
        if element.bool("multipleTouchEnabled") ?? false { object["UIMultipleTouchEnabled"] = .bool(true) }
        if element.bool("userInteractionEnabled") == false { object["UIUserInteractionDisabled"] = .bool(true) }
        if element.bool("autoresizesSubviews") ?? true { object["UIAutoresizeSubviews"] = .bool(true) }
        let mask = try element.child("autoresizingMask").map { try bits_($0, Self.masks) } ?? 36
        if mask != 0 { object["UIAutoresizingMask"] = .integer(mask) }
        if element.name == "visualEffectView" || element.parent?.name == "visualEffectView" { object["UIShouldNotAdaptToMaterials"] = .bool(true) }
        if let alpha = element.number("alpha"), alpha != 1 { object["UIAlpha"] = .float(Float(alpha)) }
        if element.bool("clearsContextBeforeDrawing") == false { object["UIClearsContextBeforeDrawing"] = .bool(false) }
        if let mode = try Self.lookup(element, "contentMode", Self.contentModes), mode != 0 { object["UIContentMode"] = .integer(mode) }
        if let tint = element.child("tintColor") { let made = try color(tint); if case .object = made { object["UITintColor"] = made } }
        if element.bool("clipsSubviews") ?? false { object["UIClipsToBounds"] = .bool(true) }
        if let id = element["restorationIdentifier"] { object["UIRestorationIdentifier"] = string(id) }
        // Una vista messa a mano resta tale, a meno che la sua posizione la decida una pila.
        let isStacked = element.parent?.name == "subviews" && element.parent?.parent?.name == "stackView" || element.name == "stackView" && object["UISubviews"] != nil, isFixed = (element.bool("fixedFrame") ?? false) && !isStacked
        if element.bool("translatesAutoresizingMaskIntoConstraints") == false, !isFixed { object["UIViewDoesNotTranslateAutoresizingMaskIntoConstraints"] = .bool(true) }
        func priorities(_ kind: String, _ normal: Double) -> NibValue? {
            let values = ["horizontal", "vertical"].map { element.number($0 + kind) }
            guard values.contains(where: { $0 != nil }) else { return nil }
            return string("{\(Self.text(values[0] ?? normal)), \(Self.text(values[1] ?? normal))}")
        }
        if let hugging = priorities("HuggingPriority", 250) ?? (Self.huggingTags.contains(element.name) || ["detailDisclosure", "infoLight", "infoDark", "contactAdd"].contains(element.attributes["buttonType"]) ? string("{250, 250}") : nil) { object["UIViewContentHuggingPriority"] = hugging }
        if let resistance = priorities("CompressionResistancePriority", 750) { object["UIViewContentCompressionResistancePriority"] = resistance }
        if let margins = element.child("directionalLayoutMargins") {
            object["UIViewLayoutMargins"] = .doubles(insets(margins))
            object["UIViewLayoutMarginsAreDirectional"] = .bool(true)
        } else if let margins = element.child("layoutMargins"), margins.name != "viewLayoutGuide" { object["UIViewLayoutMargins"] = .doubles(insets(margins)) } else if ["stackView", "navigationBar", "mapView"].contains(element.name) {
            object["UIViewLayoutMargins"] = .doubles([0, 0, 0, 0])
            if element.name == "navigationBar" { object["UIViewLayoutMarginsAreDirectional"] = .bool(true) }
        }
        if element.bool("preservesSuperviewLayoutMargins") ?? false { object["UIViewPreservesSuperviewMargins"] = .bool(true); object["UIViewPreservesSpecificSuperviewMargins"] = .integer(15) }
        if element.bool("insetsLayoutMarginsFromSafeArea") == false { object["UIViewInsetsLayoutMarginsFromSafeArea"] = .integer(0) }
        object["UIViewSemanticContentAttribute"] = .integer(try Self.lookup(element, "semanticContentAttribute", ["unspecified": 0, "playback": 1, "spatial": 2, "forceLeftToRight": 3, "forceRightToLeft": 4]) ?? 0)
        object["UIViewLargeContentStoredProperties"] = .null
        guard element["largeContentTitle"] == nil, element["showsLargeContentViewer"] == nil else { throw InterfaceUnsupported(detail: "l'anteprima ingrandita") }
        for guide in element.children where guide.name == "viewLayoutGuide" || guide.name == "keyboardLayoutGuide" { guide.isUsed = true; if let id = guide.id, let key = guide.key { guides[id] = (element, key) } }
    }

    // MARK: Pile, effetti, barre

    private func stack(_ element: Element, _ object: NibObject) throws {
        if case .object(let list)? = object["UISubviews"] { object["UIStackViewArrangedSubviews"] = .array(list.values.dropFirst().compactMap { if case .object(let item) = $0.value { item } else { nil } }) }
        object["UIStackViewAxis"] = .integer(try Self.lookup(element, "axis", ["horizontal": 0, "vertical": 1]) ?? 0)
        object["UIStackViewDistribution"] = .integer(try Self.lookup(element, "distribution", ["fill": 0, "fillEqually": 1, "fillProportionally": 2, "equalSpacing": 3, "equalCentering": 4]) ?? 0)
        object["UIStackViewAlignment"] = .integer(try Self.lookup(element, "alignment", ["fill": 0, "leading": 1, "top": 1, "firstBaseline": 2, "center": 3, "trailing": 4, "bottom": 4, "lastBaseline": 5]) ?? 0)
        // Lo spazio "standard" si indica con il più piccolo numero possibile.
        object["UIStackViewSpacing"] = .double(element["spacingType"] == "standard" ? Double(Float.leastNormalMagnitude) : element.number("spacing") ?? 0)
        object["UIStackViewBaselineRelative"] = .bool(element.bool("baselineRelativeArrangement") ?? false)
        object["UIStackViewLayoutMarginsRelative"] = .bool(element.bool("layoutMarginsRelativeArrangement") ?? false)
    }

    private static let blurStyles = ["extraLight": 0, "light": 1, "dark": 2, "regular": 4, "prominent": 5, "systemUltraThinMaterial": 6, "systemThinMaterial": 7, "systemMaterial": 8, "systemThickMaterial": 9, "systemChromeMaterial": 10, "systemUltraThinMaterialLight": 11,
                                     "systemThinMaterialLight": 12, "systemMaterialLight": 13, "systemThickMaterialLight": 14, "systemChromeMaterialLight": 15, "systemUltraThinMaterialDark": 16, "systemThinMaterialDark": 17, "systemMaterialDark": 18, "systemThickMaterialDark": 19, "systemChromeMaterialDark": 20]
    private func blur(_ element: Element) throws -> (style: Int, plain: Int) {
        guard let style = try Self.lookup(element, "style", Self.blurStyles) else { throw InterfaceUnsupported(detail: "un effetto senza stile") }
        // I sistemi più vecchi conoscono solo i primi tre.
        return (style, style == 4 ? 1 : style == 5 ? 0 : (16...20).contains(style) ? 2 : style > 5 ? 1 : style)
    }
    private func effect(_ element: Element, _ object: NibObject) throws {
        if let item = element.first("blurEffect") {
            let (style, plain) = try blur(item)
            object["UIVisualEffectViewEffect"] = .object(NibObject("UIBlurEffect", style > 3 ? [("UIBlurEffectAutomaticStyle", .integer(style)), ("UIBlurEffectStyle", .integer(plain))] : [("UIBlurEffectStyle", .integer(style))]))
        } else if let item = element.first("vibrancyEffect"), let inner = item.first("blurEffect") {
            let (style, plain) = try blur(inner), vibrancy = try Self.lookup(item, "style", ["label": 0, "secondaryLabel": 1, "tertiaryLabel": 2, "quaternaryLabel": 3, "fill": 4, "secondaryFill": 5, "tertiaryFill": 6, "separator": 7])
            let made = NibObject("UIVibrancyEffect")
            if let vibrancy { made["UIVibrancyEffectVibrancyStyle"] = .integer(vibrancy) }
            if style > 3 { made["UIVibrancyEffectBlurMaterialStyle"] = .integer(style) }
            made["UIVibrancyEffectBlurStyle"] = .integer(plain)
            object["UIVisualEffectViewEffect"] = .object(made)
        }
        object["UIVisualEffectViewGroupName"] = .null
        if let content = element.child("contentView") {
            let made = try view(content)
            if made.type == "UIView" { made.type = "_UIVisualEffectContentView" }
            object["UIVisualEffectViewContentView"] = .object(made)
        }
    }

    func bar(_ element: Element, _ object: NibObject) throws {
        let items = try (element.first("items")?.children ?? []).map(item)
        if !items.isEmpty { object["UIItems"] = .array(items, mutable: element.name == "navigationBar") }
        if element.name == "navigationBar" { for item in items { item["UINavigationBar"] = .object(object) }; object["UIBarPosition"] = .integer(2) }
        if element.name == "toolbar" { object["UIBarPosition"] = .integer(1) }
        if let style = try Self.lookup(element, "barStyle", ["default": 0, "black": 1, "blackTranslucent": 2]), style != 0 { object["UIBarStyle"] = .integer(style) }
        object["UIBarTranslucence"] = .integer(element.bool("translucent") == false ? 2 : 1)
        if element.name == "navigationBar", element.bool("largeTitles") ?? false { object["UINavigationBarPrefersLargeTitles"] = .bool(true) }
        if let color = element.child("barTintColor") { let made = try self.color(color); if case .object = made { object["UIBarTintColor"] = made } }
        for key in ["titleTextAttributes", "largeTitleTextAttributes", "standardAppearance", "scrollEdgeAppearance", "compactAppearance"] where element.child(key) != nil { throw InterfaceUnsupported(detail: "\(key) di \(element.name)") }
    }

    static let systemItems = ["done": 0, "cancel": 1, "edit": 2, "save": 3, "add": 4, "flexibleSpace": 5, "fixedSpace": 6, "compose": 7, "reply": 8, "action": 9, "organize": 10, "bookmarks": 11, "search": 12, "refresh": 13, "stop": 14, "camera": 15, "trash": 16, "play": 17, "pause": 18, "rewind": 19,
                              "fastForward": 20, "undo": 21, "redo": 22, "close": 24]

    /// Le voci delle barre.
    func item(_ element: Element) throws -> NibObject {
        element.isUsed = true
        element.ignore("key")
        let object: NibObject
        switch element.name {
        case "navigationItem":
            object = NibObject("UINavigationItem")
            if let id = element.id { objects[id] = object }
            if let title = element["title"], !title.isEmpty {
                object["UITitle"] = localized(title, element, "title")
                object["UIAttributedTitle"] = .object(NibObject("NSAttributedString", [("NSString", object["UITitle"]!), ("NSAttributes", .dictionary([]))]))
            }
            if let prompt = element["prompt"] { object["UIPrompt"] = localized(prompt, element, "prompt") }
            func items(_ side: String) throws -> [NibObject] {
                if let one = element.child("\(side)BarButtonItem") { return [try item(one)] }
                return try (element.children.first { $0.attributes["key"] == "\(side)BarButtonItems" || $0.name == "\(side)BarButtonItems" }.map { $0.isUsed = true; $0.ignore("key"); return $0.children } ?? []).map(item)
            }
            let left = try items("left"), right = try items("right")
            if let first = left.first { object["UILeftBarButtonItem"] = .object(first) }
            if let first = right.first { object["UIRightBarButtonItem"] = .object(first) }
            if !left.isEmpty { object["UILeftBarButtonItems"] = .array(left) }
            object["UICenterItemGroups"] = .array([])
            if !right.isEmpty { object["UIRightBarButtonItems"] = .array(right) }
            if let back = element.child("backBarButtonItem") { object["UIBackBarButtonItem"] = .object(try item(back)) }
            if let title = element.child("titleView") { object["UITitleView"] = .object(try view(title)) }
            if element.bool("hidesBackButton") ?? false { object["UIHidesBackButton"] = .bool(true) }
            if element.bool("leftItemsSupplementBackButton") ?? false { object["UILeftItemsSupplementBackButton"] = .bool(true) }
            object["UILargeTitleDisplayMode"] = .integer(try Self.lookup(element, "largeTitleDisplayMode", ["automatic": 0, "always": 1, "never": 2]) ?? 0)
        case "barButtonItem":
            object = NibObject("UIBarButtonItem")
            if let id = element.id { objects[id] = object }
            let isEnabled = element.bool("enabled") ?? true, custom = element.child("customView")
            if let custom { object["UICustomView"] = .object(try view(custom)) }
            if isEnabled { object["UIEnabled"] = .bool(true) }
            if custom == nil {
                if let system = try Self.lookup(element, "systemItem", Self.systemItems) { object["UIIsSystemItem"] = .bool(true); if system != 0 { object["UISystemItem"] = .integer(system) }; if system == 5 || system == 6 { object["UIHidesSharedBG"] = .bool(true) } }
                object["UIStyle"] = .integer(try Self.lookup(element, "style", ["plain": 0, "bordered": 1, "done": 2]) ?? 1)
                if let title = element["title"], !title.isEmpty, element.attributes["systemItem"] == nil { object["UITitle"] = localized(title, element, "title") }
                if let width = element.number("width"), width != 0 { object["UIWidth"] = .float(Float(width)) }
                if let image = try image(element, "image") { object["UIImage"] = image }
                if let image = try image(element, "landscapeImage") { object["UILandscapeImagePhone"] = image }
            } else { element.ignore("style", "title", "width") }
            if let tint = element.child("tintColor") { let made = try color(tint); if case .object = made { object["UITintColor"] = made } }
            if element.child("menu") != nil || element["changesSelectionAsPrimaryAction"] != nil { throw InterfaceUnsupported(detail: "i menu delle barre") }
        case "tabBarItem":
            object = NibObject("UITabBarItem")
            if let id = element.id { objects[id] = object }
            if let system = try Self.lookup(element, "systemItem", ["more": 0, "favorites": 1, "featured": 2, "topRated": 3, "recents": 4, "contacts": 5, "history": 6, "bookmarks": 7, "search": 8, "downloads": 9, "mostRecent": 10, "mostViewed": 11]) { object["UISystemItem"] = .integer(system) }
            if element.bool("enabled") ?? true { object["UIEnabled"] = .bool(true) }
            if let title = element["title"], !title.isEmpty, element.attributes["systemItem"] == nil { object["UITitle"] = localized(title, element, "title") }
            if let badge = element["badgeValue"] { object["UIBadgeValue"] = localized(badge, element, "badgeValue") }
            if let image = try image(element, "image") { object["UIImage"] = image }
            if let image = try image(element, "selectedImage") { object["UISelectedTemplateImage"] = image }
            if let image = try image(element, "landscapeImage") { object["UILandscapeImagePhone"] = image }
        default: throw InterfaceUnsupported(detail: "la voce \(element.name)")
        }
        if let tag = element.integer("tag"), tag != 0 { object["UITag"] = .integer(tag) }
        swap(object, element)
        try extras(element, object)
        return object
    }
}
