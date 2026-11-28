#include "../../../include/zonvie_hbft.h"

#include <stdlib.h>
#include <string.h>

#include <ft2build.h>
#include FT_FREETYPE_H
#include FT_MULTIPLE_MASTERS_H
#include FT_SYNTHESIS_H
#include FT_LCD_FILTER_H

#include <harfbuzz/hb.h>
#include <harfbuzz/hb-ft.h>
#include <harfbuzz/hb-ot.h>

struct zonvie_ft_hb_font {
  FT_Library ft_lib;
  FT_Face ft_face;

  hb_font_t* hb_font;
  hb_buffer_t* hb_buf;

  uint8_t* font_bytes_owned;
  int owns_font_bytes;
  size_t font_len;
  uint32_t pixel_size;  // stored for hb_font_set_scale re-apply after variation changes
  // The fixed strike a bitmap-only face was opened at (y ppem in px), or 0
  // for a scalable face. Glyphs then come out at this size, not pixel_size.
  uint32_t strike_px;
  // Styles simulated at render time (zonvie_ft_hb_font_set_synthetic).
  int synth_bold;
  int synth_oblique;
  // Outline glyphs render as horizontal LCD coverage (zonvie_ft_hb_font_set_lcd).
  int lcd;

  // OpenType features for shaping (set via zonvie_ft_hb_font_set_features).
  hb_feature_t features[ZONVIE_MAX_FONT_FEATURES];
  size_t feature_count;

  // ASCII fast path tables (built at create + set_features time).
  // Uses hb_font_get_glyph_h_advance() for individual codepoints, so GPOS
  // pair-kerning is intentionally not reflected. This is correct for monospace
  // fonts (all advances uniform) which is the expected terminal use case.
  uint32_t ascii_glyph_ids[128];    // codepoint -> glyph ID (0 = unmapped)
  int32_t  ascii_x_advances[128];   // codepoint -> x_advance in 26.6 fixed-point
  uint8_t  ascii_lig_triggers[128]; // 1 = codepoint participates in active GSUB substitutions
  int      ascii_tables_valid;      // 1 if tables are populated

  // Last rendered glyph bitmap is owned by FreeType (ft_face->glyph->bitmap).
};

// Build ASCII glyph tables and ligature trigger bitset from GSUB introspection.
// Called at font creation time and when features change.
static void build_ascii_tables(zonvie_ft_hb_font* f) {
  if (!f || !f->hb_font) return;

  // 1) Build glyph_id + x_advance tables for ASCII 0-127
  memset(f->ascii_glyph_ids, 0, sizeof(f->ascii_glyph_ids));
  memset(f->ascii_x_advances, 0, sizeof(f->ascii_x_advances));
  memset(f->ascii_lig_triggers, 0, sizeof(f->ascii_lig_triggers));

  for (uint32_t cp = 0; cp < 128; cp++) {
    hb_codepoint_t gid = 0;
    if (hb_font_get_glyph(f->hb_font, cp, 0, &gid)) {
      f->ascii_glyph_ids[cp] = gid;
      f->ascii_x_advances[cp] = hb_font_get_glyph_h_advance(f->hb_font, gid);
    }
  }

  // 2) Build ligature trigger bitset from GSUB table
  hb_face_t* face = hb_font_get_face(f->hb_font);
  if (!face) { f->ascii_tables_valid = 1; return; }

  // Feature tags that may substitute an ASCII codepoint with a different glyph.
  // First list: features HarfBuzz activates by default (mirrors hb_shape() behavior).
  // We must mark their input glyphs as triggers so the ASCII fast path falls
  // back to HarfBuzz when those features fire — otherwise the precomputed
  // ascii_glyph_ids[] (built without features) and the shaped output diverge.
  const hb_tag_t lig_features[] = {
    HB_TAG('l','i','g','a'),  // Standard ligatures (default on)
    HB_TAG('c','a','l','t'),  // Contextual alternates (default on)
    HB_TAG('r','l','i','g'),  // Required ligatures (always on)
    HB_TAG('c','l','i','g'),  // Contextual ligatures (default on per HarfBuzz)
    HB_TAG('d','l','i','g'),  // Discretionary ligatures (default off)
    HB_TAG('l','o','c','l'),  // Localized forms (default on per HarfBuzz)
    HB_TAG('c','c','m','p'),  // Composition/decomposition (default on per HarfBuzz)
    HB_TAG('r','c','l','t'),  // Required contextual alternates (default on per HarfBuzz)
    HB_TAG('r','v','r','n'),  // Required variation alternates (always on; Cascadia Code's bold `$`)
  };
  const int num_features = 9;
  // Default activation matches HarfBuzz defaults; only dlig is default off.
  // Lookups a variable font swaps in through FeatureVariations are included
  // by hb_ot_layout_collect_lookups, so every instance's triggers count.
  int feature_active[] = { 1, 1, 1, 1, 0, 1, 1, 1, 1 };

  // Override defaults based on user-set features (e.g. user passes liga=0 to
  // disable standard ligatures, or clig=1 to opt into contextual ligatures).
  for (size_t fi = 0; fi < f->feature_count; fi++) {
    for (int li = 0; li < num_features; li++) {
      if (f->features[fi].tag == lig_features[li]) {
        feature_active[li] = (f->features[fi].value != 0) ? 1 : 0;
      }
    }
  }

  // Collect GSUB lookup indices for all active ligature/substitution features.
  hb_set_t* lookups = hb_set_create();
  for (int li = 0; li < num_features; li++) {
    if (!feature_active[li]) continue;
    const hb_tag_t tags[] = { lig_features[li], HB_TAG_NONE };
    hb_ot_layout_collect_lookups(face, HB_OT_TAG_GSUB, NULL, NULL, tags, lookups);
  }

  // Additionally collect lookups for any user-enabled feature not already
  // covered above. This catches arbitrary stylistic / character variant /
  // numeric features (ss01..ss20, cv01..cv99, zero, frac, smcp, c2sc, onum,
  // lnum, tnum, pnum, case, etc.) that can substitute ASCII glyphs and would
  // otherwise produce divergent rendering between the ASCII fast path and
  // hb_shape() output. Features with value==0 are explicit disables and
  // already handled by the defaults-override loop above.
  for (size_t fi = 0; fi < f->feature_count; fi++) {
    if (f->features[fi].value == 0) continue;
    int is_default = 0;
    for (int li = 0; li < num_features; li++) {
      if (f->features[fi].tag == lig_features[li]) { is_default = 1; break; }
    }
    if (is_default) continue;  // already collected above
    const hb_tag_t tags[] = { f->features[fi].tag, HB_TAG_NONE };
    hb_ot_layout_collect_lookups(face, HB_OT_TAG_GSUB, NULL, NULL, tags, lookups);
  }

  // For each lookup, collect input glyphs and map back to ASCII codepoints
  hb_set_t* input_glyphs = hb_set_create();
  hb_codepoint_t lookup_idx = HB_SET_VALUE_INVALID;
  while (hb_set_next(lookups, &lookup_idx)) {
    hb_set_clear(input_glyphs);
    hb_ot_layout_lookup_collect_glyphs(face, HB_OT_TAG_GSUB, lookup_idx,
        NULL, input_glyphs, NULL, NULL);

    for (uint32_t cp = 0x20; cp <= 0x7E; cp++) {
      if (f->ascii_glyph_ids[cp] != 0 &&
          hb_set_has(input_glyphs, f->ascii_glyph_ids[cp])) {
        f->ascii_lig_triggers[cp] = 1;
      }
    }
  }

  hb_set_destroy(input_glyphs);
  hb_set_destroy(lookups);
  f->ascii_tables_valid = 1;
}

// EXPERIMENT (H9): build the ASCII tables on first use instead of at every
// create / set_features / set_variations. ZONVIE_EXP_LAZY_ASCII=1 enables it.
static int exp_lazy_ascii(void) {
  static int cached = -1;
  if (cached < 0) {
    const char* v = getenv("ZONVIE_EXP_LAZY_ASCII");
    cached = (v && v[0] == '1') ? 1 : 0;
  }
  return cached;
}

static void refresh_ascii_tables(zonvie_ft_hb_font* f) {
  if (exp_lazy_ascii()) {
    f->ascii_tables_valid = 0;
  } else {
    build_ascii_tables(f);
  }
}

static void ensure_ascii_tables(zonvie_ft_hb_font* f) {
  if (f && !f->ascii_tables_valid && exp_lazy_ascii()) build_ascii_tables(f);
}

static zonvie_ft_hb_font* zonvie_ft_hb_font_create_impl(const uint8_t* font_bytes, size_t font_len, uint32_t pixel_size, uint32_t face_index, int copy_bytes) {
  if (!font_bytes || font_len == 0 || pixel_size == 0) return NULL;

  zonvie_ft_hb_font* f = (zonvie_ft_hb_font*)calloc(1, sizeof(*f));
  if (!f) return NULL;

  if (copy_bytes) {
    f->font_bytes_owned = (uint8_t*)malloc(font_len);
    if (!f->font_bytes_owned) { free(f); return NULL; }
    memcpy(f->font_bytes_owned, font_bytes, font_len);
    f->owns_font_bytes = 1;
  } else {
    f->font_bytes_owned = (uint8_t*)font_bytes;
    f->owns_font_bytes = 0;
  }
  f->font_len = font_len;

  if (FT_Init_FreeType(&f->ft_lib) != 0) goto fail;

  // IMPORTANT: use face_index (TTC / collection face index)
  if (FT_New_Memory_Face(
        f->ft_lib,
        f->font_bytes_owned,
        (FT_Long)f->font_len,
        (FT_Long)face_index,
        &f->ft_face
      ) != 0) goto fail;

  f->pixel_size = pixel_size;

  // Use pixel size directly (already scaled by backingScale on Swift side).
  if (FT_Set_Pixel_Sizes(f->ft_face, 0, pixel_size) != 0) {
    // A bitmap-only face (CBDT/sbix colour emoji) has fixed strikes and no
    // other size: take the nearest one. The caller scales its bitmaps
    // (zonvie_ft_hb_font_strike_px).
    if (!FT_HAS_FIXED_SIZES(f->ft_face) || f->ft_face->num_fixed_sizes <= 0) goto fail;
    int best = 0;
    long best_diff = -1;
    for (int i = 0; i < f->ft_face->num_fixed_sizes; i++) {
      long ppem = f->ft_face->available_sizes[i].y_ppem >> 6;
      long diff = ppem > (long)pixel_size ? ppem - (long)pixel_size : (long)pixel_size - ppem;
      if (best_diff < 0 || diff < best_diff) { best = i; best_diff = diff; }
    }
    if (FT_Select_Size(f->ft_face, best) != 0) goto fail;
    f->strike_px = (uint32_t)(f->ft_face->available_sizes[best].y_ppem >> 6);
  }

  f->hb_font = hb_ft_font_create_referenced(f->ft_face);
  if (!f->hb_font) goto fail;

  // Make HarfBuzz positions come out in 26.6 pixel units: the strike's for a
  // fixed-size face, so they match its bitmaps.
  const uint32_t scale_px = f->strike_px ? f->strike_px : pixel_size;
  hb_font_set_scale(f->hb_font, (int)(scale_px * 64), (int)(scale_px * 64));
  hb_ft_font_set_load_flags(f->hb_font, FT_LOAD_DEFAULT);
  // EXPERIMENT (H6): how hb_shape obtains advances. ZONVIE_EXP_HB_ADV=nohint
  // loads unhinted outlines; =ot reads hmtx through hb-ot instead of FreeType.
  {
    const char* v = getenv("ZONVIE_EXP_HB_ADV");
    if (v && strcmp(v, "nohint") == 0) {
      hb_ft_font_set_load_flags(f->hb_font, FT_LOAD_DEFAULT | FT_LOAD_NO_HINTING);
    } else if (v && strcmp(v, "ot") == 0 && f->strike_px == 0) {
      hb_ot_font_set_funcs(f->hb_font);
    }
  }

  f->hb_buf = hb_buffer_create();
  if (!f->hb_buf) goto fail;

  refresh_ascii_tables(f);

  return f;

fail:
  zonvie_ft_hb_font_destroy(f);
  return NULL;
}

uint32_t zonvie_ft_hb_font_strike_px(const zonvie_ft_hb_font* f) {
  return f ? f->strike_px : 0;
}

zonvie_ft_hb_font* zonvie_ft_hb_font_create(const uint8_t* font_bytes, size_t font_len, uint32_t pixel_size, uint32_t face_index) {
  return zonvie_ft_hb_font_create_impl(font_bytes, font_len, pixel_size, face_index, 1);
}

zonvie_ft_hb_font* zonvie_ft_hb_font_create_borrowed(const uint8_t* font_bytes, size_t font_len, uint32_t pixel_size, uint32_t face_index) {
  return zonvie_ft_hb_font_create_impl(font_bytes, font_len, pixel_size, face_index, 0);
}

void zonvie_ft_hb_font_set_features(zonvie_ft_hb_font* f, const zonvie_font_feature* features, size_t count) {
  if (!f) return;
  size_t n = count < ZONVIE_MAX_FONT_FEATURES ? count : ZONVIE_MAX_FONT_FEATURES;
  f->feature_count = n;
  for (size_t i = 0; i < n; i++) {
    f->features[i].tag = HB_TAG(features[i].tag[0], features[i].tag[1],
                                 features[i].tag[2], features[i].tag[3]);
    f->features[i].value = (uint32_t)features[i].value;
    f->features[i].start = 0;
    f->features[i].end = (unsigned int)-1;
  }
  refresh_ascii_tables(f);
}

// Shared by set_variations (integer values) and set_variation_axes (fractional
// values): exactly one of `ints` / `floats` is non-NULL.
static void apply_variations(zonvie_ft_hb_font* f, const zonvie_font_feature* ints,
                             const zonvie_font_axis* floats, size_t count) {
  if (!f || !f->ft_face || !f->hb_font) return;

  // Query available variation axes from the font's fvar table.
  FT_MM_Var* mm_var = NULL;
  if (FT_Get_MM_Var(f->ft_face, &mm_var) != 0 || !mm_var) return;

  FT_UInt num_axes = mm_var->num_axis;
  if (num_axes == 0) { FT_Done_MM_Var(f->ft_lib, mm_var); return; }

  // Start with default axis values.
  FT_Fixed coords[32];
  if (num_axes > 32) num_axes = 32;
  for (FT_UInt a = 0; a < num_axes; a++) {
    coords[a] = mm_var->axis[a].def;
  }

  // Override axes that match input tags. The input is only indexed, so it has
  // no length cap (a CoreText instance's axes plus the user's entries).
  int any_matched = 0;
  for (size_t i = 0; i < count; i++) {
    const char* t = ints ? ints[i].tag : floats[i].tag;
    FT_ULong input_tag = FT_MAKE_TAG(t[0], t[1], t[2], t[3]);
    for (FT_UInt a = 0; a < num_axes; a++) {
      if (mm_var->axis[a].tag == input_tag) {
        // Convert design coordinate to FT_Fixed 16.16 and clamp to axis range.
        // Use multiplication instead of left-shift to avoid UB on negative values.
        FT_Fixed val = ints
            ? (FT_Fixed)((FT_Long)ints[i].value * 65536L)
            : (FT_Fixed)((double)floats[i].value * 65536.0);
        if (val < mm_var->axis[a].minimum) val = mm_var->axis[a].minimum;
        if (val > mm_var->axis[a].maximum) val = mm_var->axis[a].maximum;
        coords[a] = val;
        any_matched = 1;
        break;
      }
    }
  }

  if (count == 0 || any_matched) {
    FT_Set_Var_Design_Coordinates(f->ft_face, num_axes, coords);

    // Re-apply pixel size so that FreeType recalculates size metrics
    // (ascender, descender, advances) for the new variation coordinates.
    // Without this, face->size->metrics retains stale values from the
    // pre-variation FT_Set_Pixel_Sizes call.
    FT_Set_Pixel_Sizes(f->ft_face, 0, f->pixel_size);

    hb_ft_font_changed(f->hb_font);
    hb_font_set_scale(f->hb_font,
                      (int)(f->pixel_size * 64),
                      (int)(f->pixel_size * 64));
    {
      // EXPERIMENT (H6): hb_ft_font_changed does not reach a font whose
      // funcs were replaced, so hand hb-ot the instance directly.
      const char* v = getenv("ZONVIE_EXP_HB_ADV");
      if (v && strcmp(v, "ot") == 0 && f->strike_px == 0) {
        float design[32];
        for (FT_UInt a = 0; a < num_axes; a++) design[a] = (float)coords[a] / 65536.0f;
        hb_font_set_var_coords_design(f->hb_font, design, num_axes);
      }
    }

    // Advances (e.g. under wdth) belong to the new instance.
    refresh_ascii_tables(f);
  }

  FT_Done_MM_Var(f->ft_lib, mm_var);
}

void zonvie_ft_hb_font_set_variations(zonvie_ft_hb_font* f, const zonvie_font_feature* variations, size_t count) {
  apply_variations(f, variations, NULL, count);
}

void zonvie_ft_hb_font_set_variation_axes(zonvie_ft_hb_font* f, const zonvie_font_axis* axes, size_t count) {
  apply_variations(f, NULL, axes, count);
}

size_t zonvie_ft_hb_font_get_variation_axes(zonvie_ft_hb_font* f, zonvie_font_axis* out, size_t cap) {
  if (!f || !f->ft_face || !out || cap == 0) return 0;
  FT_MM_Var* mm_var = NULL;
  if (FT_Get_MM_Var(f->ft_face, &mm_var) != 0 || !mm_var) return 0;
  FT_UInt num_axes = mm_var->num_axis;
  if (num_axes > 32) num_axes = 32;
  FT_Fixed coords[32];
  size_t n = 0;
  if (num_axes > 0 && FT_Get_Var_Design_Coordinates(f->ft_face, num_axes, coords) == 0) {
    for (FT_UInt a = 0; a < num_axes && n < cap; a++, n++) {
      const FT_ULong tag = mm_var->axis[a].tag;
      out[n].tag[0] = (char)((tag >> 24) & 0xff);
      out[n].tag[1] = (char)((tag >> 16) & 0xff);
      out[n].tag[2] = (char)((tag >> 8) & 0xff);
      out[n].tag[3] = (char)(tag & 0xff);
      out[n].value = (float)((double)coords[a] / 65536.0);
    }
  }
  FT_Done_MM_Var(f->ft_lib, mm_var);
  return n;
}

void zonvie_ft_hb_font_set_lcd(zonvie_ft_hb_font* f, int on) {
  if (!f) return;
  f->lcd = on != 0;
  // ClearType-style FIR filtering. A FreeType built with Harmony LCD only
  // rejects this and filters by its own layout, which is as good.
  if (f->lcd) FT_Library_SetLcdFilter(f->ft_lib, FT_LCD_FILTER_DEFAULT);
}

void zonvie_ft_hb_font_set_synthetic(zonvie_ft_hb_font* f, int bold, int oblique) {
  if (!f) return;
  f->synth_bold = bold != 0;
  f->synth_oblique = oblique != 0;
}

// The simulated styles, applied to a loaded outline before it is rendered.
// The advance stays the face's: the grid lays cells out by it.
static void apply_synthetic(zonvie_ft_hb_font* f) {
  FT_GlyphSlot g = f->ft_face->glyph;
  if (g->format != FT_GLYPH_FORMAT_OUTLINE) return;
  const FT_Vector advance = g->advance;
  if (f->synth_oblique) FT_GlyphSlot_Oblique(g);
  if (f->synth_bold) FT_GlyphSlot_Embolden(g);
  g->advance = advance;
}

void zonvie_ft_hb_font_destroy(zonvie_ft_hb_font* f) {
  if (!f) return;

  if (f->hb_buf) hb_buffer_destroy(f->hb_buf);
  if (f->hb_font) hb_font_destroy(f->hb_font);

  if (f->ft_face) FT_Done_Face(f->ft_face);
  if (f->ft_lib) FT_Done_FreeType(f->ft_lib);

  if (f->owns_font_bytes && f->font_bytes_owned) free(f->font_bytes_owned);
  free(f);
}

size_t zonvie_hb_shape_utf32(
    zonvie_ft_hb_font* f,
    const uint32_t* scalars,
    size_t scalar_count,
    uint32_t* out_glyph_ids,
    uint32_t* out_clusters,
    int32_t* out_x_advance,
    int32_t* out_y_advance,
    int32_t* out_x_offset,
    int32_t* out_y_offset,
    size_t out_cap,
    int32_t* out_font_ascender,
    int32_t* out_font_descender,
    int32_t* out_font_height
) {
  if (!f || !f->hb_font || !f->hb_buf) return 0;

  // NEW: export font v-metrics (26.6 px) if requested.
  if (f->ft_face && f->ft_face->size) {
    FT_Size_Metrics m = f->ft_face->size->metrics;
    if (out_font_ascender)  *out_font_ascender  = (int32_t)m.ascender;   // 26.6 px
    if (out_font_descender) *out_font_descender = (int32_t)m.descender;  // typically negative
    if (out_font_height)    *out_font_height    = (int32_t)m.height;     // includes line gap
  }

  // Allow "metrics-only" call: no shaping.
  if (!scalars || scalar_count == 0 || out_cap == 0) return 0;

  hb_buffer_clear_contents(f->hb_buf);
  hb_buffer_add_codepoints(f->hb_buf, scalars, (int)scalar_count, 0, (int)scalar_count);
  hb_buffer_guess_segment_properties(f->hb_buf);

  hb_shape(f->hb_font, f->hb_buf,
           f->feature_count > 0 ? f->features : NULL,
           (unsigned int)f->feature_count);

  unsigned int glyph_count = 0;
  hb_glyph_info_t* infos = hb_buffer_get_glyph_infos(f->hb_buf, &glyph_count);
  hb_glyph_position_t* poss = hb_buffer_get_glyph_positions(f->hb_buf, &glyph_count);

  if (glyph_count > out_cap) {
    return (size_t)glyph_count; // signal "needed"
  }

  // RTL runs (Arabic/Hebrew via guess_segment_properties) come back in
  // VISUAL order with descending cluster values. The core's cluster walker
  // assumes monotonically ascending clusters (it computes next - this and
  // indexes the scalar run with it), so emit backward runs reversed into
  // logical order. Glyph forms (joining, marks) are already resolved by the
  // shaper; only the output order changes. Bidi visual reordering is the
  // application's (nvim's) concern, not the grid renderer's.
  const int backward = HB_DIRECTION_IS_BACKWARD(hb_buffer_get_direction(f->hb_buf));
  for (unsigned int i = 0; i < glyph_count; i++) {
    const unsigned int src = backward ? (glyph_count - 1 - i) : i;
    out_glyph_ids[i] = infos[src].codepoint;
    if (out_clusters) out_clusters[i] = infos[src].cluster;
    out_x_advance[i] = poss[src].x_advance;
    out_y_advance[i] = poss[src].y_advance;
    out_x_offset[i]  = poss[src].x_offset;
    out_y_offset[i]  = poss[src].y_offset;
  }
  return (size_t)glyph_count;
}

int zonvie_ft_render_glyph(
    zonvie_ft_hb_font* f,
    uint32_t glyph_id,
    const uint8_t** out_buffer,
    int* out_width,
    int* out_height,
    int* out_pitch,
    int* out_left,
    int* out_top,
    int32_t* out_advance_x_26_6
) {
  if (!f || !f->ft_face) return -1;

  if (FT_Load_Glyph(f->ft_face, glyph_id, FT_LOAD_DEFAULT) != 0) return -2;
  apply_synthetic(f);
  if (FT_Render_Glyph(f->ft_face->glyph, FT_RENDER_MODE_NORMAL) != 0) return -3;

  FT_GlyphSlot g = f->ft_face->glyph;
  FT_Bitmap* bm = &g->bitmap;

  if (out_buffer) *out_buffer = (const uint8_t*)bm->buffer;
  if (out_width)  *out_width  = (int)bm->width;
  if (out_height) *out_height = (int)bm->rows;
  if (out_pitch)  *out_pitch  = (int)bm->pitch;
  if (out_left)   *out_left   = (int)g->bitmap_left;
  if (out_top)    *out_top    = (int)g->bitmap_top;
  if (out_advance_x_26_6) *out_advance_x_26_6 = (int32_t)g->advance.x;

  return 0;
}

int zonvie_ft_render_glyph_color(
    zonvie_ft_hb_font* f,
    uint32_t glyph_id,
    const uint8_t** out_buffer,
    int* out_width,
    int* out_height,
    int* out_pitch,
    int* out_left,
    int* out_top,
    int32_t* out_advance_x_26_6,
    int* out_bytes_per_pixel
) {
  if (!f || !f->ft_face) return -1;

  // Try color rendering first (FT_LOAD_COLOR enables BGRA for color emoji)
  if (FT_Load_Glyph(f->ft_face, glyph_id, FT_LOAD_COLOR) != 0) return -2;
  apply_synthetic(f);
  // A color glyph is already a bitmap, which no render mode changes.
  if (FT_Render_Glyph(f->ft_face->glyph, f->lcd ? FT_RENDER_MODE_LCD : FT_RENDER_MODE_NORMAL) != 0) return -3;

  FT_GlyphSlot g = f->ft_face->glyph;
  FT_Bitmap* bm = &g->bitmap;

  if (out_buffer) *out_buffer = (const uint8_t*)bm->buffer;
  // LCD coverage holds three samples (R, G, B) per pixel.
  const int lcd = bm->pixel_mode == FT_PIXEL_MODE_LCD;
  if (out_width)  *out_width  = (int)(lcd ? bm->width / 3 : bm->width);
  if (out_height) *out_height = (int)bm->rows;
  if (out_pitch)  *out_pitch  = (int)bm->pitch;
  if (out_left)   *out_left   = (int)g->bitmap_left;
  if (out_top)    *out_top    = (int)g->bitmap_top;
  if (out_advance_x_26_6) *out_advance_x_26_6 = (int32_t)g->advance.x;

  // Report pixel format: BGRA (4 bpp) for color emoji, gray (1 bpp) for outline glyphs
  if (out_bytes_per_pixel) {
    if (bm->pixel_mode == FT_PIXEL_MODE_BGRA) {
      *out_bytes_per_pixel = 4;
    } else if (lcd) {
      *out_bytes_per_pixel = 3;
    } else {
      *out_bytes_per_pixel = 1;
    }
  }

  return 0;
}

int zonvie_ft_hb_get_ascii_glyph_ids(zonvie_ft_hb_font* f, uint32_t* out_glyph_ids) {
  ensure_ascii_tables(f);
  if (!f || !f->ascii_tables_valid || !out_glyph_ids) return 0;
  memcpy(out_glyph_ids, f->ascii_glyph_ids, sizeof(f->ascii_glyph_ids));
  return 1;
}

int zonvie_ft_hb_get_ascii_x_advances(zonvie_ft_hb_font* f, int32_t* out_x_advances) {
  ensure_ascii_tables(f);
  if (!f || !f->ascii_tables_valid || !out_x_advances) return 0;
  memcpy(out_x_advances, f->ascii_x_advances, sizeof(f->ascii_x_advances));
  return 1;
}

int zonvie_ft_hb_get_ascii_lig_triggers(zonvie_ft_hb_font* f, uint8_t* out_lig_triggers) {
  ensure_ascii_tables(f);
  if (!f || !f->ascii_tables_valid || !out_lig_triggers) return 0;
  memcpy(out_lig_triggers, f->ascii_lig_triggers, sizeof(f->ascii_lig_triggers));
  return 1;
}
