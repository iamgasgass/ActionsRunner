import Foundation
import Testing
@testable import OnDeviceKit

/// Il progetto si compila qui con le stesse scelte fatte su GitHub.
@Suite struct GitHubBuildTests {
    private static func workflow(_ run: String, env: [String: String] = [:], folder: String? = nil, before: [[String: Any]] = []) -> String {
        var step: [String: Any] = ["run": run]
        if let folder { step["working-directory"] = folder }
        let file: [String: Any] = ["on": ["workflow_dispatch": ["inputs": ["configurazione": ["default": "Release"], "vuoto": ["type": "string"]]]], "env": env, "jobs": ["ipa": ["runs-on": "macos-26", "steps": before + [step]]]]
        return String(decoding: try! JSONSerialization.data(withJSONObject: file), as: UTF8.self)
    }

    private static func spec(_ app: String, extra: String = "") -> String { "{\"name\": \"\(app)\", \"targets\": {\"\(app)\": {\"type\": \"application\", \"platform\": \"iOS\"}}\(extra)}" }

    private func build(_ files: [String: String], sdk: String? = nil) throws -> GitHubBuild? {
        let temp = try TempProject(files)
        return ProjectLoader(root: temp.root, sdkVersion: sdk) { try TempProject.parse($0) }.gitHubBuild()
    }

    @Test func followsTheVariablesOfTheWorkflow() throws {
        let command = """
        # -project Commento.xcodeproj
        ARGS=(-destination 'generic/platform=iOS'
          -derivedDataPath build)
        if [ "$CONFIGURATION" = Debug ]; then EXTRA=no; else EXTRA=si; fi
        xcodebuild -version
        xcodebuild build -project "$PROJECT" -scheme ${SCHEME:-Altra} \\
          -configuration "$CONFIGURATION" "${ARGS[@]}" CODE_SIGNING_ALLOWED=NO DEVELOPMENT_TEAM= \\
          MARKETING_VERSION=2.5 CURRENT_PROJECT_VERSION="$GITHUB_RUN_NUMBER" OPZIONE="$EXTRA" SWIFT_ACTIVE_COMPILATION_CONDITIONS='$(inherited) SPECIALE' | tee log
        """
        let files = ["A/project.yml": Self.spec("A"), "B/project.yml": Self.spec("B"), ".github/workflows/x.yml": Self.workflow(command, env: ["CONFIGURATION": "${{ inputs.configurazione || 'Debug' }}", "SEGRETO": "${{ secrets.X }}"],
                     before: [["run": "echo \"PROJECT=B/B.xcodeproj\" >> \"$GITHUB_ENV\"\nexport SCHEME=NonVale"]])]
        // Le variabili esportate da un passaggio non arrivano al successivo, ma qui basta che non facciano danni.
        let found = try #require(try build(files.merging([".github/workflows/x.yml": files[".github/workflows/x.yml"]!.replacingOccurrences(of: "NonVale", with: "B")]) { $1 }))
        #expect(found == GitHubBuild(source: .xcodeGen("B/project.yml"), target: "B", configuration: "Release", settings: ["MARKETING_VERSION": "2.5", "OPZIONE": "si", "SWIFT_ACTIVE_COMPILATION_CONDITIONS": "$(inherited) SPECIALE"]))
        // Senza una scelta si legge quello, con le impostazioni del comando.
        let temp = try TempProject(files), project = try temp.load("Release")
        #expect(project.source == .xcodeGen("B/project.yml") && project.targets.first?.settings["MARKETING_VERSION"] == "2.5")
        #expect(project.targets.first?.settings["SWIFT_ACTIVE_COMPILATION_CONDITIONS"]?.hasSuffix("SPECIALE") == true)
    }

    /// Un testo incorporato, un `&&` e una prova dell'SDK come quelle degli script veri.
    @Test func followsAScriptAndItsProbes() throws {
        let script = """
        #!/bin/zsh
        IOS="$(cd "$(dirname "$0")/.." && pwd)"
        cat <<EOF > /dev/null
        xcodebuild build -scheme Finta
        EOF
        [ "$1" = "--altro" ] && CONFIGURATION=Strana
        cd "$IOS"
        CONDITIONS='$(inherited)'
        printf 'import UIKit\\n@available(iOS 27.1, *) func x() {}\\n' > prova.swift
        if xcrun --sdk iphoneos swiftc -typecheck prova.swift >/dev/null 2>&1; then
            CONDITIONS="$CONDITIONS NUOVA"
        else
            echo "vecchio"
        fi
        xcodebuild -project App.xcodeproj -scheme App -configuration Release SWIFT_ACTIVE_COMPILATION_CONDITIONS="$CONDITIONS" build > "$DD.log" 2>&1 || {
            exit 1
        }
        """
        let files = ["ios/project.yml": Self.spec("App"), "ios/scripts/ipa.sh": script,
                     ".github/workflows/x.yml": Self.workflow("zsh ios/scripts/ipa.sh || { tail x; exit 1; }", folder: "Copia", before: [["uses": "actions/checkout@v4", "with": ["path": "Copia"]]])]
        #expect(try build(files, sdk: "27.2")?.settings == ["SWIFT_ACTIVE_COMPILATION_CONDITIONS": "$(inherited) NUOVA"])
        #expect(try build(files, sdk: "27.0")?.settings == ["SWIFT_ACTIVE_COMPILATION_CONDITIONS": "$(inherited)"])
        // Senza sapere l'SDK non si indovina.
        let unknown = try #require(try build(files))
        #expect(unknown.settings.isEmpty && unknown.target == "App" && unknown.source == .xcodeGen("ios/project.yml"))
    }

    @Test func followsMakefilesAndSchemes() throws {
        let make = "SCHEME ?= Produzione\nCONF := Release\nipa: ## crea l'IPA\n\t@xcodebuild archive -workspace App.xcworkspace -scheme $(SCHEME) -configuration $(CONF)\n"
        let scheme = "<Scheme><BuildAction><BuildActionEntries><BuildActionEntry><BuildableReference BuildableName = \"Core.framework\" BlueprintName = \"Core\" ReferencedContainer = \"container:App.xcodeproj\"></BuildableReference></BuildActionEntry>"
            + "<BuildActionEntry><BuildableReference\n BuildableName = \"Mia.app\"\n BlueprintName = \"Mia &amp; Tua\"\n ReferencedContainer = \"container:Altro/Altro.xcodeproj\"></BuildableReference></BuildActionEntry></BuildActionEntries></BuildAction></Scheme>"
        let found = try build(["Makefile": make, "App.xcodeproj/project.pbxproj": "", "Altro/Altro.xcodeproj/project.pbxproj": "", "App.xcworkspace/xcshareddata/xcschemes/Produzione.xcscheme": scheme,
                               "App.xcworkspace/contents.xcworkspacedata": "<Workspace><FileRef location = \"group:App.xcodeproj\"></FileRef><FileRef location = \"group:Altro/Altro.xcodeproj\"></FileRef></Workspace>",
                               ".github/workflows/x.yml": Self.workflow("make ipa")])
        #expect(found == GitHubBuild(source: .xcodeProject("Altro/Altro.xcodeproj"), target: "Mia & Tua", configuration: "Release"))
        // Lo scheme di XcodeGen indica l'app, e la sua configurazione vale se il comando non ne nomina una.
        let generated = try build(["project.yml": Self.spec("App", extra: ", \"schemes\": {\"Uno\": {\"build\": {\"targets\": {\"App\": \"all\"}}}}"), ".github/workflows/x.yml": Self.workflow("xcodebuild archive -project App.xcodeproj -scheme Uno")])
        #expect(generated == GitHubBuild(source: .xcodeGen("project.yml"), target: "App", configuration: "Release"))
        #expect(try build(["project.yml": Self.spec("App"), ".github/workflows/x.yml": Self.workflow("xcodebuild test -scheme App")]) == nil)
    }

    /// Il formato di Xcode 27, con commenti e virgole finali.
    @Test func readsTheJSONProjectFormat() throws {
        let text = """
        { // commento
          "default-configuration": "Release", "configurations": ["Debug", { "name": "Release", "file": "Config/App.xcconfig" }, ],
          "packages": [ { "kind": "remote", "repository": "https://github.com/a/Logica.git", "version": { "version-range": "1.0.0..<2.0.0" } }, { "kind": "local", "path": "Pacchetti/Locale" }, ],
          "files": [
            { "kind": "folder", "path": "Sync", "target-membership": [ "App" ], "opaque-folders": [ "Intera" ], "membership-exceptions": [
                { "target": "App", "exclusions": [ "Info.plist" ], "compiler-flags": { "Vecchio.m": "-fno-objc-arc" }, "platforms": { "Mac.swift": [ "macos" ] } },
                { "build-phase": "App/copy/Dati", "inclusions": [ "extra.bin" ] }, ] },
            { "kind": "group", "path": "Config", "children": [ { "path": "App.xcconfig" }, { "path": "Solo.swift", "target-membership": [ { "build-phase": "App/compile-sources", "platforms": [ "macos" ] } ] } ] },
            { "kind": "group", "name": "Altro", "children": [
                { "path": "Uno \\u00e8.swift", "target-membership": [ "App/compile-sources", "Widget/compile-sources" ] },
                { "path": "Immagini", "target-membership": [ "App/resources" ] },
                { "path": "Ads.xcframework", "target-membership": [ "App/frameworks", { "build-phase": "App/copy/Embed Frameworks", "code-sign-on-copy": true } ] },
                { "path": "Aperto.xcframework", "target-membership": [ "App/copy/Embed Frameworks" ] },
                { "path": "<SDK>/System/Library/Frameworks/MapKit.framework", "target-membership": [ { "build-phase": "App/frameworks", "is-weak": true } ] },
                { "path": "<SDK>/usr/lib/libz.tbd", "target-membership": [ "App/frameworks" ] },
                { "kind": "variant-group", "name": "Testi.strings", "target-membership": [ "App/resources" ], "children": [ { "path": "it.lproj/Testi.strings" } ] } ] },
            { "kind": "group", "name": "Products", "children": [ { "path": "<PRODUCTS>/Widget.appex", "target-membership": [ "App/copy/Estensioni" ] } ] } ],
          "targets": [
            { "name": "App", "product-type": "application", "dependencies": [ "Widget", { "target": "Mac", "platforms": [ "macos" ] } ],
              "build-phases": [ "compile-sources", "frameworks", "resources", { "kind": "copy", "name": "Embed Frameworks", "bundle-base-path": "frameworks-directory" },
                { "kind": "copy", "name": "Dati", "bundle-base-path": "resources-directory", "relative-path": "dentro" }, { "kind": "copy", "name": "Estensioni", "bundle-base-path": "plugins-directory" },
                { "kind": "script", "name": "Controlla", "shell": "/bin/sh", "scope": "install", "script": [ "echo uno", "echo due" ] } ],
              "package-product-members": [ { "package": "Logica", "product-name": "Logica", "build-phase": { "build-phase": "frameworks" } }, { "product-name": "Locale", "build-phase": { "build-phase": "frameworks" } } ],
              "build-settings": { "PRODUCT_BUNDLE_IDENTIFIER": "$(PREFISSO).app", "CONDIZIONI": "base", "CONDIZIONI[config=Debug]": "$(inherited) debug", "ELENCO": [ "$(inherited)", "con spazio" ] } },
            { "name": "Widget", "product-type": "app-extension", "build-phases": [ "compile-sources" ] },
            { "name": "Tutto", "kind": "aggregate" }, { "name": "Mac", "product-type": "application" } ],
          "build-settings": { "IPHONEOS_DEPLOYMENT_TARGET": "18.0" }, /* fine */
        }
        """
        let temp = try TempProject(["App.xcodeproj/project.xcproj": text, "Config/App.xcconfig": "PREFISSO = it.prova", "Config/Solo.swift": "", "Uno è.swift": "@main struct A {}", "Immagini/a/b.png": "x",
                                    "it.lproj/Testi.strings": "", "Sync/Vista.swift": "", "Sync/Mac.swift": "", "Sync/Vecchio.m": "", "Sync/Info.plist": "", "Sync/extra.bin": "x", "Sync/Intera/x/y.txt": "x"])
        let project = try temp.load("Release"), app = try #require(project.targets.first)
        #expect(project.source == .xcodeProject("App.xcodeproj") && project.targets.map(\.name) == ["App", "Widget", "Tutto", "Mac"] && project.targets.map(\.kind) == [.app, .appExtension, .aggregate, .app])
        #expect(app.files.swift.map(\.lastPathComponent) == ["Uno è.swift", "Vista.swift"] && app.files.native.map(\.lastPathComponent) == ["Vecchio.m"] && Array(app.files.flags.values) == [["-fno-objc-arc"]])
        #expect(Set(app.files.resources.map(\.destination)) == ["Immagini/a/b.png", "it.lproj/Testi.strings", "dentro/extra.bin", "Intera/x/y.txt"])
        #expect(app.binaries.map(\.name) == ["Ads.xcframework", "Aperto.xcframework"] && app.binaries.map(\.isOnlyEmbedded) == [false, true])
        #expect(app.weakFrameworks == ["MapKit"] && app.systemLibraries == ["z"] && app.dependencies == ["Widget"])
        #expect(app.products == [.init(name: "Logica", package: "Logica"), .init(name: "Locale", package: nil)])
        #expect(app.scripts.map(\.text) == ["echo uno\necho due"] && app.scripts.first?.onlyInstalling == true && app.scripts.first?.isAfterCompile == true)
        #expect(app.bundleIdentifier == "it.prova.app" && app.settings["IPHONEOS_DEPLOYMENT_TARGET"] == "18.0" && app.settings["CONDIZIONI"] == "base" && app.settings.words("ELENCO") == ["con spazio"])
        #expect(try temp.load("Debug").targets.first?.settings["CONDIZIONI"] == "base debug")
        #expect(project.packages.map(\.name).sorted() == ["Locale", "Logica"])
        #expect(throws: (any Error).self) { try RelaxedJSON.parse("{ \"a\": [1, 2 }") }
    }

    @Test func excludesFilesAndPreprocessesTheInfoPlist() throws {
        let temp = try TempProject(["project.yml": "{\"targets\": {\"App\": {\"type\": \"application\", \"platform\": \"iOS\", \"sources\": [\"S\"], \"settings\": {\"EXCLUDED_SOURCE_FILE_NAMES\": \"Debug*.swift S/via/* *.json\", \"INCLUDED_SOURCE_FILE_NAMES\": \"DebugSi.swift\"}}}}",
                                    "S/A.swift": "", "S/DebugNo.swift": "", "S/DebugSi.swift": "", "S/via/B.swift": "", "S/x.json": "", "S/y.txt": ""])
        let app = try #require(try temp.load().apps.first)
        #expect(app.files.swift.map(\.lastPathComponent) == ["A.swift", "DebugSi.swift"] && app.files.resources.map(\.destination) == ["y.txt"])

        var processor = PlistPreprocessor(definitions: ["UNO=1", "-DNOME=valore"])
        let text = "#ifdef UNO\na\n#if !defined(DUE) && (UNO + 1 >= 2)\nNOME NOMI\n#else\nno\n#endif\n#elif 1\nno\n#endif\n#ifndef UNO\n#error mai\n#endif\n#define DUE\n#if defined DUE || TRE\nb\n#endif"
        #expect(try processor.process(text) == "a\nvalore NOMI\nb")
        #expect(throws: (any Error).self) { var other = PlistPreprocessor(definitions: []); return try other.process("#if 1") }
    }

    // MARK: Altri progetti

    private static func config(_ name: String, _ settings: String = "", base: String? = nil) -> String {
        "L\(name) = {isa = XCConfigurationList; buildConfigurations = (R\(name));}; R\(name) = {isa = XCBuildConfiguration; name = Release; \(base.map { "baseConfigurationReference = \($0);" } ?? "") buildSettings = {\(settings)};};"
    }

    private static func project(_ body: String, targets: String, extra: String = "") -> String {
        "// !$*UTF8*$!\n{objects = {P = {isa = PBXProject; buildConfigurationList = LP; mainGroup = G; targets = (\(targets)); \(extra)}; \(config("P", "SDKROOT = iphoneos;")) \(body)}; rootObject = P;}"
    }

    private static func library(_ id: String, _ name: String, product: String, type: String = "framework", file: String, dependencies: String = "") -> String {
        "\(id) = {isa = PBXNativeTarget; name = \"\(name)\"; productType = \"com.apple.product-type.\(type)\"; productReference = O\(id); buildConfigurationList = L\(id); buildPhases = (S\(id)); dependencies = (\(dependencies));}; \(config(id, "PRODUCT_NAME = \"\(name.components(separatedBy: "-").last!)\";"))"
            + "O\(id) = {isa = PBXFileReference; path = \"\(product)\"; sourceTree = BUILT_PRODUCTS_DIR;}; S\(id) = {isa = \(type == "bundle" ? "PBXResourcesBuildPhase" : "PBXSourcesBuildPhase"); files = (B\(id));}; B\(id) = {isa = PBXBuildFile; fileRef = F\(id);}; F\(id) = {isa = PBXFileReference; path = \"\(file)\"; sourceTree = \"<group>\";};"
    }

    /// Un progetto inserito in un altro, uno dello stesso workspace e una dipendenza che si deduce dal prodotto collegato.
    @Test func followsTheOtherProjectsOfAnApp() throws {
        let app = Self.project("""
        A = {isa = PBXNativeTarget; name = App; productType = "com.apple.product-type.application"; buildConfigurationList = LA; buildPhases = (SA, FA, EA); dependencies = (DA);}; \(Self.config("A"))
        SA = {isa = PBXSourcesBuildPhase; files = (BA);}; BA = {isa = PBXBuildFile; fileRef = WA;}; WA = {isa = PBXFileReference; path = App.swift; sourceTree = "<group>";};
        FA = {isa = PBXFrameworksBuildPhase; files = (BU, BV, BW);}; BU = {isa = PBXBuildFile; fileRef = XU;}; BV = {isa = PBXBuildFile; fileRef = OI;}; BW = {isa = PBXBuildFile; fileRef = XW;};
        EA = {isa = PBXCopyFilesBuildPhase; dstSubfolderSpec = 10; files = (BU);};
        XU = {isa = PBXReferenceProxy; path = Uno.framework; remoteRef = C1; sourceTree = BUILT_PRODUCTS_DIR;}; XW = {isa = PBXFileReference; path = Due.framework; sourceTree = BUILT_PRODUCTS_DIR;};
        DA = {isa = PBXTargetDependency; name = Uno; targetProxy = C2;}; C2 = {isa = PBXContainerItemProxy; containerPortal = Q; remoteInfo = Uno;};
        Q = {isa = PBXFileReference; path = Uno/Uno.xcodeproj; sourceTree = "<group>";}; \(Self.library("I", "Interna", product: "Interna.framework", file: "Interna.swift"))
        """, targets: "A, I", extra: "projectReferences = ({ProductGroup = GP; ProjectRef = Q;});")
        let temp = try TempProject([
            "App.xcodeproj/project.pbxproj": app, "App.swift": "@main struct A {}", "Interna.swift": "",
            "Uno/Uno.xcodeproj/project.pbxproj": Self.project(Self.library("U", "Uno", product: "Uno.framework", file: "Uno.swift") + Self.library("E", "Esempio", product: "Esempio.app", type: "application", file: "E.swift"), targets: "U, E"), "Uno/Uno.swift": "", "Uno/E.swift": "",
            "Due/Due.xcodeproj/project.pbxproj": Self.project(Self.library("D", "Due", product: "Due.framework", file: "Due.swift"), targets: "D"), "Due/Due.swift": "",
            "App.xcworkspace/contents.xcworkspacedata": "<Workspace><FileRef location = \"group:App.xcodeproj\"></FileRef><Group location = \"group:Due\" name = \"x\"><FileRef location = \"group:Due.xcodeproj\"></FileRef></Group></Workspace>",
        ])
        let project = try temp.load("Release"), target = try #require(project.apps.first)
        #expect(project.apps.map(\.name) == ["App"] && target.dependencies.sorted() == ["Due", "Interna", "Uno"] && target.binaries.isEmpty && target.missing.isEmpty)
        #expect(try project.libraries(for: target).flatMap { $0.files.swift.map(\.lastPathComponent) }.sorted() == ["Due.swift", "Interna.swift", "Uno.swift"])
    }

    /// Le librerie di CocoaPods si compilano qui; se non ci sono, l'app dice che cosa manca.
    @Test func compilesCocoaPods() throws {
        let app = Self.project("""
        A = {isa = PBXNativeTarget; name = App; productType = "com.apple.product-type.application"; buildConfigurationList = LA; buildPhases = (CK, SA, FA, CE, CR); dependencies = ();}; \(Self.config("A", base: "X"))
        X = {isa = PBXFileReference; path = "Pods/Target Support Files/Pods-App/Pods-App.release.xcconfig"; sourceTree = "<group>";};
        SA = {isa = PBXSourcesBuildPhase; files = (BA);}; BA = {isa = PBXBuildFile; fileRef = WA;}; WA = {isa = PBXFileReference; path = App.swift; sourceTree = "<group>";};
        FA = {isa = PBXFrameworksBuildPhase; files = (BU);}; BU = {isa = PBXBuildFile; fileRef = XU;}; XU = {isa = PBXFileReference; path = Pods_App.framework; sourceTree = BUILT_PRODUCTS_DIR;};
        CK = {isa = PBXShellScriptBuildPhase; name = "[CP] Check Pods Manifest.lock"; shellScript = "exit 1";}; CE = {isa = PBXShellScriptBuildPhase; name = "[CP] Embed Pods Frameworks"; shellScript = "exit 1";};
        CR = {isa = PBXShellScriptBuildPhase; name = "[CP] Copy Pods Resources"; inputFileListPaths = ("${PODS_ROOT}/Target Support Files/Pods-App/lista-${CONFIGURATION}.xcfilelist"); shellScript = "exit 1";};
        """, targets: "A")
        let pods = Self.project(Self.library("T", "Pods-App", product: "Pods_App.framework", file: "Pods-App-dummy.m", dependencies: "D1") + Self.library("K", "Rete", product: "Rete.framework", file: "Rete.swift", dependencies: "D2")
            + Self.library("Z", "Rete-Immagini", product: "Immagini.bundle", type: "bundle", file: "foto.png") + "D1 = {isa = PBXTargetDependency; target = K;}; D2 = {isa = PBXTargetDependency; target = Z;};", targets: "T, K, Z")
        let xcconfig = "PODS_ROOT = ${SRCROOT}/Pods\nOTHER_LDFLAGS = $(inherited) -ObjC -framework \"Rete\" -framework \"Pronto\""
        let own = ["Podfile": "", "App.xcodeproj/project.pbxproj": app, "App.swift": "@main struct A {}"]
        let temp = try TempProject(own.merging([
            "Pods/Pods.xcodeproj/project.pbxproj": pods, "Pods/Pods-App-dummy.m": "", "Pods/Rete.swift": "", "Pods/foto.png": "x", "Pods/sciolta.json": "{}", "Pods/Pronto/Pronto.xcframework/ios-arm64/Pronto.framework/Info.plist": "",
            "Pods/Target Support Files/Pods-App/Pods-App.release.xcconfig": xcconfig, "Pods/Target Support Files/Pods-App/lista-Release.xcfilelist": "${PODS_ROOT}/sciolta.json\n${PODS_CONFIGURATION_BUILD_DIR}/Rete/Immagini.bundle",
        ]) { $1 })
        let project = try temp.load("Release"), target = try #require(project.apps.first)
        #expect(target.dependencies == ["Pods-App"] && target.scripts.isEmpty && target.missing.isEmpty && target.files.resources.map(\.destination) == ["sciolta.json"])
        #expect(target.binaries.map(\.name) == ["Pronto.xcframework"])
        let libraries = try project.libraries(for: target)
        #expect(libraries.map(\.name) == ["Rete", "Pods-App"] && libraries.first?.bundles.map(\.folder) == ["Immagini.bundle"] && libraries.first?.bundles.first?.files.resources.map(\.destination) == ["foto.png"])

        let empty = try TempProject(own), lacking = try empty.load("Release")
        #expect(lacking.apps.first?.missing.map(\.lastPathComponent) == ["Pods"] && lacking.gaps(for: "App", binaries: nil, prepared: nil).contains { $0.kind == .files && $0.names == ["Pods"] })
        #expect(BuildWorkflow.standard(project: lacking, target: "App", recipes: [], runner: nil).contains("-workspace 'App.xcworkspace'"))
    }

    /// Il Mac non distingue maiuscole e minuscole nei nomi dei file.
    @Test func findsFilesWrittenWithOtherCapitals() throws {
        let temp = try TempProject(["Pods/a.txt": "", "pods/Rete/b.swift": "", "Esatto/C.swift": ""])
        func found(_ path: String) -> String { ProjectPaths.relative(ProjectPaths.onDisk(temp.root.appendingPathComponent(path), root: temp.root), to: temp.root) }
        #if os(Linux)
        #expect(found("Pods/rete/B.swift") == "pods/Rete/b.swift" && found("PODS/A.txt") == "Pods/a.txt")
        #endif
        #expect(found("Esatto/C.swift") == "Esatto/C.swift" && found("Pods/manca.txt") == "Pods/manca.txt")
    }
}
