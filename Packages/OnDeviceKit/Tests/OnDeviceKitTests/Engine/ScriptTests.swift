import Foundation
import Testing
@testable import OnDeviceKit

/// Gli script di build dentro a una compilazione intera.
@Suite struct ScriptTests {
    private static let before = #"""
    set -euo pipefail
    mkdir -p "$SRCROOT/App/Generati"
    cat > "${SCRIPT_OUTPUT_FILE_0}" <<EOF
    enum Versione { static let testo = "$MARKETING_VERSION ($CONFIGURATION)" }
    EOF
    echo "let facoltativo = 1" > App/Generati/Facoltativo.swift
    sed -i '' 's/VECCHIO/NUOVO/' App/Testo.swift
    /usr/libexec/PlistBuddy -c "Set :Chiave $(cat VERSION)" "$PROJECT_DIR/$INFOPLIST_FILE"
    echo '{"creato": true}' > App/Web/dati.json
    echo presto > "$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/presto.txt"
    """#
    private static let after = #"""
    PLIST="${TARGET_BUILD_DIR}/${INFOPLIST_PATH}"
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion 77" -c "Add :Aggiunta string si" "$PLIST"
    [ -d "$CODESIGNING_FOLDER_PATH/PlugIns/Widget.appex" ] && cp LICENSE "$CODESIGNING_FOLDER_PATH/Licenza.txt"
    rm -f "$TARGET_BUILD_DIR/$WRAPPER_NAME/inutile.txt"
    """#

    private static func json(_ text: String) -> String { String(decoding: try! JSONEncoder().encode(text), as: UTF8.self) }

    private static func project(_ pre: String = before, _ post: String = after, file: String = "Finale") throws -> TempProject {
        try TempProject([
            "project.yml": """
            {"name": "Prova", "targets": {
              "App": {"type": "application", "platform": "iOS", "sources": ["App/App.swift", "App/Testo.swift", "App/inutile.txt", "App/Generati/Versione.swift", {"path": "App/Web", "type": "folder"}, {"path": "App/Generati/Facoltativo.swift", "optional": true}, {"path": "App/Mai.swift", "optional": true},
                {"path": "LICENSE", "buildPhase": {"copyFiles": {"destination": "resources", "subpath": "Note/Legali"}}}],
                "settings": {"PRODUCT_BUNDLE_IDENTIFIER": "it.prova.app", "INFOPLIST_FILE": "App/Info.plist", "MARKETING_VERSION": "2.5"},
                "preBuildScripts": [{"name": "Genera", "script": \(json(pre)), "outputFiles": ["$(SRCROOT)/App/Generati/Versione.swift"]}],
                "postBuildScripts": [{"name": "\(file)", "script": \(json(post))}, {"name": "Archivio", "script": "exit 1", "runOnlyWhenInstalling": true},
                  {"name": "SwiftLint", "script": "if which swiftlint; then swiftlint; else echo manca; fi"}],
                "dependencies": [{"target": "Widget"}, {"target": "Raccolta"}]},
              "Widget": {"type": "app-extension", "platform": "iOS", "sources": ["Widget"], "settings": {"PRODUCT_BUNDLE_IDENTIFIER": "it.prova.app.widget", "GENERATE_INFOPLIST_FILE": true}}},
             "aggregateTargets": {"Raccolta": {"buildScripts": [{"name": "Numero", "script": "echo 3.1 > VERSION"}]}}}
            """,
            "App/App.swift": "@main struct App {}", "App/Testo.swift": "let testo = \"VECCHIO\"", "App/inutile.txt": "x", "App/Web/index.html": "ciao", "VERSION": "0\n", "LICENSE": "libera\n",
            "App/Info.plist": String(decoding: try PropertyListSerialization.data(fromPropertyList: ["Chiave": "vecchia"], format: .xml, options: 0), as: UTF8.self), "Widget/W.swift": "@main struct W {}",
        ])
    }

    @Test func runsScriptsAroundTheBuild() async throws {
        let temp = try Self.project(), before = FileTree.allFiles(in: temp.root).map { "\($0.0) \((try? Data(contentsOf: $0.1).count) ?? 0)" }
        let setup = try BuildTests.Setup(temp), store = PreparedStore(folder: setup.engine.root.appendingPathComponent("preparati"))
        // Il file mancante può crearlo lo script: non blocca.
        #expect(try temp.load().gaps(for: "App", binaries: nil, prepared: store).isEmpty)
        let output = try await setup.build(prepared: store)
        #expect(setup.events.warnings == [])
        #expect(setup.events.log.contains("Script \"Archivio\" saltato") && setup.events.log.contains("manca"))

        let sources = try #require(setup.fake.calls.first { $0.value(after: "-module-name") == "App" }).filter { $0.hasSuffix(".swift") }
        func text(_ name: String) throws -> String { try String(contentsOfFile: try #require(sources.first { $0.hasSuffix("/\(name)") }), encoding: .utf8) }
        #expect(try text("Versione.swift") == "enum Versione { static let testo = \"2.5 (Debug)\" }\n")
        #expect(sources.contains { $0.hasSuffix("/Facoltativo.swift") } && !sources.contains { $0.hasSuffix("/Mai.swift") })
        #expect(try text("Testo.swift") == "let testo = \"NUOVO\"\n")

        let files = Set(FileTree.allFiles(in: output.app).map(\.0))
        #expect(files.isSuperset(of: ["Web/index.html", "Web/dati.json", "presto.txt", "Licenza.txt", "Note/Legali/LICENSE", "PlugIns/Widget.appex/Info.plist"]) && !files.contains("inutile.txt"))
        let info = try #require(try PropertyListSerialization.propertyList(from: Data(contentsOf: output.app.appendingPathComponent("Info.plist")), format: nil) as? [String: Any])
        #expect(info["Chiave"] as? String == "3.1" && info["Aggiunta"] as? String == "si" && output.version == "2.5 (77)")
        // Il progetto dell'utente è rimasto com'era.
        #expect(FileTree.allFiles(in: temp.root).map { "\($0.0) \((try? Data(contentsOf: $0.1).count) ?? 0)" } == before)

        // Senza modifiche gli script si ripetono, ma non si ricompila niente.
        let count = setup.fake.modules.count
        _ = try await setup.build(prepared: store)
        #expect(setup.fake.modules.count == count)
    }

    @Test func undoesAScriptItCannotFinish() async throws {
        let temp = try Self.project("\(Self.before)\n", "echo x > \"$CODESIGNING_FOLDER_PATH/mezzo.txt\"\ngit rev-parse HEAD", file: "Commit"), setup = try BuildTests.Setup(temp)
        let store = PreparedStore(folder: setup.engine.root.appendingPathComponent("preparati")), output = try await setup.build(prepared: store)
        #expect(setup.events.warnings.count == 1 && setup.events.warnings[0].contains("\"Commit\" non eseguito: qui non so eseguire il comando git"))
        #expect(!FileManager.default.fileExists(atPath: output.app.appendingPathComponent("mezzo.txt").path))
        // Da adesso l'app propone di prepararlo.
        #expect(try temp.load().gaps(for: "App", binaries: nil, prepared: store).map(\.names) == [["Commit"]])
    }

    @Test func reportsFilesNoScriptCreates() async throws {
        let temp = try Self.project("echo niente"), setup = try BuildTests.Setup(temp), store = PreparedStore(folder: setup.engine.root.appendingPathComponent("preparati"))
        await #expect(throws: BuildFailure.missingFiles(["App/Generati/Versione.swift"])) { try await setup.build(prepared: store) }
        let gaps = try temp.load().gaps(for: "App", binaries: nil, prepared: store)
        #expect(gaps.map(\.kind) == [.files] && gaps[0].isBlocking)
    }

    @Test func readsScriptsFromXcodeProjects() throws {
        let temp = try TempProject(["App.xcodeproj/project.pbxproj": """
        // !$*UTF8*$!
        { objects = {
          P = {isa = PBXProject; targets = (T); mainGroup = G; };
          G = {isa = PBXGroup; children = (); sourceTree = "<group>"; };
          T = {isa = PBXNativeTarget; name = App; productType = "com.apple.product-type.application"; buildPhases = (S1, C, F, S2); };
          F = {isa = PBXCopyFilesBuildPhase; dstPath = "Dati/$(TARGET_NAME)"; dstSubfolderSpec = 7; files = (B); };
          B = {isa = PBXBuildFile; fileRef = R; };
          R = {isa = PBXFileReference; path = nota.txt; sourceTree = "<group>"; };
          S1 = {isa = PBXShellScriptBuildPhase; name = Prima; shellPath = /bin/sh; shellScript = "echo \\"a\\"\\nexit 0\\n"; inputPaths = ("$(SRCROOT)/x"); outputPaths = (); };
          C = {isa = PBXSourcesBuildPhase; files = (); };
          S2 = {isa = PBXShellScriptBuildPhase; shellPath = /bin/bash; shellScript = "true"; runOnlyForDeploymentPostprocessing = 1; };
        }; rootObject = P; }
        """, "nota.txt": "x"])
        let app = try #require(try temp.load().targets.first), scripts = app.scripts
        #expect(app.files.resources.map(\.destination) == ["Dati/App/nota.txt"])
        #expect(scripts == [BuildScript(name: "Prima", text: "echo \"a\"\nexit 0\n", inputs: ["$(SRCROOT)/x"]), BuildScript(name: "Run Script", shell: "/bin/bash", text: "true", isAfterCompile: true, onlyInstalling: true)])
    }
}
