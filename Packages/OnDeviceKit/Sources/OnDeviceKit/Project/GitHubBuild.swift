import Foundation

/// Che cosa compila il progetto su GitHub: lo stesso progetto, la stessa app e le stesse impostazioni si usano qui se non si sceglie altro.
public struct GitHubBuild: Equatable, Sendable {
    public var source: AppProject.Source
    /// L'app indicata dallo scheme, se si riesce a leggerlo.
    public var target: String?
    public var configuration: String?
    /// Impostazioni scritte nel comando (`MARKETING_VERSION=2.0`), che prevalgono su quelle del progetto.
    var settings: [String: String] = [:]
}

/// Un comando `xcodebuild` con i valori già sostituiti.
struct XcodeCommand: Equatable {
    var project: String?
    var workspace: String?
    var scheme: String?
    var target: String?
    var configuration: String?
    var xcconfig: String?
    var settings: [String: String] = [:]
    var isArchiving = false
    /// La cartella in cui si esegue, relativa al progetto.
    var folder = ""

    /// - words: gli argomenti. Quelli che contengono `unknown` dipendono da qualcosa che qui non si può sapere.
    init(_ words: [String], folder: String) {
        self.folder = folder
        var rest = words[...]
        while let word = rest.popFirst() {
            func next() -> String? { rest.popFirst().flatMap { $0.isEmpty || $0.contains(ShellText.unknown) ? nil : $0 } }
            switch word {
            case "-project": project = next()
            case "-workspace": workspace = next()
            case "-scheme": scheme = next()
            case "-target": target = next()
            case "-configuration": configuration = next()
            case "-xcconfig": xcconfig = next()
            case "archive": isArchiving = true
            default:
                guard !word.hasPrefix("-"), !word.contains(ShellText.unknown), let equals = word.firstIndex(of: "="), word[..<equals].range(of: #"\A[A-Z][A-Z0-9_]*(\[[^\]]*\])?\z"#, options: .regularExpression) != nil else { continue }
                let name = String(word[..<equals])
                // La firma e le cartelle dei prodotti riguardano il Mac.
                if !Self.onlyForMac.contains(where: name.hasPrefix) { settings[name] = String(word[word.index(after: equals)...]) }
            }
        }
    }

    private static let onlyForMac = ["CODE_SIGN", "DEVELOPMENT_TEAM", "PROVISIONING", "AD_HOC", "EXPANDED_", "OTHER_CODE_SIGN", "SYMROOT", "OBJROOT", "DSTROOT", "BUILD_DIR", "BUILD_ROOT", "CONFIGURATION_BUILD_DIR",
                                     "ARCHS", "VALID_ARCHS", "ONLY_ACTIVE_ARCH", "EXCLUDED_ARCHS", "SDKROOT", "COMPILER_INDEX", "DEBUG_INFORMATION_FORMAT", "SKIP_INSTALL", "SWIFT_TREAT", "GCC_TREAT"]
}

/// Quel tanto della shell che serve a leggere un comando: variabili, elenchi, condizioni e virgolette. Ciò che dipende dall'esecuzione resta ignoto.
struct ShellText {
    /// Segna un valore che si conosce solo su GitHub.
    static let unknown = "\u{1}"
    private(set) var variables: [String: String]
    /// La versione dell'SDK con cui si compila: risponde a chi prova se contiene un'API.
    var sdkVersion: String?
    private var lists: [String: [String]] = [:]
    /// Gli `if` aperti: se il ramo attuale si esegue (nil: non si sa) e se uno precedente è già stato eseguito.
    private var branches: [(runs: Bool?, done: Bool?)] = []
    private var loops = 0
    /// La versione richiesta dall'ultimo sorgente di prova scritto dallo script.
    private var probed: String?

    init(_ variables: [String: String], sdkVersion: String? = nil) { self.variables = variables; self.sdkVersion = sdkVersion }

    /// Falso se queste righe di sicuro non si eseguono; nil se dipende.
    private var runs: Bool? { branches.contains { $0.runs == false } ? false : loops > 0 || branches.contains { $0.runs == nil } ? nil : true }

    /// I comandi del testo, divisi in parole, con gli assegnamenti applicati man mano.
    mutating func commands(in text: String, isMakefile: Bool = false) -> [[String]] {
        var commands: [[String]] = []
        for statement in Self.statements(text, isMakefile: isMakefile) { run(statement, isMakefile: isMakefile, into: &commands) }
        return commands
    }

    private mutating func run(_ statement: String, isMakefile: Bool, into commands: inout [[String]]) {
        var line = statement
        func take(_ word: String) -> Bool {
            guard line.hasPrefix(word), line.dropFirst(word.count).first.map(\.isWhitespace) ?? true else { return false }
            line = line.dropFirst(word.count).trimmingCharacters(in: .whitespaces)
            return true
        }
        if isMakefile { while let first = line.first, "@-+".contains(first), line.dropFirst().first?.isLetter == true { line.removeFirst() } } else {
            if take("if") { let holds = runs == false ? false : test(line); branches.append((holds, holds)); return }
            if take("elif") {
                guard let last = branches.popLast() else { return }
                let holds = last.done == true ? false : runs == false ? false : last.done == nil ? nil : test(line)
                branches.append((holds, last.done == true || holds == true ? true : holds == nil || last.done == nil ? nil : false))
                return
            }
            if take("else") { if let last = branches.popLast() { branches.append((last.done.map(!), true)) } }
            if take("fi") { _ = branches.popLast(); return }
            if take("for") || take("while") || take("until") || take("case") { loops += 1; return }
            if line == "done" || line == "esac" || line.hasPrefix("done ") { loops = max(0, loops - 1); return }
            _ = take("then") || take("do") || take("{")
        }
        guard !line.isEmpty, runs != false else { return }
        // `[ condizione ] && NOME=valore`
        let parts = Self.split(line) { $0.hasPrefix("&&") || $0.hasPrefix("||") ? 2 : 0 }
        var holds: Bool? = true
        for (index, part) in parts.enumerated() {
            let text = part.text.trimmingCharacters(in: .whitespaces)
            if index > 0 { if part.separator == "&&", holds == false { continue }; if part.separator == "||", holds == true { continue } }
            let isSure = index == 0 || holds != nil
            if assign(text, isMakefile: isMakefile, isSure: isSure) { holds = true; continue }
            if text.hasPrefix("[") { holds = test(text); continue }
            for piece in Self.split(text, by: { "|&<>".contains($0.first!) ? 1 : 0 }) {
                let words = words(piece.text)
                if !words.isEmpty { commands.append(words) }
            }
            if let version = Self.newestVersion(in: text) { probed = version }
            // Di un comando vero si considera che riesca: `make || exit 1`.
            holds = true
        }
    }

    /// Applica un assegnamento; falso se la riga non lo è.
    private mutating func assign(_ line: String, isMakefile: Bool, isSure: Bool) -> Bool {
        if let match = line.firstMatch(#"\Aecho\s+(["']?[A-Za-z_][A-Za-z0-9_]*=.*?)\s*>>\s*"?\$\{?GITHUB_ENV"#), let word = words(match[1]).first, let equals = word.firstIndex(of: "=") {
            set(String(word[..<equals]), String(word[word.index(after: equals)...]), isSure: isSure)
            return true
        }
        guard let match = line.firstMatch(isMakefile ? #"\A(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*([:?+]?=)\s*(.*)\z"# : #"(?s)\A(?:export\s+|local\s+|readonly\s+|declare\s+|typeset\s+)?([A-Za-z_][A-Za-z0-9_]*)(\+?=)(.*)\z"#) else { return false }
        let name = match[1], value = match[3]
        if !isMakefile, value.hasPrefix("("), value.hasSuffix(")") {
            let items = words(String(value.dropFirst().dropLast()))
            lists[name] = runs == true && isSure ? (match[2] == "+=" ? lists[name] ?? [] : []) + items : (lists[name] ?? []) + items.filter { !$0.contains("=") }
            return true
        }
        if isMakefile {
            if match[2] != "?=" || variables[name] == nil { set(name, expand(value), isSure: isSure) }
            return true
        }
        let words = words(value)
        // `NOME=valore comando`: vale solo per quel comando.
        guard words.count <= 1 else { return false }
        set(name, (match[2] == "+=" ? variables[name] ?? "" : "") + (words.first ?? ""), isSure: isSure)
        return true
    }

    private mutating func set(_ name: String, _ value: String, isSure: Bool) { variables[name] = runs == true && isSure || variables[name] == value ? value : Self.unknown }

    /// L'esito di una condizione, quando si può sapere.
    private func test(_ text: String) -> Bool? {
        var text = text.trimmingCharacters(in: .whitespaces), negated = false
        while text.hasPrefix("! ") { negated.toggle(); text = text.dropFirst(2).trimmingCharacters(in: .whitespaces) }
        func answer(_ value: Bool?) -> Bool? { value.map { $0 != negated } }
        // La prova se l'SDK contiene un'API recente: si compila un sorgente di una riga.
        if text.contains("swiftc"), text.contains("-typecheck") {
            guard let sdkVersion, let probed else { return nil }
            return answer(sdkVersion.compare(probed, options: .numeric) != .orderedAscending)
        }
        guard text.hasPrefix("["), !text.contains("&&"), !text.contains("||") else { return nil }
        var words = words(text)
        words.removeAll { ["[", "[[", "]", "]]"].contains($0) }
        if words.first == "!" { negated.toggle(); words.removeFirst() }
        guard !words.contains(where: { $0.contains(Self.unknown) }) else { return nil }
        switch words.count {
        case 2 where words[0] == "-n": return answer(!words[1].isEmpty)
        case 2 where words[0] == "-z": return answer(words[1].isEmpty)
        case 3 where ["=", "=="].contains(words[1]) && !words[2].contains("*"): return answer(words[0] == words[2])
        case 3 where words[1] == "!=" && !words[2].contains("*"): return answer(words[0] != words[2])
        default: return nil
        }
    }

    private static func newestVersion(in text: String) -> String? {
        let versions = text.components(separatedBy: "@available(iOS ").dropFirst().map { String($0.prefix { $0.isNumber || $0 == "." }) }.filter { !$0.isEmpty }
        return versions.max { $0.compare($1, options: .numeric) == .orderedAscending }
    }

    // MARK: Divisione

    /// Le istruzioni: righe intere, con quelle continuate e gli elenchi su più righe; senza commenti e testi incorporati.
    private static func statements(_ text: String, isMakefile: Bool) -> [String] {
        var joined = text.replacingOccurrences(of: #"\\\r?\n"#, with: " ", options: .regularExpression)
        if isMakefile {
            joined = joined.replacingOccurrences(of: #"\$\(([A-Za-z_][A-Za-z0-9_]*)\)"#, with: "\\${$1}", options: .regularExpression).replacingOccurrences(of: "$$", with: "$")
            return joined.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("#") }
        }
        // I testi `<<EOF … EOF` non sono comandi.
        var lines: [Substring] = [], end: String?
        for line in joined.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            if let mark = end { if line.trimmingCharacters(in: .whitespaces) == mark { end = nil }; continue }
            if let match = String(line).firstMatch(#"(?<!<)<<-?\s*["'\\]?([A-Za-z_][A-Za-z0-9_]*)"#) { end = match[1] }
            lines.append(line)
        }
        return split(lines.joined(separator: "\n"), comments: true) { $0.first == "\n" || $0.first == ";" ? 1 : 0 }.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    /// Divide fuori da virgolette e parentesi. `at` dice quanto è lungo il separatore che comincia lì.
    private static func split(_ text: String, comments: Bool = false, by at: (Substring) -> Int) -> [(separator: String, text: String)] {
        var out: [(separator: String, text: String)] = [("", "")], quote: Character?, depth = 0, index = text.startIndex, previous: Character = "\n"
        while index < text.endIndex {
            let c = text[index], next = text.index(after: index)
            defer { previous = c }
            if let open = quote {
                if c == "\\", open == "\"", next < text.endIndex { out[out.count - 1].text += String([c, text[next]]); index = text.index(after: next); continue }
                if c == open { quote = nil }
            } else if c == "\\", next < text.endIndex { out[out.count - 1].text += String([c, text[next]]); index = text.index(after: next); continue } else {
                if comments, c == "#", previous.isWhitespace || previous == ";" { index = text[index...].firstIndex(of: "\n") ?? text.endIndex; continue }
                if c == "\"" || c == "'" { quote = c } else if c == "(" { depth += 1 } else if c == ")" { depth = max(0, depth - 1) }
                if depth == 0 {
                    let length = at(text[index...].prefix(2))
                    if length > 0 { let end = text.index(index, offsetBy: length, limitedBy: text.endIndex) ?? text.endIndex; out.append((String(text[index..<end]), "")); index = end; continue }
                }
            }
            out[out.count - 1].text.append(c)
            index = next
        }
        return out
    }

    // MARK: Parole

    private func words(_ text: String) -> [String] {
        var words: [String] = [], current = "", started = false, rest = Substring(text)
        func end() { if started || !current.isEmpty { words.append(current) }; current = ""; started = false }
        while let c = rest.first {
            switch c {
            case "'":
                let body = rest.dropFirst().prefix { $0 != "'" }
                current += body; started = true; rest = rest.dropFirst(body.count + 2)
            case "\"":
                rest = rest.dropFirst(); started = true
                while let c = rest.first, c != "\"" {
                    if c == "\\" { rest = rest.dropFirst(); if let next = rest.popFirst() { current += "\"\\$`".contains(next) ? String(next) : "\\\(next)" }; continue }
                    guard c == "$" || c == "`" else { current.append(c); rest = rest.dropFirst(); continue }
                    if let match = String(rest).firstMatch(#"\A\$\{([A-Za-z_][A-Za-z0-9_]*)\[[@*]\]\}"#) {
                        if let list = lists[match[1]] { words += list } else { current += Self.unknown }
                        rest = rest.dropFirst(match[0].count)
                        if current.isEmpty { started = false }
                        continue
                    }
                    current += value(&rest)
                }
                rest = rest.dropFirst()
            case "\\":
                rest = rest.dropFirst()
                if let next = rest.popFirst() { current.append(next); started = true }
            case "$", "`":
                let value = value(&rest), pieces = value.split(whereSeparator: \.isWhitespace).map(String.init)
                // Fuori dalle virgolette un valore con spazi vale più parole.
                if pieces.count > 1 { current += pieces[0]; end(); words += pieces.dropFirst().dropLast(); current = pieces.last! } else { current += value }
            case _ where c.isWhitespace: end(); rest = rest.dropFirst()
            default: current.append(c); rest = rest.dropFirst()
            }
        }
        end()
        return words
    }

    private func expand(_ text: String) -> String {
        var out = "", rest = Substring(text)
        while let c = rest.first { if c == "$" || c == "`" { out += value(&rest) } else { out.append(c); rest = rest.dropFirst() } }
        return out
    }

    /// `$NOME`, `${NOME}` e `${NOME:-valore}`; di `$(comando)` non si conosce il risultato.
    private func value(_ rest: inout Substring) -> String {
        if let match = String(rest).firstMatch(#"\A\$(?:([A-Za-z_][A-Za-z0-9_]*)|\{([A-Za-z_][A-Za-z0-9_]*)(?::?[-=]([^}]*))?\})"#) {
            rest = rest.dropFirst(match[0].count)
            let value = variables[match[1].isEmpty ? match[2] : match[1]], other = match[3]
            return value.map { $0.isEmpty && !other.isEmpty ? expand(other) : $0 } ?? (other.isEmpty ? Self.unknown : expand(other))
        }
        if rest.hasPrefix("$(") || rest.hasPrefix("${") {
            var depth = 0
            while let c = rest.popFirst() { if "({".contains(c) { depth += 1 } else if ")}".contains(c) { depth -= 1; if depth == 0 { break } } }
        } else if rest.first == "`" { rest = rest.dropFirst().drop { $0 != "`" }.dropFirst() } else { rest = rest.dropFirst(rest.count > 1 && !rest.dropFirst().first!.isWhitespace ? 2 : 1) }
        return Self.unknown
    }
}

private extension String {
    /// I gruppi della prima corrispondenza; un gruppo assente è vuoto.
    func firstMatch(_ pattern: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern), let match = regex.firstMatch(in: self, range: NSRange(startIndex..., in: self)) else { return nil }
        return (0..<match.numberOfRanges).map { Range(match.range(at: $0), in: self).map { String(self[$0]) } ?? "" }
    }
}

// MARK: Dal comando al progetto

struct GitHubBuildFinder {
    let root: URL
    let candidates: [AppProject.Source]
    let parse: ProjectLoader.YAMLParser

    func find(_ command: XcodeCommand) -> GitHubBuild? {
        let projects = projects(command)
        guard let first = projects.first else { return nil }
        let wanted = command.scheme ?? command.target
        var folders = [command.workspace.map { place($0, command) }].compactMap { $0 }
        folders += projects.compactMap { if case .xcodeProject(let path) = $0 { path } else { nil } }
        let scheme = wanted.flatMap { name in folders.lazy.compactMap { Scheme(root.appendingPathComponent($0).appendingPathComponent("xcshareddata/xcschemes/\(name).xcscheme")) }.first }
        // Uno scheme può indicare un'app di un altro progetto del workspace.
        var source = first, target = command.target
        if let scheme, let app = scheme.app {
            target = app.target
            source = projects.first { if case .xcodeProject(let path) = $0 { (path as NSString).lastPathComponent == (app.project as NSString).lastPathComponent } else { false } } ?? first
        } else if let name = command.scheme {
            let found = projects.lazy.compactMap { project in generated(project, scheme: name).map { (project, $0) } }.first
            target = found?.1 ?? name
            if let found { source = found.0 }
        }
        let configuration = command.configuration ?? (command.isArchiving ? scheme?.archive ?? "Release" : command.scheme == nil ? "Release" : scheme?.run ?? "Debug")
        var settings = command.settings
        if let path = command.xcconfig { settings = BuildSettings.xcconfig(at: root.appendingPathComponent(place(path, command)).standardizedFileURL, root: root).merging(settings) { $1 } }
        return GitHubBuild(source: source, target: target, configuration: configuration, settings: settings)
    }

    /// Un percorso del comando, relativo alla radice del progetto.
    private func place(_ path: String, _ command: XcodeCommand) -> String {
        func inside(_ folder: String) -> String {
            let url = root.appendingPathComponent(folder).appendingPathComponent(path).standardizedFileURL
            return ProjectPaths.isInside(url, root: root) ? ProjectPaths.relative(url, to: root) : path
        }
        let first = inside(command.folder)
        return FileManager.default.fileExists(atPath: root.appendingPathComponent(first).path) || command.folder.isEmpty ? first : inside("")
    }

    /// I progetti indicati dal comando, dal più probabile.
    private func projects(_ command: XcodeCommand) -> [AppProject.Source] {
        func folder(_ path: String) -> String { (path as NSString).deletingLastPathComponent }
        func named(_ path: String) -> [AppProject.Source] {
            if candidates.contains(.xcodeProject(path)) { return [.xcodeProject(path)] }
            // Il progetto si genera: conta il file da cui nasce.
            let specs = candidates.filter { if case .xcodeGen = $0 { true } else { false } }
            return specs.filter { if case .xcodeGen(let spec) = $0 { folder(spec) == folder(path) } else { false } } + specs
        }
        if let workspace = command.workspace {
            let path = place(workspace, command)
            var found: [AppProject.Source] = []
            if let text = try? String(contentsOf: root.appendingPathComponent(path).appendingPathComponent("contents.xcworkspacedata"), encoding: .utf8) {
                for location in Scheme.values("location", in: text) where location.hasSuffix(".xcodeproj") {
                    let relative = location.split(separator: ":", maxSplits: 1).last.map(String.init) ?? location
                    let url = root.appendingPathComponent(folder(path)).appendingPathComponent(relative).standardizedFileURL
                    found += named(ProjectPaths.relative(url, to: root)).prefix(1)
                }
            }
            // Il workspace di CocoaPods si crea sul Mac e si chiama come il progetto.
            return found + named((path as NSString).deletingPathExtension + ".xcodeproj")
        }
        if let project = command.project { return named(place(project, command)) }
        return candidates.filter { if case .xcodeProject(let path) = $0 { folder(path) == command.folder } else if case .xcodeGen(let path) = $0 { folder(path) == command.folder } else { false } }
    }

    /// L'app di uno scheme descritto in un file di XcodeGen.
    private func generated(_ source: AppProject.Source, scheme: String) -> String? {
        guard case .xcodeGen(let path) = source, let text = try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8), let spec = try? parse(text) else { return nil }
        let targets = spec["targets"]?.dictionary ?? [:]
        func isApp(_ name: String) -> Bool { targets[name]?["type"]?.string?.hasPrefix("application") ?? true }
        let built = spec["schemes"]?[scheme]?["build"]?["targets"]?.dictionary?.keys.sorted() ?? []
        return built.first { $0 == scheme && isApp($0) } ?? built.first(where: isApp) ?? (targets[scheme] == nil ? nil : scheme)
    }

    /// Un file `.xcscheme`.
    struct Scheme {
        var app: (target: String, project: String)?
        var run: String?
        var archive: String?

        init?(_ url: URL) {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            for reference in text.components(separatedBy: "<BuildableReference").dropFirst() {
                let tag = String(reference.prefix { $0 != ">" })
                guard let name = Self.values("BlueprintName", in: tag).first, Self.values("BuildableName", in: tag).first?.hasSuffix(".app") == true else { continue }
                app = (name, Self.values("ReferencedContainer", in: tag).first ?? "")
                break
            }
            func configuration(_ action: String) -> String? {
                text.components(separatedBy: "<\(action)").dropFirst().first.flatMap { Self.values("buildConfiguration", in: String($0.prefix { $0 != ">" })).first }
            }
            run = configuration("LaunchAction")
            archive = configuration("ArchiveAction")
        }

        static func values(_ name: String, in text: String) -> [String] {
            text.components(separatedBy: name).dropFirst().compactMap { part in
                let part = part.drop { $0.isWhitespace }
                guard part.first == "=" else { return nil }
                let value = part.dropFirst().drop { $0.isWhitespace }
                guard value.first == "\"" else { return nil }
                return String(value.dropFirst().prefix { $0 != "\"" }).replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&apos;", with: "'")
                    .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">").replacingOccurrences(of: "&amp;", with: "&")
            }
        }
    }
}
