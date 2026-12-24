// SPDX-License-Identifier: AGPL-3.0-or-later
// Derivato da Appwright / EditRunKit (Blackpaw Studio). Modificato: messaggi in italiano, vedi NOTICE.

import Foundation

/// The wording, apart from the compiler: `scripts/check-xcstrings-oracle.sh` builds that file alone, without the
/// package's resource bundle. `reason` is compiler output and stays English.
extension CatalogError: MessageDescribing {
    public func messageText() -> String {
        switch self {
        case .malformed(let file, let reason):
            "\(file) non è un catalogo di stringhe valido: \(reason)"
        case .unsupported(let key, let file):
            "\(file): \"\(key)\" usa una variante per dispositivo, non supportata sul dispositivo."
        case .overBudget(let file, let reason): "\(file) \(reason)"
        }
    }
}
