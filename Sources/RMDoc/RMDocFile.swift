// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation

/// One file of a document, named the way the device lays it out:
/// `<uuid>.<ext>` at the root, or `<uuid>/<file>` one folder down for
/// the pages.
///
/// The public initialiser and the archive reader both validate the name,
/// so files constructed by callers and files read from archives follow
/// the same device layout.
public struct RMDocFile: Sendable, Equatable {
    /// The file name, checked against the device layout.
    public let name: String
    /// The file's bytes.
    public let data: Data

    /// Creates a file, throwing when `name` is not a valid device name.
    public init(name: String, data: Data) throws {
        try NameRule.device(name)

        // The store method carries a 32-bit length; see `RMDocError`.
        guard data.count <= 0xFFFF_FFFF else {
            throw RMDocError.fileTooLarge(name: name)
        }

        self.name = name
        self.data = data
    }

    /// The directory validated the name and the reader verified the payload against this entry.
    init(entry: RMDocEntry, verifiedData: Data) {
        self.name = entry.name
        self.data = verifiedData
    }

    /// The document this file belongs to: the folder for a page file, the
    /// stem for a root file — `<uuid>.content` and `<uuid>/<page>.rm`
    /// answer the same identifier.
    public var documentID: String {
        NameRule.documentID(of: name)
    }
}
