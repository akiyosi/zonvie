const std = @import("std");
const builtin = @import("builtin");
const core = @import("zonvie_core");
const c = @import("../win32.zig").c;
const applog = @import("../app_log.zig");
const render_pipeline_helpers = @import("../render_pipeline_helpers.zig");
const compiled_shaders = @import("../shaders/compiled_shaders.zig");
const custom_shader_mod = @import("custom_shader_pipeline.zig");
const CustomShaderPipeline = custom_shader_mod.CustomShaderPipeline;

const MaxSwapchainBuffers: usize = 4;
const MaxPendingBackDamageRects: usize = 64;

const CtxOwnerTid = if (std.debug.runtime_safety) std.atomic.Value(usize) else void;

fn currentTid() usize {
    return @intCast(std.Thread.getCurrentId());
}

const BackDamage = render_pipeline_helpers.BackDamageQueue(c.RECT, MaxSwapchainBuffers, MaxPendingBackDamageRects);

const BackCopyDamage = struct {
    full: bool = false,
    rect_count: usize = 0,
};

// --- d3dcompiler_47: we do NOT include d3dcompiler.h in @cImport (it tends to explode on mingw),
// so we declare only what we need here.
const HRESULT = c_long;

// Minimal ID3DBlob declaration (COM)
const ID3DBlob = extern struct {
    lpVtbl: *const Vtbl,
    const Vtbl = extern struct {
        // IUnknown
        QueryInterface: ?*const fn (*ID3DBlob, *const c.GUID, *?*anyopaque) callconv(.c) HRESULT,
        AddRef: ?*const fn (*ID3DBlob) callconv(.c) c_ulong,
        Release: ?*const fn (*ID3DBlob) callconv(.c) c_ulong,
        // ID3D10Blob
        GetBufferPointer: ?*const fn (*ID3DBlob) callconv(.c) ?*anyopaque,
        GetBufferSize: ?*const fn (*ID3DBlob) callconv(.c) usize,
    };
};

extern "d3dcompiler_47" fn D3DCompile(
    pSrcData: ?*const anyopaque,
    SrcDataSize: usize,
    pSourceName: ?[*:0]const u8,
    pDefines: ?*anyopaque, // D3D_SHADER_MACRO*
    pInclude: ?*anyopaque, // ID3DInclude*
    pEntryPoint: [*:0]const u8,
    pTarget: [*:0]const u8,
    Flags1: c_uint,
    Flags2: c_uint,
    ppCode: *?*ID3DBlob,
    ppErrorMsgs: *?*ID3DBlob,
) callconv(.c) HRESULT;

// --- DirectComposition API declarations ---
// Use non-optional function pointers to avoid Zig's optional type checking issues with COM vtables

// IDCompositionVisual
const IDCompositionVisual = extern struct {
    lpVtbl: *const Vtbl,
    const Vtbl = extern struct {
        // IUnknown
        QueryInterface: *const fn (*IDCompositionVisual, *const c.GUID, *?*anyopaque) callconv(.c) HRESULT,
        AddRef: *const fn (*IDCompositionVisual) callconv(.c) c_ulong,
        Release: *const fn (*IDCompositionVisual) callconv(.c) c_ulong,
        // IDCompositionVisual methods (in vtable order)
        SetOffsetX_1: *const anyopaque,
        SetOffsetX_2: *const anyopaque,
        SetOffsetY_1: *const anyopaque,
        SetOffsetY_2: *const anyopaque,
        SetTransform_1: *const anyopaque,
        SetTransform_2: *const anyopaque,
        SetTransformParent: *const anyopaque,
        SetEffect: *const anyopaque,
        SetBitmapInterpolationMode: *const anyopaque,
        SetBorderMode: *const anyopaque,
        SetClip_1: *const anyopaque,
        SetClip_2: *const anyopaque,
        SetContent: *const fn (*IDCompositionVisual, ?*c.IUnknown) callconv(.c) HRESULT,
    };
};

// IDCompositionTarget
const IDCompositionTarget = extern struct {
    lpVtbl: *const Vtbl,
    const Vtbl = extern struct {
        // IUnknown
        QueryInterface: *const fn (*IDCompositionTarget, *const c.GUID, *?*anyopaque) callconv(.c) HRESULT,
        AddRef: *const fn (*IDCompositionTarget) callconv(.c) c_ulong,
        Release: *const fn (*IDCompositionTarget) callconv(.c) c_ulong,
        // IDCompositionTarget
        SetRoot: *const fn (*IDCompositionTarget, ?*IDCompositionVisual) callconv(.c) HRESULT,
    };
};

// IDCompositionDevice
pub const IDCompositionDevice = extern struct {
    lpVtbl: *const Vtbl,
    const Vtbl = extern struct {
        // IUnknown
        QueryInterface: *const fn (*IDCompositionDevice, *const c.GUID, *?*anyopaque) callconv(.c) HRESULT,
        AddRef: *const fn (*IDCompositionDevice) callconv(.c) c_ulong,
        Release: *const fn (*IDCompositionDevice) callconv(.c) c_ulong,
        // IDCompositionDevice methods (in vtable order from dcomp.h)
        Commit: *const fn (*IDCompositionDevice) callconv(.c) HRESULT,
        WaitForCommitCompletion: *const anyopaque,
        GetFrameStatistics: *const anyopaque,
        CreateTargetForHwnd: *const fn (*IDCompositionDevice, c.HWND, c.BOOL, *?*IDCompositionTarget) callconv(.c) HRESULT,
        CreateVisual: *const fn (*IDCompositionDevice, *?*IDCompositionVisual) callconv(.c) HRESULT,
    };
};

extern "dcomp" fn DCompositionCreateDevice(
    dxgiDevice: ?*c.IDXGIDevice,
    iid: *const c.GUID,
    dcompositionDevice: *?*IDCompositionDevice,
) callconv(.c) HRESULT;

const IID_IDCompositionDevice = c.GUID{
    .Data1 = 0xC37EA93A,
    .Data2 = 0xE7AA,
    .Data3 = 0x450D,
    .Data4 = .{ 0xB1, 0x6F, 0x97, 0x46, 0xCB, 0x04, 0x07, 0xF3 },
};

fn blobRelease(b: ?*ID3DBlob) void {
    const p = b orelse return;
    const rel = p.lpVtbl.Release orelse return;
    _ = rel(p);
}

/// Does not return address 0: returns null if unavailable
fn blobPtr(b: ?*ID3DBlob) ?*const anyopaque {
    const p = b orelse return null;
    const get_ptr = p.lpVtbl.GetBufferPointer orelse return null;
    return get_ptr(p);
}

/// Returns 0 if unavailable (caller should reject)
fn blobSize(b: ?*ID3DBlob) usize {
    const p = b orelse return 0;
    const get_sz = p.lpVtbl.GetBufferSize orelse return 0;
    return @intCast(get_sz(p));
}

/// Say why glow is off. `prepareBloomShaders` is attempted once per renderer
/// and every one of its exits disables bloom for the rest of the process, so a
/// silent one leaves no way to tell a failed compile from a config that never
/// asked for glow. This goes through applog rather than dbgLog because the
/// builds users run are not Debug builds.
fn bloomUnavailable(comptime fmt: []const u8, args: anytype) void {
    if (!applog.isEnabled()) return;
    applog.appLog("[d3d] bloom unavailable, glow disabled: " ++ fmt ++ "\n", args);
}

fn dumpBlobAsText(prefix: []const u8, b: ?*ID3DBlob) void {
    const p = b orelse return;

    const get_ptr = p.lpVtbl.GetBufferPointer orelse return;
    const get_sz = p.lpVtbl.GetBufferSize orelse return;

    const ptr = get_ptr(p) orelse return;
    const sz: usize = @intCast(get_sz(p));

    const bytes = @as([*]const u8, @ptrCast(ptr))[0..sz];
    // Customize this to match your logging function
    if (applog.isEnabled()) applog.appLog("{s}{s}\n", .{ prefix, bytes });
}

/// Which GDI-rendered chrome strip a texture holds.
pub const Strip = enum { tabline, sidebar };

pub const StripComposite = enum {
    /// Premultiplied over the target.
    blend,
    /// Final premultiplied pixels written with blending off, as the editor
    /// card is.
    replace,
    /// Binary alpha: an opaque pixel is written as (colour * opacity,
    /// opacity) and a transparent one leaves the target, so a strip drawn
    /// over already translucent chrome neither compounds nor punches holes.
    keyed,
};

/// A B8G8R8A8 texture the tabline or sidebar strip is uploaded into. The two
/// had a copy each of this create/update code.
const StripTexture = struct {
    tex: ?*c.ID3D11Texture2D = null,
    srv: ?*c.ID3D11ShaderResourceView = null,
    width: u32 = 0,
    height: u32 = 0,
    /// The caller's signature of the content last uploaded; 0 = none. A new
    /// renderer starts at 0, so recovery re-renders the strip unasked.
    content_sig: u64 = 0,
    /// How the strip's pixels reach the target (tabbar.renderOffscreenToD3D).
    composite: StripComposite = .blend,

    fn release(self: *StripTexture) void {
        safeRelease(&self.srv);
        safeRelease(&self.tex);
        self.content_sig = 0;
    }

    fn update(self: *StripTexture, device: *c.ID3D11Device, ctx: *c.ID3D11DeviceContext, width: u32, height: u32, pixels: []const u8, tag: []const u8) !void {
        if (width == 0 or height == 0) return;

        if (self.tex != null and self.width == width and self.height == height) {
            const ctx_vtbl = ctx.*.lpVtbl;
            const update_subres = ctx_vtbl.*.UpdateSubresource orelse return error.NoUpdateSubresource;
            // Defensive unbind: the SRV may still be bound at PS slot 0 from a
            // draw earlier in the frame; UpdateSubresource on an active SRV is
            // an undefined-per-spec hazard (theoretical — see LOW-6).
            if (ctx_vtbl.*.PSSetShaderResources) |ps_set_srv| {
                var null_srvs: [1]?*c.ID3D11ShaderResourceView = .{null};
                ps_set_srv(ctx, 0, 1, @ptrCast(&null_srvs));
            }
            var box: c.D3D11_BOX = .{ .left = 0, .top = 0, .front = 0, .right = width, .bottom = height, .back = 1 };
            update_subres(ctx, @ptrCast(self.tex), 0, &box, pixels.ptr, width * 4, 0);
            return;
        }

        // A new size. The old resources are released only once both creates
        // have succeeded (publish-after-create, as the vertex buffers do):
        // releasing first left the strip blank for every frame after a
        // transient allocation failure (the post-TDR window in particular).
        var tex_desc: c.D3D11_TEXTURE2D_DESC = std.mem.zeroes(c.D3D11_TEXTURE2D_DESC);
        tex_desc.Width = width;
        tex_desc.Height = height;
        tex_desc.MipLevels = 1;
        tex_desc.ArraySize = 1;
        tex_desc.Format = c.DXGI_FORMAT_B8G8R8A8_UNORM;
        tex_desc.SampleDesc.Count = 1;
        tex_desc.Usage = c.D3D11_USAGE_DEFAULT;
        tex_desc.BindFlags = c.D3D11_BIND_SHADER_RESOURCE;

        const vtbl = device.*.lpVtbl;
        const create_tex = vtbl.*.CreateTexture2D orelse return error.NoCreateTexture2D;
        var init_data: c.D3D11_SUBRESOURCE_DATA = std.mem.zeroes(c.D3D11_SUBRESOURCE_DATA);
        init_data.pSysMem = pixels.ptr;
        init_data.SysMemPitch = width * 4;

        var tex: ?*c.ID3D11Texture2D = null;
        var hr = create_tex(device, &tex_desc, &init_data, &tex);
        if (c.FAILED(hr) or tex == null) {
            if (applog.isEnabled()) applog.appLog("[d3d] {s} strip: CreateTexture2D failed hr=0x{x}\n", .{ tag, @as(u32, @bitCast(hr)) });
            return error.CreateTexture2DFailed;
        }

        var srv_desc: c.D3D11_SHADER_RESOURCE_VIEW_DESC = std.mem.zeroes(c.D3D11_SHADER_RESOURCE_VIEW_DESC);
        srv_desc.Format = c.DXGI_FORMAT_B8G8R8A8_UNORM;
        srv_desc.ViewDimension = c.D3D11_SRV_DIMENSION_TEXTURE2D;
        srv_desc.unnamed_0.Texture2D.MostDetailedMip = 0;
        srv_desc.unnamed_0.Texture2D.MipLevels = 1;
        const create_srv = vtbl.*.CreateShaderResourceView orelse {
            safeRelease(&tex);
            return error.NoCreateSRV;
        };
        var srv: ?*c.ID3D11ShaderResourceView = null;
        hr = create_srv(device, @ptrCast(tex), &srv_desc, &srv);
        if (c.FAILED(hr) or srv == null) {
            if (applog.isEnabled()) applog.appLog("[d3d] {s} strip: CreateShaderResourceView failed hr=0x{x}\n", .{ tag, @as(u32, @bitCast(hr)) });
            safeRelease(&tex);
            return error.CreateSRVFailed;
        }

        self.release();
        self.tex = tex;
        self.srv = srv;
        self.width = width;
        self.height = height;
        if (applog.isEnabled()) applog.appLog("[d3d] {s} strip: created texture {d}x{d}\n", .{ tag, width, height });
    }
};

/// One compiled shader chain: the [shaders] chain (empty name, generation 0)
/// or a chain defined from Neovim. Owns its pipelines; installPipelines
/// copies them (sharing the COM references), so a switch compiles nothing.
pub const CompiledChain = struct {
    name: []u8 = &.{},
    generation: u32 = 0,
    pipelines: std.ArrayListUnmanaged(CustomShaderPipeline) = .empty,
    needs_animation: bool = false,
    uses_edit_inputs: bool = false,
    uses_cell_text: bool = false,
    uses_prev_frame: bool = false,
    uses_below_floats: bool = false,
    owns_cursor: bool = false,

    fn append(self: *CompiledChain, alloc: std.mem.Allocator, p: CustomShaderPipeline) error{OutOfMemory}!void {
        try self.pipelines.append(alloc, p);
        self.needs_animation = self.needs_animation or p.needs_animation;
        self.uses_edit_inputs = self.uses_edit_inputs or p.uses_edit_inputs;
        self.uses_cell_text = self.uses_cell_text or p.uses_cell_text;
        self.uses_prev_frame = self.uses_prev_frame or p.uses_prev_frame;
        self.uses_below_floats = self.uses_below_floats or p.uses_below_floats;
        self.owns_cursor = self.owns_cursor or p.owns_cursor;
    }

    fn deinit(self: *CompiledChain, alloc: std.mem.Allocator) void {
        for (self.pipelines.items) |*p| p.deinit();
        self.pipelines.deinit(alloc);
        alloc.free(self.name);
        self.* = .{};
    }
};

/// The surface's ground as the frame holds it: `rgb` (0xRRGGBB) at
/// `opacity`, premultiplied; black before the default colours are known
/// (0xFFFFFFFF). What a frame is cleared to, and a window chain's
/// iBelowFloats where nothing lies under the window.
fn premultipliedBg(rgb: u32, opacity: f32) [4]f32 {
    if (rgb == 0xFFFFFFFF) return .{ 0, 0, 0, opacity };
    return .{
        (@as(f32, @floatFromInt((rgb >> 16) & 0xFF)) / 255.0) * opacity,
        (@as(f32, @floatFromInt((rgb >> 8) & 0xFF)) / 255.0) * opacity,
        (@as(f32, @floatFromInt(rgb & 0xFF)) / 255.0) * opacity,
        opacity,
    };
}

pub const WindowChainWant = core.frontend_rules.WindowChainWant;
pub const WindowChainKind = core.frontend_rules.WindowChainKind;
pub const max_window_chains = 16;

comptime {
    // One state per window the core can assign a chain to.
    std.debug.assert(max_window_chains == core.SHADER_WINDOW_CHAINS_MAX);
}

/// One window of the surface that draws through a shader chain of its own:
/// the textures the chain runs between and the chain it runs (macOS
/// SurfaceWindowChainState). Every texture is exactly `w` x `h`, the
/// window's draw size, so the chain samples with a UV scale of 1. UI thread.
pub const WindowChain = struct {
    grid_id: i64 = 0,
    w: u32 = 0,
    h: u32 = 0,
    /// Index into named_chains as of the last reconcile. named_chains can be
    /// rebuilt between a reconcile and a run, so the index alone proves
    /// nothing: every use goes through windowChainOf, which takes the entry
    /// only while it still names `name()` at `generation`. A stale index is
    /// therefore a chain that does not run, never another chain's shaders.
    chain_index: ?usize = null,
    name_buf: [core.SHADER_NAME_MAX + 1]u8 = @splat(0),
    name_len: usize = 0,
    generation: u32 = 0,
    format: c.DXGI_FORMAT = 0,
    /// The window is a win_float_pos float: its chain's iBelowFloats is the
    /// frame under it.
    is_float: bool = false,
    /// The layer lets the frame under it show (blended cells): its input
    /// is drawn over nothing and its result laid over the frame under it.
    translucent: bool = false,
    /// The layer alone, over the surface's clear colour (over nothing
    /// while `translucent`).
    input: Tex2D = .{},
    /// The chain's last pass, unless the chain reads iPrevFrame.
    output: Tex2D = .{},
    /// Held while the chain has a second pass.
    pong: [2]Tex2D = .{ .{}, .{} },
    /// iPrevFrame, held while the chain reads it: the last pass writes
    /// [feedback_index], which is pasted and then becomes the next frame's
    /// read slot.
    feedback: [2]Tex2D = .{ .{}, .{} },
    feedback_index: u1 = 0,
    feedback_primed: bool = false,
    /// iCurrentCursor / iPreviousCursor in this window's pixels
    /// (core.windowCursorStep).
    cursor: core.zonvie_window_cursor = .{},
    /// iCellAge (this grid's store) and iRowOffset (this window's own
    /// cells, origin zero), `cell_cols` x `cell_rows`; held while the chain
    /// reads the edit inputs.
    cell_cols: u32 = 0,
    cell_rows: u32 = 0,
    cell_age: Tex2D = .{},
    cell_age_cache: core.cell_age_store.SyncCache = .{},
    /// cell_age holds no upload yet.
    cell_age_fresh: bool = false,
    /// The store's mirror as snapshotCellInputs copied it, `cell_cols` x
    /// `cell_rows`; valid once `cell_age_snapped`, owed to the texture
    /// while `cell_age_snap_dirty`.
    cell_age_snap: []f32 = &.{},
    cell_age_snapped: bool = false,
    cell_age_snap_dirty: bool = false,
    row_offset: Tex2D = .{},
    row_offsets_px: []f32 = &.{},
    row_offsets_dirty: bool = false,
    /// The frame under the window: held while the window is translucent
    /// (the paste lays the result over it) or a float whose chain reads
    /// iBelowFloats (a split's is the background texel).
    below: Tex2D = .{},
    /// What this frame's run wrote (`output` or the feedback slot): what
    /// the paste reads. Null until the first run at this size.
    result: ?*c.ID3D11Texture2D = null,
    result_srv: ?*c.ID3D11ShaderResourceView = null,
    /// How far this state is in the window stage being drawn. The stage
    /// resets it to `.idle` when it starts and moves it one way only:
    /// idle -> under (only a state that holds `below`) -> input -> ran ->
    /// pasted. Each stage function asserts the step it must follow.
    step: Step = .idle,

    pub const Step = enum(u8) { idle, under, input, ran, pasted };

    pub fn name(self: *const WindowChain) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    fn releaseSized(self: *WindowChain) void {
        self.input.release();
        self.below.release();
        self.output.release();
        for (&self.pong) |*t| t.release();
        for (&self.feedback) |*t| t.release();
        self.feedback_index = 0;
        self.feedback_primed = false;
        self.result = null;
        self.result_srv = null;
    }

    fn releaseCells(self: *WindowChain, alloc: std.mem.Allocator) void {
        self.cell_age.release();
        self.row_offset.release();
        alloc.free(self.row_offsets_px);
        self.row_offsets_px = &.{};
        alloc.free(self.cell_age_snap);
        self.cell_age_snap = &.{};
        self.cell_age_snapped = false;
        self.cell_age_snap_dirty = false;
        self.cell_cols = 0;
        self.cell_rows = 0;
        self.cell_age_cache = .{};
        self.cell_age_fresh = false;
    }

    fn release(self: *WindowChain, alloc: std.mem.Allocator) void {
        self.releaseSized();
        self.releaseCells(alloc);
    }
};

/// What a window chain's run needs from the frame (macOS
/// SurfaceWindowChainState.run's arguments).
pub const WindowChainFrame = struct {
    /// The layer's cell and rows (its own font's when it has one).
    cell_w_px: f32,
    cell_h_px: f32,
    rows: u32,
    /// The surface's layer rects (app.shaderLayerRects) and its root rows,
    /// for zonvie_shader_fill_window_layer's band row.
    layer_rects: []const core.zonvie_shader_layer,
    root_rows: u32,
};

/// The most layers and steps the window stage plans on the stack. A surface
/// past either presents without its window chains that frame.
pub const window_stage_max_layers = core.frontend_rules.window_stage_layers_max;
const window_stage_max_steps = core.frontend_rules.window_stage_steps_max;

/// What the host says about a layer whose chain is about to run.
pub const WindowChainRun = struct {
    frame: WindowChainFrame,
    /// iRowOffset: rows [region[0], region[1]) were drawn `offset_px` down.
    /// Null leaves the state's offsets as they are.
    row_offsets: ?struct { region: [2]u32, offset_px: f32 } = null,
};

/// One drawing pass the window stage asks of the surface that owns the rows.
/// `layer` and `over` index WindowStageInput.layers. The stage has bound the
/// target, its viewport and (where it says so) cleared it; the host draws
/// with the row pipeline and may change the scissor, the layer transform and
/// the viewport, nothing else.
pub const WindowStageDraw = union(enum) {
    /// The layer whole at its frame position, inside `clip` (target px);
    /// the content viewport is bound. With `cursor`, the cursor over it in
    /// the same clip, when it is shown this frame.
    redraw: struct { layer: usize, clip: c.D3D11_RECT, cursor: bool },
    /// The layer alone with its corner at the origin of its `w` x `h`
    /// input, bound whole and cleared. With `cursor`, the cursor in it, when
    /// it is shown this frame.
    input: struct { layer: usize, w: u32, h: u32, cursor: bool },
    /// The surface's root rows, no cursor, into the under-frame of `over`:
    /// the content viewport moved so `over`'s corner is the texture's.
    under_root: struct { over: usize },
    /// The layer whole into the under-frame of `over`, same viewport;
    /// inside `clip` (texture px) when there is one.
    under_layer: struct { layer: usize, over: usize, clip: ?c.D3D11_RECT },
};

/// The surface side of the window stage (macOS WindowChainStageHost): the
/// renderer decides what is drawn where and in which order, the host draws
/// its own rows. Both callbacks run inside drawWindowStage, on its thread.
pub const WindowStageHost = struct {
    ctx: *anyopaque,
    /// False when something could not be drawn: the stage goes on, and the
    /// frame then presents without window chains.
    draw: *const fn (ctx: *anyopaque, op: WindowStageDraw) bool,
    run: *const fn (ctx: *anyopaque, layer: usize) WindowChainRun,
};

/// A row frame as the window stage sees it.
pub const WindowStageInput = struct {
    /// Every layer of the surface that is a window, bottom to top, in
    /// surface px. The stage sets `chained` from its own states.
    layers: []core.zonvie_window_chain_layer,
    /// Per layer: the whole-surface below-floats target holds it (it is not
    /// a float; message rows are not).
    in_below_floats: []const bool,
    /// The layer the cursor is on, when it is on one of `layers`.
    cursor_layer: ?usize,
    /// The row frame's content viewport.
    vp_x: u32,
    vp_y: u32,
    vp_w: u32,
    vp_h: u32,
    /// The extent the layer transform maps, which the stage restores.
    content_w: f32,
    content_h: f32,
};

/// The selection custom_shader_pipelines was last installed from.
const AppliedChain = struct {
    kind: enum { none, default, named },
    name_buf: [core.SHADER_NAME_MAX + 1]u8 = undefined,
    name_len: usize = 0,
    generation: u32 = 0,

    fn name(self: *const AppliedChain) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

/// A compile failure's message, for zonvie_core_shader_chain_result.
/// Truncated to the buffer; no allocation.
const ShaderErrorText = struct {
    buf: [512]u8 = undefined,
    len: usize = 0,

    fn set(self: *ShaderErrorText, comptime fmt: []const u8, args: anytype) void {
        const out = std.fmt.bufPrint(&self.buf, fmt, args) catch self.buf[0..];
        self.len = out.len;
    }

    fn text(self: *const ShaderErrorText) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const Renderer = struct {
    alloc: std.mem.Allocator,
    hwnd: c.HWND,

    // Mutex to protect D3D11 device context access (context is single-threaded)
    ctx_mu: std.Io.Mutex = .init,
    /// Debug-only: the thread holding ctx_mu (0 when unlocked).
    ctx_owner_tid: CtxOwnerTid = if (std.debug.runtime_safety) .init(0) else {},

    // D3D11 core
    device: ?*c.ID3D11Device = null,
    ctx: ?*c.ID3D11DeviceContext = null,
    swapchain: ?*c.IDXGISwapChain = null,
    swapchain1: ?*c.IDXGISwapChain1 = null,
    swapchain3: ?*c.IDXGISwapChain3 = null,
    swapchain_buf_count: u32 = 1,
    swapchain_buf_index: u32 = 0,

    // Swapchain backbuffer RTV
    bb_tex: ?*c.ID3D11Texture2D = null,
    bb_rtv: ?*c.ID3D11RenderTargetView = null,
    bb_texs: [MaxSwapchainBuffers]?*c.ID3D11Texture2D = .{ null, null, null, null },
    bb_rtvs: [MaxSwapchainBuffers]?*c.ID3D11RenderTargetView = .{ null, null, null, null },
    // Damage not yet copied from persistent back_tex into each rotating
    // swapchain buffer. Fixed storage avoids per-present allocation.
    bb_damage: BackDamage = .{},

    // Persistent back buffer (like macOS backBuffer)
    back_tex: ?*c.ID3D11Texture2D = null,
    back_rtv: ?*c.ID3D11RenderTargetView = null,
    /// back_tex's allocated extent. Grow-only and at least `width`x`height`;
    /// only the top-left logical `width`x`height` region holds frame content,
    /// so a live-resize drag does not recreate it on every size change.
    back_cap_w_px: u32 = 0,
    back_cap_h_px: u32 = 0,

    // Staging texture for back_tex scroll (back_tex's capacity and format,
    // lazily created, released only when back_tex is reallocated)
    scroll_staging_tex: ?*c.ID3D11Texture2D = null,

    // Clean pixels covered by an alpha-blended scrollbar in back_tex, one
    // slot per bar (indexed by ScrollbarAxis): the vertical bar's track and
    // the horizontal bar's are separate rectangles, saved and restored on
    // their own. Each is a narrow, persistent GPU texture (the track's size),
    // created only when its bar is first shown or its geometry changes.
    // Restoring it before the next overlay avoids alpha accumulation without
    // clearing and regenerating every terminal row on each fade tick.
    scrollbar_underlays: [2]ScrollbarUnderlay = .{ .{}, .{} },

    // Cached VB for drawing bg-fill quads on empty rows (6 verts, lazily created).
    clear_row_vb: ?*c.ID3D11Buffer = null,
    clear_row_vb_bg: u32 = 0xFFFFFFFF,

    // Pipeline
    vs: ?*c.ID3D11VertexShader = null,
    ps: ?*c.ID3D11PixelShader = null,
    il: ?*c.ID3D11InputLayout = null,
    sampler: ?*c.ID3D11SamplerState = null,
    blend: ?*c.ID3D11BlendState = null,
    rs: ?*c.ID3D11RasterizerState = null,

    // Dynamic vertex buffer
    vb: ?*c.ID3D11Buffer = null,
    vb_bytes: usize = 0,

    // Atlas texture (R8G8B8A8_UNORM)
    atlas_tex: ?*c.ID3D11Texture2D = null,
    atlas_srv: ?*c.ID3D11ShaderResourceView = null,
    atlas_w: u32 = 2048,
    atlas_h: u32 = 2048,

    // D3D feature level (captured at device creation)
    feature_level: u32 = 0,

    // Tabline and sidebar strips, rendered from GDI bitmaps.
    tabline_strip: StripTexture = .{},
    sidebar_strip: StripTexture = .{},

    // Post-process bloom (neon glow, Dual Kawase)
    glow_extract_tex: ?*c.ID3D11Texture2D = null,
    glow_extract_rtv: ?*c.ID3D11RenderTargetView = null,
    glow_extract_srv: ?*c.ID3D11ShaderResourceView = null,
    glow_mip_tex: [3]?*c.ID3D11Texture2D = .{ null, null, null },
    glow_mip_rtv: [3]?*c.ID3D11RenderTargetView = .{ null, null, null },
    glow_mip_srv: [3]?*c.ID3D11ShaderResourceView = .{ null, null, null },
    /// Surface extent the glow textures were planned for: grow-only and at
    /// least `width`x`height`. Each texture is `glow_chain.plan` of this
    /// capacity; the passes run on `plan` of the logical size and sample
    /// through GlowParams' UV scale/clamp.
    glow_cap_w_px: u32 = 0,
    glow_cap_h_px: u32 = 0,
    vs_fullscreen: ?*c.ID3D11VertexShader = null,
    /// Vertex shader paired with the user's custom post-process PS. The
    /// output struct field name is `vUV` so it matches the PS input name
    /// that SPIRV-Cross generates for `layout(location=0) in vec2 vUV`.
    vs_custom_post: ?*c.ID3D11VertexShader = null,
    /// A translucent window chain's paste: the result's colour with the
    /// input's alpha. Compiled when the first such window gets a state.
    ps_window_paste: ?*c.ID3D11PixelShader = null,
    ps_glow_extract: ?*c.ID3D11PixelShader = null,
    /// One-shot latch for the per-frame bloom gates, which would otherwise
    /// repeat their reason every frame.
    bloom_skip_logged: bool = false,
    /// `vim.g.zonvie_glow.radius` as a tap-offset multiplier. Set from the
    /// core each paint; 1.0 is the default radius, so a config that never sets
    /// one keeps the spread the chain had before radius was wired up.
    glow_radius_scale: f32 = 1.0,
    /// Attenuates extracted glow by a layer's background coverage, so a glyph
    /// behind an opaque layer does not bloom through it.
    ps_glow_occlude: ?*c.ID3D11PixelShader = null,
    occlude_blend: ?*c.ID3D11BlendState = null,
    /// (BLEND_FACTOR, INV_SRC_ALPHA) for StripComposite.keyed.
    keyed_blend: ?*c.ID3D11BlendState = null,
    ps_kawase_down: ?*c.ID3D11PixelShader = null,
    ps_kawase_up: ?*c.ID3D11PixelShader = null,
    ps_glow_composite: ?*c.ID3D11PixelShader = null,
    bloom_prepare_attempted: bool = false,
    additive_blend: ?*c.ID3D11BlendState = null,
    bilinear_sampler: ?*c.ID3D11SamplerState = null,
    glow_cb: ?*c.ID3D11Buffer = null,
    /// Vertex-stage b0: maps a layer's vertex space to clip space. See
    /// LayerTransform in windows/shaders/main.hlsl.
    layer_cb: ?*c.ID3D11Buffer = null,
    /// Last value written to layer_cb, so redundant updates are skipped.
    layer_cb_value: [12]f32 = .{ 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
    /// Folded into every layer transform: window separators within this
    /// many px of the layer top fade in. Set by the paint, UI thread.
    separator_fade_px: f32 = 0,
    /// The next present waits for vblank. A smooth-scroll frame asks for it,
    /// so the paint loop that drives the ease runs at the display rate
    /// instead of spinning; every other present stays unthrottled.
    vsync_next_present: bool = false,
    /// Flags the swapchain was created with; ResizeBuffers must repeat them.
    swapchain_flags: c.UINT = 0,
    /// The swapchain's frame-latency waitable object, owned. Null when the
    /// swapchain does not offer one; presents then go unpaced.
    frame_latency_waitable: c.HANDLE = null,
    /// The wait that pays for the next present has already been done.
    frame_latency_taken: bool = false,
    layer_cb_valid: bool = false,

    // User-supplied custom post-process shaders (Phase 2 macOS parity).
    // Loaded from config `[shaders].paths` after renderer init. Empty when
    // `shaders.enabled = false` or no paths configured.
    // The ACTIVE chain: what drawCustomShaderPass runs. It holds its own
    // copies (COM references shared) of one of the compiled chains below and
    // is replaced whole by installPipelines, never edited in place.
    custom_shader_pipelines: std.ArrayListUnmanaged(CustomShaderPipeline) = .empty,
    /// The readable [shaders] sources joined in load order, for
    /// zonvie_core_set_shader_hl_groups. Filled by loadCustomShaderPipelines.
    shader_hl_groups_source: std.ArrayListUnmanaged(u8) = .empty,
    /// Every chain a switch can install without compiling: the [shaders]
    /// chain and the chains defined from Neovim. The main renderer keeps
    /// them; an external one only when it could not adopt the main one's.
    /// UI thread only.
    default_chain: CompiledChain = .{},
    named_chains: std.ArrayListUnmanaged(CompiledChain) = .empty,
    /// The selection custom_shader_pipelines was last set from; null until
    /// the first apply after a load.
    applied_chain: ?AppliedChain = null,
    // Scratch copy of back_tex used as the pixel-shader input when running
    // the custom shader pass (reading and writing the same texture is
    // undefined in D3D11). Lazily sized and recreated on resize.
    custom_shader_scratch_tex: ?*c.ID3D11Texture2D = null,
    custom_shader_scratch_srv: ?*c.ID3D11ShaderResourceView = null,
    custom_shader_scratch_w: u32 = 0,
    custom_shader_scratch_h: u32 = 0,
    // Ping-pong render targets for multi-pass shader chains. Only
    // allocated when paths.len > 1. Each pass reads its input from
    // (scratch | pong_a | pong_b) and writes to the next pong or the
    // swapchain backbuffer on the final pass.
    custom_shader_pong_tex: [2]?*c.ID3D11Texture2D = .{ null, null },
    custom_shader_pong_srv: [2]?*c.ID3D11ShaderResourceView = .{ null, null },
    custom_shader_pong_rtv: [2]?*c.ID3D11RenderTargetView = .{ null, null },
    custom_shader_pong_w: u32 = 0,
    custom_shader_pong_h: u32 = 0,
    // Shadertoy uniform block (160 bytes, std140). Bound to register(b1)
    // in the SPIRV-Cross-emitted HLSL. Dynamic usage so UpdateSubresource
    // or Map/Unmap can refresh it each frame; single buffer is fine for
    // 160 bytes since the driver pipelines the CB write.
    custom_shader_uniforms_cb: ?*c.ID3D11Buffer = null,
    custom_shader_frame_index: i32 = 0,
    custom_shader_start_qpc: i64 = 0,
    custom_shader_last_qpc: i64 = 0,
    custom_shader_ema_frame_rate: f32 = 60.0,
    /// Ghostty 1.1+ cursor uniforms. iTimeCursorChange is in seconds
    /// relative to custom_shader_start_qpc. Updated via setCursorShaderState.
    shader_cursor_current: [4]f32 = .{ 0, 0, 0, 0 },
    shader_cursor_previous: [4]f32 = .{ 0, 0, 0, 0 },
    shader_cursor_current_color: [4]f32 = .{ 0, 0, 0, 0 },
    shader_cursor_previous_color: [4]f32 = .{ 0, 0, 0, 0 },
    shader_cursor_change_time: f32 = 0,

    // --- Zonvie edit-effect shader inputs (iPrevFrame / iCellAge) ---
    //
    // Allocated only when a loaded shader references them, so a shader-less
    // or plain-shader configuration costs exactly what it did before.
    shader_wants_edit_inputs: bool = false,
    shader_wants_cell_text: bool = false,
    shader_wants_prev_frame: bool = false,
    /// A loaded shader reads iBelowFloats: the row frame also draws the
    /// surface without its win_float_pos floats into `below_floats`
    /// (beginBelowFloats), bound at t6. Logical size, like the scratch copy
    /// iChannel0 reads; created on first need or resize and kept.
    shader_wants_below_floats: bool = false,
    below_floats: Tex2D = .{},
    below_floats_w: u32 = 0,
    below_floats_h: u32 = 0,
    /// The last row frame finished `below_floats` at the current size; the
    /// chain binds it only then (an animation-only frame reuses it).
    below_floats_valid: bool = false,
    /// Rows whose own buffer is not current are uploaded here, so the pass
    /// never touches the row buffers or their budget. Grow-only.
    below_floats_vb: ?*c.ID3D11Buffer = null,
    below_floats_vb_bytes: usize = 0,
    /// The scissor beginBelowFloats found, restored by endBelowFloats.
    below_floats_saved_sc: c.D3D11_RECT = std.mem.zeroes(c.D3D11_RECT),
    below_floats_saved_sc_n: c.UINT = 0,
    /// Cell metrics, blink state and grid origin mirrored from the app by the
    /// UI thread before each shaded draw, for iCellSize, iCursorVisible,
    /// iGridOrigin and the cell-age grid. `cell_h_px` is the grid row
    /// height, 'linespace' included, so cell lookups track the drawn rows.
    cell_w_px: u32 = 0,
    cell_h_px: u32 = 0,
    /// The cell of the grid iCurrentCursor is on, when that grid has its own
    /// font; 0 = `cell_w_px`/`cell_h_px`. Bar/block is classified against it.
    shader_cursor_cell_px: [2]u32 = .{ 0, 0 },
    cursor_blink_on: bool = true,
    /// Top-left of the grid in backbuffer px; iCurrentCursor shares the space.
    shader_grid_origin: [2]f32 = .{ 0, 0 },
    /// Source of the Ghostty colour uniforms (zonvie_shader_fill_colors,
    /// seqlocked: no app lock needed). Mirrored with the fields above.
    shader_core: ?*const core.zonvie_core = null,
    /// iRootRows and iLayers (core.fillLayers), set by the paint driver
    /// from the layers it pinned (app.fillShaderLayers).
    shader_root_rows: i32 = 0,
    shader_layer_count: i32 = 0,
    shader_layers: [core.SHADER_LAYERS_MAX * 3][4]f32 = @splat(@splat(0)),
    shader_owns_cursor: bool = false,
    /// Feedback pair: the LAST pass writes here instead of the backbuffer so
    /// the NEXT frame can sample it as iPrevFrame; a copy then moves it to
    /// the backbuffer.
    feedback_tex: [2]?*c.ID3D11Texture2D = .{ null, null },
    feedback_srv: [2]?*c.ID3D11ShaderResourceView = .{ null, null },
    feedback_rtv: [2]?*c.ID3D11RenderTargetView = .{ null, null },
    feedback_w: u32 = 0,
    feedback_h: u32 = 0,
    feedback_index: usize = 0,
    feedback_primed: bool = false,
    /// The app's shared cell-age stores and the stamp grid this renderer's
    /// texture holds: 1 for the main window, otherwise the external
    /// window's grid id. The draw runs without the lock a flush commits
    /// under, so it does not read a store: snapshotCellInputs copies each
    /// mirror in the locked section that pins the paint's rows, and the
    /// draw uploads the copy. The one exception is the frame that makes a
    /// window chain's state (runWindowChain), where the store's lock is
    /// taken INSIDE ctx_mu.
    cell_age: ?*core.cell_age_store.Stores = null,
    cell_age_grid: i64 = 1,
    cell_age_cache: core.cell_age_store.SyncCache = .{},
    /// The surface's cell-age mirror as of the snapshot, `cell_age_snap_cols`
    /// x `cell_age_snap_rows` (0 = none); owed to the texture while dirty.
    cell_age_snap: std.ArrayListUnmanaged(f32) = .empty,
    cell_age_snap_cols: u32 = 0,
    cell_age_snap_rows: u32 = 0,
    cell_age_snap_dirty: bool = false,
    cell_age_tex: ?*c.ID3D11Texture2D = null,
    cell_age_srv: ?*c.ID3D11ShaderResourceView = null,
    cell_age_tex_cols: u32 = 0,
    cell_age_tex_rows: u32 = 0,
    /// The app's shared cell-text stores, keyed like the cell-age ones. The
    /// texture's size follows the rows delivered, not the surface.
    cell_text: ?*core.cell_text_store.Stores = null,
    cell_text_cache: core.cell_text_store.SyncCache = .{},
    /// The cell-text mirror as of the snapshot, like `cell_age_snap`.
    cell_text_snap: std.ArrayListUnmanaged(u32) = .empty,
    cell_text_snap_cols: u32 = 0,
    cell_text_snap_rows: u32 = 0,
    cell_text_snap_dirty: bool = false,
    cell_text_tex: ?*c.ID3D11Texture2D = null,
    cell_text_srv: ?*c.ID3D11ShaderResourceView = null,
    cell_text_tex_cols: u32 = 0,
    cell_text_tex_rows: u32 = 0,
    /// iRowOffset: per surface cell, how many pixels down that cell's
    /// content is drawn this frame (a smooth scroll in progress). The app
    /// fills it with each frame's eases; the shader pass uploads it when it
    /// changed.
    row_offsets_px: std.ArrayListUnmanaged(f32) = .empty,
    row_offset_cols: u32 = 0,
    row_offset_rows: u32 = 0,
    row_offsets_dirty: bool = false,
    row_offset_tex: ?*c.ID3D11Texture2D = null,
    row_offset_srv: ?*c.ID3D11ShaderResourceView = null,
    row_offset_tex_cols: u32 = 0,
    row_offset_tex_rows: u32 = 0,
    /// True when any loaded custom shader references a time-varying
    /// Shadertoy uniform. The main loop reads this to decide whether to
    /// arm a ~60Hz WM_TIMER for continuous redraw; without it shaders
    /// that depend on iTime would only advance on Neovim flushes.
    any_custom_shader_needs_animation: bool = false,

    // --- Window shader chains (zonvie.shader.use(name, { win })) ---
    //
    // UI thread only; no core-thread reader. A renderer with
    // window_chain_count == 0 holds none of these textures and runs no
    // window stage. Every texture here is made by reconcileWindowChains.
    window_chains: [max_window_chains]WindowChain = [_]WindowChain{.{}} ** max_window_chains,
    window_chain_count: usize = 0,
    /// The frame with the window results pasted in: what the whole-surface
    /// chain and the present read while window_chain_count != 0 (back_tex
    /// keeps the retained rows only). Logical size.
    window_composite: Tex2D = .{},
    window_composite_w: u32 = 0,
    window_composite_h: u32 = 0,
    /// This row frame's window stage finished the copy; cleared by drawEx.
    window_composite_valid: bool = false,
    /// iBelowFloats of a window chain on a window that is not a float: one
    /// texel of the default background (bg * opacity, opacity). Held while a
    /// state's chain reads iBelowFloats.
    window_chain_bg: Tex2D = .{},
    window_chain_bg_rgba: [4]f32 = .{ -1, -1, -1, -1 },
    /// A window chain of this surface animates (the main loop's tick then
    /// paints whole row frames; see updateShaderAnimTimer).
    window_chains_need_animation: bool = false,
    /// The surface's uniform block of this row frame, made once by the
    /// window stage and reused by the whole-surface chain.
    window_frame_uniforms: core.zonvie_shader_uniforms = .{},
    window_frame_uniforms_pending: bool = false,
    /// Between beginWindowComposite and endWindowComposite. The states and
    /// named_chains must not change while it is set.
    window_stage_open: bool = false,
    /// frontend_rules.windowChainLimitNote's state for this surface.
    window_chain_limit_logged: u32 = 0,

    // Sizing
    width: u32 = 1,
    height: u32 = 1,
    has_presented_once: bool = false,
    needs_resize_retry: bool = false, // set true pessimistically before every
    // ResizeBuffers attempt; cleared ONLY after
    // createBackTargets() succeeds. Forces the
    // next resize() call to retry the full
    // ResizeBuffers+createBackTargets sequence
    // even if the requested size matches
    // self.width/self.height (i.e. even when a
    // prior attempt already committed the new
    // size before failing partway through).
    device_lost: bool = false, // set true when Present/ResizeBuffers/Present1
    // returns a device-lost HRESULT. Gates drawing exactly
    // like needs_resize_retry until a full re-init happens.

    /// Screen-space override for the custom shader uniforms. When
    /// non-zero, `updateCustomShaderUniforms` uses these instead of
    /// treating this HWND as its own screen. External windows set these
    /// to the main window's drawable size + the external HWND's
    /// top-left / size in main-window coordinates, so Shadertoy-style
    /// effects (starfield, glow) line up with the main window's
    /// universe instead of being re-centered per HWND.
    shader_screen_w: u32 = 0,
    shader_screen_h: u32 = 0,
    shader_window_offset_x: f32 = 0,
    shader_window_offset_y: f32 = 0,
    /// External windows: the cursor rect this window last forwarded into the
    /// main renderer, so a move of either window re-anchors it there.
    shader_cursor_forwarded: ?[4]f32 = null,

    infoq: ?*c.ID3D11InfoQueue = null,
    dbg: ?*c.ID3D11Debug = null,

    // Background transparency (0.0-1.0, 1.0 = opaque)
    opacity: f32 = 1.0,

    // Mirrors config [window] blur for this renderer's surface. Under blur
    // the core emits every default-background run at alpha 0.5 whatever the
    // opacity (src/core/flush.zig), and on a main surface with layers it
    // drops that run entirely (skip_default_bg), so the row draw has to
    // overwrite each band itself even at opacity 1.0.
    // Set from init's `blur` parameter, not assigned afterwards: a surface
    // that forgot the assignment rendered the alpha-0.5 rows over its own
    // previous frame and ghosted, and nothing failed to build.
    blur_enabled: bool = false,

    // Neovim default background color (0x00RRGGBB), used for the
    // ClearRenderTargetView color. Without this, the bottom/right
    // remainder strip below/right of the cell-aligned NDC viewport
    // shows the hardcoded clear color (historically black) which is
    // visible whenever client_px is not an exact multiple of cell_px.
    // 0xFFFFFFFF means "not yet set" — fall back to black to match
    // pre-existing behavior until onDefaultColorsSet fires.
    // Atomic: written by RPC thread (onDefaultColorsSet), read by draw thread.
    default_bg_rgb: std.atomic.Value(u32) = std.atomic.Value(u32).init(0xFFFFFFFF),

    // DirectComposition for transparency
    dcomp_device: ?*IDCompositionDevice = null,
    dcomp_target: ?*IDCompositionTarget = null,
    dcomp_visual: ?*IDCompositionVisual = null,

    /// Create a D3D11 device without a swap chain. Returns the device and context.
    /// Called early (e.g. WM_CREATE) so the device is available for D2D context creation.
    pub fn createDeviceOnly() !struct { device: *c.ID3D11Device, ctx: *c.ID3D11DeviceContext } {
        var dev: ?*c.ID3D11Device = null;
        var ctx: ?*c.ID3D11DeviceContext = null;
        errdefer safeRelease(&dev);
        errdefer safeRelease(&ctx);
        var fl: u32 = 0;

        var flags: c.UINT = c.D3D11_CREATE_DEVICE_BGRA_SUPPORT; // Required for D2D interop
        const is_debug = (@import("builtin").mode == .Debug);
        if (is_debug) flags |= c.D3D11_CREATE_DEVICE_DEBUG;

        var hr: c.HRESULT = c.D3D11CreateDevice(
            null,
            c.D3D_DRIVER_TYPE_HARDWARE,
            null,
            flags,
            null,
            0,
            c.D3D11_SDK_VERSION,
            @ptrCast(&dev),
            @ptrCast(&fl),
            @ptrCast(&ctx),
        );

        if ((hr != 0 or dev == null or ctx == null) and is_debug) {
            safeRelease(&dev);
            safeRelease(&ctx);
            flags &= ~@as(c.UINT, c.D3D11_CREATE_DEVICE_DEBUG);
            hr = c.D3D11CreateDevice(
                null,
                c.D3D_DRIVER_TYPE_HARDWARE,
                null,
                flags,
                null,
                0,
                c.D3D11_SDK_VERSION,
                @ptrCast(&dev),
                @ptrCast(&fl),
                @ptrCast(&ctx),
            );
        }

        if (hr != 0 or dev == null or ctx == null) {
            dbgLog("[d3d] createDeviceOnly: D3D11CreateDevice failed hr=0x{x}\n", .{@as(u32, @bitCast(hr))});
            return error.D3DCreateFailed;
        }
        dbgLog("[d3d] createDeviceOnly: ok dev=0x{x} fl=0x{x}\n", .{ @intFromPtr(dev.?), fl });
        return .{ .device = dev.?, .ctx = ctx.? };
    }

    /// Initialize with a pre-created D3D11 device (from createDeviceOnly).
    /// `create_atlas`: only the main renderer owns a glyph atlas texture; an
    /// external one borrows it (borrowAtlas) on every paint.
    /// `dcomp_device`: another renderer's composition device on `device`, to
    /// build this window's target on instead of creating one; null creates.
    pub fn initWithDevice(alloc: std.mem.Allocator, hwnd: c.HWND, opacity: f32, blur: bool, device: *c.ID3D11Device, device_ctx: *c.ID3D11DeviceContext, create_atlas: bool, dcomp_device: ?*IDCompositionDevice) !Renderer {
        // Take our own COM reference on the App-owned device/context so this
        // renderer's deinit() can Release() without over-releasing the App's
        // reference. App creates this device via createDeviceOnly() and
        // releases its own reference separately in App.deinit() -- see
        // windows/app.zig.
        addRef(device);
        addRef(device_ctx);
        if (dcomp_device) |d| addRef(d);
        var self: Renderer = .{
            .alloc = alloc,
            .hwnd = hwnd,
            .opacity = opacity,
            .blur_enabled = blur,
            .device = device,
            .ctx = device_ctx,
            .dcomp_device = dcomp_device,
        };
        // Five `try` fail points follow (createSwapchainOnly/createBackTargets/
        // createPipeline/ensureVertexBuffer/createAtlasTexture). self.deinit()
        // releases the two references taken above AND whatever any earlier
        // successful step in this sequence already created (swapchain, back
        // targets, pipeline, vertex buffer) -- a narrower errdefer covering
        // only device/ctx would leak all of that on a later step's failure.
        // safeRelease no-ops on still-null fields, so calling deinit() on
        // this partially-initialized self is safe regardless of which step
        // failed.
        errdefer self.deinit();

        dbgLog("[d3d] initWithDevice: reusing pre-created device=0x{x}\n", .{@intFromPtr(device)});

        var freq: c.LARGE_INTEGER = undefined;
        var t0: c.LARGE_INTEGER = undefined;
        var t1: c.LARGE_INTEGER = undefined;
        _ = c.QueryPerformanceFrequency(&freq);

        _ = c.QueryPerformanceCounter(&t0);
        try self.createSwapchainOnly();
        _ = c.QueryPerformanceCounter(&t1);
        dbgLog("[d3d] [TIMING] createSwapchainOnly: {d}ms\n", .{@divTrunc((t1.QuadPart - t0.QuadPart) * 1000, freq.QuadPart)});

        _ = c.QueryPerformanceCounter(&t0);
        try self.createBackTargets();
        _ = c.QueryPerformanceCounter(&t1);
        dbgLog("[d3d] [TIMING] createBackTargets: {d}ms\n", .{@divTrunc((t1.QuadPart - t0.QuadPart) * 1000, freq.QuadPart)});

        _ = c.QueryPerformanceCounter(&t0);
        try self.createPipeline();
        _ = c.QueryPerformanceCounter(&t1);
        dbgLog("[d3d] [TIMING] createPipeline (shader compile): {d}ms\n", .{@divTrunc((t1.QuadPart - t0.QuadPart) * 1000, freq.QuadPart)});

        _ = c.QueryPerformanceCounter(&t0);
        try self.ensureExternalVertexBuffer(&self.vb, &self.vb_bytes, 1024 * @sizeOf(core.Vertex));
        _ = c.QueryPerformanceCounter(&t1);
        dbgLog("[d3d] [TIMING] ensureVertexBuffer: {d}ms\n", .{@divTrunc((t1.QuadPart - t0.QuadPart) * 1000, freq.QuadPart)});

        if (create_atlas) {
            _ = c.QueryPerformanceCounter(&t0);
            try self.createAtlasTexture(self.atlas_w, self.atlas_h);
            _ = c.QueryPerformanceCounter(&t1);
            dbgLog("[d3d] [TIMING] createAtlasTexture: {d}ms\n", .{@divTrunc((t1.QuadPart - t0.QuadPart) * 1000, freq.QuadPart)});
        }

        return self;
    }

    pub fn init(alloc: std.mem.Allocator, hwnd: c.HWND, opacity: f32, blur: bool) !Renderer {
        var self: Renderer = .{
            .alloc = alloc,
            .hwnd = hwnd,
            .opacity = opacity,
            .blur_enabled = blur,
        };
        // Five `try` fail points follow (createDeviceAndSwapchain/
        // createBackTargets/createPipeline/ensureVertexBuffer/
        // createAtlasTexture), each building on the previous one's
        // resources. Without this, a later step's failure leaks everything
        // created by the earlier ones (device, swapchain, DComp, back
        // targets, pipeline, vertex buffer). safeRelease no-ops on
        // still-null fields, so calling deinit() on this
        // partially-initialized self is safe regardless of which step failed.
        errdefer self.deinit();

        // Log vertex struct size for diagnostics
        dbgLog("[d3d] init: Vertex size={d} align={d}\n", .{ @sizeOf(core.Vertex), @alignOf(core.Vertex) });

        // Timing for init steps
        var freq: c.LARGE_INTEGER = undefined;
        var t0: c.LARGE_INTEGER = undefined;
        var t1: c.LARGE_INTEGER = undefined;
        _ = c.QueryPerformanceFrequency(&freq);

        _ = c.QueryPerformanceCounter(&t0);
        try self.createDeviceAndSwapchain();
        _ = c.QueryPerformanceCounter(&t1);
        dbgLog("[d3d] [TIMING] createDeviceAndSwapchain: {d}ms\n", .{@divTrunc((t1.QuadPart - t0.QuadPart) * 1000, freq.QuadPart)});

        _ = c.QueryPerformanceCounter(&t0);
        try self.createBackTargets();
        _ = c.QueryPerformanceCounter(&t1);
        dbgLog("[d3d] [TIMING] createBackTargets: {d}ms\n", .{@divTrunc((t1.QuadPart - t0.QuadPart) * 1000, freq.QuadPart)});

        _ = c.QueryPerformanceCounter(&t0);
        try self.createPipeline();
        _ = c.QueryPerformanceCounter(&t1);
        dbgLog("[d3d] [TIMING] createPipeline (shader compile): {d}ms\n", .{@divTrunc((t1.QuadPart - t0.QuadPart) * 1000, freq.QuadPart)});

        _ = c.QueryPerformanceCounter(&t0);
        try self.ensureExternalVertexBuffer(&self.vb, &self.vb_bytes, 1024 * @sizeOf(core.Vertex));
        _ = c.QueryPerformanceCounter(&t1);
        dbgLog("[d3d] [TIMING] ensureVertexBuffer: {d}ms\n", .{@divTrunc((t1.QuadPart - t0.QuadPart) * 1000, freq.QuadPart)});

        _ = c.QueryPerformanceCounter(&t0);
        // Initial atlas texture (will be recreated by on_atlas_create with configured size)
        try self.createAtlasTexture(self.atlas_w, self.atlas_h);
        _ = c.QueryPerformanceCounter(&t1);
        dbgLog("[d3d] [TIMING] createAtlasTexture: {d}ms\n", .{@divTrunc((t1.QuadPart - t0.QuadPart) * 1000, freq.QuadPart)});

        return self;
    }

    /// Update the default background color used by ClearRenderTargetView.
    /// Pass 0x00RRGGBB; pass 0xFFFFFFFF to fall back to black.
    /// Thread-safe: called from RPC thread, read by draw thread.
    pub fn setDefaultBgColor(self: *Renderer, rgb: u32) void {
        self.default_bg_rgb.store(rgb, .release);
    }

    /// Lock the D3D11 immediate context (not thread-safe). Every function
    /// documented "Caller holds ctx_mu" requires this; not reentrant.
    pub fn lockContext(self: *Renderer) void {
        self.ctx_mu.lockUncancelable(core.clock.io());
        if (std.debug.runtime_safety) self.ctx_owner_tid.store(currentTid(), .monotonic);
    }

    /// Unlock the D3D11 device context.
    pub fn unlockContext(self: *Renderer) void {
        if (std.debug.runtime_safety) self.ctx_owner_tid.store(0, .monotonic);
        self.ctx_mu.unlock(core.clock.io());
    }

    fn assertContextLocked(self: *const Renderer) void {
        if (std.debug.runtime_safety) std.debug.assert(self.ctx_owner_tid.load(.monotonic) == currentTid());
    }

    pub fn deinit(self: *Renderer) void {
        safeRelease(&self.atlas_srv);
        safeRelease(&self.atlas_tex);

        self.tabline_strip.release();
        self.sidebar_strip.release();

        // Bloom resources
        safeRelease(&self.glow_extract_srv);
        safeRelease(&self.glow_extract_rtv);
        safeRelease(&self.glow_extract_tex);
        for (&self.glow_mip_srv) |*s| safeRelease(s);
        for (&self.glow_mip_rtv) |*r| safeRelease(r);
        for (&self.glow_mip_tex) |*t| safeRelease(t);
        safeRelease(&self.vs_fullscreen);
        safeRelease(&self.vs_custom_post);
        safeRelease(&self.ps_window_paste);
        safeRelease(&self.ps_glow_extract);
        safeRelease(&self.ps_glow_occlude);
        safeRelease(&self.occlude_blend);
        safeRelease(&self.keyed_blend);
        safeRelease(&self.ps_kawase_down);
        safeRelease(&self.ps_kawase_up);
        safeRelease(&self.ps_glow_composite);
        safeRelease(&self.additive_blend);
        safeRelease(&self.bilinear_sampler);
        safeRelease(&self.glow_cb);
        safeRelease(&self.layer_cb);

        // Custom shader resources
        for (self.custom_shader_pipelines.items) |*p| p.deinit();
        self.custom_shader_pipelines.deinit(self.alloc);
        self.dropCompiledChains();
        self.named_chains.deinit(self.alloc);
        self.shader_hl_groups_source.deinit(self.alloc);
        safeRelease(&self.custom_shader_scratch_srv);
        safeRelease(&self.custom_shader_scratch_tex);
        for (&self.custom_shader_pong_srv) |*s| safeRelease(s);
        for (&self.custom_shader_pong_rtv) |*r| safeRelease(r);
        for (&self.custom_shader_pong_tex) |*t| safeRelease(t);
        safeRelease(&self.custom_shader_uniforms_cb);
        self.releaseFeedbackTextures();
        self.releaseBelowFloats();
        safeRelease(&self.cell_age_srv);
        safeRelease(&self.cell_age_tex);
        safeRelease(&self.cell_text_srv);
        safeRelease(&self.cell_text_tex);
        safeRelease(&self.row_offset_srv);
        safeRelease(&self.row_offset_tex);
        self.row_offsets_px.deinit(self.alloc);
        self.cell_age_snap.deinit(self.alloc);
        self.cell_text_snap.deinit(self.alloc);
        self.releaseWindowChains();

        safeRelease(&self.vb);
        safeRelease(&self.rs);
        safeRelease(&self.blend);
        safeRelease(&self.sampler);
        safeRelease(&self.il);
        safeRelease(&self.ps);
        safeRelease(&self.vs);


        safeRelease(&self.back_rtv);
        safeRelease(&self.back_tex);
        safeRelease(&self.scroll_staging_tex);
        for (&self.scrollbar_underlays) |*u| safeRelease(&u.tex);
        safeRelease(&self.clear_row_vb);

        if (applog.isEnabled()) {
            applog.appLog(
                "[d3d] resize: after release bb_tex=0x{x} bb_rtv=0x{x} back_tex=0x{x} back_rtv=0x{x}\n",
                .{
                    if (self.bb_tex) |p| @intFromPtr(p) else 0,
                    if (self.bb_rtv) |p| @intFromPtr(p) else 0,
                    if (self.back_tex) |p| @intFromPtr(p) else 0,
                    if (self.back_rtv) |p| @intFromPtr(p) else 0,
                },
            );
        }

        var i: usize = 0;
        while (i < MaxSwapchainBuffers) : (i += 1) {
            safeRelease(&self.bb_rtvs[i]);
            safeRelease(&self.bb_texs[i]);
        }
        self.bb_rtv = null;
        self.bb_tex = null;

        safeRelease(&self.dcomp_visual);
        safeRelease(&self.dcomp_target);
        safeRelease(&self.dcomp_device);

        safeRelease(&self.swapchain);
        safeRelease(&self.swapchain1);
        safeRelease(&self.swapchain3);
        if (self.frame_latency_waitable) |h| _ = c.CloseHandle(h);
        self.frame_latency_waitable = null;

        safeRelease(&self.infoq);
        safeRelease(&self.dbg);

        safeRelease(&self.ctx);
        safeRelease(&self.device);

        self.* = undefined;
    }

    fn currentSwapchainIndex(self: *Renderer) u32 {
        if (self.swapchain3) |sc3| {
            const vtbl = sc3.*.lpVtbl;
            if (vtbl.*.GetCurrentBackBufferIndex) |f| {
                const idx = f(sc3);
                if (applog.isEnabled()) {
                    applog.appLog("[d3d] GetCurrentBackBufferIndex -> {d}\n", .{idx});
                }
                return idx;
            }
        }
        if (self.swapchain_buf_count == 0) return 0;
        if (self.swapchain_buf_index >= self.swapchain_buf_count) return 0;
        return self.swapchain_buf_index;
    }

    fn advanceSwapchainIndex(self: *Renderer) void {
        if (self.swapchain3 != null) return;
        if (self.swapchain_buf_count <= 1) return;
        self.swapchain_buf_index = (self.swapchain_buf_index + 1) % self.swapchain_buf_count;
    }

    fn currentBackBufferTex(self: *Renderer) *c.ID3D11Texture2D {
        const idx = self.currentSwapchainIndex();
        return self.bb_texs[@intCast(idx)] orelse self.bb_tex.?;
    }

    fn resetBackBufferDamage(self: *Renderer) void {
        self.bb_damage.markFull(MaxSwapchainBuffers);
    }

    fn queueBackDamage(self: *Renderer, rects: []const c.RECT, full: bool) void {
        const count: usize = @intCast(@max(@as(u32, 1), self.swapchain_buf_count));
        self.bb_damage.queue(rects, full, count, self.width, self.height);
    }

    /// Copy only the current rotating buffer, including damage accumulated
    /// since that buffer was last current. Returns the exact dirty rects that
    /// Present1 must publish; `out_rects` is fixed caller-owned scratch.
    fn copyQueuedBackDamage(
        self: *Renderer,
        ctx: *c.ID3D11DeviceContext,
        back_tex: *c.ID3D11Texture2D,
        out_rects: *[MaxPendingBackDamageRects]c.RECT,
    ) !BackCopyDamage {
        const index_u32 = self.currentSwapchainIndex();
        if (index_u32 >= @as(u32, MaxSwapchainBuffers)) return error.D3DGetBackBufferFailed;
        const index: usize = @intCast(index_u32);
        const dst_tex = self.bb_texs[index] orelse self.currentBackBufferTex();
        const dst: *c.ID3D11Resource = @ptrCast(dst_tex);
        const src: *c.ID3D11Resource = @ptrCast(back_tex);
        const vtbl = ctx.*.lpVtbl;

        const copy = vtbl.*.CopySubresourceRegion orelse return error.RenderResourcesUnavailable;
        if (self.bb_damage.full[index]) {
            // back_tex may be larger than the swapchain buffer (capacity),
            // so copy the logical extent rather than the whole resource.
            const full_box: c.D3D11_BOX = .{ .left = 0, .top = 0, .front = 0, .right = self.width, .bottom = self.height, .back = 1 };
            copy(ctx, dst, 0, 0, 0, 0, src, 0, &full_box);
            self.bb_damage.clear(index);
            return .{ .full = true };
        }

        const pending = self.bb_damage.pending(index);
        const count: usize = pending.len;
        if (count == 0) return .{};
        for (pending, 0..) |rect, i| {
            const box: c.D3D11_BOX = .{
                .left = @intCast(rect.left),
                .top = @intCast(rect.top),
                .front = 0,
                .right = @intCast(rect.right),
                .bottom = @intCast(rect.bottom),
                .back = 1,
            };
            copy(ctx, dst, 0, @intCast(rect.left), @intCast(rect.top), 0, src, 0, &box);
            out_rects[i] = rect;
        }
        self.bb_damage.clear(index);
        return .{ .rect_count = count };
    }

    /// Cheap guard: true only when the persistent back buffer and current
    /// swapchain backbuffer are all present. False right after a failed
    /// resize() (see needs_resize_retry) or while device_lost is set.
    fn resourcesReady(self: *const Renderer) bool {
        return self.back_rtv != null and self.back_tex != null and self.bb_tex != null and !self.needs_resize_retry and !self.device_lost;
    }

    pub fn resize(self: *Renderer) !void {
        var rc: c.RECT = undefined;
        _ = c.GetClientRect(self.hwnd, &rc);

        if (applog.isEnabled()) {
            applog.appLog(
                "[d3d] resize: client=({d},{d})-({d},{d}) cur_wh=({d},{d}) bb_tex=0x{x} bb_rtv=0x{x} back_tex=0x{x} back_rtv=0x{x} sc=0x{x} ctx=0x{x}\n",
                .{
                    rc.left,                                      rc.top,                                       rc.right,                                      rc.bottom,
                    self.width,                                   self.height,                                  if (self.bb_tex) |p| @intFromPtr(p) else 0,    if (self.bb_rtv) |p| @intFromPtr(p) else 0,
                    if (self.back_tex) |p| @intFromPtr(p) else 0, if (self.back_rtv) |p| @intFromPtr(p) else 0, if (self.swapchain) |p| @intFromPtr(p) else 0, if (self.ctx) |p| @intFromPtr(p) else 0,
                },
            );
        }

        const w: u32 = @intCast(@max(1, rc.right - rc.left));
        const h: u32 = @intCast(@max(1, rc.bottom - rc.top));
        if (w == self.width and h == self.height and !self.needs_resize_retry) return;

        self.width = w;
        self.height = h;
        self.has_presented_once = false;
        self.swapchain_buf_index = 0;

        // Set pessimistically BEFORE attempting ResizeBuffers. Covers all three
        // failure points below (missing ResizeBuffers vtable slot, ResizeBuffers
        // itself failing, and createBackTargets() failing) with a single flag
        // write instead of duplicating the assignment in every failure branch —
        // cleared only once the whole sequence has fully succeeded, below.
        self.needs_resize_retry = true;

        // --- ADD: Unbind pipeline references before releasing resize-related resources ---
        // If back buffer / RTV are still bound, releasing them can lead to use-after-release
        // inside subsequent D3D calls during resize/draw.
        if (self.ctx) |ctx| {
            const vtbl = ctx.*.lpVtbl;

            // Unbind render targets
            if (vtbl.*.OMSetRenderTargets) |om_set| {
                om_set(ctx, 0, null, null);
            }

            // Unbind PS SRV slot 0 (atlas SRV is usually bound there)
            if (vtbl.*.PSSetShaderResources) |ps_set| {
                var null_srvs: [1]?*c.ID3D11ShaderResourceView = .{null};
                const pp_null_srvs: [*c]?*c.ID3D11ShaderResourceView =
                    @as([*c]?*c.ID3D11ShaderResourceView, @ptrCast(&null_srvs));
                ps_set(ctx, 0, 1, pp_null_srvs);
            }

            // Ensure the driver consumes unbind commands before ResizeBuffers/release
            if (vtbl.*.Flush) |flush| {
                flush(ctx);
            }
        }

        // Release + null (avoid use-after-release)
        {
            var i: usize = 0;
            while (i < MaxSwapchainBuffers) : (i += 1) {
                safeRelease(&self.bb_rtvs[i]);
                safeRelease(&self.bb_texs[i]);
            }
            self.bb_rtv = null;
            self.bb_tex = null;
        }
        // back_tex / back_rtv / scroll_staging_tex are kept: they are sized
        // by capacity, and createBackTargets reallocates them only when the
        // new logical size exceeds it. has_presented_once=false above forces
        // the full clear + redraw the stale region outside the old size needs.
        for (&self.scrollbar_underlays) |*u| {
            safeRelease(&u.tex);
            u.state.resourceFailed();
        }
        safeRelease(&self.clear_row_vb);
        // Scratch + ping-pong textures belong to the old back buffer's
        // size/format; drop them and let the shader pass rebuild on
        // the next draw.
        safeRelease(&self.custom_shader_scratch_srv);
        safeRelease(&self.custom_shader_scratch_tex);
        self.custom_shader_scratch_w = 0;
        self.custom_shader_scratch_h = 0;
        for (&self.custom_shader_pong_srv) |*s| safeRelease(s);
        for (&self.custom_shader_pong_rtv) |*r| safeRelease(r);
        for (&self.custom_shader_pong_tex) |*t| safeRelease(t);
        self.custom_shader_pong_w = 0;
        self.custom_shader_pong_h = 0;
        self.releaseBelowFloats();

        const sc = self.swapchain.?;
        const sc_vtbl = sc.*.lpVtbl;
        const resize_buf = sc_vtbl.*.ResizeBuffers orelse return error.D3DResizeBuffersFailed;

        const hr_rb = resize_buf(sc, 0, w, h, c.DXGI_FORMAT_UNKNOWN, self.swapchain_flags);
        if (c.FAILED(hr_rb)) {
            if (isDeviceLost(hr_rb)) self.device_lost = true;
            return error.D3DResizeBuffersFailed;
        }

        try self.createBackTargets();
        self.needs_resize_retry = false;
    }

    /// Caller holds ctx_mu.
    pub fn atlasUploadRect(self: *Renderer, x: u32, y: u32, w: u32, h: u32, data: [*]const u8, row_pitch: u32) bool {
        self.assertContextLocked();
        if (applog.isEnabled()) {
            const tex_ptr: usize = if (self.atlas_tex) |p| @intFromPtr(p) else 0;
            const ctx_ptr: usize = if (self.ctx) |p| @intFromPtr(p) else 0;
            applog.appLog(
                "[d3d] atlasUploadRect x={d} y={d} w={d} h={d} row_pitch={d} tex=0x{x} ctx=0x{x}\n",
                .{ x, y, w, h, row_pitch, tex_ptr, ctx_ptr },
            );
        }

        const tex = self.atlas_tex orelse {
            if (applog.isEnabled()) applog.appLog("[d3d] atlasUploadRect: atlas_tex is null -> skip\n", .{});
            return false;
        };
        const ctx = self.ctx orelse {
            if (applog.isEnabled()) applog.appLog("[d3d] atlasUploadRect: ctx is null -> skip\n", .{});
            return false;
        };

        if (applog.isEnabled()) {
            // vtbl sanity log (dangling ctx often dies at ctx.*)
            const ctx_vtbl_ptr: usize = @intFromPtr(ctx.*.lpVtbl);
            applog.appLog("[d3d] atlasUploadRect: ctx.vtbl=0x{x}\n", .{ctx_vtbl_ptr});
        }

        // Defensive bounds check: never hand UpdateSubresource a box that
        // exceeds the actual atlas texture dimensions. Uses saturating add
        // to avoid u32 overflow on an adversarial w/h before comparing.
        if (x +| w > self.atlas_w or y +| h > self.atlas_h) {
            if (applog.isEnabled()) applog.appLog(
                "[d3d] atlasUploadRect: out-of-bounds rect x={d} y={d} w={d} h={d} atlas={d}x{d} -> skip\n",
                .{ x, y, w, h, self.atlas_w, self.atlas_h },
            );
            return false;
        }

        var box: c.D3D11_BOX = .{
            .left = x,
            .top = y,
            .front = 0,
            .right = x + w,
            .bottom = y + h,
            .back = 1,
        };

        const upd = ctx.*.lpVtbl.*.UpdateSubresource orelse {
            if (applog.isEnabled()) applog.appLog("[d3d] atlasUploadRect: UpdateSubresource is null -> skip\n", .{});
            return false;
        };

        const dst_res: *c.ID3D11Resource = @ptrCast(tex);
        upd(ctx, dst_res, 0, &box, data, row_pitch, 0);
        return true;
    }

    /// The editor card: a rounded rect in client px filled with the default
    /// bg, on a ground the clear paints everywhere else.
    pub const Island = struct {
        left_px: i32,
        top_px: i32,
        right_px: i32,
        bottom_px: i32,
        radius_px: u32,
        /// 0xRRGGBB.
        ground_rgb: u32,
    };

    /// Split islands: one card per split window (on_surface_cards) on the
    /// island ground, instead of the one editor card. Each card is drawn as
    /// the editor card is (ISLAND_CARD), in its rect.
    pub const SplitCards = struct {
        /// Surface px (the content origin's), from the core.
        cards: []const core.Card,
        /// Where the surface's origin sits in the client, px.
        origin_px: [2]i32,
        radius_px: u32,
        /// 0xRRGGBB.
        ground_rgb: u32,
    };

    pub const DrawOpts = struct {
        // Clear to transparent instead of the default background at the
        // window opacity: for a surface whose own fill carries all the alpha
        // it should have (the popupmenu under 'pumblend'), which a clear in
        // its colour would compound.
        clear_transparent: bool = false,

        // If dirty_rect == null but we are doing partial redraw into a persistent back buffer,
        // we must NOT clear. (Row-mode present step uses this.)
        preserve_on_null_dirty: bool = false,

        // Content width for viewport (used by the "column" scrollbar layout to reserve space).
        // If null, uses full window width.
        content_width: ?u32 = null,

        // Content Y offset for viewport (used for tabline to offset content below tab bar).
        // If null, uses 0.
        content_y_offset: ?u32 = null,

        // Content X offset for viewport (used for sidebar to offset content right of sidebar).
        // If null, uses 0.
        content_x_offset: ?u32 = null,

        // Sidebar width on the right side (reduces content width from right edge).
        // If null, no right sidebar.
        sidebar_right_width: ?u32 = null,

        // Content height for viewport, snapped to cell boundaries.
        // Must match the core's NDC viewport calculation (grid_rows * cell_h).
        // If null, uses (self.height - content_y_offset).
        content_height: ?u32 = null,

        // Tabbar background color (RGBA, premultiplied alpha).
        // If non-null and content_y_offset is set, draws a solid rect in the tabbar area.
        tabbar_bg_color: ?[4]f32 = null,

        // Left edge of the sidebar strip in client pixels, null without one.
        sidebar_x_px: ?i32 = null,

        // The rounded card the grid sits in, on a ground colour.
        island: ?Island = null,
        // Split islands' cards; never with `island`.
        split: ?SplitCards = null,

        // Post-process bloom (neon glow)
        glow_enabled: bool = false,
        glow_intensity: f32 = 0.8,
    };

    /// Caller holds ctx_mu.
    pub fn drawEx(
        self: *Renderer,
        main: []const core.Vertex,
        cursor: []const core.Vertex,
        dirty_rect: ?c.RECT,
        opts: DrawOpts,
    ) !void {
        self.assertContextLocked();
        var t_draw_start: i128 = 0;
        if (applog.isEnabled()) t_draw_start = core.clock.nowNs();

        try self.resize();
        if (!self.resourcesReady()) return error.RenderResourcesUnavailable;
        // Checked before the clear below: a borrowed atlas that is not yet
        // built (borrowAtlas returned false) must fail the frame, not leave
        // back_tex cleared and report success.
        const srv = self.atlas_srv orelse return error.RenderResourcesUnavailable;
        // Frontend-authored vertices are already in clip space.
        try self.setLayerTransform(0, 0, 0, 0);

        if (applog.isEnabled()) {
            applog.appLog(
                "[d3d] draw: w={d} h={d} main={d} cursor={d} dirty={s} vs={s} ps={s} il={s} srv={s} samp={s} blend={s}\n",
                .{
                    self.width,                                   self.height,
                    main.len,                                     cursor.len,
                    if (dirty_rect == null) "null" else "rect",   if (self.vs == null) "null" else "ok",
                    if (self.ps == null) "null" else "ok",        if (self.il == null) "null" else "ok",
                    if (self.atlas_srv == null) "null" else "ok", if (self.sampler == null) "null" else "ok",
                    if (self.blend == null) "null" else "ok",
                },
            );
        }

        const ctx = self.ctx.?;
        const back_rtv = self.back_rtv.?; // persistent back buffer RTV
        // back_tex is about to change; only a row frame's below pass
        // (beginBelowFloats/endBelowFloats) makes the target match it again.
        self.below_floats_valid = false;
        // Likewise the window stage's copy and its uniform block.
        if (self.window_chain_count != 0) {
            self.window_composite_valid = false;
            self.window_frame_uniforms_pending = false;
        }

        const ctx_vtbl = ctx.*.lpVtbl;

        // ---- Bind persistent back buffer as render target ----
        {
            const om_set_rt = ctx_vtbl.*.OMSetRenderTargets orelse return;

            var rtvs: [1]?*c.ID3D11RenderTargetView = .{back_rtv};
            const pp_rtvs: [*c]?*c.ID3D11RenderTargetView =
                @as([*c]?*c.ID3D11RenderTargetView, @ptrCast(&rtvs));

            om_set_rt(ctx, 1, pp_rtvs, null);
        }

        // ---- Clear ----
        //
        // IMPORTANT:
        // preserve_on_null_dirty==true is for row-mode present step.
        // In this case, clearing even on first frame (has_presented_once==false)
        // would erase all drawing accumulated in back_tex before present.
        //
        // Only clear when preserve is not requested.
        const should_clear =
            (!opts.preserve_on_null_dirty) and
            (
                // First frame (normal rendering) should clear
                (!self.has_presented_once) or
                    // dirty_rect==null means full redraw, so clear
                    (dirty_rect == null) or
                    // Transparency mode: always clear to prevent alpha accumulation
                    (self.opacity < 1.0));

        // Compute clear color from default bg (premultiplied alpha: RGB
        // must be multiplied by the opacity used as alpha). Falls back to
        // black before onDefaultColorsSet has fired so behavior matches
        // the previous hardcoded clear in that early window.
        const bg_rgb = self.default_bg_rgb.load(.acquire);
        // Under an editor card the clear paints its ground; the card covers
        // the rest with the default bg.
        std.debug.assert(opts.island == null or opts.split == null);
        const clear_rgb = if (opts.island) |card| card.ground_rgb else if (opts.split) |s| s.ground_rgb else bg_rgb;
        const clear: [4]f32 = blk: {
            if (opts.clear_transparent) break :blk .{ 0, 0, 0, 0 };
            break :blk premultipliedBg(clear_rgb, self.opacity);
        };

        if (should_clear) {
            // A full clear erases any baked scrollbar overlay, so its saved
            // underlay no longer belongs to the new back_tex contents.
            for (&self.scrollbar_underlays) |*u| u.state.restored();
            const clear_rtv = ctx_vtbl.*.ClearRenderTargetView orelse return;
            clear_rtv(ctx, back_rtv, &clear);
        }

        // ---- Viewport ----
        // Use content_width if specified (for the "column" scrollbar layout)
        // Use content_y_offset if specified (for tabline)
        // Use content_x_offset if specified (for left sidebar)
        const viewport_x_offset = opts.content_x_offset orelse 0;
        const viewport_y_offset = opts.content_y_offset orelse 0;
        const viewport_width = render_pipeline_helpers.contentViewportWidthPx(
            opts.content_width orelse self.width,
            viewport_x_offset,
            opts.sidebar_right_width orelse 0,
        );
        const viewport_height = opts.content_height orelse
            (if (self.height > viewport_y_offset) self.height - viewport_y_offset else 1);
        const effective_dirty: ?c.RECT = if (!self.has_presented_once) null else dirty_rect;
        bindContentViewport(ctx, viewport_x_offset, viewport_y_offset, viewport_width, viewport_height, effective_dirty);

        // ---- Pipeline state ----
        {
            const ia_set_il = ctx_vtbl.*.IASetInputLayout orelse return;
            ia_set_il(ctx, self.il.?);

            // RS: rasterizer state (disable cull + enable scissor)
            const rs_set_state = ctx_vtbl.*.RSSetState orelse return;
            rs_set_state(ctx, self.rs.?);

            const vs_set = ctx_vtbl.*.VSSetShader orelse return;
            vs_set(ctx, self.vs.?, null, 0);

            const ps_set = ctx_vtbl.*.PSSetShader orelse return;
            ps_set(ctx, self.ps.?, null, 0);

            const ps_set_srv = ctx_vtbl.*.PSSetShaderResources orelse return;
            var srvs: [1]?*c.ID3D11ShaderResourceView = .{srv};
            const pp_srvs: [*c]?*c.ID3D11ShaderResourceView =
                @as([*c]?*c.ID3D11ShaderResourceView, @ptrCast(&srvs));
            ps_set_srv(ctx, 0, 1, pp_srvs);

            // PS Sampler
            const ps_set_samp = ctx_vtbl.*.PSSetSamplers orelse return;
            const samp = self.sampler.?;
            var samps: [1]?*c.ID3D11SamplerState = .{samp};
            const pp_samps: [*c]?*c.ID3D11SamplerState =
                @as([*c]?*c.ID3D11SamplerState, @ptrCast(&samps));
            ps_set_samp(ctx, 0, 1, pp_samps);

            // Alpha blend
            const om_set_blend = ctx_vtbl.*.OMSetBlendState orelse return;
            var blend_factor: [4]f32 = .{ 0, 0, 0, 0 };
            om_set_blend(ctx, self.blend.?, &blend_factor, 0xFFFFFFFF);
        }

        // ---- Editor card ----
        // Only over a fresh clear: the card overwrites its whole rect, rows
        // included, and its margins lie outside every row's scissor, so a
        // preserved back_tex keeps it.
        if (should_clear) {
            if (opts.island) |card| {
                self.setFullViewport();
                try self.drawIslandCard(card, bg_rgb);
                bindContentViewport(ctx, viewport_x_offset, viewport_y_offset, viewport_width, viewport_height, effective_dirty);
            } else if (opts.split) |s| {
                self.setFullViewport();
                try self.drawSplitCards(s, bg_rgb);
                bindContentViewport(ctx, viewport_x_offset, viewport_y_offset, viewport_width, viewport_height, effective_dirty);
            }
        }

        // ---- Tabbar (if content_y_offset is set) ----
        // Priority: tabline texture > tabbar_bg_color > nothing
        if (opts.content_y_offset) |y_off| {
            self.setFullViewport();

            if (self.tabline_strip.srv != null) {
                // Draw tabline texture (rendered from GDI offscreen)
                try self.drawTablineTexture();
            } else if (opts.tabbar_bg_color) |bg_color| {
                // Fallback: draw solid color background
                // Generate tabbar background vertices (NDC coordinates)
                // Top of screen is y=1.0, bottom is y=-1.0
                const bottom_y: f32 = 1.0 - 2.0 * (@as(f32, @floatFromInt(y_off)) / @as(f32, @floatFromInt(self.height)));
                const tabbar_verts = [6]core.Vertex{
                    // Triangle 1: top-left, top-right, bottom-left
                    .{ .position = .{ -1.0, 1.0 }, .texCoord = .{ -1.0, 0.0 }, .color = bg_color, .grid_id = 0, .deco_flags = 0, .deco_phase = 0 },
                    .{ .position = .{ 1.0, 1.0 }, .texCoord = .{ -1.0, 0.0 }, .color = bg_color, .grid_id = 0, .deco_flags = 0, .deco_phase = 0 },
                    .{ .position = .{ -1.0, bottom_y }, .texCoord = .{ -1.0, 0.0 }, .color = bg_color, .grid_id = 0, .deco_flags = 0, .deco_phase = 0 },
                    // Triangle 2: top-right, bottom-right, bottom-left
                    .{ .position = .{ 1.0, 1.0 }, .texCoord = .{ -1.0, 0.0 }, .color = bg_color, .grid_id = 0, .deco_flags = 0, .deco_phase = 0 },
                    .{ .position = .{ 1.0, bottom_y }, .texCoord = .{ -1.0, 0.0 }, .color = bg_color, .grid_id = 0, .deco_flags = 0, .deco_phase = 0 },
                    .{ .position = .{ -1.0, bottom_y }, .texCoord = .{ -1.0, 0.0 }, .color = bg_color, .grid_id = 0, .deco_flags = 0, .deco_phase = 0 },
                };
                try self.drawVertices(&tabbar_verts);
            }
            bindContentViewport(ctx, viewport_x_offset, viewport_y_offset, viewport_width, viewport_height, effective_dirty);
        }

        // ---- Sidebar ----
        if (opts.sidebar_x_px) |sidebar_x| {
            if (self.sidebar_strip.srv != null) {
                self.setFullViewport();
                try self.drawSidebarTexture(sidebar_x);
                bindContentViewport(ctx, viewport_x_offset, viewport_y_offset, viewport_width, viewport_height, effective_dirty);
            }
        }

        // ---- Ensure atlas SRV is bound before drawing main/cursor ----
        // This is a safeguard in case drawTablineTexture's restore failed or was skipped.
        {
            const ps_set_srv = ctx_vtbl.*.PSSetShaderResources orelse return;
            var srvs: [1]?*c.ID3D11ShaderResourceView = .{self.atlas_srv};
            ps_set_srv(ctx, 0, 1, @ptrCast(&srvs));
        }

        // ---- Draw in two batches ----
        try self.drawVertices(main);
        try self.drawVertices(cursor);

        // ---- Post-process bloom (neon glow) ----
        if (opts.glow_enabled) {
            self.drawBloomFromVerts(main, cursor, opts.glow_intensity, viewport_x_offset, viewport_y_offset, viewport_width, viewport_height);
        }

        // Performance log: draw_total
        if (applog.isEnabled() and t_draw_start != 0) {
            const t_draw_end = core.clock.nowNs();
            const dur_us = @divTrunc(@max(0, t_draw_end - t_draw_start), 1000);
            applog.appLog("[perf] draw_total main={d} cursor={d} us={d}\n", .{ main.len, cursor.len, dur_us });
        }
    }

    /// Minimal "animate-only" frame: re-run the custom shader over the
    /// existing back_tex and present. Skips the full row-mode paint
    /// (no drawEx clear, no row VB draws, no cursor/scrollbar overlay)
    /// so the 60 Hz animation ticker doesn't stall input processing on
    /// the UI thread. Safe to call only after a full paint has
    /// committed content into back_tex.
    pub fn presentShaderAnimationFrame(self: *Renderer) void {
        if (!self.has_presented_once) return; // no committed back_tex yet
        if (self.custom_shader_pipelines.items.len == 0) return;

        const ctx = self.ctx orelse return;
        const sc = self.swapchain orelse return;
        const ctx_vtbl = ctx.*.lpVtbl;

        const handled = self.drawCustomShaderPass(ctx, ctx_vtbl);
        if (!handled) return;

        var params = std.mem.zeroes(c.DXGI_PRESENT_PARAMETERS);
        _ = self.presentSwapchain(sc, &params);
    }

    /// Caller holds ctx_mu.
    pub fn presentFromBack(self: *Renderer, rects: []const c.RECT, force_full_copy: bool) !void {
        self.assertContextLocked();
        if (!self.resourcesReady()) return error.RenderResourcesUnavailable;
        const ctx = self.ctx orelse return error.NoContext;
        const sc = self.swapchain orelse return error.NoSwapchain;

        const back_tex = self.back_tex orelse return error.NoBackTex;

        const ctx_vtbl = ctx.*.lpVtbl;
        const log_enabled = applog.isEnabled();
        var did_full_copy: bool = false;
        var t0_ns: i128 = 0;
        var t_copy_ns: i128 = 0;
        if (log_enabled) {
            t0_ns = core.clock.nowNs();
        }

        // A window chain can change its whole rect on a frame whose damage
        // names none of it, so such a frame is copied whole, from the copy
        // the results were pasted into.
        const composite = if (self.window_chain_count != 0) self.windowCompositeTex() else null;
        const force_full_copy_effective = force_full_copy or !self.has_presented_once or composite != null;

        // Custom post-process shader pass: runs on the fully-rendered
        // back_tex and writes its output directly into the current
        // swapchain bb. When it returns true, the back→bb copy below
        // must be skipped — otherwise it would overwrite the shader's
        // output with raw terminal content.
        var shader_handled: bool = false;
        if (self.custom_shader_pipelines.items.len > 0) {
            shader_handled = self.drawCustomShaderPass(ctx, ctx_vtbl);
        }

        if (force_full_copy_effective or rects.len == 0) {
            self.queueBackDamage(&.{}, true);
        } else {
            self.queueBackDamage(rects, false);
        }

        var copied_rects: [MaxPendingBackDamageRects]c.RECT = undefined;
        var copied_damage: BackCopyDamage = .{};
        if (shader_handled) {
            did_full_copy = true; // shader pass wrote the full frame to bb
        } else {
            copied_damage = try self.copyQueuedBackDamage(ctx, composite orelse back_tex, &copied_rects);
            did_full_copy = copied_damage.full;
        }
        if (log_enabled) {
            t_copy_ns = core.clock.nowNs();
        }

        // When the custom shader pass wrote the full frame, every pixel
        // of the bb was touched — passing the old partial dirty-rect
        // list to Present1 would hint DWM that only part of the
        // backbuffer changed and could leave shader output on pixels
        // outside the dirty set stale. Treat shader-handled frames as
        // full-present (no dirty rects).
        const present_full_frame = force_full_copy_effective or shader_handled or copied_damage.full;
        const present_dirty_rects = copied_rects[0..copied_damage.rect_count];

        // Validate everything Present1 will read BEFORE the call — an out-of-bounds
        // dirty rect causes Present1 to return E_INVALIDARG,
        // which today permanently disables the swapchain1 fast path for the rest of
        // the Renderer's lifetime (see bug 2 below). On any invalid input, fall back
        // to a full-frame Present1 (no dirty rects) instead of risking
        // that — the current buffer copy above is complete for all accumulated
        // damage, so a full-frame present is always safe.
        var present1_full_frame = present_full_frame;
        if (!present1_full_frame and present_dirty_rects.len != 0) {
            const w_i32: i32 = @intCast(self.width);
            const h_i32: i32 = @intCast(self.height);
            var ri: usize = 0;
            while (ri < present_dirty_rects.len) : (ri += 1) {
                const r = present_dirty_rects[ri];
                if (r.left < 0 or r.top < 0 or r.right > w_i32 or r.bottom > h_i32 or
                    r.right <= r.left or r.bottom <= r.top)
                {
                    present1_full_frame = true;
                    break;
                }
            }
        }
        var params: c.DXGI_PRESENT_PARAMETERS = std.mem.zeroes(c.DXGI_PRESENT_PARAMETERS);
        if (!present1_full_frame) {
            if (present_dirty_rects.len != 0) {
                params.DirtyRectsCount = @intCast(present_dirty_rects.len);
                params.pDirtyRects = @constCast(present_dirty_rects.ptr);
            }
        }
        const presented = self.presentSwapchain(sc, &params);
        if (log_enabled) self.dumpInfoQueue("after Present");

        if (log_enabled and did_full_copy) {
            applog.appLog("[d3d] presentFromBackRects: full copy fallback\n", .{});
        }
        if (log_enabled) {
            const t_done_ns: i128 = core.clock.nowNs();
            const copy_us: u64 = @intCast(@divTrunc(@max(0, t_copy_ns - t0_ns), 1000));
            const present_us: u64 = @intCast(@divTrunc(@max(0, t_done_ns - t_copy_ns), 1000));
            applog.appLog(
                "[perf] present_detail rects={d} copy_us={d} present_us={d} total_us={d}\n",
                .{ rects.len, copy_us, present_us, copy_us + present_us },
            );
        }
        if (!presented) return error.PresentFailed;
    }

    /// A few refreshes: long enough for a late vblank, short enough that a
    /// window whose frames are not retired keeps answering input.
    const frame_latency_timeout_ms: c.DWORD = 50;

    /// Block until the swapchain can take another frame. A paint that calls
    /// this before it snapshots draws the newest state and samples the ease
    /// time right before its frame is shown, instead of queueing frames that
    /// DXGI holds for several refreshes. The waitable object is a semaphore
    /// that every present pays for exactly once: a paint that waited and did
    /// not present keeps what it took, and presentSwapchain waits for a
    /// present nobody waited for. The timeout bounds the stall when frames
    /// are not being retired. No-op without a waitable object. UI thread.
    pub fn waitForFrameLatency(self: *Renderer) void {
        const h = self.frame_latency_waitable orelse return;
        if (self.frame_latency_taken) return;
        _ = c.WaitForSingleObject(h, frame_latency_timeout_ms);
        self.frame_latency_taken = true;
    }

    /// Present the current buffer: Present1 with `params` while swapchain1
    /// works, else plain Present (zeroed params mean a full frame). Records
    /// device loss; on success marks the first present and rotates buffers.
    /// A failed Present1 disables swapchain1 for the Renderer's lifetime.
    fn presentSwapchain(self: *Renderer, sc: *c.IDXGISwapChain, params: *c.DXGI_PRESENT_PARAMETERS) bool {
        const sync_interval: c.UINT = @intFromBool(self.vsync_next_present);
        self.vsync_next_present = false;
        self.waitForFrameLatency();
        self.frame_latency_taken = false;
        var hrp: c.HRESULT = -1;
        const present1_fn = if (self.swapchain1) |sc1p| sc1p.*.lpVtbl.*.Present1 else null;
        if (present1_fn) |present1| {
            hrp = present1(self.swapchain1.?, sync_interval, 0, params);
            if (c.FAILED(hrp)) {
                if (applog.isEnabled()) applog.appLog("[d3d] Present1 FAILED hr=0x{x}, disabling swapchain1\n", .{@as(u32, @bitCast(hrp))});
                safeRelease(&self.swapchain1);
            }
        } else if (sc.*.lpVtbl.*.Present) |present| {
            hrp = present(sc, sync_interval, 0);
        }
        if (c.FAILED(hrp)) {
            if (isDeviceLost(hrp)) self.device_lost = true;
            return false;
        }
        self.has_presented_once = true;
        self.advanceSwapchainIndex();
        return true;
    }

    /// Upload one chrome strip's BGRA pixels (rendered by GDI offscreen), so
    /// it composites through D3D11 and avoids DWM GDI/D3D mixing issues.
    pub fn updateStripTexture(self: *Renderer, strip: Strip, width: u32, height: u32, pixels: []const u8) !void {
        const device = self.device orelse return error.NoDevice;
        const ctx = self.ctx orelse return error.NoContext;
        const st = switch (strip) {
            .tabline => &self.tabline_strip,
            .sidebar => &self.sidebar_strip,
        };
        try st.update(device, ctx, width, height, pixels, @tagName(strip));
    }

    /// The signature slot of what the caller last uploaded into `strip`.
    pub fn stripContentSig(self: *Renderer, strip: Strip) *u64 {
        return switch (strip) {
            .tabline => &self.tabline_strip.content_sig,
            .sidebar => &self.sidebar_strip.content_sig,
        };
    }

    pub fn stripComposite(self: *Renderer, strip: Strip) *StripComposite {
        return switch (strip) {
            .tabline => &self.tabline_strip.composite,
            .sidebar => &self.sidebar_strip.composite,
        };
    }

    /// Draw one strip's texture over the NDC rect [left, right] x [bottom, top],
    /// then rebind the atlas.
    fn drawStripTexture(self: *Renderer, st: *const StripTexture, ndc_left: f32, ndc_right: f32, ndc_top: f32, ndc_bottom: f32) !void {
        // Frontend-authored vertices are already in clip space.
        try self.setLayerTransform(0, 0, 0, 0);
        const srv = st.srv orelse return;
        const ctx = self.ctx orelse return error.NoContext;

        // Texture sampling marker: uv.x = -5.0, uv.y = U, deco_phase = V.
        // White colour: the texture provides the actual colours.
        const uv_marker: f32 = -5.0;
        const color: [4]f32 = .{ 1, 1, 1, 1 };
        const verts: [6]core.Vertex = .{
            .{ .position = .{ ndc_left, ndc_top }, .texCoord = .{ uv_marker, 0 }, .color = color, .grid_id = 0, .deco_flags = 0, .deco_phase = 0 },
            .{ .position = .{ ndc_right, ndc_top }, .texCoord = .{ uv_marker, 1 }, .color = color, .grid_id = 0, .deco_flags = 0, .deco_phase = 0 },
            .{ .position = .{ ndc_left, ndc_bottom }, .texCoord = .{ uv_marker, 0 }, .color = color, .grid_id = 0, .deco_flags = 0, .deco_phase = 1 },
            .{ .position = .{ ndc_right, ndc_top }, .texCoord = .{ uv_marker, 1 }, .color = color, .grid_id = 0, .deco_flags = 0, .deco_phase = 0 },
            .{ .position = .{ ndc_right, ndc_bottom }, .texCoord = .{ uv_marker, 1 }, .color = color, .grid_id = 0, .deco_flags = 0, .deco_phase = 1 },
            .{ .position = .{ ndc_left, ndc_bottom }, .texCoord = .{ uv_marker, 0 }, .color = color, .grid_id = 0, .deco_flags = 0, .deco_phase = 1 },
        };

        const ps_set_srv = ctx.*.lpVtbl.*.PSSetShaderResources orelse return error.NoPSSetSRV;
        var srvs: [1]?*c.ID3D11ShaderResourceView = .{srv};
        ps_set_srv(ctx, 0, 1, @ptrCast(&srvs));
        switch (st.composite) {
            .blend => try self.drawVertices(&verts),
            .replace, .keyed => {
                const set_blend = ctx.*.lpVtbl.*.OMSetBlendState orelse return error.D3DBlendMissing;
                const o = self.opacity;
                var blend_factor: [4]f32 = .{ o, o, o, o };
                const state = if (st.composite == .keyed) (self.keyed_blend orelse return error.D3DBlendMissing) else null;
                set_blend(ctx, state, &blend_factor, 0xFFFFFFFF);
                defer if (self.blend) |bl| set_blend(ctx, bl, &blend_factor, 0xFFFFFFFF);
                try self.drawVertices(&verts);
            },
        }
        srvs[0] = self.atlas_srv;
        ps_set_srv(ctx, 0, 1, @ptrCast(&srvs));
    }

    /// Draw tabline texture as a full-width quad at the top of the window.
    /// Call this after clearing but before drawing main content.
    pub fn drawTablineTexture(self: *Renderer) !void {
        const height = self.tabline_strip.height;
        if (self.tabline_strip.width == 0 or height == 0 or self.width == 0 or self.height == 0) return;
        const ndc_bottom: f32 = 1.0 - 2.0 * (@as(f32, @floatFromInt(height)) / @as(f32, @floatFromInt(self.height)));
        try self.drawStripTexture(&self.tabline_strip, -1.0, 1.0, 1.0, ndc_bottom);
    }

    /// The editor card in the default bg, over the ground the clear painted.
    /// One quad per quarter, each carrying its pixel distances from the
    /// card's two nearest edges (uv.y, deco_phase), which interpolate
    /// linearly within a quarter; ISLAND_CARD in main.hlsl rounds the corner
    /// from them. deco_flags, unused by that branch as flags, carries the
    /// radius in its low byte and the ground's RGB above it: the shader
    /// writes ground, border and bg itself, with blending off, so a
    /// translucent surface gets exactly (colour * opacity, opacity) and not
    /// the card compounded over the cleared ground.
    fn drawIslandCard(self: *Renderer, card: Island, bg_rgb: u32) !void {
        if (self.width == 0 or self.height == 0) return;
        var verts: [24]core.Vertex = undefined;
        self.islandCardVerts(card, bg_rgb, &verts);
        try self.drawCardVerts(&verts);
    }

    /// Split islands' cards, each as the editor card (drawIslandCard), in one
    /// draw from a stack buffer: no allocation, no buffer but the scratch VB.
    /// Over a fresh clear, as the editor card, or over restoreSplitBase's
    /// ground under its scissor.
    fn drawSplitCards(self: *Renderer, s: SplitCards, bg_rgb: u32) !void {
        if (self.width == 0 or self.height == 0) return;
        const max = core.split_plan.max_cards;
        var verts: [max * 24]core.Vertex = undefined;
        // usize: @min with a comptime bound narrows to u6, and n * 24 overflows it.
        const n: usize = @min(s.cards.len, max);
        for (s.cards[0..n], 0..) |card, i| {
            const l = s.origin_px[0] + card.x_px;
            const t = s.origin_px[1] + card.y_px;
            self.islandCardVerts(.{
                .left_px = l,
                .top_px = t,
                .right_px = l + card.w_px,
                .bottom_px = t + card.h_px,
                .radius_px = s.radius_px,
                .ground_rgb = s.ground_rgb,
            }, bg_rgb, verts[i * 24 ..][0..24]);
        }
        try self.drawCardVerts(verts[0 .. n * 24]);
    }

    /// Split islands, a frame that keeps back_tex: inside each of `rects`
    /// (client px) put back what a cleared frame leaves there before any row
    /// is drawn, the ground (drawEx's clear colour) and then the cards
    /// (drawSplitCards), both with blending off so the result does not
    /// depend on what the rect held. The caller redraws every row and layer
    /// that meets a rect afterwards. Pre: drawEx bound the pipeline this
    /// frame. Leaves the full viewport with the last rect as its scissor;
    /// the caller rebinds its own. No allocation.
    pub fn restoreSplitBase(self: *Renderer, s: SplitCards, rects: []const c.RECT) !void {
        if (rects.len == 0 or self.width == 0 or self.height == 0) return;
        const ctx = self.ctx orelse return error.NoContext;
        const set_sc = ctx.*.lpVtbl.*.RSSetScissorRects orelse return error.D3DScissorMissing;
        const bg_rgb = self.default_bg_rgb.load(.acquire);
        // A plain background quad over the whole target: the shader returns
        // (rgb * a, a), which with blending off is the clear's colour.
        const ground = premultipliedBg(s.ground_rgb, 1.0);
        const color: [4]f32 = .{ ground[0], ground[1], ground[2], self.opacity };
        const corners = [6][2]f32{ .{ -1, 1 }, .{ 1, 1 }, .{ -1, -1 }, .{ 1, 1 }, .{ 1, -1 }, .{ -1, -1 } };
        var verts: [6]core.Vertex = undefined;
        for (&verts, corners) |*v, p| v.* = .{ .position = p, .texCoord = .{ -1.0, -1.0 }, .color = color, .grid_id = 0, .deco_flags = 0, .deco_phase = 0 };
        self.setFullViewport();
        for (rects) |r| {
            var sc: c.D3D11_RECT = .{ .left = r.left, .top = r.top, .right = r.right, .bottom = r.bottom };
            set_sc(ctx, 1, &sc);
            try self.drawCardVerts(&verts);
            try self.drawSplitCards(s, bg_rgb);
        }
    }

    /// Draw card quarters with blending off (see islandCardVerts).
    fn drawCardVerts(self: *Renderer, verts: []const core.Vertex) !void {
        try self.setLayerTransform(0, 0, 0, 0);
        const ctx = self.ctx orelse return error.NoContext;
        const set_blend = ctx.*.lpVtbl.*.OMSetBlendState orelse return error.D3DBlendMissing;
        var blend_factor: [4]f32 = .{ 0, 0, 0, 0 };
        set_blend(ctx, null, &blend_factor, 0xFFFFFFFF);
        defer if (self.blend) |bl| set_blend(ctx, bl, &blend_factor, 0xFFFFFFFF);
        try self.drawVertices(verts);
    }

    /// The 24 vertices of one card (drawIslandCard), in clip space.
    fn islandCardVerts(self: *const Renderer, card: Island, bg_rgb: u32, verts: *[24]core.Vertex) void {
        const packed_flags: u32 = @min(card.radius_px, 0xFF) | ((card.ground_rgb & 0xFFFFFF) << 8);
        const rgb = if (bg_rgb == 0xFFFFFFFF) 0 else bg_rgb;
        const color: [4]f32 = .{
            @as(f32, @floatFromInt((rgb >> 16) & 0xFF)) / 255.0,
            @as(f32, @floatFromInt((rgb >> 8) & 0xFF)) / 255.0,
            @as(f32, @floatFromInt(rgb & 0xFF)) / 255.0,
            self.opacity,
        };
        const w: f32 = @floatFromInt(self.width);
        const h: f32 = @floatFromInt(self.height);
        const l: f32 = @floatFromInt(card.left_px);
        const t: f32 = @floatFromInt(card.top_px);
        const r: f32 = @floatFromInt(card.right_px);
        const b: f32 = @floatFromInt(card.bottom_px);
        const cx = (l + r) * 0.5;
        const cy = (t + b) * 0.5;
        const half_w = cx - l;
        const half_h = cy - t;
        // Per quarter: x span with the distance to the vertical edge at each
        // end, then the same for y.
        const quarters = [4][8]f32{
            .{ l, cx, 0, half_w, t, cy, 0, half_h },
            .{ cx, r, half_w, 0, t, cy, 0, half_h },
            .{ l, cx, 0, half_w, cy, b, half_h, 0 },
            .{ cx, r, half_w, 0, cy, b, half_h, 0 },
        };
        const marker: f32 = -11.0;
        for (quarters, 0..) |q, i| {
            const x0 = -1.0 + 2.0 * q[0] / w;
            const x1 = -1.0 + 2.0 * q[1] / w;
            const y0 = 1.0 - 2.0 * q[4] / h;
            const y1 = 1.0 - 2.0 * q[5] / h;
            const corners = [6][4]f32{
                .{ x0, y0, q[2], q[6] },
                .{ x1, y0, q[3], q[6] },
                .{ x0, y1, q[2], q[7] },
                .{ x1, y0, q[3], q[6] },
                .{ x1, y1, q[3], q[7] },
                .{ x0, y1, q[2], q[7] },
            };
            for (corners, 0..) |v, j| {
                verts[i * 6 + j] = .{ .position = .{ v[0], v[1] }, .texCoord = .{ marker, v[2] }, .color = color, .grid_id = 0, .deco_flags = packed_flags, .deco_phase = v[3] };
            }
        }
    }

    /// Draw sidebar texture as a full-height strip whose left edge is `x_px`.
    pub fn drawSidebarTexture(self: *Renderer, x_px: i32) !void {
        const sb_width = self.sidebar_strip.width;
        if (sb_width == 0 or self.sidebar_strip.height == 0 or self.width == 0 or self.height == 0) return;
        const w_ratio: f32 = 2.0 * @as(f32, @floatFromInt(sb_width)) / @as(f32, @floatFromInt(self.width));
        const ndc_left: f32 = -1.0 + 2.0 * @as(f32, @floatFromInt(x_px)) / @as(f32, @floatFromInt(self.width));
        try self.drawStripTexture(&self.sidebar_strip, ndc_left, ndc_left + w_ratio, 1.0, -1.0);
    }

    fn dumpInfoQueue(self: *Renderer, tag: []const u8) void {
        const q = self.infoq orelse return;

        const vtbl = q.*.lpVtbl;
        const VtblT = @TypeOf(vtbl.*);

        // required methods
        const get_num = if (@hasField(VtblT, "GetNumStoredMessagesAllowedByRetrievalFilter"))
            @field(vtbl.*, "GetNumStoredMessagesAllowedByRetrievalFilter") orelse return
        else
            return;

        const clear = if (@hasField(VtblT, "ClearStoredMessages"))
            @field(vtbl.*, "ClearStoredMessages") orelse return
        else
            return;

        // optional: GetMessage is missing on some mingw headers
        const get_msg_opt = if (@hasField(VtblT, "GetMessage"))
            @field(vtbl.*, "GetMessage")
        else
            null;

        if (get_msg_opt == null or get_msg_opt.? == null) {
            const n: u64 = get_num(q);
            if (n != 0) {
                if (applog.isEnabled()) {
                    applog.appLog(
                        "[d3d][infoq] {s}: {d} message(s) but GetMessage is not available in this header/toolchain; cannot dump details.\n",
                        .{ tag, n },
                    );
                }
                clear(q);
            }
            return;
        }

        const get_msg = get_msg_opt.?;

        const n: u64 = get_num(q);
        if (n == 0) return;

        if (applog.isEnabled()) applog.appLog("[d3d][infoq] {s}: {d} message(s)\n", .{ tag, n });

        var i: u64 = 0;
        while (i < n) : (i += 1) {
            var len: usize = 0;
            _ = get_msg(q, i, null, &len);
            if (len == 0) continue;

            var tmp_buf: [2048]u8 = undefined;
            if (len > tmp_buf.len) {
                if (applog.isEnabled()) applog.appLog("[d3d][infoq]   msg[{d}] too large (len={d})\n", .{ i, len });
                continue;
            }

            const msg: *c.D3D11_MESSAGE = @ptrCast(@alignCast(&tmp_buf));
            const hr = get_msg(q, i, msg, &len);
            if (c.FAILED(hr)) {
                if (applog.isEnabled()) applog.appLog("[d3d][infoq]   msg[{d}] GetMessage failed hr=0x{x}\n", .{ i, @as(u32, @bitCast(hr)) });
                continue;
            }

            const desc_ptr: [*:0]const u8 = @ptrCast(msg.pDescription);
            // NOTE: Some toolchains don't have Severity as enum, so output as u32
            if (applog.isEnabled()) {
                applog.appLog(
                    "[d3d][infoq]   {d}: sev={d} id={d} {s}\n",
                    .{ i, @as(u32, @bitCast(msg.Severity)), msg.ID, desc_ptr },
                );
            }
        }

        clear(q);
    }

    fn mapDiscard(ctx: *c.ID3D11DeviceContext, res: *c.ID3D11Resource, mapped: *c.D3D11_MAPPED_SUBRESOURCE) c.HRESULT {
        const vtbl = ctx.*.lpVtbl;
        const MapFn = vtbl.*.Map orelse return @as(c.HRESULT, @bitCast(@as(c_long, -1)));
        return MapFn(ctx, res, 0, c.D3D11_MAP_WRITE_DISCARD, 0, mapped);
    }

    fn unmap0(ctx: *c.ID3D11DeviceContext, res: *c.ID3D11Resource) void {
        const vtbl = ctx.*.lpVtbl;
        const UnmapFn = vtbl.*.Unmap orelse return;
        UnmapFn(ctx, res, 0);
    }

    /// Upload `verts` into the renderer's own scratch VB and draw them: the
    /// external-VB helpers with self.vb, so it grows geometrically, keeps the
    /// old buffer on a failed create and flags device loss.
    fn drawVertices(self: *Renderer, verts: []const core.Vertex) !void {
        if (verts.len == 0) return;
        try self.ensureExternalVertexBuffer(&self.vb, &self.vb_bytes, verts.len * @sizeOf(core.Vertex));
        const vb = self.vb orelse return error.NoVB;
        try self.uploadVertsToVB(vb, verts);
        try self.drawVB(vb, verts.len);
    }

    pub fn ensureExternalVertexBuffer(
        self: *Renderer,
        vb_ptr: *?*c.ID3D11Buffer,
        vb_bytes_ptr: *usize,
        need_bytes: usize,
    ) !void {
        if (need_bytes == 0) return;

        // If existing is enough, reuse
        if (vb_ptr.* != null and vb_bytes_ptr.* >= need_bytes) return;

        const current_bytes = if (vb_ptr.* != null) vb_bytes_ptr.* else 0;
        const new_bytes = plannedExternalVertexBufferCapacity(
            current_bytes,
            need_bytes,
        ) orelse return error.VertexBufferTooLarge;
        try self.replaceExternalVertexBuffer(vb_ptr, vb_bytes_ptr, new_bytes);
    }

    pub fn plannedExternalVertexBufferCapacity(current_bytes: usize, need_bytes: usize) ?usize {
        // Per-buffer ceiling, equal to macOS surfaceMaxVertexBufferCapacity.
        // The core's MAX_VERTEX_BYTES_PER_CALLBACK (flush.zig) is a larger
        // nvim-ending backstop. A row above this ceiling is refused before
        // the row-VB budget is consulted and before any D3D call; the caller
        // reports it as a row-VB budget failure. Growth is geometric to avoid
        // a CreateBuffer/Release pair for every small high-water bump.
        const max_buffer_bytes: usize = 256 * 1024 * 1024;
        return render_pipeline_helpers.geometricBufferCapacity(
            current_bytes,
            need_bytes,
            max_buffer_bytes,
        );
    }

    pub fn replaceExternalVertexBuffer(
        self: *Renderer,
        vb_ptr: *?*c.ID3D11Buffer,
        vb_bytes_ptr: *usize,
        new_bytes: usize,
    ) !void {
        if (new_bytes == 0 or new_bytes > 256 * 1024 * 1024) {
            return error.VertexBufferTooLarge;
        }
        const dev = self.device orelse return error.NoDevice;

        var desc: c.D3D11_BUFFER_DESC = std.mem.zeroes(c.D3D11_BUFFER_DESC);
        desc.ByteWidth = @intCast(new_bytes);
        desc.Usage = c.D3D11_USAGE_DYNAMIC;
        desc.BindFlags = c.D3D11_BIND_VERTEX_BUFFER;
        desc.CPUAccessFlags = c.D3D11_CPU_ACCESS_WRITE;

        var buf: ?*c.ID3D11Buffer = null;
        const vtbl = dev.*.lpVtbl;
        const create = vtbl.*.CreateBuffer orelse return error.D3DCreateBufferMissing;

        const hr = create(dev, &desc, null, @ptrCast(&buf));
        if (c.FAILED(hr) or buf == null) {
            if (isDeviceLost(hr)) self.device_lost = true;
            return error.D3DCreateBufferFailed;
        }

        // Publish only after creation succeeds. A transient allocation failure
        // therefore preserves the old VB and its capacity for the full-paint
        // retry path.
        safeRelease(vb_ptr);
        vb_ptr.* = buf;
        vb_bytes_ptr.* = new_bytes;
    }

    /// Caller holds ctx_mu.
    pub fn uploadVertsToVB(
        self: *Renderer,
        vb: *c.ID3D11Buffer,
        verts: []const core.Vertex,
    ) !void {
        self.assertContextLocked();
        if (verts.len == 0) return;

        const ctx = self.ctx orelse return error.NoContext;
        const bytes: usize = verts.len * @sizeOf(core.Vertex);

        var mapped: c.D3D11_MAPPED_SUBRESOURCE = undefined;
        const res: *c.ID3D11Resource = @ptrCast(vb);

        const hr = mapDiscard(ctx, res, &mapped);
        if (c.FAILED(hr)) {
            if (isDeviceLost(hr)) self.device_lost = true;
            return error.D3DMapFailed;
        }

        const dst_ptr: [*]u8 = @ptrCast(mapped.pData);
        const dst: []u8 = dst_ptr[0..bytes];
        const src: []const u8 = std.mem.sliceAsBytes(verts);
        @memcpy(dst, src);

        unmap0(ctx, res);
    }

    /// Caller holds ctx_mu.
    pub fn drawVB(self: *Renderer, vb: *c.ID3D11Buffer, vert_count: usize) !void {
        self.assertContextLocked();
        if (vert_count == 0) return;

        const ctx = self.ctx orelse return error.NoContext;
        const ctx_vtbl = ctx.*.lpVtbl;

        const ia_set_vb = ctx_vtbl.*.IASetVertexBuffers orelse return error.D3DIASetVertexBuffersMissing;

        var stride: c.UINT = @sizeOf(core.Vertex);
        var offset: c.UINT = 0;
        var vbs: [1]?*c.ID3D11Buffer = .{vb};
        const pp_vbs: [*c]?*c.ID3D11Buffer = @ptrCast(&vbs);
        ia_set_vb(ctx, 0, 1, pp_vbs, &stride, &offset);

        const ia_set_top = ctx_vtbl.*.IASetPrimitiveTopology orelse return error.D3DIASetTopologyMissing;
        ia_set_top(ctx, c.D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);

        const draw_fn = ctx_vtbl.*.Draw orelse return error.D3DDrawMissing;
        draw_fn(ctx, @intCast(vert_count), 0);
    }

    /// Draw a fullscreen bg-fill quad clipped by the current scissor rect.
    /// Used for rows with vert_count==0 ("clear row" per core contract).
    /// Lazily creates and caches a 6-vertex VB with the default bg color.
    pub fn drawClearRow(self: *Renderer) !void {
        // Frontend-authored vertices are already in clip space.
        try self.setLayerTransform(0, 0, 0, 0);
        const bg_rgb = self.default_bg_rgb.load(.acquire);
        const need_rebuild = (self.clear_row_vb == null or bg_rgb != self.clear_row_vb_bg);

        if (need_rebuild) {
            // Straight-alpha (non-premultiplied) bg color.
            // Pixel shader applies premultiply(i.col) for UV==(-1,-1) vertices.
            var r_f: f32 = 0;
            var g_f: f32 = 0;
            var b_f: f32 = 0;
            if (bg_rgb != 0xFFFFFFFF) {
                r_f = @as(f32, @floatFromInt((bg_rgb >> 16) & 0xFF)) / 255.0;
                g_f = @as(f32, @floatFromInt((bg_rgb >> 8) & 0xFF)) / 255.0;
                b_f = @as(f32, @floatFromInt(bg_rgb & 0xFF)) / 255.0;
            }
            const col = [4]f32{ r_f, g_f, b_f, self.opacity };
            const verts = [6]core.Vertex{
                .{ .position = .{ -1.0, -1.0 }, .texCoord = .{ -1.0, -1.0 }, .color = col, .grid_id = 1, .deco_flags = 0, .deco_phase = 0 },
                .{ .position = .{ 1.0, -1.0 }, .texCoord = .{ -1.0, -1.0 }, .color = col, .grid_id = 1, .deco_flags = 0, .deco_phase = 0 },
                .{ .position = .{ -1.0, 1.0 }, .texCoord = .{ -1.0, -1.0 }, .color = col, .grid_id = 1, .deco_flags = 0, .deco_phase = 0 },
                .{ .position = .{ -1.0, 1.0 }, .texCoord = .{ -1.0, -1.0 }, .color = col, .grid_id = 1, .deco_flags = 0, .deco_phase = 0 },
                .{ .position = .{ 1.0, -1.0 }, .texCoord = .{ -1.0, -1.0 }, .color = col, .grid_id = 1, .deco_flags = 0, .deco_phase = 0 },
                .{ .position = .{ 1.0, 1.0 }, .texCoord = .{ -1.0, -1.0 }, .color = col, .grid_id = 1, .deco_flags = 0, .deco_phase = 0 },
            };
            if (self.clear_row_vb == null) {
                var dummy_bytes: usize = 0;
                try self.ensureExternalVertexBuffer(&self.clear_row_vb, &dummy_bytes, 6 * @sizeOf(core.Vertex));
            }
            try self.uploadVertsToVB(self.clear_row_vb.?, &verts);
            self.clear_row_vb_bg = bg_rgb;
        }
        try self.drawVB(self.clear_row_vb.?, 6);
    }

    /// drawClearRow with blending OFF: the scissored band becomes exactly
    /// (bg * opacity, opacity) instead of that blended over whatever the row
    /// held before. On a translucent surface every redraw of a row would
    /// otherwise compound its alpha toward opaque (0.5 -> 0.75 -> 0.875 ...),
    /// which is what a layer redrawn every paint did — and a glyph that
    /// vanished (a closed split's separator) would keep showing through.
    pub fn drawClearRowOverwrite(self: *Renderer) !void {
        const ctx = self.ctx orelse return error.NoContext;
        const ctx_vtbl = ctx.*.lpVtbl;
        const set_blend = ctx_vtbl.*.OMSetBlendState orelse return error.D3DBlendMissing;
        var blend_factor: [4]f32 = .{ 0, 0, 0, 0 };
        set_blend(ctx, null, &blend_factor, 0xFFFFFFFF);
        defer if (self.blend) |bl| set_blend(ctx, bl, &blend_factor, 0xFFFFFFFF);
        try self.drawClearRow();
    }

    /// A split islands run-on strip (split_plan.Strip): the rect `x0..x1` x
    /// `y0..y1`, in px of the bound viewport (`vp_w` x `vp_h`), filled with
    /// a grid 1 cell's background `color` exactly as that cell composes: on
    /// a translucent or blurred surface the caller's scissor is reset to the
    /// default bg first (as a root row is), then the colour is blended as a
    /// background quad. Under the caller's scissor; no allocation.
    pub fn drawStripRect(self: *Renderer, x0: f32, y0: f32, x1: f32, y1: f32, vp_w: f32, vp_h: f32, color: [4]f32) !void {
        std.debug.assert(vp_w > 0 and vp_h > 0);
        if (self.opacity < 1.0 or self.blur_enabled) try self.drawClearRowOverwrite();
        try self.setLayerTransform(0, 0, 0, 0);
        const l = -1.0 + 2.0 * x0 / vp_w;
        const r = -1.0 + 2.0 * x1 / vp_w;
        const t = 1.0 - 2.0 * y0 / vp_h;
        const b = 1.0 - 2.0 * y1 / vp_h;
        const corners = [6][2]f32{ .{ l, t }, .{ r, t }, .{ l, b }, .{ r, t }, .{ r, b }, .{ l, b } };
        var verts: [6]core.Vertex = undefined;
        for (&verts, corners) |*v, p| v.* = .{ .position = p, .texCoord = .{ -1.0, 0.0 }, .color = color, .grid_id = 1, .deco_flags = 0, .deco_phase = 0 };
        try self.drawVertices(&verts);
    }

    /// Set viewport and scissor to full window size.
    /// Use this before drawing overlay elements (e.g., scrollbar in "always" mode).
    pub fn setFullViewport(self: *Renderer) void {
        const ctx = self.ctx orelse return;
        const ctx_vtbl = ctx.*.lpVtbl;

        // Viewport
        var vp: c.D3D11_VIEWPORT = .{
            .TopLeftX = 0,
            .TopLeftY = 0,
            .Width = @floatFromInt(self.width),
            .Height = @floatFromInt(self.height),
            .MinDepth = 0,
            .MaxDepth = 1,
        };
        if (ctx_vtbl.*.RSSetViewports) |f| f(ctx, 1, &vp);

        // Scissor
        var sr: c.D3D11_RECT = .{
            .left = 0,
            .top = 0,
            .right = @intCast(self.width),
            .bottom = @intCast(self.height),
        };
        if (ctx_vtbl.*.RSSetScissorRects) |f| f(ctx, 1, &sr);
    }

    /// bindContentViewport with the whole viewport as the scissor.
    /// The viewport alone, at a corner that may lie outside the target.
    pub fn setViewportPx(self: *Renderer, x: i32, y: i32, w: u32, h: u32) void {
        const ctx = self.ctx orelse return;
        var vp: c.D3D11_VIEWPORT = .{ .TopLeftX = @floatFromInt(x), .TopLeftY = @floatFromInt(y), .Width = @floatFromInt(w), .Height = @floatFromInt(h), .MinDepth = 0, .MaxDepth = 1 };
        if (ctx.*.lpVtbl.*.RSSetViewports) |f| f(ctx, 1, &vp);
    }

    pub fn setContentViewport(self: *Renderer, x: u32, y: u32, w: u32, h: u32) void {
        const ctx = self.ctx orelse return;
        bindContentViewport(ctx, x, y, w, h, null);
    }

    /// Bind drawEx's content viewport and its scissor: `dirty` (viewport-
    /// relative) clamped to the viewport, or the whole viewport. D3D11
    /// scissors are render-target absolute, hence the offsets.
    fn bindContentViewport(ctx: *c.ID3D11DeviceContext, x: u32, y: u32, w: u32, h: u32, dirty: ?c.RECT) void {
        const ctx_vtbl = ctx.*.lpVtbl;
        var vp: c.D3D11_VIEWPORT = .{
            .TopLeftX = @floatFromInt(x),
            .TopLeftY = @floatFromInt(y),
            .Width = @floatFromInt(w),
            .Height = @floatFromInt(h),
            .MinDepth = 0,
            .MaxDepth = 1,
        };
        if (ctx_vtbl.*.RSSetViewports) |f| f(ctx, 1, &vp);

        var sr: c.D3D11_RECT = render_pipeline_helpers.contentScissor(c.D3D11_RECT, x, y, w, h, dirty);
        if (ctx_vtbl.*.RSSetScissorRects) |f| f(ctx, 1, &sr);
    }

    /// Build a complete DirectComposition graph and publish it only after every
    /// HRESULT succeeds. The HWNDs use WS_EX_NOREDIRECTIONBITMAP, so accepting a
    /// composition swapchain without a committed visual would create a
    /// permanently blank renderer that otherwise looks initialized.
    fn createDirectComposition(self: *Renderer, sc1: *c.IDXGISwapChain1, dxgi_dev: *c.IDXGIDevice) !void {
        // A device handed in by initWithDevice (another renderer's, same D3D
        // device) serves this HWND's target too; only target and visual are
        // per window.
        var dcomp_dev: ?*IDCompositionDevice = self.dcomp_device;
        self.dcomp_device = null;
        errdefer safeRelease(&dcomp_dev);
        if (dcomp_dev == null) {
            const dcomp_hr = DCompositionCreateDevice(dxgi_dev, &IID_IDCompositionDevice, &dcomp_dev);
            if (c.FAILED(dcomp_hr) or dcomp_dev == null) return error.DCompositionCreateDeviceFailed;
        }

        const vtbl = dcomp_dev.?.lpVtbl;
        var dcomp_target: ?*IDCompositionTarget = null;
        errdefer safeRelease(&dcomp_target);
        const target_hr = vtbl.CreateTargetForHwnd(dcomp_dev.?, self.hwnd, c.TRUE, &dcomp_target);
        if (c.FAILED(target_hr) or dcomp_target == null) return error.DCompositionCreateTargetFailed;

        var dcomp_visual: ?*IDCompositionVisual = null;
        errdefer safeRelease(&dcomp_visual);
        const visual_hr = vtbl.CreateVisual(dcomp_dev.?, &dcomp_visual);
        if (c.FAILED(visual_hr) or dcomp_visual == null) return error.DCompositionCreateVisualFailed;

        const sc_unk: *c.IUnknown = @ptrCast(sc1);
        const content_hr = dcomp_visual.?.lpVtbl.SetContent(dcomp_visual.?, sc_unk);
        if (c.FAILED(content_hr)) return error.DCompositionSetContentFailed;
        const root_hr = dcomp_target.?.lpVtbl.SetRoot(dcomp_target.?, dcomp_visual);
        if (c.FAILED(root_hr)) return error.DCompositionSetRootFailed;
        const commit_hr = vtbl.Commit(dcomp_dev.?);
        if (c.FAILED(commit_hr)) return error.DCompositionCommitFailed;

        self.dcomp_device = dcomp_dev;
        self.dcomp_target = dcomp_target;
        self.dcomp_visual = dcomp_visual;
        dcomp_dev = null;
        dcomp_target = null;
        dcomp_visual = null;
    }

    /// Create the flip-model composition swapchain for `dev` at the
    /// renderer's current size, bind it to a DirectComposition visual, and
    /// publish it on self along with the derived IDXGISwapChain3.
    ///
    /// Every Zonvie HWND carries WS_EX_NOREDIRECTIONBITMAP, so composition is
    /// the only path that can produce a visible renderer -- there is no legacy
    /// HWND fallback, and a failure here fails initialization. The DXGI
    /// device, adapter and factory are transient and released before return;
    /// on failure nothing is left owned.
    ///
    /// Caller keeps the device: createSwapchainOnly reuses one self already
    /// holds, createDeviceAndSwapchain transfers a freshly created one after
    /// this returns.
    fn createCompositionSwapchain(self: *Renderer, dev: *c.ID3D11Device) !void {
        var hr: c.HRESULT = 0;
        var sc1: ?*c.IDXGISwapChain1 = null;
        var sc0: ?*c.IDXGISwapChain = null;
        errdefer safeRelease(&sc1);
        errdefer safeRelease(&sc0);
        var sc1_buf_count: u32 = 3;
        var dxgi_dev: ?*c.IDXGIDevice = null;
        var adapter: ?*c.IDXGIAdapter = null;
        var factory2: ?*c.IDXGIFactory2 = null;
        defer safeRelease(&dxgi_dev);
        defer safeRelease(&adapter);
        defer safeRelease(&factory2);

        const dev_unk: *c.IUnknown = @ptrCast(dev);
        const dev_vtbl = dev_unk.*.lpVtbl;
        const qi = dev_vtbl.*.QueryInterface orelse return error.D3DCreateFailed;

        if (!c.FAILED(qi(dev_unk, &c.IID_IDXGIDevice, @ptrCast(&dxgi_dev))) and dxgi_dev != null) {
            const dxgi_vtbl = dxgi_dev.?.lpVtbl;
            if (dxgi_vtbl.*.GetAdapter) |get_adapter| {
                if (!c.FAILED(get_adapter(dxgi_dev.?, @ptrCast(&adapter))) and adapter != null) {
                    const adap_vtbl = adapter.?.lpVtbl;
                    if (adap_vtbl.*.GetParent) |get_parent| {
                        const parent_hr = get_parent(adapter.?, &c.IID_IDXGIFactory2, @ptrCast(&factory2));
                        if (c.FAILED(parent_hr)) safeRelease(&factory2);
                    }
                }
            }
        }
        dbgLog("[d3d] createCompositionSwapchain: factory2=0x{x}\n", .{if (factory2) |p| @intFromPtr(p) else 0});

        if (factory2 != null) {
            var sd1: c.DXGI_SWAP_CHAIN_DESC1 = std.mem.zeroes(c.DXGI_SWAP_CHAIN_DESC1);
            sd1.Width = self.width;
            sd1.Height = self.height;
            sd1.Format = c.DXGI_FORMAT_B8G8R8A8_UNORM;
            sd1.SampleDesc.Count = 1;
            sd1.BufferUsage = c.DXGI_USAGE_RENDER_TARGET_OUTPUT;
            sd1.BufferCount = 3;
            sd1.SwapEffect = c.DXGI_SWAP_EFFECT_FLIP_SEQUENTIAL;
            sd1.Scaling = c.DXGI_SCALING_STRETCH;
            // Always premultiplied alpha: WS_EX_NOREDIRECTIONBITMAP requires
            // the composition path.
            sd1.AlphaMode = c.DXGI_ALPHA_MODE_PREMULTIPLIED;
            sd1.Flags = c.DXGI_SWAP_CHAIN_FLAG_FRAME_LATENCY_WAITABLE_OBJECT;
            sc1_buf_count = @intCast(sd1.BufferCount);

            const fac_vtbl = factory2.?.lpVtbl;
            if (fac_vtbl.*.CreateSwapChainForComposition) |create_sc_comp| {
                hr = create_sc_comp(factory2.?, @ptrCast(dev), &sd1, null, @ptrCast(&sc1));
                if (applog.isEnabled()) applog.appLog("[d3d] CreateSwapChainForComposition hr=0x{x} sc1=0x{x}\n", .{ @as(u32, @bitCast(hr)), if (sc1) |p| @intFromPtr(p) else 0 });
                if (!c.FAILED(hr) and sc1 != null) {
                    const sc1_vtbl = sc1.?.lpVtbl;
                    if (sc1_vtbl.*.QueryInterface) |sc_qi| {
                        const sc0_hr = sc_qi(sc1.?, &c.IID_IDXGISwapChain, @ptrCast(&sc0));
                        if (c.FAILED(sc0_hr)) safeRelease(&sc0);
                    }
                }
            } else {
                if (applog.isEnabled()) applog.appLog("[d3d] CreateSwapChainForComposition is NULL!\n", .{});
            }
        }

        if (sc1 == null or sc0 == null) return error.D3DCreateFailed;
        const composition_device = dxgi_dev orelse return error.D3DCreateFailed;
        try self.createDirectComposition(sc1.?, composition_device);

        self.swapchain = sc0;
        self.swapchain1 = sc1;
        sc0 = null;
        sc1 = null;
        self.swapchain_buf_count = sc1_buf_count;
        self.swapchain_buf_index = 0;
        self.swapchain3 = null;

        // One queued frame, and the object that says when the next may be
        // drawn. A swapchain without IDXGISwapChain2 keeps the flag (it was
        // created with it) and simply is not waited on.
        self.swapchain_flags = c.DXGI_SWAP_CHAIN_FLAG_FRAME_LATENCY_WAITABLE_OBJECT;
        if (self.frame_latency_waitable) |old| _ = c.CloseHandle(old);
        self.frame_latency_waitable = null;
        self.frame_latency_taken = false;
        if (self.swapchain1.?.lpVtbl.*.QueryInterface) |sc_qi| {
            var sc2: ?*c.IDXGISwapChain2 = null;
            defer safeRelease(&sc2);
            if (!c.FAILED(sc_qi(self.swapchain1.?, &c.IID_IDXGISwapChain2, @ptrCast(&sc2))) and sc2 != null) {
                const sc2_vtbl = sc2.?.lpVtbl;
                if (sc2_vtbl.*.SetMaximumFrameLatency) |set_latency| _ = set_latency(sc2.?, 1);
                if (sc2_vtbl.*.GetFrameLatencyWaitableObject) |get_waitable| {
                    self.frame_latency_waitable = get_waitable(sc2.?);
                }
            }
        }

        if (self.swapchain) |sc0p| {
            const sc0_vtbl = sc0p.*.lpVtbl;
            if (sc0_vtbl.*.QueryInterface) |sc_qi| {
                var sc3: ?*c.IDXGISwapChain3 = null;
                const hr_sc3 = sc_qi(sc0p, &c.IID_IDXGISwapChain3, @ptrCast(&sc3));
                if (applog.isEnabled()) {
                    applog.appLog("[d3d] QI IDXGISwapChain3 hr=0x{x} sc3=0x{x}\n", .{ @as(u32, @bitCast(hr_sc3)), if (sc3) |p| @intFromPtr(p) else 0 });
                }
                if (!c.FAILED(hr_sc3) and sc3 != null) {
                    self.swapchain3 = sc3;
                }
            }
        }
    }

    fn createSwapchainOnly(self: *Renderer) !void {
        var rc: c.RECT = undefined;
        _ = c.GetClientRect(self.hwnd, &rc);
        self.width = @intCast(@max(1, rc.right - rc.left));
        self.height = @intCast(@max(1, rc.bottom - rc.top));

        const dev = self.device;

        // Skip device creation -- jump straight to swap chain.
        // Feature level was determined at device creation time.
        dbgLog("[d3d] createSwapchainOnly: begin (device=0x{x})\n", .{if (dev) |p| @intFromPtr(p) else 0});

        try self.createCompositionSwapchain(dev.?);
    }

    fn createDeviceAndSwapchain(self: *Renderer) !void {
        var rc: c.RECT = undefined;
        _ = c.GetClientRect(self.hwnd, &rc);
        self.width = @intCast(@max(1, rc.right - rc.left));
        self.height = @intCast(@max(1, rc.bottom - rc.top));

        dbgLog("[d3d] init: createDeviceAndSwapchain begin\n", .{});

        var dev: ?*c.ID3D11Device = null;
        var ctx: ?*c.ID3D11DeviceContext = null;
        errdefer safeRelease(&dev);
        errdefer safeRelease(&ctx);
        var fl: u32 = 0;

        var flags: c.UINT = 0;
        const is_debug = (@import("builtin").mode == .Debug);
        if (is_debug) flags |= c.D3D11_CREATE_DEVICE_DEBUG;

        // 1st try (maybe with DEBUG flag)
        var hr: c.HRESULT = c.D3D11CreateDevice(
            null,
            c.D3D_DRIVER_TYPE_HARDWARE,
            null,
            flags,
            null,
            0,
            c.D3D11_SDK_VERSION,
            @ptrCast(&dev),
            @ptrCast(&fl),
            @ptrCast(&ctx),
        );

        // If debug-layer is missing, retry without DEBUG flag
        if ((hr != 0 or dev == null or ctx == null) and is_debug) {
            // A failed COM factory call may still return partial outputs.
            safeRelease(&dev);
            safeRelease(&ctx);

            flags &= ~@as(c.UINT, c.D3D11_CREATE_DEVICE_DEBUG);
            hr = c.D3D11CreateDevice(
                null,
                c.D3D_DRIVER_TYPE_HARDWARE,
                null,
                flags,
                null,
                0,
                c.D3D11_SDK_VERSION,
                @ptrCast(&dev),
                @ptrCast(&fl),
                @ptrCast(&ctx),
            );
        }

        if (hr != 0 or dev == null or ctx == null) {
            dbgLog("[d3d] init: D3D11CreateDevice failed hr=0x{x}\n", .{@as(u32, @bitCast(hr))});
            return error.D3DCreateFailed;
        }
        dbgLog("[d3d] init: D3D11CreateDevice ok dev=0x{x} ctx=0x{x} fl=0x{x}\n", .{ if (dev) |p| @intFromPtr(p) else 0, if (ctx) |p| @intFromPtr(p) else 0, fl });
        self.feature_level = fl;

        // Build the swapchain before transferring the device, so the
        // errdefers above still own dev and ctx if this fails.
        try self.createCompositionSwapchain(dev.?);

        self.device = dev;
        self.ctx = ctx;
        dev = null;
        ctx = null;

        // ★ Added: If Debug layer enabled, get InfoQueue and break on critical messages
        const is_debug2 = (@import("builtin").mode == .Debug);
        if (is_debug2) {
            const unk: *c.IUnknown = @ptrCast(self.device.?);
            const unk_vtbl = unk.*.lpVtbl;
            const qi2 = unk_vtbl.*.QueryInterface orelse return;

            var infoq: ?*c.ID3D11InfoQueue = null;
            var dbg: ?*c.ID3D11Debug = null;

            // Query ID3D11InfoQueue
            if (!c.FAILED(qi2(unk, &c.IID_ID3D11InfoQueue, @ptrCast(&infoq))) and infoq != null) {
                self.infoq = infoq;

                // Break on high severity (will Dump later so visible in logs even without debugger)
                if (infoq.?.lpVtbl.*.SetBreakOnSeverity) |f| {
                    _ = f(infoq.?, c.D3D11_MESSAGE_SEVERITY_CORRUPTION, c.TRUE);
                    _ = f(infoq.?, c.D3D11_MESSAGE_SEVERITY_ERROR, c.TRUE);
                } else if (applog.isEnabled()) {
                    applog.appLog("[d3d] SetBreakOnSeverity unavailable\n", .{});
                }

                if (applog.isEnabled()) applog.appLog("[d3d] InfoQueue enabled\n", .{});
            } else {
                if (applog.isEnabled()) applog.appLog("[d3d] InfoQueue NOT available (debug layer missing?)\n", .{});
            }

            // Query ID3D11Debug (optional: can be used for ReportLiveDeviceObjects)
            if (!c.FAILED(qi2(unk, &c.IID_ID3D11Debug, @ptrCast(&dbg))) and dbg != null) {
                self.dbg = dbg;
                if (applog.isEnabled()) applog.appLog("[d3d] ID3D11Debug available\n", .{});
            }
        }
    }

    fn createBackTargets(self: *Renderer) !void {
        const dev = self.device.?;
        const sc = self.swapchain.?;

        if (self.swapchain_buf_count > MaxSwapchainBuffers) {
            return error.D3DGetBackBufferFailed;
        }

        const vtbl = sc.*.lpVtbl;
        const get_buf = vtbl.*.GetBuffer orelse return error.D3DGetBackBufferFailed;
        var i: u32 = 0;
        while (i < self.swapchain_buf_count) : (i += 1) {
            var bb: ?*c.ID3D11Texture2D = null;
            const pp: *?*anyopaque = @ptrCast(&bb);
            if (applog.isEnabled()) {
                applog.appLog("[d3d] GetBuffer idx={d}\n", .{i});
            }
            const hr = get_buf(sc, i, &c.IID_ID3D11Texture2D, pp);
            if (c.FAILED(hr) or bb == null) return error.D3DGetBackBufferFailed;

            self.bb_texs[@intCast(i)] = bb;
            self.bb_rtvs[@intCast(i)] = null;
        }

        self.bb_tex = self.bb_texs[0];
        self.bb_rtv = null;

        // persistent back buffer texture
        var desc: c.D3D11_TEXTURE2D_DESC = undefined;

        // ID3D11Texture2D::GetDesc (call via vtbl; cimport wrapper may fail on optional fn ptr)
        const tex = self.bb_texs[0].?;
        const tex_vtbl = tex.*.lpVtbl;
        const get_desc = tex_vtbl.*.GetDesc orelse return error.D3DGetBackBufferDescFailed;
        get_desc(tex, &desc);

        if (applog.isEnabled()) {
            applog.appLog(
                "[d3d] bb_desc: {d}x{d} fmt={d} sample={d}/{d} bind=0x{x} usage={d}\n",
                .{ desc.Width, desc.Height, @as(u32, desc.Format), desc.SampleDesc.Count, desc.SampleDesc.Quality, desc.BindFlags, @as(u32, desc.Usage) },
            );
        }

        const dev_vtbl2 = dev.*.lpVtbl;
        const create_rtv2 = dev_vtbl2.*.CreateRenderTargetView orelse return error.D3DCreateBackRTVFailed;

        // Persistent back buffer: reallocated only when the logical size
        // outgrows its capacity, so a live-resize drag reuses it.
        const need_w = @max(desc.Width, self.width);
        const need_h = @max(desc.Height, self.height);
        if (self.back_tex == null or self.back_rtv == null or need_w > self.back_cap_w_px or need_h > self.back_cap_h_px) {
            const cap_w = grownCapacityPx(if (self.back_tex != null) self.back_cap_w_px else 0, need_w);
            const cap_h = grownCapacityPx(if (self.back_tex != null) self.back_cap_h_px else 0, need_h);
            safeRelease(&self.back_rtv);
            safeRelease(&self.back_tex);
            safeRelease(&self.scroll_staging_tex);
            self.back_cap_w_px = 0;
            self.back_cap_h_px = 0;

            desc.Width = cap_w;
            desc.Height = cap_h;
            desc.BindFlags = c.D3D11_BIND_RENDER_TARGET | c.D3D11_BIND_SHADER_RESOURCE;
            desc.Usage = c.D3D11_USAGE_DEFAULT;
            desc.CPUAccessFlags = 0;
            desc.MiscFlags = 0;

            var back: ?*c.ID3D11Texture2D = null;

            // ID3D11Device::CreateTexture2D (call via vtbl; avoids anytype/@ptrCast issues)
            const create_tex2d = dev_vtbl2.*.CreateTexture2D orelse return error.D3DCreateBackTexFailed;

            // Signature: (This, pDesc, pInitialData, ppTexture2D) -> HRESULT
            const hr_back = create_tex2d(dev, &desc, null, @ptrCast(&back));
            if (c.FAILED(hr_back) or back == null) return error.D3DCreateBackTexFailed;

            if (applog.isEnabled()) {
                applog.appLog(
                    "[d3d] back_tex_desc: {d}x{d} fmt={d} sample={d}/{d} bind=0x{x} usage={d}\n",
                    .{ desc.Width, desc.Height, @as(u32, desc.Format), desc.SampleDesc.Count, desc.SampleDesc.Quality, desc.BindFlags, @as(u32, desc.Usage) },
                );
            }

            var back_rtv: ?*c.ID3D11RenderTargetView = null;
            const hr_back_rtv = create_rtv2(
                dev,
                @ptrCast(back.?), // pResource: ID3D11Resource*
                null,
                @ptrCast(&back_rtv),
            );
            if (c.FAILED(hr_back_rtv) or back_rtv == null) {
                safeRelease(&back);
                return error.D3DCreateBackRTVFailed;
            }

            self.back_tex = back;
            self.back_rtv = back_rtv;
            self.back_cap_w_px = cap_w;
            self.back_cap_h_px = cap_h;
        }

        // RTVs on each swapchain buffer — used by drawCustomShaderPass
        // to write shader output directly into the current bb_tex,
        // leaving back_tex untouched so animation frames can keep
        // sampling the original terminal contents instead of feeding
        // the previous shader output back into the shader's input.
        // In flip-model, only buffer 0 is accessible from D3D11, so
        // bb_rtvs[1..] creation returns E_INVALIDARG — not fatal.
        {
            var bi: u32 = 0;
            while (bi < self.swapchain_buf_count) : (bi += 1) {
                const bb_tex_i = self.bb_texs[@intCast(bi)] orelse continue;
                var bb_rtv_i: ?*c.ID3D11RenderTargetView = null;
                const hr_bb = create_rtv2(dev, @ptrCast(bb_tex_i), null, @ptrCast(&bb_rtv_i));
                if (c.FAILED(hr_bb) or bb_rtv_i == null) {
                    if (applog.isEnabled()) applog.appLog("[d3d] bb_rtvs[{d}] create hr=0x{x} (ok for non-0 in flip model)\n", .{ bi, @as(u32, @bitCast(hr_bb)) });
                    continue;
                }
                self.bb_rtvs[@intCast(bi)] = bb_rtv_i;
            }
            self.bb_rtv = self.bb_rtvs[0];
        }
        self.resetBackBufferDamage();
    }

    /// Shift the retained content in back_tex by `dy_px` pixels vertically.
    /// Positive dy_px = content moves down (scroll up / rows_delta < 0).
    /// Negative dy_px = content moves up (scroll down / rows_delta > 0).
    /// Uses a staging texture to avoid overlapping self-copy.
    ///
    /// Returns false if the copy did not run (resource/context missing,
    /// staging texture creation failed, or the shift covers the whole
    /// region). The caller (applyScrollShift, windows/app.zig) must treat
    /// false as "back_tex pixels were never shifted" and redraw the entire
    /// scroll region from current row data — the gap-row expansion it
    /// otherwise computes from the CPU-side accumulated shift only covers
    /// the vacated band, on the assumption this copy succeeded.
    /// Caller holds ctx_mu.
    pub fn scrollBackTex(self: *Renderer, scroll_rect: c.RECT, dy_px: i32) bool {
        self.assertContextLocked();
        if (dy_px == 0) return true;
        const ctx = self.ctx orelse return false;
        const back_tex = self.back_tex orelse return false;
        const dev = self.device orelse return false;

        const w: u32 = self.width;
        const h: u32 = self.height;
        if (w == 0 or h == 0) return false;

        // Reject a degenerate/negative rect BEFORE any @intCast to an
        // unsigned type below — @intCast of a negative i32 is a Zig
        // safety-checked panic, and the previous emptiness check ran too
        // late to prevent it (see MED-5).
        if (scroll_rect.right <= scroll_rect.left or scroll_rect.bottom <= scroll_rect.top) return false;

        // Clamp scroll_rect to texture bounds
        const sr_left: u32 = @intCast(@max(0, scroll_rect.left));
        const sr_top: u32 = @intCast(@max(0, scroll_rect.top));
        const sr_right: u32 = @intCast(@min(@as(i32, @intCast(w)), scroll_rect.right));
        const sr_bottom: u32 = @intCast(@min(@as(i32, @intCast(h)), scroll_rect.bottom));
        if (sr_left >= sr_right or sr_top >= sr_bottom) return false;

        // Source region: the part of scroll_rect that will be preserved after shift
        var src_top: u32 = undefined;
        var src_bottom: u32 = undefined;
        var dst_y: u32 = undefined;

        if (dy_px > 0) {
            // Content moves down: source is top portion, destination is shifted down
            const shift: u32 = @intCast(dy_px);
            if (shift >= sr_bottom - sr_top) return false; // shift larger than region
            src_top = sr_top;
            src_bottom = sr_bottom - shift;
            dst_y = sr_top + shift;
        } else {
            // Content moves up: source is bottom portion, destination is shifted up
            const shift: u32 = @intCast(-dy_px);
            if (shift >= sr_bottom - sr_top) return false;
            src_top = sr_top + shift;
            src_bottom = sr_bottom;
            dst_y = sr_top;
        }

        // Lazy-create staging texture matching back_tex format and capacity;
        // createBackTargets releases it whenever back_tex is reallocated.
        if (self.scroll_staging_tex == null) {
            // Query back_tex format to ensure CopySubresourceRegion compatibility
            var back_desc: c.D3D11_TEXTURE2D_DESC = undefined;
            const back_vtbl = back_tex.*.lpVtbl;
            const get_desc = back_vtbl.*.GetDesc orelse return false;
            get_desc(back_tex, &back_desc);

            var desc: c.D3D11_TEXTURE2D_DESC = std.mem.zeroes(c.D3D11_TEXTURE2D_DESC);
            desc.Width = back_desc.Width;
            desc.Height = back_desc.Height;
            desc.MipLevels = 1;
            desc.ArraySize = 1;
            desc.Format = back_desc.Format;
            desc.SampleDesc.Count = 1;
            desc.Usage = c.D3D11_USAGE_DEFAULT;
            desc.BindFlags = 0; // staging only, no bind needed

            const dev_vtbl = dev.*.lpVtbl;
            const create_tex = dev_vtbl.*.CreateTexture2D orelse return false;
            var staging: ?*c.ID3D11Texture2D = null;
            const hr = create_tex(dev, &desc, null, @ptrCast(&staging));
            if (c.FAILED(hr) or staging == null) return false;
            self.scroll_staging_tex = staging;
        }

        const staging_tex = self.scroll_staging_tex.?;
        const ctx_vtbl = ctx.*.lpVtbl;
        const copy_sub = ctx_vtbl.*.CopySubresourceRegion orelse return false;

        // Step 1: Copy source region from back_tex to staging
        const src_box: c.D3D11_BOX = .{
            .left = sr_left,
            .top = src_top,
            .front = 0,
            .right = sr_right,
            .bottom = src_bottom,
            .back = 1,
        };
        const staging_res: *c.ID3D11Resource = @ptrCast(staging_tex);
        const back_res: *c.ID3D11Resource = @ptrCast(back_tex);
        copy_sub(ctx, staging_res, 0, sr_left, src_top, 0, back_res, 0, &src_box);

        // Step 2: Copy from staging back to back_tex at shifted position
        copy_sub(ctx, back_res, 0, sr_left, dst_y, 0, staging_res, 0, &src_box);

        if (applog.isEnabled()) {
            applog.appLog(
                "[d3d] scrollBackTex dy={d} src_top={d} src_bot={d} dst_y={d} rect=({d},{d},{d},{d})\n",
                .{ dy_px, src_top, src_bottom, dst_y, sr_left, sr_top, sr_right, sr_bottom },
            );
        }
        return true;
    }

    /// Whether back_tex currently contains a scrollbar overlay with a saved
    /// clean underlay. Callers use this to keep a fade-out-to-zero paint from
    /// taking the no-damage early return before the final restore.
    pub fn hasScrollbarUnderlay(self: *const Renderer) bool {
        for (self.scrollbar_underlays) |u| if (u.state.valid) return true;
        return false;
    }

    pub const ScrollbarUnderlay = struct {
        tex: ?*c.ID3D11Texture2D = null,
        rect: c.RECT = std.mem.zeroes(c.RECT),
        state: render_pipeline_helpers.ScrollbarUnderlayState = .{},
    };
    pub const ScrollbarAxis = render_pipeline_helpers.ScrollbarAxis;

    /// restoreScrollbarUnderlay for both bars, indexed by ScrollbarAxis.
    /// Post: no slot is valid, also on an error: each bar's restore is
    /// attempted whatever the other's outcome, and a failed one drops its
    /// slot.
    pub fn restoreScrollbarUnderlays(self: *Renderer) ![2]?c.RECT {
        const horizontal = self.restoreScrollbarUnderlay(.horizontal);
        const vertical = try self.restoreScrollbarUnderlay(.vertical);
        return .{ vertical, try horizontal };
    }

    /// Restore the clean pixels saved before the previous draw of `axis`'s
    /// scrollbar. The returned rectangle must be included in the next present
    /// damage. Caller must hold lockContext().
    pub fn restoreScrollbarUnderlay(self: *Renderer, axis: ScrollbarAxis) !?c.RECT {
        self.assertContextLocked();
        const u = &self.scrollbar_underlays[@intFromEnum(axis)];
        if (!u.state.valid) return null;
        errdefer {
            safeRelease(&u.tex);
            u.state.resourceFailed();
        }

        const ctx = self.ctx orelse return error.ScrollbarUnderlayRestoreFailed;
        const back_tex = self.back_tex orelse return error.ScrollbarUnderlayRestoreFailed;
        const scratch = u.tex orelse return error.ScrollbarUnderlayRestoreFailed;
        const back_rtv = self.back_rtv orelse return error.ScrollbarUnderlayRestoreFailed;
        const rect = u.rect;
        if (rect.left < 0 or rect.top < 0 or rect.right <= rect.left or rect.bottom <= rect.top) {
            return error.ScrollbarUnderlayRestoreFailed;
        }

        const rect_w: u32 = @intCast(rect.right - rect.left);
        const rect_h: u32 = @intCast(rect.bottom - rect.top);
        if (rect_w != u.state.width or
            rect_h != u.state.height)
        {
            return error.ScrollbarUnderlayRestoreFailed;
        }
        if (rect.right > @as(i32, @intCast(self.width)) or
            rect.bottom > @as(i32, @intCast(self.height)))
        {
            return error.ScrollbarUnderlayRestoreFailed;
        }

        const ctx_vtbl = ctx.*.lpVtbl;
        const copy_sub = ctx_vtbl.*.CopySubresourceRegion orelse
            return error.ScrollbarUnderlayRestoreFailed;
        const om_set_rt = ctx_vtbl.*.OMSetRenderTargets orelse
            return error.ScrollbarUnderlayRestoreFailed;

        // back_tex may still be bound from the preceding paint. Explicitly
        // unbind it around the copy to avoid an RTV/copy-resource hazard.
        om_set_rt(ctx, 0, null, null);
        defer {
            var rtvs: [1]?*c.ID3D11RenderTargetView = .{back_rtv};
            om_set_rt(ctx, 1, @ptrCast(&rtvs), null);
        }

        const src_box: c.D3D11_BOX = .{
            .left = 0,
            .top = 0,
            .front = 0,
            .right = rect_w,
            .bottom = rect_h,
            .back = 1,
        };
        const dst_res: *c.ID3D11Resource = @ptrCast(back_tex);
        const src_res: *c.ID3D11Resource = @ptrCast(scratch);
        copy_sub(ctx, dst_res, 0, @intCast(rect.left), @intCast(rect.top), 0, src_res, 0, &src_box);
        u.state.restored();
        return rect;
    }

    /// Save the clean back_tex pixels that the next alpha-blended draw of
    /// `axis`'s scrollbar will cover. The texture is narrow and retained
    /// across fade ticks; it is recreated only when the track geometry
    /// changes. Caller must hold lockContext(), must restore the bar's prior
    /// underlay before capturing again, and must capture every bar it draws
    /// before drawing any, so no capture holds another bar's pixels.
    pub fn captureScrollbarUnderlay(self: *Renderer, axis: ScrollbarAxis, raw_rect: c.RECT) !?c.RECT {
        self.assertContextLocked();
        const u = &self.scrollbar_underlays[@intFromEnum(axis)];
        if (u.state.valid) {
            return error.ScrollbarUnderlayAlreadyValid;
        }

        const rect = BackDamage.clampRect(raw_rect, self.width, self.height) orelse return null;
        const rect_w: u32 = @intCast(rect.right - rect.left);
        const rect_h: u32 = @intCast(rect.bottom - rect.top);
        errdefer {
            safeRelease(&u.tex);
            u.state.resourceFailed();
        }

        const ctx = self.ctx orelse return error.ScrollbarUnderlayCaptureFailed;
        const back_tex = self.back_tex orelse return error.ScrollbarUnderlayCaptureFailed;
        const back_rtv = self.back_rtv orelse return error.ScrollbarUnderlayCaptureFailed;
        const dev = self.device orelse return error.ScrollbarUnderlayCaptureFailed;

        const geometry_changed = u.state.geometryChanged(rect_w, rect_h);
        if (u.tex == null or geometry_changed) {
            safeRelease(&u.tex);
            u.state.resourceFailed();

            var back_desc: c.D3D11_TEXTURE2D_DESC = undefined;
            const get_desc = back_tex.*.lpVtbl.*.GetDesc orelse
                return error.ScrollbarUnderlayCaptureFailed;
            get_desc(back_tex, &back_desc);

            var desc: c.D3D11_TEXTURE2D_DESC = std.mem.zeroes(c.D3D11_TEXTURE2D_DESC);
            desc.Width = rect_w;
            desc.Height = rect_h;
            desc.MipLevels = 1;
            desc.ArraySize = 1;
            desc.Format = back_desc.Format;
            desc.SampleDesc.Count = 1;
            desc.Usage = c.D3D11_USAGE_DEFAULT;
            desc.BindFlags = 0;

            const create_tex = dev.*.lpVtbl.*.CreateTexture2D orelse
                return error.ScrollbarUnderlayCaptureFailed;
            var scratch: ?*c.ID3D11Texture2D = null;
            const hr = create_tex(dev, &desc, null, @ptrCast(&scratch));
            if (c.FAILED(hr) or scratch == null) {
                if (isDeviceLost(hr)) self.device_lost = true;
                if (applog.isEnabled()) applog.appLog(
                    "[d3d] scrollbar underlay allocation failed {d}x{d} hr=0x{x}\n",
                    .{ rect_w, rect_h, @as(u32, @bitCast(hr)) },
                );
                return error.ScrollbarUnderlayCaptureFailed;
            }
            u.tex = scratch;
        }

        const scratch = u.tex orelse
            return error.ScrollbarUnderlayCaptureFailed;
        const ctx_vtbl = ctx.*.lpVtbl;
        const copy_sub = ctx_vtbl.*.CopySubresourceRegion orelse
            return error.ScrollbarUnderlayCaptureFailed;
        const om_set_rt = ctx_vtbl.*.OMSetRenderTargets orelse
            return error.ScrollbarUnderlayCaptureFailed;

        om_set_rt(ctx, 0, null, null);
        defer {
            var rtvs: [1]?*c.ID3D11RenderTargetView = .{back_rtv};
            om_set_rt(ctx, 1, @ptrCast(&rtvs), null);
        }

        const src_box: c.D3D11_BOX = .{
            .left = @intCast(rect.left),
            .top = @intCast(rect.top),
            .front = 0,
            .right = @intCast(rect.right),
            .bottom = @intCast(rect.bottom),
            .back = 1,
        };
        const dst_res: *c.ID3D11Resource = @ptrCast(scratch);
        const src_res: *c.ID3D11Resource = @ptrCast(back_tex);
        copy_sub(ctx, dst_res, 0, 0, 0, 0, src_res, 0, &src_box);
        u.rect = rect;
        u.state.captured(rect_w, rect_h);
        return rect;
    }

    fn ensureGlowTextures(self: *Renderer) void {
        if (self.glow_extract_tex != null and self.width <= self.glow_cap_w_px and self.height <= self.glow_cap_h_px) return;
        const cap_w = grownCapacityPx(if (self.glow_extract_tex != null) self.glow_cap_w_px else 0, self.width);
        const cap_h = grownCapacityPx(if (self.glow_extract_tex != null) self.glow_cap_h_px else 0, self.height);
        // Texture extents only; level_count is the radius's and is read from
        // the logical plan each frame.
        const chain = core.glow_chain.plan(cap_w, cap_h, self.glow_radius_scale);
        const hw = chain.half_w_px;
        const hh = chain.half_h_px;
        self.glow_cap_w_px = 0;
        self.glow_cap_h_px = 0;

        // Release old textures
        safeRelease(&self.glow_extract_srv);
        safeRelease(&self.glow_extract_rtv);
        safeRelease(&self.glow_extract_tex);
        for (&self.glow_mip_srv) |*s| safeRelease(s);
        for (&self.glow_mip_rtv) |*r| safeRelease(r);
        for (&self.glow_mip_tex) |*t| safeRelease(t);

        const dev = self.device orelse return;
        const fmt = c.DXGI_FORMAT_R8G8B8A8_UNORM;
        const bind = c.D3D11_BIND_RENDER_TARGET | c.D3D11_BIND_SHADER_RESOURCE;

        // Extract texture at 1/2 resolution, then the mips, sized by the same
        // plan the passes are driven from. Published only when all exist.
        var extract = createTex2D(dev, hw, hh, fmt, bind) orelse return;
        var mips: [core.glow_chain.mip_count]Tex2D = undefined;
        for (0..core.glow_chain.mip_count) |i| {
            mips[i] = createTex2D(dev, chain.mip_w_px[i], chain.mip_h_px[i], fmt, bind) orelse {
                extract.release();
                for (mips[0..i]) |*m| m.release();
                return;
            };
        }
        self.glow_extract_tex = extract.tex;
        self.glow_extract_rtv = extract.rtv;
        self.glow_extract_srv = extract.srv;
        for (mips, 0..) |m, i| {
            self.glow_mip_tex[i] = m.tex;
            self.glow_mip_rtv[i] = m.rtv;
            self.glow_mip_srv[i] = m.srv;
        }

        self.glow_cap_w_px = cap_w;
        self.glow_cap_h_px = cap_h;
    }

    /// Ensure a scratch texture of back_tex's format exists,
    /// so the custom shader pass can sample a stable copy of `back_tex`
    /// while writing back into `back_rtv` (reading and writing the same
    /// resource is disallowed in D3D11).
    ///
    /// Scratch, pong and feedback stay exactly the logical size, not
    /// capacity: the core's shader bridge samples them over the whole
    /// [0,1] UV range, so a larger texture would show its stale margin.
    fn ensureCustomShaderScratch(self: *Renderer) void {
        if (self.custom_shader_scratch_tex != null and self.custom_shader_scratch_w == self.width and self.custom_shader_scratch_h == self.height) return;

        safeRelease(&self.custom_shader_scratch_srv);
        safeRelease(&self.custom_shader_scratch_tex);

        const dev = self.device orelse return;
        const back = self.back_tex orelse return;

        // Inherit size/format from back_tex.
        var back_desc: c.D3D11_TEXTURE2D_DESC = undefined;
        const back_vtbl = back.*.lpVtbl;
        const get_desc = back_vtbl.*.GetDesc orelse return;
        get_desc(back, &back_desc);

        const scratch = createTex2D(dev, self.width, self.height, back_desc.Format, c.D3D11_BIND_SHADER_RESOURCE) orelse return;
        self.custom_shader_scratch_tex = scratch.tex;
        self.custom_shader_scratch_srv = scratch.srv;
        self.custom_shader_scratch_w = self.width;
        self.custom_shader_scratch_h = self.height;
    }

    /// Ensure two ping-pong textures (render-target + shader-resource
    /// bound) matching back_tex's size/format exist. Only needed when
    /// the custom shader chain has more than one pass.
    fn ensureCustomShaderPong(self: *Renderer) void {
        if (self.custom_shader_pong_tex[0] != null and self.custom_shader_pong_tex[1] != null and self.custom_shader_pong_w == self.width and self.custom_shader_pong_h == self.height) return;

        for (&self.custom_shader_pong_srv) |*s| safeRelease(s);
        for (&self.custom_shader_pong_rtv) |*r| safeRelease(r);
        for (&self.custom_shader_pong_tex) |*t| safeRelease(t);

        const dev = self.device orelse return;
        const back = self.back_tex orelse return;

        var back_desc: c.D3D11_TEXTURE2D_DESC = undefined;
        const back_vtbl = back.*.lpVtbl;
        const get_desc = back_vtbl.*.GetDesc orelse return;
        get_desc(back, &back_desc);

        const bind = c.D3D11_BIND_RENDER_TARGET | c.D3D11_BIND_SHADER_RESOURCE;
        var pong: [2]Tex2D = undefined;
        for (0..2) |i| {
            pong[i] = createTex2D(dev, self.width, self.height, back_desc.Format, bind) orelse {
                for (pong[0..i]) |*p| p.release();
                return;
            };
        }
        for (pong, 0..) |p, i| {
            self.custom_shader_pong_tex[i] = p.tex;
            self.custom_shader_pong_srv[i] = p.srv;
            self.custom_shader_pong_rtv[i] = p.rtv;
        }
        self.custom_shader_pong_w = self.width;
        self.custom_shader_pong_h = self.height;
    }

    /// Allocate the feedback pair used to expose iPrevFrame. Same
    /// size/format contract as ensureCustomShaderPong.
    fn ensureFeedbackTextures(self: *Renderer) void {
        if (self.feedback_tex[0] != null and self.feedback_tex[1] != null and
            self.feedback_w == self.width and self.feedback_h == self.height) return;

        self.releaseFeedbackTextures();

        const dev = self.device orelse return;
        const back = self.back_tex orelse return;

        var back_desc: c.D3D11_TEXTURE2D_DESC = undefined;
        const back_vtbl = back.*.lpVtbl;
        const get_desc = back_vtbl.*.GetDesc orelse return;
        get_desc(back, &back_desc);

        var td: c.D3D11_TEXTURE2D_DESC = std.mem.zeroes(c.D3D11_TEXTURE2D_DESC);
        td.Width = self.width;
        td.Height = self.height;
        td.MipLevels = 1;
        td.ArraySize = 1;
        td.Format = back_desc.Format;
        td.SampleDesc.Count = 1;
        td.Usage = c.D3D11_USAGE_DEFAULT;
        td.BindFlags = c.D3D11_BIND_RENDER_TARGET | c.D3D11_BIND_SHADER_RESOURCE;

        const dev_vtbl = dev.*.lpVtbl;
        const create_tex = dev_vtbl.*.CreateTexture2D orelse return;
        const create_srv = dev_vtbl.*.CreateShaderResourceView orelse return;
        const create_rtv = dev_vtbl.*.CreateRenderTargetView orelse return;

        var i: usize = 0;
        while (i < 2) : (i += 1) {
            var tex: ?*c.ID3D11Texture2D = null;
            if (c.FAILED(create_tex(dev, &td, null, &tex)) or tex == null) {
                self.releaseFeedbackTextures();
                return;
            }
            var srv_i: ?*c.ID3D11ShaderResourceView = null;
            if (c.FAILED(create_srv(dev, @ptrCast(tex.?), null, &srv_i)) or srv_i == null) {
                safeRelease(&tex);
                self.releaseFeedbackTextures();
                return;
            }
            var rtv_i: ?*c.ID3D11RenderTargetView = null;
            if (c.FAILED(create_rtv(dev, @ptrCast(tex.?), null, &rtv_i)) or rtv_i == null) {
                safeRelease(&srv_i);
                safeRelease(&tex);
                self.releaseFeedbackTextures();
                return;
            }
            self.feedback_tex[i] = tex;
            self.feedback_srv[i] = srv_i;
            self.feedback_rtv[i] = rtv_i;
        }
        self.feedback_w = self.width;
        self.feedback_h = self.height;
        self.feedback_index = 0;
        self.feedback_primed = false;
    }

    fn releaseBelowFloats(self: *Renderer) void {
        self.below_floats.release();
        self.below_floats_w = 0;
        self.below_floats_h = 0;
        self.below_floats_valid = false;
        safeRelease(&self.below_floats_vb);
        self.below_floats_vb_bytes = 0;
    }

    /// Draw `verts` from the below-floats scratch buffer (see
    /// below_floats_vb) under the transform and scissor already set.
    pub fn drawBelowFloatsVerts(self: *Renderer, verts: []const core.Vertex) !void {
        if (verts.len == 0) return;
        try self.ensureExternalVertexBuffer(&self.below_floats_vb, &self.below_floats_vb_bytes, verts.len * @sizeOf(core.Vertex));
        const vb = self.below_floats_vb orelse return error.NoBelowFloatsVB;
        try self.uploadVertsToVB(vb, verts);
        try self.drawVB(vb, verts.len);
    }

    /// Point the row pipeline at `below_floats` for the caller's redraw of
    /// the surface without its floats. Seeds it with back_tex (so the chrome
    /// matches iChannel0) and overwrites `content` with the default bg, which
    /// the caller then repaints. False, with back_rtv still bound, when no
    /// running shader reads iBelowFloats or the target is unavailable; after
    /// true the caller must call endBelowFloats.
    pub fn beginBelowFloats(self: *Renderer, content: c.D3D11_RECT) bool {
        // custom_shader_pipelines is exactly the chain drawCustomShaderPass
        // runs for this surface (each window's renderer holds its own).
        if (!self.shader_wants_below_floats or self.custom_shader_pipelines.items.len == 0) return false;
        self.below_floats_valid = false;
        const ctx = self.ctx orelse return false;
        const ctx_vtbl = ctx.*.lpVtbl;
        const back = self.back_tex orelse return false;
        if (self.below_floats.tex == null or self.below_floats_w != self.width or self.below_floats_h != self.height) {
            self.releaseBelowFloats();
            const dev = self.device orelse return false;
            var back_desc: c.D3D11_TEXTURE2D_DESC = undefined;
            const get_desc = back.*.lpVtbl.*.GetDesc orelse return false;
            get_desc(back, &back_desc);
            self.below_floats = createTex2D(dev, self.width, self.height, back_desc.Format, c.D3D11_BIND_RENDER_TARGET | c.D3D11_BIND_SHADER_RESOURCE) orelse return false;
            self.below_floats_w = self.width;
            self.below_floats_h = self.height;
        }
        const set_rtvs = ctx_vtbl.*.OMSetRenderTargets orelse return false;
        const copy_sub = ctx_vtbl.*.CopySubresourceRegion orelse return false;
        const set_sc = ctx_vtbl.*.RSSetScissorRects orelse return false;
        const get_sc = ctx_vtbl.*.RSGetScissorRects orelse return false;
        self.below_floats_saved_sc_n = 1;
        get_sc(ctx, &self.below_floats_saved_sc_n, &self.below_floats_saved_sc);
        // Unbound before the copy, as drawCustomShaderPass does.
        set_rtvs(ctx, 0, null, null);
        const box: c.D3D11_BOX = .{ .left = 0, .top = 0, .front = 0, .right = self.width, .bottom = self.height, .back = 1 };
        copy_sub(ctx, @ptrCast(self.below_floats.tex.?), 0, 0, 0, 0, @ptrCast(back), 0, &box);
        var rtvs: [1]?*c.ID3D11RenderTargetView = .{self.below_floats.rtv};
        set_rtvs(ctx, 1, &rtvs[0], null);
        var sc = content;
        set_sc(ctx, 1, &sc);
        self.drawClearRowOverwrite() catch {
            self.endBelowFloats(false);
            return false;
        };
        return true;
    }

    /// Rebind back_rtv and restore the scissor after beginBelowFloats
    /// returned true. `complete`: every row landed, so the chain may sample
    /// the target; otherwise it binds null at t6.
    pub fn endBelowFloats(self: *Renderer, complete: bool) void {
        self.below_floats_valid = complete;
        const ctx = self.ctx orelse return;
        const vt = ctx.*.lpVtbl;
        const set_rtvs = vt.*.OMSetRenderTargets orelse return;
        var rtvs: [1]?*c.ID3D11RenderTargetView = .{self.back_rtv};
        set_rtvs(ctx, 1, &rtvs[0], null);
        if (vt.*.RSSetScissorRects) |set_sc| set_sc(ctx, self.below_floats_saved_sc_n, &self.below_floats_saved_sc);
    }

    /// Whether this surface has to be drawn again without any change from
    /// Neovim: its whole-surface chain or one of its window chains reads a
    /// time-varying uniform.
    pub fn needsAnimation(self: *const Renderer) bool {
        return self.any_custom_shader_needs_animation or self.window_chains_need_animation;
    }

    /// Report that the surface has `count` of what `limit` bounds
    /// (frontend_rules.windowChainLimitNote): the log says so once each time
    /// the limit is passed.
    pub fn noteWindowChainLimit(self: *Renderer, limit: core.frontend_rules.WindowChainLimit, count: usize) void {
        var buf: [128]u8 = undefined;
        if (core.frontend_rules.windowChainLimitNote(&self.window_chain_limit_logged, limit, count, &buf)) |line| {
            applog.appLog("{s}\n", .{line});
        }
    }

    /// UI thread, ctx_mu held. Makes, resizes and drops window-chain states
    /// so that there is exactly one per `wanted` entry whose chain is
    /// compiled (macOS SurfaceWindowChains.reconcile). Creates textures only
    /// for a new state, a new size, a chain that gained a second pass or
    /// began to read iPrevFrame or the edit inputs, and the frame copy and
    /// background texel for the first state. A want whose textures cannot be
    /// made gets no state: that window is drawn as it is without a chain.
    /// `kinds[i]` says what `wanted[i]`'s window is: a float's chain gets the
    /// frame under the window as iBelowFloats when it reads it, and a
    /// translucent window's result is laid over that frame.
    /// With no state before and none wanted it does nothing.
    pub fn reconcileWindowChains(self: *Renderer, wanted: []const WindowChainWant, kinds: []const WindowChainKind) void {
        std.debug.assert(wanted.len == kinds.len);
        std.debug.assert(!self.window_stage_open);
        if (self.window_chain_count == 0 and wanted.len == 0) return;
        const dev = self.device orelse return;
        const back = self.back_tex orelse return;
        var back_desc: c.D3D11_TEXTURE2D_DESC = undefined;
        const get_desc = back.*.lpVtbl.*.GetDesc orelse return;
        get_desc(back, &back_desc);
        const fmt = back_desc.Format;
        const rt_sr = c.D3D11_BIND_RENDER_TARGET | c.D3D11_BIND_SHADER_RESOURCE;

        var next: [max_window_chains]WindowChain = undefined;
        var n: usize = 0;
        var taken: [max_window_chains]bool = @splat(false);
        var any_below = false;
        var animate = false;
        // The core assigns at most max_window_chains windows, so every want
        // has a slot.
        std.debug.assert(wanted.len <= max_window_chains);
        for (wanted, kinds) |want, kind| {
            if (n == max_window_chains) break;
            const ci = self.findNamedChain(want.name) orelse continue;
            const chain = &self.named_chains.items[ci];
            if (chain.pipelines.items.len == 0 or want.name.len > core.SHADER_NAME_MAX) continue;
            var st: WindowChain = .{ .grid_id = want.grid_id };
            for (self.window_chains[0..self.window_chain_count], 0..) |*old, k| {
                if (!taken[k] and old.grid_id == want.grid_id) {
                    st = old.*;
                    taken[k] = true;
                    break;
                }
            }
            // One line each time the window's input and output are made, on
            // every frontend; the textures a chain's needs add log nothing.
            const sized = st.input.tex == null or st.w != want.w or st.h != want.h or st.format != fmt;
            if (sized) {
                st.releaseSized();
                st.input = createTex2D(dev, want.w, want.h, fmt, rt_sr) orelse .{};
                st.output = createTex2D(dev, want.w, want.h, fmt, rt_sr) orelse .{};
                st.w = want.w;
                st.h = want.h;
                st.format = fmt;
            }
            const needs = core.frontend_rules.windowChainNeeds(.{
                .passes = chain.pipelines.items.len,
                .uses_prev_frame = chain.uses_prev_frame,
                .uses_below_floats = chain.uses_below_floats,
                .uses_edit_inputs = chain.uses_edit_inputs,
            }, kind, want.cols, want.rows);
            if (!needs.pong) {
                for (&st.pong) |*t| t.release();
            } else if (st.pong[0].tex == null or st.pong[1].tex == null) {
                for (&st.pong) |*t| t.* = createTex2D(dev, st.w, st.h, fmt, rt_sr) orelse .{};
            }
            if (!needs.feedback) {
                for (&st.feedback) |*t| t.release();
                st.feedback_primed = false;
            } else if (st.feedback[0].tex == null or st.feedback[1].tex == null) {
                for (&st.feedback) |*t| t.* = createTex2D(dev, st.w, st.h, fmt, rt_sr) orelse .{};
                st.feedback_index = 0;
                st.feedback_primed = false;
            }
            st.is_float = kind.is_float;
            st.translucent = kind.translucent;
            if (needs.paste_over_below) self.ensureWindowPastePs(dev);
            if (!needs.below) {
                st.below.release();
            } else if (st.below.tex == null) {
                st.below = createTex2D(dev, st.w, st.h, fmt, rt_sr) orelse .{};
            }
            if (!needs.cells) {
                st.releaseCells(self.alloc);
            } else if (st.cell_age.tex == null or st.cell_cols != want.cols or st.cell_rows != want.rows) {
                st.releaseCells(self.alloc);
                const cells = @as(usize, want.cols) * want.rows;
                if (self.alloc.alloc(f32, cells)) |buf| {
                    @memset(buf, 0);
                    st.row_offsets_px = buf;
                    // Without it the state keeps reading the store at draw.
                    st.cell_age_snap = self.alloc.alloc(f32, cells) catch &.{};
                    st.cell_age = createTex2D(dev, want.cols, want.rows, c.DXGI_FORMAT_R32_FLOAT, c.D3D11_BIND_SHADER_RESOURCE) orelse .{};
                    st.row_offset = createTex2D(dev, want.cols, want.rows, c.DXGI_FORMAT_R32_FLOAT, c.D3D11_BIND_SHADER_RESOURCE) orelse .{};
                    st.cell_cols = want.cols;
                    st.cell_rows = want.rows;
                    st.cell_age_fresh = true;
                    st.row_offsets_dirty = true;
                } else |_| {}
            }
            const ready = st.input.rtv != null and st.output.rtv != null and
                (!needs.pong or (st.pong[0].rtv != null and st.pong[1].rtv != null)) and
                (!needs.feedback or (st.feedback[0].rtv != null and st.feedback[1].rtv != null)) and
                (!needs.below or st.below.rtv != null) and
                (!needs.paste_over_below or self.ps_window_paste != null) and
                (!needs.cells or (st.cell_age.srv != null and st.row_offset.srv != null));
            if (sized) applog.appLog("[WindowChain] grid={d} textures {d}x{d}\n", .{ st.grid_id, st.w, st.h });
            if (!ready) {
                // Without its textures the window is drawn as it is without
                // a chain; the next reconcile tries again.
                if (st.cell_age.tex != null) if (self.cell_age) |stores| stores.drop(st.grid_id);
                st.release(self.alloc);
                continue;
            }
            if (st.name_len == 0 or st.generation != chain.generation or !std.mem.eql(u8, st.name(), want.name)) {
                @memcpy(st.name_buf[0..want.name.len], want.name);
                st.name_len = want.name.len;
                st.generation = chain.generation;
                // Another chain's output is not this chain's previous frame.
                st.feedback_primed = false;
                applog.appLog("[WindowChain] grid={d} chain='{s}' gen={d} attached\n", .{ st.grid_id, want.name, chain.generation });
            }
            st.chain_index = ci;
            // What a kept state holds, exactly: the run and the paste read
            // these without asking the chain again.
            std.debug.assert(st.w == want.w and st.h == want.h and st.format == fmt);
            std.debug.assert(st.input.rtv != null and st.input.srv != null and st.output.rtv != null);
            std.debug.assert((st.below.tex != null) == needs.below);
            std.debug.assert((st.pong[0].tex != null) == needs.pong and (st.pong[1].tex != null) == needs.pong);
            std.debug.assert((st.feedback[0].tex != null) == needs.feedback and (st.feedback[1].tex != null) == needs.feedback);
            std.debug.assert((st.cell_age.tex != null) == needs.cells);
            std.debug.assert(!needs.paste_over_below or self.ps_window_paste != null);
            any_below = any_below or chain.uses_below_floats;
            animate = animate or chain.needs_animation;
            next[n] = st;
            n += 1;
        }
        for (self.window_chains[0..self.window_chain_count], 0..) |*old, k| {
            if (taken[k]) continue;
            applog.appLog("[WindowChain] grid={d} detached\n", .{old.grid_id});
            // The window's iCellAge store goes with its chain.
            if (old.cell_age.tex != null) if (self.cell_age) |stores| stores.drop(old.grid_id);
            old.release(self.alloc);
        }
        @memcpy(self.window_chains[0..n], next[0..n]);
        for (self.window_chains[n..]) |*s| s.* = .{};
        self.window_chain_count = n;
        self.window_chains_need_animation = animate;

        if (n == 0) {
            self.window_composite.release();
            self.window_composite_w = 0;
            self.window_composite_h = 0;
            self.window_composite_valid = false;
            self.window_chain_bg.release();
            self.window_chain_bg_rgba = .{ -1, -1, -1, -1 };
            self.window_frame_uniforms_pending = false;
            return;
        }
        if (self.window_composite.tex == null or self.window_composite_w != self.width or self.window_composite_h != self.height) {
            self.window_composite.release();
            self.window_composite_valid = false;
            self.window_composite = createTex2D(dev, self.width, self.height, fmt, rt_sr) orelse .{};
            self.window_composite_w = if (self.window_composite.rtv != null) self.width else 0;
            self.window_composite_h = if (self.window_composite.rtv != null) self.height else 0;
        }
        if (!any_below) {
            self.window_chain_bg.release();
            self.window_chain_bg_rgba = .{ -1, -1, -1, -1 };
        } else if (self.window_chain_bg.tex == null) {
            self.window_chain_bg = createTex2D(dev, 1, 1, c.DXGI_FORMAT_R32G32B32A32_FLOAT, c.D3D11_BIND_SHADER_RESOURCE) orelse .{};
            self.window_chain_bg_rgba = .{ -1, -1, -1, -1 };
        }
        _ = self.ensureShaderUniformsCb();
    }

    /// Every window-chain state and the textures the stage shares. Device
    /// loss and deinit; the stores they read stay.
    pub fn releaseWindowChains(self: *Renderer) void {
        for (self.window_chains[0..self.window_chain_count]) |*s| s.release(self.alloc);
        for (&self.window_chains) |*s| s.* = .{};
        self.window_chain_count = 0;
        self.window_chains_need_animation = false;
        self.window_composite.release();
        self.window_composite_w = 0;
        self.window_composite_h = 0;
        self.window_composite_valid = false;
        self.window_chain_bg.release();
        self.window_chain_bg_rgba = .{ -1, -1, -1, -1 };
        self.window_frame_uniforms_pending = false;
    }

    /// The state of `grid_id`'s window chain, or null.
    pub fn windowChainIndex(self: *const Renderer, grid_id: i64) ?usize {
        for (self.window_chains[0..self.window_chain_count], 0..) |*s, i| {
            if (s.grid_id == grid_id) return i;
        }
        return null;
    }

    /// The chain of state `idx`, when the cache still holds the generation
    /// the state was reconciled with.
    fn windowChainOf(self: *const Renderer, idx: usize) ?*const CompiledChain {
        const st = &self.window_chains[idx];
        const ci = st.chain_index orelse return null;
        if (ci >= self.named_chains.items.len) return null;
        const chain = &self.named_chains.items[ci];
        if (chain.generation != st.generation or !std.mem.eql(u8, chain.name, st.name())) return null;
        if (chain.pipelines.items.len == 0) return null;
        return chain;
    }

    /// State `idx`'s chain draws the cursor (`@zonvie-owns-cursor`).
    fn windowChainOwnsCursor(self: *const Renderer, idx: usize) bool {
        const chain = self.windowChainOf(idx) orelse return false;
        return chain.owns_cursor;
    }

    fn windowCompositeTex(self: *const Renderer) ?*c.ID3D11Texture2D {
        if (!self.window_composite_valid or self.window_composite_w != self.width or self.window_composite_h != self.height) return null;
        return self.window_composite.tex;
    }

    /// The window stage of a row frame (macOS SurfaceWindowChains
    /// encodeStage), the only way a window chain runs. In
    /// zonvie_shader_window_plan's order:
    /// - RUN: for a state that holds an under-frame (a translucent window,
    ///   a float whose chain reads iBelowFloats), the frame under the window
    ///   first (drawWindowUnder); the layer alone at the origin of the
    ///   state's input, over the surface's clear colour (a translucent one
    ///   over nothing), the cursor in it when it is on this window and no
    ///   chain draws it; the chain on it with window-local uniforms; the
    ///   result pasted over the window's rect of the frame copy, and of the
    ///   whole-surface below-floats target when that holds the layer.
    /// - REDRAW: a layer over a chained one, whole at its frame position,
    ///   clipped to the overlap, over the pasted result; and over the
    ///   whole-surface below-floats target when that holds the layer.
    /// The whole-surface chain and the present then read the copy. Any
    /// failure leaves the copy unused, so the frame presents as it would
    /// without window chains. Call after the frame is complete in back_tex,
    /// with window_chain_count != 0. Leaves back_rtv bound, the layer
    /// transform at the origin and the content viewport set.
    pub fn drawWindowStage(self: *Renderer, in: WindowStageInput, host: WindowStageHost) void {
        std.debug.assert(in.layers.len == in.in_below_floats.len);
        std.debug.assert(in.cursor_layer == null or in.cursor_layer.? < in.layers.len);
        if (in.layers.len == 0 or in.layers.len > window_stage_max_layers) return;
        if (!self.beginWindowComposite()) return;
        var ok = true;
        defer {
            self.setLayerTransform(0, 0, in.content_w, in.content_h) catch {
                ok = false;
            };
            self.endWindowComposite(ok);
            self.setContentViewport(in.vp_x, in.vp_y, in.vp_w, in.vp_h);
        }

        for (in.layers) |*l| l.chained = @intFromBool(self.windowChainIndex(l.grid_id) != null);
        var steps: [window_stage_max_steps]core.zonvie_window_chain_step = undefined;
        const step_count = core.frontend_rules.windowChainPlan(in.layers, std.math.maxInt(i32), &steps);
        self.noteWindowChainLimit(.stage_steps, step_count);
        if (step_count > steps.len) {
            ok = false;
            return;
        }

        const vp_x: i32 = @intCast(in.vp_x);
        const vp_y: i32 = @intCast(in.vp_y);
        for (steps[0..step_count], 0..) |step, step_index| {
            const li: usize = step.layer;
            std.debug.assert(li < in.layers.len);
            const rect = in.layers[li];
            if (step.kind == core.frontend_rules.WINDOW_CHAIN_STEP_REDRAW) {
                if (!self.bindWindowComposite(vp_x, vp_y, in.vp_w, in.vp_h)) {
                    ok = false;
                    return;
                }
                const clip: c.D3D11_RECT = .{
                    .left = step.clip_x_px,
                    .top = step.clip_y_px,
                    .right = step.clip_x_px + step.clip_w_px,
                    .bottom = step.clip_y_px + step.clip_h_px,
                };
                // The paste under this layer covered the cursor the frame
                // drew over it; the redraw puts it back, so exactly one
                // cursor shows.
                if (!host.draw(host.ctx, .{ .redraw = .{ .layer = li, .clip = clip, .cursor = in.cursor_layer == li } })) ok = false;
                // The whole-surface iBelowFloats holds the layer without the
                // cursor: the paste covered it there too.
                if (in.in_below_floats[li] and self.bindWindowBelowFloats(vp_x, vp_y, in.vp_w, in.vp_h)) {
                    if (!host.draw(host.ctx, .{ .redraw = .{ .layer = li, .clip = clip, .cursor = false } })) ok = false;
                }
                continue;
            }

            // RUN: the plan makes one only for a layer marked chained above.
            std.debug.assert(rect.chained != 0);
            const idx = self.windowChainIndex(rect.grid_id) orelse continue;
            const st = &self.window_chains[idx];
            if (st.below.rtv != null and !self.drawWindowUnder(in, host, idx, li, steps[0..step_index])) {
                ok = false;
                return;
            }
            if (!self.beginWindowInput(idx)) {
                ok = false;
                return;
            }
            const inside = in.cursor_layer == li;
            st.cursor = core.windowCursorStep(st.cursor, inside, self.surfaceCursorRect(), .{ @floatFromInt(rect.x_px), @floatFromInt(rect.y_px) });
            // In the input the cursor goes through the chain and is hidden by
            // a float over its cell. The native cursor is this window's
            // whenever the cursor is on it.
            const cursor = core.frontend_rules.windowChainCursor(inside, inside, self.windowChainOwnsCursor(idx), self.shaderDrawsCursorNow());
            if (!host.draw(host.ctx, .{ .input = .{ .layer = li, .w = st.w, .h = st.h, .cursor = cursor.draw_native } })) ok = false;
            const run = host.run(host.ctx, li);
            if (run.row_offsets) |ro| self.setWindowRowOffsets(idx, ro.region, ro.offset_px);
            if (!self.runWindowChain(idx, run.frame)) {
                ok = false;
                return;
            }
            self.pasteWindowChain(idx, rect.x_px, rect.y_px, in.in_below_floats[li]);
        }
    }

    /// The frame under the window of state `idx` (layer `li`) into that
    /// state's under-frame (Linux postfx drawUnder): the root rows and every
    /// layer below it, whole, over the surface's clear colour, with the
    /// window's corner at the texture's; then the plan steps before the
    /// window's own (`before`: the plan walks by ascending z, so they are
    /// the plan of the layers under it), each lower chain's result of this
    /// frame pasted rather than run again. No cursor. False when something
    /// could not be drawn.
    fn drawWindowUnder(self: *Renderer, in: WindowStageInput, host: WindowStageHost, idx: usize, li: usize, before: []const core.zonvie_window_chain_step) bool {
        const r = in.layers[li];
        if (!self.beginWindowUnder(idx, @as(i32, @intCast(in.vp_x)) - r.x_px, @as(i32, @intCast(in.vp_y)) - r.y_px, in.vp_w, in.vp_h)) return false;
        var ok = host.draw(host.ctx, .{ .under_root = .{ .over = li } });
        const st = &self.window_chains[idx];
        for (in.layers, 0..) |lower, j| {
            if (lower.z >= r.z) continue;
            if (!host.draw(host.ctx, .{ .under_layer = .{ .layer = j, .over = li, .clip = null } })) ok = false;
        }
        for (before) |step| {
            std.debug.assert(step.layer < in.layers.len);
            const lower = in.layers[step.layer];
            if (step.kind == core.frontend_rules.WINDOW_CHAIN_STEP_REDRAW) {
                // The clip in the texture's px, cut to it.
                const clip: c.D3D11_RECT = .{
                    .left = @max(0, step.clip_x_px - r.x_px),
                    .top = @max(0, step.clip_y_px - r.y_px),
                    .right = @min(@as(i32, @intCast(st.w)), step.clip_x_px + step.clip_w_px - r.x_px),
                    .bottom = @min(@as(i32, @intCast(st.h)), step.clip_y_px + step.clip_h_px - r.y_px),
                };
                if (clip.right <= clip.left or clip.bottom <= clip.top) continue;
                if (!host.draw(host.ctx, .{ .under_layer = .{ .layer = step.layer, .over = li, .clip = clip } })) ok = false;
                continue;
            }
            const lower_idx = self.windowChainIndex(lower.grid_id) orelse continue;
            self.pasteWindowChainUnder(idx, lower_idx, lower.x_px - r.x_px, lower.y_px - r.y_px);
            if (!self.rebindWindowUnder(idx)) return false;
        }
        return ok;
    }

    /// The cursor rect in this surface's px: an external window's is kept
    /// in the main window's.
    fn surfaceCursorRect(self: *const Renderer) [4]f32 {
        return .{
            self.shader_cursor_current[0] - self.shader_window_offset_x,
            self.shader_cursor_current[1] - self.shader_window_offset_y,
            self.shader_cursor_current[2],
            self.shader_cursor_current[3],
        };
    }

    /// Start the window stage of a row frame: the frame (back_tex) is
    /// copied into window_composite, which the results are then pasted into
    /// and the layers over them redrawn on, and this frame's uniform block
    /// is made (the one clock and frame-counter advance of the frame). False
    /// when the copy is not available; the frame is then presented from
    /// back_tex, without window chains.
    fn beginWindowComposite(self: *Renderer) bool {
        std.debug.assert(!self.window_stage_open);
        self.window_composite_valid = false;
        if (self.window_chain_count == 0) return false;
        const comp = self.window_composite.tex orelse return false;
        if (self.window_composite_w != self.width or self.window_composite_h != self.height) return false;
        const back = self.back_tex orelse return false;
        const ctx = self.ctx orelse return false;
        const vt = ctx.*.lpVtbl;
        const set_rtvs = vt.*.OMSetRenderTargets orelse return false;
        const copy_sub = vt.*.CopySubresourceRegion orelse return false;
        // Unbound before the copy, as drawCustomShaderPass does.
        set_rtvs(ctx, 0, null, null);
        const box: c.D3D11_BOX = .{ .left = 0, .top = 0, .front = 0, .right = self.width, .bottom = self.height, .back = 1 };
        copy_sub(ctx, @ptrCast(comp), 0, 0, 0, 0, @ptrCast(back), 0, &box);
        self.window_frame_uniforms = self.composeFrameUniforms();
        self.custom_shader_frame_index +%= 1;
        self.window_frame_uniforms_pending = true;
        for (self.window_chains[0..self.window_chain_count]) |*s| s.step = .idle;
        self.window_stage_open = true;
        return true;
    }

    /// Point the row pipeline at window_composite with the row frame's
    /// content viewport, for a REDRAW step.
    fn bindWindowComposite(self: *Renderer, vp_x: i32, vp_y: i32, vp_w: u32, vp_h: u32) bool {
        const rtv = self.window_composite.rtv orelse return false;
        const ctx = self.ctx orelse return false;
        const vt = ctx.*.lpVtbl;
        const set_rtvs = vt.*.OMSetRenderTargets orelse return false;
        var rtvs: [1]?*c.ID3D11RenderTargetView = .{rtv};
        set_rtvs(ctx, 1, &rtvs[0], null);
        var vp: c.D3D11_VIEWPORT = .{ .TopLeftX = @floatFromInt(vp_x), .TopLeftY = @floatFromInt(vp_y), .Width = @floatFromInt(vp_w), .Height = @floatFromInt(vp_h), .MinDepth = 0, .MaxDepth = 1 };
        if (vt.*.RSSetViewports) |f| f(ctx, 1, &vp);
        return true;
    }

    /// Point the row pipeline at the whole-surface below-floats target with
    /// the row frame's content viewport, for a REDRAW step of a layer that
    /// target holds. False, with nothing bound, when it is not current.
    fn bindWindowBelowFloats(self: *Renderer, vp_x: i32, vp_y: i32, vp_w: u32, vp_h: u32) bool {
        if (!self.shader_wants_below_floats or !self.below_floats_valid or
            self.below_floats_w != self.width or self.below_floats_h != self.height) return false;
        const rtv = self.below_floats.rtv orelse return false;
        const ctx = self.ctx orelse return false;
        const vt = ctx.*.lpVtbl;
        const set_rtvs = vt.*.OMSetRenderTargets orelse return false;
        var rtvs: [1]?*c.ID3D11RenderTargetView = .{rtv};
        set_rtvs(ctx, 1, &rtvs[0], null);
        var vp: c.D3D11_VIEWPORT = .{ .TopLeftX = @floatFromInt(vp_x), .TopLeftY = @floatFromInt(vp_y), .Width = @floatFromInt(vp_w), .Height = @floatFromInt(vp_h), .MinDepth = 0, .MaxDepth = 1 };
        if (vt.*.RSSetViewports) |f| f(ctx, 1, &vp);
        return true;
    }

    /// Make window_composite the render target, when this row frame's
    /// window stage finished it (an overlay drawn after the stage goes over
    /// the window results there). False, with nothing bound, otherwise.
    pub fn bindWindowCompositeTarget(self: *Renderer) bool {
        if (self.windowCompositeTex() == null) return false;
        const rtv = self.window_composite.rtv orelse return false;
        const ctx = self.ctx orelse return false;
        const set_rtvs = ctx.*.lpVtbl.*.OMSetRenderTargets orelse return false;
        var rtvs: [1]?*c.ID3D11RenderTargetView = .{rtv};
        set_rtvs(ctx, 1, &rtvs[0], null);
        return true;
    }

    /// back_rtv is the render target again.
    pub fn bindBackTarget(self: *Renderer) void {
        const ctx = self.ctx orelse return;
        const set_rtvs = ctx.*.lpVtbl.*.OMSetRenderTargets orelse return;
        var rtvs: [1]?*c.ID3D11RenderTargetView = .{self.back_rtv};
        set_rtvs(ctx, 1, &rtvs[0], null);
    }

    /// Point the row pipeline at state `idx`'s input, whole, and clear it to
    /// the surface's clear colour (drawClearRowOverwrite), or to nothing for
    /// a translucent window. The caller then draws the layer at the origin.
    /// False when that could not be done.
    fn beginWindowInput(self: *Renderer, idx: usize) bool {
        const st = &self.window_chains[idx];
        std.debug.assert(self.window_stage_open);
        // The under-frame is drawn first, by exactly the states that hold one.
        std.debug.assert(st.step == (if (st.below.rtv != null) WindowChain.Step.under else WindowChain.Step.idle));
        st.step = .input;
        const rtv = st.input.rtv orelse return false;
        const ctx = self.ctx orelse return false;
        const vt = ctx.*.lpVtbl;
        const set_rtvs = vt.*.OMSetRenderTargets orelse return false;
        var rtvs: [1]?*c.ID3D11RenderTargetView = .{rtv};
        set_rtvs(ctx, 1, &rtvs[0], null);
        var vp: c.D3D11_VIEWPORT = .{ .TopLeftX = 0, .TopLeftY = 0, .Width = @floatFromInt(st.w), .Height = @floatFromInt(st.h), .MinDepth = 0, .MaxDepth = 1 };
        if (vt.*.RSSetViewports) |f| f(ctx, 1, &vp);
        var sc: c.D3D11_RECT = .{ .left = 0, .top = 0, .right = @intCast(st.w), .bottom = @intCast(st.h) };
        if (vt.*.RSSetScissorRects) |f| f(ctx, 1, &sc);
        if (st.translucent) {
            const clear = vt.*.ClearRenderTargetView orelse return false;
            const zero: [4]f32 = .{ 0, 0, 0, 0 };
            clear(ctx, rtv, &zero);
            return true;
        }
        self.drawClearRowOverwrite() catch return false;
        return true;
    }

    /// Point the row pipeline at state `idx`'s under-frame with the viewport
    /// given (the row frame's content viewport moved so the window's corner
    /// is the texture's), and clear it to the surface's clear colour. The
    /// caller then draws what lies under the window. False when that could
    /// not be done.
    fn beginWindowUnder(self: *Renderer, idx: usize, vp_x: i32, vp_y: i32, vp_w: u32, vp_h: u32) bool {
        const st = &self.window_chains[idx];
        std.debug.assert(self.window_stage_open and st.step == .idle);
        st.step = .under;
        const rtv = st.below.rtv orelse return false;
        const ctx = self.ctx orelse return false;
        const vt = ctx.*.lpVtbl;
        const set_rtvs = vt.*.OMSetRenderTargets orelse return false;
        var rtvs: [1]?*c.ID3D11RenderTargetView = .{rtv};
        set_rtvs(ctx, 1, &rtvs[0], null);
        var vp: c.D3D11_VIEWPORT = .{ .TopLeftX = @floatFromInt(vp_x), .TopLeftY = @floatFromInt(vp_y), .Width = @floatFromInt(vp_w), .Height = @floatFromInt(vp_h), .MinDepth = 0, .MaxDepth = 1 };
        if (vt.*.RSSetViewports) |f| f(ctx, 1, &vp);
        var sc: c.D3D11_RECT = .{ .left = 0, .top = 0, .right = @intCast(st.w), .bottom = @intCast(st.h) };
        if (vt.*.RSSetScissorRects) |f| f(ctx, 1, &sc);
        self.drawClearRowOverwrite() catch return false;
        return true;
    }

    /// Lay state `src_idx`'s result of this frame on state `idx`'s
    /// under-frame with its corner at (`x_px`, `y_px`) of that texture: a
    /// lower window's chain is seen through the upper one's iBelowFloats.
    /// Clipped to the texture. Leaves no render target bound.
    fn pasteWindowChainUnder(self: *Renderer, idx: usize, src_idx: usize, x_px: i32, y_px: i32) void {
        const st = &self.window_chains[idx];
        // A lower window's step comes first in the plan: its result is this
        // frame's.
        std.debug.assert(st.step == .under and self.window_chains[src_idx].step == .pasted);
        self.pasteWindowResult(&st.below, st.w, st.h, &self.window_chains[src_idx], x_px, y_px);
    }

    /// `from`'s result of this frame over `dst` (`dst_w` x `dst_h`) with the
    /// window's corner at (`x_px`, `y_px`), clipped to `dst` (Linux postfx
    /// pasteWindow); nothing when the chain has not run this frame. An
    /// opaque window's replaces its rect, alpha included. A translucent
    /// window's rect becomes the frame under it (`from.below`) with the
    /// result over it: result.rgb + below * (1 - input alpha), the input's
    /// alpha over the frame's; so the alpha the chain wrote is ignored and
    /// its colour is taken as premultiplied by the window's alpha, as its
    /// input is. Leaves the row pipeline bound, with no render target, and
    /// the viewport as it was.
    fn pasteWindowResult(self: *Renderer, dst: *const Tex2D, dst_w: u32, dst_h: u32, from: *const WindowChain, x_px: i32, y_px: i32) void {
        const dst_tex = dst.tex orelse return;
        const src = from.result orelse return;
        const ctx = self.ctx orelse return;
        const vt = ctx.*.lpVtbl;
        const copy_sub = vt.*.CopySubresourceRegion orelse return;
        const set_rtvs = vt.*.OMSetRenderTargets orelse return;
        set_rtvs(ctx, 0, null, null);
        const x0 = @max(x_px, 0);
        const y0 = @max(y_px, 0);
        const x1 = @min(x_px + @as(i32, @intCast(from.w)), @as(i32, @intCast(dst_w)));
        const y1 = @min(y_px + @as(i32, @intCast(from.h)), @as(i32, @intCast(dst_h)));
        if (x1 <= x0 or y1 <= y0) return;
        const box: c.D3D11_BOX = .{
            .left = @intCast(x0 - x_px),
            .top = @intCast(y0 - y_px),
            .front = 0,
            .right = @intCast(x1 - x_px),
            .bottom = @intCast(y1 - y_px),
            .back = 1,
        };
        if (!from.translucent) {
            copy_sub(ctx, @ptrCast(dst_tex), 0, @intCast(x0), @intCast(y0), 0, @ptrCast(src), 0, &box);
            return;
        }
        const below = from.below.tex orelse return;
        const dst_rtv = dst.rtv orelse return;
        const ps = self.ps_window_paste orelse return;
        const vs_fs = self.vs_custom_post orelse self.vs_fullscreen orelse return;
        const set_srvs = vt.*.PSSetShaderResources orelse return;
        const draw_fn = vt.*.Draw orelse return;
        copy_sub(ctx, @ptrCast(dst_tex), 0, @intCast(x0), @intCast(y0), 0, @ptrCast(below), 0, &box);

        var saved_vp: c.D3D11_VIEWPORT = undefined;
        var saved_vp_n: c.UINT = 1;
        if (vt.*.RSGetViewports) |get_vp| get_vp(ctx, &saved_vp_n, &saved_vp);
        var rtvs: [1]?*c.ID3D11RenderTargetView = .{dst_rtv};
        set_rtvs(ctx, 1, &rtvs[0], null);
        // The whole window as the viewport, so the UVs are the window's; the
        // target clips what falls outside it.
        var vp: c.D3D11_VIEWPORT = .{ .TopLeftX = @floatFromInt(x_px), .TopLeftY = @floatFromInt(y_px), .Width = @floatFromInt(from.w), .Height = @floatFromInt(from.h), .MinDepth = 0, .MaxDepth = 1 };
        if (vt.*.RSSetViewports) |set_vp| set_vp(ctx, 1, &vp);
        var sc: c.D3D11_RECT = .{ .left = 0, .top = 0, .right = @intCast(dst_w), .bottom = @intCast(dst_h) };
        if (vt.*.RSSetScissorRects) |set_sc| set_sc(ctx, 1, &sc);
        if (vt.*.IASetPrimitiveTopology) |set_topo| set_topo(ctx, c.D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
        if (vt.*.IASetInputLayout) |set_il| set_il(ctx, null);
        if (vt.*.VSSetShader) |set_vs| set_vs(ctx, vs_fs, null, 0);
        if (vt.*.PSSetShader) |set_ps| set_ps(ctx, ps, null, 0);
        if (vt.*.PSSetSamplers) |set_samplers| {
            var samps: [1]?*c.ID3D11SamplerState = .{self.bilinear_sampler orelse self.sampler};
            set_samplers(ctx, 0, 1, &samps[0]);
        }
        // The premultiplied blend the rows use: (ONE, INV_SRC_ALPHA).
        if (vt.*.OMSetBlendState) |set_blend| if (self.blend) |bl| {
            var blend_factor: [4]f32 = .{ 0, 0, 0, 0 };
            set_blend(ctx, bl, &blend_factor, 0xFFFFFFFF);
        };
        var srvs: [2]?*c.ID3D11ShaderResourceView = .{ from.result_srv, from.input.srv };
        set_srvs(ctx, 0, 2, &srvs[0]);
        draw_fn(ctx, 3, 0);
        var nulls: [2]?*c.ID3D11ShaderResourceView = .{ null, null };
        set_srvs(ctx, 0, 2, &nulls[0]);
        set_rtvs(ctx, 0, null, null);
        if (saved_vp_n == 1) if (vt.*.RSSetViewports) |set_vp| set_vp(ctx, 1, &saved_vp);
        self.restoreRowPipeline();
    }

    /// Compile the translucent paste's pixel shader the first time a
    /// translucent window gets a chain state. No-op when already built.
    fn ensureWindowPastePs(self: *Renderer, dev: *c.ID3D11Device) void {
        if (self.ps_window_paste != null) return;
        const create_ps = dev.*.lpVtbl.*.CreatePixelShader orelse return;
        const hlsl =
            \\Texture2D t_result : register(t0);
            \\Texture2D t_input : register(t1);
            \\SamplerState s0 : register(s0);
            \\float4 main(float4 pos : SV_Position, float2 uv : TEXCOORD0) : SV_Target {
            \\    return float4(t_result.Sample(s0, uv).rgb, t_input.Sample(s0, uv).a);
            \\}
        ;
        var blob: ?*ID3DBlob = null;
        var err: ?*ID3DBlob = null;
        defer blobRelease(blob);
        defer blobRelease(err);
        const hr = D3DCompile(hlsl.ptr, hlsl.len, null, null, null, "main", "ps_5_0", 0, 0, &blob, &err);
        const code = blobPtr(blob);
        if (hr != 0 or code == null) {
            dumpBlobAsText("[WindowChain] paste shader: ", err);
            return;
        }
        var ps: ?*c.ID3D11PixelShader = null;
        if (c.FAILED(create_ps(dev, code, blobSize(blob), null, &ps))) return;
        self.ps_window_paste = ps;
    }

    /// Bind state `idx`'s under-frame again after a paste into it, keeping
    /// the viewport and scissor.
    fn rebindWindowUnder(self: *Renderer, idx: usize) bool {
        std.debug.assert(self.window_chains[idx].step == .under);
        const rtv = self.window_chains[idx].below.rtv orelse return false;
        const ctx = self.ctx orelse return false;
        const set_rtvs = ctx.*.lpVtbl.*.OMSetRenderTargets orelse return false;
        var rtvs: [1]?*c.ID3D11RenderTargetView = .{rtv};
        set_rtvs(ctx, 1, &rtvs[0], null);
        return true;
    }

    /// This frame's iRowOffset of state `idx`: rows [region[0], region[1])
    /// are drawn `offset_px` down, every other cell at rest. No-op while
    /// the chain does not read the edit inputs.
    fn setWindowRowOffsets(self: *Renderer, idx: usize, region: [2]u32, offset_px: f32) void {
        const st = &self.window_chains[idx];
        std.debug.assert(st.step == .input);
        if (st.row_offsets_px.len == 0 or st.cell_cols == 0) return;
        const cols: usize = st.cell_cols;
        for (0..st.cell_rows) |r| {
            const v: f32 = if (r >= region[0] and r < region[1]) offset_px else 0;
            for (st.row_offsets_px[r * cols .. (r + 1) * cols]) |*x| {
                if (x.* != v) {
                    x.* = v;
                    st.row_offsets_dirty = true;
                }
            }
        }
    }

    /// Run state `idx`'s chain on its input, in the window's own
    /// coordinates, and leave what it wrote in its `result` (macOS
    /// SurfaceWindowChainState.run). Call after the input is drawn and
    /// updateCursor. The uniforms are this frame's surface block with the
    /// geometry and the cursor made the window's. Binds an input only when
    /// the chain reads it; iBelowFloats is the frame under a float (its
    /// under-frame, drawn by the stage) and the background texel for any
    /// other window. Leaves the
    /// row pipeline bound, with no render target. False when nothing ran.
    fn runWindowChain(self: *Renderer, idx: usize, f: WindowChainFrame) bool {
        const st = &self.window_chains[idx];
        std.debug.assert(self.window_stage_open and st.step == .input);
        const chain = self.windowChainOf(idx) orelse return false;
        const pipelines = chain.pipelines.items;
        const ctx = self.ctx orelse return false;
        const vt = ctx.*.lpVtbl;
        const vs_fs = self.vs_custom_post orelse self.vs_fullscreen orelse return false;
        const sampler = self.bilinear_sampler orelse return false;
        const cb = self.custom_shader_uniforms_cb orelse return false;
        const in_srv = st.input.srv orelse return false;
        const out_rtv = st.output.rtv orelse return false;
        if (pipelines.len > 1 and (st.pong[0].srv == null or st.pong[1].srv == null)) return false;
        const set_rtvs = vt.*.OMSetRenderTargets orelse return false;
        const set_srvs = vt.*.PSSetShaderResources orelse return false;
        const set_ps = vt.*.PSSetShader orelse return false;
        const draw_fn = vt.*.Draw orelse return false;
        set_rtvs(ctx, 0, null, null);

        var u = self.window_frame_uniforms;
        core.fillWindowUniforms(&u, st.w, st.h, .{ f.cell_w_px, f.cell_h_px }, f.rows, st.cursor);

        var cell_age_srv: ?*c.ID3D11ShaderResourceView = null;
        var row_offset_srv: ?*c.ID3D11ShaderResourceView = null;
        if (chain.uses_edit_inputs and st.cell_age.tex != null) {
            if (!core.fillWindowLayer(&u, f.layer_rects, f.root_rows, st.grid_id)) u.iRootRows = @intCast(f.rows);
            if (st.cell_age_snapped) {
                if (st.cell_age_snap_dirty or st.cell_age_fresh) {
                    if (vt.*.UpdateSubresource) |update| {
                        update(ctx, @ptrCast(st.cell_age.tex.?), 0, null, @ptrCast(st.cell_age_snap.ptr), st.cell_cols * @sizeOf(f32), 0);
                        st.cell_age_snap_dirty = false;
                        st.cell_age_fresh = false;
                    }
                }
                if (!st.cell_age_fresh) cell_age_srv = st.cell_age.srv;
            } else if (self.cell_age) |stores| {
                // The frame that made this state: its textures did not exist
                // at the snapshot, so nothing was copied for it.
                var values: []const f32 = &.{};
                switch (stores.sync(st.grid_id, st.cell_cols, st.cell_rows, st.cell_age_fresh, &st.cell_age_cache, &values)) {
                    .unavailable => {},
                    .clean => cell_age_srv = st.cell_age.srv,
                    .dirty => {
                        defer stores.endUpload();
                        if (vt.*.UpdateSubresource) |update| {
                            update(ctx, @ptrCast(st.cell_age.tex.?), 0, null, @ptrCast(values.ptr), st.cell_cols * @sizeOf(f32), 0);
                            st.cell_age_fresh = false;
                            cell_age_srv = st.cell_age.srv;
                        }
                    },
                }
            }
            u.iTimeLastEdit = st.cell_age_cache.last_edit;
            if (st.row_offsets_dirty) {
                if (vt.*.UpdateSubresource) |update| {
                    update(ctx, @ptrCast(st.row_offset.tex.?), 0, null, @ptrCast(st.row_offsets_px.ptr), st.cell_cols * @sizeOf(f32), 0);
                    st.row_offsets_dirty = false;
                }
            }
            row_offset_srv = st.row_offset.srv;
        } else {
            u.iTimeLastEdit = 0;
        }
        const cell_text_srv: ?*c.ID3D11ShaderResourceView = if (chain.uses_cell_text) self.ensureCellTextTexture(ctx, vt) else null;
        // A float's is the frame under it, which the stage drew this frame.
        var below_srv: ?*c.ID3D11ShaderResourceView = if (st.is_float) st.below.srv else null;
        if (chain.uses_below_floats and below_srv == null) if (self.window_chain_bg.tex) |bg_tex| {
            const rgba = premultipliedBg(self.default_bg_rgb.load(.acquire), self.opacity);
            if (!std.mem.eql(f32, &rgba, &self.window_chain_bg_rgba)) {
                if (vt.*.UpdateSubresource) |update| {
                    update(ctx, @ptrCast(bg_tex), 0, null, @ptrCast(&rgba), @sizeOf([4]f32), 0);
                    self.window_chain_bg_rgba = rgba;
                }
            }
            below_srv = self.window_chain_bg.srv;
        };

        if (!writeShaderUniforms(ctx, vt, cb, &u)) return false;

        // The last pass writes the feedback slot when the chain reads
        // iPrevFrame: that slot is the result and the next frame's previous
        // frame; its first frame reads the input.
        var prev_srv: ?*c.ID3D11ShaderResourceView = null;
        var feedback_write: ?*const Tex2D = null;
        if (chain.uses_prev_frame and st.feedback[0].rtv != null and st.feedback[1].rtv != null) {
            feedback_write = &st.feedback[st.feedback_index];
            prev_srv = if (st.feedback_primed) st.feedback[1 - st.feedback_index].srv else in_srv;
        }

        if (vt.*.IASetPrimitiveTopology) |set_topo| set_topo(ctx, c.D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
        if (vt.*.IASetInputLayout) |set_il| set_il(ctx, null);
        if (vt.*.VSSetShader) |set_vs| set_vs(ctx, vs_fs, null, 0);
        if (vt.*.PSSetSamplers) |set_samplers| {
            var samps: [1]?*c.ID3D11SamplerState = .{sampler};
            set_samplers(ctx, 0, 1, &samps[0]);
        }
        if (vt.*.PSSetConstantBuffers) |set_cbs| {
            var cbs: [1]?*c.ID3D11Buffer = .{cb};
            set_cbs(ctx, 1, 1, &cbs[0]);
        }
        if (vt.*.OMSetBlendState) |set_blend| set_blend(ctx, null, null, 0xFFFFFFFF);
        var vp: c.D3D11_VIEWPORT = .{ .TopLeftX = 0, .TopLeftY = 0, .Width = @floatFromInt(st.w), .Height = @floatFromInt(st.h), .MinDepth = 0, .MaxDepth = 1 };
        if (vt.*.RSSetViewports) |set_vp| set_vp(ctx, 1, &vp);
        var sc: c.D3D11_RECT = .{ .left = 0, .top = 0, .right = @intCast(st.w), .bottom = @intCast(st.h) };
        if (vt.*.RSSetScissorRects) |set_sc| set_sc(ctx, 1, &sc);

        var ran = true;
        for (pipelines, 0..) |pipeline, i| {
            const ps_i = pipeline.pixel_shader orelse continue;
            const is_last = i == pipelines.len - 1;
            const input: ?*c.ID3D11ShaderResourceView = if (i == 0) in_srv else st.pong[(i - 1) % 2].srv;
            const output: ?*c.ID3D11RenderTargetView = if (is_last)
                (if (feedback_write) |fw| fw.rtv else out_rtv)
            else
                st.pong[i % 2].rtv;
            if (input == null or output == null) {
                ran = false;
                break;
            }
            var null_srv: [1]?*c.ID3D11ShaderResourceView = .{null};
            set_srvs(ctx, 0, 1, &null_srv[0]);
            var rtvs: [1]?*c.ID3D11RenderTargetView = .{output};
            set_rtvs(ctx, 1, &rtvs[0], null);
            var in_srvs: [1]?*c.ID3D11ShaderResourceView = .{input};
            set_srvs(ctx, 0, 1, &in_srvs[0]);
            // Every slot is bound, null included: the immediate context is
            // shared, so a slot left alone would hold another pass's texture.
            var extra: [5]?*c.ID3D11ShaderResourceView = .{ prev_srv, cell_age_srv, cell_text_srv, row_offset_srv, below_srv };
            set_srvs(ctx, 2, 5, &extra[0]);
            set_ps(ctx, ps_i, null, 0);
            draw_fn(ctx, 3, 0);
        }

        // Unbind everything this run bound for read, so the result and the
        // feedback slots can be copied from and rendered to.
        set_rtvs(ctx, 0, null, null);
        var nulls: [7]?*c.ID3D11ShaderResourceView = @splat(null);
        set_srvs(ctx, 0, 7, &nulls[0]);
        if (ran) {
            if (feedback_write) |fw| {
                st.result = fw.tex;
                st.result_srv = fw.srv;
                st.feedback_index = 1 - st.feedback_index;
                st.feedback_primed = true;
            } else {
                st.result = st.output.tex;
                st.result_srv = st.output.srv;
            }
            st.step = .ran;
        }
        self.restoreRowPipeline();
        return ran;
    }

    /// The main grid pipeline state the row draws expect, after a pass that
    /// bound its own (as drawCustomShaderPass restores it).
    fn restoreRowPipeline(self: *Renderer) void {
        const ctx = self.ctx orelse return;
        const vt = ctx.*.lpVtbl;
        if (vt.*.PSSetShaderResources) |set_srvs| {
            var atlas_srvs: [1]?*c.ID3D11ShaderResourceView = .{self.atlas_srv};
            set_srvs(ctx, 0, 1, &atlas_srvs[0]);
        }
        if (vt.*.PSSetSamplers) |set_samplers| {
            var samps: [1]?*c.ID3D11SamplerState = .{self.sampler};
            set_samplers(ctx, 0, 1, &samps[0]);
        }
        if (vt.*.VSSetShader) |set_vs| if (self.vs) |vs_main| set_vs(ctx, vs_main, null, 0);
        if (vt.*.PSSetShader) |set_ps| if (self.ps) |ps_main| set_ps(ctx, ps_main, null, 0);
        if (vt.*.IASetInputLayout) |set_il| if (self.il) |il_main| set_il(ctx, il_main);
        if (vt.*.OMSetBlendState) |set_blend| if (self.blend) |bl| {
            var blend_factor: [4]f32 = .{ 0, 0, 0, 0 };
            set_blend(ctx, bl, &blend_factor, 0xFFFFFFFF);
        };
        // setLayerTransform skips a value it thinks is resident; the slot
        // itself was not touched, so the cached value stays valid.
    }

    /// Lay state `idx`'s result of this frame on window_composite with the
    /// window's corner at (`x_px`, `y_px`) (pasteWindowResult); and on the
    /// whole-surface below-floats target too when `into_below` (a window
    /// that is not a float) and that target is current. Clipped to the
    /// frame. Nothing when the state has not run.
    fn pasteWindowChain(self: *Renderer, idx: usize, x_px: i32, y_px: i32, into_below: bool) void {
        const st = &self.window_chains[idx];
        std.debug.assert(self.window_stage_open and st.step == .ran and st.result != null);
        st.step = .pasted;
        self.pasteWindowResult(&self.window_composite, self.window_composite_w, self.window_composite_h, st, x_px, y_px);
        if (into_below and self.shader_wants_below_floats and self.below_floats_valid and
            self.below_floats_w == self.width and self.below_floats_h == self.height)
        {
            self.pasteWindowResult(&self.below_floats, self.below_floats_w, self.below_floats_h, st, x_px, y_px);
        }
    }

    /// Copy `rect` of back_tex over window_composite: chrome drawn into
    /// back_tex after the window stage (the caption overlay, the scrollbar)
    /// would otherwise be missing from the presented frame.
    pub fn syncWindowCompositeRect(self: *Renderer, rect: c.RECT) void {
        const comp = self.windowCompositeTex() orelse return;
        const back = self.back_tex orelse return;
        const ctx = self.ctx orelse return;
        const vt = ctx.*.lpVtbl;
        const copy_sub = vt.*.CopySubresourceRegion orelse return;
        const x0: i32 = @max(rect.left, 0);
        const y0: i32 = @max(rect.top, 0);
        const x1: i32 = @min(rect.right, @as(i32, @intCast(self.width)));
        const y1: i32 = @min(rect.bottom, @as(i32, @intCast(self.height)));
        if (x1 <= x0 or y1 <= y0) return;
        const box: c.D3D11_BOX = .{ .left = @intCast(x0), .top = @intCast(y0), .front = 0, .right = @intCast(x1), .bottom = @intCast(y1), .back = 1 };
        var rtv_saved: [1]?*c.ID3D11RenderTargetView = .{null};
        if (vt.*.OMGetRenderTargets) |get_rtvs| get_rtvs(ctx, 1, &rtv_saved[0], null);
        if (vt.*.OMSetRenderTargets) |set_rtvs| set_rtvs(ctx, 0, null, null);
        copy_sub(ctx, @ptrCast(comp), 0, @intCast(x0), @intCast(y0), 0, @ptrCast(back), 0, &box);
        if (vt.*.OMSetRenderTargets) |set_rtvs| set_rtvs(ctx, 1, &rtv_saved[0], null);
        safeRelease(&rtv_saved[0]);
    }

    /// End the window stage: back_rtv is the target again, and the copy is
    /// what the frame presents when `complete` (every RUN and REDRAW landed);
    /// otherwise the frame presents back_tex, without window chains.
    fn endWindowComposite(self: *Renderer, complete: bool) void {
        std.debug.assert(self.window_stage_open);
        self.window_stage_open = false;
        self.window_composite_valid = complete;
        const ctx = self.ctx orelse return;
        const vt = ctx.*.lpVtbl;
        if (vt.*.OMSetRenderTargets) |set_rtvs| {
            var rtvs: [1]?*c.ID3D11RenderTargetView = .{self.back_rtv};
            set_rtvs(ctx, 1, &rtvs[0], null);
        }
    }

    fn releaseFeedbackTextures(self: *Renderer) void {
        for (&self.feedback_srv) |*x| safeRelease(x);
        for (&self.feedback_rtv) |*x| safeRelease(x);
        for (&self.feedback_tex) |*x| safeRelease(x);
        self.feedback_w = 0;
        self.feedback_h = 0;
        self.feedback_index = 0;
        self.feedback_primed = false;
    }

    /// (Re)create the cell-age texture at cols x rows and upload the
    /// snapshot's mirror when it changed. Nil when the snapshot was taken
    /// for another cell grid (the surface resized since): the store starts
    /// blank at the new size, which an unbound texture reads as too.
    fn ensureCellAgeTexture(self: *Renderer, ctx: *c.ID3D11DeviceContext, ctx_vtbl: anytype, cols: u32, rows: u32) ?*c.ID3D11ShaderResourceView {
        if (self.cell_age_snap_cols != cols or self.cell_age_snap_rows != rows) return null;
        const dev = self.device orelse return null;
        var created = false;
        if (self.cell_age_tex == null or self.cell_age_tex_cols != cols or self.cell_age_tex_rows != rows) {
            safeRelease(&self.cell_age_srv);
            safeRelease(&self.cell_age_tex);
            self.cell_age_tex_cols = 0;
            self.cell_age_tex_rows = 0;
            var td: c.D3D11_TEXTURE2D_DESC = std.mem.zeroes(c.D3D11_TEXTURE2D_DESC);
            td.Width = cols;
            td.Height = rows;
            td.MipLevels = 1;
            td.ArraySize = 1;
            td.Format = c.DXGI_FORMAT_R32_FLOAT;
            td.SampleDesc.Count = 1;
            td.Usage = c.D3D11_USAGE_DEFAULT;
            td.BindFlags = c.D3D11_BIND_SHADER_RESOURCE;
            const dev_vtbl = dev.*.lpVtbl;
            const create_tex = dev_vtbl.*.CreateTexture2D orelse return null;
            const create_srv = dev_vtbl.*.CreateShaderResourceView orelse return null;
            var tex: ?*c.ID3D11Texture2D = null;
            if (c.FAILED(create_tex(dev, &td, null, &tex)) or tex == null) return null;
            var srv: ?*c.ID3D11ShaderResourceView = null;
            if (c.FAILED(create_srv(dev, @ptrCast(tex.?), null, &srv)) or srv == null) {
                safeRelease(&tex);
                return null;
            }
            self.cell_age_tex = tex;
            self.cell_age_srv = srv;
            self.cell_age_tex_cols = cols;
            self.cell_age_tex_rows = rows;
            created = true;
        }
        // A fresh texture holds garbage until the first upload.
        if (created or self.cell_age_snap_dirty) {
            if (ctx_vtbl.*.UpdateSubresource) |update| {
                update(ctx, @ptrCast(self.cell_age_tex.?), 0, null, @ptrCast(self.cell_age_snap.items.ptr), cols * @sizeOf(f32), 0);
            }
            self.cell_age_snap_dirty = false;
        }
        return self.cell_age_srv;
    }

    /// Copy the cell inputs this paint's chains read out of their stores.
    /// The caller holds the lock a flush commits under, in the section that
    /// pins the paint's rows, so the copies and those rows come from one
    /// flush; the draw uploads them after the lock is gone. Copies only what
    /// changed since the last paint, and allocates only when a cell grid
    /// changes size. No D3D call: creating a texture can pump messages.
    pub fn snapshotCellInputs(self: *Renderer) void {
        if (self.cell_text) |stores| if (self.readsCellText()) {
            var values: []const u32 = &.{};
            switch (stores.sync(self.cell_age_grid, self.cell_text_snap_cols == 0, &self.cell_text_cache, &values)) {
                .unavailable => self.cell_text_snap_cols = 0,
                .clean => {},
                .dirty => {
                    defer stores.endUpload();
                    self.cell_text_snap_cols = 0;
                    if (self.cell_text_snap.resize(self.alloc, values.len)) |_| {
                        @memcpy(self.cell_text_snap.items, values);
                        self.cell_text_snap_cols = self.cell_text_cache.cols;
                        self.cell_text_snap_rows = self.cell_text_cache.rows;
                        self.cell_text_snap_dirty = true;
                    } else |_| {}
                },
            }
        };
        const stores = self.cell_age orelse return;
        if (self.shader_wants_edit_inputs) {
            const g = core.cell_age_store.surfaceGrid(
                @floatFromInt(self.width),
                @floatFromInt(self.height),
                @floatFromInt(self.cell_w_px),
                @floatFromInt(self.cell_h_px),
            );
            // A resized store starts blank and clean; force copies it.
            const resized = self.cell_age_snap_cols != g.cols or self.cell_age_snap_rows != g.rows;
            var values: []const f32 = &.{};
            switch (stores.sync(self.cell_age_grid, g.cols, g.rows, resized, &self.cell_age_cache, &values)) {
                .unavailable => self.cell_age_snap_cols = 0,
                .clean => {},
                .dirty => {
                    defer stores.endUpload();
                    self.cell_age_snap_cols = 0;
                    if (self.cell_age_snap.resize(self.alloc, values.len)) |_| {
                        @memcpy(self.cell_age_snap.items, values);
                        self.cell_age_snap_cols = g.cols;
                        self.cell_age_snap_rows = g.rows;
                        self.cell_age_snap_dirty = true;
                    } else |_| {}
                },
            }
        }
        for (self.window_chains[0..self.window_chain_count]) |*st| {
            if (st.cell_age.tex == null or st.cell_age_snap.len == 0) continue;
            var values: []const f32 = &.{};
            switch (stores.sync(st.grid_id, st.cell_cols, st.cell_rows, !st.cell_age_snapped, &st.cell_age_cache, &values)) {
                .unavailable => st.cell_age_snapped = false,
                .clean => {},
                .dirty => {
                    defer stores.endUpload();
                    @memcpy(st.cell_age_snap, values);
                    st.cell_age_snapped = true;
                    st.cell_age_snap_dirty = true;
                },
            }
        }
    }

    /// Some chain this renderer can run reads iCellText: the surface's, or
    /// a named one a window may be assigned.
    fn readsCellText(self: *const Renderer) bool {
        if (self.shader_wants_cell_text) return true;
        for (self.named_chains.items) |*chain| if (chain.uses_cell_text) return true;
        return false;
    }

    /// Start this frame's cell offsets at rest for cols x rows cells. UI
    /// thread, before the frame's eases are added with addRowOffset.
    pub fn beginRowOffsets(self: *Renderer, cols: usize, rows: usize) void {
        const n = cols * rows;
        if (self.row_offsets_px.items.len != n or self.row_offset_cols != cols) {
            self.row_offsets_px.resize(self.alloc, n) catch return;
            self.row_offset_cols = @intCast(cols);
            self.row_offset_rows = @intCast(rows);
            self.row_offsets_dirty = true;
        }
        for (self.row_offsets_px.items) |*v| {
            if (v.* != 0) self.row_offsets_dirty = true;
            v.* = 0;
        }
    }

    /// The cells of rows [row_start, row_end) and columns [col_start,
    /// col_end) are drawn `offset_px` down this frame.
    pub fn addRowOffset(self: *Renderer, col_start: i64, col_end: i64, row_start: i64, row_end: i64, offset_px: f32) void {
        if (offset_px == 0) return;
        const cols: i64 = self.row_offset_cols;
        const rows: i64 = self.row_offset_rows;
        const c0: usize = @intCast(@max(0, @min(col_start, cols)));
        const c1: usize = @intCast(@max(0, @min(col_end, cols)));
        const r0: usize = @intCast(@max(0, @min(row_start, rows)));
        const r1: usize = @intCast(@max(0, @min(row_end, rows)));
        if (c0 >= c1 or r0 >= r1) return;
        for (r0..r1) |r| {
            const base = r * @as(usize, @intCast(cols));
            for (self.row_offsets_px.items[base + c0 .. base + c1]) |*v| v.* = offset_px;
        }
        self.row_offsets_dirty = true;
    }

    /// Upload the row offsets when they changed; nil with no rows yet.
    fn ensureRowOffsetTexture(self: *Renderer, ctx: *c.ID3D11DeviceContext, ctx_vtbl: anytype) ?*c.ID3D11ShaderResourceView {
        const dev = self.device orelse return null;
        const cols = self.row_offset_cols;
        const rows = self.row_offset_rows;
        if (cols == 0 or rows == 0) return null;
        if (self.row_offset_tex == null or self.row_offset_tex_cols != cols or self.row_offset_tex_rows != rows) {
            safeRelease(&self.row_offset_srv);
            safeRelease(&self.row_offset_tex);
            self.row_offset_tex_cols = 0;
            self.row_offset_tex_rows = 0;
            var td: c.D3D11_TEXTURE2D_DESC = std.mem.zeroes(c.D3D11_TEXTURE2D_DESC);
            td.Width = cols;
            td.Height = rows;
            td.MipLevels = 1;
            td.ArraySize = 1;
            td.Format = c.DXGI_FORMAT_R32_FLOAT;
            td.SampleDesc.Count = 1;
            td.Usage = c.D3D11_USAGE_DEFAULT;
            td.BindFlags = c.D3D11_BIND_SHADER_RESOURCE;
            const dev_vtbl = dev.*.lpVtbl;
            const create_tex = dev_vtbl.*.CreateTexture2D orelse return null;
            const create_srv = dev_vtbl.*.CreateShaderResourceView orelse return null;
            var tex: ?*c.ID3D11Texture2D = null;
            if (c.FAILED(create_tex(dev, &td, null, &tex)) or tex == null) return null;
            var srv: ?*c.ID3D11ShaderResourceView = null;
            if (c.FAILED(create_srv(dev, @ptrCast(tex.?), null, &srv)) or srv == null) {
                safeRelease(&tex);
                return null;
            }
            self.row_offset_tex = tex;
            self.row_offset_srv = srv;
            self.row_offset_tex_cols = cols;
            self.row_offset_tex_rows = rows;
            self.row_offsets_dirty = true;
        }
        if (self.row_offsets_dirty) {
            if (ctx_vtbl.*.UpdateSubresource) |update| {
                update(ctx, @ptrCast(self.row_offset_tex.?), 0, null, @ptrCast(self.row_offsets_px.items.ptr), cols * @sizeOf(f32), 0);
            }
            self.row_offsets_dirty = false;
        }
        return self.row_offset_srv;
    }

    /// Upload the snapshot's cell text, (re)creating the texture when its
    /// cell grid changed; nil until a snapshot has copied a committed row.
    fn ensureCellTextTexture(self: *Renderer, ctx: *c.ID3D11DeviceContext, ctx_vtbl: anytype) ?*c.ID3D11ShaderResourceView {
        const dev = self.device orelse return null;
        const cols = self.cell_text_snap_cols;
        const rows = self.cell_text_snap_rows;
        if (cols == 0) return null;
        const values = self.cell_text_snap.items;
        var created = false;
        if (self.cell_text_tex == null or self.cell_text_tex_cols != cols or self.cell_text_tex_rows != rows) {
            safeRelease(&self.cell_text_srv);
            safeRelease(&self.cell_text_tex);
            self.cell_text_tex_cols = 0;
            self.cell_text_tex_rows = 0;
            var td: c.D3D11_TEXTURE2D_DESC = std.mem.zeroes(c.D3D11_TEXTURE2D_DESC);
            td.Width = cols;
            td.Height = rows;
            td.MipLevels = 1;
            td.ArraySize = 1;
            td.Format = c.DXGI_FORMAT_R32G32B32A32_UINT;
            td.SampleDesc.Count = 1;
            td.Usage = c.D3D11_USAGE_DEFAULT;
            td.BindFlags = c.D3D11_BIND_SHADER_RESOURCE;
            const dev_vtbl = dev.*.lpVtbl;
            const create_tex = dev_vtbl.*.CreateTexture2D orelse return null;
            const create_srv = dev_vtbl.*.CreateShaderResourceView orelse return null;
            var tex: ?*c.ID3D11Texture2D = null;
            if (c.FAILED(create_tex(dev, &td, null, &tex)) or tex == null) return null;
            var srv: ?*c.ID3D11ShaderResourceView = null;
            if (c.FAILED(create_srv(dev, @ptrCast(tex.?), null, &srv)) or srv == null) {
                safeRelease(&tex);
                return null;
            }
            self.cell_text_tex = tex;
            self.cell_text_srv = srv;
            self.cell_text_tex_cols = cols;
            self.cell_text_tex_rows = rows;
            created = true;
        }
        if (!created and !self.cell_text_snap_dirty) return self.cell_text_srv;
        const stride = core.cell_text_store.texel_stride;
        std.debug.assert(values.len == @as(usize, cols) * rows * stride);
        if (ctx_vtbl.*.UpdateSubresource) |update| {
            update(ctx, @ptrCast(self.cell_text_tex.?), 0, null, @ptrCast(values.ptr), cols * @as(u32, stride * @sizeOf(u32)), 0);
        }
        self.cell_text_snap_dirty = false;
        return self.cell_text_srv;
    }

    fn bloomShadersReady(self: *const Renderer) bool {
        return self.vs_fullscreen != null and
            self.ps_glow_extract != null and
            self.ps_glow_occlude != null and
            self.ps_kawase_down != null and
            self.ps_kawase_up != null and
            self.ps_glow_composite != null;
    }

    fn noteBloomSkip(self: *Renderer, reason: []const u8) void {
        if (self.bloom_skip_logged) return;
        self.bloom_skip_logged = true;
        bloomUnavailable("{s}", .{reason});
    }

    /// Compile the bloom shaders before a glow-enabled paint is queued.
    /// No-op once built. Keeping this opt-in avoids the ~50 ms cost for
    /// configs that never enable glow without charging the first WM_PAINT.
    /// Returns `true` when every shader is ready to use.
    pub fn prepareBloomShaders(self: *Renderer) bool {
        if (self.bloomShadersReady()) return true;
        if (self.bloom_prepare_attempted) return false;
        self.bloom_prepare_attempted = true;

        const dev = self.device orelse {
            bloomUnavailable("no device", .{});
            return false;
        };
        const dev_vtbl = dev.*.lpVtbl;
        const create_vs_fn = dev_vtbl.*.CreateVertexShader orelse {
            bloomUnavailable("CreateVertexShader unavailable", .{});
            return false;
        };
        const create_ps_fn = dev_vtbl.*.CreatePixelShader orelse {
            bloomUnavailable("CreatePixelShader unavailable", .{});
            return false;
        };
        const hlsl = @embedFile("../shaders/main.hlsl");

        const BloomEntry = struct {
            entry: [*:0]const u8,
            target: [*:0]const u8,
            /// compiled_shaders.zig declaration carrying it precompiled.
            decl: []const u8,
        };
        const bloom_entries = [_]BloomEntry{
            .{ .entry = "VSFullscreen", .target = "vs_5_0", .decl = "vs_fullscreen_bytecode" },
            .{ .entry = "PSGlowExtract", .target = "ps_5_0", .decl = "ps_glow_extract_bytecode" },
            .{ .entry = "PSGlowOcclude", .target = "ps_5_0", .decl = "ps_glow_occlude_bytecode" },
            .{ .entry = "PSKawaseDown", .target = "ps_5_0", .decl = "ps_kawase_down_bytecode" },
            .{ .entry = "PSKawaseUp", .target = "ps_5_0", .decl = "ps_kawase_up_bytecode" },
            .{ .entry = "PSGlowComposite", .target = "ps_5_0", .decl = "ps_glow_composite_bytecode" },
        };

        var bloom_blobs: [bloom_entries.len]?*ID3DBlob = .{null} ** bloom_entries.len;
        defer for (&bloom_blobs) |*b| blobRelease(b.*);
        var bloom_code: [bloom_entries.len][]const u8 = undefined;

        inline for (bloom_entries, 0..) |be, idx| {
            if (precompiledMainHlsl(be.decl)) |bytes| {
                bloom_code[idx] = bytes;
            } else {
                var blob: ?*ID3DBlob = null;
                var err_b: ?*ID3DBlob = null;
                defer blobRelease(err_b);
                const hr_b = D3DCompile(hlsl.ptr, hlsl.len, null, null, null, be.entry, be.target, 0, 0, &blob, &err_b);
                if (hr_b != 0 or blob == null) {
                    dumpBlobAsText("[D3DCompile bloom] ", err_b);
                    bloomUnavailable("'{s}' compile failed hr=0x{x}", .{ be.entry, @as(u32, @bitCast(hr_b)) });
                    return false;
                }
                bloom_blobs[idx] = blob;
                const bp = blobPtr(blob) orelse {
                    bloomUnavailable("'{s}' produced no bytecode", .{be.entry});
                    return false;
                };
                bloom_code[idx] = @as([*]const u8, @ptrCast(bp))[0..blobSize(blob)];
            }
        }

        if (self.vs_fullscreen == null) {
            var vs_fs: ?*c.ID3D11VertexShader = null;
            if (c.FAILED(create_vs_fn(dev, bloom_code[0].ptr, bloom_code[0].len, null, &vs_fs)) or vs_fs == null) {
                bloomUnavailable("CreateVertexShader rejected '{s}'", .{bloom_entries[0].entry});
                return false;
            }
            self.vs_fullscreen = vs_fs;
        }

        inline for (.{ 1, 2, 3, 4, 5 }, .{ &self.ps_glow_extract, &self.ps_glow_occlude, &self.ps_kawase_down, &self.ps_kawase_up, &self.ps_glow_composite }) |idx, field| {
            if (field.* == null) {
                const bp = bloom_code[idx].ptr;
                const bs = bloom_code[idx].len;
                var ps_out: ?*c.ID3D11PixelShader = null;
                if (c.FAILED(create_ps_fn(dev, bp, bs, null, &ps_out)) or ps_out == null) {
                    bloomUnavailable("CreatePixelShader rejected '{s}'", .{bloom_entries[idx].entry});
                    return false;
                }
                field.* = ps_out;
            }
        }
        const ready = self.bloomShadersReady();
        if (!ready) {
            bloomUnavailable("a shader slot stayed null after preparation", .{});
        } else if (applog.isEnabled()) {
            // Say so on success too: preparation runs once, and without this
            // line a silent log cannot distinguish "bloom is fine" from "this
            // build predates the failure reporting".
            applog.appLog("[d3d] bloom shaders ready ({d} entries)\n", .{bloom_entries.len});
        }
        return ready;
    }

    /// Compile `VSCustomPost` from main.hlsl the first time it's needed.
    /// No-op when already built. Deferred to
    /// `loadCustomShaderPipelines` to skip the ~20 ms D3DCompile when
    /// no custom shaders are configured.
    fn ensureVsCustomPost(self: *Renderer, dev: *c.ID3D11Device) void {
        if (self.vs_custom_post != null) return;
        const dev_vtbl = dev.*.lpVtbl;
        const create_vs_fn = dev_vtbl.*.CreateVertexShader orelse return;
        const hlsl = @embedFile("../shaders/main.hlsl");
        var vcp_blob: ?*ID3DBlob = null;
        var vcp_err: ?*ID3DBlob = null;
        defer blobRelease(vcp_blob);
        defer blobRelease(vcp_err);
        const vcp_code: []const u8 = precompiledMainHlsl("vs_custom_post_bytecode") orelse code: {
            const hr_vcp = D3DCompile(hlsl.ptr, hlsl.len, null, null, null, "VSCustomPost", "vs_5_0", 0, 0, &vcp_blob, &vcp_err);
            if (hr_vcp != 0 or vcp_blob == null) {
                applog.appLog("[d3d] VSCustomPost D3DCompile FAILED hr=0x{x}\n", .{@as(u32, @bitCast(hr_vcp))});
                dumpBlobAsText("[D3DCompile VSCustomPost] ", vcp_err);
                return;
            }
            break :code @as([*]const u8, @ptrCast(blobPtr(vcp_blob).?))[0..blobSize(vcp_blob)];
        };
        const vcp_p = vcp_code.ptr;
        const vcp_s = vcp_code.len;
        var vs_cp: ?*c.ID3D11VertexShader = null;
        if (c.FAILED(create_vs_fn(dev, vcp_p, vcp_s, null, &vs_cp)) or vs_cp == null) {
            applog.appLog("[d3d] VSCustomPost create shader FAILED\n", .{});
            return;
        }
        self.vs_custom_post = vs_cp;
        applog.appLog("[d3d] VSCustomPost compiled ok\n", .{});
    }

    /// Compile the [shaders] chain into `default_chain`: read each GLSL file
    /// listed in config, declare their highlight groups to the core (the
    /// main renderer: `declare_hl_groups`) so the chain's bit range is known,
    /// then cross-compile with that range and D3DCompile each pass. A pass
    /// that fails is logged and skipped; the rest of the chain runs.
    /// Every compiled chain is dropped first; the caller follows with
    /// syncShaderChainsFromCore, which compiles the named chains again and
    /// installs the active one. custom_shader_pipelines is not touched here,
    /// so a frame drawn while D3DCompile pumps messages runs the previous
    /// chain whole.
    pub fn loadCustomShaderPipelines(self: *Renderer, cfg: *const core.config.Config, corep: ?*core.zonvie_core, declare_hl_groups: bool) void {
        self.dropCompiledChains();
        self.shader_hl_groups_source.clearRetainingCapacity();

        const enabled = cfg.shaders.enabled and cfg.shaders.paths.len != 0;
        // Read before anything compiles: the declaration the sources make
        // decides the bit range every pass is compiled with.
        var sources: std.ArrayListUnmanaged(?[]u8) = .empty;
        defer {
            for (sources.items) |s| if (s) |text| self.alloc.free(text);
            sources.deinit(self.alloc);
        }
        if (enabled) {
            sources.ensureTotalCapacity(self.alloc, cfg.shaders.paths.len) catch return;
            for (cfg.shaders.paths) |path| {
                const glsl = self.readCustomShaderSource(path) catch |e| blk: {
                    applog.appLog("[CustomShader] skipped {s}: {any}\n", .{ path, e });
                    break :blk null;
                };
                sources.appendAssumeCapacity(glsl);
                const text = glsl orelse continue;
                // A shader whose text cannot be kept still loads; it just
                // declares no hl groups.
                if (self.shader_hl_groups_source.ensureUnusedCapacity(self.alloc, text.len + 1)) |_| {
                    self.shader_hl_groups_source.appendSliceAssumeCapacity(text);
                    self.shader_hl_groups_source.appendAssumeCapacity('\n');
                } else |_| {}
            }
        }
        var hl_shift: u8 = 0;
        var hl_count: u8 = core.frontend_rules.max_hl_groups;
        if (corep) |cp| {
            if (declare_hl_groups) {
                const hl_src = self.shader_hl_groups_source.items;
                core.zonvie_core_set_shader_hl_groups(cp, hl_src.ptr, hl_src.len);
            }
            var state = std.mem.zeroes(core.zonvie_shader_state);
            core.zonvie_core_shader_state(cp, &state);
            hl_shift = state.default_hl_shift;
            hl_count = state.default_hl_count;
        }

        if (!enabled) return;
        const dev = self.device orelse return;

        // Compile the custom-post VS lazily — only when at least one
        // user shader is about to be loaded. Skipping this in
        // shaders-disabled startups saves ~20 ms.
        self.ensureVsCustomPost(dev);

        for (cfg.shaders.paths, sources.items) |path, src| {
            const glsl = src orelse continue;
            const pipeline = self.compileCustomShader(dev, path, glsl, cfg.shaders.preserve_alpha, hl_shift, hl_count, null) catch |e| {
                applog.appLog("[CustomShader] skipped {s}: {any}\n", .{ path, e });
                continue;
            };
            self.default_chain.append(self.alloc, pipeline) catch {
                var dead = pipeline;
                dead.deinit();
                continue;
            };
        }
        applog.appLog(
            "[CustomShader] loaded {d}/{d} custom shaders, anyNeedsAnimation={}\n",
            .{ self.default_chain.pipelines.items.len, cfg.shaders.paths.len, self.default_chain.needs_animation },
        );
    }

    fn dropCompiledChains(self: *Renderer) void {
        self.default_chain.deinit(self.alloc);
        for (self.named_chains.items) |*chain| chain.deinit(self.alloc);
        self.named_chains.clearRetainingCapacity();
        self.applied_chain = null;
    }

    /// The core's registry limit (shader_registry.max_chains); the cache
    /// never holds more chains than the core lists.
    const max_named_chains = 16;

    fn findNamedChain(self: *const Renderer, name: []const u8) ?usize {
        for (self.named_chains.items, 0..) |chain, i| {
            if (std.mem.eql(u8, chain.name, name)) return i;
        }
        return null;
    }

    /// UI thread, outside any core callback. Compile every (name, generation)
    /// the core lists that is not cached, report each first compile of a
    /// generation, drop chains the core no longer lists, then apply the
    /// active chain. Each chain is built aside and enters the cache only
    /// once whole; custom_shader_pipelines changes only in the apply, so a
    /// nested tick or paint during a compile sees the previous chain.
    /// `mu` is the lock the core thread's readers of this renderer's shader
    /// flags hold (app.mu for the published main renderer); null for a
    /// renderer no other thread can reach yet. Returns whether the installed
    /// chain changed.
    pub fn syncShaderChainsFromCore(self: *Renderer, corep: ?*core.zonvie_core, cfg: *const core.config.Config, mu: ?*std.Io.Mutex) bool {
        const cp = corep orelse return self.applyActiveShaderChain(null, mu);
        var state = std.mem.zeroes(core.zonvie_shader_state);
        core.zonvie_core_shader_state(cp, &state);

        // The names listed this time; a cached chain not among them is dropped.
        var listed: [max_named_chains][core.SHADER_NAME_MAX + 1]u8 = undefined;
        var listed_len: [max_named_chains]usize = undefined;
        var listed_count: usize = 0;
        var listed_complete = true;

        var index: u32 = 0;
        while (index < state.chain_count) : (index += 1) {
            var info = std.mem.zeroes(core.zonvie_shader_chain_info);
            if (!core.zonvie_core_shader_chain_info(cp, index, &info)) {
                // The registry shrank under us: the list is partial, so
                // nothing may be pruned against it.
                listed_complete = false;
                break;
            }
            const name = std.mem.sliceTo(&info.name, 0);
            if (listed_count < max_named_chains) {
                listed[listed_count] = info.name;
                listed_len[listed_count] = name.len;
                listed_count += 1;
            } else listed_complete = false;

            const cached_index = self.findNamedChain(name);
            const cached_gen: ?u32 = if (cached_index) |i| self.named_chains.items[i].generation else null;
            // The latest definition is compiled once and reported; a failure
            // leaves the cached generation in place. A good generation the
            // cache lost (a reload or device rebuild) is compiled again,
            // unreported.
            var target: u32 = undefined;
            var report: bool = undefined;
            if (info.state == 0 and cached_gen != info.generation) {
                target = info.generation;
                report = true;
            } else if (info.good_generation != 0 and cached_gen != info.good_generation and cached_gen != info.generation) {
                target = info.good_generation;
                report = false;
            } else continue;
            if (cached_index == null and self.named_chains.items.len >= max_named_chains) continue;
            const dev = self.device orelse continue;

            var err: ShaderErrorText = .{};
            const compiled = self.compileNamedChain(dev, cp, name, target, info.hl_shift, info.hl_count, cfg, &err) catch {
                applog.appLog("[CustomShader] chain '{s}' gen {d} failed: {s}\n", .{ name, target, err.text() });
                if (report) {
                    const msg = err.text();
                    core.zonvie_core_shader_chain_result(cp, name.ptr, name.len, target, false, msg.ptr, msg.len);
                }
                continue;
            };
            // That generation is gone; the next notification names the new one.
            var chain = compiled orelse continue;
            const pass_count = chain.pipelines.items.len;
            if (cached_index) |i| {
                var old = self.named_chains.items[i];
                self.named_chains.items[i] = chain;
                old.deinit(self.alloc);
            } else {
                self.named_chains.append(self.alloc, chain) catch {
                    chain.deinit(self.alloc);
                    continue;
                };
            }
            applog.appLog("[CustomShader] chain '{s}' gen {d} compiled ({d} passes)\n", .{ name, target, pass_count });
            if (report) core.zonvie_core_shader_chain_result(cp, name.ptr, name.len, target, true, null, 0);
        }

        // A name the core no longer lists (undefine, session reset) is not
        // drawn again; with it active the core has already fallen back. A
        // revision that moved during the listing leaves it unpruned: the
        // change's on_shader_chains_changed posts WM_APP_SHADER_CHAINS again
        // (shader_chains_posted was cleared before this sync read the state).
        var after = std.mem.zeroes(core.zonvie_shader_state);
        core.zonvie_core_shader_state(cp, &after);
        if (core.frontend_rules.shaderChainsPrunable(state.revision, after.revision, listed_complete)) {
            var i: usize = 0;
            while (i < self.named_chains.items.len) {
                const cached = self.named_chains.items[i].name;
                const still_listed = for (listed[0..listed_count], listed_len[0..listed_count]) |*n, len| {
                    if (std.mem.eql(u8, n[0..len], cached)) break true;
                } else false;
                if (still_listed) {
                    i += 1;
                    continue;
                }
                applog.appLog("[CustomShader] chain '{s}' dropped\n", .{cached});
                // An installed copy of it keeps drawing until the apply below
                // installs what the core now selects.
                var dead = self.named_chains.orderedRemove(i);
                dead.deinit(self.alloc);
            }
        }

        return self.applyActiveShaderChain(cp, mu);
    }

    /// One generation of a named chain, all or nothing: one failed pass fails
    /// the chain (unlike config.toml's chain, which skips the pass), with the
    /// reason in `err`. Null when the core no longer holds that generation.
    fn compileNamedChain(
        self: *Renderer,
        dev: *c.ID3D11Device,
        corep: *core.zonvie_core,
        name: []const u8,
        generation: u32,
        hl_shift: u8,
        hl_count: u8,
        cfg: *const core.config.Config,
        err: *ShaderErrorText,
    ) error{CompileFailed}!?CompiledChain {
        const handle = core.zonvie_core_shader_chain_sources(corep, name.ptr, name.len, generation) orelse return null;
        defer core.zonvie_shader_sources_destroy(handle);
        const preserve_alpha = switch (core.zonvie_shader_sources_preserve_alpha(handle)) {
            0 => false,
            1 => true,
            else => cfg.shaders.preserve_alpha,
        };
        var chain: CompiledChain = .{ .generation = generation };
        errdefer chain.deinit(self.alloc);
        chain.name = self.alloc.dupe(u8, name) catch {
            err.set("out of memory", .{});
            return error.CompileFailed;
        };
        self.ensureVsCustomPost(dev);
        const pass_count = core.zonvie_shader_sources_count(handle);
        var pass: u32 = 0;
        while (pass < pass_count) : (pass += 1) {
            var len: usize = 0;
            const ptr = core.zonvie_shader_sources_get(handle, pass, &len);
            const glsl: []const u8 = if (ptr) |p| p[0..len] else "";
            var label_buf: [128]u8 = undefined;
            const label = std.fmt.bufPrint(&label_buf, "chain '{s}' gen {d} pass {d}", .{ name, generation, pass + 1 }) catch name;
            var pass_err: ShaderErrorText = .{};
            const pipeline = self.compileCustomShader(dev, label, glsl, preserve_alpha, hl_shift, hl_count, &pass_err) catch |e| {
                if (pass_err.len == 0) pass_err.set("{s}", .{@errorName(e)});
                err.set("pass {d}: {s}", .{ pass + 1, pass_err.text() });
                return error.CompileFailed;
            };
            chain.append(self.alloc, pipeline) catch {
                var dead = pipeline;
                dead.deinit();
                err.set("out of memory", .{});
                return error.CompileFailed;
            };
        }
        return chain;
    }

    /// UI thread. Point custom_shader_pipelines and the flags derived from it
    /// at the core's active chain. Compiles nothing and calls the core only
    /// to read its state. A named chain not compiled (pending or failed)
    /// keeps the current chain; before the first install the [shaders]
    /// chain stands in for it. Returns whether the installed chain changed.
    /// `mu` as for syncShaderChainsFromCore.
    pub fn applyActiveShaderChain(self: *Renderer, corep: ?*core.zonvie_core, mu: ?*std.Io.Mutex) bool {
        var state = std.mem.zeroes(core.zonvie_shader_state);
        if (corep) |cp| core.zonvie_core_shader_state(cp, &state);

        var names: [max_named_chains][]const u8 = undefined;
        const name_count = @min(self.named_chains.items.len, max_named_chains);
        for (self.named_chains.items[0..name_count], 0..) |chain, i| names[i] = chain.name;
        const has_default = self.default_chain.pipelines.items.len != 0;
        var choice = core.frontend_rules.shaderActiveChoice(state.active_kind, std.mem.sliceTo(&state.active_name, 0), names[0..name_count], has_default);
        if (choice == .keep_current) {
            if (self.applied_chain != null) return false;
            choice = if (has_default) .default else .none;
        }

        var next: AppliedChain = .{ .kind = .none };
        var src: []const CustomShaderPipeline = &.{};
        switch (choice) {
            .keep_current => unreachable,
            .none => {},
            .default => {
                next.kind = .default;
                src = self.default_chain.pipelines.items;
            },
            .named => |i| {
                const chain = &self.named_chains.items[i];
                next.kind = .named;
                @memcpy(next.name_buf[0..chain.name.len], chain.name);
                next.name_len = chain.name.len;
                next.generation = chain.generation;
                src = chain.pipelines.items;
            },
        }
        if (self.applied_chain) |applied| {
            if (applied.kind == next.kind and applied.generation == next.generation and
                std.mem.eql(u8, applied.name(), next.name())) return false;
        }
        if (!self.installPipelines(src, mu)) return false;
        self.applied_chain = next;
        switch (next.kind) {
            .none => applog.appLog("[CustomShader] active chain -> none\n", .{}),
            .default => applog.appLog("[CustomShader] active chain -> default\n", .{}),
            .named => applog.appLog("[CustomShader] active chain -> '{s}'\n", .{next.name()}),
        }
        return true;
    }

    /// Replace custom_shader_pipelines with copies of `src` (COM references
    /// shared) and re-derive the flags. The copies are built first and
    /// swapped in whole, under `mu` when given, so neither a frame nor the
    /// core thread ever sees a partial list. The feedback history and the
    /// below-floats target belong to the previous chain: the next frame must
    /// not read the old chain's output as iPrevFrame. False (nothing changed)
    /// on OOM. A `src` that is already installed is a no-op.
    fn installPipelines(self: *Renderer, src: []const CustomShaderPipeline, mu: ?*std.Io.Mutex) bool {
        if (src.len == self.custom_shader_pipelines.items.len) {
            const same = for (src, self.custom_shader_pipelines.items) |a, b| {
                if (a.pixel_shader != b.pixel_shader) break false;
            } else true;
            if (same) return true;
        }
        var next: std.ArrayListUnmanaged(CustomShaderPipeline) = .empty;
        next.ensureTotalCapacity(self.alloc, src.len) catch return false;
        var flags: CompiledChain = .{};
        for (src) |sp| {
            const path = self.alloc.dupe(u8, sp.source_path) catch {
                for (next.items) |*p| p.deinit();
                next.deinit(self.alloc);
                return false;
            };
            var copy = sp;
            copy.alloc = self.alloc;
            copy.source_path = path;
            if (sp.pixel_shader) |ps| addRef(ps);
            next.appendAssumeCapacity(copy);
            flags.needs_animation = flags.needs_animation or sp.needs_animation;
            flags.uses_edit_inputs = flags.uses_edit_inputs or sp.uses_edit_inputs;
            flags.uses_cell_text = flags.uses_cell_text or sp.uses_cell_text;
            flags.uses_prev_frame = flags.uses_prev_frame or sp.uses_prev_frame;
            flags.uses_below_floats = flags.uses_below_floats or sp.uses_below_floats;
            flags.owns_cursor = flags.owns_cursor or sp.owns_cursor;
        }

        if (mu) |m| m.lockUncancelable(core.clock.io());
        std.mem.swap(std.ArrayListUnmanaged(CustomShaderPipeline), &self.custom_shader_pipelines, &next);
        self.any_custom_shader_needs_animation = flags.needs_animation;
        self.shader_wants_edit_inputs = flags.uses_edit_inputs;
        self.shader_wants_cell_text = flags.uses_cell_text;
        self.shader_wants_prev_frame = flags.uses_prev_frame;
        self.shader_wants_below_floats = flags.uses_below_floats;
        self.shader_owns_cursor = flags.owns_cursor;
        if (mu) |m| m.unlock(core.clock.io());

        for (next.items) |*p| p.deinit();
        next.deinit(self.alloc);
        self.feedback_primed = false;
        if (!self.shader_wants_below_floats) self.releaseBelowFloats();
        return true;
    }

    /// Take `src`'s installed custom chain and compiled bloom shaders instead
    /// of compiling them again; each renderer holds its own COM reference.
    /// Shader objects belong to the device, so this refuses (returns false)
    /// unless both renderers are on the same one.
    pub fn adoptShadersFrom(self: *Renderer, src: *const Renderer) bool {
        const dev = self.device orelse return false;
        if (src.device != dev) return false;

        if (!self.installPipelines(src.custom_shader_pipelines.items, null)) return false;
        if (!self.adoptNamedChainsFrom(src)) return false;

        inline for (.{ "vs_custom_post", "vs_fullscreen", "ps_glow_extract", "ps_glow_occlude", "ps_kawase_down", "ps_kawase_up", "ps_glow_composite" }) |name| {
            if (@field(self, name) == null) {
                if (@field(src, name)) |s| {
                    addRef(s);
                    @field(self, name) = s;
                }
            }
        }
        return true;
    }

    /// Hold the chains `src` compiled from Neovim's definitions, sharing the
    /// COM references: what an external window's window-chain states run.
    /// No compile. Nothing changes when this renderer already holds the same
    /// shaders. False when the two renderers are on different devices or on
    /// OOM, with this renderer's chains as they were. A device mismatch is
    /// refused here rather than asserted: the callers handle a refusal by
    /// compiling the chains on their own device.
    pub fn adoptNamedChainsFrom(self: *Renderer, src: *const Renderer) bool {
        std.debug.assert(!self.window_stage_open);
        const dev = self.device orelse return false;
        if (src.device != dev) return false;
        const theirs = src.named_chains.items;
        if (theirs.len == self.named_chains.items.len) {
            const same = for (theirs, self.named_chains.items) |a, b| {
                if (a.generation != b.generation or !std.mem.eql(u8, a.name, b.name) or a.pipelines.items.len != b.pipelines.items.len) break false;
                const same_shaders = for (a.pipelines.items, b.pipelines.items) |pa, pb| {
                    if (pa.pixel_shader != pb.pixel_shader) break false;
                } else true;
                if (!same_shaders) break false;
            } else true;
            if (same) return true;
        }
        var next: std.ArrayListUnmanaged(CompiledChain) = .empty;
        const fail = struct {
            fn drop(list: *std.ArrayListUnmanaged(CompiledChain), alloc: std.mem.Allocator) bool {
                for (list.items) |*ch| ch.deinit(alloc);
                list.deinit(alloc);
                return false;
            }
        }.drop;
        next.ensureTotalCapacity(self.alloc, theirs.len) catch return false;
        for (theirs) |*chain| {
            var copy: CompiledChain = .{ .generation = chain.generation };
            copy.name = self.alloc.dupe(u8, chain.name) catch return fail(&next, self.alloc);
            for (chain.pipelines.items) |sp| {
                var p = sp;
                p.alloc = self.alloc;
                p.source_path = self.alloc.dupe(u8, sp.source_path) catch {
                    copy.deinit(self.alloc);
                    return fail(&next, self.alloc);
                };
                if (sp.pixel_shader) |ps| addRef(ps);
                copy.append(self.alloc, p) catch {
                    p.deinit();
                    copy.deinit(self.alloc);
                    return fail(&next, self.alloc);
                };
            }
            next.appendAssumeCapacity(copy);
        }
        std.mem.swap(std.ArrayListUnmanaged(CompiledChain), &self.named_chains, &next);
        _ = fail(&next, self.alloc);
        return true;
    }

    /// True when a `@zonvie-owns-cursor` shader can draw the cursor now, so
    /// the native cursor and its glow must not be drawn. The shader draws
    /// every shape from iCurrentCursor; until a rect is published the native
    /// pass stays in charge.
    pub fn shaderDrawsCursorNow(self: *const Renderer) bool {
        return self.shader_owns_cursor and self.custom_shader_pipelines.items.len > 0 and
            self.shader_cursor_current[2] > 0 and self.shader_cursor_current[3] > 0;
    }

    const CustomShaderCompileError = error{
        FileOpenFailed,
        FileReadFailed,
        EmptySource,
        GlslCompileFailed,
        HlslCompileFailed,
        PixelShaderCreateFailed,
        OutOfMemory,
    };

    /// Rewrite SPIRV-Cross-generated HLSL so the PS input/output are
    /// passed as explicit function arguments between `main` and
    /// `frag_main`, instead of file-scope `static` globals.
    ///
    /// Observed on at least one Windows D3D11 driver: the emitted
    /// `static float2 vUV; ... void frag_main() { ...vUV... }` +
    /// `vUV = stage_input.vUV; frag_main();` pattern leaves `vUV`
    /// reading as (0, 0) inside frag_main, and the output static
    /// never populates. Inlining the values via function arguments
    /// sidesteps the issue and produces the same visual result as
    /// equivalent hand-written HLSL.
    ///
    /// Returns a newly-allocated HLSL string (caller frees) on success,
    /// or `error.PatternNotFound` if the expected SPIRV-Cross shape
    /// isn't present (leave the HLSL alone in that case).
    fn patchSpvCrossPsStaticPattern(
        alloc: std.mem.Allocator,
        hlsl: []const u8,
    ) ![]u8 {
        const static_vuv = "\nstatic float2 vUV;\n";
        const static_frag_color = "\nstatic float4 zonvie_fragColor;\n";
        const frag_main_decl = "\nvoid frag_main()\n";
        const main_body_target =
            "    vUV = stage_input.vUV;\n" ++
            "    frag_main();\n" ++
            "    SPIRV_Cross_Output stage_output;\n" ++
            "    stage_output.zonvie_fragColor = zonvie_fragColor;\n";
        const main_body_replacement =
            "    SPIRV_Cross_Output stage_output;\n" ++
            "    frag_main(stage_input.vUV, stage_output.zonvie_fragColor);\n";

        const input_struct_target =
            "struct SPIRV_Cross_Input\n" ++
            "{\n" ++
            "    float2 vUV : TEXCOORD0;\n" ++
            "};\n";
        const input_struct_replacement =
            "struct SPIRV_Cross_Input\n" ++
            "{\n" ++
            "    float4 gl_Position : SV_Position;\n" ++
            "    float2 vUV : TEXCOORD0;\n" ++
            "};\n";

        if (std.mem.indexOf(u8, hlsl, static_vuv) == null) return error.PatternNotFound;
        if (std.mem.indexOf(u8, hlsl, static_frag_color) == null) return error.PatternNotFound;
        if (std.mem.indexOf(u8, hlsl, frag_main_decl) == null) return error.PatternNotFound;
        if (std.mem.indexOf(u8, hlsl, main_body_target) == null) return error.PatternNotFound;

        // Work in an ArrayList; build up via targeted replacements.
        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(alloc);
        try out.appendSlice(alloc, hlsl);

        const replaceOne = struct {
            fn f(a: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), needle: []const u8, repl: []const u8) !void {
                const idx = std.mem.indexOf(u8, buf.items, needle) orelse return;
                try buf.replaceRange(a, idx, needle.len, repl);
            }
        }.f;

        try replaceOne(alloc, &out, main_body_target, main_body_replacement);
        try replaceOne(alloc, &out, static_vuv, "\n");
        try replaceOne(alloc, &out, static_frag_color, "\n");
        try replaceOne(
            alloc,
            &out,
            frag_main_decl,
            "\nvoid frag_main(float2 vUV, out float4 zonvie_fragColor)\n",
        );
        // Include SV_Position in the PS input struct so drivers that
        // strictly match VS-output / PS-input signatures accept the
        // pairing with VSCustomPost (which outputs SV_Position +
        // TEXCOORD0).
        try replaceOne(alloc, &out, input_struct_target, input_struct_replacement);

        return out.toOwnedSlice(alloc);
    }

    /// One [shaders] source file's text, owned by the caller.
    fn readCustomShaderSource(self: *Renderer, source_path: []const u8) CustomShaderCompileError![]u8 {
        const file = std.Io.Dir.cwd().openFile(core.clock.io(), source_path, .{}) catch |e| {
            applog.appLog("[CustomShader] open failed {s}: {any}\n", .{ source_path, e });
            return CustomShaderCompileError.FileOpenFailed;
        };
        defer file.close(core.clock.io());
        var rbuf: [4096]u8 = undefined;
        var fr = file.reader(core.clock.io(), &rbuf);
        const glsl = fr.interface.allocRemaining(self.alloc, .limited(1024 * 1024)) catch {
            return CustomShaderCompileError.FileReadFailed;
        };
        if (glsl.len == 0) {
            self.alloc.free(glsl);
            return CustomShaderCompileError.EmptySource;
        }
        return glsl;
    }

    /// Compile one pass. `source_path` is its label in logs and in the
    /// pipeline; `hl_shift`/`hl_count` the chain's highlight bit range. On
    /// a failure with a compiler message, `err` (when given) receives it.
    fn compileCustomShader(
        self: *Renderer,
        dev: *c.ID3D11Device,
        source_path: []const u8,
        glsl: []const u8,
        preserve_alpha: bool,
        hl_shift: u8,
        hl_count: u8,
        err: ?*ShaderErrorText,
    ) CustomShaderCompileError!CustomShaderPipeline {
        if (glsl.len == 0) return CustomShaderCompileError.EmptySource;

        // Opt-in alpha preservation: define a macro the core's Shadertoy bridge
        // (#ifdef ZONVIE_PRESERVE_ALPHA) reads to keep the terminal's alpha.
        // Only for Shadertoy-style sources; raw shaders require #version first.
        const want_define = preserve_alpha and std.mem.indexOf(u8, glsl, "mainImage") != null;
        var combined: ?[]u8 = null;
        defer if (combined) |cb| self.alloc.free(cb);
        const src_for_compile: []const u8 = if (want_define) blk: {
            const prefix = "#define ZONVIE_PRESERVE_ALPHA 1\n";
            const buf = self.alloc.alloc(u8, prefix.len + glsl.len) catch
                return CustomShaderCompileError.OutOfMemory;
            @memcpy(buf[0..prefix.len], prefix);
            @memcpy(buf[prefix.len..], glsl);
            combined = buf;
            break :blk buf;
        } else glsl;

        var result = core.zonvie_shader_compile_glsl_ex(
            @ptrCast(src_for_compile.ptr),
            src_for_compile.len,
            .hlsl,
            hl_shift,
            hl_count,
        );
        defer core.zonvie_shader_result_destroy(&result);
        if (result.error_msg) |err_ptr| {
            const err_span = std.mem.span(err_ptr);
            applog.appLog("[CustomShader] GLSL->HLSL failed for {s}: {s}\n", .{ source_path, err_span });
            if (err) |e| e.set("{s}", .{err_span});
            return CustomShaderCompileError.GlslCompileFailed;
        }
        const hlsl_ptr = result.data orelse return CustomShaderCompileError.GlslCompileFailed;
        const hlsl_len = result.data_len;

        // SPIRV-Cross emits a `static float2 vUV; ... static float4
        // zonvie_fragColor; ... void frag_main() { ... }` pattern where
        // main() writes to the statics, calls frag_main(), and copies
        // the output static into the SPIRV_Cross_Output struct. On at
        // least one Windows D3D11 driver we tested, that cross-function
        // static pattern does not propagate values between main and
        // frag_main — the PS samples iChannel0 at (0,0) for every
        // fragment (effectively `vUV == (0,0)` and later the output
        // static is uninitialized on readback). Post-process the HLSL
        // to convert the static pattern into explicit function
        // arguments, which compiles down to deterministic DXBC that
        // works across all drivers we've tested.
        const patched_hlsl = patchSpvCrossPsStaticPattern(self.alloc, hlsl_ptr[0..hlsl_len]) catch |e| blk: {
            applog.appLog("[CustomShader] patchSpvCrossPsStaticPattern failed: {any} (using original)\n", .{e});
            break :blk null;
        };
        defer if (patched_hlsl) |p| self.alloc.free(p);

        const hlsl_for_compile: []const u8 = patched_hlsl orelse hlsl_ptr[0..hlsl_len];

        applog.appLog("[CustomShader] ---- HLSL BEGIN ({s}, {d} bytes) ----\n", .{ source_path, hlsl_for_compile.len });
        applog.appLog("{s}\n", .{hlsl_for_compile});
        applog.appLog("[CustomShader] ---- HLSL END ----\n", .{});

        var ps_blob: ?*ID3DBlob = null;
        var err_blob: ?*ID3DBlob = null;
        const hr = D3DCompile(
            @ptrCast(hlsl_for_compile.ptr),
            hlsl_for_compile.len,
            null,
            null,
            null,
            "main",
            "ps_5_0",
            0,
            0,
            &ps_blob,
            &err_blob,
        );
        defer blobRelease(err_blob);
        if (c.FAILED(hr)) {
            dumpBlobAsText("[CustomShader] D3DCompile error: ", err_blob);
            applog.appLog("[CustomShader] D3DCompile hr=0x{x} for {s}\n", .{ @as(u32, @bitCast(hr)), source_path });
            if (err) |e| {
                if (blobPtr(err_blob)) |p| {
                    const bytes = @as([*]const u8, @ptrCast(p))[0..blobSize(err_blob)];
                    e.set("{s}", .{std.mem.trimEnd(u8, bytes, "\x00\r\n")});
                } else e.set("D3DCompile hr=0x{x}", .{@as(u32, @bitCast(hr))});
            }
            return CustomShaderCompileError.HlslCompileFailed;
        }
        // Even on success, D3DCompile may emit warnings via err_blob.
        // Those would hint at unused cbuffer fields, register binding
        // collisions, etc. that can cause silent-black symptoms.
        if (err_blob != null) {
            dumpBlobAsText("[CustomShader] D3DCompile warnings: ", err_blob);
        }
        defer blobRelease(ps_blob);

        const ps_ptr = blobPtr(ps_blob) orelse return CustomShaderCompileError.HlslCompileFailed;
        const ps_size = blobSize(ps_blob);

        var ps_out: ?*c.ID3D11PixelShader = null;
        const dev_vtbl = dev.*.lpVtbl;
        const create_ps = dev_vtbl.*.CreatePixelShader orelse return CustomShaderCompileError.PixelShaderCreateFailed;
        const hr2 = create_ps(dev, ps_ptr, ps_size, null, &ps_out);
        if (c.FAILED(hr2) or ps_out == null) {
            if (err) |e| e.set("CreatePixelShader hr=0x{x}", .{@as(u32, @bitCast(hr2))});
            return CustomShaderCompileError.PixelShaderCreateFailed;
        }

        const path_copy = self.alloc.dupe(u8, source_path) catch {
            if (ps_out) |ps| {
                const ps_vtbl = ps.*.lpVtbl;
                if (ps_vtbl.*.Release) |rel| _ = rel(ps);
            }
            return CustomShaderCompileError.OutOfMemory;
        };
        return .{
            .alloc = self.alloc,
            .source_path = path_copy,
            .pixel_shader = ps_out,
            .needs_animation = core.frontend_rules.shaderNeedsAnimation(glsl),
            .uses_edit_inputs = core.frontend_rules.shaderUsesEditInputs(glsl),
            .uses_cell_text = core.frontend_rules.shaderUsesCellText(glsl),
            .uses_prev_frame = core.frontend_rules.shaderUsesPrevFrame(glsl),
            .uses_below_floats = core.frontend_rules.shaderUsesBelowFloats(glsl),
            .owns_cursor = core.frontend_rules.shaderOwnsCursor(glsl),
        };
    }

    /// Update the Ghostty 1.1+ cursor uniforms. rect is (x, y, w, h)
    /// in drawable pixels within the shader "screen" universe (main
    /// window's drawable). color is straight RGBA in [0, 1]. Called
    /// on cursor position/color change only; if the incoming rect and
    /// color match the current state, the call is a no-op so shaders
    /// continue to see the last change's iTimeCursorChange.
    pub fn setCursorShaderState(self: *Renderer, rect: [4]f32, color: [4]f32) void {
        const same_rect =
            rect[0] == self.shader_cursor_current[0] and
            rect[1] == self.shader_cursor_current[1] and
            rect[2] == self.shader_cursor_current[2] and
            rect[3] == self.shader_cursor_current[3];
        const same_color =
            color[0] == self.shader_cursor_current_color[0] and
            color[1] == self.shader_cursor_current_color[1] and
            color[2] == self.shader_cursor_current_color[2] and
            color[3] == self.shader_cursor_current_color[3];
        if (same_rect and same_color) return;

        self.shader_cursor_previous = self.shader_cursor_current;
        self.shader_cursor_previous_color = self.shader_cursor_current_color;
        self.shader_cursor_current = rect;
        self.shader_cursor_current_color = color;

        // iTimeCursorChange is in the same "seconds since shader start"
        // space as iTime, so recompute from QPC here.
        self.shader_cursor_change_time = self.shaderTimeNow();
    }

    /// Seconds since the shader clock started, in the same base as iTime.
    /// Zero before the first shaded frame, which callers read as "no time
    /// origin yet".
    pub fn shaderTimeNow(self: *const Renderer) f32 {
        if (self.custom_shader_start_qpc == 0) return 0;
        var freq: c.LARGE_INTEGER = undefined;
        var now: c.LARGE_INTEGER = undefined;
        _ = c.QueryPerformanceFrequency(&freq);
        _ = c.QueryPerformanceCounter(&now);
        const denom: f64 = @floatFromInt(freq.QuadPart);
        if (denom == 0) return 0;
        return @floatCast(@as(f64, @floatFromInt(now.QuadPart - self.custom_shader_start_qpc)) / denom);
    }

    /// A window moved, not the cursor: carry both cursor rects by the move
    /// without stamping iTimeCursorChange, or the next forward reads as a
    /// jump and fires a trail from the old spot (macOS
    /// SurfaceShaderCursor.reanchor).
    pub fn reanchorCursorShader(self: *Renderer, dx: f32, dy: f32) void {
        self.shader_cursor_current[0] += dx;
        self.shader_cursor_current[1] += dy;
        self.shader_cursor_previous[0] += dx;
        self.shader_cursor_previous[1] += dy;
    }

    /// Populate `custom_shader_uniforms_cb` with Shadertoy-style uniforms
    /// for the current frame. Safe to call every frame; lazily creates
    /// the constant buffer on first use.
    fn updateCustomShaderUniforms(self: *Renderer, ctx: *c.ID3D11DeviceContext, ctx_vtbl: anytype) void {
        if (self.custom_shader_pipelines.items.len == 0) return;

        const cb = self.ensureShaderUniformsCb() orelse return;
        // The row frame's window stage already made this frame's block (and
        // advanced the clock and the frame counter for it): the whole-surface
        // chain gets the same value.
        if (self.window_chain_count != 0 and self.window_frame_uniforms_pending) {
            self.window_frame_uniforms_pending = false;
            _ = writeShaderUniforms(ctx, ctx_vtbl, cb, &self.window_frame_uniforms);
            return;
        }
        const u = self.composeFrameUniforms();
        if (!writeShaderUniforms(ctx, ctx_vtbl, cb, &u)) return;

        self.custom_shader_frame_index +%= 1;
    }

    /// The constant buffer the custom chains read at b1, created on first
    /// use.
    fn ensureShaderUniformsCb(self: *Renderer) ?*c.ID3D11Buffer {
        const dev = self.device orelse return null;
        if (self.custom_shader_uniforms_cb == null) {
            var bd: c.D3D11_BUFFER_DESC = std.mem.zeroes(c.D3D11_BUFFER_DESC);
            bd.ByteWidth = @sizeOf(core.zonvie_shader_uniforms);
            bd.Usage = c.D3D11_USAGE_DYNAMIC;
            bd.BindFlags = c.D3D11_BIND_CONSTANT_BUFFER;
            bd.CPUAccessFlags = c.D3D11_CPU_ACCESS_WRITE;
            const dev_vtbl = dev.*.lpVtbl;
            const create_buf = dev_vtbl.*.CreateBuffer orelse return null;
            var cb: ?*c.ID3D11Buffer = null;
            if (c.FAILED(create_buf(dev, &bd, null, &cb)) or cb == null) return null;
            self.custom_shader_uniforms_cb = cb;
        }
        return self.custom_shader_uniforms_cb;
    }

    /// Map / Unmap — cheap for a 160-byte dynamic CB. False when the map
    /// failed and nothing was written.
    fn writeShaderUniforms(ctx: *c.ID3D11DeviceContext, ctx_vtbl: anytype, cb: *c.ID3D11Buffer, u: *const core.zonvie_shader_uniforms) bool {
        const map_fn = ctx_vtbl.*.Map orelse return false;
        const unmap_fn = ctx_vtbl.*.Unmap orelse return false;
        var mapped: c.D3D11_MAPPED_SUBRESOURCE = undefined;
        const hr_map = map_fn(ctx, @ptrCast(cb), 0, c.D3D11_MAP_WRITE_DISCARD, 0, &mapped);
        if (c.FAILED(hr_map)) return false;
        @memcpy(@as([*]u8, @ptrCast(mapped.pData))[0..@sizeOf(core.zonvie_shader_uniforms)], @as([*]const u8, @ptrCast(u))[0..@sizeOf(core.zonvie_shader_uniforms)]);
        unmap_fn(ctx, @ptrCast(cb), 0);
        return true;
    }

    /// This frame's Shadertoy uniform block. Advances the shader clock
    /// (iTimeDelta, the frame-rate average); the caller advances the frame
    /// counter once the block is used.
    fn composeFrameUniforms(self: *Renderer) core.zonvie_shader_uniforms {
        var freq: c.LARGE_INTEGER = undefined;
        var now: c.LARGE_INTEGER = undefined;
        _ = c.QueryPerformanceFrequency(&freq);
        _ = c.QueryPerformanceCounter(&now);
        if (self.custom_shader_start_qpc == 0) {
            self.custom_shader_start_qpc = now.QuadPart;
            self.custom_shader_last_qpc = now.QuadPart;
        }
        const denom: f64 = @floatFromInt(freq.QuadPart);
        const iTime: f32 = @floatCast(@as(f64, @floatFromInt(now.QuadPart - self.custom_shader_start_qpc)) / denom);
        const dt_ticks = now.QuadPart - self.custom_shader_last_qpc;
        const dt: f32 = @floatCast(@as(f64, @floatFromInt(@max(@as(i64, 0), dt_ticks))) / denom);
        self.custom_shader_last_qpc = now.QuadPart;
        if (dt > 0) {
            const instant: f32 = 1.0 / dt;
            self.custom_shader_ema_frame_rate =
                self.custom_shader_ema_frame_rate * 0.9 + instant * 0.1;
        }

        var u: core.zonvie_shader_uniforms = std.mem.zeroes(core.zonvie_shader_uniforms);
        // If an external window set the screen-space override, use it —
        // iResolution is the main window's drawable size (the shader's
        // "universe") and iWindowOffset/iWindowSize locate this HWND
        // within that universe. Otherwise the HWND is its own screen.
        if (self.shader_screen_w != 0 and self.shader_screen_h != 0) {
            u.iResolution[0] = @floatFromInt(self.shader_screen_w);
            u.iResolution[1] = @floatFromInt(self.shader_screen_h);
            u.iWindowOffset[0] = self.shader_window_offset_x;
            u.iWindowOffset[1] = self.shader_window_offset_y;
            u.iWindowSize[0] = @floatFromInt(self.width);
            u.iWindowSize[1] = @floatFromInt(self.height);
        } else {
            u.iResolution[0] = @floatFromInt(self.width);
            u.iResolution[1] = @floatFromInt(self.height);
            u.iWindowOffset[0] = 0;
            u.iWindowOffset[1] = 0;
            u.iWindowSize[0] = @floatFromInt(self.width);
            u.iWindowSize[1] = @floatFromInt(self.height);
        }
        u.iResolution[2] = 1.0;
        u.iTime = iTime;
        u.iTimeDelta = dt;
        u.iFrame = self.custom_shader_frame_index;
        u.iSampleRate = 44100.0;
        u.iFrameRate = self.custom_shader_ema_frame_rate;
        // Ghostty 1.1+ cursor uniforms.
        u.iCurrentCursor = self.shader_cursor_current;
        u.iPreviousCursor = self.shader_cursor_previous;
        u.iCurrentCursorColor = self.shader_cursor_current_color;
        u.iPreviousCursorColor = self.shader_cursor_previous_color;
        u.iTimeCursorChange = self.shader_cursor_change_time;
        core.fillEditUniforms(
            &u,
            @floatFromInt(self.cell_w_px),
            @floatFromInt(self.cell_h_px),
            .{
                @floatFromInt(if (self.shader_cursor_cell_px[0] > 0) self.shader_cursor_cell_px[0] else self.cell_w_px),
                @floatFromInt(if (self.shader_cursor_cell_px[1] > 0) self.shader_cursor_cell_px[1] else self.cell_h_px),
            },
            self.shader_grid_origin,
            self.cell_age_cache.last_edit,
            self.cursor_blink_on,
            self.shader_wants_edit_inputs,
        );
        if (self.shader_core) |cp| core.zonvie_shader_fill_colors(cp, &u);
        u.iRootRows = self.shader_root_rows;
        u.iLayerCount = self.shader_layer_count;
        u.iLayers = self.shader_layers;
        // Shadertoy iDate: (year, month [1..12], day, seconds-in-day).
        // Shadertoy's howto just lists the fields as "Year, month, day,
        // time in seconds" without spelling out indexing. Forward
        // SYSTEMTIME.wMonth verbatim (already 1..12) which matches the
        // most common interpretation community shaders assume.
        {
            var st: c.SYSTEMTIME = undefined;
            c.GetLocalTime(&st);
            const secs_in_day: f32 =
                @as(f32, @floatFromInt(st.wHour)) * 3600.0 +
                @as(f32, @floatFromInt(st.wMinute)) * 60.0 +
                @as(f32, @floatFromInt(st.wSecond)) +
                @as(f32, @floatFromInt(st.wMilliseconds)) / 1000.0;
            u.iDate[0] = @floatFromInt(st.wYear);
            u.iDate[1] = @floatFromInt(st.wMonth);
            u.iDate[2] = @floatFromInt(st.wDay);
            u.iDate[3] = secs_in_day;
        }
        // iMouse unimplemented on Windows — stays zero.
        return u;
    }

    /// Apply the custom shader chain. Reads a scratch copy of back_tex
    /// through `custom_shader_scratch_srv` and writes directly into the
    /// current swapchain backbuffer. This
    /// keeps back_tex untouched between frames, so animation frames
    /// can resample the original terminal contents instead of feeding
    /// the previous shader output back into the shader input (otherwise
    /// starfield/negative recursively compound over time). Returns
    /// `true` when it wrote to the swapchain, so the caller can skip
    /// its own back→bb copy.
    fn drawCustomShaderPass(
        self: *Renderer,
        ctx: *c.ID3D11DeviceContext,
        ctx_vtbl: anytype,
    ) bool {
        const pipelines = self.custom_shader_pipelines.items;
        if (pipelines.len == 0) return false;
        // With window chains the frame is the copy their results were
        // pasted into; back_tex keeps the retained rows only.
        const back = (if (self.window_chain_count != 0) self.windowCompositeTex() else null) orelse self.back_tex orelse {
            if (applog.isEnabled()) applog.appLog("[CustomShader] skip: back_tex null\n", .{});
            return false;
        };
        // Write into whichever swapchain buffer DXGI says is current.
        // Hardcoding index 0 mismatches the "Present uses current bb"
        // semantics in flip-model configurations where
        // GetCurrentBackBufferIndex actually rotates (IDXGISwapChain3).
        // Never fall back to RTV 0 for a different current index. Returning
        // false makes every caller perform its normal back_tex -> current-bb
        // copy; claiming shader success here would Present an untouched buffer.
        const sc_idx: usize = @intCast(self.currentSwapchainIndex());
        const out_rtv = if (sc_idx < self.bb_rtvs.len) self.bb_rtvs[sc_idx] orelse {
            if (applog.isEnabled()) applog.appLog("[CustomShader] skip: no bb_rtv for idx={d}\n", .{sc_idx});
            return false;
        } else return false;
        // Prefer the custom-post VS (output field name `vUV` matches the
        // SPIRV-Cross PS input). Fall back to VSFullscreen if the custom
        // VS failed to compile — on drivers where the name-match quirk
        // does not apply this still works correctly.
        const vs_fs = self.vs_custom_post orelse self.vs_fullscreen orelse {
            if (applog.isEnabled()) applog.appLog("[CustomShader] skip: vs_custom_post and vs_fullscreen both null\n", .{});
            return false;
        };
        const sampler = self.bilinear_sampler orelse {
            if (applog.isEnabled()) applog.appLog("[CustomShader] skip: bilinear_sampler null\n", .{});
            return false;
        };

        self.ensureCustomShaderScratch();
        if (pipelines.len > 1) self.ensureCustomShaderPong();
        // Edit-effect inputs, allocated only when a shader reads them.
        var prev_frame_srv: ?*c.ID3D11ShaderResourceView = null;
        var cell_age_srv_bind: ?*c.ID3D11ShaderResourceView = null;
        var cell_text_srv_bind: ?*c.ID3D11ShaderResourceView = null;
        var row_offset_srv_bind: ?*c.ID3D11ShaderResourceView = null;
        var feedback_rtv_target: ?*c.ID3D11RenderTargetView = null;
        var feedback_src_tex: ?*c.ID3D11Texture2D = null;
        if (self.shader_wants_edit_inputs) {
            const g = core.cell_age_store.surfaceGrid(
                @floatFromInt(self.width),
                @floatFromInt(self.height),
                @floatFromInt(self.cell_w_px),
                @floatFromInt(self.cell_h_px),
            );
            if (g.cols > 0) cell_age_srv_bind = self.ensureCellAgeTexture(ctx, ctx_vtbl, g.cols, g.rows);
            row_offset_srv_bind = self.ensureRowOffsetTexture(ctx, ctx_vtbl);
        }
        if (self.shader_wants_cell_text) cell_text_srv_bind = self.ensureCellTextTexture(ctx, ctx_vtbl);
        // Drawn by the row frame (beginBelowFloats); never created here.
        const below_floats_srv_bind: ?*c.ID3D11ShaderResourceView =
            if (self.shader_wants_below_floats and self.below_floats_valid and self.below_floats_w == self.width and self.below_floats_h == self.height) self.below_floats.srv else null;
        if (self.shader_wants_prev_frame) {
            self.ensureFeedbackTextures();
            if (self.feedback_rtv[self.feedback_index]) |w| {
                if (self.feedback_srv[1 - self.feedback_index]) |r| {
                    feedback_rtv_target = w;
                    feedback_src_tex = self.feedback_tex[self.feedback_index];
                    // Frame 0 has nothing in the read slot; hand the shader
                    // the current composite instead of uninitialized memory.
                    prev_frame_srv = if (self.feedback_primed) r else scratch_srv_early: {
                        break :scratch_srv_early self.custom_shader_scratch_srv;
                    };
                }
            }
        }
        self.updateCustomShaderUniforms(ctx, ctx_vtbl);
        const scratch = self.custom_shader_scratch_tex orelse {
            if (applog.isEnabled()) applog.appLog("[CustomShader] skip: scratch_tex null\n", .{});
            return false;
        };
        const scratch_srv = self.custom_shader_scratch_srv orelse {
            if (applog.isEnabled()) applog.appLog("[CustomShader] skip: scratch_srv null\n", .{});
            return false;
        };
        // For multi-pass chains we need the ping-pong render targets.
        if (pipelines.len > 1) {
            if (self.custom_shader_pong_tex[0] == null or self.custom_shader_pong_tex[1] == null) {
                if (applog.isEnabled()) applog.appLog("[CustomShader] skip: pong textures unavailable\n", .{});
                return false;
            }
        }

        if (applog.isEnabled()) {
            applog.appLog("[CustomShader] draw pass w={d} h={d} passes={d} back=0x{x} scratch=0x{x}\n", .{ self.width, self.height, pipelines.len, @intFromPtr(back), @intFromPtr(scratch) });
        }

        const set_rtvs = ctx_vtbl.*.OMSetRenderTargets orelse return false;

        // Unbind RTVs/SRVs before copying back_tex — a copy on a still-
        // bound RTV turns into hazard-tracked work that has been
        // observed leaving scratch partially populated on some Windows
        // drivers.
        set_rtvs(ctx, 0, null, null);
        if (ctx_vtbl.*.PSSetShaderResources) |set_srvs| {
            var null_srv: [1]?*c.ID3D11ShaderResourceView = .{null};
            set_srvs(ctx, 0, 1, &null_srv[0]);
        }

        // Copy back -> scratch so the first pass has a stable read
        // source. back_tex itself is never rebound as an RTV by this
        // method, so the next frame's sample still reflects the real
        // terminal content instead of our own output.
        // back_tex is capacity-sized; scratch holds its logical region.
        if (ctx_vtbl.*.CopySubresourceRegion) |copy_sub| {
            const box: c.D3D11_BOX = .{ .left = 0, .top = 0, .front = 0, .right = self.width, .bottom = self.height, .back = 1 };
            copy_sub(ctx, @ptrCast(scratch), 0, 0, 0, 0, @ptrCast(back), 0, &box);
        } else return false;

        // Shared pipeline/state setup (shared by every pass).
        if (ctx_vtbl.*.IASetPrimitiveTopology) |set_topo| {
            set_topo(ctx, c.D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
        }
        if (ctx_vtbl.*.IASetInputLayout) |set_il| set_il(ctx, null);
        if (ctx_vtbl.*.VSSetShader) |set_vs| set_vs(ctx, vs_fs, null, 0);
        if (ctx_vtbl.*.PSSetSamplers) |set_samplers| {
            var samps: [1]?*c.ID3D11SamplerState = .{sampler};
            set_samplers(ctx, 0, 1, &samps[0]);
        }
        if (self.custom_shader_uniforms_cb) |cb| {
            if (ctx_vtbl.*.PSSetConstantBuffers) |set_cbs| {
                var cbs: [1]?*c.ID3D11Buffer = .{cb};
                set_cbs(ctx, 1, 1, &cbs[0]);
            }
        }
        if (ctx_vtbl.*.OMSetBlendState) |set_blend| {
            set_blend(ctx, null, null, 0xFFFFFFFF);
        }
        self.setFullViewport();

        // Run each pass in order, ping-ponging between pong[0]/pong[1]
        // until the final pass, which writes directly to bb.
        const set_srvs_fn = ctx_vtbl.*.PSSetShaderResources orelse return false;
        const set_ps_fn = ctx_vtbl.*.PSSetShader orelse return false;
        const draw_fn = ctx_vtbl.*.Draw orelse return false;

        for (pipelines, 0..) |pipeline, i| {
            const ps_i = pipeline.pixel_shader orelse {
                if (applog.isEnabled()) applog.appLog("[CustomShader] skip pass {d}: ps null\n", .{i});
                continue;
            };

            const is_last = (i == pipelines.len - 1);
            const input_srv: *c.ID3D11ShaderResourceView = blk: {
                if (i == 0) break :blk scratch_srv;
                const prev_idx = (i - 1) % 2;
                break :blk self.custom_shader_pong_srv[prev_idx] orelse {
                    if (applog.isEnabled()) applog.appLog("[CustomShader] skip pass {d}: pong_srv[{d}] null\n", .{ i, prev_idx });
                    return false;
                };
            };
            const output_rtv: *c.ID3D11RenderTargetView = blk: {
                if (is_last) break :blk feedback_rtv_target orelse out_rtv;
                const cur_idx = i % 2;
                break :blk self.custom_shader_pong_rtv[cur_idx] orelse {
                    if (applog.isEnabled()) applog.appLog("[CustomShader] skip pass {d}: pong_rtv[{d}] null\n", .{ i, cur_idx });
                    return false;
                };
            };

            // Unbind slot 0 SRV first: the previous pass's output
            // texture must not be simultaneously an RTV and an SRV.
            var null_srv: [1]?*c.ID3D11ShaderResourceView = .{null};
            set_srvs_fn(ctx, 0, 1, &null_srv[0]);

            var rtvs_i: [1]?*c.ID3D11RenderTargetView = .{output_rtv};
            set_rtvs(ctx, 1, &rtvs_i[0], null);

            var in_srvs: [1]?*c.ID3D11ShaderResourceView = .{input_srv};
            set_srvs_fn(ctx, 0, 1, &in_srvs[0]);
            if (prev_frame_srv) |pf| {
                var pf_srvs: [1]?*c.ID3D11ShaderResourceView = .{pf};
                set_srvs_fn(ctx, 2, 1, &pf_srvs[0]);
            }
            // Bound even when null: the immediate context is shared by every
            // window's renderer, so a slot left alone would still hold the
            // texture of whichever window drew last.
            var edit_srvs: [4]?*c.ID3D11ShaderResourceView = .{ cell_age_srv_bind, cell_text_srv_bind, row_offset_srv_bind, below_floats_srv_bind };
            set_srvs_fn(ctx, 3, 4, &edit_srvs[0]);

            set_ps_fn(ctx, ps_i, null, 0);
            draw_fn(ctx, 3, 0);
        }

        // The last pass wrote into the feedback slot so the next frame can
        // read it as iPrevFrame; copy it to the backbuffer and rotate. Also
        // unbind the feedback SRV first — the slot we are about to write next
        // frame must not still be bound for read.
        if (feedback_src_tex) |src| {
            var null_srv2: [1]?*c.ID3D11ShaderResourceView = .{null};
            set_srvs_fn(ctx, 2, 1, &null_srv2[0]);
            set_rtvs(ctx, 0, null, null);
            const bb = if (sc_idx < self.bb_texs.len) self.bb_texs[sc_idx] else null;
            if (bb) |dst| {
                if (ctx_vtbl.*.CopyResource) |copy_res| {
                    copy_res(ctx, @ptrCast(dst), @ptrCast(src));
                    self.feedback_index = 1 - self.feedback_index;
                    self.feedback_primed = true;
                } else return false;
            } else return false;
        }

        // Restore the main grid pipeline state so later overlays /
        // next-frame prologue don't inherit the custom shader's bindings.
        var atlas_srvs: [1]?*c.ID3D11ShaderResourceView = .{self.atlas_srv};
        set_srvs_fn(ctx, 0, 1, &atlas_srvs[0]);
        // below_floats is a render target in the next row frame.
        var null_below: [1]?*c.ID3D11ShaderResourceView = .{null};
        set_srvs_fn(ctx, 6, 1, &null_below[0]);
        if (ctx_vtbl.*.VSSetShader) |set_vs| {
            if (self.vs) |vs_main| set_vs(ctx, vs_main, null, 0);
        }
        if (ctx_vtbl.*.PSSetShader) |set_ps| {
            if (self.ps) |ps_main| set_ps(ctx, ps_main, null, 0);
        }
        if (ctx_vtbl.*.IASetInputLayout) |set_il| {
            if (self.il) |il_main| set_il(ctx, il_main);
        }
        if (ctx_vtbl.*.OMSetBlendState) |set_blend| {
            if (self.blend) |bl| {
                var blend_factor: [4]f32 = .{ 0, 0, 0, 0 };
                set_blend(ctx, bl, &blend_factor, 0xFFFFFFFF);
            }
        }
        return true;
    }

    /// Check whether all glow texture resources (tex/RTV/SRV) were fully created.
    /// Returns false if ensureGlowTextures() returned early due to a partial failure.
    fn glowTexturesComplete(self: *const Renderer) bool {
        if (self.glow_extract_rtv == null or self.glow_extract_srv == null) return false;
        for (self.glow_mip_rtv) |r| {
            if (r == null) return false;
        }
        for (self.glow_mip_srv) |s| {
            if (s == null) return false;
        }
        return true;
    }

    /// Execute post-process bloom: extract → Dual Kawase downsample/upsample → composite.
    /// Switch the extract pass between adding a layer's own light (`false`)
    /// and scaling the light under it by that layer's background coverage
    /// (`true`). Returns false when occlusion is unavailable, in which case
    /// nothing was bound and the caller must skip that sub-pass.
    pub fn setBloomOccludePass(self: *Renderer, ctx: *c.ID3D11DeviceContext, occlude: bool) bool {
        const vt = ctx.*.lpVtbl;
        const ps_set = vt.*.PSSetShader orelse return false;
        const om_blend = vt.*.OMSetBlendState orelse return false;
        var bf: [4]f32 = .{ 0, 0, 0, 0 };
        if (occlude) {
            const ps = self.ps_glow_occlude orelse return false;
            const bl = self.occlude_blend orelse return false;
            ps_set(ctx, ps, null, 0);
            om_blend(ctx, bl, &bf, 0xFFFFFFFF);
            return true;
        }
        const ps = self.ps_glow_extract orelse return false;
        ps_set(ctx, ps, null, 0);
        om_blend(ctx, self.blend, &bf, 0xFFFFFFFF);
        return true;
    }

    pub const BloomRowsDrawFn = *const fn (
        ?*const anyopaque,
        *Renderer,
        *c.ID3D11DeviceContext,
        f32,
        f32,
        f32,
        f32,
    ) bool;

    fn drawBloomPasses(
        self: *Renderer,
        ctx: *c.ID3D11DeviceContext,
        ctx_vtbl: anytype,
        main: []const core.Vertex,
        cursor: []const core.Vertex,
        intensity: f32,
        vp_x: u32,
        vp_y: u32,
        vp_w: u32,
        vp_h: u32,
        bloom_rows_ctx: ?*const anyopaque,
        bloom_rows_draw_fn: ?BloomRowsDrawFn,
    ) bool {
        const om_set_rt = ctx_vtbl.*.OMSetRenderTargets orelse return true;
        const ps_set_fn = ctx_vtbl.*.PSSetShader orelse return true;
        const vs_set_fn = ctx_vtbl.*.VSSetShader orelse return true;
        const ps_set_srv = ctx_vtbl.*.PSSetShaderResources orelse return true;
        const ps_set_samp = ctx_vtbl.*.PSSetSamplers orelse return true;
        const om_set_blend = ctx_vtbl.*.OMSetBlendState orelse return true;
        const rs_set_vp = ctx_vtbl.*.RSSetViewports orelse return true;
        const rs_set_sc = ctx_vtbl.*.RSSetScissorRects orelse return true;
        const ia_set_top = ctx_vtbl.*.IASetPrimitiveTopology orelse return true;
        const ia_set_il = ctx_vtbl.*.IASetInputLayout orelse return true;
        const draw_fn = ctx_vtbl.*.Draw orelse return true;
        const clear_rtv = ctx_vtbl.*.ClearRenderTargetView orelse return true;

        // --- Pass 1: Glow extract → glow_extract_tex (1/2 res) ---
        // Apply content viewport offset (sidebar/tabline) scaled to half resolution.
        {
            const clear_black: [4]f32 = .{ 0, 0, 0, 0 };
            clear_rtv(ctx, self.glow_extract_rtv.?, &clear_black);

            var rtvs: [1]?*c.ID3D11RenderTargetView = .{self.glow_extract_rtv.?};
            om_set_rt(ctx, 1, @ptrCast(&rtvs), null);

            const ex_x: f32 = @as(f32, @floatFromInt(vp_x)) / 2.0;
            const ex_y: f32 = @as(f32, @floatFromInt(vp_y)) / 2.0;
            const ex_w: f32 = @as(f32, @floatFromInt(vp_w)) / 2.0;
            const ex_h: f32 = @as(f32, @floatFromInt(vp_h)) / 2.0;

            var vp: c.D3D11_VIEWPORT = .{
                .TopLeftX = ex_x,
                .TopLeftY = ex_y,
                .Width = ex_w,
                .Height = ex_h,
                .MinDepth = 0,
                .MaxDepth = 1,
            };
            rs_set_vp(ctx, 1, &vp);

            var sr: c.D3D11_RECT = .{
                .left = @intFromFloat(ex_x),
                .top = @intFromFloat(ex_y),
                .right = @intFromFloat(@ceil(ex_x + ex_w)),
                .bottom = @intFromFloat(@ceil(ex_y + ex_h)),
            };
            rs_set_sc(ctx, 1, &sr);

            ps_set_fn(ctx, self.ps_glow_extract.?, null, 0);

            if (bloom_rows_draw_fn) |draw_rows| {
                // A partial extract would composite glow at the wrong rows.
                if (!draw_rows(bloom_rows_ctx, self, ctx, ex_x, ex_y, ex_w, ex_h)) return false;
            } else {
                self.drawVertices(main) catch return true;
            }
            self.drawVertices(cursor) catch return true;


            ps_set_fn(ctx, self.ps.?, null, 0);
        }

        // Helper: compute mip dimensions
        // The chain's geometry is the core's (src/core/glow_chain.zig): which
        // texture each pass reads and writes, and at what size.
        const chain = core.glow_chain.plan(self.width, self.height, self.glow_radius_scale);
        // The allocated extents; the logical chain occupies each texture's
        // top-left corner.
        const cap_chain = core.glow_chain.plan(self.glow_cap_w_px, self.glow_cap_h_px, self.glow_radius_scale);

        // Setup common state for fullscreen passes
        vs_set_fn(ctx, self.vs_fullscreen.?, null, 0);
        var blend_factor: [4]f32 = .{ 0, 0, 0, 0 };
        om_set_blend(ctx, null, &blend_factor, 0xFFFFFFFF);
        ia_set_il(ctx, null);
        ia_set_top(ctx, c.D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);

        var samps: [1]?*c.ID3D11SamplerState = .{self.bilinear_sampler.?};
        ps_set_samp(ctx, 1, 1, @ptrCast(&samps));

        // GlowParams carries the radius the Kawase taps stretch by as well as
        // the composite's intensity, so it is bound for the whole chain rather
        // than just the last pass.
        const ps_set_cb = ctx_vtbl.*.PSSetConstantBuffers orelse return true;
        if (self.glow_cb) |gcb| {
            var cbs: [1]?*c.ID3D11Buffer = .{gcb};
            ps_set_cb(ctx, 0, 1, @ptrCast(&cbs));
        }

        // Down then up, both the same shape: unbind the source slot, bind the
        // pass's target, size the viewport to it, bind the source, draw.
        for ([2][core.glow_chain.mip_count]core.glow_chain.Pass{ chain.down, chain.up }, 0..) |passes, stage| {
            const ps = if (stage == 0) self.ps_kawase_down.? else self.ps_kawase_up.?;
            for (passes[0..chain.level_count]) |pass| {
                // Unbind SRV slot 1 to avoid an RTV/SRV hazard on the texture
                // this pass is about to write.
                var null_srvs: [1]?*c.ID3D11ShaderResourceView = .{null};
                ps_set_srv(ctx, 1, 1, @ptrCast(&null_srvs));

                const dst_rtv = if (pass.dst == core.glow_chain.extract_target)
                    self.glow_extract_rtv.?
                else
                    self.glow_mip_rtv[@intCast(pass.dst)].?;
                var rtvs: [1]?*c.ID3D11RenderTargetView = .{dst_rtv};
                om_set_rt(ctx, 1, @ptrCast(&rtvs), null);

                var vp: c.D3D11_VIEWPORT = .{
                    .TopLeftX = 0,
                    .TopLeftY = 0,
                    .Width = @floatFromInt(pass.dst_w_px),
                    .Height = @floatFromInt(pass.dst_h_px),
                    .MinDepth = 0,
                    .MaxDepth = 1,
                };
                rs_set_vp(ctx, 1, &vp);

                var sr: c.D3D11_RECT = .{
                    .left = 0,
                    .top = 0,
                    .right = @intCast(pass.dst_w_px),
                    .bottom = @intCast(pass.dst_h_px),
                };
                rs_set_sc(ctx, 1, &sr);

                const src_srv = if (pass.src == core.glow_chain.extract_target)
                    self.glow_extract_srv.?
                else
                    self.glow_mip_srv[@intCast(pass.src)].?;
                self.writeGlowParams(ctx, intensity, glowTargetExtent(chain, pass.src), glowTargetExtent(cap_chain, pass.src));
                var srvs: [1]?*c.ID3D11ShaderResourceView = .{src_srv};
                ps_set_srv(ctx, 1, 1, @ptrCast(&srvs));

                ps_set_fn(ctx, ps, null, 0);
                draw_fn(ctx, 3, 0);
            }
        }


        // --- Composite → back buffer (additive blend) ---
        {
            var null_srvs: [1]?*c.ID3D11ShaderResourceView = .{null};
            ps_set_srv(ctx, 1, 1, @ptrCast(&null_srvs));

            var rtvs: [1]?*c.ID3D11RenderTargetView = .{self.back_rtv.?};
            om_set_rt(ctx, 1, @ptrCast(&rtvs), null);
            self.setFullViewport();

            self.writeGlowParams(ctx, intensity, glowTargetExtent(chain, core.glow_chain.extract_target), glowTargetExtent(cap_chain, core.glow_chain.extract_target));
            var srvs: [1]?*c.ID3D11ShaderResourceView = .{self.glow_extract_srv.?};
            ps_set_srv(ctx, 1, 1, @ptrCast(&srvs));

            om_set_blend(ctx, self.additive_blend.?, &blend_factor, 0xFFFFFFFF);

            ps_set_fn(ctx, self.ps_glow_composite.?, null, 0);


            draw_fn(ctx, 3, 0);


            // --- Restore state ---
            ps_set_srv(ctx, 1, 1, @ptrCast(&null_srvs));

            var null_cbs: [1]?*c.ID3D11Buffer = .{null};
            ps_set_cb(ctx, 0, 1, @ptrCast(&null_cbs));

            vs_set_fn(ctx, self.vs.?, null, 0);
            ps_set_fn(ctx, self.ps.?, null, 0);
            om_set_blend(ctx, self.blend.?, &blend_factor, 0xFFFFFFFF);
            ia_set_il(ctx, self.il.?);

            var atlas_srvs: [1]?*c.ID3D11ShaderResourceView = .{self.atlas_srv};
            ps_set_srv(ctx, 0, 1, @ptrCast(&atlas_srvs));

            // Restore the caller's original content-offset viewport/scissor
            // (vp_x/vp_y/vp_w/vp_h, as passed in) instead of leaving the
            // full-window viewport/scissor this Composite pass just set —
            // otherwise a caller relying on drawEx's own re-set-at-entry
            // viewport (which currently masks this) would see incorrect
            // clipping if that assumption ever changes.
            var restore_vp: c.D3D11_VIEWPORT = .{
                .TopLeftX = @floatFromInt(vp_x),
                .TopLeftY = @floatFromInt(vp_y),
                .Width = @floatFromInt(vp_w),
                .Height = @floatFromInt(vp_h),
                .MinDepth = 0,
                .MaxDepth = 1,
            };
            rs_set_vp(ctx, 1, &restore_vp);

            var restore_sr: c.D3D11_RECT = .{
                .left = @intCast(vp_x),
                .top = @intCast(vp_y),
                .right = @intCast(vp_x + vp_w),
                .bottom = @intCast(vp_y + vp_h),
            };
            rs_set_sc(ctx, 1, &restore_sr);
        }
        return true;
    }

    /// GlowParams for one fullscreen pass sampling a `src_px` region held in
    /// the top-left of a `src_cap_px` texture: UV scale maps the pass's 0..1
    /// onto that region, and the clamp keeps bilinear taps off the stale
    /// margin beyond it.
    fn writeGlowParams(self: *Renderer, ctx: *c.ID3D11DeviceContext, intensity: f32, src_px: [2]u32, src_cap_px: [2]u32) void {
        const gcb = self.glow_cb orelse return;
        const gcb_res: *c.ID3D11Resource = @ptrCast(gcb);
        var mapped: c.D3D11_MAPPED_SUBRESOURCE = undefined;
        if (c.FAILED(mapDiscard(ctx, gcb_res, &mapped))) return;
        const lw: f32 = @floatFromInt(src_px[0]);
        const lh: f32 = @floatFromInt(src_px[1]);
        const cw: f32 = @floatFromInt(@max(1, src_cap_px[0]));
        const ch: f32 = @floatFromInt(@max(1, src_cap_px[1]));
        const dst: *[8]f32 = @ptrCast(@alignCast(mapped.pData));
        dst.* = .{ intensity, self.glow_radius_scale, 0, 0, lw / cw, lh / ch, (lw - 0.5) / cw, (lh - 0.5) / ch };
        unmap0(ctx, gcb_res);
    }

    fn glowTargetExtent(chain: core.glow_chain.Chain, target: i32) [2]u32 {
        if (target == core.glow_chain.extract_target) return .{ chain.half_w_px, chain.half_h_px };
        const i: usize = @intCast(target);
        return .{ chain.mip_w_px[i], chain.mip_h_px[i] };
    }

    /// Public entry point for bloom passes (used by row-mode rendering).
    /// Requires vertices to be passed in (collected from row VBs).
    pub fn drawBloomFromVerts(self: *Renderer, main: []const core.Vertex, cursor: []const core.Vertex, intensity: f32, vp_x: u32, vp_y: u32, vp_w: u32, vp_h: u32) void {
        const ctx = self.bloomCtx() orelse return;
        _ = self.drawBloomPasses(ctx, ctx.*.lpVtbl, main, cursor, intensity, vp_x, vp_y, vp_w, vp_h, null, null);
    }

    /// The device context when every bloom resource is ready, else null.
    /// These gates run per frame and would drop glow without a trace, so each
    /// says so once. `prepareBloomShaders` logs its own failure; reaching the
    /// shaders-not-ready gate without that line means glow was asked for
    /// before preparation ran.
    fn bloomCtx(self: *Renderer) ?*c.ID3D11DeviceContext {
        if (!self.bloomShadersReady()) {
            self.noteBloomSkip("shaders not ready");
            return null;
        }
        self.ensureGlowTextures();
        if (!self.glowTexturesComplete()) {
            self.noteBloomSkip("glow render targets incomplete");
            return null;
        }
        return self.ctx orelse {
            self.noteBloomSkip("no device context");
            return null;
        };
    }

    /// Bloom entry point for row-mode rendering. The callback redraws the
    /// already-uploaded row VBs into the extract target, avoiding a full CPU
    /// vertex gather and re-upload on every paint.
    pub fn drawBloomFromRowBuffers(
        self: *Renderer,
        rows_ctx: *const anyopaque,
        draw_rows_fn: BloomRowsDrawFn,
        cursor: []const core.Vertex,
        intensity: f32,
        vp_x: u32,
        vp_y: u32,
        vp_w: u32,
        vp_h: u32,
    ) bool {
        const ctx = self.bloomCtx() orelse return true;
        return self.drawBloomPasses(ctx, ctx.*.lpVtbl, &.{}, cursor, intensity, vp_x, vp_y, vp_w, vp_h, rows_ctx, draw_rows_fn);
    }

    const AtlasTextureObjects = struct {
        tex: *c.ID3D11Texture2D,
        srv: *c.ID3D11ShaderResourceView,
    };

    fn buildAtlasTexture(self: *Renderer, w: u32, h: u32) !AtlasTextureObjects {
        const dev = self.device.?;

        var td: c.D3D11_TEXTURE2D_DESC = std.mem.zeroes(c.D3D11_TEXTURE2D_DESC);
        td.Width = w;
        td.Height = h;
        td.MipLevels = 1;
        td.ArraySize = 1;
        td.Format = c.DXGI_FORMAT_R8G8B8A8_UNORM;
        td.SampleDesc.Count = 1;
        td.Usage = c.D3D11_USAGE_DEFAULT;
        td.BindFlags = c.D3D11_BIND_SHADER_RESOURCE;

        const dev_vtbl = dev.*.lpVtbl;

        // ID3D11Device::CreateTexture2D (vtbl call)
        var tex: ?*c.ID3D11Texture2D = null;
        const create_tex2d = dev_vtbl.*.CreateTexture2D orelse return error.D3DCreateAtlasTexFailed;
        const hr_tex = create_tex2d(dev, &td, null, @ptrCast(&tex));
        if (c.FAILED(hr_tex) or tex == null) return error.D3DCreateAtlasTexFailed;
        // ID3D11Device::CreateShaderResourceView (vtbl call)
        var srv: ?*c.ID3D11ShaderResourceView = null;
        const create_srv = dev_vtbl.*.CreateShaderResourceView orelse {
            safeRelease(tex);
            return error.D3DCreateAtlasSRVFailed;
        };

        // pResource expects ID3D11Resource*
        const hr_srv = create_srv(dev, @ptrCast(tex.?), null, @ptrCast(&srv));
        if (c.FAILED(hr_srv) or srv == null) {
            safeRelease(tex);
            return error.D3DCreateAtlasSRVFailed;
        }
        return .{ .tex = tex.?, .srv = srv.? };
    }

    fn createAtlasTexture(self: *Renderer, w: u32, h: u32) !void {
        const built = try self.buildAtlasTexture(w, h);
        self.atlas_tex = built.tex;
        self.atlas_srv = built.srv;
    }

    /// Sample `owner`'s atlas texture: one texture for every window on the
    /// device, uploaded once. Held with this renderer's own reference, so an
    /// owner that recreates it cannot free what this renderer binds (a
    /// present between paints included). False, holding nothing, when the
    /// devices differ -- device-lost recovery rebuilds the owner first.
    pub fn borrowAtlas(self: *Renderer, owner: *const Renderer) bool {
        if (self.device != owner.device or owner.atlas_tex == null or owner.atlas_srv == null) {
            safeRelease(&self.atlas_srv);
            safeRelease(&self.atlas_tex);
            return false;
        }
        if (self.atlas_tex != owner.atlas_tex) {
            safeRelease(&self.atlas_srv);
            safeRelease(&self.atlas_tex);
            addRef(owner.atlas_tex.?);
            addRef(owner.atlas_srv.?);
            self.atlas_tex = owner.atlas_tex;
            self.atlas_srv = owner.atlas_srv;
        }
        self.atlas_w = owner.atlas_w;
        self.atlas_h = owner.atlas_h;
        return true;
    }

    /// Recreate atlas texture if dimensions changed. No-op for same-size resets.
    /// Returns error if D3D texture creation fails (caller should terminate).
    pub fn recreateAtlasTextureIfNeeded(self: *Renderer, w: u32, h: u32) !void {
        if (w == self.atlas_w and h == self.atlas_h) return;

        // Build first so a transient OOM/device error keeps the current atlas
        // usable and leaves the same-size request retryable.
        const built = try self.buildAtlasTexture(w, h);
        const old_srv = self.atlas_srv;
        const old_tex = self.atlas_tex;
        self.atlas_tex = built.tex;
        self.atlas_srv = built.srv;
        self.atlas_w = w;
        self.atlas_h = h;
        safeRelease(old_srv);
        safeRelease(old_tex);
        dbgLog("[d3d] recreateAtlasTextureIfNeeded: {d}x{d}\n", .{ w, h });
    }

    fn createPipeline(self: *Renderer) !void {
        const dev = self.device.?;

        // NOTE:
        // VertexGen already outputs NDC (-1..1) in Vertex.position.
        // So VS must treat POSITION as NDC and pass through.
        //
        // Decoration flags (must match ZONVIE_DECO_* in zonvie_core.h):
        // DECO_UNDERCURL     = 1 << 0
        // DECO_UNDERLINE     = 1 << 1
        // DECO_UNDERDOUBLE   = 1 << 2
        // DECO_UNDERDOTTED   = 1 << 3
        // DECO_UNDERDASHED   = 1 << 4
        // DECO_STRIKETHROUGH = 1 << 5
        // HLSL source loaded from single source of truth (main.hlsl).
        // Used only as runtime fallback when pre-compiled bytecode is not available.
        const hlsl = @embedFile("../shaders/main.hlsl");

        // Use pre-compiled bytecode if available, otherwise compile at runtime
        var vs_blob: ?*ID3DBlob = null;
        var ps_blob: ?*ID3DBlob = null;
        var err_blob: ?*ID3DBlob = null;
        defer blobRelease(err_blob);
        defer blobRelease(vs_blob);
        defer blobRelease(ps_blob);

        var vs_p: ?*const anyopaque = null;
        var vs_n: usize = 0;
        var ps_p: ?*const anyopaque = null;
        var ps_n: usize = 0;

        // Decide at comptime whether pre-compiled bytecode is usable.
        // If the HLSL source has changed since bytecodes were generated (hash mismatch),
        // fall back to runtime compilation to guarantee correctness.
        const use_precompiled = compiled_shaders.vs_bytecode.len != 0 and
            compiled_shaders.ps_bytecode.len != 0 and main_hlsl_bytecode_current;

        if (use_precompiled) {
            dbgLog("[d3d] Using pre-compiled shader bytecode\n", .{});
            vs_p = @ptrCast(&compiled_shaders.vs_bytecode);
            vs_n = compiled_shaders.vs_bytecode.len;
            ps_p = @ptrCast(&compiled_shaders.ps_bytecode);
            ps_n = compiled_shaders.ps_bytecode.len;
        } else {
            // Compile at runtime (slow path)
            const has_bytecode = compiled_shaders.vs_bytecode.len > 0 and compiled_shaders.ps_bytecode.len > 0;
            if (has_bytecode) {
                dbgLog("[d3d] WARNING: main.hlsl changed since shaders were pre-compiled — falling back to runtime compilation\n", .{});
            } else {
                dbgLog("[d3d] Compiling shaders at runtime (pre-compiled bytecode not available)\n", .{});
            }

            const hr_vs = D3DCompile(hlsl.ptr, hlsl.len, null, null, null, "VSMain", "vs_5_0", 0, 0, &vs_blob, &err_blob);
            if (hr_vs != 0 or vs_blob == null) {
                dumpBlobAsText("[D3DCompile VS] ", err_blob);
                return error.D3DCompileVSFailed;
            }

            const hr_ps = D3DCompile(hlsl.ptr, hlsl.len, null, null, null, "PSMain", "ps_5_0", 0, 0, &ps_blob, &err_blob);
            if (hr_ps != 0 or ps_blob == null) {
                dumpBlobAsText("[D3DCompile PS] ", err_blob);
                return error.D3DCompilePSFailed;
            }

            vs_p = blobPtr(vs_blob) orelse return error.D3DCompileVSFailed;
            vs_n = blobSize(vs_blob);
            if (vs_n == 0) return error.D3DCompileVSFailed;

            ps_p = blobPtr(ps_blob) orelse return error.D3DCompilePSFailed;
            ps_n = blobSize(ps_blob);
            if (ps_n == 0) return error.D3DCompilePSFailed;
        }

        const dev_vtbl = dev.*.lpVtbl;

        // --- Create VS (vtbl call; avoids anytype/@ptrCast issue)
        {
            const create_vs = dev_vtbl.*.CreateVertexShader orelse return error.D3DCreateVSFailed;
            var vs: ?*c.ID3D11VertexShader = null;
            const hr = create_vs(dev, vs_p, vs_n, null, &vs);
            if (c.FAILED(hr) or vs == null) return error.D3DCreateVSFailed;
            self.vs = vs;
        }

        // --- Create PS (vtbl call)
        {
            const create_ps = dev_vtbl.*.CreatePixelShader orelse return error.D3DCreatePSFailed;
            var ps: ?*c.ID3D11PixelShader = null;
            const hr = create_ps(dev, ps_p, ps_n, null, &ps);
            if (c.FAILED(hr) or ps == null) return error.D3DCreatePSFailed;
            self.ps = ps;
        }

        // --- Input layout
        // Vertex layout (48 bytes total, must match c_api.Vertex):
        //   position:   [2]f32 @ offset 0
        //   texCoord:   [2]f32 @ offset 8
        //   color:      [4]f32 @ offset 16 (aligned to 16)
        //   grid_id:    i64    @ offset 32
        //   deco_flags: u32    @ offset 40
        //   deco_phase: f32    @ offset 44
        var il_desc: [6]c.D3D11_INPUT_ELEMENT_DESC = .{
            .{ .SemanticName = "POSITION", .SemanticIndex = 0, .Format = c.DXGI_FORMAT_R32G32_FLOAT, .InputSlot = 0, .AlignedByteOffset = 0, .InputSlotClass = c.D3D11_INPUT_PER_VERTEX_DATA, .InstanceDataStepRate = 0 },
            .{ .SemanticName = "TEXCOORD", .SemanticIndex = 0, .Format = c.DXGI_FORMAT_R32G32_FLOAT, .InputSlot = 0, .AlignedByteOffset = 8, .InputSlotClass = c.D3D11_INPUT_PER_VERTEX_DATA, .InstanceDataStepRate = 0 },
            .{ .SemanticName = "COLOR", .SemanticIndex = 0, .Format = c.DXGI_FORMAT_R32G32B32A32_FLOAT, .InputSlot = 0, .AlignedByteOffset = 16, .InputSlotClass = c.D3D11_INPUT_PER_VERTEX_DATA, .InstanceDataStepRate = 0 },
            .{ .SemanticName = "BLENDINDICES", .SemanticIndex = 0, .Format = c.DXGI_FORMAT_R32G32_SINT, .InputSlot = 0, .AlignedByteOffset = 32, .InputSlotClass = c.D3D11_INPUT_PER_VERTEX_DATA, .InstanceDataStepRate = 0 }, // grid_id (i64 as int2)
            .{ .SemanticName = "BLENDINDICES", .SemanticIndex = 1, .Format = c.DXGI_FORMAT_R32_UINT, .InputSlot = 0, .AlignedByteOffset = 40, .InputSlotClass = c.D3D11_INPUT_PER_VERTEX_DATA, .InstanceDataStepRate = 0 }, // deco_flags
            .{ .SemanticName = "TEXCOORD", .SemanticIndex = 1, .Format = c.DXGI_FORMAT_R32_FLOAT, .InputSlot = 0, .AlignedByteOffset = 44, .InputSlotClass = c.D3D11_INPUT_PER_VERTEX_DATA, .InstanceDataStepRate = 0 }, // deco_phase
        };

        {
            const create_il = dev_vtbl.*.CreateInputLayout orelse return error.D3DCreateILFailed;
            var il: ?*c.ID3D11InputLayout = null;
            const hr = create_il(dev, &il_desc, il_desc.len, vs_p, vs_n, &il);
            if (c.FAILED(hr) or il == null) return error.D3DCreateILFailed;
            self.il = il;
        }

        // --- Sampler
        {
            const create_samp = dev_vtbl.*.CreateSamplerState orelse return error.D3DCreateSamplerFailed;

            var sd: c.D3D11_SAMPLER_DESC = std.mem.zeroes(c.D3D11_SAMPLER_DESC);
            sd.Filter = c.D3D11_FILTER_MIN_MAG_MIP_POINT;
            sd.AddressU = c.D3D11_TEXTURE_ADDRESS_CLAMP;
            sd.AddressV = c.D3D11_TEXTURE_ADDRESS_CLAMP;
            sd.AddressW = c.D3D11_TEXTURE_ADDRESS_CLAMP;
            sd.MaxLOD = c.D3D11_FLOAT32_MAX;

            var samp: ?*c.ID3D11SamplerState = null;
            const hr = create_samp(dev, &sd, &samp);
            if (c.FAILED(hr) or samp == null) return error.D3DCreateSamplerFailed;
            self.sampler = samp;
        }

        // --- Blend
        {
            const create_blend = dev_vtbl.*.CreateBlendState orelse return error.D3DCreateBlendFailed;

            // Premultiplied alpha blending for ClearType subpixel rendering
            // SrcBlend=ONE: use premultiplied color (fg * coverage) as-is
            // DestBlend=INV_SRC_ALPHA: blend background with (1 - alpha)
            var bd: c.D3D11_BLEND_DESC = std.mem.zeroes(c.D3D11_BLEND_DESC);
            bd.AlphaToCoverageEnable = c.FALSE;
            bd.RenderTarget[0].BlendEnable = c.TRUE;
            bd.RenderTarget[0].SrcBlend = c.D3D11_BLEND_ONE;
            bd.RenderTarget[0].DestBlend = c.D3D11_BLEND_INV_SRC_ALPHA;
            bd.RenderTarget[0].BlendOp = c.D3D11_BLEND_OP_ADD;
            bd.RenderTarget[0].SrcBlendAlpha = c.D3D11_BLEND_ONE;
            bd.RenderTarget[0].DestBlendAlpha = c.D3D11_BLEND_INV_SRC_ALPHA;
            bd.RenderTarget[0].BlendOpAlpha = c.D3D11_BLEND_OP_ADD;
            bd.RenderTarget[0].RenderTargetWriteMask = 0x0F;

            var blend: ?*c.ID3D11BlendState = null;
            const hr = create_blend(dev, &bd, &blend);
            if (c.FAILED(hr) or blend == null) return error.D3DCreateBlendFailed;
            self.blend = blend;
        }

        // --- Rasterizer (disable cull + enable scissor)
        {
            const create_rs = dev_vtbl.*.CreateRasterizerState orelse return error.D3DCreateRasterizerFailed;

            var rd: c.D3D11_RASTERIZER_DESC = std.mem.zeroes(c.D3D11_RASTERIZER_DESC);
            rd.FillMode = c.D3D11_FILL_SOLID;
            rd.CullMode = c.D3D11_CULL_NONE; // ★ Without this, CW-generated quads are all culled
            rd.ScissorEnable = c.TRUE; // ★ For dirty rect (enable RSSetScissorRects)
            rd.DepthClipEnable = c.TRUE;

            var rs: ?*c.ID3D11RasterizerState = null;
            const hr = create_rs(dev, &rd, &rs);
            if (c.FAILED(hr) or rs == null) return error.D3DCreateRasterizerFailed;
            self.rs = rs;
        }

        // Bloom shaders are compiled lazily on first use (see
        // prepareBloomShaders). Skipping 5 D3DCompile calls here keeps
        // startup quick for configs that never enable glow.

        // --- Additive blend state (ONE, ONE) for bloom composite ---
        {
            const create_blend = dev_vtbl.*.CreateBlendState orelse return error.D3DCreateBlendFailed;

            var abd: c.D3D11_BLEND_DESC = std.mem.zeroes(c.D3D11_BLEND_DESC);
            abd.RenderTarget[0].BlendEnable = c.TRUE;
            abd.RenderTarget[0].SrcBlend = c.D3D11_BLEND_ONE;
            abd.RenderTarget[0].DestBlend = c.D3D11_BLEND_ONE;
            abd.RenderTarget[0].BlendOp = c.D3D11_BLEND_OP_ADD;
            abd.RenderTarget[0].SrcBlendAlpha = c.D3D11_BLEND_ONE;
            abd.RenderTarget[0].DestBlendAlpha = c.D3D11_BLEND_ONE;
            abd.RenderTarget[0].BlendOpAlpha = c.D3D11_BLEND_OP_ADD;
            abd.RenderTarget[0].RenderTargetWriteMask = 0x0F;

            var ab: ?*c.ID3D11BlendState = null;
            const hr_ab = create_blend(dev, &abd, &ab);
            if (c.FAILED(hr_ab) or ab == null) return error.D3DCreateBlendFailed;
            self.additive_blend = ab;
        }

        // --- Glow occlusion blend (ZERO, INV_SRC_ALPHA) ---
        // Scales the extracted light already in the target by the coverage a
        // layer's background paints over it, instead of adding to it.
        {
            const create_blend = dev_vtbl.*.CreateBlendState orelse return error.D3DCreateBlendFailed;

            var obd: c.D3D11_BLEND_DESC = std.mem.zeroes(c.D3D11_BLEND_DESC);
            obd.RenderTarget[0].BlendEnable = c.TRUE;
            obd.RenderTarget[0].SrcBlend = c.D3D11_BLEND_ZERO;
            obd.RenderTarget[0].DestBlend = c.D3D11_BLEND_INV_SRC_ALPHA;
            obd.RenderTarget[0].BlendOp = c.D3D11_BLEND_OP_ADD;
            obd.RenderTarget[0].SrcBlendAlpha = c.D3D11_BLEND_ZERO;
            obd.RenderTarget[0].DestBlendAlpha = c.D3D11_BLEND_INV_SRC_ALPHA;
            obd.RenderTarget[0].BlendOpAlpha = c.D3D11_BLEND_OP_ADD;
            obd.RenderTarget[0].RenderTargetWriteMask = 0x0F;

            var ob: ?*c.ID3D11BlendState = null;
            const hr_ob = create_blend(dev, &obd, &ob);
            if (c.FAILED(hr_ob) or ob == null) return error.D3DCreateBlendFailed;
            self.occlude_blend = ob;
        }

        // --- Keyed strip blend (BLEND_FACTOR, INV_SRC_ALPHA) ---
        {
            const create_blend = dev_vtbl.*.CreateBlendState orelse return error.D3DCreateBlendFailed;

            var kbd: c.D3D11_BLEND_DESC = std.mem.zeroes(c.D3D11_BLEND_DESC);
            kbd.RenderTarget[0].BlendEnable = c.TRUE;
            kbd.RenderTarget[0].SrcBlend = c.D3D11_BLEND_BLEND_FACTOR;
            kbd.RenderTarget[0].DestBlend = c.D3D11_BLEND_INV_SRC_ALPHA;
            kbd.RenderTarget[0].BlendOp = c.D3D11_BLEND_OP_ADD;
            kbd.RenderTarget[0].SrcBlendAlpha = c.D3D11_BLEND_BLEND_FACTOR;
            kbd.RenderTarget[0].DestBlendAlpha = c.D3D11_BLEND_INV_SRC_ALPHA;
            kbd.RenderTarget[0].BlendOpAlpha = c.D3D11_BLEND_OP_ADD;
            kbd.RenderTarget[0].RenderTargetWriteMask = 0x0F;

            var kb: ?*c.ID3D11BlendState = null;
            const hr_kb = create_blend(dev, &kbd, &kb);
            if (c.FAILED(hr_kb) or kb == null) return error.D3DCreateBlendFailed;
            self.keyed_blend = kb;
        }

        // --- Bilinear sampler for bloom blur ---
        {
            const create_samp = dev_vtbl.*.CreateSamplerState orelse return error.D3DCreateSamplerFailed;

            var sd: c.D3D11_SAMPLER_DESC = std.mem.zeroes(c.D3D11_SAMPLER_DESC);
            sd.Filter = c.D3D11_FILTER_MIN_MAG_LINEAR_MIP_POINT;
            sd.AddressU = c.D3D11_TEXTURE_ADDRESS_CLAMP;
            sd.AddressV = c.D3D11_TEXTURE_ADDRESS_CLAMP;
            sd.AddressW = c.D3D11_TEXTURE_ADDRESS_CLAMP;
            sd.MaxLOD = c.D3D11_FLOAT32_MAX;

            var bsamp: ?*c.ID3D11SamplerState = null;
            const hr_bs = create_samp(dev, &sd, &bsamp);
            if (c.FAILED(hr_bs) or bsamp == null) return error.D3DCreateSamplerFailed;
            self.bilinear_sampler = bsamp;
        }

        // --- Glow constant buffer (32 bytes: GlowParams in main.hlsl) ---
        {
            const create_buf = dev_vtbl.*.CreateBuffer orelse return error.D3DCreateVSCBFailed;

            var cbd: c.D3D11_BUFFER_DESC = std.mem.zeroes(c.D3D11_BUFFER_DESC);
            cbd.ByteWidth = 32;
            cbd.Usage = c.D3D11_USAGE_DYNAMIC;
            cbd.BindFlags = c.D3D11_BIND_CONSTANT_BUFFER;
            cbd.CPUAccessFlags = c.D3D11_CPU_ACCESS_WRITE;

            var gcb: ?*c.ID3D11Buffer = null;
            const hr_gcb = create_buf(dev, &cbd, null, &gcb);
            if (c.FAILED(hr_gcb) or gcb == null) return error.D3DCreateVSCBFailed;
            self.glow_cb = gcb;
        }

        // --- Layer transform constant buffer (48 bytes: 6 x float2) ---
        {
            const create_buf = dev_vtbl.*.CreateBuffer orelse return error.D3DCreateVSCBFailed;

            var cbd: c.D3D11_BUFFER_DESC = std.mem.zeroes(c.D3D11_BUFFER_DESC);
            cbd.ByteWidth = 48;
            cbd.Usage = c.D3D11_USAGE_DYNAMIC;
            cbd.BindFlags = c.D3D11_BIND_CONSTANT_BUFFER;
            cbd.CPUAccessFlags = c.D3D11_CPU_ACCESS_WRITE;

            var lcb: ?*c.ID3D11Buffer = null;
            const hr_lcb = create_buf(dev, &cbd, null, &lcb);
            if (c.FAILED(hr_lcb) or lcb == null) return error.D3DCreateVSCBFailed;
            self.layer_cb = lcb;
            self.layer_cb_valid = false;
        }
    }

    /// Bind the vertex stage's layer transform. Every draw afterwards uses it
    /// until it is set again. `extent_px` is the pixel space incoming vertices
    /// are expressed in; pass 0 for both to submit clip-space vertices under
    /// the identity transform. A failed map leaves the previous transform
    /// bound, so the draw that needed this one must not run.
    /// Caller holds ctx_mu.
    pub fn setLayerTransform(
        self: *Renderer,
        origin_x_px: f32,
        origin_y_px: f32,
        extent_w_px: f32,
        extent_h_px: f32,
    ) error{LayerTransformMapFailed}!void {
        return self.setLayerTransformScrolled(origin_x_px, origin_y_px, extent_w_px, extent_h_px, 0);
    }

    /// setLayerTransform plus a smooth-scroll offset: `scroll_offset_px`
    /// moves the layer's scrollable vertices down by that many pixels.
    pub fn setLayerTransformScrolled(
        self: *Renderer,
        origin_x_px: f32,
        origin_y_px: f32,
        extent_w_px: f32,
        extent_h_px: f32,
        scroll_offset_px: f32,
    ) error{LayerTransformMapFailed}!void {
        self.assertContextLocked();
        const value: [12]f32 = if (extent_w_px <= 0 or extent_h_px <= 0)
            .{ 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }
        else .{
            2.0 / extent_w_px,
            -2.0 / extent_h_px,
            origin_x_px * 2.0 / extent_w_px - 1.0,
            1.0 - origin_y_px * 2.0 / extent_h_px,
            origin_x_px,
            origin_y_px,
            scroll_offset_px,
            0,
            self.separator_fade_px,
            0,
            0,
            0,
        };
        const ctx = self.ctx orelse return;
        const ctx_vtbl = ctx.*.lpVtbl orelse return;
        const cb = self.layer_cb orelse return;

        if (self.layer_cb_valid and std.mem.eql(f32, &self.layer_cb_value, &value)) {
            // Already resident; the binding below is idempotent but cheap.
        } else {
            const res: *c.ID3D11Resource = @ptrCast(cb);
            var mapped: c.D3D11_MAPPED_SUBRESOURCE = undefined;
            const hr = mapDiscard(ctx, res, &mapped);
            if (c.FAILED(hr)) return error.LayerTransformMapFailed;
            const dst: *[12]f32 = @ptrCast(@alignCast(mapped.pData));
            dst.* = value;
            unmap0(ctx, res);
            self.layer_cb_value = value;
            self.layer_cb_valid = true;
        }

        if (ctx_vtbl.*.VSSetConstantBuffers) |set_cbs| {
            var cbs: [1]?*c.ID3D11Buffer = .{cb};
            set_cbs(ctx, 0, 1, @ptrCast(&cbs));
        }
    }

};

/// Returns true if `hr` indicates the D3D device itself is gone (driver
/// crash/update/TDR). Present/ResizeBuffers/Present1 can all return these.
fn isDeviceLost(hr: c.HRESULT) bool {
    return hr == c.DXGI_ERROR_DEVICE_REMOVED or hr == c.DXGI_ERROR_DEVICE_RESET or hr == c.DXGI_ERROR_DEVICE_HUNG;
}

/// Whether compiled_shaders.zig was generated from the main.hlsl embedded in
/// this build (LF-normalized SHA-256). Stale bytecode is never used; every
/// entry point then compiles at runtime instead.
const main_hlsl_bytecode_current = blk: {
    // Comptime SHA-256 costs branches in proportion to main.hlsl's size.
    @setEvalBranchQuota(2_000_000);
    if (compiled_shaders.hlsl_sha256.len == 0) break :blk true; // no hash recorded — trust the bytecode
    const hlsl = @embedFile("../shaders/main.hlsl");
    var normalized: [hlsl.len]u8 = undefined;
    var out_len: usize = 0;
    for (hlsl) |byte| {
        if (byte == '\r') continue;
        normalized[out_len] = byte;
        out_len += 1;
    }
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(normalized[0..out_len]);
    const digest = h.finalResult();
    const hex_chars = "0123456789abcdef";
    var hex: [64]u8 = undefined;
    for (digest, 0..) |b, j| {
        hex[j * 2] = hex_chars[b >> 4];
        hex[j * 2 + 1] = hex_chars[b & 0x0f];
    }
    break :blk std.mem.eql(u8, &hex, compiled_shaders.hlsl_sha256);
};

/// The precompiled bytecode for one main.hlsl entry point, or null when
/// compiled_shaders.zig does not carry it yet or is stale.
fn precompiledMainHlsl(comptime decl: []const u8) ?[]const u8 {
    if (!main_hlsl_bytecode_current or !@hasDecl(compiled_shaders, decl)) return null;
    const bytes = &@field(compiled_shaders, decl);
    return if (bytes.len == 0) null else bytes;
}

fn addRef(p: anytype) void {
    const unk: *c.IUnknown = @ptrCast(p);
    const vtbl = unk.*.lpVtbl;
    const ar = vtbl.*.AddRef orelse return;
    _ = ar(unk);
}

const Tex2D = struct {
    tex: ?*c.ID3D11Texture2D = null,
    srv: ?*c.ID3D11ShaderResourceView = null,
    rtv: ?*c.ID3D11RenderTargetView = null,

    fn release(self: *Tex2D) void {
        safeRelease(&self.rtv);
        safeRelease(&self.srv);
        safeRelease(&self.tex);
    }
};

/// Grow-only offscreen extent for one axis: exact on first allocation,
/// otherwise at least 1.25x the current capacity so a live-resize drag
/// reallocates a handful of times instead of every tick. Headroom is capped
/// at the D3D11 texture limit; a `need_px` above it is returned as is and
/// fails at creation as it did before.
fn grownCapacityPx(cur_px: u32, need_px: u32) u32 {
    if (need_px <= cur_px) return cur_px;
    if (cur_px == 0) return need_px;
    const grown_px = @min(cur_px +| cur_px / 4, @as(u32, c.D3D11_REQ_TEXTURE2D_U_OR_V_DIMENSION));
    return @max(need_px, grown_px);
}

/// A `w`x`h` single-mip default-usage texture plus the SRV and RTV that
/// `bind_flags` asks for. On any failure everything created is released and
/// null returned, so a caller publishes all of it or none.
fn createTex2D(dev: *c.ID3D11Device, w: u32, h: u32, format: c.DXGI_FORMAT, bind_flags: c.UINT) ?Tex2D {
    const dv = dev.*.lpVtbl;
    var td: c.D3D11_TEXTURE2D_DESC = std.mem.zeroes(c.D3D11_TEXTURE2D_DESC);
    td.Width = w;
    td.Height = h;
    td.MipLevels = 1;
    td.ArraySize = 1;
    td.Format = format;
    td.SampleDesc.Count = 1;
    td.Usage = c.D3D11_USAGE_DEFAULT;
    td.BindFlags = bind_flags;

    var out: Tex2D = .{};
    const create_tex = dv.*.CreateTexture2D orelse return null;
    if (c.FAILED(create_tex(dev, &td, null, &out.tex)) or out.tex == null) {
        out.release();
        return null;
    }
    if (bind_flags & @as(c.UINT, c.D3D11_BIND_SHADER_RESOURCE) != 0) {
        const create_srv = dv.*.CreateShaderResourceView orelse {
            out.release();
            return null;
        };
        if (c.FAILED(create_srv(dev, @ptrCast(out.tex.?), null, &out.srv)) or out.srv == null) {
            out.release();
            return null;
        }
    }
    if (bind_flags & @as(c.UINT, c.D3D11_BIND_RENDER_TARGET) != 0) {
        const create_rtv = dv.*.CreateRenderTargetView orelse {
            out.release();
            return null;
        };
        if (c.FAILED(create_rtv(dev, @ptrCast(out.tex.?), null, &out.rtv)) or out.rtv == null) {
            out.release();
            return null;
        }
    }
    return out;
}

fn safeRelease(p: anytype) void {
    const T = @TypeOf(p);

    const releaseOne = struct {
        fn run(q: anytype) void {
            // Every COM interface begins with IUnknown vtbl.
            const unk: *c.IUnknown = @ptrCast(q);
            const vtbl = unk.*.lpVtbl;
            const rel = vtbl.*.Release orelse return;
            _ = rel(unk);
        }
    }.run;

    // NOTE:
    // - switch(@typeInfo(T)) is already comptime because T is comptime-known,
    //   but we must NOT use `comptime switch` (it forces comptime evaluation of runtime values).
    switch (@typeInfo(T)) {
        .pointer => |pi| {
            // Expect: pointer to optional COM pointer, e.g. *?*c.ID3D11Buffer
            const Child = pi.child;

            comptime {
                if (@typeInfo(Child) != .optional) {
                    @compileError("safeRelease: pointer must point to an optional type (e.g. *?*T)");
                }
            }

            if (p.*) |q| {
                releaseOne(q);
                p.* = null;
            }
        },
        .optional => {
            // Backward-compatible: safeRelease(self.some_optional)
            if (p) |q| {
                releaseOne(q);
            }
        },
        else => comptime {
            @compileError("safeRelease: expected optional or pointer-to-optional");
        },
    }
}
fn dbgLog(comptime fmt: []const u8, args: anytype) void {
    if (builtin.mode != .Debug) return;
    std.debug.print(fmt, args);
}
