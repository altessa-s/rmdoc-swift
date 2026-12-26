// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation
import Testing

@testable import RMDoc

/// Patches a deflated entry's header and directory to claim 100 bytes with their CRC and expects
/// malformedArchive for an entry that does not inflate.
@Test func archiveRejectsTruncatedInflation() throws {
    let url = FileManager.default.temporaryDirectory.appending(path: "deflate-audit-\(UUID())")

    defer { try? FileManager.default.removeItem(at: url) }

    let writer = try RMDocWriter(to: url, compression: .deflate)
    try writer.add(name: "document.content", data: Data(repeating: 65, count: 10000))
    try writer.finish()
    var bytes = try Data(contentsOf: url)
    let directory = try #require(bytes.range(of: Data([0x50, 0x4b, 0x01, 0x02]))).lowerBound
    func patch(_ offset: Int, _ value: UInt32) {
        for index in 0..<4 { bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (index * 8)) }
    }
    let crc = CRC32.checksum(Data(repeating: 65, count: 100))
    patch(14, crc)
    patch(22, 100)
    patch(directory + 16, crc)
    patch(directory + 24, 100)
    #expect(throws: RMDocError.malformedArchive("malformed archive")) {
        _ = try RMDocArchive(unpacking: bytes)
    }
}
