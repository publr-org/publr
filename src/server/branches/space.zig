//! Room on the drive for one more copy: what making it writes (`copy.bytes_needed`: its
//! database, its structure, its key, a margin) against what the drive holding the project's
//! data has free. A copy that would not fit is never started, so a full drive never leaves
//! one half made or the live site without room to write.
const std = @import("std");
const builtin = @import("builtin");
const copy = @import("copy.zig");

/// A copy that does not fit: what it needs and what is free, in bytes.
pub const Short = struct {
    needed: u64,
    free: u64,

    /// What a person reads, in MB: needed rounded up, free rounded down.
    pub fn values(short: Short, arena: std.mem.Allocator) !Values {
        std.debug.assert(short.needed > short.free);

        const mb: u64 = 1_000_000;

        return .{
            .needed = try std.fmt.allocPrint(arena, "{d}", .{
                std.math.divCeil(u64, short.needed, mb) catch unreachable,
            }),
            .free = try std.fmt.allocPrint(arena, "{d}", .{short.free / mb}),
        };
    }
};

pub const Values = struct {
    needed: []const u8,
    free: []const u8,
};

/// What a copy of one source lacks, as an environment and as a branch: null where it fits.
pub const Shorts = struct {
    environment: ?Short = null,
    branch: ?Short = null,
};

/// What making a copy of `source` lacks on the drive holding `data_dir`; nothing where the
/// drive's free space cannot be read.
pub fn short_of(
    io: std.Io,
    arena: std.mem.Allocator,
    source: copy.Source,
    data_dir: []const u8,
) !Shorts {
    std.debug.assert(data_dir.len > 0);
    std.debug.assert(source.db_path.len > 0);

    const free = free_bytes(arena, data_dir) orelse return .{};
    const needed = try copy.bytes_needed(io, arena, source);

    return .{
        .environment = if (needed.environment > free) .{
            .needed = needed.environment,
            .free = free,
        } else null,
        .branch = if (needed.branch > free) .{
            .needed = needed.branch,
            .free = free,
        } else null,
    };
}

/// The bytes free to this user on the drive holding `path`; null where it cannot be read.
fn free_bytes(arena: std.mem.Allocator, path: []const u8) ?u64 {
    std.debug.assert(path.len > 0);

    const terminated = arena.dupeSentinel(u8, path, 0) catch return null;

    return switch (builtin.os.tag) {
        .linux => free_linux(terminated),
        .macos => if (builtin.cpu.arch == .aarch64) free_macos(terminated) else null,
        else => null,
    };
}

/// `struct statfs` as 64-bit Linux lays it out.
const LinuxStatfs = extern struct {
    type: i64,
    bsize: i64,
    blocks: u64,
    bfree: u64,
    bavail: u64,
    files: u64,
    ffree: u64,
    fsid: [2]i32,
    namelen: i64,
    frsize: i64,
    flags: i64,
    spare: [4]i64,
};

fn free_linux(path: [:0]const u8) ?u64 {
    std.debug.assert(path.len > 0);

    if (@sizeOf(usize) != 8) {
        return null;
    }

    const linux = std.os.linux;
    var found: LinuxStatfs = undefined;
    const result = linux.syscall2(.statfs, @intFromPtr(path.ptr), @intFromPtr(&found));

    if (linux.errno(result) != .SUCCESS or found.bsize <= 0) {
        return null;
    }

    return found.bavail *| @as(u64, @intCast(found.bsize));
}

/// `struct statfs` as 64-bit macOS lays it out.
const MacStatfs = extern struct {
    bsize: u32,
    iosize: i32,
    blocks: u64,
    bfree: u64,
    bavail: u64,
    files: u64,
    ffree: u64,
    fsid: [2]i32,
    owner: u32,
    type: u32,
    flags: u32,
    fssubtype: u32,
    fstypename: [16]u8,
    mntonname: [1024]u8,
    mntfromname: [1024]u8,
    flags_ext: u32,
    reserved: [7]u32,
};

extern "c" fn statfs(path: [*:0]const u8, found: *MacStatfs) c_int;

fn free_macos(path: [:0]const u8) ?u64 {
    std.debug.assert(path.len > 0);

    var found: MacStatfs = undefined;

    if (statfs(path.ptr, &found) != 0 or found.bsize == 0) {
        return null;
    }

    return found.bavail *| @as(u64, found.bsize);
}

test "the drive's free space is read, and a copy larger than it is short" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();
    const io = std.testing.io;
    const root = try scratch.dir.realPathFileAlloc(io, ".", arena);

    if (builtin.os.tag == .linux or (builtin.os.tag == .macos and builtin.cpu.arch == .aarch64)) {
        try std.testing.expect(free_bytes(arena, root).? > 0);
    }

    const short: Short = .{
        .needed = 40_000_001,
        .free = 12_999_999,
    };
    const said = try short.values(arena);

    try std.testing.expectEqualStrings("41", said.needed);
    try std.testing.expectEqualStrings("12", said.free);
}
