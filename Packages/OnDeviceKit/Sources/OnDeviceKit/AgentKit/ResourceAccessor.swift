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
    static let embeddedName = "embedded_resources.swift", nativeName = "resource_bundle_accessor"

    /// `PackageResources`, come lo scrive SwiftPM: una costante per file.
    static func embedded(_ files: [URL]) throws -> String {
        let constants = try files.map { file in
            let name = String(file.lastPathComponent.unicodeScalars.map { $0.isASCII && !CharacterSet.alphanumerics.contains($0) ? "_" : Character($0) })
            return "static let \(name.first?.isNumber == true ? "_" : "")\(name): [UInt8] = [\(try Data(contentsOf: file).map(String.init).joined(separator: ","))]\n"
        }
        return "struct PackageResources {\n\(constants.joined())}\n"
    }

    /// L'equivalente di `Bundle.module` per Objective-C.
    static func native(module: String, bundleName: String) -> (header: String, source: String) {
        let function = "\(module)_SWIFTPM_MODULE_BUNDLE"
        return ("""
        #import <Foundation/Foundation.h>
        #if __cplusplus
        extern "C" {
        #endif
        NSBundle *\(function)(void);
        #define SWIFTPM_MODULE_BUNDLE \(function)()
        #if __cplusplus
        }
        #endif

        """, """
        #import <Foundation/Foundation.h>
        NSBundle *\(function)(void) {
            static NSBundle *bundle;
            static dispatch_once_t once;
            dispatch_once(&once, ^{
                NSURL *place = [[[NSBundle mainBundle] bundleURL] URLByAppendingPathComponent:@\(swiftLiteral(bundleName))];
                bundle = [[NSBundle alloc] initWithPath:[place path]];
                if (!bundle) [NSException raise:NSInternalInconsistencyException format:@"could not load resource bundle: not found at %@", [place path]];
            });
            return bundle;
        }

        """)
    }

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
