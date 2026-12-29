import Foundation

/// Ciò che un file Swift definisce e ciò che usa, letto dal `.swiftdeps` scritto dal compilatore. Con questi grafi si sa
/// quali altri file vanno ritradotti quando uno cambia.
struct SwiftDependencyGraph: Equatable {
    struct Key: Hashable {
        /// `NodeKind` e `DeclAspect` del compilatore; aspetto 0 = interfaccia, 1 = implementazione.
        let kind: UInt8, aspect: UInt8
        let context: String, name: String
    }

    /// Le definizioni del file, con l'impronta dell'interfaccia quando il compilatore la calcola.
    private(set) var provided: [Key: String?] = [:]
    /// I nomi da cui il file dipende, compresi i propri.
    private(set) var used: Set<Key> = []

    init(provided: [Key: String?], used: Set<Key>) { self.provided = provided; self.used = used }

    /// Le definizioni aggiunte, tolte o con un'interfaccia diversa.
    func changes(from old: SwiftDependencyGraph) -> Set<Key> {
        var changed = Set(old.provided.keys).subtracting(provided.keys)
        for (key, print) in provided {
            guard let before = old.provided[key] else { changed.insert(key); continue }
            if let print, print != before { changed.insert(key) }
        }
        return changed
    }

    /// I file che dipendono, anche attraverso altri, da definizioni cambiate. `changes` è per file.
    ///
    /// Il driver di Swift si ferma a chi usa direttamente un nome cambiato, ma traducendo più file insieme il compilatore non
    /// registra tutte le dipendenze indirette: `let x = f()` in un file, o una `struct` dentro un'altra, cambiano per chi le usa
    /// senza che cambi il loro testo. Qui chi usa un nome cambiato si considera cambiato a sua volta.
    static func affected(by changes: [String: Set<Key>], in graphs: [String: SwiftDependencyGraph]) -> Set<String> {
        var users: [Key: [String]] = [:]
        for (file, graph) in graphs { for key in graph.used { users[key, default: []].append(file) } }
        var seen = Set<Key>(), files = Set<String>()
        var queue = changes.values.flatMap { $0 }
        while let key = queue.popLast() {
            // Si usa sempre l'interfaccia, che cambia insieme all'implementazione.
            guard seen.insert(key).inserted else { continue }
            for file in users[key] ?? [] where files.insert(file).inserted { queue += graphs[file]!.provided.keys }
        }
        return files
    }
}

// MARK: Lettura

extension SwiftDependencyGraph {
    /// nil se il formato non è quello atteso: chi chiama deve ricompilare tutto.
    init?(_ data: Data) {
        guard let graph = try? Self.read([UInt8](data)) else { return nil }
        self = graph
    }

    private struct Malformed: Error {}

    /// Il formato è un bitstream di LLVM: firma `DEPS`, blocco descrittivo, poi un blocco di record (`FineGrainedDependencyFormat.h`).
    private static func read(_ bytes: [UInt8]) throws -> SwiftDependencyGraph {
        guard bytes.starts(with: Array("DEPS".utf8)) else { throw Malformed() }
        var reader = BitReader(bytes: bytes, position: 32)
        var width = 2
        // Fuori dai blocchi le abbreviazioni sono di 2 bit; il primo blocco (0) serve solo agli strumenti di diagnosi.
        while true {
            guard try reader.fixed(width) == 1 else { throw Malformed() }
            let block = try reader.variable(8), inner = try reader.variable(4)
            try reader.align()
            let words = try reader.fixed(32)
            if block == 8 { width = Int(inner); break }
            guard block == 0 else { throw Malformed() }
            try reader.skip(words * 32)
        }
        guard (2...32).contains(width) else { throw Malformed() }

        var abbreviations: [[Operand]] = [], names = [""]
        var nodes: [(key: Key, provides: Bool, print: String?, needs: [Int])] = []
        var sawVersion = false
        while true {
            switch try reader.fixed(width) {
            case 0:
                guard sawVersion else { throw Malformed() }
                return assemble(nodes)
            case 2: abbreviations.append(try reader.abbreviation())
            case let id where id >= 4 && id - 4 < UInt64(abbreviations.count):
                let (values, blob) = try reader.record(abbreviations[Int(id) - 4])
                guard let code = values.first else { throw Malformed() }
                switch (code, values.count) {
                case (1, 3):
                    guard values[1] == 1, values[2] == 0 else { throw Malformed() }
                    sawVersion = true
                case (2, 6):
                    guard values[3] < UInt64(names.count), values[4] < UInt64(names.count) else { throw Malformed() }
                    nodes.append((Key(kind: UInt8(values[1]), aspect: UInt8(values[2]), context: names[Int(values[3])], name: names[Int(values[4])]), values[5] == 1, nil, []))
                case (3, 1):
                    guard !nodes.isEmpty else { throw Malformed() }
                    nodes[nodes.count - 1].print = String(decoding: blob, as: UTF8.self)
                case (4, 2):
                    guard !nodes.isEmpty, values[1] < UInt64(Int32.max) else { throw Malformed() }
                    nodes[nodes.count - 1].needs.append(Int(values[1]))
                case (5, 1): names.append(String(decoding: blob, as: UTF8.self))
                default: throw Malformed()
                }
            default: throw Malformed()
            }
        }

        func assemble(_ nodes: [(key: Key, provides: Bool, print: String?, needs: [Int])]) -> SwiftDependencyGraph {
            var graph = SwiftDependencyGraph(provided: [:], used: [])
            for node in nodes where node.provides {
                graph.provided[node.key] = .some(node.print)
                for need in node.needs where nodes.indices.contains(need) { graph.used.insert(nodes[need].key) }
            }
            return graph
        }
    }

    private enum Operand { case literal(UInt64), fixed(Int), variable(Int), blob }

    private struct BitReader {
        let bytes: [UInt8]
        var position: Int

        mutating func fixed(_ width: Int) throws -> UInt64 {
            guard width <= 64, position + width <= bytes.count * 8 else { throw Malformed() }
            var value: UInt64 = 0, done = 0
            while done < width {
                let bit = position & 7, take = min(8 - bit, width - done)
                value |= UInt64((bytes[position >> 3] >> bit) & UInt8((1 << take) - 1)) << done
                done += take
                position += take
            }
            return value
        }

        mutating func variable(_ width: Int) throws -> UInt64 {
            guard (2...32).contains(width) else { throw Malformed() }
            var value: UInt64 = 0, shift = 0
            let more = UInt64(1) << (width - 1)
            while true {
                let piece = try fixed(width)
                guard shift < 64 else { throw Malformed() }
                value |= (piece & (more - 1)) << shift
                if piece & more == 0 { return value }
                shift += width - 1
            }
        }

        mutating func align() throws { try skip((32 - position % 32) % 32) }

        mutating func skip(_ bits: some BinaryInteger) throws {
            guard bits >= 0, UInt64(bits) <= UInt64(bytes.count * 8 - position) else { throw Malformed() }
            position += Int(bits)
        }

        mutating func abbreviation() throws -> [Operand] {
            try (0..<(variable(5))).map { _ in
                if try fixed(1) == 1 { return .literal(try variable(8)) }
                switch try fixed(3) {
                case 1: return .fixed(Int(truncatingIfNeeded: try variable(5)))
                case 2: return .variable(Int(truncatingIfNeeded: try variable(5)))
                case 5: return .blob
                default: throw Malformed()
                }
            }
        }

        mutating func record(_ operands: [Operand]) throws -> (values: [UInt64], blob: ArraySlice<UInt8>) {
            var values: [UInt64] = [], blob: ArraySlice<UInt8> = []
            for operand in operands {
                switch operand {
                case .literal(let value): values.append(value)
                case .fixed(let width): values.append(try fixed(width))
                case .variable(let width): values.append(try variable(width))
                case .blob:
                    let count = try variable(6)
                    try align()
                    let start = position >> 3
                    guard count <= UInt64(bytes.count - start) else { throw Malformed() }
                    blob = bytes[start..<start + Int(count)]
                    position += Int(count) * 8
                    try align()
                }
            }
            return (values, blob)
        }
    }
}
