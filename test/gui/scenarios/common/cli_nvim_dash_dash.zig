// cli_nvim_dash_dash — what follows zonvie's `--` is nvim's command line,
// its own `--` included.
//
// `zonvie -- [nvim flags] -- <files>` has two separators: zonvie's ends
// zonvie's options, nvim's ends nvim's. The app must hand the second one on,
// or a file whose name starts with `-` reaches nvim as a flag; and it must
// not read its own options out of anything after the first.
//
// Every frontend: the app spawns its own nvim (Options.embedded), and what
// nvim was handed is read back from v:argv.

const std = @import("std");
const driver = @import("../../driver.zig");
const Gui = driver.Gui;

pub fn run(alloc: std.mem.Allocator) !void {
    // `-R` after nvim's `--` is a file of that name. Without the separator
    // it is nvim's read-only flag, and nvim starts with no file at all.
    {
        var g = try Gui.init(alloc, .{ .embedded = true, .nvim_args = &.{ "--", "-R" } });
        defer g.deinit();
        // The file goes in absolute against the launch cwd, as any file argument.
        if (try g.evalInt("v:argv[-2] ==# '--' && isabsolutepath(v:argv[-1]) && v:argv[-1] =~# '-R$'") != 1) {
            const got = try g.remoteExpr("string(v:argv)");
            defer alloc.free(got);
            std.debug.print("[gui] cli_nvim_dash_dash: nvim's argv is {s}\n", .{got});
            return error.NvimDashDashDropped;
        }
        if (try g.evalInt("argc()") != 1) return error.FileAfterDashDashNotOpened;
        if (try g.evalInt("&readonly") != 0) return error.FileTakenAsNvimFlag;
    }

    // Files named like zonvie's own flags are nvim's files, not zonvie's flags.
    {
        var g = try Gui.init(alloc, .{
            .embedded = true,
            .nvim_args = &.{ "--", "--extcmdline", "--extpopup", "--extmessages", "--exttabline" },
        });
        defer g.deinit();
        if (try g.evalInt("argc()") != 4) return error.FileAfterDashDashNotOpened;
        inline for (.{ "ext_cmdline", "ext_popupmenu", "ext_messages", "ext_tabline" }) |ext| {
            if (try g.evalInt("nvim_list_uis()[0]." ++ ext ++ " ? 1 : 0") != 0) {
                std.debug.print("[gui] cli_nvim_dash_dash: a file after `--` turned on {s}\n", .{ext});
                return error.ZonvieTookNvimFile;
            }
        }
    }
}
