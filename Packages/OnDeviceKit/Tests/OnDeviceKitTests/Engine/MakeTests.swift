import Foundation
import Testing
@testable import OnDeviceKit

/// `make` del motore, confrontato con quello vero quando c'è.
@Suite struct MakeTests {
    private struct Outcome: Equatable { var output: String, code: Int32, files: [String: String] }

    private static let sources = ["src/a.c": "A\n", "src/b.c": "B\n", "src/sotto/c.c": "C\n", "src/comune.h": "H\n", "config.mk": "NOME ?= dal-file\nEXTRA = $(NOME)-extra\n", "lib/Makefile": "tutto: ; @echo in $(notdir $(CURDIR)) V=$(V) $(MAKELEVEL)\n"]

    static let cases: [(make: String, arguments: [[String]])] = [
        ("""
        # Modelli, variabili automatiche, cartelle e dipendenze.
        B = build
        SRC := $(wildcard src/*.c) src/sotto/c.c
        OBJ = $(patsubst src/%.c,$(B)/%.o,$(SRC))
        tutto: $(B)/lib.a
        $(B)/lib.a: $(OBJ)
        \trm -f $@
        \tcat $^ > $@
        $(B)/%.o: src/%.c src/*.h | $(B)
        \t@mkdir -p $(dir $@)
        \tcat $< > $@ # $(@F) $(@D) $(<F) $*
        $(B):
        \tmkdir -p $(B)
        clean:
        \trm -rf $(B)
        .PHONY: tutto clean
        """, [[], [], ["clean"], ["build/a.o"], ["build/a.o"], ["-s", "B=altro"]]),
        ("""
        A = uno
        C := $(A) due
        A += tre # un commento
        D ?= quattro
        A ?= no
        LISTA = z.c a.c \\
                m.S a.c
        define CORPO
        @echo prima riga $(1)
        @echo seconda riga $@
        endef
        stampa = [$(1)+$(2)]
        tutto:
        \t@echo "$(A) / $(C) / $(D)"
        \t@echo $(LISTA:.c=.o) $(LISTA:%.S=%.x) $(sort $(LISTA)) $(words $(LISTA)) $(word 2,$(LISTA)) $(wordlist 2,3,$(LISTA))
        \t@echo $(filter %.c,$(LISTA)) - $(filter-out a.c %.S,$(LISTA)) - $(firstword $(LISTA)) $(lastword $(LISTA))
        \t@echo $(dir x/y/z.c w.c) $(notdir x/y/z.c w.c) $(basename x.y/z.tar.gz w) $(suffix x.y/z.tar.gz w) $(addprefix -I,a b) $(addsuffix /,a b) $(join a b c,1 2)
        \t@echo $(subst a,o,banana) "$(strip   x    y  )" $(findstring ana,banana)$(findstring zz,banana) $(if $(NIENTE),si,no) $(if $(A),si,no) $(or ,$(NIENTE),x) "$(and a,b)"
        \t@echo $(foreach n,1 2 3,$(call stampa,$(n),$(n)$(n))) $(origin A) $(origin CC) $(origin NIENTE) $(flavor A) $(flavor C)
        \t$(CORPO)
        \t@echo $$((1 + 2)) $$HOME '$$x' $(shell echo a; echo b) $(value LISTA)
        """, [[], ["A=comando"]]),
        ("""
        include config.mk
        -include manca.mk
        MODO = rilascio
        ifeq ($(MODO),rilascio)
          OPZIONI = -O2
        else ifeq ($(MODO),prova)
          OPZIONI = -O0
        else
          OPZIONI = ?
        endif
        ifneq "$(MODO)" "rilascio"
        OPZIONI += -g
        endif
        ifdef SPECIALE
        OPZIONI += speciale
        ifndef NIENTE
        OPZIONI += annidato
        endif
        endif
        tutto: OPZIONI += solo-qui
        tutto: figlio
        \t@echo $(OPZIONI) $(EXTRA)
        figlio:
        \t@echo figlio $(OPZIONI)
        solo:
        \t@echo solo $(OPZIONI)
        """, [[], ["MODO=prova"], ["MODO=x", "SPECIALE=1"], ["solo", "NOME=mio"]]),
        ("""
        export VISTA = si
        NASCOSTA = no
        tutto:
        \t@echo "[$$VISTA] [$$NASCOSTA]"
        \tcd src && ls | head -1
        \t@ls *.mk
        \t-@false
        \t@for x in a b; do \\
        \t  echo $$x; \\
        \tdone
        \t$(MAKE) -C lib V=7 --no-print-directory
        """, [[]]),
        ("""
        tutto: a.out b.out
        %.out: src/%.c
        \tcp $< $@
        a.out: src/comune.h
        bin/lib%.z: %.c
        \techo mai
        rotto: src/a.c
        \t@echo prima
        \t@exit 3
        \t@echo mai
        dopo: rotto
        \t@echo mai
        manca: non-esiste.x
        $(OGGETTI): ; @echo niente
        uno due: src/a.c ; @echo $@ da $<
        x.fin y.fin: %.fin: src/comune.h ; @echo $* $@ > $@
        """, [[], [], ["rotto"], ["dopo"], ["manca"], ["nessuno"], ["uno", "due"], ["x.fin", "y.fin"], ["x.fin"]]),
        ("""
        PROGRAMMI = alfa beta
        alfa_FILE = src/a.c
        beta_FILE = src/b.c src/sotto/c.c
        tutto: $(PROGRAMMI)
        define MODELLO
        $(1): $$($(1)_FILE)
        \tcat $$^ > $$@
        endef
        $(foreach p,$(PROGRAMMI),$(eval $(call MODELLO,$(p))))
        """, [[], []]),
        ("""
        # Il primo modello adatto, e una catena di due passi.
        tutto: src/a.fin
        %.fin: %.mezzo
        \tcat $< $< > $@
        %.mezzo: %.c
        \tcp $< $@
        .SECONDARY:
        """, [[], []]),
    ]

    private static func write(_ temp: TempProject, _ make: String) throws -> URL {
        for (path, text) in sources { try temp.write("p/\(path)", text) }
        try temp.write("p/Makefile", make + "\n")
        // Le date non devono dipendere da quanto è veloce la scrittura.
        for (_, url) in FileTree.allFiles(in: temp.root) { try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -100)], ofItemAtPath: url.path) }
        return temp.root.appendingPathComponent("p").resolvingSymlinksInPath()
    }
    private static func contents(_ root: URL) -> [String: String] { Dictionary(FileTree.allFiles(in: root).map { ($0.0, (try? String(contentsOf: $0.1, encoding: .utf8)) ?? "?") }, uniquingKeysWith: { a, _ in a }) }
    private static func clean(_ text: String) -> String {
        text.replacingOccurrences(of: #"/Applications/\S*/usr/bin/make"#, with: "make", options: .regularExpression).replacingOccurrences(of: "`", with: "'").replacingOccurrences(of: "/usr/bin/make", with: "make").replacingOccurrences(of: #"make\[\d+\]"#, with: "make", options: .regularExpression).replacingOccurrences(of: #"\[Makefile:\d+: "#, with: "[", options: .regularExpression)
    }

    private static func mine(_ root: URL, _ arguments: [String]) throws -> Outcome {
        let output = ShellOutput(), files = ShellFiles(root: root, shadow: root, writable: [root], temporary: root.deletingLastPathComponent())
        let shell = ShellInterpreter(files: files, folder: root, environment: ["HOME": "/casa", "PATH": "/usr/bin:/bin"])
        let code = try MakeTool.run(arguments, shell, ShellStreams(input: ShellInput(), output: output, error: ShellOutput()))
        return Outcome(output: clean(String(decoding: output.data, as: UTF8.self)), code: code, files: contents(root))
    }

    @Test(arguments: cases.indices) func matchesMake(_ index: Int) throws {
        #if os(macOS) || os(Linux)
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/make") else { return }
        let (make, runs) = Self.cases[index], a = try TempProject(), b = try TempProject()
        let first = try Self.write(a, make), second = try Self.write(b, make)
        for arguments in runs {
            let process = Process(), pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/make")
            process.arguments = arguments
            process.currentDirectoryURL = second
            process.environment = ["HOME": "/casa", "PATH": "/usr/bin:/bin", "LC_ALL": "C"]
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let wanted = Outcome(output: Self.clean(String(decoding: data, as: UTF8.self)), code: process.terminationStatus, files: Self.contents(second))
            let found = try Self.mine(first, arguments)
            #expect(found.output == wanted.output, "\(index) \(arguments)")
            #expect(found.code == wanted.code && found.files == wanted.files, "\(index) \(arguments) \(found.files.keys.sorted()) \(wanted.files.keys.sorted())")
        }
        #endif
    }

    /// `make` si ferma; qui prima si chiudeva l'app, perché finiva lo spazio del thread.
    @Test(arguments: ["X = $(X) b\na: ; echo $(X)", "X = $(Y)\nY = $(Z)\nZ = a $(X)\na: ; echo $(X)", "f = $(call g,$(1))\ng = $(X)\nX = $(call f,1)\na: ; echo $(X)"]) func stopsAtVariablesThatContainThemselves(_ make: String) throws {
        let temp = try TempProject()
        #expect(try Self.mine(try Self.write(temp, make), []).code == 2)
    }

    /// Da un thread delle attività in background, che ha poco spazio.
    @Test func deepScriptsDoNotRunOutOfStack() async throws {
        let temp = try TempProject(), root = try Self.write(temp, "N ?= 0\nf = $(if $(word $(1),$(L)),$(call f,$(words x $(wordlist 1,$(1),$(L)))),$(1))\nL = \(String(repeating: "x ", count: 60))\na: ; @echo $(call f,1)")
        #expect(try Self.mine(root, []).output == "61\n")
        // Una funzione che richiama se stessa si ferma con un messaggio.
        let files = ShellFiles(root: root, shadow: root, writable: [root], temporary: root), shell = ShellInterpreter(files: files, folder: root, environment: [:])
        #expect(throws: ShellUnsupported.self) { try shell.run(try ShellParser.parse("f() { if true; then for x in a; do f; done; fi; }; f"), streams: ShellStreams(input: ShellInput(), output: ShellOutput(), error: ShellOutput())) }
    }

    /// Chi interrompe la compilazione ferma anche uno script su un thread a parte.
    @Test func cancellingStopsAScript() async throws {
        let temp = try TempProject(), root = temp.root
        let task = Task.detached {
            let shell = ShellInterpreter(files: ShellFiles(root: root, shadow: root, writable: [root], temporary: root), folder: root, environment: [:])
            return try shell.run(try ShellParser.parse("while true; do :; done"), streams: ShellStreams(input: ShellInput(), output: ShellOutput(), error: ShellOutput()))
        }
        // Da un thread a parte: con tanti test insieme le attività aspettano il loro turno, e il ciclo finirebbe prima.
        Thread { usleep(50_000); task.cancel() }.start()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }

    /// `cp` dà la data di adesso, `cp -p` tiene quella vecchia: `make` decide da lì che cosa rifare.
    @Test func copiesHaveTodaysDate() throws {
        let temp = try TempProject(["a": "a"]), root = temp.root, old = Date(timeIntervalSinceNow: -10_000), fm = FileManager.default
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: root.appendingPathComponent("a").path)
        let shell = ShellInterpreter(files: ShellFiles(root: root, shadow: root, writable: [root], temporary: root), folder: root, environment: [:])
        #expect(try shell.run(try ShellParser.parse("cp a b"), streams: ShellStreams(input: ShellInput(), output: ShellOutput(), error: ShellOutput())) == 0)
        let date = try #require(try fm.attributesOfItem(atPath: root.appendingPathComponent("b").path)[.modificationDate] as? Date)
        #expect(abs(date.timeIntervalSinceNow) < 60)
    }

    @Test func saysWhatItCannotRead() throws {
        for make in ["VPATH = src\na: ; true", "a:: b\n\ttrue", ".ONESHELL:\na: ; true", "vpath %.c src\na: ; true", "a: $(guile 1)\n", "ifeq (a,b)\na: ; true"] {
            let temp = try TempProject(), root = try Self.write(temp, make)
            #expect(throws: ShellUnsupported.self, "\(make)") { try Self.mine(root, []) }
        }
        let temp = try TempProject(), root = try Self.write(temp, "a: ; true")
        #expect(throws: ShellUnsupported.self) { try Self.mine(root, ["-n"]) }
    }

    /// Una libreria collegata con `-l` nasce dal Makefile: il motore la crea, la rifà quando cambiano i sorgenti e usa gli header preparati su GitHub.
    @Test func buildsTheLibrariesOfTheProject() async throws {
        let setup = try BuildTests.Setup(try TempProject([
            "ios/project.yml": """
            {"name": "App", "targets": {"App": {"type": "application", "platform": "iOS", "sources": ["App"], "settings": {"base": {
              "PRODUCT_BUNDLE_IDENTIFIER": "it.prova.app", "LIBRARY_SEARCH_PATHS": ["$(PROJECT_DIR)/../build/ios", "$(PROJECT_DIR)/deps/lib"], "HEADER_SEARCH_PATHS": ["$(SRCROOT)/../core", "$(SRCROOT)/deps/include"],
              "OTHER_LDFLAGS": ["$(inherited)", "-lmotore", "-lz", "-lc++"]}}}}}
            """,
            "ios/App/App.swift": "@main struct App {}", "core/uno.c": "int uno;", "core/due.c": "int due;", "core/uno.h": "int uno;",
            "Makefile": """
            CC = xcrun --sdk iphoneos clang -arch arm64 -isysroot $(shell xcrun --sdk iphoneos --show-sdk-path)
            OBJ = $(patsubst %.c,build/ios/%.o,$(wildcard core/*.c))
            ios-lib: build/ios/libmotore.a
            build/ios/%.o: %.c
            \t@mkdir -p $(dir $@)
            \t$(CC) -O2 -Icore -Iios/deps/include -c $< -o $@
            build/ios/libmotore.a: $(OBJ)
            \trm -f $@
            \txcrun --sdk iphoneos libtool -static -o $@ $(OBJ)
            """,
        ]))
        let project = try setup.temp.load(), target = try #require(project.targets.first)
        #expect(target.binaries.map(\.name) == ["libmotore.a"] && target.binaries[0].linkedAs == "motore" && target.binaries[0].alternatives.count == 3)
        #expect(project.missingHeaderFolders(of: target) == ["ios/deps/include"])
        #expect(BinaryRecipe.find(for: target.binaries[0], in: project.root)?.goal == "build/ios/libmotore.a")
        #expect(project.gaps(for: "App", binaries: nil, prepared: nil).isEmpty)
        // La richiesta per GitHub invece la nomina, con gli altri posti in cui può stare.
        let request = try project.preparationRequest(for: target, binaries: nil, platform: .device)
        #expect(request.files == ["build/ios/libmotore.a"] && request.headers == ["ios/deps/include"] && request.alternatives?["build/ios/libmotore.a"]?.contains("ios/deps/lib/libmotore.a") == true)

        // Su GitHub la libreria può finire in un altro dei posti indicati: la raccolta la trova, e con lei i suoi header.
        let mac = try TempProject(["build/ios/vuoto": "", "ios/deps/include/slirp/slirp.h": "int s;", "ios/deps/include/note.txt": "x"]), out = try TempProject()
        try mac.write("ios/deps/lib/libmotore.a", PreparationTests.machO(1))
        for file in try project.preparationFiles(for: "App", binaries: nil) { try mac.write(file.path, file.text) }
        _ = try PreparationTests.run("git", ["init", "-q"], in: mac.root, temp: out.root)
        let collected = try PreparationTests.run("python3", ["-I", ".github/actionsrunner/collect.py", ".github/actionsrunner/request.json", out.root.appendingPathComponent("esito").path], in: mac.root, temp: out.root)
        #expect(collected.code == 0, "\(collected.output)")
        #expect(Set(FileTree.allFiles(in: out.root.appendingPathComponent("esito/files")).map(\.0)) == ["build/ios/libmotore.a", "ios/deps/include/slirp/slirp.h"])

        setup.fake.object = PreparationTests.machO(1)
        func compiled() -> [String] { setup.fake.native.flatMap { $0 }.filter { $0.hasSuffix(".c") }.map { ($0 as NSString).lastPathComponent } }
        do { _ = try await setup.build() } catch { Issue.record("\(error) \(setup.events.warnings)"); return }
        #expect(compiled().sorted() == ["due.c", "uno.c"])
        let link = try #require(setup.fake.calls.last { $0.contains { $0.hasSuffix("/libmotore.a") } })
        #expect(!link.contains("-lmotore") && !setup.events.warnings.contains { $0.contains("motore") })
        // Niente da rifare, poi solo il file cambiato, poi tutto perché è cambiato un header.
        let before = compiled().count
        _ = try await setup.build()
        #expect(compiled().count == before)
        try setup.temp.write("core/due.c", "int due = 2;")
        _ = try await setup.build()
        #expect(compiled().dropFirst(before) == ["due.c"])
        try setup.temp.write("core/uno.h", "extern int uno;")
        _ = try await setup.build()
        #expect(compiled().dropFirst(before + 1).sorted() == ["due.c", "uno.c"])
        #expect(!FileManager.default.fileExists(atPath: setup.temp.root.appendingPathComponent("build").path))
    }

    @Test func namesTheLibrariesItCannotMake() async throws {
        let setup = try BuildTests.Setup(try TempProject([
            "project.yml": """
            {"name": "App", "targets": {"App": {"type": "application", "platform": "iOS", "sources": ["App"], "settings": {"base": {"PRODUCT_BUNDLE_IDENTIFIER": "it.prova.app",
              "LIBRARY_SEARCH_PATHS": "$(SRCROOT)/libs", "OTHER_LDFLAGS": "-lsqlite3 -lz.1 -lresolv -liconv -lmotore -lglib-2.0 -framework UIKit -force_load $(SRCROOT)/libs/tutta.a"}}}}}
            """, "App/App.swift": "@main struct App {}"]))
        let error = await #expect(throws: BuildFailure.self) { try await setup.build() }
        guard case .missingBinaries(let missing)? = error else { Issue.record("\(String(describing: error))"); return }
        #expect(missing.map(\.name) == ["libmotore.a", "libglib-2.0.a", "tutta.a"])
        #expect(setup.fake.calls.isEmpty)
        #expect(OnDeviceError.describe(error!).contains("Prepara con GitHub"))
        #expect(try setup.temp.load().gaps(for: "App", binaries: nil, prepared: nil).first?.names == ["libmotore.a", "libglib-2.0.a", "tutta.a"])
    }

    /// Un progetto vero: gli stessi comandi che eseguirebbe `make -n`. `ONDEVICE_MAKE`: cartella, `ONDEVICE_MAKE_GOAL`: bersaglio.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ONDEVICE_MAKE"] != nil)) func plansARealMakefile() throws {
        let environment = ProcessInfo.processInfo.environment, root = URL(fileURLWithPath: environment["ONDEVICE_MAKE"]!), temp = try TempProject()
        let files = ShellFiles(copyOf: ShellFiles(root: root, shadow: temp.root, writable: [], temporary: temp.root), at: root), output = ShellOutput()
        let env = BuildEnvironment(triple: "arm64-apple-ios17.0", sdk: "/SDK", resourceDir: "/res", moduleCachePath: "/cache", pluginServerPath: "", pluginPath: "", linkPlatform: "ios", minOS: "17.0", sdkVersion: "27.2", clangRuntime: "/rt.a", compilerID: "x")
        files.compiler = CompilerCommands(env: env, clang: { words in
            if let at = words.firstIndex(of: "-o") { try? Data().write(to: URL(fileURLWithPath: words[at + 1])) }
            return ToolResult(exitCode: 0, log: "")
        }, link: { _ in ToolResult(exitCode: 0, log: "") }, scratch: temp.root)
        let shell = ShellInterpreter(files: files, folder: root, environment: RecipeRunner.environment), error = ShellOutput()
        let start = Date(), code = try shell.child(["make", environment["ONDEVICE_MAKE_GOAL"] ?? "all"], ShellStreams(input: ShellInput(), output: output, error: error))
        print("VERO codice \(code) in \(Date().timeIntervalSince(start)) s\n" + String(decoding: output.data + error.data, as: UTF8.self))
    }
}
