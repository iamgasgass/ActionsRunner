import Foundation

extension SwiftModuleOptions {
    /// Traduce le impostazioni di Xcode negli argomenti del frontend.
    init(settings: BuildSettings, configuration: String, sourceRoot: URL, root: URL, warn: (String) -> Void) {
        self.init()
        let level = settings["SWIFT_OPTIMIZATION_LEVEL"]
        optimize = level.map { $0 != "-Onone" } ?? !configuration.lowercased().contains("debug")
        languageMode = Self.languageMode(settings["SWIFT_VERSION"])
        if languageMode < 6, let strict = settings["SWIFT_STRICT_CONCURRENCY"], ["targeted", "complete"].contains(strict) { strictConcurrency = strict }
        conditions = settings.words("SWIFT_ACTIVE_COMPILATION_CONDITIONS").filter(Self.isIdentifier)

        var features: [String] = []
        if settings["SWIFT_DEFAULT_ACTOR_ISOLATION"] == "MainActor" { flags += ["-default-isolation", "MainActor"] }
        if settings.isTrue("SWIFT_APPROACHABLE_CONCURRENCY") {
            features += ["DisableOutwardActorInference", "GlobalActorIsolatedTypesUsability", "InferIsolatedConformances", "InferSendableFromCaptures",
                         "NonisolatedNonsendingByDefault"]
        }
        for key in settings.keys.sorted() where key.hasPrefix("SWIFT_UPCOMING_FEATURE_") && settings.isTrue(key) {
            if let feature = Self.features[String(key.dropFirst("SWIFT_UPCOMING_FEATURE_".count))] { features.append(feature) }
        }
        addOther(settings.words("OTHER_SWIFT_FLAGS"), features: &features, warn: warn)
        if settings["SWIFT_OBJC_INTEROP_MODE"] == "objcxx", !flags.contains(Self.cxxInterop) { flags.append(Self.cxxInterop) }
        if flags.contains(Self.cxxInterop), let standard = ClangOptions.standard(settings["CLANG_CXX_LANGUAGE_STANDARD"]) { flags += ["-Xcc", "-std=\(standard)"] }
        // In Swift 6 queste sono già attive e il compilatore avviserebbe a ogni modulo.
        var seen: Set<String> = languageMode >= 6 ? Self.impliedBySwift6 : []
        for feature in features where seen.insert(feature).inserted { flags += ["-enable-upcoming-feature", feature] }
        if settings.isTrue("SWIFT_ENABLE_BARE_SLASH_REGEX"), languageMode < 6 { flags.append("-enable-bare-slash-regex") }

        if let header = settings["SWIFT_OBJC_BRIDGING_HEADER"], !header.isEmpty {
            let url = header.hasPrefix("/") ? URL(fileURLWithPath: header) : sourceRoot.appendingPathComponent(header)
            if ProjectPaths.isInside(url, root: root), FileManager.default.fileExists(atPath: url.path) {
                bridgingHeader = url.standardizedFileURL.path
            } else { warn("Il bridging header \(header) non esiste.") }
        }
    }

    static func languageMode(_ version: String?) -> Int {
        let major = version.flatMap { Int($0.prefix { $0.isNumber }) } ?? 5
        return min(max(major, 4), 6)
    }

    private static func isIdentifier(_ text: String) -> Bool {
        !text.isEmpty && !text.first!.isNumber && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
    }

    /// Passano solo gli argomenti noti: gli altri potrebbero far scrivere al compilatore file altrove o bloccarlo.
    private mutating func addOther(_ words: [String], features: inout [String], warn: (String) -> Void) {
        var rest = words.filter { $0 != "-Xfrontend" }[...]
        while let word = rest.popFirst() {
            switch word {
            case "-D": if let name = rest.popFirst(), Self.isIdentifier(name) { conditions.append(name) }
            case "-enable-upcoming-feature": if let name = rest.popFirst(), Self.isIdentifier(name) { features.append(name) }
            case "-enable-experimental-feature", "-package-name", "-default-isolation":
                if let name = rest.popFirst(), Self.isIdentifier(name) { flags += [word, name] }
            case "-enable-bare-slash-regex", "-suppress-warnings", "-strict-concurrency=complete", "-strict-concurrency=targeted", "-strict-concurrency=minimal", Self.cxxInterop,
                 "-require-explicit-sendable", "-application-extension", "-disable-availability-checking", "-enforce-exclusivity=checked", "-enforce-exclusivity=unchecked", "-assume-single-threaded",
                 "-strict-memory-safety", "-disable-reflection-metadata", "-parse-stdlib":
                flags.append(word)
            case "-Xcc":
                // A clang arrivano solo condizioni e opzioni del linguaggio, mai percorsi.
                guard let value = rest.popFirst() else { continue }
                if ["-D", "-U", "-std=", "-fno-", "-W"].contains(where: value.hasPrefix), !value.contains("/") { flags += [word, value] } else { warn("Opzione del compilatore ignorata: \(value)") }
            case "-Xllvm", "-Xlinker", "-Wwarning", "-Werror", "-diagnostic-style", "-num-threads", "-j": _ = rest.popFirst()
            // Diagnostica e prestazioni: ignorabili senza conseguenze sul risultato.
            case "-warnings-as-errors", "-no-warnings-as-errors", "-debug-time-compilation", "-debug-time-function-bodies", "-driver-time-compilation", "-v",
                 // Interfacce per distribuire librerie già compilate, che qui non servono.
                 "-enable-library-evolution", "-emit-module-interface", "-no-verify-emitted-module-interface", "-incremental", "-no-whole-module-optimization", "-save-temps",
                 "-enable-batch-mode", "-disable-batch-mode", "-index-store-path", "-color-diagnostics", "-print-educational-notes": continue
            case _ where word.hasPrefix("-warn-") || word.hasPrefix("-Rpass") || word.hasPrefix("-stats-output"): continue
            case _ where word.hasPrefix("-D") && Self.isIdentifier(String(word.dropFirst(2))): conditions.append(String(word.dropFirst(2)))
            default: warn("Opzione del compilatore ignorata: \(word)")
            }
        }
    }

    /// Le opzioni scritte a mano in un `Package.swift`, e quelle che non si conoscono.
    static func other(_ words: [String]) -> (options: SwiftModuleOptions, unknown: [String]) {
        var options = SwiftModuleOptions(), features: [String] = [], unknown: [String] = []
        // Cambiano solo quanto è veloce il codice: qui lo decide chi compila.
        let speed: Set<String> = ["-O", "-Ounchecked", "-Osize", "-Onone", "-wmo", "-whole-module-optimization", "-cross-module-optimization", "-enable-testing", "-g"]
        options.addOther(words.filter { !speed.contains($0) }, features: &features) { unknown.append(String($0.split(separator: " ").last ?? "")) }
        for feature in features { options.flags += ["-enable-upcoming-feature", feature] }
        return (options, unknown)
    }

    static let cxxInterop = "-cxx-interoperability-mode=default"

    private static let features = [
        "CONCISE_MAGIC_FILE": "ConciseMagicFile", "DEPRECATE_APPLICATION_MAIN": "DeprecateApplicationMain",
        "DISABLE_OUTWARD_ACTOR_ISOLATION": "DisableOutwardActorInference", "DYNAMIC_ACTOR_ISOLATION": "DynamicActorIsolation",
        "EXISTENTIAL_ANY": "ExistentialAny", "FORWARD_TRAILING_CLOSURES": "ForwardTrailingClosures",
        "GLOBAL_ACTOR_ISOLATED_TYPES_USABILITY": "GlobalActorIsolatedTypesUsability", "GLOBAL_CONCURRENCY": "GlobalConcurrency",
        "IMPLICIT_OPEN_EXISTENTIALS": "ImplicitOpenExistentials", "IMPORT_OBJC_FORWARD_DECLS": "ImportObjcForwardDeclarations",
        "INFER_ISOLATED_CONFORMANCES": "InferIsolatedConformances", "INFER_SENDABLE_FROM_CAPTURES": "InferSendableFromCaptures",
        "INTERNAL_IMPORTS_BY_DEFAULT": "InternalImportsByDefault", "ISOLATED_DEFAULT_VALUES": "IsolatedDefaultValues",
        "MEMBER_IMPORT_VISIBILITY": "MemberImportVisibility", "NONFROZEN_ENUM_EXHAUSTIVITY": "NonfrozenEnumExhaustivity",
        "NONISOLATED_NONSENDING_BY_DEFAULT": "NonisolatedNonsendingByDefault", "REGION_BASED_ISOLATION": "RegionBasedIsolation",
    ]
    private static let impliedBySwift6: Set<String> = [
        "ConciseMagicFile", "ForwardTrailingClosures", "StrictConcurrency", "ImplicitOpenExistentials", "BareSlashRegexLiterals", "DeprecateApplicationMain",
        "ImportObjcForwardDeclarations", "DisableOutwardActorInference", "InferSendableFromCaptures", "IsolatedDefaultValues", "GlobalConcurrency",
        "RegionBasedIsolation", "GlobalActorIsolatedTypesUsability", "DynamicActorIsolation", "NonfrozenEnumExhaustivity",
    ]
}
