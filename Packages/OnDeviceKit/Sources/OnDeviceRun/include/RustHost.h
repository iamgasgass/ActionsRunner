// Ciò che il compilatore di Rust e cargo chiedono all'app: le stesse strutture di OnDevice/rust/host.rs.
#ifndef RUST_HOST_H
#define RUST_HOST_H
#include <stddef.h>

typedef struct {
    const char *program;
    /// Terminati da NULL.
    const char *const *arguments, *const *environment;
    /// NULL se la cartella è quella di chi chiama.
    const char *folder;
    /// Ingresso, uscita ed errori: valgono solo durante la chiamata.
    int files[3];
} odk_request;

typedef struct {
    /// Il numero del programma avviato, oppure l'opposto di un codice `errno`.
    int (*spawn)(const odk_request *request);
    int (*wait)(int number, int *status, int options);
    int (*kill)(int number, int signal);
    void *(*open)(const char *path, char *message, size_t size);
    void *(*symbol)(void *library, const char *name);
    void *(*system_symbol)(void *library, const char *name);
    void (*leave)(int code);
} odk_hooks;
#endif
