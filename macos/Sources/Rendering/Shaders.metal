#include <metal_stdlib>
using namespace metal;

// Decoration flags (must match ZONVIE_DECO_* in zonvie_core.h)
#define DECO_UNDERCURL     (1u << 0)
#define DECO_UNDERLINE     (1u << 1)
#define DECO_UNDERDOUBLE   (1u << 2)
#define DECO_UNDERDOTTED   (1u << 3)
#define DECO_UNDERDASHED   (1u << 4)
#define DECO_STRIKETHROUGH (1u << 5)
#define DECO_CURSOR        (1u << 6)
#define DECO_SCROLLABLE    (1u << 7)
#define DECO_OVERLINE      (1u << 8)
#define DECO_GLOW          (1u << 9)
#define DECO_COLOR_EMOJI   (1u << 10)
// Block elements the core fills geometrically. They are foreground text, so
// they belong in the glyph pass at full alpha like any other glyph, not in
// the background pass where backgroundAlpha would fade them.
#define DECO_SOLID_GLYPH   (1u << 11)
// Box-drawing glyph on the default grid (window separators): fades in over
// DrawableSize.separatorFadePx from the surface top.
#define DECO_SEPARATOR     (1u << 12)
// Background of a float layer whose highlight has a blend: color.a is the
// alpha it composites over the layers beneath with. Every other background's
// alpha is a transport value the passes below ignore. Not a visual
// decoration: it stays out of DECO_VISUAL_MASK.
#define DECO_BLEND_BG      (1u << 13)

// Mask for visual decoration flags (excludes transport-only flags like SCROLLABLE)
#define DECO_VISUAL_MASK (DECO_UNDERCURL | DECO_UNDERLINE | DECO_UNDERDOUBLE | DECO_UNDERDOTTED | DECO_UNDERDASHED | DECO_STRIKETHROUGH | DECO_CURSOR | DECO_OVERLINE | DECO_SOLID_GLYPH)

struct VertexIn {
    float2 position [[attribute(0)]];
    float2 texCoord [[attribute(1)]];
    float4 color    [[attribute(2)]];
    int grid_id [[attribute(3)]];  // grid_id for smooth scrolling
    uint deco_flags [[attribute(4)]];  // decoration flags
    float deco_phase [[attribute(5)]];  // phase for undercurl
};

struct VSOut {
    float4 position [[position]];
    float2 uv;
    float4 color;
    float content_top_y;    // Content area top bound in NDC (for clipping)
    float content_bottom_y; // Content area bottom bound in NDC (for clipping)
    float was_content;      // 1.0 if this vertex was in content area (scrollable), 0.0 if margin
    float scroll_z;         // zindex of the scrolled grid this vertex belongs to (0 for windows);
                            // only meaningful when was_content > 0.5
    uint deco_flags;        // decoration flags
    float deco_phase;       // phase for undercurl
};

// Scroll offset for smooth scrolling (per grid)
struct ScrollOffset {
    int grid_id;
    float offset_y;         // Y offset in NDC
    float content_top_y;    // Top Y of scrollable content (below margin top), in NDC
    float content_bottom_y; // Bottom Y of scrollable content (above margin bottom), in NDC
    int move_all;           // 1 = translate every vertex of this grid (ignore DECO_SCROLLABLE);
                            // used for float windows that move bodily with their parent's scroll
    int pin_edges;          // 1 = stretch the edge row's background across the gap the offset
                            // opens. 0 when a retained row already covers that gap with its own
                            // background, which the stretch would otherwise paint over.
    int zindex;             // The scrolled grid's zindex (0 for windows, > 0 for floats).
                            // Carried to the fragment stage so the fixed-float guard only
                            // discards scrolled content under a STRICTLY higher-z fixed float
                            // — a float scrolling above its own backdrop must keep drawing.
};

// Maps one layer's incoming vertex space to clip space. The core emits row
// vertices in grid-local pixels (origin top-left, +y down), so the surface
// binds scale = (2/extent_w, -2/extent_h) and offset = (-1, +1). Everything
// downstream of the multiply -- row translation, scroll offsets, edge pinning
// -- stays in NDC and is unchanged by this.
struct LayerTransform {
    float2 scale;
    float2 offset;
};

// Drawable size for NDC conversion in fragment shader
struct DrawableSize {
    float width;
    float height;
    // Height of window chrome over the grid top; 0 leaves separators alone.
    float separatorFadePx;
    // Where the space the scroll clip bounds and the fixed-float mask are
    // given in starts on the render target. Zero when the pass draws that
    // space at the target's own origin.
    float clipOriginX;
    float clipOriginY;
};

// Alpha factor for a DECO_SEPARATOR glyph: 0 at the surface top, 1 below the
// chrome, so a separator reaching under the titlebar does not start abruptly.
static inline float separatorFade(VSOut in, constant DrawableSize& drawableSize) {
    if ((in.deco_flags & DECO_SEPARATOR) == 0u || drawableSize.separatorFadePx <= 0.0) {
        return 1.0;
    }
    return smoothstep(0.0, drawableSize.separatorFadePx, in.position.y);
}

vertex VSOut vs_main(VertexIn in [[stage_in]],
                     constant ScrollOffset* scrollOffsets [[buffer(1)]],
                     constant uint& scrollOffsetCount [[buffer(2)]],
                     constant float& rowTranslationY [[buffer(3)]],
                     constant LayerTransform& layer [[buffer(4)]]) {
    VSOut o;
    // Row translation is in the same grid-local pixels the vertices arrive in:
    // it moves a row-slot's vertices to the row they must appear at after a
    // row-shift hint remapped the slots without rewriting them. Applying it
    // before the transform also means the scroll boundary pin checks below
    // compare against the logical row position, not the source row position;
    // without that, remapped rows fail the content_top_y / content_bottom_y
    // test during smooth scrolling and edge rows are clipped instead of
    // stretched.
    float2 pos_px = in.position;
    pos_px.y += rowTranslationY;

    // Grid-local pixels -> NDC. Everything below this line works in NDC.
    float2 pos = pos_px * layer.scale + layer.offset;

    // Default: no clipping needed (content bounds cover entire screen)
    o.content_top_y = 2.0;     // Above screen
    o.content_bottom_y = -2.0; // Below screen
    o.was_content = 0.0;
    o.scroll_z = 0.0;

    // scrollOffsets is sorted by grid_id on the CPU. Binary search keeps this
    // per-vertex lookup bounded when many windows/floats scroll together.
    uint matchIndex = scrollOffsetCount;
    if (scrollOffsetCount == 1u) {
        // One scrolled grid is the common case; avoid doing both the
        // lower-bound comparison and the equality check for one entry.
        if (scrollOffsets[0].grid_id == in.grid_id) matchIndex = 0u;
    } else if (scrollOffsetCount > 1u) {
        uint lo = 0u;
        uint hi = scrollOffsetCount;
        while (lo < hi) {
            uint mid = lo + ((hi - lo) >> 1u);
            if (scrollOffsets[mid].grid_id < in.grid_id) {
                lo = mid + 1u;
            } else {
                hi = mid;
            }
        }
        if (lo < scrollOffsetCount && scrollOffsets[lo].grid_id == in.grid_id) {
            matchIndex = lo;
        }
    }

    // Apply the matching offset using DECO_SCROLLABLE rather than
    // position-based bounds. The core sets the flag on content rows (not
    // margins), avoiding quad deformation when glyphs cross cell boundaries.
    if (matchIndex < scrollOffsetCount) {
        constant ScrollOffset& scroll = scrollOffsets[matchIndex];
        // Pass content bounds to fragment shader for clipping
        o.content_top_y = scroll.content_top_y;
        o.content_bottom_y = scroll.content_bottom_y;

        // Float windows (move_all) translate as a whole, including their border
        // rows which are viewport-margin rows and therefore lack DECO_SCROLLABLE.
        bool move_all = scroll.move_all != 0;

        // Scroll vertices flagged as scrollable (content area, not margins), or
        // every vertex when move_all is set.
        if (move_all || (in.deco_flags & DECO_SCROLLABLE)) {
            float offset = scroll.offset_y;

            // Check if this is a plain background quad (uv.x < 0, no deco/cursor flags).
            // Check visual decoration flags; if none set → plain background.
            bool is_plain_bg = (in.texCoord.x < 0.0) && ((in.deco_flags & DECO_VISUAL_MASK) == 0);

            // move_all grids translate uniformly (no edge pinning): their content
            // bounds span the screen so nothing is clipped, and the whole float
            // including margins must shift together.
            if (is_plain_bg && !move_all && scroll.pin_edges != 0) {
                // Background quads at content area edges: keep the boundary vertex
                // pinned so the edge row stretches to fill the gap left by scrolling.
                // This prevents transparent gaps at top/bottom during smooth scroll.
                // Glyph/decoration vertices always scroll uniformly (no deformation).
                if (offset > 0.0) {
                    // Scrolling up: gap at bottom → pin bottom-boundary vertex
                    bool at_bottom = abs(pos.y - scroll.content_bottom_y) < 0.001;
                    if (!at_bottom) {
                        pos.y += offset;
                    }
                } else if (offset < 0.0) {
                    // Scrolling down: gap at top → pin top-boundary vertex
                    bool at_top = abs(pos.y - scroll.content_top_y) < 0.001;
                    if (!at_top) {
                        pos.y += offset;
                    }
                }
            } else {
                // Glyph/decoration: uniform scroll (no deformation)
                pos.y += offset;
            }
            // 2.0 marks bodily-moved float content (move_all); 1.0 marks
            // window-scrolled content. The fixed-float bleed guard compares
            // scroll_z against each mask rect's z, so content is only
            // discarded under a strictly higher fixed float.
            o.was_content = move_all ? 2.0 : 1.0;
            o.scroll_z = (float)scroll.zindex;
        }
    }

    o.position = float4(pos, 0.0, 1.0);
    o.uv = in.texCoord;
    o.color = in.color;
    o.deco_flags = in.deco_flags;
    o.deco_phase = in.deco_phase;
    return o;
}

// Exact union of fixed-float rectangles in drawable pixel coordinates. Bands
// are disjoint and sorted top-to-bottom. Each band points at a disjoint,
// left-to-right interval slice. Where fixed floats overlap, the interval is
// split at their x edges and each segment carries the MAX zindex of the
// rects covering it, so the per-fragment z test below stays a single lookup.
struct FixedFloatBand {
    float top;
    float bottom;
    uint interval_start;
    uint interval_count;
};

struct FixedFloatInterval {
    float x0;
    float x1;
    float z;   // max zindex of the fixed floats covering this segment
};

// Two-level binary search: O(log bands + log intervals), replacing the old
// O(floats) test executed for every fragment (and for both blur passes).
// Returns true when the pixel lies inside a fixed float whose zindex is
// STRICTLY greater than scroll_z (the scrolled grid's own zindex): scrolled
// content only yields to fixed floats stacked above it, never to those it is
// drawn over (e.g. a float scrolling above its own backdrop).
static inline bool insideFixedFloatAbove(float pixel_x, float pixel_y, float scroll_z,
                                         constant FixedFloatBand* bands, uint band_count,
                                         constant FixedFloatInterval* intervals) {
    // Bands are sorted by top and disjoint (buildSurfaceFixedFloatMask), so a
    // pixel outside their combined y range would end the search with false.
    if (band_count == 0u || pixel_y < bands[0].top || pixel_y > bands[band_count - 1u].bottom) {
        return false;
    }
    uint lo = 0u;
    uint hi = band_count;
    while (lo < hi) {
        uint mid = lo + ((hi - lo) >> 1u);
        constant FixedFloatBand& band = bands[mid];
        if (pixel_y < band.top) {
            hi = mid;
        } else if (pixel_y > band.bottom) {
            lo = mid + 1u;
        } else {
            uint xlo = band.interval_start;
            uint xhi = xlo + band.interval_count;
            while (xlo < xhi) {
                uint xmid = xlo + ((xhi - xlo) >> 1u);
                constant FixedFloatInterval& interval = intervals[xmid];
                if (pixel_x < interval.x0) {
                    xhi = xmid;
                } else if (pixel_x > interval.x1) {
                    xlo = xmid + 1u;
                } else {
                    return interval.z > scroll_z;
                }
            }
            return false;
        }
    }
    return false;
}

// Discard a scrolled-content fragment that has moved out of its grid's content
// band, or under a fixed float stacked above it. ps_main, ps_background,
// ps_glyph and ps_unified_blur each carried a verbatim copy of this block.
// discard_fragment() does not return from the fragment function in MSL, so
// hoisting the block into a helper leaves the callers' control flow unchanged.
static inline void clipScrolledContent(VSOut in, constant DrawableSize& drawableSize,
                                       constant FixedFloatBand* fixedFloatBands,
                                       uint fixedFloatBandCount,
                                       constant FixedFloatInterval* fixedFloatIntervals) {
    if (in.was_content <= 0.5) {
        return;
    }
    // The fragment position is in render-target pixels; the bounds and the
    // mask are in the space that starts at clipOrigin.
    float2 pixel = in.position.xy - float2(drawableSize.clipOriginX, drawableSize.clipOriginY);
    // Convert fragment position from screen coords to NDC: screen.y is in
    // pixels from top, NDC.y goes from +1 (top) to -1 (bottom).
    float ndc_y = 1.0 - (pixel.y / drawableSize.height) * 2.0;
    if (ndc_y > in.content_top_y || ndc_y < in.content_bottom_y) {
        discard_fragment();
    }
    // Scrolled content must not bleed over a fixed float stacked above it. The
    // guard compares the scrolled grid's zindex (scroll_z, 0 for windows)
    // against the mask segment's z, so a float scrolling above a lower fixed
    // float (e.g. its own backdrop) keeps drawing.
    if (fixedFloatBandCount > 0u) {
        if (insideFixedFloatAbove(pixel.x, pixel.y, in.scroll_z, fixedFloatBands, fixedFloatBandCount, fixedFloatIntervals)) {
            discard_fragment();
        }
    }
}

fragment float4 ps_main(VSOut in [[stage_in]],
                        texture2d<float> tex [[texture(0)]],
                        sampler samp [[sampler(0)]],
                        constant DrawableSize& drawableSize [[buffer(0)]],
                        constant float& backgroundAlpha [[buffer(1)]],
                        constant uint& cursorBlinkVisible [[buffer(2)]],
                        constant FixedFloatBand* fixedFloatBands [[buffer(3)]],
                        constant uint& fixedFloatBandCount [[buffer(4)]],
                        constant FixedFloatInterval* fixedFloatIntervals [[buffer(5)]]) {

    // Discard cursor vertices when cursor blink is off
    if ((in.deco_flags & DECO_CURSOR) && cursorBlinkVisible == 0) {
        discard_fragment();
    }

    // Clip scrolled content that ends up in margin area
    clipScrolledContent(in, drawableSize, fixedFloatBands, fixedFloatBandCount, fixedFloatIntervals);

    // Background quad marker: uv.x < 0 means "solid color" or decoration
    // For decorations, uv.y contains the local Y position within the quad (0.0 at top, 1.0 at bottom)
    if (in.uv.x < 0.0) {
        // Handle decorations (keep full alpha for decorations like underlines)
        // Check visual decoration flags (excludes transport-only SCROLLABLE flag).
        if ((in.deco_flags & DECO_VISUAL_MASK) != 0) {
            // Undercurl: sine wave
            if (in.deco_flags & DECO_UNDERCURL) {
                float wave_freq = 3.14159265 * 2.0;  // One full wave per cell
                float wave_amp = 0.35;  // Normalized amplitude (0-1 range for quad height)
                float cell_width = 8.0;

                // Calculate wave x position
                float wave_x = (in.position.x / cell_width) + in.deco_phase;
                float wave_y = sin(wave_x * wave_freq) * wave_amp;

                // Local Y from UV (0.0 at top, 1.0 at bottom), wave center at 0.5
                float local_y = in.uv.y;
                float wave_center = 0.5 + wave_y;
                float dist = abs(local_y - wave_center);

                // Line thickness ~0.25 in normalized coordinates
                if (dist > 0.25) {
                    discard_fragment();
                }
                float alpha = 1.0 - smoothstep(0.0, 0.25, dist);
                return float4(in.color.rgb, in.color.a * alpha);
            }

            // Underdotted: dotted pattern
            if (in.deco_flags & DECO_UNDERDOTTED) {
                float x_mod = fmod(in.position.x, 4.0);
                if (x_mod >= 2.0) {
                    discard_fragment();
                }
                return in.color;
            }

            // Underdashed: dashed pattern
            if (in.deco_flags & DECO_UNDERDASHED) {
                float x_mod = fmod(in.position.x, 8.0);
                if (x_mod >= 5.0) {
                    discard_fragment();
                }
                return in.color;
            }

            // Underdouble: two parallel lines
            if (in.deco_flags & DECO_UNDERDOUBLE) {
                float local_y = in.uv.y;  // 0.0 at top, 1.0 at bottom
                // Draw two lines: one at ~0.2 and one at ~0.8 of the quad height
                float line1_center = 0.2;
                float line2_center = 0.8;
                float line_thickness = 0.15;

                float dist1 = abs(local_y - line1_center);
                float dist2 = abs(local_y - line2_center);

                // Keep pixel if it's close to either line
                if (dist1 > line_thickness && dist2 > line_thickness) {
                    discard_fragment();
                }
                return in.color;
            }

            // Underline, strikethrough: solid line
            return in.color;
        }

        // A blended float background composites over what is beneath through
        // this pipeline's straight-alpha `over`. The band being repainted
        // redrew those layers first, so it lands on them exactly once.
        if (in.deco_flags & DECO_BLEND_BG) {
            return float4(in.color.rgb, in.color.a);
        }
        // Regular solid color (background)
        // When blur is disabled (backgroundAlpha >= 1.0), force opaque rendering
        if (backgroundAlpha >= 1.0) {
            return float4(in.color.rgb, 1.0);
        }
        // Premultiplied, as in ps_background: a colour kept at alpha 0 is added
        // over the backdrop a second time and haloes glyph edges.
        if (backgroundAlpha <= 0.0) {
            return float4(0.0);
        }
        // Blur enabled: use config opacity directly (ignore Zig-side alpha)
        return float4(in.color.rgb, backgroundAlpha);
    }

    // Do not flip V here (causes vertical flip)
    float2 uv = in.uv;

    // Color emoji: the atlas stores CG-rasterized PREMULTIPLIED RGBA, but
    // this pipeline blends with straight-alpha factors (srcAlpha,
    // 1-srcAlpha). Unpremultiply here so alpha is not applied twice
    // (double-multiply darkens antialiased emoji edges).
    if (in.deco_flags & DECO_COLOR_EMOJI) {
        float4 emoji = tex.sample(samp, uv);
        return float4(saturate(emoji.rgb / max(emoji.a, 1e-4)), emoji.a);
    }

    // Grayscale glyph: RGBA atlas stores coverage in .r (all channels equal)
    float cov = tex.sample(samp, uv).r;

    // Multiply alpha by coverage (text keeps full alpha)
    return float4(in.color.rgb, in.color.a * cov * separatorFade(in, drawableSize));
}

// ============================================================================
// 2-Pass Rendering Shaders for Blur Support
// ============================================================================
// Problem: When using .load with semi-transparent backgrounds (alpha=0.7),
// standard alpha blending causes ghosting: newBg * 0.7 + oldContent * 0.3
//
// Solution: Separate background and glyph rendering into two passes:
// - Pass 1 (ps_background): Draw backgrounds with overwrite blending (one, zero)
// - Pass 2 (ps_glyph): Draw glyphs with standard alpha blending
// ============================================================================

/// Background-only fragment shader.
/// Draws background quads (uv.x < 0) and discards glyphs/decorations.
/// Used with overwrite blending (one, zero) to avoid ghosting.
fragment float4 ps_background(VSOut in [[stage_in]],
                               texture2d<float> tex [[texture(0)]],
                               sampler samp [[sampler(0)]],
                               constant DrawableSize& drawableSize [[buffer(0)]],
                               constant float& backgroundAlpha [[buffer(1)]],
                               constant FixedFloatBand* fixedFloatBands [[buffer(3)]],
                               constant uint& fixedFloatBandCount [[buffer(4)]],
                               constant FixedFloatInterval* fixedFloatIntervals [[buffer(5)]]) {

    // Clip scrolled content in margin area (same as ps_main)
    clipScrolledContent(in, drawableSize, fixedFloatBands, fixedFloatBandCount, fixedFloatIntervals);

    // Discard glow quads (rendered in glyph pass, not background pass)
    if (in.deco_flags & DECO_GLOW) {
        discard_fragment();
    }

    // Only process background quads (uv.x < 0 and no visual decoration flags)
    if (in.uv.x >= 0.0 || (in.deco_flags & DECO_VISUAL_MASK) != 0) {
        discard_fragment();
    }

    // A blended float background must not overwrite the layers it shows:
    // ps_glyph composites it in the blending pass.
    if (in.deco_flags & DECO_BLEND_BG) {
        discard_fragment();
    }

    // A partial redraw can load old glyph pixels. Overwrite them with a fully
    // transparent background instead of discarding, while still allowing the
    // underlying NSVisualEffectView/paddingView to show through. Premultiplied:
    // keeping the colour at alpha 0 makes CoreAnimation add it on top of the
    // backdrop again, which haloes every antialiased glyph edge.
    if (backgroundAlpha <= 0.0) {
        return float4(0.0);
    }

    // Regular solid color background
    // When blur is disabled (backgroundAlpha >= 1.0), force opaque rendering
    if (backgroundAlpha >= 1.0) {
        return float4(in.color.rgb, 1.0);
    }
    // Blur enabled: use config opacity directly (ignore Zig-side alpha)
    return float4(in.color.rgb, backgroundAlpha);
}

/// Glyph-only fragment shader.
/// Draws glyphs (uv.x >= 0) and decorations, discards plain backgrounds.
/// Used with standard alpha blending for correct antialiasing.
fragment float4 ps_glyph(VSOut in [[stage_in]],
                          texture2d<float> tex [[texture(0)]],
                          sampler samp [[sampler(0)]],
                          constant DrawableSize& drawableSize [[buffer(0)]],
                          constant float& backgroundAlpha [[buffer(1)]],
                          constant uint& cursorBlinkVisible [[buffer(2)]],
                          constant FixedFloatBand* fixedFloatBands [[buffer(3)]],
                          constant uint& fixedFloatBandCount [[buffer(4)]],
                          constant FixedFloatInterval* fixedFloatIntervals [[buffer(5)]]) {

    // Discard cursor vertices when cursor blink is off
    if ((in.deco_flags & DECO_CURSOR) && cursorBlinkVisible == 0) {
        discard_fragment();
    }

    // Clip scrolled content in margin area (same as ps_main)
    clipScrolledContent(in, drawableSize, fixedFloatBands, fixedFloatBandCount, fixedFloatIntervals);

    // The one background this pass draws: a blended float background, which
    // ps_background left alone so that it composites here instead of
    // overwriting. This pipeline's alpha factors are (one,
    // oneMinusSourceAlpha), so the alpha it leaves is that of a float over an
    // opaque window: under blur the float's own area is somewhat less
    // see-through to the desktop than ps_unified_blur makes it.
    if (in.uv.x < 0.0 && (in.deco_flags & DECO_BLEND_BG) && (in.deco_flags & DECO_VISUAL_MASK) == 0) {
        return float4(in.color.rgb, in.color.a);
    }

    // Handle decorations (underlines, undercurl, etc.)
    if (in.uv.x < 0.0 && (in.deco_flags & DECO_VISUAL_MASK) != 0) {
        // Undercurl: sine wave
        if (in.deco_flags & DECO_UNDERCURL) {
            float wave_freq = 3.14159265 * 2.0;
            float wave_amp = 0.35;
            float cell_width = 8.0;
            float wave_x = (in.position.x / cell_width) + in.deco_phase;
            float wave_y = sin(wave_x * wave_freq) * wave_amp;
            float local_y = in.uv.y;
            float wave_center = 0.5 + wave_y;
            float dist = abs(local_y - wave_center);
            if (dist > 0.25) {
                discard_fragment();
            }
            float alpha = 1.0 - smoothstep(0.0, 0.25, dist);
            return float4(in.color.rgb, in.color.a * alpha);
        }

        // Underdotted: dotted pattern
        if (in.deco_flags & DECO_UNDERDOTTED) {
            float x_mod = fmod(in.position.x, 4.0);
            if (x_mod >= 2.0) {
                discard_fragment();
            }
            return in.color;
        }

        // Underdashed: dashed pattern
        if (in.deco_flags & DECO_UNDERDASHED) {
            float x_mod = fmod(in.position.x, 8.0);
            if (x_mod >= 5.0) {
                discard_fragment();
            }
            return in.color;
        }

        // Underdouble: two parallel lines
        if (in.deco_flags & DECO_UNDERDOUBLE) {
            float local_y = in.uv.y;
            float line1_center = 0.2;
            float line2_center = 0.8;
            float line_thickness = 0.15;
            float dist1 = abs(local_y - line1_center);
            float dist2 = abs(local_y - line2_center);
            if (dist1 > line_thickness && dist2 > line_thickness) {
                discard_fragment();
            }
            return in.color;
        }

        // Underline, strikethrough: solid line
        return in.color;
    }

    // Discard plain background quads (handled by ps_background)
    if (in.uv.x < 0.0) {
        discard_fragment();
    }

    // Glyph rendering: sample from atlas
    float2 uv = in.uv;

    // Color emoji: atlas is premultiplied, pipeline blend is straight-alpha —
    // unpremultiply to avoid double-multiplying alpha (see ps_main).
    if (in.deco_flags & DECO_COLOR_EMOJI) {
        float4 emoji = tex.sample(samp, uv);
        return float4(saturate(emoji.rgb / max(emoji.a, 1e-4)), emoji.a);
    }

    // Grayscale glyph: coverage in .r
    float cov = tex.sample(samp, uv).r;
    return float4(in.color.rgb, in.color.a * cov * separatorFade(in, drawableSize));
}

// ============================================================================
// Unified single-pass shader for blur backgrounds via programmable blending
// ============================================================================
// Replaces the ps_background + ps_glyph 2-pass rendering. Tile memory access
// via [[color(0), raster_order_group(0)]] lets the fragment shader read the
// already-written pixel from the same render pass and do alpha blending in
// shader code. With pipeline blend disabled (one, zero) the output is written
// straight to the tile, matching the previous 2-pass result without doubling
// fragment shader invocations from the discard pattern of two-pass overdraw.
//
// Vertex submission order (bg → underline → glyph → strike → overline) is
// preserved by raster_order_group, so glyph/decoration fragments observe the
// already-written background color when they read the tile.
fragment float4 ps_unified_blur(VSOut in [[stage_in]],
                                 float4 current [[color(0), raster_order_group(0)]],
                                 texture2d<float> tex [[texture(0)]],
                                 sampler samp [[sampler(0)]],
                                 constant DrawableSize& drawableSize [[buffer(0)]],
                                 constant float& backgroundAlpha [[buffer(1)]],
                                 constant uint& cursorBlinkVisible [[buffer(2)]],
                                 constant FixedFloatBand* fixedFloatBands [[buffer(3)]],
                                 constant uint& fixedFloatBandCount [[buffer(4)]],
                                 constant FixedFloatInterval* fixedFloatIntervals [[buffer(5)]]) {
    // ── Common discards (apply to every quad type) ─────────────────────
    if ((in.deco_flags & DECO_CURSOR) && cursorBlinkVisible == 0) {
        discard_fragment();
    }
    clipScrolledContent(in, drawableSize, fixedFloatBands, fixedFloatBandCount, fixedFloatIntervals);

    // ── Branch by quad type ─────────────────────────────────────────────
    // - bg-only quad: uv.x < 0, no visual decoration, no glow flag
    // - decoration quad: uv.x < 0, visual decoration flag set
    // - glyph quad: uv.x >= 0 (atlas sample) — this is where every glow quad
    //   lands today, because the core only ever ORs DECO_GLOW into a glyph
    //   deco (src/core/flush.zig:2565, 2755, 2930, 3021, 3181)
    // The DECO_GLOW term below is therefore unreachable from the current core.
    // It is kept as the guard for that invariant, which lives in another
    // module: were a solid-colour glow quad ever emitted, without this term it
    // would be painted as an opaque background instead of an alpha-blended
    // layer.
    bool is_bg = (in.uv.x < 0.0)
                 && ((in.deco_flags & DECO_VISUAL_MASK) == 0)
                 && ((in.deco_flags & DECO_GLOW) == 0);

    if (is_bg) {
        // Background path: overwrite tile with new bg color (matches the
        // previous (one, zero) blend behavior of ps_background).
        float4 bg;
        if (backgroundAlpha <= 0.0) {
            // Do not preserve a loaded glyph pixel. A zero-alpha overwrite
            // remains transparent to the underlying NSVisualEffectView.
            bg = float4(0.0);
        } else if (backgroundAlpha >= 1.0) {
            bg = float4(in.color.rgb, 1.0);
        } else {
            bg = float4(in.color.rgb, backgroundAlpha);
        }
        // A blended float background moves the tile toward what the float
        // would have written opaque, by its blend alpha: the layers beneath
        // show through, and so does the window's own translucency. The band
        // being repainted rewrote the tile first, so this lands once.
        if (in.deco_flags & DECO_BLEND_BG) {
            return mix(current, bg, in.color.a);
        }
        return bg;
    }

    bool is_decoration = (in.uv.x < 0.0) && ((in.deco_flags & DECO_VISUAL_MASK) != 0);
    if (is_decoration) {
        // Compute the decoration's source color the same way ps_glyph does,
        // then manually alpha-blend onto the already-written bg tile pixel.
        float4 deco;
        if (in.deco_flags & DECO_UNDERCURL) {
            float wave_freq = 3.14159265 * 2.0;
            float wave_amp = 0.35;
            float cell_width = 8.0;
            float wave_x = (in.position.x / cell_width) + in.deco_phase;
            float wave_y = sin(wave_x * wave_freq) * wave_amp;
            float local_y = in.uv.y;
            float dist = abs(local_y - (0.5 + wave_y));
            if (dist > 0.25) {
                return current;  // outside the curve → preserve tile
            }
            float a = 1.0 - smoothstep(0.0, 0.25, dist);
            deco = float4(in.color.rgb, in.color.a * a);
        } else if (in.deco_flags & DECO_UNDERDOTTED) {
            float x_mod = fmod(in.position.x, 4.0);
            if (x_mod >= 2.0) {
                return current;
            }
            deco = in.color;
        } else if (in.deco_flags & DECO_UNDERDASHED) {
            float x_mod = fmod(in.position.x, 8.0);
            if (x_mod >= 5.0) {
                return current;
            }
            deco = in.color;
        } else if (in.deco_flags & DECO_UNDERDOUBLE) {
            float local_y = in.uv.y;
            float line_thickness = 0.15;
            float dist1 = abs(local_y - 0.2);
            float dist2 = abs(local_y - 0.8);
            if (dist1 > line_thickness && dist2 > line_thickness) {
                return current;
            }
            deco = in.color;
        } else {
            // solid line: underline / strikethrough / overline / cursor
            deco = in.color;
        }
        float a = deco.a;
        return float4(mix(current.rgb, deco.rgb, a), a + current.a * (1.0 - a));
    }

    // Glyph (or atlas-textured glow) quad: sample atlas, manual alpha blend.
    float2 uv = in.uv;
    float4 src;
    if (in.deco_flags & DECO_COLOR_EMOJI) {
        // Atlas is premultiplied; the manual mix() below applies straight
        // alpha — unpremultiply to avoid double-multiplying (see ps_main).
        float4 emoji = tex.sample(samp, uv);
        src = float4(saturate(emoji.rgb / max(emoji.a, 1e-4)), emoji.a);
    } else {
        float cov = tex.sample(samp, uv).r;
        src = float4(in.color.rgb, in.color.a * cov * separatorFade(in, drawableSize));
    }
    float a = src.a;
    return float4(mix(current.rgb, src.rgb, a), a + current.a * (1.0 - a));
}

// ============================================================================
// Fullscreen Quad Copy Shader (Blit Replacement)
// ============================================================================
// Used to copy backBuffer to drawable without MTLBlitCommandEncoder.
// This avoids XPC compiler service issues after fork() since render pipelines
// can be cached via MTLBinaryArchive, but blit shaders cannot.
// ============================================================================

struct CopyVertexIn {
    float2 position [[attribute(0)]];
    float2 texCoord [[attribute(1)]];
};

struct CopyVSOut {
    float4 position [[position]];
    float2 uv;
};

/// Simple vertex shader for fullscreen quad copy.
/// Takes normalized device coordinates directly (-1 to 1).
/// `uvScale` maps the quad onto the defined top-left region of a source whose
/// allocated extent exceeds its logical size (surfaceUVScale); (1, 1) otherwise.
vertex CopyVSOut vs_copy(CopyVertexIn in [[stage_in]],
                         constant float2& uvScale [[buffer(1)]]) {
    CopyVSOut out;
    out.position = float4(in.position, 0.0, 1.0);
    out.uv = in.texCoord * uvScale;
    return out;
}

/// Simple fragment shader for texture copy.
/// Samples source texture and outputs directly (no blending needed).
fragment float4 ps_copy(CopyVSOut in [[stage_in]],
                        texture2d<float> srcTexture [[texture(0)]],
                        sampler samp [[sampler(0)]]) {
    return srcTexture.sample(samp, in.uv);
}

/// Mirrors PanesHeader in MetalTypes.swift.
struct PanesHeader {
    float4 bg;
    float4 ground;   // shows where no pane does
    float radius;    // card corner radius, px
    uint pad0;
    float2 drawableSize; // px, for the quads' clip coordinates
};

/// Mirrors PaneEntry in MetalTypes.swift. Rects are (minX, minY, maxX,
/// maxY) in drawable px.
struct PaneEntry {
    float4 card;     // the rounded card of a framed pane
    float4 content;  // where the pane's texture shows
    float4 texRect;  // where the texture's logical (0, 0) lands (xy) and its logical size (zw)
    float2 uvScale;
    float framed;    // 1: card with border; 0: content rect only; 2: overlay;
                     // 3: content rect, cells only in card.x..card.z, the edge
                     //    cells' bg (RGBA8 bits in card.y / card.w) past them
    float texIndex;  // slot in `textures`
};

/// 32 split cards, the full-width rows and the overlay.
#define PANES_MAX 35

// How far the card's border moves from the bg toward white or black.
// main.hlsl's ISLAND_BORDER_MIX is the same value.
#define ISLAND_BORDER_MIX 0.12

struct PaneVSOut {
    float4 position [[position]];
    uint pane [[flat]];
};

/// One quad per pane, over what the pane can touch: a card and its 1px
/// anti-aliased edge, or the content rect, each 2px wider so no pixel
/// centre the fragment tests below accept is left out.
vertex PaneVSOut vs_panes(uint vid [[vertex_id]], uint iid [[instance_id]],
                          constant PanesHeader& h [[buffer(0)]],
                          constant PaneEntry* panes [[buffer(1)]]) {
    PaneEntry e = panes[iid];
    float4 r = (e.framed == 1.0 ? e.card : e.content) + float4(-2.0, -2.0, 2.0, 2.0);
    float2 corner = float2((vid == 1 || vid == 2 || vid == 4) ? r.z : r.x,
                           (vid == 2 || vid == 4 || vid == 5) ? r.w : r.y);
    PaneVSOut out;
    out.position = float4(corner.x / h.drawableSize.x * 2.0 - 1.0, 1.0 - corner.y / h.drawableSize.y * 2.0, 0.0, 1.0);
    out.pane = iid;
    return out;
}

/// The composite of a surface's panes over the ground, which the pass's
/// clear colour lays down. A framed pane is a card: a rounded rect (1px
/// anti-aliased edge, blended toward the ground) filled with the default
/// background inside a 1px border, its texture at the content rect. A
/// frameless pane shows its texture over its content rect only. Panes never
/// overlap and are drawn last-first, so where two quads meet the first pane
/// decides. One frameless pane on a bg ground is the plain inset copy; one
/// framed pane the editor card. The overlay (floats no pane holds) is drawn
/// last and replaces whatever is under a texel it covers, as those floats'
/// backgrounds replace what they are drawn over.
fragment float4 ps_panes(PaneVSOut in [[stage_in]],
                         array<texture2d<float>, PANES_MAX> textures [[texture(0)]],
                         sampler samp [[sampler(0)]],
                         constant PanesHeader& h [[buffer(0)]],
                         constant PaneEntry* panes [[buffer(1)]]) {
    float2 p = in.position.xy;
    PaneEntry e = panes[in.pane];
    bool inContent = all(p >= e.content.xy) && all(p < e.content.zw);
    if (e.framed == 2.0) {
        if (!inContent) discard_fragment();
        float4 o = textures[uint(e.texIndex)].sample(samp, (p - e.texRect.xy) * e.uvScale);
        if (o.a <= 0.0) discard_fragment();
        return o;
    }
    float4 inside = h.bg;
    // A row whose cells span only card.x..card.z: past them, its edge
    // cell's background colour (RGBA8 in card.y / card.w; 0 is the default
    // background) runs on to the content rect's edge. Never the cell's
    // pixels, which can carry glyph ink.
    if (e.framed == 3.0 && (p.x < e.card.x || p.x >= e.card.z)) {
        if (!inContent) discard_fragment();
        uint packed = as_type<uint>(p.x < e.card.x ? e.card.y : e.card.w);
        if (packed == 0u) return h.bg;
        return float4(unpack_unorm4x8_to_float(packed).rgb, h.bg.a);
    }
    // The texture where it reaches; the default background in the rest
    // of the content rect.
    if (inContent && all(p >= e.texRect.xy) && all(p < e.texRect.xy + e.texRect.zw)) {
        float2 uv = (p - e.texRect.xy) / e.texRect.zw * e.uvScale;
        inside = textures[uint(e.texIndex)].sample(samp, uv);
    }
    if (e.framed == 0.0 || e.framed == 3.0) {
        if (!inContent) discard_fragment();
        return inside;
    }
    if (any(p < e.card.xy - 1.0) || any(p > e.card.zw + 1.0)) discard_fragment();
    float2 center = (e.card.xy + e.card.zw) * 0.5;
    float2 half_size = (e.card.zw - e.card.xy) * 0.5;
    float2 q = abs(p - center) - half_size + h.radius;
    float d = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - h.radius;
    float coverage = clamp(0.5 - d, 0.0, 1.0);
    if (coverage <= 0.0) discard_fragment();
    // The card less its outermost pixel, which is the border.
    float inner = clamp(-0.5 - d, 0.0, 1.0);
    // A faint line: the bg a step toward white on a dark bg, black on a
    // light one.
    float toward = dot(h.bg.rgb, float3(0.299, 0.587, 0.114)) < 0.5 ? 1.0 : 0.0;
    float4 border = float4(mix(h.bg.rgb, float3(toward), ISLAND_BORDER_MIX), h.bg.a);
    return h.ground * (1.0 - coverage) + border * (coverage - inner) + inside * inner;
}

// Vertex shader paired with user-supplied fragment shaders compiled from
// GLSL via glslang + SPIRV-Cross. SPIRV-Cross emits fragment inputs with
// explicit `[[user(locnN)]]` attributes derived from `layout(location=N)` in
// GLSL, so we must match that convention here instead of reusing `vs_copy`
// (whose `uv` field has no explicit location).
struct CustomPostVSOut {
    float4 position [[position]];
    float2 vUV [[user(locn0)]];
};

// `uvScale` as in vs_copy. The caller scales iWindowSize by its inverse so
// the preamble's fragCoord stays in logical pixels.
vertex CustomPostVSOut vs_custom_post(CopyVertexIn in [[stage_in]],
                                      constant float2& uvScale [[buffer(1)]]) {
    CustomPostVSOut out;
    out.position = float4(in.position, 0.0, 1.0);
    out.vUV = in.texCoord * uvScale;
    return out;
}

// ============================================================================
// Post-Process Bloom Shaders (Neon Glow)
// ============================================================================
// Bloom pipeline: extract → Dual Kawase downsample/upsample → composite (additive)
// Uses progressive mip chain (1/4 → 1/32) for smooth, grid-pattern-free blur.
// ============================================================================

/// Glow extract: render only DECO_GLOW glyphs with their original foreground color.
/// Non-glow vertices and non-glyph vertices are discarded.
/// Output is premultiplied alpha (color.rgb * coverage, coverage).
///
/// No scroll clipping here — unlike ps_main, the bloom blur naturally fades
/// glow at edges, so hard-clipping at content bounds creates unnatural seams
/// at margin/grid boundaries (especially visible on cmdline and float windows).
fragment float4 ps_glow_extract(VSOut in [[stage_in]],
                                 texture2d<float> tex [[texture(0)]],
                                 sampler samp [[sampler(0)]]) {
    // Only extract DECO_GLOW flagged glyphs
    if (!(in.deco_flags & DECO_GLOW)) discard_fragment();
    // Skip non-glyph quads (backgrounds/decorations have uv.x < 0)
    if (in.uv.x < 0.0) discard_fragment();

    // Color emoji: use texture color directly
    if (in.deco_flags & DECO_COLOR_EMOJI) {
        float4 emoji = tex.sample(samp, in.uv);
        return float4(emoji.rgb, emoji.a);
    }

    float cov = tex.sample(samp, in.uv).r;
    return float4(in.color.rgb * cov, cov);
}

/// Glow occlusion: a layer's background attenuates the light already extracted
/// from whatever it covers. The main pass gets this from drawing back to front;
/// the extract pass has no such ordering of its own, because ps_glow_extract
/// discards every background quad, so a glyph hidden behind an opaque float
/// would still bloom through it.
///
/// Only background quads take part (glyph quads are the light sources), and the
/// pipeline blends them as (zero, one_minus_source_alpha): the destination is
/// scaled by the coverage the background would have painted over it, which
/// erases it under an opaque layer and dims it under a translucent one.
fragment float4 ps_glow_occlude(VSOut in [[stage_in]],
                                constant float& backgroundAlpha [[buffer(1)]]) {
    if (in.uv.x >= 0.0) discard_fragment();
    // Only plain background quads: a decoration sits on top of one, and
    // attenuating twice over the same pixel would square the factor.
    if (in.deco_flags & DECO_VISUAL_MASK) discard_fragment();
    // A blended float background covers what is beneath by its own alpha.
    if (in.deco_flags & DECO_BLEND_BG) return float4(0.0, 0.0, 0.0, in.color.a);
    // Exactly ps_main's background rules. The Zig-side vertex alpha is a
    // transport value that pass ignores -- under blur the core stamps 0.5 on
    // the default background while the screen shows the configured opacity --
    // so occluding by it would leave light under a background painted opaque.
    if (backgroundAlpha >= 1.0) return float4(0.0, 0.0, 0.0, 1.0);
    if (backgroundAlpha <= 0.0) return float4(0.0);
    return float4(0.0, 0.0, 0.0, backgroundAlpha);
}

/// Dual Kawase downsample (5 taps).
/// Each pass halves resolution, progressively eliminating grid patterns.
fragment float4 ps_kawase_down(CopyVSOut in [[stage_in]],
                                texture2d<float> src [[texture(0)]],
                                sampler samp [[sampler(0)]],
                                constant float& radiusScale [[buffer(0)]]) {
    float2 halfpixel = (0.5 * radiusScale) / float2(src.get_width(), src.get_height());

    float4 sum = src.sample(samp, in.uv) * 4.0;
    sum += src.sample(samp, in.uv + float2(-halfpixel.x, -halfpixel.y));
    sum += src.sample(samp, in.uv + float2( halfpixel.x, -halfpixel.y));
    sum += src.sample(samp, in.uv + float2(-halfpixel.x,  halfpixel.y));
    sum += src.sample(samp, in.uv + float2( halfpixel.x,  halfpixel.y));
    return sum / 8.0;
}

/// Dual Kawase upsample (9 taps).
/// Each pass doubles resolution, accumulating smooth blur.
fragment float4 ps_kawase_up(CopyVSOut in [[stage_in]],
                              texture2d<float> src [[texture(0)]],
                              sampler samp [[sampler(0)]],
                              constant float& radiusScale [[buffer(0)]]) {
    float2 halfpixel = (0.5 * radiusScale) / float2(src.get_width(), src.get_height());

    float4 sum = 0;
    sum += src.sample(samp, in.uv + float2(-halfpixel.x * 2.0, 0.0));
    sum += src.sample(samp, in.uv + float2(-halfpixel.x,  halfpixel.y)) * 2.0;
    sum += src.sample(samp, in.uv + float2(0.0,  halfpixel.y * 2.0));
    sum += src.sample(samp, in.uv + float2( halfpixel.x,  halfpixel.y)) * 2.0;
    sum += src.sample(samp, in.uv + float2( halfpixel.x * 2.0, 0.0));
    sum += src.sample(samp, in.uv + float2( halfpixel.x, -halfpixel.y)) * 2.0;
    sum += src.sample(samp, in.uv + float2(0.0, -halfpixel.y * 2.0));
    sum += src.sample(samp, in.uv + float2(-halfpixel.x, -halfpixel.y)) * 2.0;
    return sum / 12.0;
}

/// Glow composite: blend blurred glow onto back buffer with additive blending.
/// Pipeline uses additive blend state (ONE, ONE).
fragment float4 ps_glow_composite(CopyVSOut in [[stage_in]],
                                   texture2d<float> src [[texture(0)]],
                                   sampler samp [[sampler(0)]],
                                   constant float& intensity [[buffer(0)]]) {
    return src.sample(samp, in.uv) * intensity;
}
