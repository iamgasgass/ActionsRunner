import Foundation

/// Ponte verso ToolchainKit, fornito dall'app: compilatore e linker girano nello stesso processo.
public struct Toolchain: Sendable {
    public typealias Tool = @Sendable (_ arguments: [String], _ logPath: String) -> Int32

    /// Un comando `clang` per ogni elenco di argomenti, al massimo `threads` insieme; ognuno scrive la sua diagnostica nel log con lo stesso indice.
    public typealias Clang = @Sendable (_ commands: [[String]], _ logs: [String], _ threads: Int) -> [Int32]

    let frontend: Tool
    let link: Tool
    let clang: Clang
    let linkerCanRunAgain: @Sendable () -> Bool

    public init(frontend: @escaping Tool, link: @escaping Tool, clang: @escaping Clang, linkerCanRunAgain: @escaping @Sendable () -> Bool) {
        self.frontend = frontend; self.link = link; self.clang = clang; self.linkerCanRunAgain = linkerCanRunAgain
    }

    /// Chiamate dirette, senza la gestione dei log di `ToolRunner`: servono alle prove.
    public func runFrontend(_ arguments: [String], log: String) -> Int32 { frontend(arguments, log) }
    public func runLink(_ arguments: [String], log: String) -> Int32 { link(arguments, log) }

    /// Passa `arguments` a una funzione C come `argc/argv`.
    public static func withCArguments<R>(_ arguments: [String],
                                         _ body: (Int32, UnsafePointer<UnsafePointer<CChar>?>) -> R) -> R {
        let owned = arguments.map { strdup($0) }
        defer { owned.forEach { free($0) } }
        let pointers = owned.map { UnsafePointer<CChar>($0) } + [nil]
        return pointers.withUnsafeBufferPointer { body(Int32(arguments.count), $0.baseAddress!) }
    }
}

/// Esito di una chiamata al compilatore o al linker.
public struct ToolResult: Equatable, Sendable {
    public let exitCode: Int32
    public let log: String

    public var succeeded: Bool { exitCode == 0 }
}

/// Esegue una chiamata alla volta: la toolchain ha stato globale e devia stdout/stderr dell'intero processo sul log.
final class ToolRunner: @unchecked Sendable {
    /// Codici di uscita riservati da ToolchainKit.
    static let linkerExhausted: Int32 = 126
    static let setupError: Int32 = 127
    private static let gate = NSLock()
    /// Un log più lungo è quasi certamente un errore ripetuto all'infinito: ne basta la testa.
    private static let maxLogBytes = 4 << 20

    private let toolchain: Toolchain
    private let logs: URL
    private var counter = 0
    /// Quanti file C tradurre insieme.
    let threads: Int

    init(toolchain: Toolchain, logs: URL, threads: Int = ToolRunner.defaultThreads) throws {
        self.toolchain = toolchain; self.logs = logs; self.threads = max(1, threads)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
    }

    func frontend(_ arguments: [String], label: String) -> ToolResult { run(toolchain.frontend, arguments, label: label) }

    /// I nuclei veloci di un iPhone sono due; oltre i 4 thread cresce soprattutto la memoria usata.
    static var defaultThreads: Int {
        let info = ProcessInfo.processInfo
        return min(info.activeProcessorCount, info.physicalMemory > 5 << 30 ? 4 : 2)
    }

    func clang(_ commands: [[String]], label: String) -> [ToolResult] {
        Self.gate.lock()
        defer { Self.gate.unlock() }
        func run(_ commands: [[String]]) -> [ToolResult] {
            let logs = commands.map { _ in newLog(label) }
            return zip(toolchain.clang(commands, logs.map(\.path), threads), logs).map { ToolResult(exitCode: $0, log: Self.read($1)) }
        }
        var results = run(commands)
        // I moduli di sistema superati si rifanno, una volta sola.
        let again = zip(commands, results).enumerated().compactMap { index, pair in
            pair.1.succeeded ? nil : ModuleCachePath.outdated(pair.0, log: pair.1.log).map { (index: index, cache: $0) }
        }
        guard !again.isEmpty else { return results }
        Set(again.map(\.cache)).forEach(ModuleCachePath.empty)
        for (item, result) in zip(again, run(again.map { commands[$0.index] })) { results[item.index] = result }
        return results
    }

    func link(_ arguments: [String], label: String) -> ToolResult {
        guard toolchain.linkerCanRunAgain() else {
            return ToolResult(exitCode: Self.linkerExhausted, log: "error: il linker non può più essere usato: chiudi e riapri l'app, poi riprova.")
        }
        return run(toolchain.link, arguments, label: label)
    }

    private func run(_ tool: Toolchain.Tool, _ arguments: [String], label: String) -> ToolResult {
        Self.gate.lock()
        defer { Self.gate.unlock() }
        func once() -> ToolResult {
            let log = newLog(label), code = tool(arguments, log.path)
            return ToolResult(exitCode: code, log: Self.read(log))
        }
        let result = once()
        guard !result.succeeded, let cache = ModuleCachePath.outdated(arguments, log: result.log) else { return result }
        ModuleCachePath.empty(cache)
        return once()
    }

    private func newLog(_ label: String) -> URL {
        counter += 1
        let safe = String(label.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "_" }.prefix(60))
        return logs.appendingPathComponent(String(format: "%03d-%@.log", counter, safe as NSString))
    }

    private static func read(_ log: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: log) else { return "" }
        defer { try? handle.close() }
        return String(decoding: (try? handle.read(upToCount: maxLogBytes)) ?? Data(), as: UTF8.self)
    }
}
