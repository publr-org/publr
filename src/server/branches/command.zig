//! Which copy a command runs in. `publr --env <name> <command>` runs it inside that branch or
//! environment, as it would in its folder. A name that is no copy here is left as it is, for
//! another plugin to take (a name of its own for a copy) or for the command to refuse.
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

    var args = if (given != null) command.args[2..] else command.args;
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
