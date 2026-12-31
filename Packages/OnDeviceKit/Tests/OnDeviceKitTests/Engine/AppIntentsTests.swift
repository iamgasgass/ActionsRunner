import Foundation
import Testing
@testable import OnDeviceKit

@Suite struct AppIntentsTests {
    private static func text(_ label: String, _ value: String) -> String { #"{"label": "\#(label)", "isStatic": "true", "type": "AppIntents.LocalizedStringResource", "valueKind": "RawLiteral", "value": "\#(value)"}"# }
    private static func intent(_ name: String, conformances: String = "", properties: [String] = [], result: String = #""AppIntents.ProvidesDialog""#) -> String {
        #"""
        {"typeName": "App.\#(name)", "mangledTypeName": "3App\#(name.count)\#(name)V", "kind": "struct", "conformances": ["AppIntents.AppIntent", "Swift.Sendable"\#(conformances)],
         "associatedTypeAliases": [{"typeAliasName": "PerformResult", "opaqueTypeProtocolRequirements": [\#(result)], "opaqueTypeSameTypeRequirements": []}],
         "properties": [\#(([text("title", name)] + properties).joined(separator: ","))]}
        """#
    }

    private static let spec = """
    {"name": "A", "targets": {"A": {"type": "application", "platform": "iOS", "sources": ["App"], "settings": {"PRODUCT_BUNDLE_IDENTIFIER": "it.prova.a", "GENERATE_INFOPLIST_FILE": true}}}}
    """

    @Test func describesTheActionsOfAnApp() async throws {
        let temp = try TempProject(["project.yml": Self.spec, "App/A.swift": "@main struct A {}", "App/Azioni.swift": "import AppIntents\nstruct Apri {}"])
        let setup = try BuildTests.Setup(temp), store = PreparedStore(folder: setup.engine.root.appendingPathComponent("preparati/x"))
        setup.fake.constants["Azioni.swift"] = "[\(Self.intent("Apri"))]"
        let output = try await setup.build(target: "A", configuration: "Release", prepared: store)
        let data = try Data(contentsOf: output.app.appendingPathComponent("Metadata.appintents/extract.actionsdata"))
        let actions = try #require((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["actions"] as? [String: [String: Any]])
        #expect(actions["Apri"]?["fullyQualifiedTypeName"] as? String == "App.Apri" && actions["Apri"]?["outputFlags"] as? Int == 4)
        #expect(setup.events.warnings.isEmpty, "\(setup.events.warnings)")
        // Si chiede solo dei file con azioni, e solo quando cambia qualcosa.
        let calls = setup.fake.calls.filter { $0.contains("-typecheck") }
        #expect(calls.count == 1 && calls[0].filter { $0 == "-primary-file" }.count == 1 && calls[0].contains { $0.hasSuffix("/A.swift") })
        _ = try await setup.build(target: "A", configuration: "Release", prepared: store)
        #expect(setup.fake.calls.filter { $0.contains("-typecheck") }.count == 1)

        // Ciò che non si sa descrivere si dice, e da allora si propone GitHub. Se il codice cambia si riprova.
        setup.fake.constants["Azioni.swift"] = "[\(Self.intent("Apri", conformances: #", "AppIntents.Misterioso""#))]"
        try temp.write("App/Azioni.swift", "import AppIntents\nstruct Apri { let a = 1 }")
        #expect(try temp.load(prepared: store).gaps(for: "A", binaries: nil, prepared: store).isEmpty)
        let second = try await setup.build(target: "A", configuration: "Release", prepared: store)
        #expect(!FileManager.default.fileExists(atPath: second.app.appendingPathComponent("Metadata.appintents").path))
        #expect(setup.events.warnings.contains { $0.contains("Apri: Misterioso") })
        let gaps = try temp.load(prepared: store).gaps(for: "A", binaries: nil, prepared: store)
        #expect(gaps.map(\.kind) == [.intents] && gaps[0].names == ["non so descrivere Apri: Misterioso"] && !gaps[0].isBlocking)
        // Una compilazione riuscita toglie l'avviso, anche se il codice è lo stesso.
        setup.fake.constants["Azioni.swift"] = "[\(Self.intent("Apri"))]"
        try? FileManager.default.removeItem(at: setup.engine.root.appendingPathComponent("work"))
        _ = try await setup.build(target: "A", configuration: "Debug", prepared: store)
        #expect(try temp.load(prepared: store).gaps(for: "A", binaries: nil, prepared: store).isEmpty)
        try temp.write("App/Azioni.swift", "import AppIntents\nstruct Apri { let a = 2 }")
        #expect(try temp.load(prepared: store).gaps(for: "A", binaries: nil, prepared: store).isEmpty)
    }

    @Test(arguments: [(#"{"label": "openAppWhenRun", "isStatic": "true", "valueKind": "Runtime"}"#, "openAppWhenRun"), (#"{"label": "supportedModes", "isStatic": "true", "valueKind": "Runtime"}"#, "supportedModes"),
                      (#"{"label": "supportedModes", "isStatic": "true", "valueKind": "Array", "value": [{"valueKind": "MemberReference", "value": {"memberLabel": "foreground"}}]}"#, "supportedModes"),
                      (#"{"label": "x", "type": "Swift.Float", "propertyWrappers": [{"type": "AppIntents.IntentParameter", "arguments": [{"label": "title", "valueKind": "RawLiteral", "value": "X"}]}]}"#, "x, il tipo Swift.Float")])
    func refusesWhatItCannotDescribe(property: String, detail: String) {
        #expect(throws: AppIntentsMetadata.Unsupported(detail: "Apri: \(detail)")) { try AppIntentsMetadata(values: [Data("[\(Self.intent("Apri", properties: [property]))]".utf8)]) }
    }

    private static func json(_ value: Any) -> String { String(decoding: (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed])) ?? Data(), as: UTF8.self) }

    /// Le differenze, un percorso per riga. Nelle liste "chiave, valore" l'ordine non conta.
    private static func differences(_ path: String, _ xcode: Any?, _ own: Any?) -> [String] {
        if let a = xcode as? [String: Any], let b = own as? [String: Any] { return Set(a.keys).union(b.keys).sorted().flatMap { differences("\(path)/\($0)", a[$0], b[$0]) } }
        if var a = xcode as? [Any], var b = own as? [Any], a.count == b.count {
            if path.hasSuffix("typeSpecificMetadata") {
                func pairs(_ list: [Any]) -> [Any] { stride(from: 0, to: list.count - 1, by: 2).map { [list[$0], list[$0 + 1]] }.sorted { json($0) < json($1) } }
                (a, b) = (pairs(a), pairs(b))
            }
            // L'elenco dei tipi da cui ricavare un valore è un insieme: Xcode lo scrive ogni volta in un ordine diverso.
            if path.hasSuffix("resolvableInputTypes") || path.hasSuffix("/enums") { (a, b) = (a.sorted { json($0) < json($1) }, b.sorted { json($0) < json($1) }) }
            return zip(a, b).enumerated().flatMap { differences("\(path)[\($0)]", $1.0, $1.1) }
        }
        let a = xcode.map(json) ?? "assente", b = own.map(json) ?? "assente"
        return a == b ? [] : ["\(path): Xcode \(a), qui \(b)"]
    }

    /// I valori dati dal compilatore e il risultato di Xcode per lo stesso sorgente, copiati da una prova sul Mac.
    @Test func matchesWhatXcodeWrote() throws {
        let folder = Fixtures.root.appendingPathComponent("Fixtures/appintents"), values = try Data(contentsOf: folder.appendingPathComponent("valori.json"))
        var xcode = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("xcode.json"))) as? [String: Any])
        var own = try #require(try JSONSerialization.jsonObject(with: try AppIntentsMetadata(values: [values]).data()) as? [String: Any])
        xcode["generator"] = nil
        own["generator"] = nil
        #expect(Self.differences("", xcode, own) == [])
    }

    /// Le frasi per Siri: ogni variante con i valori dei parametri e i saluti.
    @Test func writesPhrasesForSiri() throws {
        let temp = try TempDir()
        for (kind, text) in ["prefix": "- \"\\u0068ey Siri\"\n- Siri\n", "standardAppShortcutNegatives": "- '${+applicationName}'\n- open {the }${+applicationName}\n"] {
            let folder = temp.url.appendingPathComponent(kind)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: folder.appendingPathComponent("en.yaml"))
        }
        let metadata = Data(#"""
        {"autoShortcuts": [{"actionIdentifier": "Apri", "phraseTemplates": [{"key": "Open ${cosa} in ${applicationName}"}]}], "entities": {},
         "actions": {"Apri": {"title": {"key": "Open: it's here"}, "parameters": [{"name": "cosa", "valueType": {"linkEnumeration": {"wrapper": {"identifier": "Cosa"}}}}]}},
         "enums": [{"identifier": "Cosa", "cases": [{"displayRepresentation": {"title": {"key": "Red"}}}, {"displayRepresentation": {"title": {"key": "Blue"}}}]}]}
        """#.utf8)
        let phrases = try #require(try SiriPhrases(metadata: metadata, bundleIdentifier: "it.prova", appName: "Demo", language: "en-GB", lists: temp.url))
        #expect(phrases.intents.map(\.samples) == [["Open Red in Demo", "Open Blue in Demo", "hey Siri Open Red in Demo", "hey Siri Open Blue in Demo", "Siri Open Red in Demo", "Siri Open Blue in Demo"]])
        #expect(phrases.negatives == ["Demo", "open Demo", "open the Demo", "hey Siri Demo", "hey Siri open Demo", "hey Siri open the Demo", "Siri Demo", "Siri open Demo", "Siri open the Demo"])
        #expect(phrases.yaml.contains("title: 'Open: it''s here'") && phrases.yaml.contains("- '{${+prefix} }Open ${Cosa} in ${+applicationName}'"))
        #expect(phrases.model().name == phrases.model(date: .distantPast.addingTimeInterval(1e11)).name)
        // L'esempio più semplice del formato: la tabella dei campi, poi i valori, ognuno allineato.
        #expect(Array(FlatValue.table([.short(1), .none, .string("en")]).encoded()) == [16, 0, 0, 0, 0, 0, 10, 0, 10, 0, 8, 0, 0, 0, 4, 0, 10, 0, 0, 0, 8, 0, 0, 0, 1, 0, 0, 0, 2, 0, 0, 0, 101, 110, 0, 0])
        #expect(try SiriPhrases(metadata: metadata, bundleIdentifier: "it.prova", appName: "Demo", language: "xx", lists: temp.url) == nil)
    }

    #if os(macOS)
    /// Azioni che il motore dichiara di saper descrivere.
    private static let known = #"""
    import AppIntents
    import AVFoundation
    import CoreLocation
    import Foundation
    import SwiftUI
    import WidgetKit

    struct Libro: AppEntity {
        static let typeDisplayRepresentation: TypeDisplayRepresentation = "Libro"
        static let defaultQuery = Libri()
        let id: UUID
        @Property(title: "Titolo") var titolo: String
        @Property(title: "Pagine") var pagine: Int?
        @Property(title: "Prezzo") var prezzo: Double
        @Property(title: "Uscita") var uscita: Date?
        @Property(title: "Letto") var letto: Bool
        @Property(title: "Luogo") var luogo: CLPlacemark?
        init(id: UUID) { self.id = id; titolo = ""; prezzo = 0; letto = false }
        var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(titolo)") }
    }
    struct Libri: EnumerableEntityQuery, EntityStringQuery {
        func entities(for identifiers: [Libro.ID]) async throws -> [Libro] { [] }
        func allEntities() async throws -> [Libro] { [] }
        func suggestedEntities() async throws -> [Libro] { [] }
        func entities(matching string: String) async throws -> [Libro] { [] }
    }
    struct Disco: AppEntity {
        static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Disco")
        static let defaultQuery = Dischi()
        let id: String
        var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(id)") }
    }
    struct Dischi: EntityQuery {
        func entities(for identifiers: [Disco.ID]) async throws -> [Disco] { [] }
        func suggestedEntities() async throws -> [Disco] { [] }
    }
    enum Ordine: String, AppEnum {
        case titolo
        case data = "per-data"
        static let typeDisplayRepresentation: TypeDisplayRepresentation = "Ordine"
        static let caseDisplayRepresentations: [Ordine: DisplayRepresentation] = [.data: DisplayRepresentation(title: "Data", subtitle: "Prima i nuovi"), .titolo: "Titolo"]
    }
    struct ApriLibro: AppIntent {
        static let title: LocalizedStringResource = "Apri libro"
        static let description = IntentDescription("Apre un libro.", categoryName: "Libri", searchKeywords: ["leggi", "pagina"])
        static let openAppWhenRun = true
        @Parameter(title: "Libro", requestValueDialog: "Quale?") var libro: Libro
        @Parameter(title: "Ordine", default: .data) var ordine: Ordine
        static var parameterSummary: some ParameterSummary { Summary("Apri \(\.$libro)") { \.$ordine } }
        func perform() async throws -> some IntentResult & ProvidesDialog { .result(dialog: "ok") }
    }
    struct Cerca: AppIntent, ForegroundContinuableIntent {
        static let title: LocalizedStringResource = "Cerca"
        static let description: IntentDescription? = "Cerca nei libri."
        static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
        @Parameter(title: "Testo", description: "Che cosa cercare") var testo: String?
        @Parameter(title: "Voto", controlStyle: .field, inclusiveRange: (0, 5)) var voto: Double
        @Parameter(title: "Copertina", supportedTypeIdentifiers: ["public.image"]) var copertina: IntentFile
        @Parameter(title: "Sito") var sito: URL
        @Parameter(title: "Dove") var dove: CLPlacemark
        @Parameter(title: "Disco") var disco: Disco?
        func perform() async throws -> some IntentResult & ReturnsValue<[Libro]> { .result(value: []) }
    }
    struct Conta: AppIntent {
        static let title: LocalizedStringResource = "Conta"
        static let isDiscoverable = false
        func perform() async throws -> some IntentResult & ReturnsValue<Int> { .result(value: 1) }
    }
    struct Coordinate: AppIntent, ForegroundContinuableIntent {
        static let title: LocalizedStringResource = "Coordinate"
        @Parameter(title: "Latitudine", description: "Da -90 a 90.", controlStyle: .field, inclusiveRange: (-90, 90)) var latitudine: Double
        @Parameter(title: "Longitudine", controlStyle: .field, inclusiveRange: (-180, 180)) var longitudine: Double
        @Parameter(title: "Ordine") var ordine: Ordine?
        static var parameterSummary: some ParameterSummary { Summary("\(\.$latitudine), \(\.$longitudine)") { \.$ordine } }
        func perform() async throws -> some IntentResult & ReturnsValue<CLPlacemark?> & ProvidesDialog { .result(value: nil, dialog: "ok") }
    }
    struct Esporta: AppIntent {
        static let title: LocalizedStringResource = "Esporta"
        func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> { .result(value: IntentFile(data: Data(), filename: "a")) }
    }
    struct Elenca: AppIntent {
        static let title: LocalizedStringResource = "Elenca"
        func perform() async throws -> some IntentResult & ReturnsValue<[String]> & ProvidesDialog { .result(value: [], dialog: "ok") }
    }
    enum Tinta: String, AppEnum {
        case rossa, blu
        static let typeDisplayRepresentation: TypeDisplayRepresentation = "Tinta"
        static let caseDisplayRepresentations: [Tinta: DisplayRepresentation] = [.rossa: DisplayRepresentation(title: "Rossa", image: .init(systemName: "circle")), .blu: "Blu"]
    }
    struct Opzioni: DynamicOptionsProvider { func results() async throws -> [String] { [] } }
    struct Tipi: AppIntent {
        static let title: LocalizedStringResource = "Tipi"
        @Parameter(title: "a") var intero: Int
        @Parameter(title: "b", default: 3) var interoStandard: Int
        @Parameter(title: "c", default: 3, controlStyle: .stepper, inclusiveRange: (1, 9)) var interoIntervallo: Int
        @Parameter(title: "d") var logico: Bool
        @Parameter(title: "e", default: true) var logicoStandard: Bool
        @Parameter(title: "f", default: "x") var testoStandard: String
        @Parameter(title: "g", inputOptions: String.IntentInputOptions(keyboardType: .URL, multiline: true)) var testoOpzioni: String
        @Parameter(title: "h") var data: Date
        @Parameter(title: "i", kind: .date) var soloData: Date
        @Parameter(title: "j") var componenti: DateComponents
        @Parameter(title: "k") var testi: [String]
        @Parameter(title: "l") var file: [IntentFile]
        @Parameter(title: "m") var tinte: [Tinta]
        @Parameter(title: "o") var persona: IntentPerson
        @Parameter(title: "p") var ricco: AttributedString
        @Parameter(title: "q") var durata: Measurement<UnitDuration>
        @Parameter(title: "r", optionsProvider: Opzioni()) var scelta: String
        @Parameter(title: "s", controlStyle: .slider, inclusiveRange: (0, 1)) var cursore: Double
        @Parameter var senzaTitolo: String?
        @Parameter(title: "v") var prezzo: IntentCurrencyAmount
        func perform() async throws -> some IntentResult { .result() }
    }
    struct Attivita: LiveActivityIntent { static let title: LocalizedStringResource = "Attivita"; func perform() async throws -> some IntentResult { .result() } }
    struct Suona: AudioPlaybackIntent { static let title: LocalizedStringResource = "Suona"; func perform() async throws -> some IntentResult { .result() } }
    struct Registra: AudioRecordingIntent { static let title: LocalizedStringResource = "Registra"; func perform() async throws -> some IntentResult { .result() } }
    struct Configura: WidgetConfigurationIntent { static let title: LocalizedStringResource = "Configura"; static let description = IntentDescription("x"); @Parameter(title: "Tinta", default: .blu) var tinta: Tinta }
    struct Accende: SetValueIntent { static let title: LocalizedStringResource = "Accende"; @Parameter(title: "Acceso") var value: Bool; func perform() async throws -> some IntentResult { .result() } }
    struct Mostra: AppIntent {
        static let title: LocalizedStringResource = "Mostra"
        static let description = IntentDescription("x", resultValueName: "Esito")
        func perform() async throws -> some IntentResult & ReturnsValue<Bool> & ShowsSnippetView { .result(value: true, view: Text("a")) }
    }
    struct Prosegue: AppIntent {
        static let title: LocalizedStringResource = "Prosegue"
        static let supportedModes: IntentModes = [.background, .foreground(.dynamic)]
        func perform() async throws -> some IntentResult & OpensIntent { .result(opensIntent: Attivita()) }
    }
    @available(iOS 26.0, *) struct Nuova: AppIntent { static let title = LocalizedStringResource("Nuova", defaultValue: "Nuova azione", table: "Azioni"); func perform() async throws -> some IntentResult { .result() } }
    struct Condizioni: AppIntent {
        static let title: LocalizedStringResource = "Condizioni"
        @Parameter(title: "Tinta") var tinta: Tinta
        @Parameter(title: "Testo") var testo: String?
        static var parameterSummary: some ParameterSummary {
            When(\.$tinta, .equalTo, .blu) { Summary("Usa \(\.$tinta) e \(\.$testo)") } otherwise: { Summary("Usa \(\.$tinta)") }
        }
        func perform() async throws -> some IntentResult { .result() }
    }
    struct Scorciatoie: AppShortcutsProvider {
        static let shortcutTileColor: ShortcutTileColor = .lime
        static var appShortcuts: [AppShortcut] {
            AppShortcut(intent: ApriLibro(), phrases: ["Apri \(\.$libro) con \(.applicationName)", "Leggi con \(.applicationName)"], shortTitle: "Apri", systemImageName: "book")
            AppShortcut(intent: Cerca(), phrases: ["Cerca in \(.applicationName)"], shortTitle: "Cerca", systemImageName: "magnifyingglass")
        }
    }
    @main struct App { static func main() {} }
    """#

    /// Ciò che ancora non si sa descrivere: il risultato di Xcode finisce nel log, per impararlo.
    private static let unknown = #"""
    import AppIntents
    import Foundation
    import SwiftUI
    import UniformTypeIdentifiers
    import WidgetKit

    struct Nota: AppEntity {
        static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Nota", numericFormat: "\(placeholder: .int) note")
        static let defaultQuery = Note()
        let id: Int
        var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "Nota") }
    }
    struct Note: EnumerableEntityQuery {
        func entities(for identifiers: [Int]) async throws -> [Nota] { [] }
        func allEntities() async throws -> [Nota] { [] }
    }
    struct Foglio: AppEntity {
        static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Foglio", synonyms: ["Pagina"])
        static let defaultQuery = Fogli()
        let id: Int
        @Property(title: "Testi") var testi: [String]
        @Property var senzaTitolo: String?
        init(id: Int) { self.id = id; testi = [] }
        var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "Foglio") }
    }
    struct Fogli: EntityStringQuery {
        func entities(for identifiers: [Int]) async throws -> [Foglio] { [] }
        func entities(matching string: String) async throws -> [Foglio] { [] }
    }
    struct Solo: AppEntity {
        static let typeDisplayRepresentation: TypeDisplayRepresentation = "Solo"
        static let defaultQuery = Soli()
        let id: Int
        var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "Solo") }
    }
    struct Soli: EntityQuery {
        func entities(for identifiers: [Int]) async throws -> [Solo] { [] }
        func suggestedEntities() async throws -> [Solo] { [] }
        func defaultResult() async -> Solo? { nil }
    }
    struct Passeggera: TransientAppEntity {
        static let typeDisplayRepresentation: TypeDisplayRepresentation = "Passeggera"
        init() {}
        var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "Passeggera") }
    }
    enum Tinta: String, AppEnum {
        case rossa, blu, verde
        static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Tinta", numericFormat: "\(placeholder: .int) tinte")
        static let caseDisplayRepresentations: [Tinta: DisplayRepresentation] = [
            .rossa: DisplayRepresentation(title: "Rossa", image: .init(named: "rossa")),
            .blu: DisplayRepresentation(title: "Blu", subtitle: "Scura", image: .init(systemName: "circle", isTemplate: true)),
            .verde: DisplayRepresentation(title: "Verde", synonyms: ["Prato"]),
        ]
    }
    struct Tipi: AppIntent {
        static let title: LocalizedStringResource = "Tipi"
        @Parameter(title: "a", default: 1.5) var decimale: Double
        @Parameter(title: "b", inclusiveRange: (1, 9)) var intero: Int
        @Parameter(title: "c", inclusiveRange: (1, 9)) var decimaleIntervallo: Double
        @Parameter(title: "d", kind: .time) var ora: Date
        @Parameter(title: "e", kind: .dateTime) var dataOra: Date
        @Parameter(title: "f", kind: .date) var componenti: DateComponents
        @Parameter(title: "g", inputOptions: .init(capitalizationType: .words, autocorrect: false, smartQuotes: false, smartDashes: false)) var testo: String
        @Parameter(title: "h", inputOptions: .init(keyboardType: .default, multiline: false)) var testoNormale: String
        @Parameter(title: "i") var peso: Measurement<UnitMass>
        @Parameter(title: "j") var lunghezza: Measurement<UnitLength>
        @Parameter(title: "k") var temperatura: Measurement<UnitTemperature>
        @Parameter(title: "l") var energia: Measurement<UnitEnergy>
        @Parameter(title: "m") var volume: Measurement<UnitVolume>
        @Parameter(title: "n") var velocita: Measurement<UnitSpeed>
        @Parameter(title: "o") var note: [Nota]
        @Parameter(title: "p") var foglio: Foglio
        @Parameter(title: "q") var solo: Solo
        @Parameter(title: "r", supportedContentTypes: [.image, .pdf]) var file: IntentFile
        @Parameter(title: "s", default: [.blu]) var tinte: [Tinta]
        @Parameter(title: "t", default: "x", requestValueDialog: "Quale?") var domanda: String
        @Parameter(title: "u", size: 3) var tre: [Nota]
        @Parameter(title: LocalizedStringResource("w", comment: "Nota per chi traduce")) var commento: String
        @Parameter var urlSito: URL?
        @Parameter var htmlTesto2: String?
        @Parameter(title: "x") var pagamento: IntentPaymentMethod
        @Parameter(title: "z") var persone: [IntentPerson]
        func perform() async throws -> some IntentResult { .result() }
    }
    struct Apre: OpenIntent { static let title: LocalizedStringResource = "Apre"; @Parameter(title: "Nota") var target: Nota; func perform() async throws -> some IntentResult { .result() } }
    struct Cancella: DeleteIntent { static let title: LocalizedStringResource = "Cancella"; @Parameter(title: "Note") var entities: [Nota]; func perform() async throws -> some IntentResult { .result() } }
    struct Controlla: ControlConfigurationIntent { static let title: LocalizedStringResource = "Controlla"; @Parameter(title: "Tinta") var tinta: Tinta? }
    struct Nascosta: WidgetConfigurationIntent { static let title: LocalizedStringResource = "Nascosta"; static let isDiscoverable = true }
    struct Davanti: AppIntent { static let title: LocalizedStringResource = "Davanti"; static let supportedModes: IntentModes = .foreground; func perform() async throws -> some IntentResult { .result() } }
    struct Dietro: AppIntent { static let title: LocalizedStringResource = "Dietro"; static let supportedModes: IntentModes = .background; func perform() async throws -> some IntentResult { .result() } }
    struct Subito: AppIntent { static let title: LocalizedStringResource = "Subito"; static let supportedModes: IntentModes = .foreground(.immediate); func perform() async throws -> some IntentResult { .result() } }
    struct Dopo: AppIntent { static let title: LocalizedStringResource = "Dopo"; static let supportedModes: IntentModes = [.background, .foreground(.deferred)]; func perform() async throws -> some IntentResult { .result() } }
    struct Entrambi: AppIntent { static let title: LocalizedStringResource = "Entrambi"; static let supportedModes: IntentModes = [.background, .foreground]; func perform() async throws -> some IntentResult { .result() } }
    struct AttivitaAperta: LiveActivityIntent { static let title: LocalizedStringResource = "AttivitaAperta"; static let openAppWhenRun = true; func perform() async throws -> some IntentResult { .result() } }
    struct Vecchia: AppIntent, DeprecatedAppIntent {
        static let title: LocalizedStringResource = "Vecchia"
        static let deprecation = IntentDeprecation(message: "Usa Tipi", replacedBy: Tipi.self)
        func perform() async throws -> some IntentResult { .result() }
    }
    @available(iOS 18.0, macOS 15.0, *) struct Molte: AppIntent { static let title: LocalizedStringResource = "Molte"; func perform() async throws -> some IntentResult { .result() } }
    struct Diverso: AppIntent {
        static let title: LocalizedStringResource = "Diverso"
        @Parameter(title: "Tinta") var tinta: Tinta
        @Parameter(title: "Attiva") var attiva: Bool
        @Parameter(title: "Testo") var testo: String?
        static var parameterSummary: some ParameterSummary {
            When(\.$attiva, .equalTo, true) { Summary("A \(\.$tinta)") } otherwise: { When(\.$tinta, .notEqualTo, .blu) { Summary("B") } otherwise: { Summary("C") } }
        }
        func perform() async throws -> some IntentResult { .result() }
    }
    struct Valorizza: AppIntent {
        static let title: LocalizedStringResource = "Valorizza"
        @Parameter(title: "Testo") var testo: String?
        static var parameterSummary: some ParameterSummary { When(\.$testo, .hasAnyValue) { Summary("A") } otherwise: { Summary("B") } }
        func perform() async throws -> some IntentResult { .result() }
    }
    struct Sceglie: AppIntent {
        static let title: LocalizedStringResource = "Sceglie"
        @Parameter(title: "Tinta") var tinta: Tinta
        static var parameterSummary: some ParameterSummary { Switch(\.$tinta) { Case(.blu) { Summary("A") }; Case(.rossa) { Summary("B") }; DefaultCase { Summary("C") } } }
        func perform() async throws -> some IntentResult { .result() }
    }
    struct Scorciatoie: AppShortcutsProvider {
        static let shortcutTileColor: ShortcutTileColor = .navy
        static var appShortcuts: [AppShortcut] { AppShortcut(intent: Molte(), phrases: ["Avvia \(.applicationName)"], shortTitle: "Avvia", systemImageName: "play") }
    }
    @main struct App { static func main() {} }
    """#

    @discardableResult private func run(_ tool: String, _ arguments: [String], in folder: URL) throws -> (code: Int32, output: String) {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [tool] + arguments
        process.currentDirectoryURL = folder
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (process.terminationStatus, output)
    }

    /// Ciò che Xcode mette nell'app, e i valori che il compilatore dà al motore per lo stesso sorgente.
    private func build(_ source: String, in temp: TempProject, frontend: String, dropsLines: Bool = false) throws -> (xcode: [String: Any], values: Data)? {
        var source = source
        try temp.write("App/App.swift", source)
        try temp.write("project.yml", """
        name: Prova
        options: {deploymentTarget: {iOS: "26.0"}}
        targets: {App: {type: application, platform: iOS, sources: [App], settings: {PRODUCT_BUNDLE_IDENTIFIER: it.prova.azioni, GENERATE_INFOPLIST_FILE: YES, SWIFT_VERSION: "5.0"}}}
        """)
        guard try run("xcodegen", ["generate", "-q"], in: temp.root).code == 0 else { Issue.record("xcodegen non è riuscito"); return nil }
        func xcodebuild() throws -> (code: Int32, output: String) { try run("xcodebuild", ["-project", "Prova.xcodeproj", "-target", "App", "-configuration", "Release", "-sdk", "iphoneos", "CODE_SIGNING_ALLOWED=NO", "SYMROOT=\(temp.root.path)/build", "-quiet"], in: temp.root) }
        var result = try xcodebuild()
        // Una riga d'esempio che questo SDK non accetta si toglie: le altre servono lo stesso.
        for _ in 0 ..< 8 where result.code != 0 && dropsLines {
            for match in Set(result.output.matches(of: #/App\.swift:\d+:\d+: error: [^\n]*/#).map { String($0.0) }) { print("INTENTS \(match)") }
            let bad = Set(result.output.matches(of: #/App\.swift:(\d+):\d+: error/#).compactMap { Int($0.1) })
            if bad.isEmpty { break }
            var lines = source.components(separatedBy: "\n")
            for line in bad where line <= lines.count { print("INTENTS riga tolta: \(lines[line - 1])"); lines[line - 1] = "" }
            source = lines.joined(separator: "\n")
            try temp.write("App/App.swift", source)
            result = try xcodebuild()
        }
        guard result.code == 0 else { Issue.record("xcodebuild: \(result.output.components(separatedBy: "\n").filter { $0.contains("error:") }.joined(separator: "\n"))"); return nil }
        let data = try Data(contentsOf: temp.root.appendingPathComponent("build/Release-iphoneos/App.app/Metadata.appintents/extract.actionsdata"))
        try temp.write("protocols.json", String(decoding: try JSONEncoder().encode(AppIntentsMetadata.protocols), as: UTF8.self))
        let sdk = try run("xcrun", ["--sdk", "iphoneos", "--show-sdk-path"], in: temp.root).output.trimmingCharacters(in: .whitespacesAndNewlines)
        let types = try run(frontend, ["-frontend", "-typecheck", "-primary-file", "App/App.swift", "-emit-const-values-path", "valori.json", "-const-gather-protocols-file", "protocols.json", "-parse-as-library",
                                       "-module-name", "App", "-target", "arm64-apple-ios26.0", "-sdk", sdk, "-swift-version", "5"], in: temp.root)
        guard types.code == 0 else { Issue.record("swift-frontend: \(types.output.suffix(4000))"); return nil }
        return (try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any]), try Data(contentsOf: temp.root.appendingPathComponent("valori.json")))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["ONDEVICE_FRONTEND"] != nil)) func matchesXcode() throws {
        let temp = try TempProject(), frontend = ProcessInfo.processInfo.environment["ONDEVICE_FRONTEND"]!
        guard var (xcode, values) = try build(Self.known, in: temp, frontend: frontend) else { return }
        do {
            var own = try #require(try JSONSerialization.jsonObject(with: try AppIntentsMetadata(values: [values]).data()) as? [String: Any])
            xcode["generator"] = nil
            own["generator"] = nil
            let differences = Self.differences("", xcode, own)
            #expect(differences == [])
            if !differences.isEmpty { print("INTENTS valori \(String(decoding: values, as: UTF8.self))") }
        } catch { Issue.record("\(error)\nINTENTS Xcode \(Self.json(xcode))\nINTENTS valori \(String(decoding: values, as: UTF8.self))") }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["ONDEVICE_FRONTEND"] != nil)) func showsWhatXcodeWrites() throws {
        let temp = try TempProject(), frontend = ProcessInfo.processInfo.environment["ONDEVICE_FRONTEND"]!
        guard let (xcode, values) = try build(Self.unknown, in: temp, frontend: frontend, dropsLines: true) else { return }
        // I numeri dei casi stanno nell'ordine in cui il framework li dichiara.
        let interface = try run("sh", ["-c", "cat $(xcrun --sdk iphoneos --show-sdk-path)/System/Library/Frameworks/AppIntents.framework/Modules/AppIntents.swiftmodule/arm64*-apple-ios.swiftinterface"], in: temp.root).output.components(separatedBy: "\n")
        for (index, line) in interface.enumerated() where line.contains(#/enum (ShortcutTileColor|KeyboardType|CapitalizationType|DateKind|\w*ControlStyle|\w*ComparisonOperator|ParameterMode)\b/#) {
            print("INTENTS sdk \(line.trimmingCharacters(in: .whitespaces)) \(interface[(index + 1)...].prefix(40).map { $0.trimmingCharacters(in: .whitespaces) }.prefix { $0 != "}" }.filter { $0.hasPrefix("case ") }.joined(separator: " "))")
        }
        for (key, value) in xcode.sorted(by: { $0.key < $1.key }) {
            if let parts = value as? [String: Any], ["actions", "entities", "queries"].contains(key) { for (name, part) in parts.sorted(by: { $0.key < $1.key }) { print("INTENTS \(key) \(name) \(Self.json(part))") } } else { print("INTENTS \(key) \(Self.json(value))") }
        }
        for item in try #require(try JSONSerialization.jsonObject(with: values) as? [[String: Any]]) {
            var item = item
            item["allConformances"] = nil
            print("INTENTS valori \(Self.json(item))")
        }
    }
    #endif
}
