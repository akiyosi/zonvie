//! Whether a viewport needs a scrollbar, and where its knob sits on the track.
//!
//! Both frontends worked this out from `zonvie_viewport_info`, and the two
//! answers differed in three places. macOS let a zero-row viewport count as
//! scrollable, divided by `max(1, line_count - visible)` so a window showing
//! everything reported a position of `topline` rather than 0, and relied on
//! AppKit clamping the result into a scroller's 0..1. Windows guarded both of
//! those and clamped neither end, so a window scrolled past EOF -- where
//! Neovim reports `botline` beyond `line_count` -- drew its knob below the
//! bottom of its own track.
//!
//! Only the part that is the same question lives here. Track rectangles,
//! DPI-scaled widths and a minimum knob height are chrome, and stay with the
//! frontend that draws them.

const std = @import("std");

pub const Metrics = extern struct {
    /// 1 when the buffer holds more lines than the viewport shows.
    is_scrollable: u8,
    /// Where the knob sits along its travel: 0 at the top, 1 at the bottom.
    /// Defined even when nothing scrolls, where it is 0.
    scroll_position: f64,
    /// How much of the track the knob covers, 0..1.
    knob_proportion: f64,
};

/// `botline` is exclusive, and Neovim reports it past `line_count` for a
/// window showing the region beyond the last line.
pub fn compute(topline: i64, botline: i64, line_count: i64) Metrics {
    // Both annotated: `@max` against a comptime 0 narrows to an unsigned type,
    // and `lines - visible` is legitimately negative for a window showing past
    // the end of its buffer.
    const visible: i64 = @max(0, botline - topline);
    const lines: i64 = @max(0, line_count);

    // A viewport showing no rows scrolls nothing, whatever the buffer holds.
    const scrollable = visible > 0 and lines > visible;

    const proportion: f64 = if (lines <= 0)
        // Nothing known about the buffer: a full knob says "nothing to scroll",
        // which is what the caller draws while a viewport is still unreported.
        1.0
    else
        @min(1.0, @as(f64, @floatFromInt(visible)) / @as(f64, @floatFromInt(lines)));

    const range = lines - visible;
    const position: f64 = if (range <= 0)
        0
    else
        // Clamped: past EOF `visible` covers rows the buffer does not have, so
        // `topline` can exceed the range and the raw ratio passes 1.
        @min(1.0, @max(0.0, @as(f64, @floatFromInt(topline)) / @as(f64, @floatFromInt(range))));

    return .{
        .is_scrollable = @intFromBool(scrollable),
        .scroll_position = position,
        .knob_proportion = proportion,
    };
}

/// Where a knob dragged to `ratio` of its travel asks the window to scroll.
pub const DragTarget = extern struct {
    /// 1-based buffer line to bring to the edge `use_bottom` names.
    line: i64,
    /// 1 to align `line` with the bottom of the window (`zb`), 0 with its top
    /// (`zt`). The lower half of the travel aligns to the bottom, which is
    /// the only way the last line of the buffer can be reached.
    use_bottom: u8,
};

/// The line a knob at `ratio` (0 top, 1 bottom) of its travel names. Three
/// frontends wrote this out and a fourth — the macOS external window — had
/// none, stepping pages by its own arithmetic instead. macOS divided by
/// `max(1, line_count - visible)`, so a window showing everything still moved
/// its top line to 2 at the end of the travel; the range here is `max(0, …)`.
pub fn dragTarget(ratio: f64, topline: i64, botline: i64, line_count: i64) DragTarget {
    const visible: i64 = @max(0, botline - topline);
    const lines: i64 = @max(0, line_count);
    const r: f64 = if (std.math.isNan(ratio)) 0 else @min(1.0, @max(0.0, ratio));
    const range: i64 = @max(0, lines - visible);
    const top_line: i64 = @as(i64, @intFromFloat(r * @as(f64, @floatFromInt(range)))) + 1;
    const use_bottom = r >= 0.5;
    const line: i64 = if (use_bottom) @min(top_line + visible - 1, lines) else top_line;
    return .{ .line = @max(1, line), .use_bottom = @intFromBool(use_bottom) };
}

/// The columns a horizontal bar's track stands for: the longest shown line,
/// or as far as the view has been scrolled when that is past it (Neovim lets
/// a 'nowrap' window scroll until the cursor line's last character is at its
/// left edge, so `leftcol + text_cols` can pass `content_cols`).
fn horizontalExtentCols(leftcol: i64, text_cols: i64, content_cols: i64) i64 {
    return @max(@max(0, content_cols), @max(0, leftcol) + @max(0, text_cols));
}

/// The knob of a horizontal bar, for a window whose text area is `text_cols`
/// wide, shows from display column `leftcol` (0-based) and whose longest
/// shown line is `content_cols` display columns. `scroll_position` is 0 at
/// the left end of the travel, 1 at the right.
/// Post: not scrollable for `text_cols` <= 0, and exactly when the longest
/// line fits and the view is at column 0; a view scrolled past the longest
/// line has its knob at the right end, inside the track.
pub fn computeHorizontal(leftcol: i64, text_cols: i64, content_cols: i64) Metrics {
    const left: i64 = @max(0, leftcol);
    return compute(left, left + @max(0, text_cols), horizontalExtentCols(leftcol, text_cols, content_cols));
}

/// The `leftcol` a horizontal knob at `ratio` (0 left, 1 right) of its travel
/// names, for the view computeHorizontal describes. `ratio` is clamped to
/// 0..1 and NaN is 0.
/// Post: 0 <= result <= the extent less `text_cols`; 0 when nothing scrolls.
pub fn dragLeftcol(ratio: f64, leftcol: i64, text_cols: i64, content_cols: i64) i64 {
    const r: f64 = if (std.math.isNan(ratio)) 0 else @min(1.0, @max(0.0, ratio));
    const range: i64 = @max(0, horizontalExtentCols(leftcol, text_cols, content_cols) - @max(0, text_cols));
    return @intFromFloat(@round(r * @as(f64, @floatFromInt(range))));
}

/// The `leftcol` a press on the track beside the knob asks for: one text
/// width less two columns of context toward `forward` (right), as a page
/// scroll keeps two lines. Post: >= 0, and never past the last column that
/// still shows the end of the longest line unless the view is already there.
pub fn pageLeftcol(forward: bool, leftcol: i64, text_cols: i64, content_cols: i64) i64 {
    const left: i64 = @max(0, leftcol);
    const step: i64 = @max(1, text_cols - 2);
    if (!forward) return @max(0, left - step);
    const last: i64 = @max(left, @max(0, content_cols) - @max(0, text_cols));
    return @min(last, left + step);
}

// ── tests ────────────────────────────────────────────────────────────────

test "a line longer than the text area scrolls sideways, with the knob in proportion" {
    const m = computeHorizontal(0, 80, 200);
    try testing.expectEqual(@as(u8, 1), m.is_scrollable);
    try testing.expectEqual(@as(f64, 0), m.scroll_position);
    try testing.expectApproxEqAbs(@as(f64, 0.4), m.knob_proportion, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 1.0), computeHorizontal(120, 80, 200).scroll_position, 1e-9);
}

test "lines that fit do not scroll sideways, nor does a view with no text columns" {
    try testing.expectEqual(@as(u8, 0), computeHorizontal(0, 80, 80).is_scrollable);
    try testing.expectEqual(@as(u8, 0), computeHorizontal(0, 80, 0).is_scrollable);
    try testing.expectEqual(@as(u8, 0), computeHorizontal(0, 0, 200).is_scrollable);
    try testing.expectEqual(@as(u8, 0), computeHorizontal(-5, -1, -1).is_scrollable);
}

test "a view scrolled past the longest line keeps its knob at the right end of the track" {
    // 80 columns from column 150 of a 200-column line: 30 columns past it.
    const m = computeHorizontal(150, 80, 200);
    try testing.expectEqual(@as(u8, 1), m.is_scrollable);
    try testing.expectApproxEqAbs(@as(f64, 1.0), m.scroll_position, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 80.0 / 230.0), m.knob_proportion, 1e-9);
    // Scrolled although every line fits: the way back is a scroll.
    try testing.expectEqual(@as(u8, 1), computeHorizontal(10, 80, 40).is_scrollable);
}

test "a horizontal knob names the leftcol at its place in the travel" {
    try testing.expectEqual(@as(i64, 0), dragLeftcol(0.0, 0, 80, 200));
    try testing.expectEqual(@as(i64, 60), dragLeftcol(0.5, 0, 80, 200));
    try testing.expectEqual(@as(i64, 120), dragLeftcol(1.0, 0, 80, 200));
    try testing.expectEqual(@as(i64, 120), dragLeftcol(9.0, 0, 80, 200));
    try testing.expectEqual(@as(i64, 0), dragLeftcol(-1.0, 40, 80, 200));
    try testing.expectEqual(@as(i64, 0), dragLeftcol(std.math.nan(f64), 40, 80, 200));
    // Nothing scrolls: every place is column 0.
    try testing.expectEqual(@as(i64, 0), dragLeftcol(1.0, 0, 80, 80));
    // The knob drawn at computeHorizontal's position names the view it is of.
    for ([_]i64{ 0, 17, 60, 120, 150 }) |left| {
        const m = computeHorizontal(left, 80, 200);
        try testing.expectEqual(left, dragLeftcol(m.scroll_position, left, 80, 200));
    }
}

test "a press beside the horizontal knob pages by the text width less two columns" {
    try testing.expectEqual(@as(i64, 78), pageLeftcol(true, 0, 80, 200));
    try testing.expectEqual(@as(i64, 120), pageLeftcol(true, 78, 80, 200));
    try testing.expectEqual(@as(i64, 120), pageLeftcol(true, 120, 80, 200));
    try testing.expectEqual(@as(i64, 42), pageLeftcol(false, 120, 80, 200));
    try testing.expectEqual(@as(i64, 0), pageLeftcol(false, 30, 80, 200));
    // Past the longest line already: forward stays, back still pages.
    try testing.expectEqual(@as(i64, 150), pageLeftcol(true, 150, 80, 200));
    try testing.expectEqual(@as(i64, 72), pageLeftcol(false, 150, 80, 200));
    // A one-column text area still moves.
    try testing.expectEqual(@as(i64, 1), pageLeftcol(true, 0, 1, 10));
}

test "the top half of the travel aligns a top line, the bottom half a bottom line" {
    // 100 lines, 20 shown: the top line can run from 1 to 81.
    const top = dragTarget(0.0, 0, 20, 100);
    try testing.expectEqual(@as(i64, 1), top.line);
    try testing.expectEqual(@as(u8, 0), top.use_bottom);
    const quarter = dragTarget(0.25, 0, 20, 100);
    try testing.expectEqual(@as(i64, 21), quarter.line);
    try testing.expectEqual(@as(u8, 0), quarter.use_bottom);
    const bottom = dragTarget(1.0, 0, 20, 100);
    try testing.expectEqual(@as(i64, 100), bottom.line);
    try testing.expectEqual(@as(u8, 1), bottom.use_bottom);
}

test "a window showing everything names its first line wherever the knob is" {
    // macOS's max(1, …) range sent the top line to 2 at the end of the travel.
    try testing.expectEqual(@as(i64, 1), dragTarget(0.0, 0, 20, 20).line);
    const end = dragTarget(1.0, 0, 20, 20);
    try testing.expectEqual(@as(i64, 20), end.line);
    try testing.expectEqual(@as(u8, 1), end.use_bottom);
}

test "a ratio outside the travel, or none at all, is clamped rather than trusted" {
    try testing.expectEqual(@as(i64, 1), dragTarget(-3.0, 0, 20, 100).line);
    try testing.expectEqual(@as(i64, 100), dragTarget(7.0, 0, 20, 100).line);
    try testing.expectEqual(@as(i64, 1), dragTarget(std.math.nan(f64), 0, 20, 100).line);
}

test "an unreported viewport names line 1" {
    try testing.expectEqual(@as(i64, 1), dragTarget(0.9, 0, 0, 0).line);
}

const testing = std.testing;

test "a window showing part of its buffer scrolls, with the knob in proportion" {
    const m = compute(0, 20, 100);
    try testing.expectEqual(@as(u8, 1), m.is_scrollable);
    try testing.expectEqual(@as(f64, 0), m.scroll_position);
    try testing.expectApproxEqAbs(@as(f64, 0.2), m.knob_proportion, 1e-9);
}

test "the knob reaches the bottom exactly when the last line is shown" {
    const m = compute(80, 100, 100);
    try testing.expectEqual(@as(u8, 1), m.is_scrollable);
    try testing.expectApproxEqAbs(@as(f64, 1.0), m.scroll_position, 1e-9);
}

test "a window showing everything does not scroll, and reports position 0" {
    // macOS divided by max(1, line_count - visible) here, so a buffer of 20
    // lines in a 20-row window reported `topline` as the position.
    const m = compute(0, 20, 20);
    try testing.expectEqual(@as(u8, 0), m.is_scrollable);
    try testing.expectEqual(@as(f64, 0), m.scroll_position);
    try testing.expectApproxEqAbs(@as(f64, 1.0), m.knob_proportion, 1e-9);
}

test "a zero-row viewport scrolls nothing however long the buffer is" {
    // macOS said scrollable and handed its scroller a zero-width knob.
    const m = compute(5, 5, 10_000);
    try testing.expectEqual(@as(u8, 0), m.is_scrollable);
}

test "scrolled past EOF the knob stops at the bottom of its track" {
    // The window shows 20 rows of a 100-line buffer starting at line 95, so
    // botline runs 15 lines past the end. range = 80 < topline = 95, and the
    // raw ratio is 1.19: Windows multiplied its knob travel by that and drew
    // the knob below its own track.
    const m = compute(95, 115, 100);
    try testing.expectEqual(@as(u8, 1), m.is_scrollable);
    try testing.expectApproxEqAbs(@as(f64, 1.0), m.scroll_position, 1e-9);
}

test "an unreported viewport asks for a full knob and no scrolling" {
    const m = compute(0, 0, 0);
    try testing.expectEqual(@as(u8, 0), m.is_scrollable);
    try testing.expectApproxEqAbs(@as(f64, 1.0), m.knob_proportion, 1e-9);
    try testing.expectEqual(@as(f64, 0), m.scroll_position);
}

test "a viewport reported backwards is treated as empty rather than negative" {
    const m = compute(30, 10, 100);
    try testing.expectEqual(@as(u8, 0), m.is_scrollable);
    try testing.expectApproxEqAbs(@as(f64, 0.0), m.knob_proportion, 1e-9);
}

test "the knob never covers more of the track than the buffer fills" {
    const m = compute(0, 500, 100);
    try testing.expectApproxEqAbs(@as(f64, 1.0), m.knob_proportion, 1e-9);
    try testing.expectEqual(@as(u8, 0), m.is_scrollable);
}
