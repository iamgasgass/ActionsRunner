import Foundation
import Testing
@testable import OnDeviceKit

@Suite struct BinaryToolsTests {
    private func run(_ script: String, in temp: TempProject, skipped: Set<String> = []) throws -> (code: Int32, output: String, error: String) {
        let place = temp.root.appendingPathComponent("lavoro-\(UUID().uuidString)")
        for name in ["s", "t"] { try FileManager.default.createDirectory(at: place.appendingPathComponent(name), withIntermediateDirectories: true) }
        let files = ShellFiles(root: temp.root, shadow: place.appendingPathComponent("s"), writable: [temp.root], temporary: place.appendingPathComponent("t"))
        files.skippedTargets = skipped
        let shell = ShellInterpreter(files: files, folder: temp.root, environment: ["HOME": temp.root.path, "PATH": "/usr/bin:/bin"])
        let output = ShellOutput(), error = ShellOutput()
        let code = try shell.run(try ShellParser.parse(script), streams: ShellStreams(input: ShellInput(), output: output, error: error))
        return (code, String(decoding: output.data, as: UTF8.self), String(decoding: error.data, as: UTF8.self))
    }

    @Test(.enabled(if: Tool.hasClang)) func composesAFrameworkFromLibraries() throws {
        let temp = try TempProject([:])
        try BinaryTests.makeFramework(in: temp)
        try BinaryTests.makeFramework(in: temp, at: "Simulatore.xcframework", target: "arm64-apple-ios17.0-simulator")
        let made = try run("""
        set -e
        lipo -create Motore.xcframework/ios-arm64/libmotore.a -output fatto/libmotore.a 2>/dev/null || { mkdir -p fatto; lipo -create Motore.xcframework/ios-arm64/libmotore.a -output fatto/libmotore.a; }
        lipo -archs fatto/libmotore.a
        lipo -info fatto/libmotore.a
        xcodebuild -create-xcframework -library fatto/libmotore.a -headers Motore.xcframework/ios-arm64/Headers \\
          -library Simulatore.xcframework/ios-arm64/libmotore.a -headers Motore.xcframework/ios-arm64/Headers \\
          -library target/x86_64-apple-ios/release/libmotore.a -output uscita/Nuovo.xcframework
        """, in: temp, skipped: ["x86_64-apple-ios"])
        #expect(made.code == 0, "\(made)")
        #expect(made.output.hasPrefix("arm64\nNon-fat file: fatto/libmotore.a is architecture: arm64\n"), "\(made.output)")
        for platform in [BuildPlatform.device, .simulator] as [BuildPlatform] {
            let binary = try ResolvedBinary(temp.root.appendingPathComponent("uscita/Nuovo.xcframework"), platform: platform)
            #expect(try MachOFile(binary.binary).symbols().defined.contains("_motore_somma") && binary.headers != nil)
        }
        // Come quello di Xcode, non sovrascrive e non inventa ciò che manca.
        #expect(try run("xcodebuild -create-xcframework -library fatto/libmotore.a -output uscita/Nuovo.xcframework", in: temp).code != 0)
        let missing = try run("xcodebuild -create-xcframework -library manca.a -output Altro.xcframework", in: temp)
        #expect(missing.code == 70 && missing.error.contains("manca.a"), "\(missing)")
        #expect(try run("xcodebuild -create-xcframework -library fatto/libmotore.a -library Motore.xcframework/ios-arm64/libmotore.a -output Doppio.xcframework", in: temp).code == 70)
    }

    /// Le parti per altri processori non sono state compilate: chi le unisce salta anche ciò che ne deriva.
    @Test(.enabled(if: Tool.hasClang)) func skipsWhatIsForOtherSystems() throws {
        let temp = try TempProject([:])
        try BinaryTests.makeFramework(in: temp)
        let made = try run("""
        set -e
        lipo -create target/x86_64-apple-ios/release/l.a target/aarch64-apple-ios-sim/release/l.a -output simulatore.a
        xcodebuild -create-xcframework -library Motore.xcframework/ios-arm64/libmotore.a -library simulatore.a -output Nuovo.xcframework
        """, in: temp, skipped: ["x86_64-apple-ios", "aarch64-apple-ios-sim"])
        #expect(made.code == 0, "\(made)")
        #expect(throws: OnDeviceError.self) { try ResolvedBinary(temp.root.appendingPathComponent("Nuovo.xcframework"), platform: .simulator) }
        #expect(try run("lipo -create nessuno.a -output x.a", in: temp).code == 1)
        #expect(try run("lipo Motore.xcframework/ios-arm64/libmotore.a -thin x86_64 -output x.a", in: temp).code == 1)
        #expect(try run("lipo Motore.xcframework/ios-arm64/libmotore.a -verify_arch arm64", in: temp).code == 0)
    }

    /// Il framework si ricrea quando cambia il codice da cui nasce, non quando cambia il resto dell'app.
    @Test func noticesWhenTheRecipeChanged() throws {
        let temp = try TempProject(["core/Cargo.toml": "[package]", "core/src/lib.rs": "a", "core/include/n.h": "h", "App/A.swift": "1", "core/target/x.a": "1",
                                    "crea.sh": "cargo build\nxcodebuild -create-xcframework -output Nucleo.xcframework"])
        let recipe = try #require(BinaryRecipe.find(for: "Nucleo.xcframework", in: temp.root))
        func now() -> String { RecipeRunner.fingerprint(recipe, in: temp.root) }
        var last = now()
        try temp.write("App/A.swift", "2"); try temp.write("core/target/x.a", "2"); try temp.write("core/Nucleo.xcframework/Info.plist", "2")
        #expect(now() == last)
        for path in ["core/src/lib.rs", "core/include/n.h", "crea.sh"] {
            try temp.write(path, "cambiato")
            #expect(now() != last, "\(path)")
            last = now()
        }
        #expect(RecipeRunner.key(recipe, in: temp.root).contains(last))
    }
}
