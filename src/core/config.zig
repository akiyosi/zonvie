const std = @import("std");
const builtin = @import("builtin");
const toml = @import("toml");
const redraw_handler = @import("redraw_handler.zig");
const clock = @import("clock.zig");
const msg_route = @import("msg_route.zig");

/// Message routing lives in msg_route.zig. Re-exported here because the
/// config surface and every existing call site refers to `config.MsgEvent`
/// and friends.
pub const MsgEvent = msg_route.MsgEvent;
pub const MsgViewType = msg_route.MsgViewType;
pub const MsgLevel = msg_route.MsgLevel;
pub const MsgFilter = msg_route.MsgFilter;
pub const MsgRoute = msg_route.MsgRoute;
pub const RouteOpts = msg_route.RouteOpts;
pub const RouteResult = msg_route.RouteResult;
pub const ViewSettings = msg_route.ViewSettings;
pub const isReturnPrompt = msg_route.isReturnPrompt;
pub const isInteractivePrompt = msg_route.isInteractivePrompt;
pub const MsgTone = msg_route.MsgTone;
pub const toneForKind = msg_route.toneForKind;

fn levelFromString(s: []const u8) ?MsgLevel {
    if (std.mem.eql(u8, s, "info")) return .info;
    if (std.mem.eql(u8, s, "warn")) return .warn;
    if (std.mem.eql(u8, s, "error")) return .err;
    return null;
}

/// Position anchor for message views
pub const MsgPosition = enum {
    display, // Display-based, independent of Neovim window
    window, // Neovim window-based (main or external window)
    grid, // Grid-based (current cursor grid)

    pub fn fromString(s: []const u8) ?MsgPosition {
        if (std.mem.eql(u8, s, "display")) return .display;
        if (std.mem.eql(u8, s, "window")) return .window;
        if (std.mem.eql(u8, s, "grid")) return .grid;
        return null;
    }
};

// Atlas size limits (shared between TOML parser and C API setter)
pub const atlas_size_min: u32 = 1024;
pub const atlas_size_max: u32 = 4096;
pub const atlas_size_default: u32 = 2048;

// Glyph cache size limits, shared by the TOML parser and Core.setGlyphCacheSize
// so both entry points agree. Upper bounds matter as much as lower ones here:
// these sizes reach a u32 -> i32 cast on the way out over the C ABI, and they
// size two heap tables each, so an unclamped value from config.toml is a
// startup crash or a multi-gigabyte allocation rather than a bad setting.
pub const glyph_cache_ascii_min: u32 = 128;
// 128 ASCII codepoints x 4 style combinations. Entries past that are
// allocated but never addressed -- see the cache_key bound in flush.zig.
pub const glyph_cache_ascii_max: u32 = 512;
pub const glyph_cache_non_ascii_min: u32 = 64;
// 16x the default, ~29MB across this and the same-sized by-ID table.
pub const glyph_cache_non_ascii_max: u32 = 262144;

/// Post-process insertion point for user-supplied custom shaders.
pub const ShaderPostProcess = enum(u8) {
    after_bloom = 0, // custom shader runs after bloom composite (default)
    before_bloom = 1, // custom shader runs before bloom
    replace_bloom = 2, // skip bloom entirely, only run custom shader

    pub fn fromString(s: []const u8) ?ShaderPostProcess {
        if (std.mem.eql(u8, s, "after_bloom")) return .after_bloom;
        if (std.mem.eql(u8, s, "before_bloom")) return .before_bloom;
        if (std.mem.eql(u8, s, "replace_bloom")) return .replace_bloom;
        return null;
    }
};

/// Zonvie configuration (nested structure for compatibility with existing code)
pub const Config = struct {
    neovim: NeovimConfig = .{},
    font: FontConfig = .{},
    window: WindowConfig = .{},
    scrollbar: ScrollbarConfig = .{},
    scroll: ScrollConfig = .{},
    cmdline: CmdlineConfig = .{},
    popup: PopupConfig = .{},
    messages: MessagesConfig = .{},
    tabline: TablineConfig = .{},
    windows: WindowsConfig = .{},
    log: LogConfig = .{},
    performance: PerformanceConfig = .{},
    shaders: ShaderConfig = .{},
    input: InputConfig = .{},
    server: ServerConfig = .{},

    // Internal state
    alloc: ?std.mem.Allocator = null,
    routes_allocated: bool = false,
    shader_paths_allocated: bool = false,
    parse_error: ?[]const u8 = null,

    pub const NeovimConfig = struct {
        path: []const u8 = "nvim",
        wsl: bool = false,
        wsl_distro: ?[]const u8 = null,
        ssh: bool = false,
        ssh_host: ?[]const u8 = null,
        ssh_port: ?u16 = null,
        ssh_identity: ?[]const u8 = null,
    };

    pub const FontConfig = struct {
        // Default mirrors nvim's DFLT_GFN (src/nvim/option_vars.h) so that
        // when [font] family is unset, the GUI's logical default matches
        // nvim v0.12+'s built-in `guifont` default. The string is a
        // comma-separated fallback list using guifont syntax (escape
        // commas with `\\`, per-entry size with `:hN`).
        family: []const u8 = switch (builtin.os.tag) {
            .macos => "SF Mono,Menlo,Monaco,Courier New,monospace",
            .windows => "Cascadia Code,Cascadia Mono,Consolas,Courier New,monospace",
            .linux => "Source Code Pro,DejaVu Sans Mono,Courier New,monospace",
            else => "DejaVu Sans Mono,Courier New,monospace",
        },
        // What a guifont entry without `:hN` gets, on every platform: with
        // the family above, the font a config-less start loads is the one
        // Neovim's default guifont names at attach, and nothing reloads.
        size: f32 = redraw_handler.guifont_default_pt,
        linespace: i32 = 0,
        // Whether the user explicitly set the value in config.toml. When true,
        // the frontend should prefer config over nvim's default `guifont`
        // (which nvim sends at ui_attach even when the user hasn't set it).
        family_explicit: bool = false,
        size_explicit: bool = false,
    };

    pub const WindowConfig = struct {
        opacity: f32 = if (builtin.os.tag == .macos) 0.5 else 1.0,
        blur: bool = if (builtin.os.tag == .macos) true else false,
        // 0..100. 0 keeps the translucent window but applies no backdrop
        // blur (used to separate blur cost from translucency cost).
        blur_radius: i32 = 20,
        /// What each value yields depends on where the tabline sits; see
        /// `TitlebarLayout`.
        titlebar_style: TitlebarStyle = .native,
        /// What the main window's editor card holds; see `splitIslands`.
        island_mode: IslandMode = .editor,

        /// Every split window of the main window in a card of its own
        /// (src/core/split_islands.zig). Only a unified titlebar draws it;
        /// any other style keeps the one editor card, or none.
        pub fn splitIslands(self: WindowConfig) bool {
            return self.island_mode == .split and self.titlebar_style == .unified;
        }
    };

    /// `[window] island_mode`: one card round the whole editor, or one per
    /// split window.
    pub const IslandMode = enum(u8) {
        editor = 0,
        split = 1,
    };

    pub const TitlebarStyle = enum(u8) {
        native = 0,
        hidden = 1,
        unified = 2,

        /// Chrome the frontend draws in the caption area (titlebar tabs, a
        /// self-drawn band) takes the editor's default bg rather than the
        /// system caption colour.
        pub fn paintsEditorBg(self: TitlebarStyle) bool {
            return switch (self) {
                .native => false,
                .hidden, .unified => true,
            };
        }
    };

    /// Where the tabline sits, as far as the titlebar is concerned. `other`
    /// is a menu, no ext_tabline, or an external window.
    pub const TablinePlacement = enum { titlebar, sidebar, other };

    /// The window chrome one `TitlebarStyle` yields with one tabline
    /// placement. Every frontend follows this table; macOS mirrors it as
    /// `TitlebarLayout` in macos/Sources/UI/TabBarView.swift, Linux maps it
    /// to the chrome it draws in linux/chrome.zig `plan`.
    ///
    ///                 native          hidden              unified
    ///   titlebar      tabs, card      tabs, editor bg     tabs on ground, card
    ///   sidebar       native, card    captionless         title band, card
    ///   other         native, card    captionless         title band, card
    pub const TitlebarLayout = struct {
        style: TitlebarStyle,
        tabline: TablinePlacement,

        /// The main window draws its grid in a rounded card on a ground
        /// colour. A hidden titlebar keeps the editor edge to edge.
        pub fn island(self: TitlebarLayout) bool {
            return switch (self.style) {
                .native, .unified => true,
                .hidden => false,
            };
        }

        /// No caption band: the editor reaches the window top, the window
        /// buttons show only while the pointer is in the top band, and
        /// resting there reveals a drag bar. Titlebar tabs keep their band.
        pub fn captionless(self: TitlebarLayout) bool {
            return switch (self.style) {
                .native, .unified => false,
                .hidden => self.tabline != .titlebar,
            };
        }

        /// A self-drawn band with the title in the editor's colours; the
        /// editor starts below it and a sidebar still reaches the top.
        pub fn titleBand(self: TitlebarLayout) bool {
            return switch (self.style) {
                .native, .hidden => false,
                .unified => self.tabline != .titlebar,
            };
        }

        /// The frontend draws the band in place of the native caption.
        pub fn drawsBand(self: TitlebarLayout) bool {
            return self.captionless() or self.titleBand();
        }

        /// The native caption is gone: titlebar tabs or a drawn band hold it.
        pub fn removesNativeCaption(self: TitlebarLayout) bool {
            return self.tabline == .titlebar or self.drawsBand();
        }

        /// The editor's grid starts below the top band (tabs or title band).
        pub fn editorBelowBand(self: TitlebarLayout) bool {
            return self.tabline == .titlebar or self.titleBand();
        }
    };

    pub const ScrollbarLayout = enum(u8) { overlay = 0, column = 1 };

    pub const ScrollbarConfig = struct {
        enabled: bool = true,
        show_mode: []const u8 = "scroll",
        opacity: f32 = 0.7,
        delay: f32 = 1.0,
        /// `column` reserves a strip beside the grid for the bar; `overlay`
        /// draws it over the rightmost cells.
        layout: ScrollbarLayout = .overlay,

        pub fn hasMode(self: ScrollbarConfig, mode: []const u8) bool {
            var it = std.mem.splitScalar(u8, self.show_mode, ',');
            while (it.next()) |part| {
                const trimmed = std.mem.trim(u8, part, " \t");
                if (std.mem.eql(u8, trimmed, mode)) return true;
            }
            return false;
        }

        pub fn isAlways(self: ScrollbarConfig) bool {
            return self.hasMode("always");
        }

        pub fn isHover(self: ScrollbarConfig) bool {
            return self.hasMode("hover");
        }

        pub fn isScroll(self: ScrollbarConfig) bool {
            return self.hasMode("scroll");
        }

        /// Whether the bar owns a strip of its own beside the grid.
        pub fn isColumn(self: ScrollbarConfig) bool {
            return self.enabled and self.layout == .column;
        }
    };

    pub const CmdlineConfig = struct {
        external: bool = false,
        /// Show a "copy content" button on the external cmdline window.
        copy_button: bool = true,
    };

    pub const PopupConfig = struct {
        external: bool = false,
    };

    pub const MsgPosConfig = struct {
        ext_float: MsgPosition = .window,
        mini: MsgPosition = .grid,
    };

    pub const MessagesConfig = struct {
        external: bool = false,
        /// Show a "copy content" button on the ext-float message windows
        /// (msg_show and msg_history).
        copy_button: bool = true,
        msg_pos: MsgPosConfig = .{},
        /// User-declared routes only. They are consulted BEFORE the built-in
        /// defaults (msg_route.defaultRoutes) and never replace them, so an
        /// empty list means "defaults only", not "nothing is displayed".
        routes: []const MsgRoute = &.{},
        /// Named view settings the default routes read, so the common
        /// retargeting cases need no routes at all.
        views: ViewSettings = .{},
    };

    pub const TablineConfig = struct {
        external: bool = false,
        style: []const u8 = "titlebar",
        sidebar_position: []const u8 = "left",
        sidebar_width: u32 = 200,
        // AI-agent status: per-tab indicator icon and completion OS notification.
        agent_indicator: bool = true,
        agent_notification: bool = true,
        cards: bool = true,
        card_provider: bool = false,
    };

    pub const WindowsConfig = struct {
        external: bool = false,
    };

    pub const LogConfig = struct {
        enabled: bool = false,
        path: ?[]const u8 = null,
        // When true, only [perf...] tagged lines reach the on_log callback.
        // Lets users profile hot paths without the noise of debug logs.
        perf_only: bool = false,
        // Scroll-pipeline analysis mode: [perf...] plus [scroll_debug] lines
        // only. Takes precedence over perf_only when both are set.
        scroll_only: bool = false,
        // Verbose tier: also emit the highest-frequency per-row / per-glyph
        // lines ([perf] row_mode / row_mode_post, [shape_dump], [glyph_quad]).
        // Off by default because their formatting + I/O cost is heavy enough
        // to perturb the measured pipeline (measured ~1-2ms per flush).
        verbose: bool = false,
    };

    pub const PerformanceConfig = struct {
        glyph_cache_ascii_size: u32 = 512,
        // NOTE: default must match nvim_core.zig glyph_cache_non_ascii_size,
        // which documents why a screenful of CJK needs this much.
        glyph_cache_non_ascii_size: u32 = 16384,
        hl_cache_size: u32 = 2048, // NOTE: default must match nvim_core.zig hl_cache_size
        shape_cache_size: u32 = 4096,
        atlas_size: u32 = atlas_size_default,
        /// Linux only: what paces the main window's frames.
        frame_pacing: FramePacing = .callback,
    };

    /// Linux only. `callback`: the compositor's frame callback paces each
    /// frame. `adaptive` (experimental): a frame is drawn as soon as the
    /// one before is shown (wp_presentation), and the frame callback takes
    /// over while frames keep missing their vblank.
    pub const FramePacing = enum(u8) {
        callback = 0,
        adaptive = 1,

        pub fn fromString(s: []const u8) ?FramePacing {
            if (std.mem.eql(u8, s, "callback")) return .callback;
            if (std.mem.eql(u8, s, "adaptive")) return .adaptive;
            return null;
        }
    };

    /// 0=both, 1=none, 2=only_left, 3=only_right
    pub const OptionAsMeta = enum(u8) { both = 0, none = 1, only_left = 2, only_right = 3 };

    /// How IME preedit (composition) text is displayed.
    /// overlay: frontend draws a floating overlay on top of the grid (default).
    /// extmark (config value "inline"): core inserts the preedit as an inline virt_text extmark in the
    ///   buffer, so trailing text shifts right as it would after commit.
    ///   Falls back to overlay outside insert/replace modes (e.g. cmdline).
    pub const PreeditMode = enum(u8) { overlay = 0, extmark = 1 };

    pub const LargeJumpBehavior = @import("scroll_ease.zig").LargeJumpBehavior;

    pub const ScrollConfig = struct {
        /// Ease the rows a key, the wheel or a command scrolls. On macOS and
        /// Linux a trackpad gesture follows the finger either way.
        animation: bool = true,
        large_jump_behavior: LargeJumpBehavior = .snap,
    };

    pub const InputConfig = struct {
        /// Swap the `:` and `;` keys at the frontend input layer. Applies to
        /// single keypresses only (paste/IME commits are unaffected).
        swap_colon_semicolon: bool = false,
        option_as_meta: OptionAsMeta = .both,
        ime_disable_on_activate: bool = false,
        ime_disable_on_modechange: bool = false,
        ime_preedit_mode: PreeditMode = .overlay,
    };

    pub const ShaderConfig = struct {
        /// Enable custom post-process shader chain.
        enabled: bool = false,
        /// Ordered list of GLSL shader file paths (Shadertoy / Ghostty compatible).
        /// Each pass receives the previous pass output as iChannel0.
        paths: []const []const u8 = &.{},
        /// Where the custom shader chain inserts relative to bloom.
        post_process: ShaderPostProcess = .after_bloom,
        /// Preserve the terminal's alpha through the shadertoy bridge instead of
        /// forcing output alpha to 1. Lets window transparency/blur show through
        /// a custom shader (default false = shader-opaque, matching Ghostty).
        preserve_alpha: bool = false,
    };

    pub const ServerConfig = struct {
        /// Single-instance mode: route files opened via a second `zonvie <file>`
        /// invocation to the already-running instance. Windows and Linux (macOS
        /// gets single-instance behavior from the OS launch services).
        single_instance: bool = false,
        /// How a routed file is shown in the running instance: "tab" opens a
        /// new tab (`:tab drop`), "current" replaces the current window
        /// (`:drop`). On macOS this governs Finder-routed file opens; on
        /// Windows it governs files forwarded to the running instance. Files
        /// passed as command-line arguments at startup are opened by Neovim's
        /// own argument handling and are unaffected.
        open_mode: []const u8 = "tab",
        /// Close button hides the window to the notification area (system
        /// tray) instead of quitting; Neovim keeps running, so the instance
        /// stays resident (and reusable via single_instance). Windows and Linux
        /// (a StatusNotifierItem there); macOS does not consume it.
        close_to_tray: bool = false,
    };

    const Self = @This();

    /// Load configuration from TOML file
    pub fn loadFromPath(alloc: std.mem.Allocator, config_path: []const u8) Self {
        var config = Self{ .alloc = alloc };

        const io = clock.io();
        const file = std.Io.Dir.openFileAbsolute(io, config_path, .{}) catch return config;
        defer file.close(io);

        var read_buf: [4096]u8 = undefined;
        var file_reader = file.reader(io, &read_buf);
        const content = file_reader.interface.allocRemaining(alloc, .limited(1024 * 1024)) catch return config;
        defer alloc.free(content);

        config.parseToml(content) catch {
            return config;
        };

        return config;
    }

    /// Parse TOML content using toml library
    pub fn parseToml(self: *Self, content: []const u8) !void {
        const alloc = self.alloc orelse return;

        var parser = toml.Parser(TomlConfig).init(alloc);
        defer parser.deinit();

        const result = parser.parseString(content) catch |err| {
            // Extract position info from zig-toml's error_info
            if (parser.error_info) |info| {
                switch (info) {
                    .parse => |pos| {
                        self.parse_error = std.fmt.allocPrint(
                            alloc,
                            "config.toml: TOML syntax error at line {d}, column {d}",
                            .{ pos.line, pos.pos },
                        ) catch null;
                    },
                    .struct_mapping => {
                        self.parse_error = std.fmt.allocPrint(
                            alloc,
                            "config.toml: unknown field in config",
                            .{},
                        ) catch null;
                    },
                }
            } else {
                self.parse_error = std.fmt.allocPrint(
                    alloc,
                    "config.toml: parse error ({s})",
                    .{@errorName(err)},
                ) catch null;
            }
            return err;
        };
        defer result.deinit();

        const cfg = result.value;

        // Apply parsed values
        if (cfg.neovim) |n| {
            if (n.path) |p| self.neovim.path = alloc.dupe(u8, p) catch self.neovim.path;
            if (n.wsl) |w| self.neovim.wsl = w;
            if (n.wsl_distro) |d| self.neovim.wsl_distro = alloc.dupe(u8, d) catch null;
            if (n.ssh) |s| self.neovim.ssh = s;
            if (n.ssh_host) |h| self.neovim.ssh_host = alloc.dupe(u8, h) catch null;
            if (n.ssh_port) |p| self.neovim.ssh_port = p;
            if (n.ssh_identity) |i| self.neovim.ssh_identity = alloc.dupe(u8, i) catch null;
        }

        if (cfg.font) |f| {
            if (f.family) |fam| {
                self.font.family = alloc.dupe(u8, fam) catch self.font.family;
                self.font.family_explicit = true;
            }
            if (f.size) |s| {
                self.font.size = s;
                self.font.size_explicit = true;
            }
            if (f.linespace) |l| self.font.linespace = l;
        }

        if (cfg.window) |w| {
            if (w.opacity) |o| self.window.opacity = @max(0.0, @min(1.0, o));
            if (w.blur) |b| self.window.blur = b;
            if (w.blur_radius) |r| self.window.blur_radius = @max(0, @min(100, r));
            if (w.titlebar_style) |v| {
                if (std.mem.eql(u8, v, "native")) {
                    self.window.titlebar_style = .native;
                } else if (std.mem.eql(u8, v, "hidden") or std.mem.eql(u8, v, "transparent")) {
                    // "transparent" is the value's former name.
                    self.window.titlebar_style = .hidden;
                } else if (std.mem.eql(u8, v, "unified")) {
                    self.window.titlebar_style = .unified;
                }
            }
            if (w.island_mode) |v| {
                if (std.mem.eql(u8, v, "editor")) {
                    self.window.island_mode = .editor;
                } else if (std.mem.eql(u8, v, "split")) {
                    self.window.island_mode = .split;
                }
            }
        }

        if (cfg.scrollbar) |s| {
            if (s.enabled) |e| self.scrollbar.enabled = e;
            if (s.show_mode) |m| self.scrollbar.show_mode = alloc.dupe(u8, m) catch self.scrollbar.show_mode;
            if (s.opacity) |o| self.scrollbar.opacity = @max(0.0, @min(1.0, o));
            if (s.delay) |d| self.scrollbar.delay = @max(0.1, @min(10.0, d));
            if (s.layout) |v| {
                if (std.mem.eql(u8, v, "overlay")) {
                    self.scrollbar.layout = .overlay;
                } else if (std.mem.eql(u8, v, "column")) {
                    self.scrollbar.layout = .column;
                }
            }
        }

        if (cfg.scroll) |s| {
            if (s.animation) |b| self.scroll.animation = b;
            if (s.large_jump_behavior) |v| {
                if (std.mem.eql(u8, v, "snap")) {
                    self.scroll.large_jump_behavior = .snap;
                } else if (std.mem.eql(u8, v, "partial")) {
                    self.scroll.large_jump_behavior = .partial;
                }
            }
        }

        if (cfg.cmdline) |cmd| {
            if (cmd.external) |e| self.cmdline.external = e;
            if (cmd.copy_button) |b| self.cmdline.copy_button = b;
        }

        if (cfg.popup) |p| {
            if (p.external) |e| self.popup.external = e;
        }

        if (cfg.messages) |m| {
            if (m.external) |e| self.messages.external = e;
            if (m.copy_button) |b| self.messages.copy_button = b;

            // Parse msg_pos
            if (m.msg_pos) |pos| {
                if (pos.@"ext-float") |ef| {
                    if (MsgPosition.fromString(ef)) |p| self.messages.msg_pos.ext_float = p;
                }
                if (pos.mini) |mi| {
                    if (MsgPosition.fromString(mi)) |p| self.messages.msg_pos.mini = p;
                }
            }

            // Parse named view settings. These retarget the built-in default
            // routes, which is what most users want instead of writing routes.
            if (m.view) |v| {
                if (MsgViewType.fromString(v)) |vt| self.messages.views.view = vt;
            }
            if (m.view_error) |v| {
                if (MsgViewType.fromString(v)) |vt| self.messages.views.view_error = vt;
            }
            if (m.view_warn) |v| {
                if (MsgViewType.fromString(v)) |vt| self.messages.views.view_warn = vt;
            }
            if (m.view_history) |v| {
                if (MsgViewType.fromString(v)) |vt| self.messages.views.view_history = vt;
            }
            if (m.view_search) |v| {
                if (MsgViewType.fromString(v)) |vt| self.messages.views.view_search = vt;
            }

            // Parse routes. Every field is optional: an absent field matches
            // anything, so a route with only `kind` applies across events.
            // These are prepended to the defaults, never a replacement.
            if (m.routes) |routes| {
                var route_list: std.ArrayList(MsgRoute) = .empty;
                for (routes) |r| {
                    // An unparseable event would silently widen the filter to
                    // "all events", so drop the whole route instead.
                    var event: ?MsgEvent = null;
                    if (r.event) |event_str| {
                        event = MsgEvent.fromString(event_str) orelse continue;
                    }
                    var level: ?MsgLevel = null;
                    if (r.level) |level_str| {
                        level = levelFromString(level_str) orelse continue;
                    }
                    const view = if (r.view) |v| MsgViewType.fromString(v) orelse .ext_float else .ext_float;

                    // Parse kinds array
                    var kinds: ?[]const []const u8 = null;
                    if (r.kind) |kind_arr| {
                        var kinds_list: std.ArrayList([]const u8) = .empty;
                        for (kind_arr) |k| {
                            const duped = alloc.dupe(u8, k) catch continue;
                            kinds_list.append(alloc, duped) catch {
                                alloc.free(duped);
                                continue;
                            };
                        }
                        if (kinds_list.toOwnedSlice(alloc)) |slice| {
                            kinds = slice;
                        } else |_| {
                            for (kinds_list.items) |k_str| alloc.free(k_str);
                            kinds_list.deinit(alloc);
                        }
                    }

                    route_list.append(alloc, .{
                        .filter = .{
                            .event = event,
                            .kinds = kinds,
                            .min_height = r.min_height,
                            .max_height = r.max_height,
                            .level = level,
                        },
                        .view = view,
                        .opts = .{
                            .skip = r.skip orelse false,
                            .timeout = r.timeout,
                            .enter = r.enter,
                        },
                    }) catch {
                        if (kinds) |ks| {
                            for (ks) |k_str| alloc.free(k_str);
                            alloc.free(ks);
                        }
                        continue;
                    };
                }
                if (route_list.items.len > 0) {
                    if (route_list.toOwnedSlice(alloc)) |slice| {
                        self.messages.routes = slice;
                        self.routes_allocated = true;
                    } else |_| {
                        for (route_list.items) |route| {
                            if (route.filter.kinds) |ks| {
                                for (ks) |k_str| alloc.free(k_str);
                                alloc.free(ks);
                            }
                        }
                        route_list.deinit(alloc);
                    }
                }
            }
        }

        if (cfg.tabline) |t| {
            if (t.external) |e| self.tabline.external = e;
            if (t.style) |s| {
                if (std.mem.eql(u8, s, "titlebar") or std.mem.eql(u8, s, "menu") or std.mem.eql(u8, s, "sidebar")) {
                    self.tabline.style = alloc.dupe(u8, s) catch self.tabline.style;
                }
            }
            if (t.sidebar_position) |s| {
                if (std.mem.eql(u8, s, "left") or std.mem.eql(u8, s, "right")) {
                    self.tabline.sidebar_position = alloc.dupe(u8, s) catch self.tabline.sidebar_position;
                }
            }
            if (t.sidebar_width) |w| self.tabline.sidebar_width = @max(100, @min(500, w));
            if (t.agent_indicator) |b| self.tabline.agent_indicator = b;
            if (t.agent_notification) |b| self.tabline.agent_notification = b;
            if (t.cards) |b| self.tabline.cards = b;
            if (t.card_provider) |b| self.tabline.card_provider = b;
        }

        if (cfg.windows) |w| {
            if (w.external) |e| self.windows.external = e;
        }

        if (cfg.log) |l| {
            if (l.enabled) |e| self.log.enabled = e;
            if (l.path) |p| self.log.path = alloc.dupe(u8, p) catch null;
            if (l.perf_only) |po| self.log.perf_only = po;
            if (l.scroll_only) |so| self.log.scroll_only = so;
            if (l.verbose) |v| self.log.verbose = v;
        }

        if (cfg.performance) |p| {
            if (p.glyph_cache_ascii_size) |s| self.performance.glyph_cache_ascii_size = @max(glyph_cache_ascii_min, @min(glyph_cache_ascii_max, s));
            if (p.glyph_cache_non_ascii_size) |s| self.performance.glyph_cache_non_ascii_size = @max(glyph_cache_non_ascii_min, @min(glyph_cache_non_ascii_max, s));
            if (p.hl_cache_size) |s| self.performance.hl_cache_size = @max(64, @min(2048, s));
            if (p.shape_cache_size) |s| self.performance.shape_cache_size = @max(512, @min(65536, s));
            if (p.atlas_size) |s| self.performance.atlas_size = @max(atlas_size_min, @min(atlas_size_max, s));
            if (p.frame_pacing) |v| if (Config.FramePacing.fromString(v)) |fp| {
                self.performance.frame_pacing = fp;
            };
        }

        if (cfg.shaders) |s| {
            if (s.enabled) |e| self.shaders.enabled = e;
            if (s.preserve_alpha) |pa| self.shaders.preserve_alpha = pa;
            if (s.post_process) |pp| {
                if (ShaderPostProcess.fromString(pp)) |v| {
                    // Only `after_bloom` is currently wired up in the
                    // renderers. Accept the ABI-visible `before_bloom` /
                    // `replace_bloom` values but log a warning and fall
                    // back to `after_bloom` so shaders still run instead
                    // of silently disabling.
                    if (v != .after_bloom) {
                        std.debug.print(
                            "[config] [shaders] post_process = \"{s}\" is not implemented yet; falling back to \"after_bloom\"\n",
                            .{pp},
                        );
                        self.shaders.post_process = .after_bloom;
                    } else {
                        self.shaders.post_process = v;
                    }
                }
            }
            if (s.paths) |paths_in| {
                var list: std.ArrayList([]const u8) = .empty;
                for (paths_in) |p| {
                    const duped = alloc.dupe(u8, p) catch continue;
                    list.append(alloc, duped) catch {
                        alloc.free(duped);
                        continue;
                    };
                }
                if (list.items.len > 0) {
                    if (list.toOwnedSlice(alloc)) |slice| {
                        self.shaders.paths = slice;
                        self.shader_paths_allocated = true;
                    } else |_| {
                        for (list.items) |ps| alloc.free(ps);
                        list.deinit(alloc);
                    }
                }
            }
        }

        if (cfg.input) |i| {
            if (i.swap_colon_semicolon) |v| self.input.swap_colon_semicolon = v;
            if (i.option_as_meta) |v| {
                if (std.mem.eql(u8, v, "both")) {
                    self.input.option_as_meta = .both;
                } else if (std.mem.eql(u8, v, "none")) {
                    self.input.option_as_meta = .none;
                } else if (std.mem.eql(u8, v, "only_left")) {
                    self.input.option_as_meta = .only_left;
                } else if (std.mem.eql(u8, v, "only_right")) {
                    self.input.option_as_meta = .only_right;
                }
            }
            if (i.ime_disable_on_activate) |v| self.input.ime_disable_on_activate = v;
            if (i.ime_disable_on_modechange) |v| self.input.ime_disable_on_modechange = v;
            if (i.ime_preedit_mode) |v| {
                if (std.mem.eql(u8, v, "inline")) {
                    self.input.ime_preedit_mode = .extmark;
                } else if (std.mem.eql(u8, v, "overlay")) {
                    self.input.ime_preedit_mode = .overlay;
                }
            }
        }

        if (cfg.server) |s| {
            if (s.single_instance) |v| self.server.single_instance = v;
            if (s.close_to_tray) |t| self.server.close_to_tray = t;
            if (s.open_mode) |m| {
                // Only accept the two known modes; ignore anything else and
                // keep the default ("tab").
                if (std.mem.eql(u8, m, "tab") or std.mem.eql(u8, m, "current")) {
                    self.server.open_mode = alloc.dupe(u8, m) catch self.server.open_mode;
                }
            }
        }
    }

    /// Route a message to the appropriate view.
    /// line_count: number of lines in the message (used for min_height/max_height filters)
    pub fn routeMessage(self: *const Self, event: MsgEvent, kind: []const u8, line_count: u32) RouteResult {
        const router: msg_route.Router = .{
            .user_routes = self.messages.routes,
            .views = self.messages.views,
        };
        return router.route(event, kind, line_count);
    }

    /// Free allocated memory
    pub fn deinit(self: *Self) void {
        const alloc = self.alloc orelse return;

        // Default config for pointer comparison
        const default = Config{};

        // Free duplicated neovim strings
        if (self.neovim.path.ptr != default.neovim.path.ptr) {
            alloc.free(self.neovim.path);
        }
        if (self.neovim.wsl_distro) |s| {
            alloc.free(s);
        }
        if (self.neovim.ssh_host) |s| {
            alloc.free(s);
        }
        if (self.neovim.ssh_identity) |s| {
            alloc.free(s);
        }

        // Free duplicated font.family
        if (self.font.family.ptr != default.font.family.ptr) {
            alloc.free(self.font.family);
        }

        // Free duplicated scrollbar.show_mode
        if (self.scrollbar.show_mode.ptr != default.scrollbar.show_mode.ptr) {
            alloc.free(self.scrollbar.show_mode);
        }

        // Free duplicated tabline strings
        if (self.tabline.style.ptr != default.tabline.style.ptr) {
            alloc.free(self.tabline.style);
        }
        if (self.tabline.sidebar_position.ptr != default.tabline.sidebar_position.ptr) {
            alloc.free(self.tabline.sidebar_position);
        }

        // Free duplicated log.path
        if (self.log.path) |s| {
            alloc.free(s);
        }

        // Free duplicated server.open_mode
        if (self.server.open_mode.ptr != default.server.open_mode.ptr) {
            alloc.free(self.server.open_mode);
        }

        // Free parse error message
        if (self.parse_error) |e| {
            alloc.free(e);
        }

        // Free allocated routes
        if (self.routes_allocated) {
            for (self.messages.routes) |route| {
                if (route.filter.kinds) |kinds| {
                    for (kinds) |k| {
                        alloc.free(k);
                    }
                    alloc.free(kinds);
                }
            }
            alloc.free(self.messages.routes);
        }

        // Free allocated shader paths
        if (self.shader_paths_allocated) {
            for (self.shaders.paths) |p| alloc.free(p);
            alloc.free(self.shaders.paths);
        }
    }
};

/// Split a comma-separated [font] family string into trimmed candidate
/// substrings. Empty fragments (e.g. ",,") are skipped.
///
/// Unlike vim's `guifont` parser this does NOT handle backslash escapes:
/// real-world monospace font names contain no commas, and TOML's own
/// backslash escape rules conflict with vim-style `\,`. Keeping the two
/// sets of escapes separate avoids user confusion.
pub fn splitFontFamilyList(
    arena: std.mem.Allocator,
    raw: []const u8,
) ![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, raw, ',');
    while (it.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t");
        if (trimmed.len == 0) continue;
        try out.append(arena, trimmed);
    }
    return out.items;
}

/// Format a comma-separated font.family string into the newline-separated
/// candidate list form used by the GUI frontends:
///   "<name>\t<size>[\t<features>]\n<name>\t<size>[\t<features>]\n..."
///
/// `raw` is split on `,` with whitespace trimmed around each entry (no
/// backslash escapes; see `splitFontFamilyList`). Each candidate may
/// still carry its own `:hN` size and OpenType feature tokens (`+ss01`,
/// `-liga`, `cv02=3`); entries without `:hN` inherit `default_size_pt`.
///
/// On parse failure or empty `raw`, emits a single fallback entry
/// formatted from `fallback_name` and `default_size_pt`.
///
/// `arena` MUST be an arena allocator. The internal calls to
/// `parseGuiFontCandidate` / `formatResolvedGuiFont` produce many small
/// intermediate allocations that this function does not free
/// individually; passing a non-arena allocator will leak them. The
/// returned slice lives as long as the arena.
pub fn formatFontFamilyAsCandidateList(
    arena: std.mem.Allocator,
    raw: []const u8,
    default_size_pt: f64,
    fallback_name: []const u8,
) ![]const u8 {
    var combined: std.ArrayListUnmanaged(u8) = .empty;

    if (raw.len != 0) {
        const cands = try splitFontFamilyList(arena, raw);
        for (cands, 0..) |cand, idx| {
            var resolved = try redraw_handler.parseGuiFontCandidate(arena, cand);
            // parseGuiFontCandidate defaults to 14.0 when no `:hN` is
            // present. Override that with the config's [font] size so
            // bare `family = "Foo,Bar"` inherits `size`.
            if (!std.mem.containsAtLeast(u8, cand, 1, ":h") and
                !std.mem.containsAtLeast(u8, cand, 1, ":p"))
            {
                resolved.point_size = default_size_pt;
            }
            const msg = try redraw_handler.formatResolvedGuiFont(arena, resolved);
            if (idx > 0) try combined.append(arena, '\n');
            try combined.appendSlice(arena, msg);
        }
    }

    if (combined.items.len == 0) {
        const msg = try std.fmt.allocPrint(arena, "{s}\t{d}", .{ fallback_name, default_size_pt });
        try combined.appendSlice(arena, msg);
    }

    return combined.items;
}

/// One font a frontend should try, read from a candidate line.
pub const FontCandidate = struct {
    name: []const u8,
    point_size: f32,
    /// The comma-separated feature list, as `redraw_handler.parseFontFeatureList`
    /// reads it. Empty for none.
    features: []const u8,
};

/// Read one `<name>\t<size>[\t<features>]` line of a candidate list — the
/// guifont payload, or `formatFontFamilyAsCandidateList`'s output — into the
/// font a frontend should try. The size is the line's, unless `size_explicit`
/// ([font] size is set and wins over guifont) or the line carries none, then
/// `default_pt`. Null for a line with no name or no size field. Slices point
/// into `line`.
pub fn parseFontCandidateLine(line: []const u8, default_pt: f32, size_explicit: bool) ?FontCandidate {
    var fields = std.mem.splitScalar(u8, line, '\t');
    const name = fields.next() orelse return null;
    if (name.len == 0) return null;
    const size_field = fields.next() orelse return null;
    const parsed_pt = std.fmt.parseFloat(f32, size_field) catch 0;
    return .{
        .name = name,
        .point_size = if (size_explicit or parsed_pt <= 0) default_pt else parsed_pt,
        .features = fields.rest(),
    };
}

// TOML parsing structures (match config.toml format)
const TomlConfig = struct {
    neovim: ?TomlNeovim = null,
    font: ?TomlFont = null,
    window: ?TomlWindow = null,
    scrollbar: ?TomlScrollbar = null,
    scroll: ?TomlScroll = null,
    cmdline: ?TomlCmdline = null,
    popup: ?TomlPopup = null,
    messages: ?TomlMessages = null,
    tabline: ?TomlTabline = null,
    windows: ?TomlWindows = null,
    log: ?TomlLog = null,
    performance: ?TomlPerformance = null,
    shaders: ?TomlShaders = null,
    input: ?TomlInput = null,
    server: ?TomlServer = null,
};

const TomlNeovim = struct {
    path: ?[]const u8 = null,
    wsl: ?bool = null,
    wsl_distro: ?[]const u8 = null,
    ssh: ?bool = null,
    ssh_host: ?[]const u8 = null,
    ssh_port: ?u16 = null,
    ssh_identity: ?[]const u8 = null,
};

const TomlFont = struct {
    family: ?[]const u8 = null,
    size: ?f32 = null,
    linespace: ?i32 = null,
};

const TomlWindow = struct {
    opacity: ?f32 = null,
    blur: ?bool = null,
    blur_radius: ?i32 = null,
    titlebar_style: ?[]const u8 = null,
    island_mode: ?[]const u8 = null,
    /// Removed option, accepted and ignored: an unknown key fails the whole
    /// file, and a config that sets it must keep loading.
    titlebar_edge: ?[]const u8 = null,
};

const TomlScroll = struct {
    animation: ?bool = null,
    large_jump_behavior: ?[]const u8 = null,
};

const TomlScrollbar = struct {
    enabled: ?bool = null,
    show_mode: ?[]const u8 = null,
    opacity: ?f32 = null,
    delay: ?f32 = null,
    layout: ?[]const u8 = null,
};

const TomlCmdline = struct {
    external: ?bool = null,
    copy_button: ?bool = null,
};

const TomlPopup = struct {
    external: ?bool = null,
};

const TomlMsgPos = struct {
    @"ext-float": ?[]const u8 = null,
    mini: ?[]const u8 = null,
};

const TomlMessages = struct {
    external: ?bool = null,
    copy_button: ?bool = null,
    msg_pos: ?TomlMsgPos = null,
    routes: ?[]const TomlRoute = null,
    // Named view settings; see msg_route.ViewSettings.
    view: ?[]const u8 = null,
    view_error: ?[]const u8 = null,
    view_warn: ?[]const u8 = null,
    view_history: ?[]const u8 = null,
    view_search: ?[]const u8 = null,
};

const TomlRoute = struct {
    event: ?[]const u8 = null,
    kind: ?[]const []const u8 = null,
    level: ?[]const u8 = null,
    view: ?[]const u8 = null,
    timeout: ?f32 = null,
    min_height: ?u32 = null,
    max_height: ?u32 = null,
    skip: ?bool = null,
    enter: ?bool = null,
};

const TomlTabline = struct {
    external: ?bool = null,
    style: ?[]const u8 = null,
    sidebar_position: ?[]const u8 = null,
    sidebar_width: ?u32 = null,
    agent_indicator: ?bool = null,
    agent_notification: ?bool = null,
    cards: ?bool = null,
    card_provider: ?bool = null,
};

const TomlWindows = struct {
    external: ?bool = null,
};

const TomlLog = struct {
    enabled: ?bool = null,
    path: ?[]const u8 = null,
    perf_only: ?bool = null,
    scroll_only: ?bool = null,
    verbose: ?bool = null,
};

const TomlPerformance = struct {
    glyph_cache_ascii_size: ?u32 = null,
    glyph_cache_non_ascii_size: ?u32 = null,
    hl_cache_size: ?u32 = null,
    shape_cache_size: ?u32 = null,
    atlas_size: ?u32 = null,
    frame_pacing: ?[]const u8 = null,
};

const TomlShaders = struct {
    enabled: ?bool = null,
    paths: ?[]const []const u8 = null,
    post_process: ?[]const u8 = null,
    preserve_alpha: ?bool = null,
};

const TomlInput = struct {
    swap_colon_semicolon: ?bool = null,
    option_as_meta: ?[]const u8 = null,
    ime_disable_on_activate: ?bool = null,
    ime_disable_on_modechange: ?bool = null,
    ime_preedit_mode: ?[]const u8 = null,
};

const TomlServer = struct {
    single_instance: ?bool = null,
    close_to_tray: ?bool = null,
    open_mode: ?[]const u8 = null,
};

// -- text the frontends print ------------------------------------------------

const is_windows = builtin.os.tag == .windows;
const defaults = Config{};

/// The CONFIG part of `--help`: every section and key this platform reads,
/// with the defaults above. Indented four spaces, as the help around it.
pub const config_help: [:0]const u8 = std.fmt.comptimePrint(
    \\    [neovim]
    \\        path            Path to Neovim executable
    ++ (if (is_windows)
    \\
    \\        wsl             Enable WSL mode (true/false)
    \\        wsl_distro      WSL distribution name
else "") ++
    \\
    \\        ssh             Enable SSH mode (true/false)
    \\        ssh_host        SSH host (user@host format)
    \\        ssh_port        SSH port number
    \\        ssh_identity    Path to SSH private key
    \\
    \\    [font]
    \\        family          Font family list, guifont syntax (default: "{s}")
    \\        size            Font size in points (default: {d:.1})
    \\        linespace       Extra line spacing in pixels
    \\
    \\    [window]
    \\        blur            Enable blur effect (default: {})
    \\        opacity         Background opacity (0.0-1.0, default: {d:.1})
    ++ (if (builtin.os.tag != .macos) "" else std.fmt.comptimePrint(
    "\n        blur_radius     Blur radius (0-100, default: {d})", .{defaults.window.blur_radius})) ++
    "\n        titlebar_style  \"native\", \"hidden\" or \"unified\" (default: \"native\")" ++
    "\n        island_mode     \"editor\" or \"split\" (one card per split; unified only, default: \"editor\")" ++
    \\
    \\
    \\    [scrollbar]
    \\        enabled         Show the scrollbar (default: true)
    \\        show_mode       "always", "hover", "scroll" or a combination (default: "scroll")
    \\        opacity         Scrollbar opacity (0.0-1.0)
    \\        delay           Seconds before hiding in "scroll" mode
    \\        layout          "overlay" (over the grid) or "column" (a strip beside it) (default: "overlay")
    \\
    \\
    \\    [scroll]
    \\        animation       Ease scrolled rows into place (default: true)
    \\        large_jump_behavior  "snap" or "partial" (default: "snap")
    \\
    \\
    \\    [cmdline]
    \\        external        Enable external command line UI
    \\        copy_button     Copy button on the external cmdline (default: true)
    \\
    \\    [popup]
    \\        external        Enable external popup menu UI
    \\
    \\    [messages]
    \\        external        Enable external messages UI
    \\        copy_button     Copy button on message windows (default: true)
    \\        view, view_error, view_warn, view_history, view_search, msg_pos,
    \\        [[messages.routes]]   Message routing (see the README)
    \\
    \\    [tabline]
    \\        external            Enable external tabline UI
    \\
    ++ (if (is_windows)
    \\        style               "titlebar" or "sidebar" (default: "titlebar")
else
    \\        style               "titlebar", "menu" or "sidebar" (default: "titlebar")
) ++
    \\
    \\        sidebar_position    "left" or "right" (default: "left")
    \\        sidebar_width       Sidebar width in pixels (100-500, default: 200)
    \\        agent_indicator     AI-agent status icon on terminal tabs (default: true)
    \\        agent_notification  Notify when an AI agent finishes (default: true)
    \\        cards               Sidebar draws each tab as a multi-line card from 'guitablabel' (default: true)
    \\        card_provider       Fill 'guitablabel' with the default card when unset (default: false)
    \\
    \\    [windows]
    \\        external        Each Neovim window as its own OS window
    \\
    \\    [input]
    \\        swap_colon_semicolon        Swap the : and ; keys
    ++ (if (is_windows) "" else
    \\
    \\        option_as_meta              "both", "none", "only_left", "only_right"
) ++
    \\
    \\        ime_disable_on_activate     Turn the IME off when the app activates
    \\        ime_disable_on_modechange   Turn the IME off on a mode change
    \\        ime_preedit_mode            "overlay" or "inline"
    \\
    \\    [server]
    ++ (if (is_windows or builtin.os.tag == .linux)
    \\
    \\        single_instance Route `zonvie <file>` to a running instance
    \\        close_to_tray   Close button hides to the notification area
else "") ++
    \\
    \\        open_mode       "tab" or "current" (default: "tab")
    \\
    \\    [shaders]
    \\        enabled, paths, post_process, preserve_alpha   (see the README)
    \\
    \\    [log]
    \\        enabled         Enable logging (true/false)
    \\        path            Log file path
    \\
    \\    [performance]
    \\        glyph_cache_ascii_size      ASCII glyph cache size ({d}-{d}, default: {d})
    \\        glyph_cache_non_ascii_size  Non-ASCII glyph cache size ({d}-{d}, default: {d})
    \\        hl_cache_size               Highlight cache size (64-2048, default: {d})
    \\        shape_cache_size            Shape cache size (512-65536, default: {d})
    \\        atlas_size                  Glyph atlas size ({d}-{d}, default: {d})
    \\        frame_pacing                Linux only: "callback" or "adaptive" (experimental) (default: "callback")
    \\
, .{
    defaults.font.family,                          defaults.font.size,
    defaults.window.blur,                          defaults.window.opacity,
    glyph_cache_ascii_min,
    glyph_cache_ascii_max,                         defaults.performance.glyph_cache_ascii_size,
    glyph_cache_non_ascii_min,                     glyph_cache_non_ascii_max,
    defaults.performance.glyph_cache_non_ascii_size, defaults.performance.hl_cache_size,
    defaults.performance.shape_cache_size,         atlas_size_min,
    atlas_size_max,                                defaults.performance.atlas_size,
});

/// The commented-out config.toml `--install` writes: each value is this
/// platform's default, so uncommenting one changes nothing.
pub const default_config_toml: [:0]const u8 = std.fmt.comptimePrint(
    \\# Zonvie configuration file
    \\# See `zonvie --help` for all available options.
    \\
    \\[font]
    \\# family = "{s}"
    \\# size = {d:.1}
    \\# linespace = 0
    \\
    \\[neovim]
    \\# path = "nvim"
    \\
    \\[window]
    \\# opacity = {d:.1}
    \\# blur = {}
    ++ (if (builtin.os.tag != .macos) "" else std.fmt.comptimePrint("\n# blur_radius = {d}", .{defaults.window.blur_radius})) ++
    "\n# titlebar_style = \"native\"   # \"native\", \"hidden\" or \"unified\"" ++
    "\n# island_mode = \"editor\"      # \"editor\" or \"split\" (unified only)" ++
    \\
    \\
    \\[server]
    \\# open_mode = "tab"         # "tab" (new tab) or "current" (replace current window)
    ++ (if (is_windows or builtin.os.tag == .linux)
    \\
    \\# single_instance = false   # route `zonvie <file>` to a running instance
    \\# close_to_tray = false     # close button hides to the notification area instead of quitting
else "") ++
    \\
    \\
, .{
    defaults.font.family,     defaults.font.size,
    defaults.window.opacity,  defaults.window.blur,
});

test "the default config.toml parses to the defaults once uncommented" {
    var src: [default_config_toml.len]u8 = undefined;
    @memcpy(&src, default_config_toml);
    // Uncomment every `# key = value` line, dropping trailing comments.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    var it = std.mem.splitScalar(u8, &src, '\n');
    while (it.next()) |line| {
        var l = line;
        if (std.mem.startsWith(u8, l, "# ") and std.mem.indexOfScalar(u8, l, '=') != null) {
            l = l[2..];
            if (std.mem.indexOf(u8, l, "   #")) |c| l = l[0..c];
        } else if (std.mem.startsWith(u8, l, "#")) continue;
        try out.appendSlice(std.testing.allocator, l);
        try out.append(std.testing.allocator, '\n');
    }
    var cfg = try parseForTest(std.testing.allocator, out.items);
    defer cfg.deinit();
    try std.testing.expect(cfg.parse_error == null);
    try std.testing.expectEqualStrings(defaults.font.family, cfg.font.family);
    try std.testing.expectEqual(defaults.font.size, cfg.font.size);
    try std.testing.expectEqual(defaults.window.opacity, cfg.window.opacity);
    try std.testing.expectEqual(defaults.window.blur, cfg.window.blur);
    try std.testing.expectEqual(defaults.window.blur_radius, cfg.window.blur_radius);
}

// -- message routing config tests --------------------------------------------

fn parseForTest(alloc: std.mem.Allocator, toml_src: []const u8) !Config {
    var cfg = Config{ .alloc = alloc };
    errdefer cfg.deinit();
    try cfg.parseToml(toml_src);
    return cfg;
}

test "scroll.animation is on unless the config turns it off" {
    var absent = try parseForTest(std.testing.allocator, "[scroll]\n");
    defer absent.deinit();
    try std.testing.expect(absent.scroll.animation);

    var off = try parseForTest(std.testing.allocator,
        \\[scroll]
        \\animation = false
    );
    defer off.deinit();
    try std.testing.expect(!off.scroll.animation);
}

test "scroll.large_jump_behavior parses both values and ignores unknown ones" {
    var partial = try parseForTest(std.testing.allocator,
        \\[scroll]
        \\large_jump_behavior = "partial"
    );
    defer partial.deinit();
    try std.testing.expectEqual(Config.LargeJumpBehavior.partial, partial.scroll.large_jump_behavior);

    var unknown = try parseForTest(std.testing.allocator,
        \\[scroll]
        \\large_jump_behavior = "bogus"
    );
    defer unknown.deinit();
    try std.testing.expectEqual(Config.LargeJumpBehavior.snap, unknown.scroll.large_jump_behavior);
}

test "window.titlebar_style parses every value, hidden's former name, and ignores unknown ones" {
    var hidden = try parseForTest(std.testing.allocator,
        \\[window]
        \\titlebar_style = "hidden"
    );
    defer hidden.deinit();
    try std.testing.expectEqual(Config.TitlebarStyle.hidden, hidden.window.titlebar_style);

    var former = try parseForTest(std.testing.allocator,
        \\[window]
        \\titlebar_style = "transparent"
    );
    defer former.deinit();
    try std.testing.expectEqual(Config.TitlebarStyle.hidden, former.window.titlebar_style);

    var unified = try parseForTest(std.testing.allocator,
        \\[window]
        \\titlebar_style = "unified"
    );
    defer unified.deinit();
    try std.testing.expectEqual(Config.TitlebarStyle.unified, unified.window.titlebar_style);

    var unknown = try parseForTest(std.testing.allocator,
        \\[window]
        \\titlebar_style = "bogus"
    );
    defer unknown.deinit();
    try std.testing.expectEqual(Config.TitlebarStyle.native, unknown.window.titlebar_style);
}

test "window.island_mode: split only under a unified titlebar, unknown values ignored" {
    var split_unified = try parseForTest(std.testing.allocator,
        \\[window]
        \\titlebar_style = "unified"
        \\island_mode = "split"
    );
    defer split_unified.deinit();
    try std.testing.expectEqual(Config.IslandMode.split, split_unified.window.island_mode);
    try std.testing.expect(split_unified.window.splitIslands());

    var split_native = try parseForTest(std.testing.allocator,
        \\[window]
        \\titlebar_style = "native"
        \\island_mode = "split"
    );
    defer split_native.deinit();
    try std.testing.expect(!split_native.window.splitIslands());

    var unknown = try parseForTest(std.testing.allocator,
        \\[window]
        \\titlebar_style = "unified"
        \\island_mode = "bogus"
    );
    defer unknown.deinit();
    try std.testing.expectEqual(Config.IslandMode.editor, unknown.window.island_mode);
    try std.testing.expect(!unknown.window.splitIslands());
}

test "TitlebarLayout: every style and tabline placement" {
    const Row = struct {
        s: Config.TitlebarStyle,
        t: Config.TablinePlacement,
        captionless: bool,
        title_band: bool,
        removes: bool,
        below: bool,
        draws_band: bool,
        // Self-drawn caption chrome (tabs, band) takes the editor bg.
        paints_bg: bool,
        island: bool,
    };
    const rows = [_]Row{
        .{ .s = .native, .t = .titlebar, .captionless = false, .title_band = false, .removes = true, .below = true, .draws_band = false, .paints_bg = false, .island = true },
        .{ .s = .native, .t = .sidebar, .captionless = false, .title_band = false, .removes = false, .below = false, .draws_band = false, .paints_bg = false, .island = true },
        .{ .s = .native, .t = .other, .captionless = false, .title_band = false, .removes = false, .below = false, .draws_band = false, .paints_bg = false, .island = true },
        .{ .s = .hidden, .t = .titlebar, .captionless = false, .title_band = false, .removes = true, .below = true, .draws_band = false, .paints_bg = true, .island = false },
        .{ .s = .hidden, .t = .sidebar, .captionless = true, .title_band = false, .removes = true, .below = false, .draws_band = true, .paints_bg = true, .island = false },
        .{ .s = .hidden, .t = .other, .captionless = true, .title_band = false, .removes = true, .below = false, .draws_band = true, .paints_bg = true, .island = false },
        .{ .s = .unified, .t = .titlebar, .captionless = false, .title_band = false, .removes = true, .below = true, .draws_band = false, .paints_bg = true, .island = true },
        .{ .s = .unified, .t = .sidebar, .captionless = false, .title_band = true, .removes = true, .below = true, .draws_band = true, .paints_bg = true, .island = true },
        .{ .s = .unified, .t = .other, .captionless = false, .title_band = true, .removes = true, .below = true, .draws_band = true, .paints_bg = true, .island = true },
    };
    for (rows) |r| {
        const l: Config.TitlebarLayout = .{ .style = r.s, .tabline = r.t };
        try std.testing.expectEqual(r.captionless, l.captionless());
        try std.testing.expectEqual(r.title_band, l.titleBand());
        try std.testing.expectEqual(r.draws_band, l.drawsBand());
        try std.testing.expectEqual(r.paints_bg, r.s.paintsEditorBg());
        try std.testing.expectEqual(r.removes, l.removesNativeCaption());
        try std.testing.expectEqual(r.below, l.editorBelowBand());
        try std.testing.expectEqual(r.island, l.island());
    }
}

test "a config that still sets the removed window.titlebar_edge loads" {
    var cfg = try parseForTest(std.testing.allocator,
        \\[window]
        \\titlebar_edge = "border"
        \\titlebar_style = "unified"
    );
    defer cfg.deinit();
    try std.testing.expect(cfg.parse_error == null);
    try std.testing.expectEqual(Config.TitlebarStyle.unified, cfg.window.titlebar_style);
}

test "scrollbar.layout parses both values, ignores unknown ones, and needs the bar enabled" {
    var column = try parseForTest(std.testing.allocator,
        \\[scrollbar]
        \\layout = "column"
    );
    defer column.deinit();
    try std.testing.expectEqual(Config.ScrollbarLayout.column, column.scrollbar.layout);
    try std.testing.expect(column.scrollbar.isColumn());

    var unknown = try parseForTest(std.testing.allocator,
        \\[scrollbar]
        \\layout = "bogus"
    );
    defer unknown.deinit();
    try std.testing.expectEqual(Config.ScrollbarLayout.overlay, unknown.scrollbar.layout);
    try std.testing.expect(!unknown.scrollbar.isColumn());

    var disabled = try parseForTest(std.testing.allocator,
        \\[scrollbar]
        \\enabled = false
        \\layout = "column"
    );
    defer disabled.deinit();
    try std.testing.expect(!disabled.scrollbar.isColumn());
}

test "tabline cards default on, card_provider default off, both parse" {
    var def = try parseForTest(std.testing.allocator, "");
    defer def.deinit();
    try std.testing.expect(def.tabline.cards);
    try std.testing.expect(!def.tabline.card_provider);

    var flipped = try parseForTest(std.testing.allocator,
        \\[tabline]
        \\cards = false
        \\card_provider = true
    );
    defer flipped.deinit();
    try std.testing.expect(!flipped.tabline.cards);
    try std.testing.expect(flipped.tabline.card_provider);
}

test "declaring one route keeps the defaults for other events" {
    // The reported bug: a lone msg_show rule used to replace the whole table,
    // silently dropping :history and the mode/cmd/ruler indicators.
    var cfg = try parseForTest(std.testing.allocator,
        \\[[messages.routes]]
        \\event = "msg_show"
        \\view = "split"
    );
    defer cfg.deinit();

    try std.testing.expectEqual(MsgViewType.split, cfg.routeMessage(.msg_show, "", 1).view);
    try std.testing.expectEqual(MsgViewType.split, cfg.routeMessage(.msg_history_show, "", 1).view);
    try std.testing.expectEqual(MsgViewType.mini, cfg.routeMessage(.msg_showmode, "", 1).view);
    try std.testing.expectEqual(MsgViewType.mini, cfg.routeMessage(.msg_showcmd, "", 1).view);
    try std.testing.expectEqual(MsgViewType.mini, cfg.routeMessage(.msg_ruler, "", 1).view);
}

test "named view settings need no routes at all" {
    var cfg = try parseForTest(std.testing.allocator,
        \\[messages]
        \\view = "split"
        \\view_error = "notification"
        \\view_history = "ext-float"
    );
    defer cfg.deinit();

    try std.testing.expectEqual(MsgViewType.split, cfg.routeMessage(.msg_show, "echo", 1).view);
    try std.testing.expectEqual(MsgViewType.notification, cfg.routeMessage(.msg_show, "emsg", 1).view);
    try std.testing.expectEqual(MsgViewType.ext_float, cfg.routeMessage(.msg_history_show, "", 1).view);
    // Untouched settings keep their defaults.
    try std.testing.expectEqual(MsgViewType.mini, cfg.routeMessage(.msg_show, "search_count", 1).view);
}

test "enter parses from TOML and stays unset when omitted" {
    var cfg = try parseForTest(std.testing.allocator,
        \\[[messages.routes]]
        \\event = "msg_history_show"
        \\view = "split"
        \\enter = false
        \\
        \\[[messages.routes]]
        \\event = "msg_show"
        \\view = "split"
    );
    defer cfg.deinit();

    try std.testing.expectEqual(@as(?bool, false), cfg.routeMessage(.msg_history_show, "", 1).enter);
    try std.testing.expectEqual(@as(?bool, null), cfg.routeMessage(.msg_show, "echo", 1).enter);
}

test "skip hides a route explicitly" {
    var cfg = try parseForTest(std.testing.allocator,
        \\[[messages.routes]]
        \\event = "msg_ruler"
        \\skip = true
    );
    defer cfg.deinit();

    try std.testing.expect(cfg.routeMessage(.msg_ruler, "", 1).skip);
    try std.testing.expect(!cfg.routeMessage(.msg_showcmd, "", 1).skip);
}

test "a route needs no event and can filter on level or height alone" {
    var cfg = try parseForTest(std.testing.allocator,
        \\[[messages.routes]]
        \\level = "error"
        \\view = "notification"
        \\
        \\[[messages.routes]]
        \\min_height = 20
        \\view = "split"
    );
    defer cfg.deinit();

    try std.testing.expectEqual(MsgViewType.notification, cfg.routeMessage(.msg_show, "emsg", 1).view);
    try std.testing.expectEqual(MsgViewType.split, cfg.routeMessage(.msg_show, "echo", 2034).view);
    try std.testing.expectEqual(MsgViewType.ext_float, cfg.routeMessage(.msg_show, "echo", 3).view);
}

test "an unparseable event drops the route instead of widening it" {
    // Dropping is the safe failure: an ignored `event` key would turn the rule
    // into a catch-all that swallows every message.
    var cfg = try parseForTest(std.testing.allocator,
        \\[[messages.routes]]
        \\event = "msg_typo"
        \\view = "none"
    );
    defer cfg.deinit();

    try std.testing.expectEqual(MsgViewType.ext_float, cfg.routeMessage(.msg_show, "echo", 1).view);
    try std.testing.expectEqual(MsgViewType.mini, cfg.routeMessage(.msg_showmode, "", 1).view);
}

test "no messages config at all yields the defaults" {
    var cfg = try parseForTest(std.testing.allocator, "[font]\nsize = 12.0\n");
    defer cfg.deinit();

    try std.testing.expectEqual(MsgViewType.ext_float, cfg.routeMessage(.msg_show, "echo", 1).view);
    try std.testing.expectEqual(MsgViewType.split, cfg.routeMessage(.msg_history_show, "", 1).view);
    try std.testing.expectEqual(MsgViewType.confirm, cfg.routeMessage(.msg_show, "confirm", 1).view);
}

test "an absurd glyph cache size is clamped instead of reaching the i32 cast" {
    // Unclamped, a value in this range crossed the u32 -> i32 conversion the
    // C ABI does on the way out and took the process down at startup.
    var cfg = try parseForTest(std.testing.allocator,
        \\[performance]
        \\glyph_cache_ascii_size = 4000000000
        \\glyph_cache_non_ascii_size = 4000000000
    );
    defer cfg.deinit();

    try std.testing.expectEqual(glyph_cache_ascii_max, cfg.performance.glyph_cache_ascii_size);
    try std.testing.expectEqual(glyph_cache_non_ascii_max, cfg.performance.glyph_cache_non_ascii_size);
    // The point of the clamp: both now survive the cast the ABI performs.
    try std.testing.expect(cfg.performance.glyph_cache_ascii_size <= std.math.maxInt(i32));
    try std.testing.expect(cfg.performance.glyph_cache_non_ascii_size <= std.math.maxInt(i32));
}

test "a glyph cache size below the floor is raised, and a sane one is kept" {
    var cfg = try parseForTest(std.testing.allocator,
        \\[performance]
        \\glyph_cache_ascii_size = 1
        \\glyph_cache_non_ascii_size = 32768
    );
    defer cfg.deinit();

    try std.testing.expectEqual(glyph_cache_ascii_min, cfg.performance.glyph_cache_ascii_size);
    try std.testing.expectEqual(@as(u32, 32768), cfg.performance.glyph_cache_non_ascii_size);
}

test "performance.frame_pacing: callback by default, adaptive when asked, unknown values ignored" {
    const none = Config{};
    try std.testing.expectEqual(Config.FramePacing.callback, none.performance.frame_pacing);

    var adaptive = try parseForTest(std.testing.allocator,
        \\[performance]
        \\frame_pacing = "adaptive"
    );
    defer adaptive.deinit();
    try std.testing.expectEqual(Config.FramePacing.adaptive, adaptive.performance.frame_pacing);

    var callback = try parseForTest(std.testing.allocator,
        \\[performance]
        \\frame_pacing = "callback"
    );
    defer callback.deinit();
    try std.testing.expectEqual(Config.FramePacing.callback, callback.performance.frame_pacing);

    // The measurement-only mode is not a config value.
    var unknown = try parseForTest(std.testing.allocator,
        \\[performance]
        \\frame_pacing = "presented"
    );
    defer unknown.deinit();
    try std.testing.expectEqual(Config.FramePacing.callback, unknown.performance.frame_pacing);
}
