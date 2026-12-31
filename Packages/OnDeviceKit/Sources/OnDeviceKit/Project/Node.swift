import Foundation

/// Valore generico letto da un file di progetto (YAML di XcodeGen o `project.pbxproj`).
public indirect enum Node: Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([Node])
    case dictionary([String: Node])

    subscript(key: String) -> Node? {
        guard case .dictionary(let values) = self else { return nil }
        let value = values[key]
        return value == .null ? nil : value
    }

    var dictionary: [String: Node]? { if case .dictionary(let v) = self { v } else { nil } }
    var array: [Node]? { if case .array(let v) = self { v } else { nil } }

    /// Il testo di un valore semplice; i booleani diventano `YES`/`NO` come in Xcode.
    var string: String? {
        switch self {
        case .string(let v): v
        case .bool(let v): v ? "YES" : "NO"
        case .number(let v): v == v.rounded() && abs(v) < 1e15 ? String(Int(v)) : String(v)
        default: nil
        }
    }

    var double: Double? { if case .number(let v) = self { v } else { string.flatMap(Double.init) } }
    var bool: Bool? {
        if case .bool(let v) = self { return v }
        return string.map(Node.isTrue)
    }

    static func isTrue(_ text: String) -> Bool { ["yes", "true", "1"].contains(text.lowercased()) }

    /// Una stringa sola o un elenco di stringhe.
    var strings: [String] { array.map { $0.compactMap(\.string) } ?? string.map { [$0] } ?? [] }

    /// Valore di un'impostazione di build: gli elenchi si uniscono con spazi, proteggendo quelli che ne contengono.
    var setting: String? {
        guard let array else { return string }
        return array.compactMap(\.string).map { $0.contains(" ") && !$0.contains("\"") ? "\"\($0)\"" : $0 }.joined(separator: " ")
    }

    /// Conversione per `Info.plist`.
    var plistValue: Any {
        switch self {
        case .null: ""
        case .bool(let v): v
        case .number(let v): v == v.rounded() && abs(v) < 1e15 ? Int(v) as Any : v as Any
        case .string(let v): v
        case .array(let v): v.map(\.plistValue)
        case .dictionary(let v): v.mapValues(\.plistValue)
        }
    }
}

/// Lettore del formato OpenStep usato da `project.pbxproj`.
struct OpenStepParser {
    private let bytes: [UInt8]
    private var at = 0

    static func parse(_ text: String) throws -> Node {
        var parser = OpenStepParser(bytes: Array(text.utf8))
        parser.skipSpace()
        return try parser.value(depth: 0)
    }

    private init(bytes: [UInt8]) { self.bytes = bytes }

    private func fail(_ what: String) -> OnDeviceError {
        OnDeviceError("project.pbxproj non leggibile (\(what), riga \(bytes[..<min(at, bytes.count)].filter { $0 == 10 }.count + 1)).")
    }

    private mutating func skipSpace() {
        while at < bytes.count {
            if bytes[at] <= 0x20 { at += 1; continue }
            guard bytes[at] == UInt8(ascii: "/"), at + 1 < bytes.count else { return }
            if bytes[at + 1] == UInt8(ascii: "/") {
                while at < bytes.count, bytes[at] != 10 { at += 1 }
            } else if bytes[at + 1] == UInt8(ascii: "*") {
                at += 2
                while at + 1 < bytes.count, !(bytes[at] == UInt8(ascii: "*") && bytes[at + 1] == UInt8(ascii: "/")) { at += 1 }
                at = min(at + 2, bytes.count)
            } else { return }
        }
    }

    private mutating func expect(_ scalar: Unicode.Scalar) throws {
        skipSpace()
        guard at < bytes.count, bytes[at] == UInt8(ascii: scalar) else { throw fail("atteso \"\(scalar)\"") }
        at += 1
    }

    private mutating func value(depth: Int) throws -> Node {
        skipSpace()
        guard at < bytes.count else { throw fail("file incompleto") }
        guard depth < 64 else { throw fail("troppi livelli") }
        switch bytes[at] {
        case UInt8(ascii: "{"):
            at += 1
            var result: [String: Node] = [:]
            while true {
                skipSpace()
                guard at < bytes.count else { throw fail("file incompleto") }
                if bytes[at] == UInt8(ascii: "}") { at += 1; return .dictionary(result) }
                let key = try text()
                try expect("=")
                result[key] = try value(depth: depth + 1)
                try expect(";")
            }
        case UInt8(ascii: "("):
            at += 1
            var result: [Node] = []
            while true {
                skipSpace()
                guard at < bytes.count else { throw fail("file incompleto") }
                if bytes[at] == UInt8(ascii: ")") { at += 1; return .array(result) }
                result.append(try value(depth: depth + 1))
                skipSpace()
                if at < bytes.count, bytes[at] == UInt8(ascii: ",") { at += 1 }
            }
        default:
            return .string(try text())
        }
    }

    private mutating func text() throws -> String {
        guard bytes[at] == UInt8(ascii: "\"") else {
            let start = at
            while at < bytes.count, Self.isPlain(bytes[at]) { at += 1 }
            guard at > start else { throw fail("carattere inatteso") }
            return String(decoding: bytes[start..<at], as: UTF8.self)
        }
        at += 1
        var out: [UInt8] = []
        while at < bytes.count {
            let byte = bytes[at]
            at += 1
            if byte == UInt8(ascii: "\"") { return String(decoding: out, as: UTF8.self) }
            guard byte == UInt8(ascii: "\\"), at < bytes.count else { out.append(byte); continue }
            let escaped = bytes[at]
            at += 1
            switch escaped {
            case UInt8(ascii: "n"): out.append(10)
            case UInt8(ascii: "t"): out.append(9)
            case UInt8(ascii: "r"): out.append(13)
            case UInt8(ascii: "U"):
                let hex = String(decoding: bytes[at..<min(at + 4, bytes.count)], as: UTF8.self)
                if let code = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(code) { out += Array(String(scalar).utf8); at += 4 }
            default: out.append(escaped)
            }
        }
        throw fail("stringa non chiusa")
    }

    private static func isPlain(_ b: UInt8) -> Bool {
        (0x30...0x39).contains(b) || (0x41...0x5A).contains(b) || (0x61...0x7A).contains(b) || b >= 0x80 || "_$/:.-+<>@~".utf8.contains(b)
    }
}

/// Modelli di percorso come quelli di XcodeGen (`**/*.md`, `Risorse/*`).
struct Glob: Sendable {
    private let regex: NSRegularExpression?

    init(_ pattern: String) {
        var out = "^"
        var rest = Substring(pattern.hasSuffix("/") ? String(pattern.dropLast()) : pattern)
        while let c = rest.first {
            if rest.hasPrefix("**/") { out += "(?:.*/)?"; rest = rest.dropFirst(3); continue }
            if rest.hasPrefix("**") { out += ".*"; rest = rest.dropFirst(2); continue }
            rest = rest.dropFirst()
            switch c {
            case "*": out += "[^/]*"
            case "?": out += "[^/]"
            case "{": out += "(?:"
            case "}": out += ")"
            case ",": out += "|"
            default: out += NSRegularExpression.escapedPattern(for: String(c))
            }
        }
        // Un modello che indica una cartella vale per tutto il suo contenuto.
        regex = try? NSRegularExpression(pattern: out + "(?:/.*)?$")
    }

    func matches(_ path: String) -> Bool {
        regex?.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)) != nil
    }
}
