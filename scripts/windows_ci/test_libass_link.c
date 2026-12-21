/* Windows CI link+run smoke test for libass (DirectWrite + GDI font providers).
 *
 * Formalizes the manual verification in
 * docs/agent/local/SPIKE5_LIBASS_WINDOWS_NOTES.md: initializes ASS_Library
 * and ASS_Renderer for real (not just a clean link) and prints a fixed
 * marker string so the calling CI step can assert on stdout content, not
 * just exit code.
 *
 * Built + linked by .github/workflows/windows-libass-smoke.yml against the
 * static libass.a + its bundled subproject archives (freetype/fribidi/
 * harfbuzz/libpng/zlib) produced by scripts/build_libass_windows.ps1.
 * Requires an explicit /MD at compile+link time -- see this file's workflow
 * and SPIKE5 notes for why (dynamic vs static CRT mismatch).
 */
#include <ass/ass.h>
#include <stdio.h>

int main(void) {
    ASS_Library* lib = ass_library_init();
    if (!lib) {
        fprintf(stderr, "ass_library_init failed\n");
        return 1;
    }

    ASS_Renderer* renderer = ass_renderer_init(lib);
    if (!renderer) {
        fprintf(stderr, "ass_renderer_init failed\n");
        ass_library_done(lib);
        return 1;
    }

    printf("libass link smoke test OK: lib=%p renderer=%p\n", (void*)lib, (void*)renderer);

    ass_renderer_done(renderer);
    ass_library_done(lib);
    return 0;
}
