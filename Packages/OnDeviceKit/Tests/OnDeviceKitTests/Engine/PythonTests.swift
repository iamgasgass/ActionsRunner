import Foundation
import Testing
@testable import OnDeviceKit

/// Con ONDEVICE_PYTHON (la cartella con la libreria e l'archivio di Python) si confrontano i programmi con il python3 del computer.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["ONDEVICE_PYTHON"] != nil)) struct PythonTests {
    init() {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["ONDEVICE_PYTHON"] ?? "/")
        let library = ["libodkpython.dylib", "libodkpython.so"].map { folder.appendingPathComponent($0) }.first { FileManager.default.fileExists(atPath: $0.path) }
        PythonRuntime.use(library: library ?? folder, standard: folder.appendingPathComponent("python.zip"), support: FileManager.default.temporaryDirectory.appendingPathComponent("odk-python"))
    }

    static let files = [
        "dati.json": #"{"nome": "Prova", "voci": [3, 1, 2]}"#, "testo.txt": "uno\ndue\ntre\n", "scripts/aiuto.py": "def doppio(x):\n    return x * 2\n",
        "scripts/genera.py": """
        #!/usr/bin/env python3
        import json, os, sys
        from aiuto import doppio
        with open(os.path.join(os.path.dirname(__file__), "..", "dati.json")) as f:
            dati = json.load(f)
        with open(sys.argv[1], "w") as f:
            f.write("let voci = %s\\n" % [doppio(v) for v in sorted(dati["voci"])])
        print("fatto", os.path.basename(sys.argv[1]))
        """,
    ]
    static let programs: [String] = [
        "python3 -c 'print(1 + 1)'", "python3 scripts/genera.py Voci.swift && cat Voci.swift", "cd scripts && python3 genera.py ../Voci.swift; cat ../Voci.swift", "chmod +x scripts/genera.py; ./scripts/genera.py V.swift; cat V.swift",
        "python3 - uno due <<'FINE'\nimport sys\nprint(sys.argv)\nFINE", "echo ciao | python3 -c 'import sys; print(sys.stdin.read().upper(), end=\"\")'", "python3 -c 'import sys; sys.exit(3)'; echo $?", "python3 -c 'import sys; sys.exit(\"no\")' 2>&1; echo $?",
        "python3 -c 'raise ValueError(\"x\")' 2>&1 | tail -1", "while read r; do python3 -c 'import sys; print(sys.argv[1] * 2)' \"$r\"; done < testo.txt", "NOME=mela python3 -c 'import os; print(os.environ[\"NOME\"], os.getenv(\"ALTRO\"))'",
        "python3 -c 'import subprocess; print(subprocess.check_output([\"grep\", \"-c\", \"e\", \"testo.txt\"], text=True).strip())'", "python3 -c 'import subprocess; r = subprocess.run(\"echo a; echo b >&2; exit 4\", shell=True, capture_output=True); print(r.returncode, r.stdout, r.stderr)'",
        "python3 -c 'import subprocess; subprocess.run([\"false\"], check=True)' 2>&1 | tail -1", "python3 -c 'import os; print(os.system(\"exit 2\") >> 8); print(os.popen(\"echo x\").read())'",
        "python3 -c 'import subprocess; p = subprocess.Popen([\"sort\", \"-r\"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True); print(p.communicate(\"a\\nb\\n\")[0])'", "python3 -c 'import subprocess; [print(l.rstrip()) for l in subprocess.Popen([\"cat\", \"testo.txt\"], stdout=subprocess.PIPE).stdout]'",
        "python3 -c 'print(\"a\", flush=True); import subprocess; subprocess.call([\"echo\", \"b\"]); print(\"c\")'", "python3 -c 'import subprocess, sys; print(subprocess.check_output([sys.executable, \"-c\", \"print(5)\"]))'",
        "python3 -c 'import os; os.makedirs(\"a/b\"); open(\"a/b/c\", \"w\").write(\"x\"); os.rename(\"testo.txt\", \"a/t\")'; ls a a/b; ls testo.txt 2>/dev/null; cat a/t", "python3 -c 'import os; open(\"testo.txt\", \"a\").write(\"quattro\")'; cat testo.txt",
        "python3 -c 'import plistlib; plistlib.dump({\"a\": [1, True]}, open(\"p.plist\", \"wb\"))'; cat p.plist", "python3 -m json.tool dati.json", "python3 -c 'import hashlib, re, zlib, base64; print(hashlib.sha256(b\"a\").hexdigest(), re.sub(\"a+\", \"b\", \"caaat\"), zlib.crc32(b\"x\"), base64.b64encode(b\"yy\"))'",
        "python3 -c 'import tempfile, os; f = tempfile.NamedTemporaryFile(delete=False); f.write(b\"z\"); f.close(); print(open(f.name).read()); os.unlink(f.name)'", "python3 -c 'import argparse; p = argparse.ArgumentParser(prog=\"x\"); p.add_argument(\"-n\", type=int); print(p.parse_args([\"-n\", \"4\"]).n)'",
        "python3 -c 'import atexit; atexit.register(print, \"fine\"); print(\"inizio\")'", "python3 -c 'import threading; t = threading.Thread(target=print, args=(\"filo\",)); t.start()'", "python3 -c 'import xml.etree.ElementTree as E; r = E.fromstring(\"<a b=\\\"1\\\"/>\"); print(r.get(\"b\"), E.tostring(r))'",
        "python3 -c 'import glob, pathlib, shutil, datetime, csv, io, collections, itertools, textwrap, uuid, configparser, string, urllib.parse, html, random, decimal, asyncio, concurrent.futures, logging, unittest, typing, dataclasses, enum, urllib.request, http.client, zipfile, tarfile, gzip, multiprocessing, webbrowser, uuid; print(sorted(glob.glob(\"*.txt\")), pathlib.Path(\"testo.txt\").read_text().split())'",
        "VALORE=$(python3 -c 'print(\"v\")'); echo \"[$VALORE]\"", "python3 -c 'def f(n): return f(n + 1)\nf(0)' 2>&1 | tail -1",
    ]

    /// Come si raggiunge la rete su questo computer, se passa da un proxy.
    private static let network: [String: String] = {
        var all = ProcessInfo.processInfo.environment.filter { ["SSL_CERT_FILE", "https_proxy", "HTTPS_PROXY"].contains($0.key) }
        all["PIP_CERT"] = all["SSL_CERT_FILE"]
        return all
    }()

    private func mine(_ script: String, _ temp: TempProject, steps: [String] = [], errors: ShellOutput = ShellOutput()) throws -> (output: String, code: Int32) {
        let root = temp.root.appendingPathComponent("p", isDirectory: true), work = temp.root.appendingPathComponent("lavoro", isDirectory: true)
        for name in ["ombra", "tmp"] { try FileManager.default.createDirectory(at: work.appendingPathComponent(name), withIntermediateDirectories: true) }
        let files = ShellFiles(root: root, shadow: work.appendingPathComponent("ombra"), writable: [], temporary: work.appendingPathComponent("tmp")), output = ShellOutput()
        let shell = ShellInterpreter(files: files, folder: root, environment: ["PATH": "/usr/bin:/bin", "HOME": "/", "TMPDIR": "/tmp/"].merging(Self.network) { $1 })
        files.pythonSteps = steps
        let code = try shell.run(try ShellParser.parse(script), streams: ShellStreams(input: ShellInput(), output: output, error: errors))
        return (String(decoding: output.data, as: UTF8.self), code)
    }

    @Test(arguments: programs) func matchesPython(_ script: String) throws {
        let temp = try TempProject(Dictionary(uniqueKeysWithValues: Self.files.map { ("p/" + $0, $1) })), real = try TempProject(Self.files)
        let ours = try mine(script, temp), process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", script]
        process.currentDirectoryURL = real.root
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": "/", "PYTHONDONTWRITEBYTECODE": "1"]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let theirs = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        #expect(ours.output == theirs && ours.code == process.terminationStatus, "nostro: \(ours)\nvero: \(theirs)")
        // I file dell'utente restano com'erano.
        for (path, text) in Self.files { #expect(try String(contentsOf: temp.root.appendingPathComponent("p/" + path), encoding: .utf8) == text) }
    }

    @Test func refusesWhatIOSCannotDo() throws {
        let temp = try TempProject(["p/a.txt": ""])
        for script in ["python3 -c 'import os; os.fork()'", "python3 -c 'import subprocess\ntry: subprocess.run([\"sconosciuto\"])\nexcept Exception: pass'", "python3 -m pip install x", "python3 -c 'import pacchetto_che_non_esiste'", "python3 -c 'import multiprocessing as m; m.get_context(\"fork\").Process(target=print).start()'"] { #expect(throws: ShellUnsupported.self, "\(script)") { try mine(script, temp) } }
    }

    // MARK: Processi, rete e pacchetti

    private func text(_ errors: ShellOutput) -> String { String(decoding: errors.data.suffix(6000), as: UTF8.self) }

    private static let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/Python")

    /// Gli stessi programmi con i processi veri, nel modo in cui li avvia il Mac.
    @Test(arguments: ["pool", "processi", "condivisi"]) func processesMatchPython(_ name: String) throws {
        let source = try String(contentsOf: Self.fixtures.appendingPathComponent(name + ".py"), encoding: .utf8), temp = try TempProject(["p/\(name).py": source]), process = Process(), pipe = Pipe()
        let errors = ShellOutput(), ours = try mine("python3 \(name).py", temp, errors: errors)
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        // I test girano con alcuni segnali bloccati, che chi viene avviato eredita: senza sbloccarli terminate() non avrebbe effetto.
        let unblock = "import os, signal, sys; signal.pthread_sigmask(signal.SIG_SETMASK, []); os.execv(sys.executable, [sys.executable, sys.argv[1]])"
        process.arguments = ["python3", "-c", unblock, Self.fixtures.appendingPathComponent(name + ".py").path]
        process.environment = ProcessInfo.processInfo.environment.merging(["PYTHONDONTWRITEBYTECODE": "1"]) { $1 }
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let theirs = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        #expect(ours.output == theirs && ours.code == process.terminationStatus, "nostro: \(ours)\nvero: \(theirs)\nerrori: \(text(errors))")
    }

    @Test func aProgramCannotCloseOrInspectTheApp() throws {
        let temp = try TempProject(["p/a.txt": ""])
        #expect(try mine("python3 -c 'import os\ntry: os._exit(3)\nexcept BaseException: print(1)\nfinally: print(2)'; echo $?", temp).output == "3\n")
        #expect(try mine("python3 -c 'import os, signal; signal.signal(15, lambda *a: print(\"preso\")); os.kill(os.getpid(), 15); os.kill(os.getpid(), 9)'; echo $?", temp).output == "preso\n137\n")
        let secret = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".odk-prova-\(UUID().uuidString)")
        try Data("segreto".utf8).write(to: secret)
        defer { try? FileManager.default.removeItem(at: secret) }
        #expect(try mine("python3 -c 'try: print(open(\"\(secret.path)\").read())\nexcept PermissionError: print(\"no\")'", temp).output == "no\n")
        #expect(try mine("python3 -c 'import os, ssl; os.environ.pop(\"SSL_CERT_FILE\", 0); print(ssl.create_default_context().cert_store_stats()[\"x509_ca\"] > 100)'", temp).output == "True\n")
    }

    /// Chi preme Interrompi non aspetta un programma che non finisce.
    @Test func stopsPrograms() async throws {
        for body in ["while True: pass", "import time; time.sleep(100)", "import multiprocessing as m, time\nif __name__ == \"__main__\":\n    p = m.Process(target=time.sleep, args=(100,)); p.start(); p.join()"] {
            let temp = try TempProject(["p/x.py": body]), start = Date()
            let task = Task.detached { try self.mine("python3 x.py", temp) }
            try await Task.sleep(for: .seconds(1))
            task.cancel()
            _ = await task.result
            // Con altri test in corso anche fermarsi richiede un po', ma meno dei 100 secondi che il programma aspetterebbe.
            #expect(Date().timeIntervalSince(start) < 60, "\(body)")
        }
        #expect(try mine("python3 -c 'print(1)'", try TempProject(["p/a": ""])).output == "1\n")
    }

    static let installs: [(script: String, output: String)] = [
        ("python3 -c 'import urllib.request as u; r = u.urlopen(\"https://pypi.org/simple/six/\", timeout=30); print(r.status, b\"six-1.16\" in r.read())'", "200 True\n"),
        ("pip3 install -q jinja2 'pyyaml==6.0.2' >/dev/null && python3 -c 'import jinja2, yaml; print(jinja2.Template(\"{{ a }}!\").render(a=1), yaml.safe_load(\"b: [1, 2]\"))'", "1! {'b': [1, 2]}\n"),
        ("echo 'six==1.16.0' > r.txt; python3 -m pip install --user -q -r r.txt >/dev/null; python3 -c 'import six; print(six.__version__)'", "1.16.0\n"),
        ("python3 -m venv .venv && source .venv/bin/activate && pip install -q pygments==2.18.0 >/dev/null; pygmentize -V | cut -d, -f1; deactivate; .venv/bin/python -c 'import pygments, sys; print(pygments.__version__, sys.prefix != sys.base_prefix)'; .venv/bin/pygmentize -V | cut -d, -f1", "Pygments version 2.18.0\n2.18.0 True\nPygments version 2.18.0\n"),
        ("python3 -c 'import subprocess, sys; subprocess.check_call([sys.executable, \"-m\", \"pip\", \"install\", \"-q\", \"six==1.16.0\"], stdout=subprocess.DEVNULL)'; python3 -c 'import six; print(six.PY3)'", "True\n"),
        // I processi avviati vedono gli stessi pacchetti e gli stessi moduli del progetto.
        ("python3 -m venv .venv; .venv/bin/python3 -m pip install -q six==1.16.0; .venv/bin/python3 usa.py", "[2, 4, 6]\n"),
        // Sul Mac wheel legge le librerie compilate con ctypes, che qui non c'è.
        ("pip install -q wheel==0.45.1 >/dev/null && python3 -c 'from wheel.macosx_libfile import calculate_macosx_platform_tag as f; print(f(\".\", \"macosx-14.0-arm64\"))'", "macosx-14.0-arm64\n"),
        // Un pacchetto del progetto stesso, costruito con il suo pyproject.toml.
        ("pip install -q ./mio >/dev/null && mio-comando a b", "['a', 'b']\n"),
    ]
    @Test(arguments: installs.indices) func installsPackages(_ index: Int) throws {
        let temp = try TempProject(["p/usa.py": "import multiprocessing, six\nfrom doppio import doppio\nif __name__ == \"__main__\":\n    with multiprocessing.Pool(2) as p: print(p.map(doppio, (1, 2, 3)))\n", "p/doppio.py": "import six\ndef doppio(x): return x * 2\n",
                                        "p/mio/pyproject.toml": "[build-system]\nrequires = [\"setuptools\"]\nbuild-backend = \"setuptools.build_meta\"\n[project]\nname = \"mio\"\nversion = \"1\"\nscripts = {mio-comando = \"mio:main\"}\n",
                                        "p/mio/mio.py": "import sys\ndef main(): print(sys.argv[1:])\n"]), item = Self.installs[index], errors = ShellOutput()
        do {
            let ours = try mine(item.script, temp, errors: errors)
            #expect(ours.output == item.output && ours.code == 0, "\(ours)\n\(text(errors))")
        } catch { Issue.record("\(error)\n\(text(errors))") }
    }

    @Test func workflowPackagesAreInstalledWhenNeeded() throws {
        let temp = try TempProject(["p/a.txt": ""])
        #expect(try mine("python3 -c 'import six; print(\"ok\")'", temp, steps: ["pip install -q six==1.16.0"]).output.hasSuffix("ok\n"))
        // Un pacchetto con codice nativo si dichiara: iOS non potrebbe caricarlo.
        #expect(throws: ShellUnsupported.self) { try mine("pip install -q ujson==5.10.0", temp) }
    }
}
