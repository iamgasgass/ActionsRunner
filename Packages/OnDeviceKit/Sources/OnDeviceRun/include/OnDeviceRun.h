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

/// Chiama una funzione dell'app che può finire dentro al codice aggiunto: se quello si ferma con un errore, si torna qui.
odrun_result odrun_protect(void (*function)(void *), void *context);

// MARK: Librerie e programmi

/// Una libreria (.dylib) o un programma per arm64 messo in memoria senza passare dal sistema, che accetterebbe solo quelli firmati.
typedef struct odrun_image odrun_image;
/// L'indirizzo di un simbolo, scritto come nel file (`_malloc`), oppure NULL.
typedef void *(*odrun_resolver)(const char *symbol, void *context);

/// Legge il file, lo sistema in memoria e collega i simboli. Con un errore restituisce NULL e lo spiega in `message` (almeno 256 byte).
/// I tipi di Swift e le classi di Objective-C si dichiarano al sistema, che da lì in poi li trova per nome: per questo non si può più togliere.
odrun_image *odrun_load(const void *data, size_t size, odrun_resolver resolver, void *context, char *message);
/// Esegue ciò che la libreria fa appena caricata.
odrun_result odrun_initialize(odrun_image *image);
/// Un simbolo che il file esporta, scritto come nel file.
void *odrun_symbol(const odrun_image *image, const char *name);
/// Il punto da cui parte un programma, oppure NULL per una libreria.
void *odrun_entry(const odrun_image *image);
/// L'inizio di una sezione, e quanto è lunga.
void *odrun_section(const odrun_image *image, const char *name, size_t *size);

/// Da usare al posto di `exit`, `abort` e simili: ferma il programma e fa tornare `odrun_call`, da qualunque thread del programma.
_Noreturn void odrun_exit(int code);
_Noreturn void odrun_trap(const char *message);

/// Ferma appena possibile i programmi in corso, se il valore non è zero.
extern volatile int odrun_stop;

/// Istruzioni eseguite dal thread, per le prove.
uint64_t odrun_count(void);
#endif
