//! `--extwindows`: each external grid in an OS window of its own, a further
//! toplevel of this client drawn with the main window's GL context
//! (wl/window.c zwl_ext_*). Main thread, except queueApply and queueRefit.
//!
//! What Wayland leaves out: a client neither reads nor sets where its
//! windows are, so the window-layout operations (`<C-w>H`, `<C-w>x`, ...)
//! and the move of the cursor to the window in a direction have nothing to
//! work with, and a window cannot raise itself.

const std = @import("std");
const core = @import("zonvie_core");
const clock = core.clock;
const App = @import("app.zig").App;
const glib = @import("glib.zig");
const gl_renderer = @import("renderer/gl_renderer.zig");
const postfx = @import("renderer/postfx.zig");
const pointer = @import("pointer.zig");
const applog = @import("app_log.zig");
const scrollbar = @import("scrollbar.zig");
const ui_layer = @import("ui_layer.zig");
const chrome = @import("ui.zig").chrome;
const rules = core.frontend_rules;

extern "c" fn zwl_ext_open(id: i64, app_id: [*:0]const u8, title: [*:0]const u8, w_px: i32, h_px: i32, scale: i32) c_int;
extern "c" fn zwl_ext_close(id: i64) void;
extern "c" fn zwl_ext_resize(id: i64, w_px: i32, h_px: i32) void;
extern "c" fn zwl_ext_set_buffer_scale(id: i64, scale: i32) void;
extern "c" fn zwl_ext_placed(id: i64) c_int;
extern "c" fn zwl_ext_make_current(id: i64) c_int;
extern "c" fn zwl_ext_swap(id: i64) c_int;
extern "c" fn zwl_ext_request_frame(id: i64) void;
extern "c" fn zwl_ext_frame_pending(id: i64) c_int;
extern "c" fn zwl_dispatch_pending() c_int;
extern "c" fn zwl_flush() c_int;
extern "c" fn zwl_activate(id: i64) c_int;

const app_id = "io.github.akiyosi.zonvie";

pub const Op = struct {
    kind: enum { open, close },
    grid_id: i64 = 0,
    /// The Neovim window handle, which names the OS window ("Window N").
    win: i64 = 0,
    rows: u32 = 0,
    cols: u32 = 0,
    /// on_external_window's global cell, -1 for none.
    start_row: i32 = -1,
    start_col: i32 = -1,
};

pub const ExtWindow = struct {
    app: *App,
    grid_id: i64,
    gl: gl_renderer.Target = .{},
    postfx: postfx.PostFx = .{},
    pointer: pointer.Pointer,
    scrollbar: scrollbar.State = .{},
    /// The grid's size as the core last opened or updated it.
    rows: u32,
    cols: u32,
    /// The Neovim window handle.
    win: i64,
    /// The size its buffer is drawn at, device px: the view (viewIn) and,
    /// on an island layout, the editor card around it.
    w_px: u32 = 0,
    h_px: u32 = 0,
    /// The editor card's ground, edge and corners over the whole buffer
    /// (chrome.card), built only when `card_key` changes; capacity reused.
    card: ui_layer.Layer = .{},
    card_key: CardKey = .{},
    /// A configure arrived, so a buffer may be attached.
    configured: bool = false,
    realized: bool = false,
    /// A change waits for the frame callback of the frame before it.
    dirty: bool = false,
};

/// What `ExtWindow.card` was built for; all 0 for not built.
const CardKey = struct { w_px: u32 = 0, h_px: u32 = 0, scale: i32 = 0, bg: u32 = 0 };

/// Where an external window's view (its grids and the scrollbar strip) sits
/// in its buffer, device px.
pub const View = struct { x_px: i32 = 0, y_px: i32 = 0, w_px: u32 = 0, h_px: u32 = 0 };

/// What of an external window's buffer goes around its view, device px: the
/// editor card's margin and padding (rules.cardLayoutPx, with no chrome
/// around the card) when `island`, else nothing. Pre: `scale >= 1`.
pub fn viewInsetsPx(island: bool, scale: i32) rules.EdgeInsetsPx {
    std.debug.assert(scale >= 1);
    if (!island) return .{};
    return rules.cardLayoutPx(.{}, rules.island_margin_pt * scale, rules.island_padding_pt * scale).grid;
}

/// The view of a buffer `w_px` x `h_px` with `in` around it. Post: the view
/// lies in the buffer; it is empty when the insets take the buffer whole.
pub fn viewIn(w_px: u32, h_px: u32, in: rules.EdgeInsetsPx) View {
    const iw: u32 = @intCast(in.left + in.right);
    const ih: u32 = @intCast(in.top + in.bottom);
    return .{ .x_px = in.left, .y_px = in.top, .w_px = w_px -| iw, .h_px = h_px -| ih };
}

/// The integer scale the window's chrome is laid out at, as the main
/// window's (chrome.insets).
fn intScale(scale: f32) i32 {
    return @max(1, @as(i32, @intFromFloat(scale)));
}

/// The insets of every external window at the app's layout and scale.
/// Main thread.
fn insetsPx(app: *const App) rules.EdgeInsetsPx {
    return viewInsetsPx(app.externalTitlebarLayout().island(), intScale(app.scale));
}

/// Window `w`'s view in its buffer. Main thread.
pub fn view(w: *const ExtWindow) View {
    return viewIn(w.w_px, w.h_px, insetsPx(w.app));
}

/// Window logical px as `w`'s view's (main.zig routes the pointer by it).
/// Main thread.
pub fn toView(w: *const ExtWindow, x: f64, y: f64) [2]f64 {
    const in = insetsPx(w.app);
    const s: f64 = @floatFromInt(intScale(w.app.scale));
    return .{ x - @as(f64, @floatFromInt(in.left)) / s, y - @as(f64, @floatFromInt(in.top)) / s };
}

/// The window the pointer is in, null for the main one (main.zig routes the
/// pointer by it).
pub var pointer_target: ?*ExtWindow = null;

/// Callable from any thread; at most one idle is outstanding.
/// The window the cursor moved into asks for the keyboard
/// (App.activate_surface), unless it has it. Main thread.
pub fn activateCursorSurface(app: *App) void {
    app.mu.lockUncancelable(clock.io());
    const want = app.activate_surface;
    app.activate_surface = null;
    const has = app.focus_surface;
    app.mu.unlock(clock.io());
    const id = want orelse return;
    if (id == has) return;
    const rc = zwl_activate(id);
    applog.appLog("[ext_window] activate surface={d} rc={d}\n", .{ id, rc });
}

pub fn queueApply(app: *App) void {
    if (app.ext_idle_queued.swap(true, .acq_rel)) return;
    _ = glib.idleAdd(&idleApply, app);
}

fn idleApply(data: ?*anyopaque) callconv(.c) c_int {
    const app: *App = @ptrCast(@alignCast(data.?));
    app.ext_idle_queued.store(false, .release);
    app.mu.lockUncancelable(clock.io());
    std.mem.swap(std.ArrayListUnmanaged(Op), &app.ext_ops, &app.ext_ops_main);
    app.mu.unlock(clock.io());
    defer app.ext_ops_main.clearRetainingCapacity();
    for (app.ext_ops_main.items) |op| switch (op.kind) {
        .open => open(app, op),
        .close => close(app, op.grid_id),
    };
    return 0;
}

/// The cell `grid_id` is laid out in: its own font's when it has one
/// (on_grid_font), else the global cell.
fn cellPx(app: *App, grid_id: i64) struct { w: u32, h: u32, scale: f32 } {
    app.mu.lockUncancelable(clock.io());
    defer app.mu.unlock(clock.io());
    if (app.surface.gridFont(grid_id)) |f| return .{ .w = f.cell_w_px, .h = f.cell_h_px, .scale = app.scale };
    return .{ .w = app.cell_w_px, .h = app.cell_h_px, .scale = app.scale };
}

/// Device px for a grid of rows x cols in the grid's own cell, with the
/// scrollbars' strips beside and under it (scrollbar.sizeFor, the inverse of
/// fit's gridFor), rounded up to whole logical px, with the view's insets
/// (viewInsetsPx) around it.
fn sizePx(app: *App, grid_id: i64, rows: u32, cols: u32) [2]u32 {
    const c = cellPx(app, grid_id);
    const s: u32 = @max(1, @as(u32, @intFromFloat(c.scale)));
    const view_px = scrollbar.sizeFor(app.scrollbar_cfg, rows, cols, c.w, c.h, c.scale);
    const w = view_px[0];
    const h = view_px[1];
    const in = insetsPx(app);
    return .{ (w + s - 1) / s * s + @as(u32, @intCast(in.left + in.right)), (h + s - 1) / s * s + @as(u32, @intCast(in.top + in.bottom)) };
}

fn open(app: *App, op: Op) void {
    if (app.ext_windows.get(op.grid_id)) |w| {
        w.win = op.win;
        // A repeat is an update of the same window: a size Neovim chose (a
        // :resize), which the window did not ask for.
        if (w.rows != op.rows or w.cols != op.cols) {
            w.rows = op.rows;
            w.cols = op.cols;
            if (zwl_ext_placed(op.grid_id) != 0) {
                // The compositor holds the window at its size, and a buffer
                // of another size would be scaled to it: the grid is asked
                // back to the size that fills the window.
                fit(w);
            } else if (app.corep == null or core.zonvie_core_external_resize_outstanding(app.corep.?, op.grid_id, op.rows, op.cols) == 0) {
                // The window follows, unless this answers an older OS size
                // and a newer one is out (as macOS and Windows).
                const sz = sizePx(app, op.grid_id, op.rows, op.cols);
                setSize(w, sz[0], sz[1]);
            }
            if (w.configured) draw(w);
        }
        return;
    }
    const w = app.alloc.create(ExtWindow) catch return openFailed(app, op.grid_id);
    w.* = .{ .app = app, .grid_id = op.grid_id, .rows = op.rows, .cols = op.cols, .win = op.win, .pointer = .{ .app = app, .surface_id = op.grid_id, .press_grid_id = op.grid_id } };
    const sz = sizePx(app, op.grid_id, op.rows, op.cols);
    w.w_px = sz[0];
    w.h_px = sz[1];
    // "Window N", as macOS and Windows title them.
    var title: [32]u8 = undefined;
    const t: [:0]const u8 = std.fmt.bufPrintZ(&title, "Window {d}", .{op.win}) catch "zonvie";
    const scale: i32 = @max(1, @as(i32, @intFromFloat(cellPx(app, op.grid_id).scale)));
    if (zwl_ext_open(op.grid_id, app_id, t.ptr, @intCast(sz[0]), @intCast(sz[1]), scale) != 0) {
        app.alloc.destroy(w);
        return openFailed(app, op.grid_id);
    }
    app.ext_windows.put(app.alloc, op.grid_id, w) catch {
        zwl_ext_close(op.grid_id);
        app.alloc.destroy(w);
        return openFailed(app, op.grid_id);
    };
    // The GUI harness's marker for a new external window (test/gui/app_log.zig).
    applog.appLog("[external_window] open gridId={d} rows={d} cols={d}\n", .{ op.grid_id, op.rows, op.cols });
}

/// The core has `grid_id` open (on_external_window returned) but no window
/// could be made for it: nothing would ever draw the grid, so Neovim is
/// asked to close its window, which ends in on_external_window_close.
fn openFailed(app: *App, grid_id: i64) void {
    const sent = if (app.corep) |cp| core.zonvie_core_request_win_close(cp, grid_id) else 0;
    applog.appLog("[linux] ext window open failed grid={d}, close requested sent={d}\n", .{ grid_id, sent });
}

fn close(app: *App, grid_id: i64) void {
    const kv = app.ext_windows.fetchRemove(grid_id) orelse return;
    const w = kv.value;
    if (pointer_target == w) pointer_target = null;
    @import("panel_popup.zig").surfaceClosing(app, grid_id);
    scrollbar.cancelTimers(&w.scrollbar);
    // A later window reusing this grid id starts unedited.
    app.cell_age.drop(grid_id);
    app.cell_text.drop(grid_id);
    // Every window draws with the one context, so its objects can be
    // deleted with any surface current: the main one when this window's
    // cannot be made current. Left alone they would outlive the window.
    if (w.realized and (zwl_ext_make_current(grid_id) == 0 or zwl_ext_make_current(0) == 0)) {
        postfx.unrealize(&w.postfx);
        gl_renderer.unrealize(&w.gl);
    }
    postfx.deinit(&w.postfx, app.alloc);
    w.card.deinit(app.alloc);
    // Leaves the main window's surface current.
    zwl_ext_close(grid_id);
    w.gl.deinit(app.alloc);
    app.alloc.destroy(w);
    applog.appLog("[linux] ext window closed grid={d}\n", .{grid_id});
}

/// Every window still open at shutdown, before the App goes.
pub fn closeAll(app: *App) void {
    while (true) {
        var it = app.ext_windows.keyIterator();
        const id = (it.next() orelse break).*;
        close(app, id);
    }
    app.ext_windows.deinit(app.alloc);
}

fn setSize(w: *ExtWindow, w_px: u32, h_px: u32) void {
    w.w_px = w_px;
    w.h_px = h_px;
    zwl_ext_resize(w.grid_id, @intCast(w_px), @intCast(h_px));
}

/// Draws the window's surface now and leaves the main window's current.
fn draw(w: *ExtWindow) void {
    if (!w.configured or w.w_px == 0 or w.h_px == 0) return;
    {
        if (zwl_ext_make_current(w.grid_id) != 0) return;
        defer _ = zwl_ext_make_current(0);
        if (!w.realized) {
            if (!gl_renderer.realize(&w.gl)) return;
            w.realized = true;
        }
        w.dirty = false;
        const island = w.app.externalTitlebarLayout().island();
        const scale = intScale(w.app.scale);
        const v = viewIn(w.w_px, w.h_px, viewInsetsPx(island, scale));
        w.gl.w_px = v.w_px;
        w.gl.h_px = v.h_px;
        w.gl.ox_px = v.x_px;
        w.gl.oy_px = v.y_px;
        w.gl.fb_w_px = w.w_px;
        w.gl.fb_h_px = w.h_px;
        if (island) {
            updateCard(w, v, scale);
            gl_renderer.clearCardPadding(w.app, &w.gl);
        }
        // Still moving: this window's own frame callback draws again.
        if (gl_renderer.renderExternal(w.app, &w.gl, &w.postfx, w.grid_id)) w.dirty = true;
        if (island) gl_renderer.drawCardLayer(w.app, &w.gl, &w.card);
        zwl_ext_request_frame(w.grid_id);
        _ = zwl_ext_swap(w.grid_id);
    }
    // EGL reads the socket too: what it read for this queue is dispatched,
    // with the main window's surface current again, since a handler may
    // draw the main window (a configure), whose swap fails on another
    // surface and leaves that frame unshown.
    _ = zwl_dispatch_pending();
    _ = zwl_flush();
}

/// Rebuilds `w.card` for view `v` of its buffer when the buffer's size, the
/// scale or the editor's background changed since it was built. Main thread.
fn updateCard(w: *ExtWindow, v: View, scale: i32) void {
    const app = w.app;
    app.mu.lockUncancelable(clock.io());
    const bg = app.default_bg;
    app.mu.unlock(clock.io());
    const key: CardKey = .{ .w_px = w.w_px, .h_px = w.h_px, .scale = scale, .bg = bg };
    if (std.meta.eql(key, w.card_key)) return;
    w.card_key = key;
    var b = ui_layer.Builder.shapes(app, &w.card);
    const r: ui_layer.Rect = .{ .x = v.x_px, .y = v.y_px, .w = @intCast(v.w_px), .h = @intCast(v.h_px) };
    chrome.card(&b, r, chrome.cardPaddingPx(app), @intCast(w.w_px), @intCast(w.h_px), scale, bg);
}

/// Something changed (a flush, a blink, an eased frame): every window
/// draws, now or at its frame callback. main.zig's queueRender.
pub fn renderAll(app: *App) void {
    var it = app.ext_windows.valueIterator();
    while (it.next()) |wp| {
        const w = wp.*;
        if (zwl_ext_frame_pending(w.grid_id) != 0) w.dirty = true else draw(w);
    }
}

/// Asks Neovim for the grid that fills the window at the current cell.
fn fit(w: *ExtWindow) void {
    const c = cellPx(w.app, w.grid_id);
    if (c.w == 0 or c.h == 0) return;
    const v = view(w);
    const g = scrollbar.gridFor(w.app.scrollbar_cfg, v.w_px, v.h_px, c.w, c.h, c.scale);
    const rows = g.rows;
    const cols = g.cols;
    if (rows == w.rows and cols == w.cols) return;
    const cp = w.app.corep orelse return;
    core.zonvie_core_try_resize_grid(cp, w.grid_id, rows, cols);
}

/// wl/window.c: the window was configured, logical px; 0 leaves that
/// dimension to the client.
pub fn onConfigure(app: *App, id: i64, w_logical: i32, h_logical: i32) void {
    const w = app.ext_windows.get(id) orelse return;
    const s: u32 = @max(1, @as(u32, @intFromFloat(cellPx(app, id).scale)));
    w.configured = true;
    if (w_logical > 0 and h_logical > 0) {
        // A size the compositor or the user chose asks Neovim for the grid
        // that fills it; the core answers with on_external_window.
        setSize(w, @as(u32, @intCast(w_logical)) * s, @as(u32, @intCast(h_logical)) * s);
        fit(w);
    }
    draw(w);
}

/// wl/window.c: the window goes only when Neovim confirms the close
/// (on_external_window_close).
pub fn onClose(app: *App, id: i64) void {
    const cp = app.corep orelse return;
    const sent = core.zonvie_core_request_win_close(cp, id);
    applog.appLog("[linux] ext window close requested grid={d} sent={d}\n", .{ id, sent });
}

pub fn onFrame(app: *App, id: i64) void {
    const w = app.ext_windows.get(id) orelse return;
    if (w.dirty) draw(w);
}

/// wl/window.c: the pointer entered window `id` (0: the main one).
pub fn onPointerWindow(app: *App, id: i64) void {
    pointer_target = if (id == 0) null else app.ext_windows.get(id);
}

/// The surface scale went from `old` to `new`, and the cell with it
/// (callbacks.rescale): every window keeps its logical size and draws it at
/// the new scale now. Main thread. Pre: `old >= 1`, `new >= 1`.
///
/// The scale and the buffer of the new px size go to the compositor in one
/// commit, the swap of this draw: a window takes its back buffer when it
/// draws, never before, so none of the old size is left to commit.
pub fn rescale(app: *App, old: i32, new: i32) void {
    const from: u32 = @intCast(old);
    const to: u32 = @intCast(new);
    var it = app.ext_windows.valueIterator();
    while (it.next()) |wp| {
        const w = wp.*;
        zwl_ext_set_buffer_scale(w.grid_id, new);
        if (zwl_ext_placed(w.grid_id) != 0) {
            // The compositor's size stands in logical px; the grid follows
            // the cell.
            setSize(w, w.w_px / from * to, w.h_px / from * to);
            fit(w);
        } else {
            const sz = sizePx(app, w.grid_id, w.rows, w.cols);
            setSize(w, sz[0], sz[1]);
        }
        draw(w);
    }
}

/// Callable from any thread: the cell size changed, and every external
/// window takes the size its grid's rows and columns now need.
pub fn queueRefit(app: *App) void {
    _ = glib.idleAdd(&idleRefit, app);
}

fn idleRefit(data: ?*anyopaque) callconv(.c) c_int {
    const app: *App = @ptrCast(@alignCast(data.?));
    var it = app.ext_windows.valueIterator();
    while (it.next()) |wp| {
        const w = wp.*;
        // A window the compositor sizes keeps its size: its grid follows.
        if (zwl_ext_placed(w.grid_id) != 0) {
            fit(w);
            continue;
        }
        const sz = sizePx(app, w.grid_id, w.rows, w.cols);
        if (sz[0] == w.w_px and sz[1] == w.h_px) continue;
        setSize(w, sz[0], sz[1]);
        draw(w);
    }
    return 0;
}

test "viewInsetsPx: nothing off the island, margin and padding on it" {
    try std.testing.expectEqual(rules.EdgeInsetsPx{}, viewInsetsPx(false, 2));
    const m = rules.island_margin_pt + rules.island_padding_pt;
    try std.testing.expectEqual(rules.EdgeInsetsPx{ .left = m, .top = m, .right = m, .bottom = m }, viewInsetsPx(true, 1));
    try std.testing.expectEqual(rules.EdgeInsetsPx{ .left = 2 * m, .top = 2 * m, .right = 2 * m, .bottom = 2 * m }, viewInsetsPx(true, 2));
}

test "viewIn: the buffer less its insets, never past it" {
    try std.testing.expectEqual(View{ .w_px = 800, .h_px = 600 }, viewIn(800, 600, .{}));
    try std.testing.expectEqual(View{ .x_px = 24, .y_px = 24, .w_px = 752, .h_px = 552 }, viewIn(800, 600, viewInsetsPx(true, 2)));
    try std.testing.expectEqual(View{ .x_px = 24, .y_px = 24, .w_px = 0, .h_px = 0 }, viewIn(40, 30, viewInsetsPx(true, 2)));
}
