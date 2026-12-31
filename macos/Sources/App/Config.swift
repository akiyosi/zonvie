import AppKit

/// Zonvie configuration loaded from config.toml
struct ZonvieConfig {
    var neovim: NeovimConfig = NeovimConfig()
    var font: FontConfig = FontConfig()
    var window: WindowConfig = WindowConfig()
    var scrollbar: ScrollbarConfig = ScrollbarConfig()
    var scroll: ScrollConfig = ScrollConfig()
    var cmdline: CmdlineConfig = CmdlineConfig()
    var popup: PopupConfig = PopupConfig()
    var messages: MessagesConfig = MessagesConfig()
    var tabline: TablineConfig = TablineConfig()
    var windows: WindowsConfig = WindowsConfig()
    var log: LogConfig = LogConfig()
    var performance: PerformanceConfig = PerformanceConfig()
    var ime: IMEConfig = IMEConfig()
    var shaders: ShaderConfig = ShaderConfig()
    var input: InputConfig = InputConfig()
    var server: ServerConfig = ServerConfig()

    /// Tabline display style
    enum TablineStyle: String {
        case titlebar = "titlebar"   // Chrome-style tabs in titlebar
        case menu = "menu"           // NSMenu dropdown in macOS menu bar
        case sidebar = "sidebar"     // Sidebar panel with tab list
    }

    /// Position anchor for message views
    enum MsgPosition: String {
        case display = "display" // Display-based, independent of Neovim window
        case window = "window"   // Neovim window-based (main or external window)
        case grid = "grid"       // Grid-based (current cursor grid)
    }

    struct NeovimConfig {
        var path: String = "nvim"
        var ssh: Bool = false
        var sshHost: String? = nil      // user@host
        var sshPort: Int? = nil         // デフォルト22, nil means default
        var sshIdentity: String? = nil  // 秘密鍵パス
    }

    /// One parsed entry from [font] family. Mirrors the `<name>\t<size>[\t<features>]`
    /// format the core emits via zonvie_config_values.font_family.
    struct FontCandidate {
        var name: String
        var size: Double
        var features: String
    }

    struct FontConfig {
        /// Primary font name. Convenience for logging and code that just
        /// wants a single string. Always equals `candidates.first?.name`
        /// when the candidate list is non-empty.
        var family: String = "Menlo"
        var size: Double = 14.0
        var linespace: Int = 0
        /// Parsed fallback list, in priority order. The frontend should
        /// try each in turn and pick the first one available on the
        /// system. Empty only when the core failed to format the list,
        /// in which case `family` still carries a sane fallback.
        var candidates: [FontCandidate] = []
        /// True when the user explicitly set [font] family / size in config.toml.
        /// When true, onGuiFont prefers config over nvim's default guifont list.
        var familyExplicit: Bool = false
        var sizeExplicit: Bool = false
    }

    struct WindowConfig {
        var blur: Bool = true
        var opacity: Double = 0.5  // Only used when blur=true
        var blurRadius: Int = 20   // Blur radius (0-100), only used when blur=true; 0 = translucent without blur
        var titlebarStyle: TitlebarStyle = .native
        /// `[window] island_mode = "split"` under a unified titlebar: one card per split window.
        var splitIslands: Bool = false
    }

    struct ScrollbarConfig {
        var enabled: Bool = true
        /// Show mode: "always", "hover", "scroll", or combinations like "hover,scroll"
        var showMode: String = "scroll"
        /// Opacity (0.0 - 1.0)
        var opacity: Double = 0.7
        /// Delay in seconds before hiding (for "scroll" mode)
        var delay: Double = 1.0
        /// "column" layout: the bar owns a strip beside the grid instead of
        /// covering its rightmost cells.
        var column: Bool = false
        /// `horizontal = true` with the bar enabled: a second bar in a strip
        /// under the grid, for a 'nowrap' window's sideways view.
        var horizontal: Bool = false

        /// Points the horizontal bar's strip takes off the grid's bottom
        /// edge; 0 without the bar.
        var rowHeightPt: CGFloat {
            horizontal ? Self.scrollerWidthPt : 0
        }

        /// The scroller's width: what it is laid out at, hit-tested over and,
        /// in "column" layout, what the grid gives up.
        static var scrollerWidthPt: CGFloat {
            NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
        }

        /// Points the "column" layout takes off the grid's right edge; 0 when
        /// the bar overlays the grid or is disabled.
        var columnWidthPt: CGFloat {
            enabled && column ? Self.scrollerWidthPt : 0
        }

        /// Check if a specific mode is enabled
        func hasMode(_ mode: String) -> Bool {
            return showMode.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.contains(mode)
        }

        var isAlways: Bool { hasMode("always") }
        var isHover: Bool { hasMode("hover") }
        var isScroll: Bool { hasMode("scroll") }
    }

    struct ScrollConfig {
        var animation: Bool = true
        /// ZONVIE_LARGE_JUMP_PARTIAL or ZONVIE_LARGE_JUMP_SNAP
        var largeJump: UInt8 = UInt8(ZONVIE_LARGE_JUMP_SNAP)
    }

    struct CmdlineConfig {
        var external: Bool = false
        /// Show a "copy content" button on the external cmdline window
        var copyButton: Bool = true
    }

    struct PopupConfig {
        var external: Bool = false
    }

    struct MessagesConfig {
        var external: Bool = false
        /// Show a "copy content" button on the ext-float message windows
        var copyButton: Bool = true
        /// Position for ext-float and mini views: screen, window, or grid
        var extFloatPos: MsgPosition = .window
        var miniPos: MsgPosition = .grid
    }

    struct TablineConfig {
        var external: Bool = false
        var style: String = "titlebar"       // "titlebar", "menu", "sidebar"
        var sidebarPosition: String = "left" // "left" or "right"
        var sidebarWidth: Int = 200          // 100-500 pixels
        var agentIndicator: Bool = true      // per-tab AI-agent status icon
        var agentNotification: Bool = true   // OS notification on agent completion
        var cards: Bool = true               // sidebar draws tabs as multi-line cards
        var cardProvider: Bool = false       // core fills guitablabel when the user has not
    }

    struct WindowsConfig {
        var external: Bool = false
    }

    struct LogConfig {
        var enabled: Bool = false
        var path: String? = nil  // If nil, logs to stderr
        // When true, only [perf...] tagged lines reach the on_log callback.
        var perfOnly: Bool = false
        // Scroll-pipeline analysis mode: [perf...] plus [scroll_debug] lines
        // only. Takes precedence over perfOnly when both are set.
        var scrollOnly: Bool = false
        // Verbose tier: also emit per-row/per-glyph lines (heavy — the
        // logging itself perturbs the measured pipeline).
        var verbose: Bool = false
    }

    struct PerformanceConfig {
        /// Glyph cache size for ASCII characters (0-127) × 4 style combinations
        /// Default: 512 (128 ASCII × 4 styles), Range: 128-512
        var glyphCacheAsciiSize: Int = 512

        /// Glyph cache size for non-ASCII characters (hash table)
        /// Default: 16384, Range: 64-262144
        // Must match the core default (src/core/config.zig): a screenful of
        // distinct CJK does not fit in a smaller table, and a table that
        // cannot hold the working set makes every regeneration re-rasterize.
        var glyphCacheNonAsciiSize: Int = 16384

        /// Highlight attribute cache size for flush vertex generation
        /// Default: 2048, Range: 64-2048
        var hlCacheSize: Int = 2048

        /// Shape cache size for HarfBuzz text-run shaping results (2-way set associative)
        /// Default: 4096, Range: 512-65536
        var shapeCacheSize: Int = 4096

        /// Glyph atlas texture size (square, both width and height)
        /// Default: 2048, Range: 1024-4096
        var atlasSize: Int = 2048
    }

    enum OptionAsMeta: UInt8 {
        case both = 0       // Both Option keys → Meta
        case none = 1       // Both Option keys → macOS special characters
        case onlyLeft = 2   // Left Option → Meta, Right Option → macOS
        case onlyRight = 3  // Right Option → Meta, Left Option → macOS
    }

    struct IMEConfig {
        /// Disable IME when app becomes active (switching from another app)
        var disableOnActivate: Bool = false

        /// Disable IME on any Vim mode change (insert→normal, normal→visual, etc.)
        var disableOnModechange: Bool = false

        /// How Option keys are handled: as Meta (Alt) for Neovim, or as macOS special character input
        var optionAsMeta: OptionAsMeta = .both
    }

    /// Insertion point for custom shader chain relative to bloom.
    enum ShaderPostProcess: UInt8 {
        case afterBloom = 0    // run after bloom composite (default)
        case beforeBloom = 1   // run before bloom
        case replaceBloom = 2  // skip bloom, only run custom shader
    }

    struct ShaderConfig {
        /// Enable custom post-process shader chain.
        var enabled: Bool = false
        /// Ordered list of GLSL shader file paths (Shadertoy / Ghostty compatible).
        var paths: [String] = []
        /// Where the custom shader chain inserts relative to bloom.
        var postProcess: ShaderPostProcess = .afterBloom
        /// Preserve terminal alpha through the shader bridge (transparency/blur
        /// shows through a custom shader). Default false = shader-opaque.
        var preserveAlpha: Bool = false
    }

    struct InputConfig {
        /// Swap the `:` and `;` keys on single keypresses (paste/IME unaffected).
        var swapColonSemicolon: Bool = false
    }

    struct ServerConfig {
        /// How a file opened via the running instance is shown: "tab" opens a
        /// new tab (`:tab drop`), "current" replaces the current window
        /// (`:drop`). `single_instance` is Windows-only and not mirrored here.
        var openMode: String = "tab"
    }

    /// Returns the swapped counterpart for `:`/`;`, or nil for any other string.
    /// Used by the keyDown paths to apply the `[input] swap_colon_semicolon`
    /// remap to single keypresses only.
    static func swapColonSemicolon(_ s: String) -> String? {
        switch s {
        case ":": return ";"
        case ";": return ":"
        default: return nil
        }
    }

    /// Shared instance loaded at app startup
    static var shared: ZonvieConfig = ZonvieConfig.load()

    /// Config file path (XDG Base Directory compliant)
    /// Uses $XDG_CONFIG_HOME/zonvie/config.toml, fallback to ~/.config/zonvie/config.toml
    static var configFilePath: URL {
        let configDir: String
        if let xdgConfigHome = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"], !xdgConfigHome.isEmpty {
            configDir = xdgConfigHome
        } else {
            configDir = NSHomeDirectory() + "/.config"
        }
        return URL(fileURLWithPath: configDir).appendingPathComponent("zonvie/config.toml")
    }

    /// Load configuration from file, falling back to defaults
    static func load() -> ZonvieConfig {
        var config = ZonvieConfig()

        let configPath = configFilePath.path

        // Use Zig core TOML parser via C API
        let handle: OpaquePointer? = configPath.withCString { cPath in
            return zonvie_config_load(cPath)
        }

        guard let handle = handle else {
            return config
        }

        let v = zonvie_config_get_values(handle)

        // Font: font_family is newline-separated `<name>\t<size>[\t<features>]`
        // entries (see zonvie_core.h). Parse into FontCandidate list and
        // also keep `family` = first-entry name for back-compat / logging.
        if let s = v.font_family {
            let raw = String(cString: s)
            config.font.candidates = ZonvieConfig.parseFontFamilyList(raw)
            if let first = config.font.candidates.first {
                config.font.family = first.name
            }
        }
        config.font.size = Double(v.font_size)
        config.font.linespace = Int(v.font_linespace)
        config.font.familyExplicit = v.font_family_explicit
        config.font.sizeExplicit = v.font_size_explicit

        // Window
        config.window.blur = v.window_blur
        config.window.opacity = Double(v.window_opacity)
        config.window.blurRadius = Int(v.window_blur_radius)
        config.window.titlebarStyle = TitlebarStyle(rawValue: v.window_titlebar_style) ?? .native
        config.window.splitIslands = v.window_split_islands

        // Scrollbar
        config.scrollbar.enabled = v.scrollbar_enabled
        if let s = v.scrollbar_show_mode { config.scrollbar.showMode = String(cString: s) }
        config.scrollbar.opacity = Double(v.scrollbar_opacity)
        config.scrollbar.delay = Double(v.scrollbar_delay)
        config.scrollbar.column = v.scrollbar_layout == 1
        config.scrollbar.horizontal = v.scrollbar_horizontal
        config.scroll.animation = v.scroll_animation
        config.scroll.largeJump = v.scroll_large_jump

        // Ext features
        config.cmdline.external = v.cmdline_external
        config.cmdline.copyButton = v.cmdline_copy_button
        config.popup.external = v.popup_external
        config.messages.external = v.messages_external
        config.messages.copyButton = v.messages_copy_button
        config.messages.extFloatPos = MsgPosition.from(int: v.messages_ext_float_pos)
        config.messages.miniPos = MsgPosition.from(int: v.messages_mini_pos)
        config.tabline.external = v.tabline_external
        if let s = v.tabline_style { config.tabline.style = String(cString: s) }
        if let s = v.tabline_sidebar_position { config.tabline.sidebarPosition = String(cString: s) }
        config.tabline.sidebarWidth = Int(v.tabline_sidebar_width)
        config.tabline.agentIndicator = v.tabline_agent_indicator
        config.tabline.agentNotification = v.tabline_agent_notification
        config.tabline.cards = v.tabline_cards
        config.tabline.cardProvider = v.tabline_card_provider
        config.windows.external = v.windows_external

        // Neovim
        if let s = v.neovim_path { config.neovim.path = String(cString: s) }
        config.neovim.ssh = v.neovim_ssh
        if let s = v.neovim_ssh_host { config.neovim.sshHost = String(cString: s) }
        config.neovim.sshPort = v.neovim_ssh_port > 0 ? Int(v.neovim_ssh_port) : nil
        if let s = v.neovim_ssh_identity { config.neovim.sshIdentity = String(cString: s) }

        // Log
        config.log.enabled = v.log_enabled
        if let s = v.log_path { config.log.path = String(cString: s) }
        config.log.perfOnly = v.log_perf_only
        config.log.scrollOnly = v.log_scroll_only
        config.log.verbose = v.log_verbose

        // Performance
        config.performance.glyphCacheAsciiSize = Int(v.perf_glyph_cache_ascii)
        config.performance.glyphCacheNonAsciiSize = Int(v.perf_glyph_cache_non_ascii)
        config.performance.hlCacheSize = Int(v.perf_hl_cache_size)
        config.performance.shapeCacheSize = Int(v.perf_shape_cache_size)
        config.performance.atlasSize = Int(v.perf_atlas_size)

        // IME
        config.ime.disableOnActivate = v.ime_disable_on_activate
        config.ime.disableOnModechange = v.ime_disable_on_modechange
        config.ime.optionAsMeta = OptionAsMeta(rawValue: v.ime_option_as_meta) ?? .both
        config.input.swapColonSemicolon = v.input_swap_colon_semicolon

        // Server
        if let s = v.server_open_mode { config.server.openMode = String(cString: s) }

        // Shaders
        config.shaders.enabled = v.shader_enabled
        config.shaders.postProcess = ShaderPostProcess(rawValue: v.shader_post_process) ?? .afterBloom
        config.shaders.preserveAlpha = v.shader_preserve_alpha
        let shaderCount = zonvie_config_get_shader_count(handle)
        if shaderCount > 0 {
            config.shaders.paths.reserveCapacity(Int(shaderCount))
            for i in 0..<shaderCount {
                if let cstr = zonvie_config_get_shader_path(handle, i) {
                    config.shaders.paths.append(String(cString: cstr))
                }
            }
        }

        zonvie_config_destroy(handle)

        return config
    }

    /// Parse the newline-separated font candidate list emitted by the
    /// core (zonvie_config_values.font_family). Each line is
    /// `<name>\t<size>[\t<features>]`, read by the core; missing or zero
    /// size falls back to 14.0. Empty / malformed lines are skipped.
    static func parseFontFamilyList(_ raw: String) -> [FontCandidate] {
        var out: [FontCandidate] = []
        for line in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let c = ZonvieCore.parseFontCandidate(String(line), defaultSize: 14.0, sizeExplicit: false) else { continue }
            out.append(FontCandidate(name: c.name, size: c.size, features: c.features))
        }
        return out
    }

    /// Walk `candidates` in priority order and return the first family
    /// that CoreText reports as available on the system. Each candidate
    /// that fails the availability check is logged with `skipLogPrefix`.
    /// Returns nil if no candidate resolves; the caller decides on its
    /// own ultimate fallback (e.g. "Menlo").
    static func pickFirstAvailable(
        from candidates: [FontCandidate],
        skipLogPrefix: String
    ) -> FontCandidate? {
        for cand in candidates {
            if ZonvieCore.isFontAvailable(cand.name) {
                return cand
            }
            ZonvieCore.appLog("\(skipLogPrefix) skipped unavailable '\(cand.name)'")
        }
        return nil
    }

}

// MARK: - MsgPosition C API helper

extension ZonvieConfig.MsgPosition {
    /// Convert C API int value to MsgPosition enum
    static func from(int value: Int32) -> ZonvieConfig.MsgPosition {
        switch value {
        case 0: return .window
        case 1: return .grid
        case 2: return .display
        default: return .window
        }
    }
}

// MARK: - Tabline style accessor

extension ZonvieConfig {
    /// Resolved tabline style. Returns nil if ext_tabline is not enabled.
    var effectiveTablineStyle: TablineStyle? {
        guard tabline.external || zonvieArgs.contains("--exttabline") else {
            return nil
        }
        return TablineStyle(rawValue: tabline.style) ?? .titlebar
    }

    /// The main window's titlebar chrome.
    var titlebarLayout: TitlebarLayout {
        let tabline: TitlebarLayout.Tabline
        switch effectiveTablineStyle {
        case .titlebar: tabline = .titlebar
        case .sidebar: tabline = .sidebar
        case .menu, nil: tabline = .other
        }
        return TitlebarLayout(style: window.titlebarStyle, tabline: tabline)
    }

    /// A normal external window's titlebar chrome: it has no tabline.
    var externalTitlebarLayout: TitlebarLayout {
        TitlebarLayout(style: window.titlebarStyle, tabline: .other)
    }
}

// MARK: - Convenience accessors for backward compatibility with BlurConfig

extension ZonvieConfig {
    /// Blur enabled (replaces BlurConfig.blurEnabled)
    var blurEnabled: Bool { window.blur }




    /// Background alpha - only applies opacity when blur is enabled
    var backgroundAlpha: Float { window.blur ? Float(window.opacity) : 1.0 }

}

// MARK: - Cmdline layout constants

extension ZonvieConfig {
    /// Cmdline inner padding (constant regardless of blur setting).
    static let cmdlinePadding: CGFloat = 12.0

    /// Cmdline icon size in points.
    static let cmdlineIconSize: CGFloat = 18.0
    /// Cmdline icon left margin in points.
    static let cmdlineIconMarginLeft: CGFloat = 12.0
    /// Cmdline icon right margin in points.
    static let cmdlineIconMarginRight: CGFloat = 2.0
    /// Total width occupied by the cmdline icon area.
    static let cmdlineIconTotalWidth: CGFloat = cmdlineIconMarginLeft + cmdlineIconSize + cmdlineIconMarginRight
    /// Extra margin around the cmdline window for screen-width constraint.
    static let cmdlineScreenMargin: CGFloat = 40.0

    /// Copy-content button size in points (decorated cmdline / message windows).
    /// This is the hit area and the hover wash; the icon is drawn smaller so
    /// the wash has breathing room around it.
    static let copyButtonSize: CGFloat = 18.0
    /// Copy-content icon size in points, inside the button.
    static let copyButtonIconSize: CGFloat = 13.0
    /// Gap between the grid content and the copy button.
    static let copyButtonMarginLeft: CGFloat = 4.0
    /// Gap between the copy button and the window's trailing edge.
    static let copyButtonMarginRight: CGFloat = 8.0
    /// Total width the copy button reserves on the trailing edge.
    static let copyButtonTotalWidth: CGFloat = copyButtonMarginLeft + copyButtonSize + copyButtonMarginRight
}
