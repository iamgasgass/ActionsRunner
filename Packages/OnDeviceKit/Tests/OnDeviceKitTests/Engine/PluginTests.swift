import Foundation
import Testing
@testable import OnDeviceKit

private let env = PackageBuildEnvironment(triple: "arm64-apple-ios26.0", sdk: "/sdk", resourceDir: "/res", moduleCachePath: "/cache", compilerID: "prova", sdkVersion: "26.0")

private func package(_ repo: String, _ body: String, _ files: [String: String], products: [String]) throws -> PackageBuildInput {
    PackageBuildInput(identity: PackageIdentity(owner: "o", repo: repo), tag: PackageTag(name: "1.0.0", version: SemanticVersion(1, 0, 0), commit: nil), directory: try makePackageTree(files),
                      manifest: try PackageManifest.parse("// swift-tools-version:5.9\nimport PackageDescription\n\(body)"), products: products, dependencies: [])
}

/// Una libreria con una parte scritta da un plugin di un altro pacchetto, il cui strumento ha a sua volta una parte scritta da un plugin.
private func packages(tool: String = "print(1)") throws -> [PackageBuildInput] {
    [try package("libro", """
     let package = Package(name: "Libro", products: [.library(name: "Libro", targets: ["Libro"])],
       dependencies: [.package(url: "https://github.com/o/penna", from: "1.0.0")],
       targets: [.target(name: "Libro", dependencies: ["Base"], exclude: ["note"], resources: [.process("Res")], plugins: [.plugin(name: "PennaPlugin", package: "penna")]), .target(name: "Base")])
     """, ["Sources/Libro/L.swift": "public let l = 1", "Sources/Libro/penna.yaml": "a: 1", "Sources/Libro/Res/x.json": "{}", "Sources/Libro/note/n.txt": "", "Sources/Base/B.swift": "public let b = 1"], products: ["Libro"]),
     try package("penna", """
     let package = Package(name: "Penna", products: [.plugin(name: "PennaPlugin", targets: ["PennaPlugin"]), .executable(name: "penna-cli", targets: ["Cli"])],
       targets: [.plugin(name: "PennaPlugin", capability: .buildTool(), dependencies: ["Cli", "Pronto"]), .executableTarget(name: "Cli", dependencies: ["Inchiostro"], plugins: ["Interno"]),
                 .target(name: "Inchiostro"), .plugin(name: "Interno", capability: .buildTool(), dependencies: ["Piccolo"]), .executableTarget(name: "Piccolo"),
                 .binaryTarget(name: "Pronto", path: "Pronto.artifactbundle")])
     """, ["Plugins/PennaPlugin/P.swift": "import PackagePlugin", "Plugins/Interno/I.swift": "import PackagePlugin", "Sources/Cli/main.swift": tool, "Sources/Inchiostro/I.swift": "public let i = 1",
           "Sources/Piccolo/P.swift": "@main struct P { static func main() {} }"], products: ["PennaPlugin", "penna-cli"])]
}

@Suite struct PluginTests {
    private func graph(_ list: [PackageBuildInput], plugins: Set<String> = []) throws -> PackageBuildPlan.Graph { try #require(try PackageBuildPlan.graph(imports: ["Libro"], products: [], plugins: plugins, packages: list)) }

    @Test func pluginsRunBeforeWhoNeedsThem() throws {
        let list = try packages(), graph = try graph(list), cache = try makeScratchDirectory()
        let tasks = try PackageBuildPlan.pluginTasks(graph, plugins: [])
        // Prima il plugin da cui dipende lo strumento dell'altro.
        #expect(tasks.map { "\($0.plugin.target) \($0.target!.target)\($0.target!.isHost ? "*" : "")" } == ["Interno Cli*", "PennaPlugin Libro"])
        let outer = tasks[1].plugin
        #expect(try PackageBuildPlan.tools(of: outer, in: graph).map { switch $0 { case .program(let name, _): name; case .binary(_, let target): "[\(target.name)]" } } == ["Cli", "[Pronto]"])

        let plan = try PackageBuildPlan.make(graph, roots: [outer, .init(package: outer.package, target: "Cli", isHost: true)], env: env, cacheRoot: cache)
        #expect(plan.steps.map(\.module) == ["PackagePlugin", "XcodeProjectPlugin", "PennaPlugin", "Inchiostro", "Cli"] && plan.steps.allSatisfy(\.isHost))
        let plugin = plan.steps[2], tool = plan.steps[4]
        #expect(plugin.linked.map(\.module) == ["PackagePlugin", "XcodeProjectPlugin"] && plugin.importPaths.count == 2 && !plugin.isScript && plugin.programFile?.lastPathComponent == "PennaPlugin")
        #expect(tool.linked.map(\.module) == ["Inchiostro"] && tool.isScript && tool.programFile?.path.hasSuffix("/bin/Cli") == true && tool.compile.packageName == "penna")
        #expect(plan.steps.allSatisfy { $0.abiName?.hasPrefix($0.module + "_") == true })

        // Ciò che scrive un plugin fa parte del target, e ne cambia la chiave.
        let folder = try makePackageTree(["Scritto.swift": "let s = 1", "nuovo.json": "{}"]), files = PackageBuildPlan.Generated(sources: [folder.appendingPathComponent("Scritto.swift")], resources: [folder.appendingPathComponent("nuovo.json")])
        let before = try PackageBuildPlan.make(graph, env: env, cacheRoot: cache), after = try PackageBuildPlan.make(graph, generated: [try #require(tasks[1].target): files], env: env, cacheRoot: cache)
        // Nell'app non arriva niente dei plugin.
        #expect(before.steps.map(\.module) == ["Base", "Libro"] && after.steps.map(\.module) == ["Base", "Libro"] && before.objectPaths.count == 2)
        #expect(before.steps[0].key == after.steps[0].key && before.steps[1].key != after.steps[1].key)
        #expect(after.steps[1].sources.map(\.lastPathComponent) == ["L.swift", "Scritto.swift", ResourceAccessor.fileName])
        #expect(after.steps[1].resourceBundle?.files.map(\.destination) == ["x.json", "nuovo.json"])
    }

    @Test func pluginsOfTheProject() throws {
        let list = try packages(), graph = try #require(try PackageBuildPlan.graph(imports: [], products: [], plugins: ["PennaPlugin"], packages: list))
        let node = try #require(PackageBuildPlan.plugin(named: "PennaPlugin", package: "penna", in: graph))
        #expect(node == PackageBuildPlan.plugin(named: "PennaPlugin", package: nil, in: graph) && node == PackageBuildPlan.plugin(named: "PennaPlugin", package: "Altro nome", in: graph))
        #expect(PackageBuildPlan.plugin(named: "Manca", package: nil, in: graph) == nil)
        #expect(try PackageBuildPlan.pluginTasks(graph, plugins: [node]).map(\.plugin.target) == ["Interno", "PennaPlugin"])
        #expect(try PackageBuildPlan.make(graph, env: env, cacheRoot: makeScratchDirectory()).isEmpty)
    }

    /// Ciò che serve a un plugin va scaricato, ma solo se qualcuno lo usa.
    @Test func inspectionSeparatesPrograms() throws {
        let list = try packages(), penna = try StorePackageInspector.inspect(list[1].manifest, root: list[1].directory), libro = try StorePackageInspector.inspect(list[0].manifest, root: list[0].directory)
        #expect(penna.usableProducts.isEmpty && Set(penna.programs.keys) == ["PennaPlugin", "penna-cli"] && penna.external.isEmpty)
        #expect(libro.external.map(\.product) == ["PennaPlugin"] && libro.external[0].isHost && libro.external[0].package == "penna")
    }

    @Test func describesThePackage() throws {
        let list = try packages(), graph = try graph(list), task = try #require(try PackageBuildPlan.pluginTasks(graph, plugins: []).last)
        let input = try PluginInput.package(try #require(task.target), in: graph)
        #expect(input.package == list[0].identity.id && input.target == "\(input.package)/Libro" && Set(input.targets.map(\.name)) == ["Libro", "Base"])
        let target = try #require(input.targets.first { $0.name == "Libro" })
        #expect(target.files.map { "\(URL(fileURLWithPath: $0.path).lastPathComponent) \($0.type)" }.sorted() == ["L.swift source", "penna.yaml unknown", "x.json resource"])
        #expect(target.dependencies == [.init(target: "\(input.package)/Base")] && target.type == "swift")
        #expect(String(decoding: try JSONEncoder().encode(input), as: UTF8.self).contains(#""moduleName":"Libro""#))
    }

    @Test func programsInArtifactBundles() throws {
        let root = try makePackageTree(["a.artifactbundle/info.json": """
        {"schemaVersion":"1.0","artifacts":{"gen":{"type":"executable","version":"1","variants":[{"path":"linux/gen","supportedTriples":["x86_64-unknown-linux-gnu"]},{"path":"mac/gen","supportedTriples":["x86_64-apple-macosx","arm64-apple-macosx"]}]}}}
        """, "a.artifactbundle/mac/gen": "x", "b.artifactbundle/info.json": #"{"artifacts":{"g":{"type":"executable","variants":[{"path":"../../g"}]}}}"#])
        let found = try BinaryArtifacts.programs(in: root.appendingPathComponent("a.artifactbundle"))
        #expect(found.map(\.name) == ["gen"] && found[0].file.path.hasSuffix("/mac/gen"))
        #expect(throws: OnDeviceError.self) { try BinaryArtifacts.programs(in: root.appendingPathComponent("b.artifactbundle")) }
    }

    @Test func machOFiles() {
        func big(_ value: UInt32) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
        let fat = [0xCAFEBABE, 2, 0x01000007, 3, 48, 4, 0, 0x0100000C, 0, 52, 3, 0].reduce(into: Data()) { $0 += big($1) } + Data("abcdXYZ".utf8)
        #expect(ProgramRunner.isProgram(fat) && ProgramRunner.slice(fat) == Data("XYZ".utf8))
        #expect(ProgramRunner.isProgram(Data([0xCF, 0xFA, 0xED, 0xFE, 0, 0, 0, 0, 0])) && !ProgramRunner.isProgram(Data("#!/bin/sh\necho".utf8)) && !ProgramRunner.isProgram(Data()))
        // Un file .class di Java comincia allo stesso modo.
        #expect(!ProgramRunner.isProgram(Data([0xCA, 0xFE, 0xBA, 0xBE, 0, 0, 0, 65, 0])))
        #expect(ProgramRunner.slice(fat.prefix(50)) == nil)
    }

    @Test func protocWithAPlugin() throws {
        let tool = try #require(ProtocTool(["--plugin=protoc-gen-swift=/bin/gen", "--swift_out=Visibility=Public:out", "--swift_opt=FileNaming=DropPath", "-I", "proto", "--fatal_warnings", "proto/a/b.proto"]))
        #expect(tool.outputs == [.init(name: "swift", program: "/bin/gen", folder: "out", options: ["Visibility=Public", "FileNaming=DropPath"])] && !tool.hasOwnWork)
        #expect(tool.describing(to: "/t") == ["-Iproto", "--fatal_warnings", "--descriptor_set_out=/t", "--include_imports", "--include_source_info", "proto/a/b.proto"])
        #expect(ProtocTool(["--cpp_out=x", "a.proto"]) == nil && ProtocTool(["--version"]) == nil)
        let mixed = try #require(ProtocTool(["--plugin=/x/protoc-gen-swift", "--cpp_out=c", "--swift_out=.", "--descriptor_set_out=d", "a.proto"]))
        #expect(mixed.hasOwnWork && mixed.rest == ["--descriptor_set_out=d", "--cpp_out=c"] && mixed.outputs[0].program == "/x/protoc-gen-swift")

        // Due file: quello chiesto e uno che importa.
        func proto(_ name: String) -> Data { ProtocTool.Wire.field(1, Data(name.utf8)) + Data([0x10, 0x96, 0x01]) }
        let set = ProtocTool.Wire.field(1, proto("z.proto")) + ProtocTool.Wire.field(1, proto("a/b.proto"))
        let fields = try ProtocTool.Wire.fields(try tool.request(tool.outputs[0], descriptors: set, folder: URL(fileURLWithPath: "/w")))
        #expect(fields.map(\.number) == [1, 2, 15, 15, 17] && fields[0].data == Data("a/b.proto".utf8) && fields[1].data == Data("Visibility=Public,FileNaming=DropPath".utf8) && fields[4].data == proto("a/b.proto"))

        let long = String(repeating: "x", count: 300)
        func file(_ name: String?, _ text: String) -> Data { ProtocTool.Wire.field(15, (name.map { ProtocTool.Wire.field(1, Data($0.utf8)) } ?? Data()) + ProtocTool.Wire.field(15, Data(text.utf8))) }
        let answer = try ProtocTool.answer(Data([0x10, 0x01]) + file("b.pb.swift", long) + file(nil, "fine"))
        #expect(answer.files.map(\.name) == ["b.pb.swift"] && answer.files[0].content == Data((long + "fine").utf8) && answer.error == nil)
        #expect(try ProtocTool.answer(ProtocTool.Wire.field(1, Data("no".utf8))).error == "no")
        #expect(throws: OnDeviceError.self) { try ProtocTool.Wire.fields(Data([0x0A, 0x05, 1])) }
        #expect(throws: OnDeviceError.self) { try ProtocTool.Wire.fields(Data(repeating: 0xFF, count: 20)) }
    }

    /// Un target Objective-C con risorse le trova con `SWIFTPM_MODULE_BUNDLE`.
    @Test func resourcesOfObjectiveC() throws {
        let list = [try package("oggetti", #"let package = Package(name: "Oggetti", products: [.library(name: "Oggetti", targets: ["Ogg-C"])], targets: [.target(name: "Ogg-C", resources: [.copy("a.txt")])])"#,
                                ["Sources/Ogg-C/a.m": "int a;", "Sources/Ogg-C/include/a.h": "", "Sources/Ogg-C/a.txt": ""], products: ["Oggetti"])]
        let plan = try PackageBuildPlan.make(imports: ["Ogg_C"], products: ["Oggetti"], packages: list, env: env, cacheRoot: makeScratchDirectory())
        let step = try #require(plan.steps.first)
        #expect(step.sources.map(\.lastPathComponent) == ["a.m", "resource_bundle_accessor.m"] && step.clang.objectiveC.suffix(2) == ["-include", step.directory.appendingPathComponent("resource_bundle_accessor.h").path])
        #expect(plan.resourceBundles.map(\.directoryName) == ["Oggetti_Ogg-C.bundle"])
        #expect(ResourceAccessor.native(module: "Ogg_C", bundleName: "x.bundle").header.contains("#define SWIFTPM_MODULE_BUNDLE Ogg_C_SWIFTPM_MODULE_BUNDLE()"))
    }
}
