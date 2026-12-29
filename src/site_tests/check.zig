//! `zig build test-site-tests-browser`: the runner on its own test pages, in a real browser.
//! The hard cases must all pass, the tests written to fail must all fail with words that say
//! why, and the walkthrough of a run (`--report`) must show it, walked by the runner itself.
//! The block editor must draw and its menus open: it is drawn in the browser alone, so nothing
//! else in publr's checks sees it.
//! Where there is no browser it says so and passes: nothing here can be checked without one.
//!
//! Usage: publr-site-tests-check <fixtures/site_tests> <editor site> <results folder>

const std = @import("std");
const browser_module = @import("browser.zig");
const run_tests = @import("run.zig").run;

/// What each test written to fail must say: its title, then words of its message.
const must_say = [_][2][]const u8{
    .{ "two match", "2 elements" },
    .{ "stays covered", "covered" },
    .{ "wrong text", "Easy cases" },
    .{ "nothing matches", "nothing on the page matches" },
    .{ "no await", "await" },
    .{ "a value", "3" },
    .{ "not ours", "route" },
    .{ "no such option", "Huge" },
    .{ "its own mistake", "nothing" },
    .{ "is there, and must not be", "visible" },
};

const Told = struct {
    tests: []const struct {
        title: []const u8,
        status: []const u8,
        @"error": ?struct {
            message: []const u8,
        } = null,
    },
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    if (args.len != 4) {
        std.log.err("usage: publr-site-tests-check <fixtures/site_tests> <editor site> " ++
            "<results folder>", .{});
        return 2;
    }

    const fixtures: []const u8 = args[1];
    const editor: []const u8 = args[2];
    const results: []const u8 = args[3];

    _ = browser_module.find(init, false) catch |err| switch (err) {
        error.NoBrowser => {
            std.debug.print("site tests in a browser: skipped, there is no browser here. " ++
                "Install Chrome or Chromium, or name one in PUBLR_BROWSER, to check them.\n", .{});
            return 0;
        },
        else => return err,
    };

    // Nothing opened in the person's browser: the walkthrough is checked, not shown.
    var environment = try init.environ_map.clone(arena);

    try environment.put("PUBLR_NO_BROWSER", "1");

    var quiet = init;

    quiet.environ_map = &environment;

    const cwd = std.Io.Dir.cwd();

    try cwd.deleteTree(init.io, results);
    try cwd.createDirPath(init.io, results);

    var pages: Pages = .{
        .io = init.io,
        .pages = try std.fs.path.join(arena, &.{ fixtures, "pages" }),
        .editor = editor,
        .results = results,
    };
    const url = try pages.start(arena);
    const tests = try std.fs.path.join(arena, &.{ fixtures, "tests" });
    const hard = try hard_cases(quiet, tests, url, results);
    const wrong = try must_fail(quiet, tests, url, results);
    const walked = try walkthrough(quiet, fixtures, url, results);
    const edited = try block_editor(quiet, fixtures, url, results);

    if (!hard.passed or !wrong.passed or !walked.passed or !edited.passed) {
        return 1;
    }

    // A part passes only when its tests ran.
    std.debug.assert(hard.tests > 0 and walked.tests > 0 and edited.tests > 0);

    std.debug.print("site tests in a browser: {d} hard cases passed, {d} failed as they must, " ++
        "the walkthrough walked ({d} checks), the block editor drawn ({d} checks)\n", .{
        hard.tests,
        wrong.tests,
        walked.tests,
        edited.tests,
    });

    return 0;
}

/// How one part of the check went: whether it passed, and how many tests ran in it.
const Part = struct {
    passed: bool,
    tests: u32,
};

/// The hard cases, each step recorded for the walkthrough: every one must pass.
fn hard_cases(
    init: std.process.Init,
    tests: []const u8,
    url: []const u8,
    results: []const u8,
) !Part {
    std.debug.assert(url.len > 0);

    const arena = init.arena.allocator();
    const hard = try told(init, &.{
        try std.fs.path.join(arena, &.{ tests, "hard.spec.ts" }),
        "--url",
        url,
        "--report",
        "--results",
        try std.fs.path.join(arena, &.{ results, "hard" }),
    });

    return .{
        .passed = all_passed(hard, "hard case"),
        .tests = @intCast(hard.answer.tests.len),
    };
}

/// What must fail, with the words that say why; recorded too, for the walkthrough.
fn must_fail(
    init: std.process.Init,
    tests: []const u8,
    url: []const u8,
    results: []const u8,
) !Part {
    std.debug.assert(url.len > 0);

    const arena = init.arena.allocator();
    const wrong = try told(init, &.{
        try std.fs.path.join(arena, &.{ tests, "must_fail.spec.js" }),
        "--url",
        url,
        "--report",
        "--results",
        try std.fs.path.join(arena, &.{ results, "wrong" }),
    });
    var passed = true;

    for (must_say) |pair| {
        const found = for (wrong.answer.tests) |one| {
            if (std.mem.eql(u8, one.title, pair[0])) break one;
        } else {
            std.log.err("the test that must fail \"{s}\" did not run", .{pair[0]});
            passed = false;
            continue;
        };
        const message = if (found.@"error") |said| said.message else "";

        if (!std.mem.eql(u8, found.status, "failed")) {
            std.log.err("\"{s}\" must fail, and it {s}", .{ pair[0], found.status });
            passed = false;
        } else if (std.mem.indexOf(u8, message, pair[1]) == null) {
            std.log.err("\"{s}\" failed without saying \"{s}\": {s}", .{
                pair[0],
                pair[1],
                message,
            });
            passed = false;
        }
    }

    if (wrong.answer.tests.len != must_say.len) {
        std.log.err("{d} tests must fail, {d} ran", .{ must_say.len, wrong.answer.tests.len });
        passed = false;
    }

    return .{
        .passed = passed,
        .tests = @intCast(wrong.answer.tests.len),
    };
}

/// The walkthrough of what failed, walked with the mouse and the keys.
fn walkthrough(
    init: std.process.Init,
    fixtures: []const u8,
    url: []const u8,
    results: []const u8,
) !Part {
    std.debug.assert(url.len > 0);

    const arena = init.arena.allocator();
    const walked = try told(init, &.{
        try std.fs.path.join(arena, &.{ fixtures, "walkthrough" }),
        "--url",
        url,
        "--results",
        try std.fs.path.join(arena, &.{ results, "walked" }),
    });

    return .{
        .passed = all_passed(walked, "walkthrough"),
        .tests = @intCast(walked.answer.tests.len),
    };
}

/// The block editor, as its own harness draws it.
fn block_editor(
    init: std.process.Init,
    fixtures: []const u8,
    url: []const u8,
    results: []const u8,
) !Part {
    std.debug.assert(url.len > 0);

    const arena = init.arena.allocator();
    const edited = try told(init, &.{
        try std.fs.path.join(arena, &.{ fixtures, "editor" }),
        "--url",
        url,
        "--results",
        try std.fs.path.join(arena, &.{ results, "edited" }),
    });

    return .{
        .passed = all_passed(edited, "block editor"),
        .tests = @intCast(edited.answer.tests.len),
    };
}

/// Whether the run ended well with every test in it passed; each one that did not is logged.
fn all_passed(said: Said, what: []const u8) bool {
    std.debug.assert(what.len > 0);

    var passed = said.code == 0 and said.answer.tests.len > 0;

    for (said.answer.tests) |one| {
        if (!std.mem.eql(u8, one.status, "passed")) {
            std.log.err("{s} \"{s}\" {s}: {s}", .{
                what,
                one.title,
                one.status,
                if (one.@"error") |error_said| error_said.message else "",
            });
            passed = false;
        }
    }

    return passed;
}

/// A run of `publr test` with `--json`: its exit code and what it said.
const Said = struct {
    code: u8,
    answer: Told,
};

fn told(init: std.process.Init, args: []const []const u8) !Said {
    std.debug.assert(args.len > 0);

    const arena = init.arena.allocator();
    var out: std.Io.Writer.Allocating = .init(arena);
    var all = try std.ArrayList([]const u8).initCapacity(arena, args.len + 1);

    all.appendSliceAssumeCapacity(args);
    all.appendAssumeCapacity("--json");

    const code = try run_tests(init, &out.writer, all.items, "", null);
    const text = out.written();

    // JSON at the edge: what `publr test --json` prints.
    const answer = std.json.parseFromSliceLeaky(Told, arena, text, .{
        .ignore_unknown_fields = true,
    }) catch |err| {
        std.log.err("publr test {s} said no JSON ({t}): {s}", .{ args[0], err, text });
        return error.NoAnswer;
    };

    return .{
        .code = code,
        .answer = answer,
    };
}

/// The test pages served on this computer alone: `/` from `pages`, `/editor-site/` the block
/// editor, `/results/` the runs' results, `/echo` answers what it is sent, `/slow` answers late.
const Pages = struct {
    io: std.Io,
    pages: []const u8,
    editor: []const u8,
    results: []const u8,

    const slow_ms: u32 = 1200;
    const body_bytes_max: u32 = 16 << 20;

    fn start(pages: *Pages, arena: std.mem.Allocator) ![]const u8 {
        const any = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        const listener = try arena.create(std.Io.net.Server);

        listener.* = try any.listen(pages.io, .{
            .reuse_address = true,
        });

        const port = listener.socket.address.getPort();

        std.debug.assert(port != 0);

        const thread = try std.Thread.spawn(.{}, serve_all, .{ pages, listener });

        thread.detach();

        return std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{port});
    }

    fn serve_all(pages: *Pages, listener: *std.Io.net.Server) void {
        std.debug.assert(pages.pages.len > 0);
        std.debug.assert(pages.results.len > 0);

        while (true) {
            // Dropped error: a visit that did not arrive is tried again by the browser.
            const stream = listener.accept(pages.io) catch continue;
            // Dropped error: a visit with no thread to answer it ends unanswered, and the test
            // that made it says what it missed.
            const thread = std.Thread.spawn(.{}, serve_one, .{ pages, stream }) catch {
                stream.close(pages.io);
                continue;
            };

            thread.detach();
        }
    }

    fn serve_one(pages: *Pages, stream: std.Io.net.Stream) void {
        defer stream.close(pages.io);

        // Dropped error: the browser sees the answer end, and the test says what it missed.
        pages.answer(stream) catch return;
    }

    fn answer(pages: *Pages, stream: std.Io.net.Stream) !void {
        var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var read_buffer: [16384]u8 = undefined;
        var write_buffer: [16384]u8 = undefined;
        var reader = stream.reader(pages.io, &read_buffer);
        var writer = stream.writer(pages.io, &write_buffer);
        const out = &writer.interface;
        const line = try reader.interface.takeDelimiterInclusive('\n');

        std.debug.assert(line.len > 0 and line[line.len - 1] == '\n');

        var words = std.mem.tokenizeScalar(u8, line, ' ');

        _ = words.next();

        const asked = try arena.dupe(u8, std.mem.sliceTo(words.next() orelse return, '?'));
        var length: usize = 0;

        while (true) {
            const head = try reader.interface.takeDelimiterInclusive('\n');

            if (head.len <= 2) {
                break;
            }

            if (std.ascii.startsWithIgnoreCase(head, "content-length:")) {
                length = try std.fmt.parseInt(usize, std.mem.trim(u8, head[15..], " \r\n"), 10);
            }
        }

        if (std.mem.eql(u8, asked, "/echo")) {
            const body = try reader.interface.take(length);

            return send(out, "200 OK", "text/plain", body);
        }

        if (std.mem.eql(u8, asked, "/slow")) {
            try pages.io.sleep(.fromMilliseconds(slow_ms), .awake);

            return send(out, "200 OK", "text/html", "<!doctype html><title>Slow</title>" ++
                "<h1>It came</h1>");
        }

        if (std.mem.indexOf(u8, asked, "..") != null) {
            return send(out, "404 Not Found", "text/plain", "not found");
        }

        const editor = "/editor-site/";
        const results = "/results/";
        const path = if (std.mem.startsWith(u8, asked, results))
            try std.fs.path.join(arena, &.{ pages.results, asked[results.len..] })
        else if (std.mem.startsWith(u8, asked, editor))
            try std.fs.path.join(arena, &.{ pages.editor, asked[editor.len..] })
        else if (std.mem.eql(u8, asked, "/"))
            try std.fs.path.join(arena, &.{ pages.pages, "index.html" })
        else
            try std.fs.path.join(arena, &.{ pages.pages, asked[1..] });
        const body = std.Io.Dir.cwd().readFileAlloc(
            pages.io,
            path,
            arena,
            .limited(body_bytes_max),
        ) catch |err| switch (err) {
            error.OutOfMemory => return err,
            // Dropped error: to the browser, a file that does not read is not there.
            else => return send(out, "404 Not Found", "text/plain", "not found"),
        };

        return send(out, "200 OK", type_of(path), body);
    }

    fn send(out: *std.Io.Writer, status: []const u8, kind: []const u8, body: []const u8) !void {
        std.debug.assert(status.len > 0);
        std.debug.assert(kind.len > 0);

        try out.print("HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\n" ++
            "Connection: close\r\n\r\n", .{ status, kind, body.len });
        try out.writeAll(body);
        try out.flush();
    }

    fn type_of(path: []const u8) []const u8 {
        std.debug.assert(path.len > 0);

        if (std.mem.endsWith(u8, path, ".jpg")) {
            return "image/jpeg";
        }

        if (std.mem.endsWith(u8, path, ".png")) {
            return "image/png";
        }

        if (std.mem.endsWith(u8, path, ".json")) {
            return "application/json";
        }

        if (std.mem.endsWith(u8, path, ".js")) {
            return "text/javascript";
        }

        if (std.mem.endsWith(u8, path, ".css")) {
            return "text/css";
        }

        if (std.mem.endsWith(u8, path, ".wasm")) {
            return "application/wasm";
        }

        return "text/html; charset=utf-8";
    }
};
