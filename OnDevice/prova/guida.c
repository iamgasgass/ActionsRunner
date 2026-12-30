// Esegue un programma con OnDeviceRun, fuori dall'app: serve a vedere dove si ferma.
#include "OnDeviceRun.h"
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
static void leave(int code) { odrun_exit(code); }
static void broken(void) { odrun_trap("si è fermato da solo"); }
static int nothing(void) { return 0; }
static void *find(const char *name, void *context) {
    if (!strcmp(name, "_exit") || !strcmp(name, "__exit")) return leave;
    if (!strcmp(name, "_abort")) return broken;
    if (!strcmp(name, "___cxa_atexit") || !strcmp(name, "_atexit") || !strcmp(name, "__tlv_atexit")) return nothing;
    if (!strcmp(name, "_dispatch_main") || !strcmp(name, "_swift_task_asyncMainDrainQueue")) return odrun_wait;
    return dlsym(RTLD_DEFAULT, name + 1);
}
#include <pthread.h>
#include <unistd.h>
void odrun_where(uint64_t);
static odrun_image *loaded;
static void *look(void *unused) { sleep(4); for (int i = 0; i < 60; i++) { usleep(20011); odrun_where((uint64_t)odrun_symbol(loaded, "_LLVMContextCreate")); } printf("fermo\n"); exit(0); }
#include <CoreFoundation/CoreFoundation.h>
static int count; static char **words;
static void *work(void *unused);
int main(int c, char **w) {
    count = c; words = w;
    pthread_t thread; pthread_create(&thread, NULL, work, NULL);
    CFRunLoopAddTimer(CFRunLoopGetMain(), CFRunLoopTimerCreate(NULL, 1e12, 0, 0, 0, NULL, NULL), kCFRunLoopCommonModes);
    CFRunLoopRun();
}
static void *work(void *unused) {
    setbuf(stdout, NULL);
    FILE *file = fopen(words[1], "rb");
    struct stat info; fstat(fileno(file), &info);
    void *data = malloc(info.st_size); fread(data, 1, info.st_size, file);
    char message[256];
    const char *libraries[] = {"/usr/lib/swift/libswiftCore.dylib", "/usr/lib/swift/libswift_Concurrency.dylib", "/usr/lib/swift/libswift_StringProcessing.dylib", "/System/Library/Frameworks/Foundation.framework/Foundation", "/usr/lib/swift/libswiftFoundation.dylib"};
    if (getenv("VOLTE")) for (int i = 0; i < 5; i++) dlopen(libraries[i], RTLD_NOW | RTLD_GLOBAL);
    printf("eccezioni: %d\n", odrun_has_exceptions());
    odrun_image *image = odrun_load(data, info.st_size, find, NULL, message);
    if (!image) { puts(message); exit(1); }
    if (getenv("INIZIO")) { loaded = image; pthread_t t; pthread_create(&t, NULL, look, NULL); odrun_result r = odrun_initialize(image); printf("inizio: stato %d %s\n", r.status, r.message); exit(0); }
    int times = getenv("VOLTE") ? atoi(getenv("VOLTE")) : 1;
    for (int i = 0; i < times; i++) { odrun_result r = odrun_run(image, count - 1, words + 1, (char *[]){NULL}, NULL, NULL); printf("giro %d: stato %d codice %d %s\n", i, r.status, r.code, r.message); }
    exit(0);
}
