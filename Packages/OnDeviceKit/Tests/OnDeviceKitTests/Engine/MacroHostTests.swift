#if os(macOS) && arch(arm64)
import Foundation
import OnDeviceRun
import Testing
@testable import OnDeviceKit

/// Quale funzione è entrata per ultima nel codice da leggere in un modo che un iPhone non perdona.
func riskyCaller() -> String {
    var info = Dl_info()
    guard let caller = odrun_risky_caller() else { return "-" }
    return dladdr(caller, &info) != 0 ? info.dli_sname.map { String(cString: $0) } ?? "\(caller)" : "\(caller)"
}

/// Una macro compilata con lo swift-syntax di Xcode e fatta eseguire come sul telefono: letta da OnDeviceRun, mai caricata dal sistema.
extension InsideTheApp { @Suite(.serialized) struct MacroHostTests {
    private struct Failure: Error, CustomStringConvertible { let description: String }

    @discardableResult private func run(_ arguments: String...) throws -> String { try run(arguments) }
    @discardableResult private func run(_ arguments: [String]) throws -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Failure(description: "\(arguments.joined(separator: " "))\n\(output)") }
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func send(_ host: MacroHost, _ message: String) throws -> [String: Any] {
        var output: UnsafeMutablePointer<CChar>?, length = 0
        let failed = message.withCString { host.handle($0, strlen($0), &output, &length) }
        let data = output.map { Data(bytes: $0, count: length) } ?? Data()
        free(output)
        guard !failed, let json = try JSONSerialization.jsonObject(with: data) as? [String: Any], let body = json.values.first as? [String: Any] else { throw Failure(description: String(decoding: data, as: UTF8.self)) }
        return body
    }
    private func messages(_ body: [String: Any]) -> [String] { (body["diagnostics"] as? [[String: Any]] ?? []).compactMap { $0["message"] as? String } }
    private func location(_ line: Int = 1) -> String { #""location":{"fileID":"a/a.swift","fileName":"a.swift","offset":0,"line":\#(line),"column":1}"# }
    private func expression(_ type: String, _ source: String) -> String {
        #"{"expandFreestandingMacro":{"macro":{"moduleName":"Prove","typeName":"\#(type)","name":"\#(type.lowercased())"},"macroRole":"expression","discriminator":"$s1","syntax":{"kind":"expression","source":"\#(source)",\#(location())},"lexicalContext":[]}}"#
    }
    private func attached(_ role: String) -> String {
        #"{"expandAttachedMacro":{"macro":{"moduleName":"Prove","typeName":"Nomi","name":"nomi"},"macroRole":"\#(role)","discriminator":"$s2","attributeSyntax":{"kind":"attribute","source":"@nomi ",\#(location())},"#
            + #""declSyntax":{"kind":"declaration","source":"struct A { var uno: Int = 1; var due: String }",\#(location())},"extendedTypeSyntax":{"kind":"type","source":"A",\#(location())},"lexicalContext":[]}}"#
    }

    /// Finché il compilatore non dice quale versione parla, le macro attaccate rispondono con un elenco.
    private func source(_ answer: [String: Any]) -> String? { answer["expandedSource"] as? String ?? (answer["expandedSources"] as? [String])?.joined(separator: "\n") }

    /// Collegata come fa l'app, con il codice in pagine sue, e come fa Xcode, con il codice accanto ai dati.
    @Test(arguments: [true, false]) func runsMacrosTheSystemWouldRefuse(ownPages: Bool) throws {
        let work = try makeScratchDirectory(), developer = try run("xcode-select", "-p"), root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let host = "\(developer)/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/host", key = "\(ownPages ? 1 : 2)123456789abcdef0123", folder = work.appendingPathComponent(key)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let gate = work.appendingPathComponent("gate.dylib").path, library = folder.appendingPathComponent("Prove.macro").path, plugin = work.appendingPathComponent("SwiftCompilerPlugin.swift")
        try SwiftSyntaxPackage.compilerPlugin.write(to: plugin, atomically: true, encoding: .utf8)
        try run("xcrun", "clang", "-dynamiclib", root.appendingPathComponent("../../../../../OnDevice/MacroGate.c").standardizedFileURL.path, "-o", gate)
        let common = ["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library", "-O", "-wmo", "-target", "arm64-apple-macos14.0", "-I", host, "-I", work.path, "-c"]
        func swift(_ arguments: String...) throws {
            let process = Process(), log = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = common + arguments
            process.standardError = log
            try process.run()
            let text = String(decoding: log.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw Failure(description: text) }
        }
        try swift(plugin.path, "-module-name", "SwiftCompilerPlugin", "-emit-module-path", work.appendingPathComponent("SwiftCompilerPlugin.swiftmodule").path, "-o", work.appendingPathComponent("P.o").path)
        try swift(root.appendingPathComponent("../Fixtures/Macro/Prove.swift").standardizedFileURL.path, "-module-name", "Prove", "-Xfrontend", "-module-abi-name", "-Xfrontend", MacroFile.abiName(module: "Prove", key: key),
                  "-o", work.appendingPathComponent("M.o").path)
        let sdk = try run("xcrun", "--sdk", "macosx", "--show-sdk-path")
        print(try run(["xcrun", "ld"] + (ownPages ? BuildArgs.ownPagesForCode() : []) + ["-dylib", "-arch", "arm64", "-platform_version", "macos", "14.0", "14.0", "-syslibroot", sdk, "-L\(sdk)/usr/lib/swift", "-L\(host)", "-undefined", "dynamic_lookup",
                      work.appendingPathComponent("M.o").path, work.appendingPathComponent("P.o").path, "-lSystem", "-o", library]))

        let macros = MacroHost(), risky = odrun_risky()
        macros.limit = 3
        try macros.prepare(gate: gate, server: host + "/libSwiftInProcPluginServer.dylib", libraries: host)
        let start = Date()
        let loaded = try send(macros, #"{"loadPluginLibrary":{"libraryPath":"\#(library)","moduleName":"Prove"}}"#)
        #expect(loaded["loaded"] as? Bool == true, "\(messages(loaded))")
        print("ONDEVICE macro: caricata in \(Date().timeIntervalSince(start)) secondi")
        let begin = Date()
        #expect(try send(macros, expression("Raddoppia", "#raddoppia(21)"))["expandedSource"] as? String == "(21 * 2)")
        print("ONDEVICE macro: prima espansione in \(Date().timeIntervalSince(begin)) secondi")
        #expect(messages(try send(macros, expression("Raddoppia", "#raddoppia(x)"))) == ["serve un numero"])
        #expect(messages(try send(macros, expression("Raddoppia", "#raddoppia(5000)"))) == ["5000 è troppo"])
        let answer = try send(macros, attached("member")), members = source(answer)
        #expect(members?.contains(#"print("due:String")"#) == true && members?.contains(#"print("uno:Int")"#) == true, "\(answer)")
        let wider = try send(macros, attached("extension"))
        #expect(source(wider)?.contains("extension A: Descritto") == true, "\(wider)")
        // Una macro che si rompe non chiude l'app, e quelle dopo funzionano ancora.
        #expect(messages(try send(macros, expression("Rompi", "#rompi()"))).first?.hasPrefix("la macro rompi si è fermata: il programma si è fermato con un errore") == true)
        #expect(messages(try send(macros, expression("Rompi", "#rompi(1)"))) == ["la macro rompi si è fermata: ha chiuso il programma (codice 3)"])
        #expect(messages(try send(macros, expression("Rompi", "#rompi(1, 2)"))) == ["la macro rompi si è fermata: ci metteva troppo"])
        #expect(try send(macros, expression("Raddoppia", "#raddoppia(4)"))["expandedSource"] as? String == "(4 * 2)")
        #expect(try send(macros, #"{"loadPluginLibrary":{"libraryPath":"/x/abc/No.macro","moduleName":"No"}}"#)["loaded"] as? Bool == false)
        #expect(odrun_risky() == risky, "su un iPhone l'app si sarebbe chiusa: \(riskyCaller())")
        let repeated = Date()
        for _ in 0..<100 { _ = try send(macros, attached("member")) }
        print("ONDEVICE macro: \(Date().timeIntervalSince(repeated) * 10) ms per espansione")
    }
} }
#endif
