// app.zig — Central application state and type definitions.
//
// All types that appear as App fields, and all cross-cutting constants,
// are defined here to avoid circular imports between sub-modules.

const std = @import("std");
const core = @import("zonvie_core");
pub const d3d11 = @import("renderer/d3d11_renderer.zig");
pub const dwrite_d2d = @import("renderer/dwrite_d2d_renderer.zig");
pub const c = @import("win32.zig").c;
pub const applog = @import("app_log.zig");
const builtin = @import("builtin");
pub const config_mod = @import("config.zig");
const render_pipeline_helpers = @import("render_pipeline_helpers.zig");
const external_windows = @import("ui/external_windows.zig");
const sidebar_caption = @import("ui/sidebar_caption.zig");
const caption_reveal = @import("ui/caption_reveal.zig");
const scroll_ease = core.scroll_ease;
const hscroll_ease = core.hscroll_ease;
pub const split_plan = core.split_plan;
pub const PaintRetryState = render_pipeline_helpers.PaintRetryState;

// Re-export core types used across modules
pub const Vertex = core.Vertex;
pub const GlyphEntry = core.GlyphEntry;
pub const GlyphBitmap = core.GlyphBitmap;
pub const MsgChunk = core.MsgChunk;
pub const zonvie_msg_view_type = core.zonvie_msg_view_type;
pub const ViewportInfo = core.ViewportInfo;
pub const zonvie_core = core.zonvie_core;
pub const zonvie_callbacks = core.zonvie_callbacks;

// Re-export core functions used across modules
pub const zonvie_core_create = core.zonvie_core_create;
pub const zonvie_core_destroy = core.zonvie_core_destroy;
pub const zonvie_core_start = core.zonvie_core_start;
pub const zonvie_core_start_connect = core.zonvie_core_start_connect;
pub const zonvie_core_stop = core.zonvie_core_stop;
pub const zonvie_core_notify_layout_ready = core.zonvie_core_notify_layout_ready;
pub const zonvie_core_send_input = core.zonvie_core_send_input;
pub const zonvie_core_send_key_event = core.zonvie_core_send_key_event;
pub const zonvie_core_resize = core.zonvie_core_resize;
pub const zonvie_core_try_resize_grid = core.zonvie_core_try_resize_grid;
pub const zonvie_core_external_resize_outstanding = core.zonvie_core_external_resize_outstanding;
pub const zonvie_core_get_viewport = core.zonvie_core_get_viewport;
pub const zonvie_core_try_get_viewport = core.zonvie_core_try_get_viewport;
pub const zonvie_core_get_visible_grids = core.zonvie_core_get_visible_grids;
pub const zonvie_core_try_get_visible_grids_complete = core.zonvie_core_try_get_visible_grids_complete;
pub const zonvie_core_get_cursor_position = core.zonvie_core_get_cursor_position;
pub const zonvie_core_msg_anchor = core.zonvie_core_msg_anchor;
pub const zonvie_core_try_get_cursor_position = core.zonvie_core_try_get_cursor_position;
pub const zonvie_core_get_win_id = core.zonvie_core_get_win_id;
pub const zonvie_core_get_current_mode = core.zonvie_core_get_current_mode;
pub const zonvie_core_is_cursor_visible = core.zonvie_core_is_cursor_visible;
pub const zonvie_core_try_get_cursor_blink = core.zonvie_core_try_get_cursor_blink;
pub const zonvie_core_send_mouse_scroll = core.zonvie_core_send_mouse_scroll;
pub const zonvie_core_resolve_pointer_grid = core.zonvie_core_resolve_pointer_grid;
pub const zonvie_pointer_hit = core.zonvie_pointer_hit;
pub const zonvie_core_try_scrollbar_grid = core.zonvie_core_try_scrollbar_grid;
pub const zonvie_core_scrollbar_metrics = core.zonvie_core_scrollbar_metrics;
pub const zonvie_scrollbar_metrics = core.zonvie_scrollbar_metrics;
pub const zonvie_core_scrollbar_drag_target = core.zonvie_core_scrollbar_drag_target;
pub const zonvie_scrollbar_drag_target = core.zonvie_scrollbar_drag_target;
pub const zonvie_core_popupmenu_top = core.zonvie_core_popupmenu_top;
pub const zonvie_core_cmdline_popupmenu_top = core.zonvie_core_cmdline_popupmenu_top;
pub const zonvie_core_scroll_to_line = core.zonvie_core_scroll_to_line;
pub const HorizontalViewInfo = core.HorizontalViewInfo;
pub const zonvie_core_set_horizontal_scroll_report = core.zonvie_core_set_horizontal_scroll_report;
pub const zonvie_core_try_get_horizontal_view = core.zonvie_core_try_get_horizontal_view;
pub const zonvie_core_hscrollbar_metrics = core.zonvie_core_hscrollbar_metrics;
pub const zonvie_core_hscrollbar_drag_leftcol = core.zonvie_core_hscrollbar_drag_leftcol;
pub const zonvie_core_hscrollbar_page_leftcol = core.zonvie_core_hscrollbar_page_leftcol;
pub const zonvie_core_scroll_to_leftcol = core.zonvie_core_scroll_to_leftcol;
pub const zonvie_core_page_scroll = core.zonvie_core_page_scroll;
pub const zonvie_core_send_mouse_input = core.zonvie_core_send_mouse_input;
pub const zonvie_core_update_layout_px = core.zonvie_core_update_layout_px;
pub const zonvie_core_set_screen_cols = core.zonvie_core_set_screen_cols;
pub const zonvie_core_set_cmdline_default_cols = core.zonvie_core_set_cmdline_default_cols;
pub const zonvie_core_get_hl_by_name = core.zonvie_core_get_hl_by_name;
pub const zonvie_core_get_hl_by_names_batch = core.zonvie_core_get_hl_by_names_batch;
pub const zonvie_core_set_log_enabled = core.zonvie_core_set_log_enabled;
pub const zonvie_core_set_log_perf_only = core.zonvie_core_set_log_perf_only;
pub const zonvie_core_set_ext_cmdline = core.zonvie_core_set_ext_cmdline;
pub const zonvie_core_set_ext_popupmenu = core.zonvie_core_set_ext_popupmenu;
pub const zonvie_core_set_ext_messages = core.zonvie_core_set_ext_messages;
pub const zonvie_core_set_ext_tabline = core.zonvie_core_set_ext_tabline;
pub const zonvie_core_tick_msg_throttle = core.zonvie_core_tick_msg_throttle;
pub const zonvie_core_try_next_msg_timeout_ms = core.zonvie_core_try_next_msg_timeout_ms;
pub const zonvie_core_set_msg_hover = core.zonvie_core_set_msg_hover;
pub const zonvie_core_dismiss_msg_show = core.zonvie_core_dismiss_msg_show;
pub const zonvie_core_set_blur_enabled = core.zonvie_core_set_blur_enabled;
pub const zonvie_core_set_inherit_cwd = core.zonvie_core_set_inherit_cwd;
pub const zonvie_core_set_glyph_cache_size = core.zonvie_core_set_glyph_cache_size;
pub const zonvie_core_set_atlas_size = core.zonvie_core_set_atlas_size;
pub const zonvie_core_load_config = core.zonvie_core_load_config;
pub const zonvie_core_route_message = core.zonvie_core_route_message;
pub const zonvie_core_request_quit = core.zonvie_core_request_quit;
pub const zonvie_core_quit_confirmed = core.zonvie_core_quit_confirmed;
pub const zonvie_core_send_stdin_data = core.zonvie_core_send_stdin_data;
pub const zonvie_core_send_command = core.zonvie_core_send_command;
pub const zonvie_core_drop_paths = core.zonvie_core_drop_paths;
pub const zonvie_core_msg_stack_plan = core.zonvie_core_msg_stack_plan;
pub const zonvie_core_popupmenu_left = core.zonvie_core_popupmenu_left;
pub const zonvie_core_clamp_window_origin = core.zonvie_core_clamp_window_origin;
// The values zonvie_core_msg_stack_plan returns (ZONVIE_MSG_STACK_* in the header).
pub const ZONVIE_MSG_STACK_REPLACE_LAST: c_int = 1;
pub const ZONVIE_MSG_STACK_APPEND_TO_LAST: c_int = 2;
pub const zonvie_core_request_win_close = core.zonvie_core_request_win_close;
pub const zonvie_core_set_preedit = core.zonvie_core_set_preedit;
pub const zonvie_core_clear_preedit = core.zonvie_core_clear_preedit;
pub const zonvie_core_set_option_value = core.zonvie_core_set_option_value;
pub const zonvie_core_set_background_opacity = core.zonvie_core_set_background_opacity;
pub const zonvie_core_perf_now_ns = core.zonvie_core_perf_now_ns;
pub const zonvie_version = core.zonvie_version;
pub const zonvie_core_abort_flush = core.zonvie_core_abort_flush;
pub const zonvie_core_retry_flush = core.zonvie_core_retry_flush;
pub const zonvie_core_flush_had_atlas_corruption = core.zonvie_core_flush_had_atlas_corruption;
pub const zonvie_core_flush_was_aborted = core.zonvie_core_flush_was_aborted;
pub const zonvie_core_flush_is_retryable = core.zonvie_core_flush_is_retryable;
pub const zonvie_core_invalidate_glyph_cache = core.zonvie_core_invalidate_glyph_cache;

// Re-export additional core types used by sub-modules
pub const Callbacks = core.Callbacks;
pub const VERT_UPDATE_MAIN = core.VERT_UPDATE_MAIN;
pub const VERT_UPDATE_CURSOR = core.VERT_UPDATE_CURSOR;
pub const DECO_CURSOR = core.DECO_CURSOR;
pub const CmdlineChunk = core.CmdlineChunk;
pub const BufferEntry = core.BufferEntry;
pub const GridInfo = core.GridInfo;
pub const MsgAnchor = core.MsgAnchor;
pub const MsgHistoryEntry = core.MsgHistoryEntry;
pub const zonvie_msg_event = core.zonvie_msg_event;

// =========================================================================
// Small shared text helpers
// =========================================================================

pub const utf8TruncLen = render_pipeline_helpers.utf8TruncLen;
pub const utf8ValidPrefix = render_pipeline_helpers.utf8ValidPrefix;
pub const scrollbarTakesPointer = render_pipeline_helpers.scrollbarTakesPointer;

pub const baseName = core.tab_label.baseName;
pub const tabNameForStorage = core.tab_label.tabNameForStorage;

// =========================================================================
// Custom window messages (WM_APP + N)
// =========================================================================

pub const WM_APP_CREATE_EXTERNAL_WINDOW: c.UINT = c.WM_APP + 2;
pub const WM_APP_CURSOR_GRID_CHANGED: c.UINT = c.WM_APP + 3;
pub const WM_APP_CLOSE_EXTERNAL_WINDOW: c.UINT = c.WM_APP + 4;
pub const WM_APP_DEFERRED_INIT: c.UINT = c.WM_APP + 5;
pub const WM_APP_UPDATE_IME_POSITION: c.UINT = c.WM_APP + 6;
pub const WM_APP_MSG_SHOW: c.UINT = c.WM_APP + 7;
pub const WM_APP_MINI_UPDATE: c.UINT = c.WM_APP + 9;
pub const WM_APP_CLIPBOARD_GET: c.UINT = c.WM_APP + 10;
pub const WM_APP_CLIPBOARD_SET: c.UINT = c.WM_APP + 11;
pub const WM_APP_SSH_AUTH_PROMPT: c.UINT = c.WM_APP + 12;
pub const WM_APP_UPDATE_SCROLLBAR: c.UINT = c.WM_APP + 13;
pub const WM_APP_TRAY: c.UINT = c.WM_APP + 15;
pub const WM_APP_UPDATE_CURSOR_BLINK: c.UINT = c.WM_APP + 16;
pub const WM_APP_IME_OFF: c.UINT = c.WM_APP + 17;
pub const WM_APP_TABLINE_INVALIDATE: c.UINT = c.WM_APP + 18;
pub const WM_APP_QUIT_REQUESTED: c.UINT = c.WM_APP + 19;
pub const WM_APP_QUIT_TIMEOUT: c.UINT = c.WM_APP + 20;
pub const WM_APP_RESIZE_POPUPMENU: c.UINT = c.WM_APP + 21;
pub const WM_APP_UPDATE_CMDLINE_COLORS: c.UINT = c.WM_APP + 22;
pub const WM_APP_SET_TITLE: c.UINT = c.WM_APP + 23;
pub const WM_APP_DEFERRED_WIN_POS: c.UINT = c.WM_APP + 24;
pub const WM_APP_SHOW_WINDOW: c.UINT = c.WM_APP + 25;
pub const WM_APP_SWP_FRAMECHANGED: c.UINT = c.WM_APP + 26;
pub const WM_APP_POST_SHOW_INIT: c.UINT = c.WM_APP + 27;
/// Posted from onGuiFont/onLineSpace after cell metrics change. The UI
/// thread handler computes the largest window size whose client area is
/// an exact multiple of the new cell, and SetWindowPos's the window to
/// that size. Without this, the bottom/right `client_px % cell_px`
/// remainder strip is outside the cell-aligned NDC viewport used by both
/// the core's vertex generator and the d3d11 renderer's RSSetViewports,
/// so it never receives any draw and shows whatever the renderer last
/// cleared it to (historically hardcoded black).
pub const WM_APP_SNAP_MAIN_WINDOW: c.UINT = c.WM_APP + 28;
/// Posted from the theme-watcher worker thread when the
/// `HKCU\...\Personalize` registry key changes (i.e. the user toggled the
/// OS light/dark mode). The UI thread's handler re-applies the OS-theme
/// titlebar setting to every caption-bearing top-level window via
/// EnumThreadWindows.
pub const WM_APP_THEME_REREAD: c.UINT = c.WM_APP + 29;
/// Posted from the on_guifont callback when nvim sends `:set guifont=*`.
/// The UI thread's handler opens the native ChooseFontW dialog (which must
/// run on the UI thread, not the core thread that fires the callback).
pub const WM_APP_OPEN_FONT_PICKER: c.UINT = c.WM_APP + 30;
/// Posted from WM_PAINT when the D3D11 device is lost (TDR / driver reset).
/// The handler rebuilds the shared device, the D2D interop, the main
/// renderer, and every external window's renderer, then forces a full
/// reseed. Without this the app freezes forever after a TDR.
pub const WM_APP_DEVICE_LOST_RECOVER: c.UINT = c.WM_APP + 31;
/// Posted from onFlushBegin (CORE thread) when it aborts a flush. SetTimer
/// must run on the thread that owns hwnd's message queue (the UI thread),
/// so the core thread cannot arm TIMER_FLUSH_RETRY directly — it records a
/// durable request and posts this wakeup. The UI message loop consumes that
/// request directly if PostMessageW fails because the queue is full.
pub const WM_APP_FLUSH_RETRY_ARM: c.UINT = c.WM_APP + 32;
/// Coalesced request from onFlushEnd to arm/cancel the message throttle
/// one-shot timer after grid_mu has been released.
pub const WM_APP_MSG_THROTTLE_ARM: c.UINT = c.WM_APP + 33;
/// Posted from onFlushEnd when glow first becomes enabled. The UI-thread
/// handler compiles bloom shaders before invalidating glow-enabled surfaces.
pub const WM_APP_PREPARE_GLOW: c.UINT = c.WM_APP + 34;
/// Timer-queue fallback messages are distinct from WM_TIMER so a late
/// callback cannot consume a newer HWND timer generation.
pub const WM_APP_PAINT_RETRY_FALLBACK: c.UINT = c.WM_APP + 35;
pub const WM_APP_DEVICE_LOST_RETRY_FALLBACK: c.UINT = c.WM_APP + 36;
pub const WM_APP_SIZE_REPLAY_FALLBACK: c.UINT = c.WM_APP + 37;
pub const WM_APP_EXTERNAL_CREATE_RETRY_FALLBACK: c.UINT = c.WM_APP + 38;
pub const WM_APP_FLUSH_RETRY_FALLBACK: c.UINT = c.WM_APP + 39;
/// Posted from WM_CREATE when launched with `--dialog`; the handler shows the
/// startup connection dialog once the main window exists (see dialogs.zig).
pub const WM_APP_SHOW_CONNECT_DIALOG: c.UINT = c.WM_APP + 40;
/// Posted from the on_main_grid_size callback when Neovim resizes the global
/// grid itself (`:set columns=` / `:set lines=`). wParam = rows, lParam = cols.
/// The UI thread's handler grows/shrinks the main window by the terminal-area
/// delta. Posted (not sent) because the callback runs on the core thread with
/// grid_mu held, and SetWindowPos would re-enter updateLayoutToCore.
pub const WM_APP_RESIZE_TO_GRID: c.UINT = c.WM_APP + 41;
/// Posted when the pointer enters or leaves a message surface. wParam = 1 for
/// entered, 0 for left; lParam = grid id. Posted (not sent) because the mouse
/// message can be dispatched from a nested message pump inside DXGI Present,
/// which runs while the core's grid lock is held — taking that lock from the
/// handler directly would self-deadlock.
pub const WM_APP_MSG_HOVER: c.UINT = c.WM_APP + 42;
/// The msg_show close badge was clicked. Posted to the main window for the
/// reason WM_APP_MSG_HOVER is: the dismiss takes the core's grid lock.
pub const WM_APP_MSG_DISMISS: c.UINT = c.WM_APP + 44;
/// Test only (ZONVIE_TEST_FULL_REDRAW=1): repaint the main window whole, so a
/// gui-test can compare it with the partial frame before it.
pub const WM_APP_TEST_FULL_REDRAW: c.UINT = c.WM_APP + 43;
/// Posted from on_shader_chains_changed (core RPC thread, or the UI thread
/// inside zonvie_core_shader_chain_result). The UI-thread handler compiles
/// new shader chains and installs the active one.
pub const WM_APP_SHADER_CHAINS: c.UINT = c.WM_APP + 45;
/// Test only (ZONVIE_TEST_DEVICE_LOSS=1): treat the main renderer's device
/// as lost and start the recovery, so a gui-test can check what a recovery
/// rebuilds. The device itself is healthy; the recovery replaces it anyway.
pub const WM_APP_TEST_DEVICE_LOST: c.UINT = c.WM_APP + 46;

// =========================================================================
// Timer IDs and timing constants
// =========================================================================

/// Timer ID for message window auto-hide
pub const TIMER_MSG_AUTOHIDE: c.UINT_PTR = 1;
/// Timer ID for mini window auto-hide
pub const TIMER_MINI_AUTOHIDE: c.UINT_PTR = 10;
/// Message auto-hide timeout in milliseconds (4 seconds)
pub const MSG_AUTOHIDE_TIMEOUT: c.UINT = 4000;
/// Timer ID for devcontainer polling
pub const TIMER_DEVCONTAINER_POLL: c.UINT_PTR = 2;
/// Devcontainer poll interval in milliseconds (500ms)
pub const DEVCONTAINER_POLL_INTERVAL: c.UINT = 500;
/// Timer ID for scrollbar auto-hide
pub const TIMER_SCROLLBAR_AUTOHIDE: c.UINT_PTR = 3;
/// Timer ID for scrollbar fade animation
pub const TIMER_SCROLLBAR_FADE: c.UINT_PTR = 4;
/// Timer ID for scrollbar track repeat (continuous page scroll when holding)
pub const TIMER_SCROLLBAR_REPEAT: c.UINT_PTR = 5;
/// Timer ID for cursor blink
pub const TIMER_CURSOR_BLINK: c.UINT_PTR = 6;
/// Timer ID for quit request timeout
pub const TIMER_QUIT_TIMEOUT: c.UINT_PTR = 7;
/// Timer ID for coalescing float/mini repositioning during window drag
pub const TIMER_REPOSITION_FLOATS: c.UINT_PTR = 8;
/// Timer ID for deferred tray icon initialization
pub const TIMER_TRAY_INIT: c.UINT_PTR = 9;
/// Timer ID for custom shader animation loop (~60Hz redraw trigger).
/// Armed only while a loaded custom shader references time-varying
/// Shadertoy uniforms (iTime / iFrame / etc.). Otherwise rendering stays
/// flush-driven and the process remains 0-CPU idle.
pub const TIMER_CUSTOM_SHADER_ANIM: c.UINT_PTR = 11;
/// ~60Hz cadence for TIMER_CUSTOM_SHADER_ANIM.
pub const CUSTOM_SHADER_ANIM_INTERVAL_MS: c.UINT = 16;
/// AI-agent tab spinner animation timer (only runs while a tab is working).
pub const TIMER_AGENT_SPINNER: c.UINT_PTR = 12;
/// Frame cadence for the agent spinner (matches Claude Code's 120ms).
pub const AGENT_SPINNER_INTERVAL_MS: c.UINT = 120;
/// One-shot retry timer for cursor-blink settings reads that hit grid_mu
/// contention (WM_APP_UPDATE_CURSOR_BLINK is posted while the core thread
/// still holds grid_mu, so a busy tryLock there is structurally common).
pub const TIMER_CURSOR_BLINK_RETRY: c.UINT_PTR = 13;
/// One-shot retry timer for scrollbar updates that only saw a stale cached
/// viewport under grid_mu contention (the WM_APP_UPDATE_SCROLLBAR message
/// is one-shot; without a retry the post-scroll repaint would be dropped).
pub const TIMER_SCROLLBAR_RETRY: c.UINT_PTR = 14;
/// One-shot retry for a layout update whose grid try-lock was busy
/// (updateLayoutToCore): the update is a write the core is owed.
pub const TIMER_LAYOUT_RETRY: c.UINT_PTR = 27;
/// Retry cadence for the grid_mu-contention retry timers above
/// (mirrors macOS's 16ms timer re-arm for the same conversions).
pub const LOCK_RETRY_INTERVAL_MS: c.UINT = 16;
/// One-shot retry after a failed device-loss recovery. D3D11CreateDevice
/// transiently fails while the driver is still mid-reset right after a TDR,
/// and the WM_PAINT re-post condition (renderer.device_lost) is unreachable
/// once app.renderer is null — this timer is the only retry path then.
pub const TIMER_DEVICE_LOST_RETRY: c.UINT_PTR = 15;
pub const DEVICE_LOST_RETRY_INTERVAL_MS: c.UINT = 1000;
/// Compatibility timer ID for a queued flush retry. New retries use the main
/// message loop's allocation-free deadline driver and exponential backoff, so
/// permanent frontend allocation failures neither lose their wake nor spin at
/// a fixed frame cadence.
pub const TIMER_FLUSH_RETRY: c.UINT_PTR = 16;
pub const FLUSH_RETRY_INTERVAL_MS: c.UINT = LOCK_RETRY_INTERVAL_MS;
pub const FLUSH_RETRY_MAX_MS: u32 = 2000;
/// Replays an external WM_SIZE that arrived while device recovery held the
/// App/renderer generation in an unpublished state.
pub const TIMER_EXTERNAL_SIZE_REPLAY: c.UINT_PTR = 18;
pub const TIMER_MSG_THROTTLE: c.UINT_PTR = 19;
/// Replays a main-window WM_SIZE suppressed during device recovery so the
/// recovered HWND size is also propagated to Neovim rows/cols.
pub const TIMER_MAIN_SIZE_REPLAY: c.UINT_PTR = 20;
/// One-shot revert of the copy button's post-copy checkmark back to the copy
/// icon. Re-armed on a repeat click, so the acknowledgement simply extends.
pub const TIMER_COPY_BUTTON_REVERT: c.UINT_PTR = 21;
/// How long the copy button shows its checkmark (matches macOS's 0.8s).
pub const COPY_BUTTON_REVERT_MS: c.UINT = 800;
/// One-shot trailing send of a knob drag position the throttle held back.
pub const TIMER_SCROLLBAR_DRAG_FLUSH: c.UINT_PTR = 22;
/// The horizontal bar's auto-hide, fade, track repeat and drag flush: the
/// counterparts of TIMER_SCROLLBAR_AUTOHIDE, _FADE, _REPEAT and _DRAG_FLUSH.
/// Both bars of a surface run on its one window, so each has ids of its own
/// (ui/scrollbar.zig maps an id to its bar).
pub const TIMER_HSCROLLBAR_AUTOHIDE: c.UINT_PTR = 28;
pub const TIMER_HSCROLLBAR_FADE: c.UINT_PTR = 29;
pub const TIMER_HSCROLLBAR_REPEAT: c.UINT_PTR = 30;
pub const TIMER_HSCROLLBAR_DRAG_FLUSH: c.UINT_PTR = 31;
/// One-shot re-read of the sideways views core.hscroll_reread_ms after the
/// last flush: the longest shown line is reported only once a scroll has
/// stopped (ZONVIE_HSCROLL_SETTLE_MS), and no flush follows that report.
/// SetTimer on an armed timer restarts it, so each flush pushes it back.
pub const TIMER_HSCROLLBAR_REREAD: c.UINT_PTR = 32;
/// One-shot re-read for a copy click whose grid try-lock was busy.
pub const TIMER_COPY_BUTTON_RETRY: c.UINT_PTR = 23;
/// A reused decorated window is shown cloaked and uncloaked by its first
/// present; this bounds how long a showing whose present never comes stays
/// invisible.
pub const TIMER_EXTERNAL_UNCLOAK: c.UINT_PTR = 24;
pub const EXTERNAL_UNCLOAK_TIMEOUT_MS: c.UINT = 250;
/// Frames of the captionless sidebar's open/close slide.
pub const TIMER_SIDEBAR_SLIDE: c.UINT_PTR = 25;
/// The hover delay before the collapsed sidebar's drag bar appears.
pub const TIMER_DRAG_BAR_REVEAL: c.UINT_PTR = 26;
pub const EXTERNAL_CREATE_RETRY_INTERVAL_MS: c.UINT = 100;
pub const EXTERNAL_CREATE_RETRY_MAX_MS: u32 = 5000;
/// Tray icon init delay in milliseconds
pub const TRAY_INIT_DELAY_MS: c.UINT = 50;
/// Quit timeout in milliseconds (5 seconds)
pub const QUIT_TIMEOUT_MS: c.UINT = 5000;
/// Scrollbar fade animation interval (16ms ~= 60fps)
pub const SCROLLBAR_FADE_INTERVAL: c.UINT = 16;
/// Scrollbar repeat interval (ms) for continuous page scroll
pub const SCROLLBAR_REPEAT_DELAY: c.UINT = 400; // Initial delay before repeat
pub const SCROLLBAR_REPEAT_INTERVAL: c.UINT = 100; // Interval during repeat
/// Custom scrollbar constants (logical pixels, multiply by dpi_scale for device pixels)
pub const SCROLLBAR_WIDTH: f32 = 12.0;
pub const SCROLLBAR_MARGIN: f32 = 2.0;
pub const SCROLLBAR_MIN_KNOB_HEIGHT: f32 = 20.0;

/// DPI-scaled scrollbar dimensions
pub fn scrollbarWidth(dpi_scale: f32) f32 {
    return SCROLLBAR_WIDTH * dpi_scale;
}
pub fn scrollbarMargin(dpi_scale: f32) f32 {
    return SCROLLBAR_MARGIN * dpi_scale;
}
pub fn scrollbarMinKnobHeight(dpi_scale: f32) f32 {
    return SCROLLBAR_MIN_KNOB_HEIGHT * dpi_scale;
}
pub fn scrollbarReservedWidth(dpi_scale: f32) f32 {
    return scrollbarWidth(dpi_scale) + scrollbarMargin(dpi_scale) * 2;
}
/// Both bars' chrome at a surface's DPI scale; its stripPx is
/// scrollbarReservedWidth.
pub fn scrollbarChromePx(dpi_scale: f32) render_pipeline_helpers.ScrollbarChromePx {
    return .{
        .thickness_px = scrollbarWidth(dpi_scale),
        .margin_px = scrollbarMargin(dpi_scale),
        .min_knob_px = scrollbarMinKnobHeight(dpi_scale),
    };
}
/// Height of the strip the horizontal bar ([scrollbar] horizontal) stands in
/// under a surface's grid, 0 without one. As thick as a "column" vertical
/// bar's strip is wide. The bar never draws over the grid, so every site that
/// derives rows from a client height takes this off.
pub fn hscrollbarStripPx(cfg: core.config.Config.ScrollbarConfig, dpi_scale: f32) u32 {
    return if (cfg.isHorizontal()) @intFromFloat(scrollbarReservedWidth(dpi_scale)) else 0;
}

test "hscrollbarStripPx: a strip as thick as the column bar's, only with the horizontal bar on" {
    var cfg: core.config.Config.ScrollbarConfig = .{ .enabled = false };
    try std.testing.expectEqual(@as(u32, 0), hscrollbarStripPx(cfg, 1.0));
    cfg.horizontal = true;
    try std.testing.expectEqual(@as(u32, 0), hscrollbarStripPx(cfg, 1.0));
    cfg.enabled = true;
    try std.testing.expectEqual(@as(u32, 16), hscrollbarStripPx(cfg, 1.0));
    try std.testing.expectEqual(@as(u32, 24), hscrollbarStripPx(cfg, 1.5));
}

// =========================================================================
// Grid ID constants
// =========================================================================

/// The core's reserved grid ids for the ext_* windows, read from where they
/// are defined rather than restated.
pub const CMDLINE_GRID_ID: i64 = core.grid_mod.CMDLINE_GRID_ID;
pub const POPUPMENU_GRID_ID: i64 = core.grid_mod.POPUPMENU_GRID_ID;
pub const MESSAGE_GRID_ID: i64 = core.grid_mod.MESSAGE_GRID_ID;
pub const MSG_HISTORY_GRID_ID: i64 = core.grid_mod.MSG_HISTORY_GRID_ID;

// =========================================================================
// Cmdline / message styling constants
// =========================================================================

// --- Cmdline window styling constants (matching macOS) ---
pub const CMDLINE_PADDING: u32 = core.frontend_rules.cmdline_padding_pt; // Padding around content (pixels)
pub const CMDLINE_ICON_SIZE: u32 = core.frontend_rules.cmdline_icon_size_pt; // Icon size (pixels)
// Measured from the content padding, so the icon sits at x = 12 and the text
// at x = 44, where macOS puts them (its cmdlineIconMarginLeft is measured from
// the window edge and already includes the padding). These were 2 and 4, which
// drew the icon at 14 and the text at 36.
pub const CMDLINE_ICON_MARGIN_LEFT: u32 = core.frontend_rules.cmdline_icon_margin_left_pt; // Left margin for icon (pixels)
pub const CMDLINE_ICON_MARGIN_RIGHT: u32 = core.frontend_rules.cmdline_icon_margin_right_pt; // Right margin for icon (pixels)
pub const CMDLINE_BORDER_WIDTH: u32 = 1; // Border width (pixels)
pub const CMDLINE_CORNER_RADIUS: f32 = 8.0; // Corner radius for rounded rect
pub const CMDLINE_SCREEN_MARGIN: u32 = core.frontend_rules.cmdline_screen_margin_pt; // Margin from screen edges (matching macOS cmdlineScreenMargin)

// --- Msg_show window styling constants ---
pub const MSG_PADDING: u32 = core.frontend_rules.msg_padding_pt; // Padding around content (pixels)

// --- Copy-content button (decorated cmdline / message surfaces) ---
// Unscaled base sizes; every consumer runs them through App.scalePx.
pub const COPY_BUTTON_SIZE: u32 = core.frontend_rules.copy_button_size_pt; // Icon box / hit area (pixels)
pub const COPY_BUTTON_MARGIN_LEFT: u32 = core.frontend_rules.copy_button_margin_left_pt; // Gap from grid content (pixels)
pub const COPY_BUTTON_MARGIN_RIGHT: u32 = core.frontend_rules.copy_button_margin_right_pt; // Gap from trailing edge (pixels)
/// Vertices the copy button consumes: one SDF quad for the icon plus one for
/// the hover wash behind it.
pub const COPY_ICON_VERTS: usize = 12;

// =========================================================================
// Scrollbar throttle
// =========================================================================

pub const SCROLLBAR_THROTTLE_MS: i64 = 32; // ~30fps for smooth but not excessive updates

// =========================================================================
// Global variables
// =========================================================================

// Global exit code for Nvy-style exit (returned from main instead of ExitProcess)
pub var g_exit_code: std.atomic.Value(u8) = std.atomic.Value(u8).init(0);
// Failure/success epochs are the durable retry state. PostMessageW is only a
// wakeup; the UI thread never clears a producer-owned pending flag, so a
// failure racing an older success observation cannot be lost.
pub var g_flush_retry_failure_epoch: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);
pub var g_flush_retry_success_epoch: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);
pub var g_flush_retry_delivery_failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
pub var g_external_create_retry_delivery_failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
pub var g_device_lost_retry_delivery_failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
pub var g_main_size_replay_delivery_failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
pub var g_external_size_replay_delivery_failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
var g_next_window_wake_cookie: std.atomic.Value(usize) = std.atomic.Value(usize).init(1);

pub fn nextWindowWakeCookie() usize {
    var cookie = g_next_window_wake_cookie.fetchAdd(1, .monotonic);
    if (cookie == 0) cookie = g_next_window_wake_cookie.fetchAdd(1, .monotonic);
    return cookie;
}

// --- Startup timing globals ---
pub var g_startup_freq: c.LARGE_INTEGER = undefined;
pub var g_startup_t0: c.LARGE_INTEGER = undefined;

// =========================================================================
// Type definitions
// =========================================================================

/// Pending external window creation request
pub const PendingExternalWindow = struct {
    grid_id: i64,
    win: i64,
    rows: u32,
    cols: u32,
    start_row: i32, // -1 if no position info (cmdline, etc.)
    start_col: i32,
    /// Monotonic identifier assigned by onExternalWindow at enqueue.
    /// The corresponding WM_APP_CREATE_EXTERNAL_WINDOW message carries
    /// this value in lParam so the UI-thread handler can dequeue the
    /// exact request the message was posted for. Without this, an old-
    /// session WM_APP_CREATE message could pick up a same-grid_id new-
    /// session request that landed in the queue after a session reset.
    /// Coalescing same-grid_id requests in onExternalWindow preserves
    /// the existing entry's seq so the original posted message still
    /// matches.
    seq: u64,
    /// App.external_session_generation when the core asked for this window.
    /// Read at request time: a create still queued across on_restart /
    /// on_connect belongs to the old session, whatever the counter says when
    /// the UI thread gets to it.
    session_generation: u64,
    /// Set while the UI thread is attempting the fallible HWND/renderer/map
    /// creation. The request stays queued until every step succeeds so a
    /// transient failure can be retried without allocating another entry.
    create_in_progress: bool = false,
    /// Incremented whenever a same-grid lifecycle callback replaces the
    /// geometry while this request is being created from an older snapshot.
    update_revision: u64 = 0,
    /// A close received while create_in_progress cannot remove this storage;
    /// the UI thread observes this flag and tears down any just-published HWND.
    cancel_requested: bool = false,
};

/// CPU-side surface state shared between external windows and pending
/// external vertices. Holds vertex storage, grid dimensions, dirty
/// tracking, and cursor row info. GPU resources (VBs, scratch buffers)
/// remain on the owning window struct.
/// One grid placed on one surface, mirroring `zonvie_layer` in
/// include/zonvie_core.h.
pub const SurfaceLayer = struct {
    grid_id: i64,
    anchor_grid: i64,
    x_px: i32,
    y_px: i32,
    rows: u32,
    cols: u32,
    z: i32,
    follows_scroll: bool,
    /// The layer accepts mouse input. A hit test must skip a layer without
    /// it -- Neovim refuses an event addressed to such a window rather than
    /// passing it to what is behind.
    mouse_enabled: bool = true,
    /// A floating window (Neovim zindex > 0), not a split.
    is_float: bool = false,
    /// Neovim's message grid (ZONVIE_LAYER_MSG). It is also is_float, but
    /// iBelowFloats keeps it.
    is_msg: bool = false,
    /// ZONVIE_LAYER_TRANSLUCENT: its blended backgrounds composite over the
    /// layers beneath, so its rows are never reset before they are drawn and
    /// its pixels are never carried by a scroll copy.
    is_translucent: bool = false,
    /// ZONVIE_LAYER_SHADER_CHAIN: the layer's window has a shader chain of
    /// its own (zonvie.shader.use(name, { win })). Its cell text is in a band
    /// of the surface's plane, so fillShaderLayers gives it the surface cell.
    has_shader_chain: bool = false,
    /// A grid drawn in its own font (on_grid_font), stamped at commit
    /// (App.commitGridFonts): its cell and the pixel box the core clips it
    /// to, margin included. 0 = the surface's cell.
    font_cell_w_px: u32 = 0,
    font_cell_h_px: u32 = 0,
    font_extent_w_px: u32 = 0,
    font_extent_h_px: u32 = 0,

    /// Whether the layer is a win_float_pos float: the message grid carries
    /// `is_float` too and is none (Linux shader_inputs.layerIsFloat). What
    /// iBelowFloats leaves out, and what a window chain treats as a float.
    pub fn isWinFloat(self: SurfaceLayer) bool {
        return self.is_float and !self.is_msg;
    }

    pub fn rowHeightPx(self: SurfaceLayer, surface_row_h_px: i32) i32 {
        return if (self.font_cell_h_px > 0) @intCast(self.font_cell_h_px) else surface_row_h_px;
    }

    pub fn cellWidthPx(self: SurfaceLayer, surface_cell_w_px: i32) i32 {
        return if (self.font_cell_w_px > 0) @intCast(self.font_cell_w_px) else surface_cell_w_px;
    }

    pub fn widthPx(self: SurfaceLayer, surface_cell_w_px: i32) i32 {
        return if (self.font_extent_w_px > 0) @intCast(self.font_extent_w_px) else @as(i32, @intCast(self.cols)) * surface_cell_w_px;
    }

    /// Rows [start, end) as a layer-local pixel band [top, bottom). A grid in
    /// its own font is clipped to its extent, and its last row reaches the
    /// extent's bottom: the core draws the bottom margin with that row.
    pub fn rowsBandPx(self: SurfaceLayer, start: u32, end: u32, surface_row_h_px: i32) [2]i32 {
        const h = self.rowHeightPx(surface_row_h_px);
        var top: i32 = @as(i32, @intCast(start)) * h;
        var bottom: i32 = @as(i32, @intCast(end)) * h;
        if (self.font_extent_h_px > 0) {
            const ext: i32 = @intCast(self.font_extent_h_px);
            if (end >= self.rows) bottom = ext;
            top = @min(top, ext);
            bottom = @min(bottom, ext);
        }
        return .{ top, bottom };
    }

    /// The rows a surface band [band_top, band_bottom) reaches in a layer at
    /// `origin_y_px` holding `row_count` rows, inclusive. A band that meets
    /// only a font grid's bottom margin reaches its last row.
    pub fn rowsForBand(self: SurfaceLayer, band: core.damage_bands.Band, origin_y_px: i32, row_count: u32, surface_row_h_px: i32) ?[2]u32 {
        const h = self.rowHeightPx(surface_row_h_px);
        var r = core.damage_bands.layerRowsForBand(band, origin_y_px, row_count, h);
        if (self.font_extent_h_px == 0 or row_count == 0 or row_count < self.rows) return r;
        const margin_top = origin_y_px + @as(i32, @intCast(row_count)) * h;
        const margin_bottom = origin_y_px + self.rowsBandPx(0, row_count, surface_row_h_px)[1];
        if (margin_bottom <= margin_top or band.top_px >= margin_bottom or band.bottom_px <= margin_top) return r;
        const last = row_count - 1;
        r = if (r) |x| .{ @min(x[0], last), last } else .{ last, last };
        return r;
    }
};

/// A grid's own font as on_grid_font reports it, published at commit.
pub const GridFontPx = struct {
    font_id: u32,
    cell_w_px: u32,
    cell_h_px: u32,
    extent_w_px: u32,
    extent_h_px: u32,
};

pub const GridFonts = std.AutoHashMapUnmanaged(i64, GridFontPx);

fn gridFontIn(fonts: *const GridFonts, grid_id: i64) ?GridFontPx {
    if (fonts.count() == 0) return null;
    return fonts.get(grid_id);
}

/// Stamp `fonts` into the layer list `tbs` is about to commit. `changed`: the
/// table moved, so a surface whose committed layers no longer match it
/// re-stages them; otherwise only a list this flush staged is stamped.
/// False when a restage could not be allocated.
fn stampLayerFonts(alloc: std.mem.Allocator, budget: *core.render_layout.Budget, fonts: *const GridFonts, tbs: *TripleBufferedSurface, changed: bool) bool {
    if (tbs.flush_layers == null) {
        if (!changed) return true;
        const committed = tbs.committed_layers.slice();
        const stale = for (committed) |l| {
            if (!layerFontMatches(l, gridFontIn(fonts, l.grid_id))) break true;
        } else false;
        if (!stale) return true;
        var copy = tbs.prepareLayers(alloc, budget, committed.len) catch {
            if (applog.isEnabled()) applog.appLog("[font_slot] layer restage failed\n", .{});
            return false;
        };
        @memcpy(copy.items[0..committed.len], committed);
        tbs.stageLayers(copy);
    }
    const staged = &tbs.flush_layers.?;
    for (staged.items[0..staged.len]) |*l| setLayerFont(l, gridFontIn(fonts, l.grid_id));
    return true;
}

fn layerFontMatches(l: SurfaceLayer, gf: ?GridFontPx) bool {
    var probe = l;
    setLayerFont(&probe, gf);
    return probe.font_cell_w_px == l.font_cell_w_px and probe.font_cell_h_px == l.font_cell_h_px and
        probe.font_extent_w_px == l.font_extent_w_px and probe.font_extent_h_px == l.font_extent_h_px;
}

fn setLayerFont(l: *SurfaceLayer, gf: ?GridFontPx) void {
    const f = gf orelse GridFontPx{ .font_id = 0, .cell_w_px = 0, .cell_h_px = 0, .extent_w_px = 0, .extent_h_px = 0 };
    l.font_cell_w_px = f.cell_w_px;
    l.font_cell_h_px = f.cell_h_px;
    l.font_extent_w_px = f.extent_w_px;
    l.font_extent_h_px = f.extent_h_px;
}

/// Hand a surface's renderer iRootRows and iLayers for its custom shader
/// (core.fillLayers). `layers` is the paint's pinned list, root first;
/// rects are placed from `origin`, the renderer's iGridOrigin, by each
/// layer's offset from the root. Layers are placed in global cells
/// (`cell_w_px`/`row_h_px`) whatever the root's font; under a root in its
/// own font every layer has a band of its own, as the core writes it. The
/// buffer holds the topmost layers, the ones the table can list.
pub fn fillShaderLayers(r: anytype, layers: []const SurfaceLayer, origin: [2]f32, cell_w_px: u32, row_h_px: u32) void {
    var in: [256]core.zonvie_shader_layer = undefined;
    const root_rows: u32 = if (layers.len != 0) layers[0].rows else 0;
    const n = shaderLayerRects(layers, origin, cell_w_px, row_h_px, &in);
    var u: core.zonvie_shader_uniforms = .{};
    core.fillLayers(&u, in[0..n], root_rows);
    r.shader_root_rows = u.iRootRows;
    r.shader_layer_count = u.iLayerCount;
    r.shader_layers = u.iLayers;
}

/// UI thread, ctx_mu held, before a surface's row frame: make the
/// renderer's window-chain states match the committed layout `layers` and
/// the names last read (app.window_chain_names). `root_grid_id` is the
/// grid of the surface's root layer, the one its row frame is given: it
/// decides whether the root is a window (rootGridIsWindow), here and in the
/// frame's window stage alike. `unnamed_key` is the surface's
/// own (see below). A surface with no flagged layer and no state does
/// nothing more than look at the flags.
pub fn reconcileSurfaceWindowChains(app: *App, g: *d3d11.Renderer, all_layers: []const SurfaceLayer, root_grid_id: i64, unnamed_key: *u64) void {
    const layers = surfaceWindowLayers(all_layers, root_grid_id);
    if (g.window_chain_count == 0) {
        const any = for (layers) |l| {
            if (l.has_shader_chain) break true;
        } else false;
        if (!any) {
            unnamed_key.* = 0;
            // Within every limit: the next time one is passed is logged.
            g.window_chain_limit_logged = 0;
            return;
        }
    }
    const cell_w_px: i32 = @intCast(@max(1, app.cell_w_px));
    const row_h_px: i32 = @intCast(app.rowHeightPx());
    const names = app.window_chain_names[0..app.window_chain_name_count];
    var cands: [core.frontend_rules.window_chain_flagged_layers_max]core.frontend_rules.WindowChainCandidate = undefined;
    var n: usize = 0;
    var flagged: usize = 0;
    for (layers) |l| {
        if (!l.has_shader_chain) continue;
        flagged += 1;
        if (n == cands.len) continue;
        cands[n] = .{
            .grid_id = l.grid_id,
            .z = l.z,
            .w_px = @intCast(@max(0, l.widthPx(cell_w_px))),
            .h_px = @intCast(@max(0, l.rowsBandPx(0, l.rows, row_h_px)[1])),
            .flagged = true,
            .cols = l.cols,
            .rows = l.rows,
        };
        n += 1;
    }
    g.noteWindowChainLimit(.flagged_layers, flagged);
    var wants: [d3d11.max_window_chains]d3d11.WindowChainWant = undefined;
    const k = core.frontend_rules.windowChainWants(cands[0..n], names, &wants);
    var kinds: [d3d11.max_window_chains]d3d11.WindowChainKind = undefined;
    for (wants[0..k], kinds[0..k]) |w, *kind| {
        kind.* = for (layers) |l| {
            if (l.grid_id == w.grid_id) break .{ .is_float = l.isWinFloat(), .translucent = l.is_translucent };
        } else .{ .is_float = false, .translucent = false };
    }
    g.reconcileWindowChains(wants[0..k], kinds[0..k]);
    // A flagged window the names do not list got its grid after they were
    // read. The read takes the core's grid lock, which this paint must not,
    // so WM_APP_SHADER_CHAINS makes it; once per set of such windows, so a
    // window the core still lists no name for does not post every paint.
    const unnamed = core.frontend_rules.windowChainUnnamedKey(cands[0..n], names);
    if (unnamed != unnamed_key.*) {
        unnamed_key.* = unnamed;
        if (unnamed != 0) if (app.hwnd) |hwnd| {
            if (app.shader_chains_posted.cmpxchgStrong(false, true, .release, .monotonic) == null and
                c.PostMessageW(hwnd, WM_APP_SHADER_CHAINS, 0, 0) == 0)
            {
                app.shader_chains_posted.store(false, .release);
            }
        };
    }
}

/// Read the (grid, chain name) list from the core; when it changed, keep
/// it, repaint the main surface whole and drive a flush (the core resends a
/// surface itself when its cell-text bands change). UI thread, outside any
/// core callback: zonvie_core_shader_window_chains takes the grid lock.
/// Nothing asserts that: this frontend keeps no record of being inside a
/// callback, so each caller has to be one that a message handler reaches
/// directly. Returns whether the list changed.
pub fn syncWindowChainNames(app: *App) bool {
    const corep = app.corep orelse return false;
    var buf: [core.SHADER_WINDOW_CHAINS_MAX]core.zonvie_shader_window_chain = undefined;
    const got: usize = @min(core.zonvie_core_shader_window_chains(corep, &buf, @intCast(buf.len)), buf.len);
    const same = got == app.window_chain_name_count and for (buf[0..got], app.window_chain_names[0..got]) |a, b| {
        if (a.grid_id != b.grid_id or !std.mem.eql(u8, std.mem.sliceTo(&a.name, 0), std.mem.sliceTo(&b.name, 0))) break false;
    } else true;
    if (same) return false;
    @memcpy(app.window_chain_names[0..got], buf[0..got]);
    app.window_chain_name_count = got;
    requestSurfaceFullPaint(app, &app.surf);
    zonvie_core_retry_flush(corep);
    return true;
}

/// The rect list fillShaderLayers hands core.fillLayers, which a window
/// chain's zonvie_shader_fill_window_layer also reads. A layer whose window
/// has a chain of its own has its text in a band, so it gets the surface
/// cell as a root in its own font gives every layer.
pub fn shaderLayerRects(layers: []const SurfaceLayer, origin: [2]f32, cell_w_px: u32, row_h_px: u32, in: *[256]core.zonvie_shader_layer) usize {
    const root_font = layers.len != 0 and layers[0].font_cell_w_px > 0;
    const placed = if (layers.len > 1) layers[1..] else layers[0..0];
    var n: usize = 0;
    for (placed[placed.len - @min(placed.len, in.len) ..]) |l| {
        const font = l.font_cell_w_px > 0;
        in[n] = .{
            .grid_id = l.grid_id,
            .x_px = origin[0] + @as(f32, @floatFromInt(l.x_px)),
            .y_px = origin[1] + @as(f32, @floatFromInt(l.y_px)),
            .w_px = @floatFromInt(if (font) l.font_extent_w_px else l.cols * cell_w_px),
            .h_px = @floatFromInt(if (font) l.font_extent_h_px else l.rows * row_h_px),
            .cell_w_px = @floatFromInt(if (font) l.font_cell_w_px else if (root_font or l.has_shader_chain) cell_w_px else 0),
            .cell_h_px = @floatFromInt(if (font) l.font_cell_h_px else if (root_font or l.has_shader_chain) row_h_px else 0),
            .rows = l.rows,
            .cols = l.cols,
            .z = @intCast(@max(l.z, 0)),
            .flags = core.shaderLayerFlags((if (l.is_float) core.LAYER_FLOAT else 0) |
                (if (l.is_msg) core.LAYER_MSG else 0) |
                (if (l.mouse_enabled) core.LAYER_MOUSE_ENABLED else 0)),
        };
        n += 1;
    }
    return n;
}

/// The row height and cell width of `grid_id`'s layer, or the surface's when
/// it has no font or is not placed. For the cursor, whose rows are its grid's.
pub fn layerCellPx(layers: []const SurfaceLayer, grid_id: i64, surface_cell_w_px: i32, surface_row_h_px: i32) [2]i32 {
    for (layers) |l| {
        if (l.grid_id != grid_id) continue;
        return .{ l.cellWidthPx(surface_cell_w_px), l.rowHeightPx(surface_row_h_px) };
    }
    return .{ surface_cell_w_px, surface_row_h_px };
}

/// A row height: the cell plus 'linespace', floored at 1 (see rowHeightPx).
pub fn rowHeightWithLinespacePx(cell_h_px: u32, linespace_px: i32) u32 {
    const total: i32 = @as(i32, @intCast(cell_h_px)) + linespace_px;
    return if (total < 1) 1 else @intCast(total);
}

/// Immutable while retained by a paint; capacity is reused after retirement.
pub const SurfaceLayers = core.render_layout.List(SurfaceLayer);

pub const SurfaceState = struct {
    row_verts: std.ArrayListUnmanaged(RowVerts) = .empty,
    cursor_verts: std.ArrayListUnmanaged(Vertex) = .empty,
    row_mode: bool = false,
    paint_full: bool = true,
    rows: u32 = 0,
    cols: u32 = 0,
    last_cursor_row: ?u32 = null,

    pub fn truncateRows(self: *SurfaceState, alloc: std.mem.Allocator, needed_rows: u32) usize {
        const start: usize = @intCast(needed_rows);
        if (start >= self.row_verts.items.len) return 0;
        var removed: usize = 0;
        for (self.row_verts.items[start..]) |*rv| {
            removed += rv.verts.items.len;
            rv.verts.deinit(alloc);
            rv.* = .{};
        }
        self.row_verts.shrinkAndFree(alloc, start);
        return removed;
    }

    /// Free CPU-side allocations only. GPU resources (VBs) are owned by the
    /// window struct and must be released separately.
    pub fn deinitCpuState(self: *SurfaceState, alloc: std.mem.Allocator) void {
        self.cursor_verts.deinit(alloc);
        for (self.row_verts.items) |*rv| {
            rv.verts.deinit(alloc);
        }
        self.row_verts.deinit(alloc);
    }
};

// =========================================================================
// Triple-buffered surface types
// =========================================================================

/// One frame's worth of CPU-side vertex data (global grid or external window).
/// Three of these rotate inside TripleBufferedSurface.
/// Row data is accessed via row_map → SlotPool indirection (COW shared slots).
pub const VertexSet = struct {
    row_map: std.ArrayListUnmanaged(RowMapping) = .empty, // logical row → physical slot index
    row_mode: bool = false,
    rows: u32 = 0,
    cols: u32 = 0,
    // Shared font/cell/linespace generation used to build row NDC. Main
    // drawable-only resizes deliberately do not affect this value.
    metrics_gen: u64 = 0,
    /// Rows of the non-root grids this surface places as layers. They rotate
    /// with the root rows, so a paint reads every grid from one commit. The
    /// list never shrinks: a free entry has `grid_id == 0` and keeps its map's
    /// capacity for the next grid.
    layer_rows: std.ArrayListUnmanaged(LayerRows) = .empty,

    pub fn layerRows(self: *const VertexSet, grid_id: i64) ?*const LayerRows {
        for (self.layer_rows.items) |*lr| {
            if (lr.grid_id == grid_id) return lr;
        }
        return null;
    }

    fn layerRowsMut(self: *VertexSet, grid_id: i64) ?*LayerRows {
        for (self.layer_rows.items) |*lr| {
            if (lr.grid_id == grid_id) return lr;
        }
        return null;
    }

    fn freeLayerEntry(alloc: std.mem.Allocator, pool: *SlotPool, lr: *LayerRows) void {
        for (lr.row_map.items) |m| pool.release(alloc, m.slot);
        lr.row_map.items.len = 0;
        lr.grid_id = 0;
    }

    /// Release every layer row slot; entries keep their map capacity.
    pub fn releaseLayerSlots(self: *VertexSet, alloc: std.mem.Allocator, pool: *SlotPool) void {
        for (self.layer_rows.items) |*lr| freeLayerEntry(alloc, pool, lr);
    }

    pub fn ensureRowStorage(self: *VertexSet, alloc: std.mem.Allocator, row: u32) bool {
        const need: usize = @intCast(row + 1);
        if (self.row_map.items.len >= need) return true;
        const old_len = self.row_map.items.len;
        self.row_map.resize(alloc, need) catch return false;
        var i = old_len;
        while (i < need) : (i += 1) {
            self.row_map.items[i] = .{};
        }
        return true;
    }

    /// Release all slots in this set's row_map via pool, then clear the map.
    pub fn releaseAllSlots(self: *VertexSet, alloc: std.mem.Allocator, pool: *SlotPool) void {
        for (self.row_map.items) |*m| {
            if (m.slot != SLOT_NONE) {
                pool.release(alloc, m.slot);
                m.slot = SLOT_NONE;
            }
        }
    }

    /// Recompute total vertex count by summing slot verts.
    pub fn recomputeVertCount(self: *const VertexSet, pool: *const SlotPool) usize {
        var total: usize = 0;
        for (self.row_map.items) |m| {
            if (m.slot != SLOT_NONE) {
                total += pool.slotPtrConst(m.slot).verts.items.len;
            }
        }
        return total;
    }

    /// Free VertexSet-owned arrays. Slot memory is owned by SlotPool.
    /// Caller must releaseAllSlots and releaseLayerSlots before calling this.
    pub fn deinitCpu(self: *VertexSet, alloc: std.mem.Allocator) void {
        self.row_map.deinit(alloc);
        for (self.layer_rows.items) |*lr| lr.row_map.deinit(alloc);
        self.layer_rows.deinit(alloc);
    }
};

/// One non-root grid's rows inside a VertexSet, slots from the surface's pool.
pub const LayerRows = struct {
    grid_id: i64 = 0,
    row_map: std.ArrayListUnmanaged(RowMapping) = .empty,
};

/// What the core changed in one layer grid since the last paint, for the
/// paint to turn into redraw rows and a GPU copy.
pub const LayerDamage = struct {
    grid_id: i64 = 0,
    rows: std.DynamicBitSetUnmanaged = .{},
    full: bool = false,
    scroll: ?LayerScroll = null,
    /// What the grid's sideways view did (zonvie_core_grid_horizontal_shift_locked).
    hshift: HShiftDamage = .none,
    /// The open flush's entry only: the core was asked for this flush's
    /// shift, which it reports once per grid per flush.
    hshift_asked: bool = false,

    fn markRows(self: *LayerDamage, row_start: usize, row_end: usize) void {
        const end = @min(row_end, self.rows.bit_length);
        const start = @min(row_start, end);
        if (start == end) return;
        self.rows.setRangeValue(.{ .start = start, .end = end }, true);
    }

    /// Fold a shift into this damage: the bits travel with the rows, the band
    /// it vacated is owed, and the rest of the region is a GPU copy the paint
    /// still owes. Two shifts of different regions cannot be one copy, so
    /// neither runs and both regions are redrawn.
    fn addShift(self: *LayerDamage, s: LayerScroll) void {
        // Vertical wins: rows that moved are not the painted rows moved sideways.
        self.hshift = .reset;
        render_pipeline_helpers.shiftRowBits(&self.rows, s.row_start, s.row_end, s.rows_delta);
        const shift: u32 = @intCast(@abs(s.rows_delta));
        if (s.rows_delta > 0) {
            self.markRows(s.row_end - shift, s.row_end);
        } else {
            self.markRows(s.row_start, s.row_start + shift);
        }
        switch (render_pipeline_helpers.mergeLayerScroll(self.scroll, s)) {
            .accumulate => |merged| self.scroll = merged,
            .conflict => |both| {
                self.markRows(both.old.row_start, both.old.row_end);
                self.markRows(both.new.row_start, both.new.row_end);
                self.scroll = null;
            },
        }
    }
};

/// Whether a paint redraws any content row of its surface: a root row of its
/// redraw set, taken before the cursor's erase rows join it, or a row a
/// layer's damage names. On a multigrid surface the text is all in layers, so
/// the root's rows alone say nothing about whether content was drawn.
pub fn paintDrawsContentRows(root_rows: []const u32, layer_damage: []const LayerDamage) bool {
    if (root_rows.len != 0) return true;
    for (layer_damage) |d| {
        if (d.full or d.rows.findFirstSet() != null) return true;
    }
    return false;
}

/// Per-grid damage, kept in a list that never shrinks so its bitsets are
/// reused; entries past `len` are free.
pub const LayerDamageList = struct {
    items: std.ArrayListUnmanaged(LayerDamage) = .empty,
    len: usize = 0,

    pub fn slice(self: *const LayerDamageList) []const LayerDamage {
        return self.items.items[0..self.len];
    }

    pub fn find(self: *const LayerDamageList, grid_id: i64) ?*const LayerDamage {
        for (self.items.items[0..self.len]) |*d| {
            if (d.grid_id == grid_id) return d;
        }
        return null;
    }

    /// The entry for `grid_id`, sized to `rows`, added clear when missing.
    /// Null on allocation failure, in which case the caller owes a full paint.
    fn getOrAdd(self: *LayerDamageList, alloc: std.mem.Allocator, grid_id: i64, rows: usize) ?*LayerDamage {
        const d = for (self.items.items[0..self.len]) |*d| {
            if (d.grid_id == grid_id) break d;
        } else blk: {
            if (self.len == self.items.items.len) self.items.append(alloc, .{}) catch return null;
            const d = &self.items.items[self.len];
            self.len += 1;
            d.grid_id = grid_id;
            d.full = false;
            d.scroll = null;
            d.hshift = .none;
            d.hshift_asked = false;
            if (d.rows.bit_length > 0) d.rows.unsetAll();
            break :blk d;
        };
        if (d.rows.bit_length < rows) d.rows.resize(alloc, rows, false) catch return null;
        return d;
    }

    pub fn clear(self: *LayerDamageList) void {
        self.len = 0;
    }

    fn deinit(self: *LayerDamageList, alloc: std.mem.Allocator) void {
        for (self.items.items) |*d| d.rows.deinit(alloc);
        self.items.deinit(alloc);
        self.len = 0;
    }
};

/// Cursor publication is independent from the O(rows) row-map
/// snapshot. Cursor callbacks replace this complete (small) buffer, so a
/// cursor-only flush can rotate one of these sets without cloning row slots.
pub const CursorSet = struct {
    verts: std.ArrayListUnmanaged(Vertex) = .empty,
    last_cursor_row: ?u32 = null,

    fn deinit(self: *CursorSet, alloc: std.mem.Allocator) void {
        self.verts.deinit(alloc);
    }
};

/// Snapshot returned by acquireForPaint.
pub const PaintSnapshot = struct {
    committed_index: u8,
    cursor_index: u8,
    paint_full: bool,
    /// Scroll state bundled with this committed set (consumed atomically).
    scroll_rect: ?c.RECT = null,
    scroll_dy_px: i32 = 0,
    vb_shift: i32 = 0,
    /// Scroll region in rows, matching remapRowSlots' [row_start, row_end).
    scroll_row_start: u32 = 0,
    scroll_row_end: u32 = 0,
    /// See LayerScroll.view_moved.
    scroll_view_moved: bool = false,
    /// What the root grid's sideways view did since the last paint.
    root_hshift: HShiftDamage = .none,
    /// Layer list bundled with this committed set, so a paint sees the layers
    /// and the vertices they place from the same transaction.
    layers: SurfaceLayers = .{},
    /// Which grid owns the cursor in this committed set, from the same
    /// transaction as the cursor vertices themselves.
    cursor_layer_grid_id: i64 = 1,
    /// Layer damage taken with this snapshot. Owned by the outermost paint
    /// until the next one; empty for a re-entrant paint.
    layer_damage: []const LayerDamage = &.{},
};

/// Triple-buffered surface: lock-free vertex handoff from core thread to UI thread.
///
/// Protocol:
///  - Core thread calls beginFlush/commitFlush around vertex generation.
///  - UI thread calls acquireForPaint/releaseFromPaint around WM_PAINT.
///  - rotation_mu protects index rotation and dirty state (short critical sections only).
///  - Vertex data in the write set is accessed lock-free by the core thread during flush.
///  - Vertex data in the committed set is accessed lock-free by the UI thread during paint.
pub const TripleBufferedSurface = struct {
    pub const SET_COUNT = render_pipeline_helpers.SparseRowSyncStorage.set_count;
    sets: [SET_COUNT]VertexSet = .{ .{}, .{}, .{} },
    pool: SlotPool = .{}, // Shared slot pool across all sets
    /// The grid this surface's rows belong to: 1 for the main window, its
    /// own grid for an external one. Cursor rows are rows of the cursor's
    /// grid, so they name root rows only when that grid is this one.
    root_grid_id: i64 = 1,

    // --- rotation_mu protects these fields ---
    rotation_mu: std.Io.Mutex = .init,
    write_index: u8 = 0,
    committed_index: u8 = 1,
    is_in_flush: bool = false,

    // Per-set UI read refcount (rotation_mu protected).
    // Re-entrant WM_PAINT: DXGIs Present/ResizeBuffers can pump messages,
    // causing same-thread re-entrant WM_PAINT. A simple bool would break
    // when the inner paint releases the outer paints protection.
    ui_read_refcount: [SET_COUNT]u32 = .{ 0, 0, 0 },

    // The cursor rotates under the same lock as the row sets, but has its
    // own read refs so cursor-only flushes never touch the row_map.
    main_cursor_sets: [SET_COUNT]CursorSet = .{ .{}, .{}, .{} },
    main_cursor_write_index: u8 = 0,
    main_cursor_committed_index: u8 = 1,
    main_cursor_in_flush: bool = false,
    main_cursor_flush_paint_full: bool = false,
    main_cursor_flush_old_row: ?u32 = null,
    main_cursor_flush_new_row: ?u32 = null,
    main_cursor_ui_read_refcount: [SET_COUNT]u32 = .{ 0, 0, 0 },

    // Dirty state accumulation (rotation_mu protected, WM_PAINT clears).
    pending_dirty: std.DynamicBitSetUnmanaged = .{},
    pending_paint_full: bool = true,

    // Flush-local dirty state plus the per-set sparse catch-up history.
    // Extracted as a production type so partial allocation failures can be
    // exhaustively tested on non-Windows hosts without importing Win32.
    sparse_sync: render_pipeline_helpers.SparseRowSyncStorage = .{},
    flush_paint_full: bool = false,
    flush_requires_full_sync: bool = false,

    // Flush-local scroll state (core thread only, no lock needed).
    // Accumulated by onGridRowScroll during a single flush.
    flush_scroll_rect: ?c.RECT = null,
    flush_scroll_dy_px: i32 = 0,
    flush_vb_shift: i32 = 0,
    // Scroll region bounds in rows, matching remapRowSlots' [row_start, row_end).
    // Used by applyScrollShift to limit shiftRowVBs to the same range.
    flush_scroll_row_start: u32 = 0,
    flush_scroll_row_end: u32 = 0,
    /// See LayerScroll.view_moved.
    flush_scroll_view_moved: bool = false,
    /// The root grid's sideways shift in the open flush (core thread), and
    /// whether the core was asked for it yet.
    flush_root_hshift: HShiftDamage = .none,
    flush_root_hshift_asked: bool = false,
    /// Merged from flush_root_hshift at commitFlush, consumed at
    /// acquireForPaint (rotation_mu).
    pending_root_hshift: HShiftDamage = .none,

    // Layer list for this surface. Staged by on_surface_layout during a flush
    // and promoted at commitFlush, so layers and the vertices they place
    // become visible in the same transaction.
    flush_layers: ?SurfaceLayers = null,
    committed_layers: SurfaceLayers = .{},
    spare_layers: SurfaceLayers = .{},
    /// Which grid owns the surface's one cursor. Staged by the cursor
    /// callback and promoted with the cursor set.
    flush_cursor_layer_grid_id: ?i64 = null,
    committed_cursor_layer_grid_id: i64 = 1,

    /// Layer damage of the open flush (core thread), accumulated since the
    /// last paint (rotation_mu), and taken by the outermost paint (UI thread).
    flush_layer_damage: LayerDamageList = .{},
    pending_layer_damage: LayerDamageList = .{},
    paint_layer_damage: LayerDamageList = .{},

    // Pending scroll state (rotation_mu protected).
    // Merged from flush_scroll_* at commitFlush, consumed at acquireForPaint.
    pending_scroll_rect: ?c.RECT = null,
    pending_scroll_dy_px: i32 = 0,
    pending_vb_shift: i32 = 0,
    pending_scroll_row_start: u32 = 0,
    pending_scroll_row_end: u32 = 0,
    pending_scroll_view_moved: bool = false,

    // Paint-time dirty snapshot (rotation_mu protected, persistent, no per-paint alloc).
    paint_dirty_snapshot: std.DynamicBitSetUnmanaged = .{},
    paint_nesting: u32 = 0,

    /// Begin a flush cycle. Picks a free write set and catches up only slot
    /// mappings changed since that set's previous publication.
    /// Returns false on alloc failure or no free set (caller should abort flush).
    pub fn beginFlush(self: *TripleBufferedSurface, alloc: std.mem.Allocator) bool {
        var picked: ?u8 = null;
        var ci: u8 = undefined;

        {
            self.rotation_mu.lockUncancelable(core.clock.io());
            defer self.rotation_mu.unlock(core.clock.io());
            ci = self.committed_index;
            var best_cost: usize = std.math.maxInt(usize);
            for (0..SET_COUNT) |i| {
                const idx: u8 = @intCast(i);
                if (idx != ci and self.ui_read_refcount[i] == 0) {
                    const cost = if (self.sparse_sync.row_sync_full[i])
                        std.math.maxInt(usize)
                    else
                        self.sparse_sync.row_sync_rows[i].items.len;
                    if (picked == null or cost < best_cost) {
                        picked = idx;
                        best_cost = cost;
                    }
                }
            }
            if (picked == null) return false;
            self.write_index = picked.?;
        }

        const wi = picked.?;

        // Recover a previously partial sparse-storage grow before any write
        // set mutation. The common case is an allocation-free readiness check.
        if (!self.prepareRowSyncTracking(alloc, self.sets[ci].row_map.items.len)) return false;

        const perf_enabled = applog.isEnabled();
        var sync_freq: c.LARGE_INTEGER = undefined;
        var sync_start: c.LARGE_INTEGER = undefined;
        if (perf_enabled) {
            _ = c.QueryPerformanceFrequency(&sync_freq);
            _ = c.QueryPerformanceCounter(&sync_start);
        }
        const sparse_row_count = self.sparse_sync.row_sync_rows[wi].items.len;
        const did_full_sync = self.sparse_sync.row_sync_full[wi] or
            self.sets[wi].row_map.items.len != self.sets[ci].row_map.items.len;

        // Bring only mappings changed while this set was spare/read-owned up
        // to the committed snapshot. Dimension/layout barriers use the old
        // full clone path, but steady one-row updates touch one mapping.
        if (!self.syncVertexSetForWrite(alloc, wi, ci)) return false;
        if (!self.copyLayerRows(alloc, wi, ci)) return false;

        if (perf_enabled) {
            var sync_end: c.LARGE_INTEGER = undefined;
            _ = c.QueryPerformanceCounter(&sync_end);
            const sync_us: i64 = if (sync_freq.QuadPart > 0)
                @divTrunc((sync_end.QuadPart - sync_start.QuadPart) * 1_000_000, sync_freq.QuadPart)
            else
                0;
            applog.appLog(
                "[perf] tbs_begin_sync rows={d} sparse_rows={d} full={d} total_us={d}\n",
                .{ self.sets[ci].row_map.items.len, sparse_row_count, @intFromBool(did_full_sync), sync_us },
            );
        }

        // Clear flush-local dirty state.
        self.sparse_sync.clearFlushDirty();
        self.sparse_sync.clearFlushMapping();
        self.flush_layer_damage.clear();
        self.flush_paint_full = false;
        self.flush_requires_full_sync = false;

        // Clear flush-local scroll state.
        self.flush_scroll_rect = null;
        self.flush_scroll_dy_px = 0;
        self.flush_vb_shift = 0;
        self.flush_scroll_row_start = 0;
        self.flush_scroll_row_end = 0;
        self.flush_scroll_view_moved = false;
        self.flush_root_hshift = .none;
        self.flush_root_hshift_asked = false;

        self.is_in_flush = true;
        return true;
    }

    /// Reserve persistent sparse-sync state. This storage is core-owned and
    /// may be resized while a UI reader holds a VertexSet; row maps themselves
    /// are never reallocated through this method.
    pub fn prepareRowSyncTracking(self: *TripleBufferedSurface, alloc: std.mem.Allocator, row_count: usize) bool {
        self.sparse_sync.prepare(alloc, row_count) catch return false;
        std.debug.assert(self.sparse_sync.isReady(row_count));
        return true;
    }

    /// Mark a visual row dirty without claiming that its slot mapping changed
    /// (cursor damage uses this path).
    pub fn markFlushDirtyRow(self: *TripleBufferedSurface, row: usize) bool {
        return self.sparse_sync.markFlushDirtyRow(row);
    }

    /// Mark a row whose logical-to-physical slot mapping changed, and mark it
    /// visually dirty as well.
    pub fn markFlushRowChanged(self: *TripleBufferedSurface, row: usize) bool {
        if (!self.markFlushDirtyRow(row)) return false;
        return self.markFlushMappingChanged(row);
    }

    /// Record a mapping-only change, such as a non-vacated scroll row that is
    /// moved by Present1 instead of redrawn.
    pub fn markFlushMappingChanged(self: *TripleBufferedSurface, row: usize) bool {
        return self.sparse_sync.markFlushMappingRow(row);
    }

    pub fn requireFullRowSync(self: *TripleBufferedSurface) void {
        self.flush_requires_full_sync = true;
    }

    /// Replace the complete cursor buffer for this flush. The
    /// candidate is reserved before any bytes are overwritten, so OOM leaves
    /// the last committed cursor intact and the caller can abort the flush.
    pub fn storeMainCursor(
        self: *TripleBufferedSurface,
        alloc: std.mem.Allocator,
        verts: []const Vertex,
        last_cursor_row: ?u32,
    ) bool {
        if (!self.main_cursor_in_flush) {
            const pick = self.pickCursorCandidate() orelse return false;
            self.main_cursor_sets[pick.picked].verts.ensureTotalCapacity(alloc, verts.len) catch return false;
            self.main_cursor_write_index = pick.picked;
            self.main_cursor_flush_paint_full = false;
            self.main_cursor_flush_old_row = self.main_cursor_sets[pick.committed].last_cursor_row;
            self.main_cursor_in_flush = true;
        } else {
            self.main_cursor_sets[self.main_cursor_write_index].verts.ensureTotalCapacity(alloc, verts.len) catch return false;
        }

        const dst = &self.main_cursor_sets[self.main_cursor_write_index];
        dst.verts.clearRetainingCapacity();
        dst.verts.appendSliceAssumeCapacity(verts);
        dst.last_cursor_row = last_cursor_row;
        self.main_cursor_flush_new_row = last_cursor_row;
        return true;
    }

    /// The cursor row this flush has staged, or the committed one when it has
    /// staged none. Core thread only.
    pub fn stagedCursorRow(self: *const TripleBufferedSurface) ?u32 {
        const idx = if (self.main_cursor_in_flush) self.main_cursor_write_index else self.main_cursor_committed_index;
        return self.main_cursor_sets[idx].last_cursor_row;
    }

    /// Whether every row of the write set holds content the core has sent,
    /// so a row shift carries only rows that exist. A new row starts with no
    /// slot; one a shift vacates keeps its slot until the core resends it.
    pub fn writeSetRowsSeeded(self: *TripleBufferedSurface, total_rows: u32) bool {
        const ws = self.writeSet();
        if (!ws.row_mode or ws.row_map.items.len < total_rows) return false;
        for (ws.row_map.items[0..total_rows]) |mapping| {
            if (mapping.slot == SLOT_NONE) return false;
        }
        return true;
    }

    /// Reserve the cursor candidate selected by storeMainCursor without
    /// publishing it. External-window seed application uses this to keep all
    /// fallible allocations ahead of its row/cursor publication phase.
    pub fn reserveMainCursorCapacity(
        self: *TripleBufferedSurface,
        alloc: std.mem.Allocator,
        vert_count: usize,
    ) bool {
        var candidate = self.main_cursor_write_index;
        if (!self.main_cursor_in_flush) {
            candidate = (self.pickCursorCandidate() orelse return false).picked;
        }
        self.main_cursor_sets[candidate].verts.ensureTotalCapacity(alloc, vert_count) catch return false;
        return true;
    }

    /// The first cursor set that is neither committed nor held by a UI
    /// reader, with the committed index read under the same lock.
    fn pickCursorCandidate(self: *TripleBufferedSurface) ?struct { picked: u8, committed: u8 } {
        self.rotation_mu.lockUncancelable(core.clock.io());
        defer self.rotation_mu.unlock(core.clock.io());
        const ci = self.main_cursor_committed_index;
        for (0..SET_COUNT) |i| {
            const idx: u8 = @intCast(i);
            if (idx != ci and self.main_cursor_ui_read_refcount[i] == 0) return .{ .picked = idx, .committed = ci };
        }
        return null;
    }

    pub fn markFlushPaintFull(self: *TripleBufferedSurface) void {
        if (self.is_in_flush) self.flush_paint_full = true;
        if (self.main_cursor_in_flush) self.main_cursor_flush_paint_full = true;
    }

    /// Cancel a flush (reset is_in_flush without committing).
    pub fn cancelFlush(self: *TripleBufferedSurface) void {
        if (self.is_in_flush) self.sparse_sync.row_sync_full[self.write_index] = true;
        // An aborted flush's staged state must not be promoted by the next
        // successful commit: the core re-sends everything after an abort.
        if (self.flush_layers) |*staged| staged.deinit();
        self.flush_layers = null;
        self.flush_cursor_layer_grid_id = null;
        self.flush_layer_damage.clear();
        self.is_in_flush = false;
        self.main_cursor_in_flush = false;
        self.main_cursor_flush_paint_full = false;
        self.main_cursor_flush_old_row = null;
        self.main_cursor_flush_new_row = null;
    }

    /// Stage this surface's layer list. Core thread, inside the flush bracket.
    pub fn stageLayers(self: *TripleBufferedSurface, layers: SurfaceLayers) void {
        if (self.flush_layers) |*staged| staged.deinit();
        self.flush_layers = layers;
    }

    pub fn prepareLayers(self: *TripleBufferedSurface, alloc: std.mem.Allocator, budget: *core.render_layout.Budget, count: usize) !SurfaceLayers {
        try self.spare_layers.resize(alloc, budget, count);
        const layers = self.spare_layers;
        self.spare_layers = .{};
        return layers;
    }

    /// Stage which grid owns the surface's one cursor. Promoted with the
    /// cursor set, so a paint never pairs one grid's origin with another
    /// grid's cursor vertices.
    pub fn stageCursorLayerGrid(self: *TripleBufferedSurface, grid_id: i64) void {
        self.flush_cursor_layer_grid_id = grid_id;
    }

    /// The cursor's owning grid as this flush sees it: the value staged in
    /// this bracket, else the committed one. Core thread, inside the bracket.
    pub fn cursorLayerGridIdInFlush(self: *const TripleBufferedSurface) i64 {
        return self.flush_cursor_layer_grid_id orelse self.committed_cursor_layer_grid_id;
    }

    /// Commit the write set as the new committed set.
    pub fn commitFlush(self: *TripleBufferedSurface, alloc: std.mem.Allocator) void {
        if (!self.is_in_flush and !self.main_cursor_in_flush and self.flush_layers == null) return;

        self.rotation_mu.lockUncancelable(core.clock.io());
        defer self.rotation_mu.unlock(core.clock.io());

        // Before the placement is promoted: a moved layer is found by
        // comparing the staged placement with the committed one.
        self.mergeLayerDamageLocked(alloc, self.flush_layers);
        self.flush_layer_damage.clear();
        if (self.is_in_flush) self.pruneLayerRows(alloc, self.flush_layers orelse self.committed_layers);

        // Layers and the vertices they place become visible together.
        if (self.flush_layers) |staged| {
            self.spare_layers.deinit();
            self.spare_layers = self.committed_layers;
            self.committed_layers = staged;
            self.flush_layers = null;
            self.pending_paint_full = true;
        }
        if (self.flush_cursor_layer_grid_id) |staged_grid| {
            self.committed_cursor_layer_grid_id = staged_grid;
            self.flush_cursor_layer_grid_id = null;
        }

        // Cursor and rows publish while holding the same lock. A paint can
        // therefore observe either the complete old pair or complete new pair,
        // never new rows with the previous cursor (or vice versa).
        if (self.main_cursor_in_flush) {
            // The cursor is drawn into the retained back texture, not at
            // present time (present ignores cursor_vb), so the previous one is
            // still there. Redraw both logical rows before overlaying the
            // replacement so moves, shape changes, and disappearance cannot
            // leave it behind.
            const row_count: usize = if (self.is_in_flush)
                self.sets[self.write_index].row_map.items.len
            else
                self.sets[self.committed_index].row_map.items.len;
            if (self.pending_dirty.bit_length != row_count) {
                self.pending_dirty.resize(alloc, row_count, false) catch {
                    self.pending_paint_full = true;
                };
            }
            // A cursor on a layer: its rows are that grid's, and marking
            // them here dirtied unrelated root rows (a whole-width band of
            // grid 1 on the main window, which is empty under multigrid). A
            // cursor changing grids repaints whole on its own.
            const cursor_on_root = self.committed_cursor_layer_grid_id == self.root_grid_id;
            if (!cursor_on_root) {
                // Nothing of the root to redraw.
            } else if (self.pending_dirty.bit_length == row_count) {
                var cursor_dirty_storage: [2]usize = undefined;
                for (render_pipeline_helpers.cursorDirtyRows(
                    self.main_cursor_flush_old_row,
                    self.main_cursor_flush_new_row,
                    row_count,
                    &cursor_dirty_storage,
                )) |row_index| self.pending_dirty.set(row_index);
            } else {
                self.pending_paint_full = true;
            }
            self.main_cursor_committed_index = self.main_cursor_write_index;
            if (self.main_cursor_flush_paint_full) self.pending_paint_full = true;
            self.main_cursor_in_flush = false;
            self.main_cursor_flush_paint_full = false;
            self.main_cursor_flush_old_row = null;
            self.main_cursor_flush_new_row = null;
        }
        if (!self.is_in_flush) return;

        // Merge flush_dirty into pending_dirty.
        if (self.sparse_sync.flush_dirty.bit_length > 0) {
            if (self.pending_dirty.bit_length != self.sparse_sync.flush_dirty.bit_length) {
                // Resize pending_dirty to match flush_dirty.
                self.pending_dirty.resize(alloc, self.sparse_sync.flush_dirty.bit_length, false) catch {
                    // Dirty-rect precision is optional; row-map publication
                    // and spare-set catch-up are not. Fall back to a full
                    // paint but continue through the single publication path.
                    self.pending_paint_full = true;
                };
                // Resize paint_dirty_snapshot if no paint is active.
                if (self.paint_nesting == 0) {
                    self.paint_dirty_snapshot.resize(alloc, self.sparse_sync.flush_dirty.bit_length, false) catch {
                        self.pending_paint_full = true;
                    };
                }
                // else: deferred to next acquireForPaint when nesting=0
            }

            // Bitwise OR merge: pending_dirty |= flush_dirty
            if (self.pending_dirty.bit_length == self.sparse_sync.flush_dirty.bit_length) {
                for (self.sparse_sync.flush_dirty_rows.items) |row| {
                    if (row < self.pending_dirty.bit_length) self.pending_dirty.set(row);
                }
            } else {
                // Length mismatch after resize attempt — fall back to full paint.
                self.pending_paint_full = true;
            }
        }

        if (self.flush_paint_full) {
            self.pending_paint_full = true;
        }

        // Merge flush scroll state into pending scroll (same region = accumulate, different = invalidate).
        if (self.flush_scroll_rect) |flush_rect| {
            if (self.pending_scroll_rect) |pending_rect| {
                if (pending_rect.left == flush_rect.left and pending_rect.right == flush_rect.right and
                    pending_rect.top == flush_rect.top and pending_rect.bottom == flush_rect.bottom)
                {
                    if (render_pipeline_helpers.accumulatePendingScroll(
                        self.pending_scroll_dy_px,
                        self.flush_scroll_dy_px,
                        self.pending_vb_shift,
                        self.flush_vb_shift,
                    )) |sum| {
                        self.pending_scroll_dy_px = sum.dy_px;
                        self.pending_vb_shift = sum.vb_shift;
                        if (self.flush_scroll_view_moved) self.pending_scroll_view_moved = true;
                        // row_start/end unchanged: same region by definition
                    } else {
                        self.pending_scroll_rect = null;
                        self.pending_scroll_dy_px = 0;
                        self.pending_vb_shift = 0;
                        self.pending_scroll_row_start = 0;
                        self.pending_scroll_row_end = 0;
                        self.pending_paint_full = true;
                    }
                } else {
                    // Different scroll region: invalidate optimization, fall back to full paint.
                    self.pending_scroll_rect = null;
                    self.pending_scroll_dy_px = 0;
                    self.pending_vb_shift = 0;
                    self.pending_scroll_row_start = 0;
                    self.pending_scroll_row_end = 0;
                    self.pending_paint_full = true;
                }
            } else {
                self.pending_scroll_rect = flush_rect;
                self.pending_scroll_dy_px = self.flush_scroll_dy_px;
                self.pending_vb_shift = self.flush_vb_shift;
                self.pending_scroll_row_start = self.flush_scroll_row_start;
                self.pending_scroll_row_end = self.flush_scroll_row_end;
                self.pending_scroll_view_moved = self.flush_scroll_view_moved;
            }
        }
        // Non-fast-path flushes (flush_scroll_rect == null) do NOT invalidate
        // an existing pending_scroll_rect.  beginFlush shallow-copies the
        // committed set, so the write set inherits the prior scroll-shifted
        // row_map.  A subsequent non-scroll flush only updates specific rows
        // via on_vertices_row; the shift described by pending_scroll_* still
        // matches the committed row_map at paint time.

        const old_committed = self.committed_index;
        const new_committed = self.write_index;
        const new_set = &self.sets[new_committed];
        const old_set = &self.sets[old_committed];
        const structural_barrier = self.flush_requires_full_sync or
            new_set.row_mode != old_set.row_mode or
            new_set.rows != old_set.rows or
            new_set.cols != old_set.cols or
            new_set.metrics_gen != old_set.metrics_gen;

        // The root's sideways shift joins what the next paint takes. A row
        // shift or another layout in the same flush lands it at once.
        self.pending_root_hshift = render_pipeline_helpers.mergeHShift(
            self.pending_root_hshift,
            if (structural_barrier or self.flush_vb_shift != 0 or self.flush_paint_full) .reset else self.flush_root_hshift,
        );

        // Publish an exact row-map snapshot while keeping spare sets caught up
        // by only the mappings changed in this flush. Reader-owned sets merely
        // accumulate sparse indices and are synchronized after release.
        self.clearSetStaleTracking(new_committed);
        for (0..SET_COUNT) |i| {
            const idx: u8 = @intCast(i);
            if (idx == new_committed) continue;
            if (structural_barrier) {
                self.sparse_sync.row_sync_full[i] = true;
                self.sparse_sync.clearSetStale(i);
            } else if (!self.sparse_sync.row_sync_full[i]) {
                for (self.sparse_sync.flush_mapping_rows.items) |row| {
                    if (!self.addSetStaleRow(idx, row)) {
                        self.sparse_sync.row_sync_full[i] = true;
                        self.sparse_sync.clearSetStale(i);
                        break;
                    }
                }
            }

            // A spare set that never saw this layout (e.g. a surface whose
            // committed set was seeded directly, so the spare row_maps are
            // still empty) cannot be caught up by row indices: sparse sync
            // indexes both maps by the same row. Force the full copy path,
            // matching the guard syncVertexSetForWrite already applies.
            if (self.sets[idx].row_map.items.len != new_set.row_map.items.len) {
                self.sparse_sync.row_sync_full[i] = true;
            }

            if (self.ui_read_refcount[i] == 0) {
                if (self.sparse_sync.row_sync_full[i]) {
                    if (self.shallowCopyVertexSet(alloc, idx, new_committed)) {
                        self.clearSetStaleTracking(idx);
                    }
                } else {
                    self.applySparseRowSync(alloc, idx, new_committed);
                }
            }
        }

        self.committed_index = new_committed;
        self.is_in_flush = false;
    }

    /// Get the current write set (core thread, during flush only).
    pub fn writeSet(self: *TripleBufferedSurface) *VertexSet {
        return &self.sets[self.write_index];
    }

    /// Acquire the committed set for painting. Returns snapshot info.
    /// Caller must call releaseFromPaint when done.
    /// Copy the rows `acquireForPaint` snapshotted as dirty into `keys`,
    /// sorted and unique (the bitset iterates in order). False when the
    /// list could not be grown, in which case it is left empty and the
    /// caller abandons the paint. Both drivers had this loop inline.
    pub fn snapshotDirtyRowKeys(
        self: *const TripleBufferedSurface,
        alloc: std.mem.Allocator,
        keys: *std.ArrayListUnmanaged(u32),
    ) bool {
        keys.clearRetainingCapacity();
        keys.ensureTotalCapacity(alloc, self.paint_dirty_snapshot.count()) catch return false;
        var it = self.paint_dirty_snapshot.iterator(.{});
        while (it.next()) |row_idx| keys.appendAssumeCapacity(@intCast(row_idx));
        return true;
    }

    /// Ask the next paint to redraw the whole surface. The one way either
    /// driver arms it; the main driver had the three lines inline at ten
    /// sites and the external one at one.
    pub fn requestFullPaint(self: *TripleBufferedSurface) void {
        self.rotation_mu.lockUncancelable(core.clock.io());
        self.pending_paint_full = true;
        self.rotation_mu.unlock(core.clock.io());
    }

    /// Hand back the damage a paint took at acquireForPaint and never drew:
    /// its dirty rows, and a full paint when it was one. Only for a paint
    /// that consumed no scroll; a scroll is not handed back.
    pub fn returnUndrawnDamage(self: *TripleBufferedSurface, rows: []const u32, full: bool) void {
        self.rotation_mu.lockUncancelable(core.clock.io());
        defer self.rotation_mu.unlock(core.clock.io());
        if (full) self.pending_paint_full = true;
        for (rows) |row| {
            if (row < self.pending_dirty.bit_length) {
                self.pending_dirty.set(row);
            } else {
                self.pending_paint_full = true;
            }
        }
    }

    pub fn acquireForPaint(self: *TripleBufferedSurface, alloc: std.mem.Allocator) PaintSnapshot {
        self.rotation_mu.lockUncancelable(core.clock.io());
        defer self.rotation_mu.unlock(core.clock.io());

        const ci = self.committed_index;
        const cursor_ci = self.main_cursor_committed_index;
        self.ui_read_refcount[ci] += 1;
        self.main_cursor_ui_read_refcount[cursor_ci] += 1;

        var paint_full: bool = false;

        if (self.paint_nesting == 0) {
            // Outermost paint: snapshot dirty state.
            var snapshot_ready = true;
            if (self.paint_dirty_snapshot.bit_length != self.pending_dirty.bit_length) {
                // A dimension-changing commit can land while another paint is
                // active, in which case commitFlush deliberately defers this
                // resize. Retry it here; otherwise the mismatch would persist
                // forever because pending_dirty already has the new length and
                // later commits no longer enter their resize branch.
                self.paint_dirty_snapshot.resize(alloc, self.pending_dirty.bit_length, false) catch {
                    snapshot_ready = false;
                    self.pending_paint_full = true;
                    self.pending_dirty.unsetAll();
                    self.paint_dirty_snapshot.unsetAll();
                };
            }
            if (snapshot_ready and self.pending_dirty.bit_length > 0) {
                // Copy pending_dirty → paint_dirty_snapshot (memcpy of backing words).
                self.copyDirtySnapshot();
                self.pending_dirty.unsetAll();
            }
            paint_full = self.pending_paint_full;
            self.pending_paint_full = false;
            // A swap, not a copy: the previous paint's list becomes the next
            // commits' storage, bitsets and all.
            std.mem.swap(LayerDamageList, &self.paint_layer_damage, &self.pending_layer_damage);
            self.pending_layer_damage.clear();
        }
        // Re-entrant paint: do not overwrite snapshot. paint_full=false → inner paint is no-op.

        // Consume pending scroll state atomically with committed index.
        var scroll_rect: ?c.RECT = null;
        var scroll_dy_px: i32 = 0;
        var vb_shift: i32 = 0;
        var scroll_row_start: u32 = 0;
        var scroll_row_end: u32 = 0;
        var scroll_view_moved = false;
        var root_hshift: HShiftDamage = .none;
        if (self.paint_nesting == 0) {
            scroll_view_moved = self.pending_scroll_view_moved;
            self.pending_scroll_view_moved = false;
            root_hshift = self.pending_root_hshift;
            self.pending_root_hshift = .none;
            scroll_rect = self.pending_scroll_rect;
            scroll_dy_px = self.pending_scroll_dy_px;
            vb_shift = self.pending_vb_shift;
            scroll_row_start = self.pending_scroll_row_start;
            scroll_row_end = self.pending_scroll_row_end;
            self.pending_scroll_rect = null;
            self.pending_scroll_dy_px = 0;
            self.pending_vb_shift = 0;
            self.pending_scroll_row_start = 0;
            self.pending_scroll_row_end = 0;
        }

        const layer_damage: []const LayerDamage = if (self.paint_nesting == 0) self.paint_layer_damage.slice() else &.{};
        self.paint_nesting += 1;
        return .{
            .committed_index = ci,
            .cursor_index = cursor_ci,
            .paint_full = paint_full,
            .layers = self.committed_layers.retain(),
            .cursor_layer_grid_id = self.committed_cursor_layer_grid_id,
            .layer_damage = layer_damage,
            .scroll_rect = scroll_rect,
            .scroll_dy_px = scroll_dy_px,
            .vb_shift = vb_shift,
            .scroll_row_start = scroll_row_start,
            .scroll_row_end = scroll_row_end,
            .scroll_view_moved = scroll_view_moved,
            .root_hshift = root_hshift,
        };
    }

    /// Release the committed set after painting. Returns true if
    /// InvalidateRect is needed (pending dirty accumulated during paint).
    pub fn releaseFromPaint(self: *TripleBufferedSurface, index: u8, cursor_index: u8) bool {
        self.rotation_mu.lockUncancelable(core.clock.io());
        defer self.rotation_mu.unlock(core.clock.io());
        self.ui_read_refcount[index] -= 1;
        self.main_cursor_ui_read_refcount[cursor_index] -= 1;
        self.paint_nesting -= 1;
        // When nesting returns to 0, check if new dirty state accumulated.
        const needs_reinvalidate = (self.paint_nesting == 0) and
            (self.pending_dirty.count() > 0 or self.pending_paint_full or self.pending_layer_damage.len != 0);
        return needs_reinvalidate;
    }

    // --- Internal helpers ---

    /// Compute the number of mask words for a given bit_length.
    fn numMasks(bit_length: usize) usize {
        return (bit_length + (@bitSizeOf(usize) - 1)) / @bitSizeOf(usize);
    }

    fn clearSetStaleTracking(self: *TripleBufferedSurface, idx: u8) void {
        self.sparse_sync.row_sync_full[idx] = false;
        self.sparse_sync.clearSetStale(idx);
    }

    fn addSetStaleRow(self: *TripleBufferedSurface, idx: u8, row: u32) bool {
        const stale = &self.sparse_sync.row_sync_stale[idx];
        if (row >= stale.bit_length) return false;
        if (!stale.isSet(row)) {
            // prepareRowSyncTracking reserves row_count entries, so this is
            // infallible in steady state. If a caller missed the dimension
            // barrier, conservatively force a complete clone.
            if (self.sparse_sync.row_sync_rows[idx].items.len == self.sparse_sync.row_sync_rows[idx].capacity) return false;
            self.sparse_sync.row_sync_rows[idx].appendAssumeCapacity(row);
            stale.set(row);
        }
        return true;
    }

    fn applySparseRowSync(self: *TripleBufferedSurface, alloc: std.mem.Allocator, dst_idx: u8, src_idx: u8) void {
        const dst = &self.sets[dst_idx];
        const src = &self.sets[src_idx];
        std.debug.assert(dst.row_map.items.len == src.row_map.items.len);
        for (self.sparse_sync.row_sync_rows[dst_idx].items) |row_u32| {
            const row: usize = @intCast(row_u32);
            if (row >= dst.row_map.items.len) continue;
            const old_slot = dst.row_map.items[row].slot;
            const new_slot = src.row_map.items[row].slot;
            if (old_slot != new_slot) {
                // Retain first: releasing an exclusive old slot puts it on
                // free_list immediately and must never race a same-slot retain.
                self.pool.retain(new_slot);
                self.pool.release(alloc, old_slot);
                dst.row_map.items[row] = src.row_map.items[row];
            }
        }
        dst.row_mode = src.row_mode;
        dst.rows = src.rows;
        dst.cols = src.cols;
        dst.metrics_gen = src.metrics_gen;
        self.clearSetStaleTracking(dst_idx);
    }

    fn syncVertexSetForWrite(self: *TripleBufferedSurface, alloc: std.mem.Allocator, dst_idx: u8, src_idx: u8) bool {
        const dst = &self.sets[dst_idx];
        const src = &self.sets[src_idx];
        if (self.sparse_sync.row_sync_full[dst_idx] or dst.row_map.items.len != src.row_map.items.len) {
            if (!self.shallowCopyVertexSet(alloc, dst_idx, src_idx)) return false;
            self.clearSetStaleTracking(dst_idx);
            return true;
        }

        self.applySparseRowSync(alloc, dst_idx, src_idx);
        return true;
    }

    /// Make dst's layer rows a shallow copy of src's. Layers are small, so
    /// every flush copies them whole instead of tracking sparse changes.
    /// Every allocation comes first: a failure leaves dst untouched.
    fn copyLayerRows(self: *TripleBufferedSurface, alloc: std.mem.Allocator, dst_idx: u8, src_idx: u8) bool {
        const dst = &self.sets[dst_idx];
        const src = &self.sets[src_idx];
        const n = src.layer_rows.items.len;
        while (dst.layer_rows.items.len < n) dst.layer_rows.append(alloc, .{}) catch return false;
        for (src.layer_rows.items, 0..) |s, i| {
            dst.layer_rows.items[i].row_map.ensureTotalCapacity(alloc, s.row_map.items.len) catch return false;
        }

        dst.releaseLayerSlots(alloc, &self.pool);
        for (src.layer_rows.items, 0..) |s, i| {
            const d = &dst.layer_rows.items[i];
            d.grid_id = s.grid_id;
            d.row_map.appendSliceAssumeCapacity(s.row_map.items);
            for (s.row_map.items) |m| self.pool.retain(m.slot);
        }
        return true;
    }

    /// Store one layer row in the open flush's write set: detach its slot,
    /// write, and record the damage. `total_rows` is authoritative, so rows
    /// past it are released. False means the caller must abort the flush.
    pub fn writeLayerRow(
        self: *TripleBufferedSurface,
        alloc: std.mem.Allocator,
        grid_id: i64,
        row: u32,
        verts: []const Vertex,
        total_rows: u32,
    ) bool {
        std.debug.assert(self.is_in_flush);
        if (row >= total_rows) return true;
        const ws = self.writeSet();
        const lr = ws.layerRowsMut(grid_id) orelse blk: {
            const free = ws.layerRowsMut(0) orelse free_blk: {
                ws.layer_rows.append(alloc, .{}) catch return false;
                break :free_blk &ws.layer_rows.items[ws.layer_rows.items.len - 1];
            };
            free.grid_id = grid_id;
            break :blk free;
        };
        const rows: usize = total_rows;
        const row_count_changed = lr.row_map.items.len != rows;
        if (lr.row_map.items.len > rows) {
            for (lr.row_map.items[rows..]) |m| self.pool.release(alloc, m.slot);
            lr.row_map.items.len = rows;
        } else if (lr.row_map.items.len < rows) {
            lr.row_map.appendNTimes(alloc, .{}, rows - lr.row_map.items.len) catch return false;
        }
        const dmg = self.flush_layer_damage.getOrAdd(alloc, grid_id, rows) orelse return false;
        if (row_count_changed) dmg.hshift = .reset;

        const mapping = &lr.row_map.items[row];
        const slot = self.detachSlot(alloc, mapping) orelse return false;
        slot.verts.clearRetainingCapacity();
        slot.verts.appendSlice(alloc, verts) catch return false;
        // Under ext_multigrid the text is all in layers, so their rows set the
        // pool's retirement floor too.
        self.pool.noteRowVerts(verts.len);
        slot.origin_row = row;
        slot.ver +%= 1;
        dmg.markRows(row, @as(usize, row) + 1);
        return true;
    }

    /// Move a layer's surviving rows for a row shift; the vacated band is
    /// emptied for the core to refill. False when the region does not fit the
    /// grid's rows, in which case the caller asks for a full resend.
    pub fn shiftLayerRows(
        self: *TripleBufferedSurface,
        alloc: std.mem.Allocator,
        grid_id: i64,
        scroll: LayerScroll,
    ) bool {
        std.debug.assert(self.is_in_flush);
        const lr = self.writeSet().layerRowsMut(grid_id) orelse return false;
        switch (render_pipeline_helpers.checkShift(scroll.row_start, scroll.row_end, scroll.rows_delta, lr.row_map.items.len)) {
            .noop => return true,
            .invalid => return false,
            .fits => {},
        }
        const dmg = self.flush_layer_damage.getOrAdd(alloc, grid_id, lr.row_map.items.len) orelse return false;
        const band = render_pipeline_helpers.rotateRegion(RowMapping, lr.row_map.items, scroll.row_start, scroll.row_end, scroll.rows_delta);
        for (lr.row_map.items[band.start..band.end]) |*m| {
            self.pool.release(alloc, m.slot);
            m.slot = SLOT_NONE;
        }
        dmg.addShift(scroll);
        return true;
    }

    /// Whether the core is still to be asked for layer `grid_id`'s sideways
    /// shift in the open flush: its rows are being replaced and nobody asked.
    /// Core thread, inside the flush bracket.
    pub fn wantsLayerHShift(self: *const TripleBufferedSurface, grid_id: i64) bool {
        const d = self.flush_layer_damage.find(grid_id) orelse return false;
        return !d.hshift_asked;
    }

    /// Record the core's answer for layer `grid_id` in the open flush; null
    /// when it reported no shift. The grid must have damage in this flush
    /// (wantsLayerHShift).
    pub fn noteLayerHShift(self: *TripleBufferedSurface, grid_id: i64, shift: ?hscroll_ease.Shift) void {
        for (self.flush_layer_damage.items.items[0..self.flush_layer_damage.len]) |*d| {
            if (d.grid_id != grid_id) continue;
            d.hshift_asked = true;
            if (shift) |s| d.hshift = render_pipeline_helpers.mergeHShift(d.hshift, .{ .shift = s });
            return;
        }
    }

    /// noteLayerHShift for the surface's root grid.
    pub fn noteRootHShift(self: *TripleBufferedSurface, shift: ?hscroll_ease.Shift) void {
        std.debug.assert(self.is_in_flush);
        self.flush_root_hshift_asked = true;
        if (shift) |s| self.flush_root_hshift = render_pipeline_helpers.mergeHShift(self.flush_root_hshift, .{ .shift = s });
    }

    /// Whether the open flush's write set holds rows for `grid_id`.
    pub fn hasLayerRows(self: *TripleBufferedSurface, grid_id: i64) bool {
        return self.writeSet().layerRowsMut(grid_id) != null;
    }

    /// Fold this flush's layer damage into the pending damage, and mark every
    /// layer whose placement changed for a whole redraw. Caller holds
    /// rotation_mu. An allocation failure degrades to a full paint, which
    /// redraws every layer.
    fn mergeLayerDamageLocked(self: *TripleBufferedSurface, alloc: std.mem.Allocator, staged_layers: ?SurfaceLayers) void {
        for (self.flush_layer_damage.slice()) |*f| {
            const p = self.pending_layer_damage.getOrAdd(alloc, f.grid_id, f.rows.bit_length) orelse {
                self.pending_paint_full = true;
                continue;
            };
            // The rows already pending moved with this flush's shift.
            if (f.scroll) |s| p.addShift(s);
            p.hshift = render_pipeline_helpers.mergeHShift(p.hshift, f.hshift);
            if (f.full) p.full = true;
            // Recycled entries keep their longest length, so the two can
            // differ; getOrAdd made p at least as long as f.
            var it = f.rows.iterator(.{});
            while (it.next()) |row| p.rows.set(row);
        }
        const staged = staged_layers orelse return;
        for (staged.slice(), 0..) |layer, index| {
            if (index == 0) continue;
            const unchanged = for (self.committed_layers.slice()) |prev| {
                if (prev.grid_id != layer.grid_id) continue;
                break prev.x_px == layer.x_px and prev.y_px == layer.y_px and
                    prev.rows == layer.rows and prev.cols == layer.cols and
                    prev.z == layer.z and prev.follows_scroll == layer.follows_scroll and
                    prev.font_cell_w_px == layer.font_cell_w_px and prev.font_cell_h_px == layer.font_cell_h_px and
                    prev.font_extent_w_px == layer.font_extent_w_px and prev.font_extent_h_px == layer.font_extent_h_px;
            } else false;
            if (unchanged) continue;
            const p = self.pending_layer_damage.getOrAdd(alloc, layer.grid_id, layer.rows) orelse {
                self.pending_paint_full = true;
                continue;
            };
            p.full = true;
            p.scroll = null;
            p.hshift = .reset;
        }
    }

    /// Hand a whole redraw of `layers` back to the next paint, for a frame
    /// that took their damage and never reached the screen.
    pub fn returnLayerDamageFull(self: *TripleBufferedSurface, alloc: std.mem.Allocator, layers: []const SurfaceLayer) void {
        self.rotation_mu.lockUncancelable(core.clock.io());
        defer self.rotation_mu.unlock(core.clock.io());
        if (layers.len <= 1) return;
        for (layers[1..]) |layer| {
            const p = self.pending_layer_damage.getOrAdd(alloc, layer.grid_id, layer.rows) orelse {
                self.pending_paint_full = true;
                continue;
            };
            p.full = true;
            p.scroll = null;
        }
    }

    /// Drop the write set's rows of grids the surface no longer places. Core
    /// thread, at commit, before the set is published.
    fn pruneLayerRows(self: *TripleBufferedSurface, alloc: std.mem.Allocator, layers: SurfaceLayers) void {
        const ws = &self.sets[self.write_index];
        for (ws.layer_rows.items) |*lr| {
            if (lr.grid_id == 0) continue;
            const placed = for (layers.slice()) |layer| {
                if (layer.grid_id == lr.grid_id) break true;
            } else false;
            if (!placed) VertexSet.freeLayerEntry(alloc, &self.pool, lr);
        }
    }

    /// Shallow-copy slot mappings from src set to dst set (COW).
    /// Only copies the u16 row_map array + retains slots. ~130 bytes for 65 rows.
    /// Returns false on alloc failure.
    fn shallowCopyVertexSet(self: *TripleBufferedSurface, alloc: std.mem.Allocator, dst_idx: u8, src_idx: u8) bool {
        const dst = &self.sets[dst_idx];
        const src = &self.sets[src_idx];

        // Reserve every destination array before releasing any slot references
        // or changing scalar state. A failed beginFlush must leave the candidate
        // set intact so a later retry can safely reuse it.
        const src_len = src.row_map.items.len;
        dst.row_map.ensureTotalCapacity(alloc, src_len) catch return false;

        // All remaining operations are infallible.
        dst.releaseAllSlots(alloc, &self.pool);

        // Copy scalar fields (no alloc).
        dst.row_mode = src.row_mode;
        dst.rows = src.rows;
        dst.cols = src.cols;
        dst.metrics_gen = src.metrics_gen;

        // Shallow copy row_map (u16 array).
        dst.row_map.items.len = src_len;
        @memcpy(dst.row_map.items[0..src_len], src.row_map.items[0..src_len]);

        // Retain all slot references for dst.
        for (dst.row_map.items) |m| {
            self.pool.retain(m.slot);
        }

        return true;
    }

    /// One core row into the open flush's write set: detach, write, mark it
    /// changed. A row past `ws.rows` (authoritative total_rows) is refused. False means the caller must
    /// abort the flush: a row written but not marked is dropped by commitFlush
    /// and skipped by the paint, and a failed detach or append would publish a
    /// stale or blank row.
    pub fn writeFlushRow(self: *TripleBufferedSurface, alloc: std.mem.Allocator, row: u32, verts: []const Vertex) bool {
        const ws = self.writeSet();
        if (ws.rows != 0 and row >= ws.rows) return false;
        ws.row_mode = true;
        if (!ws.ensureRowStorage(alloc, row)) return false;
        const slot = self.cowDetachRow(alloc, row) orelse return false;
        // Reserve before clearing: an OOM then keeps the row's previous content.
        slot.verts.ensureTotalCapacity(alloc, verts.len) catch return false;
        slot.verts.clearRetainingCapacity();
        slot.verts.appendSliceAssumeCapacity(verts);
        self.pool.noteRowVerts(verts.len);
        slot.origin_row = row;
        slot.ver +%= 1;
        if (row >= self.sparse_sync.flush_dirty.bit_length) {
            if (ws.rows <= self.sparse_sync.flush_dirty.bit_length) return false;
            if (!self.prepareRowSyncTracking(alloc, ws.rows)) return false;
            if (row >= self.sparse_sync.flush_dirty.bit_length) return false;
        }
        return self.markFlushRowChanged(row);
    }

    /// COW detach: prepare a slot for exclusive write access.
    /// If ref_count > 1, allocate a new slot and release the old one.
    /// Returns a pointer to the exclusively-owned RowSlot, or null on OOM.
    pub fn cowDetachRow(self: *TripleBufferedSurface, alloc: std.mem.Allocator, row: u32) ?*RowSlot {
        const vs = self.writeSet();
        if (row >= vs.row_map.items.len) return null;
        return self.detachSlot(alloc, &vs.row_map.items[row]);
    }

    /// cowDetachRow for any mapping of the write set, root or layer.
    fn detachSlot(self: *TripleBufferedSurface, alloc: std.mem.Allocator, mapping: *RowMapping) ?*RowSlot {
        const old_slot = mapping.slot;

        if (old_slot == SLOT_NONE) {
            // New slot needed.
            const new_idx = self.pool.acquireSlot(alloc) orelse return null;
            mapping.slot = new_idx;
            self.pool.retain(new_idx);
            return self.pool.slotPtr(new_idx);
        }

        if (self.pool.slotPtr(old_slot).ref_count > 1) {
            // COW: allocate new slot, release old.
            const new_idx = self.pool.acquireSlot(alloc) orelse return null;
            self.pool.release(alloc, old_slot);
            mapping.slot = new_idx;
            self.pool.retain(new_idx);
            return self.pool.slotPtr(new_idx);
        }

        // Exclusive ownership — write in place.
        return self.pool.slotPtr(old_slot);
    }

    /// Copy pending_dirty bits to paint_dirty_snapshot (same bit_length assumed).
    fn copyDirtySnapshot(self: *TripleBufferedSurface) void {
        const dst_n = numMasks(self.paint_dirty_snapshot.bit_length);
        const src_n = numMasks(self.pending_dirty.bit_length);
        if (dst_n == 0 or src_n == 0) return;
        const len = @min(dst_n, src_n);
        for (0..len) |i| {
            self.paint_dirty_snapshot.masks[i] = self.pending_dirty.masks[i];
        }
        // Clear any trailing words in dst.
        if (dst_n > len) {
            for (len..dst_n) |i| {
                self.paint_dirty_snapshot.masks[i] = 0;
            }
        }
    }

    /// Free all resources.
    pub fn deinit(self: *TripleBufferedSurface, alloc: std.mem.Allocator) void {
        if (self.flush_layers) |*staged| staged.deinit();
        self.flush_layers = null;
        self.committed_layers.deinit();
        self.spare_layers.deinit();
        // Release all slot references from each set.
        for (&self.sets) |*set| {
            set.releaseAllSlots(alloc, &self.pool);
            set.releaseLayerSlots(alloc, &self.pool);
            set.deinitCpu(alloc);
        }
        self.flush_layer_damage.deinit(alloc);
        self.pending_layer_damage.deinit(alloc);
        self.paint_layer_damage.deinit(alloc);
        for (&self.main_cursor_sets) |*set| set.deinit(alloc);
        // Free slot pool (vertex memory lives in slots).
        self.pool.deinit(alloc);
        self.pending_dirty.deinit(alloc);
        self.sparse_sync.deinit(alloc);
        self.paint_dirty_snapshot.deinit(alloc);
    }
};

/// Pending vertices for an external window that hasn't been created yet.
/// Uses SurfaceState (legacy RowVerts) since TBS is not set up until window creation.
pub const PendingExternalVertices = struct {
    grid_id: i64,
    flush_generation: u64 = 0,
    metrics_gen: u64 = 0,
    surface: SurfaceState,

    pub fn deinit(self: *PendingExternalVertices, alloc: std.mem.Allocator) void {
        for (self.surface.row_verts.items) |*rv| {
            if (rv.vb) |vb| _ = vb.lpVtbl.*.Release.?(vb);
        }
        self.surface.deinitCpuState(alloc);
    }
};

// user32 LoadIconW redeclared with an align-agnostic resource-name pointer and
// a direct HICON return, so the odd app-icon ordinal (MAKEINTRESOURCE(1)) does
// not trip the Debug alignment assertion. Same shim as main.zig's; see the
// MAKEINTRESOURCE alignment gotcha.
extern "user32" fn LoadIconW(hInstance: c.HINSTANCE, lpIconName: ?*const anyopaque) callconv(.winapi) c.HICON;

/// Tray icon for balloon notifications (OS notification view type)
pub const TrayIcon = struct {
    nid: c.NOTIFYICONDATAW,
    added: bool = false,

    const icon_flags = c.NIF_ICON | c.NIF_TIP | c.NIF_MESSAGE;

    pub fn init(hwnd: c.HWND) TrayIcon {
        var nid: c.NOTIFYICONDATAW = std.mem.zeroes(c.NOTIFYICONDATAW);
        nid.cbSize = @sizeOf(c.NOTIFYICONDATAW);
        nid.hWnd = hwnd;
        nid.uID = 1;
        nid.uFlags = icon_flags;
        nid.uCallbackMessage = WM_APP_TRAY;
        // Zonvie app icon (window class icon, resource ordinal 1) rather than the
        // generic IDI_APPLICATION. Shared HICON (no DestroyIcon needed);
        // GetModuleHandleW(null) is the exe module that owns the resource.
        nid.hIcon = LoadIconW(c.GetModuleHandleW(null), @ptrFromInt(@as(usize, 1)));
        // Set tip text "Zonvie"
        const tip = [_]u16{ 'Z', 'o', 'n', 'v', 'i', 'e', 0 };
        @memcpy(nid.szTip[0..tip.len], &tip);
        return .{ .nid = nid };
    }

    /// Register the icon. Returns whether the icon is present afterward
    /// (true if already added, or NIM_ADD succeeded). Callers that hide the
    /// window to the tray must check this so they never hide with no icon.
    pub fn add(self: *TrayIcon) bool {
        if (!self.added) {
            // showBalloon leaves NIF_INFO alone in uFlags.
            self.nid.uFlags = icon_flags;
            if (c.Shell_NotifyIconW(c.NIM_ADD, &self.nid) == 0) {
                if (applog.isEnabled()) applog.appLog("[tray] Shell_NotifyIconW(NIM_ADD) failed\n", .{});
                return false;
            }
            self.added = true;
            if (applog.isEnabled()) applog.appLog("[tray] added tray icon\n", .{});
        }
        return self.added;
    }

    /// Put the icon back after the shell broadcast TaskbarCreated: after an
    /// Explorer restart it is gone (NIM_ADD); on a broadcast that kept it,
    /// NIM_ADD fails and NIM_MODIFY confirms it is still there.
    pub fn readd(self: *TrayIcon) bool {
        self.added = false;
        if (self.add()) return true;
        self.nid.uFlags = icon_flags;
        self.added = c.Shell_NotifyIconW(c.NIM_MODIFY, &self.nid) != 0;
        return self.added;
    }

    pub fn remove(self: *TrayIcon) void {
        if (self.added) {
            _ = c.Shell_NotifyIconW(c.NIM_DELETE, &self.nid);
            self.added = false;
            if (applog.isEnabled()) applog.appLog("[tray] removed tray icon\n", .{});
        }
    }

    pub fn showBalloon(self: *TrayIcon, title: []const u8, msg_text: []const u8) void {
        if (!self.added) return;

        self.nid.uFlags = c.NIF_INFO;
        self.nid.dwInfoFlags = c.NIIF_INFO;

        // Bounded in UTF-16 units before converting (one slot kept for the
        // null), as onSetTitle does.
        const title_cap = self.nid.szInfoTitle.len - 1;
        const tn = std.unicode.utf8ToUtf16Le(self.nid.szInfoTitle[0..title_cap], utf8ValidPrefix(title, title_cap)) catch 0;
        self.nid.szInfoTitle[tn] = 0;

        const msg_cap = self.nid.szInfo.len - 1;
        const mn = std.unicode.utf8ToUtf16Le(self.nid.szInfo[0..msg_cap], utf8ValidPrefix(msg_text, msg_cap)) catch 0;
        self.nid.szInfo[mn] = 0;

        _ = c.Shell_NotifyIconW(c.NIM_MODIFY, &self.nid);
        if (applog.isEnabled()) applog.appLog("[tray] showBalloon: title='{s}' msg='{s}'\n", .{ title, msg_text });
    }
};

/// Pending message request for ext_messages
pub const PendingMessageRequest = struct {
    text: [8192]u8 = undefined, // Large buffer for long messages (E325 can be 1100+ bytes)
    text_len: usize = 0,
    kind: [32]u8 = undefined,
    kind_len: usize = 0,
    hl_id: u32 = 0, // Primary highlight ID
    replace_last: u32 = 0, // 1 = replace last message
    append: u32 = 0, // 1 = append to last message
    view_type: zonvie_msg_view_type = .ext_float, // Routing result
    timeout_ms: u32 = 4000, // 0 = no auto-hide
    /// showmode / showcmd / ruler: the status channel; null for msg_show.
    status: ?MiniWindowId = null,
    /// on_msg_clear, queued in order with the messages: the core resends the
    /// statuses it holds right after the clear.
    clear: bool = false,
};

/// Stored message for display stack (keeps track of multiple messages)
pub const DisplayMessage = struct {
    text: [8192]u8 = undefined,
    text_len: usize = 0,
    kind: [32]u8 = undefined,
    kind_len: usize = 0,
    hl_id: u32 = 0,
    view_type: zonvie_msg_view_type = .ext_float,
};

/// Mini window type identifier (for routing)
pub const MiniWindowId = enum(u2) {
    showmode = 0,
    showcmd = 1,
    ruler = 2,
    /// A msg_show routed to the mini view. It had borrowed `showmode`, so it
    /// overwrote "-- INSERT --" and a later showmode erased it; macOS keeps
    /// the same separate slot.
    custom = 3,
};

/// Mini window state (one per type)
/// See App.device_lost_shader_carry.
pub const ShaderCarry = struct {
    start_qpc: i64,
    last_qpc: i64,
    cur: [4]f32,
    prev: [4]f32,
    cur_color: [4]f32,
    prev_color: [4]f32,
    change_time: f32,
};

pub const MiniWindowState = struct {
    hwnd: ?c.HWND = null,
    /// Ten lines (render_helpers.clampMiniContent) of a msg_history dump.
    text: [2048]u8 = undefined,
    text_len: usize = 0,
};

/// Ext-float window state for ext_messages (uses GDI for simplicity)
pub const MessageWindow = struct {
    hwnd: c.HWND,
    text: [8192]u8 = undefined, // Large buffer for long messages (E325 can be 1100+ bytes)
    text_len: usize = 0,
    kind: [32]u8 = undefined,
    kind_len: usize = 0,
    hl_id: u32 = 0,
    line_count: u32 = 1,
    is_long_mode: bool = false,

    pub fn deinit(self: *MessageWindow) void {
        _ = c.DestroyWindow(self.hwnd);
    }

    /// Get text color based on message kind; ordinary kinds use the Normal
    /// foreground `normal_fg`, as on macOS.
    pub fn getTextColor(self: *const MessageWindow, normal_fg: c.COLORREF) c.COLORREF {
        return switch (core.config.toneForKind(self.kind[0..self.kind_len])) {
            .err => c.RGB(255, 102, 102),
            .warn => c.RGB(255, 217, 102),
            .prompt => c.RGB(153, 204, 255),
            .search => c.RGB(153, 255, 153),
            .normal => normal_fg,
        };
    }
};

/// Tabline display style
pub const TablineStyle = enum { titlebar, sidebar };

/// Tab entry for ext_tabline
pub const TabEntry = struct {
    handle: i64,
    name: [256]u8 = undefined,
    name_len: usize = 0,
    /// The 'guitablabel' chunks the titlebar tab bar draws line by line.
    label: TabLabel = .{},
};

pub const TabLabel = core.tab_label.TabLabel;

/// The lines the titlebar tab bar is tall enough for: the most any tab's
/// label has, a tab without chunks counting one. Every tab counts, so
/// switching tabs never resizes the bar.
pub fn titlebarLineCount(tabs: []const TabEntry) u8 {
    var n: u8 = 1;
    for (tabs) |*t| n = @max(n, t.label.line_count);
    return n;
}

pub const titlebarBarHeightPx = core.tab_label.barHeightPx;

fn testChunk(text: []const u8, flags: u32) core.TabChunk {
    return .{ .fg_rgb = 0x123456, .bg_rgb = 0, .flags = flags, .text = text.ptr, .text_len = text.len };
}

test "titlebar line count is the max over tabs, a tab without chunks counting one" {
    var tabs = [_]TabEntry{ .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 } };
    try std.testing.expectEqual(@as(u8, 1), titlebarLineCount(&.{}));
    try std.testing.expectEqual(@as(u8, 1), titlebarLineCount(&tabs));
    tabs[0].label.store(&.{testChunk("x", 0)});
    // A background tab with three lines sizes the bar for every tab.
    tabs[2].label.store(&.{testChunk("a\nb\nc", 0)});
    try std.testing.expectEqual(@as(u8, 3), titlebarLineCount(&tabs));
    tabs[1].label.store(&.{testChunk("1\n2\n3\n4\n5\n6", 0)});
    try std.testing.expectEqual(@as(u8, 4), titlebarLineCount(&tabs));
}


test "syncBarLines relayouts only when the line count changes" {
    var st: TablineState = .{};
    st.tabs[0] = .{ .handle = 1 };
    st.tab_count = 1;
    try std.testing.expect(!st.syncBarLines());
    st.tabs[0].label.store(&.{testChunk("a\nb", 0)});
    try std.testing.expect(st.syncBarLines());
    try std.testing.expectEqual(@as(u8, 2), st.bar_lines);
    // Same count, other content: no relayout.
    st.tabs[0].label.store(&.{ testChunk("status: ", 4), testChunk("dirty\n●", 0) });
    try std.testing.expect(!st.syncBarLines());
    // No tabs: the bar keeps its lines.
    st.tab_count = 0;
    try std.testing.expect(!st.syncBarLines());
    try std.testing.expectEqual(@as(u8, 2), st.bar_lines);
    st.tab_count = 1;
    st.tabs[0].label.store(&.{});
    try std.testing.expect(st.syncBarLines());
    try std.testing.expectEqual(@as(u8, 1), st.bar_lines);
}

/// Tabline state for ext_tabline (Chrome-style tabs in titlebar area)
pub const TablineState = struct {
    tabs: [32]TabEntry = undefined, // Max 32 tabs
    tab_count: usize = 0,
    current_tab: i64 = 0,
    visible: bool = false,
    hovered_tab: ?usize = null,
    hovered_close: ?usize = null,
    hovered_window_btn: ?u8 = null, // 0=min, 1=max, 2=close
    hovered_new_tab_btn: bool = false,
    hwnd: ?c.HWND = null, // Child window for tabline

    // Drag state for tab reordering
    dragging_tab: ?usize = null, // Index of tab being dragged
    // Its handle: the release acts on that tab wherever a tabline_update in
    // between moved it, as macOS does.
    dragging_tab_handle: i64 = 0,
    drag_start_x: c_int = 0, // Mouse X when drag started
    drag_offset_x: c_int = 0, // Offset from tab left edge to mouse
    drag_current_x: c_int = 0, // Current mouse X during drag
    drop_target_index: ?usize = null, // Where the tab would be dropped
    drag_start_y: c_int = 0, // Mouse Y when drag started (sidebar)
    drag_current_y: c_int = 0, // Current mouse Y during drag (sidebar)
    drag_offset_y: c_int = 0, // Offset from row top edge to mouse (sidebar)

    // External drag state (for tab externalization)
    is_external_drag: bool = false,
    drag_preview_hwnd: ?c.HWND = null,

    // Close button pressed state (for proper click handling)
    close_button_pressed: ?usize = null, // Tab index of pressed close button
    // Its tab's handle: the release closes that tab wherever a tabline_update
    // in between moved it, as macOS does.
    close_button_pressed_handle: i64 = 0,

    // New tab button pressed state (for proper click handling)
    new_tab_button_pressed: bool = false,

    // Window button pressed state (for proper click handling on min/max/close)
    pressed_window_btn: ?u8 = null, // 0=min, 1=max, 2=close

    // Sidebar width drag: the pointer's distance (physical px) inside the
    // sidebar's inner edge at the press, so the edge does not jump to the
    // pointer. Non-null only while the drag holds capture.
    sidebar_resize_grab_px: ?c_int = null,

    // AI-agent indicator state, keyed by tab handle (set via on_agent_status).
    // state: 1=idle (agent present)→●, 2=working/claude, 3=working/braille.
    agent_handles: [32]i64 = [_]i64{0} ** 32,
    agent_states: [32]u8 = [_]u8{0} ** 32,
    agent_count: usize = 0,
    spinner_frame: u32 = 0,
    spinner_timer_active: bool = false,
    // Tab handles that just finished (working 2/3 -> idle 1). Drained on the UI
    // thread for per-tab completion notifications; kept (not dropped) until the
    // tray is ready so a startup-race completion isn't silently lost.
    agent_completed: [32]i64 = [_]i64{0} ** 32,
    // Agent title/summary captured at each completion (parallel to agent_completed).
    agent_completed_titles: [32][128]u8 = undefined,
    agent_completed_title_lens: [32]usize = [_]usize{0} ** 32,
    // true = paused waiting for user input; false = finished (parallel array).
    agent_completed_waiting: [32]bool = [_]bool{false} ** 32,
    agent_completed_count: usize = 0,

    // Cached color-emoji bitmap for the idle indicator (🤖), rasterized via
    // D2D and AlphaBlend'd onto the tab (GDI DrawTextW can't render color
    // emoji). Re-rasterized only on size change; freed in App deinit.
    agent_emoji_hbm: ?c.HBITMAP = null,
    agent_emoji_px: i32 = 0,

    // The label lines the titlebar tab bar is laid out for. The UI thread
    // writes it under app.mu, together with the relayout (syncBarLines), so
    // the paint, the hit tests and the grid top always agree on it.
    bar_lines: u8 = 1,

    // Tab bar constants
    // The titlebar tab bar at one label line, and the caption-button band at any.
    pub const TAB_BAR_HEIGHT: c_int = 32;
    // What each extra label line adds to the titlebar tab bar: the line
    // height of the tab label font (Segoe UI, 12 logical px).
    pub const TAB_LABEL_LINE_HEIGHT: c_int = 16;
    pub const TAB_MIN_WIDTH: c_int = core.frontend_rules.tab_min_width_pt;
    pub const TAB_MAX_WIDTH: c_int = core.frontend_rules.tab_max_width_pt;
    pub const TAB_PADDING: c_int = 8;
    pub const TAB_CLOSE_SIZE: c_int = 14;
    pub const WINDOW_CONTROLS_WIDTH: c_int = 0; // Windows has controls on the right (no left offset needed)
    pub const DRAG_THRESHOLD: c_int = 5; // Pixels to move before starting drag
    pub const EXTERNAL_DRAG_THRESHOLD: c_int = 50; // Pixels outside window to trigger external drag

    // Window control buttons (right side)
    pub const WINDOW_BTN_WIDTH: c_int = 46; // Each button width
    pub const WINDOW_BTN_COUNT: c_int = 3; // Min, Max, Close
    pub const WINDOW_BTNS_TOTAL: c_int = WINDOW_BTN_WIDTH * WINDOW_BTN_COUNT; // 138px total

    // Sidebar mode constants
    pub const SIDEBAR_ROW_HEIGHT: c_int = 28;
    pub const SIDEBAR_PADDING: c_int = 12;
    pub const SIDEBAR_CLOSE_SIZE: c_int = 14;
    pub const SIDEBAR_NEW_TAB_HEIGHT: c_int = 32;
    pub const SIDEBAR_SEPARATOR_WIDTH: c_int = 1;
    pub const SIDEBAR_INDICATOR_WIDTH: c_int = 3;
    pub const SIDEBAR_MIN_WIDTH: c_int = core.frontend_rules.sidebar_min_width_pt; // Narrowest a width drag goes (logical)
    pub const SIDEBAR_RESIZE_EDGE: c_int = 5; // Width-drag strip inside the inner edge (logical)

    pub fn clear(self: *TablineState) void {
        self.tab_count = 0;
        self.current_tab = 0;
        self.visible = false;
    }

    /// Move the bar to the labels' line count after a tabline change. True
    /// only when the count changed: the caller relayouts, once. A label whose
    /// content changes at the same count never does. With no tabs (a session
    /// swap until its first tabline_update) the bar keeps its lines, so the
    /// swap does not resize twice. Caller holds app.mu.
    pub fn syncBarLines(self: *TablineState) bool {
        if (self.tab_count == 0) return false;
        const n = titlebarLineCount(self.tabs[0..self.tab_count]);
        if (n == self.bar_lines) return false;
        self.bar_lines = n;
        return true;
    }

    /// The tab index `handle` is at now, or null once it is gone.
    pub fn indexOfHandle(self: *const TablineState, handle: i64) ?usize {
        for (self.tabs[0..self.tab_count], 0..) |tab, i| {
            if (tab.handle == handle) return i;
        }
        return null;
    }

    /// Upsert/remove (state==0) the AI-agent state for a tab handle.
    pub fn setAgentState(self: *TablineState, handle: i64, state: u8) void {
        var i: usize = 0;
        while (i < self.agent_count) : (i += 1) {
            if (self.agent_handles[i] == handle) {
                if (state == 0) {
                    self.agent_count -= 1;
                    self.agent_handles[i] = self.agent_handles[self.agent_count];
                    self.agent_states[i] = self.agent_states[self.agent_count];
                } else {
                    self.agent_states[i] = state;
                }
                return;
            }
        }
        if (state != 0 and self.agent_count < 32) {
            self.agent_handles[self.agent_count] = handle;
            self.agent_states[self.agent_count] = state;
            self.agent_count += 1;
        }
    }

    pub fn agentState(self: *const TablineState, handle: i64) u8 {
        var i: usize = 0;
        while (i < self.agent_count) : (i += 1) {
            if (self.agent_handles[i] == handle) return self.agent_states[i];
        }
        return 0;
    }

    pub fn anyAgentWorking(self: *const TablineState) bool {
        var i: usize = 0;
        while (i < self.agent_count) : (i += 1) {
            if (self.agent_states[i] == 2 or self.agent_states[i] == 3) return true;
        }
        return false;
    }

    /// Queue a finished/waiting tab handle + its title (de-duplicated, capped).
    pub fn pushCompleted(self: *TablineState, handle: i64, title: []const u8, waiting: bool) void {
        var i: usize = 0;
        while (i < self.agent_completed_count) : (i += 1) {
            if (self.agent_completed[i] == handle) return;
        }
        if (self.agent_completed_count < self.agent_completed.len) {
            const idx = self.agent_completed_count;
            self.agent_completed[idx] = handle;
            // Truncate on a UTF-8 boundary so the stored title never holds a
            // partial codepoint (which would later fail UTF-16 conversion and
            // produce an empty balloon body).
            const n = utf8TruncLen(title, self.agent_completed_titles[idx].len);
            @memcpy(self.agent_completed_titles[idx][0..n], title[0..n]);
            self.agent_completed_title_lens[idx] = n;
            self.agent_completed_waiting[idx] = waiting;
            self.agent_completed_count += 1;
        }
    }

    /// Basename of a tab's name by handle (term://…/bin/zsh -> "zsh"), or "".
    pub fn tabName(self: *const TablineState, handle: i64) []const u8 {
        var i: usize = 0;
        while (i < self.tab_count) : (i += 1) {
            if (self.tabs[i].handle == handle) {
                return baseName(self.tabs[i].name[0..self.tabs[i].name_len]);
            }
        }
        return "";
    }

    pub fn cancelDrag(self: *TablineState) void {
        self.dragging_tab = null;
        self.drop_target_index = null;
        self.is_external_drag = false;
        self.close_button_pressed = null;
        self.new_tab_button_pressed = false;
        self.pressed_window_btn = null;
        // Also clear hover states
        self.hovered_tab = null;
        self.hovered_close = null;
        self.hovered_window_btn = null;
        self.hovered_new_tab_btn = false;
        // Note: drag_preview_hwnd destruction handled separately by destroyDragPreviewWindow()
    }
};

/// GPU-side per-row vertex buffer (D3D11). Owned exclusively by the UI thread.
pub const RowVB = struct {
    vb: ?*c.ID3D11Buffer = null,
    vb_bytes: usize = 0,
    // Slot identity + version for upload detection (replaces uploaded_gen).
    // Upload is needed when uploaded_slot != mapping.slot or uploaded_ver != slot.ver.
    uploaded_slot: u16 = SLOT_NONE,
    uploaded_ver: u64 = 0,
    /// What the buffer holds, so it can still be drawn once its slot is gone:
    /// a scrolled-off row kept for smooth scrolling.
    uploaded_len: usize = 0,
    uploaded_origin_row: u32 = 0,
};

/// A row that scrolled out of a grid, kept drawable while a smooth scroll
/// still shows the band it left. `row` is the grid row it now sits at,
/// outside the scroll region.
pub const RetainedRow = struct {
    rvb: RowVB = .{},
    row: i32 = 0,
    live: bool = false,
};

/// One grid's smooth scroll on the surface that draws it (scroll_ease.zig),
/// with the rows it keeps for the band the offset opens. UI thread only.
pub const GridEase = struct {
    spring: scroll_ease.Ease = .{},
    /// This frame draws the grid eased: its whole scroll region, at
    /// `offset_px`. The frame that brings the ease to rest is one too, so the
    /// last offset drawn is zero.
    easing: bool = false,
    offset_px: f32 = 0,
    /// Rows that scrolled out, on both sides of the region. Their buffers
    /// came from the grid's row buffers and count toward the same bytes.
    retained: [2 * scroll_ease.retention_depth_rows]RetainedRow = @splat(.{}),

    pub fn moving(self: *const GridEase) bool {
        return self.spring.moving();
    }

    /// The scroll region the offset moves, clamped to `row_limit`; empty when
    /// nothing is eased.
    pub fn region(self: *const GridEase, row_limit: usize) [2]u32 {
        if (!self.easing) return .{ 0, 0 };
        return .{
            @intCast(@min(self.spring.region_start, row_limit)),
            @intCast(@min(self.spring.region_end, row_limit)),
        };
    }

    /// Advance the ease and settle whether this frame draws the grid eased.
    /// `scroll` is what the grid committed since the last paint; `row_vbs`
    /// must not have followed it yet, since the rows it pushes out are taken
    /// from them. `whole` says the scroll is of the grid's current size: one
    /// committed at another size cannot be given back and lands at once.
    ///
    /// Grid 1 never eases: it is the root, holding chrome and messages, and
    /// reserved negative ids are UI the core owns.
    fn plan(
        self: *GridEase,
        grid_id: i64,
        scroll: ?LayerScroll,
        whole: bool,
        row_vbs: []RowVB,
        row_limit: usize,
        ein: LayerEaseInput,
        row_h_px: i32,
    ) void {
        const s_ = &self.spring;
        const was_moving = s_.moving();
        s_.tick(ein.now_ns);
        if (s_.row_h_px != 0 and (s_.row_h_px != row_h_px or s_.region_end > row_limit)) s_.reset();

        if (scroll) |s| {
            // Rows kept beside another region mean nothing beside this one.
            if (s.row_start != s_.region_start or s.row_end != s_.region_end) self.dropRetained();
            // Rows already kept travel with every scroll of the region.
            for (&self.retained) |*r| {
                if (!r.live) continue;
                r.row = scroll_ease.shiftedRow(r.row, s.rows_delta);
                r.live = scroll_ease.keepsRetained(r.row, s.row_start, s.row_end);
            }
            if (grid_id >= 2 and whole and ein.animation and
                s_.seed(ein.now_ns, s.view_moved, s.rows_delta, row_h_px, s.row_start, s.row_end, ein.mousescroll_ver, ein.large_jump))
            {
                if (applog.isEnabled()) applog.appLog("[smooth_scroll_seed] gridId={d} rowsDelta={d}\n", .{ grid_id, s.rows_delta });
                self.retainScrolledOut(row_vbs, s);
            }
        }

        if (!s_.moving()) self.dropRetained();
        self.easing = was_moving or s_.moving();
        self.offset_px = @floatCast(s_.spring.offset_px);
    }

    /// Keep the buffers of the rows a scroll pushes out of the region, before
    /// shiftRowVBs hands them to the band it vacated. Each swaps with a free
    /// retained entry, so the byte total does not change.
    fn retainScrolledOut(self: *GridEase, row_vbs: []RowVB, s: LayerScroll) void {
        const shift: u32 = @intCast(@abs(s.rows_delta));
        const first: u32 = if (s.rows_delta > 0) s.row_start else s.row_end - shift;
        const end: usize = @min(@as(usize, first + shift), row_vbs.len);
        var r: usize = first;
        while (r < end) : (r += 1) {
            const rvb = &row_vbs[r];
            if (rvb.vb == null or rvb.uploaded_slot == SLOT_NONE or rvb.uploaded_len == 0) continue;
            const row = scroll_ease.shiftedRow(@intCast(r), s.rows_delta);
            if (!scroll_ease.keepsRetained(row, s.row_start, s.row_end)) continue;
            const entry = for (&self.retained) |*e| {
                if (!e.live) break e;
            } else return;
            const spare = entry.rvb;
            entry.* = .{ .rvb = rvb.*, .row = row, .live = true };
            rvb.* = .{ .vb = spare.vb, .vb_bytes = spare.vb_bytes };
        }
    }

    /// Retained rows stop being drawn; their buffers stay for the next capture.
    fn dropRetained(self: *GridEase) void {
        for (&self.retained) |*r| r.live = false;
    }

    /// Draw the retained rows at the offset, under the scissor already set.
    /// Returns how many failed.
    fn drawRetained(self: *const GridEase, g: *d3d11.Renderer, origin_x: f32, origin_y: f32, w: f32, h: f32, row_h_px: i32) u32 {
        var failed: u32 = 0;
        for (&self.retained) |*r| {
            if (!r.live) continue;
            const vb = r.rvb.vb orelse continue;
            const row_dy: f32 = @floatFromInt((r.row - @as(i32, @intCast(r.rvb.uploaded_origin_row))) * row_h_px);
            g.setLayerTransformScrolled(origin_x, origin_y + row_dy, w, h, self.offset_px) catch {
                failed += 1;
                continue;
            };
            g.drawVB(vb, r.rvb.uploaded_len) catch {
                failed += 1;
            };
        }
        return failed;
    }

    fn release(self: *GridEase, budget: *RowVBPhysicalBudget, retained_bytes: *usize) void {
        for (&self.retained) |*r| releaseRowVBs((&r.rvb)[0..1], budget, retained_bytes);
        self.* = .{};
    }

    /// Device loss: hand out one retained buffer without calling COM.
    fn detachOne(self: *GridEase) ?DetachedRowVB {
        for (&self.retained) |*r| {
            r.live = false;
            if (detachOneRowVB((&r.rvb)[0..1])) |d| return d;
        }
        return null;
    }
};

/// One grid's smooth sideways scroll on the surface that draws it
/// (hscroll_ease.zig), with the frames it keeps for the strip the offset
/// opens. UI thread only.
///
/// The ease is seeded by the paint that first sees a shift, not by the
/// flush that carried it: the rows worth keeping are the row buffers of the
/// last frame drawn, which only the UI thread owns.
pub const GridHEase = struct {
    ease: hscroll_ease.HEase = .{},
    /// This frame draws the text area's rows in `passes`. The frame that
    /// brings the ease to rest is one too, so the last picture drawn has
    /// every row at home.
    easing: bool = false,
    passes: hscroll_ease.Passes = .{},
    /// Per slot of `ease`, the buffers of the text area's rows as they were
    /// drawn before the shift that filled the slot: entry i is row
    /// `ease.region.row + i`. A list never shrinks and an entry past the
    /// region is a spare; an entry with `uploaded_len == 0` draws nothing.
    /// The buffers came from the grid's row buffers and count toward the
    /// same bytes.
    kept: [hscroll_ease.slot_count]std.ArrayListUnmanaged(RowVB) = @splat(.empty),

    pub fn moving(self: *const GridHEase) bool {
        return self.ease.moving();
    }

    /// The text area's rows this frame draws in passes, cut to `row_limit`;
    /// empty when the frame draws the grid as always.
    pub fn regionRows(self: *const GridHEase, row_limit: usize) [2]u32 {
        if (!self.easing) return .{ 0, 0 };
        return render_pipeline_helpers.hRegionRows(self.ease.region, row_limit);
    }

    /// Advance the ease and settle how this frame draws the grid. `damage`
    /// is what the grid's sideways view did since the last paint, and
    /// `row_vbs` must still hold the last frame's rows: a seed takes the
    /// text area's from them.
    fn plan(
        self: *GridHEase,
        alloc: std.mem.Allocator,
        terms: render_pipeline_helpers.HEaseTerms,
        row_vbs: []RowVB,
        ein: LayerEaseInput,
        cell_w_px: i32,
    ) void {
        const was_moving = self.ease.moving();
        self.ease.tick(ein.now_ns);
        switch (render_pipeline_helpers.hEaseAction(terms)) {
            .keep => {},
            .reset => self.ease.reset(),
            .seed => {
                const slot = self.ease.seed(ein.now_ns, terms.damage.shift, cell_w_px, ein.mousescroll_hor, ein.large_jump);
                // A frame that cannot be kept covers nothing: its strip
                // shows the background, as a slot the ease never filled.
                if (slot >= 0 and !self.keepOutgoing(alloc, @intCast(slot), row_vbs)) self.ease.lead_cols[@intCast(slot)] = 0;
            },
        }
        self.easing = was_moving or self.ease.moving();
        self.passes = self.ease.passes();
    }

    /// Move the buffers of the text area's rows into `slot`, replacing what
    /// it held. Each swaps with the slot's entry, so the byte total does not
    /// change and the grid's row gets the entry's buffer to upload into.
    /// False when the slot's list could not grow; nothing moved then.
    fn keepOutgoing(self: *GridHEase, alloc: std.mem.Allocator, slot: usize, row_vbs: []RowVB) bool {
        const region = self.ease.region;
        const list = &self.kept[slot];
        const old_len = list.items.len;
        if (old_len < region.rows) {
            list.resize(alloc, region.rows) catch return false;
            for (list.items[old_len..]) |*e| e.* = .{};
        }
        for (list.items[0..region.rows], 0..) |*entry, i| {
            const r = @as(usize, region.row) + i;
            if (r >= row_vbs.len) {
                entry.uploaded_len = 0;
                continue;
            }
            const rvb = &row_vbs[r];
            const spare = entry.*;
            entry.* = rvb.*;
            // A buffer that was never drawn from holds no picture.
            if (entry.vb == null or entry.uploaded_slot == SLOT_NONE) entry.uploaded_len = 0;
            rvb.* = .{ .vb = spare.vb, .vb_bytes = spare.vb_bytes };
        }
        return true;
    }

    /// Draw slot `slot`'s rows translated by `dx_px`, under the scissor
    /// already set. `origin_*` is the grid's top-left in the `w` x `h`
    /// extent the layer transform maps. Returns how many failed.
    fn drawKept(self: *const GridHEase, g: *d3d11.Renderer, slot: usize, origin_x: f32, origin_y: f32, w: f32, h: f32, row_h_px: i32, dx_px: f32) u32 {
        var failed: u32 = 0;
        const region = self.ease.region;
        const list = self.kept[slot].items;
        for (list[0..@min(list.len, region.rows)], 0..) |*e, i| {
            const vb = e.vb orelse continue;
            if (e.uploaded_len == 0) continue;
            const row: i32 = @intCast(@as(usize, region.row) + i);
            const row_dy: f32 = @floatFromInt((row - @as(i32, @intCast(e.uploaded_origin_row))) * row_h_px);
            g.setLayerTransform(origin_x + dx_px, origin_y + row_dy, w, h) catch {
                failed += 1;
                continue;
            };
            g.drawVB(vb, e.uploaded_len) catch {
                failed += 1;
            };
        }
        return failed;
    }

    /// Release the kept buffers and forget the ease; the lists keep their
    /// storage for the next grid.
    fn release(self: *GridHEase, budget: *RowVBPhysicalBudget, retained_bytes: *usize) void {
        for (&self.kept) |*list| releaseRowVBs(list.items, budget, retained_bytes);
        self.ease.reset();
        self.easing = false;
        self.passes = .{};
    }

    /// After `release`.
    fn deinit(self: *GridHEase, alloc: std.mem.Allocator) void {
        for (&self.kept) |*list| list.deinit(alloc);
    }

    /// Device loss: hand out one kept buffer without calling COM.
    fn detachOne(self: *GridHEase) ?DetachedRowVB {
        self.ease.reset();
        for (&self.kept) |*list| {
            if (detachOneRowVB(list.items)) |d| return d;
        }
        return null;
    }
};

pub const RowVBPhysicalBudget = render_pipeline_helpers.RowVBPhysicalBudget;

// =========================================================================
// Slot-based COW types (slot remapping + reference sharing)
// =========================================================================

/// Sentinel value for "no slot assigned".
pub const SLOT_NONE: u16 = std.math.maxInt(u16);

/// Physical row slot. Ref-counted vertex buffer shared across VertexSets.
pub const RowSlot = struct {
    verts: std.ArrayListUnmanaged(Vertex) = .empty,
    ref_count: u16 = 0, // 0=unused, 1=exclusive, 2+=shared
    origin_row: u32 = 0, // Logical row at vertex generation time (viewport Y translation)
    ver: u64 = 0, // Content version (incremented on each write)
};

/// Logical-to-physical row mapping (one per logical row per VertexSet).
pub const RowMapping = struct {
    slot: u16 = SLOT_NONE,
};

/// Number of RowSlot entries per chunk. 256 keeps a typical pool (a few
/// hundred rows) to 1-2 chunk allocations while keeping the fixed directory
/// small (256 * @sizeOf(?*SlotChunk) = 2048 bytes per pool).
const SLOTS_PER_CHUNK: usize = 256;

/// Directory size. SLOTS_PER_CHUNK * MAX_SLOT_CHUNKS == 65536 index values,
/// of which 65535 are usable slots -- SLOT_NONE (maxInt(u16)) is reserved as
/// the sentinel, and acquireSlot's `len >= SLOT_NONE` guard turns index-space
/// exhaustion into a graceful `null` (allocation-failure path callers already
/// handle) instead of a silent sentinel alias at 65535 or an @intCast panic
/// at 65536. (acquireSlot casts the index to u16 today; this fix does not
/// change that range.)
const MAX_SLOT_CHUNKS: usize = 256;

pub const SlotChunk = [SLOTS_PER_CHUNK]RowSlot;

/// Pool of physical row slots shared across all VertexSets in a TBS.
///
/// Pointer-stability rationale: `chunks` is a FIXED-SIZE array field (never
/// reallocated), so reading `chunks[i]` is a single non-moving load — no
/// concurrent writer can ever free or relocate this directory. Each
/// individual chunk is heap-allocated once via `alloc.create` and is never
/// moved or freed until SlotPool.deinit(); therefore a `*RowSlot` obtained
/// from `slotPtr`/`slotPtrConst` remains valid for the pool's entire
/// lifetime, even while other slots are concurrently being acquired on
/// another thread. This is what fixes the UAF: the OLD `ArrayListUnmanaged`
/// design could relocate+free the entire backing buffer on every single
/// `append`; this design never relocates anything after a chunk is created.
pub const SlotPool = struct {
    chunks: [MAX_SLOT_CHUNKS]?*SlotChunk = [_]?*SlotChunk{null} ** MAX_SLOT_CHUNKS,
    len: usize = 0, // number of logically-allocated slots (monotonic)
    free_list: std.ArrayListUnmanaged(u16) = .empty,

    /// Largest row payload observed since `layout_cols` last changed, or 0
    /// before this layout has written a row. `len` is monotonic and `release`
    /// keeps a slot's payload allocation, so without this the pool would stay
    /// pinned at the widest grid ever displayed.
    ///
    /// This is a measurement, not an estimate: a row's vertex count is the sum
    /// of its background runs, its glyph quads and its decoration, so no
    /// per-cell constant bounds it — a cell carrying a two-quad block glyph, an
    /// unmerged background and an underdouble already exceeds the core's own
    /// 12-verts-per-cell capacity estimate. Deriving the retirement threshold
    /// from a constant would retire the backing of any row denser than the
    /// guess on every release, and slot rotation would then reallocate it on
    /// the next write — per-frame heap churn on the render path. Comparing
    /// against what this layout actually produced cannot misjudge a dense row.
    layout_peak_verts: usize = 0,

    /// Width `layout_peak_verts` was observed at. A change discards the peak so
    /// it rebuilds against the new layout; otherwise a shrink would keep
    /// comparing against the widest grid ever displayed and never retire.
    layout_cols: u32 = 0,

    // pub: slotPtr is called cross-file (windows/ui/external_windows.zig,
    // the external-window TBS seed); slotPtrConst is made pub for symmetry.
    pub fn slotPtr(self: *SlotPool, idx: u16) *RowSlot {
        const chunk_idx = idx / SLOTS_PER_CHUNK;
        const offset = idx % SLOTS_PER_CHUNK;
        return &self.chunks[chunk_idx].?[offset];
    }

    pub fn slotPtrConst(self: *const SlotPool, idx: u16) *const RowSlot {
        const chunk_idx = idx / SLOTS_PER_CHUNK;
        const offset = idx % SLOTS_PER_CHUNK;
        return &self.chunks[chunk_idx].?[offset];
    }

    /// Publish the layout a subsequent noteRowVerts applies to. Discards the
    /// observed peak on a width change so retirement is measured against the
    /// new layout rather than the widest one ever displayed.
    pub fn noteLayoutWidth(self: *SlotPool, cols: u32) void {
        if (self.layout_cols == cols) return;
        self.layout_cols = cols;
        self.layout_peak_verts = 0;
    }

    /// Record a row payload this layout produced. Feeds the retirement floor,
    /// so a legitimately dense row raises the bar and keeps its own backing.
    pub fn noteRowVerts(self: *SlotPool, vert_count: usize) void {
        if (vert_count > self.layout_peak_verts) self.layout_peak_verts = vert_count;
    }

    /// Acquire an unused slot. Returns null on OOM or index-space exhaustion.
    pub fn acquireSlot(self: *SlotPool, alloc: std.mem.Allocator) ?u16 {
        if (self.free_list.items.len > 0) {
            return self.free_list.pop();
        }
        if (self.len >= SLOT_NONE) return null; // slot index space exhausted; SLOT_NONE is reserved
        const idx: u16 = @intCast(self.len);
        const chunk_idx: usize = @as(usize, idx) / SLOTS_PER_CHUNK;
        if (self.chunks[chunk_idx] == null) {
            // Every slot in a published chunk can eventually be released at
            // once. Reserve that worst case before publishing the chunk so
            // release() is infallible and never silently loses a slot.
            const chunk_slot_count = @min((chunk_idx + 1) * SLOTS_PER_CHUNK, @as(usize, SLOT_NONE));
            self.free_list.ensureTotalCapacity(alloc, chunk_slot_count) catch return null;
            const new_chunk = alloc.create(SlotChunk) catch return null;
            new_chunk.* = [_]RowSlot{.{}} ** SLOTS_PER_CHUNK;
            self.chunks[chunk_idx] = new_chunk;
        }
        self.len += 1;
        return idx;
    }

    /// Increment ref_count for a slot.
    pub fn retain(self: *SlotPool, idx: u16) void {
        if (idx == SLOT_NONE) return;
        self.slotPtr(idx).ref_count += 1;
    }

    /// Decrement ref_count. If it reaches 0, return slot to free_list.
    pub fn release(self: *SlotPool, alloc: std.mem.Allocator, idx: u16) void {
        if (idx == SLOT_NONE) return;
        const slot = self.slotPtr(idx);
        if (slot.ref_count == 0) return;
        slot.ref_count -= 1;
        if (slot.ref_count == 0) {
            // A slot reaching ref_count 0 is referenced by no VertexSet, so no
            // painter can reach it and its payload is dead — the next acquirer
            // overwrites it. Retire backing this layout has outgrown, mirroring
            // maybeShrinkRowStorage's 2x threshold. Freeing cannot fail, so
            // release stays infallible.
            if (render_pipeline_helpers.shouldRetireSlotBacking(slot.verts.capacity, self.layout_peak_verts)) {
                slot.verts.clearAndFree(alloc);
            }
            self.free_list.appendAssumeCapacity(idx);
        }
    }

    pub fn deinit(self: *SlotPool, alloc: std.mem.Allocator) void {
        for (&self.chunks) |*maybe_chunk| {
            if (maybe_chunk.*) |chunk| {
                for (chunk) |*s| s.verts.deinit(alloc);
                alloc.destroy(chunk);
                maybe_chunk.* = null;
            }
        }
        self.len = 0;
        self.free_list.deinit(alloc);
    }
};

pub const LayerScroll = render_pipeline_helpers.LayerScroll;
pub const HShiftDamage = render_pipeline_helpers.HShiftDamage;

/// What one surface's paint keeps for a layer it draws: its GPU row buffers
/// and the plan of the frame being drawn. UI thread only; the rows themselves
/// are read from the committed set the paint pinned.
pub const LayerPaintState = struct {
    grid_id: i64 = 0,
    row_vbs: std.ArrayListUnmanaged(RowVB) = .empty,
    /// The plan of one frame, settled by planLayerFrame and spent by
    /// drawSurfaceLayers.
    draw_rows: std.DynamicBitSetUnmanaged = .{},
    draw_all: bool = false,
    draw_scroll: ?LayerScroll = null,
    draw_blit_rect: ?render_pipeline_helpers.BlitRectPx = null,
    /// Layer-local, like everything the layer transform draws.
    blit_clear_band: ?struct { top_px: i32, bottom_px: i32 } = null,
    last_drawn_rows: usize = 0,
    /// The layer's smooth scroll; its buffers count toward the layer's.
    ease: GridEase = .{},
    /// The layer's smooth sideways scroll; its buffers count likewise.
    hease: GridHEase = .{},
    /// How far below its placed y_px this frame draws the layer
    /// (followScrollDyPx), and how far the previous plan drew it: when the
    /// two differ the layer's pixels moved.
    follow_dy_px: i32 = 0,
    prev_follow_dy_px: i32 = 0,

    /// Release this state's buffers and free the entry for another grid.
    fn release(self: *LayerPaintState, budget: *RowVBPhysicalBudget, retained_bytes: *usize) void {
        releaseRowVBs(self.row_vbs.items, budget, retained_bytes);
        self.row_vbs.items.len = 0;
        self.ease.release(budget, retained_bytes);
        self.hease.release(budget, retained_bytes);
        if (self.draw_rows.bit_length > 0) self.draw_rows.unsetAll();
        self.grid_id = 0;
        self.draw_all = false;
        self.draw_scroll = null;
        self.draw_blit_rect = null;
        self.blit_clear_band = null;
        self.last_drawn_rows = 0;
        self.follow_dy_px = 0;
        self.prev_follow_dy_px = 0;
    }

    /// The rows this frame draws in a sideways ease's passes, cut to
    /// `row_limit`; empty when it draws none so. A frame the vertical ease
    /// draws is not one: the two never run together.
    fn hEasedRows(self: *const LayerPaintState, row_limit: usize) [2]u32 {
        if (self.ease.easing) return .{ 0, 0 };
        return self.hease.regionRows(row_limit);
    }

    /// Something of this layer is redrawn this frame.
    fn drawsAnything(self: *const LayerPaintState) bool {
        return self.draw_all or self.draw_blit_rect != null or self.draw_rows.findFirstSet() != null;
    }
};

pub const RowVerts = struct {
    verts: std.ArrayListUnmanaged(Vertex) = .empty,

    // Row-local GPU VB (D3D11). Kept in App so WM_PAINT can bind per row.
    vb: ?*c.ID3D11Buffer = null,
    vb_bytes: usize = 0,

    // CPU-side generation increments when verts are replaced by onVerticesRow().
    gen: u64 = 0,
    // Last uploaded generation to vb.
    uploaded_gen: u64 = 0,

    // Logical row index that vertices were generated for. Used to compute viewport
    // Y translation at draw time when a row moves due to grid_scroll without
    // vertex regeneration (same pattern as macOS rowSlotSourceRows).
    origin_row: u32 = 0,
};

pub const PaintRowRange = struct {
    start: usize,
    count: usize,
};

/// The buffers one surface paints with: per-row GPU vertex buffers, the
/// cursor and scrollbar overlays, the per-paint lists, and
/// where the cursor was last painted. The main window and every external
/// window hold one; they used to be two sets of fields under two sets of
/// names, and the shared row pass took them one pointer at a time.
pub const SurfacePaintState = struct {
    // Per-row GPU vertex buffers (TBS: uploaded from committed set row_verts).
    row_vbs: std.ArrayListUnmanaged(RowVB) = .empty,
    row_vb_retained_bytes: usize = 0,
    // Persistent destination for linear dirty-row/range union during scroll.
    scroll_rows_merge_scratch: std.ArrayListUnmanaged(u32) = .empty,
    cursor_vb: ?*c.ID3D11Buffer = null,
    cursor_vb_bytes: usize = 0,
    scrollbar_vb: ?*c.ID3D11Buffer = null,
    scrollbar_vb_bytes: usize = 0,
    // A captionless external window's window buttons and drag bar.
    caption_vb: ?*c.ID3D11Buffer = null,
    caption_vb_bytes: usize = 0,
    // Per-paint lists, reused so a paint does not allocate.
    dirty_row_keys: std.ArrayListUnmanaged(u32) = .empty,
    rows_to_draw: std.ArrayListUnmanaged(u32) = .empty,
    present_rects: std.ArrayListUnmanaged(c.RECT) = .empty,
    // Row the cursor was last painted into back_tex, erased before a shift.
    last_painted_cursor_row: ?u32 = null,
    /// Which grid that row belongs to. A surface draws one cursor, but the
    /// grid that owns it changes as the user moves between windows, and the
    /// row is that grid's OWN row -- so a row remembered from the last paint
    /// cannot be placed with the grid holding the cursor now.
    last_painted_cursor_grid: i64 = 0,
    /// Paint state of each non-root layer this surface drew. Never shrinks: a
    /// free entry has `grid_id == 0` and keeps its storage for the next grid.
    layers: std.ArrayListUnmanaged(LayerPaintState) = .empty,
    layer_row_vb_retained_bytes: usize = 0,
    /// The damage spans and redraw bands of the paint being drawn
    /// (planLayerFrame), reused so a paint does not allocate.
    damage_spans: std.ArrayListUnmanaged(core.damage_bands.Band) = .empty,
    bands: std.ArrayListUnmanaged(core.damage_bands.Band) = .empty,
    /// Split islands only: each damage span with its owner's columns
    /// (content px), so the present leaves out what the full-width bands
    /// only redrew unchanged. Empty without split islands.
    split_damage: std.ArrayListUnmanaged(c.RECT) = .empty,
    /// A span could not be recorded there: the present falls back to the
    /// bands, which cover it.
    split_damage_lost: bool = false,
    /// Split islands only: the client px rects this partial frame restores
    /// to the ground and the cards before its rows (planSplitBaseRestores).
    /// Empty unless a translucent layer blends outside the window grids.
    split_restore: std.ArrayListUnmanaged(c.RECT) = .empty,
    /// The layers where the paint being drawn places them (planLayerFrame),
    /// reused so a paint does not allocate.
    drawn_layers: std.ArrayListUnmanaged(SurfaceLayer) = .empty,
    /// The root grid's smooth scroll; its buffers count toward the root's.
    /// Only an external window's root ever eases (GridEase.plan).
    root_ease: GridEase = .{},
    /// The root grid's smooth sideways scroll, under the same rule.
    root_hease: GridHEase = .{},

    pub fn layerState(self: *SurfacePaintState, grid_id: i64) ?*LayerPaintState {
        for (self.layers.items) |*s| {
            if (s.grid_id == grid_id) return s;
        }
        return null;
    }

    /// Some layer's smooth scroll has not come to rest: the surface owes
    /// another frame even with nothing else to draw.
    pub fn easeMoving(self: *const SurfacePaintState) bool {
        if (self.root_ease.moving() or self.root_hease.moving()) return true;
        for (self.layers.items) |*s| {
            if (s.grid_id != 0 and (s.ease.moving() or s.hease.moving())) return true;
        }
        return false;
    }

    /// Give every non-root layer of `layers` a paint state and free the states
    /// of grids no longer placed, returning their buffers to the budget. A
    /// layer new to this surface is drawn whole. Fails only to allocate a
    /// state, which the caller treats as a failed paint.
    pub fn syncLayers(
        self: *SurfacePaintState,
        alloc: std.mem.Allocator,
        budget: *RowVBPhysicalBudget,
        layers: []const SurfaceLayer,
    ) error{OutOfMemory}!void {
        for (self.layers.items) |*s| {
            if (s.grid_id == 0) continue;
            const placed = for (layers) |layer| {
                if (layer.grid_id == s.grid_id) break true;
            } else false;
            if (!placed) s.release(budget, &self.layer_row_vb_retained_bytes);
        }
        if (layers.len <= 1) return;
        for (layers[1..]) |layer| {
            if (self.layerState(layer.grid_id) != null) continue;
            const s = self.layerState(0) orelse blk: {
                try self.layers.append(alloc, .{});
                break :blk &self.layers.items[self.layers.items.len - 1];
            };
            s.grid_id = layer.grid_id;
            s.last_drawn_rows = std.math.maxInt(usize);
        }
    }

    pub fn deinit(self: *SurfacePaintState, alloc: std.mem.Allocator, row_vb_budget: *RowVBPhysicalBudget) void {
        for (self.layers.items) |*s| {
            s.release(row_vb_budget, &self.layer_row_vb_retained_bytes);
            s.hease.deinit(alloc);
            s.row_vbs.deinit(alloc);
            s.draw_rows.deinit(alloc);
        }
        self.layers.deinit(alloc);
        self.damage_spans.deinit(alloc);
        self.split_damage.deinit(alloc);
        self.split_restore.deinit(alloc);
        self.bands.deinit(alloc);
        self.drawn_layers.deinit(alloc);
        self.root_ease.release(row_vb_budget, &self.row_vb_retained_bytes);
        self.root_hease.release(row_vb_budget, &self.row_vb_retained_bytes);
        self.root_hease.deinit(alloc);
        releaseRowVBs(self.row_vbs.items, row_vb_budget, &self.row_vb_retained_bytes);
        self.row_vbs.deinit(alloc);
        self.scroll_rows_merge_scratch.deinit(alloc);
        self.dirty_row_keys.deinit(alloc);
        self.rows_to_draw.deinit(alloc);
        self.present_rects.deinit(alloc);
        if (self.cursor_vb) |vb| _ = vb.lpVtbl.*.Release.?(vb);
        self.cursor_vb = null;
        self.cursor_vb_bytes = 0;
        if (self.scrollbar_vb) |vb| _ = vb.lpVtbl.*.Release.?(vb);
        self.scrollbar_vb = null;
        self.scrollbar_vb_bytes = 0;
        if (self.caption_vb) |vb| _ = vb.lpVtbl.*.Release.?(vb);
        self.caption_vb = null;
        self.caption_vb_bytes = 0;
    }
};

/// One bar of one surface: fade, drag, track-repeat and the view it last
/// showed. The main window and every external window hold one for the
/// vertical bar and one for the horizontal bar, and ui/scrollbar.zig drives
/// them all through one implementation.
///
/// A "view" is the three numbers the core's rules for the bar's axis take:
/// topline, botline and line_count for the vertical bar; leftcol, text_cols
/// and content_cols for the horizontal one.
pub const ScrollbarState = struct {
    visible: bool = false,
    alpha: f32 = 0.0,
    target_alpha: f32 = 0.0,
    hover: bool = false,
    dragging: bool = false,
    // Where on the knob the press landed, from its start along the axis: the
    // knob keeps that point under the pointer for the whole drag.
    drag_grab_px: f32 = 0,
    repeat_dir: i8 = 0, // -1 = page up / left, 1 = page down / right, 0 = none
    repeat_timer: c.UINT_PTR = 0,
    hide_timer: c.UINT_PTR = 0,
    last_scroll_time: i64 = 0, // ms, drag RPC throttle
    // Throttled drag target, -1 = none: a line for the vertical bar (with
    // pending_use_bottom), a leftcol for the horizontal one.
    pending_target: i64 = -1,
    pending_use_bottom: bool = false,
    // View last shown (first number -1 = never).
    last_view: [3]i64 = .{ -1, -1, -1 },
    // Grid the bar last showed (0 = none yet); kept while grid_mu is busy.
    last_grid: i64 = 0,
    // Horizontal bar: the view last read for `held_view_grid` (0 = none),
    // served while grid_mu is busy. The vertical bar's is App.viewport_cache.
    held_view: [3]i64 = .{ 0, 0, 0 },
    held_view_grid: i64 = 0,
};

/// Both bars' alphas as a paint snapshots them under its lock.
pub const ScrollbarAlphas = struct {
    vertical: f32 = 0,
    horizontal: f32 = 0,

    pub fn of(self: ScrollbarAlphas, axis: render_pipeline_helpers.ScrollbarAxis) f32 {
        return if (axis == .vertical) self.vertical else self.horizontal;
    }

    /// Whether either bar is drawn at all.
    pub fn any(self: ScrollbarAlphas) bool {
        return self.vertical > 0.001 or self.horizontal > 0.001;
    }
};

/// What every window's surface keeps, the main window's and each external
/// window's alike: the vertex state, the triple buffer, the draw buffers, the
/// scrollbar, and the paint-retry and atlas bookkeeping. They were loose fields
/// on App for the main window and a parallel set on ExternalWindow, so every
/// helper took them one by one.
pub const WindowSurface = struct {
    // CPU-side surface state (grid dims, dirty tracking).
    surface: SurfaceState = .{},
    // Triple-buffered surface for lock-free vertex handoff (core → UI thread).
    tbs: TripleBufferedSurface = .{},
    // The draw buffers.
    paint: SurfacePaintState = .{},
    // The vertical scrollbar (ui/scrollbar.zig).
    scrollbar: ScrollbarState = .{},
    // The horizontal scrollbar; idle unless [scrollbar] horizontal is on.
    hscrollbar: ScrollbarState = .{},
    /// This flush owes the window an invalidate. Set under `app.mu` by work
    /// that joins the open flush (core callbacks, and a window seeding its
    /// write set mid-flush), cleared only by onFlushEnd or a failed flush —
    /// never by paint: a paint landing mid-flush would erase the request
    /// before onFlushEnd read it, leaving the window a flush behind.

    flush_needs_invalidate: bool = false,
    /// Whether the committed cursor set holds any vertices, recorded by paint
    /// under `app.mu`: whether a blink toggle changes a pixel here. Committed,
    /// not staged, state: a cancelled flush never reaches the screen.
    /// `last_painted_cursor_row` cannot answer it, being cleared on every
    /// blink-off.
    has_committed_cursor: bool = true,
    paint_retry: PaintRetryState = .{},
    paint_retry_deadline_ms: u64 = 0,
    // The App's atlas_upload_seq this window's last paint saw (syncSharedAtlas).
    atlas_seen_upload_seq: u64 = 0,
    // OLE drop target. See ui/drop_target.zig; opaque here so app.zig carries
    // none of the COM plumbing.
    drop_target: ?*anyopaque = null,

    /// A paint of this surface succeeded: the retry it was owed is done.
    pub fn completePaintRetry(self: *WindowSurface) void {
        self.paint_retry_deadline_ms = 0;
        _ = self.paint_retry.succeeded();
    }

    /// Release every row VB, for a paint that draws no rows (flat or
    /// decorated) after an earlier row-mode frame.
    pub fn dropRowVBs(self: *WindowSurface, app: *App) void {
        _ = resizeRowVBsForPaint(app.alloc, &self.paint.row_vbs, &app.row_vb_budget, &self.paint.row_vb_retained_bytes, 0);
    }

    pub const RecoveryVB = struct {
        buffer: *c.ID3D11Buffer,
        row_bytes: usize,
        /// The bytes are owed to `paint.layer_row_vb_retained_bytes`, not to
        /// the root's.
        layer: bool = false,
    };

    /// Whether a knob of either bar is being dragged.
    pub fn barDragging(self: *const WindowSurface) bool {
        return self.scrollbar.dragging or self.hscrollbar.dragging;
    }

    /// Whether either bar holds the left button: a knob drag or a track
    /// press that repeats. Its release is the bar's, not the editor's.
    pub fn barPressHeld(self: *const WindowSurface) bool {
        return self.barDragging() or self.scrollbar.repeat_timer != 0 or self.hscrollbar.repeat_timer != 0;
    }

    pub fn barAlphas(self: *const WindowSurface) ScrollbarAlphas {
        return .{ .vertical = self.scrollbar.alpha, .horizontal = self.hscrollbar.alpha };
    }

    /// Detach one of this surface's device-bound buffers without calling COM,
    /// for device-loss teardown; the caller releases it after dropping app.mu.
    /// `row_bytes` is what a row buffer returns to the row budget. Caller
    /// holds app.mu.
    pub fn detachOneRecoveryVB(self: *WindowSurface) ?RecoveryVB {
        if (detachOneRowVB(self.paint.row_vbs.items)) |d| return .{ .buffer = d.buffer, .row_bytes = d.bytes };
        if (self.paint.root_ease.detachOne()) |d| return .{ .buffer = d.buffer, .row_bytes = d.bytes };
        if (self.paint.root_hease.detachOne()) |d| return .{ .buffer = d.buffer, .row_bytes = d.bytes };
        for (self.paint.layers.items) |*s| {
            if (detachOneRowVB(s.row_vbs.items)) |d| return .{ .buffer = d.buffer, .row_bytes = d.bytes, .layer = true };
            if (s.ease.detachOne()) |d| return .{ .buffer = d.buffer, .row_bytes = d.bytes, .layer = true };
            if (s.hease.detachOne()) |d| return .{ .buffer = d.buffer, .row_bytes = d.bytes, .layer = true };
        }
        if (self.paint.cursor_vb) |vb| {
            self.paint.cursor_vb = null;
            self.paint.cursor_vb_bytes = 0;
            return .{ .buffer = vb, .row_bytes = 0 };
        }
        if (self.paint.scrollbar_vb) |vb| {
            self.paint.scrollbar_vb = null;
            self.paint.scrollbar_vb_bytes = 0;
            return .{ .buffer = vb, .row_bytes = 0 };
        }
        if (self.paint.caption_vb) |vb| {
            self.paint.caption_vb = null;
            self.paint.caption_vb_bytes = 0;
            return .{ .buffer = vb, .row_bytes = 0 };
        }
        return null;
    }
};

pub const ExternalWindow = struct {
    hwnd: c.HWND,
    window_wake_cookie: usize,
    win_id: i64 = 0, // Neovim window handle
    renderer: d3d11.Renderer,

    /// The state every window's surface keeps; see WindowSurface.
    surf: WindowSurface = .{},
    /// This surface's windowChainUnnamedKey as of its last reconcile.
    window_chain_unnamed_key: u64 = 0,

    needs_renderer_resize: bool = false, // Deferred renderer resize (to avoid deadlock)
    needs_window_resize: bool = false, // Deferred window resize (to avoid deadlock with WM_SIZE)
    pending_window_w: c_int = 0, // Pending window width for deferred resize
    pending_window_h: c_int = 0, // Pending window height for deferred resize
    // DPI scale of the monitor this external window is currently on (may
    // differ from app.dpi_scale on a mixed-DPI multi-monitor setup). Used
    // ONLY for this window's own scrollbar hit-test geometry — NOT for font
    // rasterization, which remains driven solely by the shared app.atlas
    // (see ExternalWndProc's WM_DPICHANGED case for why).
    dpi_scale: f32 = 1.0,
    cached_bg_color: ?[3]f32 = null, // Cached background color for cmdline (persists across redraws)
    decorated_scratch: std.ArrayListUnmanaged(Vertex) = .empty, // drawDecoratedExternalSurface's output


    // When true, suppress tryResizeGrid in WM_SIZE handler (programmatic resize from grid_resize).
    suppress_resize_callback: bool = false,

    // Close state - set when window is scheduled for closing (don't paint or access renderer)
    is_pending_close: bool = false,

    /// App.external_session_generation when this window was created. Its
    /// position is saved on close only while that is still the current one.
    session_generation: u64 = 0,

    // Paint reference count - prevents freeing while paint is in progress
    // DXGI operations can pump Win32 messages, so close could be triggered during paint.
    // This counter ensures ext_win isn't freed until all paint operations complete.
    paint_ref_count: u32 = 0,

    // Pointer is over the decorated surface's copy-content button.
    copy_button_hover: bool = false,
    // `titlebar_style = "hidden"` on a normal window: its self-drawn
    // caption (ui/caption_reveal.zig).
    caption: caption_reveal.ExternalCaption = .{},
    // The left press landed on the copy button; only then does its release
    // copy (a press on the message text slid onto the button did not).
    copy_button_pressed: bool = false,
    // A copy just succeeded, so the button shows a checkmark instead of the
    // copy icon until TIMER_COPY_BUTTON_REVERT fires.
    copy_button_copied: bool = false,
    // Reads left for the pending copy click (TIMER_COPY_BUTTON_RETRY).
    copy_attempts_left: u8 = 0,
    // msg_show only: the close badge's pointer state and whether the user
    // dragged the window off its slot (shared rule, frontend_rules).
    msg_chrome: core.frontend_rules.MsgShowChrome = .{},
    // The left press landed on the close badge; only then does its release
    // close the window.
    close_badge_pressed: bool = false,
    // Pointer is over a message surface, reported to the core so it holds the
    // view's auto-hide countdown. Tracked here so an ordinary mouse move does
    // not take the core's grid lock on every WM_MOUSEMOVE.
    msg_hover: bool = false,

    // Scratch buffer for vertex copy during paint (avoids per-frame alloc).
    // Per-window to prevent re-entrancy corruption when DXGI Present pumps messages.
    paint_scratch: std.ArrayListUnmanaged(Vertex) = .empty,
    paint_row_ranges: std.ArrayListUnmanaged(PaintRowRange) = .empty,
    // Whether the last paint drew any content row (paintDrawsContentRows),
    // for atlasUploadOwesFullPaint.
    paint_drew_content_rows: bool = false,
    // back_tex holds the last row-mode frame. False until a full row frame
    // presents; every failure path and every recreate clears it.
    back_tex_valid: bool = false,
    // A reused window shown cloaked: the next successful present uncloaks it.
    uncloak_on_present: bool = false,

    pub fn deinit(
        self: *ExternalWindow,
        alloc: std.mem.Allocator,
        row_vb_budget: *RowVBPhysicalBudget,
    ) void {
        // Clear user data first to prevent WndProc from accessing App during destruction
        _ = c.SetWindowLongPtrW(self.hwnd, c.GWLP_USERDATA, 0);

        // Destroy window first (this will process WM_DESTROY etc.)
        _ = c.DestroyWindow(self.hwnd);

        self.deinitKeepingWindow(alloc, row_vb_budget);
        self.renderer.deinit();
    }

    /// Everything deinit releases but the HWND and the renderer, for a window
    /// parked to be reused (ParkedExternalWindow).
    pub fn deinitKeepingWindow(
        self: *ExternalWindow,
        alloc: std.mem.Allocator,
        row_vb_budget: *RowVBPhysicalBudget,
    ) void {
        self.paint_scratch.deinit(alloc);
        self.paint_row_ranges.deinit(alloc);
        self.decorated_scratch.deinit(alloc);
        self.surf.surface.deinitCpuState(alloc);
        self.surf.paint.deinit(alloc, row_vb_budget);
        self.surf.tbs.deinit(alloc); // Handles slot release + pool deinit
    }
};

/// A decorated window (cmdline, popupmenu, message) hidden at close and kept
/// for the next open of the same grid: Neovim hides the cmdline after every
/// command, and a new HWND, swapchain and composition target each time was
/// the bulk of showing it. Not in external_windows, so nothing routes to it,
/// paints it or finds it by HWND. UI thread only.
pub const ParkedExternalWindow = struct {
    grid_id: i64,
    hwnd: c.HWND,
    renderer: d3d11.Renderer,
};

// =========================================================================
// Shared surface helpers (used by both main window and external windows)
// =========================================================================

/// Build a sorted, deduplicated list of row indices to draw.
///
/// When `force_full` is true, enumerates all rows in [0, total_rows).
/// Otherwise uses the provided `dirty_row_keys`.
/// All indices are clamped to [0, max_valid_row) and deduplicated.
pub fn computeRowsToDraw(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u32),
    force_full: bool,
    dirty_row_keys: []const u32,
    total_rows: u32,
    max_valid_row: u32,
) bool {
    out.clearRetainingCapacity();

    // Reserve the complete row range once. This also leaves enough room for
    // scroll-exposed rows appended later in the same paint without hot-path
    // allocation.
    out.ensureTotalCapacity(alloc, @max(total_rows, max_valid_row)) catch return false;

    // Postcondition, O(rows) so Debug only: ascending, unique, below max_valid_row.
    defer if (builtin.mode == .Debug) std.debug.assert(render_pipeline_helpers.rowsSortedUnique(out.items, max_valid_row));

    if (force_full) {
        var r: u32 = 0;
        const n: u32 = @min(total_rows, max_valid_row);
        while (r < n) : (r += 1) {
            out.appendAssumeCapacity(r);
        }
        return true; // Already in order, no duplicates possible.
    }

    // Dirty-row path: filter to valid range, then sort + dedup.
    for (dirty_row_keys) |k| {
        if (k < max_valid_row) {
            out.appendAssumeCapacity(k);
        }
    }

    if (out.items.len <= 1) return true;

    std.sort.pdq(u32, out.items, {}, comptime std.sort.asc(u32));

    // Deduplicate in-place.
    var w: usize = 1;
    var i: usize = 1;
    while (i < out.items.len) : (i += 1) {
        if (out.items[i] != out.items[w - 1]) {
            out.items[w] = out.items[i];
            w += 1;
        }
    }
    out.items.len = w;
    return true;
}

/// The grid-local row a cursor's vertices sit on. Core cursor vertices are
/// grid-local pixels with y down.
pub fn cursorRowFromVerts(verts: []const Vertex, row_h_px: i32) u32 {
    if (verts.len == 0 or row_h_px <= 0) return 0;
    var min_y: f32 = verts[0].position[1];
    var max_y: f32 = min_y;
    for (verts[1..]) |v| {
        if (v.position[1] < min_y) min_y = v.position[1];
        if (v.position[1] > max_y) max_y = v.position[1];
    }
    const row_i: i32 = @intFromFloat(@floor(
        (min_y + max_y) * 0.5 / @as(f32, @floatFromInt(row_h_px)),
    ));
    return @intCast(@max(0, row_i));
}

/// Flatten a committed set into `scratch` for a surface drawn as one list
/// (decorated windows). The committed set, not the per-row
/// mirror the core thread writes one callback at a time: a paint landing
/// between two rows of a flush showed new and old rows together, and a
/// cancelled flush left its partial rows on screen until the resend.
/// `set` must be held by the paint (acquireForPaint).
pub fn snapshotSetRows(
    alloc: std.mem.Allocator,
    scratch: *std.ArrayListUnmanaged(Vertex),
    row_ranges: *std.ArrayListUnmanaged(PaintRowRange),
    set: *const VertexSet,
    pool: *const SlotPool,
) bool {
    scratch.clearRetainingCapacity();
    row_ranges.clearRetainingCapacity();
    scratch.ensureTotalCapacity(alloc, set.recomputeVertCount(pool)) catch return false;
    row_ranges.ensureTotalCapacity(alloc, set.row_map.items.len) catch return false;
    var start: usize = 0;
    for (set.row_map.items) |m| {
        if (m.slot == SLOT_NONE) continue;
        const verts = pool.slotPtrConst(m.slot).verts.items;
        if (verts.len == 0) continue;
        scratch.appendSliceAssumeCapacity(verts);
        row_ranges.appendAssumeCapacity(.{ .start = start, .count = verts.len });
        start += verts.len;
    }
    return true;
}

fn ensureBudgetedRowVertexBuffer(
    g: *d3d11.Renderer,
    budget: *RowVBPhysicalBudget,
    surface_retained_bytes: *usize,
    vb_ptr: *?*c.ID3D11Buffer,
    vb_bytes_ptr: *usize,
    need_bytes: usize,
) !void {
    if (need_bytes == 0) return;
    if (vb_ptr.* != null and vb_bytes_ptr.* >= need_bytes) return;

    const old_bytes = if (vb_ptr.* != null) vb_bytes_ptr.* else 0;
    const new_bytes = d3d11.Renderer.plannedExternalVertexBufferCapacity(
        old_bytes,
        need_bytes,
    ) orelse return error.RowVBPhysicalBudgetExceeded; // no single buffer can hold this row
    var reservation = try budget.reserveGrowth(
        surface_retained_bytes.*,
        old_bytes,
        new_bytes,
    );
    errdefer budget.cancel(&reservation);
    try g.replaceExternalVertexBuffer(vb_ptr, vb_bytes_ptr, new_bytes);
    budget.commit(surface_retained_bytes, &reservation);
}

/// Upload slot vertex data to a separate RowVB, comparing slot identity + version.
/// Used by TBS-based paint path where CPU verts and GPU VBs are separate arrays.
pub fn ensureRowVBReadyFromSlot(
    g: *d3d11.Renderer,
    budget: *RowVBPhysicalBudget,
    surface_retained_bytes: *usize,
    vb: *RowVB,
    mapping: RowMapping,
    pool: *const SlotPool,
) !bool {
    if (mapping.slot == SLOT_NONE) return false;
    const slot = pool.slotPtrConst(mapping.slot);
    const src = slot.verts.items;
    if (src.len == 0) return false;

    if (vb.uploaded_slot != mapping.slot or vb.uploaded_ver != slot.ver or vb.vb == null or vb.vb_bytes < src.len * @sizeOf(Vertex)) {
        const need_bytes = src.len * @sizeOf(Vertex);
        try ensureBudgetedRowVertexBuffer(
            g,
            budget,
            surface_retained_bytes,
            &vb.vb,
            &vb.vb_bytes,
            need_bytes,
        );
        try g.uploadVertsToVB(vb.vb.?, src);
        vb.uploaded_slot = mapping.slot;
        vb.uploaded_ver = slot.ver;
        vb.uploaded_len = src.len;
        vb.uploaded_origin_row = slot.origin_row;
        return true;
    }

    return false;
}

/// Shift the row_vbs array to match a scroll delta.
/// After scroll up by N (delta > 0): row_vbs[i] = row_vbs[i+N], vacated tail entries reset.
/// After scroll down by N (delta < 0): row_vbs[i] = row_vbs[i-N], vacated head entries reset.
/// This keeps uploaded_slot aligned with row_map so VBs don't need re-upload for shifted rows.
/// The vacated entries keep the scrolled-off rows' GPU buffers and only reset
/// their upload state.
pub fn shiftRowVBs(row_vbs: []RowVB, delta: i32, row_start: u32, row_end: u32) void {
    const end: usize = @min(@as(usize, @intCast(row_end)), row_vbs.len);
    if (delta == 0 or row_start >= end) return;
    const band = render_pipeline_helpers.rotateRegion(RowVB, row_vbs, row_start, end, delta);
    for (row_vbs[band.start..band.end]) |*vb| {
        vb.uploaded_slot = SLOT_NONE;
        vb.uploaded_ver = 0;
    }
}

/// Scroll state consumed by paint. Returned by applyScrollShift.
pub const ScrollShiftResult = struct {
    /// The scroll region rect (in back_tex coords). null if no scroll was applied.
    scroll_rect: ?c.RECT = null,
    /// False when dirty-row union scratch could not grow. The caller must not
    /// present this partially shifted back buffer and must schedule a full draw.
    rows_complete: bool = true,
};

/// Apply scroll pixel shift to back_tex, shift row_vbs, and add cursor ghost
/// rows to rows_to_draw.  Shared between main window and external windows.
/// macOS equivalent: encodePendingMainRowScrollCopy + dirty row expansion
/// in GridSurfaceRenderer.draw().
/// When fast path is blocked (no scroll_rect), both platforms skip this
/// entirely and redraw all dirty rows from scratch.
///
/// Parameters:
///   g:                   Renderer owning back_tex
///   alloc:               Allocator for rows_to_draw appends
///   row_vbs:             GPU VB tracking array to shift
///   rows_to_draw:        Dirty row list (modified: cursor ghost rows appended)
///   scroll_rect:         Scroll region in row-relative pixels (`.right` = 0 means "fill with renderer width")
///   scroll_dy_px:        Pixel shift amount (negative = content moves up, positive = down)
///   vb_shift_rows:       Row-unit shift for row_vbs (same sign convention as grid_scroll rows_delta)
///   last_cursor_row_ptr: Pointer to last painted cursor row tracker (read + cleared)
///   last_cursor_on_root: That row is the root's; false leaves it untouched
///   row_h_px:            Row height in pixels
///   effective_rows:      Total valid row count
///   y_offset:            Content Y offset in back_tex pixels (e.g. tabbar height). 0 for ext windows.
pub fn applyScrollShift(
    g: *d3d11.Renderer,
    alloc: std.mem.Allocator,
    row_vbs: []RowVB,
    rows_to_draw: *std.ArrayListUnmanaged(u32),
    row_merge_scratch: *std.ArrayListUnmanaged(u32),
    scroll_rect: c.RECT,
    scroll_dy_px: i32,
    vb_shift_rows: i32,
    scroll_row_start: u32,
    scroll_row_end: u32,
    last_cursor_row_ptr: *?u32,
    last_cursor_on_root: bool,
    row_h_px: i32,
    effective_rows: u32,
    y_offset: i32,
) ScrollShiftResult {
    if (scroll_dy_px == 0) return .{};

    if (applog.isEnabled()) applog.appLog(
        "[scroll_diag] applyScrollShift dy_px={d} vb_shift={d} row_range=[{d},{d}) row_vbs_len={d} rect=({d},{d},{d},{d}) row_h={d} eff_rows={d}\n",
        .{ scroll_dy_px, vb_shift_rows, scroll_row_start, scroll_row_end, row_vbs.len, scroll_rect.left, scroll_rect.top, scroll_rect.right, scroll_rect.bottom, row_h_px, effective_rows },
    );

    // 1. Shift row_vbs within the scroll region only, matching remapRowSlots'
    //    [row_start, row_end) range.  Shifting the full array corrupts VB
    //    tracking for rows outside the scroll region (e.g. tabline at row 0).
    shiftRowVBs(row_vbs, vb_shift_rows, scroll_row_start, scroll_row_end);

    // 2. Cursor ghost erasure: add previous cursor row (shifted + original) to
    //    rows_to_draw. Only a row of the root is one: a cursor last painted in
    //    a hosted float names that float's row, which the root's shift did not
    //    move, and the layer plan still needs it to repaint the float.
    if (!last_cursor_on_root) {
        // Leave it for the layer plan.
    } else if (last_cursor_row_ptr.*) |prev_cr| {
        if (row_h_px > 0) {
            const scroll_rows: i32 = @divTrunc(scroll_dy_px, row_h_px);
            const shifted_row: i32 = @as(i32, @intCast(prev_cr)) + scroll_rows;
            if (shifted_row >= 0 and shifted_row < @as(i32, @intCast(effective_rows))) {
                const sr_u32: u32 = @intCast(shifted_row);
                if (!render_pipeline_helpers.insertSortedRow(alloc, rows_to_draw, sr_u32)) {
                    return .{ .rows_complete = false };
                }
            }
            if (prev_cr < effective_rows) {
                if (!render_pipeline_helpers.insertSortedRow(alloc, rows_to_draw, prev_cr)) {
                    return .{ .rows_complete = false };
                }
            }
        }
    }
    if (last_cursor_on_root) last_cursor_row_ptr.* = null;

    // 3. Fill in scroll rect and apply pixel shift on back_tex.
    var filled = scroll_rect;
    if (filled.right == 0) {
        filled.right = @intCast(g.width);
    }
    filled.top += y_offset;
    filled.bottom += y_offset;

    const scroll_copy_ok = g.scrollBackTex(filled, scroll_dy_px);

    // 4. When multiple scroll flushes accumulate before a paint, the back buffer
    //    shift leaves gap rows with stale pixels.  The per-flush dirty bitmap
    //    only covers each flush's own vacated rows, but the accumulated shift
    //    exposes abs(vb_shift_rows) rows that scrollBackTex could not fill from
    //    valid source pixels.  Add those gap rows to rows_to_draw so they are
    //    redrawn from the current slot data.
    if (row_h_px > 0) {
        const abs_shift: u32 = @intCast(if (vb_shift_rows < 0) -vb_shift_rows else vb_shift_rows);
        if (abs_shift > 1 or !scroll_copy_ok) {
            const region_top_row: u32 = @intCast(@divTrunc(filled.top - y_offset, row_h_px));
            const region_bot_row: u32 = @intCast(@divTrunc(filled.bottom - y_offset, row_h_px));
            const region_height: u32 = region_bot_row - region_top_row;

            if (!scroll_copy_ok or abs_shift >= region_height) {
                // scrollBackTex reported failure (resource/context missing,
                // staging texture OOM, or the shift covered the whole
                // region and it early-returned without copying anything)
                // — back_tex pixels were never shifted, so every row in the
                // scroll region, not just the accumulated-shift gap, still
                // shows stale pre-scroll content. Redraw the whole region.
                if (!render_pipeline_helpers.mergeSortedRowsWithRange(
                    alloc,
                    rows_to_draw,
                    row_merge_scratch,
                    region_top_row,
                    @min(region_bot_row, effective_rows),
                )) return .{ .scroll_rect = filled, .rows_complete = false };
            } else if (vb_shift_rows > 0) {
                // Scroll up (j-key): gap rows at bottom of scroll region.
                // Gap rows form a contiguous range; merge them into the sorted
                // rows_to_draw list in one pass to avoid repeated O(n) scans
                // from per-row sorted inserts.
                const gap_start: u32 = region_bot_row - abs_shift;
                const gap_end: u32 = @min(region_bot_row, effective_rows);
                if (!render_pipeline_helpers.mergeSortedRowsWithRange(
                    alloc,
                    rows_to_draw,
                    row_merge_scratch,
                    gap_start,
                    gap_end,
                )) return .{ .scroll_rect = filled, .rows_complete = false };
            } else {
                // Scroll down (k-key): gap rows at top of scroll region.
                const gap_end: u32 = @min(region_top_row + abs_shift, effective_rows);
                if (!render_pipeline_helpers.mergeSortedRowsWithRange(
                    alloc,
                    rows_to_draw,
                    row_merge_scratch,
                    region_top_row,
                    gap_end,
                )) return .{ .scroll_rect = filled, .rows_complete = false };
            }
        }
    }

    if (applog.isEnabled()) {
        applog.appLog(
            "[perf] applyScrollShift dy={d} vb_shift={d} rect=({d},{d},{d},{d})\n",
            .{ scroll_dy_px, vb_shift_rows, filled.left, filled.top, filled.right, filled.bottom },
        );
    }

    return .{ .scroll_rect = filled };
}

/// Draw rows from slot-based row_map with separate RowVB GPU buffers.
/// This is the TBS row-mode draw path.
/// A root row's surface-local band [top, bottom). The last row of a root grid
/// in its own font reaches `extent_h_px` (0 = none): the core draws the
/// bottom margin, in Normal bg or skipped as the default bg is, with it.
pub fn rootRowBandPx(row: u32, row_count: usize, row_h_px: i32, extent_h_px: u32) [2]i32 {
    const top = @as(i32, @intCast(row)) * row_h_px;
    var bottom = top + row_h_px;
    if (extent_h_px > 0 and @as(usize, row) + 1 == row_count) bottom = @max(bottom, @as(i32, @intCast(extent_h_px)));
    return .{ top, bottom };
}

/// One piece of grid 1 under split islands, as drawSurfaceRowsVBFromSlots
/// draws its rows: moved by (dx, dy) surface px, its scissor's left and
/// right edges `left`/`right` in client px (the piece's cells).
pub const RootPiece = struct {
    dx: i32,
    dy: i32,
    left: i32,
    right: i32,

    /// Piece `p` of a surface whose content starts at `x_offset`.
    pub fn of(p: split_plan.Piece, x_offset: i32) RootPiece {
        return .{ .dx = p.dx, .dy = p.dy, .left = x_offset + p.cells.x, .right = x_offset + p.cells.right() };
    }
};

pub fn drawSurfaceRowsVBFromSlots(
    g: *d3d11.Renderer,
    budget: *RowVBPhysicalBudget,
    surface_retained_bytes: *usize,
    row_map: []const RowMapping,
    pool: *const SlotPool,
    row_vbs: []RowVB,
    rows_to_draw: ?[]const u32,
    ctx_ptr: ?*c.ID3D11DeviceContext,
    rs_set_sc_fn: ?RSSetScissorRectsFn,
    rs_set_vp_fn: ?RSSetViewportsFn,
    base_vp: BaseViewport,
    x_offset: i32,
    y_offset: i32,
    content_right: i32,
    row_h_px: i32,
    /// Where this layer's top-left sits inside the viewport. Zero for a
    /// surface's root layer; an anchored float carries its own offset.
    layer_origin_x_px: f32,
    layer_origin_y_px: f32,
    /// See RowModeDrawParams.root_rows_may_be_empty.
    root_rows_may_be_empty: bool,
    /// See RowModeDrawParams.root_extent_h_px.
    root_extent_h_px: u32,
    /// See RowModeDrawParams.damage_bands.
    damage_bands: []const core.damage_bands.Band,
    root_origin_y_px: i32,
    /// Set for rows of an eased scroll region: the caller set the region's
    /// scissor and cleared it once, so each row is drawn at this offset with
    /// neither, its pixels straddling row boundaries.
    ease_offset_px: ?f32,
    log_enabled: bool,
    metrics: *SurfaceRowDrawMetrics,
    /// Split islands: these rows drawn as one piece of grid 1, moved to
    /// where the map shows them and cut to its cells. Null on the lattice.
    piece: ?RootPiece,
) !void {
    // A piece is drawn only under its own scissor: unclipped, its rows'
    // full-width backgrounds would cover the cards and the gaps.
    std.debug.assert(piece == null or (rs_set_sc_fn != null and ease_offset_px == null));
    const row_count: usize = if (rows_to_draw) |rows| rows.len else row_map.len;
    const shift_x: f32 = if (piece) |p| @floatFromInt(p.dx) else 0;
    const shift_y: i32 = if (piece) |p| p.dy else 0;
    const sc_left: i32 = if (piece) |p| p.left else x_offset;
    const sc_right: i32 = if (piece) |p| p.right else content_right;
    // The bands are where rows are shown: a piece's rows by its place.
    const band_origin_y_px = root_origin_y_px + shift_y;
    var vp_dirty = false;
    var i: usize = 0;
    while (i < row_count) : (i += 1) {
        const row: u32 = if (rows_to_draw) |rows| rows[i] else @intCast(i);
        if (row >= row_map.len or row >= row_vbs.len) {
            metrics.skipped_empty += 1;
            metrics.failed_rows += 1;
            continue;
        }

        const mapping = row_map[@intCast(row)];
        if (mapping.slot == SLOT_NONE) {
            forgetRowVBContent(&row_vbs[@intCast(row)]);
            if (root_rows_may_be_empty) {
                // Nothing was owed for this row: its content lives in a
                // layer drawn on top. Counting it as failed or skipped would
                // refuse the present and loop the paint forever.
                metrics.empty_rows += 1;
                continue;
            }
            metrics.skipped_empty += 1;
            metrics.failed_rows += 1;
            if (metrics.first_empty_row == null) {
                metrics.first_empty_row = row;
            }
            continue;
        }

        const slot = pool.slotPtrConst(mapping.slot);
        const src = slot.verts.items;
        if (src.len == 0) forgetRowVBContent(&row_vbs[@intCast(row)]);
        if (src.len == 0 and ease_offset_px != null) {
            // The region's clear already left this row empty.
            metrics.drawn_rows += 1;
            continue;
        }
        if (src.len == 0) {
            // Core sends vert_count==0 as "clear row" (flush.zig:2904).
            // Overwrite the band with the background so stale pixels go and
            // the row's alpha is reset rather than compounded.
            if (ctx_ptr != null and rs_set_sc_fn != null and row_h_px > 0) {
                const band = rootRowBandPx(row, row_map.len, row_h_px, root_extent_h_px);
                const clear_top = y_offset + band[0] + shift_y;
                const clear_bot = y_offset + band[1] + shift_y;
                var sc: c.D3D11_RECT = .{ .left = sc_left, .top = clear_top, .right = sc_right, .bottom = clear_bot };
                if (!clipRootRowToBand(&sc, damage_bands, y_offset, band_origin_y_px, row, row_h_px)) {
                    metrics.drawn_rows += 1;
                    continue;
                }
                rs_set_sc_fn.?(ctx_ptr, 1, &sc);
                if (vp_dirty) {
                    if (rs_set_vp_fn) |vp_fn| {
                        var vp: c.D3D11_VIEWPORT = .{ .TopLeftX = base_vp.x, .TopLeftY = base_vp.y, .Width = base_vp.w, .Height = base_vp.h, .MinDepth = 0, .MaxDepth = 1 };
                        vp_fn(ctx_ptr, 1, &vp);
                        vp_dirty = false;
                    }
                }
                g.drawClearRowOverwrite() catch {
                    metrics.skipped_empty += 1;
                    metrics.failed_rows += 1;
                    continue;
                };
                metrics.drawn_rows += 1;
            } else if (root_rows_may_be_empty) {
                // The seed path draws under a full-area scissor, so a per-row
                // clear is unavailable here; nothing was owed for this row
                // anyway, its content lives in a layer. Counting it as failed
                // refused every present and re-requested the seed forever.
                metrics.empty_rows += 1;
            } else {
                metrics.skipped_empty += 1;
                metrics.failed_rows += 1;
                if (metrics.first_empty_row == null) metrics.first_empty_row = row;
            }
            continue;
        }

        const vb = &row_vbs[@intCast(row)];
        if (vb.uploaded_slot != mapping.slot or vb.uploaded_ver != slot.ver or vb.vb == null or vb.vb_bytes < src.len * @sizeOf(Vertex)) {
            const need_bytes = src.len * @sizeOf(Vertex);
            const t_upload_start = if (log_enabled) core.clock.nowNs() else 0;
            _ = ensureRowVBReadyFromSlot(
                g,
                budget,
                surface_retained_bytes,
                vb,
                mapping,
                pool,
            ) catch |err| {
                if (err == error.RowVBPhysicalBudgetExceeded) return err;
                metrics.skipped_empty += 1;
                metrics.failed_rows += 1;
                continue;
            };
            if (log_enabled) {
                metrics.vb_upload_ns += core.clock.nowNs() - t_upload_start;
            }
            metrics.vb_upload_rows += 1;
            metrics.vb_upload_rows_bytes += @as(u64, @intCast(need_bytes));
        }

        const row_shift = render_pipeline_helpers.rootRowShift(slotRowShiftPx(slot, row, row_h_px), ease_offset_px != null);
        if (ctx_ptr != null and rs_set_sc_fn != null and row_h_px > 0) {
            const band = rootRowBandPx(row, row_map.len, row_h_px, root_extent_h_px);
            const top = y_offset + band[0] + shift_y;
            const bottom = y_offset + band[1] + shift_y;
            var sc: c.D3D11_RECT = .{
                .left = sc_left,
                .top = top,
                .right = sc_right,
                .bottom = bottom,
            };
            if (ease_offset_px == null) {
                if (!clipRootRowToBand(&sc, damage_bands, y_offset, band_origin_y_px, row, row_h_px)) {
                    metrics.drawn_rows += 1;
                    continue;
                }
                rs_set_sc_fn.?(ctx_ptr, 1, &sc);
            }

            if (rs_set_vp_fn) |vp_fn| {
                if (row_shift.viewport_dy_px != 0) {
                    var vp: c.D3D11_VIEWPORT = .{
                        .TopLeftX = base_vp.x,
                        .TopLeftY = base_vp.y + row_shift.viewport_dy_px,
                        .Width = base_vp.w,
                        .Height = base_vp.h,
                        .MinDepth = 0,
                        .MaxDepth = 1,
                    };
                    vp_fn(ctx_ptr, 1, &vp);
                    vp_dirty = true;
                } else if (vp_dirty) {
                    var vp: c.D3D11_VIEWPORT = .{
                        .TopLeftX = base_vp.x,
                        .TopLeftY = base_vp.y,
                        .Width = base_vp.w,
                        .Height = base_vp.h,
                        .MinDepth = 0,
                        .MaxDepth = 1,
                    };
                    vp_fn(ctx_ptr, 1, &vp);
                    vp_dirty = false;
                }
            }
        }

        const row_vb = vb.vb orelse {
            metrics.skipped_empty += 1;
            metrics.failed_rows += 1;
            continue;
        };
        const t_draw_start = if (log_enabled) core.clock.nowNs() else 0;
        // A translucent surface must not blend this row over its own previous
        // pixels: reset the band first so alpha does not compound across
        // redraws. With blur on, the core skips the root grid's default-bg
        // run entirely (flush.zig, skip_default_bg), so an opaque surface
        // needs the same overwrite or nothing repaints a vacated column.
        // (Only when a scissor limits the band to this row; the seed path
        // draws every row under a full-area scissor and a whole-surface
        // overwrite there would erase rows already drawn.)
        if ((g.opacity < 1.0 or g.blur_enabled) and rs_set_sc_fn != null and ease_offset_px == null) {
            g.drawClearRowOverwrite() catch {
                metrics.skipped_empty += 1;
                metrics.failed_rows += 1;
                continue;
            };
        }
        // Core row vertices are grid-local pixels against this viewport,
        // offset by where the layer sits inside it.
        g.setLayerTransformScrolled(layer_origin_x_px + shift_x, layer_origin_y_px + @as(f32, @floatFromInt(shift_y)) + row_shift.transform_dy_px, base_vp.w, base_vp.h, ease_offset_px orelse 0) catch {
            metrics.skipped_empty += 1;
            metrics.failed_rows += 1;
            continue;
        };
        g.drawVB(row_vb, src.len) catch {
            metrics.skipped_empty += 1;
            metrics.failed_rows += 1;
            continue;
        };
        if (log_enabled) {
            metrics.draw_vb_ns += core.clock.nowNs() - t_draw_start;
        }
        metrics.drawn_rows += 1;
    }

    // Restore base viewport if modified.
    if (vp_dirty) {
        if (rs_set_vp_fn) |vp_fn| {
            var vp: c.D3D11_VIEWPORT = .{
                .TopLeftX = base_vp.x,
                .TopLeftY = base_vp.y,
                .Width = base_vp.w,
                .Height = base_vp.h,
                .MinDepth = 0,
                .MaxDepth = 1,
            };
            vp_fn(ctx_ptr, 1, &vp);
        }
    }
}

/// Narrow a root row's scissor to the damage band the row belongs to, so a
/// row a band reaches only through its extra row clears nothing outside the
/// band (zonvie_core_damage_bands). A row no band names keeps its scissor.
/// False when nothing of the row is left to draw.
fn clipRootRowToBand(
    sc: *c.D3D11_RECT,
    bands: []const core.damage_bands.Band,
    y_offset: i32,
    origin_y_px: i32,
    row: u32,
    row_h_px: i32,
) bool {
    const band = core.damage_bands.bandForLayerRow(bands, origin_y_px, row, row_h_px) orelse return true;
    sc.top = @max(sc.top, y_offset + band.top_px);
    sc.bottom = @min(sc.bottom, y_offset + band.bottom_px);
    return sc.bottom > sc.top;
}

/// Shared row-mode rendering with TBS (slot-based COW + separate RowVB array).
/// Does NOT hold app_mu during VB upload (lock-free via TBS refcount).
pub fn drawRowModeSetupAndRowsFromSlots(
    g: *d3d11.Renderer,
    budget: *RowVBPhysicalBudget,
    surface_retained_bytes: *usize,
    row_map: []const RowMapping,
    pool: *const SlotPool,
    row_vbs: []RowVB,
    rows_to_draw: []const u32,
    params: RowModeDrawParams,
) !RowModeDrawResult {
    const log_enabled = applog.isEnabled();

    // 1. drawEx: bind RTV, clear if needed, set viewport to content_height.
    try g.drawEx(
        &[_]Vertex{},
        &[_]Vertex{},
        null,
        .{
            .preserve_on_null_dirty = params.preserve_back,
            .content_height = params.content_height,
            .content_width = params.content_width,
            .content_y_offset = params.content_y_offset,
            .content_x_offset = params.content_x_offset,
            .sidebar_right_width = params.sidebar_right_width,
            .sidebar_x_px = params.sidebar_x_px,
            .tabbar_bg_color = params.tabbar_bg_color,
            .island = params.island,
            .split = if (params.split) |s| s.cards else null,
        },
    );

    // 2. Get D3D context and function pointers.
    var result = RowModeDrawResult{};
    var rs_set_vp_fn: ?RSSetViewportsFn = null;
    if (g.ctx) |ctx_val| {
        result.ctx_ptr = ctx_val;
        result.rs_set_sc_fn = ctx_val.*.lpVtbl.*.RSSetScissorRects;
        rs_set_vp_fn = ctx_val.*.lpVtbl.*.RSSetViewports;
    }

    const vp_x_offset = params.content_x_offset orelse 0;
    const vp_y_offset = params.content_y_offset orelse 0;
    const vp_width = rowModeViewportWidth(g, params);
    const base_vp = BaseViewport{
        .x = @floatFromInt(vp_x_offset),
        .y = @floatFromInt(vp_y_offset),
        .w = @floatFromInt(vp_width),
        .h = @floatFromInt(params.content_height),
    };

    // 3. Draw row VBs (no app_mu needed — TBS refcount protects data).
    // Split islands: grid 1 in pieces, each under its own scissor.
    if (params.split) |split| {
        // What translucent layers blend onto outside the window grids, put
        // back before the pieces and strips that are drawn over it. Empty on
        // every frame without such a layer: no draw, no state change.
        if (params.split_restore.len != 0) {
            std.debug.assert(params.preserve_back);
            try g.restoreSplitBase(split.cards, params.split_restore);
            g.setContentViewport(vp_x_offset, vp_y_offset, vp_width, params.content_height);
        }
        try drawSplitRootRows(g, budget, surface_retained_bytes, row_map, pool, row_vbs, rows_to_draw, &result, rs_set_vp_fn, base_vp, params, split, log_enabled);
        return result;
    }
    if (!params.use_row_scissor) {
        if (log_enabled) applog.appLog("[row-mode] full scissor (no per-row)\n", .{});
        if (result.rs_set_sc_fn) |f| {
            var sc_full: c.D3D11_RECT = .{
                .left = params.x_offset,
                .top = params.y_offset,
                .right = params.content_right,
                .bottom = @intCast(g.height),
            };
            f(result.ctx_ptr, 1, &sc_full);
        }
    }

    // An eased root draws its scroll region apart: one scissor and one clear
    // for the whole region, every row and retained row at the offset.
    const eased_region: ?[2]u32 = blk: {
        const ease = params.root_ease orelse break :blk null;
        if (!params.use_row_scissor or result.rs_set_sc_fn == null) break :blk null;
        const r = ease.region(row_map.len);
        break :blk if (r[1] > r[0]) r else null;
    };
    // A sideways-eased root draws its text area's rows apart as well: in
    // the ease's passes, each under its own scissor.
    const h_rows: ?[2]u32 = blk: {
        const hease = params.root_hease orelse break :blk null;
        if (eased_region != null or !params.use_row_scissor or result.rs_set_sc_fn == null) break :blk null;
        const r = hease.regionRows(@min(row_map.len, row_vbs.len));
        break :blk if (r[1] > r[0]) r else null;
    };
    const split: [2]usize = if (eased_region orelse h_rows) |r| .{
        std.sort.lowerBound(u32, rows_to_draw, r[0], orderU32),
        std.sort.lowerBound(u32, rows_to_draw, r[1], orderU32),
    } else .{ rows_to_draw.len, rows_to_draw.len };
    const parts = [3][]const u32{ rows_to_draw[0..split[0]], rows_to_draw[split[0]..split[1]], rows_to_draw[split[1]..] };

    for (parts, 0..) |part, pi| {
        if (pi == 1) if (h_rows) |r| {
            const eased = drawHEasedRegion(g, .{
                .hease = params.root_hease.?,
                .rows = row_map,
                .row_vbs = row_vbs,
                .pool = pool,
                .upload = .{ .budget = budget, .retained_bytes = surface_retained_bytes },
                .origin_x = params.layer_origin_x_px,
                .origin_y = params.layer_origin_y_px,
                .vp_w = base_vp.w,
                .vp_h = base_vp.h,
                .row_h_px = params.row_h_px,
                .rect = rootRowsRect(params, r),
                .grid_left_px = params.x_offset + @as(i32, @intFromFloat(params.layer_origin_x_px)),
                .clear = true,
                .ctx = result.ctx_ptr,
                .sc_fn = result.rs_set_sc_fn.?,
            }, r[0], r[1]);
            if (eased.budget_exceeded) return error.RowVBPhysicalBudgetExceeded;
            result.metrics.failed_rows += eased.failed;
            result.metrics.drawn_rows += r[1] - r[0];
            continue;
        };
        const eased = pi == 1 and eased_region != null;
        if (eased) {
            const r = eased_region.?;
            var sc: c.D3D11_RECT = .{
                .left = params.x_offset,
                .top = params.y_offset + @as(i32, @intCast(r[0])) * params.row_h_px,
                .right = params.content_right,
                .bottom = params.y_offset + @as(i32, @intCast(r[1])) * params.row_h_px,
            };
            result.rs_set_sc_fn.?(result.ctx_ptr, 1, &sc);
            g.drawClearRowOverwrite() catch {
                result.metrics.failed_rows += 1;
                return result;
            };
        }
        if (part.len == 0 and !eased) continue;
        try drawSurfaceRowsVBFromSlots(
            g,
            budget,
            surface_retained_bytes,
            row_map,
            pool,
            row_vbs,
            part,
            if (params.use_row_scissor) result.ctx_ptr else null,
            if (params.use_row_scissor) result.rs_set_sc_fn else null,
            if (params.use_row_scissor) rs_set_vp_fn else null,
            base_vp,
            params.x_offset,
            params.y_offset,
            params.content_right,
            params.row_h_px,
            params.layer_origin_x_px,
            params.layer_origin_y_px,
            params.root_rows_may_be_empty,
            params.root_extent_h_px,
            params.damage_bands,
            params.root_origin_y_px,
            if (eased) params.root_ease.?.offset_px else null,
            log_enabled,
            &result.metrics,
            null,
        );
        if (eased) result.metrics.failed_rows += params.root_ease.?.drawRetained(
            g,
            params.layer_origin_x_px,
            params.layer_origin_y_px,
            base_vp.w,
            base_vp.h,
            params.row_h_px,
        );
    }

    return result;
}

/// Root rows [`rows[0]`, `rows[1]`) across the content's columns, in back
/// buffer px: the rectangle an eased region of the root is drawn under.
fn rootRowsRect(p: RowModeDrawParams, rows: [2]u32) c.D3D11_RECT {
    return .{
        .left = p.x_offset,
        .top = p.y_offset + @as(i32, @intCast(rows[0])) * p.row_h_px,
        .right = p.content_right,
        .bottom = p.y_offset + @as(i32, @intCast(rows[1])) * p.row_h_px,
    };
}

/// Grid 1's rows under split islands: each piece's rows of `rows_to_draw`
/// moved to where the map shows them and cut to its cells (RootPiece), then
/// the run-on strips the frame's bands reach. Rows in no piece (the
/// separators, which are the gaps, and the rows under the windows) are not
/// drawn. Grid 1 never eases under the windows that cover it, so there is no
/// eased region here. No allocation.
fn drawSplitRootRows(
    g: *d3d11.Renderer,
    budget: *RowVBPhysicalBudget,
    surface_retained_bytes: *usize,
    row_map: []const RowMapping,
    pool: *const SlotPool,
    row_vbs: []RowVB,
    rows_to_draw: []const u32,
    result: *RowModeDrawResult,
    rs_set_vp_fn: ?RSSetViewportsFn,
    base_vp: BaseViewport,
    params: RowModeDrawParams,
    split: SplitDraw,
    log_enabled: bool,
) !void {
    const set_sc = result.rs_set_sc_fn orelse return;
    for (split.prepared.pieceSlice()) |p| {
        const lo = std.sort.lowerBound(u32, rows_to_draw, p.row, orderU32);
        const hi = std.sort.lowerBound(u32, rows_to_draw, p.row + p.rows, orderU32);
        if (lo == hi) continue;
        try drawSurfaceRowsVBFromSlots(
            g,
            budget,
            surface_retained_bytes,
            row_map,
            pool,
            row_vbs,
            rows_to_draw[lo..hi],
            result.ctx_ptr,
            set_sc,
            rs_set_vp_fn,
            base_vp,
            params.x_offset,
            params.y_offset,
            params.content_right,
            params.row_h_px,
            params.layer_origin_x_px,
            params.layer_origin_y_px,
            params.root_rows_may_be_empty,
            0,
            params.damage_bands,
            params.root_origin_y_px,
            null,
            log_enabled,
            &result.metrics,
            RootPiece.of(p, params.x_offset),
        );
    }

    // The strips run a row's edge backgrounds on past its piece; drawn with
    // it, so wherever a band redraws the row (all of them on a frame that
    // redraws everything, which has no bands to clip to).
    for (split.prepared.stripSlice()) |s| {
        var sc: c.D3D11_RECT = .{
            .left = params.x_offset + s.rect.x,
            .top = params.y_offset + s.rect.y,
            .right = params.x_offset + s.rect.right(),
            .bottom = params.y_offset + s.rect.bottom(),
        };
        if (params.damage_bands.len != 0) {
            const band = for (params.damage_bands) |b| {
                if (s.rect.y < b.bottom_px and s.rect.bottom() > b.top_px) break b;
            } else continue;
            sc.top = @max(sc.top, params.y_offset + band.top_px);
            sc.bottom = @min(sc.bottom, params.y_offset + band.bottom_px);
        } else if (params.preserve_back) continue;
        if (sc.right <= sc.left or sc.bottom <= sc.top) continue;
        set_sc(result.ctx_ptr, 1, &sc);
        g.drawStripRect(
            @floatFromInt(s.rect.x),
            @floatFromInt(s.rect.y),
            @floatFromInt(s.rect.right()),
            @floatFromInt(s.rect.bottom()),
            base_vp.w,
            base_vp.h,
            s.color,
        ) catch {
            result.metrics.failed_rows += 1;
        };
    }
}

fn orderU32(key: u32, item: u32) std.math.Order {
    return std.math.order(key, item);
}

/// Detach one device-bound row buffer held by a grid drawn as a layer. These
/// live outside every SurfaceState because the grid can be drawn by whichever
/// surface places it, so device-loss recovery has to walk them separately or
/// the next paint maps a buffer created on the dead device.
/// Device-loss recovery: release row-slot GPU buffers and reset their upload
/// bookkeeping (slot mappings stay valid — they index the CPU-side pool).
pub fn releaseRowVBs(
    row_vbs: []RowVB,
    budget: *RowVBPhysicalBudget,
    surface_retained_bytes: *usize,
) void {
    for (row_vbs) |*rvb| {
        if (rvb.vb) |vb| {
            const bytes = rvb.vb_bytes;
            _ = vb.lpVtbl.*.Release.?(vb);
            budget.release(surface_retained_bytes, bytes);
        }
        rvb.* = .{};
    }
}

/// Match the UI-thread-owned GPU row-buffer list to the committed row count.
/// Shrinking releases the unreachable tail immediately but retains the CPU
/// pointer-array capacity, so a later resize back to the previous high-water
/// mark does not allocate metadata in WM_PAINT. D3D11 defers destruction while
/// an already-submitted command still references a released resource.
pub fn resizeRowVBsForPaint(
    alloc: std.mem.Allocator,
    row_vbs: *std.ArrayListUnmanaged(RowVB),
    budget: *RowVBPhysicalBudget,
    surface_retained_bytes: *usize,
    need_len: usize,
) bool {
    if (row_vbs.items.len > need_len) {
        releaseRowVBs(
            row_vbs.items[need_len..],
            budget,
            surface_retained_bytes,
        );
        row_vbs.items.len = need_len;
        return true;
    }
    if (row_vbs.items.len == need_len) return true;

    const old_len = row_vbs.items.len;
    row_vbs.resize(alloc, need_len) catch return false;
    for (row_vbs.items[old_len..]) |*rvb| rvb.* = .{};
    return true;
}

pub const DetachedRowVB = struct {
    buffer: *c.ID3D11Buffer,
    bytes: usize,
};

pub fn detachOneRowVB(row_vbs: []RowVB) ?DetachedRowVB {
    for (row_vbs) |*rvb| {
        if (rvb.vb) |vb| {
            const bytes = rvb.vb_bytes;
            rvb.* = .{};
            return .{ .buffer = vb, .bytes = bytes };
        }
    }
    return null;
}

pub const AtlasFlushResult = struct {
    cursor: u64,
    success: bool,
};

pub fn flushAtlasUploads(
    atlas: *dwrite_d2d.Renderer,
    gpu: *d3d11.Renderer,
    upload_cursor: u64,
    need_full_upload: bool,
) AtlasFlushResult {
    if (need_full_upload) {
        const full = atlas.uploadFullAtlasToD3D(gpu);
        return .{ .cursor = full.cursor, .success = full.success };
    }
    const pending = atlas.flushPendingAtlasUploadsSinceToD3D(gpu, upload_cursor);
    return .{ .cursor = pending.cursor, .success = pending.success };
}

/// The core's glow settings, read once per paint before the atlas reader
/// transaction: core calls stay outside it so atlas-reset admission never
/// waits on grid_mu from the paint path.
pub const GlowPaintSettings = struct { enabled: bool, intensity: f32, radius_scale: f32 };

pub fn glowPaintSettings(app: *App) GlowPaintSettings {
    const cp = app.corep orelse return .{ .enabled = false, .intensity = 0.8, .radius_scale = 1.0 };
    return .{
        .enabled = core.zonvie_core_get_glow_enabled(cp),
        .intensity = core.zonvie_core_get_glow_intensity(cp),
        .radius_scale = core.zonvie_core_get_glow_radius_scale(cp),
    };
}

/// The atlas generation a paint uploads against, read under the atlas's own
/// mutex (ensureGlyph bumps it from the core thread). `consume_reset` also
/// takes the pending-reset request, which only the main paint acts on (the
/// re-seed it drives is the main surface's).
pub fn atlasPaintGeneration(atlas: *dwrite_d2d.Renderer, consume_reset: bool) struct { generation: u64, reset: bool } {
    atlas.mu.lockUncancelable(core.clock.io());
    defer atlas.mu.unlock(core.clock.io());
    const reset = consume_reset and atlas.atlas_reset_pending;
    if (reset) atlas.atlas_reset_pending = false;
    return .{ .generation = atlas.atlas_reset_generation, .reset = reset };
}

pub const SharedAtlasSync = struct {
    ok: bool,
    /// New pixels reached the texture since this window's last paint.
    uploaded: bool,
};

/// Reposition the ext-float and mini windows after a window they may anchor
/// to moved or resized: with msg_pos `window` or `grid` that is the cursor's
/// window, main or external. A coalescing timer on the main window, so a drag
/// does not flood the queue (SetTimer resets a pending one of the same id).
pub fn scheduleFloatReposition(app: *App) void {
    if (app.hwnd) |main_hwnd| _ = c.SetTimer(main_hwnd, TIMER_REPOSITION_FLOATS, 15, null);
}

/// The work area of the monitor `hwnd` is on (the primary one's full screen
/// when there is none), so a box anchored to the display neither sits under
/// the taskbar nor lands on another monitor.
pub fn monitorWorkArea(hwnd: ?c.HWND) c.RECT {
    if (hwnd) |h| {
        var mi: c.MONITORINFO = undefined;
        mi.cbSize = @sizeOf(c.MONITORINFO);
        const monitor = c.MonitorFromWindow(h, c.MONITOR_DEFAULTTONEAREST);
        if (monitor != null and c.GetMonitorInfoW(monitor, &mi) != 0) return mi.rcWork;
    }
    return .{ .left = 0, .top = 0, .right = c.GetSystemMetrics(c.SM_CXSCREEN), .bottom = c.GetSystemMetrics(c.SM_CYSCREEN) };
}

/// Resize `g`'s swapchain to its window's client area before a paint draws.
/// Recreating it later -- inside drawEx or the present -- drops what was
/// already drawn into the old back texture while the present still treats the
/// new one as valid. True when it resized: every row must be redrawn. May pump
/// messages (DXGI). UI thread, caller holds g's context lock.
pub fn resizeSurfaceIfNeeded(g: *d3d11.Renderer, force: bool) !bool {
    if (!force) {
        var rc: c.RECT = undefined;
        _ = c.GetClientRect(g.hwnd, &rc);
        const cw: u32 = @intCast(@max(1, rc.right - rc.left));
        const ch: u32 = @intCast(@max(1, rc.bottom - rc.top));
        if (cw == g.width and ch == g.height) return false;
    }
    try g.resize();
    return true;
}

/// Bring the one atlas texture every window samples up to date and bind it to
/// `g`: resized to the atlas, then the uploads it is owed. It is the main
/// renderer's; an external renderer borrows it. Each window used to hold and
/// upload its own copy of the same pixels. `seen_seq` is the calling window's
/// record of the uploads it has seen, so it can tell a paint that drew no
/// root row that glyphs arrived (atlasUploadOwesFullPaint) whichever window
/// uploaded them. A failure owes a full upload and leaves `g` unbound; the
/// caller must not draw. UI thread, caller holds g's context lock.
pub fn syncSharedAtlas(
    app: *App,
    atlas: *dwrite_d2d.Renderer,
    g: *d3d11.Renderer,
    generation: u64,
    seen_seq: *u64,
) SharedAtlasSync {
    const failed: SharedAtlasSync = .{ .ok = false, .uploaded = false };
    const owner: *d3d11.Renderer = if (app.renderer) |*r| r else return failed;
    var w: u32 = 0;
    var h: u32 = 0;
    {
        atlas.mu.lockUncancelable(core.clock.io());
        defer atlas.mu.unlock(core.clock.io());
        w = atlas.atlas_w;
        h = atlas.atlas_h;
    }
    owner.recreateAtlasTextureIfNeeded(w, h) catch {
        app.atlas_upload.forceFull();
        return failed;
    };
    if (g != owner and !g.borrowAtlas(owner)) return failed;
    const need_full = app.atlas_upload.needsFull(generation);
    const upload = flushAtlasUploads(atlas, g, app.atlas_upload_cursor, need_full);
    if (!upload.success) {
        // A failed incremental upload is promoted to a full one: the cursor
        // it would retry can lie below what the atlas still queues.
        app.atlas_upload.forceFull();
        return failed;
    }
    if (need_full or upload.cursor != app.atlas_upload_cursor) app.atlas_upload_seq +%= 1;
    app.atlas_upload_cursor = upload.cursor;
    atlas.releaseConsumedUploads(upload.cursor);
    if (need_full) app.atlas_upload.fullUploaded(generation);
    const uploaded = seen_seq.* != app.atlas_upload_seq;
    seen_seq.* = app.atlas_upload_seq;
    return .{ .ok = true, .uploaded = uploaded };
}

/// Snap client height to cell grid boundaries (at least 1 row).
/// Used by both main window and external window to compute D3D11 viewport
/// content_height that matches core's NDC vertex generation.
pub fn snappedContentHeight(client_h: u32, cell_total_h_px: u32, y_offset: u32) u32 {
    const safe_cell_h: u32 = @max(1, cell_total_h_px);
    const drawable_h: u32 = if (client_h > y_offset) client_h - y_offset else 0;
    const snapped: u32 = (drawable_h / safe_cell_h) * safe_cell_h;
    return @max(snapped, safe_cell_h);
}

/// Split islands as a row frame draws them. Only the main surface has them.
/// Invariant: `prepared` was made from the cards in `cards` and the pinned
/// grid 1 rows of this frame.
pub const SplitDraw = struct {
    cards: d3d11.Renderer.SplitCards,
    /// The pieces of grid 1, the run-on strips and grid 1's bottom
    /// (split_plan.prepareFrom), surface px.
    prepared: *const split_plan.Prepared,
    /// The segments the pieces came from (split_plan.State.segments), for
    /// carrying grid 1's damage through the map (planLayerFrame).
    segments: []const split_plan.Segment,

    /// The shift that draws row `row` of grid 1 where the map shows it, or
    /// null when no piece holds it (a separator, a row under a window).
    pub fn pieceOf(self: SplitDraw, row: u32) ?split_plan.Piece {
        for (self.prepared.pieceSlice()) |p| {
            if (row >= p.row and row < p.row + p.rows) return p;
        }
        return null;
    }
};

/// Grid 1's committed rows as split_plan.prepareFrom reads them: a row's
/// slot vertices, empty for a row with no slot, null past the grid.
pub const RootRowVerts = struct {
    row_map: []const RowMapping,
    pool: *const SlotPool,

    pub fn rowVerts(self: RootRowVerts, row: u32) ?[]const Vertex {
        if (row >= self.row_map.len) return null;
        const m = self.row_map[row];
        if (m.slot == SLOT_NONE) return &.{};
        return self.pool.slotPtrConst(m.slot).verts.items;
    }
};

/// What a split islands frame owes to its own previous frame: the cards,
/// the grid 1 segments and where the surface sits in the client. Only a
/// cleared frame draws the ground, the gaps and the cards' padding, so a
/// frame whose key differs from the last presented one redraws everything.
/// A float that moved or closed is not in the key: every commit of a new
/// layer list already redraws the surface whole, in any mode
/// (TripleBufferedSurface.commitFlush sets pending_paint_full). Pure; no
/// allocation.
pub fn splitLayoutKey(cards: []const core.Card, segs: []const split_plan.Segment, origin_px: [2]i32, w_px: u32, h_px: u32) u64 {
    var h = std.hash.Wyhash.init(0);
    h.update(std.mem.sliceAsBytes(cards));
    h.update(std.mem.sliceAsBytes(segs));
    const frame = [_]i64{ origin_px[0], origin_px[1], w_px, h_px };
    h.update(std.mem.asBytes(&frame));
    return h.final();
}

/// Parameters for shared row-mode draw sequence (drawEx setup + drawSurfaceRowsVBFromSlots + bloom collect).
/// Used by both main window WM_PAINT and external window paint path.
pub const RowModeDrawParams = struct {
    content_height: u32,
    row_h_px: i32,
    /// The row height the core places a layer without its own font in: the
    /// global one, also on a root in its own font. 0 = `row_h_px`.
    layer_row_h_px: i32 = 0,
    x_offset: i32 = 0,
    y_offset: i32 = 0,
    content_right: i32,
    preserve_back: bool,
    use_row_scissor: bool = true,
    // DrawEx viewport options (null = use full renderer dimensions)
    content_width: ?u32 = null,
    /// Where the layer being drawn sits inside the viewport. Zero for a
    /// surface's root layer; an anchored float carries its own offset.
    layer_origin_x_px: f32 = 0,
    layer_origin_y_px: f32 = 0,
    /// The surface draws other grids as layers on top of this root grid, so
    /// a root row with no slot or no vertices is empty by design — the
    /// layers hold its content — and must not be counted as a failed or
    /// missing row by the present decision.
    root_rows_may_be_empty: bool = false,
    /// The root grid's font extent height when it has its own font, else 0:
    /// its last row reaches it (rootRowBandPx).
    root_extent_h_px: u32 = 0,
    /// The frame's damage bands when the surface draws layers
    /// (planLayerFrame), else empty. Each root row is clipped to its band
    /// (clipRootRowToBand); `root_origin_y_px` is the root layer's y.
    damage_bands: []const core.damage_bands.Band = &.{},
    root_origin_y_px: i32 = 0,
    content_y_offset: ?u32 = null,
    content_x_offset: ?u32 = null,
    sidebar_right_width: ?u32 = null,
    sidebar_x_px: ?i32 = null,
    tabbar_bg_color: ?[4]f32 = null,
    island: ?d3d11.Renderer.Island = null,
    /// Split islands: the cards drawEx draws on a cleared frame, and grid 1
    /// drawn in pieces (drawSplitRootRows) instead of on its lattice.
    split: ?SplitDraw = null,
    /// Split islands, a frame that keeps back_tex: client px rects put back
    /// to the ground and the cards before any row is drawn
    /// (planSplitBaseRestores), else empty.
    split_restore: []const c.RECT = &.{},
    /// The root grid's smooth scroll, when this frame draws it eased.
    root_ease: ?*const GridEase = null,
    /// The root grid's smooth sideways scroll, when this frame draws its
    /// text area in passes. Never set together with `root_ease`.
    root_hease: ?*const GridHEase = null,

    pub fn layerRowHeightPx(self: RowModeDrawParams) i32 {
        return if (self.layer_row_h_px > 0) self.layer_row_h_px else self.row_h_px;
    }

    /// Compute bloom viewport from these params.
    pub fn bloomViewport(self: RowModeDrawParams, renderer_width: u32) struct { x: u32, y: u32, w: u32, h: u32 } {
        const vp_x: u32 = if (self.content_x_offset) |off| off else 0;
        const vp_y: u32 = if (self.content_y_offset) |off| off else 0;
        const sidebar_r: u32 = self.sidebar_right_width orelse 0;
        const base_w: u32 = self.content_width orelse renderer_width;
        const vp_w: u32 = if (base_w > vp_x + sidebar_r) base_w - vp_x - sidebar_r else 1;
        return .{ .x = vp_x, .y = vp_y, .w = vp_w, .h = self.content_height };
    }
};

pub const RSSetScissorRectsFn = *const fn (?*c.ID3D11DeviceContext, c.UINT, [*c]const c.D3D11_RECT) callconv(.c) void;

pub const RowModeDrawResult = struct {
    ctx_ptr: ?*c.ID3D11DeviceContext = null,
    rs_set_sc_fn: ?RSSetScissorRectsFn = null,
    metrics: SurfaceRowDrawMetrics = .{},
};

pub const SurfaceRowDrawMetrics = struct {
    drawn_rows: u32 = 0,
    skipped_empty: u32 = 0,
    // Rows whose clear/upload/draw could not be submitted. Callers must not
    // consume the paint snapshot as a successful partial frame.
    failed_rows: u32 = 0,
    /// Root rows that are empty by design under a layered surface. Neither
    /// failed nor skipped: nothing was owed for them.
    empty_rows: u32 = 0,
    first_empty_row: ?u32 = null,
    vb_upload_rows: u32 = 0,
    vb_upload_rows_bytes: u64 = 0,
    vb_upload_ns: i128 = 0,
    draw_vb_ns: i128 = 0,
};

pub const RSSetViewportsFn = *const fn (?*c.ID3D11DeviceContext, c.UINT, [*c]const c.D3D11_VIEWPORT) callconv(.c) void;

/// Base viewport state for per-row viewport Y translation.
/// When origin_row != current draw row, the viewport TopLeftY is offset to
/// reuse the existing VB without re-uploading (same pattern as macOS shader translation).
pub const BaseViewport = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
};

/// Shared cursor overlay: upload cursor VB, draw cursor (blink on) or redraw row (blink off).
/// Used by both main window and external window paint paths after row VB drawing.
/// Updates last_painted_cursor_row for scroll ghost erasure tracking.
/// Width of the viewport the row-mode pass draws into. Core row and cursor
/// vertices are grid-local pixels against this width, so the cursor overlay
/// has to build its layer transform from the same number the row pass used.
pub fn rowModeViewportWidth(g: *d3d11.Renderer, params: RowModeDrawParams) u32 {
    return render_pipeline_helpers.contentViewportWidthPx(
        params.content_width orelse g.width,
        params.content_x_offset orelse 0,
        params.sidebar_right_width orelse 0,
    );
}

/// How far a row-shift hint moved this slot's vertices from where they were
/// built. The layer draw, the cursor overlay and the bloom extract apply the
/// same offset.
fn slotRowShiftPx(slot: *const RowSlot, row_index: usize, row_h_px: i32) f32 {
    return @floatFromInt(
        (@as(i32, @intCast(row_index)) - @as(i32, @intCast(slot.origin_row))) * row_h_px,
    );
}

/// What a paint needs to read its layers: the rows of the committed set it
/// pinned, the damage it took with it, and its own paint state.
pub const LayerFrameSource = struct {
    set: *const VertexSet,
    pool: *const SlotPool,
    damage: []const LayerDamage,
    paint: *SurfacePaintState,
    alloc: std.mem.Allocator,
    budget: *RowVBPhysicalBudget,

    fn rows(self: LayerFrameSource, layer: SurfaceLayer) []const RowMapping {
        const lr = self.set.layerRows(layer.grid_id) orelse return &.{};
        return lr.row_map.items[0..@min(lr.row_map.items.len, @as(usize, layer.rows))];
    }

    fn damageFor(self: LayerFrameSource, grid_id: i64) ?*const LayerDamage {
        for (self.damage) |*d| {
            if (d.grid_id == grid_id) return d;
        }
        return null;
    }
};

/// What one paint's layer plan needs that does not live on `App`.
pub const LayerFramePlanParams = struct {
    x_offset: i32,
    y_offset: i32,
    content_right: i32,
    content_height: i32,
    row_h_px: i32,
    cell_w_px: i32,
    /// False whenever the root redraws whole, its paint_full (an atlas reset
    /// invalidates the layers' glyph UVs too) included.
    preserve_back: bool,
    cursor_grid: i64,
    last_cursor_row: ?u32,
    /// Rows of the cursor's grid the overlay would otherwise erase: where the
    /// previous cursor was baked into back_tex, and where this one lands.
    cursor_erase_rows: [2]?u32 = .{ null, null },
    /// The root grid's rows this paint redraws. The plan adds the root rows
    /// its bands reach, so it is sorted and unique on return as on entry.
    rows_to_draw: *std.ArrayListUnmanaged(u32),
    scroll_rows_merge_scratch: *std.ArrayListUnmanaged(u32),
    /// The root grid's row count.
    root_rows: u32,
    /// The rectangle the root's GPU scroll copied, in back_tex pixels, or null
    /// when the root did not shift. Every pixel inside it moved, including the
    /// layers drawn there, while the root only redraws the band it vacated.
    root_scroll_rect: ?c.RECT = null,
    /// Smooth scrolling for this frame; null draws every layer at rest.
    ease: ?LayerEaseInput = null,
    /// Split islands: where grid 1's rows are shown (SplitDraw.segments).
    /// Its damage then lies at those places, and a band redraws the rows
    /// shown in it, not those its lattice would put there. Null without
    /// split islands; empty for a layout that shows no grid 1 row (windows
    /// without statuslines and no row under them), whose grid 1 rows then
    /// damage nothing and are drawn nowhere.
    root_segments: ?[]const split_plan.Segment = null,
    /// The pieces drawn from those segments (SplitDraw.prepared), whose
    /// columns bound grid 1's present damage. Empty otherwise.
    root_pieces: []const split_plan.Piece = &.{},
    log_enabled: bool,
};

/// What a frame's smooth scroll reads once for every layer.
pub const LayerEaseInput = struct {
    now_ns: i64,
    /// 'mousescroll' ver, read live: it caps every arrival.
    mousescroll_ver: i32,
    /// 'mousescroll' hor, likewise for a sideways scroll.
    mousescroll_hor: i32,
    /// config.scroll.animation: off, a scroll lands at once.
    animation: bool,
    large_jump: scroll_ease.LargeJumpBehavior,

    /// This frame's input. Lock-free: ver is an atomic the core's reporter
    /// keeps current.
    pub fn of(app: *App) LayerEaseInput {
        return .{
            .now_ns = @intCast(core.clock.nowNs()),
            .mousescroll_ver = @intCast(@min(core.zonvie_core_get_mousescroll_ver(app.corep), 32)),
            .mousescroll_hor = @intCast(@min(core.zonvie_core_get_mousescroll_hor(app.corep), 32)),
            .animation = app.config.scroll.animation,
            .large_jump = app.config.scroll.large_jump_behavior,
        };
    }
};

/// Half-open, clamped to the set's length, so a caller working in layout rows
/// never has to know the bitset's size.
fn markDrawRows(state: *LayerPaintState, row_start: usize, row_end: usize) void {
    const end = @min(row_end, state.draw_rows.bit_length);
    const start = @min(row_start, end);
    if (start == end) return;
    state.draw_rows.setRangeValue(.{ .start = start, .end = end }, true);
}

/// No copy ran, so the whole scroll region still holds pre-scroll pixels: the
/// core vacated only the band, leaving the rest to a shift that did not happen.
fn refuseLayerBlit(
    state: *LayerPaintState,
    grid_id: i64,
    scroll: LayerScroll,
    origin_y_px: i32,
    tex_h: i32,
    row_h_px: i32,
    reason: []const u8,
    log_enabled: bool,
) void {
    if (log_enabled) applog.appLog(
        "[layer_blit_refused] gridId={d} reason={s}\n",
        .{ grid_id, reason },
    );
    const rows = core.row_scroll.dirtyRowsWithoutBlit(
        scroll.row_start,
        scroll.row_end,
        origin_y_px,
        tex_h,
        row_h_px,
    ) orelse return;
    markDrawRows(state, rows[0], rows[1]);
}

/// Whether this frame redraws `row` of layer `grid_id`, after planLayerFrame.
pub fn layerRowDrawn(paint: *SurfacePaintState, grid_id: i64, row: u32) bool {
    const state = paint.layerState(grid_id) orelse return false;
    if (state.draw_all) return true;
    return row < state.draw_rows.bit_length and state.draw_rows.isSet(row);
}

/// How far below its placed y_px this frame draws `layer`, in whole pixels.
/// A buffer-tracking float (follows_scroll) not easing in its own right
/// moves bodily with the smooth scroll of the window it is anchored to: Neovim
/// re-places it with the scroll that seeded the ease, so its layout is already
/// where the text lands. A float anchored to a float does not follow, as on
/// Linux (layer_geom.scrollAnchor). Every ease of `layers` must already be
/// planned this frame.
pub fn followScrollDyPx(paint: *SurfacePaintState, layer: SurfaceLayer, layers: []const SurfaceLayer) i32 {
    if (!layer.follows_scroll or layer.anchor_grid == layer.grid_id) return 0;
    if (paint.layerState(layer.grid_id)) |own| {
        if (own.ease.easing) return 0;
    }
    for (layers, 0..) |anchor, i| {
        if (anchor.grid_id != layer.anchor_grid) continue;
        if (anchor.is_float) return 0;
        const ease: *const GridEase = if (i == 0) &paint.root_ease else &(paint.layerState(anchor.grid_id) orelse return 0).ease;
        if (!ease.easing) return 0;
        return @intFromFloat(@round(ease.offset_px));
    }
    return 0;
}

/// Decide which rows of every layer this paint draws, and shift on the GPU
/// the ones whose scroll a copy of their own rectangle can serve. Runs before
/// the root rows for the same reason applyScrollShift does: the copy has to
/// land before anything paints over the band it moves.
///
/// What the layers owe, the root's dirty rows and the cursor's rows become
/// the core's damage bands (damage_bands.zig), and every layer, the root
/// included, redraws the rows those bands reach. A band spans the whole
/// surface, so a lower layer's repaint reaches the layers over it without a
/// propagation of its own. The bands are left in `src.paint.bands` for the
/// present damage. `src.paint` must already hold a state for every layer
/// (syncLayers).
pub fn planLayerFrame(
    g: *d3d11.Renderer,
    src: LayerFrameSource,
    layers: []const SurfaceLayer,
    p: LayerFramePlanParams,
) error{OutOfMemory}!void {
    const paint = src.paint;
    paint.bands.clearRetainingCapacity();
    paint.split_damage.clearRetainingCapacity();
    paint.split_damage_lost = false;
    paint.split_restore.clearRetainingCapacity();
    // Filled before any early return: the draw places the layers from it.
    paint.drawn_layers.clearRetainingCapacity();
    try paint.drawn_layers.appendSlice(src.alloc, layers);
    if (layers.len <= 1 or p.row_h_px <= 0) return;
    const n = layers.len;
    // `h` is the row height a layer without its own font has; the root's
    // rows are its own.
    const h = p.row_h_px;
    const root_h = layers[0].rowHeightPx(h);

    // 1. Take the damage this paint consumed and settle the redraw decision.
    for (layers[1..n]) |layer| {
        const state = paint.layerState(layer.grid_id) orelse continue;
        const row_limit = src.rows(layer).len;
        var grow_failed = false;
        if (state.draw_rows.bit_length < row_limit) {
            state.draw_rows.resize(src.alloc, row_limit, false) catch {
                grow_failed = true;
            };
        }
        if (!resizeRowVBsForPaint(src.alloc, &state.row_vbs, src.budget, &paint.layer_row_vb_retained_bytes, row_limit))
            grow_failed = true;
        if (state.draw_rows.bit_length > 0) state.draw_rows.unsetAll();
        const dmg = src.damageFor(layer.grid_id);
        if (dmg) |d| {
            var it = d.rows.iterator(.{});
            while (it.next()) |r| {
                if (r >= state.draw_rows.bit_length) break;
                state.draw_rows.set(r);
            }
        }
        // A row count that moved invalidates last_drawn_rows' bookkeeping and
        // the blit's geometry alike, so it belongs with the other full-redraw
        // reasons rather than only in the refusal ladder.
        state.draw_all = grow_failed or !p.preserve_back or
            (dmg != null and dmg.?.full) or row_limit != state.last_drawn_rows;
        state.blit_clear_band = null;
        state.draw_scroll = if (dmg) |d| d.scroll else null;
        state.draw_blit_rect = null;
        state.ease.easing = false;
        if (p.ease) |ein| {
            const whole = if (state.draw_scroll) |s| s.total_rows == layer.rows and s.total_cols == layer.cols else false;
            state.ease.plan(layer.grid_id, state.draw_scroll, whole, state.row_vbs.items, row_limit, ein, layer.rowHeightPx(h));
        }
        // The sideways ease, planned like the vertical one before the row
        // buffers follow the committed rows: a seed keeps the text area's.
        state.hease.easing = false;
        if (p.ease) |ein| state.hease.plan(src.alloc, .{
            .damage = if (dmg) |d| d.hshift else .none,
            .rows_moved = state.draw_scroll != null or row_limit != state.last_drawn_rows,
            .animation = ein.animation,
            .grid_eases = layer.grid_id >= 2,
            .vertical_moving = state.ease.easing,
            .grid_rows = @min(row_limit, state.row_vbs.items.len),
            .grid_cols = layer.cols,
        }, state.row_vbs.items, ein, layer.cellWidthPx(p.cell_w_px));
        // An eased frame moves every row of the layer, which no copy of the
        // previous frame's pixels can serve.
        if (state.ease.easing or state.hease.easing) state.draw_all = true;
        // The row buffers follow the slots through the shift, so the rows
        // that only moved are not uploaded again.
        if (state.draw_scroll) |s| shiftRowVBs(state.row_vbs.items, s.rows_delta, s.row_start, s.row_end);
    }

    // 1b. Where each layer is drawn, now that every ease is planned: a float
    //     riding its anchor's ease is drawn, damaged and copied where it is
    //     drawn. A layer whose offset changed moved every pixel, so it is
    //     drawn whole, and step 3 damages the place it left.
    const drawn = paint.drawn_layers.items;
    for (drawn[1..n]) |*layer| {
        const state = paint.layerState(layer.grid_id) orelse continue;
        state.prev_follow_dy_px = state.follow_dy_px;
        state.follow_dy_px = followScrollDyPx(paint, layer.*, layers);
        layer.y_px += state.follow_dy_px;
        if (state.follow_dy_px != state.prev_follow_dy_px) state.draw_all = true;
    }

    // 2. The refusal ladder, back-to-front. Order matters twice: a rung only
    //    runs once the cheaper ones passed, and an accepted copy is always the
    //    lowest in the stack, so the marking below it stays one-directional.
    const tex_h: i32 = @min(@as(i32, @intCast(g.height)), p.y_offset + p.content_height);
    // A grid in its own font is off the row lattice the copy and its
    // over-blit rules assume, as a layer above a copy or as the one scrolled.
    const any_font_layer = for (drawn[1..n]) |l| {
        if (l.font_cell_h_px > 0) break true;
    } else false;
    for (drawn[1..n], 1..) |layer, li| {
        const state = paint.layerState(layer.grid_id) orelse continue;
        const scroll = state.draw_scroll orelse continue;
        const origin_x: i32 = p.x_offset + layer.x_px;
        const origin_y: i32 = p.y_offset + layer.y_px;

        var plan: ?render_pipeline_helpers.RowScrollBlitPlan = null;
        const refusal: ?[]const u8 = ladder: {
            // Folds macOS's presented/resize/glow/opacity rungs: each of them
            // is a reason the pixels here are not a previous frame of this
            // rectangle, and each already clears preserve_back.
            if (!p.preserve_back) break :ladder "presented";
            if (layer.rows == 0 or layer.cols == 0) break :ladder "layout";
            if (scroll.total_rows != layer.rows or scroll.total_cols != layer.cols)
                break :ladder "size";
            if (any_font_layer) break :ladder "font";
            // Its pixels hold the layers beneath as well, which did not
            // scroll with it.
            if (layer.is_translucent) break :ladder "translucent";
            const made = core.row_scroll.make(
                scroll.row_start,
                scroll.row_end,
                scroll.rows_delta,
                origin_x,
                origin_y,
                @as(i32, @intCast(layer.cols)) * p.cell_w_px,
                p.content_right,
                tex_h,
                h,
            ) orelse break :ladder "plan";
            plan = made;

            // A layer over an accepted copy would move pixels that copy just
            // moved, and repainting cannot undo the smear.
            const layer_rect: render_pipeline_helpers.BlitRectPx = .{
                .left = origin_x,
                .top = origin_y,
                .right = origin_x + @as(i32, @intCast(layer.cols)) * p.cell_w_px,
                .bottom = origin_y + @as(i32, @intCast(layer.rows)) * h,
            };
            for (drawn[1..li]) |below| {
                const below_state = paint.layerState(below.grid_id) orelse continue;
                const r = below_state.draw_blit_rect orelse continue;
                if (render_pipeline_helpers.blitRectsIntersect(layer_rect, r))
                    break :ladder "overlap";
            }

            if (state.draw_all) break :ladder "drawall";

            const t0: i128 = if (p.log_enabled) core.clock.nowNs() else 0;
            // Positive dy moves content down, so it is the negation of the
            // core's rows_delta, which counts rows the content moved up.
            const ok = g.scrollBackTex(.{
                .left = origin_x,
                .top = origin_y + @as(i32, @intCast(scroll.row_start)) * h,
                .right = origin_x + made.copy_w_px,
                .bottom = origin_y + @as(i32, @intCast(made.clamped_row_end)) * h,
            }, -scroll.rows_delta * h);
            if (!ok) break :ladder "plan";
            if (p.log_enabled) {
                const us = @as(f64, @floatFromInt(core.clock.nowNs() - t0)) / 1000.0;
                applog.appLog(
                    "[layer_blit] gridId={d} rowStart={d} rowEnd={d} rowsDelta={d} us={d:.1}\n",
                    .{ layer.grid_id, scroll.row_start, made.clamped_row_end, scroll.rows_delta, us },
                );
            }
            break :ladder null;
        };

        if (refusal) |reason| {
            refuseLayerBlit(state, layer.grid_id, scroll, origin_y, tex_h, layer.rowHeightPx(h), reason, p.log_enabled);
            continue;
        }

        const pl = plan.?;
        markDrawRows(state, pl.dirty_row_start, pl.dirty_row_end);
        const band = core.row_scroll.localClearBand(pl);
        state.blit_clear_band = .{ .top_px = band.top_px, .bottom_px = band.bottom_px };

        // The copy rewrote every pixel of its rectangle, so a layer drawn over
        // it moved with it, and so did what it covered.
        for (drawn[li + 1 .. n]) |above| {
            const over = core.row_scroll.overBlitRows(
                pl,
                scroll.rows_delta,
                p.x_offset + above.x_px,
                p.y_offset + above.y_px,
                above.rows,
                above.cols,
                p.cell_w_px,
                h,
            ) orelse continue;
            if (over.above) |a| {
                if (paint.layerState(above.grid_id)) |above_state| {
                    markDrawRows(above_state, a[0], @as(usize, a[1]) + 1);
                }
            }
            if (over.under) |u| markDrawRows(state, u[0], @as(usize, u[1]) + 1);
            if (over.shifted) |s| markDrawRows(state, s[0], @as(usize, s[1]) + 1);
        }

        // Present ignores cursor_vb, so the cursor lives in back_tex and the
        // copy dragged it from its row to that row minus rows_delta. Redraw
        // both, as applyScrollShift does for the root grid; rows outside the
        // scrolled region were not copied and hold no ghost.
        if (p.cursor_grid == layer.grid_id) {
            if (p.last_cursor_row) |prev| {
                const first: i64 = scroll.row_start;
                const last: i64 = @as(i64, pl.clamped_row_end) - 1;
                const ghosts = [2]i64{ @as(i64, prev), @as(i64, prev) - scroll.rows_delta };
                for (ghosts) |row| {
                    if (row < first or row > last) continue;
                    markDrawRows(state, @intCast(row), @as(usize, @intCast(row)) + 1);
                }
            }
        }

        state.draw_blit_rect = core.row_scroll.blitRect(pl);
    }

    // 3. Everything owed, as surface pixel spans.
    const spans = &paint.damage_spans;
    spans.clearRetainingCapacity();
    const root = drawn[0];
    try spans.ensureUnusedCapacity(src.alloc, p.rows_to_draw.items.len + 3);
    if (p.root_segments) |segs| {
        // Each row at every place a segment shows it (side-by-side
        // statuslines share a row); a row in none is not shown.
        var at: [split_plan.max_segments][2]i32 = undefined;
        for (p.rows_to_draw.items) |row| {
            const k = split_plan.rootRowBands(segs, row, row + 1, root_h, &at);
            for (at[0..k]) |b| try spans.append(src.alloc, .{ .top_px = root.y_px + b[0], .bottom_px = root.y_px + b[1] });
        }
    } else for (p.rows_to_draw.items) |row| {
        const top = root.y_px + @as(i32, @intCast(row)) * root_h;
        spans.appendAssumeCapacity(.{ .top_px = top, .bottom_px = top + root_h });
    }
    if (p.root_scroll_rect) |sr| spans.appendAssumeCapacity(.{ .top_px = sr.top - p.y_offset, .bottom_px = sr.bottom - p.y_offset });
    const split = p.root_segments != null;
    if (split) {
        // Grid 1's spans across the columns its pieces paint; a root scroll
        // moved the full width.
        var at: [split_plan.max_segments]split_plan.Rect = undefined;
        for (p.rows_to_draw.items) |row| {
            const k = split_plan.rootRowRects(p.root_pieces, row, row + 1, root_h, &at);
            for (at[0..k]) |r| try paint.split_damage.append(src.alloc, .{
                .left = root.x_px + r.x,
                .top = root.y_px + r.y,
                .right = root.x_px + r.right(),
                .bottom = root.y_px + r.bottom(),
            });
        }
        if (p.root_scroll_rect) |sr| try paint.split_damage.append(src.alloc, .{
            .left = -p.x_offset,
            .top = sr.top - p.y_offset,
            .right = p.content_right - p.x_offset,
            .bottom = sr.bottom - p.y_offset,
        });
    }
    for (drawn[1..n]) |layer| {
        const state = paint.layerState(layer.grid_id) orelse continue;
        const row_limit = src.rows(layer).len;
        if (row_limit == 0) continue;
        // Under split islands each span this layer owes stays in its columns.
        const first_span = spans.items.len;
        defer if (split) oweSplitColumns(paint, src.alloc, spans.items[first_span..], layer, p.cell_w_px);
        // A layer that moved (step 1b) leaves pixels where the previous
        // frame drew it, which may lie outside its anchor.
        if (state.follow_dy_px != state.prev_follow_dy_px) {
            const b = layer.rowsBandPx(0, @intCast(row_limit), h);
            const prev_y_px = layer.y_px - state.follow_dy_px + state.prev_follow_dy_px;
            try spans.append(src.alloc, .{ .top_px = prev_y_px + b[0], .bottom_px = prev_y_px + b[1] });
        }
        if (state.draw_all) {
            const b = layer.rowsBandPx(0, @intCast(row_limit), h);
            try spans.append(src.alloc, .{ .top_px = layer.y_px + b[0], .bottom_px = layer.y_px + b[1] });
            continue;
        }
        var it = state.draw_rows.iterator(.{});
        while (it.next()) |ri| {
            if (ri >= row_limit) break;
            const b = layer.rowsBandPx(@intCast(ri), @intCast(ri + 1), h);
            try spans.append(src.alloc, .{ .top_px = layer.y_px + b[0], .bottom_px = layer.y_px + b[1] });
        }
        if (layer.grid_id == p.cursor_grid) {
            for (p.cursor_erase_rows) |maybe_row| {
                const r = maybe_row orelse continue;
                if (r >= row_limit) continue;
                const b = layer.rowsBandPx(r, r + 1, h);
                try spans.append(src.alloc, .{ .top_px = layer.y_px + b[0], .bottom_px = layer.y_px + b[1] });
            }
        }
    }

    // 4. The bands, and every row they reach.
    try paint.bands.ensureTotalCapacity(src.alloc, @max(1, spans.items.len));
    paint.bands.items.len = core.damage_bands.bands(spans.items, root_h, p.content_height, paint.bands.allocatedSlice());
    for (paint.bands.items) |band| {
        for (drawn[1..n]) |layer| {
            const state = paint.layerState(layer.grid_id) orelse continue;
            if (state.draw_all) continue;
            const rows = layer.rowsForBand(band, layer.y_px, @intCast(src.rows(layer).len), h) orelse continue;
            markDrawRows(state, rows[0], @as(usize, rows[1]) + 1);
        }
        if (p.root_segments) |segs| {
            for (segs) |seg| {
                var shown = seg;
                shown.y_px += root.y_px;
                const rows = split_plan.segmentRowsForBand(shown, band, root_h) orelse continue;
                const hi = @min(rows[1] + 1, p.root_rows);
                if (rows[0] >= hi) continue;
                if (!render_pipeline_helpers.mergeSortedRowsWithRange(src.alloc, p.rows_to_draw, p.scroll_rows_merge_scratch, rows[0], hi))
                    return error.OutOfMemory;
            }
            continue;
        }
        const root_rows = core.damage_bands.layerRowsForBand(band, root.y_px, p.root_rows, root_h) orelse continue;
        if (!render_pipeline_helpers.mergeSortedRowsWithRange(src.alloc, p.rows_to_draw, p.scroll_rows_merge_scratch, root_rows[0], root_rows[1] + 1))
            return error.OutOfMemory;
    }

    // 5. Split islands, a frame that keeps back_tex. Contract: every pixel a
    //    partial frame blends onto was restored to its opaque base in this
    //    same frame, or is not touched. The bands above repaint every layer
    //    that meets them, which is that base inside the window grids; the
    //    ground and the cards' padding are no layer's, so what a translucent
    //    layer blends onto there is restored first (drawn before the rows,
    //    drawRowModeSetupAndRowsFromSlots). A frame that clears draws them
    //    whole and owes nothing here.
    if (split and p.preserve_back) try planSplitBaseRestores(paint, src, drawn, p);
}

/// planLayerFrame's step 5: record, for each translucent layer and each band
/// it meets, the rect to restore (render_pipeline_helpers.blendBaseRestoreRect)
/// in `paint.split_restore`, and the same rect as present damage in
/// `paint.split_damage`: every pixel restored and redrawn is copied and
/// presented. Pre: `paint.bands` is this frame's, and every layer redraws its
/// rows in them. Appends nothing, and so allocates nothing, unless a
/// translucent layer reaches outside the window grids beneath it.
fn planSplitBaseRestores(
    paint: *SurfacePaintState,
    src: LayerFrameSource,
    drawn: []const SurfaceLayer,
    p: LayerFramePlanParams,
) error{OutOfMemory}!void {
    const clip: render_pipeline_helpers.BlitRectPx = .{ .left = 0, .top = 0, .right = p.content_right - p.x_offset, .bottom = p.content_height };
    // The window grids beneath the layer in hand: their rows cover their
    // cells opaquely. One past the capacity is left out, which only restores
    // more.
    var opaque_under: [split_plan.max_cards]render_pipeline_helpers.BlitRectPx = undefined;
    var opaque_len: usize = 0;
    for (drawn[1..]) |layer| {
        const rows_px = layer.rowsBandPx(0, @intCast(src.rows(layer).len), p.row_h_px);
        const rect: render_pipeline_helpers.BlitRectPx = .{
            .left = layer.x_px,
            .top = layer.y_px + rows_px[0],
            .right = layer.x_px + layer.widthPx(p.cell_w_px),
            .bottom = layer.y_px + rows_px[1],
        };
        if (!layer.is_translucent) {
            if (!layer.is_float and opaque_len < opaque_under.len) {
                opaque_under[opaque_len] = rect;
                opaque_len += 1;
            }
            continue;
        }
        for (paint.bands.items) |band| {
            const r = render_pipeline_helpers.blendBaseRestoreRect(rect, band.top_px, band.bottom_px, clip, opaque_under[0..opaque_len]) orelse continue;
            try paint.split_restore.append(src.alloc, .{
                .left = p.x_offset + r.left,
                .top = p.y_offset + r.top,
                .right = p.x_offset + r.right,
                .bottom = p.y_offset + r.bottom,
            });
            try paint.split_damage.append(src.alloc, .{ .left = r.left, .top = r.top, .right = r.right, .bottom = r.bottom });
            if (p.log_enabled) applog.appLog(
                "[split_base_restore] gridId={d} rect=({d},{d})-({d},{d})\n",
                .{ layer.grid_id, p.x_offset + r.left, p.y_offset + r.top, p.x_offset + r.right, p.y_offset + r.bottom },
            );
        }
    }
}

/// Queue the bands this frame redraws as present damage, full content width.
/// `x_offset`/`y_offset` is where the surface's content sits in its client
/// area; `client_right`/`client_bottom` bound the rects. A rect that cannot be
/// queued makes the present full.
pub fn appendBandPresentRects(
    bands: []const core.damage_bands.Band,
    x_offset: i32,
    y_offset: i32,
    client_right: i32,
    client_bottom: i32,
    present: *PresentRectBuilder,
) void {
    for (bands) |band| present.add(.{
        .left = x_offset,
        .top = y_offset + band.top_px,
        .right = client_right,
        .bottom = @min(client_bottom, y_offset + band.bottom_px),
    });
}

/// Split islands: record `spans` (content px rows) owed by `layer` across its
/// columns. A failed append marks the record lost, and the present then uses
/// the bands, so no span is dropped.
fn oweSplitColumns(
    paint: *SurfacePaintState,
    alloc: std.mem.Allocator,
    spans: []const core.damage_bands.Band,
    layer: SurfaceLayer,
    surface_cell_w_px: i32,
) void {
    const cell_w: i32 = if (layer.font_cell_w_px > 0) @intCast(layer.font_cell_w_px) else surface_cell_w_px;
    const right = layer.x_px + @as(i32, @intCast(layer.cols)) * cell_w;
    for (spans) |s| paint.split_damage.append(alloc, .{
        .left = layer.x_px,
        .top = s.top_px,
        .right = right,
        .bottom = s.bottom_px,
    }) catch {
        paint.split_damage_lost = true;
        return;
    };
}

/// Split islands: queue each recorded span, in its owner's columns, as
/// present damage instead of the full-width bands
/// (render_pipeline_helpers.splitSpanPresentRect). False when the record is
/// incomplete and the caller has to queue the bands.
pub fn appendSplitPresentRects(
    paint: *const SurfacePaintState,
    x_offset: i32,
    y_offset: i32,
    cell_w_px: i32,
    row_h_px: i32,
    client_right: i32,
    client_bottom: i32,
    present: *PresentRectBuilder,
) bool {
    if (paint.split_damage_lost) return false;
    for (paint.split_damage.items) |r| present.addOpt(render_pipeline_helpers.splitSpanPresentRect(
        c.RECT,
        r.left,
        r.top,
        r.right,
        r.bottom,
        x_offset,
        y_offset,
        cell_w_px,
        row_h_px,
        client_right,
        client_bottom,
    ));
    return true;
}

/// Queue the rectangle each accepted layer copy rewrote as present damage.
/// With the bands this completes the plan's side of the present contract:
/// every back_tex pixel the plan changed is damaged, whether it was redrawn
/// or only moved.
pub fn appendBlitPresentRects(
    paint: *SurfacePaintState,
    layers: []const SurfaceLayer,
    client_right: i32,
    client_bottom: i32,
    present: *PresentRectBuilder,
) void {
    for (layers[1..]) |layer| {
        const state = paint.layerState(layer.grid_id) orelse continue;
        const blit = state.draw_blit_rect orelse continue;
        present.addOpt(render_pipeline_helpers.blitPresentRect(c.RECT, blit, client_right, client_bottom));
    }
}

/// A row frame refused for its vertex-buffer budget: the layer damage this
/// paint took is handed back whole, and the core is told the budget failed.
/// Unlike every other failure, this one does not requeue a full paint.
pub fn failRowVbBudget(app: *App, tbs: *TripleBufferedSurface, layers: []const SurfaceLayer) void {
    app.row_vb_budget_failed = true;
    tbs.returnLayerDamageFull(app.alloc, layers);
    if (app.corep) |corep| core.zonvie_core_fail_render_budget(corep);
}

/// What one layer row's draw produced: whether anything was encoded for it
/// (both arms count that for `[layer_draw]`), and whether a GPU step failed, so
/// the row never reached back_tex. A failure has to travel out to the paint,
/// exactly as a root row's does: this row's plan is about to be consumed.
const LayerRowOutcome = struct {
    encoded: bool,
    failed: bool = false,
    budget_exceeded: bool = false,
};

/// What a surface's whole layer draw produced. A frame with rows missing from
/// back_tex may not be presented.
pub const LayerDrawOutcome = struct {
    failed_rows: u32 = 0,
    /// Some of the failed rows were refused by the row VB budget.
    budget_exceeded: bool = false,

    pub fn incomplete(self: LayerDrawOutcome) bool {
        return self.failed_rows != 0;
    }
};

/// One layer row: scissor, background overwrite, upload, draw.
fn drawLayerRow(
    g: *d3d11.Renderer,
    src: LayerFrameSource,
    state: *LayerPaintState,
    rows: []const RowMapping,
    ri: usize,
    d: LayerRowDrawCtx,
) LayerRowOutcome {
    // An eased row is drawn under its region's scissor, which drawEasedRegion
    // set and cleared once: the row's pixels straddle row boundaries.
    if (d.ease_offset_px != null) return drawLayerRowUnder(g, src, state, rows, ri, d);
    const f = d.rs_set_sc_fn orelse return drawLayerRowUnder(g, src, state, rows, ri, d);
    const own = layerRowsScissor(d, @intCast(ri), @as(u32, @intCast(ri)) + 1) orelse return .{ .encoded = false };

    // Clipped to every band that names this row (zonvie_core_damage_bands):
    // a row a band reaches only through its extra row must land nothing
    // outside the band, where the layers over it are not redrawn. A grid in
    // its own font is off the root's row lattice, so unclipped its rows and
    // the root's would erase each other's pixels.
    var out: LayerRowOutcome = .{ .encoded = false };
    var hit = false;
    for (d.bands) |band| {
        const r = d.layer.rowsForBand(band, d.layer.y_px, @intCast(rows.len), d.row_h_px) orelse continue;
        if (ri < r[0] or ri > r[1]) continue;
        hit = true;
        var sc = own;
        sc.top = @max(sc.top, d.y_offset + band.top_px);
        sc.bottom = @min(sc.bottom, d.y_offset + band.bottom_px);
        if (sc.bottom <= sc.top) continue;
        f(d.ctx_ptr, 1, &sc);
        const one = drawLayerRowUnder(g, src, state, rows, ri, d);
        if (one.encoded) out.encoded = true;
        if (one.failed) return .{ .encoded = out.encoded, .failed = true, .budget_exceeded = one.budget_exceeded };
    }
    if (hit) return out;
    var sc = own;
    f(d.ctx_ptr, 1, &sc);
    return drawLayerRowUnder(g, src, state, rows, ri, d);
}

/// drawLayerRow's work under the scissor the caller set.
fn drawLayerRowUnder(
    g: *d3d11.Renderer,
    src: LayerFrameSource,
    state: *LayerPaintState,
    rows: []const RowMapping,
    ri: usize,
    d: LayerRowDrawCtx,
) LayerRowOutcome {
    const mapping = rows[ri];
    const verts_len: usize = if (mapping.slot != SLOT_NONE) src.pool.slotPtrConst(mapping.slot).verts.items.len else 0;

    // Reset this row's band to exactly (bg * opacity, opacity) before
    // drawing it. A translucent background blended over its own previous
    // output compounds toward opaque; the overwrite also erases whatever a
    // now-empty row used to show (a closed split's separator).
    // An opaque surface needs it for a row the core emptied, and with
    // blur on for every row: the core then skips the root grid's
    // default-bg run (flush.zig, skip_default_bg), so no other pass
    // repaints the columns this layer's row no longer covers.
    var encoded = false;
    if (render_pipeline_helpers.layerRowClearsFirst(.{
        .opacity = g.opacity,
        .blur_enabled = g.blur_enabled,
        .row_is_empty = verts_len == 0,
        .easing = d.ease_offset_px != null,
        .layer_is_translucent = d.layer.is_translucent,
    })) {
        g.drawClearRowOverwrite() catch return .{ .encoded = encoded, .failed = true };
        encoded = true;
    }
    if (verts_len == 0) {
        forgetRowVBContent(&state.row_vbs.items[ri]);
        return .{ .encoded = encoded };
    }

    const rvb = &state.row_vbs.items[ri];
    _ = ensureRowVBReadyFromSlot(g, src.budget, &src.paint.layer_row_vb_retained_bytes, rvb, mapping, src.pool) catch |e|
        return .{ .encoded = encoded, .failed = true, .budget_exceeded = e == error.RowVBPhysicalBudgetExceeded };
    const vb = rvb.vb orelse return .{ .encoded = encoded, .failed = true };
    // A row-shift hint moves a slot between rows without rewriting its
    // pixels, so offset it by the distance it moved.
    const row_dy = slotRowShiftPx(src.pool.slotPtrConst(mapping.slot), ri, d.row_h_px);
    g.setLayerTransformScrolled(d.origin_x, d.origin_y + row_dy, d.base_vp.w, d.base_vp.h, d.ease_offset_px orelse 0) catch
        return .{ .encoded = encoded, .failed = true };
    g.drawVB(vb, verts_len) catch
        return .{ .encoded = encoded, .failed = true };
    return .{ .encoded = true };
}

/// Everything drawLayerRow needs that is the same for every row of a layer.
const LayerRowDrawCtx = struct {
    layer: SurfaceLayer,
    layer_w_px: i32,
    origin_x: f32,
    origin_y: f32,
    base_vp: BaseViewport,
    x_offset: i32,
    y_offset: i32,
    content_right: i32,
    row_h_px: i32,
    ctx_ptr: ?*c.ID3D11DeviceContext,
    rs_set_sc_fn: ?RSSetScissorRectsFn,
    /// Set while drawing an eased region's rows; see drawEasedRegion.
    ease_offset_px: ?f32 = null,
    /// The frame's damage bands, which clip every row (drawLayerRow).
    bands: []const core.damage_bands.Band = &.{},
    /// Client px no row reaches past: under split islands grid 1's mapped
    /// bottom (split_plan.Prepared.root_bottom), where the grid's own edge
    /// cuts a layer without cards (the message grid, as tall as grid 1 and
    /// placed at the cmdline row).
    bottom_px: i32 = std.math.maxInt(i32),
};

/// The surface rectangle of rows [row_start, row_end) of a layer, clipped to
/// the content area. Null when nothing of it is visible.
fn layerRowsScissor(d: LayerRowDrawCtx, row_start: u32, row_end: u32) ?c.D3D11_RECT {
    // d.row_h_px is already the layer's own row height.
    const band = d.layer.rowsBandPx(row_start, row_end, d.row_h_px);
    const sc: c.D3D11_RECT = .{
        .left = @max(d.x_offset, d.x_offset + d.layer.x_px),
        .top = d.y_offset + d.layer.y_px + band[0],
        .right = @min(d.content_right, d.x_offset + d.layer.x_px + d.layer_w_px),
        .bottom = @min(d.bottom_px, d.y_offset + d.layer.y_px + band[1]),
    };
    if (sc.right <= sc.left or sc.bottom <= sc.top) return null;
    return sc;
}

/// An eased layer's scroll region: cleared once under one scissor, then every
/// row and every retained row drawn at the ease offset. The scissor keeps the
/// moved rows out of the margins around the region.
fn drawEasedRegion(
    g: *d3d11.Renderer,
    src: LayerFrameSource,
    state: *LayerPaintState,
    rows: []const RowMapping,
    region_start: u32,
    region_end: u32,
    d_: LayerRowDrawCtx,
) LayerRowsOutcome {
    var out: LayerRowsOutcome = .{};
    const f = d_.rs_set_sc_fn orelse return out;
    const sc = layerRowsScissor(d_, region_start, region_end) orelse return out;
    var sc_mut = sc;
    f(d_.ctx_ptr, 1, &sc_mut);
    // A translucent layer's region is not reset: the layers beneath were
    // redrawn for it (an eased layer is damaged whole), and its blended
    // backgrounds composite over them.
    if (!d_.layer.is_translucent) g.drawClearRowOverwrite() catch {
        out.failed += 1;
        return out;
    };
    var d = d_;
    d.ease_offset_px = state.ease.offset_px;
    for (region_start..region_end) |ri| out.add(drawLayerRow(g, src, state, rows, ri, d));
    out.failed += state.ease.drawRetained(g, d.origin_x, d.origin_y, d.base_vp.w, d.base_vp.h, d.row_h_px);
    return out;
}

/// A row drawn empty: its buffer no longer holds what the row shows, so a
/// smooth scroll that keeps the buffer must not draw from it.
fn forgetRowVBContent(rvb: *RowVB) void {
    rvb.uploaded_slot = SLOT_NONE;
    rvb.uploaded_len = 0;
}

/// A grid's text area as a sideways ease draws it (GridHEase.passes), for
/// the root and for a layer, on the frame's target or on another.
const HEaseRegionDraw = struct {
    hease: *const GridHEase,
    /// The grid's committed rows and their buffers.
    rows: []const RowMapping,
    row_vbs: []RowVB,
    pool: *const SlotPool,
    /// Where a row buffer that is not current is uploaded and charged. Null
    /// draws such a row from the renderer's scratch buffer and leaves
    /// `row_vbs` as it is (drawBelowRow).
    upload: ?Upload,
    /// The grid's top-left in the `vp_w` x `vp_h` extent the layer
    /// transform maps.
    origin_x: f32,
    origin_y: f32,
    vp_w: f32,
    vp_h: f32,
    row_h_px: i32,
    /// The region's rows across the grid's visible columns, in target px.
    rect: c.D3D11_RECT,
    /// Target x of the grid's column 0, which `rect.left` is not when the
    /// grid is cut on the left.
    grid_left_px: i32,
    /// Overwrite `rect` with the background before the passes.
    clear: bool,
    ctx: ?*c.ID3D11DeviceContext,
    sc_fn: RSSetScissorRectsFn,

    const Upload = struct {
        budget: *RowVBPhysicalBudget,
        retained_bytes: *usize,
    };

    /// Row `ri` translated by `dx_px`, under the scissor already set.
    fn drawRow(d: HEaseRegionDraw, g: *d3d11.Renderer, ri: usize, dx_px: f32, out: *LayerRowsOutcome) void {
        if (ri >= d.rows.len or ri >= d.row_vbs.len) return;
        const mapping = d.rows[ri];
        const verts_len: usize = if (mapping.slot != SLOT_NONE) d.pool.slotPtrConst(mapping.slot).verts.items.len else 0;
        const up = d.upload orelse {
            drawBelowRow(g, &d.row_vbs[ri], mapping, d.pool, ri, d.origin_x + dx_px, d.origin_y, d.row_h_px, d.vp_w, d.vp_h, null) catch {
                out.failed += 1;
            };
            return;
        };
        const rvb = &d.row_vbs[ri];
        if (verts_len == 0) return forgetRowVBContent(rvb);
        _ = ensureRowVBReadyFromSlot(g, up.budget, up.retained_bytes, rvb, mapping, d.pool) catch |e| {
            out.failed += 1;
            if (e == error.RowVBPhysicalBudgetExceeded) out.budget_exceeded = true;
            return;
        };
        const vb = rvb.vb orelse {
            out.failed += 1;
            return;
        };
        const row_dy = slotRowShiftPx(d.pool.slotPtrConst(mapping.slot), ri, d.row_h_px);
        g.setLayerTransform(d.origin_x + dx_px, d.origin_y + row_dy, d.vp_w, d.vp_h) catch {
            out.failed += 1;
            return;
        };
        g.drawVB(vb, verts_len) catch {
            out.failed += 1;
            return;
        };
        out.encoded += 1;
    }
};

/// Draw rows [`row_start`, `row_end`) of a sideways-eased grid: the gutter
/// and what lies right of the text area in place, the committed rows
/// translated under the new clip, the kept rows under the old one. The four
/// scissors are disjoint, so nothing is blended twice on a translucent
/// surface. Leaves the scissor and transform of its last draw.
fn drawHEasedRegion(g: *d3d11.Renderer, d: HEaseRegionDraw, row_start: u32, row_end: u32) LayerRowsOutcome {
    var out: LayerRowsOutcome = .{};
    var sc = d.rect;
    d.sc_fn(d.ctx, 1, &sc);
    if (d.clear) g.drawClearRowOverwrite() catch {
        out.failed += 1;
        return out;
    };
    const p = d.hease.passes;
    const spans = render_pipeline_helpers.hEasePassSpans(p, d.grid_left_px, d.rect.left, d.rect.right);
    const committed = [_]struct { span: render_pipeline_helpers.XSpanPx, dx_px: i32 }{
        .{ .span = spans.gutter_left, .dx_px = 0 },
        .{ .span = spans.gutter_right, .dx_px = 0 },
        .{ .span = spans.new, .dx_px = p.new_dx_px },
    };
    for (committed) |pass| {
        if (pass.span.empty()) continue;
        sc = d.rect;
        sc.left = pass.span.x0;
        sc.right = pass.span.x1;
        d.sc_fn(d.ctx, 1, &sc);
        for (row_start..row_end) |ri| d.drawRow(g, ri, @floatFromInt(pass.dx_px), &out);
    }
    if (p.old_slot >= 0 and !spans.old.empty()) {
        sc = d.rect;
        sc.left = spans.old.x0;
        sc.right = spans.old.x1;
        d.sc_fn(d.ctx, 1, &sc);
        out.failed += d.hease.drawKept(g, @intCast(p.old_slot), d.origin_x, d.origin_y, d.vp_w, d.vp_h, d.row_h_px, @floatFromInt(p.old_dx_px));
    }
    return out;
}

/// Tallies of a run of drawLayerRow calls.
const LayerRowsOutcome = struct {
    encoded: u32 = 0,
    failed: u32 = 0,
    budget_exceeded: bool = false,

    fn add(self: *LayerRowsOutcome, row: LayerRowOutcome) void {
        if (row.encoded) self.encoded += 1;
        if (row.failed) self.failed += 1;
        if (row.budget_exceeded) self.budget_exceeded = true;
    }
};

/// Draw the surface's non-root layers, back-to-front, on top of the root grid.
/// Each layer gets its own pixel space and is clipped to its own rect. A layer
/// whose grid has no rows yet draws nothing, which is what the core's layout
/// contract requires. Reads only the pinned set and the UI thread's state, so
/// no lock is held.
///
/// The caller must refuse to present a frame the outcome calls incomplete.
pub fn drawSurfaceLayers(
    g: *d3d11.Renderer,
    src: LayerFrameSource,
    layers: []const SurfaceLayer,
    base_vp: BaseViewport,
    x_offset: i32,
    y_offset: i32,
    content_right: i32,
    row_h_px: i32,
    cell_w_px: i32,
    ctx_ptr: ?*c.ID3D11DeviceContext,
    rs_set_sc_fn: ?RSSetScissorRectsFn,
    log_enabled: bool,
    /// See LayerRowDrawCtx.bottom_px; maxInt for none.
    bottom_px: i32,
) LayerDrawOutcome {
    if (layers.len <= 1 or row_h_px <= 0) return .{};
    var failed_rows: u32 = 0;
    var budget_exceeded = false;
    for (layers[1..]) |layer| {
        const state = src.paint.layerState(layer.grid_id) orelse continue;
        const rows = src.rows(layer);
        const row_limit = @min(rows.len, state.row_vbs.items.len);
        // The plan is spent whether or not this layer drew anything.
        defer {
            state.last_drawn_rows = rows.len;
            state.draw_all = false;
            if (state.draw_rows.bit_length > 0) state.draw_rows.unsetAll();
            state.blit_clear_band = null;
        }
        if (row_limit == 0) continue;

        const d = LayerRowDrawCtx{
            .layer = layer,
            .layer_w_px = layer.widthPx(cell_w_px),
            .origin_x = @floatFromInt(layer.x_px),
            .origin_y = @floatFromInt(layer.y_px),
            .base_vp = base_vp,
            .x_offset = x_offset,
            .y_offset = y_offset,
            .content_right = content_right,
            .row_h_px = layer.rowHeightPx(row_h_px),
            .ctx_ptr = ctx_ptr,
            .rs_set_sc_fn = rs_set_sc_fn,
            .bands = src.paint.bands.items,
            .bottom_px = bottom_px,
        };

        var encoded: u32 = 0;
        var band_drawn = false;
        const h_rows: [2]u32 = if (rs_set_sc_fn != null) state.hEasedRows(row_limit) else .{ 0, 0 };
        if (h_rows[1] > h_rows[0]) {
            var tally: LayerRowsOutcome = .{};
            for (0..row_limit) |ri| {
                if (ri >= h_rows[0] and ri < h_rows[1]) continue;
                tally.add(drawLayerRow(g, src, state, rows, ri, d));
            }
            if (layerRowsScissor(d, h_rows[0], h_rows[1])) |rect| {
                const eased = drawHEasedRegion(g, .{
                    .hease = &state.hease,
                    .rows = rows,
                    .row_vbs = state.row_vbs.items,
                    .pool = src.pool,
                    .upload = .{ .budget = src.budget, .retained_bytes = &src.paint.layer_row_vb_retained_bytes },
                    .origin_x = d.origin_x,
                    .origin_y = d.origin_y,
                    .vp_w = base_vp.w,
                    .vp_h = base_vp.h,
                    .row_h_px = d.row_h_px,
                    .rect = rect,
                    .grid_left_px = x_offset + layer.x_px,
                    // A translucent layer's region is not reset, as in
                    // drawEasedRegion.
                    .clear = !layer.is_translucent,
                    .ctx = ctx_ptr,
                    .sc_fn = rs_set_sc_fn.?,
                }, h_rows[0], h_rows[1]);
                tally.encoded += eased.encoded;
                tally.failed += eased.failed;
                if (eased.budget_exceeded) tally.budget_exceeded = true;
            }
            encoded += tally.encoded;
            failed_rows += tally.failed;
            if (tally.budget_exceeded) budget_exceeded = true;
        } else if (state.ease.easing and rs_set_sc_fn != null) {
            const region_start, const region_end = state.ease.region(row_limit);
            var tally: LayerRowsOutcome = .{};
            for (0..row_limit) |ri| {
                if (ri >= region_start and ri < region_end) continue;
                tally.add(drawLayerRow(g, src, state, rows, ri, d));
            }
            if (region_end > region_start) {
                const eased = drawEasedRegion(g, src, state, rows, region_start, region_end, d);
                tally.encoded += eased.encoded;
                tally.failed += eased.failed;
                if (eased.budget_exceeded) tally.budget_exceeded = true;
            }
            encoded += tally.encoded;
            failed_rows += tally.failed;
            if (tally.budget_exceeded) budget_exceeded = true;
        } else if (state.draw_all) {
            for (0..row_limit) |ri| {
                const out = drawLayerRow(g, src, state, rows, ri, d);
                if (out.encoded) encoded += 1;
                if (out.failed) failed_rows += 1;
                if (out.budget_exceeded) budget_exceeded = true;
            }
        } else {
            // The band this layer's GPU copy vacated, before the rows: the
            // plan's dirty rows cover it and have to land on top.
            if (state.blit_clear_band) |band| {
                if (rs_set_sc_fn) |f| {
                    var sc: c.D3D11_RECT = .{
                        .left = @max(x_offset, x_offset + layer.x_px),
                        .top = y_offset + layer.y_px + band.top_px,
                        .right = @min(content_right, x_offset + layer.x_px + d.layer_w_px),
                        .bottom = @min(bottom_px, y_offset + layer.y_px + band.bottom_px),
                    };
                    if (sc.right > sc.left and sc.bottom > sc.top) {
                        f(ctx_ptr, 1, &sc);
                        if (g.drawClearRowOverwrite()) |_| {
                            band_drawn = true;
                        } else |_| {
                            failed_rows += 1;
                        }
                    }
                }
            }
            var it = state.draw_rows.iterator(.{});
            while (it.next()) |ri| {
                if (ri >= row_limit) break;
                const out = drawLayerRow(g, src, state, rows, ri, d);
                if (out.encoded) encoded += 1;
                if (out.failed) failed_rows += 1;
                if (out.budget_exceeded) budget_exceeded = true;
            }
        }
        if (log_enabled) applog.appLog(
            "[layer_draw] gridId={d} rows={d} of={d} blit={d} failed={d}\n",
            .{ layer.grid_id, encoded, row_limit, @as(u32, @intFromBool(band_drawn)), failed_rows },
        );
        // A layer an external window hosts gets macOS's line for it too;
        // layers[0] is the surface's root.
        if (log_enabled and layers[0].grid_id != 1) applog.appLog(
            "[ext_layer_draw] surface={d} gridId={d} rows={d} of={d}\n",
            .{ layers[0].grid_id, layer.grid_id, encoded, row_limit },
        );
    }
    // Restore the surface's own pixel space for whatever draws next.
    g.setLayerTransform(0, 0, base_vp.w, base_vp.h) catch {
        failed_rows += 1;
    };
    return .{ .failed_rows = failed_rows, .budget_exceeded = budget_exceeded };
}

/// The cursor's row in its layer: the slot the pinned set maps it to, and the
/// layer's GPU buffer for that row.
pub const LayerCursorRow = struct {
    row: usize,
    mapping: RowMapping,
    rvb: *RowVB,
};

pub const CursorOverlayParams = struct {
    cursor_verts: []const Vertex,
    cursor_row: ?u32,
    cursor_vb: *?*c.ID3D11Buffer,
    cursor_vb_bytes: *usize,
    row_vbs: []RowVB,
    row_map: []const RowMapping,
    pool: *const SlotPool,
    blink_visible: bool,
    x_offset: i32 = 0,
    y_offset: i32 = 0,
    content_right: i32,
    content_width: u32,
    content_height: u32,
    row_h_px: i32,
    /// Where the cursor's own layer sits inside the surface. Zero when the
    /// cursor is on the surface's root grid.
    cursor_layer_origin_x_px: f32 = 0,
    cursor_layer_origin_y_px: f32 = 0,
    /// The width of the cursor's layer, which bounds the row scissor. Null
    /// when the cursor is on the surface's root grid.
    cursor_layer_w_px: ?i32 = null,
    /// The cursor's row in its own layer, when the cursor is not on the root
    /// grid. Blink-off redraws this instead of the root's (empty) row.
    cursor_layer_row: ?LayerCursorRow = null,
    /// What `cursor_layer_row`'s buffer is charged to.
    row_vb_budget: *RowVBPhysicalBudget,
    layer_row_vb_retained_bytes: *usize,
    ctx_ptr: ?*c.ID3D11DeviceContext,
    rs_set_sc_fn: ?RSSetScissorRectsFn,
    last_painted_cursor_row: *?u32,
    /// When true, clear the cursor row to bg and redraw its content before
    /// drawing the cursor. External windows use preserve_back and do not clear
    /// their back_tex per paint, so an in-place cursor shape/position change
    /// would stack the new overlay on top of the stale one (block + bar). The
    /// clear+redraw erases the old overlay even over empty (no-bg-quad) cells.
    /// The caller already redrew every row, including the cursor row, in this
    /// frame. In that case blink-on only needs the cursor quad and blink-off
    /// needs no work; clearing/redrawing again would double-blend transparent
    /// row content.
    row_already_redrawn: bool = false,
    /// The cursor's layer is easing this frame: the cursor moves with its
    /// text, clipped to the eased region rather than to its own row.
    cursor_ease: ?CursorEase = null,
};

pub const CursorEase = struct {
    /// The vertical ease's offset: down, on the cursor's scrollable vertices.
    offset_px: f32,
    /// The sideways ease's offset: right, on the whole cursor.
    dx_px: f32 = 0,
    scissor: c.D3D11_RECT,

    /// The cursor riding a sideways ease drawn under `rect` (the text area's
    /// rows across the grid's visible columns, `grid_left_px` its column 0):
    /// moved with the committed rows and cut to their clip. Null when the
    /// cursor is outside the text area and stays where it is.
    fn sideways(
        hease: *const GridHEase,
        cursor_row: ?u32,
        cursor_verts: []const Vertex,
        rect: c.D3D11_RECT,
        grid_left_px: i32,
    ) ?CursorEase {
        const row = cursor_row orelse return null;
        if (cursor_verts.len == 0) return null;
        var left_px = cursor_verts[0].position[0];
        for (cursor_verts[1..]) |v| left_px = @min(left_px, v.position[0]);
        if (!render_pipeline_helpers.cursorRidesHEase(row, left_px, hease.ease.region, hease.ease.cell_w_px)) return null;
        const span = render_pipeline_helpers.hEasePassSpans(hease.passes, grid_left_px, rect.left, rect.right).new;
        var sc = rect;
        sc.left = span.x0;
        sc.right = span.x1;
        return .{ .offset_px = 0, .dx_px = @floatFromInt(hease.passes.new_dx_px), .scissor = sc };
    }
};

/// Redraw the content of the row the cursor sits on, so a cleared band gets
/// its text back. The cursor may belong to a layer, whose row lives in that
/// layer's own storage rather than the root's row set — under ext_multigrid
/// the root's row there is empty, so redrawing it would erase the text.
fn redrawCursorRowContent(
    g: *d3d11.Renderer,
    p: CursorOverlayParams,
    cursor_row: u32,
    cursor_ox: f32,
    cursor_oy: f32,
    layer_w: f32,
    layer_h: f32,
) !void {
    if (p.cursor_layer_row) |lr| {
        if (lr.mapping.slot == SLOT_NONE) return;
        const slot = p.pool.slotPtrConst(lr.mapping.slot);
        if (slot.verts.items.len == 0) return;
        _ = try ensureRowVBReadyFromSlot(g, p.row_vb_budget, p.layer_row_vb_retained_bytes, lr.rvb, lr.mapping, p.pool);
        const lvb = lr.rvb.vb orelse return error.CursorRowVertexBufferMissing;
        // Same offset drawSurfaceLayers applies: a shift hint moved these
        // vertices between rows without rewriting them.
        try g.setLayerTransform(cursor_ox, cursor_oy + slotRowShiftPx(slot, lr.row, p.row_h_px), layer_w, layer_h);
        try g.drawVB(lvb, slot.verts.items.len);
        return;
    }
    if (cursor_row >= p.row_vbs.len or cursor_row >= p.row_map.len) return;
    const rvb = &p.row_vbs[cursor_row];
    const mapping = p.row_map[cursor_row];
    const slot_verts_len: usize = if (mapping.slot != SLOT_NONE) p.pool.slotPtrConst(mapping.slot).verts.items.len else 0;
    if (rvb.vb) |row_vb| {
        if (slot_verts_len > 0) {
            // A scroll moves a row's pixels with a GPU copy and its buffer
            // with shiftRowVBs, leaving the vertices inside built for the row
            // they were generated at. The row draw pays for that by offsetting
            // the viewport (drawSurfaceRowsVBFromSlots), and the layer branch
            // above by cursor_layer_row_dy_px. This branch did not: under this
            // row's scissor the stale vertices landed nowhere, so the band the
            // erase above cleared stayed empty -- the whole row blank, but only
            // once something had scrolled.
            const origin_row: i32 = @intCast(p.pool.slotPtrConst(mapping.slot).origin_row);
            const row_dy: f32 = @floatFromInt((@as(i32, @intCast(cursor_row)) - origin_row) * p.row_h_px);
            try g.setLayerTransform(0, row_dy, layer_w, layer_h);
            try g.drawVB(row_vb, slot_verts_len);
        }
    } else if (slot_verts_len > 0) {
        return error.CursorRowVertexBufferMissing;
    }
}

pub fn drawCursorOverlay(g: *d3d11.Renderer, p: CursorOverlayParams) !void {
    const log_enabled = applog.isEnabled();

    if (p.cursor_verts.len == 0) {
        // No cursor verts — clear tracking.
        p.last_painted_cursor_row.* = null;
        if (log_enabled) applog.appLog("[cursor-overlay] no cursor verts\n", .{});
        return;
    }

    if (p.row_h_px <= 0) return;

    // 1. Upload cursor verts to VB.
    const need_bytes: usize = p.cursor_verts.len * @sizeOf(Vertex);
    try g.ensureExternalVertexBuffer(p.cursor_vb, p.cursor_vb_bytes, need_bytes);
    const vb = p.cursor_vb.* orelse return error.CursorVertexBufferMissing;
    try g.uploadVertsToVB(vb, p.cursor_verts);

    // 2. Resolve cursor row: use explicit value or compute from vertex
    // positions, which are grid-local pixels with y down.
    const cursor_row: u32 = p.cursor_row orelse cursorRowFromVerts(p.cursor_verts, p.row_h_px);

    // Core cursor and row vertices are grid-local pixels against the surface's
    // content extent. drawClearRow() pins the identity transform, so this is
    // re-applied before every core-vertex draw below. The cursor may belong to
    // a layer, whose own origin places it.
    const layer_w: f32 = @floatFromInt(p.content_width);
    const layer_h: f32 = @floatFromInt(p.content_height);
    const cursor_ox = p.cursor_layer_origin_x_px;
    const cursor_oy = p.cursor_layer_origin_y_px;

    // 3. Set scissor to cursor row. cursor_row is grid-local to the cursor's
    // layer, so the layer's own origin places it on the surface.
    // Bounded by the cursor's own layer: the blink-off erase below clears
    // the whole scissor, and a full-width one wiped a vertical-split
    // neighbour's row.
    const layer_top_px: i32 = @intFromFloat(@floor(cursor_oy));
    if (p.rs_set_sc_fn) |f| {
        var sc = render_pipeline_helpers.cursorRowScissor(
            c.D3D11_RECT,
            p.x_offset,
            p.y_offset,
            p.content_right,
            @intFromFloat(@floor(cursor_ox)),
            layer_top_px,
            p.cursor_layer_w_px,
            cursor_row,
            p.row_h_px,
        );
        // A layer with no columns on the surface shows no cursor.
        if (sc.right <= sc.left) {
            p.last_painted_cursor_row.* = null;
            return;
        }
        f(p.ctx_ptr, 1, &sc);
    }

    // 4. Erase the previous cursor overlay, then draw the new one.
    // Both drivers now claim the cursor's rows into the redraw set, so the
    // stale overlay is gone before this runs and the two branches left are the
    // whole policy: the row was already redrawn, or it was not and blink-off
    // has to redraw its content to erase the cursor.
    const shown = render_pipeline_helpers.cursorVertsForFrame(Vertex, p.cursor_verts, p.blink_visible);
    if (p.row_already_redrawn) {
        if (shown.len != 0) {
            if (log_enabled) applog.appLog("[cursor-overlay] row already redrawn, draw cursor row={d}\n", .{cursor_row});
            // An eased layer redrew every row, so only the eased cursor itself
            // is owed, under the region's scissor.
            var ease_px: f32 = 0;
            var ease_dx_px: f32 = 0;
            if (p.cursor_ease) |e| {
                ease_px = e.offset_px;
                ease_dx_px = e.dx_px;
                if (p.rs_set_sc_fn) |f| {
                    var sc = e.scissor;
                    f(p.ctx_ptr, 1, &sc);
                }
            }
            try g.setLayerTransformScrolled(cursor_ox + ease_dx_px, cursor_oy, layer_w, layer_h, ease_px);
            try g.drawVB(vb, shown.len);
        } else if (log_enabled) {
            applog.appLog("[cursor-overlay] row already redrawn, blink off row={d}\n", .{cursor_row});
        }
    } else if (shown.len != 0) {
        if (log_enabled) applog.appLog("[cursor-overlay] draw cursor row={d} verts={d}\n", .{ cursor_row, shown.len });
        try g.setLayerTransform(cursor_ox, cursor_oy, layer_w, layer_h);
        try g.drawVB(vb, shown.len);
    } else {
        if (log_enabled) applog.appLog("[cursor-overlay] blink off, redraw row={d}\n", .{cursor_row});
        // The core represents a genuinely empty row with an empty vertex list.
        // Redrawing that list is a no-op, so first overwrite the scissored row
        // with the default background to erase the previously composited cursor.
        try g.drawClearRow();
        try redrawCursorRowContent(g, p, cursor_row, cursor_ox, cursor_oy, layer_w, layer_h);
    }

    // 5. Update tracking for scroll ghost erasure.
    if (shown.len != 0) {
        p.last_painted_cursor_row.* = cursor_row;
    } else {
        p.last_painted_cursor_row.* = null;
    }
}

/// A paint's retained-back damage, built the same way by both drivers:
/// reserved up front, row runs as spans, then single rects, clamped to the
/// back buffer and compacted. A rect that cannot be added makes the frame
/// present in full (`full`) rather than let a truncated list consume dirty
/// state. What an EMPTY list means is the present gate's question, not this.
pub const PresentRectBuilder = struct {
    list: *std.ArrayListUnmanaged(c.RECT),
    alloc: std.mem.Allocator,
    full: bool = false,

    pub fn begin(list: *std.ArrayListUnmanaged(c.RECT), alloc: std.mem.Allocator, capacity: usize) PresentRectBuilder {
        list.clearRetainingCapacity();
        var b: PresentRectBuilder = .{ .list = list, .alloc = alloc };
        list.ensureTotalCapacity(alloc, capacity) catch {
            b.full = true;
        };
        return b;
    }

    pub fn add(self: *PresentRectBuilder, rect: c.RECT) void {
        if (self.full) return;
        self.list.append(self.alloc, rect) catch {
            self.full = true;
        };
    }

    pub fn addOpt(self: *PresentRectBuilder, rect: ?c.RECT) void {
        if (rect) |r| self.add(r);
    }

    /// One span per run of consecutive rows (rowSpanRects).
    pub fn addRowSpans(self: *PresentRectBuilder, rows: []const u32, y_offset: i32, right: i32, row_h_px: i32) void {
        if (self.full or rows.len == 0) return;
        self.list.ensureUnusedCapacity(self.alloc, rows.len) catch {
            self.full = true;
            return;
        };
        self.list.items.len += render_pipeline_helpers.rowSpanRects(c.RECT, rows, y_offset, right, row_h_px, self.list.unusedCapacitySlice());
    }

    /// Drop what lies past the back buffer: a rect that clamps to EMPTY inside
    /// the presenter marks every swapchain buffer fully damaged
    /// (BackDamage.clampRect), and producers name rows past it after a shrink.
    pub fn clamp(self: *PresentRectBuilder, width: u32, height: u32) void {
        if (self.list.items.len == 0) return;
        self.list.items.len = render_pipeline_helpers.clampPresentRects(c.RECT, self.list.items, @intCast(width), @intCast(height));
    }

    /// Clamp, then compact in place: O(n log n) sort plus a linear safe-union
    /// pass (an all-pairs scan reached O(rows^2) for alternating dirty rows).
    pub fn finish(self: *PresentRectBuilder, width: u32, height: u32) void {
        self.clamp(width, height);
        if (self.list.items.len > 1) {
            self.list.items.len = render_pipeline_helpers.compactDamageRects(c.RECT, self.list.items);
        }
    }
};

/// Draw the bars' quads into the frame that is presented. The caller has
/// captured the underlay of every bar in `scrollbar_verts`
/// (Renderer.captureScrollbarUnderlay).
pub fn drawScrollbarOverlayOverUnderlay(
    g: *d3d11.Renderer,
    vb_ptr: *?*c.ID3D11Buffer,
    vb_bytes_ptr: *usize,
    scrollbar_verts: []const Vertex,
) !void {
    // With window chains the frame presented is the window stage's copy:
    // the bar goes over the window results there, and back_tex stays clean
    // (the copy is made afresh from it every row frame).
    const on_composite = g.window_chain_count != 0 and g.bindWindowCompositeTarget();
    defer if (on_composite) g.bindBackTarget();
    try drawScrollbarOverlay(g, vb_ptr, vb_bytes_ptr, scrollbar_verts);
}

pub fn drawScrollbarOverlay(
    g: *d3d11.Renderer,
    vb_ptr: *?*c.ID3D11Buffer,
    vb_bytes_ptr: *usize,
    scrollbar_verts: []const Vertex,
) !void {
    if (scrollbar_verts.len == 0) return;
    g.setFullViewport();
    const need_bytes = scrollbar_verts.len * @sizeOf(Vertex);
    try g.ensureExternalVertexBuffer(vb_ptr, vb_bytes_ptr, need_bytes);
    const vb = vb_ptr.* orelse return error.ScrollbarVertexBufferMissing;
    try g.uploadVertsToVB(vb, scrollbar_verts);
    // Scrollbar geometry is built in clip space by this frontend.
    try g.setLayerTransform(0, 0, 0, 0);
    try g.drawVB(vb, scrollbar_verts.len);
}

const BloomRowsContext = struct {
    row_map: []const RowMapping,
    pool: *const SlotPool,
    row_vbs: []const RowVB,
    row_h_px: i32,
    layer_row_h_px: i32,
    /// Non-root layers extracted after the root rows: the pinned set the
    /// frame drew them from, and the full layer list, root first.
    layers: []const SurfaceLayer = &.{},
    layer_src: ?LayerFrameSource = null,
    /// Cursor vertices are grid-local; drawBloomPasses draws them right after
    /// this callback with the transform it leaves bound.
    cursor_layer_origin: [2]f32 = .{ 0, 0 },
    /// The root's smooth-scroll offset, so its glow follows its text.
    root_ease_offset_px: f32 = 0,
    /// Split islands: grid 1 extracted in its pieces, where they are drawn.
    split: ?SplitDraw = null,
};

/// Grid 1's glow under split islands: each piece's rows extracted where the
/// frame drew them (RootPiece), cut to the piece's cells at the extract's
/// half resolution, so a statusline or the cmdline glows in place and the
/// rows under the windows add nothing. Leaves the extract's whole scissor
/// bound. False when a transform could not be bound.
fn drawBloomSplitRoot(
    ctx: *const BloomRowsContext,
    split: SplitDraw,
    g: *d3d11.Renderer,
    d3d_ctx: *c.ID3D11DeviceContext,
    viewport_x: f32,
    viewport_y: f32,
    extent_w_px: f32,
    extent_h_px: f32,
) bool {
    const set_sc = d3d_ctx.*.lpVtbl.*.RSSetScissorRects orelse return true;
    for (split.prepared.pieceSlice()) |p| {
        var sc: c.D3D11_RECT = .{
            .left = @intFromFloat(@floor(viewport_x + @as(f32, @floatFromInt(p.cells.x)) / 2.0)),
            .top = @intFromFloat(@floor(viewport_y + @as(f32, @floatFromInt(p.cells.y)) / 2.0)),
            .right = @intFromFloat(@ceil(viewport_x + @as(f32, @floatFromInt(p.cells.right())) / 2.0)),
            .bottom = @intFromFloat(@ceil(viewport_y + @as(f32, @floatFromInt(p.cells.bottom())) / 2.0)),
        };
        set_sc(d3d_ctx, 1, &sc);
        var row = p.row;
        while (row < p.row + p.rows) : (row += 1) {
            if (row >= ctx.row_map.len or row >= ctx.row_vbs.len) break;
            const mapping = ctx.row_map[row];
            if (mapping.slot == SLOT_NONE) continue;
            const vb = ctx.row_vbs[row].vb orelse continue;
            const slot = ctx.pool.slotPtrConst(mapping.slot);
            if (slot.verts.items.len == 0) continue;
            const row_dy = slotRowShiftPx(slot, row, ctx.row_h_px);
            g.setLayerTransform(@floatFromInt(p.dx), @as(f32, @floatFromInt(p.dy)) + row_dy, extent_w_px, extent_h_px) catch return false;
            g.drawVB(vb, slot.verts.items.len) catch return false;
        }
    }
    // The extract's own scissor (drawBloomPasses), for the layers and the
    // cursor drawn after.
    var whole: c.D3D11_RECT = .{
        .left = @intFromFloat(viewport_x),
        .top = @intFromFloat(viewport_y),
        .right = @intFromFloat(@ceil(viewport_x + extent_w_px / 2.0)),
        .bottom = @intFromFloat(@ceil(viewport_y + extent_h_px / 2.0)),
    };
    set_sc(d3d_ctx, 1, &whole);
    return true;
}

/// False when a transform could not be bound, so the extract is missing rows
/// and the frame may not be presented.
fn drawBloomRowBuffers(
    opaque_ctx: ?*const anyopaque,
    g: *d3d11.Renderer,
    d3d_ctx: *c.ID3D11DeviceContext,
    viewport_x: f32,
    viewport_y: f32,
    viewport_w: f32,
    viewport_h: f32,
) bool {
    const ctx: *const BloomRowsContext = @ptrCast(@alignCast(opaque_ctx orelse return true));
    const set_viewport = d3d_ctx.*.lpVtbl.*.RSSetViewports orelse return true;

    // The extract target is half resolution, so the viewport handed in is half
    // the surface's while core vertices stay in full-resolution surface pixels.
    // Binding the FULL-resolution extent against that half-size viewport is
    // what scales them down by 2 (NDC is viewport relative): a vertex at
    // surface pixel p lands at extract pixel viewport_origin + p / 2. Binding
    // the half extent instead would make the mapping one-to-one and push
    // everything past half the surface outside the extract target.
    const extent_w_px = viewport_w * 2.0;
    const extent_h_px = viewport_h * 2.0;

    if (ctx.split) |split| {
        if (!drawBloomSplitRoot(ctx, split, g, d3d_ctx, viewport_x, viewport_y, extent_w_px, extent_h_px)) return false;
    } else for (ctx.row_map, 0..) |mapping, row_index| {
        if (row_index >= ctx.row_vbs.len or mapping.slot == SLOT_NONE) continue;
        const vb = ctx.row_vbs[row_index].vb orelse continue;
        const slot = ctx.pool.slotPtrConst(mapping.slot);
        if (slot.verts.items.len == 0) continue;

        const row_shift = render_pipeline_helpers.rootRowShift(slotRowShiftPx(slot, row_index, ctx.row_h_px), ctx.root_ease_offset_px != 0);
        var viewport: c.D3D11_VIEWPORT = .{
            .TopLeftX = viewport_x,
            // The shift is a full-resolution pixel distance, but the viewport
            // origin is in half-resolution extract pixels, hence the halving.
            .TopLeftY = viewport_y + row_shift.viewport_dy_px / 2.0,
            .Width = viewport_w,
            .Height = viewport_h,
            .MinDepth = 0,
            .MaxDepth = 1,
        };
        set_viewport(d3d_ctx, 1, &viewport);
        // Core row vertices are grid-local pixels against this viewport.
        g.setLayerTransformScrolled(0, row_shift.transform_dy_px, extent_w_px, extent_h_px, ctx.root_ease_offset_px) catch return false;
        g.drawVB(vb, slot.verts.items.len) catch return false;
    }

    // drawBloomPasses draws the cursor after this callback using the base
    // extract viewport, so do not leave the final row's scroll offset active.
    var base_viewport: c.D3D11_VIEWPORT = .{
        .TopLeftX = viewport_x,
        .TopLeftY = viewport_y,
        .Width = viewport_w,
        .Height = viewport_h,
        .MinDepth = 0,
        .MaxDepth = 1,
    };
    set_viewport(d3d_ctx, 1, &base_viewport);

    // Split islands: no layer glows past grid 1's mapped bottom, where the
    // frame cut it (LayerRowDrawCtx.bottom_px); the cursor after keeps it.
    if (ctx.split) |split| {
        if (d3d_ctx.*.lpVtbl.*.RSSetScissorRects) |set_sc| {
            var sc: c.D3D11_RECT = .{
                .left = @intFromFloat(viewport_x),
                .top = @intFromFloat(viewport_y),
                .right = @intFromFloat(@ceil(viewport_x + viewport_w)),
                .bottom = @intFromFloat(@ceil(viewport_y + @as(f32, @floatFromInt(split.prepared.root_bottom)) / 2.0)),
            };
            set_sc(d3d_ctx, 1, &sc);
        }
    }

    // Non-root layers glow too: under ext_multigrid the root grid holds only
    // chrome, so extracting root rows alone leaves the whole buffer unlit.
    // Same rows, same row-shift offset as drawSurfaceLayers, with each
    // layer's origin carried by the layer transform instead of the viewport.
    if (ctx.layer_src) |src| {
        if (ctx.layers.len > 1) {
            for (ctx.layers[1..]) |layer| {
                const state = src.paint.layerState(layer.grid_id) orelse continue;
                const rows = src.rows(layer);
                const origin_x: f32 = @floatFromInt(layer.x_px);
                const origin_y: f32 = @floatFromInt(layer.y_px);
                // Pass 0 attenuates what the layers below already extracted by
                // this layer's background coverage, pass 1 adds this layer's
                // own light. Back to front over the layer list, which is the
                // screen order the extract pass otherwise has no way to honour.
                var pass: u8 = 0;
                while (pass < 2) : (pass += 1) {
                    if (!g.setBloomOccludePass(d3d_ctx, pass == 0)) continue;
                    for (rows, 0..) |mapping, ri| {
                        if (ri >= state.row_vbs.items.len or mapping.slot == SLOT_NONE) continue;
                        const slot = src.pool.slotPtrConst(mapping.slot);
                        if (slot.verts.items.len == 0) continue;
                        // Only a buffer holding this row's current vertices is
                        // safe to draw: the layer pass skips a row whose upload
                        // failed and leaves it behind.
                        const rvb = state.row_vbs.items[ri];
                        if (rvb.uploaded_slot != mapping.slot or rvb.uploaded_ver != slot.ver) continue;
                        const vb = rvb.vb orelse continue;
                        const row_dy = slotRowShiftPx(slot, ri, layer.rowHeightPx(ctx.layer_row_h_px));
                        // Glow follows the text through a smooth scroll.
                        const ease_px: f32 = if (state.ease.easing) state.ease.offset_px else 0;
                        g.setLayerTransformScrolled(origin_x, origin_y + row_dy, extent_w_px, extent_h_px, ease_px) catch return false;
                        g.drawVB(vb, slot.verts.items.len) catch return false;
                    }
                }
            }
        }
    }
    // drawBloomPasses draws the cursor after this callback, in its layer's
    // space as the main pass does; it used to be left at the surface origin,
    // so a cursor in a split or float glowed away from where it was drawn.
    g.setLayerTransform(ctx.cursor_layer_origin[0], ctx.cursor_layer_origin[1], extent_w_px, extent_h_px) catch return false;
    return true;
}

/// Release the snapshot a paint took with `acquireForPaint`, once, from the
/// paint's `defer`. Returns whether the window has to be invalidated again
/// for dirty state that accumulated while it painted. A failed paint with an
/// armed retry wake defers that, or the release would defeat the backoff; a
/// successful atlas-reset transaction repaints every surface itself, and a
/// failed one intentionally keeps the previous frame frozen, so neither may
/// start a WM_PAINT loop here.
pub fn releasePaintSnapshot(
    tbs: *TripleBufferedSurface,
    snapshot: PaintSnapshot,
    retry: *const PaintRetryState,
    atlas_reset_active: bool,
) bool {
    var layers = snapshot.layers;
    layers.deinit();
    const needs_reinvalidate = tbs.releaseFromPaint(snapshot.committed_index, snapshot.cursor_index);
    return retry.shouldInvalidateAfterRelease(needs_reinvalidate) and !atlas_reset_active;
}

/// What every paint that produced no frame owes before it returns: the next
/// paint of this surface is a full one, and the retry clock advances. Returns
/// the wake to arm, if the retry state issued one.
///
/// A lost device gets no retry ticket: device recovery repaints every surface
/// when it completes, and a paint retry armed against a lost device only
/// fires into the recovery gate. The external driver used to arm one anyway;
/// the main driver never did.
///
/// `app.mu` must be free: the surface flag is taken under it, then the TBS
/// flag under rotation_mu. Lock order is app.mu before rotation_mu; nothing
/// may take app.mu while holding rotation_mu.
pub fn failSurfacePaint(
    app: *App,
    ws: *WindowSurface,
    device_lost: bool,
) ?PaintRetryState.Ticket {
    requestSurfaceFullPaint(app, ws);
    if (device_lost) return null;
    return ws.paint_retry.fail();
}

/// Make the next paint of `ws` a full one. `app.mu` must be free: the surface
/// flag is taken under it, then the TBS flag under rotation_mu. Lock order is
/// app.mu before rotation_mu; nothing may take app.mu while holding
/// rotation_mu.
pub fn requestSurfaceFullPaint(app: *App, ws: *WindowSurface) void {
    app.mu.lockUncancelable(core.clock.io());
    ws.surface.paint_full = true;
    app.mu.unlock(core.clock.io());
    ws.tbs.requestFullPaint();
}

/// Make the main window's next paint a full one. `app.mu` held. The row-mode
/// damage list goes with it: a full paint covers every rect it held.
pub fn requestMainFullPaintLocked(app: *App) void {
    app.surf.surface.paint_full = true;
    app.paint_rects.clearRetainingCapacity();
}

/// requestMainFullPaintLocked under `app.mu`.
pub fn requestMainFullPaint(app: *App) void {
    app.mu.lockUncancelable(core.clock.io());
    defer app.mu.unlock(core.clock.io());
    requestMainFullPaintLocked(app);
}

/// What a surface owns across paints and lends to one row frame: its row VB
/// array (already sized for the committed row count), its cursor VB, and the
/// two facts the next paint reads back to place the remembered cursor row.
pub const RowFrameSurface = struct {
    row_vbs: []RowVB,
    row_vb_retained_bytes: *usize,
    layer_row_vb_retained_bytes: *usize,
    pool: *const SlotPool,
    cursor_vb: *?*c.ID3D11Buffer,
    cursor_vb_bytes: *usize,
    last_painted_cursor_row: *?u32,
    last_painted_cursor_grid: *i64,
};

pub const RowFrameGlow = struct {
    intensity: f32,
    radius_scale: f32,
    /// The cursor blooms only while it is drawn.
    cursor_visible: bool,
};

/// Everything one row frame needs that the caller settled before it: the
/// committed set, the redraw set, the cursor, and the viewport the rows are
/// drawn into.
pub const RowFrameInput = struct {
    /// The grid this surface's root layer draws; a cursor on it is placed by
    /// the root's transform, any other by its layer's.
    root_grid_id: i64,
    layers: []const SurfaceLayer,
    /// The pinned set's layer rows and their paint state. Null when the
    /// surface places no layers.
    layer_src: ?LayerFrameSource = null,
    row_map: []const RowMapping,
    rows_to_draw: []const u32,
    cursor_verts: []const Vertex,
    /// The row the cursor callback named, grid-local to `cursor_grid`. Null
    /// when the callback carried no cursor.
    cursor_row: ?u32,
    cursor_grid: i64,
    /// The rows the overlay would otherwise erase: where the previous cursor
    /// was baked into back_tex, and where this one lands. Both grid-local to
    /// the cursor's own grid.
    cursor_erase_rows: [2]?u32,
    cursor_layer_origin: [2]f32,
    blink_visible: bool,
    force_full_rows: bool,
    glow: ?RowFrameGlow,
    draw_params: RowModeDrawParams,
    log_enabled: bool,
};

pub const RowFrameOutcome = struct {
    rows: RowModeDrawResult = .{},
    layers: LayerDrawOutcome = .{},
    cursor_overlay_failed: bool = false,
    /// The bloom extract could not bind a transform, so the glow it
    /// composited is missing rows.
    bloom_failed: bool = false,
    /// The row pass hit the physical VB budget. Nothing after it ran, so the
    /// layer damage taken for the frame was never paid for; the caller hands
    /// it back and reports the budget to the core.
    row_vb_budget_exceeded: bool = false,

    /// A frame that must not be presented: rows missing from back_tex, a
    /// cursor that never landed, or a glow missing rows.
    pub fn incomplete(self: RowFrameOutcome) bool {
        return self.rows.metrics.failed_rows != 0 or self.layers.incomplete() or
            self.cursor_overlay_failed or self.bloom_failed;
    }
};

/// Every root row from the pinned set, without the cursor: an eased region
/// under one scissor at the ease offset, with the rows it retained, as
/// drawRowModeSetupAndRowsFromSlots does. The target's origin is
/// (`shift_x_px`, `shift_y_px`) of the surface, which the bound viewport is
/// moved by and the scissors here follow. False when a row could not be
/// drawn. Leaves the scissor and transform of its last draw.
fn drawRootRowsWhole(
    g: *d3d11.Renderer,
    surface: RowFrameSurface,
    in: RowFrameInput,
    ctx: *c.ID3D11DeviceContext,
    sc_fn: RSSetScissorRectsFn,
    shift_x_px: i32,
    shift_y_px: i32,
    vp_w: f32,
    vp_h: f32,
) bool {
    const p = in.draw_params;
    var ok = true;
    const left = p.x_offset - shift_x_px;
    const right = p.content_right - shift_x_px;
    const top = p.y_offset - shift_y_px;
    // Split islands: grid 1 in its pieces, where the frame drew them.
    if (p.split) |split| {
        for (split.prepared.pieceSlice()) |piece| {
            var sc: c.D3D11_RECT = .{
                .left = left + piece.cells.x,
                .top = top + piece.cells.y,
                .right = left + piece.cells.right(),
                .bottom = top + piece.cells.bottom(),
            };
            sc_fn(ctx, 1, &sc);
            const end = @min(piece.row + piece.rows, @min(in.row_map.len, surface.row_vbs.len));
            var ri: usize = piece.row;
            while (ri < end) : (ri += 1) {
                drawBelowRow(g, &surface.row_vbs[ri], in.row_map[ri], surface.pool, ri, p.layer_origin_x_px + @as(f32, @floatFromInt(piece.dx)), p.layer_origin_y_px + @as(f32, @floatFromInt(piece.dy)), p.row_h_px, vp_w, vp_h, null) catch {
                    ok = false;
                };
            }
        }
        // The run-on strips, as the frame drew them (drawSplitRootRows), in
        // the viewport's px like the rows.
        for (split.prepared.stripSlice()) |s| {
            var sc: c.D3D11_RECT = .{ .left = left + s.rect.x, .top = top + s.rect.y, .right = left + s.rect.right(), .bottom = top + s.rect.bottom() };
            sc_fn(ctx, 1, &sc);
            g.drawStripRect(@floatFromInt(s.rect.x), @floatFromInt(s.rect.y), @floatFromInt(s.rect.right()), @floatFromInt(s.rect.bottom()), vp_w, vp_h, s.color) catch {
                ok = false;
            };
        }
        return ok;
    }
    const root_region: [2]u32 = if (p.root_ease) |e| e.region(in.row_map.len) else .{ 0, 0 };
    const root_n = @min(in.row_map.len, surface.row_vbs.len);
    const h_rows: [2]u32 = if (p.root_hease) |e| e.regionRows(root_n) else .{ 0, 0 };
    if (h_rows[1] > h_rows[0]) {
        var rect = rootRowsRect(p, h_rows);
        rect.left -= shift_x_px;
        rect.right -= shift_x_px;
        rect.top -= shift_y_px;
        rect.bottom -= shift_y_px;
        const eased = drawHEasedRegion(g, .{
            .hease = p.root_hease.?,
            .rows = in.row_map,
            .row_vbs = surface.row_vbs,
            .pool = surface.pool,
            .upload = null,
            .origin_x = p.layer_origin_x_px,
            .origin_y = p.layer_origin_y_px,
            .vp_w = vp_w,
            .vp_h = vp_h,
            .row_h_px = p.row_h_px,
            .rect = rect,
            .grid_left_px = left + @as(i32, @intFromFloat(p.layer_origin_x_px)),
            .clear = false,
            .ctx = ctx,
            .sc_fn = sc_fn,
        }, h_rows[0], h_rows[1]);
        if (eased.failed != 0) ok = false;
    }
    for (0..root_n) |ri| {
        if (ri >= root_region[0] and ri < root_region[1]) continue;
        if (ri >= h_rows[0] and ri < h_rows[1]) continue;
        const band = rootRowBandPx(@intCast(ri), in.row_map.len, p.row_h_px, p.root_extent_h_px);
        var sc: c.D3D11_RECT = .{ .left = left, .top = top + band[0], .right = right, .bottom = top + band[1] };
        if (sc.bottom <= sc.top) continue;
        sc_fn(ctx, 1, &sc);
        drawBelowRow(g, &surface.row_vbs[ri], in.row_map[ri], surface.pool, ri, p.layer_origin_x_px, p.layer_origin_y_px, p.row_h_px, vp_w, vp_h, null) catch {
            ok = false;
        };
    }
    if (root_region[1] > root_region[0]) {
        const e = p.root_ease.?;
        var sc: c.D3D11_RECT = .{
            .left = left,
            .top = top + @as(i32, @intCast(root_region[0])) * p.row_h_px,
            .right = right,
            .bottom = top + @as(i32, @intCast(root_region[1])) * p.row_h_px,
        };
        sc_fn(ctx, 1, &sc);
        for (root_region[0]..@min(root_region[1], root_n)) |ri| {
            drawBelowRow(g, &surface.row_vbs[ri], in.row_map[ri], surface.pool, ri, p.layer_origin_x_px, p.layer_origin_y_px, p.row_h_px, vp_w, vp_h, e.offset_px) catch {
                ok = false;
            };
        }
        if (e.drawRetained(g, p.layer_origin_x_px, p.layer_origin_y_px, vp_w, vp_h, p.row_h_px) != 0) ok = false;
    }
    return ok;
}

/// iBelowFloats (Renderer.beginBelowFloats): every root row and every row of
/// each layer that is not a win_float_pos float, without the cursor, at the
/// same scroll-ease offsets the normal pass drew. Reads the pinned set only:
/// the frame's plan, bands, draw counts, row buffers and their budget stay
/// the normal pass's (a row whose own buffer is not current is drawn from
/// the renderer's scratch buffer). Any failure leaves the target unbound.
fn drawBelowFloats(
    g: *d3d11.Renderer,
    surface: RowFrameSurface,
    in: RowFrameInput,
    ctx_ptr: ?*c.ID3D11DeviceContext,
    rs_set_sc_fn: ?RSSetScissorRectsFn,
    layer_row_h_px: i32,
    cell_w_px: i32,
) void {
    const p = in.draw_params;
    const sc_fn = rs_set_sc_fn orelse return;
    const ctx = ctx_ptr orelse return;
    if (p.row_h_px <= 0) return;
    const content: c.D3D11_RECT = .{
        .left = p.x_offset,
        .top = p.y_offset,
        .right = p.content_right,
        .bottom = p.y_offset + @as(i32, @intCast(p.content_height)),
    };
    if (!g.beginBelowFloats(content)) return;
    var ok = true;
    defer g.endBelowFloats(ok);
    const vp_w: f32 = @floatFromInt(rowModeViewportWidth(g, p));
    const vp_h: f32 = @floatFromInt(p.content_height);

    if (!drawRootRowsWhole(g, surface, in, ctx, sc_fn, 0, 0, vp_w, vp_h)) ok = false;

    if (in.layer_src) |src| if (in.layers.len > 1 and layer_row_h_px > 0) for (in.layers[1..]) |layer| {
        if (layer.isWinFloat()) continue;
        const d = LayerRowDrawCtx{
            .layer = layer,
            .layer_w_px = layer.widthPx(cell_w_px),
            .origin_x = @floatFromInt(layer.x_px),
            .origin_y = @floatFromInt(layer.y_px),
            .base_vp = .{ .x = 0, .y = 0, .w = vp_w, .h = vp_h },
            .x_offset = p.x_offset,
            .y_offset = p.y_offset,
            .content_right = p.content_right,
            .row_h_px = layer.rowHeightPx(layer_row_h_px),
            .ctx_ptr = ctx,
            .rs_set_sc_fn = sc_fn,
        };
        if (!drawLayerWhole(g, src, d, null)) ok = false;
    };
    g.setLayerTransform(0, 0, vp_w, vp_h) catch {
        ok = false;
    };
}

/// Every row of `d.layer` from the pinned set, at the same scroll-ease
/// offsets the normal pass drew, each under its own scissor cut to `clip`
/// when given. Reads only the pinned set; a row whose own buffer is not
/// current is drawn from the renderer's scratch buffer (drawBelowRow).
/// False when a row could not be drawn. Leaves the scissor and transform
/// of its last draw.
fn drawLayerWhole(g: *d3d11.Renderer, src: LayerFrameSource, d: LayerRowDrawCtx, clip: ?c.D3D11_RECT) bool {
    const layer = d.layer;
    const sc_fn = d.rs_set_sc_fn orelse return false;
    const ctx = d.ctx_ptr orelse return false;
    const vp_w = d.base_vp.w;
    const vp_h = d.base_vp.h;
    var ok = true;
    const state = src.paint.layerState(layer.grid_id) orelse return ok;
    const rows = src.rows(layer);
    const row_limit = @min(rows.len, state.row_vbs.items.len);
    const region = state.ease.region(row_limit);
    const h_rows = state.hEasedRows(row_limit);
    // A layer row overwrites its band with the bg first, as
    // drawLayerRowUnder does, so a translucent row does not blend over
    // the root beneath it.
    for (0..row_limit) |ri| {
        if (ri >= region[0] and ri < region[1]) continue;
        if (ri >= h_rows[0] and ri < h_rows[1]) continue;
        var sc = clipScissor(layerRowsScissor(d, @intCast(ri), @as(u32, @intCast(ri)) + 1), clip) orelse continue;
        sc_fn(ctx, 1, &sc);
        const empty = rows[ri].slot == SLOT_NONE or src.pool.slotPtrConst(rows[ri].slot).verts.items.len == 0;
        if (render_pipeline_helpers.layerRowClearsFirst(.{
            .opacity = g.opacity,
            .blur_enabled = g.blur_enabled,
            .row_is_empty = empty,
            .easing = false,
            .layer_is_translucent = layer.is_translucent,
        })) g.drawClearRowOverwrite() catch {
            ok = false;
        };
        drawBelowRow(g, &state.row_vbs.items[ri], rows[ri], src.pool, ri, d.origin_x, d.origin_y, d.row_h_px, vp_w, vp_h, null) catch {
            ok = false;
        };
    }
    if (region[1] > region[0]) {
        if (clipScissor(layerRowsScissor(d, region[0], region[1]), clip)) |sc0| {
            var sc = sc0;
            sc_fn(ctx, 1, &sc);
            if (!layer.is_translucent) g.drawClearRowOverwrite() catch {
                ok = false;
            };
            for (region[0]..region[1]) |ri| {
                drawBelowRow(g, &state.row_vbs.items[ri], rows[ri], src.pool, ri, d.origin_x, d.origin_y, d.row_h_px, vp_w, vp_h, state.ease.offset_px) catch {
                    ok = false;
                };
            }
            if (state.ease.drawRetained(g, d.origin_x, d.origin_y, vp_w, vp_h, d.row_h_px) != 0) ok = false;
        }
    }
    if (h_rows[1] > h_rows[0]) {
        if (clipScissor(layerRowsScissor(d, h_rows[0], h_rows[1]), clip)) |rect| {
            const eased = drawHEasedRegion(g, .{
                .hease = &state.hease,
                .rows = rows,
                .row_vbs = state.row_vbs.items,
                .pool = src.pool,
                .upload = null,
                .origin_x = d.origin_x,
                .origin_y = d.origin_y,
                .vp_w = vp_w,
                .vp_h = vp_h,
                .row_h_px = d.row_h_px,
                .rect = rect,
                .grid_left_px = d.x_offset + layer.x_px,
                .clear = !layer.is_translucent,
                .ctx = ctx,
                .sc_fn = sc_fn,
            }, h_rows[0], h_rows[1]);
            if (eased.failed != 0) ok = false;
        }
    }
    return ok;
}

/// `sc` cut to `clip`, or null when nothing of it is left. No clip: `sc`.
fn clipScissor(sc: ?c.D3D11_RECT, clip: ?c.D3D11_RECT) ?c.D3D11_RECT {
    var r = sc orelse return null;
    const k = clip orelse return r;
    r.left = @max(r.left, k.left);
    r.top = @max(r.top, k.top);
    r.right = @min(r.right, k.right);
    r.bottom = @min(r.bottom, k.bottom);
    if (r.right <= r.left or r.bottom <= r.top) return null;
    return r;
}

/// One row of drawBelowFloats under the scissor the caller set: from the
/// row's own buffer when it holds this slot's current vertices, otherwise
/// from the renderer's scratch buffer. Never uploads into `rvb`.
fn drawBelowRow(
    g: *d3d11.Renderer,
    rvb: *const RowVB,
    mapping: RowMapping,
    pool: *const SlotPool,
    ri: usize,
    origin_x: f32,
    origin_y: f32,
    row_h_px: i32,
    vp_w: f32,
    vp_h: f32,
    ease_offset_px: ?f32,
) !void {
    if (mapping.slot == SLOT_NONE) return;
    const slot = pool.slotPtrConst(mapping.slot);
    const verts = slot.verts.items;
    if (verts.len == 0) return;
    const row_dy = slotRowShiftPx(slot, ri, row_h_px);
    try g.setLayerTransformScrolled(origin_x, origin_y + row_dy, vp_w, vp_h, ease_offset_px orelse 0);
    // Under a translucent surface the target holds the bg overwrite already;
    // the row's own bg quads blend over it as they do over back_tex's.
    if (rvb.vb) |vb| if (rvb.uploaded_slot == mapping.slot and rvb.uploaded_ver == slot.ver and rvb.vb_bytes >= verts.len * @sizeOf(Vertex)) {
        return g.drawVB(vb, verts.len);
    };
    try g.drawBelowFloatsVerts(verts);
}

/// One surface's row frame, root rows to bloom, in the order both paint
/// drivers used to run it separately: root rows, hosted layers, cursor
/// overlay, bloom. Snapshot, present rectangles, Present, and the chrome
/// around the content stay with the caller.
///
/// Rules this frame settles once, where the two drivers used to differ:
/// - The cursor's row is the one its callback named (`cursor_row`), never
///   re-derived from the vertices' pixels.
/// - A cursor on the root grid counts as redrawn when both of its rows are in
///   `rows_to_draw`, layers or not. Both drivers put them there, and the
///   overlay's erase branch double-blends a row that was already redrawn.
/// - Any row-pass failure ends the frame before the layers and the cursor;
///   the outcome refuses the present and the caller re-arms.
/// - `last_painted_cursor_grid` is recorded whether or not the overlay
///   succeeded, so a blink-off frame cannot leave the pair naming different
///   paints.
///
/// Every row it draws comes from the set the paint pinned, so no lock is held.
pub fn drawSurfaceRowFrame(
    g: *d3d11.Renderer,
    app: *App,
    surface: RowFrameSurface,
    in: RowFrameInput,
) RowFrameOutcome {
    var out = RowFrameOutcome{};
    const log_enabled = in.log_enabled;
    const row_h_px = in.draw_params.row_h_px;
    const layer_row_h_px = in.draw_params.layerRowHeightPx();
    const cell_w_px: i32 = @intCast(@max(1, app.cell_w_px));

    // planLayerFrame set this frame's bands only when it ran (layer_src).
    var root_params = in.draw_params;
    if (in.layer_src) |src| {
        root_params.damage_bands = src.paint.bands.items;
        root_params.root_origin_y_px = in.layers[0].y_px;
        root_params.split_restore = src.paint.split_restore.items;
    }
    out.rows = drawRowModeSetupAndRowsFromSlots(
        g,
        &app.row_vb_budget,
        surface.row_vb_retained_bytes,
        in.row_map,
        surface.pool,
        surface.row_vbs,
        in.rows_to_draw,
        root_params,
    ) catch |e| {
        out.row_vb_budget_exceeded = e == error.RowVBPhysicalBudgetExceeded;
        if (log_enabled) applog.appLog("drawRowModeSetupAndRowsFromSlots failed: {any}\n", .{e});
        out.rows.metrics.failed_rows = 1;
        return out;
    };
    if (out.rows.metrics.failed_rows != 0) return out;

    const cursor_on_root = in.cursor_grid == in.root_grid_id;

    // What row_already_redrawn promises drawCursorOverlay: this frame
    // repainted the cursor's OWN grid's row, so blink-on needs only the
    // cursor quad and blink-off needs nothing. planLayerFrame put a layer
    // cursor's rows into its bands; the root's went into rows_to_draw before
    // the frame. Read before drawSurfaceLayers' defer clears the plan.
    var cursor_row_redrawn = in.force_full_rows;
    if (!cursor_row_redrawn) {
        var claimed = true;
        for (in.cursor_erase_rows) |maybe_row| {
            const r = maybe_row orelse continue;
            if (cursor_on_root) {
                if (std.mem.indexOfScalar(u32, in.rows_to_draw, r) == null) claimed = false;
            } else if (in.layer_src) |src| {
                if (!layerRowDrawn(src.paint, in.cursor_grid, r)) claimed = false;
            } else claimed = false;
        }
        cursor_row_redrawn = claimed;
    }

    // Non-root layers on top of the root grid, before the cursor so the
    // cursor stays on top of everything.
    if (in.layer_src) |src| {
        out.layers = drawSurfaceLayers(
            g,
            src,
            in.layers,
            .{
                .x = @floatFromInt(in.draw_params.x_offset),
                .y = @floatFromInt(in.draw_params.y_offset),
                .w = @floatFromInt(rowModeViewportWidth(g, in.draw_params)),
                .h = @floatFromInt(in.draw_params.content_height),
            },
            in.draw_params.x_offset,
            in.draw_params.y_offset,
            in.draw_params.content_right,
            layer_row_h_px,
            cell_w_px,
            out.rows.ctx_ptr,
            out.rows.rs_set_sc_fn,
            log_enabled,
            if (in.draw_params.split) |s| in.draw_params.y_offset + s.prepared.root_bottom else std.math.maxInt(i32),
        );
        if (out.layers.budget_exceeded) out.row_vb_budget_exceeded = true;
    }

    if (!out.layers.incomplete()) drawBelowFloats(g, surface, in, out.rows.ctx_ptr, out.rows.rs_set_sc_fn, layer_row_h_px, cell_w_px);

    // Where this frame's eases drew each row, for the shader's iRowOffset:
    // the root's scroll region at its offset, then every eased layer's
    // region at the layer's rows, which wins where it covers the root.
    if (g.shader_wants_edit_inputs and row_h_px > 0) {
        const surface_cols: usize = @intCast(@max(1, @divFloor(@as(i64, rowModeViewportWidth(g, in.draw_params)), @as(i64, cell_w_px))));
        g.beginRowOffsets(surface_cols, in.row_map.len);
        if (in.draw_params.root_ease) |ease| {
            const r = ease.region(in.row_map.len);
            g.addRowOffset(0, @intCast(surface_cols), r[0], r[1], ease.offset_px);
        }
        if (in.layer_src) |src| {
            if (in.layers.len > 1) for (in.layers[1..]) |layer| {
                const state = src.paint.layerState(layer.grid_id) orelse continue;
                if (!state.ease.easing) continue;
                const r = state.ease.region(layer.rows);
                const top: i64 = @divFloor(@as(i64, layer.y_px), @as(i64, row_h_px));
                const left: i64 = @divFloor(@as(i64, layer.x_px), @as(i64, cell_w_px));
                g.addRowOffset(left, left + @as(i64, layer.cols), top + r[0], top + r[1], state.ease.offset_px);
            };
        }
    }

    // The cursor's own row in its layer. Blink-off redraws this instead of
    // the root's row, which is empty under ext_multigrid.
    var cursor_layer_row: ?LayerCursorRow = null;
    var cursor_layer_w_px: ?i32 = null;
    var cursor_ease: ?CursorEase = null;
    // The cursor's rows are its own grid's, in that grid's font.
    var cursor_row_h_px = row_h_px;
    // Under split islands a grid 1 cursor's row is bounded by the piece that
    // shows it (its origin already moved with it, planMainCursor), so its
    // erase never reaches the cards beside it.
    if (cursor_on_root) if (in.draw_params.split) |s| if (in.cursor_row) |r| if (s.pieceOf(r)) |p| {
        cursor_layer_w_px = p.cells.right() - p.dx;
    };
    if (cursor_on_root) {
        if (in.draw_params.root_ease) |ease| {
            const r = ease.region(in.row_map.len);
            if (r[1] > r[0]) cursor_ease = .{ .offset_px = ease.offset_px, .scissor = .{
                .left = in.draw_params.x_offset,
                .top = in.draw_params.y_offset + @as(i32, @intCast(r[0])) * row_h_px,
                .right = in.draw_params.content_right,
                .bottom = in.draw_params.y_offset + @as(i32, @intCast(r[1])) * row_h_px,
            } };
        } else if (in.draw_params.root_hease) |hease| {
            const r = hease.regionRows(@min(in.row_map.len, surface.row_vbs.len));
            if (r[1] > r[0]) cursor_ease = CursorEase.sideways(
                hease,
                in.cursor_row,
                in.cursor_verts,
                rootRowsRect(in.draw_params, r),
                in.draw_params.x_offset + @as(i32, @intFromFloat(in.draw_params.layer_origin_x_px)),
            );
        }
    } else {
        for (in.layers) |layer| {
            if (layer.grid_id != in.cursor_grid) continue;
            cursor_layer_w_px = layer.widthPx(cell_w_px);
            cursor_row_h_px = layer.rowHeightPx(layer_row_h_px);
            const src = in.layer_src orelse break;
            const state = src.paint.layerState(layer.grid_id) orelse break;
            const region_start, const region_end = state.ease.region(src.rows(layer).len);
            const h_rows = state.hEasedRows(@min(src.rows(layer).len, state.row_vbs.items.len));
            if (region_end > region_start or h_rows[1] > h_rows[0]) {
                const ctx: LayerRowDrawCtx = .{
                    .layer = layer,
                    .layer_w_px = cursor_layer_w_px.?,
                    .origin_x = 0,
                    .origin_y = 0,
                    .base_vp = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
                    .x_offset = in.draw_params.x_offset,
                    .y_offset = in.draw_params.y_offset,
                    .content_right = in.draw_params.content_right,
                    .row_h_px = cursor_row_h_px,
                    .ctx_ptr = null,
                    .rs_set_sc_fn = null,
                };
                if (region_end > region_start) {
                    if (layerRowsScissor(ctx, region_start, region_end)) |sc| {
                        cursor_ease = .{ .offset_px = state.ease.offset_px, .scissor = sc };
                    }
                } else if (layerRowsScissor(ctx, h_rows[0], h_rows[1])) |rect| {
                    cursor_ease = CursorEase.sideways(&state.hease, in.cursor_row, in.cursor_verts, rect, in.draw_params.x_offset + layer.x_px);
                }
            }
            const row = in.cursor_row orelse break;
            const rows = src.rows(layer);
            if (row < rows.len and row < state.row_vbs.items.len) {
                cursor_layer_row = .{ .row = row, .mapping = rows[row], .rvb = &state.row_vbs.items[row] };
            }
            break;
        }
    }

    drawCursorOverlay(g, .{
        .cursor_verts = in.cursor_verts,
        .cursor_row = in.cursor_row,
        .cursor_vb = surface.cursor_vb,
        .cursor_vb_bytes = surface.cursor_vb_bytes,
        .row_vbs = surface.row_vbs,
        .row_map = in.row_map,
        .pool = surface.pool,
        .blink_visible = in.blink_visible,
        .x_offset = in.draw_params.x_offset,
        .y_offset = in.draw_params.y_offset,
        .content_right = in.draw_params.content_right,
        .content_width = rowModeViewportWidth(g, in.draw_params),
        .content_height = in.draw_params.content_height,
        .row_h_px = cursor_row_h_px,
        .cursor_layer_origin_x_px = in.cursor_layer_origin[0],
        .cursor_layer_origin_y_px = in.cursor_layer_origin[1],
        .cursor_layer_w_px = cursor_layer_w_px,
        .cursor_layer_row = cursor_layer_row,
        .row_vb_budget = &app.row_vb_budget,
        .layer_row_vb_retained_bytes = surface.layer_row_vb_retained_bytes,
        .ctx_ptr = out.rows.ctx_ptr,
        .rs_set_sc_fn = out.rows.rs_set_sc_fn,
        .last_painted_cursor_row = surface.last_painted_cursor_row,
        .row_already_redrawn = cursor_row_redrawn,
        .cursor_ease = cursor_ease,
    }) catch |e| {
        out.cursor_overlay_failed = true;
        if (e == error.RowVBPhysicalBudgetExceeded) out.row_vb_budget_exceeded = true;
        if (log_enabled) applog.appLog("drawCursorOverlay failed: {any}\n", .{e});
    };
    // Paired with the row drawCursorOverlay just recorded, so the next
    // paint can tell whether that row is one it can still place.
    surface.last_painted_cursor_grid.* = in.cursor_grid;

    if (in.glow) |glow| {
        const bloom_cursor = if (glow.cursor_visible) in.cursor_verts else &[_]Vertex{};
        // The blur reads this from the renderer rather than the call, so it
        // has to be current before the passes run.
        g.glow_radius_scale = glow.radius_scale;
        if (!drawBloomRowsOverlay(
            g,
            in.row_map,
            surface.pool,
            surface.row_vbs,
            in.layers,
            in.layer_src,
            bloom_cursor,
            glow.intensity,
            in.cursor_layer_origin,
            in.draw_params,
        )) out.bloom_failed = true;
    }

    // Window shader chains run on the finished frame, glow included, into a
    // copy of it (window_composite); back_tex keeps the retained rows.
    if (g.window_chain_count != 0 and !out.incomplete()) {
        drawWindowChainStage(g, in.layer_src, surface, in, out.rows.ctx_ptr, out.rows.rs_set_sc_fn, layer_row_h_px, cell_w_px, cursor_ease);
    }
    return out;
}

/// Whether a surface's root grid is itself a window that can hold a shader
/// chain: an external window's is, the main surface's (grid 1, under every
/// window) is not. The one answer the reconcile and the stage both use.
pub fn rootGridIsWindow(root_grid_id: i64) bool {
    return root_grid_id != 1;
}

/// The layers of a surface that are windows: every layer, or every layer
/// but the root (see rootGridIsWindow).
fn surfaceWindowLayers(all_layers: []const SurfaceLayer, root_grid_id: i64) []const SurfaceLayer {
    if (rootGridIsWindow(root_grid_id)) return all_layers;
    return if (all_layers.len > 1) all_layers[1..] else all_layers[0..0];
}

/// The window stage of a row frame: what the renderer's drawWindowStage is
/// told about the frame, and the host that draws this surface's rows for
/// it. The order, the targets and every chain decision are the renderer's.
/// Reads only the pinned set.
fn drawWindowChainStage(
    g: *d3d11.Renderer,
    src: ?LayerFrameSource,
    surface: RowFrameSurface,
    in: RowFrameInput,
    ctx_ptr: ?*c.ID3D11DeviceContext,
    rs_set_sc_fn: ?RSSetScissorRectsFn,
    layer_row_h_px: i32,
    cell_w_px: i32,
    cursor_ease: ?CursorEase,
) void {
    const p = in.draw_params;
    const sc_fn = rs_set_sc_fn orelse return;
    const ctx = ctx_ptr orelse return;
    if (in.layers.len == 0 or layer_row_h_px <= 0) return;
    const placed = surfaceWindowLayers(in.layers, in.root_grid_id);
    g.noteWindowChainLimit(.stage_layers, placed.len);
    if (placed.len == 0 or placed.len > d3d11.window_stage_max_layers) return;
    // The reconcile chose its windows with the same rule: a root that is
    // not a window holds no state.
    std.debug.assert(rootGridIsWindow(in.root_grid_id) or g.windowChainIndex(in.layers[0].grid_id) == null);
    const vp = p.bloomViewport(g.width);

    var plan_layers: [d3d11.window_stage_max_layers]core.zonvie_window_chain_layer = undefined;
    var in_below_floats: [d3d11.window_stage_max_layers]bool = undefined;
    var cursor_layer: ?usize = null;
    for (placed, 0..) |layer, i| {
        plan_layers[i] = .{
            .grid_id = layer.grid_id,
            .x_px = p.x_offset + layer.x_px,
            .y_px = p.y_offset + layer.y_px,
            .w_px = layer.widthPx(cell_w_px),
            .h_px = layer.rowsBandPx(0, layer.rows, layer_row_h_px)[1],
            .z = layer.z,
            .chained = 0,
        };
        in_below_floats[i] = !layer.isWinFloat();
        if (cursor_layer == null and in.cursor_grid == layer.grid_id) cursor_layer = i;
    }

    // The rect list the whole-surface chain's table is made from, for a
    // window chain's band row; only a chain that reads the edit inputs
    // looks at it.
    var rects: [256]core.zonvie_shader_layer = undefined;
    const rect_count = shaderLayerRects(in.layers, g.shader_grid_origin, @intCast(cell_w_px), @intCast(layer_row_h_px), &rects);

    var host: WindowStageHost = .{
        .g = g,
        .src = src,
        .surface = surface,
        .in = in,
        .ctx = ctx,
        .sc_fn = sc_fn,
        .layer_row_h_px = layer_row_h_px,
        .cell_w_px = cell_w_px,
        .cursor_ease = cursor_ease,
        .placed = placed,
        .rects = plan_layers[0..placed.len],
        .layer_rects = rects[0..rect_count],
        .vp_w = @floatFromInt(rowModeViewportWidth(g, p)),
        .vp_h = @floatFromInt(p.content_height),
    };
    g.drawWindowStage(.{
        .layers = plan_layers[0..placed.len],
        .in_below_floats = in_below_floats[0..placed.len],
        .cursor_layer = cursor_layer,
        .vp_x = vp.x,
        .vp_y = vp.y,
        .vp_w = vp.w,
        .vp_h = vp.h,
        .content_w = host.vp_w,
        .content_h = host.vp_h,
    }, .{ .ctx = &host, .draw = WindowStageHost.draw, .run = WindowStageHost.run });
}

/// A row frame as the window stage's host (d3d11.WindowStageHost): the
/// passes that draw this surface's own rows and cursor. Lives for one
/// drawWindowStage call.
const WindowStageHost = struct {
    g: *d3d11.Renderer,
    /// The pinned set's layer rows. Null on a surface that places no layer:
    /// its root alone is a window (an external window without floats), and
    /// the root's rows are the row frame's own, which need no source.
    src: ?LayerFrameSource,
    surface: RowFrameSurface,
    in: RowFrameInput,
    ctx: *c.ID3D11DeviceContext,
    sc_fn: RSSetScissorRectsFn,
    layer_row_h_px: i32,
    cell_w_px: i32,
    cursor_ease: ?CursorEase,
    /// The stage's layers and their rects in surface px, index for index.
    placed: []const SurfaceLayer,
    rects: []const core.zonvie_window_chain_layer,
    layer_rects: []const core.zonvie_shader_layer,
    /// The extent the layer transform maps for the content viewport.
    vp_w: f32,
    vp_h: f32,

    fn draw(p: *anyopaque, op: d3d11.WindowStageDraw) bool {
        const self: *WindowStageHost = @ptrCast(@alignCast(p));
        const g = self.g;
        switch (op) {
            .redraw => |o| {
                const src = self.src orelse return false;
                var ok = drawLayerWhole(g, src, self.frameCtx(o.layer, 0, 0), o.clip);
                // in.blink_visible already says no while the whole-surface
                // chain draws the cursor.
                if (o.cursor) {
                    var sc = o.clip;
                    if (!self.drawCursor(&sc, self.in.cursor_layer_origin[0], self.in.cursor_layer_origin[1], self.vp_w, self.vp_h)) ok = false;
                }
                return ok;
            },
            .input => |o| {
                var ok = true;
                var sc: c.D3D11_RECT = .{ .left = 0, .top = 0, .right = @intCast(o.w), .bottom = @intCast(o.h) };
                if (rootGridIsWindow(self.in.root_grid_id) and o.layer == 0) {
                    // The root's rows are the row frame's own: drawn as the
                    // frame draws them, the viewport moved so the window's
                    // corner is the input's.
                    const rect = self.rects[o.layer];
                    const vp = self.in.draw_params.bloomViewport(g.width);
                    g.setViewportPx(@as(i32, @intCast(vp.x)) - rect.x_px, @as(i32, @intCast(vp.y)) - rect.y_px, vp.w, vp.h);
                    if (!drawRootRowsWhole(g, self.surface, self.in, self.ctx, self.sc_fn, rect.x_px, rect.y_px, self.vp_w, self.vp_h)) ok = false;
                    if (o.cursor and !self.drawCursor(&sc, self.in.cursor_layer_origin[0], self.in.cursor_layer_origin[1], self.vp_w, self.vp_h)) ok = false;
                    return ok;
                }
                // The layer at the input's origin: its own rows, at their
                // own scroll offsets, nothing else's.
                const layer = self.placed[o.layer];
                var alone = layer;
                alone.x_px = 0;
                alone.y_px = 0;
                const w: f32 = @floatFromInt(o.w);
                const h: f32 = @floatFromInt(o.h);
                const d = LayerRowDrawCtx{
                    .layer = alone,
                    .layer_w_px = @intCast(o.w),
                    .origin_x = 0,
                    .origin_y = 0,
                    .base_vp = .{ .x = 0, .y = 0, .w = w, .h = h },
                    .x_offset = 0,
                    .y_offset = 0,
                    .content_right = @intCast(o.w),
                    .row_h_px = layer.rowHeightPx(self.layer_row_h_px),
                    .ctx_ptr = self.ctx,
                    .rs_set_sc_fn = self.sc_fn,
                };
                const src = self.src orelse return false;
                if (!drawLayerWhole(g, src, d, null)) ok = false;
                if (o.cursor and !self.drawCursor(&sc, 0, 0, w, h)) ok = false;
                return ok;
            },
            .under_root => |o| {
                const r = self.rects[o.over];
                return drawRootRowsWhole(g, self.surface, self.in, self.ctx, self.sc_fn, r.x_px, r.y_px, self.vp_w, self.vp_h);
            },
            .under_layer => |o| {
                const r = self.rects[o.over];
                const src = self.src orelse return false;
                return drawLayerWhole(g, src, self.frameCtx(o.layer, r.x_px, r.y_px), o.clip);
            },
        }
    }

    fn run(p: *anyopaque, li: usize) d3d11.WindowChainRun {
        const self: *WindowStageHost = @ptrCast(@alignCast(p));
        const layer = self.placed[li];
        const cell = layerCellPx(self.in.layers, layer.grid_id, self.cell_w_px, self.layer_row_h_px);
        var out: d3d11.WindowChainRun = .{ .frame = .{
            .cell_w_px = @floatFromInt(cell[0]),
            .cell_h_px = @floatFromInt(cell[1]),
            .rows = layer.rows,
            .layer_rects = self.layer_rects,
            .root_rows = self.in.layers[0].rows,
        } };
        // iRowOffset: the offset this window's rows were drawn with.
        // A root that is a window has no layer state: its offsets stay.
        if (self.src) |src| if (src.paint.layerState(layer.grid_id)) |ls| {
            out.row_offsets = if (ls.ease.easing)
                .{ .region = ls.ease.region(layer.rows), .offset_px = ls.ease.offset_px }
            else
                .{ .region = .{ 0, 0 }, .offset_px = 0 };
        };
        return out;
    }

    /// Layer `li` at its frame position, in a target whose origin is
    /// (`shift_x_px`, `shift_y_px`) of the surface.
    fn frameCtx(self: *const WindowStageHost, li: usize, shift_x_px: i32, shift_y_px: i32) LayerRowDrawCtx {
        const layer = self.placed[li];
        const p = self.in.draw_params;
        return .{
            .layer = layer,
            .layer_w_px = layer.widthPx(self.cell_w_px),
            .origin_x = @floatFromInt(layer.x_px),
            .origin_y = @floatFromInt(layer.y_px),
            .base_vp = .{ .x = 0, .y = 0, .w = self.vp_w, .h = self.vp_h },
            .x_offset = p.x_offset - shift_x_px,
            .y_offset = p.y_offset - shift_y_px,
            .content_right = p.content_right - shift_x_px,
            .row_h_px = layer.rowHeightPx(self.layer_row_h_px),
            .ctx_ptr = self.ctx,
            .rs_set_sc_fn = self.sc_fn,
        };
    }

    /// The cursor quads, when the frame shows them, inside `sc` with the
    /// layer transform at (`origin_x`, `origin_y`) of a `w` x `h` extent.
    fn drawCursor(self: *const WindowStageHost, sc: *c.D3D11_RECT, origin_x: f32, origin_y: f32, w: f32, h: f32) bool {
        const shown = render_pipeline_helpers.cursorVertsForFrame(Vertex, self.in.cursor_verts, self.in.blink_visible);
        if (shown.len == 0) return true;
        const cvb = self.surface.cursor_vb.* orelse return true;
        var ok = true;
        self.sc_fn(self.ctx, 1, sc);
        const ease_px: f32 = if (self.cursor_ease) |e| e.offset_px else 0;
        const ease_dx_px: f32 = if (self.cursor_ease) |e| e.dx_px else 0;
        self.g.setLayerTransformScrolled(origin_x + ease_dx_px, origin_y, w, h, ease_px) catch {
            ok = false;
        };
        self.g.drawVB(cvb, shown.len) catch {
            ok = false;
        };
        return ok;
    }
};

/// What a surface owns across paints for its row pass: the row-frame state
/// plus the growable row VB list and the scratch the scroll shift uses.
pub const RowPassSurface = struct {
    pub fn of(ws: *WindowSurface) RowPassSurface {
        return .{ .tbs = &ws.tbs, .paint = &ws.paint };
    }

    tbs: *TripleBufferedSurface,
    paint: *SurfacePaintState,
};

/// Where the layer rectangles of this frame's present damage go, and what
/// bounds them.
pub const RowPassLayerPresent = struct {
    present: *PresentRectBuilder,
    right: i32,
    bottom: i32,
    /// Grid-local rows of the cursor's grid this frame redraws.
    cursor_grid: i64,
    cursor_rows: [2]?u32,
};

pub const RowPassInput = struct {
    snapshot: PaintSnapshot,
    rows_to_draw: *std.ArrayListUnmanaged(u32),
    /// Row VB slots the committed set needs.
    row_vb_len: usize,
    /// The root's row count the scroll shift and its layer reach clamp to.
    total_rows: u32,
    preserve_back: bool,
    cell_w_px: i32,
    layer_present: ?RowPassLayerPresent = null,
    ease: ?LayerEaseInput = null,
    /// The frame, minus what this pass settles: the redraw set and the layers.
    frame: RowFrameInput,
};

pub const RowPassOutcome = struct {
    frame: RowFrameOutcome,
    /// The rectangle the root's GPU scroll copied, or null.
    scroll_damage: ?c.RECT,
    /// A layer's smooth scroll has not come to rest: the driver paints
    /// another frame after this one.
    ease_moving: bool = false,
};

/// The row pass both paint drivers run, in one order: size the row VBs, shift
/// the root's retained pixels for a committed scroll, plan the layers, then
/// draw the row frame. Prologue, redraw set, present rects and Present stay
/// with the driver. OutOfMemory means nothing may be presented and the driver
/// requeues a full paint.
pub fn drawSurfaceRowPass(
    g: *d3d11.Renderer,
    app: *App,
    surface: RowPassSurface,
    in_: RowPassInput,
) error{OutOfMemory}!RowPassOutcome {
    var in = in_;
    const p = in.frame.draw_params;
    const rows_to_draw = in.rows_to_draw;
    const layers = in.snapshot.layers.slice();
    const has_layers = layers.len > 1;
    const paint = surface.paint;

    if (!resizeRowVBsForPaint(app.alloc, &paint.row_vbs, &app.row_vb_budget, &paint.row_vb_retained_bytes, in.row_vb_len))
        return error.OutOfMemory;
    try paint.syncLayers(app.alloc, &app.row_vb_budget, layers);

    // The root's smooth scroll, planned before its row buffers follow the
    // committed scroll: the rows it pushes out are taken from them.
    const root_scroll: ?LayerScroll = if (in.snapshot.scroll_rect != null and in.snapshot.vb_shift != 0) .{
        .row_start = in.snapshot.scroll_row_start,
        .row_end = in.snapshot.scroll_row_end,
        .rows_delta = in.snapshot.vb_shift,
        .total_rows = in.total_rows,
        .total_cols = 0,
        .view_moved = in.snapshot.scroll_view_moved,
    } else null;
    paint.root_ease.easing = false;
    if (in.ease) |ein| {
        const whole = if (root_scroll) |s| s.row_end <= in.total_rows else false;
        paint.root_ease.plan(in.frame.root_grid_id, root_scroll, whole, paint.row_vbs.items, in.total_rows, ein, p.row_h_px);
    }
    // The root's sideways ease, before its row buffers follow the committed
    // rows for the same reason. A re-entrant paint took no damage and plans
    // nothing new.
    paint.root_hease.easing = false;
    if (in.ease) |ein| paint.root_hease.plan(app.alloc, .{
        .damage = in.snapshot.root_hshift,
        .rows_moved = in.snapshot.vb_shift != 0 or in.snapshot.scroll_rect != null,
        .animation = ein.animation,
        .grid_eases = in.frame.root_grid_id >= 2,
        .vertical_moving = paint.root_ease.easing,
        .grid_rows = @min(@as(usize, in.total_rows), paint.row_vbs.items.len),
        .grid_cols = surface.tbs.sets[in.snapshot.committed_index].cols,
    }, paint.row_vbs.items, ein, if (layers.len > 0) layers[0].cellWidthPx(in.cell_w_px) else in.cell_w_px);
    // Either ease moves every row of the root this frame.
    const root_easing = paint.root_ease.easing or paint.root_hease.easing;

    var scroll_damage: ?c.RECT = null;
    if (in.preserve_back and !root_easing) {
        if (in.snapshot.scroll_rect) |sr| {
            const shift = applyScrollShift(
                g,
                app.alloc,
                paint.row_vbs.items,
                rows_to_draw,
                &paint.scroll_rows_merge_scratch,
                sr,
                in.snapshot.scroll_dy_px,
                in.snapshot.vb_shift,
                in.snapshot.scroll_row_start,
                in.snapshot.scroll_row_end,
                &paint.last_painted_cursor_row,
                paint.last_painted_cursor_grid == in.frame.root_grid_id,
                p.row_h_px,
                in.total_rows,
                p.y_offset,
            );
            if (!shift.rows_complete) return error.OutOfMemory;
            scroll_damage = shift.scroll_rect;

            // The copy moved every pixel of the region, a layer composited
            // into it included. The plan repaints each layer where it IS, but
            // the root rows its pixels were dragged ONTO belong to the root,
            // which only redraws the band the scroll vacated. Both directions,
            // at one band's cost, so a wrong sign cannot leave the ghost. A
            // root that never scrolls under its layers (the main surface's)
            // never reaches this.
            if (has_layers and p.row_h_px > 0 and in.snapshot.scroll_dy_px != 0) {
                const shift_rows: u32 = @intCast(@abs(@divTrunc(in.snapshot.scroll_dy_px, p.row_h_px)));
                for (layers[1..]) |layer| {
                    // In root rows: a grid in its own font covers its extent.
                    const covered_px = layer.rowsBandPx(0, layer.rows, p.layerRowHeightPx())[1];
                    const span = render_pipeline_helpers.rootRowsLayerScrollReached(
                        layer.y_px,
                        @intCast(@divFloor(covered_px + p.row_h_px - 1, p.row_h_px)),
                        shift_rows,
                        p.row_h_px,
                        in.total_rows,
                    ) orelse continue;
                    if (!render_pipeline_helpers.mergeSortedRowsWithRange(
                        app.alloc,
                        rows_to_draw,
                        &paint.scroll_rows_merge_scratch,
                        span[0],
                        span[1],
                    )) return error.OutOfMemory;
                }
            }
        }
    } else {
        // A frame that redraws every row still applies the staged shift, or
        // the stale slot order carries into the next partial frame.
        shiftRowVBs(paint.row_vbs.items, in.snapshot.vb_shift, in.snapshot.scroll_row_start, in.snapshot.scroll_row_end);
        // An eased root moves every row, which no copy of the previous
        // frame's pixels can serve; redrawing them all also erases the cursor
        // the last frame baked in.
        if (root_easing) {
            if (paint.last_painted_cursor_grid == in.frame.root_grid_id) paint.last_painted_cursor_row = null;
            if (!render_pipeline_helpers.mergeSortedRowsWithRange(app.alloc, rows_to_draw, &paint.scroll_rows_merge_scratch, 0, in.total_rows))
                return error.OutOfMemory;
        }
    }

    // The copy has to land before the rows below paint over the band it
    // moves, and the plan before the draw.
    var layer_src: ?LayerFrameSource = null;
    var drawn_layers = layers;
    if (has_layers) {
        const src: LayerFrameSource = .{
            .set = &surface.tbs.sets[in.snapshot.committed_index],
            .pool = &surface.tbs.pool,
            .damage = in.snapshot.layer_damage,
            .paint = paint,
            .alloc = app.alloc,
            .budget = &app.row_vb_budget,
        };
        layer_src = src;
        try planLayerFrame(g, src, layers, .{
            .x_offset = p.x_offset,
            .y_offset = p.y_offset,
            .content_right = p.content_right,
            .content_height = @intCast(p.content_height),
            .row_h_px = p.layerRowHeightPx(),
            .cell_w_px = in.cell_w_px,
            .preserve_back = in.preserve_back,
            .cursor_grid = in.snapshot.cursor_layer_grid_id,
            .last_cursor_row = paint.last_painted_cursor_row,
            .cursor_erase_rows = in.frame.cursor_erase_rows,
            .rows_to_draw = rows_to_draw,
            .scroll_rows_merge_scratch = &paint.scroll_rows_merge_scratch,
            .root_rows = in.total_rows,
            .root_scroll_rect = scroll_damage,
            .ease = in.ease,
            .root_segments = if (p.split) |s| s.segments else null,
            .root_pieces = if (p.split) |s| s.prepared.pieceSlice() else &.{},
            .log_enabled = in.frame.log_enabled,
        });
        // Everything below draws each layer where the plan placed it, and
        // the cursor rides the float it sits in.
        drawn_layers = paint.drawn_layers.items;
        if (paint.layerState(in.snapshot.cursor_layer_grid_id)) |st|
            in.frame.cursor_layer_origin[1] += @floatFromInt(st.follow_dy_px);
        if (in.layer_present) |lp| {
            const split_done = p.split != null and appendSplitPresentRects(
                paint,
                p.x_offset,
                p.y_offset,
                in.cell_w_px,
                p.layerRowHeightPx(),
                lp.right,
                lp.bottom,
                lp.present,
            );
            if (!split_done) appendBandPresentRects(
                paint.bands.items,
                p.x_offset,
                p.y_offset,
                lp.right,
                lp.bottom,
                lp.present,
            );
            appendBlitPresentRects(paint, drawn_layers, lp.right, lp.bottom, lp.present);
        }
    }

    // An eased frame presents on vblank, so the paints that drive the ease
    // run at the display rate. Each pass settles it for the present that
    // shows it: a frame planned eased and never presented must not leave a
    // later, unrelated present waiting for a vblank.
    var ease_moving = paint.root_ease.moving() or paint.root_hease.moving();
    g.vsync_next_present = root_easing;
    if (paint.root_ease.easing) {
        in.frame.draw_params.root_ease = &paint.root_ease;
    } else if (paint.root_hease.easing) {
        in.frame.draw_params.root_hease = &paint.root_hease;
    }
    if (has_layers) for (layers[1..]) |layer| {
        const state = paint.layerState(layer.grid_id) orelse continue;
        if (state.ease.easing or state.hease.easing) g.vsync_next_present = true;
        if (state.ease.moving() or state.hease.moving()) ease_moving = true;
    };

    in.frame.layers = drawn_layers;
    in.frame.layer_src = layer_src;
    in.frame.rows_to_draw = rows_to_draw.items;
    const frame = drawSurfaceRowFrame(g, app, .{
        .row_vbs = paint.row_vbs.items,
        .row_vb_retained_bytes = &paint.row_vb_retained_bytes,
        .layer_row_vb_retained_bytes = &paint.layer_row_vb_retained_bytes,
        .pool = &surface.tbs.pool,
        .cursor_vb = &paint.cursor_vb,
        .cursor_vb_bytes = &paint.cursor_vb_bytes,
        .last_painted_cursor_row = &paint.last_painted_cursor_row,
        .last_painted_cursor_grid = &paint.last_painted_cursor_grid,
    }, in.frame);
    return .{ .frame = frame, .scroll_damage = scroll_damage, .ease_moving = ease_moving };
}

/// Row-mode bloom path that reuses the already-uploaded row VBs. This keeps
/// glow out of the per-paint heap and avoids copying every grid vertex.
/// False when the extract could not be drawn whole.
pub fn drawBloomRowsOverlay(
    g: *d3d11.Renderer,
    row_map: []const RowMapping,
    pool: *const SlotPool,
    row_vbs: []const RowVB,
    layers: []const SurfaceLayer,
    layer_src: ?LayerFrameSource,
    cursor_verts: []const Vertex,
    glow_intensity: f32,
    cursor_layer_origin: [2]f32,
    draw_params: RowModeDrawParams,
) bool {
    var has_rows = false;
    for (row_map, 0..) |mapping, row_index| {
        if (row_index >= row_vbs.len or mapping.slot == SLOT_NONE or row_vbs[row_index].vb == null) continue;
        if (pool.slotPtrConst(mapping.slot).verts.items.len != 0) {
            has_rows = true;
            break;
        }
    }
    // A root grid that only holds chrome has no rows here, but its layers do.
    if (!has_rows) {
        if (layer_src) |src| {
            if (layers.len > 1) layer_scan: for (layers[1..]) |layer| {
                for (src.rows(layer)) |m| {
                    if (m.slot != SLOT_NONE and pool.slotPtrConst(m.slot).verts.items.len != 0) {
                        has_rows = true;
                        break :layer_scan;
                    }
                }
            };
        }
    }
    if (!has_rows) return true;

    const rows_ctx = BloomRowsContext{
        .row_map = row_map,
        .pool = pool,
        .row_vbs = row_vbs,
        .row_h_px = draw_params.row_h_px,
        .layer_row_h_px = draw_params.layerRowHeightPx(),
        .layers = layers,
        .layer_src = layer_src,
        .cursor_layer_origin = cursor_layer_origin,
        .root_ease_offset_px = if (draw_params.root_ease) |e| e.offset_px else 0,
        .split = draw_params.split,
    };
    const bvp = draw_params.bloomViewport(g.width);
    return g.drawBloomFromRowBuffers(&rows_ctx, drawBloomRowBuffers, cursor_verts, glow_intensity, bvp.x, bvp.y, bvp.w, bvp.h);
}

pub const ScrollbarGeometry = render_pipeline_helpers.ScrollbarGeometry;

// =========================================================================
// App — central application state
// =========================================================================

pub const App = struct {
    // Deferred SetWindowPos operations (avoids cross-thread WM_SIZE deadlock)
    pub const MAX_DEFERRED_WIN_OPS = 32;
    pub const DeferredWinOp = struct {
        hwnd: c.HWND,
        x: c_int,
        y: c_int,
        w: c_int,
        h: c_int,
        flags: c.UINT,
    };

    alloc: std.mem.Allocator,

    // Configuration loaded from config.toml
    config: config_mod.Config = .{},

    mu: std.Io.Mutex = .init,

    hwnd: ?c.HWND = null,
    window_wake_cookie: usize = 0,
    corep: ?*zonvie_core = null,

    ui_thread_id: u32 = 0,

    // Atlas builder (DirectWrite + CPU atlas, metrics)
    atlas: ?dwrite_d2d.Renderer = null,

    // Early atlas from doEarlyCoreInit (reused in WM_APP_DEFERRED_INIT for native mode)
    early_atlas: ?dwrite_d2d.Renderer = null,

    early_core_init_done: bool = false,
    nvim_spawned: bool = false,

    // D3D11 device (created early in WM_CREATE for D2D context)
    d3d_device: ?*c.ID3D11Device = null,
    d3d_ctx: ?*c.ID3D11DeviceContext = null,

    // GPU renderer (D3D11)
    renderer: ?d3d11.Renderer = null,

    // External windows (grid_id -> ExternalWindow)
    external_windows: std.AutoHashMapUnmanaged(i64, *ExternalWindow) = .{},

    layout_budget: core.render_layout.Budget = .{},

    // UI-thread custom-shader animation snapshot. Capacity tracks the
    // high-water external-window count so the 60 Hz path allocates only when
    // that population grows and never truncates at a fixed grid count.
    shader_anim_external_grids: std.ArrayListUnmanaged(i64) = .empty,
    shader_anim_external_renderers: std.ArrayListUnmanaged(*d3d11.Renderer) = .empty,

    // Pending external window creation requests (for UI thread processing)
    pending_external_windows: std.ArrayListUnmanaged(PendingExternalWindow) = .empty,

    // Monotonically increasing identifier assigned to each
    // PendingExternalWindow at enqueue. Used to bind WM_APP_CREATE_
    // EXTERNAL_WINDOW messages 1:1 to their request: a stale message
    // (e.g., posted by a previous session whose request was removed
    // by onExternalWindowClose) won't dequeue an unrelated new-session
    // request whose seq doesn't match the message's lParam.
    pending_external_seq_counter: u64 = 0,
    external_create_retry_delay_ms: u32 = EXTERNAL_CREATE_RETRY_INTERVAL_MS,
    external_create_retry_generation: u32 = 0,
    external_create_retry_armed: bool = false,
    external_create_retry_needed: bool = false,
    external_create_retry_fallback_wake_issued: bool = false,
    external_create_retry_deadline_ms: u64 = 0,
    external_close_drain_needed: bool = false,
    flush_retry_wake_armed: bool = false,
    flush_retry_fallback_wake_issued: bool = false,
    /// Bumped on every arm. Carried in the WM_APP_FLUSH_RETRY_FALLBACK wParam
    /// so a stale delivery can be rejected: scheduleReliableWindowMessage has
    /// no cancellation path, so a fallback armed for an already-serviced retry
    /// would otherwise consume a newer one early and double-advance the
    /// backoff. Mirrors PaintRetryState's generation token.
    flush_retry_wake_generation: u32 = 0,
    flush_retry_delay_ms: u32 = FLUSH_RETRY_INTERVAL_MS,
    flush_retry_deadline_ms: u64 = 0,
    flush_retry_armed_failure_epoch: u64 = 0,
    flush_retry_consumed_failure_epoch: u64 = 0,
    flush_retry_observed_success_epoch: u64 = 0,
    external_paint_retry_deadline_ms: u64 = 0,
    device_lost_retry_deadline_ms: u64 = 0,

    /// Where the next external window goes: a tab drag's drop point, or the
    /// origin the grid's window closed at. The rule is the core's.
    external_placement: core.frontend_rules.PlacementMemory = .{},
    /// Bumped on `restart` and `connect`: Neovim restarts grid ids per
    /// server, so a position saved under the previous one would move an
    /// unrelated window that reuses its id. macOS keeps the same generation.
    external_session_generation: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    // Pending vertices for external windows that haven't been created yet
    pending_external_verts: std.ArrayListUnmanaged(PendingExternalVertices) = .empty,

    // ext_messages window state
    message_window: ?MessageWindow = null,
    pending_messages: std.ArrayListUnmanaged(PendingMessageRequest) = .empty,
    display_messages: std.ArrayListUnmanaged(DisplayMessage) = .empty, // Stack of visible messages
    /// showmode / showcmd / ruler routed to ext_float, indexed by
    /// MiniWindowId. UI thread.
    status_messages: [3]?DisplayMessage = .{ null, null, null },

    // ext_tabline state
    tabline_state: TablineState = .{},

    // Mini view state (showmode/showcmd/ruler)
    mini_windows: [4]MiniWindowState = .{ .{}, .{}, .{}, .{} },

    owned_by_hwnd: bool = false, //

    // Flag to track if Neovim has exited (to avoid requestQuit after exit)
    // Atomic to avoid data race between onExit (RPC thread) and WM_CLOSE (UI thread)
    neovim_exited: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    // Flag to track if we're waiting for quit response (to handle timeout)
    quit_pending: bool = false,
    // Flag to ignore delayed quit responses after timeout fired
    quit_timeout_fired: bool = false,
    // Same-thread re-entrancy guard for presentShaderAnimationFrame: a
    // nested message pump inside DXGI's Present (triggered by the timer
    // tick below) could otherwise re-enter this same UI-thread handler
    // before the outer call returns. Plain bool (not atomic): both the
    // set and the check always happen on the UI thread.
    in_present_shader_animation_frame: bool = false,
    // D3DCompile/CreateShader can pump messages. Treat the one-time bloom
    // warm-up like paint/recovery so reentrant destruction is deferred.
    glow_prepare_in_progress: bool = false,
    // A WM_APP_SHADER_CHAINS sync is compiling shader chains; guarded like
    // glow prepare for the same reason.
    shader_sync_in_progress: bool = false,
    // A WM_APP_SHADER_CHAINS refused by d3dOperationBlocked; the
    // finishActiveOperation that ends the blocking operation posts it again.
    shader_sync_deferred: bool = false,
    // ZONVIE_SHADER_INPUT_* the [shaders] chain reads, as the core was last
    // told (zonvie_core_set_shader_inputs_enabled). UI thread only.
    shader_config_input_flags_sent: u32 = 0,
    // grid -> chain name of every window with a chain of its own, as
    // zonvie_core_shader_window_chains last listed them
    // (syncWindowChainNames). UI thread only; the core thread never reads
    // them. The paint's reconcileWindowChains points into this buffer.
    window_chain_names: [core.SHADER_WINDOW_CHAINS_MAX]core.zonvie_shader_window_chain = undefined,
    window_chain_name_count: usize = 0,
    // windowChainUnnamedKey of the last main paint: a re-read of the names
    // is posted when it changes to non-zero. UI thread only.
    window_chain_unnamed_key: u64 = 0,
    /// An external window's renderer holds a window chain that animates
    /// (as of the last WM_APP_SHADER_CHAINS or animation tick): the
    /// animation timer runs for it too.
    ext_window_chains_animate: bool = false,
    // Set by the tray menu's "Quit" so the next WM_CLOSE runs the real
    // graceful-quit path instead of hiding back to the tray (close_to_tray).
    tray_quit_requested: bool = false,

    // The main window's surface, the same type every external window keeps.
    // paint_full=false: main window uses explicit dirty tracking; external windows default to true.
    surf: WindowSurface = .{ .surface = .{ .paint_full = false } },
    // Cross-thread flush bracket state. The core thread publishes it from
    // onFlushBegin and clears it while atomically committing/cancelling in
    // onFlushEnd. Main and external TBS write sets join lazily on mutation;
    // the UI thread uses this flag when publishing a newly-created HWND so its
    // TBS joins the current transaction instead of exposing a partial seed.
    core_flush_active: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    // An atlas reset invalidates every previously committed vertex UV. Unlike
    // additive atlas uploads, it must exclude paints until a flush commits a
    // matching vertex generation. A failed flush intentionally leaves the
    // gate closed so the last frame is frozen rather than redrawn with the
    // new atlas and old UVs.
    atlas_reset_active: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    atlas_paint_active: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    // Set before teardown waits for the core thread. Atlas callbacks use it to
    // reject late non-blocking reset admission while App is still alive.
    shutting_down: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    // on_atlas_create has a void ABI. If paint admission or CPU-atlas recreation
    // fails, retain the requested dimensions and retry from a later
    // on_flush_begin before accepting any atlas uploads for that generation.
    atlas_create_retry_pending: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    atlas_create_retry_w: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    atlas_create_retry_h: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    // Monotonic identity of the current core flush. Pending external CPU
    // captures record this when mutated so onFlushEnd can discard only data
    // produced by a failed transaction while preserving older valid seeds.
    core_flush_generation: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    // Shared by every surface's row buffers.
    row_vb_budget: RowVBPhysicalBudget = .{},
    row_vb_budget_failed: bool = false,
    /// WM_APP_TEST_FULL_REDRAW asked for a full repaint; the next successful
    /// main paint is it and logs `[trace] event=full_frame_done`. UI thread.
    test_full_redraw_armed: bool = false,
    // DXGI scroll state is now bundled in TBS (flush_scroll_* → pending_scroll_* → PaintSnapshot).
    // See TripleBufferedSurface.flush_scroll_rect / pending_scroll_rect / PaintSnapshot.scroll_rect.
    // Last cursor rectangle in client pixels (derived from cursor_verts).
    last_cursor_rect_px: ?c.RECT = null,

    // Scratch buffer for WM_PAINT(row): per-row vertex copy.
    // Reused to avoid per-paint alloc/free.
    row_tmp_verts: std.ArrayListUnmanaged(Vertex) = .empty,

    // WM_PAINT(row) persistent buffers (avoid per-frame alloc/free)
    wm_paint_rects_snapshot: std.ArrayListUnmanaged(c.RECT) = .empty,

    row_mode_max_row_end: u32 = 0,

    // ---- NEW: self-managed damage queue (avoid OS update region dependency) ----
    paint_rects: std.ArrayListUnmanaged(c.RECT) = .empty,

    // Set (under app.mu) by vertex callbacks that hit OOM mid-flush, paired
    // with zonvie_core_abort_flush (which makes the CORE keep its dirty
    // state). onFlushEnd checks this and CANCELS the TBS write-set brackets
    // instead of committing them — the write sets hold partially-updated
    // rows, and committing would publish them as a complete frame.
    flush_failed: bool = false,

    // Frontend row submission aggregate. Updated under app.mu and emitted
    // once from onFlushEnd after releasing the lock.
    log_flush_row_callbacks: u64 = 0,
    log_flush_vertex_count: u64 = 0,

    // Scrollbar update coalescing: set by on_flush_end (core thread), cleared by WM_APP_UPDATE_SCROLLBAR (UI thread).
    scrollbar_update_pending: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    msg_throttle_arm_posted: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    // Claimed by the first glow warm-up request in an enabled period. A flush
    // with glow disabled clears it so later runtime re-enable warms renderers
    // created while glow was off.
    glow_prepare_posted: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    // Coalesces WM_APP_SHADER_CHAINS: claimed by on_shader_chains_changed,
    // cleared by the handler before it reads the core's state, so a change
    // landing during a sync posts another.
    shader_chains_posted: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    // DWrite rasterization perf counters (accumulated during flush, reported by onFlushEnd)
    rasterize_call_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    rasterize_total_ns: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    rasterize_max_ns: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    // ---- NEW: cursor VB upload generation (row-mode overlay) ----
    // Cursor overlay mode: back buffer kept cursor-free, cursor drawn in present step.
    cursor_overlay_active: bool = false,

    // --- IME state ---
    ime_composing: bool = false,
    ime_composition_str: std.ArrayListUnmanaged(u16) = .empty, // UTF-16 composition string
    ime_composition_utf8: std.ArrayListUnmanaged(u8) = .empty, // UTF-8 for display
    ime_clause_info: std.ArrayListUnmanaged(u32) = .empty, // clause boundaries
    ime_cursor_pos: u32 = 0, // cursor position in composition
    ime_target_start: u32 = 0, // start of target clause (thick underline)
    ime_target_end: u32 = 0, // end of target clause
    ime_overlay_hwnd: ?c.HWND = null, // Layered window for preedit overlay
    // True while the current composition is shown via the core's inline extmark
    // (ime_preedit_mode = inline). The preedit overlay must stay hidden then, even
    // when a repaint calls updateImePreeditOverlay, to avoid a doubled preedit.
    ime_extmark_active: bool = false,

    // Pending UTF-16 high surrogate from a previous WM_CHAR / WM_IME_CHAR.
    // Windows delivers a non-BMP character (e.g. emoji) as two consecutive
    // messages: high surrogate first, then low surrogate. We buffer the high
    // surrogate here and combine it with the next low surrogate to form one
    // UTF-8 sequence to send to core. Stored separately for WM_CHAR vs.
    // WM_IME_CHAR because they can interleave around composition. 0 = none.
    pending_high_surrogate_char: u16 = 0,
    pending_high_surrogate_ime: u16 = 0,

    // When row-mode starts (or after resize), we must seed the persistent back buffer once.
    // Otherwise the first present may clear to black and only the dirty row gets drawn.
    need_full_seed: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),
    // Set from WM_DPICHANGED (UI thread) when the DPI actually changed;
    // consumed at the start of onFlushBegin (core thread) which is the only
    // thread allowed to call zonvie_core_invalidate_glyph_cache — see MED-1
    // in the fix-plan doc for why the call cannot be made directly from the
    // wndproc.
    pending_core_glyph_invalidate: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    // The one glyph atlas texture every window samples is the main
    // renderer's (syncSharedAtlas). What it last received in full, its cursor
    // into the atlas's pending_uploads, and a count of the uploads that
    // changed it. UI thread only: the core thread signals by bumping the
    // atlas's generation under its `mu`, which the paint reads.
    atlas_upload: render_pipeline_helpers.AtlasUploadLedger = .{},
    atlas_upload_cursor: u64 = 0,
    atlas_upload_seq: u64 = 0,

    // Device-loss recovery state (WM_APP_DEVICE_LOST_RECOVER). `posted`
    // dedupes the paint-side trigger. Failed attempts drive a bounded
    // exponential backoff; recovery continues until success or HWND teardown.
    device_lost_recover_posted: bool = false,
    // Durable UI-loop wake when both USER timers and the process timer queue
    // are unavailable during device-loss recovery.
    device_lost_retry_needed: bool = false,
    main_size_replay_needed: bool = false,
    external_size_replay_needed: bool = false,
    device_lost_recover_attempts: u32 = 0,
    device_lost_recovery_warning_shown: bool = false,
    device_lost_recovery_cancelled: bool = false,
    // Set for the entire WM_APP_DEVICE_LOST_RECOVER handler (window.zig).
    // Device/D2D/swapchain creation there can pump window messages, which
    // can reenter WM_PAINT/WM_SIZE on this same UI thread — those handlers
    // check this (same idiom as wm_paint_in_progress) and bail instead of
    // blocking on app.mu, which recovery holds across parts of its own
    // handler and would otherwise self-deadlock against.
    device_lost_recovering: bool = false,
    /// The main renderer's shader clock and cursor, carried from the lost
    /// device to the renderer a recovery publishes. UI thread.
    device_lost_shader_carry: ?ShaderCarry = null,
    // ResizeBuffers can synchronously pump this thread's message queue. Keep
    // App/renderer alive and defer every nested main resize until the outer
    // swapchain transition has completely unwound.
    main_resize_in_progress: bool = false,
    // WM_DPICHANGED calls SetWindowPos, which synchronously dispatches WM_SIZE.
    // Pin the outer DPI stack until its post-resize layout update returns.
    main_dpi_change_in_progress: bool = false,
    main_dpi_replay_needed: bool = false,
    pending_main_dpi: u32 = 0,
    pending_main_dpi_rect: c.RECT = std.mem.zeroes(c.RECT),
    // serviceDeferredUiRetries issues synchronous WM_SIZE messages. Pin App
    // for the whole service pass so a nested WM_NCDESTROY cannot free the
    // pointer that the remaining retry stages still use.
    deferred_ui_service_in_progress: bool = false,
    // Set by WM_NCDESTROY while any message-pumping operation still uses
    // App/renderer state, including main resize and deferred retry service.
    // Actual destruction is deferred until the last active operation returns.
    pending_destroy_after_active_operation: bool = false,
    // UI-thread guard for fallible external HWND/D3D creation. Those APIs can
    // pump messages just like Present(), so WM_NCDESTROY must defer App
    // destruction until the outer create handler has unwound.
    external_window_create_in_progress: bool = false,
    // Scratch for the external-window recovery snapshot in
    // WM_APP_DEVICE_LOST_RECOVER (window.zig). Unbounded — external_windows
    // has no fixed size limit, so a fixed-size array silently drops windows
    // beyond its capacity. This is a rare recovery path (at most a handful
    // of times per process lifetime), not a per-frame hot path, so reusing
    // one persistent buffer (cleared and re-filled each call) is fine.
    device_lost_recover_grids: std.ArrayListUnmanaged(i64) = .empty,

    // Row-mode seed tracking: require a full set of rows before presenting.
    seed_pending: bool = true,
    seed_clear_pending: bool = true,
    /// The core has published a main grid size (on_vertices_row's
    /// total_rows / total_cols): from then the surface's rows and columns
    /// are the core's, not the client's bootstrap (clientGridSize). `mu`.
    main_grid_core_sized: bool = false,
    row_valid: std.DynamicBitSetUnmanaged = .{},
    row_valid_count: u32 = 0,
    row_layout_gen: u64 = 0,
    // Incremented only when shared font/cell/linespace metrics change.
    // External row vertices do not depend on main drawable rows/cols.
    shared_metrics_gen: u64 = 0,

    // True when back_tex holds a fully-painted frame at the current dimensions
    // and metrics, so subsequent paints may preserve it (preserve_back=true) and
    // overwrite only dirty rows. Decoupled from seed_pending so that a partial
    // seed (e.g. WM_SIZE on minimize/restore where row data is still current,
    // followed by a scroll that propagates zero validity bits via
    // swapAndShiftRows) does not force a back_tex clear on every frame.
    // Reset by paths that invalidate back_tex content: swapchain resize (real
    // dimension change), font/linespace/DPI changes that shift cell metrics
    // without necessarily resizing the swapchain. macOS analogue:
    // hasPresentedOnce on GridSurfaceRenderer.
    back_tex_valid: bool = false,

    /// Split islands (sidebar_caption.splitIslands): the main surface's
    /// cards and map from on_surface_cards. Staged by the flush and
    /// committed with its layers in onFlushEnd, both under `mu`.
    split_staged: split_plan.State = .{},
    /// split_staged holds cards no commit has published yet.
    split_staged_new: bool = false,
    split_committed: split_plan.State = .{},
    split_committed_gen: u64 = 0,
    /// The cards of each TBS vertex set, indexed like `surf.tbs.sets`: the
    /// commit that publishes a set writes its cards here (onFlushEnd, under
    /// `mu`), so a paint reads the cards of the very set it pinned
    /// (splitOfSet), nested paints included. A pinned set is never the write
    /// set, so its entry is not rewritten while a paint reads it lock-free.
    split_sets: [TripleBufferedSurface.SET_COUNT]split_plan.State = @splat(.{}),
    split_set_gen: [TripleBufferedSurface.SET_COUNT]u64 = @splat(0),
    /// What this paint draws for the cards (split_plan.prepareFrom), worked
    /// out per paint from the pinned set's cards and grid 1 rows. UI thread.
    split_prepared: split_plan.Prepared = .{},
    /// The cards and layer placement the last presented frame drew, so a
    /// change redraws the whole surface (the gaps and padding are drawn
    /// only by a cleared frame). UI thread.
    split_painted_key: u64 = 0,
    /// The metrics last handed to zonvie_core_set_split_islands; null while
    /// off. UI thread.
    split_metrics_sent: ?core.zonvie_split_islands_metrics = null,

    linespace_px: i32 = 0,

    // DPI scaling factor (e.g. 1.0 at 96 DPI, 2.0 at 192 DPI)
    dpi_scale: f32 = 1.0,

    // cell metrics used for layout->core_update_layout_px
    cell_w_px: u32 = 9,
    cell_h_px: u32 = 18,
    /// Per-grid fonts, guarded by `mu`: staged by on_grid_font, published
    /// with the next committed flush (commitGridFonts). Empty unless a window
    /// sets a per-grid font.
    grid_fonts_staged: std.AutoHashMapUnmanaged(i64, GridFontPx) = .empty,
    grid_fonts: std.AutoHashMapUnmanaged(i64, GridFontPx) = .empty,
    grid_fonts_dirty: bool = false,

    // Timestamp of last WM_SIZE (ns since epoch).
    last_resize_ns: i128 = 0,

    /// The user's *desired* main-window terminal content size, in pixels,
    /// that WM_APP_SNAP_MAIN_WINDOW snaps. Set from a genuine WM_SIZE (user
    /// drag, zoom, system resize) and left untouched by the snap's own
    /// resize echo, mirroring macOS's desiredTermPx (ZonvieCore.swift). Zero
    /// means unset (before the first WM_SIZE). UI thread only.
    desired_content_w_px: u32 = 0,
    desired_content_h_px: u32 = 0,
    /// Content size the last snap set the window to, so WM_SIZE can tell its
    /// own resize echo from a genuine user resize (mirrors lastSnappedTermPx).
    /// UI thread only.
    last_snapped_content_w_px: u32 = 0,
    last_snapped_content_h_px: u32 = 0,

    /// Which buttons' presses reached the editor, and the one drags are
    /// reported as (owner: 0 none, 1 left, 2 right, 3 middle, 4 x1, 5 x2).
    press_claim: core.frontend_rules.PressClaim = .{},
    /// The grid the press resolved to, held for the drag and release that
    /// follow it. Re-resolving per event would retarget a selection the
    /// moment the pointer leaves the float it started in. Zero means the
    /// press did not resolve to a layer and the surface's own grid stands.
    mouse_press_grid_id: i64 = 0,
    /// Split islands: the drag the claiming press began on grid 1
    /// (zonvie_split_map_drag_begin), all zero for any other press. Read by
    /// the drag and the release that follow; the next claiming press
    /// replaces it.
    mouse_press_split_drag: core.split_islands.Drag = .{},
    /// Split islands: the divider the pointer's shape last showed on the
    /// main window (input.showSplitDividerCursor), for logging its changes.
    split_divider_shown: core.split_islands.Divider = .none,

    // Track last cursor grid to detect transitions from external windows
    last_cursor_grid: i64 = 1,
    /// The grid on_cursor_grid_changed last named, for dropping its repeats.
    core_reported_cursor_grid: i64 = 1,

    // Cursor blink state
    cursor_blink: core.frontend_rules.Blink = .{}, // .visible: the cursor is drawn
    cursor_blink_timer: c.UINT_PTR = 0, // Timer ID for blink

    /// iCellAge mirrors for the main and every external window, written by
    /// on_cell_age_stamps and read by each renderer's shaded draw.
    cell_age: core.cell_age_store.Stores,
    /// iCellText mirrors, written by on_cell_text_row.
    cell_text: core.cell_text_store.Stores,
    /// One slot per decorated grid id; see ParkedExternalWindow.
    parked_external_windows: [4]?ParkedExternalWindow = .{null} ** 4,

    cursor_is_hand: bool = false, // URL hover: hand cursor
    url_cache_grid: i64 = 0,
    url_cache_row: i32 = 0,
    url_cache_col: i32 = 0,
    // Non-blocking viewport query cache (scrollbar paint/flush/drag paths),
    // keyed by grid_id (-1 for the main/cursor grid). Updated on tryLock
    // success, served stale (at most one flush old) when the core's grid
    // lock is busy -- mirrors macOS's cachedViewports.
    viewport_cache: std.AutoHashMapUnmanaged(i64, ViewportInfo) = .empty,
    // Non-blocking cursor position cache (IME candidate-window positioning).
    // Single slot: IME only ever needs "the current cursor position".
    cursor_pos_cache: struct { grid_id: i64 = -1, row: i32 = -1, col: i32 = -1 } = .{},
    // Scrollbar vertex buffer


    // ext_cmdline: current firstc character (':', '/', '?', etc.)
    cmdline_firstc: u8 = 0,

    // Cached cmdline UI colors (updated when highlights change, avoids core calls during paint)
    // Border uses Search highlight bg, icon uses Comment highlight fg
    cmdline_border_color: [3]f32 = .{ 1.0, 1.0, 0.0 }, // default yellow
    cmdline_icon_color: [3]f32 = .{ 0.5, 0.5, 0.5 }, // default gray

    // Cached highlight group bg colors for external window clear color.
    // Updated in updateExternalWindowColors (UI thread) to avoid grid_mu during WM_PAINT.
    // 0xFFFFFFFF = not set (fall back to colorscheme_bg).
    cached_msg_area_bg: u32 = 0xFFFFFFFF,
    cached_pmenu_bg: u32 = 0xFFFFFFFF,

    // ext_cmdline enabled flag (set from --extcmdline command line arg)
    ext_cmdline_enabled: bool = false,

    // ext_cmdline: saved position for next cmdline window (null = use default center)
    // This enables dragging the cmdline window and remembering its position
    cmdline_saved_x: ?c_int = null,
    cmdline_saved_y: ?c_int = null,

    // ext_messages enabled flag (set from --extmessages command line arg)
    ext_messages_enabled: bool = false,

    // ext_tabline enabled flag (set from --exttabline command line arg)
    ext_tabline_enabled: bool = false,
    tabline_style: TablineStyle = .titlebar,
    sidebar_position_right: bool = false, // false = left, true = right
    sidebar_width_px: u32 = 200,
    // Captionless sidebar (ui/sidebar_caption.zig): the toggle state, the
    // slide (its start and the clock sampled once per tick, GetTickCount64)
    // and the top-edge drag bar.
    sidebar_collapsed: bool = false,
    sidebar_sliding: bool = false,
    sidebar_slide_start_ms: u64 = 0,
    sidebar_slide_now_ms: u64 = 0,
    drag_bar: caption_reveal.DragBar = .{},
    // `titlebar_style = "hidden"` (ui/caption_reveal.zig): the pointer is
    // in the main window's caption band, so its window buttons are drawn.
    caption_buttons_revealed: bool = false,

    // ext_popupmenu: Pmenu bg color (0x00RRGGBB) from on_popupmenu_show callback
    popupmenu_bg_rgb: u32 = 0xFFFFFFFF,
    /// The alpha 'pumblend' asks the popupmenu's fill for (1 = opaque); set
    /// with popupmenu_bg_rgb.
    popupmenu_bg_alpha: f32 = 1.0,

    // Colorscheme default colors (0x00RRGGBB, or 0xFFFFFFFF = not set)
    colorscheme_bg: u32 = 0xFFFFFFFF,
    colorscheme_fg: u32 = 0xFFFFFFFF,
    // A new default bg waiting for the flush commit, so the clear colour
    // changes together with the cells (0xFFFFFFFF = none).
    pending_colorscheme_bg: u32 = 0xFFFFFFFF,
    pending_colorscheme_fg: u32 = 0xFFFFFFFF,

    // Pending title for deferred SetWindowTextW (avoids cross-thread SendMessage deadlock)
    pending_title: [512]u16 = undefined,
    pending_title_len: usize = 0,

    // Deferred SetWindowPos operations (avoids cross-thread WM_SIZE deadlock)
    deferred_win_ops: [MAX_DEFERRED_WIN_OPS]DeferredWinOp = undefined,
    deferred_win_ops_count: usize = 0,

    // ext_windows enabled flag (set from --extwindows command line arg or config)
    ext_windows_enabled: bool = false,

    // WSL mode flags (set from --wsl command line arg or config)
    wsl_mode: bool = false,
    wsl_distro: ?[]const u8 = null,

    // SSH mode flags (set from --ssh command line arg or config)
    ssh_mode: bool = false,
    ssh_host: ?[]const u8 = null,
    ssh_port: ?u16 = null,
    ssh_identity: ?[]const u8 = null,
    ssh_password: ?[]const u8 = null, // Password from dialog (freed after use)

    // Devcontainer mode flags (set from --devcontainer command line arg)
    devcontainer_mode: bool = false,
    devcontainer_workspace: ?[]const u8 = null,
    devcontainer_config: ?[]const u8 = null,
    devcontainer_rebuild: bool = false,
    devcontainer_up_pending: bool = false, // Waiting for devcontainer up to complete
    devcontainer_nvim_started: bool = false, // Nvim started in devcontainer mode

    // Connect mode (--connect-nvim=<addr> or --remote-ui=<addr>): attach to a
    // running Neovim server instead of spawning. When set, doEarlyCoreInit
    // calls zonvie_core_start_connect with this address. Mutually exclusive
    // with wsl/ssh/devcontainer modes (CLI parsing rejects mixed use).
    connect_addr: ?[]const u8 = null,

    // `--dialog`: show the interactive connection dialog (Local / SSH /
    // Devcontainer) at startup instead of spawning immediately. When set,
    // WM_CREATE skips the normal start path and defers WM_APP_DEFERRED_INIT
    // until the dialog resolves; the dialog's Connect populates the ssh_*/
    // devcontainer_*/ext_* fields below, which the deferred-init full path then
    // consumes exactly as if they had come from CLI flags. Distinct from
    // --connect-nvim (attach to a running server).
    connect_dialog: bool = false,

    // Extra arguments to pass to nvim (not recognized as zonvie arguments)
    nvim_extra_args: std.ArrayListUnmanaged([]const u8) = .empty,

    // CLI --nvim override (points into args allocation, no ownership)
    cli_nvim_path: ?[]const u8 = null,

    // Startup timing: first WM_PAINT with nvim content
    first_paint_logged: bool = false,

    // Paint reentrancy guard (UI-thread-only, no lock needed): DXGI
    // Present() can internally pump Win32 messages, which may deliver a
    // reentrant WM_PAINT (main or external window; they share this one
    // App/Renderer) on the same thread while the outer call still holds
    // Renderer.ctx_mu (non-recursive std.Io.Mutex). The reentrant call must
    // skip rendering and instead request follow-up paints once the outer call
    // finishes. A bool intentionally invalidates every surface: multiple
    // distinct HWNDs can reenter one Present, so a single HWND slot loses all
    // but the last request.
    wm_paint_in_progress: bool = false,
    wm_paint_reinvalidate_all: bool = false,

    // Atomic: written by RPC thread (onFlushEnd), read by UI thread
    // (WM_SIZE handler) to gate updateLayoutToCore vs notify_layout_ready.
    window_shown: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    // Atomic: set by the UI thread when the user picks a font in ChooseFontW,
    // read+cleared by the RPC thread in onGuiFont so that explicit pick wins
    // over config.toml [font] precedence (which otherwise ignores the payload).
    font_picker_selection_pending: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    // Base weight/slant of the picked font (valid while the pending flag above
    // is set). Written by the UI thread from the ChooseFontW LOGFONT, applied by
    // onGuiFont so the picked Bold/Italic face becomes the base font.
    picked_font_bold: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    picked_font_italic: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pending_show_window: bool = false,

    // Clipboard request state (for cross-thread clipboard operations)
    clipboard_event: c.HANDLE = null, // Manual-reset event for sync
    // Guards the fields below between the core thread and the UI handler. A
    // handler acts only while clipboard_active_seq still names its request,
    // so one that runs after its caller timed out touches nothing.
    clipboard_mu: std.Io.Mutex = .init,
    clipboard_seq: u32 = 0,
    clipboard_active_seq: u32 = 0,
    // Both directions' payload: a set copies into it before posting. Grown to
    // fit whatever the system clipboard holds. A fixed buffer here
    // truncated large pastes silently, and the core cannot recover what the
    // UI thread never fetched.
    clipboard_buf: []u8 = &.{},
    clipboard_len: usize = 0,
    clipboard_result: c_int = 0,


    // SSH auth prompt state (owned copy - core frees original after callback)
    ssh_prompt_owned: ?[]u8 = null,

    // Persistent query/cache storage for non-blocking visible-grid queries
    // (UI thread only). Capacity grows only when the core reports that the
    // current query buffer cannot hold a complete snapshot; steady-state
    // hit-testing performs no heap work. The published cache is separate so
    // an incomplete query can never replace the last complete snapshot.
    visible_grids_query: std.ArrayListUnmanaged(GridInfo) = .empty,
    cached_visible_grids: std.ArrayListUnmanaged(GridInfo) = .empty,

    // Tray icon for OS notification (balloon notification)
    tray_icon: ?TrayIcon = null,
    // RegisterWindowMessageW("TaskbarCreated"): the shell broadcasts it after
    // Explorer restarts, which drops every notification icon. 0 = unregistered.
    taskbar_created_msg: c.UINT = 0,

    d3d_init_thread: ?std.Thread = null,
    // Set before teardown joins d3d_init_thread. The worker owns any device it
    // creates until it observes this flag and publishes into App.
    d3d_init_cancelled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub const AtlasResetAdmission = render_pipeline_helpers.AtlasResetAdmission;

    /// Create the tray icon on first use, then register it. Never replaces an
    /// existing TrayIcon: a fresh one would reset `added` and its NIM_ADD for
    /// the same (hwnd, uID) would fail. Returns whether the icon is present.
    pub fn ensureTray(self: *App, hwnd: c.HWND) bool {
        if (self.tray_icon == null) self.tray_icon = TrayIcon.init(hwnd);
        return self.tray_icon.?.add();
    }

    /// Height of one grid row: the cell plus 'linespace'. Neovim allows
    /// 'linespace' to be negative to tighten rows under a font that reserves
    /// too much room between lines, so the sum is taken signed and floored —
    /// the layout divides the client area by this to get its row count.
    pub fn rowHeightPx(self: *const App) u32 {
        return rowHeightWithLinespacePx(self.cell_h_px, self.linespace_px);
    }

    /// The published per-grid font of `grid_id`, or null on the global font.
    /// Caller holds `mu`.
    pub fn gridCellPx(self: *const App, grid_id: i64) ?GridFontPx {
        return gridFontIn(&self.grid_fonts, grid_id);
    }

    /// Publish the per-grid fonts staged since the last commit, and stamp the
    /// published table into every layer list this commit promotes, so a paint
    /// pins a grid's rows and its geometry from one commit. Core thread,
    /// `mu` held, before the surfaces' commitFlush.
    pub fn commitGridFonts(self: *App) void {
        if (self.grid_fonts_dirty) publish: {
            self.grid_fonts.ensureTotalCapacity(self.alloc, self.grid_fonts_staged.count()) catch break :publish;
            self.grid_fonts.clearRetainingCapacity();
            var it = self.grid_fonts_staged.iterator();
            while (it.next()) |e| self.grid_fonts.putAssumeCapacity(e.key_ptr.*, e.value_ptr.*);
            // A surface that could not restage retries at the next commit.
            var ok = stampLayerFonts(self.alloc, &self.layout_budget, &self.grid_fonts, &self.surf.tbs, true);
            var ext_it = self.external_windows.valueIterator();
            while (ext_it.next()) |ext| {
                if (!stampLayerFonts(self.alloc, &self.layout_budget, &self.grid_fonts, &ext.*.surf.tbs, true)) ok = false;
            }
            self.grid_fonts_dirty = !ok;
            return;
        }
        _ = stampLayerFonts(self.alloc, &self.layout_budget, &self.grid_fonts, &self.surf.tbs, false);
        var ext_it = self.external_windows.valueIterator();
        while (ext_it.next()) |ext| _ = stampLayerFonts(self.alloc, &self.layout_budget, &self.grid_fonts, &ext.*.surf.tbs, false);
    }

    /// Close paint admission before onAtlasCreate invalidates the atlas.
    /// This is non-blocking because the core callback can hold grid_mu while a
    /// paint is stalled in Present. A busy reader aborts the current flush and
    /// the existing timer retries after the UI reader is no longer active.
    pub fn beginAtlasResetTransaction(self: *App) AtlasResetAdmission {
        return render_pipeline_helpers.tryBeginAtlasReset(
            &self.atlas_reset_active,
            &self.atlas_paint_active,
            &self.shutting_down,
        );
    }

    /// Open paint admission after a successful matching TBS commit. Returns
    /// true when an atlas transaction was active, so onFlushEnd can repaint
    /// every surface whose WM_PAINT was consumed while the gate was closed.
    pub fn endAtlasResetTransaction(self: *App) bool {
        return self.atlas_reset_active.swap(false, .seq_cst);
    }

    /// Acquire the single UI-thread atlas reader. The second active check
    /// closes the race where onAtlasCreate starts between admission checks.
    pub fn beginAtlasPaint(self: *App) bool {
        return render_pipeline_helpers.tryBeginAtlasPaint(
            &self.atlas_reset_active,
            &self.atlas_paint_active,
        );
    }

    pub fn endAtlasPaint(self: *App) void {
        render_pipeline_helpers.endAtlasPaint(&self.atlas_paint_active);
    }

    /// `beginAtlasPaint` for a paint driver: a refused admission (an atlas
    /// reset is committing) leaves the surface owing a full paint, since the
    /// frame it would have drawn pairs old UVs with the new atlas. Both
    /// drivers open their paint with this; the caller still owns the
    /// `endAtlasPaint` defer and whatever it holds at the time.
    pub fn beginAtlasPaintOrRequestFull(self: *App, tbs: *TripleBufferedSurface) bool {
        if (self.beginAtlasPaint()) return true;
        tbs.requestFullPaint();
        return false;
    }

    /// Whether a WM_PAINT arriving now would re-enter a paint or another
    /// owner of the D3D immediate context on this thread: another WM_PAINT
    /// (g.lockContext() is a non-recursive mutex), the shader-animation
    /// timer mid-Present, glow prepare, device-lost recovery, or a resize /
    /// DPI change still holding `mu`. Any of their DXGI calls can pump the
    /// message queue and deliver WM_PAINT reentrantly. Both drivers ask this;
    /// the flush-retry and WM_SIZE gates add external-window creation to it.
    pub fn paintReentrancyBlocked(self: *const App) bool {
        return self.wm_paint_in_progress or
            self.in_present_shader_animation_frame or
            self.glow_prepare_in_progress or
            self.shader_sync_in_progress or
            self.device_lost_recovering or
            self.main_resize_in_progress or
            self.main_dpi_change_in_progress;
    }

    /// Consume a WM_PAINT that `paintReentrancyBlocked` refused: BeginPaint /
    /// EndPaint so Windows stops re-issuing it, no rendering, and a follow-up
    /// paint of every window once the outer call finishes.
    pub fn consumeReentrantPaint(self: *App, hwnd: c.HWND) void {
        var ps_reentrant: c.PAINTSTRUCT = undefined;
        _ = c.BeginPaint(hwnd, &ps_reentrant);
        _ = c.EndPaint(hwnd, &ps_reentrant);
        self.wm_paint_reinvalidate_all = true;
    }

    /// Non-blocking visible grids query with complete-snapshot cache fallback
    /// (UI thread only). Busy, allocation failure, and truncated queries keep
    /// the last complete cache. Buffers grow only when the visible-grid count
    /// exceeds their current size, so steady-state input paths do no heap work.
    pub fn getVisibleGridsCached(self: *App, corep: *zonvie_core) []const GridInfo {
        const initial_capacity = 16;

        if (self.visible_grids_query.items.len == 0) {
            self.visible_grids_query.resize(self.alloc, initial_capacity) catch
                return self.cached_visible_grids.items;
        }
        if (self.cached_visible_grids.capacity < self.visible_grids_query.items.len) {
            self.cached_visible_grids.ensureTotalCapacity(self.alloc, self.visible_grids_query.items.len) catch
                return self.cached_visible_grids.items;
        }

        // One bounded retry publishes a newly grown snapshot without allowing
        // a core whose grid count is changing continuously to stall the UI.
        var attempt: u8 = 0;
        while (attempt < 2) : (attempt += 1) {
            var total_count: usize = 0;
            const result = zonvie_core_try_get_visible_grids_complete(
                corep,
                self.visible_grids_query.items.ptr,
                self.visible_grids_query.items.len,
                &total_count,
            );
            if (result < 0) return self.cached_visible_grids.items;

            const written: usize = @intCast(result);
            if (written > self.visible_grids_query.items.len or written > total_count) {
                return self.cached_visible_grids.items;
            }

            if (written == total_count) {
                self.cached_visible_grids.items.len = written;
                @memcpy(
                    self.cached_visible_grids.items,
                    self.visible_grids_query.items[0..written],
                );
                return self.cached_visible_grids.items;
            }

            // The core returned a valid but truncated snapshot. Grow both
            // persistent buffers, but never expose its partial contents.
            if (total_count <= self.visible_grids_query.items.len or
                total_count > std.math.maxInt(i32))
            {
                return self.cached_visible_grids.items;
            }
            self.visible_grids_query.resize(self.alloc, total_count) catch
                return self.cached_visible_grids.items;
            self.cached_visible_grids.ensureTotalCapacity(self.alloc, total_count) catch
                return self.cached_visible_grids.items;
        }

        return self.cached_visible_grids.items;
    }

    /// The split cards published with TBS set `committed_index`. Read it for
    /// a set the caller pinned (acquireForPaint), or under `mu`.
    pub fn splitOfSet(self: *const App, committed_index: u8) *const split_plan.State {
        return &self.split_sets[committed_index];
    }

    /// Publish the committed cards with the set the main surface just
    /// committed; a set that already holds them is left alone. Core thread,
    /// under `mu`, right after app.surf.tbs.commitFlush.
    pub fn publishSplitWithCommittedSet(self: *App) void {
        const tbs = &self.surf.tbs;
        // committed_index is written by this thread alone (commitFlush).
        if (self.split_set_gen[tbs.committed_index] == self.split_committed_gen) return;
        tbs.rotation_mu.lockUncancelable(core.clock.io());
        const ci = tbs.committed_index;
        // A commit of layers alone keeps the committed set, which a paint may
        // hold: its cards wait for the next set rather than change under it.
        const pinned = tbs.ui_read_refcount[ci] != 0;
        tbs.rotation_mu.unlock(core.clock.io());
        if (pinned or self.split_set_gen[ci] == self.split_committed_gen) return;
        self.split_sets[ci] = self.split_committed;
        self.split_set_gen[ci] = self.split_committed_gen;
    }

    /// Scale a pixel value by the current DPI factor.
    pub fn scalePx(self: *const App, base_px: c_int) c_int {
        return @intFromFloat(@round(@as(f32, @floatFromInt(base_px)) * self.dpi_scale));
    }

    pub fn hasActiveOperation(self: *const App) bool {
        return (render_pipeline_helpers.ActiveOperationFlags{
            .paint = self.wm_paint_in_progress,
            .shader_present = self.in_present_shader_animation_frame,
            .glow_prepare = self.glow_prepare_in_progress,
            .shader_sync = self.shader_sync_in_progress,
            .device_recovery = self.device_lost_recovering,
            .external_create = self.external_window_create_in_progress,
            .main_resize = self.main_resize_in_progress,
            .main_dpi_change = self.main_dpi_change_in_progress,
            .deferred_service = self.deferred_ui_service_in_progress,
        }).any();
    }

    /// Finish a message-pumping operation. Returns
    /// true when this call destroyed `self`; callers must not dereference App again.
    pub fn finishActiveOperation(self: *App) bool {
        if (self.hasActiveOperation()) return false;

        if (self.pending_destroy_after_active_operation) {
            self.pending_destroy_after_active_operation = false;
            self.owned_by_hwnd = false;
            const alloc = self.alloc;
            self.deinit();
            alloc.destroy(self);
            return true;
        }

        if (self.wm_paint_reinvalidate_all) {
            self.wm_paint_reinvalidate_all = false;
            if (self.hwnd) |main_hwnd| {
                _ = c.InvalidateRect(main_hwnd, null, c.FALSE);
            }
            self.mu.lockUncancelable(core.clock.io());
            var it = self.external_windows.valueIterator();
            while (it.next()) |ext_win_ptr| {
                _ = c.InvalidateRect(ext_win_ptr.*.hwnd, null, c.FALSE);
            }
            self.mu.unlock(core.clock.io());
        }
        if (self.shader_sync_deferred) {
            self.shader_sync_deferred = false;
            if (self.hwnd) |main_hwnd| {
                if (self.shader_chains_posted.cmpxchgStrong(false, true, .release, .monotonic) == null and
                    c.PostMessageW(main_hwnd, WM_APP_SHADER_CHAINS, 0, 0) == 0)
                {
                    self.shader_chains_posted.store(false, .release);
                }
            }
        }
        return false;
    }

    pub fn deinit(self: *App) void {
        // Publish shutdown before waiting for the core thread. A core callback
        // may currently be attempting non-blocking atlas reset admission; it
        // must observe this while App and callback-visible fields are alive.
        self.shutting_down.store(true, .release);
        // The startup worker writes d3d_device/d3d_ctx through App. Stop that
        // publication and join it while App is still alive, including shutdown
        // before WM_APP_DEFERRED_INIT had a chance to perform its normal join.
        self.d3d_init_cancelled.store(true, .release);
        if (self.d3d_init_thread) |thr| {
            thr.join();
            self.d3d_init_thread = null;
        }

        // Join the core thread FIRST. zonvie_core_destroy() -> Core.stop() blocks
        // until both the writer thread and the core/RPC thread have fully exited
        // (src/core/nvim_core.zig Core.stop(), joins the writer thread and then
        // the core/RPC thread). This MUST happen before any renderer/TBS/atlas/
        // external-window state is freed below: the core thread's callbacks
        // (on_vertices_row, on_atlas_*, etc.) read and write that state, and can
        // still be executing at the moment deinit() is called (e.g. the
        // force-quit path in windows/window.zig WM_APP_QUIT_TIMEOUT is
        // specifically for a Neovim process that is NOT responding, i.e. very
        // plausibly mid-callback).
        if (self.corep) |p| zonvie_core_destroy(p);
        self.corep = null;
        // No core callbacks or UI paints can remain after the core join and
        // active-operation teardown. Do not carry a failed-flush freeze into
        // destruction diagnostics or any late idempotent cleanup path.
        self.atlas_reset_active.store(false, .seq_cst);
        self.atlas_paint_active.store(false, .seq_cst);

        // Cached AI-agent color-emoji bitmap (tabline idle indicator).
        if (self.tabline_state.agent_emoji_hbm) |hbm| {
            _ = c.DeleteObject(hbm);
            self.tabline_state.agent_emoji_hbm = null;
        }

        // Main surface CPU state (its row buffers live in surf.paint).
        self.surf.surface.deinitCpuState(self.alloc);

        // Triple-buffered surface cleanup (handles slot release + pool deinit)
        self.surf.tbs.deinit(self.alloc);
        self.surf.paint.deinit(self.alloc, &self.row_vb_budget);

        // WM_PAINT(row) scratch
        self.row_tmp_verts.deinit(self.alloc);
        self.wm_paint_rects_snapshot.deinit(self.alloc);
        self.row_valid.deinit(self.alloc);

        // Free remaining ArrayListUnmanaged backing buffers
        self.paint_rects.deinit(self.alloc);
        self.nvim_extra_args.deinit(self.alloc);
        self.viewport_cache.deinit(self.alloc);
        self.visible_grids_query.deinit(self.alloc);
        self.cached_visible_grids.deinit(self.alloc);

        // IME state cleanup
        self.ime_composition_str.deinit(self.alloc);
        self.ime_composition_utf8.deinit(self.alloc);
        self.ime_clause_info.deinit(self.alloc);
        self.grid_fonts_staged.deinit(self.alloc);
        self.grid_fonts.deinit(self.alloc);

        // External windows cleanup
        var ext_it = self.external_windows.iterator();
        while (ext_it.next()) |entry| {
            entry.value_ptr.*.deinit(self.alloc, &self.row_vb_budget);
            self.alloc.destroy(entry.value_ptr.*);
        }
        self.external_windows.deinit(self.alloc);

        self.shader_anim_external_grids.deinit(self.alloc);
        self.shader_anim_external_renderers.deinit(self.alloc);
        self.pending_external_windows.deinit(self.alloc);
        for (self.pending_external_verts.items) |*pv| {
            pv.deinit(self.alloc);
        }
        self.pending_external_verts.deinit(self.alloc);
        self.pending_messages.deinit(self.alloc);
        self.display_messages.deinit(self.alloc);
        self.device_lost_recover_grids.deinit(self.alloc);

        if (self.renderer) |*r| r.deinit();
        self.renderer = null;
        for (&self.parked_external_windows) |*slot| {
            if (slot.*) |*p| {
                _ = c.DestroyWindow(p.hwnd);
                p.renderer.deinit();
            }
            slot.* = null;
        }
        // After every renderer that pointed at it.
        self.cell_age.deinit();
        self.cell_text.deinit();

        // Release App's own reference on the shared D3D11 device/context (the
        // renderer, as of this fix, takes and releases its OWN reference via
        // AddRef/Release in initWithDevice/deinit -- see
        // windows/renderer/d3d11_renderer.zig). Without this, the device
        // would leak by one reference at process exit.
        if (self.d3d_ctx) |p| {
            const rel = p.*.lpVtbl.*.Release orelse null;
            if (rel) |f| _ = f(p);
            self.d3d_ctx = null;
        }
        if (self.d3d_device) |p| {
            const rel = p.*.lpVtbl.*.Release orelse null;
            if (rel) |f| _ = f(p);
            self.d3d_device = null;
        }

        if (self.atlas) |*a| a.deinit();
        self.atlas = null;
        // doEarlyCoreInit stores the metrics renderer here until deferred
        // renderer initialization takes ownership. Startup may fail before
        // that transfer, so App remains the owner of this optional value.
        if (self.early_atlas) |*a| a.deinit();
        self.early_atlas = null;

        // Clipboard event cleanup
        if (self.clipboard_event != null) {
            _ = c.CloseHandle(self.clipboard_event);
            self.clipboard_event = null;
        }
        if (self.clipboard_buf.len != 0) {
            self.alloc.free(self.clipboard_buf);
            self.clipboard_buf = &.{};
        }

        // SSH cleanup
        if (self.ssh_prompt_owned) |buf| {
            self.alloc.free(buf);
            self.ssh_prompt_owned = null;
        }
        if (self.ssh_password) |password| {
            // Clear password from memory
            @memset(@constCast(password), 0);
            self.alloc.free(password);
            self.ssh_password = null;
        }

        // App owns the config strings handed over in main().
        self.config.deinit();
    }
};

// =========================================================================
// App window data helpers
// =========================================================================

pub fn getApp(hwnd: c.HWND) ?*App {
    const ptr = c.GetWindowLongPtrW(hwnd, c.GWLP_USERDATA);
    if (ptr == 0) return null;
    return @ptrFromInt(@as(usize, @bitCast(ptr)));
}

pub fn setApp(hwnd: c.HWND, app_ptr: *App) void {
    _ = c.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, @bitCast(@intFromPtr(app_ptr)));
}

// =========================================================================
// Render helpers (shared by main.zig and external_windows.zig)
// =========================================================================

/// The panel background rule (frontend_rules.panelBg), as macOS uses it.
pub const adjustBrightnessForCmdline = core.frontend_rules.panelBg;

/// Add rectangle vertices (2 triangles = 6 vertices)
pub fn addRectVerts(
    verts: []core.Vertex,
    start_idx: usize,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    color: [4]f32,
    tex: [2]f32,
    grid_id: i64,
) usize {
    const positions = [_][2]f32{
        .{ x, y }, .{ x + w, y }, .{ x + w, y - h }, // Triangle 1
        .{ x, y }, .{ x + w, y - h }, .{ x, y - h }, // Triangle 2
    };

    var idx = start_idx;
    for (positions) |pos| {
        verts[idx] = .{
            .position = pos,
            .texCoord = tex,
            .color = color,
            .grid_id = grid_id,
            .deco_flags = 0,
            .deco_phase = 0,
        };
        idx += 1;
    }
    return idx;
}

/// Add search icon (magnifying glass) vertices using SDF
/// Icon area: top-left (x, y), bottom-right (x+w, y-h)
/// Returns 12 vertices (2 quads: circle + handle, rendered via shader SDF)
pub fn addSearchIconVerts(
    verts: []core.Vertex,
    start_idx: usize,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    color: [4]f32,
    grid_id: i64,
) usize {
    // Same margin percentage for both axes -> visually square on screen
    const margin = 0.15;
    const safe_x = x + w * margin;
    const safe_y = y - h * margin;
    const safe_w = w * (1.0 - 2.0 * margin);
    const safe_h = h * (1.0 - 2.0 * margin);

    var idx = start_idx;

    // Circle quad (6 vertices) - rendered via shader SDF
    // uv.x = -2.0 (ICON_CIRCLE), uv.y = local_x, deco_phase = local_y
    const circle_tex_x: f32 = -2.0;
    const quad_positions = [_][2]f32{
        .{ safe_x, safe_y }, // top-left
        .{ safe_x + safe_w, safe_y }, // top-right
        .{ safe_x, safe_y - safe_h }, // bottom-left
        .{ safe_x + safe_w, safe_y }, // top-right
        .{ safe_x + safe_w, safe_y - safe_h }, // bottom-right
        .{ safe_x, safe_y - safe_h }, // bottom-left
    };
    const local_uvs = [_][2]f32{
        .{ 0.0, 0.0 }, // top-left
        .{ 1.0, 0.0 }, // top-right
        .{ 0.0, 1.0 }, // bottom-left
        .{ 1.0, 0.0 }, // top-right
        .{ 1.0, 1.0 }, // bottom-right
        .{ 0.0, 1.0 }, // bottom-left
    };

    for (quad_positions, local_uvs) |pos, luv| {
        verts[idx] = .{
            .position = pos,
            .texCoord = .{ circle_tex_x, luv[0] }, // uv.y = local_x
            .color = color,
            .grid_id = grid_id,
            .deco_flags = 0,
            .deco_phase = luv[1], // local_y
        };
        idx += 1;
    }

    // Handle quad (6 vertices) - rendered via shader SDF
    // uv.x = -4.0 (ICON_HANDLE), uv.y = local_x, deco_phase = local_y
    const handle_tex_x: f32 = -4.0;

    for (quad_positions, local_uvs) |pos, luv| {
        verts[idx] = .{
            .position = pos,
            .texCoord = .{ handle_tex_x, luv[0] },
            .color = color,
            .grid_id = grid_id,
            .deco_flags = 0,
            .deco_phase = luv[1],
        };
        idx += 1;
    }

    return idx;
}

/// Add a filled rounded rect spanning the given area, using SDF.
/// Area: top-left (x, y), bottom-right (x + w, y - h).
/// Returns 6 vertices (1 quad, rendered via shader SDF).
pub fn addRoundFillVerts(
    verts: []core.Vertex,
    start_idx: usize,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    color: [4]f32,
    grid_id: i64,
) usize {
    var idx = start_idx;

    // uv.x = -7.0 (ICON_ROUND_FILL), uv.y = local_x, deco_phase = local_y
    const fill_tex_x: f32 = -7.0;
    const positions = [_][2]f32{
        .{ x, y }, // top-left
        .{ x + w, y }, // top-right
        .{ x, y - h }, // bottom-left
        .{ x + w, y }, // top-right
        .{ x + w, y - h }, // bottom-right
        .{ x, y - h }, // bottom-left
    };
    const local_uvs = [_][2]f32{
        .{ 0.0, 0.0 },
        .{ 1.0, 0.0 },
        .{ 0.0, 1.0 },
        .{ 1.0, 0.0 },
        .{ 1.0, 1.0 },
        .{ 0.0, 1.0 },
    };

    for (positions, local_uvs) |pos, luv| {
        verts[idx] = .{
            .position = pos,
            .texCoord = .{ fill_tex_x, luv[0] },
            .color = color,
            .grid_id = grid_id,
            .deco_flags = 0,
            .deco_phase = luv[1],
        };
        idx += 1;
    }

    return idx;
}

/// Vertices addCloseBadgeVerts appends: a disc quad and a cross quad.
pub const CLOSE_BADGE_VERTS: usize = 12;

/// One quad spanning top-left (x, y), bottom-right (x + w, y - h) that the
/// shader draws as the SDF icon `marker` (an ICON_* value of main.hlsl).
fn addSdfQuad(verts: []core.Vertex, start_idx: usize, marker: f32, x: f32, y: f32, w: f32, h: f32, color: [4]f32, grid_id: i64) usize {
    const corners = [_][2]f32{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 } };
    for (corners, start_idx..) |uv, i| {
        verts[i] = .{
            .position = .{ x + w * uv[0], y - h * uv[1] },
            .texCoord = .{ marker, uv[0] }, // uv.y = local_x
            .color = color,
            .grid_id = grid_id,
            .deco_flags = 0,
            .deco_phase = uv[1], // local_y
        };
    }
    return start_idx + corners.len;
}

/// The msg_show close badge over the area top-left (x, y), bottom-right
/// (x + w, y - h): a disc of `tint` at `fill_alpha`, and over it a cross at
/// full tint (frontend_rules.msgCloseBadgePaint). Appends CLOSE_BADGE_VERTS.
pub fn addCloseBadgeVerts(verts: []core.Vertex, start_idx: usize, x: f32, y: f32, w: f32, h: f32, tint: [4]f32, fill_alpha: f32, grid_id: i64) usize {
    const disc: [4]f32 = .{ tint[0], tint[1], tint[2], fill_alpha };
    const cross: [4]f32 = .{ tint[0], tint[1], tint[2], 1.0 };
    const idx = addSdfQuad(verts, start_idx, -9.0, x, y, w, h, disc, grid_id); // ICON_DISC
    return addSdfQuad(verts, idx, -10.0, x, y, w, h, cross, grid_id); // ICON_CROSS
}

/// Add the copy button's icon using SDF: two overlapping rounded squares, or
/// the acknowledgement checkmark for a moment after a successful copy. Both
/// share one inset box so they swap in place.
/// Icon area: top-left (x, y), bottom-right (x + w, y - h). The icon is inset
/// so the hover wash drawn across the same area has a margin around it.
/// Returns 6 vertices (1 quad, rendered via shader SDF).
pub fn addCopyIconVerts(
    verts: []core.Vertex,
    start_idx: usize,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    color: [4]f32,
    grid_id: i64,
    copied: bool,
) usize {
    // Same margin percentage for both axes -> visually square on screen
    const margin = 0.16;
    const safe_x = x + w * margin;
    const safe_y = y - h * margin;
    const safe_w = w * (1.0 - 2.0 * margin);
    const safe_h = h * (1.0 - 2.0 * margin);

    var idx = start_idx;

    // uv.x = -6.0 (ICON_COPY) or -8.0 (ICON_CHECK), uv.y = local_x,
    // deco_phase = local_y
    const tex_marker: f32 = if (copied) -8.0 else -6.0;
    const positions = [_][2]f32{
        .{ safe_x, safe_y }, // top-left
        .{ safe_x + safe_w, safe_y }, // top-right
        .{ safe_x, safe_y - safe_h }, // bottom-left
        .{ safe_x + safe_w, safe_y }, // top-right
        .{ safe_x + safe_w, safe_y - safe_h }, // bottom-right
        .{ safe_x, safe_y - safe_h }, // bottom-left
    };
    const local_uvs = [_][2]f32{
        .{ 0.0, 0.0 }, // top-left
        .{ 1.0, 0.0 }, // top-right
        .{ 0.0, 1.0 }, // bottom-left
        .{ 1.0, 0.0 }, // top-right
        .{ 1.0, 1.0 }, // bottom-right
        .{ 0.0, 1.0 }, // bottom-left
    };

    for (positions, local_uvs) |pos, luv| {
        verts[idx] = .{
            .position = pos,
            .texCoord = .{ tex_marker, luv[0] }, // uv.y = local_x
            .color = color,
            .grid_id = grid_id,
            .deco_flags = 0,
            .deco_phase = luv[1], // local_y
        };
        idx += 1;
    }

    return idx;
}

/// Add chevron right icon (>) vertices using SDF
/// Icon area: top-left (x, y), bottom-right (x+w, y-h)
/// Returns 6 vertices (1 quad, rendered via shader SDF)
pub fn addChevronIconVerts(
    verts: []core.Vertex,
    start_idx: usize,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    color: [4]f32,
    grid_id: i64,
) usize {
    // Same margin percentage for both axes -> visually square on screen
    const margin = 0.18;
    const safe_x = x + w * margin;
    const safe_y = y - h * margin;
    const safe_w = w * (1.0 - 2.0 * margin);
    const safe_h = h * (1.0 - 2.0 * margin);

    var idx = start_idx;

    // Chevron quad (6 vertices) - rendered via shader SDF
    // uv.x = -3.0 (ICON_CHEVRON), uv.y = local_x, deco_phase = local_y
    const chevron_tex_x: f32 = -3.0;
    const positions = [_][2]f32{
        .{ safe_x, safe_y }, // top-left
        .{ safe_x + safe_w, safe_y }, // top-right
        .{ safe_x, safe_y - safe_h }, // bottom-left
        .{ safe_x + safe_w, safe_y }, // top-right
        .{ safe_x + safe_w, safe_y - safe_h }, // bottom-right
        .{ safe_x, safe_y - safe_h }, // bottom-left
    };
    const local_uvs = [_][2]f32{
        .{ 0.0, 0.0 }, // top-left
        .{ 1.0, 0.0 }, // top-right
        .{ 0.0, 1.0 }, // bottom-left
        .{ 1.0, 0.0 }, // top-right
        .{ 1.0, 1.0 }, // bottom-right
        .{ 0.0, 1.0 }, // bottom-left
    };

    for (positions, local_uvs) |pos, luv| {
        verts[idx] = .{
            .position = pos,
            .texCoord = .{ chevron_tex_x, luv[0] }, // uv.y = local_x
            .color = color,
            .grid_id = grid_id,
            .deco_flags = 0,
            .deco_phase = luv[1], // local_y
        };
        idx += 1;
    }

    return idx;
}

// =========================================================================
// Layout helpers (shared by main.zig and callbacks.zig)
// =========================================================================

/// Get effective content width (subtracts the scrollbar strip in "column" layout).
///
/// `dpi_scale` is an argument because the two surfaces answer it differently:
/// the main window uses `app.dpi_scale`, an external one uses its own
/// `ext_win.dpi_scale`, which is also the scale its scrollbar is drawn at. The
/// rule itself is the same, and was applied on the main window only — an
/// external window drew a permanently visible scrollbar over its own rightmost
/// text column.
pub fn effectiveContentWidthAt(app: *App, client_width: u32, dpi_scale: f32) u32 {
    if (app.config.scrollbar.isColumn()) {
        const scrollbar_reserved: u32 = @intFromFloat(scrollbarReservedWidth(dpi_scale));
        if (client_width > scrollbar_reserved) {
            return client_width - scrollbar_reserved;
        }
    }
    return client_width;
}

/// The main window's: under split islands, frontend_rules.splitLayoutWidthPx.
pub fn getEffectiveContentWidth(app: *App, client_width: u32) u32 {
    if (sidebar_caption.splitIslands(app)) return core.frontend_rules.splitLayoutWidthPx(
        client_width,
        app.config.scrollbar.isColumn(),
        @intFromFloat(scrollbarReservedWidth(app.dpi_scale)),
        @intCast(@max(0, splitIslandsMetrics(app).margin_px)),
    );
    return effectiveContentWidthAt(app, client_width, app.dpi_scale);
}

/// The split islands metrics the core lays the main window's cards out
/// with, device px: the editor card's margin and padding and the gap
/// between two cards (split_plan.split_gap_pt), each scaled as the editor
/// card's are (App.scalePx).
pub fn splitIslandsMetrics(app: *const App) core.zonvie_split_islands_metrics {
    return .{
        .margin_px = app.scalePx(core.frontend_rules.island_margin_pt),
        .padding_px = app.scalePx(core.frontend_rules.island_padding_pt),
        .gap_px = app.scalePx(split_plan.split_gap_pt),
    };
}

/// Hand the core the split islands' metrics, or turn them off; only on a
/// change, as the core relayouts the main grid on every call. Before the
/// layout it applies them to. UI thread.
pub fn syncSplitIslands(app: *App) void {
    const cp = app.corep orelse return;
    const wanted: ?core.zonvie_split_islands_metrics = if (sidebar_caption.splitIslands(app)) splitIslandsMetrics(app) else null;
    if (std.meta.eql(wanted, app.split_metrics_sent)) return;
    app.split_metrics_sent = wanted;
    core.zonvie_core_set_split_islands(cp, if (wanted) |*m| m else null);
}

/// The main window's client pixels outside its drawable, for
/// render_pipeline_helpers.drawableFromClientPx / clientFromDrawablePx: the
/// sidebar's, a title band's or titlebar tabs' (the DWM custom titlebar is
/// inside the client area), an editor card's margins and padding, and a
/// "column" scrollbar's strip.
pub fn mainChromePx(app: *App) render_pipeline_helpers.MainChromePx {
    const insets = sidebar_caption.gridInsetsPx(app);
    // What the scrollbar takes off any width past its strip, by the rule the
    // renderer's viewport reads (getEffectiveContentWidth): under split
    // islands the strip less the margin handed back.
    const ref_w_px: u32 = 1 << 16;
    const strip_px = ref_w_px - getEffectiveContentWidth(app, ref_w_px);
    return .{
        .w_px = @as(u32, @intCast(insets.left + insets.right)) + strip_px,
        .h_px = @intCast(insets.top + insets.bottom),
    };
}

/// The main window's drawable: what zonvie_core_update_layout_px is handed
/// (drawableFromClientPx of the client area and mainChromePx).
pub fn contentSizePx(hwnd: c.HWND, app: *App) render_pipeline_helpers.SizePx {
    return render_pipeline_helpers.drawableFromClientPx(clientSizePx(hwnd), mainChromePx(app));
}

/// The split map the next paint or a later one draws with, while split
/// islands are on: the one the open flush staged, else the committed one.
/// For sizing the window to a grid Neovim chose, whose layout is the newest.
/// `app.mu` held for as long as the map is read.
pub fn newestSplitMapLocked(app: *const App) ?*const core.SplitMap {
    if (!sidebar_caption.splitIslands(app)) return null;
    const st = if (app.split_staged_new) &app.split_staged else &app.split_committed;
    return if (st.active) &st.map else null;
}

pub fn updateLayoutToCore(hwnd: c.HWND, app: *App) void {
    if (app.corep == null) return;
    syncSplitIslands(app);

    const content = contentSizePx(hwnd, app);
    const w = content.w;
    const h = content.h;

    const cw: u32 = @max(1, app.cell_w_px);
    const ch: u32 = app.rowHeightPx();

    if (applog.isEnabled()) {
        applog.appLog(
            "[win] updateLayoutToCore px=({d},{d}) cell=({d},{d})\n",
            .{ w, h, cw, ch },
        );
        // The grid's place in the client area, in the field form the GUI driver parses.
        const insets = sidebar_caption.gridInsetsPx(app);
        applog.appLog(
            "[grid_insets] left={d} top={d} right={d} bottom={d}\n",
            .{ insets.left, insets.top, insets.right, insets.bottom },
        );
    }

    // The cmdline's width budget goes in with the layout so the flush the
    // layout update retries already sizes the cmdline with it. Zero keeps the
    // value the core has.
    var budget: core.frontend_rules.CmdlineCols = .{ .screen_cols = 0, .default_cols = 0 };
    if (app.hwnd) |main_hwnd| {
        // Chrome that sits beside the cmdline grid inside its own window.
        const cmdline_chrome_w: u32 = @intCast(@max(0, external_windows.externalSurfaceInsetsPx(app, CMDLINE_GRID_ID, app.dpi_scale).w));

        var work_w: u32 = 0;
        if (c.MonitorFromWindow(main_hwnd, c.MONITOR_DEFAULTTONEAREST)) |mon| {
            var mi: c.MONITORINFO = std.mem.zeroes(c.MONITORINFO);
            mi.cbSize = @sizeOf(c.MONITORINFO);
            if (c.GetMonitorInfoW(mon, &mi) != 0) work_w = @intCast(@max(1, mi.rcWork.right - mi.rcWork.left));
        }
        var main_w: u32 = 0;
        var wr: c.RECT = undefined;
        if (c.GetWindowRect(main_hwnd, &wr) != 0) main_w = @intCast(@max(1, wr.right - wr.left));

        budget = core.frontend_rules.cmdlineCols(work_w, main_w, cmdline_chrome_w, @intCast(@max(0, external_windows.cmdlineScreenMarginPx(app))), cw);
    }

    // One try-lock for the layout and both budgets, as the other frontends
    // publish theirs: this runs on the UI thread, mostly from WM_SIZE, and a
    // blocking update waited out the core's flush three times over. Busy means
    // the core is mid-flush with the old layout; the update is owed, so a
    // one-shot timer brings it back. Every input is read again then, so the
    // newest size wins.
    if (core.zonvie_core_try_update_layout_px(app.corep, w, h, cw, ch, budget.screen_cols, budget.default_cols)) return;
    if (c.SetTimer(hwnd, TIMER_LAYOUT_RETRY, LOCK_RETRY_INTERVAL_MS, null) != 0) return;
    // No timer to retry on: wait for the lock rather than lose the update.
    if (budget.screen_cols != 0) core.zonvie_core_set_screen_cols(app.corep, budget.screen_cols);
    if (budget.default_cols != 0) core.zonvie_core_set_cmdline_default_cols(app.corep, budget.default_cols);
    core.zonvie_core_update_layout_px(app.corep, w, h, cw, ch);
}

/// The main grid size a client area implies, or null when the core's own
/// size stands. Pure.
///
/// Contract: the size is what the core will ask for this client before its
/// first layout. The client goes through the one client -> drawable rule
/// (drawableFromClientPx with `chrome`, as contentSizePx does for
/// zonvie_core_update_layout_px) and the drawable through the core's own
/// rule (Core.wantedMainGrid with no layout): whole cells, or under split
/// islands (`split` their metrics) the cells inside the editor card's margin
/// and padding. It is the size nvim_ui_attach goes out with
/// (zonvie_core_notify_layout_ready reads it from the surface), so the
/// core's first layout update for the same client asks Neovim for nothing.
/// Any client, chrome or cell size that changes before the attach must
/// therefore be followed by a call: a size kept from an earlier client (the
/// one before WM_NCCALCSIZE gives the caption to the client area) costs a
/// second resize and a second seed at every start.
///
/// Once the core has sent a size under split islands (`core_sized`), the
/// core's stands: it fits the grid to the cards' gaps and paddings
/// (split_islands.gridSizeFor) and publishes it as on_vertices_row's
/// total_rows, which this size, the editor card's, can differ from;
/// overriding it re-armed the seed on every paint that consumed
/// need_full_seed. On the lattice the two rules are the same one, and the
/// client's size is given at any time.
pub fn clientGridSize(
    split: ?core.zonvie_split_islands_metrics,
    core_sized: bool,
    client: render_pipeline_helpers.SizePx,
    chrome: render_pipeline_helpers.MainChromePx,
    cell_w_px: u32,
    cell_h_px: u32,
) ?struct { rows: u32, cols: u32 } {
    const Core = core.nvim_core.Core;
    const cw: u32 = @max(1, cell_w_px);
    const ch: u32 = @max(1, cell_h_px);
    const d = render_pipeline_helpers.drawableFromClientPx(client, chrome);
    if (split) |m| {
        if (core_sized) return null;
        const want = Core.wantedMainGrid(.{ .margin_px = m.margin_px, .padding_px = m.padding_px, .gap_px = m.gap_px }, null, null, d.w, d.h, cw, ch);
        return .{ .rows = want.rows, .cols = want.cols };
    }
    const want = Core.wantedMainGrid(null, null, null, d.w, d.h, cw, ch);
    return .{ .rows = want.rows, .cols = want.cols };
}

test "clientGridSize: the attach size is what the core asks for the client before its first layout" {
    const Core = core.nvim_core.Core;
    const SizePx = render_pipeline_helpers.SizePx;
    const Chrome = render_pipeline_helpers.MainChromePx;
    const split: core.zonvie_split_islands_metrics = .{ .margin_px = 6, .padding_px = 6, .gap_px = 8 };
    const cfg: core.nvim_core.SplitIslandsConfig = .{ .margin_px = 6, .padding_px = 6, .gap_px = 8 };
    const client: SizePx = .{ .w = 1440, .h = 843 };
    // A 32 px title band; an overlay scrollbar takes no width under split.
    const band: Chrome = .{ .h_px = 32 };

    // Split, client 1440 x 843 at cell 11 x 22: drawable 1440 x 811, less
    // the editor card's 24 px a side pair: 1416 / 11 = 128, 787 / 22 = 35.
    const boot = clientGridSize(split, false, client, band, 11, 22).?;
    try std.testing.expectEqual(@as(u32, 35), boot.rows);
    try std.testing.expectEqual(@as(u32, 128), boot.cols);
    // The client of the same window before its caption joined the client
    // area (1424 x 804) gives another size: the attach must not keep it.
    const framed = clientGridSize(split, false, .{ .w = 1424, .h = 804 }, band, 11, 22).?;
    try std.testing.expectEqual(@as(u32, 34), framed.rows);
    try std.testing.expectEqual(@as(u32, 127), framed.cols);

    // The contract, for the chromes that change the drawable: a title band,
    // a column scrollbar's strip less the margin handed back (16 - 6), a
    // 200 px sidebar. The core's first layout update gets the same drawable
    // and wants the same size: no request follows the attach.
    for ([_]Chrome{ band, .{ .w_px = 10, .h_px = 32 }, .{ .w_px = 200, .h_px = 32 }, .{ .w_px = 210 } }) |chrome| {
        const d = render_pipeline_helpers.drawableFromClientPx(client, chrome);
        const size = clientGridSize(split, false, client, chrome, 11, 22).?;
        const asked = Core.wantedMainGrid(cfg, null, null, d.w, d.h, 11, 22);
        try std.testing.expectEqual(asked.rows, size.rows);
        try std.testing.expectEqual(asked.cols, size.cols);
        try std.testing.expectEqual((d.w - 24) / 11, size.cols);
        try std.testing.expectEqual((d.h - 24) / 22, size.rows);
    }
    const column = clientGridSize(split, false, client, .{ .w_px = 10, .h_px = 32 }, 11, 22).?;
    try std.testing.expectEqual(@as(u32, 127), column.cols);
    const sidebar = clientGridSize(split, false, client, .{ .w_px = 200, .h_px = 32 }, 11, 22).?;
    try std.testing.expectEqual(@as(u32, 110), sidebar.cols);

    // Split with a size from the core: the core's stands.
    try std.testing.expect(clientGridSize(split, true, client, band, 11, 22) == null);

    // Non-split: whole cells of the drawable, before and after the core's
    // size. The editor card's margins and padding are chrome there (24 px
    // across, 32 + 6 + 12 down): 1416 / 11 = 128, 793 / 22 = 36.
    const card: Chrome = .{ .w_px = 24, .h_px = 50 };
    for ([_]bool{ false, true }) |core_sized| {
        const whole = clientGridSize(null, core_sized, client, card, 11, 22).?;
        try std.testing.expectEqual(@as(u32, 36), whole.rows);
        try std.testing.expectEqual(@as(u32, 128), whole.cols);
    }
    // Degenerate sizes stay at least 1 x 1.
    const tiny = clientGridSize(null, false, .{ .w = 1, .h = 1 }, .{}, 11, 0).?;
    try std.testing.expectEqual(@as(u32, 1), tiny.rows);
    try std.testing.expectEqual(@as(u32, 1), tiny.cols);
    const tiny_split = clientGridSize(split, false, .{ .w = 1, .h = 1 }, band, 11, 22).?;
    try std.testing.expectEqual(@as(u32, 1), tiny_split.rows);
    try std.testing.expectEqual(@as(u32, 1), tiny_split.cols);
}

test "clientGridSize: one request after the first flush only where the cards' fit is below the editor card's" {
    const Core = core.nvim_core.Core;
    const cfg: core.nvim_core.SplitIslandsConfig = .{ .margin_px = 6, .padding_px = 6, .gap_px = 8 };
    const metrics: core.split_islands.Metrics = .{ .cell_w_px = 11, .cell_h_px = 22, .margin_px = 6, .padding_px = 6, .gap_px = 8 };
    const split: core.zonvie_split_islands_metrics = .{ .margin_px = 6, .padding_px = 6, .gap_px = 8 };
    // One window, its statusline, the cmdline: the rows need 32 px beside
    // their cells against the editor card's 24, the columns 24 against 24.
    // So the first layout asks for a row fewer exactly when the drawable's
    // height leaves under 8 px past the editor card's rows:
    // (drawable_h - 24) mod 22 < 8.
    var client_h: u32 = 843;
    while (client_h < 843 + 22) : (client_h += 1) {
        const boot = clientGridSize(split, false, .{ .w = 1440, .h = client_h }, .{ .h_px = 32 }, 11, 22).?;
        const one = [_]core.split_islands.SplitRect{.{ .grid_id = 2, .row = 0, .col = 0, .rows = boot.rows - 2, .cols = boot.cols, .has_status = true }};
        const layout = try core.split_islands.layout(&one, boot.rows, boot.cols, metrics, .{});
        const cards = Core.wantedMainGrid(cfg, &layout, null, 1440, client_h - 32, 11, 22);
        const slack_px = (client_h - 32 - 24) % 22;
        try std.testing.expectEqual(boot.cols, cards.cols);
        try std.testing.expectEqual(if (slack_px < 8) boot.rows - 1 else boot.rows, cards.rows);
    }
    // The measured client, 843 px high: 787 mod 22 = 17, no request.
    try std.testing.expect((843 - 32 - 24) % 22 >= 8);
}

/// The main window's client area, at least 1 x 1.
fn clientSizePx(hwnd: c.HWND) render_pipeline_helpers.SizePx {
    var rc: c.RECT = undefined;
    _ = c.GetClientRect(hwnd, &rc);
    return .{
        .w = @intCast(@max(1, rc.right - rc.left)),
        .h = @intCast(@max(1, rc.bottom - rc.top)),
    };
}

/// Sync the surface's rows and columns to the client area by clientGridSize.
/// Until the core has sent a size this is the attach size, so every change
/// of the client, the chrome or the cell size before the attach calls it
/// (WM_SIZE, the font and linespace callbacks, the init paths).
pub fn updateRowsColsFromClientForce(hwnd: c.HWND, app: *App) void {
    const client = clientSizePx(hwnd);
    const chrome = mainChromePx(app);

    const cw: u32 = @max(1, app.cell_w_px);
    const ch: u32 = app.rowHeightPx();

    const split: ?core.zonvie_split_islands_metrics = if (sidebar_caption.splitIslands(app)) splitIslandsMetrics(app) else null;
    const size = clientGridSize(split, app.main_grid_core_sized, client, chrome, cw, ch) orelse return;
    const rows = size.rows;
    const cols = size.cols;

    if (rows != app.surf.surface.rows or cols != app.surf.surface.cols) {
        app.surf.surface.rows = rows;
        app.surf.surface.cols = cols;
        app.seed_pending = true;
        app.seed_clear_pending = true;
        app.row_valid_count = 0;
        app.row_mode_max_row_end = 0;
        app.row_layout_gen +%= 1;
        if (rows != 0) {
            app.row_valid.resize(app.alloc, @intCast(rows), false) catch {};
            app.row_valid.unsetAll();
        } else if (app.row_valid.bit_length != 0) {
            app.row_valid.unsetAll();
        }
        if (applog.isEnabled()) {
            const content = render_pipeline_helpers.drawableFromClientPx(client, chrome);
            applog.appLog(
                "[win] bootstrap rows/cols from client rows={d} cols={d} cell={d}x{d} client={d}x{d} row_mode_max_row_end=0\n",
                .{ rows, cols, cw, ch, content.w, content.h },
            );
        }
    }
}

test "writeFlushRow refuses a row past the write set and marks the one it writes" {
    const alloc = std.testing.allocator;
    var tbs = TripleBufferedSurface{};
    defer tbs.deinit(alloc);
    try std.testing.expect(tbs.beginFlush(alloc));
    const ws = tbs.writeSet();
    ws.rows = 2;
    try std.testing.expect(tbs.prepareRowSyncTracking(alloc, 2));

    try std.testing.expect(!tbs.writeFlushRow(alloc, 5, &.{}));
    try std.testing.expect(ws.row_map.items.len <= 2);

    try std.testing.expect(tbs.writeFlushRow(alloc, 1, &.{}));
    try std.testing.expectEqual(@as(usize, 2), ws.row_map.items.len);
    try std.testing.expect(tbs.sparse_sync.flush_dirty.isSet(1));
    tbs.commitFlush(alloc);
}

/// Test helpers for layer rows living in a TripleBufferedSurface.
const LayerTestProbe = struct {
    fn marker(value: f32) Vertex {
        return .{
            .position = .{ value, value },
            .texCoord = .{ 0, 0 },
            .color = .{ 0, 0, 0, 1 },
            .grid_id = 1,
            .deco_flags = 0,
            .deco_phase = 0,
        };
    }

    /// Stage a root plus one layer per entry of `grids`, each `rows` tall,
    /// stacked at `y_px`.
    fn place(t: *TripleBufferedSurface, a: std.mem.Allocator, b: *core.render_layout.Budget, grids: []const i64, rows: u32, y_px: i32) !void {
        var staged = try t.prepareLayers(a, b, grids.len + 1);
        staged.items[0] = .{ .grid_id = 1, .anchor_grid = 0, .x_px = 0, .y_px = 0, .rows = 10, .cols = 8, .z = 0, .follows_scroll = false };
        for (grids, 1..) |grid, i| {
            staged.items[i] = .{ .grid_id = grid, .anchor_grid = 1, .x_px = 0, .y_px = y_px, .rows = rows, .cols = 8, .z = @intCast(i), .follows_scroll = false };
        }
        t.stageLayers(staged);
    }

    /// One layer row, written the way onVerticesRow writes it.
    fn writeLayer(t: *TripleBufferedSurface, a: std.mem.Allocator, grid: i64, row: u32, value: f32, total_rows: u32) !void {
        if (!t.is_in_flush) try std.testing.expect(t.beginFlush(a));
        try std.testing.expect(t.writeLayerRow(a, grid, row, &.{marker(value)}, total_rows));
    }

    /// What a layer draw reads out of one set: that row's first vertex.
    fn layerMarker(t: *TripleBufferedSurface, set_index: u8, grid: i64, row: usize) ?f32 {
        const lr = t.sets[set_index].layerRows(grid) orelse return null;
        if (row >= lr.row_map.items.len or lr.row_map.items[row].slot == SLOT_NONE) return null;
        const verts = t.pool.slotPtrConst(lr.row_map.items[row].slot).verts.items;
        if (verts.len == 0) return null;
        return verts[0].position[0];
    }

    fn unpin(t: *TripleBufferedSurface, snapshot: *PaintSnapshot) bool {
        snapshot.layers.deinit();
        return t.releaseFromPaint(snapshot.committed_index, snapshot.cursor_index);
    }

    fn damageFor(snapshot: PaintSnapshot, grid: i64) ?*const LayerDamage {
        for (snapshot.layer_damage) |*d| {
            if (d.grid_id == grid) return d;
        }
        return null;
    }
};

test "a paint reads the layer rows of the commit it pinned" {
    // I3: the layer rows rotate with the root's sets, so a commit landing
    // while a paint holds a set cannot change what that paint draws. The old
    // design republished layer rows in place and refused the frame instead.
    const alloc = std.testing.allocator;
    var budget = core.render_layout.Budget{};
    var tbs = TripleBufferedSurface{};
    defer tbs.deinit(alloc);

    try LayerTestProbe.place(&tbs, alloc, &budget, &.{2}, 3, 0);
    try LayerTestProbe.writeLayer(&tbs, alloc, 2, 0, 1.0, 3);
    tbs.commitFlush(alloc);

    var pinned = tbs.acquireForPaint(alloc);
    // Control: the pinned set holds the row this flush wrote.
    try std.testing.expectEqual(@as(?f32, 1.0), LayerTestProbe.layerMarker(&tbs, pinned.committed_index, 2, 0));

    // The next flush rewrites the same row and commits while the paint holds
    // its set.
    try LayerTestProbe.writeLayer(&tbs, alloc, 2, 0, 2.0, 3);
    tbs.commitFlush(alloc);
    try std.testing.expect(tbs.committed_index != pinned.committed_index);
    try std.testing.expectEqual(@as(?f32, 2.0), LayerTestProbe.layerMarker(&tbs, tbs.committed_index, 2, 0));
    try std.testing.expectEqual(@as(?f32, 1.0), LayerTestProbe.layerMarker(&tbs, pinned.committed_index, 2, 0));

    // The release asks for the paint that draws the newer commit.
    try std.testing.expect(LayerTestProbe.unpin(&tbs, &pinned));
    var fresh = tbs.acquireForPaint(alloc);
    defer _ = LayerTestProbe.unpin(&tbs, &fresh);
    try std.testing.expectEqual(@as(?f32, 2.0), LayerTestProbe.layerMarker(&tbs, fresh.committed_index, 2, 0));
    try std.testing.expect(LayerTestProbe.damageFor(fresh, 2).?.rows.isSet(0));
}

test "an aborted flush leaves the committed layer rows and their damage alone" {
    const alloc = std.testing.allocator;
    var budget = core.render_layout.Budget{};
    var tbs = TripleBufferedSurface{};
    defer tbs.deinit(alloc);

    try LayerTestProbe.place(&tbs, alloc, &budget, &.{2}, 3, 0);
    try LayerTestProbe.writeLayer(&tbs, alloc, 2, 0, 1.0, 3);
    tbs.commitFlush(alloc);
    {
        var drain = tbs.acquireForPaint(alloc);
        _ = LayerTestProbe.unpin(&tbs, &drain);
    }

    try LayerTestProbe.writeLayer(&tbs, alloc, 2, 1, 9.0, 3);
    tbs.cancelFlush();

    var pinned = tbs.acquireForPaint(alloc);
    try std.testing.expectEqual(@as(?f32, 1.0), LayerTestProbe.layerMarker(&tbs, pinned.committed_index, 2, 0));
    try std.testing.expectEqual(@as(?f32, null), LayerTestProbe.layerMarker(&tbs, pinned.committed_index, 2, 1));
    try std.testing.expectEqual(@as(usize, 0), pinned.layer_damage.len);
    // A paint still pinned would make the next acquire a nested one, which
    // carries no damage by design.
    _ = LayerTestProbe.unpin(&tbs, &pinned);

    // A later flush must not publish the cancelled row's damage either.
    try LayerTestProbe.writeLayer(&tbs, alloc, 2, 2, 3.0, 3);
    tbs.commitFlush(alloc);
    var next = tbs.acquireForPaint(alloc);
    defer _ = LayerTestProbe.unpin(&tbs, &next);
    const d = LayerTestProbe.damageFor(next, 2).?;
    try std.testing.expect(d.rows.isSet(2));
    try std.testing.expect(!d.rows.isSet(1));
}

test "a layer shift carries the pending damage with the rows" {
    const alloc = std.testing.allocator;
    var budget = core.render_layout.Budget{};
    var tbs = TripleBufferedSurface{};
    defer tbs.deinit(alloc);

    try LayerTestProbe.place(&tbs, alloc, &budget, &.{2}, 6, 0);
    for (0..6) |r| try LayerTestProbe.writeLayer(&tbs, alloc, 2, @intCast(r), @floatFromInt(r), 6);
    tbs.commitFlush(alloc);
    {
        var drain = tbs.acquireForPaint(alloc);
        _ = LayerTestProbe.unpin(&tbs, &drain);
    }

    // Row 3 changes and commits, but no paint takes it yet.
    try LayerTestProbe.writeLayer(&tbs, alloc, 2, 3, 30.0, 6);
    tbs.commitFlush(alloc);

    // Then the grid scrolls up one row; the core resends only the vacated row.
    try std.testing.expect(tbs.beginFlush(alloc));
    try std.testing.expect(tbs.shiftLayerRows(alloc, 2, .{ .row_start = 0, .row_end = 6, .rows_delta = 1, .total_rows = 6, .total_cols = 8 }));
    try LayerTestProbe.writeLayer(&tbs, alloc, 2, 5, 50.0, 6);
    tbs.commitFlush(alloc);

    var pinned = tbs.acquireForPaint(alloc);
    defer _ = LayerTestProbe.unpin(&tbs, &pinned);
    // The rows moved up one: what was row 3 is row 2 now.
    try std.testing.expectEqual(@as(?f32, 30.0), LayerTestProbe.layerMarker(&tbs, pinned.committed_index, 2, 2));
    try std.testing.expectEqual(@as(?f32, 50.0), LayerTestProbe.layerMarker(&tbs, pinned.committed_index, 2, 5));
    const d = LayerTestProbe.damageFor(pinned, 2).?;
    // Its damage went with it, the vacated row is owed, and the rest is a copy.
    try std.testing.expect(d.rows.isSet(2));
    try std.testing.expect(!d.rows.isSet(3));
    try std.testing.expect(d.rows.isSet(5));
    try std.testing.expect(!d.full);
    try std.testing.expectEqual(@as(i32, 1), d.scroll.?.rows_delta);
}

test "a layer's sideways shifts add up across commits until a paint takes them" {
    const alloc = std.testing.allocator;
    var budget = core.render_layout.Budget{};
    var tbs = TripleBufferedSurface{};
    defer tbs.deinit(alloc);
    const region: hscroll_ease.Region = .{ .row = 0, .rows = 6, .col = 2, .cols = 6 };

    try LayerTestProbe.place(&tbs, alloc, &budget, &.{2}, 6, 0);
    for (0..6) |r| try LayerTestProbe.writeLayer(&tbs, alloc, 2, @intCast(r), @floatFromInt(r), 6);
    // The grid's first rows are a row-count change: no shift survives it.
    try std.testing.expect(tbs.wantsLayerHShift(2));
    tbs.noteLayerHShift(2, .{ .cols_delta = 1, .region = region });
    try std.testing.expect(!tbs.wantsLayerHShift(2));
    tbs.commitFlush(alloc);
    {
        var drain = tbs.acquireForPaint(alloc);
        try std.testing.expectEqual(HShiftDamage.reset, LayerTestProbe.damageFor(drain, 2).?.hshift);
        _ = LayerTestProbe.unpin(&tbs, &drain);
    }

    // Two flushes, each resending a row with the view two columns on.
    for (0..2) |_| {
        // A grid the open flush has not written is not asked about.
        try std.testing.expect(tbs.beginFlush(alloc));
        try std.testing.expect(!tbs.wantsLayerHShift(2));
        try LayerTestProbe.writeLayer(&tbs, alloc, 2, 3, 30.0, 6);
        try std.testing.expect(tbs.wantsLayerHShift(2));
        tbs.noteLayerHShift(2, .{ .cols_delta = 2, .region = region });
        tbs.commitFlush(alloc);
    }
    // A flush with no shift leaves the sum alone.
    try LayerTestProbe.writeLayer(&tbs, alloc, 2, 4, 40.0, 6);
    tbs.noteLayerHShift(2, null);
    tbs.commitFlush(alloc);
    {
        var pinned = tbs.acquireForPaint(alloc);
        try std.testing.expectEqual(
            HShiftDamage{ .shift = .{ .cols_delta = 4, .region = region } },
            LayerTestProbe.damageFor(pinned, 2).?.hshift,
        );
        _ = LayerTestProbe.unpin(&tbs, &pinned);
    }

    // A row shift in the same flush wins, whichever the core reports first.
    try LayerTestProbe.writeLayer(&tbs, alloc, 2, 3, 31.0, 6);
    tbs.noteLayerHShift(2, .{ .cols_delta = 1, .region = region });
    try std.testing.expect(tbs.shiftLayerRows(alloc, 2, .{ .row_start = 0, .row_end = 6, .rows_delta = 1, .total_rows = 6, .total_cols = 8 }));
    tbs.commitFlush(alloc);
    var pinned = tbs.acquireForPaint(alloc);
    defer _ = LayerTestProbe.unpin(&tbs, &pinned);
    try std.testing.expectEqual(HShiftDamage.reset, LayerTestProbe.damageFor(pinned, 2).?.hshift);
}

test "a sideways seed keeps the text area's row buffers and hands the rows the slot's spares" {
    const alloc = std.testing.allocator;
    // Never dereferenced: the plan only moves the pointers.
    const fake = struct {
        fn vb(n: usize) *c.ID3D11Buffer {
            return @ptrFromInt(0x1000 * (n + 1));
        }
    };
    var rows: [4]RowVB = undefined;
    for (&rows, 0..) |*r, i| r.* = .{ .vb = fake.vb(i), .vb_bytes = 64, .uploaded_slot = @intCast(i), .uploaded_ver = 1, .uploaded_len = 6, .uploaded_origin_row = @intCast(i) };
    // Row 2 was drawn empty since its buffer was last filled.
    forgetRowVBContent(&rows[2]);

    var h: GridHEase = .{};
    defer h.deinit(alloc);
    const ein: LayerEaseInput = .{ .now_ns = 1, .mousescroll_ver = 3, .mousescroll_hor = 6, .animation = true, .large_jump = .snap };
    const region: hscroll_ease.Region = .{ .row = 1, .rows = 3, .col = 2, .cols = 20 };
    var terms: render_pipeline_helpers.HEaseTerms = .{
        .damage = .{ .shift = .{ .cols_delta = 2, .region = region } },
        .rows_moved = false,
        .animation = true,
        .grid_eases = true,
        .vertical_moving = false,
        .grid_rows = 4,
        .grid_cols = 22,
    };
    h.plan(alloc, terms, &rows, ein, 10);
    try std.testing.expect(h.easing and h.moving());
    try std.testing.expectEqual([2]u32{ 1, 4 }, h.regionRows(4));
    try std.testing.expectEqual(@as(i32, 20), h.passes.new_dx_px);
    try std.testing.expectEqual(@as(i32, 0), h.passes.old_slot);
    // Row 0 is outside the text area and keeps its buffer; rows 1..3 went
    // to the slot and wait for an upload.
    try std.testing.expectEqual(@as(?*c.ID3D11Buffer, fake.vb(0)), rows[0].vb);
    for (rows[1..], 1..) |r, i| {
        try std.testing.expectEqual(@as(?*c.ID3D11Buffer, null), r.vb);
        try std.testing.expectEqual(SLOT_NONE, r.uploaded_slot);
        try std.testing.expectEqual(@as(?*c.ID3D11Buffer, fake.vb(i)), h.kept[0].items[i - 1].vb);
    }
    try std.testing.expectEqual(@as(usize, 6), h.kept[0].items[0].uploaded_len);
    // The row drawn empty holds no picture to draw.
    try std.testing.expectEqual(@as(usize, 0), h.kept[0].items[1].uploaded_len);

    // A row shift lands the ease at once; the frame after is still drawn
    // whole, at rest.
    terms.damage = .none;
    terms.rows_moved = true;
    h.plan(alloc, terms, &rows, ein, 10);
    try std.testing.expect(h.easing and !h.moving());
    try std.testing.expectEqual([2]u32{ 0, 0 }, h.regionRows(4));
    try std.testing.expectEqual(@as(i32, -1), h.passes.old_slot);
    terms.rows_moved = false;
    h.plan(alloc, terms, &rows, ein, 10);
    try std.testing.expect(!h.easing);
}

test "a commit merges layer damage whose recycled entries differ in length" {
    // Damage entries are recycled by position and only ever grow, so the
    // pending and flush entries for one grid can carry different bit lengths.
    const alloc = std.testing.allocator;
    var budget = core.render_layout.Budget{};
    var tbs = TripleBufferedSurface{};
    defer tbs.deinit(alloc);

    try LayerTestProbe.place(&tbs, alloc, &budget, &.{ 2, 3, 4 }, 6, 0);
    try LayerTestProbe.writeLayer(&tbs, alloc, 2, 0, 1.0, 6);
    tbs.commitFlush(alloc);
    try LayerTestProbe.writeLayer(&tbs, alloc, 3, 0, 1.0, 6);
    tbs.commitFlush(alloc);
    {
        var drain = tbs.acquireForPaint(alloc);
        _ = LayerTestProbe.unpin(&tbs, &drain);
    }

    // Grid 3 lands in a fresh 3-bit flush entry but a recycled 6-bit pending one.
    try LayerTestProbe.writeLayer(&tbs, alloc, 4, 0, 1.0, 6);
    try LayerTestProbe.writeLayer(&tbs, alloc, 3, 2, 2.0, 3);
    tbs.commitFlush(alloc);

    var pinned = tbs.acquireForPaint(alloc);
    defer _ = LayerTestProbe.unpin(&tbs, &pinned);
    try std.testing.expect(LayerTestProbe.damageFor(pinned, 3).?.rows.isSet(2));
    try std.testing.expect(LayerTestProbe.damageFor(pinned, 4).?.rows.isSet(0));
}

test "a layer the layout no longer places releases its rows at commit" {
    const alloc = std.testing.allocator;
    var budget = core.render_layout.Budget{};
    var tbs = TripleBufferedSurface{};
    defer tbs.deinit(alloc);

    try LayerTestProbe.place(&tbs, alloc, &budget, &.{ 2, 3 }, 2, 0);
    try LayerTestProbe.writeLayer(&tbs, alloc, 2, 0, 1.0, 2);
    try LayerTestProbe.writeLayer(&tbs, alloc, 3, 0, 1.0, 2);
    tbs.commitFlush(alloc);
    try std.testing.expect(tbs.sets[tbs.committed_index].layerRows(3) != null);

    try LayerTestProbe.place(&tbs, alloc, &budget, &.{2}, 2, 0);
    try LayerTestProbe.writeLayer(&tbs, alloc, 2, 1, 2.0, 2);
    tbs.commitFlush(alloc);
    const set = &tbs.sets[tbs.committed_index];
    try std.testing.expect(set.layerRows(2) != null);
    try std.testing.expect(set.layerRows(3) == null);
}

test "a layer that shrinks drops the rows past its height" {
    const alloc = std.testing.allocator;
    var budget = core.render_layout.Budget{};
    var tbs = TripleBufferedSurface{};
    defer tbs.deinit(alloc);

    try LayerTestProbe.place(&tbs, alloc, &budget, &.{2}, 3, 0);
    for (0..3) |r| try LayerTestProbe.writeLayer(&tbs, alloc, 2, @intCast(r), 1.0, 3);
    tbs.commitFlush(alloc);
    try std.testing.expectEqual(@as(usize, 3), tbs.sets[tbs.committed_index].layerRows(2).?.row_map.items.len);

    try LayerTestProbe.writeLayer(&tbs, alloc, 2, 0, 1.0, 1);
    tbs.commitFlush(alloc);
    try std.testing.expectEqual(@as(usize, 1), tbs.sets[tbs.committed_index].layerRows(2).?.row_map.items.len);
}

test "a paint draws content when a root row or a layer's damaged row is drawn" {
    const alloc = std.testing.allocator;
    var list: LayerDamageList = .{};
    defer list.deinit(alloc);
    try std.testing.expect(!paintDrawsContentRows(&.{}, list.slice()));
    try std.testing.expect(paintDrawsContentRows(&.{3}, list.slice()));
    // A layer the commit touched without naming a row draws nothing.
    const d = list.getOrAdd(alloc, 2, 20) orelse return error.OutOfMemory;
    try std.testing.expect(!paintDrawsContentRows(&.{}, list.slice()));
    d.rows.set(7);
    try std.testing.expect(paintDrawsContentRows(&.{}, list.slice()));
    d.rows.unset(7);
    d.full = true;
    try std.testing.expect(paintDrawsContentRows(&.{}, list.slice()));
}

test "a layer that moves is redrawn whole" {
    const alloc = std.testing.allocator;
    var budget = core.render_layout.Budget{};
    var tbs = TripleBufferedSurface{};
    defer tbs.deinit(alloc);

    try LayerTestProbe.place(&tbs, alloc, &budget, &.{2}, 3, 0);
    try LayerTestProbe.writeLayer(&tbs, alloc, 2, 0, 1.0, 3);
    tbs.commitFlush(alloc);
    {
        var drain = tbs.acquireForPaint(alloc);
        _ = LayerTestProbe.unpin(&tbs, &drain);
    }

    // Control: the same placement again owes nothing.
    try LayerTestProbe.place(&tbs, alloc, &budget, &.{2}, 3, 0);
    tbs.commitFlush(alloc);
    {
        var same = tbs.acquireForPaint(alloc);
        defer _ = LayerTestProbe.unpin(&tbs, &same);
        try std.testing.expect(LayerTestProbe.damageFor(same, 2) == null);
    }

    try LayerTestProbe.place(&tbs, alloc, &budget, &.{2}, 3, 40);
    tbs.commitFlush(alloc);
    var moved = tbs.acquireForPaint(alloc);
    defer _ = LayerTestProbe.unpin(&tbs, &moved);
    try std.testing.expect(LayerTestProbe.damageFor(moved, 2).?.full);
}

test "a per-grid font reaches the layers with the commit, and is redrawn whole" {
    const alloc = std.testing.allocator;
    var budget = core.render_layout.Budget{};
    var tbs = TripleBufferedSurface{};
    defer tbs.deinit(alloc);
    var fonts: GridFonts = .empty;
    defer fonts.deinit(alloc);

    try LayerTestProbe.place(&tbs, alloc, &budget, &.{ 2, 3 }, 3, 0);
    try LayerTestProbe.writeLayer(&tbs, alloc, 2, 0, 1.0, 3);
    tbs.commitFlush(alloc);
    {
        var drain = tbs.acquireForPaint(alloc);
        _ = LayerTestProbe.unpin(&tbs, &drain);
    }

    // Control: an unchanged (empty) table restages nothing.
    try std.testing.expect(stampLayerFonts(alloc, &budget, &fonts, &tbs, true));
    try std.testing.expect(tbs.flush_layers == null);

    // A font arrives between flushes: no layout comes with it.
    try fonts.put(alloc, 2, .{ .font_id = 1, .cell_w_px = 12, .cell_h_px = 24, .extent_w_px = 100, .extent_h_px = 80 });
    try std.testing.expect(stampLayerFonts(alloc, &budget, &fonts, &tbs, true));
    try std.testing.expect(tbs.flush_layers != null);
    // Not visible before the commit.
    for (tbs.committed_layers.slice()) |l| try std.testing.expectEqual(@as(u32, 0), l.font_cell_h_px);
    tbs.commitFlush(alloc);

    var pinned = tbs.acquireForPaint(alloc);
    defer _ = LayerTestProbe.unpin(&tbs, &pinned);
    const layers = pinned.layers.slice();
    try std.testing.expectEqual(@as(u32, 24), layers[1].font_cell_h_px);
    try std.testing.expectEqual(@as(u32, 80), layers[1].font_extent_h_px);
    try std.testing.expectEqual(@as(u32, 0), layers[2].font_cell_h_px);
    try std.testing.expect(LayerTestProbe.damageFor(pinned, 2).?.full);
    try std.testing.expect(LayerTestProbe.damageFor(pinned, 3) == null);

    // A layout staged in a later flush is stamped too.
    try LayerTestProbe.place(&tbs, alloc, &budget, &.{ 2, 3 }, 3, 0);
    try std.testing.expect(stampLayerFonts(alloc, &budget, &fonts, &tbs, false));
    try std.testing.expectEqual(@as(u32, 12), tbs.flush_layers.?.items[1].font_cell_w_px);
    tbs.cancelFlush();
}

test "a root row is clipped to its damage band" {
    // A band whose edges fall inside the root's 25 px rows, as a font
    // layer's own row lattice leaves them; unclipped, the root's rows 1 and 3
    // would erase font rows the band does not redraw.
    const bands = [_]core.damage_bands.Band{.{ .top_px = 50, .bottom_px = 84 }};
    const y_offset: i32 = 10;
    const h: i32 = 25;
    const cases = [_]struct { row: u32, drawn: bool, top: i32 = 0, bottom: i32 = 0 }{
        // Reached only through the band's extra row: nothing left to draw.
        .{ .row = 1, .drawn = false },
        .{ .row = 2, .drawn = true, .top = 60, .bottom = 85 },
        .{ .row = 3, .drawn = true, .top = 85, .bottom = 94 },
    };
    for (cases) |cs| {
        const top = y_offset + @as(i32, @intCast(cs.row)) * h;
        var sc: c.D3D11_RECT = .{ .left = 0, .top = top, .right = 100, .bottom = top + h };
        try std.testing.expectEqual(cs.drawn, clipRootRowToBand(&sc, &bands, y_offset, 0, cs.row, h));
        if (cs.drawn) {
            try std.testing.expectEqual(cs.top, sc.top);
            try std.testing.expectEqual(cs.bottom, sc.bottom);
        }
    }
    // Without bands (a surface with no layers) the row keeps its scissor.
    var sc: c.D3D11_RECT = .{ .left = 0, .top = 35, .right = 100, .bottom = 60 };
    try std.testing.expect(clipRootRowToBand(&sc, &.{}, y_offset, 0, 1, h));
    try std.testing.expectEqual(@as(i32, 35), sc.top);
    try std.testing.expectEqual(@as(i32, 60), sc.bottom);
}

test "a font grid's last row owns its bottom margin and is clipped to its extent" {
    const base: SurfaceLayer = .{ .grid_id = 2, .anchor_grid = 1, .x_px = 0, .y_px = 100, .rows = 3, .cols = 10, .z = 1, .follows_scroll = false };
    // Control: the surface's lattice.
    try std.testing.expectEqual([2]i32{ 20, 40 }, base.rowsBandPx(1, 2, 20));
    try std.testing.expectEqual([2]i32{ 0, 60 }, base.rowsBandPx(0, 3, 20));
    try std.testing.expectEqual(@as(i32, 80), base.widthPx(8));

    // Resize mode: 3 rows of 24 px in an 80 px frame leave an 8 px margin.
    var resized = base;
    resized.font_cell_w_px = 9;
    resized.font_cell_h_px = 24;
    resized.font_extent_w_px = 95;
    resized.font_extent_h_px = 80;
    try std.testing.expectEqual(@as(i32, 24), resized.rowHeightPx(20));
    try std.testing.expectEqual(@as(i32, 95), resized.widthPx(8));
    try std.testing.expectEqual([2]i32{ 24, 48 }, resized.rowsBandPx(1, 2, 20));
    try std.testing.expectEqual([2]i32{ 48, 80 }, resized.rowsBandPx(2, 3, 20));
    // Below the extent: nothing.
    try std.testing.expectEqual(@as(?[2]u32, null), resized.rowsForBand(.{ .top_px = 300, .bottom_px = 320 }, 100, 3, 20));

    // A margin taller than a row (a grid clamped to the row ceiling): a band
    // over the margin alone, past the one-row slack, still reaches the last row.
    var clamped = base;
    clamped.rows = 1;
    clamped.font_cell_h_px = 10;
    clamped.font_extent_h_px = 50;
    try std.testing.expectEqual(@as(?[2]u32, .{ 0, 0 }), clamped.rowsForBand(.{ .top_px = 145, .bottom_px = 150 }, 100, 1, 20));
    // Without the margin rule the same band reaches nothing.
    try std.testing.expectEqual(@as(?[2]u32, null), core.damage_bands.layerRowsForBand(.{ .top_px = 145, .bottom_px = 150 }, 100, 1, 10));

    // An extent shorter than rows x cell: 3 rows of 30 px clipped to 60 px.
    var viewed = base;
    viewed.font_cell_h_px = 30;
    viewed.font_extent_h_px = 60;
    try std.testing.expectEqual([2]i32{ 30, 60 }, viewed.rowsBandPx(1, 2, 20));
    try std.testing.expectEqual([2]i32{ 60, 60 }, viewed.rowsBandPx(2, 3, 20));
}

test "a root grid in its own font draws its bottom margin with its last row" {
    // Control: no font, every row is one row tall.
    try std.testing.expectEqual([2]i32{ 48, 72 }, rootRowBandPx(2, 3, 24, 0));
    // 3 rows of 24 px in an 80 px frame: the last row reaches the extent.
    try std.testing.expectEqual([2]i32{ 24, 48 }, rootRowBandPx(1, 3, 24, 80));
    try std.testing.expectEqual([2]i32{ 48, 80 }, rootRowBandPx(2, 3, 24, 80));
}

test "the cursor grid's cell, and a row height with linespace" {
    var font_layer: SurfaceLayer = .{ .grid_id = 4, .anchor_grid = 1, .x_px = 0, .y_px = 0, .rows = 2, .cols = 2, .z = 1, .follows_scroll = false };
    font_layer.font_cell_w_px = 11;
    font_layer.font_cell_h_px = 23;
    const layers = [_]SurfaceLayer{
        .{ .grid_id = 1, .anchor_grid = 0, .x_px = 0, .y_px = 0, .rows = 10, .cols = 10, .z = 0, .follows_scroll = false },
        font_layer,
    };
    try std.testing.expectEqual([2]i32{ 8, 16 }, layerCellPx(&layers, 1, 8, 16));
    try std.testing.expectEqual([2]i32{ 11, 23 }, layerCellPx(&layers, 4, 8, 16));
    try std.testing.expectEqual([2]i32{ 8, 16 }, layerCellPx(&layers, 9, 8, 16));
    try std.testing.expectEqual(@as(u32, 21), rowHeightWithLinespacePx(18, 3));
    try std.testing.expectEqual(@as(u32, 1), rowHeightWithLinespacePx(2, -5));
}

/// A committed set holding `rows_each[i]` empty rows for grid `grids[i]`, and
/// a paint state that already drew them, for the plan tests below.
const LayerPlanFixture = struct {
    tbs: TripleBufferedSurface = .{},
    paint: SurfacePaintState = .{},
    budget: RowVBPhysicalBudget = .{},
    damage: LayerDamageList = .{},
    layout_budget_unused: core.render_layout.Budget = .{},

    fn init(self: *LayerPlanFixture, a: std.mem.Allocator, grids: []const i64, rows_each: []const u32, layers: []const SurfaceLayer) !void {
        try std.testing.expect(self.tbs.beginFlush(a));
        for (grids, rows_each) |grid, n| {
            for (0..n) |r| try std.testing.expect(self.tbs.writeLayerRow(a, grid, @intCast(r), &.{}, n));
        }
        // Commit without a layout: pruning keeps only what the committed
        // layout places, and these tests hand the layers to the plan directly.
        var staged = try self.tbs.prepareLayers(a, &self.layout_budget_unused, layers.len);
        @memcpy(staged.items[0..layers.len], layers);
        self.tbs.stageLayers(staged);
        self.tbs.commitFlush(a);
        try self.paint.syncLayers(a, &self.budget, layers);
        for (grids, rows_each) |grid, n| self.paint.layerState(grid).?.last_drawn_rows = n;
    }

    fn src(self: *LayerPlanFixture, a: std.mem.Allocator) LayerFrameSource {
        return .{
            .set = &self.tbs.sets[self.tbs.committed_index],
            .pool = &self.tbs.pool,
            .damage = self.damage.slice(),
            .paint = &self.paint,
            .alloc = a,
            .budget = &self.budget,
        };
    }

    fn deinit(self: *LayerPlanFixture, a: std.mem.Allocator) void {
        self.paint.deinit(a, &self.budget);
        self.damage.deinit(a);
        self.tbs.deinit(a);
    }
};

/// Run planLayerFrame over `fx` the way drawSurfaceRowPass does, with a root
/// that owes nothing of its own.
fn planForTest(
    fx: *LayerPlanFixture,
    a: std.mem.Allocator,
    layers: []const SurfaceLayer,
    row_h_px: i32,
    cell_w_px: i32,
    cursor_grid: i64,
    cursor_erase_rows: [2]?u32,
    rows_to_draw: *std.ArrayListUnmanaged(u32),
    scratch: *std.ArrayListUnmanaged(u32),
) !void {
    var g: d3d11.Renderer = undefined;
    g.height = 1000;
    try planLayerFrame(&g, fx.src(a), layers, .{
        .x_offset = 0,
        .y_offset = 0,
        .content_right = 400,
        .content_height = @intCast(layers[0].rows * @as(u32, @intCast(row_h_px))),
        .row_h_px = row_h_px,
        .cell_w_px = cell_w_px,
        .preserve_back = true,
        .cursor_grid = cursor_grid,
        .last_cursor_row = null,
        .cursor_erase_rows = cursor_erase_rows,
        .rows_to_draw = rows_to_draw,
        .scroll_rows_merge_scratch = scratch,
        .root_rows = layers[0].rows,
        .log_enabled = false,
    });
}

test "a buffer-tracking float rides its anchor window's ease" {
    const alloc = std.testing.allocator;
    var layers = [_]SurfaceLayer{
        .{ .grid_id = 1, .anchor_grid = 0, .x_px = 0, .y_px = 0, .rows = 20, .cols = 20, .z = 0, .follows_scroll = false },
        .{ .grid_id = 2, .anchor_grid = 1, .x_px = 0, .y_px = 0, .rows = 20, .cols = 20, .z = 1, .follows_scroll = false },
        .{ .grid_id = 3, .anchor_grid = 2, .x_px = 0, .y_px = 60, .rows = 2, .cols = 5, .z = 2, .follows_scroll = true, .is_float = true },
    };
    var paint: SurfacePaintState = .{};
    var budget: RowVBPhysicalBudget = .{};
    defer paint.deinit(alloc, &budget);
    try paint.syncLayers(alloc, &budget, &layers);
    const anchor = &paint.layerState(2).?.ease;

    // Control: the anchor at rest moves nothing.
    try std.testing.expectEqual(@as(i32, 0), followScrollDyPx(&paint, layers[2], &layers));

    // Easing, the float moves by the anchor's offset, rounded to a pixel.
    anchor.easing = true;
    anchor.offset_px = 33.6;
    try std.testing.expectEqual(@as(i32, 34), followScrollDyPx(&paint, layers[2], &layers));
    anchor.offset_px = -12.4;
    try std.testing.expectEqual(@as(i32, -12), followScrollDyPx(&paint, layers[2], &layers));

    // Easing in its own right, the float keeps its own offset.
    paint.layerState(3).?.ease.easing = true;
    try std.testing.expectEqual(@as(i32, 0), followScrollDyPx(&paint, layers[2], &layers));
    paint.layerState(3).?.ease.easing = false;

    // A float fixed to its window stays put.
    layers[2].follows_scroll = false;
    try std.testing.expectEqual(@as(i32, 0), followScrollDyPx(&paint, layers[2], &layers));
    layers[2].follows_scroll = true;

    // Anchored to a float, it does not follow.
    layers[1].is_float = true;
    try std.testing.expectEqual(@as(i32, 0), followScrollDyPx(&paint, layers[2], &layers));
    layers[1].is_float = false;

    // Anchored to the root, it rides the root's ease.
    layers[2].anchor_grid = 1;
    anchor.easing = false;
    try std.testing.expectEqual(@as(i32, 0), followScrollDyPx(&paint, layers[2], &layers));
    paint.root_ease.easing = true;
    paint.root_ease.offset_px = 20;
    try std.testing.expectEqual(@as(i32, 20), followScrollDyPx(&paint, layers[2], &layers));
}

test "a float moved by its anchor's ease is drawn whole and damages the place it left" {
    const alloc = std.testing.allocator;
    const row_h_px: i32 = 10;
    const layers = [_]SurfaceLayer{
        .{ .grid_id = 1, .anchor_grid = 0, .x_px = 0, .y_px = 0, .rows = 20, .cols = 20, .z = 0, .follows_scroll = false },
        .{ .grid_id = 3, .anchor_grid = 1, .x_px = 0, .y_px = 6 * row_h_px, .rows = 2, .cols = 5, .z = 1, .follows_scroll = true, .is_float = true },
    };
    var fx = LayerPlanFixture{};
    defer fx.deinit(alloc);
    try fx.init(alloc, &.{3}, &.{2}, &layers);
    var rows_to_draw: std.ArrayListUnmanaged(u32) = .empty;
    defer rows_to_draw.deinit(alloc);
    var scratch: std.ArrayListUnmanaged(u32) = .empty;
    defer scratch.deinit(alloc);
    const contains = struct {
        fn f(rows: []const u32, row: u32) bool {
            return std.mem.indexOfScalar(u32, rows, row) != null;
        }
    }.f;

    // Control: no ease, the float is drawn where it is placed and owes nothing.
    try planForTest(&fx, alloc, &layers, row_h_px, 8, 1, .{ null, null }, &rows_to_draw, &scratch);
    try std.testing.expectEqual(@as(i32, 60), fx.paint.drawn_layers.items[1].y_px);
    try std.testing.expect(!fx.paint.layerState(3).?.draw_all);

    // The anchor eases 2 rows down: the float is drawn there, whole, and the
    // rows it left (6..7) are redrawn with the rows it covers now (8..9).
    fx.paint.root_ease.easing = true;
    fx.paint.root_ease.offset_px = 2 * row_h_px;
    rows_to_draw.clearRetainingCapacity();
    try planForTest(&fx, alloc, &layers, row_h_px, 8, 1, .{ null, null }, &rows_to_draw, &scratch);
    try std.testing.expectEqual(@as(i32, 80), fx.paint.drawn_layers.items[1].y_px);
    try std.testing.expect(fx.paint.layerState(3).?.draw_all);
    try std.testing.expect(contains(rows_to_draw.items, 6));
    try std.testing.expect(contains(rows_to_draw.items, 9));

    // The frame that brings the ease to rest puts it back and damages 8..9.
    fx.paint.root_ease.offset_px = 0;
    rows_to_draw.clearRetainingCapacity();
    try planForTest(&fx, alloc, &layers, row_h_px, 8, 1, .{ null, null }, &rows_to_draw, &scratch);
    try std.testing.expectEqual(@as(i32, 60), fx.paint.drawn_layers.items[1].y_px);
    try std.testing.expect(fx.paint.layerState(3).?.draw_all);
    try std.testing.expect(contains(rows_to_draw.items, 9));

    // At rest it owes nothing again.
    fx.paint.root_ease.easing = false;
    rows_to_draw.clearRetainingCapacity();
    try planForTest(&fx, alloc, &layers, row_h_px, 8, 1, .{ null, null }, &rows_to_draw, &scratch);
    try std.testing.expect(!fx.paint.layerState(3).?.draw_all);
    try std.testing.expectEqual(@as(usize, 0), rows_to_draw.items.len);
}

test "a layer's cursor row is repainted over the layers above it" {
    // A float sits over the rows the cursor's own grid owns. Repainting the
    // cursor's row rewrites the whole row rectangle, float pixels included, so
    // the float has to redraw those rows too, or it keeps the hole until
    // something else redraws it.
    const alloc = std.testing.allocator;
    const row_h_px: i32 = 10;
    const cell_w_px: i32 = 8;

    const layers = [_]SurfaceLayer{
        .{ .grid_id = 1, .anchor_grid = 0, .x_px = 0, .y_px = 0, .rows = 10, .cols = 20, .z = 0, .follows_scroll = false },
        .{ .grid_id = 2, .anchor_grid = 1, .x_px = 0, .y_px = 0, .rows = 10, .cols = 20, .z = 1, .follows_scroll = false },
        .{ .grid_id = 3, .anchor_grid = 1, .x_px = 0, .y_px = 6 * row_h_px, .rows = 2, .cols = 10, .z = 2, .follows_scroll = false },
    };
    var fx = LayerPlanFixture{};
    defer fx.deinit(alloc);
    try fx.init(alloc, &.{ 2, 3 }, &.{ 10, 2 }, &layers);
    var rows_to_draw: std.ArrayListUnmanaged(u32) = .empty;
    defer rows_to_draw.deinit(alloc);
    var scratch: std.ArrayListUnmanaged(u32) = .empty;
    defer scratch.deinit(alloc);

    // Control: with the cursor far from the float, the float owes nothing.
    try planForTest(&fx, alloc, &layers, row_h_px, cell_w_px, 2, .{ 1, null }, &rows_to_draw, &scratch);
    try std.testing.expect(layerRowDrawn(&fx.paint, 2, 1));
    try std.testing.expect(!layerRowDrawn(&fx.paint, 3, 0));
    try std.testing.expect(!fx.paint.layerState(3).?.draw_all);

    // The cursor on row 6 of the lower layer, which is the float's row 0.
    rows_to_draw.clearRetainingCapacity();
    try planForTest(&fx, alloc, &layers, row_h_px, cell_w_px, 2, .{ 6, null }, &rows_to_draw, &scratch);
    try std.testing.expect(layerRowDrawn(&fx.paint, 2, 6));
    try std.testing.expect(layerRowDrawn(&fx.paint, 3, 0));
}

test "a layer's cursor row reaches a float that only overlaps the float above it" {
    // Columns, with the cursor's own grid at the bottom:
    //   A (cursor)  0..80
    //   B          40..120   overlaps A
    //   C          90..110   over B, overlapping B only
    // B repaints its whole row rectangle, so C loses its pixels to B even
    // though C never touches A. A band spans the whole surface, so C is in it.
    const alloc = std.testing.allocator;
    const row_h_px: i32 = 10;
    const cell_w_px: i32 = 10;

    const layers = [_]SurfaceLayer{
        .{ .grid_id = 1, .anchor_grid = 0, .x_px = 0, .y_px = 0, .rows = 10, .cols = 12, .z = 0, .follows_scroll = false },
        .{ .grid_id = 2, .anchor_grid = 1, .x_px = 0, .y_px = 0, .rows = 10, .cols = 8, .z = 1, .follows_scroll = false },
        .{ .grid_id = 3, .anchor_grid = 1, .x_px = 40, .y_px = 6 * row_h_px, .rows = 2, .cols = 8, .z = 2, .follows_scroll = false },
        .{ .grid_id = 4, .anchor_grid = 1, .x_px = 90, .y_px = 6 * row_h_px, .rows = 2, .cols = 2, .z = 3, .follows_scroll = false },
    };
    var fx = LayerPlanFixture{};
    defer fx.deinit(alloc);
    try fx.init(alloc, &.{ 2, 3, 4 }, &.{ 10, 2, 2 }, &layers);
    var rows_to_draw: std.ArrayListUnmanaged(u32) = .empty;
    defer rows_to_draw.deinit(alloc);
    var scratch: std.ArrayListUnmanaged(u32) = .empty;
    defer scratch.deinit(alloc);

    // Control: nothing owes a row before the cursor claims one.
    try planForTest(&fx, alloc, &layers, row_h_px, cell_w_px, 2, .{ null, null }, &rows_to_draw, &scratch);
    for ([_]i64{ 2, 3, 4 }) |grid| {
        const st = fx.paint.layerState(grid).?;
        try std.testing.expect(!st.draw_all);
        try std.testing.expect(st.draw_rows.count() == 0);
    }

    try planForTest(&fx, alloc, &layers, row_h_px, cell_w_px, 2, .{ 6, null }, &rows_to_draw, &scratch);
    // B is directly over the cursor's row; C is only over B.
    try std.testing.expect(layerRowDrawn(&fx.paint, 3, 0));
    try std.testing.expect(layerRowDrawn(&fx.paint, 4, 0));
}

test "a band redraws the root rows and layer rows one row past its edges" {
    // The bands are the damage widened by a row each way, and each layer
    // draws the rows meeting the band widened by one more: ink a row outside
    // spills in is drawn too.
    const alloc = std.testing.allocator;
    const row_h_px: i32 = 10;

    const layers = [_]SurfaceLayer{
        .{ .grid_id = 1, .anchor_grid = 0, .x_px = 0, .y_px = 0, .rows = 20, .cols = 20, .z = 0, .follows_scroll = false },
        .{ .grid_id = 2, .anchor_grid = 1, .x_px = 0, .y_px = 0, .rows = 20, .cols = 20, .z = 1, .follows_scroll = false },
    };
    var fx = LayerPlanFixture{};
    defer fx.deinit(alloc);
    try fx.init(alloc, &.{2}, &.{20}, &layers);
    (fx.damage.getOrAdd(alloc, 2, 20) orelse return error.OutOfMemory).rows.set(10);
    var rows_to_draw: std.ArrayListUnmanaged(u32) = .empty;
    defer rows_to_draw.deinit(alloc);
    var scratch: std.ArrayListUnmanaged(u32) = .empty;
    defer scratch.deinit(alloc);

    try planForTest(&fx, alloc, &layers, row_h_px, 8, 1, .{ null, null }, &rows_to_draw, &scratch);
    // One band: row 10 widened to rows 9..11.
    try std.testing.expectEqual(@as(usize, 1), fx.paint.bands.items.len);
    try std.testing.expectEqual(core.damage_bands.Band{ .top_px = 90, .bottom_px = 120 }, fx.paint.bands.items[0]);
    // Each draws rows 8..12.
    try std.testing.expectEqualSlices(u32, &.{ 8, 9, 10, 11, 12 }, rows_to_draw.items);
    for (0..20) |r| {
        try std.testing.expectEqual(r >= 8 and r <= 12, layerRowDrawn(&fx.paint, 2, @intCast(r)));
    }
}

test "split islands: a partial frame restores what a translucent float blends onto outside the window grids" {
    const alloc = std.testing.allocator;
    // Rows 10 px, cells 8 px. A window grid at (20,10)-(180,110) and a
    // translucent float at (100,30)-(220,50): its right 40 px lie past the
    // grid, over the card's padding and the gap.
    const base = [_]SurfaceLayer{
        .{ .grid_id = 1, .anchor_grid = 0, .x_px = 0, .y_px = 0, .rows = 20, .cols = 50, .z = 0, .follows_scroll = false },
        .{ .grid_id = 2, .anchor_grid = 1, .x_px = 20, .y_px = 10, .rows = 10, .cols = 20, .z = 1, .follows_scroll = false },
        .{ .grid_id = 3, .anchor_grid = 2, .x_px = 100, .y_px = 30, .rows = 2, .cols = 15, .z = 2, .follows_scroll = false, .is_float = true, .is_translucent = true },
    };
    var fx = LayerPlanFixture{};
    defer fx.deinit(alloc);
    try fx.init(alloc, &.{ 2, 3 }, &.{ 10, 2 }, &base);
    // Only the window under the float changes: its row 3, surface y 40..50,
    // so the band is 30..60 and the float's rows are redrawn in it unasked.
    (fx.damage.getOrAdd(alloc, 2, 10) orelse return error.OutOfMemory).rows.set(3);
    var rows_to_draw: std.ArrayListUnmanaged(u32) = .empty;
    defer rows_to_draw.deinit(alloc);
    var scratch: std.ArrayListUnmanaged(u32) = .empty;
    defer scratch.deinit(alloc);
    // Grid 1's cmdline row as its one piece, clear of the band.
    var seg = std.mem.zeroes(split_plan.Segment);
    seg.row = 19;
    seg.rows = 1;
    seg.cols = 50;
    seg.y_px = 190;
    const segs = [_]split_plan.Segment{seg};

    const plan = struct {
        fn f(
            fx_: *LayerPlanFixture,
            a: std.mem.Allocator,
            layers: []const SurfaceLayer,
            preserve_back: bool,
            root_segments: ?[]const split_plan.Segment,
            rows: *std.ArrayListUnmanaged(u32),
            scratch_: *std.ArrayListUnmanaged(u32),
        ) !void {
            var g: d3d11.Renderer = undefined;
            g.height = 1000;
            rows.clearRetainingCapacity();
            try planLayerFrame(&g, fx_.src(a), layers, .{
                .x_offset = 5,
                .y_offset = 7,
                .content_right = 405,
                .content_height = 200,
                .row_h_px = 10,
                .cell_w_px = 8,
                .preserve_back = preserve_back,
                .cursor_grid = 1,
                .last_cursor_row = null,
                .rows_to_draw = rows,
                .scroll_rows_merge_scratch = scratch_,
                .root_rows = 20,
                .root_segments = root_segments,
                .log_enabled = false,
            });
        }
    }.f;

    // The float's cut of the band, in client px, restored and presented.
    try plan(&fx, alloc, &base, true, &segs, &rows_to_draw, &scratch);
    try std.testing.expectEqual(@as(usize, 1), fx.paint.bands.items.len);
    try std.testing.expectEqual(core.damage_bands.Band{ .top_px = 30, .bottom_px = 60 }, fx.paint.bands.items[0]);
    try std.testing.expectEqual(@as(usize, 1), fx.paint.split_restore.items.len);
    try std.testing.expectEqual(c.RECT{ .left = 105, .top = 37, .right = 225, .bottom = 57 }, fx.paint.split_restore.items[0]);
    var presented = false;
    for (fx.paint.split_damage.items) |r| {
        if (r.left <= 100 and r.top <= 30 and r.right >= 220 and r.bottom >= 50) presented = true;
    }
    try std.testing.expect(presented);

    // Inside the window grid the band's repaint of the window is the base.
    var inside = base;
    inside[2].x_px = 40;
    try plan(&fx, alloc, &inside, true, &segs, &rows_to_draw, &scratch);
    try std.testing.expectEqual(@as(usize, 0), fx.paint.split_restore.items.len);

    // An opaque float covers what it is drawn over.
    var solid = base;
    solid[2].is_translucent = false;
    try plan(&fx, alloc, &solid, true, &segs, &rows_to_draw, &scratch);
    try std.testing.expectEqual(@as(usize, 0), fx.paint.split_restore.items.len);

    // A frame that clears draws the ground and the cards whole.
    try plan(&fx, alloc, &base, false, &segs, &rows_to_draw, &scratch);
    try std.testing.expectEqual(@as(usize, 0), fx.paint.split_restore.items.len);

    // Without split islands the root's rows are the base everywhere.
    try plan(&fx, alloc, &base, true, null, &rows_to_draw, &scratch);
    try std.testing.expectEqual(@as(usize, 0), fx.paint.split_restore.items.len);
    try std.testing.expectEqual(@as(usize, 0), fx.paint.split_damage.items.len);

    // A split layout that shows no grid 1 row is still one: the window's
    // damage is recorded in its columns, and the float's base is restored.
    try plan(&fx, alloc, &base, true, &.{}, &rows_to_draw, &scratch);
    try std.testing.expect(fx.paint.split_restore.items.len != 0);
    try std.testing.expect(fx.paint.split_damage.items.len != 0);
}

test "a layer's accepted copy is present damage, and a layer without one adds none" {
    // The copy moved rows the plan does not redraw, so the bands alone leave
    // them out of the present: the rectangle it rewrote is damage of its own.
    const alloc = std.testing.allocator;
    const layers = [_]SurfaceLayer{
        .{ .grid_id = 1, .anchor_grid = 0, .x_px = 0, .y_px = 0, .rows = 40, .cols = 40, .z = 0, .follows_scroll = false },
        .{ .grid_id = 2, .anchor_grid = 1, .x_px = 0, .y_px = 0, .rows = 40, .cols = 20, .z = 1, .follows_scroll = false },
        .{ .grid_id = 3, .anchor_grid = 1, .x_px = 160, .y_px = 0, .rows = 40, .cols = 20, .z = 1, .follows_scroll = false },
    };
    var fx = LayerPlanFixture{};
    defer fx.deinit(alloc);
    try fx.init(alloc, &.{ 2, 3 }, &.{ 40, 40 }, &layers);
    fx.paint.layerState(2).?.draw_blit_rect = .{ .left = 0, .top = 100, .right = 160, .bottom = 400 };

    var rects: std.ArrayListUnmanaged(c.RECT) = .empty;
    defer rects.deinit(alloc);
    var present = PresentRectBuilder.begin(&rects, alloc, 4);
    appendBlitPresentRects(&fx.paint, &layers, 320, 400, &present);
    try std.testing.expect(!present.full);
    try std.testing.expectEqual(@as(usize, 1), rects.items.len);
    try std.testing.expectEqual(c.RECT{ .left = 0, .top = 100, .right = 160, .bottom = 400 }, rects.items[0]);
}

test {
    // input.zig's pure helpers (the colon/semicolon swap) run with this suite.
    _ = @import("input.zig");
    // Message placement rules and the status/confirm stack rules.
    _ = @import("ui/messages.zig");
    _ = @import("ui/scrollbar.zig");
    // The rows an external window's client height holds.
    _ = @import("ui/external_windows.zig");
    // The tab drag threshold rule shared by the titlebar and the sidebar.
    _ = @import("ui/tabbar.zig");
    // Caption band rules: hover reveal, drag bar, caption colours, slots.
    _ = @import("ui/caption_reveal.zig");
    _ = @import("ui/sidebar_caption.zig");
    // DirectWrite shaping with [font] family features (skips without the font).
    _ = @import("renderer/dwrite_d2d_renderer.zig");
}
