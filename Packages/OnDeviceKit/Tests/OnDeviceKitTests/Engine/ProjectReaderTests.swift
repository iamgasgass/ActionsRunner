import Foundation
import Testing
@testable import OnDeviceKit

@Suite struct ProjectReaderTests {
    private static let pbxproj = """
    // !$*UTF8*$!
    {
        objects = {
            P = {isa = PBXProject; buildConfigurationList = PL; mainGroup = G; targets = (T, W, F); packageReferences = (R1, L1); projectDirPath = ""; };
            G = {isa = PBXGroup; children = (GA, SYNC, FREF, CFG); sourceTree = "<group>"; };
            GA = {isa = PBXGroup; path = Sorgenti; children = (A, B, V, CAT, HM); sourceTree = "<group>"; };
            A = {isa = PBXFileReference; path = "Main App.swift"; sourceTree = "<group>"; };
            B = {isa = PBXFileReference; path = Extra.swift; sourceTree = "<group>"; };
            HM = {isa = PBXFileReference; path = dati.json; sourceTree = "<group>"; };
            CAT = {isa = PBXFileReference; path = Assets.xcassets; lastKnownFileType = folder.assetcatalog; sourceTree = "<group>"; };
            V = {isa = PBXVariantGroup; name = Localizable.strings; children = (VI); sourceTree = "<group>"; };
            VI = {isa = PBXFileReference; name = it; path = it.lproj/Localizable.strings; sourceTree = "<group>"; };
            FREF = {isa = PBXFileReference; lastKnownFileType = folder; path = Dati; sourceTree = SOURCE_ROOT; };
            CFG = {isa = PBXFileReference; path = Base.xcconfig; sourceTree = "<group>"; };
            SYNC = {isa = PBXFileSystemSynchronizedRootGroup; path = Sync; exceptions = (EX, EX2); sourceTree = "<group>"; };
            EX = {isa = PBXFileSystemSynchronizedBuildFileExceptionSet; membershipExceptions = (Info.plist, Escluso.swift); target = T; };
            EX2 = {isa = PBXFileSystemSynchronizedBuildFileExceptionSet; membershipExceptions = (Escluso.swift); target = W; };
            T = {isa = PBXNativeTarget; name = "Mia App"; productType = "com.apple.product-type.application"; buildConfigurationList = TL;
                 buildPhases = (S, RES, FR, SH); dependencies = (D1, D2); fileSystemSynchronizedGroups = (SYNC); packageProductDependencies = (PP1, PP2); };
            W = {isa = PBXNativeTarget; name = Widget; productType = "com.apple.product-type.app-extension"; buildPhases = (); };
            F = {isa = PBXNativeTarget; name = Core; productType = "com.apple.product-type.framework"; buildPhases = (); };
            D1 = {isa = PBXTargetDependency; target = W; };
            D2 = {isa = PBXTargetDependency; target = F; };
            S = {isa = PBXSourcesBuildPhase; files = (BA, BB); };
            BA = {isa = PBXBuildFile; fileRef = A; };
            BB = {isa = PBXBuildFile; fileRef = B; platformFilter = maccatalyst; };
            RES = {isa = PBXResourcesBuildPhase; files = (BV, BC, BF, BH); };
            BV = {isa = PBXBuildFile; fileRef = V; };
            BC = {isa = PBXBuildFile; fileRef = CAT; };
            BF = {isa = PBXBuildFile; fileRef = FREF; };
            BH = {isa = PBXBuildFile; fileRef = HM; };
            FR = {isa = PBXFrameworksBuildPhase; files = (BMK, BBIN); };
            BMK = {isa = PBXBuildFile; fileRef = MK; settings = {ATTRIBUTES = (Weak, ); }; };
            MK = {isa = PBXFileReference; path = System/Library/Frameworks/MapKit.framework; sourceTree = SDKROOT; };
            BBIN = {isa = PBXBuildFile; fileRef = BIN; };
            BIN = {isa = PBXFileReference; path = Vendor/Ads.xcframework; sourceTree = "<group>"; };
            SH = {isa = PBXShellScriptBuildPhase; name = SwiftLint; };
            PP1 = {isa = XCSwiftPackageProductDependency; package = R1; productName = Alamofire; };
            PP2 = {isa = XCSwiftPackageProductDependency; productName = Locale; };
            R1 = {isa = XCRemoteSwiftPackageReference; repositoryURL = "https://github.com/Alamofire/Alamofire.git"; requirement = {kind = upToNextMinorVersion; minimumVersion = 5.9.0; }; };
            L1 = {isa = XCLocalSwiftPackageReference; relativePath = Pacchetti/Locale; };
            PL = {isa = XCConfigurationList; buildConfigurations = (PD, PR); };
            PD = {isa = XCBuildConfiguration; name = Debug; baseConfigurationReference = CFG; buildSettings = {IPHONEOS_DEPLOYMENT_TARGET = 18.0; SWIFT_VERSION = 6.0; }; };
            PR = {isa = XCBuildConfiguration; name = Release; buildSettings = {IPHONEOS_DEPLOYMENT_TARGET = 17.5; }; };
            TL = {isa = XCConfigurationList; buildConfigurations = (TD, TR); };
            TD = {isa = XCBuildConfiguration; name = Debug; buildSettings = {
                PRODUCT_BUNDLE_IDENTIFIER = "$(PREFISSO).$(TARGET_NAME:rfc1034identifier)";
                SWIFT_ACTIVE_COMPILATION_CONDITIONS = "DEBUG $(inherited)"; "OTHER[sdk=iphoneos*]" = si; "OTHER[sdk=macosx*]" = no; }; };
            TR = {isa = XCBuildConfiguration; name = Release; buildSettings = {PRODUCT_BUNDLE_IDENTIFIER = it.release; }; };
        };
        rootObject = P;
    }
    """

    private func project() throws -> TempProject {
        try TempProject([
            "App.xcodeproj/project.pbxproj": Self.pbxproj, "Base.xcconfig": "#include \"Altro.xcconfig\"\nSWIFT_ACTIVE_COMPILATION_CONDITIONS = BASE // nota",
            "Altro.xcconfig": "PREFISSO = it.prova", "Sorgenti/Main App.swift": "@main struct A {}", "Sorgenti/Extra.swift": "", "Sorgenti/dati.json": "{}",
            "Sorgenti/it.lproj/Localizable.strings": "", "Sorgenti/Assets.xcassets/Contents.json": "{}", "Dati/uno/due.txt": "x",
            "Sync/Vista.swift": "", "Sync/Escluso.swift": "", "Sync/Info.plist": "", "Sync/Sub/font.ttf": "", "Sync/.nascosto": "",
        ])
    }

    @Test func readsAnXcodeProject() throws {
        let temp = try project()
        let result = try temp.load()
        #expect(result.source == .xcodeProject("App.xcodeproj"))
        let app = try #require(result.apps.first)
        #expect(app.name == "Mia App")
        #expect(app.moduleName == "Mia_App")
        #expect(app.files.swift.map(\.lastPathComponent) == ["Main App.swift", "Vista.swift"])
        #expect(app.files.resources.map(\.destination) == ["it.lproj/Localizable.strings", "Dati/uno/due.txt", "dati.json", "font.ttf"])
        #expect(app.files.assetCatalogs.count == 1)
        #expect(app.dependencies == ["Widget", "Core"])
        #expect(app.weakFrameworks == ["MapKit"])
        #expect(app.binaries.map(\.name) == ["Ads.xcframework"])
        #expect(app.scripts.map(\.name) == ["SwiftLint"])
        #expect(app.products == [.init(name: "Alamofire", package: "Alamofire"), .init(name: "Locale", package: nil)])
        #expect(result.targets.first { $0.name == "Widget" }?.files.swift.map(\.lastPathComponent) == ["Escluso.swift"])
        #expect(result.packages.first { $0.name == "Alamofire" }?.location
            == .remote(url: "https://github.com/Alamofire/Alamofire.git", requirement: .versions(.upToNextMinor(from: SemanticVersion(5, 9, 0)))))
        #expect(result.packages.contains { $0.location == .local(temp.root.appendingPathComponent("Pacchetti/Locale")) })
    }

    @Test func expandsSettingsPerConfiguration() throws {
        let temp = try project()
        let debug = try #require(try temp.load("Debug").apps.first)
        #expect(debug.bundleIdentifier == "it.prova.Mia-App")
        #expect(debug.settings["SWIFT_ACTIVE_COMPILATION_CONDITIONS"] == "DEBUG BASE")
        #expect(debug.settings["OTHER"] == "si")
        #expect(debug.settings["IPHONEOS_DEPLOYMENT_TARGET"] == "18.0")
        let release = try #require(try temp.load("Release").apps.first)
        #expect(release.bundleIdentifier == "it.release")
        #expect(release.settings["IPHONEOS_DEPLOYMENT_TARGET"] == "17.5")
    }

    @Test func readsAnXcodeGenSpec() throws {
        let temp = try TempProject([
            "project.yml": """
            {"name": "Demo", "options": {"bundleIdPrefix": "it.prova", "deploymentTarget": {"iOS": "17.0"}},
             "include": [{"path": "extra/altro.yml"}, {"path": "manca.yml", "enable": "${MAI}"}],
             "settings": {"base": {"SWIFT_VERSION": 6.0, "MARKETING_VERSION": "2.1"}, "configs": {"debug": {"FLAG": "d"}, "release": {"FLAG": "r"}}},
             "settingGroups": {"comune": {"GRUPPO": true}},
             "targetTemplates": {"Base": {"platform": "iOS", "settings": {"groups": ["comune"]}, "sources": ["Comune/${target_name}"]}},
             "packages": {"Tool": {"github": "Autore/Tool", "from": "1.2"}, "Loc": {"path": "Loc"}, "Ramo": {"url": "https://github.com/a/b", "branch": "main"}},
             "targets": {
               "App": {"type": "application", "templates": ["Base"],
                 "sources": [{"path": "App", "excludes": ["**/*.md", "Vecchio"]}, {"path": "Risorse", "type": "folder"}, "NonEsiste"],
                 "info": {"path": "App/Info.plist", "properties": {"UIBackgroundModes": ["audio"]}},
                 "dependencies": [{"package": "Tool", "products": ["ToolA", "ToolB"]}, {"package": "Loc"}, {"sdk": "MapKit.framework"}, {"target": "Extra"}]},
               "Mac": {"type": "application", "platform": "macOS", "sources": ["App"]}}}
            """,
            "extra/altro.yml": #"{"targets": {"Extra": {"type": "framework", "platform": "iOS", "sources": ["Codice"]}}}"#,
            "extra/Codice/Lib.swift": "", "App/Main.swift": "", "App/Note.md": "", "App/Vecchio/X.swift": "", "App/Info.plist": "", "App/suono.caf": "",
            "Comune/App/C.swift": "", "Risorse/a/b.txt": "",
        ])
        let result = try temp.load()
        #expect(result.targets.map(\.name) == ["App", "Extra"])
        let app = try #require(result.apps.first)
        #expect(app.files.swift.map(\.lastPathComponent) == ["C.swift", "Main.swift"])
        #expect(app.files.resources.map(\.destination) == ["suono.caf", "Risorse/a/b.txt"])
        #expect(app.bundleIdentifier == "it.prova.App")
        #expect(app.settings["FLAG"] == "d")
        #expect(app.settings["GRUPPO"] == "YES")
        #expect(app.settings["SWIFT_VERSION"] == "6")
        #expect(app.settings["IPHONEOS_DEPLOYMENT_TARGET"] == "17.0" || app.settings["IPHONEOS_DEPLOYMENT_TARGET"] == "17")
        #expect(app.frameworks == ["MapKit"])
        #expect(app.products.map(\.name) == ["ToolA", "ToolB", "Loc"])
        #expect(result.targets[1].files.swift.map(\.lastPathComponent) == ["Lib.swift"])
        #expect(result.packages.first { $0.name == "Tool" }?.location
            == .remote(url: "https://github.com/Autore/Tool", requirement: .versions(.upToNextMajor(from: SemanticVersion(1, 2, 0)))))
        guard case .remote(_, .versions(.reference("main")))? = result.packages.first(where: { $0.name == "Ramo" })?.location else { Issue.record("il branch non è stato letto"); return }
    }

    @Test func findsAppsWithoutAProjectFile() throws {
        let temp = try TempProject([
            "Gioco.swiftpm/Package.swift": #"let package = Package(name: "Gioco", products: [.iOSApplication(name: "Gioco", bundleIdentifier: "it.gioco", displayVersion: "3.0")])"#,
            "Gioco.swiftpm/App.swift": "@main struct A {}", "Gioco.swiftpm/Tests/T.swift": "", "altro/B.swift": "",
        ])
        let app = try #require(try temp.load().apps.first)
        #expect(app.bundleIdentifier == "it.gioco")
        #expect(app.settings["MARKETING_VERSION"] == "3.0")
        #expect(app.files.swift.map(\.lastPathComponent) == ["App.swift"])
        #expect(throws: OnDeviceError.self) { try TempProject(["leggimi.md": ""]).load() }
    }

    @Test func recognizesPrivatePathsThatDoNotExistYet() {
        let root = URL(fileURLWithPath: "/private/tmp"), file = root.appendingPathComponent("non-esiste-\(UUID().uuidString)/a")
        #expect(ProjectPaths.isInside(file, root: root) && ProjectPaths.isInside(file, root: URL(fileURLWithPath: "/tmp")))
        #expect(ProjectPaths.relative(file, to: root).hasSuffix("/a"))
        #expect(!ProjectPaths.isInside(URL(fileURLWithPath: "/private/tmpx/a"), root: root))
    }

    @Test func staysInsideTheProject() throws {
        let outside = try TempProject(["segreto.swift": "", "x.xcconfig": "A = 1"])
        let temp = try TempProject(["project.yml": #"{"targets": {"App": {"type": "application", "platform": "iOS", "sources": ["../\#(outside.root.lastPathComponent)", "link", "App"]}}}"#, "App/A.swift": ""])
        try FileManager.default.createSymbolicLink(at: temp.root.appendingPathComponent("link"), withDestinationURL: outside.root)
        try FileManager.default.createSymbolicLink(at: temp.root.appendingPathComponent("App/z.swift"), withDestinationURL: outside.root.appendingPathComponent("segreto.swift"))
        #expect(try temp.load().apps.first?.files.swift.map(\.lastPathComponent) == ["A.swift"])
        #expect(BuildSettings.xcconfig(at: outside.root.appendingPathComponent("x.xcconfig"), root: temp.root).isEmpty)
    }

    @Test func expandsNestedReferences() {
        var settings = BuildSettings()
        settings.push(["A": "uno", "CONFIGURATION": "Debug", "V_Debug": "dentro", "CICLO": "$(CICLO2)", "CICLO2": "$(CICLO)", "PATH": "x"], configuration: "Debug")
        settings.push(["A": "$(inherited) due", "PATH": "$(PATH) y"], configuration: "Debug")
        #expect(settings["A"] == "uno due")
        #expect(settings["PATH"] == "x y")
        #expect(settings.expand("$(V_$(CONFIGURATION)) ${A:upper} $(MANCA:default=z) $5") == "dentro UNO DUE z $5")
        #expect(settings["CICLO"] == "")
        #expect(BuildSettings.split(#"-D "A B" c\ d ''"#) == ["-D", "A B", "c d", ""])
    }

    @Test func rejectsDamagedProjects() {
        for text in ["{", "{ a = ", "{ a = (1, 2; }", "{ a = \"x; }", ""] { #expect(throws: OnDeviceError.self) { try OpenStepParser.parse(text) } }
        #expect(throws: OnDeviceError.self) { try OpenStepParser.parse(String(repeating: "(", count: 5000)) }
    }

    /// Xcode scrive branch e commit ognuno nella propria chiave.
    @Test(arguments: [("kind = branch; branch = \"lavoro/nuovo\";", VersionRequirement.reference("lavoro/nuovo")),
                      ("kind = revision; revision = 7167e5d4521d8c15cc2161d5d9e031bfb267da04;", .reference("7167e5d4521d8c15cc2161d5d9e031bfb267da04")),
                      ("kind = exactVersion; version = 1.2.3;", .exact(SemanticVersion(1, 2, 3))),
                      ("kind = exactVersion; version = \"2.11.0-beta2\";", .exact(SemanticVersion(2, 11, 0, prerelease: ["beta2"]))),
                      ("kind = upToNextMajorVersion; minimumVersion = 1.2.3;", .upToNextMajor(from: SemanticVersion(1, 2, 3))),
                      ("kind = versionRange; minimumVersion = 1.0.0; maximumVersion = 1.5.0;", .range(SemanticVersion(1, 0, 0), upTo: SemanticVersion(1, 5, 0), inclusive: false))])
    func readsEveryPackageRequirementOfXcode(text: String, expected: VersionRequirement) throws {
        let temp = try TempProject(["App/A.swift": "@main struct A {}", "A.xcodeproj/project.pbxproj": """
        // !$*UTF8*$!
        {objects = {
            P = {isa = PBXProject; mainGroup = G; buildConfigurationList = L; targets = (T, ); packageReferences = (R, ); };
            G = {isa = PBXGroup; children = (F, ); sourceTree = "<group>"; };
            F = {isa = PBXFileReference; path = App/A.swift; sourceTree = "<group>"; };
            B = {isa = PBXBuildFile; fileRef = F; };
            S = {isa = PBXSourcesBuildPhase; files = (B, ); };
            L = {isa = XCConfigurationList; buildConfigurations = (C, ); };
            C = {isa = XCBuildConfiguration; name = Debug; buildSettings = {PRODUCT_BUNDLE_IDENTIFIER = it.prova.a; }; };
            T = {isa = PBXNativeTarget; name = A; productType = "com.apple.product-type.application"; buildConfigurationList = L; buildPhases = (S, ); packageProductDependencies = (D, ); };
            D = {isa = XCSwiftPackageProductDependency; package = R; productName = Kit; };
            R = {isa = XCRemoteSwiftPackageReference; repositoryURL = "https://github.com/x/Kit.git"; requirement = {\(text) }; };
        }; rootObject = P; }
        """])
        let project = try temp.load("Debug")
        #expect(project.packages == [.init(name: "Kit", location: .remote(url: "https://github.com/x/Kit.git", requirement: .versions(expected)))])
    }
}
