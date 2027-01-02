import Foundation

/// Spazio per gli interpreti di script, che si richiamano da soli: una funzione dentro l'altra, `make` che avvia `sh` che avvia `make`.
/// I thread delle attività in background ne hanno solo 512 KB, e finirli chiude l'app.
enum DeepStack {
    private static let needed = 4 << 20

    /// Esegue `body` su un thread con molto spazio, e aspetta. Se quello di adesso basta già, lo usa.
    static func run<T>(_ body: @escaping () throws -> T) throws -> T {
        guard size < needed else { return try body() }
        let job = Job(body), flag = Cancellation.Flag(), done = DispatchSemaphore(value: 0)
        let thread = Thread {
            Cancellation.current = flag
            job.start()
            done.signal()
        }
        thread.stackSize = 32 << 20
        thread.name = "script"
        thread.qualityOfService = Thread.current.qualityOfService
        thread.start()
        // Si aspetta sempre la fine, anche dopo un'interruzione: chi ha chiamato poi riusa gli stessi file.
        while done.wait(timeout: .now() + 0.2) == .timedOut { if Cancellation.isRequested { flag.cancel() } }
        return try job.result!.get()
    }

    /// Lo usa un thread alla volta: il semaforo li separa.
    private final class Job<T>: @unchecked Sendable {
        private let body: () throws -> T
        private(set) var result: Result<T, Error>?
        init(_ body: @escaping () throws -> T) { self.body = body }
        func start() { result = Result(catching: body) }
    }

    private static var size: Int {
        #if canImport(Darwin)
        return pthread_get_stacksize_np(pthread_self())
        #else
        // Solo per i test: i thread che hanno già spazio si riconoscono dal nome.
        return ["script", "python"].contains(Thread.current.name) ? needed : 0
        #endif
    }
}

/// Se chi ha avviato la compilazione l'ha interrotta. `Task.isCancelled` da solo non basta: in un thread a parte è sempre falso.
enum Cancellation {
    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var isOn = false
        func cancel() { lock.withLock { isOn = true } }
        var isCancelled: Bool { lock.withLock { isOn } }
    }
    private static let key = "odk.annullamento"

    static var current: Flag? {
        get { Thread.current.threadDictionary[key] as? Flag }
        set { Thread.current.threadDictionary[key] = newValue }
    }
    static var isRequested: Bool { Task.isCancelled || current?.isCancelled ?? false }
    static func check() throws { if isRequested { throw CancellationError() } }
}
