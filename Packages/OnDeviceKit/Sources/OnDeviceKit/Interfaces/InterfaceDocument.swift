import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// Uno `.xib` o uno `.storyboard` come li salva Interface Builder.
struct InterfaceDocument {
    /// Un elemento dell'XML. Tiene il conto degli attributi letti: quelli dimenticati sono un errore, non un dettaglio perso.
    final class Element {
        let name: String, attributes: [String: String], line: Int
        fileprivate(set) var children: [Element] = []
        fileprivate(set) var text = ""
        fileprivate(set) weak var parent: Element?
        private(set) var used = Set<String>()
        var isUsed = false

        fileprivate init(_ name: String, _ attributes: [String: String], line: Int) { self.name = name; self.attributes = attributes; self.line = line }

        subscript(_ key: String) -> String? { used.insert(key); return attributes[key] }
        var id: String? { self["id"] }
        var key: String? { self["key"] }
        func bool(_ key: String) -> Bool? { self[key].map { $0 == "YES" } }
        func number(_ key: String) -> Double? { self[key].flatMap(Double.init) }
        func integer(_ key: String) -> Int? { self[key].flatMap(Int.init) }
        /// Gli attributi di cui si è già tenuto conto altrove o che servono solo a Interface Builder.
        func ignore(_ keys: String...) { used.formUnion(keys) }
        /// Un elemento che si può lasciare indietro con tutto il suo contenuto.
        func ignoreAll() { isUsed = true; used.formUnion(attributes.keys); children.forEach { $0.ignoreAll() } }

        /// La posizione sul foglio di Interface Builder, le barre e le misure con cui disegna le schermate, e gli elenchi vuoti di Xcode 7.
        func ignoreDesign() {
            for item in children {
                let isDesign = item.attributes["key"].map { ["canvasLocation", "customSize"].contains($0) || $0.hasPrefix("simulated") && $0.hasSuffix("Metrics") }
                    ?? (item.name == "animations" && item.children.isEmpty || item.name == "nil" && item.attributes["name"] == "viewControllers")
                if isDesign { item.ignoreAll() } else { item.ignoreDesign() }
            }
        }

        func all(_ name: String) -> [Element] { let found = children.filter { $0.name == name }; for item in found { item.isUsed = true }; return found }
        func first(_ name: String) -> Element? { let found = children.first { $0.name == name }; found?.isUsed = true; return found }
        /// Il figlio con `key="…"`, di qualunque tipo.
        func child(_ key: String) -> Element? { let found = children.first { $0.attributes["key"] == key }; found?.isUsed = true; _ = found?.key; return found }
        /// Il contenuto di un figlio senza attributi, come `<string>`.
        var string: String { isUsed = true; return text }

        /// Ciò che nessuno ha letto, qui e in ciò che è stato usato dentro.
        func forgotten(ignoring: Set<String>) -> [String] {
            attributes.keys.filter { !used.contains($0) && !ignoring.contains($0) }.sorted().map { "\($0) di \(name)" } + children.flatMap { $0.isUsed ? $0.forgotten(ignoring: ignoring) : ["\($0.name)\($0.attributes["key"].map { " \($0)" } ?? "") in \(name)"] }
        }
    }

    let root: Element

    init(_ data: Data) throws {
        let reader = Reader(), parser = XMLParser(data: data)
        parser.delegate = reader
        guard parser.parse(), let root = reader.root, root.name == "document" else { throw OnDeviceError("Il file non è un'interfaccia che si riesce a leggere.") }
        self.root = root
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var root: Element?
        private var stack: [Element] = []

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
            let element = Element(name, attributes, line: parser.lineNumber)
            if let parent = stack.last { parent.children.append(element); element.parent = parent } else { root = element }
            stack.append(element)
        }
        func parser(_ parser: XMLParser, foundCharacters string: String) { stack.last?.text += string }
        func parser(_ parser: XMLParser, foundCDATA data: Data) { stack.last?.text += String(decoding: data, as: UTF8.self) }
        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) { stack.removeLast() }
    }
}
