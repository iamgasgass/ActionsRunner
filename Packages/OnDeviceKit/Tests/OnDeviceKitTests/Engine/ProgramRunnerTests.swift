#if os(macOS) && arch(arm64)
import Foundation
import OnDeviceRun
import Testing
@testable import OnDeviceKit

/// Programmi veri, compilati con Xcode e letti da OnDeviceRun come sul telefono.
extension InsideTheApp { @Suite(.serialized) struct ProgramRunnerTests {
    private struct Failure: Error, CustomStringConvertible { let description: String }

    private func run(_ arguments: String...) throws {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["xcrun"] + arguments
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Failure(description: "\(arguments.joined(separator: " "))\n\(output)") }
    }
    private func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

    /// Vero se il thread principale non crede di essere dentro a un task: il pezzo di un programma, abbandonato a metà, lo lascerebbe così.
    private func mainThreadIsFree() -> Bool {
        nonisolated(unsafe) var isFree = false
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.main.async { isFree = withUnsafeCurrentTask { $0 == nil }; done.signal() }
        return done.wait(timeout: .now() + 10) == .success && isFree
    }

    /// Un programma con `main` asincrono prosegue sul thread principale dell'app, e finisce lì.
    @Test func asyncProgramsLeaveTheMainThreadAsItWas() throws {
        let work = try makeScratchDirectory(), source = work.appendingPathComponent("A.swift"), program = work.appendingPathComponent("a")
        try #"""
        import Foundation
        @main struct A {
            @TaskLocal static var nota = "-"
            static func main() async {
                try? await Task.sleep(for: .milliseconds(5))
                await Self.$nota.withValue("sì") {
                    await Task.yield()
                    print(Self.nota, Thread.isMainThread)
                    switch CommandLine.arguments.last {
                    case "esce": exit(4)
                    case "rotto": let vuoto: [Int] = []; print(vuoto[CommandLine.arguments.count])
                    default: break
                    }
                }
            }
        }
        """#.write(to: source, atomically: true, encoding: .utf8)
        try run("swiftc", "-O", "-parse-as-library", "-swift-version", "5", "-target", "arm64-apple-macos15.0", source.path, "-o", program.path)
        #expect(mainThreadIsFree())
        for (word, code) in [("esce", 4), ("rotto", 134), ("finisce", 0), ("esce", 4)] as [(String, Int32)] {
            let result = try ProgramRunner.run(program, arguments: [word], environment: [:], folder: work, scratch: work)
            #expect(result.code == code && text(result.output) == "sì true\n", "\(word): \(result.code) \(text(result.output)) \(text(result.error))")
            #expect(mainThreadIsFree(), "dopo \(word)")
        }
    }

    @Test func swiftProgram() throws {
        let work = try makeScratchDirectory(), source = work.appendingPathComponent("main.swift"), program = work.appendingPathComponent("prova")
        try #"""
        import Foundation
        class Base: NSObject { var nome: String { "base" } }
        final class Figlia: Base { override var nome: String { "figlia" } }
        struct Voce: Codable { let nome: String; var numeri: [Int] }
        enum Conto { static var volte = 0; static let elenco: [String] = { volte += 1; return ["x"] }() }
        enum Guasto: Error { case rotto }
        actor Somma { var totale = 0; func piu(_ n: Int) { totale += n } }
        var parole = CommandLine.arguments.dropFirst().map { $0 }
        switch parole.first {
        case "json":
            let voce = Voce(nome: "è", numeri: Array(1...4))
            let testo = String(decoding: try JSONEncoder().encode(voce), as: UTF8.self), letta = try JSONDecoder().decode(Voce.self, from: Data(testo.utf8))
            print(letta.numeri.reduce(0, +), letta.nome, Figlia().nome, ProcessInfo.processInfo.environment["PROVA"] ?? "-", FileManager.default.currentDirectoryPath.hasSuffix("cartella"))
            print(String(format: "%.2f %@", 1.5, "fine"), [3, 1, 2].sorted(), "a-b".split(separator: "-"))
        case "stato": _ = Conto.elenco; Conto.volte += 1; print(Conto.volte)
        case "copia":
            let dati = FileHandle.standardInput.readDataToEndOfFile()
            FileHandle.standardOutput.write(Data(dati.reversed()))
            FileHandle.standardError.write(Data("letti \(dati.count)".utf8))
        case "attende":
            let somma = Somma()
            await withTaskGroup(of: Void.self) { gruppo in for n in 1...20 { gruppo.addTask { try? await Task.sleep(for: .milliseconds(1)); await somma.piu(n) } } }
            print(await somma.totale)
        case "errore": do { throw Guasto.rotto } catch { print("preso", error) }; exit(3)
        case "rotto": let vuoto: [Int] = []; print(vuoto[parole.count])
        default: print("niente")
        }
        """#.write(to: source, atomically: true, encoding: .utf8)
        try run("swiftc", "-O", "-swift-version", "5", "-target", "arm64-apple-macos14.0", source.path, "-o", program.path)
        let folder = work.appendingPathComponent("cartella")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func start(_ words: [String], input: String = "") throws -> ProgramRunner.Outcome {
            let begin = Date()
            defer { print("ONDEVICE programma: \(words) in \(Date().timeIntervalSince(begin)) secondi") }
            return try ProgramRunner.run(program, arguments: words, environment: ["PROVA": "sì"], folder: folder, input: Data(input.utf8), scratch: work)
        }
        let risky = odrun_risky()
        let json = try start(["json"])
        #expect(text(json.output) == "10 è figlia sì true\n1.50 fine [1, 2, 3] [\"a\", \"b\"]\n" && json.code == 0, "\(text(json.output)) \(text(json.error))")
        // Il programma resta in memoria, ma riparte ogni volta da zero.
        for _ in 0..<3 { #expect(text(try start(["stato"]).output) == "2\n") }
        let copy = try start(["copia"], input: "abc")
        #expect(text(copy.output) == "cba" && text(copy.error) == "letti 3")
        #expect(text(try start(["copia"], input: "de").output) == "ed")
        #expect(text(try start(["attende"]).output) == "210\n")
        let failed = try start(["errore"])
        #expect(failed.code == 3 && text(failed.output) == "preso rotto\n")
        let broken = try start(["rotto"])
        #expect(broken.code == 134 && text(broken.error).contains("si è fermato con un errore"), "\(text(broken.error))")
        #expect(text(try start([]).output) == "niente\n")
        #expect(odrun_risky() == risky, "su un iPhone l'app si sarebbe chiusa: \(riskyCaller())")
        #expect(FileManager.default.currentDirectoryPath != folder.path && ProcessInfo.processInfo.environment["PROVA"] == nil && !CommandLine.arguments.contains(program.path))
    }

    /// Dalla shell, su una copia del progetto: ciò che il programma scrive si vede, ma i sorgenti dell'utente non cambiano.
    @Test func programsStartedByScripts() throws {
        let root = try makePackageTree(["dati/a.txt": "uno", "strumenti/gen.cpp": #"""
        #include <fstream>
        #include <cstdlib>
        #include <iostream>
        #include <map>
        #include <string>
        #include <stdexcept>
        #include <mach/mach.h>
        #include <malloc/malloc.h>
        #include <unistd.h>
        // Come jemalloc: insiste finché il suo gestore della memoria non è il primo.
        static bool primo() {
            static malloc_zone_t mio;
            malloc_zone_register(&mio);
            for (int i = 0; i < 100; i++) {
                vm_address_t *elenco; unsigned quanti;
                for (malloc_zone_t *altro : {malloc_default_zone(), malloc_default_purgeable_zone()}) { malloc_zone_unregister(altro); malloc_zone_register(altro); }
                if (malloc_get_all_zones(0, nullptr, &elenco, &quanti) == KERN_SUCCESS && quanti && elenco[0] == (vm_address_t)&mio) return true;
            }
            return false;
        }
        int main(int n, char **parole) {
            std::ifstream ingresso(parole[1]); std::string riga; std::getline(ingresso, riga);
            std::map<std::string, int> conto; for (char c : riga) conto[std::string(1, c)]++;
            std::ofstream(parole[2]) << riga << conto.size();
            struct Segno { int &volte; ~Segno() { volte++; } };
            int chiusi = 0, presi = 0;
            for (int i = 0; i < 100; i++) {
                try { Segno segno{chiusi}; if (i % 2) throw std::string("lanciata"); std::stoi("non un numero"); }
                catch (const std::string &s) { presi += s.size() == 8; } catch (const std::invalid_argument &e) { presi++; }
            }
            // Una funzione del sistema in mezzo tra chi lancia e chi prende.
            int numeri[] = {3, 1, 2};
            try { Segno segno{chiusi}; qsort(numeri, 3, sizeof(int), [](const void *, const void *) -> int { throw 5; }); } catch (int valore) { presi += valore; }
            std::cout << chiusi << " " << presi << primo() << std::endl;
            if (n == 5) throw 7;
            if (n == 4) { execl("/bin/ls", "ls", nullptr); }
            return 0;
        }
        """#]), work = try makeScratchDirectory()
        try run("clang++", "-std=c++17", "-O2", "-target", "arm64-apple-macos13.0", root.appendingPathComponent("strumenti/gen.cpp").path, "-o", root.appendingPathComponent("strumenti/gen").path)
        let shadow = work.appendingPathComponent("s"), temporary = work.appendingPathComponent("t")
        for url in [shadow, temporary] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        let files = ShellFiles(root: root, shadow: shadow, writable: [], temporary: temporary), output = ShellOutput(), error = ShellOutput()
        let shell = ShellInterpreter(files: files, folder: root, environment: ["PATH": "/usr/bin:/bin"]), streams = ShellStreams(input: ShellInput(), output: output, error: error)
        let risky = odrun_risky()
        defer { #expect(odrun_risky() == risky, "su un iPhone l'app si sarebbe chiusa: \(riskyCaller())") }
        let code = try shell.run(try ShellParser.parse("strumenti/gen dati/a.txt \"$PWD/dati/b.txt\" && cat dati/b.txt"), streams: streams)
        #expect(code == 0 && text(output.data) == "101 1051\nuno3", "\(text(output.data)) \(text(error.data))")
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("dati/b.txt").path))
        // Nessuno la prende: si ferma il programma, non l'app.
        #expect(try shell.run(try ShellParser.parse("strumenti/gen dati/a.txt dati/c.txt x y"), streams: streams) == 134 && text(error.data).contains("un'eccezione che non ha gestito"), "\(text(error.data))")
        #expect(throws: ShellUnsupported.self) { try shell.run(try ShellParser.parse("strumenti/gen dati/a.txt dati/c.txt altro"), streams: streams) }
    }

    /// Un plugin come lo compila il motore, che parla con l'app attraverso `PackagePlugin`.
    @Test func buildToolPlugin() throws {
        let work = try makeScratchDirectory(), api = work.appendingPathComponent("PackagePlugin.swift"), plugin = work.appendingPathComponent("P.swift"), program = work.appendingPathComponent("P")
        try PluginAPI.source.write(to: api, atomically: true, encoding: .utf8)
        try #"""
        import PackagePlugin
        @main struct P: BuildToolPlugin {
            func createBuildCommands(context: PluginContext, target: Target) async throws -> [Command] {
                guard let target = target as? SourceModuleTarget else { return [] }
                Diagnostics.remark("qui")
                return try target.sourceFiles(withSuffix: ".yaml").map { file in
                    let uscita = context.pluginWorkDirectory.appending("\(file.path.stem).swift")
                    return .buildCommand(displayName: file.path.lastComponent, executable: try context.tool(named: "gen").path, arguments: [file.path, uscita], inputFiles: [file.path], outputFiles: [uscita])
                }
            }
        }
        """#.write(to: plugin, atomically: true, encoding: .utf8)
        let common = ["swiftc", "-swift-version", "5", "-parse-as-library", "-O", "-wmo", "-target", "arm64-apple-macos14.0", "-I", work.path]
        func swift(_ words: String...) throws { let all = common + words; try run("sh", "-c", all.map { "'\($0)'" }.joined(separator: " ")) }
        try swift("-c", api.path, "-module-name", "PackagePlugin", "-emit-module", "-emit-module-path", work.appendingPathComponent("PackagePlugin.swiftmodule").path, "-o", work.appendingPathComponent("A.o").path)
        try swift(plugin.path, work.appendingPathComponent("A.o").path, "-module-name", "P", "-o", program.path)
        var input = PluginInput()
        input.targets = [.init(id: "p/T", name: "T", directory: "/p/T", type: "swift", kind: "generic", moduleName: "T", files: [.init(path: "/p/T/a.yaml", type: "unknown"), .init(path: "/p/T/a.swift", type: "source")])]
        input.packages = [.init(id: "p", name: "P", directory: "/p", version: [5, 9, 0], tag: nil, commit: nil, url: nil, dependencies: [], products: [], targets: ["p/T"])]
        (input.package, input.target, input.work, input.tools) = ("p", "p/T", "/w", ["gen": "/bin/gen"])
        let request = work.appendingPathComponent("in.json"), answer = work.appendingPathComponent("out.json")
        try JSONEncoder().encode(input).write(to: request)
        for _ in 0..<2 {
            try? FileManager.default.removeItem(at: answer)
            let result = try ProgramRunner.run(program, arguments: [request.path, answer.path], environment: [:], folder: work, scratch: work)
            #expect(result.code == 0 && text(result.error) == "note: qui\n", "\(text(result.error))")
            let command = try #require(try JSONDecoder().decode(PluginOutput.self, from: Data(contentsOf: answer)).commands.first)
            #expect(mainThreadIsFree())
            #expect(command.title == "a.yaml" && command.arguments == ["/p/T/a.yaml", "/w/a.swift"] && command.outputs == ["/w/a.swift"] && command.executable == "/bin/gen")
        }
        input.target = "p/Manca"
        try JSONEncoder().encode(input).write(to: request)
        #expect(try ProgramRunner.run(program, arguments: [request.path, answer.path], environment: [:], folder: work, scratch: work).code == 1)
    }
} }
#endif
