//! The last time each test passed, kept beside the results (`<results>/passed/`): its steps and
//! pictures, so a failed step is shown next to what was there when it worked. Only a run with
//! `--report` has pictures to keep.

const std = @import("std");

/// Inside the results folder; a new run leaves it.
const folder = "passed";
/// Inside the report's folder: the pictures of earlier passes its page shows.
const shown = "before";
const tests_max: u32 = 4096;
const test_bytes_max: u32 = 16 << 20;
const steps_deep_max: u32 = 32;

/// What of a test's report this side reads; the rest goes through as the script wrote it.
const Step = struct {
    picture: ?[]const u8 = null,
    steps: []const Step = &.{},
};
const Told = struct {
    title: []const u8,
    file: []const u8 = "",
    status: enum { passed, failed, skipped },
    steps: []const Step = &.{},
};

pub const Past = struct {
    io: std.Io,
    arena: std.mem.Allocator,
    /// The results folder.
    dir: []const u8,
    /// Each test that passed before, by its own name, as `keep` wrote it.
    tests: std.StringArrayHashMapUnmanaged([]const u8) = .empty,

    pub fn load(io: std.Io, arena: std.mem.Allocator, dir: []const u8) !Past {
        std.debug.assert(dir.len > 0);

        var past: Past = .{
            .io = io,
            .arena = arena,
            .dir = dir,
        };
        var root = std.Io.Dir.cwd().openDir(io, try past.path(&.{folder}), .{
            .iterate = true,
        }) catch |err| switch (err) {
            error.FileNotFound => return past,
            else => return err,
        };
        defer root.close(io);
        var each = root.iterate();

        while (try each.next(io)) |entry| {
            const ours = entry.kind == .file and std.mem.endsWith(u8, entry.name, ".json");

            if (!ours or past.tests.count() == tests_max) {
                continue;
            }

            const name = entry.name[0 .. entry.name.len - ".json".len];
            const limit: std.Io.Limit = .limited(test_bytes_max);

            try past.tests.put(
                arena,
                try arena.dupe(u8, name),
                try root.readFileAlloc(io, entry.name, arena, limit),
            );
        }

        return past;
    }

    /// `report` (a test's, as the script wrote it) with the last time it passed beside it,
    /// `before`, its pictures copied under the report's folder `into`; as it is when it never
    /// passed.
    pub fn beside(past: *Past, report: []const u8, into: []const u8) ![]const u8 {
        std.debug.assert(report.len > 2);

        const told = try past.read(report);
        const name = try past.name_of(told);
        const earlier = past.tests.get(name) orelse return report;

        past.copy_pictures(
            (try past.read(earlier)).steps,
            try past.path(&.{ folder, name }),
            try std.fs.path.join(past.arena, &.{ into, shown, name }),
            0,
            // Dropped error: pictures lost since leave the test as one that never passed.
        ) catch |err| {
            std.log.warn("the pictures of the last pass are not read: {t}", .{err});
            return report;
        };

        return past.with(report, "before", earlier);
    }

    /// `report` kept when its test passed, in place of the time before, its pictures from the
    /// report's folder `from`.
    pub fn keep(past: *Past, report: []const u8, from: []const u8) !void {
        std.debug.assert(report.len > 2);

        const told = try past.read(report);

        if (told.status != .passed) {
            return;
        }

        const cwd = std.Io.Dir.cwd();
        const name = try past.name_of(told);
        const pictures = try past.path(&.{ folder, name });
        const file = try std.mem.concat(past.arena, u8, &.{ pictures, ".json" });
        const now = std.Io.Timestamp.now(past.io, .real).toMilliseconds();
        const when = try std.fmt.allocPrint(past.arena, "{d}", .{now});
        const at = try std.fmt.allocPrint(past.arena, "\"{s}/{s}/\"", .{ shown, name });
        const dated = try past.with(report, "when", when);

        try cwd.deleteTree(past.io, pictures);
        try cwd.createDirPath(past.io, pictures);
        try past.copy_pictures(told.steps, from, pictures, 0);
        try cwd.writeFile(past.io, .{
            .sub_path = file,
            .data = try past.with(dated, "folder", at),
        });
    }

    fn copy_pictures(
        past: *Past,
        steps: []const Step,
        from: []const u8,
        into: []const u8,
        depth: u32,
    ) !void {
        std.debug.assert(from.len > 0 and into.len > 0);

        if (depth == steps_deep_max) {
            return;
        }

        const cwd = std.Io.Dir.cwd();

        try cwd.createDirPath(past.io, into);

        for (steps) |step| {
            if (step.picture) |picture| {
                // A name of the runner's own, never a path out of the folder.
                const plain = std.fs.path.basename(picture);

                try cwd.copyFile(
                    try std.fs.path.join(past.arena, &.{ from, plain }),
                    cwd,
                    try std.fs.path.join(past.arena, &.{ into, plain }),
                    past.io,
                    .{},
                );
            }

            try past.copy_pictures(step.steps, from, into, depth + 1);
        }
    }

    fn read(past: *Past, report: []const u8) !Told {
        std.debug.assert(report.len > 0);

        // JSON at the edge: a test's report as the script wrote it.
        return std.json.parseFromSliceLeaky(Told, past.arena, report, .{
            .ignore_unknown_fields = true,
        });
    }

    /// The test's own name among the files: its file and title.
    fn name_of(past: *Past, told: Told) ![]const u8 {
        std.debug.assert(told.title.len > 0);

        var hash: std.hash.Wyhash = .init(0);

        hash.update(told.file);
        hash.update("\n");
        hash.update(told.title);

        return std.fmt.allocPrint(past.arena, "{x:0>16}", .{hash.final()});
    }

    fn path(past: *const Past, parts: []const []const u8) ![]const u8 {
        std.debug.assert(parts.len > 0);

        const inside = try std.fs.path.join(past.arena, parts);

        return std.fs.path.join(past.arena, &.{ past.dir, inside });
    }

    /// `object` (a JSON object with something in it) with `name` added, its value as JSON.
    fn with(past: *Past, object: []const u8, name: []const u8, value: []const u8) ![]const u8 {
        std.debug.assert(object[object.len - 1] == '}');

        return std.fmt.allocPrint(past.arena, "{s},\"{s}\":{s}}}", .{
            object[0 .. object.len - 1],
            name,
            value,
        });
    }
};

test "a test that passed is there the next time, with its pictures, until it passes again" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();
    const dir = try scratch.dir.realPathFileAlloc(io, ".", arena);
    const report = try std.fs.path.join(arena, &.{ dir, "report" });
    const passed =
        \\{"title":"buys","file":"a.spec.ts","status":"passed","steps":[{"picture":"1-1.jpg"}]}
    ;
    const failed =
        \\{"title":"buys","file":"a.spec.ts","status":"failed","steps":[]}
    ;

    try scratch.dir.createDirPath(io, "report");
    try scratch.dir.writeFile(io, .{
        .sub_path = "report/1-1.jpg",
        .data = "picture",
    });

    var first: Past = try .load(io, arena, dir);

    try std.testing.expectEqualStrings(failed, try first.beside(failed, report));
    try first.keep(failed, report);
    try first.keep(passed, report);

    var second: Past = try .load(io, arena, dir);
    const beside = try second.beside(failed, report);

    try std.testing.expectEqual(1, second.tests.count());
    try std.testing.expect(std.mem.indexOf(u8, beside, "\"before\":{\"title\":\"buys\"") != null);

    const name = second.tests.keys()[0];
    const copied = try std.fs.path.join(arena, &.{ report, shown, name, "1-1.jpg" });

    try std.Io.Dir.cwd().access(io, copied, .{});
}
