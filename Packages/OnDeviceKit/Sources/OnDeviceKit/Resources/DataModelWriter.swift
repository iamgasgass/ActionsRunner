import Foundation

/// Crea i file `.momd` e `.mom` che su un Mac produce `momc`.
enum DataModelWriter {
    #if canImport(CoreData)
    static let isAvailable = true
    #else
    static let isAvailable = false
    #endif

    /// Vero se il modello si può tradurre per intero qui.
    static func supports(_ url: URL) -> Bool {
        guard isAvailable, url.pathExtension.lowercased() != "xcmappingmodel", let (models, _) = try? DataModel.versions(of: url) else { return false }
        #if canImport(CoreData)
        return models.allSatisfy { (try? $0.managedObjectModel(module: "App")) != nil }
        #else
        return !models.isEmpty
        #endif
    }

    /// Restituisce i file da mettere nell'app, con il loro percorso.
    static func write(_ url: URL, module: String, into folder: URL) throws -> [(path: String, url: URL)] {
        #if canImport(CoreData)
        let (models, current) = try DataModel.versions(of: url)
        let isVersioned = url.pathExtension.lowercased() == "xcdatamodeld", container = url.deletingPathExtension().lastPathComponent + ".momd"
        var files: [(path: String, url: URL)] = [], hashes: [String: [String: Data]] = [:]
        func add(_ path: String, _ data: Data) throws {
            let target = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: target)
            files.append((path, target))
        }
        for model in models {
            let object = try model.managedObjectModel(module: module)
            try add((isVersioned ? container + "/" : "") + model.name + ".mom", try NSKeyedArchiver.archivedData(withRootObject: object, requiringSecureCoding: false))
            hashes[model.name] = object.entityVersionHashesByName
        }
        if isVersioned {
            let info: [String: Any] = ["NSManagedObjectModel_CurrentVersionName": current.name, "NSManagedObjectModel_VersionHashes": hashes]
            try add(container + "/VersionInfo.plist", try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0))
        }
        return files
        #else
        throw OnDeviceError("I modelli Core Data non si possono tradurre su questo sistema.")
        #endif
    }
}

#if canImport(CoreData)
import CoreData
import OnDeviceObjC

extension DataModel {
    /// Il modello, con le stesse proprietà che gli darebbe `momc`. Un predicato scritto male lancia un errore invece di fermare l'app.
    func managedObjectModel(module: String) throws -> NSManagedObjectModel {
        var result: Result<NSManagedObjectModel, Error> = .failure(OnDeviceError("\(name): il modello non è valido."))
        let problem = odk_catch { result = Result { try self.build(module: module) } }
        if let problem { throw OnDeviceError("\(name): \(problem)") }
        return try result.get()
    }

    private func build(module: String) throws -> NSManagedObjectModel {
        let model = NSManagedObjectModel()
        if let identifier = root["userDefinedModelVersionIdentifier"] { model.versionIdentifiers = [identifier] }
        var descriptions: [String: NSEntityDescription] = [:]
        for entity in entities {
            let description = NSEntityDescription(), name = entity["name"]!
            guard descriptions[name] == nil else { throw OnDeviceError("\(self.name): due entità si chiamano \(name).") }
            description.name = name
            description.managedObjectClassName = Self.runtimeClassName(entity, module: module)
            description.isAbstract = entity.isTrue("isAbstract")
            description.versionHashModifier = entity["versionHashModifier"]
            description.renamingIdentifier = entity["elementID"]
            if !entity.userInfo.isEmpty { description.userInfo = entity.userInfo }
            if let text = entity["coreSpotlightDisplayNameExpression"] { description.coreSpotlightDisplayNameExpression = NSExpression(format: text) }
            descriptions[name] = description
        }
        func destination(_ name: String?, _ owner: String) throws -> NSEntityDescription {
            guard let name, let found = descriptions[name] else { throw OnDeviceError("\(self.name): \(owner) indica l'entità \(name ?? "?"), che non esiste.") }
            return found
        }
        var relationships: [String: NSRelationshipDescription] = [:]
        for entity in entities {
            let owner = entity["name"]!
            descriptions[owner]!.properties = try entity.children.compactMap { item -> NSPropertyDescription? in
                let property: NSPropertyDescription
                switch item.name {
                case "attribute": property = try attribute(item)
                case "relationship":
                    let relationship = NSRelationshipDescription()
                    relationship.destinationEntity = try destination(item["destinationEntity"], "\(owner).\(item["name"]!)")
                    relationship.isOrdered = item.isTrue("ordered")
                    relationship.maxCount = item["maxCount"].flatMap(Int.init) ?? (item.isTrue("toMany") ? 0 : 1)
                    relationship.minCount = item["minCount"].flatMap(Int.init) ?? 0
                    relationship.deleteRule = switch item["deletionRule"] {
                    case "Cascade": .cascadeDeleteRule
                    case "Deny": .denyDeleteRule
                    case "No Action": .noActionDeleteRule
                    default: .nullifyDeleteRule
                    }
                    relationships["\(owner).\(item["name"]!)"] = relationship
                    property = relationship
                case "fetchedProperty":
                    guard let request = item.all("fetchRequest").first else { throw OnDeviceError("\(name): \(item["name"]!) non ha una richiesta.") }
                    let fetched = NSFetchedPropertyDescription()
                    fetched.fetchRequest = try fetchRequest(request, entity: try destination(request["entity"], item["name"]!))
                    property = fetched
                default: return nil
                }
                property.name = item["name"]!
                property.isOptional = item.isTrue("optional")
                // Gli attributi derivati rifiutano molte di queste impostazioni, anche se il valore è quello di partenza.
                if item.isTrue("transient") { property.isTransient = true }
                if let modifier = item["versionHashModifier"] { property.versionHashModifier = modifier }
                if let identifier = item["elementID"] { property.renamingIdentifier = identifier }
                if item.isTrue("spotlightIndexingEnabled") { property.isIndexedBySpotlight = true }
                if !item.userInfo.isEmpty { property.userInfo = item.userInfo }
                return property
            }
        }
        for entity in entities {
            let owner = entity["name"]!
            for item in entity.all("relationship") {
                guard let inverse = item["inverseName"], let target = item["inverseEntity"] ?? item["destinationEntity"] else { continue }
                guard let other = relationships["\(target).\(inverse)"] else { throw OnDeviceError("\(name): manca la relazione inversa \(target).\(inverse).") }
                relationships["\(owner).\(item["name"]!)"]!.inverseRelationship = other
            }
            let children = entities.filter { $0["parentEntity"] == owner }.compactMap { descriptions[$0["name"]!] }
            if !children.isEmpty { descriptions[owner]!.subentities = children }
            if let parent = entity["parentEntity"] { _ = try destination(parent, owner) }
        }
        model.entities = entities.map { descriptions[$0["name"]!]! }
        for entity in entities {
            let description = descriptions[entity["name"]!]!
            let constraints = entity.all("uniquenessConstraints").flatMap { $0.all("uniquenessConstraint") }.map { $0.all("constraint").compactMap { $0["value"] } }.filter { !$0.isEmpty }
            if !constraints.isEmpty { description.uniquenessConstraints = constraints }
            let compound = entity.all("compoundIndexes").flatMap { $0.all("compoundIndex") }.map { $0.all("index").compactMap { $0["value"] } }.filter { !$0.isEmpty }
            if !compound.isEmpty { description.compoundIndexes = compound }
            let indexes = try entity.all("fetchIndex").map { index in
                NSFetchIndexDescription(name: index["name"] ?? "", elements: try index.all("fetchIndexElement").map { element in
                    guard let property = description.propertiesByName[element["property"]!] else { throw OnDeviceError("\(name): un indice usa \(element["property"]!), che non esiste.") }
                    let result = NSFetchIndexElementDescription(property: property, collationType: element["type"] == "RTree" ? .rTree : .binary)
                    result.isAscending = element["order"] != "descending"
                    return result
                })
            }
            if !indexes.isEmpty { description.indexes = indexes }
        }
        for configuration in root.all("configuration") {
            guard let name = configuration["name"] else { continue }
            model.setEntities(try configuration.all("memberEntity").map { try destination($0["name"], name) }, forConfigurationName: name)
        }
        for request in root.all("fetchRequest") {
            guard let name = request["name"] else { continue }
            model.setFetchRequestTemplate(try fetchRequest(request, entity: try destination(request["entity"], name)), forName: name)
        }
        return model
    }

    private func fetchRequest(_ element: Element, entity: NSEntityDescription) throws -> NSFetchRequest<NSFetchRequestResult> {
        let request = NSFetchRequest<NSFetchRequestResult>()
        request.entity = entity
        if let text = element["predicateString"] { request.predicate = NSPredicate(format: text, argumentArray: []) }
        if let limit = element["fetchLimit"].flatMap(Int.init) { request.fetchLimit = limit }
        if let size = element["fetchBatchSize"].flatMap(Int.init) { request.fetchBatchSize = size }
        switch element["resultType"] {
        case "1": request.resultType = .managedObjectIDResultType
        case "2": request.resultType = .dictionaryResultType
        default: break
        }
        if element.attributes["includeSubentities"] == "NO" { request.includesSubentities = false }
        if element.attributes["includePropertyValues"] == "NO" { request.includesPropertyValues = false }
        if element.attributes["includesPendingChanges"] == "NO" { request.includesPendingChanges = false }
        if element.attributes["returnObjectsAsFaults"] == "NO" { request.returnsObjectsAsFaults = false }
        if element.isTrue("returnDistinctResults") { request.returnsDistinctResults = true }
        return request
    }

    private func attribute(_ item: Element) throws -> NSAttributeDescription {
        let attribute: NSAttributeDescription
        if item.isTrue("derived"), let text = item["derivationExpression"] {
            let derived = NSDerivedAttributeDescription()
            derived.derivationExpression = NSExpression(format: text)
            attribute = derived
        } else { attribute = NSAttributeDescription() }
        let type = item["attributeType"]!
        let types: [String: NSAttributeType] = ["Integer 16": .integer16AttributeType, "Integer 32": .integer32AttributeType, "Integer 64": .integer64AttributeType, "Decimal": .decimalAttributeType,
                                                "Double": .doubleAttributeType, "Float": .floatAttributeType, "String": .stringAttributeType, "Boolean": .booleanAttributeType, "Date": .dateAttributeType,
                                                "Binary": .binaryDataAttributeType, "Transformable": .transformableAttributeType, "UUID": .UUIDAttributeType, "URI": .URIAttributeType]
        attribute.attributeType = types[type]!
        if item.isTrue("allowsExternalBinaryDataStorage") { attribute.allowsExternalBinaryDataStorage = true }
        if item.isTrue("preserveAfterDeletion") { attribute.preservesValueInHistoryOnDeletion = true }
        if item.isTrue("allowsCloudEncryption") { attribute.allowsCloudEncryption = true }
        if type == "Transformable" {
            attribute.valueTransformerName = item["valueTransformerName"]
            if let name = item["customClassName"] { attribute.attributeValueClassName = name }
        }
        if item.isTrue("indexed") { attribute.isIndexed = true }

        func number(_ text: String) throws -> NSNumber {
            switch type {
            case "Integer 16", "Integer 32", "Integer 64": if let value = Int64(text) { return NSNumber(value: value) } else if let value = Double(text), value.magnitude < 9e18 { return NSNumber(value: Int64(value)) }
            case "Double", "Float": if let value = Double(text) { return type == "Float" ? NSNumber(value: Float(value)) : NSNumber(value: value) }
            default:
                let value = NSDecimalNumber(string: text, locale: Locale(identifier: "en_US_POSIX"))
                if value != .notANumber { return value }
            }
            throw OnDeviceError("\(name): \(text) non è un numero valido per \(item["name"]!).")
        }
        let isNumber = ["Integer 16", "Integer 32", "Integer 64", "Double", "Float", "Decimal"].contains(type)
        if let text = item["defaultValueString"] {
            switch type {
            case "String": attribute.defaultValue = text
            case "Boolean": attribute.defaultValue = NSNumber(value: text == "YES" || text == "1")
            case "UUID": attribute.defaultValue = UUID(uuidString: text)
            case "URI": attribute.defaultValue = URL(string: text)
            case _ where isNumber: attribute.defaultValue = try number(text)
            default: break
            }
        }
        if type == "Date", let seconds = item["defaultDateTimeInterval"].flatMap(Double.init) { attribute.defaultValue = Date(timeIntervalSinceReferenceDate: seconds) }

        var rules: [(NSPredicate, Int)] = []
        func rule(_ format: String, _ value: Any, _ code: Int) { rules.append((NSPredicate(format: format, argumentArray: [value]), code)) }
        if type == "String" {
            if let least = item["minValueString"].flatMap(Int.init) { rule("length >= %@", least, NSValidationStringTooShortError) }
            if let most = item["maxValueString"].flatMap(Int.init) { rule("length <= %@", most, NSValidationStringTooLongError) }
            if let pattern = item["regularExpressionString"] { rule("SELF MATCHES %@", pattern, NSValidationStringPatternMatchingError) }
        } else if type == "Date" {
            if let first = item["minDateTimeInterval"].flatMap(Double.init) { rule("SELF >= %@", Date(timeIntervalSinceReferenceDate: first), NSValidationDateTooSoonError) }
            if let last = item["maxDateTimeInterval"].flatMap(Double.init) { rule("SELF <= %@", Date(timeIntervalSinceReferenceDate: last), NSValidationDateTooLateError) }
        } else if isNumber {
            if let least = item["minValueString"] { rule("SELF >= %@", try number(least), NSValidationNumberTooSmallError) }
            if let most = item["maxValueString"] { rule("SELF <= %@", try number(most), NSValidationNumberTooLargeError) }
        }
        if !rules.isEmpty {
            // Core Data accetta anche i codici di errore, come quelli scritti da Xcode; in Swift il metodo dichiara soltanto testi.
            attribute.perform(#selector(NSPropertyDescription.setValidationPredicates(_:withValidationWarnings:)), with: rules.map(\.0) as NSArray, with: rules.map { NSNumber(value: $0.1) } as NSArray)
        }
        return attribute
    }
}
#endif
