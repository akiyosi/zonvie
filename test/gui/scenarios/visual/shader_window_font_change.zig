// visual/shader_window_font_change — a window's chain follows a change of
// the cell size.
//
// A larger `guifont` changes the size every cell is drawn at, and with it
// the size and place of each window in pixels, as a change of the display
// scale does. The chain's textures are made again at the new size and the
// tint covers exactly the window, not the rect it had before.

const std = @import("std");
const builtin = @import("builtin");
const common = @import("shader_window_common.zig");
const app_log = @import("../../app_log.zig");

const Image = common.Image;

const log_path = "tmp/gui_shader_window_font_change.log";
const left_win = "vim.fn.win_getid(1)";

/// A font the host has, larger than the one the scenario starts with:
/// fixture.guifont's family on macOS and Windows. Linux refuses a family
/// that is not installed (it has no Menlo, so the fixture's font is not
/// applied there and the start is the default); `monospace` is fontconfig's
/// alias, at a size well past the default's.
const larger_font = switch (builtin.os.tag) {
    .windows => "Consolas:h18",
    .linux => "monospace:h24",
    else => "Menlo:h18",
};

fn isRedHeavy(r: u8, _: u8, _: u8) bool {
    return r > 215;
}

fn redShare(img: Image, rect: common.Rect) f64 {
    const area = (rect.x1 - rect.x0) * (rect.y1 - rect.y0);
    if (area == 0) return 0;
    return @as(f64, @floatFromInt(common.find(img, rect, isRedHeavy).n)) / @as(f64, @floatFromInt(area));
}

pub fn run(alloc: std.mem.Allocator) !void {
    var g = try common.open(alloc, log_path);
    defer g.deinit();

    try g.exec("execute('hi Normal guibg=#000000 guifg=#808080')");
    // Nothing around the window is red-heavy by itself: the default
    // separator and status line are light.
    try g.exec("execute('hi WinSeparator guibg=#000000 guifg=#404040')");
    try g.exec("execute('hi StatusLine guibg=#202020 guifg=#808080')");
    try g.exec("execute('hi StatusLineNC guibg=#202020 guifg=#606060')");
    try g.exec("setline(1, map(range(1, 200), {_, i -> printf('%3d %s', i, repeat(nr2char(65 + i % 26), 30))}))");
    try g.exec("execute('vsplit')");
    try common.define(g, alloc, "win_tint_red");
    try common.assign(g, alloc, log_path, "win_tint_red", left_win);
    var small = try g.captureStable(null, 8000);
    defer small.deinit(alloc);
    const geo_small = try common.geometry(alloc, log_path, small, try g.evalInt("winwidth(1)"), try g.evalInt("winheight(1)"));
    const tinted_small = try common.winRect(g, geo_small, 1);
    if (redShare(small, tinted_small.inset(1)) < 0.95) return error.WindowNotTinted;

    const mark = try app_log.lineMark(alloc, log_path);
    try g.exec("execute('set guifont=" ++ larger_font ++ "')");
    try common.waitChain(alloc, log_path, "grid=", " textures ", mark);
    var large = try g.captureStable(null, 8000);
    defer large.deinit(alloc);
    const geo_large = try common.geometry(alloc, log_path, large, try g.evalInt("winwidth(1)"), try g.evalInt("winheight(1)"));
    const tinted_large = try common.winRect(g, geo_large, 1);
    const plain_large = try common.winRect(g, geo_large, 2);
    const inside = redShare(large, tinted_large.inset(1));
    const outside = redShare(large, plain_large.inset(1));
    // The window's edges, where a tint left at the old size would show: its
    // last cell column and row are tinted, and the separator column and the
    // status line just past them are not.
    const cw = geo_large.widthPx(1);
    const ch: usize = @intFromFloat(@round(geo_large.cell_h));
    const t = tinted_large;
    if (cw < 4 or ch < 4 or t.x1 < t.x0 + 2 * cw or t.y1 < t.y0 + 2 * ch) return error.GeometryUnusable;
    const last_col = redShare(large, .{ .x0 = t.x1 - cw + 1, .y0 = t.y0 + 1, .x1 = t.x1 - 1, .y1 = t.y1 - 1 });
    const last_row = redShare(large, .{ .x0 = t.x0 + 1, .y0 = t.y1 - ch + 1, .x1 = t.x1 - 1, .y1 = t.y1 - 1 });
    // From half a cell out: the rect is a few pixels off where the view's
    // origin is (as the other scenarios' margins allow for), which is far
    // less than the cell a tint at the old size would be off by.
    const past_col = redShare(large, .{ .x0 = t.x1 + cw / 2, .y0 = t.y0 + 1, .x1 = t.x1 + cw - 1, .y1 = t.y1 - 1 });
    const past_row = redShare(large, .{ .x0 = t.x0 + 1, .y0 = t.y1 + ch / 2, .x1 = t.x1 - 1, .y1 = @min(t.y1 + ch - 1, large.h) });
    std.debug.print(
        "[gui] font change: cell {d:.1}x{d:.1} -> {d:.1}x{d:.1}; red-heavy share {d:.4} in the window, {d:.4} in the other one; last column {d:.4}, last row {d:.4}, past the column {d:.4}, past the row {d:.4}\n",
        .{ geo_small.cell_w, geo_small.cell_h, geo_large.cell_w, geo_large.cell_h, inside, outside, last_col, last_row, past_col, past_row },
    );
    if (geo_large.cell_h <= geo_small.cell_h) return error.CellSizeDidNotChange;
    if (inside < 0.95) return error.TintDidNotFollowCellSize;
    if (outside > 0.05) return error.TintOutsideItsWindow;
    if (last_col < 0.9 or last_row < 0.9) return error.TintShortOfItsWindow;
    if (past_col > 0.1 or past_row > 0.1) return error.TintPastItsWindow;
}
