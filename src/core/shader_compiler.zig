//! GLSL -> MSL / HLSL cross-compilation wrapper.
//!
//! Accepts Shadertoy/Ghostty-style GLSL fragment shaders and emits source
//! code for the target graphics API via:
//!   glslang (GLSL -> SPIR-V)  ->  SPIRV-Cross (SPIR-V -> target)
//!
//! Input forms (auto-detected by content):
//!
//!   1. **Shadertoy / Ghostty form** — the source defines
//!      `void mainImage(out vec4 fragColor, in vec2 fragCoord)` and is
//!      automatically wrapped with a preamble that declares the standard
//!      Shadertoy uniforms (`iResolution`, `iTime`, `iChannel0`, …) and a
//!      bridge `void main()`. Ghostty's shader zoo drops in verbatim.
//!
//!   2. **Raw form** — the source defines `void main()` directly. It is
//!      passed to glslang as-is and must declare its own `iChannel0`
//!      sampler (`layout(binding=0)`) and `vUV` input
//!      (`layout(location=0) in vec2 vUV`).
//!
//! The shared uniform layout (160 bytes, std140) matches
//! `include/zonvie_frontend.h`'s `zonvie_shader_uniforms`, which both
//! frontends populate and upload per frame as a UBO at binding=1.

const std = @import("std");

const glslang = @cImport({
    @cInclude("glslang/Include/glslang_c_interface.h");
    @cInclude("glslang/Public/resource_limits_c.h");
});

const spvc = @cImport({
    @cInclude("spirv_cross_c.h");
});

/// Target shading language for cross-compilation output.
pub const Target = enum(u8) {
    msl = 0, // Metal Shading Language (macOS)
    hlsl = 1, // High-Level Shading Language (D3D11 on Windows)
    /// GLSL 330 core (OpenGL 3.3 on Linux). GL 3.3 has no binding
    /// qualifiers, so the frontend binds the samplers and the uniform block
    /// by name: zonvie_iChannel0Tex, zonvie_iPrevFrameTex, iCellAge and
    /// ZonvieShaderUniforms.
    glsl = 2,
};

pub const CompileError = error{
    EmptySource,
    ParseFailed,
    LinkFailed,
    SpirvGenFailed,
    CrossCompileFailed,
    OutOfMemory,
};

// glslang_initialize_process() is a one-shot global. It is safe to call
// multiple times in the same process but wasteful. Zig 0.16 removed std.once,
// so use a manual 3-state gate (0=uninit, 1=running, 2=done) that makes
// concurrent callers block until initialization has fully completed.
var glslang_init_state: std.atomic.Value(u8) = .init(0);

fn ensureGlslangInit() void {
    if (glslang_init_state.load(.acquire) == 2) return;
    if (glslang_init_state.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) {
        _ = glslang.glslang_initialize_process();
        glslang_init_state.store(2, .release);
        return;
    }
    while (glslang_init_state.load(.acquire) != 2) std.atomic.spinLoopHint();
}

/// Shadertoy-compatible wrapper prepended to Shadertoy-style user sources.
/// Member order and sizes match `zonvie_shader_uniforms` in
/// `include/zonvie_frontend.h` (160 bytes, std140).
///
/// Screen-space unification: `iResolution` is the main window's drawable
/// size for every view, and `iWindowOffset` / `iWindowSize` describe the
/// current view's rectangle within that space. fragCoord is screen-space
/// (absolute on the main window), so effects that depend on it — stars,
/// gradients, spotlights — line up seamlessly across ext-cmdline,
/// ext-popupmenu, and extra OS windows.
///
/// `iChannel0` is tricky: users expect `texture(iChannel0, fragCoord /
/// iResolution)` to return the terminal pixel under the fragment, but
/// each view's iChannel0 backTex only contains that view's own content
/// (sized iWindowSize, not iResolution). To bridge that gap we shadow
/// `iChannel0` with a wrapper type and provide a `texture()` overload
/// that remaps screen-space UV back into the local backTex UV before
/// sampling. Shadertoy code is unchanged.
///
/// The bindings the preamble declares. GL 3.3 output carries none, so the
/// Linux frontend binds texture units and the uniform block by these.
pub const bindings = struct {
    pub const channel0 = 0;
    pub const uniforms = 1;
    pub const prev_frame = 2;
    pub const cell_age = 3;
    pub const cell_text = 4;
    pub const row_offset = 5;
    pub const below_floats = 6;
};

test "the preamble declares each input at its `bindings` constant" {
    const decls = .{
        .{ bindings.channel0, "sampler2D zonvie_iChannel0Tex;" },
        .{ bindings.prev_frame, "sampler2D zonvie_iPrevFrameTex;" },
        .{ bindings.cell_age, "sampler2D iCellAge;" },
        .{ bindings.cell_text, "usampler2D iCellText;" },
        .{ bindings.row_offset, "sampler2D iRowOffset;" },
        .{ bindings.below_floats, "sampler2D zonvie_iBelowFloatsTex;" },
    };
    inline for (decls) |d| {
        const line = std.fmt.comptimePrint("layout(binding = {d}) uniform {s}", .{ d[0], d[1] });
        try std.testing.expect(std.mem.indexOf(u8, shadertoy_preamble, line) != null);
    }
    const ubo = std.fmt.comptimePrint("layout(std140, binding = {d}) uniform ZonvieShaderUniforms", .{bindings.uniforms});
    try std.testing.expect(std.mem.indexOf(u8, shadertoy_preamble, ubo) != null);
}

const shadertoy_preamble =
    \\#version 450
    \\
    \\// Sampler name deliberately does not start with an underscore —
    \\// SPIRV-Cross's HLSL backend appends `_sampler` when it splits the
    \\// combined sampler, and a leading `_` on the texture would yield a
    \\// `__..._sampler` identifier that some d3dcompiler versions mishandle.
    \\layout(binding = 0) uniform sampler2D zonvie_iChannel0Tex;
    \\// Zonvie edit-effect inputs. Bindings 2 and 3 are Zonvie-specific:
    \\// Ghostty reserves iChannel1..3 (bindings it may claim later), so
    \\// naming these separately keeps both shader ecosystems compatible.
    \\// iPrevFrame is the PREVIOUS frame's final shader output, which is
    \\// what makes a decaying ghost possible; iCellAge holds, per grid cell,
    \\// the iTime at which that cell was last edited (0 = never).
    \\layout(binding = 2) uniform sampler2D zonvie_iPrevFrameTex;
    \\layout(binding = 3) uniform sampler2D iCellAge;
    \\// iCellText holds, per grid cell, the Unicode codepoint drawn there (0
    \\// for a cell with no row delivered yet, or the second cell of a wide
    \\// glyph; 32 for a blank). The root's rows first, then a band per grid
    \\// in its own font; zonvieCellGeom gives the index. iCellAge has no bands.
    \\layout(binding = 4) uniform usampler2D iCellText;
    \\// iRowOffset holds, per screen cell of the surface, how many pixels down
    \\// that cell's content is drawn from its grid rect this frame (a smooth
    \\// scroll in progress; 0 at rest). Per cell, not per row: side-by-side
    \\// windows share rows and scroll apart.
    \\layout(binding = 5) uniform sampler2D iRowOffset;
    \\// iBelowFloats is this frame of the surface without its float layers
    \\// and without the native cursor: root rows, splits and the msg grid.
    \\layout(binding = 6) uniform sampler2D zonvie_iBelowFloatsTex;
    \\
    \\layout(std140, binding = 1) uniform ZonvieShaderUniforms {
    \\    vec3 iResolution;
    \\    float iTime;
    \\    vec4 iMouse;
    \\    vec4 iDate;
    \\    float iTimeDelta;
    \\    int iFrame;
    \\    float iSampleRate;
    \\    float iFrameRate;
    \\    vec2 iWindowOffset;
    \\    vec2 iWindowSize;
    \\    // Ghostty 1.1+ cursor uniforms
    \\    vec4 iCurrentCursor;
    \\    vec4 iPreviousCursor;
    \\    vec4 iCurrentCursorColor;
    \\    vec4 iPreviousCursorColor;
    \\    float iTimeCursorChange;
    \\    // Three separate floats, NOT a vec2+float: std140 aligns a vec2 to
    \\    // 8 bytes, which would push it to offset 152 and shift every field
    \\    // below it out of step with zonvie_shader_uniforms.
    \\    // They carry the Tree-sitter layer's cursor: the ids of the
    \\    // function and of the scope holding it, as numbered on the cells
    \\    // of the cursor's buffer (ZonvieTsFnB*, ZonvieTsScopeB*; 0 = none),
    \\    // and the ids of up to four functions nested in that function,
    \\    // six bits each. The same values for every surface, and no cell
    \\    // changes with them.
    \\    float iTsCursorFn;
    \\    float iTsCursorScope;
    \\    float iTsCursorNested;
    \\    // Zonvie edit-effect extensions (see zonvie_shader_uniforms).
    \\    vec2 iCellSize;
    \\    vec2 zonvieSurfaceOrigin;
    \\    float iTimeLastEdit;
    \\    int iCursorVisible;
    \\    int iCurrentCursorStyle;
    \\    int iPreviousCursorStyle;
    \\    // Per-grid cell geometry (see zonvieCellGeom).
    \\    vec2 iCursorCellSize;
    \\    int iLayerCount;
    \\    int iRootRows;
    \\    vec4 iLayers[48];
    \\    // Ghostty's terminal colours, sRGB 0..1 rgb (byte / 255): the default background
    \\    // and foreground, the cursor's fill and the text drawn on it. Each
    \\    // vec3 fills a 16-byte std140 slot (976, 992, 1008, 1024). These are
    \\    // preamble names, so a user shader that redeclares one fails to
    \\    // compile, as it does in Ghostty.
    \\    vec3 iBackgroundColor;
    \\    vec3 iForegroundColor;
    \\    vec3 iCursorColor;
    \\    vec3 iCursorText;
    \\    // Split islands (see zonvieGridOriginAt).
    \\    ivec2 iSplitRunCount;
    \\    vec4 iSplitRuns[33];
    \\};
    \\
    \\layout(location = 0) in vec2 vUV;
    \\layout(location = 0) out vec4 zonvie_fragColor;
    \\
    \\// Wrapper type + `texture()` overload: user code keeps writing
    \\// `texture(iChannel0, uv)` with a screen-space `uv`, and we
    \\// translate that to this window's local backTex UV under the hood.
    \\// The wrappers sample LOD 0 explicitly: the textures have no mips, and
    \\// an implicit-gradient sample inside a loop with divergent control
    \\// flow forces D3DCompile to unroll it, which can hang for minutes.
    \\// Each wrapper struct has its own member count: D3DCompile converts
    \\// structs of one layout into each other implicitly, so a call to
    \\// overloads on two such structs is ambiguous there.
    \\struct zonvie_iChannel0_t { int _d; };
    \\const zonvie_iChannel0_t iChannel0 = zonvie_iChannel0_t(0);
    \\vec4 texture(zonvie_iChannel0_t _ch, vec2 screen_uv) {
    \\    vec2 local_px = screen_uv * iResolution.xy - iWindowOffset;
    \\    vec2 local_uv = local_px / iWindowSize;
    \\    return textureLod(zonvie_iChannel0Tex, local_uv, 0.0);
    \\}
    \\vec4 textureLod(zonvie_iChannel0_t _ch, vec2 screen_uv, float lod) {
    \\    vec2 local_px = screen_uv * iResolution.xy - iWindowOffset;
    \\    vec2 local_uv = local_px / iWindowSize;
    \\    return textureLod(zonvie_iChannel0Tex, local_uv, lod);
    \\}
    \\
    \\// iPrevFrame gets the same screen-space wrapper as iChannel0 so a
    \\// shader can sample both with one UV.
    \\struct zonvie_iPrevFrame_t { int _d; int _e; };
    \\const zonvie_iPrevFrame_t iPrevFrame = zonvie_iPrevFrame_t(0, 0);
    \\vec4 texture(zonvie_iPrevFrame_t _ch, vec2 screen_uv) {
    \\    vec2 local_px = screen_uv * iResolution.xy - iWindowOffset;
    \\    vec2 local_uv = local_px / iWindowSize;
    \\    return textureLod(zonvie_iPrevFrameTex, local_uv, 0.0);
    \\}
    \\
    \\struct zonvie_iBelowFloats_t { int _d; int _e; int _f; };
    \\const zonvie_iBelowFloats_t iBelowFloats = zonvie_iBelowFloats_t(0, 0, 0);
    \\vec4 texture(zonvie_iBelowFloats_t _ch, vec2 screen_uv) {
    \\    vec2 local_px = screen_uv * iResolution.xy - iWindowOffset;
    \\    vec2 local_uv = local_px / iWindowSize;
    \\    return textureLod(zonvie_iBelowFloatsTex, local_uv, 0.0);
    \\}
    \\
    \\// Where the surface's cell lattice starts for a screen-space pixel: cell
    \\// (c, r) of the surface is drawn at this origin + (c, r) * iCellSize.
    \\// One origin for the whole surface, except under split islands, where
    \\// every card sets its cells apart from the next by a gap that is not a
    \\// whole cell: iSplitRuns holds, per axis, the pixel each run of plain
    \\// cells starts at and its origin, both from the surface's top-left.
    \\vec2 zonvieGridOriginAt(vec2 frag_px) {
    \\    if (iSplitRunCount.x <= 0 || iSplitRunCount.y <= 0) return zonvieSurfaceOrigin;
    \\    vec2 p = frag_px - zonvieSurfaceOrigin;
    \\    vec2 o = iSplitRuns[0].yw;
    \\    for (int i = 1; i < iSplitRunCount.x; ++i) {
    \\        if (p.x >= iSplitRuns[i].x) o.x = iSplitRuns[i].y;
    \\    }
    \\    for (int i = 1; i < iSplitRunCount.y; ++i) {
    \\        if (p.y >= iSplitRuns[i].z) o.y = iSplitRuns[i].w;
    \\    }
    \\    return zonvieSurfaceOrigin + o;
    \\}
    \\// zonvieGridOriginAt of the fragment being shaded, set before mainImage
    \\// runs: a shader's own `(fragCoord - iGridOrigin) / iCellSize` is the
    \\// cell under the fragment, and cells it steps to from there stay on
    \\// that card's lattice.
    \\vec2 iGridOrigin;
    \\
    \\// How many pixels below its grid rect the content under a screen-space
    \\// pixel is drawn (a smooth scroll in progress; 0 at rest). The row is
    \\// found under the offset of the row the pixel lands in and re-checked
    \\// once against that row's own offset (the two differ only across a
    \\// window boundary). Subtract it from frag_px to work in the space the
    \\// cell grid is drawn in. iRowOffset is laid out in plain cells from
    \\// the surface's top-left, split islands or not.
    \\float zonvieRowOffset(vec2 frag_px) {
    \\    vec2 rel = frag_px - zonvieSurfaceOrigin;
    \\    ivec2 dim = textureSize(iRowOffset, 0);
    \\    int c = int(floor(rel.x / iCellSize.x));
    \\    if (c < 0 || c >= dim.x) return 0.0;
    \\    int r = int(floor(rel.y / iCellSize.y));
    \\    float off = (r >= 0 && r < dim.y) ? texelFetch(iRowOffset, ivec2(c, r), 0).r : 0.0;
    \\    int r2 = int(floor((rel.y - off) / iCellSize.y));
    \\    if (r2 != r && r2 >= 0 && r2 < dim.y) off = texelFetch(iRowOffset, ivec2(c, r2), 0).r;
    \\    return off;
    \\}
    \\
    \\// The layer table, topmost first: the layers of the surface down to the
    \\// lowest one in its own font. Entry i is its rect (x, y, w, h in
    \\// fragCoord px), then its cell (w, h px) and first iCellText row, then
    \\// (rows, cols, grid id, flags); flags are the ZONVIE_SHADER_LAYER_* bits.
    \\#define ZONVIE_SHADER_LAYER_FLOAT 1u
    \\#define ZONVIE_SHADER_LAYER_FONT_GRID 2u
    \\#define ZONVIE_SHADER_LAYER_FOCUSABLE 4u
    \\#define ZONVIE_SHADER_LAYER_BORDER 8u
    \\#define ZONVIE_SHADER_LAYER_LOCAL_ROWS 16u
    \\int zonvieLayerCount() { return iLayerCount; }
    \\vec4 zonvieLayerRect(int i) { return iLayers[3 * i]; }
    \\int zonvieLayerGrid(int i) { return int(iLayers[3 * i + 2].z); }
    \\uint zonvieLayerFlags(int i) { return uint(iLayers[3 * i + 2].w); }
    \\
    \\// zonvieRowOffset for a LOCAL_ROWS layer, whose iRowOffset is that
    \\// layer's own cells: `p` is the pixel relative to the layer's rect,
    \\// `cs` its cell. Same search: the row under the pixel, re-checked once.
    \\float zonvieLayerRowOffset(vec2 p, vec2 cs) {
    \\    ivec2 dim = textureSize(iRowOffset, 0);
    \\    int c = int(floor(p.x / cs.x));
    \\    if (c < 0 || c >= dim.x) return 0.0;
    \\    int r = int(floor(p.y / cs.y));
    \\    float off = (r >= 0 && r < dim.y) ? texelFetch(iRowOffset, ivec2(c, r), 0).r : 0.0;
    \\    int r2 = int(floor((p.y - off) / cs.y));
    \\    if (r2 != r && r2 >= 0 && r2 < dim.y) off = texelFetch(iRowOffset, ivec2(c, r2), 0).r;
    \\    return off;
    \\}
    \\
    \\// The cell under a screen-space pixel: its iCellText index, and where it
    \\// is drawn (top-left and size, in fragCoord pixels; a smooth scroll in
    \\// progress included). A grid in its own font has its own cell size and
    \\// its text in a band of iCellText below the root's rows; iLayers
    \\// lists it, with the layers over it. Everything else is the surface
    \\// lattice. False off the grid.
    \\bool zonvieCellGeom(vec2 frag_px, out ivec2 cell, out vec2 cellMin, out vec2 cellSize) {
    \\    cell = ivec2(-1);
    \\    cellMin = frag_px;
    \\    cellSize = iCellSize;
    \\    for (int i = 0; i < iLayerCount; ++i) {
    \\        vec4 r = iLayers[3 * i];
    \\        if (frag_px.x < r.x || frag_px.y < r.y || frag_px.x >= r.x + r.z || frag_px.y >= r.y + r.w) continue;
    \\        vec4 g = iLayers[3 * i + 1];
    \\        if ((zonvieLayerFlags(i) & ZONVIE_SHADER_LAYER_FONT_GRID) == 0u) break;
    \\        vec4 rc = iLayers[3 * i + 2];
    \\        vec2 p = frag_px - r.xy;
    \\        // A window chain's own layer follows a smooth scroll in progress;
    \\        // any other band is off the surface's iRowOffset lattice.
    \\        float off = ((zonvieLayerFlags(i) & ZONVIE_SHADER_LAYER_LOCAL_ROWS) != 0u) ? zonvieLayerRowOffset(p, g.xy) : 0.0;
    \\        vec2 local = floor((p - vec2(0.0, off)) / g.xy);
    \\        // The bottom margin belongs to the last row, as it is drawn.
    \\        local.y = min(local.y, rc.x - 1.0);
    \\        if (local.x >= rc.y || local.y < 0.0) return false;
    \\        cell = ivec2(int(local.x), int(g.z + local.y));
    \\        cellMin = r.xy + vec2(0.0, off) + local * g.xy;
    \\        cellSize = g.xy;
    \\        return true;
    \\    }
    \\    if (iCellSize.x <= 0.0 || iCellSize.y <= 0.0) return false;
    \\    vec2 org = zonvieGridOriginAt(frag_px) + vec2(0.0, zonvieRowOffset(frag_px));
    \\    vec2 local = floor((frag_px - org) / iCellSize);
    \\    if (local.x < 0.0 || local.y < 0.0) return false;
    \\    if (iRootRows > 0 && local.y >= float(iRootRows)) return false;
    \\    cell = ivec2(local);
    \\    cellMin = org + local * iCellSize;
    \\    return true;
    \\}
    \\
    \\// The iCellText index of the cell under a screen-space pixel, (-1, -1)
    \\// off the grid.
    \\ivec2 zonvieCellAt(vec2 frag_px) {
    \\    ivec2 cell;
    \\    vec2 cellMin, cellSize;
    \\    zonvieCellGeom(frag_px, cell, cellMin, cellSize);
    \\    return cell;
    \\}
    \\
    \\// Age of the cell under a screen-space pixel, in seconds, or a large
    \\// value when that cell has never been edited. Wraps the texel fetch so
    \\// shaders never have to know the cell-grid dimensions. iCellAge is on
    \\// the surface lattice even inside a grid in its own font.
    \\float zonvieCellAge(vec2 frag_px) {
    \\    if (iCellSize.x <= 0.0 || iCellSize.y <= 0.0) return 1e9;
    \\    vec2 rel = frag_px - zonvieGridOriginAt(frag_px) - vec2(0.0, zonvieRowOffset(frag_px));
    \\    ivec2 idx = ivec2(floor(rel / iCellSize));
    \\    ivec2 dim = textureSize(iCellAge, 0);
    \\    if (idx.x < 0 || idx.y < 0 || idx.x >= dim.x || idx.y >= dim.y) return 1e9;
    \\    float stamp = texelFetch(iCellAge, idx, 0).r;
    \\    if (stamp <= 0.0) return 1e9;
    \\    return max(0.0, iTime - stamp);
    \\}
    \\
    \\// Codepoint of the cell at grid index `cell`, 0 outside the texture.
    \\uint zonvieCellTextAt(ivec2 cell) {
    \\    ivec2 dim = textureSize(iCellText, 0);
    \\    if (cell.x < 0 || cell.y < 0 || cell.x >= dim.x || cell.y >= dim.y) return 0u;
    \\    return texelFetch(iCellText, cell, 0).r;
    \\}
    \\
    \\// Codepoint of the cell under a screen-space pixel, 0 off the grid.
    \\uint zonvieCellText(vec2 frag_px) {
    \\    return zonvieCellTextAt(zonvieCellAt(frag_px));
    \\}
    \\
    \\// The whole texel of the cell at grid index `cell`, 0 outside the
    \\// texture: x codepoint, y fg rgb24 | attr bits << 24, z bg rgb24,
    \\// w hl-group mask (bit i = the i-th name in this shader's @zonvie-hl-groups).
    \\// All-zero means no row has been delivered for that cell.
    \\#define ZONVIE_ATTR_BOLD 1u
    \\#define ZONVIE_ATTR_ITALIC 2u
    \\#define ZONVIE_ATTR_STRIKETHROUGH 4u
    \\#define ZONVIE_ATTR_UNDERLINE 8u
    \\#define ZONVIE_ATTR_UNDERCURL 16u
    \\#define ZONVIE_ATTR_UNDERDOUBLE 32u
    \\#define ZONVIE_ATTR_UNDERDOTTED 64u
    \\#define ZONVIE_ATTR_UNDERDASHED 128u
    \\uvec4 zonvieCellAt4(ivec2 cell) {
    \\    ivec2 dim = textureSize(iCellText, 0);
    \\    if (cell.x < 0 || cell.y < 0 || cell.x >= dim.x || cell.y >= dim.y) return uvec4(0u);
    \\    // The chain's own group bits, moved down to bit 0.
    \\    uvec4 t = texelFetch(iCellText, cell, 0);
    \\    t.w = (t.w >> ZONVIE_HL_SHIFT) & ZONVIE_HL_MASK;
    \\    return t;
    \\}
    \\vec3 zonvieRgb24(uint c) {
    \\    return vec3(float((c >> 16) & 255u), float((c >> 8) & 255u), float(c & 255u)) / 255.0;
    \\}
    \\// Drawn colours: reverse applied, defaults substituted.
    \\vec3 zonvieCellFgAt(ivec2 cell) { return zonvieRgb24(zonvieCellAt4(cell).y); }
    \\vec3 zonvieCellBgAt(ivec2 cell) { return zonvieRgb24(zonvieCellAt4(cell).z); }
    \\uint zonvieCellAttrAt(ivec2 cell) { return zonvieCellAt4(cell).y >> 24; }
    \\uint zonvieCellGroupsAt(ivec2 cell) { return zonvieCellAt4(cell).w; }
    \\bool zonvieCellHasGroupAt(ivec2 cell, int i) {
    \\    return i >= 0 && i < 32 && (zonvieCellGroupsAt(cell) & (1u << uint(i))) != 0u;
    \\}
    \\vec3 zonvieCellFg(vec2 frag_px) { return zonvieCellFgAt(zonvieCellAt(frag_px)); }
    \\vec3 zonvieCellBg(vec2 frag_px) { return zonvieCellBgAt(zonvieCellAt(frag_px)); }
    \\uint zonvieCellAttr(vec2 frag_px) { return zonvieCellAttrAt(zonvieCellAt(frag_px)); }
    \\uint zonvieCellGroups(vec2 frag_px) { return zonvieCellGroupsAt(zonvieCellAt(frag_px)); }
    \\bool zonvieCellHasGroup(vec2 frag_px, int i) { return zonvieCellHasGroupAt(zonvieCellAt(frag_px), i); }
    \\
    \\// ----- user source (mainImage) follows -----
    \\
;

const shadertoy_epilogue =
    \\
    \\// ----- bridge from Shadertoy mainImage to the pipeline output -----
    \\// `vUV` comes from our vertex stage in top-left origin (UV.y=0 at
    \\// the top of the window); both `vs_custom_post` (Metal) and
    \\// `VSFullscreen` (D3D11) emit UVs matching the top-left texture
    \\// layout. fragCoord is screen-space — the absolute position of the
    \\// fragment on the main window's drawable — so the same shader
    \\// universe shows through every view.
    \\//
    \\// By DEFAULT the final alpha is forced to 1 (the #else branch below).
    \\// Decorated surfaces (ext-cmdline, popupmenu, msg windows) paint their
    \\// backTex with a pre-multiplied alpha of 0 so the system blur shows
    \\// through underneath; a shader preserving that alpha would vanish there,
    \\// so forcing alpha=1 makes the shader always win. Opt in to
    \\// [shaders] preserve_alpha (the #ifdef branch) to instead keep the
    \\// terminal's alpha so window transparency/blur shows through the shader.
    \\void main() {
    \\    vec2 fragCoord = iWindowOffset + vUV * iWindowSize;
    \\    vec4 color = vec4(0.0, 0.0, 0.0, 1.0);
    \\    iGridOrigin = zonvieGridOriginAt(fragCoord);
    \\    mainImage(color, fragCoord);
    \\#if defined(ZONVIE_PRESERVE_ALPHA) && defined(ZONVIE_SHADER_ALPHA)
    \\    // A shader that `#define`s ZONVIE_SHADER_ALPHA owns the alpha: it
    \\    // returns premultiplied rgba, normally the terminal's alpha, raised
    \\    // where it paints something that must not let the blur through.
    \\    zonvie_fragColor = color;
    \\#elif defined(ZONVIE_PRESERVE_ALPHA)
    \\    // Preserve the terminal's alpha so window transparency/blur shows
    \\    // through the shader. backTex is premultiplied, so this matches the
    \\    // non-shader copy path for passthrough/tint shaders. Caveats: alpha is
    \\    // sampled at the unwarped vUV, so warped (CRT) shaders can mismatch at
    \\    // the edge; where backTex alpha is 0 (decorated surfaces) shaders whose
    \\    // rgb tracks alpha vanish, while additive/emissive output still leaks.
    \\    zonvie_fragColor = vec4(color.rgb, texture(zonvie_iChannel0Tex, vUV).a);
    \\#else
    \\    zonvie_fragColor = vec4(color.rgb, 1.0);
    \\#endif
    \\}
    \\
;

/// Decide whether user source looks like a Shadertoy-style shader
/// (defines `void mainImage(...)`) and therefore needs the preamble +
/// bridge main(), or like a raw form that already has its own main()
/// and uniforms declared. Detection is purely textual — we avoid
/// pre-tokenizing since both forms have to survive preprocessing in
/// glslang anyway.
fn isShadertoyStyle(src: []const u8) bool {
    return std.mem.indexOf(u8, src, "mainImage") != null;
}

// The preamble's #version line must stay the first line, so the range
// defines go right after it.
const preamble_version_line = "#version 450\n";
comptime {
    std.debug.assert(std.mem.startsWith(u8, shadertoy_preamble, preamble_version_line));
}

/// Pre: hl_shift + hl_count <= 32 and hl_shift < 32.
fn wrapShadertoyEx(alloc: std.mem.Allocator, user_src: []const u8, hl_shift: u8, hl_count: u8) ![]u8 {
    std.debug.assert(hl_shift < 32 and @as(u32, hl_shift) + hl_count <= 32);
    var defines_buf: [96]u8 = undefined;
    const defines = if (hl_count >= 32)
        std.fmt.bufPrint(&defines_buf, "#define ZONVIE_HL_SHIFT {d}u\n#define ZONVIE_HL_MASK 0xFFFFFFFFu\n", .{hl_shift}) catch unreachable
    else
        std.fmt.bufPrint(&defines_buf, "#define ZONVIE_HL_SHIFT {d}u\n#define ZONVIE_HL_MASK {d}u\n", .{ hl_shift, (@as(u32, 1) << @intCast(hl_count)) - 1 }) catch unreachable;
    const rest = shadertoy_preamble[preamble_version_line.len..];
    return std.mem.concat(alloc, u8, &.{ preamble_version_line, defines, rest, user_src, shadertoy_epilogue });
}

/// Compile a GLSL fragment shader to the target shading language.
/// Returned slice is allocated with `alloc` and owned by the caller.
/// Shadertoy-style sources (those containing `mainImage`) are
/// auto-wrapped with the preamble defined above before being handed to
/// glslang.
/// Print glslang's diagnostics for a failed stage to stderr. The C ABI only
/// carries a fixed "GLSL parse failed" string, which leaves a shader author
/// guessing; the actual line/column message lives in the shader's info log.
fn logGlslangShaderInfo(shader: *glslang.glslang_shader_t, stage: []const u8) void {
    const info = glslang.glslang_shader_get_info_log(shader);
    if (info != null) {
        std.debug.print("[shader_compiler] glslang {s} failed:\n{s}\n", .{ stage, std.mem.span(info) });
    }
}

pub fn compileGlslToTarget(
    alloc: std.mem.Allocator,
    glsl_source: []const u8,
    target: Target,
) CompileError![]u8 {
    return compileGlslToTargetEx(alloc, glsl_source, target, 0, 32);
}

/// compileGlslToTarget for a chain owning bits [hl_shift, hl_shift+hl_count)
/// of the cell group mask: the preamble's cell readers return those bits
/// moved down to bit 0. A raw source (no mainImage, no preamble) is compiled
/// as is. Pre: hl_shift < 32 and hl_shift + hl_count <= 32.
pub fn compileGlslToTargetEx(
    alloc: std.mem.Allocator,
    glsl_source: []const u8,
    target: Target,
    hl_shift: u8,
    hl_count: u8,
) CompileError![]u8 {
    if (glsl_source.len == 0) return CompileError.EmptySource;

    ensureGlslangInit();

    // Auto-wrap Shadertoy-style sources.
    const wrapped: []u8 = if (isShadertoyStyle(glsl_source))
        wrapShadertoyEx(alloc, glsl_source, hl_shift, hl_count) catch return CompileError.OutOfMemory
    else
        alloc.dupe(u8, glsl_source) catch return CompileError.OutOfMemory;
    defer alloc.free(wrapped);

    // glslang wants a null-terminated C string.
    const glsl_z = alloc.dupeZ(u8, wrapped) catch return CompileError.OutOfMemory;
    defer alloc.free(glsl_z);

    // Build the glslang input descriptor. Vulkan 1.0 + SPIR-V 1.0 is the
    // most compatible baseline for SPIRV-Cross downstream consumption.
    var input: glslang.glslang_input_t = std.mem.zeroes(glslang.glslang_input_t);
    input.language = glslang.GLSLANG_SOURCE_GLSL;
    input.stage = glslang.GLSLANG_STAGE_FRAGMENT;
    input.client = glslang.GLSLANG_CLIENT_VULKAN;
    input.client_version = glslang.GLSLANG_TARGET_VULKAN_1_0;
    input.target_language = glslang.GLSLANG_TARGET_SPV;
    input.target_language_version = glslang.GLSLANG_TARGET_SPV_1_0;
    input.code = glsl_z.ptr;
    input.default_version = 450;
    input.default_profile = glslang.GLSLANG_NO_PROFILE;
    input.force_default_version_and_profile = 0;
    input.forward_compatible = 0;
    input.messages = glslang.GLSLANG_MSG_DEFAULT_BIT;
    input.resource = glslang.glslang_default_resource();

    const shader = glslang.glslang_shader_create(&input) orelse
        return CompileError.ParseFailed;
    defer glslang.glslang_shader_delete(shader);

    if (glslang.glslang_shader_preprocess(shader, &input) == 0) {
        logGlslangShaderInfo(shader, "preprocess");
        return CompileError.ParseFailed;
    }
    if (glslang.glslang_shader_parse(shader, &input) == 0) {
        logGlslangShaderInfo(shader, "parse");
        return CompileError.ParseFailed;
    }

    const program = glslang.glslang_program_create() orelse
        return CompileError.LinkFailed;
    defer glslang.glslang_program_delete(program);

    glslang.glslang_program_add_shader(program, shader);
    if (glslang.glslang_program_link(program, glslang.GLSLANG_MSG_DEFAULT_BIT) == 0) {
        return CompileError.LinkFailed;
    }

    glslang.glslang_program_SPIRV_generate(program, glslang.GLSLANG_STAGE_FRAGMENT);
    const spirv_word_count: usize = glslang.glslang_program_SPIRV_get_size(program);
    if (spirv_word_count == 0) return CompileError.SpirvGenFailed;

    // SPIR-V is a stream of 32-bit words. Copy into our own buffer so we
    // can destroy the glslang program before handing the bytes off to
    // SPIRV-Cross.
    const spirv_words = alloc.alloc(u32, spirv_word_count) catch
        return CompileError.OutOfMemory;
    defer alloc.free(spirv_words);
    // glslang's C API takes unsigned int* (c_uint). On all the targets we
    // care about, c_uint == u32.
    glslang.glslang_program_SPIRV_get(program, @ptrCast(spirv_words.ptr));

    return crossCompileSpirv(alloc, spirv_words, target);
}

fn crossCompileSpirv(
    alloc: std.mem.Allocator,
    spirv_words: []const u32,
    target: Target,
) CompileError![]u8 {
    var ctx: spvc.spvc_context = undefined;
    if (spvc.spvc_context_create(&ctx) != spvc.SPVC_SUCCESS) {
        return CompileError.OutOfMemory;
    }
    defer spvc.spvc_context_destroy(ctx);

    var parsed_ir: spvc.spvc_parsed_ir = undefined;
    if (spvc.spvc_context_parse_spirv(
        ctx,
        @ptrCast(spirv_words.ptr),
        spirv_words.len,
        &parsed_ir,
    ) != spvc.SPVC_SUCCESS) {
        return CompileError.CrossCompileFailed;
    }

    const backend: spvc.spvc_backend = switch (target) {
        .msl => spvc.SPVC_BACKEND_MSL,
        .hlsl => spvc.SPVC_BACKEND_HLSL,
        .glsl => spvc.SPVC_BACKEND_GLSL,
    };

    var compiler: spvc.spvc_compiler = undefined;
    if (spvc.spvc_context_create_compiler(
        ctx,
        backend,
        parsed_ir,
        spvc.SPVC_CAPTURE_MODE_TAKE_OWNERSHIP,
        &compiler,
    ) != spvc.SPVC_SUCCESS) {
        return CompileError.CrossCompileFailed;
    }

    // HLSL defaults to shader model 3.0 which predates SPIR-V features we
    // rely on. Bump to SM 5.0 (D3D11) for D3D11-era features.
    if (target == .hlsl) {
        var options: spvc.spvc_compiler_options = undefined;
        if (spvc.spvc_compiler_create_compiler_options(compiler, &options) == spvc.SPVC_SUCCESS) {
            _ = spvc.spvc_compiler_options_set_uint(
                options,
                spvc.SPVC_COMPILER_OPTION_HLSL_SHADER_MODEL,
                50,
            );
            _ = spvc.spvc_compiler_install_compiler_options(compiler, options);
        }
    }

    // Desktop GLSL 330 without the 420pack extension: no layout(binding)
    // and no layout(location) on the varying, so a GL 3.3 driver takes it and
    // the frontend's vertex stage matches `vUV` by name.
    if (target == .glsl) {
        var options: spvc.spvc_compiler_options = undefined;
        if (spvc.spvc_compiler_create_compiler_options(compiler, &options) == spvc.SPVC_SUCCESS) {
            _ = spvc.spvc_compiler_options_set_uint(options, spvc.SPVC_COMPILER_OPTION_GLSL_VERSION, 330);
            _ = spvc.spvc_compiler_options_set_bool(options, spvc.SPVC_COMPILER_OPTION_GLSL_ES, spvc.SPVC_FALSE);
            _ = spvc.spvc_compiler_options_set_bool(options, spvc.SPVC_COMPILER_OPTION_GLSL_ENABLE_420PACK_EXTENSION, spvc.SPVC_FALSE);
            _ = spvc.spvc_compiler_options_set_bool(options, spvc.SPVC_COMPILER_OPTION_GLSL_SEPARATE_SHADER_OBJECTS, spvc.SPVC_FALSE);
            _ = spvc.spvc_compiler_install_compiler_options(compiler, options);
        }
    }

    // For MSL, SPIRV-Cross auto-remaps Vulkan bindings into compact MSL
    // slots — the UBO at Vulkan `binding = 1` typically ends up at
    // `[[buffer(0)]]` because `[[buffer]]`, `[[texture]]`, and
    // `[[sampler]]` are independent namespaces. That breaks the Swift /
    // Zig frontends which expect consistent slot numbers regardless of
    // which resources a given shader happens to use. Force an explicit
    // mapping that matches what the HLSL side emits naturally:
    //   iChannel0  → texture(0) + sampler(0)
    //   UBO        → buffer(1)
    //   iPrevFrame → texture(2) + sampler(2)
    //   iCellAge   → texture(3) + sampler(3)
    //   iCellText  → texture(4) + sampler(4)
    //   iRowOffset → texture(5) + sampler(5)
    //   iBelowFloats → texture(6) + sampler(6)
    if (target == .msl) {
        var bind_ubo: spvc.spvc_msl_resource_binding = undefined;
        spvc.spvc_msl_resource_binding_init(&bind_ubo);
        bind_ubo.stage = spvc.SpvExecutionModelFragment;
        bind_ubo.desc_set = 0;
        bind_ubo.binding = 1;
        bind_ubo.msl_buffer = 1;
        _ = spvc.spvc_compiler_msl_add_resource_binding(compiler, &bind_ubo);

        var bind_tex: spvc.spvc_msl_resource_binding = undefined;
        spvc.spvc_msl_resource_binding_init(&bind_tex);
        bind_tex.stage = spvc.SpvExecutionModelFragment;
        bind_tex.desc_set = 0;
        bind_tex.binding = 0;
        bind_tex.msl_texture = 0;
        bind_tex.msl_sampler = 0;
        _ = spvc.spvc_compiler_msl_add_resource_binding(compiler, &bind_tex);

        // Zonvie edit-effect samplers. Registered unconditionally: a shader
        // that never references them produces no binding at all, and an
        // unused mapping is ignored.
        for ([_]u32{ 2, 3, 4, 5, 6 }) |slot| {
            var bind_edit: spvc.spvc_msl_resource_binding = undefined;
            spvc.spvc_msl_resource_binding_init(&bind_edit);
            bind_edit.stage = spvc.SpvExecutionModelFragment;
            bind_edit.desc_set = 0;
            bind_edit.binding = slot;
            bind_edit.msl_texture = slot;
            bind_edit.msl_sampler = slot;
            _ = spvc.spvc_compiler_msl_add_resource_binding(compiler, &bind_edit);
        }
    }

    var compiled_src: [*c]const u8 = undefined;
    if (spvc.spvc_compiler_compile(compiler, &compiled_src) != spvc.SPVC_SUCCESS) {
        return CompileError.CrossCompileFailed;
    }

    // The returned string is owned by the context (freed on destroy) —
    // dupe it into caller-owned memory before the defer cleans up.
    const src_slice = std.mem.span(compiled_src);
    return alloc.dupe(u8, src_slice) catch CompileError.OutOfMemory;
}

/// The reference Thymer shader, compiled for real by the tests below. Kept
/// in the source rather than read from disk so the test is hermetic; it is
/// the same shape as tmp/shaders/thymer.glsl and exercises every new input.
const thymer_reference_glsl =
    \\const float EDIT_DURATION_S = 0.15;
    \\const float GHOST_TAU_S = 0.05;
    \\float sdRoundBox(vec2 p, vec2 h, float r) {
    \\    vec2 q = abs(p) - h + r;
    \\    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
    \\}
    \\bool insideCursorRect(vec2 p, vec4 rect) {
    \\    return p.x >= rect.x && p.x <= rect.x + rect.z &&
    \\           p.y >= rect.y - rect.w && p.y <= rect.y;
    \\}
    \\void mainImage(out vec4 fragColor, in vec2 fragCoord) {
    \\    vec2 uv = fragCoord / iResolution.xy;
    \\    vec4 base = texture(iChannel0, uv);
    \\    if (zonvieCellText(fragCoord) == 0x5Bu) base.g += 0.1;
    \\    if ((iTime - iTimeLastEdit) <= EDIT_DURATION_S) {
    \\        float t = clamp(zonvieCellAge(fragCoord) / EDIT_DURATION_S, 0.0, 1.0);
    \\        if (t < 1.0) {
    \\            float scale = max(iCellSize.y, 1.0) / 20.0;
    \\            vec4 cur = texture(iChannel0, uv) * scale;
    \\            vec4 prev = cur;
    \\            if (!insideCursorRect(fragCoord, iCurrentCursor) &&
    \\                !insideCursorRect(fragCoord, iPreviousCursor)) {
    \\                prev = texture(iPrevFrame, uv);
    \\            }
    \\            base = mix(cur, prev, exp(-iTimeDelta / GHOST_TAU_S));
    \\        }
    \\    }
    \\    if ((iCurrentCursorStyle == 2 || iCurrentCursorStyle == 3) && iCursorVisible != 0) {
    \\        vec2 p = fragCoord - vec2(iCurrentCursor.x, iCurrentCursor.y);
    \\        float sd = sdRoundBox(p, iCurrentCursor.zw * 0.5, 1.5);
    \\        float a = 1.0 - smoothstep(-0.5, 0.5, sd);
    \\        base.rgb = mix(base.rgb, iCurrentCursorColor.rgb, a);
    \\    }
    \\    fragColor = base;
    \\}
;

test "preamble iLayers offsets match zonvie_shader_uniforms" {
    // std140 alignment silently shifts every field below a misaligned one,
    // which compiles fine and then reads the wrong bytes at runtime — that is
    // exactly how the cursor style ended up reading past the end of the
    // buffer. Compile a shader that reads the LAST field and check the
    // generated MSL addresses the struct we actually upload.
    const glsl =
        \\void mainImage(out vec4 fragColor, in vec2 fragCoord) {
        \\    float a = iCellSize.x + iGridOrigin.y + iTimeLastEdit;
        \\    float b = float(iCursorVisible + iCurrentCursorStyle + iPreviousCursorStyle);
        \\    float c = iCursorCellSize.x + float(iLayerCount + iRootRows) + iLayers[47].w;
        \\    c += float(iSplitRunCount.y) + iSplitRuns[32].w + zonvieGridOriginAt(fragCoord).x;
        \\    c += zonvieLayerRect(0).x + float(zonvieLayerCount() + zonvieLayerGrid(0)) + float(zonvieLayerFlags(0) & ZONVIE_SHADER_LAYER_FLOAT);
        \\    fragColor = vec4(a, b, c, 1.0);
        \\}
    ;
    const out = try compileGlslToTarget(std.testing.allocator, glsl, .msl);
    defer std.testing.allocator.free(out);

    // Walk the emitted MSL struct and confirm the field order survived the
    // round trip; a std140 shift reorders or inserts padding members here.
    const decl = std.mem.indexOf(u8, out, "iTimeCursorChange") orelse return error.NoUniformBlock;
    const tail = out[decl..];
    const i_cell = std.mem.indexOf(u8, tail, "iCellSize") orelse return error.NoCellSize;
    const i_orig = std.mem.indexOf(u8, tail, "zonvieSurfaceOrigin") orelse return error.NoGridOrigin;
    const i_last = std.mem.indexOf(u8, tail, "iTimeLastEdit") orelse return error.NoLastEdit;
    const i_vis = std.mem.indexOf(u8, tail, "iCursorVisible") orelse return error.NoCursorVisible;
    const i_cur = std.mem.indexOf(u8, tail, "iCurrentCursorStyle") orelse return error.NoCurStyle;
    const i_prev = std.mem.indexOf(u8, tail, "iPreviousCursorStyle") orelse return error.NoPrevStyle;
    try std.testing.expect(i_cell < i_orig);
    try std.testing.expect(i_orig < i_last);
    try std.testing.expect(i_last < i_vis);
    try std.testing.expect(i_vis < i_cur);
    try std.testing.expect(i_cur < i_prev);
    // The per-grid tail follows in order, and the table is one flat vec4
    // array, as zonvie_shader_uniforms lays it out.
    // Types as well as order: a vec3 there would still be in order and
    // without padding, and push every later field off its C offset.
    const i_ccs = std.mem.indexOf(u8, tail, "float2 iCursorCellSize") orelse return error.NoCursorCellSize;
    const i_cnt = std.mem.indexOf(u8, tail, "int iLayerCount") orelse return error.NoLayerCount;
    const i_rows = std.mem.indexOf(u8, tail, "int iRootRows") orelse return error.NoRootRows;
    const i_rects = std.mem.indexOf(u8, tail, "float4 iLayers[48]") orelse return error.NoLayers;
    try std.testing.expect(i_prev < i_ccs);
    try std.testing.expect(i_ccs < i_cnt);
    try std.testing.expect(i_cnt < i_rows);
    try std.testing.expect(i_rows < i_rects);
    // Nothing in between: a padding member there would move the table off
    // offset 208, where zonvie_shader_uniforms has it.
    const tail_region = tail[i_prev..i_rects];
    try std.testing.expect(std.mem.indexOf(u8, tail_region, "_zonvie_pad") == null);
    try std.testing.expect(std.mem.indexOf(u8, tail_region, "_m") == null);

    // The padding between iTimeCursorChange and iCellSize must be three
    // scalars. A vec2 there is the bug this test exists for: it aligns to 8
    // and pushes iCellSize from offset 160 to 168.
    const pad_region = tail[0..i_cell];
    try std.testing.expect(std.mem.indexOf(u8, pad_region, "float2 _zonvie_pad") == null);
    try std.testing.expect(std.mem.indexOf(u8, pad_region, "float2 iTsCursor") == null);
    // The three scalars are the Tree-sitter layer's cursor uniforms.
    try std.testing.expect(std.mem.indexOf(u8, pad_region, "iTsCursorFn") != null);
    try std.testing.expect(std.mem.indexOf(u8, pad_region, "iTsCursorScope") != null);
    try std.testing.expect(std.mem.indexOf(u8, pad_region, "iTsCursorNested") != null);
}

const ghostty_colour_glsl =
    \\void mainImage(out vec4 fragColor, in vec2 fragCoord) {
    \\    vec3 c = iCursorText.rgb + iBackgroundColor + iForegroundColor + iCursorColor;
    \\    fragColor = vec4(c + vec3(iLayers[47].w), 1.0);
    \\}
;

test "Ghostty colour uniforms sit at 976/992/1008/1024 in HLSL" {
    const out = try compileGlslToTarget(std.testing.allocator, ghostty_colour_glsl, .hlsl);
    defer std.testing.allocator.free(out);
    // packoffset(cN) is byte N*16: c61 = 976 ... c64 = 1024.
    try std.testing.expect(std.mem.indexOf(u8, out, "float4 _31_iLayers[48] : packoffset(c13);") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "float3 _31_iBackgroundColor : packoffset(c61);") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "float3 _31_iForegroundColor : packoffset(c62);") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "float3 _31_iCursorColor : packoffset(c63);") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "float3 _31_iCursorText : packoffset(c64);") != null);
    // The split runs follow at 1040 and 1056.
    try std.testing.expect(std.mem.indexOf(u8, out, "int2 _31_iSplitRunCount : packoffset(c65);") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "float4 _31_iSplitRuns[33] : packoffset(c66);") != null);
}

test "Ghostty colour uniforms sit at 976/992/1008/1024 in MSL" {
    const out = try compileGlslToTarget(std.testing.allocator, ghostty_colour_glsl, .msl);
    defer std.testing.allocator.free(out);
    // An MSL float3 is 16-byte aligned and sized, so four float3s straight
    // after the 768-byte table at 208 land on 976, 992, 1008, 1024. A
    // packed_float3 or a padding member would move them.
    try std.testing.expect(std.mem.indexOf(u8, out,
        \\    float4 iLayers[48];
        \\    float3 iBackgroundColor;
        \\    float3 iForegroundColor;
        \\    float3 iCursorColor;
        \\    float3 iCursorText;
        \\    int2 iSplitRunCount;
        \\    float4 iSplitRuns[33];
        \\};
    ) != null);
}

test "Ghostty colour uniforms sit at 976/992/1008/1024 in GL 3.3 GLSL" {
    const out = try compileGlslToTarget(std.testing.allocator, ghostty_colour_glsl, .glsl);
    defer std.testing.allocator.free(out);
    // std140 gives each vec3 a 16-byte slot after the vec4 array.
    try std.testing.expect(std.mem.indexOf(u8, out, "std140") != null);
    try std.testing.expect(std.mem.indexOf(u8, out,
        \\    vec4 iLayers[48];
        \\    vec3 iBackgroundColor;
        \\    vec3 iForegroundColor;
        \\    vec3 iCursorColor;
        \\    vec3 iCursorText;
        \\    ivec2 iSplitRunCount;
        \\    vec4 iSplitRuns[33];
        \\}
    ) != null);
}

test "a Phase 1 iCellText .r read and the per-cell accessors compile on all targets" {
    const glsl =
        \\void mainImage(out vec4 fragColor, in vec2 fragCoord) {
        \\    uint cp = texelFetch(iCellText, ivec2(0), 0).r;
        \\    vec3 c = zonvieCellFg(fragCoord) + zonvieCellBg(fragCoord) + zonvieCellFgAt(ivec2(1)) + zonvieCellBgAt(ivec2(1));
        \\    uint a = zonvieCellAttr(fragCoord) | zonvieCellAttrAt(ivec2(1)) | zonvieCellGroups(fragCoord) | zonvieCellGroupsAt(ivec2(1)) | zonvieCellAt4(ivec2(2)).x;
        \\    bool g = zonvieCellHasGroup(fragCoord, 0) || zonvieCellHasGroupAt(ivec2(1), 31);
        \\    bool b = (a & (ZONVIE_ATTR_BOLD | ZONVIE_ATTR_UNDERDASHED)) != 0u;
        \\    fragColor = vec4(c, float(cp) + (g || b ? 1.0 : 0.0));
        \\}
    ;
    inline for (.{ .msl, .hlsl, .glsl }) |t| {
        const out = try compileGlslToTarget(std.testing.allocator, glsl, t);
        defer std.testing.allocator.free(out);
        try std.testing.expect(out.len > 0);
    }
}

test "the preamble's layer flags match ZONVIE_SHADER_LAYER_* and a LOCAL_ROWS band reads iRowOffset" {
    // The header's values (abi_header_test pins c_api.SHADER_LAYER_* to
    // them); this module is also built alone, without c_api.
    const pairs = .{
        .{ "FLOAT", 1 << 0 },     .{ "FONT_GRID", 1 << 1 }, .{ "FOCUSABLE", 1 << 2 },
        .{ "BORDER", 1 << 3 },    .{ "LOCAL_ROWS", 1 << 4 },
    };
    inline for (pairs) |p| {
        const line = std.fmt.comptimePrint("#define ZONVIE_SHADER_LAYER_{s} {d}u\n", .{ p[0], p[1] });
        try std.testing.expect(std.mem.indexOf(u8, shadertoy_preamble, line) != null);
    }
    // The band path subtracts the row offset only under the flag; the
    // unflagged path adds a zero offset, which leaves its values exact.
    try std.testing.expect(std.mem.indexOf(u8, shadertoy_preamble,
        \\        float off = ((zonvieLayerFlags(i) & ZONVIE_SHADER_LAYER_LOCAL_ROWS) != 0u) ? zonvieLayerRowOffset(p, g.xy) : 0.0;
    ) != null);
    try std.testing.expect(std.mem.indexOf(u8, shadertoy_preamble, "texelFetch(iRowOffset, ivec2(c, r), 0)") != null);
    // Every cell helper that goes through zonvieCellGeom compiles on all targets.
    const glsl =
        \\void mainImage(out vec4 fragColor, in vec2 fragCoord) {
        \\    ivec2 cell = zonvieCellAt(fragCoord);
        \\    uint cp = zonvieCellText(fragCoord);
        \\    fragColor = vec4(float(cell.x), float(cell.y), float(cp), zonvieCellAge(fragCoord));
        \\}
    ;
    inline for (.{ .msl, .hlsl, .glsl }) |t| {
        const out = try compileGlslToTarget(std.testing.allocator, glsl, t);
        defer std.testing.allocator.free(out);
        try std.testing.expect(out.len > 0);
    }
}

test "ZONVIE_ATTR_* match ZONVIE_CELL_ATTR_* bits" {
    const hl = @import("highlight.zig");
    const pairs = .{
        .{ "BOLD", hl.STYLE_BOLD },               .{ "ITALIC", hl.STYLE_ITALIC },
        .{ "STRIKETHROUGH", hl.STYLE_STRIKETHROUGH }, .{ "UNDERLINE", hl.STYLE_UNDERLINE },
        .{ "UNDERCURL", hl.STYLE_UNDERCURL },     .{ "UNDERDOUBLE", hl.STYLE_UNDERDOUBLE },
        .{ "UNDERDOTTED", hl.STYLE_UNDERDOTTED }, .{ "UNDERDASHED", hl.STYLE_UNDERDASHED },
    };
    inline for (pairs) |p| {
        const line = std.fmt.comptimePrint("#define ZONVIE_ATTR_{s} {d}u\n", .{ p[0], p[1] });
        try std.testing.expect(std.mem.indexOf(u8, shadertoy_preamble, line) != null);
    }
}

test "a shader using the Ghostty colour names compiles on all targets" {
    inline for (.{ .msl, .hlsl, .glsl }) |t| {
        const out = try compileGlslToTarget(std.testing.allocator, ghostty_colour_glsl, t);
        defer std.testing.allocator.free(out);
        try std.testing.expect(out.len > 0);
    }
}

test "a Shadertoy shader compiles to GL 3.3 GLSL with name-bound resources" {
    const glsl =
        \\void mainImage(out vec4 fragColor, in vec2 fragCoord) {
        \\    vec2 uv = fragCoord / iResolution.xy;
        \\    fragColor = texture(iChannel0, uv) * (0.5 + 0.5 * sin(iTime));
        \\}
    ;
    const out = try compileGlslToTarget(std.testing.allocator, glsl, .glsl);
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.startsWith(u8, out, "#version 330"));
    try std.testing.expect(std.mem.indexOf(u8, out, "binding") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "zonvie_iChannel0Tex") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "ZonvieShaderUniforms") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "in vec2 vUV;") != null);
}

test "a GL 3.3 shader reading cell text declares iCellText and iRowOffset by name" {
    const glsl =
        \\void mainImage(out vec4 fragColor, in vec2 fragCoord) {
        \\    fragColor = vec4(float(zonvieCellText(ivec2(0))));
        \\}
    ;
    const out = try compileGlslToTarget(std.testing.allocator, glsl, .glsl);
    defer std.testing.allocator.free(out);
    // postfx.zig binds these names to units 4 and 5.
    try std.testing.expect(std.mem.indexOf(u8, out, "uniform usampler2D iCellText;") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "uniform sampler2D iRowOffset;") != null);
}

test "Thymer reference shader compiles to MSL with the Zonvie edit inputs" {
    const out = try compileGlslToTarget(std.testing.allocator, thymer_reference_glsl, .msl);
    defer std.testing.allocator.free(out);
    try std.testing.expect(out.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, out, "metal_stdlib") != null);
    // The slots CustomShaderPipeline.swift binds: iPrevFrame at 2, iCellAge at 3, iCellText at 4, iRowOffset at 5.
    try expectDeclaredAt(out, "iPrevFrame", "[[texture(2)]]");
    try expectDeclaredAt(out, "iCellAge", "[[texture(3)]]");
    try expectDeclaredAt(out, "iCellText", "[[texture(4)]]");
    try expectDeclaredAt(out, "iRowOffset", "[[texture(5)]]");
}

test "Thymer reference shader compiles to HLSL with the Zonvie edit inputs" {
    const out = try compileGlslToTarget(std.testing.allocator, thymer_reference_glsl, .hlsl);
    defer std.testing.allocator.free(out);
    try std.testing.expect(out.len > 0);
    // The slots d3d11_renderer.zig binds with PSSetShaderResources(2|3|4|5).
    try expectDeclaredAt(out, "iPrevFrame", "register(t2)");
    try expectDeclaredAt(out, "iCellAge", "register(t3)");
    try expectDeclaredAt(out, "iCellText", "register(t4)");
    try expectDeclaredAt(out, "iRowOffset", "register(t5)");
}

test "iBelowFloats sits at slot 6 on every target" {
    const glsl =
        \\void mainImage(out vec4 fragColor, in vec2 fragCoord) {
        \\    vec2 uv = fragCoord / iResolution.xy;
        \\    fragColor = texture(iBelowFloats, uv) + texture(iChannel0, uv);
        \\}
    ;
    const msl = try compileGlslToTarget(std.testing.allocator, glsl, .msl);
    defer std.testing.allocator.free(msl);
    try expectDeclaredAt(msl, "iBelowFloats", "[[texture(6)]]");
    const hlsl = try compileGlslToTarget(std.testing.allocator, glsl, .hlsl);
    defer std.testing.allocator.free(hlsl);
    try expectDeclaredAt(hlsl, "iBelowFloats", "register(t6)");
    const gl = try compileGlslToTarget(std.testing.allocator, glsl, .glsl);
    defer std.testing.allocator.free(gl);
    // postfx.zig binds this name to unit 6.
    try std.testing.expect(std.mem.indexOf(u8, gl, "uniform sampler2D zonvie_iBelowFloatsTex;") != null);
}

/// Fails unless some line of `out` declares `name` with `binding`.
fn expectDeclaredAt(out: []const u8, name: []const u8, binding: []const u8) !void {
    var it = std.mem.splitScalar(u8, out, '\n');
    while (it.next()) |line| {
        if (std.mem.indexOf(u8, line, name) != null and std.mem.indexOf(u8, line, binding) != null) return;
    }
    std.debug.print("no line declares {s} at {s}\n", .{ name, binding });
    return error.TestExpectedBinding;
}

test "Ghostty cursor_blaze shape still compiles against the extended preamble" {
    // The uniform additions are appended, so a shader written for the
    // 160-byte Ghostty-compatible block must keep compiling untouched.
    const glsl =
        \\float ease(float x) { return pow(1.0 - x, 10.0); }
        \\void mainImage(out vec4 fragColor, in vec2 fragCoord) {
        \\    fragColor = texture(iChannel0, fragCoord.xy / iResolution.xy);
        \\    vec4 cc = iCurrentCursor;
        \\    vec4 pc = iPreviousCursor;
        \\    float progress = clamp((iTime - iTimeCursorChange) / 0.5, 0.0, 1.0);
        \\    float d = distance(cc.xy, pc.xy) * ease(progress);
        \\    fragColor = mix(fragColor, iCurrentCursorColor, clamp(d, 0.0, 1.0) * 0.2);
        \\}
    ;
    const out = try compileGlslToTarget(std.testing.allocator, glsl, .msl);
    defer std.testing.allocator.free(out);
    try std.testing.expect(out.len > 0);
}

test "shaders referencing Ghostty's reserved iChannel1 still fail" {
    // Zonvie deliberately does NOT claim iChannel1..3; leaving them
    // undeclared is what keeps the slot free for a future Ghostty release.
    const glsl =
        \\void mainImage(out vec4 fragColor, in vec2 fragCoord) {
        \\    fragColor = texture(iChannel1, fragCoord.xy / iResolution.xy);
        \\}
    ;
    try std.testing.expectError(
        CompileError.ParseFailed,
        compileGlslToTarget(std.testing.allocator, glsl, .msl),
    );
}

test "compile trivial GLSL fragment shader to MSL" {
    const glsl =
        \\#version 450
        \\layout(location = 0) out vec4 fragColor;
        \\void main() {
        \\    fragColor = vec4(1.0, 0.0, 0.0, 1.0);
        \\}
    ;
    const out = try compileGlslToTarget(std.testing.allocator, glsl, .msl);
    defer std.testing.allocator.free(out);
    try std.testing.expect(out.len > 0);
    // MSL output should mention Metal's stdlib header.
    try std.testing.expect(std.mem.indexOf(u8, out, "metal_stdlib") != null);
}

test "compile trivial GLSL fragment shader to HLSL" {
    const glsl =
        \\#version 450
        \\layout(location = 0) out vec4 fragColor;
        \\void main() {
        \\    fragColor = vec4(0.0, 1.0, 0.0, 1.0);
        \\}
    ;
    const out = try compileGlslToTarget(std.testing.allocator, glsl, .hlsl);
    defer std.testing.allocator.free(out);
    try std.testing.expect(out.len > 0);
    // HLSL output should include a float4 main() declaration.
    try std.testing.expect(std.mem.indexOf(u8, out, "float4") != null);
}

test "compile Shadertoy-style mainImage source to MSL with auto-wrap" {
    // Real Ghostty/Shadertoy shape: samples iChannel0 AND references iTime.
    const glsl =
        \\void mainImage(out vec4 fragColor, in vec2 fragCoord) {
        \\    vec2 uv = fragCoord / iResolution.xy;
        \\    vec4 color = texture(iChannel0, uv);
        \\    fragColor = vec4(1.0 - color.x, 1.0 - color.y, 1.0 - color.z + 0.001 * sin(iTime), color.w);
        \\}
    ;
    const out = try compileGlslToTarget(std.testing.allocator, glsl, .msl);
    defer std.testing.allocator.free(out);
    try std.testing.expect(out.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, out, "metal_stdlib") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "iResolution") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "iTime") != null);
    // Pin the MSL resource mapping Swift relies on. Without the explicit
    // spvc_compiler_msl_add_resource_binding calls in crossCompileSpirv,
    // SPIRV-Cross auto-remaps the UBO to [[buffer(0)]] and the texture
    // sample falls over with garbage uniforms (observed as a pure-white
    // screen when negative.glsl was first tested on macOS).
    try std.testing.expect(std.mem.indexOf(u8, out, "[[buffer(1)]]") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "[[texture(0)]]") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "[[sampler(0)]]") != null);
}

test "compile Shadertoy-style mainImage source to HLSL with auto-wrap" {
    const glsl =
        \\void mainImage(out vec4 fragColor, in vec2 fragCoord) {
        \\    vec2 uv = fragCoord / iResolution.xy;
        \\    vec4 color = texture(iChannel0, uv);
        \\    fragColor = vec4(1.0 - color.x, 1.0 - color.y, 1.0 - color.z + 0.001 * sin(iTime), color.w);
        \\}
    ;
    const out = try compileGlslToTarget(std.testing.allocator, glsl, .hlsl);
    defer std.testing.allocator.free(out);
    try std.testing.expect(out.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, out, "iTime") != null);
    // HLSL preserves Vulkan binding indices by default.
    try std.testing.expect(std.mem.indexOf(u8, out, "register(b1)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "register(t0)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "register(s0)") != null);
}

test "screen-space texture wrappers never emit an implicit-gradient Sample" {
    // A gradient sample under divergent control flow makes D3DCompile try
    // to unroll the enclosing loop; with a variable trip count it hangs.
    const glsl =
        \\void mainImage(out vec4 fragColor, in vec2 fragCoord) {
        \\    vec3 acc = vec3(0.0);
        \\    int n = int(iTime) & 7;
        \\    for (int i = 0; i < n; i++) {
        \\        vec2 uv = (fragCoord + vec2(float(i), 0.0)) / iResolution.xy;
        \\        vec3 c = texture(iChannel0, uv).rgb;
        \\        if (c.r < 0.5) continue;
        \\        acc += c + texture(iPrevFrame, uv).rgb;
        \\    }
        \\    fragColor = vec4(acc, 1.0);
        \\}
    ;
    const out = try compileGlslToTarget(std.testing.allocator, glsl, .hlsl);
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, ".Sample(") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "zonvie_iChannel0Tex.SampleLevel(") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "zonvie_iPrevFrameTex.SampleLevel(") != null);
}

test "ZONVIE_SHADER_ALPHA hands the alpha to the shader under preserve_alpha" {
    // The colour the shader writes, alpha included, reaches the output only
    // when the shader opted in; plain preserve_alpha replaces the alpha with
    // the terminal's.
    const body =
        \\void mainImage(out vec4 fragColor, in vec2 fragCoord) {
        \\    fragColor = vec4(texture(iChannel0, fragCoord / iResolution.xy).rgb, 0.375);
        \\}
    ;
    const owned = try compileGlslToTarget(std.testing.allocator, "#define ZONVIE_PRESERVE_ALPHA 1\n#define ZONVIE_SHADER_ALPHA 1\n" ++ body, .msl);
    defer std.testing.allocator.free(owned);
    try std.testing.expect(std.mem.indexOf(u8, owned, "out.zonvie_fragColor = color;") != null);

    const pinned = try compileGlslToTarget(std.testing.allocator, "#define ZONVIE_PRESERVE_ALPHA 1\n" ++ body, .msl);
    defer std.testing.allocator.free(pinned);
    try std.testing.expect(std.mem.indexOf(u8, pinned, "out.zonvie_fragColor = color;") == null);
}

const groups_body =
    \\void mainImage(out vec4 fragColor, in vec2 fragCoord) {
    \\    fragColor = vec4(float(zonvieCellGroups(fragCoord)), 0.0, 0.0, 1.0);
    \\}
;

test "compile ex: the cell readers see the chain's range from bit 0" {
    const alloc = std.testing.allocator;
    const wrapped = try wrapShadertoyEx(alloc, groups_body, 5, 3);
    defer alloc.free(wrapped);
    try std.testing.expect(std.mem.startsWith(u8, wrapped, "#version 450\n"));
    try std.testing.expect(std.mem.indexOf(u8, wrapped, "#define ZONVIE_HL_SHIFT 5u") != null);
    try std.testing.expect(std.mem.indexOf(u8, wrapped, "#define ZONVIE_HL_MASK 7u") != null);
    try std.testing.expect(std.mem.indexOf(u8, wrapped, "(t.w >> ZONVIE_HL_SHIFT) & ZONVIE_HL_MASK") != null);
    const out = try compileGlslToTargetEx(alloc, groups_body, .glsl, 5, 3);
    defer alloc.free(out);
    try std.testing.expect(out.len > 0);
}

test "compile ex: shift 0 count 32 produces the same text as the plain compile" {
    const alloc = std.testing.allocator;
    for ([_]Target{ .msl, .hlsl, .glsl }) |t| {
        const plain = try compileGlslToTarget(alloc, groups_body, t);
        defer alloc.free(plain);
        const ex = try compileGlslToTargetEx(alloc, groups_body, t, 0, 32);
        defer alloc.free(ex);
        try std.testing.expectEqualStrings(plain, ex);
    }
    const wrapped = try wrapShadertoyEx(alloc, groups_body, 0, 32);
    defer alloc.free(wrapped);
    try std.testing.expect(std.mem.indexOf(u8, wrapped, "#define ZONVIE_HL_MASK 0xFFFFFFFFu") != null);
}

test "compile ex: count 0 masks every bit" {
    const alloc = std.testing.allocator;
    const wrapped = try wrapShadertoyEx(alloc, groups_body, 0, 0);
    defer alloc.free(wrapped);
    try std.testing.expect(std.mem.indexOf(u8, wrapped, "#define ZONVIE_HL_MASK 0u") != null);
    const out = try compileGlslToTargetEx(alloc, groups_body, .msl, 0, 0);
    defer alloc.free(out);
    try std.testing.expect(out.len > 0);
}

test "the sample shaders in contrib/shaders compile on all targets" {
    const io = @import("clock.zig").io();
    const names = [_][]const u8{ "ts_spotlight", "ts_threads", "ts_gutter_glyphs", "ts_strata", "ts_faultline", "ts_zoom", "ts_literals", "diff_ribbons" };
    for (names) |name| {
        var path_buf: [96]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "contrib/shaders/{s}.glsl", .{name});
        const src = try std.Io.Dir.cwd().readFileAlloc(io, path, std.testing.allocator, .limited(1 << 20));
        defer std.testing.allocator.free(src);
        for ([_]Target{ .msl, .hlsl, .glsl }) |target| {
            const out = compileGlslToTarget(std.testing.allocator, src, target) catch |e| {
                std.debug.print("{s} -> {s}: {any}\n", .{ name, @tagName(target), e });
                return e;
            };
            std.testing.allocator.free(out);
        }
    }
}
