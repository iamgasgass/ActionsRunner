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
    var failModule: String?
    var calls: [[String]] { lock.withLock { recorded } }
    var modules: [String] { calls.compactMap { $0.value(after: "-module-name") } }

    var toolchain: Toolchain {
        Toolchain(frontend: { [self] args, log in
            lock.withLock { recorded.append(args) }
            if let failModule, args.value(after: "-module-name") == failModule {
                let source = args.first { $0.hasSuffix(".swift") }!
                try? Data("\(source):3:7: error: cannot find 'x' in scope\nlet y = x\n        ^\n".utf8).write(to: URL(fileURLWithPath: log))
                return 1
            }
            for flag in ["-o", "-emit-module-path"] { if let path = args.value(after: flag) { try? Data("fake".utf8).write(to: URL(fileURLWithPath: path)) } }
            return 0
        }, link: { [self] args, _ in
            lock.withLock { recorded.append(args) }
            try? Data("binario".utf8).write(to: URL(fileURLWithPath: args.value(after: "-o")!))
            return 0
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
    var log: String { lock.withLock { events.compactMap { if case .log(let text) = $0 { text } else { nil } }.joined(separator: "\n") } }
}
