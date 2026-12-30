// Le funzioni del sistema per le librerie in Rust, che hanno le loro con lo stesso nome (OnDevice/rust/host.rs).
#ifndef __APPLE__
#define _GNU_SOURCE
#endif
#include "OnDeviceRun.h"
#include <dlfcn.h>
#include <string.h>
#include <sys/uio.h>
#include <unistd.h>

// `dlsym` guarda chi la chiama. Se il compilatore la mettesse in coda, saltandoci invece di chiamarla, sembrerebbe la libreria in Rust, che troverebbe
// la propria `write`: si chiamerebbe da sola fino a esaurire la pila.
__attribute__((noinline)) void *odrun_system_symbol(void *library, const char *name) {
    void *found = NULL;
    if (library == RTLD_DEFAULT || !library) {
        // Prese dal linker dell'app, non cercate.
        if (!strcmp(name, "write")) return (void *)write;
        if (!strcmp(name, "writev")) return (void *)writev;
        static void *system;
        if (!system) {
#ifdef __APPLE__
            system = dlopen("/usr/lib/libSystem.B.dylib", RTLD_NOW | RTLD_NOLOAD);
#else
            system = dlopen("libc.so.6", RTLD_NOW | RTLD_NOLOAD);
#endif
        }
        if (system) found = dlsym(system, name);
    }
    if (!found) found = dlsym(library, name);
    __asm__ volatile("" : : "r"(found) : "memory");
    return found;
}
