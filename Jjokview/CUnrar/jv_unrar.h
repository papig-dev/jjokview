// Small C API over RARLAB's unrar.dll interface (ThirdParty/unrar/dll.hpp), importable from Swift.
// Implementation: jv_unrar.cpp, compiled into the static library target "unrar" together with ThirdParty/unrar.
//
// UnRAR license (ThirdParty/unrar/license.txt), paragraph 2, reproduced as the license requires:
//   UnRAR source code may be used in any software to handle RAR archives without limitations free of charge,
//   but cannot be used to develop RAR (WinRAR) compatible archiver and to re-create RAR compression algorithm,
//   which is proprietary. Distribution of modified UnRAR source code in separate form or as a part of other
//   software is permitted, provided that full text of this paragraph, starting from "UnRAR source code" words,
//   is included in license, or in documentation if license is not available, and in source code comments of
//   resulting package.
#ifndef JV_UNRAR_H
#define JV_UNRAR_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Result codes: the unrar ERAR_* values plus two of ours.
#define JV_RAR_OK                 0
#define JV_RAR_END_ARCHIVE       10
#define JV_RAR_NO_MEMORY         11
#define JV_RAR_BAD_DATA          12
#define JV_RAR_BAD_ARCHIVE       13
#define JV_RAR_UNKNOWN_FORMAT    14
#define JV_RAR_EOPEN             15
#define JV_RAR_EREAD             18
#define JV_RAR_UNKNOWN           21
#define JV_RAR_MISSING_PASSWORD  22
#define JV_RAR_BAD_PASSWORD      24
#define JV_RAR_LARGE_DICT        25
/// The next volume is missing, or is not one of the files we were allowed to read.
#define JV_RAR_MISSING_VOLUME   100
/// The entry is larger than the caller's limit (the data was not returned).
#define JV_RAR_TOO_LARGE        101

// Archive flags (ROADF_*).
#define JV_RAR_ARC_VOLUME       0x0001
#define JV_RAR_ARC_SOLID        0x0008
#define JV_RAR_ARC_ENCHEADERS   0x0080

// Entry flags (RHDF_*).
#define JV_RAR_ENTRY_SPLITBEFORE 0x01
#define JV_RAR_ENTRY_SPLITAFTER  0x02
#define JV_RAR_ENTRY_ENCRYPTED   0x04
#define JV_RAR_ENTRY_SOLID       0x10
#define JV_RAR_ENTRY_DIRECTORY   0x20

typedef struct jv_rar jv_rar;

typedef struct {
    /// Name bytes, valid until the next call on the handle. UTF-8 (NFC/NFD as stored), or the raw code page bytes
    /// of an old RAR 4.x name without a Unicode name when `nameIsRaw` is 1.
    const char *name;
    size_t nameLength;
    int nameIsRaw;
    uint64_t size;
    unsigned flags;
    /// Dictionary (window) size in KB. unrar allocates this much while extracting the entry.
    unsigned dictKB;
} jv_rar_entry;

/// Opens `volumes[0]`. Only the files in `volumes` may be read as further volumes (others are refused as missing),
/// so no data is ever returned from outside what the caller resolved (unrar may still open and read the header of a
/// neighbouring file before our callback refuses it; the sandbox limits what it can open). `password` (UTF-8) may be NULL.
/// `extract` 0 = list only (fast header scan), 1 = extraction. Returns NULL and sets `*error` on failure.
jv_rar *jv_rar_open(const char *const *volumes, size_t volumeCount, const char *password, int extract,
                    int *error, unsigned *archiveFlags);

/// Reads the next file header. JV_RAR_END_ARCHIVE at the end.
int jv_rar_read_header(jv_rar *rar, jv_rar_entry *entry);

/// Skips the current file (in a solid archive unrar still decompresses it, without returning data).
int jv_rar_skip(jv_rar *rar);

/// Decompresses the current file into memory. On success `*data` is malloc'd (free with jv_rar_free) and the
/// checksum was verified. Larger than `maxBytes`: JV_RAR_TOO_LARGE (the stream stays usable for the next file).
int jv_rar_extract(jv_rar *rar, uint64_t maxBytes, uint8_t **data, size_t *length);

void jv_rar_free(void *data);
void jv_rar_close(jv_rar *rar);

#ifdef __cplusplus
}
#endif

#endif
