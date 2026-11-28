const std = @import("std");

pub const Pair = struct {
    key: Value,
    val: Value,
};

pub const Ext = struct {
    type_code: i8,
    data: []const u8,
};

pub const Value = union(enum) {
    nil,
    bool: bool,
    int: i64,
    float: f64,
    str: []const u8, // Also used for MessagePack BIN payloads (raw bytes).
    arr: []Value,
    map: []Pair,
    ext: Ext,
};

fn readU8(r: anytype) anyerror!u8 {
    return try r.readByte();
}

fn readNoEof(r: anytype, buf: []u8) anyerror!void {
    try r.readNoEof(buf);
}

fn readIntBig(r: anytype, comptime T: type) anyerror!T {
    var tmp: [@sizeOf(T)]u8 = undefined;
    try readNoEof(r, tmp[0..]);
    return std.mem.readInt(T, tmp[0..], .big);
}

pub fn decodeInt(r: anytype, b0: u8) anyerror!i64 {
    // Positive fixint
    if ((b0 & 0x80) == 0) return @as(i64, b0);

    // Negative fixint (0xe0..0xff)
    if ((b0 & 0xE0) == 0xE0) {
        const s: i8 = @bitCast(b0);
        return @as(i64, s);
    }

    return switch (b0) {
        0xcc => @as(i64, try readIntBig(r, u8)),
        0xcd => @as(i64, try readIntBig(r, u16)),
        0xce => @as(i64, try readIntBig(r, u32)),
        0xcf => blk: {
            const uv = try readIntBig(r, u64);
            break :blk if (uv > std.math.maxInt(i64)) error.UnsupportedType else @as(i64, @intCast(uv));
        },
        0xd0 => @as(i64, @as(i8, @bitCast(try readIntBig(r, u8)))),
        0xd1 => @as(i64, try readIntBig(r, i16)),
        0xd2 => @as(i64, try readIntBig(r, i32)),
        0xd3 => try readIntBig(r, i64),
        else => error.Invalid,
    };
}

fn decodeFloat(r: anytype, b0: u8) anyerror!f64 {
    return switch (b0) {
        0xca => @as(f64, @floatCast(@as(f32, @bitCast(try readIntBig(r, u32))))),
        0xcb => @as(f64, @bitCast(try readIntBig(r, u64))),
        else => error.Invalid,
    };
}

fn decodeStrLen(r: anytype, b0: u8) anyerror!usize {
    // fixstr
    if ((b0 & 0xE0) == 0xA0) return @as(usize, b0 & 0x1F);

    return switch (b0) {
        0xd9 => @as(usize, try readIntBig(r, u8)), // str8
        0xda => @as(usize, try readIntBig(r, u16)), // str16
        0xdb => @as(usize, try readIntBig(r, u32)), // str32
        else => error.Invalid,
    };
}

fn decodeBinLen(r: anytype, b0: u8) anyerror!usize {
    return switch (b0) {
        0xc4 => @as(usize, try readIntBig(r, u8)), // bin8
        0xc5 => @as(usize, try readIntBig(r, u16)), // bin16
        0xc6 => @as(usize, try readIntBig(r, u32)), // bin32
        else => error.Invalid,
    };
}

fn decodeArrayLen(r: anytype, b0: u8) anyerror!usize {
    // fixarray
    if ((b0 & 0xF0) == 0x90) return @as(usize, b0 & 0x0F);

    return switch (b0) {
        0xdc => @as(usize, try readIntBig(r, u16)), // array16
        0xdd => @as(usize, try readIntBig(r, u32)), // array32
        else => error.Invalid,
    };
}

fn decodeMapLen(r: anytype, b0: u8) anyerror!usize {
    // fixmap
    if ((b0 & 0xF0) == 0x80) return @as(usize, b0 & 0x0F);

    return switch (b0) {
        0xde => @as(usize, try readIntBig(r, u16)), // map16
        0xdf => @as(usize, try readIntBig(r, u32)), // map32
        else => error.Invalid,
    };
}

fn decodeExtLen(r: anytype, b0: u8) anyerror!usize {
    // fixext
    return switch (b0) {
        0xd4 => 1,
        0xd5 => 2,
        0xd6 => 4,
        0xd7 => 8,
        0xd8 => 16,
        0xc7 => @as(usize, try readIntBig(r, u8)), // ext8
        0xc8 => @as(usize, try readIntBig(r, u16)), // ext16
        0xc9 => @as(usize, try readIntBig(r, u32)), // ext32
        else => error.Invalid,
    };
}

pub const SliceReader = struct {
    data: []const u8,
    i: usize = 0,

    pub fn readByte(self: *SliceReader) anyerror!u8 {
        if (self.i >= self.data.len) return error.EndOfStream;
        const b = self.data[self.i];
        self.i += 1;
        return b;
    }

    fn readNoEof(self: *SliceReader, buf: []u8) anyerror!void {
        if (self.i + buf.len > self.data.len) return error.EndOfStream;
        std.mem.copyForwards(u8, buf, self.data[self.i .. self.i + buf.len]);
        self.i += buf.len;
    }
};

/// Maximum nesting depth accepted by `decode` for arrays/maps. Bounds
/// recursion so a crafted frame with many nested single-element containers
/// (e.g. thousands of `0x91` fixarray-of-1 bytes) cannot exhaust the RPC
/// thread's stack. 512 is far above any real Neovim redraw payload's
/// nesting (typically well under 10 levels: event array -> tuple array ->
/// cells array -> cell array -> map) while staying far below stack-overflow
/// risk on any supported target.
const max_decode_depth: u32 = 512;

pub const DecodeLimits = struct {
    max_alloc_bytes: usize = 128 * 1024 * 1024,
    max_values: usize = 1_048_576,
    max_container_items: usize = 1_048_576,
    // Leave room for MessagePack and RPC container headers inside
    // FrameReader's independent 64 MiB wire-frame cap.
    max_blob_bytes: usize = 63 * 1024 * 1024,
};

const DecodeBudget = struct {
    limits: DecodeLimits,
    alloc_bytes: usize = 0,
    values: usize = 0,

    fn chargeAlloc(self: *DecodeBudget, count: usize, comptime T: type) !void {
        const bytes = std.math.mul(usize, count, @sizeOf(T)) catch return error.MessageTooLarge;
        const total = std.math.add(usize, self.alloc_bytes, bytes) catch return error.MessageTooLarge;
        if (total > self.limits.max_alloc_bytes) return error.MessageTooLarge;
        self.alloc_bytes = total;
    }

    fn chargeValue(self: *DecodeBudget) !void {
        if (self.values >= self.limits.max_values) return error.MessageTooLarge;
        self.values += 1;
    }
};

pub fn decode(alloc: std.mem.Allocator, r: anytype) anyerror!Value {
    return decodeWithLimits(alloc, r, .{});
}

pub fn decodeWithLimits(alloc: std.mem.Allocator, r: anytype, limits: DecodeLimits) anyerror!Value {
    var budget: DecodeBudget = .{ .limits = limits };
    return decodeDepth(alloc, r, 0, &budget);
}

fn decodeDepth(alloc: std.mem.Allocator, r: anytype, depth: u32, budget: *DecodeBudget) anyerror!Value {
    if (depth > max_decode_depth) return error.TooDeeplyNested;
    try budget.chargeValue();

    const b0 = try readU8(r);

    // nil
    if (b0 == 0xc0) return .nil;

    // bool
    if (b0 == 0xc2) return .{ .bool = false };
    if (b0 == 0xc3) return .{ .bool = true };

    // float
    if (b0 == 0xca or b0 == 0xcb) {
        return .{ .float = try decodeFloat(r, b0) };
    }

    // str
    if ((b0 & 0xE0) == 0xA0 or b0 == 0xd9 or b0 == 0xda or b0 == 0xdb) {
        const n = try decodeStrLen(r, b0);
        if (n > budget.limits.max_blob_bytes) return error.MessageTooLarge;
        // A reader over a stable byte view hands out the string in place;
        // the view must outlive the decoded tree (see FrameSliceReader).
        if (comptime @hasDecl(@TypeOf(r.*), "takeSlice")) {
            return .{ .str = try r.takeSlice(n) };
        }
        try budget.chargeAlloc(n, u8);
        const s = try alloc.alloc(u8, n);
        try readNoEof(r, s);
        return .{ .str = s };
    }

    // bin (Neovim uses msgpack v5 BIN types; store as .str bytes)
    if (b0 == 0xc4 or b0 == 0xc5 or b0 == 0xc6) {
        const n = try decodeBinLen(r, b0);
        if (n > budget.limits.max_blob_bytes) return error.MessageTooLarge;
        try budget.chargeAlloc(n, u8);
        const s = try alloc.alloc(u8, n);
        try readNoEof(r, s);
        return .{ .str = s };
    }

    // array
    if ((b0 & 0xF0) == 0x90 or b0 == 0xdc or b0 == 0xdd) {
        const n = try decodeArrayLen(r, b0);
        if (n > budget.limits.max_container_items) return error.MessageTooLarge;
        try budget.chargeAlloc(n, Value);
        const items = try alloc.alloc(Value, n);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            items[i] = try decodeDepth(alloc, r, depth + 1, budget);
        }
        return .{ .arr = items };
    }

    // map
    if ((b0 & 0xF0) == 0x80 or b0 == 0xde or b0 == 0xdf) {
        const n = try decodeMapLen(r, b0);
        if (n > budget.limits.max_container_items) return error.MessageTooLarge;
        try budget.chargeAlloc(n, Pair);
        const pairs = try alloc.alloc(Pair, n);

        var i: usize = 0;
        while (i < n) : (i += 1) {
            const k = try decodeDepth(alloc, r, depth + 1, budget);
            const v = try decodeDepth(alloc, r, depth + 1, budget);
            pairs[i] = .{ .key = k, .val = v };
        }
        return .{ .map = pairs };
    }

    // int
    if ((b0 & 0x80) == 0 or (b0 & 0xE0) == 0xE0 or
        b0 == 0xcc or b0 == 0xcd or b0 == 0xce or b0 == 0xcf or
        b0 == 0xd0 or b0 == 0xd1 or b0 == 0xd2 or b0 == 0xd3)
    {
        // A uint64 above i64 max has no Value.int form. Its bytes are already
        // consumed, so yielding nil keeps the stream framed and leaves the
        // mistyped field to the consumer's own type check.
        if (b0 == 0xcf) {
            const uv = try readIntBig(r, u64);
            return if (uv > std.math.maxInt(i64)) .nil else .{ .int = @intCast(uv) };
        }
        return .{ .int = try decodeInt(r, b0) };
    }

    // ext (Neovim special handle types are msgpack EXT) :contentReference[oaicite:1]{index=1}
    if (b0 == 0xd4 or b0 == 0xd5 or b0 == 0xd6 or b0 == 0xd7 or b0 == 0xd8 or
        b0 == 0xc7 or b0 == 0xc8 or b0 == 0xc9)
    {
        const n = try decodeExtLen(r, b0);
        if (n > budget.limits.max_blob_bytes) return error.MessageTooLarge;
        try budget.chargeAlloc(n, u8);
        const type_code_u8 = try readU8(r);
        const type_code: i8 = @bitCast(type_code_u8);

        const data = try alloc.alloc(u8, n);
        try readNoEof(r, data);

        // Many clients treat EXT as opaque bytes; keep them.
        // Additionally, try to decode the payload as a msgpack integer handle for convenience.
        var sr = SliceReader{ .data = data, .i = 0 };
        if (sr.readByte()) |ib0| {
            // Only accept if it parses as an integer and consumes all bytes.
            if (decodeInt(&sr, ib0)) |hid| {
                if (sr.i == data.len) {
                    alloc.free(data); // Free the temporary buffer when returning as int
                    return .{ .int = hid };
                }
            } else |_| {}
        } else |_| {}

        return .{ .ext = .{ .type_code = type_code, .data = data } };
    }

    return error.UnsupportedType;
}

test "uint64 above i64 max decodes as nil and keeps the stream in sync" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // [2, "x", [0xffffffffffffffff]] followed by [2, "y", []].
    const bytes = [_]u8{
        0x93, 0x02, 0xa1, 'x', 0x91, 0xcf, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
        0x93, 0x02, 0xa1, 'y', 0x90,
    };
    var sr = SliceReader{ .data = &bytes };
    const first = try decode(arena, &sr);
    try std.testing.expect(first.arr[2].arr[0] == .nil);
    const second = try decode(arena, &sr);
    try std.testing.expectEqualStrings("y", second.arr[1].str);
    try std.testing.expectEqual(bytes.len, sr.i);
}

pub fn freeValue(alloc: std.mem.Allocator, v: Value) void {
    switch (v) {
        .str => |s| alloc.free(s),
        .arr => |a| {
            for (a) |it| freeValue(alloc, it);
            alloc.free(a);
        },
        .map => |m| {
            for (m) |p| {
                freeValue(alloc, p.key);
                freeValue(alloc, p.val);
            }
            alloc.free(m);
        },
        .ext => |e| alloc.free(e.data),
        else => {},
    }
}
