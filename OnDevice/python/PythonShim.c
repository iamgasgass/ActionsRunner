#include "PythonShim.h"
#include <Python.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <sys/resource.h>
#include <unistd.h>

#define EXPORT __attribute__((visibility("default")))

// Ogni programma ha un interprete suo. Quelli avviati da `multiprocessing` girano insieme, ciascuno nel suo thread.
typedef struct program {
    struct program *next;
    PyInterpreterState *interpreter;
    unsigned long thread;
    long key;
    int control[2];
    odk_python_host host;
    void *context;
} program;

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static program *programs;
static int is_running, is_stopped;
static long last_key;

static program *current(void) {
    PyObject *dict = PyInterpreterState_GetDict(PyInterpreterState_Get());
    PyObject *capsule = dict ? PyDict_GetItemString(dict, "odk") : NULL;
    return capsule ? PyCapsule_GetPointer(capsule, NULL) : NULL;
}

/// Chi aspetta su un file si sveglia quando la pipe di controllo ha qualcosa da leggere; chi calcola riceve l'eccezione.
/// Si chiama senza il GIL: `lock` si prende sempre prima.
static int stop(long key, int everything) {
    int found = 0;
    pthread_mutex_lock(&lock);
    for (program *p = programs; p; p = p->next) {
        if (!everything && p->key != key) continue;
        found = 1;
        PyThreadState *state = PyThreadState_New(p->interpreter);
        PyEval_RestoreThread(state);
        PyThreadState_SetAsyncExc(p->thread, everything ? PyExc_KeyboardInterrupt : PyExc_SystemExit);
        PyThreadState_Clear(state);
        PyThreadState_DeleteCurrent();
        if (write(p->control[1], "x", 1) < 0) { /* la pipe è già piena: basta */ }
    }
    pthread_mutex_unlock(&lock);
    return found;
}

static PyObject *host_call(PyObject *module, PyObject *argument) {
    const char *text = PyUnicode_AsUTF8(argument);
    program *me = current();
    if (!text || !me) return NULL;
    char *answer = me->host(me->context, text);
    if (!answer) return PyErr_NoMemory();
    PyObject *result = PyUnicode_DecodeUTF8(answer, (Py_ssize_t)strlen(answer), "surrogateescape");
    free(answer);
    return result;
}

static PyObject *host_control(PyObject *module, PyObject *unused) {
    program *me = current();
    return me ? PyLong_FromLong(me->control[0]) : NULL;
}

static PyObject *host_key(PyObject *module, PyObject *unused) { return PyLong_FromLong(++last_key); }

static int run(const char *library, const char *request, odk_python_host host, void *context, long key);

static PyObject *host_run(PyObject *module, PyObject *arguments) {
    const char *request;
    long key;
    program *me = current();
    if (!me || !PyArg_ParseTuple(arguments, "sl", &request, &key)) return NULL;
    return PyLong_FromLong(run(NULL, request, me->host, me->context, key));
}

static PyObject *host_stop(PyObject *module, PyObject *argument) {
    long key = PyLong_AsLong(argument);
    if (key == -1 && PyErr_Occurred()) return NULL;
    int found;
    Py_BEGIN_ALLOW_THREADS
    found = stop(key, 0);
    Py_END_ALLOW_THREADS
    return PyBool_FromLong(found);
}

/// Alla fine di un programma: sveglia i suoi thread rimasti in attesa.
static PyObject *host_finish(PyObject *module, PyObject *unused) {
    program *me = current();
    if (me && write(me->control[1], "x", 1) < 0) PyErr_Clear();
    Py_RETURN_NONE;
}

static PyMethodDef methods[] = {
    {"call", host_call, METH_O, NULL}, {"control", host_control, METH_NOARGS, NULL}, {"key", host_key, METH_NOARGS, NULL}, {"run", host_run, METH_VARARGS, NULL},
    {"stop", host_stop, METH_O, NULL}, {"finish", host_finish, METH_NOARGS, NULL}, {NULL, NULL, 0, NULL}};
static PyModuleDef_Slot slots[] = {{Py_mod_multiple_interpreters, Py_MOD_MULTIPLE_INTERPRETERS_SUPPORTED}, {0, NULL}};
static struct PyModuleDef definition = {PyModuleDef_HEAD_INIT, .m_name = "_odk_host", .m_size = 0, .m_methods = methods, .m_slots = slots};
static PyObject *make_module(void) { return PyModuleDef_Init(&definition); }

static int start(program *me, const char *request) {
    int code = -1;
    PyObject *dict = PyInterpreterState_GetDict(me->interpreter), *capsule = PyCapsule_New(me, NULL, NULL);
    if (dict && capsule) PyDict_SetItemString(dict, "odk", capsule);
    Py_XDECREF(capsule);
    Py_BEGIN_ALLOW_THREADS
    pthread_mutex_lock(&lock);
    me->next = programs;
    programs = me;
    pthread_mutex_unlock(&lock);
    Py_END_ALLOW_THREADS
    PyObject *module = is_stopped ? NULL : PyImport_ImportModule("_odk_avvio");
    PyObject *result = module ? PyObject_CallMethod(module, "start", "s", request) : NULL;
    if (result) code = (int)PyLong_AsLong(result);
    if (PyErr_Occurred()) {
        // PyErr_Print con SystemExit chiuderebbe tutta l'app. Un programma fermato mentre stava finendo arriva qui.
        if (PyErr_ExceptionMatches(PyExc_SystemExit) || PyErr_ExceptionMatches(PyExc_KeyboardInterrupt)) { PyErr_Clear(); code = 1; } else PyErr_Print();
    }
    Py_XDECREF(result);
    Py_XDECREF(module);
    Py_BEGIN_ALLOW_THREADS
    pthread_mutex_lock(&lock);
    for (program **p = &programs; *p; p = &(*p)->next) if (*p == me) { *p = me->next; break; }
    pthread_mutex_unlock(&lock);
    Py_END_ALLOW_THREADS
    // Un arresto chiesto proprio alla fine non deve colpire la chiusura dell'interprete.
    PyThreadState_SetAsyncExc(me->thread, NULL);
    PyErr_Clear();
    return code;
}

static PyStatus set_up(const char *library) {
    PyPreConfig before;
    PyPreConfig_InitIsolatedConfig(&before);
    before.utf8_mode = 1;
    PyStatus status = Py_PreInitialize(&before);
    if (PyStatus_Exception(status)) return status;
    PyConfig config;
    PyConfig_InitIsolatedConfig(&config);
    config.write_bytecode = 0;
    config.install_signal_handlers = 0;
    config.module_search_paths_set = 1;
#ifdef __APPLE__
    config.use_system_logger = 0;
#endif
    wchar_t *path = Py_DecodeLocale(library, NULL);
    status = path ? PyWideStringList_Append(&config.module_search_paths, path) : PyStatus_NoMemory();
    // Con queste Python non cerca una sua installazione accanto all'app.
    PyConfig_SetString(&config, &config.executable, L"/usr/bin/python3");
    for (int i = 0; i < 4; i++) {
        wchar_t **field = i == 0 ? &config.prefix : i == 1 ? &config.exec_prefix : i == 2 ? &config.base_prefix : &config.base_exec_prefix;
        PyConfig_SetString(&config, field, L"/usr");
    }
    PyConfig_SetString(&config, &config.home, L"/usr");
    if (!PyStatus_Exception(status)) status = Py_InitializeFromConfig(&config);
    PyConfig_Clear(&config);
    PyMem_RawFree(path);
    return status;
}

static int run(const char *library, const char *request, odk_python_host host, void *context, long key) {
    program me = {.host = host, .context = context, .key = key, .thread = PyThread_get_thread_ident()};
    if (pipe(me.control)) return -1;
    for (int i = 0; i < 2; i++) { fcntl(me.control[i], F_SETFL, O_NONBLOCK); fcntl(me.control[i], F_SETFD, FD_CLOEXEC); }
    int code = -1;
    if (is_running) {
        PyThreadState *outer = PyThreadState_Get(), *inner = Py_NewInterpreter();
        if (inner) {
            me.interpreter = inner->interp;
            code = start(&me, request);
            Py_EndInterpreter(inner);
        }
        PyThreadState_Swap(outer);
    } else {
        static int is_registered;
        // Scrivere in una pipe chiusa deve dare un errore a Python, non chiudere l'app.
        if (!is_registered) {
            PyImport_AppendInittab("_odk_host", make_module);
            signal(SIGPIPE, SIG_IGN);
            // iOS parte da 256 file aperti per app: tra pipe e semafori, multiprocessing ne usa molti.
            struct rlimit files;
            if (getrlimit(RLIMIT_NOFILE, &files) == 0 && files.rlim_cur < 4096) {
                files.rlim_cur = files.rlim_max < 4096 ? files.rlim_max : 4096;
                setrlimit(RLIMIT_NOFILE, &files);
            }
            is_registered = 1;
        }
        if (!PyStatus_Exception(set_up(library))) {
            is_running = 1;
            me.interpreter = PyInterpreterState_Get();
            code = start(&me, request);
            Py_FinalizeEx();
            is_running = is_stopped = 0;
        }
    }
    close(me.control[0]);
    close(me.control[1]);
    return code;
}

EXPORT int odk_python_run(const char *library, const char *request, odk_python_host host, void *context) { return run(library, request, host, context, 0); }

EXPORT void odk_python_interrupt(void) {
    pthread_mutex_lock(&lock);
    int is_there = programs != NULL;
    if (is_there) is_stopped = 1;
    pthread_mutex_unlock(&lock);
    if (is_there) stop(0, 1);
}
