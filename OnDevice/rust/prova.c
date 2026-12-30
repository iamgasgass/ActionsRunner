// Carica rustc e cargo come fa l'app e li esegue in un thread uguale ai suoi: prova.c <cartella di pack.sh> <cartella di lavoro>
#include "../../Packages/OnDeviceKit/Sources/OnDeviceRun/include/RustHost.h"
#include <dlfcn.h>
#include <errno.h>
#include <execinfo.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ucontext.h>
#include <unistd.h>

static int no_spawn(const odk_request *request) { printf("  chiede di avviare %s\n", request->program); return -ENOENT; }
static int no_wait(int number, int *status, int options) { return -ECHILD; }
static int no_kill(int number, int signal) { return ESRCH; }
static void *no_open(const char *path, char *message, size_t size) { snprintf(message, size, "%s: non qui", path); return NULL; }
static void *no_symbol(void *library, const char *name) { return NULL; }
static void leave(int code) { printf("  vuole finire con %d\n", code); fflush(stdout); void *frames[40]; backtrace_symbols_fd(frames, backtrace(frames, 40), 1); _exit(90); }

static void on_signal(int number, siginfo_t *info, void *context) {
    ucontext_t *u = context;
    printf("SEGNALE %d codice %d indirizzo %p pc %p sp %p\n", number, info->si_code, info->si_addr, (void *)u->uc_mcontext->__ss.__pc, (void *)u->uc_mcontext->__ss.__sp);
    fflush(stdout);
    void *frames[60] = {(void *)u->uc_mcontext->__ss.__pc, (void *)u->uc_mcontext->__ss.__lr};
    backtrace_symbols_fd(frames, 2 + backtrace_from_fp((void *)u->uc_mcontext->__ss.__fp, frames + 2, 58), 1);
    _exit(91);
}

typedef int (*Main)(int, const char *const *);
static Main load(const char *folder, const char *name, const char *entry) {
    char path[1024];
    snprintf(path, sizeof path, "%s/%s", folder, name);
    void *library = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!library) { printf("%s\n", dlerror()); exit(1); }
    odk_hooks hooks = {no_spawn, no_wait, no_kill, no_open, no_symbol, dlsym, leave};
    ((void (*)(const odk_hooks *))dlsym(library, "odk_set_hooks"))(&hooks);
    printf("caricata %s\n", name);
    return (Main)dlsym(library, entry);
}

typedef struct { Main main; const char *words[16]; int code; } Job;
static void *run(void *context) {
    static char stack[1 << 16];
    stack_t other = {.ss_sp = stack, .ss_size = sizeof stack};
    sigaltstack(&other, NULL);
    Job *job = context;
    int count = 0;
    while (job->words[count]) count++;
    job->code = job->main(count, job->words);
    return NULL;
}
static int perform(Job job) {
    printf("==");
    for (int i = 0; job.words[i]; i++) printf(" %s", job.words[i]);
    printf("\n"); fflush(stdout);
    pthread_t thread; pthread_attr_t attributes;
    pthread_attr_init(&attributes); pthread_attr_setstacksize(&attributes, 16 << 20);
    pthread_create(&thread, &attributes, run, &job);
    pthread_join(thread, NULL);
    printf("== codice %d\n", job.code); fflush(stdout);
    return job.code;
}

int main(int count, char **words) {
    if (count != 3 || chdir(words[2])) return 2;
    struct sigaction action = {.sa_sigaction = on_signal, .sa_flags = SA_SIGINFO | SA_ONSTACK};
    int signals[] = {SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGABRT, SIGSYS};
    for (int i = 0; i < 6; i++) sigaction(signals[i], &action, NULL);
    FILE *file = fopen("bene.rs", "w"); fputs("#[derive(Debug, Clone)] pub struct A { pub n: Vec<String> }\npub fn f(a: &A) -> String { format!(\"{a:?} {}\", a.n.iter().map(|x| x.len()).sum::<usize>()) }\n", file); fclose(file);
    file = fopen("male.rs", "w"); fputs("pub fn f() -> i32 { mancante }\n", file); fclose(file);
    char root[1100]; snprintf(root, sizeof root, "--sysroot=%s/rust", words[2]);
    // Prima solo rustc, così se una delle due non si carica l'altra si prova lo stesso.
    Main rustc = load(words[1], "libodkrustc.dylib", "odk_rustc");
    int bad = 0;
    bad += perform((Job){rustc, {"rustc", "-vV"}}) != 0;
    for (int i = 0; i < 3; i++) {
        bad += perform((Job){rustc, {"rustc", root, "--edition=2021", "--crate-type=rlib", "--target=aarch64-apple-ios", "-Copt-level=3", "bene.rs"}}) != 0;
        bad += perform((Job){rustc, {"rustc", root, "--edition=2021", "--crate-type=rlib", "male.rs"}}) != 1;
    }
    bad += access("libbene.rlib", F_OK) != 0;
    Main cargo = load(words[1], "libodkcargo.dylib", "odk_cargo");
    bad += perform((Job){cargo, {"cargo", "--version"}}) != 0;
    bad += perform((Job){rustc, {"rustc", "-vV"}}) != 0;
    printf("%d errori\n", bad);
    return bad != 0;
}
