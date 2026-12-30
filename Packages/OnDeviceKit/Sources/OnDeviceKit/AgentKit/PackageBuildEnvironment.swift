// SPDX-License-Identifier: Apache-2.0
// Derivato da AgentKit 0.4.1 (Blackpaw Studio). Modificato: messaggi in italiano, vedi NOTICE.

import Foundation

/// What package builds need from the toolchain: the compile target and paths, plus the inputs that make a cached
/// module invalid (`compilerID`, `sdkVersion`, `triple`). The host derives it from its own build environment.
public struct PackageBuildEnvironment: Equatable, Sendable {
    public let triple, sdk, resourceDir, moduleCachePath: String
    /// Identifies the exact compiler that wrote `.swiftmodule` files; a cache-key input.
    public let compilerID: String
    public let sdkVersion: String

    public init(triple: String, sdk: String, resourceDir: String, moduleCachePath: String, compilerID: String, sdkVersion: String) {
        self.triple = triple; self.sdk = sdk; self.resourceDir = resourceDir; self.moduleCachePath = moduleCachePath
        self.compilerID = compilerID; self.sdkVersion = sdkVersion
    }

    /// Le macro girano su questo dispositivo: non vale la versione minima dell'app.
    static func hostTriple(_ triple: String) -> String {
        guard let version = triple.range(of: "(?<=-ios)[0-9.]+", options: .regularExpression) else { return triple }
        return triple.replacingCharacters(in: version, with: DeploymentTarget.minimum)
    }
}

/// One Swift package module's compile, as `PackageModuleArguments` turns it into a frontend argv: one call emits the
/// module and the object.
public struct PackageModuleCompile: Equatable, Sendable {
    public let sources: [URL]
    public let moduleName: String
    public let swiftVersion: Int
    /// The target's `swiftSettings` flags, then the `-Xcc` flags of every header-only C shim it needs.
    public let settings: [String]
    /// Directories of every module this one needs, transitively, in build order.
    public let importPaths: [String]
    public let objectOut: String
    public let moduleOut: String
    /// Il codice serve a una macro.
    var isHost = false
    /// Il nome dei tipi dentro ai binari, quando è diverso da quello nel codice.
    var abiName: String?
    /// Il pacchetto, per ciò che i suoi moduli mostrano solo tra loro (`package`).
    var packageName: String?
    /// Il codice è una serie di istruzioni da eseguire dall'inizio.
    var isScript = false
    /// Il compilatore deve chiedere all'app di eseguire delle macro.
    var usesMacros = false

    public init(sources: [URL], moduleName: String, swiftVersion: Int, settings: [String], importPaths: [String],
                objectOut: String, moduleOut: String) {
        self.sources = sources
        self.moduleName = moduleName
        self.swiftVersion = swiftVersion
        self.settings = settings
        self.importPaths = importPaths
        self.objectOut = objectOut
        self.moduleOut = moduleOut
    }
}

/// Builds the frontend argv for one package module. The host supplies it (Appwright: `BuildArgs.module`).
public typealias PackageModuleArguments = @Sendable (PackageModuleCompile) throws -> [String]

public enum PackageBuildStepError: Error, Equatable, MessageDescribing {
    /// A header-only C shim has no Swift sources to compile.
    case noSources
    public func messageText() -> String {
        switch self {
        case .noSources: "Il progetto non contiene file .swift da compilare."
        }
    }
}
