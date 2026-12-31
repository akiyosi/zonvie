# Zonvie

<img src="zonvie.png" width="100" height="100" alt="Zonvie">

Zonvie is a Fast, feature-rich Neovim GUI built with Zig, native on macOS, Windows and Linux.

## Features

- **Native Performance**: Zig core with Metal (macOS), D3D11 (Windows) and OpenGL (Linux) rendering
- **Zero-allocation Hot Paths**: Optimized for minimal latency during redraw/flush
- **Full Neovim UI API Compliance**: Supports ext_cmdline, ext_popupmenu, ext_messages, ext_tabline
- **Remote Development**:
  - SSH connection to remote hosts
  - Devcontainer support for containerized development environments
- **Per-window Fonts**: give any window or float its own `guifont` / scale (`zonvie.set_window_font`)
- **Smooth Scrolling**: wheel and trackpad scrolls eased per grid, on the main window and external windows
- **Custom Shaders**: Shadertoy / Ghostty GLSL post-process chains, plus edit-effect inputs (`iCellAge`, `iPrevFrame`) for Thymer-style effects
- **Customizable**: TOML configuration file

## Roadmap

| # | Step | Status |
|---|------|--------|
| 1 | Standard Neovim GUI functionality | ✅ |
| 2 | Multigrid Events compliance and rich window integration | ⚠️ |
| 3 | Basic customization (fonts, colors, blur, variable fonts, etc.) | ✅ |
| 4 | Cross-platform (macOS, Windows, Linux) | ✅ |
| 5 | Remote connection (SSH, server mode, devcontainer) | ⚠️ |
| 6 | Fancy features (cursor animation, neon/glow, smooth scroll, etc.) | ⚠️ |

## Platforms

- **macOS**: AppKit + Swift + Metal
- **Windows**: Win32 + D3D11/DXGI + DirectWrite
- **Linux**: Wayland (no toolkit) + OpenGL (EGL) + FreeType/HarfBuzz/Fontconfig

## Installation

### macOS

Build from source (requires Xcode and Zig 0.16.x; the Xcode build runs
`zig build core` itself):

```bash
xcodebuild -project macos/zonvie.xcodeproj -scheme zonvie -configuration Release \
  -derivedDataPath macos/.derived build
```

The app is `macos/.derived/Build/Products/Release/zonvie.app`.

### Windows

Build from source (requires Zig 0.16.x):

```bash
zig build windows -Dtarget=x86_64-windows-gnu -Doptimize=ReleaseFast
```

The binary is `windows/zig-out/zonvie.exe`. `aarch64-windows-gnu` builds the
arm64 one.

### Linux

Build from source (requires Zig 0.16.x and the development packages of
Wayland (client, egl, cursor), xkbcommon, EGL/OpenGL (libglvnd), GLib,
FreeType, HarfBuzz and Fontconfig):

```bash
zig build linux -Doptimize=ReleaseFast
linux/zig-out/zonvie --install   # default config, desktop entry and icon
```

## Usage

```bash
zonvie [OPTIONS] [--] [NVIM_ARGS...]
```

### Command Line Options

| Option | Description |
|--------|-------------|
| `--nofork` | Don't fork; stay attached to terminal, keep cwd (macOS and Linux) |
| `--nvim <path>` | Path to Neovim executable (overrides config) |
| `--log <path>` | Write application logs to specified file path |
| `--extcmdline` | Enable external command line UI |
| `--extpopup` | Enable external popup menu UI |
| `--extmessages` | Enable external messages UI |
| `--exttabline` | Enable external tabline UI |
| `--extwindows` | Enable external windows (each Neovim window as OS window) |
| `--wsl`, `--wsl=<distro>` | Windows: run Neovim inside WSL (the default distro, or the named one) |
| `--ssh=<user@host[:port]>` | Connect to remote host via SSH |
| `--ssh-identity=<path>` | Path to SSH private key file |
| `--devcontainer=<workspace>` | Run inside a devcontainer |
| `--devcontainer-config=<path>` | Path to devcontainer.json |
| `--devcontainer-rebuild` | Rebuild devcontainer before starting |
| `--connect-nvim=<addr>` | Attach to a running Neovim server. Address: POSIX (macOS/Linux) — TCP `host:port` or Unix socket path; Windows — named pipe path (e.g. `\\.\pipe\nvim.31920.0`). Mutually exclusive with `--ssh` / `--devcontainer` / `--wsl`. |
| `--remote-ui=<addr>` | Alias of `--connect-nvim`, mirrors `nvim --remote-ui` |
| `--dialog` | Choose the connection (Local / SSH / Devcontainer) in a dialog at startup. `--ssh` / `--devcontainer` pre-select their tab. Mutually exclusive with `--connect-nvim` |
| `--install` | Create default config file and exit (Linux: also the desktop entry and icon) |
| `--version` | Show version information and exit |
| `--` | Pass all remaining arguments to nvim |
| `--help`, `-h` | Show help message |

### Examples

```bash
# Open a file
zonvie file.txt

# Use custom nvim config
zonvie -- -u ~/.config/nvim/minimal.lua

# Connect to remote host via SSH
zonvie --ssh=user@example.com

# Run in devcontainer
zonvie --devcontainer=/path/to/project

# Attach to a Neovim server already running (e.g. started elsewhere with
# `nvim --headless --listen /tmp/nvim.sock` or `:detach`'d from another UI)
zonvie --connect-nvim=/tmp/nvim.sock          # POSIX: Unix socket
zonvie --connect-nvim=127.0.0.1:6789          # POSIX: TCP
zonvie --connect-nvim=\\.\pipe\nvim.31920.0  # Windows: named pipe
```

## Configuration

Configuration file location:

macOS / Linux — a single path, chosen without looking at the filesystem:
- `$XDG_CONFIG_HOME/zonvie/config.toml` whenever `XDG_CONFIG_HOME` is set and
  non-empty. `~/.config` is then never consulted, even if the XDG-rooted file
  does not exist.
- `~/.config/zonvie/config.toml` otherwise.

Windows — each candidate is tested for existence, and the first one that
exists wins (`XDG_CONFIG_HOME` is not consulted):
- `%APPDATA%\zonvie\config.toml`
- `%USERPROFILE%\.config\zonvie\config.toml`

`zonvie --install` writes a default config, and never overwrites an existing
one. On macOS it writes to the same single path the app reads. On Windows it
always writes to `%APPDATA%`, so running it while a config lives at the
`%USERPROFILE%\.config` fallback will shadow that config. Windows also creates
the default config automatically on first launch when neither candidate
exists. On Linux it also writes the desktop entry and its icon under
`$XDG_DATA_HOME` (`~/.local/share`), pointing at the binary it was run from.

### Example Configuration

```toml
[neovim]
path = "nvim"
wsl = false
wsl_distro = "Ubuntu"
ssh = false
ssh_host = "user@example.com"
ssh_port = 22
ssh_identity = "~/.ssh/id_rsa"

[font]
family = "JetBrains Mono"
size = 14
linespace = 2

[window]
blur = true
opacity = 0.85
blur_radius = 20
titlebar_style = "native"  # "native", "hidden" or "unified"
island_mode = "editor"     # "editor" or "split" (one card per split; unified only)

[scrollbar]
enabled = true
show_mode = "always"  # "always", "hover", "scroll", or combinations like "hover,scroll"
opacity = 0.7
delay = 1.0
layout = "overlay"  # "overlay" (over the grid) or "column" (a strip beside it)
horizontal = false  # also show a horizontal bar, in a strip under the grid

[scroll]
animation = true              # ease scrolled rows into place
large_jump_behavior = "snap"  # "snap" or "partial"

[cmdline]
external = true
copy_button = true   # "copy contents" button on the external cmdline window

[popup]
external = true

[messages]
external = true
copy_button = true   # "copy contents" button on the ext-float message windows
msg_pos = { ext-float = "window", mini = "grid" }  # display, window, or grid

# Where each class of message goes. These retarget the built-in routes, so
# most setups need nothing else.
view = "ext-float"          # ordinary messages
view_error = "ext-float"    # emsg, echoerr, lua_error, rpc_error
view_warn = "ext-float"     # wmsg
view_history = "split"      # :messages / :history
view_search = "mini"        # search_count

# Optional rules for anything the settings above cannot express. They are
# prepended to the built-in routes, never a replacement: events you do not
# mention keep their defaults.
[[messages.routes]]
event = "msg_show"
min_height = 20             # long output is easier to read in a split
view = "split"

[[messages.routes]]
event = "msg_ruler"
skip = true                 # hide it outright

[tabline]
external = true
style = "titlebar"  # "titlebar", "menu", or "sidebar"
sidebar_position = "left"  # "left" or "right" (for sidebar style)
sidebar_width = 200  # 100-500 (for sidebar style)
agent_indicator = true  # show AI-agent status icon on terminal tabs
agent_notification = true  # OS notification when an AI agent finishes
cards = true  # sidebar: draw each tab as a multi-line card from 'guitablabel'
card_provider = false  # sidebar cards / titlebar: fill 'guitablabel' with the default card when you have not set it

[windows]
external = false  # Each Neovim window as a separate OS window

[log]
enabled = false
path = "/tmp/zonvie.log"

[performance]
glyph_cache_ascii_size = 512
glyph_cache_non_ascii_size = 256
hl_cache_size = 2048
shape_cache_size = 4096
atlas_size = 2048

[input]
swap_colon_semicolon = false  # swap the `:` and `;` keys (single keypresses only)
option_as_meta = "both"  # "both", "none", "only_left", "only_right"
ime_disable_on_activate = false
ime_disable_on_modechange = false
ime_preedit_mode = "overlay"  # "overlay" (floating overlay) or "inline" (inline virt_text)

[server]
single_instance = false  # route `zonvie <file>` to a running instance (Windows and Linux)
open_mode = "tab"        # "tab" (new tab) or "current" (replace current window)
close_to_tray = false    # close button hides to the notification area instead of quitting (Windows and Linux)

[shaders]
enabled = false
post_process = "after_bloom"  # only "after_bloom" is implemented today
preserve_alpha = false  # true = keep window transparency/blur showing through the shader
# Drop-in compatible with Shadertoy / Ghostty GLSL shaders. Multiple
# entries form a chain: each shader's output feeds the next; the
# final pass writes to the swapchain. Paths MUST be absolute — they
# are opened verbatim, so launches from Finder / Explorer (whose
# CWD is set to the system root) won't find relative entries.
paths = [
    # "/absolute/path/to/your/ghostty-shaders/starfield.glsl",
    # "/absolute/path/to/your/ghostty-shaders/cursor_blaze.glsl",
]
```

### Configuration Options

#### [neovim]
| Key | Description |
|-----|-------------|
| `path` | Path to Neovim executable |
| `wsl` | Windows: enable WSL mode (true/false) |
| `wsl_distro` | Windows: WSL distribution name |
| `ssh` | Enable SSH mode (true/false) |
| `ssh_host` | SSH host (user@host format) |
| `ssh_port` | SSH port number |
| `ssh_identity` | Path to SSH private key |

#### [font]
| Key | Description |
|-----|-------------|
| `family` | Font family name |
| `size` | Font size in points |
| `linespace` | Extra line spacing in pixels |

#### [window]
| Key | Description |
|-----|-------------|
| `blur` | Enable blur effect (true/false) |
| `opacity` | Background opacity (0.0-1.0, when blur=true) |
| `blur_radius` | macOS: blur radius (0-100, when blur=true; 0 keeps the window translucent with no blur). Windows and Linux do not read it; on Linux the compositor picks the strength |
| `titlebar_style` | macOS and Windows, main and external windows: `"hidden"` hides the native titlebar and extends the content to the window top; the window buttons (traffic lights) and a bar that drags the window show once the pointer has rested in the top band for 2 seconds, and hide when it leaves. With `[tabline] style = "sidebar"` the sidebar reaches the top and a toggle button sits next to the traffic lights; with `style = "titlebar"` the tabs float over the editor surface. On Windows the window buttons and the sidebar toggle sit at the top-right. Window separators fade in across that band. `"unified"` replaces the native titlebar with a self-drawn band showing the window title; the editor starts below it. With `"native"` and `"unified"` the main window draws the editor in a rounded card on a ground colour derived from the colorscheme background, which the sidebar, the band and titlebar tabs (under `"unified"`) share; `"hidden"` keeps the editor edge to edge. Linux follows the same table with a header bar, the hover-revealed buttons and the title band it draws itself (default: `"native"`) |
| `island_mode` | What the editor card holds: `"editor"` draws one card round the whole editor, `"split"` gives every split window a card of its own. `"split"` applies under `titlebar_style = "unified"` only; any other style keeps the one editor card, or none (default: `"editor"`) |

#### [scrollbar]
| Key | Description |
|-----|-------------|
| `enabled` | Show scrollbar (true/false) |
| `show_mode` | When to show: "always", "hover", "scroll", or combinations like "hover,scroll" (default: "always") |
| `opacity` | Scrollbar opacity (0.0-1.0) |
| `delay` | Delay in seconds before hiding (0.1-10.0, for "scroll" mode) |
| `layout` | `"overlay"` draws the bar over the rightmost cells; `"column"` reserves a strip beside the grid for it (default: `"overlay"`). On Windows `show_mode = "always"` used to reserve that strip by itself; set `layout = "column"` to keep it |
| `horizontal` | Also show a horizontal bar for windows with `'nowrap'`, one per surface along its bottom edge, following the window the cursor is in (default: `false`). It always stands in a strip of its own under the grid, whatever `layout` says, so it never covers the statusline or the command line; the grid gives up that strip's height. Its length stands for the longest line the window currently shows |

#### [scroll]
| Key | Description |
|-----|-------------|
| `animation` | Ease rows scrolled by a key, the wheel or a command into place (true/false, default true). false shows each scroll at once, for the shortest delay; on macOS and Linux a trackpad gesture follows the finger either way |
| `large_jump_behavior` | A scroll of up to one wheel event (`mousescroll` ver) rows is eased. A larger one (CTRL-D, page keys): "snap" lands it at once, "partial" eases its last rows (default "snap") |

#### [cmdline]
| Key | Description |
|-----|-------------|
| `external` | Use external command line UI (true/false) |
| `copy_button` | Show a "copy contents" button on the external cmdline window (true/false, default true) |

#### [popup]
| Key | Description |
|-----|-------------|
| `external` | Use external popup menu UI (true/false) |

#### [messages]
| Key | Description |
|-----|-------------|
| `external` | Use external messages UI (true/false) |
| `copy_button` | Show a "copy contents" button on the ext-float message windows (true/false, default true) |
| `msg_pos` | Position anchor for message views: `{ ext-float = "...", mini = "..." }`. Values: "display", "window", "grid" |
| `view` | View for ordinary messages (default "ext-float") |
| `view_error` | View for errors: emsg, echoerr, lua_error, rpc_error (default "ext-float") |
| `view_warn` | View for warnings: wmsg (default "ext-float") |
| `view_history` | View for `:messages` / `:history` (default "split") |
| `view_search` | View for search_count (default "mini") |

View types are "mini", "ext-float", "confirm", "split", "none" and
"notification". Each view has its own auto-hide default: "mini" and
"ext-float" hide after 4 seconds, while "split", "confirm" and
"notification" stay until dismissed. A route's `timeout` overrides that.

##### [[messages.routes]]

Routes you declare are consulted **before** the built-in ones and never
replace them, so declaring a rule for `msg_show` leaves `:messages` and the
mode/command indicators on their defaults. The first match wins.

| Key | Description |
|-----|-------------|
| `event` | Event type: "msg_show", "msg_showmode", "msg_showcmd", "msg_ruler", "msg_history_show" (optional, omit to match all) |
| `kind` | Array of message kinds to match (optional, omit to match all). Kinds: "emsg", "echoerr", "lua_error", "rpc_error", "wmsg", "search_count", "shell_out", etc. Interactive prompt kinds are not matchable — see below. |
| `level` | Match by severity instead of kind: "info", "warn" or "error" (optional) |
| `view` | View type (see above) |
| `timeout` | Auto-hide timeout in seconds (optional, 0 = no auto-hide) |
| `min_height` | Minimum line count to match (optional) |
| `max_height` | Maximum line count to match (optional) |
| `skip` | Do not display this message at all (optional) |
| `enter` | Whether showing the message moves the cursor into the view (optional). Only meaningful for "split" — the ext-float view is a synthetic grid the Neovim cursor cannot enter. Unset means the channel default: `:messages` takes the cursor, routed messages do not. Entering applies on every show, not just the first: re-running `:messages` while its split is open moves the cursor back into it, and a routed message with `enter = true` takes focus each time it fires — including while you are typing, so prefer it only for messages you explicitly ask for. If a show lands mid-insert, insert mode continues inside the split, and keystrokes may leak into its scratch buffer until you leave (an upstream Neovim quirk; the next message repaints it). Press `<Esc>` and `q` to get out. |

`return_prompt` is never routed: Zonvie answers the press-enter prompt for
you, because the message it is confirming has already been displayed.

Interactive prompts ("confirm", "confirm_sub", "number_prompt") are not
configurable: they always reach the confirm view, with no timeout. Neovim
blocks until one is answered, so a route that sent a prompt to another view,
skipped it, or let it auto-hide would hang the editor on a question the user
cannot see or answer. Such routes are overridden, including a route that
targets "confirm" itself but attaches a timeout.

("confirm" and "confirm_sub" never enter routing at all — they are handled
as a single live dialog rather than as messages — so the override exists for
"number_prompt" and to keep the guarantee independent of that.)

#### [tabline]
| Key | Description |
|-----|-------------|
| `external` | Use external tabline UI (true/false) |
| `style` | Tabline style: "titlebar", "menu", or "sidebar" ("menu" on macOS and Linux only) |
| `sidebar_position` | Sidebar position: "left" or "right" (for sidebar style) |
| `sidebar_width` | Sidebar width in pixels (100-500, for sidebar style) |
| `agent_indicator` | Show AI-agent status icon on terminal tabs (true/false, default true). The Neovim side is [`contrib/lua/zonvie_agent_status.lua`](contrib/lua/zonvie_agent_status.md) |
| `agent_notification` | OS notification when an AI agent finishes (true/false, default true) |
| `cards` | Sidebar draws each tab as a multi-line card from `'guitablabel'` (true/false, default true) |
| `card_provider` | Fill `'guitablabel'` with Zonvie's default card (title, cwd · branch, status) when you have not set it. Applies to the macOS and Linux sidebar with `cards` and to the titlebar tab bar when the external tabline is on (true/false, default false) |

To design your own card, set `'guitablabel'` yourself (this needs a Neovim with multi-line `'guitablabel'` support). Each `\n` starts a new card line, and `%#Group#` colours the text that follows:

```lua
vim.o.guitablabel = '%t%{"\\n"}%{fnamemodify(getcwd(-1, v:lnum), ":~")}%{"\\n"}%#Comment#tab %N'
```

The `"titlebar"` style draws the same multi-line label in each tab, up to 4 lines. The tab bar grows to fit the tab with the most lines, and resizes only when that line count changes, never when the text changes. Empty lines count, so a label that always yields the same number of lines keeps the bar still. Do not make the line count depend on the window height: the bar's resize would change it again.

#### [windows]
| Key | Description |
|-----|-------------|
| `external` | Each Neovim window as a separate OS window (true/false) |

#### [log]
| Key | Description |
|-----|-------------|
| `enabled` | Enable logging (true/false) |
| `path` | Log file path |
| `perf_only` | Write only the `[perf...]` lines (true/false, default false) |
| `scroll_only` | Write only the `[perf...]` and `[scroll_debug]` lines; wins over `perf_only` (true/false, default false) |
| `verbose` | Also write the per-row and per-glyph lines. Their cost is large enough to change what is being measured (true/false, default false) |

#### [performance]
| Key | Description |
|-----|-------------|
| `glyph_cache_ascii_size` | Cache size for ASCII glyphs (min: 128, default: 512) |
| `glyph_cache_non_ascii_size` | Cache size for non-ASCII glyphs (min: 64, default: 256) |
| `hl_cache_size` | Highlight attribute cache size for vertex generation (range: 64-2048, default: 2048) |
| `shape_cache_size` | Text shaping result cache size (range: 512-65536, default: 4096) |
| `atlas_size` | Glyph atlas texture size in pixels (range: 1024-4096, default: 2048) |

#### [input]
| Key | Description |
|-----|-------------|
| `swap_colon_semicolon` | Swap the `:` and `;` keys (true/false). Applies to single keypresses only; pasted text and IME commits are unaffected |
| `option_as_meta` | macOS and Linux: map Option key as Meta: "both", "none", "only_left", "only_right" |
| `ime_disable_on_activate` | Disable IME when app becomes active (true/false) |
| `ime_disable_on_modechange` | Disable IME on Vim mode change (true/false) |
| `ime_preedit_mode` | IME preedit display: "overlay" (floating overlay) or "inline" (inline virt_text that shifts following text; falls back to overlay outside insert/replace) |

#### [server]
| Key | Description |
|-----|-------------|
| `single_instance` | **Windows and Linux.** When true, a second `zonvie <file>` launch routes the file to the already-running instance (and brings it to the front) instead of opening a new window. Default false. macOS gets single-instance behavior from the OS; Linux routes through the session bus (D-Bus). |
| `open_mode` | How a routed file is shown: `"tab"` opens a new tab (`:tab drop`), `"current"` replaces the current window (`:drop`). Multiple files always open as tabs. Default `"tab"`. |
| `close_to_tray` | **Windows and Linux.** When true, the close button hides the window to the notification area (system tray) instead of quitting; Neovim keeps running, so the instance stays resident (and reusable via `single_instance`). Left-click the tray icon to restore, right-click for Open/Quit. Linux needs a tray host running (StatusNotifierItem); without one the close button quits as usual. Default false. |

#### [shaders]
| Key | Description |
|-----|-------------|
| `enabled` | Enable user-supplied custom GLSL post-process shaders (true/false) |
| `post_process` | Where the chain runs: `"after_bloom"` (only implemented mode); `"before_bloom"` / `"replace_bloom"` are accepted but warn + fall back to `after_bloom` |
| `preserve_alpha` | Keep the terminal's alpha through the shader so window transparency/blur shows through it (true/false, default false). Default false forces opaque output (matching Ghostty). Best for passthrough/tint shaders (CRT, scanline); additive/emissive shaders may over-brighten in transparent regions. |
| `paths` | Array of GLSL file paths. **Absolute paths only** — entries are opened verbatim, so launches from Finder / Explorer break with relative paths. Multiple entries form a chain: each pass's output feeds the next; the final pass writes to the swapchain. Drop-in compatible with Shadertoy / Ghostty shader source. |

This is the default chain. Neovim can define more chains and switch between them at runtime; see [zonvie.shader](#zonvieshader-runtime-shader-chains).

Supported uniforms (Shadertoy + Ghostty 1.1+):
`iResolution`, `iTime`, `iTimeDelta`, `iFrame`, `iFrameRate`, `iSampleRate`,
`iDate`, `iWindowOffset`, `iWindowSize` (drop-in for ext windows),
`iCurrentCursor`, `iPreviousCursor`, `iCurrentCursorColor`,
`iPreviousCursorColor`, `iTimeCursorChange`, `iCursorVisible`,
`iCurrentCursorStyle`, `iPreviousCursorStyle`. `iMouse` is reserved but
currently unimplemented (always zero).

Zonvie additions for edit effects:
`iCellSize` / `iGridOrigin` (main grid cell size and top-left, drawable px),
`iTimeLastEdit` (`iTime` of the most recent cell edit), `iPrevFrame` (the
previous frame's final output, sampled like `iChannel0`) and `iCellAge`,
read through the helper `zonvieCellAge(fragCoord)` — seconds since the
cell under a pixel was last edited, or a large value if never. The native
cursor is part of `iChannel0`, so a shader that moves or repaints the frame
meets the cursor in it. A shader containing the comment token
`@zonvie-owns-cursor` draws the cursor itself; the native cursor is then
left out of the frame. With `preserve_alpha = true` a shader owns its
output alpha.

Zonvie additions for structure-aware effects:
a comment line `// @zonvie-hl-groups: name name ...` declares up to 32
highlight groups, and `zonvieCellHasGroup(fragCoord, i)` tells whether the
cell under a pixel carries the i-th of them; `zonvieCellText`,
`zonvieCellFg`, `zonvieCellBg` and `zonvieCellAttr` give its character,
colours and attributes. A name starting with `ZonvieTs` is a marker Zonvie
places from the buffer's Tree-sitter tree (the function under the cursor,
its parameters, nesting depth, syntax errors, ...). See
[`contrib/shaders/`](contrib/shaders/README.md) for the markers and the
sample shaders.

`iChannel0` aliases the terminal contents (back buffer) so existing
Ghostty / Shadertoy shaders that sample `texture(iChannel0, uv)`
work without modification.

## Neovim Integration

Zonvie exposes several Neovim-side variables and RPC notifications for runtime customization.

### vim.g.zonvie_channel

Set automatically on startup. Contains the RPC channel ID for communication with Zonvie.

### Per-window fonts

Any window can use its own font or scale:

```lua
zonvie.set_window_font(0, { guifont = "Iosevka:h18" })  -- 0 = current window
zonvie.set_window_font(win, { scale = 1.5 })
zonvie.set_window_font(win, {})                          -- back to the global font
```

The helper writes `vim.w.zonvie_guifont` / `vim.w.zonvie_font_scale` and
asks Zonvie to apply them; setting those window variables directly also
works and is picked up on the next update. A split keeps its frame and
Neovim resizes its grid to fit the new cell; a float keeps its rows and
columns and grows or shrinks on screen. `vim.w.neovide_font_scale` is
honored on floats, and `zonvie_*` wins when both are set.

### vim.g.zonvie_glow (Neon Glow Effect)

Configure a bloom/glow post-processing effect for specific highlight groups:

```lua
vim.g.zonvie_glow = {
  groups = { "Keyword", "String", "Function" },  -- or "all" for every cell
  radius = 6,       -- blur radius in pixels (2-16)
  intensity = 0.8,  -- glow brightness (0.0-1.0)
}
```

Zonvie reads this variable on startup (with automatic retry for lazy plugin initialization) and applies a Dual Kawase bloom shader to matching highlight groups.

### zonvie.shader (runtime shader chains)

`zonvie.shader` defines post-process shader chains from Lua and switches
between them. A chain is the same thing as the `[shaders]` chain: a list of
GLSL passes, each pass's output feeding the next. Zonvie compiles a chain
when it is defined, so switching later costs nothing.

```lua
zonvie.shader.define(name, spec)   -- define or redefine a chain
zonvie.shader.use(name)            -- show a defined chain
zonvie.shader.use(nil)             -- back to the [shaders] chain
zonvie.shader.use(false)           -- no shader
zonvie.shader.undefine(name)       -- remove a chain

zonvie.shader.use(name, { win = winid })   -- a chain on one window
zonvie.shader.use(nil, { win = winid })    -- remove that window's chain
zonvie.shader.use(false, { win = winid })  -- same as nil
```

`spec` fields:

| Field | Description |
|-------|-------------|
| `paths` | List of GLSL files. Neovim reads them (`~` and relative paths follow Neovim's rules) and sends the text, so the files only need to be visible to Neovim. |
| `sources` | List of GLSL source strings. Exactly one of `paths` and `sources` is required. |
| `preserve_alpha` | Boolean. Defaults to the `[shaders] preserve_alpha` value. |
| `on_result` | `function(ok, err)`. Called with the compile result; with `false` and a reason when the definition is rejected; and, when a `define` repeats the current definition exactly, again with the result already known (nothing is recompiled). Without it, a failure is shown with `vim.notify` as a warning (a repeated definition then stays silent). An error raised inside it is shown as an error. |

`define` with an existing name rebuilds that chain; if the new one fails to
compile, the old one stays. When the new definition declares different
`@zonvie-hl-groups` and fails to compile, the old version keeps drawing but
may read the new declaration's bits until a definition succeeds. `use` raises
an error for a name that was not defined. Selecting a chain
that failed to compile (with no earlier version that compiled) keeps the
current chain and warns once, when it becomes the selection. Using the chain already in use does nothing.
`undefine` of the chain in use falls back to the `[shaders]` chain.

The `[shaders]` section of `config.toml` stays the default chain: it is what
`use(nil)` selects, and what shows until `use` is called. `use(false)` turns
shaders off entirely, which `use(nil)` does not. `[shaders] enabled = false`
only makes the default chain empty; the API still works.

Switch chains by mode. Define once, outside the autocmd:

```lua
zonvie.shader.define("insert", { paths = { "~/shaders/warm.glsl" } })
zonvie.shader.define("normal", { paths = { "~/shaders/cool.glsl" } })

vim.api.nvim_create_autocmd("ModeChanged", {
  callback = function()
    local m = vim.fn.mode()
    zonvie.shader.use(m == "i" and "insert" or "normal")
  end,
})
```

Redefine on save while editing a shader:

```lua
vim.api.nvim_create_autocmd("BufWritePost", {
  pattern = "*.glsl",
  callback = function(ev)
    zonvie.shader.define("dev", {
      paths = { ev.file },
      on_result = function(ok, err) if ok then zonvie.shader.use("dev") end end,
    })
  end,
})
```

The API is available while `init.lua` runs, so `define` and `use` can go in
your config. When Zonvie attaches to a Neovim that is already running (a
socket connection), `init.lua` has already run and the API did not exist
then; call it from a `UIEnter` autocmd instead.

#### One window

`use(name, { win = winid })` applies a chain to one Neovim window, under the
whole-surface chain. A window chain sees only that window's grid (text,
number, sign and fold columns, winbar) and never the statuslines,
separators, message grid, or the ext-cmdline, popupmenu and messages
windows. `iResolution` and `fragCoord` are the window's own, so existing
shaders work unchanged.

- Order: window chains first, then the whole-surface chain on top of the
  result. A float above a window is not fed to that window's chain. A float
  can have its own chain, and reads what is under it through `iBelowFloats`.
- Lifetime: the assignment belongs to the window id. It survives buffer
  changes and tab switches, and ends when the window closes and on
  `:restart`. `win = 0` is the current window at the time of the call. A
  second argument without `win` (a window id that is `nil`) is an error; it
  does not fall back to the whole-surface chain.
  `undefine(name)` removes that chain from every window it was assigned to.
- Errors: `use` raises for an undefined name, an invalid window, and a 17th
  window. A chain that never compiled leaves the window plain and warns once.
- A cursor in a window with a chain is part of that window's picture, so a
  chain that moves pixels moves it. A float lying over the cursor's cell then
  hides the cursor; without a chain the cursor shows over the float.
- Glow (`vim.g.zonvie_glow`) is not shown inside a window with a chain.
  Where a float lies over a window with a chain, the float's glow over that
  overlap is not shown either. Glow elsewhere is still drawn.
- Cell helpers (`zonvieCellAt`, `zonvieCellGroupsAt`, ...) in a window chain
  return that window's own cells, also under a float and during a smooth
  scroll.
- A translucent window (`winblend`) with a chain: the chain's own alpha is
  ignored and its output is taken as premultiplied by the window's alpha. A
  chain that changes colours strongly can come out brighter than on an
  opaque window. An identity chain is indistinguishable from no chain.
- `iBelowFloats` in a window chain is, for a float, the picture under it
  (cropped to its rect, window chains' results included); for a non-float
  window, the default background colour. The whole-surface chain's
  `iBelowFloats` contains non-float windows' results and never a float's.
- An external window can have a chain. Cells under a float hosted on that
  window are read from the float (pixels are not mixed). A float hosted on an
  external window can have a chain of its own, like a float on the main
  window.

To keep a chain on every window that shows a kind of buffer, re-assign
whenever a window's buffer or that buffer's filetype changes. `BufWinEnter`
alone is not enough: it does not fire for `:split` without an argument, for a
filetype set or changed later, or for windows that were open before the
autocmd existed. A repeat of the current assignment sends nothing, so calling
`use` from all of these is cheap:

```lua
zonvie.shader.define("paper", { paths = { "~/shaders/paper.glsl" } })

local function sync(win)
  if not vim.api.nvim_win_is_valid(win) then return end
  -- Floats are left alone (an LSP hover is a markdown buffer too).
  if vim.api.nvim_win_get_config(win).relative ~= "" then return end
  local md = vim.bo[vim.api.nvim_win_get_buf(win)].filetype == "markdown"
  -- use() raises for a 17th window with a chain; that window stays plain.
  pcall(zonvie.shader.use, md and "paper" or nil, { win = win })
end

-- A buffer entered a window, or its filetype changed while shown.
vim.api.nvim_create_autocmd({ "BufWinEnter", "FileType" }, {
  callback = function(ev)
    for _, win in ipairs(vim.fn.win_findbuf(ev.buf)) do sync(win) end
  end,
})
-- `:split` without an argument: the new window is the current one.
vim.api.nvim_create_autocmd("WinNew", {
  callback = function()
    local win = vim.api.nvim_get_current_win()
    vim.schedule(function() sync(win) end)
  end,
})
-- Windows that are already open.
for _, win in ipairs(vim.api.nvim_list_wins()) do sync(win) end
```

Limits:

- 16 windows with a chain at once.
- With more than 16 layers on a surface, the whole-surface chain cannot read
  the cell text of a window that has a chain and lies below the 16th layer.
- A window that has a chain and its own font (per-window font) gets no
  `iCellAge` data; text and highlight groups still work.
- 8 passes per chain, 16 defined chains, 1 MiB per source, names of 1 to 63 bytes.
  A `define` over a limit is rejected and reported like a compile failure.
- Highlight groups declared with `@zonvie-hl-groups` share one 32-bit mask
  across all defined chains, including the `[shaders]` chain. Each chain gets
  a contiguous range as long as its own declaration, and a group named by two
  chains uses a bit in each. The Tree-sitter samples in `contrib/shaders/`
  declare between 3 and 14 groups each; how many fit at once depends on which
  ones, since the 32 bits are shared. A shader reads its
  own groups from bit 0 exactly as before, so existing shaders need no change.
  A chain that does not fit is rejected. `undefine` frees its range.
- When a definition is rejected or fails to compile, the chain shown before
  stays on screen. A chain with several passes fails as a whole if any pass
  fails (the `[shaders]` chain still skips a failed pass).

Costs:

- A chain that reads cell text or `iCellAge` makes Zonvie send that data from
  its first use (selected, or assigned to a window) on, also after nothing
  uses it any more. A chain that is only defined does not. `undefine` chains
  you no longer need.
- Each window assignment or removal resends that surface's cell text once.
- A window chain costs GPU time on every frame presented for its surface,
  whether or not the window changed; an idle surface (no frame presented)
  costs nothing. On one Apple M1 (Debug build with full logging on, no
  whole-surface chain, 2400 x 1380 px drawable, one vertical split, a
  one-pass identity chain, smooth scrolling, 300 frames averaged) one assigned split added about 1.3 ms of GPU time per frame
  (1.7 ms to 3.0 ms), and about 1.2 ms when the assigned split was not the
  one changing. One run per case on one machine; a multi-pass chain, a float
  reading `iBelowFloats`, a translucent float and an external window were not
  measured.
- The cost grows with the number of assigned windows. A separate, later
  measurement on one Apple Silicon machine (Debug build, a one-pass tint
  chain on every window, one row edited per frame, median of 60 frames, one
  run per case) gave about 1.4 ms of GPU time per frame with 1 or 4 windows,
  1.9 ms with 8 and 2.9 ms with 16. Its load differs from the measurement
  above, so the two sets of numbers do not compare.
- On Linux the main window keeps partial redraw with window chains: a frame
  redraws the rows that changed and runs again only the chains of the windows
  on those rows, side by side ones included (or whose inputs changed). It is
  drawn whole, as it is without window chains, during a smooth scroll, on a
  resize, when a scroll moves the scrollbar and while a panel is shown over
  the view; and also while a window chain animates, with glow or a
  whole-surface chain, when a window with a chain is translucent, is a float
  that reads `iBelowFloats`, or reads `iPrevFrame`, and when the windows are
  laid out anew. External windows are always drawn whole.
- A declared group that is a `:hi link` in Neovim is rewritten to its
  resolved definition, and stays so after `undefine`.
- `define` compiles on the main thread, so the UI stops for the duration. On
  one Apple Silicon machine (Debug build) a minimal single-colour shader took
  about 3 ms once warm and 60 to 80 ms for the first compile in the process.
  `contrib/shaders/ts_threads.glsl` took 10.6 ms the first time and 336.8 ms
  when defined again under another name: a chain's highlight bit range is
  compiled into the shader, so the same source with another range is a cold
  compile. These are measurements on one machine, not guarantees. `use` does
  not compile.

Platform status: whole-surface chains and window chains are implemented and
tested (GUI tests) on macOS, Linux (Wayland, under Hyprland and sway) and
Windows. Window chains cover splits, floats (a float's chain reads
`iBelowFloats`), translucent windows and external windows on all three.
The GUI test of `preserve_alpha` on a window chain runs on macOS and Linux
only.

### zonvie_option_as_meta (RPC notification)

Dynamically change the Option-as-Meta behavior at runtime, equivalent to Neovim-Qt's `macmeta` option:

```lua
vim.rpcnotify(vim.g.zonvie_channel, "zonvie_option_as_meta", "both")
-- Values: "both", "none", "only_left", "only_right"
```

This can also be set statically via the `[input] option_as_meta` config key.

### zonvie_ime_off (RPC notification)

Programmatically disable the IME input method:

```lua
vim.rpcnotify(vim.g.zonvie_channel, "zonvie_ime_off")
```

Useful for automatically switching off IME when entering normal mode via autocommands.

## Linux notes

The Linux frontend is a Wayland client that uses no toolkit: it draws on a
bare `xdg_toplevel` through EGL. It does not run under an X11 session.

- **External UI**: the external cmdline, popup menu and messages are popup
  surfaces of the window they belong to (`xdg_popup`), so they may reach
  past its edge as far as the compositor allows. Message views follow
  `[messages] msg_pos`.
- **Input method**: through `text-input-unstable-v3` (Fcitx5, IBus). The
  composition is drawn at the cursor (`[input] ime_preedit_mode =
  "overlay"`, the default) or in the buffer (`"inline"`).
- **Closing the window** sends Neovim `:confirm qa`, so an unsaved buffer is
  asked about in Neovim's own command line. With `[server] close_to_tray`
  and a tray host running (StatusNotifierItem), it hides to the tray
  instead.
- **Translucency**: `[window] opacity` and `blur` make the window
  translucent. With `blur`, zonvie asks the compositor to blur what lies
  behind it through the `ext-background-effect-v1` protocol; the compositor
  picks the strength, so `blur_radius` has no effect.
- **Titlebar**: `[window] titlebar_style = "native"` asks the compositor
  for one (`xdg-decoration-unstable-v1`); where it has none to give (GNOME,
  tiling compositors) the style acts as `"hidden"`. With `"hidden"`,
  `"unified"` or titlebar tabs zonvie draws the caption itself: the window
  buttons, a menu (New Session, About, Quit), and edges that resize where
  the compositor does not report the window as tiled or maximized
  (Hyprland reports both for every window, so its own resize binding is
  the way there).
- **Tab line** (`--exttabline`): along the header, down a sidebar or in a
  Tabs menu by `[tabline] style`. A tab is reordered by dragging it and
  becomes a window of its own when let go away from the strip.
- **External windows** (`--extwindows`): each in a toplevel of its own.
  Wayland lets no client read or set where its windows are, so the
  window-layout commands (`<C-w>H`, `<C-w>x`, ...) leave them where they
  are, and the cursor cannot be moved to the window in a direction.
  The option needs a Neovim that accepts the `ext_windows` UI option,
  which stock Neovim rejects. Windows opened with
  `nvim_open_win(..., {external = true})` work.
- **Dialogs** are zonvie windows that ask through Neovim's own prompts: the
  connection dialog (`--dialog`), SSH passwords and passphrases, crash and
  connection-failure reports. `:set guifont=*` lists the installed
  monospace families through `vim.ui.select`.
- **Window size**: remembered between runs when the window was free to
  choose it (not tiled, maximized or fullscreen). Wayland lets no client
  place its windows.
- **Devcontainer**: Docker must already be running; zonvie does not start
  it. The window shows the progress while `devcontainer up` runs.
- **Frame pacing**: where the compositor has `wp_presentation`, zonvie
  draws a frame as soon as the one before reaches the screen, once frames
  paced by the frame callback keep to the display's refresh, and goes back
  to the frame callback while frames keep missing it. Should that choice
  misbehave on a compositor, `ZONVIE_PRESENT_PACING=callback` in the
  environment keeps the frame callback (`presented` forces the other).
- **`--renderer=`** is accepted and ignored, so that a command line written
  for an earlier version still starts: there is one renderer, which
  presents the window's own surface.

## License

MIT License
