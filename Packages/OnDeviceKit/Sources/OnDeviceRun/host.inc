// Il collegamento con il resto dell'app: chi chiama il codice, dove gira e come si ferma.

static void release_thread(void *value) {
    Thread *thread = value;
    thread->current = NULL;
    thread->root = NULL;
    thread->low = thread->high = 0;
    // La pila torna vuota, tranne la cima dove sta questo stato.
    madvise(thread->stack, SIDE_STACK - (64 << 10), MADV_FREE);
#ifndef __APPLE__
    odrun_thread = NULL;
#endif
    atomic_store(&thread->is_used, 0);
}

static Thread *this_thread(void) {
    Thread *thread = pthread_getspecific(thread_key);
    if (thread) return thread;
    for (thread = atomic_load(&odrun_threads); thread; thread = thread->next) {
        int expected = 0;
        if (atomic_compare_exchange_strong(&thread->is_used, &expected, 1)) break;
    }
    if (!thread) {
        // Le pagine si occupano solo quando servono. Lo stato del thread sta in cima alla sua pila.
        uint8_t *stack = mmap(NULL, SIDE_STACK, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        if (stack == MAP_FAILED) return NULL;
        thread = (Thread *)(stack + SIDE_STACK - 256);
        thread->stack = stack;
        thread->is_used = 1;
        thread->next = atomic_load(&odrun_threads);
        while (!atomic_compare_exchange_weak(&odrun_threads, &thread->next, thread)) {}
    }
    thread->current = NULL; thread->root = NULL; thread->count = 0; thread->landing = 0; thread->fault = 0; thread->fork = NULL;
#ifdef __APPLE__
    thread->high = (uint64_t)pthread_get_stackaddr_np(pthread_self());
    thread->low = thread->high - pthread_get_stacksize_np(pthread_self());
#endif
    pthread_setspecific(thread_key, thread);
#ifndef __APPLE__
    odrun_thread = thread;
#endif
    return thread;
}

#ifdef __APPLE__
#define REGISTER(u, r) (u)->uc_mcontext->__ss.__x[r]
#define REGISTER_FP(u) (u)->uc_mcontext->__ss.__fp
#define REGISTER_LR(u) (u)->uc_mcontext->__ss.__lr
#define REGISTER_SP(u) (u)->uc_mcontext->__ss.__sp
#define REGISTER_PC(u) (u)->uc_mcontext->__ss.__pc
#else
#define REGISTER(u, r) (u)->uc_mcontext.regs[r]
#define REGISTER_FP(u) (u)->uc_mcontext.regs[29]
#define REGISTER_LR(u) (u)->uc_mcontext.regs[30]
#define REGISTER_SP(u) (u)->uc_mcontext.sp
#define REGISTER_PC(u) (u)->uc_mcontext.pc
#endif

static void copy_vectors(CPU *c, ucontext_t *u) {
#ifdef __APPLE__
    memcpy(c->v, u->uc_mcontext->__ns.__v, sizeof c->v);
#else
    struct _aarch64_ctx *head = (struct _aarch64_ctx *)u->uc_mcontext.__reserved;
    while (head->magic && head->magic != FPSIMD_MAGIC) head = (struct _aarch64_ctx *)((char *)head + head->size);
    if (head->magic) memcpy(c->v, ((struct fpsimd_context *)head)->vregs, sizeof c->v);
#endif
}

static void read_registers(CPU *c, ucontext_t *u) {
    for (int i = 0; i < 29; i++) c->x[i] = REGISTER(u, i);
    c->x[29] = REGISTER_FP(u); c->x[30] = REGISTER_LR(u); c->x[ZERO] = 0; c->x[SP] = REGISTER_SP(u);
    copy_vectors(c, u);
}

/// Quando il segnale finisce, il thread riparte dall'esecutore, sulla sua pila.
static void enter(CPU *c, ucontext_t *u) {
    REGISTER(u, 0) = (uint64_t)c;
    REGISTER_SP(u) = (uint64_t)c & ~(uint64_t)15;
    REGISTER_PC(u) = (uint64_t)odrun_enter;
}

/// Dove si è fermato: la funzione del sistema, se era lì, e quella del programma che l'ha chiamata.
static _Noreturn void stop_here(const char *why) {
    char text[256];
    Thread *thread = pthread_getspecific(thread_key);
    CPU *c = thread ? thread->current : NULL;
    snprintf(text, sizeof text, "%s", why);
    if (c) {
        Dl_info place, own;
        bool is_system = thread->fault && dladdr((void *)thread->fault, &place) && dladdr((void *)odrun_enter, &own) && place.dli_fbase != own.dli_fbase;
        if (is_system && place.dli_sname) snprintf(text + strlen(text), sizeof text - strlen(text), ", in %.80s", place.dli_sname);
        add_place(text, sizeof text, c->x[30] - 4, is_system ? ", chiamata da " : ", dopo ");
        thread->fault = 0;
    }
    stop(ODRUN_TRAPPED, 0, text);
}
static _Noreturn void bad_access(void) { stop_here("il programma ha letto o scritto dove non poteva"); }
static _Noreturn void unavailable(uint64_t address) {
    char text[256];
    snprintf(text, sizeof text, "usa %s, che su questo dispositivo non c'è", missing_names[(address - (uint64_t)missing) / MISSING_STEP]);
    stop(ODRUN_TRAPPED, 0, text);
}
static bool is_missing(uint64_t address) { return missing && address - (uint64_t)missing < (uint64_t)missing_count * MISSING_STEP; }

static void install(void);
static void forget_fork(Thread *thread);

/// Non è allineato apposta: su iOS chi salta dove non c'è codice firmato chiude l'app senza un segnale, ma a un indirizzo così il segnale arriva.
void *odrun_missing(const char *name) {
    install();
    void *result = NULL;
    pthread_mutex_lock(&code_lock);
    if (!missing) { missing = mmap(NULL, MISSING_SIZE, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0); if (missing == MAP_FAILED) missing = NULL; }
    int at = 0;
    while (at < missing_count && strcmp(missing_names[at], name)) at++;
    if (missing && at < MISSING_SIZE / MISSING_STEP) { if (at == missing_count) missing_names[missing_count++] = strdup(name); result = missing + at * MISSING_STEP + 2; }
    pthread_mutex_unlock(&code_lock);
    return result;
}

static _Noreturn void trapped(void) { stop_here("il programma si è fermato con un errore"); }
static _Atomic uint64_t risky;
static volatile uint64_t risky_from;
uint64_t odrun_risky(void) { return atomic_load(&risky); }
const void *odrun_risky_caller(void) { return (const void *)risky_from; }
static struct sigaction old[NSIG];
static const int signals[] = {SIGSEGV, SIGBUS, SIGTRAP, SIGILL};

/// Il pezzo di un `Task` di Swift, che il sistema esegue su un thread qualunque dei suoi (quello principale, per esempio), torna solo dopo aver
/// sospeso il suo task: se non lo fa, per quel thread il task resta quello in corso, e il primo che lo usa trova memoria di un altro. Un
/// programma che finisce lì in mezzo va quindi sospeso, per sempre, come farebbe `withUnsafeContinuation`.
/// - caller: chi aspetta che il pezzo finisca.
static void suspend_task(uint64_t caller) {
    static void *(*current)(void), *(*suspend)(void *, size_t);
    if (!current) { suspend = (void *(*)(void *, size_t))dlsym(RTLD_DEFAULT, "swift_continuation_init"); current = (void *(*)(void))dlsym(RTLD_DEFAULT, "swift_task_getCurrent"); }
    Dl_info theirs, owner;
    // Una funzione normale chiamata da un compilatore dell'app, dentro a un task dell'app, non c'entra.
    if (!current || !suspend || !dladdr((void *)caller, &theirs) || !dladdr((void *)suspend, &owner) || theirs.dli_fbase != owner.dli_fbase || !current()) return;
    // Il task lo ricorda finché esiste, cioè sempre. 4: si considera già sospeso, senza chiamare `swift_continuation_await`.
    void *context = calloc(1, 512);
    if (context) suspend(context, 4);
}

/// Al posto del codice di un programma già finito.
static uint64_t retired(void) { suspend_task((uint64_t)__builtin_return_address(0)); return 0; }

/// LLVM, che ha un gestore suo, rimette a posto quello di prima e aspetta che l'errore si ripeta: se il precedente è il nostro, i due si
/// rimandano lo stesso errore per sempre, e l'app resta ferma invece di chiudersi.
static bool is_bouncing(uint64_t pc, uint64_t sp, const void *address) {
    static _Atomic uint64_t last;
    static _Atomic int times;
    uint64_t now = pc ^ sp << 17 ^ sp >> 47 ^ (uint64_t)(uintptr_t)address << 29 ^ (uint64_t)(uintptr_t)address >> 35 ^ (uint64_t)(uintptr_t)pthread_self() << 7;
    if (atomic_exchange(&last, now) != now) { atomic_store(&times, 0); return false; }
    return atomic_fetch_add(&times, 1) >= 8;
}

/// Chi salta al codice da leggere finisce qui, e la chiamata prosegue nell'esecutore: al suo posto ci sono istruzioni non valide dell'app
/// (`odrun_cover`), oppure l'indirizzo non è allineato (`callable`), oppure la pagina non è eseguibile (dove il sistema lo segnala).
static void on_fault(int number, siginfo_t *info, void *context) {
    ucontext_t *u = context;
    uint64_t pc = REGISTER_PC(u);
    int saved = errno;
    const Code *code = find(pc);
    if (code) {
        // Su iPhone qui non si arriverebbe: l'app sarebbe già chiusa.
        if (number != SIGILL && !(pc & 3)) { atomic_fetch_add(&risky, 1); risky_from = REGISTER_LR(u); }
        pc &= ~(uint64_t)3;
        // Un thread nato quando il programma era già finito.
        if (code->is_retired) { REGISTER_PC(u) = (uint64_t)retired; errno = saved; return; }
        Thread *thread = this_thread();
        if (!thread) _exit(70);
        uint64_t sp = REGISTER_SP(u);
        if (thread->current && (pc == thread->landing || pc == REGISTER_LR(u)) && sp >= thread->current->x[SP]) {
            // Un'eccezione è arrivata a chi la gestisce: si riparte da lì, e le chiamate più interne non esistono più.
            CPU *c = thread->current;
            while (c->previous && sp >= c->floor) c = c->previous;
            thread->landing = 0;
            read_registers(c, u);
            put_in(c, code, pc);
            c->watchedSize = 0;
            thread->current = c;
            enter(c, u);
            errno = saved;
            return;
        }
        // Ne ha gestita una il sistema, che ora chiama altro codice: lo stato di chi l'aveva lanciata non serve più.
        while (thread->current && sp > thread->current->x[SP] && sp < thread->high) {
            CPU *gone = thread->current;
            if (!gone->previous) leave_program(thread);
            thread->current = gone->previous;
        }
        uint64_t top = thread->current ? thread->current->host : (uint64_t)thread;
        if (top < (uint64_t)thread->stack + (64 << 10)) { REGISTER_SP(u) = (uint64_t)thread & ~(uint64_t)15; REGISTER_PC(u) = (uint64_t)bad_access; errno = saved; return; }
        CPU *c = (CPU *)((top - sizeof(CPU) - 64) & ~(uint64_t)63);
        read_registers(c, u);
        put_in(c, code, pc);
        c->back = REGISTER_LR(u); c->floor = REGISTER_SP(u);
        c->previous = thread->current; c->thread = thread;
        if (!c->previous) {
            for (int i = 0; i < 12; i++) c->kept[i] = c->x[19 + i];
            c->kept[12] = c->x[SP];
            for (int i = 0; i < 8; i++) c->kept[13 + i] = (uint64_t)c->v[8 + i];
            thread->generation = atomic_load(&generation);
            atomic_fetch_add(&running, 1);
        }
        c->watchedSize = 0; c->N = c->Z = c->C = c->V = 0; c->host = (uint64_t)c;
        thread->current = c;
        enter(c, u);
        errno = saved;
        return;
    }
    // Un errore del programma, non dell'app: suo o di una funzione che ha chiamato.
    Thread *thread = pthread_getspecific(thread_key);
    if (thread && (thread->current || thread->root)) {
        uint64_t address = is_missing(pc) ? pc : is_missing((uint64_t)info->si_addr) ? (uint64_t)info->si_addr : 0;
        REGISTER_SP(u) &= ~(uint64_t)15;
        if (address) { REGISTER(u, 0) = address; REGISTER_PC(u) = (uint64_t)unavailable; errno = saved; return; }
    }
    if (thread && thread->current) { thread->fault = pc; REGISTER_PC(u) = (uint64_t)(number == SIGSEGV || number == SIGBUS ? bad_access : trapped); errno = saved; return; }
    if (is_bouncing(pc, REGISTER_SP(u), info->si_addr)) { signal(number, SIG_DFL); return; }
    odrun_record(number, info, context);
    struct sigaction *next = &old[number];
    if (next->sa_flags & SA_SIGINFO) { next->sa_sigaction(number, info, context); return; }
    if (next->sa_handler != SIG_DFL && next->sa_handler != SIG_IGN) { next->sa_handler(number); return; }
    // Senza nessun altro che lo gestisca, l'errore si ripete e chiude l'app come farebbe da solo.
    sigaction(number, next, NULL);
}

// MARK: Eccezioni

/// Le tabelle con cui si risalgono le chiamate del codice letto.
static struct { _Atomic uintptr_t start; uintptr_t end; odrun_unwinding tables; } unwindings[MAX_CODES];

bool odrun_add_unwinding(const void *start, size_t size, odrun_unwinding tables) {
    bool done = false;
    pthread_mutex_lock(&code_lock);
    for (int i = 0; i < MAX_CODES && !done; i++) {
        if (atomic_load(&unwindings[i].start)) continue;
        unwindings[i].end = (uintptr_t)start + size;
        unwindings[i].tables = tables;
        atomic_store(&unwindings[i].start, (uintptr_t)start);
        done = true;
    }
    pthread_mutex_unlock(&code_lock);
    return done;
}

void odrun_remove_unwinding(const void *start) {
    for (int i = 0; i < MAX_CODES; i++) if (atomic_load(&unwindings[i].start) == (uintptr_t)start) atomic_store(&unwindings[i].start, 0);
}

#ifdef __APPLE__
/// Il sistema chiede a chi appartiene un indirizzo che non conosce. Quando è il punto da cui ripartire, e non quello di una chiamata
/// (che si cerca un byte prima), si ricorda. Può essere disallineato: vedi `mark_landings`.
static int find_unwinding(uintptr_t address, odrun_unwinding *tables) {
    for (int i = 0; i < MAX_CODES; i++) {
        uintptr_t start = atomic_load(&unwindings[i].start);
        if (!start || address < start || address >= unwindings[i].end) continue;
        *tables = unwindings[i].tables;
        Thread *thread = pthread_getspecific(thread_key);
        if (thread && !(address & 1)) thread->landing = address & ~(uintptr_t)3;
        return 1;
    }
    return 0;
}

static void (*old_terminate)(void);
/// Un'eccezione che nessuno gestisce chiude il programma, non l'app.
static void on_terminate(void) {
    Thread *thread = pthread_getspecific(thread_key);
    if (thread && thread->current) stop(ODRUN_TRAPPED, 0, "si è fermato per un'eccezione che non ha gestito");
    if (old_terminate) old_terminate();
    abort();
}
#endif

static void prepare(void) {
    if (pthread_key_create(&thread_key, release_thread)) return;
#ifdef __APPLE__
    // Dove finiscono i valori di questa chiave: si mette un numero riconoscibile e si cerca.
    uint64_t magic = 0x6F6472756E736C74, *base;
    __asm__("mrs %0, tpidrro_el0" : "=r"(base));
    base = (uint64_t *)((uint64_t)base & ~(uint64_t)7);
    pthread_setspecific(thread_key, (void *)magic);
    for (odrun_slot = 0; odrun_slot < 768 && base[odrun_slot] != magic; odrun_slot++) {}
    pthread_setspecific(thread_key, NULL);
    if (odrun_slot == 768 || base[odrun_slot] != 0) return;
    int (*add)(int (*)(uintptr_t, odrun_unwinding *)) = dlsym(RTLD_DEFAULT, "__unw_add_find_dynamic_unwind_sections");
    has_exceptions = add && !add(find_unwinding);
    void (*(*set)(void (*)(void)))(void) = dlsym(RTLD_DEFAULT, "_ZSt13set_terminatePFvvE");
    if (set) old_terminate = set(on_terminate);
#endif
    is_ready = true;
}

/// Qualcun altro può aver cambiato chi gestisce questi errori dopo di noi.
static void install(void) {
    pthread_once(&once, prepare);
    if (!is_ready) return;
    for (int i = 0; i < 4; i++) {
        struct sigaction now, action = {0};
        if (sigaction(signals[i], NULL, &now) || now.sa_sigaction == on_fault) continue;
        // La pila a parte ce l'ha solo chi l'ha chiesta con `odrun_guard_thread`. Agli altri basta la loro: il segnale arriva prima che la funzione cominci.
        action.sa_sigaction = on_fault; action.sa_flags = SA_SIGINFO | SA_NODEFER | SA_ONSTACK; sigemptyset(&action.sa_mask);
        old[signals[i]] = now;
        sigaction(signals[i], &action, NULL);
    }
}

bool odrun_has_exceptions(void) { install(); return has_exceptions; }
bool odrun_is_available(void) { install(); return is_ready; }

bool odrun_add_code(const void *code, size_t size, const void *copy, const uint8_t *starts) {
    install();
    size_t bytes = (size / 4 + 1) * sizeof(Op);
    if (!is_ready || (uintptr_t)code & 3) return false;
    // Una voce per istruzione, riempita la prima volta che si esegue.
    Op *ops = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (ops == MAP_FAILED) return false;
    pthread_mutex_lock(&code_lock);
    int count = atomic_load(&code_count), at = 0;
    while (at < count && codes[at].ops) at++;
    bool fits = at < MAX_CODES;
    if (fits) {
        codes[at].ops = ops;
        codes[at].is_retired = false;
        codes[at].shift = copy ? (const uint8_t *)copy - (const uint8_t *)code : 0;
        codes[at].starts = starts;
        codes[at].start = (uintptr_t)code;
        atomic_thread_fence(memory_order_release);
        codes[at].end = (uintptr_t)code + size / 4 * 4;
        if (at == count) atomic_store_explicit(&code_count, count + 1, memory_order_release);
    }
    pthread_mutex_unlock(&code_lock);
    if (!fits) munmap(ops, bytes);
    return fits;
}

void odrun_retire_code(const void *code, bool is_retired) {
    for (int i = 0; i < atomic_load(&code_count); i++) if (codes[i].start == (uintptr_t)code) codes[i].is_retired = is_retired;
}

void odrun_remove_code(const void *code) {
    pthread_mutex_lock(&code_lock);
    for (int i = 0; i < atomic_load(&code_count); i++) {
        Code *found = &codes[i];
        if (found->start != (uintptr_t)code || !found->ops) continue;
        size_t bytes = ((found->end - found->start) / 4 + 1) * sizeof(Op);
        found->end = found->start = 0;
        munmap(found->ops, bytes);
        found->ops = NULL;
    }
    pthread_mutex_unlock(&code_lock);
}

odrun_result odrun_protect(void (*function)(void *), void *context) {
    odrun_result result = {.status = ODRUN_DONE};
    install();
    Thread *thread = is_ready ? this_thread() : NULL;
    if (!thread) { result.status = ODRUN_TRAPPED; strcpy(result.message, "l'esecutore non è disponibile"); return result; }
    Root root = {.previous = thread->root, .current = thread->current, .result = &result};
    if (!_setjmp(root.back)) { thread->root = &root; function(context); }
    thread->root = root.previous;
    if (!root.current) forget_fork(thread);
    if (thread->current && !root.current) leave_program(thread);
    thread->current = root.current;
    return result;
}

typedef struct { const void *function; uint64_t a[8], low, high; } Call;
typedef struct { uint64_t low, high; } Pair;
static void call(void *context) {
    Call *call = context;
    uint64_t *a = call->a;
    Pair pair = ((Pair (*)(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t))call->function)(a[0], a[1], a[2], a[3], a[4], a[5], a[6], a[7]);
    call->low = pair.low; call->high = pair.high;
}

odrun_result odrun_call(const void *function, const uint64_t *arguments, int count) {
    Call data = {.function = function};
    for (int i = 0; i < count && i < 8; i++) data.a[i] = arguments[i];
    odrun_result result = odrun_protect(call, &data);
    if (result.status == ODRUN_DONE) { result.x[0] = data.low; result.x[1] = data.high; }
    return result;
}

static _Noreturn void stop(int status, int code, const char *message) {
    Thread *thread = pthread_getspecific(thread_key);
    if (thread && thread->root) {
        Root *root = thread->root;
        // Fermato da un altro thread del programma: conta il suo motivo.
        if (status == ODRUN_CANCELLED && pending.status) *root->result = pending;
        else { root->result->status = status; root->result->code = code; snprintf(root->result->message, sizeof root->result->message, "%s", message); }
        _longjmp(root->back, 1);
    }
    // Una libreria usata da un compilatore dell'app, su un thread di quest'ultimo: non può continuare senza la sua risposta.
    bool (*fallback)(int, const char *) = odrun_fallback;
    if (thread && thread->current && fallback) {
        CPU *current = thread->current;
        thread->current = NULL;
        if (fallback(status, message)) { leave_program(thread); for (;;) pause(); }
        thread->current = current;
    }
    // Un thread creato dal programma, o prestato dal sistema: il motivo lo legge chi ha avviato il programma.
    bool is_old = thread && thread->current && thread->generation != atomic_load(&generation);
    pthread_mutex_lock(&code_lock);
    if (!pending.status && !is_old) { pending.code = code; snprintf(pending.message, sizeof pending.message, "%s", message); pending.status = status; atomic_store(&has_pending, 1); }
    pthread_mutex_unlock(&code_lock);
    if (!is_old) odrun_stop = 1;
    // Il thread può non essere suo: lo si restituisce, come se la funzione fosse finita.
    if (thread && thread->current) {
        CPU *outer = thread->current;
        while (outer->previous) outer = outer->previous;
        thread->current = NULL;
        leave_program(thread);
        suspend_task(outer->kept[11]);
        odrun_unwind(outer->kept);
    }
    for (;;) pause();
}

bool odrun_pending(odrun_result *result) {
    if (!atomic_load(&has_pending)) return false;
    pthread_mutex_lock(&code_lock);
    *result = pending;
    pthread_mutex_unlock(&code_lock);
    return true;
}

bool odrun_finish(void) {
    odrun_stop = 1;
    // Due secondi bastano a chi sta eseguendo; chi aspetta dentro al sistema può non accorgersene.
    for (int i = 0; i < 2000 && atomic_load(&running); i++) usleep(1000);
    bool ended = !atomic_load(&running);
    pthread_mutex_lock(&code_lock);
    memset(&pending, 0, sizeof pending);
    atomic_store(&has_pending, 0);
    pthread_mutex_unlock(&code_lock);
    atomic_fetch_add(&generation, 1);
    atomic_store(&running, 0);
    odrun_stop = 0;
    return ended;
}

_Noreturn void odrun_wait(void) {
    while (!odrun_stop) usleep(1000);
    stop(ODRUN_CANCELLED, 0, "");
}

_Noreturn void odrun_exit(int code) { stop(ODRUN_EXITED, code, ""); }
_Noreturn void odrun_trap(const char *message) { stop(ODRUN_TRAPPED, 0, message); }
uint64_t odrun_count(void) { Thread *thread = is_ready ? pthread_getspecific(thread_key) : NULL; return thread ? thread->count : 0; }
