import CryptoKit
import Foundation

/// Le frasi delle scorciatoie già pronte per Siri: `root.ssu.yaml` e `nlu`, che Xcode aggiunge a `Metadata.appintents`.
///
/// Per ogni frase servono le varianti con i valori dei parametri e i saluti di Siri; i saluti e le frasi da non riconoscere
/// sono elenchi di Xcode, copiati nell'app da `OnDevice/prepare.sh`.
struct SiriPhrases {
    struct Intent: Equatable { let name, title: String; var phrases: [String] = [], parameters: [String] = [], samples: [String] = [] }

    let bundleIdentifier, appName, language: String
    private(set) var intents: [Intent] = []
    /// Per ogni tipo usato dai parametri, i nomi dei suoi valori.
    private(set) var values: [(type: String, names: [String])] = []
    private(set) var negatives: [String] = []

    /// - metadata: il contenuto di `extract.actionsdata`.
    /// - Returns: nil se non ci sono scorciatoie o la lingua non è fra quelle di Siri.
    init?(metadata: Data, bundleIdentifier: String, appName: String, language: String, lists: URL) throws {
        guard let all = try JSONSerialization.jsonObject(with: metadata) as? [String: Any], let shortcuts = all["autoShortcuts"] as? [[String: Any]], !shortcuts.isEmpty else { return nil }
        let names = [language, language.replacingOccurrences(of: "-", with: "_"), String(language.prefix { $0 != "-" && $0 != "_" })]
        guard let greetings = names.lazy.compactMap({ Self.list("prefix", $0, lists) }).first, let refused = names.lazy.compactMap({ Self.list("standardAppShortcutNegatives", $0, lists) }).first else { return nil }
        let prefixes = [""] + greetings.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.map { $0 + " " }
        self.bundleIdentifier = bundleIdentifier; self.appName = appName; self.language = language
        let actions = all["actions"] as? [String: Any] ?? [:], entities = all["entities"] as? [String: Any] ?? [:], enums = all["enums"] as? [[String: Any]] ?? []
        func key(_ value: Any?) -> String? { (value as? [String: Any])?["key"] as? String }
        for (index, shortcut) in shortcuts.enumerated() {
            guard let id = shortcut["actionIdentifier"] as? String, let action = actions[id] as? [String: Any] else { continue }
            var intent = Intent(name: "\(id)_\(index)", title: key(action["title"]) ?? id), types: [String: String] = [:]
            for parameter in action["parameters"] as? [[String: Any]] ?? [] {
                guard let name = parameter["name"] as? String, let kind = parameter["valueType"] as? [String: Any] else { continue }
                func inner(_ key: String, _ field: String) -> String? { ((kind[key] as? [String: Any])?["wrapper"] as? [String: Any])?[field] as? String }
                var found: (String, [String])?
                if let type = inner("entity", "typeName"), let title = key((entities[type] as? [String: Any])?["displayTypeName"]) { found = (type, [title]) }
                if let type = inner("linkEnumeration", "identifier"), let item = enums.first(where: { $0["identifier"] as? String == type }) {
                    found = (type, (item["cases"] as? [[String: Any]] ?? []).compactMap { key(($0["displayRepresentation"] as? [String: Any])?["title"]) })
                }
                guard let (type, names) = found, !names.isEmpty else { continue }
                types[name] = type
                if !values.contains(where: { $0.type == type }) { values.append((type, names)) }
            }
            for template in shortcut["phraseTemplates"] as? [[String: Any]] ?? [] {
                guard var phrase = template["key"] as? String else { continue }
                phrase = phrase.replacingOccurrences(of: "${applicationName}", with: "${+applicationName}")
                for (name, type) in types where phrase.contains("${\(name)}") {
                    phrase = phrase.replacingOccurrences(of: "${\(name)}", with: "${\(type)}")
                    if !intent.parameters.contains(type) { intent.parameters.append(type) }
                }
                intent.phrases.append(phrase)
                intent.samples += prefixes.flatMap { expand($0 + phrase) }
            }
            intent.parameters.sort()
            intents.append(intent)
        }
        negatives = prefixes.flatMap { prefix in refused.flatMap { expand(prefix + $0) } }
    }

    /// Un elenco YAML di testi, uno per riga.
    private static func list(_ kind: String, _ language: String, _ folder: URL) -> [String]? {
        guard let text = try? String(contentsOf: folder.appendingPathComponent("\(kind)/\(language).yaml"), encoding: .utf8) else { return nil }
        let items = text.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let line = line.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("-") else { return nil }
            let value = line.dropFirst().trimmingCharacters(in: .whitespaces)
            guard value.count > 1, let quote = value.first, quote == value.last, quote == "\"" || quote == "'" else { return value }
            let inner = String(value.dropFirst().dropLast())
            return quote == "'" ? inner.replacingOccurrences(of: "''", with: "'") : inner.replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
        }
        return items.isEmpty ? nil : items
    }

    private func expand(_ phrase: String) -> [String] {
        // `{parola }` è una parte facoltativa.
        if let group = phrase.range(of: #"(?<!\$)\{(?:[^{}]|\$\{[^{}]*\})*\}"#, options: .regularExpression) {
            return ["", String(phrase[group].dropFirst().dropLast())].flatMap { expand(phrase.replacingCharacters(in: group, with: $0)) }
        }
        return values.reduce([phrase.replacingOccurrences(of: "${+applicationName}", with: appName)]) { list, value in
            list.flatMap { text in text.contains("${\(value.type)}") ? value.names.map { text.replacingOccurrences(of: "${\(value.type)}", with: $0) } : [text] }
        }
    }

    // MARK: Scrittura

    var yaml: String {
        func quoted(_ text: String) -> String {
            let plain = text.range(of: #"^[\p{L}\p{N}+][\p{L}\p{N} +_./-]*$"#, options: .regularExpression) != nil && !text.hasSuffix(" ")
                && Double(text) == nil && !["true", "false", "yes", "no", "on", "off", "null", "y", "n"].contains(text.lowercased())
            return plain ? text : "'" + text.replacingOccurrences(of: "'", with: "''").replacingOccurrences(of: "\n", with: " ") + "'"
        }
        var out = "apiVersion: ssu/v1\nnlu:\n  shortcuts:\n    bundleIdentifier: \(quoted(bundleIdentifier))\n    intents:\n"
        func add(_ name: String, _ title: String?, _ phrases: [String]) {
            out += "    - metadata:\n        name: \(name)\n" + (title.map { "        title: \(quoted($0))\n" } ?? "")
            out += "      corpuses:\n        training:\n        - locale: \(language)\n          utterances:\n" + phrases.map { "          - \(quoted("{${+prefix} }" + $0))\n" }.joined()
        }
        for intent in intents { add(intent.name, intent.title, intent.phrases) }
        add("+negative", nil, ["${+standardAppShortcutNegatives}"])
        out += "variables:\n"
        // «synomyms» è scritto così anche da Xcode.
        func variable(_ name: String, _ type: String, _ value: String) { out += "- name: \(name)\n  type: ssu/\(type)\n  definitions:\n  - locale: \(language)\n    synomyms:\n\(value)" }
        func list(_ names: [String]) -> String { names.map { "    - \(quoted($0))\n" }.joined() }
        variable("+applicationName", "expansion", list([appName]))
        for value in values { variable(value.type, "parameter", list(value.names)) }
        for kind in ["prefix", "standardAppShortcutNegatives"] { variable("+\(kind)", "expansion", "      $ref: ssu://Resources/\(kind)/\(language).yaml\n") }
        return out
    }

    /// Il FlatBuffer con tutte le frasi per esteso, e il nome che lo identifica.
    func model(date: Date = Date()) -> (name: String, data: Data) {
        let sample = { (text: String) -> FlatValue in .table([.byte(1), .table([.string(text)])]) }
        let content = FlatValue.table([.string(bundleIdentifier), .list(intents.map { intent in
            .table([.string(intent.name), .list(intent.parameters.map { type in .table([.string(type), .string(values.first { $0.type == type }?.names.first ?? type)]) }), .list(intent.samples.map(sample))])
        }), .list(negatives.map(sample))])
        let name = SHA256.hash(data: content.encoded()).prefix(16).map { String(format: "%02x", $0) }.joined()
        let info = FlatValue.table([.string(name), .long(UInt64(date.timeIntervalSince1970)), .list([]), .string("1.0")])
        return (name, FlatValue.table([.short(1), info, .string(language), .list([.table([.none, .list([content])])])]).encoded())
    }

    func files() throws -> [(String, Data)] {
        let model = model()
        guard let packed = LZFSE.compress(model.data) else { throw OnDeviceError("Non riesco a comprimere le frasi di Siri.") }
        return [("root.ssu.yaml", Data(yaml.utf8)), ("nlu/nlu.lzfse", packed), ("nlu/\(model.name).version", Data([0]))]
    }
}

/// Il formato FlatBuffers: ogni tabella rimanda in avanti ai suoi valori.
indirect enum FlatValue {
    case none, byte(UInt8), short(UInt16), long(UInt64), string(String), list([FlatValue]), table([FlatValue])

    private var size: Int {
        switch self {
        case .none: 0
        case .byte: 1
        case .short: 2
        case .long: 8
        case .string, .list, .table: 4
        }
    }

    func encoded() -> Data {
        var data = Data(count: 4)
        let start = write(into: &data)
        data.set(UInt32(start), at: 0)
        while !data.count.isMultiple(of: 4) { data.append(0) }
        return data
    }

    /// Restituisce la posizione a cui puntano gli altri valori.
    private func write(into data: inout Data) -> Int {
        func align(_ size: Int, after extra: Int = 0) { while !(data.count + extra).isMultiple(of: size) { data.append(0) } }
        func link(_ value: FlatValue, at slot: Int) { let target = value.write(into: &data); data.set(UInt32(target - slot), at: slot) }
        switch self {
        case .none, .byte, .short, .long: return data.count
        case .string(let text):
            align(4)
            let start = data.count
            data.append(little: UInt32(text.utf8.count))
            data.append(contentsOf: Array(text.utf8) + [0])
            return start
        case .list(let items):
            align(4)
            let start = data.count
            data.append(little: UInt32(items.count))
            data.append(Data(count: items.count * 4))
            for (index, item) in items.enumerated() { link(item, at: start + 4 + index * 4) }
            return start
        case .table(let fields):
            var offsets = [Int](repeating: 0, count: fields.count), length = 4
            for index in fields.indices.sorted(by: { (fields[$0].size, $1) > (fields[$1].size, $0) }) where fields[index].size > 0 {
                let size = fields[index].size
                length = (length + size - 1) / size * size
                offsets[index] = length
                length += size
            }
            let head = 4 + fields.count * 2
            align(8, after: head)
            data.append(little: UInt16(head))
            data.append(little: UInt16(length))
            for offset in offsets { data.append(little: UInt16(offset)) }
            let start = data.count
            data.append(little: UInt32(head))
            data.append(Data(count: length - 4))
            for (index, field) in fields.enumerated() where offsets[index] > 0 {
                let slot = start + offsets[index]
                switch field {
                case .byte(let value): data[slot] = value
                case .short(let value): data.set(value, at: slot)
                case .long(let value): data.set(value, at: slot)
                default: link(field, at: slot)
                }
            }
            return start
        }
    }
}

private extension Data {
    mutating func set<T: FixedWidthInteger>(_ value: T, at index: Int) {
        Swift.withUnsafeBytes(of: value.littleEndian) { replaceSubrange(index..<index + $0.count, with: $0) }
    }
}
