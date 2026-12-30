// main_cursor_scroll_clip — a cursor on the window's bottom row must stay
// whole while a trackpad scroll eases the content under it.
//
// The cursor is composited onto the drawable in its own pass, with the
// scroll offset and the content-band clip the rows are drawn with. The main
// window's grid sits inside the drawable by the grid insets (the editor
// card, a title band), so that pass runs in a viewport whose origin is not
// the target's. A clip that reads the fragment position as if it were cuts
// the cursor short of the band's bottom edge by the top inset.
//
// Scrolling up pushes the cursor onto the bottom row and holds it there
// while the offset eases out, which is where the cut shows. The cursor is
// painted a colour nothing else uses and measured in the captures: it may
// be shorter than at rest only where it meets the bottom edge of the band.
//
// macOS-only: drives the macOS frontend's smooth-scroll path.

const std = @import("std");
const driver = @import("../../driver.zig");
const platform = driver.platform;
const capture = driver.capture;
const Gui = driver.Gui;
const gui_io = @import("../../gui_io.zig");

const log_path = "tmp/gui_main_cursor_scroll_clip.log";

/// Capture rows [top, bottom) holding cursor-coloured pixels, and how many.
const CursorSpan = struct { top: usize, bottom: usize, pixels: usize };

/// The cursor is #ff00ff on both fg and bg, so its cell is solid.
fn isCursorColour(px: []const u8) bool {
    return px[0] > 200 and px[1] < 80 and px[2] > 200;
}

fn cursorSpan(img: capture.Image) ?CursorSpan {
    var span: ?CursorSpan = null;
    const stride = @as(usize, img.w) * 4;
    var y: usize = 0;
    while (y < img.h) : (y += 1) {
        var n: usize = 0;
        var x: usize = 0;
        while (x < img.w) : (x += 1) {
            if (isCursorColour(img.rgba[y * stride + x * 4 ..][0..4])) n += 1;
        }
        if (n == 0) continue;
        if (span) |*s| {
            s.bottom = y + 1;
            s.pixels += n;
        } else {
            span = .{ .top = y, .bottom = y + 1, .pixels = n };
        }
    }
    return span;
}

const Counts = struct { shots: usize = 0, moved: usize = 0, cut_inside: usize = 0, vanished: usize = 0 };

fn sample(alloc: std.mem.Allocator, window: platform.MainWindow, rest: CursorSpan, out: *Counts) void {
    var shot = capture.captureWindow(alloc, window.number) catch return;
    defer shot.deinit(alloc);
    out.shots += 1;
    const span = cursorSpan(shot) orelse {
        out.vanished += 1;
        return;
    };
    const full_h = rest.bottom - rest.top;
    // The offset lifts the cursor's row off the band's bottom edge.
    if (span.bottom + 2 < rest.bottom) out.moved += 1;
    // Shorter than at rest with its lower edge clear of the band's: nothing
    // legitimate cuts it there.
    if (span.bottom - span.top + 1 < full_h and span.bottom + 1 < rest.bottom) {
        if (out.cut_inside == 0) {
            std.debug.print(
                "[gui] cursor rows {d}..{d} ({d} px tall), at rest {d}..{d} ({d} px tall)\n",
                .{ span.top, span.bottom, span.bottom - span.top, rest.top, rest.bottom, full_h },
            );
            capture.writeImage(alloc, "tmp/gui_failed_main_cursor_scroll_clip" ++ capture.image_ext, shot) catch {};
        }
        out.cut_inside += 1;
    }
}

pub fn run(alloc: std.mem.Allocator) !void {
    if (!platform.accessibilityTrusted()) {
        std.debug.print(
            "[gui] skipped: not trusted for Accessibility, so scroll gestures cannot target the window. " ++
                "Grant this binary under System Settings > Privacy & Security > Accessibility.\n",
            .{},
        );
        return error.SkipZigTest;
    }

    // A unified titlebar: the grid starts below the title band, inside the
    // editor card, so the top inset is not zero.
    std.Io.Dir.cwd().createDirPath(gui_io.io(), "tmp") catch {};
    std.Io.Dir.cwd().deleteFile(gui_io.io(), log_path) catch {};
    var g = try Gui.init(alloc, .{
        .app_args = &.{ "--log", log_path },
        .config_dir = "test/gui/fixtures/config_titlebar_unified",
    });
    defer g.deinit();
    g.activateApp();

    // Lines start with blanks so the cursor's cell holds no glyph; 'L' puts
    // the cursor on the window's bottom row, and scrolloff=0 keeps it there
    // while the window scrolls up.
    try g.exec(
        "luaeval('(function() local lines = {} " ++
            "for i = 1, 400 do lines[i] = \"  line \" .. i end " ++
            "vim.api.nvim_buf_set_lines(0, 0, -1, true, lines) " ++
            "vim.o.laststatus = 0 vim.o.ruler = false vim.o.scrolloff = 0 " ++
            "vim.api.nvim_set_hl(0, \"Cursor\", {fg=\"#ff00ff\", bg=\"#ff00ff\"}) " ++
            "vim.o.guicursor = \"a:block-Cursor\" " ++
            "vim.cmd(\"normal! 200Gzt\") vim.cmd(\"normal! L0\") " ++
            "return 1 end)()')",
    );
    gui_io.sleepNs(600 * std.time.ns_per_ms);

    const winline = try g.evalInt("luaeval('vim.fn.winline()')");
    const winheight = try g.evalInt("luaeval('vim.fn.winheight(0)')");
    if (winline != winheight) return error.CursorNotOnBottomRow;

    const wins = driver.snapshotWindows(g.app_pid);
    var main_win: ?platform.MainWindow = null;
    for (wins.slice()) |w| {
        if (w.bounds.w >= 150 and w.bounds.h >= 150) {
            main_win = w;
            break;
        }
    }
    const window = main_win orelse return error.MainWindowNotFound;

    var base = try capture.captureWindow(alloc, window.number);
    defer base.deinit(alloc);
    const rest = cursorSpan(base) orelse return error.CursorNotFoundAtRest;
    std.debug.print("[gui] cursor at rest: rows {d}..{d}, {d} px\n", .{ rest.top, rest.bottom, rest.pixels });
    if (rest.bottom - rest.top < 8) return error.CursorNotFoundAtRest;

    const topline_before = try g.evalInt("luaeval('vim.fn.line(\"w0\")')");

    // A slow scroll up, sampled while the fingers are down and through the
    // settle after they lift.
    var counts: Counts = .{};
    if (!platform.scrollBegin(g.app_pid, window)) return error.ScrollRefused;
    var k: u32 = 0;
    while (k < 30) : (k += 1) {
        platform.scrollStep(3);
        gui_io.sleepNs(16 * std.time.ns_per_ms);
        sample(alloc, window, rest, &counts);
    }
    platform.scrollEnd();
    while (k < 120) : (k += 1) {
        sample(alloc, window, rest, &counts);
        gui_io.sleepNs(8 * std.time.ns_per_ms);
    }

    const topline_after = try g.evalInt("luaeval('vim.fn.line(\"w0\")')");
    std.debug.print(
        "[gui] topline {d} -> {d}; captures {d}: cursor off the bottom edge {d}, cut inside the band {d}, missing {d}\n",
        .{ topline_before, topline_after, counts.shots, counts.moved, counts.cut_inside, counts.vanished },
    );

    if (counts.shots < 40) return error.TooFewCaptures;
    if (topline_after >= topline_before) return error.DidNotScroll;
    // Liveness: no capture saw the cursor's row displaced, so none of them
    // looked at a frame drawn with an offset.
    if (counts.moved == 0) return error.CaptureNotLive;
    if (counts.vanished > 0) return error.CursorVanished;
    if (counts.cut_inside > 0) return error.CursorCutInsideBand;
}
