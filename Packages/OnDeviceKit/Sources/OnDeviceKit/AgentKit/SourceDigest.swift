// SPDX-License-Identifier: Apache-2.0
// Derivato da AgentKit 0.4.1 (Blackpaw Studio). Modificato: messaggi in italiano, vedi NOTICE.

import CryptoKit
import Foundation

/// A fingerprint of everything that decides what the compiler would produce. Assets are deliberately not an input,
/// so changing only a data file leaves the digest alone and the build skips compiling.
public enum SourceDigest {
    /// SHA-256 over the salt and the files sorted by name. Names and contents are length-prefixed so no two
    /// different inputs can serialise to the same bytes.
    public static func compute(files: [(name: String, contents: Data)], salt: [String]) -> String {
        var hasher = SHA256()
        func feed(_ data: Data) {
            withUnsafeBytes(of: UInt64(data.count).bigEndian) { hasher.update(bufferPointer: $0) }
            hasher.update(data: data)
        }
        feed(Data(String(salt.count).utf8))
        for item in salt { feed(Data(item.utf8)) }
        for file in files.sorted(by: { $0.name < $1.name }) {
            feed(Data(file.name.utf8))
            feed(file.contents)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
