import CryptoKit
import Foundation
import OnDeviceRun
#if os(iOS)
import os
#endif

/// rustc e cargo dentro all'app: si comportano come se si avviassero a vicenda, e avviano il compilatore C del motore e i programmi appena compilati.
final class RustToolchain: @unchecked Sendable {
    /// La cartella `rust` dell'app, con la libreria standard già compilata. rustc la trova da `--sysroot`.
    let root: URL
    let table: ProcessTable
    private let starters: [String: UnsafeMutableRawPointer]
    private static let lock = NSLock()
    /// Le due librerie non si possono caricare due volte: una volta caricate restano.
    nonisolated(unsafe) private static var loaded: [String: RustLibrary] = [:]

    static let version = "1.101.0"

    struct Outcome { let code: Int32; let output, messages: String }

    /// Dove cargo crede che stiano i programmi. Non esistono come file eseguibili: li riconosce `table`.
    static let rustcPath = "/usr/bin/rustc", cargoPath = "/usr/bin/cargo"

    /// Ciò che cargo e i build script trovano nell'ambiente.
    /// - home: dove restano i pacchetti scaricati.
    static func environment(home: URL, sdk: String?, certificates: String? = nil) throws -> [String: String] {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        // Cargo dice così a chi avvia quanti lavori può fare insieme. Con un file di questo tipo lo comunica senza bisogno di `fork`, che qui non c'è.
        // È vuoto: un lavoro alla volta.
        let turns = home.appendingPathComponent("turni")
        if mkfifo(turns.path, 0o600) != 0, errno != EEXIST { throw OnDeviceError("Non si può preparare cargo: \(String(cString: strerror(errno)))") }
        var result = ["CARGO_HOME": home.path, "CARGO": cargoPath, "RUSTC": rustcPath, "PATH": "/usr/bin:/bin", "MAKEFLAGS": "-j --jobserver-auth=fifo:\(turns.path)",
                      "CARGO_TERM_COLOR": "never", "CARGO_TERM_PROGRESS_WHEN": "never", "CARGO_INCREMENTAL": "0", "LANG": "en_US.UTF-8"]
        result["SDKROOT"] = sdk
        result["CARGO_HTTP_CAINFO"] = certificates
        return result
    }

    static func load(_ file: URL, entry: String) throws -> RustLibrary {
        try lock.withLock {
            if let ready = loaded[file.path] { return ready }
            let library = try RustLibrary(file, entry: entry)
            loaded[file.path] = library
            return library
        }
    }

    /// I turni con cui rustc usa più processori insieme. Non sono quelli di cargo, che di programmi ne avvia uno alla volta. rustc legge dove sono una
    /// volta sola, quindi valgono finché l'app è aperta.
    private static let turns: (path: String, file: Int32) = {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("odk-turni-\(getpid())").path
        unlink(path)
        guard mkfifo(path, 0o600) == 0 else { return (path, -1) }
        return (path, open(path, O_RDWR | O_NONBLOCK | O_CLOEXEC))
    }()

    /// Ogni parte compilata insieme alle altre occupa memoria, e su iPhone chi ne usa troppa viene chiuso.
    /// - available: quanta ne può ancora usare l'app, se si sa. Un progetto grande arriva a 1,8 GB con tre turni in più.
    static func extraTurns(processors: Int = ProcessInfo.processInfo.activeProcessorCount, memory: UInt64 = ProcessInfo.processInfo.physicalMemory, available: Int? = availableMemory()) -> Int {
        let wanted = min(processors - 1, memory > 7 << 30 ? 3 : memory > 5 << 30 ? 2 : 1)
        return max(0, min(wanted, available.map { $0 / (600 << 20) - 1 } ?? wanted))
    }

    private static func availableMemory() -> Int? {
        #if os(iOS) && !targetEnvironment(simulator)
        let left = os_proc_available_memory()
        return left > 0 ? left : nil
        #else
        return nil
        #endif
    }

    /// Un compilatore fermato a metà non restituisce i suoi: si ricomincia sempre da quelli giusti.
    private static func refillTurns() {
        guard turns.file >= 0 else { return }
        var old = [UInt8](repeating: 0, count: 64)
        while read(turns.file, &old, old.count) > 0 {}
        let new = [UInt8](repeating: UInt8(ascii: "+"), count: extraTurns())
        _ = write(turns.file, new, new.count)
    }

    /// rustc cambia `PATH` a chi collega e a chi toglie i simboli. Se poi li chiama solo per nome, la libreria standard di Rust li avvia con `fork`, che qui
    /// non c'è: con il percorso intero no. I simboli li toglie il motore, quando crea l'IPA.
    static func adapted(_ words: [String]) -> [String] {
        func option(_ text: String) -> String {
            if text.hasPrefix("strip=") { return "strip=none" }
            let name = String(text.dropFirst("linker=".count))
            return text.hasPrefix("linker=") && CompilerCommands.names.contains(name) ? "linker=/usr/bin/" + name : text
        }
        guard let first = words.first else { return words }
        var result = [first, "-Clinker=/usr/bin/cc"], isOption = false
        for word in words.dropFirst() {
            let short = ["-C", "--codegen="].first { word.hasPrefix($0) && word.count > $0.count }
            result.append(isOption ? option(word) : short.map { $0 + option(String(word.dropFirst($0.count))) } ?? word)
            isOption = !isOption && (word == "-C" || word == "--codegen")
        }
        return result
    }

    static func compile(_ rustc: ProcessTable.Program, root: URL) -> ProcessTable.Program {
        .init(startsOthers: true) { launch, isCancelled in
            var launch = launch
            launch.arguments = adapted(launch.arguments)
            if !launch.arguments.contains(where: { $0.hasPrefix("--sysroot") }) { launch.arguments.insert("--sysroot=" + root.path, at: min(1, launch.arguments.count)) }
            if turns.file >= 0 {
                refillTurns()
                for key in ["CARGO_MAKEFLAGS", "MAKEFLAGS"] {
                    launch.environment[key] = "-j --jobserver-auth=fifo:\(turns.path)"
                    setenv(key, launch.environment[key]!, 1)
                }
            }
            return rustc.run(launch, isCancelled)
        }
    }

    /// - rustc: il compilatore, a cui si aggiunge da sé la cartella della libreria standard.
    init(root: URL, cargo: RustLibrary, rustc: ProcessTable.Program, commands: CompilerCommands, built: @escaping @Sendable (URL) -> ProcessTable.Program? = RustToolchain.built) {
        self.root = root
        starters = cargo.starters
        let cargo = cargo.program, compiler = commands.program
        let compile = Self.compile(rustc, root: root)
        table = ProcessTable { launch in
            switch launch.program {
            case Self.rustcPath, "rustc": return compile
            case Self.cargoPath, "cargo": return cargo
            case _ where CompilerCommands.isKnown(launch.program): return compiler
            default:
                // Un build script, o un altro programma appena compilato.
                let folder = URL(fileURLWithPath: launch.folder ?? FileManager.default.currentDirectoryPath, isDirectory: true)
                let file = launch.program.hasPrefix("/") ? URL(fileURLWithPath: launch.program) : folder.appendingPathComponent(launch.program)
                return launch.program.contains("/") ? built(file) : nil
            }
        }
        RustLibrary.answer(with: table, plugins: Self.plugins)
    }

    /// Un programma per arm64 appena creato, che iOS non avvierebbe.
    static func built(_ file: URL) -> ProcessTable.Program? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 16), ProgramRunner.isProgram(head) else { return nil }
        return .init(startsOthers: true) { launch, isCancelled in ProgramRunner.run(file, arguments: launch.arguments, isCancelled: isCancelled) }
    }

    /// La prima cosa che i due programmi fanno: dire la loro versione. Se il telefono ne ferma uno, nel registro si vede quale.
    func greet(folder: URL, environment: [String: String]) throws {
        for (program, word) in [(Self.cargoPath, "-V"), (Self.rustcPath, "-V")] {
            let result = try run(program, [word], folder: folder, environment: environment) { _ in }
            BuildLog.note(result.output.trimmingCharacters(in: .whitespacesAndNewlines))
            guard result.code == 0 else { throw OnDeviceError("\((program as NSString).lastPathComponent) non si avvia (codice \(result.code)): \(result.messages)") }
        }
    }

    /// Esegue cargo in una cartella. `onLine` riceve ogni riga appena scritta.
    func cargo(_ arguments: [String], folder: URL, environment: [String: String], onLine: @escaping @Sendable (String) -> Void) throws -> Outcome {
        try run(Self.cargoPath, arguments, folder: folder, environment: environment, onLine: onLine)
    }

    /// - onLine: riceve i messaggi, non l'uscita vera e propria.
    func run(_ program: String, _ arguments: [String], folder: URL, environment: [String: String], onLine: @escaping @Sendable (String) -> Void) throws -> Outcome {
        ProgramSymbols.setStarters(starters)
        defer { ProgramSymbols.setStarters([:]) }
        // Se una macro si ferma con un errore, il compilatore che la usava non può andare avanti.
        odrun_fallback = { _, message in RustToolchain.abandon(message.map { String(cString: $0) } ?? "") }
        defer { odrun_fallback = nil }
        var ends: [Int32] = [0, 0, 0, 0]
        guard ends.withUnsafeMutableBufferPointer({ pipe($0.baseAddress!) == 0 && pipe($0.baseAddress! + 2) == 0 }) else { throw OnDeviceError("Non si può avviare cargo: \(String(cString: strerror(errno)))") }
        let number = table.spawn(.init(program: program, arguments: [program] + arguments, environment: environment, folder: folder.path), files: [-1, ends[1], ends[3]])
        close(ends[1]); close(ends[3])
        guard number > 0 else { close(ends[0]); close(ends[2]); throw OnDeviceError("Non si può avviare cargo: \(String(cString: strerror(-number)))") }
        let reader = Reader(ends[0]) { _ in }, messages = Reader(ends[2]) { line in
            BuildLog.note("› " + line)
            onLine(line)
        }
        while true {
            let end = table.wait(number, options: WNOHANG)
            if end.result != 0 {
                let output = reader.finish(), messages = messages.finish()
                if Task.isCancelled { throw CancellationError() }
                if let problem = ProgramRunner.problem { onLine("error: " + problem); ProgramRunner.problem = nil }
                return Outcome(code: end.status & 0x7F == 0 ? end.status >> 8 & 0xFF : 128 + end.status & 0x7F, output: output, messages: messages)
            }
            if Task.isCancelled { table.stop() }
            usleep(20_000)
        }
    }

    /// Legge l'uscita mentre cargo lavora: altrimenti, riempito il tubo, si fermerebbe.
    private final class Reader: @unchecked Sendable {
        private let done = DispatchSemaphore(value: 0)
        private var text = Data()
        private static let limit = 4 << 20
        init(_ file: Int32, onLine: @escaping @Sendable (String) -> Void) {
            Thread { [self] in
                var line = Data(), bytes = [UInt8](repeating: 0, count: 1 << 14)
                while true {
                    let count = read(file, &bytes, bytes.count)
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else { break }
                    if text.count < Self.limit { text.append(contentsOf: bytes[..<count]) }
                    for byte in bytes[..<count] {
                        if byte == UInt8(ascii: "\n") { onLine(String(decoding: line, as: UTF8.self)); line.removeAll(keepingCapacity: true) } else { line.append(byte) }
                    }
                }
                if !line.isEmpty { onLine(String(decoding: line, as: UTF8.self)) }
                close(file)
                done.signal()
            }.start()
        }
        func finish() -> String { done.wait(); return String(decoding: text, as: UTF8.self) }
    }

    // MARK: Macro procedurali

    private static func abandon(_ message: String) -> Bool {
        guard let table = RustLibrary.currentTable, let name = table.current?.program, name == rustcPath || name == "rustc" else { return false }
        FileHandle.standardError.write(Data("error: una macro procedurale si è fermata: \(message)\n".utf8))
        table.leave(134)
        return true
    }

    private static let macros = Macros()
    /// Restano in memoria: il compilatore non le toglie mai, e la stessa macro serve a molti pacchetti.
    private final class Macros: @unchecked Sendable {
        private let lock = NSLock()
        private var images: [String: OpaquePointer] = [:]

        func open(_ path: String) throws -> UnsafeMutableRawPointer {
            lock.lock()
            defer { lock.unlock() }
            let data = try Data(contentsOf: URL(fileURLWithPath: path)), key = "\(path) \(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())"
            if let ready = images[key] { return UnsafeMutableRawPointer(ready) }
            guard odrun_is_available() else { throw OnDeviceError("Le macro procedurali si eseguono solo su un processore arm64.") }
            var message = [CChar](repeating: 0, count: 256)
            let image = data.withUnsafeBytes { odrun_load($0.baseAddress, data.count, { symbol, _ in symbol.flatMap { ProgramSymbols.address(of: $0) } }, nil, &message) }
            guard let image else { throw OnDeviceError(message.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }) }
            if let problem = MacroHost.problem(odrun_initialize(image)) { throw OnDeviceError(problem) }
            images[key] = image
            return UnsafeMutableRawPointer(image)
        }
    }

    static let plugins = RustLibrary.Plugins(open: { try macros.open($0) }, symbol: { odrun_symbol(OpaquePointer($0), "_" + $1) })
}
