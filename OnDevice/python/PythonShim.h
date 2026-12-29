#ifndef ODK_PYTHON_SHIM_H
#define ODK_PYTHON_SHIM_H

/// Risponde a una richiesta di Python (JSON) con un testo creato da `malloc`, che questa libreria libera.
typedef char *(*odk_python_host)(void *context, const char *request);

/// Esegue un programma Python dentro al processo e restituisce il suo codice di uscita, o -1 se Python non parte.
/// `library` è l'archivio della libreria standard, `request` un file JSON (vedi avvio.py).
/// Un programma Python può avviarne un altro: in quel caso si chiama dallo stesso thread, e lavora in un interprete suo.
int odk_python_run(const char *library, const char *request, odk_python_host host, void *context);

/// Ferma il programma in esecuzione, da un altro thread.
void odk_python_interrupt(void);

#endif
