// SPDX-License-Identifier: Apache-2.0
// Derivato dai test di AgentKit (Blackpaw Studio), vedi NOTICE.

import Foundation
import Testing
@testable import OnDeviceKit

private func manifest(_ body: String) throws -> PackageManifest {
    try PackageManifest.parse("// swift-tools-version:5.9\nimport PackageDescription\n\(body)")
}

private func validate(_ body: String, files: [String: String], products: [String]) throws -> ValidatedClosure {
    let tree = try makePackageTree(files)
    return try TargetValidator.validate(manifest: manifest(body), root: tree, products: products)
}

private func rejection(_ body: String, files: [String: String], products: [String], sourceLocation: SourceLocation = #_sourceLocation) -> TargetRejection? {
    do { _ = try validate(body, files: files, products: products); Issue.record("accepted", sourceLocation: sourceLocation); return nil }
    catch let error as TargetRejection { return error }
    catch { Issue.record("unexpected \(error)", sourceLocation: sourceLocation); return nil }
}

private let swiftFile = "public let x = 1\n"

@Suite struct TargetValidatorTests {
    @Test func acceptsAPureSwiftLibraryAndListsItsSources() throws {
        let closure = try validate(
            #"let package = Package(name: "K", products: [.library(name: "K", targets: ["K"])], targets: [.target(name: "K")])"#,
            files: ["Sources/K/B.swift": swiftFile, "Sources/K/A.swift": swiftFile, "Sources/K/sub/C.swift": swiftFile,
                    "Sources/K/K.docc/Intro.md": "doc"],
            products: ["K"])
        #expect(closure.targets.map(\.target.name) == ["K"])
        #expect(closure.targets[0].kind == .swift)
        #expect(closure.targets[0].sourceFiles.map(\.lastPathComponent) == ["A.swift", "B.swift", "C.swift"])
    }

    @Test func onlyTheClosureOfTheRequestedProductIsValidated() throws {
        // `Used` is fine; `Unused` has C code, an executable and a macro exist too: none of them is reachable.
        let closure = try validate("""
        let package = Package(name: "K", products: [.library(name: "Used", targets: ["Used"]), .library(name: "Unused", targets: ["Unused"])],
          targets: [.target(name: "Used", dependencies: ["Shared"]), .target(name: "Shared"), .target(name: "Unused", publicHeadersPath: "include"),
                    .executableTarget(name: "tool"), .macro(name: "M"), .testTarget(name: "KTests")])
        """, files: ["Sources/Used/U.swift": swiftFile, "Sources/Shared/S.swift": swiftFile, "Sources/Unused/u.c": "int x;"], products: ["Used"])
        #expect(closure.targets.map(\.target.name) == ["Shared", "Used"], "dependencies first")
    }

    @Test func aDependencyChainIsOrderedDependenciesFirst() throws {
        let closure = try validate("""
        let package = Package(name: "K", products: [.library(name: "A", targets: ["A"])],
          targets: [.target(name: "A", dependencies: ["B", .target(name: "C")]), .target(name: "B", dependencies: ["C"]), .target(name: "C")])
        """, files: ["Sources/A/a.swift": swiftFile, "Sources/B/b.swift": swiftFile, "Sources/C/c.swift": swiftFile], products: ["A"])
        #expect(closure.targets.map(\.target.name) == ["C", "B", "A"])
    }

    @Test func aCycleIsRejected() {
        let r = rejection("""
        let package = Package(name: "K", products: [.library(name: "A", targets: ["A"])],
          targets: [.target(name: "A", dependencies: ["B"]), .target(name: "B", dependencies: ["A"])])
        """, files: ["Sources/A/a.swift": swiftFile, "Sources/B/b.swift": swiftFile], products: ["A"])
        #expect(r?.reason.contains("circolare") == true)
    }

    @Test func externalProductsAreReportedForTheResolver() throws {
        let closure = try validate("""
        let package = Package(name: "K", products: [.library(name: "K", targets: ["K"])],
          dependencies: [.package(url: "https://github.com/apple/swift-numerics.git", from: "1.0.0")],
          targets: [.target(name: "K", dependencies: [.product(name: "RealModule", package: "swift-numerics"), "Other"])])
        """, files: ["Sources/K/k.swift": swiftFile], products: ["K"])
        #expect(closure.external == [.init(product: "RealModule", package: "swift-numerics"), .init(product: "Other", package: nil)])
    }

    @Test func aByNameDependencyOnALocalTargetIsLocal() throws {
        let closure = try validate("""
        let package = Package(name: "K", products: [.library(name: "K", targets: ["K"])], targets: [.target(name: "K", dependencies: ["Local"]), .target(name: "Local")])
        """, files: ["Sources/K/k.swift": swiftFile, "Sources/Local/l.swift": swiftFile], products: ["K"])
        #expect(closure.external.isEmpty)
        #expect(closure.targets.count == 2)
    }

    @Test func rejectsEachUnbuildableTargetKindWithItsName() {
        let cases: [(String, String)] = [
            (#".executableTarget(name: "T")"#, "eseguibile"),
            (#".plugin(name: "T", capability: .buildTool())"#, "plugin"),
            (#".systemLibrary(name: "T")"#, "sistema"),
        ]
        for (target, word) in cases {
            let r = rejection("let package = Package(name: \"K\", products: [.library(name: \"T\", targets: [\"T\"])], targets: [\(target)])",
                              files: ["Sources/T/t.swift": swiftFile], products: ["T"])
            #expect(r?.target == "T")
            #expect(r?.reason.lowercased().contains(word) == true, "\(word): \(r?.reason ?? "")")
        }
    }

    @Test func rejectsStoryboardsEvenWithoutARule() {
        for file in ["Main.storyboard", "V.xib"] {
            let implicit = rejection(#"let package = Package(name: "K", products: [.library(name: "K", targets: ["K"])], targets: [.target(name: "K")])"#,
                                     files: ["Sources/K/k.swift": swiftFile, "Sources/K/\(file)": "x"], products: ["K"])
            #expect(implicit?.reason.contains("storyboard") == true, "\(file)")
        }
    }

    @Test func anExcludedResourceFileIsFine() throws {
        _ = try validate(#"let package = Package(name: "K", products: [.library(name: "K", targets: ["K"])], targets: [.target(name: "K", exclude: ["Preview.xcassets"])])"#,
                         files: ["Sources/K/k.swift": swiftFile, "Sources/K/Preview.xcassets/Contents.json": "{}"], products: ["K"])
    }

    @Test func rejectsSwiftAndNativeCodeInOneTarget() throws {
        let text = #"let package = Package(name: "K", products: [.library(name: "K", targets: ["K"])], targets: [.target(name: "K")])"#
        for file in ["x.c", "x.m", "x.mm", "x.cpp", "x.cc"] {
            let r = rejection(text, files: ["Sources/K/k.swift": swiftFile, "Sources/K/\(file)": "int f(void) { return 1; }"], products: ["K"])
            #expect(r?.reason.contains("C, C++ o Objective-C") == true, "\(file)")
        }
        // Gli header senza sorgenti non cambiano nulla.
        #expect(try validate(text, files: ["Sources/K/k.swift": swiftFile, "Sources/K/include/k.h": "x"], products: ["K"]).targets.map(\.kind) == [.swift])
    }

    @Test func aHeaderOnlyCShimIsAccepted() throws {
        let closure = try validate("""
        let package = Package(name: "N", products: [.library(name: "Real", targets: ["Real"])],
          targets: [.target(name: "Real", dependencies: ["_Shims"]), .target(name: "_Shims")])
        """, files: [
            "Sources/Real/r.swift": swiftFile,
            "Sources/_Shims/_Shims.c": "// only here to build the module\n/* block */\n#include \"_Shims.h\"\n",
            "Sources/_Shims/include/_Shims.h": "static inline int f(void) { return 1; }",
            "Sources/_Shims/include/module.modulemap": "module _Shims { header \"_Shims.h\" }",
        ], products: ["Real"])
        #expect(closure.targets.map(\.target.name) == ["_Shims", "Real"])
        let shim = closure.targets[0]
        #expect(shim.kind == .headerOnlyC)
        #expect(shim.headers == ["_Shims.h"])
        #expect(shim.includeDirectory?.lastPathComponent == "include")
    }

    @Test(arguments: ["../..", "..", ".", "a/b", "a\\b", "x\u{0}y", "x\ny"])
    func aTargetNameThatCouldLeaveTheSourceFolderIsRejected(name: String) throws {
        let literal = name.unicodeScalars.map { $0.value < 0x20 || $0 == "\\" || $0 == "\"" ? String(format: "\\u{%x}", $0.value) : String($0) }.joined()
        let manifestText = "let package = Package(name: \"K\", products: [.library(name: \"K\", targets: [\"\(literal)\"])], targets: [.target(name: \"\(literal)\")])"
        // A decoy that a traversing name would otherwise reach: `Sources/../..` is the package's parent.
        let tree = try makePackageTree(["Sources/K/k.swift": swiftFile])
        let outside = tree.deletingLastPathComponent().appendingPathComponent("outside-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outside) }
        try "public let leaked = 1\n".write(to: outside.appendingPathComponent("leak.swift"), atomically: true, encoding: .utf8)
        do {
            let m = try manifest(manifestText)
            _ = try TargetValidator.validate(manifest: m, root: tree, products: ["K"])
            Issue.record("accepted \(name.debugDescription)")
        } catch is TargetRejection {
        } catch is PackageManifestError {
            // refusing at parse time is also a rejection
        }
    }

    @Test(arguments: [
        "include/a\" header \"/private/x.h",
        "include/a\nheader \"/private/x.h",
        "include/a\\b.h",
        "include/a b.h",
        "include/umbrella.h\" umbrella \"/etc",
    ])
    func aHeaderNameNeverReachesTheModuleMapUnchecked(header: String) throws {
        let tree = try makePackageTree(["Sources/S/s.c": "#include \"s.h\"\n"])
        let directory = tree.appendingPathComponent("Sources/S")
        let url = directory.appendingPathComponent(header)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "x".write(to: url, atomically: true, encoding: .utf8)
        let m = try manifest(#"let package = Package(name: "N", products: [.library(name: "S", targets: ["S"])], targets: [.target(name: "S")])"#)
        do {
            let target = try #require(try TargetValidator.validate(manifest: m, root: tree, products: ["S"]).targets.first)
            // Un nome che non finisce in `.h` non è un header: il target si compila, e la mappa non lo cita.
            #expect(target.kind == .clang && target.moduleMap?.contains("/etc") == false)
        } catch is TargetRejection {}
    }

    @Test func headerPathsWithDotDotOrEmptyComponentsAreUnsafe() {
        for path in ["../x.h", "a/../x.h", "a//x.h", "/x.h", "./x.h", "", "a/"] { #expect(!TargetValidator.isSafeHeaderPath(path), "\(path)") }
        for path in ["x.h", "a/b.h", "a-b_c+d.v2.h"] { #expect(TargetValidator.isSafeHeaderPath(path), "\(path)") }
    }

    @Test func aShimWithNestedAndPunctuatedHeaderNamesIsStillAccepted() throws {
        let closure = try validate(#"let package = Package(name: "N", products: [.library(name: "S", targets: ["S"])], targets: [.target(name: "S")])"#,
                                   files: ["Sources/S/s.c": "#include \"s.h\"\n", "Sources/S/include/s.h": "x", "Sources/S/include/sub/a-b_c+d.v2.h": "y"],
                                   products: ["S"])
        #expect(closure.targets[0].headers == ["s.h", "sub/a-b_c+d.v2.h"])
    }

    @Test func realCIsCompiled() throws {
        let manifest = #"let package = Package(name: "N", products: [.library(name: "S", targets: ["S"])], targets: [.target(name: "S")])"#
        let withCode = try validate(manifest, files: ["Sources/S/s.c": "#include \"s.h\"\nint g(void) { return 2; }", "Sources/S/include/s.h": "int g(void);"], products: ["S"]).targets[0]
        #expect(withCode.kind == .clang && withCode.sourceFiles.map(\.lastPathComponent) == ["s.c"] && withCode.moduleMap?.contains("umbrella \"") == true)
        #expect(withCode.inputs.map(\.lastPathComponent) == ["s.h", "s.c"])
        let withSettings = try validate(#"let package = Package(name: "N", products: [.library(name: "S", targets: ["S"])], targets: [.target(name: "S", cSettings: [.define("X")])])"#,
                                        files: ["Sources/S/s.c": "#include \"s.h\"", "Sources/S/include/S.h": "x"], products: ["S"]).targets[0]
        #expect(withSettings.clang.c == ["-DX=1"] && withSettings.moduleMap?.contains("umbrella header") == true)
        let own = try validate(manifest, files: ["Sources/S/s.m": "x", "Sources/S/include/s.h": "x", "Sources/S/include/module.modulemap": "module S {}"], products: ["S"]).targets[0]
        #expect(own.moduleMap == nil && own.kind == .clang)
        let mixed = rejection(manifest, files: ["Sources/S/s.c": "#include \"s.h\"", "Sources/S/include/s.h": "x", "Sources/S/s.swift": swiftFile], products: ["S"])
        #expect(mixed?.reason.contains("C, C++ o Objective-C") == true)
        let system = try validate(#"let package = Package(name: "N", products: [.library(name: "S", targets: ["S"])], targets: [.systemLibrary(name: "S")])"#,
                                  files: ["Sources/S/module.modulemap": "module S [system] { header \"s.h\" link \"z\" }", "Sources/S/s.h": "x"], products: ["S"]).targets[0]
        #expect(system.kind == .clang && system.sourceFiles.isEmpty && system.moduleMap == nil)
    }

    /// SwiftLint controlla lo stile: senza, l'app è la stessa. Un plugin che crea codice invece serve.
    @Test func stylePluginsAreSkipped() {
        #expect(BuildPlugins.onlyChecks("SwiftLintBuildToolPlugin") && BuildPlugins.onlyChecks("plugin:SwiftLint") && BuildPlugins.onlyChecks("swift-format"))
        #expect(!BuildPlugins.onlyChecks("SwiftGenPlugin") && !BuildPlugins.onlyChecks("OpenAPIGenerator") && !BuildPlugins.onlyChecks("plugin"))
    }

    @Test func packageWithOnlyStylePluginsBuilds() throws {
        let text = #"let package = Package(name: "K", products: [.library(name: "K", targets: ["K"])], targets: [.target(name: "K", plugins: [.plugin(name: "SwiftLintBuildToolPlugin", package: "SwiftLintPlugins")]), .target(name: "G", plugins: [.plugin(name: "SwiftGenPlugin", package: "SwiftGenPlugin")])])"#
        let manifest = try ManifestInterpreter(source: "// swift-tools-version: 5.9\nimport PackageDescription\n" + text).manifest()
        #expect(manifest.target(named: "K")?.usesPlugins == false && manifest.target(named: "G")?.usesPlugins == true)
    }

    @Test func rejectsUnsafeFlags() {
        let unsafe = rejection(#"let package = Package(name: "K", products: [.library(name: "K", targets: ["K"])], targets: [.target(name: "K", swiftSettings: [.unsafeFlags(["-O", "-load-pass-plugin=x"])])])"#,
                               files: ["Sources/K/k.swift": swiftFile], products: ["K"])
        #expect(unsafe?.reason.contains("unsafeFlags con -load-pass-plugin=x") == true)
    }

    /// swift-log, Vapor e gRPC le usano.
    @Test func acceptsHarmlessUnsafeFlags() {
        let (options, unknown) = SwiftModuleOptions.other(["-Xfrontend", "-require-explicit-sendable", "-Xcc", "-DX=1", "-Xcc", "-I/etc", "-Xfrontend", "-warn-concurrency", "-Xllvm", "-x", "-enable-library-evolution", "-o"])
        #expect(options.flags == ["-require-explicit-sendable", "-Xcc", "-DX=1"] && unknown == ["-I/etc", "-o"])
    }

    @Test func recognisesFilesWithNothingButIncludes() {
        for good in ["", "\n \n", "#include \"a.h\"", "// x\r\n#  include <a/b.h> // y\r\n", "/* a\n b */ #include \"a//b.h\" /* c */\n\n"] { #expect(TargetValidator.onlyIncludes(good), "\(good)") }
        for bad in ["int a;", "#include \"a.h\"\nint a;", "#define X", "#include A", "#include \"a.h", "/* mai chiuso", "#include <a.h> int b;"] { #expect(!TargetValidator.onlyIncludes(bad), "\(bad)") }
        // Un file grande pieno di commenti non deve costare più della sua lettura.
        let clock = ContinuousClock(), big = String(repeating: "/* tabella */ // è\n", count: 60_000)
        var found = false
        let time = clock.measure { found = TargetValidator.onlyIncludes(big) }
        #expect(found && time < .seconds(3))
    }

    /// RevenueCat indica così una risorsa che sta nella cartella del target.
    @Test func resourcePathsMayLeaveAndComeBack() throws {
        func text(_ path: String) -> String { #"let package = Package(name: "K", products: [.library(name: "K", targets: ["K"])], targets: [.target(name: "K", path: "Sources", resources: [.copy("\#(path)")])])"# }
        let files = ["Sources/k.swift": swiftFile, "Sources/a.json": "{}", "dati/b.json": "{}"]
        #expect(try validate(text("../Sources/a.json"), files: files, products: ["K"]).targets[0].resources.map(\.destination) == ["a.json"])
        #expect(try validate(text("../dati/b.json"), files: files, products: ["K"]).targets[0].resources.map(\.destination) == ["b.json"])
        for bad in ["../Sources", "../../../../../../../../../../etc/passwd"] { #expect(rejection(text(bad), files: files, products: ["K"]) != nil, "\(bad)") }
    }

    @Test func aTargetWithNoSwiftFilesIsRejected() {
        let r = rejection(#"let package = Package(name: "K", products: [.library(name: "K", targets: ["K"])], targets: [.target(name: "K")])"#,
                          files: ["Sources/K/README.md": "x"], products: ["K"])
        #expect(r?.reason.contains("non contiene codice da compilare") == true)
    }

    @Test func customPathSourcesAndExcludeAreHonoured() throws {
        let closure = try validate(#"let package = Package(name: "K", products: [.library(name: "K", targets: ["K"])], targets: [.target(name: "K", path: "Lib/Core", exclude: ["Skip.swift", "gen"], sources: ["A.swift", "inner"])])"#,
                                   files: ["Lib/Core/A.swift": swiftFile, "Lib/Core/Skip.swift": swiftFile, "Lib/Core/B.swift": swiftFile,
                                           "Lib/Core/inner/C.swift": swiftFile, "Lib/Core/gen/D.swift": swiftFile], products: ["K"])
        #expect(closure.targets[0].sourceFiles.map(\.lastPathComponent) == ["A.swift", "C.swift"])
    }

    @Test func theConventionalSourceFolderNamesAreSearched() throws {
        for folder in ["Sources", "Source", "src", "srcs"] {
            let closure = try validate(#"let package = Package(name: "K", products: [.library(name: "K", targets: ["K"])], targets: [.target(name: "K")])"#,
                                       files: ["\(folder)/K/k.swift": swiftFile], products: ["K"])
            #expect(closure.targets[0].sourceFiles.count == 1, "\(folder)")
        }
    }

    @Test func asDeclaredPathCannotEscapeThePackage() {
        let r = rejection(#"let package = Package(name: "K", products: [.library(name: "K", targets: ["K"])], targets: [.target(name: "K", path: "../outside")])"#,
                          files: ["Sources/K/k.swift": swiftFile], products: ["K"])
        #expect(r?.reason.contains("percorso") == true)
    }

    @Test func aRequestedProductThatIsNotALibraryOrIsMissingFails() {
        let m = #"let package = Package(name: "K", products: [.library(name: "K", targets: ["K"]), .executable(name: "tool", targets: ["K"])], targets: [.target(name: "K")])"#
        #expect(rejection(m, files: ["Sources/K/k.swift": swiftFile], products: ["Nope"])?.reason.contains("non ha una libreria") == true)
        #expect(rejection(m, files: ["Sources/K/k.swift": swiftFile], products: ["tool"])?.reason.contains("non ha una libreria") == true)
    }

    @Test func rejectionMessagesNameTheTarget() {
        let r = TargetRejection(target: "CKit", reason: "it has C code")
        #expect(r.message == "CKit non si può compilare: it has C code.")
    }
}


private func resourceClosure(_ rules: String, files: [String: String], limits: PackageLimits = .standard,
                             prepare: (URL) throws -> Void = { _ in }) throws -> ValidatedClosure {
    let tree = try makePackageTree(files.merging(["Sources/K/k.swift": swiftFile]) { first, _ in first })
    try prepare(tree)
    let manifest = try PackageManifest.parse("""
    // swift-tools-version:5.9
    import PackageDescription
    let package = Package(name: "K", products: [.library(name: "K", targets: ["K"])], targets: [.target(name: "K", resources: [\(rules)])])
    """)
    return try TargetValidator.validate(manifest: manifest, root: tree, products: ["K"], limits: limits)
}

private func resourceRejection(_ rules: String, files: [String: String], limits: PackageLimits = .standard,
                               prepare: (URL) throws -> Void = { _ in }, sourceLocation: SourceLocation = #_sourceLocation) -> TargetRejection? {
    do { _ = try resourceClosure(rules, files: files, limits: limits, prepare: prepare); Issue.record("accepted", sourceLocation: sourceLocation); return nil }
    catch let error as TargetRejection { return error }
    catch { Issue.record("unexpected \(error)", sourceLocation: sourceLocation); return nil }
}

private func destinations(_ closure: ValidatedClosure) -> [String] { closure.targets[0].resources.map(\.destination).sorted() }

@Suite struct TargetResourceTests {
    @Test func processResourcesAccepted() throws {
        let closure = try resourceClosure(#".process("Resources")"#, files: [
            "Sources/K/Resources/greeting.txt": "hi", "Sources/K/Resources/sub/data.json": "{}",
            "Sources/K/Resources/fr.lproj/Localizable.strings": "\"a\" = \"b\";",
        ])
        #expect(destinations(closure) == ["data.json", "fr.lproj/Localizable.strings", "greeting.txt"], ".process flattens, but keeps the lproj folder")
        let resources = closure.targets[0].resources
        #expect(resources.allSatisfy { !$0.isCopy })
        #expect(resources.allSatisfy { FileManager.default.fileExists(atPath: $0.source.path) })
    }

    @Test func copyKeepsDirectory() throws {
        let closure = try resourceClosure(#".copy("Data"), .copy("one.json")"#, files: [
            "Sources/K/Data/a.json": "{}", "Sources/K/Data/sub/b.json": "{}", "Sources/K/one.json": "{}",
        ])
        #expect(destinations(closure) == ["Data/a.json", "Data/sub/b.json", "one.json"])
        #expect(closure.targets[0].resources.allSatisfy { $0.isCopy })
    }

    @Test func aNestedCopyPathKeepsItsLastComponent() throws {
        let closure = try resourceClosure(#".copy("Static/Decks")"#, files: ["Sources/K/Static/Decks/a.json": "{}"])
        #expect(destinations(closure) == ["Decks/a.json"])
    }

    @Test func lprojAccepted() throws {
        // Anything goes inside a language folder, as it does for SwiftPM; a stray type outside one doesn't.
        let closure = try resourceClosure(#".process("Resources")"#, files: [
            "Sources/K/Resources/en.lproj/Page.html": "<p>", "Sources/K/Resources/fr.lproj/Nested/Deep.html": "<p>",
        ])
        #expect(destinations(closure) == ["en.lproj/Page.html", "fr.lproj/Deep.html"])
    }

    @Test func storyboardsRejected() {
        for file in ["Main.storyboard", "V.xib"] {
            let r = resourceRejection(#".process("Resources")"#, files: ["Sources/K/Resources/\(file)": "x"])
            #expect(r?.reason.contains("storyboard o xib") == true, "\(file): \(r?.reason ?? "")")
        }
    }

    @Test func anyFileCanBeAResource() throws {
        let closure = try resourceClosure(#".copy("Data"), .embedInCode("chiave.pem"), .process("T", localization: .base)"#, files: [
            "Sources/K/Data/ok.json": "{}", "Sources/K/Data/tool.sh": "#!/bin/sh", "Sources/K/Data/Modello.swift": "non è codice", "Sources/K/chiave.pem": "abc", "Sources/K/T/a.txt": "", "Sources/K/T/it.lproj/a.txt": ""])
        let found = closure.targets[0].resources
        #expect(found.filter { !$0.isEmbedded }.map(\.destination) == ["Base.lproj/a.txt", "Data/Modello.swift", "Data/ok.json", "Data/tool.sh", "it.lproj/a.txt"])
        #expect(found.filter(\.isEmbedded).map(\.source.lastPathComponent) == ["chiave.pem"] && !closure.targets[0].sourceFiles.contains { $0.lastPathComponent == "Modello.swift" })
        #expect(try ResourceAccessor.embedded(found.filter(\.isEmbedded).map(\.source)) == "struct PackageResources {\nstatic let chiave_pem: [UInt8] = [97,98,99]\n}\n")
        #expect(resourceRejection(#".process("R", localization: .default)"#, files: ["Sources/K/R/a.txt": ""])?.reason.contains("defaultLocalization") == true)
        #expect(resourceRejection(#".process("R")"#, files: ["Sources/K/R/extra.swift": swiftFile]) != nil, "Swift files aren't resources")
    }

    @Test func uncoveredNonSwiftIgnored() throws {
        let closure = try resourceClosure("", files: ["Sources/K/notes.md": "x", "Sources/K/blob.bin": "x", "Sources/K/Docs/readme.txt": "x"])
        #expect(closure.targets[0].resources.isEmpty)
        let partly = try resourceClosure(#".process("Used")"#, files: ["Sources/K/Used/a.txt": "x", "Sources/K/Unused/b.bin": "x"])
        #expect(destinations(partly) == ["a.txt"])
    }

    @Test(arguments: ["../../../Other", "/etc", "R/../../../../etc", "../..", "..", ".", "", "R/./x"])
    func rulePathOutsideThePackageRejected(path: String) {
        let r = resourceRejection(".process(\"\(path)\")", files: ["Sources/K/R/a.txt": "x", "Sources/Other/b.txt": "x"])
        #expect(r != nil, "\(path)")
        #expect(r?.reason.contains("risorse") == true, "\(path): \(r?.reason ?? "")")
    }

    /// Una cartella che non fa parte del pacchetto.
    private static func outside() throws -> URL { try makePackageTree(["Res/secret.txt": "s", "secret.txt": "s"]) }

    /// UnrarKit tiene tutto nella cartella del vecchio progetto di Xcode, e in `Sources` ha solo collegamenti.
    @Test func linksInsideThePackageAreFollowed() throws {
        let tree = try makePackageTree(["Classi/K.m": "", "Classi/K.h": "", "Classi/Altro/L.m": "", "Classi/extra.txt": "", "Dati/a.txt": "a", "Dati/Info.plist": "", "Dati/it.lproj/b.strings": "", "Sources/K/include/K/x": ""])
        func link(_ path: String, _ target: String) throws { try FileManager.default.createSymbolicLink(atPath: tree.appendingPathComponent(path).path, withDestinationPath: target) }
        try link("Sources/K/Classi", "../../Classi")
        try link("Sources/K/Dati", "../../Dati")
        try link("Sources/K/include/K/K.h", "../../Classi/K.h")
        try link("Classi/Altro/giro", "../../Classi")
        let manifest = try PackageManifest.parse("""
        // swift-tools-version:5.9
        import PackageDescription
        let package = Package(name: "K", products: [.library(name: "K", targets: ["K"])], targets: [.target(name: "K", exclude: ["Dati/Info.plist"], sources: ["Classi"], resources: [.process("Dati")], publicHeadersPath: "include")])
        """)
        let target = try #require(try TargetValidator.validate(manifest: manifest, root: tree, products: ["K"]).targets.first), base = tree.appendingPathComponent("Sources/K").path
        #expect(target.sourceFiles.map { $0.path.replacingOccurrences(of: base, with: "") } == ["/Classi/Altro/L.m", "/Classi/K.m"])
        #expect(target.resources.map(\.destination) == ["a.txt", "it.lproj/b.strings"])
        // Nell'app finiscono i file veri, non i collegamenti.
        #expect(target.resources.allSatisfy { $0.source.path.hasPrefix(tree.path + "/Dati/") })
        #expect(target.moduleMap?.contains("umbrella header \"\(base)/include/K/K.h\"") == true)
        #expect(target.inputs.contains { $0.path == base + "/Classi/K.h" })
    }

    @Test func aRuleWhoseFolderIsASymlinkToOutsideIsRejected() {
        let r = resourceRejection(#".process("Link")"#, files: ["Sources/K/Real/a.txt": "x"], prepare: { tree in
            try FileManager.default.createSymbolicLink(at: tree.appendingPathComponent("Sources/K/Link"), withDestinationURL: try Self.outside())
        })
        #expect(r?.reason.contains("collegamento simbolico") == true)
    }

    @Test func aSymlinkedParentOfTheRulePathIsRejected() {
        let r = resourceRejection(#".process("Via/Res")"#, files: [:], prepare: { tree in
            try FileManager.default.createSymbolicLink(at: tree.appendingPathComponent("Sources/K/Via"), withDestinationURL: try Self.outside())
        })
        #expect(r?.reason.contains("collegamento simbolico") == true)
    }

    @Test func symlinksAndHiddenFilesInsideARuleAreSkipped() throws {
        let closure = try resourceClosure(#".process("R")"#, files: [
            "Sources/K/R/a.txt": "x", "Sources/K/R/.hidden.txt": "x", "Sources/K/R/.git/config": "x",
        ], prepare: { tree in
            let r = tree.appendingPathComponent("Sources/K/R"), outside = try Self.outside()
            try FileManager.default.createSymbolicLink(at: r.appendingPathComponent("leak.txt"), withDestinationURL: outside.appendingPathComponent("secret.txt"))
            try FileManager.default.createSymbolicLink(at: r.appendingPathComponent("dir"), withDestinationURL: outside)
        })
        #expect(destinations(closure) == ["a.txt"])
    }

    @Test func aMissingRulePathIsSkippedAsSwiftPMDoes() throws {
        #expect(try resourceClosure(#".process("Nope")"#, files: [:]).targets[0].resources.isEmpty)
    }

    @Test func aRulePathElsewhereInThePackageIsAccepted() throws {
        #expect(destinations(try resourceClosure(#".copy("../../dati/PrivacyInfo.xcprivacy")"#, files: ["dati/PrivacyInfo.xcprivacy": "x"])) == ["PrivacyInfo.xcprivacy"])
    }

    @Test func flattenClashRejected() {
        let r = resourceRejection(#".process("R")"#, files: ["Sources/K/R/a/x.txt": "1", "Sources/K/R/b/x.txt": "2"])
        #expect(r?.reason.contains("a/x.txt") == true && r?.reason.contains("b/x.txt") == true, "names both: \(r?.reason ?? "")")
    }

    @Test func clashesIgnoreCaseAndSpanRules() {
        #expect(resourceRejection(#".process("R")"#, files: ["Sources/K/R/a/Logo.png": "1", "Sources/K/R/b/logo.PNG": "2"]) != nil)
        #expect(resourceRejection(#".process("A"), .process("B")"#, files: ["Sources/K/A/x.txt": "1", "Sources/K/B/x.txt": "2"]) != nil)
    }

    @Test func unsafeFileNamesRejected() {
        let r = resourceRejection(#".process("R")"#, files: ["Sources/K/R/bad\nname.txt": "x"])
        #expect(r?.reason.contains("nome") == true)
    }

    @Test func excludeStillAppliesToRules() throws {
        let manifest = try PackageManifest.parse("""
        // swift-tools-version:5.9
        import PackageDescription
        let package = Package(name: "K", products: [.library(name: "K", targets: ["K"])],
          targets: [.target(name: "K", exclude: ["R/skip.bin"], resources: [.process("R")])])
        """)
        let root = try makePackageTree(["Sources/K/k.swift": swiftFile, "Sources/K/R/a.txt": "x", "Sources/K/R/skip.bin": "x"])
        let closure = try TargetValidator.validate(manifest: manifest, root: root, products: ["K"])
        #expect(destinations(closure) == ["a.txt"])
    }

    @Test func tooManyOrTooLargeResourcesRejected() {
        let files = ["Sources/K/R/a.txt": "x", "Sources/K/R/b.txt": "x", "Sources/K/R/c.txt": "x"]
        #expect(resourceRejection(#".process("R")"#, files: files, limits: PackageLimits(resourceFiles: 2)) != nil)
        #expect(resourceRejection(#".process("R")"#, files: ["Sources/K/R/big.txt": String(repeating: "x", count: 100)],
                                  limits: PackageLimits(resourceBytes: 50)) != nil)
    }
}
