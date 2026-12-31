import Foundation
import Testing
@testable import OnDeviceKit

/// Legge un `Assets.car` per confrontarlo con un altro. I numeri dei nomi cambiano da un compilatore all'altro: al loro posto ci sono i nomi.
struct CarFile {
    struct Rendition {
        let name: String, key: [UInt16: UInt16], header: String, layout: UInt16, tables: [UInt32: Data], body: Data
        let width: Int, height: Int, format: String
    }
    private(set) var variables: [String: Int] = [:]
    private(set) var attributes: [UInt16] = []
    private(set) var facets: [String: [UInt16]] = [:]
    private(set) var renditions: [Rendition] = []
    private(set) var names: [UInt16: String] = [:]
    private var data = Data()

    init(_ url: URL) throws {
        data = try Data(contentsOf: url)
        #expect(String(decoding: data.prefix(8), as: UTF8.self) == "BOMStore")
        let start = big(24), count = big(start)
        var at = start + 4
        for _ in 0..<count {
            let length = Int(data[at + 4])
            variables[String(decoding: data[at + 5..<at + 5 + length], as: UTF8.self)] = big(at)
            at += 5 + length
        }
        let format = block(variables["KEYFORMAT"]!)
        attributes = (0..<format.word(8)).map { UInt16(format.word(12 + $0 * 4)) }
        for (key, value) in tree("FACETKEYS") {
            let tokens = (0..<Int(value.half(4))).map { (value.half(6 + $0 * 4), value.half(8 + $0 * 4)) }, name = String(decoding: key, as: UTF8.self)
            facets[name] = tokens.flatMap { $0.0 == 17 ? [$0.0] : [$0.0, $0.1] }
            for (attribute, number) in tokens where attribute == 17 { names[number] = name }
        }
        var locales: [UInt16: UInt16] = [:]
        for (index, item) in (variables["LOCALIZATIONKEYS"] == nil ? [] : tree("LOCALIZATIONKEYS")).sorted(by: { $0.key.lexicographicallyPrecedes($1.key) }).enumerated() { locales[item.value.half(0)] = UInt16(index + 1) }
        for (key, value) in tree("RENDITIONS") {
            var values: [UInt16: UInt16] = [:]
            for (index, attribute) in attributes.enumerated() where key.half(index * 2) != 0 { values[attribute] = key.half(index * 2) }
            if let locale = values[13] { values[13] = locales[locale] }
            let name = values.removeValue(forKey: 17).flatMap { names[$0] } ?? "?"
            let title = String(decoding: value[40..<168].prefix { $0 != 0 }, as: UTF8.self), type = String(decoding: value[24..<28].reversed().filter { $0 != 0 }, as: UTF8.self)
            var tables: [UInt32: Data] = [:], at = 184
            let end = 184 + value.word(168)
            while at < end { let length = value.word(at + 4); tables[UInt32(value.word(at))] = Data(value[at + 8..<at + 8 + length]); at += 8 + length }
            renditions.append(Rendition(name: name, key: values, header: "\(title) fl=\(String(value.word(8), radix: 16)) \(value.word(20)) cs\(value.word(28))", layout: value.half(36), tables: tables, body: Data(value[end...]),
                                        width: value.word(12), height: value.word(16), format: type))
        }
    }

    private func big(_ at: Int) -> Int { data[at..<at + 4].reduce(0) { $0 << 8 | Int($1) } }
    private func block(_ index: Int) -> Data { let at = big(16) + 4 + index * 8, start = big(at); return Data(data[start..<start + big(at + 4)]) }

    func tree(_ name: String) -> [(key: Data, value: Data)] {
        let head = block(variables[name]!)
        #expect(String(decoding: head.prefix(4), as: UTF8.self) == "tree")
        var node = block(head.bigWord(8)), result: [(Data, Data)] = []
        while node[0] == 0 && node[1] == 0 { node = block(node.bigWord(12)) }
        while true {
            for index in 0..<(Int(node[2]) << 8 | Int(node[3])) {
                let at = 12 + index * 8, key = node.bigWord(at + 4)
                result.append((name == "BITMAPKEYS" ? Data(little: UInt32(key)) : block(key), block(node.bigWord(at))))
            }
            let next = node.bigWord(4)
            if next == 0 { return result }
            node = block(next)
        }
    }

    /// Una riga per voce. Ciò che dipende solo da come sono compressi i pixel non conta.
    func lines() -> [String] {
        // Non conta il numero di un colore o di una sfumatura di un'icona, ma il suo contenuto; e il nome di un'icona può indicarne una parte qualunque.
        var alias: [String: String] = [:]
        func renamed(_ text: String) -> String { alias[text] ?? text }
        for part: UInt16 in [217, 247] {
            for item in renditions where item.key[2] == part && item.name.contains("_Assets/") { alias[item.name] = "{" + content(item.body, renamed) + "}" }
        }
        var out = facets.map { "nome \(renamed($0.key)) \($0.value.map { $0 == 245 ? 220 : $0 })" }
        for item in renditions {
            // Gli atlanti automatici di actool, le copie già disegnate dei simboli e quelle per iOS 10 delle foto HEIF sono solo ottimizzazioni.
            if item.header.hasPrefix("ZZZZPackedAsset") || (item.key[27] != nil && item.layout != 1017) || (item.header.contains(".heic ") && item.format != "HEIF") { continue }
            var layout = item.layout, tables = item.tables, header = item.header, isLink = false
            if let link = tables[1010] {
                // Il riquadro nell'atlante dipende da come lo si riempie; il resto no. Le immagini piccole, che actool raccoglie da sé, da noi restano sciolte.
                layout = link.half(24)
                tables[1010] = nil
                if link.count >= 46, let target = names[link.half(30 + 14)] {
                    isLink = true
                    tables[1010] = Data(target.utf8) + link[26..<44]
                }
            }
            if let table = tables[1018] {
                tables[1018] = table.prefix(12) + stride(from: 12, to: 40, by: 4).reduce(into: Data()) { $0.append(little: UInt32((Float(bitPattern: UInt32(table.word($1))) * 20).rounded())) }
            }
            // L'opacità, i byte per riga e il nome provvisorio delle icone già disegnate.
            tables[1007] = nil
            if item.key[2] == 220, let range = header.range(of: ".png ") { header = String(header[range.lowerBound...]) }
            let isBitmap = ["ARGB", "GA8", "RGBW", "GA16", "RGB5"].contains(item.format.trimmingCharacters(in: .whitespaces))
            if isBitmap { header = header.replacingOccurrences(of: #" cs\d$"#, with: "", options: .regularExpression) }
            if layout == 1012 || layout == 1004 { continue }
            let metadata = tables.sorted { $0.key < $1.key }.map { "\($0.key):\(text($0.value, type: $0.key, renamed))" }.joined(separator: " ")
            // actool riscrive PDF, JPEG e HEIF, noi li teniamo com'erano: che si vedano uguali lo controlla AssetColorTests.
            let isFile = ["PDF ", "JPEG", "HEIF"].contains(item.format)
            let body = isBitmap || isLink ? "pixel" : isFile ? "file" : content(item.body, renamed)
            if alias[item.name] != nil { header = "" }
            out.append("\(renamed(item.name)) \(item.key.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")) \(header) \(isBitmap ? "pixel" : item.format) \(item.width)x\(item.height) l\(layout) \(metadata) | \(body)")
        }
        return out.sorted()
    }

    private func content(_ body: Data, _ renamed: (String) -> String) -> String {
        if body.prefix(4) == Data("ARGG".utf8) {
            var at = 32, out = Data(body[4..<32]).map { String(format: "%02x", $0) }.joined()
            while at < body.count { let length = body.word(at + 4); out += " \(body.word(at)) \(renamed(String(decoding: body[at + 8..<at + 7 + length], as: UTF8.self)))"; at += 8 + length }
            return out
        }
        guard body.prefix(4) == Data("DWAR".utf8) else { return body.map { String(format: "%02x", $0) }.joined() }
        let raw = Data(body[12...]), plain = body.word(4) == 0 ? raw : (try? LZFSETest.decode(raw)) ?? raw
        return plain.count < 4096 && !plain.contains(0) ? Self.tidy(String(decoding: plain, as: UTF8.self)) : "\(plain.count) byte \(plain.reduce(5381) { ($0 &* 33 &+ Int($1)) & 0xFFFF_FFFF })"
    }

    /// Gli spazi facoltativi dei tracciati SVG non contano.
    private static func tidy(_ text: String) -> String {
        text.replacingOccurrences(of: "\n", with: "⏎").components(separatedBy: " d=\"").enumerated().map { index, part in
            guard index > 0, let end = part.firstIndex(of: "\"") else { return part }
            return part[..<end].replacingOccurrences(of: ",", with: " ").replacingOccurrences(of: #"\s*([A-Za-z-])\s*"#, with: "$1", options: .regularExpression).replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression) + part[end...]
        }.joined(separator: " d=\"")
    }

    /// Al posto dei numeri degli elementi citati, i loro nomi.
    private func text(_ data: Data, type: UInt32, _ renamed: (String) -> String) -> String {
        if type == 1020 {
            var at = 8, out: [String] = []
            while at < data.count { let length = data.word(at + 8); out.append("\(data.word(at)) \(data.word(at + 4)) \(renamed(String(decoding: data[at + 12..<at + 11 + length], as: UTF8.self)))"); at += 12 + length }
            return "[\(out.joined(separator: "; "))]"
        }
        if type == 1010 { return String(decoding: data, as: UTF8.self) }
        guard type == 1012 else { return data.map { String(format: "%02x", $0) }.joined() }
        var at = 8, out: [String] = []
        for _ in 0..<data.word(0) {
            let length = data.word(at + 28), key = Data(data[at + 32..<at + 32 + length])
            let tokens = stride(from: 0, to: length - 4, by: 4).map { key.half($0) == 17 ? renamed(names[key.half($0 + 2)] ?? "?") : "\(key.half($0))=\(key.half($0 + 2))" }
            out.append((0..<7).map { String(data.word(at + $0 * 4), radix: 16) }.joined(separator: ",") + " " + tokens.joined(separator: ","))
            at += 32 + length
        }
        return "[\(out.joined(separator: "; "))]"
    }
}

private extension Data {
    func word(_ at: Int) -> Int { Int(self[at]) | Int(self[at + 1]) << 8 | Int(self[at + 2]) << 16 | Int(self[at + 3]) << 24 }
    func half(_ at: Int) -> UInt16 { UInt16(self[at]) | UInt16(self[at + 1]) << 8 }
    func bigWord(_ at: Int) -> Int { Int(self[at]) << 24 | Int(self[at + 1]) << 16 | Int(self[at + 2]) << 8 | Int(self[at + 3]) }
}

#if canImport(Compression)
import Compression
#endif
enum LZFSETest {
    static func decode(_ data: Data) throws -> Data {
        #if canImport(Darwin)
        var out = Data(count: 1 << 22)
        let size = out.withUnsafeMutableBytes { target in
            data.withUnsafeBytes { compression_decode_buffer(target.bindMemory(to: UInt8.self).baseAddress!, 1 << 22, $0.bindMemory(to: UInt8.self).baseAddress!, data.count, nil, COMPRESSION_LZFSE) }
        }
        return out.prefix(size)
        #else
        guard let tool = ProcessInfo.processInfo.environment["ONDEVICE_LZ"] else { return data }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("lz-\(UUID().uuidString)"), output = file.appendingPathExtension("out")
        defer { for url in [file, output] { try? FileManager.default.removeItem(at: url) } }
        try data.write(to: file)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "\"$0\" < \"$1\" > \"$2\"", tool, file.path, output.path]
        try process.run()
        process.waitUntilExit()
        return try Data(contentsOf: output)
        #endif
    }
}

/// Gli stessi cataloghi compilati con Xcode (`OnDevice/riferimento/compila.sh`) e con il motore.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["ONDEVICE_CATALOGS"] != nil)) struct AssetReferenceTests {
    struct Case: CustomTestStringConvertible, Sendable {
        let name: String, source: String
        var icon: String?, alternates: Set<String>? = [], accent: String?, minOS = "17.0"
        var testDescription: String { name }
    }

    static let cases: [Case] = ["base", "vettori", "colori", "atlante", "simboli", "dati", "foto", "taglio_s9", "taglio_t9", "taglio_s3o", "taglio_t3o", "taglio_s3v", "taglio_t3v", "taglio_senza"].map { Case(name: $0, source: "\($0).xcassets") }
        + ["iconaUnica", "iconaScura"].flatMap { [Case(name: $0, source: "\($0).xcassets", icon: "AppIcon", alternates: ["Altra"], accent: "Accento"), Case(name: $0 + "Tutte", source: "\($0).xcassets", icon: "AppIcon", alternates: nil, accent: "Accento")] }
        + ["Composta", "Riempimenti", "Sistema", "SistemaChiaro", "Automatico", "SenzaFondo", "Gruppi", "Gruppi2", "Aspetti", "Fusioni", "Fusioni2", "Fusioni3"].map { Case(name: $0, source: "\($0).icon", icon: $0, minOS: "17.0") }

    /// Il confronto, senza ciò che su Linux non si può disegnare.
    @Test(arguments: cases) func matchesXcode(_ item: Case) throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["ONDEVICE_CATALOGS"]!), source = root.appendingPathComponent("in/\(item.source)")
        let reference = root.appendingPathComponent("car/\(item.name)"), folder = FileManager.default.temporaryDirectory.appendingPathComponent("car-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        guard FileManager.default.fileExists(atPath: reference.path) else { Issue.record("manca \(item.name)"); return }
        let output = try AssetCompiler(directory: folder, options: .init(minOS: item.minOS, icon: item.icon, alternates: item.alternates, accent: item.accent)).compile([AssetCatalog(source, root: source.deletingLastPathComponent())])
        let ours = try CarFile(folder.appendingPathComponent("Assets.car")), theirs = try CarFile(reference.appendingPathComponent("Assets.car"))
        #if canImport(ImageIO)
        #expect(output.warnings.isEmpty, "\(output.warnings)")
        let filter: (String) -> Bool = { _ in true }
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: reference.appendingPathComponent("parziale.plist")), format: nil) as? NSDictionary
        #expect(plist == output.info as NSDictionary, "\(output.info)")
        #else
        // Qui non si disegnano i vettori né si leggono JPEG e HEIF, e l'icona già disegnata non c'è.
        let filter: (String) -> Bool = { line in !["JPEG", "HEIF", "10240 byte", "nome da_", "nome ruotata", "nome grande", "1=85,2=220", ".svg fl=14 ", ".svg fl=1c ", ".pdf fl=", ".svg fl=114 ", "nome binario", "da_p3", "gamma"].contains { line.contains($0) } }
        #endif
        // actool toglie l'immagine universale se ogni dispositivo ha la sua. I margini dei simboli possono avere un'ultima cifra diversa.
        func rows(_ file: CarFile) -> Set<String> { Set(file.lines().filter { filter($0) && !$0.contains(" universal.png ") }) }
        let mine = rows(ours), wanted = rows(theirs)
        for line in wanted.subtracting(mine).sorted() { Issue.record("manca \(item.name): \(line.prefix(1500))") }
        for line in mine.subtracting(wanted).sorted() { Issue.record("in più \(item.name): \(line.prefix(1500))") }
    }
}
