# CLAUDE.md

You are working in Zonvie, a high-performance Neovim GUI.

See `README.md` for product overview and `DEVELOPMENT.md` for detailed build/setup steps.

## Project Priorities

- Preserve correctness of the Neovim `ui` API first.
- Preserve the core/frontend ABI contract in `include/zonvie_core.h`.
- Optimize for low-latency rendering and predictable frame time.
- Do not add allocations to redraw/flush hot paths unless the change is explicitly justified and measured.
- Keep platform-specific UI details in frontends; keep shared behavior in the Zig core.

## Design

The aim is code that can be trusted from its signature, its contract and its tests, so that a reviewer does not have to read the body to know what a call does.

- Contracts: a function or type with requirements has its precondition, postcondition and, for a type, its invariant decided before it is implemented. They are written where something checks them: in the type when the type can rule the bad value out, otherwise as an assert or `precondition` at the top of the function, and as tests at the boundary values, written before the implementation. A doc comment states only what none of those can show (a unit or coordinate space the name lacks, a postcondition no test pins down), because a comment that nothing checks goes stale and is still believed. A violated precondition is the caller's bug.
- Functions without side effects: a function computes from its arguments and returns a value. It does not write to its arguments, to globals or to instance state, and does no I/O, because a caller cannot see any of that from the signature. Code that has to (GPU, window system, shared state) is kept apart and thin, and calls the functions that decide what to draw, where, and whether to skip a frame (`src/core/frontend_rules.zig`, `macos/Tests/`).
- Abstraction: the caller reads what is computed, not how. Arithmetic that stands for one concept (a clip band, a viewport origin, a scroll offset) lives in one named function or type that holds its invariant, unit and coordinate space, instead of being repeated inline at call sites. This matters most where two sides would otherwise each assume their own convention: core ↔ frontend, CPU ↔ shader, one OS ↔ another, main window ↔ external window. A rule every OS follows lives in the core, and the main window and external windows use one implementation that differs by parameter. The exception is an abstraction that puts allocation or indirection on a per-cell or per-frame path.
- A bug fix starts with a test that fails because of the bug.

## Rules That Must Not Be Broken

- For behavior that is not fully specified in `include/zonvie_core.h`, verify the corresponding Zig core implementation and every frontend consumer (macOS, Windows, Linux).
- If you change callback semantics, layout behavior, or vertex submission behavior, update all affected frontends in the same change.
- For `on_vertices_row(...)`, a cursor-only callback must not replace row contents, and rows not resent must keep their previous contents.
- For row updates, preserve partial redraw correctness over micro-optimizations.
- Do not change exported C ABI signatures, struct layouts, callback signatures, or enum values unless the change is coordinated across consumers.

## When Editing Performance-Sensitive Paths

Applies especially to:
- `src/core/flush.zig`
- `src/core/vertexgen.zig`
- `src/core/redraw_handler.zig`
- text shaping / rasterization / atlas code
- `macos/Sources/Rendering/GridSurfaceRenderer.swift` (triple-buffered vertex sets, COW detach)
- `macos/Sources/Font/GlyphAtlas.swift` (double-buffered atlas, two-phase prepare)
- `windows/renderer/d3d11_renderer.zig`, `windows/app.zig` (row slots, layer transforms)
- `linux/renderer/gl_renderer.zig` (partial-frame bands)

Requirements:
- avoid heap work on per-frame or per-cell paths
- prefer persistent buffers and capacity reuse
- avoid adding lock contention to render/input paths
- keep dirty-region behavior correct under partial redraw
- macOS: do not create MTLBuffer/MTLTexture objects in per-flush or per-frame paths (IOAccelerator leak risk)
- macOS: COW detach pool buffers may alias the committed set; removing the alias guard is safe only when the GPU semaphore guarantees no in-flight read
- if performance-sensitive behavior changes, include a short measurement note in the final summary

## Neovim UI Compliance

When changing redraw or layout handling, verify the affected events against the callback contracts in `include/zonvie_core.h` and the Neovim UI spec. `flush` must only clear dirty state after successful submission.

## Conventions

- Comments must be in English.
- Comments state invariants and reasons; history (commit hashes, "previously", "this branch") belongs in commit messages.
- Use explicit unit suffixes in names where relevant: `_px`, `_pt`, `_rows`, `_cols`, `26_6`.

## File Access Boundaries

- Write only inside this repository: a change outside it is not reviewed or versioned with the work. `tmp/` is the place for scratch files, logs and intermediate output.
- Read outside the repository when the task needs it (a Neovim checkout, system headers, the zonvie `config.toml` a reported behaviour depends on), and say what was read.
- Code and tests must not depend on a path outside the repository existing.

## Build / Test

Common commands (details and prerequisites in `DEVELOPMENT.md`):
- `zig build core`
- `zig build test` (unit), `zig build e2e` (headless, real nvim), `zig build gui-test` (real app; needs the app built). All take `-Dtest-filter=<substring>`.
- `zig build windows -Dtarget=x86_64-windows-gnu`
- `zig build linux`
- `xcodebuild -project macos/zonvie.xcodeproj -scheme zonvie -configuration Debug -derivedDataPath macos/.derived -destination "platform=macOS,arch=arm64" build`
