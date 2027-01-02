import Foundation

/// Il workflow con cui il progetto si compila su GitHub.
///
/// Dice due cose che il solo progetto non contiene: le variabili d'ambiente con cui viene generato (per esempio quelle che attivano
/// un `include` di XcodeGen) e i passaggi che preparano i file necessari alla compilazione.
public struct BuildWorkflow: Equatable, Sendable {
    public let path: String
    let environment: Node?
    let defaults: Node?
    let job: Node
    /// L'indice del passaggio che compila l'app.
    let buildStep: Int
    /// I valori predefiniti di ciò che si può scegliere avviandolo a mano.
    var inputs: [String: String] = [:]

    static let requestPath = ".github/actionsrunner/request.json"
    static let collectorPath = ".github/actionsrunner/collect.py"

    // MARK: Ricerca

    static func find(in root: URL, parse: (String) throws -> Node) -> BuildWorkflow? {
        let folder = root.appendingPathComponent(".github/workflows")
        var best: (score: Int, workflow: BuildWorkflow)?
        for name in ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() where ["yml", "yaml"].contains((name as NSString).pathExtension) {
            let path = ".github/workflows/\(name)"
            guard path != BinaryRecipe.workflowPath, let text = try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8), text.utf8.count < 1 << 20,
                  let file = try? parse(text) else { continue }
            for (_, job) in (file["jobs"]?.dictionary ?? [:]).sorted(by: { $0.key < $1.key }) where isMac(job["runs-on"]) {
                for (index, step) in (job["steps"]?.array ?? []).enumerated() {
                    guard let run = step["run"]?.string, let score = score(run, root: root), score > best?.score ?? 0 else { continue }
                    best = (score, BuildWorkflow(path: path, environment: file["env"], defaults: file["defaults"], job: job, buildStep: index, inputs: inputs(of: file)))
                }
            }
        }
        return best?.workflow
    }

    private static func inputs(of file: Node) -> [String: String] {
        // In YAML `on` senza virgolette è un valore booleano.
        let triggers = file["on"] ?? file["true"] ?? file["YES"]
        var result: [String: String] = [:]
        for trigger in ["workflow_call", "workflow_dispatch"] {
            for (name, input) in triggers?[trigger]?["inputs"]?.dictionary ?? [:] {
                if let value = Self.text(input["default"]) { result[name] = value } else if result[name] == nil { result[name] = "" }
            }
        }
        return result
    }

    private static func isMac(_ runsOn: Node?) -> Bool {
        let labels = (runsOn?.strings ?? []) + (runsOn?["labels"]?.strings ?? [])
        return labels.contains { label in ["macos", "xcode", "${{"].contains { label.lowercased().contains($0) } }
    }

    private static let notBuilding: Set<String> = [
        "test", "test-without-building", "build-for-testing", "-version", "-list", "-showsdks", "-showBuildSettings", "-showDestinations", "-create-xcframework",
        "-exportArchive", "-resolvePackageDependencies", "-runFirstLaunch", "-checkFirstLaunchStatus", "-downloadPlatform", "-downloadAllPlatforms", "-downloadComponent",
        "-importPlatform", "-license",
    ]

    /// Quanto è probabile che questi comandi compilino l'app per iPhone; nil se non compilano nulla. Segue gli script del progetto.
    static func score(_ script: String, root: URL, depth: Int = 0) -> Int? {
        var best: Int?
        func consider(_ value: Int) { best = max(best ?? value, value) }
        let lines = script.replacingOccurrences(of: #"\\\r?\n"#, with: " ", options: .regularExpression).split(whereSeparator: \.isNewline)
            .filter { !$0.drop { $0 == " " || $0 == "\t" }.hasPrefix("#") }
        for line in lines {
            let words = line.split { " \t\"'()|;&<>`@".contains($0) }.map(String.init)
            if let index = words.firstIndex(where: { $0 == "xcodebuild" || $0.hasSuffix("/xcodebuild") }), !(index > 0 && ["-v", "echo", "which", "type"].contains(words[index - 1])) {
                let rest = words[(index + 1)...]
                // Senza argomenti riconoscibili basta che ne arrivino da una variabile: `xcodebuild "${ARGS[@]}"`.
                if !rest.contains(where: notBuilding.contains), rest.contains(where: { $0.hasPrefix("-") || $0.hasPrefix("$") || ["archive", "build"].contains($0) }) {
                    let isDevice = script.contains("iphoneos") || script.contains("platform=iOS\"") || script.contains("generic/platform=iOS")
                    consider(10 + (rest.contains("archive") ? 5 : 0) + (isDevice ? 5 : script.lowercased().contains("simulator") ? -8 : 0))
                }
            }
            if words.contains("fastlane") { consider(6) }
            guard depth < 3 else { continue }
            for word in words {
                let path = word.hasPrefix("./") ? String(word.dropFirst(2)) : word
                let isMake = word == "make"
                guard isMake || ["sh", "bash", "zsh", "command", "py", "rb"].contains((path as NSString).pathExtension) else { continue }
                // Anche `"$GITHUB_WORKSPACE/scripts/x.sh"`: conta la parte dopo la variabile.
                let file = root.appendingPathComponent(isMake ? "Makefile" : path.hasPrefix("$") ? String(path.drop { $0 != "/" }.dropFirst()) : path)
                guard ProjectPaths.isInside(file, root: root), let data = try? Data(contentsOf: file), data.count < 1 << 20 else { continue }
                if let inner = score(String(decoding: data, as: UTF8.self), root: root, depth: depth + 1) { consider(inner - 1) }
            }
        }
        return best
    }

    // MARK: Contenuto

    private var steps: [Node] { job["steps"]?.array ?? [] }
    /// Crea un archivio, e non soltanto l'app.
    var isArchiving: Bool { steps[buildStep]["run"]?.string?.range(of: #"\barchive\b"#, options: .regularExpression) != nil }

    private static func text(_ node: Node?) -> String? { if case .bool(let v)? = node { v ? "true" : "false" } else { node?.string } }

    /// Sostituisce `${{ inputs.nome || 'valore' }}` quando il risultato si può sapere; altrimenti nil.
    func resolve(_ text: String, _ variables: [String: String], unknown: String? = nil) -> String? {
        var out = "", rest = Substring(text)
        while let open = rest.range(of: "${{") {
            guard let close = rest[open.upperBound...].range(of: "}}") else { return nil }
            out += rest[..<open.lowerBound]
            guard let value = evaluate(String(rest[open.upperBound..<close.lowerBound]), variables) ?? unknown else { return nil }
            out += value
            rest = rest[close.upperBound...]
        }
        return out + rest
    }

    /// Il primo valore non vuoto di `a || b || 'c'`. Ciò che non si conosce (segreti, variabili del repository) conta solo se non c'è un'alternativa.
    private func evaluate(_ expression: String, _ variables: [String: String]) -> String? {
        guard !expression.contains("&&"), !expression.contains("("), !expression.contains("==") else { return nil }
        var result: String?
        for term in expression.components(separatedBy: "||").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            let parts = term.split(separator: ".", maxSplits: 1).map(String.init)
            if term.count >= 2, term.hasPrefix("'"), term.hasSuffix("'") { return String(term.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'") }
            guard parts.count == 2 else { return ["true", "false"].contains(term) || Double(term) != nil ? term : nil }
            let value: String? = switch parts[0] {
            case "inputs": inputs[parts[1]]
            case "env": variables[parts[1]]
            case "matrix": Self.text(job["strategy"]?["matrix"]?[parts[1]]?.array?.first) ?? Self.text(job["strategy"]?["matrix"]?["include"]?.array?.first?[parts[1]])
            default: term.hasPrefix("github.event.inputs.") ? inputs[String(term.dropFirst(20))] : nil
            }
            if let value { if value.isEmpty { result = "" } else { return value } }
        }
        return result
    }

    /// Le variabili d'ambiente con un valore scritto nel workflow. Quelle calcolate da GitHub qui non si possono conoscere.
    var variables: [String: String] {
        var result: [String: String] = [:]
        for level in [environment, job["env"]] + steps.prefix(buildStep + 1).map({ $0["env"] }) {
            for (name, value) in level?.dictionary ?? [:] {
                if let text = Self.text(value).flatMap({ resolve($0, result) }) { result[name] = text }
            }
        }
        return result
    }

    /// Il comando che compila l'app, cercato anche negli script e nel Makefile del progetto.
    func command(in root: URL, sdkVersion: String? = nil) -> XcodeCommand? {
        var shell = ShellText(variables, sdkVersion: sdkVersion)
        // Il progetto può stare in una sottocartella della copia di GitHub.
        let checkout = steps.lazy.compactMap { $0["uses"]?.string?.hasPrefix("actions/checkout@") == true && $0["with"]?["repository"] == nil ? $0["with"]?["path"]?.string : nil }.first
        func folder(_ step: Node) -> String {
            let text = [step["working-directory"], job["defaults"]?["run"]?["working-directory"], defaults?["run"]?["working-directory"]].lazy.compactMap { $0?.string }.first ?? ""
            let clean = (resolve(text, shell.variables) ?? "").replacingOccurrences(of: "${{ github.workspace }}", with: "")
            let parts = clean.split(separator: "/").filter { $0 != "." }.map(String.init), prefix = (checkout ?? "").split(separator: "/").map(String.init)
            return (parts.starts(with: prefix) ? Array(parts.dropFirst(prefix.count)) : parts).joined(separator: "/")
        }
        for step in steps.prefix(buildStep) { if let run = step["run"]?.string.flatMap({ resolve($0, shell.variables, unknown: ShellText.unknown) }) { _ = shell.commands(in: run) } }
        let step = steps[buildStep]
        guard let run = step["run"]?.string.flatMap({ resolve($0, shell.variables, unknown: ShellText.unknown) }) else { return nil }
        return Self.command(in: run, shell: shell, folder: folder(step), root: root)
    }

    private static func command(in text: String, shell: ShellText, folder start: String, root: URL, depth: Int = 0, isMakefile: Bool = false) -> XcodeCommand? {
        var shell = shell, folder = start, best: (score: Int, command: XcodeCommand)?
        func join(_ path: String) -> String {
            let url = root.appendingPathComponent(folder).appendingPathComponent(path).standardizedFileURL
            return ProjectPaths.isInside(url, root: root) ? ProjectPaths.canonical(url) == ProjectPaths.canonical(root) ? "" : ProjectPaths.relative(url, to: root) : folder
        }
        for words in shell.commands(in: text, isMakefile: isMakefile) {
            if words.first == "cd", words.count == 2, !words[1].contains(ShellText.unknown), !words[1].hasPrefix("/") { folder = join(words[1]); continue }
            if let index = words.firstIndex(where: { $0 == "xcodebuild" || $0.hasSuffix("/xcodebuild") }), index == 0 || !["-v", "echo", "which", "type"].contains(words[index - 1]) {
                let rest = Array(words[(index + 1)...])
                guard !rest.contains(where: notBuilding.contains), !rest.contains("analyze") else { continue }
                let command = XcodeCommand(rest, folder: folder), place = rest.joined(separator: " ").lowercased()
                let score = (command.isArchiving ? 2 : 0) + (place.contains("simulator") ? 0 : 4) + (command.scheme == nil && command.target == nil ? 0 : 1)
                if score > best?.score ?? -1 { best = (score, command) }
                continue
            }
            guard depth < 3 else { continue }
            for (index, word) in words.enumerated() {
                let isMake = word == "make"
                guard isMake || ["sh", "bash", "zsh", "command"].contains((word as NSString).pathExtension) else { continue }
                var place = folder
                if isMake, let at = words.firstIndex(of: "-C"), at + 1 < words.count { place = join(words[at + 1]) }
                // Anche `"$GITHUB_WORKSPACE/scripts/x.sh"`: conta la parte dopo la variabile.
                let path = isMake ? (place.isEmpty ? "" : place + "/") + "Makefile" : word.contains(ShellText.unknown) ? String(word.drop { $0 != "/" }.dropFirst()) : join(word)
                let file = root.appendingPathComponent(path)
                guard ProjectPaths.isInside(file, root: root), let data = try? Data(contentsOf: file), data.count < 1 << 20 else { continue }
                // `NOME=valore ./script.sh` e `make NOME=valore`.
                var inner = shell
                _ = inner.commands(in: (isMake ? words[(index + 1)...] : words[..<index]).filter { $0.range(of: #"\A[A-Za-z_][A-Za-z0-9_]*="#, options: .regularExpression) != nil && !$0.contains(" ") }.joined(separator: "\n"))
                if let found = command(in: String(decoding: data, as: UTF8.self), shell: inner, folder: place, root: root, depth: depth + 1, isMakefile: isMake), best == nil { best = (0, found) }
            }
        }
        return best?.command
    }

    /// I comandi `pip install` dei passaggi che precedono la compilazione, con la cartella in cui si eseguono.
    func pythonPackages(in root: URL) -> [String] {
        steps.prefix(buildStep + 1).flatMap { step -> [String] in
            let folder = [step["working-directory"], job["defaults"]?["run"]?["working-directory"], defaults?["run"]?["working-directory"]].lazy.compactMap { $0?.string }.first ?? "."
            let lines = (step["run"]?.string ?? "").replacingOccurrences(of: #"\\\r?\n"#, with: " ", options: .regularExpression).split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            return lines.filter { !$0.contains("${{") && $0.range(of: #"\A(sudo\s+)?(python3?(\.\d+)?\s+-m\s+)?pip3?\s+install\s"#, options: .regularExpression) != nil }.map { line in
                let command = line.hasPrefix("sudo ") ? String(line.dropFirst(5)) : line
                return "cd '\(root.appendingPathComponent(folder).standardizedFileURL.path.replacingOccurrences(of: "'", with: "'\\''"))' && \(command)"
            }
        }
    }

    /// L'etichetta del Mac di GitHub usato dai workflow del progetto.
    static func runner(in root: URL, parse: (String) throws -> Node) -> String? {
        let folder = root.appendingPathComponent(".github/workflows")
        for name in ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() where ["yml", "yaml"].contains((name as NSString).pathExtension) {
            guard let text = try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8), let file = try? parse(text) else { continue }
            for (_, job) in (file["jobs"]?.dictionary ?? [:]).sorted(by: { $0.key < $1.key }) {
                if let label = job["runs-on"]?.string, !label.contains("${{"), isMac(job["runs-on"]) { return label }
            }
        }
        return nil
    }

    // MARK: Workflow di preparazione

    /// Passaggi che pubblicano qualcosa: nella preparazione non servono e non devono avere effetti.
    private static func publishes(_ step: Node) -> Bool {
        let uses = step["uses"]?.string ?? "", run = step["run"]?.string ?? ""
        return ["upload-artifact", "gh-release", "release-action", "pages", "testflight"].contains { uses.lowercased().contains($0) }
            || ["git push", "gh release", "gh pr", "altool", "notarytool"].contains { run.contains($0) }
    }

    /// Gli stessi passaggi del progetto fino alla compilazione, poi la raccolta di ciò che serve al dispositivo.
    func preparation() -> String {
        var checkout = ""
        var kept: [Node] = []
        for (index, step) in steps.prefix(buildStep + 1).enumerated() {
            guard index == buildStep || !Self.publishes(step) else { continue }
            var values = step.dictionary ?? [:]
            if step["uses"]?.string?.hasPrefix("actions/checkout@") == true, step["with"]?["repository"] == nil {
                // Sempre i file appena caricati, anche se il progetto chiede un branch preciso.
                var with = step["with"]?.dictionary ?? [:]
                with["ref"] = nil
                if let path = with["path"]?.string, !path.contains("${{") { checkout = "/" + path }
                values["with"] = with.isEmpty ? nil : .dictionary(with)
            }
            // Se l'app non si compila (per esempio per la firma) i file preparati servono comunque: decide la raccolta.
            if index == buildStep { values["continue-on-error"] = .bool(true) }
            kept.append(.dictionary(values))
        }
        var job: [String: Node] = [:]
        for key in ["runs-on", "env", "defaults", "environment"] { job[key] = self.job[key] }
        job["timeout-minutes"] = self.job["timeout-minutes"] ?? .number(120)
        job["strategy"] = Self.firstCombination(self.job["strategy"])
        return Self.document(job: job, steps: kept, folder: checkout, environment: environment, defaults: defaults)
    }

    /// Di una matrice basta la prima combinazione.
    private static func firstCombination(_ strategy: Node?) -> Node? {
        guard let matrix = strategy?["matrix"]?.dictionary else { return nil }
        var result: [String: Node] = [:]
        for (key, value) in matrix where key != "exclude" { result[key] = value.array.map { .array(Array($0.prefix(1))) } ?? value }
        // Con altre dimensioni `include` aggiunge combinazioni invece di definirle.
        if result.count > 1 { result["include"] = nil }
        return .dictionary(["matrix": .dictionary(result)])
    }

    /// Per i progetti senza un workflow che li compila: si esegue ciò che crea i framework mancanti e poi Xcode.
    static func standard(project: AppProject, target: String, recipes: [BinaryRecipe], runner: String?) -> String {
        func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        func step(_ name: String, _ lines: [String]) -> Node { .dictionary(["name": .string(name), "run": .string(lines.joined(separator: "\n") + "\n")]) }
        var steps: [Node] = [.dictionary(["uses": .string("actions/checkout@v6")])]
        if recipes.contains(where: \.usesRust) {
            steps.append(step("Prepara Rust", [
                #"command -v rustup > /dev/null || { curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y; echo "$HOME/.cargo/bin" >> "$GITHUB_PATH"; export PATH="$HOME/.cargo/bin:$PATH"; }"#,
                "rustup show active-toolchain > /dev/null 2>&1 || rustup default stable", "rustup target add aarch64-apple-ios aarch64-apple-ios-sim",
            ]))
        }
        for recipe in recipes {
            if let goal = recipe.goal, !goal.hasPrefix("/") {
                let folder = (recipe.script as NSString).deletingLastPathComponent
                steps.append(step("Esegui make \(goal)", ["make -C \(quoted("./" + folder)) \(quoted(goal))"]))
                continue
            }
            let variables = recipe.environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value) " }.joined()
            steps.append(step("Esegui \(recipe.script)", ["\(variables)bash \(quoted("./" + recipe.script))"]))
        }
        var file: String?
        switch project.source {
        case .xcodeGen(let path):
            steps.append(step("Genera il progetto Xcode", ["command -v xcodegen > /dev/null || brew install xcodegen", "xcodegen generate --spec \(quoted(path))"]))
            let folder = (path as NSString).deletingLastPathComponent
            file = (folder.isEmpty ? "" : folder + "/") + (project.name ?? "Project") + ".xcodeproj"
        case .xcodeProject(let path): file = path
        case .files: break
        }
        var container = file.map { "-project \(quoted($0))" }
        if let path = file, case let folder = (path as NSString).deletingLastPathComponent, FileManager.default.fileExists(atPath: project.root.appendingPathComponent(folder).appendingPathComponent("Podfile").path) {
            steps.append(step("Installa le librerie di CocoaPods", ["command -v pod > /dev/null || brew install cocoapods", "cd \(quoted("./" + folder))", "pod install"]))
            let workspace = (path as NSString).deletingPathExtension + ".xcworkspace"
            container = "-workspace \(quoted(workspace))"
        }
        if file != nil, let container {
            var build = step("Compila l'app", [
                "scheme=$(xcodebuild \(container) -list -json | python3 -I -c 'import json, sys",
                "names = next(iter(json.load(sys.stdin).values()))[\"schemes\"]", "print(sys.argv[1] if sys.argv[1] in names else names[0])' \(quoted(target)))",
                "xcodebuild build \(container) -scheme \"$scheme\" -configuration Release -sdk iphoneos -destination generic/platform=iOS \\",
                "  -derivedDataPath \"$RUNNER_TEMP/DerivedData\" -skipMacroValidation -skipPackagePluginValidation CODE_SIGNING_ALLOWED=NO",
            ]).dictionary!
            build["continue-on-error"] = .bool(true)
            steps.append(.dictionary(build))
        }
        return document(job: ["runs-on": .string(runner ?? "macos-latest"), "timeout-minutes": .number(120)], steps: steps, folder: "", environment: nil, defaults: nil)
    }

    private static func document(job: [String: Node], steps: [Node], folder: String, environment: Node?, defaults: Node?) -> String {
        let collect: [Node] = [
            .dictionary(["name": .string("Raccogli ciò che serve al dispositivo"), "if": .string("${{ !cancelled() }}"), "shell": .string("bash"),
                         "working-directory": .string("${{ github.workspace }}\(folder)"), "run": .string("python3 -I \(collectorPath) \(requestPath) \"$RUNNER_TEMP/actionsrunner\"")]),
            .dictionary(["uses": .string("actions/upload-artifact@v6"), "with": .dictionary([
                "name": .string(BinaryRecipe.artifact), "path": .string("${{ runner.temp }}/actionsrunner"), "if-no-files-found": .string("error"),
                "include-hidden-files": .bool(true), "retention-days": .number(7)])]),
        ]
        // JSON è YAML valido: ogni valore passa così com'è, senza doverlo reinterpretare.
        var lines = ["# Creato da ActionsRunner: prepara ciò che il motore sul dispositivo non può creare.", "name: Preparazione per ActionsRunner",
                     "on: {\"push\": {\"branches\": [\"\(BinaryRecipe.branch)\"]}}", "permissions: {\"contents\": \"read\"}"]
        if let environment { lines.append("env: \(environment.json)") }
        if let defaults { lines.append("defaults: \(defaults.json)") }
        lines += ["jobs:", "  prepara:", "    name: Prepara i file per il dispositivo"]
        lines += job.sorted { $0.key < $1.key }.map { "    \($0.key): \($0.value.json)" }
        lines.append("    steps:")
        lines += (steps + collect).map { "      - \($0.json)" }
        return lines.joined(separator: "\n") + "\n"
    }
}

extension Node {
    var json: String {
        switch self {
        case .null: "null"
        case .bool(let v): v ? "true" : "false"
        case .number(let v): v == v.rounded() && abs(v) < 1e15 ? String(Int(v)) : String(v)
        case .string(let v): Self.quoted(v)
        case .array(let v): "[" + v.map(\.json).joined(separator: ", ") + "]"
        case .dictionary(let v): "{" + v.sorted { $0.key < $1.key }.map { "\(Self.quoted($0.key)): \($0.value.json)" }.joined(separator: ", ") + "}"
        }
    }

    private static func quoted(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case _ where scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value) || [0x2028, 0x2029, 0xFEFF].contains(scalar.value):
                out += "\\u" + String(format: "%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }
}
