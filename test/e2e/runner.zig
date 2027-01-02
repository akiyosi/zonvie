// runner.zig — entrypoint for `zig build e2e`.
//
// Each scenario spawns its own `nvim --embed --clean` for isolation.
// When no usable nvim binary is found, every test skips with a clear
// message instead of failing, unless ZONVIE_REQUIRE_NVIM is set: CI sets it
// so a runner without nvim fails instead of passing with nothing tested.

const std = @import("std");
const harness = @import("harness.zig");
const testing = std.testing;

fn requireNvim() !void {
    const path = harness.resolveNvim(testing.allocator) catch |e| switch (e) {
        error.NvimNotFound => {
            if (std.process.Environ.getAlloc(testing.environ, testing.allocator, "ZONVIE_REQUIRE_NVIM")) |required| {
                testing.allocator.free(required);
                std.debug.print("[e2e] nvim not found but ZONVIE_REQUIRE_NVIM is set\n", .{});
                return error.NvimNotFound;
            } else |_| {}
            std.debug.print("[e2e] skipped: nvim not found (set ZONVIE_TEST_NVIM)\n", .{});
            return error.SkipZigTest;
        },
        else => return e,
    };
    testing.allocator.free(path);
}

test "e2e:insert_basic" {
    try requireNvim();
    try @import("scenarios/insert_basic.zig").run(testing.allocator);
}

test "e2e:edit_dd" {
    try requireNvim();
    try @import("scenarios/edit_dd.zig").run(testing.allocator);
}

test "e2e:scroll" {
    try requireNvim();
    try @import("scenarios/scroll.zig").run(testing.allocator);
}

test "e2e:mousescroll_ver" {
    try requireNvim();
    try @import("scenarios/mousescroll_ver.zig").run(testing.allocator);
}

test "e2e:grid_scroll_abort_delivery" {
    try requireNvim();
    try @import("scenarios/grid_scroll_abort_delivery.zig").run(testing.allocator);
}

test "e2e:gesture_smoothscroll_borrow" {
    try requireNvim();
    try @import("scenarios/gesture_smoothscroll_borrow.zig").run(testing.allocator);
}

test "e2e:mousescroll_wrap_rows" {
    try requireNvim();
    try @import("scenarios/mousescroll_wrap_rows.zig").run(testing.allocator);
}

test "e2e:smoothscroll_viewport_delta" {
    try requireNvim();
    try @import("scenarios/smoothscroll_viewport_delta.zig").run(testing.allocator);
}

test "e2e:float_window" {
    try requireNvim();
    try @import("scenarios/float_window.zig").run(testing.allocator);
}

test "e2e:multigrid_resize" {
    try requireNvim();
    try @import("scenarios/multigrid_resize.zig").run(testing.allocator);
}

test "e2e:per_grid_font_split" {
    try requireNvim();
    try @import("scenarios/per_grid_font.zig").runSplit(testing.allocator);
}

test "e2e:per_grid_font_split_resize" {
    try requireNvim();
    try @import("scenarios/per_grid_font.zig").runSplitResize(testing.allocator);
}

test "e2e:per_grid_font_split_to_external_resize" {
    try requireNvim();
    try @import("scenarios/per_grid_font.zig").runSplitToExternalResize(testing.allocator);
}

test "e2e:per_grid_font_clear" {
    try requireNvim();
    try @import("scenarios/per_grid_font.zig").runClear(testing.allocator);
}

test "e2e:per_grid_font_scale_view_float" {
    try requireNvim();
    try @import("scenarios/per_grid_font.zig").runScaleViewFloat(testing.allocator);
}

test "e2e:per_grid_font_font_view_float" {
    try requireNvim();
    try @import("scenarios/per_grid_font.zig").runFontViewFloat(testing.allocator);
}

test "e2e:per_grid_font_font_view_float_z_order" {
    try requireNvim();
    try @import("scenarios/per_grid_font.zig").runFontViewFloatKeepsZOrder(testing.allocator);
}

test "e2e:per_grid_font_right_click_menu" {
    try requireNvim();
    try @import("scenarios/per_grid_font.zig").runRightClickMenu(testing.allocator);
}

test "e2e:wide_chars" {
    try requireNvim();
    try @import("scenarios/wide_chars.zig").run(testing.allocator);
}

test "e2e:highlight_change" {
    try requireNvim();
    try @import("scenarios/highlight_change.zig").run(testing.allocator);
}

test "e2e:special_color_matches" {
    try requireNvim();
    try @import("scenarios/special_color_matches.zig").run(testing.allocator);
}

test "e2e:external_window_cursor" {
    try requireNvim();
    try @import("scenarios/external_window_cursor.zig").run(testing.allocator);
}

test "e2e:ext_windows_resize_first_window" {
    try requireNvim();
    try @import("scenarios/ext_windows_resize_first_window.zig").run(testing.allocator);
}

test "e2e:float_move_recompose" {
    try requireNvim();
    try @import("scenarios/float_move_recompose.zig").run(testing.allocator);
}

test "e2e:float_fixed_after_move" {
    try requireNvim();
    try @import("scenarios/float_fixed_after_move.zig").run(testing.allocator);
}

test "e2e:ime_preedit_extmark" {
    try requireNvim();
    try @import("scenarios/ime_preedit_extmark.zig").run(testing.allocator);
}

test "e2e:search_highlight" {
    try requireNvim();
    try @import("scenarios/search_highlight.zig").run(testing.allocator);
}

test "e2e:cursorline" {
    try requireNvim();
    try @import("scenarios/cursorline.zig").run(testing.allocator);
}

test "e2e:visual_selection" {
    try requireNvim();
    try @import("scenarios/visual_selection.zig").run(testing.allocator);
}

test "e2e:undo_redo" {
    try requireNvim();
    try @import("scenarios/undo_redo.zig").run(testing.allocator);
}

test "e2e:substitute" {
    try requireNvim();
    try @import("scenarios/substitute.zig").run(testing.allocator);
}

test "e2e:tab_switch" {
    try requireNvim();
    try @import("scenarios/tab_switch.zig").run(testing.allocator);
}

test "e2e:goto_line" {
    try requireNvim();
    try @import("scenarios/goto_line.zig").run(testing.allocator);
}

test "e2e:copy_paste_yank" {
    try requireNvim();
    try @import("scenarios/copy_paste_yank.zig").run(testing.allocator);
}

test "e2e:clipboard_block_paste" {
    try requireNvim();
    try @import("scenarios/clipboard_block_paste.zig").run(testing.allocator);
}

test "e2e:marks_navigate" {
    try requireNvim();
    try @import("scenarios/marks_navigate.zig").run(testing.allocator);
}

test "e2e:word_boundary_motion" {
    try requireNvim();
    try @import("scenarios/word_boundary_motion.zig").run(testing.allocator);
}

test "e2e:startup_error_surface" {
    try requireNvim();
    try @import("scenarios/startup_error_surface.zig").run(testing.allocator);
}

test "e2e:linespace_geometry_persist" {
    try requireNvim();
    try @import("scenarios/linespace_geometry_persist.zig").run(testing.allocator);
}

test "e2e:guifont_init_order" {
    try requireNvim();
    try @import("scenarios/guifont_init_order.zig").run(testing.allocator);
}

test "e2e:restart_preedit_cleanup" {
    try requireNvim();
    try @import("scenarios/restart_preedit_cleanup.zig").run(testing.allocator);
}

test "e2e:restart_mouse_move" {
    try requireNvim();
    try @import("scenarios/restart_mouse_move.zig").run(testing.allocator);
}

test "e2e:restart_chan_detach" {
    try requireNvim();
    try @import("scenarios/restart_chan_detach.zig").run(testing.allocator);
}

test "e2e:float_lifecycle" {
    try requireNvim();
    try @import("scenarios/float_lifecycle.zig").run(testing.allocator);
}

test "e2e:flush_order_correctness" {
    try requireNvim();
    try @import("scenarios/flush_order_correctness.zig").run(testing.allocator);
}

test "e2e:scrollbar_first_line" {
    try requireNvim();
    try @import("scenarios/scrollbar_first_line.zig").run(testing.allocator);
}

test "e2e:ligature_performance_baseline" {
    try requireNvim();
    try @import("scenarios/ligature_performance_baseline.zig").run(testing.allocator);
}

test "e2e:horizontal_scroll_alt_wheel" {
    try requireNvim();
    try @import("scenarios/horizontal_scroll_alt_wheel.zig").run(testing.allocator);
}

test "e2e:rendering_glitch_event_buffering" {
    try requireNvim();
    try @import("scenarios/rendering_glitch_event_buffering.zig").run(testing.allocator);
}

test "e2e:braille_emoji_rendering" {
    try requireNvim();
    try @import("scenarios/braille_emoji_rendering.zig").run(testing.allocator);
}

test "e2e:input_latency_performance" {
    try requireNvim();
    try @import("scenarios/input_latency_performance.zig").run(testing.allocator);
}

test "e2e:extmessage_window_bounds" {
    try requireNvim();
    try @import("scenarios/extmessage_window_bounds.zig").run(testing.allocator);
}

test "e2e:scroll_selection_artifacts" {
    try requireNvim();
    try @import("scenarios/scroll_selection_artifacts.zig").run(testing.allocator);
}

test "e2e:float_border_continuity" {
    try requireNvim();
    try @import("scenarios/float_border_continuity.zig").run(testing.allocator);
}

test "e2e:pmenusel_bounds" {
    try requireNvim();
    try @import("scenarios/pmenusel_bounds.zig").run(testing.allocator);
}

test "e2e:float_position_update_race" {
    try requireNvim();
    try @import("scenarios/float_position_update_race.zig").run(testing.allocator);
}

test "e2e:cursor_position_after_delete" {
    try requireNvim();
    try @import("scenarios/cursor_position_after_delete.zig").run(testing.allocator);
}

test "e2e:grid_resize_artifact" {
    try requireNvim();
    try @import("scenarios/grid_resize_artifact.zig").run(testing.allocator);
}

test "e2e:highlight_change_async" {
    try requireNvim();
    try @import("scenarios/highlight_change_async.zig").run(testing.allocator);
}

test "e2e:message_state_corruption" {
    try requireNvim();
    try @import("scenarios/message_state_corruption.zig").run(testing.allocator);
}

test "e2e:scrollbind_layers_fast_path" {
    try requireNvim();
    try @import("scenarios/scrollbind_layers_fast_path.zig").run(testing.allocator);
}

test "e2e:ext_anchor_scroll_under_float" {
    try requireNvim();
    try @import("scenarios/ext_anchor_scroll_under_float.zig").run(testing.allocator);
}

test "e2e:rpc_notify_not_broadcast" {
    try requireNvim();
    try @import("scenarios/rpc_notify_not_broadcast.zig").run(testing.allocator);
}

test "e2e:agent_status_notify" {
    try requireNvim();
    try @import("scenarios/agent_status_notify.zig").run(testing.allocator);
}

test "e2e:agent_status_sibling_exit" {
    try requireNvim();
    try @import("scenarios/agent_status_notify.zig").runSiblingExit(testing.allocator);
}

// ext_messages. These attach with ext_messages on and observe the message
// callbacks plus the real Neovim windows the split view creates.

test "e2e:msg_route_defaults" {
    try requireNvim();
    try @import("scenarios/msg_route_defaults.zig").run(testing.allocator);
}

test "e2e:msg_split_lifecycle" {
    try requireNvim();
    try @import("scenarios/msg_split_lifecycle.zig").run(testing.allocator);
}

test "e2e:msg_split_timeout" {
    try requireNvim();
    try @import("scenarios/msg_split_timeout.zig").run(testing.allocator);
}

test "e2e:msg_history_split" {
    try requireNvim();
    try @import("scenarios/msg_history_split.zig").run(testing.allocator);
}

test "e2e:msg_split_quit" {
    try requireNvim();
    try @import("scenarios/msg_split_quit.zig").run(testing.allocator);
}

test "e2e:msg_split_quit_other_tab" {
    try requireNvim();
    try @import("scenarios/msg_split_quit_other_tab.zig").run(testing.allocator);
}

test "e2e:msg_return_prompt" {
    try requireNvim();
    try @import("scenarios/msg_return_prompt.zig").run(testing.allocator);
}

test "e2e:msg_no_accumulation" {
    try requireNvim();
    try @import("scenarios/msg_no_accumulation.zig").run(testing.allocator);
}

test "e2e:msg_default_views" {
    try requireNvim();
    try @import("scenarios/msg_default_views.zig").run(testing.allocator);
}

test "e2e:msg_ext_float_timeout" {
    try requireNvim();
    try @import("scenarios/msg_ext_float_timeout.zig").run(testing.allocator);
}

test "e2e:msg_ext_float_width_shrink" {
    try requireNvim();
    try @import("scenarios/msg_ext_float_width_shrink.zig").run(testing.allocator);
}

test "e2e:msg_repeat_updates" {
    try requireNvim();
    try @import("scenarios/msg_repeat_updates.zig").run(testing.allocator);
}

test "e2e:msg_split_close_key" {
    try requireNvim();
    try @import("scenarios/msg_split_close_key.zig").run(testing.allocator);
}

test "e2e:msg_split_enter" {
    try requireNvim();
    try @import("scenarios/msg_split_enter.zig").run(testing.allocator);
}

test "e2e:msg_history_content" {
    try requireNvim();
    try @import("scenarios/msg_history_content.zig").run(testing.allocator);
}

test "e2e:msg_history_repeat" {
    try requireNvim();
    try @import("scenarios/msg_history_repeat.zig").run(testing.allocator);
}

test "e2e:msg_mini_then_split" {
    try requireNvim();
    try @import("scenarios/msg_mini_then_split.zig").run(testing.allocator);
}

test "e2e:msg_backoff_delivery" {
    try requireNvim();
    try @import("scenarios/msg_backoff_delivery.zig").run(testing.allocator);
}

test "e2e:msg_split_payload_ceiling" {
    try requireNvim();
    try @import("scenarios/msg_split_payload_ceiling.zig").run(testing.allocator);
}

test "e2e:born_external_anchor_float" {
    try requireNvim();
    try @import("scenarios/born_external_anchor_float.zig").run(testing.allocator);
}

// The use cases of Neovim's gui.txt, one test each: `-Dtest-filter=gui_doc`.
const gui_doc = @import("scenarios/gui_doc.zig");

test "e2e:gui_doc_detach_embedded" {
    try requireNvim();
    try gui_doc.runDetachEmbedded(testing.allocator);
}

test "e2e:gui_doc_detach_remote_then_reattach" {
    try requireNvim();
    try gui_doc.runDetachRemoteThenReattach(testing.allocator);
}

test "e2e:gui_doc_reattach_shows_window_content" {
    try requireNvim();
    try gui_doc.runReattachShowsWindowContent(testing.allocator);
}

test "e2e:gui_doc_detach_others" {
    try requireNvim();
    try gui_doc.runDetachOthers(testing.allocator);
}

test "e2e:gui_doc_detach_bang" {
    try requireNvim();
    try gui_doc.runDetachBang(testing.allocator);
}

test "e2e:gui_doc_detach_bang_survives_restart" {
    try requireNvim();
    try gui_doc.runDetachBangSurvivesRestart(testing.allocator);
}

test "e2e:gui_doc_restart_restores_session" {
    try requireNvim();
    try gui_doc.runRestartRestoresSession(testing.allocator);
}

test "e2e:gui_doc_restart_bang_drops_session" {
    try requireNvim();
    try gui_doc.runRestartBangDropsSession(testing.allocator);
}

test "e2e:gui_doc_restart_plus_cmd" {
    try requireNvim();
    try gui_doc.runRestartPlusCmd(testing.allocator);
}

test "e2e:gui_doc_restart_then_command" {
    try requireNvim();
    try gui_doc.runRestartThenCommand(testing.allocator);
}

test "e2e:gui_doc_connect_address" {
    try requireNvim();
    try gui_doc.runConnectAddress(testing.allocator);
}

test "e2e:gui_doc_connect_refused_with_unsaved_changes" {
    try requireNvim();
    try gui_doc.runConnectRefusedWithUnsavedChanges(testing.allocator);
}

test "e2e:gui_doc_connect_menu" {
    try requireNvim();
    try gui_doc.runConnectMenu(testing.allocator);
}

test "e2e:gui_doc_winpos_commands" {
    try requireNvim();
    try gui_doc.runWinposCommands(testing.allocator);
}

test "e2e:gui_doc_lines_columns" {
    try requireNvim();
    try gui_doc.runLinesColumns(testing.allocator);
}

test "e2e:gui_doc_mouse_click_and_drag" {
    try requireNvim();
    try gui_doc.runMouseClickAndDrag(testing.allocator);
}

test "e2e:gui_doc_mouse_multi_click" {
    try requireNvim();
    try gui_doc.runMouseMultiClick(testing.allocator);
}

test "e2e:gui_doc_mouse_keycode_mappings" {
    try requireNvim();
    try gui_doc.runMouseKeycodeMappings(testing.allocator);
}

test "e2e:gui_doc_mouse_doc_examples" {
    try requireNvim();
    try gui_doc.runMouseDocExamples(testing.allocator);
}

test "e2e:gui_doc_menu_commands" {
    try requireNvim();
    try gui_doc.runMenuCommands(testing.allocator);
}

test "e2e:gui_doc_popup_menu_by_right_click" {
    try requireNvim();
    try gui_doc.runPopupMenuByRightClick(testing.allocator);
}

test "e2e:gui_doc_popup_command" {
    try requireNvim();
    try gui_doc.runPopupCommand(testing.allocator);
}

test "e2e:gui_doc_drop_files" {
    try requireNvim();
    try gui_doc.runDropFiles(testing.allocator);
}

test "e2e:gui_doc_drop_on_modified_buffer" {
    try requireNvim();
    try gui_doc.runDropOnModifiedBuffer(testing.allocator);
}

test "e2e:gui_doc_drop_directory" {
    try requireNvim();
    try gui_doc.runDropDirectory(testing.allocator);
}

test "e2e:gui_doc_drop_into_cmdline" {
    try requireNvim();
    try gui_doc.runDropIntoCmdline(testing.allocator);
}

test "e2e:shader_ts_layer" {
    try requireNvim();
    try @import("scenarios/shader_ts_layer.zig").run(testing.allocator);
}

test "e2e:shader_dynamic_api_exists_in_init" {
    try requireNvim();
    try @import("scenarios/shader_dynamic_api.zig").runApiExistsInInit(testing.allocator);
}

test "e2e:shader_dynamic_api_define_and_use_from_init" {
    try requireNvim();
    try @import("scenarios/shader_dynamic_api.zig").runDefineAndUseFromInit(testing.allocator);
}

test "e2e:shader_dynamic_api_define_paths" {
    try requireNvim();
    try @import("scenarios/shader_dynamic_api.zig").runDefinePaths(testing.allocator);
}

test "e2e:shader_dynamic_api_use_nil_and_false" {
    try requireNvim();
    try @import("scenarios/shader_dynamic_api.zig").runUseNilAndFalse(testing.allocator);
}

test "e2e:shader_dynamic_api_undefine" {
    try requireNvim();
    try @import("scenarios/shader_dynamic_api.zig").runUndefine(testing.allocator);
}

test "e2e:shader_dynamic_api_compile_failure_reaches_on_result" {
    try requireNvim();
    try @import("scenarios/shader_dynamic_api.zig").runCompileFailureReachesOnResult(testing.allocator);
}

test "e2e:shader_dynamic_api_compile_failure_warns" {
    try requireNvim();
    try @import("scenarios/shader_dynamic_api.zig").runCompileFailureWarns(testing.allocator);
}

test "e2e:shader_dynamic_api_lua_errors" {
    try requireNvim();
    try @import("scenarios/shader_dynamic_api.zig").runLuaErrors(testing.allocator);
}

test "e2e:shader_dynamic_api_two_chains_different_groups" {
    try requireNvim();
    try @import("scenarios/shader_dynamic_api.zig").runTwoChainsDifferentGroups(testing.allocator);
}

test "e2e:shader_dynamic_api_restart_empties_registry" {
    try requireNvim();
    try @import("scenarios/shader_dynamic_api.zig").runRestartEmptiesRegistry(testing.allocator);
}

test "e2e:shader_dynamic_api_rejected_redefine_keeps_name" {
    try requireNvim();
    try @import("scenarios/shader_dynamic_api.zig").runRejectedRedefineKeepsName(testing.allocator);
}

test "e2e:shader_dynamic_api_rejected_first_define_forgets_name" {
    try requireNvim();
    try @import("scenarios/shader_dynamic_api.zig").runRejectedFirstDefineForgetsName(testing.allocator);
}

test "e2e:shader_dynamic_api_rejected_first_define_forgets_window" {
    try requireNvim();
    try @import("scenarios/shader_dynamic_api.zig").runRejectedFirstDefineForgetsWindow(testing.allocator);
}

test "e2e:shader_dynamic_api_use_switch_sends_nothing" {
    try requireNvim();
    try @import("scenarios/shader_dynamic_api.zig").runUseSwitchSendsNothing(testing.allocator);
}

test "e2e:shader_dynamic_api_use_of_failed_chain_warns" {
    try requireNvim();
    try @import("scenarios/shader_dynamic_api.zig").runUseOfFailedChainWarns(testing.allocator);
}

test "e2e:shader_dynamic_api_identical_define_calls_new_on_result" {
    try requireNvim();
    try @import("scenarios/shader_dynamic_api.zig").runIdenticalDefineCallsNewOnResult(testing.allocator);
}

test "e2e:shader_dynamic_api_undefine_then_define_gets_new_generation" {
    try requireNvim();
    try @import("scenarios/shader_dynamic_api.zig").runUndefineThenDefineGetsNewGeneration(testing.allocator);
}

test "e2e:shader_dynamic_api_window_use_reaches_core" {
    try requireNvim();
    try @import("scenarios/shader_dynamic_api.zig").runWindowUseReachesCore(testing.allocator);
}

test "e2e:shader_dynamic_api_window_use_explicit_id" {
    try requireNvim();
    try @import("scenarios/shader_dynamic_api.zig").runWindowUseExplicitId(testing.allocator);
}

test "e2e:shader_dynamic_api_window_lua_errors" {
    try requireNvim();
    try @import("scenarios/shader_dynamic_api.zig").runWindowLuaErrors(testing.allocator);
}

test "e2e:shader_dynamic_api_window_limit" {
    try requireNvim();
    try @import("scenarios/shader_dynamic_api.zig").runWindowLimit(testing.allocator);
}

test "e2e:shader_dynamic_api_window_limit_prunes_dead_windows" {
    try requireNvim();
    try @import("scenarios/shader_dynamic_api.zig").runWindowLimitPrunesDeadWindows(testing.allocator);
}

test "e2e:shader_dynamic_api_window_close_removes" {
    try requireNvim();
    try @import("scenarios/shader_dynamic_api.zig").runWindowCloseRemoves(testing.allocator);
}

test "e2e:shader_dynamic_api_window_chain_listed" {
    try requireNvim();
    try @import("scenarios/shader_dynamic_api.zig").runWindowChainListed(testing.allocator);
}

test "e2e:shader_dynamic_api_window_repeat_sends_nothing" {
    try requireNvim();
    try @import("scenarios/shader_dynamic_api.zig").runWindowRepeatSendsNothing(testing.allocator);
}

test "e2e:shader_dynamic_api_window_undefine_clears" {
    try requireNvim();
    try @import("scenarios/shader_dynamic_api.zig").runWindowUndefineClears(testing.allocator);
}

test "e2e:shader_dynamic_api_window_restart_clears" {
    try requireNvim();
    try @import("scenarios/shader_dynamic_api.zig").runWindowRestartClears(testing.allocator);
}

test "e2e:shader_dynamic_api_window_failed_chain_warns" {
    try requireNvim();
    try @import("scenarios/shader_dynamic_api.zig").runWindowFailedChainWarns(testing.allocator);
}

test "e2e:shader_dynamic_api_global_use_unchanged" {
    try requireNvim();
    try @import("scenarios/shader_dynamic_api.zig").runGlobalUseUnchanged(testing.allocator);
}
