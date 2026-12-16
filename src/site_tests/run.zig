//! `publr test`: the test files of a site run in a browser, against the site at `--url`. Says
//! what passed, and for what did not: the line, what was waited for, what was there instead,
//! and where the picture of the page is.

const std = @import("std");
const builtin = @import("builtin");
const browser_module = @import("browser.zig");
const Engine = @import("engine.zig").Engine;
const Site = @import("engine.zig").Site;
const report_page = @import("report.zig");
const Past = @import("past.zig").Past;

const usage =
    \\Usage: publr test [<file or folder>...] [--url <site>] [--only <words>] [--report] [--headed]
    \\                  [--json] [--last] [--repeat <times>] [--timeout <ms>]
    \\                  [--slow <ms>] [--results <folder>]
    \\
    \\Runs the files ending in .test.ts, .test.js, .spec.ts or .spec.js, in `tests` when none
    \\are named, against a copy of the site here made for the run and thrown away after: it
    \\reaches no one (no email, webhook or payment leaves it) and keeps none of the site's sign-ins.
    \\On that copy a test asks for `publr` beside `page`: `publr.emails.waitFor({ to })` (what the
    \\site would have sent, kept), `publr.signIn(page, "editor")`, `publr.clock.move({ days: 10 })`
    \\and `publr.jobs.finish()`. Each step waits until the page is done: islands filled, calls
    \\answered.
    \\
    \\  --url <site>        Another site to test
    \\  --only <words>      Only the tests whose name has the words
    \\  --report            Every step with a picture of the page, opened in your browser after
    \\                      the run: <results>/report/index.html
    \\  --headed            In a browser window you can watch, slowed down
    \\  --slow <ms>         How long to wait before each action (500 with --headed)
    \\  --json              What happened as JSON
    \\  --last              What the last run found, run nothing: <results>/last.json
    \\  --repeat <times>    Run them this many times
    \\  --timeout <ms>      How long one test may take (30000)
    \\  --results <folder>  Where pictures go (test-results)
    \\
;

const files_max: u32 = 4096;
const source_bytes_max: u32 = 4 << 20;
const default_timeout_ms: u32 = 30_000;
/// How long a window to watch waits before each action.
const headed_slow_ms: u32 = 500;
/// What the last run found, in the results folder.
const last_file = "last.json";
const last_bytes_max: u32 = 16 << 20;

const Asked = struct {
    url: []const u8 = "",
    only: ?[]const u8 = null,
    repeat: u32 = 1,
    timeout: u32 = default_timeout_ms,
    results: []const u8 = "test-results",
    report: bool = false,
    headed: bool = false,
    json: bool = false,
    /// Only what the last run found, as it was kept.
    last: bool = false,
    help: bool = false,
    slow: ?u32 = null,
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
    /// Only kept, for `--json`: nothing is printed as it goes.
    quiet: bool,
    /// What each test reported, as the script wrote it.
    reports: std.ArrayList([]const u8) = .empty,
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

        try tally.reports.append(tally.arena, try tally.arena.dupe(u8, text));

        switch (result.status) {
            .passed => tally.passed += 1,
            .skipped => tally.skipped += 1,
            .failed => tally.failed += 1,
        }

        if (tally.quiet) {
            return;
        }

        switch (result.status) {
            .passed => try out.print("  ok    {s} ({d:.0} ms)\n", .{ result.title, result.ms }),
            .skipped => try out.print("  skip  {s}\n", .{result.title}),
            .failed => {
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

/// `args` after `test`; `here` the address of the site in this folder, empty when it does not
/// run; `site` the copy it is, for the tests' `publr` helpers, null for an address.
pub fn run(
    init: std.process.Init,
    out: *std.Io.Writer,
    args: []const []const u8,
    here: []const u8,
    site: ?Site,
) !u8 {
    const arena = init.arena.allocator();
    var asked = parse(arena, args) catch |err| switch (err) {
        error.Usage => {
            try out.writeAll(usage);
            try out.flush();
            return 2;
        },
        else => return err,
    };

    if (asked.help) {
        try out.writeAll(usage);
        try out.flush();
        return 0;
    }

    if (asked.last) {
        return last_run(init, out, asked);
    }

    if (asked.url.len == 0) {
        asked.url = here;
    }

    if (asked.url.len == 0) {
        std.log.err("the site here does not run: start it (`publr start`), or name one with " ++
            "--url", .{});
        return 2;
    }

    const files = try files_of(init.io, arena, asked.places);

    std.debug.assert(files.len <= files_max);

    if (files.len == 0) {
        std.log.err("no test files: they end in .test.ts, .test.js, .spec.ts or .spec.js", .{});

        // A site made before it had tests: what is there to test, and the words for its agent.
        if (std.mem.eql(u8, asked.url, here)) {
            if (site) |copy| {
                const now_ms = std.Io.Timestamp.now(init.io, .real).toMilliseconds();
                const untested = try untested_of(arena, copy, &.{}, now_ms);

                try keep_last(init, asked, &.{}, untested);
                try write_untested(arena, out, untested);
                try out.writeAll("\n" ++ no_tests_prompt);
                try out.flush();
            }
        }

        return 2;
    }

    const program = browser_module.find(init, asked.headed) catch |err| switch (err) {
        error.NoBrowser => {
            std.log.err("no browser here{s}. Install Chrome or Chromium, or name one in " ++
                "PUBLR_BROWSER", .{if (asked.headed) " that has a window" else ""});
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
    var browser = browser_module.Browser.start(init, program, profile, asked.headed) catch |err| {
        std.log.err("the browser did not start ({s}): {t}", .{ program, err });
        return 2;
    };
    defer browser.stop();

    var tally: Tally = .{
        .io = init.io,
        .arena = arena,
        .out = out,
        .results_dir = asked.results,
        .quiet = asked.json,
    };
    // The copy's helpers, for a run on the copy made here; none for an address named.
    const copied: ?Site = if (std.mem.eql(u8, asked.url, here)) site else null;
    var engine: Engine = undefined;
    const report_dir = try std.fs.path.join(arena, &.{ asked.results, report_page.folder });

    var past: Past = .{
        .io = init.io,
        .arena = arena,
        .dir = asked.results,
    };

    if (asked.report) {
        try std.Io.Dir.cwd().deleteTree(init.io, report_dir);
        past = try .load(init.io, arena, asked.results);
    }

    try engine.start(init.io, init.gpa, arena, &browser.connection, .{
        .options = try options_of(init, asked, past.tests.values()),
        .results_dir = asked.results,
        .report_dir = report_dir,
        .out = out,
        .context = &tally,
        .report = Tally.take,
        .site = copied,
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

    const started_ms = std.Io.Timestamp.now(init.io, .real).toMilliseconds();

    // Dropped error: said, and the run ends with it.
    engine.run() catch |err| {
        std.log.err("the run ended early ({t}): {s}", .{ err, engine.failure });
        return 1;
    };

    const told = try arena.alloc([]const u8, tally.reports.items.len);

    for (tally.reports.items, told) |report, *one| {
        one.* = try report_page.without_pieces(arena, report);
    }

    const untested = if (copied) |copy|
        try untested_of(arena, copy, tally.reports.items, started_ms)
    else
        "";

    try keep_last(init, asked, told, untested);

    if (asked.json) {
        var said: std.Io.Writer.Allocating = .init(arena);

        try report_page.write_json(&said.writer, asked.url, told, &.{}, null, "", init.io);
        try out.print("{s}\n", .{try with_untested(arena, said.written(), untested)});
    } else {
        try out.print("\n{d} passed, {d} failed, {d} skipped\n", .{
            tally.passed,
            tally.failed,
            tally.skipped,
        });

        if (untested.len > 0) {
            try write_untested(arena, out, untested);
        }
    }

    try out.flush();

    if (asked.report and tally.reports.items.len > 0) {
        const shown = try arena.alloc([]const u8, tally.reports.items.len);

        for (tally.reports.items, shown) |report, *one| {
            one.* = try past.beside(report, report_dir);
        }

        for (tally.reports.items) |report| {
            try past.keep(report, report_dir);
        }

        const page = try report_page.write(init, report_dir, asked.url, shown, files, null, "");

        if (!asked.json) {
            try out.print("\nEvery step, with the page as it was: {s}\n", .{page});
            try out.flush();
        }

        report_page.open(init, page);
    }

    if (tally.passed + tally.failed + tally.skipped == 0) {
        std.log.err("no test ran", .{});
        return 2;
    }

    return if (tally.failed > 0) 1 else 0;
}

/// What this run found, kept for whoever asks later (`--last`): Desktop shows it beside the
/// site's tests.
fn keep_last(
    init: std.process.Init,
    asked: Asked,
    told: []const []const u8,
    untested: []const u8,
) !void {
    const arena = init.arena.allocator();
    var said: std.Io.Writer.Allocating = .init(arena);
    const cwd = std.Io.Dir.cwd();

    try report_page.write_json(&said.writer, asked.url, told, &.{}, null, "", init.io);
    try cwd.createDirPath(init.io, asked.results);
    try cwd.writeFile(init.io, .{
        .sub_path = try std.fs.path.join(arena, &.{ asked.results, last_file }),
        .data = try with_untested(arena, said.written(), untested),
    });
}

/// What the last run found, as `keep_last` kept it; with `--json` as it was, `null` when
/// nothing ran yet.
fn last_run(init: std.process.Init, out: *std.Io.Writer, asked: Asked) !u8 {
    std.debug.assert(asked.last);
    std.debug.assert(asked.results.len > 0);

    const arena = init.arena.allocator();
    const path = try std.fs.path.join(arena, &.{ asked.results, last_file });
    const cwd = std.Io.Dir.cwd();
    const text = cwd.readFileAlloc(init.io, path, arena, .limited(last_bytes_max)) catch |err| {
        if (err != error.FileNotFound) {
            return err;
        }

        try out.writeAll(if (asked.json) "null\n" else "No run yet: `publr test` runs them.\n");
        try out.flush();

        return 0;
    };

    if (asked.json) {
        try out.print("{s}\n", .{text});
        try out.flush();

        return 0;
    }

    const Last = struct {
        at: i64,
        tests: []const struct {
            title: []const u8,
            status: []const u8,
        },
    };
    // JSON at the edge: the run as it was kept.
    const last = try std.json.parseFromSliceLeaky(Last, arena, text, .{
        .ignore_unknown_fields = true,
    });
    var passed: u32 = 0;
    var failed: u32 = 0;

    for (last.tests) |one| {
        if (std.mem.eql(u8, one.status, "passed")) {
            passed += 1;
        } else if (std.mem.eql(u8, one.status, "failed")) {
            failed += 1;
            try out.print("  FAIL  {s}\n", .{one.title});
        }
    }

    const now = std.Io.Timestamp.now(init.io, .real).toMilliseconds();

    try out.print("{d} passed, {d} failed in the last run, {d} minutes ago\n", .{
        passed,
        failed,
        @divFloor(@max(0, now - last.at), 60_000),
    });
    try out.flush();

    return 0;
}

/// `before`: the last time each test passed, as it was kept.
fn options_of(
    init: std.process.Init,
    asked: Asked,
    before: []const []const u8,
) ![]const u8 {
    std.debug.assert(asked.repeat > 0);

    const arena = init.arena.allocator();
    var environment: std.json.ArrayHashMap([]const u8) = .{};
    var each = init.environ_map.iterator();

    while (each.next()) |one| {
        try environment.map.put(arena, one.key_ptr.*, one.value_ptr.*);
    }

    // JSON at the edge: the run's options, as the script reads them.
    const options = try std.json.Stringify.valueAlloc(arena, .{
        .env = environment,
        .mac = builtin.os.tag == .macos,
        .timeout = asked.timeout,
        .repeat = asked.repeat,
        .grep = asked.only,
        .record = asked.report,
        .slow = asked.slow orelse if (asked.headed) headed_slow_ms else 0,
        .use = .{
            .baseURL = asked.url,
        },
    }, .{});

    return std.fmt.allocPrint(arena, "{s},\"before\":[{s}]}}", .{
        options[0 .. options.len - 1],
        try std.mem.join(arena, ",", before),
    });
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

        const Switch = enum { report, headed, json, last, help };

        if (std.meta.stringToEnum(Switch, arg[2..])) |on| {
            switch (on) {
                .report => asked.report = true,
                .headed => asked.headed = true,
                .json => asked.json = true,
                .last => asked.last = true,
                .help => asked.help = true,
            }
            continue;
        }

        at += 1;

        if (at == args.len) {
            return error.Usage;
        }

        const value = args[at];
        const Flag = enum { url, only, repeat, timeout, results, slow };

        switch (std.meta.stringToEnum(Flag, arg[2..]) orelse return error.Usage) {
            .url => asked.url = value,
            .only => asked.only = value,
            .repeat => asked.repeat = try count_of(value),
            .timeout => asked.timeout = try count_of(value),
            .results => asked.results = value,
            .slow => asked.slow = try count_of(value),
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

    const watched = try parse(arena, &.{ "--headed", "--only", "pays", "--report" });

    try std.testing.expect(watched.headed and watched.report and !watched.json);
    try std.testing.expectEqualStrings("pays", watched.only.?);
    try std.testing.expectEqualStrings("tests", watched.places[0]);
    try std.testing.expect(is_test("shop/cart.test.ts"));
    try std.testing.expect(!is_test("shop/helpers.ts"));
}

/// What no test reached, as the copy answers it (`server/test_copy_untested.zig`), from what
/// every test asked of the site and what the copy logged since `since_ms`.
fn untested_of(
    arena: std.mem.Allocator,
    site: Site,
    reports: []const []const u8,
    since_ms: i64,
) ![]const u8 {
    std.debug.assert(since_ms > 0);

    const Reached = struct {
        reached: []const []const u8 = &.{},
    };
    var reached: std.ArrayList([]const u8) = .empty;

    for (reports) |report| {
        // JSON at the edge: a test's report as the script wrote it.
        const one = try std.json.parseFromSliceLeaky(Reached, arena, report, .{
            .ignore_unknown_fields = true,
        });

        try reached.appendSlice(arena, one.reached);
    }

    // JSON at the edge: the question, as the copy reads it.
    const asked = try std.json.Stringify.valueAlloc(arena, .{
        .do = "untested",
        .reached = reached.items,
        .since_ms = since_ms,
    }, .{});

    return site.answer(site.context, arena, asked);
}

/// `object` (a JSON object) with `"untested"` added; as it is when there is none.
fn with_untested(arena: std.mem.Allocator, object: []const u8, untested: []const u8) ![]const u8 {
    std.debug.assert(object.len >= 2 and object[object.len - 1] == '}');

    if (untested.len == 0) {
        return object;
    }

    return std.mem.concat(arena, u8, &.{
        object[0 .. object.len - 1],
        ",\"untested\":",
        untested,
        "}",
    });
}

const Untested = struct {
    operations: []const struct {
        name: []const u8,
        where: []const u8,
    } = &.{},
    islands: []const []const u8 = &.{},
    roles: []const []const u8 = &.{},
};

/// The list, one line for each sort.
fn write_untested(arena: std.mem.Allocator, out: *std.Io.Writer, untested: []const u8) !void {
    // The copy answers with an object, even when nothing is left untested.
    std.debug.assert(untested.len > 0);

    // JSON at the edge: the copy's answer.
    const list = try std.json.parseFromSliceLeaky(Untested, arena, untested, .{
        .ignore_unknown_fields = true,
    });

    if (list.operations.len + list.islands.len + list.roles.len == 0) {
        try out.writeAll("Every operation, island and role was reached by a test.\n");
        return;
    }

    try out.writeAll("\nNot reached by any test:\n");

    if (list.operations.len > 0) {
        try out.writeAll("  operations  ");

        for (list.operations, 0..) |one, at| {
            try out.print("{s}{s} ({s})", .{ if (at > 0) ", " else "", one.name, one.where });
        }

        try out.writeByte('\n');
    }

    if (list.islands.len > 0) {
        try out.print("  islands     {s}\n", .{try std.mem.join(arena, ", ", list.islands)});
    }

    if (list.roles.len > 0) {
        try out.print("  roles       {s}\n", .{try std.mem.join(arena, ", ", list.roles)});
    }
}

/// What a site with no tests gives its agent: the journeys first, in plain words.
const no_tests_prompt =
    \\For the agent that builds this site:
    \\  This Publr site has no tests yet, so an update cannot tell whether it still works.
    \\  List the journeys people make on it from start to end, in plain words, and agree them
    \\  with its owner. Write each as a test in tests/<name>.spec.ts (`publr agents`, "A site's
    \\  tests"), run `publr test` until they pass, and cover what it lists above as reached by
    \\  no test, or say why one needs none.
    \\
;
