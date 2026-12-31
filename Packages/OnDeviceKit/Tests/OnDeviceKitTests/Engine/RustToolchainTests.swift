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

    private final class Box<Value>: @unchecked Sendable { var value: Value? }
    nonisolated(unsafe) private static var stand: ProcessTable.Program?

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

    /// Con `ONDEVICE_RUSTC` anche il compilatore è una libreria, e gira dentro al processo una volta dopo l'altra come su iPhone.
    private static func compiler(_ sysroot: String, _ notes: Notes) throws -> ProcessTable.Program {
        guard let file = ProcessInfo.processInfo.environment["ONDEVICE_RUSTC"] else { return real(sysroot + "/bin/rustc", notes) }
        let program = try RustToolchain.load(URL(fileURLWithPath: file), entry: "odk_rustc").program
        return .init(startsOthers: true) { launch, isCancelled in
            notes.add("rustc")
            return program.run(launch, isCancelled)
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
        if file.lastPathComponent == "build_script_build", let stand { return stand }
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

    #if canImport(Darwin)
    /// Le librerie di crittografia sono in C e assembly: i loro build script, interpretati, chiamano il compilatore C del motore per iPhone.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ONDEVICE_NETWORK"] != nil)) func compilesCForThePhone() throws {
        let temp = try TempProject([
            "p/Cargo.toml": "[package]\nname = \"cifra\"\nversion = \"0.1.0\"\nedition = \"2021\"\n[lib]\ncrate-type = [\"staticlib\"]\n[dependencies]\naws-lc-rs = \"1.17\"\nring = \"0.17\"\n",
            "p/src/lib.rs": "#[no_mangle] pub extern \"C\" fn cifra() -> usize { ring::digest::digest(&ring::digest::SHA256, b\"x\").as_ref().len() + aws_lc_rs::digest::digest(&aws_lc_rs::digest::SHA256, b\"x\").as_ref().len() }",
        ])
        func ask(_ words: [String]) throws -> String { try Tool.run("xcrun", words).output.trimmingCharacters(in: .whitespacesAndNewlines) }
        let sdk = try ask(["--sdk", "iphoneos", "--show-sdk-path"]), resources = temp.root.appendingPathComponent("res"), fm = FileManager.default
        try fm.createDirectory(at: resources.appendingPathComponent("c++"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: resources.path + "/clang", withDestinationPath: try ask(["clang", "-print-resource-dir"]))
        try fm.createSymbolicLink(atPath: resources.path + "/c++/v1", withDestinationPath: sdk + "/usr/include/c++/v1")
        let env = BuildEnvironment(triple: "arm64-apple-ios17.0", sdk: sdk, resourceDir: resources.path, moduleCachePath: temp.root.path + "/moduli", pluginServerPath: "", pluginPath: "", linkPlatform: "ios", minOS: "17.0", sdkVersion: "27.2", clangRuntime: "", compilerID: "prova")
        let failures = Notes(), notes = Notes(), own = ProcessInfo.processInfo.environment
        let commands = CompilerCommands(env: env, clang: { words in
            guard let done = try? Tool.run("xcrun", ["clang"] + words) else { return .init(exitCode: 127, log: "") }
            if done.code != 0 { failures.add(done.output + "\n" + words.joined(separator: " ")) }
            return .init(exitCode: done.code, log: done.output)
        }, link: { _ in .init(exitCode: 1, log: "non serve") }, scratch: temp.root.appendingPathComponent("tmp"))
        // I build script girano sul Mac: i loro pezzi li unisce il linker del Mac.
        let (tools, base) = try toolchain(temp, notes, commands: commands)
        var all = base.merging(["SDKROOT": sdk, "IPHONEOS_DEPLOYMENT_TARGET": "17.0"]) { $1 }
        for key in ["DEVELOPER_DIR", "HTTPS_PROXY"] { if let value = own[key] { all[key] = value } }
        let result = try tools.cargo(["build", "--release", "--target", "aarch64-apple-ios"], folder: temp.root.appendingPathComponent("p"), environment: all) { print($0) }
        #expect(result.code == 0, "\(result.messages.suffix(6000))\n\(failures.all.suffix(3))")
        guard result.code == 0 else { return }
        let file = try MachOFile(temp.root.appendingPathComponent("p/target/aarch64-apple-ios/release/libcifra.a"))
        #expect(try file.symbols().defined.contains("_cifra") && file.system == "ios")
    }
    #endif

    private func toolchain(_ temp: TempProject, _ notes: Notes, commands custom: CompilerCommands? = nil) throws -> (RustToolchain, [String: String]) {
        let cargo = try RustToolchain.load(URL(fileURLWithPath: ProcessInfo.processInfo.environment["ONDEVICE_CARGO"]!), entry: "odk_cargo")
        let sysroot = try Tool.run("rustc", ["--print", "sysroot"]).output.trimmingCharacters(in: .whitespacesAndNewlines)
        let env = BuildEnvironment(triple: "arm64-apple-ios17.0", sdk: "/sdk", resourceDir: "/res", moduleCachePath: "", pluginServerPath: "", pluginPath: "", linkPlatform: "ios", minOS: "17.0", sdkVersion: "27.2", clangRuntime: "", compilerID: "")
        let none: @Sendable ([String]) -> ToolResult = { _ in .init(exitCode: 1, log: "non usato") }
        let rustc = try Self.compiler(sysroot, notes)
        let tools = RustToolchain(root: URL(fileURLWithPath: sysroot), cargo: cargo, rustc: rustc, commands: custom ?? .init(env: env, clang: none, link: none, scratch: temp.root), built: { file in
            file.lastPathComponent == "rustc" ? RustToolchain.compile(rustc, root: URL(fileURLWithPath: sysroot)) : Self.built(file, notes)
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

    /// Un build script chiede a cargo com'è fatto il progetto (lo fa cbindgen), e un altro cargo comincia dentro al primo. Ognuno ha argomenti e uscite suoi.
    @Test func runsCargoInsideCargo() throws {
        #if !canImport(Darwin)
        // Qui i build script veri non passano dalla tabella: al loro posto fa le stesse cose una funzione.
        let table = Box<ProcessTable>()
        Self.stand = .init(startsOthers: true) { launch, _ in
            func start(_ words: [String]) -> (Int32, String) {
                var ends: [Int32] = [0, 0]
                pipe(&ends)
                let number = table.value!.spawn(.init(program: "/usr/bin/cargo", arguments: ["cargo"] + words, environment: launch.environment, folder: launch.folder), files: [-1, ends[1], ends[1]])
                close(ends[1])
                let text = String(decoding: FileHandle(fileDescriptor: ends[0], closeOnDealloc: true).readDataToEndOfFile(), as: UTF8.self)
                return (table.value!.wait(number, options: 0).status >> 8, text)
            }
            let (code, text) = start(["metadata", "--format-version", "1", "--no-deps", "--offline"]), bad = start(["non-esiste"])
            guard code == 0, text.hasPrefix("{"), bad.0 == 101, bad.1.contains("no such command"), start(["--version"]).1.hasPrefix("cargo 1.") else { return 1 }
            print("cargo:rustc-env=TROVATO=\(text.contains("\"name\":\"fuori\""))\ncargo:warning=ancora qui")
            fflush(nil)
            return 0
        }
        defer { Self.stand = nil }
        #endif
        let temp = try TempProject([
            "Cargo.toml": "[package]\nname = \"fuori\"\nversion = \"0.1.0\"\nedition = \"2021\"\n",
            "build.rs": """
            use std::process::Command;
            fn main() {
                let cargo = std::env::var("CARGO").unwrap();
                let out = Command::new(&cargo).args(["metadata", "--format-version", "1", "--no-deps", "--offline"]).output().unwrap();
                let text = String::from_utf8(out.stdout).unwrap();
                assert!(out.status.success() && text.starts_with('{') && text.trim_end().ends_with('}'), "{text}");
                println!("cargo:rustc-env=TROVATO={}", text.contains("\\"name\\":\\"fuori\\""));
                let bad = Command::new(&cargo).arg("non-esiste").output().unwrap();
                assert_eq!(bad.status.code(), Some(101));
                println!("cargo:warning=ancora qui");
                assert!(Command::new(&cargo).arg("--version").status().unwrap().success());
            }
            """,
            "src/main.rs": "fn main() { println!(env!(\"TROVATO\")) }",
        ])
        let notes = Notes(), (tools, environment) = try toolchain(temp, notes)
        #if !canImport(Darwin)
        table.value = tools.table
        #endif
        let result = try tools.cargo(["run"], folder: temp.root, environment: environment) { _ in }
        #expect(result.code == 0 && result.output == "true\n", "\(result)")
        #expect(result.messages.contains("warning: fuori@0.1.0: ancora qui") && result.messages.contains("Finished") && !result.messages.contains("no such command"), "\(result)")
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
        // Un errore dice quale pacchetto e perché, e si può togliere solo quello.
        try temp.write("core/src/lib.rs", "pub fn a() -> i32 { mancante }")
        let log = CargoLog(), failing = RecipeRunner(root: runner.root, work: runner.work, commands: runner.commands, report: runner.report, cargo: log)
        do { _ = try failing.run(recipe, name: "Nucleo.xcframework", path: "Nucleo.xcframework"); Issue.record("doveva fallire") } catch {
            let text = OnDeviceError.describe(error)
            #expect(text.contains("crea.sh è finito con l'errore 101 compilando nucleo") && text.contains("cannot find value `mancante`"), "\(text)")
        }
        let suspects = BuildLeftover.rust(script: recipe.script, crate: log.crate, work: runner.work, copy: runner.copy, home: work.root.appendingPathComponent("home"), standard: nil, isStandardDamaged: log.isStandardDamaged)
        #expect(suspects.first?.title == "nucleo" && suspects.first?.isSuspect == true && (suspects.first?.bytes ?? 0) > 0, "\(suspects)")
        try suspects.first?.remove()
        // Resta possibile riprovare: prima il progetto rimaneva bloccato.
        try temp.write("project.yml", #"{"targets": {"App": {"type": "application", "platform": "iOS", "sources": ["App"], "dependencies": [{"framework": "Nucleo.xcframework"}]}}}"#)
        try temp.write("App/A.swift", "import Nucleo")
        let prepared = PreparedStore(folder: work.root.appendingPathComponent("prepared")), empty = BinaryStore(folder: work.root.appendingPathComponent("vuoto"))
        #expect(try temp.load().gaps(for: "App", binaries: empty, prepared: prepared).isEmpty)
        prepared.markScripts([RecipeRunner.key(recipe, in: temp.root)])
        let gaps = try temp.load().gaps(for: "App", binaries: empty, prepared: prepared)
        #expect(gaps.map(\.kind) == [.retry] && gaps[0].names == ["Nucleo.xcframework"] && !gaps[0].isBlocking, "\(gaps)")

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

    /// Un progetto vero e grande, in una cartella che si può sporcare: `ONDEVICE_RUST_PROJECT`. Qui conta che cargo arrivi in fondo, quindi i compilatori sono quelli del computer.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ONDEVICE_RUST_PROJECT"] != nil)) func buildsARealProject() throws {
        let notes = Notes(), temp = try TempProject([:]), (tools, environment) = try toolchain(temp, notes), own = ProcessInfo.processInfo.environment
        var all = environment
        #if !canImport(Darwin)
        // I build script qui sono processi veri: compilatore e cargo devono trovarli da sé.
        all["CARGO"] = tools.root.path + "/bin/cargo"
        all["RUSTC"] = tools.root.path + "/bin/rustc"
        #endif
        for key in ["HTTPS_PROXY", "CARGO_HTTP_CAINFO", "SSL_CERT_FILE", "CC", "CXX", "AR", "CARGO_HOME"] { if let value = own[key] { all[key] = value } }
        let start = Date(), result = try tools.cargo(["build", "--release"], folder: URL(fileURLWithPath: own["ONDEVICE_RUST_PROJECT"]!), environment: all) { print($0) }
        #expect(result.code == 0, "\(result.messages.suffix(4000))")
        print("programmi: \(notes.all.count), secondi: \(Int(Date().timeIntervalSince(start)))")
        #expect(!tools.table.isBusy)
    }

    @Test func leavesMemoryToThePhone() {
        #expect(RustToolchain.extraTurns(processors: 6, memory: 8 << 30) == 3 && RustToolchain.extraTurns(processors: 6, memory: 6 << 30) == 2)
        #expect(RustToolchain.extraTurns(processors: 6, memory: 4 << 30) == 1 && RustToolchain.extraTurns(processors: 1, memory: 16 << 30) == 0)
        #expect(RustToolchain.extraTurns(processors: 6, memory: 8 << 30, available: 3 << 30) == 3 && RustToolchain.extraTurns(processors: 6, memory: 8 << 30, available: 1500 << 20) == 1 && RustToolchain.extraTurns(processors: 6, memory: 8 << 30, available: 300 << 20) == 0)
    }
}

#if canImport(Darwin)
/// Il compilatore di Rust e cargo che vanno nell'app, gli stessi file, eseguiti sul Mac: `ONDEVICE_RUST_PHONE` è la cartella creata da `pack.sh … macos`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["ONDEVICE_RUST_PHONE"] != nil)) struct RustPhoneTests {
    @Test func buildsWithTheCompilerOfThePhone() throws {
        guard odrun_is_available() else { return }
        setvbuf(stdout, nil, _IOLBF, 0)
        let temp = try TempProject([
            "p/Cargo.toml": "[package]\nname = \"nucleo\"\nversion = \"0.1.0\"\nedition = \"2021\"\n[lib]\ncrate-type = [\"staticlib\"]\n[dependencies]\nserde = { version = \"1\", features = [\"derive\"] }\nserde_json = \"1\"\n[build-dependencies]\ncc = \"1\"\n",
            "p/build.rs": "fn main() { cc::Build::new().file(\"src/due.c\").compile(\"due\"); println!(\"cargo:rustc-env=NOME=da {}\", std::env::var(\"TARGET\").unwrap()); }",
            "p/src/due.c": "int due(int n) { return n * 2; }\n",
            "p/src/lib.rs": """
            #[derive(serde::Serialize, serde::Deserialize)] struct Dato { valore: i32 }
            extern "C" { fn due(n: i32) -> i32; }
            #[no_mangle] pub extern "C" fn risposta(n: i32) -> i32 { let t = serde_json::to_string(&Dato { valore: n }).unwrap(); unsafe { due(serde_json::from_str::<Dato>(&t).unwrap().valore) } }
            #[no_mangle] pub extern "C" fn nome() -> usize { env!("NOME").len() }
            """,
            "errore/Cargo.toml": "[package]\nname = \"errore\"\nversion = \"0.1.0\"\nedition = \"2021\"\n[lib]\ncrate-type = [\"staticlib\"]\n",
            "errore/src/lib.rs": "pub fn uno() -> i32 { mancante }",
        ])
        let phone = URL(fileURLWithPath: ProcessInfo.processInfo.environment["ONDEVICE_RUST_PHONE"]!), fm = FileManager.default
        #expect(odrun_report_to(temp.root.appendingPathComponent("registro.txt").path))
        RustRuntime.use(standard: phone.appendingPathComponent("rust.tar.gz"), rustc: phone.appendingPathComponent("libodkrustc.dylib"), cargo: phone.appendingPathComponent("libodkcargo.dylib"),
                        certificates: phone.appendingPathComponent("certificati.pem"), support: temp.root.appendingPathComponent("rust"))
        func ask(_ words: [String]) throws -> String { try Tool.run("xcrun", words).output.trimmingCharacters(in: .whitespacesAndNewlines) }
        let sdk = try ask(["--sdk", "iphoneos", "--show-sdk-path"]), resources = temp.root.appendingPathComponent("res"), clang = try ask(["clang", "-print-resource-dir"])
        try fm.createDirectory(at: resources.appendingPathComponent("c++"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: resources.path + "/clang", withDestinationPath: clang)
        try fm.createSymbolicLink(atPath: resources.path + "/c++/v1", withDestinationPath: sdk + "/usr/include/c++/v1")
        let env = BuildEnvironment(triple: "arm64-apple-ios17.0", sdk: sdk, resourceDir: resources.path, moduleCachePath: temp.root.path + "/moduli", pluginServerPath: "", pluginPath: "", linkPlatform: "ios", minOS: "17.0", sdkVersion: "27.2",
                                   clangRuntime: clang + "/lib/darwin/libclang_rt.ios.a", compilerID: "prova")
        @Sendable func tool(_ name: String, _ words: [String]) -> ToolResult {
            guard let done = try? Tool.run("xcrun", ["--sdk", "iphoneos", name] + words) else { return .init(exitCode: 127, log: "\(name) non parte") }
            return .init(exitCode: done.code, log: done.output)
        }
        let commands = CompilerCommands(env: env, clang: { tool("clang", $0) }, link: { tool("ld", $0) }, scratch: temp.root.appendingPathComponent("tmp"))
        let risky = odrun_risky()
        defer { #expect(odrun_risky() == risky, "su un iPhone l'app si sarebbe chiusa: \(riskyCaller())") }
        // La crittografia di cargo riapre la libreria in cui sta: la dà il sistema, non l'esecutore.
        let tools = try RustRuntime.toolchain(commands), place = try #require(RustRuntime.current)
        let environment = try RustToolchain.environment(home: place.home, sdk: sdk, certificates: place.certificates?.path).merging(["IPHONEOS_DEPLOYMENT_TARGET": "17.0"]) { $1 }
        func run(_ words: [String], in folder: String) throws -> RustToolchain.Outcome { try tools.cargo(words, folder: temp.root.appendingPathComponent(folder), environment: environment) { print($0) } }
        let version = try tools.run(RustToolchain.rustcPath, ["-vV"], folder: temp.root, environment: environment) { print($0) }
        #expect(version.code == 0 && version.output.contains("host: aarch64-apple-ios"), "\(version)")
        let result = try run(["build", "--release", "--target", "aarch64-apple-ios"], in: "p")
        #expect(result.code == 0, "\(result.messages.suffix(6000))")
        if result.code == 0 {
            let file = try MachOFile(temp.root.appendingPathComponent("p/target/aarch64-apple-ios/release/libnucleo.a"))
            #expect(try file.symbols().defined.contains("_risposta") && file.system == "ios")
        }
        // Un errore nel codice si spiega, e il compilatore resta utilizzabile.
        let wrong = try run(["build", "--target", "aarch64-apple-ios"], in: "errore")
        #expect(wrong.code == 101 && wrong.messages.contains("cannot find value `mancante`"), "\(wrong)")
        #expect(try run(["build", "--release", "--target", "aarch64-apple-ios"], in: "p").code == 0)
        odrun_report_to(nil)
        #expect(RustLibrary.loaded(phone.appendingPathComponent("libodkcargo.dylib").path) != nil && RustLibrary.loaded("/non/c-e.dylib") == nil)
    }
}
#endif
