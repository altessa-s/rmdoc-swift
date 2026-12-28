#!/bin/bash
# Refresh the CRMDoc SwiftPM target from an immutable rmdoc-lib revision.
#
#   Scripts/update-clib.sh <rmdoc-lib checkout> [ref]
#
# ref defaults to HEAD; a release vendors its tag (e.g. v1.2.1). Only
# committed content is copied, so the checkout's working tree may be dirty.
# macOS only: replacing an existing target swaps directories with renamex_np.
set -euo pipefail
[[ $# == 1 || $# == 2 ]] || { echo "usage: $0 <rmdoc-lib checkout> [ref]" >&2; exit 2; }
src=$(cd "$1" && pwd -P)
ref=${2:-HEAD}
root=$(cd "$(dirname "$0")/.." && pwd -P)
commit=$(git -C "$src" rev-parse --verify "$ref^{commit}")
version=$(git -C "$src" describe --tags --always "$commit")
tree=$(mktemp -d "$root/Sources/.CRMDoc.XXXXXX")
trap 'rm -rf "$tree"' EXIT
git -C "$src" archive "$commit" src include vendor LICENSE COPYRIGHT THIRD-PARTY.md UNICODE-LICENSE.txt | tar -x -C "$tree"
test -s "$tree/include/rmdoc/rmdoc.h"
test -s "$tree/src/rmd_reader.c"
echo "$version" > "$tree/VERSION"
echo "$commit" > "$tree/COMMIT"
# Swift's Clang importer reads modules in C17 mode, where constexpr and bare
# bool do not exist. The C objects themselves compile with C23 semantics.
cat > "$tree/include/CRMDoc.h" <<'HEADER'
#if !defined(__cplusplus) && __STDC_VERSION__ < 202311L
#include <stdbool.h>
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wc23-extensions"
#include <assert.h>
#define constexpr static const
#include "rmdoc/rmdoc.h"
#undef constexpr
#pragma clang diagnostic pop
#else
#include "rmdoc/rmdoc.h"
#endif
HEADER
cat > "$tree/include/module.modulemap" <<'MAP'
module CRMDoc {
    header "CRMDoc.h"
    export *
}
MAP
# macOS renamex_np exchanges two directory names in one filesystem operation.
python3 - "$tree" "$root/Sources/CRMDoc" <<'PY'
import ctypes
import os
import sys

source, dest = map(os.fsencode, sys.argv[1:])
if os.path.exists(dest):
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.renamex_np(source, dest, 2):
        raise OSError(ctypes.get_errno(), "cannot exchange vendored directories")
else:
    os.rename(source, dest)
PY
echo "vendored rmdoc-lib $version at $commit"
