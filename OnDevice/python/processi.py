"""`multiprocessing` dentro a un solo processo: iOS non permette di avviarne altri.

Ogni processo diventa un interprete separato, nel suo thread. Come sul Mac (metodo `spawn`), il programma principale si
rilegge con il nome `__mp_main__`, gli argomenti si copiano con pickle e le variabili globali non sono in comune.
Pipe, code e gestori sono quelli originali; qui ci sono solo le parti che userebbero un processo o la memoria del sistema.
"""
import fcntl, io, json, os, select, struct, sys, termios, threading, time
import _odk_host

CONTROL = _odk_host.control()
real_read, real_write, real_sleep = os.read, os.write, time.sleep
runners = []


def wait_for(fd, event, timeout=None):
    """Aspetta un file, ma si ferma se il programma va chiuso. Falso se il tempo è scaduto."""
    poll = select.poll()
    poll.register(CONTROL, select.POLLIN)
    if fd is not None:
        poll.register(fd, event)
    ready = dict(poll.poll(None if timeout is None else max(0, timeout) * 1000))
    if CONTROL in ready:
        raise SystemExit(1)
    return bool(ready)


def read(fd, count):
    wait_for(fd, select.POLLIN)
    return real_read(fd, count)


def write(fd, data):
    # Con così pochi byte una pipe libera non fa mai aspettare.
    wait_for(fd, select.POLLOUT)
    return real_write(fd, data[:512])


def sleep(seconds):
    if seconds < 0:
        raise ValueError("sleep length must be non-negative")
    end = time.monotonic() + seconds
    if seconds < 0.002:
        return real_sleep(seconds)
    while (left := end - time.monotonic()) > 0:
        wait_for(None, 0, left)


def close_all(stopped=False):
    """Aspetta i processi avviati; se il programma è stato fermato, ferma anche loro."""
    while alive := [thread for thread in runners if thread.is_alive()]:
        for thread in alive:
            if stopped or select.select([CONTROL], [], [], 0)[0]:
                _odk_host.stop(int(thread.name.split("-")[1]))
            thread.join(0.05)


# Semafori: una pipe con un byte per ogni posto libero, valida per tutti gli interpreti.

class SemLock:
    SEM_VALUE_MAX = 32767

    def __init__(self, kind, value, maxvalue, name=None, unlink=True, handle=None):
        self.kind, self.maxvalue, self.name = kind, maxvalue, None
        self.handle = list(handle or os.pipe())
        self._held, self._owner = 0, 0
        if handle is None:
            for fd in self.handle:
                os.set_blocking(fd, False)
            if value and real_write(self.handle[1], b"x" * value) != value:
                raise OSError("semaforo troppo grande")

    @classmethod
    def _rebuild(cls, handle, kind, maxvalue, name):
        return cls(kind, 0, maxvalue, handle=handle)

    def shared(self):
        return list(map(os.dup, self.handle))

    def __del__(self, close=os.close):
        for fd in getattr(self, "handle", ()):
            try:
                close(fd)
            except OSError:
                pass

    def _count(self):
        return self._held

    def _is_mine(self):
        return self._held > 0 and self._owner == threading.get_ident()

    def _get_value(self):
        return struct.unpack("i", fcntl.ioctl(self.handle[0], termios.FIONREAD, bytes(4)))[0]

    def _is_zero(self):
        return self._get_value() == 0

    def _after_fork(self):
        self._held = 0

    def acquire(self, block=True, timeout=None):
        if self.kind == 0 and self._is_mine():
            self._held += 1
            return True
        end = None if timeout is None else time.monotonic() + max(0, timeout)
        while True:
            try:
                real_read(self.handle[0], 1)
                break
            except BlockingIOError:
                if not block or not wait_for(self.handle[0], select.POLLIN, None if end is None else end - time.monotonic()):
                    return False
        self._held += 1
        self._owner = threading.get_ident()
        return True

    def release(self):
        if self.kind == 0:
            if not self._is_mine():
                raise AssertionError("attempt to release recursive lock not owned by thread")
            if self._held > 1:
                self._held -= 1
                return
        elif self._get_value() >= self.maxvalue:
            raise ValueError("semaphore or lock released too many times")
        self._held -= 1
        real_write(self.handle[1], b"x")

    def __enter__(self):
        return self.acquire()

    def __exit__(self, *_):
        self.release()


def sem_unlink(name):
    pass


# Memoria condivisa con un nome: un file nella cartella temporanea.

def _shared_path(name):
    return os.path.join(sys.modules["_odk_avvio"].REQUEST["shared"], "shm-" + name.strip("/").replace("/", "_"))


def shm_open(path, flags, mode=0o777):
    return os.open(_shared_path(path), flags, mode)


def shm_unlink(path):
    os.unlink(_shared_path(path))


# Processi.

class SharedFd:
    """Un file già duplicato per chi lo riceve: gli interpreti hanno gli stessi numeri."""
    def __init__(self, fd):
        self.fd = os.dup(fd)

    def detach(self):
        return self.fd


class Popen:
    method = "spawn"
    DupFd = SharedFd

    def __init__(self, process):
        from multiprocessing import context, reduction, spawn, util
        util._flush_std_streams()
        data, avvio = io.BytesIO(), sys.modules["_odk_avvio"]
        context.set_spawning_popen(self)
        try:
            reduction.dump(spawn.get_preparation_data(process._name), data)
            reduction.dump(process, data)
        finally:
            context.set_spawning_popen(None)
        self.returncode, self._code, self._stopped = None, None, 0
        self.pid = 100000 + _odk_host.key()
        # Anche un processo può avviarne altri: la cartella è la stessa per tutti.
        path = os.path.join(avvio.REQUEST["shared"], f"processo-{self.pid}")
        with open(path, "wb") as file:
            file.write(data.getbuffer())
        self.sentinel, ended = os.pipe()
        parent, self._alive = os.pipe()
        request = dict(avvio.REQUEST, kind="process", data=path, pid=self.pid, parent=parent, environment=dict(os.environ), input=os.devnull)
        with open(path + ".json", "w", encoding="utf-8") as file:
            json.dump(request, file)
        self.finalizer = util.Finalize(self, util.close_fds, (self.sentinel, self._alive))

        def run():
            try:
                self._code = _odk_host.run(path + ".json", self.pid)
            finally:
                for name in (path, path + ".json"):
                    os.unlink(name)
                os.close(ended)

        self._thread = threading.Thread(target=run, daemon=True, name=f"processo-{self.pid}")
        runners.append(self._thread)
        self._thread.start()

    def duplicate_for_child(self, fd):
        return fd

    def poll(self, flag=None):
        if self.returncode is None and select.select([self.sentinel], [], [], 0)[0]:
            self._thread.join()
            if self._thread in runners:
                runners.remove(self._thread)
            self.returncode = -self._stopped if self._stopped else self._code
        return self.returncode

    def wait(self, timeout=None):
        if self.returncode is None and wait_for(self.sentinel, select.POLLIN, timeout):
            self.poll()
        return self.returncode

    def _signal(self, number):
        if self.poll() is None:
            # Appena creato, l'interprete potrebbe non esserci ancora.
            while self.poll() is None:
                if _odk_host.stop(self.pid):
                    self._stopped = number
                    break
                real_sleep(0.005)

    def interrupt(self):
        self._signal(2)

    def terminate(self):
        self._signal(15)

    def kill(self):
        self._signal(9)

    def close(self):
        self.finalizer()


def fix_reduction(module):
    module.DupFd = module.AbstractReducer.DupFd = SharedFd
    module.HAVE_SEND_HANDLE = True


def fix_connection(module):
    module.Connection._recv.__defaults__ = (read,)
    module.Connection._send.__defaults__ = (write,)
    # I percorsi delle cartelle dell'app sono troppo lunghi per un socket locale.
    module.default_family = "AF_INET"
    module.families = ["AF_INET"]
    original = module.SocketListener.accept

    def accept(self):
        wait_for(self._socket.fileno(), select.POLLIN)
        return original(self)

    module.SocketListener.accept = accept


def fix_synchronize(module):
    def state(self):
        module.context.assert_spawning(self)
        lock = self._semlock
        return lock.shared(), lock.kind, lock.maxvalue, None

    module.SemLock.__getstate__ = state


def fix_popen(module):
    def launch(self, process):
        sys.modules["_odk_avvio"].host(kind="unsupported", name='multiprocessing con il metodo "fork"')

    module.Popen._launch = launch


# Value e Array: gli originali usano ctypes, che qui non c'è.

SIZES = {code: struct.calcsize(code) for code in "bBhHiIlLqQfd"} | {"c": 1}


class _Shared:
    def __init__(self, code, count, wrapper=None):
        from multiprocessing import heap
        if code not in SIZES:
            raise TypeError(f"bad typecode {code!r} (must be c, b, B, h, H, i, I, l, L, q, Q, f or d)")
        self._code, self._count = code, count
        self._wrapper = wrapper or heap.BufferWrapper(SIZES[code] * count or 1)
        self._view = self._wrapper.create_memoryview()[:SIZES[code] * count]
        if wrapper is None:
            self._view[:] = bytes(len(self._view))
        self._view = self._view.cast("B").cast(code)

    def __reduce__(self):
        from multiprocessing import context
        context.assert_spawning(self)
        return type(self), (self._code, self._count, self._wrapper)


class _Value(_Shared):
    @property
    def value(self):
        return self._view[0]

    @value.setter
    def value(self, new):
        self._view[0] = new


class _Array(_Shared):
    def __len__(self):
        return self._count

    def __getitem__(self, key):
        if isinstance(key, slice):
            found = [self._view[i] for i in range(*key.indices(self._count))]
            return b"".join(found) if self._code == "c" else found
        return self._view[key]

    def __setitem__(self, key, new):
        if isinstance(key, slice):
            places = range(*key.indices(self._count))
            new = [bytes([x]) for x in new] if self._code == "c" else list(new)
            if len(places) != len(new):
                raise ValueError("Can only assign sequence of same size")
            for place, item in zip(places, new):
                self._view[place] = item
        else:
            self._view[key] = new

    def __iter__(self):
        return iter(self[:]) if self._code != "c" else iter([self._view[i] for i in range(self._count)])

    def _check(self):
        if self._code != "c":
            raise AttributeError("value")

    @property
    def raw(self):
        self._check()
        return self[:]

    @raw.setter
    def raw(self, new):
        self._check()
        self[:len(new)] = new

    @property
    def value(self):
        return self.raw.split(b"\0", 1)[0]

    @value.setter
    def value(self, new):
        self._check()
        if len(new) > self._count:
            raise ValueError("bytes too long")
        self[:len(new)] = new
        if len(new) < self._count:
            self._view[len(new)] = b"\0"


def RawValue(typecode_or_type, *args):
    made = _Value(typecode_or_type, 1)
    if args:
        made.value = args[0]
    return made


def RawArray(typecode_or_type, size_or_initializer):
    if isinstance(size_or_initializer, int):
        return _Array(typecode_or_type, size_or_initializer)
    content = size_or_initializer if isinstance(size_or_initializer, (bytes, bytearray)) else list(size_or_initializer)
    made = _Array(typecode_or_type, len(content))
    made[:] = content
    return made


class _Synchronized:
    def __init__(self, obj, lock=None, ctx=None):
        if lock is None:
            if ctx is None:
                from multiprocessing import context
                ctx = context._default_context.get_context()
            lock = ctx.RLock()
        self._obj, self._lock = obj, lock
        self.acquire, self.release = lock.acquire, lock.release

    def __reduce__(self):
        from multiprocessing import context
        context.assert_spawning(self)
        return type(self), (self._obj, self._lock)

    def __enter__(self):
        return self._lock.__enter__()

    def __exit__(self, *a):
        return self._lock.__exit__(*a)

    def get_obj(self):
        return self._obj

    def get_lock(self):
        return self._lock

    def _forward(name):
        def get(self):
            with self._lock:
                return getattr(self._obj, name)

        def put(self, new):
            with self._lock:
                setattr(self._obj, name, new)

        return property(get, put)

    value = _forward("value")
    del _forward


class Synchronized(_Synchronized):
    pass


class SynchronizedArray(_Synchronized):
    def __len__(self):
        return len(self._obj)

    def __getitem__(self, key):
        with self._lock:
            return self._obj[key]

    def __setitem__(self, key, new):
        with self._lock:
            self._obj[key] = new

    def __iter__(self):
        return (self[i] for i in range(len(self)))


class SynchronizedString(SynchronizedArray):
    raw = property(lambda self: self._obj.raw, lambda self, new: setattr(self._obj, "raw", new))


def synchronized(obj, lock=None, ctx=None):
    if not isinstance(obj, _Array):
        return Synchronized(obj, lock, ctx)
    return (SynchronizedString if obj._code == "c" else SynchronizedArray)(obj, lock, ctx)


def _guarded(obj, lock, ctx):
    if lock is False:
        return obj
    if lock in (True, None):
        lock = (ctx.RLock() if ctx else None)
    elif not hasattr(lock, "acquire"):
        raise AttributeError(f"{lock!r} has no method 'acquire'")
    return synchronized(obj, lock, ctx)


def Value(typecode_or_type, *args, lock=True, ctx=None):
    return _guarded(RawValue(typecode_or_type, *args), lock, ctx)


def Array(typecode_or_type, size_or_initializer, *, lock=True, ctx=None):
    return _guarded(RawArray(typecode_or_type, size_or_initializer), lock, ctx)


def copy(obj):
    made = type(obj)(obj._code, obj._count)
    made._view[:] = obj._view
    return made


def nothing(*_, **__):
    pass


#: Ciò che i moduli finti contengono.
MODULES = {
    "_multiprocessing": dict(SemLock=SemLock, sem_unlink=sem_unlink, flags={}),
    "_posixshmem": dict(shm_open=shm_open, shm_unlink=shm_unlink),
    "multiprocessing.popen_spawn_posix": dict(Popen=Popen),
    "multiprocessing.popen_forkserver": dict(Popen=Popen),
    "multiprocessing.resource_tracker": dict(register=nothing, unregister=nothing, ensure_running=nothing, getfd=nothing),
    "multiprocessing.sharedctypes": dict(RawValue=RawValue, RawArray=RawArray, Value=Value, Array=Array, copy=copy, synchronized=synchronized),
}
AFTER = {"multiprocessing.reduction": fix_reduction, "multiprocessing.connection": fix_connection, "multiprocessing.synchronize": fix_synchronize, "multiprocessing.popen_fork": fix_popen}


def child(request):
    """Il corpo di un processo: come `spawn.spawn_main`, con i dati presi da un file."""
    os.getpid = lambda: request["pid"]
    from multiprocessing import spawn, util
    here = os.getcwd()
    real, os.chdir = os.chdir, lambda path: None if os.path.realpath(path) == os.path.realpath(here) else real(path)
    try:
        code = spawn._main(os.open(request["data"], os.O_RDONLY), request["parent"])
    finally:
        os.chdir = real
        try:
            os.close(request["parent"])
        except OSError:
            pass
    return code or 0
