/* Copyright 2026 ALTESSA SOLUTIONS INC.
 * Use of this source code is governed by an MIT-style license that can be
 * found in the LICENSE file. */

#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#define _FILE_OFFSET_BITS 64
#endif
#include <inttypes.h>

#include "rmd_internal.h"

/* Message for a failed file mapping. */
static const char map_message[] = "cannot map archive file";
/* Message for a failure to identify the source or output file. */
static const char identity_message[] = "cannot identify source or output file";

/* Reports an I/O failure with the OS code and its text appended to the message.
 */
rmd_status rmd_io_fail(rmd_error* e, uint32_t os_code, const char* message) {
  rmd_fail(e, RMD_ERR_IO, (rmd_str){0}, os_code, 0, message);

  if (e && os_code) {
    size_t used = strlen(e->message);
#ifdef _WIN32
    snprintf(e->message + used, sizeof e->message - used,
             " (Win32 error %" PRIu32 ")", os_code);
#else
    char buffer[sizeof e->message] = {0};
    /* glibc's GNU interface can return a string outside the caller's buffer. */
#if defined(__GLIBC__) && defined(_GNU_SOURCE)
    const char* detail = strerror_r((int)os_code, buffer, sizeof buffer);
#else
    const char* detail =
        strerror_r((int)os_code, buffer, sizeof buffer) == 0 ? buffer : "";
#endif
    if (*detail)
      snprintf(e->message + used, sizeof e->message - used,
               " (errno %" PRIu32 ": %s)", os_code, detail);
    else
      snprintf(e->message + used, sizeof e->message - used,
               " (errno %" PRIu32 ")", os_code);
#endif
  }

  return RMD_ERR_IO;
}

/* Reports a failed open as out of memory or as an I/O error. */
static rmd_status open_error(rmd_error* e, const char* message) {
  if (errno == ENOMEM) return RMD_FAIL(e, RMD_ERR_OUT_OF_MEMORY, message);

  return rmd_io_fail(e, rmd_stream_error(), message);
}

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <io.h>
#include <share.h>
#include <wchar.h>
#include <windows.h>

/* Converts a UTF-8 path to a newly allocated wide string for the Win32
 * wide-char APIs, distinguishing invalid input from allocation failure. */
static rmd_status wide_path(const char* path, wchar_t** out, rmd_error* e,
                            const char* message) {
  int n =
      MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, nullptr, 0);

  if (!n) return rmd_io_fail(e, GetLastError(), message);

  wchar_t* p = rmd_calloc((size_t)n, sizeof *p);

  if (!p) return RMD_FAIL(e, RMD_ERR_OUT_OF_MEMORY, message);

  if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, p, n)) {
    DWORD code = GetLastError();
    free(p);
    return rmd_io_fail(e, code, message);
  }

  *out = p;
  return RMD_OK;
}

/* Windows: opens path, given as UTF-8, for binary reading or truncating
 * writing. */
rmd_status rmd_fopen(const char* path, bool write, FILE** out, rmd_error* e) {
  const char* message =
      write ? "cannot open output file" : "cannot open source file";
  wchar_t* p;
  rmd_status status = wide_path(path, &p, e, message);

  if (status != RMD_OK) return status;

  rmd_clear_stream_error();
  FILE* f = _wfsopen(p, write ? L"wbN" : L"rbN", _SH_DENYNO);

  if (!f) status = open_error(e, message);

  free(p);

  if (status == RMD_OK) *out = f;

  return status;
}

/* Windows: finds the disk file handle behind a stream, or null for other kinds
 * of file. */
static rmd_status disk_handle(FILE* stream, HANDLE* disk, rmd_error* e) {
  rmd_clear_stream_error();
  int fd = _fileno(stream);

  if (fd < 0) return rmd_io_fail(e, rmd_stream_error(), identity_message);

  rmd_clear_stream_error();
  HANDLE handle = (HANDLE)_get_osfhandle(fd);

  if (handle == INVALID_HANDLE_VALUE)
    return rmd_io_fail(e, rmd_stream_error(), identity_message);

  SetLastError(NO_ERROR);
  DWORD type = GetFileType(handle);

  if (type == FILE_TYPE_UNKNOWN) {
    DWORD code = GetLastError();

    if (code != NO_ERROR) return rmd_io_fail(e, code, identity_message);
  }

  *disk = type == FILE_TYPE_DISK ? handle : nullptr;
  return RMD_OK;
}

/* Windows: reads the identity of an open file; legacy is set when only the
 * older form is available. */
static rmd_status file_id(HANDLE file, FILE_ID_INFO* id, bool* legacy,
                          rmd_error* e) {
  *legacy = false;
  if (GetFileInformationByHandleEx(file, FileIdInfo, id, sizeof *id))
    return RMD_OK;

  DWORD error = GetLastError();

  if (error != ERROR_INVALID_PARAMETER && error != ERROR_NOT_SUPPORTED &&
      error != ERROR_INVALID_FUNCTION)
    return rmd_io_fail(e, error, identity_message);

  BY_HANDLE_FILE_INFORMATION info;

  if (!GetFileInformationByHandle(file, &info))
    return rmd_io_fail(e, GetLastError(), identity_message);

  *legacy = true;
  *id = (FILE_ID_INFO){.VolumeSerialNumber = info.dwVolumeSerialNumber};
  uint64_t index = (uint64_t)info.nFileIndexHigh << 32 | info.nFileIndexLow;
  memcpy(id->FileId.Identifier, &index, sizeof index);
  return RMD_OK;
}

/* Windows: rejects a source that is the writer's own output file. */
rmd_status rmd_check_source(FILE* source, FILE* output, rmd_error* e) {
  HANDLE a, b;

  if (disk_handle(source, &a, e) != RMD_OK ||
      disk_handle(output, &b, e) != RMD_OK)
    return RMD_ERR_IO;
  if (!a || !b) return RMD_OK;

  FILE_ID_INFO x, y;
  bool legacy_x, legacy_y;

  if (file_id(a, &x, &legacy_x, e) != RMD_OK ||
      file_id(b, &y, &legacy_y, e) != RMD_OK)
    return RMD_ERR_IO;

  /* Only nonzero IDs from the same scheme and volume establish identity. */
  const FILE_ID_128 missing = {0};

  if (legacy_x == legacy_y && x.VolumeSerialNumber == y.VolumeSerialNumber &&
      memcmp(&x.FileId, &missing, sizeof missing) != 0 &&
      memcmp(&x.FileId, &y.FileId, sizeof x.FileId) == 0)
    return RMD_FAIL(e, RMD_ERR_INVALID_ARGUMENT, "source is the output file");

  return RMD_OK;
}

/* Windows: seeks to an absolute position in the file. */
int rmd_seek(FILE* f, uint64_t position) {
  rmd_clear_stream_error();
  return _fseeki64(f, (int64_t)position, SEEK_SET);
}

/* Windows: releases a view returned by the mapping call. */
void rmd_unmap(rmd_bytes data) {
  if (data.size) UnmapViewOfFile(data.bytes);
}

/* Memory-maps path read-only into *out (empty if the file is zero bytes);
 * fails for anything that is not a regular, readable file. */
static rmd_status map_file(const char* path, rmd_bytes* out, rmd_error* e) {
  wchar_t* p;
  rmd_status status = wide_path(path, &p, e, map_message);

  if (status != RMD_OK) return status;

  HANDLE file = CreateFileW(p, GENERIC_READ, FILE_SHARE_READ, nullptr,
                            OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);

  if (file == INVALID_HANDLE_VALUE)
    status = rmd_io_fail(e, GetLastError(), map_message);

  free(p);

  if (status != RMD_OK) return status;

  LARGE_INTEGER n;

  if (!GetFileSizeEx(file, &n))
    status = rmd_io_fail(e, GetLastError(), map_message);
  else if (n.QuadPart < 0 || (uint64_t)n.QuadPart > SIZE_MAX)
    status = rmd_io_fail(e, 0, map_message);

  if (status != RMD_OK) {
    CloseHandle(file);
    return status;
  }

  if (!n.QuadPart) {
    CloseHandle(file);
    *out = (rmd_bytes){0};
    return RMD_OK;
  }

  HANDLE mapping =
      CreateFileMappingW(file, nullptr, PAGE_READONLY, 0, 0, nullptr);

  if (!mapping) status = rmd_io_fail(e, GetLastError(), map_message);

  CloseHandle(file);

  if (status != RMD_OK) return status;

  const uint8_t* data = MapViewOfFile(mapping, FILE_MAP_READ, 0, 0, 0);

  if (!data) status = rmd_io_fail(e, GetLastError(), map_message);

  CloseHandle(mapping);

  if (status != RMD_OK) return status;

  *out = (rmd_bytes){data, (size_t)n.QuadPart};
  return RMD_OK;
}
#else
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

/* POSIX: opens path for binary reading or truncating writing. */
rmd_status rmd_fopen(const char* path, bool write, FILE** out, rmd_error* e) {
  const char* message =
      write ? "cannot open output file" : "cannot open source file";
  int flags = write ? O_WRONLY | O_CREAT | O_TRUNC : O_RDONLY;
  int fd = open(path, flags | O_CLOEXEC, 0666);

  if (fd < 0) return open_error(e, message);

  FILE* f = fdopen(fd, write ? "wb" : "rb");

  if (!f) {
    rmd_status status = open_error(e, message);
    close(fd);
    return status;
  }

  *out = f;
  return RMD_OK;
}

/* POSIX: rejects a source that is the writer's own output file. */
rmd_status rmd_check_source(FILE* source, FILE* output, rmd_error* e) {
  struct stat a, b;
  int src = fileno(source);

  if (src < 0 || fstat(src, &a))
    return rmd_io_fail(e, rmd_stream_error(), identity_message);

  int dst = fileno(output);

  if (dst < 0 || fstat(dst, &b))
    return rmd_io_fail(e, rmd_stream_error(), identity_message);

  if (S_ISREG(a.st_mode) && a.st_dev == b.st_dev && a.st_ino == b.st_ino)
    return RMD_FAIL(e, RMD_ERR_INVALID_ARGUMENT, "source is the output file");

  return RMD_OK;
}

/* POSIX: seeks to an absolute position in the file. */
int rmd_seek(FILE* f, uint64_t position) {
  return fseeko(f, (off_t)position, SEEK_SET);
}

/* POSIX: releases a mapping returned by the mapping call. */
void rmd_unmap(rmd_bytes data) {
  if (data.size) munmap((void*)(uintptr_t)data.bytes, data.size);
}

/* Memory-maps path read-only into *out (empty if the file is zero bytes);
 * fails for anything that is not a regular, readable file. */
static rmd_status map_file(const char* path, rmd_bytes* out, rmd_error* e) {
  /* A FIFO must reach fstat even when it has no writer. */
  int fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);

  if (fd < 0) return open_error(e, map_message);

  struct stat st;
  rmd_status status = RMD_OK;

  if (fstat(fd, &st))
    status = rmd_io_fail(e, rmd_stream_error(), map_message);
  else if (!S_ISREG(st.st_mode) || st.st_size < 0 ||
           (uint64_t)st.st_size > SIZE_MAX)
    status = rmd_io_fail(e, 0, map_message);

  if (status != RMD_OK) {
    close(fd);
    return status;
  }

  size_t n = (size_t)st.st_size;

  if (!n) {
    close(fd);
    *out = (rmd_bytes){0};
    return RMD_OK;
  }

  void* p = mmap(nullptr, n, PROT_READ, MAP_PRIVATE, fd, 0);

  if (p == MAP_FAILED) status = rmd_io_fail(e, rmd_stream_error(), map_message);

  close(fd);

  if (status != RMD_OK) return status;

  *out = (rmd_bytes){p, n};
  return RMD_OK;
}
#endif

/* Opens the archive at path by mapping the file, then reads it as
 * rmd_reader_open does. */
rmd_status rmd_reader_open_file(const char* path, const rmd_limits* limits,
                                rmd_reader** out, rmd_error* e) {
  if (!path || !out) return RMD_FAIL(e, RMD_ERR_INVALID_ARGUMENT, nullptr);

  rmd_bytes data = {0};
  rmd_status status = map_file(path, &data, e);

  if (status != RMD_OK) return status;

  rmd_reader* r = nullptr;
  status = rmd_reader_open(data, limits, &r, e);

  if (status != RMD_OK) {
    rmd_unmap(data);
    return status;
  }

  r->mapped = true;
  *out = r;
  return RMD_OK;
}
