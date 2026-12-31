//! Checks every extern struct the core shares with frontends against its
//! declaration in include/zonvie_core.h, include/zonvie_frontend.h or
//! include/zonvie_hbft.h, as the C compiler lays it out. Fields are matched by position, since several Zig
//! names differ from C.

const std = @import("std");
const c = @cImport({
    @cInclude("zonvie_core.h");
    @cInclude("zonvie_frontend.h");
});

const c_api = @import("c_api.zig");
const row_scroll = @import("row_scroll.zig");
const damage_bands = @import("damage_bands.zig");
const cursor_rect = @import("cursor_rect.zig");
const win_layout = @import("win_layout.zig");
const pointer_target = @import("pointer_target.zig");
const scrollbar_metrics = @import("scrollbar_metrics.zig");
const frontend_rules = @import("frontend_rules.zig");
const glow_chain = @import("glow_chain.zig");
const scroll_ease = @import("scroll_ease.zig");
const hscroll_ease = @import("hscroll_ease.zig");
const highlight = @import("highlight.zig");
const shader_registry = @import("shader_registry.zig");

const pairs = .{
    .{ c.zonvie_glyph_entry, c_api.GlyphEntry },
    .{ c.zonvie_glyph_bitmap, c_api.GlyphBitmap },
    .{ c.zonvie_vertex, c_api.Vertex },
    .{ c.zonvie_layer, c_api.Layer },
    .{ c.zonvie_card, c_api.Card },
    .{ c.zonvie_split_boundary, c_api.split_islands.Boundary },
    .{ c.zonvie_split_axis, c_api.split_islands.AxisMap },
    .{ c.zonvie_split_window, c_api.split_islands.MapWindow },
    .{ c.zonvie_root_segment, c_api.split_islands.Segment },
    .{ c.zonvie_split_map, c_api.split_islands.Map },
    .{ c.zonvie_split_islands_metrics, c_api.zonvie_split_islands_metrics },
    .{ c.zonvie_cmdline_chunk, c_api.CmdlineChunk },
    .{ c.zonvie_cmdline_block_line, c_api.CmdlineBlockLine },
    .{ c.zonvie_msg_chunk, c_api.MsgChunk },
    .{ c.zonvie_msg_history_entry, c_api.MsgHistoryEntry },
    .{ c.zonvie_popupmenu_colors, c_api.PopupmenuColors },
    .{ c.zonvie_tab_entry, c_api.TabEntry },
    .{ c.zonvie_buffer_entry, c_api.BufferEntry },
    .{ c.zonvie_row_scroll_plan, row_scroll.Plan },
    .{ c.zonvie_damage_band, damage_bands.Band },
    .{ c.zonvie_over_blit_rows, c_api.OverBlitRowsC },
    .{ c.zonvie_row_scroll, row_scroll.Staged },
    .{ c.zonvie_row_scroll_merge, c_api.RowScrollMergeC },
    .{ c.zonvie_cursor_rect, cursor_rect.Rect },
    .{ c.zonvie_grid_info, c_api.GridInfo },
    .{ c.zonvie_msg_anchor, c_api.MsgAnchor },
    .{ c.zonvie_pointer_hit, pointer_target.Hit },
    .{ c.zonvie_scrollbar_metrics, scrollbar_metrics.Metrics },
    .{ c.zonvie_scrollbar_drag_target, scrollbar_metrics.DragTarget },
    .{ c.zonvie_win_frame, win_layout.Frame },
    .{ c.zonvie_press_claim, frontend_rules.PressClaim },
    .{ c.zonvie_saved_origin, frontend_rules.SavedOrigin },
    .{ c.zonvie_placement_memory, frontend_rules.PlacementMemory },
    .{ c.zonvie_blink, frontend_rules.Blink },
    .{ c.zonvie_rectf, frontend_rules.RectF },
    .{ c.zonvie_msg_badge_paint, frontend_rules.MsgCloseBadgePaint },
    .{ c.zonvie_msg_show_chrome, frontend_rules.MsgShowChrome },
    .{ c.zonvie_scroll_spring, scroll_ease.Spring },
    .{ c.zonvie_hscroll_region, hscroll_ease.Region },
    .{ c.zonvie_hscroll_shift, hscroll_ease.Shift },
    .{ c.zonvie_hscroll_ease, hscroll_ease.HEase },
    .{ c.zonvie_hscroll_passes, hscroll_ease.Passes },
    .{ c.zonvie_viewport_info, c_api.ViewportInfo },
    .{ c.zonvie_horizontal_view_info, c_api.HorizontalViewInfo },
    .{ c.zonvie_glow_pass, glow_chain.Pass },
    .{ c.zonvie_glow_chain, glow_chain.Chain },
    .{ c.zonvie_route_result, c_api.zonvie_route_result },
    .{ c.zonvie_config_values, c_api.zonvie_config_values },
    .{ c.zonvie_shader_uniforms, c_api.zonvie_shader_uniforms },
    .{ c.zonvie_cell_age_cache, c_api.cell_age_store.SyncCache },
    .{ c.zonvie_cell_stamp, c_api.zonvie_cell_stamp },
    .{ c.zonvie_cell_text_cache, c_api.cell_text_store.SyncCache },
    .{ c.zonvie_cell_text_row, c_api.zonvie_cell_text_row },
    .{ c.zonvie_shader_layer, c_api.zonvie_shader_layer },
    .{ c.zonvie_shader_result, c_api.zonvie_shader_result },
    .{ c.zonvie_shader_state, c_api.zonvie_shader_state },
    .{ c.zonvie_shader_chain_info, c_api.zonvie_shader_chain_info },
    .{ c.zonvie_shader_window_chain, c_api.zonvie_shader_window_chain },
    .{ c.zonvie_window_chain_layer, c_api.zonvie_window_chain_layer },
    .{ c.zonvie_window_chain_candidate, c_api.zonvie_window_chain_candidate },
    .{ c.zonvie_window_cursor, c_api.zonvie_window_cursor },
    .{ c.zonvie_window_chain_step, c_api.zonvie_window_chain_step },
    .{ c.zonvie_surface_frame_terms, frontend_rules.SurfaceFrameTerms },
    .{ c.zonvie_surface_frame_decision, frontend_rules.SurfaceFrameDecision },
};

fn expectEq(what: []const u8, a: usize, b: usize, failures: *usize) void {
    if (a == b) return;
    std.debug.print("ABI mismatch: {s}: header {d}, zig {d}\n", .{ what, a, b });
    failures.* += 1;
}

fn fnInfo(comptime T: type) std.builtin.Type.Fn {
    const ptr = @typeInfo(@typeInfo(T).optional.child).pointer;
    return @typeInfo(ptr.child).@"fn";
}

fn isFloat(comptime T: type) usize {
    return @intFromBool(@typeInfo(T) == .float);
}

fn sizeOrZero(comptime T: type) usize {
    return if (T == void) 0 else @sizeOf(T);
}

/// A field's type class, so two fields of equal size and offset still differ
/// when one is a float and the other an integer, or an unsigned integer and a
/// signed one. Arrays are classified by their element; optional pointers
/// (Zig's spelling of a nullable C pointer) as pointers. Ints encode
/// signedness and bit width. An enum is an unsigned int of its tag's width:
/// a C enum's signedness is implementation-defined (clang lowers one with
/// non-negative values to unsigned), so only the width is a contract.
fn typeKind(comptime T: type) usize {
    return switch (@typeInfo(T)) {
        .array => |a| typeKind(a.child),
        .@"enum" => |e| 1000 + @typeInfo(e.tag_type).int.bits,
        .optional => |o| typeKind(o.child),
        .int => |i| 1000 + @as(usize, if (i.signedness == .signed) 1 else 0) * 256 + i.bits,
        .float => 2000,
        .bool => 3000,
        .pointer => 4000,
        .@"struct" => 5000,
        else => @compileError("unclassified ABI field type " ++ @typeName(T)),
    };
}

fn checkStruct(comptime C: type, comptime Z: type, failures: *usize) void {
    const name = @typeName(Z);
    expectEq(name ++ " size", @sizeOf(C), @sizeOf(Z), failures);
    expectEq(name ++ " align", @alignOf(C), @alignOf(Z), failures);
    const cf = @typeInfo(C).@"struct".fields;
    const zf = @typeInfo(Z).@"struct".fields;
    expectEq(name ++ " field count", cf.len, zf.len, failures);
    inline for (cf[0..@min(cf.len, zf.len)], zf[0..@min(cf.len, zf.len)]) |a, b| {
        const what = name ++ "." ++ b.name;
        expectEq(what ++ " offset", @offsetOf(C, a.name), @offsetOf(Z, b.name), failures);
        expectEq(what ++ " size", @sizeOf(a.type), @sizeOf(b.type), failures);
        expectEq(what ++ " type kind", typeKind(a.type), typeKind(b.type), failures);
    }
}

fn checkCallbacks(failures: *usize) void {
    const C = c.zonvie_callbacks;
    const Z = c_api.Callbacks;
    checkStruct(C, Z, failures);
    const cf = @typeInfo(C).@"struct".fields;
    const zf = @typeInfo(Z).@"struct".fields;
    if (cf.len != zf.len) return;
    // Field 0 is abi_version; every other field is a function pointer.
    inline for (cf[1..], zf[1..]) |a, b| {
        const what = "Callbacks." ++ b.name;
        const fa = fnInfo(a.type);
        const fb = fnInfo(b.type);
        expectEq(what ++ " param count", fa.params.len, fb.params.len, failures);
        if (fa.params.len == fb.params.len) {
            inline for (fa.params, fb.params, 0..) |pa, pb, i| {
                const pw = comptime blk: {
                    @setEvalBranchQuota(100000);
                    break :blk std.fmt.comptimePrint("{s} param {d}", .{ what, i });
                };
                expectEq(pw ++ " size", @sizeOf(pa.type.?), @sizeOf(pb.type.?), failures);
                expectEq(pw ++ " is float", isFloat(pa.type.?), isFloat(pb.type.?), failures);
            }
        }
        expectEq(what ++ " return size", sizeOrZero(fa.return_type.?), sizeOrZero(fb.return_type.?), failures);
    }
}

test "extern structs and callbacks match include/zonvie_core.h" {
    @setEvalBranchQuota(100000);
    var failures: usize = 0;
    inline for (pairs) |p| checkStruct(p[0], p[1], &failures);
    checkCallbacks(&failures);
    try std.testing.expectEqual(@as(usize, 0), failures);
    try std.testing.expectEqual(@as(u32, c.ZONVIE_CALLBACKS_ABI_VERSION), c_api.CALLBACKS_ABI_VERSION);
}

test "the shader chain structs match field by field and the callback is the last field" {
    inline for (.{
        .{ c.zonvie_shader_state, c_api.zonvie_shader_state },
        .{ c.zonvie_shader_chain_info, c_api.zonvie_shader_chain_info },
    }) |p| {
        try std.testing.expectEqual(@sizeOf(p[0]), @sizeOf(p[1]));
        inline for (@typeInfo(p[1]).@"struct".fields) |f| {
            try std.testing.expectEqual(@offsetOf(p[0], f.name), @offsetOf(p[1], f.name));
        }
    }
    const cf = @typeInfo(c.zonvie_callbacks).@"struct".fields;
    const zf = @typeInfo(c_api.Callbacks).@"struct".fields;
    try std.testing.expectEqualStrings("on_surface_cards", cf[cf.len - 1].name);
    try std.testing.expectEqualStrings("on_surface_cards", zf[zf.len - 1].name);
    try std.testing.expectEqual(@sizeOf(c.zonvie_callbacks), @offsetOf(c.zonvie_callbacks, "on_surface_cards") + @sizeOf(?*const fn (?*anyopaque) callconv(.c) void));
    try std.testing.expectEqual(@sizeOf(c.zonvie_card), @sizeOf(c_api.Card));
    inline for (@typeInfo(c_api.Card).@"struct".fields) |f| {
        try std.testing.expectEqual(@offsetOf(c.zonvie_card, f.name), @offsetOf(c_api.Card, f.name));
    }
}

test "the window chain list entry is 72 bytes with the name at 8, and the cap is the registry's" {
    const C = c.zonvie_shader_window_chain;
    const Z = c_api.zonvie_shader_window_chain;
    // 8 (grid_id) + (ZONVIE_SHADER_NAME_MAX + 1) name bytes.
    try std.testing.expectEqual(@as(usize, 8 + c.ZONVIE_SHADER_NAME_MAX + 1), @sizeOf(C));
    try std.testing.expectEqual(@as(usize, 72), @sizeOf(C));
    try std.testing.expectEqual(@as(usize, 72), @sizeOf(Z));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(C, "name"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(Z, "name"));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(C, "grid_id"));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(Z, "grid_id"));
    try std.testing.expectEqual(@as(u32, 32), c.ZONVIE_LAYER_SHADER_CHAIN);
    try std.testing.expectEqual(@as(usize, shader_registry.max_window_chains), c.ZONVIE_SHADER_WINDOW_CHAINS_MAX);
}

test "zonvie_window_chain_unnamed_key through the header keys as frontend_rules does" {
    const ids = [_]i64{ 5, 9 };
    try std.testing.expectEqual(c_api.frontend_rules.windowChainUnnamedKeyOfGrids(&ids), c.zonvie_window_chain_unnamed_key(&ids, ids.len));
    try std.testing.expectEqual(@as(u64, 0), c.zonvie_window_chain_unnamed_key(null, 0));
}

test "the window chain rules through the header agree with frontend_rules" {
    const fr = c_api.frontend_rules;
    const layers = [_]c.zonvie_window_chain_candidate{
        .{ .grid_id = 2, .z = 5, .w_px = 10, .h_px = 10, .flagged = true, .cols = 1, .rows = 1 },
        .{ .grid_id = 3, .z = 1, .w_px = 10, .h_px = 10, .flagged = true, .cols = 1, .rows = 1 },
        .{ .grid_id = 4, .z = 2, .w_px = 10, .h_px = 10, .flagged = true, .cols = 1, .rows = 1 },
    };
    const named = [_]i64{ 2, 3 };
    var out: [4]u32 = undefined;
    try std.testing.expectEqual(@as(usize, 2), c.zonvie_window_chain_wants(&layers, layers.len, &named, named.len, &out, out.len));
    // Ascending z: grid 3 (index 1), then grid 2 (index 0).
    try std.testing.expectEqual([2]u32{ 1, 0 }, out[0..2].*);
    try std.testing.expectEqual(@as(usize, 0), c.zonvie_window_chain_wants(null, 0, null, 0, null, 0));

    try std.testing.expectEqual(
        c.ZONVIE_WINDOW_CHAIN_NEED_PONG | c.ZONVIE_WINDOW_CHAIN_NEED_BELOW,
        c.zonvie_window_chain_needs(2, false, true, false, true, false, 80, 24),
    );
    try std.testing.expectEqual(
        c.ZONVIE_WINDOW_CHAIN_CURSOR_DRAW_NATIVE | c.ZONVIE_WINDOW_CHAIN_CURSOR_TAKEN,
        c.zonvie_window_chain_cursor(true, true, false, false),
    );
    try std.testing.expectEqual(@as(u32, 0), c.zonvie_window_chain_cursor(true, true, false, true));

    var logged: u32 = 0;
    var buf: [128]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), c.zonvie_window_chain_limit_note(&logged, c.ZONVIE_WINDOW_CHAIN_LIMIT_STAGE_LAYERS, fr.window_stage_layers_max, &buf, buf.len));
    const len = c.zonvie_window_chain_limit_note(&logged, c.ZONVIE_WINDOW_CHAIN_LIMIT_STAGE_LAYERS, fr.window_stage_layers_max + 1, &buf, buf.len);
    try std.testing.expectEqualStrings("[WindowChain] stage_layers: 129 over the limit of 128; drawn without window chains", buf[0..len]);
    try std.testing.expectEqual(@as(usize, 0), c.zonvie_window_chain_limit_note(&logged, c.ZONVIE_WINDOW_CHAIN_LIMIT_STAGE_LAYERS, 500, &buf, buf.len));
    // An unknown limit logs nothing.
    try std.testing.expectEqual(@as(usize, 0), c.zonvie_window_chain_limit_note(&logged, 99, 500, &buf, buf.len));
}

test "the header's Ghostty colour uniforms sit at 976/992/1008/1024 in 1040 bytes" {
    const U = c.zonvie_shader_uniforms;
    try std.testing.expectEqual(@as(usize, 1040), @sizeOf(U));
    try std.testing.expectEqual(@as(usize, 976), @offsetOf(U, "iBackgroundColor"));
    try std.testing.expectEqual(@as(usize, 992), @offsetOf(U, "iForegroundColor"));
    try std.testing.expectEqual(@as(usize, 1008), @offsetOf(U, "iCursorColor"));
    try std.testing.expectEqual(@as(usize, 1024), @offsetOf(U, "iCursorText"));
    try std.testing.expect(@hasDecl(c, "zonvie_shader_fill_colors"));
}

// Separate import: zonvie_hbft.h declares the C bridge's functions, which
// c_api.zig does not export, so it stays out of the export check above.
const hbft = @cImport(@cInclude("zonvie_hbft.h"));

test "zonvie_core_parse_font_features writes zonvie_font_feature (zonvie_hbft.h)" {
    var failures: usize = 0;
    checkStruct(hbft.zonvie_font_feature, c_api.FontFeatureC, &failures);
    try std.testing.expectEqual(@as(usize, 0), failures);
}

/// Every header #define / anonymous-enum value that has a Zig twin, and the
/// values of the C enums the core receives raw. A new header constant is one
/// more row.
const constant_pairs = .{
    .{ c.ZONVIE_STYLE_BOLD, c_api.STYLE_BOLD },
    .{ c.ZONVIE_STYLE_ITALIC, c_api.STYLE_ITALIC },
    .{ c.ZONVIE_DECO_UNDERCURL, c_api.DECO_UNDERCURL },
    .{ c.ZONVIE_DECO_UNDERLINE, c_api.DECO_UNDERLINE },
    .{ c.ZONVIE_DECO_UNDERDOUBLE, c_api.DECO_UNDERDOUBLE },
    .{ c.ZONVIE_DECO_UNDERDOTTED, c_api.DECO_UNDERDOTTED },
    .{ c.ZONVIE_DECO_UNDERDASHED, c_api.DECO_UNDERDASHED },
    .{ c.ZONVIE_DECO_STRIKETHROUGH, c_api.DECO_STRIKETHROUGH },
    .{ c.ZONVIE_DECO_CURSOR, c_api.DECO_CURSOR },
    .{ c.ZONVIE_DECO_SCROLLABLE, c_api.DECO_SCROLLABLE },
    .{ c.ZONVIE_DECO_OVERLINE, c_api.DECO_OVERLINE },
    .{ c.ZONVIE_DECO_GLOW, c_api.DECO_GLOW },
    .{ c.ZONVIE_DECO_COLOR_EMOJI, c_api.DECO_COLOR_EMOJI },
    .{ c.ZONVIE_DECO_SOLID_GLYPH, c_api.DECO_SOLID_GLYPH },
    .{ c.ZONVIE_DECO_SEPARATOR, c_api.DECO_SEPARATOR },
    .{ c.ZONVIE_DECO_BLEND_BG, c_api.DECO_BLEND_BG },
    .{ c.ZONVIE_VERT_UPDATE_MAIN, c_api.VERT_UPDATE_MAIN },
    .{ c.ZONVIE_VERT_UPDATE_CURSOR, c_api.VERT_UPDATE_CURSOR },
    .{ c.ZONVIE_MOD_CTRL, c_api.MOD_CTRL },
    .{ c.ZONVIE_MOD_ALT, c_api.MOD_ALT },
    .{ c.ZONVIE_MOD_SHIFT, c_api.MOD_SHIFT },
    .{ c.ZONVIE_MOD_SUPER, c_api.MOD_SUPER },
    .{ c.ZONVIE_LAYER_FOLLOWS_SCROLL, c_api.LAYER_FOLLOWS_SCROLL },
    .{ c.ZONVIE_LAYER_MOUSE_ENABLED, c_api.LAYER_MOUSE_ENABLED },
    .{ c.ZONVIE_LAYER_FLOAT, c_api.LAYER_FLOAT },
    .{ c.ZONVIE_LAYER_MSG, c_api.LAYER_MSG },
    .{ c.ZONVIE_LAYER_TRANSLUCENT, c_api.LAYER_TRANSLUCENT },
    .{ c.ZONVIE_LAYER_SHADER_CHAIN, c_api.LAYER_SHADER_CHAIN },
    .{ c.ZONVIE_SHADER_WINDOW_CHAINS_MAX, c_api.SHADER_WINDOW_CHAINS_MAX },
    .{ c.ZONVIE_SHADER_LAYERS_MAX, c_api.SHADER_LAYERS_MAX },
    .{ c.ZONVIE_SHADER_LAYER_FLOAT, c_api.SHADER_LAYER_FLOAT },
    .{ c.ZONVIE_SHADER_LAYER_FONT_GRID, c_api.SHADER_LAYER_FONT_GRID },
    .{ c.ZONVIE_SHADER_LAYER_FOCUSABLE, c_api.SHADER_LAYER_FOCUSABLE },
    .{ c.ZONVIE_SHADER_LAYER_BORDER, c_api.SHADER_LAYER_BORDER },
    .{ c.ZONVIE_SHADER_LAYER_LOCAL_ROWS, c_api.SHADER_LAYER_LOCAL_ROWS },
    .{ c.ZONVIE_WINDOW_CHAIN_STEP_RUN, c_api.WINDOW_CHAIN_STEP_RUN },
    .{ c.ZONVIE_WINDOW_CHAIN_STEP_REDRAW, c_api.WINDOW_CHAIN_STEP_REDRAW },
    .{ c.ZONVIE_WINDOW_CHAIN_NEED_PONG, c_api.WINDOW_CHAIN_NEED_PONG },
    .{ c.ZONVIE_WINDOW_CHAIN_NEED_FEEDBACK, c_api.WINDOW_CHAIN_NEED_FEEDBACK },
    .{ c.ZONVIE_WINDOW_CHAIN_NEED_BELOW, c_api.WINDOW_CHAIN_NEED_BELOW },
    .{ c.ZONVIE_WINDOW_CHAIN_NEED_CELLS, c_api.WINDOW_CHAIN_NEED_CELLS },
    .{ c.ZONVIE_WINDOW_CHAIN_NEED_PASTE_OVER_BELOW, c_api.WINDOW_CHAIN_NEED_PASTE_OVER_BELOW },
    .{ c.ZONVIE_WINDOW_CHAIN_CURSOR_DRAW_NATIVE, c_api.WINDOW_CHAIN_CURSOR_DRAW_NATIVE },
    .{ c.ZONVIE_WINDOW_CHAIN_CURSOR_TAKEN, c_api.WINDOW_CHAIN_CURSOR_TAKEN },
    .{ c.ZONVIE_WINDOW_CHAIN_LIMIT_FLAGGED_LAYERS, c_api.WINDOW_CHAIN_LIMIT_FLAGGED_LAYERS },
    .{ c.ZONVIE_WINDOW_CHAIN_LIMIT_STAGE_LAYERS, c_api.WINDOW_CHAIN_LIMIT_STAGE_LAYERS },
    .{ c.ZONVIE_WINDOW_CHAIN_LIMIT_STAGE_STEPS, c_api.WINDOW_CHAIN_LIMIT_STAGE_STEPS },
    .{ c.ZONVIE_WINDOW_CHAIN_FLAGGED_LAYERS_MAX, c_api.WINDOW_CHAIN_FLAGGED_LAYERS_MAX },
    .{ c.ZONVIE_WINDOW_STAGE_LAYERS_MAX, c_api.WINDOW_STAGE_LAYERS_MAX },
    .{ c.ZONVIE_WINDOW_STAGE_STEPS_MAX, c_api.WINDOW_STAGE_STEPS_MAX },
    .{ c.ZONVIE_SHADER_INPUT_CELL_AGE, c_api.SHADER_INPUT_CELL_AGE },
    .{ c.ZONVIE_SHADER_INPUT_CELL_TEXT, c_api.SHADER_INPUT_CELL_TEXT },
    .{ c.ZONVIE_SHADER_NAME_MAX, c_api.SHADER_NAME_MAX },
    .{ c.ZONVIE_SHADER_ACTIVE_DEFAULT, c_api.SHADER_ACTIVE_DEFAULT },
    .{ c.ZONVIE_SHADER_ACTIVE_NONE, c_api.SHADER_ACTIVE_NONE },
    .{ c.ZONVIE_SHADER_ACTIVE_NAMED, c_api.SHADER_ACTIVE_NAMED },
    .{ c.ZONVIE_CELL_ATTR_BOLD, highlight.STYLE_BOLD },
    .{ c.ZONVIE_CELL_ATTR_ITALIC, highlight.STYLE_ITALIC },
    .{ c.ZONVIE_CELL_ATTR_STRIKETHROUGH, highlight.STYLE_STRIKETHROUGH },
    .{ c.ZONVIE_CELL_ATTR_UNDERLINE, highlight.STYLE_UNDERLINE },
    .{ c.ZONVIE_CELL_ATTR_UNDERCURL, highlight.STYLE_UNDERCURL },
    .{ c.ZONVIE_CELL_ATTR_UNDERDOUBLE, highlight.STYLE_UNDERDOUBLE },
    .{ c.ZONVIE_CELL_ATTR_UNDERDOTTED, highlight.STYLE_UNDERDOTTED },
    .{ c.ZONVIE_CELL_ATTR_UNDERDASHED, highlight.STYLE_UNDERDASHED },
    .{ c.ZONVIE_CELL_TEXEL_STRIDE, c_api.cell_text_store.texel_stride },
    .{ c.ZONVIE_SHADER_HL_GROUPS_MAX, frontend_rules.max_hl_groups },
    .{ c.ZONVIE_GRID_ID_CMDLINE, c_api.grid_mod.CMDLINE_GRID_ID },
    .{ c.ZONVIE_GRID_ID_POPUPMENU, c_api.grid_mod.POPUPMENU_GRID_ID },
    .{ c.ZONVIE_GRID_ID_MESSAGE, c_api.grid_mod.MESSAGE_GRID_ID },
    .{ c.ZONVIE_GRID_ID_MSG_HISTORY, c_api.grid_mod.MSG_HISTORY_GRID_ID },
    .{ c.ZONVIE_GRID_ID_MSG_SEP, c_api.grid_mod.MSG_SEP_GRID_ID },
    .{ c.ZONVIE_MSG_VIEW_MINI, @intFromEnum(c_api.zonvie_msg_view_type.mini) },
    .{ c.ZONVIE_MSG_VIEW_EXT_FLOAT, @intFromEnum(c_api.zonvie_msg_view_type.ext_float) },
    .{ c.ZONVIE_MSG_VIEW_CONFIRM, @intFromEnum(c_api.zonvie_msg_view_type.confirm) },
    .{ c.ZONVIE_MSG_VIEW_SPLIT, @intFromEnum(c_api.zonvie_msg_view_type.split) },
    .{ c.ZONVIE_MSG_VIEW_NONE, @intFromEnum(c_api.zonvie_msg_view_type.none) },
    .{ c.ZONVIE_MSG_VIEW_NOTIFICATION, @intFromEnum(c_api.zonvie_msg_view_type.notification) },
    .{ c.ZONVIE_MSG_EVENT_MSG_SHOW, @intFromEnum(c_api.zonvie_msg_event.msg_show) },
    .{ c.ZONVIE_MSG_EVENT_MSG_SHOWMODE, @intFromEnum(c_api.zonvie_msg_event.msg_showmode) },
    .{ c.ZONVIE_MSG_EVENT_MSG_SHOWCMD, @intFromEnum(c_api.zonvie_msg_event.msg_showcmd) },
    .{ c.ZONVIE_MSG_EVENT_MSG_RULER, @intFromEnum(c_api.zonvie_msg_event.msg_ruler) },
    .{ c.ZONVIE_MSG_EVENT_MSG_HISTORY_SHOW, @intFromEnum(c_api.zonvie_msg_event.msg_history_show) },
    .{ c.ZONVIE_ROW_UPDATE_NONE, @intFromEnum(frontend_rules.RowUpdate.none) },
    .{ c.ZONVIE_ROW_UPDATE_MAIN, @intFromEnum(frontend_rules.RowUpdate.main) },
    .{ c.ZONVIE_ROW_UPDATE_CURSOR_ONLY, @intFromEnum(frontend_rules.RowUpdate.cursor_only) },
    .{ c.ZONVIE_ROOT_ROW_RETAIN_ROWS, @intFromEnum(frontend_rules.RootRowDisposition.retain_rows) },
    .{ c.ZONVIE_ROOT_ROW_LAYOUT_ONLY, @intFromEnum(frontend_rules.RootRowDisposition.layout_only) },
    .{ c.ZONVIE_ROOT_ROW_OUT_OF_RANGE, @intFromEnum(frontend_rules.RootRowDisposition.out_of_range) },
    .{ c.ZONVIE_ROOT_ROW_SINGLE_ROW, @intFromEnum(frontend_rules.RootRowDisposition.single_row) },
    .{ c.ZONVIE_ROOT_ROW_MULTI_ROW, @intFromEnum(frontend_rules.RootRowDisposition.multi_row) },
    .{ c.ZONVIE_ROOT_ROW_NO_ROW, @intFromEnum(frontend_rules.RootRowDisposition.no_row) },
    .{ c.ZONVIE_ROW_PASS_DIRTY_ROWS_ONLY, @intFromEnum(frontend_rules.RowPassPlan.dirty_rows_only) },
    .{ c.ZONVIE_ROW_PASS_DIRTY_ROWS_AFTER_SCROLL_BLIT, @intFromEnum(frontend_rules.RowPassPlan.dirty_rows_after_scroll_blit) },
    .{ c.ZONVIE_ROW_PASS_ALL_ROWS_WITH_RETAINED, @intFromEnum(frontend_rules.RowPassPlan.all_rows_with_retained) },
    .{ c.ZONVIE_ROW_PASS_ALL_ROWS, @intFromEnum(frontend_rules.RowPassPlan.all_rows) },
    .{ c.ZONVIE_SHADER_TARGET_MSL, @intFromEnum(c_api.zonvie_shader_target.msl) },
    .{ c.ZONVIE_SHADER_TARGET_HLSL, @intFromEnum(c_api.zonvie_shader_target.hlsl) },
    .{ c.ZONVIE_MSG_BADGE_HIDDEN, @intFromEnum(frontend_rules.MsgCloseBadgeLook.hidden) },
    .{ c.ZONVIE_MSG_BADGE_RESTING, @intFromEnum(frontend_rules.MsgCloseBadgeLook.resting) },
    .{ c.ZONVIE_MSG_BADGE_ACTIVE, @intFromEnum(frontend_rules.MsgCloseBadgeLook.active) },
};

fn isZonvieFn(comptime M: type, comptime name: []const u8) bool {
    if (!std.mem.startsWith(u8, name, "zonvie_")) return false;
    return @typeInfo(@TypeOf(@field(M, name))) == .@"fn";
}

/// Compare one function's parameters and return type by size and float-ness,
/// the same way checkCallbacks compares callback signatures.
fn checkFn(comptime name: []const u8, comptime fa: std.builtin.Type.Fn, comptime fb: std.builtin.Type.Fn, failures: *usize) void {
    expectEq(name ++ " param count", fa.params.len, fb.params.len, failures);
    if (fa.params.len == fb.params.len) {
        inline for (fa.params, fb.params, 0..) |pa, pb, i| {
            const pw = comptime blk: {
                @setEvalBranchQuota(100000);
                break :blk std.fmt.comptimePrint("{s} param {d}", .{ name, i });
            };
            expectEq(pw ++ " size", @sizeOf(pa.type.?), @sizeOf(pb.type.?), failures);
            expectEq(pw ++ " is float", isFloat(pa.type.?), isFloat(pb.type.?), failures);
        }
    }
    expectEq(name ++ " return size", sizeOrZero(fa.return_type.?), sizeOrZero(fb.return_type.?), failures);
}

// Every `pub export fn zonvie_*` in c_api.zig is declared in a header with
// the same shape, and every `zonvie_*` function a header declares is
// exported by c_api.zig. Both directions, so a function added to one side
// alone fails here instead of at a frontend's link step.
test "exported functions match their header declarations" {
    @setEvalBranchQuota(200000);
    var failures: usize = 0;
    var exported: usize = 0;
    inline for (@typeInfo(c_api).@"struct".decls) |d| {
        if (comptime isZonvieFn(c_api, d.name)) {
            exported += 1;
            if (@hasDecl(c, d.name)) {
                checkFn(
                    d.name,
                    @typeInfo(@TypeOf(@field(c, d.name))).@"fn",
                    @typeInfo(@TypeOf(@field(c_api, d.name))).@"fn",
                    &failures,
                );
            } else {
                std.debug.print("ABI mismatch: {s} is exported but not declared in a header\n", .{d.name});
                failures += 1;
            }
        }
    }
    var declared: usize = 0;
    inline for (@typeInfo(c).@"struct".decls) |d| {
        if (comptime isZonvieFn(c, d.name)) {
            declared += 1;
            if (!@hasDecl(c_api, d.name)) {
                std.debug.print("ABI mismatch: {s} is declared in a header but not exported\n", .{d.name});
                failures += 1;
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 0), failures);
    try std.testing.expect(exported > 0);
    try std.testing.expectEqual(exported, declared);
}

test "header constants match their c_api twins" {
    var failures: usize = 0;
    inline for (constant_pairs, 0..) |p, i| {
        const header: i64 = @intCast(p[0]);
        const zig: i64 = @intCast(p[1]);
        if (header != zig) {
            std.debug.print("ABI constant mismatch: row {d}: header {d}, zig {d}\n", .{ i, header, zig });
            failures += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), failures);
}

test "mouse modifier letters follow the header MOD_* bits" {
    var buf: [5]u8 = undefined;
    try std.testing.expectEqualStrings("C", frontend_rules.mouseModifierString(&buf, c.ZONVIE_MOD_CTRL));
    try std.testing.expectEqualStrings("A", frontend_rules.mouseModifierString(&buf, c.ZONVIE_MOD_ALT));
    try std.testing.expectEqualStrings("S", frontend_rules.mouseModifierString(&buf, c.ZONVIE_MOD_SHIFT));
    try std.testing.expectEqualStrings("D", frontend_rules.mouseModifierString(&buf, c.ZONVIE_MOD_SUPER));
}

test "callback error codes match zonvie_callback_error_code" {
    const E = c_api.CallbackErrorCode;
    try std.testing.expectEqual(@as(u32, c.ZONVIE_CALLBACK_ERROR_OOM), @intFromEnum(E.oom));
    try std.testing.expectEqual(@as(u32, c.ZONVIE_CALLBACK_ERROR_GLYPH_RASTERIZE), @intFromEnum(E.glyph_rasterize));
    try std.testing.expectEqual(@as(u32, c.ZONVIE_CALLBACK_ERROR_ATLAS_FULL), @intFromEnum(E.atlas_full));
    try std.testing.expectEqual(@as(u32, c.ZONVIE_CALLBACK_ERROR_SHAPE_FAILED), @intFromEnum(E.shape_failed));
}

test "the header's horizontal report levels and delays are the core's" {
    const nvim_core = @import("nvim_core.zig");
    const rpc_session = @import("rpc_session.zig");
    try std.testing.expectEqual(@as(c_int, @intFromEnum(nvim_core.HorizontalScrollReport.off)), c.ZONVIE_HSCROLL_REPORT_OFF);
    try std.testing.expectEqual(@as(c_int, @intFromEnum(nvim_core.HorizontalScrollReport.view)), c.ZONVIE_HSCROLL_REPORT_VIEW);
    try std.testing.expectEqual(@as(c_int, @intFromEnum(nvim_core.HorizontalScrollReport.shift)), c.ZONVIE_HSCROLL_REPORT_SHIFT);
    try std.testing.expectEqual(@as(c_int, rpc_session.hscroll_settle_ms), c.ZONVIE_HSCROLL_SETTLE_MS);
    try std.testing.expectEqual(@as(c_int, rpc_session.hscroll_reread_ms), c.ZONVIE_HSCROLL_REREAD_MS);
    // The re-read comes after the settled report could have arrived.
    try std.testing.expect(rpc_session.hscroll_reread_ms > rpc_session.hscroll_settle_ms);
}
