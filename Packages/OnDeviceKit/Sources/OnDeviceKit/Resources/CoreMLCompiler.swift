import Foundation
#if canImport(CoreML)
import CoreML
#endif

/// Modelli Core ML: li traduce iOS stesso, e da ciò che accettano e restituiscono si scrive la classe che Xcode genererebbe.
enum CoreMLCompiler {
    static let extensions: Set<String> = ["mlmodel", "mlpackage"]

    static var isAvailable: Bool {
        #if canImport(CoreML)
        true
        #else
        false
        #endif
    }

    /// Un valore in ingresso o in uscita.
    struct Feature: Equatable {
        enum Kind: Equatable {
            case int64, double, string, multiArray, sequence
            case image(width: Int, height: Int, format: UInt32)
            case dictionary(key: String)
        }
        let name: String
        let kind: Kind
        var isOptional = false

        var type: String {
            switch kind {
            case .int64: "Int64"
            case .double: "Double"
            case .string: "String"
            case .multiArray: "MLMultiArray"
            case .sequence: "MLSequence"
            case .image: "CVPixelBuffer"
            case .dictionary(let key): "[\(key) : Double]"
            }
        }
        /// Il parametro con cui si crea un `MLFeatureValue`, e il modo di rileggerlo.
        func wrap(_ value: String) -> String {
            switch kind {
            case .int64: "MLFeatureValue(int64: \(value))"
            case .double: "MLFeatureValue(double: \(value))"
            case .string: "MLFeatureValue(string: \(value))"
            case .multiArray: "MLFeatureValue(multiArray: \(value))"
            case .sequence: "MLFeatureValue(sequence: \(value))"
            case .image: "MLFeatureValue(pixelBuffer: \(value))"
            case .dictionary: "try! MLFeatureValue(dictionary: \(value) as [AnyHashable : NSNumber])"
            }
        }
        var read: String {
            switch kind {
            case .int64: "int64Value"
            case .double: "doubleValue"
            case .string: "stringValue"
            case .multiArray: "multiArrayValue!"
            case .sequence: "sequenceValue!"
            case .image: "imageBufferValue!"
            case .dictionary: "dictionaryValue as! \(type)"
            }
        }
    }

    // MARK: Codice

    static func source(name: String, inputs: [Feature], outputs: [Feature], bundle: String = "Bundle(for: self)") throws -> String {
        let className = BuildSettings.moduleName(name)
        func id(_ feature: Feature) -> String { DataModel.escaped(BuildSettings.moduleName(feature.name)) }
        func literal(_ text: String) -> String { "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\n", with: " ") + "\"" }
        guard !outputs.contains(where: \.isOptional) else { throw OnDeviceError("il modello \(name) ha risultati facoltativi, che non so descrivere") }

        let names = inputs.map(id)
        guard Set(names).count == names.count, Set(outputs.map(id)).count == outputs.count else { throw OnDeviceError("il modello \(name) ha valori con nomi troppo simili") }
        func parameters() -> String { zip(names, inputs).map { "\($0): \($1.type)\($1.isOptional ? "? = nil" : "")" }.joined(separator: ", ") }
        let arguments = names.map { "\($0): \($0)" }.joined(separator: ", ")

        // Le classi di Core ML non sono `Sendable`: in Swift 6, con tutto sul MainActor, `load` e `prediction` darebbero errore.
        var text = "@preconcurrency import CoreML\nimport Foundation\n\n/// Valori in ingresso di \(name)\n@available(iOS 12.0, *)\nclass \(className)Input : MLFeatureProvider {\n"
        for (name, feature) in zip(names, inputs) { text += "    var \(name): \(feature.type)\(feature.isOptional ? "?" : "")\n" }
        text += "    var featureNames: Set<String> { [\(inputs.map { literal($0.name) }.joined(separator: ", "))] }\n    func featureValue(for featureName: String) -> MLFeatureValue? {\n"
        for (name, feature) in zip(names, inputs) {
            text += "        if featureName == \(literal(feature.name)) { return \(feature.isOptional ? "\(name).map { \(feature.wrap("$0")) }" : feature.wrap(name)) }\n"
        }
        text += "        return nil\n    }\n    init(\(parameters())) {\n" + names.map { "        self.\($0) = \($0)\n" }.joined() + "    }\n"
        // Un'immagine si può dare anche come CGImage o come file: la adatta Core ML.
        let images = inputs.filter { if case .image = $0.kind { true } else { false } }
        if !images.isEmpty, !images.contains(where: \.isOptional) {
            for (suffix, type, label) in [("With", "CGImage", "cgImage"), ("At", "URL", "imageAt")] {
                let list = zip(names, inputs).map { name, feature in images.contains(feature) ? "\(name)\(suffix) \(name): \(type)" : "\(name): \(feature.type)\(feature.isOptional ? "? = nil" : "")" }
                let values = zip(names, inputs).map { name, feature in
                    guard case .image(let width, let height, let format) = feature.kind else { return "\(name): \(name)" }
                    return "\(name): try MLFeatureValue(\(label): \(name), pixelsWide: \(width), pixelsHigh: \(height), pixelFormatType: \(format), options: nil).imageBufferValue!"
                }
                text += "    @available(iOS 13.0, *)\n    convenience init(\(list.joined(separator: ", "))) throws {\n        self.init(\(values.joined(separator: ", ")))\n    }\n"
            }
        }
        text += "}\n\n/// Valori in uscita di \(name)\n@available(iOS 12.0, *)\nclass \(className)Output : MLFeatureProvider {\n    private let provider: MLFeatureProvider\n"
        for feature in outputs { text += "    var \(id(feature)): \(feature.type) { provider.featureValue(for: \(literal(feature.name)))!.\(feature.read) }\n" }
        text += """
            var featureNames: Set<String> { provider.featureNames }
            func featureValue(for featureName: String) -> MLFeatureValue? { provider.featureValue(for: featureName) }
            init(\(outputs.map { "\(id($0)): \($0.type)" }.joined(separator: ", "))) {
                provider = try! MLDictionaryFeatureProvider(dictionary: [\(outputs.isEmpty ? ":" : outputs.map { "\(literal($0.name)) : \($0.wrap(id($0)))" }.joined(separator: ", "))])
            }
            init(features: MLFeatureProvider) { provider = features }
        }

        /// Il modello \(name)
        @available(iOS 12.0, *)
        class \(className) {
            let model: MLModel
            class var urlOfModelInThisBundle: URL { \(bundle).url(forResource: \(literal(name)), withExtension: "mlmodelc")! }
            init(model: MLModel) { self.model = model }
            convenience init(configuration: MLModelConfiguration = MLModelConfiguration()) throws { try self.init(contentsOf: type(of: self).urlOfModelInThisBundle, configuration: configuration) }
            convenience init(contentsOf modelURL: URL) throws { try self.init(model: MLModel(contentsOf: modelURL)) }
            convenience init(contentsOf modelURL: URL, configuration: MLModelConfiguration) throws { try self.init(model: MLModel(contentsOf: modelURL, configuration: configuration)) }
            @available(iOS 14.0, *)
            class func load(configuration: MLModelConfiguration = MLModelConfiguration(), completionHandler handler: @escaping (Swift.Result<\(className), Error>) -> Void) {
                load(contentsOf: urlOfModelInThisBundle, configuration: configuration, completionHandler: handler)
            }
            @available(iOS 15.0, *)
            class func load(configuration: MLModelConfiguration = MLModelConfiguration()) async throws -> \(className) { try await load(contentsOf: urlOfModelInThisBundle, configuration: configuration) }
            @available(iOS 14.0, *)
            class func load(contentsOf modelURL: URL, configuration: MLModelConfiguration = MLModelConfiguration(), completionHandler handler: @escaping (Swift.Result<\(className), Error>) -> Void) {
                MLModel.load(contentsOf: modelURL, configuration: configuration) { handler($0.map { \(className)(model: $0) }) }
            }
            @available(iOS 15.0, *)
            class func load(contentsOf modelURL: URL, configuration: MLModelConfiguration = MLModelConfiguration()) async throws -> \(className) {
                \(className)(model: try await MLModel.load(contentsOf: modelURL, configuration: configuration))
            }
            func prediction(input: \(className)Input) throws -> \(className)Output { try prediction(input: input, options: MLPredictionOptions()) }
            func prediction(input: \(className)Input, options: MLPredictionOptions) throws -> \(className)Output { \(className)Output(features: try model.prediction(from: input, options: options)) }
            @available(iOS 17.0, *)
            func prediction(input: \(className)Input, options: MLPredictionOptions = MLPredictionOptions()) async throws -> \(className)Output {
                \(className)Output(features: try await model.prediction(from: input, options: options))
            }

        """
        text += inputs.isEmpty ? "" : "    func prediction(\(parameters())) throws -> \(className)Output { try prediction(input: \(className)Input(\(arguments))) }\n"
        return text + """
            func predictions(inputs: [\(className)Input], options: MLPredictionOptions = MLPredictionOptions()) throws -> [\(className)Output] {
                let results = try model.predictions(from: MLArrayBatchProvider(array: inputs), options: options)
                return (0 ..< results.count).map { \(className)Output(features: results.features(at: $0)) }
            }
        }

        """
    }

    // MARK: Traduzione

    /// - sources: falso se il progetto non vuole la classe (`COREML_CODEGEN_LANGUAGE = None`) o non ha codice Swift.
    static func compile(_ models: [URL], sources: Bool, bundle: String = "Bundle(for: self)", into folder: URL) throws -> CompiledResources {
        #if canImport(CoreML)
        var result = CompiledResources(), code = ""
        let fm = FileManager.default
        for url in models {
            let name = url.deletingPathExtension().lastPathComponent, target = folder.appendingPathComponent("\(name).mlmodelc", isDirectory: true)
            let note = folder.appendingPathComponent("\(name).key")
            let files = FileTree.allFiles(in: url).map { ($0.0, $0.1) }
            let key = SourceDigest.compute(files: try (files.isEmpty ? [("", url)] : files).map { ($0.0, try Data(contentsOf: $0.1, options: .alwaysMapped)) }, salt: [ProcessInfo.processInfo.operatingSystemVersionString])
            // Un modello può pesare centinaia di MB: si ritraduce solo se cambia.
            if (try? String(contentsOf: note, encoding: .utf8)) != key || !fm.fileExists(atPath: target.path) {
                try? fm.removeItem(at: note)
                try? fm.removeItem(at: target)
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                let compiled: URL
                do { compiled = try MLModel.compileModel(at: url) } catch { throw OnDeviceError("\(url.lastPathComponent): \(error.localizedDescription)") }
                try fm.moveItem(at: compiled, to: target)
                try key.write(to: note, atomically: true, encoding: .utf8)
            }
            result.files += FileTree.allFiles(in: target).map { ("\(name).mlmodelc/\($0.0)", $0.1) }
            guard sources else { continue }
            let configuration = MLModelConfiguration()
            configuration.computeUnits = .cpuOnly
            let description = try MLModel(contentsOf: target, configuration: configuration).modelDescription
            code += try source(name: name, inputs: try features(description.inputDescriptionsByName, of: name), outputs: try features(description.outputDescriptionsByName, of: name), bundle: bundle)
        }
        if !code.isEmpty { result.sources.append(try ResourceCompiler.write(code, as: "GeneratedModels.swift", in: folder)) }
        return result
        #else
        throw OnDeviceError("Core ML non è disponibile.")
        #endif
    }

    #if canImport(CoreML)
    private static func features(_ all: [String: MLFeatureDescription], of model: String) throws -> [Feature] {
        try all.values.sorted { $0.name < $1.name }.map { item in
            let kind: Feature.Kind
            switch item.type {
            case .int64: kind = .int64
            case .double: kind = .double
            case .string: kind = .string
            case .multiArray: kind = .multiArray
            case .sequence: kind = .sequence
            case .image:
                guard let limits = item.imageConstraint else { throw OnDeviceError("il modello \(model) ha un'immagine senza dimensioni") }
                kind = .image(width: limits.pixelsWide, height: limits.pixelsHigh, format: limits.pixelFormatType)
            case .dictionary: kind = .dictionary(key: item.dictionaryConstraint?.keyType == .string ? "String" : "Int64")
            default: throw OnDeviceError("il modello \(model) usa un tipo di dati che non so descrivere (\(item.name))")
            }
            return Feature(name: item.name, kind: kind, isOptional: item.isOptional)
        }
    }
    #endif
}
