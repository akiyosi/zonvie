const std = @import("std");

// Resolve the build-time version string from git. Returns the output of
// `git describe --tags --always --dirty` (e.g. "v0.3.21", "v0.3.21-9-g4eb0177",
// or "v0.3.21-dirty"). Falls back to "0.0.0-unknown" when git is unavailable
// (e.g. a shallow CI checkout with no tags, or a source tarball without .git).
fn gitVersion(b: *std.Build) []const u8 {
    // Zig 0.16: process spawning in build scripts goes through the build
    // graph's Io. `runAllowFail` returns captured stdout or an error we map to
    // the unknown-version fallback.
    var code: u8 = undefined;
    const stdout = b.runAllowFail(
        &.{ "git", "describe", "--tags", "--always", "--dirty" },
        &code,
        .ignore,
    ) catch return "0.0.0-unknown";
    return std.mem.trim(u8, stdout, " \t\r\n");
}

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const host_os = @import("builtin").os.tag;

    // Run only the tests whose name contains this substring, e.g.
    // `zig build e2e -Dtest-filter=scrollbind`. Wired into the three
    // multi-scenario binaries: `test`, `e2e` and `gui-test`. A binary whose
    // names all miss the filter simply runs nothing and passes.
    //
    // This exists so that iterating on one scenario never means editing a
    // shared registration file: commenting out or deleting other scenarios to
    // go faster loses them silently, because the build still succeeds.
    const test_filter = b.option(
        []const u8,
        "test-filter",
        "Run only tests whose name contains this substring (test, e2e, gui-test)",
    );
    const test_filters: []const []const u8 =
        if (test_filter) |f| &.{f} else &.{};

    // TOML parser dependency
    const zig_toml = b.dependency("zig-toml", .{
        .target = target,
        .optimize = optimize,
    });

    // Shader-compile dependency: glslang (GLSL -> SPIR-V).
    // Games-by-Mason's Zig-0.15-compatible port. Pulls upstream
    // KhronosGroup/glslang + SPIRV-Tools + SPIRV-Headers as transitive deps.
    //
    // We always build the shader-compile deps with ReleaseFast regardless
    // of the parent optimize mode. Rationale: Zig's Debug mode enables
    // UBSan for C/C++ code and references __ubsan_* runtime symbols. Those
    // do not cascade through static-lib-to-static-lib linkage, so Xcode
    // (which links the merged archive without a UBSan runtime) cannot
    // resolve them. Shader compilation is a startup-time operation where
    // Debug/ReleaseFast tradeoff is irrelevant.
    const shader_dep_optimize: std.builtin.OptimizeMode = .ReleaseFast;

    const glslang_dep = b.dependency("glslang", .{
        .target = target,
        .optimize = shader_dep_optimize,
    });

    // Shader-compile dependency: SPIRV-Cross (SPIR-V -> MSL / HLSL).
    // Locally vendored wrapper under pkg/spirv_cross/. Fetches upstream
    // KhronosGroup/SPIRV-Cross via the Zig package manager.
    const spirv_cross_dep = b.dependency("spirv_cross", .{
        .target = target,
        .optimize = shader_dep_optimize,
    });

    // Build-time options module. Carries the git-derived version string,
    // consumed by c_api.zig to back zonvie_version(). createModule() is called
    // per consumer so each gets its own import of the same option set.
    const build_opts = b.addOptions();
    build_opts.addOption([]const u8, "version", gitVersion(b));

    const core_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .root_source_file = b.path("src/core/c_api.zig"),
        .imports = &.{
            .{ .name = "toml", .module = zig_toml.module("toml") },
            .{ .name = "build_options", .module = build_opts.createModule() },
        },
    });

    const core_lib = b.addLibrary(.{
        .name = "zonvie_core",
        .linkage = .static,
        .root_module = core_mod,
    });
    core_lib.bundle_compiler_rt = true;

    // Link glslang static library into core_lib so its symbols are
    // available to zonvie_shader_compile_glsl. Headers installed by the
    // upstream package become visible to the core module's C translation.
    // Zig 0.16: link* methods live on the Module, not the Compile step.
    const glslang_lib = glslang_dep.artifact("glslang");
    core_mod.linkLibrary(glslang_lib);

    // Link SPIRV-Cross static library.
    const spirv_cross_lib = spirv_cross_dep.artifact("spirv_cross");
    core_mod.linkLibrary(spirv_cross_lib);

    b.installArtifact(core_lib);

    // glslang has many transitive static libraries (MachineIndependent,
    // OSDependent, GenericCodeGen, SPIRV, SPIRV-Tools + its family). They
    // are automatically propagated for Zig-built consumers (zonvie.exe on
    // Windows) but NOT for the Xcode-linked macOS app. Install each one so
    // the macOS Xcode build script can merge them into a single archive.
    const shader_dep_lib_names = [_][]const u8{
        "glslang",
        "MachineIndependent",
        "OSDependent",
        "GenericCodeGen",
        "SPIRV",
        "SPVRemapper",
        "glslang-default-resource-limits",
        "SPIRV-Tools",
        "SPIRV-Tools-opt",
        "SPIRV-Tools-link",
        "SPIRV-Tools-reduce",
    };

    // Core-only step for macOS. Installs zonvie_core plus every shader
    // dep library into zig-out/lib so the Xcode script can libtool them
    // into one merged libzonvie_core.a.
    const core_step = b.step("core", "Build core library only");
    core_step.dependOn(&b.addInstallArtifact(core_lib, .{}).step);
    for (shader_dep_lib_names) |name| {
        const lib = glslang_dep.artifact(name);
        const install_step = b.addInstallArtifact(lib, .{});
        b.getInstallStep().dependOn(&install_step.step);
        core_step.dependOn(&install_step.step);
    }
    {
        const install_step = b.addInstallArtifact(spirv_cross_lib, .{});
        b.getInstallStep().dependOn(&install_step.step);
        core_step.dependOn(&install_step.step);
    }

    // FreeType/HarfBuzz/libpng for the macOS app (and its shaping test),
    // with their headers. Release-built for the same UBSan reason as the
    // shader deps above.
    const hbft_dep = if (target.result.os.tag == .macos)
        b.lazyDependency("hbft", .{ .target = target, .optimize = shader_dep_optimize })
    else
        null;
    if (hbft_dep) |dep| {
        for ([_][]const u8{ "freetype", "harfbuzz", "png" }) |name| {
            const install_step = b.addInstallArtifact(dep.artifact(name), .{});
            b.getInstallStep().dependOn(&install_step.step);
            core_step.dependOn(&install_step.step);
        }
    }

    const win_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .root_source_file = b.path("windows/main.zig"),
        .imports = &.{
            .{ .name = "zonvie_core", .module = core_mod },
            .{ .name = "toml", .module = zig_toml.module("toml") },
        },
        .omit_frame_pointer = false,
    });

    const win_exe = b.addExecutable(.{
        .name = "zonvie",
        .root_module = win_mod,
    });
    win_exe.subsystem = .Windows;
    // Zig 0.16: link* and resource files live on the Module, not Compile.
    win_mod.linkLibrary(core_lib);

    // Add Windows application icon
    win_mod.addWin32ResourceFile(.{
        .file = b.path("windows/resources/zonvie.rc"),
    });

    // Win32 GUI basics (GDI).
    if (target.result.os.tag == .windows) {
        win_mod.linkSystemLibrary("user32", .{});
        win_mod.linkSystemLibrary("gdi32", .{});
        win_mod.linkSystemLibrary("kernel32", .{});
        win_mod.linkSystemLibrary("imm32", .{}); // IME support

        // --- Add: DirectWrite/Direct2D + COM ---
        win_mod.linkSystemLibrary("dwrite", .{});
        win_mod.linkSystemLibrary("d2d1", .{});
        win_mod.linkSystemLibrary("ole32", .{});

        // --- Add: D3D11 + DXGI (+ D3DCompiler for runtime shader compile) ---
        win_mod.linkSystemLibrary("d3d11", .{});
        win_mod.linkSystemLibrary("dxgi", .{});
        win_mod.linkSystemLibrary("d3dcompiler_47", .{});

        // --- Add: DirectComposition + DWM for transparency ---
        win_mod.linkSystemLibrary("dcomp", .{});
        win_mod.linkSystemLibrary("dwmapi", .{});

        // --- Add: CredUI for password dialogs ---
        win_mod.linkSystemLibrary("credui", .{});

        // --- Add: Registry + Shell for file associations ---
        win_mod.linkSystemLibrary("advapi32", .{});
        win_mod.linkSystemLibrary("shell32", .{});

        // --- Timer resolution for reducing scheduler quantum ---
        win_mod.linkSystemLibrary("winmm", .{});

        // --- AlphaBlend (color-emoji tab indicator composite) ---
        win_mod.linkSystemLibrary("msimg32", .{});

        // --- ChooseFontW (`:set guifont=*` font picker) ---
        win_mod.linkSystemLibrary("comdlg32", .{});
    }

    const install_win = b.addInstallArtifact(win_exe, .{
        .dest_dir = .{ .override = .{ .custom = "../windows/zig-out" } },
    });
    const windows_step = b.step("windows", "Build Windows frontend");
    windows_step.dependOn(&install_win.step);

    // Unit tests for windows/app.zig and what it imports: the layer draw
    // planner, input, logging, and the DirectWrite renderer's shaping,
    // GSUB-trigger, variation-axis and font-face tests against installed fonts.
    // It reaches Win32 through the renderer, so it builds only for a Windows
    // target and runs only on a Windows host (`zig build test` there).
    var windows_app_tests: ?*std.Build.Step.Compile = null;
    if (target.result.os.tag == .windows) {
        const app_test_mod = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .root_source_file = b.path("windows/app.zig"),
            .imports = &.{
                .{ .name = "zonvie_core", .module = core_mod },
                .{ .name = "toml", .module = zig_toml.module("toml") },
            },
        });
        app_test_mod.linkLibrary(core_lib);
        for ([_][]const u8{
            "user32", "gdi32",   "kernel32", "imm32",    "dwrite",
            "d2d1",   "ole32",   "d3d11",    "dxgi",     "d3dcompiler_47",
            "dcomp",  "dwmapi",  "credui",   "advapi32", "shell32",
            "winmm",  "msimg32", "comdlg32",
        }) |name| app_test_mod.linkSystemLibrary(name, .{});
        const app_tests = b.addTest(.{
            .name = "zonvie-app-test",
            .root_module = app_test_mod,
            .filters = test_filters,
        });
        windows_app_tests = app_tests;
        const app_test_step = b.step("windows-app-test", "Build the Windows app unit tests");
        app_test_step.dependOn(&b.addInstallArtifact(app_tests, .{
            .dest_dir = .{ .override = .{ .custom = "../windows/zig-out" } },
        }).step);
    }

    // Win32 contract test for the top-level HWND wake cookie storage. Compile
    // it with every Windows frontend build; execute it when the build host can
    // create a real Win32 window.
    const wake_state_test_mod = b.createModule(.{
        .target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu }),
        .optimize = optimize,
        .link_libc = true,
        .root_source_file = b.path("test/windows/wake_state_integration.zig"),
    });
    wake_state_test_mod.linkSystemLibrary("user32", .{});
    wake_state_test_mod.linkSystemLibrary("kernel32", .{});
    const wake_state_tests = b.addTest(.{
        .name = "zonvie-wake-state-test",
        .root_module = wake_state_test_mod,
    });
    windows_step.dependOn(&wake_state_tests.step);
    const wake_state_test_step = b.step("windows-wake-state-test", "Build the top-level HWND wake-state integration test");
    wake_state_test_step.dependOn(&b.addInstallArtifact(wake_state_tests, .{}).step);
    // Linux frontend
    //
    // A Wayland client with no toolkit (linux/main.zig, linux/wl/window.c).
    // GLib, EGL, OpenGL, fontconfig and hbft are reached through hand-written
    // extern "c" declarations (no @cImport), so a cross build from macOS
    // compiles the Zig without system headers. No GTK and no X11: a toolkit
    // call would be a link error.
    const linux_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .root_source_file = b.path("linux/main.zig"),
        .imports = &.{
            .{ .name = "zonvie_core", .module = core_mod },
            .{ .name = "toml", .module = zig_toml.module("toml") },
        },
    });

    // A CPU model alone (-Dcpu, as the release build passes) still links
    // against the host's system libraries, so only OS, arch and ABI count.
    const host = @import("builtin");
    const is_cross = target.result.os.tag != host.os.tag or
        target.result.cpu.arch != host.cpu.arch or
        target.result.abi != host.abi;

    const linux_exe = b.addExecutable(.{
        .name = "zonvie",
        .root_module = linux_mod,
    });
    linux_mod.linkLibrary(core_lib);

    // C sources and system libraries: they need the system's headers and
    // .so files, so a cross build omits them.
    if (target.result.os.tag == .linux and !is_cross) {
        // HarfBuzz/FreeType bridge (shared C implementation used by all
        // frontends).
        linux_mod.addCSourceFile(.{
            .file = b.path("macos/Sources/Font/HBFTBridge.c"),
            .flags = &.{},
        });
        // The window: xdg-shell, EGL, keyboard, pointer, selections, IME.
        linux_mod.addCSourceFile(.{
            .file = b.path("linux/wl/window.c"),
            .flags = &.{},
        });
        // ext-background-effect-v1 (compositor blur behind the window).
        linux_mod.addCSourceFile(.{
            .file = b.path("linux/wl_blur.c"),
            .flags = &.{},
        });
        linux_mod.linkSystemLibrary("wayland-client", .{});
        linux_mod.linkSystemLibrary("wayland-egl", .{});
        linux_mod.linkSystemLibrary("wayland-cursor", .{});
        linux_mod.linkSystemLibrary("xkbcommon", .{});
        // libOpenGL, not libGL: the same entry points without GLX, which
        // would load Xlib.
        linux_mod.linkSystemLibrary("OpenGL", .{});
        linux_mod.linkSystemLibrary("EGL", .{});
        linux_mod.linkSystemLibrary("freetype2", .{});
        linux_mod.linkSystemLibrary("harfbuzz", .{});
        linux_mod.linkSystemLibrary("fontconfig", .{});
        // GLib for the main loop. GObject and GIO for D-Bus alone (the IM
        // framework's off switch, the tray item, notifications): a bus
        // connection opens at the first call, never at startup.
        linux_mod.linkSystemLibrary("glib-2.0", .{});
        linux_mod.linkSystemLibrary("gobject-2.0", .{});
        linux_mod.linkSystemLibrary("gio-2.0", .{});
    }

    const linux_step = b.step("linux", "Build Linux frontend");

    if (is_cross) {
        // Cross-compilation (e.g. from macOS): system .so files are not
        // available. Produce a compiled object to verify Zig compilation
        // succeeds. The full executable must be built natively on Linux.
        const linux_obj = b.addObject(.{
            .name = "zonvie",
            .root_module = linux_mod,
        });
        linux_step.dependOn(&linux_obj.step);
    } else {
        const install_linux = b.addInstallArtifact(linux_exe, .{
            .dest_dir = .{ .override = .{ .custom = "../linux/zig-out" } },
        });
        linux_step.dependOn(&install_linux.step);
    }

    // Unit tests
    const test_step = b.step("test", "Run unit tests");
    if (host_os == .windows and target.result.os.tag == .windows) {
        test_step.dependOn(&b.addRunArtifact(wake_state_tests).step);
        // The DirectWrite shaping, GSUB trigger and font-face tests need a real
        // Windows font stack, so they run here rather than on the CI Linux job.
        if (windows_app_tests) |t| test_step.dependOn(&b.addRunArtifact(t).step);
    }

    // Standalone Swift unit tests: each compiles a few macos/Sources files
    // together with one macos/Tests/*Tests.swift into its own executable.
    if (target.result.os.tag == .macos) {
        const SwiftTest = struct {
            exe_name: []const u8,
            sources: []const []const u8,
            tsan: bool = false,
            /// C header imported into the module, for sources that call the core.
            objc_header: ?[]const u8 = null,
        };
        const swift_tests = [_]SwiftTest{
            // External-grid font reset intersection test. It uses barriers to
            // force the notification/commit ordering that previously erased
            // freshly committed row counts.
            .{
                .exe_name = "external-font-reset-tests",
                .sources = &.{
                    "macos/Sources/Rendering/ExternalFontResetState.swift",
                    "macos/Sources/Core/FlushRetryBackoff.swift",
                    "macos/Tests/ExternalFontResetStateTests.swift",
                },
                .tsan = true,
            },
            // Metal row provisioning must retain each successful private-buffer
            // prefix across retries while committed row content remains untouched.
            .{
                .exe_name = "surface-row-provision-tests",
                .sources = &.{
                    "macos/Sources/Rendering/MetalTypes.swift",
                    "macos/Tests/SurfaceRowProvisionTests.swift",
                },
            },
            // Baseline placement inside a cell: FreeType's grid-fitted metrics
            // overflow the line height it reports, and anchoring on them clips the
            // glyph at the cell edge where rows join.
            .{
                .exe_name = "font-cell-fit-tests",
                .sources = &.{
                    "macos/Sources/Font/FontCellFit.swift",
                    "macos/Tests/FontCellFitTests.swift",
                },
            },
            // The flush's staged atlas upload: glyphs in one shelf share a row
            // band and distant shelves stay apart, so the texture replace
            // copies only the rows glyphs were written to.
            .{
                .exe_name = "atlas-upload-rects-tests",
                .sources = &.{
                    "macos/Sources/Font/AtlasUploadRects.swift",
                    "macos/Tests/AtlasUploadRectsTests.swift",
                },
            },
            // A variable font's Bold/Italic faces are instances of one file:
            // FreeType must be handed their coordinates, merged with the user's.
            .{
                .exe_name = "font-instance-axes-tests",
                .sources = &.{
                    "macos/Sources/Font/FontInstanceAxes.swift",
                    "macos/Tests/FontInstanceAxesTests.swift",
                },
            },
            // Which of an NSEvent's two character strings a modified key carries.
            // The rule lived inline in both keyDown handlers and drifted; it is a
            // pure pick, so it is pinned here rather than left to a GUI run.
            .{
                .exe_name = "key-character-selection-tests",
                .sources = &.{
                    "macos/Sources/Core/KeyCharacterSelection.swift",
                    "macos/Tests/KeyCharacterSelectionTests.swift",
                },
            },
            // Smooth-scroll retained rows: which rows a scroll pushes off the edge,
            // where they must be drawn, and that staged rows reach the screen only
            // through their own bracket's commit.
            .{
                .exe_name = "scroll-retention-tests",
                .sources = &.{
                    "macos/Sources/Rendering/MetalTypes.swift",
                    "macos/Tests/ScrollRetentionTests.swift",
                },
            },
            // Where a displaced follower float is hit, and how horizontal scroll
            // input is paid out. The sub-row ease rule itself is the core's.
            .{
                .exe_name = "scroll-adjusted-row-tests",
                .sources = &.{
                    "macos/Sources/Rendering/MetalTypes.swift",
                    "macos/Tests/ScrollAdjustedRowTests.swift",
                },
            },
            // The one gate that decides whether a surface draws at all. Both
            // surfaces' original chains are transcribed in the test and every
            // assignment of their terms is enumerated against the shared one.
            .{
                .exe_name = "surface-draw-gate-tests",
                .sources = &.{
                    "macos/Sources/Rendering/SurfaceDrawGate.swift",
                    "macos/Tests/SurfaceDrawGateTests.swift",
                },
            },
            // The main-grid GPU scroll blit's arithmetic: rowEnd clamped to the
            // back texture, and the vacated band always inside the rows the
            // caller redraws. The blit itself is checked against a real texture
            // when a Metal device exists.
            .{
                .exe_name = "row-scroll-blit-plan-tests",
                .sources = &.{
                    "macos/Sources/Rendering/RowScrollBlitPlan.swift",
                    "macos/Tests/RowScrollBlitPlanTests.swift",
                },
            },
            // Sidebar cards: a label's line breaks, card heights, and the
            // cumulative row offsets that hit testing and drag reorder use.
            .{
                .exe_name = "tab-card-layout-tests",
                .sources = &.{
                    "macos/Sources/UI/TabCardLayout.swift",
                    "macos/Tests/TabCardLayoutTests.swift",
                },
            },
            // The Swift sides of shared rules: SurfaceFrameDecision's bridge
            // to the core's terms and decision, layer-placement damage, and
            // the row-capacity ledger's merge. The core calls are stubbed in
            // the test, so this checks the bridge, not the core's answer.
            .{
                .exe_name = "surface-frame-pure-tests",
                .sources = &.{
                    "macos/Sources/Rendering/MetalTypes.swift",
                    "macos/Sources/Rendering/SurfaceDrawGate.swift",
                    "macos/Sources/Rendering/SurfaceFrameDecision.swift",
                    "macos/Sources/Rendering/SurfaceDamageBands.swift",
                    "macos/Sources/Rendering/SurfaceRowCapacityRequire.swift",
                    "macos/Tests/SurfaceFramePureTests.swift",
                },
                .objc_header = "include/zonvie_frontend.h",
            },
            // Which passes a surface frame encodes: render pass, load action,
            // root rows, hosted layers, and a main-surface layer's redraw-all.
            .{
                .exe_name = "surface-frame-plan-tests",
                .sources = &.{
                    "macos/Sources/Rendering/SurfaceDrawGate.swift",
                    "macos/Sources/Rendering/SurfaceFrameDecision.swift",
                    "macos/Sources/Rendering/SurfaceFramePlan.swift",
                    "macos/Tests/SurfaceFramePlanTests.swift",
                },
                .objc_header = "include/zonvie_frontend.h",
            },
            // Split islands: which floats a card's pane draws and which the
            // overlay draws, so the composite keeps paint order.
            .{
                .exe_name = "split-float-placement-tests",
                .sources = &.{
                    "macos/Sources/Rendering/SplitFloatPlacement.swift",
                    "macos/Tests/SplitFloatPlacementTests.swift",
                },
            },
        };
        for (swift_tests) |t| {
            const compile = b.addSystemCommand(&.{ "xcrun", "swiftc" });
            if (t.tsan) compile.addArg("-sanitize=thread");
            compile.addArgs(&.{
                "-module-cache-path",
                "/tmp/zonvie-swift-module-cache",
            });
            if (t.objc_header) |h| {
                compile.addArg("-import-objc-header");
                compile.addFileArg(b.path(h));
            }
            for (t.sources) |src| compile.addFileArg(b.path(src));
            compile.addArg("-o");
            const exe = compile.addOutputFileArg(t.exe_name);
            const run = b.addSystemCommand(&.{"/usr/bin/env"});
            run.addFileArg(exe);
            test_step.dependOn(&run.step);
        }
    }

    // Core inline tests (c_api.zig and its relative imports, including the
    // redraw/flush/atlas transaction tests). Test files that import the core
    // as a separate module do not execute the dependency module's own tests.
    // For abi_header_test.zig's @cImport; only test builds reference it.
    core_mod.addIncludePath(b.path("include"));
    const core_tests = b.addTest(.{
        .root_module = core_mod,
        .filters = test_filters,
    });
    test_step.dependOn(&b.addRunArtifact(core_tests).step);

    // Key input tests
    const key_test_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("test/key_input_test.zig"),
        .imports = &.{
            .{ .name = "zonvie_core", .module = core_mod },
            .{ .name = "toml", .module = zig_toml.module("toml") },
        },
    });
    const key_tests = b.addTest(.{
        .root_module = key_test_mod,
    });
    test_step.dependOn(&b.addRunArtifact(key_tests).step);

    // MessagePack tests
    const msgpack_test_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("test/msgpack_test.zig"),
        .imports = &.{
            .{ .name = "zonvie_core", .module = core_mod },
            .{ .name = "toml", .module = zig_toml.module("toml") },
        },
    });
    const msgpack_tests = b.addTest(.{
        .root_module = msgpack_test_mod,
    });
    test_step.dependOn(&b.addRunArtifact(msgpack_tests).step);

    // RPC transport address-parser tests (inline tests in src/core/rpc_transport.zig).
    const rpc_transport_test_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("src/core/rpc_transport.zig"),
    });
    const rpc_transport_tests = b.addTest(.{
        .root_module = rpc_transport_test_mod,
    });
    test_step.dependOn(&b.addRunArtifact(rpc_transport_tests).step);

    // Shader cross-compile tests (inline tests in src/core/shader_compiler.zig).
    // Requires glslang + SPIRV-Cross linked.
    const shader_test_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
        .root_source_file = b.path("src/core/shader_compiler.zig"),
    });
    shader_test_mod.linkLibrary(glslang_lib);
    shader_test_mod.linkLibrary(spirv_cross_lib);
    const shader_tests = b.addTest(.{
        .root_module = shader_test_mod,
    });
    test_step.dependOn(&b.addRunArtifact(shader_tests).step);

    // Cursor style tests: mode_info_set must re-resolve the current mode.
    const cursor_style_test_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("test/cursor_style_test.zig"),
        .imports = &.{
            .{ .name = "zonvie_core", .module = core_mod },
            .{ .name = "toml", .module = zig_toml.module("toml") },
        },
    });
    const cursor_style_tests = b.addTest(.{
        .root_module = cursor_style_test_mod,
    });
    test_step.dependOn(&b.addRunArtifact(cursor_style_tests).step);

    // Which grid a pointer names. The rule both frontends were applying
    // separately, hoisted here; pure and inline-tested, so it runs on the
    // build host rather than needing a Windows one.
    const pointer_target_test_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("src/core/pointer_target.zig"),
    });
    const pointer_target_tests = b.addTest(.{ .root_module = pointer_target_test_mod });
    test_step.dependOn(&b.addRunArtifact(pointer_target_tests).step);

    // Whether a viewport needs a scrollbar and where its knob sits. Same
    // shape: the arithmetic both frontends had written out, with the corners
    // their two versions disagreed about pinned by the tests.
    const scrollbar_metrics_test_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("src/core/scrollbar_metrics.zig"),
    });
    const scrollbar_metrics_tests = b.addTest(.{ .root_module = scrollbar_metrics_test_mod });
    test_step.dependOn(&b.addRunArtifact(scrollbar_metrics_tests).step);

    // The cursor's rectangle from its grid-local vertices. Same shape again:
    // the bounds and the pixel inflation both frontends had written out.
    const cursor_rect_test_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("src/core/cursor_rect.zig"),
    });
    const cursor_rect_tests = b.addTest(.{ .root_module = cursor_rect_test_mod });
    test_step.dependOn(&b.addRunArtifact(cursor_rect_tests).step);

    // Whether an external popupmenu opens below or above its anchor. Same
    // shape: the two frontends flipped against different edges.
    const popup_placement_test_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("src/core/popup_placement.zig"),
    });
    const popup_placement_tests = b.addTest(.{ .root_module = popup_placement_test_mod });
    test_step.dependOn(&b.addRunArtifact(popup_placement_tests).step);

    // Message routing tests. msg_route.zig is std-only, so it is exposed as a
    // standalone module rather than pulled in through zonvie_core.
    const msg_route_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("src/core/msg_route.zig"),
    });
    const msg_route_test_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("test/msg_route_test.zig"),
        .imports = &.{
            .{ .name = "msg_route", .module = msg_route_mod },
        },
    });
    const msg_route_tests = b.addTest(.{
        .root_module = msg_route_test_mod,
    });
    test_step.dependOn(&b.addRunArtifact(msg_route_tests).step);

    // Message view lifecycle tests. msg_view.zig depends only on msg_route.zig.
    const msg_view_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("src/core/msg_view.zig"),
    });
    const msg_view_test_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("test/msg_view_test.zig"),
        .imports = &.{
            .{ .name = "msg_view", .module = msg_view_mod },
        },
    });
    const msg_view_tests = b.addTest(.{
        .root_module = msg_view_test_mod,
    });
    test_step.dependOn(&b.addRunArtifact(msg_view_tests).step);

    // Split-view Lua generation. Needs the core module for Core.buildSplitLua.
    const msg_split_lua_test_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("test/msg_split_lua_test.zig"),
        .imports = &.{
            .{ .name = "zonvie_core", .module = core_mod },
            .{ .name = "toml", .module = zig_toml.module("toml") },
        },
    });
    const msg_split_lua_tests = b.addTest(.{
        .root_module = msg_split_lua_test_mod,
    });
    test_step.dependOn(&b.addRunArtifact(msg_split_lua_tests).step);

    // Platform-independent Windows damage compaction regression tests.
    // `render_pipeline_helpers.zig` reaches the core for the row-scroll blit
    // arithmetic, so this module needs the same import win_mod has.
    const windows_render_helpers_test_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("windows/render_pipeline_helpers_test.zig"),
        .imports = &.{
            .{ .name = "zonvie_core", .module = core_mod },
        },
    });
    const windows_render_helpers_tests = b.addTest(.{
        .root_module = windows_render_helpers_test_mod,
    });
    test_step.dependOn(&b.addRunArtifact(windows_render_helpers_tests).step);

    // Pure-logic tests for the Linux frontend. They import only std and
    // zonvie_core, so they run on every host.
    const linux_pure_test_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("linux/tests.zig"),
        .imports = &.{.{ .name = "zonvie_core", .module = core_mod }},
    });
    linux_pure_test_mod.linkLibrary(core_lib);
    const linux_pure_tests = b.addTest(.{
        .name = "zonvie-linux-pure-test",
        .root_module = linux_pure_test_mod,
        .filters = test_filters,
    });
    test_step.dependOn(&b.addRunArtifact(linux_pure_tests).step);

    // Platform-independent coverage for the Windows frontend's lossy,
    // non-blocking logging queue.
    const windows_app_log_test_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("windows/app_log.zig"),
        .imports = &.{
            .{ .name = "zonvie_core", .module = core_mod },
        },
    });
    const windows_app_log_tests = b.addTest(.{
        .root_module = windows_app_log_test_mod,
    });
    test_step.dependOn(&b.addRunArtifact(windows_app_log_tests).step);

    // Cell overflow map tests
    const overflow_test_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("test/cell_overflow_test.zig"),
        .imports = &.{
            .{ .name = "zonvie_core", .module = core_mod },
            .{ .name = "toml", .module = zig_toml.module("toml") },
        },
    });
    const overflow_tests = b.addTest(.{
        .root_module = overflow_test_mod,
    });
    test_step.dependOn(&b.addRunArtifact(overflow_tests).step);

    // Font feature / variable axis parsing tests
    const font_test_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("test/font_feature_test.zig"),
        .imports = &.{
            .{ .name = "zonvie_core", .module = core_mod },
            .{ .name = "toml", .module = zig_toml.module("toml") },
        },
    });
    const font_tests = b.addTest(.{
        .root_module = font_test_mod,
    });
    test_step.dependOn(&b.addRunArtifact(font_tests).step);

    // [font] family candidate-list formatter tests
    const font_family_list_test_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("test/font_family_list_test.zig"),
        .imports = &.{
            .{ .name = "zonvie_core", .module = core_mod },
            .{ .name = "toml", .module = zig_toml.module("toml") },
        },
    });
    const font_family_list_tests = b.addTest(.{
        .root_module = font_family_list_test_mod,
    });
    test_step.dependOn(&b.addRunArtifact(font_family_list_tests).step);

    // OpenType features reach the macOS shaper (HBFTBridge.c + HarfBuzz).
    // Needs a ligature font already on the system; skips without one.
    if (host_os == .macos and target.result.os.tag == .macos and hbft_dep != null) {
        const shaping_test_mod = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .root_source_file = b.path("test/font_shaping_test.zig"),
            .imports = &.{
                .{ .name = "zonvie_core", .module = core_mod },
                .{ .name = "toml", .module = zig_toml.module("toml") },
            },
        });
        shaping_test_mod.addCSourceFile(.{ .file = b.path("macos/Sources/Font/HBFTBridge.c") });
        // The same static FreeType/HarfBuzz the app links.
        shaping_test_mod.linkLibrary(hbft_dep.?.artifact("freetype"));
        shaping_test_mod.linkLibrary(hbft_dep.?.artifact("harfbuzz"));
        shaping_test_mod.linkSystemLibrary("z", .{});
        const shaping_tests = b.addTest(.{
            .root_module = shaping_test_mod,
        });
        test_step.dependOn(&b.addRunArtifact(shaping_tests).step);
    }

    // Ligature vertex tests
    const lig_test_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("test/ligature_vertex_test.zig"),
        .imports = &.{
            .{ .name = "zonvie_core", .module = core_mod },
            .{ .name = "toml", .module = zig_toml.module("toml") },
        },
    });
    const lig_tests = b.addTest(.{
        .root_module = lig_test_mod,
    });
    test_step.dependOn(&b.addRunArtifact(lig_tests).step);

    // E2E harness: drives a REAL headless nvim through the core pipeline
    // (rpc_session → redraw_handler → grid → flush) and asserts on logical
    // grid state. Separate `zig build e2e` step (not part of `zig build
    // test`) because it needs an nvim binary at runtime.
    const e2e_step = b.step("e2e", "Run headless E2E tests against a real nvim");
    const e2e_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .root_source_file = b.path("test/e2e/runner.zig"),
        .imports = &.{
            .{ .name = "zonvie_core", .module = core_mod },
            .{ .name = "toml", .module = zig_toml.module("toml") },
        },
    });
    const e2e_tests = b.addTest(.{
        .root_module = e2e_mod,
        .filters = test_filters,
    });
    const e2e_run = b.addRunArtifact(e2e_tests);
    // Force rerun — results depend on the external nvim binary.
    e2e_run.has_side_effects = true;
    e2e_step.dependOn(&e2e_run.step);

    // GUI test driver (macOS, Windows and Linux hosts): launches the REAL zonvie
    // app against a shared `nvim --listen` server and observes OS windows
    // (CGWindowList / EnumWindows / Hyprland IPC). Real windows appear; `zig build gui-test`
    // on the respective host, locally, or on the Windows CI runner.
    if (host_os == .macos or host_os == .windows or host_os == .linux) {
        const gui_step = b.step("gui-test", "Run GUI tests against the real zonvie app (real windows appear)");
        const gui_mod = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .root_source_file = b.path("test/gui/runner.zig"),
        });
        if (host_os == .macos) {
            gui_mod.linkFramework("CoreGraphics", .{});
            gui_mod.linkFramework("CoreFoundation", .{});
            gui_mod.linkFramework("ImageIO", .{}); // CGImageDestination/Source (PNG)
            gui_mod.linkFramework("ApplicationServices", .{}); // AXUIElement (drag-resize emulation)
        } else if (host_os == .windows) {
            gui_mod.linkSystemLibrary("user32", .{});
            gui_mod.linkSystemLibrary("gdi32", .{}); // DIB capture
        } else if (host_os == .linux) {
            // Synthetic pointer input (test/gui/linux_pointer.zig). Windows
            // are observed through hyprctl and captured with grim.
            gui_mod.linkSystemLibrary("wayland-client", .{});
        }
        const gui_tests = b.addTest(.{
            .root_module = gui_mod,
            .filters = test_filters,
        });
        const gui_run = b.addRunArtifact(gui_tests);
        // Force rerun — results depend on the external app and nvim.
        gui_run.has_side_effects = true;
        gui_step.dependOn(&gui_run.step);
    }

    // Cross-compile check for the Windows GUI test binary (no run). Lets a
    // macOS host verify the Windows driver compiles; the artifact installs
    // to zig-out/bin/zonvie-gui-test.exe and can be run on a Windows box
    // (a Windows host should normally just use `zig build gui-test`).
    const gui_win_step = b.step("gui-test-windows", "Build the Windows GUI test binary (compile only)");
    const gui_win_mod = b.createModule(.{
        .target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu }),
        .optimize = optimize,
        .link_libc = true,
        .root_source_file = b.path("test/gui/runner.zig"),
    });
    gui_win_mod.linkSystemLibrary("user32", .{});
    gui_win_mod.linkSystemLibrary("gdi32", .{});
    const gui_win_tests = b.addTest(.{
        .name = "zonvie-gui-test",
        .root_module = gui_win_mod,
    });
    gui_win_step.dependOn(&b.addInstallArtifact(gui_win_tests, .{}).step);
}
