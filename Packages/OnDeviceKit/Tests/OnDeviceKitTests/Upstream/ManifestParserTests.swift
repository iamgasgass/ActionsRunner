// SPDX-License-Identifier: Apache-2.0
// Derivato dai test di AgentKit (Blackpaw Studio), vedi NOTICE.

import Foundation
import Testing
@testable import OnDeviceKit

private func fixture(_ name: String) throws -> String {
    let parts = name.split(separator: "/").map(String.init)
    let dir = "Fixtures/Packages/manifests" + (parts.count > 1 ? "/" + parts[0] : "")
    let file = parts.last!
    let url = try #require(Fixtures.url(forResource: file, withExtension: "swift", subdirectory: dir))
    return try String(contentsOf: url, encoding: .utf8)
}

private func parse(_ name: String) throws -> PackageManifest { try PackageManifest.parse(fixture(name)) }

private func v(_ text: String) -> SemanticVersion { SemanticVersion(tag: text)! }

private func parseInline(_ body: String, tools: String = "5.9") throws -> PackageManifest {
    try PackageManifest.parse("// swift-tools-version:\(tools)\nimport PackageDescription\n\(body)")
}

private func expectUnreadable(_ source: String, sourceLocation: SourceLocation = #_sourceLocation) {
    do { _ = try PackageManifest.parse(source); Issue.record("parsed", sourceLocation: sourceLocation) }
    catch let error as PackageManifestError {
        guard case .unreadable = error else { Issue.record("wrong error \(error)", sourceLocation: sourceLocation); return }
        #expect(error.message.hasPrefix("Impossibile leggere il Package.swift"), sourceLocation: sourceLocation)
    } catch { Issue.record("unexpected \(error)", sourceLocation: sourceLocation) }
}

@Suite struct ManifestParserTests {
    // MARK: Real manifests

    @Test func swiftAlgorithms() throws {
        let m = try parse("swift-algorithms")
        #expect(m.name == "swift-algorithms")
        #expect(m.toolsVersion == v("5.7.0"))
        #expect(m.products.map(\.name) == ["Algorithms"])
        #expect(m.dependencies.map(\.url) == ["https://github.com/apple/swift-numerics.git"])
        #expect(m.dependencies[0].requirement == .versions(.upToNextMajor(from: v("1.0.0"))))
        let algorithms = try #require(m.target(named: "Algorithms"))
        #expect(algorithms.kind == .regular)
        #expect(algorithms.dependencies == [.product(name: "RealModule", package: "swift-numerics")])
        #expect(m.target(named: "SwiftAlgorithmsTests")?.kind == .test)
        #expect(m.languageMode(for: algorithms) == 5)
    }

    @Test func swiftNumericsUsesATopLevelStringArray() throws {
        let m = try parse("swift-numerics")
        #expect(m.products.map(\.name) == ["ComplexModule", "Numerics", "RealModule"])
        let real = try #require(m.target(named: "RealModule"))
        #expect(real.exclude == ["CMakeLists.txt", "README.md"])
        #expect(real.dependencies == [.byName("_NumericsShims")])
        #expect(m.target(named: "_NumericsShims")?.kind == .regular)
        #expect(m.target(named: "ComplexTests")?.kind == .test)
    }

    @Test func argumentParserKeepsTheTrailingMacOSBlock() throws {
        let m = try parse("swift-argument-parser")
        #expect(m.products.map(\.kind) == [.library, .plugin, .plugin])
        // Il manifest si valuta sul Mac che compila, come fa Xcode: `#if os(macOS)` vale.
        #expect(m.target(named: "count-lines")?.kind == .executable)
        #expect(m.target(named: "roll")?.kind == .executable)
        #expect(m.target(named: "roll")?.path == "Examples/roll")
        #expect(m.target(named: "GenerateManual")?.kind == .plugin)
        #expect(m.target(named: "ArgumentParserExampleTests")?.hasResources == true)
        #expect(m.target(named: "ArgumentParser")?.exclude == ["CMakeLists.txt"])
    }

    /// Strutture, metodi, `switch`, `guard` e chiusure scritti nel manifest.
    @Test func swiftCollectionsBuildsItsTargetsWithItsOwnTypes() throws {
        let m = try parse("swift-collections")
        #expect(m.products.map(\.name) == ["DequeModule", "Collections"])
        #expect(m.targets.map(\.name) == ["DequeModule", "InternalCollectionsUtilities", "Collections"] && m.targets.allSatisfy { $0.kind == .regular })
        let deque = try #require(m.target(named: "DequeModule"))
        #expect(deque.dependencies == [.byName("InternalCollectionsUtilities")])
        #expect(deque.settings.flags.contains(["-enable-experimental-feature", "BuiltinModule"]))
        #expect(deque.settings.flags.contains { $0.first == "-enable-experimental-feature" && $0.last?.hasPrefix("AvailabilityMacro=") == true })
    }

    @Test func introspectAppliesItsForLoopSettingsToEveryTarget() throws {
        let m = try parse("swiftui-introspect")
        #expect(m.toolsVersion == v("6.2.0"))
        let target = try #require(m.target(named: "SwiftUIIntrospect"))
        #expect(target.path == "Sources")
        let flags = target.settings.flags
        for feature in ["ExistentialAny", "ImmutableWeakCaptures", "InferIsolatedConformances", "InternalImportsByDefault",
                        "MemberImportVisibility", "NonisolatedNonsendingByDefault"] {
            #expect(flags.contains(["-enable-upcoming-feature", feature]), "missing \(feature)")
        }
        #expect(m.languageMode(for: target) == 6)
    }

    // MARK: Rejected shapes are recorded, not failed

    @Test func cTargetsAreRecorded() throws {
        let m = try parse("rejects/c-target")
        let c = try #require(m.target(named: "CKit"))
        #expect(c.publicHeadersPath == "include")
        #expect(c.hasCSettings)
        #expect(m.target(named: "SwiftSide")?.publicHeadersPath == nil)
    }

    @Test func resourcesAreRecorded() throws {
        let target = try #require(try parse("rejects/resources").target(named: "Assets"))
        #expect(target.hasResources)
        #expect(target.resources == [.process("Resources"), .copy("data.json")])
    }

    @Test func readsProcessAndCopyRules() throws {
        let m = try parseInline("""
        let package = Package(name: "Kit", targets: [
          .target(name: "Kit", resources: [.process("Resources"), .copy("data"), .process("Single.txt")]),
          .target(name: "Plain"),
        ])
        """)
        let kit = try #require(m.target(named: "Kit"))
        #expect(kit.resources == [.process("Resources"), .copy("data"), .process("Single.txt")])
        #expect(kit.hasResources)
        #expect(kit.settings.unsupported.isEmpty)
        #expect(m.target(named: "Plain")?.resources == [])
        #expect(m.target(named: "Plain")?.hasResources == false)
    }

    @Test func readsTheOtherRules() throws {
        let kit = try #require(try parseInline("""
        let package = Package(name: "Kit", targets: [.target(name: "Kit", resources: [.embedInCode("secret.txt"), .process("Strings", localization: .base), .process("a.txt", localization: .default)],
          swiftSettings: [.unsafeFlags(["-Xfrontend", "-warn-long-function-bodies=100", "-DX", "-O"]), .interoperabilityMode(.Cxx)])])
        """).target(named: "Kit"))
        #expect(kit.resources == [.embedInCode("secret.txt"), .localized("Strings", isBase: true), .localized("a.txt", isBase: false)])
        #expect(kit.settings.flags == [["-DX"], ["-cxx-interoperability-mode=default"]] && kit.settings.unsupported.isEmpty)
    }

    @Test(arguments: [#".unknownRule("x")"#])
    func unknownResourceRuleUnsupported(rule: String) throws {
        let m = try parseInline("""
        let package = Package(name: "Kit", targets: [.target(name: "Kit", resources: [\(rule)])])
        """)
        let reason = try #require(m.target(named: "Kit")?.settings.unsupported.first)
        #expect(reason.contains("risors"), "\(reason)")
    }

    @Test(arguments: [
        #"defaultLocalization: "fr","#, #"defaultLocalization: .init("fr"),"#, #"defaultLocalization: LanguageTag("fr"),"#,
    ])
    func readsDefaultLocalization(argument: String) throws {
        let m = try parseInline("""
        let package = Package(name: "Kit", \(argument) targets: [.target(name: "Kit")])
        """)
        #expect(m.defaultLocalization == "fr")
        #expect(try parseInline(#"let package = Package(name: "Kit", targets: [])"#).defaultLocalization == nil)
    }

    @Test func binaryMacroPluginSystemAndExecutableKinds() throws {
        let m = try parse("rejects/binary-macro-plugin")
        #expect(m.target(named: "Frame")?.kind == .binary && m.target(named: "Frame")?.binaryURL == "https://example.com/Frame.xcframework.zip" && m.target(named: "Frame")?.checksum == "abc")
        #expect(m.target(named: "LibMacros")?.kind == .macro)
        #expect(m.target(named: "CSqlite")?.kind == .systemLibrary)
        #expect(m.target(named: "Gen")?.kind == .plugin)
        #expect(m.target(named: "tool")?.kind == .executable)
        let flagged = try #require(m.target(named: "Flagged"))
        #expect(flagged.settings.unsupported.isEmpty && flagged.settings.flags == [["-cxx-interoperability-mode=default"]])
    }

    @Test func branchesAreReadAndShortRevisionsAndPathsAreNot() throws {
        let m = try parse("rejects/branch-dependency")
        let reasons = m.dependencies.map { dep -> String? in if case .unsupported(let why) = dep.requirement { why } else { nil } }
        #expect(m.dependencies[0].requirement == .versions(.reference("main")))
        #expect(reasons[1]?.contains("abbreviata") == true)
        #expect(reasons[2]?.contains("local") == true)
        #expect(reasons[3] == nil)
        #expect(m.dependencies[3].requirement == .versions(.upToNextMajor(from: v("1.0.0"))))
    }

    // MARK: Unreadable and too new

    @Test func brokenOrEndlessManifestsFailWithTheStandardMessage() throws {
        // Sul Mac `os(iOS)` è falso e le variabili d'ambiente non ci sono.
        #expect(try parse("rejects/hash-if").targets.map(\.name) == ["Kit"])
        #expect(try parse("rejects/computed").targets.map(\.name) == ["Env"])
        for body in ["let package = Package(name: \"K\", targets: #if", "let x = = 3", "struct A {", "while true {}\nlet package = Package(name: \"K\")", "func f() -> Int { f() }\nlet y = f()",
                     "var t = [\"a\"]\nfor _ in 0..<60 { t += t }\nlet package = Package(name: \"K\")", "fatalError(\"no\")"] {
            expectUnreadable("// swift-tools-version:5.9\nimport PackageDescription\n" + body)
        }
    }

    @Test func aToolsVersionAboveTheCompilerNeedsANewerSwift() throws {
        do { _ = try parse("rejects/too-new"); Issue.record("parsed") }
        catch let error as PackageManifestError {
            #expect(error == .needsNewerSwift(tools: "6.5"))
            #expect(error.message.contains("Swift più recente"))
        }
    }

    @Test func aMissingToolsVersionLineIsUnreadable() {
        expectUnreadable("import PackageDescription\nlet package = Package(name: \"X\")")
    }

    @Test func hashIfPicksTheBranchOfTheMac() throws {
        let base = "let package = Package(name: \"X\", targets: [.target(name: \"X\")])\n"
        func names(_ text: String) throws -> [String] { try parseInline(base + text).targets.map(\.name) }
        #expect(try names("#if os(iOS)\npackage.targets.append(.target(name: \"Y\"))\n#endif\n") == ["X"])
        #expect(try names("#if os(Linux)\npackage.targets.append(.target(name: \"Y\"))\n#else\npackage.targets.append(.target(name: \"Z\"))\n#endif\n") == ["X", "Z"])
        #expect(try names("#if canImport(Foundation) && !os(Windows)\npackage.targets.append(.target(name: \"Y\"))\n#endif\n") == ["X", "Y"])
        #expect(try names("#if compiler(<6.0)\n???\n#elseif compiler(>=6.2) && arch(arm64)\npackage.targets += [.target(name: \"Y\")]\n#else\n???\n#endif\n") == ["X", "Y"])
        // Con tools version 5 il manifest è nella modalità di Swift 5.
        #expect(try names("#if swift(>=6.0)\n???\n#endif\n") == ["X"])
        expectUnreadable("// swift-tools-version:5.9\n" + base + "#if os(macOS)\n")
    }

    @Test func trailingOSBlocksOfSeveralNonIOSPlatformsAreDropped() throws {
        let src = """
        // swift-tools-version:5.9
        import PackageDescription
        var package = Package(name: "X", products: [.library(name: "X", targets: ["X"])], targets: [.target(name: "X")])
        #if os(Linux) || os(Windows) || os(Android)
        package.targets.append(.target(name: "Linuxy"))
        #if os(Linux)
        package.targets.append(.target(name: "Nested"))
        #endif
        #endif
        """
        let m = try PackageManifest.parse(src)
        #expect(m.targets.map(\.name) == ["X"])
    }

    // MARK: Settings and language mode

    @Test func settingsAreFilteredForIOSDebug() throws {
        let m = try parse("rejects/settings-modes")
        let modes = try #require(m.target(named: "Modes"))
        let flags = modes.settings.flags
        #expect(flags.contains(["-DFEATURE"]) && flags.contains(["-DON_IOS_DEBUG"]))
        #expect(!flags.contains(["-DONLY_MAC"]) && !flags.contains(["-DONLY_RELEASE"]))
        #expect(flags.contains(["-enable-upcoming-feature", "ExistentialAny"]))
        #expect(flags.contains(["-enable-experimental-feature", "BuiltinModule"]))
        #expect(m.languageMode(for: modes) == 5)
    }

    @Test func packageLanguageModesPickTheHighestAndAConditionedDependencyDropsOut() throws {
        let m = try parse("rejects/settings-modes")
        let strict = try #require(m.target(named: "Strict"))
        #expect(m.languageMode(for: strict) == 6)
        #expect(strict.dependencies == [.target("Modes"), .product(name: "Algorithms", package: "swift-algorithms")])
    }

    @Test func languageModeFollowsTheToolsVersionWhenNothingElseSaysSo() throws {
        let body = "let package = Package(name: \"K\", products: [.library(name: \"K\", targets: [\"K\"])], targets: [.target(name: \"K\")])"
        let five = try parseInline(body, tools: "5.10")
        let six = try parseInline(body, tools: "6.1")
        #expect(five.languageMode(for: five.targets[0]) == 5)
        #expect(six.languageMode(for: six.targets[0]) == 6)
    }

    @Test func olderSwiftLanguageVersionsMapToFive() throws {
        let m = try parseInline("""
        let package = Package(name: "K", targets: [.target(name: "K", swiftSettings: [.swiftLanguageVersion(.v4_2)])],
                              swiftLanguageVersions: [.v4_2, .version("5")])
        """)
        #expect(m.languageMode(for: m.targets[0]) == 5)
    }

    // MARK: Lexing and requirement syntax

    @Test func commentsAndStringFormsAreLexed() throws {
        let m = try parseInline(#"""
        /* block /* nested */ still comment */
        // line comment with "quote and ( paren
        let raw = #"raw \(not interpolated) "quoted""#
        let multi = """
            has "quotes" and
            two lines
            """
        let package = Package(
            name: "Lexy",   // trailing comment
            products: [.library(name: "Lexy", targets: ["Lexy",]),],
            dependencies: [
                .package(url: "https://github.com/a/b.git", exact: "1.2.3"),
                .package(url: "https://github.com/a/c.git", "1.0.0"..<"2.0.0"),
                .package(url: "https://github.com/a/d.git", "1.0.0"..."1.5.0"),
                .package(url: "https://github.com/a/e.git", .upToNextMinor(from: "0.4.1")),
                .package(url: "https://github.com/a/f.git", .upToNextMajor(from: "2.0.0-beta.1")),
                .package(name: "Old", url: "https://github.com/a/g.git", from: "1.0.0"),
            ],
            targets: [.target(name: "Lexy", path: "Source/Lexy", sources: ["a.swift", "sub"], exclude: ["x.swift"])]
        )
        """#)
        #expect(m.name == "Lexy")
        let reqs = m.dependencies.map(\.requirement)
        #expect(reqs[0] == .versions(.exact(v("1.2.3"))))
        #expect(reqs[1] == .versions(.range(v("1.0.0"), upTo: v("2.0.0"), inclusive: false)))
        #expect(reqs[2] == .versions(.range(v("1.0.0"), upTo: v("1.5.0"), inclusive: true)))
        #expect(reqs[3] == .versions(.upToNextMinor(from: v("0.4.1"))))
        #expect(reqs[4] == .versions(.upToNextMajor(from: v("2.0.0-beta.1"))))
        #expect(reqs[5] == .versions(.upToNextMajor(from: v("1.0.0"))))
        let target = m.targets[0]
        #expect(target.path == "Source/Lexy" && target.sources == ["a.swift", "sub"] && target.exclude == ["x.swift"])
    }

    @Test func interpolationInAnUnreadFieldIsFineButInANameIsNot() throws {
        _ = try parseInline("""
        let v = "x"
        let package = Package(name: "K", targets: [.plugin(name: "P", capability: .command(intent: .custom(verb: "go", description: "run \\(v)")))])
        """)
        #expect(try parseInline("let v = \"x\"\nlet package = Package(name: \"K-\\(v + \"y\")\")").name == "K-xy")
        expectUnreadable("// swift-tools-version:5.9\nlet package = Package(name: \"K-\\(sconosciuto)\")")
    }

    @Test func closuresAndConcatenationsAreComputedAndUnknownNamesAreNot() throws {
        #expect(try parseInline("let package = Package(name: \"K\", targets: [\"a\", \"b\"].map { .target(name: $0) })").targets.map(\.name) == ["a", "b"])
        #expect(try parseInline("let package = Package(name: \"K\", targets: [.target(name: \"A\" + \"B\")])").targets.map(\.name) == ["AB"])
        expectUnreadable("// swift-tools-version:5.9\nlet package = Package(name: \"K\", targets: makeTargets())")
    }

    /// Le forme che usano swift-crypto, Firebase, grpc-swift, Facebook e swift-testing.
    @Test func runsTheStatementsOfRealManifests() throws {
        let m = try parseInline("""
        import class Foundation.ProcessInfo
        let development = false
        let settings: [SwiftSetting]
        let needs: [Target.Dependency]
        if development || ProcessInfo.processInfo.environment["X"] != nil {
            settings = []; needs = ["C"]
        } else {
            let others: [Platform] = [Platform.linux, .android]
            settings = [.define("SPM"), .define("FORZA", .when(platforms: others))]
            needs = [.target(name: "C", condition: .when(platforms: others)), .grpc]
        }
        func scegli(_ vero: Bool) -> Package.Dependency {
            let info: (url: String, range: Range<Version>)
            if vero { info = ("https://github.com/x/vero.git", "1.0.0" ..< "2.0.0") } else { info = ("https://github.com/x/altro.git", "1.2025051202.0" ..< "1.2025051300.0") }
            return .package(url: info.url, info.range)
        }
        let package = Package(name: "K", products: [.grpc], dependencies: [scegli(development)], targets: [.grpc, .target(name: "C"), .testTarget(name: "T")] + { var t: [Target] = []; t.append(.extra); return t }())
        extension Target.Dependency { static var grpc: Self { .product(name: "GRPC", package: "altro") } }
        extension Product { static let grpc = library(name: .grpc, targets: [.grpc, .Prefisso.nome]) }
        extension Target {
            static var grpc: Target { .target(name: .grpc, dependencies: needs, swiftSettings: settings) }
            static let extra = target(name: .Prefisso.nome)
        }
        extension String { static let grpc = "GRPC"; enum Prefisso { static let nome = "Extra" } }
        for target in package.targets {
            switch target.type {
            case .regular, .executable:
                var all = target.swiftSettings ?? []
                all.append(.enableUpcomingFeature("MemberImportVisibility"))
                target.swiftSettings = all
            case .test, .macro: ()
            @unknown default: break
            }
        }
        if ProcessInfo.processInfo.environment["LOCALE"] == nil { package.dependencies += [.package(url: "https://github.com/x/due", exact: Version(1, 2, 3))] }
        """)
        #expect(m.products == [.init(name: "GRPC", kind: .library, targets: ["GRPC", "Extra"])])
        #expect(m.dependencies.map(\.url) == ["https://github.com/x/altro.git", "https://github.com/x/due"])
        #expect(m.dependencies.last?.requirement == .versions(.exact(v("1.2.3"))))
        #expect(m.targets.map(\.name) == ["GRPC", "C", "T", "Extra"])
        let main = try #require(m.target(named: "GRPC"))
        #expect(main.dependencies == [.product(name: "GRPC", package: "altro")])
        #expect(main.settings.flags == [["-DSPM"], ["-enable-upcoming-feature", "MemberImportVisibility"]])
        #expect(m.target(named: "T")?.settings.flags == [])
    }

    /// Realm chiede a git il ramo in cui si trova, e fa senza se non può.
    @Test func startingAProgramFailsWhereTheManifestCanCatchIt() throws {
        let m = try parseInline("""
        import Foundation
        func run() -> String {
            let task = Process()
            let pipe = Pipe()
            task.launchPath = "/usr/bin/git"
            task.arguments = ["branch"]
            task.standardOutput = pipe
            do { try task.run() } catch { return "senza" }
            return "con"
        }
        let package = Package(name: run())
        """)
        #expect(m.name == "senza")
    }

    /// `name:` è il nome con cui i target indicano la dipendenza, qualunque sia l'indirizzo.
    @Test func dependenciesAreFoundByTheirDeclaredName() throws {
        let m = try parseInline("""
        let package = Package(name: "K", dependencies: [.package(name: "AppAuth", url: "https://github.com/openid/AppAuth-iOS.git", from: "1.0.0"), .package(url: "https://github.com/x/Due.git", from: "1.0.0")],
                              targets: [.target(name: "K", dependencies: [.product(name: "AppAuthCore", package: "AppAuth")])])
        """)
        #expect(m.dependency(for: .init(product: "AppAuthCore", package: "AppAuth"))?.url.hasSuffix("AppAuth-iOS.git") == true)
        #expect(m.dependency(for: .init(product: "X", package: "AppAuth-iOS"))?.name == "AppAuth" && m.dependency(for: .init(product: "Due", package: nil))?.name == nil)
    }

    @Test func conditionsFollowTheConfigurationAndTheDefaultTraits() throws {
        let source = """
        // swift-tools-version:6.1
        let package = Package(name: "K", traits: [.default(enabledTraits: ["A"]), .trait(name: "A", enabledTraits: ["B"]), "B", "C"], targets: [.target(name: "K", swiftSettings: [
            .define("SVILUPPO", .when(configuration: .debug)), .define("RILASCIO", .when(configuration: .release)),
            .define("CON_B", .when(traits: ["B"])), .define("CON_C", .when(traits: ["C"]))])])
        """
        var host = ManifestHost()
        #expect(try PackageManifest.parse(source, host: host).targets[0].settings.flags == [["-DSVILUPPO"], ["-DCON_B"], ["-DA"], ["-DB"]])
        host.configuration = "release"
        #expect(try PackageManifest.parse(source, host: host).targets[0].settings.flags == [["-DRILASCIO"], ["-DCON_B"], ["-DA"], ["-DB"]])
    }

    /// Un manifest può chiedere solo dei file del proprio pacchetto.
    @Test func filesAreVisibleOnlyInsideThePackage() throws {
        let temp = try TempProject(["Kit/extra.txt": "x", "fuori.txt": "x"])
        var host = ManifestHost()
        host.directory = temp.root.appendingPathComponent("Kit")
        let m = try PackageManifest.parse("""
        // swift-tools-version:5.9
        import Foundation
        let here = Context.packageDirectory, manager = FileManager.default
        let names = ["extra.txt", "manca.txt", "../fuori.txt", "/etc/passwd"].filter { manager.fileExists(atPath: $0.hasPrefix("/") ? $0 : here + "/" + $0) }
        let vicino = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("extra.txt").path
        let testo = try? String(contentsOfFile: "/etc/passwd")
        let package = Package(name: manager.fileExists(atPath: vicino) && testo == nil ? "ok" : "no", targets: names.map { .target(name: $0) })
        """, host: host)
        #expect(m.name == "ok" && m.targets.map(\.name) == ["extra.txt"])
    }

    @Test func aPackageWithoutAPackageValueIsUnreadable() {
        expectUnreadable("// swift-tools-version:5.9\nimport PackageDescription\nlet x = 1")
    }

    // MARK: Helpers on the model

    @Test func moduleNamesFollowC99Rules() {
        #expect(PackageManifest.moduleName(for: "swift-numerics") == "swift_numerics")
        #expect(PackageManifest.moduleName(for: "2D Kit") == "_2D_Kit")
        #expect(PackageManifest.moduleName(for: "Plain") == "Plain")
    }

    @Test func manifestSelectionFollowsSwiftPM() {
        /// File con la versione degli strumenti che dichiarano.
        func select(_ files: [String: String]) -> String? { ManifestSelector.select(from: files.keys.sorted()) { files[$0].map { "// swift-tools-version:\($0)" } } }
        #expect(select(["Package.swift": "5.5", "Package@swift-5.9.swift": "5.9", "Package@swift-6.5.swift": "6.5"]) == "Package@swift-5.9.swift")
        #expect(select(["Package.swift": "5.0", "Package@swift-5.9.swift": "5.9", "Package@swift-6.0.swift": "6.0", "Package@swift-4.2.swift": "4.2"]) == "Package@swift-6.0.swift")
        // swift-nio-ssh: i file per i compilatori vecchi non vincono su quello principale, più nuovo.
        #expect(select(["Package.swift": "5.9", "Package@swift-5.4.swift": "5.4", "Package@swift-5.5.swift": "5.5"]) == "Package.swift")
        #expect(select(["Package.swift": "5.9", "Package@swift-5.5.swift": "5.9"]) == "Package.swift")
        // Quello per questo compilatore vale comunque, e se il principale è troppo nuovo resta l'altro.
        #expect(select(["Package.swift": "6.2", "Package@swift-6.4.swift": "5.0"]) == "Package@swift-6.4.swift")
        #expect(select(["Package.swift": "6.2", "Package@swift-6.swift": "5.0"]) == "Package@swift-6.swift")
        #expect(select(["Package.swift": "7.0", "Package@swift-6.1.swift": "6.1"]) == "Package@swift-6.1.swift")
        #expect(select(["Package.swift": "5.0", "Package@swift-6.5.swift": "6.5"]) == "Package.swift")
        #expect(select(["Package@swift-5.swift": "5.0", "README.md": ""]) == "Package@swift-5.swift")
        #expect(select(["README.md": ""]) == nil)
    }

    // MARK: Hostile input

    @Test func deeplyNestedBracketsAndParenthesesAreUnreadableNotACrash() {
        let depth = 5_000
        let brackets = String(repeating: "[", count: depth) + String(repeating: "]", count: depth)
        let parens = String(repeating: "(", count: depth) + "1" + String(repeating: ")", count: depth)
        let calls = String(repeating: ".c(", count: depth) + String(repeating: ")", count: depth)
        for body in [brackets, parens, calls] {
            expectUnreadable("// swift-tools-version:5.9\nimport PackageDescription\nlet package = Package(name: \(body))")
        }
    }

    @Test func reasonableNestingStillParses() throws {
        let nested = String(repeating: "[", count: 20) + String(repeating: "]", count: 20)
        _ = try parseInline("let x = \(nested)\nlet package = Package(name: \"K\", targets: [])")
    }

    @Test func anOversizedManifestIsRefusedBeforeItIsLexed() {
        let filler = String(repeating: "// padding\n", count: 100_000)
        #expect(filler.utf8.count > 1 << 20)
        expectUnreadable("// swift-tools-version:5.9\nimport PackageDescription\n\(filler)let package = Package(name: \"K\")")
    }

    // MARK: Manifest veri

    /// Legge tutti i manifest di una cartella (`ONDEVICE_MANIFESTS`) e scrive accanto che cosa ne ricava: serve a provarne molti in un colpo solo.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ONDEVICE_MANIFESTS"] != nil)) func readsAFolderOfManifests() throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["ONDEVICE_MANIFESTS"]!)
        var failures: [String] = []
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() where name.hasSuffix(".swift") {
            let source = try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
            do {
                let m = try PackageManifest.parse(source)
                var out = "pacchetto \(m.name) \(m.toolsVersion) lingua \(m.languageMode ?? 0) c \(m.cStandard ?? "-") c++ \(m.cxxStandard ?? "-")\n"
                for item in m.products { out += "prodotto \(item.kind) \(item.name) \(item.targets)\n" }
                for item in m.dependencies { out += "dipendenza \(item.url) \(item.requirement)\n" }
                for item in m.targets { out += "target \(item.kind) \(item.name) \(item.path ?? "-") usa \(item.dependencies) esclude \(item.exclude) sorgenti \(item.sources ?? []) risorse \(item.resources) swift \(item.settings) clang \(item.clang) linker \(item.linker) plugin \(item.plugins) \(item.binaryURL ?? "")\n" }
                try out.write(to: folder.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
            } catch { failures.append("\(name): \(OnDeviceError.describe(error))") }
        }
        for failure in failures { print("NON LETTO \(failure)") }
        #expect(failures.isEmpty)
    }
}
