import Foundation

/// Trasforma storyboard e xib nei file che UIKit legge, senza Interface Builder.
struct InterfaceCompiler {
    typealias Element = InterfaceDocument.Element

    let document: InterfaceDocument
    let context: InterfaceContext

    init(_ data: Data, module: String, isLocalized: Bool, minOS: String) throws {
        document = try InterfaceDocument(data)
        context = InterfaceContext(document, module: module, isLocalized: isLocalized, minOS: minOS)
        let type = document.root["type"] ?? ""
        guard type.contains("CocoaTouch"), document.root["targetRuntime"] ?? "iOS.CocoaTouch" == "iOS.CocoaTouch" || document.root["targetRuntime"] == "iOS.CocoaTouch.iPad" else { throw InterfaceUnsupported(detail: "un'interfaccia che non è per iOS") }
        document.root.ignore("version", "toolsVersion", "propertyAccessControl", "useAutolayout", "useTraitCollections", "useSafeAreas", "colorMatched", "launchScreen", "customObjectInstantitationMethod", "systemVersion", "variant", "synchronizeWithiPhone")
        for name in ["device", "dependencies", "resources", "customFonts", "designables", "classes", "inferredMetricsTieBreakers", "simulatedMetricsContainer", "customization", "accessibilityOverrides"] { document.root.children.filter { $0.name == name }.forEach { $0.ignoreAll() } }
        document.root.ignoreDesign()
    }

    static func gesture(_ element: Element, _ builder: NibBuilder) throws -> NibObject {
        element.isUsed = true
        let types = ["tapGestureRecognizer": "UITap", "pinchGestureRecognizer": "UIPinch", "panGestureRecognizer": "UIPan", "swipeGestureRecognizer": "UISwipe", "pongPressGestureRecognizer": "UILongPress", "longPressGestureRecognizer": "UILongPress", "rotationGestureRecognizer": "UIRotation", "screenEdgePanGestureRecognizer": "UIScreenEdgePan"]
        guard let name = types[element.name] else { throw InterfaceUnsupported(detail: "l'oggetto \(element.name)") }
        let type = name + "GestureRecognizer", made = NibObject(type)
        made["UIGestureRecognizer.allowedTouchTypes"] = .integer(name == "UIScreenEdgePan" ? 11 : 15)
        made["UIGestureRecognizer.requiresExclusiveTouchType"] = .bool(true)
        for (key, target, normal) in [("cancelsTouchesInView", "UIGestureRecognizer.cancelsTouchesInView", true), ("delaysTouchesBegan", "UIGestureRecognizer.delaysTouchesBegan", false), ("delaysTouchesEnded", "UIGestureRecognizer.delaysTouchesEnded", true), ("enabled", "UIGestureRecognizer.disabled", true)] {
            if let value = element.bool(key), value != normal { made[target] = .bool(key == "enabled" ? !value : value) }
        }
        switch name {
        case "UITap", "UILongPress":
            let inner = NibObject("UITapRecognizer"), taps = element.integer("numberOfTapsRequired") ?? (name == "UITap" ? 1 : 0), touches = element.integer("numberOfTouchesRequired") ?? 1
            if name == "UILongPress" || taps != 1 { inner["UITapRecognizer.numberOfTapsRequired"] = .integer(taps) }
            if touches != 1 { inner["UITapRecognizer.numberOfTouchesRequired"] = .integer(touches) }
            made["\(type)._imp"] = .object(inner)
            if name == "UILongPress" {
                if touches != 1 { made["\(type).numberOfTouchesRequired"] = .integer(touches) }
                if let time = element.number("minimumPressDuration"), time != 0.5 { made["\(type).minimumPressDuration"] = .float(Float(time)) }
                if let space = element.number("allowableMovement"), space != 10 { made["\(type).allowableMovement"] = .float(Float(space)) }
            }
        case "UIPan", "UIScreenEdgePan":
            if let least = element.integer("minimumNumberOfTouches"), least != 1 { made["UIPanGestureRecognizer.minimumNumberOfTouches"] = .integer(least) }
            if let most = element.integer("maximumNumberOfTouches") { made["UIPanGestureRecognizer.maximumNumberOfTouches"] = .integer(most) }
            made["UIPanGestureRecognizer.allowedScrollTypesMask"] = .integer(0)
            if let edges = element.child("edges") { made["UIScreenEdgePanGestureRecognizer.edges"] = .integer(try builder.bits_(edges, ["top": 1, "left": 2, "bottom": 4, "right": 8])) }
        case "UISwipe":
            if let direction = try NibBuilder.lookup(element, "direction", ["right": 1, "left": 2, "up": 4, "down": 8]) { made["\(type).direction"] = .integer(direction) }
            if let touches = element.integer("numberOfTouchesRequired"), touches != 1 { made["\(type).numberOfTouchesRequired"] = .integer(touches) }
        default: break
        }
        if let id = element.id { builder.objects[id] = made }
        return made
    }

    /// Le viste, i gesti e gli oggetti scritti direttamente nel documento o in una scena.
    static func object(_ element: Element, _ builder: NibBuilder) throws -> NibObject {
        if NibBuilder.viewTypes[element.name] != nil { return try builder.view(element) }
        if element.name == "customObject" {
            element.isUsed = true
            let made = NibObject("UICustomObject")
            if let id = element.id { builder.objects[id] = made }
            builder.swap(made, element)
            try builder.extras(element, made)
            return made
        }
        if ["barButtonItem", "navigationItem", "tabBarItem"].contains(element.name) { return try builder.item(element) }
        return try gesture(element, builder)
    }

    func xib() throws -> Data {
        guard let items = document.root.first("objects")?.children else { throw InterfaceUnsupported(detail: "un file senza oggetti") }
        let builder = NibBuilder(context)
        var roots: [Element] = []
        for item in items where item.name != "placeholder" { builder.add(top: try Self.object(item, builder)); roots.append(item) }
        for item in items where item.name == "placeholder" { item.isUsed = true; item.ignore("placeholderIdentifier", "id", "customClass", "customModule", "customModuleProvider", "sceneMemberID"); roots.append(item) }
        try builder.finish(roots)
        let data = try builder.write()
        try check(document.root)
        return data
    }

    /// Una cartella `.storyboardc`: un file per ogni schermata, aperto solo quando serve.
    func storyboard() throws -> [(name: String, data: Data)] {
        let files = try StoryboardCompiler(document, context).files()
        try check(document.root)
        return files
    }

    /// Ciò che serve solo a disegnare in Interface Builder.
    private static let designOnly: Set<String> = ["ambiguous", "misplaced", "verifyAmbiguity", "fixedFrame", "sceneMemberID", "customModuleProvider", "userLabel", "horizontalHuggingPriority", "verticalHuggingPriority", "placeholderIntrinsicWidth", "placeholderIntrinsicHeight", "id"]

    private func check(_ element: Element) throws {
        let forgotten = element.forgotten(ignoring: Self.designOnly)
        if let first = forgotten.first { throw InterfaceUnsupported(detail: first + (forgotten.count > 1 ? " e altre \(forgotten.count - 1) cose" : "")) }
    }
}
