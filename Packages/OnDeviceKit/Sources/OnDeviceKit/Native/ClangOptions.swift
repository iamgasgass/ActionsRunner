import Foundation

/// I linguaggi che il clang incluso sa tradurre.
enum NativeLanguage: Sendable {
    case c, objectiveC, cxx, objectiveCxx, assembly

    init?(_ url: URL) {
        switch url.pathExtension {
        case "C": self = .cxx
        case "S": self = .assembly
        case let ext:
            switch ext.lowercased() {
            case "c": self = .c
            case "m": self = .objectiveC
            case "mm": self = .objectiveCxx
            case "cpp", "cc", "cxx", "c++", "cp": self = .cxx
            case "s", "asm": self = .assembly
            default: return nil
            }
        }
    }

    var isCxx: Bool { self == .cxx || self == .objectiveCxx }
    /// In C++ puro i moduli farebbero solo tradurre due volte la libreria standard.
    var allowsModules: Bool { self == .c || isObjectiveC }
    var isObjectiveC: Bool { self == .objectiveC || self == .objectiveCxx }

    static func isHeader(_ url: URL) -> Bool { ["h", "hh", "hpp", "hxx", "h++", "inc", "ipp", "tcc", "def"].contains(url.pathExtension.lowercased()) }
}

/// Opzioni di clang per i sorgenti di un modulo, nella forma del comando `clang`.
struct ClangOptions: Equatable, Sendable {
    /// Valgono per ogni linguaggio.
    var common: [String] = []
    var c: [String] = []
    var cxx: [String] = []
    var objectiveC: [String] = []
    /// Moduli di clang (`@import`, collegamento automatico dei framework).
    var modules = false
    /// Cartelle e header map in cui cercare, prima di quelle dell'SDK.
    var search: [String] = []
    /// `COMPILER_FLAGS` dei singoli file.
    var perFile: [URL: [String]] = [:]

    var allArguments: [String] { common + c + cxx + objectiveC + search }

    func arguments(for source: URL, language: NativeLanguage) -> [String] {
        var result = common
        if modules, language.allowsModules { result += ["-fmodules"] }
        if language.isObjectiveC { result += objectiveC }
        if language != .assembly { result += language.isCxx ? cxx : c }
        return result + (perFile[source] ?? []) + search
    }
}

extension ClangOptions {
    /// Traduce le impostazioni di Xcode.
    init(settings: BuildSettings, configuration: String, sourceRoot: URL, root: URL, sdk: String, others: [URL] = [], warn: (String) -> Void) {
        self.init()
        func isOff(_ key: String) -> Bool { settings[key].map { !Node.isTrue($0) } ?? false }
        let level = settings["GCC_OPTIMIZATION_LEVEL"].flatMap { ["0", "1", "2", "3", "s", "z", "fast"].contains($0) ? $0 : nil }
        common = ["-O\(level ?? (configuration.lowercased().contains("debug") ? "0" : "s"))"]
        common += settings.words("GCC_PREPROCESSOR_DEFINITIONS").map { "-D\($0)" }
        if isOff("ENABLE_NS_ASSERTIONS") { common.append("-DNS_BLOCK_ASSERTIONS=1") }
        if settings.isTrue("GCC_SYMBOLS_PRIVATE_EXTERN") { common.append("-fvisibility=hidden") }
        if !isOff("GCC_NO_COMMON_BLOCKS") { common.append("-fno-common") }
        if isOff("GCC_STRICT_ALIASING") { common.append("-fno-strict-aliasing") }
        if settings.isTrue("GCC_FAST_MATH") { common.append("-ffast-math") }
        if settings.isTrue("GCC_UNROLL_LOOPS") { common.append("-funroll-loops") }
        if settings.isTrue("GCC_CHAR_IS_UNSIGNED_CHAR") { common.append("-funsigned-char") }
        if settings.isTrue("GCC_WARN_INHIBIT_ALL_WARNINGS") { common.append("-w") }
        if let prefix = settings["GCC_PREFIX_HEADER"], !prefix.isEmpty {
            let url = ProjectPaths.onDisk(Self.url(prefix, from: sourceRoot), root: root)
            if FileManager.default.fileExists(atPath: url.path) { common += ["-include", url.path] } else { warn("L'header di prefisso \(prefix) non esiste.") }
        }

        if let standard = Self.standard(settings["GCC_C_LANGUAGE_STANDARD"]) { c.append("-std=\(standard)") }
        if let standard = Self.standard(settings["CLANG_CXX_LANGUAGE_STANDARD"]) { cxx.append("-std=\(standard)") }
        if isOff("GCC_ENABLE_CPP_EXCEPTIONS") { cxx.append("-fno-exceptions") }
        if isOff("GCC_ENABLE_CPP_RTTI") { cxx.append("-fno-rtti") }
        if settings.isTrue("GCC_INLINES_ARE_PRIVATE_EXTERN") { cxx.append("-fvisibility-inlines-hidden") }

        if settings.isTrue("CLANG_ENABLE_OBJC_ARC") { objectiveC.append("-fobjc-arc") }
        if settings.isTrue("CLANG_ENABLE_OBJC_WEAK") { objectiveC.append("-fobjc-weak") }
        if isOff("GCC_ENABLE_OBJC_EXCEPTIONS") { objectiveC.append("-fno-objc-exceptions") }
        modules = settings.isTrue("CLANG_ENABLE_MODULES")

        let filter = Filter(sourceRoot: sourceRoot, sdk: sdk)
        common += filter.apply(settings.words("WARNING_CFLAGS"), warn: warn)
        c += filter.apply(settings.words("OTHER_CFLAGS"), warn: warn)
        cxx += filter.apply(settings["OTHER_CPLUSPLUSFLAGS"] == nil ? settings.words("OTHER_CFLAGS") : settings.words("OTHER_CPLUSPLUSFLAGS"), warn: warn)
        search = Self.searchPaths(settings: settings, sourceRoot: sourceRoot, root: root, sdk: sdk, others: others)
    }

    static func standard(_ value: String?) -> String? {
        guard let value, !value.isEmpty, value != "compiler-default", value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "+" || $0 == ":") }) else { return nil }
        return value == "ansi" ? "c89" : value
    }

    static func url(_ path: String, from folder: URL) -> URL {
        (path.hasPrefix("/") ? URL(fileURLWithPath: path) : folder.appendingPathComponent(path)).standardizedFileURL
    }

    /// - others: le cartelle con i file creati dagli script e quelli preparati su GitHub, che stanno al posto di quelle del progetto.
    ///
    /// Solo le cartelle che esistono: le impostazioni ne elencano spesso alcune create da Xcode o da CocoaPods.
    static func searchPaths(settings: BuildSettings, sourceRoot: URL, root: URL, sdk: String, others: [URL] = []) -> [String] {
        var result: [String] = [], seen = Set<String>()
        for (key, flag) in [("SWIFT_INCLUDE_PATHS", "-I"), ("USER_HEADER_SEARCH_PATHS", "-iquote"), ("HEADER_SEARCH_PATHS", "-I"), ("SYSTEM_HEADER_SEARCH_PATHS", "-isystem"),
                            ("FRAMEWORK_SEARCH_PATHS", "-F"), ("SYSTEM_FRAMEWORK_SEARCH_PATHS", "-iframework")] {
            for word in settings.words(key) {
                for folder in folders(word, sourceRoot: sourceRoot, root: root, sdk: sdk, others: others) where seen.insert(flag + folder).inserted { result += [flag, folder] }
            }
        }
        return result
    }

    /// `cartella/**` vale per la cartella e tutte quelle che contiene.
    static func folders(_ word: String, sourceRoot: URL, root: URL, sdk: String, others: [URL]) -> [String] {
        let isRecursive = word.hasSuffix("/**"), path = isRecursive ? String(word.dropLast(3)) : word
        // `$(SDKROOT)` si espande in "iphoneos".
        let folder = path.hasPrefix("iphoneos/") ? URL(fileURLWithPath: sdk).appendingPathComponent(String(path.dropFirst(9))) : ProjectPaths.onDisk(url(path, from: sourceRoot), root: root)
        guard !path.isEmpty else { return [] }
        return ([(folder, root)] + others.compactMap { other in ProjectPaths.prepared(folder, root: root, overlay: other).map { ($0, other) } }).flatMap { (folder, root) -> [String] in
            guard ProjectPaths.isDirectory(folder) else { return [] }
            guard isRecursive, ProjectPaths.isInside(folder, root: root) else { return [folder.path] }
            let inner = Set(FileTree.items(in: folder, root: root) { !ProjectLoader.isSkipped($0) }.map { $0.1.deletingLastPathComponent().path })
            return [folder.path] + inner.subtracting([folder.path]).sorted()
        }
    }

    /// Lascia passare le opzioni che cambiano il risultato della compilazione. Le altre scriverebbero file altrove, chiederebbero
    /// strumenti che qui non ci sono o renderebbero diverso l'esito di chiamate successive nello stesso processo.
    struct Filter {
        let sourceRoot: URL
        let sdk: String

        private static let withPath: Set<String> = ["-I", "-F", "-isystem", "-iquote", "-iframework", "-include", "-imacros", "-idirafter"]
        private static let ignored: Set<String> = ["-g", "-gline-tables-only", "-gdwarf-2", "-v", "-pipe", "-fembed-bitcode", "-fembed-bitcode-marker", "-Qunused-arguments", "-c",
                                                   "-fcolor-diagnostics", "-fdiagnostics-show-category=id", "-MD", "-MMD", "-pedantic-errors"]
        private static let refused = ["-fplugin", "-fpass-plugin", "-fsanitize", "-fprofile", "-fcoverage", "-ftime-", "-fcrash", "-fmodules-cache-path", "-fmodules-user-build-path",
                                      "-fmodule-output", "-fsave-optimization-record", "-foptimization-record", "-fopenmp", "-flto", "-fdebug", "-fcs-profile", "-femit", "-fproc-stat",
                                      "-fbuild-session", "-fxray", "-fstack-usage", "-fuse-ld", "-fdriver", "-fdiagnostics", "-fserialize", "-fsyntax-only", "-fembed", "-fno-integrated"]

        func apply(_ words: [String], warn: (String) -> Void) -> [String] {
            var result: [String] = [], rest = words[...]
            while let word = rest.popFirst() {
                if Self.ignored.contains(word) || word == "$(inherited)" || word.isEmpty { continue }
                if Self.withPath.contains(word) {
                    if let path = rest.popFirst() { result += [word, resolve(path)] }
                } else if let flag = Self.withPath.first(where: { $0.count == 2 && word.hasPrefix($0) }) {
                    result += [flag, resolve(String(word.dropFirst(2)))]
                } else if word == "-D" || word == "-U" {
                    if let name = rest.popFirst() { result.append(word + name) }
                } else if Self.isAccepted(word) {
                    // Gli avvisi trattati come errori dipendono dalla versione di clang: non devono impedire la compilazione.
                    if word != "-Werror", !word.hasPrefix("-Werror=") { result.append(word) }
                } else {
                    if ["-Xclang", "-mllvm", "-Xpreprocessor", "-arch", "-target", "-isysroot", "-o", "-x", "-MF", "-MT", "-Xlinker"].contains(word) { _ = rest.popFirst() }
                    warn("Opzione di clang ignorata: \(word)")
                }
            }
            return result
        }

        private func resolve(_ path: String) -> String { path.hasPrefix("iphoneos/") ? sdk + path.dropFirst(8) : ClangOptions.url(path, from: sourceRoot).path }

        private static func isAccepted(_ word: String) -> Bool {
            if word.hasPrefix("-Wl,") || word.hasPrefix("-Wa,") || word.hasPrefix("-Wp,") { return false }
            if ["-D", "-U", "-W", "-std=", "-O"].contains(where: word.hasPrefix) || ["-w", "-pthread", "-ansi", "-pedantic", "-ObjC"].contains(word) { return word != "-ObjC" }
            if word.hasPrefix("-f") { return !refused.contains(where: word.hasPrefix) }
            return ["-march=", "-mcpu=", "-mtune=", "-momit-leaf-frame-pointer", "-mno-", "-mstrict-align"].contains(where: word.hasPrefix)
        }
    }
}
