import Foundation

/// swift-syntax, con cui sono scritte le macro: l'app contiene quello di Xcode, già compilato e firmato.
enum SwiftSyntaxPackage {
    static func isIt(_ url: String) -> Bool {
        guard let identity = try? PackageURL.normalize(url) else { return PackageManifest.packageName(of: url) == "swift-syntax" }
        return identity.isGitHub && ["swiftlang", "apple"].contains(identity.owner.lowercased()) && identity.repo.lowercased() == "swift-syntax"
    }

    static func provides(_ need: ExternalDependency, in manifest: PackageManifest) -> Bool {
        manifest.dependency(for: need).map { isIt($0.url) } ?? false
    }

    /// Il modulo con cui una macro si presenta al compilatore. Xcode non lo contiene, perché le sue macro sono librerie; qui basta la dichiarazione:
    /// il programma non si avvia, e i tipi si cercano per nome.
    static let compilerPlugin = """
    @_exported import SwiftSyntaxMacros

    public protocol CompilerPlugin {
        init()
        var providingMacros: [Macro.Type] { get }
    }
    extension CompilerPlugin {
        public static func main() throws {}
    }

    """
    static let compilerPluginModule = "SwiftCompilerPlugin"
}
