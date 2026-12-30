import Foundation

/// `protoc` avvia i suoi plugin come altri programmi, che iOS non permette. Il protocollo però è semplice: qui `protoc` descrive i file `.proto`,
/// il plugin riceve quella descrizione e risponde con i file da scrivere.
struct ProtocTool {
    /// Un'uscita affidata a un plugin.
    struct Output: Equatable {
        let name: String
        let program: String
        var folder: String
        var options: [String]
    }

    private(set) var outputs: [Output] = []
    /// Gli argomenti da lasciare a `protoc`.
    private(set) var rest: [String] = []
    private(set) var files: [String] = []
    private(set) var roots: [String] = []
    /// `protoc` ha altro da fare, oltre a rispondere ai plugin.
    private(set) var hasOwnWork = false

    /// nil se nessun plugin è coinvolto.
    init?(_ arguments: [String]) {
        var programs: [String: String] = [:], folders: [(String, String)] = [], options: [String: [String]] = [:]
        var words = arguments[...]
        while let word = words.popFirst() {
            guard word.hasPrefix("-") else { files.append(word); continue }
            if word.hasPrefix("-I") {
                let path = word.count > 2 ? String(word.dropFirst(2)) : words.popFirst() ?? ""
                roots.append(path)
                rest.append("-I" + path)
                continue
            }
            let parts = word.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init), name = parts[0]
            func value() -> String { parts.count == 2 ? parts[1] : words.popFirst() ?? "" }
            if name == "--proto_path" { let path = value(); roots.append(path); rest.append("-I" + path) }
            else if name == "--plugin" {
                let text = value(), pieces = text.split(separator: "=", maxSplits: 1).map(String.init)
                programs[pieces.count == 2 ? pieces[0] : (text as NSString).lastPathComponent] = pieces.last
            }
            else if name.hasPrefix("--"), name.hasSuffix("_out"), name != "--descriptor_set_out", name != "--dependency_out" { folders.append((String(name.dropFirst(2).dropLast(4)), value())) }
            else if name.hasPrefix("--"), name.hasSuffix("_opt") { options[String(name.dropFirst(2).dropLast(4)), default: []].append(value()) }
            else {
                if name == "--descriptor_set_out" || name == "--dependency_out" { hasOwnWork = true }
                rest.append(word)
            }
        }
        for (name, text) in folders {
            guard let program = programs["protoc-gen-\(name)"] else {
                // Una lingua che `protoc` conosce da sé.
                hasOwnWork = true
                rest += ["--\(name)_out=\(text)"] + (options[name] ?? []).map { "--\(name)_opt=\($0)" }
                continue
            }
            // Prima della cartella possono esserci delle opzioni: `Visibility=Public:cartella`.
            let split = text.lastIndex(of: ":")
            outputs.append(.init(name: name, program: program, folder: split.map { String(text[text.index(after: $0)...]) } ?? text, options: (split.map { [String(text[..<$0])] } ?? []) + (options[name] ?? [])))
        }
        guard !outputs.isEmpty, !files.isEmpty else { return nil }
    }

    /// Gli argomenti con cui `protoc` scrive in `file` la descrizione dei `.proto` e di quelli che importano.
    func describing(to file: String) -> [String] {
        rest.filter { !["--descriptor_set_out", "--dependency_out"].contains($0.split(separator: "=").first.map(String.init) ?? "") && !$0.contains("_out=") && !$0.contains("_opt=") && !["--include_imports", "--include_source_info"].contains($0) }
            + ["--descriptor_set_out=\(file)", "--include_imports", "--include_source_info"] + files
    }

    /// Il messaggio `CodeGeneratorRequest`.
    func request(_ output: Output, descriptors: Data, folder: URL) throws -> Data {
        let all = try Wire.fields(descriptors).filter { $0.number == 1 }.map(\.data)
        let names = try all.map { String(decoding: try Wire.fields($0).first { $0.number == 1 }?.data ?? Data(), as: UTF8.self) }
        func absolute(_ path: String) -> String { ProjectPaths.canonical(URL(fileURLWithPath: path.hasPrefix("/") ? path : folder.path + "/" + path)) }
        let bases = (roots.isEmpty ? ["."] : roots).map(absolute)
        var request = Data(), wanted: [Data] = []
        for file in files {
            let path = absolute(file)
            // Un file ha il nome che gli danno le cartelle in cui si cerca.
            guard let index = names.firstIndex(where: { name in bases.contains { $0 + "/" + name == path } }) ?? names.firstIndex(of: file) else { throw ShellUnsupported(detail: "protoc con \(file)") }
            request += Wire.field(1, Data(names[index].utf8))
            wanted.append(all[index])
        }
        if !output.options.isEmpty { request += Wire.field(2, Data(output.options.joined(separator: ",").utf8)) }
        for item in all { request += Wire.field(15, item) }
        for item in wanted { request += Wire.field(17, item) }
        return request
    }

    /// I file scritti in un messaggio `CodeGeneratorResponse`.
    static func answer(_ data: Data) throws -> (files: [(name: String, content: Data)], error: String?) {
        var files: [(name: String, content: Data)] = [], error: String?
        for field in try Wire.fields(data) {
            if field.number == 1 { error = String(decoding: field.data, as: UTF8.self) }
            guard field.number == 15 else { continue }
            let parts = try Wire.fields(field.data), name = parts.last { $0.number == 1 }.map { String(decoding: $0.data, as: UTF8.self) } ?? "", content = parts.last { $0.number == 15 }?.data ?? Data()
            if parts.contains(where: { $0.number == 2 && !$0.data.isEmpty }) { throw ShellUnsupported(detail: "un plugin di protoc che completa i file di un altro") }
            // Senza nome continua il file precedente.
            if name.isEmpty, !files.isEmpty { files[files.count - 1].content += content } else { files.append((name, content)) }
        }
        return (files, error)
    }

    /// Il formato dei messaggi di Protocol Buffers: solo ciò che serve qui.
    enum Wire {
        static func number(_ value: Int) -> Data {
            var value = value, out = Data()
            repeat { out.append(UInt8(value & 127) | (value > 127 ? 128 : 0)); value >>= 7 } while value > 0
            return out
        }
        static func field(_ number: Int, _ data: Data) -> Data { self.number(number << 3 | 2) + self.number(data.count) + data }

        /// I campi di un messaggio; dei numeri non serve il valore.
        static func fields(_ data: Data) throws -> [(number: Int, data: Data)] {
            let bytes = [UInt8](data), broken = OnDeviceError("Un messaggio di protoc non si legge.")
            var at = 0, result: [(number: Int, data: Data)] = []
            func next() throws -> Int {
                var value: UInt64 = 0
                for shift in stride(from: UInt64(0), to: 70, by: 7) {
                    guard at < bytes.count else { throw broken }
                    let byte = bytes[at]
                    at += 1
                    if shift < 64 { value |= UInt64(byte & 127) << shift }
                    if byte < 128 { return Int(truncatingIfNeeded: value) }
                }
                throw broken
            }
            while at < bytes.count {
                let tag = try next(), size: Int
                switch tag & 7 {
                case 0: _ = try next(); size = 0
                case 1: size = 8
                case 2: size = try next()
                case 5: size = 4
                default: throw broken
                }
                guard size >= 0, size <= bytes.count - at else { throw broken }
                result.append((tag >> 3, Data(bytes[at..<(at + size)])))
                at += size
            }
            return result
        }
    }
}
