import Foundation
@testable import OnDeviceKit

/// Una cartella temporanea con un progetto dentro.
final class TempProject {
    let root: URL
    init(_ files: [String: String] = [:]) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("odk-\(UUID().uuidString)").resolvingSymlinksInPath().standardizedFileURL
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (path, text) in files { try write(path, text) }
    }
    deinit { try? FileManager.default.removeItem(at: root) }

    func write(_ path: String, _ text: String) throws { try write(path, Data(text.utf8)) }
    func write(_ path: String, _ data: Data) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    /// Nei test il "YAML" è scritto in JSON, che ne è un sottoinsieme: il lettore vero sta nell'app.
    static func parse(_ text: String) throws -> Node { Node(json: try JSONSerialization.jsonObject(with: Data(text.utf8))) }
    func load(_ configuration: String = "Debug", prepared: PreparedStore? = nil) throws -> AppProject {
        try ProjectLoader(root: root, prepared: prepared) { try TempProject.parse($0) }.load(configuration: configuration)
    }
}

/// Un compilatore finto che scrive i file attesi e ricorda gli argomenti.
final class FakeToolchain: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [[String]] = []
    private var nativeRecorded: [[String]] = []
    var failModule: String?
    /// Risposta alla richiesta dei valori costanti, per nome del sorgente.
    var constants: [String: String] = [:]
    /// Un sorgente C che non si compila, e gli header che risultano inclusi da tutti.
    var failSource: String?
    var nativeHeaders: [String] = []
    var object = Data("oggetto".utf8)
    var native: [[String]] { lock.withLock { nativeRecorded } }
    var nativeFiles: [String] { native.compactMap { $0.value(after: "-c").map { ($0 as NSString).lastPathComponent } } }
    var calls: [[String]] { lock.withLock { recorded } }
    /// I moduli compilati, in ordine; la sola creazione dell'interfaccia non conta.
    var modules: [String] { calls.filter { !$0.contains("-emit-module") && !$0.contains("-typecheck") }.compactMap { $0.value(after: "-module-name") } }

    var toolchain: Toolchain {
        Toolchain(frontend: { [self] args, log in
            lock.withLock { recorded.append(args) }
            if let failModule, args.value(after: "-module-name") == failModule {
                let source = args.first { $0.hasSuffix(".swift") }!
                try? Data("\(source):3:7: error: cannot find 'x' in scope\nlet y = x\n        ^\n".utf8).write(to: URL(fileURLWithPath: log))
                return 1
            }
            if args.contains("-typecheck") {
                let sources = args.indices.filter { args[$0] == "-primary-file" }.map { args[$0 + 1] }, outputs = args.indices.filter { args[$0] == "-emit-const-values-path" }.map { args[$0 + 1] }
                for (source, output) in zip(sources, outputs) { try? Data((constants[(source as NSString).lastPathComponent] ?? "[]").utf8).write(to: URL(fileURLWithPath: output)) }
                return 0
            }
            // Come nel compilatore vero, l'interfaccia di un modulo cambia solo con le dichiarazioni pubbliche.
            let interface = args.filter { $0.hasSuffix(".swift") }.sorted().compactMap { try? String(contentsOfFile: $0, encoding: .utf8) }.joined(separator: "\n")
                .split(separator: "\n").filter { $0.contains("public") }.joined()
            for (index, flag) in args.enumerated() where ["-o", "-emit-module-path", "-emit-objc-header-path", "-emit-reference-dependencies-path"].contains(flag) {
                try? Data("fake \(interface)".utf8).write(to: URL(fileURLWithPath: args[index + 1]))
            }
            return 0
        }, link: { [self] args, _ in
            lock.withLock { recorded.append(args) }
            try? Data("binario".utf8).write(to: URL(fileURLWithPath: args.value(after: "-o")!))
            return 0
        }, clang: { [self] commands, logs, _ in
            zip(commands, logs).map { args, log in
                lock.withLock { nativeRecorded.append(args) }
                let source = args.value(after: "-c") ?? args.first { $0.hasSuffix(".s") || $0.hasSuffix(".S") }!
                if let failSource, source.hasSuffix(failSource) {
                    try? Data("\(source):2:1: error: unknown type name 'x'\n".utf8).write(to: URL(fileURLWithPath: log))
                    return 1
                }
                let output = args.value(after: "-o")!
                try? object.write(to: URL(fileURLWithPath: output))
                if let rule = args.value(after: "-MF") {
                    let headers = nativeHeaders.map { $0.replacingOccurrences(of: " ", with: "\\ ") }.joined(separator: " \\\n  ")
                    try? Data("x.o: \(source.replacingOccurrences(of: " ", with: "\\ ")) \(headers)\n".utf8).write(to: URL(fileURLWithPath: rule))
                }
                return 0
            }
        }, linkerCanRunAgain: { true })
    }
}

extension [String] {
    func value(after flag: String) -> String? { firstIndex(of: flag).flatMap { $0 + 1 < count ? self[$0 + 1] : nil } }
}

struct NoPackages: PackageSource {
    func tags(of identity: PackageIdentity) async throws -> [PackageTag] { throw PackageSourceError.notFound(identity) }
    func archive(of identity: PackageIdentity, tag: PackageTag, to file: URL) async throws { throw PackageSourceError.notFound(identity) }
}

final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [BuildEvent] = []
    func add(_ event: BuildEvent) { lock.withLock { events.append(event) } }
    var warnings: [String] { lock.withLock { events.compactMap { if case .warning(let text) = $0 { text } else { nil } } } }
    var diagnostics: [Diagnostic] { lock.withLock { events.flatMap { event -> [Diagnostic] in if case .diagnostics(let list) = event { list } else { [] } } } }
    var leftovers: [BuildLeftover] { lock.withLock { events.flatMap { event -> [BuildLeftover] in if case .leftovers(let list) = event { list } else { [] } } } }
    var all: [BuildEvent] { lock.withLock { events } }
    var log: String { lock.withLock { events.compactMap { if case .log(let text) = $0 { text } else { nil } }.joined(separator: "\n") } }
}
