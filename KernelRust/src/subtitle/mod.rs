use crate::abi::{DKSubtitleInterval, DKSubtitleStyleConfig};
use crate::ffi::*;
use std::collections::VecDeque;
use std::ffi::{c_char, c_int, c_longlong, c_void, CStr, CString};
use std::ptr;

mod ass_style;
mod ass_text;
mod compositor;
mod pair_a_parse;
mod pair_a_render;
mod pgs;

use ass_style::{extract_sfnt_font_names, register_embedded_font_filename};

fn default_cjk_font_cstr() -> *const c_char {
    static CACHE: std::sync::OnceLock<CString> = std::sync::OnceLock::new();
    CACHE
        .get_or_init(|| {
            CString::new(crate::platform::default_cjk_font())
                .unwrap_or_else(|_| CString::new("PingFang SC").unwrap())
        })
        .as_ptr()
}
const CLASSIC_GOLD_YELLOW_RGBA: u32 = 0xFFB22E00;

#[derive(Clone)]
struct PgsBitmapRect {
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    rgba: Vec<u8>,
}

#[derive(Clone)]
struct PgsCue {
    id: u64,
    start_sec: f64,
    end_sec: f64,
    canvas_w: i32,
    canvas_h: i32,
    rects: Vec<PgsBitmapRect>,
}

#[derive(Clone)]
struct StoredAssEvent {
    start_ms: i64,
    dur_ms: i64,
    raw_line: String,
    is_full_dialogue: bool,
    is_forced: bool,
}

#[derive(Clone)]
struct OriginalAssStyle {
    font_name: String,
    font_size: f64,
    outline: f64,
    margin_v: i32,
    primary_colour: u32,
    scale_x: f64,
    scale_y: f64,
    alignment: i32,
    border_style: i32,
}

struct RenderedSubLayer {
    active: bool,
    y0: i32,
    y1: i32,
}

struct PairedLineRaster {
    buf: Vec<u8>,
    x0: i32,
    x1: i32,
    y0: i32,
    y1: i32,
}

impl PairedLineRaster {
    #[inline]
    fn w(&self) -> i32 {
        (self.x1 - self.x0).max(0)
    }
    #[inline]
    fn h(&self) -> i32 {
        (self.y1 - self.y0).max(0)
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct SemanticTurn {
    pri_lines: Vec<String>,
    sec_lines: Vec<String>,
}

pub struct SubtitleEngine {
    ass_lib: *mut c_void,
    ass_renderer: *mut c_void,
    secondary_ass_renderer: *mut c_void,
    paired_ass_renderer: *mut c_void,
    ass_track: *mut c_void,
    secondary_ass_track: *mut c_void,

    sub_codec_ctx: *mut c_void,
    secondary_sub_codec_ctx: *mut c_void,

    ass_canvas_w: i32,
    ass_canvas_h: i32,
    sub_storage_w: i32,
    sub_storage_h: i32,
    sub_margin_t: i32,
    sub_margin_b: i32,
    sub_margin_l: i32,
    sub_margin_r: i32,

    pub(crate) has_bitmap_subs: bool,
    pgs_cues: VecDeque<PgsCue>,
    pgs_generation: u64,
    rendered_pgs_gen: u64,

    secondary_has_bitmap_subs: bool,
    secondary_pgs_cues: VecDeque<PgsCue>,
    secondary_pgs_generation: u64,
    rendered_secondary_pgs_gen: u64,

    sub_rgba_buf: Vec<u8>,
    sub_layer_pri_buf: Vec<u8>,
    sub_layer_sec_buf: Vec<u8>,

    sub_serial: u64,
    sub_read_order: u64,
    sub_last_non_empty: bool,
    sub_style_dirty: bool,
    paired_layout_active: bool,
    paired_layout_hash: u64,
    sub_dirty_y0: i32,
    sub_dirty_y1: i32,
    pub(crate) secondary_time_scale: f64,
    sub_style: DKSubtitleStyleConfig,

    primary_orig_track_ptr: usize,
    primary_orig_styles: Vec<OriginalAssStyle>,
    secondary_orig_track_ptr: usize,
    secondary_orig_styles: Vec<OriginalAssStyle>,

    primary_codec_private: Vec<u8>,
    secondary_codec_private: Vec<u8>,
    primary_ass_events: Vec<StoredAssEvent>,
    secondary_ass_events: Vec<StoredAssEvent>,
    primary_ext_raw: String,
    primary_ext_is_ass: bool,
    secondary_ext_raw: String,
    secondary_ext_is_ass: bool,
    embedded_font_names: Vec<String>,
}

unsafe impl Send for SubtitleEngine {}

impl SubtitleEngine {
    pub fn new() -> Self {
        let ass_lib = unsafe { ass_library_init() };
        let mut ass_renderer = ptr::null_mut();
        if !ass_lib.is_null() {
            unsafe { dk_shim_ass_set_quiet_logger(ass_lib) };
            ass_renderer = unsafe { ass_renderer_init(ass_lib) };
            if !ass_renderer.is_null() {
                unsafe {
                    ass_set_fonts(
                        ass_renderer,
                        ptr::null(),
                        default_cjk_font_cstr(),
                        1,
                        ptr::null(),
                        1,
                    );
                }
            }
        }
        Self {
            ass_lib,
            ass_renderer,
            secondary_ass_renderer: ptr::null_mut(),
            paired_ass_renderer: ptr::null_mut(),
            ass_track: ptr::null_mut(),
            secondary_ass_track: ptr::null_mut(),
            sub_codec_ctx: ptr::null_mut(),
            secondary_sub_codec_ctx: ptr::null_mut(),
            ass_canvas_w: 0,
            ass_canvas_h: 0,
            sub_storage_w: 1920,
            sub_storage_h: 1080,
            sub_margin_t: 0,
            sub_margin_b: 0,
            sub_margin_l: 0,
            sub_margin_r: 0,
            has_bitmap_subs: false,
            pgs_cues: VecDeque::new(),
            pgs_generation: 0,
            rendered_pgs_gen: 0,
            secondary_has_bitmap_subs: false,
            secondary_pgs_cues: VecDeque::new(),
            secondary_pgs_generation: 0,
            rendered_secondary_pgs_gen: 0,
            sub_rgba_buf: Vec::new(),
            sub_layer_pri_buf: Vec::new(),
            sub_layer_sec_buf: Vec::new(),
            sub_serial: 0,
            sub_read_order: 0,
            sub_last_non_empty: false,
            sub_style_dirty: false,
            paired_layout_active: false,
            paired_layout_hash: 0,
            sub_dirty_y0: 0,
            sub_dirty_y1: 0,
            secondary_time_scale: 1.0,
            sub_style: DKSubtitleStyleConfig::default(),
            primary_orig_track_ptr: 0,
            primary_orig_styles: Vec::new(),
            secondary_orig_track_ptr: 0,
            secondary_orig_styles: Vec::new(),
            primary_codec_private: Vec::new(),
            secondary_codec_private: Vec::new(),
            primary_ass_events: Vec::new(),
            secondary_ass_events: Vec::new(),
            primary_ext_raw: String::new(),
            primary_ext_is_ass: false,
            secondary_ext_raw: String::new(),
            secondary_ext_is_ass: false,
            embedded_font_names: Vec::new(),
        }
    }

    pub fn load_embedded_fonts(&mut self, fmt_ctx: *const c_void) -> i32 {
        if self.ass_lib.is_null() || fmt_ctx.is_null() {
            return 0;
        }
        struct FontLoadCtx<'a> {
            ass_lib: *mut c_void,
            names: &'a mut Vec<String>,
        }
        extern "C" fn on_font(
            ctx_raw: *mut c_void,
            name_raw: *const c_char,
            data: *const u8,
            data_size: i32,
        ) {
            if ctx_raw.is_null() || name_raw.is_null() || data.is_null() || data_size <= 0 {
                return;
            }
            let ctx = unsafe { &mut *(ctx_raw as *mut FontLoadCtx) };
            unsafe {
                ass_add_font(ctx.ass_lib, name_raw, data as *const c_char, data_size as c_int);
            }
            let fname = unsafe { CStr::from_ptr(name_raw) }.to_string_lossy();
            register_embedded_font_filename(&fname, ctx.names);
            let bytes = unsafe { std::slice::from_raw_parts(data, data_size as usize) };
            extract_sfnt_font_names(bytes, ctx.names);
        }

        let mut ctx = FontLoadCtx {
            ass_lib: self.ass_lib,
            names: &mut self.embedded_font_names,
        };
        let loaded = unsafe {
            dk_shim_iter_embedded_fonts(fmt_ctx, (&mut ctx as *mut FontLoadCtx) as *mut c_void, on_font)
        };
        if loaded > 0 {
            self.refresh_renderer_fonts();
            crate::emit_log(
                0,
                &format!(
                    "DKEngine: Loaded {} embedded subtitle font(s) ({} aliases)",
                    loaded,
                    self.embedded_font_names.len()
                ),
            );
        }
        loaded
    }

    pub(super) fn is_embedded_font(&self, name: &str) -> bool {
        if self.embedded_font_names.is_empty() {
            return false;
        }
        let key = name.trim().trim_start_matches('@').to_ascii_lowercase();
        !key.is_empty() && self.embedded_font_names.iter().any(|n| n == &key)
    }

    fn refresh_renderer_fonts(&self) {
        for ren in [self.ass_renderer, self.secondary_ass_renderer, self.paired_ass_renderer] {
            if !ren.is_null() {
                unsafe {
                    ass_set_fonts(ren, ptr::null(), default_cjk_font_cstr(), 1, ptr::null(), 1);
                }
            }
        }
    }

    pub fn close_stream_state(&mut self) {
        self.close_stream_state_inner(true);
    }

    fn close_stream_state_inner(&mut self, recreate_renderer: bool) {
        unsafe {
            dk_shim_close_codec(&mut self.sub_codec_ctx);
            dk_shim_close_codec(&mut self.secondary_sub_codec_ctx);
            if !self.ass_track.is_null() {
                ass_free_track(self.ass_track);
                self.ass_track = ptr::null_mut();
            }
            if !self.secondary_ass_track.is_null() {
                ass_free_track(self.secondary_ass_track);
                self.secondary_ass_track = ptr::null_mut();
            }
            if !self.embedded_font_names.is_empty() && !self.ass_lib.is_null() {
                // libass requires freeing all ASS_Track and ASS_Renderer instances before ass_clear_fonts.
                for ren in [
                    &mut self.ass_renderer,
                    &mut self.secondary_ass_renderer,
                    &mut self.paired_ass_renderer,
                ] {
                    if !ren.is_null() {
                        ass_renderer_done(*ren);
                        *ren = ptr::null_mut();
                    }
                }
                ass_clear_fonts(self.ass_lib);
                self.embedded_font_names.clear();
                if recreate_renderer {
                    self.ass_renderer = ass_renderer_init(self.ass_lib);
                    if !self.ass_renderer.is_null() {
                        ass_set_fonts(
                            self.ass_renderer,
                            ptr::null(),
                            default_cjk_font_cstr(),
                            1,
                            ptr::null(),
                            1,
                        );
                    }
                }
            }
        }
        self.primary_ass_events.clear();
        self.primary_ass_events.shrink_to_fit();
        self.secondary_ass_events.clear();
        self.secondary_ass_events.shrink_to_fit();
        self.primary_codec_private.clear();
        self.primary_codec_private.shrink_to_fit();
        self.secondary_codec_private.clear();
        self.secondary_codec_private.shrink_to_fit();
        self.primary_ext_raw.clear();
        self.primary_ext_raw.shrink_to_fit();
        self.secondary_ext_raw.clear();
        self.secondary_ext_raw.shrink_to_fit();
        self.pgs_cues.clear();
        self.pgs_cues.shrink_to_fit();
        self.secondary_pgs_cues.clear();
        self.secondary_pgs_cues.shrink_to_fit();
        self.sub_rgba_buf.clear();
        self.sub_rgba_buf.shrink_to_fit();
        self.sub_layer_pri_buf.clear();
        self.sub_layer_pri_buf.shrink_to_fit();
        self.sub_layer_sec_buf.clear();
        self.sub_layer_sec_buf.shrink_to_fit();
        self.has_bitmap_subs = false;
        self.secondary_has_bitmap_subs = false;
        self.sub_last_non_empty = false;
        self.paired_layout_active = false;
        self.paired_layout_hash = 0;
        self.sub_dirty_y0 = 0;
        self.sub_dirty_y1 = 0;
        self.secondary_time_scale = 1.0;
    }

    pub fn ensure_default_primary_track(&mut self) {
        if !self.ass_lib.is_null() && self.ass_track.is_null() {
            self.ass_track = unsafe { ass_new_track(self.ass_lib) };
            self.ensure_ass_track_header_for(self.ass_track, false);
        }
    }

    pub fn flush_for_seek(&mut self, has_primary_stream: bool, has_secondary_stream: bool) {
        unsafe {
            if has_primary_stream {
                if !self.sub_codec_ctx.is_null() {
                    dk_shim_flush_codec(self.sub_codec_ctx);
                }
                if !self.ass_track.is_null() {
                    ass_flush_events(self.ass_track);
                }
                self.primary_ass_events.clear();
                self.pgs_cues.clear();
                self.pgs_generation += 1;
            }
            if has_secondary_stream {
                if !self.secondary_sub_codec_ctx.is_null() {
                    dk_shim_flush_codec(self.secondary_sub_codec_ctx);
                }
                if !self.secondary_ass_track.is_null() {
                    ass_flush_events(self.secondary_ass_track);
                }
                self.secondary_ass_events.clear();
                self.secondary_pgs_cues.clear();
                self.secondary_pgs_generation += 1;
            }
        }
        if !self.sub_rgba_buf.is_empty() && self.ass_canvas_w > 0 && self.ass_canvas_h > 0 {
            let y0 = self.sub_dirty_y0.clamp(0, self.ass_canvas_h);
            let y1 = self.sub_dirty_y1.clamp(y0, self.ass_canvas_h);
            if y1 > y0 {
                let row_bytes = (self.ass_canvas_w as usize) * 4;
                let off = (y0 as usize) * row_bytes;
                let end = (y1 as usize) * row_bytes;
                if end <= self.sub_rgba_buf.len() {
                    self.sub_rgba_buf[off..end].fill(0);
                }
            }
        }
        self.rendered_pgs_gen = 0;
        self.rendered_secondary_pgs_gen = 0;
        self.sub_last_non_empty = false;
        self.paired_layout_active = false;
        self.paired_layout_hash = 0;
        self.sub_dirty_y0 = 0;
        self.sub_dirty_y1 = 0;
        self.sub_serial += 1;
    }

    pub fn open_stream_decoder(
        &mut self,
        fmt_ctx: *const c_void,
        stream_idx: i32,
        is_secondary: bool,
        video_w: i32,
        video_h: i32,
    ) {
        unsafe {
            if is_secondary {
                dk_shim_close_codec(&mut self.secondary_sub_codec_ctx);
                if !self.secondary_ass_track.is_null() {
                    ass_free_track(self.secondary_ass_track);
                    self.secondary_ass_track = ptr::null_mut();
                }
                self.secondary_codec_private.clear();
                self.secondary_ass_events.clear();
                self.secondary_ext_raw.clear();
                self.secondary_pgs_cues.clear();
                self.secondary_pgs_generation += 1;
                self.rendered_secondary_pgs_gen = 0;
                self.secondary_has_bitmap_subs = false;
            } else {
                dk_shim_close_codec(&mut self.sub_codec_ctx);
                if !self.ass_track.is_null() {
                    ass_free_track(self.ass_track);
                    self.ass_track = ptr::null_mut();
                }
                self.primary_codec_private.clear();
                self.primary_ass_events.clear();
                self.primary_ext_raw.clear();
                self.pgs_cues.clear();
                self.pgs_generation += 1;
                self.rendered_pgs_gen = 0;
                self.has_bitmap_subs = false;
            }
        }
        self.sub_rgba_buf.clear();
        self.sub_last_non_empty = false;
        self.paired_layout_active = false;
        self.paired_layout_hash = 0;
        self.sub_dirty_y0 = 0;
        self.sub_dirty_y1 = 0;
        self.sub_serial += 1;

        if fmt_ctx.is_null() || stream_idx < 0 {
            return;
        }
        let mut meta = DKShimStreamMeta::default();
        if !unsafe { dk_shim_get_stream_meta(fmt_ctx, stream_idx as u32, &mut meta) } || meta.codec_type != 2 {
            return;
        }

        let track = if !self.ass_lib.is_null() {
            unsafe { ass_new_track(self.ass_lib) }
        } else {
            ptr::null_mut()
        };
        if is_secondary {
            self.secondary_ass_track = track;
        } else {
            self.ass_track = track;
            if meta.width > 0 && meta.height > 0 {
                self.sub_storage_w = meta.width;
                self.sub_storage_h = meta.height;
            } else if video_w > 0 && video_h > 0 {
                self.sub_storage_w = video_w;
                self.sub_storage_h = video_h;
            }
        }

        let mut codec_ctx: *mut c_void = ptr::null_mut();
        let mut sub_hdr: *const u8 = ptr::null();
        let mut sub_hdr_len: i32 = 0;
        let mut dec_name = [0 as c_char; 32];
        let open_rc = unsafe {
            dk_shim_open_sub_decoder(
                fmt_ctx,
                stream_idx,
                &mut codec_ctx,
                &mut sub_hdr,
                &mut sub_hdr_len,
                dec_name.as_mut_ptr(),
            )
        };

        if open_rc < 0 || codec_ctx.is_null() {
            if !track.is_null() && !meta.extradata.is_null() && meta.extradata_size > 0 {
                let slice = unsafe { std::slice::from_raw_parts(meta.extradata, meta.extradata_size as usize) };
                if is_secondary {
                    self.secondary_codec_private = slice.to_vec();
                } else {
                    self.primary_codec_private = slice.to_vec();
                }
                unsafe { ass_process_codec_private(track, slice.as_ptr() as *const c_char, slice.len() as c_int) };
            }
            self.ensure_ass_track_header_for(track, is_secondary);
            return;
        }

        if is_secondary {
            self.secondary_sub_codec_ctx = codec_ctx;
        } else {
            self.sub_codec_ctx = codec_ctx;
        }

        if !track.is_null() {
            if meta.is_ass_or_ssa {
                if !meta.extradata.is_null() && meta.extradata_size > 0 {
                    let slice = unsafe { std::slice::from_raw_parts(meta.extradata, meta.extradata_size as usize) };
                    if is_secondary {
                        self.secondary_codec_private = slice.to_vec();
                    } else {
                        self.primary_codec_private = slice.to_vec();
                    }
                    unsafe { ass_process_codec_private(track, slice.as_ptr() as *const c_char, slice.len() as c_int) };
                } else if !sub_hdr.is_null() && sub_hdr_len > 0 {
                    let slice = unsafe { std::slice::from_raw_parts(sub_hdr, sub_hdr_len as usize) };
                    if is_secondary {
                        self.secondary_codec_private = slice.to_vec();
                    } else {
                        self.primary_codec_private = slice.to_vec();
                    }
                    unsafe { ass_process_codec_private(track, slice.as_ptr() as *const c_char, slice.len() as c_int) };
                }
            }
            self.ensure_ass_track_header_for(track, is_secondary);
        }
    }

    pub(crate) fn mark_replayed(&mut self) {
        self.sub_last_non_empty = true;
        self.sub_style_dirty = true;
        self.sub_serial = self.sub_serial.wrapping_add(1);
    }
}

impl Drop for SubtitleEngine {
    fn drop(&mut self) {
        self.close_stream_state_inner(false);
        unsafe {
            if !self.ass_track.is_null() {
                ass_free_track(self.ass_track);
                self.ass_track = ptr::null_mut();
            }
            if !self.ass_renderer.is_null() {
                ass_renderer_done(self.ass_renderer);
                self.ass_renderer = ptr::null_mut();
            }
            if !self.secondary_ass_renderer.is_null() {
                ass_renderer_done(self.secondary_ass_renderer);
                self.secondary_ass_renderer = ptr::null_mut();
            }
            if !self.paired_ass_renderer.is_null() {
                ass_renderer_done(self.paired_ass_renderer);
                self.paired_ass_renderer = ptr::null_mut();
            }
            if !self.ass_lib.is_null() {
                ass_library_done(self.ass_lib);
                self.ass_lib = ptr::null_mut();
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::ass_text::{
        ass_text_is_vector_drawing, has_cjk_utf8, has_hangul_utf8, has_kana_utf8, is_mostly_latin_line,
        parse_srt_time_ms, sanitize_srt_vtt_tags, style_looks_like_foreign_secondary, transform_ass_payload_with,
    };
    use super::compositor::composite_dual_layers;
    use super::pair_a_parse::{build_paired_turns, extract_clean_lines_from_ass_text};
    use super::pgs::render_pgs_cue_to_layer;
    use super::{PgsBitmapRect, PgsCue, RenderedSubLayer};
    use crate::abi::DKSubtitleStyleConfig;

    #[test]
    fn srt_timestamp_and_tag_sanitization_work() {
        assert_eq!(parse_srt_time_ms("01:02:03,450"), 3_723_450);
        assert_eq!(parse_srt_time_ms("00:10.5"), 10_500);
        assert_eq!(sanitize_srt_vtt_tags("<i>Hello</i> <font color=red>world</font>"), "{\\i1}Hello{\\i0} world");
    }

    #[test]
    fn pair_a_rescues_space_separated_cn_from_english_2_speaker_anchor() {
        let pri = vec![("你确定吗 相信我".to_string(), false)];
        let sec = vec!["- Are you sure?".to_string(), "- Trust me.".to_string()];
        let turns = build_paired_turns(&pri, &sec, true);
        assert_eq!(turns.len(), 2);
        assert_eq!(turns[0].pri_lines, vec!["你确定吗"]);
        assert_eq!(turns[1].pri_lines, vec!["相信我"]);
    }

    #[test]
    fn pair_a_splits_single_track_chinese_japanese_and_korean_bilingual() {
        let mut jp_tagged = Vec::new();
        extract_clean_lines_from_ass_text("你好，世界\\N今日は\\Nいい天気ですね", false, &mut jp_tagged);
        assert_eq!(jp_tagged.len(), 3);
        assert!(!jp_tagged[0].1);
        assert!(jp_tagged[1].1);
        assert!(jp_tagged[2].1);
        let jp_turns = build_paired_turns(&jp_tagged, &[], false);
        assert_eq!(jp_turns.len(), 1);
        assert_eq!(jp_turns[0].pri_lines, vec!["你好，世界"]);
        assert_eq!(jp_turns[0].sec_lines, vec!["今日はいい天気ですね"]);

        let mut kr_tagged = Vec::new();
        extract_clean_lines_from_ass_text("你好，世界\\N안녕하세요", false, &mut kr_tagged);
        assert_eq!(kr_tagged.len(), 2);
        assert!(!kr_tagged[0].1);
        assert!(kr_tagged[1].1);
        let kr_turns = build_paired_turns(&kr_tagged, &[], false);
        assert_eq!(kr_turns.len(), 1);
        assert_eq!(kr_turns[0].pri_lines, vec!["你好，世界"]);
        assert_eq!(kr_turns[0].sec_lines, vec!["안녕하세요"]);
    }

    #[test]
    fn kana_guard_skips_japanese_but_transforms_traditional_chinese_and_preserves_ass_tags() {
        assert!(has_kana_utf8("東京に行く"));
        assert!(!has_kana_utf8("{\\fnヒラギノ角ゴ}繁體中文"));
        assert!(has_hangul_utf8("안녕하세요"));
        assert!(!has_hangul_utf8("繁體中文"));

        let mock_hant_to_hans = |seg: &str, mode: i32| -> String {
            assert_eq!(mode, 1);
            seg.replace('體', "体").replace('東', "东").replace('測', "测").replace('試', "试")
        };

        let raw = "{\\fnヒラギノ角ゴ\\fs20}繁體中文\\N{\\fs14}東京{\\b1}に行く\\N測試\\h文本";
        let out = transform_ass_payload_with(raw, 1, false, false, mock_hant_to_hans);
        assert_eq!(
            out,
            "{\\fnヒラギノ角ゴ\\fs20}繁体中文\\N{\\fs14}東京{\\b1}に行く\\N测试\\h文本"
        );
    }

    #[test]
    fn kana_punctuation_excluded_and_latin_cyrillic_short_lines_detected() {
        assert!(!has_kana_utf8("約翰・史密斯說得對"));
        assert!(!has_kana_utf8("卡拉OKー\u{30A0}\u{FF65}\u{FF70}"));
        let mut tagged = Vec::new();
        extract_clean_lines_from_ass_text("約翰・史密斯說得對\\NJohn Smith", false, &mut tagged);
        assert_eq!(tagged.len(), 2);
        assert!(!tagged[0].1);
        assert!(tagged[1].1);

        assert!(is_mostly_latin_line("Привет, мир!"));
        assert!(is_mostly_latin_line("¡Sí!"));
        assert!(is_mostly_latin_line("Où?"));
        assert!(!is_mostly_latin_line("1234... ♪"));
        assert!(!is_mostly_latin_line("你好"));

        let mut ru_tagged = Vec::new();
        extract_clean_lines_from_ass_text("你好，世界\\NПривет, мир!", false, &mut ru_tagged);
        assert_eq!(ru_tagged.len(), 2);
        assert!(!ru_tagged[0].1);
        assert!(ru_tagged[1].1);
    }

    #[test]
    fn style_foreign_cjk_tags_yellow_3line_and_cn_speaker_split() {
        assert!(!style_looks_like_foreign_secondary("Subtitle"));
        assert!(!style_looks_like_foreign_secondary("Sub_CHS"));
        assert!(style_looks_like_foreign_secondary("Secondary"));
        assert!(style_looks_like_foreign_secondary("Sub2"));
        assert!(style_looks_like_foreign_secondary("JPN"));
        assert!(style_looks_like_foreign_secondary("KOR"));
        assert!(style_looks_like_foreign_secondary("RUS"));

        assert!(!has_cjk_utf8("{\\fn微软雅黑}Hello"));
        assert!(has_cjk_utf8("{\\fnArial}中文"));

        let out = transform_ass_payload_with("中文1\\N中文2\\NEnglish", 0, false, true, |s, _| s.to_string());
        assert_eq!(out, "中文1\\N中文2\\N{\\1c&H002EB2FF&}English");

        let pri = vec![("你确定吗？- 相信我。".to_string(), false)];
        let sec = vec!["- Are you sure?".to_string(), "- Trust me.".to_string()];
        let turns = build_paired_turns(&pri, &sec, true);
        assert_eq!(turns.len(), 2);
        assert_eq!(turns[0].pri_lines, vec!["你确定吗？"]);
        assert_eq!(turns[1].pri_lines, vec!["- 相信我。"]);

        assert!(ass_text_is_vector_drawing("{\\p1}m 0 0 l 100 0 100 100 0 100{\\p0}"));
    }

    #[test]
    fn compositor_full_height_primary_and_pgs_tall_cue_clamp() {
        let w = 100;
        let h = 100;
        let mut pri_buf = vec![0u8; (w * h * 4) as usize];
        let mut sec_buf = vec![0u8; (w * h * 4) as usize];
        let mut dst = vec![0u8; (w * h * 4) as usize];
        // Primary spans y=5..95 (full-height), alpha=255 at y=5 and y=94
        pri_buf[((5 * w + 10) * 4 + 3) as usize] = 255;
        pri_buf[((94 * w + 10) * 4 + 3) as usize] = 255;
        // Secondary at bottom y=85..95
        sec_buf[((90 * w + 20) * 4 + 3) as usize] = 255;

        let mut style = DKSubtitleStyleConfig::default();
        style.primary_on_top = true;
        style.dual_gap_px = 10.0;
        let pri = RenderedSubLayer { active: true, y0: 5, y1: 95 };
        let sec = RenderedSubLayer { active: true, y0: 85, y1: 95 };
        composite_dual_layers(&style, 12, &pri, &pri_buf, &sec, &sec_buf, &mut dst, w, h);
        // Primary bottom pixel at y=94 must remain unshifted (not pushed below 95 or into sec)
        assert_eq!(dst[((94 * w + 10) * 4 + 3) as usize], 255);
        // Secondary was moved to top_pad (~17) instead of overlapping y=85..95
        assert_eq!(dst[((90 * w + 20) * 4 + 3) as usize], 0);

        let cue = PgsCue {
            id: 1,
            start_sec: 0.0,
            end_sec: 1.0,
            canvas_w: 1920,
            canvas_h: 1080,
            rects: vec![PgsBitmapRect {
                x: 100,
                y: 0,
                w: 10,
                h: 1075,
                rgba: vec![255; 10 * 1075 * 4],
            }],
        };
        let mut layer = Vec::new();
        let bounds = render_pgs_cue_to_layer(&style, 0, 0, &cue, false, 1920, 1080, &mut layer);
        assert!(bounds.active);
        assert!(bounds.y1 <= 1080);
    }
}
