import Foundation
import Testing
@testable import OnDeviceKit

/// Le regole con cui si decide che cosa ricompilare.
@Suite struct DependencyGraphTests {
    private func key(_ name: String, _ aspect: UInt8 = 0) -> SwiftDependencyGraph.Key { .init(kind: 0, aspect: aspect, context: "", name: name) }

    @Test func findsChangesInDefinitions() {
        let old = SwiftDependencyGraph(provided: [key("A"): "1", key("B"): "1", key("C"): nil, key("D"): "1"], used: [])
        let new = SwiftDependencyGraph(provided: [key("A"): "1", key("B"): "2", key("C"): nil, key("E"): nil], used: [])
        #expect(new.changes(from: old) == [key("B"), key("D"), key("E")])
        #expect(new.changes(from: new).isEmpty)
    }

    /// b usa A, c usa B, d usa C; e non c'entra.
    @Test func followsUsesAcrossFiles() {
        let graphs = [
            "a": SwiftDependencyGraph(provided: [key("A"): "1", key("A2"): "1"], used: []),
            "b": SwiftDependencyGraph(provided: [key("B"): "1"], used: [key("A")]),
            "c": SwiftDependencyGraph(provided: [key("C"): "1"], used: [key("B"), key("A2")]),
            "d": SwiftDependencyGraph(provided: [key("D"): "1"], used: [key("C")]),
            "e": SwiftDependencyGraph(provided: [key("E"): "1"], used: [key("Z")]),
        ]
        #expect(SwiftDependencyGraph.affected(by: ["a": [key("A")]], in: graphs) == ["b", "c", "d"])
        #expect(SwiftDependencyGraph.affected(by: ["a": [key("A2")]], in: graphs) == ["c", "d"])
        #expect(SwiftDependencyGraph.affected(by: ["c": [key("C")]], in: graphs) == ["d"])
        #expect(SwiftDependencyGraph.affected(by: ["nuovo": [key("Z")]], in: graphs) == ["e"])
        #expect(SwiftDependencyGraph.affected(by: [:], in: graphs).isEmpty)
    }

    @Test func refusesAnythingUnexpected() {
        for text in ["", "DEPS", "DEPSxxxxxxxxxxxxxxxxxxxx", "altro"] { #expect(SwiftDependencyGraph(Data(text.utf8)) == nil) }
    }
}

/// Con il compilatore di Swift vero, se c'è: `ONDEVICE_FRONTEND` è il percorso di `swift-frontend`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["ONDEVICE_FRONTEND"] != nil)) struct IncrementalCompilerTests {
    private let temp: TempProject
    private let tools: ToolRunner
    private static let files = [
        "Modello.swift": "struct Modello {\n  var nome: String\n  func saluto() -> String { \"Ciao \" + nome }\n}\n",
        "Usa.swift": "func usa() -> String { Modello(nome: \"x\").saluto() }\n",
        "Vista.swift": "final class Vista {\n  let testo = usa()\n  func conta() -> Int { testo.count }\n}\n",
        "Tipo.swift": "func tipo() -> [Int] { [1] }\n",
        "Catena.swift": "let catena = tipo()\n",
        "Fine.swift": "func fine() -> Int { catena.count }\n",
        "Solo.swift": "enum Solo { static func f() -> Int { 1 } }\n",
        "Prova/Forma.swift": "protocol Forma { func area() -> Double }\nextension Forma { func doppia() -> Double { area() * 2 } }\n",
        "Interno.swift": "struct Interno { var a: Int = 1 }\n",
        "Esterno.swift": "struct Esterno { var dentro = Interno(); var coda: Int = 7 }\n",
        "Usante.swift": "func coda(_ e: Esterno) -> Int { e.coda }\n",
        "Cerchio.swift": "struct Cerchio: Forma { func area() -> Double { 3 } }\nfunc misura() -> Double { Cerchio().doppia() }\n",
    ]

    init() throws {
        temp = try TempProject(Self.files)
        let frontend = ProcessInfo.processInfo.environment["ONDEVICE_FRONTEND"]!
        tools = try ToolRunner(toolchain: Toolchain(frontend: { arguments, log in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: frontend)
            process.arguments = ["-frontend"] + arguments
            FileManager.default.createFile(atPath: log, contents: nil)
            process.standardError = FileHandle(forWritingAtPath: log)
            guard (try? process.run()) != nil else { return 127 }
            process.waitUntilExit()
            return process.terminationStatus
        }, link: { _, _ in 1 }, clang: { commands, _, _ in commands.map { _ in 1 } }, linkerCanRunAgain: { true }), logs: temp.root.appendingPathComponent("logs"), threads: 3)
    }

    private func sources() -> [URL] {
        FileTree.allFiles(in: temp.root).map(\.1).filter { $0.pathExtension == "swift" }.sorted { $0.path < $1.path }
    }

    private func compile(_ folder: String = "incrementale", optimized: Bool = false) throws -> SwiftModuleCompiler.Output {
        let sources = sources(), folder = temp.root.appendingPathComponent(folder)
        var target: [String] = []
        #if os(macOS)
        if let sdk = ProcessInfo.processInfo.environment["ONDEVICE_FRONTEND_SDK"] { target = ["-target", "arm64-apple-macosx14.0", "-sdk", sdk] }
        #endif
        let compiler = SwiftModuleCompiler(tools: tools, name: "Prova", folder: folder, sources: sources, incremental: !optimized, emitsModule: true, context: optimized ? "o" : "n") { job in
            // Gli argomenti veri, senza ciò che dipende dall'iPhone.
            let env = BuildEnvironment(triple: "T", sdk: "S", resourceDir: "R", moduleCachePath: "M", pluginServerPath: "P", pluginPath: "Q", linkPlatform: "", minOS: "", sdkVersion: "", clangRuntime: "", compilerID: "")
            var options = SwiftModuleOptions()
            options.optimize = optimized
            var all = try BuildArgs.swift(job, sources: sources, moduleName: "Prova", options: options, isLibrary: true, env: env, importPaths: [], clangFlags: [])
            for flag in ["-target", "-sdk", "-resource-dir", "-module-cache-path", "-in-process-plugin-server-path", "-plugin-path"] { let at = all.firstIndex(of: flag)!; all.removeSubrange(at...at + 1) }
            return all + target
        }
        return try compiler.compile()
    }

    /// Il risultato incrementale deve essere identico, byte per byte, a quello di una compilazione da zero.
    private func check(_ expected: Int, _ label: String) throws {
        let output = try compile()
        #expect(output.compiled == expected, "\(label)")
        // Gli oggetti contengono il percorso in cui sono stati scritti: quella da zero deve usare la stessa cartella.
        let fm = FileManager.default, folder = temp.root.appendingPathComponent("incrementale"), kept = temp.root.appendingPathComponent("da-parte")
        try fm.moveItem(at: folder, to: kept)
        let reference = try compile()
        #expect(output.objects.count == sources().count && reference.compiled == output.objects.count)
        for name in output.objects.map({ ($0 as NSString).lastPathComponent }) + ["Prova.swiftmodule"] {
            let same = try Data(contentsOf: folder.appendingPathComponent(name)) == Data(contentsOf: kept.appendingPathComponent(name))
            #expect(same, "\(label): \(name)")
        }
        try fm.removeItem(at: folder)
        try fm.moveItem(at: kept, to: folder)
    }

    @Test func recompilesExactlyWhatIsNeeded() throws {
        try check(12, "da zero")
        let module = try Data(contentsOf: temp.root.appendingPathComponent("incrementale/Prova.swiftmodule"))
        try check(0, "nessuna modifica")
        try temp.write("Modello.swift", "struct Modello {\n  var nome: String\n  func saluto() -> String { nome + \"!\" }\n}\n")
        try check(1, "solo il corpo di una funzione")
        #expect(try Data(contentsOf: temp.root.appendingPathComponent("incrementale/Prova.swiftmodule")) == module)
        try temp.write("Modello.swift", "struct Modello {\n  var eta = 3\n  var nome: String\n  func saluto() -> String { nome + \"!\" }\n}\n")
        try check(3, "un campo in più")
        try temp.write("Interno.swift", "struct Interno { var a: Int = 1; var b: Int = 2 }\n")
        try check(3, "cambia la forma di una struttura dentro un'altra")
        // `catena` non dichiara il proprio tipo: chi la usa va ritradotto anche se il suo testo è lo stesso.
        try temp.write("Tipo.swift", "func tipo() -> [String] { [\"a\"] }\n")
        try check(3, "un tipo dedotto attraverso due file")
        try temp.write("Prova/Forma.swift", "protocol Forma { func area() -> Double }\nextension Forma { func doppia() -> Double { area() * 3 } }\n")
        try check(1, "corpo in un'estensione")
        try temp.write("Nuovo.swift", "extension Cerchio { func doppia() -> Double { 9 } }\n")
        try check(2, "un file nuovo che cambia quale funzione si usa")
        try FileManager.default.removeItem(at: temp.root.appendingPathComponent("Nuovo.swift"))
        try check(1, "un file tolto")
        #expect(FileTree.allFiles(in: temp.root.appendingPathComponent("incrementale")).filter { $0.1.pathExtension == "o" }.count == 12)
    }

    @Test func anErrorLeavesTheLastGoodResult() throws {
        _ = try compile()
        try temp.write("Tipo.swift", "func tipo() -> [String] { 3 }\n")
        #expect(throws: SwiftModuleCompiler.Failure.self) { try compile() }
        #expect(throws: SwiftModuleCompiler.Failure.self) { try compile() }
        // Corretto solo il primo errore: ora si rompe un file che dipende dal cambiamento.
        try temp.write("Tipo.swift", "func tipo() -> String? { nil }\n")
        do { _ = try compile(); Issue.record("doveva fallire") } catch let error as SwiftModuleCompiler.Failure { #expect(error.log.contains("Fine.swift")) }
        try temp.write("Tipo.swift", Self.files["Tipo.swift"]!)
        try check(0, "tutto come prima")
    }

    @Test func damagedStateMeansStartingOver() throws {
        _ = try compile()
        let folder = temp.root.appendingPathComponent("incrementale")
        let rules = try #require(FileTree.allFiles(in: folder).map(\.1).first { $0.pathExtension == "swiftdeps" })
        try Data("DEPS".utf8).write(to: rules)
        try temp.write("Solo.swift", "enum Solo { static func f() -> Int { 2 } }\n")
        try check(12, "un grafo illeggibile")
        try FileManager.default.removeItem(at: folder.appendingPathComponent("state.json"))
        try check(12, "senza stato")
    }

    @Test func optimizedBuildsUseOneObjectPerFile() throws {
        let output = try compile("ottimizzata", optimized: true)
        #expect(output.objects.count == 12 && output.objects.allSatisfy(FileManager.default.fileExists))
        #expect(try compile("ottimizzata", optimized: true).compiled == 0)
    }
}
