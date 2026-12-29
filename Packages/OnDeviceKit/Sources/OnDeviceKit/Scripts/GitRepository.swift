import Compression
import CryptoKit
import Foundation

/// Legge un repository Git direttamente dai suoi file: serve agli script che ricavano la versione dalla cronologia.
final class GitRepository {
    struct Commit {
        let id: String, tree: String, parents: [String]
        let author: Person, committer: Person
        let message: String

        var subject: String { message.components(separatedBy: "\n").prefix { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.joined(separator: " ") }
        var body: String {
            let lines = message.components(separatedBy: "\n"), rest = lines.drop { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.drop { $0.trimmingCharacters(in: .whitespaces).isEmpty }
            return rest.joined(separator: "\n")
        }
    }
    struct Person { let name: String, email: String, time: Int, zone: String }

    private enum Kind: Int { case commit = 1, tree, blob, tag }
    private struct Pack { let index: Data, file: Data, count: Int }

    let folder: URL
    private var packs: [Pack] = []
    private var commits: [String: Commit] = [:]
    private var bases: [String: (Kind, Data)] = [:]
    private(set) lazy var shallow = Set(text("shallow")?.split(separator: "\n").map(String.init) ?? [])
    /// Riferimenti (`refs/tags/1.0`) e, per i tag con un messaggio, l'oggetto che indicano.
    private(set) lazy var references = readReferences()

    /// Il repository che contiene una cartella; nil se non ce n'è uno.
    static func containing(_ url: URL, root: URL) throws -> (repository: GitRepository, top: URL)? {
        var url = url.standardizedFileURL
        while ProjectPaths.isInside(url, root: root) || ProjectPaths.canonical(url) == ProjectPaths.canonical(root) {
            let git = url.appendingPathComponent(".git")
            if ProjectPaths.isDirectory(git) { return (try GitRepository(git), url) }
            guard !FileManager.default.fileExists(atPath: git.path) else { throw ShellUnsupported(detail: "git in un sottomodulo") }
            guard url.path != "/", ProjectPaths.canonical(url) != ProjectPaths.canonical(root) else { return nil }
            url.deleteLastPathComponent()
        }
        return nil
    }

    init(_ folder: URL) throws {
        self.folder = folder
        guard !FileManager.default.fileExists(atPath: folder.appendingPathComponent("objects/info/alternates").path) else { throw ShellUnsupported(detail: "git con oggetti in un altro repository") }
        let config = config
        guard !config.contains(where: { $0.key == "extensions.objectformat" && $0.value != "sha1" || $0.key == "extensions.refstorage" && $0.value != "files" }) else { throw ShellUnsupported(detail: "questo formato di git") }
        let place = folder.appendingPathComponent("objects/pack")
        for name in ((try? FileManager.default.contentsOfDirectory(atPath: place.path)) ?? []).sorted() where name.hasSuffix(".idx") {
            let index = try Data(contentsOf: place.appendingPathComponent(name), options: .alwaysMapped), file = try Data(contentsOf: place.appendingPathComponent(String(name.dropLast(3)) + "pack"), options: .alwaysMapped)
            guard index.count > 1072, index.prefix(8).elementsEqual([0xFF, 0x74, 0x4F, 0x63, 0, 0, 0, 2]) else { throw ShellUnsupported(detail: "questo formato di git") }
            packs.append(Pack(index: index, file: file, count: Self.word(index, 8 + 255 * 4)))
        }
    }

    private static func word(_ data: Data, _ offset: Int) -> Int { data.withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self))) } }
    private static func hex(_ data: some Sequence<UInt8>) -> String { data.map { String(format: "%02x", $0) }.joined() }
    private func text(_ path: String) -> String? { try? String(contentsOf: folder.appendingPathComponent(path), encoding: .utf8) }

    // MARK: Oggetti

    private static func inflate(_ data: Data, size: Int?) throws -> Data {
        // Compression vuole i dati senza i due byte iniziali di zlib.
        guard data.count > 2 else { throw OnDeviceError("Il repository Git è danneggiato.") }
        var capacity = size.map { $0 + 1 } ?? max(4096, data.count * 6)
        while true {
            var out = Data(count: capacity)
            let count = out.withUnsafeMutableBytes { target in
                data.withUnsafeBytes { compression_decode_buffer(target.bindMemory(to: UInt8.self).baseAddress!, capacity, $0.bindMemory(to: UInt8.self).baseAddress! + 2, data.count - 2, nil, COMPRESSION_ZLIB) }
            }
            if let size { guard count == size else { throw OnDeviceError("Il repository Git è danneggiato.") } } else if count == capacity {
                guard capacity < 256 << 20 else { throw OnDeviceError("Un file del repository Git è troppo grande.") }
                capacity *= 4
                continue
            }
            guard count > 0 || size == 0 else { throw OnDeviceError("Il repository Git è danneggiato.") }
            return out.prefix(count)
        }
    }

    private func object(_ id: String) throws -> (Kind, Data) {
        guard id.count == 40 else { throw OnDeviceError("Il repository Git è danneggiato.") }
        if let loose = try? Data(contentsOf: folder.appendingPathComponent("objects/\(id.prefix(2))/\(id.dropFirst(2))")) {
            let all = try Self.inflate(loose, size: nil)
            guard let end = all.firstIndex(of: 0) else { throw OnDeviceError("Il repository Git è danneggiato.") }
            let kinds: [String: Kind] = ["commit": .commit, "tree": .tree, "blob": .blob, "tag": .tag]
            guard let kind = kinds[String(decoding: all[..<end], as: UTF8.self).split(separator: " ").first.map(String.init) ?? ""] else { throw OnDeviceError("Il repository Git è danneggiato.") }
            return (kind, Data(all[(end + 1)...]))
        }
        for (number, pack) in packs.enumerated() { if let offset = position(id, in: pack) { return try packed(number, offset, depth: 0) } }
        throw OnDeviceError("Nel repository Git manca l'oggetto \(id.prefix(10)).")
    }

    private func position(_ id: String, in pack: Pack) -> Int? {
        guard let first = Int(id.prefix(2), radix: 16) else { return nil }
        var low = first == 0 ? 0 : Self.word(pack.index, 8 + (first - 1) * 4), high = Self.word(pack.index, 8 + first * 4)
        while low < high {
            let middle = (low + high) / 2, name = name(middle, in: pack)
            if name == id { return offset(middle, in: pack) }
            if name < id { low = middle + 1 } else { high = middle }
        }
        return nil
    }

    private func name(_ number: Int, in pack: Pack) -> String { let start = 1032 + number * 20; return Self.hex(pack.index[start ..< start + 20]) }

    private func offset(_ number: Int, in pack: Pack) -> Int {
        let offset = Self.word(pack.index, 1032 + pack.count * 24 + number * 4)
        guard offset & 0x8000_0000 != 0 else { return offset }
        let start = 1032 + pack.count * 28 + (offset & 0x7FFF_FFFF) * 8
        return Self.word(pack.index, start) << 32 | Self.word(pack.index, start + 4)
    }

    private func packed(_ number: Int, _ offset: Int, depth: Int) throws -> (Kind, Data) {
        let key = "\(number)/\(offset)", file = packs[number].file
        if let known = bases[key] { return known }
        guard offset > 0, offset + 20 < file.count, depth < 5000 else { throw OnDeviceError("Il repository Git è danneggiato.") }
        var position = offset
        func next() -> Int { defer { position += 1 }; return position < file.count ? Int(file[position]) : 0 }
        var byte = next(), size = byte & 15, shift = 4
        let kind = byte >> 4 & 7
        while byte & 128 != 0 { byte = next(); size |= (byte & 127) << shift; shift += 7 }
        let result: (Kind, Data)
        switch kind {
        case 6, 7:
            let base: (Kind, Data)
            if kind == 6 {
                byte = next()
                var back = byte & 127
                while byte & 128 != 0 { byte = next(); back = (back + 1) << 7 | (byte & 127) }
                base = try packed(number, offset - back, depth: depth + 1)
            } else {
                let id = Self.hex(file[position ..< position + 20])
                position += 20
                base = try object(id)
            }
            result = (base.0, try Self.patch(base.1, with: try Self.inflate(file[position...], size: size)))
        default:
            guard let plain = Kind(rawValue: kind) else { throw OnDeviceError("Il repository Git è danneggiato.") }
            result = (plain, try Self.inflate(file[position...], size: size))
        }
        // Le basi si riusano spesso: si tengono quelle piccole, che sono i commit.
        if result.1.count < 16 << 10 { if bases.count > 4000 { bases.removeAll() }; bases[key] = result }
        return result
    }

    private static func patch(_ base: Data, with delta: Data) throws -> Data {
        let base = [UInt8](base), delta = [UInt8](delta)
        var position = 0
        func next() throws -> Int { guard position < delta.count else { throw OnDeviceError("Il repository Git è danneggiato.") }; defer { position += 1 }; return Int(delta[position]) }
        func size() throws -> Int { var value = 0, shift = 0, byte = 128; while byte & 128 != 0 { byte = try next(); value |= (byte & 127) << shift; shift += 7 }; return value }
        guard try size() == base.count else { throw OnDeviceError("Il repository Git è danneggiato.") }
        let total = try size()
        var out: [UInt8] = []
        out.reserveCapacity(total)
        while position < delta.count {
            let command = try next()
            if command & 128 != 0 {
                var from = 0, count = 0
                for bit in 0 ..< 4 where command & (1 << bit) != 0 { from |= try next() << (8 * bit) }
                for bit in 0 ..< 3 where command & (16 << bit) != 0 { count |= try next() << (8 * bit) }
                if count == 0 { count = 0x10000 }
                guard from + count <= base.count else { throw OnDeviceError("Il repository Git è danneggiato.") }
                out += base[from ..< from + count]
            } else {
                guard command > 0, position + command <= delta.count else { throw OnDeviceError("Il repository Git è danneggiato.") }
                out += delta[position ..< position + command]
                position += command
            }
        }
        guard out.count == total else { throw OnDeviceError("Il repository Git è danneggiato.") }
        return Data(out)
    }

    // MARK: Commit

    func commit(_ id: String) throws -> Commit {
        if let known = commits[id] { return known }
        let (kind, data) = try object(id)
        guard kind == .commit else { throw OnDeviceError("\(id.prefix(10)) non è un commit.") }
        let text = String(decoding: data, as: UTF8.self), split = text.range(of: "\n\n")
        var tree = "", parents: [String] = [], people: [String: Person] = [:]
        for line in text[..<(split?.lowerBound ?? text.endIndex)].split(separator: "\n") {
            guard let space = line.firstIndex(of: " "), space != line.startIndex else { continue }
            let value = String(line[line.index(after: space)...])
            switch line[..<space] {
            case "tree": tree = value
            case "parent": parents.append(value)
            case "author", "committer": people[String(line[..<space])] = Self.person(value)
            default: break
            }
        }
        guard let author = people["author"], let committer = people["committer"] else { throw OnDeviceError("Il repository Git è danneggiato.") }
        var message = split.map { String(text[$0.upperBound...]) } ?? ""
        while message.hasPrefix("\n") { message.removeFirst() }
        let commit = Commit(id: id, tree: tree, parents: shallow.contains(id) ? [] : parents, author: author, committer: committer, message: message)
        commits[id] = commit
        return commit
    }

    private static func person(_ text: String) -> Person? {
        guard let open = text.lastIndex(of: "<"), let close = text.lastIndex(of: ">"), open < close else { return nil }
        let rest = text[text.index(after: close)...].split(separator: " ")
        return Person(name: text[..<open].trimmingCharacters(in: .whitespaces), email: String(text[text.index(after: open) ..< close]), time: rest.first.flatMap { Int($0) } ?? 0, zone: rest.count > 1 ? String(rest[1]) : "+0000")
    }

    /// Dal più recente, come `git log`. `visit` restituisce falso per fermarsi.
    func walk(from starts: [String], excluding: Set<String> = [], _ visit: (Commit) throws -> Bool) throws {
        var seen = excluding, queue: [(commit: Commit, order: Int)] = [], order = 0
        func push(_ id: String) throws {
            guard seen.insert(id).inserted else { return }
            queue.append((try commit(id), order))
            order += 1
            var child = queue.count - 1
            while child > 0, isBefore(queue[child], queue[(child - 1) / 2]) { queue.swapAt(child, (child - 1) / 2); child = (child - 1) / 2 }
        }
        func isBefore(_ a: (commit: Commit, order: Int), _ b: (commit: Commit, order: Int)) -> Bool { a.commit.committer.time != b.commit.committer.time ? a.commit.committer.time > b.commit.committer.time : a.order < b.order }
        for id in starts { try push(id) }
        while !queue.isEmpty {
            queue.swapAt(0, queue.count - 1)
            let next = queue.removeLast().commit
            var parent = 0
            while true {
                var best = parent
                for child in [2 * parent + 1, 2 * parent + 2] where child < queue.count && isBefore(queue[child], queue[best]) { best = child }
                if best == parent { break }
                queue.swapAt(parent, best)
                parent = best
            }
            guard try visit(next) else { return }
            for id in next.parents { try push(id) }
        }
    }

    func reachable(from id: String) throws -> Set<String> {
        var found = Set<String>(), stack = [id]
        while let next = stack.popLast() { if found.insert(next).inserted { stack += try commit(next).parents } }
        return found
    }

    // MARK: Riferimenti

    private func readReferences() -> [String: String] {
        var found: [String: String] = [:]
        for line in text("packed-refs")?.split(separator: "\n") ?? [] where !line.hasPrefix("#") && !line.hasPrefix("^") {
            let parts = line.split(separator: " ", maxSplits: 1)
            if parts.count == 2 { found[String(parts[1])] = String(parts[0]) }
        }
        let base = folder.appendingPathComponent("refs")
        for name in FileManager.default.enumerator(atPath: base.path)?.compactMap({ $0 as? String }) ?? [] where !ProjectPaths.isDirectory(base.appendingPathComponent(name)) {
            if let id = follow("refs/" + name) { found["refs/" + name] = id }
        }
        return found
    }

    private func follow(_ name: String, depth: Int = 0) -> String? {
        guard depth < 6, let text = text(name)?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        guard text.hasPrefix("ref: ") else { return text.count == 40 ? text : nil }
        let target = String(text.dropFirst(5))
        return follow(target, depth: depth + 1) ?? packedReference(target)
    }

    private func packedReference(_ name: String) -> String? {
        text("packed-refs")?.split(separator: "\n").first { $0.hasSuffix(" " + name) }.map { String($0.prefix(40)) }
    }

    /// Il ramo attuale; nil se HEAD indica direttamente un commit.
    var branch: String? {
        guard let head = text("HEAD")?.trimmingCharacters(in: .whitespacesAndNewlines), head.hasPrefix("ref: refs/heads/") else { return nil }
        return String(head.dropFirst(16))
    }
    var head: String? { follow("HEAD") }

    /// Il commit indicato da un tag, anche con un messaggio.
    func peel(_ id: String) throws -> (commit: String?, tagger: Person?) {
        let (kind, data) = try object(id)
        guard kind == .tag else { return (kind == .commit ? id : nil, nil) }
        let lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
        guard let target = lines.first(where: { $0.hasPrefix("object ") }) else { return (nil, nil) }
        return (try peel(String(target.dropFirst(7))).commit, lines.first { $0.hasPrefix("tagger ") }.flatMap { Self.person(String($0.dropFirst(7))) } ?? Person(name: "", email: "", time: 0, zone: "+0000"))
    }

    /// L'oggetto indicato da un testo come `HEAD~2`, `v1.0^{commit}`, `main` o `a1b2c3d`.
    func resolve(_ text: String) throws -> String? {
        if let mark = text.firstIndex(where: { "^~".contains($0) }), mark != text.startIndex {
            guard let start = try resolve(String(text[..<mark])) else { return nil }
            var id = start, rest = text[mark...]
            while let symbol = rest.popFirst() {
                if symbol == "^", rest.hasPrefix("{") {
                    guard let end = rest.firstIndex(of: "}"), ["{commit", "{", "{}"].contains(String(rest[..<end])) else { throw ShellUnsupported(detail: "git \(text)") }
                    rest = rest[rest.index(after: end)...]
                    guard let commit = try peel(id).commit else { return nil }
                    id = commit
                    continue
                }
                guard symbol == "^" || symbol == "~" else { throw ShellUnsupported(detail: "git \(text)") }
                let digits = rest.prefix { $0.isNumber }, number = Int(digits) ?? 1
                rest = rest.dropFirst(digits.count)
                guard let commit = try peel(id).commit else { return nil }
                id = commit
                if symbol == "^" {
                    if number == 0 { continue }
                    let parents = try self.commit(id).parents
                    guard number <= parents.count else { return nil }
                    id = parents[number - 1]
                } else { for _ in 0 ..< number { guard let parent = try self.commit(id).parents.first else { return nil }; id = parent } }
            }
            return id
        }
        guard !text.contains("@{"), !text.contains(":") else { throw ShellUnsupported(detail: "git \(text)") }
        if text == "HEAD" || text == "@" { return head }
        for name in [text, "refs/\(text)", "refs/tags/\(text)", "refs/heads/\(text)", "refs/remotes/\(text)", "refs/remotes/\(text)/HEAD"] { if let id = references[name] { return id } }
        guard text.count >= 4, text.count <= 40, text.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        let found = names(startingWith: text.lowercased())
        return found.count == 1 ? found.first : nil
    }

    private func names(startingWith prefix: String) -> Set<String> {
        var found = Set<String>()
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("objects/\(prefix.prefix(2))").path)) ?? [] where name.count == 38 && (prefix.prefix(2) + name).hasPrefix(prefix) { found.insert(prefix.prefix(2) + name) }
        guard let first = Int(prefix.prefix(2), radix: 16) else { return found }
        for pack in packs {
            var low = first == 0 ? 0 : Self.word(pack.index, 8 + (first - 1) * 4)
            let end = Self.word(pack.index, 8 + first * 4)
            var high = end
            while low < high { let middle = (low + high) / 2; if name(middle, in: pack) < prefix { low = middle + 1 } else { high = middle } }
            while low < end { let name = name(low, in: pack); guard name.hasPrefix(prefix) else { break }; found.insert(name); low += 1 }
        }
        return found
    }

    /// L'inizio di un identificativo, abbastanza lungo da non essere ambiguo. La lunghezza minima cresce con il repository, come in Git.
    func short(_ id: String, length: Int? = nil) -> String {
        let count = packs.reduce(0) { $0 + $1.count }
        var length = min(40, max(4, length ?? config.last { $0.key == "core.abbrev" }.flatMap { Int($0.value) } ?? max(7, (Int.bitWidth - count.leadingZeroBitCount + 1) / 2)))
        while length < 40, names(startingWith: String(id.prefix(length))).count > 1 { length += 1 }
        return String(id.prefix(length))
    }

    /// Le impostazioni del repository, con sezione e nome in minuscolo.
    var config: [(key: String, value: String)] {
        var section = "", found: [(String, String)] = []
        for line in text("config")?.components(separatedBy: "\n").map({ $0.trimmingCharacters(in: .whitespaces) }) ?? [] where !line.isEmpty && !line.hasPrefix("#") && !line.hasPrefix(";") {
            if line.hasPrefix("["), let end = line.lastIndex(of: "]") {
                let parts = line[line.index(after: line.startIndex) ..< end].split(separator: " ", maxSplits: 1)
                section = (parts.first ?? "").lowercased() + (parts.count > 1 ? "." + parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"")) : "")
            } else {
                let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                found.append(("\(section).\(parts[0].lowercased())", parts.count > 1 ? parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"")) : "true"))
            }
        }
        return found
    }

    // MARK: File

    private func files(tree: String, prefix: String = "", into all: inout [String: String]) throws {
        let bytes = [UInt8](try object(tree).1)
        var position = 0
        while position < bytes.count {
            guard let space = bytes[position...].firstIndex(of: 32), let end = bytes[space...].firstIndex(of: 0), end + 20 < bytes.count + 0 || end + 21 == bytes.count else { throw OnDeviceError("Il repository Git è danneggiato.") }
            let mode = String(decoding: bytes[position ..< space], as: UTF8.self), name = prefix + String(decoding: bytes[(space + 1) ..< end], as: UTF8.self), id = Self.hex(bytes[(end + 1) ..< (end + 21)])
            if mode == "40000" { try files(tree: id, prefix: name + "/", into: &all) } else { all[name] = "\(mode) \(id)" }
            position = end + 21
        }
    }

    /// Vero se un file seguito da Git è diverso da quello dell'ultimo commit.
    func isModified(read: (String) throws -> (data: Data, isExecutable: Bool, isLink: Bool)?) throws -> Bool {
        guard let head, let index = try? Data(contentsOf: folder.appendingPathComponent("index")) else { return false }
        guard index.count > 12, index.prefix(4).elementsEqual(Array("DIRC".utf8)), [2, 3].contains(Self.word(index, 4)) else { throw ShellUnsupported(detail: "questo formato di git") }
        var committed: [String: String] = [:], staged: [String: String] = [:], position = 12
        try files(tree: try commit(head).tree, into: &committed)
        for _ in 0 ..< Self.word(index, 8) {
            guard position + 62 < index.count else { throw OnDeviceError("Il repository Git è danneggiato.") }
            let mode = String(Self.word(index, position + 24), radix: 8), id = Self.hex(index[(position + 40) ..< (position + 60)]), flags = Self.word(index, position + 58) & 0xFFFF
            let start = position + (flags & 0x4000 != 0 ? 64 : 62)
            guard let end = index[start...].firstIndex(of: 0) else { throw OnDeviceError("Il repository Git è danneggiato.") }
            staged[String(decoding: index[start ..< end], as: UTF8.self)] = "\(mode) \(id)"
            position += (end - position + 8) / 8 * 8
        }
        if staged != committed { return true }
        for (path, entry) in staged {
            let mode = entry.prefix(6)
            if mode == "160000" { continue }
            guard let file = try read(path) else { return true }
            guard !file.isLink, mode != "120000" else { continue }
            var hasher = Insecure.SHA1()
            hasher.update(data: Data("blob \(file.data.count)\0".utf8))
            hasher.update(data: file.data)
            if Self.hex(hasher.finalize()) != entry.dropFirst(7) {
                // Git può trasformare i file quando li scrive su disco: allora un contenuto diverso non dice nulla.
                if FileManager.default.fileExists(atPath: folder.deletingLastPathComponent().appendingPathComponent(".gitattributes").path) { throw ShellUnsupported(detail: "git con .gitattributes") }
                return true
            }
            if (mode == "100755") != file.isExecutable, !config.contains(where: { $0.key == "core.filemode" && $0.value == "false" }) { return true }
        }
        return false
    }
}
