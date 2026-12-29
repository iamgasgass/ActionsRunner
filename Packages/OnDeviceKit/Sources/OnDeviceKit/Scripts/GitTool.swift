import Foundation

/// `git`, solo per leggere: gli script lo usano per ricavare versione, ramo e data dell'ultimo commit.
enum GitTool {
    private struct Failure: Error { let message: String; var code: Int32 = 128 }

    static func run(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        do {
            var words = a[...], folder = shell.folder
            while let first = words.first, first.hasPrefix("-") {
                words.removeFirst()
                switch first {
                case "-C": folder = words.popFirst().map { URL(fileURLWithPath: $0, relativeTo: folder.appendingPathComponent("", isDirectory: true)).standardizedFileURL } ?? folder
                case "--no-pager", "-P": break
                case "-c": _ = words.popFirst()
                case "--version": streams.output.write("git version 2.50.1 (Apple Git-155)\n"); return 0
                default: throw ShellUnsupported(detail: "git \(first)")
                }
            }
            guard let command = words.popFirst() else { return 1 }
            let known: Set<String> = ["rev-parse", "rev-list", "log", "show", "describe", "tag", "branch", "symbolic-ref", "config", "remote", "diff", "diff-index", "update-index"]
            guard known.contains(command) else { throw ShellUnsupported(detail: "git \(command)") }
            guard let (repository, top) = try GitRepository.containing(folder, root: shell.files.root) else { throw Failure(message: "fatal: not a git repository (or any of the parent directories): .git") }
            return try GitCommand(repository: repository, top: top, shell: shell, output: streams.output).run(command, Array(words))
        } catch let failure as Failure {
            if !failure.message.isEmpty { streams.error.write(failure.message + "\n") }
            return failure.code
        }
    }

    private struct GitCommand {
        let repository: GitRepository, top: URL, shell: ShellInterpreter, output: ShellOutput

        private func unsupported(_ command: String, _ word: String) -> ShellUnsupported { ShellUnsupported(detail: "git \(command) \(word)") }

        private func need(_ text: String) throws -> String {
            guard let id = try repository.resolve(text) else { throw Failure(message: "fatal: ambiguous argument '\(text)': unknown revision or path not in the working tree.\nUse '--' to separate paths from revisions, like this:\n'git <command> [<revision>...] -- [<file>...]'") }
            return id
        }
        private func commit(_ text: String) throws -> String {
            guard let id = try repository.peel(try need(text)).commit else { throw Failure(message: "fatal: \(text) non è un commit") }
            return id
        }
        private func isModified() throws -> Bool {
            try repository.isModified { path in
                let url = top.appendingPathComponent(path)
                if shell.files.isLink(url) { return (Data(), false, true) }
                return shell.files.read(url).map { ($0, shell.files.isExecutable(url), false) }
            }
        }

        func run(_ command: String, _ words: [String]) throws -> Int32 {
            switch command {
            case "rev-parse": return try parse(words)
            case "rev-list", "log", "show": return try log(command, words)
            case "describe": return try describe(words)
            case "tag": return try tags(words)
            case "branch":
                guard words == ["--show-current"] else { throw unsupported(command, words.first ?? "") }
                if let branch = repository.branch { output.write(branch + "\n") }
            case "symbolic-ref":
                let options = words.filter { $0.hasPrefix("-") }
                guard words.last == "HEAD", Set(options).isSubset(of: ["--short", "-q", "--quiet"]) else { throw unsupported(command, words.first ?? "") }
                guard let branch = repository.branch else { throw Failure(message: options.contains("-q") || options.contains("--quiet") ? "" : "fatal: ref HEAD is not a symbolic ref", code: options.contains("-q") || options.contains("--quiet") ? 1 : 128) }
                output.write((options.contains("--short") ? "" : "refs/heads/") + branch + "\n")
            case "config":
                let keys = words.filter { !$0.hasPrefix("-") }
                guard Set(words.filter { $0.hasPrefix("-") }).isSubset(of: ["--get", "--local"]), keys.count == (words.first == "get" ? 2 : 1), let key = keys.last else { throw unsupported(command, words.joined(separator: " ")) }
                let parts = key.components(separatedBy: "."), wanted = ([parts.first!.lowercased()] + parts.dropFirst().dropLast() + [parts.last!.lowercased()]).joined(separator: ".")
                // Le impostazioni personali di chi compila qui non esistono: solo quelle del repository si conoscono.
                guard let value = repository.config.last(where: { $0.key == wanted })?.value else { return 1 }
                output.write(value + "\n")
            case "remote":
                if words.isEmpty { for item in Set(repository.config.map(\.key).filter { $0.hasPrefix("remote.") }.map { $0.components(separatedBy: ".").dropFirst().dropLast().joined(separator: ".") }).sorted() { output.write(item + "\n") }; return 0 }
                guard words.count == 2, words[0] == "get-url" else { throw unsupported(command, words[0]) }
                guard let value = repository.config.first(where: { $0.key == "remote.\(words[1]).url" })?.value else { throw Failure(message: "error: No such remote '\(words[1])'", code: 2) }
                output.write(value + "\n")
            case "update-index":
                guard Set(words).isSubset(of: ["-q", "--refresh", "--ignore-submodules"]) else { throw unsupported(command, words.first ?? "") }
            default:
                // Solo per sapere se c'è qualcosa di diverso dall'ultimo commit.
                guard words.contains("--quiet"), Set(words).isSubset(of: ["--quiet", "HEAD", "--", "--ignore-submodules"]), command == "diff-index" || words.contains("HEAD") else { throw unsupported(command, words.first ?? "") }
                return try isModified() ? 1 : 0
            }
            return 0
        }

        private func parse(_ words: [String]) throws -> Int32 {
            var short: Int?? = nil, named = false, quiet = false, verifies = false
            for word in words {
                switch word {
                case "--show-toplevel": output.write(top.path + "\n")
                case "--is-inside-work-tree": output.write("true\n")
                case "--is-shallow-repository": output.write(repository.shallow.isEmpty ? "false\n" : "true\n")
                case "--git-dir": output.write((shell.folder.path == top.path ? ".git" : repository.folder.path) + "\n")
                case "--short": short = .some(nil)
                case _ where word.hasPrefix("--short="): short = .some(Int(word.dropFirst(8)))
                case "--abbrev-ref": named = true
                case "--verify": verifies = true
                case "-q", "--quiet": quiet = true
                case _ where word.hasPrefix("-"): throw unsupported("rev-parse", word)
                default:
                    guard let id = try repository.resolve(word) else {
                        if verifies || short != nil { throw Failure(message: quiet ? "" : "fatal: Needed a single revision", code: quiet ? 1 : 128) }
                        // Git scrive anche il testo che non ha capito.
                        output.write(word + "\n")
                        throw Failure(message: "fatal: ambiguous argument '\(word)': unknown revision or path not in the working tree.\nUse '--' to separate paths from revisions, like this:\n'git <command> [<revision>...] -- [<file>...]'")
                    }
                    if named {
                        guard word == "HEAD" || repository.references["refs/heads/\(word)"] != nil else { throw unsupported("rev-parse --abbrev-ref", word) }
                        output.write((word == "HEAD" ? repository.branch ?? "HEAD" : word) + "\n")
                    } else if let short { output.write(repository.short(id, length: short) + "\n") } else { output.write(id + "\n") }
                }
            }
            return 0
        }

        private func log(_ command: String, _ words: [String]) throws -> Int32 {
            var limit = command == "show" ? 1 : Int.max, format: String?, separated = false, counts = false, starts: [String] = [], excluded = Set<String>(), dates = "default", isSilent = command != "show", rest = words[...], merges: Bool?, firstParent = false, isReversed = false
            func number(_ text: String?) throws -> Int { guard let number = text.flatMap({ Int($0) }) else { throw unsupported(command, "-n") }; return number }
            func shape(_ text: String) throws {
                if text.hasPrefix("format:") { format = String(text.dropFirst(7)); separated = true } else if text.hasPrefix("tformat:") { format = String(text.dropFirst(8)) } else if text.contains("%") { format = text } else if text == "oneline" { format = "%H %s" } else { throw unsupported(command, "--pretty=\(text)") }
            }
            while let word = rest.popFirst() {
                switch word {
                case "-n", "--max-count": limit = try number(rest.popFirst())
                case _ where word.hasPrefix("--max-count="): limit = try number(String(word.dropFirst(12)))
                case _ where word.hasPrefix("-n") && word.count > 2: limit = try number(String(word.dropFirst(2)))
                case _ where word.hasPrefix("-") && Int(word.dropFirst()) != nil: limit = Int(word.dropFirst())!
                case _ where word.hasPrefix("--pretty="): try shape(String(word.dropFirst(9)))
                case _ where word.hasPrefix("--format="): try shape(String(word.dropFirst(9)))
                case "--oneline": format = "%h %s"
                case _ where word.hasPrefix("--date="): dates = String(word.dropFirst(7))
                case "--count" where command == "rev-list": counts = true
                case "--all": starts += try repository.references.sorted { $0.key < $1.key }.compactMap { try repository.peel($0.value).commit } + (repository.head.map { [$0] } ?? [])
                case "--no-merges": merges = false
                case "--merges": merges = true
                case "--first-parent": firstParent = true
                case "--reverse": isReversed = true
                case "-s", "--no-patch", "--quiet": isSilent = true
                case "--no-color", "--no-decorate", "--no-show-signature": break
                case "--": if !rest.isEmpty { throw unsupported(command, "--") }
                case _ where word.hasPrefix("-"): throw unsupported(command, word)
                case _ where word.contains("..."): throw unsupported(command, word)
                case _ where word.contains(".."):
                    let parts = word.components(separatedBy: "..")
                    excluded.formUnion(try repository.reachable(from: try commit(parts[0].isEmpty ? "HEAD" : parts[0])))
                    starts.append(try commit(parts[1].isEmpty ? "HEAD" : parts[1]))
                case _ where word.hasPrefix("^"): excluded.formUnion(try repository.reachable(from: try commit(String(word.dropFirst()))))
                default: starts.append(try commit(word))
                }
            }
            guard isSilent, command == "rev-list" || format != nil else { throw unsupported(command, "") }
            if starts.isEmpty {
                guard command != "rev-list" else { throw Failure(message: "usage: git rev-list [<options>] <commit>... [--] [<path>...]", code: 129) }
                guard let head = repository.head else { throw Failure(message: "fatal: your current branch '\(repository.branch ?? "")' does not have any commits yet") }
                starts = [head]
            }
            guard command != "show" || starts.count == 1 else { throw unsupported(command, "") }
            var found: [GitRepository.Commit] = [], count = 0
            func add(_ commit: GitRepository.Commit) -> Bool {
                if let merges, merges != (commit.parents.count > 1) { return true }
                guard count < limit else { return false }
                count += 1
                if !counts { found.append(commit) }
                return count < limit
            }
            if limit == 0 { return 0 }
            if firstParent {
                guard starts.count == 1 else { throw unsupported(command, "--first-parent") }
                var next: String? = starts[0]
                while let id = next, !excluded.contains(id) { let commit = try repository.commit(id); guard add(commit) else { break }; next = commit.parents.first }
            } else { try repository.walk(from: starts, excluding: excluded, add) }
            if counts { output.write("\(count)\n"); return 0 }
            if isReversed { found.reverse() }
            guard let format else { for commit in found { output.write(commit.id + "\n") }; return 0 }
            guard command != "rev-list" else { throw unsupported(command, "--format") }
            for (index, commit) in found.enumerated() { output.write((separated && index > 0 ? "\n" : "") + (try expand(format, commit, dates)) + (separated ? "" : "\n")) }
            return 0
        }

        private func expand(_ format: String, _ commit: GitRepository.Commit, _ dates: String) throws -> String {
            var out = "", rest = Array(format)[...]
            while let c = rest.popFirst() {
                guard c == "%", let next = rest.popFirst() else { out.append(c); continue }
                switch next {
                case "%": out += "%"
                case "n": out += "\n"
                case "H": out += commit.id
                case "h": out += repository.short(commit.id)
                case "T": out += commit.tree
                case "P": out += commit.parents.joined(separator: " ")
                case "p": out += commit.parents.map { repository.short($0) }.joined(separator: " ")
                case "s": out += commit.subject
                case "b": out += commit.body
                case "B": out += commit.message
                case "a", "c":
                    let person = next == "a" ? commit.author : commit.committer
                    guard let part = rest.popFirst() else { throw unsupported("log", format) }
                    switch part {
                    case "n": out += person.name
                    case "e": out += person.email
                    case "t": out += "\(person.time)"
                    case "I": out += try Self.date(person, "iso-strict")
                    case "i": out += try Self.date(person, "iso")
                    case "s": out += try Self.date(person, "short")
                    case "D": out += try Self.date(person, "rfc")
                    case "d": out += try Self.date(person, dates)
                    default: throw unsupported("log", "%\(next)\(part)")
                    }
                default: throw unsupported("log", "%\(next)")
                }
            }
            return out
        }

        private static func date(_ person: GitRepository.Person, _ style: String) throws -> String {
            let zone = Int(person.zone) ?? 0, seconds = (zone / 100 * 60 + zone % 100) * 60
            var time = time_t(person.time + seconds), parts = tm()
            gmtime_r(&time, &parts)
            func write(_ format: String) -> String {
                var buffer = [CChar](repeating: 0, count: 512)
                let count = strftime(&buffer, buffer.count, format, &parts)
                return String(decoding: buffer.prefix(count).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            }
            let day = String(parts.tm_mday)
            switch style {
            case "default": return write("%a %b ") + day + write(" %H:%M:%S %Y ") + person.zone
            case "short": return write("%Y-%m-%d")
            case "iso", "iso8601": return write("%Y-%m-%d %H:%M:%S ") + person.zone
            case "iso-strict", "iso8601-strict": return write("%Y-%m-%dT%H:%M:%S") + (zone == 0 ? "Z" : person.zone.prefix(3) + ":" + person.zone.suffix(2))
            case "rfc", "rfc2822": return write("%a, ") + day + write(" %b %Y %H:%M:%S ") + person.zone
            case "unix": return "\(person.time)"
            case _ where style.hasPrefix("format:"):
                let format = String(style.dropFirst(7))
                // Il fuso della data è quello del commit, che strftime non conosce.
                guard !format.contains("%Z"), !format.contains("%s") else { throw ShellUnsupported(detail: "git --date=\(style)") }
                return format.isEmpty ? "" : write(format.replacingOccurrences(of: "%z", with: person.zone))
            default: throw ShellUnsupported(detail: "git --date=\(style)")
            }
        }

        private func tags(_ words: [String]) throws -> Int32 {
            var names = repository.references.keys.filter { $0.hasPrefix("refs/tags/") }.map { String($0.dropFirst(10)) }.sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }
            var rest = words[...]
            while let word = rest.popFirst() {
                switch word {
                case "-l", "--list": if let pattern = rest.first, !pattern.hasPrefix("-") { rest.removeFirst(); names = names.filter(ShellPattern(pattern).matches) }
                case "--points-at": let id = try commit(rest.popFirst() ?? "HEAD"); names = try names.filter { try repository.peel(repository.references["refs/tags/\($0)"]!).commit == id }
                default: throw unsupported("tag", word)
                }
            }
            for name in names { output.write(name + "\n") }
            return 0
        }

        private func describe(_ words: [String]) throws -> Int32 {
            var all = false, always = false, long = false, exact = false, abbreviation: Int?, dirty: String?, matches: [String] = [], excludes: [String] = [], target = "HEAD", rest = words[...], firstParent = false
            while let word = rest.popFirst() {
                switch word {
                case "--tags": all = true
                case "--always": always = true
                case "--long": long = true
                case "--exact-match": exact = true
                case "--first-parent": firstParent = true
                case "--dirty": dirty = "-dirty"
                case _ where word.hasPrefix("--dirty="): dirty = String(word.dropFirst(8))
                case _ where word.hasPrefix("--abbrev="): abbreviation = Int(word.dropFirst(9))
                case "--match": matches.append(rest.popFirst() ?? "")
                case _ where word.hasPrefix("--match="): matches.append(String(word.dropFirst(8)))
                case "--exclude": excludes.append(rest.popFirst() ?? "")
                case _ where word.hasPrefix("--exclude="): excludes.append(String(word.dropFirst(10)))
                case _ where word.hasPrefix("-"): throw unsupported("describe", word)
                default: target = word
                }
            }
            guard !firstParent else { throw unsupported("describe", "--first-parent") }
            guard repository.head != nil else { throw Failure(message: "fatal: Not a valid object name \(target)") }
            let start = try commit(target)
            let suffix = try dirty.map { try isModified() ? $0 : "" } ?? ""
            let good = matches.map { ShellPattern($0) }, bad = excludes.map { ShellPattern($0) }
            var tagged: [String: (name: String, time: Int, annotated: Bool)] = [:]
            for (reference, id) in repository.references.sorted(by: { $0.key < $1.key }) where reference.hasPrefix("refs/tags/") {
                let name = String(reference.dropFirst(10))
                guard good.isEmpty || good.contains(where: { $0.matches(name) }), !bad.contains(where: { $0.matches(name) }) else { continue }
                let (commit, tagger) = try repository.peel(id)
                guard let commit, all || tagger != nil else { continue }
                // Su uno stesso commit vince il tag con un messaggio, e tra questi il più recente.
                if let old = tagged[commit], old.annotated, tagger == nil || old.time >= tagger!.time { continue }
                if let old = tagged[commit], !old.annotated, tagger == nil { continue }
                tagged[commit] = (name, tagger?.time ?? 0, tagger != nil)
            }
            func write(_ name: String, _ distance: Int) {
                let hash = abbreviation == 0 ? "" : "-\(distance)-g\(repository.short(start, length: abbreviation))"
                output.write(name + (distance == 0 && !long ? "" : hash) + suffix + "\n")
            }
            if let here = tagged[start] { write(here.name, 0); return 0 }
            if exact { throw Failure(message: "fatal: no tag exactly matches '\(start)'") }
            var candidates: [String] = []
            if !tagged.isEmpty { try repository.walk(from: [start]) { commit in if tagged[commit.id] != nil { candidates.append(commit.id) }; return candidates.count < 10 } }
            let own = candidates.isEmpty ? [] : try repository.reachable(from: start)
            var best: (id: String, distance: Int)?
            for id in candidates { let distance = own.subtracting(try repository.reachable(from: id)).count; if best.map({ distance < $0.distance }) ?? true { best = (id, distance) } }
            if let best { write(tagged[best.id]!.name, best.distance); return 0 }
            guard always else { throw Failure(message: tagged.isEmpty ? "fatal: No names found, cannot describe anything." : "fatal: No tags can describe '\(start)'.\nTry --always, or create some tags.") }
            output.write((abbreviation == 0 ? start : repository.short(start, length: abbreviation)) + suffix + "\n")
            return 0
        }
    }
}
