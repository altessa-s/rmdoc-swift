// swift-tools-version: 6.3
// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

// The `.rmdoc` container: the file the tablet and the reMarkable apps export
// and import a document as. Packing and unpacking only — a plain zip of the
// document's files in the device layout, stored or deflated. It is not sync
// v3 and shares nothing with it: no docSchema, no hashes, none of the cloud's
// code.
//
// Depends on nothing, and that is not a boast but the reason this package can
// stand on its own: bytes in, bytes out. Not even a logger — an archive that
// will not open says so by throwing.
import PackageDescription

let package = Package(
    name: "RMDoc",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [
        .library(name: "RMDoc", targets: ["RMDoc"])
    ],
    targets: [
        .target(
            name: "CMiniz",
            path: "Sources/CMiniz",
            publicHeadersPath: ".",
            cSettings: [.define("MINIZ_NO_STDIO"), .define("MINIZ_NO_ARCHIVE_APIS"), .define("MINIZ_NO_TIME")]
        ),
        // rmdoc-lib, vendored by Scripts/update-clib.sh from a tagged revision.
        // Its miniz is compiled through src/rmd_miniz.c, under private names.
        .target(
            name: "CRMDoc",
            exclude: [
                "LICENSE", "COPYRIGHT", "VERSION", "COMMIT", "THIRD-PARTY.md", "UNICODE-LICENSE.txt",
                "vendor/miniz/miniz.c", "vendor/miniz/LICENSE.txt",
            ]
        ),
        .target(
            name: "RMDoc",
            dependencies: ["CRMDoc"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "RMDocTests",
            // The tests deflate the archives they build by hand; off Apple
            // platforms they use this miniz, which the library does not link.
            dependencies: ["RMDoc", .target(name: "CMiniz", condition: .when(platforms: [.linux, .windows]))],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ],
    cLanguageStandard: .c2x
)
