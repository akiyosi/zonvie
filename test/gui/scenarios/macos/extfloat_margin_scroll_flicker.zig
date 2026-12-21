// extfloat_margin_scroll_flicker — an external window's margin rows must
// hold still during a trackpad pixel-scroll.
//
// Reported symptom: with a winbar (marginTop = 1) in an external float,
// the margin row flickers while smooth-scrolling with the trackpad. The
// main window does not.
//
// Measured by sampling the float WHILE the gesture is open and finding
// the topmost row that differs from the first in-gesture frame. Content
// rows scroll and must differ; anything at or above the margin boundary
// is the bug. Two details are load-bearing:
//
//   - The gesture has to stay OPEN across the captures. Posting complete
//     began/changed/ended gestures and sampling between them only ever
//     sees settled frames, and reports no flicker at all.
//   - The margin band is derived from the app's own vpH / marginTop and
//     the capture height, not hardcoded. The float's title bar is 64px of
//     the capture on this machine; measuring "the top rows" measures the
//     title bar, which is static, and again reports no flicker.
//
// A body-band control runs alongside: if the scrolling content does NOT
// differ between frames, the capture is not observing live frames and the
// margin result means nothing, so the scenario fails instead of passing.
//
// macOS-only: the external-window smooth-scroll path is macOS frontend.

const std = @import("std");
const driver = @import("../../driver.zig");
const platform = driver.platform;
const capture = driver.capture;
const Gui = driver.Gui;
const app_log = @import("../../app_log.zig");
const gui_io = @import("../../gui_io.zig");
const margin_scroll = @import("margin_scroll.zig");

const log_path = "tmp/gui_margin_flicker.log";
const scroll_marker = "[ExternalGridView] scroll offset:";
const draw_marker = "[ext_draw_debug]";
/// The app reports a margin row that USED to carry geometry and then
/// failed to resolve. That row is not emitted, and this surface clears
/// every frame, so it shows the clear colour — it vanishes. A row that is
/// always empty is excluded app-side, so this cannot fire on a border row
/// that is painted by the clear by design.
const lost_marker = "[ext_margin_row_lost]";

// Deliberately NOT asserted on: whether a margin row resolves to vertices
// at all.
// The core legitimately submits a margin row with zero vertices (see the
// `count > 0` guard in writeSurfaceRow) — such a row is painted by the
// background clear, not by geometry, so "no vertices" is its normal state
// and says nothing about whether it is visible.

const grid_rows = 20;
const grid_cols = 60;
const scroll_steps = 400;
/// Frames sampled across repeated nudge-and-release settles.
const settle_cycles = 240;
/// Negative dy is the direction the report describes. Two steps is a
/// deliberately small nudge: the whole point is to release BELOW Neovim's
/// scroll unit so no grid_scroll is emitted and the offset merely eases
/// back, which is the path the margin row is disturbed on.
/// A single tiny delta. The app books a whole wheel event's worth of
/// compensation from any scroll input, so anything larger pushes Neovim
/// over its scroll threshold and the run leaves the settle path.
const step_px: f64 = -2;
const nudge_steps: u32 = 1;

/// How many independent frames must show a margin row moving before it is
/// called a flicker. One is not enough: a capture taken mid-present can
/// tear, and a torn frame differs in rows nothing actually drew.
const margin_hit_threshold: usize = 3;

/// The capture's px per point of `win`.
fn captureScale(img: capture.Image, win: platform.MainWindow) f64 {
    return @as(f64, @floatFromInt(img.w)) / win.bounds.w;
}

/// The margin bands of the float, asked of the app log on each capture.
const BandSource = struct {
    alloc: std.mem.Allocator,
    capture_h: usize,
    scale: f64,
    since_ms: f64,

    pub fn bands(r: @This()) ?margin_scroll.Bands {
        return marginBand(r.alloc, r.capture_h, r.scale, r.since_ms) catch null;
    }
};

/// Rows of the capture the margin occupies, derived from what the app
/// reports rather than assumed: the margin is `marginTop` cells from the
/// grid's top edge. `scale` is the capture's px per point.
fn marginBand(alloc: std.mem.Allocator, capture_h: usize, scale: f64, since_ms: f64) !margin_scroll.Bands {
    const line = (try app_log.lastLineSince(alloc, log_path, scroll_marker, since_ms)) orelse
        return error.NoScrollOffsetLogged;
    defer alloc.free(line);
    const vp_h = app_log.field(line, "vpH") orelse return error.ScrollOffsetUnparsable;
    const cell_ndc = app_log.field(line, "cellNDC") orelse return error.ScrollOffsetUnparsable;
    const margin_top = app_log.field(line, "marginTop") orelse return error.ScrollOffsetUnparsable;
    const margin_bottom = app_log.field(line, "marginBottom") orelse return error.ScrollOffsetUnparsable;
    if (margin_top < 1 or margin_bottom < 1) return error.NoMarginRow;
    // cellNDC = cellH * 2 / vpH
    const cell_h = cell_ndc * vp_h / 2.0;
    if (cell_h <= 0 or vp_h <= 0) return error.ScrollOffsetUnparsable;

    // The capture covers the whole window, the Metal view only its content
    // area, and the grid is snapped to whole rows inside that. Deriving the
    // title-bar height by subtracting vpH assumes the grid is bottom-aligned
    // — it is not, and a window whose height is not a whole number of cells
    // then reports a margin band a full strip too low.
    const dline = (try app_log.lastLineSince(alloc, log_path, draw_marker, since_ms)) orelse
        return error.NoDrawDebugLogged;
    defer alloc.free(dline);
    const drawable_h = app_log.field(dline, "drawableH") orelse return error.DrawDebugUnparsable;
    const vp_origin_y = app_log.field(dline, "vpOriginY") orelse return error.DrawDebugUnparsable;
    // A normal external window's view is its editor card, which stops
    // island_margin_pt above the window's bottom edge (src/core/frontend_rules.zig
    // cardLayoutPx). vpOriginY is in points.
    const island_margin_pt: f64 = 6;
    const chrome = @as(f64, @floatFromInt(capture_h)) - island_margin_pt * scale - drawable_h;
    if (chrome < 0) return error.CaptureSmallerThanDrawable;
    const grid_top = chrome + vp_origin_y * scale;
    // Round, don't truncate, as the main twins do: cell_h carries float fuzz,
    // and truncation pulls a boundary one pixel into the content side.
    return .{
        .top_start = @intFromFloat(@round(grid_top)),
        .top_end = @intFromFloat(@round(grid_top + margin_top * cell_h)),
        .bot_start = @intFromFloat(@round(grid_top + vp_h - margin_bottom * cell_h)),
        .bot_end = @intFromFloat(@round(grid_top + vp_h)),
    };
}

pub fn run(alloc: std.mem.Allocator) !void {
    if (!platform.accessibilityTrusted()) {
        std.debug.print(
            "[gui] skipped: not trusted for Accessibility, so the float cannot be placed. " ++
                "Grant this binary under System Settings > Privacy & Security > Accessibility.\n",
            .{},
        );
        return error.SkipZigTest;
    }

    std.Io.Dir.cwd().createDirPath(gui_io.io(), "tmp") catch {};
    std.Io.Dir.cwd().deleteFile(gui_io.io(), log_path) catch {};

    // The reported window runs an animated custom shader (the field log has
    // "Loaded 1/1 custom shaders ... anyNeedsAnimation=true"). That matters
    // structurally, not just cosmetically: when a custom shader is
    // configured it REPLACES the back-buffer blit to the drawable, so the
    // path that puts pixels on screen is a different one entirely.
    var g = try Gui.init(alloc, .{
        .app_args = &.{ "--log", log_path },
        .config_dir = "test/gui/fixtures/config_static_shader",
    });
    defer g.deinit();
    g.activateApp();

    const before_snap = driver.snapshotWindows(g.app_pid);
    const before = before_snap.slice();

    // External float with a winbar (marginTop = 1) and enough lines to
    // scroll through without hitting the buffer end mid-gesture.
    try g.exec(
        "luaeval('(function() local b = vim.api.nvim_create_buf(false, true) " ++
            "local lines = {} for i = 1, 400 do lines[i] = string.rep(\"line \" .. i .. \" \", 6) end " ++
            "vim.api.nvim_buf_set_lines(b, 0, -1, true, lines) " ++
            "_G.e2e_float = vim.api.nvim_open_win(b, true, " ++
            "{external=true, width=" ++ std.fmt.comptimePrint("{d}", .{grid_cols}) ++
            ", height=" ++ std.fmt.comptimePrint("{d}", .{grid_rows}) ++ ", border=\"single\", " ++
            // A footer bakes text into the BOTTOM border row (nvim 0.10+),
            // giving the bottom margin row glyphs the way the winbar gives
            // the top one — a corruption there moves many more pixels than
            // a bare border line would.
            "footer=\"FOOTERBAR\", footer_pos=\"left\"}) " ++
            "vim.api.nvim_set_option_value(\"winbar\", \"WINBAR\", {win=_G.e2e_float}) " ++
            "vim.api.nvim_win_set_cursor(_G.e2e_float, {40, 0}) " ++
            "return 1 end)()')",
    );
    const opened = try driver.waitNewWindow(g.app_pid, before, 150);
    if (!platform.moveWindowBySize(g.app_pid, opened.bounds.w, opened.bounds.h, 60, 60)) {
        return error.MoveFailed;
    }
    gui_io.sleepNs(600 * std.time.ns_per_ms);
    // Leave the window at a height that is NOT a whole number of cells, the
    // way a user drag-resize does. The grid snaps to whole rows, so the
    // remainder is a strip the grid never covers — a structure the main
    // window does not have, since its grid fills its view.
    const parked = try driver.waitNewWindow(g.app_pid, before, 150);
    if (!platform.setWindowSizeBySize(
        g.app_pid,
        parked.bounds.w,
        parked.bounds.h,
        parked.bounds.w,
        parked.bounds.h + 15,
    )) return error.ResizeFailed;
    gui_io.sleepNs(700 * std.time.ns_per_ms);
    const float_win = try driver.waitNewWindow(g.app_pid, before, 150);

    const t0 = try app_log.nowMs(alloc, log_path);

    // Drive INTO the top edge and hold there. Scrolling in the middle of a
    // buffer always has content to move and rows to retain; at the edge
    // there is nothing above line 1, so the band the offset opens cannot be
    // covered by a retained row and only the edge-row background stretch
    // fills it. The margin rows sit right against that band. The harness
    // previously started at line 200 of 400 and never reached this state at
    // all — the one condition the report names ("scroll up to the limit and
    // hold at maximum shift") was the one it could not produce.
    // Reference taken at REST, before the gesture opens — not from the
    // first in-gesture frame. Margin rows do not scroll, so their pixels at
    // rest are the truth to compare against for the whole glide. Using an
    // in-gesture frame makes the check differential, and a differential
    // check cannot see a row that is wrong for the ENTIRE gesture: the
    // reference would capture the broken state and every later frame would
    // match it. Holding at the edge under maximum shift produces exactly
    // that sustained shape.
    var base = try capture.captureWindow(alloc, float_win.number);
    defer base.deinit(alloc);

    // The reported operation: pixel-scroll by LESS than one Neovim scroll
    // unit, then lift. No grid_scroll is emitted for a sub-row shift, so
    // nothing scrolls in the buffer — the sub-cell offset simply eases back
    // to zero, and it is that settle animation the margin row is disturbed
    // during. Momentum deltas large enough to accumulate whole rows take a
    // different path entirely, which is all this harness used to exercise.
    const topline_before = try g.evalInt("luaeval('vim.api.nvim_win_call(_G.e2e_float, function() return vim.fn.line(\"w0\") end)')");

    // Sample the settle. It is short, so sample hard and repeat the whole
    // nudge-and-release cycle to cover many of them.
    var bands: ?margin_scroll.Bands = null;
    const down = try margin_scroll.sampleSettle(
        alloc,
        g.app_pid,
        float_win,
        base,
        step_px,
        nudge_steps,
        settle_cycles,
        &bands,
        BandSource{ .alloc = alloc, .capture_h = base.h, .scale = captureScale(base, float_win), .since_ms = t0 },
    );

    if (down.shots < 10) return error.TooFewCaptures;
    const band = bands orelse margin_scroll.Bands{ .top_start = 0, .top_end = 0, .bot_start = 0, .bot_end = 0 };
    std.debug.print(
        "[gui] margin bands {d}..{d} and {d}..{d}; changed: top={d} bottom={d} of {d}; body {d}/{d}\n",
        .{ band.top_start, band.top_end, band.bot_start, band.bot_end, down.top, down.bottom, down.shots, down.body, down.shots },
    );
    if (bands == null) return error.NoScrollOffsetLogged;
    if (down.shots < 20) return error.TooFewCaptures;
    // Liveness control, ENFORCED (the header's promise): if the scrolling
    // content never differed from the rest reference, the captures were not
    // observing live frames and every band result above is vacuous.
    if (down.body == 0) {
        std.debug.print("[gui] scrolling content never changed — captures were not live\n", .{});
        return error.CaptureNotLive;
    }

    // Note on what "below Neovim's scroll unit" means here: the frontend
    // books a whole 'mousescroll' unit from any gesture and then works the
    // sub-cell offset down, so Neovim always scrolls — even a synthetic 2px
    // nudge moves it three lines. The reported condition is therefore about
    // releasing while that booked shift is still UNCONSUMED, leaving the
    // settle animation to play out the remainder. That is what a short
    // nudge-and-release produces.
    const topline_after = try g.evalInt("luaeval('vim.api.nvim_win_call(_G.e2e_float, function() return vim.fn.line(\"w0\") end)')");
    std.debug.print("[gui] Neovim topline before={d} after={d}\n", .{ topline_before, topline_after });

    // Second phase: a real scroll, large enough that Neovim moves whole
    // rows. The band the offset opens must be filled with the content that
    // left — that is what the retained rows are for. If it is blank, rows
    // that should have slid into view have gone missing, which is the
    // regression a naive "drop the retained rows" fix produces. Asserted
    // because fixing the margin overdraw without this check silently trades
    // one artefact for a worse one.
    // The margin band is two cells (border + winbar).
    const cell = (band.top_end - band.top_start) / 2;
    {
        const phase2_t0 = try app_log.nowMs(alloc, log_path);
        // The two content rows just inside the top margin: the band opens
        // here, and retained rows are what fill it.
        const probe = margin_scroll.hardScrollBlankBand(alloc, g.app_pid, float_win, -12, band.top_end, band.top_end + cell * 2);
        std.debug.print("[gui] frames with a blank scroll band: {d}/{d}\n", .{ probe.blank, probe.shots });
        if (probe.shots < 10) return error.TooFewCaptures;
        if (probe.blank > 0) {
            std.debug.print(
                "[gui] the band opened by the scroll was empty — content that should have slid into " ++
                    "view is missing\n",
                .{},
            );
            return error.ScrollBandBlank;
        }

        // Log-side band coverage across the whole hard scroll. The pixel
        // probe above is structurally blunt here: the offset is consumed at
        // ~a cell per frame so the band outlives the last commit by only a
        // few frames, captures are slower than that, and the band region
        // includes the float's border column, so a stretched band is not
        // pixel-uniform anyway. Verified by intervention: an unconditional
        // clearPublished() in updateScrollShaderOffset left the pixel probe
        // at 0/28. The app's own per-frame report is the observation point
        // instead.
        //
        // Only frames whose offset is SHRINKING count. While the offset is
        // being consumed, the band holds rows that already left the grid,
        // and fewer retained rows than the band is exactly the state a wrong
        // expiry rule produces once commits stop republishing them. A frame
        // where the offset just GREW is the wheel's lookahead booking — the
        // content has not moved yet, no row has left, and the edge stretch
        // legitimately covers the band until the grid_scroll lands — so
        // counting those would fail correct code.
        const cov = try margin_scroll.shrinkCoverageSince(alloc, log_path, scroll_marker, phase2_t0);
        std.debug.print(
            "[gui] shrinking-offset frames with an uncovered scroll band: {d}/{d}\n",
            .{ cov.uncovered, cov.frames },
        );
        if (cov.frames < 3) return error.TooFewSettleFrames;
        if (cov.uncovered >= margin_hit_threshold) {
            std.debug.print(
                "[gui] retained rows expired while the offset still held their band open — the band " ++
                    "shows the edge stretch instead of the content that left\n",
                .{},
            );
            return error.ScrollBandUncovered;
        }
    }

    // Fourth phase: the same gestures UPWARD. Rows then leave through the
    // BOTTOM edge, retained rows target the bottom margin row, and the band
    // the offset opens presses against it — the side the downward phases
    // never exercise. The whole-row capture bug corrupted this edge the
    // same way (a "│" over the bottom border corner), so both margins are
    // asserted against the same rest reference. The buffer sits ~100 lines
    // deep after the downward phases, so there is room to scroll back up
    // without hitting line 1 mid-gesture.
    {
        gui_io.sleepNs(500 * std.time.ns_per_ms);
        const up = try margin_scroll.sampleSettle(alloc, g.app_pid, float_win, base, -step_px, nudge_steps, settle_cycles, &bands, margin_scroll.known_bands);
        std.debug.print(
            "[gui] up-glide margin bands changed: top={d} bottom={d} of {d}; body {d}/{d}\n",
            .{ up.top, up.bottom, up.shots, up.body, up.shots },
        );
        if (up.shots < 20) return error.TooFewCaptures;
        if (up.body == 0) {
            std.debug.print("[gui] scrolling content never changed during the upward glide — captures were not live\n", .{});
            return error.CaptureNotLive;
        }
        if (up.top > 0 or up.bottom > 0) {
            std.debug.print(
                "[gui] a margin row changed during the upward glide — margin rows do not scroll and must hold still\n",
                .{},
            );
            return error.MarginRowChanged;
        }

        // Hard upward scroll and release: the band opens against the BOTTOM
        // margin. The two content rows just above it are where the retained
        // rows land, and the same shrink-gated coverage rule applies.
        const up_t0 = try app_log.nowMs(alloc, log_path);
        const up_blank_start = if (cell > 0 and band.bot_start > cell * 2) band.bot_start - cell * 2 else band.bot_start;
        const probe = margin_scroll.hardScrollBlankBand(alloc, g.app_pid, float_win, 12, up_blank_start, band.bot_start);
        std.debug.print("[gui] up frames with a blank scroll band: {d}/{d}\n", .{ probe.blank, probe.shots });
        if (probe.shots < 10) return error.TooFewCaptures;
        if (probe.blank > 0) return error.ScrollBandBlank;

        const cov = try margin_scroll.shrinkCoverageSince(alloc, log_path, scroll_marker, up_t0);
        std.debug.print(
            "[gui] up shrinking-offset frames with an uncovered scroll band: {d}/{d}\n",
            .{ cov.uncovered, cov.frames },
        );
        if (cov.frames < 3) return error.TooFewSettleFrames;
        if (cov.uncovered >= margin_hit_threshold) return error.ScrollBandUncovered;
    }

    if (down.top > 0 or down.bottom > 0) {
        std.debug.print(
            "[gui] a margin row changed during the glide — margin rows do not scroll and must hold still\n",
            .{},
        );
        return error.MarginRowChanged;
    }

    {
        const n = try app_log.countLinesSince(alloc, log_path, lost_marker, t0);
        std.debug.print("[gui] frames where a populated margin row was lost: {d}\n", .{n});
        if (n > 0) {
            std.debug.print(
                "[gui] a margin row that normally carries geometry was not emitted — with a clearing " ++
                    "surface that row shows the clear colour, i.e. it vanishes\n",
                .{},
            );
            return error.MarginRowLost;
        }
    }

    {
        const n = try app_log.countLinesSince(alloc, log_path, "[ext_shader_size_mismatch]", t0);
        std.debug.print("[gui] shader passes with mismatched input/output size: {d}\n", .{n});
        if (n > 0) {
            std.debug.print(
                "[gui] the custom shader pass rescales the surface — a full-screen quad maps input to " ++
                    "output 1:1, so differing sizes shift every row off its true position\n",
                .{},
            );
            return error.ShaderPassRescales;
        }
    }
}
