// SPDX-License-Identifier: Apache-2.0
// Derivato da AgentKit 0.4.1 (Blackpaw Studio). Modificato: messaggi in italiano, vedi NOTICE.

import Foundation

/// What one frontend call produced.
public struct PackageCompileOutput: Equatable, Sendable {
    public let exitCode: Int32
    /// The compiler's diagnostics text for this call alone.
    public let log: String
    public init(exitCode: Int32, log: String) { self.exitCode = exitCode; self.log = log }
}

/// "Compiling <package> (i of n)": counts only the steps that actually compile.
public struct PackageBuildProgress: Equatable, Sendable {
    public let package: String
    public let module: String
    public let index: Int
    public let total: Int
}

public enum PackageBuildResult: Equatable, Sendable {
    /// Module names that were built this run, and ones whose cached products were reused.
    case built(compiled: [String], reused: [String])
    case failed(step: PackageBuildStep, exitCode: Int32, log: String)
    case setupFailed(String)
}

/// Runs a plan: a step whose `.complete` marker exists is reused, every other one is built into its own directory
/// and marked last, so a failure or an interruption never leaves something that looks finished.
public struct PackageBuildRunner: Sendable {
    public typealias Compile = @Sendable (_ step: PackageBuildStep, _ arguments: [String]) -> PackageCompileOutput

    private let moduleArguments: PackageModuleArguments
    private let compile: Compile
    /// Traduce i sorgenti di un target C, C++ o Objective-C.
    public typealias CompileNative = @Sendable (_ step: PackageBuildStep) throws -> PackageCompileOutput
    private let compileNative: CompileNative
    /// Mette insieme gli oggetti di una macro nel suo `macroFile`, o di un programma nel suo `programFile`.
    public typealias LinkMacro = @Sendable (_ step: PackageBuildStep, _ objects: [String]) -> PackageCompileOutput
    private let linkMacro: LinkMacro

    /// `moduleArguments` builds each Swift step's argv (the host's compiler flags); `compile` runs it.
    public init(moduleArguments: @escaping PackageModuleArguments, compile: @escaping Compile,
                compileNative: @escaping CompileNative = { PackageCompileOutput(exitCode: 1, log: "\($0.module): error: compilatore C non disponibile") },
                linkMacro: @escaping LinkMacro = { step, _ in PackageCompileOutput(exitCode: 1, log: "\(step.module): error: le macro non sono disponibili") }) {
        self.moduleArguments = moduleArguments; self.compile = compile; self.compileNative = compileNative; self.linkMacro = linkMacro
    }

    public func run(_ plan: PackageBuildPlan, progress: (PackageBuildProgress) -> Void) -> PackageBuildResult {
        let fm = FileManager.default
        let pending = plan.steps.filter { !fm.fileExists(atPath: $0.marker.path) }
        let compiling = pending.filter { $0.kind != .binary && $0.kind != .headerOnlyC }
        var compiled: [String] = []
        for step in pending {
            if let at = compiling.firstIndex(of: step) {
                progress(PackageBuildProgress(package: step.package, module: step.module, index: at + 1, total: compiling.count))
            }
            do {
                try? fm.removeItem(at: step.directory)
                try fm.createDirectory(at: step.directory, withIntermediateDirectories: true)
                switch step.kind {
                case .binary: break
                case .headerOnlyC: try writeShim(step)
                case .clang:
                    if let map = step.generatedModuleMap { try map.write(to: step.moduleMap, atomically: true, encoding: .utf8) }
                    if let bundle = step.resourceBundle {
                        let accessor = ResourceAccessor.native(module: step.module, bundleName: bundle.directoryName), file = step.directory.appendingPathComponent(ResourceAccessor.nativeName)
                        try accessor.header.write(to: file.appendingPathExtension("h"), atomically: true, encoding: .utf8)
                        try accessor.source.write(to: file.appendingPathExtension("m"), atomically: true, encoding: .utf8)
                    }
                    let output = try compileNative(step)
                    guard output.exitCode == 0 else { return failed(step, output) }
                    if let problem = try link(step) { return failed(step, problem) }
                case .swift, .macro:
                    if let source = step.generatedSource, let file = step.sources.first { try source.write(to: file, atomically: true, encoding: .utf8) }
                    if !step.embedded.isEmpty { try ResourceAccessor.embedded(step.embedded).write(to: step.directory.appendingPathComponent(ResourceAccessor.embeddedName), atomically: true, encoding: .utf8) }
                    if let bundle = step.resourceBundle {
                        try bundle.accessorSource.write(to: step.directory.appendingPathComponent(ResourceAccessor.fileName), atomically: true, encoding: .utf8)
                        for file in step.isHost ? bundle.files : [] {
                            let target = step.directory.appendingPathComponent(bundle.directoryName).appendingPathComponent(file.destination)
                            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                            try fm.copyItem(at: file.source, to: target)
                        }
                    }
                    let output = compile(step, try step.arguments(moduleArguments))
                    guard output.exitCode == 0 else { return failed(step, output) }
                    guard fm.fileExists(atPath: step.moduleFile.path), fm.fileExists(atPath: step.objectFile.path) else {
                        return failed(step, PackageCompileOutput(exitCode: 0, log: "Il compilatore non ha prodotto il modulo \(step.module)."))
                    }
                    if let problem = try link(step) { return failed(step, problem) }
                }
                try Data().write(to: step.marker)
            } catch {
                try? fm.removeItem(at: step.directory)
                return .setupFailed("\(step.package): \(error.localizedDescription)")
            }
            compiled.append(step.module)
        }
        return .built(compiled: compiled, reused: plan.steps.map(\.module).filter { !compiled.contains($0) })
    }

    private func link(_ step: PackageBuildStep) throws -> PackageCompileOutput? {
        guard step.kind == .macro || step.program != nil else { return nil }
        if let file = step.programFile { try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true) }
        let linked = linkMacro(step, PackageBuildPlan.objects(of: step.linked + [step]))
        return linked.exitCode == 0 ? nil : linked
    }

    private func failed(_ step: PackageBuildStep, _ output: PackageCompileOutput) -> PackageBuildResult {
        try? FileManager.default.removeItem(at: step.marker)
        return .failed(step: step, exitCode: output.exitCode, log: output.log)
    }

    /// Header-only C: the headers beside a generated module map. No C compiler runs; the static inlines are compiled
    /// into the object of whichever Swift module calls them.
    private func writeShim(_ step: PackageBuildStep) throws {
        guard let include = step.includeDirectory else { return }
        for header in step.headers {
            let destination = step.directory.appendingPathComponent(header)
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: include.appendingPathComponent(header), to: destination)
        }
        let map = "module \(step.module) {\n" + step.headers.map { "  header \"\($0)\"\n" }.joined() + "  export *\n}\n"
        try map.write(to: step.moduleMap, atomically: true, encoding: .utf8)
    }
}
