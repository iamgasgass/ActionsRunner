// SPDX-License-Identifier: AGPL-3.0-or-later
// Derivato da Appwright / EditRunKit (Blackpaw Studio): `ToolchainLayout.swift`. Modificato, vedi NOTICE.

import Foundation

public enum BuildPlatform: Sendable {
    case device, simulator

    public var sdkName: String { self == .device ? "iphoneos" : "iphonesimulator" }

    public static var current: BuildPlatform {
        #if targetEnvironment(simulator)
        .simulator
        #else
        .device
        #endif
    }
}

/// Dove si trovano i pezzi della toolchain: risorse e plugin inclusi nell'app, SDK scaricato.
public struct ToolchainLayout: Sendable {
    public static let resourceDirName = "ResourceDir"
    static let macroModules = "MacroModules", macroGate = "libOnDeviceMacros.dylib"
    static let pluginServer = "libSwiftInProcPluginServer.dylib"

    /// Cartella che contiene `ResourceDir/`.
    public let resources: URL
    /// `ActionsRunner.app/Frameworks`, con i plugin delle macro.
    public let frameworks: URL
    public let sdks: SDKLocator
    let clangRuntime: ClangRuntimeStore
    private let runtimeCache: URL

    public init(resources: URL, frameworks: URL, sdks: SDKLocator, runtimeCache: URL) {
        self.runtimeCache = runtimeCache
        self.resources = resources; self.frameworks = frameworks; self.sdks = sdks
        clangRuntime = ClangRuntimeStore(bundled: resources.appendingPathComponent(Self.resourceDirName), cache: runtimeCache)
    }

    /// Cosa manca nell'app per poter compilare; vuoto quando è completa.
    public func missingParts() -> [String] {
        let needed = [
            resources.appendingPathComponent(Self.resourceDirName).appendingPathComponent("clang/include"),
            frameworks.appendingPathComponent(Self.pluginServer),
        ]
        return needed.filter { !FileManager.default.fileExists(atPath: $0.path) }.map(\.lastPathComponent)
    }

    public func environment(platform: BuildPlatform, sdkVersion: String?, minOS: String, moduleCaches: URL,
                            compilerID: String) throws -> BuildEnvironment {
        let device = platform == .device
        let sdk: String, installed: String
        do {
            if let sdkVersion, device {
                sdk = try sdks.sdkPath(sdkName: platform.sdkName, version: sdkVersion)
                installed = sdks.sdkVersion(sdkName: platform.sdkName, version: sdkVersion) ?? sdkVersion
            } else {
                sdk = try sdks.sdkPath(for: platform.sdkName)
                installed = sdks.sdkVersion(for: platform.sdkName) ?? minOS
            }
        } catch {
            throw OnDeviceError("L'SDK di iOS non è installato: scaricalo in Impostazioni › Motore sul dispositivo.")
        }
        let target = DeploymentTarget.clamp(minOS, sdk: installed)
        let cache = ModuleCachePath.url(caches: moduleCaches, target: device ? "ios" : "iossim", sdkVersion: installed)
        let resource = resources.appendingPathComponent(Self.resourceDirName)
        try ModuleCachePath.prepare(cache, headers: ["clang/include", "c++/v1", "sdk-headers"].map(resource.appendingPathComponent), sdk: URL(fileURLWithPath: sdk))
        var environment = BuildEnvironment(
            triple: "arm64-apple-ios\(target)" + (device ? "" : "-simulator"), sdk: sdk,
            resourceDir: resources.appendingPathComponent(Self.resourceDirName).path, moduleCachePath: cache.path,
            pluginServerPath: frameworks.appendingPathComponent(Self.pluginServer).path, pluginPath: frameworks.path,
            linkPlatform: device ? "ios" : "ios-simulator", minOS: target, sdkVersion: installed,
            clangRuntime: try clangRuntime.path(for: device ? "libclang_rt.ios.a" : "libclang_rt.iossim.a").path, compilerID: compilerID)
        let modules = resources.appendingPathComponent(Self.macroModules).path, gate = frameworks.appendingPathComponent(Self.macroGate).path
        if [modules, gate].allSatisfy(FileManager.default.fileExists) { environment.macroModules = modules; environment.macroGate = gate }
        // Ognuna ha la sua cartella: estrarne una toglie le versioni vecchie, che per l'altra sarebbero le sue.
        environment.cxxInterop = ["Cxx", "CxxStdlib"].compactMap { name in
            let file = "libswift\(name).\(device ? "ios" : "iossim").a"
            return try? ClangRuntimeStore(bundled: resources.appendingPathComponent(Self.resourceDirName), cache: runtimeCache.appendingPathComponent(name, isDirectory: true)).path(for: file).path
        }
        environment.cxxOverlay = try HeaderOverlay.write(environment, in: cache).path
        return environment
    }
}

/// Un elenco di cartelle che il compilatore vede dove non sono: la libreria standard di C++ e gli header di sistema dell'app dentro all'SDK scaricato.
enum HeaderOverlay {
    static func write(_ env: BuildEnvironment, in folder: URL) throws -> URL {
        // L'ordine conta: la prima cartella sta dentro alla seconda. Ciò che non c'è si cerca ancora nell'SDK.
        let places = [("/usr/include/c++/v1", BuildArgs.cxxHeaders(env)), ("/usr/include", BuildArgs.systemHeaders(env))]
        let roots = places.map { ["type": "directory-remap", "name": env.sdk + $0.0, "external-contents": $0.1] }
        let data = try JSONSerialization.data(withJSONObject: ["version": 0, "case-sensitive": "true", "roots": roots] as [String: Any], options: [.sortedKeys, .withoutEscapingSlashes])
        let file = folder.appendingPathComponent("cxx.yaml")
        // Il percorso dell'app cambia a ogni aggiornamento.
        if (try? Data(contentsOf: file)) != data { try data.write(to: file, options: .atomic) }
        return file
    }
}

/// La versione minima di iOS con cui si compila.
public enum DeploymentTarget {
    /// Sotto iOS 17 servirebbero le librerie di compatibilità di Swift, che l'SDK non contiene; ActionsRunner richiede già iOS 17.
    public static let minimum = "17.0"

    public static func clamp(_ wanted: String, sdk: String) -> String {
        var result = isVersion(wanted) ? wanted : minimum
        if result.compare(minimum, options: .numeric) == .orderedAscending { result = minimum }
        if isVersion(sdk), result.compare(sdk, options: .numeric) == .orderedDescending { result = sdk }
        return result.contains(".") ? result : result + ".0"
    }

    static func isVersion(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        return (1...3).contains(parts.count) && parts.allSatisfy { !$0.isEmpty && $0.count <= 4 && $0.allSatisfy { $0.isASCII && $0.isNumber } }
    }
}

/// La cache dei moduli vale per un solo SDK: ogni versione ha la sua cartella.
public enum ModuleCachePath {
    public static let prefix = "ModuleCache-"

    public static func url(caches: URL, target: String, sdkVersion: String) -> URL {
        let safe = String(sdkVersion.map { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) ? $0 : "_" })
        return caches.appendingPathComponent("\(prefix)\(target)-\(safe)", isDirectory: true)
    }

    private static let note = "origine"
    /// Ciò che nella cartella non viene dal compilatore.
    private static let kept: Set<String> = [note, "cxx.yaml"]

    /// Un modulo già tradotto vale solo finché gli header da cui viene restano gli stessi, data compresa. Per quelli di sistema il compilatore se
    /// ne accorge tardi e si ferma, invece di rifarlo: dopo un aggiornamento dell'app, o un SDK scaricato di nuovo, si riparte da zero.
    static func prepare(_ cache: URL, headers: [URL], sdk: URL) throws {
        let files = ["SDKSettings.json", "SDKSettings.plist", "usr/include/module.modulemap", "usr/include/DarwinFoundation1.modulemap", "usr/lib/swift/Swift.swiftmodule"].map(sdk.appendingPathComponent)
        var origin = [ToolchainInfo.swiftVersion, sdk.path] + files.map(ToolchainInfo.fileStamp)
        for folder in headers {
            origin.append(folder.path)
            let names = (FileManager.default.enumerator(atPath: folder.path)?.allObjects as? [String] ?? []).sorted()
            origin += names.map { "\($0) \(ToolchainInfo.fileStamp(folder.appendingPathComponent($0)))" }
        }
        let key = SourceDigest.compute(files: [], salt: origin), file = cache.appendingPathComponent(note)
        guard (try? String(contentsOf: file, encoding: .utf8)) != key else { return }
        try? FileManager.default.removeItem(at: cache)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try key.write(to: file, atomically: true, encoding: .utf8)
    }

    /// La cartella usata da un comando che si è fermato perché un modulo già tradotto è più vecchio dei suoi header. nil se il motivo è un altro.
    static func outdated(_ arguments: [String], log: String) -> URL? {
        guard log.contains("has been modified since the module file") else { return nil }
        let option = "-fmodules-cache-path="
        let path = arguments.first { $0.hasPrefix(option) }.map { String($0.dropFirst(option.count)) } ?? arguments.firstIndex(of: "-module-cache-path").flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
        guard let path, !path.isEmpty, log.contains(URL(fileURLWithPath: path).lastPathComponent + "/") else { return nil }
        return URL(fileURLWithPath: path)
    }

    static func empty(_ cache: URL) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: cache.path)) ?? [] where !kept.contains(name) { try? FileManager.default.removeItem(at: cache.appendingPathComponent(name)) }
    }
}
