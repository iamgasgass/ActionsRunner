import Foundation
import Testing
@testable import OnDeviceKit

/// Legge un file `.nib`, per confrontare quelli creati qui con quelli di Xcode.
struct NibReader {
    enum Value: Equatable { case integer(Int64), bool(Bool), number(Double), data(Data), null, object(Int) }
    var classes: [String] = [], values: [[(key: String, value: Value)]] = []

    init(_ data: Data) throws {
        let bytes = [UInt8](data)
        struct Broken: Error {}
        guard bytes.count > 50, bytes.starts(with: Array("NIBArchive".utf8)) else { throw Broken() }
        func little(_ at: Int, _ count: Int) -> UInt64 { (0..<count).reduce(0) { $0 | UInt64(bytes[at + $1]) << (8 * UInt64($1)) } }
        let head = (0..<10).map { Int(little(10 + $0 * 4, 4)) }
        var at = 0
        func varint() -> Int { var result = 0, shift = 0; while true { let byte = bytes[at]; at += 1; result |= Int(byte & 127) << shift; shift += 7; if byte & 128 != 0 { return result } } }
        func text(_ count: Int) -> String { defer { at += count }; return String(decoding: bytes[at..<at + count].prefix { $0 != 0 }, as: UTF8.self) }
        at = head[9]
        let names = (0..<head[8]).map { _ in let count = varint(), extra = varint(); at += extra * 4; return text(count) }
        at = head[5]
        let keys = (0..<head[4]).map { _ in text(varint()) }
        at = head[7]
        let all: [(String, Value)] = (0..<head[6]).map { _ in
            let key = keys[varint()], type = bytes[at]
            at += 1
            func next(_ count: Int) -> UInt64 { defer { at += count }; return little(at, count) }
            switch type {
            case 0: return (key, .integer(Int64(Int8(truncatingIfNeeded: next(1)))))
            case 1: return (key, .integer(Int64(Int16(truncatingIfNeeded: next(2)))))
            case 2: return (key, .integer(Int64(Int32(truncatingIfNeeded: next(4)))))
            case 3: return (key, .integer(Int64(bitPattern: next(8))))
            case 4, 5: return (key, .bool(type == 5))
            case 6: return (key, .number(Double(Float(bitPattern: UInt32(next(4))))))
            case 7: return (key, .number(Double(bitPattern: next(8))))
            case 8: let count = varint(); defer { at += count }; return (key, .data(Data(bytes[at..<at + count])))
            case 10: return (key, .object(Int(next(4))))
            default: return (key, .null)
            }
        }
        at = head[3]
        for _ in 0..<head[2] { let name = names[varint()], first = varint(), count = varint(); classes.append(name); values.append(all[first..<first + count].map { ($0.0, $0.1) }) }
    }

    /// Le differenze, senza contare l'ordine in cui gli oggetti e i vincoli sono elencati.
    static func differences(_ a: NibReader, _ b: NibReader) -> [String] {
        var out: [String] = [], seen = Set<[Int]>(), queue = [(0, 0, "")]
        let shades: Set<String> = ["UIRed", "UIGreen", "UIBlue", "UIWhite", "UIAlpha", "NSRGB", "NSWhite", "UIRed-Double", "UIGreen-Double", "UIBlue-Double", "UIAlpha-Double", "UIColorComponentCount", "NSColorSpace"]
        while !queue.isEmpty {
            let (x, y, path) = queue.removeFirst()
            guard seen.insert([x, y]).inserted else { continue }
            guard a.classes[x] == b.classes[y] else { out.append("\(path): \(a.classes[x]) invece di \(b.classes[y])"); continue }
            let isItem = { (pair: (key: String, value: Value)) in pair.key == "UINibEncoderEmptyKey" }
            let mine = Dictionary(a.values[x].filter { !isItem($0) }, uniquingKeysWith: { $1 }), theirs = Dictionary(b.values[y].filter { !isItem($0) }, uniquingKeysWith: { $1 }), isSystem = theirs["UISystemColorName"] != nil
            for key in Set(mine.keys).union(theirs.keys).sorted() where !(isSystem && shades.contains(key)) && key != "NSRGB" && key != "NSWhite" && !path.hasSuffix(".UINibObjectsKey") {
                switch (mine[key], theirs[key]) {
                case (.object(let p)?, .object(let q)?): queue.append((p, q, "\(path).\(key)"))
                case (.number(let p)?, .number(let q)?): if abs(p - q) > (shades.contains(key) ? 1e-4 : 1e-6) * max(1, abs(q)) { out.append("\(path).\(key): \(p) invece di \(q)") }
                case (let p, let q): if p != q { out.append("\(path).\(key): \(p.map { "\($0)" } ?? "manca") invece di \(q.map { "\($0)" } ?? "niente")") }
                }
            }
            var left = a.values[x].filter(isItem).map(\.value), right = b.values[y].filter(isItem).map(\.value)
            if left.count != right.count { out.append("\(path): \(left.count) elementi invece di \(right.count)") }
            if path.hasSuffix("UINibObjectsKey") || path.hasSuffix("UIViewAutolayoutConstraints") { left.sort { a.name($0) < a.name($1) }; right.sort { b.name($0) < b.name($1) } }
            for (index, pair) in zip(left, right).enumerated() {
                if case (.object(let p), .object(let q)) = pair { if !path.hasSuffix("UINibObjectsKey") { queue.append((p, q, "\(path)[\(index)]")) } else if a.classes[p] != b.classes[q] { out.append("\(path): \(a.classes[p]) invece di \(b.classes[q])") } } else if pair.0 != pair.1 { out.append("\(path)[\(index)]") }
            }
        }
        return out
    }
    /// Un nome per mettere in ordine i vincoli.
    private func name(_ value: Value) -> String {
        guard case .object(let index) = value else { return "" }
        return classes[index] + values[index].compactMap { item in
            switch item.value {
            case .integer(let number): "\(item.key)\(number)"
            case .number(let number) where item.key == "NSConstantV2": "\(item.key)\(number)"
            default: nil
            }
        }.sorted().joined()
    }
}

@Suite struct InterfaceTests {
    static let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/Interfacce")
    static let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".xib") }.map { String($0.dropLast(4)) }.sorted()
    /// Mezzo punto d'altezza e una tinta che UIKit ricalcola da sé.
    static let known: [String: Int] = ["Controlli": 2, "Effetti": 1]

    @Test(arguments: names) func matchesInterfaceBuilder(_ name: String) throws {
        let source = try Data(contentsOf: Self.folder.appendingPathComponent(name + ".xib")), theirs = try NibReader(try Data(contentsOf: Self.folder.appendingPathComponent(name + ".nib")))
        let mine = try NibReader(try InterfaceCompiler(source, module: "App", isLocalized: name == "Localizzata", minOS: "17.0").xib()), differences = NibReader.differences(mine, theirs)
        #expect(differences.count == Self.known[name] ?? 0, "\(differences.prefix(8).joined(separator: "\n"))")
    }

    @Test func filesGoWhereXcodePutsThem() throws {
        let xib = String(decoding: try Data(contentsOf: Self.folder.appendingPathComponent("Viste.xib")), as: UTF8.self), temp = try TempProject(["A/Viste.xib": xib, "A/Base.lproj/Altra.xib": xib, "A/Rotta.xib": xib.replacingOccurrences(of: "<view ", with: "<glkView ").replacingOccurrences(of: "</view>", with: "</glkView>")])
        let files = try InterfaceFiles.compile(["A/Viste.xib", "A/Base.lproj/Altra.xib"].map { temp.root.appendingPathComponent($0) }, module: "App", minOS: "17.0", into: temp.root.appendingPathComponent("out"))
        #expect(files.map(\.path) == ["Viste.nib", "Base.lproj/Altra.nib"])
        // Ciò che non si conosce si dichiara, non si salta.
        #expect(InterfaceFiles.problem(temp.root.appendingPathComponent("A/Rotta.xib"))?.contains("glkView") == true)
    }
}
