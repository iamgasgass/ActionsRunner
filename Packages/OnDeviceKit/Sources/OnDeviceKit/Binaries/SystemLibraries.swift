import Foundation

/// Le opzioni di `OTHER_LDFLAGS` che hanno senso sul dispositivo.
struct LinkerOptions: Equatable, Sendable {
    var libraries: [String] = []
    var frameworks: [String] = []
    var weakFrameworks: [String] = []
    var flags: [String] = []
    /// Librerie indicate con il loro percorso.
    var files: [(path: String, isWhole: Bool)] = []
    var ignored: [String] = []

    static func == (a: Self, b: Self) -> Bool {
        a.libraries == b.libraries && a.frameworks == b.frameworks && a.weakFrameworks == b.weakFrameworks && a.flags == b.flags && a.ignored == b.ignored && a.files.elementsEqual(b.files) { $0 == $1 }
    }

    init(_ words: [String] = []) {
        var rest = words.filter { $0 != "-Xlinker" }.flatMap { $0.hasPrefix("-Wl,") ? $0.dropFirst(4).split(separator: ",").map(String.init) : [$0] }[...]
        while let word = rest.popFirst() {
            switch word {
            case "-framework": if let name = rest.popFirst() { frameworks.append(name) }
            case "-weak_framework": if let name = rest.popFirst() { weakFrameworks.append(name) }
            case "-ObjC", "-all_load", "-dead_strip": flags.append(word)
            case "$(inherited)", "-no_warn_duplicate_libraries": continue
            case "-force_load", "-load_hidden": if let path = rest.popFirst() { files.append((path, word == "-force_load")) }
            case _ where !word.hasPrefix("-") && ["a", "dylib", "framework"].contains((word as NSString).pathExtension): files.append((word, false))
            case _ where word.hasPrefix("-weak-l"): libraries.append(String(word.dropFirst(7)))
            case _ where word.hasPrefix("-l"): libraries.append(String(word.dropFirst(2)))
            default: ignored.append(word)
            }
        }
    }
}

/// Librerie di sistema richieste con `-l` che la parte di SDK installata non contiene (per esempio `libc++`).
///
/// Il linker ha bisogno solo di sapere quali simboli esportano. Si guarda quali, tra quelli che il codice richiede, esistono
/// nella libreria vera presente su questo iPhone, e si scrive un `.tbd` con quelli.
struct SystemLibraries: Sendable {
    struct Library: Equatable, Sendable {
        let installName: String
        /// Le librerie da cui possono arrivare i simboli: `libc++` riesporta quelli di `libc++abi`.
        let providers: [String]
    }
    /// Tra `symbols` (con il trattino basso iniziale), quelli esportati dalla libreria. nil: la libreria non esiste.
    typealias Probe = @Sendable (_ library: Library, _ symbols: Set<String>) -> Set<String>?

    let sdk: URL
    let platform: BuildPlatform
    var probe: Probe = Self.search

    private static let versions = ["c++": "libc++.1", "c++abi": "libc++abi", "resolv": "libresolv.9", "iconv": "libiconv.2", "bz2": "libbz2.1.0", "sqlite3": "libsqlite3",
                                   "z": "libz.1", "objc": "libobjc.A", "charset": "libcharset.1", "xml2": "libxml2.2", "ncurses": "libncurses.5.4"]

    /// Le altre che si possono collegare in un'app per iOS.
    private static let others: Set<String> = ["System", "c", "m", "dl", "pthread", "info", "proc", "dbm", "poll", "rpcsvc", "util", "gcc_s", "compression", "archive", "icucore", "ate", "AppleArchive", "exslt", "xslt", "tidy",
                                              "lzma", "curses", "form", "panel", "edit", "readline", "bsm", "sandbox", "network", "cache", "dispatch", "xpc", "notify", "Block", "unwind", "sysdiagnose", "MobileGestalt",
                                              "extension", "ipsec", "langid", "mecabra", "termcap", "mx", "stdc++"]

    /// Vero per `z`, `sqlite3.0`, `c++.1`… Non basta che questo iPhone l'abbia in `/usr/lib`: lì ci sono anche librerie private
    /// (`ffi`, `pcre2-8`) che Xcode non collega, e un progetto che le nomina porta la sua.
    static func isKnown(_ name: String) -> Bool {
        let plain = name.range(of: #"(\.[0-9]+)+$"#, options: .regularExpression).map { String(name[..<$0.lowerBound]) } ?? name
        return versions[name] != nil || versions[plain] != nil || others.contains(plain) || name.hasPrefix("system_") || name.hasPrefix("clang_rt")
    }

    static func library(_ name: String) -> Library {
        let file = (versions[name] ?? "lib\(name)") + ".dylib"
        return Library(installName: "/usr/lib/\(file)", providers: name == "c++" ? [file, "libc++abi.dylib"] : [file])
    }

    /// Prepara in `folder` ciò che manca e restituisce gli argomenti del linker.
    func arguments(for names: [String], symbols: @autoclosure () -> Set<String>, folder: URL, warn: (String) -> Void) throws -> [String] {
        try? FileManager.default.removeItem(at: folder)
        let names = names.reduce(into: [String]()) { if !$0.contains($1), Self.isPlain($1) { $0.append($1) } }
        let missing = names.filter { !FileManager.default.fileExists(atPath: sdk.appendingPathComponent("usr/lib/lib\($0).tbd").path) }
        guard !missing.isEmpty else { return names.map { "-l\($0)" } }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let wanted = symbols()
        var usable = names
        for name in missing {
            let library = Self.library(name)
            guard let found = probe(library, wanted) else {
                warn("La libreria di sistema \(name) non esiste su questo iPhone: la ignoro.")
                usable.removeAll { $0 == name }
                continue
            }
            try stub(library, symbols: found).write(to: folder.appendingPathComponent("lib\(name).tbd"), atomically: true, encoding: .utf8)
        }
        return ["-L\(folder.path)"] + usable.map { "-l\($0)" }
    }

    private func stub(_ library: Library, symbols: Set<String>) -> String {
        let target = platform == .device ? "arm64-ios" : "arm64-ios-simulator"
        let list = symbols.sorted().map { "'\($0)'" }.joined(separator: ", ")
        return """
        --- !tapi-tbd
        tbd-version:     4
        targets:         [ \(target) ]
        install-name:    '\(library.installName)'
        exports:
          - targets:         [ \(target) ]
            symbols:         [ \(list) ]
        ...

        """
    }

    private static func isPlain(_ name: String) -> Bool { !name.isEmpty && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "+_.-".contains($0)) } }

    private static let search: Probe = { library, symbols in
        guard let handle = dlopen(library.installName, RTLD_LAZY) else { return nil }
        // Resta caricata: è una libreria di sistema e potrebbe già essere in uso.
        return symbols.filter { symbol in
            guard symbol.hasPrefix("_"), !symbol.contains("'"), let address = dlsym(handle, String(symbol.dropFirst())) else { return false }
            #if canImport(Darwin)
            // `dlsym` cerca anche nelle dipendenze: conta solo la libreria chiesta.
            var info = Dl_info()
            guard dladdr(address, &info) != 0, let path = info.dli_fname else { return false }
            return library.providers.contains((String(cString: path) as NSString).lastPathComponent)
            #else
            _ = address
            return true
            #endif
        }
    }
}
