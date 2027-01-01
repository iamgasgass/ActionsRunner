import Foundation

/// Le espressioni di Swift che un Package.swift può usare.
indirect enum ManifestExpr {
    case string([Piece])
    case integer(Int), double(Double), bool(Bool), null
    case array([ManifestExpr])
    case dictionary([(ManifestExpr, ManifestExpr)])
    case tuple([ManifestArgument])
    case name(String)
    /// `.membro`
    case implicit(String)
    /// `base.membro`
    case member(ManifestExpr, String)
    case index(ManifestExpr, [ManifestArgument])
    case call(ManifestExpr, [ManifestArgument], line: Int)
    case not(ManifestExpr), negative(ManifestExpr)
    /// `&nome`
    case reference(String)
    case binary(ManifestExpr, String, ManifestExpr)
    case range(ManifestExpr?, String, ManifestExpr?)
    case ternary(ManifestExpr, ManifestExpr, ManifestExpr)
    case closure(ManifestFunction)
    /// `if` e `switch` usati come valori.
    case statement(ManifestStatement)
    /// `try?`
    case attempt(ManifestExpr)
    case cast(ManifestExpr, type: String, isTest: Bool)
    /// `\.nome.altro`
    case keyPath([String])

    enum Piece {
        case text(String)
        case code(ManifestExpr)
    }
}

struct ManifestArgument {
    let label: String?
    let value: ManifestExpr
}

final class ManifestFunction {
    struct Parameter {
        /// nil quando si passa senza etichetta.
        let label: String?
        let name: String
        let type: String
        let isVariadic: Bool
        let standard: ManifestExpr?
    }

    let name: String
    let parameters: [Parameter]
    let result: String
    let body: [ManifestStatement]
    let isStatic: Bool

    init(name: String, parameters: [Parameter], result: String, body: [ManifestStatement], isStatic: Bool) {
        self.name = name; self.parameters = parameters; self.result = result; self.body = body; self.isStatic = isStatic
    }
}

indirect enum ManifestPattern {
    case any
    case bind(String)
    case tuple([(label: String?, pattern: ManifestPattern)])
    /// `.caso` e `.caso(let x)`
    case enumCase(String, [(label: String?, pattern: ManifestPattern)])
    case some(ManifestPattern)
    case value(ManifestExpr)
    case type(String)
}

struct ManifestStatement {
    enum Condition {
        case test(ManifestExpr)
        case match(ManifestPattern, ManifestExpr)
    }

    struct Case {
        /// Vuoto per `default`.
        let patterns: [(pattern: ManifestPattern, condition: ManifestExpr?)]
        let body: [ManifestStatement]
    }

    indirect enum Kind {
        case binding(ManifestPattern, type: String, ManifestExpr?)
        case computed(String, type: String, [ManifestStatement])
        case function(ManifestFunction)
        case type(ManifestType)
        case expression(ManifestExpr)
        case assign(ManifestExpr, String, ManifestExpr)
        case when([(conditions: [Condition], body: [ManifestStatement])], otherwise: [ManifestStatement]?)
        case require([Condition], otherwise: [ManifestStatement])
        case each(ManifestPattern, in: ManifestExpr, where: ManifestExpr?, [ManifestStatement])
        case loop([Condition], [ManifestStatement])
        case repeated([ManifestStatement], while: ManifestExpr)
        case select(ManifestExpr, [Case])
        case exit(ManifestExpr?)
        case stop, next, fallThrough
        case attempt([ManifestStatement], rescue: [ManifestStatement]?)
        case raise(ManifestExpr)
    }

    let line: Int
    let kind: Kind
}

/// `struct`, `class`, `enum` o l'insieme delle `extension` di un tipo.
final class ManifestType {
    let name: String
    /// nil per un'estensione.
    let form: String?
    var stored: [(name: String, type: String, value: ManifestExpr?)] = []
    var computed: [String: (type: String, body: [ManifestStatement])] = [:]
    var statics: [String: (type: String, value: ManifestExpr?)] = [:]
    var staticComputed: [String: (type: String, body: [ManifestStatement])] = [:]
    var functions: [String: [ManifestFunction]] = [:]
    var cases: [(name: String, raw: ManifestExpr?)] = []
    var nested: [ManifestType] = []

    init(name: String, form: String?) { self.name = name; self.form = form }
}
