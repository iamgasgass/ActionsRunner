import SwiftUI

@main struct Accento: App {
    init() {
        // Ciò che l'app di prova del motore fa prima dell'avvio, quando UIKit non è ancora pronto.
        let prima = ProcessInfo.processInfo.environment["PRIMA"] ?? ""
        if prima.contains("disegno") { _ = ImageRenderer(content: Color("Tinta").frame(width: 9, height: 9)).uiImage }
        if prima.contains("colore") { _ = UIColor(named: "Tinta")?.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark)) }
    }
    var body: some Scene { WindowGroup { VStack { Color.accentColor; Schermo() } } }
}
