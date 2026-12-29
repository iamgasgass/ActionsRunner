// API C sopra al clang contenuto in ToolchainKit: C, C++, Objective-C e Objective-C++ nello stesso processo dell'app.
#ifndef ONDEVICE_CLANG_SHIM_H
#define ONDEVICE_CLANG_SHIM_H

#ifdef __cplusplus
extern "C" {
#endif

/// Una compilazione: un solo file sorgente, con gli argomenti del comando `clang` (senza argv[0]).
typedef struct {
  int argc;
  const char *const *argv;
  /// Diagnostica di questo file, in formato testo.
  const char *logPath;
  /// Scritto alla fine: 0 riuscito, 1 errore di compilazione, 127 non partito.
  int result;
} odc_clang_job;

/// Esegue `count` compilazioni su al massimo `threads` thread e ritorna quando sono finite tutte.
/// Non va chiamata mentre lavorano `otc_frontend` o `otc_link`.
void odc_clang(odc_clang_job *jobs, int count, int threads);

#ifdef __cplusplus
}
#endif

#endif
