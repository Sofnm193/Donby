// dk_compat.h -- C runtime compatibility shim layer (ADR-008 section 4.7).
//
// Provides a tiny set of platform-neutral primitives used by the shared
// DonbyKernelC sources (disc/VOB scanning, thumbnail LUT init, heap trim).
// On Apple these map directly onto the existing POSIX calls with zero
// behavior change (today's call sites keep calling pthread_mutex_lock,
// strcasecmp, opendir/readdir, stat, and malloc_zone_pressure_relief
// directly; this header does not yet replace those call sites -- that is
// a separate, later change). On Windows these are real implementations
// backed by SRWLOCK / InitOnceExecuteOnce / FindFirstFileW / _wstat64,
// written now so the next extraction steps (frame handles, hw decode
// backend, audio) have a compat layer to build on, but NOT wired into
// any build target yet -- same scaffolding-only status as
// KernelRust/src/platform/windows.rs.
//
// Per AGENTS.md / ADR-008: all __APPLE__ / _WIN32 branching for these
// concerns must stay confined to this file (and platform/apple/,
// platform/windows/ once those gain implementation files); shared .c
// files must not grow their own #ifdef __APPLE__ / #ifdef _WIN32.

#ifndef DK_COMPAT_H
#define DK_COMPAT_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#if defined(__APPLE__)

#include <dirent.h>
#include <pthread.h>
#include <strings.h>
#include <sys/stat.h>
#include <malloc/malloc.h>
#include <fcntl.h>
#include <unistd.h>

typedef pthread_mutex_t dk_plat_mutex_t;
#define DK_PLAT_MUTEX_INIT PTHREAD_MUTEX_INITIALIZER
static inline void dk_plat_mutex_init(dk_plat_mutex_t* m) { pthread_mutex_init(m, NULL); }
static inline void dk_plat_mutex_lock(dk_plat_mutex_t* m) { pthread_mutex_lock(m); }
static inline void dk_plat_mutex_unlock(dk_plat_mutex_t* m) { pthread_mutex_unlock(m); }
static inline void dk_plat_mutex_destroy(dk_plat_mutex_t* m) { pthread_mutex_destroy(m); }

typedef pthread_once_t dk_plat_once_t;
#define DK_PLAT_ONCE_INIT PTHREAD_ONCE_INIT
static inline void dk_plat_once(dk_plat_once_t* once, void (*fn)(void)) { pthread_once(once, fn); }

#define dk_plat_strcasecmp strcasecmp
#define dk_plat_strncasecmp strncasecmp

// Case-insensitive direct-child lookup: matches the existing
// dk_ffi_disc.c:96-110 dk_disc_find_child_dir_ci loop (opendir/readdir,
// case-insensitive strcasecmp against target_name, first match wins).
// Call sites are not switched over yet; this is the extraction target.
static inline bool dk_plat_dir_find_ci(const char* parent, const char* target_name,
                                        char* out, size_t cap) {
    DIR* d = opendir(parent);
    if (!d) return false;
    struct dirent* ent;
    bool found = false;
    while ((ent = readdir(d)) != NULL) {
        if (strcasecmp(ent->d_name, target_name) == 0) {
            char candidate[1024];
            snprintf(candidate, sizeof(candidate), "%s/%s", parent, ent->d_name);
            // Matches dk_ffi_disc.c's dk_disc_find_child_dir_ci: a case-insensitive
            // name match alone is not enough -- a regular file named e.g. "BDMV"
            // must not be accepted as the directory match.
            struct stat st;
            if (stat(candidate, &st) == 0 && S_ISDIR(st.st_mode)) {
                snprintf(out, cap, "%s", candidate);
                found = true;
                break;
            }
        }
    }
    closedir(d);
    return found;
}

// Generic directory iterator: matches the existing
// dk_ffi_disc_dvd.c:317-330 opendir/readdir-until-NULL loop used to scan
// every entry of VIDEO_TS for VTS_nn_p.VOB names.
typedef struct { DIR* d; } dk_plat_dir_iter_t;
static inline bool dk_plat_dir_iter_open(dk_plat_dir_iter_t* it, const char* path) {
    it->d = opendir(path);
    return it->d != NULL;
}
// Returns the next entry name (borrowed, valid until the next call or
// close), or NULL at end of directory.
static inline const char* dk_plat_dir_iter_next(dk_plat_dir_iter_t* it) {
    struct dirent* ent = readdir(it->d);
    return ent ? ent->d_name : NULL;
}
static inline void dk_plat_dir_iter_close(dk_plat_dir_iter_t* it) {
    if (it->d) { closedir(it->d); it->d = NULL; }
}

// Matches the existing dk_ffi_disc.c:95-96 `stat(path, &st) == 0 &&
// S_ISREG(st.st_mode)` check.
static inline bool dk_plat_is_regular_file(const char* path) {
    struct stat st;
    return path && stat(path, &st) == 0 && S_ISREG(st.st_mode);
}

// Matches the existing dk_ffi_shim.c:616 malloc_zone_pressure_relief(NULL, 0) call.
static inline void dk_plat_trim_heap(void) {
    malloc_zone_pressure_relief(NULL, 0);
}

// Directory-vs-regular-file check (matches the existing dk_ffi_disc.c
// dk_disc_dir_exists() S_ISDIR check) and a plain file-size query (matches
// the existing dk_ffi_disc_dvd.c first-pass VIDEO_TS scan, which only
// needs size + regular-file confirmation, not an open fd).
static inline bool dk_plat_is_dir(const char* path) {
    struct stat st;
    return path && stat(path, &st) == 0 && S_ISDIR(st.st_mode);
}
static inline int64_t dk_plat_file_size(const char* path) {
    struct stat st;
    if (!path || stat(path, &st) != 0 || !S_ISREG(st.st_mode)) return -1;
    return (int64_t)st.st_size;
}

// Read-only open/close/pread trio for direct VIDEO_TS VOB file access
// (DK_DISC_DVD_DIR; matches the existing dk_ffi_disc_dvd.c open/pread/close
// call sites).
static inline int dk_plat_open_ro(const char* path) {
    return open(path, O_RDONLY);
}
static inline void dk_plat_close(int fd) {
    if (fd >= 0) close(fd);
}
static inline int64_t dk_plat_pread(int fd, void* buf, size_t count, int64_t offset) {
    return (int64_t)pread(fd, buf, count, (off_t)offset);
}

// Platform default CA bundle path for options like FFmpeg's "ca_file",
// matching the existing dk_ffi_disc.c /etc/ssl/cert.pem lookup. NULL means
// "no platform-default bundle path" (caller skips setting the option).
static inline const char* dk_plat_default_ca_file(void) {
    return "/etc/ssl/cert.pem";
}

#include <time.h>

// Monotonic millisecond clock for latency measurement (matches the
// existing dk_ffi_shim.c clock_gettime(CLOCK_MONOTONIC, ...) call sites).
static inline double dk_plat_monotonic_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec / 1e6;
}

#else // Windows

#include <windows.h>
#include <sys/stat.h>
#include <io.h>
#include <fcntl.h>
#include <string.h>
#include <stdlib.h>
#include <wchar.h>

// libudfread's installed public header (udfread.h) declares some of its
// API using ssize_t, which MSVC does not provide (POSIX/MinGW-only type).
// Must be defined before dk_ffi_disc_internal.h includes <udfread/udfread.h>.
#if defined(_MSC_VER) && !defined(_SSIZE_T_DEFINED)
#include <basetsd.h>
typedef SSIZE_T ssize_t;
#define _SSIZE_T_DEFINED
#endif

// MSVC's <limits.h> does not define PATH_MAX (POSIX/MinGW-only); the
// disc/DVD scanning code uses it for stack path buffers.
#ifndef PATH_MAX
#define PATH_MAX 4096
#endif

typedef SRWLOCK dk_plat_mutex_t;
#define DK_PLAT_MUTEX_INIT SRWLOCK_INIT
static inline void dk_plat_mutex_init(dk_plat_mutex_t* m) { InitializeSRWLock(m); }
static inline void dk_plat_mutex_lock(dk_plat_mutex_t* m) { AcquireSRWLockExclusive(m); }
static inline void dk_plat_mutex_unlock(dk_plat_mutex_t* m) { ReleaseSRWLockExclusive(m); }
// SRWLOCK has no destroy step; no-op kept so call sites stay symmetric
// with the Apple pthread_mutex_destroy() call.
static inline void dk_plat_mutex_destroy(dk_plat_mutex_t* m) { (void)m; }

typedef INIT_ONCE dk_plat_once_t;
#define DK_PLAT_ONCE_INIT INIT_ONCE_STATIC_INIT
static BOOL CALLBACK dk_plat_once_trampoline_(PINIT_ONCE once, PVOID param, PVOID* ctx) {
    (void)once; (void)ctx;
    ((void (*)(void))param)();
    return TRUE;
}
static inline void dk_plat_once(dk_plat_once_t* once, void (*fn)(void)) {
    InitOnceExecuteOnce(once, dk_plat_once_trampoline_, (PVOID)(void*)fn, NULL);
}

#define dk_plat_strcasecmp _stricmp
#define dk_plat_strncasecmp _strnicmp

// UTF-8 path -> UTF-16, caller-owned buffer via local MAX_PATH-ish stack
// buffer; paths longer than that are not expected for disc/VIDEO_TS use.
static inline int dk_plat_utf8_to_wide_(const char* src, wchar_t* dst, int dst_cap) {
    return MultiByteToWideChar(CP_UTF8, 0, src, -1, dst, dst_cap);
}
static inline int dk_plat_wide_to_utf8_(const wchar_t* src, char* dst, int dst_cap) {
    return WideCharToMultiByte(CP_UTF8, 0, src, -1, dst, dst_cap, NULL, NULL);
}

// Case-insensitive direct-child lookup -- NTFS/FAT path comparisons are
// already case-insensitive, so a plain FindFirstFileW with the target
// name as pattern resolves case-insensitively on its own.
static inline bool dk_plat_dir_find_ci(const char* parent, const char* target_name,
                                        char* out, size_t cap) {
    wchar_t wparent[1024], wpattern[1024];
    if (!dk_plat_utf8_to_wide_(parent, wparent, 1024)) return false;
    if (!dk_plat_utf8_to_wide_(target_name, wpattern, 1024)) return false;
    wchar_t wsearch[2048];
    if (_snwprintf_s(wsearch, 2048, _TRUNCATE, L"%ls\\%ls", wparent, wpattern) < 0) return false;
    WIN32_FIND_DATAW fd;
    HANDLE h = FindFirstFileW(wsearch, &fd);
    if (h == INVALID_HANDLE_VALUE) return false;
    FindClose(h);
    // Matches dk_ffi_disc.c's dk_disc_find_child_dir_ci: reject a case-insensitive
    // name match that is not actually a directory (e.g. a regular file named "BDMV").
    if (!(fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)) return false;
    char matched[512];
    if (!dk_plat_wide_to_utf8_(fd.cFileName, matched, sizeof(matched))) return false;
    snprintf(out, cap, "%s/%s", parent, matched);
    return true;
}

typedef struct {
    HANDLE h;
    WIN32_FIND_DATAW fd;
    bool has_current;
    char name_utf8[512];
} dk_plat_dir_iter_t;
static inline bool dk_plat_dir_iter_open(dk_plat_dir_iter_t* it, const char* path) {
    wchar_t wpath[1024];
    if (!dk_plat_utf8_to_wide_(path, wpath, 1024)) return false;
    wchar_t wsearch[1040];
    if (_snwprintf_s(wsearch, 1040, _TRUNCATE, L"%ls\\*", wpath) < 0) return false;
    it->h = FindFirstFileW(wsearch, &it->fd);
    it->has_current = (it->h != INVALID_HANDLE_VALUE);
    return it->has_current;
}
static inline const char* dk_plat_dir_iter_next(dk_plat_dir_iter_t* it) {
    while (it->has_current) {
        bool ok = dk_plat_wide_to_utf8_(it->fd.cFileName, it->name_utf8, sizeof(it->name_utf8)) != 0;
        const wchar_t* n = it->fd.cFileName;
        bool is_dot = (n[0] == L'.' && (n[1] == 0 || (n[1] == L'.' && n[2] == 0)));
        it->has_current = FindNextFileW(it->h, &it->fd) != 0;
        if (ok && !is_dot) return it->name_utf8;
        if (!ok) continue;
    }
    return NULL;
}
static inline void dk_plat_dir_iter_close(dk_plat_dir_iter_t* it) {
    if (it->h && it->h != INVALID_HANDLE_VALUE) { FindClose(it->h); it->h = NULL; }
}

static inline bool dk_plat_is_regular_file(const char* path) {
    wchar_t wpath[1024];
    if (!dk_plat_utf8_to_wide_(path, wpath, 1024)) return false;
    struct _stat64 st;
    return _wstat64(wpath, &st) == 0 && (st.st_mode & _S_IFREG);
}

// No direct Windows equivalent of malloc_zone_pressure_relief; releasing
// decommitted pages back to the OS from the default process heap is the
// closest analog and is safe to call opportunistically.
static inline void dk_plat_trim_heap(void) {
    HeapCompact(GetProcessHeap(), 0);
}

// Directory-vs-regular-file check and plain file-size query, mirroring
// the Apple dk_plat_is_dir / dk_plat_file_size above.
static inline bool dk_plat_is_dir(const char* path) {
    wchar_t wpath[1024];
    if (!dk_plat_utf8_to_wide_(path, wpath, 1024)) return false;
    struct _stat64 st;
    return _wstat64(wpath, &st) == 0 && (st.st_mode & _S_IFDIR);
}
static inline int64_t dk_plat_file_size(const char* path) {
    wchar_t wpath[1024];
    if (!dk_plat_utf8_to_wide_(path, wpath, 1024)) return -1;
    struct _stat64 st;
    if (_wstat64(wpath, &st) != 0 || !(st.st_mode & _S_IFREG)) return -1;
    return (int64_t)st.st_size;
}

// Read-only open/close/pread trio, mirroring the Apple
// dk_plat_open_ro / dk_plat_close / dk_plat_pread above. pread is
// implemented via ReadFile+OVERLAPPED (does not disturb the file's
// current position, same contract as POSIX pread), same approach
// libudfread's own bundled Windows pread() shim uses.
static inline int dk_plat_open_ro(const char* path) {
    wchar_t wpath[1024];
    if (!dk_plat_utf8_to_wide_(path, wpath, 1024)) return -1;
    return _wopen(wpath, _O_RDONLY | _O_BINARY);
}
static inline void dk_plat_close(int fd) {
    if (fd >= 0) _close(fd);
}
static inline int64_t dk_plat_pread(int fd, void* buf, size_t count, int64_t offset) {
    HANDLE h = (HANDLE)_get_osfhandle(fd);
    if (h == INVALID_HANDLE_VALUE) return -1;
    OVERLAPPED ov;
    memset(&ov, 0, sizeof(ov));
    ov.Offset = (DWORD)(offset & 0xFFFFFFFFu);
    ov.OffsetHigh = (DWORD)((uint64_t)offset >> 32);
    DWORD got = 0;
    if (!ReadFile(h, buf, (DWORD)count, &got, &ov)) {
        return (GetLastError() == ERROR_HANDLE_EOF) ? 0 : -1;
    }
    return (int64_t)got;
}

// No platform-default CA bundle path on Windows; Schannel/WinHTTP consult
// the system certificate store instead. NULL tells callers to skip setting
// an explicit "ca_file" option.
static inline const char* dk_plat_default_ca_file(void) {
    return NULL;
}

// Monotonic millisecond clock -- QueryPerformanceCounter is the
// standard high-resolution monotonic clock on Windows (not affected by
// system time adjustments, unlike GetTickCount64).
static inline double dk_plat_monotonic_ms(void) {
    static LARGE_INTEGER freq;
    static bool freq_init = false;
    if (!freq_init) {
        QueryPerformanceFrequency(&freq);
        freq_init = true;
    }
    LARGE_INTEGER now;
    QueryPerformanceCounter(&now);
    return (double)now.QuadPart * 1000.0 / (double)freq.QuadPart;
}

#endif // defined(__APPLE__)

#endif // DK_COMPAT_H
