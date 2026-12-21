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

#include <stdio.h>
#include "donby_kernel.h"

int main(void) {
    dk_set_log_callback(NULL);

    DKPlayer* player = dk_player_create();
    if (!player) {
        fprintf(stderr, "dk_player_create() returned NULL\n");
        return 1;
    }
    dk_player_destroy(player);

    printf("full kernel link smoke test OK\n");
    return 0;
}
