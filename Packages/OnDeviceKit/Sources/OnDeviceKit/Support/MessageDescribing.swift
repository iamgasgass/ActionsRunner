import Foundation

/// Errore con un messaggio pensato per essere mostrato così com'è all'utente.
public protocol MessageDescribing: LocalizedError {
    func messageText() -> String
}

extension MessageDescribing {
    public var errorDescription: String? { messageText() }
}

/// Errore con un testo libero, per i casi che non hanno bisogno di essere distinti in codice.
public struct OnDeviceError: MessageDescribing, Equatable, Sendable {
    public let text: String
    public init(_ text: String) { self.text = text }
    public func messageText() -> String { text }

    /// Il testo da mostrare per un errore qualunque.
    public static func describe(_ error: Error) -> String { (error as? MessageDescribing)?.messageText() ?? error.localizedDescription }
}
