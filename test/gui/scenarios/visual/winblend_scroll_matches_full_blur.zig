// visual/winblend_scroll_matches_full_blur — the same, on the blur pipelines.

const std = @import("std");
const scroll = @import("winblend_scroll_matches_full.zig");

pub fn run(alloc: std.mem.Allocator) !void {
    try scroll.runWith(alloc, "winblend_scroll_matches_full_blur", "tmp/gui_winblend_scroll_matches_full_blur.log", "test/gui/fixtures/config_blur_opaque");
}
