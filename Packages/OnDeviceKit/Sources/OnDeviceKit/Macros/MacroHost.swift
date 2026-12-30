import Foundation
import OnDeviceRun

/// La libreria di una macro compilata qui. Il sistema non la caricherebbe, perché non è firmata: la legge `MacroHost`.
enum MacroFile {
    static let pathExtension = "macro"
    static let missing = OnDeviceError("Questa app non contiene i moduli per compilare le macro dei pacchetti: va ricreata con OnDevice/prepare.sh.")

    /// Il compilatore passa il percorso della libreria, con dentro la chiave della cache: da lì si risale al nome dei tipi.
    static func abiName(module: String, key: String) -> String { "\(module)_\(key.prefix(16))" }
    static func abiName(module: String, path: String) -> String? {
        let url = URL(fileURLWithPath: path)
        return url.pathExtension == pathExtension ? abiName(module: module, key: url.deletingLastPathComponent().lastPathComponent) : nil
    }
}

/// Fa eseguire le macro dei pacchetti. Il compilatore parla con una libreria (`gate`) che passa qui i suoi messaggi; il lavoro lo fa quella di Xcode
/// (`server`), che trova i tipi per nome dopo che la macro è stata messa in memoria. Il codice della macro lo legge OnDeviceRun, swift-syntax è quello vero.
final class MacroHost: @unchecked Sendable {
    static let shared = MacroHost()

    /// `swift_inproc_plugins_handle_message`: vero se il messaggio non si è potuto leggere. Chi chiama libera la risposta con `free`.
    typealias Handler = @convention(c) (UnsafePointer<CChar>?, Int, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?, UnsafeMutablePointer<Int>?) -> Bool

    private let lock = NSLock()
    private var server: Handler?
    private var gate = ""
    private var handles: [UnsafeMutableRawPointer] = []
    private var loaded: Set<String> = []
    /// Il nome dei tipi di ogni modulo, per la compilazione in corso.
    private var names: [String: String] = [:]
    /// Una macro che non finisce mai fermerebbe tutto.
    var limit = 120.0

    func prepare(gate: String, server path: String, libraries: String) throws {
        lock.lock()
        defer { lock.unlock() }
        if server != nil, self.gate == gate { return }
        guard odrun_is_available() else { throw OnDeviceError("Le macro dei pacchetti si eseguono solo su un processore arm64.") }
        func open(_ path: String) throws -> UnsafeMutableRawPointer {
            guard let handle = dlopen(path, RTLD_NOW | RTLD_GLOBAL) else { throw OnDeviceError("Le macro non sono disponibili: \(dlerror().map { String(cString: $0) } ?? path)") }
            return handle
        }
        let door = try open(gate), real = try open(path)
        guard let handler = dlsym(door, "ondevice_macro_handler"), let entry = dlsym(real, "swift_inproc_plugins_handle_message") else {
            throw OnDeviceError("Le macro non sono disponibili: mancano delle funzioni nelle librerie incluse nell'app.")
        }
        // Le parti di swift-syntax che il compilatore non usa, ma una macro sì.
        handles = [real] + ((try? FileManager.default.contentsOfDirectory(atPath: libraries)) ?? []).sorted()
            .filter { $0.hasPrefix("libSwift") && $0.hasSuffix(".dylib") }.compactMap { dlopen(libraries + "/" + $0, RTLD_NOW | RTLD_GLOBAL) }
        server = unsafeBitCast(entry, to: Handler.self)
        self.gate = gate
        handler.assumingMemoryBound(to: Handler?.self).pointee = { MacroHost.shared.handle($0, $1, $2, $3) }
    }

    // MARK: Messaggi

    func handle(_ input: UnsafePointer<CChar>?, _ length: Int, _ output: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?, _ outputLength: UnsafeMutablePointer<Int>?) -> Bool {
        guard let input, let server else { return true }
        let data = Data(bytes: input, count: length)
        func answer(_ text: [String: Any]) -> Bool {
            let json = (try? JSONSerialization.data(withJSONObject: text)) ?? Data()
            guard let memory = malloc(json.count + 1)?.assumingMemoryBound(to: CChar.self) else { return true }
            json.withUnsafeBytes { if let base = $0.baseAddress { memcpy(memory, base, json.count) } }
            memory[json.count] = 0
            output?.pointee = memory
            outputLength?.pointee = json.count
            return false
        }
        func pass(_ data: Data) -> Bool {
            data.withUnsafeBytes { server($0.bindMemory(to: CChar.self).baseAddress, data.count, output, outputLength) }
        }
        guard var message = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let kind = message.keys.first, var body = message[kind] as? [String: Any] else { return pass(data) }

        if kind == "loadPluginLibrary", let path = body["libraryPath"] as? String, let module = body["moduleName"] as? String {
            guard let name = MacroFile.abiName(module: module, path: path) else {
                lock.withLock { names[module] = nil }
                return pass(data)
            }
            if let problem = load(path, name: name) {
                return answer(["loadPluginLibraryResult": ["loaded": false, "diagnostics": [Self.diagnostic("la macro \(module) non si può caricare: \(problem)")]]])
            }
            lock.withLock { names[module] = name }
            // La libreria di Xcode vuole un file da aprire: basta uno che c'è già.
            body["libraryPath"] = gate
            body["moduleName"] = name
            message[kind] = body
            return (try? JSONSerialization.data(withJSONObject: message)).map(pass) ?? true
        }
        guard var macro = body["macro"] as? [String: Any], let module = macro["moduleName"] as? String, let name = lock.withLock({ names[module] }) else { return pass(data) }
        macro["moduleName"] = name
        body["macro"] = macro
        message[kind] = body
        guard let changed = try? JSONSerialization.data(withJSONObject: message) else { return pass(data) }
        var failed = false
        let result = Self.run(limit: limit) { failed = pass(changed) }
        guard let problem = Self.problem(result) else { return failed }
        let title = "la macro \((macro["name"] as? String ?? module).trimmingCharacters(in: .whitespaces)) si è fermata: \(problem)"
        return answer(["expandMacroResult": ["expandedSource": NSNull(), "diagnostics": [Self.diagnostic(title)]]])
    }

    static func diagnostic(_ message: String) -> [String: Any] {
        ["message": message, "severity": "error", "position": ["fileName": "", "offset": 0], "highlights": [Any](), "notes": [Any](), "fixIts": [Any]()]
    }

    static func problem(_ result: odrun_result) -> String? {
        var result = result
        switch Int(result.status) {
        case ODRUN_DONE: return nil
        case ODRUN_EXITED: return "ha chiuso il programma (codice \(result.code))"
        case ODRUN_CANCELLED: return "ci metteva troppo"
        default: return withUnsafeBytes(of: &result.message) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
    }

    // MARK: Caricamento

    /// Restituisce il motivo se non riesce. Una macro resta in memoria finché l'app è aperta: il sistema non sa dimenticare i tipi.
    private func load(_ path: String, name: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        if loaded.contains(name) { return nil }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return "manca il file" }
        var message = [CChar](repeating: 0, count: 256)
        let image = data.withUnsafeBytes { bytes in
            odrun_load(bytes.baseAddress, data.count, { symbol, context in
                guard let symbol, let context else { return nil }
                return Unmanaged<MacroHost>.fromOpaque(context).takeUnretainedValue().address(of: symbol)
            }, Unmanaged.passUnretained(self).toOpaque(), &message)
        }
        guard let image else { return String(cString: message) }
        var started = odrun_result()
        let run = Self.run(limit: limit) { started = odrun_initialize(image) }
        if let problem = Self.problem(run) ?? Self.problem(started) { return problem }
        loaded.insert(name)
        return nil
    }

    private static let stops: [String: UnsafeMutableRawPointer] = {
        let exit: @convention(c) (Int32) -> Void = { odrun_exit($0) }
        let abort: @convention(c) () -> Void = { odrun_trap("si è fermata da sola") }
        let end = unsafeBitCast(exit, to: UnsafeMutableRawPointer.self)
        return ["_exit": end, "__exit": end, "__Exit": end, "_quick_exit": end, "_abort": unsafeBitCast(abort, to: UnsafeMutableRawPointer.self)]
    }()

    private func address(of symbol: UnsafePointer<CChar>) -> UnsafeMutableRawPointer? {
        // La macro non deve chiudere l'app.
        if let stop = Self.stops[String(cString: symbol)] { return stop }
        // Nei file i nomi hanno un trattino basso in più.
        let name = symbol.pointee == CChar(UInt8(ascii: "_")) ? symbol + 1 : symbol
        for handle in handles { if let found = dlsym(handle, name) { return found } }
        return dlsym(UnsafeMutableRawPointer(bitPattern: -2), name)
    }

    /// Ogni espansione ha un thread suo: se il codice si ferma a metà, con lui finisce anche ciò che il sistema di Swift stava tenendo in sospeso.
    static func run(limit: Double, _ body: () -> Void) -> odrun_result {
        withoutActuallyEscaping(body) { body in
            let job = Job(body)
            let done = job.done
            let thread = Thread {
                job.result = odrun_protect({ Unmanaged<Job>.fromOpaque($0!).takeUnretainedValue().body() }, Unmanaged.passUnretained(job).toOpaque())
                done.signal()
            }
            thread.stackSize = 16 << 20
            thread.qualityOfService = .userInitiated
            thread.start()
            if done.wait(timeout: .now() + limit) == .timedOut {
                odrun_stop = 1
                done.wait()
                odrun_stop = 0
            }
            return job.result
        }
    }

    private final class Job: @unchecked Sendable {
        let body: () -> Void
        var result = odrun_result()
        let done = DispatchSemaphore(value: 0)
        init(_ body: @escaping () -> Void) { self.body = body }
    }
}
