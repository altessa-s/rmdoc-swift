/* Copyright 2026 ALTESSA SOLUTIONS INC.
 * Use of this source code is governed by an MIT-style license that can be
 * found in the LICENSE file. */

#ifndef RMD_INTERNAL_H
#define RMD_INTERNAL_H
#include <assert.h>
#include <errno.h>
#include <limits.h>
#include <rmdoc/rmdoc.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* A node of the balanced tree that detects duplicate entry names. */
typedef struct rmd_name_node {
  /* The subtrees with smaller and larger keys. */
  struct rmd_name_node *left, *right;
  /* The normalized code points of the name. */
  uint32_t* key;
  /* Number of code points in key. */
  size_t length;
  /* Height of the subtree, for balancing. */
  int height;
} rmd_name_node;

/* Where an entry sits in the archive bytes. */
typedef struct {
  /* Offset of the payload, then the start of the local header and the end of
   * the entry's data. */
  size_t payload, start, end;
} rmd_location;

/* The state of an open archive reader. */
struct rmd_reader {
  /* The archive bytes, borrowed or mapped. */
  rmd_bytes data;
  /* The limits the reader was opened with. */
  rmd_limits limits;
  /* The parsed directory entries. */
  rmd_entry* entries;
  /* Where each entry's data sits in the bytes. */
  rmd_location* locations;
  /* Number of entries. */
  size_t count;
  /* True when data is a file mapping that close must unmap. */
  bool mapped;
};

/* Allocates n bytes (at least one); NULL on failure or injected test
 * failure. */
void* rmd_alloc(size_t n);

/* Zero-initializes n elements of size bytes; NULL on overflow, injected
 * test failure, or allocation failure. */
void* rmd_calloc(size_t n, size_t size);

/* Resizes p to at least one byte; on failure (including an injected test
 * failure) returns NULL and leaves p unchanged. */
void* rmd_realloc(void* p, size_t n);

#ifdef RMDOC_TESTING
/* Lets count more allocations succeed and fails the one after them, once,
 * for tests; SIZE_MAX disarms the hook. */
void rmd_test_fail_after(size_t count);

/* True once an allocation armed by rmd_test_fail_after has been failed. */
bool rmd_test_did_fail(void);
#endif

/* Fills *e (if not NULL) with code, the exceeded value/limit and a
 * truncated copy of name, then returns code. message defaults to the
 * status text. */
rmd_status rmd_fail(rmd_error* e, rmd_status code, rmd_str name,
                    uint64_t actual, uint64_t limit, const char* message);

/* Shorthand for rmd_fail with no name or limit values; use when name,
 * actual and limit do not apply. */
#define RMD_FAIL(e, code, message) \
  rmd_fail(e, code, (rmd_str){0}, 0, 0, message)

/* Decodes one UTF-8 code point at byte offset at into *cp, rejecting
 * overlong encodings and surrogates. Returns the offset just past it, or 0
 * on malformed input or end of string. */
size_t rmd_utf8_next(rmd_str s, size_t at, uint32_t* cp);

/* Reports whether s is entirely valid UTF-8, scalar by scalar. */
bool rmd_utf8_valid(rmd_str s);

/* Inserts name, keyed by its NFD-normalized code points, into the
 * balanced tree for duplicate detection. Returns RMD_ERR_DUPLICATE_NAME if
 * an equivalent name is already present. */
rmd_status rmd_names_insert(rmd_name_node** tree, rmd_str name);

/* Frees every node of the tree, recursively. */
void rmd_names_free(rmd_name_node* tree);

/* Reports RMD_ERR_DUPLICATE_NAME if name (compared by NFD-normalized code
 * points) is already in tree, without inserting it. */
rmd_status rmd_names_check(const rmd_name_node* tree, rmd_str name);

/* Inflates a raw deflate stream into a newly allocated buffer of exactly
 * expected bytes; fails if the stream is malformed or decompresses to a
 * different size. */
rmd_status rmd_inflate(rmd_bytes data, uint32_t expected, rmd_buffer* out);

/* Raw-deflates data into a newly allocated buffer, but only when the
 * result is smaller; otherwise leaves *out empty so the caller stores the
 * original. Fails only on allocation failure. */
rmd_status rmd_deflate(rmd_bytes data, rmd_buffer* out);

/* CRC-32 of data, continuing from a prior checksum (0 to start fresh). */
uint32_t rmd_crc32(uint32_t crc, rmd_bytes data);

/* A CRT failure can occur without an underlying Win32 error. */
static inline void rmd_clear_stream_error(void) {
#ifdef _WIN32
  _set_doserrno(0);
#endif
}

/* The OS error code of the last failed stream call, or zero if none. */
static inline uint32_t rmd_stream_error(void) {
#ifdef _WIN32
  unsigned long code = 0;
  _get_doserrno(&code);
  return code;
#else
  return errno > 0 ? (uint32_t)errno : 0;
#endif
}

/* Fills e as RMD_ERR_IO with os_code and message and returns RMD_ERR_IO. */
rmd_status rmd_io_fail(rmd_error* e, uint32_t os_code, const char* message);

/* Opens path (UTF-8, even on Windows) for binary reading or, if write,
 * truncating binary writing. */
rmd_status rmd_fopen(const char* path, bool write, FILE** out, rmd_error* e);

/* Rejects a source that refers to the writer's own output file. */
rmd_status rmd_check_source(FILE* source, FILE* output, rmd_error* e);

/* Seeks file to an absolute byte position, with 64-bit offsets on every
 * platform. */
int rmd_seek(FILE* file, uint64_t position);

/* Unmaps a region previously produced by a memory-mapped file open. No-op
 * on an empty mapping. */
void rmd_unmap(rmd_bytes data);

/* Little-endian 16-bit integer read from p. */
uint16_t rmd_u16(const uint8_t* p);

/* Little-endian 32-bit integer read from p. */
uint32_t rmd_u32(const uint8_t* p);

/* Writes x into p as a little-endian 16-bit integer. */
void rmd_put16(uint8_t* p, uint16_t x);

/* Writes x into p as a little-endian 32-bit integer. */
void rmd_put32(uint8_t* p, uint32_t x);

/* A single ZIP32 local record can exceed size_t on a 32-bit host. */
static inline uint64_t rmd_local_size(size_t name_length, uint64_t payload) {
  return payload + 30 + name_length;
}

/* Bytes already used by entries, plus the pending directory and end record. */
static inline bool rmd_zip32_fits(uint64_t body, uint64_t directory) {
  return body <= UINT32_MAX && directory <= UINT32_MAX &&
         body + directory + 22 <= UINT32_MAX;
}

#endif
