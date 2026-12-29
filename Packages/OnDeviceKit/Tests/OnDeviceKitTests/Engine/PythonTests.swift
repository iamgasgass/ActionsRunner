import Foundation
import Testing
@testable import OnDeviceKit

/// Con ONDEVICE_PYTHON (la cartella con la libreria e l'archivio di Python) si confrontano i programmi con il python3 del computer.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["ONDEVICE_PYTHON"] != nil)) struct PythonTests {
    init() {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["ONDEVICE_PYTHON"] ?? "/")
        let library = ["libodkpython.dylib", "libodkpython.so"].map { folder.appendingPathComponent($0) }.first { FileManager.default.fileExists(atPath: $0.path) }
        PythonRuntime.use(library: library ?? folder, standard: folder.appendingPathComponent("python.zip"))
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

    private func mine(_ script: String, _ temp: TempProject) throws -> (output: String, code: Int32) {
        let root = temp.root.appendingPathComponent("p", isDirectory: true), work = temp.root.appendingPathComponent("lavoro", isDirectory: true)
        for name in ["ombra", "tmp"] { try FileManager.default.createDirectory(at: work.appendingPathComponent(name), withIntermediateDirectories: true) }
        let files = ShellFiles(root: root, shadow: work.appendingPathComponent("ombra"), writable: [], temporary: work.appendingPathComponent("tmp")), output = ShellOutput()
        let shell = ShellInterpreter(files: files, folder: root, environment: ["PATH": "/usr/bin:/bin", "HOME": "/", "TMPDIR": "/tmp/"])
        let code = try shell.run(try ShellParser.parse(script), streams: ShellStreams(input: ShellInput(), output: output, error: ShellOutput()))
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
        for script in ["python3 -c 'import os; os.fork()'", "python3 -c 'import subprocess\ntry: subprocess.run([\"sconosciuto\"])\nexcept Exception: pass'", "python3 -m pip install x", "python3 -c 'import yaml'", "python3 -c 'import urllib.request\ntry: urllib.request.urlopen(\"https://example.com\")\nexcept Exception: pass'"] { #expect(throws: ShellUnsupported.self, "\(script)") { try mine(script, temp) } }
    }
}
