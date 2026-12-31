import Foundation

/// I comandi del compilatore C che altri programmi si aspettano di trovare (`cc`, `ar`, `libtool`, `xcrun`…), eseguiti dal motore.
///
/// Li chiamano rustc per collegare e i build script delle librerie di Rust per tradurre il codice C.
struct CompilerCommands: Sendable {
    let env: BuildEnvironment
    /// Riceve gli argomenti di un comando `clang` con un solo file.
    let clang: @Sendable ([String]) -> ToolResult
    let link: @Sendable ([String]) -> ToolResult
    /// Per i file intermedi.
    let scratch: URL

    struct Answer: Equatable { var code: Int32 = 0; var output = Data(); var error = "" }

    static let names: Set<String> = ["cc", "clang", "gcc", "c++", "clang++", "g++", "ar", "libtool", "ranlib", "xcrun", "ld", "strip", "rust-objcopy", "dsymutil", "sw_vers", "uname"]
    static func isKnown(_ program: String) -> Bool { names.contains((program as NSString).lastPathComponent) && (!program.contains("/") || program.hasPrefix("/usr/bin/") || program.hasPrefix("/bin/")) }

    /// - words: con il nome del comando. I percorsi sono relativi a `folder`.
    func run(_ words: [String], folder: URL) -> Answer {
        guard let first = words.first else { return .init(code: 127) }
        let name = (first as NSString).lastPathComponent
        do {
            var rest = try expand(Array(words.dropFirst()), folder: folder)
            switch name {
            case "cc", "clang", "gcc": return try compile(rest, isCxx: false, folder: folder)
            case "c++", "clang++", "g++": return try compile(rest, isCxx: true, folder: folder)
            case "ld": return answer(link(rest))
            case "ar": return try archive(rest, folder: folder)
            case "libtool": return try merge(rest, folder: folder)
            case "ranlib":
                for file in rest where !file.hasPrefix("-") { let url = place(file, folder); try ArchiveWriter.data(ArchiveWriter.read(Data(contentsOf: url))).write(to: url) }
                return .init()
            case "xcrun":
                while let word = rest.first, word.hasPrefix("-") {
                    rest.removeFirst()
                    switch word {
                    case "--sdk", "-sdk", "--toolchain", "-toolchain": if !rest.isEmpty { rest.removeFirst() }
                    case "--show-sdk-path", "-show-sdk-path": return .init(output: Data((env.sdk + "\n").utf8))
                    case "--show-sdk-version", "-show-sdk-version", "--show-sdk-platform-version": return .init(output: Data((env.sdkVersion + "\n").utf8))
                    case "--find", "-find", "-f":
                        guard let tool = rest.first, Self.names.contains(tool) else { return .init(code: 72, error: "xcrun: error: unable to find utility \"\(rest.first ?? "")\"\n") }
                        return .init(output: Data("/usr/bin/\(tool)\n".utf8))
                    case "--run", "-run", "-r", "--log", "-l", "--verbose", "-v", "--no-cache", "-n": continue
                    default: return .init(code: 64, error: "xcrun: error: unknown option \(word)\n")
                    }
                }
                guard let tool = rest.first, Self.isKnown(tool) else { return .init(code: 72, error: "xcrun: error: unable to find utility \"\(rest.first ?? "")\"\n") }
                return run(rest, folder: folder)
            // I simboli in più non cambiano il programma: li toglie il motore quando crea l'IPA.
            case "strip", "rust-objcopy", "dsymutil":
                let files = rest.filter { !$0.hasPrefix("-") }
                if name == "rust-objcopy", files.count == 2, files[0] != files[1] { try copy(place(files[0], folder), to: place(files[1], folder)) }
                return .init()
            case "sw_vers": return .init(output: Data("ProductName:\tmacOS\nProductVersion:\t15.0\nBuildVersion:\t24A335\n".utf8))
            case "uname": return .init(output: Data((rest.contains("-m") ? "arm64\n" : "Darwin\n").utf8))
            default: return .init(code: 127, error: "\(name): command not found\n")
            }
        } catch { return .init(code: 1, error: "\(name): error: \(OnDeviceError.describe(error))\n") }
    }

    private func place(_ path: String, _ folder: URL) -> URL { path.hasPrefix("/") ? URL(fileURLWithPath: path) : folder.appendingPathComponent(path) }
    private func answer(_ result: ToolResult) -> Answer { .init(code: result.exitCode, error: result.log) }
    private func copy(_ from: URL, to: URL) throws { try? FileManager.default.removeItem(at: to); try FileManager.default.copyItem(at: from, to: to) }

    /// `@file` contiene altri argomenti: rustc lo usa quando sono tanti.
    private func expand(_ words: [String], folder: URL) throws -> [String] {
        try words.flatMap { word -> [String] in
            guard word.hasPrefix("@"), let text = try? String(contentsOf: place(String(word.dropFirst()), folder), encoding: .utf8) else { return [word] }
            var list: [String] = [], current: String?, quote: Character?, escapes = false
            for character in text {
                if escapes { current = (current ?? "") + String(character); escapes = false } else if character == "\\", quote != "'" { escapes = true; current = current ?? "" } else if let open = quote {
                    if character == open { quote = nil } else { current = (current ?? "") + String(character) }
                } else if character == "\"" || character == "'" { quote = character; current = current ?? "" } else if character.isWhitespace {
                    if let done = current { list.append(done); current = nil }
                } else { current = (current ?? "") + String(character) }
            }
            guard quote == nil, !escapes else { throw OnDeviceError("\(word): virgolette non chiuse.") }
            if let current { list.append(current) }
            return list
        }
    }

    // MARK: cc

    /// Opzioni seguite da un valore separato, che riguardano la traduzione.
    private static let paired: Set<String> = ["-I", "-D", "-U", "-include", "-imacros", "-isystem", "-iquote", "-idirafter", "-iframework", "-MF", "-MT", "-MQ", "-Xclang", "-mllvm", "-iprefix", "-iwithprefix",
                                             "--param", "-iwithprefixbefore", "-iwithsysroot", "-isystem-after", "-ivfsoverlay", "-include-pch", "-cxx-isystem", "-Xpreprocessor", "-serialize-diagnostics", "--serialize-diagnostics"]
    private static let sources: Set<String> = ["c", "m", "mm", "cc", "cpp", "cxx", "c++", "C", "s", "S", "i", "ii"]
    /// Librerie che fanno parte di quella di sistema.
    private static let system: Set<String> = ["System", "c", "m", "pthread", "dl", "gcc_s", "gcc", "clang_rt.ios"]

    private func compile(_ words: [String], isCxx: Bool, folder: URL) throws -> Answer {
        if words.contains("--version") || words == ["-v"] { return .init(output: Data("Apple clang version 21.0.0 (clang-2100.0.0)\nTarget: arm64-apple-ios\(env.minOS)\nThread model: posix\nInstalledDir: /usr/bin\n".utf8)) }
        if words.contains("-dumpmachine") { return .init(output: Data("arm64-apple-ios\(env.minOS)\n".utf8)) }
        if words.contains("-dumpversion") { return .init(output: Data("21.0.0\n".utf8)) }
        if words.contains("-print-search-dirs") { return .init(output: Data("programs: =/usr/bin\nlibraries: =\(env.resourceDir)/clang\n".utf8)) }

        var flags: [String] = [], inputs: [(path: String, language: String?)] = [], linking: [String] = [], output: String?, mode = "", language: String?, isLibrary = false, endsOptions = false
        var rest = words[...]
        func next(_ option: String) throws -> String { guard let value = rest.popFirst() else { throw OnDeviceError("argument to '\(option)' is missing") }; return value }
        while let word = rest.popFirst() {
            if endsOptions || !word.hasPrefix("-") || word == "-" {
                // Gli oggetti restano nell'ordine in cui sono scritti, insieme alle opzioni del linker.
                if Self.sources.contains((word as NSString).pathExtension) || language != nil || word == "-" { inputs.append((word, language)); linking.append("\u{0}\(inputs.count - 1)") } else { linking.append(place(word, folder).path) }
                continue
            }
            switch word {
            case "--": endsOptions = true
            case "-c", "-E", "-S", "-fsyntax-only": mode = word
            case "-o": output = try next(word)
            case "-x": let value = try next(word); language = value == "none" ? nil : value
            // Quelle giuste le sa il motore. Chi chiede un altro sistema lo sta facendo per errore, o per un programma da eseguire qui.
            case "-target", "-arch", "-isysroot", "--sysroot", "-mllvm-target": _ = try next(word)
            case _ where word.hasPrefix("--target=") || word.hasPrefix("--sysroot=") || word.hasPrefix("-mios-version-min=") || word.hasPrefix("-miphoneos-version-min=") || word.hasPrefix("-mmacosx-version-min=") || word.hasPrefix("-mmacos-version-min=")
                || word.hasPrefix("-mios-simulator-version-min="): break
            case "-dynamiclib", "-shared", "-bundle": isLibrary = true
            case "-nodefaultlibs", "-nostartfiles", "-nostdlib", "-pie", "-no-pie", "-rdynamic", "-pipe", "-static-libgcc", "-lto_library", "-headerpad_max_install_names": break
            case "-Xlinker", "-Xassembler": let value = try next(word); if word == "-Xlinker" { linking.append(value) }
            case "-framework", "-weak_framework", "-install_name", "-current_version", "-compatibility_version", "-exported_symbols_list", "-force_load", "-u", "-rpath", "-undefined": linking += [word, try next(word)]
            case "-L", "-F": let path = try next(word); linking.append(word + place(path, folder).path); if word == "-F" { flags.append("-F" + place(path, folder).path) }
            case _ where word.hasPrefix("-Wl,"): linking += word.dropFirst(4).split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            case _ where word.hasPrefix("-L"): linking.append("-L" + place(String(word.dropFirst(2)), folder).path)
            case _ where word.hasPrefix("-l"): linking.append(word)
            case "-dead_strip", "-ObjC", "-all_load": linking.append(word)
            case _ where Self.paired.contains(word): flags += [word, try next(word)]
            case _ where word.hasPrefix("-fuse-ld=") || word.hasPrefix("-flto") || word.hasPrefix("-B"): break
            default: flags.append(word)
            }
        }
        guard !inputs.isEmpty || linking.contains(where: { !$0.hasPrefix("-") }) else { return .init(code: 1, error: "clang: error: no input files\n") }

        /// Traduce un file solo.
        func translate(_ input: (path: String, language: String?), to target: String, mode: String) throws -> ToolResult {
            guard mode != "-fsyntax-only" else { return try command(input, to: target, mode: mode) }
            // Quello di prima non deve passare per nuovo. L'uscita può anche essere `/dev/null`: quello resta.
            if (try? FileManager.default.attributesOfItem(atPath: target)[.type] as? FileAttributeType) == .typeRegular { try? FileManager.default.removeItem(atPath: target) }
            let result = try command(input, to: target, mode: mode)
            guard result.succeeded, !FileManager.default.fileExists(atPath: target) else { return result }
            // Chi ha chiamato lo scoprirebbe più tardi, senza capire quale file manca.
            return .init(exitCode: 1, log: result.log + "\(input.path): error: il compilatore non ha creato \((target as NSString).lastPathComponent)\n")
        }

        func command(_ input: (path: String, language: String?), to target: String, mode: String, extra: [String] = []) throws -> ToolResult {
            let kind = (input.path as NSString).pathExtension
            let known = input.language ?? ["mm": "objective-c++", "m": "objective-c", "s": "assembler", "S": "assembler-with-cpp", "c": isCxx ? "c++" : nil].first { $0.key == kind }?.value
            let hasCxx = known?.contains("c++") ?? (["cc", "cpp", "cxx", "c++", "C", "ii"].contains(kind))
            if known?.hasPrefix("assembler") == true, mode == "-c" { return try assemble(input, isPlain: known == "assembler", to: target) }
            // Le opzioni del motore per prime: quelle di chi chiama possono cambiarle.
            return clang(BuildArgs.base(env) + (hasCxx ? ["-stdlib++-isystem", BuildArgs.cxxHeaders(env)] : []) + flags.map { flag in
                ["-I", "-F"].first { flag.hasPrefix($0) && flag.count > 2 }.map { $0 + place(String(flag.dropFirst(2)), folder).path } ?? flag
            } + ["-working-directory", folder.path] + (known.map { ["-x", $0] } ?? []) + (mode.isEmpty ? [] : [mode]) + extra + [place(input.path, folder).path, "-o", target])
        }

        /// Come in `NativeCompiler`: vedi `Assembly`.
        func assemble(_ input: (path: String, language: String?), isPlain: Bool, to target: String) throws -> ToolResult {
            let text = try temporary("s"), wrapped = try temporary("c")
            defer { for file in [text, wrapped] { try? FileManager.default.removeItem(at: file) } }
            var log = "", source = place(input.path, folder)
            if !isPlain {
                let step = try command((input.path, "assembler-with-cpp"), to: text.path, mode: "-E", extra: ["-P"])
                log = step.log; source = text
                guard step.succeeded else { return step }
            }
            guard let content = try? String(contentsOf: source, encoding: .utf8) else { return .init(exitCode: 1, log: log + "\(input.path): error: no such file or directory\n") }
            try Assembly.wrap(content).write(to: wrapped, atomically: true, encoding: .utf8)
            let result = clang(BuildArgs.assembled(wrapped.path, flags: Assembly.processor(flags), env: env, object: target))
            if result.succeeded, Assembly.keepsTogether(content) { try Assembly.join(URL(fileURLWithPath: target)) }
            return .init(exitCode: result.exitCode, log: log + result.log.replacingOccurrences(of: wrapped.path, with: input.path))
        }

        if !mode.isEmpty {
            guard output == nil || inputs.count == 1 else { return .init(code: 1, error: "clang: error: cannot specify -o when generating multiple output files\n") }
            var result = Answer()
            for input in inputs {
                let base = ((input.path as NSString).lastPathComponent as NSString).deletingPathExtension
                if mode == "-E", output == nil || output == "-" {
                    // Il risultato va sull'uscita, che qui raccoglie solo chi ha chiamato.
                    let file = try temporary("i")
                    defer { try? FileManager.default.removeItem(at: file) }
                    let step = try translate(input, to: file.path, mode: mode)
                    result = .init(code: max(result.code, step.exitCode), output: result.output + ((try? Data(contentsOf: file)) ?? Data()), error: result.error + step.log)
                    continue
                }
                let step = try translate(input, to: place(output ?? base + (mode == "-S" ? ".s" : ".o"), folder).path, mode: mode)
                result = .init(code: max(result.code, step.exitCode), error: result.error + step.log)
            }
            return result
        }

        // Senza `-c` si collega. I sorgenti si traducono prima, in file intermedi.
        var objects: [URL] = [], log = ""
        defer { objects.forEach { try? FileManager.default.removeItem(at: $0) } }
        for input in inputs {
            objects.append(try temporary("o"))
            let step = try translate(input, to: objects.last!.path, mode: "-c")
            log += step.log
            guard step.succeeded else { return .init(code: step.exitCode, error: log) }
        }
        let result = link(try linkArguments(linking.map { $0.hasPrefix("\u{0}") ? objects[Int($0.dropFirst())!].path : $0 }, isLibrary: isLibrary, output: place(output ?? "a.out", folder)))
        return .init(code: result.exitCode, error: log + result.log)
    }

    private func temporary(_ kind: String) throws -> URL {
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        return scratch.appendingPathComponent("\(UUID().uuidString).\(kind)")
    }

    /// Ciò che si collega qui sono i programmi e le macro da eseguire durante la compilazione. Li mette in memoria l'app, che cerca i simboli
    /// allora: una libreria di sistema senza il suo elenco nell'SDK del telefono si può saltare.
    private func linkArguments(_ words: [String], isLibrary: Bool, output: URL) throws -> [String] {
        let folders = words.filter { $0.hasPrefix("-L") }.map { String($0.dropFirst(2)) } + [env.sdk + "/usr/lib", env.sdk + "/usr/lib/swift"]
        let frameworks = words.filter { $0.hasPrefix("-F") }.map { String($0.dropFirst(2)) } + [env.sdk + "/System/Library/Frameworks"]
        func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }
        var kept: [String] = [], rest = words[...]
        while let word = rest.popFirst() {
            switch word {
            case "-framework", "-weak_framework":
                guard let name = rest.popFirst() else { break }
                if frameworks.contains(where: { exists("\($0)/\(name).framework") }) { kept += [word, name] }
            case "-undefined", "-platform_version", "-syslibroot": rest = rest.dropFirst(word == "-platform_version" ? 3 : 1)
            case _ where word.hasPrefix("-l"):
                let name = String(word.dropFirst(2))
                if !Self.system.contains(name), folders.contains(where: { folder in [".a", ".tbd", ".dylib"].contains { exists("\(folder)/lib\(name)\($0)") } }) { kept.append(word) }
            default: kept.append(word)
            }
        }
        return BuildArgs.linkMacro(objects: kept, output: output.path, isProgram: !isLibrary, frameworks: [], libraries: [], env: env)
    }

    // MARK: ar, libtool

    private func members(_ files: [String], _ folder: URL) throws -> [ArchiveWriter.Member] {
        try files.map { file in
            let url = place(file, folder)
            guard let data = try? Data(contentsOf: url) else { throw OnDeviceError("\(file): No such file or directory") }
            return .init(name: url.lastPathComponent, data: data)
        }
    }

    private func archive(_ words: [String], folder: URL) throws -> Answer {
        guard let operation = words.first.map({ $0.hasPrefix("-") ? String($0.dropFirst()) : $0 }), words.count > 1 else { return .init(code: 1, error: "usage: ar [options] archive file ...\n") }
        if operation == "-version" { return .init(output: Data("Apple ar\n".utf8)) }
        let file = place(words[1], folder), old = try (try? Data(contentsOf: file)).map(ArchiveWriter.read) ?? [], names = Array(words.dropFirst(2))
        var list = old
        if operation.contains("q") { list += try members(names, folder) } else if operation.contains("r") {
            for member in try members(names, folder) { if let index = list.firstIndex(where: { $0.name == member.name }) { list[index] = member } else { list.append(member) } }
        } else if operation.contains("d") { list.removeAll { names.contains($0.name) } } else if operation.contains("t") {
            return .init(output: Data(old.map { $0.name + "\n" }.joined().utf8))
        } else if operation.contains("x") {
            for member in old where names.isEmpty || names.contains(member.name) {
                guard AssetName.isPlainName(member.name) else { throw OnDeviceError("nome non valido nella libreria.") }
                try member.data.write(to: folder.appendingPathComponent(member.name))
            }
            return .init()
        } else if !operation.contains("s") { return .init(code: 1, error: "ar: error: unknown option \(operation)\n") }
        try ArchiveWriter.data(list).write(to: file)
        return .init()
    }

    /// `libtool -static` unisce oggetti e librerie in una libreria sola.
    private func merge(_ words: [String], folder: URL) throws -> Answer {
        var output: String?, files: [String] = [], isStatic = false, rest = words[...]
        while let word = rest.popFirst() {
            switch word {
            case "-static": isStatic = true
            case "-o": output = rest.popFirst()
            case "-arch_only", "-syslibroot": _ = rest.popFirst()
            case "-filelist":
                let list = (rest.popFirst() ?? "").split(separator: ",", maxSplits: 1).map(String.init)
                let text = try String(contentsOf: place(list.first ?? "", folder), encoding: .utf8)
                files += text.split(separator: "\n").map { list.count > 1 ? "\(list[1])/\($0)" : String($0) }
            case _ where word.hasPrefix("-"): continue
            default: files.append(word)
            }
        }
        guard isStatic, let output else { return .init(code: 1, error: "libtool: error: solo -static con -o\n") }
        let list = try files.flatMap { file -> [ArchiveWriter.Member] in
            let one = try members([file], folder)
            return one[0].data.starts(with: Data("!<arch>\n".utf8)) ? try ArchiveWriter.read(one[0].data) : one
        }
        try ArchiveWriter.data(list).write(to: place(output, folder))
        return .init()
    }

    /// Per la tabella dei processi: scrive sulle uscite del programma.
    var program: ProcessTable.Program {
        .init(startsOthers: false) { launch, _ in
            let answer = run(launch.arguments.isEmpty ? [launch.program] : launch.arguments, folder: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
            FileHandle.standardOutput.write(answer.output)
            FileHandle.standardError.write(Data(answer.error.utf8))
            return answer.code
        }
    }
}
