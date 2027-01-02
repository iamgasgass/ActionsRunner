import Foundation
import Testing
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import OnDeviceKit

@Suite struct BuildTests {
    private static let spec = """
    {"name": "Demo", "packages": {"Loc": {"path": "Pacchetti/Loc"}},
     "targets": {
       "App": {"type": "application", "platform": "iOS", "deploymentTarget": "16.0", "sources": ["App"],
         "settings": {"PRODUCT_BUNDLE_IDENTIFIER": "it.prova.demo", "PRODUCT_NAME": "La Mia App", "GENERATE_INFOPLIST_FILE": true, "SWIFT_VERSION": "5.0",
           "INFOPLIST_KEY_UISupportedInterfaceOrientations_iPhone": "UIInterfaceOrientationPortrait UIInterfaceOrientationLandscapeLeft",
           "INFOPLIST_KEY_UIApplicationSceneManifest_Generation": true, "SWIFT_APPROACHABLE_CONCURRENCY": true, "SWIFT_DEFAULT_ACTOR_ISOLATION": "MainActor",
           "OTHER_SWIFT_FLAGS": "-DEXTRA -Xfrontend -warn-long-expression-type-checking=100 -load-plugin-library /x"},
         "info": {"path": "App/Info.plist", "properties": {"LCBundleIdentifier": "no", "CFBundleVersion": "$(CURRENT_PROJECT_VERSION)", "CFBundleShortVersionString": "1.5"}},
         "dependencies": [{"target": "Core"}, {"target": "Widget"}, {"package": "Loc", "product": "Loc"}], "postBuildScripts": [{"name": "Lint", "script": "x"}]},
       "Core": {"type": "framework", "platform": "iOS", "sources": ["Core"]},
       "Widget": {"type": "app-extension", "platform": "iOS", "sources": ["Widget"], "settings": {"PRODUCT_BUNDLE_IDENTIFIER": "it.prova.demo.widget"},
         "info": {"path": "Widget/Info.plist", "properties": {"NSExtension": {"NSExtensionPointIdentifier": "com.apple.widgetkit-extension"}}}}}}
    """

    private func project(_ extra: [String: String] = [:]) throws -> TempProject {
        try TempProject([
            "project.yml": Self.spec, "App/App.swift": "import SwiftUI\nimport Core\nimport Loc\n@main struct Demo {}", "App/PkgInfo": "x", "App/dati.json": "{}",
            "App/Localizable.xcstrings": #"{"sourceLanguage": "it", "version": "1.0", "strings": {"ciao": {"localizations": {"en": {"stringUnit": {"state": "translated", "value": "hi"}}}}}}"#,
            "Core/Core.swift": "public struct C {}", "Core/dati.json": "[]", "Widget/W.swift": "import WidgetKit\n@main struct W {}",
            "Pacchetti/Loc/Package.swift": """
            // swift-tools-version: 5.9
            import PackageDescription
            let package = Package(name: "Loc", products: [.library(name: "Loc", targets: ["Loc"])], dependencies: [.package(path: "../Base")],
                                  targets: [.target(name: "Loc", dependencies: [.product(name: "Base", package: "Base")])])
            """,
            "Pacchetti/Loc/Sources/Loc/L.swift": "import Base",
            "Pacchetti/Base/Package.swift": """
            // swift-tools-version: 6.0
            import PackageDescription
            let package = Package(name: "Base", products: [.library(name: "Base", targets: ["Base"])], targets: [.target(name: "Base", resources: [.process("r.txt")])])
            """,
            "Pacchetti/Base/Sources/Base/B.swift": "", "Pacchetti/Base/Sources/Base/r.txt": "risorsa",
        ].merging(extra) { _, new in new })
    }

    struct Setup {
        let temp: TempProject, engine: TempProject, fake = FakeToolchain(), events = EventLog()
        var source: any PackageSource = NoPackages()

        init(_ temp: TempProject) throws {
            self.temp = temp
            engine = try TempProject([
                "app/ResourceDir/clang/include/stddef.h": "", "app/ResourceDir/libclang_rt.ios.a.lzfse": "x", "app/Frameworks/libSwiftInProcPluginServer.dylib": "",
                // Già estratta: LZFSE esiste solo sulle piattaforme Apple.
                "runtime/ClangRuntime/\(MachOHash.sha256Hex(of: Data("x".utf8)).prefix(16))/libclang_rt.ios.a": "!<arch>\n",
                "app/SDK/iphoneos/SDKSettings.json": #"{"Version": "27.2"}"#,
            ])
        }

        var builder: ProjectBuilder {
            let app = engine.root.appendingPathComponent("app")
            let layout = ToolchainLayout(resources: app, frameworks: app.appendingPathComponent("Frameworks"),
                                         sdks: SDKLocator(sdkRoot: engine.root.appendingPathComponent("nessuno"), bundleResources: app),
                                         runtimeCache: engine.root.appendingPathComponent("runtime"))
            return ProjectBuilder(toolchain: fake.toolchain, layout: layout, folders: BuildFolders(root: engine.root.appendingPathComponent("cache")),
                                         source: source, compilerID: "prova", report: { [events] in events.add($0) })
        }

        func build(target: String = "App", configuration: String = "Debug", binaries: BinaryStore? = nil, prepared: PreparedStore? = nil) async throws -> BuildOutput {
            try await builder.build(BuildRequest(project: try temp.load(configuration, prepared: prepared), target: target, configuration: configuration, workID: "w",
                                                        output: engine.root.appendingPathComponent("out"), binaries: binaries, prepared: prepared))
        }
    }

    /// Dopo un aggiornamento dell'app gli header inclusi hanno un'altra data, e il compilatore rifiuterebbe i moduli tradotti prima.
    @Test func forgetsSystemModulesWhenTheirHeadersChange() async throws {
        let setup = try Setup(try project()), fm = FileManager.default
        let cache = setup.engine.root.appendingPathComponent("cache/ModuleCaches/ModuleCache-ios-27.2"), module = cache.appendingPathComponent("ABC/Darwin.pcm")
        func fill() throws { try fm.createDirectory(at: module.deletingLastPathComponent(), withIntermediateDirectories: true); try Data("pcm".utf8).write(to: module) }
        func touch(_ path: String, _ seconds: Double) throws { try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: seconds)], ofItemAtPath: setup.engine.root.appendingPathComponent(path).path) }
        // Una cartella lasciata da una versione che non segnava da dove viene.
        try fill()
        _ = try await setup.build()
        #expect(!fm.fileExists(atPath: module.path))
        try fill()
        _ = try await setup.build()
        #expect(fm.fileExists(atPath: module.path), "senza cambiamenti si tiene: rifarla richiede minuti")
        try touch("app/ResourceDir/clang/include/stddef.h", 1_798_702_653)
        _ = try await setup.build()
        #expect(!fm.fileExists(atPath: module.path))
        try fill()
        try touch("app/SDK/iphoneos/SDKSettings.json", 1_798_702_653)
        _ = try await setup.build()
        #expect(!fm.fileExists(atPath: module.path) && fm.fileExists(atPath: cache.appendingPathComponent("cxx.yaml").path))
    }

    /// Se il compilatore trova comunque un modulo superato, si rifà e si riprova, una volta sola.
    @Test func retriesWithNewSystemModules() throws {
        let temp = try TempProject(["ModuleCache-ios-27.3/A/Darwin.pcm": "x", "ModuleCache-ios-27.3/cxx.yaml": "{}"]), cache = temp.root.appendingPathComponent("ModuleCache-ios-27.3")
        let module = cache.appendingPathComponent("A/Darwin.pcm"), calls = Counter()
        let stale = "<unknown>:0: error: file '/app/module.modulemap' has been modified since the module file '\(module.path)' was built\n"
        func compile(_ log: String, always: Bool = false) -> Int32 {
            calls.add()
            guard always || FileManager.default.fileExists(atPath: module.path) else { try? Data().write(to: URL(fileURLWithPath: log)); return 0 }
            try? Data(stale.utf8).write(to: URL(fileURLWithPath: log))
            return 1
        }
        let toolchain = Toolchain(frontend: { arguments, log in compile(log, always: arguments.contains("-sempre")) }, link: { _, _ in 0 },
                                  clang: { commands, logs, _ in zip(commands, logs).map { $0.contains("-altro") ? 0 : compile($1) } }, linkerCanRunAgain: { true })
        let tools = try ToolRunner(toolchain: toolchain, logs: temp.root.appendingPathComponent("logs"))
        #expect(tools.frontend(["-module-cache-path", cache.path], label: "a").succeeded && calls.count == 2)
        #expect(FileManager.default.fileExists(atPath: cache.appendingPathComponent("cxx.yaml").path))
        #expect(!tools.frontend(["-sempre", "-module-cache-path", cache.path], label: "b").succeeded && calls.count == 4)
        try FileManager.default.createDirectory(at: module.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: module)
        #expect(tools.clang([["-altro"], ["-fmodules-cache-path=\(cache.path)"]], label: "c").allSatisfy(\.succeeded) && calls.count == 6)
    }

    private final class Counter: @unchecked Sendable { private let lock = NSLock(); private var value = 0; func add() { lock.withLock { value += 1 } }; var count: Int { lock.withLock { value } } }

    @Test func buildsModulesInOrderAndPackagesTheApp() async throws {
        let setup = try Setup(try project())
        let output = try await setup.build()
        #expect(setup.fake.modules == ["Widget", "Base", "Loc", "Core", "La_Mia_App"])
        #expect(output.bundleIdentifier == "it.prova.demo")
        #expect(output.version == "1.5 (1)")

        let args = try #require(setup.fake.calls.first { $0.value(after: "-module-name") == "La_Mia_App" })
        #expect(args.value(after: "-target") == "arm64-apple-ios17.0")
        #expect(args.contains("-Onone") && args.contains("EXTRA") && args.contains("DEBUG") && args.contains("NonisolatedNonsendingByDefault"))
        #expect(args.value(after: "-default-isolation") == "MainActor")
        #expect(!args.contains("-load-plugin-library") && !args.contains("/x"))
        // Le condizioni di SwiftPM valgono per i pacchetti e non per l'app.
        let base = try #require(setup.fake.calls.first { $0.value(after: "-module-name") == "Base" }), loc = try #require(setup.fake.calls.first { $0.value(after: "-module-name") == "Loc" })
        #expect(base.contains("-DSWIFT_PACKAGE") && base.contains("-DSWIFT_MODULE_RESOURCE_BUNDLE_AVAILABLE") && !args.contains { $0.contains("SWIFT_PACKAGE") })
        #expect(loc.contains("-DSWIFT_PACKAGE") && loc.contains("-DSWIFT_MODULE_RESOURCE_BUNDLE_UNAVAILABLE"))
        #expect(setup.events.warnings.contains { $0.contains("Lint") })
        #expect(setup.events.warnings.contains { $0.contains("PkgInfo") } && setup.events.warnings.contains { $0.contains("dati.json") })
        #expect(setup.events.warnings.contains { $0.contains("iOS 16") })

        let info = try #require(try PropertyListSerialization.propertyList(from: Data(contentsOf: output.app.appendingPathComponent("Info.plist")), format: nil) as? [String: Any])
        #expect(info["CFBundleExecutable"] as? String == "La Mia App")
        #expect(info["UISupportedInterfaceOrientations~iphone"] as? [String] == ["UIInterfaceOrientationPortrait", "UIInterfaceOrientationLandscapeLeft"])
        #expect(info["UIApplicationSceneManifest"] != nil && info["UILaunchScreen"] != nil && info["LCBundleIdentifier"] == nil)
        #expect(info["MinimumOSVersion"] as? String == "17.0")
        #expect(info["UIDeviceFamily"] as? [Int] == [1, 2])
        let files = Set(FileTree.allFiles(in: output.app).map(\.0))
        #expect(files.isSuperset(of: ["La Mia App", "Info.plist", "PkgInfo", "dati.json", "en.lproj/Localizable.strings", "Base_Base.bundle/r.txt"]))
        // L'estensione è un programma a parte, dentro all'app.
        #expect(files.isSuperset(of: ["PlugIns/Widget.appex/Widget", "PlugIns/Widget.appex/Info.plist"]))
        let widget = try #require(try PropertyListSerialization.propertyList(from: Data(contentsOf: output.app.appendingPathComponent("PlugIns/Widget.appex/Info.plist")), format: nil) as? [String: Any])
        #expect(widget["CFBundlePackageType"] as? String == "XPC!" && widget["CFBundleIdentifier"] as? String == "it.prova.demo.widget")
        #expect(widget["NSExtension"] != nil && widget["LSRequiresIPhoneOS"] == nil && widget["UILaunchScreen"] == nil)
        let links = setup.fake.calls.filter { $0.contains("-platform_version") }
        #expect(links.count == 2 && links[0].value(after: "-e") == "_NSExtensionMain" && links[0].contains("-application_extension") && !links[1].contains("-e"))
        // Senza bisogno, l'opzione costerebbe la ricostruzione di tutti i moduli di sistema.
        #expect(!setup.fake.calls.contains { $0.contains("-application-extension") })
        #expect(try Data(contentsOf: output.ipa).prefix(2) == Data("PK".utf8))
        #expect(BuildMarker.takeInterrupted(BuildFolders(root: setup.engine.root.appendingPathComponent("cache"))) == nil)
    }

    @Test func recompilesOnlyWhatChanged() async throws {
        let setup = try Setup(try project())
        _ = try await setup.build()
        let first = setup.fake.modules.count
        _ = try await setup.build()
        #expect(setup.fake.modules.count == first)
        try setup.temp.write("App/App.swift", "import Core\nimport Loc\n@main struct Demo { let a = 1 }")
        _ = try await setup.build()
        #expect(Array(setup.fake.modules.dropFirst(first)) == ["La_Mia_App"])
        try setup.temp.write("Core/Core.swift", "public struct C { let b = 2 }")
        _ = try await setup.build()
        #expect(Array(setup.fake.modules.dropFirst(first + 1)) == ["Core", "La_Mia_App"])
        // Se l'interfaccia di Core resta la stessa, l'app non si tocca.
        try setup.temp.write("Core/Core.swift", "public struct C { let b = 2 }\nprivate let d = 3")
        _ = try await setup.build()
        #expect(Array(setup.fake.modules.dropFirst(first + 3)) == ["Core"])
        try setup.temp.write("Widget/W.swift", "@available(iOSApplicationExtension 18, *) struct W {}")
        _ = try await setup.build()
        #expect(setup.fake.calls.contains { $0.contains("-application-extension") })
    }

    @Test func reportsCompilerErrorsWithRelativePaths() async throws {
        let setup = try Setup(try project())
        setup.fake.failModule = "Core"
        await #expect(throws: BuildFailure.compiler(module: "Core", errors: 1)) { try await setup.build() }
        #expect(setup.events.diagnostics.first?.file == "Core/Core.swift")
        #expect(setup.events.diagnostics.first?.line == 3)
        // Si può togliere solo ciò che riguarda quel modulo, oppure tutto; mai i file del progetto.
        let leftovers = setup.events.leftovers
        #expect(leftovers.contains { $0.title == "Tutti i file intermedi di questo progetto" && !$0.isSuspect } && leftovers.allSatisfy(\.exists), "\(leftovers.map(\.title))")
        #expect(leftovers.flatMap(\.urls).allSatisfy { !ProjectPaths.isInside($0, root: setup.temp.root) || $0.path.contains("/Work/") || $0.path.contains("/ModuleCaches/") }, "\(leftovers.flatMap(\.urls))")
        for item in leftovers { try item.remove() }
        setup.fake.failModule = nil
        _ = try await setup.build()
    }

    @Test func refusesWhatCannotBeCompiledHere() async throws {
        let empty = try Setup(try TempProject(["project.yml": #"{"targets": {"App": {"type": "application", "platform": "iOS", "sources": ["App"]}}}"#, "App/a.txt": ""]))
        await #expect(throws: OnDeviceError.self) { try await empty.build() }
        #expect(empty.fake.calls.isEmpty)
        let storyboard = try Setup(try project(["project.yml": Self.spec.replacingOccurrences(of: "\"LCBundleIdentifier\": \"no\"", with: "\"UIMainStoryboardFile\": \"Main\"")]))
        await #expect(throws: OnDeviceError.self) { try await storyboard.build() }
        let missing = try Setup(try project(["project.yml": Self.spec.replacingOccurrences(of: "\"product\": \"Loc\"", with: "\"product\": \"Niente\"")
            .replacingOccurrences(of: "it.prova.demo", with: "id non valido")]))
        await #expect(throws: OnDeviceError.self) { try await missing.build() }
    }

    @Test func movedContainerStartsClean() async throws {
        let setup = try Setup(try project())
        _ = try await setup.build()
        let count = setup.fake.modules.count
        try setup.engine.write("cache/.location", "/altrove")
        _ = try await setup.build()
        #expect(setup.fake.modules.count == count * 2)
    }

    @Test func interruptedBuildIsReportedOnce() throws {
        let folders = BuildFolders(root: try TempProject().root)
        try FileManager.default.createDirectory(at: folders.root, withIntermediateDirectories: true)
        BuildMarker.write(project: "App", step: "Core", in: folders)
        let marker = BuildMarker.takeInterrupted(folders)
        #expect(marker?.step == "Core" && marker?.isCrash == false)
        #expect(BuildMarker.takeInterrupted(folders) == nil)
    }
}

@Suite struct AssetTests {
    @Test func readsCatalogsAndGeneratesSymbols() throws {
        let temp = try TempProject([
            "A.xcassets/Contents.json": "{}",
            "A.xcassets/AccentColor.colorset/Contents.json": #"{"colors": [{"idiom": "universal"}]}"#,
            "A.xcassets/Sfondo.colorset/Contents.json": #"""
            {"colors": [{"idiom": "universal", "color": {"color-space": "srgb", "components": {"red": "0xFF", "green": "0.500", "blue": "51", "alpha": "1.000"}}},
             {"idiom": "universal", "appearances": [{"appearance": "luminosity", "value": "dark"}], "color": {"platform": "ios", "reference": "systemBlueColor"}}]}
            """#,
            "A.xcassets/Icone/Contents.json": #"{"properties": {"provides-namespace": true}}"#,
            "A.xcassets/Icone/cuore-pieno.imageset/Contents.json": #"{"images": [{"idiom": "universal", "scale": "2x", "filename": "c.png"}], "properties": {"template-rendering-intent": "template"}}"#,
            "A.xcassets/Icone/cuore-pieno.imageset/c.png": "png",
            "A.xcassets/AppIcon.appiconset/Contents.json": #"{"images": [{"idiom": "universal", "platform": "ios", "size": "1024x1024", "filename": "i.png"}]}"#,
            "A.xcassets/AppIcon.appiconset/i.png": "png",
            "A.xcassets/dati.dataset/Contents.json": "{}",
        ])
        let catalog = AssetCatalog(temp.root.appendingPathComponent("A.xcassets"), root: temp.root)
        #expect(catalog.images.map(\.name) == ["Icone/cuore-pieno"])
        #expect(catalog.icons.map(\.name) == ["AppIcon"] && catalog.icons.first?.items.first?.isMaster == true)
        #expect(catalog.warnings.isEmpty)
        #expect(catalog.colors == [.init(name: "Sfondo", variants: [.init(value: .components([1, 0.5, 0.2, 1], .sRGB)), .init(value: .system("systemBlueColor"), traits: .init(appearance: .dark))])])
        let source = try #require(AssetSymbols.source([catalog], symbolExtensions: true))
        #expect(source.contains("enum Icone {\n        static let cuorePieno = "))
        #expect(source.contains(#"static let sfondo = DeveloperToolsSupport.ColorResource(name: "Sfondo", bundle: Bundle.main)"#))
        #expect(source.contains("static var sfondo: SwiftUI.Color { SwiftUI.Color(.sfondo) }"))
        let output = try AssetCompiler(directory: temp.root.appendingPathComponent("out"), options: .init(icon: "AppIcon", accent: "Sfondo")).compile([catalog])
        #expect(output.files.map(\.path) == ["Assets.car"] && output.info["NSAccentColorName"] as? String == "Sfondo")
        // Le immagini di questa prova non sono vere: si dice quali mancano, il resto c'è.
        #expect(output.warnings.count == 2 && output.warnings.contains { $0.hasPrefix("Immagine Icone/cuore-pieno: ") })
        #expect(try CarFile(output.files[0].url).facets == ["Sfondo": [1, 85, 2, 217, 17]])
    }

    /// I valori sono quelli che dà Xcode: li confronta `AssetColorTests`, nel simulatore.
    /// I valori sono quelli che dà Xcode: li confronta `AssetReferenceTests`.
    @Test(arguments: [
        (#""color-space": "srgb", "components": {"red": "1", "green": "0x1", "blue": "0x01", "alpha": "0x80"}"#, [1.0 / 255, 17.0 / 255, 1.0 / 255, 128.0 / 255], .sRGB),
        (#""color-space": "srgb", "components": {"red": "1.0", "green": ".5", "blue": "51"}"#, [1, 0.5, 0.2, 0], .sRGB),
        (#""components": {"red": "1.000", "green": "0", "blue": "0", "alpha": "51"}"#, [1, 0, 0, 0.2], .displayP3),
        (#""color-space": "extended-linear-srgb", "components": {"red": "1.000", "green": "0.500", "blue": "-0.250", "alpha": "0.500"}"#, [1, 0.5, -0.25, 0.5], .extendedLinearSRGB),
        (#""color-space": "gray-gamma-22", "components": {"white": "128", "alpha": "1.000"}"#, [128.0 / 255, 1], .gray),
    ] as [(String, [Double], AssetCatalog.Color.Space)])
    func readsColorsLikeXcode(json: String, expected: [Double], space: AssetCatalog.Color.Space) throws {
        let temp = try TempProject(["A.xcassets/C.colorset/Contents.json": #"{"colors": [{"idiom": "universal", "color": {\#(json)}}]}"#])
        let color = try #require(AssetCatalog(temp.root.appendingPathComponent("A.xcassets"), root: temp.root).colors.first)
        #expect(color.variants == [.init(value: .components(expected, space))])
    }

    @Test func packsAtlases() {
        let sizes = [(30, 20), (10, 12), (14, 12), (18, 12), (1, 40)]
        let (sheet, places) = AssetCompiler.pack(sizes.map { size in
            var bitmap = CarBitmap(width: size.0, height: size.1)
            bitmap.pixels = Data(repeating: UInt8(size.0), count: bitmap.pixels.count)
            return bitmap
        })
        for (size, place) in zip(sizes, places) {
            for (x, y) in [(0, 0), (size.0 - 1, size.1 - 1)] { #expect(sheet.pixels[(sheet.height - 1 - place.y - y) * sheet.bytesPerRow + (place.x + x) * 4] == UInt8(size.0)) }
        }
    }

    @Test(arguments: [("URLIcon", "urlIcon"), ("AccentColor", "accent"), ("my-image 2", "myImage2"), ("2x", "_2x"), ("Color", "color"), ("ABC", "abc"), ("già", "già")])
    func derivesIdentifiers(name: String, expected: String) { #expect(AssetSymbols.identifier(name, dropping: "Color") == expected) }

    @Test func escapesLiterals() { #expect(AssetSymbols.literal("a\"\\(b)\n") == #""a\"\\(b)\u{a}""#) }
}

@Suite struct HandoffTests {
    @Test func detectsTheHost() {
        #expect(HostEnvironment.detect(environment: [:]) { _ in nil } == .standalone)
        #expect(HostEnvironment.detect(environment: ["LC_HOME_PATH": "/x"]) { $0 == "lcAppUrlScheme" ? "livecontainer2" : nil } == .liveContainer(scheme: "livecontainer2"))
        #expect(HostEnvironment.detect(environment: ["LC_HOME_PATH": "/x"]) { $0 == "isLiveProcess" ? NSNumber(value: true) : nil } == .liveContainerMultitask(scheme: "livecontainer"))
        #expect(HostEnvironment.detect(environment: [:]) { $0 == "lcGuestAppId" ? "it.app" : $0 == "lcAppUrlScheme" ? "a b" : nil } == .liveContainer(scheme: "livecontainer"))
    }

    @Test func choosesHowToInstall() {
        let ipa = URL(fileURLWithPath: "/var/App & Co+.ipa")
        #expect(LiveContainerHandoff.plan(ipa: ipa, host: .standalone) == .serve(scheme: "livecontainer"))
        #expect(LiveContainerHandoff.plan(ipa: ipa, host: .liveContainer(scheme: "livecontainer"), scheme: "livecontainer2") == .serve(scheme: "livecontainer2"))
        guard case .open(let url) = LiveContainerHandoff.plan(ipa: ipa, host: .liveContainerMultitask(scheme: "livecontainer")) else { Issue.record("atteso open"); return }
        #expect(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value == ipa.absoluteString)
        #expect(LiveContainerHandoff.plan(ipa: ipa, host: .liveContainer(scheme: "livecontainer"))
            == .paste(address: ipa.absoluteString, returnTo: URL(string: "livecontainer://livecontainer-launch?bundle-name=ui")!))
        #expect(LiveContainerHandoff.installURL(scheme: "livecontainer", port: 81, fileName: "a b.ipa").absoluteString
            == "livecontainer://install?url=http%3A%2F%2F127.0.0.1%3A81%2Fa%2520b.ipa")
    }
}

@Suite struct GitHubSourceTests {
    @Test func pktLinesRoundTrip() throws {
        #expect(PktLine.encode("peel\n") == "0009peel\n")
        #expect(try PktLine.decode(Data((PktLine.encode("a b\n") + "0001" + PktLine.encode("c") + "0000").utf8)) == ["a b\n", "c"])
        #expect(throws: PackageSourceError.badResponse) { try PktLine.decode(Data("00ffabc".utf8)) }
        #expect(throws: PackageSourceError.badResponse) { try PktLine.decode(Data("zzzz".utf8)) }
    }

    @Test func tokenStaysOnTheSameHost() {
        var request = URLRequest(url: URL(string: "https://codeload.github.com/x")!)
        request.setValue("Bearer t", forHTTPHeaderField: "Authorization")
        #expect(BoundedHTTP.redirected(request, from: URL(string: "https://api.github.com/y"))?.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(BoundedHTTP.redirected(request, from: URL(string: "https://codeload.github.com/y"))?.value(forHTTPHeaderField: "Authorization") == "Bearer t")
        request.url = URL(string: "http://codeload.github.com/x")
        #expect(BoundedHTTP.redirected(request, from: request.url) == nil)
    }

    @Test func readsPackageResolved() throws {
        let v2 = #"{"pins": [{"identity": "a", "location": "https://github.com/X/A.git", "state": {"version": "1.2.3", "revision": "z"}}, {"location": "https://github.com/x/b", "state": {"branch": "main"}}], "version": 2}"#
        #expect(PackageResolvedFile.parse(Data(v2.utf8)) == [PackageIdentity(owner: "x", repo: "a"): SemanticVersion(1, 2, 3)])
        let v1 = #"{"object": {"pins": [{"repositoryURL": "https://github.com/x/c", "state": {"version": "2.0.0"}}]}, "version": 1}"#
        #expect(PackageResolvedFile.parse(Data(v1.utf8)).count == 1)
        let commit = String(repeating: "a1", count: 20)
        let branches = #"{"pins": [{"location": "https://github.com/X/b", "state": {"branch": "main", "revision": "\#(commit)"}}, {"location": "https://github.com/x/c", "state": {"branch": "main", "revision": "corto"}}], "version": 2}"#
        #expect(PackageResolvedFile.parseBranches(Data(branches.utf8)) == ["x/b main": commit])
    }
}
