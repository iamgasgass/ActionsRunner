/// I moduli che un plugin di build importa. Xcode li contiene solo per il Mac: questi hanno le stesse dichiarazioni, e parlano con l'app attraverso due file
/// JSON, quello con la descrizione del pacchetto (primo argomento) e quello con i comandi da eseguire (secondo).
enum PluginAPI {
    static let module = "PackagePlugin", xcodeModule = "XcodeProjectPlugin"
    static let xcodeSource = "@_exported import PackagePlugin\n"

    static let source = #"""
    @_exported import Foundation

    // MARK: Percorsi

    public struct Path: Hashable, Codable, CustomStringConvertible, Sendable, ExpressibleByStringLiteral {
        let text: String
        public init(_ string: String) { text = string.count > 1 && string.hasSuffix("/") ? String(string.dropLast()) : string }
        public init(stringLiteral value: String) { self.init(value) }
        public init(from decoder: any Decoder) throws { self.init(try decoder.singleValueContainer().decode(String.self)) }
        public func encode(to encoder: any Encoder) throws { var container = encoder.singleValueContainer(); try container.encode(text) }
        public var string: String { text }
        public var description: String { text }
        public var lastComponent: String { text == "/" ? "/" : text.split(separator: "/").last.map(String.init) ?? "" }
        public var stem: String {
            let name = lastComponent
            guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return name }
            return String(name[..<dot])
        }
        public var `extension`: String? {
            let name = lastComponent
            guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return nil }
            return String(name[name.index(after: dot)...])
        }
        public func removingLastComponent() -> Path {
            guard let slash = text.lastIndex(of: "/") else { return Path(".") }
            return Path(slash == text.startIndex ? "/" : String(text[..<slash]))
        }
        public func appending(subpath: String) -> Path { Path(text + (text.hasSuffix("/") ? "" : "/") + subpath) }
        public func appending(_ components: [String]) -> Path { components.reduce(self) { $0.appending(subpath: $1) } }
        public func appending(_ components: String...) -> Path { appending(components) }
    }
    extension Path { init(_ url: URL) { self.init(url.path) } }

    public struct FileList: Sequence, RandomAccessCollection, Sendable {
        let files: [File]
        init(_ files: [File]) { self.files = files }
        public struct Iterator: IteratorProtocol {
            var files: ArraySlice<File>
            public mutating func next() -> File? { files.popFirst() }
        }
        public func makeIterator() -> Iterator { Iterator(files: files[...]) }
        public var startIndex: Int { files.startIndex }
        public var endIndex: Int { files.endIndex }
        public func index(after i: Int) -> Int { i + 1 }
        public func index(before i: Int) -> Int { i - 1 }
        public subscript(i: Int) -> File { files[i] }
    }
    public struct PathList: Sequence, Sendable {
        let paths: [Path]
        public struct Iterator: IteratorProtocol {
            var paths: ArraySlice<Path>
            public mutating func next() -> Path? { paths.popFirst() }
        }
        public func makeIterator() -> Iterator { Iterator(paths: paths[...]) }
    }
    public struct File: Sendable {
        public let url: URL
        public let type: FileType
        public var path: Path { Path(url) }
    }
    public enum FileType: String, Sendable, Codable { case source, header, resource, unknown }

    // MARK: Pacchetti

    public struct ToolsVersion: Sendable, Codable { public let major, minor, patch: Int }
    public enum PackageOrigin: Sendable { case root, local(path: String), repository(url: String, displayVersion: String, scmRevision: String), registry(identity: String, displayVersion: String) }

    public struct Package: Identifiable, Sendable {
        public typealias ID = String
        public let id: ID
        public let displayName: String
        public let directory: Path
        public let directoryURL: URL
        public let origin: PackageOrigin
        public let toolsVersion: ToolsVersion
        public let dependencies: [PackageDependency]
        public let products: [any Product]
        public let targets: [any Target]
    }
    public struct PackageDependency: Sendable {
        let packages: [Package]
        public var package: Package { packages[0] }
    }
    extension Package {
        public func targets(named names: [String]) throws -> [any Target] {
            try names.map { name in
                guard let found = targets.first(where: { $0.name == name }) else { throw PluginContextError.targetNotFound(name: name, package: self) }
                return found
            }
        }
        public func products(named names: [String]) throws -> [any Product] {
            try names.map { name in
                guard let found = products.first(where: { $0.name == name }) else { throw PluginContextError.productNotFound(name: name, package: self) }
                return found
            }
        }
        public func targets<T: Target>(ofType: T.Type) -> [T] { targets.compactMap { $0 as? T } }
        public func products<T: Product>(ofType: T.Type) -> [T] { products.compactMap { $0 as? T } }
        public var sourceModules: [any SourceModuleTarget] { targets.compactMap { $0 as? any SourceModuleTarget } }
    }

    public protocol Product: Sendable {
        typealias ID = String
        var id: ID { get }
        var name: String { get }
        var targets: [any Target] { get }
    }
    extension Product { public var sourceModules: [any SourceModuleTarget] { targets.compactMap { $0 as? any SourceModuleTarget } } }
    public struct ExecutableProduct: Product {
        public let id: String, name: String
        public let targets: [any Target]
        public let mainTarget: any Target
    }
    public struct LibraryProduct: Product {
        public enum Kind: Sendable { case `static`, dynamic, automatic }
        public let id: String, name: String
        public let targets: [any Target]
        public let kind: Kind
    }

    public protocol Target: Sendable {
        typealias ID = String
        var id: ID { get }
        var name: String { get }
        var directory: Path { get }
        var directoryURL: URL { get }
        var dependencies: [TargetDependency] { get }
    }
    public enum TargetDependency: Sendable { case target(any Target), product(any Product) }
    extension Target {
        public var sourceModule: (any SourceModuleTarget)? { self as? any SourceModuleTarget }
        public var recursiveTargetDependencies: [any Target] {
            var seen = Set<String>(), result: [any Target] = []
            func visit(_ target: any Target) {
                guard seen.insert(target.id).inserted else { return }
                target.dependencies.forEach(visit)
                result.append(target)
            }
            func visit(_ dependency: TargetDependency) {
                switch dependency {
                case .target(let target): visit(target)
                case .product(let product): product.targets.forEach(visit)
                }
            }
            dependencies.forEach(visit)
            return result
        }
    }
    public enum ModuleKind: String, Sendable, Codable { case generic, executable, snippet, test, macro }
    public protocol SourceModuleTarget: Target {
        var moduleName: String { get }
        var kind: ModuleKind { get }
        var sourceFiles: FileList { get }
        var linkedLibraries: [String] { get }
        var linkedFrameworks: [String] { get }
        var pluginGeneratedSources: [URL] { get }
        var pluginGeneratedResources: [URL] { get }
    }
    extension SourceModuleTarget {
        public func sourceFiles(withSuffix suffix: String) -> FileList { FileList(sourceFiles.filter { $0.url.lastPathComponent.hasSuffix(suffix) }) }
    }
    public struct SwiftSourceModuleTarget: SourceModuleTarget {
        public let id: String, name: String, directory: Path, directoryURL: URL
        public let dependencies: [TargetDependency]
        public let moduleName: String, kind: ModuleKind, sourceFiles: FileList
        public let compilationConditions: [String], linkedLibraries: [String], linkedFrameworks: [String]
        public let pluginGeneratedSources: [URL], pluginGeneratedResources: [URL]
    }
    public struct ClangSourceModuleTarget: SourceModuleTarget {
        public let id: String, name: String, directory: Path, directoryURL: URL
        public let dependencies: [TargetDependency]
        public let moduleName: String, kind: ModuleKind, sourceFiles: FileList
        public let preprocessorDefinitions: [String], headerSearchPaths: [String]
        public let publicHeadersDirectory: Path?, publicHeadersDirectoryURL: URL?
        public let linkedLibraries: [String], linkedFrameworks: [String]
        public let pluginGeneratedSources: [URL], pluginGeneratedResources: [URL]
    }
    public struct BinaryArtifactTarget: Target {
        public enum Kind: Sendable { case xcframework, artifactsArchive }
        public enum Origin: Sendable { case local, remote(url: String) }
        public let id: String, name: String, directory: Path, directoryURL: URL
        public let dependencies: [TargetDependency]
        public let kind: Kind, origin: Origin, artifact: Path, artifactURL: URL
    }
    public struct SystemLibraryTarget: Target {
        public let id: String, name: String, directory: Path, directoryURL: URL
        public let dependencies: [TargetDependency]
        public let pkgConfig: String?, compilerFlags: [String], linkerFlags: [String]
    }

    // MARK: Progetti di Xcode

    public struct XcodeProject: Identifiable, Sendable {
        public let id: String, displayName: String, directory: Path, directoryURL: URL
        public let filePaths: PathList
        public let targets: [XcodeTarget]
    }
    public struct XcodeTarget: Identifiable, Sendable {
        public let id: String, displayName: String
        public let product: XcodeProduct?
        public let inputFiles: FileList
        public let dependencies: [XcodeTargetDependency]
    }
    public enum XcodeTargetDependency: Sendable { case target(XcodeTarget), product(any Product) }
    public struct XcodeProduct: Sendable {
        public enum Kind: Sendable { case application, executable, framework, library, other(String) }
        public let name: String, kind: Kind
    }
    public struct XcodePluginContext: Sendable {
        public let xcodeProject: XcodeProject
        public let pluginWorkDirectory: Path
        public let pluginWorkDirectoryURL: URL
        let tools: [String: String]
        public func tool(named name: String) throws -> PluginContext.Tool { try PluginContext.tool(name, in: tools) }
    }
    public protocol XcodeBuildToolPlugin: BuildToolPlugin {
        func createBuildCommands(context: XcodePluginContext, target: XcodeTarget) throws -> [Command]
    }
    public protocol XcodeCommandPlugin: CommandPlugin {
        func performCommand(context: XcodePluginContext, arguments: [String]) throws
    }

    // MARK: Plugin

    public struct PluginContext: Sendable {
        public let package: Package
        public let pluginWorkDirectory: Path
        public let pluginWorkDirectoryURL: URL
        let tools: [String: String]
        public struct Tool: Sendable {
            public let name: String
            public let url: URL
            public var path: Path { Path(url) }
        }
        public func tool(named name: String) throws -> Tool { try Self.tool(name, in: tools) }
        static func tool(_ name: String, in tools: [String: String]) throws -> Tool {
            guard let path = tools[name] ?? tools.first(where: { $0.key.lowercased() == name.lowercased() })?.value ?? standard[name] else { throw PluginContextError.toolNotFound(name: name) }
            return Tool(name: name, url: URL(fileURLWithPath: path))
        }
        /// Quelli del sistema: li esegue la shell dell'app.
        static let standard: [String: String] = {
            var result: [String: String] = [:]
            for name in ["sh", "bash", "zsh", "cat", "cp", "mkdir", "mv", "rm", "ln", "ls", "echo", "date", "chmod", "pwd", "test"] { result[name] = "/bin/" + name }
            for name in ["env", "touch", "sed", "awk", "grep", "find", "sort", "head", "tail", "cut", "tr", "wc", "uniq", "xargs", "python3", "git", "printf", "basename", "dirname", "tee"] { result[name] = "/usr/bin/" + name }
            return result
        }()
    }
    public enum PluginContextError: Error, CustomStringConvertible, LocalizedError {
        case toolNotFound(name: String), toolNotSupportedOnTargetPlatform(name: String), targetNotFound(name: String, package: Package), productNotFound(name: String, package: Package)
        public var description: String {
            switch self {
            case .toolNotFound(let name): "Plugin does not have access to a tool named ‘\(name)’"
            case .toolNotSupportedOnTargetPlatform(let name): "Tool named ‘\(name)’ is not supported on the target platform"
            case .targetNotFound(let name, let package): "Package ‘\(package.displayName)’ has no target named ‘\(name)’"
            case .productNotFound(let name, let package): "Package ‘\(package.displayName)’ has no product named ‘\(name)’"
            }
        }
        public var errorDescription: String? { description }
    }

    public enum Command: Sendable {
        case buildCommand(displayName: String?, executable: URL, arguments: [String], environment: [String: String] = [:], inputFiles: [URL] = [], outputFiles: [URL] = [])
        case prebuildCommand(displayName: String?, executable: URL, arguments: [String], environment: [String: String] = [:], outputFilesDirectory: URL)

        @_disfavoredOverload
        public static func buildCommand(displayName: String?, executable: Path, arguments: [any CustomStringConvertible], environment: [String: any CustomStringConvertible] = [:],
                                        inputFiles: [Path] = [], outputFiles: [Path] = []) -> Command {
            .buildCommand(displayName: displayName, executable: URL(fileURLWithPath: executable.text), arguments: arguments.map(\.description), environment: environment.mapValues(\.description),
                          inputFiles: inputFiles.map { URL(fileURLWithPath: $0.text) }, outputFiles: outputFiles.map { URL(fileURLWithPath: $0.text) })
        }
        @_disfavoredOverload
        public static func prebuildCommand(displayName: String?, executable: Path, arguments: [any CustomStringConvertible], environment: [String: any CustomStringConvertible] = [:],
                                           outputFilesDirectory: Path) -> Command {
            .prebuildCommand(displayName: displayName, executable: URL(fileURLWithPath: executable.text), arguments: arguments.map(\.description), environment: environment.mapValues(\.description),
                             outputFilesDirectory: URL(fileURLWithPath: outputFilesDirectory.text))
        }
    }

    public protocol Plugin { init() }
    public protocol BuildToolPlugin: Plugin {
        func createBuildCommands(context: PluginContext, target: any Target) async throws -> [Command]
    }
    public protocol CommandPlugin: Plugin {
        func performCommand(context: PluginContext, arguments: [String]) async throws
    }

    public struct Diagnostics {
        public enum Severity: String, Encodable, Sendable { case error, warning, remark }
        static let lock = NSLock()
        nonisolated(unsafe) static var hasErrors = false
        public static func emit(_ severity: Severity, _ description: String, file: String? = #file, line: Int? = #line) {
            lock.withLock { if severity == .error { hasErrors = true } }
            FileHandle.standardError.write(Data("\(severity == .remark ? "note" : severity.rawValue): \(description)\n".utf8))
        }
        public static func error(_ message: String, file: String? = #file, line: Int? = #line) { emit(.error, message, file: file, line: line) }
        public static func warning(_ message: String, file: String? = #file, line: Int? = #line) { emit(.warning, message, file: file, line: line) }
        public static func remark(_ message: String, file: String? = #file, line: Int? = #line) { emit(.remark, message, file: file, line: line) }
        public static func progress(_ message: String) { emit(.remark, message) }
    }

    public struct ArgumentExtractor {
        private var arguments: [String]
        private let literals: [String]
        public init(_ arguments: [String]) {
            let parts = arguments.split(separator: "--", maxSplits: 1, omittingEmptySubsequences: false)
            self.arguments = parts.first.map(Array.init) ?? []
            literals = parts.count == 2 ? Array(parts[1]) : []
        }
        public mutating func extractOption(named name: String) -> [String] {
            var values: [String] = [], index = 0
            while index < arguments.count {
                if arguments[index] == "--\(name)" {
                    arguments.remove(at: index)
                    if index < arguments.count, !arguments[index].hasPrefix("--") { values.append(arguments.remove(at: index)) }
                } else if arguments[index].hasPrefix("--\(name)=") { values.append(String(arguments.remove(at: index).dropFirst(name.count + 3))) }
                else { index += 1 }
            }
            return values
        }
        public mutating func extractFlag(named name: String) -> Int {
            let before = arguments.count
            arguments.removeAll { $0 == "--\(name)" }
            return before - arguments.count
        }
        public var unextractedOptionsOrFlags: [String] { arguments.filter { $0.hasPrefix("--") } }
        public var remainingArguments: [String] { arguments + literals }
    }

    // MARK: Dialogo con l'app

    struct Input: Decodable {
        struct FileItem: Decodable { let path: String, type: FileType }
        struct TargetItem: Decodable {
            let id, name, directory, type: String
            let kind: ModuleKind, moduleName: String, files: [FileItem], dependencies: [Need]
            let conditions, libraries, frameworks, headers: [String]
            let publicHeaders, artifact, url: String?
        }
        struct Need: Decodable { let target, product: String? }
        struct ProductItem: Decodable { let id, name, kind: String, targets: [String] }
        struct PackageItem: Decodable { let id, name, directory: String, version: [Int], tag, commit, url: String?, dependencies, products, targets: [String] }
        struct XcodeTargetItem: Decodable { let name, product, kind: String, files: [FileItem], dependencies: [String] }
        struct Project: Decodable { let name, directory: String, targets: [XcodeTargetItem] }
        let packages: [PackageItem], products: [ProductItem], targets: [TargetItem]
        let package, target: String, project: Project?
        let work: String, tools: [String: String]
    }
    struct Output: Encodable {
        struct Item: Encodable { var name: String?, executable: String, arguments: [String], environment: [String: String], inputs: [String], outputs: [String], folder: String? }
        var commands: [Item] = []
    }

    final class Graph {
        let input: Input
        var targets: [String: any Target] = [:], products: [String: any Product] = [:], packages: [String: Package] = [:]
        init(_ input: Input) { self.input = input }

        func files(_ items: [Input.FileItem]) -> FileList { FileList(items.map { File(url: URL(fileURLWithPath: $0.path), type: $0.type) }) }

        func target(_ id: String) -> (any Target)? {
            if let ready = targets[id] { return ready }
            guard let item = input.targets.first(where: { $0.id == id }) else { return nil }
            let needs = item.dependencies.compactMap { need in need.target.flatMap(target).map(TargetDependency.target) ?? need.product.flatMap(product).map(TargetDependency.product) }
            let directory = Path(item.directory), url = URL(fileURLWithPath: item.directory, isDirectory: true)
            let result: any Target
            switch item.type {
            case "swift": result = SwiftSourceModuleTarget(id: id, name: item.name, directory: directory, directoryURL: url, dependencies: needs, moduleName: item.moduleName, kind: item.kind, sourceFiles: files(item.files),
                                                           compilationConditions: item.conditions, linkedLibraries: item.libraries, linkedFrameworks: item.frameworks, pluginGeneratedSources: [], pluginGeneratedResources: [])
            case "clang": result = ClangSourceModuleTarget(id: id, name: item.name, directory: directory, directoryURL: url, dependencies: needs, moduleName: item.moduleName, kind: item.kind, sourceFiles: files(item.files),
                                                           preprocessorDefinitions: item.conditions, headerSearchPaths: item.headers, publicHeadersDirectory: item.publicHeaders.map { Path($0) },
                                                           publicHeadersDirectoryURL: item.publicHeaders.map { URL(fileURLWithPath: $0) }, linkedLibraries: item.libraries, linkedFrameworks: item.frameworks,
                                                           pluginGeneratedSources: [], pluginGeneratedResources: [])
            case "binary":
                let artifact = item.artifact ?? item.directory
                result = BinaryArtifactTarget(id: id, name: item.name, directory: directory, directoryURL: url, dependencies: needs, kind: artifact.hasSuffix(".xcframework") ? .xcframework : .artifactsArchive,
                                              origin: item.url.map { .remote(url: $0) } ?? .local, artifact: Path(artifact), artifactURL: URL(fileURLWithPath: artifact))
            default: result = SystemLibraryTarget(id: id, name: item.name, directory: directory, directoryURL: url, dependencies: needs, pkgConfig: nil, compilerFlags: [], linkerFlags: [])
            }
            targets[id] = result
            return result
        }
        func product(_ id: String) -> (any Product)? {
            if let ready = products[id] { return ready }
            guard let item = input.products.first(where: { $0.id == id }) else { return nil }
            let list = item.targets.compactMap(target), main = list.first { ($0 as? any SourceModuleTarget)?.kind == .executable } ?? list.first
            let result: any Product
            if item.kind == "executable", let main { result = ExecutableProduct(id: id, name: item.name, targets: list, mainTarget: main) }
            else { result = LibraryProduct(id: id, name: item.name, targets: list, kind: .automatic) }
            products[id] = result
            return result
        }
        func package(_ id: String) -> Package? {
            if let ready = packages[id] { return ready }
            guard let item = input.packages.first(where: { $0.id == id }) else { return nil }
            let origin: PackageOrigin = item.url.map { .repository(url: $0, displayVersion: item.tag ?? "", scmRevision: item.commit ?? "") } ?? (id == input.package ? .root : .local(path: item.directory))
            let result = Package(id: id, displayName: item.name, directory: Path(item.directory), directoryURL: URL(fileURLWithPath: item.directory, isDirectory: true), origin: origin,
                                 toolsVersion: ToolsVersion(major: item.version[0], minor: item.version[1], patch: item.version[2]),
                                 dependencies: item.dependencies.compactMap(package).map { PackageDependency(packages: [$0]) }, products: item.products.compactMap(product), targets: item.targets.compactMap(target))
            packages[id] = result
            return result
        }
        func project(_ item: Input.Project) -> XcodeProject {
            var made: [String: XcodeTarget] = [:]
            func target(_ name: String) -> XcodeTarget? {
                if let ready = made[name] { return ready }
                guard let found = item.targets.first(where: { $0.name == name }) else { return nil }
                let kind: XcodeProduct.Kind = switch found.kind { case "app": .application; case "library": .framework; default: .other(found.kind) }
                let result = XcodeTarget(id: name, displayName: name, product: XcodeProduct(name: found.product, kind: kind), inputFiles: files(found.files),
                                         dependencies: found.dependencies.compactMap(target).map(XcodeTargetDependency.target))
                made[name] = result
                return result
            }
            let targets = item.targets.compactMap { target($0.name) }
            return XcodeProject(id: item.name, displayName: item.name, directory: Path(item.directory), directoryURL: URL(fileURLWithPath: item.directory, isDirectory: true),
                                filePaths: PathList(paths: Set(item.targets.flatMap { $0.files.map(\.path) }).sorted().map { Path($0) }), targets: targets)
        }
    }

    struct PluginFailure: Error, CustomStringConvertible { let description: String }

    extension Plugin {
        public static func main() async throws {
            do {
                let arguments = CommandLine.arguments
                let input = try JSONDecoder().decode(Input.self, from: Data(contentsOf: URL(fileURLWithPath: arguments[1]))), graph = Graph(input)
                let work = Path(input.work), folder = URL(fileURLWithPath: input.work, isDirectory: true), commands: [Command]
                if let item = input.project {
                    guard let plugin = self.init() as? any XcodeBuildToolPlugin else { throw PluginFailure(description: "the plugin does not support Xcode projects") }
                    let project = graph.project(item)
                    guard let target = project.targets.first(where: { $0.id == input.target }) else { throw PluginFailure(description: "missing target") }
                    commands = try plugin.createBuildCommands(context: XcodePluginContext(xcodeProject: project, pluginWorkDirectory: work, pluginWorkDirectoryURL: folder, tools: input.tools), target: target)
                } else {
                    guard let plugin = self.init() as? any BuildToolPlugin else { throw PluginFailure(description: "the plugin is not a build tool") }
                    guard let package = graph.package(input.package), let target = graph.target(input.target) else { throw PluginFailure(description: "missing target") }
                    commands = try await plugin.createBuildCommands(context: PluginContext(package: package, pluginWorkDirectory: work, pluginWorkDirectoryURL: folder, tools: input.tools), target: target)
                }
                var output = Output()
                for command in commands {
                    switch command {
                    case .buildCommand(let name, let executable, let arguments, let environment, let inputs, let outputs):
                        output.commands.append(.init(name: name, executable: executable.path, arguments: arguments, environment: environment, inputs: inputs.map(\.path), outputs: outputs.map(\.path), folder: nil))
                    case .prebuildCommand(let name, let executable, let arguments, let environment, let directory):
                        output.commands.append(.init(name: name, executable: executable.path, arguments: arguments, environment: environment, inputs: [], outputs: [], folder: directory.path))
                    }
                }
                try JSONEncoder().encode(output).write(to: URL(fileURLWithPath: arguments[2]))
                exit(Diagnostics.lock.withLock { Diagnostics.hasErrors } ? 1 : 0)
            } catch {
                FileHandle.standardError.write(Data("error: \(error)\n".utf8))
                exit(1)
            }
        }
    }

    """#
}
