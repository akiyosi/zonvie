//! The main window's post-processing: the neon glow bloom
//! (vim.g.zonvie_glow) and the custom shader chain ([shaders] in
//! config.toml). When either is active the grid is drawn into an offscreen
//! texture, stored top-down as the Shadertoy preamble's vUV expects; the
//! bloom is added onto it, then each custom shader reads the previous
//! output and the last one writes the window's framebuffer. Same passes as
//! the D3D11 renderer (windows/shaders/main.hlsl, PSKawase*); the chain's
//! geometry is the core's (glow_chain.zig). Each PostFx is used only on the
//! main thread with its surface's GL context current. That context may be
//! shared with other surfaces' (objects are shared, binding state is per
//! context), so a PostFx never relies on a binding another one left.
//!
//! Texture units and the uniform block binding are the preamble's
//! (core.shader_binding). Before a chain draws, every unit its program can
//! sample is bound here, to a fallback (`black`, `zero_text`) when the input
//! is absent: iPrevFrame, iCellAge and iRowOffset always (the preamble's
//! zonvieRowOffset reads iRowOffset without the source naming an edit
//! input), iCellText and iBelowFloats when the chain's source reads them
//! (uses_cell_text / uses_below, which every reader of those sets). A unit
//! left unbound keeps another PostFx's texture on a shared context, and no
//! program that could sample it runs then.

const std = @import("std");
const core = @import("zonvie_core");
const clock = core.clock;
const gl = @import("../gl.zig");
const App = @import("../app.zig").App;
const gl_renderer = @import("gl_renderer.zig");
const applog = @import("../app_log.zig");
const shader_inputs = @import("../shader_inputs.zig");
const layer_geom = @import("../layer_geom.zig");
const frame_damage = @import("../frame_damage.zig");

const glow_chain = core.glow_chain;
const Uniforms = core.zonvie_shader_uniforms;
const binding = core.shader_binding;

/// The GL texture unit of a preamble binding.
fn texUnit(comptime b: comptime_int) gl.GLenum {
    return gl.GL_TEXTURE0 + b;
}

/// A colour target: a texture and the framebuffer that renders into it.
const Rt = struct {
    fbo: u32 = 0,
    tex: u32 = 0,
    w: u32 = 0,
    h: u32 = 0,

    /// (Re)allocates at w x h; a no-op at that size already.
    fn ensure(self: *Rt, w: u32, h: u32) void {
        if (self.tex != 0 and self.w == w and self.h == h) return;
        if (self.tex == 0) gl.glGenTextures(1, &self.tex);
        if (self.fbo == 0) gl.glGenFramebuffers(1, &self.fbo);
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.tex);
        gl.glTexImage2D(gl.GL_TEXTURE_2D, 0, gl.GL_RGBA8, @intCast(w), @intCast(h), 0, gl.GL_RGBA, gl.GL_UNSIGNED_BYTE, null);
        gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MIN_FILTER, gl.GL_LINEAR);
        gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MAG_FILTER, gl.GL_LINEAR);
        gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_WRAP_S, gl.GL_CLAMP_TO_EDGE);
        gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_WRAP_T, gl.GL_CLAMP_TO_EDGE);
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.fbo);
        gl.glFramebufferTexture2D(gl.GL_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT0, gl.GL_TEXTURE_2D, self.tex, 0);
        // A new texture holds garbage, and a target is sampled before every
        // pixel of it is drawn.
        gl.glClearColor(0, 0, 0, 0);
        gl.glClear(gl.GL_COLOR_BUFFER_BIT);
        self.w = w;
        self.h = h;
    }

    fn deinit(self: *Rt) void {
        if (self.fbo != 0) gl.glDeleteFramebuffers(1, &self.fbo);
        if (self.tex != 0) gl.glDeleteTextures(1, &self.tex);
        self.* = .{};
    }
};

/// A fullscreen pass program: our vertex stage and a fragment stage.
const Pass = struct {
    prog: u32 = 0,
    u_to_screen: i32 = -1,
    u_tex: i32 = -1,
    u_scale: i32 = -1,
    u_radius: i32 = -1,
};

/// One compiled custom shader.
const Custom = struct {
    pass: Pass = .{},
    u_prev: i32 = -1,
    u_age: i32 = -1,
    needs_animation: bool = false,
    /// Reads iPrevFrame (frontend_rules.shaderUsesPrevFrame).
    uses_prev: bool = false,
    /// Reads iCellAge or its companions (frontend_rules.shaderUsesEditInputs).
    uses_edit: bool = false,
    /// Reads iCellText (frontend_rules.shaderUsesCellText).
    uses_cell_text: bool = false,
    /// Declares `@zonvie-owns-cursor` (frontend_rules.shaderOwnsCursor).
    owns_cursor: bool = false,
    /// Reads iBelowFloats (frontend_rules.shaderUsesBelowFloats).
    uses_below: bool = false,
};

const max_custom = 8;

/// One compiled chain: the [shaders] chain or a Neovim-defined one. Owns its
/// programs; `PostFx.custom` holds copies of the applied chain's passes.
pub const Chain = struct {
    generation: u32 = 0,
    passes: [max_custom]Custom = @splat(.{}),
    len: usize = 0,
    animating: bool = false,
    uses_prev: bool = false,
    uses_edit: bool = false,
    uses_cell_text: bool = false,
    owns_cursor: bool = false,
    uses_below: bool = false,

    fn add(self: *Chain, c: Custom) void {
        self.passes[self.len] = c;
        self.len += 1;
        if (c.needs_animation) self.animating = true;
        if (c.uses_prev) self.uses_prev = true;
        if (c.uses_edit) self.uses_edit = true;
        if (c.uses_cell_text) self.uses_cell_text = true;
        if (c.owns_cursor) self.owns_cursor = true;
        if (c.uses_below) self.uses_below = true;
    }

    /// Context current.
    fn deinit(self: *Chain) void {
        for (self.passes[0..self.len]) |c| gl.glDeleteProgram(c.pass.prog);
        self.* = .{};
    }
};

/// The core's registry limit (shader_registry.max_chains): the cache never
/// holds more chains than the core lists.
const max_named = 16;

const Named = struct {
    name_buf: [core.SHADER_NAME_MAX + 1]u8 = undefined,
    name_len: usize = 0,
    chain: Chain = .{},

    fn name(self: *const Named) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

/// The chains defined from Neovim, compiled (App.shader_named). One cache
/// for every PostFx: all surfaces draw on the one GL context
/// (linux/wl/window.c), so a program compiled for one window is the same
/// object in all, and a chain is compiled once however many windows show
/// it. Main thread, a context current. Whichever PostFx syncs first after a
/// change compiles, replaces or drops an entry; every other PostFx has that
/// change still unseen (App.shader_chains_rev) and syncs before it draws
/// again, where syncChains drops the passes it copied from an entry that
/// is gone or replaced.
pub const NamedCache = struct {
    named: [max_named]Named = @splat(.{}),
    len: usize = 0,
};

/// Which chain `PostFx.custom` holds; `unset` until the first apply.
const Applied = struct {
    kind: enum { unset, none, default, named } = .unset,
    name_buf: [core.SHADER_NAME_MAX + 1]u8 = undefined,
    name_len: usize = 0,
    generation: u32 = 0,

    fn name(self: *const Applied) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

pub const PostFx = struct {
    ready: bool = false,
    failed: bool = false,
    vao: u32 = 0,
    copy: Pass = .{},
    down: Pass = .{},
    up: Pass = .{},
    scene: Rt = .{},
    extract: Rt = .{},
    mips: [glow_chain.mip_count]Rt = @splat(.{}),
    ping: [2]Rt = @splat(.{}),
    /// The applied chain's passes, copied from `default_chain` or an
    /// App.shader_named entry (which own the programs); the flags below are
    /// that chain's.
    custom: [max_custom]Custom = @splat(.{}),
    custom_len: usize = 0,
    default_chain: Chain = .{},
    applied: Applied = .{},
    /// App.shader_chains_rev as of this PostFx's last syncChains.
    chains_seen: u32 = 0,
    ubo: u32 = 0,
    /// 1x1 black: what iPrevFrame and iCellAge read when no shader uses them.
    black: u32 = 0,
    /// The previous frame's final output, top-down, when a shader reads
    /// iPrevFrame; `out` takes this frame's, and the two swap.
    prev: Rt = .{},
    out: Rt = .{},
    uses_prev: bool = false,
    /// This surface's iCellAge: cols x rows R32F of edit times, when a shader
    /// reads it.
    age_tex: u32 = 0,
    age_cols: u32 = 0,
    age_rows: u32 = 0,
    age_cache: core.cell_age_store.SyncCache = .{},
    uses_edit: bool = false,
    /// This surface's iCellText: the store's cols x rows RGBA32UI cell
    /// texels, when a shader reads it; `zero_text` (1x1) until a row arrives.
    text_tex: u32 = 0,
    text_cols: u32 = 0,
    text_rows: u32 = 0,
    text_cache: core.cell_text_store.SyncCache = .{},
    zero_text: u32 = 0,
    uses_cell_text: bool = false,
    /// The store's mirror, copied under the App.mu hold that drew the scene
    /// and uploaded after it; grows only with the cell grid.
    text_scratch: std.ArrayListUnmanaged(u32) = .empty,
    /// The scratch holds a copy not yet uploaded.
    text_staged: bool = false,
    /// A copy could not be taken: the next frame forces a full sync.
    text_lost: bool = false,
    /// iRowOffset, sized like iCellAge, when a shader reads edit inputs.
    row_offsets: shader_inputs.RowOffsets = .{},
    row_tex: u32 = 0,
    row_cols: u32 = 0,
    row_rows: u32 = 0,
    /// Some loaded shader draws the cursor itself.
    owns_cursor: bool = false,
    /// iBelowFloats: the surface drawn again without its float layers and
    /// cursor, when a loaded shader reads it; created at first need or a
    /// size change and kept.
    below: Rt = .{},
    uses_below: bool = false,
    /// iDate's date fields and the wall-clock second they were taken at:
    /// localtime runs at most once a second.
    date_second: i64 = -1,
    date_ymds: [4]f32 = .{ 0, 0, 0, 0 },
    /// Some shader reads time: the frame clock keeps drawing.
    animating: bool = false,
    start_ns: i128 = 0,
    last_ns: i128 = 0,
    frame: i32 = 0,
    uniforms: Uniforms = .{},
    cursor_cur: [4]f32 = .{ 0, 0, 0, 0 },
    /// The core's (grid, chain name) list as of the last syncChains or
    /// reconcileWindows re-read.
    win_names: [max_win]core.zonvie_shader_window_chain = undefined,
    win_names_len: usize = 0,
    /// windowChainUnnamedKey of the last reconcileWindows: the names are
    /// read again there when it changes to non-zero.
    win_unnamed_key: u64 = 0,
    /// This surface's window chains (reconcileWindows), in no order (the
    /// stage walks the plan); entries past `win_len` hold only their CPU row-offset buffers for reuse.
    win: [max_win]WinChain = @splat(.{}),
    win_len: usize = 0,
    /// Some window chain reads time: the frame clock keeps drawing.
    win_animating: bool = false,
    /// Some window chain reads iCellText: the scene's hold stages it.
    win_text: bool = false,
    /// The frame the window stage composes: the scene with each window's
    /// result pasted, what the whole-surface chain then reads. Held while
    /// `win_len != 0`.
    wcomp: Rt = .{},
    /// `scene` and `wcomp` hold the last frame as the window stage left
    /// them (the scene without the scrollbar and overlays, `wcomp` composed
    /// and with them) and nothing drew into them since: the next frame may
    /// repaint bands of them (renderBands).
    kept: bool = false,
    /// StagePlan.signature of the frame `wcomp` holds.
    stage_sig: u64 = 0,
    /// A window chain's iBelowFloats: 1x1 of the editor's background
    /// (`win_bg_rgb`), held while some window chain reads it.
    win_bg: u32 = 0,
    win_bg_rgb: u32 = 0,
    win_bg_opacity: f32 = 1,
    /// frontend_rules.windowChainLimitNote's state for this surface.
    win_limit_logged: u32 = 0,
    /// `prev` holds a frame the whole-surface chain wrote at this size.
    /// While false, iPrevFrame reads the chain's input.
    prev_primed: bool = false,
};

/// Whether surface `surface_id`'s root grid is a Neovim window, which can
/// have a chain (windows app.zig rootGridIsWindow): an external window's,
/// whose surface id is its root grid's (ext_window.open). The main
/// surface's root is the container grid 1.
fn rootIsWindow(surface_id: i64) bool {
    return surface_id != 1;
}

/// The layers of `layers` (a surface's, root first) that are windows: all
/// of an external surface's, all but the root of the main surface's. The
/// one answer reconcileWindows and the stage plan share.
fn surfaceWindowLayers(surface_id: i64, layers: []const core.Layer) []const core.Layer {
    if (rootIsWindow(surface_id)) return layers;
    return if (layers.len > 1) layers[1..] else layers[0..0];
}

/// The core's limit on window assignments (SHADER_WINDOW_CHAINS_MAX).
const max_win = 16;
/// The flagged layers a reconcile looks at.
const max_flagged = core.frontend_rules.window_chain_flagged_layers_max;

/// Log that surface `p` has `count` of what `limit` bounds, once each time
/// the limit is passed (frontend_rules.windowChainLimitNote).
fn noteWindowLimit(p: *PostFx, limit: core.frontend_rules.WindowChainLimit, count: usize) void {
    var buf: [128]u8 = undefined;
    if (core.frontend_rules.windowChainLimitNote(&p.win_limit_logged, limit, count, &buf)) |line| {
        applog.appLog("{s}\n", .{line});
    }
}

/// What `e`'s window holds for `chain` (frontend_rules.windowChainNeeds).
fn winNeeds(e: *const WinChain, chain: *const Chain, cols: u32, rows: u32) core.frontend_rules.WindowChainNeeds {
    return core.frontend_rules.windowChainNeeds(.{
        .passes = chain.len,
        .uses_prev_frame = chain.uses_prev,
        .uses_below_floats = chain.uses_below,
        .uses_edit_inputs = chain.uses_edit or chain.uses_cell_text,
    }, .{ .is_float = e.float, .translucent = e.translucent }, cols, rows);
}
comptime {
    std.debug.assert(max_win == core.SHADER_WINDOW_CHAINS_MAX);
}

/// One window that draws through a shader chain of its own: a window of the
/// main surface, or an external window's root or a float hosted on it (macOS
/// SurfaceWindowChainState, windows d3d11 WindowChain). Every colour target
/// is exactly `w` x `h`, the layer's draw size, top-down like every
/// offscreen target here. Main thread, its surface's context current.
pub const WinChain = struct {
    grid_id: i64 = 0,
    w: u32 = 0,
    h: u32 = 0,
    /// The layer's cell grid: the size of `age_tex` and `row_tex`.
    cols: u32 = 0,
    rows: u32 = 0,
    /// The chain this window runs: a `PostFx.named` entry, found by name
    /// each frame and run only at `generation`.
    name_buf: [core.SHADER_NAME_MAX + 1]u8 = undefined,
    name_len: usize = 0,
    generation: u32 = 0,
    /// The layer alone over the background, then the cursor.
    input: Rt = .{},
    /// The last pass's target: what the paste reads.
    output: Rt = .{},
    /// Between passes, held while the chain has more than one.
    ping: [2]Rt = @splat(.{}),
    /// iPrevFrame, held while the chain reads it; swapped with `output`
    /// after the paste.
    prev: Rt = .{},
    /// `prev` holds a frame this chain wrote at this size. While false,
    /// iPrevFrame reads the input.
    prev_primed: bool = false,
    /// The layer is translucent: its input is drawn over nothing and its
    /// result laid over the frame under it. `float`: it is a win_float_pos
    /// float. Both as of the last reconcile; a layer that differs now is
    /// drawn plain until the next one.
    translucent: bool = false,
    float: bool = false,
    /// The frame under the window, held while `translucent` or while it is
    /// a `float` whose chain reads iBelowFloats.
    below: Rt = .{},
    /// The texture holding this frame's result; 0 until the chain ran in
    /// this frame's window stage.
    result: u32 = 0,
    /// The window is its surface's root (an external window): its iCellAge
    /// is the surface's own texture (`PostFx.age_tex`), as a store has one
    /// texture, and `age_tex` stays 0.
    root: bool = false,
    /// iCellAge (this grid's store) and iRowOffset (this window's own
    /// cells, origin zero), held while the chain reads the edit inputs.
    age_tex: u32 = 0,
    age_fresh: bool = false,
    age_cache: core.cell_age_store.SyncCache = .{},
    row_tex: u32 = 0,
    /// CPU memory: kept across unrealize and reuse of the slot, freed by deinit.
    row_offsets: shader_inputs.RowOffsets = .{},
    /// iCurrentCursor / iPreviousCursor in this window's pixels
    /// (core.windowCursorStep).
    cursor: core.zonvie_window_cursor = .{},
    /// `output` holds the chain's result over the uniforms `ran_u`
    /// (`comparable`); false until the chain ran on these textures.
    ran: bool = false,
    ran_u: Uniforms = .{},

    fn name(self: *const WinChain) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    /// Deletes every GL object; keeps the CPU row offsets. Context current.
    fn releaseGl(self: *WinChain) void {
        self.input.deinit();
        self.output.deinit();
        for (&self.ping) |*r| r.deinit();
        self.prev.deinit();
        self.below.deinit();
        deleteTex(&self.age_tex);
        deleteTex(&self.row_tex);
        const ro = self.row_offsets;
        self.* = .{ .row_offsets = ro };
    }
};

/// Whether a surface drawn with `p` needs the offscreen path this frame.
pub fn active(app: *App, p: *const PostFx) bool {
    if (p.failed) return false;
    if (p.custom_len != 0) return true;
    if (p.win_len != 0) return true;
    const cp = app.corep orelse return false;
    return core.zonvie_core_get_glow_enabled(cp);
}

const vertex_src =
    \\#version 330 core
    \\// A triangle covering the target. UV is top-left origin, as the
    \\// Shadertoy preamble expects: offscreen textures are stored top-down,
    \\// and the screen (row 0 at the bottom) flips it back.
    \\uniform int u_to_screen;
    \\out vec2 vUV;
    \\void main() {
    \\    vec2 p = vec2(gl_VertexID == 1 ? 3.0 : -1.0, gl_VertexID == 2 ? 3.0 : -1.0);
    \\    gl_Position = vec4(p, 0.0, 1.0);
    \\    vec2 uv = (p + 1.0) * 0.5;
    \\    vUV = u_to_screen == 1 ? vec2(uv.x, 1.0 - uv.y) : uv;
    \\}
;

const copy_src =
    \\#version 330 core
    \\uniform sampler2D u_tex;
    \\uniform float u_scale;
    \\in vec2 vUV;
    \\out vec4 o;
    \\void main() { o = texture(u_tex, vUV) * u_scale; }
;

// Dual Kawase, as PSKawaseDown / PSKawaseUp; u_radius stretches the taps.
const down_src =
    \\#version 330 core
    \\uniform sampler2D u_tex;
    \\uniform float u_radius;
    \\in vec2 vUV;
    \\out vec4 o;
    \\void main() {
    \\    vec2 hp = (0.5 * u_radius) / vec2(textureSize(u_tex, 0));
    \\    vec4 s = texture(u_tex, vUV) * 4.0;
    \\    s += texture(u_tex, vUV + vec2(-hp.x, -hp.y));
    \\    s += texture(u_tex, vUV + vec2( hp.x, -hp.y));
    \\    s += texture(u_tex, vUV + vec2(-hp.x,  hp.y));
    \\    s += texture(u_tex, vUV + vec2( hp.x,  hp.y));
    \\    o = s / 8.0;
    \\}
;

const up_src =
    \\#version 330 core
    \\uniform sampler2D u_tex;
    \\uniform float u_radius;
    \\in vec2 vUV;
    \\out vec4 o;
    \\void main() {
    \\    vec2 hp = (0.5 * u_radius) / vec2(textureSize(u_tex, 0));
    \\    vec4 s = vec4(0.0);
    \\    s += texture(u_tex, vUV + vec2(-hp.x * 2.0, 0.0));
    \\    s += texture(u_tex, vUV + vec2(-hp.x,  hp.y)) * 2.0;
    \\    s += texture(u_tex, vUV + vec2(0.0,  hp.y * 2.0));
    \\    s += texture(u_tex, vUV + vec2( hp.x,  hp.y)) * 2.0;
    \\    s += texture(u_tex, vUV + vec2( hp.x * 2.0, 0.0));
    \\    s += texture(u_tex, vUV + vec2( hp.x, -hp.y)) * 2.0;
    \\    s += texture(u_tex, vUV + vec2(0.0, -hp.y * 2.0));
    \\    s += texture(u_tex, vUV + vec2(-hp.x, -hp.y)) * 2.0;
    \\    o = s / 12.0;
    \\}
;

fn compileStage(kind: gl.GLenum, src: []const u8, what: []const u8, err: ?*ErrText) ?u32 {
    const sh = gl.glCreateShader(kind);
    const srcs = [_][*c]const u8{src.ptr};
    const lens = [_]gl.GLint{@intCast(src.len)};
    gl.glShaderSource(sh, 1, &srcs, &lens);
    gl.glCompileShader(sh);
    var ok: gl.GLint = 0;
    gl.glGetShaderiv(sh, gl.GL_COMPILE_STATUS, &ok);
    if (ok != 0) return sh;
    var buf: [2048]u8 = undefined;
    var n: gl.GLsizei = 0;
    gl.glGetShaderInfoLog(sh, buf.len, &n, &buf);
    applog.appLog("[postfx] {s} compile failed: {s}\n", .{ what, buf[0..@intCast(n)] });
    if (err) |e| e.set("{s}", .{buf[0..@intCast(n)]});
    gl.glDeleteShader(sh);
    return null;
}

fn link(fs_src: []const u8, what: []const u8, err: ?*ErrText) ?Pass {
    const vs = compileStage(gl.GL_VERTEX_SHADER, vertex_src, "fullscreen vertex", err) orelse return null;
    defer gl.glDeleteShader(vs);
    const fs = compileStage(gl.GL_FRAGMENT_SHADER, fs_src, what, err) orelse return null;
    defer gl.glDeleteShader(fs);
    const prog = gl.glCreateProgram();
    gl.glAttachShader(prog, vs);
    gl.glAttachShader(prog, fs);
    gl.glLinkProgram(prog);
    var ok: gl.GLint = 0;
    gl.glGetProgramiv(prog, gl.GL_LINK_STATUS, &ok);
    if (ok == 0) {
        var buf: [2048]u8 = undefined;
        var n: gl.GLsizei = 0;
        gl.glGetProgramInfoLog(prog, buf.len, &n, &buf);
        applog.appLog("[postfx] {s} link failed: {s}\n", .{ what, buf[0..@intCast(n)] });
        if (err) |e| e.set("{s}", .{buf[0..@intCast(n)]});
        gl.glDeleteProgram(prog);
        return null;
    }
    return .{
        .prog = prog,
        .u_to_screen = gl.glGetUniformLocation(prog, "u_to_screen"),
        .u_tex = gl.glGetUniformLocation(prog, "u_tex"),
        .u_scale = gl.glGetUniformLocation(prog, "u_scale"),
        .u_radius = gl.glGetUniformLocation(prog, "u_radius"),
    };
}

/// Main thread, `p`'s context current, before `active`: builds `p` when a
/// shader chain may need it, and follows the core's chains when they changed
/// since this PostFx last looked. Every notification bumps
/// App.shader_chains_rev, so one that came before this PostFx existed, or
/// while it was unrealized, is still unseen here and is handled now. With no
/// [shaders] chain and no chain ever defined from Neovim this is one atomic
/// load: the frame costs what it did.
pub fn prepare(app: *App, p: *PostFx) void {
    const rev = app.shader_chains_rev.load(.acquire);
    if (p.ready) {
        if (rev != p.chains_seen) syncChains(app, p);
        return;
    }
    if (p.failed) return;
    if (app.shader_paths.len != 0 or rev != 0) _ = setup(app, p);
}

/// Builds the basic passes (copy, Kawase, the uniform buffer, the fallback
/// textures), then the [shaders] chain and the Neovim-defined ones. Once per
/// context. Only a basic pass failing sets `failed`, which turns
/// post-processing off for good rather than drawing nothing; a shader that
/// fails is skipped ([shaders]) or leaves the cached chain (Neovim).
fn setup(app: *App, p: *PostFx) bool {
    if (p.ready) return true;
    if (p.failed) return false;
    p.failed = true;
    gl.glGenVertexArrays(1, &p.vao);
    p.copy = link(copy_src, "copy", null) orelse return false;
    p.down = link(down_src, "kawase down", null) orelse return false;
    p.up = link(up_src, "kawase up", null) orelse return false;
    gl.glGenBuffers(1, &p.ubo);
    gl.glBindBuffer(gl.GL_UNIFORM_BUFFER, p.ubo);
    gl.glBufferData(gl.GL_UNIFORM_BUFFER, @sizeOf(Uniforms), null, gl.GL_DYNAMIC_DRAW);
    gl.glGenTextures(1, &p.black);
    gl.glBindTexture(gl.GL_TEXTURE_2D, p.black);
    const zero = [_]u8{ 0, 0, 0, 0 };
    gl.glTexImage2D(gl.GL_TEXTURE_2D, 0, gl.GL_RGBA8, 1, 1, 0, gl.GL_RGBA, gl.GL_UNSIGNED_BYTE, &zero);
    p.ready = true;
    p.failed = false;
    compileConfigChain(app, p);
    syncChains(app, p);
    return true;
}

/// The [shaders] chain into `p.default_chain`. Its `@zonvie-hl-groups:`
/// declaration reaches the core before any pass compiles: the bit range the
/// core gives it decides how every pass reads the cell mask. Every window
/// compiles the same config, so App.shader_config_input_flags is the same
/// for all.
fn compileConfigChain(app: *App, p: *PostFx) void {
    var sources: std.ArrayListUnmanaged(?[]u8) = .empty;
    defer {
        for (sources.items) |s| if (s) |b| app.alloc.free(b);
        sources.deinit(app.alloc);
    }
    // The shaders' sources joined in load order, for the core's
    // `@zonvie-hl-groups:` declaration.
    var hl_src: std.ArrayListUnmanaged(u8) = .empty;
    defer hl_src.deinit(app.alloc);
    if (sources.ensureTotalCapacity(app.alloc, app.shader_paths.len)) |_| {
        for (app.shader_paths) |path| {
            const src = std.Io.Dir.cwd().readFileAlloc(clock.io(), path, app.alloc, .limited(4 * 1024 * 1024)) catch blk: {
                applog.appLog("[postfx] cannot read shader {s}\n", .{path});
                break :blk null;
            };
            sources.appendAssumeCapacity(src);
            const text = src orelse continue;
            // A shader whose text cannot be kept still loads; it declares no groups.
            if (hl_src.ensureUnusedCapacity(app.alloc, text.len + 1)) |_| {
                hl_src.appendSliceAssumeCapacity(text);
                hl_src.appendAssumeCapacity('\n');
            } else |_| {}
        }
    } else |_| {}
    var hl_shift: u8 = 0;
    var hl_count: u8 = core.frontend_rules.max_hl_groups;
    if (app.corep) |cp| {
        core.zonvie_core_set_shader_hl_groups(cp, hl_src.items.ptr, hl_src.items.len);
        var state = std.mem.zeroes(core.zonvie_shader_state);
        core.zonvie_core_shader_state(cp, &state);
        hl_shift = state.default_hl_shift;
        hl_count = state.default_hl_count;
    }
    for (app.shader_paths[0..sources.items.len], sources.items) |path, src| {
        if (p.default_chain.len == max_custom) break;
        const text = src orelse continue;
        if (loadCustom(app, path, text, app.shader_preserve_alpha, hl_shift, hl_count, null)) |c| p.default_chain.add(c);
    }
    var flags: u32 = 0;
    if (p.default_chain.uses_edit or p.default_chain.uses_cell_text) flags |= core.SHADER_INPUT_CELL_AGE;
    if (p.default_chain.uses_cell_text) flags |= core.SHADER_INPUT_CELL_TEXT;
    app.shader_config_input_flags = flags;
}

/// Why a Neovim-defined chain failed, for zonvie_core_shader_chain_result.
const ErrText = struct {
    buf: [512]u8 = undefined,
    len: usize = 0,

    fn set(self: *ErrText, comptime fmt: []const u8, args: anytype) void {
        // A message too long for the buffer is cut at the buffer's end.
        const written: []u8 = std.fmt.bufPrint(&self.buf, fmt, args) catch &self.buf;
        self.len = written.len;
    }

    fn text(self: *const ErrText) []const u8 {
        return self.buf[0..self.len];
    }
};

/// Main thread, context current. Compile every (name, generation) the core
/// lists that the cache (App.shader_named, every window's) does not hold, report each first compile of a
/// generation, drop chains the core no longer lists, then apply the active
/// chain. Each chain is built aside and enters the cache only once whole;
/// `p.custom` changes in install and uninstall only. Also tells the core the config
/// chain's inputs when they changed (syncInputs).
pub fn syncChains(app: *App, p: *PostFx) void {
    // Taken first: a notification during the sync (our own report fires one)
    // leaves this PostFx unsynced, and the next frame looks again.
    p.chains_seen = app.shader_chains_rev.load(.acquire);
    const cp = app.corep orelse return applyActive(app, p);
    var state = std.mem.zeroes(core.zonvie_shader_state);
    core.zonvie_core_shader_state(cp, &state);
    syncInputs(app, cp);
    syncWindowNames(cp, p);
    // The cache is every PostFx's: another one's sync may have replaced or
    // dropped the chain this one applied, and `p.custom` would then hold
    // deleted programs. The apply below installs what is active now.
    if (p.applied.kind == .named) {
        const still = if (findNamed(app, p.applied.name())) |i| app.shader_named.named[i].chain.generation == p.applied.generation else false;
        if (!still) uninstall(p);
    }

    var listed: [max_named][core.SHADER_NAME_MAX + 1]u8 = undefined;
    var listed_count: usize = 0;
    var listed_complete = true;
    var index: u32 = 0;
    while (index < state.chain_count) : (index += 1) {
        var info = std.mem.zeroes(core.zonvie_shader_chain_info);
        if (!core.zonvie_core_shader_chain_info(cp, index, &info)) {
            // The registry shrank under us: the list is partial, so nothing
            // may be pruned against it.
            listed_complete = false;
            break;
        }
        const name = std.mem.sliceTo(&info.name, 0);
        if (listed_count < max_named) {
            listed[listed_count] = info.name;
            listed_count += 1;
        } else listed_complete = false;

        const cached_index = findNamed(app, name);
        const cached_gen: ?u32 = if (cached_index) |i| app.shader_named.named[i].chain.generation else null;
        const target = shader_inputs.chainCompileTarget(info.state, info.generation, info.good_generation, cached_gen) orelse continue;
        if (cached_index == null and app.shader_named.len == max_named) continue;

        var err: ErrText = .{};
        const compiled = compileNamedChain(app, cp, name, target.generation, info.hl_shift, info.hl_count, &err) catch {
            applog.appLog("[CustomShader] chain '{s}' gen {d} failed: {s}\n", .{ name, target.generation, err.text() });
            if (target.report) {
                const msg = err.text();
                core.zonvie_core_shader_chain_result(cp, name.ptr, name.len, target.generation, false, msg.ptr, msg.len);
            }
            continue;
        };
        // That generation is gone; the next notification names the new one.
        const chain = compiled orelse continue;
        if (cached_index) |i| {
            const was_applied = p.applied.kind == .named and std.mem.eql(u8, p.applied.name(), name);
            app.shader_named.named[i].chain.deinit();
            app.shader_named.named[i].chain = chain;
            if (was_applied) {
                // `p.custom` held the deleted programs. The redefinition
                // takes their place even when the apply below keeps the
                // current chain (another name is active but not compiled).
                // `applied` keeps the old generation, so with this name
                // still active the apply below logs the switch as the other
                // frontends do.
                install(p, &app.shader_named.named[i].chain);
            }
        } else {
            const n = &app.shader_named.named[app.shader_named.len];
            n.* = .{ .name_len = name.len, .chain = chain };
            @memcpy(n.name_buf[0..name.len], name);
            app.shader_named.len += 1;
        }
        applog.appLog("[CustomShader] chain '{s}' gen {d} compiled ({d} passes)\n", .{ name, target.generation, chain.len });
        if (target.report) core.zonvie_core_shader_chain_result(cp, name.ptr, name.len, target.generation, true, null, 0);
    }

    // A name the core no longer lists (undefine, session reset) is not drawn
    // again; with it active the core has already fallen back. A revision
    // that moved during the listing leaves it unpruned: the change's
    // notification bumped shader_chains_rev after chains_seen was read, so
    // the next frame syncs again.
    var after = std.mem.zeroes(core.zonvie_shader_state);
    core.zonvie_core_shader_state(cp, &after);
    var dropped_applied = false;
    if (core.frontend_rules.shaderChainsPrunable(state.revision, after.revision, listed_complete)) {
        var i: usize = 0;
        while (i < app.shader_named.len) {
            const cached = app.shader_named.named[i].name();
            const still_listed = for (listed[0..listed_count]) |*n| {
                if (std.mem.eql(u8, std.mem.sliceTo(n, 0), cached)) break true;
            } else false;
            if (still_listed) {
                i += 1;
                continue;
            }
            applog.appLog("[CustomShader] chain '{s}' dropped\n", .{cached});
            if (p.applied.kind == .named and std.mem.eql(u8, p.applied.name(), cached)) dropped_applied = true;
            app.shader_named.named[i].chain.deinit();
            app.shader_named.len -= 1;
            std.mem.copyForwards(Named, app.shader_named.named[i..app.shader_named.len], app.shader_named.named[i + 1 .. app.shader_named.len + 1]);
        }
    }
    // `p.custom` must not keep pointing at deleted programs.
    if (dropped_applied) uninstall(p);
    applyActive(app, p);
}

/// The core's (grid, chain name) list into `p.win_names`. Main thread, from
/// syncChains: outside App.mu and outside any core callback, as
/// zonvie_core_shader_window_chains takes the core's grid lock, which the
/// core thread holds while it takes App.mu in its callbacks (lock order:
/// grid lock, then App.mu). When the list changed the core is asked for a
/// flush, so a layout the assignment changed reaches the next frame.
fn syncWindowNames(cp: *core.zonvie_core, p: *PostFx) void {
    var buf: [max_win]core.zonvie_shader_window_chain = undefined;
    const got: usize = @min(core.zonvie_core_shader_window_chains(cp, &buf, buf.len), buf.len);
    const same = got == p.win_names_len and for (buf[0..got], p.win_names[0..got]) |a, b| {
        if (a.grid_id != b.grid_id or !std.mem.eql(u8, std.mem.sliceTo(&a.name, 0), std.mem.sliceTo(&b.name, 0))) break false;
    } else true;
    if (same) return;
    @memcpy(p.win_names[0..got], buf[0..got]);
    p.win_names_len = got;
    core.zonvie_core_retry_flush(cp);
}

/// Main thread, `p`'s context current, after prepare and before `active`
/// (gl_renderer.render, renderExternal): make `p.win` match surface `surface_id`'s
/// committed layout and the names last read. Takes App.mu to read the
/// layout, and creates, resizes or deletes GL objects outside it, only for
/// an entry that is new, changed size, chain or kind (translucent, float).
/// A window whose chain is not compiled gets no entry and draws as
/// without one.
/// With no name listed, no entry and no flagged layer this returns at the
/// first test. A flagged layer the names do not list belongs to a window
/// that got its grid after they were read: they are read again here (main
/// thread, outside App.mu and any core callback), once per set of such
/// windows (frontend_rules.windowChainUnnamedKey), and the layout scanned
/// again with them.
pub fn reconcileWindows(app: *App, p: *PostFx, surface_id: i64) void {
    const flagged = if (surface_id == 1) &app.surface.main_has_shader_chain else &app.surface.others_have_shader_chain;
    if (p.win_names_len == 0 and p.win_len == 0 and !flagged.load(.acquire)) {
        // Within every limit: the next time one is passed is logged.
        p.win_limit_logged = 0;
        return;
    }
    if (!p.ready) return;
    var cands: [max_flagged]core.frontend_rules.WindowChainCandidate = undefined;
    var flags: [max_flagged]u32 = undefined;
    var n = scanWindows(app, p, surface_id, &cands, &flags);
    const unnamed = core.frontend_rules.windowChainUnnamedKey(cands[0..n], p.win_names[0..p.win_names_len]);
    if (unnamed != p.win_unnamed_key) {
        p.win_unnamed_key = unnamed;
        if (unnamed != 0) if (app.corep) |cp| {
            syncWindowNames(cp, p);
            n = scanWindows(app, p, surface_id, &cands, &flags);
        };
    }
    const names = p.win_names[0..p.win_names_len];
    var wants: [max_win]core.frontend_rules.WindowChainWant = undefined;
    const k = core.frontend_rules.windowChainWants(cands[0..n], names, &wants);
    var want_flags: [max_win]u32 = undefined;
    for (wants[0..k], want_flags[0..k]) |w, *f| {
        f.* = for (cands[0..n], flags[0..n]) |c, c_flags| {
            if (c.grid_id == w.grid_id) break c_flags;
        } else 0;
    }
    if (k == 0 and p.win_len == 0) return;
    reconcileEntries(app, p, surface_id, wants[0..k], want_flags[0..k]);
}

/// The flagged layers of surface `surface_id` that can have a window chain,
/// as candidates, and each one's layer flags, under App.mu: the main
/// surface's windows above its root, or every layer of an external window,
/// its root and the floats hosted on it, as windowStage places them.
/// Returns how many of `cands` were written; flagged layers past its
/// capacity are left out and logged (noteWindowLimit).
fn scanWindows(app: *App, p: *PostFx, surface_id: i64, cands: *[max_flagged]core.frontend_rules.WindowChainCandidate, flags: *[max_flagged]u32) usize {
    var n: usize = 0;
    var flagged: usize = 0;
    {
        app.mu.lockUncancelable(clock.io());
        defer app.mu.unlock(clock.io());
        const layers = gl_renderer.surfaceLayers(app, surface_id);
        const windows = surfaceWindowLayers(surface_id, layers);
        for (windows) |l| {
            if (l.flags & core.LAYER_SHADER_CHAIN == 0) continue;
            flagged += 1;
            if (n == cands.len) continue;
            const g = layer_geom.Geom.of(l, app.surface.gridFont(l.grid_id), app.cell_w_px, app.cell_h_px);
            cands[n] = .{
                .grid_id = l.grid_id,
                .z = l.z,
                .w_px = g.widthPx(),
                .h_px = g.heightPx(),
                .flagged = true,
                .cols = l.cols,
                .rows = l.rows,
            };
            flags[n] = l.flags;
            n += 1;
        }
    }
    noteWindowLimit(p, .flagged_layers, flagged);
    return n;
}

/// Creates, resizes or deletes `p.win` entries to match `wants`;
/// `layer_flags[i]` are the flags of `wants[i]`'s layer.
fn reconcileEntries(app: *App, p: *PostFx, surface_id: i64, wants: []const core.frontend_rules.WindowChainWant, layer_flags: []const u32) void {
    // Rt.ensure binds its framebuffer and clears under the scissor:
    // renderFrame reads the binding on entry as the screen's.
    var bound_fbo: gl.GLint = 0;
    gl.glGetIntegerv(gl.GL_FRAMEBUFFER_BINDING, &bound_fbo);
    defer gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, @intCast(bound_fbo));
    gl.glDisable(gl.GL_SCISSOR_TEST);

    // Entries no longer wanted, or whose chain is not compiled.
    var i: usize = 0;
    while (i < p.win_len) {
        const e = &p.win[i];
        const keep = for (wants) |w| {
            if (w.grid_id == e.grid_id) break findNamed(app, w.name) != null;
        } else false;
        if (keep) {
            i += 1;
            continue;
        }
        applog.appLog("[WindowChain] grid={d} detached\n", .{e.grid_id});
        // A root's store is its surface's, dropped with the window.
        if (!e.root) app.cell_age.drop(e.grid_id);
        e.releaseGl();
        p.win_len -= 1;
        std.mem.swap(WinChain, e, &p.win[p.win_len]);
    }
    // New entries, and those whose size or chain changed.
    for (wants, layer_flags) |w, w_flags| {
        const w_translucent = shader_inputs.layerIsTranslucent(w_flags);
        const w_float = shader_inputs.layerIsFloat(w_flags);
        const ni = findNamed(app, w.name) orelse continue;
        const chain = &app.shader_named.named[ni].chain;
        const e = for (p.win[0..p.win_len]) |*x| {
            if (x.grid_id == w.grid_id) break x;
        } else blk: {
            if (p.win_len == max_win) break :blk null;
            const x = &p.win[p.win_len];
            p.win_len += 1;
            x.grid_id = w.grid_id;
            // An external surface's id is its root grid's (ext_window.open):
            // only that grid shares the surface's iCellAge store; a float
            // hosted on it keeps a store of its own, as on the main surface.
            x.root = rootIsWindow(surface_id) and w.grid_id == surface_id;
            break :blk x;
        } orelse continue;
        const same_chain = std.mem.eql(u8, e.name(), w.name) and e.generation == chain.generation;
        const same_size = e.w == w.w and e.h == w.h and e.cols == w.cols and e.rows == w.rows;
        if (same_size and same_chain and e.translucent == w_translucent and e.float == w_float) continue;
        e.translucent = w_translucent;
        e.float = w_float;
        e.ran = false;
        // One line each time the window's input and output are made, on
        // every frontend; the textures a chain's needs add log nothing.
        const sized = e.input.tex == 0 or e.w != w.w or e.h != w.h;
        ensureWinTextures(e, w, chain);
        if (sized) applog.appLog("[WindowChain] grid={d} textures {d}x{d}\n", .{ e.grid_id, e.w, e.h });
        if (!same_chain) {
            @memcpy(e.name_buf[0..w.name.len], w.name);
            e.name_len = w.name.len;
            e.generation = chain.generation;
            // The new chain's first frame must not read the old one's output.
            e.prev_primed = false;
            applog.appLog("[WindowChain] grid={d} chain='{s}' gen={d} attached\n", .{ e.grid_id, w.name, chain.generation });
        }
    }
    // Shared objects and flags.
    var animating = false;
    var text = false;
    var below = false;
    for (p.win[0..p.win_len]) |*e| {
        const ni = findNamed(app, e.name()) orelse continue;
        const c = &app.shader_named.named[ni].chain;
        if (c.animating) animating = true;
        if (c.uses_cell_text) text = true;
        if (c.uses_below) below = true;
    }
    p.win_animating = animating;
    p.win_text = text;
    if (text) ensureZeroText(p);
    if (below and p.win_bg == 0) {
        gl.glGenTextures(1, &p.win_bg);
        gl.glBindTexture(gl.GL_TEXTURE_2D, p.win_bg);
        const zero = [_]u8{ 0, 0, 0, 255 };
        gl.glPixelStorei(gl.GL_UNPACK_ALIGNMENT, 4);
        gl.glTexImage2D(gl.GL_TEXTURE_2D, 0, gl.GL_RGBA8, 1, 1, 0, gl.GL_RGBA, gl.GL_UNSIGNED_BYTE, &zero);
        // No mip levels: the default mipmapped min filter would leave it
        // incomplete.
        nearest();
        // Uploaded with the background's colour at the first frame.
        p.win_bg_rgb = 0xFFFFFFFF;
    } else if (!below) deleteTex(&p.win_bg);
    if (p.win_len == 0) p.wcomp.deinit();
}

/// `e`'s GL objects at `w`'s size for `chain`'s needs: the colour targets
/// at w x h (made or reallocated only at a new size), the pass targets
/// while the chain has a second pass, iPrevFrame while it reads it, the
/// frame under the window while the stage draws it (needsUnder), and the cell textures
/// (cols x rows, storage only) while the chain reads the edit inputs.
/// Context current; leaves some framebuffer bound.
fn ensureWinTextures(e: *WinChain, w: core.frontend_rules.WindowChainWant, chain: *const Chain) void {
    const needs = winNeeds(e, chain, w.cols, w.rows);
    e.input.ensure(w.w, w.h);
    e.output.ensure(w.w, w.h);
    for (&e.ping) |*r| {
        if (needs.pong) r.ensure(w.w, w.h) else r.deinit();
    }
    if (e.prev.tex == 0 or e.prev.w != w.w or e.prev.h != w.h) e.prev_primed = false;
    if (needs.feedback) e.prev.ensure(w.w, w.h) else e.prev.deinit();
    if (needs.below) e.below.ensure(w.w, w.h) else e.below.deinit();
    const edit = needs.cells;
    const cells_changed = e.cols != w.cols or e.rows != w.rows;
    if (edit and (cells_changed or e.row_tex == 0)) {
        for ([_]*u32{ &e.age_tex, &e.row_tex }) |tex| {
            if (e.root and tex == &e.age_tex) continue;
            if (tex.* == 0) gl.glGenTextures(1, tex);
            gl.glBindTexture(gl.GL_TEXTURE_2D, tex.*);
            nearest();
            gl.glTexImage2D(gl.GL_TEXTURE_2D, 0, gl.GL_R32F, @intCast(w.cols), @intCast(w.rows), 0, gl.GL_RED, gl.GL_FLOAT, null);
        }
        // Storage holds garbage until the first upload.
        e.age_fresh = true;
        e.age_cache = .{};
        e.row_offsets.dirty = true;
    } else if (!edit) {
        deleteTex(&e.age_tex);
        deleteTex(&e.row_tex);
    }
    e.w = w.w;
    e.h = w.h;
    e.cols = w.cols;
    e.rows = w.rows;
}

/// Whether the stage draws the frame under `e`'s window: for a translucent
/// window's paste, and as the iBelowFloats of a float's chain that reads it.
fn needsUnder(e: *const WinChain, chain: *const Chain) bool {
    return winNeeds(e, chain, e.cols, e.rows).below;
}

/// The 1x1 RGBA32UI zero texel an unsigned sampler reads while no
/// iCellText row has arrived. Context current.
fn ensureZeroText(p: *PostFx) void {
    if (p.zero_text != 0) return;
    // An unsigned sampler must not read the RGBA8 `black`.
    gl.glGenTextures(1, &p.zero_text);
    gl.glBindTexture(gl.GL_TEXTURE_2D, p.zero_text);
    const zero_u = [_]u32{ 0, 0, 0, 0 };
    gl.glPixelStorei(gl.GL_UNPACK_ALIGNMENT, 4);
    gl.glTexImage2D(gl.GL_TEXTURE_2D, 0, gl.GL_RGBA32UI, 1, 1, 0, gl.GL_RGBA_INTEGER, gl.GL_UNSIGNED_INT, &zero_u);
    nearest();
}

fn findNamed(app: *const App, name: []const u8) ?usize {
    for (app.shader_named.named[0..app.shader_named.len], 0..) |*n, i| {
        if (std.mem.eql(u8, n.name(), name)) return i;
    }
    return null;
}

/// One generation of a named chain, all or nothing: one failed pass fails
/// the chain (unlike the [shaders] chain, which skips the pass), with the
/// reason in `err`. Null when the core no longer holds that generation.
fn compileNamedChain(app: *App, cp: *core.zonvie_core, name: []const u8, generation: u32, hl_shift: u8, hl_count: u8, err: *ErrText) error{CompileFailed}!?Chain {
    const handle = core.zonvie_core_shader_chain_sources(cp, name.ptr, name.len, generation) orelse return null;
    defer core.zonvie_shader_sources_destroy(handle);
    const preserve_alpha = switch (core.zonvie_shader_sources_preserve_alpha(handle)) {
        0 => false,
        1 => true,
        else => app.shader_preserve_alpha,
    };
    var chain: Chain = .{ .generation = generation };
    errdefer chain.deinit();
    const pass_count = core.zonvie_shader_sources_count(handle);
    if (pass_count > max_custom) {
        err.set("{d} passes, at most {d}", .{ pass_count, max_custom });
        return error.CompileFailed;
    }
    var pass: u32 = 0;
    while (pass < pass_count) : (pass += 1) {
        var len: usize = 0;
        const ptr = core.zonvie_shader_sources_get(handle, pass, &len);
        const src: []const u8 = if (ptr) |s| s[0..len] else "";
        var label_buf: [128]u8 = undefined;
        const label = std.fmt.bufPrint(&label_buf, "chain '{s}' gen {d} pass {d}", .{ name, generation, pass + 1 }) catch name;
        var pass_err: ErrText = .{};
        const c = loadCustom(app, label, src, preserve_alpha, hl_shift, hl_count, &pass_err) orelse {
            err.set("pass {d}: {s}", .{ pass + 1, pass_err.text() });
            return error.CompileFailed;
        };
        chain.add(c);
    }
    return chain;
}

/// Main thread. Point `p.custom` and the flags derived from it at the core's
/// active chain. Compiles nothing and calls the core only to read its state.
/// A named chain not compiled (pending or failed) keeps the current
/// chain; before the first apply the [shaders] chain stands in for it.
pub fn applyActive(app: *App, p: *PostFx) void {
    var state = std.mem.zeroes(core.zonvie_shader_state);
    if (app.corep) |cp| core.zonvie_core_shader_state(cp, &state);

    var names: [max_named][]const u8 = undefined;
    for (app.shader_named.named[0..app.shader_named.len], 0..) |*n, i| names[i] = n.name();
    const has_default = p.default_chain.len != 0;
    var choice = core.frontend_rules.shaderActiveChoice(state.active_kind, std.mem.sliceTo(&state.active_name, 0), names[0..app.shader_named.len], has_default);
    if (choice == .keep_current) {
        if (p.applied.kind != .unset) return;
        choice = if (has_default) .default else .none;
    }
    var next: Applied = .{};
    var chain: ?*const Chain = null;
    switch (choice) {
        .keep_current => unreachable,
        .none => next.kind = .none,
        .default => {
            next.kind = .default;
            chain = &p.default_chain;
        },
        .named => |i| {
            const n = &app.shader_named.named[i];
            next.kind = .named;
            @memcpy(next.name_buf[0..n.name_len], n.name());
            next.name_len = n.name_len;
            next.generation = n.chain.generation;
            chain = &n.chain;
        },
    }
    if (p.applied.kind == next.kind and p.applied.generation == next.generation and
        std.mem.eql(u8, p.applied.name(), next.name())) return;
    install(p, chain);
    p.applied = next;
    switch (next.kind) {
        .unset => unreachable,
        .none => applog.appLog("[CustomShader] active chain -> none\n", .{}),
        .default => applog.appLog("[CustomShader] active chain -> default\n", .{}),
        .named => applog.appLog("[CustomShader] active chain -> '{s}'\n", .{next.name()}),
    }
}

/// `chain`'s passes and flags into `p` (null: no chain), replacing the
/// previous chain's rather than adding to them. Main thread only: no other
/// thread reads these fields.
fn install(p: *PostFx, chain: ?*const Chain) void {
    const c: Chain = if (chain) |ch| ch.* else .{};
    @memcpy(p.custom[0..c.len], c.passes[0..c.len]);
    p.custom_len = c.len;
    p.animating = c.animating;
    p.uses_prev = c.uses_prev;
    p.uses_edit = c.uses_edit;
    p.uses_cell_text = c.uses_cell_text;
    p.owns_cursor = c.owns_cursor;
    p.uses_below = c.uses_below;
    // The new chain's first frame must not read the old chain's output as
    // iPrevFrame: freed, so renderFrame makes them again and reads the input (prev_primed),
    // with no framebuffer binding changed here.
    p.prev.deinit();
    p.out.deinit();
    // The cell text may have been left unstaged while the old chain did not
    // read it: the next frame takes the whole store.
    p.text_lost = true;
    if (p.uses_cell_text) ensureZeroText(p);
}

/// No chain applied, before the programs `p.custom` points at are deleted.
fn uninstall(p: *PostFx) void {
    install(p, null);
    p.applied = .{};
}

/// Tell the core the inputs the [shaders] chain reads; the core ORs in the
/// defined chains' itself, and fills an input that turns on through them
/// without being asked. Only when the config chain's flags changed: every
/// call makes the core resend every row's cell text. The core runs no
/// flush for this call, so one is driven here, which fills an input the
/// config chain turned on. Main thread, outside any core callback; never
/// from the switch path.
fn syncInputs(app: *App, cp: *core.zonvie_core) void {
    if (app.shader_config_input_flags == app.shader_config_input_flags_sent) return;
    app.shader_config_input_flags_sent = app.shader_config_input_flags;
    core.zonvie_core_set_shader_inputs_enabled(cp, @intCast(app.shader_config_input_flags));
    core.zonvie_core_retry_flush(cp);
}

/// One shader's GLSL cross-compiled by the core to GLSL 330
/// (zonvie_shader_compile_glsl_ex, with its chain's highlight bit range),
/// linked against our vertex stage, its samplers and uniform block bound by
/// name. `path` names it in the log (a file, or a chain's pass); `err` takes
/// the reason it failed.
fn loadCustom(app: *App, path: []const u8, src: []const u8, preserve_alpha: bool, hl_shift: u8, hl_count: u8, err: ?*ErrText) ?Custom {
    // [shaders] preserve_alpha: the core's Shadertoy bridge keeps the
    // terminal's alpha under this define, as Windows compiles it. Only for
    // Shadertoy-style sources; a raw shader must start with #version.
    var with_define: ?[]u8 = null;
    defer if (with_define) |b| app.alloc.free(b);
    const define = "#define ZONVIE_PRESERVE_ALPHA 1\n";
    if (preserve_alpha and std.mem.indexOf(u8, src, "mainImage") != null) {
        if (app.alloc.alloc(u8, define.len + src.len)) |b| {
            @memcpy(b[0..define.len], define);
            @memcpy(b[define.len..], src);
            with_define = b;
        } else |_| {}
    }
    const compile_src = with_define orelse src;
    var result = core.zonvie_shader_compile_glsl_ex(compile_src.ptr, compile_src.len, .glsl, hl_shift, hl_count);
    defer core.zonvie_shader_result_destroy(&result);
    const data = result.data orelse {
        const msg = if (result.error_msg) |m| std.mem.span(m) else "compile failed";
        applog.appLog("[postfx] {s}: {s}\n", .{ path, msg });
        if (err) |e| e.set("{s}", .{msg});
        return null;
    };
    const pass = link(data[0..result.data_len], path, err) orelse {
        // link() put the GL info log in `err`; the generic text covers a
        // driver that returned none.
        if (err) |e| if (e.len == 0) e.set("GL compile or link failed (see the app log)", .{});
        return null;
    };
    const block = gl.glGetUniformBlockIndex(pass.prog, "ZonvieShaderUniforms");
    if (block != gl.GL_INVALID_INDEX) gl.glUniformBlockBinding(pass.prog, block, binding.uniforms);
    gl.glUseProgram(pass.prog);
    gl.glUniform1i(gl.glGetUniformLocation(pass.prog, "zonvie_iChannel0Tex"), binding.channel0);
    const u_prev = gl.glGetUniformLocation(pass.prog, "zonvie_iPrevFrameTex");
    const u_age = gl.glGetUniformLocation(pass.prog, "iCellAge");
    const u_text = gl.glGetUniformLocation(pass.prog, "iCellText");
    const u_row = gl.glGetUniformLocation(pass.prog, "iRowOffset");
    if (u_prev >= 0) gl.glUniform1i(u_prev, binding.prev_frame);
    if (u_age >= 0) gl.glUniform1i(u_age, binding.cell_age);
    if (u_text >= 0) gl.glUniform1i(u_text, binding.cell_text);
    if (u_row >= 0) gl.glUniform1i(u_row, binding.row_offset);
    const u_below = gl.glGetUniformLocation(pass.prog, "zonvie_iBelowFloatsTex");
    if (u_below >= 0) gl.glUniform1i(u_below, binding.below_floats);
    applog.appLog("[postfx] loaded shader {s}\n", .{path});
    return .{
        .pass = pass,
        .u_prev = u_prev,
        .u_age = u_age,
        .needs_animation = core.zonvie_core_shader_needs_animation(src.ptr, src.len),
        .uses_prev = core.frontend_rules.shaderUsesPrevFrame(src),
        .uses_edit = core.frontend_rules.shaderUsesEditInputs(src),
        .uses_cell_text = core.frontend_rules.shaderUsesCellText(src),
        .owns_cursor = core.frontend_rules.shaderOwnsCursor(src),
        .uses_below = core.frontend_rules.shaderUsesBelowFloats(src),
    };
}

/// True when a `@zonvie-owns-cursor` shader draws the cursor this frame, so
/// the native cursor must not be drawn. Until it has been given a cursor
/// rect the native pass stays in charge (windows d3d11_renderer
/// shaderDrawsCursorNow).
fn shaderDrawsCursor(p: *const PostFx) bool {
    const r = p.uniforms.iCurrentCursor;
    return p.owns_cursor and p.custom_len != 0 and r[2] > 0 and r[3] > 0;
}

const Tm = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int,
    yday: c_int,
    isdst: c_int,
    gmtoff: c_long,
    zone: ?[*:0]const u8,
};
extern "c" fn localtime_r(t: *const c_long, out: *Tm) ?*Tm;

/// Shadertoy's iDate: (year, month 1..12, day, seconds since local
/// midnight), as Windows and macOS fill it; the sub-second part runs every
/// frame, the date fields are taken once per wall-clock second.
fn fillDate(p: *PostFx, u: *Uniforms) void {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.REALTIME, &ts) != 0) return;
    const sec: i64 = @intCast(ts.sec);
    if (sec != p.date_second) {
        const t: c_long = @intCast(sec);
        var tm: Tm = undefined;
        if (localtime_r(&t, &tm) == null) return;
        p.date_second = sec;
        p.date_ymds = .{
            @floatFromInt(tm.year + 1900),
            @floatFromInt(tm.mon + 1),
            @floatFromInt(tm.mday),
            @floatFromInt(tm.hour * 3600 + tm.min * 60 + tm.sec),
        };
    }
    u.iDate = p.date_ymds;
    u.iDate[3] += @as(f32, @floatFromInt(ts.nsec)) / std.time.ns_per_s;
}

fn drawFullscreen(pass: Pass, tex: u32, to_screen: bool) void {
    gl.glUseProgram(pass.prog);
    if (pass.u_to_screen >= 0) gl.glUniform1i(pass.u_to_screen, @intFromBool(to_screen));
    if (pass.u_tex >= 0) gl.glUniform1i(pass.u_tex, 0);
    gl.glActiveTexture(gl.GL_TEXTURE0);
    gl.glBindTexture(gl.GL_TEXTURE_2D, tex);
    gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);
}

fn chainTex(p: *PostFx, idx: i32) *Rt {
    return if (idx == glow_chain.extract_target) &p.extract else &p.mips[@intCast(idx)];
}

/// Bloom over `p.scene`: extract the glow glyphs at half resolution, blur
/// down and up the core's chain, and add the result at the glow intensity.
fn bloom(app: *App, t: *gl_renderer.Target, p: *PostFx, cp: *core.zonvie_core, surface_id: i64) void {
    const radius = core.zonvie_core_get_glow_radius_scale(cp);
    const chain = glow_chain.plan(t.w_px, t.h_px, radius);
    p.extract.ensure(chain.half_w_px, chain.half_h_px);
    for (&p.mips, 0..) |*m, i| m.ensure(chain.mip_w_px[i], chain.mip_h_px[i]);

    gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, p.extract.fbo);
    gl_renderer.drawGlowExtract(app, t, @as(f32, @floatFromInt(chain.half_w_px)) / @as(f32, @floatFromInt(@max(1, t.w_px))), surface_id);

    gl.glBindVertexArray(p.vao);
    gl.glDisable(gl.GL_BLEND);
    for ([_]bool{ true, false }) |going_down| {
        const passes = if (going_down) chain.down else chain.up;
        const prog = if (going_down) p.down else p.up;
        gl.glUseProgram(prog.prog);
        gl.glUniform1f(prog.u_radius, radius);
        for (passes[0..chain.level_count]) |pass| {
            const dst = chainTex(p, pass.dst);
            gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, dst.fbo);
            gl.glViewport(0, 0, @intCast(pass.dst_w_px), @intCast(pass.dst_h_px));
            drawFullscreen(prog, chainTex(p, pass.src).tex, false);
        }
    }

    gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, p.scene.fbo);
    gl.glViewport(0, 0, @intCast(t.w_px), @intCast(t.h_px));
    gl.glEnable(gl.GL_BLEND);
    gl.glBlendFunc(gl.GL_ONE, gl.GL_ONE);
    gl.glUseProgram(p.copy.prog);
    gl.glUniform1f(p.copy.u_scale, core.zonvie_core_get_glow_intensity(cp));
    drawFullscreen(p.copy, p.extract.tex, false);
}

/// The cursor as Ghostty's uniforms carry it: (left, bottom, w, h) in
/// drawable px, y down, and its colour; null when it is not on this surface.
/// Caller holds App.mu.
/// `shown`: the cursor is lit, not in the off phase of a `guicursor` blink.
/// `grid_id`, `layer_xy`: the cursor's grid and where its layer is placed.
const CursorState = struct { rect: [4]f32, color: [4]f32, cell: [2]f32, shown: bool, grid_id: i64, layer_xy: [2]f32 };
fn cursorState(app: *App, surface_id: i64) ?CursorState {
    const cur = app.surface.committedCursor();
    if (cur.verts.len == 0) return null;
    const layer = for (app.surface.committedSurfaceLayers(surface_id)) |l| {
        if (l.grid_id == cur.grid_id) break l;
    } else return null;
    // On the main view, where the frame draws it (App.mainCursorShiftPx).
    const shift: [2]i32 = if (surface_id == 1) app.mainCursorShiftPx(cur.grid_id, cur.verts) else .{ 0, 0 };
    const b = core.cursor_rect.bounds(core.Vertex, cur.verts, @floatFromInt(layer.x_px + shift[0]), @floatFromInt(layer.y_px + shift[1])) orelse return null;
    // The cursor's cell is its grid's: a per-grid font's when it has one.
    const f = app.surface.gridFont(cur.grid_id);
    const cell: [2]f32 = .{
        @floatFromInt(if (f) |g| g.cell_w_px else app.cell_w_px),
        @floatFromInt(if (f) |g| g.cell_h_px else app.cell_h_px),
    };
    return .{
        .rect = .{ b.left, b.bottom, b.width(), b.height() },
        .color = cur.verts[0].color,
        .cell = cell,
        .shown = app.cursor_blink.visible,
        .grid_id = cur.grid_id,
        .layer_xy = .{ @floatFromInt(layer.x_px), @floatFromInt(layer.y_px) },
    };
}

/// What a shaded frame reads of App state, taken under the App.mu hold that
/// drew the scene, so the whole-surface chain never pairs one flush's rows
/// with another's inputs. iLayers is written into `uniforms` and iRowOffset
/// into `row_offsets` in that hold too.
/// The window stage is a second hold (windowStage takes App.mu again after
/// the bloom): it re-reads the layout and the rows, and runs a window only
/// when runnableEntry finds its entry still matching that layout (size,
/// cells, kind), so a window chain's own rows and layout agree. A commit
/// between the two holds can make the rows it draws one commit newer than
/// this snapshot's cursor, lattice and iCellText for that one frame; the
/// next frame takes both from the same commit again.
const Snapshot = struct {
    cursor: ?CursorState = null,
    lattice: [2]u32 = .{ 0, 0 },
    age_root: ?core.Layer = null,
};

/// Caller holds App.mu.
fn snapshotLocked(app: *App, p: *PostFx, surface_id: i64) Snapshot {
    var s: Snapshot = .{ .cursor = cursorState(app, surface_id) };
    // iCellSize is the surface lattice's cell: an external window whose
    // root grid has its own font is laid out in that font.
    s.lattice = shader_inputs.latticeCell(app.surface.gridFont(surface_id), app.cell_w_px, app.cell_h_px);
    const layers = app.surface.committedSurfaceLayers(surface_id);
    // The main view's cards set its cells apart; an external window is one
    // plain lattice.
    core.fillSplitRuns(&p.uniforms, if (surface_id == 1 and app.splitActive()) &app.split.map else null);
    if (p.uses_edit) {
        shader_inputs.fillLayers(&p.uniforms, layers, &app.surface, app.cell_w_px, app.cell_h_px);
        p.row_offsets.fill(app.alloc, layers, &app.surface, s.lattice);
        s.age_root = for (layers) |l| {
            if (l.grid_id == surface_id) break l;
        } else null;
    }
    if (p.uses_cell_text or p.win_text) stageCellText(app, p, surface_id);
    return s;
}

fn fillUniforms(app: *App, t: *const gl_renderer.Target, p: *PostFx, s: *const Snapshot) void {
    const now = clock.nowNs();
    if (p.start_ns == 0) {
        p.start_ns = now;
        p.last_ns = now;
    }
    const u = &p.uniforms;
    const w: f32 = @floatFromInt(t.w_px);
    const h: f32 = @floatFromInt(t.h_px);
    u.iResolution = .{ w, h, 1 };
    // From the app's epoch, shared with every window and the cell-age stamps.
    u.iTime = @floatCast(@as(f64, @floatFromInt(now - app.shader_epoch_ns)) / std.time.ns_per_s);
    u.iTimeDelta = @floatCast(@as(f64, @floatFromInt(now - p.last_ns)) / std.time.ns_per_s);
    if (u.iTimeDelta > 0) u.iFrameRate = 0.9 * u.iFrameRate + 0.1 * (1.0 / u.iTimeDelta);
    p.last_ns = now;
    u.iFrame = p.frame;
    p.frame +%= 1;
    fillDate(p, u);
    // Wayland gives a client no window position, its own or another's:
    // every window is its own origin.
    u.iWindowOffset = .{ 0, 0 };
    u.iWindowSize = .{ w, h };
    const cursor = s.cursor;
    if (cursor) |c| {
        if (!std.mem.eql(f32, &c.rect, &p.cursor_cur)) {
            u.iPreviousCursor = u.iCurrentCursor;
            u.iPreviousCursorColor = u.iCurrentCursorColor;
            u.iTimeCursorChange = u.iTime;
            p.cursor_cur = c.rect;
        }
        u.iCurrentCursor = c.rect;
        u.iCurrentCursorColor = c.color;
    }
    const lattice = s.lattice;
    // The rest by the core's rule, cursor styles included. The root grid
    // starts at the surface's corner.
    const cell: [2]f32 = if (cursor) |c| c.cell else .{ @floatFromInt(app.cell_w_px), @floatFromInt(app.cell_h_px) };
    core.fillEditUniforms(
        u,
        @floatFromInt(lattice[0]),
        @floatFromInt(lattice[1]),
        cell,
        .{ 0, 0 },
        p.age_cache.last_edit,
        // Blinked off as macOS and Windows pass it: a shader that draws the
        // cursor itself (@zonvie-owns-cursor) blinks it from here.
        if (cursor) |c| c.shown else false,
        p.uses_edit,
    );
    // Seqlocked in the core: no App.mu.
    if (app.corep) |cp| core.zonvie_shader_fill_colors(cp, u);
}

/// The main surface (with its overlays), or an external window's.
fn scene(app: *App, t: *gl_renderer.Target, surface_id: i64) gl_renderer.Frame {
    return if (surface_id == 1) gl_renderer.renderMain(app, t) else gl_renderer.renderExternalScene(app, t, surface_id);
}

/// A surface through the bloom and the shader chain, ending in the
/// framebuffer bound on entry: bottom-up, or top-down as `t.flip_y` says.
pub fn renderFrame(app: *App, t: *gl_renderer.Target, p: *PostFx, surface_id: i64) gl_renderer.Frame {
    var screen_fbo: gl.GLint = 0;
    gl.glGetIntegerv(gl.GL_FRAMEBUFFER_BINDING, &screen_fbo);
    p.kept = false;
    if (!setup(app, p) or t.w_px == 0 or t.h_px == 0) return scene(app, t, surface_id);
    // The passes below draw into framebuffers of the view's own size; only
    // the last one lands in the window, at the view's place in it
    // (`in_window`).
    const in_window = t.*;
    t.ox_px = 0;
    t.oy_px = 0;
    t.fb_w_px = 0;
    t.fb_h_px = 0;
    defer {
        t.ox_px = in_window.ox_px;
        t.oy_px = in_window.oy_px;
        t.fb_w_px = in_window.fb_w_px;
        t.fb_h_px = in_window.fb_h_px;
    }

    // Offscreen textures are top-down already; only a bottom-up screen
    // needs the final pass to flip.
    const screen_top_down = t.flip_y;
    const to_screen = !screen_top_down;
    p.scene.ensure(t.w_px, t.h_px);
    gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, p.scene.fbo);
    t.flip_y = true;
    t.skip_cursor = shaderDrawsCursor(p);
    // The window stage draws the scrollbar and overlays over its result.
    t.defer_chrome = p.win_len != 0;
    // One App.mu hold draws the scene's rows and snapshots the shader
    // inputs; the GL uploads run from the snapshot after it.
    const t0 = clock.nowNs();
    app.mu.lockUncancelable(clock.io());
    const f = if (surface_id == 1) gl_renderer.renderMainLocked(app, t, t0) else gl_renderer.renderExternalSceneLocked(app, t, surface_id, t0);
    t.defer_chrome = false;
    const snap: Snapshot = if (p.custom_len != 0 or p.win_len != 0) snapshotLocked(app, p, surface_id) else .{};
    // Same hold, after the scene pass planned the eases it reuses. Bound
    // below only when this frame's render completed.
    var below_ok = false;
    if (p.uses_below and p.custom_len != 0) {
        p.below.ensure(t.w_px, t.h_px);
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, p.below.fbo);
        t.skip_floats = true;
        t.skip_cursor = true;
        below_ok = gl_renderer.renderBelowFloatsLocked(app, t, surface_id);
        t.skip_floats = false;
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, p.scene.fbo);
    }
    app.mu.unlock(clock.io());
    t.skip_cursor = false;
    // Bloom adds to the scene: its rows could not be redrawn alone.
    var plain_scene = p.custom_len == 0;
    if (app.corep) |cp| {
        if (core.zonvie_core_get_glow_enabled(cp)) {
            bloom(app, t, p, cp, surface_id);
            plain_scene = false;
        }
    }
    // Window chains on the finished scene, glow included; the uniforms of
    // this frame are filled there, once.
    var composed = false;
    if (p.win_len != 0) {
        fillUniforms(app, t, p, &snap);
        composed = windowStage(app, t, p, surface_id, &snap, below_ok);
        p.kept = composed and plain_scene;
    }
    t.flip_y = screen_top_down;

    gl.glBindVertexArray(p.vao);
    gl.glDisable(gl.GL_BLEND);
    gl.glViewport(0, 0, @intCast(t.w_px), @intCast(t.h_px));
    if (p.custom_len == 0) {
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, @intCast(screen_fbo));
        gl_renderer.viewport(&in_window);
        gl.glUseProgram(p.copy.prog);
        gl.glUniform1f(p.copy.u_scale, 1);
        drawFullscreen(p.copy, if (composed) p.wcomp.tex else p.scene.tex, to_screen);
        return f;
    }

    if (p.uses_prev) {
        // A new texture is not a previous frame: the chain's first frame
        // at a size reads its input there, as on macOS and Windows.
        if (p.prev.tex == 0 or p.prev.w != t.w_px or p.prev.h != t.h_px) p.prev_primed = false;
        p.prev.ensure(t.w_px, t.h_px);
        p.out.ensure(t.w_px, t.h_px);
    }
    const age = if (p.uses_edit) syncCellAge(app, p, surface_id, snap.age_root) else 0;
    const rows = if (p.uses_edit) uploadRowOffsets(p) else 0;
    const text = if (p.uses_cell_text) uploadCellText(p) else 0;
    if (p.win_len == 0) {
        fillUniforms(app, t, p, &snap);
    } else {
        // Filled before the window stage; iTimeLastEdit as of this frame's
        // syncCellAge, as fillUniforms would set it.
        p.uniforms.iTimeLastEdit = if (p.uses_edit) p.age_cache.last_edit else 0;
    }
    gl.glBindBuffer(gl.GL_UNIFORM_BUFFER, p.ubo);
    // Restores the whole-surface block: the window stage left the last
    // window's in `p.ubo` (windowStage's postcondition).
    gl.glBufferSubData(gl.GL_UNIFORM_BUFFER, 0, @sizeOf(Uniforms), &p.uniforms);
    gl.glBindBufferBase(gl.GL_UNIFORM_BUFFER, binding.uniforms, p.ubo);
    gl.glActiveTexture(texUnit(binding.prev_frame));
    const chain_input = if (composed) p.wcomp.tex else p.scene.tex;
    gl.glBindTexture(gl.GL_TEXTURE_2D, if (!p.uses_prev) p.black else if (p.prev_primed) p.prev.tex else chain_input);
    gl.glActiveTexture(texUnit(binding.cell_age));
    gl.glBindTexture(gl.GL_TEXTURE_2D, if (age != 0) age else p.black);
    if (p.uses_cell_text) {
        gl.glActiveTexture(texUnit(binding.cell_text));
        gl.glBindTexture(gl.GL_TEXTURE_2D, if (text != 0) text else p.zero_text);
    }
    // Always: zonvieRowOffset and iRowOffset read it without making
    // uses_edit true, and on a shared context the unit may hold another
    // PostFx's texture.
    gl.glActiveTexture(texUnit(binding.row_offset));
    gl.glBindTexture(gl.GL_TEXTURE_2D, if (p.uses_edit and rows != 0) rows else p.black);
    if (p.uses_below) {
        gl.glActiveTexture(texUnit(binding.below_floats));
        gl.glBindTexture(gl.GL_TEXTURE_2D, if (below_ok) p.below.tex else p.black);
    }
    var src = chain_input;
    for (p.custom[0..p.custom_len], 0..) |c, i| {
        const last = i + 1 == p.custom_len;
        if (last) {
            gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, if (p.uses_prev) p.out.fbo else @intCast(screen_fbo));
            if (!p.uses_prev) gl_renderer.viewport(&in_window);
        } else {
            const dst = &p.ping[i % 2];
            dst.ensure(t.w_px, t.h_px);
            gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, dst.fbo);
        }
        drawFullscreen(c.pass, src, last and to_screen and !p.uses_prev);
        if (!last) src = p.ping[i % 2].tex;
    }
    if (p.uses_prev) {
        // The output is kept offscreen, top-down, for next frame's
        // iPrevFrame and copied to the screen from there.
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, @intCast(screen_fbo));
        gl_renderer.viewport(&in_window);
        gl.glUseProgram(p.copy.prog);
        gl.glUniform1f(p.copy.u_scale, 1);
        drawFullscreen(p.copy, p.out.tex, to_screen);
        std.mem.swap(Rt, &p.prev, &p.out);
        p.prev_primed = true;
    }
    return f;
}

/// The most layers and steps the window stage plans on the stack. A
/// surface past either draws that frame without its window chains.
const stage_max_layers = core.frontend_rules.window_stage_layers_max;
const stage_max_steps = core.frontend_rules.window_stage_steps_max;

/// One frame's plan of the window stage (frontend_rules.windowChainPlan)
/// over the layers a window can be: `layers[i]` and `entry_of[i]` are
/// `placed[i]`'s rect in the frame and its entry in `PostFx.win` when it
/// runs this frame.
const StagePlan = struct {
    placed: []const core.Layer,
    layers: [stage_max_layers]core.zonvie_window_chain_layer,
    entry_of: [stage_max_layers]?usize,
    steps: [stage_max_steps]core.zonvie_window_chain_step,
    step_count: usize,

    /// False when no window runs this frame: none has an entry that fits
    /// it, or the surface is past the stage's limits. `layers` are the
    /// surface's committed ones. Caller holds App.mu.
    fn build(self: *StagePlan, app: *App, p: *PostFx, surface_id: i64, layers: []const core.Layer) bool {
        const placed = surfaceWindowLayers(surface_id, layers);
        self.placed = placed;
        self.step_count = 0;
        var any = false;
        noteWindowLimit(p, .stage_layers, placed.len);
        if (placed.len <= stage_max_layers) for (placed, 0..) |l, i| {
            const at = gl_renderer.followed(app, l, layers);
            const g = layer_geom.Geom.of(l, app.surface.gridFont(l.grid_id), app.cell_w_px, app.cell_h_px);
            self.entry_of[i] = runnableEntry(app, p, l.grid_id, g.widthPx(), g.heightPx(), l.cols, l.rows, l.flags);
            if (self.entry_of[i] != null) any = true;
            self.layers[i] = .{
                .grid_id = l.grid_id,
                .x_px = at.x_px,
                .y_px = at.y_px,
                .w_px = @intCast(g.widthPx()),
                .h_px = @intCast(g.heightPx()),
                .z = @intCast(l.z),
                .chained = @intFromBool(self.entry_of[i] != null),
            };
        };
        if (!any) return false;
        const count = core.frontend_rules.windowChainPlan(self.layers[0..placed.len], std.math.maxInt(i32), &self.steps);
        noteWindowLimit(p, .stage_steps, count);
        if (count > self.steps.len) return false;
        self.step_count = count;
        return true;
    }

    /// What the composed frame depends on besides the rows and the chains'
    /// inputs: the steps, where they land and which chain each window runs.
    /// A frame whose plan has another signature composes everything again.
    fn signature(self: *const StagePlan, p: *const PostFx) u64 {
        var h = std.hash.Wyhash.init(0);
        for (self.steps[0..self.step_count]) |step| {
            const r = self.layers[step.layer];
            const parts = .{ step.kind, step.clip_x_px, step.clip_y_px, step.clip_w_px, step.clip_h_px, r.grid_id, r.x_px, r.y_px, r.w_px, r.h_px };
            inline for (parts) |v| {
                const x = v;
                h.update(std.mem.asBytes(&x));
            }
            if (step.kind == core.frontend_rules.WINDOW_CHAIN_STEP_REDRAW) continue;
            const e = &p.win[self.entry_of[step.layer].?];
            h.update(e.name());
            // A chain defined again runs only at its new generation
            // (runnableEntry).
            h.update(std.mem.asBytes(&e.generation));
        }
        return h.final();
    }
};

/// The textures every window's run may bind, brought up to date: the
/// background texel (a window chain's iBelowFloats off a float), and
/// iCellText, whose texture is returned (0 when no window chain reads it).
fn stageTextures(app: *App, p: *PostFx) u32 {
    const opacity = std.math.clamp(app.window_cfg.opacity, 0, 1);
    if (p.win_bg != 0 and (p.win_bg_rgb != app.default_bg or p.win_bg_opacity != opacity)) {
        const bg = app.default_bg;
        // Premultiplied by the window's opacity, as the frame is cleared.
        const ch = struct {
            fn of(v: u32, a: f32) u8 {
                return @intFromFloat(@round(@as(f32, @floatFromInt(v & 0xff)) * a));
            }
        }.of;
        const texel = [_]u8{ ch(bg >> 16, opacity), ch(bg >> 8, opacity), ch(bg, opacity), ch(255, opacity) };
        gl.glBindTexture(gl.GL_TEXTURE_2D, p.win_bg);
        gl.glPixelStorei(gl.GL_UNPACK_ALIGNMENT, 4);
        gl.glTexSubImage2D(gl.GL_TEXTURE_2D, 0, 0, 0, 1, 1, gl.GL_RGBA, gl.GL_UNSIGNED_BYTE, &texel);
        p.win_bg_rgb = bg;
        p.win_bg_opacity = opacity;
    }
    return if (p.win_text) uploadCellText(p) else 0;
}

/// `e.cursor` for this frame's cursor (core.windowCursorStep): inside when
/// the snapshot's cursor is on `grid_id`. Taking the same snapshot twice in
/// a frame gives the same state as once.
fn stepWindowCursor(e: *WinChain, grid_id: i64, snap: *const Snapshot) void {
    if (snap.cursor) |c| {
        e.cursor = core.windowCursorStep(e.cursor, c.grid_id == grid_id, c.rect, c.layer_xy);
    } else e.cursor = core.windowCursorStep(e.cursor, false, .{ 0, 0, 0, 0 }, .{ 0, 0 });
}

/// A RUN step's input: the layer of `r` alone into `e.input`, with the
/// cursor in it when it is on this layer and no chain draws it. `t` is the
/// size of `e`'s textures meanwhile and `view` after. False when nothing
/// could be drawn. Caller holds App.mu.
fn drawWindowInput(app: *App, t: *gl_renderer.Target, surface_id: i64, e: *const WinChain, chain: *const Chain, r: core.zonvie_window_chain_layer, surface_owns_cursor: bool, view: [2]u32) bool {
    gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, e.input.fbo);
    t.w_px = e.w;
    t.h_px = e.h;
    defer {
        t.w_px = view[0];
        t.h_px = view[1];
    }
    // The renderer draws the cursor only when the committed cursor is on
    // this layer, which it reads under this hold; the snapshot's may be a
    // commit behind. So the rule is asked as if the cursor were here.
    t.skip_cursor = !core.frontend_rules.windowChainCursor(true, true, chain.owns_cursor, surface_owns_cursor).draw_native;
    return gl_renderer.renderLayerAloneLocked(app, t, surface_id, r.grid_id, .{ r.x_px, r.y_px }, e.translucent);
}

/// `u` without the fields that differ on every frame, which only a chain
/// that animates reads (frontend_rules.shaderNeedsAnimation): two runs of a
/// chain that does not animate, over the same input and cell textures,
/// give the same result exactly when these are equal.
fn comparable(u: Uniforms) Uniforms {
    var c = u;
    c.iTime = 0;
    c.iTimeDelta = 0;
    c.iFrame = 0;
    c.iFrameRate = 0;
    c.iDate = @splat(0);
    return c;
}

/// The window stage of the main surface (macOS encodeWindowChainStage,
/// windows drawWindowChainStage), after the bloom, in
/// zonvie_shader_window_plan's order (frontend_rules.windowChainPlan):
/// - RUN: the layer alone at the origin of its entry's input over the
///   editor's background (a translucent layer: over nothing, after the frame
///   under it was drawn into the entry's `below`), the cursor in it when it
///   is on this window and no chain draws it; the chain on it with
///   window-local uniforms; the result pasted over the window's rect of
///   `p.wcomp` (pasteWindow), and of the whole-surface iBelowFloats when the
///   window is not a float.
/// - REDRAW: a layer over a chained one, where the frame drew it, clipped to
///   the overlap, its cursor included, over the pasted result; and over the
///   whole-surface iBelowFloats, without the cursor, when it is not a float.
/// Then the scrollbar and ext UI overlays the scene left out
/// (`t.defer_chrome`), over everything. True when `p.wcomp` holds the
/// composed frame; false when no window runs this frame, with the scrollbar
/// and overlays drawn into `p.scene` instead: the frame as without window
/// chains, but for the scrollbar and overlays lying over the bloom's glow
/// rather than under it, here as in the composed frame. One App.mu hold, after the bloom's: this frame's eases are
/// reused, not planned again. Leaves the scissor test and blending off.
/// Postcondition: when a window ran, `p.ubo` holds the last window's
/// uniform block (drawWindowChain uploads each window's); renderFrame
/// uploads the whole-surface block again before the surface chain draws.
fn windowStage(app: *App, t: *gl_renderer.Target, p: *PostFx, surface_id: i64, snap: *const Snapshot, below_ok: bool) bool {
    app.mu.lockUncancelable(clock.io());
    defer app.mu.unlock(clock.io());
    const saved = .{ t.w_px, t.h_px, t.flip_y, t.skip_cursor };
    defer {
        t.w_px = saved[0];
        t.h_px = saved[1];
        t.flip_y = saved[2];
        t.skip_cursor = saved[3];
        gl.glDisable(gl.GL_SCISSOR_TEST);
        gl.glDisable(gl.GL_BLEND);
    }
    // Every target here is top-down.
    t.flip_y = true;
    const surface_owns_cursor = shaderDrawsCursor(p);
    t.skip_cursor = surface_owns_cursor;

    const layers = gl_renderer.surfaceLayers(app, surface_id);
    var sp: StagePlan = undefined;
    if (!sp.build(app, p, surface_id, layers)) {
        // A layout that changed since reconcileWindows (sizes differ), or a
        // chain not compiled at the entry's generation: the next frame's
        // reconcile follows it.
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, p.scene.fbo);
        gl_renderer.drawChromeLocked(app, t, surface_id);
        return false;
    }

    // A new texture is cleared, which the scissor would limit.
    gl.glDisable(gl.GL_SCISSOR_TEST);
    p.wcomp.ensure(t.w_px, t.h_px);
    copyRect(p, p.wcomp.fbo, p.scene.tex, 0, 0, t.w_px, t.h_px);

    // The rect list the whole-surface layer table is made from, for a
    // window chain's band row.
    var rects: [256]core.zonvie_shader_layer = undefined;
    const rect_count = shader_inputs.layerRects(layers, &app.surface, app.cell_w_px, app.cell_h_px, &rects);
    const root_rows: u32 = if (layers.len != 0) layers[0].rows else 0;
    const text = stageTextures(app, p);
    for (p.win[0..p.win_len]) |*e| {
        e.result = 0;
        e.ran = false;
    }
    p.stage_sig = sp.signature(p);

    for (sp.steps[0..sp.step_count], 0..) |step, step_index| {
        const l = sp.placed[step.layer];
        if (step.kind == core.frontend_rules.WINDOW_CHAIN_STEP_REDRAW) {
            gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, p.wcomp.fbo);
            t.skip_cursor = surface_owns_cursor;
            gl_renderer.redrawLayerClippedLocked(app, t, surface_id, l.grid_id, .{ step.clip_x_px, step.clip_y_px, step.clip_w_px, step.clip_h_px }, .{ 0, 0 });
            // The whole-surface iBelowFloats holds every layer that is not
            // a float, without the cursor: the paste covered this one there
            // too.
            if (below_ok and !shader_inputs.layerIsFloat(l.flags)) {
                gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, p.below.fbo);
                t.skip_cursor = true;
                gl_renderer.redrawLayerClippedLocked(app, t, surface_id, l.grid_id, .{ step.clip_x_px, step.clip_y_px, step.clip_w_px, step.clip_h_px }, .{ 0, 0 });
            }
            continue;
        }
        const e = &p.win[sp.entry_of[step.layer].?];
        const chain = &app.shader_named.named[findNamed(app, e.name()).?].chain;
        const r = sp.layers[step.layer];

        // The frame under the window, for a translucent window's paste and
        // for a float's chain that reads it.
        if (needsUnder(e, chain)) {
            t.w_px = e.w;
            t.h_px = e.h;
            const under = drawUnder(app, t, p, surface_id, e, r, sp.steps[0..step_index], sp.placed, &sp.layers, &sp.entry_of);
            t.w_px = saved[0];
            t.h_px = saved[1];
            if (!under) continue;
        }

        stepWindowCursor(e, l.grid_id, snap);
        const drawn = drawWindowInput(app, t, surface_id, e, chain, r, surface_owns_cursor, .{ saved[0], saved[1] });
        // Nothing to run on: the frame keeps the window as the scene drew it.
        if (!drawn) continue;

        const run = windowInputs(app, p, e, chain, l, rects[0..rect_count], root_rows);
        drawWindowChain(p, e, chain, &run, text);
        e.ran_u = comparable(run.u);
        e.ran = true;
        e.result = e.output.tex;
        pasteWindow(p, p.wcomp.fbo, e, r.x_px, r.y_px);
        if (below_ok and !e.float) pasteWindow(p, p.below.fbo, e, r.x_px, r.y_px);
        // The result is next frame's iPrevFrame.
        if (chain.uses_prev) {
            std.mem.swap(Rt, &e.prev, &e.output);
            e.prev_primed = true;
        }
    }
    t.skip_cursor = surface_owns_cursor;
    gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, p.wcomp.fbo);
    gl_renderer.drawChromeLocked(app, t, surface_id);
    return true;
}

/// Whether the main surface's next frame may repaint bands of the frame kept
/// offscreen (renderBands) rather than draw it whole: window chains are all
/// that makes it go offscreen, none of them animates, and `scene` and
/// `wcomp` hold the last frame at this size. Called without App.mu: it
/// reads only this PostFx, which the drawing thread alone writes, and the
/// core's atomic glow switch. renderBands then checks, under App.mu, what
/// the layout decides (the plan and each chain) and may still say no. Main
/// surface only:
/// an external window has no partial-frame damage or back-buffer history
/// (gl_renderer.renderExternal draws every frame whole), so it has nothing
/// to repaint bands with.
pub fn bandable(app: *App, p: *const PostFx, t: *const gl_renderer.Target) bool {
    if (!p.kept or p.failed or p.custom_len != 0 or p.win_len == 0 or p.win_animating) return false;
    if (p.scene.w != t.w_px or p.scene.h != t.h_px or p.wcomp.w != t.w_px or p.wcomp.h != t.h_px) return false;
    const cp = app.corep orelse return false;
    return !core.zonvie_core_get_glow_enabled(cp);
}

pub const Banded = struct {
    /// How many of Target.own_bands the frame changed; 0 for nothing.
    own: usize = 0,
    /// The row height the bands were folded with.
    row_h_px: i32 = 0,
    /// Some grid eases: the caller keeps frames coming.
    moving: bool = false,
};

/// A frame of the main surface as bands of the kept one, `bandable` holding:
/// the rows `owed` names are redrawn into `p.scene`; a window's chain runs
/// again only when those rows reach it or its uniforms or cell textures
/// differ from its last run; `p.wcomp` is composed again, as windowStage
/// composes it, inside the bands that hold those rows and windows (written
/// to Target.own_bands, and to `owed` as spans). Nothing is drawn to the
/// screen: the caller copies what its back buffer needs (blitComposed).
///
/// Null when the frame has to be drawn whole instead, with `p.scene` and
/// `p.wcomp` left for renderFrame to draw over: the plan differs from the
/// kept frame's, or a window's result depends on more than its own rows and
/// uniforms (it reads iPrevFrame, or the frame under it). A null that comes
/// after windows were stepped leaves their cursor state, cell textures and
/// run records advanced to this frame, and the frame's uniforms filled once
/// (iFrame and iTimeDelta, which no chain on this path reads). The whole
/// frame that follows fills them again, steps the cursors again (to the
/// same state unless a commit moved the cursor between the two holds, in
/// which case as for any two frames), and resets the run records before it
/// runs every chain.
///
/// The bands rest on one premise: a chain that neither animates nor reads
/// iPrevFrame or the frame under it gives the same result for the same
/// input texture, cell textures and `comparable` uniforms. An input a chain
/// can read outside those breaks it and must be added to the staleness test
/// below. This is Linux's alone; macOS and Windows compose every frame.
/// Takes App.mu. Leaves the framebuffer bound on entry bound, and the
/// scissor test and blending off.
pub fn renderBands(app: *App, t: *gl_renderer.Target, p: *PostFx, owed: *frame_damage.Pending) ?Banded {
    if (owed.full) return null;
    var screen_fbo: gl.GLint = 0;
    gl.glGetIntegerv(gl.GL_FRAMEBUFFER_BINDING, &screen_fbo);
    const in_window = .{ t.ox_px, t.oy_px, t.fb_w_px, t.fb_h_px, t.flip_y, t.w_px, t.h_px };
    // Every target here is the view's size and top-down.
    t.ox_px = 0;
    t.oy_px = 0;
    t.fb_w_px = 0;
    t.fb_h_px = 0;
    t.flip_y = true;
    defer {
        t.band = null;
        t.defer_chrome = false;
        t.skip_cursor = false;
        gl_renderer.clipTo(t, null);
        gl.glDisable(gl.GL_BLEND);
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, @intCast(screen_fbo));
        t.ox_px = in_window[0];
        t.oy_px = in_window[1];
        t.fb_w_px = in_window[2];
        t.fb_h_px = in_window[3];
        t.flip_y = in_window[4];
        t.w_px = in_window[5];
        t.h_px = in_window[6];
    }
    const t0 = clock.nowNs();
    app.mu.lockUncancelable(clock.io());
    defer app.mu.unlock(clock.io());

    const layers = gl_renderer.surfaceLayers(app, 1);
    var sp: StagePlan = undefined;
    if (!sp.build(app, p, 1, layers) or sp.signature(p) != p.stage_sig) return null;
    for (sp.steps[0..sp.step_count]) |step| {
        if (step.kind == core.frontend_rules.WINDOW_CHAIN_STEP_REDRAW) continue;
        const e = &p.win[sp.entry_of[step.layer].?];
        const chain = &app.shader_named.named[findNamed(app, e.name()).?].chain;
        if (chain.uses_prev or needsUnder(e, chain)) return null;
    }

    const row_h: i32 = @intCast(app.cell_h_px);
    const w: i32 = @intCast(in_window[5]);
    const h: i32 = @intCast(in_window[6]);
    var out: Banded = .{ .row_h_px = row_h };
    var scene_bands: [frame_damage.max_bands]frame_damage.Band = undefined;
    const scene_n = if (owed.n == 0) 0 else core.damage_bands.bands(owed.spans[0..owed.n], row_h, h, &scene_bands);

    // The scene, as renderFrame draws it, inside each band.
    const surface_owns_cursor = shaderDrawsCursor(p);
    gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, p.scene.fbo);
    t.skip_cursor = surface_owns_cursor;
    t.defer_chrome = true;
    for (scene_bands[0..scene_n]) |b| {
        t.band = b;
        gl_renderer.clipTo(t, .{ 0, b.top_px, w, b.bottom_px });
        if (gl_renderer.renderMainLocked(app, t, t0).moving) out.moving = true;
    }
    t.band = null;
    t.defer_chrome = false;
    gl_renderer.clipTo(t, null);

    const snap = snapshotLocked(app, p, 1);
    fillUniforms(app, t, p, &snap);
    var rects: [256]core.zonvie_shader_layer = undefined;
    const rect_count = shader_inputs.layerRects(layers, &app.surface, app.cell_w_px, app.cell_h_px, &rects);
    const root_rows: u32 = if (layers.len != 0) layers[0].rows else 0;
    const text = stageTextures(app, p);

    // The windows whose result differs from the one kept. No chain here
    // reads the composed frame, so all of them run before any is pasted.
    var present: frame_damage.Pending = .{ .full = false };
    present.addAll(scene_bands[0..scene_n]);
    for (sp.steps[0..sp.step_count]) |step| {
        if (step.kind == core.frontend_rules.WINDOW_CHAIN_STEP_REDRAW) continue;
        const l = sp.placed[step.layer];
        const r = sp.layers[step.layer];
        const e = &p.win[sp.entry_of[step.layer].?];
        const chain = &app.shader_named.named[findNamed(app, e.name()).?].chain;
        stepWindowCursor(e, l.grid_id, &snap);
        const run = windowInputs(app, p, e, chain, l, rects[0..rect_count], root_rows);
        const cmp = comparable(run.u);
        const top = r.y_px;
        const bottom = r.y_px + r.h_px;
        var stale = !e.ran or run.changed or !std.mem.eql(u8, std.mem.asBytes(&cmp), std.mem.asBytes(&e.ran_u));
        for (scene_bands[0..scene_n]) |b| {
            if (top < b.bottom_px and bottom > b.top_px) stale = true;
        }
        if (!stale) continue;
        const drawn = drawWindowInput(app, t, 1, e, chain, r, surface_owns_cursor, .{ in_window[5], in_window[6] });
        if (!drawn) return null;
        drawWindowChain(p, e, chain, &run, text);
        e.ran_u = cmp;
        e.ran = true;
        // A chain may move ink anywhere in its window.
        present.add(top, bottom);
    }
    if (present.full) return null;
    if (present.isEmpty()) return out;
    const own = core.damage_bands.bands(present.spans[0..present.n], row_h, h, &t.own_bands);

    // Each band of the composed frame from the scene up, in the plan's
    // order; a window's kept result is pasted where its chain did not run.
    for (t.own_bands[0..own]) |b| {
        const clip = [4]i32{ 0, b.top_px, w, b.bottom_px };
        copyClipped(p, t, p.scene.tex, 0, 0, in_window[5], in_window[6], clip);
        for (sp.steps[0..sp.step_count]) |step| {
            const r = sp.layers[step.layer];
            if (step.kind == core.frontend_rules.WINDOW_CHAIN_STEP_REDRAW) {
                const y0 = @max(step.clip_y_px, b.top_px);
                const y1 = @min(step.clip_y_px + step.clip_h_px, b.bottom_px);
                if (y1 <= y0) continue;
                gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, p.wcomp.fbo);
                t.skip_cursor = surface_owns_cursor;
                gl_renderer.redrawLayerClippedLocked(app, t, 1, r.grid_id, .{ step.clip_x_px, y0, step.clip_w_px, y1 - y0 }, .{ 0, 0 });
                continue;
            }
            if (r.y_px >= b.bottom_px or r.y_px + r.h_px <= b.top_px) continue;
            const e = &p.win[sp.entry_of[step.layer].?];
            copyClipped(p, t, e.output.tex, r.x_px, r.y_px, e.w, e.h, clip);
        }
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, p.wcomp.fbo);
        t.skip_cursor = surface_owns_cursor;
        gl_renderer.clipTo(t, clip);
        gl_renderer.drawChromeLocked(app, t, 1);
    }
    owed.* = present;
    out.own = own;
    return out;
}

/// `src` (top-down) over the rect (x, y, w, h) of `p.wcomp`, as copyRect
/// lays it, inside `clip` (x0, y0, x1, y1). Leaves the scissor at `clip`.
fn copyClipped(p: *PostFx, t: *gl_renderer.Target, src: u32, x: i32, y: i32, w: u32, h: u32, clip: [4]i32) void {
    gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, p.wcomp.fbo);
    gl.glBindVertexArray(p.vao);
    gl.glDisable(gl.GL_BLEND);
    gl.glViewport(x, y, @intCast(w), @intCast(h));
    gl_renderer.clipTo(t, clip);
    gl.glUseProgram(p.copy.prog);
    gl.glUniform1f(p.copy.u_scale, 1);
    drawFullscreen(p.copy, src, false);
}

/// The composed frame (`p.wcomp`) over the view `t` of the bound
/// framebuffer, inside the scissor the caller set.
pub fn blitComposed(p: *PostFx, t: *const gl_renderer.Target) void {
    gl.glBindVertexArray(p.vao);
    gl.glDisable(gl.GL_BLEND);
    gl_renderer.viewport(t);
    gl.glUseProgram(p.copy.prog);
    gl.glUniform1f(p.copy.u_scale, 1);
    drawFullscreen(p.copy, p.wcomp.tex, !t.flip_y);
}

/// The entry for `grid_id` when it runs this frame: its textures are the
/// layer's size and for its kind (translucent, float) now (a layout newer than the last
/// reconcile is drawn plain until the next one), and its chain is compiled
/// here at its generation.
fn runnableEntry(app: *const App, p: *const PostFx, grid_id: i64, w: u32, h: u32, cols: u32, rows: u32, layer_flags: u32) ?usize {
    for (p.win[0..p.win_len], 0..) |*e, i| {
        if (e.grid_id != grid_id) continue;
        if (e.w != w or e.h != h or e.cols != cols or e.rows != rows) return null;
        if (e.translucent != shader_inputs.layerIsTranslucent(layer_flags) or e.float != shader_inputs.layerIsFloat(layer_flags)) return null;
        const ni = findNamed(app, e.name()) orelse return null;
        const chain = &app.shader_named.named[ni].chain;
        if (chain.generation != e.generation or chain.len == 0) return null;
        return i;
    }
    return null;
}

/// The frame under `e`'s window into `e.below` (macOS encodeWindowChainBelow):
/// every layer below it, whole, over the editor's background, with the
/// window's corner `r` at the texture's, then the plan steps before the
/// window's own (`before`: the plan walks by ascending z, so they are the
/// plan of the layers under it), each lower chain's result of this frame
/// pasted rather than run again. No cursor. `t` is sized as the entry. False
/// when nothing could be drawn. Caller holds App.mu.
fn drawUnder(
    app: *App,
    t: *gl_renderer.Target,
    p: *PostFx,
    surface_id: i64,
    e: *WinChain,
    r: core.zonvie_window_chain_layer,
    before: []const core.zonvie_window_chain_step,
    placed: []const core.Layer,
    plan_layers: *const [stage_max_layers]core.zonvie_window_chain_layer,
    entry_of: *const [stage_max_layers]?usize,
) bool {
    const skip_cursor = t.skip_cursor;
    defer t.skip_cursor = skip_cursor;
    t.skip_cursor = true;
    const origin = [2]i32{ r.x_px, r.y_px };
    gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, e.below.fbo);
    if (!gl_renderer.renderUnderLocked(app, t, surface_id, r.z, origin)) return false;
    for (before) |step| {
        const lower = plan_layers[step.layer];
        if (step.kind == core.frontend_rules.WINDOW_CHAIN_STEP_REDRAW) {
            // The clip in the texture's px, cut to it.
            const x0 = @max(0, step.clip_x_px - r.x_px);
            const y0 = @max(0, step.clip_y_px - r.y_px);
            const x1 = @min(@as(i32, @intCast(e.w)), step.clip_x_px + step.clip_w_px - r.x_px);
            const y1 = @min(@as(i32, @intCast(e.h)), step.clip_y_px + step.clip_h_px - r.y_px);
            if (x1 <= x0 or y1 <= y0) continue;
            gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, e.below.fbo);
            gl_renderer.redrawLayerClippedLocked(app, t, surface_id, placed[step.layer].grid_id, .{ x0, y0, x1 - x0, y1 - y0 }, origin);
            continue;
        }
        const le = &p.win[entry_of[step.layer].?];
        pasteWindow(p, e.below.fbo, le, lower.x_px - r.x_px, lower.y_px - r.y_px);
    }
    return true;
}

/// `e`'s result of this frame over the top-down framebuffer `dst_fbo`, the
/// window's corner at (x, y) (macOS encodeWindowChainPaste); nothing when
/// the chain has not run this frame. A window that is not translucent
/// (shader_inputs.layerIsTranslucent: at any [window] opacity) replaces
/// its rect, alpha included. A translucent window's rect becomes the frame
/// under it (`e.below`) with the result over it: result.rgb + below * (1 -
/// input alpha), the input's alpha over the frame's. So the alpha the chain wrote
/// is ignored, and its colour is taken as premultiplied by the window's
/// alpha, as its input is. Leaves blending off.
fn pasteWindow(p: *PostFx, dst_fbo: u32, e: *const WinChain, x: i32, y: i32) void {
    if (e.result == 0) return;
    if (!e.translucent) return copyRect(p, dst_fbo, e.result, x, y, e.w, e.h);
    copyRect(p, dst_fbo, e.below.tex, x, y, e.w, e.h);
    gl.glEnable(gl.GL_BLEND);
    gl.glBlendFuncSeparate(gl.GL_ZERO, gl.GL_ONE_MINUS_SRC_ALPHA, gl.GL_ONE, gl.GL_ONE_MINUS_SRC_ALPHA);
    drawFullscreen(p.copy, e.input.tex, false);
    gl.glBlendFuncSeparate(gl.GL_ONE, gl.GL_ONE, gl.GL_ZERO, gl.GL_ONE);
    drawFullscreen(p.copy, e.result, false);
    gl.glDisable(gl.GL_BLEND);
}

/// `src` (a top-down texture) over the rect (x, y, w, h) of the top-down
/// framebuffer `dst_fbo`, replacing it, alpha included; what falls outside
/// the framebuffer is clipped by the viewport.
fn copyRect(p: *PostFx, dst_fbo: u32, src: u32, x: i32, y: i32, w: u32, h: u32) void {
    gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, dst_fbo);
    gl.glBindVertexArray(p.vao);
    gl.glDisable(gl.GL_BLEND);
    gl.glDisable(gl.GL_SCISSOR_TEST);
    // A top-down target's row y is the image's row y.
    gl.glViewport(x, y, @intCast(w), @intCast(h));
    gl.glUseProgram(p.copy.prog);
    gl.glUniform1f(p.copy.u_scale, 1);
    drawFullscreen(p.copy, src, false);
}

/// One run of a window's chain over `e.input` into `e.output`
/// (SurfaceWindowChainState.run, windows Renderer.runWindowChain) is
/// windowInputs, then drawWindowChain on what it returned: this. The
/// uniforms are this frame's surface block with the geometry and the cursor
/// made the window's; an input is bound only when the chain reads it;
/// iBelowFloats is the frame under a float (`e.below`, drawn by the stage)
/// and the background texel for any other window.
const WinRun = struct {
    u: Uniforms,
    /// iCellAge and iRowOffset; 0 when the chain binds none.
    age: u32 = 0,
    rows: u32 = 0,
    /// A cell texture was uploaded here: it differs from the last run's.
    changed: bool = false,
};

/// The window's uniform block and its
/// cell textures, uploaded when stale. Caller holds App.mu.
fn windowInputs(app: *App, p: *PostFx, e: *WinChain, chain: *const Chain, l: core.Layer, rects: []const core.zonvie_shader_layer, root_rows: u32) WinRun {
    const g = layer_geom.Geom.of(l, app.surface.gridFont(l.grid_id), app.cell_w_px, app.cell_h_px);
    var run: WinRun = .{ .u = p.uniforms };
    const u = &run.u;
    core.fillWindowUniforms(u, e.w, e.h, .{ @floatFromInt(g.cell_w_px), @floatFromInt(g.row_h_px) }, l.rows, e.cursor);

    var age: u32 = 0;
    var rows: u32 = 0;
    u.iTimeLastEdit = 0;
    if ((chain.uses_edit or chain.uses_cell_text) and e.row_tex != 0) {
        if (!core.fillWindowLayer(u, rects, root_rows, l.grid_id)) u.iRootRows = @intCast(l.rows);
        var values: []const f32 = &.{};
        if (e.root) {
            age = syncCellAge(app, p, e.grid_id, l);
            e.age_cache = p.age_cache;
            // Whether that uploaded is not reported: taken as changed.
            run.changed = true;
        } else switch (app.cell_age.sync(e.grid_id, e.cols, e.rows, e.age_fresh, &e.age_cache, &values)) {
            .unavailable => {},
            .clean => age = e.age_tex,
            .dirty => {
                defer app.cell_age.endUpload();
                gl.glBindTexture(gl.GL_TEXTURE_2D, e.age_tex);
                gl.glTexSubImage2D(gl.GL_TEXTURE_2D, 0, 0, 0, @intCast(e.cols), @intCast(e.rows), gl.GL_RED, gl.GL_FLOAT, values.ptr);
                e.age_fresh = false;
                age = e.age_tex;
                run.changed = true;
            },
        }
        u.iTimeLastEdit = e.age_cache.last_edit;
        // iRowOffset: the offset this window's rows were drawn with, in its
        // own cells.
        const ro = &e.row_offsets;
        ro.begin(app.alloc, e.cols, e.rows);
        if (app.surface.gridEase(l.grid_id)) |ease| {
            const region = ease.region();
            if (region[1] > region[0]) ro.add(0, e.cols, region[0], region[1], ease.offset_px);
        }
        if (ro.cols == e.cols and ro.rows == e.rows) {
            if (ro.dirty) {
                gl.glBindTexture(gl.GL_TEXTURE_2D, e.row_tex);
                gl.glTexSubImage2D(gl.GL_TEXTURE_2D, 0, 0, 0, @intCast(e.cols), @intCast(e.rows), gl.GL_RED, gl.GL_FLOAT, ro.values.items.ptr);
                ro.dirty = false;
                run.changed = true;
            }
            rows = e.row_tex;
        }
    }
    run.age = age;
    run.rows = rows;
    return run;
}

/// `chain`'s passes over `e.input` into
/// `e.output`, reading what `run` holds.
fn drawWindowChain(p: *PostFx, e: *WinChain, chain: *const Chain, run: *const WinRun, text: u32) void {
    const age = run.age;
    const rows = run.rows;
    gl.glBindBuffer(gl.GL_UNIFORM_BUFFER, p.ubo);
    gl.glBufferSubData(gl.GL_UNIFORM_BUFFER, 0, @sizeOf(Uniforms), &run.u);
    gl.glBindBufferBase(gl.GL_UNIFORM_BUFFER, binding.uniforms, p.ubo);
    gl.glActiveTexture(texUnit(binding.prev_frame));
    // The chain's first frame reads its input, as on macOS and Windows.
    gl.glBindTexture(gl.GL_TEXTURE_2D, if (!chain.uses_prev) p.black else if (e.prev_primed and e.prev.tex != 0) e.prev.tex else e.input.tex);
    gl.glActiveTexture(texUnit(binding.cell_age));
    gl.glBindTexture(gl.GL_TEXTURE_2D, if (age != 0) age else p.black);
    if (chain.uses_cell_text) {
        gl.glActiveTexture(texUnit(binding.cell_text));
        gl.glBindTexture(gl.GL_TEXTURE_2D, if (text != 0) text else p.zero_text);
    }
    gl.glActiveTexture(texUnit(binding.row_offset));
    gl.glBindTexture(gl.GL_TEXTURE_2D, if (rows != 0) rows else p.black);
    gl.glActiveTexture(texUnit(binding.below_floats));
    const below = if (!chain.uses_below) p.black else if (e.float) e.below.tex else p.win_bg;
    gl.glBindTexture(gl.GL_TEXTURE_2D, if (below != 0) below else p.black);

    gl.glBindVertexArray(p.vao);
    gl.glDisable(gl.GL_BLEND);
    gl.glDisable(gl.GL_SCISSOR_TEST);
    gl.glViewport(0, 0, @intCast(e.w), @intCast(e.h));
    var src = e.input.tex;
    for (chain.passes[0..chain.len], 0..) |c, i| {
        const last = i + 1 == chain.len;
        const dst = if (last) &e.output else &e.ping[i % 2];
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, dst.fbo);
        drawFullscreen(c.pass, src, false);
        if (!last) src = e.ping[i % 2].tex;
    }
}

/// This surface's iCellAge texture, uploaded when the core stamped it since
/// the last frame; 0 when it cannot be bound. Its size is the surface's
/// root grid: the main window's screen-space cells (texture 1), or the
/// external window's own grid.
fn syncCellAge(app: *App, p: *PostFx, surface_id: i64, root: ?core.Layer) u32 {
    const r = root orelse return 0;
    const fresh = p.age_tex == 0 or p.age_cols != r.cols or p.age_rows != r.rows;
    var values: []const f32 = &.{};
    switch (app.cell_age.sync(surface_id, r.cols, r.rows, fresh, &p.age_cache, &values)) {
        .unavailable => return 0,
        .clean => {},
        .dirty => {
            defer app.cell_age.endUpload();
            if (p.age_tex == 0) gl.glGenTextures(1, &p.age_tex);
            gl.glBindTexture(gl.GL_TEXTURE_2D, p.age_tex);
            gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MIN_FILTER, gl.GL_NEAREST);
            gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MAG_FILTER, gl.GL_NEAREST);
            // Storage is specified only when the grid size changes; a same-size
            // update rewrites the existing storage.
            if (fresh) {
                gl.glTexImage2D(gl.GL_TEXTURE_2D, 0, gl.GL_R32F, @intCast(r.cols), @intCast(r.rows), 0, gl.GL_RED, gl.GL_FLOAT, values.ptr);
            } else {
                gl.glTexSubImage2D(gl.GL_TEXTURE_2D, 0, 0, 0, @intCast(r.cols), @intCast(r.rows), gl.GL_RED, gl.GL_FLOAT, values.ptr);
            }
            p.age_cols = r.cols;
            p.age_rows = r.rows;
        },
    }
    return p.age_tex;
}

/// Deletes texture `tex` when it exists and zeroes the name, so a guard
/// that tests it for 0 creates it again rather than using a dead name.
fn deleteTex(tex: *u32) void {
    if (tex.* != 0) gl.glDeleteTextures(1, tex);
    tex.* = 0;
}

fn nearest() void {
    gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MIN_FILTER, gl.GL_NEAREST);
    gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MAG_FILTER, gl.GL_NEAREST);
}

/// Copy this surface's iCellText mirror into `text_scratch` when its store
/// changed since the last frame. Caller holds App.mu, the lock the flush
/// commits the text under, and the same hold drew the scene's rows: the copy
/// pairs with that commit. The store's leaf lock is held only for the copy.
fn stageCellText(app: *App, p: *PostFx, surface_id: i64) void {
    var values: []const u32 = &.{};
    const force = p.text_tex == 0 or p.text_lost;
    switch (app.cell_text.sync(shader_inputs.cellTextGrid(surface_id), force, &p.text_cache, &values)) {
        .unavailable, .clean => return,
        .dirty => {},
    }
    defer app.cell_text.endUpload();
    // Grows only when the cell grid does; a frame at a known size allocates nothing.
    p.text_scratch.ensureTotalCapacity(app.alloc, values.len) catch {
        p.text_lost = true;
        return;
    };
    p.text_scratch.clearRetainingCapacity();
    p.text_scratch.appendSliceAssumeCapacity(values);
    p.text_staged = true;
    p.text_lost = false;
}

/// This surface's iCellText texture, uploaded from the staged copy; 0 until
/// a row has arrived. Created only when the store's cell grid changes.
fn uploadCellText(p: *PostFx) u32 {
    if (!p.text_staged) return p.text_tex;
    p.text_staged = false;
    const values = p.text_scratch.items;
    const cols = p.text_cache.cols;
    const rows = p.text_cache.rows;
    std.debug.assert(values.len == @as(usize, cols) * rows * core.cell_text_store.texel_stride);
    // Rows of RGBA32UI texels are 16-byte multiples; the glyph uploads set 1.
    gl.glPixelStorei(gl.GL_UNPACK_ALIGNMENT, 4);
    if (p.text_tex == 0 or p.text_cols != cols or p.text_rows != rows) {
        if (p.text_tex == 0) gl.glGenTextures(1, &p.text_tex);
        gl.glBindTexture(gl.GL_TEXTURE_2D, p.text_tex);
        nearest();
        gl.glTexImage2D(gl.GL_TEXTURE_2D, 0, gl.GL_RGBA32UI, @intCast(cols), @intCast(rows), 0, gl.GL_RGBA_INTEGER, gl.GL_UNSIGNED_INT, values.ptr);
        p.text_cols = cols;
        p.text_rows = rows;
    } else {
        gl.glBindTexture(gl.GL_TEXTURE_2D, p.text_tex);
        gl.glTexSubImage2D(gl.GL_TEXTURE_2D, 0, 0, 0, @intCast(cols), @intCast(rows), gl.GL_RGBA_INTEGER, gl.GL_UNSIGNED_INT, values.ptr);
    }
    return p.text_tex;
}

/// This surface's iRowOffset texture from the offsets snapshotted with the
/// scene (Snapshot); uploaded only when an offset changed. 0 with no root.
fn uploadRowOffsets(p: *PostFx) u32 {
    const ro = &p.row_offsets;
    if (ro.cols == 0 or ro.rows == 0) return 0;
    if (p.row_tex == 0 or p.row_cols != ro.cols or p.row_rows != ro.rows) {
        if (p.row_tex == 0) gl.glGenTextures(1, &p.row_tex);
        gl.glBindTexture(gl.GL_TEXTURE_2D, p.row_tex);
        nearest();
        gl.glTexImage2D(gl.GL_TEXTURE_2D, 0, gl.GL_R32F, @intCast(ro.cols), @intCast(ro.rows), 0, gl.GL_RED, gl.GL_FLOAT, ro.values.items.ptr);
        p.row_cols = ro.cols;
        p.row_rows = ro.rows;
        ro.dirty = false;
    } else if (ro.dirty) {
        gl.glBindTexture(gl.GL_TEXTURE_2D, p.row_tex);
        gl.glTexSubImage2D(gl.GL_TEXTURE_2D, 0, 0, 0, @intCast(ro.cols), @intCast(ro.rows), gl.GL_RED, gl.GL_FLOAT, ro.values.items.ptr);
        ro.dirty = false;
    }
    return p.row_tex;
}

/// Frees the context's objects; the next realize builds them again.
pub fn unrealize(p: *PostFx) void {
    p.scene.deinit();
    p.extract.deinit();
    for (&p.mips) |*m| m.deinit();
    for (&p.ping) |*r| r.deinit();
    p.prev.deinit();
    p.out.deinit();
    p.below.deinit();
    // The next prepare's syncChains reads the names again and the next
    // reconcile rebuilds the entries.
    for (&p.win) |*e| e.releaseGl();
    p.win_len = 0;
    p.wcomp.deinit();
    deleteTex(&p.win_bg);
    if (p.age_tex != 0) gl.glDeleteTextures(1, &p.age_tex);
    if (p.text_tex != 0) gl.glDeleteTextures(1, &p.text_tex);
    if (p.zero_text != 0) gl.glDeleteTextures(1, &p.zero_text);
    if (p.row_tex != 0) gl.glDeleteTextures(1, &p.row_tex);
    // `p.custom` only copies this chain's passes, and those of the named
    // chains, which are every window's (App.shader_named) and stay.
    p.default_chain.deinit();
    for ([_]Pass{ p.copy, p.down, p.up }) |pass| if (pass.prog != 0) gl.glDeleteProgram(pass.prog);
    if (p.ubo != 0) gl.glDeleteBuffers(1, &p.ubo);
    if (p.black != 0) gl.glDeleteTextures(1, &p.black);
    if (p.vao != 0) gl.glDeleteVertexArrays(1, &p.vao);
    // CPU memory, not the context's: freed by the owner (deinit).
    const row_offsets = p.row_offsets;
    var text_scratch = p.text_scratch;
    text_scratch.clearRetainingCapacity();
    // Each slot keeps its row-offset buffer (releaseGl).
    const win = p.win;
    p.* = .{ .row_offsets = row_offsets, .text_scratch = text_scratch, .win = win };
}

/// Frees what outlives the context: the row offsets' and cell text's
/// buffers, the window chains' included.
pub fn deinit(p: *PostFx, alloc: std.mem.Allocator) void {
    p.row_offsets.deinit(alloc);
    p.text_scratch.deinit(alloc);
    for (&p.win) |*e| e.row_offsets.deinit(alloc);
}
