//! Ciò che un programma scritto in Rust chiede al sistema e che su iOS è vietato: avviare altri programmi e caricare librerie non firmate.
//!
//! Queste funzioni hanno lo stesso nome di quelle del sistema. Il linker le preferisce, quindi la libreria standard e le altre
//! librerie collegate qui dentro le usano senza saperlo, e i loro sorgenti restano quelli originali. A rispondere è l'app.

#![allow(private_interfaces, unreachable_pub, clippy::all)]

use std::cell::Cell;
use std::ffi::{CStr, CString, c_char, c_int, c_void};
use std::ptr::{null, null_mut};
use std::sync::atomic::{AtomicPtr, Ordering};

/// Un programma da avviare. I testi valgono solo durante la chiamata.
#[repr(C)]
pub struct Request {
    pub program: *const c_char,
    /// Terminati da NULL.
    pub arguments: *const *const c_char,
    pub environment: *const *const c_char,
    /// NULL se la cartella è quella di chi chiama.
    pub folder: *const c_char,
    /// Ingresso, uscita ed errori: l'app deve farne una copia prima di tornare. -1 se è chiuso.
    pub files: [c_int; 3],
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Hooks {
    /// Avvia un programma senza aspettarlo. Restituisce il suo numero, oppure l'opposto di un codice `errno`.
    pub spawn: unsafe extern "C" fn(*const Request) -> c_int,
    /// Come `waitpid`, ma con l'opposto di un codice `errno` al posto di -1.
    pub wait: unsafe extern "C" fn(c_int, *mut c_int, c_int) -> c_int,
    /// 0, oppure un codice `errno`.
    pub kill: unsafe extern "C" fn(c_int, c_int) -> c_int,
    /// Carica una libreria e ne restituisce un riferimento. Con un errore scrive la spiegazione, lunga al massimo quanto indicato.
    pub open: unsafe extern "C" fn(*const c_char, *mut c_char, usize) -> *mut c_void,
    /// Un simbolo di una libreria caricata da `open`.
    pub symbol: unsafe extern "C" fn(*mut c_void, *const c_char) -> *mut c_void,
    /// La funzione `dlsym` del sistema, per ciò che non riguarda le librerie caricate da `open`.
    pub system_symbol: unsafe extern "C" fn(*mut c_void, *const c_char) -> *mut c_void,
    /// Il programma che gira in questo thread vuole finire con un codice. Non deve tornare, e l'app deve restare aperta.
    pub leave: unsafe extern "C" fn(c_int),
}

static HOOKS: AtomicPtr<Hooks> = AtomicPtr::new(null_mut());

/// Da chiamare prima di ogni altra cosa: alcune risposte vengono ricordate.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn odk_set_hooks(hooks: *const Hooks) {
    HOOKS.store(Box::into_raw(Box::new(unsafe { *hooks })), Ordering::Release);
}

fn hooks() -> Option<&'static Hooks> {
    unsafe { HOOKS.load(Ordering::Acquire).as_ref() }
}

// Gli stessi numeri su iOS e Linux.
const EPERM: c_int = 1;
const EIO: c_int = 5;
#[cfg(target_vendor = "apple")]
const ENOSYS: c_int = 78;
#[cfg(not(target_vendor = "apple"))]
const ENOSYS: c_int = 38;

unsafe extern "C" {
    #[cfg_attr(target_vendor = "apple", link_name = "__error")]
    #[cfg_attr(not(target_vendor = "apple"), link_name = "__errno_location")]
    fn errno() -> *mut c_int;
}

fn fail(code: c_int) -> c_int {
    unsafe { *errno() = code };
    -1
}

// MARK: Che cosa preparare per il programma

#[derive(Default)]
struct Actions {
    files: Vec<(c_int, c_int)>,
    folder: Option<CString>,
}

/// La struttura del sistema è opaca e grande almeno quanto un puntatore: qui contiene il nostro.
type ActionsRef = *mut *mut Actions;

#[unsafe(no_mangle)]
pub unsafe extern "C" fn posix_spawn_file_actions_init(actions: ActionsRef) -> c_int {
    unsafe { *actions = Box::into_raw(Box::default()) };
    0
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn posix_spawn_file_actions_destroy(actions: ActionsRef) -> c_int {
    unsafe {
        if !(*actions).is_null() {
            drop(Box::from_raw(*actions));
            *actions = null_mut();
        }
    }
    0
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn posix_spawn_file_actions_adddup2(actions: ActionsRef, from: c_int, to: c_int) -> c_int {
    unsafe { (**actions).files.push((from, to)) };
    0
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn posix_spawn_file_actions_addclose(actions: ActionsRef, file: c_int) -> c_int {
    unsafe { (**actions).files.push((-1, file)) };
    0
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn posix_spawn_file_actions_addopen(_: ActionsRef, _: c_int, _: *const c_char, _: c_int, _: u32) -> c_int {
    ENOSYS
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn posix_spawn_file_actions_addchdir_np(actions: ActionsRef, path: *const c_char) -> c_int {
    unsafe { (**actions).folder = Some(CStr::from_ptr(path).to_owned()) };
    0
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn posix_spawnattr_init(attributes: *mut *mut c_void) -> c_int {
    unsafe { *attributes = null_mut() };
    0
}

// Segnali e gruppi di processi qui non esistono.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn posix_spawnattr_destroy(_: *mut c_void) -> c_int { 0 }
#[unsafe(no_mangle)]
pub unsafe extern "C" fn posix_spawnattr_setpgroup(_: *mut c_void, _: c_int) -> c_int { 0 }
#[unsafe(no_mangle)]
pub unsafe extern "C" fn posix_spawnattr_setsigdefault(_: *mut c_void, _: *const c_void) -> c_int { 0 }
#[unsafe(no_mangle)]
pub unsafe extern "C" fn posix_spawnattr_setsigmask(_: *mut c_void, _: *const c_void) -> c_int { 0 }
#[unsafe(no_mangle)]
pub unsafe extern "C" fn posix_spawnattr_setflags(_: *mut c_void, _: i16) -> c_int { 0 }

// MARK: Programmi

#[unsafe(no_mangle)]
pub unsafe extern "C" fn posix_spawnp(
    pid: *mut c_int,
    program: *const c_char,
    actions: *const *mut Actions,
    _: *const c_void,
    arguments: *const *const c_char,
    environment: *const *const c_char,
) -> c_int {
    let Some(hooks) = hooks() else { return ENOSYS };
    let mut request = Request { program, arguments, environment, folder: null(), files: [0, 1, 2] };
    if let Some(actions) = unsafe { actions.as_ref().and_then(|actions| actions.as_ref()) } {
        // Nell'ordine in cui sono state chieste: una può leggere ciò che ha cambiato quella prima.
        for &(from, to) in &actions.files {
            let source = usize::try_from(from).ok().and_then(|from| request.files.get(from).copied()).unwrap_or(from);
            if let Some(file) = usize::try_from(to).ok().and_then(|to| request.files.get_mut(to)) {
                *file = source;
            }
        }
        request.folder = actions.folder.as_ref().map_or(null(), |folder| folder.as_ptr());
    }
    match unsafe { (hooks.spawn)(&request) } {
        number if number > 0 => {
            if !pid.is_null() {
                unsafe { *pid = number };
            }
            0
        }
        0 => EIO,
        code => -code,
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn posix_spawn(
    pid: *mut c_int,
    program: *const c_char,
    actions: *const *mut Actions,
    attributes: *const c_void,
    arguments: *const *const c_char,
    environment: *const *const c_char,
) -> c_int {
    unsafe { posix_spawnp(pid, program, actions, attributes, arguments, environment) }
}

/// Un processo copiato non può esistere: chi lo chiede riceve un errore e lo riferisce.
#[unsafe(no_mangle)]
pub extern "C" fn fork() -> c_int {
    fail(ENOSYS)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn execvp(_: *const c_char, _: *const *const c_char) -> c_int {
    fail(ENOSYS)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn waitpid(pid: c_int, status: *mut c_int, options: c_int) -> c_int {
    let Some(hooks) = hooks() else { return fail(ENOSYS) };
    let mut code = 0;
    let result = unsafe { (hooks.wait)(pid, &mut code, options) };
    if result < 0 {
        return fail(-result);
    }
    if !status.is_null() {
        unsafe { *status = code };
    }
    result
}

/// I segnali per sé stessi fermerebbero l'app.
#[unsafe(no_mangle)]
pub extern "C" fn kill(pid: c_int, signal: c_int) -> c_int {
    match hooks() {
        Some(hooks) if pid > 0 => match unsafe { (hooks.kill)(pid, signal) } {
            0 => 0,
            code => fail(code),
        },
        _ => fail(EPERM),
    }
}

/// LLVM esce così quando trova un errore da cui non sa riprendersi: chiuderebbe l'app.
#[unsafe(no_mangle)]
pub extern "C" fn exit(code: c_int) -> ! {
    if let Some(hooks) = hooks() {
        unsafe { (hooks.leave)(code) };
    }
    loop {
        std::thread::park();
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn _exit(code: c_int) -> ! {
    exit(code)
}

#[unsafe(no_mangle)]
pub extern "C" fn abort() -> ! {
    exit(134)
}

// MARK: Librerie

/// Un riferimento nostro, distinguibile da quelli del sistema.
struct Library {
    mark: u64,
    handle: *mut c_void,
}
const MARK: u64 = 0x6f64_6b5f_7275_7374;

thread_local! { static PROBLEM: Cell<*mut c_char> = const { Cell::new(null_mut()) }; }

fn explain(message: CString) {
    // Il testo deve restare valido finché `dlerror` non viene chiamata di nuovo: qui resta per sempre, e succede di rado.
    PROBLEM.with(|problem| problem.set(message.into_raw()));
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn dlopen(path: *const c_char, _: c_int) -> *mut c_void {
    let Some(hooks) = hooks() else {
        explain(c"libreria non disponibile".to_owned());
        return null_mut();
    };
    // Senza percorso si intende il programma stesso.
    #[cfg(target_vendor = "apple")]
    const SELF: isize = -2;
    #[cfg(not(target_vendor = "apple"))]
    const SELF: isize = 0;
    if path.is_null() {
        return if SELF == 0 { &raw const HOOKS as *mut c_void } else { SELF as *mut c_void };
    }
    let mut message = [0 as c_char; 1024];
    let handle = unsafe { (hooks.open)(path, message.as_mut_ptr(), message.len()) };
    if handle.is_null() {
        message[1023] = 0;
        explain(unsafe { CStr::from_ptr(message.as_ptr()) }.to_owned());
        return null_mut();
    }
    Box::into_raw(Box::new(Library { mark: MARK, handle })) as *mut c_void
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn dlsym(library: *mut c_void, name: *const c_char) -> *mut c_void {
    let Some(hooks) = hooks() else { return null_mut() };
    // La libreria standard cerca così le funzioni che i sistemi più vecchi non hanno.
    if unsafe { CStr::from_ptr(name) } == c"posix_spawn_file_actions_addchdir_np" {
        return posix_spawn_file_actions_addchdir_np as *mut c_void;
    }
    let is_special = (library as isize) >= -5 && (library as isize) <= 0;
    let is_self = std::ptr::eq(library, &raw const HOOKS as *mut c_void);
    if is_special || is_self {
        return unsafe { (hooks.system_symbol)(if is_self { null_mut() } else { library }, name) };
    }
    let known = unsafe { &*(library as *const Library) };
    if known.mark != MARK {
        return unsafe { (hooks.system_symbol)(library, name) };
    }
    let found = unsafe { (hooks.symbol)(known.handle, name) };
    if found.is_null() {
        let name = unsafe { CStr::from_ptr(name) }.to_string_lossy();
        explain(CString::new(format!("manca il simbolo {name}")).unwrap_or_default());
    }
    found
}

#[unsafe(no_mangle)]
pub extern "C" fn dlclose(_: *mut c_void) -> c_int {
    0
}

#[unsafe(no_mangle)]
pub extern "C" fn dlerror() -> *mut c_char {
    PROBLEM.with(|problem| problem.replace(null_mut()))
}

const _: () = assert!(size_of::<Request>() == 48);
