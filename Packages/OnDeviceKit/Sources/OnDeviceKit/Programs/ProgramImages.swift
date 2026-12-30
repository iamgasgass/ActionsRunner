import CryptoKit
import Foundation
import OnDeviceRun

/// Un programma con le librerie che porta con sé (`@rpath/…`), messi in memoria nell'ordine giusto.
final class ProgramImages {
    struct Failure: Error { let why: String }

    let main: OpaquePointer
    private let libraries: [Library]
    private let resolver: Resolver
    /// Il sistema ne conosce i tipi: non si può più togliere.
    let isPermanent: Bool

    struct Library {
        let image: OpaquePointer
        /// Resta in memoria: `dladdr` lo consegna al programma.
        let path: UnsafeMutablePointer<CChar>
    }

    /// Cerca i simboli prima nelle librerie già caricate del programma, poi tra quelli del sistema.
    private final class Resolver {
        var libraries: [Library] = []
        func address(of symbol: UnsafePointer<CChar>) -> UnsafeMutableRawPointer? {
            for library in libraries { if let found = odrun_symbol(library.image, symbol) { return found } }
            return ProgramSymbols.address(of: symbol)
        }
    }

    private init(main: OpaquePointer, libraries: [Library], resolver: Resolver) {
        (self.main, self.libraries, self.resolver) = (main, libraries, resolver)
        isPermanent = libraries.contains { odrun_is_permanent($0.image) }
    }

    static func open(_ file: URL, reusing kept: inout [String: ProgramImages]) throws -> ProgramImages {
        var files: [(url: URL, data: Data)] = [], seen: Set<String> = []
        /// Prima ciò di cui una libreria ha bisogno, poi lei.
        func visit(_ url: URL, _ paths: [String]) throws {
            guard seen.insert(url.path).inserted else { return }
            guard let data = ProgramRunner.slice(try Data(contentsOf: url, options: .mappedIfSafe)) else { throw Failure(why: "non contiene una versione per arm64") }
            let needs = needs(of: data), folder = url.deletingLastPathComponent().path, start = file.deletingLastPathComponent().path
            func place(_ path: String) -> String { path.replacingOccurrences(of: "@loader_path", with: folder).replacingOccurrences(of: "@executable_path", with: start) }
            let all = paths + needs.paths.map(place)
            for name in needs.libraries where name.hasPrefix("@") {
                let choices = name.hasPrefix("@rpath/") ? all.map { $0 + "/" + name.dropFirst(7) } : [place(name)]
                // Quelle che non ci sono possono essere del sistema, come le librerie di Swift.
                if let found = choices.first(where: { FileManager.default.fileExists(atPath: $0) }) { try visit(URL(fileURLWithPath: found).standardizedFileURL, all) }
            }
            files.append((url, data))
        }
        try visit(file.standardizedFileURL, [])
        var hash = SHA256()
        for (url, data) in files {
            // Le librerie possono essere enormi: contano il percorso, la grandezza e l'inizio, dove c'è la loro impronta.
            if files.count > 1 { hash.update(data: Data("\(url.path) \(data.count)\n".utf8)); hash.update(data: data.prefix(1 << 16)) } else { hash.update(data: data) }
        }
        let key = hash.finalize().map { String(format: "%02x", $0) }.joined()
        if let ready = kept[key] { return ready }

        let resolver = Resolver()
        for (url, data) in files {
            var message = [CChar](repeating: 0, count: 256)
            let image = data.withUnsafeBytes {
                odrun_load($0.baseAddress, data.count, { symbol, context in symbol.flatMap { Unmanaged<Resolver>.fromOpaque(context!).takeUnretainedValue().address(of: $0) } }, Unmanaged.passUnretained(resolver).toOpaque(), &message)
            }
            guard let image else {
                for library in resolver.libraries where !odrun_is_permanent(library.image) { odrun_unload(library.image) }
                let why = message.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
                throw Failure(why: files.count > 1 ? "\(url.lastPathComponent): \(why)" : why)
            }
            resolver.libraries.append(Library(image: image, path: strdup(url.path)))
        }
        let main = resolver.libraries.last!.image
        for library in resolver.libraries.dropLast() { guard odrun_attach(main, library.image) else { throw Failure(why: "usa troppe librerie") } }
        let result = ProgramImages(main: main, libraries: resolver.libraries, resolver: resolver)
        if result.isPermanent { kept[key] = result }
        return result
    }

    func close() { for library in libraries.reversed() { odrun_unload(library.image) } }

    func owner(of address: UnsafeRawPointer) -> (UnsafePointer<CChar>, UnsafeMutableRawPointer)? {
        for library in libraries {
            var base: UnsafeMutableRawPointer?
            if odrun_contains(library.image, address, &base), let base { return (UnsafePointer(library.path), base) }
        }
        return nil
    }

    /// Le librerie che un file Mach-O usa, e dove le cerca.
    static func needs(of data: Data) -> (libraries: [String], paths: [String]) {
        var libraries: [String] = [], paths: [String] = []
        data.withUnsafeBytes { bytes in
            func number(_ at: Int) -> Int { at + 4 <= bytes.count ? Int(bytes.loadUnaligned(fromByteOffset: at, as: UInt32.self)) : 0 }
            var next = 32
            for _ in 0..<min(number(16), 4096) {
                let kind = number(next), size = number(next + 4)
                guard size >= 8, next + size <= bytes.count else { return }
                let isLibrary = [0xC, 0x8000_0018, 0x8000_001F].contains(kind)
                if isLibrary || kind == 0x8000_001C {
                    let text = bytes[min(next + number(next + 8), next + size)..<(next + size)].prefix { $0 != 0 }, name = String(decoding: text, as: UTF8.self)
                    if isLibrary { libraries.append(name) } else { paths.append(name) }
                }
                next += size
            }
        }
        return (libraries, paths)
    }
}
