# Development Guide

This document describes how to build, run, debug, and validate Zonvie during development.

For a product overview and end-user configuration examples, see `README.md`.
For Claude-specific repository guidance, see `CLAUDE.md`.

## Prerequisites

### Common

- Zig 0.16.x (`minimum_zig_version` in `build.zig.zon`)
- Git
- Neovim available on `PATH` or configured explicitly

### macOS

- Xcode with macOS SDK
- Xcode Command Line Tools (`xcode-select --install`)
- Metal-capable macOS system

FreeType, HarfBuzz and libpng are built from source by `zig build` and linked
statically (`pkg/hbft`); no Homebrew library is needed.

### Windows

- A Zig toolchain targeting `x86_64-windows-gnu` or `aarch64-windows-gnu`.
  The app cross-compiles from any host.
- The Windows SDK's `fxc` only to regenerate the shader bytecode under
  `windows/shaders/`; CI does that on a Windows runner.

### Linux

- Development packages of Wayland (client, egl, cursor), xkbcommon,
  EGL/OpenGL (libglvnd), GLib, FreeType, HarfBuzz and Fontconfig. On
  Debian/Ubuntu: `libwayland-dev libxkbcommon-dev libopengl-dev libegl-dev
  libglib2.0-dev libfreetype-dev libharfbuzz-dev libfontconfig-dev`.
- A Wayland session to run the app in.

## Repository Layout

```text
zonvie/
├── build.zig                 # Zig build graph
├── include/                  # Public C ABI headers (zonvie_core.h, zonvie_hbft.h, ...)
├── src/core/                 # Shared Zig core: RPC, redraw, grid, flush, config,
│                             # shader compiling, and the rules the frontends share
├── pkg/                      # Build recipes for vendored C/C++ dependencies
│                             # (FreeType/HarfBuzz, glslang, SPIRV-Cross)
├── macos/
│   ├── Sources/App/          # App lifecycle and view controller
│   ├── Sources/Core/         # Swift ↔ Zig bridge and app-side core integration
│   ├── Sources/Font/         # Glyph atlas and the HarfBuzz/FreeType bridge
│   ├── Sources/Rendering/    # Metal renderer and view
│   ├── Sources/UI/           # macOS-specific UI components
│   ├── Scripts/              # build_zig_core.sh, run by the Xcode build
│   ├── Tests/                # Swift unit tests, run by `zig build test`
│   └── zonvie.xcodeproj
├── windows/
│   ├── renderer/             # D3D11 / DWrite / custom shader pipeline
│   ├── ui/                   # Windows UI helpers (messages, tabbar, dialogs, etc.)
│   ├── shaders/              # HLSL and its compiled bytecode
│   ├── callbacks.zig         # Core callback handling
│   ├── app.zig               # App state
│   ├── input.zig             # Input translation
│   └── main.zig              # Windows entry point
├── linux/
│   ├── wl/                   # Wayland protocol bindings
│   ├── renderer/             # OpenGL renderer, fonts, post-process
│   ├── shaders/              # GLSL
│   ├── callbacks.zig         # Core callback handling
│   ├── app.zig               # App state
│   └── main.zig              # Linux entry point
├── contrib/                  # Sample shaders and the agent-status Lua plugin
└── test/
    ├── *.zig                 # Unit tests
    ├── e2e/                  # Headless scenarios against a real nvim
    ├── gui/                  # Scenarios against the real app (windows appear)
    └── perf/                 # macOS scroll performance harness
```

## Build

### Zig core only

Useful when working on shared code or checking ABI-level breakage:

```bash
zig build core
```

### Tests

```bash
zig build test        # unit tests (on macOS also the Swift ones in macos/Tests)
zig build e2e         # headless scenarios against a real nvim
zig build gui-test    # scenarios against the real app; real windows appear
```

All three take `-Dtest-filter=<substring>` to run the tests whose name
contains it, e.g. `zig build gui-test -Dtest-filter=gui:main_cursor_scroll_clip`.

- `e2e` and `gui-test` start `nvim` from `PATH`; `ZONVIE_TEST_NVIM` names
  another binary.
- `gui-test` needs the app built first (the sections below). It launches
  the build in this checkout (on macOS the Debug one); `ZONVIE_TEST_APP` names another
  binary. Scenarios are gated per OS in `test/gui/runner.zig`.
- On macOS the scenarios that post scroll gestures or drags need the test
  binary trusted under System Settings > Privacy & Security >
  Accessibility, and skip themselves without it.
- On Linux `gui-test` runs under Hyprland or sway; CI uses a headless sway.

### macOS

The Xcode project builds the Zig core automatically as part of the app build.
`macos/Scripts/build_zig_core.sh` invokes `zig build core` for both
`aarch64-macos` and `x86_64-macos`, then merges the core and its static
dependencies into one universal static library.

Debug build:

```bash
xcodebuild -project macos/zonvie.xcodeproj \
  -scheme zonvie \
  -configuration Debug \
  -derivedDataPath macos/.derived \
  -destination "platform=macOS,arch=arm64" \
  build
```

Release build (single-arch, matching the CI release pipeline, which builds
each arch on its native runner; see `.github/workflows/release.yml`):

```bash
xcodebuild -project macos/zonvie.xcodeproj \
  -scheme zonvie \
  -configuration Release \
  -derivedDataPath macos/.derived \
  -destination "platform=macOS,arch=arm64" \
  ARCHS=arm64 \
  ONLY_ACTIVE_ARCH=YES \
  build
```

App bundle output:

```text
macos/.derived/Build/Products/<Configuration>/zonvie.app
```

### Windows

Debug/default build:

```bash
zig build windows -Dtarget=x86_64-windows-gnu
```

Optimized build:

```bash
zig build windows -Dtarget=x86_64-windows-gnu -Doptimize=ReleaseFast
```

Binary output:

```text
windows/zig-out/zonvie.exe
```

`-Dtarget=aarch64-windows-gnu` builds the arm64 binary.

### Linux

```bash
zig build linux
zig build linux -Doptimize=ReleaseFast
```

Binary output:

```text
linux/zig-out/zonvie
```

## Architecture Overview

Zonvie is split into a shared Zig core and thin native frontends.

### Shared Zig core

The shared core is responsible for:

- Neovim process management and RPC
- redraw event parsing
- grid state and highlight state
- flush scheduling and partial redraw handling
- vertex generation
- configuration parsing
- public C ABI for native frontends

Important files include:

- `src/core/nvim_core.zig`
- `src/core/redraw_handler.zig`
- `src/core/grid.zig`
- `src/core/flush.zig`
- `src/core/vertexgen.zig`
- `src/core/c_api.zig`

### Text and glyph pipeline

Shaping and rasterization are driven from the core through the HarfBuzz/
FreeType bridge (`include/zonvie_hbft.h`), with the frontends supplying the
rasterizer. The glyph atlas uses a two-phase core-managed approach:
- Core manages shelf packing and glyph cache (zero per-cell allocation)
- Frontend handles rasterization (FreeType on macOS and Linux, DirectWrite on Windows) and texture upload
- Atlas textures are double-buffered with COW detach for safe concurrent read/write

### Frontends

macOS frontend:

- AppKit + Swift
- Metal renderer
- Swift bridge to the Zig core in `macos/Sources/Core/ZonvieCore.swift`

Windows frontend:

- Win32 app
- D3D11 / DXGI rendering
- DirectWrite / Direct2D text integration
- renderer and UI helpers under `windows/renderer/` and `windows/ui/`

Linux frontend:

- Wayland client with no toolkit, drawing on a bare `xdg_toplevel`
- OpenGL through EGL (`linux/renderer/gl_renderer.zig`)
- FreeType / HarfBuzz / Fontconfig text
- GLib/GIO for D-Bus (single instance, tray)

## Core ↔ Frontend Contract

### Per-grid rendering diagnostics

Enable the existing debug log and verbose tier in `zonvie/config.toml`:

```toml
[log]
enabled = true
verbose = true
perf_only = false
scroll_only = false
```

Launch the newly built app with `--log <output-path>`. Capture from startup
through the reproduction; keep the complete log, reproduction steps, source
revision plus uncommitted diff, and a screenshot or recording of the issue.
Filter `[render_trace]` for the new rendering diagnostics.
These records contain IDs, geometry, counts, and state, not buffer text.
Other existing verbose records may contain buffer text; inspect before sharing.

- `flush`: frontend callback sequence number, including rejected attempts.
  The frontend stamps core records with the same ID; no C ABI change is needed.
  IDs are local to one frontend instance/run, not globally unique. The core's
  `budget_transaction` field describes vertex-budget accounting, not the
  frontend bracket: mirrored glyph storage is released after that accounting
  closes. Standalone core submissions outside a callback bracket carry the
  last callback ID; use the `begin`/`end` records to distinguish them.
- `side=core`: `layout_stage` and per-grid `placement`, `row_send`,
  `cursor_send`, `row_shift_send`, `destroy_stage`, `destroy_release`, and the
  final `end outcome=commit|abort`. A retry has a new flush ID.
- `side=macos|windows|linux`: row receipt/routing, hosted row staging, cursor routing
  or `cursor_ignore reason=empty_nonowner`, layout staging or deferral,
  surface commit/abort, destruction staging/release, and the bracket outcome.
  A receive/route record alone does not prove successful publication; check
  the matching frontend and core `end` records. These are CPU transaction
  diagnostics, not proof of GPU completion or correct on-screen pixels.
- `metadata_bytes` / `metadata_limit_bytes`: tracked layout storage in the
  core and Windows frontend, including retained list allocations. This is
  not total process/GPU memory. macOS currently reports
  `metadata_budget=enforcement_pending`; its metadata budget is not yet enforced.

Run `zig build test -Dtest-filter='render trace'` for gating and aborted-flush
destruction ordering, and `zig build gui-test -Dtest-filter=gui:render_trace`
to verify matching core/frontend IDs in a real external-window lifecycle.

Verbose tracing adds formatting and file I/O and is for correctness diagnosis,
not performance comparisons. Disable `verbose` for timing measurements. With
tracing disabled, the added paths do not format strings, traverse layer lists
for diagnostics, allocate buffers, or create GPU resources.

Rendering review follow-up (2026-09-07): external hosted layers can retain
their back texture for unchanged, non-glow blink frames. The verbose
`event=retained_content_reuse` record reports zero root/hosted row draws for
that path. This is an operation-count diagnostic, not a measured frame-time
improvement. Release before/after GPU timings remain outstanding. Windows
still conservatively redraws all rows when hosted layers are present, and
macOS uses dirty surface bands for opaque, non-glow hosted content updates
without layout changes or active root scrolling. Blur, glow, layout changes,
and animated frames still use full recomposition; hosted GPU pixel copies
remain disabled.

Hosted rows use the existing synchronous row-buffer growth and reuse path,
just like root rows. Ordinary capacity growth must not abort a flush and
enter the asynchronous retry backoff. The Metal regression test submits
new grids and growing row contents across all three write sets without a
provision/retry round trip. The withdrawn asynchronous layer provisioning
caused three capacity-driven aborts and 112 ms of retry timers in a user
trace (about 320 ms from float placement to CPU commit, not GPU presentation).
After withdrawal, the Debug opaque-hosted GUI scenario recorded placement
to frontend commit in 11.7 ms on the main surface and 5.7 ms on the external
surface, both in the first submitting flush. These are verbose-log CPU
timings from a different scene, not a before/after speedup or GPU latency.
No Release frame-time or Windows hardware performance measurements have
been made for this follow-up; GUI image comparisons validate correctness,
not latency.
The opaque hosted-row GUI scenario observed a six-row damage band on a
20-row external surface and matched the resulting image against a full
redraw. This is a damage-count observation, not a frame-time measurement.

### ABI reference

The public ABI is defined in `include/zonvie_core.h`.

Important contract areas:

- exported C API functions
- callback struct layout
- vertex update modes:
  - `on_vertices_row`
  - `on_grid_row_scroll`
- per-surface layer placement:
  - `on_surface_layout`
  - `on_grid_destroy`
- flush bracketing callbacks:
  - `on_flush_begin`
  - `on_flush_end`
- font/layout notifications:
  - `on_guifont`
  - `on_linespace`
- ext UI callbacks:
  - cmdline
  - popupmenu
  - messages
  - tabline
  - external windows

When changing shared behavior, verify every frontend consumer (macOS, Windows, Linux), not just the header.

## Rendering / Flush Model

The current rendering model is flush-driven.

High-level flow:

1. Neovim sends redraw events over RPC.
2. The core updates grid and UI-extension state.
3. A flush cycle begins.
4. `on_flush_begin` gives the frontend a chance to prepare or abort the flush.
   - Atlas back-texture sync: two-phase approach — phase 1 handles CPU sync and no-op cases without a command buffer; phase 2 creates a command buffer only when GPU blit is needed.
   - Vertex buffer sets are shallow-copied (COW) from the committed set.
5. The core performs atlas work and vertex generation.
   - Glyph rasterization and atlas upload callbacks fire synchronously.
6. Vertex callbacks submit main-grid, cursor, row, and external-grid updates.
   - Row buffers use COW detach: shared buffers are written in-place when the GPU semaphore guarantees no in-flight read.
   - Cursor buffers are independently owned per buffer set (no COW sharing).
7. `on_flush_end` commits the flush on the frontend side.

This matters for correctness:

- partial redraw must preserve prior buffers when update flags do not include them
- aborted flushes must preserve dirty state for retry
- layout-dependent rendering must stay synchronized with the dimensions used during flush
- COW detach must not create unbounded MTLBuffer allocations (pool-alias safety)

Rendering resource limits are split between logical core accounting and
frontend-owned physical storage:

- The core rejects a single vertex callback above 256 MiB, a completed surface
  above 256 MiB, or all completed surfaces above 512 MiB. Surface and aggregate
  limits are evaluated against the completed flush state, so replacing old
  rows cannot fail only because old and new counts temporarily coexist. The
  per-callback figure must equal both frontends' row-buffer ceilings
  (`surfaceMaxVertexBufferCapacity`, `max_buffer_bytes`); a lower frontend
  ceiling turns an accounted core rejection into a repeating allocation error.
- Main-grid row-to-subgrid indexing is limited to 8 MiB. Layout mutations that
  would exceed the limit fail before publication and preserve the previous
  layout. An unchanged layout generation reuses the existing index.
- Frontends must separately bound their physical GPU allocations. Buffering and
  copy-on-write can require more storage than the core's logical totals. Core
  acceptance does not promise that every frontend can represent the frame. If
  a fixed frontend budget cannot provision a flush, it must call
  `zonvie_core_fail_render_budget`; that failure is a deliberate terminal UI
  session outcome, not retryable backpressure.
- macOS row storage has a 256 MiB per-surface peak and a 512 MiB process-wide
  peak shared by the main renderer and all external windows. Both limits count
  unique live MTLBuffer objects plus replacement reservations. Ordinary row
  submission charges each fresh buffer to the process-wide ledger; a refusal
  is an allocation failure, whose recovery path runs the provisioning planner.
  The per-surface limit is checked only by that planner. With three
  sets and two private slots per set, a fresh 42 MiB row fits the per-surface
  byte limit while a 44 MiB row is rejected even though it remains below the
  core's logical 256 MiB callback limit; the boundary is covered by the Metal
  provisioning test. This provisioning budget, not the core callback limit, is
  the binding per-row ceiling on the recovery path.
- Windows row vertex buffers use the same 256 MiB per-surface and 512 MiB
  process-wide physical byte limits. Growth reserves the complete replacement
  buffer while the old buffer is still live, commits accounting only after
  `CreateBuffer` succeeds, and releases ownership on row shrink, surface
  destruction, or device loss. Exceeding either fixed limit terminates the UI
  session through `zonvie_core_fail_render_budget`. Rows of grids drawn as
  layers belong to no surface, so all of them together are charged as one
  surface; a layer that shrinks releases the rows past its height.
- Windows scrollbar underlay capture and restore are part of the paint
  transaction. A missing D3D resource or function stops Present, clears the
  saved-underlay state, and requests a full retry; unchanged track geometry
  does not suppress a later allocation attempt.
- Completed external-surface vertex totals are maintained incrementally across
  membership, resize, scroll, and row replacement. A layout-generation change
  therefore does not scan every external grid at flush begin. Abort recovery
  still visits all surfaces to invalidate their row ledgers and request the
  necessarily full resend.
- macOS contraction provisioning replaces private row buffers whose capacity
  exceeds twice the current row demand. The newly committed set retires its own
  oversized detach/private storage while retaining active content. Zero is a
  valid known column count; a zero-column commit also retires the newly
  committed active row storage. Three-set rotation then converges storage to a
  later narrow demand. Note this describes the provisioning path only: ordinary
  row submission on both the main grid and external grids allocates
  synchronously inside the redraw callback, because the asynchronous
  pre-provisioning gate did not converge under sustained scroll. Provisioning
  now runs only to recover from a genuine allocation failure.
- Windows device-loss recovery continues until the device is rebuilt or the
  main HWND is torn down. Retries use exponential backoff capped at 30 seconds;
  after three failed attempts Zonvie warns once without terminating recovery.
- Windows draws a slot whose row moved (`row != slot.origin_row`) in one of two
  ways. A root grid at rest shifts the D3D viewport by the move; layers, and a
  root grid while it smooth-scrolls, shift through the layer transform
  (`slotRowShiftPx`) under the unshifted viewport. The asymmetry is
  deliberate. Do not add a pixel offset (smooth scroll or anything else) on
  top of a shifted viewport: D3D clips to the viewport whatever the scissor
  says, so a slot whose origin is near the grid's edge loses whole-row bands
  of the offset. `render_pipeline_helpers.rootRowShift` decides the placement
  for the root's row and bloom draws; its tests pin the invariant.

## Development Features To Be Aware Of

The current codebase includes development-sensitive behavior for:

- ext_cmdline
- ext_popupmenu
- ext_messages
- ext_tabline
- ext_windows (each Neovim window as a separate OS window)
- neon/glow effects (Dual Kawase bloom post-processing)
- custom shader chains (whole-surface and per-window) and their cell inputs
- smooth scrolling (keyboard ease, trackpad gestures, retained rows)
- per-window fonts
- editor cards and split islands (`[window] titlebar_style`, `island_mode`)
- variable font support (fvar variation axes)
- SSH mode and askpass flow
- devcontainer mode and rebuild flow
- quit confirmation / unsaved-buffer checks
- default color updates and other UI-side notifications

Changes in these areas usually require checking the macOS, Windows and Linux implementations.

## Logging and Debugging

### Application logging

You can enable logging with:

```bash
zonvie --log /tmp/zonvie.log
```

Or via config:

```toml
[log]
enabled = true
path = "/tmp/zonvie.log"
```

`[log] perf_only`, `scroll_only` and `verbose` choose which lines are
written (see the README). Log formatting costs enough to move frame
timings: for timing work on macOS use the allocation-free frame tracer and
the harness in `test/perf/` (its `README.md`) instead of the log.

### Development notes

- Prefer narrow builds/tests while iterating.
- When touching shared ABI or redraw behavior, inspect every frontend before concluding a change is safe.
- When touching performance-sensitive code, note whether allocations, lock contention, or flush behavior changed.

### Speeding up `grid_line` decoding

`grid_line` is the highest-volume redraw event, and decoding it currently
materialises a full `mp.Value` tree before `handleRedraw` walks it. A
zero-copy streaming decoder (`mpack_stream.zig` + `handleRedrawStream` +
`streamGridLine`) was written to avoid that and later removed. Read this
before attempting it again.

**Half of the benchmark that justified removing it was invalid.**
`test/mpack_bench.zig` (recover with `git show $(git log --diff-filter=D --format=%h -- test/mpack_bench.zig)~1:test/mpack_bench.zig`)
held two independent benches, and they are not equally trustworthy.

* *"redraw grid_line decode paths"* compared `mp.decode` against
  `InnerDecoder + decodeFromStream`. Both build a full `Value` tree, so the
  payload shape does not matter and the comparison is sound. This is where
  the "Value tree is 1.24x–1.94x faster" figure came from. It says the
  streaming decoder's machinery lost at building `Value` trees — it says
  nothing about writing cells straight into the grid, which was the whole
  point of the design.
* *"redraw full-path"* is the one that was supposed to measure that, and it
  did not. It built `grid_line` tuples with four fields, but both decode
  paths discard tuples with fewer than five
  (`[grid, row, col_start, cells, wrap]`), so no cell was ever written on
  either side. Worse, the two sides were doing different amounts of work:
  the Value side still decoded the entire frame into a tree (2.3 MiB of
  arena at 10k cells) while the streaming side only skipped bytes — and the
  streaming side still lost by 1.35x–1.42x. The recorded "new: 0 arena
  bytes" reads as proof that `streamGridLine` does not allocate; it is
  equally consistent with `streamGridLine` never having run.

A replacement harness must assert that cells actually reached the grid before
any of its numbers are quoted.

**Where the cost might be.** The original author's stated root cause was that
the generic `readHead -> ValueHead union -> switch` layer costs more per cell
than `mp.decode`'s direct dispatch. That is a hypothesis, not a measurement:
no bench ever isolated it, and `mp.decode` allocates per node while the
streaming path does not. Treat it as the first thing to test, not as
settled. The concrete structural cost that *is* visible in the removed code
is the two passes over each frame (skip-validate, then decode) and the
re-entry into `handleRedraw` once per non-`grid_line` event, which repeats
that function's per-batch prologue every time.

A serious attempt would bypass the generic decoder and read tag bytes
directly for `grid_line` only, leaving every other event on the existing
path — but note the constraint that made the removed version re-enter
`handleRedraw` per event in the first place: `grid_line` and the events
around it must still be applied in wire order, so a fast path cannot simply
batch all `grid_line` events and run the rest afterwards. Little of the
removed code would be reusable either way.

**What a streaming decoder must carry that the removed one did not.**
`mp.decode` enforces a recursion depth limit, a container-item limit, an
allocation budget and a blob-size limit. The removed streaming bridge had
none of them, so a crafted frame could exhaust the stack outright. Any
replacement needs equivalent guards before it goes anywhere near the RPC
loop, along with a decision about frame-buffer lifetime: zero-copy views
point into the reader's backing store, which a later `fill()` can move
while frontend callbacks are still running.

The per-cell semantics that any implementation must reproduce (sticky `hl`,
`-1` inheriting from the left except at column 0, `repeat == 0` writing
nothing, multi-codepoint clusters going to the overflow map) are pinned by
the `grid_line` tests in `src/core/redraw_handler.zig`.

## Validation Checklist

Before considering a change complete, validate the narrowest relevant subset of the following:

### Core / rendering

- basic editing and cursor movement
- resize correctness
- `guifont` changes
- `linespace` changes
- partial redraw behavior
- flush correctness after resize or scale changes

### UI extensions

- ext_cmdline
- ext_popupmenu
- ext_messages
- ext_tabline
- external windows / multigrid flows

### Environment-dependent features

- SSH connection and authentication prompt flow
- devcontainer startup
- devcontainer rebuild path
- quit confirmation with unsaved buffers

### Automated checks

- `zig build test`
- `zig build e2e` for redraw, RPC and message-routing changes
- `zig build gui-test -Dtest-filter=<scenario>` for what only shows on screen
- targeted platform build for the code you touched

CI (`.github/workflows/`) builds the app for macOS, Windows and Linux on
both architectures (`ci.yml`). `test.yml` runs the unit and GUI tests on all
three and the E2E tests on macOS and Linux.
