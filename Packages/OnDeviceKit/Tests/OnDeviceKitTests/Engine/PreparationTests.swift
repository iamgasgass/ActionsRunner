import Foundation
import Testing
@testable import OnDeviceKit

@Suite struct PreparationTests {
    private static let workflow = """
    {"name": "Build", "on": {"push": {}}, "env": {"MOTORE": "YES", "CALCOLATA": "${{ github.sha }}", "ATTIVA": true},
     "jobs": {
       "test": {"runs-on": "macos-15", "steps": [{"run": "xcodebuild test -scheme App -destination 'platform=iOS Simulator'"}]},
       "linux": {"runs-on": "ubuntu-latest", "steps": [{"run": "xcodebuild archive"}]},
       "ipa": {"runs-on": "xcode-27", "needs": "test", "if": "github.ref == 'x'", "env": {"SCHEMA": "App"}, "strategy": {"matrix": {"tipo": ["a", "b"]}},
         "permissions": {"contents": "write"},
         "steps": [
           {"uses": "actions/checkout@v6", "with": {"ref": "main", "submodules": true}},
           {"name": "Versione", "run": "xcodebuild -version"},
           {"name": "Prepara", "run": "./prepara.sh"},
           {"name": "Pubblica", "run": "git push origin HEAD"},
           {"name": "Archivia", "env": {"CONF": "Release"}, "run": "set -e\\n./script/ipa.sh"},
           {"uses": "actions/upload-artifact@v6"}]}}}
    """
    private static let files = [
        ".github/workflows/build.yml": workflow, "prepara.sh": "xcodebuild -create-xcframework -library x -output Motore.xcframework",
        "script/ipa.sh": "# xcodebuild test\nxcodebuild archive \\\n  -scheme App -destination generic/platform=iOS",
        "project.yml": """
        {"name": "Prova", "include": [{"path": "motore.yml", "enable": "${MOTORE}"}],
         "targets": {
           "App": {"type": "application", "platform": "iOS", "sources": ["App", "Creati.swift"],
             "settings": {"PRODUCT_BUNDLE_IDENTIFIER": "it.prova.app", "GENERATE_INFOPLIST_FILE": true},
             "dependencies": [{"target": "Widget"}, {"target": "Orologio"}]},
           "Orologio": {"type": "application", "platform": "watchOS", "sources": ["Orologio"]},
           "Widget": {"type": "app-extension", "platform": "iOS", "sources": ["Widget"], "settings": {"PRODUCT_BUNDLE_IDENTIFIER": "it.prova.app.widget", "GENERATE_INFOPLIST_FILE": true}}}}
        """,
        "motore.yml": #"{"targets": {"App": {"dependencies": [{"framework": "gen/Motore.framework"}], "postCompileScripts": [{"name": "Copia", "script": "x"}]}}}"#,
        "App/App.swift": "import Motore\n@main struct App {}", "App/Vecchio.json": "{}", "App/Main.storyboard": "a", "App/Azioni.swift": "import AppIntents\nstruct A {}",
        "Widget/W.swift": "import WidgetKit\n@main struct W {}",
    ]

    /// Un Mach-O arm64 minimo: 6 = libreria dinamica, 2 = eseguibile.
    private static func machO(_ type: UInt32) -> Data {
        [0xFEED_FACF, 0x0100_000C, 0, type, 0, 0, 0, 0].reduce(into: Data()) { data, value in withUnsafeBytes(of: UInt32(value).littleEndian) { data.append(contentsOf: $0) } }
    }
    private static func plist(_ values: [String: Any]) throws -> Data { try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0) }

    @discardableResult private static func run(_ tool: String, _ arguments: [String], in folder: URL, temp: URL) throws -> (code: Int32, output: String) {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [tool] + arguments
        process.currentDirectoryURL = folder
        process.environment = ProcessInfo.processInfo.environment.merging(["RUNNER_TEMP": temp.path, "HOME": temp.path]) { _, new in new }
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (process.terminationStatus, output)
    }

    @Test func findsTheWorkflowThatBuildsTheApp() throws {
        let temp = try TempProject(Self.files)
        let project = try temp.load()
        let workflow = try #require(project.workflow)
        #expect(workflow.path == ".github/workflows/build.yml" && workflow.buildStep == 4)
        #expect(workflow.variables == ["MOTORE": "YES", "ATTIVA": "true", "SCHEMA": "App", "CONF": "Release"])
        // La variabile attiva l'include: ora il progetto è lo stesso di GitHub.
        let app = try #require(project.apps.first)
        #expect(app.binaries.map(\.name) == ["Motore.framework"] && app.scripts.map(\.name) == ["Copia"])
        #expect(app.missing.map(\.lastPathComponent) == ["Creati.swift"])

        let gaps = project.gaps(for: "App", binaries: nil, prepared: nil)
        try #require(gaps.map(\.kind) == [.files, .resources, .companions])
        #expect(gaps[0].names == ["Motore.framework", "Creati.swift"] && gaps[0].isBlocking && !gaps[1].isBlocking && gaps[2].names == ["Orologio"])
        // Di uno script si sa che non si può eseguire solo dopo averci provato.
        let store = PreparedStore(folder: temp.root.appendingPathComponent("preparati"))
        store.markScripts(Set(app.scripts.map(\.id)))
        #expect(project.gaps(for: "App", binaries: nil, prepared: store).first { $0.kind == .scripts }?.names == ["Copia"])
    }

    @Test(arguments: [("xcodebuild -version", nil), ("command -v xcodebuild", nil), ("xcodebuild test -scheme A", nil), ("echo ok", nil), ("xcodebuild -exportArchive -archivePath x", nil),
                      ("xcodebuild -scheme A -sdk iphoneos archive | tee log", 20), ("xcodebuild \"${ARGS[@]}\"", 10), ("xcrun xcodebuild build -destination 'platform=iOS Simulator'", 2),
                      ("bundle exec fastlane beta", 6), ("xcodebuild -create-xcframework -output x\nxcodebuild -target A", 10)] as [(String, Int?)])
    func recognizesBuildCommands(script: String, score: Int?) throws {
        #expect(BuildWorkflow.score(script, root: try TempProject().root) == score)
    }

    @Test func writesTheSameStepsUpToTheBuild() throws {
        let temp = try TempProject(Self.files)
        let files = try temp.load().preparationFiles(for: "App", binaries: nil)
        #expect(files.map(\.path) == [".github/workflows/actionsrunner-frameworks.yml", ".github/actionsrunner/request.json", ".github/actionsrunner/collect.py"])
        let lines = files[0].text.split(separator: "\n").map(String.init)
        #expect(lines.contains(#"on: {"push": {"branches": ["actionsrunner-frameworks"]}}"#) && lines.contains(#"permissions: {"contents": "read"}"#))
        #expect(lines.contains(#"    runs-on: "xcode-27""#) && lines.contains(#"    strategy: {"matrix": {"tipo": ["a"]}}"#))
        #expect(!files[0].text.contains("needs") && !files[0].text.contains("github.ref =="))
        let steps = try lines.filter { $0.hasPrefix("      - ") }.map { try TempProject.parse(String($0.dropFirst(8))) }
        #expect(steps.count == 6)
        #expect(steps[0]["with"] == .dictionary(["submodules": .bool(true)]))
        #expect(steps[1...3].compactMap { $0["name"]?.string } == ["Versione", "Prepara", "Archivia"])
        #expect(steps[3]["continue-on-error"]?.bool == true && steps[2]["continue-on-error"] == nil)
        #expect(steps[4]["run"]?.string?.contains("collect.py") == true && steps[5]["with"]?["name"]?.string == "actionsrunner-frameworks")
    }

    @Test func completesTheAppWithWhatGitHubPrepared() async throws {
        let setup = try BuildTests.Setup(try TempProject(Self.files))
        await #expect(throws: BuildFailure.self) { try await setup.build() }
        #expect(setup.fake.calls.isEmpty)

        // 1. Su "GitHub": gli script creano i file, Xcode crea l'app, poi parte la raccolta vera.
        let mac = try TempProject(Self.files), temp = try TempProject()
        for file in try mac.load().preparationFiles(for: "App", binaries: nil) { try mac.write(file.path, file.text) }
        for arguments in [["init", "-q"], ["add", "-A"], ["-c", "user.name=x", "-c", "user.email=x@x", "commit", "-qm", "x"]] {
            try #require(try Self.run("git", arguments, in: mac.root, temp: temp.root).code == 0)
        }
        try mac.write("build/Motore.framework/Motore", Self.machO(6))
        try mac.write("Creati.swift", "let creato = 1")
        try mac.write("App/Generato.swift", "let generato = 1")
        try mac.write("App/.DS_Store", "x")
        let app = "DerivedData/Build/Products/Release-iphoneos/App.app"
        try temp.write("\(app)/Info.plist", try Self.plist(["CFBundleExecutable": "App", "DTPlatformName": "iphoneos", "BuildMachineOSBuild": "27", "CFBundleIdentifier": "altro",
                                                             "DaScript": "si"]))
        for (path, data) in ["App": Self.machO(2), "Frameworks/libExtra.dylib": Self.machO(6), "Frameworks/Motore.framework/Motore": Self.machO(6), "_CodeSignature/CodeResources": Data(),
                             "Risorse/dati.bin": Data([1]), "Base.lproj/Main.storyboardc/Info.plist": Data([1]), "Metadata.appintents/extract.actionsdata": Data([1]), "Assets.car": Data([1]),
                             "Vecchio.json": Data([1]), "Watch/Orologio.app/Orologio": Self.machO(2), "PlugIns/Widget.appex/Widget": Self.machO(2),
                             "PlugIns/Widget.appex/extra.txt": Data([1]), "PlugIns/Tolta.appex/Tolta": Self.machO(2)] { try temp.write("\(app)/\(path)", data) }
        try temp.write("altra/App.app/Info.plist", try Self.plist(["CFBundleExecutable": "App", "DTPlatformName": "iphonesimulator"]))
        let output = temp.root.appendingPathComponent("esito")
        let collected = try Self.run("python3", ["-I", ".github/actionsrunner/collect.py", ".github/actionsrunner/request.json", output.path], in: mac.root, temp: temp.root)
        try #require(collected.code == 0, "\(collected.output)")

        // 2. Sul dispositivo.
        let store = PreparedStore(folder: setup.engine.root.appendingPathComponent("preparati"))
        try store.install(from: output)
        #expect(store.hasApp && store.date != nil)
        #expect(Set(FileTree.allFiles(in: store.files).map(\.0)) == ["gen/Motore.framework/Motore", "Creati.swift", "App/Generato.swift"])
        #expect(try setup.temp.load(prepared: store).gaps(for: "App", binaries: nil, prepared: store).isEmpty)
        let built = try await setup.build(prepared: store)
        #expect(setup.events.warnings.isEmpty, "\(setup.events.warnings)")
        let sources = try #require(setup.fake.calls.last { $0.value(after: "-module-name") == "App" }).filter { $0.hasSuffix(".swift") }.map { ($0 as NSString).lastPathComponent }
        #expect(Set(sources) == ["App.swift", "Azioni.swift", "Creati.swift", "Generato.swift"])
        let files = Set(FileTree.allFiles(in: built.app).map(\.0))
        #expect(files == ["App", "Info.plist", "PkgInfo", "Vecchio.json", "Frameworks/libExtra.dylib", "Frameworks/Motore.framework/Motore", "Risorse/dati.bin", "Assets.car",
                          "Base.lproj/Main.storyboardc/Info.plist", "Metadata.appintents/extract.actionsdata", "Watch/Orologio.app/Orologio",
                          "PlugIns/Widget.appex/Widget", "PlugIns/Widget.appex/Info.plist", "PlugIns/Widget.appex/extra.txt"])
        // Il codice è quello compilato qui; i permessi persi nello zip tornano.
        #expect(try Data(contentsOf: built.app.appendingPathComponent("PlugIns/Widget.appex/Widget")) == Data("binario".utf8))
        #expect(FileManager.default.isExecutableFile(atPath: built.app.appendingPathComponent("Frameworks/libExtra.dylib").path))
        let info = try #require(try PropertyListSerialization.propertyList(from: Data(contentsOf: built.app.appendingPathComponent("Info.plist")), format: nil) as? [String: Any])
        #expect(info["DaScript"] as? String == "si" && info["CFBundleIdentifier"] as? String == "it.prova.app")

        // 3. Il progetto cambia: ciò che dipende dai file cambiati si segnala, ciò che è stato tolto non torna.
        try setup.temp.write("App/Azioni.swift", "import AppIntents\nstruct B {}")
        try FileManager.default.removeItem(at: setup.temp.root.appendingPathComponent("App/Vecchio.json"))
        #expect(try setup.temp.load(prepared: store).gaps(for: "App", binaries: nil, prepared: store).isEmpty)
        let changed = Set(FileTree.allFiles(in: try await setup.build(prepared: store).app).map(\.0))
        #expect(files.subtracting(changed) == ["Vecchio.json", "Metadata.appintents/extract.actionsdata"])
        #expect(setup.events.warnings.contains { $0.contains("Comandi Rapidi") })
    }

    @Test func refusesAnIncompletePreparation() throws {
        let temp = try TempProject(["a/manifest.json": "{}", "b/x": ""])
        for name in ["a", "b"] { #expect(throws: OnDeviceError.self) { try PreparedStore(folder: temp.root.appendingPathComponent("c")).install(from: temp.root.appendingPathComponent(name)) } }
    }

    @Test func derivesEveryJSONValue() throws {
        let node = Node.dictionary(["a\"\\\n\u{1}è": .array([.null, .bool(true), .number(1.5), .number(3), .string("${{ x }}")])])
        #expect(try TempProject.parse(node.json) == node)
    }
}
