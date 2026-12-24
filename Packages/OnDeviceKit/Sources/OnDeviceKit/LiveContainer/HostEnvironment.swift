import Foundation

/// Dove sta girando ActionsRunner: da sola oppure ospitata da LiveContainer, che cambia il modo di installare il risultato.
public enum HostEnvironment: Equatable, Sendable {
    case standalone
    /// Avviata da LiveContainer al posto della sua interfaccia: c'è una sola app per processo.
    case liveContainer(scheme: String)
    /// In una finestra o in un processo separato, con LiveContainer ancora aperto.
    case liveContainerMultitask(scheme: String)

    public static let defaultScheme = "livecontainer"

    public var isLiveContainer: Bool { self != .standalone }

    public static let current: HostEnvironment = detect(environment: ProcessInfo.processInfo.environment, probe: classValue)

    /// `probe` interroga i metodi che LiveContainer aggiunge a `NSUserDefaults`.
    static func detect(environment: [String: String], probe: (String) -> Any?) -> HostEnvironment {
        guard environment["LC_HOME_PATH"] != nil || environment["LP_HOME_PATH"] != nil || probe("lcGuestAppId") != nil else { return .standalone }
        let found = probe("lcAppUrlScheme") as? String
        let scheme = found.flatMap { isScheme($0) ? $0 : nil } ?? defaultScheme
        let separate = environment["LP_HOME_PATH"] != nil || (probe("isLiveProcess") as? NSNumber)?.boolValue == true
        return separate ? .liveContainerMultitask(scheme: scheme) : .liveContainer(scheme: scheme)
    }

    private static func isScheme(_ text: String) -> Bool {
        text.first?.isLetter == true && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "+-.".contains($0)) }
    }

    private static func classValue(_ name: String) -> Any? {
        #if canImport(Darwin)
        let type: AnyObject = UserDefaults.self
        guard type.responds(to: NSSelectorFromString(name)) else { return nil }
        // KVC converte anche i valori BOOL in NSNumber.
        return type.value(forKey: name)
        #else
        return nil
        #endif
    }
}

/// Come consegnare un IPA a LiveContainer.
public enum LiveContainerHandoff: Equatable, Sendable {
    /// Aprire questo indirizzo installa l'IPA.
    case open(URL)
    /// L'IPA va servito in locale, poi `installURL(port:)` lo installa.
    case serve(scheme: String)
    /// LiveContainer sta ospitando questa app: bisogna tornare alla sua schermata e incollare l'indirizzo copiato.
    case paste(address: String, returnTo: URL)

    public static func plan(ipa: URL, host: HostEnvironment, scheme: String = HostEnvironment.defaultScheme) -> LiveContainerHandoff {
        switch host {
        case .liveContainerMultitask(let own) where own == scheme:
            return .open(link(scheme, "install", [("url", ipa.absoluteString)]))
        case .liveContainer(let own) where own == scheme:
            return .paste(address: ipa.absoluteString, returnTo: link(scheme, "livecontainer-launch", [("bundle-name", "ui")]))
        // Un'altra copia di LiveContainer non può leggere i nostri file.
        default: return .serve(scheme: scheme)
        }
    }

    public static func installURL(scheme: String, port: UInt16, fileName: String) -> URL {
        let name = fileName.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: ".-_"))) ?? "app.ipa"
        return link(scheme, "install", [("url", "http://127.0.0.1:\(port)/\(name)")])
    }

    /// Avvia un'app già installata in LiveContainer.
    public static func launchURL(scheme: String, bundleIdentifier: String) -> URL {
        link(scheme, "livecontainer-launch", [("bundle-name", bundleIdentifier + ".app")])
    }

    private static func link(_ scheme: String, _ host: String, _ query: [(String, String)]) -> URL {
        // `URLComponents` lascerebbe "&" e "+" negli indirizzi annidati leggibili in modo ambiguo: si codifica tutto.
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let items = query.map { "\($0.0)=\($0.1.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
        return URL(string: "\(scheme)://\(host)?\(items.joined(separator: "&"))")!
    }
}
