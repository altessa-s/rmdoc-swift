// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation

@testable import RMDoc

/// A zip spelled field by field, for the archives the writer will not make:
/// every claim the reader checks can be set to a lie here, one at a time,
/// with everything else left honest.
struct ZipBuilder {
    /// One entry of a hand-built archive, with every claim settable independently.
    struct Entry {
        /// The entry name in the central directory.
        var name: String
        /// The bytes as they stand in the file: stored, or already deflated.
        var payload: Data
        /// The compression method in the central directory.
        var method: UInt16
        /// The checksum in the central directory.
        var crc: UInt32
        /// The compressed size in the central directory.
        var compressedSize: UInt32
        /// The uncompressed size in the central directory.
        var uncompressedSize: UInt32
        /// The general-purpose flags in the central directory.
        var flags: UInt16 = 0
        /// The disk number the directory says the entry starts on.
        var startDisk: UInt16 = 0
        /// Extra-field bytes in the central directory record.
        var centralExtra = Data()
        /// The comment in the central directory record.
        var centralComment = Data()
        /// Extra-field bytes in the local header.
        var localExtra = Data()
        /// What the local header says, where it should differ from the
        /// directory.
        var localName: String?
        /// The method in the local header, when it should differ.
        var localMethod: UInt16?
        /// The flags in the local header, when they should differ.
        var localFlags: UInt16?
        /// The checksum in the local header, when it should differ.
        var localCRC: UInt32?
        /// The compressed size in the local header, when it should differ.
        var localCompressedSize: UInt32?
        /// The uncompressed size in the local header, when it should differ.
        var localUncompressedSize: UInt32?
        /// Bytes after the payload: a data descriptor, honest or not.
        var trailer = Data()
        /// Where the directory says the local header is, when that is not
        /// where it was written — or `writeLocal` is false and it was never
        /// written on its own at all.
        var localOffset: UInt32?
        /// Whether the local header is written at all.
        var writeLocal = true

        /// A stored entry with honest sizes and checksum.
        static func stored(_ name: String, _ data: Data) -> Entry {
            let size = UInt32(data.count)
            return Entry(
                name: name, payload: data, method: 0,
                crc: CRC32.checksum(data), compressedSize: size, uncompressedSize: size
            )
        }

        /// A deflated entry with honest sizes and checksum.
        static func deflated(_ name: String, _ data: Data) -> Entry {
            let squeezed = Deflate.compress(data)
            return Entry(
                name: name, payload: squeezed, method: 8, crc: CRC32.checksum(data),
                compressedSize: UInt32(squeezed.count), uncompressedSize: UInt32(data.count)
            )
        }

        /// The local header this entry would be written with.
        var localHeader: Data {
            var out = Data()
            let nameData = Data((localName ?? name).utf8)
            out.le32(0x0403_4B50)
            out.le16(20)
            out.le16(localFlags ?? flags)
            out.le16(localMethod ?? method)
            out.le16(0)
            out.le16(0x0021)
            out.le32(localCRC ?? crc)
            out.le32(localCompressedSize ?? compressedSize)
            out.le32(localUncompressedSize ?? uncompressedSize)
            out.le16(UInt16(nameData.count))
            out.le16(UInt16(localExtra.count))
            out.append(nameData)
            out.append(localExtra)
            return out
        }
    }

    /// The entries, in file order.
    var entries: [Entry]
    /// The disk number the end record says it is on.
    var thisDisk: UInt16 = 0
    /// The disk number the end record says the directory starts on.
    var directoryDisk: UInt16 = 0
    /// The entry count on this disk the end record claims.
    var entriesOnDisk: UInt16?
    /// The total entry count the end record claims.
    var entryCount: UInt16?
    /// Bytes inside the central directory after the last counted record.
    var directoryTrailer = Data()
    /// A ZIP64 end-of-directory locator right before the end record.
    var zip64Locator = false

    /// Creates a builder from its entries.
    init(_ entries: [Entry]) {
        self.entries = entries
    }

    /// Assembles the archive bytes.
    func build() -> Data {
        var out = Data()
        var offsets: [UInt32] = []

        for entry in entries {
            offsets.append(entry.localOffset ?? UInt32(out.count))

            guard entry.writeLocal else { continue }

            out.append(entry.localHeader)
            out.append(entry.payload)
            out.append(entry.trailer)
        }

        let directoryOffset = UInt32(out.count)

        for (entry, offset) in zip(entries, offsets) {
            let nameData = Data(entry.name.utf8)
            out.le32(0x0201_4B50)
            out.le16(20)
            out.le16(20)
            out.le16(entry.flags)
            out.le16(entry.method)
            out.le16(0)
            out.le16(0x0021)
            out.le32(entry.crc)
            out.le32(entry.compressedSize)
            out.le32(entry.uncompressedSize)
            out.le16(UInt16(nameData.count))
            out.le16(UInt16(entry.centralExtra.count))
            out.le16(UInt16(entry.centralComment.count))
            out.le16(entry.startDisk)
            out.le16(0)
            out.le32(0)
            out.le32(offset)
            out.append(nameData)
            out.append(entry.centralExtra)
            out.append(entry.centralComment)
        }

        out.append(directoryTrailer)
        let directorySize = UInt32(out.count) - directoryOffset

        if zip64Locator {
            out.le32(0x0706_4B50)
            out.le32(0)
            out.le32(0)
            out.le32(0)
            out.le32(1)
        }

        out.le32(0x0605_4B50)
        out.le16(thisDisk)
        out.le16(directoryDisk)
        out.le16(entriesOnDisk ?? UInt16(entries.count))
        out.le16(entryCount ?? UInt16(entries.count))
        out.le32(directorySize)
        out.le32(directoryOffset)
        out.le16(0)
        return out
    }
}

/// Little-endian appends used by the builder.
extension Data {
    /// Appends `value` as two little-endian bytes.
    mutating func le16(_ value: UInt16) {
        append(UInt8(value & 0xFF))
        append(UInt8(value >> 8))
    }

    /// Appends `value` as four little-endian bytes.
    mutating func le32(_ value: UInt32) {
        le16(UInt16(value & 0xFFFF))
        le16(UInt16(value >> 16))
    }
}

/// A scratch file for an archive the tests write out, removed by the caller.
func temporaryArchive(_ label: String) -> URL {
    FileManager.default.temporaryDirectory.appending(path: "rmdoc-\(label)-\(UUID().uuidString)")
}

/// Little-endian fields read out of a zip, for tests that check what was written.
struct ZipFields {
    /// The archive bytes.
    let data: Data

    /// The 16-bit field at `offset`.
    func u16(_ offset: Int) throws -> Int {
        try Int(field(offset, count: 2))
    }

    /// The 32-bit field at `offset`.
    func u32(_ offset: Int) throws -> Int {
        try Int(field(offset, count: 4))
    }

    /// The little-endian value of `count` bytes at `offset`, refusing a field past the end.
    private func field(_ offset: Int, count: Int) throws -> UInt32 {
        guard offset >= 0, offset + count <= data.count else { throw RMDocError.notAnArchive }

        let start = data.startIndex + offset
        return (0..<count).reduce(0) { $0 | UInt32(data[start + $1]) << ($1 * 8) }
    }
}
