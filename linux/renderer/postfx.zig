//! The main window's post-processing: the neon glow bloom
//! (vim.g.zonvie_glow) and the custom shader chain ([shaders] in
//! config.toml). When either is active the grid is drawn into an offscreen
//! texture, stored top-down as the Shadertoy preamble's vUV expects; the
//! bloom is added onto it, then each custom shader reads the previous
//! output and the last one writes the window's framebuffer. Same passes as
//! the D3D11 renderer (windows/shaders/main.hlsl, PSKawase*); the chain's
//! geometry is the core's (glow_chain.zig). Each PostFx belongs to one GL
//! context and is used only with it current, on the main thread.

const std = @import("std");
const core = @import("zonvie_core");
const clock = core.clock;
const gl = @import("../gl.zig");
const App = @import("../app.zig").App;
const gl_renderer = @import("gl_renderer.zig");
const applog = @import("../app_log.zig");
const shader_inputs = @import("../shader_inputs.zig");

const glow_chain = core.glow_chain;
const Uniforms = core.zonvie_shader_uniforms;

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
        // A new texture holds garbage; iPrevFrame reads it before any pass
        // has written it.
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
    /// The applied chain's passes, copied from `default_chain` or a `named`
    /// entry (which own the programs); the flags below are that chain's.
    custom: [max_custom]Custom = @splat(.{}),
    custom_len: usize = 0,
    default_chain: Chain = .{},
    named: [max_named]Named = @splat(.{}),
    named_len: usize = 0,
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
};

/// Whether a surface drawn with `p` needs the offscreen path this frame.
pub fn active(app: *App, p: *const PostFx) bool {
    if (p.failed) return false;
    if (p.custom_len != 0) return true;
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
/// lists that this PostFx has not cached, report each first compile of a
/// generation, drop chains the core no longer lists, then apply the active
/// chain. Each chain is built aside and enters the cache only once whole;
/// `p.custom` changes only in applyActive. Also republishes the input union.
pub fn syncChains(app: *App, p: *PostFx) void {
    // Taken first: a notification during the sync (our own report fires one)
    // leaves this PostFx unsynced, and the next frame looks again.
    p.chains_seen = app.shader_chains_rev.load(.acquire);
    const cp = app.corep orelse return applyActive(app, p);
    var state = std.mem.zeroes(core.zonvie_shader_state);
    core.zonvie_core_shader_state(cp, &state);
    syncInputs(app, cp, state.registry_input_flags);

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

        const cached_index = findNamed(p, name);
        const cached_gen: ?u32 = if (cached_index) |i| p.named[i].chain.generation else null;
        const target = shader_inputs.chainCompileTarget(info.state, info.generation, info.good_generation, cached_gen) orelse continue;
        if (cached_index == null and p.named_len == max_named) continue;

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
            p.named[i].chain.deinit();
            p.named[i].chain = chain;
            if (was_applied) {
                // `p.custom` held the deleted programs. The redefinition
                // takes their place even when the apply below keeps the
                // current chain (another name is active but not compiled).
                // `applied` keeps the old generation, so with this name
                // still active the apply below logs the switch as the other
                // frontends do.
                install(p, &p.named[i].chain);
            }
        } else {
            const n = &p.named[p.named_len];
            n.* = .{ .name_len = name.len, .chain = chain };
            @memcpy(n.name_buf[0..name.len], name);
            p.named_len += 1;
        }
        applog.appLog("[CustomShader] chain '{s}' gen {d} compiled ({d} passes)\n", .{ name, target.generation, chain.len });
        if (target.report) core.zonvie_core_shader_chain_result(cp, name.ptr, name.len, target.generation, true, null, 0);
    }

    // A name the core no longer lists (undefine, session reset) is not drawn
    // again; with it active the core has already fallen back.
    var dropped_applied = false;
    if (listed_complete) {
        var i: usize = 0;
        while (i < p.named_len) {
            const cached = p.named[i].name();
            const still_listed = for (listed[0..listed_count]) |*n| {
                if (std.mem.eql(u8, std.mem.sliceTo(n, 0), cached)) break true;
            } else false;
            if (still_listed) {
                i += 1;
                continue;
            }
            applog.appLog("[CustomShader] chain '{s}' dropped\n", .{cached});
            if (p.applied.kind == .named and std.mem.eql(u8, p.applied.name(), cached)) dropped_applied = true;
            p.named[i].chain.deinit();
            p.named_len -= 1;
            std.mem.copyForwards(Named, p.named[i..p.named_len], p.named[i + 1 .. p.named_len + 1]);
        }
    }
    // `p.custom` must not keep pointing at deleted programs.
    if (dropped_applied) uninstall(p);
    applyActive(app, p);
}

fn findNamed(p: *const PostFx, name: []const u8) ?usize {
    for (p.named[0..p.named_len], 0..) |*n, i| {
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
/// A named chain not compiled here (pending or failed) keeps the current
/// chain; before the first apply the [shaders] chain stands in for it.
pub fn applyActive(app: *App, p: *PostFx) void {
    var state = std.mem.zeroes(core.zonvie_shader_state);
    if (app.corep) |cp| core.zonvie_core_shader_state(cp, &state);

    var names: [max_named][]const u8 = undefined;
    for (p.named[0..p.named_len], 0..) |*n, i| names[i] = n.name();
    const has_default = p.default_chain.len != 0;
    var choice = core.frontend_rules.shaderActiveChoice(state.active_kind, std.mem.sliceTo(&state.active_name, 0), names[0..p.named_len], has_default);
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
            const n = &p.named[i];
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
    // iPrevFrame: freed, renderFrame's Rt.ensure makes them again cleared,
    // with no framebuffer binding changed here.
    p.prev.deinit();
    p.out.deinit();
    // The cell text may have been left unstaged while the old chain did not
    // read it: the next frame takes the whole store.
    p.text_lost = true;
    if (p.uses_cell_text and p.zero_text == 0) {
        // An unsigned sampler must not read the RGBA8 `black`.
        gl.glGenTextures(1, &p.zero_text);
        gl.glBindTexture(gl.GL_TEXTURE_2D, p.zero_text);
        const zero_u = [_]u32{ 0, 0, 0, 0 };
        gl.glPixelStorei(gl.GL_UNPACK_ALIGNMENT, 4);
        gl.glTexImage2D(gl.GL_TEXTURE_2D, 0, gl.GL_RGBA32UI, 1, 1, 0, gl.GL_RGBA_INTEGER, gl.GL_UNSIGNED_INT, &zero_u);
        nearest();
    }
}

/// No chain applied, before the programs `p.custom` points at are deleted.
fn uninstall(p: *PostFx) void {
    install(p, null);
    p.applied = .{};
}

/// Publish the shader inputs the core produces: the [shaders] chain's and
/// every defined chain's (`registry_flags`). shader_wants_cell_text keeps the
/// cell-text store filled while ANY chain reads it, so a switch finds it
/// filled, and drops back when none does. The core is told the [shaders]
/// chain's flags only when the union changed: every call makes it resend
/// every row's cell text. Main thread, outside any core callback; never
/// from the switch path.
fn syncInputs(app: *App, cp: *core.zonvie_core, registry_flags: u32) void {
    const union_flags = shader_inputs.inputUnion(app.shader_config_input_flags, registry_flags);
    app.shader_wants_cell_text.store(union_flags & core.SHADER_INPUT_CELL_TEXT != 0, .release);
    if (union_flags == app.shader_input_union_sent) return;
    app.shader_input_union_sent = union_flags;
    core.zonvie_core_set_shader_inputs_enabled(cp, @intCast(app.shader_config_input_flags));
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
    if (block != gl.GL_INVALID_INDEX) gl.glUniformBlockBinding(pass.prog, block, 1);
    gl.glUseProgram(pass.prog);
    gl.glUniform1i(gl.glGetUniformLocation(pass.prog, "zonvie_iChannel0Tex"), 0);
    const u_prev = gl.glGetUniformLocation(pass.prog, "zonvie_iPrevFrameTex");
    const u_age = gl.glGetUniformLocation(pass.prog, "iCellAge");
    const u_text = gl.glGetUniformLocation(pass.prog, "iCellText");
    const u_row = gl.glGetUniformLocation(pass.prog, "iRowOffset");
    if (u_prev >= 0) gl.glUniform1i(u_prev, 2);
    if (u_age >= 0) gl.glUniform1i(u_age, 3);
    if (u_text >= 0) gl.glUniform1i(u_text, 4);
    if (u_row >= 0) gl.glUniform1i(u_row, 5);
    const u_below = gl.glGetUniformLocation(pass.prog, "zonvie_iBelowFloatsTex");
    if (u_below >= 0) gl.glUniform1i(u_below, 6);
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
const CursorState = struct { rect: [4]f32, color: [4]f32, cell: [2]f32, shown: bool };
fn cursorState(app: *App, surface_id: i64) ?CursorState {
    const cur = app.surface.committedCursor();
    if (cur.verts.len == 0) return null;
    const layer = for (app.surface.committedSurfaceLayers(surface_id)) |l| {
        if (l.grid_id == cur.grid_id) break l;
    } else return null;
    const b = core.cursor_rect.bounds(core.Vertex, cur.verts, @floatFromInt(layer.x_px), @floatFromInt(layer.y_px)) orelse return null;
    // The cursor's cell is its grid's: a per-grid font's when it has one.
    const f = app.surface.gridFont(cur.grid_id);
    const cell: [2]f32 = .{
        @floatFromInt(if (f) |g| g.cell_w_px else app.cell_w_px),
        @floatFromInt(if (f) |g| g.cell_h_px else app.cell_h_px),
    };
    return .{ .rect = .{ b.left, b.bottom, b.width(), b.height() }, .color = cur.verts[0].color, .cell = cell, .shown = app.cursor_blink.visible };
}

/// What a shaded frame reads of App state, taken under the App.mu hold that
/// drew the scene, so a frame never pairs one flush's rows with another's
/// inputs. iLayers is written into `uniforms` and iRowOffset into
/// `row_offsets` in that hold too.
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
    if (p.uses_edit) {
        shader_inputs.fillLayers(&p.uniforms, layers, &app.surface, app.cell_w_px, app.cell_h_px);
        p.row_offsets.fill(app.alloc, layers, &app.surface, s.lattice);
        s.age_root = for (layers) |l| {
            if (l.grid_id == surface_id) break l;
        } else null;
    }
    if (p.uses_cell_text) stageCellText(app, p, surface_id);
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
    // One App.mu hold draws the scene's rows and snapshots the shader
    // inputs; the GL uploads run from the snapshot after it.
    const t0 = clock.nowNs();
    app.mu.lockUncancelable(clock.io());
    const f = if (surface_id == 1) gl_renderer.renderMainLocked(app, t, t0) else gl_renderer.renderExternalSceneLocked(app, t, surface_id, t0);
    const snap: Snapshot = if (p.custom_len != 0) snapshotLocked(app, p, surface_id) else .{};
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
    if (app.corep) |cp| {
        if (core.zonvie_core_get_glow_enabled(cp)) bloom(app, t, p, cp, surface_id);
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
        drawFullscreen(p.copy, p.scene.tex, to_screen);
        return f;
    }

    if (p.uses_prev) {
        p.prev.ensure(t.w_px, t.h_px);
        p.out.ensure(t.w_px, t.h_px);
    }
    const age = if (p.uses_edit) syncCellAge(app, p, surface_id, snap.age_root) else 0;
    const rows = if (p.uses_edit) uploadRowOffsets(p) else 0;
    const text = if (p.uses_cell_text) uploadCellText(p) else 0;
    fillUniforms(app, t, p, &snap);
    gl.glBindBuffer(gl.GL_UNIFORM_BUFFER, p.ubo);
    gl.glBufferSubData(gl.GL_UNIFORM_BUFFER, 0, @sizeOf(Uniforms), &p.uniforms);
    gl.glBindBufferBase(gl.GL_UNIFORM_BUFFER, 1, p.ubo);
    gl.glActiveTexture(gl.GL_TEXTURE2);
    gl.glBindTexture(gl.GL_TEXTURE_2D, if (p.uses_prev) p.prev.tex else p.black);
    gl.glActiveTexture(gl.GL_TEXTURE3);
    gl.glBindTexture(gl.GL_TEXTURE_2D, if (age != 0) age else p.black);
    if (p.uses_cell_text) {
        gl.glActiveTexture(gl.GL_TEXTURE4);
        gl.glBindTexture(gl.GL_TEXTURE_2D, if (text != 0) text else p.zero_text);
    }
    if (p.uses_edit) {
        gl.glActiveTexture(gl.GL_TEXTURE5);
        gl.glBindTexture(gl.GL_TEXTURE_2D, if (rows != 0) rows else p.black);
    }
    if (p.uses_below) {
        gl.glActiveTexture(gl.GL_TEXTURE6);
        gl.glBindTexture(gl.GL_TEXTURE_2D, if (below_ok) p.below.tex else p.black);
    }
    var src = p.scene.tex;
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
    }
    return f;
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
    if (p.age_tex != 0) gl.glDeleteTextures(1, &p.age_tex);
    if (p.text_tex != 0) gl.glDeleteTextures(1, &p.text_tex);
    if (p.zero_text != 0) gl.glDeleteTextures(1, &p.zero_text);
    if (p.row_tex != 0) gl.glDeleteTextures(1, &p.row_tex);
    // `p.custom` only copies these chains' passes.
    p.default_chain.deinit();
    for (p.named[0..p.named_len]) |*n| n.chain.deinit();
    for ([_]Pass{ p.copy, p.down, p.up }) |pass| if (pass.prog != 0) gl.glDeleteProgram(pass.prog);
    if (p.ubo != 0) gl.glDeleteBuffers(1, &p.ubo);
    if (p.black != 0) gl.glDeleteTextures(1, &p.black);
    if (p.vao != 0) gl.glDeleteVertexArrays(1, &p.vao);
    // CPU memory, not the context's: freed by the owner (deinit).
    const row_offsets = p.row_offsets;
    var text_scratch = p.text_scratch;
    text_scratch.clearRetainingCapacity();
    p.* = .{ .row_offsets = row_offsets, .text_scratch = text_scratch };
}

/// Frees what outlives the context: the row offsets' and cell text's buffers.
pub fn deinit(p: *PostFx, alloc: std.mem.Allocator) void {
    p.row_offsets.deinit(alloc);
    p.text_scratch.deinit(alloc);
}
