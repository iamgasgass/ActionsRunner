import Foundation

/// Un valore calcolato eseguendo un Package.swift.
indirect enum ManifestValue {
    case string(String), integer(Int), double(Double), bool(Bool), null
    case array([ManifestValue])
    case dictionary([(key: ManifestValue, value: ManifestValue)])
    case tuple([ManifestField])
    case range(ManifestValue?, String, ManifestValue?)
    /// Un oggetto di PackageDescription (`.target(…)`, `.linux`) o di un tipo scritto nel manifest.
    case node(ManifestNode)
    case function([ManifestClosure])
    case type(String)
    /// Un valore che qui non si può conoscere. Diventa un errore solo se serve davvero a compilare.
    case unknown(String)

    var isNull: Bool { if case .null = self { true } else { false } }
}

struct ManifestField {
    let label: String?
    var value: ManifestValue
}

/// `Package`, `Target` e `Product` sono classi anche in PackageDescription: chi li modifica in un ciclo cambia l'originale.
/// Le strutture scritte nel manifest si copiano invece a ogni assegnazione.
final class ManifestNode {
    /// Il tipo scritto nel manifest, se è uno di quelli.
    let type: String?
    /// `target`, `library`, `linux`… oppure il nome del caso di un'enumerazione.
    let kind: String
    var fields: [ManifestField]
    let isCopied: Bool

    init(type: String? = nil, kind: String, fields: [ManifestField] = [], isCopied: Bool = false) {
        self.type = type; self.kind = kind; self.fields = fields; self.isCopied = isCopied
    }

    subscript(_ label: String) -> ManifestValue? {
        get { fields.first { $0.label == label }?.value }
        set {
            guard let newValue else { return }
            if let at = fields.firstIndex(where: { $0.label == label }) { fields[at].value = newValue } else { fields.append(.init(label: label, value: newValue)) }
        }
    }
}

final class ManifestClosure {
    let code: ManifestFunction
    let scope: ManifestScope
    init(_ code: ManifestFunction, in scope: ManifestScope) { self.code = code; self.scope = scope }
}

final class ManifestScope {
    final class Box {
        var value: ManifestValue
        let type: String
        init(_ value: ManifestValue, type: String = "") { self.value = value; self.type = type }
    }

    let parent: ManifestScope?
    var variables: [String: Box] = [:]
    var computed: [String: (type: String, body: [ManifestStatement])] = [:]
    var functions: [String: [ManifestFunction]] = [:]
    /// `self`, dentro ai metodi.
    let receiver: Box?
    /// Il tipo di cui si vedono i membri statici senza nominarlo.
    let type: String?
    /// Il tipo che restituisce la funzione che si sta eseguendo.
    var result: String?

    init(parent: ManifestScope?, receiver: Box? = nil, type: String? = nil) { self.parent = parent; self.receiver = receiver; self.type = type }
}

extension ManifestValue {
    var fields: [ManifestField]? {
        switch self {
        case .tuple(let fields): fields
        case .node(let node): node.fields
        default: nil
        }
    }

    /// L'uguaglianza di Swift fra valori; nil se non si può stabilire.
    static func equal(_ a: ManifestValue, _ b: ManifestValue, depth: Int = 0) -> Bool? {
        guard depth < 64 else { return nil }
        func all(_ pairs: [(ManifestValue, ManifestValue)]) -> Bool? {
            for (x, y) in pairs {
                guard let same = equal(x, y, depth: depth + 1) else { return nil }
                if !same { return false }
            }
            return true
        }
        switch (a, b) {
        case (.unknown, _), (_, .unknown), (.function, _), (_, .function): return nil
        case (.null, .null): return true
        case (.string(let x), .string(let y)): return x == y
        case (.integer(let x), .integer(let y)): return x == y
        case (.double(let x), .double(let y)): return x == y
        case (.integer(let x), .double(let y)), (.double(let y), .integer(let x)): return Double(x) == y
        case (.bool(let x), .bool(let y)): return x == y
        case (.type(let x), .type(let y)): return x == y
        case (.array(let x), .array(let y)): return x.count == y.count ? all(Array(zip(x, y))) : false
        case (.tuple(let x), .tuple(let y)): return x.count == y.count ? all(zip(x, y).map { ($0.value, $1.value) }) : false
        case (.dictionary(let x), .dictionary(let y)):
            guard x.count == y.count else { return false }
            return all(x.map { pair in (pair.value, y.first { equal($0.key, pair.key, depth: depth + 1) == true }?.value ?? .null) })
        case (.node(let x), .node(let y)):
            if x === y { return true }
            return x.kind == y.kind && x.fields.count == y.fields.count ? all(zip(x.fields, y.fields).map { ($0.value, $1.value) }) : false
        default: return false
        }
    }

    /// Come lo scrive `"\(valore)"`.
    var text: String? {
        switch self {
        case .string(let value): value
        case .integer(let value): String(value)
        case .double(let value): String(value)
        case .bool(let value): String(value)
        case .null: "nil"
        case .node(let node) where node.fields.isEmpty: node.kind
        case .type(let name): name
        case .node(let node) where node.kind == "Version":
            node.fields.first.flatMap { if case .string(let text) = $0.value { text } else { node.fields.compactMap(\.value.text).joined(separator: ".") } }
        default: nil
        }
    }
}
