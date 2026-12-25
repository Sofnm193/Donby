// Full-kernel link smoke test for the Windows port.
//
// This forces every object file under Sources/DonbyKernelC to be compiled and
// linked into ONE binary together with donby_kernel_rs.lib (the Rust playback
// kernel, built with the default `full-kernel` feature) and all of its native
// dependencies (FFmpeg, libass, libbluray, libudfread).
//
// Unlike the existing per-slice Windows smoke tests:
//   - windows-kernel-rust-smoke.yml builds/tests KernelRust in isolation via
//     `--no-default-features`, never resolving the dk_shim_*/dk_plat_*/ass_*
//     externs it declares.
//   - windows-libass-smoke.yml link+runs libass completely standalone, never
//     touching DonbyKernelC.
//   - windows-disc-smoke.yml compiles (object-only, NO link) just the two
//     disc-port .c files.
//
// ...none of them has ever attempted a real, full link of the entire kernel.
// link.exe resolves every external symbol referenced by every .obj passed on
// its command line -- whether or not this program's main() ever calls the
// function that references it. That is what actually proves there is no
// missing platform branch or undefined dk_shim_*/dk_plat_*/ass_* symbol
// anywhere in the C shim, not just in the handful of functions called below.
//
// Also exercises dk_shim_cf_transform_utf8's real _WIN32 (LCMapStringEx)
// implementation end-to-end on a real Windows runner -- not just link
// resolution. It is declared with its own extern prototype here rather than
// included from dk_ffi_shim_internal.h, since it is an internal symbol not
// part of the public donby_kernel.h ABI this harness otherwise exercises.

#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "donby_kernel.h"

extern size_t dk_shim_cf_transform_utf8(
    const uint8_t* src_bytes,
    size_t src_len,
    int32_t mode,
    uint8_t* dst_buf,
    size_t dst_cap
);

static int check_subtitle_transform(void) {
    // U+570B (Traditional "guo"/country) <-> U+56FD (Simplified "guo"/country):
    // one of the oldest, least ambiguous Traditional/Simplified character
    // pairs, safe to hardcode as a smoke-test fixture.
    static const uint8_t traditional_guo[] = { 0xE5, 0x9C, 0x8B };
    static const uint8_t simplified_guo[]  = { 0xE5, 0x9B, 0xBD };
    uint8_t out[16];

    size_t n1 = dk_shim_cf_transform_utf8(traditional_guo, sizeof(traditional_guo), 1, out, sizeof(out));
    if (n1 != sizeof(simplified_guo) || memcmp(out, simplified_guo, n1) != 0) {
        fprintf(stderr, "Traditional->Simplified transform mismatch (mode=1): got %zu bytes\n", n1);
        return 1;
    }

    size_t n2 = dk_shim_cf_transform_utf8(simplified_guo, sizeof(simplified_guo), 2, out, sizeof(out));
    if (n2 != sizeof(traditional_guo) || memcmp(out, traditional_guo, n2) != 0) {
        fprintf(stderr, "Simplified->Traditional transform mismatch (mode=2): got %zu bytes\n", n2);
        return 1;
    }

    printf("subtitle Traditional<->Simplified transform OK (LCMapStringEx)\n");
    return 0;
}

int main(void) {
    dk_set_log_callback(NULL);

    DKPlayer* player = dk_player_create();
    if (!player) {
        fprintf(stderr, "dk_player_create() returned NULL\n");
        return 1;
    }
    dk_player_destroy(player);

    if (check_subtitle_transform() != 0) {
        return 1;
    }

    printf("full kernel link smoke test OK\n");
    return 0;
}
