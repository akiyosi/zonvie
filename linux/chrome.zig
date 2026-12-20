//! The window's chrome, by `[window] titlebar_style` and the tabline's
//! placement (core.config.Config.TitlebarLayout): a header holding the title
//! or the titlebar tabs, a title band, or no caption at all with the window
//! buttons revealed over the top band; the tab strip along the header or
//! down a sidebar; the app menu (New Session, About, Quit) and, for
//! `[tabline] style = "menu"`, the Tabs menu. All of it is drawn into the UI
//! layer (shell.zig) and acts through the layer's hit regions. Main thread.

const std = @import("std");
const core = @import("zonvie_core");
const clock = core.clock;
const rules = core.frontend_rules;
const Config = core.config.Config;
const App = @import("app.zig").App;
const glib = @import("glib.zig");
const applog = @import("app_log.zig");
const ui_state = @import("ui_state.zig");
const ui_layer = @import("ui_layer.zig");
const lifecycle = @import("lifecycle.zig");
const seam = @import("ui.zig");
const Builder = ui_layer.Builder;
const Rect = ui_layer.Rect;

/// What sits where the desktop's titlebar would.
pub const Header = enum {
    /// The desktop's own titlebar (titlebar_style = "native" without
    /// titlebar tabs): nothing is drawn in its place. A sidebar's toggle and
    /// the menus go on a rail beside it, the menu tab style's menus in a bar
    /// over the editor.
    desktop,
    /// A bar of the titlebar tabs, the menus and the window buttons in the
    /// caption's place.
    header_bar,
    /// No caption: the editor reaches the window top; the window buttons
    /// and a drag bar show after the pointer rests in the top band.
    captionless,
    /// A band above the editor with the title in the editor's colours; with
    /// a sidebar it spans the window, the sidebar's toggle in its corner.
    title_band,
};

/// The header's colours.
pub const Tint = enum { ground, editor_bg };

pub const Plan = struct {
    header: Header,
    /// The header holds the tab strip.
    tabs_in_header: bool,
    tint: Tint,
};

/// The chrome `layout` yields, as the table on Config.TitlebarLayout says.
/// Titlebar tabs take the caption's place on the card's ground, or in the
/// editor's bg without a card.
pub fn plan(layout: Config.TitlebarLayout) Plan {
    if (layout.tabline == .titlebar) return .{
        .header = .header_bar,
        .tabs_in_header = true,
        .tint = if (layout.island()) .ground else .editor_bg,
    };
    if (layout.captionless()) return .{ .header = .captionless, .tabs_in_header = false, .tint = .editor_bg };
    if (layout.titleBand()) return .{ .header = .title_band, .tabs_in_header = false, .tint = .ground };
    return .{ .header = .desktop, .tabs_in_header = false, .tint = .ground };
}

test "the chrome follows the titlebar layout table" {
    const P = Config.TablinePlacement;
    const S = Config.TitlebarStyle;
    const at = struct {
        fn f(s: S, t: P) Plan {
            return plan(.{ .style = s, .tabline = t });
        }
    }.f;
    try std.testing.expectEqual(Plan{ .header = .header_bar, .tabs_in_header = true, .tint = .ground }, at(.native, .titlebar));
    try std.testing.expectEqual(Plan{ .header = .header_bar, .tabs_in_header = true, .tint = .editor_bg }, at(.hidden, .titlebar));
    try std.testing.expectEqual(Plan{ .header = .header_bar, .tabs_in_header = true, .tint = .ground }, at(.unified, .titlebar));
    try std.testing.expectEqual(Plan{ .header = .desktop, .tabs_in_header = false, .tint = .ground }, at(.native, .sidebar));
    try std.testing.expectEqual(Header.captionless, at(.hidden, .sidebar).header);
    try std.testing.expectEqual(Header.captionless, at(.hidden, .other).header);
    try std.testing.expectEqual(Header.title_band, at(.unified, .sidebar).header);
    try std.testing.expectEqual(Header.title_band, at(.unified, .other).header);
    try std.testing.expectEqual(Header.desktop, at(.native, .other).header);
}

/// The top band of a captionless window, logical px: where the window
/// buttons reveal and the drag bar shows.
pub const band_pt = 32;

/// Desktops that draw no titlebar for a client that asks for one (tiling
/// compositors that grant server-side decorations and draw only a border).
/// `xdg_current_desktop` is $XDG_CURRENT_DESKTOP, a colon-separated list.
pub fn desktopDrawsTitlebar(xdg_current_desktop: ?[]const u8) bool {
    const list = xdg_current_desktop orelse return true;
    var it = std.mem.splitScalar(u8, list, ':');
    while (it.next()) |name| {
        for ([_][]const u8{ "Hyprland", "niri", "river" }) |bare|
            if (std.ascii.eqlIgnoreCase(name, bare)) return false;
    }
    return true;
}

/// The style the chrome follows: "native" asks for the desktop's titlebar,
/// and where the desktop draws none the window gets "hidden"'s caption (and
/// its edge-to-edge editor) rather than no caption at all. Titlebar tabs
/// draw their own bar and keep "native".
pub fn effectiveStyle(style: Config.TitlebarStyle, tabline: Config.TablinePlacement, desktop_titlebar: bool) Config.TitlebarStyle {
    if (style == .native and tabline != .titlebar and !desktop_titlebar) return .hidden;
    return style;
}

/// Every split window of the main window in a card of its own: the core's
/// rule (Config.WindowConfig.splitIslands: island_mode "split" under a
/// unified titlebar) on a layout that draws an island, as the macOS and
/// Windows frontends decide it. Post: false for any `titlebar_style` but
/// unified, whatever the desktop or the tabline.
pub fn splitIslands(window: Config.WindowConfig, layout: Config.TitlebarLayout) bool {
    return layout.island() and window.splitIslands();
}

/// Whether the rows come by the core's blur rule (zonvie_core_set_blur_enabled:
/// a default-background cell at a fixed half alpha, none on a root under its
/// layers) instead of at [window] opacity. That rule suits a view cleared to
/// its background, which those cells then lie over. Split islands' cards are
/// the windows' background themselves, cut out under the cells (gl_renderer
/// buildSplitCards), so there the cells carry the opacity whatever
/// [window] blur says, and a card is one alpha from its ring to its cells.
/// The compositor's blur itself is asked for by [window] blur alone.
/// Post: false without [window] blur, and under splitIslands.
pub fn cellBlur(window: Config.WindowConfig, layout: Config.TitlebarLayout) bool {
    return window.blur and !splitIslands(window, layout);
}

test "cellBlur: [window] blur, but never under split islands" {
    for ([_]Config.TitlebarStyle{ .native, .hidden, .unified }) |style| {
        for ([_]Config.IslandMode{ .editor, .split }) |mode| {
            for ([_]bool{ false, true }) |blur| {
                const window: Config.WindowConfig = .{ .titlebar_style = style, .island_mode = mode, .blur = blur };
                const layout: Config.TitlebarLayout = .{ .style = effectiveStyle(style, .other, true), .tabline = .other };
                // Without split islands it is [window] blur, unchanged.
                try std.testing.expectEqual(blur and !(style == .unified and mode == .split), cellBlur(window, layout));
            }
        }
    }
}

test "splitIslands: only a unified titlebar, on any desktop and tabline" {
    for ([_]Config.TitlebarStyle{ .native, .hidden, .unified }) |style| {
        for ([_]Config.TablinePlacement{ .titlebar, .sidebar, .other }) |tabline| {
            for ([_]bool{ false, true }) |desktop_titlebar| {
                const layout: Config.TitlebarLayout = .{ .style = effectiveStyle(style, tabline, desktop_titlebar), .tabline = tabline };
                try std.testing.expectEqual(style == .unified, splitIslands(.{ .titlebar_style = style, .island_mode = .split }, layout));
                try std.testing.expect(!splitIslands(.{ .titlebar_style = style, .island_mode = .editor }, layout));
            }
        }
    }
}

test "native falls back to hidden where the desktop draws no titlebar" {
    try std.testing.expect(!desktopDrawsTitlebar("Hyprland"));
    try std.testing.expect(!desktopDrawsTitlebar("ubuntu:niri"));
    try std.testing.expect(desktopDrawsTitlebar("KDE"));
    try std.testing.expect(desktopDrawsTitlebar("ubuntu:GNOME"));
    try std.testing.expect(desktopDrawsTitlebar("sway"));
    try std.testing.expect(desktopDrawsTitlebar(null));
    try std.testing.expectEqual(Config.TitlebarStyle.hidden, effectiveStyle(.native, .sidebar, false));
    try std.testing.expectEqual(Config.TitlebarStyle.hidden, effectiveStyle(.native, .other, false));
    try std.testing.expectEqual(Config.TitlebarStyle.native, effectiveStyle(.native, .titlebar, false));
    try std.testing.expectEqual(Config.TitlebarStyle.native, effectiveStyle(.native, .sidebar, true));
    try std.testing.expectEqual(Config.TitlebarStyle.unified, effectiveStyle(.unified, .sidebar, false));
}

// =========================================================================
// State
// =========================================================================

/// The header bar's and the title band's height, logical px.
pub const header_pt = 36;
/// A window button's box, logical px.
const button_pt = 30;
/// The sidebar's width handle, logical px.
const handle_pt = 5;
const spinner_interval_ms = 120;
const drag_threshold_px = 6;
/// How far off the strip, across it, a dragged tab is let go to become a
/// window of its own.
const tear_off_pt = 48;

/// What a hit region of the chrome does (ui_layer.Hit.id). Above shell.zig's.
pub const Id = enum(u32) {
    drag_area = 100,
    win_close,
    win_max,
    win_min,
    /// `arg`: the tab's index.
    tab,
    tab_close,
    tab_new,
    sidebar_toggle,
    sidebar_handle,
    menu_app,
    menu_tabs,
    /// `arg`: the item (Item).
    menu_item,
    /// Anywhere outside an open menu: closes it.
    menu_backdrop,
    _,
};

const Menu = enum { none, app, tabs };

/// Menu items past the tabs' own (`select_tab_base + index`).
const Item = struct {
    const new_session = 0;
    const about = 1;
    const quit = 2;
    const new_tab = 3;
    const close_tab = 4;
    const select_tab_base = 100;
};

pub const State = struct {
    /// The sidebar is slid in.
    sidebar_shown: bool = true,
    /// Its width once the handle was dragged, logical px; 0 for the config's.
    sidebar_w_pt: i32 = 0,
    menu: Menu = .none,
    /// Where the open menu hangs from: its button's bottom-left, window px.
    menu_at: [2]i32 = .{ 0, 0 },
    /// Captionless: whether the window buttons and the drag bar are shown,
    /// and the rest that leads to it. `reveal_timer` is the state's timer.
    drag_bar: rules.DragBar = .{},
    reveal_timer: c_uint = 0,
    /// The pointer was last in the top band: what the timer asks.
    pointer_in_band: bool = false,
    spinner_frame: u32 = 0,
    spinner_timer: c_uint = 0,
    /// The region under the pointer, for its highlight.
    hot: ?ui_layer.Hit = null,
    /// A left press on a tab: where, and whether it has become a reorder.
    tab_drag: ?TabDrag = null,
    /// A press on the sidebar's handle: the width and the pointer then.
    handle_drag: ?struct { from_w: i32, from_x: i32 } = null,
    /// The tabs as `build` last drew them: a drop finds its index among them.
    tabs: TabExtents = .{},
    /// When the header's drag area was last pressed, for the double click
    /// that maximizes.
    last_drag_press_ns: i128 = 0,
};

/// Where each drawn tab starts and ends along the strip, window px.
pub const TabExtents = struct {
    starts: [ui_state.tab_cap]i32 = undefined,
    ends: [ui_state.tab_cap]i32 = undefined,
    n: usize = 0,

    fn add(self: *TabExtents, start: i32, end: i32) void {
        self.starts[self.n] = start;
        self.ends[self.n] = end;
        self.n += 1;
    }
};

const TabDrag = struct { from: u32, start: [2]i32, reorder: bool = false, at: [2]i32 = .{ 0, 0 } };

// =========================================================================
// Layout
// =========================================================================

fn sidebarStyle(app: *const App) bool {
    return app.ext_tabline and std.mem.eql(u8, app.tabline_cfg.style, "sidebar");
}

fn menuStyle(app: *const App) bool {
    return app.ext_tabline and std.mem.eql(u8, app.tabline_cfg.style, "menu");
}

fn sidebarRight(app: *const App) bool {
    return std.mem.eql(u8, app.tabline_cfg.sidebar_position, "right");
}

/// The width a drag of the handle left, else the config's.
fn sidebarWidthPt(app: *const App) i32 {
    return if (app.chrome.sidebar_w_pt != 0) app.chrome.sidebar_w_pt else @intCast(app.tabline_cfg.sidebar_width);
}

/// What the chrome takes of the window around the editor view, device px.
/// `tabline_visible`: Neovim shows a tab line ('showtabline').
pub fn insets(app: *App, tabline_visible: bool) struct { top: i32, left: i32, right: i32, bottom: i32 } {
    const scale: i32 = @max(1, @as(i32, @intFromFloat(app.scale)));
    const p = plan(app.titlebarLayout());
    var top: i32 = 0;
    var left: i32 = 0;
    var right: i32 = 0;
    if (p.header == .header_bar or p.header == .title_band) top = header_pt * scale;
    // The menu tab style's bar over the editor, under a desktop's titlebar.
    if (p.header == .desktop and menuStyle(app)) top = header_pt * scale;
    if (sidebarStyle(app) and tabline_visible and app.chrome.sidebar_shown) {
        const w = sidebarWidthPt(app) * scale;
        if (sidebarRight(app)) right = w else left = w;
    }
    var bottom: i32 = 0;
    // Split islands: the core lays the cards out in the whole area, margin
    // and padding included (split_plan.metrics).
    if (app.island() and !app.splitIslands()) {
        // The card's margin of ground, then its padding, on every side.
        // Titlebar tabs sit on the card's top edge, with no ground between.
        const pad = cardPaddingPx(app);
        const frame = rules.island_margin_pt * scale + pad;
        top += if (p.tabs_in_header and tabline_visible) pad else frame;
        left += frame;
        right += frame;
        bottom = frame;
    }
    return .{ .top = top, .left = left, .right = right, .bottom = bottom };
}

/// The editor's background between the card's edge and the view, device px.
pub fn cardPaddingPx(app: *const App) i32 {
    return rules.island_padding_pt * @max(1, @as(i32, @intFromFloat(app.scale)));
}

// =========================================================================
// Drawing
// =========================================================================

const Palette = struct {
    strip: [4]f32,
    header: [4]f32,
    text: [4]f32,
    text_selected: [4]f32,
    separator: [4]f32,
    hover: [4]f32,
    selected: [4]f32,
    close: [4]f32,
};

fn rgb3(c: u32) [3]f32 {
    return .{ @as(f32, @floatFromInt((c >> 16) & 0xff)) / 255.0, @as(f32, @floatFromInt((c >> 8) & 0xff)) / 255.0, @as(f32, @floatFromInt(c & 0xff)) / 255.0 };
}

fn op(c: [3]f32) [4]f32 {
    return .{ c[0], c[1], c[2], 1 };
}

/// `island`: the strip and a ground-tinted header take the card's ground.
fn palette(fg: u32, bg: u32, tint: Tint, island: bool) Palette {
    const b = rgb3(bg);
    const ground: ?[3]f32 = if (island) rules.oklabLightnessShifted(b, .island_ground) else null;
    const sb = rules.sidebarPalette(rgb3(fg), b, ground);
    return .{
        .strip = op(sb.bg),
        .header = if (tint == .editor_bg) op(b) else op(sb.bg),
        .text = op(sb.text),
        .text_selected = op(sb.text_selected),
        .separator = op(sb.separator),
        .hover = op(sb.hover),
        .selected = op(sb.selected),
        .close = op(sb.close),
    };
}

/// What a build reads of the app, taken by shell.zig under App.mu.
pub const Inputs = struct {
    ui: *const ui_state.UiState,
    fg: u32,
    bg: u32,
    scale: i32,
    view: Rect,
    win_w: i32,
    win_h: i32,
    cell_w: i32,
    cell_h: i32,
    title: []const u8,
};

fn isHot(app: *const App, id: Id, arg: i32) bool {
    const h = app.chrome.hot orelse return false;
    return h.id == @intFromEnum(id) and h.arg == arg;
}

/// A button: its glyph centred in `r`, washed while the pointer is on it.
fn button(app: *App, b: *Builder, in: *const Inputs, pal: *const Palette, r: Rect, glyph: []const u8, id: Id, arg: i32) void {
    if (isHot(app, id, arg)) b.rect(r, pal.hover);
    const w = b.textWidth(glyph);
    _ = b.text(r.x + @divTrunc(r.w - w, 2), r.y + @divTrunc(r.h - in.cell_h, 2), w, glyph, pal.text_selected, .{});
    b.hit(r, @intFromEnum(id), arg);
}

/// The window buttons, right-aligned in `band`; returns the x they start at.
fn windowButtons(app: *App, b: *Builder, in: *const Inputs, pal: *const Palette, band: Rect) i32 {
    const box = button_pt * in.scale;
    const y = band.y + @divTrunc(band.h - box, 2);
    var x = band.x + band.w - box - 2 * in.scale;
    button(app, b, in, pal, .{ .x = x, .y = y, .w = box, .h = box }, "\u{00d7}", .win_close, 0);
    x -= box;
    button(app, b, in, pal, .{ .x = x, .y = y, .w = box, .h = box }, if (seam.window.isMaximized()) "\u{29c9}" else "\u{25a1}", .win_max, 0);
    x -= box;
    button(app, b, in, pal, .{ .x = x, .y = y, .w = box, .h = box }, "\u{2212}", .win_min, 0);
    return x;
}

const claude_frames = [_][]const u8{ "\u{00b7}", "\u{2722}", "\u{2733}", "\u{2736}", "\u{273b}", "\u{273d}" };
const braille_frames = [_][]const u8{ "\u{280b}", "\u{2819}", "\u{2839}", "\u{2838}", "\u{283c}", "\u{2834}", "\u{2826}", "\u{2827}", "\u{2807}", "\u{280f}" };

/// The per-tab indicator for an agent state: a robot when done, a pause
/// sign while it waits for input, a spinner while it works.
pub fn indicatorGlyph(state: u8, frame: u32) []const u8 {
    return switch (state) {
        1 => "\u{1f916}",
        2 => claude_frames[frame % claude_frames.len],
        3 => braille_frames[frame % braille_frames.len],
        4 => "\u{23f8}",
        else => "",
    };
}

/// One line of a tab's label within `max_w`: `line` of its 'guitablabel'
/// chunks in their styles, or its name when no chunks came.
fn tabLine(b: *Builder, x: i32, y: i32, max_w: i32, t: *const ui_state.Tab, line: u8, fallback: [4]f32) void {
    if (t.label.line_count == 0) {
        if (line != 0) return;
        _ = b.text(x, y, max_w, if (t.name.len == 0) "[No Name]" else t.name.text(), fallback, .{});
        return;
    }
    var text: [ui_state.label_text_cap + 1]u8 = undefined;
    var spans: [core.tab_label.TabLabel.MAX_RUNS]ui_state.LabelSpan = undefined;
    const ll = ui_state.labelLines(&t.label, text[0 .. text.len - 1], &spans);
    const hl = core.highlight;
    var pen = x;
    for (ll.spans) |sp| {
        if (sp.line != line) continue;
        const left = max_w - (pen - x);
        if (left <= 0) break;
        const color: [4]f32 = if (sp.flags & hl.TAB_CHUNK_HAS_FG != 0) op(rgb3(sp.fg_rgb)) else fallback;
        const w = b.text(pen, y, left, ll.text[sp.start..sp.end], color, .{ .bold = sp.flags & hl.TAB_CHUNK_BOLD != 0, .italic = sp.flags & hl.TAB_CHUNK_ITALIC != 0 });
        if (sp.flags & hl.TAB_CHUNK_UNDERLINE != 0) b.rect(.{ .x = pen, .y = y + b.cell_h - 2, .w = w, .h = 1 }, color);
        if (sp.flags & hl.TAB_CHUNK_STRIKETHROUGH != 0) b.rect(.{ .x = pen, .y = y + @divTrunc(b.cell_h, 2), .w = w, .h = 1 }, color);
        pen += w;
    }
}

/// The tabs along `strip` (a header's part), each `tab_w` wide with its
/// indicator, first label line and close button, then "+".
fn headerTabs(app: *App, b: *Builder, in: *const Inputs, pal: *const Palette, strip: Rect, selected: [4]f32, tabs: *TabExtents) void {
    const ui = in.ui;
    const st = &app.chrome;
    const plus_w = button_pt * in.scale;
    const count: i32 = @intCast(ui.tab_count);
    if (count == 0) return;
    const tw = rules.titlebarTabWidth(@divTrunc(strip.w - plus_w, in.scale), count, rules.tab_min_width_pt, rules.tab_max_width_pt) * in.scale;
    const pad = 8 * in.scale;
    var x = strip.x;
    for (ui.tabs[0..ui.tab_count], 0..) |*t, i| {
        if (x + tw > strip.x + strip.w - plus_w) break;
        const r: Rect = .{ .x = x, .y = strip.y + 3 * in.scale, .w = tw - 2 * in.scale, .h = strip.h - 3 * in.scale };
        const current = t.handle == ui.curtab;
        if (current) b.rect(r, selected) else if (isHot(app, .tab, @intCast(i))) b.rect(r, pal.hover);
        b.hit(r, @intFromEnum(Id.tab), @intCast(i));
        var tx = r.x + pad;
        const ty = r.y + @divTrunc(r.h - in.cell_h, 2);
        if (app.tabline_cfg.agent_indicator) {
            const g = indicatorGlyph(ui.agentState(t.handle), st.spinner_frame);
            if (g.len != 0) tx += b.text(tx, ty, r.w, g, pal.text_selected, .{}) + in.cell_w;
        }
        const close_w = in.cell_w * 2;
        tabLine(b, tx, ty, r.x + r.w - close_w - pad - tx, t, 0, if (current) pal.text_selected else pal.text);
        const cr: Rect = .{ .x = r.x + r.w - close_w - @divTrunc(pad, 2), .y = ty, .w = close_w, .h = in.cell_h };
        if (isHot(app, .tab_close, @intCast(i))) b.rect(cr, pal.hover);
        _ = b.text(cr.x + @divTrunc(cr.w - in.cell_w, 2), cr.y, cr.w, "\u{00d7}", pal.close, .{});
        b.hit(cr, @intFromEnum(Id.tab_close), @intCast(i));
        tabs.add(x, x + tw);
        x += tw;
    }
    button(app, b, in, pal, .{ .x = x, .y = strip.y + @divTrunc(strip.h - plus_w, 2), .w = plus_w, .h = plus_w }, "+", .tab_new, 0);
}

/// The tabs down the sidebar: a row each, with every label line when
/// [tabline] cards allows it, then "+".
fn sidebarTabs(app: *App, b: *Builder, in: *const Inputs, pal: *const Palette, area: Rect, tabs: *TabExtents) void {
    const ui = in.ui;
    const st = &app.chrome;
    const pad = 8 * in.scale;
    var y = area.y + pad;
    for (ui.tabs[0..ui.tab_count], 0..) |*t, i| {
        const lines: i32 = if (app.tabline_cfg.cards and t.label.line_count != 0) @intCast(t.label.line_count) else 1;
        const row_h = lines * in.cell_h + pad;
        if (y + row_h > area.y + area.h) break;
        const r: Rect = .{ .x = area.x + @divTrunc(pad, 2), .y = y, .w = area.w - pad, .h = row_h };
        const current = t.handle == ui.curtab;
        if (current) b.rect(r, pal.selected) else if (isHot(app, .tab, @intCast(i))) b.rect(r, pal.hover);
        b.hit(r, @intFromEnum(Id.tab), @intCast(i));
        var tx = r.x + pad;
        const ty = r.y + @divTrunc(pad, 2);
        if (app.tabline_cfg.agent_indicator) {
            const g = indicatorGlyph(ui.agentState(t.handle), st.spinner_frame);
            if (g.len != 0) tx += b.text(tx, ty, r.w, g, pal.text_selected, .{}) + in.cell_w;
        }
        const close_w = in.cell_w * 2;
        var line: u8 = 0;
        while (line < lines) : (line += 1) {
            tabLine(b, tx, ty + @as(i32, line) * in.cell_h, r.x + r.w - close_w - pad - tx, t, line, if (current) pal.text_selected else pal.text);
        }
        const cr: Rect = .{ .x = r.x + r.w - close_w - @divTrunc(pad, 2), .y = ty, .w = close_w, .h = in.cell_h };
        if (isHot(app, .tab_close, @intCast(i))) b.rect(cr, pal.hover);
        _ = b.text(cr.x + @divTrunc(cr.w - in.cell_w, 2), cr.y, cr.w, "\u{00d7}", pal.close, .{});
        b.hit(cr, @intFromEnum(Id.tab_close), @intCast(i));
        tabs.add(y, y + row_h);
        y += row_h + 2 * in.scale;
    }
    const box = button_pt * in.scale;
    if (y + box <= area.y + area.h) button(app, b, in, pal, .{ .x = area.x + @divTrunc(pad, 2), .y = y, .w = box, .h = box }, "+", .tab_new, 0);
}

/// A menu's rows hanging from `at`: each a label and what pressing it does.
fn menuBox(app: *App, b: *Builder, in: *const Inputs, pal: *const Palette, labels: []const []const u8, items: []const i32) void {
    const pad = 10 * in.scale;
    var w: i32 = 0;
    for (labels) |l| w = @max(w, b.textWidth(l));
    const row_h = in.cell_h + pad;
    const at = app.chrome.menu_at;
    const box: Rect = .{ .x = @min(at[0], in.win_w - w - 2 * pad - in.scale), .y = at[1], .w = w + 2 * pad, .h = @as(i32, @intCast(labels.len)) * row_h + in.scale };
    // Anything else in the window closes the menu.
    b.hit(.{ .x = 0, .y = 0, .w = in.win_w, .h = in.win_h }, @intFromEnum(Id.menu_backdrop), 0);
    b.rect(box, pal.separator);
    b.rect(.{ .x = box.x + in.scale, .y = box.y + in.scale, .w = box.w - 2 * in.scale, .h = box.h - 2 * in.scale }, pal.strip);
    for (labels, items, 0..) |l, item, i| {
        const r: Rect = .{ .x = box.x + in.scale, .y = box.y + @as(i32, @intCast(i)) * row_h, .w = box.w - 2 * in.scale, .h = row_h };
        if (isHot(app, .menu_item, item)) b.rect(r, pal.hover);
        _ = b.text(r.x + pad, r.y + @divTrunc(pad, 2), w, l, pal.text_selected, .{});
        b.hit(r, @intFromEnum(Id.menu_item), item);
    }
}

/// The editor card (Config.TitlebarLayout.island) of a window `win_w` x
/// `win_h` whose view is `view` (device px): the ground around the card,
/// then its edge and rounded corners. The card is `view` grown by `pad_px`;
/// its inside, the view and that padding, is the renderer's (gl_renderer
/// clearCardPadding). The main window's chrome and every external window
/// (ext_window.zig) draw their card with this.
pub fn card(b: *Builder, view: Rect, pad_px: i32, win_w: i32, win_h: i32, scale: i32, bg: u32) void {
    const r = rules.island_radius_pt * scale;
    const c: Rect = .{ .x = view.x - pad_px, .y = view.y - pad_px, .w = view.w + 2 * pad_px, .h = view.h + 2 * pad_px };
    const x1 = c.x + c.w;
    const y1 = c.y + c.h;
    // The colour palette() gives the strip on a card's ground.
    const ground = op(rules.oklabLightnessShifted(rgb3(bg), .island_ground));
    b.rect(.{ .x = 0, .y = 0, .w = win_w, .h = c.y }, ground);
    b.rect(.{ .x = 0, .y = y1, .w = win_w, .h = win_h - y1 }, ground);
    b.rect(.{ .x = 0, .y = c.y, .w = c.x, .h = c.h }, ground);
    b.rect(.{ .x = x1, .y = c.y, .w = win_w - x1, .h = c.h }, ground);
    // The card's outermost device pixel, as the other frontends' shaders
    // draw it (Shaders.metal ps_island).
    const edge = op(rules.islandBorder(rgb3(bg)));
    b.rect(.{ .x = c.x + r, .y = c.y, .w = c.w - 2 * r, .h = 1 }, edge);
    b.rect(.{ .x = c.x + r, .y = y1 - 1, .w = c.w - 2 * r, .h = 1 }, edge);
    b.rect(.{ .x = c.x, .y = c.y + r, .w = 1, .h = c.h - 2 * r }, edge);
    b.rect(.{ .x = x1 - 1, .y = c.y + r, .w = 1, .h = c.h - 2 * r }, edge);
    const corners = [_]struct { centre: [2]i32, dir: [2]i32 }{
        .{ .centre = .{ c.x + r, c.y + r }, .dir = .{ -1, -1 } },
        .{ .centre = .{ x1 - r, c.y + r }, .dir = .{ 1, -1 } },
        .{ .centre = .{ c.x + r, y1 - r }, .dir = .{ -1, 1 } },
        .{ .centre = .{ x1 - r, y1 - r }, .dir = .{ 1, 1 } },
    };
    for (corners) |k| {
        b.corner(k.centre, k.dir, r, ground, 0);
        b.corner(k.centre, k.dir, r, edge, 1);
    }
}

/// The card's ground round `view` (device px), for split islands, whose
/// cards are inside the view.
fn groundAround(b: *Builder, view: Rect, win_w: i32, win_h: i32, bg: u32) void {
    const ground = op(rules.oklabLightnessShifted(rgb3(bg), .island_ground));
    const x1 = view.x + view.w;
    const y1 = view.y + view.h;
    b.rect(.{ .x = 0, .y = 0, .w = win_w, .h = view.y }, ground);
    b.rect(.{ .x = 0, .y = y1, .w = win_w, .h = win_h - y1 }, ground);
    b.rect(.{ .x = 0, .y = view.y, .w = view.x, .h = view.h }, ground);
    b.rect(.{ .x = x1, .y = view.y, .w = win_w - x1, .h = view.h }, ground);
}

/// Draws the chrome around `in.view` and its hit regions. Returns where it
/// drew the tabs, which the caller keeps for a drop (State.tabs).
pub fn build(app: *App, b: *Builder, in: *const Inputs) TabExtents {
    const st = &app.chrome;
    var tabs: TabExtents = .{};
    const p = plan(app.titlebarLayout());
    const island = app.island();
    const pal = palette(in.fg, in.bg, p.tint, island);
    const tabs_shown = in.ui.tabline_visible;
    const scale = in.scale;
    const header_h = header_pt * scale;

    // Under everything else: the sidebar and the header are on its ground.
    // Split islands: the ground round the view; the renderer draws the cards
    // inside it (gl_renderer drawSplitCards).
    if (island and app.splitIslands()) {
        groundAround(b, in.view, in.win_w, in.win_h, in.bg);
    } else if (island) card(b, in.view, cardPaddingPx(app), in.win_w, in.win_h, scale, in.bg);

    // The sidebar: the strip's ground, its tabs, its toggle and width handle.
    if (sidebarStyle(app) and tabs_shown and st.sidebar_shown) {
        const w = sidebarWidthPt(app) * scale;
        const right = sidebarRight(app);
        const top: i32 = if (p.header == .title_band) header_h else 0;
        const area: Rect = .{ .x = if (right) in.win_w - w else 0, .y = top, .w = w, .h = in.win_h - top };
        b.rect(area, pal.strip);
        // On a card's ground the card's margin sets the sidebar apart.
        const edge_x = if (right) area.x else area.x + area.w - scale;
        if (!island) b.rect(.{ .x = edge_x, .y = area.y, .w = scale, .h = area.h }, pal.separator);
        sidebarTabs(app, b, in, &pal, area, &tabs);
        const hw = handle_pt * scale;
        b.hit(.{ .x = if (right) area.x - @divTrunc(hw, 2) else area.x + area.w - @divTrunc(hw, 2), .y = area.y, .w = hw, .h = area.h }, @intFromEnum(Id.sidebar_handle), 0);
    }

    // The header: a bar with the tabs, or a band with the title.
    if (p.header == .header_bar or p.header == .title_band) {
        const band: Rect = .{ .x = 0, .y = 0, .w = in.win_w, .h = header_h };
        b.rect(band, pal.header);
        if (!island) b.rect(.{ .x = 0, .y = header_h - scale, .w = in.win_w, .h = scale }, pal.separator);
        b.hit(band, @intFromEnum(Id.drag_area), 0);
        const buttons_x = windowButtons(app, b, in, &pal, band);
        const box = button_pt * scale;
        const menu_r: Rect = .{ .x = buttons_x - box - 4 * scale, .y = @divTrunc(header_h - box, 2), .w = box, .h = box };
        button(app, b, in, &pal, menu_r, "\u{2261}", .menu_app, 0);
        var left = 4 * scale;
        if (sidebarStyle(app) and tabs_shown) {
            button(app, b, in, &pal, .{ .x = left, .y = @divTrunc(header_h - box, 2), .w = box, .h = box }, "\u{25e7}", .sidebar_toggle, 0);
            left += box + 4 * scale;
        }
        if (menuStyle(app)) {
            const label = "Tabs";
            const w = b.textWidth(label) + 16 * scale;
            button(app, b, in, &pal, .{ .x = left, .y = @divTrunc(header_h - box, 2), .w = w, .h = box }, label, .menu_tabs, 0);
            left += w + 4 * scale;
        }
        const in_header = p.tabs_in_header and tabs_shown;
        // On a card the current tab is the card's colour and reaches its top
        // edge, so the first tab starts clear of the card's corner.
        const joined = in_header and island;
        if (joined) left = @max(left, (rules.island_margin_pt + rules.island_radius_pt) * scale);
        const strip: Rect = .{ .x = left, .y = 0, .w = menu_r.x - left - 4 * scale, .h = if (joined) header_h else header_h - scale };
        if (in_header) {
            headerTabs(app, b, in, &pal, strip, if (joined) op(rgb3(in.bg)) else pal.selected, &tabs);
        } else {
            const w = @min(b.textWidth(in.title), strip.w);
            _ = b.text(strip.x + @divTrunc(strip.w - w, 2), @divTrunc(header_h - in.cell_h, 2), strip.w, in.title, pal.text_selected, .{});
        }
    } else if (p.header == .desktop and menuStyle(app)) {
        // Under the desktop's titlebar: the app and Tabs menus in a bar.
        const band: Rect = .{ .x = 0, .y = 0, .w = in.win_w, .h = header_h };
        b.rect(band, pal.header);
        if (!island) b.rect(.{ .x = 0, .y = header_h - scale, .w = in.win_w, .h = scale }, pal.separator);
        const box = button_pt * scale;
        var x = 4 * scale;
        for ([_]struct { l: []const u8, id: Id }{ .{ .l = "Zonvie", .id = .menu_app }, .{ .l = "Tabs", .id = .menu_tabs } }) |m| {
            const w = b.textWidth(m.l) + 16 * scale;
            button(app, b, in, &pal, .{ .x = x, .y = @divTrunc(header_h - box, 2), .w = w, .h = box }, m.l, m.id, 0);
            x += w + 4 * scale;
        }
    } else if (p.header == .captionless) {
        // No caption: the top band drags the window once revealed, and the
        // window buttons sit over the editor's corner.
        if (st.drag_bar.revealed) {
            const band: Rect = .{ .x = in.view.x, .y = 0, .w = in.view.w, .h = band_pt * scale };
            const fg = rgb3(in.fg);
            b.rect(band, .{ fg[0] * 0.12, fg[1] * 0.12, fg[2] * 0.12, 0.12 });
            b.hit(band, @intFromEnum(Id.drag_area), 0);
            // From the band's outer edge inward: the window buttons, the app
            // menu, then the sidebar toggle. A right sidebar mirrors them to
            // the top left, clear of the sidebar's first tab.
            const box = button_pt * scale;
            const y = @divTrunc(band.h - box, 2);
            const at_start = sidebarStyle(app) and sidebarRight(app);
            const step: i32 = if (at_start) box else -box;
            var x = if (at_start) band.x + 2 * scale else band.x + band.w - box - 2 * scale;
            const row = [_]struct { l: []const u8, id: Id }{
                .{ .l = "\u{00d7}", .id = .win_close },
                .{ .l = if (seam.window.isMaximized()) "\u{29c9}" else "\u{25a1}", .id = .win_max },
                .{ .l = "\u{2212}", .id = .win_min },
                .{ .l = "\u{2261}", .id = .menu_app },
                .{ .l = "\u{25e7}", .id = .sidebar_toggle },
            };
            for (row) |r| {
                if (r.id == .sidebar_toggle and !(sidebarStyle(app) and tabs_shown)) break;
                button(app, b, in, &pal, .{ .x = x, .y = y, .w = box, .h = box }, r.l, r.id, 0);
                x += step;
            }
        }
    }

    // A tab being moved: the line where it would land.
    if (st.tab_drag) |d| if (d.reorder and tabs.n != 0 and !tornOff(app, d.at)) {
        const along = if (sidebarStyle(app)) d.at[1] else d.at[0];
        const idx = dropIndex(&tabs, along);
        const pos = if (idx < tabs.n) tabs.starts[idx] else tabs.ends[tabs.n - 1];
        if (sidebarStyle(app)) {
            const w = sidebarWidthPt(app) * scale;
            b.rect(.{ .x = if (sidebarRight(app)) in.win_w - w else 0, .y = pos - scale, .w = w, .h = 2 * scale }, pal.text_selected);
        } else {
            b.rect(.{ .x = pos - scale, .y = 0, .w = 2 * scale, .h = header_h }, pal.text_selected);
        }
    };

    // The open menu, over everything.
    switch (st.menu) {
        .none => {},
        .app => menuBox(app, b, in, &pal, &.{ "New Session", "About Zonvie", "Quit" }, &.{ Item.new_session, Item.about, Item.quit }),
        .tabs => {
            var labels: [ui_state.tab_cap + 2][]const u8 = undefined;
            var items: [ui_state.tab_cap + 2]i32 = undefined;
            labels[0] = "New Tab";
            items[0] = Item.new_tab;
            labels[1] = "Close Tab";
            items[1] = Item.close_tab;
            var n: usize = 2;
            for (in.ui.tabs[0..in.ui.tab_count], 0..) |*t, i| {
                labels[n] = if (t.name.len == 0) "[No Name]" else t.name.text();
                items[n] = Item.select_tab_base + @as(i32, @intCast(i));
                n += 1;
            }
            menuBox(app, b, in, &pal, labels[0..n], items[0..n]);
        },
    }
    return tabs;
}

/// The insertion index a drop at `along` (px along the strip) names: before
/// the first tab whose middle lies past it.
fn dropIndex(tabs: *const TabExtents, along: i32) u32 {
    for (0..tabs.n) |i| {
        if (along < @divTrunc(tabs.starts[i] + tabs.ends[i], 2)) return @intCast(i);
    }
    return @intCast(tabs.n);
}

// =========================================================================
// Pointer
// =========================================================================

fn command(app: *App, cmd: []const u8) void {
    const cp = app.corep orelse return;
    core.zonvie_core_send_command(cp, cmd.ptr, cmd.len);
}

fn tabCommand(app: *App, comptime fmt: []const u8, index: i32) void {
    var buf: [32]u8 = undefined;
    command(app, std.fmt.bufPrint(&buf, fmt, .{index + 1}) catch return);
}

/// A press on one of the chrome's regions, at (x, y) window px. `middle`: a
/// middle press, which closes a tab.
pub fn press(app: *App, hit: ui_layer.Hit, x: i32, y: i32, left: bool, middle: bool) void {
    const st = &app.chrome;
    const id: Id = @enumFromInt(hit.id);
    if (middle) {
        if (id == .tab) tabCommand(app, "{d}tabclose", hit.arg);
        return;
    }
    if (!left) return;
    const scale: i32 = @max(1, @as(i32, @intFromFloat(app.scale)));
    switch (id) {
        .drag_area => {
            // A second press within the double-click time maximizes.
            const now = clock.nowNs();
            if (now - st.last_drag_press_ns < 400 * std.time.ns_per_ms) {
                st.last_drag_press_ns = 0;
                seam.window.toggleMaximize();
            } else {
                st.last_drag_press_ns = now;
                seam.window.beginMove();
            }
        },
        .win_close => seam.window.closeWindow(),
        .win_max => seam.window.toggleMaximize(),
        .win_min => seam.window.minimize(),
        .tab => {
            tabCommand(app, "{d}tabnext", hit.arg);
            st.tab_drag = .{ .from = @intCast(hit.arg), .start = .{ x, y } };
        },
        .tab_close => tabCommand(app, "{d}tabclose", hit.arg),
        .tab_new => command(app, "tabnew"),
        .sidebar_toggle => {
            st.sidebar_shown = !st.sidebar_shown;
            seam.window.relayout();
        },
        .sidebar_handle => st.handle_drag = .{ .from_w = sidebarWidthPt(app), .from_x = x },
        .menu_app, .menu_tabs => {
            const want: Menu = if (id == .menu_app) .app else .tabs;
            st.menu = if (st.menu == want) .none else want;
            st.menu_at = .{ hit.rect.x, hit.rect.y + hit.rect.h + scale };
        },
        .menu_backdrop => st.menu = .none,
        .menu_item => {
            st.menu = .none;
            switch (hit.arg) {
                Item.new_session => seam.window.openNewSession(),
                Item.about => seam.window.showAbout(),
                Item.quit => seam.window.quitApp(),
                Item.new_tab => command(app, "tabnew"),
                Item.close_tab => command(app, "tabclose"),
                else => if (hit.arg >= Item.select_tab_base) tabCommand(app, "{d}tabnext", hit.arg - Item.select_tab_base),
            }
        },
        _ => {},
    }
    seam.window.rebuildChrome();
}

/// The pointer moved to (x, y) window px. Returns whether the chrome holds
/// a press of its own, so the editor under it gets nothing.
pub fn motion(app: *App, x: i32, y: i32, hit: ?ui_layer.Hit) bool {
    const st = &app.chrome;
    const scale: i32 = @max(1, @as(i32, @intFromFloat(app.scale)));
    if (st.handle_drag) |d| {
        // The handle follows the pointer's whole travel, within the bounds
        // every frontend gives a width drag.
        const dx = @divTrunc(x - d.from_x, scale);
        const win_w_pt: i32 = @divTrunc(@as(i32, @intCast(app.win_w_px)), scale);
        const w: i32 = @intCast(rules.clampSidebarWidth(d.from_w + (if (sidebarRight(app)) -dx else dx), win_w_pt));
        if (w != sidebarWidthPt(app)) {
            st.sidebar_w_pt = w;
            seam.window.relayout();
        }
        return true;
    }
    if (st.tab_drag) |*d| {
        if (!d.reorder and @abs(x - d.start[0]) < drag_threshold_px * scale and @abs(y - d.start[1]) < drag_threshold_px * scale) return true;
        d.reorder = true;
        d.at = .{ x, y };
        seam.window.rebuildChrome();
        return true;
    }
    const same = if (st.hot) |h| (if (hit) |n| h.id == n.id and h.arg == n.arg else false) else hit == null;
    if (!same) {
        st.hot = hit;
        seam.window.rebuildChrome();
    }
    // Captionless: the pointer resting in the top band reveals the window
    // buttons and the drag bar; leaving it hides them again.
    if (plan(app.titlebarLayout()).header == .captionless) revealPointer(app, y >= 0 and y < band_pt * scale);
    return false;
}

fn nowMs() u64 {
    return @intCast(@divTrunc(clock.nowNs(), std.time.ns_per_ms));
}

/// The pointer is in the top band, or not (it may have left the window).
/// An open menu hangs from the bar, which keeps what it has meanwhile, as
/// it does over a caption button (rules.DragBar.onPointer).
fn revealPointer(app: *App, in_band: bool) void {
    const st = &app.chrome;
    st.pointer_in_band = in_band;
    applyReveal(app, st.drag_bar.onPointer(in_band, st.menu != .none, true, nowMs()));
}

/// Takes a step of the reveal's state machine and runs the timer it asks for.
fn applyReveal(app: *App, step: rules.DragBar.Step) void {
    const st = &app.chrome;
    const was = st.drag_bar.revealed;
    st.drag_bar = step.next;
    if (step.timer != .keep and st.reveal_timer != 0) {
        _ = glib.g_source_remove(st.reveal_timer);
        st.reveal_timer = 0;
    }
    if (step.timer == .set) st.reveal_timer = glib.g_timeout_add(rules.DragBar.reveal_ms, &onReveal, app);
    if (was != st.drag_bar.revealed) {
        // What the GUI harness reads the reveal from.
        applog.appLog("[drag_bar] revealed={}\n", .{st.drag_bar.revealed});
        seam.window.rebuildChrome();
    }
}

fn onReveal(data: ?*anyopaque) callconv(.c) c_int {
    const app: *App = @ptrCast(@alignCast(data.?));
    const st = &app.chrome;
    const step = st.drag_bar.onTimer(st.pointer_in_band, true, nowMs());
    // A fire the state calls stale leaves the rest pending: the source repeats.
    if (step.timer == .keep and step.next.timer_armed) return 1;
    // The source ends with this return: nothing left to remove.
    st.reveal_timer = 0;
    applyReveal(app, step);
    return 0;
}

/// The pointer left the window.
pub fn leave(app: *App) void {
    if (plan(app.titlebarLayout()).header == .captionless) revealPointer(app, false);
    if (app.chrome.hot != null) {
        app.chrome.hot = null;
        seam.window.rebuildChrome();
    }
}

/// The left button was let go. Returns whether the chrome held the press.
pub fn release(app: *App) bool {
    const st = &app.chrome;
    if (st.handle_drag != null) {
        st.handle_drag = null;
        return true;
    }
    const d = st.tab_drag orelse return false;
    st.tab_drag = null;
    if (d.reorder) {
        if (app.corep) |cp| {
            const side = sidebarStyle(app);
            if (tornOff(app, d.at)) {
                // Let go away from the strip: the tab's window becomes an
                // external one (refused by Neovim for a tab with a split).
                core.zonvie_core_externalize_tab(cp, d.from);
            } else {
                // Selects the dragged tab and moves it in one command;
                // nothing for a drop onto its own slot.
                _ = core.zonvie_core_tab_move(cp, d.from, dropIndex(&st.tabs, if (side) d.at[1] else d.at[0]), @intCast(st.tabs.n));
            }
        }
        seam.window.rebuildChrome();
    }
    return true;
}

/// The drop point `at` (window px) is off the tab strip by more than
/// `tear_off_pt` across it.
fn tornOff(app: *App, at: [2]i32) bool {
    const scale: i32 = @max(1, @as(i32, @intFromFloat(app.scale)));
    const far = tear_off_pt * scale;
    if (!sidebarStyle(app)) return at[1] > header_pt * scale + far;
    const w = sidebarWidthPt(app) * scale;
    if (sidebarRight(app)) return at[0] < @as(i32, @intCast(app.win_w_px)) - w - far;
    return at[0] > w + far;
}

/// Runs the spinner while some agent works. Called with each build's state.
pub fn updateSpinner(app: *App, working: bool) void {
    const st = &app.chrome;
    if (working and st.spinner_timer == 0) {
        st.spinner_timer = glib.g_timeout_add(spinner_interval_ms, &onSpinner, app);
    } else if (!working and st.spinner_timer != 0) {
        _ = glib.g_source_remove(st.spinner_timer);
        st.spinner_timer = 0;
    }
}

fn onSpinner(data: ?*anyopaque) callconv(.c) c_int {
    const app: *App = @ptrCast(@alignCast(data.?));
    app.chrome.spinner_frame +%= 1;
    seam.window.rebuildChrome();
    return 1;
}

test "a drop names the slot before the first tab whose middle lies past it" {
    var st: TabExtents = .{};
    st.add(0, 100);
    st.add(100, 200);
    st.add(200, 300);
    try std.testing.expectEqual(@as(u32, 0), dropIndex(&st, -5));
    try std.testing.expectEqual(@as(u32, 0), dropIndex(&st, 49));
    try std.testing.expectEqual(@as(u32, 1), dropIndex(&st, 50));
    try std.testing.expectEqual(@as(u32, 2), dropIndex(&st, 199));
    try std.testing.expectEqual(@as(u32, 3), dropIndex(&st, 250));
    try std.testing.expectEqual(@as(u32, 3), dropIndex(&st, 10_000));
}

test "the indicator spins only while an agent works" {
    try std.testing.expectEqualStrings("", indicatorGlyph(0, 3));
    try std.testing.expectEqualStrings(indicatorGlyph(1, 0), indicatorGlyph(1, 5));
    try std.testing.expect(!std.mem.eql(u8, indicatorGlyph(2, 0), indicatorGlyph(2, 1)));
    try std.testing.expectEqualStrings(indicatorGlyph(3, 0), indicatorGlyph(3, braille_frames.len));
}
