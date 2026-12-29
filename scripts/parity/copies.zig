//! What the `branch` and `merge` examples name: a copy of the site called `add-courses`,
//! made and worked in by the binary itself, as a person does it, then its server stopped.
//! The states a merge writes between are kept by hash, so no printed one is ever there: the
//! real states are kept under the printed hashes (`Renamed`, done by the caller, who opens
//! the database).
const std = @import("std");
const core = @import("p");

const records = core.operations.record;

const output_bytes_max: u32 = 1 << 20;
const argv_max: u32 = 24;
const serve_attempts_max: u32 = 300;
const serve_wait_ms: u32 = 100;
const compared_batches_max: u32 = 20;
const branch = "add-courses";
const branch_folder = "data/branches/" ++ branch;
const example_unit = "record:" ++ records.example_id;
const page_file = "apps/www/content/index.publr";

/// A state's hash as it was made, and the printed one it is kept under instead.
pub const Renamed = struct {
    made: []const u8,
    printed: []const u8,
};

/// The binary, run in one operation's site.
pub const Site = struct {
    init: std.process.Init,
    binary: []const u8,
    dir: []const u8,

    /// A command as Ada, the site's administrator.
    fn run(site: Site, folder: []const u8, args: []const []const u8) ![]const u8 {
        std.debug.assert(args.len > 0);

        const as_ada = [_][]const u8{ "--as", "ada@example.com" };
        const arena = site.init.arena.allocator();

        return site.run_plain(folder, try std.mem.concat(arena, []const u8, &.{ &as_ada, args }));
    }

    fn run_plain(site: Site, folder: []const u8, args: []const []const u8) ![]const u8 {
        std.debug.assert(args.len > 0 and args.len < argv_max);

        const arena = site.init.arena.allocator();
        var argv: [argv_max][]const u8 = undefined;

        argv[0] = site.binary;
        @memcpy(argv[1..][0..args.len], args);

        const result = try std.process.run(arena, site.init.io, .{
            .argv = argv[0 .. 1 + args.len],
            .cwd = .{
                .path = try std.fs.path.join(arena, &.{ site.dir, folder }),
            },
            .stdout_limit = .limited(output_bytes_max),
            .stderr_limit = .limited(output_bytes_max),
        });

        if (result.term != .exited or result.term.exited != 0) {
            std.debug.print("parity: making the example's site: publr {s}: failed\n{s}\n", .{
                try std.mem.join(arena, " ", args),
                result.stderr,
            });

            return error.WorldFailed;
        }

        return result.stdout;
    }

    fn write(site: Site, path: []const u8, data: []const u8) !void {
        std.debug.assert(path.len > 0);
        std.debug.assert(data.len > 0);

        const arena = site.init.arena.allocator();

        try std.Io.Dir.cwd().writeFile(site.init.io, .{
            .sub_path = try std.fs.path.join(arena, &.{ site.dir, path }),
            .data = data,
        });
    }
};

/// Makes what the example of `name` needs; answers the states to keep under printed hashes.
pub fn prepare(site: Site, name: []const u8) ![]const Renamed {
    std.debug.assert(std.fs.path.isAbsolute(site.dir));
    std.debug.assert(name.len > 0);

    if (one_of(name, &.{ "merge.write", "merge.resolve_unit", "merge.compare" })) {
        return states(site, name);
    }

    if (std.mem.eql(u8, name, "merge.affected")) {
        try site.write(page_file, "---\nconst posts = Publr.build.query('*[_type == \"post\"]" ++
            "{title}');\n---\n<ul>{posts.map((post) => <li>{post.title}</li>)}</ul>\n");
        _ = try site.run_plain("", &.{"build"});

        return &.{};
    }

    // Which pages carry a script is known of the whole pages built.
    if (std.mem.eql(u8, name, "site_script.pages")) {
        try site.write(page_file, "<!doctype html><html lang=\"en\"><head><title>Hi</title>" ++
            "</head><body><h1>Hi</h1></body></html>\n");
        _ = try site.run_plain("", &.{"build"});

        return &.{};
    }

    if (std.mem.eql(u8, name, "merge.pull")) {
        try pulled(site);

        return &.{};
    }

    const own = one_of(name, &.{ "branch.update", "branch.delete", "branch.open" }) or
        one_of(name, &.{ "branch.stop", "branch.switch", "branch.locate" }) or
        one_of(name, &.{ "branch.alias", "branch.unalias" });

    if (!own and !works_in_branch(name)) {
        return &.{};
    }

    _ = try site.run("", &.{ "branch", "create", "--name", "Add courses" });

    if (own) {
        return &.{};
    }

    try edit(site, branch_folder, "Yoga for beginners");

    if (std.mem.eql(u8, name, "merge.accept")) {
        _ = try site.run(branch_folder, &.{
            "record",     "create",
            "--type",     "post",
            "--document", "{\"title\":\"A new course\"}",
        });
    }

    if (std.mem.eql(u8, name, "merge.settle")) {
        try edit(site, "", "Yoga for everyone");
    }

    try compared(site);

    if (std.mem.eql(u8, name, "merge.status")) {
        _ = try site.run(branch_folder, &.{
            "merge", "mark", "--branch", branch, "--status", "approved",
        });
    }

    return &.{};
}

/// Where the printed command is run: a branch's own review is kept in the branch.
pub fn folder_of(name: []const u8) []const u8 {
    std.debug.assert(name.len > 0);

    const inside = one_of(name, &.{ "merge.mark", "merge.status", "merge.reset" });

    return if (inside) branch_folder else "";
}

/// The site served while the example runs, for what only a server holds: `secret.key` decrypted
/// stays in its memory. Null for every other example, which runs without one.
pub fn serve(site: Site, name: []const u8) !?std.process.Child {
    std.debug.assert(name.len > 0);

    if (!std.mem.startsWith(u8, name, "encryption.")) {
        return null;
    }

    const io = site.init.io;
    const arena = site.init.arena.allocator();
    // Written once it answers commands.
    const session = try std.fs.path.join(arena, &.{ site.dir, "data/publr.db.serve" });
    var child = try std.process.spawn(io, .{
        .argv = &.{ site.binary, "serve", "--port", "0" },
        .cwd = .{
            .path = site.dir,
        },
        .stdout = .ignore,
        .stderr = .ignore,
    });
    errdefer child.kill(io);

    for (0..serve_attempts_max) |_| {
        if (std.Io.Dir.cwd().access(io, session, .{})) |_| {
            return child;
        } else |err| switch (err) {
            error.FileNotFound => try std.Io.sleep(io, .fromMilliseconds(serve_wait_ms), .awake),
            else => return err,
        }
    }

    return error.NeverServed;
}

/// Stops the branch's server, which runs on after the command that made it. A site with no
/// branch, or one just deleted, has none to stop, so its answer is not looked at.
pub fn stop(site: Site, name: []const u8) !void {
    std.debug.assert(name.len > 0);
    std.debug.assert(branch.len > 0);

    const made = std.mem.startsWith(u8, name, "branch.") or works_in_branch(name);

    if (!made) {
        return;
    }

    _ = try std.process.run(site.init.arena.allocator(), site.init.io, .{
        .argv = &.{ site.binary, "--as", "ada@example.com", "branch", "stop", "--name", branch },
        .cwd = .{
            .path = site.dir,
        },
    });
}

/// The branch's changes compared, as its review and merging need: queued work does it
/// otherwise, in its own time.
fn compared(site: Site) !void {
    std.debug.assert(site.binary.len > 0);

    for (0..compared_batches_max) |_| {
        const answer = try site.run(branch_folder, &.{ "merge", "diff" });
        const left = try std.json.parseFromSliceLeaky(
            struct {
                waiting: u32,
            },
            site.init.arena.allocator(),
            answer,
            .{},
        );

        if (left.waiting == 0) {
            return;
        }
    }

    return error.WorldFailed;
}

fn works_in_branch(name: []const u8) bool {
    const reads = one_of(name, &.{ "merge.review", "merge.changes", "merge.inspect" });
    const decides = one_of(name, &.{ "merge.accept", "merge.settle", "merge.inspect_unit" });

    return reads or decides or one_of(name, &.{ "merge.mark", "merge.status", "merge.reset" });
}

fn one_of(name: []const u8, names: []const []const u8) bool {
    std.debug.assert(names.len > 0);

    for (names) |one| {
        if (std.mem.eql(u8, one, name)) {
            return true;
        }
    }

    return false;
}

/// The example's post given a new title and published, in the copy in `folder`.
fn edit(site: Site, folder: []const u8, title: []const u8) !void {
    std.debug.assert(title.len > 0);

    const arena = site.init.arena.allocator();
    const document = try std.fmt.allocPrint(arena, "{{\"title\":\"{s}\"}}", .{title});

    _ = try site.run(folder, &.{
        "record", "save", "--id", records.example_id, "--document", document,
    });
    _ = try site.run(folder, &.{ "record", "publish", "--id", records.example_id });
}

/// The base, our and their states of the unit the example names, each kept under the hash
/// it prints.
fn states(site: Site, name: []const u8) ![]const Renamed {
    const writes = std.mem.eql(u8, name, "merge.write");
    const unit: []const u8 = if (writes) "app:www" else example_unit;
    const base = "9f2c4a1b77de0c3e";
    const ours = "4a1b9f2c77de0c3e";
    const theirs = "77de0c3e9f2c4a1b";
    var made: std.ArrayList(Renamed) = .empty;
    const arena = site.init.arena.allocator();

    try made.append(arena, try captured(site, unit, base));

    if (writes) {
        try site.write(page_file, "<h1>Hi there</h1>\n");
        try made.append(arena, try captured(site, unit, ours));
        // The app as the merge finds it.
        try site.write(page_file, "<h1>Hi</h1>\n");
    } else {
        try edit(site, "", "Ours");
        try made.append(arena, try captured(site, unit, ours));
        try edit(site, "", "Theirs");
        try made.append(arena, try captured(site, unit, theirs));
    }

    std.debug.assert(made.items.len > 1);

    return made.items;
}

/// The unit's state now, kept by the copy under its real hash.
fn captured(site: Site, unit: []const u8, printed: []const u8) !Renamed {
    std.debug.assert(unit.len > 0);
    std.debug.assert(printed.len > 0);

    const answer = try site.run("", &.{ "merge", "capture", "--units", unit });
    const Captured = struct {
        captured: []const struct {
            state: []const u8,
        },
    };
    const parsed = try std.json.parseFromSliceLeaky(
        Captured,
        site.init.arena.allocator(),
        answer,
        .{
            .ignore_unknown_fields = true,
        },
    );

    std.debug.assert(parsed.captured.len == 1);

    return .{
        .made = parsed.captured[0].state,
        .printed = printed,
    };
}

/// The site as a copy of another: what it last took (its base), the same with a change made
/// there (pulled), and a different change of its own to the same title.
fn pulled(site: Site) !void {
    const arena = site.init.arena.allocator();
    const cwd = std.Io.Dir.cwd();
    const database = "data/publr.db";
    const from = try std.fs.path.join(arena, &.{ site.dir, database });

    std.debug.assert(std.fs.path.isAbsolute(from));

    for ([_][]const u8{ ".publr/base", ".publr/pulled" }) |folder| {
        const to = try std.fs.path.join(arena, &.{ site.dir, folder, database });

        try cwd.createDirPath(site.init.io, std.fs.path.dirname(to).?);
        try cwd.copyFile(from, cwd, to, site.init.io, .{});
    }

    try edit(site, ".publr/pulled", "Yoga for beginners");
    try edit(site, "", "Yoga for everyone");
    try site.write(".publr/clone.json", "{\"site\":\"https://yoga.example.com\"}\n");
}
