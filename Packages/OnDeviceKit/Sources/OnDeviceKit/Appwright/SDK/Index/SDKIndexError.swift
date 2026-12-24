// SPDX-License-Identifier: AGPL-3.0-or-later
// Derivato da Appwright / EditRunKit (Blackpaw Studio). Modificato: messaggi in italiano, vedi NOTICE.

import Foundation

public enum SDKIndexError: Error, Equatable, Sendable {
    /// The index bytes don't match the sha256 pinned in `SDKCatalog`.
    case hashMismatch
    /// A newer index format: the app needs an update.
    case unsupportedFormat(Int)
    case malformed
    case invalidPath(String)
    case duplicatePath(String)
    case symlinkEscapes(String)
    case incompleteEntry(String)
    case chunkNotListed(path: String, chunk: Int)
    case chunksNotContiguous(Int)
}
