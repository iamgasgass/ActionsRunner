import Foundation

/// Impostazioni di build a livelli, dal meno al più specifico, con l'espansione di `$(NOME)` e `$(inherited)`.
struct BuildSettings: Sendable {
    private(set) var levels: [[String: String]] = []
    private static let maxDepth = 12

    init() {}

    /// Aggiunge un livello che prevale sui precedenti, risolvendo le chiavi condizionali come `NOME[sdk=iphoneos*]`.
    mutating func push(_ values: [String: String], configuration: String) {
        var level: [String: String] = [:]
        // Prima le chiavi semplici, poi quelle condizionali che valgono qui, in ordine stabile.
        for (key, value) in values where !key.contains("[") { level[key] = value }
        for (key, value) in values.sorted(by: { $0.key < $1.key }) where key.contains("[") {
            let parts = key.split(separator: "[").map(String.init)
            let holds = parts.dropFirst().allSatisfy { Self.holds(String($0.drop { $0 == "]" }.prefix { $0 != "]" }), configuration: configuration) }
            // `$(inherited)` comprende il valore senza condizioni scritto accanto.
            if holds { level[parts[0]] = level[parts[0]].map { value.replacingOccurrences(of: "$(inherited)", with: $0) } ?? value }
        }
        levels.append(level)
    }

    /// Aggiunge valori predefiniti sotto a tutti gli altri.
    mutating func pushDefaults(_ values: [String: String]) { levels.insert(values, at: 0) }

    private static func holds(_ condition: String, configuration: String) -> Bool {
        condition.split(separator: ",").allSatisfy { part in
            let pair = part.split(separator: "=", maxSplits: 1).map(String.init)
            guard pair.count == 2 else { return false }
            let glob = Glob(pair[1])
            switch pair[0] {
            case "sdk": return glob.matches("iphoneos") || glob.matches("iphoneos27.2")
            case "arch": return glob.matches("arm64")
            case "config": return glob.matches(configuration)
            default: return false
            }
        }
    }

    subscript(key: String) -> String? { value(key, below: levels.count, depth: 0) }

    func isTrue(_ key: String) -> Bool { self[key].map(Node.isTrue) ?? false }

    /// Il valore diviso in parole, rispettando virgolette e `\ `.
    func words(_ key: String) -> [String] { self[key].map(Self.split) ?? [] }

    func expand(_ text: String) -> String { expand(text, key: nil, below: levels.count, depth: 0) }

    /// I nomi definiti a qualunque livello.
    var keys: Set<String> { Set(levels.flatMap(\.keys)) }

    private func value(_ key: String, below limit: Int, depth: Int) -> String? {
        guard depth < Self.maxDepth else { return nil }
        for index in stride(from: limit - 1, through: 0, by: -1) {
            if let raw = levels[index][key] { return expand(raw, key: key, below: index, depth: depth + 1) }
        }
        return nil
    }

    private func expand(_ text: String, key: String?, below limit: Int, depth: Int) -> String {
        guard depth < Self.maxDepth, text.contains("$") else { return text }
        var out = ""
        var rest = Substring(text)
        while let dollar = rest.firstIndex(of: "$") {
            out += rest[..<dollar]
            let after = rest[rest.index(after: dollar)...]
            guard let open = after.first, open == "(" || open == "{", let end = Self.close(after, open: open) else {
                out += "$"; rest = after; continue
            }
            // Il nome può a sua volta contenere un riferimento: `$(VALORE_$(CONFIGURATION))`.
            let inner = expand(String(after[after.index(after: after.startIndex)..<end]), key: key, below: limit, depth: depth + 1)
            var operators = inner.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            let name = operators.removeFirst()
            var resolved: String?
            if name == "inherited" {
                resolved = key.flatMap { value($0, below: limit, depth: depth) }
            } else if name == key {
                resolved = value(name, below: limit, depth: depth)
            } else {
                resolved = value(name, below: levels.count, depth: depth + 1)
            }
            for op in operators { resolved = Self.apply(op, to: resolved) }
            out += resolved ?? ""
            rest = after[after.index(after: end)...]
        }
        return (out + rest).trimmingCharacters(in: .whitespaces)
    }

    private static func close(_ text: Substring, open: Character) -> Substring.Index? {
        let shut: Character = open == "(" ? ")" : "}"
        var depth = 0
        for index in text.indices {
            if text[index] == open { depth += 1 } else if text[index] == shut { depth -= 1; if depth == 0 { return index } }
        }
        return nil
    }

    private static func apply(_ op: String, to value: String?) -> String? {
        if op.hasPrefix("default=") { return value?.isEmpty == false ? value : String(op.dropFirst(8)) }
        guard let value else { return nil }
        switch op {
        case "lower": return value.lowercased()
        case "upper": return value.uppercased()
        case "rfc1034identifier": return String(value.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == ".") ? $0 : "-" })
        case "c99extidentifier", "identifier": return value.isEmpty ? "" : moduleName(value)
        case "base": return ((value as NSString).lastPathComponent as NSString).deletingPathExtension
        case "file": return (value as NSString).lastPathComponent
        case "dir": return (value as NSString).deletingLastPathComponent
        default: return value
        }
    }

    /// Un identificatore Swift ricavato da un nome qualunque, come fa Xcode per `PRODUCT_MODULE_NAME`.
    static func moduleName(_ text: String) -> String {
        var out = String(text.map { $0 == "_" || ($0.isLetter || $0.isNumber) ? $0 : "_" })
        if out.first?.isNumber == true { out = "_" + out }
        return out.isEmpty ? "App" : out
    }

    static func split(_ text: String) -> [String] {
        var words: [String] = [], current = "", quote: Character?, started = false
        var iterator = text.makeIterator()
        while let c = iterator.next() {
            if c == "\\" { if let next = iterator.next() { current.append(next); started = true }; continue }
            if let open = quote { if c == open { quote = nil } else { current.append(c) }; continue }
            if c == "\"" || c == "'" { quote = c; started = true; continue }
            if c.isWhitespace { if started || !current.isEmpty { words.append(current) }; current = ""; started = false; continue }
            current.append(c)
        }
        if started || !current.isEmpty { words.append(current) }
        return words
    }

    // MARK: xcconfig

    /// Legge un `.xcconfig` seguendo gli `#include` senza uscire da `root`.
    static func xcconfig(at url: URL, root: URL, overlay: URL? = nil, depth: Int = 0) -> [String: String] {
        guard depth < 8, ProjectPaths.isInside(url, root: root) || overlay.map({ ProjectPaths.isInside(url, root: $0) }) == true else { return [:] }
        let own = ProjectPaths.onDisk(url, root: root), url = FileManager.default.fileExists(atPath: own.path) ? own : ProjectPaths.prepared(url, root: root, overlay: overlay) ?? url
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var result: [String: String] = [:]
        for raw in text.split(whereSeparator: \.isNewline) {
            var line = String(raw)
            if let comment = line.range(of: "//") { line = String(line[..<comment.lowerBound]) }
            line = line.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#include") {
                let parts = line.split(separator: "\"", omittingEmptySubsequences: false)
                guard parts.count >= 2 else { continue }
                let included = url.deletingLastPathComponent().appendingPathComponent(String(parts[1]))
                result.merge(xcconfig(at: included, root: root, overlay: overlay, depth: depth + 1)) { _, new in new }
                continue
            }
            // `NOME[sdk=x*] = valore`: il primo "=" utile è fuori dalle parentesi quadre.
            var brackets = 0
            guard let equals = line.firstIndex(where: { c in
                if c == "[" { brackets += 1 } else if c == "]" { brackets -= 1 }
                return c == "=" && brackets == 0
            }) else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { continue }
            let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            // `$(inherited)` in uno stesso file si riferisce al valore già letto.
            result[key] = result[key].map { value.replacingOccurrences(of: "$(inherited)", with: $0) } ?? value
        }
        return result
    }
}

enum ProjectPaths {
    /// Foundation toglie "/private" solo dai percorsi che esistono già: senza questo passo un file ancora da creare sembrerebbe
    /// fuori dalla sua cartella. Succede in LiveContainer, dove la cartella temporanea inizia con "/private/var".
    static func canonical(_ url: URL) -> String {
        let path = url.standardizedFileURL.path
        return ["/private/var/", "/private/tmp/", "/private/etc/"].contains(where: path.hasPrefix) ? String(path.dropFirst(8)) : path
    }

    /// Vero se `url`, risolti `..` e collegamenti simbolici, resta dentro `root`: i progetti importati non sono fidati.
    static func isInside(_ url: URL, root: URL) -> Bool {
        let base = canonical(root.resolvingSymlinksInPath()), path = canonical(url.resolvingSymlinksInPath())
        return path == base || path.hasPrefix(base.hasSuffix("/") ? base : base + "/")
    }

    /// Dove porta davvero `url`, scritto a partire da `root`; nil se esce da lì.
    static func real(_ url: URL, root: URL) -> URL? {
        let base = canonical(root.resolvingSymlinksInPath()), path = canonical(url.resolvingSymlinksInPath())
        if path == base { return root }
        return path.hasPrefix(base + "/") ? root.appendingPathComponent(String(path.dropFirst(base.count + 1))) : nil
    }

    /// Lo stesso percorso tra i file preparati su GitHub, se lì esiste.
    static func prepared(_ url: URL, root: URL, overlay: URL?) -> URL? {
        guard let overlay, canonical(url).hasPrefix(canonical(root) + "/") else { return nil }
        let other = overlay.appendingPathComponent(relative(url, to: root))
        return isInside(other, root: overlay) && FileManager.default.fileExists(atPath: other.path) ? other : nil
    }

    /// Il percorso come è scritto sul disco. Il Mac non distingue maiuscole e minuscole, l'iPhone sì: un progetto può indicare
    /// `Pods/Rete.swift` e avere `pods/rete.swift`, o i file divisi fra le due cartelle. Se non c'è, resta com'è.
    static func onDisk(_ url: URL, root: URL) -> URL {
        let url = url.standardizedFileURL
        guard !FileManager.default.fileExists(atPath: url.path), canonical(url).hasPrefix(canonical(root) + "/") else { return url }
        func find(_ folder: URL, _ parts: ArraySlice<Substring>) -> URL? {
            guard let part = parts.first else { return folder }
            let exact = folder.appendingPathComponent(String(part)), rest = parts.dropFirst()
            if FileManager.default.fileExists(atPath: exact.path), let found = find(exact, rest) { return found }
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return nil }
            return names.sorted().lazy.filter { $0 != part && $0.compare(part, options: .caseInsensitive) == .orderedSame }.compactMap { find(folder.appendingPathComponent($0), rest) }.first
        }
        return find(root, relative(url, to: root).split(separator: "/")[...])?.standardizedFileURL ?? url
    }

    /// Percorso relativo a `root`, per i messaggi.
    static func relative(_ url: URL, to root: URL) -> String {
        let base = canonical(root), path = canonical(url)
        return path.hasPrefix(base + "/") ? String(path.dropFirst(base.count + 1)) : url.lastPathComponent
    }

    static func isDirectory(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
    }
}
