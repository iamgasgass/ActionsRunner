import Foundation

/// Il comando `make`: decide che cosa va rifatto guardando le date e ne esegue i comandi con la shell del motore.
final class MakeTool {
    private let file: MakeFile
    private let shell: ShellInterpreter
    private let streams: ShellStreams
    private let isSilent: Bool, keepsGoing: Bool, always: Bool
    /// Per bersaglio: se è stato rifatto in questa esecuzione.
    private var done: [String: Bool] = [:]
    private var path: [String] = []
    private var ran = 0
    private var failed = false

    private init(file: MakeFile, shell: ShellInterpreter, streams: ShellStreams, isSilent: Bool, keepsGoing: Bool, always: Bool) {
        self.file = file; self.shell = shell; self.streams = streams; self.isSilent = isSilent; self.keepsGoing = keepsGoing; self.always = always
    }

    static let fileNames = ["GNUmakefile", "makefile", "Makefile"]

    static func run(_ arguments: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 { try DeepStack.run { try start(arguments, shell, streams) } }

    private static func start(_ arguments: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        var goals: [String] = [], values: [(String, String)] = [], folder: String?, name: String?, flags = Set<Character>(), words = arguments[...]
        while let word = words.popFirst() {
            switch word {
            case "-C", "--directory": guard let next = words.popFirst() else { return 2 }; folder = folder.map { next.hasPrefix("/") ? next : $0 + "/" + next } ?? next
            case "-f", "--file", "--makefile": name = words.popFirst()
            case "-j", "--jobs", "-l": if let next = words.first, Int(next) != nil { words.removeFirst() }
            case "--silent", "--quiet": flags.insert("s")
            case "--keep-going": flags.insert("k")
            case "--always-make": flags.insert("B")
            case "--no-print-directory", "--print-directory", "-w", "-r", "--no-builtin-rules", "-R", "-O": break
            case "--version", "-v": streams.output.write("GNU Make 3.81\n"); return 0
            case _ where word.hasPrefix("-j") || word.hasPrefix("--jobs=") || word.hasPrefix("-l") || word.hasPrefix("-O") || word.hasPrefix("--output-sync"): break
            case _ where word.hasPrefix("-C"): folder = String(word.dropFirst(2))
            case _ where word.hasPrefix("--directory="): folder = String(word.dropFirst(12))
            case _ where word.hasPrefix("-f"): name = String(word.dropFirst(2))
            case _ where word.hasPrefix("-"):
                guard word.dropFirst().allSatisfy({ "skBwr".contains($0) }), word.count > 1 else { throw ShellUnsupported(detail: "make \(word)") }
                flags.formUnion(word.dropFirst())
            default:
                if let equal = word.firstIndex(of: "="), equal > word.startIndex { values.append((String(word[..<equal]).trimmingCharacters(in: CharacterSet(charactersIn: ":")), String(word[word.index(after: equal)...]))) } else { goals.append(word) }
            }
        }
        if let folder {
            // Una shell a parte: chi ha chiamato resta nella sua cartella.
            guard shell.files.isFolder(shell.url(folder)) else { streams.error.write("make: *** \(folder): No such file or directory.  Stop.\n"); return 2 }
            let inner = ShellInterpreter(files: shell.files, folder: shell.url(folder), environment: shell.environmentForPrograms.merging(["PWD": shell.url(folder).path]) { $1 })
            return try run((name.map { ["-f", $0] } ?? []) + flags.map { "-\($0)" } + values.map { "\($0)=\($1)" } + goals, inner, streams)
        }
        do {
            guard let file = try load(name, values: values, shell, streams) else { streams.error.write("make: *** No \(name == nil ? "targets specified and no makefile found" : "rule to make target `\(name!)'").  Stop.\n"); return 2 }
            guard let first = goals.first ?? file.goal else { streams.error.write("make: *** No targets.  Stop.\n"); return 2 }
            let tool = MakeTool(file: file, shell: shell, streams: streams, isSilent: flags.contains("s") || file.isSilent, keepsGoing: flags.contains("k"), always: flags.contains("B"))
            for goal in goals.isEmpty ? [first] : goals {
                let before = tool.ran
                _ = try tool.update(goal, neededBy: nil)
                if tool.ran == before, !tool.failed { streams.output.write(tool.hasRecipe(goal) ? "make: `\(goal)' is up to date.\n" : "make: Nothing to be done for `\(goal)'.\n") }
            }
            return tool.failed ? 2 : 0
        } catch let stop as MakeStop { streams.error.write("make: *** \(stop.message)\n"); return 2 }
    }

    private static func load(_ name: String?, values: [(String, String)], _ shell: ShellInterpreter, _ streams: ShellStreams, isDry: Bool = false) throws -> MakeFile? {
        // Il nome si confronta com'è scritto: su alcuni dischi `makefile` troverebbe anche `Makefile`.
        let names = Set(shell.files.list(shell.folder))
        guard let name = name ?? fileNames.first(where: names.contains), shell.files.exists(shell.url(name)) else { return nil }
        let file = MakeFile(shell: shell, streams: streams, isDry: isDry)
        for (key, value) in values { file.set(key, value) }
        guard try file.include(name) else { return nil }
        return file
    }

    /// Come va chiamato `make` nella cartella `folder` per creare `url`, se il suo Makefile ha una regola apposta. Non esegue niente.
    static func goal(for url: URL, in folder: URL, files: ShellFiles, environment: [String: String]) -> String? {
        let shell = ShellInterpreter(files: files, folder: folder, environment: environment), ignored = ShellStreams(input: ShellInput(), output: ShellOutput(), error: ShellOutput())
        guard let file = try? DeepStack.run({ try load(nil, values: [], shell, ignored, isDry: true) }) else { return nil }
        let wanted = ProjectPaths.canonical(url)
        return file.rules.first { rule in !rule.recipe.isEmpty && rule.targets.contains { ProjectPaths.canonical(shell.url($0)) == wanted } }?.targets.first
    }

    // MARK: Aggiornamento

    private static func plain(_ name: String) -> String { var name = name[...]; while name.hasPrefix("./"), name.count > 2 { name = name.dropFirst(2).drop { $0 == "/" } }; return String(name) }
    private func explicit(_ target: String) -> [MakeFile.Rule] { rulesByTarget[Self.plain(target)] ?? [] }
    private lazy var rulesByTarget: [String: [MakeFile.Rule]] = Dictionary(grouping: file.rules) { Self.plain($0.targets[0]) }
    private lazy var mentioned: Set<String> = Set(file.rules.flatMap { $0.needs + $0.targets }.map(Self.plain))
    private func hasRecipe(_ target: String) -> Bool { explicit(target).contains { !$0.recipe.isEmpty } || (try? implicit(target)) != nil }
    private func exists(_ name: String) -> Bool { shell.files.exists(shell.url(name)) }

    private struct Match { var rule: MakeFile.Rule, stem: String }

    /// La regola con `%` adatta a un file: la prima i cui requisiti ci sono, o si sanno creare.
    private func implicit(_ target: String, depth: Int = 0) throws -> Match? {
        guard !file.phony.contains(target), depth < 4 else { return nil }
        var candidates: [Match] = []
        for rule in file.patterns + Self.standard {
            for pattern in rule.targets {
                // Un modello senza cartelle vale in qualunque cartella.
                let folder = pattern.contains("/") ? "" : target.lastIndex(of: "/").map { String(target[...$0]) } ?? ""
                guard let stem = MakeFile.stem(String(target.dropFirst(folder.count)), pattern), !stem.isEmpty, !rule.recipe.isEmpty else { continue }
                var filled = rule
                func fill(_ name: String) -> String { name.contains("%") ? folder + MakeFile.fill(name, stem) : name }
                func files(_ names: [String]) -> [String] { names.map(fill).flatMap { name in name.contains { "*?[".contains($0) } ? { $0.isEmpty ? [name] : $0 }(shell.files.glob(name, in: shell.folder)) : [name] } }
                filled.needs = files(rule.needs)
                filled.orderOnly = files(rule.orderOnly)
                candidates.append(Match(rule: filled, stem: folder + stem))
                break
            }
        }
        func isReady(_ name: String) -> Bool { exists(name) || mentioned.contains(Self.plain(name)) }
        if let match = candidates.first(where: { ($0.rule.needs + $0.rule.orderOnly).allSatisfy(isReady) }) { return match }
        return try candidates.first { try ($0.rule.needs + $0.rule.orderOnly).allSatisfy { try isReady($0) || implicit($0, depth: depth + 1) != nil } }
    }

    /// Le regole che GNU Make conosce da sé.
    private static let standard: [MakeFile.Rule] = [("c", "COMPILE.c"), ("cc", "COMPILE.cc"), ("cpp", "COMPILE.cc"), ("S", "COMPILE.S"), ("s", "COMPILE.S"), ("m", "COMPILE.m")].map {
        MakeFile.Rule(targets: ["%.o"], needs: ["%.\($0.0)"], orderOnly: [], recipe: ["$(\($0.1)) -o $@ $<"])
    }

    /// Aggiorna un bersaglio. Vero se è cambiato, o se chi ne dipende va comunque rifatto.
    private func update(_ target: String, neededBy parent: String?) throws -> Bool {
        let key = Self.plain(target)
        if let result = done[key] { return result }
        if path.contains(key) { streams.error.write("make: Circular \(path.last ?? "") <- \(target) dependency dropped.\n"); return false }
        guard path.count < 200 else { throw ShellUnsupported(detail: "make: una catena di regole senza fine") }
        try Cancellation.check()
        path.append(key)
        defer { path.removeLast() }

        var rules = explicit(target), stem = rules.lazy.compactMap(\.stem).first ?? ""
        let isPhony = file.phony.contains(target) || file.phony.contains(key)
        if !rules.contains(where: { !$0.recipe.isEmpty }), let match = try implicit(target) { rules.insert(match.rule, at: 0); stem = match.stem } else if let index = rules.firstIndex(where: { !$0.recipe.isEmpty }) {
            // `$<` è il primo requisito della regola che ha i comandi.
            rules.insert(rules.remove(at: index), at: 0)
        }
        let recipe = rules.first?.recipe ?? []
        if rules.isEmpty {
            guard exists(target) else {
                throw MakeStop(message: "No rule to make target `\(target)'" + (parent.map { ", needed by `\($0)'" } ?? "") + ".  Stop.")
            }
            done[key] = false
            return false
        }
        let all = rules.flatMap(\.needs), needs = all.reduce(into: (list: [String](), seen: Set<String>())) { if $0.seen.insert($1).inserted { $0.list.append($1) } }.list
        let orderOnly = rules.flatMap(\.orderOnly)
        var newer: [String] = [], isBroken = false
        let own = try ownVariables(key)
        let changedNeeds = try file.with(own) { () throws -> Set<String> in
            var changed = Set<String>()
            for need in needs + orderOnly {
                let was = failed
                failed = false
                if try update(need, neededBy: target), needs.contains(need) { changed.insert(need) }
                isBroken = isBroken || failed
                failed = failed || was
            }
            return changed
        }
        if isBroken { streams.error.write("make: Target `\(target)' not remade because of errors.\n"); done[key] = false; return false }
        let date = isPhony ? nil : shell.files.date(shell.url(target))
        newer = needs.filter { need in changedNeeds.contains(need) || date == nil || (shell.files.date(shell.url(need)).map { $0 > date! } ?? false) }
        guard date == nil || always || !newer.isEmpty else { done[key] = false; return false }
        guard !recipe.isEmpty else { done[key] = true; return true }

        func automatic(_ text: String) -> MakeFile.Variable { .init(text: text, isSimple: true, origin: .automatic) }
        let values = own.merging(["@": automatic(target), "<": automatic(rules[0].needs.first ?? ""), "^": automatic(needs.joined(separator: " ")), "+": automatic(all.joined(separator: " ")),
                                  "?": automatic(newer.joined(separator: " ")), "*": automatic(stem), "|": automatic(orderOnly.joined(separator: " "))]) { $1 }
        let worked = try file.with(values) { try execute(recipe, target) }
        ran += 1
        done[key] = worked
        if !worked { failed = true; if !keepsGoing { throw MakeStop(message: failure) } else { streams.error.write("make: *** \(failure)\n") } }
        return worked
    }
    private var failure = ""

    private func ownVariables(_ target: String) throws -> [String: MakeFile.Variable] {
        var result: [String: MakeFile.Variable] = [:]
        for item in file.own where MakeFile.stem(target, item.target) != nil || Self.plain(item.target) == target {
            let old = result[item.name] ?? file.variables[item.name]
            if old?.origin == .command { continue }
            result[item.name] = try MakeFile.result(item.op == ":=" ? "definitivo" : item.op, item.text, old: old, origin: .file) { try file.expand($0) } shell: { _ in throw ShellUnsupported(detail: "make: != in un bersaglio") }
            if item.op == ":=" { result[item.name]?.isSimple = true }
        }
        return result
    }

    private func execute(_ recipe: [String], _ target: String) throws -> Bool {
        var environment = shell.environmentForPrograms
        for name in file.exported { if file.variables[name] != nil { environment[name] = try file.expand("$(\(name))") } }
        for (name, value) in file.variables where value.origin == .environment || (value.origin == .file && environment[name] != nil) { environment[name] = try file.expand("$(\(name))") }
        environment["MAKELEVEL"] = "\((Int(environment["MAKELEVEL"] ?? "0") ?? 0) + 1)"
        for line in recipe {
            // Una variabile di più righe (`define`) sono più comandi.
            for command in try Self.commands(file.expand(line)) {
                var text = command[...], isQuiet = isSilent, isTolerant = false
                while let first = text.first, "@-+ \t".contains(first) { if first == "@" { isQuiet = true } else if first == "-" { isTolerant = true }; text.removeFirst() }
                guard !text.isEmpty else { continue }
                if !isQuiet { streams.output.write(text + "\n") }
                let inner = ShellInterpreter(files: shell.files, folder: shell.folder, environment: environment)
                let code = try inner.child(["sh", "-c", String(text)], streams)
                guard code != 0 else { continue }
                if isTolerant { streams.error.write("make: [\(target)] Error \(code) (ignored)\n"); continue }
                failure = "[\(target)] Error \(code)"
                return false
            }
        }
        return true
    }

    /// Divide alle righe che non finiscono con una barra rovesciata.
    private static func commands(_ text: String) -> [String] {
        var result: [String] = [], isOpen = false
        for line in text.components(separatedBy: "\n") {
            if isOpen { result[result.count - 1] += "\n" + line } else { result.append(line) }
            isOpen = line.reversed().prefix { $0 == "\\" }.count % 2 == 1
        }
        return result
    }
}
