import Foundation

/// Vincoli, collegamenti e variazioni: si scrivono quando tutti gli oggetti esistono.
extension NibBuilder {
    private static let sides = ["left": 1, "right": 2, "top": 3, "bottom": 4, "leading": 5, "trailing": 6, "width": 7, "height": 8, "centerX": 9, "centerY": 10, "baseline": 11, "lastBaseline": 11, "firstBaseline": 12, "leftMargin": 13, "rightMargin": 14, "topMargin": 15, "bottomMargin": 16,
                                "leadingMargin": 17, "trailingMargin": 18, "centerXWithinMargins": 19, "centerYWithinMargins": 20]
    /// Lo stesso lato per i sistemi che non conoscono i margini.
    private static func plain(_ side: Int) -> Int { side < 12 ? side : side == 12 ? 11 : side < 19 ? side - 12 : side - 10 }

    private static let margins = [13: -8.0, 14: 8, 15: -8, 16: 8, 17: -8, 18: 8]

    /// Tutto ciò che sta dentro a un elemento, un livello alla volta.
    /// `outer`: gli elementi di altri file collegati a ciò che sta qui; `skipping`: gli oggetti che stanno in altri file.
    func finish(_ roots: [Element], outer: [Element] = [], skipping: Set<String> = [], segues: [Element] = []) throws {
        var queue = roots, order: [Element] = []
        while !queue.isEmpty {
            let element = queue.removeFirst()
            order.append(element)
            queue += Self.children(element)
        }
        for element in order {
            if let object = element.attributes["id"].flatMap({ objects[$0] }) { add(object) }
            // La vista principale ha sempre l'area sicura.
            let isMain = outside != nil && roots.contains { $0 === element } && ["view", "collectionReusableView"].contains(element.name)
            let areas = element.children.filter { $0.name == "viewLayoutGuide" }.map { $0.attributes["key"] ?? "" }
            for area in areas.isEmpty && isMain ? ["safeArea"] : areas {
                let guide = NibObject(area == "keyboard" ? "UIKeyboardLayoutGuide" : "UILayoutGuide", [("UILayoutGuideOwningView", .null), ("UILayoutGuideIdentifier", string("")), ("UILayoutGuideOwningViewIsLocked", .bool(false)), ("UILayoutGuideShouldBeArchived", .bool(false)), ("UILayoutGuideAllowsNegativeDimensions", .bool(false))])
                if area == "keyboard" { guide["UIKeyboardLayoutGuideFollowsUndocked"] = .bool(false) }
                add(guide)
            }
            guard let list = element.first("constraints")?.all("constraint"), !list.isEmpty, let owner = element.attributes["id"].flatMap({ oldCells[$0] ?? objects[$0] }) else { continue }
            // Quelli esclusi si creano lo stesso: servono alle variazioni.
            let excluded = Self.excluded(element, "constraints"), made = try list.compactMap { item in try constraint(item, owner: owner).flatMap { made in
                add(made)
                return excluded.contains(item.attributes["id"] ?? "") ? nil : made
            } }
            if !made.isEmpty { owner["UIViewAutolayoutConstraints"] = .array(made, mutable: true) }
        }
        for element in order.flatMap({ [$0] + ($0.children.first { $0.name == "constraints" }?.children ?? []) }) where element.children.contains(where: { $0.name == "variation" }) {
            var root = element
            while let parent = root.parent, !roots.contains(where: { $0 === root }) { root = parent }
            guard let object = element.attributes["id"].flatMap({ objects[$0] }), let top = root.attributes["id"].flatMap({ objects[$0] }) else { throw InterfaceUnsupported(detail: "una variazione di \(element.name)") }
            variations.append((object, element, top))
        }
        var links: [[(name: String, link: NibObject)]] = [[], [], []]
        for work in later { try work() }
        later = []
        for element in order { try connect(element, &links) { !skipping.contains($0) } }
        let own = Set(objects.keys).subtracting(externals.map(\.id))
        for element in outer where element.children.contains(where: { $0.name == "connections" }) { try connect(element, &links, where: own.contains) }
        for segue in segues {
            for (key, name) in [("popoverAnchorView", "anchorView"), ("popoverAnchorBarButtonItem", "anchorBarButtonItem")] {
                guard let id = segue[key], own.contains(id), !skipping.contains(id), let target = objects[id], let source = segue.id.flatMap(find) else { continue }
                links[1].append((name, outlet(name, source, target)))
            }
        }
        // Prima gli elenchi, poi gli outlet, poi le azioni, ognuno in ordine di nome.
        func type(_ link: NibObject) -> String { if case .object(let source)? = link["UISource"] { source.type } else { "" } }
        connections += links[0...1].flatMap { group in group.enumerated().sorted { ($0.element.name, $0.offset) < ($1.element.name, $1.offset) }.map(\.element.link) }
        connections += links[2].enumerated().sorted { ($0.element.name, type($0.element.link), $0.offset) < ($1.element.name, type($1.element.link), $1.offset) }.map(\.element.link)
    }

    /// Ciò che di solito non c'è, ma compare con più spazio.
    static func excluded(_ element: Element, _ key: String) -> Set<String> {
        guard let mask = element.children.first(where: { $0.name == "variation" && $0.attributes["key"] == "default" })?.children.first(where: { $0.attributes["key"] == key }) else { return [] }
        return Set(mask.children.filter { $0.name == "exclude" }.compactMap { $0.attributes["reference"] })
    }

    static func children(_ element: Element) -> [Element] {
        // La vista di una schermata sta in un altro file.
        if StoryboardCompiler.types[element.name] != nil { return element.children.filter { ["navigationItem", "tabBarItem", "navigationBar", "toolbar", "tabBar"].contains($0.name) } + (element.children.first { $0.name == "toolbarItems" }?.children ?? []) }
        var found = element.first("subviews")?.children ?? []
        for key in ["contentView", "tableHeaderView", "tableFooterView", "customView", "titleView", "collectionViewLayout"] { if let item = element.children.first(where: { $0.attributes["key"] == key }) { found.append(item) } }
        found += element.children.filter { $0.name == "items" || $0.name == "children" }.flatMap(\.children)
        found += element.children.filter { $0.name == "menu" && element.name != "menu" }
        let sections = element.children.first { $0.name == "sections" }?.children ?? []
        found += sections + sections.flatMap { $0.children.first { $0.name == "cells" }?.children ?? [] }
        found += element.children.filter { ["barButtonItem", "navigationItem"].contains($0.name) }
        return found
    }

    private func layoutItem(_ id: String) throws -> NibObject {
        if let object = oldCells[id] ?? objects[id] { return object }
        guard let (owner, key) = guides[id], let view = owner.attributes["id"].flatMap({ objects[$0] }) else { throw InterfaceUnsupported(detail: "un vincolo con \(id), che non c'è") }
        switch key {
        case "safeArea": break
        case "contentLayoutGuide", "frameLayoutGuide", "keyboard":
            let name = key == "keyboard" ? "UIViewKeyboardLayoutGuide" : "UIScrollView-\(key)"
            let guide = NibObject(key == "contentLayoutGuide" ? "_UIScrollViewLayoutGuide" : "UILayoutGuide", [("UILayoutGuideOwningView", .object(view)), ("UILayoutGuideIdentifier", string(name)), ("UILayoutGuideOwningViewIsLocked", .bool(true)), ("UILayoutGuideShouldBeArchived", .bool(false)), ("UILayoutGuideAllowsNegativeDimensions", .bool(false))])
            guide["UILayoutGuideSystemConstraints"] = key == "keyboard" ? .null : .array([("minX", 1), ("minY", 3), ("width", 7), ("height", 8)].prefix(key == "contentLayoutGuide" ? 2 : 4).map { side, value in
                NibObject("NSLayoutConstraint", [("NSFirstItem", .object(guide)), ("NSFirstAttributeV2", .integer(value)), ("NSFirstAttribute", .integer(value)), ("NSSecondItem", .object(view)), ("NSSecondAttributeV2", .integer(value)), ("NSSecondAttribute", .integer(value)),
                                                 ("NSShouldBeArchived", .bool(false)), ("NSLayoutIdentifier", string("\(name)-\(side)"))])
            })
            objects[id] = guide
            return guide
        default: throw InterfaceUnsupported(detail: "i vincoli con l'area \(key)")
        }
        let name = "UIViewSafeAreaLayoutGuide", guide = NibObject("UILayoutGuide", [("UILayoutGuideOwningView", .object(view)), ("UILayoutGuideIdentifier", string(name)), ("UILayoutGuideOwningViewIsLocked", .bool(true)), ("UILayoutGuideShouldBeArchived", .bool(true)), ("UILayoutGuideAllowsNegativeDimensions", .bool(true))])
        guide["UILayoutGuideSystemConstraints"] = .array([("top", 3, true), ("left", 1, true), ("bottom", 4, false), ("right", 2, false)].map { side, value, first in
            NibObject("NSLayoutConstraint", [("NSFirstItem", .object(first ? guide : view)), ("NSFirstAttributeV2", .integer(value)), ("NSFirstAttribute", .integer(value)), ("NSSecondItem", .object(first ? view : guide)), ("NSSecondAttributeV2", .integer(value)), ("NSSecondAttribute", .integer(value)),
                                             ("NSShouldBeArchived", .bool(false)), ("NSLayoutIdentifier", string("\(name)-\(side)"))])
        })
        objects[id] = guide
        var guides: [NibObject] = []
        if case .object(let list)? = view["UIViewLayoutGuides"] { guides = list.values.compactMap { if case .object(let item) = $0.value { item } else { nil } } }
        view["UIViewLayoutGuides"] = .array(guides + [guide], mutable: true)
        return guide
    }

    private func constraint(_ element: Element, owner: NibObject) throws -> NibObject? {
        func side(_ key: String) throws -> Int? {
            guard let name = element[key] else { return nil }
            guard let side = Self.sides[name] else { throw InterfaceUnsupported(detail: "un vincolo su \(name)") }
            return side
        }
        guard let first = try side("firstAttribute") else { throw InterfaceUnsupported(detail: "un vincolo senza lato") }
        let made = NibObject("NSLayoutConstraint")
        if let id = element.id { objects[id] = made }
        let firstItem = try element["firstItem"].map(layoutItem) ?? owner, second = try side("secondAttribute"), secondItem = try element["secondItem"].map(layoutItem)
        // Un vincolo solo per Interface Builder, da togliere quando si compila.
        if element.bool("placeholder") ?? false { element.ignore("relation", "priority", "constant", "multiplier", "symbolic", "identifier", "placeholderIntrinsicWidth"); return nil }
        made["NSFirstItem"] = .object(firstItem)
        made["NSFirstAttributeV2"] = .integer(first)
        made["NSFirstAttribute"] = .integer(Self.plain(first))
        if let relation = try Self.lookup(element, "relation", ["lessThanOrEqual": -1, "equal": 0, "greaterThanOrEqual": 1]), relation != 0 { made["NSRelation"] = .integer(relation) }
        if let text = element["multiplier"] {
            let parts = text.split(whereSeparator: { ":/".contains($0) }).compactMap { Double($0) }
            guard let top = parts.first, parts.count < 3, parts.last != 0 else { throw InterfaceUnsupported(detail: "il rapporto \(text)") }
            let ratio = parts.count == 2 ? Double(Float(top) / Float(parts[1])) : top
            if ratio != 1 { made["NSMultiplier"] = .double(ratio) }
        }
        if let secondItem, let second {
            made["NSSecondItem"] = .object(secondItem)
            made["NSSecondAttributeV2"] = .integer(second)
            made["NSSecondAttribute"] = .integer(Self.plain(second))
        }
        let constant = element.number("constant") ?? 0
        if element.bool("symbolic") ?? false { made["NSSymbolicConstant"] = string("NSSpace") } else {
            if constant != 0 { made["NSConstantV2"] = .double(constant) }
            // Senza i margini, i loro 8 punti vanno nella costante.
            func margin(_ side: Int?, _ item: NibObject?) -> Double { item?.type.hasSuffix("LayoutGuide") ?? true ? 0 : side.flatMap { Self.margins[$0] } ?? 0 }
            let old = constant + margin(first, firstItem) - margin(second, secondItem)
            if old != 0 { made["NSConstant"] = .double(old) }
        }
        made["NSShouldBeArchived"] = .bool(true)
        if let priority = element.number("priority"), priority != 1000 { made["NSPriority"] = .integer(Int(priority)) }
        if let name = element["identifier"] { made["NSLayoutIdentifier"] = string(name) }
        return made
    }

    private static let events = ["touchDown": 1, "touchDownRepeat": 2, "touchDragInside": 4, "touchDragOutside": 8, "touchDragEnter": 16, "touchDragExit": 32, "touchUpInside": 64, "touchUpOutside": 128, "touchCancel": 256, "valueChanged": 4096, "primaryActionTriggered": 8192, "menuActionTriggered": 16384,
                                 "editingDidBegin": 1 << 16, "editingChanged": 1 << 17, "editingDidEnd": 1 << 18, "editingDidEndOnExit": 1 << 19]

    /// Elenchi, outlet e azioni, in quest'ordine.
    func connect(_ element: Element, _ links: inout [[(name: String, link: NibObject)]], where isHere: (String) -> Bool = { _ in true }) throws {
        let items = element.all("connections").flatMap(\.children).filter { $0.name == "segue" || isHere($0.attributes["destination"] ?? "") }
        guard !items.isEmpty else { return }
        for item in items where item.name == "segue" && item.attributes["kind"] != "relationship" && StoryboardCompiler.types[element.name] == nil && element.attributes["id"].map(isHere) ?? false {
            guard let source = element.attributes["id"].flatMap(find), let template = item.id.flatMap(find) else { throw InterfaceUnsupported(detail: "un passaggio da \(element.name)") }
            switch element.name {
            case "containerView": links[1].append(("containerView", outlet("containerView", template, source)))
            case "tableViewCell", "collectionViewCell":
                let name = item["trigger"] == "accessoryAction" ? "accessoryActionSegueTemplate" : "selectionSegueTemplate"
                links[1].append((name, outlet(name, source, template)))
            default:
                let made = NibObject("UIRuntimeEventConnection", [("UILabel", string("perform:")), ("UISource", .object(source)), ("UIDestination", .object(template))])
                if Self.viewTypes[element.name] != nil { made["UIEventMask"] = .integer(["button": 64, "textField": 262144][element.name] ?? 4096) }
                links[2].append(((made["UIEventMask"] == nil ? "0" : "1") + "perform:", made))
            }
        }
        guard items.contains(where: { $0.name != "segue" }) else { return }
        guard let source = element.attributes["id"].flatMap(find) else { throw InterfaceUnsupported(detail: "un collegamento da \(element.name)") }
        var lists: [(name: String, appends: Bool, type: String, items: [NibObject])] = []
        for item in items where item.name != "segue" {
            item.isUsed = true
            item.ignore("id")
            guard let id = item["destination"], let target = find(id) else { throw InterfaceUnsupported(detail: "un collegamento a un oggetto che non c'è") }
            switch item.name {
            case "outlet":
                let name = item["property"] ?? ""
                if items.contains(where: { $0 !== item && $0.isUsed && $0.name == "outlet" && $0.attributes["property"] == name }) { continue }
                links[1].append((name, outlet(name, source, target)))
            case "outletCollection":
                let name = item["property"] ?? ""
                if let index = lists.firstIndex(where: { $0.name == name }) { lists[index].items.append(target) } else { lists.append((name, item.bool("appends") ?? false, item["collectionClass"] ?? "NSArray", [target])) }
                item.ignore("appends", "collectionClass")
            case "action":
                let made = NibObject("UIRuntimeEventConnection", [("UILabel", string(item["selector"] ?? "")), ("UISource", .object(source)), ("UIDestination", .object(target))])
                if let mask = try Self.lookup(item, "eventType", Self.events) { made["UIEventMask"] = .integer(mask) }
                // Le azioni senza evento, quelle dei gesti e delle voci delle barre, vengono prima.
                links[2].append(((made["UIEventMask"] == nil ? "0" : "1") + (item["selector"] ?? ""), made))
            default: throw InterfaceUnsupported(detail: "il collegamento \(item.name)")
            }
        }
        for list in lists {
            links[0].append((list.name, NibObject("UIRuntimeOutletCollectionConnection", [("UILabel", string(list.name)), ("UISource", .object(source)), ("UIDestination", .array(list.items, mutable: true)), ("runtimeCollectionClassName", string(list.type)), ("addsContentToExistingCollection", .bool(list.appends))])))
        }
    }

    /// I valori diversi secondo lo spazio disponibile: su iPad, in orizzontale…
    func traitStorages() throws -> [NibObject] {
        var lists: [(root: NibObject, storages: [NibObject], owners: [NibObject])] = []
        for (object, element, root) in variations {
            var records: [(path: String, items: [(NibValue, NibValue)])] = []
            func add(_ path: String, _ traits: NibValue, _ value: NibValue) { if let index = records.firstIndex(where: { $0.path == path }) { records[index].items.append((traits, value)) } else { records.append((path, [(traits, value)])) } }
            let changes = element.all("variation"), any = NibObject("UITraitCollection")
            // Gli attributi che Interface Builder fa variare: gli altri li salta.
            for item in changes where item["key"] != "default" {
                guard let traits = try Self.traits(item["key"] ?? "") else { throw InterfaceUnsupported(detail: "una variazione \(item.attributes["key"] ?? "")") }
                if element.name == "constraint" {
                    if let constant = item.number("constant") { add("encodedConstant", traits, .object(NibObject("_NSLayoutConstraintConstant", [("UISymbolicConstant", .null), ("UINumericConstant", .double(constant))]))) }
                    continue
                }
                for key in ["backgroundColor", "tintColor", "textColor"] { if let shade = item.child(key) { add(key, traits, try color(shade)) } }
                if let description = item.child("fontDescription") { add("font", traits, try font(description)) }
                if let isHidden = item.bool("hidden") { add("hidden", traits, number(isHidden ? 1 : 0)) }
                if let picture = try image(item, "image") { add("image", traits, picture) }
                if let margins = item.child("layoutMargins") { add("layoutMargins", traits, value(insets: insets(margins))) }
                if element.name == "stackView" {
                    if let value = try Self.stackAlignment(item) { add("alignment", traits, number(value)) }
                    if let value = try Self.stackAxis(item) { add("axis", traits, number(value)) }
                    if let value = try Self.stackDistribution(item) { add("distribution", traits, number(value)) }
                    if let space = item.number("spacing") { add("spacing", traits, double(space)) }
                }
                for part in item.children where part.name != "mask" && !part.isUsed { part.ignoreAll() }
                item.ignore("alpha", "numberOfLines", "text", "textAlignment", "minimumLineSpacing", "minimumInteritemSpacing", "title", "placeholder")
            }
            var storages: [NibObject] = [], owners = [object]
            // Le viste e i vincoli che ci sono solo in certi spazi.
            for (key, path) in [("subviews", "traitStorageSubviews"), ("constraints", "traitStorageConstraints")] where changes.contains(where: { $0.children.contains { $0.name == "mask" && $0.attributes["key"] == key } }) {
                func set(_ list: [NibObject], _ type: String = "NSSet") -> NibValue { .object(NibObject(type, list.enumerated().map { ("NS.object.\($0.offset)", .object($0.element)) })) }
                func record(_ traits: NibValue, _ item: Element?) throws -> NibObject {
                    let mask = item?.child(key)
                    func objects(_ name: String) throws -> [NibObject] { try (mask?.all(name) ?? []).map { part in guard let id = part["reference"], let found = self.objects[id] else { throw InterfaceUnsupported(detail: "una variazione di un oggetto che non c'è") }; return found } }
                    return NibObject("_UIRelationshipTraitStorageRecord", [("UITraitCollection", traits), ("UIAddedObjects", set(try objects("include"))), ("UIRemovedObjects", set(try objects("exclude")))])
                }
                var records = [try record(.object(any), changes.first { $0.attributes["key"] == "default" })]
                for item in changes where item.attributes["key"] != "default" && item.children.contains(where: { $0.attributes["key"] == key }) { records.append(try record(try Self.traits(item["key"] ?? "") ?? .null, item)) }
                let all = (element.children.first { $0.name == key }?.children ?? []).compactMap { $0.attributes["id"].flatMap { objects[$0] } }
                if key == "subviews" { owners += all }
                storages.append(NibObject("_UIRelationshipTraitStorage", [("UIObject", .object(object)), ("UIKeyPath", string(path)), ("UIRecords", .array(records, mutable: true)), ("UIRelationshipCandidates", set(key == "subviews" ? all : all.reversed(), "NSOrderedSet"))]))
            }
            storages += try records.map { path, items in
                let names = ["font": "UIFont", "backgroundColor": "UIBackgroundColor", "tintColor": "UITintColor", "textColor": "UITextColor", "image": "UIImage"]
                let normal: NibValue = switch path {
                case "hidden": if case .bool(true)? = object["UIHidden"] { number(1) } else { number(0) }
                case "encodedConstant": .object(NibObject("_NSLayoutConstraintConstant", [("UISymbolicConstant", object["NSSymbolicConstant"] ?? .null), ("UINumericConstant", .double(element.number("constant") ?? 0))]))
                case "layoutMargins": value(insets: element.child("layoutMargins").map(insets) ?? [0, 0, 0, 0])
                case "alignment": number(try Self.stackAlignment(element) ?? 0)
                case "axis": number(try Self.stackAxis(element) ?? 0)
                case "distribution": number(try Self.stackDistribution(element) ?? 0)
                case "spacing": double(element.number("spacing") ?? 0)
                default: names[path].flatMap { object[$0] } ?? .null
                }
                return NibObject("_UIAttributeTraitStorage", [("UIObject", .object(object)), ("UIKeyPath", string(path)), ("UIRecords", .array((items + [(.object(any), normal)]).map { NibObject("_UIAttributeTraitStorageRecord", [("UITraitCollection", $0.0), ("UIValue", $0.1)]) }, mutable: true))])
            }
            guard !storages.isEmpty else { continue }
            if let index = lists.firstIndex(where: { $0.root === root }) { lists[index].storages += storages; for owner in owners where !lists[index].owners.contains(where: { $0 === owner }) { lists[index].owners.append(owner) } } else { lists.append((root, storages, owners)) }
        }
        return lists.map { list in
            NibObject("_UITraitStorageList", [("UITopLevelObject", .object(list.root)), ("UITraitStorages", .array(list.storages)), ("UIDescendants", .object(NibObject("NSSet", list.owners.enumerated().map { ("NS.object.\($0.offset)", .object($0.element)) })))])
        }
    }

    private static func traits(_ key: String) throws -> NibValue? {
        let made = NibObject("UITraitCollection")
        for part in key.split(separator: "-") {
            switch part {
            case "widthClass=compact": made["UITraitCollectionBuiltinTrait-_UITraitNameHorizontalSizeClass"] = .integer(1)
            case "widthClass=regular": made["UITraitCollectionBuiltinTrait-_UITraitNameHorizontalSizeClass"] = .integer(2)
            case "heightClass=compact": made["UITraitCollectionBuiltinTrait-_UITraitNameVerticalSizeClass"] = .integer(1)
            case "heightClass=regular": made["UITraitCollectionBuiltinTrait-_UITraitNameVerticalSizeClass"] = .integer(2)
            default: return nil
            }
        }
        return made.values.isEmpty ? nil : .object(made)
    }
}
