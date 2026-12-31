import Foundation
import Testing
@testable import OnDeviceKit

/// Che cosa resta di una compilazione non riuscita: il motivo, il log e i file da togliere.
struct FailureTests {
    /// Ciò che si vede sullo schermo di quello che scrive cargo.
    private func shown(_ text: String, _ log: CargoLog) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: false).flatMap { log.take(String($0)) }.compactMap { if case .log(let line) = $0 { line } else { nil } }
    }

    /// Come nell'app: `ar` non trova un oggetto, dopo migliaia di righe che non dicono niente.
    @Test func findsTheReasonInsideABuildScript() {
        let noise = (0..<6000).map { "  cargo:rerun-if-env-changed=CFLAGS_\($0)\n  CFLAGS_\($0) = None\n  exit status: 0" }.joined(separator: "\n")
        let log = CargoLog(), lines = shown("""
           Compiling libc v0.2.189
        warning: aws-lc-sys@0.43.0: Building with: CC
        error: failed to run custom build command for `aws-lc-sys v0.43.0`

        Caused by:
          process didn't exit successfully: `/a b/build-script-main` (exit status: 1)
          --- stdout
        \(noise)
          cargo:warning=ar: error: /private/var/mobile/Containers/Data/x/out/bignum_add.o: No such file or directory
          exit status: 1

          --- stderr


          error occurred in cc-rs: command did not execute successfully (status code exit status: 1): "ar" "cq" "/private/var/x.a"

        warning: build failed, waiting for other jobs to finish...
        """, log)
        #expect(lines.count < 16, "\(lines.count)")
        #expect(lines.contains("ar: error: /private/var/mobile/Containers/Data/x/out/bignum_add.o: No such file or directory"))
        #expect(lines.contains { $0.contains("18001 righe") } && lines.contains { $0.hasPrefix("error occurred in cc-rs") }, "\(lines)")
        #expect(log.reason == "ar: error: bignum_add.o: No such file or directory" && log.crate?.name == "aws-lc-sys" && log.crate?.version == "0.43.0", "\(log.reason ?? "-")")
        #expect(!log.isStandardDamaged)
    }

    @Test func findsTheReasonInTheCode() {
        let log = CargoLog(), lines = shown("""
        error[E0425]: cannot find value `mancante` in this scope
         --> src/lib.rs:1:23
        error: could not compile `nucleo` (lib) due to 1 previous error
        """, log)
        #expect(lines.count == 3 && log.reason == "error[E0425]: cannot find value `mancante` in this scope" && log.crate?.name == "nucleo" && log.crate?.version == nil)
        let panic = CargoLog()
        _ = shown("  --- stderr\n  thread 'main' panicked at build.rs:3:5:\n  manca il file dei dati\n  note: run with `RUST_BACKTRACE=1`", panic)
        #expect(panic.reason == "thread 'main' panicked at build.rs:3:5:\nmanca il file dei dati", "\(panic.reason ?? "-")")
        // Fermato a metà, senza un messaggio: mai una riga qualunque di ciò che stava scrivendo.
        let silent = CargoLog(), seen = shown("""
        warning: aws-lc-sys@0.43.0: Compilation of 'c11.c' succeeded - Ok(["/private/x"]).
        error: failed to run custom build command for `aws-lc-sys v0.43.0`

        Caused by:
          process didn't exit successfully: `/a/build-script-main` (exit status: 134)
          --- stdout
          cargo:rerun-if-env-changed=CC
          CC = None
        """, silent)
        #expect(silent.reason == "il build script si è fermato all'improvviso senza dire perché" && !seen.contains { $0.contains("succeeded") || $0.contains("CC = None") }, "\(seen)")
        let stopped = CargoLog()
        _ = shown("  process didn't exit successfully: `/a/b` (exit status: 134)\n  --- stderr\n  error: build_script_main: il programma ha letto o scritto dove non poteva, in getenv", stopped)
        #expect(stopped.reason == "error: build_script_main: il programma ha letto o scritto dove non poteva, in getenv")
        let broken = CargoLog()
        _ = shown("error[E0463]: can't find crate for `std`", broken)
        #expect(broken.isStandardDamaged && CargoLog().reason == nil)
        #expect(CargoLog.crate(in: "could not compile `../../via` (lib)") == nil && CargoLog.crate(in: "could not compile `a/b`") == nil && CargoLog.crate(in: "error: altro") == nil)
    }

    @Test func recognisesErrors() {
        for line in ["error: x", "  error[E0425]: x", "/a/b.swift:3:4: error: x", "ld64.lld: error: undefined", "a.c:1:2: fatal error: 'x.h' file not found", "thread 'main' panicked at a.rs"] { #expect(LogText.isError(line), "\(line)") }
        for line in ["Compiling thiserror v2.0.19", "Compilo errore: 3 file", "terror: x", "0 errori", "warning: x"] { #expect(!LogText.isError(line), "\(line)") }
        #expect(LogText.isWarning("a.swift:1:2: warning: x") && !LogText.isWarning("awarning"))
        #expect(LogText.short("ar: error: /a/b c/d.o: manca") == "ar: error: b c/d.o: manca" && LogText.short("due e/o tre") == "due e/o tre" && LogText.short(String(repeating: "a", count: 400)).count == 301)
    }

    @Test func keepsTheLogOnDisk() throws {
        let temp = try TempProject([:]), url = temp.root.appendingPathComponent("a/log.txt")
        let log = try LogFile(url, header: ["ActionsRunner 1", ""])
        log.write(.stage(.compile)); log.write(.log("uno\ndue")); log.write(.detail("nascosto")); log.write(.warning("attento"))
        var found = try #require(LogFile.read(url, last: 10))
        #expect(found.lines == ["ActionsRunner 1", "== Compilazione", "uno", "due", "nascosto", "avviso: attento"] && !found.isFinished)
        // Chiusa a metà: si completa alla riapertura.
        LogFile.append(["segnale 11"], outcome: "l'app si è chiusa", to: url)
        found = try #require(LogFile.read(url, last: 2))
        #expect(found.lines == ["segnale 11", "== Fine: l'app si è chiusa"] && found.isFinished)
        let again = try LogFile(url, header: [])
        again.finish("errore\nsu due righe")
        #expect(LogFile.read(url, last: 9)?.lines == ["== Fine: errore su due righe"])
        #expect(LogFile.read(temp.root.appendingPathComponent("manca"), last: 1) == nil)
    }

    /// L'IPA già compilato si ritrova alla riapertura, finché è proprio quello.
    @Test func remembersTheLastIPA() throws {
        let temp = try TempProject(["IPA/Demo.ipa": "uno", "IPA/Altra.ipa": "due"]), folder = temp.root.appendingPathComponent("IPA"), ipa = folder.appendingPathComponent("Demo.ipa")
        let store = BuiltAppStore(file: temp.root.appendingPathComponent("ipa.json"), folder: folder), now = Date()
        func add(_ name: String, _ version: String, age: Double) throws {
            let url = folder.appendingPathComponent("\(name).ipa")
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: url.path)
            store.add(BuildOutput(ipa: url, bundleIdentifier: "it.\(name)", displayName: name, version: version, app: temp.root), target: name, configuration: "Release")
        }
        #expect(store.apps().isEmpty)
        try add("Demo", "1", age: 100)
        try add("Altra", "1", age: 50)
        #expect(store.apps().map(\.target) == ["Altra", "Demo"])
        try add("Demo", "2", age: 10)
        #expect(store.apps().map(\.version) == ["2", "1"] && store.apps()[0].bundleIdentifier == "it.Demo" && store.url(of: store.apps()[0]) == ipa)
        // Sostituito da qualcun altro, poi cancellato.
        try Data("tre".utf8).write(to: ipa)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(60)], ofItemAtPath: ipa.path)
        #expect(store.apps().map(\.target) == ["Altra"])
        try FileManager.default.removeItem(at: folder)
        #expect(store.apps().isEmpty)
    }

    /// Chi aveva compilato con una versione precedente ha solo il log.
    @Test(arguments: [("riuscita", "Demo.ipa", 1.0, true), ("non riuscita", "Demo.ipa", 1, false), ("riuscita", "Manca.ipa", 1, false), ("riuscita", "../Demo.ipa", 1, false), ("riuscita", "Demo.ipa", 4000, false)])
    func findsTheIPAFromTheLog(outcome: String, name: String, age: Double, isFound: Bool) throws {
        let temp = try TempProject(["IPA/Demo.ipa": "uno"]), folder = temp.root.appendingPathComponent("IPA"), url = temp.root.appendingPathComponent("log/l.txt")
        let store = BuiltAppStore(file: temp.root.appendingPathComponent("ipa.json"), folder: folder)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: folder.appendingPathComponent("Demo.ipa").path)
        let log = try LogFile(url, header: ["ActionsRunner"])
        log.write(.stage(.package)); log.write("Creato \(name)"); log.finish(outcome)
        store.recover(from: url)
        #expect(store.apps().map(\.fileName) == (isFound ? ["Demo.ipa"] : []))
        #expect(!isFound || store.apps()[0].target == "Demo" && store.apps()[0].bundleIdentifier == nil)
    }

    /// Prima il log si fermava a 5.000 righe: mancava proprio la fine.
    @Test func neverLosesTheEnd() {
        var lines: [Int] = [], omitted = 0
        for number in 1...20_000 {
            lines.append(number)
            LogWindow.trim(&lines, omitted: &omitted) { -$0 }
        }
        #expect(lines.count <= LogWindow.limit && lines.last == 20_000 && Array(lines.prefix(500)) == Array(1...500))
        #expect(lines[500] == -omitted && lines.filter { $0 < 0 }.count == 1)
        #expect(omitted + lines.count - 1 == 20_000 && Array(lines[501...]) == Array((500 + omitted + 1)...20_000))
    }

    @Test func removesOnlyTheDamagedPackage() throws {
        let target = "rust/progetto/core/target", home = "cargo/registry"
        let damaged = ["\(target)/release/build/aws-lc-sys/24c6/out/a.o", "\(target)/aarch64-apple-ios/release/build/aws-lc-sys/966/out/b.o", "\(target)/debug/.fingerprint/aws-lc-sys-0123456789abcdef/x",
                       "\(target)/debug/deps/libaws_lc_sys-0123456789abcdef.rlib", "\(home)/src/indice/aws-lc-sys-0.43.0/lib.rs", "\(home)/cache/indice/aws-lc-sys-0.43.0.crate"]
        let good = ["\(target)/CACHEDIR.TAG", "\(target)/release/build/aws-lc-rs/1/out/a.o", "\(target)/debug/deps/libaws_lc_sys_altro-0123456789abcdef.rlib", "\(home)/src/indice/aws-lc-sys-0.41.0/lib.rs", "rust/progetto/core/src/build/aws-lc-sys/mio.rs"]
        let temp = try TempProject(Dictionary(uniqueKeysWithValues: (damaged + good).map { ($0, "12345") }))
        let work = temp.root.appendingPathComponent("rust")
        let list = BuildLeftover.rust(script: "build-rust.sh", crate: ("aws-lc-sys", "0.43.0"), work: work, copy: work.appendingPathComponent("progetto"), home: temp.root.appendingPathComponent("cargo"), standard: nil, isStandardDamaged: false)
        #expect(list.map(\.title) == ["aws-lc-sys 0.43.0", "Tutto ciò che build-rust.sh ha compilato", "Pacchetti scaricati da cargo"] && list.map(\.isSuspect) == [true, false, false])
        #expect(list[0].bytes == 30, "\(list[0].bytes)")
        try list[0].remove()
        func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: temp.root.appendingPathComponent(path).path) }
        #expect(!damaged.contains(where: exists) && good.allSatisfy(exists), "\(damaged.filter(exists)) \(good.filter { !exists($0) })")
        #expect(!list[0].exists && list[1].exists && FileTree.allFiles(in: temp.root).allSatisfy { !$0.0.contains(".tolto-") })
        try list[1].remove(); try list[2].remove()
        #expect(!exists("rust") && !exists("cargo/registry") && exists("cargo"))
        #expect(BuildLeftover.rust(script: "a.sh", crate: nil, work: work, copy: work, home: nil, standard: nil, isStandardDamaged: false).isEmpty)
    }

    @Test func keepsAssemblyTogether() {
        // Salti fra simboli: in un file C sarebbero blocchi separati, e clang li rifiuta.
        let text = ".text\n.globl _uno\n_uno: b.eq _due\n ldr x0, =_tre // _due\n.globl _due\n_due: ret %% _tre: .asciz \"_due\"\n1: b 1b\n"
        #expect(Assembly.joined(text) == ".text\n.globl _uno\n_uno: b.eq Lodk$_due\n ldr x0, =Lodk$_tre // _due\n.globl _due\nLodk$_due: ret %% Lodk$_tre: .asciz \"_due\"\n1: b 1b\n_due = Lodk$_due\n_tre = Lodk$_tre\n", "\(Assembly.joined(text))")
        #expect(!Assembly.keepsTogether(".subsections_via_symbols\n") && Assembly.joined("_a: ret\n") == "_a: ret\n")
        // Dentro a una macro i nomi cambiano a ogni uso: restano com'erano.
        let macro = ".macro M n\n_f\\n: ret\nfisso: ret\n.endm\n_a: b fisso\n"
        #expect(Assembly.joined(macro) == macro)
    }
}
