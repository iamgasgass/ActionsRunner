// Ciò che il programma in corso ha di suo. Mentre lavora un altro avviato da lui (un compilatore, per esempio), uscite e variabili d'ambiente
// dell'app sono dell'altro; il primo però prosegue, e deve continuare a leggere e scrivere le proprie.

static _Atomic int own_files[3] = {-1, -1, -1};
static _Atomic bool has_own;
static char **own_environment;
static pthread_mutex_t own_lock = PTHREAD_MUTEX_INITIALIZER;
/// Tutto ciò che si è creato per le variabili. Chi le ha chieste può tenerle fino alla fine del programma.
typedef struct Block { struct Block *next; char bytes[]; } Block;
static Block *blocks;

static void *new_block(size_t size) {
    Block *block = malloc(sizeof *block + size);
    if (!block) return NULL;
    block->next = blocks;
    blocks = block;
    return block->bytes;
}

static int own_file(int file) {
    int copy = file >= 0 && file < 3 ? atomic_load(&own_files[file]) : -1;
    return copy >= 0 ? copy : file;
}

void odrun_begin_own(void) {
    odrun_end_own();
    for (int i = 0; i < 3; i++) atomic_store(&own_files[i], fcntl(i, F_DUPFD_CLOEXEC, 3));
    pthread_mutex_lock(&own_lock);
    while (blocks) { Block *next = blocks->next; free(blocks); blocks = next; }
    char **now = ENVIRONMENT;
    int count = 0;
    while (now && now[count]) count++;
    own_environment = new_block((size_t)(count + 1) * sizeof(char *));
    int kept = 0;
    for (int i = 0; own_environment && i < count; i++) {
        size_t size = strlen(now[i]) + 1;
        char *text = new_block(size);
        if (text) { memcpy(text, now[i], size); own_environment[kept++] = text; }
    }
    if (own_environment) own_environment[kept] = NULL;
    atomic_store(&has_own, own_environment != NULL);
    pthread_mutex_unlock(&own_lock);
}

/// Le variabili restano fino al prossimo programma: un thread rimasto indietro può leggerle ancora.
void odrun_end_own(void) {
    atomic_store(&has_own, false);
    for (int i = 0; i < 3; i++) { int file = atomic_exchange(&own_files[i], -1); if (file >= 0) close(file); }
}

void odrun_say(const char *text) {
    size_t left = strlen(text);
    while (left) {
        ssize_t done = write(own_file(2), text, left);
        if (done < 0 && errno == EINTR) continue;
        if (done <= 0) return;
        text += done; left -= (size_t)done;
    }
}

// MARK: Variabili

/// Il posto di una variabile, oppure -1. Da chiamare con `own_lock`.
static int own_place(const char *name, size_t length) {
    for (int i = 0; own_environment && own_environment[i]; i++) if (!strncmp(own_environment[i], name, length) && own_environment[i][length] == '=') return i;
    return -1;
}
static bool is_name(const char *name) { return name && *name && !strchr(name, '='); }

static char *own_getenv(const char *name) {
    if (!atomic_load(&has_own)) return getenv(name);
    if (!name) return NULL;
    size_t length = strlen(name);
    pthread_mutex_lock(&own_lock);
    int at = own_place(name, length);
    char *found = at < 0 ? NULL : own_environment[at] + length + 1;
    pthread_mutex_unlock(&own_lock);
    return found;
}
/// Con `own_lock`. Falso se manca la memoria.
static bool own_put(char *text, size_t length) {
    int at = own_place(text, length), count = 0;
    if (at >= 0) { own_environment[at] = text; return true; }
    while (own_environment && own_environment[count]) count++;
    char **wider = new_block((size_t)(count + 2) * sizeof(char *));
    if (!wider) return false;
    if (count) memcpy(wider, own_environment, (size_t)count * sizeof(char *));
    wider[count] = text; wider[count + 1] = NULL;
    own_environment = wider;
    return true;
}
static int own_setenv(const char *name, const char *value, int replaces) {
    if (!atomic_load(&has_own)) return setenv(name, value, replaces);
    if (!is_name(name) || !value) { errno = EINVAL; return -1; }
    size_t length = strlen(name), size = strlen(value) + 1;
    bool done = true;
    pthread_mutex_lock(&own_lock);
    if (replaces || own_place(name, length) < 0) {
        char *text = new_block(length + 1 + size);
        if (text) { memcpy(text, name, length); text[length] = '='; memcpy(text + length + 1, value, size); }
        done = text && own_put(text, length);
    }
    pthread_mutex_unlock(&own_lock);
    // Anche al sistema, le cui funzioni leggono le sue: il fuso orario, per esempio.
    if (done) return setenv(name, value, replaces);
    errno = ENOMEM;
    return -1;
}
static int own_unsetenv(const char *name) {
    if (!atomic_load(&has_own)) return unsetenv(name);
    if (!is_name(name)) { errno = EINVAL; return -1; }
    size_t length = strlen(name);
    pthread_mutex_lock(&own_lock);
    for (int at; (at = own_place(name, length)) >= 0;) do own_environment[at] = own_environment[at + 1]; while (own_environment[at++]);
    pthread_mutex_unlock(&own_lock);
    return unsetenv(name);
}
static int own_putenv(char *text) {
    if (!atomic_load(&has_own)) return putenv(text);
    const char *sign = strchr(text, '=');
    if (!sign) return own_unsetenv(text);
    pthread_mutex_lock(&own_lock);
    bool done = own_put(text, (size_t)(sign - text));
    pthread_mutex_unlock(&own_lock);
    // Il sistema tiene una copia: il programma può riscrivere il suo testo in ogni momento.
    char *name = strndup(text, (size_t)(sign - text));
    if (done && name) setenv(name, sign + 1, 1);
    free(name);
    if (!done) errno = ENOMEM;
    return done ? 0 : -1;
}
static char ***own_place_of_environment(void) {
#ifdef __APPLE__
    return atomic_load(&has_own) ? &own_environment : _NSGetEnviron();
#else
    return atomic_load(&has_own) ? &own_environment : &environ;
#endif
}
