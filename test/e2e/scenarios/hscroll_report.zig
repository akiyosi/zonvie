// hscroll_report — what the horizontal scrollbar is drawn from and what its
// drag asks for, against a real Neovim:
//   * the injected reporter describes a 'nowrap' window's sideways view
//     (leftcol, text width, longest shown line, gutter, text area) and keeps it current
//     through scrolling, edits and option changes;
//   * under 'wrap' it reports nothing to scroll;
//   * a line brought in by a vertical scroll is measured once the scroll
//     stops, and a very long line counts by its head;
//   * at the shift level it measures nothing and does not follow edits, yet
//     still reports where 'leftcol' went;
//   * scrollToLeftcol lands on the column it names, also when the cursor's
//     own line is too short to be scrolled that far (the cursor then moves to
//     the longest shown line, as under Neovim's horizontal wheel).

const std = @import("std");
const Harness = @import("../harness.zig").Harness;
const zc = @import("zonvie_core");
const View = zc.grid_mod.HorizontalView;

fn waitView(h: *Harness, g: i64, want: View) !void {
    const Ctx = struct { g: i64, want: View };
    h.waitUntil(Ctx{ .g = g, .want = want }, struct {
        fn check(c: Ctx, hh: *Harness) bool {
            var v = hh.horizontalView(c.g) orelse return false;
            // The window's height and the shift a flush has yet to spend are
            // not this scenario's to pin down.
            v.text_rows = c.want.text_rows;
            v.shift_cols = c.want.shift_cols;
            return std.meta.eql(v, c.want);
        }
    }.check, h.opts.timeout_ms) catch |e| {
        std.debug.print("[e2e] hscroll_report: want {any}, have {any}\n", .{ want, h.horizontalView(g) });
        return e;
    };
}

/// The shift level: content_cols is what the view shows (leftcol + text_cols),
/// whatever the lines hold.
fn runShiftLevel(alloc: std.mem.Allocator) !void {
    var h = try Harness.init(alloc, .{ .cols = 40, .hscroll_report = .shift });
    defer h.deinit();
    const g = h.winGrid();

    try h.command("set nowrap sidescroll=1 sidescrolloff=0");
    try h.command("call setline(1, [repeat('x', 100), 'ab', repeat('y', 60)])");
    try h.command("normal! 10zl");
    try waitView(h, g, .{ .leftcol = 10, .text_cols = 40, .content_cols = 50, .textoff_cols = 0 });

    // An edit is not followed: the longest line shrinks and nothing is
    // reported. The next scroll still is, with the gutter as it then stands.
    try h.command("call setline(1, repeat('x', 70))");
    try h.command("set number");
    try h.command("normal! 3zl");
    try waitView(h, g, .{ .leftcol = 13, .text_cols = 36, .content_cols = 49, .textoff_cols = 4, .text_col = 4 });

    try h.command("set wrap");
    try waitView(h, g, .{ .leftcol = 0, .text_cols = 36, .content_cols = 0, .textoff_cols = 4, .text_col = 4 });
}

/// What a scroll and a very long line do to content_cols at the view level.
fn runViewMeasuring(alloc: std.mem.Allocator) !void {
    var h = try Harness.init(alloc, .{ .cols = 40, .hscroll_report = .view });
    defer h.deinit();
    const g = h.winGrid();

    // Line 150 is the only long one, far below the first screen.
    try h.command("set nowrap sidescroll=1 sidescrolloff=0 scrolloff=0");
    try h.command("call setline(1, map(range(1, 300), {_, v -> v == 150 ? repeat('z', 90) : 'ab'}))");
    try waitView(h, g, .{ .leftcol = 0, .text_cols = 40, .content_cols = 2, .textoff_cols = 0 });

    // Scrolled into view, it is measured after the scroll has stopped.
    try h.command("normal! 150Gzt");
    try waitView(h, g, .{ .leftcol = 0, .text_cols = 40, .content_cols = 90, .textoff_cols = 0 });

    // And scrolled out again.
    try h.command("normal! ggzt");
    try waitView(h, g, .{ .leftcol = 0, .text_cols = 40, .content_cols = 2, .textoff_cols = 0 });

    // A line past the cap counts by its first 4096 bytes.
    try h.command("call setline(1, repeat('w', 10000))");
    try waitView(h, g, .{ .leftcol = 0, .text_cols = 40, .content_cols = 4096, .textoff_cols = 0 });

    // Below the cap a line is measured whole, tabs and wide cells included.
    try h.command("call setline(1, \"\\t\" .. repeat('漢', 30))");
    try waitView(h, g, .{ .leftcol = 0, .text_cols = 40, .content_cols = 68, .textoff_cols = 0 });
}

pub fn run(alloc: std.mem.Allocator) !void {
    try runShiftLevel(alloc);
    try runViewMeasuring(alloc);
    var h = try Harness.init(alloc, .{ .cols = 40, .hscroll_report = .view });
    defer h.deinit();
    const g = h.winGrid();

    try h.command("set nowrap sidescroll=1 sidescrolloff=0");
    try h.command("call setline(1, [repeat('x', 100), 'ab', repeat('y', 60)])");
    try waitView(h, g, .{ .leftcol = 0, .text_cols = 40, .content_cols = 100, .textoff_cols = 0 });

    // A scroll Neovim makes itself.
    try h.command("normal! 10zl");
    try waitView(h, g, .{ .leftcol = 10, .text_cols = 40, .content_cols = 100, .textoff_cols = 0 });

    // The bar's drag.
    h.core.scrollToLeftcol(g, 55);
    try waitView(h, g, .{ .leftcol = 55, .text_cols = 40, .content_cols = 100, .textoff_cols = 0 });
    h.core.scrollToLeftcol(g, 0);
    try waitView(h, g, .{ .leftcol = 0, .text_cols = 40, .content_cols = 100, .textoff_cols = 0 });

    // From a line that ends left of the target: the cursor goes to the
    // longest shown line and the view still lands.
    try h.command("normal! 2G0");
    h.core.scrollToLeftcol(g, 30);
    try waitView(h, g, .{ .leftcol = 30, .text_cols = 40, .content_cols = 100, .textoff_cols = 0 });
    try h.waitCursor(0, 0, h.opts.timeout_ms);

    // An edit that shortens the longest line.
    h.core.scrollToLeftcol(g, 0);
    try waitView(h, g, .{ .leftcol = 0, .text_cols = 40, .content_cols = 100, .textoff_cols = 0 });
    try h.command("call setline(1, 'short')");
    try waitView(h, g, .{ .leftcol = 0, .text_cols = 40, .content_cols = 60, .textoff_cols = 0 });

    // The gutter comes off the text width.
    try h.command("set number");
    try waitView(h, g, .{ .leftcol = 0, .text_cols = 36, .content_cols = 60, .textoff_cols = 4, .text_col = 4 });

    // A winbar takes the grid's first row.
    try h.command("set winbar=bar");
    try waitView(h, g, .{ .leftcol = 0, .text_cols = 36, .content_cols = 60, .textoff_cols = 4, .text_col = 4, .text_row = 1 });

    // Under 'wrap' nothing scrolls sideways.
    try h.command("set wrap");
    try waitView(h, g, .{ .leftcol = 0, .text_cols = 36, .content_cols = 0, .textoff_cols = 4, .text_col = 4, .text_row = 1 });
}
