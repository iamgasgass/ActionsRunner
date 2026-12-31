// Esegue codice arm64 appena compilato, che iOS non lascia avviare perché non è firmato: lo legge un'istruzione alla volta.
// Le funzioni di sistema e dell'app si chiamano davvero, con gli stessi registri e la stessa pila.
#ifndef ONDEVICE_RUN_H
#define ONDEVICE_RUN_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <signal.h>
#include "RustHost.h"

/// Vero se l'app gira su un processore arm64.
bool odrun_is_available(void);

/// Aggiunge del codice, che deve restare in memoria e non essere eseguibile. Da qui in poi anche il resto dell'app può chiamarne
/// le funzioni con un puntatore qualunque. Restituisce falso se non c'è più posto.
/// - copy: dove leggere le istruzioni, se al loro posto c'è quello che mette `odrun_cover`. Su iPhone serve sempre.
/// - starts: un bit per istruzione, acceso dove comincia una funzione che non si è potuta coprire. Può mancare.
bool odrun_add_code(const void *code, size_t size, const void *copy, const uint8_t *starts);
/// Mette al posto di quelle pagine, che devono essere intere, delle istruzioni non valide che stanno nel file firmato dell'app.
/// iOS chiude l'app a chi salta in una pagina senza firma, senza un segnale da gestire; con queste il segnale arriva.
bool odrun_cover(void *start, size_t size);
void odrun_remove_code(const void *code);
/// Il codice resta, ma chi ci entra torna subito indietro: può essere un thread creato poco prima che il programma finisse.
void odrun_retire_code(const void *code, bool is_retired);

/// Dove sono le tabelle per risalire le chiamate di un'immagine: servono alle eccezioni di C++ e ai panic di Rust.
typedef struct { uintptr_t base, dwarf; size_t dwarf_size; uintptr_t compact; size_t compact_size; } odrun_unwinding;
bool odrun_add_unwinding(const void *start, size_t size, odrun_unwinding tables);
void odrun_remove_unwinding(const void *start);
/// Vero se questo sistema accetta quelle tabelle. Altrimenti un programma che lancia un'eccezione si ferma.
bool odrun_has_exceptions(void);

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
/// Esegue un programma dall'inizio alla fine, su un thread suo, e ferma tutti quelli che lascia. `status` è sempre ODRUN_EXITED se è finito da solo.
/// `is_cancelled`, se c'è, si chiede ogni tanto.
odrun_result odrun_run(odrun_image *image, int argc, char **argv, char **environment, bool (*is_cancelled)(void *), void *context);
/// Vero se contiene tipi di Swift o classi di Objective-C: non si può più togliere, e per eseguirla di nuovo si riusa.
bool odrun_is_permanent(const odrun_image *image);
/// Toglie dalla memoria un'immagine che non è permanente.
void odrun_unload(odrun_image *image);

/// Da usare al posto di `exit`, `abort` e simili: ferma il programma e fa tornare `odrun_call`, da qualunque thread del programma.
_Noreturn void odrun_exit(int code);
_Noreturn void odrun_trap(const char *message);

/// Le parole con cui l'app crede di essere stata avviata, che un programma può chiedere al sistema. Restituisce quelle di prima.
typedef struct { char **words; int count; } odrun_words;
odrun_words odrun_set_arguments(odrun_words words);

/// Da usare al posto di `malloc_zone_register`, `malloc_zone_unregister` e `malloc_get_all_zones`: il programma vede i suoi gestori della memoria, l'app no.
void odrun_zone_register(void *zone);
void odrun_zone_unregister(void *zone);
int odrun_zones(unsigned task, void *reader, void ***list, unsigned *count);
/// Da chiamare prima di ogni programma.
void odrun_forget_zones(void);

/// Una libreria che il programma usa, già caricata: si prepara e si ferma insieme a lui. Falso se sono troppe.
bool odrun_attach(odrun_image *image, odrun_image *library);
/// Vero se l'indirizzo sta dentro all'immagine; `base` riceve il suo inizio.
bool odrun_contains(const odrun_image *image, const void *address, void **base);

/// Come si chiama la funzione del programma in corso che sta a quell'indirizzo. Falso se non è sua.
bool odrun_name(const void *address, char *name, size_t size);

/// Ferma appena possibile i programmi in corso, se il valore non è zero.
extern volatile int odrun_stop;
/// Se c'è, si chiama quando del codice si ferma su un thread che nessuno ha protetto con `odrun_protect`. Con vero, quel thread resta fermo per sempre.
extern bool (*volatile odrun_fallback)(int status, const char *message);

/// Al posto delle funzioni che aspettano per sempre che lavorino gli altri thread, come `dispatch_main`.
_Noreturn void odrun_wait(void);
/// Vero se un altro thread del programma lo ha già fermato, e perché.
bool odrun_pending(odrun_result *result);
/// Da chiamare quando un programma è finito: ferma i thread che ha lasciato e si prepara al prossimo. Falso se qualcuno non si è fermato.
bool odrun_finish(void);
/// Un indirizzo per una funzione che qui non c'è: chi la usa si ferma, e il messaggio dice quale.
void *odrun_missing(const char *name);

/// Con che cosa un programma ne avvia altri. `spawnp` e le sue azioni hanno la forma di quelle del sistema.
typedef struct {
    int (*actions_init)(void **actions);
    int (*actions_destroy)(void **actions);
    int (*actions_dup2)(void **actions, int from, int to);
    int (*actions_close)(void **actions, int file);
    int (*actions_chdir)(void **actions, const char *path);
    int (*spawnp)(int *pid, const char *program, void *const *actions, const void *attributes, char *const *arguments, char *const *environment);
    int (*waitpid)(int pid, int *status, int options);
    int (*wait4)(int pid, int *status, int options, void *usage);
    int (*execvp)(const char *program, char *const *arguments);
} odrun_starters;
/// NULL: i programmi non ne possono avviare.
void odrun_set_starters(const odrun_starters *starters);
/// `fork` e ciò che un programma chiama tra quella e `exec`, scritto come nel file (`_fork`), oppure NULL. La copia non esiste davvero:
/// lo stesso thread fa prima la sua parte, e quando avvia l'altro programma torna a `fork` con il suo numero e la memoria di allora.
void *odrun_fork_function(const char *name);

/// Da qui in poi il programma in corso ha ingresso, uscite e variabili d'ambiente suoi, uguali a quelli di adesso: restano gli stessi anche mentre
/// ne lavora un altro, avviato da lui, che per il resto dell'app li cambia.
void odrun_begin_own(void);
/// Da chiamare appena finisce: chi legge la sua uscita aspetta che si chiuda anche questa copia.
void odrun_end_own(void);
/// Scrive tra i suoi errori.
void odrun_say(const char *text);
/// Le funzioni del sistema che usano ciò che è suo, scritte come nel file (`_getenv`), oppure NULL. Non per le macro, che lavorano per un compilatore.
void *odrun_own_function(const char *name);

/// Come `dlsym`, ma per le funzioni del sistema dà sempre le sue, anche a una libreria che ne ha con lo stesso nome.
void *odrun_system_symbol(void *library, const char *name);

// MARK: Registro

/// Da qui in poi, se l'app si chiude per un errore, dove è successo finisce in questo file, che si svuota. NULL: basta così.
bool odrun_report_to(const char *path);
/// Aggiunge una riga al registro, subito: se l'app si chiude resta.
void odrun_note(const char *text);
/// Come comincia la riga di un errore che ha chiuso l'app.
#define ODRUN_CRASHED "ARRESTO:"
void odrun_record(int number, siginfo_t *info, void *context);
/// Dà al thread che chiama una seconda pila per i segnali: senza, chi esaurisce la sua chiude l'app e nel registro non resta niente.
void odrun_guard_thread(void);

/// Istruzioni eseguite dal thread, per le prove.
uint64_t odrun_count(void);
/// Quante volte qualcuno è entrato nel codice in un modo che un iPhone non perdona, per le prove: deve restare fermo.
uint64_t odrun_risky(void);
/// Chi è stato l'ultimo.
const void *odrun_risky_caller(void);
#endif
