import Foundation

/// Il compilatore di Rust incluso nell'app: due librerie caricate solo quando serve (vedi OnDevice/rust).
public enum RustRuntime {
    struct Place: Sendable {
        /// L'archivio con la libreria standard, e dove si estrae: contiene file che chi rifirma l'app scambierebbe per programmi.
        let archive: URL?
        let root, rustc, cargo: URL, home: URL, certificates: URL?
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var place: Place?
    /// Per le prove: chi compila al posto della libreria.
    nonisolated(unsafe) static var testCompiler: (rustc: ProcessTable.Program, built: @Sendable (URL) -> ProcessTable.Program?, environment: [String: String])?

    /// - standard: l'archivio con la libreria standard; rustc, cargo: le librerie dinamiche; certificates: le autorità di cui fidarsi per scaricare;
    ///   support: una cartella che resta tra una compilazione e l'altra, con i pacchetti scaricati.
    public static func use(standard: URL, rustc: URL, cargo: URL, certificates: URL, support: URL) {
        lock.withLock { place = Place(archive: standard, root: support.appendingPathComponent("rust", isDirectory: true), rustc: rustc, cargo: cargo, home: support.appendingPathComponent("cargo", isDirectory: true), certificates: certificates) }
    }

    /// Con la libreria standard già estratta.
    static func use(root: URL, rustc: URL, cargo: URL, home: URL) { lock.withLock { place = Place(archive: nil, root: root, rustc: rustc, cargo: cargo, home: home, certificates: nil) } }

    /// Estrae la libreria standard, se non è già quella di questa versione dell'app.
    static func prepare(_ place: Place) throws {
        guard let archive = place.archive else { return }
        let fm = FileManager.default, note = place.root.appendingPathComponent(".versione"), stamp = ToolchainInfo.fileStamp(archive)
        guard (try? String(contentsOf: note, encoding: .utf8)) != stamp else { return }
        BuildLog.note("estraggo la libreria standard di Rust")
        try fm.createDirectory(at: place.root.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = try PackageArchive.extract(archive: archive, to: place.root, limits: PackageLimits(compressedBytes: 400 << 20, extractedBytes: 1 << 30))
        try stamp.write(to: note, atomically: true, encoding: .utf8)
    }

    static var current: Place? {
        lock.withLock { place.flatMap { place in [place.archive ?? place.root, place.cargo].allSatisfy { FileManager.default.fileExists(atPath: $0.path) } && (testCompiler != nil || FileManager.default.fileExists(atPath: place.rustc.path)) ? place : nil } }
    }
    public static var isAvailable: Bool { current != nil }

    static func toolchain(_ commands: CompilerCommands) throws -> RustToolchain {
        guard let place = current else { throw ShellUnsupported(detail: "il compilatore di Rust") }
        try prepare(place)
        let cargo = try RustToolchain.load(place.cargo, entry: "odk_cargo")
        if let test = testCompiler { return RustToolchain(root: place.root, cargo: cargo, rustc: test.rustc, commands: commands, built: test.built) }
        return RustToolchain(root: place.root, cargo: cargo, rustc: try RustToolchain.load(place.rustc, entry: "odk_rustc").program, commands: commands)
    }
}

/// I comandi `cargo`, `rustc` e `rustup` per gli script di un progetto.
final class RustCommands {
    private let commands: CompilerCommands
    private let onLine: @Sendable (String) -> Void
    private var toolchain: RustToolchain?
    static let target = "aarch64-apple-ios"
    static let names: Set<String> = ["cargo", "rustup", "rustc"]

    init(commands: CompilerCommands, onLine: @escaping @Sendable (String) -> Void) { self.commands = commands; self.onLine = onLine }

    func run(_ name: String, _ arguments: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        var arguments = arguments
        switch name {
        case "rustup":
            // Il compilatore è uno solo ed è già pronto.
            if arguments.starts(with: ["show"]) || arguments.starts(with: ["target", "list"]) { streams.output.write("\(Self.target)\(arguments.contains("list") ? " (installed)" : "")\n") }
            if arguments.first == "run", arguments.count > 2 { return try run(arguments[2], Array(arguments.dropFirst(3)), shell, streams) }
            return 0
        case "rustc", "cargo": break
        default: throw ShellUnsupported(detail: "il comando \(name)")
        }
        if let channel = arguments.first, channel.hasPrefix("+") {
            guard !channel.contains("nightly") else { throw ShellUnsupported(detail: "\(name) \(channel)") }
            arguments.removeFirst()
        }
        // Per gli altri sistemi manca la libreria standard, e su iPhone il risultato non servirebbe.
        if name == "cargo", let other = Self.targets(arguments).first(where: { $0 != Self.target }) {
            let kept = Self.removing(other, from: arguments)
            shell.files.skippedTargets.insert(other)
            onLine("cargo per \(other) saltato: serve solo quello per iPhone.")
            if Self.targets(kept).isEmpty { return 0 }
            return try run(name, kept, shell, streams)
        }
        guard let place = RustRuntime.current else { throw ShellUnsupported(detail: "il comando \(name)") }
        let isNew = toolchain == nil, tools = try toolchain ?? RustRuntime.toolchain(commands)
        toolchain = tools
        var environment = try RustToolchain.environment(home: place.home, sdk: commands.env.sdk, certificates: place.certificates?.path)
        // Quelle scelte dallo script valgono; quelle da cui dipende il funzionamento qui dentro no.
        for (key, value) in shell.environmentForPrograms where !["PATH", "HOME", "TMPDIR", "CARGO_HOME", "RUSTUP_HOME", "MAKEFLAGS", "SDKROOT", "RUSTC", "CARGO", "CC", "CXX", "AR", "CARGO_HTTP_CAINFO"].contains(key) { environment[key] = value }
        environment["IPHONEOS_DEPLOYMENT_TARGET"] = environment["IPHONEOS_DEPLOYMENT_TARGET"] ?? commands.env.minOS
        if let test = RustRuntime.testCompiler { environment.merge(test.environment) { $1 } }
        if isNew { try tools.greet(folder: shell.folder, environment: environment) }
        let result = name == "cargo" ? try tools.cargo(arguments, folder: shell.folder, environment: environment, onLine: onLine) : try tools.run(RustToolchain.rustcPath, arguments, folder: shell.folder, environment: environment, onLine: onLine)
        // `cargo metadata` e simili rispondono sull'uscita; i messaggi vanno su quella degli errori.
        streams.output.write(result.output)
        streams.error.write(result.messages)
        return result.code
    }

    static func targets(_ arguments: [String]) -> [String] {
        arguments.indices.compactMap { index in
            if arguments[index].hasPrefix("--target=") { return String(arguments[index].dropFirst(9)) }
            return arguments[index] == "--target" && index + 1 < arguments.count ? arguments[index + 1] : nil
        }
    }

    private static func removing(_ target: String, from arguments: [String]) -> [String] {
        var result: [String] = [], words = arguments[...]
        while let word = words.popFirst() {
            if word == "--target=" + target { continue }
            if word == "--target", words.first == target { words.removeFirst(); continue }
            result.append(word)
        }
        return result
    }
}
