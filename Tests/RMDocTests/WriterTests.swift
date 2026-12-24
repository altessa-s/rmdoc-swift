// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation
import Testing

@testable import RMDoc

/// Covers RMDocWriter: output parity with packed(), file sources, and the
/// refusals for bad names, bad URLs and misuse.
@Suite("The streaming writer")
struct WriterTests {
    /// Passes an https URL as the destination and as a source and expects both refused,
    /// the existing output file untouched, and a later file source to work.
    @Test("The writer refuses non-file sources and destinations before using their paths")
    func nonFileURLs() throws {
        let output = temporaryArchive("url-scheme")

        defer { try? FileManager.default.removeItem(at: output) }

        let original = Data("previous document".utf8)
        try original.write(to: output)
        var components = try #require(URLComponents(url: output, resolvingAgainstBaseURL: false))
        components.scheme = "https"
        components.host = "example.invalid"
        let remote = try #require(components.url)

        #expect(throws: (any Error).self) { _ = try RMDocWriter(to: remote) }
        #expect(try Data(contentsOf: output) == original)

        let archive = temporaryArchive("file-source")

        defer { try? FileManager.default.removeItem(at: archive) }

        let writer = try RMDocWriter(to: archive)
        #expect(throws: (any Error).self) { try writer.add(name: "notes", contentsOf: remote) }
        try writer.add(name: "notes", contentsOf: output)
        try writer.finish()
        #expect(try RMDocArchive(unpacking: archive).files.first?.data == original)
    }

    #if !os(Windows)
        /// Opens a writable 1 KiB file inside a read-only directory and expects it truncated to
        /// zero bytes at once, then a valid one-entry archive after finish.
        @Test("A writable existing file in a read-only directory is truncated on open")
        func truncateExistingFile() throws {
            let manager = FileManager.default
            let directory = temporaryArchive("read-only-parent")
            try manager.createDirectory(at: directory, withIntermediateDirectories: false)

            defer {
                try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
                try? manager.removeItem(at: directory)
            }

            let output = directory.appending(path: "out.rmdoc")
            try Data(repeating: 1, count: 1024).write(to: output)
            try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)

            let writer = try RMDocWriter(to: output)
            #expect(try output.resourceValues(forKeys: [.fileSizeKey]).fileSize == 0)
            try writer.add(name: "doc", data: Data())
            try writer.finish()
            #expect(try RMDocArchive(unpacking: output).files.map(\.name) == ["doc"])
        }
    #endif

    /// Writes "café.rm" through the writer and packed() and expects equal bytes, with the
    /// UTF-8 name flag 0x0800 set in both the local and the central header.
    @Test("Both ZIP headers advertise the encoding of non-ASCII names")
    func unicodeNameFlags() throws {
        let file = try RMDocFile(name: "café.rm", data: Data())
        let packed = try RMDocArchive(files: [file]).packed()
        let output = temporaryArchive("unicode-flags")

        defer { try? FileManager.default.removeItem(at: output) }

        let writer = try RMDocWriter(to: output)
        try writer.add(name: file.name, data: file.data)
        try writer.finish()
        #expect(try Data(contentsOf: output) == packed)

        let fields = ZipReader.Bytes(data: packed)
        let central = try fields.u32(packed.count - 6)
        #expect(try fields.u16(6) == 0x0800)
        #expect(try fields.u16(central + 8) == 0x0800)
    }

    /// Checks sizes at the ZIP32 limit and expects body plus 100 directory bytes plus the
    /// 22-byte end record to fit, and one more directory byte or an oversized body to throw.
    @Test("ZIP32 capacity includes the full directory and the end record")
    func archiveCapacity() throws {
        let body = UInt64(UInt32.max) - 122
        try RMDocWriter.checkSize(body: body, directory: 100)
        #expect(throws: RMDocError.archiveTooLarge) { try RMDocWriter.checkSize(body: body, directory: 101) }
        #expect(throws: RMDocError.archiveTooLarge) { try RMDocWriter.checkSize(body: .max, directory: 100) }
    }

    /// Adds a missing source file and expects an error with the output still empty, then
    /// adds the same name from data and expects the packed() bytes.
    @Test("A missing source leaves the writer ready to retry the same entry")
    func missingSourceCanRetry() throws {
        let out = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

        defer { try? FileManager.default.removeItem(at: out) }

        let writer = try RMDocWriter(to: out)
        let file = try sampleArchive().files[0]
        #expect(throws: (any Error).self) {
            try writer.add(name: file.name, contentsOf: out.appendingPathExtension("missing"))
        }
        #expect(try out.resourceValues(forKeys: [.fileSizeKey]).fileSize == 0)
        try writer.add(name: file.name, data: file.data)
        try writer.finish()
        #expect(try Data(contentsOf: out) == RMDocArchive(files: [file]).packed())
    }

    /// Streams every sample file through add(name:data:) and expects the output to equal packed().
    @Test("The streaming writer and packed() spell the same bytes")
    func writerMatchesPacked() throws {
        let archive = try sampleArchive()
        let out = FileManager.default.temporaryDirectory
            .appending(path: "rmdoc-writer-\(UUID().uuidString)")

        defer { try? FileManager.default.removeItem(at: out) }

        let writer = try RMDocWriter(to: out)

        for file in archive.files {
            try writer.add(name: file.name, data: file.data)
        }

        try writer.finish()
        #expect(try Data(contentsOf: out) == archive.packed())
    }

    /// Adds the sample files plus an empty one from file sources and expects the output to
    /// equal packed().
    @Test("A file source streams into the same bytes as its data would")
    func fileSourceMatchesDataSource() throws {
        // The sample plus an empty attachment: a zero-byte source never
        // enters the read loop, so its header is patched with zeros — the
        // one payload path the others cannot reach.
        let archive = try RMDocArchive(
            files: sampleArchive().files + [
                RMDocFile(name: "\(documentID).pdf", data: Data())
            ]
        )
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "rmdoc-sources-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        defer { try? FileManager.default.removeItem(at: directory) }

        let out = directory.appending(path: "out.rmdoc")
        let writer = try RMDocWriter(to: out)

        for (index, file) in archive.files.enumerated() {
            let source = directory.appending(path: "source-\(index)")
            try file.data.write(to: source)
            try writer.add(name: file.name, contentsOf: source)
        }

        try writer.finish()
        // The patched headers must spell exactly what a direct write would
        // have: one format, two producers, no drift.
        #expect(try Data(contentsOf: out) == archive.packed())
    }

    /// Adds one name twice and expects the second add to throw duplicateName.
    @Test("The writer refuses a second entry under one name")
    func writerRefusesDuplicateNames() throws {
        let out = FileManager.default.temporaryDirectory
            .appending(path: "rmdoc-dup-\(UUID().uuidString)")

        defer { try? FileManager.default.removeItem(at: out) }

        let writer = try RMDocWriter(to: out)
        try writer.add(name: "\(documentID).content", data: Data())
        #expect(throws: RMDocError.duplicateName("\(documentID).content")) {
            try writer.add(name: "\(documentID).content", data: Data())
        }
    }

    /// Calls finish with no entries and expects emptyArchive.
    @Test("A writer finished empty is refused")
    func writerRefusesEmptyFinish() throws {
        let out = FileManager.default.temporaryDirectory
            .appending(path: "rmdoc-empty-\(UUID().uuidString)")

        defer { try? FileManager.default.removeItem(at: out) }

        let writer = try RMDocWriter(to: out)
        #expect(throws: RMDocError.emptyArchive) {
            try writer.finish()
        }
    }

    /// Adds "../evil" from a source that does not exist and expects invalidName, which shows
    /// the name is checked before the source is opened.
    @Test("The writer refuses a hostile name before touching the source")
    func writerRefusesHostileNames() throws {
        let out = FileManager.default.temporaryDirectory
            .appending(path: "rmdoc-hostile-\(UUID().uuidString)")

        defer { try? FileManager.default.removeItem(at: out) }

        let writer = try RMDocWriter(to: out)
        // The source does not exist: if the name check came second, this
        // would fail on the file instead of on the name.
        #expect(throws: RMDocError.invalidName("../evil")) {
            try writer.add(
                name: "../evil",
                contentsOf: FileManager.default.temporaryDirectory.appending(path: "nonexistent-\(UUID().uuidString)")
            )
        }
    }

    /// Adds `mimetype` as stored to a deflate writer and expects method 0 in its local header.
    @Test("A per-entry override stores one file inside a deflated archive")
    func perEntryCompressionIsHonoured() throws {
        let out = FileManager.default.temporaryDirectory
            .appending(path: "rmdoc-mimetype-\(UUID().uuidString)")

        defer { try? FileManager.default.removeItem(at: out) }

        let writer = try RMDocWriter(to: out, compression: .deflate, layout: .package)
        // The EPUB spec's one rule about `mimetype`: stored, whatever the
        // rest of the container does.
        try writer.add(name: "mimetype", data: Data("application/epub+zip".utf8), compression: .store)
        try writer.add(name: "META-INF/container.xml", data: Data(repeating: 0x20, count: 4096))
        try writer.finish()
        // Offset 8 of the first local header is the method, little endian.
        let bytes = try Data(contentsOf: out)
        #expect(bytes[8] == 0 && bytes[9] == 0)
    }

    /// Streams a 2 MiB plus 100,003 byte file, so the running checksum must carry across
    /// chunk boundaries, and expects the packed() bytes and a lossless round trip.
    @Test("A source larger than the read chunk streams to the same bytes as its data")
    func multiChunkSourceMatchesDataSource() throws {
        // Two and a bit chunks, and a length no multiple of eight, so the
        // checksum crosses chunk boundaries and still finishes on its tail.
        var payload = Data(count: (2 << 20) + 100_003)
        var seed: UInt64 = 0x2545_F491_4F6C_DD1D

        for index in payload.indices {
            seed ^= seed << 13
            seed ^= seed >> 7
            seed ^= seed << 17
            payload[index] = UInt8(truncatingIfNeeded: seed >> 24)
        }

        let archive = try RMDocArchive(files: [RMDocFile(name: "\(documentID).pdf", data: payload)])

        let directory = FileManager.default.temporaryDirectory
            .appending(path: "rmdoc-chunks-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        defer { try? FileManager.default.removeItem(at: directory) }

        let source = directory.appending(path: "source")
        try payload.write(to: source)
        let out = directory.appending(path: "out.rmdoc")
        let writer = try RMDocWriter(to: out)
        try writer.add(name: "\(documentID).pdf", contentsOf: source)
        try writer.finish()

        // Byte parity with the in-memory producer is the strong form: the
        // patched checksum has to equal the one computed in a single pass.
        #expect(try Data(contentsOf: out) == archive.packed())
        #expect(try RMDocArchive(unpacking: out) == archive)
    }

    /// Adds and finishes, then expects a further add and a second finish to throw
    /// archiveFinished while the written archive stays readable.
    @Test("A finished writer refuses more entries and a second finish")
    func finishedWriterRefusesFurtherUse() throws {
        let out = FileManager.default.temporaryDirectory
            .appending(path: "rmdoc-finished-\(UUID().uuidString)")

        defer { try? FileManager.default.removeItem(at: out) }

        let writer = try RMDocWriter(to: out)
        try writer.add(name: "\(documentID).content", data: Data("x".utf8))
        try writer.finish()
        #expect(throws: RMDocError.archiveFinished) {
            try writer.add(name: "\(documentID).metadata", data: Data())
        }
        #expect(throws: RMDocError.archiveFinished) {
            try writer.finish()
        }
        // And what it already wrote is still a whole archive.
        #expect(try RMDocArchive(unpacking: out).files.count == 1)
    }

    /// Writes one good entry, then starts a second whose payload throws partway, and expects
    /// the error passed through, the output deleted, and the writer closed to further use.
    @Test("A failure partway through an entry deletes the output and closes the writer")
    func failedEntryDeletesOutput() throws {
        let manager = FileManager.default
        let out = manager.temporaryDirectory.appending(path: "rmdoc-failed-\(UUID().uuidString)")

        defer { try? manager.removeItem(at: out) }

        let writer = try RMDocWriter(to: out)
        try writer.add(name: "\(documentID).content", data: Data("x".utf8))
        #expect(manager.fileExists(atPath: out.path(percentEncoded: false)))
        #expect(throws: CocoaError(.fileReadUnknown)) {
            try writer.writeEntry(name: "\(documentID).metadata", payloadSize: 0) {
                throw CocoaError(.fileReadUnknown)
            }
        }
        #expect(!manager.fileExists(atPath: out.path(percentEncoded: false)))
        #expect(throws: RMDocError.archiveFinished) { try writer.finish() }
    }
}
