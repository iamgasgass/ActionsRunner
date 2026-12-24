import Foundation

/// Il codice Swift che sostituisce ciò che `actool` genera (`ImageResource`, `ColorResource`) e la ricerca dei colori per nome.
enum AssetSymbols {
    static let fileName = "GeneratedAssetSymbols.swift"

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

    /// - own: cataloghi del modulo, per i simboli generati.
    /// - all: cataloghi di tutta l'app, per la ricerca per nome: nell'app finale il bundle è uno solo.
    static func source(own: [AssetCatalog], all: [AssetCatalog], symbolExtensions: Bool) -> String? {
        let images = own.flatMap(\.images).map(\.name), colors = own.flatMap(\.colors).map(\.name)
        let table = all.flatMap(\.colors), templates = all.flatMap(\.images).filter(\.isTemplate).map(\.name)
        guard !(images.isEmpty && colors.isEmpty && table.isEmpty && templates.isEmpty) else { return nil }
        var out = "import Foundation\nimport SwiftUI\nimport UIKit\nimport DeveloperToolsSupport\n\n"
        if !images.isEmpty {
            out += "extension DeveloperToolsSupport.ImageResource {\n" + members(images, suffix: "Image", type: "DeveloperToolsSupport.ImageResource") + "}\n\n"
            if symbolExtensions { out += extensions(images, suffix: "Image", swiftUI: nil, uiKit: "UIImage") }
        }
        if !table.isEmpty { out += colorSupport(table) }
        if !colors.isEmpty {
            out += "extension ColorResource {\n" + members(colors, suffix: "Color", type: "ColorResource") + "}\n\n"
            if symbolExtensions { out += extensions(colors, suffix: "Color", swiftUI: "SwiftUI.Color", uiKit: "UIColor") }
        }
        if !templates.isEmpty { out += templateSupport(templates) }
        return out
    }

    // MARK: Simboli

    private indirect enum Tree { case leaf(String), folder([String: Tree]) }

    private static func members(_ names: [String], suffix: String, type: String) -> String {
        var tree: [String: Tree] = [:]
        for name in Set(names).sorted() { insert(name, name.split(separator: "/").map(String.init)[...], suffix: suffix, into: &tree) }
        return render(tree, indent: "    ", type: type)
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

    private static func render(_ tree: [String: Tree], indent: String, type: String) -> String {
        tree.sorted { $0.key < $1.key }.map { key, value in
            switch value {
            case .leaf(let name): "\(indent)static let \(escaped(key)) = \(type)(name: \(literal(name)), bundle: Bundle.main)\n"
            case .folder(let children): "\(indent)enum \(escaped(key)) {\n\(render(children, indent: indent + "    ", type: type))\(indent)}\n"
            }
        }.joined()
    }

    private static func extensions(_ names: [String], suffix: String, swiftUI: String?, uiKit: String) -> String {
        let symbols = Set(names.filter { !$0.contains("/") }.map { identifier($0, dropping: suffix) }).subtracting(reserved).sorted()
        guard !symbols.isEmpty else { return "" }
        func block(_ header: String, _ line: (String) -> String) -> String { "\(header) {\n" + symbols.map { "    " + line(escaped($0)) + "\n" }.joined() + "}\n\n" }
        var out = block("extension \(uiKit)") { "static var \($0): \(uiKit) { \(uiKit)(resource: .\($0)) }" }
        if let swiftUI {
            out += block("extension \(swiftUI)") { "static var \($0): \(swiftUI) { \(swiftUI)(.\($0)) }" }
            out += block("extension SwiftUI.ShapeStyle where Self == \(swiftUI)") { "static var \($0): \(swiftUI) { \(swiftUI)(.\($0)) }" }
        }
        return out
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

    // MARK: Colori e immagini "template"

    private static func colorSupport(_ colors: [AssetCatalog.Color]) -> String {
        var seen = Set<String>()
        let cases = colors.filter { seen.insert($0.name).inserted }.map { color in
            let dark = color.dark.map { ", dark: \(expression($0))" } ?? ""
            return "        case \(literal(color.name)): make(light: \(expression(color.light))\(dark))\n"
        }.joined()
        // `ColorResource` copre quello di sistema solo in questo modulo; gli init locali prevalgono su quelli importati.
        return """
        enum GeneratedAssetColors {
            static func color(named name: String) -> UIColor? {
                switch name {
        \(cases)        default: nil
                }
            }

            private static func make(light: UIColor, dark: UIColor? = nil) -> UIColor {
                guard let dark else { return light }
                return UIColor { $0.userInterfaceStyle == .dark ? dark : light }
            }

            private static func system(_ name: String) -> UIColor {
                let selector = NSSelectorFromString(name)
                guard UIColor.responds(to: selector) else { return .clear }
                return UIColor.perform(selector)?.takeUnretainedValue() as? UIColor ?? .clear
            }
        }

        struct ColorResource: Hashable, @unchecked Sendable {
            let name: String
            let bundle: Bundle
            init(name: String, bundle: Bundle) { self.name = name; self.bundle = bundle }
        }

        extension SwiftUI.Color {
            init(_ name: String, bundle: Bundle? = nil) {
                if let color = GeneratedAssetColors.color(named: name) { self.init(uiColor: color) } else {
                    self.init(DeveloperToolsSupport.ColorResource(name: name, bundle: bundle ?? .main))
                }
            }
            init(_ resource: ColorResource) { self.init(resource.name, bundle: resource.bundle) }
        }

        extension UIColor {
            @nonobjc convenience init?(named name: String) { self.init(named: name, in: nil, compatibleWith: nil) }
            @nonobjc convenience init?(named name: String, in bundle: Bundle?, compatibleWith traits: UITraitCollection?) {
                guard let color = GeneratedAssetColors.color(named: name) else { return nil }
                self.init { color.resolvedColor(with: $0) }
            }
            @nonobjc convenience init(resource: ColorResource) {
                let color = GeneratedAssetColors.color(named: resource.name) ?? .clear
                self.init { color.resolvedColor(with: $0) }
            }
        }


        """
    }

    private static func expression(_ value: AssetCatalog.Color.Value) -> String {
        switch value {
        case .system(let name): return "system(\(literal(name)))"
        case .rgb(let red, let green, let blue, let alpha, let displayP3):
            func text(_ value: Double) -> String { String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), value) }
            return "UIColor(\(displayP3 ? "displayP3Red" : "red"): \(text(red)), green: \(text(green)), blue: \(text(blue)), alpha: \(text(alpha)))"
        }
    }

    private static func templateSupport(_ names: [String]) -> String {
        """
        extension SwiftUI.Image {
            private static let generatedTemplates: Set<String> = [\(Set(names).sorted().map(literal).joined(separator: ", "))]

            init(_ name: String, bundle: Bundle? = nil) {
                self.init(name, bundle: bundle, label: Text(name))
                if Self.generatedTemplates.contains(name) { self = self.renderingMode(.template) }
            }
        }

        """
    }
}
