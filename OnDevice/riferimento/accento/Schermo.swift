import SwiftUI
import UIKit

/// Misura il colore d'accento e la richiesta di cambiare icona con l'app sullo schermo. La usano l'app di prova del motore e la stessa vista
/// compilata da Xcode, che dice qual è il risultato giusto.
struct Schermo: View {
    @Environment(\.self) private var ambiente
    var body: some View {
        Color.clear.frame(width: 1, height: 1).task {
            for passo in 1...8 {
                try? await Task.sleep(for: .seconds(1))
                scrivi("\(passo)s \(misura())", in: "schermo.txt")
                if passo == 2 { icona() }
            }
        }
    }

    private func scrivi(_ testo: String, in nome: String) { try? testo.write(to: URL.documentsDirectory.appending(path: nome), atomically: true, encoding: .utf8) }

    private func misura() -> String {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let stati = scene.map { "\($0.activationState.rawValue)/\($0.windows.count)" }.joined(separator: ",")
        let finestra = scene.flatMap(\.windows).first
        func testo(_ colore: UIColor?) -> String { colore.map { "\(Color($0.resolvedColor(with: finestra?.traitCollection ?? .current)).resolve(in: ambiente))" } ?? "-" }
        return "accento=\(Color.accentColor.resolve(in: ambiente)) tintColor=\(testo(.tintColor)) finestra=\(testo(finestra?.tintColor)) catalogo=\(testo(UIColor(named: "Tinta"))) app=\(UIApplication.shared.applicationState.rawValue) scene=\(stati)"
    }

    /// iOS mostra un avviso: la risposta può arrivare tardi o mai.
    private func icona() {
        scrivi("richiesta, consentita: \(UIApplication.shared.supportsAlternateIcons)", in: "icona.txt")
        UIApplication.shared.setAlternateIconName("Retro") { @Sendable errore in
            let testo = errore.map { "\($0)" } ?? "cambiata"
            Task { @MainActor in scrivi("\(testo), ora: \(UIApplication.shared.alternateIconName ?? "principale")", in: "icona.txt") }
        }
    }
}
