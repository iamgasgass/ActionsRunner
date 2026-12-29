import Foundation
#if canImport(Metal)
import Metal
import OnDeviceObjC
#endif

/// Traduce gli shader con il compilatore di Metal incluso in iOS e li salva come `default.metallib`.
enum MetalCompiler {
    struct Failure: Error { let log: String }

    // MARK: Un solo sorgente

    /// iOS traduce un testo alla volta e non trova gli header: si uniscono i file, ognuno con i propri header `#include "…"`.
    struct Source {
        private(set) var text = ""
        private var included: Set<String> = []
        private let headers: [String: URL]
        private let frameworks: URL?

        /// - headers: gli header del progetto per nome. - sdk: per quelli dei framework, come `<SwiftUI/SwiftUI_Metal.h>`.
        init(_ files: [URL], headers: [URL], sdk: URL?) throws {
            self.headers = Dictionary(headers.map { ($0.lastPathComponent, $0) }, uniquingKeysWith: { first, _ in first })
            frameworks = sdk?.appendingPathComponent("System/Library/Frameworks", isDirectory: true)
            for file in files { try append(file, depth: 0) }
        }

        private mutating func append(_ file: URL, depth: Int) throws {
            guard depth < 40, text.utf8.count < 32 << 20, let source = try? String(contentsOf: file, encoding: .utf8) else { throw Failure(log: "\(file.path):1:1: error: file non leggibile\n") }
            let path = file.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            text += "#line 1 \"\(path)\"\n"
            for (index, raw) in source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
                let line = String(raw)
                if line.range(of: #"^\s*#\s*pragma\s+once\b"#, options: .regularExpression) != nil { text += "\n"; continue }
                guard let header = resolve(line, from: file) else { text += line + "\n"; continue }
                // Ogni header una volta sola, come se avesse `#pragma once`.
                if included.insert(header.standardizedFileURL.path).inserted {
                    text += "\n"
                    try append(header, depth: depth + 1)
                    text += "#line \(index + 2) \"\(path)\"\n"
                } else { text += "\n" }
            }
        }

        /// Il file di un `#include`, se non è uno di quelli che il compilatore ha già.
        private func resolve(_ line: String, from file: URL) -> URL? {
            guard let match = line.range(of: #"^\s*#\s*(include|import)\s*["<][^">]+[">]"#, options: .regularExpression) else { return nil }
            let name = String(line[match].split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\"" || $0 == "<" || $0 == ">" })[1])
            let exists = FileManager.default.fileExists(atPath:)
            let near = file.deletingLastPathComponent().appendingPathComponent(name).standardizedFileURL
            if line[match].hasSuffix("\""), exists(near.path) { return near }
            if let found = headers[(name as NSString).lastPathComponent] { return found }
            let parts = name.split(separator: "/", maxSplits: 1).map(String.init)
            guard parts.count == 2, parts[0] != "metal", let system = frameworks?.appendingPathComponent("\(parts[0]).framework/Headers/\(parts[1])"), exists(system.path) else { return nil }
            return system
        }
    }

    /// `NOME=1 ALTRO` come macro del preprocessore.
    static func macros(_ definitions: [String]) -> [String: String] {
        Dictionary(definitions.map { text in
            let parts = text.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            return (parts[0], parts.count > 1 ? parts[1] : "1")
        }, uniquingKeysWith: { $1 })
    }

    // MARK: Compilazione

    #if canImport(Metal) && os(iOS)
    /// Il formato vale solo per il tipo di sistema che lo crea.
    static func isAvailable(for platform: BuildPlatform) -> Bool { platform == .current && canSerialize }

    private static let canSerialize: Bool = {
        guard let library = try? MTLCreateSystemDefaultDevice()?.makeLibrary(source: "kernel void prova() {}", options: nil) else { return false }
        return odk_can_serialize_library(library)
    }()

    static func compile(_ files: [URL], headers: [URL], sdk: URL?, macros: [String: String], fastMath: Bool, to output: URL) throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw OnDeviceError("Metal non è disponibile.") }
        let options = MTLCompileOptions()
        options.preprocessorMacros = macros.mapValues { $0 as NSString }
        if !fastMath { options.fastMathEnabled = false }
        func library(_ files: [URL]) throws -> MTLLibrary {
            do { return try device.makeLibrary(source: try Source(files, headers: headers, sdk: sdk).text, options: options) } catch let error as Failure { throw error } catch {
                throw Failure(log: (error as NSError).localizedDescription + "\n")
            }
        }
        let result: MTLLibrary
        do { result = try library(files) } catch let error as Failure {
            // Presi uno a uno vanno bene: due file usano lo stesso nome per cose diverse.
            guard files.count > 1 else { throw error }
            for file in files { _ = try library([file]) }
            throw OnDeviceError("gli shader si compilano da soli ma non insieme, perché più file usano gli stessi nomi.")
        }
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: output)
        guard odk_serialize_library(result, output), let check = try? device.makeLibrary(URL: output), Set(check.functionNames) == Set(result.functionNames) else {
            try? FileManager.default.removeItem(at: output)
            throw OnDeviceError("iOS non ha salvato gli shader.")
        }
    }
    #else
    static func isAvailable(for platform: BuildPlatform) -> Bool { false }
    static func compile(_ files: [URL], headers: [URL], sdk: URL?, macros: [String: String], fastMath: Bool, to output: URL) throws { throw OnDeviceError("Metal non è disponibile.") }
    #endif
}
