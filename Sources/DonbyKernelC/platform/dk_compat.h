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
            snprintf(out, cap, "%s/%s", parent, ent->d_name);
            found = true;
            break;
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

#else // Windows

#include <windows.h>
#include <sys/stat.h>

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
    _snwprintf(wsearch, 2048, L"%ls\\%ls", wparent, wpattern);
    WIN32_FIND_DATAW fd;
    HANDLE h = FindFirstFileW(wsearch, &fd);
    if (h == INVALID_HANDLE_VALUE) return false;
    FindClose(h);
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
    _snwprintf(wsearch, 1040, L"%ls\\*", wpath);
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

#endif // defined(__APPLE__)

#endif // DK_COMPAT_H
