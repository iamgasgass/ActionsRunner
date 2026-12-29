import Foundation

/// Vincoli, collegamenti e variazioni: si scrivono quando tutti gli oggetti esistono.
extension NibBuilder {
    private static let sides = ["left": 1, "right": 2, "top": 3, "bottom": 4, "leading": 5, "trailing": 6, "width": 7, "height": 8, "centerX": 9, "centerY": 10, "baseline": 11, "lastBaseline": 11, "firstBaseline": 12, "leftMargin": 13, "rightMargin": 14, "topMargin": 15, "bottomMargin": 16,
                                "leadingMargin": 17, "trailingMargin": 18, "centerXWithinMargins": 19, "centerYWithinMargins": 20]
    /// Lo stesso lato per i sistemi che non conoscono i margini.
    private static func plain(_ side: Int) -> Int { side < 12 ? side : side == 12 ? 11 : side < 19 ? side - 12 : side - 10 }

    private static let margins = [13: -8.0, 14: 8, 15: -8, 16: 8, 17: -8, 18: 8]

    /// Tutto ciò che sta dentro a un elemento, un livello alla volta.
    func finish(_ roots: [Element]) throws {
        var queue = roots, order: [Element] = []
        while !queue.isEmpty {
            let element = queue.removeFirst()
            order.append(element)
            queue += Self.children(element)
        }
        for element in order where element.children.contains(where: { $0.name == "variation" }) {
            var root = element
            while let parent = root.parent, !roots.contains(where: { $0 === root }) { root = parent }
            guard let object = element.attributes["id"].flatMap({ objects[$0] }), let top = root.attributes["id"].flatMap({ objects[$0] }) else { throw InterfaceUnsupported(detail: "una variazione di \(element.name)") }
            variations.append((object, element, top))
        }
        for element in order {
            if let object = element.attributes["id"].flatMap({ objects[$0] }) { add(object) }
            for guide in element.children where guide.name == "viewLayoutGuide" { add(NibObject("UILayoutGuide", [("UILayoutGuideOwningView", .null), ("UILayoutGuideIdentifier", string("")), ("UILayoutGuideOwningViewIsLocked", .bool(false)), ("UILayoutGuideShouldBeArchived", .bool(false)), ("UILayoutGuideAllowsNegativeDimensions", .bool(false))])) }
            guard let list = element.first("constraints")?.all("constraint"), !list.isEmpty, let owner = element.attributes["id"].flatMap({ objects[$0] }) else { continue }
            let made = try list.compactMap { try constraint($0, owner: owner) }
            if !made.isEmpty { owner["UIViewAutolayoutConstraints"] = .array(made, mutable: true) }
            for item in made { add(item) }
        }
        var links: [[(name: String, link: NibObject)]] = [[], [], []]
        for element in order { try connect(element, &links) }
        // Prima gli elenchi, poi gli outlet, poi le azioni, ognuno in ordine di nome.
        connections += links.flatMap { group in group.enumerated().sorted { ($0.element.name, $0.offset) < ($1.element.name, $1.offset) }.map(\.element.link) }
    }

    static func children(_ element: Element) -> [Element] {
        var found = element.first("subviews")?.children ?? []
        for key in ["contentView", "tableHeaderView", "tableFooterView", "customView", "titleView", "backgroundView", "selectedBackgroundView", "accessoryView", "editingAccessoryView", "collectionViewLayout"] { if let item = element.children.first(where: { $0.attributes["key"] == key }) { found.append(item) } }
        for name in ["items", "prototypes", "cells"] { found += element.children.first { $0.name == name }?.children ?? [] }
        for section in element.children.first(where: { $0.name == "sections" })?.children ?? [] { found += section.children.first { $0.name == "cells" }?.children ?? [] }
        found += element.children.filter { ["barButtonItem", "navigationItem"].contains($0.name) }
        return found
    }

    private func layoutItem(_ id: String) throws -> NibObject {
        if let object = objects[id] { return object }
        guard let (owner, key) = guides[id], let view = owner.attributes["id"].flatMap({ objects[$0] }) else { throw InterfaceUnsupported(detail: "un vincolo con \(id), che non c'è") }
        guard key == "safeArea" else { throw InterfaceUnsupported(detail: "i vincoli con l'area \(key)") }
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
            let parts = text.split(separator: ":").compactMap { Double($0) }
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
            let old = constant + (Self.margins[first] ?? 0) - (second.flatMap { Self.margins[$0] } ?? 0)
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
    func connect(_ element: Element, _ links: inout [[(name: String, link: NibObject)]]) throws {
        guard let items = element.first("connections")?.children, !items.isEmpty else { return }
        guard let source = element.attributes["id"].flatMap({ objects[$0] }) else { throw InterfaceUnsupported(detail: "un collegamento da \(element.name)") }
        var lists: [(name: String, appends: Bool, type: String, items: [NibObject])] = []
        for item in items where item.name != "segue" {
            item.isUsed = true
            item.ignore("id")
            guard let id = item["destination"], let target = objects[id] else { throw InterfaceUnsupported(detail: "un collegamento a un oggetto che non c'è") }
            switch item.name {
            case "outlet":
                let name = item["property"] ?? ""
                links[1].append((name, NibObject("UIRuntimeOutletConnection", [("UILabel", string(name)), ("UISource", .object(source)), ("UIDestination", .object(target))])))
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
            for item in element.all("variation") {
                guard let traits = try Self.traits(item["key"] ?? "") else { throw InterfaceUnsupported(detail: "una variazione \(item.attributes["key"] ?? "")") }
                if let description = item.child("fontDescription") { add("font", traits, try font(description)) }
                if let isHidden = item.bool("hidden") { add("hidden", traits, number(isHidden ? 1 : 0)) }
            }
            let any = NibObject("UITraitCollection"), storages = try records.map { path, items in
                let normal: NibValue
                switch path {
                case "font": guard let value = object["UIFont"] else { throw InterfaceUnsupported(detail: "una variazione del carattere") }; normal = value
                default: if case .bool(true)? = object["UIHidden"] { normal = number(1) } else { normal = number(0) }
                }
                return NibObject("_UIAttributeTraitStorage", [("UIObject", .object(object)), ("UIKeyPath", string(path)), ("UIRecords", .array((items + [(.object(any), normal)]).map { NibObject("_UIAttributeTraitStorageRecord", [("UITraitCollection", $0.0), ("UIValue", $0.1)]) }, mutable: true))])
            }
            guard !storages.isEmpty else { continue }
            if let index = lists.firstIndex(where: { $0.root === root }) { lists[index].storages += storages; lists[index].owners.append(object) } else { lists.append((root, storages, [object])) }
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
