"""Prepara un programma Python che gira dentro all'app: iOS non permette di avviare altri programmi.

La richiesta è un file JSON con cartella, variabili d'ambiente, argomenti e i file da usare come input e output.
Ciò che il programma avvia (`subprocess`, `os.system`, …) lo esegue l'interprete della shell scritto in Swift.
"""
import base64, builtins, io, json, os, sys
import _odk_host


class Stopped(BaseException):
    """Il programma chiede qualcosa che qui non si può fare: si ferma, e l'app dice perché."""


def host(**request):
    answer = json.loads(_odk_host.call(json.dumps(dict(request, installing=in_pip()))))
    if "unsupported" in answer:
        raise Stopped(answer["unsupported"])
    return answer


INSTALLING = False


def in_pip():
    """Vero in pip e in ciò che avvia: lì un compilatore che manca è normale, e il pacchetto ripiega su Python."""
    return INSTALLING or "PIP_BUILD_TRACKER" in os.environ


def unsupported(name):
    def call(*_, **__):
        if in_pip():
            raise OSError(78, "Function not implemented", name)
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
    """Sostituisce i moduli che su iOS non ci sono, e ritocca quelli che contano su un altro processo."""
    import importlib.abc, importlib.machinery, types
    import _odk_pacchetti as packages, _odk_processi as processes
    fakes = dict(processes.MODULES, _scproxy=dict(_get_proxy_settings=dict, _get_proxies=dict))

    class Fake(importlib.abc.Loader):
        def __init__(self, content):
            self.content = content

        def create_module(self, spec):
            return None

        def exec_module(self, module):
            module.__dict__.update(self.content)

    class After(importlib.abc.Loader):
        """Il caricatore normale, con qualcosa da fare subito dopo."""
        def __init__(self, loader, fix):
            self.loader, self.fix = loader, fix

        def __getattr__(self, name):
            return getattr(self.loader, name)

        def create_module(self, spec):
            return self.loader.create_module(spec)

        def exec_module(self, module):
            module.__spec__.loader = module.__loader__ = self.loader
            self.loader.exec_module(module)
            self.fix(module)

    class Finder(importlib.abc.MetaPathFinder):
        def find_spec(self, name, path, target=None):
            content = fakes.get(name) or packages.fake(name)
            if content is not None:
                return importlib.machinery.ModuleSpec(name, Fake(content))
            fix = processes.AFTER.get(name) or packages.after(name)
            if fix is not None:
                spec = importlib.machinery.PathFinder.find_spec(name, path)
                if spec is not None and spec.loader is not None:
                    spec.loader = After(spec.loader, fix)
                return spec
            if name == "pip" and importlib.machinery.PathFinder.find_spec(name, path) is None:
                packages.prepare_pip(REQUEST)
            return None

    sys.meta_path.insert(0, Finder())


def patch_signals():
    """I segnali sono di tutta l'app: un programma può scegliere che cosa farne, ma senza toccarli davvero."""
    import signal, time
    import _odk_processi as processes
    handlers = {}

    def set_handler(number, handler):
        old = handlers.get(number, signal.default_int_handler if number == signal.SIGINT else signal.SIG_DFL)
        handlers[number] = handler
        return old

    signal.signal = set_handler
    signal.getsignal = lambda number: handlers.get(number, signal.default_int_handler if number == signal.SIGINT else signal.SIG_DFL)
    signal.set_wakeup_fd = lambda fd, **_: -1
    signal.siginterrupt = lambda *_: None
    for name in ("alarm", "setitimer", "pause", "sigwait", "pthread_kill"):
        setattr(signal, name, unsupported("signal." + name))

    def send(number):
        handler = signal.getsignal(number)
        if callable(handler):
            handler(number, sys._getframe(1))
        elif handler == signal.SIG_DFL and number not in (0, signal.SIGCHLD, signal.SIGWINCH, signal.SIGURG, signal.SIGCONT, signal.SIGPIPE):
            raise SystemExit(128 + number)

    def kill(pid, number):
        if pid in (os.getpid(), 0):
            return send(number)
        for thread in processes.runners:
            if thread.name == f"processo-{pid}" and thread.is_alive():
                if number:
                    processes._odk_host.stop(pid)
                return
        raise ProcessLookupError(3, "No such process")

    signal.raise_signal = send
    os.kill, os.killpg = kill, unsupported("os.killpg")
    time.sleep = processes.sleep


class Quit(BaseException):
    """`os._exit`: finisce subito, ma senza chiudere l'app."""


def protect(request):
    """Un programma del progetto non ha motivo di leggere i dati di quest'app, soprattutto se può usare Internet."""
    real = os.path.realpath
    home = real(request["home"]) + "/"
    allowed = tuple(real(p) + "/" for p in request["allowed"])

    def check(path):
        if isinstance(path, (str, bytes, os.PathLike)):
            full = real(os.fsdecode(path)) + "/"
            if full.startswith(home) and not full.startswith(allowed) and not any(a.startswith(full) for a in allowed):
                raise PermissionError(1, "Operation not permitted", os.fsdecode(path))

    one = {"open", "os.listdir", "os.scandir", "os.remove", "os.rmdir", "os.mkdir", "os.chmod", "os.truncate", "os.utime", "shutil.rmtree"}
    two = {"os.rename", "os.link", "os.symlink"}

    def hook(event, arguments):
        if event in one:
            check(arguments[0])
        elif event in two:
            check(arguments[0])
            check(arguments[1])

    sys.addaudithook(hook)


def patch_system(request):
    patch_modules()
    patch_subprocess()
    patch_signals()
    import shutil, threading
    import _odk_processi as processes

    def leave(code=0):
        global QUIT
        QUIT = code & 255
        if threading.current_thread() is not threading.main_thread():
            processes._odk_host.stop(request.get("pid", 0))
            raise SystemExit

        # Nessun `except` o `finally` del programma deve poter continuare: la prima riga di ognuno solleva di nuovo.
        def again(code, line):
            if code is not start.__code__ and code is not leave.__code__:
                raise Quit

        watch = sys.monitoring
        watch.use_tool_id(4, "uscita")
        watch.register_callback(4, watch.events.LINE, again)
        watch.set_events(4, watch.events.LINE)
        raise Quit

    os._exit = leave
    os.abort = lambda: leave(134)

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
        return found if found or os.path.dirname(command) else host(kind="which", name=command, path=os.environ.get("PATH", "")).get("path")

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


REQUEST = {}
QUIT = None


def run(request, main):
    """Il programma chiesto. Restituisce il suo codice di uscita."""
    import _odk_pacchetti as packages
    kind, name, arguments = request["kind"], request["name"], request["arguments"]
    if kind == "process":
        import _odk_processi as processes
        return processes.child(request)
    if kind == "module":
        if name == "ensurepip":
            return 0
        sys.argv = [name, *arguments]
        if name == "venv":
            return packages.make_venv(arguments)
        import runpy
        sys.path.insert(0, os.getcwd())
        if name.split(".")[0] == "pip":
            packages.prepare_pip(request)
        runpy._run_module_as_main(name)
        return 0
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
    return 0


def finish():
    """Ciò che Python fa alla fine di un programma, qui prima che l'interprete si chiuda."""
    import atexit, threading
    import _odk_processi as processes
    for step in (threading._shutdown, atexit._run_exitfuncs, flush):
        try:
            step()
        except BaseException:
            pass
    processes.close_all()
    processes._odk_host.finish()
    for thread in threading.enumerate():
        if thread is not threading.current_thread():
            thread.join(0.2)


def start(path):
    global MERGED, REQUEST
    with open(path, encoding="utf-8") as file:
        request = REQUEST = json.load(file)
    old, is_process = os.getcwd(), request["kind"] == "process"
    if not is_process:
        os.chdir(request["folder"])
    # Le variabili valgono solo per questo programma: quelle vere sono di tutta l'app.
    os.putenv = os.unsetenv = lambda *_: None
    os.environ._data.clear()
    os.environ._data.update({os.fsencode(k): os.fsencode(v) for k, v in request["environment"].items()})
    MERGED = request["output"] == request["error"]
    sys.stdin = sys.__stdin__ = open(request["input"], encoding="utf-8", errors="surrogateescape")
    sys.stdout = sys.__stdout__ = open(os.open(request["output"], os.O_WRONLY | os.O_APPEND | os.O_CREAT), "w", encoding="utf-8")
    sys.stderr = sys.__stderr__ = open(os.open(request["error"], os.O_WRONLY | os.O_APPEND | os.O_CREAT), "w", buffering=1, encoding="utf-8", errors="backslashreplace")
    # Gli script chiedono se sono su un Mac: per loro la risposta è sì. subprocess invece deve sapere che è iOS.
    import subprocess, threading
    sys.platform = "darwin"
    threading.stack_size(16 << 20)
    patch_system(request)
    import platform
    platform.system = lambda: "Darwin"
    sys.dont_write_bytecode = True
    import _odk_pacchetti as packages
    packages.use_prefix(request)
    folders = [p for p in request["environment"].get("PYTHONPATH", "").split(":") if p]
    sys.path[:0] = folders
    protect(request)
    if folders:
        try:
            import sitecustomize
        except ImportError:
            pass
    import types
    main = types.ModuleType("__main__")
    main.__builtins__ = builtins
    sys.modules["__main__"] = main
    try:
        code = run(request, main)
    except SystemExit as error:
        code = exit_code(error.code)
    except Quit:
        sys.monitoring.set_events(4, 0)
        code = QUIT
    except Stopped:
        code = 126
    except ModuleNotFoundError as error:
        flush()
        show(error)
        code = 1
        # Con pip sul Mac potrebbe esserci: non si può sapere che cosa avrebbe fatto lo script.
        if not in_pip() and not is_process:
            try:
                host(kind="module", name=(error.name or "").split(".")[0])
            except Stopped:
                pass
    except BaseException as error:
        flush()
        show(error)
        code = 1
    # Chi viene fermato proprio qui deve comunque chiudere i processi che ha avviato.
    for _ in range(8):
        try:
            if QUIT is None:
                finish()
            else:
                import _odk_processi as processes
                processes.close_all(True)
            break
        except BaseException:
            pass
    code = code if QUIT is None else QUIT
    if not is_process:
        # Se il programma ha letto l'input, chi l'ha avviato non lo ritrova.
        try:
            with open(request["input"] + ".letto", "w") as file:
                file.write(str(sys.__stdin__.buffer.raw.tell()))
        except Exception:
            pass
        os.chdir(old)
    return code
