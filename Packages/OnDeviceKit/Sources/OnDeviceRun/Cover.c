// Come entrare nel codice da leggere su un iPhone. Chi ha un puntatore a una sua funzione ci salta, e il salto deve dare un segnale da cui
// l'esecutore riparte. Ma il kernel di iOS, quando qualcuno salta dove non c'è codice firmato, chiude l'app e basta (XNU,
// `handle_user_abort` e `csm_code_signing_violation`). Allora a quegli indirizzi si mettono pagine firmate, quelle qui sotto, che stanno nel
// file dell'app e contengono solo istruzioni non valide: eseguirle è permesso, e il segnale arriva. libffi e il sistema di Objective-C
// fanno la stessa cosa con le loro funzioni create al momento.
#include "OnDeviceRun.h"

#if defined(__aarch64__) && !defined(__arm64e__)
#include <stdio.h>
#include <sys/mman.h>
#include <unistd.h>

enum { BLOCK = 256 << 10, INVALID = 0x0D1E };

#ifdef __APPLE__
#include <mach/mach.h>
extern const uint8_t odrun_block[];
__asm__(".section __TEXT,__odrun,regular,pure_instructions\n.globl _odrun_block\n.p2align 14\n_odrun_block:\n.fill 65536, 4, 0x0D1E\n.text\n");

bool odrun_cover(void *start, size_t size) {
    size_t page = (size_t)getpagesize();
    if (((uintptr_t)start | size) & (page - 1)) return false;
    for (size_t done = 0; done < size; done += BLOCK) {
        vm_address_t place = (vm_address_t)start + done;
        vm_prot_t now = 0, maximum = 0;
        kern_return_t result = vm_remap(mach_task_self(), &place, size - done < BLOCK ? size - done : BLOCK, 0, VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE,
                                        mach_task_self(), (vm_address_t)odrun_block, FALSE, &now, &maximum, VM_INHERIT_SHARE);
        if (result != KERN_SUCCESS || !(now & VM_PROT_EXECUTE)) {
            char text[96];
            snprintf(text, sizeof text, "esecutore: le pagine dell'app non si possono usare due volte (%d, %d)", result, now);
            odrun_note(text);
            return false;
        }
    }
    return true;
}
#else
bool odrun_cover(void *start, size_t size) {
    size_t page = (size_t)getpagesize();
    if (((uintptr_t)start | size) & (page - 1)) return false;
    for (size_t i = 0; i < size / 4; i++) ((uint32_t *)start)[i] = INVALID;
    return !mprotect(start, size, PROT_READ | PROT_EXEC);
}
#endif
#else
bool odrun_cover(void *start, size_t size) { (void)start; (void)size; return false; }
#endif
