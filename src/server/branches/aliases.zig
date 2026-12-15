//! The site's aliases (`data/aliases.zon` in the site's own folder): other names for its
//! copies. Two are core's own and mean two different things:
//!
//! - `master` names the live copy: the one visitors get, where people sign in, the one a
//!   device never writes (`hooks.zig`). Production unless it names an environment, which only
//!   a plugin offering environments makes (Publr Cloud's staging and production).
//! - `address` names the branch the site's own address shows on this computer while an
//!   agent's session runs in it (`address.zig`): what visitors get and what is live stay as
//!   they are; only the person's browser on this computer is sent to the session. Never on a
//!   site served anywhere else.
//!
//! Any other alias is a stable name for an environment, taken by `--env` and every
//! operation naming a copy.
const std = @import("std");

pub const aliases_path = "data/aliases.zon";
pub const master = "master";
pub const address = "address";
pub const production = "production";
/// What the slim bar's way back to the live site adds while the address shows the branch:
/// the live server answers that browser with the live copy from then on (`address.zig`).
pub const past_query = "?publr_live=1";
pub const past_cookie = "publr_live";
pub const aliases_max: u32 = 64;
const file_bytes_max: u32 = 4096;

/// Another name for a copy.
pub const Alias = struct {
    name: []const u8,
    target: []const u8,
};

pub const Aliases = struct {
    list: []const Alias = &.{.{
        .name = master,
        .target = production,
    }},

    /// The copy an alias names; null when there is no such alias.
    pub fn target_of(aliases: Aliases, name: []const u8) ?[]const u8 {
        std.debug.assert(aliases.list.len <= aliases_max);
        std.debug.assert(name.len > 0);

        for (aliases.list) |alias| {
            if (std.mem.eql(u8, alias.name, name)) {
                return alias.target;
            }
        }

        return null;
    }

    /// The copy `master` names: production when there is no `master`.
    pub fn master_target(aliases: Aliases) []const u8 {
        std.debug.assert(aliases.list.len <= aliases_max);

        return aliases.target_of(master) orelse production;
    }

    /// The aliases naming this copy, `master` first when it is among them.
    pub fn naming(
        aliases: Aliases,
        arena: std.mem.Allocator,
        target: []const u8,
    ) error{OutOfMemory}![]const []const u8 {
        std.debug.assert(target.len > 0);
        std.debug.assert(aliases.list.len <= aliases_max);

        var names: std.ArrayList([]const u8) = .empty;

        for ([_]bool{ true, false }) |masters| {
            for (aliases.list) |alias| {
                const is_master = std.mem.eql(u8, alias.name, master);

                if (is_master == masters and std.mem.eql(u8, alias.target, target)) {
                    try names.append(arena, alias.name);
                }
            }
        }

        return names.items;
    }

    /// The aliases with `name` pointing at `target`, added when it is new.
    pub fn with(
        aliases: Aliases,
        arena: std.mem.Allocator,
        name: []const u8,
        target: []const u8,
    ) !Aliases {
        std.debug.assert(name.len > 0 and target.len > 0);
        std.debug.assert(aliases.list.len <= aliases_max);

        var list: std.ArrayList(Alias) = .empty;
        var found = false;

        for (aliases.list) |alias| {
            const same = std.mem.eql(u8, alias.name, name);

            found = found or same;
            try list.append(arena, if (same) .{
                .name = name,
                .target = target,
            } else alias);
        }

        if (!found) {
            if (list.items.len == aliases_max) {
                return error.TooManyAliases;
            }

            try list.append(arena, .{
                .name = name,
                .target = target,
            });
        }

        return .{
            .list = list.items,
        };
    }

    /// The aliases without `name`.
    pub fn without(
        aliases: Aliases,
        arena: std.mem.Allocator,
        name: []const u8,
    ) error{OutOfMemory}!Aliases {
        std.debug.assert(name.len > 0);
        std.debug.assert(aliases.list.len <= aliases_max);

        var list: std.ArrayList(Alias) = .empty;

        for (aliases.list) |alias| {
            if (!std.mem.eql(u8, alias.name, name)) {
                try list.append(arena, alias);
            }
        }

        return .{
            .list = list.items,
        };
    }
};

/// The site's aliases, in its own folder `root`; only `master`, naming production, when
/// none were written. A file that does not read is an error, never "no aliases".
pub fn read(io: std.Io, arena: std.mem.Allocator, root: []const u8) !Aliases {
    std.debug.assert(root.len > 0);

    const path = try std.fs.path.join(arena, &.{ root, aliases_path });
    const limit: std.Io.Limit = .limited(file_bytes_max);
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, limit) catch |err| {
        return if (err == error.FileNotFound) .{} else err;
    };
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const aliases = try std.zon.parse.fromSlice(Aliases, .{
        .gpa = arena,
        .arena = arena,
        .source = try arena.dupeSentinel(u8, text, 0),
        .diagnostics = &diagnostics,
    });

    if (aliases.list.len > aliases_max) {
        return error.InvalidAliases;
    }

    return aliases;
}

/// The aliases written whole into the site's folder `root`: beside, synced, then renamed in,
/// so a crash leaves the old list or the new one, never an empty file.
pub fn write(io: std.Io, arena: std.mem.Allocator, root: []const u8, aliases: Aliases) !void {
    std.debug.assert(aliases.list.len <= aliases_max);
    std.debug.assert(root.len > 0);

    var text: std.Io.Writer.Allocating = .init(arena);

    try std.zon.stringify.serialize(aliases, .{}, &text.writer);
    try text.writer.writeAll("\n");

    const path = try std.fs.path.join(arena, &.{ root, aliases_path });
    var file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{
        .make_path = true,
        .replace = true,
    });
    defer file.deinit(io);

    try file.file.writeStreamingAll(io, text.written());
    try file.file.sync(io);
    try file.replace(io);
}

test "the aliases read back as written, with master naming production when absent" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();
    const io = std.testing.io;
    const folder = try scratch.dir.realPathFileAlloc(io, ".", arena);

    const defaults = try read(io, arena, folder);
    try std.testing.expectEqualStrings("production", defaults.master_target());
    try std.testing.expect(defaults.target_of(address) == null);

    const shown = try (Aliases{}).with(arena, address, "add-menu");
    const preview = try shown.with(arena, "preview", "staging");
    try write(io, arena, folder, preview);

    const aliases = try read(io, arena, folder);
    try std.testing.expectEqualStrings("production", aliases.master_target());
    try std.testing.expectEqualStrings("add-menu", aliases.target_of(address).?);
    try std.testing.expectEqualStrings("staging", aliases.target_of("preview").?);
    const back = try aliases.without(arena, address);
    try std.testing.expect(back.target_of(address) == null);
    try std.testing.expectEqual(@as(usize, 2), back.list.len);
    try std.testing.expectEqualStrings("master", (try aliases.naming(arena, "production"))[0]);
}

test "a file that does not read is an error, never no aliases" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();
    const io = std.testing.io;
    const folder = try scratch.dir.realPathFileAlloc(io, ".", arena);

    try scratch.dir.createDirPath(io, "data");
    try scratch.dir.writeFile(io, .{
        .sub_path = aliases_path,
        .data = ".{ .list = 7 }",
    });

    try std.testing.expect(std.meta.isError(read(io, arena, folder)));
}
