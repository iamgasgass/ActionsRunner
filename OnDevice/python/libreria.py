"""Crea l'archivio con i moduli di Python, già tradotti: così un programma parte subito.

uso: libreria.py <cartella Lib> <cartella con avvio.py> <archivio.zip>
"""
import io, marshal, os, sys, zipfile, importlib.util

library, start, output = sys.argv[1:]
# Interfacce grafiche, prove e strumenti per installare pacchetti: qui non servono.
SKIP = {"test", "tests", "idlelib", "tkinter", "turtledemo", "ensurepip", "venv", "lib2to3", "pydoc_data", "__pycache__", "site-packages", "curses", "dbm", "sqlite3", "ctypes", "__phello__", "_pyrepl", "turtle.py", "antigravity.py", "this.py"}


def compiled(path, name):
    with open(path, "rb") as file:
        code = compile(file.read(), name, "exec", dont_inherit=True, optimize=0)
    return importlib.util.MAGIC_NUMBER + (1).to_bytes(4, "little") + bytes(8) + marshal.dumps(code)


with zipfile.ZipFile(output, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as archive:
    def add(name, data):
        # Senza date, l'archivio è sempre lo stesso.
        info = zipfile.ZipInfo(name, (1980, 1, 1, 0, 0, 0))
        info.compress_type = zipfile.ZIP_DEFLATED
        archive.writestr(info, data)
    for folder, folders, files in os.walk(library):
        folders[:] = sorted(f for f in folders if f not in SKIP and not f.startswith("config-"))
        for file in sorted(files):
            if file in SKIP or not file.endswith(".py"):
                continue
            path = os.path.join(folder, file)
            relative = os.path.relpath(path, library)
            add(relative + "c", compiled(path, "python/" + relative))
    with open(os.path.join(library, "..", "LICENSE"), "rb") as file:
        add("LICENSE", file.read())
    for name in ("avvio", "pacchetti", "processi"):
        add(f"_odk_{name}.pyc", compiled(os.path.join(start, name + ".py"), f"_odk_{name}.py"))
    # pip viaggia intero dentro ai sorgenti di Python, con l'elenco delle autorità di certificazione.
    bundled = os.path.join(library, "ensurepip", "_bundled")
    with open(os.path.join(bundled, next(f for f in os.listdir(bundled) if f.startswith("pip-"))), "rb") as file:
        wheel = file.read()
    add("pip.whl", wheel)
    with zipfile.ZipFile(io.BytesIO(wheel)) as inner:
        add("cacert.pem", inner.read("pip/_vendor/certifi/cacert.pem"))
print(os.path.getsize(output))
