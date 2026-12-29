//! Which copy a command runs in. `publr --env <name> <command>` (or `--branch <name>`, the
//! same) runs it inside that branch or environment, as it would in its folder. A name that is
//! no copy here is left as it is, for another plugin to take (a name of its own for a copy)
//! or for the command to refuse.
const std = @import("std");
const Command = @import("../../publr/extend/process.zig").Command;
const place = @import("place.zig");
const process = @import("process.zig");

pub fn before_command(command: *Command) anyerror!void {
    std.debug.assert(command.db_path.len > 0);

    // `publr --db <path> …` (how Cloud starts a project): the database it names is the
    // project's, and what follows it is the command.
    const given = given_db(command.args);
    var located = command.*;

    if (given) |path| {
        located.db_path = try command.arena.dupeSentinel(u8, path, 0);
    }

    var args = try env_first(command.arena, if (given != null) command.args[2..] else command.args);
    const named = args.len >= 2 and std.mem.eql(u8, args[0], "--env");
    const inside = named and try enter(&located, args[1]);

    if (inside) {
        args = args[2..];
    }

    if (args.len >= 1 and std.mem.eql(u8, args[0], "serve")) {
        process.note_serve(args);
    }

    // Moved into a copy's folder, the database is the copy's own there (`data/publr.db`), not
    // the project's path given; else that path stays in front, for the command to read.
    if (given) |path| {
        if (!inside) {
            args = try prepend(command.arena, &.{ "--db", path }, args);
        }
    }

    std.debug.assert(args.len <= command.args.len);

    command.args = args;
}

fn prepend(
    arena: std.mem.Allocator,
    front: []const []const u8,
    rest: []const []const u8,
) ![]const []const u8 {
    const joined = try arena.alloc([]const u8, front.len + rest.len);

    @memcpy(joined[0..front.len], front);
    @memcpy(joined[front.len..], rest);

    return joined;
}

/// The leading flags that take a value after them (`--as <who>`), so a value is never
/// read as a flag.
const valued_flags = [_][]const u8{
    "--as",
    "--api",
    "--device",
    "--session",
    "--env",
    "--branch",
};

/// `args` with a `--env <name>` among the leading flags put first (`--as-admin --env x
/// branch list` as `--env x --as-admin branch list`); the rest in their order. A leading
/// `--branch <name>` is the same flag and is put first as `--env`; after the command it is
/// the command's own (`merge request --branch x`).
fn env_first(arena: std.mem.Allocator, args: []const []const u8) ![]const []const u8 {
    std.debug.assert(args.len < 1 << 16);

    var index: usize = 0;

    while (index + 1 < args.len and std.mem.startsWith(u8, args[index], "--")) {
        const env = std.mem.eql(u8, args[index], "--env");

        if (env or std.mem.eql(u8, args[index], "--branch")) {
            if (index == 0 and env) {
                return args;
            }

            const moved = try arena.alloc([]const u8, args.len);

            moved[0] = "--env";
            moved[1] = args[index + 1];
            @memcpy(moved[2 .. index + 2], args[0..index]);
            @memcpy(moved[index + 2 ..], args[index + 2 ..]);

            return moved;
        }

        index += if (valued(args[index])) 2 else 1;
    }

    return args;
}

fn valued(flag: []const u8) bool {
    std.debug.assert(flag.len > 0);

    for (valued_flags) |one| {
        if (std.mem.eql(u8, one, flag)) {
            return true;
        }
    }

    return false;
}

/// The path of a leading `--db <path>`; null without one.
fn given_db(args: []const []const u8) ?[]const u8 {
    if (args.len < 2 or !std.mem.eql(u8, args[0], "--db")) {
        return null;
    }

    return if (args[1].len > 0) args[1] else null;
}

/// The process moved into the folder of the copy `name`; false, nothing moved, when there is
/// no such copy here.
fn enter(command: *const Command, name: []const u8) !bool {
    std.debug.assert(command.db_path.len > 0);

    const data_dir = std.fs.path.dirname(command.db_path) orelse ".";
    const folder = try place.find(command.io, command.arena, data_dir, name) orelse return false;

    std.debug.assert(folder.len > 0);

    try change_dir(command.io, folder);

    return true;
}

fn change_dir(io: std.Io, folder: []const u8) !void {
    std.debug.assert(folder.len > 0);

    var dir = try std.Io.Dir.cwd().openDir(io, folder, .{});
    defer dir.close(io);

    try std.process.setCurrentDir(io, dir);
}

test "a leading --db names the project, and serve is still seen behind it" {
    try std.testing.expectEqualStrings("publr.db", given_db(&.{ "--db", "publr.db", "serve" }).?);
    try std.testing.expect(given_db(&.{ "serve", "--db", "x" }) == null);
    try std.testing.expect(given_db(&.{"--db"}) == null);
}

test "a --env among the leading flags is put first, a value never taken for it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const moved = try env_first(arena, &.{ "--as-admin", "--env", "b", "branch", "list" });

    try std.testing.expectEqual(@as(usize, 5), moved.len);
    try std.testing.expectEqualStrings("--env", moved[0]);
    try std.testing.expectEqualStrings("b", moved[1]);
    try std.testing.expectEqualStrings("--as-admin", moved[2]);
    try std.testing.expectEqualStrings("list", moved[4]);

    const valued_one = try env_first(arena, &.{ "--as", "a@b.c", "--env", "b", "x" });

    try std.testing.expectEqualStrings("--env", valued_one[0]);
    try std.testing.expectEqualStrings("a@b.c", valued_one[3]);

    const behind = [_][]const u8{ "merge", "status", "--env", "b" };

    try std.testing.expectEqual(@as(usize, 4), (try env_first(arena, &behind)).len);
    try std.testing.expectEqualStrings("merge", (try env_first(arena, &behind))[0]);
}

test "a leading --branch is --env, put first; behind the command it is the command's" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const first = try env_first(arena, &.{ "--branch", "b", "record", "list" });

    try std.testing.expectEqualStrings("--env", first[0]);
    try std.testing.expectEqualStrings("b", first[1]);
    try std.testing.expectEqualStrings("record", first[2]);

    const moved = try env_first(arena, &.{ "--device", "d1", "--branch", "b", "seed" });

    try std.testing.expectEqualStrings("--env", moved[0]);
    try std.testing.expectEqualStrings("b", moved[1]);
    try std.testing.expectEqualStrings("--device", moved[2]);
    try std.testing.expectEqualStrings("d1", moved[3]);
    try std.testing.expectEqualStrings("seed", moved[4]);

    const behind = [_][]const u8{ "merge", "request", "--branch", "b" };

    try std.testing.expectEqualStrings("merge", (try env_first(arena, &behind))[0]);
    try std.testing.expectEqualStrings("--branch", (try env_first(arena, &behind))[2]);
}
