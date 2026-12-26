# RMDoc

[![CI](https://github.com/altessa-s/rmdoc-swift/actions/workflows/ci.yml/badge.svg)](https://github.com/altessa-s/rmdoc-swift/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

The `.rmdoc` container: the file a reMarkable tablet and the reMarkable apps
export and import a document as. Packing and unpacking only; what the files
inside mean is the caller's business. It is not sync v3 and shares nothing with
it: no `docSchema`, no hashes, none of the cloud's code.

A Swift binding to **[rmdoc-lib](https://github.com/altessa-s/rmdoc-lib)**,
the portable C23 library that reads and writes the container. The Swift types
and errors are this package's; the ZIP reading, writing and checks are
rmdoc-lib's.

Part of **[Slate Drive](https://slatedrive.app)**
([repository](https://github.com/altessa-s/slatedrive)), the macOS app that
shows a reMarkable library in Finder. Its sibling
**[rmlines-swift](https://github.com/altessa-s/rmlines-swift)** reads and
writes the `.rm` pages this container carries.

## Format

The container is a zip of the document's files in the layout the device keeps:

```
   <uuid>.content
   <uuid>.metadata
   <uuid>.pagedata
   <uuid>/<page-uuid>.rm
```

The zip's own table of contents is the list of files. There is no index to
write and no hash to compute; content addressing exists only in the cloud.

## Dependencies

The package builds on macOS, Linux and Windows with Swift 6.3. It compiles
rmdoc-lib v1.2.1 from `Sources/CRMDoc`
([MIT license](Sources/CRMDoc/LICENSE)), which deflates and inflates with its
own copy of miniz under private names
([third-party notices](Sources/CRMDoc/THIRD-PARTY.md)). There are no external
package dependencies, not even a logger: an archive that will not open throws
`RMDocError`, and a failure of the file system or of memory throws a
`POSIXError` (on Windows, an `NSError` in `NSWin32ErrorDomain` for the file
system). Before the binding, a file that would not open threw Foundation's
`CocoaError`. The tests deflate the archives they build by hand with the
system `Compression` framework, or with miniz 3.1.2 from `Sources/CMiniz` where
there is none; the library does not link it.

`Scripts/update-clib.sh <rmdoc-lib checkout> [ref]` replaces `Sources/CRMDoc`
with a tagged revision of rmdoc-lib and records it in `VERSION` and `COMMIT`.
Run it on macOS.

The messages of `RMDocError.malformedArchive` are rmdoc-lib's, and they do not
name the entry.

## Design

**Subset of zip.** One directory level, no ZIP64, no encryption; entries stored
or deflated, read and written either way. ZIP64, encrypted entries and spanned
archives are refused with a named `RMDocReadError`: the writer never produces
them and `RMDocFile` could not hold such a payload. Data descriptors are never
written and are read only when they agree with the central directory. Any other
compression method is refused as `unsupportedCompression`, with the method.
The writer stores by default and deflates on request
(`RMDocWriter.Compression`). Slate Drive asks for deflate on every export: a
tablet handed a large stored container imports it and then runs out of memory
opening it, where the same bytes deflated open fine.

**Deterministic packing.** The timestamp is fixed at 1980-01-01, the earliest
DOS time, and entries keep the order given: one document packs into one
sequence of bytes.

**Streaming stays inside the subset.** `RMDocWriter` learns a streamed file's
checksum and length as the payload goes past and writes them back into its
header, so its output is a file, not a pipe. Stored entries come out
byte-identical to `packed()`'s.

**The reader trusts nothing.** Lengths and offsets come off the wire; every read
is bounds-checked and every payload is verified against its checksum. Every name
passes the same validation as a file built by hand. Refused: `../`, absolute
paths, a drive-qualified name (`C:`), a third directory level, a backslash, a
dot-prefixed component, a control character and a format character. The last is
refused because `\u{202E}` renders `invoice<RLO>gpj.exe` as a picture while a
filesystem opens an executable. A name longer than the sixteen-bit field that
carries it is refused.

A deflated entry's uncompressed length is checked against what deflate can
physically produce from the entry's bytes (1032:1 at most) before anything is
allocated for it.

The central directory is read whole before anything is inflated, and every
record is held to the file and to the rest:

- the local header must restate the directory's name, method, checksum and sizes,
  or defer them to a data descriptor that does;
- no payload may run past the file or into the directory;
- no two entries may share bytes (the overlapping-entry bomb);
- the directory must hold exactly the records its end record counts.

A hostile or duplicate name anywhere refuses the archive, whether or not its
entry was going to be read.

**Limits are the caller's.** `RMDocReadLimits` caps the entry count, each
entry's declared size and the total a read may declare, each entry's compressed
size and the compressed total, and the ratio of declared to compressed size.
They are weighed over every entry a read will inflate, together and before the
first of them is inflated, so a refusal costs a walk of the directory.

The directory's own limits are the entry count, the directory's size as the end
record declares it, and the length of each name. They bound the directory walk
itself, so they hold over the whole archive and over a listing too. The
directory's size is weighed before the first record is read and each name's
length before the name is decoded.

The size ceilings default to the format's own (65 535 entries, four gigabytes
an entry, a directory as large as the file, 65 535-byte names). The ratio
ceiling defaults to 200:1 for entries over a megabyte. `RMDocReadLimits.format`
restores deflate's physical 1032:1 for every entry.

For somebody else's file, set the directory's two limits. 16 MiB of directory
is 256 bytes a record at 65 535 entries; a tablet's names are UUID paths under a
hundred bytes, so 65 535 entries list in under 9 MiB. 1 024-byte names are
`PATH_MAX` on the supported platforms, past which a name cannot be unpacked. On
a tighter budget, 4 MiB still holds some 30 000 tablet-shaped entries.

**Inflation never runs ahead of the stream.** A deflated payload is inflated in
place from the (mapped) archive's own bytes, never copied. The compressed budget
bounds the time a stream that declares nothing can take (gigabytes of empty
deflate blocks are valid). The declared size is not allocated up front: the
output starts small and doubles as the decoder fills it, never past the declared
length. Once that length is reached the decoder is offered one spare byte, enough
to tell "ended here" from "had more to say". An entry that inflates to any other
length, or to bytes that fail its checksum, is refused.

**Choose before inflating.** `RMDocArchive.entries(in:)` lists the directory
(name, method, compressed and declared size, checksum) without inflating
anything. `forEachFile(unpacking:limits:where:_:)` asks about every entry before
it inflates any; what the caller declines is never inflated, never checksummed
and never weighed against the size limits.

**CRC-32.** The zip flavour: IEEE polynomial, reflected. It is not the CRC-32C
the cloud's blob storage uses.

## Types

| Type | What it is |
|---|---|
| `RMDocFile` | One file, named the way the device lays it out. The name is validated on construction; `documentID` answers which document it belongs to: the folder for a page file, the stem for a root file. |
| `RMDocArchive` | The container in memory: files in packing order. `init(files:)` starts an export, `init(unpacking:)` reads an import, `packed()` is the bytes to write as `<name>.rmdoc`, `documentIDs` the documents inside in order of first appearance (a folder sent whole arrives as several). |
| `RMDocWriter` | The container onto disk as it is gathered: entries as bytes or streamed files, stored or deflated, per entry too (an EPUB's `mimetype` must be stored whatever the rest does). Headers are patched once a payload's checksum is known. Its `.package` layout takes any relative name a zip specification lays out, nested or dotted, with only the zip-slip guard, for the EPUB and Word writers that borrow it. |
| `RMDocEntry` | One entry as the central directory describes it (name, method, compressed and declared size, checksum) before anything is inflated. What a selective read chooses by. |
| `RMDocReadLimits` | What one read may take: entry count, the central directory's size, each name's length, each entry's declared and compressed size, the read's declared and compressed totals, the compression ratio past a threshold. `.default` and `.format` are the two presets. |
| `RMDocError` | One vocabulary for both directions; the cases name the file at fault. |
| `RMDocReadError` | What a read declines for what it asks rather than for lying: a limit exceeded, ZIP64, an encrypted entry, a spanned archive. It is separate from `RMDocError` and not frozen. Give every `switch` over it an `@unknown default`: against the binary framework a later case then reaches that branch instead of breaking the client, but a source build without library evolution accepts an exhaustive `switch` without one, which stops compiling when a case is added. |

Reading has the same two shapes as writing: `RMDocArchive(unpacking:)` for a
container small enough to hold, `RMDocArchive.forEachFile(unpacking:)` for one
that is not. The latter maps the file and hands over each entry as it is
verified, so the peak is one payload rather than all of them. Both take
`limits:`, and `forEachFile` takes `where:` to choose entries from the directory
before any is inflated. Both read from a `URL` or from `Data` the caller already
holds, and from `Data` a deflated payload is inflated in place, exactly as from
a mapping this package makes. A host can list, vet and read through one mapping,
with no second open of the path between them. A mapping is not a snapshot: the
file must stay unchanged while it is listed and read, or the host reads from a
copy.

## Using this package

**As a source dependency:**

```swift
dependencies: [
    .package(url: "https://github.com/altessa-s/rmdoc-swift.git", from: "1.0.3"),
    // or, beside a checkout: .package(path: "../rmdoc-swift")
],
targets: [
    .target(
        name: "YourTarget",
        // The package is identified by its directory — `rmdoc-swift` —
        // not by the library product it vends, which is `RMDoc`.
        dependencies: [.product(name: "RMDoc", package: "rmdoc-swift")]
    ),
]
```

**As a binary** (Apple platforms only; Linux and Windows consumers use the
source dependency above). `Scripts/build-xcframework.sh` produces
`RMDoc.xcframework`, and every release attaches one. Name it as a binary target
by path, or by the `url` and `checksum` the release notes give:

```swift
targets: [
    .binaryTarget(name: "RMDoc", path: "RMDoc.xcframework"),
]
```

A binary module carries no testability, so a consumer's tests see the public
API only. A test that needs the inside of the reader or the writer belongs in
this repository.

The framework is dynamic: Xcode refuses a static binary framework for want of
an `Info.plist`, and a dynamic one means a single copy of the codec in a
process, shared by an app and its extensions through the bundle's `Frameworks`.

Unpacking and packing:

```swift
// Unpack: every name and every checksum is checked on the way in.
let archive = try RMDocArchive(unpacking: data)
for file in archive.files { … }

// Or from a file, mapped rather than read — and one file at a time,
// so a book with ink never stands whole in memory.
try RMDocArchive.forEachFile(unpacking: url) { file in
    try file.data.write(to: destination.appending(path: file.name))
}

// Somebody else's file, in a process with a budget: map it once, list the
// directory, choose, and read only what was chosen — through the same
// mapping, under the host's own limits. (The file must not change meanwhile:
// a mapping is not a snapshot.)
let limits = RMDocReadLimits(
    maximumEntrySize: 256 << 20,
    maximumTotalSize: 512 << 20,
    maximumDirectorySize: 4 << 20,
    maximumNameLength: 1024
)
let data = try Data(contentsOf: url, options: .alwaysMapped)
let id = try RMDocArchive.entries(in: data, limits: limits).first { $0.name.hasSuffix(".content") }?.documentID
try RMDocArchive.forEachFile(
    unpacking: data,
    limits: limits,
    where: { $0.documentID == id && !$0.name.hasSuffix(".epub") },
    { file in keep(file) }
)

// Pack in memory, for a document small enough to hold twice.
let bytes = try RMDocArchive(files: files).packed()

// Or stream it to disk, which is what an export with ink wants —
// and what asks for deflate.
let writer = try RMDocWriter(to: url, compression: .deflate)
for file in files { try writer.add(name: file.name, data: file.data) }
try writer.add(name: "\(documentID).pdf", contentsOf: attachment)
try writer.finish()
```

## Tests

```sh
swift test
```

`RMDocTests` covers:

- the round trip, stored and deflated, determinism, byte parity between the
  writer and `packed()`, and both layouts;
- a refusal for every way an archive can lie about itself: a hostile name, a
  flipped byte, an unsupported method, a deflated entry claiming more than
  deflate could produce;
- hand-built archives that tell one lie at a time: a local header that
  disagrees with the directory, a data descriptor that does, entries that share
  bytes, ZIP64, encryption, spanning, every truncation and every single flipped
  byte;
- a generated deflate bomb, refused on its ratio before anything is inflated;
- selective reads: a skipped entry is never handed over.

The test bytes are synthetic. No container exported by the tablet or the
official apps is checked in, so the reader is held to the zip format as
specified rather than to a captured export, and the tests cannot say whether the
tablet accepts a packed archive.

## Building the framework

```sh
Scripts/build-xcframework.sh                              # -> build/RMDoc.xcframework
```

`Package.swift` is the real project; `project.yml` beside it declares the same
sources as a framework target, because archiving a SwiftPM library product
leaves a bare `.o`. The script
generates that project with XcodeGen, archives it for macOS (arm64 and
x86_64), iOS (arm64) and the iOS Simulator (arm64 and x86_64), checks that
each is a dynamic framework with every slice it should have, and wraps them.
It needs Xcode with Swift 6.3 and `brew install xcodegen`.

## Releasing

Push a tag. `1.2.0` and `v1.2.0` both work, and a hyphen makes it a
pre-release (`1.2.0-beta.2`).

```sh
git tag 1.2.0
git push origin 1.2.0
```

The tag runs the tests, builds the framework, zips it with `ditto` (a plain
`zip` mangles the symlinks in an `.xcframework`), and publishes it with the
lines a consumer pastes. The checksum is computed in the same step from the
bytes that are uploaded.

The tag is also the version the framework declares. `project.yml` carries
0.0.0, meaning "not a release". To reproduce a release build locally:

```sh
RMDOC_VERSION=1.2.0 Scripts/build-xcframework.sh
```

## See also

- **[rmlines-swift](https://github.com/altessa-s/rmlines-swift)** — the `.rm`
  v6 page format the container's pages are written in, read and written.
- **[rmlines-lib](https://github.com/altessa-s/rmlines-lib)** — the same page
  format as a portable C23 library.
- **[rmdoc-lib](https://github.com/altessa-s/rmdoc-lib)** — the same
  container as a portable C23 library.
- **[Slate Drive](https://slatedrive.app)**
  ([repository](https://github.com/altessa-s/slatedrive)) — the app these
  packages are part of.

## Acknowledgements

The `.rmdoc` container is not documented by reMarkable. This package is built
on openly available information — the public ZIP specification among it —
and on the research of third-party developers who documented reMarkable's
file formats.

## License

MIT — see [LICENSE](LICENSE).

reMarkable is a trademark of reMarkable AS. This project is not affiliated
with, endorsed by or sponsored by reMarkable AS; the container format is
implemented from exports the tablet and its apps make.
