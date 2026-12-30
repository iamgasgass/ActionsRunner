"""pip, ambienti virtuali e certificati per il Python incluso nell'app.

pip è quello vero, preso dai sorgenti di Python. I pacchetti finiscono in una cartella della compilazione; si accettano solo
quelli senza codice nativo, perché iOS non carica librerie che non siano firmate insieme all'app.
"""
import os, sys

VERSION = "%d.%d" % sys.version_info[:2]
MARK = "#!odk-python\n"


def site_folder(prefix):
    return os.path.join(prefix, "lib", "python" + VERSION, "site-packages")


def standard_data(name):
    """Un file dell'archivio della libreria standard."""
    import zipimport
    archive = next(p for p in sys.path if p.endswith("python.zip"))
    return zipimport.zipimporter(archive).get_data(name)


def use_prefix(request):
    """Dice a Python dove sono i pacchetti: un ambiente virtuale, oppure la cartella di questa compilazione."""
    venv = request.get("venv")
    prefix = venv or request["prefix"]
    sys.prefix = sys.exec_prefix = prefix
    sys.executable = sys._base_executable = os.path.join(venv, "bin", "python3") if venv else "/usr/bin/python3"
    if not venv:
        sys.base_prefix = sys.base_exec_prefix = prefix
    user = os.environ.setdefault("PYTHONUSERBASE", os.path.join(request["prefix"], "utente"))
    folders = [site_folder(prefix)] + ([] if venv else [site_folder(user)])
    import site
    site.PREFIXES[:] = [prefix]
    site.ENABLE_USER_SITE, site.USER_BASE, site.USER_SITE = not venv, user, site_folder(user)
    for folder in folders:
        if os.path.isdir(folder):
            site.addsitedir(folder)


def sysconfig_data():
    """Le informazioni che di solito vengono dal Makefile con cui Python è stato compilato."""
    return dict(build_time_vars={
        "prefix": sys.base_prefix, "exec_prefix": sys.base_exec_prefix, "VERSION": VERSION, "LDVERSION": VERSION, "ABIFLAGS": "", "SOABI": f"cpython-{VERSION.replace('.', '')}-darwin",
        "EXT_SUFFIX": f".cpython-{VERSION.replace('.', '')}-darwin.so", "SHLIB_SUFFIX": ".so", "CC": "clang", "CXX": "clang++", "CFLAGS": "-O2", "OPT": "-O2", "CCSHARED": "", "LDSHARED": "clang -bundle -undefined dynamic_lookup",
        "LDCXXSHARED": "clang++ -bundle -undefined dynamic_lookup", "BLDSHARED": "clang -bundle -undefined dynamic_lookup", "AR": "ar", "ARFLAGS": "rcs", "RANLIB": "ranlib", "MACOSX_DEPLOYMENT_TARGET": "14.0",
        "CUSTOMIZED_OSX_COMPILER": "True", "Py_DEBUG": 0, "Py_GIL_DISABLED": 0, "Py_ENABLE_SHARED": 0, "WITH_PYMALLOC": 1, "LIBDIR": os.path.join(sys.base_prefix, "lib"), "INCLUDEPY": os.path.join(sys.base_prefix, "include", "python" + VERSION)})


def fix_tags(module):
    """Solo pacchetti scritti tutti in Python: quelli per il Mac contengono librerie che iOS rifiuta."""
    module.platform_tags = lambda *_, **__: iter(())


def certificates(module):
    """Le autorità di certificazione, che un'app non può leggere dal sistema."""
    context = module.SSLContext
    system = context.set_default_verify_paths

    def set_default_verify_paths(self):
        file, folder = os.environ.get("SSL_CERT_FILE"), os.environ.get("SSL_CERT_DIR")
        if file or folder:
            self.load_verify_locations(file, folder)
        else:
            self.load_verify_locations(cadata=standard_data("cacert.pem").decode("ascii"))

    context.set_default_verify_paths = set_default_verify_paths
    context.load_default_certs = lambda self, purpose=None: set_default_verify_paths(self)


def pip_folder(request):
    """Estrae pip la prima volta che serve."""
    data = standard_data("pip.whl")
    import hashlib, io, shutil, zipfile
    folder = os.path.join(request["support"], "pip-" + hashlib.sha256(data).hexdigest()[:12])
    if not os.path.isdir(folder):
        temporary = f"{folder}.{os.getpid()}"
        shutil.rmtree(temporary, ignore_errors=True)
        os.makedirs(temporary)
        with zipfile.ZipFile(io.BytesIO(data)) as archive:
            archive.extractall(temporary)
        os.rename(temporary, folder)
    return folder


def prepare_pip(request):
    sys.modules["_odk_avvio"].INSTALLING = True
    folder = pip_folder(request)
    # Dopo i pacchetti installati: uno script può aggiornare pip.
    sys.path.append(folder)
    for name, value in {"PIP_CACHE_DIR": os.path.join(request["support"], "pip-cache"), "PIP_DISABLE_PIP_VERSION_CHECK": "1", "PIP_NO_INPUT": "1", "PIP_ROOT_USER_ACTION": "ignore", "PIP_PROGRESS_BAR": "off"}.items():
        os.environ.setdefault(name, value)


def make_venv(arguments):
    """`python3 -m venv`: qui python è dentro all'app, quindi al posto del programma c'è un segno che la shell riconosce."""
    import argparse, shutil
    parser = argparse.ArgumentParser(prog="venv")
    for name in ("--system-site-packages", "--symlinks", "--copies", "--clear", "--upgrade", "--without-pip", "--upgrade-deps", "--without-scm-ignore-files"):
        parser.add_argument(name, action="store_true")
    parser.add_argument("--prompt")
    parser.add_argument("folders", nargs="+", metavar="ENV_DIR")
    options = parser.parse_args(arguments)
    for folder in map(os.path.abspath, options.folders):
        if options.clear:
            shutil.rmtree(folder, ignore_errors=True)
        tools = os.path.join(folder, "bin")
        os.makedirs(tools, exist_ok=True)
        os.makedirs(site_folder(folder), exist_ok=True)
        with open(os.path.join(folder, "pyvenv.cfg"), "w") as file:
            file.write(f"home = /usr/bin\ninclude-system-site-packages = {str(options.system_site_packages).lower()}\nversion = {sys.version.split()[0]}\nexecutable = /usr/bin/python3\ncommand = /usr/bin/python3 -m venv {folder}\n")
        files = {name: MARK for name in ("python", "python3", "python" + VERSION)}
        files |= {name: f"#!{tools}/python3\nimport sys\nfrom pip._internal.cli.main import main\nsys.exit(main())\n" for name in ("pip", "pip3", "pip" + VERSION)} if not options.without_pip else {}
        files["activate"] = f"""deactivate () {{
    if [ -n "${{_OLD_VIRTUAL_PATH:-}}" ]; then PATH="$_OLD_VIRTUAL_PATH"; export PATH; unset _OLD_VIRTUAL_PATH; fi
    unset VIRTUAL_ENV
}}
VIRTUAL_ENV="{folder}"
export VIRTUAL_ENV
_OLD_VIRTUAL_PATH="$PATH"
PATH="$VIRTUAL_ENV/bin:$PATH"
export PATH
"""
        for name, text in files.items():
            path = os.path.join(tools, name)
            with open(path, "w") as file:
                file.write(text)
            os.chmod(path, 0o644 if name == "activate" else 0o755)
    return 0


AFTER = {"ssl": certificates}


def fake(name):
    # wheel cerca con ctypes la versione di macOS delle librerie compilate: qui non se ne compilano.
    if name.endswith("wheel.macosx_libfile"):
        return dict(calculate_macosx_platform_tag=lambda folder, tag: tag)
    return sysconfig_data() if name.startswith("_sysconfigdata_") else None


def after(name):
    return fix_tags if name.endswith("packaging.tags") else AFTER.get(name)
