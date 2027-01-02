import Foundation

/// `PlistBuddy`, `plutil` e `defaults`: leggono e cambiano i file plist.
enum PlistTools {
    private struct Failure: Error { let message: String }

    private static func load(_ data: Data) -> (value: Any, format: PropertyListSerialization.PropertyListFormat)? {
        var format = PropertyListSerialization.PropertyListFormat.xml
        guard let value = try? PropertyListSerialization.propertyList(from: data, format: &format) else { return nil }
        return (value, format == .binary ? .binary : .xml)
    }

    private static func isBool(_ value: Any) -> Bool {
        #if canImport(Darwin)
        return CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID()
        #else
        return type(of: value) == Bool.self || (value as? NSNumber).map { String(cString: $0.objCType) == "c" } ?? false
        #endif
    }

    /// Il valore scritto nel tipo richiesto, come fanno `Add` e `-insert`.
    private static func value(_ text: String, type: String) throws -> Any {
        switch type {
        case "string": return text
        case "bool": return Node.isTrue(text)
        case "integer": guard let number = Int(text.trimmingCharacters(in: .whitespaces)) else { throw Failure(message: "Unrecognized Integer Format") }; return number
        case "real", "float": guard let number = Double(text) else { throw Failure(message: "Unrecognized Real Format") }; return number
        case "array": return [Any]()
        case "dict", "dictionary": return [String: Any]()
        default: throw ShellUnsupported(detail: "un valore plist di tipo \(type)")
        }
    }

    // MARK: Percorsi

    /// - change: riceve il valore di adesso (nil se manca) e restituisce quello nuovo (nil per toglierlo).
    private static func update(_ root: Any, _ path: ArraySlice<String>, _ change: (Any?) throws -> Any?, missing: (String) -> Failure) throws -> Any? {
        guard let key = path.first else { return try change(root) }
        let rest = path.dropFirst()
        if var dictionary = root as? [String: Any] {
            if rest.isEmpty { dictionary[key] = try change(dictionary[key]) } else {
                guard let inner = dictionary[key] else { throw missing(key) }
                dictionary[key] = try update(inner, rest, change, missing: missing)
            }
            return dictionary
        }
        guard var list = root as? [Any] else { throw missing(key) }
        // Un indice oltre la fine aggiunge in fondo.
        guard let index = key.isEmpty ? list.count : Int(key), index >= 0 else { throw missing(key) }
        if index < list.count {
            if let new = rest.isEmpty ? try change(list[index]) : try update(list[index], rest, change, missing: missing) { list[index] = new } else { list.remove(at: index) }
        } else {
            guard rest.isEmpty, let new = try change(nil) else { throw missing(key) }
            list.append(new)
        }
        return list
    }

    private static func find(_ root: Any, _ path: [String]) -> Any? {
        path.reduce(root as Any?) { value, key in
            if let dictionary = value as? [String: Any] { return dictionary[key] }
            guard let list = value as? [Any], let index = Int(key), list.indices.contains(index) else { return nil }
            return list[index]
        }
    }

    // MARK: PlistBuddy

    static func buddy(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        var commands: [String] = [], path: String?, words = a[...], asXML = false
        while let word = words.popFirst() {
            if word == "-c" { guard let command = words.popFirst() else { return 1 }; commands.append(command) } else if word == "-x" { asXML = true } else if word.hasPrefix("-") { throw ShellUnsupported(detail: "PlistBuddy \(word)") } else { path = word }
        }
        guard let path, !commands.isEmpty else { throw ShellUnsupported(detail: "PlistBuddy senza -c") }
        let url = shell.url(path)
        var root: Any = [String: Any](), format = PropertyListSerialization.PropertyListFormat.xml, isChanged = false, code: Int32 = 0
        if let data = shell.files.read(url) {
            guard let loaded = load(data) else { streams.output.write("Error Reading File: \(path)\n"); return 1 }
            (root, format) = (loaded.value, loaded.format)
        } else { streams.output.write("File Doesn't Exist, Will Create: \(path)\n"); isChanged = true }
        for text in commands {
            do {
                var parts = Self.words(text)[...]
                let command = parts.popFirst()?.lowercased() ?? "", entry = parts.popFirst() ?? ""
                let keys = Self.keys(entry)
                func missing(_ verb: String) -> (String) -> Failure { { _ in Failure(message: "\(verb): Entry, \"\(entry)\", Does Not Exist") } }
                switch command {
                case "print":
                    guard let value = find(root, keys) else { throw missing("Print")("") }
                    if asXML { streams.output.write(try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0)) } else { streams.output.write(try describe(value, "") + "\n") }
                case "set":
                    let new = remainder(text, 2)
                    root = try update(root, keys[...], { old in
                        guard let old else { throw missing("Set")("") }
                        if old is [Any] || old is [String: Any] { throw Failure(message: "Set: Cannot Perform Set On Containers") }
                        if old is Date || old is Data { throw ShellUnsupported(detail: "PlistBuddy Set su una data") }
                        return old is String ? new : isBool(old) ? Node.isTrue(new) : (old as? NSNumber).map { CFNumberIsReal($0) } ?? false ? try value(new, type: "real") : try value(new, type: "integer")
                    }, missing: missing("Set")) ?? root
                    isChanged = true
                case "add":
                    guard let type = parts.first?.lowercased() else { throw Failure(message: "Add: Missing Type") }
                    let new = try value(remainder(text, 3), type: type)
                    guard !keys.isEmpty else { throw Failure(message: "Add: \"\" Entry Already Exists") }
                    if keys.count > 0, find(root, Array(keys.dropLast())) as? [Any] == nil, find(root, keys) != nil { throw Failure(message: "Add: \"\(entry)\" Entry Already Exists") }
                    // Le cartelle intermedie si creano, e in un elenco si inserisce prima.
                    root = try insert(root, keys[...], new, entry)
                    isChanged = true
                case "delete":
                    guard !keys.isEmpty, find(root, keys) != nil else { throw missing("Delete")("") }
                    root = try update(root, keys[...], { _ in nil }, missing: missing("Delete")) ?? root
                    isChanged = true
                case "clear": root = try value("", type: entry.isEmpty ? "dict" : entry.lowercased()); isChanged = true
                case "save": break
                case "merge":
                    guard let data = shell.files.read(shell.url(entry)), let other = load(data)?.value else { throw Failure(message: "Merge: Error Reading File: \(entry)") }
                    let place = Self.keys(parts.first ?? "")
                    root = try update(root, place[...], { old in
                        // Le chiavi già presenti restano com'erano.
                        if let old = old as? [String: Any], let other = other as? [String: Any] { return old.merging(other) { old, _ in old } }
                        if let old = old as? [Any], let other = other as? [Any] { return old + other }
                        throw ShellUnsupported(detail: "PlistBuddy Merge")
                    }, missing: missing("Merge")) ?? root
                    isChanged = true
                default: throw ShellUnsupported(detail: "PlistBuddy \(command)")
                }
            } catch let error as Failure { streams.error.write(error.message + "\n"); code = 1 }
        }
        if isChanged {
            let data = try PropertyListSerialization.data(fromPropertyList: root, format: format, options: 0)
            guard try shell.files.write(data, to: url) else { return ShellTools.fail("PlistBuddy", path, streams) }
        }
        return code
    }

    private static func insert(_ root: Any, _ keys: ArraySlice<String>, _ new: Any, _ entry: String) throws -> Any {
        guard let key = keys.first else { return new }
        if var dictionary = root as? [String: Any] {
            dictionary[key] = try insert(keys.count == 1 ? new : dictionary[key] ?? [String: Any](), keys.dropFirst(), new, entry)
            return dictionary
        }
        guard var list = root as? [Any], let index = key.isEmpty ? list.count : Int(key), index >= 0 else { throw Failure(message: "Add: Can't Add Entry, \"\(entry)\", to Parent") }
        if keys.count == 1 { list.insert(new, at: min(index, list.count)) } else if index < list.count { list[index] = try insert(list[index], keys.dropFirst(), new, entry) } else { list.append(try insert([String: Any](), keys.dropFirst(), new, entry)) }
        return list
    }

    private static func keys(_ entry: String) -> [String] {
        var out: [String] = [], current = "", isEscaped = false
        for c in entry.hasPrefix(":") ? String(entry.dropFirst()) : entry { if isEscaped { current.append(c); isEscaped = false } else if c == "\\" { isEscaped = true } else if c == ":" { out.append(current); current = "" } else { current.append(c) } }
        return entry.isEmpty || entry == ":" ? [] : out + [current]
    }

    /// Le parole con dove iniziano nel testo.
    private static func ranges(_ text: String) -> [(word: String, start: String.Index)] {
        var out: [(String, String.Index)] = [], current = "", start: String.Index?, quote: Character?, index = text.startIndex
        while index < text.endIndex {
            let c = text[index]
            if c == "\\", text.index(after: index) < text.endIndex {
                let next = text[text.index(after: index)]
                if start == nil { start = index }
                current += next == ":" ? "\\:" : String(next)
                index = text.index(after: index)
            } else if let open = quote { if c == open { quote = nil } else { current.append(c) } } else if c == "\"" || c == "'" { quote = c; if start == nil { start = index } } else if c == " " || c == "\t" { if let begin = start { out.append((current, begin)) }; current = ""; start = nil } else { if start == nil { start = index }; current.append(c) }
            index = text.index(after: index)
        }
        if let start { out.append((current, start)) }
        return out
    }
    private static func words(_ text: String) -> [String] { ranges(text).map(\.word) }

    /// Il valore di `Set` è tutto ciò che segue, spazi compresi.
    private static func remainder(_ text: String, _ count: Int) -> String {
        let all = ranges(text)
        guard all.count > count else { return "" }
        if all.count == count + 1 { return all[count].word.replacingOccurrences(of: "\\:", with: ":") }
        return String(text[all[count].start...]).filter { $0 != "\"" && $0 != "'" }.replacingOccurrences(of: "\\", with: "")
    }

    private static func CFNumberIsReal(_ number: NSNumber) -> Bool { ["d", "f"].contains(String(cString: number.objCType)) }

    private static func describe(_ value: Any, _ indent: String) throws -> String {
        if let text = value as? String { return text }
        if isBool(value) { return (value as? Bool ?? false) ? "true" : "false" }
        if let list = value as? [Any] { return "Array {\n" + (try list.map { "\(indent)    \(try describe($0, indent + "    "))\n" }).joined() + indent + "}" }
        if let dictionary = value as? [String: Any] { return "Dict {\n" + (try dictionary.sorted { $0.key < $1.key }.map { "\(indent)    \($0.key) = \(try describe($0.value, indent + "    "))\n" }).joined() + indent + "}" }
        if let number = value as? NSNumber { return CFNumberIsReal(number) ? String(format: "%f", number.doubleValue) : number.stringValue }
        throw ShellUnsupported(detail: "PlistBuddy Print di una data")
    }

    // MARK: plutil

    static func plutil(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        var words = a[...]
        guard let command = words.popFirst() else { return 1 }
        /// `chiave.altra`, con `\.` per un punto nel nome.
        func path(_ text: String) -> [String] { text.replacingOccurrences(of: "\\.", with: "\u{1}").components(separatedBy: ".").map { $0.replacingOccurrences(of: "\u{1}", with: ".") } }
        func take() throws -> String { guard let word = words.popFirst() else { throw ShellUnsupported(detail: "plutil \(command)") }; return word }
        func open(_ name: String) throws -> (value: Any, format: PropertyListSerialization.PropertyListFormat)? { shell.files.read(shell.url(name)).flatMap(load) }
        func save(_ value: Any, _ format: PropertyListSerialization.PropertyListFormat, _ name: String, _ output: String?) throws -> Int32 {
            let data = try PropertyListSerialization.data(fromPropertyList: value, format: format, options: 0)
            if output == "-" { streams.output.write(data); return 0 }
            return try shell.files.write(data, to: shell.url(output ?? name)) ? 0 : ShellTools.fail("plutil", output ?? name, streams)
        }
        func output() throws -> String? { guard words.first == "-o" else { return nil }; words.removeFirst(); return try take() }
        switch command {
        case "-lint": let name = try take(); guard try open(name) != nil else { return ShellTools.fail(name, "", streams, "invalid") }; streams.output.write("\(name): OK\n"); return 0
        case "-create":
            let kind = try take(), name = try take()
            guard let format: PropertyListSerialization.PropertyListFormat = ["xml1": .xml, "binary1": .binary][kind], words.isEmpty else { throw ShellUnsupported(detail: "plutil -create \(kind)") }
            return try save([String: Any](), format, name, nil)
        case "-convert":
            let kind = try take(), target = try output()
            if words.first == "--" { words.removeFirst() }
            guard let format: PropertyListSerialization.PropertyListFormat = ["xml1": .xml, "binary1": .binary][kind], words.count == 1 else { throw ShellUnsupported(detail: "plutil -convert \(kind)") }
            let name = try take()
            guard let file = try open(name) else { return ShellTools.fail(name, "", streams, "file does not exist or is not readable") }
            return try save(file.value, format, name, target)
        case "-replace", "-insert", "-remove":
            let keys = path(try take())
            var new: Any?
            if command != "-remove" {
                let kind = String(try take().dropFirst())
                new = try value(kind == "array" || kind == "dictionary" ? "" : try take(), type: kind)
            }
            let target = try output(), name = try take()
            guard words.isEmpty else { throw ShellUnsupported(detail: "plutil \(command)") }
            guard let file = try open(name) else { return ShellTools.fail(name, "", streams, "file does not exist or is not readable") }
            let old = find(file.value, keys)
            if (command == "-insert" && old != nil) || (command == "-remove" && old == nil) { return ShellTools.fail(name, "", streams, "Could not modify plist, error: \(keys.joined(separator: "."))") }
            do { return try save(try update(file.value, keys[...], { _ in new }, missing: { Failure(message: $0) }) ?? file.value, file.format, name, target) } catch let error as Failure { return ShellTools.fail(name, error.message, streams, "No value at that key path") }
        case "-extract":
            let keys = path(try take()), kind = try take(), target = try output(), name = try take()
            guard kind == "raw", target == nil || target == "-", words.isEmpty else { throw ShellUnsupported(detail: "plutil -extract \(kind)") }
            guard let value = try open(name).flatMap({ find($0.value, keys) }) else { return ShellTools.fail(name, "", streams, "Could not extract value, error: No value at that key path") }
            guard !(value is [Any]), !(value is [String: Any]) else { throw ShellUnsupported(detail: "plutil -extract di un elenco") }
            streams.output.write(try describe(value, "") + "\n")
            return 0
        default: throw ShellUnsupported(detail: "plutil \(command)")
        }
    }

    // MARK: defaults

    static func defaults(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        guard a.count >= 3, a[1].hasPrefix("/") else { throw ShellUnsupported(detail: "defaults \(a.first ?? "")") }
        let path = a[1].hasSuffix(".plist") ? a[1] : a[1] + ".plist", url = shell.url(path), file = shell.files.read(url).flatMap(load), key = a[2]
        guard var root = (file?.value ?? [String: Any]()) as? [String: Any] else { throw ShellUnsupported(detail: "defaults") }
        switch a[0] {
        case "read" where a.count == 3:
            guard let value = root[key] else { return ShellTools.fail("defaults", key, streams, "does not exist") }
            guard value is String || value is NSNumber || isBool(value) else { throw ShellUnsupported(detail: "defaults read di un elenco") }
            streams.output.write((isBool(value) ? (value as? Bool ?? false) ? "1" : "0" : (value as? String) ?? "\(value)") + "\n")
            return 0
        case "write" where a.count == 4: root[key] = a[3]
        case "write" where a.count == 5:
            guard let type = ["-string": "string", "-bool": "bool", "-boolean": "bool", "-int": "integer", "-integer": "integer", "-float": "real"][a[3]] else { throw ShellUnsupported(detail: "defaults write \(a[3])") }
            do { root[key] = try value(a[4], type: type) } catch let error as Failure { return ShellTools.fail("defaults", error.message, streams) }
        case "delete" where a.count == 3: root[key] = nil
        default: throw ShellUnsupported(detail: "defaults \(a[0])")
        }
        // `defaults` riscrive sempre in formato binario.
        return try shell.files.write(try PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0), to: url) ? 0 : ShellTools.fail("defaults", path, streams)
    }
}
