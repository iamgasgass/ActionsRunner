// Esegue codice arm64 appena compilato, che iOS non lascia avviare perché non è firmato: lo legge un'istruzione alla volta.
// Le funzioni di sistema e dell'app si chiamano davvero, con gli stessi registri e la stessa pila.
#ifndef ONDEVICE_RUN_H
#define ONDEVICE_RUN_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/// Vero se l'app gira su un processore arm64.
bool odrun_is_available(void);

/// Aggiunge del codice, che deve restare in memoria e non essere eseguibile. Da qui in poi anche il resto dell'app può chiamarne
/// le funzioni con un puntatore qualunque. Restituisce falso se non c'è più posto.
bool odrun_add_code(const void *code, size_t size);
void odrun_remove_code(const void *code);

typedef struct {
    uint64_t x[8];
    /// 0 se la funzione è tornata; altrimenti il motivo per cui si è fermata.
    int status;
    /// Il codice di uscita, se il programma ha chiamato `exit`.
    int code;
    char message[256];
} odrun_result;

enum { ODRUN_DONE = 0, ODRUN_EXITED = 1, ODRUN_TRAPPED = 2, ODRUN_CANCELLED = 3 };

/// Chiama una funzione del codice aggiunto, con fino a otto numeri o puntatori.
odrun_result odrun_call(const void *function, const uint64_t *arguments, int count);

/// Da usare al posto di `exit`, `abort` e simili: ferma il programma e fa tornare `odrun_call`, da qualunque thread del programma.
_Noreturn void odrun_exit(int code);
_Noreturn void odrun_trap(const char *message);

/// Ferma appena possibile i programmi in corso, se il valore non è zero.
extern volatile int odrun_stop;

/// Istruzioni eseguite dal thread, per le prove.
uint64_t odrun_count(void);
#endif
