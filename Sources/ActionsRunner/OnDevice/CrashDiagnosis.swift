import Foundation
import MetricKit

/// Il motivo che iOS dà di una chiusura improvvisa. È l'unico modo di conoscere quelle decise dal sistema, che l'app non vede arrivare: iOS lo consegna
/// alla riapertura. Dentro a LiveContainer può non arrivare, perché per il sistema l'app è lui.
@MainActor
@Observable
final class CrashDiagnosis: NSObject, MXMetricManagerSubscriber {
    static let shared = CrashDiagnosis()
    /// Vuoto finché iOS non ha detto niente.
    private(set) var text = ""

    func start() {
        MXMetricManager.shared.add(self)
        add(Self.describe(MXMetricManager.shared.pastDiagnosticPayloads))
    }

    nonisolated func didReceive(_ payloads: [MXMetricPayload]) {}

    nonisolated func didReceive(_ payloads: [MXDiagnosticPayload]) {
        let text = Self.describe(payloads)
        Task { @MainActor in CrashDiagnosis.shared.add(text) }
    }

    private func add(_ new: String) { if !new.isEmpty, !text.contains(new) { text += (text.isEmpty ? "" : "\n") + new } }

    /// Solo l'ultima chiusura: i dettagli si copiano negli appunti.
    private nonisolated static func describe(_ payloads: [MXDiagnosticPayload]) -> String {
        guard let payload = payloads.max(by: { $0.timeStampEnd < $1.timeStampEnd }), let crash = payload.crashDiagnostics?.last else { return "" }
        let stack = String(decoding: crash.callStackTree.jsonRepresentation().prefix(6 << 10), as: UTF8.self)
        return """
        iOS: tipo \(crash.exceptionType.map { "\($0)" } ?? "-"), codice \(crash.exceptionCode.map { "\($0)" } ?? "-"), segnale \(crash.signal.map { "\($0)" } ?? "-")
        motivo: \(crash.terminationReason ?? "-")
        memoria: \(crash.virtualMemoryRegionInfo ?? "-")
        \(stack)
        """
    }
}
