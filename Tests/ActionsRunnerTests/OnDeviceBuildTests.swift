import Network
import OnDeviceKit
import UIKit
import XCTest
@testable import ActionsRunner

/// Dal progetto all'IPA con il compilatore vero, nel processo del test. In CI l'IPA per dispositivo passa poi da
/// `OnDevice/check-ipa.py` e l'app per il simulatore viene installata e avviata.
final class OnDeviceBuildTests: XCTestCase {
    private var work: URL!

    override func setUpWithError() throws {
        work = FileManager.default.temporaryDirectory.appendingPathComponent("build-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: work) }

    private func write(_ path: String, _ text: String) throws { try write(path, Data(text.utf8)) }
    private func write(_ path: String, _ data: Data) throws {
        let url = work.appendingPathComponent("repo/\(path)")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    private func png(_ side: CGFloat, _ color: UIColor) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).pngData { color.setFill(); $0.fill(CGRect(x: 0, y: 0, width: side, height: side)) }
    }

    /// y = 2·x₀ + 3·x₁ + 1 nel formato di Core ML.
    private var regression: Data {
        func field(_ number: Int, _ data: [UInt8]) -> [UInt8] { varint(number << 3 | 2) + varint(data.count) + data }
        func value(_ number: Int, _ value: Int) -> [UInt8] { varint(number << 3) + varint(value) }
        func varint(_ value: Int) -> [UInt8] { value < 128 ? [UInt8(value)] : [UInt8(value & 127) | 128] + varint(value >> 7) }
        func doubles(_ values: [Double]) -> [UInt8] { values.flatMap { value in withUnsafeBytes(of: value.bitPattern.littleEndian) { Array($0) } } }
        let input = field(1, Array("x".utf8)) + field(3, field(5, field(1, varint(2)) + value(2, 65600))), output = field(1, Array("y".utf8)) + field(3, field(2, []))
        return Data(value(1, 1) + field(2, field(1, input) + field(10, output) + field(11, Array("y".utf8))) + field(300, field(1, field(1, doubles([2, 3]))) + field(2, doubles([1]))))
    }

    private func writeDemo() throws {
        try write("project.yml", """
        name: Demo
        options:
          bundleIdPrefix: it.prova
          deploymentTarget:
            iOS: "17.0"
        packages:
          Locale:
            path: Pacchetti/Locale
          Veloce:
            path: Pacchetti/Veloce
          Magie:
            path: Pacchetti/Magie
          Penna:
            path: Pacchetti/Penna
          Algorithms:
            url: https://github.com/apple/swift-algorithms
            from: 1.2.0
        targets:
          Demo:
            type: application
            platform: iOS
            sources:
              - App
              - path: Generati/Versione.swift
                optional: true
              - path: Generati/Python.swift
                optional: true
            preBuildScripts:
              - name: Versione
                script: |
                  set -e
                  mkdir -p Generati
                  echo "enum Versione { nonisolated static let testo = \\"$CONFIGURATION\\" }" > Generati/Versione.swift
                  python3 -m venv .venv
                  .venv/bin/python3 -m pip install -q six==1.16.0
                  .venv/bin/python3 Strumenti/genera.py App/dati.json Generati/Python.swift
            postBuildScripts:
              - name: Numero
                script: |
                  /usr/libexec/PlistBuddy -c "Add :DaScript string $PRODUCT_NAME" "$TARGET_BUILD_DIR/$INFOPLIST_PATH"
            info:
              path: App/Info.plist
              properties:
                UILaunchScreen: {}
            settings:
              PRODUCT_BUNDLE_IDENTIFIER: it.prova.demo
              SWIFT_VERSION: 6.0
              SWIFT_DEFAULT_ACTOR_ISOLATION: MainActor
              OTHER_LDFLAGS: -lc++
              SWIFT_OBJC_BRIDGING_HEADER: App/Nativo/Ponte.h
              CLANG_CXX_LANGUAGE_STANDARD: gnu++20
              GCC_PREPROCESSOR_DEFINITIONS: [$(inherited), 'NOME=@\\"due\\ parole\\"']
              DEAD_CODE_STRIPPING: YES
              ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME: Tinta
              ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES: Retro
              ASSETCATALOG_COMPILER_GENERATE_SWIFT_ASSET_SYMBOL_EXTENSIONS: YES
            dependencies:
              - target: Nucleo
              - target: Widget
              - framework: Motore.xcframework
                embed: false
              - package: Locale
              - package: Veloce
              - package: Magie
              - package: Penna
                product: Libro
              - package: Algorithms
            buildToolPlugins:
              - plugin: PennaPlugin
                package: Penna
          Nucleo:
            type: framework
            platform: iOS
            sources: [Nucleo]
          Widget:
            type: app-extension
            platform: iOS
            sources: [Widget]
            info:
              path: Widget/Info.plist
              properties:
                NSExtension:
                  NSExtensionPointIdentifier: com.apple.widgetkit-extension
            settings:
              PRODUCT_BUNDLE_IDENTIFIER: it.prova.demo.widget
            dependencies:
              - target: Nucleo
        """)
        try write("Widget/Widget.swift", """
        import Nucleo
        import SwiftUI
        import WidgetKit

        struct Voce: TimelineEntry { let date: Date }
        struct Fornitore: TimelineProvider {
            func placeholder(in context: Context) -> Voce { Voce(date: .now) }
            func getSnapshot(in context: Context, completion: @escaping (Voce) -> Void) { completion(Voce(date: .now)) }
            func getTimeline(in context: Context, completion: @escaping (Timeline<Voce>) -> Void) { completion(Timeline(entries: [Voce(date: .now)], policy: .never)) }
        }
        struct Saluto: Widget {
            var body: some WidgetConfiguration {
                StaticConfiguration(kind: "saluto", provider: Fornitore()) { Text(saluto(nome: "\\($0.date)")).containerBackground(.blue, for: .widget) }
            }
        }
        @main struct Gruppo: WidgetBundle { var body: some Widget { Saluto() } }
        """)
        // All'avvio l'app verifica le proprie risorse e scrive l'esito, che la CI legge.
        try write("App/App.swift", """
        import Algorithms
        import CoreData
        import CoreML
        import Libro
        import Locale
        import Magie
        import Metal
        import Motore
        import Nucleo
        import SwiftUI
        import Veloce

        final class DaSwift: NSObject { @objc nonisolated static func nome() -> String { "Swift" } }

        @Observable @MainActor final class Modello { var tocchi = 0 }

        @main struct Demo: App {
            @State private var modello = Modello()
            init() { Controllo.esegui() }
            var body: some Scene {
                WindowGroup {
                    VStack {
                        Image(.cuore)
                        Image("stella")
                        Image("tema")
                        Image(.tema)
                        Color.accentColor
                        Image(.Gruppo.quadro)
                        Text("saluto").foregroundStyle(Color("Sfondo"))
                        Text(saluto(nome: "x")).foregroundStyle(Color(.sfondo)).background(.sfondo)
                        Button("Tocchi: \\(modello.tocchi)") { modello.tocchi += 1 }
                        Schermo()
                    }
                }
            }
        }

        @Nomi struct Scheda { var titolo = ""; var pagine = 0 }

        /// Il colore d'accento c'è solo quando l'app è sullo schermo: iOS lo legge creando `UIApplication`, dopo l'`init` dell'app.
        struct Schermo: View {
            @Environment(\\.self) private var ambiente
            var body: some View {
                Color.clear.frame(width: 1, height: 1).task {
                    try? await Task.sleep(for: .seconds(1))
                    let accento = Color.accentColor.resolve(in: ambiente)
                    let finestra = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.windows.first }.first
                    let tinta = (finestra?.tintColor).map { Color($0).resolve(in: ambiente) }
                    func giusto(_ colore: Color.Resolved?) -> Bool { colore.map { $0.red > 0.95 && $0.green < 0.05 && $0.blue > 0.95 } == true }
                    let esito = giusto(accento) && giusto(tinta) ? "TUTTO OK" : "ERRORI: accento \\(accento), finestra \\(tinta.map { "\\($0)" } ?? "assente")"
                    try? esito.write(to: URL.documentsDirectory.appending(path: "schermo.txt"), atomically: true, encoding: .utf8)
                    Controllo.icona()
                }
            }
        }

        @MainActor enum Controllo {
            /// iOS mostra un avviso, quindi la risposta può arrivare tardi o mai: la CI la riporta soltanto.
            static func icona() {
                func scrivi(_ testo: String) { try? testo.write(to: URL.documentsDirectory.appending(path: "icona.txt"), atomically: true, encoding: .utf8) }
                scrivi("richiesta, consentita: \\(UIApplication.shared.supportsAlternateIcons)")
                UIApplication.shared.setAlternateIconName("Retro") { errore in
                    let testo = errore.map { "\\($0)" } ?? "cambiata"
                    DispatchQueue.main.async { MainActor.assumeIsolated { scrivi("\\(testo), ora: \\(UIApplication.shared.alternateIconName ?? "principale")") } }
                }
            }

            /// Salva e rilegge un oggetto con le classi generate dal modello.
            static func dati() -> String {
                let archivio = NSPersistentContainer(name: "Archivio")
                archivio.persistentStoreDescriptions.first?.url = URL.temporaryDirectory.appending(path: "\\(UUID()).sqlite")
                var problema: String?
                archivio.loadPersistentStores { problema = $1.map { "\\($0)" } }
                if let problema { return problema }
                let contesto = archivio.viewContext, autore = Autore(context: contesto), libro = Romanzo(context: contesto)
                libro.titolo = "Uno"
                autore.addToLibri(libro)
                do {
                    try contesto.save()
                    contesto.reset()
                    let letto = try contesto.fetch(Romanzo.fetchRequest()).first
                    return "\\(letto?.titolo ?? "?") di \\(letto?.autore?.nome ?? "?")"
                } catch { return "\\(error)" }
            }

            static func esegui() {
                var errori: [String] = []
                func verifica(_ ok: Bool, _ nome: String) { if !ok { errori.append(nome) } }
                verifica(motore_somma(20, 22) == 42, "framework binario")
                let registro = Registro()
                registro.aggiungi("beta")
                registro.aggiungi("alfa")
                verifica(registro.riepilogo() == "alfa,beta due parole Swift", "Objective-C++: \\(registro.riepilogo())")
                verifica(registro.eccezione() == "presa", "eccezioni di C++")
                verifica(somma_c(1, 2) == 3 && somma_asm(20, 22) == 42, "C e assembly")
                verifica(raddoppia("ab") == "abab" && Pezzo().saluto() == "Ciao Objective-C", "framework misto")
                verifica(controllo("123456789") == 0xCBF4_3926 && lunghezza("ciao") == 4, "pacchetto in C e C++")
                verifica(UIImage(named: "tema", in: .main, compatibleWith: UITraitCollection(userInterfaceStyle: .dark))?.pngData() != UIImage(named: "tema", in: .main, compatibleWith: UITraitCollection(userInterfaceStyle: .light))?.pngData(), "variante scura")
                verifica(ImageRenderer(content: Image("stella")).uiImage?.size.width == 20 && ImageRenderer(content: Image("tema")).uiImage.map { $0.size.width > 1 } == true, "immagini di SwiftUI")
                verifica(Bundle.main.object(forInfoDictionaryKey: "CFBundleIcons").map { "\\($0)" }?.contains("Retro") == true, "icona alternativa")
                verifica(UIImage(named: "stella")?.size.width == 20, "stella")
                verifica(UIImage(resource: .cuore).size.width == 10, "cuore")
                verifica(UIImage(named: "Gruppo/quadro") != nil, "quadro")
                verifica(UIColor(named: "Sfondo") != nil && UIColor(named: "Niente") == nil, "colori")
                verifica(UIColor(resource: .sfondo).resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark)) != UIColor.sfondo.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light)), "colore scuro")
                verifica(String(localized: "saluto") != "saluto", "testi")
                verifica(testoRisorsa() == "dentro il pacchetto", "risorsa del pacchetto")
                verifica(immagineDelPacchetto() == 15, "immagine del pacchetto: \\(immagineDelPacchetto() ?? -1)")
                verifica(coloreDelPacchetto(), "colore del pacchetto")
                verifica(altreRisorse() == "[1, 2, 255] true da Objective-C", "altre risorse: \\(altreRisorse())")
                let previsione = try? Somma(configuration: MLModelConfiguration()).prediction(x: MLMultiArray([1, 1])).y
                verifica(previsione == 6, "Core ML: \\(previsione ?? -1)")
                verifica(Versione.testo == "Debug" || Versione.testo == "Release", "sorgente creato da uno script")
                verifica(DaPython.valori == [2, 4, 6] && DaPython.righe == "2", "sorgente creato da Python: \\(DaPython.valori) \\(DaPython.righe)")
                let scheda = UINib(nibName: "Scheda", bundle: nil).instantiate(withOwner: nil).first as? UIView
                verifica((scheda?.viewWithTag(7) as? UILabel)?.text == "Dalla scheda" && scheda?.backgroundColor == .systemRed, "interfaccia .xib")
                verifica(Bundle.main.object(forInfoDictionaryKey: "DaScript") as? String == "Demo", "Info.plist cambiato da uno script")
                verifica(Bundle.main.url(forResource: "extract", withExtension: "actionsdata", subdirectory: "Metadata.appintents") != nil, "azioni per Comandi Rapidi")
                verifica(dati() == "Uno di Anonimo", "Core Data: \\(dati())")
                if Bundle.main.url(forResource: "default", withExtension: "metallib") != nil {
                    let libreria = MTLCreateSystemDefaultDevice()?.makeDefaultLibrary()
                    verifica(libreria.map { Set($0.functionNames) } == ["raddoppia_gpu", "somma_gpu"], "Metal: \\(libreria?.functionNames ?? [])")
                }
                verifica(#raddoppia(21) == 42 && Scheda.nomi == ["titolo", "pagine"] && quattro == 4, "macro di un pacchetto")
                verifica(Libro.capitoli == ["uno", "due"] && Libro.stampa == "DUE" && Libro.titolo() == "scritto dal plugin", "plugin di un pacchetto")
                verifica(Appunti.note == ["blu"], "plugin del progetto")
                verifica(Array([1, 2, 3].adjacentPairs()).count == 2, "algorithms")
                verifica(Bundle.main.url(forResource: "dati", withExtension: "json") != nil, "dati")
                let widget = Bundle.main.builtInPlugInsURL.flatMap { Bundle(url: $0.appending(path: "Widget.appex")) }
                verifica(widget?.bundleIdentifier == "it.prova.demo.widget" && widget?.executableURL != nil, "widget")
                let esito = errori.isEmpty ? "TUTTO OK" : "ERRORI: " + errori.joined(separator: ", ")
                try? esito.write(to: URL.documentsDirectory.appending(path: "esito.txt"), atomically: true, encoding: .utf8)
            }
        }

        // I sostituti generati si usano anche fuori dal MainActor.
        nonisolated func sfondo(_ nome: String) -> Color { Color(nome) }

        #Preview { Text("ciao") }
        """)
        try write("App/dati.json", "{}")
        try write("Pacchetti/Magie/Package.swift", """
        // swift-tools-version: 5.9
        import CompilerPluginSupport
        import PackageDescription
        let package = Package(name: "Magie", platforms: [.iOS(.v17), .macOS(.v14)], products: [.library(name: "Magie", targets: ["Magie"])],
            dependencies: [.package(url: "https://github.com/swiftlang/swift-syntax", "509.0.0"..<"604.0.0")],
            targets: [
                .macro(name: "MagieMacro", dependencies: ["Regole", .product(name: "SwiftSyntaxMacros", package: "swift-syntax"), .product(name: "SwiftCompilerPlugin", package: "swift-syntax")]),
                .target(name: "Regole"),
                .target(name: "Magie", dependencies: ["MagieMacro"]),
            ])
        """)
        try write("Pacchetti/Magie/Sources/Regole/Regole.swift", "public func testo(_ valore: String) -> String { \"((\\(valore)) * 2)\" }\n")
        try write("Pacchetti/Magie/Sources/Magie/Magie.swift", """
        @freestanding(expression) public macro raddoppia(_ valore: Int) -> Int = #externalMacro(module: "MagieMacro", type: "Raddoppia")
        @attached(member, names: named(nomi)) public macro Nomi() = #externalMacro(module: "MagieMacro", type: "Nomi")
        public let quattro = #raddoppia(2)
        """)
        try write("Pacchetti/Magie/Sources/MagieMacro/MagieMacro.swift", """
        import Foundation
        import Regole
        import SwiftCompilerPlugin
        import SwiftSyntax
        import SwiftSyntaxBuilder
        import SwiftSyntaxMacros

        struct Raddoppia: ExpressionMacro {
            static func expansion(of node: some FreestandingMacroExpansionSyntax, in context: some MacroExpansionContext) throws -> ExprSyntax {
                guard let valore = node.arguments.first?.expression else { throw CocoaError(.formatting) }
                return "\\(raw: testo(valore.trimmedDescription))"
            }
        }
        struct Nomi: MemberMacro {
            static func expansion(of node: AttributeSyntax, providingMembersOf declaration: some DeclGroupSyntax, in context: some MacroExpansionContext) throws -> [DeclSyntax] {
                let nomi = declaration.memberBlock.members.compactMap { $0.decl.as(VariableDeclSyntax.self)?.bindings.first?.pattern.trimmedDescription }
                return ["static var nomi: [String] { \\(literal: nomi) }"]
            }
        }
        @main struct Plugin: CompilerPlugin { let providingMacros: [Macro.Type] = [Raddoppia.self, Nomi.self] }
        """)
        // Un plugin compilato ed eseguito qui, con uno strumento in Swift e uno in C.
        try write("App/Appunti.penna", "note: blu\n")
        try write("Pacchetti/Penna/Package.swift", """
        // swift-tools-version: 5.9
        import PackageDescription
        let package = Package(name: "Penna", products: [.library(name: "Libro", targets: ["Libro"]), .plugin(name: "PennaPlugin", targets: ["PennaPlugin"])], targets: [
            .target(name: "Libro", plugins: ["PennaPlugin"]),
            .plugin(name: "PennaPlugin", capability: .buildTool(), dependencies: ["penna", "maiuscolo"]),
            .executableTarget(name: "penna", dependencies: ["Regole"]), .target(name: "Regole"), .executableTarget(name: "maiuscolo"),
        ])
        """)
        try write("Pacchetti/Penna/Sources/Libro/Libro.swift", """
        import Foundation
        public extension Libro { static func titolo() -> String { Bundle.module.url(forResource: "Libro", withExtension: "txt").flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "manca" } }
        """)
        try write("Pacchetti/Penna/Sources/Libro/Libro.penna", "capitoli: uno due\n")
        try write("Pacchetti/Penna/Sources/Regole/Regole.swift", """
        import Foundation
        public struct Riga: Codable { public let nome: String; public let valori: [String] }
        public func leggi(_ testo: String) throws -> [Riga] {
            try testo.split(separator: "\\n").map { riga in
                let parti = riga.split(separator: ":")
                guard parti.count == 2 else { throw CocoaError(.formatting) }
                return Riga(nome: String(parti[0]), valori: parti[1].split(separator: " ").map(String.init))
            }
        }
        """)
        try write("Pacchetti/Penna/Sources/penna/Penna.swift", """
        import Foundation
        import Regole
        @main struct Penna {
            static func main() async throws {
                let parole = CommandLine.arguments, righe = try leggi(String(contentsOfFile: parole[1], encoding: .utf8)), nome = URL(fileURLWithPath: parole[1]).deletingPathExtension().lastPathComponent
                try await Task.sleep(for: .milliseconds(5))
                let copia = try JSONDecoder().decode([Riga].self, from: JSONEncoder().encode(righe))
                let testo = "public enum \\(nome) {\\n" + copia.map { "    public static let \\($0.nome) = \\($0.valori)\\n" }.joined() + "}\\n"
                try testo.write(toFile: parole[2], atomically: true, encoding: .utf8)
                if parole.count > 3 { try "scritto dal plugin".write(toFile: parole[3], atomically: true, encoding: .utf8) }
            }
        }
        """)
        try write("Pacchetti/Penna/Sources/maiuscolo/main.c", """
        #include <ctype.h>
        #include <stdio.h>
        int main(int n, char **parole) {
            FILE *uscita = fopen(parole[1], "w");
            if (!uscita) return 1;
            fprintf(uscita, "extension %s { public static let stampa = \\"", parole[2]);
            for (char *c = parole[3]; *c; c++) fputc(toupper(*c), uscita);
            fputs("\\" }\\n", uscita);
            return fclose(uscita);
        }
        """)
        try write("Pacchetti/Penna/Plugins/PennaPlugin/Plugin.swift", """
        import Foundation
        import PackagePlugin
        @main struct PennaPlugin: BuildToolPlugin {
            func createBuildCommands(context: PluginContext, target: any Target) async throws -> [Command] {
                guard let target = target as? SourceModuleTarget else { return [] }
                let prefisso = context.pluginWorkDirectory.appending("Prefisso")
                return try comandi(target.sourceFiles(withSuffix: ".penna"), cartella: context.pluginWorkDirectory, penna: context.tool(named: "penna").path, risorsa: true) + [
                    .prebuildCommand(displayName: "Maiuscole", executable: try context.tool(named: "maiuscolo").path, arguments: [prefisso.appending("Stampa.swift"), target.name, "due"], outputFilesDirectory: prefisso),
                ]
            }
            func comandi(_ file: FileList, cartella: Path, penna: Path, risorsa: Bool) -> [Command] {
                file.filter { $0.path.extension == "penna" }.map { file in
                    let uscite = [cartella.appending("\\(file.path.stem).generato.swift")] + (risorsa ? [cartella.appending("\\(file.path.stem).txt")] : [])
                    return .buildCommand(displayName: "Scrivo \\(file.path.stem)", executable: penna, arguments: [file.path] + uscite, inputFiles: [file.path], outputFiles: uscite)
                }
            }
        }
        #if canImport(XcodeProjectPlugin)
        import XcodeProjectPlugin
        extension PennaPlugin: XcodeBuildToolPlugin {
            func createBuildCommands(context: XcodePluginContext, target: XcodeTarget) throws -> [Command] {
                try comandi(target.inputFiles, cartella: context.pluginWorkDirectory, penna: context.tool(named: "penna").path, risorsa: false)
            }
        }
        #endif
        """)
        try write("Strumenti/raddoppia.py", "def doppio(x): return x * 2\n")
        try write("Strumenti/genera.py", """
        import json, multiprocessing, six, subprocess, sys, urllib.request
        from raddoppia import doppio
        if __name__ == "__main__":
            assert json.load(open(sys.argv[1])) == {} and six.PY3
            assert urllib.request.urlopen("https://pypi.org/simple/six/", timeout=60).status == 200
            with multiprocessing.Pool(2) as processi:
                valori = processi.map(doppio, (1, 2, 3))
            righe = subprocess.run("printf 'a\\\\nb\\\\n' | grep -c .", shell=True, capture_output=True, text=True, check=True).stdout.strip()
            with open(sys.argv[2], "w") as file:
                file.write(f'enum DaPython {{ nonisolated static let valori = {valori}, righe = "{righe}" }}\\n')
            print("creato", sys.argv[2])
        """)
        try write("App/Scheda.xib", """
        <?xml version="1.0" encoding="UTF-8"?>
        <document type="com.apple.InterfaceBuilder3.CocoaTouch.XIB" version="3.0" toolsVersion="22505" targetRuntime="iOS.CocoaTouch" propertyAccessControl="none" useAutolayout="YES" useTraitCollections="YES" useSafeAreas="YES" colorMatched="YES">
        <device id="retina6_12" orientation="portrait" appearance="light"/>
        <dependencies><plugIn identifier="com.apple.InterfaceBuilder.IBCocoaTouchPlugin" version="22504"/></dependencies>
        <objects><placeholder placeholderIdentifier="IBFilesOwner" id="-1" userLabel="File's Owner"/><placeholder placeholderIdentifier="IBFirstResponder" id="-2" customClass="UIResponder"/>
        <view contentMode="scaleToFill" id="iN0-l3-epB"><rect key="frame" x="0.0" y="0.0" width="393.0" height="852.0"/><autoresizingMask key="autoresizingMask" widthSizable="YES" heightSizable="YES"/>
        <subviews><label opaque="NO" tag="7" contentMode="left" text="Dalla scheda" lineBreakMode="tailTruncation" baselineAdjustment="alignBaselines" adjustsFontSizeToFit="NO" translatesAutoresizingMaskIntoConstraints="NO" id="lab-aa-aaa"><rect key="frame" x="20" y="60" width="200" height="21"/><fontDescription key="fontDescription" type="system" pointSize="17"/><nil key="textColor"/><nil key="highlightedColor"/></label></subviews>
        <color key="backgroundColor" systemColor="systemRedColor"/>
        <constraints><constraint firstItem="lab-aa-aaa" firstAttribute="centerX" secondItem="iN0-l3-epB" secondAttribute="centerX" id="k01-aa-aaa"/><constraint firstItem="lab-aa-aaa" firstAttribute="top" secondItem="iN0-l3-epB" secondAttribute="top" constant="60" id="k02-aa-aaa"/></constraints></view></objects>
        <resources><systemColor name="systemRedColor"><color red="1" green="0.23" blue="0.19" alpha="1" colorSpace="custom" customColorSpace="sRGB"/></systemColor></resources></document>
        """)
        try write("App/Somma.mlmodel", regression)
        try write("App/Azioni.swift", """
        import AppIntents
        enum Tono: String, AppEnum {
            case calmo, allegro
            static let typeDisplayRepresentation: TypeDisplayRepresentation = "Tono"
            static let caseDisplayRepresentations: [Tono: DisplayRepresentation] = [.calmo: "Calmo", .allegro: "Allegro"]
        }
        struct Saluta: AppIntent {
            static let title: LocalizedStringResource = "Saluta"
            @Parameter(title: "Nome") var nome: String
            @Parameter(title: "Tono", default: .calmo) var tono: Tono
            static var parameterSummary: some ParameterSummary { Summary("Saluta \\(\\.$nome)") { \\.$tono } }
            func perform() async throws -> some IntentResult & ReturnsValue<String> { .result(value: "Ciao \\(nome)") }
        }
        struct Scorciatoie: AppShortcutsProvider {
            static var appShortcuts: [AppShortcut] { AppShortcut(intent: Saluta(), phrases: ["Saluta con \\(.applicationName)"], shortTitle: "Saluta", systemImageName: "hand.wave") }
        }
        """)
        try write("App/Archivio.xcdatamodeld/Archivio.xcdatamodel/contents", """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <model type="com.apple.IDECoreDataModeler.DataModel" documentVersion="1.0" sourceLanguage="Swift" userDefinedModelVersionIdentifier="">
            <entity name="Autore" representedClassName="Autore" syncable="YES" codeGenerationType="class">
                <attribute name="nome" attributeType="String" defaultValueString="Anonimo"/>
                <relationship name="libri" optional="YES" toMany="YES" deletionRule="Cascade" destinationEntity="Romanzo" inverseName="autore" inverseEntity="Romanzo"/>
            </entity>
            <entity name="Romanzo" representedClassName="Romanzo" syncable="YES" codeGenerationType="class">
                <attribute name="titolo" optional="YES" attributeType="String"/>
                <relationship name="autore" optional="YES" maxCount="1" deletionRule="Nullify" destinationEntity="Autore" inverseName="libri" inverseEntity="Autore"/>
            </entity>
        </model>
        """)
        try write("App/Shader/Comune.h", "#pragma once\n#include <metal_stdlib>\nusing namespace metal;\ninline float doppio(float x) { return x * 2; }\n")
        try write("App/Shader/Uno.metal", "#include \"Comune.h\"\nkernel void raddoppia_gpu(device float *v [[buffer(0)]], uint i [[thread_position_in_grid]]) { v[i] = doppio(v[i]); }\n")
        try write("App/Shader/Due.metal", "#include \"Comune.h\"\nkernel void somma_gpu(device float *v [[buffer(0)]], uint i [[thread_position_in_grid]]) { v[i] += doppio(1); }\n")
        try write("App/Localizable.xcstrings", """
        {"sourceLanguage": "it", "version": "1.0", "strings": {"saluto": {"localizations": {
          "it": {"stringUnit": {"state": "translated", "value": "Ciao"}}, "en": {"stringUnit": {"state": "translated", "value": "Hello"}}}}}}
        """)
        try write("Nucleo/Nucleo.swift", """
        import Foundation
        public func saluto(nome: String) -> String { "Ciao \\(nome)" }
        public func raddoppia(_ testo: String) -> String { Pezzo().doppio(testo) }
        @objc public final class Voce: NSObject { @objc public static func saluta(_ nome: String) -> String { saluto(nome: nome) } }
        """)
        try write("Nucleo/Nucleo.h", "#import <Foundation/Foundation.h>\n#import <Nucleo/Pezzo.h>\n")
        try write("Nucleo/Pezzo.h", """
        #import <Foundation/Foundation.h>
        NS_ASSUME_NONNULL_BEGIN
        @interface Pezzo : NSObject
        - (NSString *)doppio:(NSString *)testo;
        - (NSString *)saluto;
        @end
        NS_ASSUME_NONNULL_END
        """)
        try write("Nucleo/Pezzo.m", """
        #import "Pezzo.h"
        #import <Nucleo/Nucleo-Swift.h>
        @implementation Pezzo
        - (NSString *)doppio:(NSString *)testo { return [testo stringByAppendingString:testo]; }
        - (NSString *)saluto { return [Voce saluta:@"Objective-C"]; }
        @end
        """)

        // Codice nativo dentro all'app: C, Objective-C++ che usa Swift, assembly con il preprocessore.
        try write("App/Nativo/Ponte.h", "#import \"Registro.h\"\n#include \"somma.h\"\n")
        try write("App/Nativo/somma.h", """
        #pragma once
        #ifdef __cplusplus
        extern "C" {
        #endif
        int somma_c(int a, int b);
        int somma_asm(int a, int b);
        #ifdef __cplusplus
        }
        #endif
        """)
        try write("App/Nativo/somma.c", "#include \"somma.h\"\n#include <stdint.h>\nint somma_c(int a, int b) { return (int)((int64_t)a + b); }\n")
        try write("App/Nativo/somma.S", """
        #include <TargetConditionals.h>
        #define SIMBOLO(x) _##x
        #if TARGET_OS_IPHONE
            .text
            .globl SIMBOLO(somma_asm)
            .p2align 2
        SIMBOLO(somma_asm): // commento con "virgolette"
            add w0, w0, w1
            ret
        #endif
        """)
        try write("App/Nativo/Registro.h", """
        #import <Foundation/Foundation.h>
        NS_ASSUME_NONNULL_BEGIN
        @interface Registro : NSObject
        - (void)aggiungi:(NSString *)voce;
        - (NSString *)riepilogo;
        - (NSString *)eccezione;
        @end
        NS_ASSUME_NONNULL_END
        """)
        try write("App/Nativo/Registro.mm", """
        #import "Registro.h"
        #import "Demo-Swift.h"
        #import <UIKit/UIKit.h>
        #include <algorithm>
        #include <map>
        #include <span>
        #include <sstream>
        #include <stdexcept>
        #include <string>
        #include <vector>
        #include "somma.h"

        @implementation Registro { std::vector<std::string> _voci; }
        - (void)aggiungi:(NSString *)voce { _voci.emplace_back(voce.UTF8String); }
        - (NSString *)riepilogo {
            std::sort(_voci.begin(), _voci.end());
            std::ostringstream testo;
            for (size_t i = 0; auto &voce : std::span(_voci)) testo << (i++ ? "," : "") << voce;
            return [NSString stringWithFormat:@"%s %@ %@", testo.str().c_str(), NOME, [DaSwift nome]];
        }
        - (NSString *)eccezione {
            if (@available(iOS 18.0, *)) { (void)UIColor.redColor; }
            try { throw std::runtime_error("presa"); } catch (const std::exception &errore) { return @(errore.what()); }
        }
        @end
        """)
        try write("Pacchetti/Veloce/Package.swift", """
        // swift-tools-version: 5.9
        import PackageDescription
        let package = Package(name: "Veloce", platforms: [.iOS(.v17)], products: [.library(name: "Veloce", targets: ["Veloce"])], targets: [
            .target(name: "Veloce", dependencies: ["CVeloce"]),
            .target(name: "CVeloce", cSettings: [.define("BASE", to: "0"), .headerSearchPath("interno")], linkerSettings: [.linkedLibrary("z")]),
        ], cLanguageStandard: .gnu11, cxxLanguageStandard: .cxx17)
        """)
        try write("Pacchetti/Veloce/Sources/Veloce/V.swift", """
        import CVeloce
        public func controllo(_ testo: String) -> UInt32 { veloce_crc(testo, UInt32(testo.utf8.count)) }
        public func lunghezza(_ testo: String) -> Int { Int(veloce_lunghezza(testo)) }
        """)
        try write("Pacchetti/Veloce/Sources/CVeloce/include/CVeloce.h", """
        #ifndef CVELOCE_H
        #define CVELOCE_H
        #include <stdint.h>
        #ifdef __cplusplus
        extern "C" {
        #endif
        uint32_t veloce_crc(const char *testo, uint32_t quanti);
        uint32_t veloce_lunghezza(const char *testo);
        #ifdef __cplusplus
        }
        #endif
        #endif
        """)
        try write("Pacchetti/Veloce/Sources/CVeloce/interno/tipi.h", "typedef unsigned int conto;\n")
        try write("Pacchetti/Veloce/Sources/CVeloce/crc.c", """
        #include "CVeloce.h"
        #include "tipi.h"
        #include <iconv.h>
        #include <pthread.h>
        #include <resolv.h>
        #include <sched.h>
        #include <zlib.h>
        uint32_t veloce_crc(const char *testo, uint32_t quanti) { conto n = quanti; return (uint32_t)crc32(BASE, (const Bytef *)testo, n); }
        """)
        try write("Pacchetti/Veloce/Sources/CVeloce/lunghezza.cpp", """
        #include "CVeloce.h"
        #include <string_view>
        uint32_t veloce_lunghezza(const char *testo) { return static_cast<uint32_t>(std::string_view(testo).size()); }
        """)
        try write("Pacchetti/Locale/Package.swift", """
        // swift-tools-version: 5.9
        import PackageDescription
        let package = Package(name: "Locale", defaultLocalization: "it", platforms: [.iOS(.v17)], products: [.library(name: "Locale", targets: ["Locale"])], targets: [
            .target(name: "Locale", dependencies: ["Vecchio"], resources: [.process("testo.txt"), .embedInCode("sigla.bin"), .process("guida.txt", localization: .default)]),
            .target(name: "Vecchio", resources: [.copy("dati")]),
        ])
        """)
        try write("Pacchetti/Locale/Sources/Locale/L.swift", """
        import Foundation
        import UIKit
        import Vecchio
        public func altreRisorse() -> String {
            "\\(PackageResources.sigla_bin) \\(Bundle.module.path(forResource: "guida", ofType: "txt", inDirectory: nil, forLocalization: "it") != nil) \\(Vecchio.testo() ?? "?")"
        }
        public func immagineDelPacchetto() -> CGFloat? { UIImage(named: "bollo", in: .module, with: nil)?.size.width }
        public func coloreDelPacchetto() -> Bool { UIColor(resource: .tono).cgColor.components?.first == 1 }
        public func testoRisorsa() -> String? { Bundle.module.url(forResource: "testo", withExtension: "txt").flatMap { try? String(contentsOf: $0, encoding: .utf8) } }
        """)
        try write("Pacchetti/Locale/Sources/Locale/testo.txt", "dentro il pacchetto")
        try write("Pacchetti/Locale/Sources/Locale/sigla.bin", Data([1, 2, 255]))
        try write("Pacchetti/Locale/Sources/Locale/guida.txt", "guida")
        try write("Pacchetti/Locale/Sources/Vecchio/include/Vecchio.h", "#import <Foundation/Foundation.h>\n@interface Vecchio : NSObject\n+ (nullable NSString *)testo;\n@end\n")
        try write("Pacchetti/Locale/Sources/Vecchio/Vecchio.m", """
        #import "Vecchio.h"
        @implementation Vecchio
        + (NSString *)testo { return [NSString stringWithContentsOfURL:[SWIFTPM_MODULE_BUNDLE URLForResource:@"dati/nota" withExtension:@"txt"] encoding:NSUTF8StringEncoding error:nil]; }
        @end
        """)
        try write("Pacchetti/Locale/Sources/Vecchio/dati/nota.txt", "da Objective-C")
        try write("Pacchetti/Locale/Sources/Locale/M.xcassets/bollo.imageset/Contents.json", #"{"images": [{"idiom": "universal", "scale": "2x", "filename": "b.png"}]}"#)
        try write("Pacchetti/Locale/Sources/Locale/M.xcassets/bollo.imageset/b.png", png(30, .red))
        try write("Pacchetti/Locale/Sources/Locale/M.xcassets/Tono.colorset/Contents.json", #"{"colors": [{"idiom": "universal", "color": {"color-space": "srgb", "components": {"red": "1.000", "green": "0", "blue": "0", "alpha": "1.000"}}}]}"#)

        // Preparato dalla CI: un framework statico in C++, come quelli prodotti da Rust.
        let framework = try XCTUnwrap(ProcessInfo.processInfo.environment["ONDEVICE_FRAMEWORK"])
        try FileManager.default.copyItem(at: URL(fileURLWithPath: framework), to: work.appendingPathComponent("repo/Motore.xcframework"))

        let catalog = "App/Assets.xcassets"
        try write("\(catalog)/Retro.appiconset/Contents.json", #"{"images": [{"idiom": "universal", "platform": "ios", "size": "1024x1024", "filename": "icona.png"}]}"#)
        try write("\(catalog)/Retro.appiconset/icona.png", png(1024, .systemGreen))
        try write("\(catalog)/Tinta.colorset/Contents.json", #"{"colors": [{"idiom": "universal", "color": {"color-space": "srgb", "components": {"red": "255", "green": "0", "blue": "255", "alpha": "255"}}}]}"#)
        try write("\(catalog)/tema.imageset/Contents.json", #"""
        {"images": [{"idiom": "universal", "scale": "2x", "filename": "l.png"},
         {"idiom": "universal", "scale": "2x", "appearances": [{"appearance": "luminosity", "value": "dark"}], "filename": "d.png"}]}
        """#)
        try write("\(catalog)/tema.imageset/l.png", png(20, .red))
        try write("\(catalog)/tema.imageset/d.png", png(20, .blue))
        try write("\(catalog)/AppIcon.appiconset/Contents.json", #"{"images": [{"idiom": "universal", "platform": "ios", "size": "1024x1024", "filename": "icona.png"}]}"#)
        try write("\(catalog)/AppIcon.appiconset/icona.png", png(1024, .systemRed))
        try write("\(catalog)/cuore.imageset/Contents.json", #"{"images": [{"idiom": "universal", "scale": "2x", "filename": "c.png"}], "properties": {"template-rendering-intent": "template"}}"#)
        try write("\(catalog)/cuore.imageset/c.png", png(20, .black))
        try write("\(catalog)/stella.imageset/Contents.json", #"{"images": [{"idiom": "universal", "filename": "s.svg"}]}"#)
        try write("\(catalog)/stella.imageset/s.svg", ##"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20"><rect width="20" height="20" fill="#f00"/></svg>"##)
        try write("\(catalog)/Gruppo/Contents.json", #"{"properties": {"provides-namespace": true}}"#)
        try write("\(catalog)/Gruppo/quadro.imageset/Contents.json", #"{"images": [{"idiom": "universal", "scale": "2x", "filename": "q.jpg"}]}"#)
        try write("\(catalog)/Gruppo/quadro.imageset/q.jpg", try XCTUnwrap(UIImage(data: png(30, .blue))?.jpegData(compressionQuality: 0.8)))
        try write("\(catalog)/Sfondo.colorset/Contents.json", #"""
        {"colors": [{"idiom": "universal", "color": {"color-space": "srgb", "components": {"red": "1", "green": "0.5", "blue": "0x20", "alpha": "1.000"}}},
         {"idiom": "universal", "appearances": [{"appearance": "luminosity", "value": "dark"}], "color": {"platform": "ios", "reference": "systemBlueColor"}}]}
        """#)
    }

    private func build(_ platform: BuildPlatform, _ configuration: String, project: URL? = nil, target: String = "Demo", prepared: PreparedStore? = nil, binaries: BinaryStore? = nil) async throws -> BuildOutput {
        let toolchain = try XCTUnwrap(ToolchainBridge.toolchain)
        let layout = try OnDeviceTestSupport.layout()
        let loader = ProjectLoader(root: project ?? work.appendingPathComponent("repo"), prepared: prepared) { OnDeviceKit.Node(try YAMLLoader.load($0)) }
        let started = Date()
        let builder = ProjectBuilder(toolchain: toolchain, layout: layout, folders: BuildFolders(root: work.appendingPathComponent("cache")),
                                     source: GitHubPackageSource(token: nil), compilerID: "test") { event in
            switch event {
            case .stage(let stage): print("ONDEVICE \(platform) \(stage) +\(Int(Date().timeIntervalSince(started)))s")
            case .log(let text): print("ONDEVICE   \(text)")
            case .warning(let text): print("ONDEVICE   avviso: \(text)")
            case .diagnostics(let list): list.forEach { print("ONDEVICE   \($0.severity) \($0.file ?? "?"):\($0.line) \($0.message)") }
            case .leftovers(let list): list.forEach { print("ONDEVICE   da rimuovere: \($0.title), \($0.bytes) byte") }
            case .detail: break
            }
        }
        let output = try await builder.build(BuildRequest(project: try loader.load(configuration: configuration), target: target, configuration: configuration,
                                                          platform: platform, workID: "\(platform)", output: work.appendingPathComponent("out-\(platform)"), binaries: binaries, prepared: prepared))
        print("ONDEVICE \(platform) finito in \(Date().timeIntervalSince(started))s")
        if project != nil || ["it.prova.demo", "it.prova.ponte"].contains(output.bundleIdentifier), let folder = ProcessInfo.processInfo.environment["ONDEVICE_OUTPUT"] {
            let target = URL(fileURLWithPath: folder).appendingPathComponent(output.bundleIdentifier == "it.prova.ponte" ? "ponte.ipa" : "\(platform).ipa")
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.copyItem(at: output.ipa, to: target)
        }
        return output
    }

    func testBuildsACompleteAppForTheSimulator() async throws {
        _ = try OnDeviceTestSupport.layout()
        try writeDemo()
        let output = try await build(.simulator, "Debug")
        XCTAssertEqual(output.bundleIdentifier, "it.prova.demo")
        for name in ["AppIcon60x60@2x.png", "Assets.car", "it.lproj/Localizable.strings", "Locale_Locale.bundle/testo.txt", "Locale_Locale.bundle/Assets.car", "Archivio.momd/VersionInfo.plist", "Metadata.appintents/extract.actionsdata"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: output.app.appendingPathComponent(name).path), "manca \(name)")
        }
        XCTAssertEqual(NSDictionary(contentsOf: output.app.appendingPathComponent("Info.plist"))?["DaScript"] as? String, "Demo")
        print("ONDEVICE shader inclusi: \(FileManager.default.fileExists(atPath: output.app.appendingPathComponent("default.metallib").path))")
        // Una seconda build con un solo file C cambiato non deve ritradurre nient'altro.
        try write("App/Nativo/somma.c", "#include \"somma.h\"\nint somma_c(int a, int b) { return a + b; }\n")
        let started = Date()
        _ = try await build(.simulator, "Debug")
        XCTAssertLessThan(Date().timeIntervalSince(started), 60)
    }

    func testBuildsAnIPAForTheDevice() async throws {
        _ = try OnDeviceTestSupport.layout()
        try writeDemo()
        _ = try await build(.device, "Release")
    }

    /// Un'app e un pacchetto in Swift che usano direttamente classi e contenitori di C++.
    func testUsesCxxFromSwift() async throws {
        _ = try OnDeviceTestSupport.layout()
        try write("project.yml", """
        name: Ponte
        packages:
          Motori: {path: Motori}
        targets:
          Demo:
            type: application
            platform: iOS
            sources: [App]
            dependencies: [{package: Motori}]
            settings: {PRODUCT_BUNDLE_IDENTIFIER: it.prova.ponte, SWIFT_OBJC_INTEROP_MODE: objcxx, CLANG_CXX_LANGUAGE_STANDARD: c++20}
        """)
        try write("App/Main.swift", """
        import CxxStdlib
        import Motori
        import MotoreCxx
        import SwiftUI
        @main struct A: App {
            init() {
                var motore = Motore(3)
                motore.aggiungi(4)
                let esito = "\\(String(motore.nome())) \\(motore.numeri.map(Int.init)) \\(somma())"
                try? (esito == "motore [3, 4] 10" ? "TUTTO OK" : "ERRORI: \\(esito)").write(to: URL.documentsDirectory.appending(path: "esito.txt"), atomically: true, encoding: .utf8)
            }
            var body: some Scene { WindowGroup { Text("ponte") } }
        }
        """)
        try write("Motori/Package.swift", """
        // swift-tools-version: 5.9
        import PackageDescription
        let package = Package(name: "Motori", platforms: [.iOS(.v17)], products: [.library(name: "Motori", targets: ["Motori", "MotoreCxx"])], targets: [
            .target(name: "Motori", dependencies: ["MotoreCxx"], swiftSettings: [.interoperabilityMode(.Cxx)]),
            .target(name: "MotoreCxx"),
        ], cxxLanguageStandard: .cxx20)
        """)
        try write("Motori/Sources/Motori/M.swift", """
        import CxxStdlib
        import MotoreCxx
        public func somma() -> Int {
            var motore = Motore(1)
            for numero in 2...4 { motore.aggiungi(CInt(numero)) }
            return motore.numeri.reduce(0) { $0 + Int($1) }
        }
        """)
        try write("Motori/Sources/MotoreCxx/include/module.modulemap", "module MotoreCxx { header \"motore.hpp\" requires cplusplus export * }\n")
        try write("Motori/Sources/MotoreCxx/include/motore.hpp", """
        #pragma once
        #include <string>
        #include <vector>
        class Motore {
        public:
            explicit Motore(int primo);
            void aggiungi(int numero);
            std::string nome() const;
            std::vector<int> numeri;
        };
        """)
        try write("Motori/Sources/MotoreCxx/motore.cpp", """
        #include "motore.hpp"
        Motore::Motore(int primo) : numeri{primo} {}
        void Motore::aggiungi(int numero) { numeri.push_back(numero); }
        std::string Motore::nome() const { return "motore"; }
        """)
        _ = try await build(.device, "Release")
        _ = try await build(.simulator, "Debug")
    }

    /// Un framework che il progetto ricava da Rust con il suo script: cargo, rustc, il compilatore C e il linker lavorano tutti dentro all'app.
    func testBuildsARustFramework() async throws {
        _ = try OnDeviceTestSupport.layout()
        guard Bundle.main.url(forResource: "rust.tar", withExtension: "gz") != nil else { throw XCTSkip("il compilatore di Rust non è in questa app") }
        _ = await OnDeviceEngine.shared
        XCTAssertTrue(RustRuntime.isAvailable)
        try write("project.yml", """
        name: Ruggine
        targets:
          Demo:
            type: application
            platform: iOS
            sources: [App]
            dependencies: [{framework: Nucleo.xcframework, embed: false}]
            settings: {PRODUCT_BUNDLE_IDENTIFIER: it.prova.ruggine}
        """)
        try write("App/Main.swift", """
        import Nucleo
        import SwiftUI
        @main struct A: App { var body: some Scene { WindowGroup { Text("\\(risposta(1)) \\(String(cString: nome()))") } } }
        """)
        try write("crea.sh", """
        #!/bin/bash
        set -euo pipefail
        cd "$(dirname "$0")/core"
        for target in aarch64-apple-ios aarch64-apple-ios-sim; do rustup target add "$target"; cargo build --release --target "$target"; done
        xcodebuild -create-xcframework -library target/aarch64-apple-ios/release/libnucleo.a -headers include -library target/aarch64-apple-ios-sim/release/libnucleo.a -headers include -output ../Nucleo.xcframework
        """)
        try write("core/Cargo.toml", """
        [package]
        name = "nucleo"
        version = "0.1.0"
        edition = "2021"
        [lib]
        crate-type = ["staticlib"]
        [dependencies]
        serde = { version = "1", features = ["derive"] }
        serde_json = "1"
        [build-dependencies]
        cc = "1"
        """)
        try write("core/build.rs", "fn main() { assert!(std::panic::catch_unwind(|| if std::env::args().count() < 9 { panic!(\"apposta\") }).is_err()); cc::Build::new().file(\"src/due.c\").file(\"src/uno.S\").compile(\"due\"); println!(\"cargo:rustc-env=NOME=da {}\", std::env::var(\"TARGET\").unwrap()); }")
        try write("core/src/due.c", "int uno(int n);\nint due(int n) { return uno(n) * 2; }\n")
        // In assembly, come le librerie di crittografia: qui dentro non c'è l'assemblatore di clang. Con un salto da una funzione all'altra e un header.
        try write("core/src/nomi.h", "#define NOME(x) _##x\n")
        try write("core/src/uno.S", """
        #include "nomi.h"
        .text
        .globl NOME(uno)
        .p2align 2
        NOME(uno):
            cmp w0, #0
            b.ge NOME(uguale)
            mov w0, #0
            ret
        .globl NOME(uguale)
        .p2align 2
        NOME(uguale):
            ret
        """)
        try write("core/src/lib.rs", """
        #[derive(serde::Serialize, serde::Deserialize)] struct Dato { valore: i32 }
        extern "C" { fn due(n: i32) -> i32; }
        #[no_mangle] pub extern "C" fn risposta(n: i32) -> i32 {
            let testo = serde_json::to_string(&Dato { valore: n + 20 }).unwrap();
            unsafe { due(serde_json::from_str::<Dato>(&testo).unwrap().valore) }
        }
        #[no_mangle] pub extern "C" fn nome() -> *const std::ffi::c_char { concat!(env!("NOME"), "\\0").as_ptr().cast() }
        """)
        try write("core/include/nucleo.h", "int risposta(int n);\nconst char *nome(void);\n")
        try write("core/include/module.modulemap", "module Nucleo { header \"nucleo.h\" }\n")
        let store = BinaryStore(folder: work.appendingPathComponent("framework"))
        _ = try await build(.device, "Release", binaries: store)
        XCTAssertNotNil(store.url("Nucleo.xcframework"))
        // Con gli stessi sorgenti non si ricompila; cambiandoli sì.
        let first = store.installed.first?.date
        _ = try await build(.device, "Release", binaries: store)
        XCTAssertEqual(store.installed.first?.date, first)
        try write("core/src/due.c", "int uno(int n);\nint due(int n) { return uno(n) * 2 + 1; }\n")
        _ = try await build(.device, "Release", binaries: store)
        XCTAssertNotEqual(store.installed.first?.date, first)
    }

    /// Le librerie di crittografia che usano quasi tutti i progetti in Rust: i loro build script avviano centinaia di compilatori, e proseguono mentre quelli lavorano.
    func testBuildsCryptographyInRust() async throws {
        _ = try OnDeviceTestSupport.layout()
        guard Bundle.main.url(forResource: "rust.tar", withExtension: "gz") != nil else { throw XCTSkip("il compilatore di Rust non è in questa app") }
        _ = await OnDeviceEngine.shared
        try write("project.yml", """
        name: Cifra
        targets:
          Demo:
            type: application
            platform: iOS
            sources: [App]
            dependencies: [{framework: Cifra.xcframework, embed: false}]
            settings: {PRODUCT_BUNDLE_IDENTIFIER: it.prova.cifra}
        """)
        try write("App/Main.swift", """
        import Cifra
        import SwiftUI
        @main struct A: App { var body: some Scene { WindowGroup { Text("\\(cifra())") } } }
        """)
        try write("crea.sh", """
        #!/bin/bash
        set -euo pipefail
        cd "$(dirname "$0")/core"
        cargo build --release --target aarch64-apple-ios
        xcodebuild -create-xcframework -library target/aarch64-apple-ios/release/libcifra.a -headers include -output ../Cifra.xcframework
        """)
        try write("core/Cargo.toml", """
        [package]
        name = "cifra"
        version = "0.1.0"
        edition = "2021"
        [lib]
        crate-type = ["staticlib"]
        [dependencies]
        aws-lc-rs = "=1.17.3"
        aws-lc-sys = { version = "=0.43.0", default-features = false }
        ring = "=0.17.14"
        """)
        try write("core/src/lib.rs", """
        #[no_mangle] pub extern "C" fn cifra() -> i32 {
            (ring::digest::digest(&ring::digest::SHA256, b"x").as_ref().len() + aws_lc_rs::digest::digest(&aws_lc_rs::digest::SHA256, b"x").as_ref().len()) as i32
        }
        """)
        try write("core/include/cifra.h", "int cifra(void);\n")
        try write("core/include/module.modulemap", "module Cifra { header \"cifra.h\" }\n")
        let store = BinaryStore(folder: work.appendingPathComponent("framework"))
        _ = try await build(.device, "Release", binaries: store)
        XCTAssertNotNil(store.url("Cifra.xcframework"))
    }

    /// Un progetto vero, indicato dall'esterno, con ciò che è stato preparato per lui (gli zip creati dal workflow di preparazione).
    func testBuildsAnExternalProject() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["ONDEVICE_PROJECT"], let target = environment["ONDEVICE_PROJECT_TARGET"] else { throw XCTSkip("ONDEVICE_PROJECT non impostata") }
        // Con una preparazione, solo le piattaforme per cui è stata fatta.
        let all = [BuildPlatform.simulator, .device], prepared = all.filter { environment["ONDEVICE_PREPARED_\($0)".uppercased()] != nil }
        for platform in prepared.isEmpty ? all : prepared {
            var store: PreparedStore?
            if let zip = environment["ONDEVICE_PREPARED_\(platform)".uppercased()] {
                let folder = work.appendingPathComponent("zip-\(platform)", isDirectory: true)
                try ZipUtil.unzip(URL(fileURLWithPath: zip), to: folder)
                store = PreparedStore(folder: work.appendingPathComponent("prepared-\(platform)", isDirectory: true))
                try store?.install(from: folder)
            }
            _ = try await build(platform, environment["ONDEVICE_PROJECT_CONFIGURATION"] ?? "Release", project: URL(fileURLWithPath: path), target: target, prepared: store)
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            print("ONDEVICE memoria massima: \(usage.ru_maxrss >> 20) MB")
        }
    }

    func testReportsErrorsFromTheRealCompiler() async throws {
        _ = try OnDeviceTestSupport.layout()
        try write("App/Main.swift", "import SwiftUI\n@main struct A: App { var body: some Scene { WindowGroup { Text(mancante) } } }")
        try write("project.yml", "name: X\ntargets:\n  Demo:\n    type: application\n    platform: iOS\n    sources: [App]\n    settings: {PRODUCT_BUNDLE_IDENTIFIER: it.x}")
        do {
            _ = try await build(.simulator, "Debug")
            XCTFail("doveva fallire")
        } catch { XCTAssertEqual(error as? BuildFailure, .compiler(module: "Demo", errors: 1)) }
        // Dopo un errore il compilatore deve restare utilizzabile.
        try write("App/Main.swift", "import SwiftUI\n@main struct A: App { var body: some Scene { WindowGroup { Text(\"ok\") } } }")
        _ = try await build(.simulator, "Debug")
    }

    /// Dopo un aggiornamento dell'app gli header inclusi cambiano data, e il compilatore rifiuta i moduli di sistema tradotti prima.
    func testCompilesWithSystemModulesOfAnOlderVersion() async throws {
        let layout = try OnDeviceTestSupport.layout(), fm = FileManager.default
        func app(_ text: String) throws { try write("App/Main.swift", "import SwiftUI\n@main struct A: App { var body: some Scene { WindowGroup { Text(\"\(text)\") } } }") }
        try write("project.yml", "name: X\ntargets:\n  Demo:\n    type: application\n    platform: iOS\n    sources: [App]\n    settings: {PRODUCT_BUNDLE_IDENTIFIER: it.x}")
        try app("uno")
        _ = try await build(.simulator, "Debug")

        let caches = work.appendingPathComponent("cache/ModuleCaches"), cache = caches.appendingPathComponent(try XCTUnwrap(fm.contentsOfDirectory(atPath: caches.path).first { $0.hasPrefix("ModuleCache-iossim") }))
        let old = work.appendingPathComponent("vecchi"), header = layout.resources.appendingPathComponent("ResourceDir/clang/include/module.modulemap")
        try fm.copyItem(at: cache, to: old)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 60)], ofItemAtPath: header.path)

        // La cartella si riconosce superata prima di compilare.
        try app("due")
        _ = try await build(.simulator, "Debug")

        // E se i moduli vecchi ci sono lo stesso, il compilatore si ferma: si rifanno e si riprova.
        for name in try fm.contentsOfDirectory(atPath: cache.path) where !["origine", "cxx.yaml"].contains(name) { try fm.removeItem(at: cache.appendingPathComponent(name)) }
        for name in try fm.contentsOfDirectory(atPath: old.path) where !["origine", "cxx.yaml"].contains(name) { try fm.moveItem(at: old.appendingPathComponent(name), to: cache.appendingPathComponent(name)) }
        let mark = cache.appendingPathComponent("vecchio")
        try Data().write(to: mark)
        try app("tre")
        _ = try await build(.simulator, "Debug")
        XCTAssertFalse(fm.fileExists(atPath: mark.path), "il compilatore ha accettato i moduli vecchi: questa prova non prova più niente")
    }

    func testImportsTheSDKFromAZip() async throws {
        guard let zip = ProcessInfo.processInfo.environment["ONDEVICE_SDK_ZIP"] else { throw XCTSkip("ONDEVICE_SDK_ZIP non impostata") }
        let resources = try XCTUnwrap(Bundle.main.resourceURL), root = work.appendingPathComponent("SDK")
        let locator = SDKLocator(sdkRoot: root, bundleResources: work)
        let manager = await SDKManager(locator: locator, resources: resources)
        await manager.importZip(URL(fileURLWithPath: zip))
        while await manager.activity != .none { try await Task.sleep(for: .milliseconds(200)) }
        let problem = await manager.problem, version = await manager.installedVersion
        XCTAssertNil(problem)
        XCTAssertEqual(version, "27.2")
        XCTAssertTrue(FileManager.default.fileExists(atPath: try locator.sdkPath(for: "iphoneos") + "/SDKSettings.json"))
    }

    func testBundledIndexesMatchTheirPins() async throws {
        let resources = try XCTUnwrap(Bundle.main.resourceURL)
        guard ToolchainBridge.toolchain != nil else { throw XCTSkip("senza ToolchainKit") }
        for pin in SDKCatalog.iphoneos {
            let index = try await SDKIndexLoader(bundled: FileIndexSource(url: resources.appendingPathComponent("SDKIndex/\(pin.resourceName).json")), remote: nil, pin: pin).load()
            XCTAssertEqual(index.xip.url.scheme, "https")
        }
    }

    func testServesTheIPAOnlyOnItsPath() async throws {
        let file = work.appendingPathComponent("La mia app.ipa")
        let content = Data((0..<700_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try content.write(to: file)
        let server = try IPAServer(file: file)
        let port = try await server.start()
        defer { server.stop() }
        let good = try await fetch(port, "/La%20mia%20app.ipa")
        XCTAssertTrue(good.starts(with: Data("HTTP/1.1 200 OK\r\n".utf8)))
        XCTAssertEqual(good.suffix(content.count), content)
        let bad = try await fetch(port, "/../altro")
        XCTAssertTrue(bad.starts(with: Data("HTTP/1.1 404".utf8)))
    }

    private func fetch(_ port: UInt16, _ path: String) async throws -> Data {
        let connection = NWConnection(host: "127.0.0.1", port: try XCTUnwrap(NWEndpoint.Port(rawValue: port)), using: .tcp)
        connection.start(queue: .global())
        defer { connection.cancel() }
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            connection.send(content: Data("GET \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".utf8), completion: .contentProcessed { error in
                if let error { done.resume(throwing: error) } else { done.resume() }
            })
        }
        var all = Data()
        while true {
            let (data, finished) = try await withCheckedThrowingContinuation { (done: CheckedContinuation<(Data, Bool), Error>) in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, finished, error in
                    if let error { done.resume(throwing: error) } else { done.resume(returning: (data ?? Data(), finished)) }
                }
            }
            all += data
            if finished { return all }
        }
    }
}

enum OnDeviceTestSupport {
    /// Le parti del compilatore dentro l'app e gli SDK indicati dalla CI.
    static func layout() throws -> ToolchainLayout {
        guard let path = ProcessInfo.processInfo.environment["ONDEVICE_SDKS"] else { throw XCTSkip("ONDEVICE_SDKS non impostata") }
        let main = Bundle.main
        return ToolchainLayout(resources: try XCTUnwrap(main.resourceURL), frameworks: try XCTUnwrap(main.privateFrameworksURL),
                               sdks: SDKLocator(sdkRoot: FileManager.default.temporaryDirectory.appendingPathComponent("nessuno"), bundleResources: URL(fileURLWithPath: path)),
                               runtimeCache: FileManager.default.temporaryDirectory)
    }
}
