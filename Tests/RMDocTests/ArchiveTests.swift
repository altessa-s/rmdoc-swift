// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation
import Testing

@testable import RMDoc

/// Covers RMDocArchive packing: round trip, determinism, checksum, document grouping and the
/// refusals for duplicate, missing and too many files.
@Suite("The archive: round trip, determinism, and what it is made of")
struct ArchiveTests {
    /// Packs and unpacks the sample and expects an equal archive with the one document ID.
    @Test("A packed archive unpacks into the same files")
    func packedArchiveRoundTrips() throws {
        let archive = try sampleArchive()
        let unpacked = try RMDocArchive(unpacking: archive.packed())
        #expect(unpacked == archive)
        #expect(unpacked.documentIDs == [documentID])
    }

    /// Packs the sample twice and expects identical bytes.
    @Test("Packing is deterministic: one document, one sequence of bytes")
    func packingIsDeterministic() throws {
        let archive = try sampleArchive()
        let first = try archive.packed()
        let second = try archive.packed()
        #expect(first == second)
    }

    /// Packs a file holding "123456789" and expects the local header's CRC field to be 0xCBF43926,
    /// the standard CRC-32 check value.
    @Test("The checksum is the standard CRC-32, not merely one we agree with ourselves")
    func checksumMatchesTheKnownAnswer() throws {
        // "123456789" is the check value every CRC-32 specification carries,
        // and 0xCBF43926 is what the zip flavour must produce for it. The
        // round-trip tests cannot catch a wrong checksum — both halves would
        // agree on it — so this is the one test that pins the polynomial.
        let archive = try RMDocArchive(files: [
            RMDocFile(name: "\(documentID).content", data: Data("123456789".utf8))
        ])
        let bytes = try archive.packed()
        // The local header's checksum field: four bytes at offset 14, little
        // endian.
        let crc = bytes[14..<18].reversed().reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        #expect(crc == 0xCBF4_3926)
    }

    /// Expects the packed sample to start with the local header signature and to use method 0.
    @Test("The container is a zip of stored entries")
    func packedBytesAreAStoredZip() throws {
        let data = try sampleArchive().packed()
        #expect(data.prefix(4) == Data([0x50, 0x4B, 0x03, 0x04]))
        // The method field of the first local header: offset 8, little
        // endian, and zero means store.
        #expect(data[8] == 0 && data[9] == 0)
    }

    /// Packs files of two documents, interleaved, and expects each ID once in order of first
    /// appearance.
    @Test("An archive groups its files by document, in order of appearance")
    func documentIDsGroupFiles() throws {
        let other = "bbbbbbbb-0000-4000-8000-000000000003"
        let archive = try RMDocArchive(files: [
            RMDocFile(name: "\(documentID).content", data: Data()),
            RMDocFile(name: "\(other).content", data: Data()),
            RMDocFile(name: "\(documentID).metadata", data: Data()),
        ])
        #expect(archive.documentIDs == [documentID, other])
    }

    /// Packs the same file twice and expects duplicateName.
    @Test("Two files under one name are refused")
    func duplicateNamesAreRefused() throws {
        let file = try RMDocFile(name: "\(documentID).content", data: Data())
        #expect(throws: RMDocError.duplicateName("\(documentID).content")) {
            _ = try RMDocArchive(files: [file, file])
        }
    }

    /// Creates an archive from no files and expects emptyArchive.
    @Test("An archive with no files is refused")
    func emptyArchiveIsRefused() {
        #expect(throws: RMDocError.emptyArchive) {
            _ = try RMDocArchive(files: [])
        }
    }

    /// Sizes 4095 files of 1 MiB plus a last file chosen so the total is exactly UInt32.max and
    /// expects it accepted, and one more byte to throw archiveTooLarge.
    @Test("Stored archives can fill ZIP32 exactly before the first oversized byte is refused")
    func packedSizeAtLimit() throws {
        // Shared payloads exercise the capacity calculation without building a 4 GiB archive.
        let block = Data(repeating: 0, count: 1 << 20)
        var files = try (0..<4095).map { try RMDocFile(name: String($0), data: block) }
        let used = files.reduce(22) { $0 + 76 + 2 * $1.name.utf8.count + $1.data.count }
        let remaining = Int(UInt32.max) - used - 76 - 2 * "last".utf8.count
        files.append(try RMDocFile(name: "last", data: Data(count: remaining)))
        #expect(try ZipWriter.packedSize(files) == Int(UInt32.max))
        files[files.count - 1] = try RMDocFile(name: "last", data: Data(count: remaining + 1))
        #expect(throws: RMDocError.archiveTooLarge) { try ZipWriter.packedSize(files) }
    }

    /// Packs 65,536 files, one more than the end record can count, and expects archiveTooLarge.
    @Test("More entries than the end record can count is refused")
    func tooManyFilesAreRefused() throws {
        // The end record counts its entries in sixteen bits, so 0xFFFF is
        // the most an archive can carry and no zip64 follows it here. This
        // is the cheap half of `archiveTooLarge`: the other half is four
        // gigabytes of payload, which costs too much to reach in a test, so
        // the count is where the ceiling gets held.
        let files = try (0...0xFFFF).map { index in
            try RMDocFile(name: "\(documentID)/p\(index).rm", data: Data())
        }
        #expect(throws: RMDocError.archiveTooLarge) {
            _ = try RMDocArchive(files: files).packed()
        }
    }
}
