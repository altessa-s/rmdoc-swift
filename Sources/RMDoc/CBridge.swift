// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

// The crossing into rmdoc-lib: limits, names and entries in its terms, its
// errors as this package's, and the reader opened over bytes or a file for
// the length of one call. rmdoc-lib reads and writes the ZIP container; this
// file only translates.
internal import CRMDoc
import Foundation

extension RMDocReadLimits {
    /// The limits as rmdoc-lib's `rmd_limits`. A negative limit becomes zero,
    /// which refuses the same archives a negative limit refused here.
    var rmd: rmd_limits {
        rmd_limits(
            maximum_entry_count: Self.unsigned(maximumEntryCount),
            maximum_entry_size: Self.unsigned(maximumEntrySize),
            maximum_total_size: Self.unsigned(maximumTotalSize),
            maximum_compression_ratio: Self.unsigned(maximumCompressionRatio),
            ratio_threshold: Self.unsigned(compressionRatioThreshold),
            maximum_compressed_entry_size: Self.unsigned(maximumCompressedEntrySize),
            maximum_compressed_total_size: Self.unsigned(maximumCompressedTotalSize),
            maximum_directory_size: Self.unsigned(maximumDirectorySize),
            maximum_name_length: Self.unsigned(maximumNameLength)
        )
    }

    /// A limit as an unsigned 64-bit value, with negatives at zero.
    private static func unsigned(_ limit: Int) -> UInt64 {
        UInt64(max(limit, 0))
    }
}

extension RMDocEntry {
    /// Creates an entry from rmdoc-lib's `rmd_entry`.
    init(_ entry: rmd_entry) {
        self.init(
            name: String(entry.name),
            method: Int(entry.method),
            compressedSize: Int(entry.compressed_size),
            uncompressedSize: Int(entry.uncompressed_size),
            crc32: entry.crc32
        )
    }
}

extension String {
    /// Creates a string from a counted rmdoc-lib string. rmdoc-lib refuses a
    /// name that is not UTF-8, so the empty fallback is never reached for one.
    init(_ text: rmd_str) {
        guard let bytes = text.bytes else {
            self = ""
            return
        }

        self = String(validating: UnsafeRawBufferPointer(start: bytes, count: text.length), as: UTF8.self) ?? ""
    }
}

/// Calls `body` with `text` as a counted rmdoc-lib string that is valid only
/// during the call. An empty string still gets a non-null pointer.
func withCString<Result>(_ text: String, _ body: (rmd_str) throws -> Result) rethrows -> Result {
    var text = text
    return try text.withUTF8 { utf8 in
        guard let base = utf8.baseAddress else {
            return try "".withCString { try body(rmd_str(bytes: $0, length: 0)) }
        }

        return try base.withMemoryRebound(to: CChar.self, capacity: utf8.count) {
            try body(rmd_str(bytes: $0, length: utf8.count))
        }
    }
}

/// Calls `body` with `data` as counted rmdoc-lib bytes that are valid only
/// during the call.
func withBytes<Result>(_ data: Data, _ body: (rmd_bytes) throws -> Result) rethrows -> Result {
    try data.withUnsafeBytes { raw in
        try body(rmd_bytes(bytes: raw.bindMemory(to: UInt8.self).baseAddress, size: raw.count))
    }
}

/// Calls `body` with the file-system path of `url`, refusing a URL that is
/// not a file URL with `scheme`.
func withPath<Result>(
    _ url: URL, unsupported scheme: CocoaError.Code, _ body: (UnsafePointer<CChar>) throws -> Result
) throws -> Result {
    guard url.isFileURL else { throw CocoaError(scheme, userInfo: [NSURLErrorKey: url]) }

    return try url.withUnsafeFileSystemRepresentation { path in
        guard let path else { throw CocoaError(scheme, userInfo: [NSURLErrorKey: url]) }

        return try body(path)
    }
}

/// A failed rmdoc-lib call, turned into the error this package throws.
struct CFailure {
    /// What rmdoc-lib reported.
    let error: rmd_error
    /// Names the failure may be about, to recover a name longer than the
    /// 255 bytes rmdoc-lib copies into its report.
    let candidates: [String]
    /// The error a Swift callback threw, which rmdoc-lib reports as a callback failure.
    let thrown: (any Error)?

    /// Creates the failure from rmdoc-lib's report.
    init(_ error: rmd_error, candidates: [String] = [], thrown: (any Error)? = nil) {
        self.error = error
        self.candidates = candidates
        self.thrown = thrown
    }

    /// The entry name rmdoc-lib reported, in full when a candidate matches it.
    var name: String {
        var report = error
        let copied = withUnsafeBytes(of: &report.name) { raw in
            Self.text(raw.prefix(min(error.name_length, raw.count - 1)))
        }

        guard error.name_length > copied.utf8.count else { return copied }

        return candidates.first { $0.utf8.count == error.name_length && $0.hasPrefix(copied) } ?? copied
    }

    /// The message rmdoc-lib wrote, without its terminator.
    var message: String {
        var report = error
        return withUnsafeBytes(of: &report.message) { raw in
            Self.text(raw.prefix { $0 != 0 })
        }
    }

    /// The bytes as text. A name cut at 255 bytes can end inside a
    /// character; that partial character is dropped.
    private static func text(_ bytes: UnsafeRawBufferPointer.SubSequence) -> String {
        var end = bytes.endIndex

        while end > bytes.startIndex {
            if let text = String(validating: bytes[bytes.startIndex..<end], as: UTF8.self) { return text }

            end -= 1
        }

        return ""
    }

    /// `actual` as an `Int`, saturating at `Int.max`.
    private var actual: Int { Int(clamping: error.actual) }

    /// `limit` as an `Int`, saturating at `Int.max`.
    private var limit: Int { Int(clamping: error.limit) }

    /// The error to throw: an `RMDocError`, an `RMDocReadError`, the error a
    /// callback threw, or a `POSIXError` for the failures neither enum names.
    var swiftError: any Error {
        switch error.code {
        case RMD_ERR_INVALID_NAME: RMDocError.invalidName(name)
        case RMD_ERR_DUPLICATE_NAME: RMDocError.duplicateName(name)
        case RMD_ERR_EMPTY_ARCHIVE: RMDocError.emptyArchive
        case RMD_ERR_FILE_TOO_LARGE: RMDocError.fileTooLarge(name: name)
        case RMD_ERR_ARCHIVE_TOO_LARGE: RMDocError.archiveTooLarge
        case RMD_ERR_NOT_AN_ARCHIVE: RMDocError.notAnArchive
        case RMD_ERR_MALFORMED_ARCHIVE: RMDocError.malformedArchive(message)
        case RMD_ERR_UNSUPPORTED_COMPRESSION: RMDocError.unsupportedCompression(name: name, method: actual)
        case RMD_ERR_CHECKSUM_MISMATCH: RMDocError.checksumMismatch(name: name)
        case RMD_ERR_ARCHIVE_FINISHED: RMDocError.archiveFinished
        default: readError ?? otherError
        }
    }

    /// The `RMDocReadError` for a read limit or an unsupported archive, or `nil`.
    private var readError: RMDocReadError? {
        switch error.code {
        case RMD_ERR_TOO_MANY_ENTRIES: .tooManyEntries(count: actual, limit: limit)
        case RMD_ERR_ENTRY_TOO_LARGE: .entryTooLarge(name: name, size: actual, limit: limit)
        case RMD_ERR_TOTAL_SIZE_EXCEEDED: .totalSizeExceeded(name: name, limit: limit)
        case RMD_ERR_COMPRESSION_RATIO_EXCEEDED: ratioError
        case RMD_ERR_COMPRESSED_ENTRY_TOO_LARGE: .compressedEntryTooLarge(name: name, size: actual, limit: limit)
        case RMD_ERR_COMPRESSED_TOTAL_SIZE_EXCEEDED: .compressedTotalSizeExceeded(name: name, limit: limit)
        case RMD_ERR_DIRECTORY_TOO_LARGE: .directoryTooLarge(size: actual, limit: limit)
        case RMD_ERR_NAME_TOO_LONG: .nameTooLong(length: actual, limit: limit)
        case RMD_ERR_ZIP64_UNSUPPORTED: .zip64Unsupported
        case RMD_ERR_ENCRYPTED_ENTRY: .encryptedEntry(name: name)
        case RMD_ERR_SPANNED_ARCHIVE: .spannedArchive
        default: nil
        }
    }

    /// The ratio refusal. rmdoc-lib reports the uncompressed size and the
    /// ratio; the compressed size is the entry's own, looked up by name.
    private var ratioError: RMDocReadError {
        let entry = name
        let compressed = compressedSizes[entry] ?? 0
        return .compressionRatioExceeded(
            name: entry, compressedSize: compressed, uncompressedSize: actual, limit: limit
        )
    }

    /// Compressed sizes by entry name, filled in by the reader for ratio refusals.
    var compressedSizes: [String: Int] = [:]

    /// The file-system failure. rmdoc-lib reports an `errno` value, and on
    /// Windows a `GetLastError` code, which has a domain of its own.
    private var ioError: any Error {
        #if os(Windows)
            NSError(domain: "NSWin32ErrorDomain", code: Int(clamping: error.actual))
        #else
            POSIXError(POSIXErrorCode(rawValue: Int32(clamping: error.actual)) ?? .EIO)
        #endif
    }

    /// The error for a failure neither enum names.
    private var otherError: any Error {
        switch error.code {
        case RMD_ERR_CALLBACK: thrown ?? CocoaError(.userCancelled)
        case RMD_ERR_OUT_OF_MEMORY: POSIXError(.ENOMEM)
        case RMD_ERR_IO: ioError
        default: POSIXError(.EINVAL)
        }
    }
}

/// An empty rmdoc-lib error report, for a call to fill in.
func emptyError() -> rmd_error {
    rmd_error()
}
