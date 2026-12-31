import Foundation

/// I simboli Swift dei cataloghi (`ImageResource`, `ColorResource`), come quelli che genera Xcode.
enum AssetSymbols {
    static let fileName = "GeneratedAssetSymbols.swift"
    static let mainBundle = "Bundle.main"

    /// Nomi già presenti in `Color`/`UIColor`: Xcode non genera estensioni che li coprirebbero.
    private static let reserved: Set<String> = [
        "red", "orange", "yellow", "green", "mint", "teal", "cyan", "blue", "indigo", "purple", "pink", "brown", "white", "gray", "black", "clear",
        "primary", "secondary", "accentColor", "tertiary", "quaternary", "tint", "background", "foreground", "selection", "separator", "link",
        "placeholder", "fill", "windowBackground", "magenta", "darkGray", "lightGray", "label", "darkText", "lightText",
    ]
    private static let keywords: Set<String> = [
        "associatedtype", "class", "deinit", "enum", "extension", "fileprivate", "func", "import", "init", "inout", "internal", "let", "open", "operator",
        "private", "protocol", "public", "rethrows", "static", "struct", "subscript", "typealias", "var", "break", "case", "continue", "default", "defer",
        "do", "else", "fallthrough", "for", "guard", "if", "in", "repeat", "return", "switch", "where", "while", "as", "catch", "false", "is", "nil",
        "super", "self", "throw", "throws", "true", "try",
    ]

    /// - catalogs: quelli del modulo. - bundle: l'espressione del bundle in cui finiscono le risorse.
    static func source(_ catalogs: [AssetCatalog], symbolExtensions: Bool, bundle: String = mainBundle) -> String? {
        let images = catalogs.flatMap(\.images).map(\.name), colors = catalogs.flatMap(\.colors).map(\.name)
        guard !(images.isEmpty && colors.isEmpty) else { return nil }
        var out = "import Foundation\nimport SwiftUI\nimport UIKit\nimport DeveloperToolsSupport\n\n"
        for (names, suffix) in [(images, "Image"), (colors, "Color")] where !names.isEmpty {
            let type = "DeveloperToolsSupport.\(suffix)Resource"
            out += "nonisolated extension \(type) {\n" + members(names, suffix: suffix, type: type, bundle: bundle) + "}\n\n"
            if symbolExtensions { out += extensions(names, suffix: suffix) }
        }
        return out
    }

    // MARK: Simboli

    private indirect enum Tree { case leaf(String), folder([String: Tree]) }

    private static func members(_ names: [String], suffix: String, type: String, bundle: String) -> String {
        var tree: [String: Tree] = [:]
        for name in Set(names).sorted() { insert(name, name.split(separator: "/").map(String.init)[...], suffix: suffix, into: &tree) }
        return render(tree, indent: "    ", type: type, bundle: bundle)
    }

    private static func insert(_ name: String, _ path: ArraySlice<String>, suffix: String, into tree: inout [String: Tree]) {
        guard let first = path.first else { return }
        if path.count == 1 {
            let full = identifier(first), short = identifier(first, dropping: suffix)
            tree[short] = tree[short] ?? .leaf(name)
            // Anche il nome intero, che le versioni di Xcode non trattano tutte allo stesso modo.
            tree[full] = tree[full] ?? .leaf(name)
            return
        }
        let key = capitalized(identifier(first))
        var children: [String: Tree] = [:]
        if case .folder(let existing)? = tree[key] { children = existing }
        insert(name, path.dropFirst(), suffix: suffix, into: &children)
        tree[key] = .folder(children)
    }

    private static func render(_ tree: [String: Tree], indent: String, type: String, bundle: String) -> String {
        tree.sorted { $0.key < $1.key }.map { key, value in
            switch value {
            case .leaf(let name): "\(indent)static let \(escaped(key)) = \(type)(name: \(literal(name)), bundle: \(bundle))\n"
            case .folder(let children): "\(indent)enum \(escaped(key)) {\n\(render(children, indent: indent + "    ", type: type, bundle: bundle))\(indent)}\n"
            }
        }.joined()
    }

    /// Le scorciatoie `UIImage.nome`, `UIColor.nome` e `Color.nome`.
    private static func extensions(_ names: [String], suffix: String) -> String {
        let symbols = Set(names.filter { !$0.contains("/") }.map { identifier($0, dropping: suffix) }).subtracting(reserved).sorted().map(escaped)
        guard !symbols.isEmpty else { return "" }
        func block(_ header: String, _ type: String, label: String = "") -> String {
            "nonisolated extension \(header) {\n" + symbols.map { "    static var \($0): \(type) { \(type)(\(label).\($0)) }\n" }.joined() + "}\n\n"
        }
        let native = block("UI\(suffix)", "UI\(suffix)", label: "resource: ")
        return suffix == "Image" ? native : native + block("SwiftUI.Color", "SwiftUI.Color") + block("SwiftUI.ShapeStyle where Self == SwiftUI.Color", "SwiftUI.Color")
    }

    /// "sfondo-Scuro 2" → `sfondoScuro2`, "URLIcon" → `urlIcon`; `dropping` toglie il suffisso di tipo come fa Xcode.
    static func identifier(_ name: String, dropping suffix: String? = nil) -> String {
        let words = name.split { !($0.isLetter || $0.isNumber || $0 == "_") }.map(String.init)
        var text = (words.first ?? "") + words.dropFirst().map(capitalized).joined()
        if let suffix, text.count > suffix.count, text.hasSuffix(suffix) { text.removeLast(suffix.count) }
        // Minuscola la sequenza iniziale di maiuscole, tranne l'ultima se apre una nuova parola.
        let letters = Array(text)
        let run = letters.prefix { $0.isUppercase }.count
        let lowered = run <= 1 || run == letters.count ? run : (letters[run].isLowercase ? run - 1 : run)
        text = String(letters.prefix(lowered)).lowercased() + String(letters.dropFirst(lowered))
        if text.first?.isNumber ?? true { text = "_" + text }
        return text
    }

    private static func capitalized(_ text: String) -> String { text.prefix(1).uppercased() + text.dropFirst() }
    private static func escaped(_ name: String) -> String { keywords.contains(name) ? "`\(name)`" : name }

    static func literal(_ text: String) -> String {
        "\"" + text.unicodeScalars.map { scalar in
            switch scalar {
            case "\"", "\\": "\\\(scalar)"
            case _ where scalar.value < 0x20 || scalar.value == 0x7F: "\\u{\(String(scalar.value, radix: 16))}"
            default: String(scalar)
            }
        }.joined() + "\""
    }
}
