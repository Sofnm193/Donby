//! Windows-only, test-only link stubs for the FFmpeg/libass/PAL C shim.
//!
//! `KernelRust` is a `staticlib`/`rlib` with no `build.rs`/`#[link]`: the 98
//! `dk_shim_*` / `dk_plat_*` / `ass_*` symbols declared in `ffi.rs` are
//! normally resolved only when the final macOS binary links
//! `Sources/DonbyKernelC`, FFmpeg, and libass via the Swift/CMake build.
//! `cargo test` on macOS/Linux still links and passes because those
//! linkers dead-strip the unreachable FFI references in the test binary;
//! MSVC's `link.exe` does not, and fails with `LNK2019`/`LNK2001`.
//!
//! This module exists ONLY to let `cargo test --target *-pc-windows-msvc`
//! link and run the pure-Rust unit tests on Windows. Every stub here is a
//! safe no-op or an "unimplemented/failure" return -- never real audio,
//! video, subtitle, or demux behavior -- and the whole module is compiled
//! only for `cfg(all(test, windows))`, so it can never affect a real
//! (non-test) Windows build or any macOS/Linux build.
//!
//! Tracking: github.com/DonJone/Donby issue #10 (closed as not-planned
//! upstream; this is the fork-local fix option 1 DonJone suggested there).
#![cfg(all(test, windows))]
#![allow(unused_variables)]

use crate::abi::{NativeImageRef, NativeFrameRef, DKChapterInfo, DKGpuColorUniforms};
use crate::ffi::{
    DKShimAqCallbackFn, DKShimStreamMeta, DKShimSubBitmapBeginCb, DKShimSubBitmapEndCb,
    DKShimSubBitmapRectCb, DKShimSubTextCb,
};
use std::ffi::{c_char, c_int, c_longlong, c_void};

// --- dk_shim_* : error codes / strings -------------------------------------
#[no_mangle]
pub extern "C" fn dk_shim_install_ffmpeg_log_bridge() {}
#[no_mangle]
pub extern "C" fn dk_shim_averror_eof() -> c_int { -1 }
#[no_mangle]
pub extern "C" fn dk_shim_averror_exit() -> c_int { -1 }
#[no_mangle]
pub extern "C" fn dk_shim_averror_eio() -> c_int { -1 }
#[no_mangle]
pub extern "C" fn dk_shim_averror_enosys() -> c_int { -1 }
#[no_mangle]
pub extern "C" fn dk_shim_is_eof(_err: c_int) -> bool { false }
#[no_mangle]
pub extern "C" fn dk_shim_is_eagain(_err: c_int) -> bool { false }
#[no_mangle]
pub unsafe extern "C" fn dk_shim_strerror(_err: c_int, buf: *mut c_char, cap: usize) {
    if !buf.is_null() && cap > 0 {
        *buf = 0;
    }
}

// --- dk_shim_* : packet / frame lifecycle -----------------------------------
#[no_mangle]
pub extern "C" fn dk_shim_pkt_alloc() -> *mut c_void { std::ptr::null_mut() }
#[no_mangle]
pub extern "C" fn dk_shim_pkt_free(_pkt: *mut *mut c_void) {}
#[no_mangle]
pub extern "C" fn dk_shim_pkt_clone(_pkt: *const c_void) -> *mut c_void { std::ptr::null_mut() }
#[no_mangle]
pub extern "C" fn dk_shim_pkt_unref(_pkt: *mut c_void) {}
#[no_mangle]
pub extern "C" fn dk_shim_pkt_move_alloc(_src_pkt: *mut c_void) -> *mut c_void { std::ptr::null_mut() }
#[no_mangle]
pub extern "C" fn dk_shim_pkt_stream_index(_pkt: *const c_void) -> i32 { -1 }
#[no_mangle]
pub extern "C" fn dk_shim_pkt_size(_pkt: *const c_void) -> i32 { 0 }
#[no_mangle]
pub extern "C" fn dk_shim_frame_alloc() -> *mut c_void { std::ptr::null_mut() }
#[no_mangle]
pub extern "C" fn dk_shim_frame_free(_frame: *mut *mut c_void) {}
#[no_mangle]
pub extern "C" fn dk_shim_frame_unref(_frame: *mut c_void) {}

// --- dk_shim_* : demux / format ---------------------------------------------
#[no_mangle]
pub unsafe extern "C" fn dk_shim_open_format(
    _url: *const c_char,
    _headers_crlf: *const c_char,
    _user_agent: *const c_char,
    _ca_file: *const c_char,
    _is_local_file: bool,
    _has_start_seek: bool,
    _is_mpeg_ts: bool,
    _use_custom_io: bool,
    _has_seek_cb: bool,
    _opaque: *mut c_void,
    _interrupt_cb: unsafe extern "C" fn(*mut c_void) -> c_int,
    _read_cb: unsafe extern "C" fn(*mut c_void, *mut u8, c_int) -> c_int,
    _seek_cb: unsafe extern "C" fn(*mut c_void, i64, c_int) -> i64,
    _out_fmt: *mut *mut c_void,
    _out_avio: *mut *mut c_void,
    _out_disc: *mut *mut c_void,
    _out_open_ms: *mut f64,
    _out_probe_ms: *mut f64,
    _out_err_buf: *mut c_char,
    _err_buf_cap: usize,
) -> c_int {
    -1
}
#[no_mangle]
pub extern "C" fn dk_shim_close_format(
    _fmt: *mut *mut c_void,
    _custom_avio: *mut *mut c_void,
    _disc: *mut *mut c_void,
) {
}
#[no_mangle]
pub extern "C" fn dk_shim_format_summary(
    _fmt: *const c_void,
    _disc: *const c_void,
    _out_nb_streams: *mut u32,
    _out_nb_chapters: *mut u32,
    _out_duration_sec: *mut f64,
    _out_bit_rate: *mut i64,
) {
}
#[no_mangle]
pub extern "C" fn dk_shim_get_stream_meta(
    _fmt: *const c_void,
    _idx: u32,
    _out: *mut DKShimStreamMeta,
) -> bool {
    false
}
#[no_mangle]
pub extern "C" fn dk_shim_get_chapter_info(
    _fmt: *const c_void,
    _disc: *const c_void,
    _idx: u32,
    _out: *mut DKChapterInfo,
) -> bool {
    false
}
#[no_mangle]
pub extern "C" fn dk_shim_clear_avio_error(_fmt: *mut c_void) {}
#[no_mangle]
pub extern "C" fn dk_shim_avio_bytes_read(_fmt: *const c_void) -> i64 { 0 }
#[no_mangle]
pub extern "C" fn dk_shim_avio_retry_reseek(_fmt: *mut c_void) {}
#[no_mangle]
pub extern "C" fn dk_shim_seek_format(
    _fmt: *mut c_void,
    _disc: *mut c_void,
    _target_sec: f64,
    _allow_fallback: bool,
) -> c_int {
    -1
}
#[no_mangle]
pub unsafe extern "C" fn dk_shim_read_frame(
    _fmt: *mut c_void,
    _disc: *const c_void,
    _pkt: *mut c_void,
    _out_stream_idx: *mut i32,
    _out_size: *mut i32,
    _out_corrupt: *mut bool,
    _out_pkt_sec: *mut f64,
    _out_has_pts: *mut bool,
    _out_data: *mut *const u8,
) -> c_int {
    -1
}
#[no_mangle]
pub extern "C" fn dk_shim_is_hevc_stream(_fmt: *const c_void, _stream_idx: i32) -> bool { false }

// --- dk_plat_* : hw decode ----------------------------------------------------
#[no_mangle]
pub extern "C" fn dk_plat_hw_fmt_ctx_create(
    _rust_opaque: *mut c_void,
    _is_vt_failed: unsafe extern "C" fn(*mut c_void) -> bool,
    _on_sw_format_selected: unsafe extern "C" fn(*mut c_void),
) -> *mut c_void {
    std::ptr::null_mut()
}
#[no_mangle]
pub extern "C" fn dk_plat_hw_fmt_ctx_release(_ptr: *mut *mut c_void) {}
#[no_mangle]
pub unsafe extern "C" fn dk_plat_hw_open_video_decoder(
    _fmt: *const c_void,
    _stream_idx: i32,
    _hw_decode: bool,
    _sw_threads: i32,
    _hw_fmt_ctx_opaque: *mut c_void,
    _out_codec_ctx: *mut *mut c_void,
    _out_hw_ctx: *mut *mut c_void,
    _out_is_hw: *mut bool,
    _out_dec_name: *mut c_char,
) -> c_int {
    -1
}
#[no_mangle]
pub extern "C" fn dk_shim_close_codec(_codec_ctx: *mut *mut c_void) {}
#[no_mangle]
pub extern "C" fn dk_plat_hw_dev_ctx_release(_hw_ctx: *mut *mut c_void) {}
#[no_mangle]
pub extern "C" fn dk_shim_send_packet(_codec_ctx: *mut c_void, _pkt: *const c_void) -> c_int { -1 }
#[no_mangle]
pub extern "C" fn dk_shim_receive_frame(_codec_ctx: *mut c_void, _frame: *mut c_void) -> c_int { -1 }
#[no_mangle]
pub extern "C" fn dk_shim_flush_codec(_codec_ctx: *mut c_void) {}
#[no_mangle]
pub extern "C" fn dk_shim_set_codec_skip_nonref(_codec_ctx: *mut c_void, _skip_nonref: bool) {}
#[no_mangle]
pub extern "C" fn dk_shim_reclaim_memory() {}

// --- dk_shim_* / dk_plat_* : video frame processing ---------------------------
#[no_mangle]
pub unsafe extern "C" fn dk_shim_process_video_frame(
    _frame: *const c_void,
    _fmt: *const c_void,
    _video_stream_idx: i32,
    _stream_dovi_profile: u8,
    _fallback_fps: f64,
    _prev_pts: f64,
    _drop_until_pts: f64,
    _out_dropped: *mut bool,
    _out_pts: *mut f64,
    _inout_sws: *mut *mut c_void,
    _inout_pool: *mut *mut c_void,
    _inout_pool_w: *mut i32,
    _inout_pool_h: *mut i32,
    _inout_pool_fmt: *mut u32,
    _out_color: *mut DKGpuColorUniforms,
    _out_is_hw: *mut bool,
    _out_is_hdr: *mut bool,
    _out_is_dovi: *mut bool,
    _out_cs_label: *mut c_char,
) -> NativeFrameRef {
    std::ptr::null_mut()
}
#[no_mangle]
pub extern "C" fn dk_plat_video_release_sw_resources(_sws: *mut *mut c_void, _pool: *mut *mut c_void) {}
#[no_mangle]
pub extern "C" fn dk_plat_frame_retain(_pb: NativeFrameRef) {}
#[no_mangle]
pub extern "C" fn dk_plat_frame_release(_pb: NativeFrameRef) {}
#[no_mangle]
pub extern "C" fn dk_shim_extract_thumbnail(_path: *const c_char, _target_sec: f64) -> NativeImageRef {
    std::ptr::null_mut()
}
#[no_mangle]
pub extern "C" fn dk_shim_thumbnailer_open_path(_path: *const c_char) -> *mut c_void {
    std::ptr::null_mut()
}
#[no_mangle]
pub extern "C" fn dk_shim_thumbnailer_open_custom_io(
    _io_opaque: *mut c_void,
    _io_read: unsafe extern "C" fn(*mut c_void, *mut u8, i32) -> i32,
    _io_seek: unsafe extern "C" fn(*mut c_void, i64, i32) -> i64,
) -> *mut c_void {
    std::ptr::null_mut()
}
#[no_mangle]
pub extern "C" fn dk_shim_thumbnailer_extract(
    _raw_thumb: *mut c_void,
    _target_sec: f64,
    _max_width: i32,
    _max_pts_delta_sec: f64,
    _cache_miss_flag: *const bool,
) -> NativeImageRef {
    std::ptr::null_mut()
}
#[no_mangle]
pub extern "C" fn dk_shim_thumbnailer_has_index(_raw_thumb: *const c_void) -> bool { false }
#[no_mangle]
pub extern "C" fn dk_shim_thumbnailer_load_index(_raw_thumb: *mut c_void) -> bool { false }
#[no_mangle]
pub extern "C" fn dk_shim_thumbnailer_close(_raw_thumb: *mut c_void) {}

// --- dk_shim_* : audio decode --------------------------------------------------
#[no_mangle]
pub unsafe extern "C" fn dk_shim_open_audio_decoder(
    _fmt: *const c_void,
    _stream_idx: i32,
    _out_codec_ctx: *mut *mut c_void,
    _out_swr: *mut *mut c_void,
    _out_swr_fmt: *mut i32,
    _out_swr_rate: *mut i32,
    _out_swr_ch: *mut i32,
    _out_dec_name: *mut c_char,
) -> c_int {
    -1
}
#[no_mangle]
pub extern "C" fn dk_shim_close_swr(_swr: *mut *mut c_void) {}
#[no_mangle]
pub unsafe extern "C" fn dk_shim_audio_frame_prepare(
    _frame: *const c_void,
    _codec_ctx: *const c_void,
    _fmt: *const c_void,
    _audio_stream_idx: i32,
    _inout_swr: *mut *mut c_void,
    _inout_fmt: *mut i32,
    _inout_rate: *mut i32,
    _inout_ch: *mut i32,
    _drop_until_pts: f64,
    _out_dropped: *mut bool,
    _out_pts: *mut f64,
    _out_has_pts: *mut bool,
) -> i32 {
    -1
}
#[no_mangle]
pub extern "C" fn dk_shim_audio_frame_convert(
    _frame: *const c_void,
    _swr: *mut c_void,
    _out_stereo_48k: *mut f32,
    _max_out_samples: i32,
    _out_vad_mono_48k: *mut f32,
) -> i32 {
    0
}

// --- dk_plat_* : audio output (WASAPI backend, not implemented yet) -----------
#[no_mangle]
pub unsafe extern "C" fn dk_plat_audio_create(
    _cb: DKShimAqCallbackFn,
    _rust_ctx: *mut c_void,
    _rate: f32,
    _effective_vol: f32,
    _out_aq: *mut *mut c_void,
    _out_trampoline: *mut *mut c_void,
    _out_bufs: *mut *mut c_void,
    _out_pitch_status: *mut i32,
) -> bool {
    false
}
#[no_mangle]
pub extern "C" fn dk_plat_audio_fill_and_enqueue(
    _aq: *mut c_void,
    _buf: *mut c_void,
    _fill_fn: unsafe extern "C" fn(*mut c_void, *mut f32, u32),
    _ctx: *mut c_void,
) {
}
#[no_mangle]
pub extern "C" fn dk_plat_audio_commit_and_enqueue(_aq: *mut c_void, _buf: *mut c_void) {}
#[no_mangle]
pub extern "C" fn dk_plat_audio_prime_and_start(_aq: *mut c_void) -> i32 { -1 }
#[no_mangle]
pub extern "C" fn dk_plat_audio_start_only(_aq: *mut c_void) -> i32 { -1 }
#[no_mangle]
pub extern "C" fn dk_plat_audio_pause(_aq: *mut c_void) {}
#[no_mangle]
pub extern "C" fn dk_plat_audio_stop_reset(_aq: *mut c_void) {}
#[no_mangle]
pub extern "C" fn dk_plat_audio_reset_only(_aq: *mut c_void) {}
#[no_mangle]
pub extern "C" fn dk_plat_audio_stop_dispose(_aq: *mut *mut c_void, _trampoline: *mut *mut c_void) {}
#[no_mangle]
pub extern "C" fn dk_plat_audio_set_rate(_aq: *mut c_void, _rate: f32) -> i32 { -1 }
#[no_mangle]
pub extern "C" fn dk_plat_audio_set_volume(_aq: *mut c_void, _vol: f32) {}
#[no_mangle]
pub extern "C" fn dk_plat_audio_get_sample_time(_aq: *mut c_void, _out_sample_time: *mut i64) -> bool {
    false
}

// --- dk_shim_* : subtitles / fonts ---------------------------------------------
#[no_mangle]
pub extern "C" fn dk_shim_ass_set_quiet_logger(_ass_lib: *mut c_void) {}
#[no_mangle]
pub extern "C" fn dk_shim_iter_embedded_fonts(
    _fmt: *const c_void,
    _cb_ctx: *mut c_void,
    _on_font: extern "C" fn(*mut c_void, *const c_char, *const u8, i32),
) -> i32 {
    0
}
#[no_mangle]
pub unsafe extern "C" fn dk_shim_cf_transform_utf8(
    _src_bytes: *const u8,
    _src_len: usize,
    _mode: i32,
    _dst_buf: *mut u8,
    _dst_cap: usize,
) -> usize {
    0
}
#[no_mangle]
pub unsafe extern "C" fn dk_shim_open_sub_decoder(
    _fmt: *const c_void,
    _stream_idx: i32,
    _out_codec_ctx: *mut *mut c_void,
    _out_hdr: *mut *const u8,
    _out_hdr_len: *mut i32,
    _out_dec_name: *mut c_char,
) -> c_int {
    -1
}
#[no_mangle]
pub extern "C" fn dk_shim_decode_subtitle_pkt(
    _fmt: *const c_void,
    _stream_idx: i32,
    _sub_codec_ctx: *mut c_void,
    _pkt: *const c_void,
    _fallback_storage_w: i32,
    _fallback_storage_h: i32,
    _cb_ctx: *mut c_void,
    _on_text: DKShimSubTextCb,
    _on_bmp_begin: DKShimSubBitmapBeginCb,
    _on_bmp_rect: DKShimSubBitmapRectCb,
    _on_bmp_end: DKShimSubBitmapEndCb,
) {
}
#[no_mangle]
pub extern "C" fn dk_shim_ass_track_meta(
    _track: *const c_void,
    _out_n_styles: *mut i32,
    _out_n_events: *mut i32,
    _out_play_res_y: *mut i32,
    _out_has_event_format: *mut bool,
) {
}
#[no_mangle]
pub unsafe extern "C" fn dk_shim_ass_style_read(
    _track: *const c_void,
    _idx: i32,
    _out_name: *mut *const c_char,
    _out_font_name: *mut *const c_char,
    _out_font_size: *mut f64,
    _out_outline: *mut f64,
    _out_margin_v: *mut i32,
    _out_primary_colour: *mut u32,
    _out_scale_x: *mut f64,
    _out_scale_y: *mut f64,
    _out_alignment: *mut i32,
    _out_border_style: *mut i32,
) -> bool {
    false
}
#[no_mangle]
pub extern "C" fn dk_shim_ass_style_write(
    _track: *mut c_void,
    _idx: i32,
    _desired_font: *const c_char,
    _primary_colour: u32,
    _font_size: f64,
    _outline: f64,
    _margin_v: i32,
    _scale_x: f64,
    _scale_y: f64,
    _alignment: i32,
    _border_style: i32,
    _update_box_metrics: bool,
) {
}
#[no_mangle]
pub unsafe extern "C" fn dk_shim_ass_event_read(
    _track: *const c_void,
    _idx: i32,
    _out_start_ms: *mut i64,
    _out_dur_ms: *mut i64,
    _out_style_idx: *mut i32,
    _out_margin_v: *mut i32,
    _out_text: *mut *const c_char,
) -> bool {
    false
}
#[no_mangle]
pub extern "C" fn dk_shim_ass_event_zero_margin_v(_track: *mut c_void, _idx: i32) {}
#[no_mangle]
pub unsafe extern "C" fn dk_shim_ass_image_read(
    _img: *const c_void,
    _out_w: *mut i32,
    _out_h: *mut i32,
    _out_stride: *mut i32,
    _out_bitmap: *mut *const u8,
    _out_color: *mut u32,
    _out_dst_x: *mut i32,
    _out_dst_y: *mut i32,
) -> *const c_void {
    std::ptr::null()
}

// --- Direct libass public C API (not linked on Windows yet; ADR-008 4.6) ------
#[no_mangle]
pub extern "C" fn ass_library_init() -> *mut c_void { std::ptr::null_mut() }
#[no_mangle]
pub extern "C" fn ass_library_done(_lib: *mut c_void) {}
#[no_mangle]
pub extern "C" fn ass_add_font(_lib: *mut c_void, _name: *const c_char, _data: *const c_char, _data_size: c_int) {}
#[no_mangle]
pub extern "C" fn ass_clear_fonts(_lib: *mut c_void) {}
#[no_mangle]
pub extern "C" fn ass_renderer_init(_lib: *mut c_void) -> *mut c_void { std::ptr::null_mut() }
#[no_mangle]
pub extern "C" fn ass_renderer_done(_ren: *mut c_void) {}
#[no_mangle]
pub extern "C" fn ass_set_fonts(
    _ren: *mut c_void,
    _default_font: *const c_char,
    _default_family: *const c_char,
    _dfp: c_int,
    _config: *const c_char,
    _update: c_int,
) {
}
#[no_mangle]
pub extern "C" fn ass_set_frame_size(_ren: *mut c_void, _w: c_int, _h: c_int) {}
#[no_mangle]
pub extern "C" fn ass_set_storage_size(_ren: *mut c_void, _w: c_int, _h: c_int) {}
#[no_mangle]
pub extern "C" fn ass_set_margins(_ren: *mut c_void, _t: c_int, _b: c_int, _l: c_int, _r: c_int) {}
#[no_mangle]
pub extern "C" fn ass_set_use_margins(_ren: *mut c_void, _use_margins: c_int) {}
#[no_mangle]
pub extern "C" fn ass_set_font_scale(_ren: *mut c_void, _factor: f64) {}
#[no_mangle]
pub extern "C" fn ass_set_line_position(_ren: *mut c_void, _line_pos: f64) {}
#[no_mangle]
pub extern "C" fn ass_new_track(_lib: *mut c_void) -> *mut c_void { std::ptr::null_mut() }
#[no_mangle]
pub extern "C" fn ass_free_track(_track: *mut c_void) {}
#[no_mangle]
pub extern "C" fn ass_flush_events(_track: *mut c_void) {}
#[no_mangle]
pub extern "C" fn ass_process_codec_private(_track: *mut c_void, _data: *const c_char, _size: c_int) {}
#[no_mangle]
pub extern "C" fn ass_process_data(_track: *mut c_void, _data: *const c_char, _size: c_int) {}
#[no_mangle]
pub extern "C" fn ass_process_chunk(
    _track: *mut c_void,
    _data: *const c_char,
    _size: c_int,
    _timecode: c_longlong,
    _duration: c_longlong,
) {
}
#[no_mangle]
pub extern "C" fn ass_read_memory(
    _lib: *mut c_void,
    _buf: *const c_char,
    _bufsize: usize,
    _codepage: *const c_char,
) -> *mut c_void {
    std::ptr::null_mut()
}
#[no_mangle]
pub extern "C" fn ass_render_frame(
    _ren: *mut c_void,
    _track: *mut c_void,
    _now: c_longlong,
    _detect_change: *mut c_int,
) -> *const c_void {
    std::ptr::null()
}
