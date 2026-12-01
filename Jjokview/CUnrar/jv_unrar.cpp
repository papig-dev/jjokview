// C wrapper over RARLAB's unrar.dll API for Jjokview. See jv_unrar.h (includes the UnRAR license paragraph).
//
// UnRAR source code may be used in any software to handle RAR archives without limitations free of charge, but
// cannot be used to develop RAR (WinRAR) compatible archiver and to re-create RAR compression algorithm, which is
// proprietary. Distribution of modified UnRAR source code in separate form or as a part of other software is
// permitted, provided that full text of this paragraph, starting from "UnRAR source code" words, is included in
// license, or in documentation if license is not available, and in source code comments of resulting package.
//
// Notes
// - unrar keeps its error state in a process-wide global (ErrHandler) and every dll call reports it. So every call
//   here takes one global lock and clears that state first; calls on different archives interleave safely but
//   never run at the same time.
// - Nothing is ever written to disk: data is taken in memory through UCM_PROCESSDATA with RAR_TEST.
// - Further volumes: unrar computes and opens the next volume name itself. We only let it continue onto files the
//   caller listed (compared by device + inode, so Unicode normalization of the path does not matter).

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Weverything"   // unrar headers (third-party)
#include "rar.hpp"
#pragma clang diagnostic pop
#include "jv_unrar.h"

#include <sys/stat.h>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <new>
#include <string>
#include <utility>
#include <vector>

namespace {

std::mutex &globalLock() {
    static std::mutex m;
    return m;
}

std::wstring utf8ToWide(const char *s) {
    std::wstring out;
    const unsigned char *p = (const unsigned char *)s;
    while (*p) {
        uint32_t c = *p++;
        int extra = 0;
        if (c >= 0xF0 && c < 0xF8) { c &= 0x07; extra = 3; }
        else if (c >= 0xE0) { c &= 0x0F; extra = 2; }
        else if (c >= 0xC0) { c &= 0x1F; extra = 1; }
        else if (c >= 0x80) { out.push_back(0xFFFD); continue; }
        bool ok = true;
        for (int i = 0; i < extra; i++) {
            if ((*p & 0xC0) != 0x80) { ok = false; break; }
            c = (c << 6) | (*p++ & 0x3F);
        }
        if (!ok || c > 0x10FFFF || (c >= 0xD800 && c <= 0xDFFF)) c = 0xFFFD;
        out.push_back((wchar_t)c);
    }
    return out;
}

void appendUTF8(std::string &out, uint32_t c) {
    if (c > 0x10FFFF || (c >= 0xD800 && c <= 0xDFFF)) c = 0xFFFD;
    if (c < 0x80) out.push_back((char)c);
    else if (c < 0x800) { out.push_back((char)(0xC0 | c >> 6)); out.push_back((char)(0x80 | (c & 0x3F))); }
    else if (c < 0x10000) {
        out.push_back((char)(0xE0 | c >> 12)); out.push_back((char)(0x80 | (c >> 6 & 0x3F)));
        out.push_back((char)(0x80 | (c & 0x3F)));
    } else {
        out.push_back((char)(0xF0 | c >> 18)); out.push_back((char)(0x80 | (c >> 12 & 0x3F)));
        out.push_back((char)(0x80 | (c >> 6 & 0x3F))); out.push_back((char)(0x80 | (c & 0x3F)));
    }
}

std::string wideToUTF8(const wchar_t *w) {
    std::string out;
    for (; *w; w++) appendUTF8(out, (uint32_t)*w);
    return out;
}

} // namespace

struct jv_rar {
    HANDLE handle = nullptr;
    std::vector<std::pair<dev_t, ino_t>> allowed;
    std::wstring password;
    bool missingVolume = false;
    bool solid = false;

    // Extraction sink (only during jv_rar_extract).
    bool collecting = false;
    uint8_t *buffer = nullptr;
    size_t length = 0, capacity = 0;
    uint64_t limit = 0;
    bool overflow = false;
    bool outOfMemory = false;

    RARHeaderDataEx header;
    std::vector<wchar_t> nameBuffer = std::vector<wchar_t>(8192);
    std::string name;

    bool isAllowed(const char *path) const {
        struct stat st;
        if (stat(path, &st) != 0) return false;
        for (const auto &a : allowed)
            if (a.first == st.st_dev && a.second == st.st_ino) return true;
        return false;
    }

    void resetSink() {
        free(buffer);
        buffer = nullptr;
        length = capacity = 0;
        collecting = overflow = outOfMemory = false;
    }

    ~jv_rar() {
        resetSink();
        // Do not leave the password in freed memory.
        if (!password.empty()) {
            volatile wchar_t *p = &password[0];
            for (size_t i = 0; i < password.size(); i++) p[i] = 0;
        }
    }
};

static int CALLBACK jvCallback(UINT msg, LPARAM userData, LPARAM p1, LPARAM p2) {
    jv_rar *r = (jv_rar *)userData;
    switch (msg) {
    case UCM_CHANGEVOLUMEW: {
        if (p2 == RAR_VOL_ASK) {          // unrar could not open the next volume
            r->missingVolume = true;
            return -1;
        }
        std::string path = wideToUTF8((const wchar_t *)p1);
        if (!r->isAllowed(path.c_str())) {
            r->missingVolume = true;
            return -1;
        }
        return 1;
    }
    case UCM_CHANGEVOLUME:                 // ANSI twin of the call above; it already decided
        return p2 == RAR_VOL_ASK ? -1 : 1;
    case UCM_NEEDPASSWORDW: {
        if (r->password.empty() || p2 <= 1) return -1;
        wchar_t *dst = (wchar_t *)p1;
        size_t n = std::min((size_t)p2 - 1, r->password.size());
        memcpy(dst, r->password.data(), n * sizeof(wchar_t));
        dst[n] = 0;
        return 1;
    }
    case UCM_NEEDPASSWORD:
        return -1;
    case UCM_PROCESSDATA: {
        // Solid streams must keep decoding to reach later entries. A non-solid entry that went over the cap is
        // aborted at once, so a crafted header size cannot make unrar inflate gigabytes for nothing.
        if (r->overflow || r->outOfMemory) return r->solid ? 1 : -1;
        if (!r->collecting) return 1;
        size_t n = (size_t)p2;
        if ((uint64_t)r->length + n > r->limit) {
            r->overflow = true;
            free(r->buffer); r->buffer = nullptr; r->length = r->capacity = 0;
            return r->solid ? 1 : -1;
        }
        if (r->length + n > r->capacity) {
            size_t cap = std::max(r->capacity * 2, r->length + n);
            if ((uint64_t)cap > r->limit) cap = (size_t)r->limit;
            uint8_t *b = (uint8_t *)realloc(r->buffer, cap);
            if (!b) {
                r->outOfMemory = true;
                free(r->buffer); r->buffer = nullptr; r->length = r->capacity = 0;
                return 1;
            }
            r->buffer = b;
            r->capacity = cap;
        }
        memcpy(r->buffer + r->length, (const void *)p1, n);
        r->length += n;
        return 1;
    }
    case UCM_LARGEDICT:
        return 0;   // refuse dictionaries over unrar's default limit (memory)
    default:
        return 0;
    }
}

static int finish(jv_rar *r, int code) {
    if (code != ERAR_SUCCESS && code != ERAR_END_ARCHIVE && r->missingVolume) return JV_RAR_MISSING_VOLUME;
    return code;
}

extern "C" {

jv_rar *jv_rar_open(const char *const *volumes, size_t volumeCount, const char *password, int extract,
                    int *error, unsigned *archiveFlags) {
    *error = JV_RAR_OK;
    *archiveFlags = 0;
    if (volumeCount == 0 || volumes == nullptr || volumes[0] == nullptr) { *error = JV_RAR_EOPEN; return nullptr; }
    jv_rar *r = new (std::nothrow) jv_rar();
    if (!r) { *error = JV_RAR_NO_MEMORY; return nullptr; }
    try {
        for (size_t i = 0; i < volumeCount; i++) {
            struct stat st;
            if (volumes[i] && stat(volumes[i], &st) == 0) r->allowed.push_back({st.st_dev, st.st_ino});
        }
        if (password) r->password = utf8ToWide(password);
        std::wstring name = utf8ToWide(volumes[0]);

        RAROpenArchiveDataEx d;
        memset(&d, 0, sizeof(d));
        d.ArcNameW = &name[0];
        d.OpenMode = extract ? RAR_OM_EXTRACT : RAR_OM_LIST;
        d.Callback = jvCallback;
        d.UserData = (LPARAM)r;

        std::lock_guard<std::mutex> lock(globalLock());
        ErrHandler.Clean();
        r->handle = RAROpenArchiveEx(&d);
        if (!r->handle) {
            *error = finish(r, d.OpenResult ? (int)d.OpenResult : JV_RAR_UNKNOWN);
            delete r;
            return nullptr;
        }
        *archiveFlags = d.Flags;
        r->solid = (d.Flags & ROADF_SOLID) != 0;
        return r;
    } catch (...) {
        *error = JV_RAR_NO_MEMORY;
        delete r;
        return nullptr;
    }
}

int jv_rar_read_header(jv_rar *r, jv_rar_entry *e) {
    try {
        memset(&r->header, 0, sizeof(r->header));
        r->header.FileNameEx = r->nameBuffer.data();
        r->header.FileNameExSize = (unsigned)r->nameBuffer.size();
        int code;
        {
            std::lock_guard<std::mutex> lock(globalLock());
            ErrHandler.Clean();
            code = RARReadHeaderEx(r->handle, &r->header);
        }
        if (code != ERAR_SUCCESS) return finish(r, code);

        r->nameBuffer.back() = 0;
        const wchar_t *w = r->nameBuffer[0] ? r->nameBuffer.data() : r->header.FileNameW;
        r->name.clear();
        // Old RAR 4.x name in a code page: unrar (with our patch in strfn.cpp) marks it with U+FFFE and maps
        // bytes 0x80-0xFF to U+E080-U+E0FF. Give the original bytes back so the app can detect CP949/Shift_JIS.
        e->nameIsRaw = w[0] == 0xFFFE;
        if (e->nameIsRaw) {
            for (const wchar_t *p = w + 1; *p; p++) {
                uint32_t c = (uint32_t)*p;
                if (c >= 0xE080 && c <= 0xE0FF) r->name.push_back((char)(c - 0xE000));
                else if (c < 0x80) r->name.push_back((char)c);
                else appendUTF8(r->name, c);
            }
        } else {
            r->name = wideToUTF8(w);
        }
        e->name = r->name.c_str();
        e->nameLength = r->name.size();
        e->size = (uint64_t)r->header.UnpSize | (uint64_t)r->header.UnpSizeHigh << 32;
        e->flags = r->header.Flags;
        e->dictKB = r->header.DictSize;
        return JV_RAR_OK;
    } catch (...) {
        return JV_RAR_NO_MEMORY;
    }
}

int jv_rar_skip(jv_rar *r) {
    try {
        std::lock_guard<std::mutex> lock(globalLock());
        ErrHandler.Clean();
        return finish(r, RARProcessFile(r->handle, RAR_SKIP, nullptr, nullptr));
    } catch (...) {
        return JV_RAR_NO_MEMORY;
    }
}

int jv_rar_extract(jv_rar *r, uint64_t maxBytes, uint8_t **data, size_t *length) {
    *data = nullptr;
    *length = 0;
    try {
        r->resetSink();
        // Comic archives use 4-256 MB dictionaries; unrar's own limit is 4 GB. A crafted header asking for more than
        // 1 GB would only make unrar allocate a huge window. Refuse this entry (listing goes on, other pages still open).
        if (r->header.DictSize > (1u << 20)) return JV_RAR_NO_MEMORY;   // DictSize is in KB
        r->collecting = true;
        r->limit = maxBytes;
        uint64_t expected = (uint64_t)r->header.UnpSize | (uint64_t)r->header.UnpSizeHigh << 32;
        if (expected > 0 && expected <= maxBytes && expected <= (64u << 20)) {
            r->buffer = (uint8_t *)malloc((size_t)expected);
            if (r->buffer) r->capacity = (size_t)expected;
        }
        int code;
        {
            std::lock_guard<std::mutex> lock(globalLock());
            ErrHandler.Clean();
            code = RARProcessFile(r->handle, RAR_TEST, nullptr, nullptr);
        }
        code = finish(r, code);
        // A non-solid entry over the cap is aborted from the callback (unrar then reports an error); say why.
        if (r->overflow && (code == ERAR_SUCCESS || !r->solid)) code = JV_RAR_TOO_LARGE;
        else if (r->outOfMemory && (code == ERAR_SUCCESS || !r->solid)) code = JV_RAR_NO_MEMORY;
        if (code == ERAR_SUCCESS) {
            *data = r->buffer ? r->buffer : (uint8_t *)malloc(1);
            *length = r->length;
            r->buffer = nullptr;
        }
        r->resetSink();
        return code;
    } catch (...) {
        r->resetSink();
        return JV_RAR_NO_MEMORY;
    }
}

void jv_rar_free(void *data) { free(data); }

void jv_rar_close(jv_rar *r) {
    if (!r) return;
    {
        std::lock_guard<std::mutex> lock(globalLock());
        ErrHandler.Clean();
        if (r->handle) RARCloseArchive(r->handle);
    }
    delete r;
}

} // extern "C"
