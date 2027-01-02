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

    // MARK: Confronto

    /// I valori di un colore di sistema non contano: UIKit li cerca per nome.
    private static let shades: Set<String> = ["UIRed", "UIGreen", "UIBlue", "UIWhite", "UIAlpha", "NSRGB", "NSWhite", "UIRed-Double", "UIGreen-Double", "UIBlue-Double", "UIAlpha-Double", "UIColorComponentCount", "NSColorSpace"]
    private static let item = "UINibEncoderEmptyKey"

    func text(_ index: Int) -> String? {
        for pair in values[index] { if pair.key == "NS.bytes", case .data(let bytes) = pair.value { return String(decoding: bytes, as: UTF8.self) } }
        return nil
    }
    func object(_ index: Int, _ key: String) -> Int? { for pair in values[index] { if pair.key == key, case .object(let found) = pair.value { return found } }; return nil }
    private func items(_ index: Int) -> [Int] { values[index].compactMap { if $0.key == Self.item, case .object(let found) = $0.value { found } else { nil } } }

    /// Un oggetto in una riga, per mettere gli elenchi nello stesso ordine.
    private func signature(_ index: Int, _ depth: Int = 0) -> String {
        if classes[index] == "NSString" { return text(index) ?? "" }
        var out = classes[index]
        for (key, value) in values[index].sorted(by: { $0.key < $1.key }) where !Self.shades.contains(key) && !["UISubviews", "UILayoutGuideSystemConstraints", "UIExternalObjectsTableForViewLoading"].contains(key) {
            switch value {
            case .object(let next): if depth < 3 { out += " \(key)=(\(signature(next, depth + 1)))" }
            case .number(let number): out += " \(key)=\((number * 1000).rounded())"
            case .data(let bytes): out += " \(key)=\(bytes.map { String($0) }.joined(separator: ","))"
            default: out += " \(key)=\(value)"
            }
        }
        return out
    }

    private mutating func sort(_ index: Int, by key: (Int) -> String) {
        let sorted = items(index).map { ($0, key($0)) }.sorted { $0.1 < $1.1 }.map { (key: Self.item, value: Value.object($0.0)) }
        values[index] = values[index].filter { $0.key != Self.item } + sorted
    }

    /// Dà un nome uguale agli oggetti esterni, che Xcode numera a modo suo, e ordina gli elenchi in cui l'ordine non conta.
    private mutating func normalize(_ names: [String: String]) {
        for index in classes.indices where classes[index] == "NSString" { if let name = text(index).flatMap({ names[$0] }) { values[index] = [("NS.bytes", .data(Data(name.utf8)))] } }
        let reader = self
        if let list = object(0, "UINibConnectionsKey") { sort(list) { reader.signature($0) } }
        if let list = object(0, "UINibTopLevelObjectsKey") { sort(list) { (reader.classes[$0] == "UIProxyObject" ? "0" : "1") + reader.signature($0) } }
        if let list = object(0, "UINibObjectsKey") { sort(list) { reader.signature($0) } }
        for index in classes.indices {
            if ["NSDictionary", "NSMutableDictionary"].contains(classes[index]) {
                let all = values[index].filter { $0.key == Self.item }
                var pairs = stride(from: 0, to: all.count - 1, by: 2).map { (all[$0], all[$0 + 1]) }
                func name(_ value: Value) -> String { if case .object(let index) = value { reader.signature(index) } else { "\(value)" } }
                let isTable = !pairs.isEmpty && pairs.allSatisfy { name($0.0.value).hasPrefix("Upstream") }
                pairs.sort { isTable ? name($0.1.value) < name($1.1.value) : name($0.0.value) < name($1.0.value) }
                values[index] = values[index].filter { $0.key != Self.item } + pairs.flatMap { [isTable ? (key: Self.item, value: Value.null) : $0.0, $0.1] }
            }
            for key in ["UIViewAutolayoutConstraints", "UITopLevelObjectsToKeepAliveFromStoryboard", "UIStoryboardSegueTemplates"] { if let list = object(index, key) { sort(list) { reader.signature($0) } } }
        }
    }

    private func table(_ index: Int) -> [String: String] {
        let all = items(index)
        return Dictionary(stride(from: 0, to: all.count - 1, by: 2).map { (text(all[$0]) ?? "", "Upstream " + signature(all[$0 + 1], 1)) }, uniquingKeysWith: { $1 })
    }

    /// Per ogni `.nib` di una schermata, gli oggetti che riceve dallo storyboard.
    /// I collegamenti tra oggetti, nell'ordine in cui UIKit li fa.
    func outlets() -> [String] {
        guard let root = object(0, "UINibConnectionsKey") else { return [] }
        return items(root).compactMap { object($0, "UILabel").flatMap(text) }
    }

    func externals() -> [String: [String: String]] {
        Dictionary(classes.indices.compactMap { index in
            guard let name = object(index, "UINibName").flatMap(text), let table = object(index, "UIExternalObjectsTableForViewLoading") else { return nil }
            return (name, self.table(table))
        }, uniquingKeysWith: { $1 })
    }

    /// I modelli delle celle, che sono altri `.nib` dentro a questo.
    private func nested() -> [(name: String, data: Data, names: [String: String])] {
        var names: [String: [String: String]] = [:], out: [(name: String, data: Data, names: [String: String])] = []
        for index in classes.indices {
            for pair in values[index] where pair.key.hasSuffix("PrototypeNibExternalObjects") {
                if case .object(let found) = pair.value { let all = items(found); for at in stride(from: 0, to: all.count - 1, by: 2) { names[text(all[at]) ?? ""] = table(all[at + 1]) } }
            }
        }
        for index in classes.indices where classes[index] == "NSMutableDictionary" {
            let all = items(index)
            for at in stride(from: 0, to: all.count - 1, by: 2) where classes[all[at + 1]] == "UINib" {
                guard let name = text(all[at]), let archive = object(all[at + 1], "archiveData") else { continue }
                for pair in values[archive] { if pair.key == "NS.bytes", case .data(let data) = pair.value { out.append((name, data, names[name] ?? [:])) } }
            }
        }
        return out
    }

    static func differences(_ mine: Data, _ theirs: Data, _ myNames: [String: String] = [:], _ theirNames: [String: String] = [:]) throws -> [String] {
        var a = try NibReader(mine), b = try NibReader(theirs)
        a.normalize(myNames)
        b.normalize(theirNames)
        var out: [String] = [], seen = Set<[Int]>(), queue = [(0, 0, "")], at = 0
        while at < queue.count {
            let (x, y, path) = queue[at]
            at += 1
            guard seen.insert([x, y]).inserted else { continue }
            guard a.classes[x] == b.classes[y] else { out.append("\(path): \(a.classes[x]) invece di \(b.classes[y])"); continue }
            let ours = Dictionary(a.values[x].filter { $0.key != item }, uniquingKeysWith: { $1 }), wanted = Dictionary(b.values[y].filter { $0.key != item }, uniquingKeysWith: { $1 }), isSystem = wanted["UISystemColorName"] != nil
            for key in Set(ours.keys).union(wanted.keys).sorted() where !(isSystem && shades.contains(key)) && key != "archiveData" {
                switch (ours[key], wanted[key]) {
                case (.object(let p)?, .object(let q)?): queue.append((p, q, "\(path).\(key)"))
                case (.number(let p)?, .number(let q)?): if abs(p - q) > (shades.contains(key) ? 1e-4 : 1e-6) * max(1, abs(q)) { out.append("\(path).\(key): \(p) invece di \(q)") }
                case (.data?, .data?) where key == "NSRGB" || key == "NSWhite": break
                case (let p, let q): if p != q { out.append("\(path) \(a.classes[x]).\(key): \(p.map { "\($0)" } ?? "manca") invece di \(q.map { "\($0)" } ?? "niente")") }
                }
            }
            let left = a.values[x].filter { $0.key == item }.map(\.value), right = b.values[y].filter { $0.key == item }.map(\.value)
            if left.count != right.count { out.append("\(path): \(left.count) elementi invece di \(right.count)") }
            for (index, pair) in zip(left, right).enumerated() {
                if case (.object(let p), .object(let q)) = pair {
                    if !path.hasSuffix("UINibObjectsKey") { queue.append((p, q, "\(path)[\(index)]")) } else if a.classes[p] != b.classes[q] { out.append("\(path): \(a.classes[p]) invece di \(b.classes[q])") }
                } else if pair.0 != pair.1 { out.append("\(path)[\(index)]") }
            }
        }
        let inside = a.nested(), other = b.nested()
        if inside.map(\.name) != other.map(\.name) { out.append("celle \(inside.map(\.name)) invece di \(other.map(\.name))") }
        for (p, q) in zip(inside, other) { out += try differences(p.data, q.data, p.names, q.names).map { "<\(p.name)>\($0)" } }
        return out
    }
}

/// Le interfacce d'esempio e ciò che ne fa Xcode: `in/` i sorgenti, il resto i file compilati, `15.0/` e `26.0/` quelli per altre versioni minime.
struct InterfaceSamples {
    static let shared = Result { try InterfaceSamples() }
    var files: [String: Data] = [:]

    init() throws {
        let zip = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/Interfacce/Interfacce.zip"), reader = try ZipReader(url: zip, limits: .init(maxEntries: 5000, maxDirectoryBytes: 4 << 20))
        for entry in reader.entries { var data = Data(); try reader.read(entry) { data.append(contentsOf: $0) }; files[entry.name] = data }
    }

    /// I file che Xcode crea da un sorgente. - version: vuoto per iOS 17.
    func compiled(_ source: String, _ version: String) -> [String: Data] {
        let name = ((source as NSString).lastPathComponent as NSString).deletingPathExtension, prefix = version.isEmpty ? "" : version + "/"
        if source.hasSuffix(".xib") { return files["\(prefix)\(name).nib"].map { ["": $0] } ?? [:] }
        let folder = "\(prefix)\(name)/\(name).storyboardc/"
        return Dictionary(files.filter { $0.key.hasPrefix(folder) }.map { (String($0.key.dropFirst(folder.count)), $0.value) }, uniquingKeysWith: { $1 })
    }
}

@Suite struct InterfaceTests {
    /// Quante differenze ci si aspetta: misure e colori che UIKit ricalcola, colori convertiti da profili di stampa e di Adobe, vincoli che Xcode scrive due volte, le misure che dà alle
    /// schermate mostrate in un riquadro e un'azione che perde quando un gesto apre anche una schermata.
    static let known: [String: Int] = ["Controlli": 2, "Cornici": 3, "Effetti": 1, "PulsantiConf": 4, "TintaG": 2, "TintaH": 6, "VariaVincoli": 3, "Oggetti/UIViewController-aa1-vc-aaa.nib": 25,
                                       "Passaggi/aa3-vc-aaa-view-aa3-vw-aaa.nib": 2, "Passaggi/aa5-vc-aaa-view-aa5-vw-aaa.nib": 2]

    @Test(arguments: ["", "15.0", "26.0"], [0, 1, 2, 3]) func matchesInterfaceBuilder(_ version: String, _ part: Int) throws {
        let samples = try InterfaceSamples.shared.get(), sources = samples.files.keys.filter { $0.hasPrefix("in/") }.sorted()
        #expect(sources.count > 200)
        var compared = 0
        for (index, source) in sources.enumerated() where index % 4 == part {
            let theirs = samples.compiled(source, version), name = ((source as NSString).lastPathComponent as NSString).deletingPathExtension
            if theirs.isEmpty { #expect(!version.isEmpty, "manca \(source)"); continue }
            let mine: [String: Data]
            do {
                let compiler = try InterfaceCompiler(samples.files[source]!, module: "App", isLocalized: source.contains(".lproj/"), minOS: version.isEmpty ? "17.0" : version)
                mine = source.hasSuffix(".xib") ? ["": try compiler.xib()] : Dictionary(try compiler.storyboard().map { ($0.name, $0.data) }, uniquingKeysWith: { $1 })
            } catch { Issue.record("\(source): \(error)"); continue }
            #expect(Set(mine.keys) == Set(theirs.keys), "\(source)")
            func externals(_ files: [String: Data]) throws -> [String: [String: String]] { try files.filter { $0.key.hasSuffix(".nib") }.sorted { $0.key < $1.key }.reduce(into: [:]) { $0.merge(try NibReader($1.value).externals()) { $1 } } }
            let ours = try externals(mine), wanted = try externals(theirs)
            for (file, data) in theirs {
                guard let made = mine[file] else { continue }
                compared += 1
                if file == "Info.plist" {
                    #expect(try PropertyListSerialization.propertyList(from: made, format: nil) as? NSDictionary == PropertyListSerialization.propertyList(from: data, format: nil) as? NSDictionary, "\(source)")
                    continue
                }
                let stem = (file as NSString).deletingPathExtension, found = try NibReader.differences(made, data, ours[stem] ?? [:], wanted[stem] ?? [:])
                // Gli esempi `P_` li ha creati Xcode 26.6, che scrive in modo diverso queste cose.
                let differences = name.hasPrefix("P_") ? found.filter { line in !["IBUINibLNEVersionKey", "tabFocusesLinks", "UISeparatorColor", "UIContentSize", "UICollectionView.UIDelegate", "_UITableViewCellSeparatorView"].contains(where: line.contains) } : found
                let count = Self.known[file.isEmpty ? name : "\(name)/\(file)"] ?? 0
                #expect(differences.count == count, "\(version) \(source) \(file)\n\(differences.prefix(8).joined(separator: "\n"))")
            }
        }
        #expect(compared > (version.isEmpty ? 50 : 0))
    }

    /// Collegata dopo la tabella, l'origine delle sezioni fisse ne perde i titoli.
    @Test func fixedSectionsAreConnectedFirst() throws {
        let samples = try InterfaceSamples.shared.get(), source = "in/CelleFisse.storyboard", file = "aa1-vc-aaa-view-aa1-tv-aaa.nib"
        let mine = try InterfaceCompiler(try #require(samples.files[source]), module: "App", isLocalized: false, minOS: "17.0").storyboard().first { $0.name == file }
        let theirs = try NibReader(try #require(samples.compiled(source, "")[file])).outlets()
        #expect(theirs.first == "staticDataSource")
        #expect(try NibReader(try #require(mine).data).outlets().first == theirs.first)
    }

    @Test func filesGoWhereXcodePutsThem() throws {
        let xib = String(decoding: try #require(try InterfaceSamples.shared.get().files["in/Viste.xib"]), as: UTF8.self), temp = try TempProject(["A/Viste.xib": xib, "A/Base.lproj/Altra.xib": xib, "A/Rotta.xib": xib.replacingOccurrences(of: "<view ", with: "<calendarView ").replacingOccurrences(of: "</view>", with: "</calendarView>")])
        let files = try InterfaceFiles.compile(["A/Viste.xib", "A/Base.lproj/Altra.xib"].map { temp.root.appendingPathComponent($0) }, module: "App", minOS: "17.0", into: temp.root.appendingPathComponent("out"))
        #expect(files.map(\.path) == ["Viste.nib", "Base.lproj/Altra.nib"])
        // Ciò che non si conosce si dichiara, non si salta.
        #expect(InterfaceFiles.problem(temp.root.appendingPathComponent("A/Rotta.xib"))?.contains("calendarView") == true)
    }
}
