import Foundation
import OnDeviceRun

/// I programmi che altri programmi avviano, eseguiti dentro all'app: iOS non permette di crearne di veri.
///
/// Ingresso, uscite, cartella corrente e ambiente sono di tutta l'app, quindi ne lavora uno alla volta. Chi ne avvia un altro resta in
/// sospeso sotto di lui, come in una pila: quando il secondo finisce, il primo ritrova tutto come l'aveva lasciato.
final class ProcessTable: @unchecked Sendable {
    /// Un programma da avviare.
    struct Launch: Sendable {
        var program: String
        /// Il primo è il nome del programma.
        var arguments: [String]
        var environment: [String: String]
        var folder: String?
    }

    /// Come si esegue un programma.
    struct Program: Sendable {
        /// Vero se può avviarne altri. Il compilatore C e il linker non lo fanno, e non leggono nemmeno l'ambiente: quello dell'app resta com'è, perché
        /// chi li ha avviati intanto prosegue e lo legge.
        var startsOthers: Bool
        /// Restituisce il codice di uscita. `isCancelled` va chiesto ogni tanto.
        var run: @Sendable (Launch, _ isCancelled: @escaping @Sendable () -> Bool) -> Int32
    }

    private final class Entry: @unchecked Sendable {
        let number: Int32
        let launch: Launch, program: Program
        /// Chi lo ha avviato: può partire solo quando è lui in cima alla pila.
        let parent: Entry?
        var files: [Int32]
        var saved: Context?
        var isKilled = false
        /// Come lo scrive `waitpid`.
        var status: Int32?
        init(_ number: Int32, _ launch: Launch, _ program: Program, parent: Entry?, files: [Int32]) {
            self.number = number; self.launch = launch; self.program = program; self.parent = parent; self.files = files
        }
    }

    /// Ciò che un programma cambia per tutta l'app.
    private struct Context { let files: [Int32], folder: String, environment: [String: String]? }

    private let condition = NSCondition()
    private var entries: [Int32: Entry] = [:], stack: [Entry] = [], last: Int32 = 1_000_000, isStopped = false
    private let find: @Sendable (Launch) -> Program?

    /// - find: il programma con quel nome o percorso, se c'è.
    init(find: @escaping @Sendable (Launch) -> Program?) { self.find = find }

    // MARK: Da chi avvia

    /// Avvia un programma senza aspettarlo. Restituisce il suo numero, oppure l'opposto di un codice `errno`.
    /// - files: ingresso, uscita ed errori, di cui si fa una copia. Un numero negativo significa chiuso.
    func spawn(_ launch: Launch, files: [Int32]) -> Int32 {
        guard let program = find(launch) else { return -ENOENT }
        if let folder = launch.folder, !ProjectPaths.isDirectory(URL(fileURLWithPath: folder)) { return -ENOENT }
        condition.lock()
        defer { condition.unlock() }
        // Tra quelli in corso, solo il più recente che può avviarne altri sta davvero lavorando.
        let parent = stack.lastIndex { $0.program.startsOthers }
        // Se ne ha già avviato uno, i numeri da 0 a 2 adesso sono dell'altro: i suoi sono stati messi da parte.
        let own = parent.flatMap { $0 + 1 < stack.count ? stack[$0 + 1].saved?.files : nil }
        // Un programma vero non eredita le altre: qui se le trova aperte, ma nessuno gliene dice il numero.
        let copies = files.map { file in file < 0 ? -1 : fcntl(file < 3 ? own?[Int(file)] ?? file : file, F_DUPFD_CLOEXEC, 3) }
        guard zip(files, copies).allSatisfy({ $0 < 0 || $1 >= 0 }) else { copies.filter { $0 >= 0 }.forEach { close($0) }; return -EMFILE }
        guard !isStopped else { copies.filter { $0 >= 0 }.forEach { close($0) }; return -EAGAIN }
        last += 1
        let entry = Entry(last, launch, program, parent: parent.map { stack[$0] }, files: copies)
        entries[last] = entry
        let thread = Thread { [self] in
            Self.listenToSignals()
            odrun_guard_thread()
            perform(entry)
        }
        thread.stackSize = 16 << 20
        thread.name = "programma \(last)"
        thread.start()
        return last
    }

    /// Come `waitpid`, con l'opposto di un codice `errno` al posto di -1.
    func wait(_ number: Int32, options: Int32) -> (result: Int32, status: Int32) {
        condition.lock()
        defer { condition.unlock() }
        guard let entry = entries[number] else { return (-ECHILD, 0) }
        while entry.status == nil {
            if options & WNOHANG != 0 { return (0, 0) }
            condition.wait()
        }
        // Un altro thread può averlo già aspettato.
        guard entries.removeValue(forKey: number) != nil else { return (-ECHILD, 0) }
        return (number, entry.status!)
    }

    func kill(_ number: Int32) -> Int32 {
        condition.lock()
        defer { condition.unlock() }
        guard let entry = entries[number] else { return ESRCH }
        entry.isKilled = true
        condition.broadcast()
        return 0
    }

    /// Il programma in corso vuole finire subito, da un thread qualunque dei suoi. Il thread che lo dice non deve più fare niente.
    func leave(_ code: Int32) {
        condition.lock()
        let entry = stack.last
        condition.unlock()
        if let entry { finish(entry, status: Self.exited(code)) }
    }

    /// Chiede a tutti di fermarsi e non ne avvia più.
    func stop() {
        condition.lock()
        isStopped = true
        entries.values.forEach { $0.isKilled = true }
        condition.broadcast()
        condition.unlock()
    }

    /// Il programma che sta lavorando.
    var current: Launch? { condition.lock(); defer { condition.unlock() }; return stack.last?.launch }

    /// Vero se qualcuno sta ancora lavorando.
    var isBusy: Bool { condition.lock(); defer { condition.unlock() }; return !stack.isEmpty }

    // MARK: Esecuzione

    /// Un thread eredita i segnali bloccati da chi lo crea, e Dispatch li blocca tutti. A rustc e cargo ne serve uno per svegliare chi aspetta
    /// il proprio turno: senza, ogni programma finirebbe con un secondo di ritardo e lascerebbe un thread fermo per sempre.
    private static func listenToSignals() {
        var signals = sigset_t()
        sigemptyset(&signals)
        sigaddset(&signals, SIGUSR1)
        pthread_sigmask(SIG_UNBLOCK, &signals, nil)
    }

    static func exited(_ code: Int32) -> Int32 { (code & 0xFF) << 8 }
    private static let killed: Int32 = 9

    private func isKilled(_ entry: Entry) -> Bool { condition.lock(); defer { condition.unlock() }; return entry.isKilled }

    private func perform(_ entry: Entry) {
        condition.lock()
        while !entry.isKilled, stack.last !== entry.parent { condition.wait() }
        guard !entry.isKilled else {
            entry.files.filter { $0 >= 0 }.forEach { close($0) }
            entry.status = Self.killed
            condition.broadcast()
            condition.unlock()
            return
        }
        BuildLog.note("\(stack.count) avvio \((entry.launch.program as NSString).lastPathComponent) \(entry.launch.arguments.dropFirst().prefix(6).joined(separator: " "))")
        enter(entry)
        stack.append(entry)
        condition.unlock()
        BuildLog.note("uscite, cartella e ambiente pronti")
        let code = entry.program.run(entry.launch) { [self] in isKilled(entry) }
        finish(entry, status: isKilled(entry) ? Self.killed : Self.exited(code))
    }

    private func finish(_ entry: Entry, status: Int32) {
        condition.lock()
        defer { condition.unlock() }
        // Può averlo già fatto `leave`.
        guard entry.status == nil else { return }
        BuildLog.note("\(stack.count - 1) fine \((entry.launch.program as NSString).lastPathComponent), codice \(status >> 8 & 0xFF)")
        // Chi finisce lascia indietro, come nel sistema, ciò che aveva avviato senza aspettarlo.
        while let top = stack.last {
            stack.removeLast()
            restore(top)
            top.status = top === entry ? status : Self.killed
            if top === entry { break }
        }
        condition.broadcast()
    }

    private func enter(_ entry: Entry) {
        fflush(nil)
        let fm = FileManager.default
        entry.saved = Context(files: (0...2).map { fcntl(Int32($0), F_DUPFD_CLOEXEC, 3) }, folder: fm.currentDirectoryPath, environment: entry.program.startsOthers ? ProcessInfo.processInfo.environment : nil)
        BuildLog.note("uscite dell'app \(entry.saved!.files)")
        for (index, file) in entry.files.enumerated() {
            if file >= 0 { dup2(file, Int32(index)); close(file) } else {
                // Chiuso davvero, il numero andrebbe al primo file aperto da chiunque.
                let nothing = open("/dev/null", O_RDWR)
                if nothing >= 0 { dup2(nothing, Int32(index)); close(nothing) }
            }
        }
        entry.files = []
        BuildLog.note("uscite del programma")
        if let folder = entry.launch.folder { _ = fm.changeCurrentDirectoryPath(folder) }
        if entry.saved!.environment != nil { Self.set(entry.launch.environment) }
    }

    private func restore(_ entry: Entry) {
        guard let saved = entry.saved else { return }
        entry.saved = nil
        // Chi aspetta la fine dell'uscita la vede quando si chiude l'ultima copia.
        fflush(nil)
        for (index, file) in saved.files.enumerated() where file >= 0 { dup2(file, Int32(index)); close(file) }
        _ = FileManager.default.changeCurrentDirectoryPath(saved.folder)
        if let environment = saved.environment { Self.set(environment) }
    }

    /// Le variabili con cui è partita l'app.
    private static let own = ProcessInfo.processInfo.environment

    /// Quelle dell'app restano: LiveContainer e il sistema ci tengono le sue cartelle, e le rileggono mentre un programma lavora. Un programma le può
    /// cambiare per sé, tranne la cartella dell'app e quella dei file temporanei: in altre non si può scrivere.
    static func variables(_ wanted: [String: String], over own: [String: String]) -> [String: String] {
        own.merging(wanted.filter { !["HOME", "TMPDIR", "CFFIXED_USER_HOME"].contains($0.key) && !$0.key.hasPrefix("LC_HOME") && !$0.key.hasPrefix("LP_HOME") && !$0.key.isEmpty && !$0.key.contains("=") }) { $1 }
    }

    private static func set(_ wanted: [String: String]) {
        let now = ProcessInfo.processInfo.environment, wanted = variables(wanted, over: own)
        for key in now.keys where wanted[key] == nil { unsetenv(key) }
        for (key, value) in wanted where now[key] != value { setenv(key, value, 1) }
    }
}

extension ProcessTable.Launch {
    init(_ request: odk_request) {
        func list(_ start: UnsafePointer<UnsafePointer<CChar>?>?) -> [String] {
            guard var next = start else { return [] }
            var result: [String] = []
            while let word = next.pointee { result.append(String(cString: word)); next += 1 }
            return result
        }
        let pairs = list(request.environment).compactMap { entry in entry.firstIndex(of: "=").map { (String(entry[..<$0]), String(entry[entry.index(after: $0)...])) } }
        self.init(program: request.program.map { String(cString: $0) } ?? "", arguments: list(request.arguments), environment: Dictionary(pairs, uniquingKeysWith: { $1 }), folder: request.folder.map { String(cString: $0) })
    }
}
