// SPDX-License-Identifier: AGPL-3.0-or-later
// Derivato da Appwright / EditRunKit (Blackpaw Studio). Modificato: messaggi in italiano, vedi NOTICE.

import Foundation

/// What the person sees when getting the SDK fails: a short sentence-case title, one plain
/// sentence or two, and the action that helps. No implementation terms reach them.
public struct SDKProblem: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case signIn
        case openAgreement(URL)
        case retry
        case chooseFile
        case none
    }

    public let title: String
    public let message: String
    public let action: Action

    public init(title: String, message: String, action: Action) {
        self.title = title
        self.message = message
        self.action = action
    }

    public static func download(_ error: SDKDownloadError) -> SDKProblem {
        switch error {
        case .sessionExpired:
            SDKProblem(title: "Accedi di nuovo", message: "La sessione Apple è scaduta. Accedi di nuovo per continuare il download.", action: .signIn)
        case .agreementRequired(let url):
            SDKProblem(title: "Accetta il contratto di Apple",
                       message: "Apple chiede di accettare l'ultimo contratto Apple Developer prima del download. Accettalo, poi riprova.",
                       action: .openAgreement(url))
        case .offline:
            SDKProblem(title: "Sei offline", message: "Connettiti a internet e riprova: il download riprende da dove si era fermato.",
                       action: .retry)
        case let .insufficientStorage(needed, available):
            SDKProblem(title: "Spazio insufficiente",
                       message: "Servono \(megabytes(needed)) liberi, ne hai \(megabytes(available)). Libera spazio e riprova.",
                       action: .retry)
        case .checksumMismatch, .corruptDownload:
            SDKProblem(title: "Download danneggiato", message: "Alcuni file non sono arrivati integri. Riprova per riscaricarli.", action: .retry)
        case .rangeUnsupported:
            SDKProblem(title: "Il server Apple non può inviare l'SDK",
                       message: "Il server Apple ha offerto Xcode intero invece del solo SDK di iOS. Riprova più tardi.", action: .retry)
        case .server:
            SDKProblem(title: "Il server Apple non risponde", message: "Riprova tra qualche minuto.", action: .retry)
        case .unexpectedResponse:
            SDKProblem(title: "Il download non è partito", message: "Risposta inattesa dal server Apple. Riprova.",
                       action: .retry)
        case .indexUnavailable:
            SDKProblem(title: "Impossibile preparare il download", message: "L'app non riesce a leggere l'elenco dei file dell'SDK. Reinstalla l'app e riprova.",
                       action: .none)
        case .updateRequired:
            SDKProblem(title: "Aggiorna l'app", message: "Questo SDK richiede una versione più recente dell'app.", action: .none)
        case .writeFailed:
            SDKProblem(title: "Impossibile salvare l'SDK", message: "Libera spazio, poi riprova.", action: .retry)
        case .cancelled:
            SDKProblem(title: "Download annullato", message: "Potrai scaricare l'SDK quando vorrai compilare.", action: .none)
        }
    }

    public static func importing(_ error: SDKImportError, version: String) -> SDKProblem {
        switch error {
        case .notASliceZip:
            SDKProblem(title: "File non leggibile", message: "Scegli lo zip dell'SDK creato sul Mac.", action: .chooseFile)
        case .missingFile(let path):
            SDKProblem(title: "Mancano dei file",
                       message: "Nello zip manca \(name(path)). Ricrealo sul Mac e scegli il nuovo zip.", action: .chooseFile)
        case .checksumMismatch(let path):
            SDKProblem(title: "Versione di Xcode errata",
                       message: "\(name(path)) non corrisponde a iOS \(version). Crea lo zip con Xcode \(version) e sceglilo di nuovo.", action: .chooseFile)
        case let .insufficientStorage(needed, available):
            SDKProblem(title: "Spazio insufficiente",
                       message: "Per l'importazione servono \(megabytes(needed)) liberi, ne hai \(megabytes(available)). Libera spazio e riprova.",
                       action: .chooseFile)
        case let .unsupportedVersion(declared):
            SDKProblem(title: "SDK non utilizzabile", message: "Questa versione dell'app non può usare l'SDK di iOS \(declared).", action: .chooseFile)
        case .indexUnavailable:
            SDKProblem(title: "Impossibile preparare l'importazione", message: "L'app non riesce a leggere l'elenco dei file dell'SDK. Reinstalla l'app e riprova.",
                       action: .none)
        case .writeFailed:
            SDKProblem(title: "Impossibile salvare l'SDK", message: "Libera spazio, poi riprova.", action: .chooseFile)
        }
    }

    static func megabytes(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .decimal)
    }

    private static func name(_ path: String) -> String { (path as NSString).lastPathComponent }
}
