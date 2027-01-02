import CryptoKit
import Foundation
import OnDeviceRun

/// Esegue un programma per arm64, che iOS non lascerebbe avviare, dentro all'app: il codice lo legge OnDeviceRun.
///
/// Uno alla volta, perché uscite, cartella corrente e variabili d'ambiente sono di tutta l'app.
enum ProgramRunner {
    struct Outcome {
        let code: Int32
        let output: Data
        let error: Data
    }

    static var isAvailable: Bool { odrun_is_available() }

    private static let lock = NSLock()
    /// Il sistema non sa dimenticare i tipi di Swift: questi programmi restano in memoria e si eseguono di nuovo.
    nonisolated(unsafe) private static var kept: [String: ProgramImages] = [:]
    nonisolated(unsafe) private static var current: ProgramImages?
    /// Il percorso del programma in corso, per chi se lo chiede.
    nonisolated(unsafe) private static var path = ""

    /// Vero per un file Mach-O, anche con più processori.
    static func isProgram(_ head: Data) -> Bool {
        guard head.count > 8 else { return false }
        let magic = head.prefix(4).map { $0 }
        // La stessa sequenza inizia i file .class di Java, dove però segue una versione molto più alta del numero di processori.
        return magic == [0xCF, 0xFA, 0xED, 0xFE] || (magic == [0xCA, 0xFE, 0xBA, 0xBE] && head.dropFirst(4).prefix(3).allSatisfy { $0 == 0 } && head[head.startIndex + 7] < 20)
    }

    /// La parte per arm64 di un file con più processori.
    static func slice(_ data: Data) -> Data? {
        func number(_ offset: Int) -> Int { data.dropFirst(offset).prefix(4).reduce(0) { $0 << 8 | Int($1) } }
        guard data.prefix(4).elementsEqual([0xCA, 0xFE, 0xBA, 0xBE]) else { return data }
        for index in 0..<min(number(4), 20) {
            let entry = 8 + index * 20, offset = number(entry + 8), size = number(entry + 12)
            guard number(entry) == 0x0100000C, number(entry + 4) & 0xFFFFFF != 2 else { continue }
            guard offset > 0, size > 0, offset + size <= data.count else { return nil }
            return Data(data.dropFirst(offset).prefix(size))
        }
        return nil
    }

    /// - scratch: una cartella per i file temporanei.
    static func run(_ file: URL, arguments: [String], environment: [String: String], folder: URL, input: Data = Data(), scratch: URL) throws -> Outcome {
        let name = file.lastPathComponent
        func unsupported(_ why: String) -> ShellUnsupported { ShellUnsupported(detail: "il programma \(name) (\(why))") }
        guard isAvailable else { throw unsupported("serve un processore arm64") }
        while !lock.lock(before: Date().addingTimeInterval(0.25)) { try Cancellation.check() }
        defer { lock.unlock() }

        let program: ProgramImages
        do { program = try ProgramImages.open(file, reusing: &kept) } catch let error as ProgramImages.Failure { throw unsupported(error.why) }
        let image = program.main
        current = program
        defer { current = nil; if !program.isPermanent { program.close() } }

        let fm = FileManager.default, names = ["in", "out", "err"].map { scratch.appendingPathComponent("\(UUID().uuidString).\($0)") }
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { for url in names { try? fm.removeItem(at: url) } }
        try input.write(to: names[0])
        for url in names.dropFirst() { try Data().write(to: url) }

        path = file.path
        let result = try inside(folder: folder, environment: environment, files: names.map(\.path), arguments: [file.path] + arguments) { count, words in
            odrun_run(image, count, words, words + Int(count) + 1, { _ in Cancellation.isRequested }, nil)
        }
        try Cancellation.check()
        let output = (try? Data(contentsOf: names[1])) ?? Data()
        var error = (try? Data(contentsOf: names[2])) ?? Data()
        switch Int(result.status) {
        case ODRUN_EXITED: return Outcome(code: result.code, output: output, error: error)
        case ODRUN_CANCELLED: throw CancellationError()
        default:
            let text = MacroHost.problem(result) ?? "si è fermato"
            // Una funzione che qui non esiste, e non un errore del programma.
            if text.hasPrefix("usa ") { throw unsupported(text) }
            error.append(Data("\(name): \(text)\n".utf8))
            return Outcome(code: 134, output: output, error: error)
        }
    }

    /// Per la tabella dei processi, che ha già preparato uscite, cartella e ambiente: restituisce il codice di uscita.
    static func run(_ file: URL, arguments: [String], isCancelled: @escaping @Sendable () -> Bool) -> Int32 {
        // Come lo scriverebbe un compilatore: chi legge i messaggi riconosce il motivo.
        func refuse(_ why: String, code: Int32 = 126) -> Int32 {
            BuildLog.note("\(file.lastPathComponent): \(why)")
            odrun_say("error: \(file.lastPathComponent): \(why)\n")
            return code
        }
        guard isAvailable else { return refuse("serve un processore arm64") }
        // Non si aspetta: potrebbe essere proprio quel programma ad averlo chiesto.
        guard lock.try() else { return refuse("un programma appena compilato non può avviarne un altro") }
        defer { lock.unlock() }
        do {
            let program = try ProgramImages.open(file, reusing: &kept)
            current = program
            path = file.path
            defer { current = nil; if !program.isPermanent { program.close() } }
            let context = Unmanaged.passRetained(Cancelled(ask: isCancelled))
            defer { context.release() }
            var code: Int32 = 130
            _ = withArguments(arguments) { count, words in
                let result = odrun_run(program.main, count, words, words + Int(count) + 1, { Unmanaged<Cancelled>.fromOpaque($0!).takeUnretainedValue().ask() }, context.toOpaque())
                switch Int(result.status) {
                case ODRUN_EXITED: code = result.code
                case ODRUN_CANCELLED: break
                // Qui, dove i suoi errori sono ancora i suoi: può essersi fermato mentre lavorava un compilatore.
                default: code = refuse(MacroHost.problem(result) ?? "si è fermato", code: 134)
                }
                return result
            }
            return code
        } catch let error as ProgramImages.Failure { return refuse(error.why) } catch { return refuse(OnDeviceError.describe(error)) }
    }

    private final class Cancelled { let ask: @Sendable () -> Bool; init(ask: @escaping @Sendable () -> Bool) { self.ask = ask } }

    /// Prepara ciò che un programma trova quando parte, e rimette tutto com'era.
    private static func inside(folder: URL, environment: [String: String], files: [String], arguments: [String], _ body: (Int32, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> odrun_result) throws -> odrun_result {
        let fm = FileManager.default, place = fm.currentDirectoryPath
        guard fm.changeCurrentDirectoryPath(folder.path) else { throw OnDeviceError("La cartella \(folder.lastPathComponent) non si apre.") }
        defer { _ = fm.changeCurrentDirectoryPath(place) }
        // La cartella dell'app e quella dei file temporanei restano le sue: in altre non si può scrivere.
        let values = environment.filter { !["HOME", "TMPDIR"].contains($0.key) && !$0.key.contains("=") && !$0.key.isEmpty }
        let old = values.keys.map { key in (key, getenv(key).map { String(cString: $0) }) }
        for (key, value) in values { setenv(key, value, 1) }
        defer { for (key, value) in old { if let value { setenv(key, value, 1) } else { unsetenv(key) } } }

        fflush(nil)
        let saved = (0...2).map { dup(Int32($0)) }
        for (index, file) in files.enumerated() {
            let handle = open(file, index == 0 ? O_RDONLY : O_WRONLY | O_APPEND)
            if handle >= 0 { dup2(handle, Int32(index)); close(handle) }
        }
        defer {
            fflush(nil)
            for (index, handle) in saved.enumerated() where handle >= 0 { dup2(handle, Int32(index)); close(handle) }
        }

        return withArguments(arguments, body)
    }

    private static func withArguments(_ arguments: [String], _ body: (Int32, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> odrun_result) -> odrun_result {
        odrun_forget_zones()
        ProgramSymbols.forgetInput()
        defer { ProgramSymbols.forgetInput() }
        // Le parole restano in memoria: un thread del programma potrebbe leggerle dopo la fine. Dopo gli argomenti viene l'ambiente, vuoto.
        let words = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: arguments.count + 2)
        for (index, word) in arguments.enumerated() { words[index] = strdup(word) }
        words[arguments.count] = nil
        words[arguments.count + 1] = nil
        let mine = CommandLine.arguments
        CommandLine.arguments = arguments
        defer { CommandLine.arguments = mine }
        let before = odrun_set_arguments(odrun_words(words: words, count: Int32(arguments.count)))
        defer { _ = odrun_set_arguments(before) }
        odrun_begin_own()
        defer { odrun_end_own() }
        return body(Int32(arguments.count), words)
    }

    #if canImport(Darwin)
    /// Per `dladdr`: il sistema non conosce i file che non ha caricato lui.
    static func describe(_ address: UnsafeRawPointer?, _ info: UnsafeMutablePointer<Dl_info>?) -> Int32 {
        guard let address, let info else { return 0 }
        guard let (name, base) = current?.owner(of: address) else { return dladdr(address, info) }
        info.pointee = Dl_info(dli_fname: name, dli_fbase: base, dli_sname: nil, dli_saddr: nil)
        return 1
    }
    #endif

    /// Per `_NSGetExecutablePath`.
    static func copyPath(to buffer: UnsafeMutablePointer<CChar>?, _ size: UnsafeMutablePointer<UInt32>?) -> Int32 {
        let text = Array(path.utf8CString)
        guard let size else { return -1 }
        guard let buffer, size.pointee >= text.count else { size.pointee = UInt32(text.count); return -1 }
        text.withUnsafeBufferPointer { buffer.update(from: $0.baseAddress!, count: text.count) }
        return 0
    }
}

/// Le funzioni che un programma trova al posto di quelle del sistema.
enum ProgramSymbols {
    private static func pointer<T>(_ function: T) -> UnsafeMutableRawPointer { unsafeBitCast(function, to: UnsafeMutableRawPointer.self) }

    /// Chi le usa deve fermare sé stesso e non l'app.
    static let stops: [String: UnsafeMutableRawPointer] = {
        let exit: @convention(c) (Int32) -> Void = { odrun_exit($0) }
        let abort: @convention(c) () -> Void = { odrun_trap("si è fermato da solo") }
        let end = pointer(exit), stop = pointer(abort)
        return ["_exit": end, "__exit": end, "__Exit": end, "_quick_exit": end, "_abort": stop, "_raise": stop, "_kill": stop, "_pthread_kill": stop]
    }()

    private static let replaced: [String: UnsafeMutableRawPointer] = {
        let nothing: @convention(c) () -> Int = { 0 }
        let wait: @convention(c) () -> Void = { odrun_wait() }
        let place: @convention(c) (UnsafeMutablePointer<CChar>?, UnsafeMutablePointer<UInt32>?) -> Int32 = { ProgramRunner.copyPath(to: $0, $1) }
        // Le uscite servono anche al programma che viene dopo.
        let shut: @convention(c) (Int32) -> Int32 = { $0 > 2 ? close($0) : 0 }
        let shutFile: @convention(c) (UnsafeMutablePointer<FILE>?) -> Int32 = { file in
            guard let file else { return -1 }
            return fileno(file) > 2 ? fclose(file) : fflush(file)
        }
        let empty = pointer(nothing)
        var result = stops
        // Le funzioni da chiamare alla fine le chiamerebbe l'app, quando si chiude. I segnali servono all'esecutore.
        for name in ["_atexit", "___cxa_atexit", "___cxa_thread_atexit", "__tlv_atexit", "_signal", "_sigaction", "_sigaltstack", "_setrlimit"] { result[name] = empty }
        for name in ["_dispatch_main", "_swift_task_asyncMainDrainQueue"] { result[name] = pointer(wait) }
        result["__NSGetExecutablePath"] = pointer(place)
        #if canImport(Darwin)
        let owner: @convention(c) (UnsafeRawPointer?, UnsafeMutablePointer<Dl_info>?) -> Int32 = { ProgramRunner.describe($0, $1) }
        result["_dladdr"] = pointer(owner)
        #endif
        // Un programma con un gestore della memoria suo lo metterebbe al posto di quello dell'app.
        let add: @convention(c) (UnsafeMutableRawPointer?) -> Void = { odrun_zone_register($0) }, remove: @convention(c) (UnsafeMutableRawPointer?) -> Void = { odrun_zone_unregister($0) }
        let all: @convention(c) (UInt32, UnsafeMutableRawPointer?, UnsafeMutablePointer<UnsafeMutablePointer<UnsafeMutableRawPointer?>?>?, UnsafeMutablePointer<UInt32>?) -> Int32 = { odrun_zones($0, $1, $2, $3) }
        result["_malloc_zone_register"] = pointer(add)
        result["_malloc_zone_unregister"] = pointer(remove)
        result["_malloc_get_all_zones"] = pointer(all)
        for name in ["_close", "_close$NOCANCEL"] { result[name] = pointer(shut) }
        result["_fclose"] = pointer(shutFile)
        // Qui un programma non ne può avviare un altro.
        for name in ["_fork", "_vfork", "_posix_spawn", "_posix_spawnp", "_execv", "_execve", "_execvp", "_execl", "_execlp", "_execle", "_system", "_popen"] { result[name] = odrun_missing(name) }
        return result
    }()

    /// Le funzioni con cui un programma ne avvia altri, quando c'è chi li esegue: vedi `RustLibrary`.
    static let starters = ["posix_spawn", "posix_spawnp", "posix_spawn_file_actions_init", "posix_spawn_file_actions_destroy", "posix_spawn_file_actions_adddup2", "posix_spawn_file_actions_addclose",
                           "posix_spawn_file_actions_addopen", "posix_spawn_file_actions_addchdir_np", "posix_spawnattr_init", "posix_spawnattr_destroy", "posix_spawnattr_setpgroup", "posix_spawnattr_setsigdefault",
                           "posix_spawnattr_setsigmask", "posix_spawnattr_setflags", "waitpid", "wait4", "kill", "fork", "execvp", "dlopen", "dlsym", "dlclose", "dlerror"]
    nonisolated(unsafe) private static var started: [String: UnsafeMutableRawPointer] = [:]
    private static let startedLock = NSLock()
    /// Con un elenco vuoto i programmi tornano a non poterne avviare.
    static func setStarters(_ functions: [String: UnsafeMutableRawPointer]) {
        func function<T>(_ name: String, _ type: T.Type) -> T? { functions[name].map { unsafeBitCast($0, to: type) } }
        typealias Actions = UnsafeMutablePointer<UnsafeMutableRawPointer?>?
        var forks = false
        if let prepare = function("posix_spawn_file_actions_init", (@convention(c) (Actions) -> Int32).self), let destroy = function("posix_spawn_file_actions_destroy", (@convention(c) (Actions) -> Int32).self),
           let copy = function("posix_spawn_file_actions_adddup2", (@convention(c) (Actions, Int32, Int32) -> Int32).self), let shut = function("posix_spawn_file_actions_addclose", (@convention(c) (Actions, Int32) -> Int32).self),
           let move = function("posix_spawn_file_actions_addchdir_np", (@convention(c) (Actions, UnsafePointer<CChar>?) -> Int32).self), functions["posix_spawnp"] != nil, functions["waitpid"] != nil, functions["wait4"] != nil, functions["execvp"] != nil {
            var all = odrun_starters()
            all.actions_init = prepare; all.actions_destroy = destroy; all.actions_dup2 = copy; all.actions_close = shut; all.actions_chdir = move
            all.spawnp = unsafeBitCast(functions["posix_spawnp"], to: type(of: all.spawnp)); all.waitpid = unsafeBitCast(functions["waitpid"], to: type(of: all.waitpid))
            all.wait4 = unsafeBitCast(functions["wait4"], to: type(of: all.wait4)); all.execvp = unsafeBitCast(functions["execvp"], to: type(of: all.execvp))
            odrun_set_starters(&all)
            forks = true
        } else { odrun_set_starters(nil) }
        startedLock.withLock { started = Dictionary(uniqueKeysWithValues: functions.map { ("_" + $0, $1) }); canFork = forks }
    }
    /// Vero se i programmi possono chiedere una copia di sé con cui avviarne un altro.
    nonisolated(unsafe) private static var canFork = false

    /// - isMacro: una macro lavora per il compilatore che la usa, e ha le sue uscite e il suo ambiente.
    static func address(of symbol: UnsafePointer<CChar>, isMacro: Bool = false) -> UnsafeMutableRawPointer? {
        if !isMacro, let found = odrun_own_function(symbol) { return found }
        if let found = startedLock.withLock({ canFork ? odrun_fork_function(symbol) ?? started[String(cString: symbol)] : started[String(cString: symbol)] }) { return found }
        if let found = replaced[String(cString: symbol)] { return found }
        // Nei file i nomi hanno un trattino basso in più. Tra le librerie già caricate può esserci swift-syntax.
        return dlsym(UnsafeMutableRawPointer(bitPattern: -2), symbol.pointee == CChar(UInt8(ascii: "_")) ? symbol + 1 : symbol)
    }

    /// Dimentica ciò che è stato letto in anticipo dall'ingresso di un altro programma.
    static func forgetInput() {
        clearerr(stdin)
        #if canImport(Darwin)
        fpurge(stdin)
        #endif
    }
}
