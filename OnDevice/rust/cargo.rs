// Aggiunto da ActionsRunner al programma `cargo`, che diventa così una libreria: vedi OnDevice/rust/build-cargo.sh.

mod host;

/// Esegue cargo come se fosse stato avviato con queste parole. Restituisce il codice di uscita.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn odk_cargo(count: std::ffi::c_int, words: *const *const std::ffi::c_char) -> std::ffi::c_int {
    unsafe { host::set_arguments(count, words) };
    // Un panic non deve attraversare il confine con l'app: il messaggio è già sull'uscita degli errori.
    host::open_outputs();
    let code = std::panic::catch_unwind(|| match GlobalContext::default() {
        Ok(mut gctx) => match cli::main(&mut gctx) {
            Ok(()) => 0,
            Err(error) => odk_explain(error, &mut gctx.shell()),
        },
        Err(error) => odk_explain(error.into(), &mut Shell::new()),
    })
    .unwrap_or(101);
    host::close_outputs();
    code
}

/// Come `cargo::exit_with_error`, ma torna: l'app resta aperta, e così si liberano memoria e file bloccati.
fn odk_explain(CliError { error, exit_code }: CliError, shell: &mut Shell) -> i32 {
    if let Some(error) = &error {
        if let Some(usage) = error.downcast_ref::<clap::Error>() {
            let _ = usage.print();
            return if usage.use_stderr() { 1 } else { 0 };
        }
        cargo::display_error(error, shell);
    }
    exit_code
}
