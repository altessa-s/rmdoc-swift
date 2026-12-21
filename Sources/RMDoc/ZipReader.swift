// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation

/// Reading the container.
///
/// Everything a file says about itself is a claim: the lengths and offsets
/// come off the wire, so every read below is bounds-checked before it
/// happens and no claim can reach past the file's own bytes. A deflated
/// entry's uncompressed length is a claim too, and is bounded against what
/// deflate can physically produce before anything is allocated for it.
///
/// In two passes. The first reads the central directory whole and inflates
/// nothing: every record is checked against the file, against its local
/// header and against every other record, and what survives is a list of
/// entries a caller can choose from. The second inflates the chosen entries
/// alone, once the caller's limits have weighed all of them together — so a
/// refusal never comes after half a pass, and an entry passed over is never
/// touched.
///
/// The container is a subset of zip: one directory level, no zip64, no
/// encryption; entries stored or deflated, read and written either way.
/// Data descriptors are never written, and are read only when they agree
/// with the central directory. Official exports are inconsistent about which
/// they use — the current desktop app deflates — so a reader that refused
/// deflate could not open what this package itself writes.
enum ZipReader {
    /// An entry, and where its payload sits in the file.
    struct Located {
        /// The entry's metadata.
        let entry: RMDocEntry
        /// The byte range of the payload within the file.
        let payload: Range<Int>
    }

    /// Delivers one verified entry at a time so a streaming caller can release each payload.
    ///
    /// `include` sees every entry, in directory order, before anything is
    /// inflated; `didInflate` is told each time a deflated payload is about
    /// to be — what a test counts to show a skipped entry never was — and
    /// `inflatingFrom` is shown the very bytes the decoder reads, which a
    /// test holds against the archive's own to show they were not copied.
    static func forEachEntry(
        in data: Data,
        limits: RMDocReadLimits = .default,
        where include: (RMDocEntry) throws -> Bool = { _ in true },
        didInflate: ((RMDocEntry) -> Void)? = nil,
        inflatingFrom: ((UnsafeRawBufferPointer) -> Void)? = nil,
        _ body: (RMDocFile) throws -> Void
    ) throws {
        let chosen = try directory(of: data, limits: limits).filter { try include($0.entry) }
        try limits.check(chosen.lazy.map(\.entry))

        for located in chosen {
            let bytes = try contents(of: located, in: data, didInflate: didInflate, inflatingFrom: inflatingFrom)
            try body(RMDocFile(entry: located.entry, verifiedData: bytes))
        }
    }

    /// One entry's bytes, inflated if they were deflated, and verified
    /// against the checksum the directory carries for them.
    private static func contents(
        of located: Located,
        in data: Data,
        didInflate: ((RMDocEntry) -> Void)?,
        inflatingFrom: ((UnsafeRawBufferPointer) -> Void)?
    ) throws -> Data {
        let entry = located.entry
        let bytes: Data

        if entry.isCompressed {
            didInflate?(entry)
            // Inflated in place, out of the archive's own bytes — mapped or
            // already in memory, whichever the caller handed over: the
            // compressed payload is never copied, so its size costs reading
            // time rather than heap — and `maximumCompressedEntrySize` and
            // `maximumCompressedTotalSize` bound the time.
            let inflated = data.withUnsafeBytes { archive in
                let payload = UnsafeRawBufferPointer(rebasing: archive[located.payload])
                inflatingFrom?(payload)
                return Deflate.decompress(payload, count: entry.uncompressedSize)
            }

            guard let inflated else {
                throw RMDocError.malformedArchive("deflated entry does not inflate: \(entry.name)")
            }

            bytes = inflated
        } else {
            // A stored payload is the file itself, and its length is the
            // declared size the limits have already weighed.
            let base = data.startIndex
            bytes = data.subdata(in: base + located.payload.lowerBound..<base + located.payload.upperBound)
        }

        // Over the entry's own bytes, which for a deflated entry is what
        // came out — the checksum a zip carries is of the payload, never
        // of its compressed form.
        guard CRC32.checksum(bytes) == entry.crc32 else {
            throw RMDocError.checksumMismatch(name: entry.name)
        }

        return bytes
    }

    /// Where the central directory sits and how many records it holds, as
    /// the end record states them once they have been checked.
    private struct Extent {
        /// How many records the end record counts.
        let entryCount: Int
        /// Where the first directory record begins.
        let offset: Int
        /// Where the directory ends: its offset plus its size.
        let end: Int
    }

    /// The table of contents, every claim in it checked and nothing
    /// inflated.
    ///
    /// The order of the checks is part of the contract: each refusal names
    /// the first thing wrong, and the tests pin which that is.
    static func directory(of data: Data, limits: RMDocReadLimits = .default) throws -> [Located] {
        let bytes = Bytes(data: data)
        let extent = try directoryExtent(in: bytes, limits: limits)
        let records = try walkRecords(in: bytes, extent: extent, maximumNameLength: limits.maximumNameLength)

        // Two records pointing into the same bytes is how a few kilobytes
        // become a petabyte of output without one entry looking unusual —
        // the overlapping-entry bomb. An honest archive lays its entries end
        // to end.
        let ordered = records.sorted { $0.region.lowerBound < $1.region.lowerBound }

        for (previous, next) in zip(ordered, ordered.dropFirst())
        where previous.region.upperBound > next.region.lowerBound {
            throw RMDocError.malformedArchive("entries overlap: \(next.located.entry.name)")
        }

        return records.map(\.located)
    }

    /// Finds the end record and checks what it says about the directory:
    /// no ZIP64, one disk, a count and a size inside the limits, and a
    /// directory that ends before the end record begins.
    private static func directoryExtent(in bytes: Bytes, limits: RMDocReadLimits) throws -> Extent {
        guard let end = findEndRecord(in: bytes) else {
            throw RMDocError.notAnArchive
        }

        let thisDisk = try bytes.u16(end + 4)
        let directoryDisk = try bytes.u16(end + 6)
        let entriesOnDisk = try bytes.u16(end + 8)
        let entryCount = try bytes.u16(end + 10)
        let directorySize = try bytes.u32(end + 12)
        let directoryOffset = try bytes.u32(end + 16)
        // ZIP64 announces itself with a locator right before the end record
        // — after the directory, not inside it: the last record's comment
        // may end in the same four bytes and is no locator. When the end
        // record's own fields are ZIP64's sentinels, the directory's end is
        // unknowable and the signature is taken at its word.
        let locator = end - 20

        if locator >= 0, try bytes.u32(locator) == 0x0706_4B50 {
            let sentinel = directorySize == 0xFFFF_FFFF || directoryOffset == 0xFFFF_FFFF

            if sentinel || locator >= directoryOffset + directorySize {
                throw RMDocReadError.zip64Unsupported
            }
        }

        guard thisDisk == 0, directoryDisk == 0, entriesOnDisk == entryCount else {
            throw RMDocReadError.spannedArchive
        }

        guard entryCount <= limits.maximumEntryCount else {
            throw RMDocReadError.tooManyEntries(count: entryCount, limit: limits.maximumEntryCount)
        }

        let directoryEnd = directoryOffset + directorySize

        guard directoryEnd <= end else {
            throw RMDocError.malformedArchive("central directory outside the file")
        }

        // After the structural check, so a size that lies is named as a lie;
        // before the walk, so a directory too large to list costs nothing.
        guard directorySize <= limits.maximumDirectorySize else {
            throw RMDocReadError.directoryTooLarge(size: directorySize, limit: limits.maximumDirectorySize)
        }

        return Extent(entryCount: entryCount, offset: directoryOffset, end: directoryEnd)
    }

    /// Reads the records the end record counts, one after another, refusing
    /// a name used twice, a directory with bytes left over, and one with no
    /// records at all.
    private static func walkRecords(in bytes: Bytes, extent: Extent, maximumNameLength: Int) throws -> [Record] {
        var records: [Record] = []
        records.reserveCapacity(min(extent.entryCount, (extent.end - extent.offset) / 46))
        var names: Set<String> = []
        var cursor = extent.offset

        for _ in 0..<extent.entryCount {
            let record = try record(
                at: cursor, in: bytes, directoryOffset: extent.offset, directoryEnd: extent.end,
                maximumNameLength: maximumNameLength
            )
            let name = record.located.entry.name

            guard names.insert(name).inserted else {
                throw RMDocError.duplicateName(name)
            }

            records.append(record)
            cursor = record.end
        }

        // A directory longer than its count hides entries from this reader
        // that another reader would see; two readers must not disagree about
        // what an archive holds.
        guard cursor == extent.end else {
            throw RMDocError.malformedArchive("central directory holds more than the end record counts")
        }

        guard !records.isEmpty else { throw RMDocError.emptyArchive }

        return records
    }

    /// The end record is found from the tail: it is the one structure with a
    /// variable-length comment behind it, so the last 65557 bytes are the
    /// only place it can sit. A match must also account for every byte after
    /// itself, or the signature inside some entry's payload would pass.
    private static func findEndRecord(in bytes: Bytes) -> Int? {
        guard bytes.count >= 22 else { return nil }

        let lowest = max(0, bytes.count - 22 - 0xFFFF)
        var offset = bytes.count - 22

        while offset >= lowest {
            if (try? bytes.u32(offset)) == 0x0605_4B50,
                let comment = try? bytes.u16(offset + 20),
                offset + 22 + comment == bytes.count
            {
                return offset
            }

            offset -= 1
        }

        return nil
    }

    /// Little-endian reads that refuse to leave the file. Every offset
    /// above is a sum of fields at most 32 bits wide, so none of the
    /// arithmetic can overflow an `Int`; the reads themselves are where a
    /// claim pointing past the bytes is caught.
    ///
    /// The incoming Data may be a slice with a non-zero start, so every
    /// absolute offset is taken from its own `startIndex`.
    struct Bytes {
        /// The archive bytes, which may be a slice with a non-zero start.
        let data: Data
        /// The number of bytes in the archive.
        var count: Int { data.count }

        /// The little-endian 16-bit value at `offset`, or an error if it runs past the file.
        func u16(_ offset: Int) throws -> Int {
            guard offset >= 0, offset + 2 <= data.count else {
                throw RMDocError.malformedArchive("a field runs past the file")
            }

            let base = data.startIndex + offset
            return Int(data[base]) | Int(data[base + 1]) << 8
        }

        /// The little-endian 32-bit value at `offset`, or an error if it runs past the file.
        func u32(_ offset: Int) throws -> Int {
            try u16(offset) | u16(offset + 2) << 16
        }

        /// The `length` bytes at `offset`, or an error if they run past the file.
        func slice(_ offset: Int, _ length: Int) throws -> Data {
            guard offset >= 0, length >= 0, offset + length <= data.count else {
                throw RMDocError.malformedArchive("a field runs past the file")
            }

            let base = data.startIndex + offset
            return data[base..<base + length]
        }
    }
}
