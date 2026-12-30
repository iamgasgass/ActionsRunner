import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// Un modello Core Data come lo salva Xcode (`contents` dentro a `.xcdatamodel`).
struct DataModel {
    /// Un elemento dell'XML.
    final class Element {
        let name: String
        let attributes: [String: String]
        fileprivate(set) var children: [Element] = []
        init(_ name: String, _ attributes: [String: String]) { self.name = name; self.attributes = attributes }

        subscript(_ key: String) -> String? { attributes[key].flatMap { $0.isEmpty ? nil : $0 } }
        func isTrue(_ key: String) -> Bool { attributes[key] == "YES" }
        func all(_ name: String) -> [Element] { children.filter { $0.name == name } }
        var userInfo: [String: String] {
            Dictionary(all("userInfo").flatMap { $0.all("entry") }.compactMap { entry in entry["key"].map { ($0, entry.attributes["value"] ?? "") } }, uniquingKeysWith: { $1 })
        }
    }

    /// Il nome del file senza estensione.
    let name: String
    /// Il nome del modello, uguale per tutte le sue versioni.
    var modelName: String
    let root: Element
    var entities: [Element] { root.all("entity") }

    static let attributeTypes: Set<String> = ["Integer 16", "Integer 32", "Integer 64", "Decimal", "Double", "Float", "String", "Boolean", "Date", "Binary", "Transformable", "UUID", "URI"]
    private static let known: [String: Set<String>] = [
        "model": ["entity", "configuration", "fetchRequest", "elements"],
        "entity": ["attribute", "relationship", "fetchedProperty", "fetchIndex", "uniquenessConstraints", "compoundIndexes", "userInfo"],
        "attribute": ["userInfo"], "relationship": ["userInfo"], "fetchedProperty": ["fetchRequest", "userInfo"], "configuration": ["memberEntity"], "fetchIndex": ["fetchIndexElement"],
        "uniquenessConstraints": ["uniquenessConstraint"], "uniquenessConstraint": ["constraint"], "compoundIndexes": ["compoundIndex"], "compoundIndex": ["index"], "userInfo": ["entry"], "elements": ["element"],
    ]

    /// Lancia un errore se il modello contiene qualcosa che qui non si sa tradurre: meglio saperlo che perderlo.
    init(_ url: URL) throws {
        name = url.deletingPathExtension().lastPathComponent
        modelName = name
        guard AssetName.isPlainName(name), let data = try? Data(contentsOf: url.appendingPathComponent("contents")), data.count < 32 << 20 else {
            throw OnDeviceError("\(url.lastPathComponent): il modello non è leggibile.")
        }
        let reader = Reader(), parser = XMLParser(data: data)
        parser.delegate = reader
        guard parser.parse(), reader.isComplete, let root = reader.root, root.name == "model" else { throw OnDeviceError("\(url.lastPathComponent): il modello non è valido.") }
        self.root = root
        try check(root)
    }

    private func check(_ element: Element) throws {
        for child in element.children {
            guard Self.known[element.name, default: []].contains(child.name) else { throw OnDeviceError("\(name): <\(child.name)> non è supportato sul dispositivo.") }
            try check(child)
        }
        switch element.name {
        case "entity":
            guard let name = element["name"], Self.isIdentifier(name) else { throw OnDeviceError("\(self.name): un'entità non ha un nome valido.") }
        case "attribute":
            let type = element["attributeType"] ?? ""
            guard let name = element["name"], Self.isIdentifier(name), Self.attributeTypes.contains(type) else { throw OnDeviceError("\(self.name): l'attributo \(element["name"] ?? "?") è di un tipo non supportato (\(type)).") }
        case "relationship", "fetchedProperty":
            guard let name = element["name"], Self.isIdentifier(name) else { throw OnDeviceError("\(self.name): una relazione non ha un nome valido.") }
        case "fetchIndexElement":
            guard element["property"] != nil, element["expression"] == nil else { throw OnDeviceError("\(name): gli indici su espressioni non sono supportati.") }
        default: break
        }
    }

    /// I nomi finiscono nel codice generato.
    static func isIdentifier(_ text: String) -> Bool {
        guard let first = text.first, first.isLetter || first == "_" else { return false }
        return text.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var root: Element?
        private var stack: [Element] = []
        var isComplete: Bool { stack.isEmpty }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
            let element = Element(name, attributes)
            if let parent = stack.last { parent.children.append(element) } else { root = element }
            stack.append(element)
            if stack.count > 32 { parser.abortParsing() }
        }
        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) { stack.removeLast() }
    }

    // MARK: Versioni

    /// Le versioni di un `.xcdatamodeld` (o l'unica di un `.xcdatamodel`) e il nome di quella in uso.
    static func versions(of url: URL) throws -> (models: [DataModel], current: DataModel) {
        guard url.pathExtension.lowercased() == "xcdatamodeld" else {
            let model = try DataModel(url)
            return ([model], model)
        }
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).filter { $0.lowercased().hasSuffix(".xcdatamodel") }.sorted()
        let models = try names.map { file in
            var model = try DataModel(url.appendingPathComponent(file))
            model.modelName = url.deletingPathExtension().lastPathComponent
            return model
        }
        let note = (try? Data(contentsOf: url.appendingPathComponent(".xccurrentversion"))).flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
        let wanted = (note?["_XCCurrentVersionName"] as? String).map { ($0 as NSString).deletingPathExtension }
        guard let current = models.first(where: { $0.name == wanted }) ?? models.last else { throw OnDeviceError("\(url.lastPathComponent) non contiene alcun modello.") }
        return (models, current)
    }

    // MARK: Classi

    /// La classe scritta nel modello, senza il modulo; nil per `NSManagedObject`.
    static func className(_ entity: Element) -> String? {
        guard let name = entity["representedClassName"], name != "NSManagedObject" else { return nil }
        return name.split(separator: ".").last.map(String.init)
    }

    /// Il nome con cui Core Data cerca la classe mentre l'app è in esecuzione.
    static func runtimeClassName(_ entity: Element, module: String) -> String {
        guard let name = entity["representedClassName"] else { return "NSManagedObject" }
        return name.hasPrefix(".") ? module + name : name
    }

    /// Il codice Swift che Xcode genera per le entità con "Class Definition" o "Category/Extension".
    func generatedSource() throws -> String? {
        var out = "", classes: [String: String] = [:]
        for entity in entities { classes[entity["name"] ?? ""] = Self.className(entity) ?? "NSManagedObject" }
        for entity in entities {
            guard let kind = entity["codeGenerationType"], kind == "class" || kind == "category", let type = Self.className(entity), let name = entity["name"] else { continue }
            guard Self.isIdentifier(type) else { throw OnDeviceError("\(self.name): \(type) non è un nome di classe valido.") }
            if kind == "class" {
                let parent = entity["parentEntity"].flatMap { classes[$0] } ?? "NSManagedObject"
                out += "public typealias \(type)CoreDataClassSet = NSSet\n\n@objc(\(type))\npublic class \(type): \(parent) {\n\n}\n\n"
            }
            out += "public typealias \(type)CoreDataPropertiesSet = NSSet\n\nextension \(type) {\n\n    @nonobjc public class func fetchRequest() -> NSFetchRequest<\(type)> {\n        return NSFetchRequest<\(type)>(entityName: \"\(name)\")\n    }\n\n"
            for item in entity.children {
                guard let property = item["name"] else { continue }
                switch item.name {
                case "attribute": out += "    @NSManaged nonisolated public var \(Self.escaped(property)): \(Self.swiftType(item))\n"
                case "relationship":
                    let target = item.isTrue("toMany") ? (item.isTrue("ordered") ? "NSOrderedSet" : "NSSet") : classes[item["destinationEntity"] ?? ""] ?? "NSManagedObject"
                    out += "    @NSManaged nonisolated public var \(Self.escaped(property)): \(target)?\n"
                case "fetchedProperty": out += "    @NSManaged nonisolated public var \(Self.escaped(property)): [\(item.all("fetchRequest").first?["entity"].flatMap { classes[$0] } ?? "NSManagedObject")]?\n"
                default: break
                }
            }
            out += "\n}\n\n"
            for item in entity.all("relationship") where item.isTrue("toMany") {
                out += accessors(for: item, of: type, element: classes[item["destinationEntity"] ?? ""] ?? "NSManagedObject")
            }
            // Una classe figlia eredita la conformità.
            if entity["parentEntity"].flatMap({ parent in entities.first { $0["name"] == parent } }).flatMap(Self.className) == nil { out += "extension \(type): Identifiable {\n\n}\n\n" }
        }
        guard !out.isEmpty else { return nil }
        // Xcode li scrive in un file con il nome del modello: servono solo a usare i due `public import`.
        let aliases = Self.isIdentifier(modelName) ? "public typealias \(modelName)FoundationFrameworkSet = NSSet\npublic typealias \(modelName)CoreDataFrameworkManagedObject = NSManagedObject\n\n" : ""
        return "public import Foundation\npublic import CoreData\n\n" + aliases + out
    }

    private func accessors(for item: Element, of type: String, element: String) -> String {
        let property = item["name"] ?? "", key = property.prefix(1).uppercased() + property.dropFirst(), ordered = item.isTrue("ordered")
        var lines: [(selector: String, signature: String)] = []
        if ordered {
            lines += [("insertObject:in\(key)AtIndex:", "insertInto\(key)(_ value: \(element), at idx: Int)"), ("removeObjectFrom\(key)AtIndex:", "removeFrom\(key)(at idx: Int)"),
                      ("insert\(key):atIndexes:", "insertInto\(key)(_ values: [\(element)], at indexes: NSIndexSet)"), ("remove\(key)AtIndexes:", "removeFrom\(key)(at indexes: NSIndexSet)"),
                      ("replaceObjectIn\(key)AtIndex:withObject:", "replace\(key)(at idx: Int, with value: \(element))"),
                      ("replace\(key)AtIndexes:with\(key):", "replace\(key)(at indexes: NSIndexSet, with values: [\(element)])")]
        }
        let collection = ordered ? "NSOrderedSet" : "NSSet"
        lines += [("add\(key)Object:", "addTo\(key)(_ value: \(element))"), ("remove\(key)Object:", "removeFrom\(key)(_ value: \(element))"),
                  ("add\(key):", "addTo\(key)(_ values: \(collection))"), ("remove\(key):", "removeFrom\(key)(_ values: \(collection))")]
        return "// MARK: Generated accessors for \(property)\nextension \(type) {\n\n" + lines.map { "    @objc(\($0.selector))\n    @NSManaged nonisolated public func \($0.signature)\n\n" }.joined() + "}\n\n"
    }

    private static func swiftType(_ attribute: Element) -> String {
        let scalar = attribute.isTrue("usesScalarValueType")
        switch attribute["attributeType"] ?? "" {
        case "Integer 16": return scalar ? "Int16" : "NSNumber?"
        case "Integer 32": return scalar ? "Int32" : "NSNumber?"
        case "Integer 64": return scalar ? "Int64" : "NSNumber?"
        case "Double": return scalar ? "Double" : "NSNumber?"
        case "Float": return scalar ? "Float" : "NSNumber?"
        case "Boolean": return scalar ? "Bool" : "NSNumber?"
        case "Date": return scalar ? "TimeInterval" : "Date?"
        case "Decimal": return "NSDecimalNumber?"
        case "String": return "String?"
        case "Binary": return "Data?"
        case "UUID": return "UUID?"
        case "URI": return "URL?"
        default:
            let name = attribute["customClassName"] ?? "NSObject"
            // `[String]` e simili sono ammessi, tutto il resto no: finisce nel codice.
            return name.allSatisfy { $0.isLetter || $0.isNumber || "_.[]:<>, ".contains($0) } ? "\(name)?" : "NSObject?"
        }
    }

    private static let keywords: Set<String> = ["class", "func", "var", "let", "in", "is", "as", "for", "if", "else", "case", "default", "return", "self", "init", "protocol", "extension", "enum", "struct",
                                                "import", "public", "private", "internal", "operator", "repeat", "while", "where", "switch", "static", "super", "throw", "throws", "true", "false", "nil", "do", "try", "catch", "guard", "defer", "break", "continue", "fallthrough", "subscript", "typealias", "associatedtype", "inout", "rethrows", "fileprivate", "deinit", "Any"]
    static func escaped(_ name: String) -> String { keywords.contains(name) ? "`\(name)`" : name }
}
