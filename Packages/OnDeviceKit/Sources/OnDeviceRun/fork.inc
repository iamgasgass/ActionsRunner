// `fork`: due programmi uguali che proseguono, uno con 0 e l'altro con il numero del primo. Qui il thread è uno solo e fa le due parti una
// dopo l'altra: prima la copia, che di solito prepara i file e chiama `exec`, poi chi l'ha chiesta. Ciò che la copia fa ai file, alla cartella
// e alla memoria non deve vedersi: le prime due cose si segnano e basta, la terza si rimette com'era.

#include <fcntl.h>
#include <stdarg.h>
#include <sys/uio.h>
#include <sys/wait.h>

void *odrun_save_globals(void);
void odrun_restore_globals(void *saved, bool applies);

#ifdef __APPLE__
extern char ***_NSGetEnviron(void);
#define ENVIRONMENT (*_NSGetEnviron())
#else
extern char **environ;
#define ENVIRONMENT environ
#endif

#include "own.inc"

enum { MAX_STEPS = 64 };

struct Fork {
    CPU *cpu;
    CPU saved;
    uint8_t *stack;
    size_t size;
    void *globals;
    /// Quello di chi l'ha chiesta, e dove rimetterlo.
    char **environment, ***place;
    sigset_t signals;
    int error;
    /// Ciò che la copia ha fatto ai file, in ordine: da -1 significa che lo ha chiuso.
    struct { int from, to; } steps[MAX_STEPS];
    int count;
    char *folder;
    /// Il numero che `fork` darà a chi l'ha chiamata, quando la copia ha finito.
    int number;
    bool is_over;
};

static odrun_starters starters;
static _Atomic bool has_starters;

void odrun_set_starters(const odrun_starters *new) {
    atomic_store(&has_starters, false);
    if (new) { starters = *new; atomic_store(&has_starters, true); }
}

static Fork *current_fork(void) { Thread *thread = pthread_getspecific(thread_key); return thread ? thread->fork : NULL; }

static void forget_fork(Thread *thread) {
    Fork *fork = thread->fork;
    if (!fork) return;
    thread->fork = NULL;
    *fork->place = fork->environment;
    odrun_restore_globals(fork->globals, false);
    free(fork->stack); free(fork->folder); free(fork);
}

static int start_fork(char ***place) {
    Thread *thread = pthread_getspecific(thread_key);
    CPU *c = thread ? thread->current : NULL;
    if (!c || thread->fork || !atomic_load(&has_starters) || c->floor < c->x[SP] || c->floor - c->x[SP] > 64 << 20) { errno = ENOSYS; return -1; }
    Fork *fork = calloc(1, sizeof *fork);
    if (!fork) return -1;
    fork->size = c->floor - c->x[SP];
    fork->stack = malloc(fork->size + 1);
    if (!fork->stack) { free(fork); return -1; }
    fork->cpu = c; fork->saved = *c; fork->error = errno; fork->place = place; fork->environment = *place;
    memcpy(fork->stack, (void *)c->x[SP], fork->size);
    pthread_sigmask(SIG_SETMASK, NULL, &fork->signals);
    // Gli altri thread possono cambiare le variabili nel frattempo: rimetterle com'erano cancellerebbe il loro lavoro.
    if (atomic_load(&running) == 1) fork->globals = odrun_save_globals();
    thread->fork = fork;
    return 0;
}

/// Una macro usa ciò che ha il compilatore; un programma ha il suo.
static int run_fork(void) { return start_fork(&ENVIRONMENT); }
static int own_fork(void) { return start_fork(own_place_of_environment()); }

/// Dopo ogni funzione vera chiamata dalla copia. Quando ha finito, tutto torna al momento di `fork`: restituisce da dove proseguire.
static uint64_t rewind_fork(CPU *c) {
    Thread *thread = c->thread;
    Fork *fork = thread->fork;
    if (!fork->is_over) return 0;
    int number = fork->number, error = fork->error;
    odrun_restore_globals(fork->globals, atomic_load(&running) == 1);
    fork->globals = NULL;
    memcpy((void *)fork->saved.x[SP], fork->stack, fork->size);
    uint64_t count = c->count;
    *c = fork->saved;
    c->count = count;
    c->x[0] = (uint64_t)(uint32_t)number;
    pthread_sigmask(SIG_SETMASK, &fork->signals, NULL);
    forget_fork(thread);
    errno = error;
    return c->x[30];
}

static void finish_fork(Fork *fork, int number) {
    Thread *thread = pthread_getspecific(thread_key);
    if (thread->current != fork->cpu) stop(ODRUN_TRAPPED, 0, "ha avviato un altro programma in un modo che qui non si può imitare");
    fork->number = number;
    fork->is_over = true;
}

// Le copie finite senza avviare niente, per chi poi le aspetta.
static struct { int number, status; } ended[64];
static int last_ended = 1 << 30;
static pthread_mutex_t ended_lock = PTHREAD_MUTEX_INITIALIZER;

static void end_fork(Fork *fork, int status) {
    pthread_mutex_lock(&ended_lock);
    int number = ++last_ended;
    ended[number % 64].number = number;
    ended[number % 64].status = status;
    pthread_mutex_unlock(&ended_lock);
    finish_fork(fork, number);
}
static bool take_ended(int number, int *status) {
    bool found = false;
    if (number <= 1 << 30) return false;
    pthread_mutex_lock(&ended_lock);
    if (ended[number % 64].number == number) { found = true; ended[number % 64].number = 0; if (status) *status = ended[number % 64].status; }
    pthread_mutex_unlock(&ended_lock);
    return found;
}
static int run_waitpid(int number, int *status, int options) { return take_ended(number, status) ? number : starters.waitpid(number, status, options); }
static int run_wait4(int number, int *status, int options, void *usage) {
    if (!take_ended(number, status)) return starters.wait4(number, status, options, usage);
    if (usage) memset(usage, 0, 144);
    return number;
}
static void run_exit(int code) { Fork *fork = current_fork(); if (fork) end_fork(fork, (code & 255) << 8); else odrun_exit(code); }
static void run_abort(void) { Fork *fork = current_fork(); if (fork) end_fork(fork, SIGABRT); else odrun_trap("si è fermato da solo"); }

// Le funzioni sui file: la copia vede i suoi, che però sono di tutta l'app.

/// Il file vero che la copia chiama `file`, oppure -1 se lo ha chiuso.
static int real_file(const Fork *fork, int file) {
    for (int i = fork->count - 1; i >= 0; i--) if (fork->steps[i].to == file) return fork->steps[i].from;
    return file;
}
static int add_step(Fork *fork, int from, int to) {
    if (fork->count == MAX_STEPS) { errno = EMFILE; return -1; }
    fork->steps[fork->count].from = from;
    fork->steps[fork->count++].to = to;
    return 0;
}
static int run_dup2(int from, int to) {
    Fork *fork = current_fork();
    if (!fork) return dup2(from, to);
    int real = real_file(fork, from);
    if (real < 0) { errno = EBADF; return -1; }
    return add_step(fork, real, to) ? -1 : to;
}
static int run_close(int file) {
    Fork *fork = current_fork();
    if (fork) return add_step(fork, -1, file);
    // Le uscite servono anche al programma che viene dopo.
    return file > 2 ? close(file) : 0;
}
static int run_fcntl(int file, int command, ...) {
    va_list list;
    va_start(list, command);
    void *value = va_arg(list, void *);
    va_end(list);
    Fork *fork = current_fork();
    if (!fork) return fcntl(file, command, value);
    // Se un file passa al programma da avviare qui non conta: riceve solo ingresso e uscite.
    return command == F_SETFD ? 0 : fcntl(real_file(fork, file), command, value);
}
static ssize_t run_write(int file, const void *bytes, size_t count) { Fork *fork = current_fork(); return write(fork ? real_file(fork, file) : file, bytes, count); }
static int run_chdir(const char *path) {
    Fork *fork = current_fork();
    if (!fork) return chdir(path);
    char *folder = NULL;
    if (path[0] == '/' || !fork->folder) folder = strdup(path); else if (asprintf(&folder, "%s/%s", fork->folder, path) < 0) folder = NULL;
    if (!folder || access(folder, X_OK)) { free(folder); return -1; }
    free(fork->folder);
    fork->folder = folder;
    return 0;
}
// Gruppi e sessioni qui non esistono.
static int run_group(void) { return 0; }

/// La copia diventa un altro programma: lo si avvia, e chi ha chiesto la copia riceve il suo numero.
static int run_execve(const char *program, char *const *arguments, char *const *environment) {
    Fork *fork = current_fork();
    if (!atomic_load(&has_starters)) { errno = ENOSYS; return -1; }
    if (!fork) { ENVIRONMENT = (char **)environment; return starters.execvp(program, arguments); }
    void *actions = NULL;
    // Quelle del sistema sono strutture opache di un puntatore; le nostre pure.
    int code = starters.actions_init(&actions), files[3];
    // Nell'ordine giusto: chi ne sposta uno su un altro non deve leggere quello appena cambiato.
    for (int i = 0; i < 3; i++) files[i] = real_file(fork, i);
    bool done[3] = {files[0] == 0, files[1] == 1, files[2] == 2};
    for (int round = 0; round < 3 && !code; round++)
        for (int i = 0; i < 3 && !code; i++) {
            bool is_needed = false;
            for (int other = 0; other < 3; other++) is_needed |= other != i && !done[other] && files[other] == i;
            if (done[i] || is_needed) continue;
            code = files[i] < 0 ? starters.actions_close(&actions, i) : starters.actions_dup2(&actions, files[i], i);
            done[i] = true;
        }
    // Due scambiati tra loro: si passa da una copia.
    int extra[3] = {-1, -1, -1};
    for (int i = 0; i < 3 && !code; i++) if (!done[i]) { extra[i] = dup(fork->place == &own_environment ? own_file(files[i]) : files[i]); if (extra[i] < 0) code = errno; }
    for (int i = 0; i < 3 && !code; i++) if (!done[i]) code = starters.actions_dup2(&actions, extra[i], i);
    if (!code && fork->folder) code = starters.actions_chdir(&actions, fork->folder);
    int number = 0;
    if (!code) code = starters.spawnp(&number, program, &actions, NULL, arguments, environment);
    starters.actions_destroy(&actions);
    for (int i = 0; i < 3; i++) if (extra[i] >= 0) close(extra[i]);
    if (code) { errno = code; return -1; }
    finish_fork(fork, number);
    return 0;
}
static int run_execvp(const char *program, char *const *arguments) { return current_fork() ? run_execve(program, arguments, ENVIRONMENT) : starters.execvp(program, arguments); }

// Le stesse, per un programma: ingresso, uscite e variabili sono i suoi anche mentre ne lavora un altro.

static int own_real(int file) { Fork *fork = current_fork(); return own_file(fork ? real_file(fork, file) : file); }
static ssize_t own_write(int file, const void *bytes, size_t count) { return write(own_real(file), bytes, count); }
static ssize_t own_writev(int file, const struct iovec *parts, int count) { return writev(own_real(file), parts, count); }
static ssize_t own_read(int file, void *bytes, size_t count) { return read(own_real(file), bytes, count); }
static ssize_t own_readv(int file, const struct iovec *parts, int count) { return readv(own_real(file), parts, count); }
static int own_dup(int file) { return dup(own_real(file)); }
static int own_dup2(int from, int to) {
    if (current_fork()) return run_dup2(from, to);
    if (from == to) return run_dup2(from, to);
    int result = dup2(own_file(from), to);
    // Da qui in poi la sua uscita è un'altra. Per chi scrive con le funzioni del sistema vale quella dell'app, appena cambiata.
    if (result >= 0 && to >= 0 && to < 3 && atomic_load(&own_files[to]) >= 0) dup2(to, atomic_load(&own_files[to]));
    return result;
}
static int own_fcntl(int file, int command, ...) {
    va_list list;
    va_start(list, command);
    void *value = va_arg(list, void *);
    va_end(list);
    return current_fork() && command == F_SETFD ? 0 : fcntl(own_real(file), command, value);
}
static int own_execvp(const char *program, char *const *arguments) {
    char **mine = *own_place_of_environment();
    if (current_fork()) return run_execve(program, arguments, mine);
    // Chi lo avvia ne fa subito una copia.
    ENVIRONMENT = mine;
    return starters.execvp(program, arguments);
}

void *odrun_own_function(const char *name) {
    static const struct { const char *name; void *function; } all[] = {
        {"_getenv", own_getenv}, {"_setenv", own_setenv}, {"_unsetenv", own_unsetenv}, {"_putenv", own_putenv}, {"__NSGetEnviron", own_place_of_environment},
        {"_write", own_write}, {"_writev", own_writev}, {"_read", own_read}, {"_readv", own_readv}, {"_dup", own_dup}, {"_dup2", own_dup2}, {"_fcntl", own_fcntl}, {"_environ", &own_environment},
    }, starting[] = {{"_fork", own_fork}, {"_vfork", own_fork}, {"_execvp", own_execvp}, {"_execv", own_execvp}};
    for (size_t i = 0; i < sizeof all / sizeof *all; i++) if (!strcmp(all[i].name, name)) return all[i].function;
    for (size_t i = 0; atomic_load(&has_starters) && i < sizeof starting / sizeof *starting; i++) if (!strcmp(starting[i].name, name)) return starting[i].function;
    return NULL;
}

void *odrun_fork_function(const char *name) {
    static const struct { const char *name; void *function; } all[] = {
        {"_fork", run_fork}, {"_vfork", run_fork}, {"_execve", run_execve}, {"_execvp", run_execvp}, {"_execv", run_execvp}, {"_waitpid", run_waitpid}, {"_wait4", run_wait4},
        {"_exit", run_exit}, {"__exit", run_exit}, {"__Exit", run_exit}, {"_abort", run_abort}, {"_dup2", run_dup2}, {"_close", run_close}, {"_close$NOCANCEL", run_close},
        {"_fcntl", run_fcntl}, {"_write", run_write}, {"_chdir", run_chdir}, {"_setpgid", run_group}, {"_setsid", run_group},
    };
    for (size_t i = 0; i < sizeof all / sizeof *all; i++) if (!strcmp(all[i].name, name)) return all[i].function;
    return NULL;
}
