import Foundation
import Testing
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

    private func toolchain(_ temp: TempProject, _ notes: Notes) throws -> (RustToolchain, [String: String]) {
        let cargo = try RustToolchain.load(URL(fileURLWithPath: ProcessInfo.processInfo.environment["ONDEVICE_CARGO"]!), entry: "odk_cargo")
        let sysroot = try Tool.run("rustc", ["--print", "sysroot"]).output.trimmingCharacters(in: .whitespacesAndNewlines)
        let env = BuildEnvironment(triple: "arm64-apple-ios17.0", sdk: "/sdk", resourceDir: "/res", moduleCachePath: "", pluginServerPath: "", pluginPath: "", linkPlatform: "ios", minOS: "17.0", sdkVersion: "27.2", clangRuntime: "", compilerID: "")
        let none: @Sendable ([String]) -> ToolResult = { _ in .init(exitCode: 1, log: "non usato") }
        let tools = RustToolchain(root: URL(fileURLWithPath: sysroot), cargo: cargo, rustc: Self.real(sysroot + "/bin/rustc", notes), commands: .init(env: env, clang: none, link: none, scratch: temp.root), built: { file in
            FileManager.default.isExecutableFile(atPath: file.path) ? Self.real(file.path, notes) : nil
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
        #expect(first.code == 0, "\(first.output)")
        #expect(FileManager.default.fileExists(atPath: temp.root.appendingPathComponent("target/release/libprova.a").path))
        #expect(notes.all.contains("build_script_build") && notes.all.filter { $0 == "rustc" }.count >= 5, "\(notes.all)")
        #expect(lines.all.contains { $0.contains("Compiling prova v1.2.3") } && lines.all.contains { $0.contains("Finished") }, "\(lines.all)")

        // Di nuovo nella stessa app: cargo riconosce che è già tutto fatto.
        let before = notes.all.count, second = try tools.cargo(["build", "--release"], folder: temp.root, environment: environment) { _ in }
        #expect(second.code == 0 && notes.all.dropFirst(before).allSatisfy { $0 == "rustc" }, "\(second.output) \(notes.all.dropFirst(before))")

        // Un errore dell'utente è un errore di cargo, e l'app resta in piedi.
        try temp.write("src/lib.rs", "pub fn rotta() -> i32 { \"testo\" }")
        let third = try tools.cargo(["build", "--release"], folder: temp.root, environment: environment) { _ in }
        // Le righe devono restare intere e in ordine, anche se due programmi scrivono insieme.
        #expect(third.output.contains("error[E0308]: mismatched types\n --> src/lib.rs:1:"))
        #expect(third.code == 101 && third.output.contains("mismatched types"), "\(third)")
        #expect(try tools.cargo(["non-esiste"], folder: temp.root, environment: environment) { _ in }.code == 101)
        #expect(!tools.table.isBusy)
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
        #expect(result.code == 0, "\(result.output)")
    }
}
