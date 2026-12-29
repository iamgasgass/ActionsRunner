import Foundation

/// Plugin di build dei pacchetti: iOS non può avviarli, ma alcuni controllano soltanto lo stile e l'app è la stessa anche senza.
enum BuildPlugins {
    private static let checks: Set<String> = ["swiftlint", "swiftlintplugin", "swiftlintplugins", "swiftlintbuildtoolplugin", "swiftlintbuildtool", "swiftlintcommandplugin", "swiftlintprebuildplugin", "swiftlintfix",
                                              "swiftformat", "swiftformatplugin", "swiftformatbuildtoolplugin", "swiftformatlintbuildtoolplugin", "lintplugin", "formatplugin", "lintbuildplugin", "formatbuildplugin", "periphery"]

    /// Il nome può avere davanti `plugin:`, come nei progetti di Xcode.
    static func onlyChecks(_ name: String) -> Bool {
        let bare = name.hasPrefix("plugin:") ? String(name.dropFirst(7)) : name
        return checks.contains(bare.lowercased().filter { $0.isLetter || $0.isNumber })
    }
}
