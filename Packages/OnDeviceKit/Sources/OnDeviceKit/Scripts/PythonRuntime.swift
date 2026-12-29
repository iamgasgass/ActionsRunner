import Foundation

/// Python incluso nell'app: una libreria caricata solo quando uno script la chiede (vedi OnDevice/python).
public enum PythonRuntime {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var folder: (library: URL, standard: URL, support: URL)?
    nonisolated(unsafe) private static var loaded: Functions?

    typealias Host = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?
    struct Functions {
        let run: @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>, Host, UnsafeMutableRawPointer?) -> Int32
        let interrupt: @convention(c) () -> Void
        let standard: String
        /// Dove restano pip e i pacchetti già scaricati.
        let support: URL
        /// Le cartelle dell'app che Python deve poter leggere.
        let own: [String]
    }

    /// - library: la libreria dinamica; standard: l'archivio con i moduli scritti in Python; support: una cartella che resta tra una compilazione e l'altra.
    public static func use(library: URL, standard: URL, support: URL) { lock.withLock { folder = (library, standard, support); loaded = nil } }

    static var isAvailable: Bool { lock.withLock { folder.map { FileManager.default.fileExists(atPath: $0.library.path) && FileManager.default.fileExists(atPath: $0.standard.path) } ?? false } }

    static func functions() throws -> Functions {
        try lock.withLock {
            if let loaded { return loaded }
            guard let folder else { throw ShellUnsupported(detail: "il comando python3") }
            guard let handle = dlopen(folder.library.path, RTLD_NOW | RTLD_LOCAL), let run = dlsym(handle, "odk_python_run"), let interrupt = dlsym(handle, "odk_python_interrupt") else {
                throw ShellUnsupported(detail: "python3 (\(dlerror().map { String(cString: $0) } ?? "la libreria non si apre"))")
            }
            let made = Functions(run: unsafeBitCast(run, to: (@convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>, Host, UnsafeMutableRawPointer?) -> Int32).self),
                                 interrupt: unsafeBitCast(interrupt, to: (@convention(c) () -> Void).self), standard: folder.standard.path, support: folder.support, own: [folder.standard.deletingLastPathComponent().path, folder.library.deletingLastPathComponent().path])
            loaded = made
            return made
        }
    }
}
