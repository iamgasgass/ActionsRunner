import Foundation

/// Ciò che vale per tutto il documento: il modulo dell'app, le sue risorse e le traduzioni.
final class InterfaceContext {
    typealias Element = InterfaceDocument.Element

    let module: String
    /// Vero se il file sta in `Base.lproj`: i testi si traducono con i file `.strings` accanto.
    let isLocalized: Bool
    let minOS: Double
    private var resources: [String: Element] = [:]
    private var systemImages = Set<String>(), customFonts = Set<String>()

    init(_ document: InterfaceDocument, module: String, isLocalized: Bool, minOS: String) {
        self.module = module; self.isLocalized = isLocalized
        self.minOS = Double(minOS.split(separator: ".").prefix(2).joined(separator: ".")) ?? 15
        for item in document.root.first("customFonts")?.all("array") ?? [] { for name in item.all("string") { customFonts.insert(name.string) } }
        for item in document.root.first("resources")?.children ?? [] {
            guard let name = item.attributes["name"] else { continue }
            resources["\(item.name) \(name)"] = item
            if item.name == "image", item.attributes["catalog"] == "system" { systemImages.insert(name) }
        }
    }

    func resource(_ kind: String, _ name: String) -> Element? { resources["\(kind) \(name)"] }
    /// Gli attributi come `selectedImage` non dicono se l'immagine è di sistema: lo dice l'elenco delle risorse.
    func isSystemImage(_ name: String) -> Bool { systemImages.contains(name) && resources["image \(name)"]?.attributes["catalog"] == "system" }

    func isCustomFont(_ name: String) -> Bool { customFonts.contains(name) }

    /// Il nome della classe come lo conosce il sistema: quelle in Swift comprendono il modulo.
    func className(_ element: Element) -> String? {
        element.ignore("customModuleProvider")
        let provided = !(element.attributes["customModuleProvider"] ?? "").isEmpty, stated = element["customModule"]
        guard let name = element["customClass"], !name.isEmpty else { return nil }
        guard let module = provided ? self.module : stated, !module.isEmpty else { return name }
        if name.hasPrefix("_Tt") { return name }
        let parts = name.split(separator: ".").map(String.init), plain = Self.identifier(module)
        // Una classe dentro a un'altra: `Fuori.Dentro`.
        if parts.count > 1 { return "_Tt" + String(repeating: "C", count: parts.count) + ([plain] + parts).map { "\($0.utf8.count)\($0)" }.joined() }
        return "_TtC\(plain.utf8.count)\(plain)\(name.utf8.count)\(name)"
    }
    private static func identifier(_ name: String) -> String { String(name.map { $0.isLetter || $0.isNumber || $0 == "_" ? $0 : "_" }) }
}
