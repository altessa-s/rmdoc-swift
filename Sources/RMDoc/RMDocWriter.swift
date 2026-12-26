// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

internal import CRMDoc
import Foundation

/// The container onto disk as it is gathered, instead of in memory twice.
///
/// `RMDocArchive.packed()` holds every payload and then the whole zip
/// beside them — fine for tests and small documents, twice the document
/// for a book with ink. This writer streams: an entry arrives as bytes or
/// as a file, goes to the output in chunks, and the archive never stands
/// whole in memory. In `.store` — the default — the bytes are identical to
/// `packed()`'s for the same entries, and a test holds them equal.
/// `packed()` has no deflate of its own: in memory the size is already
/// paid, so compression is the streaming writer's question.
///
/// A streamed file's checksum and length are learned as the payload goes
/// past and then written back into its header, which is why the output is
/// a file and not a pipe: the alternative — data descriptors after the
/// payload — is a corner of zip that official exports do not use, and that
/// our own reader accepts only by checking it against the directory.
/// Patching keeps what is written inside the subset.
///
/// A refusal of a bad or repeated name, of a source that will not open, or
/// of an entry whose known size the 32-bit fields cannot hold comes before
/// anything is written, and the writer stays usable. A throw once an entry
/// has started to go out closes the writer and deletes the output, because
/// what is on disk by then is a header with no honest payload behind it.
/// That includes a stream added with `add(name:contentsOf:)` that turns out
/// too large while it is copied: its local header has already gone out.
/// Not `Sendable` on purpose: one writer, one file, one caller.
///
/// `finish()` is not optional. A writer dropped without it leaves an
/// unfinished archive on disk: the file ends after the last payload with
/// no central directory behind it, which is not a zip and which nothing
/// here can report — `deinit` closes the handle and has no way to throw.
/// A caller that may leave by an error path should stage the output and
/// promote it only after `finish()` returns.
public final class RMDocWriter {
    /// How entries go into the file. Store is the shape some official
    /// exports use; the current desktop app deflates, and a live tablet,
    /// handed a large stored container, imports it and then dies of "Low
    /// memory" opening it — the same bytes deflated open fine. Store stays
    /// the default so the fixture path and the byte-parity test keep their
    /// bytes.
    ///
    /// Frozen: this framework ships in lockstep with what links it, so there is
    /// no ABI to protect — and an exhaustive `switch` over these cases in a
    /// consumer is the point. A new case must break its build, not fall into an
    /// `@unknown default`.
    @frozen
    public enum Compression: Sendable {
        /// Entries are written as they are.
        case store
        /// Entries are deflated.
        case deflate
    }

    /// Whose names the archive takes. The device's layout is the rule of
    /// an `.rmdoc`; a package — an EPUB, a Word file — is any zip, nested
    /// and dotted as its own specification lays it out, and the one guard
    /// left is the zip-slip one.
    ///
    /// Frozen: this framework ships in lockstep with what links it, so there is
    /// no ABI to protect — and an exhaustive `switch` over these cases in a
    /// consumer is the point. A new case must break its build, not fall into an
    /// `@unknown default`.
    @frozen
    public enum Layout: Sendable {
        /// Names follow the flat device layout.
        case device
        /// Names may be nested, as in a document package.
        case package
    }

    /// The rmdoc-lib writer, until it is closed.
    private var writer: OpaquePointer?
    /// Where the output lives, so a failed entry can delete it.
    private let url: URL

    /// Opens — and truncates — the file the archive will stream into.
    public init(to url: URL, compression: Compression = .store, layout: Layout = .device) throws {
        var error = emptyError()
        var writer: OpaquePointer?
        let status = try withPath(url, unsupported: .fileWriteUnsupportedScheme) { path in
            rmd_writer_open(path, compression.rmd, layout.rmd, &writer, &error)
        }

        guard status == RMD_OK, let writer else { throw CFailure(error).swiftError }

        self.writer = writer
        self.url = url
    }

    /// Closes the handle and nothing more. An archive dropped before
    /// `finish()` stays on disk unfinished, as the type's comment says.
    deinit {
        rmd_writer_close(writer)
    }

    /// An entry whose bytes are already in memory. `compression`
    /// overrides the writer's mode for this one entry — the EPUB spec
    /// wants its `mimetype` stored whatever the rest of the container
    /// does.
    public func add(name: String, data: Data, compression perEntry: Compression? = nil) throws {
        let writer = try open()
        var error = emptyError()
        let status = withCString(name) { text in
            withBytes(data) { bytes in
                rmd_writer_add(
                    writer, rmd_file(name: text, data: bytes), perEntry?.rmd ?? RMD_DEFAULT_COMPRESSION, &error)
            }
        }

        try check(status, error, name: name)
    }

    /// An entry streamed out of a file, a chunk at a time. Streams stay
    /// stored whatever the writer's mode: the checksum patch was designed
    /// for a store header, and a compressed length is unknowable before
    /// the payload has gone past.
    public func add(name: String, contentsOf source: URL) throws {
        let writer = try open()
        var error = emptyError()
        let status = try withPath(source, unsupported: .fileReadUnsupportedScheme) { path in
            withCString(name) { rmd_writer_add_file(writer, $0, path, &error) }
        }

        try check(status, error, name: name)
    }

    /// The central directory and the end record, and the file is closed.
    public func finish() throws {
        let writer = try open()
        var error = emptyError()

        guard rmd_writer_finish(writer, &error) == RMD_OK else {
            // An empty writer is refused before anything is written, and stays open.
            if error.code != RMD_ERR_EMPTY_ARCHIVE { close() }

            throw CFailure(error).swiftError
        }

        close()
    }

    /// The open rmdoc-lib writer, or `archiveFinished` once it is closed.
    private func open() throws -> OpaquePointer {
        guard let writer else { throw RMDocError.archiveFinished }

        return writer
    }

    /// Releases the rmdoc-lib writer; later calls throw `archiveFinished`.
    private func close() {
        rmd_writer_close(writer)
        writer = nil
    }

    /// Throws the error for a failed add. When the failure came after the
    /// entry started to go out, rmdoc-lib has finished the writer: it is
    /// closed and the partial output deleted.
    private func check(_ status: rmd_status, _ error: rmd_error, name: String) throws {
        guard status != RMD_OK else { return }

        if isPoisoned {
            close()
            try? FileManager.default.removeItem(at: url)
        }

        throw CFailure(error, candidates: [name]).swiftError
    }

    /// Whether rmdoc-lib has finished the writer after a failure. It checks
    /// for that before it looks at the name, so an add with an empty name
    /// asks the question without writing anything.
    private var isPoisoned: Bool {
        guard let writer else { return false }

        return "".withCString { empty in
            rmd_writer_add(writer, rmd_file(name: rmd_str(bytes: empty, length: 0), data: rmd_bytes()), RMD_STORE, nil)
                == RMD_ERR_ARCHIVE_FINISHED
        }
    }
}

extension RMDocWriter.Compression {
    /// The method as rmdoc-lib's `rmd_compression`.
    var rmd: rmd_compression {
        switch self {
        case .store: RMD_STORE
        case .deflate: RMD_DEFLATE
        }
    }
}

extension RMDocWriter.Layout {
    /// The layout as rmdoc-lib's `rmd_layout`.
    var rmd: rmd_layout {
        switch self {
        case .device: RMD_DEVICE
        case .package: RMD_PACKAGE
        }
    }
}
