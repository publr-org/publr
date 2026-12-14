//! The key a site's forms, preview links and toolbar passes are signed with, in a file of its
//! own beside the database (`<db>.signing`), so a page opened before a restart or an update
//! still saves after it. It opens nothing by itself: a form's token holds only together with
//! the session it was made for. It is never copied: backups, clones and branches leave out
//! what is named after the database, so a link signed on a copy opens nothing on the site. A
//! file that is missing or damaged is made anew, which only asks for open pages to be reloaded.

const std = @import("std");
const auth = @import("../lib/auth.zig");

pub const suffix = ".signing";
pub const Key = [auth.csrf.secret_len]u8;
const hex_len: u32 = auth.csrf.secret_len * 2;

/// The site's key, made when there is none. Null where it cannot be kept (a database in
/// memory, a folder that cannot be written, which is said): the process then draws its own.
pub fn of(io: std.Io, db_path: []const u8) ?Key {
    std.debug.assert(db_path.len > 0);

    if (db_path[0] == ':') {
        return null;
    }

    return kept(io, db_path) catch |err| {
        std.log.warn("{s}{s}: {t}; pages open now will need a reload after a restart", .{
            db_path,
            suffix,
            err,
        });

        return null;
    };
}

fn kept(io: std.Io, db_path: []const u8) !Key {
    std.debug.assert(db_path.len > 0);

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}{s}", .{ db_path, suffix });

    if (try read(io, path)) |key| {
        return key;
    }

    try make(io, path);

    return try read(io, path) orelse error.DamagedKey;
}

/// The key in the file; null when there is no file or it holds no key, which is removed so
/// one can be made.
fn read(io: std.Io, path: []const u8) !?Key {
    std.debug.assert(path.len > suffix.len);

    var text: [hex_len + 1]u8 = undefined;
    const found = std.Io.Dir.cwd().readFile(io, path, &text) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };

    var key: Key = undefined;

    if (found.len == hex_len) {
        if (std.fmt.hexToBytes(&key, found)) |_| {
            return key;
        } else |_| {
            // Dropped error: no key in it, as with any other length; made anew below.
        }
    }

    try std.Io.Dir.cwd().deleteFile(io, path);

    return null;
}

/// Written whole beside and moved into place, so nobody reads half a key. Of two processes
/// making it at once the first one wins, and both then read that one.
fn make(io: std.Io, path: []const u8) !void {
    std.debug.assert(path.len > suffix.len);

    var key: Key = undefined;
    var mark: [8]u8 = undefined;
    var next_buffer: [std.fs.max_path_bytes]u8 = undefined;

    try io.randomSecure(&key);
    try io.randomSecure(&mark);

    const next = try std.fmt.bufPrint(&next_buffer, "{s}.{s}", .{
        path,
        &std.fmt.bytesToHex(mark, .lower),
    });
    const cwd = std.Io.Dir.cwd();

    {
        var file = try cwd.createFile(io, next, .{
            .permissions = .fromMode(0o600),
            .exclusive = true,
        });
        defer file.close(io);

        try file.writeStreamingAll(io, &std.fmt.bytesToHex(key, .lower));
    }

    errdefer discard(io, next);

    cwd.renamePreserve(next, cwd, path, io) catch |err| switch (err) {
        error.PathAlreadyExists => discard(io, next),
        // A filesystem that cannot refuse to replace: the last one wins there.
        error.OperationUnsupported => try cwd.rename(next, cwd, path, io),
        else => return err,
    };
}

fn discard(io: std.Io, path: []const u8) void {
    std.debug.assert(path.len > 0);

    // Dropped error: said; a file nobody reads stays.
    std.Io.Dir.cwd().deleteFile(io, path) catch |err| {
        std.log.warn("{s} left behind: {t}", .{ path, err });
    };
}

test "the key is the same at every start, its owner's alone, and another site has another" {
    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();
    const io = std.testing.io;
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try scratch.dir.realPathFile(io, ".", &buffer);
    var one_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var other_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const one = try std.fmt.bufPrint(&one_buffer, "{s}/one.db", .{buffer[0..root_len]});
    const other = try std.fmt.bufPrint(&other_buffer, "{s}/other.db", .{buffer[0..root_len]});

    const first = of(io, one).?;

    try std.testing.expectEqual(first, of(io, one).?);
    try std.testing.expect(!std.mem.eql(u8, &first, &of(io, other).?));

    const stat = try scratch.dir.statFile(io, "one.db" ++ suffix, .{});

    try std.testing.expectEqual(@as(u32, 0o600), @as(u32, stat.permissions.toMode()) & 0o777);
    try std.testing.expect(of(io, ":memory:") == null);
}

test "a damaged file is made anew, never used" {
    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();
    const io = std.testing.io;
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try scratch.dir.realPathFile(io, ".", &buffer);
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/site.db", .{buffer[0..root_len]});
    const zeros: Key = @splat(0);

    const not_hex: [hex_len]u8 = @splat('z');
    const too_long: [hex_len + 1]u8 = @splat('0');

    for ([_][]const u8{ "", "0000", &not_hex, &too_long }) |text| {
        try scratch.dir.writeFile(io, .{
            .sub_path = "site.db" ++ suffix,
            .data = text,
        });

        const key = of(io, path).?;

        try std.testing.expect(!std.mem.eql(u8, &key, &zeros));
        try std.testing.expectEqual(key, of(io, path).?);
    }
}
