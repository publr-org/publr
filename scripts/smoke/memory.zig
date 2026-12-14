//! What a site with one plugin holds in memory once it serves, and the most it took to get
//! there. Publr takes large buffers for its whole life (SQLite's heap, the plugins' pool, the
//! password scratch) that a small site hardly uses: taken with `alloc`, or cleared when
//! given back, every page of them is written and counts against the machine from the first
//! second, though nothing else in a site changes.
const std = @import("std");
const builtin = @import("builtin");
const smoke = @import("../smoke.zig");

/// The fixture site holds 22 MiB on macOS and 14 on Linux, and 19 more with the smallest of
/// those buffers (the password scratch) written: between the two, with room for a machine of
/// larger pages.
const idle_mib_max: u64 = if (builtin.os.tag == .linux) 24 else 32;
/// The most it ever held, the start included: 24 MiB on macOS, 14 on Linux.
const peak_mib_max: u64 = idle_mib_max;

const Held = struct {
    idle_bytes: u64,
    peak_bytes: u64,
};

pub fn expect_small(
    init: std.process.Init,
    binary: []const u8,
    work_dir: []const u8,
    module: []const u8,
) !void {
    std.debug.assert(binary.len > 0);
    std.debug.assert(std.fs.path.isAbsolute(module));

    const dir = try std.fmt.allocPrint(init.arena.allocator(), "{s}/memory", .{work_dir});
    const setup = [_][]const u8{
        "project",
        "init",
        "--email",
        "memory@example.com",
        "--display_name",
        "Memory",
        "--password",
        "memory smoke pass",
    };
    const add = [_][]const u8{ "--as-admin", "plugin", "add", "--file", module };
    const enable = [_][]const u8{ "--as-admin", "plugin", "enable", "--names", "greeter" };

    try std.Io.Dir.cwd().createDirPath(init.io, dir);
    try smoke.expect_contains(init, binary, dir, &setup, "\"roles\": [");
    try smoke.expect_contains(init, binary, dir, &add, "\"name\": \"greeter\"");
    try smoke.expect_contains(init, binary, dir, &enable, "\"enabled\": true");

    try without_huge_pages();

    var child = try std.process.spawn(init.io, .{
        .argv = &.{ binary, "serve", "--port", "8097" },
        .cwd = .{
            .path = dir,
        },
        .stdout = .ignore,
        .stderr = .pipe,
    });
    defer child.kill(init.io);

    const port = try smoke.read_port(init, child.stderr.?);

    _ = try smoke.http_get(init, port, "/api/health");

    const held = try held_by(init, child.id.?);

    if (held.idle_bytes > idle_mib_max << 20 or held.peak_bytes > peak_mib_max << 20) {
        std.debug.print("smoke: memory: a site with one plugin holds {d} MiB (at most {d}) " ++
            "and took {d} MiB to start (at most {d}). Something writes a buffer it does not " ++
            "use yet: large ones are reserved (`src/server/reserved.zig`)\n", .{
            held.idle_bytes >> 20,
            idle_mib_max,
            held.peak_bytes >> 20,
            peak_mib_max,
        });
        return error.SmokeFailed;
    }
}

/// The processes started from here on get no huge pages (Linux). With them, one byte written
/// to a reserved buffer counts 2 MiB, so the size says how the machine is set, not what Publr
/// wrote.
fn without_huge_pages() !void {
    if (builtin.os.tag != .linux) {
        return;
    }

    const option = @backingInt(std.os.linux.PR.SET_THP_DISABLE);

    std.debug.assert(option == 41);

    const answer = std.os.linux.prctl(option, 1, 0, 0, 0);

    if (std.os.linux.errno(answer) != .SUCCESS) {
        return error.SmokeFailed;
    }
}

/// What the process itself wrote: never the pages of its binary, which the machine can drop.
fn held_by(init: std.process.Init, pid: std.process.Child.Id) !Held {
    return switch (builtin.os.tag) {
        .macos => held_on_macos(pid),
        .linux => held_on_linux(init, pid),
        else => @compileError("smoke runs on macOS and Linux"),
    };
}

/// `struct rusage_info_v4` of `sys/resource.h`.
const Usage = extern struct {
    uuid: [16]u8,
    before_footprint: [7]u64,
    phys_footprint: u64,
    between: [20]u64,
    lifetime_max_phys_footprint: u64,
    after: [6]u64,
};
const usage_version: c_int = 4;

extern "c" fn proc_pid_rusage(pid: c_int, version: c_int, usage: *Usage) c_int;

fn held_on_macos(pid: std.process.Child.Id) !Held {
    comptime std.debug.assert(@sizeOf(Usage) == 16 + 35 * 8);

    var usage: Usage = undefined;

    if (proc_pid_rusage(pid, usage_version, &usage) != 0) {
        return error.SmokeFailed;
    }

    std.debug.assert(usage.phys_footprint > 0);

    return .{
        .idle_bytes = usage.phys_footprint,
        .peak_bytes = @max(usage.lifetime_max_phys_footprint, usage.phys_footprint),
    };
}

fn held_on_linux(init: std.process.Init, pid: std.process.Child.Id) !Held {
    const arena = init.arena.allocator();
    const path = try std.fmt.allocPrint(arena, "/proc/{d}/status", .{pid});
    const status = try proc_text(init, path);
    const peak = try field_bytes(status, "VmHWM:");
    const of_files = try field_bytes(status, "RssFile:");

    std.debug.assert(peak > of_files);

    return .{
        .idle_bytes = try field_bytes(status, "RssAnon:"),
        .peak_bytes = peak - of_files,
    };
}

/// A file of `/proc`, which says its size is 0: read as a stream to its end, since a read that
/// trusts the size answers nothing.
fn proc_text(init: std.process.Init, path: []const u8) ![]const u8 {
    std.debug.assert(std.mem.startsWith(u8, path, "/proc/"));

    const file = try std.Io.Dir.cwd().openFile(init.io, path, .{});
    defer file.close(init.io);

    var buffer: [4096]u8 = undefined;
    var reader = file.readerStreaming(init.io, &buffer);
    const text = try reader.interface.allocRemaining(init.arena.allocator(), .limited(64 << 10));

    if (text.len == 0) {
        return error.SmokeFailed;
    }

    return text;
}

/// A line of `/proc/<pid>/status`: "RssAnon:      1234 kB".
fn field_bytes(status: []const u8, name: []const u8) !u64 {
    std.debug.assert(name.len > 1);
    std.debug.assert(name[name.len - 1] == ':');

    const start = std.mem.indexOf(u8, status, name) orelse return error.SmokeFailed;
    const line = std.mem.sliceTo(status[start + name.len ..], '\n');
    const number = std.mem.trim(u8, line, " \tkB");

    return try std.fmt.parseInt(u64, number, 10) << 10;
}

test "a size is read from a process's status" {
    const status = "Name:\tpublr\nVmHWM:\t   61440 kB\nRssAnon:\t   12288 kB\n";

    try std.testing.expectEqual(@as(u64, 12 << 20), try field_bytes(status, "RssAnon:"));
    try std.testing.expectEqual(@as(u64, 60 << 20), try field_bytes(status, "VmHWM:"));
    try std.testing.expectError(error.SmokeFailed, field_bytes(status, "RssFile:"));
}
