import Foundation

// Derivato da AssetKit (https://github.com/xtool-org/AssetKit, licenza MIT), vedi NOTICE.

/// Il contenitore dei file `.car`: blocchi numerati, alcuni con un nome, e alberi di chiavi ordinate.
struct BOMStore {
    struct Entry {
        let key: Data
        let value: Data
    }

    // Il blocco 0 è vuoto.
    private var blocks = [Data()]
    private var names: [(name: String, block: UInt32)] = []

    @discardableResult
    mutating func add(_ data: Data, named name: String? = nil) -> UInt32 {
        blocks.append(data)
        let id = UInt32(blocks.count - 1)
        if let name { names.append((name, id)) }
        return id
    }

    func data() -> Data {
        var out = Data()
        out.reserveCapacity(blocks.reduce(1024) { $0 + $1.count + 24 })
        out.append(contentsOf: Array("BOMStore".utf8))
        out.append(Data(count: 504))
        var index = Data(big: UInt32(blocks.count))
        for (number, block) in blocks.enumerated() {
            index.append(big: number == 0 ? 0 : UInt32(out.count))
            index.append(big: UInt32(block.count))
            out.append(block)
        }
        var table = Data(big: UInt32(names.count))
        for (name, block) in names {
            table.append(big: block)
            table.append(UInt8(name.utf8.count))
            table.append(contentsOf: Array(name.utf8))
        }
        let start = UInt32(out.count)
        let header = [1, UInt32(blocks.count), start, UInt32(index.count), start + UInt32(index.count), UInt32(table.count)].reduce(into: Data()) { $0.append(big: $1) }
        out.replaceSubrange(8..<8 + header.count, with: header)
        return out + index + table
    }

    // MARK: Alberi

    private struct Node {
        /// Il valore in una foglia, il figlio nella radice.
        let pointer: UInt32
        let key: UInt32
        /// Le chiavi tutte lunghe uguali sono ripetute in fondo al nodo.
        let copy: Data?
    }

    mutating func addTree(_ entries: [Entry], named name: String) {
        let sorted = entries.sorted { $0.key.lexicographicallyPrecedes($1.key) }
        let lengths = Set(sorted.map(\.key.count)), fixed = lengths.count == 1 ? lengths.first : nil
        // Prima il valore, poi la chiave: iOS conta su quest'ordine.
        let nodes = sorted.map { entry in
            let value = add(entry.value)
            return Node(pointer: value, key: add(entry.key), copy: fixed == nil ? nil : entry.key)
        }
        addTree(nodes, blockSize: 4096, inline: false, keyLength: fixed.map(UInt32.init) ?? .max, named: name)
    }

    /// Un albero le cui chiavi sono numeri scritti nei nodi.
    mutating func addTree(numbered entries: [(key: UInt32, value: Data)], named name: String) {
        let nodes = entries.sorted { $0.key < $1.key }.map { Node(pointer: add($0.value), key: $0.key, copy: nil) }
        addTree(nodes, blockSize: 1024, inline: true, keyLength: 0, named: name)
    }

    private mutating func addTree(_ nodes: [Node], blockSize: Int, inline: Bool, keyLength: UInt32, named name: String) {
        let capacity = (blockSize - 16) / 8
        var root: UInt32
        if nodes.count <= capacity {
            root = add(Self.node(nodes, isLeaf: true, blockSize: blockSize))
        } else {
            let count = (nodes.count + capacity - 1) / capacity, first = UInt32(blocks.count)
            precondition(count <= capacity + 1)
            let leaves = (0..<count).map { Array(nodes[(nodes.count * $0 / count)..<(nodes.count * ($0 + 1) / count)]) }
            for (index, leaf) in leaves.enumerated() {
                let id = first + UInt32(index)
                add(Self.node(leaf, isLeaf: true, next: index == count - 1 ? 0 : id + 1, previous: index == 0 ? 0 : id - 1, blockSize: blockSize))
            }
            let separators = leaves.dropLast().enumerated().map { Node(pointer: first + UInt32($0), key: $1.last!.key, copy: $1.last!.copy) }
            root = add(Self.node(separators, isLeaf: false, last: first + UInt32(count - 1), blockSize: blockSize))
        }
        var header = Data("tree".utf8)
        for value in [1, root, UInt32(blockSize), UInt32(nodes.count)] { header.append(big: value) }
        header.append(inline ? 1 : 0)
        header.append(big: keyLength)
        header.append(big: 0)
        add(header, named: name)
    }

    private static func node(_ nodes: [Node], isLeaf: Bool, next: UInt32 = 0, previous: UInt32 = 0, last: UInt32 = 0, blockSize: Int) -> Data {
        var out = Data([0, isLeaf ? 1 : 0, UInt8(nodes.count >> 8), UInt8(nodes.count & 0xFF)])
        out.append(big: next)
        out.append(big: previous)
        for node in nodes {
            out.append(big: node.pointer)
            out.append(big: node.key)
        }
        out.append(big: last)
        var size = blockSize
        for case let copy? in nodes.map(\.copy) {
            out.append(copy)
            size += copy.count
        }
        return out + Data(count: size - out.count)
    }
}

extension Data {
    init(big value: UInt32) { self = Swift.withUnsafeBytes(of: value.bigEndian) { Data($0) } }
    mutating func append(big value: UInt32) { Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) } }
    mutating func append<T: FixedWidthInteger>(little value: T) { Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) } }
    /// Un testo in uno spazio di `length` byte.
    mutating func append(text: String, length: Int) {
        let bytes = text.utf8.prefix(length - 1)
        append(contentsOf: bytes)
        append(Data(count: length - bytes.count))
    }
}
