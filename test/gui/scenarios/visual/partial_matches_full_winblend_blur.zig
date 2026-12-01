// visual/partial_matches_full_winblend_blur — the same, on the blur pipelines.
//
// Blur draws backgrounds by overwriting rather than blending, so a blended
// float background takes a path of its own there. Full opacity keeps every
// captured pixel comparable.

const std = @import("std");
const winblend = @import("partial_matches_full_winblend.zig");

pub fn run(alloc: std.mem.Allocator) !void {
    try winblend.runWith(alloc, "partial_matches_full_winblend_blur", "tmp/gui_partial_matches_full_winblend_blur.log", "test/gui/fixtures/config_blur_opaque");
}
