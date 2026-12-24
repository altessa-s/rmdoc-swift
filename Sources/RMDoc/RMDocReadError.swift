// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation

/// A container the reader declines not because it lies but because of what
/// it asks for: more than the caller's `RMDocReadLimits` allow, or a corner
/// of zip this package deliberately does not implement.
///
/// Apart from `RMDocError` on purpose. That enum is frozen so that a
/// consumer's exhaustive `switch` breaks on a new case; these refusals
/// arrived after consumers had written that switch, and a separate type
/// adds them without breaking a single build. A read can throw either.
///
/// Not frozen, unlike `RMDocError`. Under library evolution a frozen enum's
/// cases are part of its ABI for good — a case added later breaks clients
/// already built, and the attribute cannot be taken back without breaking
/// them either. Limits and refused features are the kind of list that grows,
/// so a consumer switching over this type should always write an
/// `@unknown default`. Against the binary framework the compiler demands it,
/// and a new case reaches it as a refusal rather than a broken link; built
/// from source without library evolution, an exhaustive `switch` without one
/// compiles today and fails to compile once a case is added.
public enum RMDocReadError: Error, Equatable, Sendable {
    /// The end record counts more entries than `maximumEntryCount`.
    case tooManyEntries(count: Int, limit: Int)
    /// One entry declares more than `maximumEntrySize`.
    case entryTooLarge(name: String, size: Int, limit: Int)
    /// The entries of one read together declare more than
    /// `maximumTotalSize`; `name` is the entry that crossed it.
    case totalSizeExceeded(name: String, limit: Int)
    /// A deflated entry claims more per compressed byte than
    /// `maximumCompressionRatio` allows.
    case compressionRatioExceeded(name: String, compressedSize: Int, uncompressedSize: Int, limit: Int)
    /// One entry occupies more of the archive than
    /// `maximumCompressedEntrySize`.
    case compressedEntryTooLarge(name: String, size: Int, limit: Int)
    /// The entries of one read together occupy more of the archive than
    /// `maximumCompressedTotalSize`; `name` is the entry that crossed it.
    case compressedTotalSizeExceeded(name: String, limit: Int)
    /// The end record declares a central directory of more than
    /// `maximumDirectorySize` bytes. Refused before any record is read.
    /// Added in 0.11.1.
    case directoryTooLarge(size: Int, limit: Int)
    /// A directory record carries a name of more than `maximumNameLength`
    /// UTF-8 bytes. Refused before the name is decoded — which is why the
    /// case has its length and not the name. Added in 0.11.1.
    case nameTooLong(length: Int, limit: Int)
    /// The archive uses ZIP64. Refused rather than read: no export comes
    /// near the four gigabytes that need it, the writer never produces it,
    /// and `RMDocFile` cannot hold a payload that large anyway — a reader
    /// for it would be code with nothing to read.
    case zip64Unsupported
    /// The entry is encrypted. No export is, and there is no key to ask for.
    case encryptedEntry(name: String)
    /// The archive claims to span several disks. A spanned zip is a set of
    /// files, and an `.rmdoc` is one.
    case spannedArchive
}

/// Equality for `RMDocReadError`, spelled out so it is an exported symbol.
///
/// A concrete comparison in a consumer must go through an exported symbol
/// when this module is linked as a binary framework, as with `RMDocError`.
extension RMDocReadError {
    /// Whether two errors are the same case with equal payloads.
    public static func == (lhs: RMDocReadError, rhs: RMDocReadError) -> Bool {
        switch (lhs, rhs) {
        case (.zip64Unsupported, .zip64Unsupported),
            (.spannedArchive, .spannedArchive):
            true
        case (.tooManyEntries(let leftCount, let leftLimit), .tooManyEntries(let rightCount, let rightLimit)):
            leftCount == rightCount && leftLimit == rightLimit
        case (
            .entryTooLarge(let leftName, let leftSize, let leftLimit),
            .entryTooLarge(let rightName, let rightSize, let rightLimit)
        ):
            leftName == rightName && leftSize == rightSize && leftLimit == rightLimit
        case (.totalSizeExceeded(let leftName, let leftLimit), .totalSizeExceeded(let rightName, let rightLimit)):
            leftName == rightName && leftLimit == rightLimit
        case (
            .compressionRatioExceeded(let leftName, let leftCompressed, let leftUncompressed, let leftLimit),
            .compressionRatioExceeded(let rightName, let rightCompressed, let rightUncompressed, let rightLimit)
        ):
            leftName == rightName && leftCompressed == rightCompressed
                && leftUncompressed == rightUncompressed && leftLimit == rightLimit
        case (
            .compressedEntryTooLarge(let leftName, let leftSize, let leftLimit),
            .compressedEntryTooLarge(let rightName, let rightSize, let rightLimit)
        ):
            leftName == rightName && leftSize == rightSize && leftLimit == rightLimit
        case (
            .compressedTotalSizeExceeded(let leftName, let leftLimit),
            .compressedTotalSizeExceeded(let rightName, let rightLimit)
        ):
            leftName == rightName && leftLimit == rightLimit
        case (.directoryTooLarge(let leftSize, let leftLimit), .directoryTooLarge(let rightSize, let rightLimit)):
            leftSize == rightSize && leftLimit == rightLimit
        case (.nameTooLong(let leftLength, let leftLimit), .nameTooLong(let rightLength, let rightLimit)):
            leftLength == rightLength && leftLimit == rightLimit
        case (.encryptedEntry(let left), .encryptedEntry(let right)):
            left == right
        default:
            false
        }
    }
}
