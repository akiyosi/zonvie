// hscroll_keys_ease — a sideways scroll of a 'nowrap' window glides to its
// place the way a one-row vertical scroll does, instead of jumping.
//
// Neovim scrolls sideways by resending the rows, so nothing but the core's
// shift report tells the frontend the text moved. The frontend seeds an ease
// from it, draws the new rows offset and lets the offset decay to zero.
//
// Observed through the app's own lines rather than pixels, as
// extwin_keyboard_scroll_eases does: a glide and a jump end on the same
// picture, and differ only in whether offsets were drawn in between.
//   [hscroll_seed] colsDelta=<cols> offsetPx=<px>   one per committed shift
//   [hscroll_draw] dxPx=<px>                        one per frame drawn offset
//   [hscroll_rest]                                  the ease came to rest
//
// Five claims:
//   * `zl` (leftcol grows, text moves left) seeds a positive offset: the new
//     rows start right of home;
//   * the offset is drawn over several frames, shrinks, and comes to rest;
//   * `zh` seeds a negative one and comes to rest too;
//   * a jump past one wheel event ('mousescroll' hor) lands at once;
//   * an external window, which eases on its own surface, glides the same.
//
// Driven by keys: a sideways swipe pays wheel events out of a pixel bank, so
// how many columns one produces is not the scenario's to choose.
//
// macOS-only: the sideways ease is drawn by the macOS frontend.

const std = @import("std");
const driver = @import("../../driver.zig");
const Gui = driver.Gui;
const gui_io = @import("../../gui_io.zig");
const app_log = @import("../../app_log.zig");

const log_path = "tmp/gui_hscroll_ease.log";
const seed_marker = "[hscroll_seed]";
const draw_marker = "[hscroll_draw]";
const rest_marker = "[hscroll_rest]";

/// Frames an ease must be drawn offset for: one proves a seed landed, the
/// animation is the frames after it.
const min_offset_frames = 3;

const Ease = struct {
    /// The surface that seeded: 1 is the main window, an external window
    /// names its grid.
    surface: f64,
    cols_delta: f64,
    seeded_px: f64,
    frames: usize,
    peak_px: f64,
    last_px: f64,
    /// Every offset drawn was on the seed's side of home.
    one_sided: bool,
};

/// Send `keys`, wait for the ease they seed to come to rest, and read it
/// back from the log.
fn scrollAndMeasure(alloc: std.mem.Allocator, g: *Gui, keys: []const u8) !Ease {
    const t0 = try app_log.nowMs(alloc, log_path);
    try g.remoteSend(keys);
    try app_log.waitForSince(alloc, log_path, rest_marker, t0, 5_000);

    const seed = (try app_log.lastLineSince(alloc, log_path, seed_marker, t0)) orelse return error.NoSeedLogged;
    defer alloc.free(seed);
    var ease: Ease = .{
        .surface = app_log.field(seed, "surface") orelse return error.SeedLineUnparsable,
        .cols_delta = app_log.field(seed, "colsDelta") orelse return error.SeedLineUnparsable,
        .seeded_px = app_log.field(seed, "offsetPx") orelse return error.SeedLineUnparsable,
        .frames = 0,
        .peak_px = 0,
        .last_px = 0,
        .one_sided = true,
    };

    const draws = try app_log.linesSince(alloc, log_path, draw_marker, t0);
    defer alloc.free(draws);
    var it = std.mem.splitScalar(u8, draws, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        const dx = app_log.field(line, "dxPx") orelse return error.DrawLineUnparsable;
        ease.frames += 1;
        ease.peak_px = @max(ease.peak_px, @abs(dx));
        ease.last_px = @abs(dx);
        if ((dx < 0) != (ease.seeded_px < 0)) ease.one_sided = false;
    }
    std.debug.print(
        "[gui] hscroll {s}: colsDelta={d} seeded={d:.1}px frames={d} peak={d:.0}px last={d:.0}px\n",
        .{ keys, ease.cols_delta, ease.seeded_px, ease.frames, ease.peak_px, ease.last_px },
    );
    return ease;
}

fn expectEased(ease: Ease) !void {
    if (ease.frames < min_offset_frames) return error.SidewaysScrollNotEased;
    if (!ease.one_sided) return error.OffsetDrawnOnTheWrongSide;
    // Drawn offsets never exceed what was seeded, and the last one drawn is
    // smaller than the largest: the offset decayed instead of being replaced.
    if (ease.peak_px > @abs(ease.seeded_px) + 0.5) return error.OffsetDrawnPastTheSeed;
    if (ease.last_px >= ease.peak_px) return error.OffsetDidNotDecay;
}

pub fn run(alloc: std.mem.Allocator) !void {
    std.Io.Dir.cwd().createDirPath(gui_io.io(), "tmp") catch {};
    std.Io.Dir.cwd().deleteFile(gui_io.io(), log_path) catch {};

    var g = try Gui.init(alloc, .{ .app_args = &.{ "--log", log_path } });
    defer g.deinit();
    g.activateApp();
    try app_log.waitFramesAfter(alloc, log_path, 1, 1, 0, 10_000);

    // hor:6 is Neovim's default, stated so the jump below is past it.
    try g.exec("execute('set nowrap number sidescroll=1 sidescrolloff=0 mousescroll=ver:3,hor:6 | " ++
        "call setline(1, map(range(1, 30), {_, v -> repeat(\"0123456789abcdefghij\", 20) .. v}))')");
    gui_io.sleepNs(500 * std.time.ns_per_ms);
    if (try g.evalInt("winsaveview().leftcol") != 0) return error.DidNotStartAtColumnZero;

    // 'leftcol' grows: the text moves left, so the new rows start right of
    // where they belong.
    const left = try scrollAndMeasure(alloc, g, "3zl");
    if (try g.evalInt("winsaveview().leftcol") != 3) return error.NeovimDidNotScroll;
    if (left.cols_delta != 3) return error.SeedCarriedAnotherShift;
    if (left.seeded_px <= 0) return error.SeedHasTheWrongSign;
    try expectEased(left);

    // And back: the new rows start left of where they belong.
    const right = try scrollAndMeasure(alloc, g, "2zh");
    if (try g.evalInt("winsaveview().leftcol") != 1) return error.NeovimDidNotScroll;
    if (right.cols_delta != -2) return error.SeedCarriedAnotherShift;
    if (right.seeded_px >= 0) return error.SeedHasTheWrongSign;
    try expectEased(right);

    // Mid-ease pictures for a person to look at; nothing is asserted on
    // them, and a machine without screen-recording permission skips them.
    {
        try g.remoteSend("6zl");
        var i: usize = 0;
        while (i < 6) : (i += 1) {
            var img = driver.capture.captureMainWindow(alloc, g.app_pid, null) catch break;
            defer img.deinit(alloc);
            var buf: [64]u8 = undefined;
            const path = std.fmt.bufPrint(&buf, "tmp/gui_hscroll_ease_{d}{s}", .{ i, driver.capture.image_ext }) catch break;
            driver.capture.writeImage(alloc, path, img) catch break;
        }
        gui_io.sleepNs(600 * std.time.ns_per_ms);
    }

    // Past one wheel event's worth the scroll is a jump: it is reported,
    // takes no offset, and no frame is drawn offset for it.
    const t_jump = try app_log.nowMs(alloc, log_path);
    try g.remoteSend("20zl");
    try app_log.waitForSince(alloc, log_path, seed_marker, t_jump, 5_000);
    gui_io.sleepNs(400 * std.time.ns_per_ms);
    const jump = (try app_log.lastLineSince(alloc, log_path, seed_marker, t_jump)) orelse return error.NoSeedLogged;
    defer alloc.free(jump);
    if ((app_log.field(jump, "colsDelta") orelse 0) != 20) return error.SeedCarriedAnotherShift;
    if ((app_log.field(jump, "offsetPx") orelse 1) != 0) return error.JumpTookAnOffset;
    const jump_frames = try app_log.countLinesSince(alloc, log_path, draw_marker, t_jump);
    std.debug.print("[gui] hscroll 20zl: frames drawn offset={d}\n", .{jump_frames});
    if (jump_frames != 0) return error.JumpWasEased;
    if (left.surface != 1) return error.MainWindowSeedNamedAnotherSurface;

    // An external window draws its grid as its own surface's root.
    const before = driver.snapshotWindows(g.app_pid);
    const before_ext = try app_log.lineMark(alloc, log_path);
    try g.exec(
        "luaeval('(function() local b = vim.api.nvim_create_buf(false, true) " ++
            "local lines = {} for i = 1, 30 do lines[i] = string.rep(\"0123456789abcdefghij\", 20) .. i end " ++
            "vim.api.nvim_buf_set_lines(b, 0, -1, true, lines) " ++
            "local w = vim.api.nvim_open_win(b, true, {external=true, width=60, height=20}) " ++
            "vim.wo[w].wrap = false " ++
            "return 1 end)()')",
    );
    _ = try driver.waitNewWindow(g.app_pid, before.slice(), 150);
    try app_log.waitFramesAfter(alloc, log_path, app_log.any_external_surface, 2, before_ext, 10_000);
    gui_io.sleepNs(300 * std.time.ns_per_ms);

    const ext = try scrollAndMeasure(alloc, g, "3zl");
    if (ext.surface == 1) return error.ExternalWindowSeededOnTheMainSurface;
    if (ext.cols_delta != 3) return error.SeedCarriedAnotherShift;
    if (ext.seeded_px <= 0) return error.SeedHasTheWrongSign;
    try expectEased(ext);
}
