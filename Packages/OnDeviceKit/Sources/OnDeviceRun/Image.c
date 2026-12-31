// Mette in memoria una libreria Mach-O per arm64 come farebbe il sistema: segmenti, indirizzi, simboli, valori dei thread, tipi di Swift e classi di Objective-C.
#include "OnDeviceRun.h"
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <stdatomic.h>
#include <unistd.h>
#ifdef __APPLE__
#include <malloc/malloc.h>
#endif

#if defined(__aarch64__)

typedef struct { uint32_t magic, cpu, subtype, type, count, size, flags, reserved; } Header;
typedef struct { uint32_t command, size; } Command;
typedef struct { uint32_t command, size; char name[16]; uint64_t address, length, offset, bytes; uint32_t maximum, initial, sections, flags; } Segment;
typedef struct { char name[16], segment[16]; uint64_t address, size; uint32_t offset, align, relocations, count, flags, reserved[3]; } Section;
typedef struct { uint32_t name; uint8_t type, section; uint16_t description; uint64_t value; } Symbol;
typedef struct { void *(*thunk)(void *); uint64_t key, offset; } Variable;

enum { MAX_SEGMENTS = 32, MAX_LIBRARIES = 16, SYMTAB = 2, SEGMENT = 0x19, MAIN = 0x80000028, INFO = 0x22, INFO_ONLY = 0x80000022, CHAINED = 0x80000034, ENCRYPTED = 0x2C, STARTS = 0x26 };

struct odrun_image {
    const uint8_t *file;
    size_t size;
    uint8_t *memory;
    /// Quanto è spostata rispetto agli indirizzi scritti nel file.
    int64_t slide;
    uint64_t base, length, entry;
    int segments;
    Segment segment[MAX_SEGMENTS];
    const Symbol *symbols;
    uint32_t symbolCount, namesSize;
    const char *names;
    odrun_resolver resolver;
    void *context;
    // I valori che ogni thread ha per conto suo.
    pthread_key_t key;
    uint64_t templateStart, templateSize;
    /// Le parti con il codice. Le loro pagine, dalla prima all'ultima, si coprono con istruzioni dell'app: `copy` è ciò che c'era scritto.
    struct Zone { uint8_t *start, *copy, *covered, *starts; size_t size, coveredSize; bool is_added; } code[MAX_SEGMENTS];
    int codes;
    char *message;
    bool failed, is_initialized;
    /// Le variabili globali di Swift con il loro valore di partenza, per eseguire di nuovo un programma che non si può togliere.
    struct Global { uint8_t *place, *start; uint64_t size; } *globals;
    uint32_t globalCount;
    /// I simboli che esporta, per nome: l'indice in `symbols` più uno.
    uint32_t *table, tableSize;
    odrun_image *libraries[MAX_LIBRARIES];
    int libraryCount;
};

static void fail(odrun_image *image, const char *format, ...) {
    if (image->failed) return;
    image->failed = true;
    va_list list;
    va_start(list, format);
    vsnprintf(image->message, 256, format, list);
    va_end(list);
}

/// Un pezzo del file, se c'è tutto.
static const void *part(odrun_image *image, uint64_t offset, uint64_t length) {
    if (offset > image->size || length > image->size - offset) { fail(image, "il file è rovinato"); return NULL; }
    return image->file + offset;
}

/// Un pezzo della memoria, dato l'indirizzo del file.
static uint8_t *at(odrun_image *image, uint64_t address, uint64_t length) {
    if (address < image->base || address - image->base > image->length || length > image->length - (address - image->base)) { fail(image, "il file è rovinato (%llx)", (unsigned long long)address); return NULL; }
    return image->memory + (address - image->base);
}

static uint8_t *at_address(odrun_image *image, uint64_t address) { return at(image, address, 0); }

static const Section *sections(const odrun_image *image, int segment, uint32_t *count) {
    // Le sezioni stanno subito dopo il loro segmento.
    const uint8_t *next = image->file + sizeof(Header);
    for (int seen = 0;;) {
        const Command *command = (const Command *)next;
        if (command->command == SEGMENT && seen++ == segment) { *count = ((const Segment *)next)->sections; return (const Section *)(next + sizeof(Segment)); }
        next += command->size;
    }
}

static const Section *section(const odrun_image *image, const char *name) {
    for (int s = 0; s < image->segments; s++) {
        uint32_t count;
        const Section *list = sections(image, s, &count);
        for (uint32_t i = 0; i < count; i++) if (!strncmp(list[i].name, name, 16)) return &list[i];
    }
    return NULL;
}

void *odrun_section(const odrun_image *image, const char *name, size_t *size) {
    const Section *found = section(image, name);
    *size = found ? found->size : 0;
    return found ? at((odrun_image *)image, found->address, found->size) : NULL;
}

/// Trova le parti con il codice e le pagine che si possono coprire: quelle in cui non ci sono anche dei dati, che altri leggerebbero.
static void find_code(odrun_image *image) {
    uint64_t page = (uint64_t)getpagesize();
    for (int s = 0; s < image->segments && !image->failed; s++) {
        uint32_t count;
        const Section *list = sections(image, s, &count);
        // Stanno vicine e saltano una nell'altra: sono un pezzo solo.
        uint64_t low = ~(uint64_t)0, high = 0;
        for (uint32_t i = 0; i < count; i++) {
            if (!(list[i].flags & 0x80000400) || !list[i].size) continue;
            if (list[i].address < low) low = list[i].address;
            if (list[i].address + list[i].size > high) high = list[i].address + list[i].size;
        }
        if (low >= high) continue;
        uint8_t *code = at(image, low, high - low);
        if (!code) return;
        // La memoria comincia all'inizio di una pagina, ma l'indirizzo scritto nel file può non farlo.
        uint64_t first = (low - image->base) & ~(page - 1), last = (high - image->base + page - 1) & ~(page - 1);
        for (int o = 0; o < image->segments; o++) {
            uint32_t others;
            const Section *other = sections(image, o, &others);
            for (uint32_t i = 0; i < others; i++) {
                uint64_t start = other[i].address - image->base, end = start + other[i].size;
                if (!other[i].size || (start >= low - image->base && end <= high - image->base)) continue;
                if (start < low - image->base && end > first) first = ((low - image->base) + page - 1) & ~(page - 1);
                if (end > high - image->base && start < last) last = (high - image->base) & ~(page - 1);
            }
        }
        image->code[image->codes++] = (struct Zone){.start = code, .size = high - low, .covered = image->memory + first, .coveredSize = last > first ? last - first : 0};
    }
}

static uint8_t *callable(const odrun_image *image, uint8_t *place);
static uint64_t unsignedNumber(const uint8_t **next, const uint8_t *end);

/// Segna le funzioni che non si possono coprire. Il file ne ha l'elenco: quanto dista ognuna da quella prima, a partire dall'inizio del file.
static void find_starts(odrun_image *image, uint32_t offset, uint32_t size) {
    const uint8_t *next = part(image, offset, size), *end = next + size;
    if (!next) return;
    uint8_t *place = image->memory;
    for (int i = 0; i < image->segments; i++) if (!strcmp(image->segment[i].name, "__TEXT")) place += image->segment[i].address - image->base;
    while (next < end) {
        uint64_t distance = unsignedNumber(&next, end);
        if (!distance || distance > image->length || (uint64_t)(place - image->memory) + distance >= image->length) return;
        place += distance;
        if (callable(image, place) == place) continue;
        for (int i = 0; i < image->codes; i++) {
            struct Zone *zone = &image->code[i];
            if (place < zone->start || place >= zone->start + zone->size) continue;
            if (!zone->starts) zone->starts = calloc(zone->size / 32 + 1, 1);
            size_t at = (size_t)(place - zone->start) / 4;
            if (zone->starts) zone->starts[at / 8] |= 1 << at % 8;
        }
    }
}

/// Un indirizzo a cui si può saltare. Il codice che divide la pagina con dei dati non si può coprire: il suo indirizzo si disallinea, e
/// anche così il salto dà un segnale invece di chiudere l'app. L'esecutore non fa differenza.
static uint8_t *callable(const odrun_image *image, uint8_t *place) {
    for (int i = 0; i < image->codes; i++) {
        const struct Zone *zone = &image->code[i];
        if (place < zone->start || place >= zone->start + zone->size || (place >= zone->covered && place < zone->covered + zone->coveredSize)) continue;
        return (uint8_t *)((uint64_t)place | 2);
    }
    return place;
}

static void release_code(odrun_image *image) {
    for (int i = 0; i < image->codes; i++) {
        struct Zone *zone = &image->code[i];
        if (zone->is_added) odrun_remove_code(zone->start);
        if (zone->copy) munmap(zone->copy, zone->size);
        free(zone->starts);
    }
}

/// Da qui in poi il codice si può eseguire.
static void add_code(odrun_image *image) {
    for (int i = 0; i < image->codes && !image->failed; i++) {
        struct Zone *zone = &image->code[i];
        void *copy = mmap(NULL, zone->size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        if (copy == MAP_FAILED) { fail(image, "non c'è abbastanza memoria"); return; }
        zone->copy = copy;
        memcpy(copy, zone->start, zone->size);
        if (zone->coveredSize && !odrun_cover(zone->covered, zone->coveredSize)) { fail(image, "iOS non permette di preparare il codice da eseguire"); return; }
        if (!odrun_add_code(zone->start, zone->size, copy, zone->starts)) { fail(image, "c'è troppo codice"); return; }
        zone->is_added = true;
        char text[96];
        snprintf(text, sizeof text, "esecutore: %zu KB di codice, %zu coperti", zone->size >> 10, zone->coveredSize >> 10);
        odrun_note(text);
    }
}

/// Swift scrive nei dati quanto dista una funzione da lì, e il suo sistema ci salta. Quelle che non si possono coprire diventano disallineate
/// anche così: un numero che indica proprio l'inizio di una di loro non può essere altro.
static void mark_distances(odrun_image *image) {
    // Qui le distanze le legge chi risale le chiamate, e devono restare esatte.
    static const char *const exact[] = {"__eh_frame", "__unwind_info", "__gcc_except_tab", "__init_offsets"};
    for (int z = 0; z < image->codes; z++) {
        const struct Zone *zone = &image->code[z];
        if (!zone->starts) continue;
        for (int s = 0; s < image->segments; s++) {
            uint32_t count;
            const Section *list = sections(image, s, &count);
            for (uint32_t i = 0; i < count; i++) {
                uint32_t kind = list[i].flags & 0xFF;
                // Né codice, né memoria che parte vuota, né testo.
                bool skips = list[i].flags & 0x80000400 || kind == 1 || kind == 2 || kind == 0xC || kind == 0x12;
                for (int e = 0; e < 4; e++) skips |= !strncmp(list[i].name, exact[e], 16);
                if (skips) continue;
                uint8_t *place = at(image, list[i].address, list[i].size);
                if (!place) return;
                // Nei nomi dei tipi una distanza può cominciare a qualunque byte: la annuncia un 7 o un 9 quando porta a una funzione.
                for (uint64_t b = 1; b + 4 <= list[i].size; b++) {
                    if (place[b - 1] != 7 && place[b - 1] != 9) continue;
                    int32_t distance;
                    memcpy(&distance, place + b, 4);
                    uint64_t offset = (uint64_t)(place + b + distance - zone->start);
                    if (offset >= zone->size || offset & 3 || !(zone->starts[offset / 32] >> offset / 4 % 8 & 1)) continue;
                    distance += 2;
                    memcpy(place + b, &distance, 4);
                }
                if (list[i].address & 3) continue;
                for (uint8_t *end = place + (list[i].size & ~(uint64_t)3); place < end; place += 4) {
                    int32_t distance = *(int32_t *)place;
                    uint64_t offset = (uint64_t)(place + distance - zone->start);
                    if (offset < zone->size && !(offset & 3) && zone->starts[offset / 32] >> offset / 4 % 8 & 1) *(int32_t *)place = distance + 2;
                }
            }
        }
    }
}

/// Un'eccezione riparte da un punto in mezzo a una funzione, e a saltarci è il sistema: se la pagina non si può coprire anche quel punto va
/// disallineato. Sta scritto, come distanza dall'inizio della funzione, in una tabella che `__unwind_info` associa a ogni funzione. È un multiplo
/// di quattro, quindi i due bit più bassi sono liberi, e nel primo byte del numero: la sua lunghezza non cambia.
static void mark_landings(odrun_image *image) {
    size_t size, tablesSize;
    const uint8_t *info = odrun_section(image, "__unwind_info", &size);
    uint8_t *tables = odrun_section(image, "__gcc_except_tab", &tablesSize);
    if (!info || !tables || size < 28 || image->failed) return;
    uint32_t head[7];
    memcpy(head, info, sizeof head);
    uint64_t index = head[5], count = head[6];
    if (count < 2 || index > size || count > (size - index) / 12) return;
    // Il primo e l'ultimo indice dicono dove comincia e dove finisce l'elenco: funzione e tabella, a partire dall'inizio del file.
    uint32_t low, high;
    memcpy(&low, info + index + 8, 4);
    memcpy(&high, info + index + (count - 1) * 12 + 8, 4);
    if (low > high || high > size) return;
    for (; low + 8 <= high; low += 8) {
        uint32_t pair[2];
        memcpy(pair, info + low, 8);
        if (pair[0] >= image->length || pair[1] >= image->length) continue;
        uint8_t *function = image->memory + pair[0], *next = image->memory + pair[1], *end = tables + tablesSize;
        if (next < tables || next + 4 > end || *next++ != 0xFF) continue;
        if (*next++ != 0xFF) unsignedNumber((const uint8_t **)&next, end);
        if (next >= end) continue;
        uint8_t format = *next++;
        uint64_t length = unsignedNumber((const uint8_t **)&next, end);
        if ((format != 1 && format != 3) || length > (uint64_t)(end - next)) continue;
        for (end = next + length; next < end;) {
            if (format == 1) { unsignedNumber((const uint8_t **)&next, end); unsignedNumber((const uint8_t **)&next, end); } else { if (end - next < 13) break; next += 8; }
            uint8_t *place = next;
            uint32_t fixed = 0;
            if (format == 3) { memcpy(&fixed, next, 4); next += 4; }
            uint64_t landing = format == 1 ? unsignedNumber((const uint8_t **)&next, end) : fixed;
            if (landing && !(landing & 3) && landing < (uint64_t)(image->memory + image->length - function) && callable(image, function + landing) != function + landing) *place |= 2;
            unsignedNumber((const uint8_t **)&next, end);
        }
    }
}

static uint32_t hash(const char *name) { uint32_t value = 5381; while (*name) value = value * 33 ^ (uint8_t)*name++; return value; }

/// Definito in una sezione, e non una nota per il debugger.
static bool is_defined(const odrun_image *image, const Symbol *symbol) { return !(symbol->type & 0xE0) && (symbol->type & 0x0E) == 0x0E && symbol->name < image->namesSize; }

/// L'elenco può avere centinaia di migliaia di simboli, e si chiede uno per volta.
static void index_symbols(odrun_image *image) {
    uint32_t size = 64;
    while (size < image->symbolCount * 2) size *= 2;
    image->table = calloc(size, 4);
    if (!image->table) return;
    image->tableSize = size;
    for (uint32_t i = 0; i < image->symbolCount; i++) {
        if (!is_defined(image, &image->symbols[i])) continue;
        const char *name = image->names + image->symbols[i].name;
        uint32_t at = hash(name) & (size - 1);
        // Con due uguali vale il primo.
        while (image->table[at] && strcmp(image->names + image->symbols[image->table[at] - 1].name, name)) at = (at + 1) & (size - 1);
        if (!image->table[at]) image->table[at] = i + 1;
    }
}

void *odrun_symbol(const odrun_image *image, const char *name) {
    if (!image->table) return NULL;
    for (uint32_t at = hash(name) & (image->tableSize - 1); image->table[at]; at = (at + 1) & (image->tableSize - 1)) {
        const Symbol *symbol = &image->symbols[image->table[at] - 1];
        if (!strcmp(image->names + symbol->name, name)) {
            uint8_t *place = at_address((odrun_image *)image, symbol->value);
            return place ? callable(image, place) : NULL;
        }
    }
    return NULL;
}

void *odrun_entry(const odrun_image *image) { return image->entry ? callable(image, image->memory + (image->entry - image->base)) : NULL; }

/// - ordinal: -3 per i simboli deboli di C++, che possono stare nella libreria stessa.
static uint64_t bind(odrun_image *image, const char *name, int ordinal, bool optional) {
    if (image->failed) return 0;
    void *found = ordinal == -3 ? odrun_symbol(image, name) : NULL;
    if (!found) found = image->resolver(name, image->context);
    if (!found && ordinal != -3) found = odrun_symbol(image, name);
    // Una che manca può non servire mai: il programma si ferma solo se la usa.
    if (!found && !optional) found = odrun_missing(name);
    return (uint64_t)found;
}

// MARK: Indirizzi

static void chains(odrun_image *image, uint32_t offset, uint32_t size) {
    typedef struct { uint32_t version, starts, imports, symbols, count, format, symbolsFormat; } Fixups;
    const uint8_t *data = part(image, offset, size);
    if (!data || size < sizeof(Fixups)) return;
    const Fixups *head = (const Fixups *)data;
    uint32_t width = head->format == 1 ? 4 : head->format == 2 ? 8 : head->format == 3 ? 16 : 0;
    if (!width || head->symbolsFormat || head->imports > size || head->symbols > size || (uint64_t)head->count * width > size - head->imports || head->starts > size - 4) { fail(image, "il file usa indirizzi in un formato nuovo"); return; }
    uint64_t *targets = calloc(head->count + 1, 8);
    for (uint32_t i = 0; i < head->count && !image->failed; i++) {
        const uint8_t *item = data + head->imports + i * width;
        uint64_t name, addend = 0;
        int ordinal;
        bool weak;
        if (width == 16) {
            uint64_t bits = *(const uint64_t *)item;
            ordinal = (int16_t)bits; weak = bits >> 16 & 1; name = bits >> 32; addend = *(const uint64_t *)(item + 8);
        } else {
            uint32_t bits = *(const uint32_t *)item;
            ordinal = (int8_t)bits; weak = bits >> 8 & 1; name = bits >> 9;
            if (width == 8) addend = (uint64_t)(int64_t)*(const int32_t *)(item + 4);
        }
        if (name >= size - head->symbols) { fail(image, "il file è rovinato"); break; }
        uint64_t found = bind(image, (const char *)data + head->symbols + name, ordinal, weak);
        targets[i] = found ? found + addend : 0;
    }
    const uint32_t *starts = (const uint32_t *)(data + head->starts);
    for (uint32_t s = 0; s < starts[0] && !image->failed; s++) {
        if (!starts[1 + s]) continue;
        typedef struct { uint32_t size; uint16_t page, format; uint64_t offset; uint32_t maximum; uint16_t count, first[]; } __attribute__((packed)) Start;
        const Start *start = (const Start *)(data + head->starts + starts[1 + s]);
        if (start->format != 2 && start->format != 6) { fail(image, "il file usa indirizzi nel formato %d", start->format); break; }
        for (uint32_t p = 0; p < start->count && !image->failed; p++) {
            if (start->first[p] == 0xFFFF) continue;
            uint64_t address = image->base + start->offset + (uint64_t)p * start->page + start->first[p];
            for (;;) {
                uint64_t *place = (uint64_t *)at(image, address, 8);
                if (!place) break;
                uint64_t value = *place;
                if (value >> 63) {
                    uint32_t index = value & 0xFFFFFF;
                    if (index >= head->count) { fail(image, "il file è rovinato"); break; }
                    *place = targets[index] ? targets[index] + (value >> 24 & 0xFF) : 0;
                } else {
                    uint64_t target = (value & 0xFFFFFFFFFull) + (start->format == 6 ? image->base : 0);
                    *place = (uint64_t)callable(image, (uint8_t *)(target + image->slide)) | (value >> 36 & 0xFF) << 56;
                }
                uint32_t next = value >> 51 & 0xFFF;
                if (!next) break;
                address += next * 4;
            }
        }
    }
    free(targets);
}

static uint64_t unsignedNumber(const uint8_t **next, const uint8_t *end) {
    uint64_t value = 0;
    for (int shift = 0; *next < end && shift < 64; shift += 7) { uint8_t byte = *(*next)++; value |= (uint64_t)(byte & 127) << shift; if (!(byte & 128)) break; }
    return value;
}
static int64_t signedNumber(const uint8_t **next, const uint8_t *end) {
    uint64_t value = 0;
    int shift = 0;
    uint8_t byte = 0;
    while (*next < end && shift < 64) { byte = *(*next)++; value |= (uint64_t)(byte & 127) << shift; shift += 7; if (!(byte & 128)) break; }
    if (byte & 64 && shift < 64) value |= ~(uint64_t)0 << shift;
    return (int64_t)value;
}

/// Il formato più vecchio: istruzioni che dicono dove vanno gli indirizzi.
static void opcodes(odrun_image *image, uint32_t offset, uint32_t size, bool rebase, int ordinal) {
    const uint8_t *next = part(image, offset, size), *end = next + size;
    if (!next) return;
    uint64_t address = 0;
    int64_t addend = 0;
    const char *name = "";
    bool weak = false;
    uint64_t target = 0;
    bool known = false;
    #define WRITE do { uint64_t *place = (uint64_t *)at(image, address, 8); if (!place) return; \
        if (rebase) *place = (uint64_t)callable(image, (uint8_t *)(*place + image->slide)); else { if (!known) { target = bind(image, name, ordinal, weak); known = true; } *place = target ? target + addend : 0; } address += 8; } while (0)
    while (next < end && !image->failed) {
        uint8_t byte = *next++, low = byte & 15;
        uint64_t count = 1, skip = 0;
        switch (byte >> 4) {
        case 0: if (rebase) return; continue;
        case 1: if (!rebase) ordinal = low; continue;
        case 2: if (rebase) goto segment; ordinal = (int)unsignedNumber(&next, end); continue;
        case 3: if (rebase) { address += unsignedNumber(&next, end); continue; } ordinal = low ? (int8_t)(0xF0 | low) : 0; known = false; continue;
        case 4:
            if (rebase) { address += low * 8; continue; }
            weak = low & 1; name = (const char *)next; known = false;
            while (next < end && *next) next++;
            next++;
            continue;
        case 5: if (rebase) { count = low; break; } continue;
        case 6: if (rebase) { count = unsignedNumber(&next, end); break; } addend = signedNumber(&next, end); continue;
        case 7:
            if (rebase) { WRITE; address += unsignedNumber(&next, end); continue; }
        segment:
            if (low >= image->segments) { fail(image, "il file è rovinato"); return; }
            address = image->segment[low].address + unsignedNumber(&next, end);
            continue;
        case 8: if (rebase) { count = unsignedNumber(&next, end); skip = unsignedNumber(&next, end); break; } address += unsignedNumber(&next, end); continue;
        case 9: break;
        case 10: WRITE; address += unsignedNumber(&next, end); continue;
        case 11: WRITE; address += low * 8; continue;
        case 12: count = unsignedNumber(&next, end); skip = unsignedNumber(&next, end); break;
        default: fail(image, "il file usa indirizzi in un formato nuovo"); return;
        }
        for (uint64_t i = 0; i < count && !image->failed; i++) { WRITE; address += skip; }
    }
    #undef WRITE
}

// MARK: Valori dei thread

__attribute__((used)) void *odrun_variable(Variable *variable) {
    odrun_image *image = (odrun_image *)variable->key;
    uint8_t *own = pthread_getspecific(image->key);
    if (!own) {
        own = calloc(1, image->templateSize + 16);
        // La parte con un valore di partenza si copia, il resto è zero.
        memcpy(own, image->memory + (image->templateStart - image->base), image->templateSize);
        pthread_setspecific(image->key, own);
    }
    return own + variable->offset;
}

#ifdef __APPLE__
#define NAME(name) "_" #name
#else
#define NAME(name) #name
#endif
void *odrun_variable_thunk(void *variable);
/// Chi chiede un valore del thread si aspetta che cambi solo x0.
__asm__(".text\n.p2align 2\n.globl " NAME(odrun_variable_thunk) "\n" NAME(odrun_variable_thunk) ":\n"
" sub sp, sp, #528\n stp x29, x30, [sp]\n mov x29, sp\n stp x1, x2, [sp, #16]\n stp x3, x4, [sp, #32]\n stp x5, x6, [sp, #48]\n stp x7, x8, [sp, #64]\n stp x9, x10, [sp, #80]\n stp x11, x12, [sp, #96]\n stp x13, x14, [sp, #112]\n str x15, [sp, #128]\n"
" stp q0, q1, [sp, #144]\n stp q2, q3, [sp, #176]\n stp q4, q5, [sp, #208]\n stp q6, q7, [sp, #240]\n stp q16, q17, [sp, #272]\n stp q18, q19, [sp, #304]\n stp q20, q21, [sp, #336]\n stp q22, q23, [sp, #368]\n stp q24, q25, [sp, #400]\n stp q26, q27, [sp, #432]\n stp q28, q29, [sp, #464]\n stp q30, q31, [sp, #496]\n"
" bl " NAME(odrun_variable) "\n"
" ldp q0, q1, [sp, #144]\n ldp q2, q3, [sp, #176]\n ldp q4, q5, [sp, #208]\n ldp q6, q7, [sp, #240]\n ldp q16, q17, [sp, #272]\n ldp q18, q19, [sp, #304]\n ldp q20, q21, [sp, #336]\n ldp q22, q23, [sp, #368]\n ldp q24, q25, [sp, #400]\n ldp q26, q27, [sp, #432]\n ldp q28, q29, [sp, #464]\n ldp q30, q31, [sp, #496]\n"
" ldp x1, x2, [sp, #16]\n ldp x3, x4, [sp, #32]\n ldp x5, x6, [sp, #48]\n ldp x7, x8, [sp, #64]\n ldp x9, x10, [sp, #80]\n ldp x11, x12, [sp, #96]\n ldp x13, x14, [sp, #112]\n ldr x15, [sp, #128]\n ldp x29, x30, [sp]\n add sp, sp, #528\n ret\n");

static void variables(odrun_image *image) {
    const Section *data = section(image, "__thread_data"), *zero = section(image, "__thread_bss");
    if (!data && !zero) return;
    // I due pezzi stanno uno dopo l'altro.
    image->templateStart = data ? data->address : zero->address;
    image->templateSize = (zero ? zero->address + zero->size : data->address + data->size) - image->templateStart;
    if (!at(image, image->templateStart, image->templateSize)) return;
    if (pthread_key_create(&image->key, free)) { fail(image, "non ci sono più posti per i valori dei thread"); return; }
    size_t size;
    Variable *list = odrun_section(image, "__thread_vars", &size);
    for (size_t i = 0; list && i < size / sizeof(Variable); i++) { list[i].thunk = odrun_variable_thunk; list[i].key = (uint64_t)image; }
}

// MARK: Tipi e classi

static void *find(odrun_image *image, const char *name) { return image->resolver(name, image->context); }

/// Il sistema rifiuta due classi con lo stesso nome, ma due programmi possono contenere la stessa libreria: alla seconda si cambia nome.
/// Swift non se ne accorge, perché il nome che usa sta nella descrizione del tipo.
static void rename_class(odrun_image *image, uint64_t *class) {
    static _Atomic int counter;
    void *(*look)(const char *) = find(image, "_objc_lookUpClass");
    // isa, classe madre, due parole di cache e infine le informazioni, dove il nome è la quarta parola.
    uint64_t *own = (uint64_t *)(class[4] & ~(uint64_t)7), *meta = class[0] ? (uint64_t *)(((uint64_t *)class[0])[4] & ~(uint64_t)7) : NULL;
    if (!look || !own || !own[3] || !look((const char *)own[3])) return;
    size_t size = strlen((const char *)own[3]) + 16;
    char *name = malloc(size);
    snprintf(name, size, "%s_%d", (const char *)own[3], atomic_fetch_add(&counter, 1) + 2);
    own[3] = (uint64_t)name;
    if (meta) meta[3] = (uint64_t)name;
}

static void classes(odrun_image *image) {
    size_t size;
    const char **selectors = odrun_section(image, "__objc_selrefs", &size);
    if (selectors && size) {
        const char *(*sel)(const char *) = find(image, "_sel_registerName");
        if (!sel) { fail(image, "manca _sel_registerName"); return; }
        for (size_t i = 0; i < size / 8; i++) selectors[i] = sel(selectors[i]);
    }
    void **list = odrun_section(image, "__objc_classlist", &size);
    size_t count = size / 8, left = count, infoSize;
    if (!list || !count) return;
    void *(*read)(void *, const void *) = find(image, "_objc_readClassPair");
    const void *info = odrun_section(image, "__objc_imageinfo", &infoSize);
    if (!read || !info) { fail(image, "le classi non si possono dichiarare"); return; }
    // Prima quelle da cui le altre derivano.
    bool *done = calloc(count, 1);
    for (size_t before = left + 1; left && left < before;) {
        before = left;
        for (size_t i = 0; i < count; i++) {
            void *parent = ((void **)list[i])[1];
            bool waits = false;
            for (size_t j = 0; j < count; j++) waits |= !done[j] && list[j] == parent;
            if (done[i] || waits) continue;
            rename_class(image, list[i]);
            if (!read(list[i], info)) { fail(image, "una classe non si può dichiarare"); free(done); return; }
            done[i] = true;
            left--;
        }
    }
    free(done);
}

static void types(odrun_image *image) {
    static const char *const known[][2] = {{"__swift5_types", "_swift_registerTypeMetadataRecords"}, {"__swift5_types2", "_swift_registerTypeMetadataRecords"}, {"__swift5_protos", "_swift_registerProtocols"}, {"__swift5_proto", "_swift_registerProtocolConformances"}};
    for (int i = 0; i < 4 && !image->failed; i++) {
        size_t size;
        uint8_t *start = odrun_section(image, known[i][0], &size);
        if (!start || !size) continue;
        void (*add)(const void *, const void *) = find(image, known[i][1]);
        if (!add) { fail(image, "manca %s", known[i][1]); return; }
        add(start, start + size);
    }
}

// MARK: Caricamento

static bool read_commands(odrun_image *image) {
    const Header *head = part(image, 0, sizeof(Header));
    if (!head || head->magic != 0xFEEDFACF || head->cpu != 0x0100000C || (head->subtype & 0xFFFFFF) == 2) { fail(image, "non è una libreria per arm64"); return false; }
    if (head->type != 6 && head->type != 2 && head->type != 8) { fail(image, "non è una libreria né un programma"); return false; }
    if (!part(image, sizeof(Header), head->size)) return false;
    uint64_t low = ~(uint64_t)0, high = 0, entry = 0;
    const uint8_t *next = image->file + sizeof(Header), *end = next + head->size;
    for (uint32_t i = 0; i < head->count; i++) {
        const Command *command = (const Command *)next;
        if (end - next < 8 || command->size < 8 || command->size > end - next) { fail(image, "il file è rovinato"); return false; }
        if (command->command == SEGMENT) {
            const Segment *segment = (const Segment *)next;
            if (image->segments == MAX_SEGMENTS || command->size < sizeof(Segment) || segment->sections > (command->size - sizeof(Segment)) / sizeof(Section) || segment->bytes > segment->length || !part(image, segment->offset, segment->bytes)) { fail(image, "il file è rovinato"); return false; }
            image->segment[image->segments++] = *segment;
            if (strcmp(segment->name, "__PAGEZERO") && segment->length) {
                if (segment->address < low) low = segment->address;
                if (segment->address + segment->length > high) high = segment->address + segment->length;
            }
        } else if (command->command == SYMTAB) {
            const uint32_t *table = (const uint32_t *)(next + 8);
            image->symbols = part(image, table[0], (uint64_t)table[1] * sizeof(Symbol));
            image->names = part(image, table[2], table[3]);
            if (image->failed) return false;
            // L'ultimo nome deve finire dentro al file.
            image->symbolCount = table[3] && !image->names[table[3] - 1] ? table[1] : 0; image->namesSize = table[3];
        } else if (command->command == MAIN) entry = *(const uint64_t *)(next + 8);
        else if (command->command == ENCRYPTED && ((const uint32_t *)next)[4]) { fail(image, "il file è cifrato"); return false; }
        next += command->size;
    }
    if (low >= high || high - low > (uint64_t)1 << 30) { fail(image, "il file è rovinato"); return false; }
    image->base = low; image->length = high - low;
    if (entry) image->entry = low + entry;
    return true;
}

odrun_image *odrun_load(const void *data, size_t size, odrun_resolver resolver, void *context, char *message) {
    message[0] = 0;
    if (!odrun_is_available()) { snprintf(message, 256, "l'esecutore non è disponibile"); return NULL; }
    odrun_image *image = calloc(1, sizeof *image);
    image->file = data; image->size = size; image->resolver = resolver; image->context = context; image->message = message;
    if (read_commands(image)) {
        image->memory = mmap(NULL, image->length, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        if (image->memory == MAP_FAILED) { image->memory = NULL; fail(image, "non c'è abbastanza memoria"); }
    }
    if (!image->failed) {
        index_symbols(image);
        image->slide = (int64_t)((uint64_t)image->memory - image->base);
        for (int i = 0; i < image->segments; i++) if (image->segment[i].bytes) memcpy(image->memory + (image->segment[i].address - image->base), image->file + image->segment[i].offset, image->segment[i].bytes);
        find_code(image);
        const uint8_t *next = image->file + sizeof(Header);
        for (uint32_t i = 0; i < ((const Header *)image->file)->count && !image->failed; i++) {
            const uint32_t *words = (const uint32_t *)next;
            if (words[0] == STARTS && words[1] >= 16) find_starts(image, words[2], words[3]);
            if (words[0] == CHAINED) chains(image, words[2], words[3]);
            if (words[0] == INFO || words[0] == INFO_ONLY) {
                if (words[3]) opcodes(image, words[2], words[3], true, 0);
                if (words[5]) opcodes(image, words[4], words[5], false, 0);
                if (words[7]) opcodes(image, words[6], words[7], false, -3);
                if (words[9]) opcodes(image, words[8], words[9], false, 0);
            }
            next += words[1];
        }
    }
    if (!image->failed) variables(image);
    // Prima si può eseguire, poi si dichiara: il sistema può chiamarne subito delle funzioni.
    if (!image->failed) { mark_distances(image); mark_landings(image); }
    if (!image->failed) add_code(image);
    if (!image->failed) {
        size_t dwarf, compact;
        uintptr_t frames = (uintptr_t)odrun_section(image, "__eh_frame", &dwarf), entries = (uintptr_t)odrun_section(image, "__unwind_info", &compact);
        if (frames || entries) odrun_add_unwinding(image->memory, image->length, (odrun_unwinding){(uintptr_t)image->memory, frames, dwarf, entries, compact});
    }
    if (!image->failed) classes(image);
    if (!image->failed) types(image);
    if (image->failed) {
        release_code(image);
        odrun_remove_unwinding(image->memory);
        if (image->memory) munmap(image->memory, image->length);
        free(image->table);
        free(image);
        return NULL;
    }
    image->message = calloc(1, 256);
    // Chi ha dato il file può liberarlo: dopo servono solo l'elenco delle parti e i nomi.
    size_t head = sizeof(Header) + ((const Header *)image->file)->size, table = image->symbolCount * sizeof(Symbol);
    uint8_t *copy = malloc(head + 8 + table + image->namesSize);
    memcpy(copy, image->file, head);
    uint8_t *symbols = copy + ((head + 7) & ~(size_t)7);
    if (table) { memcpy(symbols, image->symbols, table); memcpy(symbols + table, image->names, image->namesSize); }
    image->file = copy;
    image->symbols = (const Symbol *)symbols;
    image->names = (const char *)(symbols + table);
    return image;
}

static void initialize(void *context) {
    odrun_image *image = context;
    static const char *const arguments[] = {"programma", NULL}, *const none[] = {NULL};
    typedef void (*Initializer)(int, const char *const *, const char *const *, const char *const *, void *);
    size_t size;
    uint32_t *offsets = odrun_section(image, "__init_offsets", &size);
    for (size_t i = 0; offsets && i < size / 4; i++) ((Initializer)callable(image, image->memory + offsets[i]))(1, arguments, none, none, NULL);
    Initializer *list = odrun_section(image, "__mod_init_func", &size);
    for (size_t i = 0; list && i < size / 8; i++) list[i](1, arguments, none, none, NULL);
}

odrun_result odrun_initialize(odrun_image *image) { return odrun_protect(initialize, image); }

// MARK: Programmi

static bool ends(const char *name, size_t length, const char *with) { size_t size = strlen(with); return length > size && !strcmp(name + length - size, with); }
static int by_address(const void *a, const void *b) { uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b; return x < y ? -1 : x > y; }

/// Le variabili globali di Swift (`…vp`, `…vpZ`) e i segni che dicono se hanno già un valore (`…_Wz`). Le altre parti dei dati sono
/// del sistema di Swift, che non deve vederle cambiare.
static void remember(odrun_image *image) {
    static const char *const places[] = {"__data", "__bss", "__common"};
    uint64_t *all = malloc((image->symbolCount + 1) * 8);
    uint32_t count = 0;
    for (uint32_t i = 0; i < image->symbolCount; i++) if (!(image->symbols[i].type & 0xE0) && (image->symbols[i].type & 0x0E) == 0x0E) all[count++] = image->symbols[i].value;
    qsort(all, count, 8, by_address);
    for (uint32_t i = 0; i < image->symbolCount; i++) {
        const Symbol *symbol = &image->symbols[i];
        if (symbol->type & 0xE0 || (symbol->type & 0x0E) != 0x0E || symbol->name >= image->namesSize) continue;
        const char *name = image->names + symbol->name;
        size_t length = strlen(name);
        if (strncmp(name, "_$s", 3) || !(ends(name, length, "vp") || ends(name, length, "vpZ") || ends(name, length, "_Wz"))) continue;
        for (int p = 0; p < 3; p++) {
            const Section *found = section(image, places[p]);
            if (!found || symbol->value < found->address || symbol->value >= found->address + found->size) continue;
            // Arriva fino al simbolo che segue.
            uint32_t low = 0, high = count;
            while (low < high) { uint32_t middle = (low + high) / 2; if (all[middle] > symbol->value) high = middle; else low = middle + 1; }
            uint64_t end = found->address + found->size;
            if (low < count && all[low] < end) end = all[low];
            uint8_t *place = at(image, symbol->value, end - symbol->value);
            if (!place) break;
            if (!(image->globalCount & 63)) image->globals = realloc(image->globals, (image->globalCount + 64) * sizeof *image->globals);
            struct Global global = {place, malloc(end - symbol->value), end - symbol->value};
            memcpy(global.start, place, global.size);
            image->globals[image->globalCount++] = global;
            break;
        }
    }
    free(all);
}

typedef struct { odrun_image *image; int argc; char **argv, **environment; odrun_result result; _Atomic int is_done, users; } Run;

static void leave(Run *run) { if (atomic_fetch_sub(&run->users, 1) == 1) free(run); }

static void *run_main(void *argument) {
    Run *run = argument;
    void *entry = odrun_entry(run->image);
    if (!entry) entry = odrun_symbol(run->image, "_main");
    if (!entry) { run->result.status = ODRUN_TRAPPED; strcpy(run->result.message, "non è un programma"); }
    else {
        static const char *const none[] = {NULL};
        uint64_t arguments[] = {(uint64_t)run->argc, (uint64_t)run->argv, (uint64_t)run->environment, (uint64_t)none};
        run->result = odrun_call(entry, arguments, 4);
        if (run->result.status == ODRUN_DONE) { run->result.status = ODRUN_EXITED; run->result.code = (int)run->result.x[0]; }
    }
    atomic_store(&run->is_done, 1);
    leave(run);
    return NULL;
}

/// Il programma in corso.
static odrun_image *_Atomic active;

/// Le variabili globali del programma in corso, per rimetterle com'erano.
typedef struct { uint8_t *place, *copy; size_t size; } Saved;
void *odrun_save_globals(void) {
    odrun_image *image = atomic_load(&active);
    Saved *all = calloc((MAX_LIBRARIES + 1) * MAX_SEGMENTS + 1, sizeof *all);
    if (!image || !all) { free(all); return NULL; }
    int count = 0;
    for (int l = 0; l <= image->libraryCount; l++) {
        odrun_image *each = l < image->libraryCount ? image->libraries[l] : image;
        for (int i = 0; i < each->segments; i++) {
            const Segment *segment = &each->segment[i];
            if (!(segment->initial & 2) || !segment->length || !strncmp(segment->name, "__DATA_CONST", 16)) continue;
            Saved *one = &all[count];
            *one = (Saved){(uint8_t *)(segment->address + each->slide), malloc(segment->length), segment->length};
            if (one->copy) { memcpy(one->copy, one->place, one->size); count++; }
        }
    }
    return all;
}
void odrun_restore_globals(void *saved, bool applies) {
    for (Saved *one = saved; one && one->place; one++) { if (applies && one->copy) memcpy(one->place, one->copy, one->size); free(one->copy); }
    free(saved);
}

odrun_result odrun_run(odrun_image *image, int argc, char **argv, char **environment, bool (*is_cancelled)(void *), void *context) {
    Run *run = calloc(1, sizeof *run);
    *run = (Run){.image = image, .argc = argc, .argv = argv, .environment = environment, .users = 2};
    odrun_result result = {.status = ODRUN_TRAPPED, .message = "non c'è posto per un altro thread"};
    // Prima le librerie, nell'ordine in cui sono state caricate, e per ultimo il programma.
    for (int l = 0; l <= image->libraryCount; l++) {
        odrun_image *each = l < image->libraryCount ? image->libraries[l] : image;
        for (int i = 0; i < each->codes; i++) odrun_retire_code(each->code[i].start, false);
    }
    for (int l = 0; l <= image->libraryCount; l++) {
        odrun_image *each = l < image->libraryCount ? image->libraries[l] : image;
        if (!each->is_initialized) {
            odrun_result started = odrun_initialize(each);
            if (started.status != ODRUN_DONE) { free(run); odrun_finish(); return started; }
            each->is_initialized = true;
            remember(each);
        } else for (uint32_t i = 0; i < each->globalCount; i++) memcpy(each->globals[i].place, each->globals[i].start, each->globals[i].size);
    }
    atomic_store(&active, image);
    pthread_t thread;
    pthread_attr_t attributes;
    pthread_attr_init(&attributes);
    pthread_attr_setstacksize(&attributes, 16 << 20);
    pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED);
    if (pthread_create(&thread, &attributes, run_main, run)) run->users = 1;
    else {
        bool has_reason = false;
        // Un altro thread può aver chiuso il programma mentre il primo aspetta qualcosa: gli si dà un momento per accorgersene.
        for (int late = 0; !atomic_load(&run->is_done) && late < 200; usleep(1000)) {
            if (odrun_pending(&result)) { has_reason = true; late++; }
            else if (is_cancelled && is_cancelled(context)) { odrun_stop = 1; has_reason = true; late++; result = (odrun_result){.status = ODRUN_CANCELLED}; }
        }
        if (atomic_load(&run->is_done) && !(has_reason && result.status == ODRUN_CANCELLED)) result = run->result;
    }
    pthread_attr_destroy(&attributes);
    for (int l = 0; l <= image->libraryCount; l++) {
        odrun_image *each = l < image->libraryCount ? image->libraries[l] : image;
        for (int i = 0; i < each->codes; i++) odrun_retire_code(each->code[i].start, true);
    }
    odrun_finish();
    atomic_store(&active, NULL);
    leave(run);
    return result;
}

bool odrun_attach(odrun_image *image, odrun_image *library) {
    if (image->libraryCount == MAX_LIBRARIES) return false;
    image->libraries[image->libraryCount++] = library;
    return true;
}

bool odrun_contains(const odrun_image *image, const void *address, void **base) {
    if ((const uint8_t *)address < image->memory || (const uint8_t *)address >= image->memory + image->length) return false;
    *base = image->memory;
    return true;
}

/// Il simbolo più vicino, tra quelli del programma in corso.
bool odrun_name(const void *address, char *name, size_t size) {
    odrun_image *image = atomic_load(&active);
    for (int l = 0; image && l <= image->libraryCount; l++) {
        odrun_image *each = l < image->libraryCount ? image->libraries[l] : image;
        void *base;
        if (!odrun_contains(each, address, &base)) continue;
        uint64_t place = (uint64_t)((int64_t)(uintptr_t)address - each->slide), best = 0;
        const char *found = NULL;
        for (uint32_t i = 0; i < each->symbolCount; i++) {
            const Symbol *symbol = &each->symbols[i];
            if (symbol->type & 0xE0 || (symbol->type & 0x0E) != 0x0E || symbol->name >= each->namesSize || symbol->value > place || symbol->value < best) continue;
            const char *text = each->names + symbol->name;
            if (*text) { best = symbol->value; found = text; }
        }
        // Senza nomi resta la posizione nel file.
        if (found) snprintf(name, size, "%s", found); else snprintf(name, size, "0x%llx", (unsigned long long)place);
        return true;
    }
    return false;
}

static void release(odrun_image *image) {
    release_code(image);
    odrun_remove_unwinding(image->memory);
    if (image->templateSize) pthread_key_delete(image->key);
    munmap(image->memory, image->length);
    for (uint32_t i = 0; i < image->globalCount; i++) free(image->globals[i].start);
    free(image->globals);
    free(image->table);
    free(image->message);
    free((void *)image->file);
    free(image);
}

bool odrun_is_permanent(const odrun_image *image) {
    static const char *const names[] = {"__swift5_types", "__swift5_proto", "__swift5_protos", "__objc_classlist"};
    for (int i = 0; i < 4; i++) { const Section *found = section(image, names[i]); if (found && found->size) return true; }
    return false;
}

void odrun_unload(odrun_image *image) {
    // Quelle di prima si tolgono davvero solo dopo un po': un loro thread potrebbe non essere ancora partito.
    static odrun_image *retired[16];
    static time_t since[16];
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    if (!image || odrun_is_permanent(image)) return;
    pthread_mutex_lock(&lock);
    time_t now = time(NULL);
    int place = 0;
    for (int i = 0; i < 16; i++) {
        if (retired[i] && now - since[i] > 3) { release(retired[i]); retired[i] = NULL; }
        if (!retired[i]) place = i; else if (retired[place] && since[i] < since[place]) place = i;
    }
    if (retired[place]) release(retired[place]);
    retired[place] = image;
    since[place] = now;
    pthread_mutex_unlock(&lock);
}

#else

odrun_image *odrun_load(const void *data, size_t size, odrun_resolver resolver, void *context, char *message) {
    (void)data; (void)size; (void)resolver; (void)context;
    snprintf(message, 256, "serve un processore arm64");
    return NULL;
}
odrun_result odrun_initialize(odrun_image *image) { (void)image; return odrun_call(NULL, NULL, 0); }
bool odrun_is_permanent(const odrun_image *image) { (void)image; return false; }
bool odrun_attach(odrun_image *image, odrun_image *library) { (void)image; (void)library; return false; }
bool odrun_contains(const odrun_image *image, const void *address, void **base) { (void)image; (void)address; (void)base; return false; }
bool odrun_name(const void *address, char *name, size_t size) { (void)address; (void)name; (void)size; return false; }
odrun_result odrun_run(odrun_image *image, int argc, char **argv, char **environment, bool (*is_cancelled)(void *), void *context) {
    (void)image; (void)argc; (void)argv; (void)environment; (void)is_cancelled; (void)context;
    return odrun_call(NULL, NULL, 0);
}
void odrun_unload(odrun_image *image) { (void)image; }
void *odrun_symbol(const odrun_image *image, const char *name) { (void)image; (void)name; return NULL; }
void *odrun_entry(const odrun_image *image) { (void)image; return NULL; }
void *odrun_section(const odrun_image *image, const char *name, size_t *size) { (void)image; (void)name; *size = 0; return NULL; }
#endif

#ifdef __APPLE__
extern char ***_NSGetArgv(void);
extern int *_NSGetArgc(void);
odrun_words odrun_set_arguments(odrun_words words) {
    odrun_words before = {*_NSGetArgv(), *_NSGetArgc()};
    *_NSGetArgv() = words.words;
    *_NSGetArgc() = words.count;
    return before;
}
#else
odrun_words odrun_set_arguments(odrun_words words) { return words; }
#endif

// Chi ha un gestore della memoria suo (jemalloc) si aggiunge a quelli del sistema e insiste finché non è il primo dell'elenco. Il programma
// deve crederci, ma l'app deve continuare con il suo: ognuno vede il proprio elenco.
#ifdef __APPLE__
static void *app_zone(void) { return malloc_default_zone(); }
#else
static void *app_zone(void) { static int zone; return &zone; }
#endif
enum { MAX_ZONES = 16 };
static void *zones[MAX_ZONES];
static int zone_count;
static pthread_mutex_t zone_lock = PTHREAD_MUTEX_INITIALIZER;

// L'elenco si comporta come quello del sistema: chi arriva va in fondo, e il posto di chi va via lo prende l'ultimo.
void odrun_zone_unregister(void *zone) {
    pthread_mutex_lock(&zone_lock);
    for (int i = 0; i < zone_count; i++) if (zones[i] == zone) { zones[i] = zones[--zone_count]; break; }
    pthread_mutex_unlock(&zone_lock);
}
void odrun_zone_register(void *zone) {
    pthread_mutex_lock(&zone_lock);
    bool is_there = !zone || zone_count == MAX_ZONES;
    for (int i = 0; i < zone_count; i++) is_there |= zones[i] == zone;
    if (!is_there) zones[zone_count++] = zone;
    pthread_mutex_unlock(&zone_lock);
}
int odrun_zones(unsigned task, void *reader, void ***list, unsigned *count) {
    (void)task; (void)reader;
    pthread_mutex_lock(&zone_lock);
    *list = zones;
    *count = (unsigned)zone_count;
    pthread_mutex_unlock(&zone_lock);
    return 0;
}
void odrun_forget_zones(void) {
    pthread_mutex_lock(&zone_lock);
    zones[0] = app_zone();
    zone_count = 1;
    pthread_mutex_unlock(&zone_lock);
}
