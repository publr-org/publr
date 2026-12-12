//! `publr test`: the test files of a site run in a browser, against the site at `--url`. Says
//! what passed, and for what did not: the line, what was waited for, what was there instead,
//! and where the picture of the page is.

const std = @import("std");
const builtin = @import("builtin");
const browser_module = @import("browser.zig");
const Engine = @import("engine.zig").Engine;

const usage =
    \\Usage: publr test [<file or folder>...] --url <site> [--only <words>] [--repeat <times>]
    \\                  [--timeout <ms>] [--results <folder>]
    \\
    \\Runs the files ending in .test.ts, .test.js, .spec.ts or .spec.js, in `tests` when none
    \\are named. --only runs the tests whose name has the words.
    \\
;

const files_max: u32 = 4096;
const source_bytes_max: u32 = 4 << 20;
const default_timeout_ms: u32 = 30_000;

const Asked = struct {
    url: []const u8 = "",
    only: ?[]const u8 = null,
    repeat: u32 = 1,
    timeout: u32 = default_timeout_ms,
    results: []const u8 = "test-results",
    places: []const []const u8 = &.{},
};

const Failure = struct {
    message: []const u8,
    file: ?[]const u8 = null,
    line: ?u32 = null,
};

const Result = struct {
    title: []const u8,
    status: enum { passed, failed, skipped },
    ms: f64,
    @"error": ?Failure = null,
    picture: ?[]const u8 = null,
    at: ?[]const u8 = null,
    errors: []const []const u8 = &.{},
};

const Tally = struct {
    io: std.Io,
    arena: std.mem.Allocator,
    out: *std.Io.Writer,
    results_dir: []const u8,
    passed: u32 = 0,
    failed: u32 = 0,
    skipped: u32 = 0,

    fn take(context: *anyopaque, text: []const u8) anyerror!void {
        std.debug.assert(text.len > 0);

        const tally: *Tally = @ptrCast(@alignCast(context));
        // JSON at the edge: the script's own words to this side.
        const result = try std.json.parseFromSliceLeaky(Result, tally.arena, text, .{
            .ignore_unknown_fields = true,
        });
        const out = tally.out;

        switch (result.status) {
            .passed => {
                tally.passed += 1;
                try out.print("  ok    {s} ({d:.0} ms)\n", .{ result.title, result.ms });
            },
            .skipped => {
                tally.skipped += 1;
                try out.print("  skip  {s}\n", .{result.title});
            },
            .failed => {
                tally.failed += 1;
                try out.print("  FAIL  {s} ({d:.0} ms)\n", .{ result.title, result.ms });
                try tally.explain(result);
            },
        }

        try out.flush();
    }

    fn explain(tally: *Tally, result: Result) !void {
        std.debug.assert(result.status == .failed);

        const out = tally.out;
        const failure = result.@"error" orelse return;

        try out.print("\n    {s}\n", .{failure.message});

        if (failure.file) |file| {
            const line = failure.line orelse 0;

            try out.print("\n    {s}:{d}\n", .{ file, line });
            try tally.lines_around(file, line);
        }

        if (result.at) |url| {
            try out.print("    The page was at {s}\n", .{url});
        }

        for (result.errors) |said| {
            try out.print("    The page's own error: {s}\n", .{said});
        }

        if (result.picture) |picture| {
            try out.print("    Picture: {s}/{s}\n", .{ tally.results_dir, picture });
        }

        try out.writeByte('\n');
    }

    fn lines_around(tally: *Tally, file: []const u8, line: u32) !void {
        std.debug.assert(file.len > 0);

        const cwd = std.Io.Dir.cwd();
        const source = cwd.readFileAlloc(
            tally.io,
            file,
            tally.arena,
            .limited(source_bytes_max),
            // Dropped error: the file was just run; without it the failure stands as said.
        ) catch return;
        var lines = std.mem.splitScalar(u8, source, '\n');
        var at: u32 = 1;

        while (lines.next()) |text| : (at += 1) {
            if (at + 1 < line) {
                continue;
            }

            if (at > line + 1) {
                break;
            }

            const mark: []const u8 = if (at == line) ">" else " ";

            try tally.out.print("    {s} {d} | {s}\n", .{ mark, at, text });
        }
    }
};

/// `args` after `test`.
pub fn run(init: std.process.Init, out: *std.Io.Writer, args: []const []const u8) !u8 {
    const arena = init.arena.allocator();
    const asked = parse(arena, args) catch |err| switch (err) {
        error.Usage => {
            try out.writeAll(usage);
            try out.flush();
            return 2;
        },
        else => return err,
    };
    const files = try files_of(init.io, arena, asked.places);

    std.debug.assert(files.len <= files_max);

    if (files.len == 0) {
        std.log.err("no test files: they end in .test.ts, .test.js, .spec.ts or .spec.js", .{});
        return 2;
    }

    const program = browser_module.find(init) catch |err| switch (err) {
        error.NoBrowser => {
            std.log.err("no browser here. Install Chrome or Chromium, or name one in " ++
                "PUBLR_BROWSER", .{});
            return 2;
        },
        else => return err,
    };
    const temporary = init.environ_map.get("TMPDIR") orelse "/tmp";
    const profile = try std.fmt.allocPrint(arena, "{s}/publr-test-{d}", .{
        std.mem.trimEnd(u8, temporary, "/"),
        std.Io.Timestamp.now(init.io, .real).toNanoseconds(),
    });
    // Dropped error: said, and the run ends with it.
    var browser = browser_module.Browser.start(init, program, profile) catch |err| {
        std.log.err("the browser did not start ({s}): {t}", .{ program, err });
        return 2;
    };
    defer browser.stop();

    var tally: Tally = .{
        .io = init.io,
        .arena = arena,
        .out = out,
        .results_dir = asked.results,
    };
    var engine: Engine = undefined;

    try engine.start(init.io, init.gpa, arena, &browser.connection, .{
        .options = try options_of(init, asked),
        .results_dir = asked.results,
        .out = out,
        .context = &tally,
        .report = Tally.take,
    });
    defer engine.deinit();

    for (files) |file| {
        engine.load(file) catch |err| switch (err) {
            error.TestFile => {
                std.log.err("{s} does not load: {s}", .{ file, engine.failure });
                return 1;
            },
            else => return err,
        };
    }

    // Dropped error: said, and the run ends with it.
    engine.run() catch |err| {
        std.log.err("the run ended early ({t}): {s}", .{ err, engine.failure });
        return 1;
    };

    try out.print("\n{d} passed, {d} failed, {d} skipped\n", .{
        tally.passed,
        tally.failed,
        tally.skipped,
    });
    try out.flush();

    if (tally.passed + tally.failed + tally.skipped == 0) {
        std.log.err("no test ran", .{});
        return 2;
    }

    return if (tally.failed > 0) 1 else 0;
}

fn options_of(init: std.process.Init, asked: Asked) ![]const u8 {
    std.debug.assert(asked.repeat > 0);

    const arena = init.arena.allocator();
    var environment: std.json.ArrayHashMap([]const u8) = .{};
    var each = init.environ_map.iterator();

    while (each.next()) |one| {
        try environment.map.put(arena, one.key_ptr.*, one.value_ptr.*);
    }

    // JSON at the edge: the run's options, as the script reads them.
    return std.json.Stringify.valueAlloc(arena, .{
        .env = environment,
        .mac = builtin.os.tag == .macos,
        .timeout = asked.timeout,
        .repeat = asked.repeat,
        .grep = asked.only,
        .use = .{
            .baseURL = asked.url,
        },
    }, .{});
}

fn parse(arena: std.mem.Allocator, args: []const []const u8) !Asked {
    var asked: Asked = .{};
    var places: std.ArrayList([]const u8) = .empty;
    var at: u32 = 0;

    while (at < args.len) : (at += 1) {
        const arg = args[at];

        if (!std.mem.startsWith(u8, arg, "--")) {
            try places.append(arena, arg);
            continue;
        }

        at += 1;

        if (at == args.len) {
            return error.Usage;
        }

        const value = args[at];
        const Flag = enum { url, only, repeat, timeout, results };

        switch (std.meta.stringToEnum(Flag, arg[2..]) orelse return error.Usage) {
            .url => asked.url = value,
            .only => asked.only = value,
            .repeat => asked.repeat = try count_of(value),
            .timeout => asked.timeout = try count_of(value),
            .results => asked.results = value,
        }
    }

    if (places.items.len == 0) {
        try places.append(arena, "tests");
    }

    asked.places = places.items;
    std.debug.assert(asked.repeat > 0);

    return asked;
}

fn count_of(text: []const u8) error{Usage}!u32 {
    // Dropped error: not a number is wrong use, and the usage is what answers it.
    const count = std.fmt.parseInt(u32, text, 10) catch return error.Usage;

    return if (count == 0) error.Usage else count;
}

/// The test files named or inside the folders named, in order of their paths.
fn files_of(
    io: std.Io,
    arena: std.mem.Allocator,
    places: []const []const u8,
) ![]const []const u8 {
    std.debug.assert(places.len > 0);

    var files: std.ArrayList([]const u8) = .empty;
    const cwd = std.Io.Dir.cwd();

    for (places) |place| {
        var folder = cwd.openDir(io, place, .{
            .iterate = true,
        }) catch |err| switch (err) {
            error.NotDir => {
                try files.append(arena, place);
                continue;
            },
            error.FileNotFound => continue,
            else => return err,
        };
        defer folder.close(io);
        var walker = try folder.walk(arena);
        defer walker.deinit();

        while (try walker.next(io)) |entry| {
            if (entry.kind == .file and is_test(entry.path) and files.items.len < files_max) {
                try files.append(arena, try std.fs.path.join(arena, &.{ place, entry.path }));
            }
        }
    }

    std.mem.sort([]const u8, files.items, {}, struct {
        fn before(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.lessThan(u8, left, right);
        }
    }.before);

    return files.items;
}

fn is_test(path: []const u8) bool {
    std.debug.assert(path.len > 0);

    if (std.mem.indexOf(u8, path, "node_modules") != null) {
        return false;
    }

    for ([_][]const u8{ ".test.ts", ".test.js", ".spec.ts", ".spec.js" }) |ending| {
        if (std.mem.endsWith(u8, path, ending)) {
            return true;
        }
    }

    return false;
}

test "flags are read; a count is a number above none" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const asked = try parse(arena, &.{
        "shop.test.ts",
        "--url",
        "http://a.localhost",
        "--repeat",
        "3",
    });

    try std.testing.expectEqualStrings("http://a.localhost", asked.url);
    try std.testing.expectEqual(3, asked.repeat);
    try std.testing.expectEqualStrings("shop.test.ts", asked.places[0]);
    try std.testing.expectEqualStrings("tests", (try parse(arena, &.{})).places[0]);
    try std.testing.expectError(error.Usage, parse(arena, &.{ "--repeat", "0" }));
    try std.testing.expectError(error.Usage, parse(arena, &.{"--url"}));
    try std.testing.expect(is_test("shop/cart.test.ts"));
    try std.testing.expect(!is_test("shop/helpers.ts"));
}
