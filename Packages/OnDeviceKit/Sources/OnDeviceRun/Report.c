// Il registro di una compilazione: a che punto era e, se l'app si chiude per un errore, dove. Si legge alla riapertura.
#ifndef __APPLE__
#define _GNU_SOURCE
#endif
#include "OnDeviceRun.h"
#include <dlfcn.h>
#include <execinfo.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#ifdef __APPLE__
#include <sys/ucontext.h>
#else
#include <ucontext.h>
#endif

static _Atomic int report = -1;
static const int others[] = {SIGABRT, SIGSYS, SIGFPE};
static struct sigaction before[NSIG];

static void add(const char *text, size_t size) {
    int file = atomic_load(&report);
    while (file >= 0 && size) {
        ssize_t done = write(file, text, size);
        if (done <= 0) return;
        text += done; size -= (size_t)done;
    }
}

void odrun_note(const char *text) {
    char line[1024];
    int size = snprintf(line, sizeof line, "%s\n", text);
    if (size >= (int)sizeof line) { size = sizeof line - 1; line[size - 1] = '\n'; }
    if (size > 0) add(line, (size_t)size);
}

/// Un indirizzo come lo si può ritrovare nel file: libreria, distanza dal suo inizio e funzione più vicina.
static void add_place(const char *name, uintptr_t address) {
    Dl_info info = {0};
    char line[512];
    if (address && dladdr((void *)address, &info) && info.dli_fname) {
        const char *file = strrchr(info.dli_fname, '/');
        snprintf(line, sizeof line, "%s %s+0x%lx %.200s", name, file ? file + 1 : info.dli_fname, (unsigned long)(address - (uintptr_t)info.dli_fbase), info.dli_sname ? info.dli_sname : "");
    } else snprintf(line, sizeof line, "%s 0x%lx", name, (unsigned long)address);
    odrun_note(line);
}

void odrun_record(int number, siginfo_t *info, void *context) {
    static atomic_flag once = ATOMIC_FLAG_INIT;
    // Uno solo: gli altri thread possono fermarsi per conseguenza del primo.
    if (atomic_load(&report) < 0 || atomic_flag_test_and_set(&once)) return;
    ucontext_t *u = context;
    uintptr_t pc = 0, lr = 0, sp = 0;
    void *frames[48];
    int count = 0;
#if defined(__APPLE__) && defined(__aarch64__)
    pc = (uintptr_t)u->uc_mcontext->__ss.__pc; lr = (uintptr_t)u->uc_mcontext->__ss.__lr; sp = (uintptr_t)u->uc_mcontext->__ss.__sp;
#elif defined(__aarch64__)
    pc = u->uc_mcontext.pc; lr = u->uc_mcontext.regs[30]; sp = u->uc_mcontext.sp;
#else
    (void)u;
#endif
    char line[256], thread[64] = "";
    pthread_getname_np(pthread_self(), thread, sizeof thread);
    snprintf(line, sizeof line, "%s segnale %d, codice %d, indirizzo 0x%lx, pila 0x%lx, thread «%s»", ODRUN_CRASHED, number, info ? info->si_code : 0, info ? (unsigned long)info->si_addr : 0, (unsigned long)sp, thread);
    odrun_note(line);
    if (pc) { add_place("pc", pc); add_place("lr", lr); }
    // Per ultimo: con una pila rovinata può sbagliare a sua volta, e ciò che è già scritto resta.
#if defined(__APPLE__) && defined(__aarch64__)
    if (__builtin_available(iOS 14, macOS 11, *)) count = backtrace_from_fp((void *)u->uc_mcontext->__ss.__fp, frames, 48);
#endif
    if (!count) count = backtrace(frames, 48);
    for (int i = 0; i < count; i++) { snprintf(line, sizeof line, "%d", i); add_place(line, (uintptr_t)frames[i]); }
}

static pthread_key_t spare_key;
static void drop_spare(void *memory) {
    stack_t none = {.ss_flags = SS_DISABLE, .ss_size = MINSIGSTKSZ};
    sigaltstack(&none, NULL);
    free(memory);
}
static void make_spare_key(void) { pthread_key_create(&spare_key, drop_spare); }

void odrun_guard_thread(void) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, make_spare_key);
    if (pthread_getspecific(spare_key)) return;
    enum { SIZE = 128 << 10 };
    stack_t spare = {.ss_sp = malloc(SIZE), .ss_size = SIZE};
    if (!spare.ss_sp) return;
    if (sigaltstack(&spare, NULL)) { free(spare.ss_sp); return; }
    pthread_setspecific(spare_key, spare.ss_sp);
}

static void on_signal(int number, siginfo_t *info, void *context) {
    odrun_record(number, info, context);
    struct sigaction *next = &before[number];
    if (next->sa_flags & SA_SIGINFO) { next->sa_sigaction(number, info, context); return; }
    if (next->sa_handler != SIG_DFL && next->sa_handler != SIG_IGN) { next->sa_handler(number); return; }
    signal(number, SIG_DFL);
    raise(number);
}

bool odrun_report_to(const char *path) {
    int file = path ? open(path, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND | O_CLOEXEC, 0600) : -1;
    int old = atomic_exchange(&report, file);
    if (old >= 0) close(old);
    if (file < 0) return false;
    // Prepara chi gestisce gli altri errori, che scrive qui quelli non suoi.
    odrun_is_available();
    // La prima volta carica una libreria: dentro a un segnale non si potrebbe.
    void *frame[1];
    backtrace(frame, 1);
    for (int i = 0; i < 3; i++) {
        struct sigaction now, action = {0};
        if (sigaction(others[i], NULL, &now) || ((now.sa_flags & SA_SIGINFO) && now.sa_sigaction == on_signal)) continue;
        action.sa_sigaction = on_signal; action.sa_flags = SA_SIGINFO | SA_ONSTACK; sigemptyset(&action.sa_mask);
        before[others[i]] = now;
        sigaction(others[i], &action, NULL);
    }
    return true;
}
