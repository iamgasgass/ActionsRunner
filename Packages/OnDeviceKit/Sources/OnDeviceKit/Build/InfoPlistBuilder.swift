import Foundation

/// Compone l'`Info.plist` dell'app come farebbe Xcode.
struct InfoPlistBuilder {
    let target: ProjectTarget
    let sourceRoot: URL
    let root: URL
    var overlay: URL?
    /// La versione cambiata dagli script vale più di quella del progetto.
    var scripted: URL?
    let executableName: String
    let minOS: String
    let sdkVersion: String
    let platform: BuildPlatform
    /// Vero se lo storyboard con questo nome, già compilato, è tra i file preparati su GitHub.
    var hasStoryboard: (String) -> Bool = { _ in false }

    /// La cartella con `xcode.json`: le chiavi con cui Xcode dichiara la propria versione, che qualche servizio controlla.
    var resources: URL?
    var sdk: URL?

    private var isExtension: Bool { target.kind == .appExtension }

    private static let listKeys: Set<String> = ["UISupportedInterfaceOrientations", "UIBackgroundModes", "UIRequiredDeviceCapabilities",
                                                "UISupportedExternalAccessoryProtocols", "NSBonjourServices"]

    /// `assets`: le chiavi che dipendono dai cataloghi.
    func build(assets: [String: Any], warn: (String) -> Void) throws -> [String: Any] {
        let settings = target.settings
        guard let identifier = target.bundleIdentifier, Self.isBundleIdentifier(identifier) else {
            throw OnDeviceError("\(target.name): l'identificativo dell'app \"\(target.bundleIdentifier ?? "")\" non è valido.")
        }
        let name = settings["PRODUCT_NAME"] ?? target.name
        var info: [String: Any] = [
            "CFBundleInfoDictionaryVersion": "6.0", "CFBundleName": name, "CFBundleShortVersionString": settings["MARKETING_VERSION"] ?? "1.0",
            "CFBundleVersion": settings["CURRENT_PROJECT_VERSION"] ?? "1",
        ]
        if !isExtension { info["LSRequiresIPhoneOS"] = true }
        if let region = settings["DEVELOPMENT_LANGUAGE"], !region.isEmpty { info["CFBundleDevelopmentRegion"] = region }
        if settings.isTrue("GENERATE_INFOPLIST_FILE") { info.merge(generated(settings)) { _, new in new } }
        if let path = settings["INFOPLIST_FILE"], !path.isEmpty { info.merge(try file(path, settings, warn)) { _, new in new } }
        info.merge(expandAll(target.infoProperties.mapValues(\.plistValue), settings)) { _, new in new }

        if let main = ["UIMainStoryboardFile", "UIMainStoryboardFile~ipad", "NSMainNibFile"].first(where: { (info[$0] as? String).map { !$0.isEmpty && !hasStoryboard($0) } ?? false }) {
            throw OnDeviceError("L'app parte da uno storyboard (\(info[main] as? String ?? "")) che nel progetto non c'è, o che non è stato compilato: controlla il nome in Info.plist, oppure preparalo su GitHub.")
        }
        if usesStoryboard(info["UIApplicationSceneManifest"]) {
            throw OnDeviceError("L'app apre le sue scene da uno storyboard che nel progetto non c'è, o che non è stato compilato: controlla il nome in Info.plist, oppure preparalo su GitHub.")
        }
        // Senza schermata di avvio iOS eseguirebbe l'app in una finestra ridotta.
        for key in ["UILaunchStoryboardName", "UILaunchStoryboardName~ipad", "UILaunchStoryboards"] where !((info[key] as? String).map(hasStoryboard) ?? false) { info[key] = nil }
        if !isExtension, info["UILaunchScreen"] == nil, info["UILaunchScreens"] == nil, info["UILaunchStoryboardName"] == nil { info["UILaunchScreen"] = [String: Any]() }

        // Chiavi interne di LiveContainer o legate alla firma: non devono arrivare dal progetto.
        for key in info.keys where key.hasPrefix("LC") || key.hasPrefix("ALT") { info[key] = nil }
        // Le lingue delle immagini si aggiungono a quelle del progetto.
        for (key, value) in assets {
            if let own = info[key] as? [String], let new = value as? [String] { info[key] = own + new.filter { !own.contains($0) } } else { info[key] = value }
        }
        info["CFBundleIdentifier"] = identifier
        info["CFBundleExecutable"] = executableName
        info["CFBundlePackageType"] = isExtension ? "XPC!" : "APPL"
        info["CFBundleSupportedPlatforms"] = [platform == .device ? "iPhoneOS" : "iPhoneSimulator"]
        info["MinimumOSVersion"] = minOS
        info["DTPlatformName"] = platform.sdkName
        info["DTPlatformVersion"] = sdkVersion
        info["DTSDKName"] = platform.sdkName + sdkVersion
        info["UIDeviceFamily"] = Self.families(settings)
        if platform == .device, info["UIRequiredDeviceCapabilities"] == nil { info["UIRequiredDeviceCapabilities"] = ["arm64"] }
        info.merge(toolVersions()) { _, new in new }
        guard PropertyListSerialization.propertyList(info, isValidFor: .xml) else { throw OnDeviceError("L'Info.plist del progetto contiene valori non validi.") }
        return info
    }

    private func toolVersions() -> [String: String] {
        guard let url = resources?.appendingPathComponent("xcode.json"), let data = try? Data(contentsOf: url), var keys = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        // L'SDK scelto nell'app può essere un altro.
        if keys.removeValue(forKey: "sdk") != sdkVersion {
            let system = sdk.flatMap { NSDictionary(contentsOf: $0.appendingPathComponent("System/Library/CoreServices/SystemVersion.plist")) }
            for key in ["DTPlatformBuild", "DTSDKBuild"] { keys[key] = system?["ProductBuildVersion"] as? String }
        }
        return keys
    }

    /// 1 iPhone, 2 iPad.
    static func families(_ settings: BuildSettings) -> [Int] {
        let families = (settings["TARGETED_DEVICE_FAMILY"] ?? "1,2").split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }.filter { [1, 2].contains($0) }
        return families.isEmpty ? [1, 2] : families
    }

    private func file(_ path: String, _ settings: BuildSettings, _ warn: (String) -> Void) throws -> [String: Any] {
        let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : sourceRoot.appendingPathComponent(path)
        guard ProjectPaths.isInside(url, root: root) else { throw OnDeviceError("L'Info.plist indicato è fuori dal progetto.") }
        guard let data = try? Data(contentsOf: ProjectPaths.prepared(url, root: root, overlay: scripted) ?? ProjectPaths.prepared(url, root: root, overlay: overlay).flatMap { FileManager.default.fileExists(atPath: url.path) ? nil : $0 } ?? url) else {
            // Con XcodeGen il file spesso non è nel repository perché viene generato.
            if target.infoProperties.isEmpty { warn("\(path) non esiste: uso i valori predefiniti.") }
            return [:]
        }
        var content = data
        if settings.isTrue("INFOPLIST_PREPROCESS"), let text = String(data: data, encoding: .utf8) {
            var preprocessor = PlistPreprocessor(definitions: settings.words("INFOPLIST_PREPROCESSOR_DEFINITIONS") + settings.words("INFOPLIST_OTHER_PREPROCESSOR_FLAGS").filter { $0.hasPrefix("-D") })
            func include(_ name: String) -> String? {
                [url.deletingLastPathComponent(), sourceRoot].map { $0.appendingPathComponent(name) }.first { ProjectPaths.isInside($0, root: root) && FileManager.default.fileExists(atPath: $0.path) }
                    .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
            }
            if let header = settings["INFOPLIST_PREFIX_HEADER"], !header.isEmpty, let text = include(header) { _ = try preprocessor.process(text, include: include) }
            content = Data(try preprocessor.process(text, include: include).utf8)
        }
        guard let info = try? PropertyListSerialization.propertyList(from: content, format: nil) as? [String: Any] else {
            throw OnDeviceError("\(path) non è un file plist valido.")
        }
        return expandAll(info, settings)
    }

    /// Un valore vuoto dopo l'espansione, come una versione non definita, lascia quello predefinito.
    private func expandAll(_ info: [String: Any], _ settings: BuildSettings) -> [String: Any] {
        info.compactMapValues { value in
            let expanded = expand(value, settings)
            if let old = value as? String, old.contains("$("), (expanded as? String)?.isEmpty == true { return nil }
            return expanded
        }
    }

    private func expand(_ value: Any, _ settings: BuildSettings) -> Any {
        switch value {
        case let text as String: text.contains("$") ? settings.expand(text) : text
        case let list as [Any]: list.map { expand($0, settings) }
        case let map as [String: Any]: map.mapValues { expand($0, settings) }
        default: value
        }
    }

    /// `INFOPLIST_KEY_*`, le impostazioni che Xcode copia nell'Info.plist generato.
    private func generated(_ settings: BuildSettings) -> [String: Any] {
        var info: [String: Any] = [:]
        for setting in settings.keys where setting.hasPrefix("INFOPLIST_KEY_") {
            guard let value = settings[setting], !value.isEmpty else { continue }
            var key = String(setting.dropFirst("INFOPLIST_KEY_".count))
            switch key {
            case "UIApplicationSceneManifest_Generation":
                if Node.isTrue(value) { info["UIApplicationSceneManifest"] = ["UIApplicationSupportsMultipleScenes": true, "UISceneConfigurations": [String: Any]()] }
                continue
            case "UILaunchScreen_Generation":
                if Node.isTrue(value) { info["UILaunchScreen"] = ["UILaunchScreen": [String: Any]()] }
                continue
            default: break
            }
            var base = key
            for (suffix, device) in [("_iPhone", "~iphone"), ("_iPad", "~ipad")] where key.hasSuffix(suffix) {
                base = String(key.dropLast(suffix.count))
                key = base + device
            }
            if Self.listKeys.contains(base) { info[key] = BuildSettings.split(value) }
            else if ["YES", "NO"].contains(value.uppercased()) { info[key] = Node.isTrue(value) }
            else { info[key] = value }
        }
        return info
    }

    private func usesStoryboard(_ value: Any?) -> Bool {
        if let map = value as? [String: Any] { return map.contains { ($0.key == "UISceneStoryboardFile" && !(($0.value as? String).map(hasStoryboard) ?? false)) || usesStoryboard($0.value) } }
        if let list = value as? [Any] { return list.contains(where: usesStoryboard) }
        return false
    }

    static func isBundleIdentifier(_ text: String) -> Bool {
        (1...155).contains(text.count) && !text.hasPrefix(".") && !text.hasSuffix(".") && !text.contains("..")
            && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }
    }
}
