"""Prepara un programma Python che gira dentro all'app: iOS non permette di avviare altri programmi.

La richiesta è un file JSON con cartella, variabili d'ambiente, argomenti e i file da usare come input e output.
Ciò che il programma avvia (`subprocess`, `os.system`, …) lo esegue l'interprete della shell scritto in Swift.
"""
import base64, builtins, io, json, os, sys
import _odk_host


class Stopped(BaseException):
    """Il programma chiede qualcosa che qui non si può fare: si ferma, e l'app dice perché."""


def host(**request):
    answer = json.loads(_odk_host.call(json.dumps(request)))
    if "unsupported" in answer:
        raise Stopped(answer["unsupported"])
    return answer


def unsupported(name):
    def call(*_, **__):
        host(kind="unsupported", name=name)
    return call


def flush():
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.flush()
        except Exception:
            pass


def execute(arguments, shell, data, folder, environment, merged):
    """Esegue un comando fino alla fine. Restituisce codice, output ed errori."""
    flush()
    if shell:
        words = [arguments] if isinstance(arguments, (str, bytes, os.PathLike)) else list(arguments)
    else:
        words = [arguments] if isinstance(arguments, (str, bytes, os.PathLike)) else list(arguments)
    words = [os.fsdecode(word) for word in words]
    variables = os.environ if environment is None else environment
    answer = host(kind="run", shell=bool(shell), words=words, input=base64.b64encode(data or b"").decode(), folder=os.path.abspath(os.fsdecode(folder)) if folder else os.getcwd(),
                  environment={os.fsdecode(k): os.fsdecode(v) for k, v in variables.items()}, merged=merged)
    if "missing" in answer:
        import errno
        raise FileNotFoundError(errno.ENOENT, os.strerror(errno.ENOENT), answer["missing"])
    return answer["code"], base64.b64decode(answer["output"]), base64.b64decode(answer["error"])


def patch_subprocess():
    import subprocess
    PIPE, STDOUT, DEVNULL = subprocess.PIPE, subprocess.STDOUT, subprocess.DEVNULL

    class Input(io.BytesIO):
        """Ciò che il programma scrive al comando: quando lo chiude, il comando parte."""
        def __init__(self, owner):
            super().__init__()
            self.owner = owner

        def close(self):
            if not self.closed:
                self.owner._data = self.getvalue()
                super().close()
                self.owner._start()

    class Output(io.BytesIO):
        """Ciò che il comando ha scritto: leggerlo significa aspettarlo."""
        def __init__(self, owner):
            super().__init__()
            self.owner = owner

        def readable(self):
            return True

        def _wait(self):
            self.owner._start()

        def read(self, *a):
            self._wait()
            return super().read(*a)

        def read1(self, *a):
            self._wait()
            return super().read1(*a)

        def readinto(self, b):
            self._wait()
            return super().readinto(b)

        def readline(self, *a):
            self._wait()
            return super().readline(*a)

        def __next__(self):
            self._wait()
            return super().__next__()

    class Popen:
        def __init__(self, args, bufsize=-1, executable=None, stdin=None, stdout=None, stderr=None, preexec_fn=None, close_fds=True, shell=False, cwd=None, env=None, universal_newlines=None,
                     startupinfo=None, creationflags=0, restore_signals=True, start_new_session=False, pass_fds=(), *, user=None, group=None, extra_groups=None, encoding=None, errors=None, text=None, umask=-1, pipesize=-1, process_group=None):
            if preexec_fn is not None:
                host(kind="unsupported", name="subprocess con preexec_fn")
            self.args, self._shell, self._cwd, self._env = args, shell, cwd, env
            self._stdout, self._stderr, self._data, self.returncode, self.pid = stdout, stderr, b"", None, 1
            self.text_mode = bool(encoding or errors or text or universal_newlines)
            wrap = (lambda raw, **k: io.TextIOWrapper(raw, encoding=encoding or "utf-8", errors=errors, **k)) if self.text_mode else (lambda raw, **k: raw)
            self._raw_output = Output(self) if stdout == PIPE else None
            self._raw_error = Output(self) if stderr == PIPE else None
            self.stdin = wrap(Input(self), write_through=True) if stdin == PIPE and self.text_mode else Input(self) if stdin == PIPE else None
            self.stdout = wrap(self._raw_output) if self._raw_output is not None else None
            self.stderr = wrap(self._raw_error) if self._raw_error is not None else None
            if stdin is None:
                self._data = b""
            elif stdin not in (PIPE, DEVNULL):
                if isinstance(stdin, int):
                    with open(stdin, "rb", closefd=False) as file:
                        self._data = file.read()
                else:
                    raw = getattr(stdin, "buffer", stdin)
                    content = raw.read()
                    self._data = content.encode() if isinstance(content, str) else content
            if stdin != PIPE:
                self._start()

        def _write(self, data, place, normal):
            if place is None:
                raw = getattr(normal, "buffer", None)
                if raw is not None:
                    raw.write(data)
                    raw.flush()
                else:
                    normal.write(data.decode(errors="replace"))
            elif place == DEVNULL:
                pass
            elif isinstance(place, int):
                while data:
                    data = data[os.write(place, data):]
            else:
                place.flush()
                fd = place.fileno()
                while data:
                    data = data[os.write(fd, data):]

        def _start(self):
            if self.returncode is not None:
                return
            merged = self._stderr == STDOUT or (self._stdout is None and self._stderr is None and sys.stdout is not None and MERGED)
            code, output, error = execute(self.args, self._shell, self._data, self._cwd, self._env, merged)
            self.returncode = code
            for data, raw, place, normal in ((output, self._raw_output, self._stdout, sys.stdout), (error, self._raw_error, self._stderr, sys.stderr)):
                if raw is not None:
                    io.BytesIO.write(raw, data)
                    raw.seek(0)
                elif data:
                    self._write(data, place, normal)

        def communicate(self, input=None, timeout=None):
            if self.stdin is not None and not self.stdin.closed:
                if input is not None:
                    self.stdin.write(input)
                self.stdin.close()
            self._start()
            read = lambda stream: None if stream is None else stream.read()
            return read(self.stdout), read(self.stderr)

        def wait(self, timeout=None):
            if self.stdin is not None and not self.stdin.closed:
                self.stdin.close()
            self._start()
            return self.returncode

        def poll(self):
            return self.returncode

        def send_signal(self, sig):
            pass

        terminate = kill = lambda self: None

        def __enter__(self):
            return self

        def __exit__(self, *_):
            for stream in (self.stdout, self.stderr):
                if stream is not None:
                    stream.close()
            self.wait()

        def __class_getitem__(cls, _):
            return cls

    subprocess.Popen = Popen


def patch_modules():
    """Ciò che sul Mac c'è e qui no: chi lo usa riceve una spiegazione, chi lo importa soltanto non se ne accorge."""
    import importlib.abc, importlib.machinery, types
    proxy = types.ModuleType("_scproxy")
    proxy._get_proxy_settings = proxy._get_proxies = lambda: {}
    sys.modules["_scproxy"] = proxy

    class Finder(importlib.abc.MetaPathFinder):
        def find_spec(self, name, path, target=None):
            if name != "urllib.request" or path is None:
                return None
            sys.meta_path.remove(self)
            spec = importlib.machinery.PathFinder.find_spec(name, path)
            execute_module = spec.loader.exec_module

            def exec_module(module):
                # Il caricatore è lo stesso per tutta la cartella: da qui in poi torna quello di prima.
                del spec.loader.exec_module
                execute_module(module)
                original = module.OpenerDirector.open

                def open_address(self, address, *a, **k):
                    text = address if isinstance(address, str) else address.full_url
                    if not text.startswith(("file:", "data:")):
                        host(kind="unsupported", name="una connessione a Internet")
                    return original(self, address, *a, **k)

                module.OpenerDirector.open = open_address

            spec.loader.exec_module = exec_module
            return spec

    sys.meta_path.insert(0, Finder())


def patch_system(request):
    patch_modules()
    patch_subprocess()
    import shutil

    def system(command):
        code, output, error = execute(command, True, b"", None, None, MERGED)
        for data, stream in ((output, sys.stdout), (error, sys.stderr)):
            if data:
                stream.buffer.write(data)
                stream.flush()
        return code << 8

    def replace(arguments, environment=None):
        code, output, error = execute(arguments, False, b"", None, environment, MERGED)
        for data, stream in ((output, sys.stdout), (error, sys.stderr)):
            stream.buffer.write(data)
        flush()
        raise SystemExit(code)

    os.system = system
    for name in ("execv", "execvp"):
        setattr(os, name, lambda file, arguments: replace([file, *list(arguments)[1:]]))
    for name in ("execve", "execvpe"):
        setattr(os, name, lambda file, arguments, environment: replace([file, *list(arguments)[1:]], environment))
    for name in ("execl", "execlp"):
        setattr(os, name, lambda file, *arguments: replace([file, *arguments[1:]]))
    for name in ("fork", "forkpty", "posix_spawn", "posix_spawnp", "spawnv", "spawnve", "spawnl", "spawnvp", "spawnlp"):
        setattr(os, name, unsupported("os." + name))
    original = shutil.which

    def which(command, mode=os.F_OK | os.X_OK, path=None):
        found = original(command, mode, path)
        return found if found or os.path.dirname(command) else host(kind="which", name=command).get("path")

    shutil.which = which


MERGED = False


def show(error):
    import traceback
    trace = error.__traceback__
    # Le righe di questo file non interessano a chi legge.
    while trace is not None and trace.tb_frame.f_code.co_filename.endswith(("_odk_avvio.py", "<frozen runpy>")):
        trace = trace.tb_next
    traceback.print_exception(type(error), error, trace)


def exit_code(value):
    if value is None:
        return 0
    if isinstance(value, int):
        return value & 255
    flush()
    print(value, file=sys.stderr)
    return 1


def start(path):
    global MERGED
    with open(path, encoding="utf-8") as file:
        request = json.load(file)
    old = os.getcwd()
    os.chdir(request["folder"])
    # Le variabili valgono solo per questo programma: quelle vere sono di tutta l'app.
    os.putenv = os.unsetenv = lambda *_: None
    os.environ._data.clear()
    os.environ._data.update({os.fsencode(k): os.fsencode(v) for k, v in request["environment"].items()})
    buffering = 1
    MERGED = request["output"] == request["error"]
    sys.stdin = sys.__stdin__ = open(request["input"], encoding="utf-8", errors="surrogateescape")
    fd = os.open(request["output"], os.O_WRONLY | os.O_APPEND | os.O_CREAT)
    sys.stdout = sys.__stdout__ = open(fd, "w", encoding="utf-8")
    sys.stderr = sys.__stderr__ = open(os.open(request["error"], os.O_WRONLY | os.O_APPEND | os.O_CREAT), "w", buffering=buffering, encoding="utf-8", errors="backslashreplace")
    patch_system(request)
    # Gli script chiedono se sono su un Mac: per loro la risposta è sì.
    sys.platform = "darwin"
    import platform
    platform.system = lambda: "Darwin"
    sys.dont_write_bytecode = True
    sys.path[:0] = [p for p in request["environment"].get("PYTHONPATH", "").split(":") if p]
    import types
    main = types.ModuleType("__main__")
    main.__builtins__ = builtins
    sys.modules["__main__"] = main
    kind, name, arguments = request["kind"], request["name"], request["arguments"]
    code = 0
    try:
        if kind == "module":
            import runpy
            sys.argv = [name, *arguments]
            sys.path.insert(0, os.getcwd())
            runpy._run_module_as_main(name)
        else:
            if kind == "file":
                sys.argv = [name, *arguments]
                target = os.path.join(name, "__main__.py") if os.path.isdir(name) else name
                sys.path.insert(0, name if os.path.isdir(name) else os.path.dirname(os.path.realpath(name)))
                main.__file__ = target
                with open(target, "rb") as file:
                    source = file.read()
                name = target
            else:
                sys.argv = ["-c" if kind == "text" else "-", *arguments]
                source = request["text"] if kind == "text" else sys.stdin.buffer.read()
                name = "<string>" if kind == "text" else "<stdin>"
                sys.path.insert(0, "")
            exec(compile(source, name, "exec", dont_inherit=True), main.__dict__)
    except SystemExit as error:
        code = exit_code(error.code)
    except Stopped:
        code = 126
    except ModuleNotFoundError as error:
        flush()
        show(error)
        code = 1
        # Con pip sul Mac potrebbe esserci: non si può sapere che cosa avrebbe fatto lo script.
        try:
            host(kind="unsupported", name=f"il modulo {error.name}")
        except Stopped:
            pass
    except BaseException as error:
        flush()
        show(error)
        code = 1
    try:
        import threading
        threading._shutdown()
    except BaseException:
        pass
    flush()
    # Se il programma ha letto l'input, chi l'ha avviato non lo ritrova.
    try:
        with open(request["input"] + ".letto", "w") as file:
            file.write(str(sys.__stdin__.buffer.raw.tell()))
    except Exception:
        pass
    os.chdir(old)
    return code
