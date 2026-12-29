import glob, json, os, shutil, subprocess, sys, time
W = os.environ["RUNNER_TEMP"] + "/m"; ROOT = os.getcwd(); os.makedirs(W, exist_ok=True)
DEV = os.environ["DEVICE"]
SDK = subprocess.check_output(["xcrun", "--sdk", "iphonesimulator", "--show-sdk-path"], text=True).strip()
RES = ROOT + "/OnDevice/build/ResourceDir"; PL = ROOT + "/OnDevice/build/Plugins/iossim"
def base(cache, module): return ["-target", "arm64-apple-ios17.0-simulator", "-sdk", SDK, "-resource-dir", RES, "-module-name", module, "-module-cache-path", cache,
    "-diagnostic-style", "llvm", "-no-color-diagnostics", "-enable-cross-import-overlays", "-swift-version", "5", "-in-process-plugin-server-path", PL + "/libSwiftInProcPluginServer.dylib", "-plugin-path", PL]
n = 0
def run(name, args, stats=True):
    global n; n += 1; log = f"{W}/{n}.log"; st = f"{W}/s{n}"; os.makedirs(st)
    if stats: args = args + ["-stats-output-dir", st]
    r = subprocess.run(["xcrun", "simctl", "spawn", DEV, W + "/../tool", "frontend", log] + args, capture_output=True, text=True)
    print(f"MISURA {name}: {r.stdout[-200:]} {r.stderr[-300:]}", flush=True)
    text = open(log, errors="replace").read() if os.path.exists(log) else ""
    if "rc=0" not in r.stdout: print("MISURA   ", "\nMISURA   ".join([l for l in text.splitlines() if "error" in l][:8]))
    t = {}
    for f in glob.glob(st + "/*.json"):
        for k, v in json.load(open(f)).items():
            if k.startswith("time.") and k.endswith(".wall"): t[k[5:-5]] = t.get(k[5:-5], 0) + v
    if stats: print("MISURA    ", ", ".join(f"{k}={v:.1f}" for k, v in sorted(t.items(), key=lambda x: -x[1])[:16] if v > .15), flush=True)
    return text
def size(p): return sum(os.path.getsize(os.path.join(a, f)) for a, _, fs in os.walk(p) for f in fs if not os.path.islink(os.path.join(a, f))) >> 20
print("MISURA core", os.cpu_count(), subprocess.check_output("sysctl -n hw.perflevel0.logicalcpu hw.memsize", shell=True, text=True).split())
C = W + "/cache"
hello = W + "/Hello.swift"; open(hello, "w").write("import SwiftUI\n@Observable final class M { var n = 0 }\n@main struct A: App { @State private var m = M(); var body: some Scene { WindowGroup { Text(\"\\(m.n)\") } } }\n")
H = ["-c", hello, "-parse-as-library", "-Onone", "-o", W + "/h.o"]
t = run("minima, a freddo", H + base(C, "Hello") + ["-Rmodule-interface-rebuild"])
print("MISURA moduli ricostruiti", sum("rebuilding" in l or "building module" in l for l in t.splitlines()), "cache", size(C), "MB; swiftmodule", sum(os.path.getsize(f) for f in glob.glob(C + "/*.swiftmodule")) >> 20, "MB", len(glob.glob(C + "/*.swiftmodule")), "pcm", len(glob.glob(C + "/**/*.pcm", recursive=True)))
run("minima, a caldo", H + base(C, "Hello"))
run("minima, a caldo, senza controllo header", H + base(C, "Hello") + ["-disable-modules-validate-system-headers"])
run("minima, a caldo, altro minimo iOS 17.4", H + [a.replace("ios17.0", "ios17.4") for a in base(C, "Hello")])
run("minima, a caldo, estensione", H + base(C, "Hello") + ["-application-extension"])
kit = sorted(glob.glob(ROOT + "/Packages/OnDeviceKit/Sources/**/*.swift", recursive=True)); app = sorted(glob.glob(ROOT + "/Sources/ActionsRunner/**/*.swift", recursive=True))
M = W + "/mod"; os.makedirs(M)
def variants(name, files, extra, module):
    b = base(C, module) + extra + ["-parse-as-library"]
    def outs(d): os.makedirs(d, exist_ok=True); return sum((["-o", f"{d}/{i}.o"] for i in range(len(files))), [])
    d = W + "/" + name
    run(name + " riscaldamento", ["-typecheck"] + files + b, False)
    run(name + " -O un thread (come oggi)", ["-c"] + files + b + ["-O", "-emit-module-path", f"{M}/{module}.swiftmodule", "-o", d + ".o"])
    for k in (2, 4): run(f"{name} -O {k} thread", ["-c"] + files + b + ["-O", "-num-threads", str(k)] + outs(d + str(k)))
    run(name + " -Onone un thread (come oggi)", ["-c"] + files + b + ["-Onone", "-o", d + "n.o"])
    run(name + " -Onone 4 thread", ["-c"] + files + b + ["-Onone", "-num-threads", "4"] + outs(d + "n4"))
    pr = sum((["-primary-file", f] for f in files), []); dep = sum((["-emit-reference-dependencies-path", f"{d}p/{i}.swiftdeps"] for i in range(len(files))), [])
    run(name + " -Onone file primari", ["-c"] + pr + b + ["-Onone"] + outs(d + "p") + dep)
    big = max(files, key=os.path.getsize)
    os.makedirs(d + "1", exist_ok=True)
    run(name + " -Onone un solo file modificato (il più grande)", ["-c"] + sum(((["-primary-file", f] if f == big else [f]) for f in files), []) + b + ["-Onone", "-o", d + "1/x.o", "-emit-reference-dependencies-path", d + "1/x.swiftdeps"])
    print("MISURA dimensione -O", os.path.getsize(d + ".o") >> 10, "KB; 4 thread", size(d + "4") << 10, "KB")
variants("kit", kit, [], "OnDeviceKit")
variants("app", app, ["-I", M], "ActionsRunner")
print("MISURA cache finale", size(C), "MB")
# Il compilatore di Xcode con gli stessi argomenti, come riferimento.
XC = subprocess.check_output(["xcrun", "-f", "swift-frontend"], text=True).strip()
def host(name, args):
    s = time.time(); r = subprocess.run([XC, "-frontend"] + args, capture_output=True, text=True); print(f"MISURA Xcode {name}: rc={r.returncode} {time.time()-s:.1f}s", r.stderr[-200:] if r.returncode else "", flush=True)
hb = lambda c, m: [a for a in base(c, m)[:-4]] + ["-plugin-path", os.path.dirname(os.path.dirname(XC)) + "/lib/swift/host/plugins"]
D = W + "/hc"; hres = os.path.dirname(os.path.dirname(XC)) + "/lib/swift"
def fix(a): return [hres if x == RES else x for x in a]
host("minima a freddo", H + fix(hb(D, "Hello"))); host("minima a freddo con moduli precompilati", H + fix(hb(D + "2", "Hello")) + ["-prebuilt-module-cache-path", hres + "/iphonesimulator/prebuilt-modules"])
host("kit -O", ["-c"] + kit + fix(hb(D, "OnDeviceKit")) + ["-parse-as-library", "-O", "-o", W + "/hk.o"])
print(subprocess.run(f"ls {hres}/iphoneos/prebuilt-modules {hres}/iphonesimulator/prebuilt-modules | head -5; du -sh {hres}/iphoneos/prebuilt-modules", shell=True, capture_output=True, text=True).stdout.replace("\n", "\nMISURA pre "))
