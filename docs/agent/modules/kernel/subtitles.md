# Kernel Sub-Module: Subtitles (`subtitle/`)

> Last synced: `v2.2.43`

## 1. Overview & Task-to-File Routing
- `KernelRust/src/subtitle/` (8 focused submodules): Single-track and dual-track subtitle decoding, normalization, semantic pairing, and async RGBA rasterization.

| If your task involves... | Open |
| :--- | :--- |
| `SubtitleEngine` struct/fields, `new`, `load_embedded_fonts`, `close_stream_state`, `flush_for_seek`, `open_stream_decoder`, `Drop`, `mark_replayed` | `subtitle/mod.rs` |
| `decode_packet_for_slot`, `DecodeCtx` C callbacks, PGS bitmap cues, HDR/orange-gold pixel overrides | `subtitle/pgs.rs` |
| External SRT/VTT/ASS loading, `CFStringTransform`, ASS tag filtering (preserving embedded/icon/positioned `\fn`), `feed_and_store_ass_event`, `rebuild_embedded_ass_track` | `subtitle/ass_text.rs` |
| `set_style`, `set_viewport`, `set_secondary_time_scale`, `get_vertical_bounds`, `get_intervals`, `apply_style_to_ass_track` (uniform bottom `MarginV` shift + HDR-dimmed grey normalization + SFNT font alias parsing) | `subtitle/ass_style.rs` |
| `prewarm_cjk_font`, `update_subtitle_rgba` (empty fast-path + direct single-layer ASS compositing), `clear_subtitle_canvas`, `raster_paired_line`, dual-layer RGBA blitting & dirty-rect tracking | `subtitle/compositor.rs` |
| Per-player `"donby-sub-worker"` thread: background `libass` CJK font prewarm on open, async `ass_render_frame` rasterization, and ready RGBA frame swap for `CVDisplayLink` | `subtitle/async_worker.rs` |
| Pair-A bilingual layout (`try_render_paired_bilingual`), 1200px viewport anchoring, cluster snap/tail-hold | `subtitle/pair_a_render.rs` |
| Pair-A ASS line extraction, speaker-dash splitting, `build_paired_turns`, Latin/CJK heuristics | `subtitle/pair_a_parse.rs` |
| `dk_shim_ass_set_quiet_logger`, `dk_shim_iter_embedded_fonts`, Traditional<->Simplified transform (`CFStringTransform` `Hant-Hans`/`Hans-Hant` on macOS, `LCMapStringEx` `LCMAP_SIMPLIFIED_CHINESE`/`LCMAP_TRADITIONAL_CHINESE` on Windows), FFmpeg ASS/PGS/DVD subtitle packet decode, `libass` struct accessors | `Sources/DonbyKernelC/dk_ffi_subtitle.c` |

## 2. Core Capabilities
- **Dual Symmetric Slots & Safe Auto-Simplify**: Both primary and secondary subtitle slots independently support `libass` (`SRT`/`VTT`/`ASS`) AND PGS bitmap cues (`PgsCue`), supporting all 4 combinations (`Text+Text`, `PGS+Text`, `Text+PGS`, `PGS+PGS`). The transform step (`text_transform`; `CFStringTransform` on macOS, `LCMapStringEx` round-tripping UTF-8<->UTF-16 on Windows, same `mode` semantics on both) runs ONLY on the primary slot (never on secondary foreign tracks) and skips Kana-containing segments inside single-track bilingual lines (excluding non-kana punctuation `・`/`ー`) so Japanese kanji are never corrupted while Traditional Chinese transliterations convert cleanly. Stored embedded ASS/SRT events retain up to `65536` events for dynamic style rebuilds.
- **Pair-A Cinema Semantic Bilingual Engine**:
  - Applies when `unify_pingfang_font` is enabled and no special ASS overrides (`\pos`, `\move`, `\org`, `\clip`, `\p1..9`, top alignments) are active; `\p1..9` vector drawings are always skipped even with `override_ass_style`.
  - Recognizes Latin/European (including short accented lines), Cyrillic, Japanese (Kana), and Korean (Hangul) foreign lines before CJK checks for single-track bilingual splitting, supports Chinese speaker-dash punctuation (`？-`/`！-`/`。-`), and aligns `score_auto_subtitle_stream` in `tracks.rs` with word-boundary token matching and forced/commentary/signs gating.
  - Anchors to `1200px` reference viewport height (`PingFang SC` Bold / `PingFangSC-Medium`, primary `58px` `#FFFFFF`, secondary `35px` (`0.60x`) `#FFB22E`), without shrinking font size on 4-line cues.
  - Enforces `±450ms` cluster entry/overhang snap, `<=900ms` intra-cluster split gap bridging, and `<=1800ms` bidirectional safe tail-hold.
- **PGS Overrides & Dual Compositing**: Dark-outline-preserving HDR highlight normalization, pale-yellow enrichment to `#FFB22E`, automatic orange-gold tinting for secondary PGS tracks (`0.60x` default scale), clamped `target_bottom` for tall cues, and non-overlapping full-height dual-layer compositing.
- **Non-Destructive Secondary Timing**: Evaluates `sec_pts = (pts - secondary_delay_sec) / secondary_time_scale` for `23.976 <-> 25fps` drift correction.
- **Local Test Matrix**: See git-ignored `docs/agent/local/SUBTITLE_TEST_MEDIA.md`.
