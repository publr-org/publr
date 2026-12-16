//! The branch's last `publr test` run, as `publr push` carried it up from the folder's
//! `test-results/last.json`: made on the agent's computer, never run again here. Kept in the
//! branch's folder (`data/tests.zon`) as the review page shows it: the counts, the failing
//! tests by name, and what no test reached, each list bounded; a push makes the branch anew,
//! so a branch pushed without a run has none.
const std = @import("std");

pub const path = "data/tests.zon";
/// A run as `publr test` keeps it: its steps and its pages' addresses make it large.
pub const sent_bytes_max: u32 = 16 << 20;
/// What the review lists of each list; the rest is counted.
pub const failures_max: u32 = 20;
pub const untested_max: u32 = 100;
const message_bytes_max: u32 = 500;
const name_bytes_max: u32 = 200;
const file_bytes_max: u32 = 256 << 10;

pub const Failure = struct {
    title: []const u8,
    /// `tests/shop.spec.ts:12`; empty when the run did not say.
    where: []const u8 = "",
    message: []const u8 = "",
};

pub const Untested = struct {
    /// `operation`, `island` or `role`.
    kind: []const u8,
    name: []const u8,
    /// An operation's file and line in the site; empty for the others.
    where: []const u8 = "",
};

pub const Run = struct {
    /// When it ran, on the agent's computer's clock.
    at_ms: i64 = 0,
    passed: u32 = 0,
    failed: u32 = 0,
    skipped: u32 = 0,
    failures: []const Failure = &.{},
    /// Failing tests past those listed.
    failures_more: u32 = 0,
    /// The run listed what no test reached (a run on a copy does).
    untested_known: bool = false,
    untested: []const Untested = &.{},
    untested_more: u32 = 0,
};

/// `last.json` as `publr test` writes it (`site_tests/run.zig` `keep_last`).
const Last = struct {
    at: i64 = 0,
    tests: []const struct {
        title: []const u8 = "",
        file: ?[]const u8 = null,
        line: ?u32 = null,
        status: []const u8 = "",
        @"error": ?struct {
            message: []const u8 = "",
        } = null,
    } = &.{},
    untested: ?struct {
        operations: []const struct {
            name: []const u8 = "",
            where: []const u8 = "",
        } = &.{},
        islands: []const []const u8 = &.{},
        roles: []const []const u8 = &.{},
    } = null,
};

/// The run in `text` (a `last.json`), bounded as the review shows it.
pub fn summary_of(arena: std.mem.Allocator, text: []const u8) !Run {
    std.debug.assert(text.len <= sent_bytes_max);

    // JSON at the edge: the run as the agent's `publr test` kept it.
    const last = std.json.parseFromSliceLeaky(Last, arena, text, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Invalid,
    };
    var run: Run = .{
        .at_ms = last.at,
    };
    var failures: std.ArrayList(Failure) = .empty;

    for (last.tests) |one| {
        if (std.mem.eql(u8, one.status, "passed")) {
            run.passed += 1;
        } else if (std.mem.eql(u8, one.status, "skipped")) {
            run.skipped += 1;
        } else {
            run.failed += 1;

            if (failures.items.len == failures_max) {
                run.failures_more += 1;
                continue;
            }

            const where = if (one.file) |file|
                if (one.line) |line|
                    try std.fmt.allocPrint(arena, "{s}:{d}", .{ cut(file, name_bytes_max), line })
                else
                    cut(file, name_bytes_max)
            else
                "";

            try failures.append(arena, .{
                .title = cut(one.title, name_bytes_max),
                .where = where,
                .message = if (one.@"error") |said| cut(said.message, message_bytes_max) else "",
            });
        }
    }

    run.failures = failures.items;

    const untested = last.untested orelse return run;
    var left: std.ArrayList(Untested) = .empty;

    run.untested_known = true;

    for (untested.operations) |one| {
        try add(arena, &left, &run.untested_more, "operation", one.name, one.where);
    }

    for (untested.islands) |one| {
        try add(arena, &left, &run.untested_more, "island", one, "");
    }

    for (untested.roles) |one| {
        try add(arena, &left, &run.untested_more, "role", one, "");
    }

    run.untested = left.items;

    std.debug.assert(run.failures.len <= failures_max and run.untested.len <= untested_max);

    return run;
}

fn add(
    arena: std.mem.Allocator,
    left: *std.ArrayList(Untested),
    more: *u32,
    kind: []const u8,
    name: []const u8,
    where: []const u8,
) !void {
    if (left.items.len == untested_max) {
        more.* += 1;
        return;
    }

    try left.append(arena, .{
        .kind = kind,
        .name = cut(name, name_bytes_max),
        .where = cut(where, name_bytes_max),
    });
}

/// `text` no longer than `max` bytes, cut where a character starts.
fn cut(text: []const u8, max: u32) []const u8 {
    std.debug.assert(max > 0);

    if (text.len <= max) {
        return text;
    }

    var end: usize = max;

    while (end > 0 and text[end] & 0xC0 == 0x80) {
        end -= 1;
    }

    std.debug.assert(end <= max);

    return text[0..end];
}

/// The run sent up as `sent` (a `last.json` on disk) kept in the branch's `folder`. Read in an
/// arena of its own: a run may be 16 MiB, a request's arena is far smaller.
pub fn keep(io: std.Io, folder: []const u8, sent: []const u8) !void {
    std.debug.assert(folder.len > 0);
    std.debug.assert(sent.len > 0);

    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = std.Io.Dir.cwd();
    const text = cwd.readFileAlloc(io, sent, arena, .limited(sent_bytes_max)) catch |err| {
        return if (err == error.StreamTooLong) error.TooLarge else err;
    };
    const run = try summary_of(arena, text);
    var written: std.Io.Writer.Allocating = .init(arena);

    try std.zon.stringify.serialize(run, .{}, &written.writer);
    try written.writer.writeAll("\n");

    std.debug.assert(written.written().len <= file_bytes_max);

    var file = try cwd.createFileAtomic(io, try std.fs.path.join(arena, &.{ folder, path }), .{
        .make_path = true,
        .replace = true,
    });
    defer file.deinit(io);

    try file.file.writeStreamingAll(io, written.written());
    try file.file.sync(io);
    try file.replace(io);
}

/// The run kept in the branch's `folder`; null when none came with it.
pub fn read(io: std.Io, arena: std.mem.Allocator, folder: []const u8) !?Run {
    std.debug.assert(folder.len > 0);

    const file = try std.fs.path.join(arena, &.{ folder, path });
    const limit: std.Io.Limit = .limited(file_bytes_max);
    const text = std.Io.Dir.cwd().readFileAlloc(io, file, arena, limit) catch |err| {
        return if (err == error.FileNotFound) null else err;
    };
    var diagnostics: std.zon.parse.Diagnostics = undefined;

    return std.zon.parse.fromSlice(Run, .{
        .gpa = arena,
        .arena = arena,
        .source = try arena.dupeSentinel(u8, text, 0),
        .diagnostics = &diagnostics,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Cut short by a crash: the review says no run came, as before it was kept.
        else => {
            std.log.info("branches: {s} unreadable ({t})", .{ file, err });
            return null;
        },
    };
}

test "a pushed run is kept as the review shows it, its lists bounded" {
    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    const folder = try scratch.dir.realPathFileAlloc(io, ".", arena);
    var sent: std.Io.Writer.Allocating = .init(arena);

    try std.testing.expect(try read(io, arena, folder) == null);

    // Two passing, one skipped, and more failing than are listed, with their steps (which are
    // not kept), and what no test reached.
    try sent.writer.writeAll("{\"site\":\"http://127.0.0.1:1\",\"at\":1765880000000,\"tests\":[" ++
        "{\"title\":\"a guest buys tea\",\"file\":\"tests/shop.spec.ts\",\"line\":3," ++
        "\"status\":\"passed\",\"ms\":10,\"steps\":[{\"words\":\"Opens /\"}]}," ++
        "{\"title\":\"signs in\",\"status\":\"passed\"}," ++
        "{\"title\":\"later\",\"status\":\"skipped\"}");

    for (0..failures_max + 3) |at| {
        try sent.writer.print(",{{\"title\":\"fails {d}\",\"file\":\"tests/a.spec.ts\"," ++
            "\"line\":{d},\"status\":\"failed\",\"error\":{{\"message\":\"Expected ż\"}}}}", .{
            at,
            at + 1,
        });
    }

    try sent.writer.writeAll("],\"files\":{},\"untested\":{\"operations\":[{\"name\":" ++
        "\"newsletter.join\",\"where\":\"apps/www/public/site.js:1\"}],\"islands\":[\"note\"]," ++
        "\"roles\":[\"contributor\"]}}");
    try scratch.dir.writeFile(io, .{
        .sub_path = "last.json",
        .data = sent.written(),
    });
    try keep(io, folder, try std.fs.path.join(arena, &.{ folder, "last.json" }));

    const run = (try read(io, arena, folder)).?;

    try std.testing.expectEqual(@as(i64, 1765880000000), run.at_ms);
    try std.testing.expectEqual(@as(u32, 2), run.passed);
    try std.testing.expectEqual(@as(u32, 1), run.skipped);
    try std.testing.expectEqual(failures_max + 3, run.failed);
    try std.testing.expectEqual(@as(usize, failures_max), run.failures.len);
    try std.testing.expectEqual(@as(u32, 3), run.failures_more);
    try std.testing.expectEqualStrings("fails 0", run.failures[0].title);
    try std.testing.expectEqualStrings("tests/a.spec.ts:1", run.failures[0].where);
    try std.testing.expectEqualStrings("Expected ż", run.failures[0].message);
    try std.testing.expect(run.untested_known);
    try std.testing.expectEqual(@as(usize, 3), run.untested.len);
    try std.testing.expectEqualStrings("operation", run.untested[0].kind);
    try std.testing.expectEqualStrings("apps/www/public/site.js:1", run.untested[0].where);
    try std.testing.expectEqualStrings("role", run.untested[2].kind);

    // A run from before the list of what no test reached, and one that is not a run.
    const older = try summary_of(arena, "{\"at\":1,\"tests\":[]}");

    try std.testing.expect(!older.untested_known);
    try std.testing.expectError(error.Invalid, summary_of(arena, "not json"));
    try std.testing.expectEqualStrings("ab", cut("abż", 3));
}
