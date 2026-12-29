#include "PythonShim.h"
#include <Python.h>

#define EXPORT __attribute__((visibility("default")))

static odk_python_host current_host;
static void *current_context;
static int is_running;

static PyObject *host_call(PyObject *module, PyObject *argument) {
    const char *text = PyUnicode_AsUTF8(argument);
    if (!text) return NULL;
    char *answer = current_host(current_context, text);
    if (!answer) return PyErr_NoMemory();
    PyObject *result = PyUnicode_DecodeUTF8(answer, (Py_ssize_t)strlen(answer), "surrogateescape");
    free(answer);
    return result;
}

static PyMethodDef methods[] = {{"call", host_call, METH_O, NULL}, {NULL, NULL, 0, NULL}};
static PyModuleDef_Slot slots[] = {{Py_mod_multiple_interpreters, Py_MOD_MULTIPLE_INTERPRETERS_SUPPORTED}, {0, NULL}};
static struct PyModuleDef definition = {PyModuleDef_HEAD_INIT, .m_name = "_odk_host", .m_size = 0, .m_methods = methods, .m_slots = slots};
static PyObject *make_module(void) { return PyModuleDef_Init(&definition); }

static int start(const char *request) {
    int code = -1;
    PyObject *module = PyImport_ImportModule("_odk_avvio");
    PyObject *result = module ? PyObject_CallMethod(module, "start", "s", request) : NULL;
    if (result) code = (int)PyLong_AsLong(result);
    if (PyErr_Occurred()) PyErr_Print();
    Py_XDECREF(result);
    Py_XDECREF(module);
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

EXPORT int odk_python_run(const char *library, const char *request, odk_python_host host, void *context) {
    odk_python_host old_host = current_host;
    void *old_context = current_context;
    current_host = host;
    current_context = context;
    int code = -1;
    if (is_running) {
        PyThreadState *outer = PyThreadState_Get(), *inner = Py_NewInterpreter();
        if (inner) {
            code = start(request);
            Py_EndInterpreter(inner);
        }
        PyThreadState_Swap(outer);
    } else {
        static int is_registered;
        if (!is_registered) { PyImport_AppendInittab("_odk_host", make_module); is_registered = 1; }
        if (!PyStatus_Exception(set_up(library))) {
            is_running = 1;
            code = start(request);
            is_running = 0;
            Py_FinalizeEx();
        }
    }
    current_host = old_host;
    current_context = old_context;
    return code;
}

static int stop(void *unused) {
    PyErr_SetNone(PyExc_KeyboardInterrupt);
    return -1;
}
EXPORT void odk_python_interrupt(void) { if (is_running) Py_AddPendingCall(stop, NULL); }
