import Foundation

/// Gli strumenti di Xcode che compongono librerie già compilate: `xcodebuild -create-xcframework` e `lipo`.
///
/// Qui esistono solo le parti per iPhone: se ne manca una per il Mac o per il simulatore, che il motore non ha compilato, si salta.
enum BinaryTools {
    /// Nomi dei sistemi per cui cargo non ha compilato: vedi `RustCommands`.
    private static func isForOthers(_ path: String, _ shell: ShellInterpreter) -> Bool {
        path.split(separator: "/").contains { shell.files.skippedTargets.contains(String($0)) } || shell.files.skippedOutputs.contains(ProjectPaths.canonical(shell.url(path)))
    }

    static func xcodebuild(_ arguments: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        guard arguments.contains("-create-xcframework") else { throw ShellUnsupported(detail: "xcodebuild \(arguments.first { $0.hasPrefix("-") } ?? "")") }
        var parts: [(path: String, headers: String?)] = [], output: String?, words = arguments[...]
        while let word = words.popFirst() {
            switch word {
            case "-create-xcframework", "-allow-internal-distribution": continue
            case "-library", "-framework": parts.append((words.popFirst() ?? "", nil))
            case "-headers": if !parts.isEmpty { parts[parts.count - 1].headers = words.popFirst() }
            case "-debug-symbols": _ = words.popFirst()
            case "-output": output = words.popFirst()
            default: throw ShellUnsupported(detail: "xcodebuild -create-xcframework \(word)")
            }
        }
        func fail(_ text: String) -> Int32 { streams.error.write("error: \(text)\n"); return 70 }
        guard let output, output.hasSuffix(".xcframework") else { return fail("the output path must end with .xcframework") }
        guard !shell.files.exists(shell.url(output)) else { return fail("a file already exists at \(output)") }
        let staging = shell.files.temporaryFolder.appendingPathComponent("xcframework-\(UUID().uuidString)", isDirectory: true), fm = FileManager.default
        defer { try? fm.removeItem(at: staging) }
        var slices: [[String: Any]] = []
        for part in parts {
            guard let source = shell.files.locate(shell.url(part.path)) else {
                if isForOthers(part.path, shell) { continue }
                return fail("the path does not point to a valid library: \(part.path)")
            }
            let name = source.lastPathComponent, isFramework = source.pathExtension == "framework"
            let file = try MachOFile(isFramework ? source.appendingPathComponent(source.deletingPathExtension().lastPathComponent) : source)
            guard file.hasArm64, let system = file.system, ["ios", "ios-simulator"].contains(system) else { continue }
            let identifier = system == "ios" ? "ios-arm64" : "ios-arm64-simulator", folder = staging.appendingPathComponent(identifier, isDirectory: true)
            guard !fm.fileExists(atPath: folder.path) else { return fail("Both \(part.path) and another library represent the same platform: \(identifier)") }
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try fm.copyItem(at: source, to: folder.appendingPathComponent(name))
            var slice: [String: Any] = ["LibraryIdentifier": identifier, "LibraryPath": name, "SupportedArchitectures": ["arm64"], "SupportedPlatform": "ios"]
            if system != "ios" { slice["SupportedPlatformVariant"] = "simulator" }
            if let headers = part.headers {
                guard let found = shell.files.locate(shell.url(headers)) else { return fail("the headers path is not valid: \(headers)") }
                try fm.copyItem(at: found, to: folder.appendingPathComponent("Headers"))
                slice["HeadersPath"] = "Headers"
            }
            slices.append(slice)
        }
        guard !slices.isEmpty else { return fail("nessuna libreria per iPhone") }
        let info: [String: Any] = ["AvailableLibraries": slices, "CFBundlePackageType": "XFWK", "XCFrameworkFormatVersion": "1.0"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: staging.appendingPathComponent("Info.plist"))
        // Passa dai comandi della shell, che sanno dove si può scrivere.
        for step in [["mkdir", "-p", (output as NSString).deletingLastPathComponent.isEmpty ? "." : (output as NSString).deletingLastPathComponent], ["cp", "-R", staging.path, output]] {
            let code = try shell.child(step, streams)
            guard code == 0 else { return code }
        }
        streams.output.write("xcframework successfully written out to: \(shell.url(output).path)\n")
        return 0
    }

    /// I nomi dei simboli esterni, uno per riga: le altre forme mostrano indirizzi che qui non si leggono.
    static func nm(_ arguments: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        let (flags, _, files) = try ShellTools.options("nm", arguments, flags: "gUjuA")
        guard flags.contains("j"), flags.contains("g") || flags.contains("u"), !flags.contains("A") else { throw ShellUnsupported(detail: "nm senza -gj") }
        var code: Int32 = 0
        for path in files {
            guard let data = shell.files.read(shell.url(path)) else { code = ShellTools.fail("nm", path, streams); continue }
            let file = MachOFile(data: data)
            guard file.hasArm64 else { code = ShellTools.fail("nm", path, streams, "The file was not recognized as a valid object file"); continue }
            if files.count > 1 { streams.output.write("\n\(path):\n") }
            let symbols = file.symbols()
            for name in (flags.contains("U") ? symbols.defined : flags.contains("u") ? symbols.undefined : symbols.defined.union(symbols.undefined)).sorted() { streams.output.write(name + "\n") }
        }
        return code
    }

    static func lipo(_ arguments: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        var inputs: [String] = [], output: String?, action = "", thin = "", words = arguments[...]
        while let word = words.popFirst() {
            switch word {
            case "-create", "-info", "-archs": action = word
            case "-thin", "-extract", "-verify_arch": action = word; thin = words.popFirst() ?? ""
            case "-output", "-o": output = words.popFirst()
            case "-arch": _ = words.popFirst()
            case _ where word.hasPrefix("-"): throw ShellUnsupported(detail: "lipo \(word)")
            default: inputs.append(word)
            }
        }
        func fail(_ text: String) -> Int32 { streams.error.write("fatal error: lipo: \(text)\n"); return 1 }
        let skipped = inputs.filter { !shell.files.exists(shell.url($0)) && isForOthers($0, shell) }
        inputs.removeAll { skipped.contains($0) }
        guard !inputs.isEmpty else {
            // Anche ciò che ne deriva non c'è, e chi lo usa dopo lo salta.
            guard !skipped.isEmpty else { return fail("no input files specified") }
            if let output { shell.files.skippedOutputs.insert(ProjectPaths.canonical(shell.url(output))) }
            return 0
        }
        guard let first = shell.files.locate(shell.url(inputs[0])) else { return fail("can't open input file: \(inputs[0]) (No such file or directory)") }
        let file = try MachOFile(first)
        switch action {
        case "-info": streams.output.write("Non-fat file: \(inputs[0]) is architecture: \(file.hasArm64 ? "arm64" : "x86_64")\n"); return 0
        case "-archs": streams.output.write(file.hasArm64 ? "arm64\n" : "x86_64\n"); return 0
        case "-verify_arch": return thin == "arm64" && file.hasArm64 ? 0 : 1
        case "-create" where inputs.count > 1: throw ShellUnsupported(detail: "lipo con più processori")
        case "-thin" where thin != "arm64", "-extract" where thin != "arm64": return fail("fat input file (\(inputs[0])) does not contain the specified architecture (\(thin))")
        default:
            guard let output, file.hasArm64 else { return fail("no output file specified") }
            guard try shell.files.write(file.arm64Data(), to: shell.url(output)) else { return fail("can't create output file: \(output)") }
            return 0
        }
    }
}
