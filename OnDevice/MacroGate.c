// libOnDeviceMacros.dylib: il compilatore la crede la libreria che esegue le macro, e passa qui i messaggi. Le macro dei pacchetti le esegue
// l'app (`MacroHost` in OnDeviceKit), che per il resto chiama la libreria di Xcode: qui c'è solo il punto in cui i due si incontrano.
#include <stdbool.h>
#include <stddef.h>

typedef bool (*handler)(const char *input, ptrdiff_t length, char **output, ptrdiff_t *outputLength);
__attribute__((visibility("default"))) handler ondevice_macro_handler;

__attribute__((visibility("default"))) bool swift_inproc_plugins_handle_message(const char *input, ptrdiff_t length, char **output, ptrdiff_t *outputLength) {
    return ondevice_macro_handler ? ondevice_macro_handler(input, length, output, outputLength) : true;
}
