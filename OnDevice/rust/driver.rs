// Aggiunto da ActionsRunner a `rustc_driver`, la libreria con tutto il compilatore: vedi OnDevice/rust/build.sh.
//
// Solo per iOS: gli stessi sorgenti compilano anche il compilatore intermedio, che gira sul Mac e i programmi li avvia davvero.

#[cfg(target_os = "ios")]
mod host;

/// Esegue il compilatore come se fosse stato avviato con queste parole, la prima è il suo nome. Restituisce il codice di uscita.
///
/// A differenza di `main` non tocca i segnali, che sono dell'app.
#[cfg(target_os = "ios")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn odk_rustc(count: std::ffi::c_int, words: *const *const std::ffi::c_char) -> std::ffi::c_int {
    static START: std::sync::Once = std::sync::Once::new();
    START.call_once(|| install_ice_hook(DEFAULT_BUG_REPORT_URL, |_| ()));
    unsafe { host::set_arguments(count, words) };
    host::open_outputs();
    let words: Vec<String> = (0..count as usize)
        .map(|index| unsafe { std::ffi::CStr::from_ptr(*words.add(index)) }.to_string_lossy().into_owned())
        .collect();
    let result = catch_fatal_errors(|| compiler_entrypoint(&words, &mut TimePassesCallbacks::default()));
    host::close_outputs();
    // Il codice per un errore interno è già scritto dal gestore dei panic.
    if result.is_ok() { EXIT_SUCCESS } else { EXIT_FAILURE }
}
