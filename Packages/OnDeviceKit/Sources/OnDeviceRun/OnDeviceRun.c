#ifndef __APPLE__
#define _GNU_SOURCE
#endif
#include "OnDeviceRun.h"
#include <string.h>

volatile int odrun_stop = 0;
bool (*volatile odrun_fallback)(int status, const char *message);

#if defined(__aarch64__) && !defined(__arm64e__)
#include <dlfcn.h>
#include <errno.h>
#include <pthread.h>
#include <setjmp.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>
#ifdef __APPLE__
#include <sys/ucontext.h>
#else
#include <ucontext.h>
#endif
#include "templates.inc"

typedef struct CPU CPU;
typedef struct Op Op;
typedef void (*Handler)(CPU *c, const Op *op);
typedef unsigned __int128 u128;

/// Un'istruzione già letta: chi la esegue e i suoi operandi.
struct Op {
    _Atomic(Handler) run;
    uint8_t d, n, m, a;
    int32_t i;
};

typedef struct {
    uintptr_t start, end;
    Op *ops;
    int64_t shift;        // Quanto dista la copia da leggere, se al suo posto ci sono pagine dell'app. Altrimenti zero.
    const uint8_t *starts; // Un bit per istruzione: dove cominciano le funzioni a cui si salta solo con un indirizzo disallineato. Può mancare.
    bool is_retired;
} Code;

typedef struct Thread Thread;

enum { ZERO = 31, SP = 32, TRASH = 33 };

/// Lo stato di una chiamata: i registri, che `odrun_enter` e `odrun_leave` leggono in queste posizioni.
struct CPU {
    uint64_t x[34];       // 0: x31 vale sempre zero, 32 è la pila, 33 raccoglie ciò che si butta.
    uint64_t pc;          // 272
    uint64_t host;        // 280: la pila dell'esecutore mentre gira del codice vero.
    u128 v[32];           // 288
    uintptr_t start, end; // Il codice in cui si trova.
    Op *ops;
    CPU *previous;
    Thread *thread;
    uint64_t back, floor; // Dove tornare e la pila all'ingresso.
    uint64_t watched, seen[2];
    uint64_t count;
    uint8_t N, Z, C, V, watchedSize;
    const uint8_t *starts;
    uint64_t hidden;      // Quanti byte da `start` si leggono dalla copia, che sta `shift` più in là.
    int64_t shift;
    uint64_t kept[21];    // Solo nella chiamata più esterna: x19-x30, sp e d8-d15 di chi l'ha fatta, per tornarci da qualunque punto.
};
_Static_assert(offsetof(CPU, pc) == 272 && offsetof(CPU, host) == 280 && offsetof(CPU, v) == 288, "odrun_enter legge queste posizioni");
_Static_assert(offsetof(CPU, previous) == 824 && offsetof(CPU, thread) == 832, "odrun_leave legge queste posizioni");

typedef struct Fork Fork;

typedef struct Root {
    jmp_buf back;
    struct Root *previous;
    CPU *current;
    odrun_result *result;
} Root;

struct Thread {
    CPU *current;         // 0: lo legge odrun_leave.
    uint64_t low, high;   // 8, 16: la pila del thread. Le legge chi risale le chiamate per un'eccezione.
    Thread *next;         // 24: questi stati non si liberano mai, e un thread nuovo riusa quello di uno finito.
    _Atomic int is_used;
    uint64_t landing;     // Dove sta per ripartire il programma dopo un'eccezione.
    uint8_t *stack;
    Root *root;
    uint64_t count;
    int generation;       // Il programma per cui lavora.
    uint64_t fault;       // Dove è successo l'ultimo errore.
    Fork *fork;           // Il programma crede di essere la copia che ha chiesto con `fork`.
};

_Static_assert(offsetof(Thread, low) == 8 && offsetof(Thread, high) == 16 && offsetof(Thread, next) == 24, "lo legge RETURN_ADDRESS");

/// Tutti gli stati dei thread, dal più recente.
Thread *_Atomic odrun_threads __attribute__((used));

enum { MAX_CODES = 1024, SIDE_STACK = 16 << 20 };
static Code codes[MAX_CODES];
static _Atomic int code_count;
static pthread_mutex_t code_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_key_t thread_key;
static pthread_once_t once = PTHREAD_ONCE_INIT;
static bool is_ready, has_exceptions;
/// Perché il programma si è fermato, quando lo ha deciso un thread diverso da quello che lo ha avviato.
static odrun_result pending;
static _Atomic int has_pending;
/// Quanti thread stanno eseguendo del codice.
static _Atomic int running;
/// Cambia quando un programma finisce: un suo thread rimasto ad aspettare si riconosce, e si ferma appena si sveglia.
static _Atomic int generation;
static void leave_program(Thread *thread) { if (thread->generation == atomic_load(&generation)) atomic_fetch_sub(&running, 1); }
/// Un indirizzo per ogni funzione che manca: usarlo ferma il programma dicendo quale.
enum { MISSING_SIZE = 1 << 20, MISSING_STEP = 16 };
static const char *missing_names[MISSING_SIZE / MISSING_STEP];
static uint8_t *missing;
static int missing_count;
#ifdef __APPLE__
/// La posizione di `thread_key` tra i valori del thread: si legge senza toccare altri registri.
uint64_t odrun_slot __attribute__((used));
#else
_Thread_local Thread *odrun_thread __attribute__((used));
#endif

void odrun_enter(void);
void odrun_leave(CPU *c, uint64_t target);
_Noreturn void odrun_unwind(const uint64_t *kept);
__attribute__((used)) void odrun_loop(CPU *c);
static _Noreturn void stop(int status, int code, const char *message);

// MARK: Passaggio tra il codice letto e quello vero

#ifdef __APPLE__
#define THREAD_X16 " adrp x17, _odrun_slot@PAGE\n ldr x17, [x17, _odrun_slot@PAGEOFF]\n mrs x16, tpidrro_el0\n and x16, x16, #~7\n ldr x16, [x16, x17, lsl #3]\n"
#else
#define THREAD_X16 " mrs x16, tpidr_el0\n add x16, x16, #:tprel_hi12:odrun_thread\n add x16, x16, #:tprel_lo12_nc:odrun_thread\n ldr x16, [x16]\n"
#endif
// Un'eccezione di C++ (o un panic di Rust) risale le chiamate dalla funzione vera che l'ha lanciata fino a chi la gestisce, che può
// essere codice letto. Per il sistema chi ha chiamato la funzione è odrun_leave: queste istruzioni di DWARF gli dicono di proseguire da
// dove il programma credeva di averla chiamata, cioè x30 nello stato la cui pila è quella di adesso.
//   threads = *(pc + 8) + pc + 8; t = *threads; finché la pila non è di t: t = t->next; c = t->current; finché c->x[SP] non è la pila: c = c->previous; c->x[30]
#define RETURN_ADDRESS " .cfi_escape 0x16, 30, 66," \
    "0x92, 32, 8, 0x12, 0x06, 0x22, 0x06," /* bregx pc+8, dup, deref, plus, deref          [cfa t]        0 */ \
    "0x12, 0x23, 8, 0x06, 0x15, 2, 0x2c,"  /* A: dup, +8, deref, pick 2, le                 [cfa t ok]     7 */ \
    "0x15, 1, 0x23, 16, 0x06, 0x15, 3, 0x2b, 0x1a," /* pick 1, +16, deref, pick 3, gt, and  [cfa t ok]    14 */ \
    "0x28, 11, 0,"                         /* bra B                                          [cfa t]       23 */ \
    "0x23, 24, 0x06, 0x12, 0x28, 0xe6, 0xff," /* +24, deref, dup, bra A                      [cfa t]       26 */ \
    "0x2f, 30, 0, 0x12,"                   /* skip fine                                                    33 */ \
    "0x06,"                                /* B: deref                                       [cfa c]       37 */ \
    "0x12, 0x30, 0x29, 0x28, 22, 0,"       /* C: dup, lit0, eq, bra fine                     [cfa c]       38 */ \
    "0x12, 0x23, 0x80, 0x02, 0x06, 0x15, 2, 0x29," /* dup, +256, deref, pick 2, eq           [cfa c ok]    44 */ \
    "0x28, 7, 0,"                          /* bra D                                          [cfa c]       52 */ \
    "0x23, 0xb8, 0x06, 0x06, 0x2f, 0xe8, 0xff," /* +824, deref, skip C                                     55 */ \
    "0x23, 0xf0, 0x01, 0x06\n"             /* D: +240, deref                                 [cfa pc]      62; fine è la fine, 66 */
__asm__(
".text\n.p2align 2\n"
// Ci si arriva da `on_fault`, sulla pila dell'esecutore, con lo stato in x0. Alla fine torna a chi aveva chiamato, con i suoi registri.
SYMBOL(odrun_enter) ":\n mov x19, x0\n bl " SYMBOL(odrun_loop) "\n mov x16, x19\n"
" ldp q0, q1, [x16, #288]\n ldp q2, q3, [x16, #320]\n ldp q4, q5, [x16, #352]\n ldp q6, q7, [x16, #384]\n ldp q8, q9, [x16, #416]\n ldp q10, q11, [x16, #448]\n ldp q12, q13, [x16, #480]\n ldp q14, q15, [x16, #512]\n"
" ldp x0, x1, [x16]\n ldp x2, x3, [x16, #16]\n ldp x4, x5, [x16, #32]\n ldp x6, x7, [x16, #48]\n ldp x8, x9, [x16, #64]\n ldp x10, x11, [x16, #80]\n ldp x12, x13, [x16, #96]\n ldp x14, x15, [x16, #112]\n"
" ldp x19, x20, [x16, #152]\n ldp x21, x22, [x16, #168]\n ldp x23, x24, [x16, #184]\n ldp x25, x26, [x16, #200]\n ldp x27, x28, [x16, #216]\n ldp x29, x30, [x16, #232]\n"
" ldr x17, [x16, #256]\n mov sp, x17\n ldr x17, [x16, #272]\n br x17\n"
// Chiama del codice vero con i registri di `c`, e quando torna li rilegge. x16 e x17 sono gli unici che una chiamata può sporcare.
// Torna a chi aveva fatto la chiamata più esterna, come se fosse finita.
SYMBOL(odrun_unwind) ":\n ldp x19, x20, [x0]\n ldp x21, x22, [x0, #16]\n ldp x23, x24, [x0, #32]\n ldp x25, x26, [x0, #48]\n ldp x27, x28, [x0, #64]\n ldp x29, x30, [x0, #80]\n ldr x17, [x0, #96]\n"
" ldp d8, d9, [x0, #104]\n ldp d10, d11, [x0, #120]\n ldp d12, d13, [x0, #136]\n ldp d14, d15, [x0, #152]\n mov sp, x17\n mov x0, #0\n ret\n"
".globl " SYMBOL(odrun_leave) "\n" SYMBOL(odrun_leave) ":\n .cfi_startproc\n"
" stp x29, x30, [sp, #-160]!\n stp x19, x20, [sp, #16]\n stp x21, x22, [sp, #32]\n stp x23, x24, [sp, #48]\n stp x25, x26, [sp, #64]\n stp x27, x28, [sp, #80]\n stp d8, d9, [sp, #96]\n stp d10, d11, [sp, #112]\n stp d12, d13, [sp, #128]\n stp d14, d15, [sp, #144]\n"
" mov x16, x0\n mov x17, sp\n str x17, [x16, #280]\n ldr x17, [x16, #256]\n mov sp, x17\n mov x17, x1\n"
" ldp q0, q1, [x16, #288]\n ldp q2, q3, [x16, #320]\n ldp q4, q5, [x16, #352]\n ldp q6, q7, [x16, #384]\n"
" ldp x0, x1, [x16]\n ldp x2, x3, [x16, #16]\n ldp x4, x5, [x16, #32]\n ldp x6, x7, [x16, #48]\n ldp x8, x9, [x16, #64]\n ldp x10, x11, [x16, #80]\n ldp x12, x13, [x16, #96]\n ldp x14, x15, [x16, #112]\n"
" ldp x19, x20, [x16, #152]\n ldp x21, x22, [x16, #168]\n ldp x23, x24, [x16, #184]\n ldp x25, x26, [x16, #200]\n ldp x27, x28, [x16, #216]\n ldr x29, [x16, #232]\n"
" .cfi_def_cfa sp, 0\n" RETURN_ADDRESS
// Chi legge le istruzioni qui sopra trova la distanza da `odrun_threads` otto byte dopo il ritorno.
" .p2align 3\n nop\n blr x17\n b 1f\n nop\n0: .quad " SYMBOL(odrun_threads) " - 0b\n1:\n"
// Di solito lo stato è l'ultimo. Se la funzione ha gestito un'eccezione partita da codice letto più in là, ne sono rimasti di superati: si
// riconoscono perché anche la pila del precedente è già stata lasciata. Non basta un confronto esatto, perché le funzioni `async` di Swift
// tolgono dalla pila i loro argomenti prima di tornare.
THREAD_X16 " ldr x16, [x16]\n2: ldr x17, [x16, #824]\n cbz x17, 3f\n ldr x17, [x17, #256]\n cmp sp, x17\n b.lo 3f\n ldr x16, [x16, #824]\n b 2b\n3:\n"
" stp q0, q1, [x16, #288]\n stp q2, q3, [x16, #320]\n stp q4, q5, [x16, #352]\n stp q6, q7, [x16, #384]\n"
" stp x0, x1, [x16]\n stp x2, x3, [x16, #16]\n stp x4, x5, [x16, #32]\n stp x6, x7, [x16, #48]\n stp x8, x9, [x16, #64]\n stp x10, x11, [x16, #80]\n stp x12, x13, [x16, #96]\n stp x14, x15, [x16, #112]\n"
" stp x19, x20, [x16, #152]\n stp x21, x22, [x16, #168]\n stp x23, x24, [x16, #184]\n stp x25, x26, [x16, #200]\n stp x27, x28, [x16, #216]\n str x29, [x16, #232]\n mov x17, sp\n str x17, [x16, #256]\n"
" ldr x17, [x16, #832]\n str x16, [x17]\n ldr x17, [x16, #280]\n mov sp, x17\n"
" ldp x19, x20, [sp, #16]\n ldp x21, x22, [sp, #32]\n ldp x23, x24, [sp, #48]\n ldp x25, x26, [sp, #64]\n ldp x27, x28, [sp, #80]\n ldp d8, d9, [sp, #96]\n ldp d10, d11, [sp, #112]\n ldp d12, d13, [sp, #128]\n ldp d14, d15, [sp, #144]\n ldp x29, x30, [sp], #160\n ret\n .cfi_endproc\n");

// MARK: Codice

static const Code *find(uintptr_t pc) {
    int count = atomic_load_explicit(&code_count, memory_order_acquire);
    for (int i = 0; i < count; i++) if (pc >= codes[i].start && pc < codes[i].end) return &codes[i];
    return NULL;
}

static inline void put_in(CPU *c, const Code *code, uint64_t pc) {
    c->start = code->start; c->end = code->end; c->ops = code->ops; c->shift = code->shift; c->starts = code->starts; c->hidden = code->shift ? code->end - code->start : 0;
    c->pc = pc;
}

// MARK: Esecuzione

#define INLINE static inline __attribute__((always_inline))
#define OP(name) static void name(CPU *c, const Op *op)
#define LIKELY(x) __builtin_expect(!!(x), 1)

static Handler decode(CPU *c, const Op *op);
static __attribute__((noinline, cold, preserve_most)) void check_stop(void);
static void go(CPU *c, uint64_t target);

INLINE uint64_t here(const CPU *c, const Op *op) { return c->start + (uint64_t)(op - c->ops) * 4; }

// La prima volta l'istruzione va letta: lo fa `first`, così chi esegue non deve mettere da parte nulla.
static void first(CPU *c, const Op *op);
#define DISPATCH do { Handler next = atomic_load_explicit(&op->run, memory_order_acquire); if (!LIKELY(next)) next = first; __attribute__((musttail)) return next(c, op); } while (0)
#define NEXT do { op++; DISPATCH; } while (0)
#define CHECK_STOP do { if (!LIKELY(!odrun_stop)) check_stop(); } while (0)
#define JUMP(offset) do { int32_t by = (offset); op += by; if (by <= 0) CHECK_STOP; DISPATCH; } while (0)

#define X(r) c->x[op->r]
#define W(r) ((uint32_t)c->x[op->r])
#define V(r) c->v[op->r]

INLINE bool holds(const CPU *c, unsigned condition) {
    bool result;
    switch (condition >> 1) {
    case 0: result = c->Z; break;
    case 1: result = c->C; break;
    case 2: result = c->N; break;
    case 3: result = c->V; break;
    case 4: result = c->C && !c->Z; break;
    case 5: result = c->N == c->V; break;
    case 6: result = c->N == c->V && !c->Z; break;
    default: return true;
    }
    return result ^ (condition & 1);
}

INLINE uint64_t add_flags(CPU *c, uint64_t a, uint64_t b, unsigned carry, bool wide) {
    if (wide) {
        uint64_t half = a + b, r = half + carry;
        c->C = half < a || r < half; c->V = (~(a ^ b) & (a ^ r)) >> 63; c->N = r >> 63; c->Z = r == 0;
        return r;
    }
    uint32_t p = (uint32_t)a, q = (uint32_t)b;
    uint64_t sum = (uint64_t)p + q + carry;
    uint32_t r = (uint32_t)sum;
    c->C = sum >> 32; c->V = (~(p ^ q) & (p ^ r)) >> 31; c->N = r >> 31; c->Z = r == 0;
    return r;
}
INLINE void logic_flags(CPU *c, uint64_t r, bool wide) { c->N = wide ? r >> 63 : (r >> 31) & 1; c->Z = r == 0; c->C = c->V = 0; }

INLINE uint64_t shifted(uint64_t value, unsigned kind, unsigned amount, bool wide) {
    if (wide) switch (kind) { case 0: return value << amount; case 1: return value >> amount; case 2: return (uint64_t)((int64_t)value >> amount); default: return amount ? value >> amount | value << (64 - amount) : value; }
    uint32_t v = (uint32_t)value;
    switch (kind) { case 0: return v << amount; case 1: return v >> amount; case 2: return (uint32_t)((int32_t)v >> amount); default: return amount ? v >> amount | v << (32 - amount) : v; }
}
INLINE uint64_t extended(uint64_t value, unsigned kind, unsigned amount) {
    switch (kind) {
    case 0: value = (uint8_t)value; break; case 1: value = (uint16_t)value; break; case 2: value = (uint32_t)value; break;
    case 4: value = (uint64_t)(int8_t)value; break; case 5: value = (uint64_t)(int16_t)value; break; case 6: value = (uint64_t)(int32_t)value; break;
    default: break;
    }
    return value << amount;
}

// Le funzioni che dividono la pagina con dei dati (`callable`). Nei registri del programma il loro indirizzo resta esatto, perché da lì si può
// anche leggere: diventa disallineato quando va in memoria o a una funzione vera, che potrebbero saltarci, e torna esatto quando rientra.
INLINE bool is_start(const CPU *c, uint64_t value) { uint64_t at = (value - c->start) / 4; return value >= c->start && value < c->end && c->starts[at / 8] >> at % 8 & 1; }
INLINE uint64_t outside(const CPU *c, uint64_t value) { return !(value & 3) && is_start(c, value) ? value | 2 : value; }
INLINE uint64_t inside(const CPU *c, uint64_t value) { return (value & 3) == 2 && is_start(c, value) ? value & ~(uint64_t)3 : value; }

static uint64_t masks[2][4096 * 2];

// Per ogni operazione la versione a 64 e a 32 bit.
#define BOTH(name, body64, body32) OP(name##_x) { body64; NEXT; } OP(name##_w) { body32; NEXT; }

BOTH(add_i, X(d) = X(n) + (uint32_t)op->i, X(d) = (uint32_t)(W(n) + (uint32_t)op->i))
BOTH(sub_i, X(d) = X(n) - (uint32_t)op->i, X(d) = (uint32_t)(W(n) - (uint32_t)op->i))
BOTH(adds_i, X(d) = add_flags(c, X(n), (uint32_t)op->i, 0, true), X(d) = add_flags(c, X(n), (uint32_t)op->i, 0, false))
BOTH(subs_i, X(d) = add_flags(c, X(n), ~(uint64_t)(uint32_t)op->i, 1, true), X(d) = add_flags(c, X(n), ~(uint64_t)(uint32_t)op->i, 1, false))
// a: il tipo di scorrimento, i: di quanto.
BOTH(add_r, X(d) = X(n) + X(m), X(d) = (uint32_t)(W(n) + W(m)))
BOTH(sub_r, X(d) = X(n) - X(m), X(d) = (uint32_t)(W(n) - W(m)))
BOTH(add_s, X(d) = X(n) + shifted(X(m), op->a, op->i, true), X(d) = (uint32_t)(W(n) + shifted(X(m), op->a, op->i, false)))
BOTH(sub_s, X(d) = X(n) - shifted(X(m), op->a, op->i, true), X(d) = (uint32_t)(W(n) - shifted(X(m), op->a, op->i, false)))
BOTH(adds_s, X(d) = add_flags(c, X(n), shifted(X(m), op->a, op->i, true), 0, true), X(d) = add_flags(c, X(n), shifted(X(m), op->a, op->i, false), 0, false))
BOTH(subs_s, X(d) = add_flags(c, X(n), ~shifted(X(m), op->a, op->i, true), 1, true), X(d) = add_flags(c, X(n), ~shifted(X(m), op->a, op->i, false), 1, false))
BOTH(add_e, X(d) = X(n) + extended(X(m), op->a, op->i), X(d) = (uint32_t)(X(n) + extended(X(m), op->a, op->i)))
BOTH(sub_e, X(d) = X(n) - extended(X(m), op->a, op->i), X(d) = (uint32_t)(X(n) - extended(X(m), op->a, op->i)))
BOTH(adds_e, X(d) = add_flags(c, X(n), extended(X(m), op->a, op->i), 0, true), X(d) = add_flags(c, X(n), extended(X(m), op->a, op->i), 0, false))
BOTH(subs_e, X(d) = add_flags(c, X(n), ~extended(X(m), op->a, op->i), 1, true), X(d) = add_flags(c, X(n), ~extended(X(m), op->a, op->i), 1, false))
BOTH(adc, X(d) = X(n) + X(m) + c->C, X(d) = (uint32_t)(W(n) + W(m) + c->C))
BOTH(sbc, X(d) = X(n) + ~X(m) + c->C, X(d) = (uint32_t)(W(n) + ~W(m) + c->C))
BOTH(adcs, X(d) = add_flags(c, X(n), X(m), c->C, true), X(d) = add_flags(c, X(n), X(m), c->C, false))
BOTH(sbcs, X(d) = add_flags(c, X(n), ~X(m), c->C, true), X(d) = add_flags(c, X(n), ~X(m), c->C, false))

#define LOGIC(name, expression) \
    BOTH(name##_s, uint64_t p = X(n); uint64_t q = shifted(X(m), op->a, op->i, true); X(d) = (expression), uint64_t p = X(n); uint64_t q = shifted(X(m), op->a, op->i, false); X(d) = (uint32_t)(expression))
LOGIC(and, p & q) LOGIC(bic, p & ~q) LOGIC(orr, p | q) LOGIC(orn, p | ~q) LOGIC(eor, p ^ q) LOGIC(eon, p ^ ~q)
BOTH(ands_s, uint64_t r = X(n) & shifted(X(m), op->a, op->i, true); logic_flags(c, r, true); X(d) = r, uint64_t r = (uint32_t)(X(n) & shifted(X(m), op->a, op->i, false)); logic_flags(c, r, false); X(d) = r)
BOTH(bics_s, uint64_t r = X(n) & ~shifted(X(m), op->a, op->i, true); logic_flags(c, r, true); X(d) = r, uint64_t r = (uint32_t)(X(n) & ~shifted(X(m), op->a, op->i, false)); logic_flags(c, r, false); X(d) = r)
BOTH(mov_r, X(d) = X(m), X(d) = W(m))
BOTH(and_i, X(d) = X(n) & masks[1][op->i], X(d) = W(n) & masks[0][op->i])
BOTH(orr_i, X(d) = X(n) | masks[1][op->i], X(d) = W(n) | masks[0][op->i])
BOTH(eor_i, X(d) = X(n) ^ masks[1][op->i], X(d) = W(n) ^ masks[0][op->i])
BOTH(ands_i, uint64_t r = X(n) & masks[1][op->i]; logic_flags(c, r, true); X(d) = r, uint64_t r = W(n) & masks[0][op->i]; logic_flags(c, r, false); X(d) = r)
BOTH(movz, X(d) = (uint64_t)(uint32_t)op->i << op->a, X(d) = (uint32_t)op->i << op->a)
BOTH(movn, X(d) = ~((uint64_t)(uint32_t)op->i << op->a), X(d) = (uint32_t)~((uint32_t)op->i << op->a))
BOTH(movk, X(d) = (X(d) & ~((uint64_t)0xFFFF << op->a)) | (uint64_t)(uint32_t)op->i << op->a, X(d) = (uint32_t)((X(d) & ~((uint64_t)0xFFFF << op->a)) | (uint64_t)(uint32_t)op->i << op->a))
OP(adr) { X(d) = here(c, op) + (int64_t)op->i; NEXT; }
OP(adrp) { X(d) = (here(c, op) & ~(uint64_t)0xFFF) + (int64_t)op->i * 4096; NEXT; }

// m: immr, a: imms.
INLINE uint64_t ones(unsigned count) { return count >= 64 ? ~(uint64_t)0 : ((uint64_t)1 << count) - 1; }
INLINE uint64_t field(uint64_t value, unsigned r, unsigned s, unsigned size, bool is_signed) {
    if (s >= r) {
        unsigned width = s - r + 1;
        value = (value >> r) & ones(width);
        return is_signed ? (uint64_t)((int64_t)(value << (64 - width)) >> (64 - width)) : value;
    }
    value &= ones(s + 1);
    if (is_signed) value = (uint64_t)((int64_t)(value << (63 - s)) >> (63 - s));
    return value << (size - r);
}
INLINE uint64_t insert(uint64_t old, uint64_t value, unsigned r, unsigned s, unsigned size) {
    if (s >= r) return (old & ~ones(s - r + 1)) | ((value >> r) & ones(s - r + 1));
    uint64_t mask = ones(s + 1) << (size - r);
    return (old & ~mask) | ((value << (size - r)) & mask);
}
BOTH(ubfm, X(d) = field(X(n), op->m, op->a, 64, false), X(d) = (uint32_t)field(W(n), op->m, op->a, 32, false))
BOTH(sbfm, X(d) = field(X(n), op->m, op->a, 64, true), X(d) = (uint32_t)field(W(n), op->m, op->a, 32, true))
BOTH(bfm, X(d) = insert(X(d), X(n), op->m, op->a, 64), X(d) = (uint32_t)insert(W(d), W(n), op->m, op->a, 32))
BOTH(lsr_i, X(d) = X(n) >> op->m, X(d) = W(n) >> op->m)
BOTH(extr, X(d) = op->a ? X(m) >> op->a | X(n) << (64 - op->a) : X(m), X(d) = op->a ? (uint32_t)(W(m) >> op->a | W(n) << (32 - op->a)) : W(m))

// i: la condizione.
BOTH(csel, X(d) = holds(c, op->i) ? X(n) : X(m), X(d) = holds(c, op->i) ? W(n) : W(m))
BOTH(csinc, X(d) = holds(c, op->i) ? X(n) : X(m) + 1, X(d) = holds(c, op->i) ? W(n) : W(m) + 1)
BOTH(csinv, X(d) = holds(c, op->i) ? X(n) : ~X(m), X(d) = holds(c, op->i) ? W(n) : ~W(m))
BOTH(csneg, X(d) = holds(c, op->i) ? X(n) : -X(m), X(d) = holds(c, op->i) ? W(n) : -W(m))
INLINE void set_flags(CPU *c, unsigned flags) { c->N = flags >> 3 & 1; c->Z = flags >> 2 & 1; c->C = flags >> 1 & 1; c->V = flags & 1; }
// i: la condizione, a: i flag se non vale, d: se il secondo operando è il numero in m.
BOTH(ccmp, if (holds(c, op->i)) add_flags(c, X(n), ~(op->d ? op->m : X(m)), 1, true); else set_flags(c, op->a), if (holds(c, op->i)) add_flags(c, X(n), ~(op->d ? op->m : X(m)), 1, false); else set_flags(c, op->a))
BOTH(ccmn, if (holds(c, op->i)) add_flags(c, X(n), op->d ? op->m : X(m), 0, true); else set_flags(c, op->a), if (holds(c, op->i)) add_flags(c, X(n), op->d ? op->m : X(m), 0, false); else set_flags(c, op->a))

BOTH(udiv, X(d) = X(m) ? X(n) / X(m) : 0, X(d) = W(m) ? W(n) / W(m) : 0)
BOTH(sdiv, X(d) = !X(m) ? 0 : X(m) == ~(uint64_t)0 ? -X(n) : (uint64_t)((int64_t)X(n) / (int64_t)X(m)), X(d) = !W(m) ? 0 : W(m) == ~(uint32_t)0 ? -W(n) : (uint32_t)((int32_t)W(n) / (int32_t)W(m)))
BOTH(lslv, X(d) = X(n) << (X(m) & 63), X(d) = W(n) << (W(m) & 31))
BOTH(lsrv, X(d) = X(n) >> (X(m) & 63), X(d) = W(n) >> (W(m) & 31))
BOTH(asrv, X(d) = (uint64_t)((int64_t)X(n) >> (X(m) & 63)), X(d) = (uint32_t)((int32_t)W(n) >> (W(m) & 31)))
BOTH(rorv, X(d) = shifted(X(n), 3, X(m) & 63, true), X(d) = shifted(X(n), 3, X(m) & 31, false))
BOTH(rbit, X(d) = __builtin_bitreverse64(X(n)), X(d) = __builtin_bitreverse32(W(n)))
BOTH(rev16, uint64_t p = X(n); X(d) = (p >> 8 & 0x00FF00FF00FF00FFu) | (p & 0x00FF00FF00FF00FFu) << 8, uint32_t p = W(n); X(d) = (p >> 8 & 0x00FF00FFu) | (p & 0x00FF00FFu) << 8)
BOTH(rev, X(d) = __builtin_bswap64(X(n)), X(d) = __builtin_bswap32(W(n)))
OP(rev32_x) { uint64_t p = __builtin_bswap64(X(n)); X(d) = p >> 32 | p << 32; NEXT; }
BOTH(clz, X(d) = X(n) ? __builtin_clzll(X(n)) : 64, X(d) = W(n) ? __builtin_clz(W(n)) : 32)
BOTH(cls, X(d) = __builtin_clrsbll((long long)X(n)), X(d) = (uint32_t)__builtin_clrsb((int)W(n)))
BOTH(madd, X(d) = X(a) + X(n) * X(m), X(d) = W(a) + W(n) * W(m))
BOTH(msub, X(d) = X(a) - X(n) * X(m), X(d) = W(a) - W(n) * W(m))
OP(smaddl) { X(d) = X(a) + (uint64_t)((int64_t)(int32_t)W(n) * (int32_t)W(m)); NEXT; }
OP(smsubl) { X(d) = X(a) - (uint64_t)((int64_t)(int32_t)W(n) * (int32_t)W(m)); NEXT; }
OP(umaddl) { X(d) = X(a) + (uint64_t)W(n) * W(m); NEXT; }
OP(umsubl) { X(d) = X(a) - (uint64_t)W(n) * W(m); NEXT; }
OP(smulh) { X(d) = (uint64_t)((__int128)(int64_t)X(n) * (int64_t)X(m) >> 64); NEXT; }
OP(umulh) { X(d) = (uint64_t)((u128)X(n) * X(m) >> 64); NEXT; }

OP(nop) { NEXT; }
OP(barrier) { atomic_thread_fence(memory_order_seq_cst); NEXT; }
OP(clrex) { c->watchedSize = 0; NEXT; }
OP(get_nzcv) { X(d) = (uint64_t)(c->N << 3 | c->Z << 2 | c->C << 1 | c->V) << 28; NEXT; }
OP(put_nzcv) { set_flags(c, X(d) >> 28 & 15); NEXT; }
OP(cfinv) { c->C ^= 1; NEXT; }
#define SYSTEM_READ(name, reg) OP(get_##name) { uint64_t value; __asm__ volatile("mrs %0, " reg : "=r"(value)); X(d) = value; NEXT; }
#define SYSTEM_WRITE(name, reg) OP(put_##name) { __asm__ volatile("msr " reg ", %0" :: "r"(X(d))); NEXT; }
SYSTEM_READ(fpcr, "fpcr") SYSTEM_WRITE(fpcr, "fpcr") SYSTEM_READ(fpsr, "fpsr") SYSTEM_WRITE(fpsr, "fpsr") SYSTEM_READ(tpidr, "tpidr_el0") SYSTEM_READ(tpidrro, "tpidrro_el0")
SYSTEM_READ(cntvct, "cntvct_el0") SYSTEM_READ(cntfrq, "cntfrq_el0") SYSTEM_READ(dczid, "dczid_el0") SYSTEM_READ(ctr, "ctr_el0")
OP(dc_zva) { uint64_t size; __asm__ volatile("mrs %0, dczid_el0" : "=r"(size)); size = 4u << (size & 15); memset((void *)(X(d) & ~(size - 1)), 0, size); NEXT; }

// MARK: Salti

OP(b) { JUMP(op->i); }
OP(bl) { c->x[30] = here(c, op) + 4; JUMP(op->i); }
#define CONDITION(number) OP(b_##number) { if (holds(c, number)) JUMP(op->i); NEXT; }
CONDITION(0) CONDITION(1) CONDITION(2) CONDITION(3) CONDITION(4) CONDITION(5) CONDITION(6) CONDITION(7) CONDITION(8) CONDITION(9) CONDITION(10) CONDITION(11) CONDITION(12) CONDITION(13)
static const Handler conditions[16] = {b_0, b_1, b_2, b_3, b_4, b_5, b_6, b_7, b_8, b_9, b_10, b_11, b_12, b_13, b, b};
OP(cbz_x) { if (!X(d)) JUMP(op->i); NEXT; }
OP(cbz_w) { if (!W(d)) JUMP(op->i); NEXT; }
OP(cbnz_x) { if (X(d)) JUMP(op->i); NEXT; }
OP(cbnz_w) { if (W(d)) JUMP(op->i); NEXT; }
OP(tbz) { if (!(X(d) >> op->a & 1)) JUMP(op->i); NEXT; }
OP(tbnz) { if (X(d) >> op->a & 1) JUMP(op->i); NEXT; }

// Un salto lontano: dentro allo stesso codice si resta qui, altrimenti decide `go`.
#define FAR(target) do { uint64_t to = (target); if (LIKELY(to >= c->start && to < c->end)) { op = c->ops + (to - c->start) / 4; CHECK_STOP; DISPATCH; } go(c, to); op = c->ops + (c->pc - c->start) / 4; if (!c->pc) return; DISPATCH; } while (0)
OP(br) { FAR(X(n)); }
OP(blr) { uint64_t target = X(n); c->x[30] = here(c, op) + 4; FAR(target); }

static uint64_t rewind_fork(CPU *c);
static _Noreturn void bad_access(void);
static _Noreturn void unavailable(uint64_t address);
static bool is_missing(uint64_t address);
#ifdef __APPLE__
#define LOWEST_CODE ((uint64_t)1 << 32)
#else
#define LOWEST_CODE 4096
#endif

/// Va a `target`, che non è nel codice in corso: può essere altro codice da leggere, il punto in cui tornare o una funzione vera.
/// Lascia in `pc` da dove continuare, o zero se la chiamata è finita.
static void go(CPU *c, uint64_t target) {
    for (;;) {
        const Code *code = find(target);
        if (code) { put_in(c, code, target); return; }
        if (target == c->back && c->x[SP] >= c->floor) { if (!LIKELY(!c->starts)) c->x[0] = outside(c, c->x[0]); c->pc = 0; return; }
        if (odrun_stop) stop(ODRUN_CANCELLED, 0, "");
        // iOS chiude l'app a chi salta dove non c'è codice: si dice prima.
        if (is_missing(target)) unavailable(target);
        if (target < LOWEST_CODE) bad_access();
        // Una funzione vera: quando torna, si va dove dice x30, che per lei non conta.
        uint64_t link = c->x[30];
        if (!LIKELY(!c->starts)) for (int i = 0; i < 8; i++) c->x[i] = outside(c, c->x[i]);
        odrun_leave(c, target);
        if (!LIKELY(!c->starts)) c->x[0] = inside(c, c->x[0]);
        if (!LIKELY(c->thread->generation == atomic_load_explicit(&generation, memory_order_relaxed))) stop(ODRUN_CANCELLED, 0, "");
        if (!LIKELY(!c->thread->fork)) { uint64_t parent = rewind_fork(c); if (parent) link = parent; }
        target = link;
    }
}

void odrun_loop(CPU *c) {
    const Op *op = c->ops + (c->pc - c->start) / 4;
    first(c, op);
    c->pc = c->back;
    c->thread->current = c->previous;
    if (!c->previous) leave_program(c->thread);
}

// MARK: Memoria

// I dati possono non essere allineati.
#define LOOSE(type) typedef type loose_##type __attribute__((aligned(1)));
LOOSE(int8_t) LOOSE(int16_t) LOOSE(int32_t) LOOSE(uint8_t) LOOSE(uint16_t) LOOSE(uint32_t) LOOSE(uint64_t) LOOSE(u128)
#define AT(type, address) (*(volatile loose_##type *)(address))
/// Da dove leggere: tra le istruzioni ci sono anche tabelle e numeri, e al loro posto può esserci una pagina dell'app.
INLINE uint64_t seen(const CPU *c, uint64_t address) { return LIKELY(address - c->start >= c->hidden) ? address : address + (uint64_t)c->shift; }
#define FROM(type, address) AT(type, seen(c, address))

// Ogni accesso ha quattro forme: con una distanza fissa, che cambia il registro prima o dopo, e con un registro.
#define FORMS(name, load) \
    OP(name##_i) { uint64_t p = X(n) + (int64_t)op->i; load; NEXT; } \
    OP(name##_pre) { uint64_t p = X(n) + (int64_t)op->i; load; X(n) = p; NEXT; } \
    OP(name##_post) { uint64_t p = X(n); load; X(n) = p + (int64_t)op->i; NEXT; } \
    OP(name##_r) { uint64_t p = X(n) + extended(X(m), op->a, op->i); load; NEXT; }
FORMS(ldrb, X(d) = FROM(uint8_t, p)) FORMS(ldrh, X(d) = FROM(uint16_t, p)) FORMS(ldrw, X(d) = FROM(uint32_t, p)) FORMS(ldrx, X(d) = FROM(uint64_t, p))
FORMS(ldrsbx, X(d) = (uint64_t)(int64_t)FROM(int8_t, p)) FORMS(ldrshx, X(d) = (uint64_t)(int64_t)FROM(int16_t, p)) FORMS(ldrswx, X(d) = (uint64_t)(int64_t)FROM(int32_t, p))
FORMS(ldrsbw, X(d) = (uint32_t)(int32_t)FROM(int8_t, p)) FORMS(ldrshw, X(d) = (uint32_t)(int32_t)FROM(int16_t, p))
FORMS(strb, AT(uint8_t, p) = (uint8_t)X(d)) FORMS(strh, AT(uint16_t, p) = (uint16_t)X(d)) FORMS(strw, AT(uint32_t, p) = W(d)) FORMS(strx, AT(uint64_t, p) = X(d))
FORMS(vldrb, V(d) = FROM(uint8_t, p)) FORMS(vldrh, V(d) = FROM(uint16_t, p)) FORMS(vldrs, V(d) = FROM(uint32_t, p)) FORMS(vldrd, V(d) = FROM(uint64_t, p)) FORMS(vldrq, V(d) = FROM(u128, p))
FORMS(vstrb, AT(uint8_t, p) = (uint8_t)V(d)) FORMS(vstrh, AT(uint16_t, p) = (uint16_t)V(d)) FORMS(vstrs, AT(uint32_t, p) = (uint32_t)V(d)) FORMS(vstrd, AT(uint64_t, p) = (uint64_t)V(d)) FORMS(vstrq, AT(u128, p) = V(d))
#define ALL(name) {name##_i, name##_pre, name##_post, name##_r}
#define LITERAL(name, load) OP(name) { uint64_t p = here(c, op) + (int64_t)op->i; load; NEXT; }
LITERAL(ldrw_l, X(d) = FROM(uint32_t, p)) LITERAL(ldrx_l, X(d) = FROM(uint64_t, p)) LITERAL(ldrsw_l, X(d) = (uint64_t)(int64_t)FROM(int32_t, p)) LITERAL(vldrs_l, V(d) = FROM(uint32_t, p)) LITERAL(vldrd_l, V(d) = FROM(uint64_t, p)) LITERAL(vldrq_l, V(d) = FROM(u128, p))

// Le coppie: il secondo registro è in m.
#define PAIR(name, type, first, second, load) \
    OP(name##_i) { uint64_t p = X(n) + (int64_t)op->i; load; NEXT; } \
    OP(name##_pre) { uint64_t p = X(n) + (int64_t)op->i; load; X(n) = p; NEXT; } \
    OP(name##_post) { uint64_t p = X(n); load; X(n) = p + (int64_t)op->i; NEXT; }
PAIR(ldpw, , , , uint64_t f = FROM(uint32_t, p); uint64_t s = FROM(uint32_t, p + 4); X(d) = f; X(m) = s) PAIR(ldpx, , , , uint64_t f = FROM(uint64_t, p); uint64_t s = FROM(uint64_t, p + 8); X(d) = f; X(m) = s)
PAIR(ldpsw, , , , int64_t f = FROM(int32_t, p); int64_t s = FROM(int32_t, p + 4); X(d) = (uint64_t)f; X(m) = (uint64_t)s)
PAIR(stpw, , , , AT(uint32_t, p) = W(d); AT(uint32_t, p + 4) = W(m)) PAIR(stpx, , , , AT(uint64_t, p) = X(d); AT(uint64_t, p + 8) = X(m))
PAIR(vldps, , , , V(d) = FROM(uint32_t, p); V(m) = FROM(uint32_t, p + 4)) PAIR(vldpd, , , , V(d) = FROM(uint64_t, p); V(m) = FROM(uint64_t, p + 8)) PAIR(vldpq, , , , V(d) = FROM(u128, p); V(m) = FROM(u128, p + 16))
PAIR(vstps, , , , AT(uint32_t, p) = (uint32_t)V(d); AT(uint32_t, p + 4) = (uint32_t)V(m)) PAIR(vstpd, , , , AT(uint64_t, p) = (uint64_t)V(d); AT(uint64_t, p + 8) = (uint64_t)V(m)) PAIR(vstpq, , , , AT(u128, p) = V(d); AT(u128, p + 16) = V(m))
FORMS(strx_out, AT(uint64_t, p) = outside(c, X(d))) FORMS(ldrx_in, X(d) = inside(c, FROM(uint64_t, p)))
PAIR(stpx_out, , , , AT(uint64_t, p) = outside(c, X(d)); AT(uint64_t, p + 8) = outside(c, X(m))) PAIR(ldpx_in, , , , uint64_t f = FROM(uint64_t, p); uint64_t s = FROM(uint64_t, p + 8); X(d) = inside(c, f); X(m) = inside(c, s))
#define ALL_PAIRS(name) {name##_post, name##_pre, name##_i}

// Accessi ordinati ed esclusivi. Lo scambio riesce se il valore è ancora quello letto, che è ciò che i programmi vogliono sapere.
#define ORDERED(size, type) \
    OP(ldar_##size) { X(d) = __atomic_load_n((type *)(X(n) + (int64_t)op->i), __ATOMIC_SEQ_CST); NEXT; } \
    OP(stlr_##size) { __atomic_store_n((type *)(X(n) + (int64_t)op->i), (type)X(d), __ATOMIC_SEQ_CST); NEXT; } \
    OP(ldxr_##size) { uint64_t p = X(n); type v = __atomic_load_n((type *)p, __ATOMIC_SEQ_CST); c->watched = p; c->watchedSize = sizeof(type); c->seen[0] = v; X(d) = v; NEXT; } \
    OP(stxr_##size) { uint64_t p = X(n); type old = (type)c->seen[0]; bool ok = c->watchedSize == sizeof(type) && c->watched == p && __atomic_compare_exchange_n((type *)p, &old, (type)X(d), false, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST); c->watchedSize = 0; X(m) = !ok; NEXT; } \
    OP(cas_##size) { type old = (type)X(m); type *p = (type *)X(n); __atomic_compare_exchange_n(p, &old, (type)X(d), false, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST); X(m) = old; c->x[ZERO] = 0; NEXT; } \
    OP(swp_##size) { X(d) = __atomic_exchange_n((type *)X(n), (type)X(m), __ATOMIC_SEQ_CST); NEXT; } \
    OP(ldadd_##size) { X(d) = __atomic_fetch_add((type *)X(n), (type)X(m), __ATOMIC_SEQ_CST); NEXT; } \
    OP(ldclr_##size) { X(d) = __atomic_fetch_and((type *)X(n), (type)~(type)X(m), __ATOMIC_SEQ_CST); NEXT; } \
    OP(ldeor_##size) { X(d) = __atomic_fetch_xor((type *)X(n), (type)X(m), __ATOMIC_SEQ_CST); NEXT; } \
    OP(ldset_##size) { X(d) = __atomic_fetch_or((type *)X(n), (type)X(m), __ATOMIC_SEQ_CST); NEXT; } \
    OP(ldlim_##size) { type *p = (type *)X(n); type v = (type)X(m); type old = __atomic_load_n(p, __ATOMIC_SEQ_CST); type new; do { bool less = op->a & 2 ? old < v : (s##type)old < (s##type)v; new = less == (op->a & 1) ? old : v; } while (!__atomic_compare_exchange_n(p, &old, new, false, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST)); X(d) = old; NEXT; }
typedef int8_t suint8_t; typedef int16_t suint16_t; typedef int32_t suint32_t; typedef int64_t suint64_t;
ORDERED(b, uint8_t) ORDERED(h, uint16_t) ORDERED(w, uint32_t) ORDERED(x, uint64_t)
#define SIZES(name) {name##_b, name##_h, name##_w, name##_x}

static bool swap_pair(uint64_t p, uint64_t old[2], const uint64_t new[2]) {
    uint64_t low, high; uint32_t failed;
    do {
        __asm__ volatile("ldaxp %0, %1, [%2]" : "=&r"(low), "=&r"(high) : "r"(p) : "memory");
        bool same = low == old[0] && high == old[1];
        // Anche quando è diverso si riscrive ciò che c'era: solo così la lettura dei due valori è una sola.
        __asm__ volatile("stlxp %w0, %1, %2, [%3]" : "=&r"(failed) : "r"(same ? new[0] : low), "r"(same ? new[1] : high), "r"(p) : "memory");
        if (!failed) { old[0] = low; old[1] = high; return same; }
    } while (true);
}
OP(ldxp_x) { uint64_t p = X(n), v[2] = {0, 0}, same[2] = {0, 0}; swap_pair(p, v, same); c->watched = p; c->watchedSize = 16; c->seen[0] = v[0]; c->seen[1] = v[1]; X(d) = v[0]; X(m) = v[1]; NEXT; }
OP(stxp_x) { uint64_t p = X(n), old[2] = {c->seen[0], c->seen[1]}, new[2] = {X(d), X(m)}; bool ok = c->watchedSize == 16 && c->watched == p && swap_pair(p, old, new); c->watchedSize = 0; X(a) = !ok; NEXT; }
OP(ldxp_w) { uint64_t p = X(n), v = __atomic_load_n((uint64_t *)p, __ATOMIC_SEQ_CST); c->watched = p; c->watchedSize = 8; c->seen[0] = v; X(d) = (uint32_t)v; X(m) = v >> 32; NEXT; }
OP(stxp_w) { uint64_t p = X(n), old = c->seen[0]; bool ok = c->watchedSize == 8 && c->watched == p && __atomic_compare_exchange_n((uint64_t *)p, &old, (uint64_t)W(m) << 32 | W(d), false, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST); c->watchedSize = 0; X(a) = !ok; NEXT; }
OP(casp_x) { uint64_t old[2] = {X(m), c->x[op->m + 1]}, new[2] = {X(d), c->x[op->d + 1]}; swap_pair(X(n), old, new); X(m) = old[0]; c->x[op->m + 1] = old[1]; c->x[ZERO] = 0; NEXT; }
OP(casp_w) { uint64_t old = (uint64_t)(uint32_t)c->x[op->m + 1] << 32 | W(m); __atomic_compare_exchange_n((uint64_t *)X(n), &old, (uint64_t)(uint32_t)c->x[op->d + 1] << 32 | W(d), false, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST); X(m) = (uint32_t)old; c->x[op->m + 1] = old >> 32; c->x[ZERO] = 0; NEXT; }

// Le strutture intrecciate. i: l'istruzione intera; m è il registro da sommare dopo, `ZERO` se è una quantità fissa e `TRASH` se non si somma.
OP(interleaved) {
    uint32_t word = (uint32_t)op->i, size = word >> 10 & 3, opcode = word >> 12 & 15, bytes = word >> 30 & 1 ? 16 : 8;
    bool is_load = word >> 22 & 1;
    unsigned count = opcode == 0 || opcode == 2 ? 4 : opcode == 4 || opcode == 6 ? 3 : opcode == 7 ? 1 : 2, each = opcode < 2 ? 4 : opcode == 4 || opcode == 5 ? 3 : opcode == 8 ? 2 : 1, step = 1u << size;
    uint64_t p = X(n);
    if (is_load) for (unsigned r = 0; r < count; r++) c->v[(op->d + r) % 32] = 0;
    // each registri per volta, un elemento ciascuno; con uno solo i registri si riempiono uno dopo l'altro.
    for (unsigned group = 0; group < count / each; group++)
        for (unsigned at = 0; at < bytes; at += step)
            for (unsigned r = 0; r < each; r++, p += step) {
                uint8_t *lane = (uint8_t *)&c->v[(op->d + group + r) % 32] + at;
                if (is_load) memcpy(lane, (void *)seen(c, p), step); else memcpy((void *)p, lane, step);
            }
    if (op->m != TRASH) X(n) = op->m == ZERO ? p : X(n) + X(m);
    NEXT;
}
OP(lane) {
    uint32_t word = (uint32_t)op->i, opcode = word >> 13 & 7, size = word >> 10 & 3, q = word >> 30 & 1, s = word >> 12 & 1, scale = opcode >> 1, each = ((opcode & 1) << 1 | (word >> 21 & 1)) + 1, index = 0;
    bool is_load = word >> 22 & 1, repeats = scale == 3;
    if (repeats) scale = size; else if (scale == 0) index = q << 3 | s << 2 | size; else if (scale == 1) index = q << 2 | s << 1 | size >> 1; else if (size & 1) { index = q; scale = 3; } else index = q << 1 | s;
    unsigned step = 1u << scale;
    uint64_t p = X(n);
    for (unsigned r = 0; r < each; r++, p += step) {
        uint8_t *v = (uint8_t *)&c->v[(op->d + r) % 32];
        if (repeats) { uint8_t value[8]; memcpy(value, (void *)seen(c, p), step); c->v[(op->d + r) % 32] = 0; for (unsigned at = 0; at < (q ? 16u : 8u); at += step) memcpy(v + at, value, step); }
        else if (is_load) memcpy(v + index * step, (void *)seen(c, p), step); else memcpy((void *)p, v + index * step, step);
    }
    if (op->m != TRASH) X(n) = op->m == ZERO ? p : X(n) + X(m);
    NEXT;
}

// MARK: Vettori e virgola mobile

// i: la posizione nella tabella delle istruzioni già compilate.
#define CODE(table) (table[op->i])
#define RUN3(name, table) OP(name) { \
    __asm__ volatile("ldr q0, [%0]\n ldr q1, [%1]\n ldr q2, [%2]\n blr %3\n str q0, [%0]" :: "r"(&V(d)), "r"(&V(n)), "r"(&V(m)), "r"(CODE(table)) : "v0", "v1", "v2", "x30", "memory"); NEXT; }
RUN3(v_three, odrun_t_three) RUN3(v_three_scalar, odrun_t_three_scalar) RUN3(v_ext, odrun_t_ext) RUN3(v_element, odrun_t_element) RUN3(v_element_scalar, odrun_t_element_scalar) RUN3(v_fp2, odrun_t_fp2)
RUN3(v_two, odrun_t_two) RUN3(v_two_scalar, odrun_t_two_scalar) RUN3(v_copy, odrun_t_copy) RUN3(v_copy_scalar, odrun_t_copy_scalar) RUN3(v_shift, odrun_t_shift) RUN3(v_shift_scalar, odrun_t_shift_scalar) RUN3(v_fp1, odrun_t_fp1)
OP(v_tbl) {
    __asm__ volatile("ldr q0, [%0]\n ldr q16, [%1]\n ldr q17, [%2]\n ldr q18, [%3]\n ldr q19, [%4]\n ldr q2, [%5]\n blr %6\n str q0, [%0]" ::
        "r"(&V(d)), "r"(&V(n)), "r"(&c->v[(op->n + 1) % 32]), "r"(&c->v[(op->n + 2) % 32]), "r"(&c->v[(op->n + 3) % 32]), "r"(&V(m)), "r"(CODE(odrun_t_tbl)) : "v0", "v2", "v16", "v17", "v18", "v19", "x30", "memory");
    NEXT;
}
OP(v_fp3) {
    __asm__ volatile("ldr q1, [%1]\n ldr q2, [%2]\n ldr q3, [%3]\n blr %4\n str q0, [%0]" :: "r"(&V(d)), "r"(&V(n)), "r"(&V(m)), "r"(&V(a)), "r"(CODE(odrun_t_fp3)) : "v0", "v1", "v2", "v3", "x30", "memory");
    NEXT;
}
INLINE void compare(CPU *c, const Op *op, const uint32_t *code) {
    uint64_t flags;
    __asm__ volatile("ldr q1, [%1]\n ldr q2, [%2]\n blr %3\n mrs %0, nzcv" : "=&r"(flags) : "r"(&V(n)), "r"(&V(m)), "r"(code) : "v1", "v2", "x30", "cc", "memory");
    set_flags(c, (unsigned)(flags >> 28));
}
OP(v_fcmp) { compare(c, op, CODE(odrun_t_fcmp)); NEXT; }
// d: la condizione, a: i flag se non vale.
OP(v_fccmp) { if (holds(c, op->d)) compare(c, op, CODE(odrun_t_fcmp)); else set_flags(c, op->a); NEXT; }
// a: la condizione, i: la larghezza.
OP(v_fcsel) { u128 value = holds(c, op->a) ? V(n) : V(m); V(d) = op->i == 0 ? (uint32_t)value : op->i == 1 ? (uint64_t)value : (uint16_t)value; NEXT; }
// Da un registro intero a uno vettoriale e viceversa. Il risultato intero sta in x0, quello vettoriale in v0.
#define TO_V(name, table) OP(name) { register uint64_t x1 __asm__("x1") = X(n); __asm__ volatile("ldr q0, [%0]\n blr %1\n str q0, [%0]" :: "r"(&V(d)), "r"(CODE(table)), "r"(x1) : "v0", "x30", "memory"); NEXT; }
#define TO_X(name, table) OP(name) { register uint64_t x0 __asm__("x0"); __asm__ volatile("ldr q1, [%1]\n blr %2" : "=&r"(x0) : "r"(&V(n)), "r"(CODE(table)) : "v1", "x30", "memory"); X(d) = x0; NEXT; }
TO_V(v_copy_from, odrun_t_copy) TO_X(v_copy_to, odrun_t_copy) TO_V(v_int_from, odrun_t_int) TO_X(v_int_to, odrun_t_int) TO_V(v_fix_from, odrun_t_fix) TO_X(v_fix_to, odrun_t_fix) TO_V(v_fix64_from, odrun_t_fix64) TO_X(v_fix64_to, odrun_t_fix64)
OP(crc) {
    register uint64_t x0 __asm__("x0"); register uint64_t x1 __asm__("x1") = X(n); register uint64_t x2 __asm__("x2") = X(m);
    __asm__ volatile("blr %1" : "=&r"(x0) : "r"(CODE(odrun_t_crc)), "r"(x1), "r"(x2) : "x30");
    X(d) = x0;
    NEXT;
}
// Un valore fisso: ripetuto in tutto il vettore, in tutta la metà bassa, oppure combinato con ciò che c'era. m e a dicono come, i è il valore o la sua parte.
static uint64_t expand(unsigned op_bit, unsigned mode, unsigned value) {
    uint64_t v = value, r;
    switch (mode >> 1) {
    case 0: case 1: case 2: case 3: r = v << (8 * (mode >> 1)); return r | r << 32;
    case 4: case 5: r = v << (8 * (mode >> 1 & 1)); return r * 0x0001000100010001u;
    case 6: r = mode & 1 ? v << 16 | 0xFFFF : v << 8 | 0xFF; return r | r << 32;
    default:
        if (!(mode & 1)) { if (!op_bit) return v * 0x0101010101010101u; r = 0; for (int i = 0; i < 8; i++) if (v >> i & 1) r |= (uint64_t)0xFF << (8 * i); return r; }
        if (!op_bit) { r = (v >> 7) << 31 | (uint64_t)(v >> 6 & 1 ? 0x1F : 0x20) << 25 | (v & 63) << 19; return r | r << 32; }
        return (v >> 7) << 63 | (uint64_t)(v >> 6 & 1 ? 0xFF : 0x100) << 54 | (v & 63) << 48;
    }
}
// d: il registro, n: Q, m: cmode, a: op, i: gli otto bit.
OP(v_immediate) {
    uint64_t value = expand(op->a, op->m, (unsigned)op->i);
    u128 all = op->n ? (u128)value << 64 | value : value, mask = op->n ? ~(u128)0 : ~(uint64_t)0;
    bool combines = op->m < 12 && op->m & 1, inverts = op->a && op->m < 14;
    if (combines) V(d) = (inverts ? V(d) & ~all : V(d) | all) & mask; else V(d) = (inverts ? ~all : all) & mask;
    NEXT;
}
// fmov con un numero, già nella forma giusta: i ne tiene gli otto bit, a la larghezza.
OP(v_fmov_i) {
    uint64_t v = (uint64_t)op->i, sign = v >> 7, high = v >> 6 & 1;
    V(d) = op->a == 0 ? sign << 31 | (high ? 0x1Full : 0x20ull) << 25 | (v & 63) << 19 : op->a == 1 ? sign << 63 | (high ? 0xFFull : 0x100ull) << 54 | (v & 63) << 48 : sign << 15 | (high ? 3ull : 4ull) << 12 | (v & 63) << 6;
    NEXT;
}

// Le combinazioni di tre vettori che i processori più recenti fanno in un colpo.
OP(v_eor3) { V(d) = V(n) ^ V(m) ^ V(a); NEXT; }
OP(v_bcax) { V(d) = V(n) ^ (V(m) & ~V(a)); NEXT; }
INLINE uint64_t half(u128 value, bool high) { return (uint64_t)(high ? value >> 64 : value); }
OP(v_xar) { u128 value = V(n) ^ V(m); V(d) = (u128)shifted(half(value, true), 3, op->a, true) << 64 | shifted(half(value, false), 3, op->a, true); NEXT; }
OP(v_rax1) { V(d) = (u128)(half(V(n), true) ^ shifted(half(V(m), true), 3, 63, true)) << 64 | (half(V(n), false) ^ shifted(half(V(m), false), 3, 63, true)); NEXT; }

// MARK: Fine

/// Aggiunge il nome della funzione, se si conosce: è ciò che serve per capire un errore visto da lontano.
static void add_place(char *text, size_t size, uint64_t address, const char *word) {
    char name[100];
    size_t length = strlen(text);
    if (address && odrun_name((const void *)address, name, sizeof name)) snprintf(text + length, size - length, "%s%s", word, name);
}

static void check_stop(void) { stop(ODRUN_CANCELLED, 0, ""); }
OP(first) { Handler next = decode(c, op); __attribute__((musttail)) return next(c, op); }

OP(breakpoint) {
    char text[256];
    snprintf(text, sizeof text, "il programma si è fermato con un errore (brk %d", op->i);
    c->pc = here(c, op);
    add_place(text, sizeof text, c->pc, ", in ");
    strncat(text, ")", sizeof text - strlen(text) - 1);
    stop(ODRUN_TRAPPED, 0, text);
}
OP(unknown) {
    char text[256];
    snprintf(text, sizeof text, "un'istruzione che l'app non sa eseguire (%08x)", (unsigned)op->i);
    c->pc = here(c, op);
    add_place(text, sizeof text, c->pc, ", in ");
    stop(ODRUN_TRAPPED, 0, text);
}

#include "decode.inc"
#include "host.inc"
#include "fork.inc"

#else
#include <unistd.h>

bool odrun_is_available(void) { return false; }
bool odrun_has_exceptions(void) { return false; }
bool odrun_add_unwinding(const void *start, size_t size, odrun_unwinding tables) { (void)start; (void)size; (void)tables; return false; }
void odrun_remove_unwinding(const void *start) { (void)start; }
bool odrun_add_code(const void *code, size_t size, const void *copy, const uint8_t *starts) { (void)code; (void)size; (void)copy; (void)starts; return false; }
void odrun_remove_code(const void *code) { (void)code; }
void odrun_retire_code(const void *code, bool is_retired) { (void)code; (void)is_retired; }
odrun_result odrun_call(const void *function, const uint64_t *arguments, int count) {
    (void)function; (void)arguments; (void)count;
    odrun_result result = {.status = ODRUN_TRAPPED};
    strcpy(result.message, "serve un processore arm64");
    return result;
}
odrun_result odrun_protect(void (*function)(void *), void *context) { function(context); return (odrun_result){.status = ODRUN_DONE}; }
_Noreturn void odrun_exit(int code) { (void)code; __builtin_trap(); }
_Noreturn void odrun_trap(const char *message) { (void)message; __builtin_trap(); }
uint64_t odrun_count(void) { return 0; }
uint64_t odrun_risky(void) { return 0; }
const void *odrun_risky_caller(void) { return NULL; }
_Noreturn void odrun_wait(void) { __builtin_trap(); }
bool odrun_pending(odrun_result *result) { (void)result; return false; }
bool odrun_finish(void) { return true; }
void *odrun_missing(const char *name) { (void)name; return NULL; }
void odrun_set_starters(const odrun_starters *starters) { (void)starters; }
void *odrun_fork_function(const char *name) { (void)name; return NULL; }
void *odrun_own_function(const char *name) { (void)name; return NULL; }
void odrun_begin_own(void) {}
void odrun_end_own(void) {}
void odrun_say(const char *text) { if (write(2, text, strlen(text)) < 0) return; }
#endif
