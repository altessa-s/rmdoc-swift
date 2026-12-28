/* Copyright 2026 ALTESSA SOLUTIONS INC.
 * Use of this source code is governed by an MIT-style license that can be
 * found in the LICENSE file. */

#include "rmd_internal.h"

/* An entry already written, with where its local header starts. */
typedef struct {
  /* The entry as it will appear in the central directory. */
  rmd_entry entry;
  /* Offset of the entry's local header in the output. */
  uint32_t offset;
} write_record;

/* The state of an archive being written to a file. */
struct rmd_writer {
  /* The output file, or null once it is closed. */
  FILE* file;
  /* The compression method used when an entry asks for the default. */
  rmd_compression compression;
  /* The name rules applied to added entries. */
  rmd_layout layout;
  /* The entries written so far. */
  write_record* records;
  /* Number of entries and the room allocated for them. */
  size_t count, capacity;
  /* Bytes written so far and the size of the central directory to come. */
  uint64_t offset, directory_size;
  /* The tree of names already used, to reject duplicates. */
  rmd_name_node* names;
  /* The read buffer rmd_writer_add_file streams sources through, allocated
   * on its first use and kept until the writer is closed. */
  uint8_t* chunk;
  /* True once the central directory has been written. */
  bool finished;
};

/* Size of the writer's chunk buffer: one read and one write per mebibyte. */
constexpr size_t RMD_CHUNK_SIZE = 1u << 20;

/* ZIP readers may use a legacy encoding unless bit 11 marks a UTF-8 name. */
static uint16_t name_flags(rmd_str name) {
  for (size_t i = 0; i < name.length; i++) {
    if ((uint8_t)name.bytes[i] >= 0x80) return 0x0800;
  }

  return 0;
}

/* Encodes a 30-byte ZIP local file header for r into p. */
static void local_header(uint8_t p[30], const write_record* r) {
  memset(p, 0, 30);
  rmd_put32(p, 0x04034b50);
  rmd_put16(p + 4, r->entry.method ? 20 : 10);
  rmd_put16(p + 6, name_flags(r->entry.name));
  rmd_put16(p + 8, r->entry.method);
  rmd_put16(p + 12, 0x21);
  rmd_put32(p + 14, r->entry.crc32);
  rmd_put32(p + 18, r->entry.compressed_size);
  rmd_put32(p + 22, r->entry.uncompressed_size);
  rmd_put16(p + 26, (uint16_t)r->entry.name.length);
}

/* Encodes a 46-byte ZIP central directory header for r into p. */
static void central_header(uint8_t p[46], const write_record* r) {
  memset(p, 0, 46);
  rmd_put32(p, 0x02014b50);
  rmd_put16(p + 4, 20);
  rmd_put16(p + 6, r->entry.method ? 20 : 10);
  rmd_put16(p + 8, name_flags(r->entry.name));
  rmd_put16(p + 10, r->entry.method);
  rmd_put16(p + 14, 0x21);
  rmd_put32(p + 16, r->entry.crc32);
  rmd_put32(p + 20, r->entry.compressed_size);
  rmd_put32(p + 24, r->entry.uncompressed_size);
  rmd_put16(p + 28, (uint16_t)r->entry.name.length);
  rmd_put32(p + 42, r->offset);
}

/* Encodes the 22-byte end-of-central-directory record into p. */
static void end_header(uint8_t p[22], size_t count, uint32_t size,
                       uint32_t offset) {
  memset(p, 0, 22);
  rmd_put32(p, 0x06054b50);
  rmd_put16(p + 8, (uint16_t)count);
  rmd_put16(p + 10, (uint16_t)count);
  rmd_put32(p + 12, size);
  rmd_put32(p + 16, offset);
}

/* Packs files into one in-memory archive. */
rmd_status rmd_pack(const rmd_file* files, size_t count, rmd_buffer* out,
                    rmd_error* e) {
  if (!out || (!files && count))
    return RMD_FAIL(e, RMD_ERR_INVALID_ARGUMENT, nullptr);
  if (!count) return RMD_FAIL(e, RMD_ERR_EMPTY_ARCHIVE, nullptr);
  if (count > UINT16_MAX)
    return RMD_FAIL(e, RMD_ERR_ARCHIVE_TOO_LARGE, nullptr);

  rmd_name_node* names = nullptr;
  rmd_status status = RMD_OK;
  uint64_t body = 0, dir = 0;

  for (size_t i = 0; i < count; i++) {
    rmd_str name = files[i].name;
    status = rmd_validate_name(name, RMD_DEVICE, e);

    if (status != RMD_OK) break;

    status = rmd_names_insert(&names, name);

    if (status != RMD_OK) {
      rmd_fail(e, status, name, 0, 0, nullptr);
      break;
    }

    if (!files[i].data.bytes && files[i].data.size) {
      status = RMD_FAIL(e, RMD_ERR_INVALID_ARGUMENT, nullptr);
      break;
    }

    if (files[i].data.size > UINT32_MAX) {
      status = rmd_fail(e, RMD_ERR_FILE_TOO_LARGE, name, files[i].data.size,
                        UINT32_MAX, nullptr);
      break;
    }

    body += rmd_local_size(name.length, files[i].data.size);
    dir += 46 + name.length;
  }

  rmd_names_free(names);

  if (status != RMD_OK) return status;

  /* The body is charged 16 more bytes per entry, the size of a signed data
   * descriptor, so a packed archive keeps that much ZIP32 headroom. */
  if (!rmd_zip32_fits(body + (uint64_t)count * 16, dir) ||
      body + dir + 22 > SIZE_MAX)
    return RMD_FAIL(e, RMD_ERR_ARCHIVE_TOO_LARGE, nullptr);

  rmd_buffer result = {rmd_alloc((size_t)(body + dir + 22)),
                       (size_t)(body + dir + 22)};

  if (!result.bytes) return RMD_FAIL(e, RMD_ERR_OUT_OF_MEMORY, nullptr);

  size_t at = 0, central = (size_t)body;

  for (size_t i = 0; i < count; i++) {
    const rmd_file* file = &files[i];
    uint32_t size = (uint32_t)file->data.size;
    write_record r = {{file->name, size, size, rmd_crc32(0, file->data), 0},
                      (uint32_t)at};
    local_header(result.bytes + at, &r);
    at += 30;
    memcpy(result.bytes + at, file->name.bytes, file->name.length);
    at += file->name.length;
    assert(file->data.bytes || size == 0); /* Validated before allocation. */

    if (size) memcpy(result.bytes + at, file->data.bytes, size);

    at += size;
    central_header(result.bytes + central, &r);
    central += 46;
    memcpy(result.bytes + central, file->name.bytes, file->name.length);
    central += file->name.length;
  }

  end_header(result.bytes + central, count, (uint32_t)dir, (uint32_t)body);
  *out = result;
  return RMD_OK;
}

/* Opens a writer that creates the archive at path. */
rmd_status rmd_writer_open(const char* path, rmd_compression compression,
                           rmd_layout layout, rmd_writer** out, rmd_error* e) {
  if (!path || !out ||
      (compression != RMD_STORE && compression != RMD_DEFLATE) ||
      (layout != RMD_DEVICE && layout != RMD_PACKAGE))
    return RMD_FAIL(e, RMD_ERR_INVALID_ARGUMENT, nullptr);

  rmd_writer* w = rmd_calloc(1, sizeof *w);

  if (!w) return RMD_FAIL(e, RMD_ERR_OUT_OF_MEMORY, nullptr);

  rmd_status status = rmd_fopen(path, true, &w->file, e);

  if (status != RMD_OK) {
    free(w);
    return status;
  }

  w->compression = compression;
  w->layout = layout;
  *out = w;
  return RMD_OK;
}

/* Grows the record array if needed, and fills *out with a new record
 * positioned at the writer's current offset; does not write anything yet.
 * Callers have already checked the writer's state and the name. */
static rmd_status prepare(rmd_writer* w, rmd_str name, uint64_t payload_size,
                          write_record* out, rmd_error* e) {
  if (w->count == UINT16_MAX ||
      !rmd_zip32_fits(w->offset + rmd_local_size(name.length, payload_size),
                      w->directory_size + 46 + name.length))
    return RMD_FAIL(e, RMD_ERR_ARCHIVE_TOO_LARGE, nullptr);

  if (w->count == w->capacity) {
    size_t n = w->capacity ? w->capacity * 2 : 16;
    void* p = rmd_realloc(w->records, n * sizeof *w->records);

    if (!p) return RMD_FAIL(e, RMD_ERR_OUT_OF_MEMORY, nullptr);

    w->records = p;
    w->capacity = n;
  }

  char* copy = rmd_alloc(name.length + 1);

  if (!copy) return RMD_FAIL(e, RMD_ERR_OUT_OF_MEMORY, nullptr);

  memcpy(copy, name.bytes, name.length);
  copy[name.length] = 0;
  rmd_status status = rmd_names_insert(&w->names, name);

  if (status != RMD_OK) {
    free(copy);
    return rmd_fail(e, status, name, 0, 0, nullptr);
  }

  *out = (write_record){.entry = {.name = {copy, name.length}},
                        .offset = (uint32_t)w->offset};
  return RMD_OK;
}

/* Writes n bytes to f; false on a short write. */
static bool write_bytes(FILE* f, const void* p, size_t n) {
  rmd_clear_stream_error();
  return fwrite(p, 1, n, f) == n;
}

/* Writes n bytes to the output file and advances w->offset; marks the
 * writer finished on overflow or I/O failure. */
static rmd_status append(rmd_writer* w, const void* p, size_t n, rmd_error* e) {
  if ((uint64_t)n > UINT32_MAX - w->offset) {
    w->finished = true;
    return RMD_FAIL(e, RMD_ERR_ARCHIVE_TOO_LARGE, nullptr);
  }

  if (n && !write_bytes(w->file, p, n)) {
    w->finished = true;
    return rmd_io_fail(e, rmd_stream_error(), "output write failed");
  }

  w->offset += n;
  return RMD_OK;
}

/* Writes r's local header followed by its name. */
static rmd_status start(rmd_writer* w, const write_record* r, rmd_error* e) {
  uint8_t header[30];
  local_header(header, r);
  rmd_status s = append(w, header, sizeof header, e);

  if (s == RMD_OK) s = append(w, r->entry.name.bytes, r->entry.name.length, e);

  return s;
}

/* Appends r to the writer's records and the pending directory size. */
static void remember(rmd_writer* w, write_record r) {
  w->records[w->count++] = r;
  w->directory_size += 46 + r.entry.name.length;
}

/* Compresses and appends one file under its name. */
rmd_status rmd_writer_add(rmd_writer* w, rmd_file file,
                          rmd_compression compression, rmd_error* e) {
  if (!w || (!file.data.bytes && file.data.size) ||
      (compression != RMD_DEFAULT_COMPRESSION && compression != RMD_STORE &&
       compression != RMD_DEFLATE))
    return RMD_FAIL(e, RMD_ERR_INVALID_ARGUMENT, nullptr);
  if (w->finished) return RMD_FAIL(e, RMD_ERR_ARCHIVE_FINISHED, nullptr);

  rmd_status status = rmd_validate_name(file.name, w->layout, e);

  if (status != RMD_OK) return status;
  if (file.data.size > UINT32_MAX)
    return rmd_fail(e, RMD_ERR_FILE_TOO_LARGE, file.name, file.data.size,
                    UINT32_MAX, nullptr);

  status = rmd_names_check(w->names, file.name);

  if (status != RMD_OK) return rmd_fail(e, status, file.name, 0, 0, nullptr);

  rmd_buffer compressed = {0};

  if ((compression == RMD_DEFAULT_COMPRESSION ? w->compression : compression) ==
      RMD_DEFLATE) {
    status = rmd_deflate(file.data, &compressed);

    if (status != RMD_OK) return RMD_FAIL(e, status, nullptr);
  }

  write_record r = {0};
  size_t payload_size = compressed.bytes ? compressed.size : file.data.size;
  status = prepare(w, file.name, payload_size, &r, e);

  if (status != RMD_OK) {
    rmd_buffer_free(&compressed);
    return status;
  }

  rmd_bytes data = compressed.bytes
                       ? (rmd_bytes){compressed.bytes, compressed.size}
                       : file.data;
  r.entry.method = compressed.bytes ? 8 : 0;
  r.entry.crc32 = rmd_crc32(0, file.data);
  r.entry.compressed_size = (uint32_t)data.size;
  r.entry.uncompressed_size = (uint32_t)file.data.size;
  status = start(w, &r, e);

  if (status == RMD_OK) status = append(w, data.bytes, data.size, e);

  rmd_buffer_free(&compressed);

  if (status != RMD_OK) {
    free((void*)(uintptr_t)r.entry.name.bytes);
    w->finished = true;
    return status;
  }

  remember(w, r);
  return RMD_OK;
}

/* Rewrites the CRC-32 and both sizes in the local header of the entry that
 * starts at offset, then returns the output to its end. */
static rmd_status patch_sizes(rmd_writer* w, uint32_t offset, uint32_t crc,
                              uint32_t size, rmd_error* e) {
  uint8_t patch[12];
  rmd_put32(patch, crc);
  rmd_put32(patch + 4, size);
  rmd_put32(patch + 8, size);

  if (rmd_seek(w->file, (uint64_t)offset + 14) ||
      !write_bytes(w->file, patch, sizeof patch) ||
      rmd_seek(w->file, w->offset))
    return rmd_io_fail(e, rmd_stream_error(), "header patch failed");

  return RMD_OK;
}

/* Reads the file at path and appends it under name. */
rmd_status rmd_writer_add_file(rmd_writer* w, rmd_str name, const char* path,
                               rmd_error* e) {
  if (!w || !path) return RMD_FAIL(e, RMD_ERR_INVALID_ARGUMENT, nullptr);
  if (w->finished) return RMD_FAIL(e, RMD_ERR_ARCHIVE_FINISHED, nullptr);

  rmd_status status = rmd_validate_name(name, w->layout, e);

  if (status != RMD_OK) return status;

  status = rmd_names_check(w->names, name);

  if (status != RMD_OK) return rmd_fail(e, status, name, 0, 0, nullptr);

  FILE* source;
  status = rmd_fopen(path, false, &source, e);

  if (status != RMD_OK) return status;

  write_record r = {0};
  uint64_t size = 0;
  uint32_t crc = 0;
  /* Compare open files so a second path to the staging file is caught too. */
  status = rmd_check_source(source, w->file, e);

  if (status != RMD_OK) goto cleanup;

  if (!w->chunk) {
    w->chunk = rmd_alloc(RMD_CHUNK_SIZE);

    if (!w->chunk) {
      status = RMD_FAIL(e, RMD_ERR_OUT_OF_MEMORY, nullptr);
      goto cleanup;
    }
  }

  status = prepare(w, name, 0, &r, e);

  if (status != RMD_OK) goto cleanup;

  status = start(w, &r, e);

  while (status == RMD_OK) {
    rmd_clear_stream_error();
    size_t n = fread(w->chunk, 1, RMD_CHUNK_SIZE, source);
    uint32_t code = rmd_stream_error();

    if (ferror(source)) {
      status = rmd_io_fail(e, code, "source read failed");
      break;
    }

    if (!n) break;

    size += n;

    if (size > UINT32_MAX) {
      status =
          rmd_fail(e, RMD_ERR_FILE_TOO_LARGE, name, size, UINT32_MAX, nullptr);
      break;
    }

    if (!rmd_zip32_fits(w->offset + n, w->directory_size + 46 + name.length)) {
      status = RMD_FAIL(e, RMD_ERR_ARCHIVE_TOO_LARGE, nullptr);
      break;
    }

    crc = rmd_crc32(crc, (rmd_bytes){w->chunk, n});
    status = append(w, w->chunk, n, e);
  }

cleanup:
  rmd_clear_stream_error();

  if (fclose(source) && status == RMD_OK)
    status = rmd_io_fail(e, rmd_stream_error(), "source close failed");

  if (status == RMD_OK)
    status = patch_sizes(w, r.offset, crc, (uint32_t)size, e);

  /* Once prepare has claimed the name, the header may be on disk. */
  if (status != RMD_OK) {
    if (r.entry.name.bytes) {
      free((void*)(uintptr_t)r.entry.name.bytes);
      w->finished = true;
    }

    return status;
  }

  r.entry.crc32 = crc;
  r.entry.compressed_size = (uint32_t)size;
  r.entry.uncompressed_size = (uint32_t)size;
  remember(w, r);
  return RMD_OK;
}

/* Writes the central directory and ends the archive. */
rmd_status rmd_writer_finish(rmd_writer* w, rmd_error* e) {
  if (!w) return RMD_FAIL(e, RMD_ERR_INVALID_ARGUMENT, nullptr);
  if (w->finished) return RMD_FAIL(e, RMD_ERR_ARCHIVE_FINISHED, nullptr);
  if (!w->count) return RMD_FAIL(e, RMD_ERR_EMPTY_ARCHIVE, nullptr);

  /* Every completed entry reserved its share of the central directory. */
  assert(w->offset + w->directory_size + 22 <= UINT32_MAX);
  w->finished = true;
  uint32_t offset = (uint32_t)w->offset;
  rmd_status status = RMD_OK;

  for (size_t i = 0; i < w->count; i++) {
    uint8_t header[46];
    central_header(header, &w->records[i]);
    status = append(w, header, sizeof header, e);

    if (status != RMD_OK) break;

    status = append(w, w->records[i].entry.name.bytes,
                    w->records[i].entry.name.length, e);

    if (status != RMD_OK) break;
  }

  if (status == RMD_OK) {
    uint8_t header[22];
    end_header(header, w->count, (uint32_t)w->directory_size, offset);
    status = append(w, header, sizeof header, e);
  }

  rmd_clear_stream_error();

  if (fclose(w->file) && status == RMD_OK)
    status = rmd_io_fail(e, rmd_stream_error(), "output close failed");

  w->file = nullptr;
  return status;
}

/* Closes the output file and frees the writer. Accepts null. */
void rmd_writer_close(rmd_writer* w) {
  if (!w) return;
  if (w->file) fclose(w->file);

  for (size_t i = 0; i < w->count; i++)
    free((void*)(uintptr_t)w->records[i].entry.name.bytes);

  free(w->records);
  free(w->chunk);
  rmd_names_free(w->names);
  free(w);
}
