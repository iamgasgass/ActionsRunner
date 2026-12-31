import Foundation
import Testing
@testable import OnDeviceKit

/// Cambia uscite, cartella e ambiente di tutta l'app: va eseguita da sola, come `ProgramRunnerTests`.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["ONDEVICE_ALONE"] != nil)) struct ProcessTableTests {
    typealias Launch = ProcessTable.Launch

    private final class Box: @unchecked Sendable { var table: ProcessTable!; private let lock = NSLock(); private var list: [String] = []
        func note(_ text: String) { lock.lock(); list.append(text); lock.unlock() }
        var notes: [String] { lock.lock(); defer { lock.unlock() }; return list }
    }
    private static func say(_ text: String, to file: Int32 = 1) { _ = text.withCString { write(file, $0, strlen($0)) } }
    private static func readAll(_ file: Int32) -> String { String(decoding: FileHandle(fileDescriptor: file, closeOnDealloc: true).readDataToEndOfFile(), as: UTF8.self) }
    private static func pipes() -> (read: Int32, write: Int32) { var ends: [Int32] = [0, 0]; _ = pipe(&ends); return (ends[0], ends[1]) }

    /// Avvia e raccoglie l'uscita.
    private static func output(_ table: ProcessTable, _ words: [String], folder: String? = nil, environment: [String: String] = [:]) -> (code: Int32, text: String) {
        let (read, write) = pipes()
        let number = table.spawn(Launch(program: words[0], arguments: words, environment: environment, folder: folder), files: [-1, write, write])
        close(write)
        guard number > 0 else { close(read); return (number, "") }
        let text = readAll(read)
        return (table.wait(number, options: 0).status >> 8, text)
    }

    @Test func aProgramStartsOthersAndFindsEverythingAsItWas() throws {
        let box = Box(), temp = try TempProject(["uno/x": "", "due/x": ""]), one = temp.root.appendingPathComponent("uno").path, two = temp.root.appendingPathComponent("due").path
        let place = FileManager.default.currentDirectoryPath
        box.table = ProcessTable { launch in
            switch launch.program {
            case "cc": return .init(startsOthers: false) { launch, _ in
                Self.say("cc \(launch.arguments.dropFirst().joined(separator: ",")) in \(URL(fileURLWithPath: FileManager.default.currentDirectoryPath).lastPathComponent) \(launch.environment["K"] ?? "-");")
                // Chi lo ha avviato può leggere il suo ambiente anche adesso.
                box.note(ProcessInfo.processInfo.environment["K"] ?? "-")
                return 3
            }
            case "script": return .init(startsOthers: true) { _, _ in
                func state() -> String { "\(URL(fileURLWithPath: FileManager.default.currentDirectoryPath).lastPathComponent) \(ProcessInfo.processInfo.environment["K"] ?? "-")" }
                Self.say("prima \(state());")
                let inner = Self.output(box.table, ["cc", "a", "b"], folder: two)
                // L'uscita del secondo è andata a chi l'ha chiesta.
                box.note("\(inner.code) \(inner.text)")
                Self.say("dopo \(state());")
                return 0
            }
            default: return nil
            }
        }
        let result = Self.output(box.table, ["script"], folder: one, environment: ["K": "v"])
        #expect(result.code == 0 && result.text == "prima uno v;dopo uno v;")
        #expect(box.notes == ["v", "3 cc a,b in due -;"])
        #expect(FileManager.default.currentDirectoryPath == place && ProcessInfo.processInfo.environment["K"] == nil && !box.table.isBusy)
        #expect(Self.output(box.table, ["manca"]).code == -ENOENT && Self.output(box.table, ["cc"], folder: "/non/esiste").code == -ENOENT)
        #expect(box.table.wait(5, options: 0).result == -ECHILD)
    }

    /// Un build script può avviare più compilatori insieme: lavorano uno dopo l'altro.
    @Test func siblingsTakeTurns() throws {
        let box = Box()
        box.table = ProcessTable { launch in
            if launch.program == "cc" { return .init(startsOthers: false) { launch, _ in
                box.note("+" + launch.arguments[1]); usleep(5_000); box.note("-" + launch.arguments[1])
                Self.say(launch.arguments[1])
                return 0
            } }
            return .init(startsOthers: true) { _, _ in
                let started = (0..<5).map { index -> (Int32, Int32) in
                    let (read, write) = Self.pipes()
                    let number = box.table.spawn(Launch(program: "cc", arguments: ["cc", "\(index)"], environment: [:]), files: [-1, write, -1])
                    close(write)
                    return (number, read)
                }
                let texts = started.map { Self.readAll($0.1) }
                return started.allSatisfy { box.table.wait($0.0, options: 0) == ($0.0, 0) } && texts == ["0", "1", "2", "3", "4"] ? 0 : 1
            }
        }
        #expect(Self.output(box.table, ["script"]).code == 0)
        let notes = box.notes
        #expect(notes.count == 10 && stride(from: 0, to: 10, by: 2).allSatisfy { notes[$0].dropFirst() == notes[$0 + 1].dropFirst() })
    }

    /// Chi ne avvia un secondo mentre lavora il primo gli dà le proprie uscite, non quelle del primo.
    @Test func laterChildrenInheritFromTheirParent() throws {
        let box = Box()
        box.table = ProcessTable { launch in
            switch launch.program {
            case "lento": .init(startsOthers: false) { _, _ in box.note("lento"); while !box.notes.contains("avanti") { usleep(1_000) }; Self.say("lento;"); return 0 }
            case "eco": .init(startsOthers: false) { _, _ in Self.say("eco;"); Self.say("errore;", to: 2); return 0 }
            default: .init(startsOthers: true) { _, _ in
                let (read, write) = Self.pipes(), first = box.table.spawn(Launch(program: "lento", arguments: [], environment: [:]), files: [-1, write, write])
                close(write)
                while !box.notes.contains("lento") { usleep(1_000) }
                let second = box.table.spawn(Launch(program: "eco", arguments: [], environment: [:]), files: [0, 1, 2])
                box.note("avanti")
                let text = Self.readAll(read)
                return box.table.wait(first, options: 0).status == 0 && box.table.wait(second, options: 0).status == 0 && text == "lento;" ? 0 : 1
            }
            }
        }
        let result = Self.output(box.table, ["script"])
        #expect(result.code == 0 && result.text == "eco;errore;", "\(result)")
    }

    @Test func stopsWhatIsRunning() throws {
        let box = Box()
        box.table = ProcessTable { launch in
            switch launch.program {
            case "attende": .init(startsOthers: false) { _, isCancelled in while !isCancelled() { usleep(1_000) }; return 0 }
            // Come LLVM con un errore grave: esce da un thread qualunque, e il primo resta fermo.
            default: .init(startsOthers: true) { _, isCancelled in
                Thread { box.table.leave(101) }.start()
                while !box.notes.contains("libera") { usleep(1_000) }
                return 0
            }
            }
        }
        let number = box.table.spawn(Launch(program: "attende", arguments: ["attende"], environment: [:]), files: [-1, -1, -1])
        #expect(box.table.wait(number, options: WNOHANG).result == 0)
        #expect(box.table.kill(number) == 0)
        let end = box.table.wait(number, options: 0)
        #expect(end.result == number && end.status == 9)
        #expect(Self.output(box.table, ["grave"]).code == 101)
        #expect(!box.table.isBusy)
        box.note("libera")
        box.table.stop()
        #expect(box.table.spawn(Launch(program: "attende", arguments: [], environment: [:]), files: [-1, -1, -1]) == -EAGAIN)
    }

    /// Una libreria in Rust con `host.rs`: `std::process::Command` deve arrivare qui senza accorgersene.
    @Test(.enabled(if: Tool.path("rustc") != nil)) func rustStartsProgramsThroughTheApp() throws {
        let host = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().pathComponents.dropLast(6).joined(separator: "/").dropFirst() + "/OnDevice/rust/host.rs"
        let temp = try TempProject(["prova.rs": ""])
        try temp.write("prova.rs", """
        #[path = "\(host)"] mod host;
        use std::{ffi::{CStr, c_char, c_int}, process::Command};
        #[unsafe(no_mangle)] pub unsafe extern "C" fn prova(count: c_int, words: *const *const c_char) -> c_int {
            let words: Vec<_> = (0..count as usize).map(|i| unsafe { CStr::from_ptr(*words.add(i)) }.to_str().unwrap()).collect();
            if words[1] == "esci" { std::process::exit(9) }
            let out = Command::new("cc").args(&words[1..]).env("K", "v").current_dir("/").output().unwrap();
            println!("{:?} {} {}", out.status.code(), String::from_utf8_lossy(&out.stdout), Command::new("manca").status().unwrap_err().kind());
            let library = unsafe { host::dlopen(c"/x/macro".as_ptr(), 1) };
            let answer: extern "C" fn() -> c_int = unsafe { std::mem::transmute(host::dlsym(library, c"risposta".as_ptr())) };
            answer()
        }
        """)
        let library = temp.root.appendingPathComponent("libprova.so")
        // Su Apple ogni libreria usa per prime le funzioni proprie; su Linux bisogna chiederlo.
        #if canImport(Darwin)
        let own: [String] = []
        #else
        let own = ["-C", "link-arg=-Wl,-Bsymbolic"]
        #endif
        let built = try Tool.run("rustc", own + ["--edition", "2024", "--crate-type", "cdylib", "-o", library.path, temp.root.appendingPathComponent("prova.rs").path])
        try #require(built.code == 0, "\(built.output)")
        let rust = try RustLibrary(library, entry: "prova"), box = Box()
        box.table = ProcessTable { launch in
            switch launch.program {
            case "cc": .init(startsOthers: false) { launch, _ in Self.say("\(launch.arguments.dropFirst().joined(separator: ",")) \(launch.environment["K"] ?? "-") \(FileManager.default.currentDirectoryPath)"); return 4 }
            case "rust": rust.program
            default: nil
            }
        }
        let answer: @convention(c) () -> Int32 = { 42 }
        RustLibrary.answer(with: box.table, plugins: .init(open: { path in
            box.note(path)
            return UnsafeMutableRawPointer(bitPattern: 1)!
        }, symbol: { _, name in name == "risposta" ? unsafeBitCast(answer, to: UnsafeMutableRawPointer.self) : nil }))
        let result = Self.output(box.table, ["rust", "a", "b"])
        #expect(result.code == 42 && result.text == "Some(4) a,b v / entity not found\n", "\(result)")
        #expect(box.notes == ["/x/macro"])
        #expect(Self.output(box.table, ["rust", "esci"]).code == 9)
        #expect(!box.table.isBusy)
    }
}

@Suite struct ProgramEnvironmentTests {
    /// Quelle con cui è partita l'app non spariscono mai: LiveContainer le rilegge in ogni momento.
    @Test func keepsTheVariablesOfTheApp() {
        let own = ["HOME": "/app", "TMPDIR": "/tmp/app", "LC_HOME_PATH": "/lc", "CFFIXED_USER_HOME": "/app", "PATH": "/bin"]
        let now = ProcessTable.variables(["HOME": "/altra", "TMPDIR": "/x", "LC_HOME_PATH": "/x", "CFFIXED_USER_HOME": "/x", "PATH": "/usr/bin", "CARGO": "c", "A=B": "no", "": "no"], over: own)
        #expect(now == ["HOME": "/app", "TMPDIR": "/tmp/app", "LC_HOME_PATH": "/lc", "CFFIXED_USER_HOME": "/app", "PATH": "/usr/bin", "CARGO": "c"])
        #expect(ProcessTable.variables([:], over: own) == own)
    }

    /// Chiamati per nome, rustc li avvierebbe con `fork`.
    @Test func rustcCallsTheLinkerByPath() {
        #expect(RustToolchain.adapted(["rustc", "-C", "strip=debuginfo", "a.rs"]) == ["rustc", "-Clinker=/usr/bin/cc", "-C", "strip=none", "a.rs"])
        #expect(RustToolchain.adapted(["rustc", "-Clinker=clang", "-Copt-level=3", "-C", "linker=/mio/ld", "--codegen=strip=symbols"]) == ["rustc", "-Clinker=/usr/bin/cc", "-Clinker=/usr/bin/clang", "-Copt-level=3", "-C", "linker=/mio/ld", "--codegen=strip=none"])
        #expect(RustToolchain.adapted(["rustc", "strip=x", "-C"]) == ["rustc", "-Clinker=/usr/bin/cc", "strip=x", "-C"] && RustToolchain.adapted([]).isEmpty)
    }
}
