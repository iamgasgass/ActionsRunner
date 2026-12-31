import Foundation
import Testing
@testable import OnDeviceKit

private let env = PackageBuildEnvironment(triple: "arm64-apple-ios26.0", sdk: "/sdk", resourceDir: "/res", moduleCachePath: "/cache", compilerID: "prova", sdkVersion: "26.0")

private func package(_ repo: String, _ body: String, _ files: [String: String], products: [String]) throws -> PackageBuildInput {
    PackageBuildInput(identity: PackageIdentity(owner: "o", repo: repo), tag: PackageTag(name: "1.0.0", version: SemanticVersion(1, 0, 0), commit: nil), directory: try makePackageTree(files),
                      manifest: try PackageManifest.parse("// swift-tools-version:5.9\nimport PackageDescription\nimport CompilerPluginSupport\n\(body)"), products: products, dependencies: [])
}

/// Un pacchetto con una macro, che usa un modulo in comune con l'app e una libreria di un altro pacchetto.
private func packages(macro: String = "struct Raddoppia {}") throws -> [PackageBuildInput] {
    [try package("Magie", """
     let package = Package(name: "Magie", products: [.library(name: "Magie", targets: ["Magie"])],
       dependencies: [.package(url: "https://github.com/swiftlang/swift-syntax.git", "509.0.0"..<"604.0.0"), .package(url: "https://github.com/o/attrezzi", from: "1.0.0")],
       targets: [.macro(name: "MagieMacro", dependencies: ["Comune", .product(name: "SwiftSyntaxMacros", package: "swift-syntax"), .product(name: "SwiftCompilerPlugin", package: "swift-syntax"),
                                                         .product(name: "Attrezzi", package: "attrezzi")]),
                 .target(name: "Comune"), .target(name: "Magie", dependencies: ["MagieMacro", "Comune"]), .testTarget(name: "Prove", dependencies: ["MagieMacro"])])
     """, ["Sources/MagieMacro/M.swift": macro, "Sources/Comune/C.swift": "public let c = 1", "Sources/Magie/L.swift": "public let l = 1"], products: ["Magie"]),
     try package("attrezzi", """
     let package = Package(name: "Attrezzi", products: [.library(name: "Attrezzi", targets: ["Attrezzi"])], dependencies: [.package(url: "https://github.com/apple/swift-syntax", from: "600.0.0")],
       targets: [.target(name: "Attrezzi", dependencies: [.product(name: "SwiftSyntaxBuilder", package: "swift-syntax")], linkerSettings: [.linkedLibrary("z")])])
     """, ["Sources/Attrezzi/A.swift": "public let a = 1"], products: ["Attrezzi"])]
}

@Suite struct MacroTests {
    @Test func macrosAreBuiltApartFromTheApp() throws {
        let cache = try makeScratchDirectory()
        let plan = try PackageBuildPlan.make(imports: ["Magie"], packages: packages(), env: env, cacheRoot: cache)
        #expect(plan.steps.map { "\($0.module)\($0.isHost ? "*" : "")" } == ["SwiftCompilerPlugin*", "Comune*", "Attrezzi*", "MagieMacro*", "Comune", "Magie"])
        let macro = try #require(plan.steps.first { $0.kind == .macro }), library = try #require(plan.steps.last)
        #expect(macro.linked.map(\.module) == ["Comune", "Attrezzi", "SwiftCompilerPlugin"])
        // Lo stesso modulo si compila due volte, per la macro e per l'app.
        #expect(Set(plan.steps.filter { $0.module == "Comune" }.map(\.key)).count == 2)
        let flags = ["-load-resolved-plugin", "\(macro.macroFile.path)##MagieMacro"]
        #expect(plan.appMacroFlags == flags && library.clangFlags == flags && library.compile.usesMacros && !library.compile.isHost)
        #expect(macro.compile.isHost && macro.compile.abiName == "MagieMacro_\(macro.key.prefix(16))" && macro.clangFlags.isEmpty)
        #expect(MacroFile.abiName(module: "MagieMacro", path: macro.macroFile.path) == macro.abiName && MacroFile.abiName(module: "X", path: "/a/libX.dylib") == nil)
        // Nell'app non arriva niente di ciò che serve solo alla macro.
        let shipped = plan.steps.suffix(2)
        #expect(plan.objectPaths == shipped.map(\.objectFile.path) && plan.appImportPaths == shipped.map(\.directory.path) && plan.libraries.isEmpty && plan.appClangFlags.isEmpty && plan.clangArguments.isEmpty)
        #expect(library.importPaths == [plan.steps[4].directory.path])
        // Cambiata la macro, cambia anche chi la usa.
        let other = try PackageBuildPlan.make(imports: ["Magie"], packages: packages(macro: "struct Triplica {}"), env: env, cacheRoot: cache)
        #expect(zip(plan.steps, other.steps).map { $0.key != $1.key } == [false, false, false, true, false, true])
    }

    @Test func macrosAreLinkedAfterCompiling() throws {
        let plan = try PackageBuildPlan.make(imports: ["Magie"], packages: packages(), env: env, cacheRoot: makeScratchDirectory())
        let linked = Box<[String]>([])
        func run(fails: Bool) -> PackageBuildResult {
            PackageBuildRunner(moduleArguments: { [$0.moduleOut, $0.objectOut] }, compile: { _, arguments in
                for path in arguments { FileManager.default.createFile(atPath: path, contents: Data()) }
                return PackageCompileOutput(exitCode: 0, log: "")
            }, linkMacro: { step, objects in
                linked.value += objects.map { URL(fileURLWithPath: $0).lastPathComponent }
                return PackageCompileOutput(exitCode: fails ? 1 : 0, log: "no")
            }).run(plan) { _ in }
        }
        guard case .failed(let step, 1, "no") = run(fails: true) else { Issue.record("doveva fallire"); return }
        #expect(step.module == "MagieMacro" && linked.value == ["Comune.o", "Attrezzi.o", "SwiftCompilerPlugin.o", "MagieMacro.o"])
        #expect(try String(contentsOf: plan.steps[0].sources[0], encoding: .utf8) == SwiftSyntaxPackage.compilerPlugin)
        #expect(run(fails: false) == .built(compiled: ["MagieMacro", "Comune", "Magie"], reused: ["SwiftCompilerPlugin", "Attrezzi"]))
    }

    @Test func compilerArguments() throws {
        var env = BuildEnvironment(triple: "arm64-apple-ios26.0-simulator", sdk: "/sdk", resourceDir: "/res", moduleCachePath: "/cache", pluginServerPath: "/server", pluginPath: "/plugins",
                                   linkPlatform: "ios-simulator", minOS: "26.0", sdkVersion: "26.0", clangRuntime: "/rt.a", compilerID: "x")
        var compile = PackageModuleCompile(sources: [URL(fileURLWithPath: "/M.swift")], moduleName: "M", swiftVersion: 5, settings: [], importPaths: [], objectOut: "/M.o", moduleOut: "/M.swiftmodule")
        compile.isHost = true
        compile.abiName = "M_1"
        #expect(throws: OnDeviceError.self) { try BuildArgs.package(compile, env: env, optimize: true) }
        env.macroModules = "/moduli"; env.macroGate = "/porta"
        let macro = try BuildArgs.package(compile, env: env, optimize: true)
        #expect(macro.contains("arm64-apple-ios17.0-simulator") && macro.contains("/moduli") && macro.contains("M_1") && macro.contains("/server"))
        compile.isHost = false
        compile.usesMacros = true
        let user = try BuildArgs.package(compile, env: env, optimize: true)
        #expect(user.contains("arm64-apple-ios26.0-simulator") && user.contains("/porta") && !user.contains("/server") && !user.contains("/moduli"))
        env.cxxOverlay = "/overlay"
        #expect(try !BuildArgs.package(compile, env: env, optimize: true).contains("-vfsoverlay"))
        // Gli header di C++ servono solo a chi usa C++ da Swift.
        func swift(_ values: [String: String]) -> SwiftModuleOptions {
            var settings = BuildSettings()
            settings.push(values, configuration: "Debug")
            return SwiftModuleOptions(settings: settings, configuration: "Debug", sourceRoot: URL(fileURLWithPath: "/"), root: URL(fileURLWithPath: "/")) { _ in }
        }
        let options = swift(["SWIFT_OBJC_INTEROP_MODE": "objcxx", "CLANG_CXX_LANGUAGE_STANDARD": "c++20"])
        #expect(options.flags.contains(SwiftModuleOptions.cxxInterop) && options.flags.contains("-std=c++20"))
        let cxx = PackageModuleCompile(sources: compile.sources, moduleName: "M", swiftVersion: 5, settings: options.flags, importPaths: [], objectOut: "/M.o", moduleOut: "/M.swiftmodule")
        #expect(try BuildArgs.package(cxx, env: env, optimize: true).value(after: "-vfsoverlay") == "/overlay")
        // La cartella più interna per prima, altrimenti la nasconderebbe l'altra.
        let folder = try makeScratchDirectory(), overlay = try HeaderOverlay.write(env, in: folder)
        let roots = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: overlay)) as? [String: Any])["roots"] as? [[String: String]]
        #expect(roots?.map { $0["name"] } == ["/sdk/usr/include/c++/v1", "/sdk/usr/include"] && roots?.map { $0["external-contents"] } == ["/res/c++/v1", "/res/sdk-headers"])
        #expect(swift(["CLANG_CXX_LANGUAGE_STANDARD": "c++20"]).flags.isEmpty)
        let link = BuildArgs.linkMacro(objects: ["/M.o"], output: "/M.macro", frameworks: ["Foundation"], libraries: ["z"], env: env)
        #expect(link.contains("-dylib") && link.contains("dynamic_lookup") && link.contains("17.0") && link.contains("-lz"))
        // Un iPhone chiude l'app a chi salta in una pagina che ha anche dei dati.
        #expect(link.joined(separator: " ").contains("-sectalign __TEXT __text 4000") && link.first { $0.hasSuffix(".o") }?.hasSuffix("/odk-separa.o") == true)
    }
}

private final class Box<Value>: @unchecked Sendable {
    var value: Value
    init(_ value: Value) { self.value = value }
}
