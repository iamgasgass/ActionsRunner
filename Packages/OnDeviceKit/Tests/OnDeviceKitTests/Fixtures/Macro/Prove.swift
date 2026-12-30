import Foundation
import SwiftCompilerPlugin
import SwiftDiagnostics
import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros
#if canImport(SwiftSyntax999)
#error("modulo inesistente")
#endif

@main struct Prove: CompilerPlugin {
    let providingMacros: [Macro.Type] = [Raddoppia.self, Nomi.self, Rompi.self]
}

enum Errore: String, DiagnosticMessage {
    case manca = "serve un numero"
    var message: String { rawValue }
    var diagnosticID: MessageID { MessageID(domain: "Prove", id: rawValue) }
    var severity: DiagnosticSeverity { .error }
}

/// Un errore lanciato, uno segnalato, e un po' di Foundation.
public struct Raddoppia: ExpressionMacro {
    struct Troppo: Error, CustomStringConvertible { let description: String }
    public static func expansion(of node: some FreestandingMacroExpansionSyntax, in context: some MacroExpansionContext) throws -> ExprSyntax {
        guard let argument = node.arguments.first?.expression.as(IntegerLiteralExprSyntax.self), let number = Int(argument.literal.text) else {
            context.diagnose(Diagnostic(node: Syntax(node), message: Errore.manca))
            return "0"
        }
        guard number < 1000 else { throw Troppo(description: String(format: "%d è troppo", number)) }
        return "(\(raw: number) * 2)"
    }
}

/// Generici, chiusure, protocolli e un visitatore: quasi tutto il codice che una macro vera usa.
public struct Nomi: MemberMacro, ExtensionMacro {
    final class Visitatore: SyntaxVisitor {
        var trovati: [String: String] = [:]
        override func visit(_ node: VariableDeclSyntax) -> SyntaxVisitorContinueKind {
            for binding in node.bindings { trovati[binding.pattern.trimmedDescription] = binding.typeAnnotation?.type.trimmedDescription ?? "Any" }
            return .skipChildren
        }
    }
    public static func expansion(of node: AttributeSyntax, providingMembersOf declaration: some DeclGroupSyntax, conformingTo protocols: [TypeSyntax], in context: some MacroExpansionContext) throws -> [DeclSyntax] {
        let visitatore = Visitatore(viewMode: .sourceAccurate)
        visitatore.walk(declaration.memberBlock)
        let campi = visitatore.trovati.sorted { $0.key < $1.key }
        return [try DeclSyntax(VariableDeclSyntax("static var campi: [String]") { for campo in campi { ExprSyntax("print(\(literal: campo.key + ":" + campo.value))") } })]
    }
    public static func expansion(of node: AttributeSyntax, attachedTo declaration: some DeclGroupSyntax, providingExtensionsOf type: some TypeSyntaxProtocol, conformingTo protocols: [TypeSyntax],
                                 in context: some MacroExpansionContext) throws -> [ExtensionDeclSyntax] {
        [try ExtensionDeclSyntax("extension \(type.trimmed): Descritto {}")]
    }
}

public struct Rompi: ExpressionMacro {
    public static func expansion(of node: some FreestandingMacroExpansionSyntax, in context: some MacroExpansionContext) throws -> ExprSyntax {
        switch node.arguments.count {
        case 0: fatalError("rotta apposta")
        case 1: exit(3)
        default: while true { if node.arguments.isEmpty { break } }
        }
        return "0"
    }
}
