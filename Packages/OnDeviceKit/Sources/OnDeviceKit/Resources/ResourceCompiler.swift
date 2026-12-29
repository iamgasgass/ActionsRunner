import Foundation

/// Modelli Core Data, shader e cataloghi trasformati in file per il bundle e in codice da compilare con il modulo.
struct CompiledResources {
    var files: [(path: String, url: URL)] = []
    var sources: [URL] = []
    var warnings: [String] = []
}

enum ResourceCompiler {
    static let libraryName = "default.metallib"

    /// Vero per i file che il dispositivo trasforma da sé, senza passare da GitHub.
    static func supports(_ url: URL, platform: BuildPlatform = .current) -> Bool {
        switch url.pathExtension.lowercased() {
        case "xcdatamodeld", "xcdatamodel": DataModelWriter.supports(url)
        case let type where CoreMLCompiler.extensions.contains(type): CoreMLCompiler.isAvailable
        case let type where InterfaceFiles.extensions.contains(type): InterfaceFiles.problem(url) == nil
        case "metal": MetalCompiler.isAvailable(for: platform)
        default: false
        }
    }

    /// - sources: falso se il codice delle entità arriva già da altrove.
    static func compile(models: [URL], module: String, sources: Bool = true, into folder: URL) throws -> CompiledResources {
        var result = CompiledResources(), code = ""
        for url in models {
            result.files += try DataModelWriter.write(url, module: module, into: folder.appendingPathComponent("models", isDirectory: true))
            if sources, let text = try DataModel.versions(of: url).current.generatedSource() { code += text }
        }
        if !code.isEmpty { result.sources.append(try write(code, as: "GeneratedDataModel.swift", in: folder)) }
        return result
    }

    static func write(_ text: String, as name: String, in folder: URL) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(name)
        // Un file riscritto uguale farebbe ricompilare il modulo.
        if (try? String(contentsOf: file, encoding: .utf8)) != text { try text.write(to: file, atomically: true, encoding: .utf8) }
        return file
    }

    /// Le risorse di un target di un pacchetto, conservate in `folder`: il nome della cartella cambia con il contenuto.
    static func compile(package items: [URL], root: URL, module: String, hasSwift: Bool, headers: [URL], sdk: URL?, minOS: String, platform: BuildPlatform, into folder: URL) throws -> CompiledResources {
        func all(_ extensions: Set<String>) -> [URL] { items.filter { extensions.contains($0.pathExtension.lowercased()) } }
        var result = try compile(models: all(["xcdatamodeld", "xcdatamodel"]), module: module, into: folder)
        let catalogs = all(["xcassets"]).map { AssetCatalog($0, root: root) }, shaders = all(["metal"])
        if !catalogs.isEmpty {
            let output = try AssetRenderer(directory: folder.appendingPathComponent("assets", isDirectory: true)).render(catalogs)
            result.files += output.files
            result.warnings += catalogs.flatMap(\.warnings) + output.warnings
            if hasSwift, let text = AssetSymbols.source(own: catalogs, all: catalogs, symbolExtensions: false, bundle: "Bundle.module") {
                result.sources.append(try write(text, as: AssetSymbols.fileName, in: folder))
            }
        }
        result.files += try InterfaceFiles.compile(all(InterfaceFiles.extensions), module: module, minOS: minOS, into: folder.appendingPathComponent("interfaces", isDirectory: true))
        let models = all(CoreMLCompiler.extensions)
        if !models.isEmpty {
            let output = try CoreMLCompiler.compile(models, sources: hasSwift, bundle: "Bundle.module", into: folder.appendingPathComponent("ml", isDirectory: true))
            result.files += output.files
            result.sources += output.sources
        }
        if !shaders.isEmpty {
            guard MetalCompiler.isAvailable(for: platform) else { throw OnDeviceError("contiene shader Metal, che questa versione di iOS non sa salvare") }
            let library = folder.appendingPathComponent(libraryName)
            try MetalCompiler.compile(shaders, headers: headers, sdk: sdk, macros: [:], fastMath: true, to: library)
            result.files.append((libraryName, library))
        }
        return result
    }
}
