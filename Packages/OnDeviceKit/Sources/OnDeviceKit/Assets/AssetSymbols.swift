import Foundation

/// Il codice Swift che sostituisce ciò che `actool` genera (`ImageResource`, `ColorResource`) e la ricerca dei colori per nome.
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

    /// - own: cataloghi del modulo, per i simboli generati.
    /// - all: cataloghi di tutta l'app, per la ricerca per nome: nell'app finale il bundle è uno solo.
    /// - bundle: l'espressione del bundle in cui finiscono le risorse.
    /// - accent: il colore d'accento globale. - isApp: il modulo contiene il punto di avvio dell'app.
    static func source(own: [AssetCatalog], all: [AssetCatalog], symbolExtensions: Bool, accent: String? = nil, isApp: Bool = false, bundle: String = mainBundle) -> String? {
        let images = own.flatMap(\.images).map(\.name), colors = own.flatMap(\.colors).map(\.name)
        let table = all.flatMap(\.colors), everyImage = all.flatMap(\.images)
        let templates = everyImage.filter(\.isTemplate).map(\.name), dark = everyImage.filter(\.hasDarkVariant).map(\.name)
        guard !(images.isEmpty && colors.isEmpty && table.isEmpty && templates.isEmpty && dark.isEmpty) else { return nil }
        var out = "import Foundation\nimport SwiftUI\nimport UIKit\nimport DeveloperToolsSupport\n\n"
        if !images.isEmpty {
            out += "nonisolated extension DeveloperToolsSupport.ImageResource {\n" + members(images, suffix: "Image", type: "DeveloperToolsSupport.ImageResource", bundle: bundle) + "}\n\n"
            if symbolExtensions { out += extensions(images, suffix: "Image", swiftUI: nil, uiKit: "UIImage", dark: Set(dark)) }
        }
        if !table.isEmpty { out += colorSupport(table, bundle: bundle) }
        if !colors.isEmpty {
            out += "nonisolated extension ColorResource {\n" + members(colors, suffix: "Color", type: "ColorResource", bundle: bundle) + "}\n\n"
            if symbolExtensions { out += extensions(colors, suffix: "Color", swiftUI: "SwiftUI.Color", uiKit: "UIColor") }
        }
        if !templates.isEmpty || !dark.isEmpty { out += imageSupport(templates: templates, dark: dark, bundle: bundle) }
        if let accent, table.contains(where: { $0.name == accent }) { out += accentSupport(accent, isApp: isApp) }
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

    private static func extensions(_ names: [String], suffix: String, swiftUI: String?, uiKit: String, dark: Set<String> = []) -> String {
        let plain = names.filter { !$0.contains("/") }
        let symbols = Set(plain.map { identifier($0, dropping: suffix) }).subtracting(reserved).sorted()
        let darkSymbols = Dictionary(plain.filter(dark.contains).map { (escaped(identifier($0, dropping: suffix)), $0) }) { first, _ in first }
        guard !symbols.isEmpty else { return "" }
        func block(_ header: String, _ line: (String) -> String) -> String { "\(header) {\n" + symbols.map { "    " + line(escaped($0)) + "\n" }.joined() + "}\n\n" }
        var out = block("nonisolated extension \(uiKit)") { symbol in
            let fixed = "\(uiKit)(resource: .\(symbol))"
            return "static var \(symbol): \(uiKit) { \(darkSymbols[symbol].map { "GeneratedAssetImages.adaptive(\(literal($0))) ?? " } ?? "")\(fixed) }"
        }
        if let swiftUI {
            out += block("nonisolated extension \(swiftUI)") { "static var \($0): \(swiftUI) { \(swiftUI)(.\($0)) }" }
            out += block("nonisolated extension SwiftUI.ShapeStyle where Self == \(swiftUI)") { "static var \($0): \(swiftUI) { \(swiftUI)(.\($0)) }" }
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

    private static func colorSupport(_ colors: [AssetCatalog.Color], bundle: String) -> String {
        let isOwn = condition(bundle)
        var seen = Set<String>()
        let cases = colors.filter { seen.insert($0.name).inserted }.map { color in
            let dark = color.dark.map { ", dark: \(expression($0))" } ?? ""
            return "        case \(literal(color.name)): make(light: \(expression(color.light))\(dark))\n"
        }.joined()
        // `ColorResource` copre quello di sistema solo in questo modulo; gli init locali prevalgono su quelli importati.
        return """
        nonisolated enum GeneratedAssetColors {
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

        nonisolated struct ColorResource: Hashable, @unchecked Sendable {
            let name: String
            let bundle: Bundle
            init(name: String, bundle: Bundle) { self.name = name; self.bundle = bundle }
        }

        nonisolated extension SwiftUI.Color {
            init(_ name: String, bundle: Bundle? = nil) {
                if \(isOwn)let color = GeneratedAssetColors.color(named: name) { self.init(uiColor: color) } else {
                    self.init(DeveloperToolsSupport.ColorResource(name: name, bundle: bundle ?? .main))
                }
            }
            init(_ resource: ColorResource) { self.init(resource.name, bundle: resource.bundle) }
        }

        nonisolated extension UIColor {
            @nonobjc convenience init?(named name: String) { self.init(named: name, in: nil, compatibleWith: nil) }
            @nonobjc convenience init?(named name: String, in bundle: Bundle?, compatibleWith traits: UITraitCollection?) {
                guard \(isOwn)let color = GeneratedAssetColors.color(named: name) else { return nil }
                self.init { color.resolvedColor(with: $0) }
            }
            @nonobjc convenience init(resource: ColorResource) {
                let color = GeneratedAssetColors.color(named: resource.name) ?? .clear
                self.init { color.resolvedColor(with: $0) }
            }
        }


        """
    }

    /// In un pacchetto valgono solo le richieste per il suo bundle: le altre riguardano l'app.
    private static func condition(_ bundle: String) -> String { bundle == mainBundle ? "" : "(bundle ?? .main) == \(bundle), " }

    private static func expression(_ value: AssetCatalog.Color.Value) -> String {
        switch value {
        case .system(let name): return "system(\(literal(name)))"
        case .rgb(let red, let green, let blue, let alpha, let displayP3):
            func text(_ value: Double) -> String { String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), value) }
            return "UIColor(\(displayP3 ? "displayP3Red" : "red"): \(text(red)), green: \(text(green)), blue: \(text(blue)), alpha: \(text(alpha)))"
        }
    }

    /// Le immagini "template" e quelle con una variante per l'aspetto scuro, che `actool` registrerebbe nel catalogo.
    private static func imageSupport(templates: [String], dark: [String], bundle: String) -> String {
        let isOwn = condition(bundle)
        func set(_ names: [String]) -> String { "[" + Set(names).sorted().map(literal).joined(separator: ", ") + "]" }
        return """
        nonisolated enum GeneratedAssetImages {
            static let templates: Set<String> = \(set(templates))
            static let dark: Set<String> = \(set(dark))
            /// `ImageResource` non espone il nome.
            static let names: [DeveloperToolsSupport.ImageResource: String] = Dictionary(
                templates.union(dark).map { (DeveloperToolsSupport.ImageResource(name: $0, bundle: \(bundle)), $0) }, uniquingKeysWith: { first, _ in first })

            static func adaptive(_ name: String) -> UIImage? {
                guard dark.contains(name), let light = UIImage(named: name, in: \(bundle), with: nil), let night = UIImage(named: name + "\(AssetRenderer.darkSuffix)", in: \(bundle), with: nil) else { return nil }
                let asset = UIImageAsset()
                asset.register(light, with: UITraitCollection(userInterfaceStyle: .light))
                asset.register(night, with: UITraitCollection(userInterfaceStyle: .dark))
                return asset.image(with: UITraitCollection(userInterfaceStyle: .light))
            }
        }

        nonisolated extension SwiftUI.Image {
            init(_ name: String, bundle: Bundle? = nil) {
                if \(isOwn)let image = GeneratedAssetImages.adaptive(name) { self.init(uiImage: image) } else { self.init(name, bundle: bundle, label: Text(name)) }
                if \(isOwn)GeneratedAssetImages.templates.contains(name) { self = self.renderingMode(.template) }
            }
            init(decorative name: String, bundle: Bundle? = nil) {
                if \(isOwn)let image = GeneratedAssetImages.adaptive(name) { self.init(uiImage: image) } else { self.init(name, bundle: bundle, label: Text(verbatim: "")) }
                if \(isOwn)GeneratedAssetImages.templates.contains(name) { self = self.renderingMode(.template) }
            }
            init(_ resource: DeveloperToolsSupport.ImageResource) {
                if let name = GeneratedAssetImages.names[resource] { self.init(name, bundle: \(bundle)) } else { self.init(uiImage: UIImage(resource: resource)) }
            }
        }


        """
    }

    /// `Color.accentColor` e, nel modulo dell'app, la tinta delle finestre, che iOS leggerebbe da `Assets.car`.
    private static func accentSupport(_ name: String, isApp: Bool) -> String {
        let color = """
        nonisolated extension SwiftUI.Color {
            static var accentColor: SwiftUI.Color { SwiftUI.Color(\(literal(name))) }
        }


        """
        guard isApp else { return color }
        // Il `main` di questo modulo prevale su quello importato, che resta raggiungibile indicando il modulo.
        func start(_ type: String, _ module: String) -> String {
            """
            extension \(module).\(type) {
                @MainActor static func main() {
                    GeneratedAccent.install()
                    Self.\(module)::main()
                }
            }


            """
        }
        return color + """
        @MainActor enum GeneratedAccent {
            static func install() {
                _ = NotificationCenter.default.addObserver(forName: UIWindow.didBecomeVisibleNotification, object: nil, queue: nil) { note in
                    let window = note.object as? UIWindow
                    MainActor.assumeIsolated {
                        // Una tinta scelta dall'app ha la precedenza.
                        guard let window, window.tintColor == UIColor.tintColor || window.tintColor == UIColor.systemBlue else { return }
                        window.tintColor = UIColor(named: \(literal(name)))
                    }
                }
            }
        }


        """ + start("App", "SwiftUI") + start("UIApplicationDelegate", "UIKit")
    }
}
