import Foundation
import Testing
@testable import OnDeviceKit

/// Strumenti presenti sulla macchina che esegue i test (Mac o Linux con la toolchain Swift).
enum Tool {
    static func path(_ name: String) -> String? {
        (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { "\($0)/\(name)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
    static var hasClang: Bool { path("clang") != nil && (path("llvm-ar") ?? path("ar")) != nil }

    static func run(_ name: String, _ arguments: [String]) throws -> (code: Int32, output: String) {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: try #require(path(name)))
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}

@Suite struct BinaryTests {
    static func info(_ slices: [(id: String, library: String, headers: String?, variant: String?)]) throws -> Data {
        let list = slices.map { slice in
            var entry: [String: Any] = ["LibraryIdentifier": slice.id, "LibraryPath": slice.library, "SupportedPlatform": "ios", "SupportedArchitectures": ["arm64"]]
            entry["HeadersPath"] = slice.headers
            entry["SupportedPlatformVariant"] = slice.variant
            return entry
        }
        return try PropertyListSerialization.data(fromPropertyList: ["AvailableLibraries": list, "CFBundlePackageType": "XFWK"], format: .xml, options: 0)
    }

    /// Un `Motore.xcframework` statico con codice C++, come quelli prodotti da Rust.
    static func makeFramework(in temp: TempProject, at path: String = "Motore.xcframework", target: String = "arm64-apple-ios17.0") throws {
        try temp.write("src/m.cpp", """
        extern "C" int manca_nel_sistema(int);
        struct Errore { int codice; };
        extern "C" int motore_somma(int a, int b) { try { int *p = new int(a); int r = *p + b; delete p; if (r < 0) throw Errore{r}; return r; } catch (const Errore &) { return 0; } }
        """)
        try temp.write("\(path)/Info.plist", try info([("ios-arm64", "libmotore.a", "Headers", nil)]))
        try temp.write("\(path)/ios-arm64/Headers/motore.h", "int motore_somma(int a, int b);\n")
        try temp.write("\(path)/ios-arm64/Headers/module.modulemap", "module Motore { header \"motore.h\" export * }\n")
        let object = temp.root.appendingPathComponent("src/un-nome-piuttosto-lungo.o").path
        let compiled = try Tool.run("clang", ["--target=\(target)", "-x", "c++", "-fexceptions", "-c", temp.root.appendingPathComponent("src/m.cpp").path, "-o", object])
        #expect(compiled.code == 0, "\(compiled.output)")
        let archive = temp.root.appendingPathComponent("\(path)/ios-arm64/libmotore.a").path
        let packed = try Tool.run(Tool.path("llvm-ar") != nil ? "llvm-ar" : "ar", ["rcs", archive, object])
        #expect(packed.code == 0, "\(packed.output)")
    }

    @Test(.enabled(if: Tool.hasClang)) func resolvesAStaticFrameworkAndLinksItWithoutLibcxx() throws {
        let temp = try TempProject()
        try Self.makeFramework(in: temp)
        let binary = try ResolvedBinary(temp.root.appendingPathComponent("Motore.xcframework"), platform: .device)
        #expect(binary.embed == nil)
        #expect(binary.importFlags.prefix(2) == ["-I", temp.root.appendingPathComponent("Motore.xcframework/ios-arm64/Headers").path])
        #expect(throws: OnDeviceError.self) { try ResolvedBinary(temp.root.appendingPathComponent("Motore.xcframework"), platform: .simulator) }

        let symbols = try MachOFile(binary.binary).symbols()
        #expect(symbols.defined.contains("_motore_somma"))
        #expect(symbols.undefined.isSuperset(of: ["___gxx_personality_v0", "___cxa_throw", "__Znwm"]))

        // Un SDK senza `libc++.tbd`, come quello installato sull'iPhone.
        try temp.write("sdk/usr/lib/libSystem.tbd", """
        --- !tapi-tbd
        tbd-version: 4
        targets: [ arm64-ios ]
        install-name: '/usr/lib/libSystem.B.dylib'
        exports:
          - targets: [ arm64-ios ]
            symbols: [ '__Unwind_Resume', 'dyld_stub_binder' ]
        ...

        """)
        let sdk = temp.root.appendingPathComponent("sdk"), warnings = EventLog()
        let libraries = SystemLibraries(sdk: sdk, platform: .device) { library, wanted in
            library.installName == "/usr/lib/libc++.1.dylib" ? wanted.filter { $0.hasPrefix("___cxa") || $0.hasPrefix("___gxx") || $0.hasPrefix("__Z") } : nil
        }
        let arguments = try libraries.arguments(for: ["c++", "c++", "inventata", "System"], symbols: symbols.undefined, folder: temp.root.appendingPathComponent("stub")) {
            warnings.add(.warning($0))
        }
        #expect(arguments.dropFirst() == ["-lc++", "-lSystem"])
        #expect(warnings.warnings.count == 1 && warnings.warnings[0].contains("inventata"))

        // Quando il linker accetta le piattaforme Apple (quello di Swift per Linux no) si collega davvero, per macOS arm64.
        guard Tool.path("ld64.lld") != nil else { return }
        try Self.makeFramework(in: temp, target: "arm64-apple-macos14.0")
        for file in ["stub/libc++.tbd", "sdk/usr/lib/libSystem.tbd"] {
            let url = temp.root.appendingPathComponent(file)
            try String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: "arm64-ios", with: "arm64-macos").write(to: url, atomically: true, encoding: .utf8)
        }
        try temp.write("src/main.c", "int motore_somma(int, int); int main(void) { return motore_somma(1, 2); }")
        let main = temp.root.appendingPathComponent("src/main.o").path, output = temp.root.appendingPathComponent("app").path
        #expect(try Tool.run("clang", ["--target=arm64-apple-macos14.0", "-c", temp.root.appendingPathComponent("src/main.c").path, "-o", main]).code == 0)
        let linked = try Tool.run("ld64.lld", ["-arch", "arm64", "-platform_version", "macos", "14.0", "15.0", "-syslibroot", sdk.path, main] + binary.linkArguments + arguments
                                  + ["-fixup_chains", "-headerpad_max_install_names", "-adhoc_codesign", "-o", output])
        if linked.output.contains("does not support linking for platform") { return }
        try #require(linked.code == 0, "\(linked.output)")
        #expect(try MachOFile(URL(fileURLWithPath: output)).hasArm64)
        if Tool.path("llvm-objdump") != nil { #expect(try Tool.run("llvm-objdump", ["--macho", "--dylibs-used", output]).output.contains("/usr/lib/libc++.1.dylib")) }
    }

    /// Sul Mac e sull'iPhone esistono, ma sono private: le porta il progetto.
    @Test(arguments: ["ffi", "pcre2-8", "crypto", "ssl", "pcap", "glib-2.0"]) func privateSystemLibrariesBelongToTheProject(_ name: String) { #expect(!SystemLibraries.isKnown(name)) }

    @Test(arguments: ["z", "c++", "sqlite3.0", "resolv.9", "iconv", "xml2", "System"]) func publicSystemLibrariesAreKnown(_ name: String) { #expect(SystemLibraries.isKnown(name)) }

    @Test func recognizesDynamicAndUniversalFiles() throws {
        func little(_ values: [UInt32]) -> Data { values.reduce(into: Data()) { data, value in withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } } }
        func big(_ values: [UInt32]) -> Data { values.reduce(into: Data()) { data, value in withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) } } }
        let dynamic = little([0xFEED_FACF, 0x0100_000C, 0, 6, 0, 0, 0, 0]), intel = little([0xFEED_FACF, 0x0100_0007, 3, 6, 0, 0, 0, 0])
        let temp = try TempProject()
        try temp.write("d", dynamic)
        try temp.write("i", intel)
        try temp.write("u", big([0xCAFE_BABE, 2, 0x0100_0007, 3, 48, 32, 0, 0x0100_000C, 0, 80, 32, 0]) + intel + dynamic)
        try temp.write("rotto", big([0xCAFE_BABE, 1, 0x0100_000C, 0, 4000, 32, 0]))
        func file(_ name: String) throws -> MachOFile { try MachOFile(temp.root.appendingPathComponent(name)) }
        #expect(try file("d").isDynamic && file("u").isDynamic)
        #expect(try !file("i").hasArm64 && !file("rotto").hasArm64)

        // Un framework dinamico finisce nell'app senza header.
        try temp.write("Ads.xcframework/Info.plist", try Self.info([("ios-arm64", "Ads.framework", nil, nil), ("ios-arm64-simulator", "Ads.framework", nil, "simulator")]))
        for slice in ["ios-arm64", "ios-arm64-simulator"] {
            try temp.write("Ads.xcframework/\(slice)/Ads.framework/Ads", Data(contentsOf: temp.root.appendingPathComponent("u")))
            try temp.write("Ads.xcframework/\(slice)/Ads.framework/Info.plist", slice)
            try temp.write("Ads.xcframework/\(slice)/Ads.framework/Headers/Ads.h", "")
        }
        let binary = try ResolvedBinary(temp.root.appendingPathComponent("Ads.xcframework"), platform: .simulator)
        let app = temp.root.appendingPathComponent("X.app")
        try BinaryEmbedder.embed(try #require(binary.embed), into: app)
        #expect(FileTree.allFiles(in: app).map(\.0) == ["Frameworks/Ads.framework/Ads", "Frameworks/Ads.framework/Info.plist"])
        #expect(try Data(contentsOf: app.appendingPathComponent("Frameworks/Ads.framework/Ads")) == dynamic)
        #expect(try String(contentsOf: app.appendingPathComponent("Frameworks/Ads.framework/Info.plist"), encoding: .utf8) == "ios-arm64-simulator")
    }

    @Test func parsesLinkerFlags() {
        let options = LinkerOptions(BuildSettings.split(#"$(inherited) -lc++ -framework Metal -weak_framework "ActivityKit" -ObjC -Wl,-lz -Xlinker -sectcreate"#))
        #expect(options.libraries == ["c++", "z"] && options.frameworks == ["Metal"] && options.weakFrameworks == ["ActivityKit"])
        #expect(options.flags == ["-ObjC"] && options.ignored == ["-sectcreate"])
    }

    private static let script = """
    #!/bin/bash
    SIMULATOR="${SIMULATOR:-1}"
    cargo build --release
    xcodebuild -create-xcframework "${slices[@]}" -output "$ROOT/Motore.xcframework"
    """
    private static let spec = """
    {"name": "A", "targets": {"A": {"type": "application", "platform": "iOS", "sources": ["App"], "dependencies": [{"framework": "Motore.xcframework", "embed": false}, {"sdk": "libz.tbd"}],
      "settings": {"PRODUCT_BUNDLE_IDENTIFIER": "it.a", "OTHER_LDFLAGS": "-lc++"}}}}
    """

    @Test func explainsHowToCreateAMissingFramework() throws {
        let temp = try TempProject(["project.yml": Self.spec, "App/A.swift": "@main struct A {}", "build-rust.sh": Self.script,
                                    "scripts/ipa.sh": "# -create-xcframework\n[ -d Motore.xcframework ] || bash build-rust.sh", "build.command": "echo Motore.xcframework"])
        let project = try temp.load()
        #expect(project.targets[0].systemLibraries == ["z"])
        let missing = project.missingBinaries(for: "A", store: nil)
        #expect(missing.map(\.name) == ["Motore.xcframework"])
        let recipe = try #require(missing.first?.recipe)
        #expect(recipe.script == "build-rust.sh" && recipe.usesRust)
        let workflow = try #require(try project.preparationFiles(for: "A", binaries: nil).first?.text)
        #expect(workflow.contains("runs-on: \"macos-latest\"\n") && workflow.contains("SIMULATOR=0 bash './build-rust.sh'") && workflow.contains("aarch64-apple-ios"))
        #expect(workflow.contains("xcodegen generate") && workflow.contains("xcodebuild build -project"))
        #expect(BuildFailure.missingBinaries(missing).messageText().contains("Manca Motore.xcframework: non è nel progetto."))
    }

    @Test(.enabled(if: Tool.hasClang)) func buildsWithAnImportedFramework() async throws {
        let setup = try BuildTests.Setup(try TempProject(["project.yml": Self.spec, "App/A.swift": "import Motore\n@main struct A {}"]))
        await #expect(throws: BuildFailure.missingBinaries([MissingBinary(name: "Motore.xcframework", recipe: nil)])) { try await setup.build(target: "A") }
        #expect(setup.fake.calls.isEmpty)

        try setup.engine.write("app/SDK/iphoneos/usr/lib/libz.tbd", "")
        let artifact = try TempProject()
        try Self.makeFramework(in: artifact, at: "dentro/Motore.xcframework")
        let store = BinaryStore(folder: setup.engine.root.appendingPathComponent("binari"))
        let found = try Self.find(in: artifact.root)
        #expect(throws: OnDeviceError.self) { try store.install(found, for: ["Altro.xcframework"]) }
        try store.install(found, for: ["Motore.xcframework"])
        _ = try await setup.build(target: "A", binaries: store)
        let headers = store.folder.appendingPathComponent("Motore.xcframework/ios-arm64/Headers").path
        #expect(setup.fake.calls.first?.contains(headers) == true)
        let link = try #require(setup.fake.calls.last)
        #expect(link.contains(store.folder.appendingPathComponent("Motore.xcframework/ios-arm64/libmotore.a").path) && link.contains("-lz"))

        // Un framework ricreato fa ricompilare chi lo usa.
        let count = setup.fake.modules.count
        _ = try await setup.build(target: "A", binaries: store)
        #expect(setup.fake.modules.count == count)
        try Data("int altro(void);\n".utf8).write(to: URL(fileURLWithPath: headers + "/motore.h"))
        _ = try await setup.build(target: "A", binaries: store)
        #expect(setup.fake.modules.count == count + 1)
    }

    /// Gli "zip" di queste prove sono file che contengono il percorso di una cartella.
    private static func find(in folder: URL, name: String = "archivio") throws -> [ImportedContent.Binary] {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        guard case .binaries(let list) = try ImportedContent.find(in: folder, name: name, scratch: scratch, unzip: { zip, target in
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(atPath: String(contentsOf: zip, encoding: .utf8), toPath: target.path)
        }) else { return [] }
        return list
    }

    @Test(.enabled(if: Tool.hasClang)) func findsFrameworksHoweverTheyWereZipped() throws {
        let temp = try TempProject(), name = "Motore.xcframework"
        func installed(_ folder: String, _ zip: String = "archivio", for used: [String] = ["Motore.xcframework"]) throws -> [String] {
            let store = BinaryStore(folder: temp.root.appendingPathComponent("importati/\(UUID().uuidString)"))
            let names = try store.install(try Self.find(in: temp.root.appendingPathComponent(folder), name: zip), for: used)
            #expect(store.installed.map(\.name) == names)
            return names
        }
        // Subito dentro, con accanto ciò che aggiunge il Mac.
        try Self.makeFramework(in: temp, at: "a/\(name)")
        try temp.write("a/__MACOSX/\(name)/._Info.plist", "")
        #expect(try installed("a") == [name])
        // Il framework stesso, oppure solo il suo contenuto.
        #expect(try installed("a/\(name)") == [name])
        try FileManager.default.copyItem(at: temp.root.appendingPathComponent("a/\(name)"), to: temp.root.appendingPathComponent("b"))
        #expect(try installed("b", name) == [name])
        #expect(try installed("b", "Senza titolo") == [name])
        #expect(throws: OnDeviceError.self) { try installed("b", "Senza titolo", for: ["Uno.xcframework", "Due.xcframework"]) }
        // Uno zip dentro lo zip, come negli artifact di GitHub.
        try temp.write("c/build/\(name).zip", temp.root.appendingPathComponent("a").path)
        #expect(try installed("c") == [name])
        try temp.write("d/\(name).zip", temp.root.appendingPathComponent("b").path)
        #expect(try installed("d") == [name])
        // Con altri file, e solo una parte di ciò che serve.
        #expect(try installed("a", for: ["Altro.xcframework", name]) == [name])

        try temp.write("vuoto/leggimi.txt", "")
        #expect(throws: OnDeviceError("Nel file scelto non ci sono framework (.xcframework, .framework, .a, .dylib) né una preparazione di ActionsRunner.")) { try installed("vuoto") }
        #expect(throws: OnDeviceError("Il file contiene Motore.xcframework, ma il progetto usa Altro.xcframework.")) { try installed("a", for: ["Altro.xcframework"]) }
        // Un framework non valido non sostituisce quello che c'era.
        let store = BinaryStore(folder: temp.root.appendingPathComponent("importati/x"))
        try store.install(try Self.find(in: temp.root.appendingPathComponent("a")), for: [name])
        try temp.write("rotto/\(name)/Info.plist", "")
        #expect(throws: OnDeviceError.self) { try store.install(try Self.find(in: temp.root.appendingPathComponent("rotto")), for: [name]) }
        #expect(throws: Never.self) { try ResolvedBinary(#require(store.url(name)), platform: .device) }
        #expect(store.installed.map(\.name) == [name])
    }

    @Test(.enabled(if: Tool.hasClang)) func anImportedFrameworkCanBeUpdated() throws {
        let temp = try TempProject(["project.yml": Self.spec, "App/A.swift": "import Motore\n@main struct A {}"]), other = try TempProject()
        try Self.makeFramework(in: other)
        let project = try temp.load(), store = BinaryStore(folder: other.root.appendingPathComponent("importati"))
        for _ in 0..<2 {
            // Anche quando c'è già, il progetto continua a chiederlo per nome.
            #expect(project.externalBinaries(for: "A") == ["Motore.xcframework"])
            try store.install(try Self.find(in: other.root), for: project.externalBinaries(for: "A"))
            #expect(project.missingBinaries(for: "A", store: store).isEmpty)
        }
        try Self.makeFramework(in: temp)
        #expect(project.externalBinaries(for: "A").isEmpty)
    }
}
