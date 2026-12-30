import Foundation
import OnDeviceRun

/// Una libreria scritta in Rust che fa da programma, come il compilatore: contiene `OnDevice/rust/host.rs`, che gira a noi ciò che iOS vieta.
struct RustLibrary: @unchecked Sendable {
    /// Come si caricano le macro procedurali, che il compilatore ha appena creato e nessuno ha firmato.
    struct Plugins: Sendable {
        var open: @Sendable (_ path: String) throws -> UnsafeMutableRawPointer
        var symbol: @Sendable (_ library: UnsafeMutableRawPointer, _ name: String) -> UnsafeMutableRawPointer?
    }

    typealias Main = @convention(c) (Int32, UnsafePointer<UnsafePointer<CChar>?>?) -> Int32
    private let main: Main
    /// Le funzioni che la libreria offre anche ai programmi appena compilati, che così ne avviano altri allo stesso modo.
    let starters: [String: UnsafeMutableRawPointer]

    /// Le funzioni in C non possono portarsi dietro niente: chi risponde è uno solo per tutta l'app.
    private static let lock = NSLock()
    nonisolated(unsafe) private static var current: (table: ProcessTable, plugins: Plugins)?
    private static var answering: (table: ProcessTable, plugins: Plugins)? { lock.withLock { current } }

    static var currentTable: ProcessTable? { answering?.table }

    /// Le librerie dell'app che qualcuno ha riaperto.
    nonisolated(unsafe) private static var own: Set<UnsafeMutableRawPointer> = []

    /// La crittografia di cargo riapre la libreria in cui sta, per non farla togliere dalla memoria. È dell'app, firmata e già caricata: la dà il sistema.
    static func loaded(_ path: String) -> UnsafeMutableRawPointer? {
        guard let handle = dlopen(path, RTLD_LAZY | RTLD_NOLOAD) else { return nil }
        lock.withLock { _ = own.insert(handle) }
        return handle
    }

    /// Da qui in poi le richieste vanno a `table`.
    static func answer(with table: ProcessTable, plugins: Plugins) { lock.withLock { current = (table, plugins) } }

    /// - entry: la funzione da cui parte, con gli argomenti di `main`.
    init(_ file: URL, entry: String) throws {
        // Le altre librerie dell'app non devono trovare qui le loro funzioni di sistema.
        BuildLog.note("carico \(file.lastPathComponent)")
        guard let handle = dlopen(file.path, RTLD_NOW | RTLD_LOCAL) else { throw OnDeviceError("\(file.lastPathComponent) non si carica: \(dlerror().map { String(cString: $0) } ?? "")") }
        guard let start = dlsym(handle, entry), let set = dlsym(handle, "odk_set_hooks") else { throw OnDeviceError("\(file.lastPathComponent) non contiene \(entry).") }
        // All'avvio di un programma in Rust lo fa la sua libreria standard, qui no: scrivere a chi ha già smesso di leggere chiuderebbe l'app.
        signal(SIGPIPE, SIG_IGN)
        main = unsafeBitCast(start, to: Main.self)
        starters = Dictionary(uniqueKeysWithValues: ProgramSymbols.starters.compactMap { name in dlsym(handle, name).map { (name, $0) } })
        BuildLog.note("caricata \(file.lastPathComponent)")
        var hooks = odk_hooks(
            spawn: { request in
                guard let request, let table = RustLibrary.answering?.table else { return -ENOSYS }
                let files = request.pointee.files, launch = ProcessTable.Launch(request.pointee)
                BuildLog.note("chiede \((launch.program as NSString).lastPathComponent)")
                let number = table.spawn(launch, files: [files.0, files.1, files.2])
                if number < 0 { BuildLog.note("rifiutato: errore \(-number)") }
                return number
            },
            wait: { number, status, options in
                guard let table = RustLibrary.answering?.table else { return -ENOSYS }
                let end = table.wait(number, options: options)
                status?.pointee = end.status
                return end.result
            },
            kill: { number, _ in RustLibrary.answering?.table.kill(number) ?? ENOSYS },
            open: { path, message, size in
                do {
                    guard let path, let plugins = RustLibrary.answering?.plugins else { return nil }
                    BuildLog.note("apre \((String(cString: path) as NSString).lastPathComponent)")
                    return try RustLibrary.loaded(String(cString: path)) ?? plugins.open(String(cString: path))
                } catch {
                    if let message, size > 0 { strncpy(message, OnDeviceError.describe(error), size - 1); message[size - 1] = 0 }
                    return nil
                }
            },
            symbol: { library, name in
                guard let library, let name else { return nil }
                if RustLibrary.lock.withLock({ RustLibrary.own.contains(library) }) { return dlsym(library, name) }
                return RustLibrary.answering?.plugins.symbol(library, String(cString: name))
            },
            system_symbol: { library, name in
                guard let name else { return nil }
                BuildLog.note("cerca \(String(cString: name))")
                return odrun_system_symbol(library, name)
            },
            leave: { code in RustLibrary.answering?.table.leave(code) })
        unsafeBitCast(set, to: (@convention(c) (UnsafePointer<odk_hooks>?) -> Void).self)(&hooks)
    }

    /// Per la tabella dei processi.
    var program: ProcessTable.Program {
        .init(startsOthers: true) { [main] launch, _ in
            let words = launch.arguments.map { strdup($0) }
            defer {
                words.forEach { free($0) }
                Self.returnMemory()
            }
            return (words.map { UnsafePointer($0) } + [nil]).withUnsafeBufferPointer { main(Int32(words.count), $0.baseAddress) }
        }
    }

    /// Un processo vero, finendo, restituisce la memoria. Qui resterebbe da parte per il programma dopo, e con centinaia di pacchetti sarebbe sempre di più.
    private static func returnMemory() {
        #if canImport(Darwin)
        malloc_zone_pressure_relief(nil, 0)
        #else
        if let trim = dlsym(nil, "malloc_trim") { _ = unsafeBitCast(trim, to: (@convention(c) (Int) -> Int32).self)(0) }
        #endif
    }
}
