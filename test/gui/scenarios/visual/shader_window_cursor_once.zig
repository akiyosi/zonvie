// visual/shader_window_cursor_once — with a chain on the window that holds
// the cursor, the native cursor is drawn exactly once, into the frame that
// window's chain reads, at the place it has without the chain.
//
// The assigned window is the lower right one of three, so its origin is off
// the surface's in both axes: a cursor placed in the window's texture with
// the surface's origin, or cursor uniforms left in surface pixels, land
// somewhere else.
//
// The cursor is a pure red block on a black page. Read by a chain that swaps
// red and blue it shows blue; drawn again after that chain it would show red
// on top. So each arm says not only how many cursors there are but which
// stage drew them, and each holds the cursor to its place in a capture taken
// before any chain:
//   - an identity chain on the window, alone and under an identity surface
//     chain: one red cell;
//   - a swap on the window: one blue cell and no red (nothing drew the cursor
//     after the window chain);
//   - a swap on the window under a swap on the surface: one red cell and no
//     blue (nothing drew it between the two chains either);
//   - a window chain that declares @zonvie-owns-cursor and draws none: no
//     cursor;
//   - a chain that paints green over the rectangle iCurrentCursor names: the
//     green is the cursor's cell;
//   - the cursor in another split: one red cell there, and the window
//     chain's iCursorVisible is 0;
//   - a float over the cursor's cell: without a chain the cursor shows over
//     the float; with one the cursor is part of the window's picture, so the
//     float covers it, and the float's pixels there are what they are with
//     the cursor elsewhere.

const std = @import("std");
const driver = @import("../../driver.zig");
const common = @import("shader_window_common.zig");

const Image = common.Image;

const log_path = "tmp/gui_shader_window_cursor_once.log";
const assigned_win = "vim.fn.win_getid(3)";
const cursor_home = "execute('normal! 12G5|')";

const Cell = struct { w: usize, h: usize };

/// Whether `found` is one filled cell-sized rectangle.
fn isOneCell(found: common.Found, cell: Cell) bool {
    if (found.n == 0) return false;
    const dw = if (found.width() > cell.w) found.width() - cell.w else cell.w - found.width();
    const dh = if (found.height() > cell.h) found.height() - cell.h else cell.h - found.height();
    return dw <= 2 and dh <= 2 and found.n * 10 >= cell.w * cell.h * 9;
}

/// The float's background or its text, neither of which the page has.
fn isFloatGrey(r: u8, g: u8, b: u8) bool {
    return r >= 0x28 and g >= 0x28 and b >= 0x28;
}

/// Top-left of what was found, (0, 0) for nothing.
fn origin(found: common.Found) [2]usize {
    return if (found.n == 0) .{ 0, 0 } else .{ found.x0, found.y0 };
}

const Seen = struct { red: common.Found, blue: common.Found, green: common.Found };

fn look(g: *driver.Gui, alloc: std.mem.Allocator, label: []const u8) !Seen {
    var img: Image = try g.captureStable(null, 8000);
    defer img.deinit(alloc);
    const frame = common.frameRect(img, try common.view(alloc, log_path, img));
    const seen: Seen = .{
        .red = common.find(img, frame, common.isRed),
        .blue = common.find(img, frame, common.isBlue),
        .green = common.find(img, frame, common.isGreen),
    };
    std.debug.print(
        "[gui] cursor, {s}: red {d} px in {d}x{d} at ({d},{d}); blue {d} px in {d}x{d} at ({d},{d}); green {d} px in {d}x{d} at ({d},{d})\n",
        .{
            label,
            seen.red.n,   seen.red.width(),   seen.red.height(),   origin(seen.red)[0],   origin(seen.red)[1],
            seen.blue.n,  seen.blue.width(),  seen.blue.height(),  origin(seen.blue)[0],  origin(seen.blue)[1],
            seen.green.n, seen.green.width(), seen.green.height(), origin(seen.green)[0], origin(seen.green)[1],
        },
    );
    return seen;
}

pub fn run(alloc: std.mem.Allocator) !void {
    var g = try common.open(alloc, log_path);
    defer g.deinit();

    // Nothing on the page is red, green or blue but the cursor and the probes.
    try g.exec("execute('set laststatus=0')");
    try g.exec("execute('hi Normal guibg=#000000 guifg=#808080')");
    try g.exec("execute('hi NormalFloat guibg=#303030 guifg=#808080')");
    try g.exec("execute('hi Cursor guibg=#ff0000 guifg=#000000')");
    try g.exec("execute('hi WinSeparator guibg=#000000 guifg=#808080')");
    try g.exec("execute('set guicursor=a:block-Cursor,a:blinkon0')");
    // The cursor on a blank cell.
    try g.exec("setline(1, map(range(1, 14), {_, i -> 'line   ' .. i}))");
    // Window 1 on the left, 2 above 3 on the right; the cursor in 3.
    try g.exec("execute('vsplit')");
    try g.exec("execute('wincmd l')");
    try g.exec("execute('split')");
    try g.exec("execute('wincmd j')");
    try g.exec(cursor_home);
    if (try g.evalInt("winnr()") != 3) return error.UnexpectedWindowLayout;
    try common.define(g, alloc, "win_identity");
    try common.defineFrom(g, alloc, "swap", "test/gui/fixtures/shaders/swap_red_blue.glsl", "");
    try common.define(g, alloc, "win_cursor_count");
    try common.define(g, alloc, "win_cursor_visible");
    try common.define(g, alloc, "win_cursor_mark");

    // Where the cursor is with no chain anywhere.
    const unshaded = try look(g, alloc, "no chain");
    const at_x = unshaded.red.x0;
    const at_y = unshaded.red.y0;

    try common.assign(g, alloc, log_path, "win_identity", assigned_win);
    var first = try g.captureStable(null, 8000);
    defer first.deinit(alloc);
    const geo = try common.geometry(alloc, log_path, first, try g.evalInt("winwidth(3)"), try g.evalInt("winheight(3)"));
    const cell: Cell = .{ .w = @intFromFloat(@round(geo.cell_w)), .h = @intFromFloat(@round(geo.cell_h)) };
    const win = try common.winRect(g, geo, 3);
    std.debug.print("[gui] assigned window at ({d},{d})-({d},{d}) of the capture, editor top {d}\n", .{ win.x0, win.y0, win.x1, win.y1, geo.top });
    // Gates: one cursor without a chain, inside the assigned window, and
    // that window off the surface's origin in both axes.
    if (!isOneCell(unshaded.red, cell)) return error.NotOneCursor;
    if (win.x0 < 4 * cell.w or win.y0 < geo.top + 4 * cell.h) return error.AssignedWindowAtOrigin;
    if (at_x < win.x0 or at_x >= win.x1 or at_y < win.y0 or at_y >= win.y1) return error.CursorNotInAssignedWindow;

    var seen = try look(g, alloc, "identity on the window");
    if (!isOneCell(seen.red, cell) or seen.blue.n != 0) return error.NotOneCursor;
    if (seen.red.x0 != at_x or seen.red.y0 != at_y) return error.CursorMoved;

    try common.useWhole(g, alloc, log_path, "win_identity");
    seen = try look(g, alloc, "identity on the window and on the surface");
    if (!isOneCell(seen.red, cell) or seen.blue.n != 0) return error.NotOneCursor;
    if (seen.red.x0 != at_x or seen.red.y0 != at_y) return error.CursorMoved;
    try common.useNone(g, alloc, log_path);

    try common.assign(g, alloc, log_path, "swap", assigned_win);
    seen = try look(g, alloc, "swap on the window");
    if (seen.red.n != 0) return error.CursorDrawnAfterWindowChain;
    if (!isOneCell(seen.blue, cell)) return error.CursorNotInWindowChainInput;
    if (seen.blue.x0 != at_x or seen.blue.y0 != at_y) return error.CursorMoved;

    try common.useWhole(g, alloc, log_path, "swap");
    seen = try look(g, alloc, "swap on the window and on the surface");
    if (seen.blue.n != 0) return error.CursorDrawnBetweenChains;
    if (!isOneCell(seen.red, cell)) return error.NotOneCursor;
    if (seen.red.x0 != at_x or seen.red.y0 != at_y) return error.CursorMoved;
    try common.useNone(g, alloc, log_path);

    try common.assign(g, alloc, log_path, "win_cursor_count", assigned_win);
    seen = try look(g, alloc, "a window chain that owns the cursor");
    if (seen.red.n != 0 or seen.blue.n != 0) return error.CursorDrawnOverOwningChain;

    // iCurrentCursor is the cursor's cell in the window's own pixels.
    try common.assign(g, alloc, log_path, "win_cursor_mark", assigned_win);
    seen = try look(g, alloc, "green over iCurrentCursor");
    if (!isOneCell(seen.green, cell)) return error.CursorRectNotOneCell;
    if (seen.green.x0 != at_x or seen.green.y0 != at_y) return error.CursorRectNotOnCursor;
    if (seen.red.n != 0) return error.CursorRectNotOnCursor;

    // iCursorVisible, with the cursor in the window and then out of it.
    try common.assign(g, alloc, log_path, "win_cursor_visible", assigned_win);
    const probe: common.Rect = .{ .x0 = win.x1 - 20, .y0 = win.y0 + 4, .x1 = win.x1 - 4, .y1 = win.y0 + 20 };
    const probe_area = (probe.x1 - probe.x0) * (probe.y1 - probe.y0);
    {
        var img = try g.captureStable(null, 8000);
        defer img.deinit(alloc);
        const green = common.find(img, probe, common.isGreen).n;
        const red = common.find(img, common.frameRect(img, try common.view(alloc, log_path, img)), common.isRed);
        std.debug.print("[gui] cursor in the window: probe green {d} of {d} px; red {d} px\n", .{ green, probe_area, red.n });
        if (green != probe_area) return error.CursorVisibleNotSetInWindow;
        if (!isOneCell(red, cell)) return error.NotOneCursor;
    }
    try g.exec("execute('1wincmd w')");
    try g.exec(cursor_home);
    {
        var img = try g.captureStable(null, 8000);
        defer img.deinit(alloc);
        const blue = common.find(img, probe, common.isBlue).n;
        const red = common.find(img, common.frameRect(img, try common.view(alloc, log_path, img)), common.isRed);
        std.debug.print(
            "[gui] cursor in another split: probe blue {d} of {d} px; red {d} px in {d}x{d} at x={d} (assigned window starts at {d})\n",
            .{ blue, probe_area, red.n, red.width(), red.height(), red.x0, win.x0 },
        );
        if (blue != probe_area) return error.CursorVisibleSetOutsideWindow;
        if (!isOneCell(red, cell)) return error.NotOneCursor;
        if (red.x0 >= win.x0) return error.CursorInWrongWindow;
    }

    // A float over the cursor's cell.
    try g.exec("execute('3wincmd w')");
    try g.exec(cursor_home);
    try common.unassign(g, alloc, log_path, assigned_win);
    try g.exec(
        \\luaeval('(function() local b = vim.api.nvim_create_buf(false, true) vim.api.nvim_buf_set_lines(b, 0, -1, false, {"float one", "float two", "float three"}) vim.api.nvim_open_win(b, false, {relative="win", win=vim.fn.win_getid(3), row=10, col=1, width=12, height=3, style="minimal", focusable=false}) return 1 end)()')
    );
    const cursor_cell: common.Rect = .{ .x0 = at_x, .y0 = at_y, .x1 = at_x + cell.w, .y1 = at_y + cell.h };
    seen = try look(g, alloc, "under a float, no chain");
    // Without a chain the cursor is composited last and shows over the float.
    if (!isOneCell(seen.red, cell) or seen.red.x0 != at_x or seen.red.y0 != at_y) return error.CursorNotOverFloatWithoutChain;

    try common.assign(g, alloc, log_path, "win_identity", assigned_win);
    var covered = try g.captureStable(null, 8000);
    defer covered.deinit(alloc);
    const red_covered = common.find(covered, common.frameRect(covered, try common.view(alloc, log_path, covered)), common.isRed).n;
    try g.exec("execute('normal! 3G5|')");
    var elsewhere = try g.captureStable(null, 8000);
    defer elsewhere.deinit(alloc);
    const red_elsewhere = common.find(elsewhere, common.frameRect(elsewhere, try common.view(alloc, log_path, elsewhere)), common.isRed);
    const float_diff = try common.regionDiff(covered, elsewhere, cursor_cell.x0, cursor_cell.y0, cursor_cell.x1, cursor_cell.y1);
    // The float has to be what lies over the cell: it is not the black page.
    const float_px = common.find(elsewhere, cursor_cell, isFloatGrey).n;
    std.debug.print(
        "[gui] under a float, identity on the window: red {d} px; with the cursor moved away red {d} px at ({d},{d}); the float over the cursor's cell differs by {d} px between the two ({d} of its px are the float's)\n",
        .{ red_covered, red_elsewhere.n, red_elsewhere.x0, red_elsewhere.y0, float_diff, float_px },
    );
    if (float_px * 2 < cell.w * cell.h) return error.FloatNotOverCursorCell;
    if (red_covered != 0) return error.CursorShowsThroughFloat;
    if (!isOneCell(red_elsewhere, cell) or red_elsewhere.y0 >= at_y) return error.CursorDidNotMoveAway;
    if (float_diff != 0) return error.FloatChangedOverCursor;
}
