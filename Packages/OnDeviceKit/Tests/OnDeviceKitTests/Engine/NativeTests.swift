import Foundation
import Testing
@testable import OnDeviceKit

@Suite struct NativeTests {
    private static let spec = """
    {"name": "Misto", "packages": {"Zeta": {"path": "Zeta"}}, "targets": {
      "App": {"type": "application", "platform": "iOS", "deploymentTarget": "17.0", "sources": ["App", {"path": "Altro/vecchio.m", "compilerFlags": "-fno-objc-arc -DVECCHIO"}],
        "settings": {"PRODUCT_BUNDLE_IDENTIFIER": "it.prova.misto", "GENERATE_INFOPLIST_FILE": true, "SWIFT_OBJC_BRIDGING_HEADER": "App/Ponte.h", "CLANG_CXX_LANGUAGE_STANDARD": "gnu++20",
          "GCC_PREPROCESSOR_DEFINITIONS": ["$(inherited)", "NOME=\\"due parole\\""], "HEADER_SEARCH_PATHS": ["$(SRCROOT)/Esterni/**", "$(SDKROOT)/usr/include"],
          "OTHER_CFLAGS": "-Wno-unused -fplugin=/x -mllvm -y"},
        "dependencies": [{"target": "Nucleo"}, {"package": "Zeta", "product": "Zeta"}]},
      "Nucleo": {"type": "framework", "platform": "iOS", "sources": ["Nucleo"]}}}
    """

    private func project() throws -> TempProject {
        try TempProject([
            "project.yml": Self.spec,
            "App/App.swift": "import SwiftUI\nimport Nucleo\n@main struct A {}", "App/Ponte.h": "#import \"Motore.h\"", "App/Interno/Motore.h": "", "App/Interno/Motore.mm": "", "App/calcolo.c": "", "App/veloce.S": "ret",
            "Altro/vecchio.m": "", "Esterni/lib/x.h": "",
            "Nucleo/Nucleo.h": "#import \"Pezzo.h\"", "Nucleo/Pezzo.h": "", "Nucleo/Pezzo.m": "", "Nucleo/N.swift": "public struct N {}",
            "Zeta/Package.swift": """
            // swift-tools-version: 5.9
            import PackageDescription
            let package = Package(name: "Zeta", products: [.library(name: "Zeta", targets: ["Zeta"])],
              targets: [.target(name: "Zeta", dependencies: ["CZeta"]),
                        .target(name: "CZeta", cSettings: [.define("ZETA"), .define("N", to: "3"), .headerSearchPath("interno"), .define("MAC", .when(platforms: [.macOS]))],
                                linkerSettings: [.linkedLibrary("z"), .linkedFramework("Security")])],
              cLanguageStandard: .gnu11, cxxLanguageStandard: .gnucxx17)
            """,
            "Zeta/Sources/Zeta/Z.swift": "import CZeta", "Zeta/Sources/CZeta/z.c": "int z;", "Zeta/Sources/CZeta/z.cpp": "int y;", "Zeta/Sources/CZeta/include/CZeta.h": "", "Zeta/Sources/CZeta/interno/i.h": "",
        ])
    }

    @Test func buildsMixedTargets() async throws {
        let setup = try BuildTests.Setup(try project())
        _ = try await setup.build()
        #expect(setup.fake.modules == ["Zeta", "Nucleo", "App"])
        #expect(Set(setup.fake.nativeFiles).isSuperset(of: ["z.c", "z.cpp", "Pezzo.m", "Motore.mm", "calcolo.c", "vecchio.m"]))
        func arguments(_ file: String) throws -> [String] { try #require(setup.fake.native.first { $0.value(after: "-c")?.hasSuffix("/" + file) == true }) }

        let c = try arguments("calcolo.c"), root = setup.temp.root.path
        #expect(c.contains("-DDEBUG=1") && c.contains("-DNOME=due parole") && c.contains("-O0") && c.contains("-fmodules") && c.contains("-Wno-unused") && c.contains("-std=gnu11"))
        // Le virgolette restano nel valore solo se protette, come in Xcode.
        #expect(BuildSettings.split(#"DEBUG=1 NOME=@\"due\ parole\""#) == ["DEBUG=1", #"NOME=@"due parole""#])
        #expect(!c.contains { $0.contains("plugin") || $0 == "-mllvm" || $0 == "-y" || $0.hasPrefix("-fobjc") })
        #expect(c.contains("\(root)/Esterni/lib") && c.contains { $0.hasSuffix("SDK/iphoneos/usr/include") } == false)
        #expect(c.value(after: "-target") == "arm64-apple-ios17.0" && c.contains("-fmodule-name=App"))
        let old = try arguments("vecchio.m")
        #expect(old.contains("-DVECCHIO") && old.lastIndex(of: "-fno-objc-arc")! > old.firstIndex(of: "-fobjc-arc")!)
        let cxx = try arguments("Motore.mm")
        #expect(cxx.contains("-std=gnu++20") && cxx.value(after: "-stdlib++-isystem")?.hasSuffix("ResourceDir/c++/v1") == true)
        // L'assembly passa dal preprocessore e poi si compila dentro a un file C.
        #expect(setup.fake.native.contains { $0.contains("-E") && $0.contains("assembler-with-cpp") } && setup.fake.nativeFiles.contains { $0.hasPrefix("veloce.S-") })

        let zeta = try arguments("z.c")
        #expect(zeta.contains("-DZETA=1") && zeta.contains("-DN=3") && !zeta.contains("-DMAC=1") && zeta.contains("-DSWIFT_PACKAGE=1") && zeta.contains("-std=gnu11"))
        #expect(zeta.contains("-I\(root)/Zeta/Sources/CZeta/interno") && zeta.contains("-I\(root)/Zeta/Sources/CZeta/include"))
        #expect(try arguments("z.cpp").contains("-std=gnu++17"))

        let nucleo = try #require(setup.fake.calls.first { $0.value(after: "-module-name") == "Nucleo" }), app = try #require(setup.fake.calls.first { $0.value(after: "-module-name") == "App" })
        #expect(nucleo.contains("-import-underlying-module") && !app.contains("-import-underlying-module"))
        let interfaces = setup.engine.root.appendingPathComponent("cache/Work/w/interfaces")
        #expect(["Nucleo/Nucleo-Swift.h", "App/App-Swift.h"].allSatisfy { FileManager.default.fileExists(atPath: interfaces.appendingPathComponent($0).path) })
        #expect(app.value(after: "-import-objc-header") == "\(root)/App/Ponte.h" && app.contains { $0.hasSuffix("App.hmap") } && app.contains { $0.hasPrefix("-fmodule-map-file=") })
        let framework = setup.engine.root.appendingPathComponent("cache/Work/w/headers/Frameworks/Nucleo.framework")
        let map = try String(contentsOf: framework.appendingPathComponent("Modules/module.modulemap"), encoding: .utf8)
        #expect(map.contains("umbrella header \"Nucleo.h\"") && map.contains("module Nucleo.Swift"))
        #expect(FileManager.default.fileExists(atPath: framework.appendingPathComponent("Headers/Pezzo.h").path))

        let link = try #require(setup.fake.calls.last { $0.contains("-platform_version") })
        #expect(link.contains("Security") && link.contains("Foundation"))
        #expect(link.filter { $0.contains("/native/") }.count == 5 && link.filter { $0.contains("/objects/z.c") }.count == 2)
    }

    @Test func recompilesOnlyChangedFiles() async throws {
        let setup = try BuildTests.Setup(try project())
        setup.fake.nativeHeaders = [setup.temp.root.appendingPathComponent("App/Interno/Motore.h").path]
        _ = try await setup.build()
        let first = setup.fake.nativeFiles.count
        _ = try await setup.build()
        #expect(setup.fake.nativeFiles.count == first)
        try setup.temp.write("App/calcolo.c", "int a;")
        _ = try await setup.build()
        #expect(Array(setup.fake.nativeFiles.dropFirst(first)) == ["calcolo.c"])
        // Un sorgente di un pacchetto locale cambia senza che cambi la versione.
        let modules = setup.fake.modules.count
        try setup.temp.write("Zeta/Sources/Zeta/Z.swift", "import CZeta\nlet a = 1")
        _ = try await setup.build()
        #expect(setup.fake.modules.dropFirst(modules).contains("Zeta"))
        setup.fake.failSource = "Pezzo.m"
        try setup.temp.write("Nucleo/Pezzo.m", "x")
        await #expect(throws: BuildFailure.compiler(module: "Nucleo", errors: 1)) { try await setup.build() }
        #expect(setup.events.diagnostics.last?.file == "Nucleo/Pezzo.m")
    }

    @Test func readsDependencyRules() {
        #expect(NativeCompiler.dependencies("a.o: /x/a\\ b.c \\\n  /x/c$$d.h \\\n  /y.h\n") == ["/x/a b.c", "/x/c$d.h", "/y.h"])
        #expect(NativeCompiler.dependencies("").isEmpty)
    }

    @Test func wrapsAssembly() {
        #expect(Assembly.wrap(".ascii \"a\\n\"\n\n\tret") == "__asm__(\n\".ascii \\\"a\\\\n\\\"\\n\"\n\"\\tret\\n\"\n);\n")
    }

    /// Rilegge la mappa come fa clang.
    /// Il `String.h` di una libreria nel repository (libplist) non deve prendere il posto di `<string.h>`, ma un header del repository si trova lo stesso.
    @Test func headersOfTheRepositoryNeverHideTheSystemOnes() async throws {
        #if os(macOS) || os(Linux)
        let setup = try BuildTests.Setup(try TempProject([
            "project.yml": #"{"name": "App", "targets": {"App": {"type": "application", "platform": "iOS", "sources": ["App"], "settings": {"base": {"PRODUCT_BUNDLE_IDENTIFIER": "it.prova.app"}}}}}"#,
            "App/App.swift": "@main struct App {}", "App/uno.c": "#include <string.h>\n#include <mio.h>\n#include <suo.h>\nunsigned long uno(void) { return strlen(\"a\") + MIO + SUO; }\n", "App/mio.h": "#define MIO 1\n",
            "terzi/plist/String.h": "#error preso quello sbagliato\n", "terzi/suo.h": "#define SUO 2\n"]))
        _ = try await setup.build()
        let arguments = try #require(setup.fake.native.first { $0.value(after: "-c")?.hasSuffix("/uno.c") == true })
        let search = zip(arguments, arguments.dropFirst()).filter { ["-I", "-iquote", "-idirafter"].contains($0.0) && $0.1.hasSuffix(".hmap") }.flatMap { [$0.0, $0.1] }
        #expect(search.count == 6)
        let clang = ["/usr/bin/clang"].first { FileManager.default.isExecutableFile(atPath: $0) }
        guard let clang else { return }
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: clang)
        process.arguments = ["-fsyntax-only"] + search + [setup.temp.root.appendingPathComponent("App/uno.c").path]
        process.standardError = pipe
        try process.run()
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "\(text)")
        #endif
    }

    @Test func writesHeaderMaps() throws {
        let entries: [(name: String, path: String)] = (0..<200).map { (name: "Header\($0).h", path: "/progetto/cartella \($0 % 7)/Header\($0).h") } + [("header1.H", "/doppio"), ("Solo.h", "Nucleo/Solo.h")]
        let data = HeaderMap.data(entries)
        func word(_ offset: Int) -> Int { (0..<4).reduce(0) { $0 | Int(data[offset + $1]) << (8 * $1) } }
        #expect(word(0) == 0x686D_6170 && word(4) == 1 && word(12) == 201)
        let strings = word(8), count = word(16)
        #expect(count.nonzeroBitCount == 1 && strings == 24 + count * 12)
        func text(_ offset: Int) -> String { String(decoding: data[(strings + offset)...].prefix { $0 != 0 }, as: UTF8.self) }
        func find(_ name: String) -> String? {
            var index = name.lowercased().utf8.reduce(0) { $0 + Int($1) * 13 }
            while true {
                let bucket = 24 + (index & (count - 1)) * 12
                guard word(bucket) != 0 else { return nil }
                if text(word(bucket)).lowercased() == name.lowercased() { return text(word(bucket + 4)) + text(word(bucket + 8)) }
                index += 1
            }
        }
        for entry in entries where entry.path != "/doppio" { #expect(find(entry.name) == entry.path) }
        #expect(find("Assente.h") == nil)
    }
}
