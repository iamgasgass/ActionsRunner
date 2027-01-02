/// Lo script che il workflow di preparazione esegue alla fine, sul Mac di GitHub.
///
/// Mette nella cartella di uscita:
/// - `files/`: i file che il progetto usa e che nel repository non ci sono, perché li creano i suoi script;
/// - `derived/`: i sorgenti Swift generati da Xcode (Core Data);
/// - `app/`: l'app compilata da Xcode, senza il suo codice, da cui prendere ciò che sul dispositivo non si può creare;
/// - `manifest.json`: la richiesta con cui è stato creato tutto.
enum Collector {
    static let script = #"""
    # Creato da ActionsRunner. uso: collect.py <request.json> <cartella di uscita>
    import json, os, plistlib, shutil, subprocess, sys, tempfile, zipfile

    request_path, out = sys.argv[1:3]
    with open(request_path, encoding="utf-8") as file:
        request = json.load(file)
    root = os.getcwd()
    temp = os.environ.get("RUNNER_TEMP", tempfile.gettempdir())
    platform = request.get("platform", "iphoneos")
    shutil.rmtree(out, ignore_errors=True)
    os.makedirs(out)


    def copy(source, target):
        os.makedirs(os.path.dirname(target), exist_ok=True)
        if os.path.isdir(source):
            shutil.copytree(source, target, dirs_exist_ok=True)
        else:
            shutil.copy2(source, target)


    def inside(path):
        return not os.path.isabs(path) and ".." not in path.split("/")


    def walk(folder, extension):
        """Le cartelle con questa estensione, senza entrare in quelle trovate."""
        for path, folders, _ in os.walk(folder):
            found = [name for name in folders if name.endswith(extension)]
            for name in found:
                yield os.path.join(path, name)
            folders[:] = [name for name in folders if name not in found and name not in (".git", "node_modules")]


    # 1. I file indicati dal progetto. Se non sono al loro posto si cercano per nome, come fa ActionsRunner.
    missing, headers = [], set(filter(inside, request.get("headers", [])))
    for index, path in enumerate(request["files"]):
        if not inside(path):
            continue
        places = [path] + [other for other in request.get("alternatives", {}).get(path, []) if inside(other)]
        source = next((p for p in (os.path.join(root, place) for place in places) if os.path.exists(p)), os.path.join(root, path))
        if not os.path.exists(source):
            name = os.path.basename(path)
            extension = os.path.splitext(name)[1]
            source = next((p for p in walk(root, extension) if os.path.basename(p) == name), None) if extension in (".xcframework", ".framework") else None
        if source:
            # Una libreria dinamica al posto di una statica tiene il suo nome.
            if os.path.splitext(source)[1] != os.path.splitext(path)[1]:
                path = request["files"][index] = os.path.relpath(source, root)
            copy(source, os.path.join(out, "files", path))
            # `deps/lib/libx.a`: i suoi header stanno in `deps/include`.
            folder = os.path.dirname(os.path.relpath(source, root))
            if os.path.basename(folder) == "lib" and inside(folder):
                headers.add(os.path.join(os.path.dirname(folder), "include"))
            print("file:", path)
        else:
            missing.append(path)

    # Gli header delle librerie appena raccolte.
    for folder in sorted(headers):
        for path, _, files in os.walk(os.path.join(root, folder)):
            for name in files:
                if os.path.splitext(name)[1] in (".h", ".hpp", ".hh", ".hxx", ".inc", ".modulemap", ".apinotes"):
                    source = os.path.join(path, name)
                    copy(source, os.path.join(out, "files", os.path.relpath(source, root)))
        print("header:", folder)

    for path in filter(inside, request["optional"]):
        if os.path.isfile(os.path.join(root, path)):
            copy(os.path.join(root, path), os.path.join(out, "files", path))
            print("file:", path)

    # 2. Ciò che gli script hanno aggiunto alle cartelle dei sorgenti.
    for folder in filter(inside, request["folders"]):
        if not os.path.isdir(os.path.join(root, folder)):
            continue
        listed = subprocess.run(["git", "ls-files", "-o", "-z", "--", folder or "."], cwd=root, capture_output=True, check=True).stdout.decode("utf-8", "surrogateescape")
        for path in filter(None, listed.split("\0")):
            if any(part.startswith(".") or part in ("build", "DerivedData") or part.endswith((".xcodeproj", ".xcworkspace")) for part in path.split("/")):
                continue
            source = os.path.join(root, path)
            # Info.plist lo scrive XcodeGen dai valori del progetto, che il dispositivo legge da sé.
            if os.path.basename(path) == "Info.plist":
                continue
            if os.path.isfile(source) and not os.path.exists(os.path.join(out, "files", path)):
                copy(source, os.path.join(out, "files", path))
                print("generato:", path)

    # 3. L'app compilata da Xcode.
    derived = os.path.expanduser("~/Library/Developer/Xcode/DerivedData")
    places = [root, temp, derived]


    def describe(app):
        try:
            with open(os.path.join(app, "Info.plist"), "rb") as file:
                info = plistlib.load(file)
        except (OSError, plistlib.InvalidFileException, ValueError):
            return None
        executable = info.get("CFBundleExecutable")
        if info.get("DTPlatformName") != platform or not executable or not os.path.isfile(os.path.join(app, executable)):
            return None
        return executable


    def find_apps(folders):
        return {os.path.realpath(app): describe(app) for folder in folders if os.path.isdir(folder) for app in walk(folder, ".app") if describe(app)}


    apps = find_apps(places)
    if not apps:
        for place in places[:2]:
            for path, folders, files in os.walk(place):
                folders[:] = [name for name in folders if name != ".git"]
                for name in files:
                    if name.endswith(".ipa"):
                        target = tempfile.mkdtemp(dir=temp)
                        with zipfile.ZipFile(os.path.join(path, name)) as archive:
                            archive.extractall(target)
                        apps.update(find_apps([target]))
    product = request["product"] + ".app"
    named = [app for app in apps if os.path.basename(app) == product] or list(apps)
    request["hasApp"] = bool(named)
    if named:
        # La più recente: un archivio contiene l'app già pulita dai simboli.
        app = max(named, key=lambda path: (".xcarchive/" in path, os.path.getmtime(os.path.join(path, "Info.plist"))))
        print("app:", app)
        ignored = {apps[app], "_CodeSignature", "embedded.mobileprovision", "PkgInfo", "SC_Info"}
        shutil.copytree(app, os.path.join(out, "app"), ignore=lambda folder, names: ignored.intersection(names) if folder == app else {"_CodeSignature", "embedded.mobileprovision"}.intersection(names))
    else:
        print("::warning::Xcode non ha prodotto l'app: vedi il passaggio che la compila.")

    # 4. I sorgenti che Xcode genera dai modelli Core Data.
    for place in places:
        for path, folders, files in os.walk(place):
            folders[:] = [name for name in folders if name != ".git" and not name.endswith(".app")]
            parts = path.split(os.sep)
            if "CoreDataGenerated" in parts and "DerivedSources" in parts:
                target = parts[parts.index("DerivedSources") - 1].removesuffix(".build")
                for name in files:
                    if name.endswith(".swift"):
                        copy(os.path.join(path, name), os.path.join(out, "derived", target, name))

    request["missing"] = missing
    with open(os.path.join(out, "manifest.json"), "w", encoding="utf-8") as file:
        json.dump(request, file, ensure_ascii=False, indent=1)
    if missing:
        sys.exit("::error::Non trovati dopo la preparazione: " + ", ".join(missing))
    if not named and not os.path.isdir(os.path.join(out, "files")):
        sys.exit("::error::La preparazione non ha prodotto nulla.")

    """#
}
