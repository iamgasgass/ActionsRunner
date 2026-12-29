import Foundation

/// Crea `Metadata.appintents`, l'elenco delle azioni che Comandi Rapidi, Siri e Spotlight leggono nell'app.
///
/// Xcode lo ricava dai valori che il compilatore Swift trova nel codice (`-emit-const-values-path`): qui si fa lo stesso.
/// Ciò che non si sa tradurre con certezza è un errore: dati sbagliati farebbero sparire o fallire le azioni senza spiegazioni.
struct AppIntentsMetadata {
    struct Unsupported: Error, Equatable { let detail: String }

    static let folder = "Metadata.appintents"
    /// Da aumentare quando si impara a tradurre qualcosa in più.
    static let version = 1
    /// I protocolli di cui il compilatore deve descrivere i tipi conformi, come nel file che Xcode gli passa.
    static let protocols = ["AnyResolverProviding", "AppEntity", "AppEnum", "AppExtension", "AppIntent", "AppIntentsPackage", "AppShortcutProviding", "AppShortcutsProvider", "AppUnionValue",
                            "AppUnionValueCasesProviding", "DynamicOptionsProvider", "EntityQuery", "ExtensionPointDefining", "IntentValueQuery", "Resolver", "TransientEntity", "_AssistantIntentsProvider",
                            "_GenerativeFunctionExtractable", "_IntentValueRepresentable"]

    private(set) var actions: [String: Any] = [:]
    private var entities: [String: Any] = [:], enums: [String: Any] = [:], queries: [String: Any] = [:]
    private var shortcuts: [Any] = [], provider: String?, tileColor = 14

    /// I tipi descritti dal compilatore, per nome completo (`Modulo.Tipo`).
    private let types: [String: Item]

    var isEmpty: Bool { actions.isEmpty && entities.isEmpty && enums.isEmpty && shortcuts.isEmpty }

    /// Vero se in un file possono esserci azioni, entità o scorciatoie.
    static func mayDescribeActions(_ source: String) -> Bool {
        source.contains("AppIntents") || source.range(of: #"\b(AppIntent|AppEntity|AppEnum|EntityQuery|AppShortcutsProvider)\b"#, options: .regularExpression) != nil
    }

    // MARK: Lettura

    /// Un valore del codice: il compilatore ne dà il tipo, la specie (`RawLiteral`, `InitCall`, …) e il contenuto.
    struct Value {
        let json: [String: Any]
        init?(_ json: Any?) { guard let json = json as? [String: Any] else { return nil }; self.json = json }

        var label: String { json["label"] as? String ?? "" }
        var type: String { AppIntentsMetadata.plain(json["type"] as? String ?? "") }
        var kind: String { json["valueKind"] as? String ?? "Runtime" }
        var isNil: Bool { kind == "NilLiteral" }
        var content: [String: Any] { json["value"] as? [String: Any] ?? [:] }
        var arguments: [Value] { (content["arguments"] as? [Any] ?? []).compactMap(Value.init) }
        var elements: [Value] { (json["value"] as? [Any] ?? []).compactMap(Value.init) }
        var raw: String? { kind == "RawLiteral" ? json["value"] as? String : nil }
        /// Il nome di un caso (`.walk`).
        var name: String? {
            switch kind {
            case "Enum": content["name"] as? String
            case "StaticFunctionCall", "MemberReference": content["memberLabel"] as? String
            default: nil
            }
        }
        subscript(label: String) -> Value? { arguments.first { $0.label == label }.flatMap { $0.isNil ? nil : $0 } }
        /// Le espressioni raccolte da un result builder.
        var members: [Value] {
            get throws {
                guard kind == "Builder", let members = content["members"] as? [[String: Any]] else { throw Unsupported(detail: "un blocco non costante") }
                return try members.map { member in
                    guard member["kind"] as? String == "buildExpression", let value = Value(member["element"]) else { throw Unsupported(detail: "un blocco con condizioni") }
                    return value
                }
            }
        }
        /// Le parti di un testo con riferimenti: `\(\.$nome)` diventa `${nome}`.
        func template() throws -> (text: String, names: [String]) {
            if let raw { return (raw, []) }
            if kind == "InitCall", arguments.count >= 1, arguments[0].label.isEmpty { return try arguments[0].template() }
            guard kind == "InterpolatedStringLiteral", let segments = content["segments"] as? [Any] else { throw Unsupported(detail: "un testo calcolato") }
            var text = "", names: [String] = []
            for segment in segments.compactMap(Value.init) {
                if let raw = segment.raw { text += raw; continue }
                let name = segment.kind == "KeyPath" ? (segment.content["path"] as? String).map { $0.hasPrefix("$") ? String($0.dropFirst()) : $0 } : segment.name
                guard let name, !name.contains(".") else { throw Unsupported(detail: "un testo calcolato") }
                text += "${\(name)}"
                names.append(name)
            }
            return (text, names)
        }
    }

    struct Item {
        let json: [String: Any]
        let name: String
        let conformances: Set<String>
        var short: String { String(name.split(separator: ".").last ?? "") }
        var mangled: String { json["mangledTypeName"] as? String ?? "" }

        init?(_ json: [String: Any]) {
            guard let name = json["typeName"] as? String else { return nil }
            self.json = json; self.name = name
            conformances = Set((json["conformances"] as? [String] ?? []).map(AppIntentsMetadata.plain))
        }

        func conforms(_ name: String) -> Bool { conformances.contains("AppIntents." + name) }
        var properties: [Value] { (json["properties"] as? [Any] ?? []).compactMap(Value.init) }
        /// Una proprietà `static`.
        func constant(_ label: String) -> Value? { properties.first { $0.label == label && $0.json["isStatic"] as? String == "true" } }
        func alias(_ name: String) -> [String: Any]? { (json["associatedTypeAliases"] as? [[String: Any]])?.first { $0["typeAliasName"] as? String == name } }

        /// Le proprietà con un certo wrapper, con gli argomenti scritti nel codice.
        func wrapped(by wrappers: Set<String>) -> [(name: String, type: String, arguments: [Value])] {
            properties.compactMap { property in
                guard let wrapper = (property.json["propertyWrappers"] as? [[String: Any]])?.first(where: { wrappers.contains(AppIntentsMetadata.plain($0["type"] as? String ?? "")) }) else { return nil }
                return (property.label, property.type, (wrapper["arguments"] as? [Any] ?? []).compactMap(Value.init))
            }
        }
    }

    /// Su piattaforme diverse gli stessi tipi stanno in moduli diversi.
    static func plain(_ type: String) -> String {
        type.replacingOccurrences(of: "FoundationEssentials.", with: "Foundation.").replacingOccurrences(of: "__C.", with: "").replacingOccurrences(of: "CoreLocation.", with: "")
    }

    /// - values: i file scritti dal compilatore.
    init(values: [Data]) throws {
        var types: [String: Item] = [:]
        for data in values {
            guard let list = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { throw Unsupported(detail: "la risposta del compilatore") }
            for item in list.compactMap(Item.init) { types[item.name] = item }
        }
        self.types = types
        for item in types.values.sorted(by: { $0.name < $1.name }) {
            do { try add(item) } catch let error as Unsupported { throw Unsupported(detail: "\(item.short): \(error.detail)") }
        }
    }

    private mutating func add(_ item: Item) throws {
        for name in ["TransientAppEntity", "AppUnionValue", "IntentValueQuery", "_AssistantIntentsProvider", "FileEntity", "IndexedEntity"] where item.conforms(name) { throw Unsupported(detail: name) }
        // Con lo stesso nome in due moduli gli identificativi si sovrapporrebbero.
        func insert(_ value: [String: Any], into all: inout [String: Any]) throws {
            guard all.updateValue(value, forKey: item.short) == nil else { throw Unsupported(detail: "due tipi con lo stesso nome") }
        }
        if item.conforms("AppIntent") { try insert(try action(item), into: &actions) }
        if item.conforms("AppEntity") { try insert(try entity(item), into: &entities) }
        if item.conforms("AppEnum") { try insert(try enumeration(item), into: &enums) }
        if item.conforms("EntityQuery") { try insert(try query(item), into: &queries) }
        if item.conforms("AppShortcutsProvider") { try addShortcuts(item) }
    }

    // MARK: Parti comuni

    private func common(_ item: Item) throws -> [String: Any] {
        guard item.json["availabilityAttributes"] == nil else { throw Unsupported(detail: "@available") }
        return ["availabilityAnnotations": ["LNPlatformNameWildcard": ["introducedVersion": "*"]], "mangledTypeName": item.mangled, "mangledTypeNameByBundleIdentifier": [String: Any](), "effectiveBundleIdentifiers": [Any]()]
    }

    private func visibility(_ isDiscoverable: Bool = true) -> [String: Any] { ["assistantOnly": false, "isDiscoverable": isDiscoverable] }

    private func localized(_ value: Value) throws -> [String: Any] {
        if value.kind == "InitCall", value.arguments.count > 1, value.arguments.dropFirst().contains(where: { !$0.isNil && $0.kind != "Runtime" }) { throw Unsupported(detail: "un testo con tabella o valore predefinito") }
        let text = try value.template()
        guard text.names.isEmpty else { throw Unsupported(detail: "un testo calcolato") }
        return ["alternatives": [Any](), "key": text.text]
    }

    private static func argument(of type: String, _ outer: String) -> String? {
        type.hasPrefix(outer + "<") && type.hasSuffix(">") ? String(type.dropFirst(outer.count + 1).dropLast()) : nil
    }

    private static let primitives = ["Swift.String": 0, "Swift.Bool": 1, "Swift.Int": 2, "Swift.Double": 7, "Foundation.Date": 8, "CLPlacemark": 10, "Foundation.URL": 11]

    private static func primitive(_ id: Int) -> [String: Any] { ["primitive": ["wrapper": ["typeIdentifier": id]]] }
    private static let file: [String: Any] = ["intents": ["wrapper": ["typeIdentifier": 12]]]
    private static func array(of member: [String: Any]) -> [String: Any] { ["array": ["wrapper": ["capabilities": 3, "memberValueType": member] as [String: Any]]] }

    private func valueType(_ type: String) throws -> [String: Any] {
        if let id = Self.primitives[type] { return Self.primitive(id) }
        if type == "AppIntents.IntentFile" { return Self.file }
        if let inner = Self.argument(of: type, "Swift.Array") { return Self.array(of: try valueType(inner)) }
        if let item = types[type] {
            if item.conforms("AppEnum") { return ["linkEnumeration": ["wrapper": ["identifier": item.short]]] }
            if item.conforms("AppEntity") { return ["entity": ["wrapper": ["typeName": item.short]]] }
        }
        throw Unsupported(detail: "il tipo \(type)")
    }

    /// Da quali altri tipi iOS sa ricavare il valore di un parametro.
    private static func inputs(_ type: String) throws -> [[String: Any]]? {
        let own: [[String: Any]]
        switch type {
        case "Swift.String": own = [primitive(0), array(of: primitive(2)), primitive(2)]
        case "Swift.Double": own = [primitive(7), primitive(0), primitive(2)]
        case "Foundation.URL": own = [primitive(11), primitive(0)]
        case "CLPlacemark": own = [primitive(10)]
        case "AppIntents.IntentFile": own = [file]
        default: return nil
        }
        return own.map { ["kindValue": 0, "valueType": $0] }
    }

    // MARK: Azioni

    /// I protocolli di sistema che cambiano il modo in cui iOS esegue un'azione.
    private static let systemProtocols = ["ForegroundContinuableIntent": "com.apple.link.systemProtocol.ForegroundContinuable"]
    /// Protocolli che non aggiungono niente ai metadati.
    private static let plainProtocols: Set<String> = ["AppIntent", "SystemIntent", "PersistentlyIdentifiable", "_IntentValue", "_SupportsAppDependencies"]

    private func action(_ item: Item) throws -> [String: Any] {
        var result = try common(item)
        let special = item.conformances.filter { $0.hasPrefix("AppIntents.") }.map { String($0.dropFirst(11)) }.filter { !Self.plainProtocols.contains($0) }.sorted()
        let system = try special.map { name in
            guard let id = Self.systemProtocols[name] else { throw Unsupported(detail: name) }
            return id
        }
        let metadata = system.flatMap { [$0, ["empty": [String: Any]()]] as [Any] }
        guard let title = item.constant("title") else { throw Unsupported(detail: "senza titolo") }
        func flag(_ label: String, _ standard: Bool) throws -> Bool {
            guard let value = item.constant(label) else { return standard }
            guard let raw = value.raw, let flag = Bool(raw) else { throw Unsupported(detail: label) }
            return flag
        }
        guard item.constant("supportedModes") == nil else { throw Unsupported(detail: "supportedModes") }
        let opens = try flag("openAppWhenRun", false), isDiscoverable = try flag("isDiscoverable", true)
        var policy = 0
        if let value = item.constant("authenticationPolicy") {
            guard let known = ["alwaysAllowed": 0, "requiresAuthentication": 1, "requiresLocalDeviceAuthentication": 2][value.name ?? ""] else { throw Unsupported(detail: "authenticationPolicy") }
            policy = known
        }
        result.merge([
            "identifier": item.short, "fullyQualifiedTypeName": item.name, "mangledTypeNameV2": item.mangled, "mangledTypeNameByBundleIdentifierV2": [String: Any](), "title": try localized(title),
            "assistantDefinedSchemas": [Any](), "assistantDefinedSchemaTraits": [Any](), "typeSpecificMetadata": [Any](), "requiredCapabilities": [Any](), "presentationStyle": 0,
            "openAppWhenRun": opens, "isDiscoverable": isDiscoverable, "visibilityMetadata": visibility(isDiscoverable), "authenticationPolicy": policy, "isAuthPolExplicit": item.constant("authenticationPolicy") != nil,
            // Dove può girare: in secondo piano, aprendo l'app, o in secondo piano con la possibilità di chiederlo.
            "supportedModes": opens ? 2 : system.isEmpty ? 1 : 8,
            "systemProtocols": system, "systemProtocolMetadata": metadata, "systemProtocolMetadataV2": metadata,
        ] as [String: Any]) { $1 }
        if let description = item.constant("description"), !description.isNil { result["descriptionMetadata"] = try describe(description) }
        result.merge(try output(item)) { $1 }
        let parameters = item.wrapped(by: ["AppIntents.IntentParameter"])
        result["parameters"] = try parameters.map { name, type, arguments in
            do { return try parameter(name, type: type, arguments: arguments) } catch let error as Unsupported { throw Unsupported(detail: "\(name), \(error.detail)") }
        }
        if let summary = item.constant("parameterSummary"), summary.kind != "Runtime" { result["actionConfiguration"] = try self.summary(summary) }
        return result
    }

    private func describe(_ value: Value) throws -> [String: Any] {
        guard value.kind == "InitCall", let first = value.arguments.first, value.type.contains("IntentDescription") || first.label.isEmpty else {
            return ["descriptionText": try localized(value), "searchKeywords": [Any]()]
        }
        guard value["resultValueName"] == nil else { throw Unsupported(detail: "resultValueName") }
        var result: [String: Any] = ["descriptionText": try localized(first), "searchKeywords": try (value["searchKeywords"]?.elements ?? []).map(localized)]
        if let category = value["categoryName"] { result["categoryName"] = ["title": try localized(category)] }
        return result
    }

    /// Che cosa restituisce `perform()`, secondo la sua firma.
    private func output(_ item: Item) throws -> [String: Any] {
        guard let alias = item.alias("PerformResult") else { throw Unsupported(detail: "perform()") }
        let requirements = (alias["opaqueTypeProtocolRequirements"] as? [String] ?? []).map { String($0.split(separator: ".").last ?? "") }
        guard !requirements.isEmpty else { throw Unsupported(detail: "il risultato di perform()") }
        var flags = 0, result: [String: Any] = [:]
        for name in requirements {
            switch name {
            case "IntentResult": break
            case "ProvidesDialog": flags |= 4
            case "ReturnsValue":
                guard let same = (alias["opaqueTypeSameTypeRequirements"] as? [[String: Any]])?.first(where: { ($0["typeAliasName"] as? String ?? "").hasSuffix(".Value") }),
                      let type = (same["substitutedTypeName"] as? String).map(Self.plain) else { throw Unsupported(detail: "il risultato di perform()") }
                result["outputType"] = try valueType(Self.argument(of: type, "Swift.Optional") ?? type)
            default: throw Unsupported(detail: name)
            }
        }
        result["outputFlags"] = flags
        return result
    }

    private func parameter(_ name: String, type full: String, arguments: [Value]) throws -> [String: Any] {
        let optional = Self.argument(of: full, "Swift.Optional"), type = optional ?? full
        let options = Dictionary(arguments.filter { !$0.isNil }.map { ($0.label, $0) }, uniquingKeysWith: { first, _ in first })
        for label in options.keys where !["title", "description", "default", "requestValueDialog", "supportedTypeIdentifiers", "controlStyle", "inclusiveRange"].contains(label) { throw Unsupported(detail: "opzione \(label)") }
        let value = try valueType(type), isEntity = value["entity"] != nil
        var result: [String: Any] = ["name": name, "isOptional": optional != nil, "isInput": false, "inputConnectionBehavior": 0, "valueType": value, "capabilities": options["default"] == nil ? 0 : 1]
        // Un parametro senza titolo prende il nome della proprietà.
        guard let title = options["title"] else { throw Unsupported(detail: "senza titolo") }
        result["title"] = try localized(title)
        if let text = options["description"] { result["parameterDescription"] = try localized(text) }
        var inputs: [[String: Any]] = [], metadata: [Any] = []
        if value["linkEnumeration"] == nil, !isEntity {
            guard let known = try Self.inputs(type) else { throw Unsupported(detail: "il tipo \(type)") }
            inputs = known
        }
        result["resolvableInputTypes"] = inputs
        if let standard = options["default"] {
            guard value["linkEnumeration"] != nil, let label = standard.name, let raw = cases(types[type]!).first(where: { $0.name == label })?.raw else { throw Unsupported(detail: "il valore predefinito") }
            metadata += ["LNValueTypeSpecificMetadataKeyDefaultValue", ["string": ["wrapper": raw]]] as [Any]
        }
        if let identifiers = options["supportedTypeIdentifiers"] {
            let names = identifiers.elements.compactMap(\.raw)
            guard names.count == identifiers.elements.count, !names.isEmpty else { throw Unsupported(detail: "i tipi di file") }
            metadata += ["LNValueTypeMetadataKeyFileSupportedTypes", ["array": ["elements": names.map { ["string": ["wrapper": $0]] }]]] as [Any]
        }
        if options["controlStyle"] != nil || options["inclusiveRange"] != nil {
            guard type == "Swift.Double", options["controlStyle"]?.name == "field", let range = options["inclusiveRange"]?.elements.compactMap({ $0.raw.flatMap(Double.init) }), range.count == 2 else {
                throw Unsupported(detail: "l'intervallo dei valori")
            }
            metadata += ["LNValueTypeMetadataKeyNumberRangeType", ["int": ["wrapper": 0]], "LNValueTypeMetadataKeyNumberControlStyle", ["int": ["wrapper": 1]],
                         "LNValueTypeMetadataKeyNumberLowerBound", ["double": ["wrapper": range[0]]], "LNValueTypeMetadataKeyNumberUpperBound", ["double": ["wrapper": range[1]]]] as [Any]
        }
        result["typeSpecificMetadata"] = metadata
        // Un'entità si sceglie da un elenco, che può anche essere cercato.
        var support = 0
        if isEntity {
            guard let query = queryType(of: types[type]!) else { throw Unsupported(detail: "l'elenco dei valori") }
            support = query.conforms("EntityStringQuery") ? 2 : 1
        }
        result["dynamicOptionsSupport"] = support
        return result
    }

    private func summary(_ value: Value) throws -> [String: Any] {
        guard let call = try value.members.first, try value.members.count == 1, call.kind == "InitCall", call.type.isEmpty || !call.type.contains("When"), let text = call.arguments.first, text.label.isEmpty,
              (call.content["type"] as? String)?.contains("IntentParameterSummary") == true else { throw Unsupported(detail: "il riepilogo dei parametri") }
        let format = try text.template()
        var others: [String] = []
        if let block = call.arguments.dropFirst().first(where: { $0.kind == "Builder" }) {
            others = try block.members.map { member in
                guard member.kind == "KeyPath", let path = member.content["path"] as? String, path.hasPrefix("$"), !path.contains(".") else { throw Unsupported(detail: "il riepilogo dei parametri") }
                return String(path.dropFirst())
            }
        }
        return ["actionSummary": ["wrapper": ["summaryString": ["formatString": format.text, "parameterIdentifiers": format.names] as [String: Any], "otherParameterIdentifiers": others] as [String: Any]]]
    }

    // MARK: Tipi dell'app

    private func displayName(_ item: Item) throws -> [String: Any] {
        guard let value = item.constant("typeDisplayRepresentation") else { throw Unsupported(detail: "typeDisplayRepresentation") }
        guard value.kind == "InitCall" else { return try localized(value) }
        guard value["numericFormat"] == nil, let name = value["name"] ?? value.arguments.first else { throw Unsupported(detail: "typeDisplayRepresentation") }
        return try localized(name)
    }

    private func queryType(of entity: Item) -> Item? { (entity.alias("DefaultQuery")?["substitutedTypeName"] as? String).flatMap { types[Self.plain($0)] } }

    private func entity(_ item: Item) throws -> [String: Any] {
        guard let query = queryType(of: item) else { throw Unsupported(detail: "defaultQuery") }
        var result = try common(item)
        result.merge([
            "typeName": item.short, "fullyQualifiedTypeName": item.name, "displayTypeName": try displayName(item), "defaultQueryIdentifier": query.name, "transient": false,
            "assistantDefinedSchemas": [Any](), "entitySyncMetadata": ["entitySyncType": 0], "requiredCapabilities": [Any](), "systemProtocolMetadata": [Any](), "systemProtocolMetadataV2": [Any](),
            "typeSpecificMetadata": [Any](), "visibilityMetadata": visibility(),
            "properties": try item.wrapped(by: ["AppIntents.EntityProperty"]).map { name, type, arguments -> [String: Any] in
                let optional = Self.argument(of: type, "Swift.Optional")
                guard arguments.filter({ !$0.isNil }).map(\.label) == ["title"] else { throw Unsupported(detail: "la proprietà \(name)") }
                return ["identifier": name, "isOptional": optional != nil, "capabilities": 0, "title": try localized(arguments[0]), "valueType": try valueType(optional ?? type)]
            },
        ] as [String: Any]) { $1 }
        return result
    }

    private func query(_ item: Item) throws -> [String: Any] {
        let known: Set<String> = ["EntityQuery", "EnumerableEntityQuery", "EntityStringQuery", "PersistentlyIdentifiable", "DynamicOptionsProvider", "_SupportsAppDependencies"]
        if let other = item.conformances.filter({ $0.hasPrefix("AppIntents.") }).map({ String($0.dropFirst(11)) }).first(where: { !known.contains($0) }) { throw Unsupported(detail: other) }
        guard item.wrapped(by: ["AppIntents.IntentParameter", "AppIntents.IntentParameterDependency"]).isEmpty else { throw Unsupported(detail: "un elenco con parametri") }
        guard let entity = (item.alias("Entity")?["substitutedTypeName"] as? String).flatMap({ types[Self.plain($0)] }) else { throw Unsupported(detail: "Entity") }
        var result = try common(item)
        result.merge([
            "identifier": item.short, "queryType": item.short, "fullyQualifiedIdentifier": item.name, "entityType": entity.short, "resultValueType": try valueType(entity.name),
            "defaultQueryForEntity": queryType(of: entity)?.name == item.name, "parameters": [Any](), "sortingOptions": [Any](), "visibilityMetadata": visibility(),
            "capabilities": 66 | (item.conforms("EnumerableEntityQuery") ? 1 : 0) | (item.conforms("EntityStringQuery") ? 4 : 0),
        ] as [String: Any]) { $1 }
        return result
    }

    private func cases(_ item: Item) -> [(name: String, raw: String)] {
        (item.json["cases"] as? [[String: Any]] ?? []).compactMap { one in (one["name"] as? String).map { ($0, one["rawValue"] as? String ?? $0) } }
    }

    private func enumeration(_ item: Item) throws -> [String: Any] {
        guard let table = item.constant("caseDisplayRepresentations"), table.kind == "Dictionary", let pairs = table.json["value"] as? [[String: Any]] else { throw Unsupported(detail: "caseDisplayRepresentations") }
        let raws = Dictionary(cases(item).map { ($0.name, $0.raw) }, uniquingKeysWith: { first, _ in first })
        var result = try common(item)
        result.merge([
            "identifier": item.short, "fullyQualifiedTypeName": item.name, "displayTypeName": try displayName(item), "isSystem": false, "assistantDefinedSchemas": [Any](), "systemProtocolMetadata": [Any](), "visibilityMetadata": visibility(),
            "cases": try pairs.map { pair -> [String: Any] in
                guard let name = Value(pair["key"])?.name, let raw = raws[name], let value = Value(pair["value"]) else { throw Unsupported(detail: "caseDisplayRepresentations") }
                return ["identifier": raw, "displayRepresentation": try representation(value)]
            },
        ] as [String: Any]) { $1 }
        return result
    }

    private func representation(_ value: Value) throws -> [String: Any] {
        guard value.kind == "InitCall" else { return ["title": try localized(value)] }
        guard let title = value["title"], value["image"] == nil, value["synonyms"].map({ $0.kind == "Runtime" || $0.elements.isEmpty }) ?? true else { throw Unsupported(detail: "una descrizione con immagine") }
        var result = ["title": try localized(title)]
        if let subtitle = value["subtitle"] { result["subtitle"] = try localized(subtitle) }
        return result
    }

    // MARK: Frasi

    private mutating func addShortcuts(_ item: Item) throws {
        guard provider == nil else { throw Unsupported(detail: "più di un AppShortcutsProvider") }
        guard let list = item.constant("appShortcuts") else { throw Unsupported(detail: "appShortcuts") }
        provider = item.mangled
        if item.constant("shortcutTileColor") != nil { throw Unsupported(detail: "shortcutTileColor") }
        shortcuts = try list.members.map { shortcut in
            guard shortcut.kind == "InitCall", let intent = shortcut["intent"], let action = types[(intent.content["type"] as? String).map(Self.plain) ?? intent.type], let phrases = shortcut["phrases"],
                  let title = shortcut["shortTitle"], let image = shortcut["systemImageName"]?.raw, intent.arguments.isEmpty, shortcut["parameterPresentation"] == nil else { throw Unsupported(detail: "una scorciatoia") }
            return ["actionIdentifier": action.short, "availabilityAnnotations": ["LNPlatformNameWildcard": ["introducedVersion": "*"]], "shortTitle": try localized(title), "systemImageName": image,
                    "phraseTemplates": try phrases.elements.map { ["alternatives": [Any](), "key": try $0.template().text] as [String: Any] }] as [String: Any]
        }
    }

    // MARK: Scrittura

    func data() throws -> Data {
        var all: [String: Any] = ["actions": actions, "entities": entities, "queries": queries, "enums": enums.sorted { $0.key < $1.key }.map(\.value), "autoShortcuts": shortcuts, "assistantEntities": [Any](),
                                  "assistantIntents": [Any](), "assistantIntentNegativePhrases": [Any](), "negativePhrases": [Any](), "shortcutTileColor": tileColor, "version": 1,
                                  "generator": ["name": "xcode-tools", "version": Self.toolsVersion]]
        all["autoShortcutProviderMangledName"] = provider
        return try JSONSerialization.data(withJSONObject: all, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private static let toolsVersion = "27B52"

    /// Scrive la cartella e restituisce i file per il bundle.
    func write(into folder: URL) throws -> [(path: String, url: URL)] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let version = Data("{\n  \"toolsVersion\" : \"\(Self.toolsVersion)\",\n  \"version\" : \"3.0\"\n}".utf8)
        return try [("extract.actionsdata", try data()), ("version.json", version)].map { name, data in
            let file = folder.appendingPathComponent(name)
            try data.write(to: file, options: .atomic)
            return ("\(Self.folder)/\(name)", file)
        }
    }
}
