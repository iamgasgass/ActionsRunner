import Foundation
import OnDeviceRun
#if os(iOS)
import os
#endif

/// Il registro della compilazione in corso, che resta se l'app si chiude all'improvviso.
enum BuildLog {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var path: String?

    static func open(_ file: URL) {
        lock.withLock {
            guard path != file.path else { return }
            path = odrun_report_to(file.path) ? file.path : nil
            watchExceptions
        }
    }

    static func close() { lock.withLock { path = nil; _ = odrun_report_to(nil) } }

    static func note(_ text: String) {
        let time = String(format: "%.3f", ProcessInfo.processInfo.systemUptime)
        #if os(iOS) && !targetEnvironment(simulator)
        odrun_note("\(time) \(os_proc_available_memory() >> 20) MB · \(text)")
        #else
        odrun_note("\(time) \(text)")
        #endif
    }

    #if canImport(Darwin)
    nonisolated(unsafe) private static var previous: (@convention(c) (NSException) -> Void)?
    #endif
    /// Un'eccezione di Objective-C chiude l'app senza dire perché: il segnale che segue non ne contiene il motivo.
    private static let watchExceptions: Void = {
        #if canImport(Darwin)
        previous = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler { exception in
            odrun_note("eccezione \(exception.name.rawValue): \(exception.reason ?? "")")
            BuildLog.previous?(exception)
        }
        #endif
    }()
}
