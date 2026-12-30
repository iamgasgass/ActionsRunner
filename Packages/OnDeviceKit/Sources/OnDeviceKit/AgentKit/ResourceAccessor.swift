// SPDX-License-Identifier: Apache-2.0
// Derivato da AgentKit 0.4.1 (Blackpaw Studio). Modificato: messaggi in italiano, vedi NOTICE.

import Foundation

/// A target's resource bundle as the build lays it out: `<Package>_<Target>.bundle` in the app, next to the executable.
public struct ResourceBundleSpec: Equatable, Sendable {
    /// The manifest's names for the package and target.
    public let package: String
    public let target: String
    public let files: [ResolvedResource]
    /// The package's `defaultLocalization`, written as the bundle's `CFBundleDevelopmentRegion`.
    public let defaultLocalization: String?
    /// The `Bundle.module` accessor compiled into the target.
    public let accessorSource: String

    /// `<Package>_<Target>.bundle`, the name SwiftPM gives it.
    public var directoryName: String { "\(package)_\(target).bundle" }

    public init(package: String, target: String, files: [ResolvedResource], defaultLocalization: String?, accessorSource: String) {
        self.package = package
        self.target = target
        self.files = files
        self.defaultLocalization = defaultLocalization
        self.accessorSource = accessorSource
    }
}

/// The source of `Bundle.module` for a target with resources, as SwiftPM would generate it: a lookup of the target's
/// resource bundle next to the app's executable. Written into the target's build folder and compiled with it.
public enum ResourceAccessor {
    public static let fileName = "resource_bundle_accessor.swift"

    public static func source(bundleName: String) -> String { code(path: "Bundle.main.bundleURL.appendingPathComponent(\(swiftLiteral(bundleName))).path", name: bundleName) }
    /// Per il codice che si esegue durante la compilazione.
    static func hostSource(folder: String) -> String { code(path: swiftLiteral(folder), name: (folder as NSString).lastPathComponent) }

    private static func code(path: String, name: String) -> String {
        let literal = swiftLiteral(name)
        return """
        import Foundation

        extension Foundation.Bundle {
            static let module: Bundle = {
                let path = \(path)
                guard let bundle = Bundle(path: path) else {
                    fatalError("could not load resource bundle \\(\(literal)): not found at \\(path)")
                }
                return bundle
            }()
        }

        """
    }

    /// `text` as a Swift string literal body that nothing in it can end or interpolate.
    private static func swiftLiteral(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F { out += "\\u{\(String(scalar.value, radix: 16))}" } else { out.unicodeScalars.append(scalar) }
            }
        }
        return out + "\""
    }
}
