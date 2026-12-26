// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

// The calls into rmdoc-lib that read and pack whole archives: a reader
// scoped to one call, the walk over its entries, and packing in memory.
internal import CRMDoc
import Foundation

/// An open rmdoc-lib reader, valid only inside the call that opened it.
struct CReader {
    /// The reader rmdoc-lib opened.
    let pointer: OpaquePointer

    /// Opens a reader over `data` and calls `body` with it. The bytes stay
    /// pinned for the whole call, as rmdoc-lib borrows them until close.
    static func with<Result>(
        _ data: Data, limits: RMDocReadLimits, _ body: (CReader) throws -> Result
    ) throws -> Result {
        try withBytes(data) { bytes in
            var cLimits = limits.rmd
            var error = emptyError()
            var reader: OpaquePointer?

            guard rmd_reader_open(bytes, &cLimits, &reader, &error) == RMD_OK, let reader else {
                throw CFailure(error).swiftError
            }

            defer { rmd_reader_close(reader) }
            return try body(CReader(pointer: reader))
        }
    }

    /// Opens a reader over the file at `url`, which rmdoc-lib maps, and
    /// calls `body` with it.
    static func with<Result>(
        _ url: URL, limits: RMDocReadLimits, _ body: (CReader) throws -> Result
    ) throws -> Result {
        try withPath(url, unsupported: .fileReadUnsupportedScheme) { path in
            var cLimits = limits.rmd
            var error = emptyError()
            var reader: OpaquePointer?

            guard rmd_reader_open_file(path, &cLimits, &reader, &error) == RMD_OK, let reader else {
                throw CFailure(error).swiftError
            }

            defer { rmd_reader_close(reader) }
            return try body(CReader(pointer: reader))
        }
    }

    /// The archive's entries, in directory order.
    var entries: [RMDocEntry] {
        (0..<rmd_reader_count(pointer)).compactMap { index in
            rmd_reader_entry(pointer, index).map { RMDocEntry($0.pointee) }
        }
    }

    /// Calls `include` for every entry, then `body` for each entry it chose,
    /// with the entry's verified contents. An error either closure throws is
    /// rethrown as it was.
    func forEach(
        where include: (RMDocEntry) throws -> Bool, _ body: (RMDocFile) throws -> Void
    ) throws {
        try withoutActuallyEscaping(include) { include in
            try withoutActuallyEscaping(body) { body in
                let visit = Visit(include: include, body: body)
                var error = emptyError()
                let status = rmd_reader_foreach(
                    pointer, Self.select, Unmanaged.passUnretained(visit).toOpaque(),
                    Self.file, Unmanaged.passUnretained(visit).toOpaque(), &error
                )

                guard status == RMD_OK else { throw failure(error, thrown: visit.thrown).swiftError }
            }
        }
    }

    /// The failure for `error`, with every entry name as a candidate and
    /// every compressed size at hand.
    func failure(_ error: rmd_error, thrown: (any Error)? = nil) -> CFailure {
        let all = entries
        var failure = CFailure(error, candidates: all.map(\.name), thrown: thrown)
        failure.compressedSizes = Dictionary(all.map { ($0.name, $0.compressedSize) }) { first, _ in first }
        return failure
    }

    /// The closures of one `forEach` call, and the first error either threw.
    private final class Visit {
        /// Decides whether an entry is read.
        let include: (RMDocEntry) throws -> Bool
        /// Receives each chosen entry's contents.
        let body: (RMDocFile) throws -> Void
        /// The error a closure threw, rethrown once rmdoc-lib returns.
        var thrown: (any Error)?

        /// Holds the closures of one call.
        init(include: @escaping (RMDocEntry) throws -> Bool, body: @escaping (RMDocFile) throws -> Void) {
            self.include = include
            self.body = body
        }
    }

    /// The selection callback: asks `include` about one entry.
    private static let select: rmd_select_fn = { context, entry, include in
        guard let context, let entry, let include else { return RMD_ERR_INVALID_ARGUMENT }

        let visit = Unmanaged<Visit>.fromOpaque(context).takeUnretainedValue()

        do {
            include.pointee = try visit.include(RMDocEntry(entry.pointee))
            return RMD_OK
        } catch {
            visit.thrown = error
            return RMD_ERR_CALLBACK
        }
    }

    /// The body callback: hands one entry's verified contents to `body`.
    private static let file: rmd_file_fn = { context, entry, payload in
        guard let context, let entry else { return RMD_ERR_INVALID_ARGUMENT }

        let visit = Unmanaged<Visit>.fromOpaque(context).takeUnretainedValue()
        let data = payload.bytes.map { Data(bytes: $0, count: payload.size) } ?? Data()

        do {
            try visit.body(RMDocFile(entry: RMDocEntry(entry.pointee), verifiedData: data))
            return RMD_OK
        } catch {
            visit.thrown = error
            return RMD_ERR_CALLBACK
        }
    }
}

/// Packing an archive in memory through rmdoc-lib.
enum CPack {
    /// The stored, device-layout archive of `files`.
    ///
    /// rmdoc-lib reads every file in one call, so names and contents are
    /// copied into C memory for the call's length: `Data` lends its bytes
    /// only inside a closure, one file at a time.
    static func pack(_ files: [RMDocFile]) throws -> Data {
        var names = 0
        var contents = 0

        for file in files {
            names += file.name.utf8.count + 1
            contents += file.data.count
        }

        let nameBytes = UnsafeMutablePointer<CChar>.allocate(capacity: max(names, 1))
        let contentBytes = UnsafeMutablePointer<UInt8>.allocate(capacity: max(contents, 1))
        let records = UnsafeMutablePointer<rmd_file>.allocate(capacity: max(files.count, 1))

        defer {
            nameBytes.deallocate()
            contentBytes.deallocate()
            records.deallocate()
        }

        var nextName = 0
        var nextContent = 0

        for (index, file) in files.enumerated() {
            let name = nameBytes + nextName
            let length = file.name.utf8.count

            for unit in file.name.utf8 {
                nameBytes[nextName] = CChar(bitPattern: unit)
                nextName += 1
            }

            nameBytes[nextName] = 0
            nextName += 1
            let content = contentBytes + nextContent
            file.data.copyBytes(to: content, count: file.data.count)
            nextContent += file.data.count
            (records + index).initialize(
                to: rmd_file(
                    name: rmd_str(bytes: name, length: length),
                    data: rmd_bytes(bytes: content, size: file.data.count)
                )
            )
        }

        var buffer = rmd_buffer()
        var error = emptyError()

        guard rmd_pack(records, files.count, &buffer, &error) == RMD_OK else {
            throw CFailure(error, candidates: files.map(\.name)).swiftError
        }

        defer { rmd_buffer_free(&buffer) }

        guard let bytes = buffer.bytes else { return Data() }

        return Data(bytes: bytes, count: buffer.size)
    }
}
