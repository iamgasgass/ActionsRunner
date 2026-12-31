// SPDX-License-Identifier: AGPL-3.0-or-later
// Derivato da Appwright / EditRunKit (Blackpaw Studio): `BuildArgs.swift`. Modificato, vedi NOTICE.

import Foundation

/// Tutto ciò che serve a costruire gli argomenti di compilatore e linker.
public struct BuildEnvironment: Equatable, Sendable {
    public private(set) var triple: String
    public let sdk, resourceDir, moduleCachePath: String
    public let pluginServerPath, pluginPath: String
    public private(set) var minOS: String
    public let linkPlatform, sdkVersion, clangRuntime: String
    /// Identifica il compilatore che ha scritto i `.swiftmodule`: fa parte della chiave della cache.
    public let compilerID: String
    /// I moduli di swift-syntax con cui si compilano le macro, e la libreria attraverso cui il compilatore le fa eseguire all'app. Nil se l'app non li contiene.
    var macroModules: String?
    var macroGate: String?
    /// Le librerie con cui il codice Swift usa quello C++. Vuoto se l'app non le contiene.
    var cxxInterop: [String] = []
    /// Fa trovare nell'SDK gli header che non contiene, a chi legge C++ da Swift. Vedi `HeaderOverlay`.
    var cxxOverlay: String?

    /// Per il codice che gira durante la compilazione.
    var host: BuildEnvironment {
        var copy = self
        copy.triple = PackageBuildEnvironment.hostTriple(triple)
        copy.minOS = DeploymentTarget.minimum
        return copy
    }

    public init(triple: String, sdk: String, resourceDir: String, moduleCachePath: String, pluginServerPath: String, pluginPath: String,
                linkPlatform: String, minOS: String, sdkVersion: String, clangRuntime: String, compilerID: String) {
        self.triple = triple; self.sdk = sdk; self.resourceDir = resourceDir; self.moduleCachePath = moduleCachePath
        self.pluginServerPath = pluginServerPath; self.pluginPath = pluginPath
        self.linkPlatform = linkPlatform; self.minOS = minOS; self.sdkVersion = sdkVersion
        self.clangRuntime = clangRuntime; self.compilerID = compilerID
    }

    public var packageBuild: PackageBuildEnvironment {
        PackageBuildEnvironment(triple: triple, sdk: sdk, resourceDir: resourceDir, moduleCachePath: moduleCachePath,
                                compilerID: compilerID, sdkVersion: sdkVersion)
    }
}

public enum ToolchainInfo {
    /// Versione del compilatore incluso. Va cambiata insieme a ToolchainKit (`OnDevice/deps.json`).
    public static let swiftVersion = "swiftlang-6.4.2.1.9"
    /// Come mostrarla a schermo.
    public static let displayVersion = "Swift 6.4.2"

    public static func compilerID(stamps: [String]) -> String { ([swiftVersion] + stamps).joined(separator: "|") }

    /// Versione dell'app più data e dimensione dei file da cui dipende il compilatore: un aggiornamento cambia le chiavi di cache.
    public static func stamps(info: [String: Any], executable: URL?, resources: URL?, frameworks: URL?) -> [String] {
        ["\(info["CFBundleShortVersionString"] ?? "")/\(info["CFBundleVersion"] ?? "")",
         fileStamp(executable), fileStamp(resources), fileStamp(frameworks)]
    }

    static func fileStamp(_ url: URL?) -> String {
        guard let url, let a = try? FileManager.default.attributesOfItem(atPath: url.path) else { return "-" }
        return "\((a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)/\((a[.size] as? NSNumber)?.intValue ?? 0)"
    }
}

/// Opzioni di compilazione di un modulo del progetto.
public struct SwiftModuleOptions: Equatable, Sendable {
    public var optimize = false
    public var languageMode = 5
    /// `targeted` o `complete`; nil quando è `minimal` o già implicito in Swift 6.
    public var strictConcurrency: String?
    /// Condizioni `#if` (senza `-D`).
    public var conditions: [String] = []
    /// Altri argomenti del frontend già validati.
    public var flags: [String] = []
    public var bridgingHeader: String?

    public init() {}
}

public enum BuildArgs {
    private static func common(_ sources: [URL], moduleName: String, env: BuildEnvironment) throws -> [String] {
        guard !sources.isEmpty else { throw PackageBuildStepError.noSources }
        return ["-c"] + sources.map(\.path) + settings(moduleName: moduleName, env: env)
    }

    private static func settings(moduleName: String, env: BuildEnvironment) -> [String] {
        [
            "-target", env.triple, "-sdk", env.sdk, "-resource-dir", env.resourceDir, "-module-name", moduleName,
            "-module-cache-path", env.moduleCachePath, "-diagnostic-style", "llvm", "-no-color-diagnostics",
            // Il driver `swiftc` lo passa sempre; il frontend da solo no, e nasconderebbe gli overlay di SwiftUI (Map, VideoPlayer).
            "-enable-cross-import-overlays",
            // Gli header di Apple non cambiano: chi installa un altro SDK cambia anche la cache.
            "-disable-modules-validate-system-headers",
        ] + otherHeaders(env).flatMap { ["-Xcc", $0] }
    }

    static func systemHeaders(_ env: BuildEnvironment) -> String { env.resourceDir + "/sdk-headers" }

    /// Gli header di sistema che l'SDK scaricato non contiene, come `pthread.h`. Si cercano per ultimi: con un SDK completo non servono.
    private static func otherHeaders(_ env: BuildEnvironment) -> [String] {
        env.triple.contains("-ios") ? ["-idirafter", systemHeaders(env)] : []
    }

    /// Un modulo del progetto (app o framework interno), compilato per intero in una sola chiamata.
    /// Con `moduleOut` si emette anche il `.swiftmodule`, per i moduli che altri importano.
    public static func project(sources: [URL], moduleName: String, options: SwiftModuleOptions, isLibrary: Bool, env: BuildEnvironment,
                               importPaths: [String], clangFlags: [String], objectOut: String, moduleOut: String? = nil, headerOut: String? = nil) throws -> [String] {
        try swift(.whole(objects: [objectOut], threads: 0, module: moduleOut, header: headerOut), sources: sources, moduleName: moduleName, options: options,
                  isLibrary: isLibrary, env: env, importPaths: importPaths, clangFlags: clangFlags)
    }

    static func swift(_ job: SwiftJob, sources: [URL], moduleName: String, options: SwiftModuleOptions, isLibrary: Bool, env: BuildEnvironment,
                      importPaths: [String], clangFlags: [String]) throws -> [String] {
        guard !sources.isEmpty else { throw PackageBuildStepError.noSources }
        var args: [String]
        switch job {
        case .whole(let objects, let threads, let module, let header):
            args = ["-c"] + sources.map(\.path) + objects.flatMap { ["-o", $0] } + (threads > 0 ? ["-num-threads", String(threads)] : [])
            if let module { args += ["-emit-module-path", module] }
            // L'interfaccia con cui il codice Objective-C del progetto usa quello Swift.
            if let header { args += ["-emit-objc-header-path", header] }
        case .files(let units):
            let primary = Set(units.map(\.source))
            // Le uscite vanno nell'ordine dei file primari.
            args = ["-c"] + units.flatMap { ["-primary-file", $0.source] } + sources.map(\.path).filter { !primary.contains($0) }
                + units.flatMap { ["-o", $0.object, "-emit-reference-dependencies-path", $0.dependencies] }
        case .interface(let module, let header):
            args = ["-emit-module"] + sources.map(\.path) + ["-experimental-skip-non-inlinable-function-bodies-without-types", "-o", module]
            if let header { args += ["-emit-objc-header-path", header] }
        case .constants(let files, let protocols):
            let primary = Set(files.map(\.source))
            args = ["-typecheck"] + files.flatMap { ["-primary-file", $0.source] } + sources.map(\.path).filter { !primary.contains($0) }
                + files.flatMap { ["-emit-const-values-path", $0.output] } + ["-const-gather-protocols-file", protocols]
        }
        args += settings(moduleName: moduleName, env: env)
        args += [options.optimize ? "-O" : "-Onone", "-swift-version", String(options.languageMode)]
        if let level = options.strictConcurrency { args.append("-strict-concurrency=\(level)") }
        args += options.conditions.flatMap { ["-D", $0] }
        if isLibrary || !sources.contains(where: { $0.lastPathComponent == "main.swift" }) { args.append("-parse-as-library") }
        if let header = options.bridgingHeader { args += ["-import-objc-header", header] }
        args += importPaths.flatMap { ["-I", $0] }
        return args + options.flags + cxxInterop(options.flags, env) + clangFlags + plugins(env, macros: clangFlags.contains("-load-resolved-plugin"))
    }

    /// Un modulo di un pacchetto Swift.
    public static func package(_ compile: PackageModuleCompile, env: BuildEnvironment, optimize: Bool, threads: Int = 0) throws -> [String] {
        let env = compile.isHost ? env.host : env
        var args = try common(compile.sources, moduleName: compile.moduleName, env: env)
        if compile.isHost {
            guard let modules = env.macroModules else { throw MacroFile.missing }
            args += ["-I", modules]
        }
        if let name = compile.packageName { args += ["-package-name", name] }
        if let name = compile.abiName { args += ["-module-abi-name", name] }
        args += (compile.isScript ? [] : ["-parse-as-library"]) + [optimize ? "-O" : "-Onone", "-swift-version", String(compile.swiftVersion)]
        args += compile.importPaths.flatMap { ["-I", $0] }
        // I pacchetti possono usare le macro di Apple (@Observable, #Preview): servono gli stessi plugin dell'app.
        args += compile.settings + cxxInterop(compile.settings, env) + plugins(env, macros: compile.usesMacros)
        args += ["-emit-module-path", compile.moduleOut]
        guard threads > 0, compile.sources.count > 1 else { return args + ["-o", compile.objectOut] }
        return args + ["-num-threads", String(threads)] + compile.sources.indices.flatMap { ["-o", PackageBuildStep.object($0, of: compile.objectOut)] }
    }

    /// Quando Swift legge header di C++ gli serve anche la libreria standard, che l'SDK scaricato non contiene. Le opzioni di `-Xcc` non bastano:
    /// il compilatore non le passa quando crea da sé i moduli `Cxx` e `CxxStdlib`, mentre questa sì.
    private static func cxxInterop(_ flags: [String], _ env: BuildEnvironment) -> [String] {
        flags.contains(SwiftModuleOptions.cxxInterop) ? env.cxxOverlay.map { ["-vfsoverlay", $0] } ?? [] : []
    }

    // MARK: C, C++, Objective-C

    /// La cartella degli header della libreria standard di C++, inclusa nell'app perché l'SDK scaricato non la contiene.
    static func cxxHeaders(_ env: BuildEnvironment) -> String { env.resourceDir + "/c++/v1" }

    /// Il comando `clang` (senza il primo argomento) che traduce un file.
    static func clang(source: URL, language: NativeLanguage, options: ClangOptions, env: BuildEnvironment, object: String, dependencies: String) -> [String] {
        base(env) + options.arguments(for: source, language: language)
            + (language.isCxx ? ["-stdlib++-isystem", cxxHeaders(env)] : [])
            + (options.modules && language.allowsModules ? ["-fmodules-cache-path=\(env.moduleCachePath)"] : [])
            + (language == .assembly ? ["-x", "assembler-with-cpp"] : [])
            + ["-MMD", "-MF", dependencies, "-c", source.path, "-o", object]
    }

    static func assembled(_ source: String, flags: [String] = [], env: BuildEnvironment, object: String) -> [String] { base(env) + flags + ["-c", source, "-o", object] }

    static func base(_ env: BuildEnvironment) -> [String] {
        ["-target", env.triple, "-isysroot", env.sdk, "-resource-dir", env.resourceDir + "/clang", "-fno-color-diagnostics", "-fpascal-strings"] + otherHeaders(env)
    }

    /// - macros: ci sono macro da eseguire nell'app, non solo quelle di Apple.
    private static func plugins(_ env: BuildEnvironment, macros: Bool = false) -> [String] {
        ["-in-process-plugin-server-path", macros ? env.macroGate ?? env.pluginServerPath : env.pluginServerPath, "-plugin-path", env.pluginPath]
    }

    /// Il codice non divide le sue pagine con i dati: per eseguirlo l'app le copre con le proprie, che sono firmate (`odrun_cover`).
    /// Il linker mette i dati nell'ordine in cui li incontra: per primo un oggetto con quattro byte allineati a una pagina. Spostare il codice in un altro
    /// segmento sembrerebbe più semplice, ma `__unwind_info` resterebbe con zero al posto di ogni funzione: nessuna eccezione e nessun panic risalirebbe.
    static func ownPagesForCode() -> [String] {
        ["-sectalign", "__TEXT", "__text", "4000", "-sectalign", "__TEXT", "__init_offsets", "4000", separator()]
    }

    private static func separator() -> String {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("odk-separa.o")
        // Quella dei file temporanei è una cartella che il sistema può svuotare.
        if (try? Data(contentsOf: file)) != separatorObject { try? separatorObject.write(to: file, options: .atomic) }
        return file.path
    }
    /// Questo, tradotto per arm64 senza dire per quale sistema:
    ///
    ///     .section __TEXT,__separa,regular,no_dead_strip
    ///     .p2align 14
    ///     _odk_separa: .long 0
    static let separatorObject = Data(base64Encoded:
            "z/rt/gwAAAEAAAAAAQAAAAMAAABQAQAAACAAAAAAAAAZAAAA6AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAcAEAAAAAAAAEAAAAAAAAAAcAAAAHAAAAAgAAAAAAAABfX3RleHQAAA" +
            "AAAAAAAAAAX19URVhUAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABwAQAAAAAAAAAAAAAAAAAAAAAAgAAAAAAAAAAAAAAAAF9fc2VwYXJhAAAAAAAAAABfX1RFWFQAAAAAAAAAAAAAAAAAAAAAAAAE" +
            "AAAAAAAAAHABAAAOAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAgAAABgAAAB4AQAAAwAAAKgBAAAgAAAACwAAAFAAAAAAAAAAAwAAAAMAAAAAAAAAAwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" +
            "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABMAAAAOAQAAAAAAAAAAAAANAAAADgIAAAAAAAAAAAAAAQAAAA4CAAAAAAAAAAAAAABfb2RrX3NlcGFyYQBsdG1wMQBsdG1wMAAA" +
            "AAAAAAAA")!

    /// La libreria di una macro. La mette in memoria l'app e non il sistema: i simboli si cercano allora, senza dire dove stanno.
    static func linkMacro(objects: [String], output: String, isProgram: Bool = false, frameworks: [String], libraries: [String], env: BuildEnvironment) -> [String] {
        let env = env.host
        return (isProgram ? [] : ["-dylib", "-install_name", "@rpath/macro.dylib"]) + ["-arch", "arm64", "-platform_version", env.linkPlatform, env.minOS, env.sdkVersion, "-syslibroot", env.sdk, "-L\(env.sdk)/usr/lib/swift",
                "-undefined", "dynamic_lookup"] + ownPagesForCode()
            + objects + frameworks.flatMap { ["-framework", $0] } + libraries.map { "-l\($0)" } + ["-lSystem", env.clangRuntime, "-fixup_chains", "-o", output]
    }

    /// `-headerpad_max_install_names` lascia lo spazio con cui LiveContainer inserisce i suoi load command.
    public static func link(objects: [String], output: String, extra: [String] = [], frameworks: [String] = [], libraries: [String] = [],
                            weakFrameworks: [String] = [], isExtension: Bool = false, env: BuildEnvironment) -> [String] {
        ["-arch", "arm64", "-platform_version", env.linkPlatform, env.minOS, env.sdkVersion,
         "-syslibroot", env.sdk, "-L\(env.sdk)/usr/lib/swift", "-rpath", "/usr/lib/swift", "-rpath", "@executable_path/Frameworks"]
            // Un'estensione usa anche i framework dell'app che la contiene.
            + (isExtension ? ["-rpath", "@executable_path/../../Frameworks", "-application_extension"] : [])
            + objects + extra
            + frameworks.flatMap { ["-framework", $0] } + weakFrameworks.flatMap { ["-weak_framework", $0] } + libraries.map { "-l\($0)" }
            + ["-lSystem", env.clangRuntime, "-fixup_chains", "-headerpad_max_install_names", "-adhoc_codesign", "-o", output]
    }
}
