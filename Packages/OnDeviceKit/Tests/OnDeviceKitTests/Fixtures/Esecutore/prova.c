// Funzioni compilate per arm64 come le compila il motore: le prove le copiano in una zona di memoria non eseguibile e le fanno leggere all'esecutore.
// clang -target arm64-apple-macos14.0 -O1 -fno-stack-protector -ffreestanding -c prova.c
typedef unsigned long u64;
typedef struct {
    void (*sort)(void *, u64, u64, int (*)(const void *, const void *));
    int (*format)(char *, u64, const char *, ...);
    int (*thread)(void **, const void *, void *(*)(void *), void *);
    int (*join)(void *, void **);
    void (*quit)(int);
    const char *pattern;
    int value;
} Table;
#define EXPORT __attribute__((noinline, used))
EXPORT static int compare(const void *a, const void *b) { return *(const int *)a - *(const int *)b; }
EXPORT static void *worker(void *p) { Table *t = p; for (int i = 0; i < 100000; i++) __atomic_fetch_add(&t->value, 1, __ATOMIC_RELAXED); return (void *)77; }
EXPORT static double mix(double a, float b, int c, double *d) { double s = a * b + c; for (int i = 0; i < 4; i++) s += d[i] * d[i]; return s; }
EXPORT static void *leaving(void *p) { ((Table *)p)->quit(43); return 0; }
int program(Table *t, char *out) {
    volatile int list[50];
    for (int i = 0; i < 50; i++) list[i] = (i * 7919) % 101;
    t->sort((void *)list, 50, 4, compare);
    int ok = 1;
    for (int i = 1; i < 50; i++) ok &= list[i - 1] <= list[i];
    void *th[4], *r = 0;
    for (int i = 0; i < 4; i++) t->thread(&th[i], 0, worker, t);
    for (int i = 0; i < 4; i++) t->join(th[i], &r);
    double d[4]; for (int i = 0; i < 4; i++) d[i] = i + 1;
    return t->format(out, 200, t->pattern, ok, t->value, (int)(long)r, mix(1.5, 2.5f, 3, d));
}
int leaves(Table *t) { t->quit(42); return 0; }
int leavesThread(Table *t) { void *th; t->thread(&th, 0, leaving, t); for (volatile int i = 0;; i++) {} }
int crash(int *p) { return *p; }
int trap(void) { __builtin_trap(); }
int nativeCrash(Table *t) { t->sort((void *)16, 5, 4, compare); return 1; }
u64 fib(u64 n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); }
