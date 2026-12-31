import Foundation

/// Uno storyboard diventa un file per ogni schermata e uno per la sua vista: UIKit li apre solo quando servono.
final class StoryboardCompiler {
    typealias Element = InterfaceDocument.Element

    static let types = ["viewController": "UIViewController", "navigationController": "UINavigationController", "tabBarController": "UITabBarController", "tableViewController": "UITableViewController", "collectionViewController": "UICollectionViewController", "splitViewController": "UISplitViewController",
                        "pageViewController": "UIPageViewController", "avPlayerViewController": "AVPlayerViewController", "hostingController": "UIViewController", "glkViewController": "GLKViewController", "viewControllerPlaceholder": "UIStoryboardViewControllerPlaceholder"]
    static let presentations = ["automatic": -2, "none": -1, "fullScreen": 0, "pageSheet": 1, "formSheet": 2, "currentContext": 3, "custom": 4, "overFullScreen": 5, "overCurrentContext": 6, "popover": 7, "blurOverFullScreen": 8]
    static let transitions = ["coverVertical": 0, "flipHorizontal": 1, "crossDissolve": 2, "partialCurl": 3]

    /// Una schermata e gli oggetti che le stanno accanto.
    private final class Scene {
        let element: Element, controller: Element, others: [Element], view: Element?
        /// Ciò che finisce nel file della vista e ciò che resta fuori.
        let inside: Set<String>, outside: Set<String>
        let segues: [Element]
        /// Gli oggetti di fuori che servono alla vista, con il nome che hanno lì dentro.
        var externals: [(name: String, id: String)] = []
        /// La crea una funzione dell'app, `@IBSegueAction`.
        var isMadeByApp = false

        init?(_ element: Element) {
            let objects = element.children.first { $0.name == "objects" }?.children ?? []
            guard let controller = objects.first(where: { StoryboardCompiler.types[$0.name] != nil }) else { return nil }
            self.element = element; self.controller = controller
            view = controller.children.first { $0.attributes["key"] == "view" }
            others = objects.filter { $0 !== controller && $0.name != "placeholder" && $0.name != "exit" }
            let parts = [view, controller.children.first { $0.attributes["key"] == "refreshControl" }].compactMap { $0 } + (controller.children.first { $0.name == "layoutGuides" }?.children ?? [])
            func ids(_ element: Element) -> [String] { StoryboardCompiler.all(element).compactMap { $0.attributes["id"] } }
            let inside = Set(parts.flatMap(ids))
            self.inside = inside
            let all = objects.flatMap(StoryboardCompiler.all)
            segues = all.flatMap { $0.name == "connections" ? $0.children.filter { $0.name == "segue" && $0.attributes["kind"] != "relationship" } : [] }.enumerated()
                .sorted { ($0.element.parent?.parent === controller ? 0 : 1, $0.offset) < ($1.element.parent?.parent === controller ? 0 : 1, $1.offset) }.map(\.element)
            outside = Set(all.compactMap { $0.name == "exit" || $0.name == "placeholder" ? nil : $0.attributes["id"] }).subtracting(inside).union(segues.compactMap { $0.attributes["id"] })
        }
        var id: String { controller.attributes["id"] ?? "" }
        var isPlaceholder: Bool { controller.name == "viewControllerPlaceholder" }
        /// Il nome con cui l'app chiede la schermata, o quello che le dà Interface Builder.
        var name: String { controller.attributes["storyboardIdentifier"] ?? "\(isPlaceholder ? "UIViewController" : controller.name == "hostingController" ? "UIHostingController" : StoryboardCompiler.types[controller.name]!)-\(id)" }
        var viewName: String? { view.map { "\(id)-view-\($0.attributes["id"] ?? "")" } }
        var responders: [String] { element.children.first { $0.name == "objects" }?.children.filter { $0.name == "placeholder" }.compactMap { $0.attributes["id"] } ?? [] }
    }

    private let context: InterfaceContext, scenes: [Scene], initial: String?
    private var known: [String: Scene] = [:]

    init(_ document: InterfaceDocument, _ context: InterfaceContext) throws {
        self.context = context
        initial = document.root["initialViewController"]
        var scenes: [Scene] = []
        for element in document.root.first("scenes")?.all("scene") ?? [] {
            element.ignore("sceneID")
            element.children.filter { $0.name == "point" }.forEach { $0.ignoreAll() }
            _ = element.first("objects")
            if let scene = Scene(element) { scenes.append(scene) } else { element.ignoreAll() }
        }
        self.scenes = scenes
        for scene in scenes { known[scene.id] = scene }
        for segue in scenes.flatMap(\.segues) where segue.attributes["destinationCreationSelector"] != nil { segue.attributes["destination"].flatMap { known[$0] }?.isMadeByApp = true }
    }

    fileprivate static func all(_ element: Element) -> [Element] { [element] + element.children.flatMap(all) }

    private func children(_ scene: Scene) throws -> [(scene: Scene, role: String)] {
        try (scene.controller.first("connections")?.children ?? []).filter { $0.attributes["kind"] == "relationship" }.map { item in
            item.isUsed = true
            item.ignore("kind", "id")
            guard let id = item["destination"], let target = known[id] else { throw InterfaceUnsupported(detail: "una schermata che non c'è") }
            return (target, item["relationship"] ?? "")
        }
    }

    func files() throws -> [(name: String, data: Data)] {
        // Le schermate a cui non si arriva in nessun modo si lasciano fuori, come fa Xcode.
        var entries: [Scene] = [], contained: [Scene] = [], queue = scenes.filter { $0.id == initial || $0.controller.attributes["storyboardIdentifier"] != nil }
        func open(_ scene: Scene) throws {
            guard !contained.contains(where: { $0 === scene }) else { return }
            contained.append(scene)
            queue += scene.segues.compactMap { $0.attributes["destination"].flatMap { known[$0] } }
            for child in try children(scene) { try open(child.scene) }
        }
        while !queue.isEmpty {
            let scene = queue.removeFirst()
            guard !entries.contains(where: { $0 === scene }) else { continue }
            entries.append(scene)
            try open(scene)
        }
        var files: [(name: String, data: Data)] = [], references: [String: [String: String]] = [:]
        for scene in scenes {
            guard contained.contains(where: { $0 === scene }) else { scene.element.ignoreAll(); continue }
            for item in scene.controller.children where item.attributes["key"]?.hasPrefix("simulated") ?? false || item.attributes["key"] == "freeformSize" { item.ignoreAll() }
            if let name = scene.viewName { files.append((name + ".nib", try view(of: scene))) }
            if scene.isPlaceholder {
                var target: [String: String] = [:]
                for (key, name) in [("storyboardName", "UIReferencedStoryboardName"), ("referencedIdentifier", "UIReferencedControllerIdentifier"), ("bundleIdentifier", "UIReferencedBundleIdentifier")] { target[name] = scene.controller[key] }
                references[scene.name] = target
            }
        }
        for scene in scenes where entries.contains(where: { $0 === scene }) { files.append((scene.name + ".nib", try nib(scene))) }
        var info: [String: Any] = ["UIStoryboardVersion": 1, "UIViewControllerIdentifiersToNibNames": Dictionary(entries.map { ($0.name, $0.name) }) { first, _ in first }]
        if let first = initial.flatMap({ known[$0] }) { info["UIStoryboardDesignatedEntryPointIdentifier"] = first.name }
        if !references.isEmpty { info["UIViewControllerIdentifiersToExternalStoryboardReferences"] = references }
        files.append(("Info.plist", try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)))
        return files
    }

    // MARK: Il file della vista

    private func view(of scene: Scene) throws -> Data {
        guard let element = scene.view else { return Data() }
        let builder = NibBuilder(context), controller = scene.controller
        for id in scene.responders { builder.objects[id] = builder.objects["-2"] }
        builder.outside = { id in scene.outside.contains(id) ? NibObject("NSObject") : nil }
        let made = try builder.view(element)
        _ = element.key
        builder.add(top: made)
        var roots = [element]
        if let item = controller.child("refreshControl") {
            let refresh = try builder.view(item)
            made["UIRefreshControl"] = .object(refresh)
            roots.append(item)
        }
        let supports = Self.supports(controller, made, builder)
        try builder.finish(roots, outer: Self.all(controller).filter { !scene.inside.contains($0.attributes["id"] ?? "") } + scene.others.flatMap(Self.all), segues: scene.segues)
        if !supports.isEmpty {
            var list = supports
            if case .object(let old)? = made["UIViewAutolayoutConstraints"] { list += old.values.compactMap { if case .object(let item) = $0.value { item } else { nil } } }
            made["UIViewAutolayoutConstraints"] = .array(list, mutable: true)
        }
        builder.connections.append(builder.outlet("view", builder.objects["-1"]!, made))
        if let rows = builder.rows {
            builder.add(top: rows)
            // Per primo, come Xcode: appena la tabella riceve la sua origine dei dati ne chiede sezioni e titoli.
            builder.connections.insert(builder.outlet("staticDataSource", builder.objects["-1"]!, rows), at: 0)
        }
        scene.externals = builder.externals.map { ($0.name, $0.id) }
        return try builder.write()
    }

    /// Le guide in alto e in basso, com'erano prima dell'area sicura.
    private static func supports(_ controller: Element, _ view: NibObject, _ builder: NibBuilder) -> [NibObject] {
        var made: [NibObject] = [], views: [NibObject] = []
        func link(_ first: NibObject, _ side: Int, _ second: NibObject?) -> NibObject {
            let made = NibObject("NSLayoutConstraint", [("NSFirstItem", .object(first)), ("NSFirstAttributeV2", .integer(side)), ("NSFirstAttribute", .integer(side))])
            if let second { made["NSSecondItem"] = .object(second); made["NSSecondAttributeV2"] = .integer(side); made["NSSecondAttribute"] = .integer(side) }
            made["NSShouldBeArchived"] = .bool(true)
            return made
        }
        for item in controller.first("layoutGuides")?.all("viewControllerLayoutGuide") ?? [] {
            let isTop = item["type"] == "top", guide = NibObject("_UILayoutGuide", [("UIDeepDrawRect", .bool(true)), ("UIOpaque", .bool(true)), ("UIHidden", .bool(true)), ("UIAutoresizeSubviews", .bool(true)), ("UIViewDoesNotTranslateAutoresizingMaskIntoConstraints", .bool(true))])
            let width = NibObject("_UILayoutSupportConstraint", [("NSFirstItem", .object(guide)), ("NSFirstAttributeV2", .integer(7)), ("NSFirstAttribute", .integer(7)), ("NSShouldBeArchived", .bool(true)), ("NSPriority", .integer(999))])
            let links = isTop ? [link(guide, 5, view), link(guide, 3, view), link(guide, 8, nil)] : [link(guide, 5, view), link(guide, 8, nil), link(view, 4, guide)]
            guide["UIViewAutolayoutConstraints"] = .array([width], mutable: true)
            guide["UIViewSemanticContentAttribute"] = .integer(0)
            guide["UIViewLargeContentStoredProperties"] = .null
            guide["_UILayoutGuideIdentifier"] = builder.string(isTop ? "_UIViewControllerTop" : "_UIViewControllerBottom")
            guide["_UILayoutGuideConstraintsToRemove"] = .array(links)
            if let id = item.id { builder.objects[id] = guide }
            builder.add(guide)
            made += links
            views.append(guide)
        }
        guard !views.isEmpty else { return [] }
        if case .object(let old)? = view["UISubviews"] { views = old.values.compactMap { if case .object(let item) = $0.value { item } else { nil } } + views }
        view["UISubviews"] = .array(views, mutable: true)
        return made
    }

    // MARK: Il file della schermata

    private func nib(_ scene: Scene) throws -> Data {
        let builder = NibBuilder(context)
        var included: [Scene] = []
        let made = try controller(scene, parent: nil, builder, &included)
        builder.add(top: made)
        builder.connections.append(builder.outlet("sceneViewController", builder.objects["-1"]!, made))
        try builder.finish(included.map(\.controller) + included.flatMap(\.others), skipping: included.reduce(into: Set()) { $0.formUnion($1.inside) }, segues: included.flatMap(\.segues))
        return try builder.write()
    }

    private func controller(_ scene: Scene, parent: NibObject?, _ builder: NibBuilder, _ included: inout [Scene]) throws -> NibObject {
        guard !included.contains(where: { $0 === scene }) else { throw InterfaceUnsupported(detail: "una schermata dentro a se stessa") }
        included.append(scene)
        let element = scene.controller, type = Self.types[element.name]!, made = NibObject(type), holder = builder.proxy("UIStoryboardPlaceholder")
        element.isUsed = true
        element.ignore("modalInPresentation")
        builder.objects[scene.id] = made
        for id in scene.responders { builder.objects[id] = builder.objects["-2"] }
        for item in scene.element.children.first(where: { $0.name == "objects" })?.children ?? [] where item.name == "placeholder" || item.name == "exit" { item.ignoreAll() }
        builder.add(top: holder)
        if let parent { made["UIParentViewController"] = .object(parent) }
        guard !scene.isPlaceholder else {
            made["UIStoryboardIdentifier"] = builder.string(scene.name)
            element.ignore("storyboardName", "referencedIdentifier", "bundleIdentifier", "storyboardIdentifier", "title")
            element.children.forEach { $0.ignoreAll() }
            return made
        }
        builder.connections.append(builder.outlet("storyboard", made, holder))
        if let title = element["title"] { made["UITitle"] = builder.localized(title, element, "title") }
        for (key, name) in [("tabBarItem", "UITabBarItem"), ("navigationItem", "UINavigationItem")] { if let item = element.child(key) { made[name] = .object(try builder.item(item)) } }
        // Un oggetto accanto alla schermata vive quanto lei.
        let others = try scene.others.map { try InterfaceCompiler.object($0, builder) }
        for item in others { builder.add(top: item) }
        if !others.isEmpty { made["UITopLevelObjectsToKeepAliveFromStoryboard"] = .array(others) }
        let templates = try scene.segues.map { segue in
            let template = try self.template(segue, builder)
            if let id = segue.id { builder.objects[id] = template }
            builder.add(template)
            builder.connections.append(builder.outlet("viewController", template, made))
            return template
        }
        if !templates.isEmpty { made["UIStoryboardSegueTemplates"] = .array(templates) }
        if let name = scene.viewName {
            made["UIExternalObjectsTableForViewLoading"] = .dictionary(try scene.externals.map { item in
                guard let object = builder.objects[item.id] else { throw InterfaceUnsupported(detail: "un collegamento con \(item.id), che non c'è") }
                return (builder.string(item.name), .object(object))
            })
            made["UINibName"] = builder.string(name)
        }
        try settings(element, made, builder)
        try contain(scene, made, builder, &included)
        // La prima schermata e quelle con un nome le può creare anche l'app, con una classe sua.
        let custom = context.className(element), isOpen = scene.id == initial || element.attributes["storyboardIdentifier"] != nil || scene.isMadeByApp
        if isOpen || custom != nil && custom != type {
            made.type = "UIClassSwapper"
            made["UIClassName"] = builder.string(custom ?? type)
            made["UIOriginalClassName"] = builder.string(type)
        }
        try builder.extras(element, made)
        return made
    }

    private func settings(_ element: Element, _ made: NibObject, _ builder: NibBuilder) throws {
        if let id = element["storyboardIdentifier"] {
            made["UIStoryboardIdentifier"] = builder.string(id)
            if element.bool("useStoryboardIdentifierAsRestorationIdentifier") ?? false { made["UIRestorationIdentifier"] = builder.string(id) }
        } else { element.ignore("useStoryboardIdentifierAsRestorationIdentifier") }
        if let id = element["restorationIdentifier"] { made["UIRestorationIdentifier"] = builder.string(id) }
        if let style = try NibBuilder.lookup(element, "modalTransitionStyle", Self.transitions), style != 0 { made["UIModalTransitionStyle"] = .integer(style) }
        if let style = try NibBuilder.lookup(element, "modalPresentationStyle", Self.presentations), style != -2 { made["UIModalPresentationStyle"] = .integer(style) }
        for (key, name) in [("hidesBottomBarWhenPushed", "UIHidesBottomBarWhenPushed"), ("definesPresentationContext", "UIDefinesPresentationContext"), ("providesPresentationContextTransitionStyle", "UIProvidesPresentationContextTransitionStyle")] where element.bool(key) ?? false { made[name] = .bool(true) }
        if element.bool("extendedLayoutIncludesOpaqueBars") ?? false { made["UIKeyExtendedLayoutIncludesOpaqueBars"] = .integer(1) }
        if let edges = element.child("edgesForExtendedLayout") { made["UIKeyEdgesForExtendedLayout"] = .integer(try builder.bits_(edges, ["top": 1, "left": 2, "bottom": 4, "right": 8])) }
        if element.bool("automaticallyAdjustsScrollViewInsets") == false { made["UIKeyAutomaticallyAdjustsScrollViewInsets"] = .integer(0) }
        element.child("preferredContentSize")?.ignoreAll()
        if let size = element.child("contentSizeForViewInPopover") { size.ignore("type"); made["UIPreferredContentSize"] = .doubles([size.number("width") ?? 0, size.number("height") ?? 0]) }
        if let items = element.first("toolbarItems")?.children, !items.isEmpty { made["UIToolbarItems"] = .array(try items.map(builder.item)) }
        switch element.name {
        case "tableViewController", "collectionViewController": if element.bool("clearsSelectionOnViewWillAppear") == false { made["UIClearsSelectionOnViewWillAppear"] = .bool(false) }
        case "pageViewController":
            if element.bool("autoresizesArchivedViewToFullSize") == false { made["UIAutoresizesArchivedViewToFullSize"] = .bool(false) }
            made["UITransitionStyle"] = .integer(try NibBuilder.lookup(element, "transitionStyle", ["pageCurl": 0, "scroll": 1]) ?? 0)
            made["UINavigationOrientation"] = .integer(try NibBuilder.lookup(element, "navigationOrientation", ["horizontal": 0, "vertical": 1]) ?? 0)
            made["UISpineLocation"] = .integer(try NibBuilder.lookup(element, "spineLocation", ["none": 0, "min": 1, "mid": 2, "max": 3]) ?? 0)
            if element.bool("doubleSided") ?? false { made["UIDoubleSided"] = .bool(true) }
            made["UIPageSpacing"] = .integer(element.integer("pageSpacing") ?? 0)
        case "avPlayerViewController":
            made["AVShowsPlaybackControls"] = .bool(element.bool("showsPlaybackControls") ?? true)
            made["AVVideoLayerGravity"] = builder.string(element["videoGravity"] ?? "AVLayerVideoGravityResizeAspect")
        default: break
        }
    }

    // MARK: Schermate dentro ad altre

    private func contain(_ scene: Scene, _ made: NibObject, _ builder: NibBuilder, _ included: inout [Scene]) throws {
        let element = scene.controller
        var children = try children(scene)
        switch element.name {
        case "navigationController":
            let inner = try children.map { (scene: $0.scene, object: try controller($0.scene, parent: made, builder, &included)) }
            if !inner.isEmpty { for key in ["UIChildViewControllers", "UIViewControllers"] { made[key] = .array(inner.map(\.object), mutable: true) } }
            if let item = element.child("navigationBar") {
                let bar = try builder.view(item)
                try Self.place(bar, item, isWide: false)
                bar["UIAutoresizingMask"] = .integer(2)
                bar["UIIsLocked"] = .bool(true)
                bar["UIDelegate"] = .object(made)
                let items = inner.map { child in
                    let item: NibObject
                    if case .object(let known)? = child.object["UINavigationItem"] { item = known } else {
                        item = NibObject("UINavigationItem", [("UILargeTitleDisplayMode", .integer(0))])
                        if !child.scene.isPlaceholder { child.object["UINavigationItem"] = .object(item) }
                    }
                    item["UINavigationBar"] = .object(bar)
                    return item
                }
                if !items.isEmpty { bar["UIItems"] = .array(items, mutable: true) }
                made["UINavigationBar"] = .object(bar)
            }
            if let item = element.child("toolbar") {
                let bar = try builder.view(item)
                try Self.place(bar, item, isWide: true)
                bar["UIAutoresizingMask"] = .integer(10)
                if bar["UIItems"] == nil { bar["UIItems"] = .array([]) }
                made["UIToolbar"] = .object(bar)
            }
            if element.bool("navigationBarHidden") ?? false { made["UINavigationBarHidden"] = .bool(true) }
            if element.bool("toolbarHidden") == false { made["UIToolbarShown"] = .bool(true) }
            for (key, name) in [("hidesBarsWhenKeyboardAppears", "CondensesBarsWhenKeyboardAppears"), ("hidesBarsOnSwipe", "CondensesBarsOnSwipe"), ("hidesBarsWhenVerticallyCompact", "HidesBarsWhenVerticallyCompact"), ("hidesBarsOnTap", "HidesBarsOnTap")] where element.bool(key) ?? false {
                made["UINavigationController" + name] = .bool(true)
            }
        case "tabBarController":
            let inner = try children.map { (scene: $0.scene, object: try controller($0.scene, parent: made, builder, &included)) }
            for child in inner where !child.scene.isPlaceholder && child.object["UITabBarItem"] == nil { child.object["UITabBarItem"] = .object(NibObject("UITabBarItem", [("UIEnabled", .bool(true)), ("UISpringLoaded", .bool(true))])) }
            if let item = element.child("tabBar") {
                let bar = try builder.view(item)
                try Self.place(bar, item, isWide: false)
                bar["UIAutoresizingMask"] = .integer(10)
                bar["UIDelegate"] = .object(made)
                let items = try inner.compactMap { child in
                    if case .object(let item)? = child.object["UITabBarItem"] { return item }
                    // Il segnaposto di una schermata di un altro storyboard può avere la sua voce.
                    return child.scene.isPlaceholder ? try child.scene.controller.children.first { $0.attributes["key"] == "tabBarItem" }.map(builder.item) : nil
                }
                if !items.isEmpty { bar["UIItems"] = .array(items) }
                // Con una schermata di un altro storyboard le voci si conoscono solo quando l'app la apre.
                if items.count == inner.count { made["UITabBar"] = .object(bar) }
            }
            if !inner.isEmpty { for key in ["UIChildViewControllers", "UICustomizableViewControllers", "UIViewControllers"] { made[key] = .array(inner.map(\.object), mutable: true) } }
        case "splitViewController":
            let order = ["masterViewController", "supplementaryViewController", "detailViewController"], isTriple = element.bool("allowTripleColumnStyle") ?? false, isDouble = element.bool("allowDoubleColumnStyle") ?? false
            if let style = try NibBuilder.lookup(element, "style", ["unspecified": 0, "doubleColumn": 1, "tripleColumn": 2]), style != 0, isDouble || isTriple { made["UISplitViewControllerStyle"] = .integer(style) }
            children.sort { (order.firstIndex(of: $0.role) ?? 3) < (order.firstIndex(of: $1.role) ?? 3) }
            let inner = try children.map { (role: $0.role, object: try controller($0.scene, parent: $0.role == "compactViewController" ? nil : made, builder, &included)) }
            let columns = inner.filter { $0.role != "compactViewController" }
            if !columns.isEmpty { made["UIChildViewControllers"] = .array(columns.map(\.object), mutable: true) }
            if let compact = inner.first(where: { $0.role == "compactViewController" }) { made["UISplitViewControllerCompactColumnVC"] = .object(compact.object) }
            made["UISplitViewControllerPrimaryEdge"] = .integer(try NibBuilder.lookup(element, "primaryEdge", ["leading": 0, "trailing": 1]) ?? 0)
            if let mode = try NibBuilder.lookup(element, "preferredDisplayMode", ["automatic": 0, "secondaryOnly": 1, "beside": 2, "over": 3, "primaryHidden": 0, "oneBesideSecondary": 0, "allVisible": 0, "oneOverSecondary": 0, "primaryOverlay": 0, "twoBesideSecondary": 0, "twoOverSecondary": 0, "twoDisplaceSecondary": 0]), mode != 0 { made["UISplitViewControllerPreferredDisplayMode"] = .integer(mode) }
            if let style = try NibBuilder.lookup(element, "behavior", ["Tile": 0, "tile": 0, "overlay": 2, "displace": 3]), style != 0 { made["UISplitViewControllerPreferredSplitBehavior"] = .integer(style) }
            if element.bool("presentsWithGesture") == false { made["UISplitViewControllerPresentsWithGesture"] = .bool(false) }
            if let style = try NibBuilder.lookup(element, "primaryBackgroundStyle", ["none": 0, "sidebar": 1]), style != 0 { made["UISplitViewControllerPrimaryBackgroundStyle"] = .integer(style) }
            // Interface Builder non li scrive.
            element.ignore("displayModeButtonVisibility", "primaryColumnWidth")
        default: guard children.isEmpty else { throw InterfaceUnsupported(detail: "le schermate dentro a \(element.name)") }
        }
    }

    /// Le barre dei contenitori: conta solo l'altezza a cui stanno.
    private static func place(_ bar: NibObject, _ element: Element, isWide: Bool) throws {
        let frame = try element.child("frame").map(NibBuilder.rect) ?? [0, 0, 0, 0], width = isWide ? frame[2] : 0
        bar["UIBounds"] = .doubles([0, 0, width, 54])
        bar["UICenter"] = .doubles([isWide ? frame[0] + width / 2 : 0, frame[1] + 27])
    }

    // MARK: Passaggi

    private func template(_ element: Element, _ builder: NibBuilder) throws -> NibObject {
        element.isUsed = true
        let kind = element["kind"] ?? "", made = NibObject("")
        if let id = element["identifier"] { made["UIIdentifier"] = builder.string(id) }
        if let name = context.className(element) { made["UISegueClassName"] = builder.string(name) }
        let target = element["destination"].flatMap { known[$0] }
        guard target != nil || kind == "unwind" else { throw InterfaceUnsupported(detail: "un passaggio a una schermata che non c'è") }
        made["UIDestinationViewControllerIdentifier"] = target.map { builder.string($0.name) } ?? .null
        if element.bool("animates") == false { made["UIAnimates"] = .bool(false) }
        if let style = try NibBuilder.lookup(element, "modalPresentationStyle", Self.presentations) { made["UIModalPresentationStyle"] = .integer(style == -1 ? 0 : style) }
        if let style = try NibBuilder.lookup(element, "modalTransitionStyle", Self.transitions) { made["UIModalTransitionStyle"] = .integer(style) }
        if let name = element["destinationCreationSelector"] { made["UICustomPrepareForChildViewControllersSegueName"] = builder.string(name) }
        element.ignore("trigger", "splitViewControllerTargetIndex", "popoverAnchorView", "popoverAnchorBarButtonItem")
        switch kind {
        case "show": made.type = "UIStoryboardShowSegueTemplate"; made["UIActionName"] = builder.string("showViewController:sender:")
        case "showDetail": made.type = "UIStoryboardShowSegueTemplate"; made["UIActionName"] = builder.string("showDetailViewController:sender:")
        case "presentation": made.type = "UIStoryboardPresentationSegueTemplate"
        case "popoverPresentation":
            made.type = "UIStoryboardPopoverPresentationSegueTemplate"
            made["UIPermittedArrowDirections"] = .integer(try element.child("popoverArrowDirection").map { try builder.bits_($0, ["up": 1, "down": 2, "left": 4, "right": 8]) } ?? 15)
            for name in ["UIPassthroughViews", "UIAnchorBarButtonItem", "UIAnchorView"] { made[name] = .null }
        case "embed": made.type = "UIStoryboardEmbedSegueTemplate"; made["UIPerformOnViewLoad"] = .bool(true); made["UIContainerView"] = .null
        case "unwind": made.type = "UIStoryboardUnwindSegueTemplate"; made["UIAction"] = builder.string(element["unwindAction"] ?? "")
        case "custom": made.type = "UIStoryboardSegueTemplate"
        case "push", "replace": made.type = "UIStoryboardPushSegueTemplate"; made["UIDestinationContainmentContext"] = .integer(0); made["UISplitViewControllerIndex"] = .integer(0)
        case "modal": made.type = "UIStoryboardModalSegueTemplate"
        default: throw InterfaceUnsupported(detail: "un passaggio \(kind)")
        }
        return made
    }
}
