// runner.zig — entrypoint for `zig build gui-test` (macOS, Windows and Linux hosts).
//
// Launches the REAL zonvie app: windows will appear on the current
// desktop while tests run. Skips cleanly when the app build or nvim is
// missing, unless ZONVIE_GUI_REQUIRE is set (the Windows CI job).

const std = @import("std");
const builtin = @import("builtin");
const driver = @import("driver.zig");
const gui_io = @import("gui_io.zig");
const testing = std.testing;

/// CI sets ZONVIE_GUI_REQUIRE so a runner without nvim or the app fails
/// instead of passing with nothing tested.
fn missingPrereq() error{ SkipZigTest, GuiPrereqMissing } {
    if (std.process.Environ.getAlloc(testing.environ, testing.allocator, "ZONVIE_GUI_REQUIRE")) |required| {
        testing.allocator.free(required);
        std.debug.print("[gui] ZONVIE_GUI_REQUIRE is set: failing\n", .{});
        return error.GuiPrereqMissing;
    } else |_| {}
    std.debug.print("[gui] skipped\n", .{});
    return error.SkipZigTest;
}

fn requirePrereqs() !void {
    const nvim = driver.resolveNvim(testing.allocator) catch |e| switch (e) {
        error.NvimNotFound => {
            std.debug.print("[gui] nvim not found (set ZONVIE_TEST_NVIM)\n", .{});
            return missingPrereq();
        },
        else => return e,
    };
    testing.allocator.free(nvim);
    const app = driver.resolveApp(testing.allocator) catch |e| switch (e) {
        error.AppNotFound => {
            std.debug.print(
                "[gui] zonvie app not built at {s} (set ZONVIE_TEST_APP or build it first)\n",
                .{driver.default_app_rel_path},
            );
            return missingPrereq();
        },
        else => return e,
    };
    testing.allocator.free(app);
    if (builtin.os.tag == .linux and !driver.platform.available()) {
        std.debug.print("[gui] no compositor IPC to observe windows (Hyprland or sway)\n", .{});
        return missingPrereq();
    }
}

// Scenarios are grouped by platform applicability (Linux observes windows
// through Hyprland's or sway's IPC: linux_window.zig):
//   common/  — run on every host (behavior-level, driven via nvim RPC)
//   macos/   — macOS-only behavior
//   windows/ — Windows-only behavior
// Platform-specific tests gate the @import behind a comptime check (see
// gated) so the host that cannot run them never analyzes their
// platform-only code.

const is_macos = builtin.os.tag == .macos;
const is_windows = builtin.os.tag == .windows;
const can_capture = driver.capture.supported;
const is_linux = builtin.os.tag == .linux;

/// The Linux renderer repaints the bands a frame changed, but scrolls by
/// drawing whole: no row-scroll blit, scroll fast path or per-row gating, so
/// the scenarios that assert those paths ran have nothing to observe there.
const redraws_partially = !is_linux;
/// The cmdline is an xdg_popup on Linux, which a listing of toplevels does
/// not count as a window, and a tiling compositor sizes the window, not
/// :set columns/lines.
const places_own_windows = !is_linux;
/// The Linux GUI driver has no fontInstalled, which the per-grid font
/// workflow asks before it picks a second family. The frontend itself draws
/// per-grid fonts, and the scenario that needs no second family runs there.
const picks_installed_fonts = !is_linux;

/// The build runner holds a test's stderr until the test process ends, so a
/// scenario that hangs until the CI step timeout leaves no trace of which one
/// it was. The watchdog names it and ends the process instead.
const watchdog_limit_s = 300;
var watchdog_gen = std.atomic.Value(u64).init(0);

fn watchdog(gen: u64, name: []const u8) void {
    var waited_s: u32 = 0;
    while (waited_s < watchdog_limit_s) : (waited_s += 1) {
        gui_io.sleepNs(std.time.ns_per_s);
        if (watchdog_gen.load(.monotonic) != gen) return;
    }
    std.debug.print("[gui] watchdog: {s} still running after {d}s; aborting\n", .{ name, watchdog_limit_s });
    std.process.exit(1);
}

/// Each scenario's start and end, rewritten to a file after every line. CI
/// uploads tmp/, so a run cut off by the step timeout still shows how far it
/// got and whether the last scenario ever returned.
const progress_path = "tmp/gui_progress.txt";
var progress_buf: [16 * 1024]u8 = undefined;
var progress_len: usize = 0;
var progress_timer: ?gui_io.Timer = null;

fn progress(comptime fmt: []const u8, args: anytype) void {
    const t = progress_timer orelse gui_io.Timer.start();
    progress_timer = t;
    const secs = @as(f64, @floatFromInt(t.read())) / std.time.ns_per_s;
    const line = std.fmt.bufPrint(progress_buf[progress_len..], "{d:8.1}s " ++ fmt ++ "\n", .{secs} ++ args) catch return;
    progress_len += line.len;
    std.Io.Dir.cwd().createDirPath(gui_io.io(), "tmp") catch {};
    std.Io.Dir.cwd().writeFile(gui_io.io(), .{ .sub_path = progress_path, .data = progress_buf[0..progress_len] }) catch {};
}

/// Run scenario `M` when the comptime gate `ok` holds, else skip. `M.run` is
/// referenced only in the taken branch, so a host that fails the gate never
/// analyzes it.
fn gated(comptime ok: bool, comptime M: type) !void {
    if (ok) {
        try requirePrereqs();
        const gen = watchdog_gen.fetchAdd(1, .monotonic) + 1;
        defer _ = watchdog_gen.fetchAdd(1, .monotonic);
        if (std.Thread.spawn(.{}, watchdog, .{ gen, @typeName(M) })) |t| t.detach() else |_| {}
        progress("start {s}", .{@typeName(M)});
        driver.forgetLastCapture();
        M.run(testing.allocator) catch |e| {
            progress("end   {s}: {t}", .{ @typeName(M), e });
            // A scenario that skips itself did not fail.
            if (e != error.SkipZigTest) driver.dumpLastCapture(@typeName(M));
            return e;
        };
        progress("end   {s}: ok", .{@typeName(M)});
    } else {
        return error.SkipZigTest;
    }
}

// The Linux capture module's own image codec test.
test {
    if (is_linux) _ = driver.capture;
}

test "gui:cmdline_window" {
    try gated(true and places_own_windows, @import("scenarios/common/cmdline_window.zig"));
}

test "gui:external_window" {
    try gated(true, @import("scenarios/common/external_window.zig"));
}

test "gui:render_trace" {
    try gated(true, @import("scenarios/common/render_trace.zig"));
}

test "gui:set_columns_lines" {
    try gated(true and places_own_windows, @import("scenarios/common/set_columns_lines.zig"));
}

test "gui:window_frame_stability" {
    // macOS only: the Windows frontend does not persist the main window
    // frame across launches, so the launch-to-launch shrink cannot occur there.
    try gated(is_macos, @import("scenarios/macos/window_frame_stability.zig"));
}

test "gui:mini_message_position" {
    // macOS only: exercises the macOS frontend's mini-popup anchoring
    // (updateMiniPositions); the Windows frontend has its own message UI.
    try gated(is_macos, @import("scenarios/macos/mini_message_position.zig"));
}

test "gui:mini_message_bulk" {
    // macOS only: exercises the macOS frontend's mini line bound
    // (clampMiniContent / miniWindowSize).
    try gated(is_macos, @import("scenarios/macos/mini_message_bulk.zig"));
}

test "gui:extfloat_margin_scroll_flicker" {
    // macOS only: the external-window smooth-scroll path is macOS frontend.
    try gated(is_macos, @import("scenarios/macos/extfloat_margin_scroll_flicker.zig"));
}

test "gui:main_margin_scroll_flicker" {
    // macOS only: drives the macOS frontend's main-window smooth-scroll path.
    try gated(is_macos, @import("scenarios/macos/main_margin_scroll_flicker.zig"));
}

test "gui:main_cursor_scroll_clip" {
    // macOS only: the cursor overlay pass and the grid insets are the macOS
    // frontend's.
    try gated(is_macos, @import("scenarios/macos/main_cursor_scroll_clip.zig"));
}

test "gui:float_stack_scroll_continuity" {
    // macOS only: it drives real trackpad pixel gestures, which Windows has
    // no equivalent for (its wheel synthesis is notch-only, so there is no
    // sub-cell ease to be discontinuous within).
    try gated(is_macos, @import("scenarios/macos/float_stack_scroll_continuity.zig"));
}

test "gui:main_float_margin_scroll_flicker" {
    // macOS only: a bordered float composited into the main window is the
    // one configuration with a real BOTTOM margin row there.
    try gated(is_macos, @import("scenarios/macos/main_float_margin_scroll_flicker.zig"));
}

test "gui:extwin_keyboard_scroll_eases" {
    // macOS only: the external-window smooth-scroll path is macOS frontend.
    try gated(is_macos, @import("scenarios/macos/extwin_keyboard_scroll_eases.zig"));
}

test "gui:extwin_trackpad_cursor_shader_tracks" {
    // macOS only: the shader cursor plumbing is macOS frontend.
    try gated(is_macos, @import("scenarios/macos/extwin_trackpad_cursor_shader_tracks.zig"));
}

test "gui:extwin_scroll_cursor_shader_stays" {
    // macOS only: the shader cursor plumbing is macOS frontend.
    try gated(is_macos, @import("scenarios/macos/extwin_scroll_cursor_shader_stays.zig"));
}

test "gui:extfloat_move_cursor_shader" {
    // macOS only: the shader cursor plumbing lives in the macOS frontend.
    try gated(is_macos, @import("scenarios/macos/extfloat_move_cursor_shader.zig"));
}

test "gui:extfloat_resize_shader_stall" {
    // macOS only: the animated-shader draw loop and the external-float
    // window plumbing this exercises live in the macOS frontend.
    try gated(is_macos, @import("scenarios/macos/extfloat_resize_shader_stall.zig"));
}

test "gui:extfloat_message_position" {
    // macOS only: exercises the macOS frontend's ext-float anchoring
    // (getExtFloatTargetFrame); the Windows frontend has its own message UI.
    try gated(is_macos, @import("scenarios/macos/extfloat_message_position.zig"));
}

test "gui:wheel_scroll" {
    // Windows synthesizes WM_MOUSEWHEEL into the real frontend wheel handler,
    // Linux a virtual pointer's wheel notch. No macOS equivalent in this
    // driver.
    try gated(is_windows or is_linux, @import("scenarios/windows/wheel_scroll.zig"));
}

// Visual scenarios run wherever the screenshot layer is implemented.

test "gui:visual_baseline" {
    try gated(can_capture, @import("scenarios/visual/baseline.zig"));
}

test "gui:visual_agent_status" {
    try gated(can_capture, @import("scenarios/visual/agent_status.zig"));
}

// macOS only: the sidebar cards are drawn by the macOS frontend, and the
// scenario posts clicks through the macOS window layer.
test "gui:visual_sidebar_cards" {
    try gated(is_macos and can_capture, @import("scenarios/visual/sidebar_cards.zig"));
}

test "gui:visual_split" {
    try gated(can_capture, @import("scenarios/visual/split.zig"));
}

test "gui:visual_partial_matches_full" {
    try gated(can_capture, @import("scenarios/visual/partial_matches_full.zig"));
}

test "gui:visual_partial_matches_full_scroll" {
    try gated(can_capture and redraws_partially, @import("scenarios/visual/partial_matches_full_scroll.zig"));
}

test "gui:visual_partial_matches_full_float_move" {
    try gated(can_capture, @import("scenarios/visual/partial_matches_full_float_move.zig"));
}

test "gui:visual_partial_matches_full_winblend" {
    try gated(can_capture and redraws_partially, @import("scenarios/visual/partial_matches_full_winblend.zig"));
}

test "gui:visual_partial_matches_full_winblend_blur" {
    try gated(can_capture and redraws_partially, @import("scenarios/visual/partial_matches_full_winblend_blur.zig"));
}

test "gui:ext_popupmenu_pumblend" {
    try gated(is_macos and can_capture, @import("scenarios/macos/ext_popupmenu_pumblend.zig"));
}

test "gui:visual_winblend_scroll_matches_full" {
    try gated(can_capture and redraws_partially, @import("scenarios/visual/winblend_scroll_matches_full.zig"));
}

test "gui:visual_winblend_scroll_matches_full_blur" {
    try gated(can_capture and redraws_partially, @import("scenarios/visual/winblend_scroll_matches_full_blur.zig"));
}

test "gui:visual_split_divider_survives_layer_redraw" {
    try gated(can_capture, @import("scenarios/visual/split_divider_survives_layer_redraw.zig"));
}

test "gui:visual_statusline_survives_layer_redraw" {
    try gated(can_capture and redraws_partially, @import("scenarios/visual/statusline_survives_layer_redraw.zig"));
}

test "gui:visual_float" {
    try gated(can_capture, @import("scenarios/visual/float.zig"));
}

test "gui:visual_main_float_cursor_moves" {
    try gated(can_capture, @import("scenarios/visual/main_float_cursor_moves.zig"));
}

test "gui:visual_emoji_cursor_width" {
    try gated(can_capture, @import("scenarios/visual/emoji_cursor_width.zig"));
}

test "gui:visual_emoji_cluster_cache" {
    try gated(can_capture, @import("scenarios/visual/emoji_cluster_cache.zig"));
}

test "gui:visual_float_border_continuity" {
    try gated(can_capture, @import("scenarios/visual/float_border_continuity.zig"));
}

test "gui:visual_pmenusel_bounds" {
    try gated(can_capture, @import("scenarios/visual/pmenusel_bounds.zig"));
}

test "gui:visual_vertical_cursor_width" {
    try gated(can_capture, @import("scenarios/visual/vertical_cursor_width.zig"));
}

test "gui:visual_cmdline_cursor_animation" {
    try gated(can_capture, @import("scenarios/visual/cmdline_cursor_animation.zig"));
}

test "gui:visual_continuous_j_scroll_matches_jump" {
    try gated(can_capture and redraws_partially, @import("scenarios/visual/continuous_j_scroll_matches_jump.zig"));
}

test "gui:visual_extwin_continuous_j_scroll_matches_jump" {
    try gated(can_capture and redraws_partially, @import("scenarios/visual/extwin_continuous_j_scroll_matches_jump.zig"));
}

test "gui:visual_incremental_scroll_matches_jump" {
    try gated(can_capture and redraws_partially, @import("scenarios/visual/incremental_scroll_matches_jump.zig"));
}

test "gui:visual_scroll_then_cursor_move" {
    try gated(can_capture, @import("scenarios/visual/scroll_then_cursor_move.zig"));
}

test "gui:visual_scrolled_layer_row_gating" {
    try gated(can_capture and redraws_partially, @import("scenarios/visual/scrolled_layer_row_gating.zig"));
}

test "gui:visual_float_over_scrolled_split" {
    try gated(can_capture and redraws_partially, @import("scenarios/visual/float_over_scrolled_split.zig"));
}

test "gui:visual_extfloat_over_scrolled_anchor" {
    try gated(can_capture, @import("scenarios/visual/extfloat_over_scrolled_anchor.zig"));
}

test "gui:visual_extfloat_opaque_partial" {
    if (comptime can_capture and redraws_partially) {
        try requirePrereqs();
        try @import("scenarios/visual/extfloat_over_scrolled_anchor.zig").runOpaque(testing.allocator);
    } else return error.SkipZigTest;
}

test "gui:visual_extfloat_over_born_external_anchor" {
    try gated(can_capture, @import("scenarios/visual/extfloat_over_born_external_anchor.zig"));
}

test "gui:visual_scrollbind_layers_blit_matches_jump" {
    try gated(can_capture and redraws_partially, @import("scenarios/visual/scrollbind_layers_blit_matches_jump.zig"));
}

test "gui:visual_per_grid_font_workflow" {
    try gated(picks_installed_fonts and can_capture, @import("scenarios/visual/per_grid_font_workflow.zig"));
}

test "gui:visual_proportional_font_support" {
    try gated(can_capture, @import("scenarios/visual/proportional_font_support.zig"));
}

test "gui:visual_shader_covers_all_grids" {
    try gated(can_capture, @import("scenarios/visual/shader_covers_all_grids.zig"));
}

test "gui:visual_shader_reads_cursor" {
    try gated(can_capture, @import("scenarios/visual/shader_reads_cursor.zig"));
}

test "gui:visual_ts_shader_samples" {
    try gated(can_capture, @import("scenarios/visual/ts_shader_samples.zig"));
}

test "gui:visual_shader_dynamic_switch" {
    try gated(can_capture, @import("scenarios/visual/shader_dynamic_switch.zig"));
}

test "gui:visual_shader_dynamic_failure" {
    try gated(can_capture, @import("scenarios/visual/shader_dynamic_failure.zig"));
}

test "gui:visual_shader_dynamic_hl_ranges" {
    try gated(can_capture, @import("scenarios/visual/shader_dynamic_hl_ranges.zig"));
}

test "gui:visual_shader_dynamic_init" {
    try gated(can_capture, @import("scenarios/visual/shader_dynamic_init.zig"));
}

test "gui:visual_shader_window_tint" {
    try gated(can_capture, @import("scenarios/visual/shader_window_tint.zig"));
}

test "gui:visual_shader_window_before_grid" {
    try gated(can_capture, @import("scenarios/visual/shader_window_before_grid.zig"));
}

test "gui:visual_shader_window_identity" {
    try gated(can_capture, @import("scenarios/visual/shader_window_identity.zig"));
}

test "gui:visual_shader_window_coords" {
    try gated(can_capture, @import("scenarios/visual/shader_window_coords.zig"));
}

test "gui:visual_shader_window_float_over" {
    try gated(can_capture, @import("scenarios/visual/shader_window_float_over.zig"));
}

test "gui:visual_shader_window_none" {
    try gated(can_capture, @import("scenarios/visual/shader_window_none.zig"));
}

test "gui:visual_shader_window_stack" {
    try gated(can_capture, @import("scenarios/visual/shader_window_stack.zig"));
}

test "gui:visual_shader_window_hl_cells" {
    try gated(can_capture, @import("scenarios/visual/shader_window_hl_cells.zig"));
}

test "gui:visual_shader_window_lifecycle" {
    try gated(can_capture, @import("scenarios/visual/shader_window_lifecycle.zig"));
}

test "gui:visual_shader_window_cursor_once" {
    try gated(can_capture, @import("scenarios/visual/shader_window_cursor_once.zig"));
}

test "gui:visual_shader_window_redefine" {
    try gated(can_capture, @import("scenarios/visual/shader_window_redefine.zig"));
}

test "gui:visual_shader_window_float_chain" {
    try gated(can_capture, @import("scenarios/visual/shader_window_float_chain.zig"));
}

test "gui:visual_shader_window_below_msg" {
    try gated(can_capture, @import("scenarios/visual/shader_window_below_msg.zig"));
}

test "gui:visual_shader_window_translucent" {
    try gated(can_capture, @import("scenarios/visual/shader_window_translucent.zig"));
}

test "gui:visual_shader_window_tab_switch" {
    try gated(can_capture, @import("scenarios/visual/shader_window_tab_switch.zig"));
}

test "gui:visual_shader_window_font_change" {
    try gated(can_capture, @import("scenarios/visual/shader_window_font_change.zig"));
}

test "gui:visual_shader_window_over_limit" {
    try gated(can_capture, @import("scenarios/visual/shader_window_over_limit.zig"));
}

test "gui:shader_window_device_loss" {
    try gated(is_windows and can_capture, @import("scenarios/windows/shader_window_device_loss.zig"));
}

test "gui:shader_window_extwin" {
    try gated(can_capture, @import("scenarios/macos/shader_window_extwin.zig"));
}

test "gui:visual_shader_window_extwin_animation" {
    try gated(can_capture, @import("scenarios/visual/shader_window_extwin_animation.zig"));
}

test "gui:visual_shader_window_partial_matches_full" {
    try gated(can_capture, @import("scenarios/visual/shader_window_partial_matches_full.zig"));
}

test "gui:shader_window_animation_stops" {
    // macOS only: counts the macOS renderer's draw(in:) log lines.
    try gated(is_macos and can_capture, @import("scenarios/macos/shader_window_animation_stops.zig"));
}

test "gui:shader_window_preserves_alpha" {
    // macOS and Linux: the frontends that compile a chain with and without
    // preserve_alpha.
    try gated((is_macos or is_linux) and can_capture, @import("scenarios/macos/shader_window_preserves_alpha.zig"));
}

test "gui:shader_dynamic_animation_stops" {
    // macOS only: counts the macOS renderer's draw(in:) log lines.
    try gated(is_macos, @import("scenarios/macos/shader_dynamic_animation_stops.zig"));
}

test "gui:shader_dynamic_decorated" {
    // macOS only: enumerates the app's windows to find the ext-cmdline.
    try gated(is_macos and can_capture, @import("scenarios/macos/shader_dynamic_decorated.zig"));
}

test "gui:shader_dynamic_extwin" {
    try gated((is_macos or is_linux) and can_capture, @import("scenarios/macos/shader_dynamic_extwin.zig"));
}

test "gui:shader_dynamic_inputs_without_flush" {
    try gated((is_macos or is_linux) and can_capture, @import("scenarios/macos/shader_dynamic_inputs_without_flush.zig"));
}

test "gui:visual_shader_dynamic_cell_text_idle" {
    try gated(can_capture, @import("scenarios/visual/shader_dynamic_cell_text_idle.zig"));
}

test "gui:visual_ts_shader_windows" {
    try gated(can_capture, @import("scenarios/visual/ts_shader_windows.zig"));
}

test "gui:cmdline_cursor_shader_rect" {
    // macOS only: the shader cursor plumbing and the window enumeration this
    // uses live in the macOS frontend and macos_window.zig.
    try gated(is_macos, @import("scenarios/macos/cmdline_cursor_shader_rect.zig"));
}

test "gui:extfloat_hosted_cursor_shader_rect" {
    // macOS only: the shader cursor plumbing and the window enumeration this
    // uses live in the macOS frontend and macos_window.zig.
    try gated(is_macos, @import("scenarios/macos/extfloat_hosted_cursor_shader_rect.zig"));
}

test "gui:extwin_shader_preserves_alpha" {
    // macOS only: the two-variant custom shader chain (decorated vs editor)
    // exists in the macOS frontend.
    try gated(is_macos, @import("scenarios/macos/extwin_shader_preserves_alpha.zig"));
}

test "gui:visual_decorated_surface_background_alpha" {
    // macOS only: enumerates the app's OS windows to find the ext-cmdline
    // one and screenshots the desktop composite under it.
    try gated(is_macos, @import("scenarios/visual/decorated_surface_background_alpha.zig"));
}

test "gui:extwin_float_trackpad_scroll" {
    // macOS only: ExternalGridView's scroll path and the window enumeration
    // this uses live in the macOS frontend and macos_window.zig.
    try gated(is_macos, @import("scenarios/macos/extwin_float_trackpad_scroll.zig"));
}

test "gui:mini_message_hosted_float_anchor" {
    // macOS only: the external window and its compositing are macOS frontend.
    try gated(is_macos, @import("scenarios/macos/mini_message_hosted_float_anchor.zig"));
}

test "gui:scrollbar_follows_own_surface" {
    // macOS only: ExternalGridView and the window enumeration are macOS
    // frontend code.
    try gated(is_macos, @import("scenarios/macos/scrollbar_follows_own_surface.zig"));
}

test "gui:hscrollbar_follows_leftcol" {
    // macOS only: SurfaceScrollbarController is macOS frontend code.
    try gated(is_macos, @import("scenarios/macos/hscrollbar_follows_leftcol.zig"));
}

test "gui:hscroll_keys_ease" {
    // macOS only: the sideways ease is drawn by the macOS frontend.
    try gated(is_macos, @import("scenarios/macos/hscroll_keys_ease.zig"));
}

test "gui:hscroll_split_islands_ease" {
    // macOS only: split islands and the sideways ease are macOS frontend code.
    try gated(is_macos, @import("scenarios/macos/hscroll_split_islands_ease.zig"));
}

test "gui:extwin_float_stack_scroll_continuity" {
    // macOS only: ExternalGridView hosts the layer and the trackpad gesture
    // is driven through macos_window.zig.
    try gated(is_macos, @import("scenarios/macos/extwin_float_stack_scroll_continuity.zig"));
}

test "gui:extwin_font_grid_click" {
    // macOS only: ExternalGridView's hit test is macOS frontend code.
    try gated(is_macos, @import("scenarios/macos/extwin_font_grid_click.zig"));
}

test "gui:mousemove_event" {
    // macOS only: the pointer is driven through macos_window.zig.
    try gated(is_macos, @import("scenarios/macos/mousemove_event.zig"));
}

test "gui:scrollbar_strip_owner" {
    // macOS only: the pointer is driven through macos_window.zig.
    try gated(is_macos, @import("scenarios/macos/scrollbar_strip_owner.zig"));
}

test "gui:extwin_hosted_float_phantom_hit" {
    // macOS only: the main window's hit test and ExternalGridView are macOS
    // frontend code.
    try gated(is_macos, @import("scenarios/macos/extwin_hosted_float_phantom_hit.zig"));
}

test "gui:extwin_cursor_move_reuses_rows" {
    try gated(true and redraws_partially, @import("scenarios/common/extwin_cursor_move_reuses_rows.zig"));
}

test "gui:extwin_hosted_layer_row_gating" {
    try gated(true and redraws_partially, @import("scenarios/common/extwin_hosted_layer_row_gating.zig"));
}

test "gui:extwin_blink_without_cursor_skips" {
    // macOS only: ExternalGridView is macOS frontend code.
    try gated(is_macos, @import("scenarios/macos/extwin_blink_without_cursor_skips.zig"));
}

test "gui:cmdline_does_not_stall_extwin" {
    // macOS only: the occlusion gate is macOS frontend code.
    try gated(is_macos, @import("scenarios/macos/cmdline_does_not_stall_extwin.zig"));
}

test "gui:visual_extwin_split_with_float_background" {
    try gated(can_capture, @import("scenarios/visual/extwin_split_with_float_background.zig"));
}

test "gui:visual_extwin_main_resize_matches_full" {
    try gated(is_linux and can_capture, @import("scenarios/visual/extwin_main_resize_matches_full.zig"));
}

test "gui:visual_extwin_glyphs_added_while_open" {
    try gated(can_capture, @import("scenarios/visual/extwin_glyphs_added_while_open.zig"));
}

test "gui:visual_per_grid_font_margin" {
    try gated(can_capture, @import("scenarios/visual/per_grid_font_margin.zig"));
}

test "gui:visual_hosted_float_scroll_band" {
    // macOS only: it drives a trackpad gesture and enumerates the app's
    // windows to capture the external one.
    try gated(is_macos and can_capture, @import("scenarios/visual/hosted_float_scroll_band.zig"));
}

test "gui:visual_extwin_hosted_layer_glow" {
    try gated(can_capture, @import("scenarios/visual/extwin_hosted_layer_glow.zig"));
}

test "gui:main_float_mouse_disabled_scroll" {
    // macOS only: it drives a real trackpad gesture and tests the macOS
    // frontend's own hit test.
    try gated(is_macos, @import("scenarios/macos/main_float_mouse_disabled_scroll.zig"));
}

test "gui:hidden_main_parks_draw_loop" {
    // macOS only: GridSurfaceRenderer is macOS frontend code.
    try gated(is_macos, @import("scenarios/macos/hidden_main_parks_draw_loop.zig"));
}

test "gui:hidden_titlebar_reveal" {
    // macOS only: AppKit's standard window buttons and CGEvent pointer moves.
    try gated(is_macos and can_capture, @import("scenarios/macos/hidden_titlebar_reveal.zig"));
}

test "gui:blink_survives_popupmenu" {
    // macOS only: the blink gate is ZonvieCore's.
    try gated(is_macos, @import("scenarios/macos/blink_survives_popupmenu.zig"));
}

test "gui:cli_nvim_dash_dash" {
    try gated(true, @import("scenarios/common/cli_nvim_dash_dash.zig"));
}

test "gui:scrollbar_pointer" {
    // Linux only: linux/scrollbar.zig through the virtual pointer.
    try gated(is_linux, @import("scenarios/linux/scrollbar_pointer.zig"));
}

test "gui:hscrollbar_pointer" {
    // Linux only: linux/scrollbar.zig's horizontal bar through the virtual
    // pointer.
    try gated(is_linux, @import("scenarios/linux/hscrollbar_pointer.zig"));
}

test "gui:hires_scroll" {
    // Linux only: fractional scroll steps gathered into wheel steps, through
    // the virtual pointer's smooth axis events.
    try gated(is_linux, @import("scenarios/linux/hires_scroll.zig"));
}

test "gui:ext_float_panels" {
    // Linux only: a panel in an external float is a popup of that window.
    try gated(is_linux, @import("scenarios/linux/ext_float_panels.zig"));
}

test "gui:tab_tearoff" {
    // Linux only: a tab dragged out of the strip becomes an external float.
    try gated(is_linux, @import("scenarios/linux/tab_tearoff.zig"));
}

test "gui:sidebar_toggle_corner" {
    // Linux only: the unified band's corner holds the sidebar toggle.
    try gated(is_linux, @import("scenarios/linux/sidebar_toggle_corner.zig"));
}

test "gui:native_titlebar_fallback" {
    // Linux only: "native" where the desktop draws no titlebar is "hidden".
    try gated(is_linux, @import("scenarios/linux/native_titlebar_fallback.zig"));
}

test "gui:tabline_pointer" {
    // Linux only: linux/chrome.zig's tab strip through the virtual pointer.
    try gated(is_linux, @import("scenarios/linux/tabline_pointer.zig"));
}

test "gui:tabline_hover" {
    // Linux only: the tab strip's own hover wash, through the virtual pointer.
    try gated(is_linux, @import("scenarios/linux/tabline_hover.zig"));
}

test "gui:copy_button_pointer" {
    // Linux only: linux/shell.zig's copy buttons through the virtual pointer.
    try gated(is_linux, @import("scenarios/linux/copy_button_pointer.zig"));
}

test "gui:message_panel_pointer" {
    // Linux only: linux/pointer.zig's ext UI panels through the virtual pointer.
    try gated(is_linux, @import("scenarios/linux/message_panel_pointer.zig"));
}

test "gui:message_hover_resting" {
    // Linux only: linux/pointer.zig's hover re-read under a resting pointer.
    try gated(is_linux, @import("scenarios/linux/message_hover_resting.zig"));
}

test "gui:clipboard_selections" {
    // Linux only: linux/callbacks.zig's `*` / `+` selections.
    try gated(is_linux, @import("scenarios/linux/clipboard_selections.zig"));
}

test "gui:cmdline_popup_pointer" {
    // Linux only: linux/panel_popup.zig through the virtual pointer.
    try gated(is_linux, @import("scenarios/linux/cmdline_popup_pointer.zig"));
}

test "gui:extwin_cmdline_popup_visible" {
    // Linux only: linux/panel_popup.zig.
    try gated(is_linux and can_capture, @import("scenarios/linux/extwin_cmdline_popup_visible.zig"));
}

test "gui:font_picker" {
    // Linux only: linux/font_picker.zig, answered by keys.
    try gated(is_linux, @import("scenarios/linux/font_picker.zig"));
}

test "gui:msg_pos_float_anchor" {
    // Linux only: messages are drawn inside the main window there, so their
    // places come from the log (the macOS scenarios watch new OS windows).
    try gated(is_linux, @import("scenarios/linux/msg_pos_float_anchor.zig"));
}

test "gui:main_float_mouse_disabled_wheel" {
    // Linux only: the main_float_mouse_disabled_scroll rule through
    // virtual-pointer wheel notches.
    try gated(is_linux, @import("scenarios/linux/main_float_mouse_disabled_wheel.zig"));
}

test "gui:cursor_blinks" {
    // Linux only: the timer and its log line are linux/blink.zig's.
    try gated(is_linux, @import("scenarios/linux/cursor_blinks.zig"));
}

test "gui:extwin_animated_shader_reuses_rows" {
    // macOS only: ExternalGridView is macOS frontend code.
    try gated(is_macos, @import("scenarios/macos/extwin_animated_shader_reuses_rows.zig"));
}

test "gui:main_idle_while_extwin_updates" {
    try gated(true and redraws_partially, @import("scenarios/common/main_idle_while_extwin_updates.zig"));
}

test "gui:main_cursor_move_reuses_rows" {
    try gated(true and redraws_partially, @import("scenarios/common/main_cursor_move_reuses_rows.zig"));
}

test "gui:extwin_float_follows_externalized_anchor" {
    try gated(true, @import("scenarios/common/extwin_float_follows_externalized_anchor.zig"));
}

test "gui:float_survives_closed_float_anchor" {
    try gated(true, @import("scenarios/common/float_survives_closed_float_anchor.zig"));
}

// The use cases of Neovim's gui.txt that need the real app, one test each
// (`-Dtest-filter=gui_doc`). macOS only: capture and CGEvent clicks.
const gui_doc = if (is_macos) @import("scenarios/macos/gui_doc.zig") else struct {
    pub const Restart = struct {};
    pub const Connect = struct {};
    pub const DetachThenReattach = struct {};
    pub const DetachEmbedded = struct {};
    pub const DetachBang = struct {};
    pub const MouseClick = struct {};
    pub const FileDrop = struct {};
    pub const ReattachShowsContent = struct {};
};

test "gui:gui_doc_reattach_shows_content" {
    try gated(is_macos, gui_doc.ReattachShowsContent);
}

test "gui:gui_doc_file_drop" {
    try gated(is_macos, gui_doc.FileDrop);
}

test "gui:gui_doc_restart" {
    try gated(is_macos, gui_doc.Restart);
}

test "gui:gui_doc_connect" {
    try gated(is_macos, gui_doc.Connect);
}

test "gui:gui_doc_detach_then_reattach" {
    try gated(is_macos, gui_doc.DetachThenReattach);
}

test "gui:gui_doc_detach_embedded" {
    try gated(is_macos, gui_doc.DetachEmbedded);
}

test "gui:gui_doc_detach_bang" {
    try gated(is_macos, gui_doc.DetachBang);
}

test "gui:gui_doc_mouse_click" {
    try gated(is_macos, gui_doc.MouseClick);
}

test "gui:extwin_float_wheel_scroll" {
    // Windows only: the external-window wheel path and the HWND-addressed
    // notch this uses live in the Windows frontend and windows_window.zig.
    try gated(is_windows, @import("scenarios/windows/extwin_float_wheel_scroll.zig"));
}
