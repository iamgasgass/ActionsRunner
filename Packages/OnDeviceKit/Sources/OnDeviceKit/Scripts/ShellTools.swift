import CryptoKit
import Foundation

/// I comandi più usati negli script di build. Un'opzione sconosciuta è un errore, mai ignorata.
enum ShellTools {
    typealias Tool = (_ arguments: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32

    private static let folders: Set<String> = ["/bin", "/usr/bin", "/usr/sbin", "/sbin", "/usr/libexec"]
    /// Controllano lo stile o mandano dati a un servizio: l'app è la stessa anche senza.
    private static let harmless: Set<String> = ["swiftlint", "swiftformat", "swift-format", "periphery", "upload-symbols", "sentry-cli", "bugsnag-dsym-upload", "osascript", "say", "clang-format", "tailor"]

    static func isHarmless(_ name: String) -> Bool {
        harmless.contains((name as NSString).lastPathComponent) || name.hasSuffix("Crashlytics/run")
    }

    static func isKnown(_ name: String) -> Bool { tool(name) != nil }

    private static func tool(_ name: String) -> Tool? {
        if PythonTool.isPython(name) { return PythonRuntime.isAvailable ? PythonTool.run : nil }
        if PythonTool.isPip(name) { return PythonRuntime.isAvailable ? PythonTool.pip : nil }
        guard name.contains("/") else { return tools[name] }
        let path = name as NSString
        return folders.contains(path.deletingLastPathComponent) ? tools[path.lastPathComponent] : nil
    }

    /// nil se il comando non è tra quelli scritti qui.
    static func run(_ name: String, _ arguments: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32? {
        if let tool = tool(name) { return try tool(arguments, shell, streams) }
        guard isHarmless(name) else { return nil }
        shell.files.skipped.insert((name as NSString).lastPathComponent)
        return 0
    }

    private static let tools: [String: Tool] = [
        "cat": cat, "cp": cp, "mv": mv, "rm": rm, "rmdir": rm, "mkdir": mkdir, "touch": touch, "ls": ls, "basename": basename, "dirname": dirname, "find": find, "sed": sed, "grep": grep, "egrep": { try grep(["-E"] + $0, $1, $2) },
        "fgrep": { try grep(["-F"] + $0, $1, $2) }, "head": head, "tail": tail, "tr": tr, "cut": cut, "sort": sort, "uniq": uniq, "wc": wc, "date": date, "diff": diff, "cmp": cmp, "chmod": chmod, "ln": ln, "rsync": rsync, "ditto": ditto,
        "realpath": realpath, "readlink": realpath, "xargs": xargs, "tee": tee, "seq": seq, "uname": uname, "expr": expr, "mktemp": mktemp, "shasum": digest, "PlistBuddy": PlistTools.buddy, "plutil": PlistTools.plutil,
        "defaults": PlistTools.defaults, "codesign": codesign, "xcodebuild": BinaryTools.xcodebuild, "lipo": BinaryTools.lipo, "xattr": { _, _, _ in 0 }, "sync": { _, _, _ in 0 }, "git": GitTool.run, "awk": AwkInterpreter.run, "make": MakeTool.run, "gmake": MakeTool.run, "gnumake": MakeTool.run, "nm": BinaryTools.nm,
    ]

    // MARK: Opzioni

    /// Separa le opzioni dagli argomenti. `valued` sono quelle seguite da un valore.
    static func options(_ name: String, _ arguments: [String], flags: String, valued: String = "", long: [String: Character] = [:]) throws -> (flags: Set<Character>, values: [Character: [String]], rest: [String]) {
        var found = Set<Character>(), values: [Character: [String]] = [:], rest: [String] = [], words = arguments[...]
        while let word = words.popFirst() {
            if word == "--" { rest += words; break }
            if word.hasPrefix("--") {
                guard let flag = long[String(word.dropFirst(2))] else { throw ShellUnsupported(detail: "\(name) \(word)") }
                found.insert(flag)
                continue
            }
            guard word.hasPrefix("-"), word.count > 1 else { rest.append(word); continue }
            var letters = word.dropFirst()
            while let letter = letters.popFirst() {
                if valued.contains(letter) {
                    let value = letters.isEmpty ? words.popFirst() : String(letters)
                    guard let value else { throw ShellUnsupported(detail: "\(name) -\(letter)") }
                    values[letter, default: []].append(value)
                    break
                }
                guard flags.contains(letter) else { throw ShellUnsupported(detail: "\(name) -\(letter)") }
                found.insert(letter)
            }
        }
        return (found, values, rest)
    }

    static func fail(_ name: String, _ path: String, _ streams: ShellStreams, _ reason: String = "No such file or directory", code: Int32 = 1) -> Int32 { streams.error.write("\(name): \(path): \(reason)\n"); return code }

    /// Il testo dei file, o di ciò che arriva dal comando precedente.
    private static func text(_ name: String, _ paths: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) -> (data: Data, code: Int32) {
        if paths.isEmpty { return (streams.input.readAll(), 0) }
        var data = Data(), code: Int32 = 0
        for path in paths {
            if path == "-" { data.append(streams.input.readAll()) } else if let more = shell.files.read(shell.url(path)) { data.append(more) } else { code = fail(name, path, streams) }
        }
        return (data, code)
    }

    static func lines(_ data: Data) -> [String] {
        var all = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
        if all.last == "" { all.removeLast() }
        return all
    }
    private static func write(_ lines: some Sequence<String>, _ streams: ShellStreams) { for line in lines { streams.output.write(line + "\n") } }

    static func unescape(_ text: String) -> String {
        var out = "", rest = Array(text)[...]
        while let c = rest.popFirst() {
            guard c == "\\", let next = rest.first else { out.append(c); continue }
            if let value: Character = ["n": "\n", "t": "\t", "r": "\r", "\\": "\\", "a": "\u{7}", "e": "\u{1B}"][next] { out.append(value); rest.removeFirst() } else if next == "0" {
                rest.removeFirst()
                var digits = ""
                while digits.count < 3, let c = rest.first, "01234567".contains(c) { digits.append(c); rest.removeFirst() }
                out.unicodeScalars.append(Unicode.Scalar(UInt8(truncatingIfNeeded: Int(digits, radix: 8) ?? 0)))
            } else { out.append(c) }
        }
        return out
    }

    static func printf(_ arguments: [String], _ streams: ShellStreams) throws -> Int32 {
        guard let format = arguments.first else { return 2 }
        var values = arguments.dropFirst()
        repeat {
            let before = values.count
            var literal = "", rest = Array(format)[...]
            func flush() { streams.output.write(unescape(literal)); literal = "" }
            while let c = rest.popFirst() {
                guard c == "%" else { literal.append(c); if c == "\\", let next = rest.popFirst() { literal.append(next) }; continue }
                if rest.first == "%" { rest.removeFirst(); literal.append("%"); continue }
                flush()
                var spec = ""
                while let c = rest.first, "-+ 0.123456789#".contains(c) { spec.append(c); rest.removeFirst() }
                let value = values.popFirst()
                switch rest.popFirst() {
                case "s":
                    let parts = spec.split(separator: ".", omittingEmptySubsequences: false), left = spec.hasPrefix("-"), width = Int(parts.first?.drop { $0 == "-" } ?? "") ?? 0
                    var text = value ?? ""
                    if parts.count > 1 { text = String(text.prefix(Int(parts[1]) ?? 0)) }
                    let blanks = String(repeating: " ", count: max(0, width - text.count))
                    streams.output.write(left ? text + blanks : blanks + text)
                case "b": streams.output.write(unescape(value ?? ""))
                case let kind? where "dixX".contains(kind):
                    guard let number = value.map({ $0.isEmpty ? 0 : ShellArithmetic.number($0) }) ?? 0 else { throw ShellUnsupported(detail: "printf %\(kind) con \(value ?? "")") }
                    streams.output.write(String(format: "%\(spec)ll\(kind)", number))
                case "f":
                    guard let number = Double(value ?? "0") else { throw ShellUnsupported(detail: "printf %f con \(value ?? "")") }
                    streams.output.write(String(format: "%\(spec)f", number))
                case let kind: throw ShellUnsupported(detail: "printf %\(kind.map(String.init) ?? "")")
                }
            }
            flush()
            // Il formato si ripete finché ci sono argomenti.
            if values.count == before { break }
        } while !values.isEmpty
        return 0
    }

    // MARK: File

    private static func cat(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        let (data, code) = text("cat", try options("cat", a, flags: "u").rest, shell, streams)
        streams.output.write(data)
        return code
    }

    private static func into(_ target: URL, _ source: URL, _ files: ShellFiles) -> URL { files.isFolder(target) ? target.appendingPathComponent(source.lastPathComponent) : target }

    private static func cp(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        let (flags, _, rest) = try options("cp", a, flags: "rRfpavnLPHcX")
        return try copy("cp", rest, shell, streams, recursive: !flags.isDisjoint(with: "rRa"), keeps: flags.contains("n"), isNew: flags.isDisjoint(with: "pa"))
    }

    private static func copy(_ name: String, _ rest: [String], _ shell: ShellInterpreter, _ streams: ShellStreams, recursive: Bool, keeps: Bool, isNew: Bool) throws -> Int32 {
        guard rest.count > 1, let last = rest.last else { return 64 }
        let files = shell.files, target = shell.url(last)
        guard rest.count == 2 || files.isFolder(target) else { return fail(name, last, streams, "Not a directory") }
        var code: Int32 = 0
        for path in rest.dropLast() {
            let source = shell.url(path)
            guard files.exists(source) else { code = fail(name, path, streams); continue }
            guard !files.isFolder(source) || recursive else { code = fail(name, path, streams, "is a directory (not copied)"); continue }
            // Con la barra finale (o `/.`) si copia il contenuto.
            let isContent = files.isFolder(source) && (path.hasSuffix("/") || path.hasSuffix("/.") || path == ".")
            let place = isContent && files.isFolder(target) ? target : into(target, source, files)
            if keeps, files.exists(place), !files.isFolder(source) { continue }
            guard !(place.path + "/").hasPrefix(source.path + "/") else { code = fail(name, path, streams, "are identical (not copied)"); continue }
            if last.hasSuffix("/"), !files.isFolder(source), !files.isFolder(target) { code = fail(name, last, streams, "directory does not exist"); continue }
            if try !files.copy(source, to: place, isNew: isNew) { code = fail(name, last, streams) }
        }
        return code
    }

    private static func mv(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        let rest = try options("mv", a, flags: "fv").rest
        guard rest.count > 1, let last = rest.last else { return 64 }
        let files = shell.files, target = shell.url(last)
        guard rest.count == 2 || files.isFolder(target) else { return fail("mv", last, streams, "Not a directory") }
        for path in rest.dropLast() {
            let source = shell.url(path), place = into(target, source, files)
            guard files.exists(source) else { return fail("mv", path, streams) }
            guard !(place.path + "/").hasPrefix(source.path + "/") else { return fail("mv", path, streams, "are identical") }
            if files.isFolder(source), files.isFolder(place) { guard files.list(place).isEmpty else { return fail("mv", path, streams, "Directory not empty") } }
            guard try files.copy(source, to: place) else { return fail("mv", last, streams) }
            try files.remove(source)
        }
        return 0
    }

    private static func rm(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        let (flags, _, rest) = try options("rm", a, flags: "rRfvd")
        var code: Int32 = 0
        for path in rest {
            let url = shell.url(path)
            guard shell.files.exists(url) else { if !flags.contains("f") { code = fail("rm", path, streams) }; continue }
            guard !shell.files.isFolder(url) || !flags.isDisjoint(with: "rR") || shell.files.list(url).isEmpty else { code = fail("rm", path, streams, "is a directory"); continue }
            try shell.files.remove(url)
        }
        return code
    }

    private static func mkdir(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        let (flags, _, rest) = try options("mkdir", a, flags: "pv", valued: "m")
        for path in rest where try !shell.files.makeFolder(shell.url(path), parents: flags.contains("p")) { return fail("mkdir", path, streams, shell.files.exists(shell.url(path)) ? "File exists" : "No such file or directory") }
        return 0
    }

    private static func touch(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        for path in try options("touch", a, flags: "c").rest {
            let url = shell.url(path)
            if shell.files.isFolder(url) { continue }
            guard try shell.files.write(shell.files.read(url) ?? Data(), to: url) else { return fail("touch", path, streams) }
        }
        return 0
    }

    private static func ls(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        let (flags, _, rest) = try options("ls", a, flags: "1aAdl"), paths = rest.isEmpty ? ["."] : rest
        // Con `-l` il risultato contiene date e permessi: va bene solo nel log.
        var code: Int32 = 0, isFirst = true
        // Come il vero `ls`: prima gli errori, poi i file, poi le cartelle, separate da una riga vuota.
        let found = paths.filter { path in if shell.files.exists(shell.url(path)) { return true }; code = fail("ls", path, streams); return false }.sorted()
        func isListed(_ path: String) -> Bool { !flags.contains("d") && shell.files.isFolder(shell.url(path)) }
        for path in found where !isListed(path) { write([path], streams); isFirst = false }
        for path in found where isListed(path) {
            if paths.count > 1 { write((isFirst ? [] : [""]) + [path + ":"], streams) }
            isFirst = false
            write(shell.files.list(shell.url(path)).filter { !$0.hasPrefix(".") || !flags.isDisjoint(with: "aA") }, streams)
        }
        return code
    }

    private static func basename(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        guard let first = a.first, !first.hasPrefix("-"), a.count < 3 else { throw ShellUnsupported(detail: "basename \(a.first ?? "")") }
        var name = first.isEmpty ? "" : (first as NSString).lastPathComponent
        if a.count > 1, name != a[1], name.hasSuffix(a[1]) { name.removeLast(a[1].count) }
        write([name], streams)
        return 0
    }

    private static func dirname(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        func trimmed(_ text: Substring) -> Substring { var text = text; while text.count > 1, text.last == "/" { text.removeLast() }; return text }
        write(a.map { path in
            let path = trimmed(path[...])
            guard path != "/", let slash = path.lastIndex(of: "/") else { return path == "/" ? "/" : "." }
            return slash == path.startIndex ? "/" : String(trimmed(path[..<slash]))
        }, streams)
        return 0
    }

    private static func realpath(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        for path in try options("realpath", a, flags: "f").rest {
            guard shell.files.exists(shell.url(path)) else { return fail("realpath", path, streams) }
            write([shell.url(path).path], streams)
        }
        return 0
    }

    private static func chmod(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        let words = a.filter { $0 != "-R" }
        guard let mode = words.first else { return 1 }
        let isOn: Bool? = ["+x", "a+x", "u+x"].contains(mode) ? true : ["-x", "a-x"].contains(mode) ? false : Int(mode, radix: 8).map { $0 & 0o100 != 0 }
        for path in words.dropFirst() {
            let url = shell.url(path)
            guard shell.files.exists(url) else { return fail("chmod", path, streams) }
            // Gli altri permessi non contano: nell'IPA resta solo quello di esecuzione.
            if let isOn { try shell.files.setExecutable(url, isOn) } else if !mode.allSatisfy({ "ugoa+-=rwX,".contains($0) }) { throw ShellUnsupported(detail: "chmod \(mode)") }
        }
        return 0
    }

    /// Un collegamento simbolico diventa una copia: nell'app non ce ne devono essere.
    private static func ln(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        let (flags, _, rest) = try options("ln", a, flags: "sfFhnv")
        guard rest.count == 2 else { throw ShellUnsupported(detail: "ln") }
        let target = shell.url(rest[1]), source = flags.contains("s") && !rest[0].hasPrefix("/") ? target.deletingLastPathComponent().appendingPathComponent(rest[0]).standardizedFileURL : shell.url(rest[0])
        guard shell.files.exists(source), !shell.files.isFolder(target) else { throw ShellUnsupported(detail: "ln verso \(rest[0])") }
        if shell.files.exists(target) { guard flags.contains("f") else { return fail("ln", rest[1], streams, "File exists") }; try shell.files.remove(target) }
        return try shell.files.copy(source, to: target) ? 0 : fail("ln", rest[1], streams)
    }

    private static func rsync(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        var excluded: [String] = [], deletes = false, rest: [String] = [], words = a[...]
        while let word = words.popFirst() {
            if word == "--delete" { deletes = true } else if word == "--exclude", let value = words.popFirst() { excluded.append(value) } else if word.hasPrefix("--exclude=") { excluded.append(String(word.dropFirst(10))) } else if word.hasPrefix("-") {
                guard ["--links", "--protect-args", "--quiet", "--verbose", "--archive"].contains(word) || (!word.hasPrefix("--") && word.dropFirst().allSatisfy { "avrzqhptEc".contains($0) }) else { throw ShellUnsupported(detail: "rsync \(word)") }
            } else { rest.append(word) }
        }
        guard rest.count > 1, let last = rest.last, excluded.allSatisfy({ !$0.contains("/") }) else { throw ShellUnsupported(detail: "rsync") }
        let files = shell.files, target = shell.url(last), shapes = excluded.map { ShellPattern($0) }
        func sync(_ from: URL, _ to: URL) throws {
            if shapes.contains(where: { $0.matches(from.lastPathComponent) }) { return }
            guard files.isFolder(from) else { guard try files.copy(from, to: to) else { throw ShellUnsupported(detail: "rsync verso \(to.lastPathComponent)") }; return }
            guard try files.makeFolder(to, parents: true) else { throw ShellUnsupported(detail: "rsync verso \(to.lastPathComponent)") }
            let names = files.list(from)
            for name in names { try sync(from.appendingPathComponent(name), to.appendingPathComponent(name)) }
            if deletes { for name in files.list(to) where !names.contains(name) && !shapes.contains(where: { $0.matches(name) }) { try files.remove(to.appendingPathComponent(name)) } }
        }
        for path in rest.dropLast() {
            let source = shell.url(path)
            guard files.exists(source) else { return fail("rsync", path, streams, code: 23) }
            if files.isFolder(source), path.hasSuffix("/") || path.hasSuffix("/.") { try sync(source, target) } else if files.isFolder(source) || files.isFolder(target) || last.hasSuffix("/") {
                guard try files.isFolder(target) || files.makeFolder(target, parents: false) else { return fail("rsync", last, streams, code: 11) }
                try sync(source, target.appendingPathComponent(source.lastPathComponent))
            } else { try sync(source, target) }
        }
        return 0
    }

    /// A differenza di `cp`, copia sempre il contenuto e crea le cartelle.
    private static func ditto(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        let rest = try options("ditto", a, flags: "vV").rest
        guard rest.count == 2 else { throw ShellUnsupported(detail: "ditto") }
        let source = shell.url(rest[0]), target = shell.url(rest[1])
        guard shell.files.exists(source) else { return fail("ditto", rest[0], streams) }
        guard try shell.files.makeFolder(shell.files.isFolder(source) ? target : target.deletingLastPathComponent(), parents: true) else { return fail("ditto", rest[1], streams) }
        return try shell.files.copy(source, to: into(target, source, shell.files).lastPathComponent == source.lastPathComponent && !shell.files.isFolder(source) ? into(target, source, shell.files) : target) ? 0 : 1
    }

    private static func mktemp(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        let (flags, _, rest) = try options("mktemp", a, flags: "d", valued: "t")
        guard rest.count < 2 else { throw ShellUnsupported(detail: "mktemp") }
        let unique = String(UUID().uuidString.prefix(8)), path = rest.first.map { $0.replacingOccurrences(of: "X+$", with: unique, options: .regularExpression) } ?? "/tmp/tmp.\(unique)"
        guard try flags.contains("d") ? shell.files.makeFolder(shell.url(path), parents: false) : shell.files.write(Data(), to: shell.url(path)) else { return fail("mktemp", path, streams) }
        write([path], streams)
        return 0
    }

    private static func codesign(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        // L'app viene firmata tutta insieme quando si installa.
        guard a.contains(where: { $0 == "--sign" || $0 == "-s" || $0 == "-f" || $0 == "--force" || $0 == "--remove-signature" }) else { throw ShellUnsupported(detail: "codesign \(a.first ?? "")") }
        return 0
    }

    private static func diff(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        let rest = try options("diff", a, flags: "qsw", long: ["quiet": "q", "silent": "q", "brief": "q"]).rest
        guard rest.count == 2 else { throw ShellUnsupported(detail: "diff") }
        guard !rest.contains(where: { shell.files.isFolder(shell.url($0)) }) else { throw ShellUnsupported(detail: "diff tra cartelle") }
        guard let left = shell.files.read(shell.url(rest[0])) else { return fail("diff", rest[0], streams, code: 2) }
        guard let right = shell.files.read(shell.url(rest[1])) else { return fail("diff", rest[1], streams, code: 2) }
        if left == right { return 0 }
        write(["Files \(rest[0]) and \(rest[1]) differ"], streams)
        return 1
    }

    private static func cmp(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        guard a.first == "-s" else { throw ShellUnsupported(detail: "cmp senza -s") }
        return try diff(Array(a.dropFirst()), shell, ShellStreams(input: streams.input, output: ShellOutput(), error: ShellOutput()))
    }

    private static func find(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        let firstTest = a.firstIndex { $0.hasPrefix("-") || $0 == "(" || $0 == "!" } ?? a.count
        let starts = firstTest == 0 ? ["."] : Array(a[..<firstTest])
        var words = a[firstTest...], minimum = 0, maximum = Int.max, prunes = false
        typealias Test = (_ path: String, _ url: URL) throws -> Bool
        var acts = false
        func value(_ name: String) throws -> String { guard let value = words.popFirst() else { throw ShellUnsupported(detail: "find \(name)") }; return value }
        func show(_ path: String, _ end: String) -> Bool { streams.output.write(path + end); return true }
        func or() throws -> Test { var left = try and(); while words.first == "-o" || words.first == "-or" { words.removeFirst(); let a = left, b = try and(); left = { try a($0, $1) || b($0, $1) } }; return left }
        func and() throws -> Test {
            var left = try one()
            while let next = words.first, next != "-o", next != "-or", next != ")" { if next == "-a" || next == "-and" { words.removeFirst() }; let a = left, b = try one(); left = { try a($0, $1) && b($0, $1) } }
            return left
        }
        func one() throws -> Test {
            let word = try value("")
            switch word {
            case "!", "-not": let inner = try one(); return { try !inner($0, $1) }
            case "(": let inner = try or(); guard words.popFirst() == ")" else { throw ShellUnsupported(detail: "find (") }; return inner
            case "-name": let shape = ShellPattern(try value(word)); return { _, url in shape.matches(url.lastPathComponent) }
            case "-iname": let shape = ShellPattern(try value(word).lowercased()); return { _, url in shape.matches(url.lastPathComponent.lowercased()) }
            case "-path", "-wholename": let shape = ShellPattern(try value(word)); return { path, _ in shape.matches(path) }
            case "-type":
                let kind = try value(word)
                guard kind == "f" || kind == "d" else { throw ShellUnsupported(detail: "find -type \(kind)") }
                return { _, url in shell.files.isFolder(url) == (kind == "d") }
            case "-maxdepth", "-mindepth":
                guard let depth = Int(try value(word)) else { throw ShellUnsupported(detail: "find \(word)") }
                if word == "-maxdepth" { maximum = depth } else { minimum = depth }
                return { _, _ in true }
            case "-prune": return { _, _ in prunes = true; return true }
            case "-print": acts = true; return { path, _ in show(path, "\n") }
            case "-print0": acts = true; return { path, _ in show(path, "\0") }
            case "-delete": acts = true; return { _, url in try shell.files.remove(url); return true }
            case "-exec":
                acts = true
                var command: [String] = []
                while let next = words.popFirst(), next != ";" { if next == "+" { throw ShellUnsupported(detail: "find -exec +") }; command.append(next) }
                return { path, _ in try shell.child(command.map { $0.replacingOccurrences(of: "{}", with: path) }, streams) == 0 }
            default: throw ShellUnsupported(detail: "find \(word)")
            }
        }
        let test: Test = words.isEmpty ? { _, _ in true } : try or()
        guard words.isEmpty else { throw ShellUnsupported(detail: "find \(words.first!)") }
        let deletes = a.contains("-delete")
        func visit(_ path: String, _ depth: Int) throws {
            let url = shell.url(path)
            prunes = false
            func check() throws { if depth >= minimum, try test(path, url), !acts { _ = show(path, "\n") } }
            if !deletes { try check() }
            if !prunes, depth < maximum, shell.files.isFolder(url) { for name in shell.files.list(url) { try visit(path.hasSuffix("/") ? path + name : "\(path)/\(name)", depth + 1) } }
            if deletes { try check() }
        }
        var code: Int32 = 0
        for start in starts { if shell.files.exists(shell.url(start)) { try visit(start, 0) } else { code = fail("find", start, streams) } }
        return code
    }

    // MARK: Testo

    private static func count(_ name: String, _ values: [Character: [String]], _ a: inout [String]) throws -> Int {
        guard let text = values["n"]?.last else { return 10 }
        guard let number = Int(text), number >= 0 else { throw ShellUnsupported(detail: "\(name) -n \(text)") }
        return number
    }

    private static func head(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        var a = a.map { $0.hasPrefix("-") && Int($0.dropFirst()) != nil ? "-n" + $0.dropFirst() : $0 }
        let (_, values, rest) = try options("head", a, flags: "", valued: "nc")
        if let bytes = values["c"]?.last { guard let number = Int(bytes) else { throw ShellUnsupported(detail: "head -c") }; let (data, code) = text("head", rest, shell, streams); streams.output.write(data.prefix(number)); return code }
        guard rest.count < 2 else { throw ShellUnsupported(detail: "head su più file") }
        let (data, code) = text("head", rest, shell, streams)
        write(lines(data).prefix(try count("head", values, &a)), streams)
        return code
    }

    private static func tail(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        let a = a.map { $0.hasPrefix("-") && Int($0.dropFirst()) != nil ? "-n" + $0.dropFirst() : $0 }
        let (_, values, rest) = try options("tail", a, flags: "", valued: "n")
        guard rest.count < 2 else { throw ShellUnsupported(detail: "tail su più file") }
        let (data, code) = text("tail", rest, shell, streams), wanted = values["n"]?.last ?? "10"
        guard let number = Int(wanted) else { throw ShellUnsupported(detail: "tail -n \(wanted)") }
        write(wanted.hasPrefix("+") ? lines(data).dropFirst(max(0, number - 1)) : lines(data).suffix(abs(number)), streams)
        return code
    }

    private static func wc(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        let (flags, _, rest) = try options("wc", a, flags: "lwcm")
        guard rest.count < 2 else { throw ShellUnsupported(detail: "wc su più file") }
        let (data, code) = text("wc", rest, shell, streams), content = String(decoding: data, as: UTF8.self)
        var out = ""
        for flag in "lwcm" where flags.contains(flag) || (flags.isEmpty && flag != "m") {
            let number = flag == "l" ? data.filter { $0 == 10 }.count : flag == "w" ? content.split(whereSeparator: \.isWhitespace).count : flag == "c" ? data.count : content.unicodeScalars.count
            out += String(repeating: " ", count: max(1, 8 - String(number).count)) + String(number)
        }
        write([out + (rest.first.map { " \($0)" } ?? "")], streams)
        return code
    }

    private static func set(_ text: String) throws -> [Unicode.Scalar] {
        let classes = ["[:upper:]": "A-Z", "[:lower:]": "a-z", "[:digit:]": "0-9", "[:alpha:]": "A-Za-z", "[:alnum:]": "A-Za-z0-9", "[:space:]": " \t\n\r\u{B}\u{C}", "[:blank:]": " \t", "[:punct:]": "!-/:-@\\[-`{-~"]
        var text = text
        for (name, value) in classes { text = text.replacingOccurrences(of: name, with: value) }
        guard !text.contains("[:") else { throw ShellUnsupported(detail: "tr \(text)") }
        let all = Array(unescape(text.replacingOccurrences(of: "\\[", with: "[")).unicodeScalars)
        var out: [Unicode.Scalar] = [], index = 0
        while index < all.count {
            if index + 2 < all.count, all[index + 1] == "-", all[index].value <= all[index + 2].value { out += (all[index].value ... all[index + 2].value).compactMap(Unicode.Scalar.init); index += 3 } else { out.append(all[index]); index += 1 }
        }
        return out
    }

    private static func tr(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        let (flags, _, rest) = try options("tr", a, flags: "dscC")
        guard let first = rest.first, rest.count <= 2 else { throw ShellUnsupported(detail: "tr") }
        let from = try set(first), isInverted = !flags.isDisjoint(with: "cC"), members = Set(from), to = try rest.count > 1 ? set(rest[1]) : []
        guard flags.contains("d") || flags.contains("s") || !to.isEmpty else { throw ShellUnsupported(detail: "tr") }
        func isIn(_ c: Unicode.Scalar) -> Bool { members.contains(c) != isInverted }
        let map = Dictionary(from.enumerated().map { ($1, to.isEmpty ? $1 : to[min($0, to.count - 1)]) }, uniquingKeysWith: { _, last in last })
        let squeezed = to.isEmpty || flags.contains("d") ? (to.isEmpty ? members : Set(to)) : Set(to)
        var out = String.UnicodeScalarView(), last: Unicode.Scalar?
        for c in String(decoding: streams.input.readAll(), as: UTF8.self).unicodeScalars {
            var c = c
            if flags.contains("d") { if isIn(c) { continue } } else if isIn(c), !to.isEmpty { c = isInverted ? to.last! : map[c]! }
            if flags.contains("s"), c == last, to.isEmpty ? isIn(c) : squeezed.contains(c) { continue }
            out.append(c)
            last = c
        }
        streams.output.write(String(out))
        return 0
    }

    private static func cut(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        let (flags, values, rest) = try options("cut", a, flags: "s", valued: "dfcb")
        guard let list = values["f"]?.last ?? values["c"]?.last ?? values["b"]?.last else { throw ShellUnsupported(detail: "cut") }
        let ranges: [ClosedRange<Int>] = try list.split(separator: ",").map { item in
            let ends = item.split(separator: "-", omittingEmptySubsequences: false).map(String.init), low = ends[0].isEmpty ? 1 : Int(ends[0]), high = ends.count == 1 ? low : ends[1].isEmpty ? Int.max : Int(ends[1])
            guard let low, let high, low >= 1, low <= high, ends.count < 3 else { throw ShellUnsupported(detail: "cut \(list)") }
            return low ... high
        }
        func isWanted(_ index: Int) -> Bool { ranges.contains { $0.contains(index + 1) } }
        let (data, code) = text("cut", rest, shell, streams), separator = values["d"]?.last ?? "\t"
        guard separator.count == 1 else { throw ShellUnsupported(detail: "cut -d \(separator)") }
        for line in lines(data) {
            if values["f"] == nil { write([String(line.enumerated().filter { isWanted($0.offset) }.map(\.element))], streams); continue }
            guard line.contains(separator) else { if !flags.contains("s") { write([line], streams) }; continue }
            write([line.components(separatedBy: separator).enumerated().filter { isWanted($0.offset) }.map(\.element).joined(separator: separator)], streams)
        }
        return code
    }

    private static func sort(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        let (flags, _, rest) = try options("sort", a, flags: "unrV")
        let (data, code) = text("sort", rest, shell, streams)
        func number(_ text: String) -> Double { let text = text.trimmingCharacters(in: .whitespaces); return Double(text.prefix { $0.isNumber || $0 == "." || $0 == "-" }) ?? 0 }
        func isBefore(_ a: String, _ b: String) -> Bool {
            if flags.contains("n"), number(a) != number(b) { return number(a) < number(b) }
            if flags.contains("V"), a != b { return a.compare(b, options: .numeric) == .orderedAscending }
            return a.utf8.lexicographicallyPrecedes(b.utf8)
        }
        var all = lines(data).sorted(by: isBefore)
        if flags.contains("r") { all.reverse() }
        if flags.contains("u") { all = all.reduce(into: []) { if $0.last != $1 { $0.append($1) } } }
        write(all, streams)
        return code
    }

    private static func uniq(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        let (flags, _, rest) = try options("uniq", a, flags: "cdu"), (data, code) = text("uniq", rest, shell, streams)
        for (line, count) in lines(data).reduce(into: [(String, Int)](), { if $0.last?.0 == $1 { $0[$0.count - 1].1 += 1 } else { $0.append(($1, 1)) } }) {
            if (flags.contains("d") && count == 1) || (flags.contains("u") && count > 1) { continue }
            write([flags.contains("c") ? String(repeating: " ", count: max(0, 4 - String(count).count)) + "\(count) \(line)" : line], streams)
        }
        return code
    }

    private static func grep(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        let parsed = try options("grep", a, flags: "EFivqcnoxwhlLrRsH", valued: "em", long: ["quiet": "q", "silent": "q", "ignore-case": "i", "invert-match": "v", "extended-regexp": "E", "fixed-strings": "F", "only-matching": "o", "count": "c", "recursive": "r"])
        let flags = parsed.flags
        var rest = parsed.rest, patterns = (parsed.values["e"] ?? []).flatMap { $0.components(separatedBy: "\n") }
        if patterns.isEmpty { guard !rest.isEmpty else { return 2 }; patterns = rest.removeFirst().components(separatedBy: "\n") }
        let tests = try patterns.map { pattern in
            let base = flags.contains("F") ? NSRegularExpression.escapedPattern(for: pattern) : flags.contains("E") ? try ShellRegex.extended(pattern) : try ShellRegex.basic(pattern)
            guard let regex = try? NSRegularExpression(pattern: flags.contains("x") ? "^(?:\(base))$" : flags.contains("w") ? "\\b(?:\(base))\\b" : base, options: flags.contains("i") ? [.caseInsensitive] : []) else { throw ShellUnsupported(detail: "l'espressione regolare \(pattern)") }
            return regex
        }
        let limit = try parsed.values["m"]?.last.map { guard let n = Int($0) else { throw ShellUnsupported(detail: "grep -m") }; return n } ?? Int.max
        var found = false, missing = false, sources: [(name: String, data: Data)] = []
        let isDeep = !flags.isDisjoint(with: "rR")
        if rest.isEmpty, !isDeep { sources = [("(standard input)", streams.input.readAll())] }
        func add(_ path: String) {
            let url = shell.url(path)
            if shell.files.isFolder(url) { if isDeep { for name in shell.files.list(url) { add("\(path)/\(name)") } } } else if let data = shell.files.read(url) { sources.append((path, data)) } else { missing = true; if !flags.contains("s") { _ = fail("grep", path, streams) } }
        }
        (rest.isEmpty && isDeep ? ["."] : rest).forEach(add)
        let showsName = (rest.count > 1 || isDeep || flags.contains("H")) && !flags.contains("h")
        for source in sources {
            var count = 0
            let prefix = showsName ? source.name + ":" : ""
            for (index, line) in lines(source.data).enumerated() {
                let range = NSRange(line.startIndex..., in: line)
                guard tests.contains(where: { $0.firstMatch(in: line, range: range) != nil }) != flags.contains("v") else { continue }
                found = true
                count += 1
                if flags.contains("q") { return 0 }
                if !flags.isDisjoint(with: "lLc") { if count >= limit { break }; continue }
                let number = flags.contains("n") ? "\(index + 1):" : ""
                if flags.contains("o") {
                    guard tests.count == 1 else { throw ShellUnsupported(detail: "grep -o con più modelli") }
                    for match in tests[0].matches(in: line, range: range) where match.range.length > 0 { write([prefix + number + String(line[Range(match.range, in: line)!])], streams) }
                } else { write([prefix + number + line], streams) }
                if count >= limit { break }
            }
            if flags.contains("c") { write([prefix + String(count)], streams) }
            if flags.contains("l"), count > 0 { write([source.name], streams) }
            if flags.contains("L"), count == 0 { write([source.name], streams) }
        }
        return missing ? 2 : found ? 0 : 1
    }

    private static func tee(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        let (flags, _, rest) = try options("tee", a, flags: "a"), data = streams.input.readAll()
        streams.output.write(data)
        for path in rest where path != "/dev/null" {
            let url = shell.url(path)
            guard try shell.files.write((flags.contains("a") ? shell.files.read(url) ?? Data() : Data()) + data, to: url) else { return fail("tee", path, streams) }
        }
        return 0
    }

    private static func seq(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        let numbers = a.compactMap { Int($0) }
        guard numbers.count == a.count, (1 ... 3).contains(a.count), a.count < 3 || numbers[1] != 0 else { throw ShellUnsupported(detail: "seq") }
        let first = a.count == 1 ? 1 : numbers[0], last = numbers[a.count - 1]
        let step = a.count == 3 ? numbers[1] : first <= last ? 1 : -1
        guard abs(last - first) / abs(step) < 1_000_000 else { throw ShellUnsupported(detail: "seq") }
        write(stride(from: first, through: last, by: step).map(String.init), streams)
        return 0
    }

    private static func xargs(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        var words = a[...], byNull = false, mark: String?, size = Int.max
        while let word = words.first, word.hasPrefix("-") {
            words.removeFirst()
            switch word {
            case "-0": byNull = true
            case "-r": break
            case "-I": mark = words.popFirst()
            case "-n", "-L": guard let number = words.popFirst().flatMap(Int.init), number > 0 else { throw ShellUnsupported(detail: "xargs \(word)") }; size = number
            case _ where word.hasPrefix("-I"): mark = String(word.dropFirst(2))
            case _ where word.hasPrefix("-n") && Int(word.dropFirst(2)) ?? 0 > 0: size = Int(word.dropFirst(2))!
            default: throw ShellUnsupported(detail: "xargs \(word)")
            }
        }
        let command = words.isEmpty ? ["echo"] : Array(words), text = String(decoding: streams.input.readAll(), as: UTF8.self)
        let items = byNull ? text.split(separator: "\0").map(String.init) : mark != nil ? lines(Data(text.utf8)).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } : BuildSettings.split(text)
        // Come sul Mac: senza argomenti non si esegue niente.
        var code: Int32 = 0, start = 0
        while start < items.count {
            let group = Array(items[start ..< (mark != nil ? start + 1 : min(items.count, size == .max ? items.count : start + size))])
            start += group.count
            if try shell.child(mark.map { mark in command.map { $0.replacingOccurrences(of: mark, with: group[0]) } } ?? command + group, ShellStreams(input: ShellInput(), output: streams.output, error: streams.error)) != 0 { code = 1 }
        }
        return code
    }

    private static func uname(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        guard let value = ["": "Darwin", "-s": "Darwin", "-m": "arm64", "-p": "arm"][a.joined(separator: " ")] else { throw ShellUnsupported(detail: "uname \(a.joined(separator: " "))") }
        write([value], streams)
        return 0
    }

    private static func expr(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        guard a.count >= 3, a.count % 2 == 1, stride(from: 1, to: a.count, by: 2).allSatisfy({ ["+", "-", "*", "/", "%"].contains(a[$0]) }), stride(from: 0, to: a.count, by: 2).allSatisfy({ Int64(a[$0]) != nil }) else { throw ShellUnsupported(detail: "expr") }
        var parser = ShellArithmetic(a.enumerated().map { $0 % 2 == 0 ? "(\(Int64($1)!))" : $1 }.joined(separator: " "), get: { _ in 0 }, set: { _, _ in })
        let value = try parser.evaluate()
        write([String(value)], streams)
        return value == 0 ? 1 : 0
    }

    private static func date(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        let (flags, _, rest) = try options("date", a, flags: "u")
        guard rest.count < 2, rest.first?.hasPrefix("+") ?? true else { throw ShellUnsupported(detail: "date \(rest.first ?? "")") }
        var format = String((rest.first ?? "+%a %b %e %H:%M:%S %Z %Y").dropFirst()), out = "", moment = time(nil), parts = tm()
        // `%N` esiste solo su Linux; `%s` non passa da `strftime` perché dipenderebbe dal fuso.
        format = format.replacingOccurrences(of: "%s", with: String(moment))
        if flags.contains("u") { gmtime_r(&moment, &parts) } else { localtime_r(&moment, &parts) }
        if !format.isEmpty {
            var buffer = [CChar](repeating: 0, count: 1024)
            let length = strftime(&buffer, buffer.count, format, &parts)
            out = String(decoding: buffer.prefix(length).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        write([out], streams)
        return 0
    }

    private static func digest(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        let rest = Array(a.dropFirst(2))
        guard a.first == "-a", a.count > 1, a[1] == "256" else { throw ShellUnsupported(detail: "shasum \(a.prefix(2).joined(separator: " "))") }
        for path in rest.isEmpty ? ["-"] : rest {
            guard let data = path == "-" ? streams.input.readAll() : shell.files.read(shell.url(path)) else { return fail("shasum", path, streams) }
            write([SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() + "  " + path], streams)
        }
        return 0
    }

    private static func sed(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        var scripts: [String] = [], rest: [String] = [], words = a[...], isQuiet = false, isExtended = false, suffix: String?
        while let word = words.popFirst() {
            switch word {
            case "-n": isQuiet = true
            case "-E", "-r": isExtended = true
            case "-e": guard let script = words.popFirst() else { return 1 }; scripts.append(script)
            // Il `sed` del Mac vuole sempre un'estensione, anche vuota.
            case "-i": guard let value = words.popFirst() else { return 1 }; suffix = value
            case "-ie": throw ShellUnsupported(detail: "sed -ie")
            case _ where word.hasPrefix("-i"): suffix = String(word.dropFirst(2))
            case _ where word.hasPrefix("-") && word.count > 1: throw ShellUnsupported(detail: "sed \(word)")
            default: rest.append(word)
            }
        }
        if scripts.isEmpty { guard !rest.isEmpty else { return 1 }; scripts = [rest.removeFirst()] }
        let program = try SedProgram(scripts.joined(separator: "\n"), extended: isExtended)
        guard let suffix else {
            let (data, code) = text("sed", rest, shell, streams)
            streams.output.write(program.run(data, quiet: isQuiet))
            return code
        }
        for path in rest {
            let url = shell.url(path)
            guard let data = shell.files.read(url) else { return fail("sed", path, streams) }
            if !suffix.isEmpty { _ = try shell.files.write(data, to: shell.url(path + suffix)) }
            _ = try shell.files.write(Data(program.run(data, quiet: isQuiet).utf8), to: url)
        }
        return 0
    }
}

/// Un programma per `sed` con i comandi `s`, `d`, `p`, `q`, `a`, `i`, `c`, `y`.
private struct SedProgram {
    enum Address { case line(Int), last, match(NSRegularExpression) }
    enum Action { case replace(NSRegularExpression, [Piece], global: Bool, number: Int, prints: Bool), delete, print, quit, append(String), insert(String), change(String) }
    enum Piece { case text(String), group(Int) }
    struct Command { let from: Address?; let to: Address?; let negated: Bool; let action: Action }
    private var commands: [Command] = []

    init(_ text: String, extended: Bool) throws {
        var rest = Array(text)[...]
        func bad() -> ShellUnsupported { ShellUnsupported(detail: "sed '\(text)'") }
        func until(_ end: Character, inPattern: Bool) throws -> String {
            var out = "", inSet = false
            while let c = rest.popFirst() {
                if c == "\\", let next = rest.first {
                    rest.removeFirst()
                    // Il separatore preceduto da `\` è un carattere qualunque.
                    out += next == end ? (inPattern && ".*[]^$+?(){}|".contains(end) ? "\\" : "") + String(end) : "\\\(next)"
                    continue
                }
                if c == end, !inSet { return out }
                if inPattern, c == "[", !inSet { inSet = true; out.append(c); if rest.first == "^" { out.append(rest.removeFirst()) }; if rest.first == "]" { out.append(rest.removeFirst()) }; continue }
                if c == "]" { inSet = false }
                out.append(c)
            }
            throw bad()
        }
        func address() throws -> Address? {
            guard let c = rest.first else { return nil }
            if c == "$" { rest.removeFirst(); return .last }
            if c == "/" { rest.removeFirst(); return .match(try ShellRegex.make(try until("/", inPattern: true), extended: extended)) }
            var digits = ""
            while let c = rest.first, c.isNumber { digits.append(c); rest.removeFirst() }
            if rest.first == "~" { throw bad() }
            return Int(digits).map { .line($0) }
        }
        func blanks(_ all: String = " \t") { while let c = rest.first, all.contains(c) { rest.removeFirst() } }
        while true {
            blanks(" \t\n;")
            guard !rest.isEmpty else { break }
            if rest.first == "#" { while let c = rest.first, c != "\n" { rest.removeFirst() }; continue }
            let from = try address()
            var to: Address?
            if rest.first == "," { rest.removeFirst(); to = try address(); if to == nil { throw bad() } }
            blanks()
            var negated = false
            if rest.first == "!" { negated = true; rest.removeFirst(); blanks() }
            let action: Action
            switch rest.popFirst() {
            case "d": action = .delete
            case "p": action = .print
            case "q": action = .quit
            case "s":
                guard let mark = rest.popFirst(), mark != "\n", mark != "\\" else { throw bad() }
                let pattern = try until(mark, inPattern: true), new = try until(mark, inPattern: false)
                var global = false, prints = false, ignoreCase = false, number = ""
                while let c = rest.first, "gpIi0123456789".contains(c) { rest.removeFirst(); if c == "g" { global = true } else if c == "p" { prints = true } else if c.isNumber { number.append(c) } else { ignoreCase = true } }
                guard !pattern.isEmpty else { throw bad() }
                action = .replace(try ShellRegex.make(pattern, extended: extended, ignoreCase: ignoreCase), Self.pieces(new), global: global, number: Int(number) ?? 1, prints: prints)
            case let c? where "aic".contains(c):
                blanks()
                guard rest.first == "\\" else { throw bad() }
                rest.removeFirst()
                blanks()
                if rest.first == "\n" { rest.removeFirst() }
                var line = ""
                while let c = rest.popFirst(), c != "\n" { if c == "\\", let next = rest.popFirst() { line.append(next) } else { line.append(c) } }
                action = c == "a" ? .append(line) : c == "i" ? .insert(line) : .change(line)
            default: throw bad()
            }
            commands.append(Command(from: from, to: to, negated: negated, action: action))
            blanks()
            guard rest.isEmpty || rest.first == "\n" || rest.first == ";" || { if case .append = action { true } else if case .insert = action { true } else if case .change = action { true } else { false } }() else { throw bad() }
        }
    }

    private static func pieces(_ text: String) -> [Piece] {
        var out: [Piece] = [], plain = "", rest = Array(text)[...]
        func add(_ group: Int) { if !plain.isEmpty { out.append(.text(plain)); plain = "" }; out.append(.group(group)) }
        while let c = rest.popFirst() {
            if c == "&" { add(0) } else if c == "\\", let next = rest.popFirst() { if let number = next.wholeNumberValue { add(number) } else { plain.append(next == "n" ? "\n" : next == "t" ? "\t" : next) } } else { plain.append(c) }
        }
        if !plain.isEmpty { out.append(.text(plain)) }
        return out
    }

    func run(_ data: Data, quiet: Bool) -> String {
        let lines = ShellTools.lines(data)
        var out = "", active = [Bool](repeating: false, count: commands.count)
        lines: for (index, original) in lines.enumerated() {
            var line = original, after = "", isDeleted = false, ends = false
            func matches(_ address: Address) -> Bool {
                switch address {
                case .line(let number): number == index + 1
                case .last: index == lines.count - 1
                case .match(let regex): regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
                }
            }
            for (position, command) in commands.enumerated() {
                var applies = true
                if let from = command.from, let to = command.to {
                    if active[position] { if matches(to) { active[position] = false } } else if matches(from) {
                        if case .line(let end) = to { active[position] = end > index + 1 } else { active[position] = true }
                    } else { applies = false }
                } else if let from = command.from { applies = matches(from) }
                guard applies != command.negated else { continue }
                switch command.action {
                case .delete: isDeleted = true
                case .print: out += line + "\n"
                case .quit: ends = true
                case .append(let text): after += text + "\n"
                case .insert(let text): out += text + "\n"
                case .change(let text): out += text + "\n"; isDeleted = true
                case .replace(let regex, let pieces, let global, let number, let prints):
                    // Un risultato vuoto subito dopo un altro non conta.
                    var last = -1
                    let found = regex.matches(in: line, range: NSRange(line.startIndex..., in: line)).filter { match in defer { last = NSMaxRange(match.range) }; return match.range.length > 0 || match.range.location != last }
                    guard found.count >= number else { continue }
                    var new = "", place = line.startIndex
                    for match in found[(number - 1)...].prefix(global ? found.count : 1) {
                        let range = Range(match.range, in: line)!
                        new += line[place ..< range.lowerBound]
                        for piece in pieces {
                            switch piece {
                            case .text(let text): new += text
                            case .group(let group): if group < match.numberOfRanges, let range = Range(match.range(at: group), in: line) { new += line[range] }
                            }
                        }
                        place = range.upperBound
                    }
                    line = new + line[place...]
                    if prints { out += line + "\n" }
                }
                if isDeleted || ends { break }
            }
            if !quiet, !isDeleted { out += line + "\n" }
            out += after
            if ends { break lines }
        }
        // Come sul Mac, un file che non finisce con un a capo ne riceve uno.
        return out
    }
}
