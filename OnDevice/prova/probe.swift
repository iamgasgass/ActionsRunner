import SwiftUI
import UIKit

@MainActor enum Esito {
    static var righe: [String] = []
    static func colore(_ image: UIImage?) -> String {
        guard let cg = image?.cgImage else { return "nil" }
        var p = [UInt8](repeating: 0, count: 4)
        let c = CGContext(data: &p, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.draw(cg, in: CGRect(x: -CGFloat(cg.width) / 2, y: -CGFloat(cg.height) / 2, width: CGFloat(cg.width), height: CGFloat(cg.height)))
        return "\(p)"
    }
    static func dipinta(_ color: UIColor) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20)).image { color.setFill(); $0.fill(CGRect(x: 0, y: 0, width: 20, height: 20)) }
    }
    static func dinamica() -> UIImage {
        let asset = UIImageAsset()
        asset.register(dipinta(.red), with: UITraitCollection(userInterfaceStyle: .light))
        asset.register(dipinta(.blue), with: UITraitCollection(userInterfaceStyle: .dark))
        return asset.image(with: UITraitCollection(userInterfaceStyle: .light))
    }
    static func disegnata() -> Image {
        let chiara = dipinta(.red), scura = dipinta(.blue)
        return Image(size: chiara.size, label: Text("x")) { c in
            c.draw(Image(uiImage: c.environment.colorScheme == .dark ? scura : chiara), in: CGRect(origin: .zero, size: chiara.size))
        }
    }
    static func istantanea(_ window: UIWindow) -> UIImage { UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) } }
    static func pixel(_ image: UIImage, _ x: CGFloat, _ y: CGFloat) -> String {
        let s = image.scale
        return colore(image.cgImage?.cropping(to: CGRect(x: (x - 2) * s, y: (y - 2) * s, width: 4 * s, height: 4 * s)).map { UIImage(cgImage: $0) })
    }
}

struct Tavola: View {
    static let nomi = ["dinamica", "dinamica resizable", "disegnata", "disegnata resizable", "disegnata template", "dinamica template", "Color.accentColor", ".tint", "bottone", "toggle", "UIColor.tintColor"]
    var body: some View {
        VStack(spacing: 0) {
            Image(uiImage: Esito.dinamica()).frame(width: 60, height: 40)
            Image(uiImage: Esito.dinamica()).resizable().frame(width: 60, height: 40)
            Esito.disegnata().frame(width: 60, height: 40)
            Esito.disegnata().resizable().frame(width: 60, height: 40)
            Esito.disegnata().renderingMode(.template).foregroundStyle(.green).frame(width: 60, height: 40)
            Image(uiImage: Esito.dinamica()).renderingMode(.template).foregroundStyle(.green).frame(width: 60, height: 40)
            Rectangle().fill(Color.accentColor).frame(width: 60, height: 40)
            Rectangle().fill(.tint).frame(width: 60, height: 40)
            Button {} label: { Rectangle().frame(width: 60, height: 40) }
            Button {} label: { Color.clear.frame(width: 60, height: 40) }.buttonStyle(.borderedProminent).buttonBorderShape(.roundedRectangle(radius: 0)).frame(width: 60, height: 40).clipped()
            Rectangle().fill(Color(uiColor: .tintColor)).frame(width: 60, height: 40)
        }.frame(width: 60, height: 440).ignoresSafeArea()
    }
}

// Lo stesso schema del codice generato: `main` del modulo copre quello di SwiftUI, che resta raggiungibile col selettore.
extension SwiftUI.App {
    @MainActor static func main() {
        Accento.installa()
        Self.SwiftUI::main()
    }
}

@MainActor enum Accento {
    static var installato = false
    static func installa() {
        installato = true
        NotificationCenter.default.addObserver(forName: UIWindow.didBecomeVisibleNotification, object: nil, queue: nil) { nota in
            MainActor.assumeIsolated { (nota.object as? UIWindow)?.tintColor = UIColor(red: 1, green: 0, blue: 1, alpha: 1) }
        }
    }
}

@main struct Prova: App {
    var body: some Scene {
        WindowGroup {
            Tavola().task {
                Esito.righe.append("main sostituito: \(Accento.installato)")
                for stile in [ColorScheme.light, .dark] {
                    let r = ImageRenderer(content: Esito.disegnata().environment(\.colorScheme, stile))
                    Esito.righe.append("ImageRenderer \(stile) disegnata \(Esito.colore(r.uiImage))")
                    let d = ImageRenderer(content: Image(uiImage: Esito.dinamica()).environment(\.colorScheme, stile))
                    Esito.righe.append("ImageRenderer \(stile) dinamica \(Esito.colore(d.uiImage))")
                }
                try? await Task.sleep(for: .seconds(1))
                let window = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.windows.first }.first!
                for stile in [UIUserInterfaceStyle.light, .dark, .light] {
                    window.overrideUserInterfaceStyle = stile
                    try? await Task.sleep(for: .seconds(1))
                    let foto = Esito.istantanea(window), y0 = (window.bounds.height - 440) / 2
                    for (i, nome) in Tavola.nomi.enumerated() {
                        Esito.righe.append("finestra \(stile == .dark ? "scura" : "chiara") \(nome): \(Esito.pixel(foto, window.bounds.midX, y0 + CGFloat(i) * 40 + 20))")
                    }
                }
                try? Esito.righe.joined(separator: "\n").write(to: URL.documentsDirectory.appending(path: "esito.txt"), atomically: true, encoding: .utf8)
            }
        }
    }
}
