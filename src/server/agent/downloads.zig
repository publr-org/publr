//! Files from the web, downloaded in the background by the agent's own process into the
//! media folder (`data/media/<folder>/`), while the turn goes on: the server is not held,
//! and `media sync` takes them all in at once when the agent needs them. A site being moved
//! has its images arriving before the model has planned its first page.
//!
//! A file arrives whole in memory and is put in place in one piece of work beside the site's
//! requests (`lib/hold.zig`): a site held while it moves gets none, and none is said to be
//! there that a copy of it lacks. What the turn asked for is kept in a file, so a turn carried
//! on after a restart, or on the site's new release, goes on with what had not come.

const std = @import("std");
const timed = @import("../../operations/http_timed.zig");
const http_operations = @import("../../operations/http.zig");
const outside = @import("../../model/outside.zig");
const egress = @import("../../model/egress.zig");
const environment = @import("../../lib/environment.zig");
const hold = @import("../../lib/hold.zig");
const files_module = @import("../../lib/files.zig");
const interfaces = @import("../interfaces.zig");

/// Files one turn may download, at most.
pub const files_max: u32 = 400;
/// Downloads at once.
pub const workers_max: u32 = 6;
/// One file's size, at most: what the library keeps.
const bytes_max: u32 = files_module.bytes_max;
/// One file's time, at most: a video takes a while, and nothing waits on it but the turn.
const file_timeout_ms: u32 = 120_000;
const name_len_max: u32 = 80;
const kept_bytes_max: u32 = 4 << 20;

pub const State = enum { waiting, working, done, failed };

const Item = struct {
    url: []const u8,
    /// `<folder>/<name>`, under the media folder.
    path: []const u8,
    state: State = .waiting,
    why: []const u8 = "",
};

pub const Downloads = struct {
    io: std.Io,
    /// The media folder beside the database.
    root: []const u8,
    /// Where a download may go (`rule_of`).
    rule: outside.Rule,
    mutex: std.Io.Mutex = .init,
    items: [files_max]Item = undefined,
    count: u32 = 0,
    workers: u32 = 0,
    /// What a file is put in place through, one at a time (`placing`); null where no site can
    /// be held.
    latch: ?hold.Latch = null,
    placing: std.Io.Mutex = .init,
    /// Where what was asked for is kept, and the turn that asked; empty to keep nothing.
    kept_path: []const u8 = "",
    turn: u32 = 0,

    /// What `kept_path` holds.
    const Kept = struct {
        turn: u32,
        items: []const One,

        const One = struct {
            url: []const u8,
            path: []const u8,
            done: bool = false,
            /// Why it could not be had; empty when it was not given up on.
            why: []const u8 = "",
        };
    };

    /// Goes on with what this same turn asked for before its process ended, if it did: what
    /// had come is there, and the rest is asked for again. Answers how many had not come.
    pub fn go_on(downloads: *Downloads) u32 {
        std.debug.assert(downloads.count == 0);

        const path = downloads.kept_path;

        if (path.len == 0) {
            return 0;
        }

        // Kept for as long as the process runs, as the items are.
        const allocator = std.heap.page_allocator;
        const limit: std.Io.Limit = .limited(kept_bytes_max);
        const cwd = std.Io.Dir.cwd();
        const text = cwd.readFileAlloc(downloads.io, path, allocator, limit) catch |err| {
            if (err != error.FileNotFound) {
                std.log.warn("downloads: {s} not read: {t}", .{ path, err });
            }

            return 0;
        };
        // JSON at the edge: what this turn asked for, as this file keeps it on disk.
        const kept = std.json.parseFromSliceLeaky(Kept, allocator, text, .{
            .ignore_unknown_fields = true,
        }) catch |err| {
            std.log.warn("downloads: {s} does not read: {t}", .{ path, err });
            return 0;
        };

        if (kept.turn != downloads.turn) {
            return 0;
        }

        downloads.mutex.lockUncancelable(downloads.io);
        defer downloads.mutex.unlock(downloads.io);

        var left: u32 = 0;

        for (kept.items[0..@min(kept.items.len, files_max)]) |one| {
            // The file says whether it came: a drive put back may hold less than was said.
            const state: State = if (one.why.len > 0)
                .failed
            else if (one.done and downloads.is_there(one.path)) .done else .waiting;

            downloads.items[downloads.count] = .{
                .url = one.url,
                .path = one.path,
                .state = state,
                .why = one.why,
            };
            downloads.count += 1;
            left += @intFromBool(state == .waiting);
        }

        for (0..@min(left, workers_max)) |_| {
            downloads.start_worker();
        }

        return left;
    }

    fn is_there(downloads: *const Downloads, path: []const u8) bool {
        std.debug.assert(path.len > 0);

        // Dropped error: as below.
        var dir = std.Io.Dir.cwd().openDir(downloads.io, downloads.root, .{}) catch return false;
        defer dir.close(downloads.io);

        // Dropped error: a file that cannot be reached is asked for again.
        dir.access(downloads.io, path, .{}) catch return false;

        return true;
    }

    /// One more worker, up to `workers_max`; called with `mutex` held.
    fn start_worker(downloads: *Downloads) void {
        std.debug.assert(downloads.workers <= workers_max);

        if (downloads.workers == workers_max) {
            return;
        }

        const thread = std.Thread.spawn(.{}, work, .{downloads}) catch |err| {
            return std.log.warn("downloads: no thread: {t}", .{err});
        };

        thread.detach();
        downloads.workers += 1;
    }

    /// What was asked for and what came, written whole; called with `mutex` held. One that
    /// cannot be written is said: the turn goes on, and only a restart would ask for less.
    fn keep(downloads: *Downloads) void {
        std.debug.assert(downloads.count <= files_max);

        if (downloads.kept_path.len == 0) {
            return;
        }

        downloads.write_kept() catch |err| {
            std.log.warn("downloads: {s} not written: {t}", .{ downloads.kept_path, err });
        };
    }

    fn write_kept(downloads: *Downloads) !void {
        std.debug.assert(downloads.kept_path.len > 0);

        var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena_state.deinit();

        const arena = arena_state.allocator();
        const ones = try arena.alloc(Kept.One, downloads.count);

        for (downloads.items[0..downloads.count], ones) |item, *one| {
            one.* = .{
                .url = item.url,
                .path = item.path,
                .done = item.state == .done,
                .why = if (item.state == .failed) item.why else "",
            };
        }

        // JSON at the edge: what this turn asked for, kept on disk for a process after this.
        const text = try std.json.Stringify.valueAlloc(arena, Kept{
            .turn = downloads.turn,
            .items = ones,
        }, .{});
        const next = try std.fmt.allocPrint(arena, "{s}.next", .{downloads.kept_path});
        const cwd = std.Io.Dir.cwd();

        if (std.fs.path.dirname(downloads.kept_path)) |folder| {
            try cwd.createDirPath(downloads.io, folder);
        }

        try cwd.writeFile(downloads.io, .{
            .sub_path = next,
            .data = text,
        });
        try cwd.rename(next, cwd, downloads.kept_path, downloads.io);
    }

    /// `bytes` put at `item`'s path and said to be there, both in one piece of work: whoever
    /// copies the site has the two or neither. While the site is held it waits. Why it could
    /// not, or null.
    fn place(downloads: *Downloads, item: *Item, bytes: []const u8) ?[]const u8 {
        std.debug.assert(item.state == .working);
        std.debug.assert(bytes.len > 0);

        downloads.placing.lockUncancelable(downloads.io);
        defer downloads.placing.unlock(downloads.io);

        if (downloads.latch) |*latch| {
            // Dropped error: why the file did not come, as the model and the log read it.
            latch.enter_waiting(.background) catch return "the site took no files";
        }

        defer if (downloads.latch) |*latch| latch.leave();

        write_into(downloads.io, downloads.root, item.path, bytes) catch |err| {
            // Dropped error: said, and why the file did not come, as the model reads it.
            std.log.warn("downloads: {s}: {t}", .{ item.path, err });
            return "could not be written into the media folder";
        };

        downloads.settle(item, null);

        return null;
    }

    /// Queues `url` into `folder` unless it is queued already, not a public web address,
    /// or the queue is full. Whether it was queued.
    pub fn add(downloads: *Downloads, url: []const u8, folder: []const u8) bool {
        std.debug.assert(folder.len > 0);
        std.debug.assert(downloads.count <= files_max);

        if (!public_url(url)) {
            return false;
        }

        downloads.mutex.lockUncancelable(downloads.io);
        defer downloads.mutex.unlock(downloads.io);

        for (downloads.items[0..downloads.count]) |item| {
            if (std.mem.eql(u8, item.url, url)) {
                return false;
            }
        }

        if (downloads.count == files_max) {
            return false;
        }

        const allocator = std.heap.page_allocator;
        const kept_url = allocator.dupe(u8, url) catch return false;
        const path = path_of(allocator, folder, url, downloads.count) catch return false;

        downloads.items[downloads.count] = .{
            .url = kept_url,
            .path = path,
        };
        downloads.count += 1;
        downloads.keep();
        downloads.start_worker();

        return true;
    }

    /// How the downloads stand, in words for the model: counts and every failure.
    pub fn status(downloads: *Downloads, arena: std.mem.Allocator) ![]const u8 {
        std.debug.assert(downloads.count <= files_max);

        downloads.mutex.lockUncancelable(downloads.io);
        defer downloads.mutex.unlock(downloads.io);

        var counts: [4]u32 = @splat(0);
        var failures: std.ArrayList(u8) = .empty;

        for (downloads.items[0..downloads.count]) |item| {
            counts[@backingInt(item.state)] += 1;

            if (item.state == .failed) {
                try failures.print(arena, "\n- {s}: {s}", .{ item.url, item.why });
            }
        }

        const pending = counts[@backingInt(State.waiting)] + counts[@backingInt(State.working)];

        return std.fmt.allocPrint(arena, "{d} files: {d} downloaded, {d} still on the way, " ++
            "{d} failed (into the media folder; `media sync` takes in what has arrived).{s}", .{
            downloads.count,
            counts[@backingInt(State.done)],
            pending,
            counts[@backingInt(State.failed)],
            failures.items,
        });
    }

    fn take(downloads: *Downloads) ?*Item {
        std.debug.assert(downloads.count <= files_max);

        downloads.mutex.lockUncancelable(downloads.io);
        defer downloads.mutex.unlock(downloads.io);

        for (downloads.items[0..downloads.count]) |*item| {
            if (item.state == .waiting) {
                item.state = .working;
                return item;
            }
        }

        return null;
    }

    fn settle(downloads: *Downloads, item: *Item, why: ?[]const u8) void {
        std.debug.assert(item.state == .working);

        downloads.mutex.lockUncancelable(downloads.io);
        defer downloads.mutex.unlock(downloads.io);

        item.state = if (why == null) .done else .failed;
        item.why = why orelse "";
        downloads.keep();
    }

    /// One worker: takes the next waiting file until none waits, then ends.
    fn work(downloads: *Downloads) void {
        std.debug.assert(downloads.root.len > 0);

        var taken: u32 = 0;

        while (taken < files_max) : (taken += 1) {
            const item = downloads.take() orelse break;

            if (fetch_into(downloads, item)) |why| {
                downloads.settle(item, why);
            }
        }

        downloads.mutex.lockUncancelable(downloads.io);
        downloads.workers -= 1;
        downloads.mutex.unlock(downloads.io);
    }
};

/// Where the agent's own requests may go: public addresses over https, on a laptop too. A
/// page the model was pointed at never leads the server into its own network, whatever its
/// name resolves to and wherever it redirects.
pub fn rule_of(arena: std.mem.Allocator) error{OutOfMemory}!outside.Rule {
    const own = try interfaces.public(arena);

    std.debug.assert(own.len <= outside.own_addresses_max);

    return .{
        .production = true,
        .own_addresses = own,
        .egress = egress.parse(environment.get(egress.variable)),
    };
}

/// `url` answered under `rule`: every address its name resolves to checked, and every
/// redirect again.
pub fn fetch(
    io: std.Io,
    arena: std.mem.Allocator,
    rule: outside.Rule,
    url: []const u8,
    body_max: u32,
    limit_ms: u32,
) timed.Error!timed.Answer {
    std.debug.assert(url.len > 0);
    std.debug.assert(rule.production);

    var trace: timed.Trace = .{
        .arena = arena,
    };

    return timed.fetch_traced(io, arena, .{
        .url = url,
        .body_max = body_max,
        .guard = .{
            .domains = null,
            .rule = rule,
        },
    }, limit_ms, &trace);
}

/// Downloads an item's file and puts it in place; why it could not, or null.
fn fetch_into(downloads: *Downloads, item: *Item) ?[]const u8 {
    std.debug.assert(item.url.len > 0);
    std.debug.assert(item.path.len > 0);

    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();

    const io = downloads.io;
    const url = item.url;
    const arena = arena_state.allocator();
    const result = fetch(io, arena, downloads.rule, url, bytes_max, file_timeout_ms) catch |err| {
        return switch (err) {
            error.TimedOut => "not done within 2 minutes",
            error.TooBig => "larger than " ++ files_module.bytes_max_text,
            error.Refused => "not a public https address",
            else => "did not answer",
        };
    };

    if (result.status != .ok) {
        return "did not answer with a file";
    }

    const bytes = result.body;

    if (bytes.len == 0 or bytes.len > bytes_max) {
        return "empty, or larger than " ++ files_module.bytes_max_text;
    }

    return downloads.place(item, bytes);
}

/// `bytes` at `<root>/<path>`, written whole beside first: whoever reads the folder meanwhile
/// never meets half a file.
fn write_into(io: std.Io, root: []const u8, path: []const u8, bytes: []const u8) !void {
    std.debug.assert(root.len > 0);
    std.debug.assert(path.len > 0);

    var dir = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer dir.close(io);

    if (std.fs.path.dirname(path)) |folder| {
        try dir.createDirPath(io, folder);
    }

    try dir.createDirPath(io, ".incoming");

    var buffer: [32]u8 = undefined;
    const arriving = std.fmt.bufPrint(&buffer, ".incoming/{x}", .{
        std.hash.Wyhash.hash(0, path),
    }) catch unreachable;

    try dir.writeFile(io, .{
        .sub_path = arriving,
        .data = bytes,
    });
    try dir.rename(arriving, dir, path, io);
}

/// An https or http address on a public host.
pub fn public_url(url: []const u8) bool {
    std.debug.assert(url.len <= std.math.maxInt(u32));

    const uri = std.Uri.parse(url) catch return false;
    const web = std.mem.eql(u8, uri.scheme, "https") or std.mem.eql(u8, uri.scheme, "http");
    const host = switch (uri.host orelse return false) {
        .raw, .percent_encoded => |text| text,
    };

    return web and url.len <= 2048 and http_operations.public_host(host);
}

/// `<folder>/<name>`: the address's file name, as a library key takes it (lowercase
/// letters, digits, `.-_`), numbered when it has none, so `media sync` keeps it in place.
fn path_of(
    allocator: std.mem.Allocator,
    folder: []const u8,
    url: []const u8,
    index: u32,
) ![]const u8 {
    std.debug.assert(folder.len > 0);
    std.debug.assert(index < files_max);

    const end = std.mem.indexOfAny(u8, url, "?#") orelse url.len;
    const host_start = (std.mem.indexOf(u8, url[0..end], "://") orelse 0) + 3;
    const path_start = std.mem.indexOfScalarPos(u8, url[0..end], host_start, '/') orelse end;
    // Only the path names the file: `https://a.pl/` has none.
    const base = std.fs.path.basename(url[path_start..end]);
    var name: std.ArrayList(u8) = .empty;
    defer name.deinit(allocator);

    for (base[0..@min(base.len, name_len_max)]) |char| {
        const lower = std.ascii.toLower(char);
        const kept = std.ascii.isAlphanumeric(lower) or lower == '.' or lower == '-' or
            lower == '_';

        try name.append(allocator, if (kept) lower else '-');
    }

    const named = name.items.len > 0 and name.items[0] != '.' and
        std.mem.indexOfScalar(u8, name.items, '.') != null;

    if (!named) {
        return std.fmt.allocPrint(allocator, "{s}/file-{d}", .{ folder, index });
    }

    // Numbered by its place in the queue: two files of one name never meet.
    return std.fmt.allocPrint(allocator, "{s}/{d}-{s}", .{ folder, index, name.items });
}

/// A folder name from a site's host: `www.wagmatik.pl` is `wagmatik-pl`.
pub fn folder_of_host(arena: std.mem.Allocator, host: []const u8) ![]const u8 {
    std.debug.assert(host.len > 0);

    const bare = if (std.mem.startsWith(u8, host, "www.")) host[4..] else host;
    const folder = try arena.dupe(u8, bare[0..@min(bare.len, 60)]);

    for (folder) |*char| {
        char.* = if (std.ascii.isAlphanumeric(char.*)) std.ascii.toLower(char.*) else '-';
    }

    return folder;
}

test "files get keys the library keeps in place" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings(
        "wagmatik-pl/3-hero_big.jpg",
        try path_of(arena, "wagmatik-pl", "https://wagmatik.pl/up/Hero_Big.jpg?v=2", 3),
    );
    const unnamed = try path_of(arena, "wagmatik-pl", "https://a.pl/", 4);

    try std.testing.expectEqualStrings("wagmatik-pl/file-4", unnamed);
    try std.testing.expectEqualStrings("wagmatik-pl", try folder_of_host(arena, "www.wagmatik.pl"));
    try std.testing.expect(public_url("https://wagmatik.pl/a.jpg"));
    try std.testing.expect(!public_url("http://127.0.0.1/a.jpg"));
    try std.testing.expect(!public_url("file:///etc/passwd"));
}

test "a file is put in place, and said to be there, only while the site is not held" {
    const testing = std.testing;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var scratch = testing.tmpDir(.{});
    defer scratch.cleanup();
    const folder = try scratch.dir.realPathFileAlloc(io, ".", arena);

    try scratch.dir.createDirPath(io, "media");

    const db_path = try std.fs.path.join(arena, &.{ folder, "publr.db" });
    const downloads = try arena.create(Downloads);
    const there = "wagmatik-pl/0-a.jpg";

    downloads.* = .{
        .io = io,
        .root = try std.fs.path.join(arena, &.{ folder, "media" }),
        .rule = .{},
        .latch = try .open(io, db_path),
        .kept_path = try std.fs.path.join(arena, &.{ folder, "agents", "c1.downloads.json" }),
        .turn = 3,
        .count = 2,
    };
    defer if (downloads.latch) |*latch| latch.close();

    for (downloads.items[0..2], [_][]const u8{ there, "wagmatik-pl/1-b.jpg" }) |*item, path| {
        item.* = .{
            .url = "https://wagmatik.pl/x.jpg",
            .path = path,
            .state = .working,
        };
    }

    var doors: hold.Doors = try .open(io, db_path);

    try testing.expect(try doors.quiet(hold.awake_ms(io)));

    const placing = try std.Thread.spawn(.{}, struct {
        fn run(to: *Downloads) void {
            std.debug.assert(to.place(&to.items[0], "jpeg") == null);
        }
    }.run, .{downloads});

    // Held: its bytes are here, and it is neither in the folder nor said to be.
    try io.sleep(.fromMilliseconds(60), .awake);
    try testing.expect(!downloads.is_there(there));
    try testing.expect(std.mem.indexOf(u8, try downloads.status(arena), "0 downloaded") != null);

    doors.close();
    placing.join();

    try testing.expect(downloads.is_there(there));

    // The process after this one: the one that came is there, the other is asked for again.
    const after = try arena.create(Downloads);

    after.* = .{
        .io = io,
        .root = downloads.root,
        .rule = .{},
        .kept_path = downloads.kept_path,
        .turn = 3,
        // As if all were busy: this only looks at what it would ask for.
        .workers = workers_max,
    };
    try testing.expectEqual(@as(u32, 1), after.go_on());
    try testing.expectEqual(State.done, after.items[0].state);
    try testing.expectEqual(State.waiting, after.items[1].state);
    try testing.expectEqualStrings("wagmatik-pl/1-b.jpg", after.items[1].path);

    // A file said to be there and gone is asked for again; another turn starts with none.
    var media = try scratch.dir.openDir(io, "media", .{});
    defer media.close(io);

    try media.deleteFile(io, there);
    after.count = 0;
    try testing.expectEqual(@as(u32, 2), after.go_on());
    after.count = 0;
    after.turn = 4;
    try testing.expectEqual(@as(u32, 0), after.go_on());
}
