// visual/shader_window_cursor_once — with a chain on the window that holds
// the cursor, the native cursor is drawn exactly once, into the frame that
// window's chain reads.
//
// The cursor is a pure red block on a black page. Read by a chain that swaps
// red and blue it shows blue; drawn again after that chain it would show red
// on top. So each arm says not only how many cursors there are but which
// stage drew them:
//   - an identity chain on the window, alone and under an identity surface
//     chain: one red cell;
//   - a swap on the window: one blue cell and no red (nothing drew the cursor
//     after the window chain);
//   - a swap on the window under a swap on the surface: one red cell and no
//     blue (nothing drew it between the two chains either);
//   - a window chain that declares @zonvie-owns-cursor and draws none: no
//     cursor;
//   - the cursor in the other split: one red cell there, and the window
//     chain's iCursorVisible is 0.

const std = @import("std");
const driver = @import("../../driver.zig");
const common = @import("shader_window_common.zig");

const Image = common.Image;

const log_path = "tmp/gui_shader_window_cursor_once.log";
const left_win = "vim.fn.win_getid(1)";

const Cell = struct { w: usize, h: usize };

/// Whether `found` is one filled cell-sized rectangle.
fn isOneCell(found: common.Found, cell: Cell) bool {
    if (found.n == 0) return false;
    const dw = if (found.width() > cell.w) found.width() - cell.w else cell.w - found.width();
    const dh = if (found.height() > cell.h) found.height() - cell.h else cell.h - found.height();
    return dw <= 2 and dh <= 2 and found.n * 10 >= cell.w * cell.h * 9;
}

const Seen = struct { red: common.Found, blue: common.Found };

fn look(g: *driver.Gui, alloc: std.mem.Allocator, label: []const u8) !Seen {
    var img: Image = try g.captureStable(null, 8000);
    defer img.deinit(alloc);
    const frame = common.frameRect(img);
    const seen: Seen = .{ .red = common.find(img, frame, common.isRed), .blue = common.find(img, frame, common.isBlue) };
    std.debug.print(
        "[gui] cursor, {s}: red {d} px in {d}x{d} at ({d},{d}); blue {d} px in {d}x{d}\n",
        .{ label, seen.red.n, seen.red.width(), seen.red.height(), seen.red.x0, seen.red.y0, seen.blue.n, seen.blue.width(), seen.blue.height() },
    );
    return seen;
}

pub fn run(alloc: std.mem.Allocator) !void {
    var g = try common.open(alloc, log_path);
    defer g.deinit();

    // Nothing on the page is red, green or blue but the cursor and the probe.
    try g.exec("execute('set laststatus=0')");
    try g.exec("execute('hi Normal guibg=#000000 guifg=#808080')");
    try g.exec("execute('hi Cursor guibg=#ff0000 guifg=#000000')");
    try g.exec("execute('hi WinSeparator guibg=#000000 guifg=#808080')");
    try g.exec("execute('set guicursor=a:block-Cursor,a:blinkon0')");
    // The cursor on a blank cell, clear of the title bar and of the probe.
    try g.exec("setline(1, map(range(1, 14), {_, i -> 'line   ' .. i}))");
    try g.exec("execute('vsplit')");
    try g.exec("execute('normal! 12G5|')");
    try common.define(g, alloc, "win_identity");
    try common.defineFrom(g, alloc, "swap", "test/gui/fixtures/shaders/swap_red_blue.glsl", "");
    try common.define(g, alloc, "win_cursor_count");
    try common.define(g, alloc, "win_cursor_visible");

    try common.assign(g, alloc, log_path, "win_identity", left_win);
    var first = try g.captureStable(null, 8000);
    defer first.deinit(alloc);
    const geo = try common.geometry(alloc, log_path, first, try g.evalInt("winwidth(1)"), try g.evalInt("winheight(1)"));
    const cell: Cell = .{ .w = @intFromFloat(@round(geo.cell_w)), .h = @intFromFloat(@round(geo.cell_h)) };
    const left = try common.winRect(g, geo, 1);

    var seen = try look(g, alloc, "identity on the window");
    if (!isOneCell(seen.red, cell) or seen.blue.n != 0) return error.NotOneCursor;
    const at_x = seen.red.x0;
    const at_y = seen.red.y0;
    if (at_x >= left.x1) return error.CursorNotInAssignedWindow;

    try common.useWhole(g, alloc, log_path, "win_identity");
    seen = try look(g, alloc, "identity on the window and on the surface");
    if (!isOneCell(seen.red, cell) or seen.blue.n != 0) return error.NotOneCursor;
    if (seen.red.x0 != at_x or seen.red.y0 != at_y) return error.CursorMoved;
    try common.useNone(g, alloc, log_path);

    try common.assign(g, alloc, log_path, "swap", left_win);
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

    try common.assign(g, alloc, log_path, "win_cursor_count", left_win);
    seen = try look(g, alloc, "a window chain that owns the cursor");
    if (seen.red.n != 0 or seen.blue.n != 0) return error.CursorDrawnOverOwningChain;

    // iCursorVisible, with the cursor in the window and then out of it.
    try common.assign(g, alloc, log_path, "win_cursor_visible", left_win);
    const probe: common.Rect = .{ .x0 = left.x1 - 20, .y0 = left.y0 + 4, .x1 = left.x1 - 4, .y1 = left.y0 + 20 };
    const probe_area = (probe.x1 - probe.x0) * (probe.y1 - probe.y0);
    {
        var img = try g.captureStable(null, 8000);
        defer img.deinit(alloc);
        const green = common.find(img, probe, common.isGreen).n;
        const red = common.find(img, common.frameRect(img), common.isRed);
        std.debug.print("[gui] cursor in the window: probe green {d} of {d} px; red {d} px\n", .{ green, probe_area, red.n });
        if (green != probe_area) return error.CursorVisibleNotSetInWindow;
        if (!isOneCell(red, cell)) return error.NotOneCursor;
    }
    try g.exec("execute('wincmd l')");
    try g.exec("execute('normal! 12G5|')");
    {
        var img = try g.captureStable(null, 8000);
        defer img.deinit(alloc);
        const blue = common.find(img, probe, common.isBlue).n;
        const red = common.find(img, common.frameRect(img), common.isRed);
        std.debug.print(
            "[gui] cursor in the other split: probe blue {d} of {d} px; red {d} px in {d}x{d} at x={d} (window ends at {d})\n",
            .{ blue, probe_area, red.n, red.width(), red.height(), red.x0, left.x1 },
        );
        if (blue != probe_area) return error.CursorVisibleSetOutsideWindow;
        if (!isOneCell(red, cell)) return error.NotOneCursor;
        if (red.x0 < left.x1) return error.CursorInWrongWindow;
    }
}
