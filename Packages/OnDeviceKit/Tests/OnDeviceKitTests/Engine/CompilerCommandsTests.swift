import Foundation
import XCTest
@testable import OnDeviceKit

/// `cc`, `ar` e gli altri comandi che rustc e i build script si aspettano. La traduzione qui la fa il clang del computer.
final class CompilerCommandsTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("comandi-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("sdk/usr/lib"), withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private final class Record: @unchecked Sendable { var clang: [[String]] = [], link: [[String]] = [] }
    private let record = Record()

    private func commands(clang: String? = nil) -> CompilerCommands {
        let env = BuildEnvironment(triple: "arm64-apple-ios17.0", sdk: folder.path + "/sdk", resourceDir: "/res", moduleCachePath: "/cache", pluginServerPath: "", pluginPath: "",
                                   linkPlatform: "ios", minOS: "17.0", sdkVersion: "27.2", clangRuntime: "/rt.a", compilerID: "prova")
        let record = record
        return CompilerCommands(env: env, clang: { words in
            record.clang.append(words)
            guard let clang else {
                if let at = words.firstIndex(of: "-o") { try? Data("tradotto".utf8).write(to: URL(fileURLWithPath: words[at + 1])) }
                return ToolResult(exitCode: 0, log: "")
            }
            // Gli header del motore non ci sono: si usano quelli del compilatore del computer.
            var words = words
            if let at = words.firstIndex(of: "-resource-dir") { words.removeSubrange(at...at + 1) }
            return try! Self.execute(clang, words)
        }, link: { record.link.append($0); return ToolResult(exitCode: 0, log: "avviso\n") }, scratch: folder.appendingPathComponent("tmp"))
    }

    @discardableResult private static func execute(_ program: String, _ words: [String]) throws -> ToolResult {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: program); process.arguments = words
        process.standardOutput = pipe; process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return ToolResult(exitCode: process.terminationStatus, log: String(decoding: data, as: UTF8.self))
    }

    private func tool(_ name: String) throws -> String {
        let places = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { "\($0)/\(name)" } + ["/usr/bin/\(name)"]
        return try XCTUnwrap(places.first { FileManager.default.isExecutableFile(atPath: $0) }, name)
    }

    private func write(_ text: String, _ name: String) throws { try Data(text.utf8).write(to: folder.appendingPathComponent(name)) }

    func testRealObjectsMakeArchivesOtherToolsAccept() throws {
        let commands = commands(clang: try tool("clang"))
        try write("int zeta(void){return 1;} int alfa(void){return 2;}", "uno.c")
        try write("#include \"testa.h\"\nint beta(void){return VALORE;} static int nascosta(void){return 3;} int usa(void){return nascosta();}", "un nome molto lungo per ar.c")
        try write("#define VALORE 7", "testa.h")
        for name in ["uno", "un nome molto lungo per ar"] {
            let answer = commands.run(["cc", "-O2", "-I", ".", "--target=arm64-apple-macosx", "-c", name + ".c", "-o", name + ".o"], folder: folder)
            XCTAssertEqual(answer.code, 0, answer.error)
        }
        XCTAssertEqual(commands.run(["ar", "cqD", "libprova.a", "uno.o"], folder: folder), .init())
        XCTAssertEqual(commands.run(["ar", "cq", "libprova.a", "un nome molto lungo per ar.o"], folder: folder), .init())
        XCTAssertEqual(commands.run(["ar", "s", "libprova.a"], folder: folder), .init())
        XCTAssertEqual(String(decoding: commands.run(["ar", "t", "libprova.a"], folder: folder).output, as: UTF8.self), "uno.o\nun nome molto lungo per ar.o\n")

        let library = folder.appendingPathComponent("libprova.a")
        XCTAssertEqual(try MachOFile(library).symbols().defined, ["_alfa", "_beta", "_usa", "_zeta"])
        let first = try Data(contentsOf: library)
        XCTAssertEqual(commands.run(["ranlib", "libprova.a"], folder: folder), .init())
        XCTAssertEqual(try Data(contentsOf: library), first, "riscrivere la libreria non deve cambiarla")

        #if os(Linux)
        let index = try Self.execute(try tool("llvm-nm"), ["--print-armap", library.path])
        XCTAssertTrue(index.succeeded, index.log)
        for line in ["_alfa in uno.o", "_beta in un nome molto lungo per ar.o", "_zeta in uno.o"] { XCTAssertTrue(index.log.contains(line), index.log) }
        XCTAssertTrue(try Self.execute(try tool("llvm-ar"), ["t", library.path]).log.contains("un nome molto lungo per ar.o"))
        #endif

        // `libtool` unisce anche il contenuto delle librerie.
        try write("int gamma_(void){return 4;}", "tre.c")
        XCTAssertEqual(commands.run(["cc", "-c", "tre.c"], folder: folder).code, 0)
        XCTAssertEqual(commands.run(["/usr/bin/libtool", "-static", "-o", "tutto.a", "libprova.a", "tre.o"], folder: folder), .init())
        XCTAssertEqual(try ArchiveWriter.read(Data(contentsOf: folder.appendingPathComponent("tutto.a"))).map(\.name), ["uno.o", "un nome molto lungo per ar.o", "tre.o"])
    }

    func testReplaceDeleteAndDamagedArchive() throws {
        let commands = commands()
        try write("a", "a.o"); try write("bb", "b.o")
        XCTAssertEqual(commands.run(["ar", "rcs", "l.a", "a.o", "b.o"], folder: folder), .init())
        try write("nuovo", "a.o")
        XCTAssertEqual(commands.run(["ar", "r", "l.a", "a.o"], folder: folder), .init())
        let file = folder.appendingPathComponent("l.a")
        let members = try ArchiveWriter.read(Data(contentsOf: file))
        XCTAssertEqual(members.map(\.name), ["a.o", "b.o"])
        XCTAssertTrue(members[0].data.starts(with: Data("nuovo".utf8)))
        XCTAssertEqual(commands.run(["ar", "d", "l.a", "a.o"], folder: folder), .init())
        XCTAssertEqual(try ArchiveWriter.read(Data(contentsOf: file)).map(\.name), ["b.o"])
        try Data(contentsOf: file).dropLast(3).write(to: file)
        XCTAssertEqual(commands.run(["ar", "t", "l.a"], folder: folder).code, 1)
        XCTAssertEqual(commands.run(["ar", "rcs", "m.a", "manca.o"], folder: folder).code, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("m.a").path))
        XCTAssertThrowsError(try ArchiveWriter.read(Data("testo".utf8)))
    }

    func testPreprocessorAnswersOnOutput() throws {
        // Così la crate `cc` capisce con quale compilatore parla.
        let commands = commands(clang: try tool("clang"))
        try write("#ifdef __clang__\nfamiglia clang\n#endif\n#ifdef __APPLE__\nsistema apple\n#endif\n", "prova.c")
        let answer = commands.run(["cc", "-E", "prova.c"], folder: folder), text = String(decoding: answer.output, as: UTF8.self)
        XCTAssertEqual(answer.code, 0, answer.error)
        XCTAssertTrue(text.contains("famiglia clang") && text.contains("sistema apple"), text)
        try write("int x = ;", "rotto.c")
        let broken = commands.run(["cc", "-c", "rotto.c"], folder: folder)
        XCTAssertNotEqual(broken.code, 0)
        XCTAssertTrue(broken.error.contains("rotto.c:1"), broken.error)
    }

    /// Il clang dell'app con un file `.S` risponde che è andata bene e non crea niente: era così che `aws-lc-sys` si fermava solo al momento di `ar`.
    func testAssemblyWithoutASeparateAssembler() throws {
        let real = try tool("clang"), base = commands(clang: real), record = record
        let commands = CompilerCommands(env: base.env, clang: { words in
            let source = words.last { !$0.hasPrefix("-") && ["S", "s"].contains(($0 as NSString).pathExtension) }
            if source != nil, words.contains("-c") { record.clang.append(words); return ToolResult(exitCode: 0, log: "") }
            return base.clang(words)
        }, link: base.link, scratch: base.scratch)
        try write("#define NOME(x) _##x\n#define TRE 3\n", "nomi.h")
        try write("#include \"nomi.h\"\n// un \"commento\"\n.text\n.globl NOME(tre)\n.p2align 2\nNOME(tre):\n\tmov x0, #(TRE * UNO) ; ret\n.section __TEXT,__const\n.asciz \"a\\n\"\n", "tre.S")
        try write(".text\n.globl _due\n_due:\n mov x0, #2\n ret\n", "due.s")
        let answer = commands.run(["cc", "-I.", "-DUNO=1", "-O3", "-march=armv8.4-a+sha3", "--param", "ssp-buffer-size=4", "-fvisibility=hidden", "-c", "tre.S", "-o", "tre.o"], folder: folder)
        XCTAssertEqual(answer.code, 0, answer.error)
        XCTAssertFalse(answer.error.contains("unused during"), answer.error)
        XCTAssertEqual(try MachOFile(folder.appendingPathComponent("tre.o")).symbols().defined, ["_tre"])
        XCTAssertEqual(commands.run(["cc", "-c", "due.s"], folder: folder).code, 0)
        XCTAssertEqual(try MachOFile(folder.appendingPathComponent("due.o")).symbols().defined, ["_due"])
        // Lo stesso codice che darebbe l'assemblatore vero.
        XCTAssertTrue(try Self.execute(real, ["-target", "arm64-apple-ios17.0", "-c", folder.path + "/due.s", "-o", folder.path + "/vero.o"]).succeeded)
        func text(_ name: String) throws -> String { try Self.execute(try tool("llvm-objdump"), ["-d", "--no-show-raw-insn", folder.path + "/" + name]).log.split(separator: "\n").dropFirst().joined(separator: "\n") }
        #if os(Linux)
        XCTAssertEqual(try text("due.o"), try text("vero.o"))
        #endif
        // Un errore resta un errore, con il nome del file vero.
        try write(".text\n istruzione_inventata x0\n", "rotto.S")
        let broken = commands.run(["cc", "-c", "rotto.S"], folder: folder)
        XCTAssertNotEqual(broken.code, 0); XCTAssertTrue(broken.error.contains("istruzione_inventata"), broken.error)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("tmp").path), [])
    }

    func testACompilerThatCreatesNothingHasFailed() throws {
        let base = commands()
        let silent = CompilerCommands(env: base.env, clang: { _ in ToolResult(exitCode: 0, log: "") }, link: base.link, scratch: base.scratch)
        try write("int a;", "a.c"); try write("vecchio", "a.o")
        let answer = silent.run(["cc", "-c", "a.c"], folder: folder)
        XCTAssertEqual(answer.code, 1); XCTAssertTrue(answer.error.contains("a.o"), answer.error)
        XCTAssertEqual(silent.run(["cc", "-fsyntax-only", "a.c"], folder: folder).code, 0)
        XCTAssertEqual(silent.run(["cc", "-c", "a.c", "-o", "/dev/null"], folder: folder).code, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: "/dev/null"))
    }

    func testEngineOptionsWin() throws {
        _ = commands().run(["c++", "-arch", "arm64", "-isysroot", "/altro", "-mmacosx-version-min=11.0", "-DX=1", "-Iinc", "-c", "a.cc"], folder: folder)
        let words = try XCTUnwrap(record.clang.first)
        XCTAssertFalse(words.contains("/altro")); XCTAssertFalse(words.contains("-arch")); XCTAssertFalse(words.contains { $0.contains("macosx") })
        XCTAssertTrue(words.contains("arm64-apple-ios17.0")); XCTAssertTrue(words.contains("-I\(folder.path)/inc")); XCTAssertTrue(words.contains("-DX=1"))
        XCTAssertTrue(words.contains("/res/c++/v1"))
        XCTAssertEqual(Array(words.suffix(2)), ["-o", folder.path + "/a.o"])
    }

    func testLinkAsRustcAsksForIt() throws {
        // Gli argomenti con cui rustc collega un build script.
        try write("-target\narm64-apple-ios17.0\nmain.o\n\"con spazio.o\"\n-lSystem\n-liconv\n-lc\n-framework\nSecurity\n-L\nlibs\n-lmia\n-Wl,-dead_strip\n-nodefaultlibs\n-o\nbuild-script\n", "args")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("libs"), withIntermediateDirectories: true)
        try write("", "libs/libmia.a")
        let answer = commands().run(["cc", "@args"], folder: folder)
        XCTAssertEqual(answer, .init(error: "avviso\n"))
        let words = try XCTUnwrap(record.link.first)
        XCTAssertFalse(words.contains("-dylib"))
        XCTAssertTrue(words.contains(folder.path + "/con spazio.o")); XCTAssertTrue(words.contains("-lmia")); XCTAssertTrue(words.contains("-L\(folder.path)/libs")); XCTAssertTrue(words.contains("-dead_strip"))
        // Nell'SDK di prova non ci sono: si cercheranno all'avvio.
        XCTAssertFalse(words.contains("-liconv")); XCTAssertFalse(words.contains("Security"))
        XCTAssertEqual(Array(words.suffix(2)), ["-o", folder.path + "/build-script"])

        try write("int f;", "f.c")
        _ = commands().run(["cc", "-dynamiclib", "f.c", "-o", "libf.dylib"], folder: folder)
        XCTAssertEqual(record.clang.count, 1)
        let library = record.link[1]
        XCTAssertTrue(library.contains("-dylib"))
        XCTAssertTrue(library.contains(record.clang[0].last!), "l'oggetto intermedio va collegato")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("tmp").path), [])
    }

    func testXcrunAndUnknownPrograms() {
        let commands = commands()
        XCTAssertEqual(String(decoding: commands.run(["xcrun", "--show-sdk-path", "--sdk", "iphoneos"], folder: folder).output, as: UTF8.self), folder.path + "/sdk\n")
        XCTAssertEqual(String(decoding: commands.run(["xcrun", "--sdk", "iphoneos", "--find", "clang"], folder: folder).output, as: UTF8.self), "/usr/bin/clang\n")
        XCTAssertEqual(commands.run(["xcrun", "--find", "cmake"], folder: folder).code, 72)
        XCTAssertEqual(String(decoding: commands.run(["xcrun", "clang", "--version"], folder: folder).output, as: UTF8.self).hasPrefix("Apple clang"), true)
        XCTAssertTrue(CompilerCommands.isKnown("cc")); XCTAssertTrue(CompilerCommands.isKnown("/usr/bin/ar"))
        XCTAssertFalse(CompilerCommands.isKnown("cmake")); XCTAssertFalse(CompilerCommands.isKnown("/progetto/cc"))
        XCTAssertNotEqual(commands.run(["cc"], folder: folder).code, 0)
    }
}
