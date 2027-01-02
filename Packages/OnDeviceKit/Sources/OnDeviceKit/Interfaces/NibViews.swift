import Foundation

/// Le viste di UIKit: ogni attributo dell'XML diventa la chiave che UIKit legge.
extension NibBuilder {
    static func lookup(_ element: Element, _ attribute: String, _ table: [String: Int]) throws -> Int? {
        guard let text = element[attribute] else { return nil }
        // Le prime versioni di Xcode scrivevano `TopLeft`.
        guard let value = table[text] ?? table[text.prefix(1).lowercased() + text.dropFirst()] else { throw InterfaceUnsupported(detail: "\(attribute)=\"\(text)\" di \(element.name)") }
        return value
    }

    static let contentModes = ["scaleToFill": 0, "scaleAspectFit": 1, "scaleAspectFill": 2, "redraw": 3, "center": 4, "top": 5, "bottom": 6, "left": 7, "right": 8, "topLeft": 9, "topRight": 10, "bottomLeft": 11, "bottomRight": 12]
    /// Le classi che nascono con priorità diverse da quelle di Interface Builder.
    private static let huggingTags: Set<String> = ["switch", "slider", "stepper", "progressView", "activityIndicatorView", "pageControl", "segmentedControl", "pickerView", "searchBar", "navigationBar", "toolbar", "tabBar"]
    static let viewTypes = ["view": "UIView", "label": "UILabel", "button": "UIButton", "imageView": "UIImageView", "textField": "UITextField", "textView": "UITextView", "switch": "UISwitch", "slider": "UISlider", "stepper": "UIStepper", "progressView": "UIProgressView",
                            "activityIndicatorView": "UIActivityIndicatorView", "pageControl": "UIPageControl", "segmentedControl": "UISegmentedControl", "datePicker": "UIDatePicker", "pickerView": "UIPickerView", "searchBar": "UISearchBar", "stackView": "UIStackView",
                            "scrollView": "UIScrollView", "visualEffectView": "UIVisualEffectView", "tableView": "UITableView", "collectionView": "UICollectionView", "tableViewCell": "UITableViewCell", "collectionViewCell": "UICollectionViewCell",
                            "collectionReusableView": "UICollectionReusableView", "navigationBar": "UINavigationBar", "toolbar": "UIToolbar", "tabBar": "UITabBar", "mapView": "MKMapView", "wkWebView": "WKWebView", "containerView": "UIView", "refreshControl": "UIRefreshControl",
                            "tableViewCellContentView": "UITableViewCellContentView", "collectionViewCellContentView": "UIView", "control": "UIControl",
                            "colorWell": "UIColorWell", "pasteControl": "UIPasteControl", "window": "UIWindow", "sceneKitView": "SCNView", "arscnView": "ARSCNView", "skView": "SKView", "arskView": "ARSKView", "mtkView": "MTKView", "glkView": "GLKView"]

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
        case "window": object["UIShouldNotAdaptToMaterials"] = .bool(true); object["UIResizesToFullScreen"] = .bool(true)
        case "sceneKitView", "arscnView", "skView", "arskView", "mtkView", "glkView": try drawing(element, object)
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
            case "range": let e = try child("range"); set(object, path, .object(NibObject("NSValue", [("NS.special", .integer(4)), ("NS.rangeval.length", number(e.integer("length") ?? 0)), ("NS.rangeval.location", number(e.integer("location") ?? 0))])))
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
        // Senza una misura Interface Builder ne mette una enorme, che i vincoli poi cambiano.
        let frame = try Self.frame(element) ?? [0, 0, 1000, 1000]
        object["UIBounds"] = .doubles([0, 0, frame[2], frame[3]])
        object["UICenter"] = .doubles([frame[0] + frame[2] / 2, frame[1] + frame[3] / 2])
        if let children = element.first("subviews")?.children, !children.isEmpty {
            let excluded = Self.excluded(element, "subviews"), made = try children.map { ($0, try view($0)) }.filter { !excluded.contains($0.0.attributes["id"] ?? "") }.map(\.1)
            if !made.isEmpty { object["UISubviews"] = .array(made, mutable: true) }
        }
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
        if element.bool("translatesAutoresizingMaskIntoConstraints") == false, !isFixed, !isOnlyAnOwner(element) { object["UIViewDoesNotTranslateAutoresizingMaskIntoConstraints"] = .bool(true) }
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
        if element.bool("layoutMarginsFollowReadableWidth") ?? false { object["UIViewLayoutMarginsFollowReadableWidth"] = .bool(true); if element.name == "tableView" { object["UICellLayoutMarginsFollowReadableWidth"] = .bool(true) } }
        if element.bool("adjustsImageSizeForAccessibilityContentSizeCategory") ?? false { object["UIAdjustsImageSizeForAccessibilityContentSizeCategory"] = .bool(true) }
        if element.bool("springLoaded") ?? false { object["UISpringLoaded"] = .bool(true) }
        if element.bool("insetsLayoutMarginsFromSafeArea") == false { object["UIViewInsetsLayoutMarginsFromSafeArea"] = .integer(0) }
        object["UIViewSemanticContentAttribute"] = .integer(try Self.lookup(element, "semanticContentAttribute", ["unspecified": 0, "playback": 1, "spatial": 2, "forceLeftToRight": 3, "forceRightToLeft": 4]) ?? 0)
        object["UIViewLargeContentStoredProperties"] = .null
        // Interface Builder salta l'anteprima ingrandita e l'aspetto.
        element.ignore("showsLargeContentViewer", "largeContentTitle", "largeContentImage", "scalesLargeContentImage", "appearanceType", "simulatedAppContext")
        element.first("gestureRecognizers")?.ignoreAll()
        for guide in element.children where guide.name == "viewLayoutGuide" || guide.name == "keyboardLayoutGuide" { guide.isUsed = true; if let id = guide.id, let key = guide.key { guides[id] = (element, key) } }
    }

    // MARK: Pile, effetti, barre

    /// Ha dei vincoli, ma nessuno dice dove sta: Interface Builder la lascia ferma.
    private func isOnlyAnOwner(_ element: Element) -> Bool {
        guard let id = element.attributes["id"], element.name == "view" && element.parent?.parent?.name != "stackView" || !(element.children.first { $0.name == "constraints" }?.children ?? []).isEmpty else { return false }
        var next: Element? = element
        while let view = next {
            for item in view.children.first(where: { $0.name == "constraints" })?.children ?? [] where item.attributes["firstItem"] == id || item.attributes["secondItem"] == id || (view === element && item.attributes["firstItem"] == nil) { return false }
            next = view.parent
        }
        return true
    }

    static func stackAxis(_ element: Element) throws -> Int? { try lookup(element, "axis", ["horizontal": 0, "vertical": 1]) }
    static func stackDistribution(_ element: Element) throws -> Int? { try lookup(element, "distribution", ["fill": 0, "fillEqually": 1, "fillProportionally": 2, "equalSpacing": 3, "equalCentering": 4]) }
    static func stackAlignment(_ element: Element) throws -> Int? { try lookup(element, "alignment", ["fill": 0, "leading": 1, "top": 1, "firstBaseline": 2, "center": 3, "trailing": 4, "bottom": 4, "lastBaseline": 5]) }

    private func stack(_ element: Element, _ object: NibObject) throws {
        if case .object(let list)? = object["UISubviews"] { object["UIStackViewArrangedSubviews"] = .array(list.values.dropFirst().compactMap { if case .object(let item) = $0.value { item } else { nil } }) }
        object["UIStackViewAxis"] = .integer(try Self.stackAxis(element) ?? 0)
        object["UIStackViewDistribution"] = .integer(try Self.stackDistribution(element) ?? 0)
        object["UIStackViewAlignment"] = .integer(try Self.stackAlignment(element) ?? 0)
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
        let isTranslucent = element.bool("translucent") ?? true
        object["UIBarTranslucence"] = .integer(isTranslucent ? 1 : 2)
        if element.name == "navigationBar", isTranslucent { object["UIOpaque"] = nil }
        if element.name == "navigationBar", element.bool("largeTitles") ?? false { object["UIBarPrefersLargeTitles"] = .bool(true) }
        if let color = element.child("barTintColor") { let made = try self.color(color); if case .object = made { object["UIBarTintColor"] = made } }
        for (key, name) in [("titleTextAttributes", "UITitleTextAttributes"), ("largeTitleTextAttributes", "UIBarLargeTitleTextAttributes")] { if let item = element.child(key) { object[name] = .dictionary(try barText(item)) } }
        for (key, name) in [("standardAppearance", "StandardAppearance"), ("scrollEdgeAppearance", "ScrollEdgeAppearance"), ("compactAppearance", "CompactAppearance"), ("compactScrollEdgeAppearance", "CompactScrollEdgeAppearance")] {
            guard let item = element.child(key) else { continue }
            object[(element.name == "navigationBar" ? "UINavigationBar" : element.name == "tabBar" ? "UITabBar" : "UIToolbar") + name] = .object(try appearance(item, element.name))
        }
        // La barra degli strumenti con un aspetto qualunque ha sempre anche quello normale.
        if element.name == "toolbar", object["UIToolbarStandardAppearance"] == nil, object.values.contains(where: { $0.key.hasSuffix("Appearance") }) { object["UIToolbarStandardAppearance"] = .object(try appearance(nil, element.name)) }
        if let image = try image(element, "backIndicatorImage") { object["UIBackIndicatorImage"] = image }
        guard element.name == "tabBar" else { return }
        if let image = try image(element, "selectionIndicatorImage") { object["UISelectionIndicatorImage"] = image }
        if let mode = try Self.lookup(element, "itemPositioning", ["automatic": 0, "fill": 1, "centered": 2]), mode != 0 { object["UITabBarItemPositioning"] = .integer(mode) }
        for (key, name) in [("itemWidth", "UITabBarItemWidth"), ("itemSpacing", "UITabBarItemSpacing")] { if let number = element.number(key), number != 0 { object[name] = .float(Float(number)) } }
        // Interface Builder lo chiede ma non lo scrive.
        element.child("unselectedItemTintColor")?.ignoreAll()
    }

    private func barText(_ element: Element) throws -> [(NibValue, NibValue)] {
        var made: [(NibValue, NibValue)] = []
        if let item = element.child("textColor"), case .object(let shade) = try color(item) { made.append((string("NSColor"), .object(shade))) }
        if let item = element.child("fontDescription") { made.append((string("NSFont"), try font(item))) }
        let offset = element.child("textShadowOffset")
        if let item = element.child("textShadowColor"), case .object(let shade) = try color(item) {
            made.append((string("NSShadow"), .object(NibObject("NSShadow", [("NSShadowHoriz", .double(offset?.number("horizontal") ?? 0)), ("NSShadowVert", .double(-(offset?.number("vertical") ?? 0))), ("NSShadowColor", .object(shade))]))))
        } else { offset?.ignoreAll() }
        return made
    }

    private func appearance(_ element: Element?, _ bar: String, isCopy: Bool = false) throws -> NibObject {
        func button(_ values: [(String, NibValue)]) -> NibValue { .object(NibObject("UIBarButtonItemAppearance", values)) }
        // Interface Builder non scrive sfondo, ombra e pulsanti: l'app compilata con Xcode non li ha.
        element?.ignore("backgroundImage", "shadowImage", "backgroundImageContentMode")
        for item in element?.children ?? [] where ["backgroundColor", "shadowColor", "backgroundEffect", "backgroundImage", "shadowImage", "background"].contains(item.attributes["key"]) || item.name == "barButtonItemAppearance" { item.ignoreAll() }
        // Nell'elenco degli oggetti c'è una seconda copia di ciò che è scritto.
        if let element, !isCopy {
            later.append { [unowned self] in
                add(try appearance(element, bar, isCopy: true))
                if element.children.contains(where: { $0.attributes["key"] == "buttonAppearance" }) { add(NibObject("UIBarButtonItemAppearance", [("DefaultStyle", .integer(0))])) }
            }
        }
        let type = bar == "navigationBar" ? "UINavigationBarAppearance" : bar == "tabBar" ? "UITabBarAppearance" : "UIToolbarAppearance", made = NibObject(type, [("Idiom", .integer(1)), ("Background.Style", .integer(1))])
        if bar == "tabBar" { for (index, key) in ["Stacked", "Inline", "CompactInline"].enumerated() { made[key] = .object(NibObject("UITabBarItemAppearance", [("DefaultStyle", .integer(index))])) }; return made }
        if bar == "navigationBar", let element {
            func title(_ key: String) throws -> NibValue? { try element.child(key).map { .object(NibObject("NSAttributedString", [("NSString", string(" ")), ("NSAttributes", .dictionary(try barText($0)))])) } }
            made["Title.InlineAttributes"] = try title("titleTextAttributes")
            if let offset = element.child("titlePositionAdjustment") { made["Title.InlineOffset"] = string("{\(Self.text(offset.number("horizontal") ?? 0)), \(Self.text(offset.number("vertical") ?? 0))}") }
            made["Title.LargeAttributes"] = try title("largeTitleTextAttributes")
        }
        made["PlainButtons"] = button([("DefaultStyle", .integer(0))])
        made["DoneButtons"] = button([("DefaultStyle", .integer(2))])
        if bar == "navigationBar" { made["BackButtons"] = button([("IsBackButton", .bool(true)), ("BackIndicator", .null), ("BackIndicatorTransitionMask", .null), ("CustomizedStyle", .integer(0))]) }
        return made
    }

    /// I menu dei pulsanti e delle barre.
    func menu(_ element: Element, inBar: Bool) throws -> NibObject {
        element.isUsed = true
        let id = element.id ?? "", object: NibObject, title = localized(element["title"] ?? "", element, "title")
        switch element.name {
        case "menu":
            object = NibObject("UIMenu", [("title", title), ("accessibilityIdentifier", .null), ("preferredDisplayMode", .integer(0)), ("identifier", string("com.apple.ib.menu.dynamic.\(id)")), ("options", .integer(0)), ("preferredElementSize", .integer(-1)), ("resolvedElementSize", .integer(-1))])
            object["children"] = .array(try (element.first("children")?.children ?? []).map { try menu($0, inBar: inBar) }, mutable: true)
            object["displayPreferences"] = .object(NibObject("UIMenuDisplayPreferences", [("maximumNumberOfTitleLines", .integer(.max))]))
        case "command":
            object = NibObject("UICommand", [("title", title), ("accessibilityIdentifier", .null), ("preferredDisplayMode", .integer(0))])
            if let text = element["discoverabilityTitle"] { object["discoverabilityTitle"] = localized(text, element, "discoverabilityTitle") }
            object["action"] = string(inBar ? ".unimplementedUICommandAction-\(id)" : "")
            if !inBar { object["propertyList"] = string("com.apple.command-tag.ib.\(id)") }
            if let state = try Self.lookup(element, "state", ["off": 0, "on": 1, "mixed": 2]), state != 0 { object["states"] = .integer(state) }
        default: throw InterfaceUnsupported(detail: "\(element.name) in un menu")
        }
        if !id.isEmpty { objects[id] = object }
        return object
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
            if let none = element.children.first(where: { $0.name == "nil" && $0.attributes["key"] == "title" }) { none.ignoreAll() }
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
            if let item = element.child("menu") { object["UIBarButtonMenu"] = .object(try menu(item, inBar: true)) }
            if element.bool("changesSelectionAsPrimaryAction") ?? false { object["UIBarButtonChangesSelectionAsPrimaryAction"] = .bool(true) }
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
