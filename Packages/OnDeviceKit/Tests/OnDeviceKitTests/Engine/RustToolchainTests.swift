import Foundation
import Testing
import OnDeviceRun
@testable import OnDeviceKit

/// Cargo vero, caricato come libreria: `ONDEVICE_CARGO` dice dov'è (vedi `OnDevice/rust/build-cargo.sh`). I programmi che avvia li esegue il computer.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["ONDEVICE_CARGO"] != nil)) struct RustToolchainTests {
    private final class Notes: @unchecked Sendable {
        private let lock = NSLock(); private var list: [String] = []
        func add(_ text: String) { lock.withLock { list.append(text) } }
        var all: [String] { lock.withLock { list } }
    }

    /// Avvia davvero, con le uscite che il programma ha in quel momento.
    private static func real(_ path: String, _ notes: Notes) -> ProcessTable.Program {
        .init(startsOthers: false) { launch, _ in
            notes.add((launch.program as NSString).lastPathComponent)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path); process.arguments = Array(launch.arguments.dropFirst()); process.environment = launch.environment
            process.standardInput = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return 127 }
            process.waitUntilExit()
            return process.terminationStatus
        }
    }

    /// Su Mac i programmi appena compilati li esegue l'interprete, come su iPhone. Su Linux non può: sono per un altro sistema.
    private static func built(_ file: URL, _ notes: Notes) -> ProcessTable.Program? {
        #if canImport(Darwin)
        guard odrun_is_available() else { return FileManager.default.isExecutableFile(atPath: file.path) ? real(file.path, notes) : nil }
        return RustToolchain.built(file).map { program in
            .init(startsOthers: true) { launch, isCancelled in
                notes.add(file.lastPathComponent)
                return program.run(launch, isCancelled)
            }
        }
        #else
        return FileManager.default.isExecutableFile(atPath: file.path) ? real(file.path, notes) : nil
        #endif
    }

    #if canImport(Darwin)
    /// Una macro procedurale appena compilata si apre senza `dlopen`, e il compilatore ci trova l'elenco delle sue macro.
    @Test func opensAFreshMacro() throws {
        guard odrun_is_available() else { return }
        let temp = try TempProject(["lib.rs": "extern crate proc_macro; #[proc_macro] pub fn sette(_: proc_macro::TokenStream) -> proc_macro::TokenStream { \"7\".parse().unwrap() }"])
        let made = try Tool.run("rustc", ["--edition=2021", "--crate-type=proc-macro", "--crate-name=sette", temp.root.appendingPathComponent("lib.rs").path, "-o", temp.root.appendingPathComponent("libsette.dylib").path])
        #expect(made.code == 0, "\(made.output)")
        let file = temp.root.appendingPathComponent("libsette.dylib"), library = try RustToolchain.plugins.open(file.path)
        let names = try MachOFile(file).symbols().defined.filter { $0.contains("rustc_proc_macro_decls") }
        #expect(names.count == 1, "\(names)")
        for name in names { #expect(RustToolchain.plugins.symbol(library, String(name.dropFirst())) != nil) }
    }
    #endif

    private func toolchain(_ temp: TempProject, _ notes: Notes) throws -> (RustToolchain, [String: String]) {
        let cargo = try RustToolchain.load(URL(fileURLWithPath: ProcessInfo.processInfo.environment["ONDEVICE_CARGO"]!), entry: "odk_cargo")
        let sysroot = try Tool.run("rustc", ["--print", "sysroot"]).output.trimmingCharacters(in: .whitespacesAndNewlines)
        let env = BuildEnvironment(triple: "arm64-apple-ios17.0", sdk: "/sdk", resourceDir: "/res", moduleCachePath: "", pluginServerPath: "", pluginPath: "", linkPlatform: "ios", minOS: "17.0", sdkVersion: "27.2", clangRuntime: "", compilerID: "")
        let none: @Sendable ([String]) -> ToolResult = { _ in .init(exitCode: 1, log: "non usato") }
        let tools = RustToolchain(root: URL(fileURLWithPath: sysroot), cargo: cargo, rustc: Self.real(sysroot + "/bin/rustc", notes), commands: .init(env: env, clang: none, link: none, scratch: temp.root), built: { file in
            Self.built(file, notes)
        })
        let own = ProcessInfo.processInfo.environment
        return (tools, try RustToolchain.environment(home: temp.root.appendingPathComponent("home"), sdk: nil).merging(["PATH": own["PATH"] ?? "", "LD_LIBRARY_PATH": own["LD_LIBRARY_PATH"] ?? ""]) { $1 })
    }

    @Test func buildsAWorkspaceInsideTheApp() throws {
        let temp = try TempProject([
            "Cargo.toml": "[package]\nname = \"prova\"\nversion = \"1.2.3\"\nedition = \"2021\"\n[lib]\ncrate-type = [\"staticlib\"]\n[dependencies]\nmacro_ = { path = \"macro\" }\nunaltra = { path = \"altra\" }\n",
            "build.rs": "fn main() { println!(\"cargo:rustc-env=NUMERO={}\", std::env::args().count() + 41); println!(\"cargo:rerun-if-changed=build.rs\"); }",
            "src/lib.rs": "#[no_mangle] pub extern \"C\" fn risposta() -> i32 { let n: i32 = env!(\"NUMERO\").parse().unwrap(); n + macro_::sette!() + unaltra::uno() }",
            "macro/Cargo.toml": "[package]\nname = \"macro_\"\nversion = \"0.1.0\"\nedition = \"2021\"\n[lib]\nproc-macro = true\n",
            "macro/src/lib.rs": "#[proc_macro] pub fn sette(_: proc_macro::TokenStream) -> proc_macro::TokenStream { \"7\".parse().unwrap() }",
            "altra/Cargo.toml": "[package]\nname = \"unaltra\"\nversion = \"0.1.0\"\nedition = \"2021\"\n",
            "altra/src/lib.rs": "pub fn uno() -> i32 { 1 }",
        ])
        let notes = Notes(), lines = Notes(), (tools, environment) = try toolchain(temp, notes)
        let first = try tools.cargo(["build", "--release"], folder: temp.root, environment: environment) { lines.add($0) }
        #expect(first.code == 0, "\(first.messages)")
        #expect(FileManager.default.fileExists(atPath: temp.root.appendingPathComponent("target/release/libprova.a").path))
        #expect(notes.all.contains("build_script_build") && notes.all.filter { $0 == "rustc" }.count >= 5, "\(notes.all)")
        #expect(lines.all.contains { $0.contains("Compiling prova v1.2.3") } && lines.all.contains { $0.contains("Finished") }, "\(lines.all)")

        // Di nuovo nella stessa app: cargo riconosce che è già tutto fatto.
        let before = notes.all.count, second = try tools.cargo(["build", "--release"], folder: temp.root, environment: environment) { _ in }
        #expect(second.code == 0 && notes.all.dropFirst(before).allSatisfy { $0 == "rustc" }, "\(second.messages) \(notes.all.dropFirst(before))")

        // Un errore dell'utente è un errore di cargo, e l'app resta in piedi.
        try temp.write("src/lib.rs", "pub fn rotta() -> i32 { \"testo\" }")
        let third = try tools.cargo(["build", "--release"], folder: temp.root, environment: environment) { _ in }
        // Le righe devono restare intere e in ordine, anche se due programmi scrivono insieme.
        #expect(third.messages.contains("error[E0308]: mismatched types\n --> src/lib.rs:1:"))
        #expect(third.code == 101 && third.messages.contains("mismatched types"), "\(third)")
        #expect(try tools.cargo(["non-esiste"], folder: temp.root, environment: environment) { _ in }.code == 101)
        #expect(!tools.table.isBusy)
    }

    /// `cargo run` diventa il programma che ha appena creato: codice di uscita, argomenti e ambiente sono i suoi.
    @Test func runsWhatItBuilt() throws {
        let temp = try TempProject([
            "Cargo.toml": "[package]\nname = \"corri\"\nversion = \"0.1.0\"\nedition = \"2021\"\n",
            "src/main.rs": "fn main() { println!(\"{} {}\", std::env::args().nth(1).unwrap(), std::env::var(\"CARGO_PKG_NAME\").unwrap()); std::process::exit(7) }",
        ])
        let notes = Notes(), (tools, environment) = try toolchain(temp, notes)
        for _ in 0..<2 {
            let result = try tools.cargo(["run", "--quiet", "--", "ciao"], folder: temp.root, environment: environment) { _ in }
            #expect(result.code == 7 && result.output == "ciao corri\n", "\(result)")
        }
        #expect(ProcessInfo.processInfo.environment["CARGO_PKG_NAME"] == nil)
        #expect(!tools.table.isBusy)
    }

    /// Uno script come quelli dei progetti veri: dispositivo e simulatore, poi l'xcframework.
    @Test func aRecipeMakesAFramework() throws {
        let temp = try TempProject([
            "crea.sh": """
            #!/bin/bash
            set -euo pipefail
            if ! command -v cargo >/dev/null && [ -f "$HOME/.cargo/env" ]; then source "$HOME/.cargo/env"; fi
            ROOT="$(cd "$(dirname "$0")" && pwd)"
            export RUSTFLAGS="${RUSTFLAGS:-} --remap-path-prefix=${HOME}=/build"
            cd "$ROOT/core"
            slices=()
            for target in aarch64-apple-ios aarch64-apple-ios-sim; do
              rustup target add "$target"
              cargo build --release --target "$target"
              slices+=(-library "target/$target/release/libnucleo.a" -headers include)
            done
            rm -rf "$ROOT/Nucleo.xcframework"
            xcodebuild -create-xcframework "${slices[@]}" -output "$ROOT/Nucleo.xcframework"
            """,
            "core/Cargo.toml": "[package]\nname = \"nucleo\"\nversion = \"0.1.0\"\nedition = \"2021\"\n[lib]\ncrate-type = [\"staticlib\"]\n",
            "core/build.rs": "fn main() { assert_eq!(std::env::var(\"TARGET\").unwrap(), \"aarch64-apple-ios\"); println!(\"cargo:rerun-if-changed=build.rs\") }",
            "core/include/nucleo.h": "int risposta(void);", "core/include/module.modulemap": "module Nucleo { header \"nucleo.h\" }",
            "core/src/lib.rs": "#[no_mangle] pub extern \"C\" fn risposta() -> i32 { 42 }",
        ])
        let notes = Notes(), lines = Notes(), work = try TempProject([:]), sysroot = try Tool.run("rustc", ["--print", "sysroot"]).output.trimmingCharacters(in: .whitespacesAndNewlines), own = ProcessInfo.processInfo.environment
        RustRuntime.use(root: URL(fileURLWithPath: sysroot), rustc: work.root, cargo: URL(fileURLWithPath: own["ONDEVICE_CARGO"]!), home: work.root.appendingPathComponent("home"))
        RustRuntime.testCompiler = (Self.real(sysroot + "/bin/rustc", notes), { Self.built($0, notes) }, ["PATH": own["PATH"] ?? "", "LD_LIBRARY_PATH": own["LD_LIBRARY_PATH"] ?? ""])
        defer { RustRuntime.testCompiler = nil }
        #expect(RustRuntime.isAvailable)
        let recipe = try #require(BinaryRecipe.find(for: "Nucleo.xcframework", in: temp.root))
        #expect(RecipeRunner.canRun(recipe))
        let env = BuildEnvironment(triple: "arm64-apple-ios17.0", sdk: "/sdk", resourceDir: "/res", moduleCachePath: "", pluginServerPath: "", pluginPath: "", linkPlatform: "ios", minOS: "17.0", sdkVersion: "27.2", clangRuntime: "", compilerID: "")
        let runner = RecipeRunner(root: temp.root, work: work.root.appendingPathComponent("w"), commands: .init(env: env, clang: { _ in .init(exitCode: 1, log: "") }, link: { _ in .init(exitCode: 1, log: "") }, scratch: work.root)) { event in
            if case .log(let text) = event { lines.add(text) }
        }
        let made: URL
        do { made = try runner.run(recipe, name: "Nucleo.xcframework", path: "Nucleo.xcframework") } catch { Issue.record("\(error) \(lines.all)"); return }
        let store = BinaryStore(folder: work.root.appendingPathComponent("store"))
        try store.install(made, as: "Nucleo.xcframework")
        let binary = try ResolvedBinary(try #require(store.url("Nucleo.xcframework")), platform: .device)
        #expect(try MachOFile(binary.binary).symbols().defined.contains("_risposta") && binary.headers != nil)
        #expect(lines.all.contains { $0.contains("Compiling nucleo") } && lines.all.contains { $0.contains("aarch64-apple-ios-sim saltato") }, "\(lines.all)")
        #expect(!FileManager.default.fileExists(atPath: temp.root.appendingPathComponent("core/target").path), "il progetto dell'utente resta com'è")

        // Senza modifiche non si ricompila; con una modifica sì.
        let before = lines.all.count
        _ = try runner.run(recipe, name: "Nucleo.xcframework", path: "Nucleo.xcframework")
        #expect(!lines.all.dropFirst(before).contains { $0.contains("Compiling") }, "\(lines.all.dropFirst(before))")
        try temp.write("core/src/lib.rs", "#[no_mangle] pub extern \"C\" fn altra() -> i32 { 43 }")
        try store.install(try runner.run(recipe, name: "Nucleo.xcframework", path: "Nucleo.xcframework"), as: "Nucleo.xcframework")
        #expect(try MachOFile(ResolvedBinary(store.url("Nucleo.xcframework")!, platform: .device).binary).symbols().defined.contains("_altra"))
    }

    /// Scarica da crates.io, da solo.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ONDEVICE_NETWORK"] != nil)) func fetchesPackages() throws {
        let temp = try TempProject([
            "Cargo.toml": "[package]\nname = \"rete\"\nversion = \"0.1.0\"\nedition = \"2021\"\n[lib]\ncrate-type = [\"staticlib\"]\n[dependencies]\nserde = { version = \"1\", features = [\"derive\"] }\nitoa = { git = \"https://github.com/dtolnay/itoa\" }\n",
            "src/lib.rs": "#[derive(serde::Serialize)] pub struct A { pub b: i32 }",
        ])
        let notes = Notes(), (tools, environment) = try toolchain(temp, notes), own = ProcessInfo.processInfo.environment
        var all = environment
        for key in ["HTTPS_PROXY", "CARGO_HTTP_CAINFO", "SSL_CERT_FILE"] { if let value = own[key] { all[key] = value } }
        let result = try tools.cargo(["build"], folder: temp.root, environment: all) { _ in }
        #expect(result.code == 0, "\(result.messages)")
    }
}
