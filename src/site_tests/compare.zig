//! `publr site compare`: every page of two running sites side by side, as a visitor sees them:
//! the same site on two releases, or before and after a change. Its own links lead from page to
//! page, so there is nothing to write. A page that stops opening, leads elsewhere or has a new
//! error is broken; one that looks different is said to be, with the place marked.

const std = @import("std");
const builtin = @import("builtin");
const browser_module = @import("browser.zig");
const Engine = @import("engine.zig").Engine;
const report_page = @import("report.zig");

pub const usage =
    \\Usage: publr site compare <address before> <address after> [--pages <n>] [--report]
    \\                          [--json] [--results <folder>]
    \\
    \\Two running sites with the same content, page by page as a visitor sees them: the pages
    \\their links lead to, from the address given, on a wide screen and on a phone. Exits 1 when
    \\a page is broken after; pages that only look different are named and exit 0.
    \\
    \\  --pages <n>         How many pages at most (40); of many alike, three are looked at
    \\  --report            Both pictures of every page with what differs marked, opened in your
    \\                      browser: <results>/pages/index.html
    \\  --json              What was found as JSON
    \\  --results <folder>  Where pictures go (test-results)
    \\
;

pub const pages_default: u32 = 40;
/// Inside the results folder, beside the report of the tests.
const folder = "pages";

pub const Asked = struct {
    before: []const u8 = "",
    after: []const u8 = "",
    /// What people call each side in the report.
    names: struct {
        before: []const u8 = "Before",
        after: []const u8 = "After",
    } = .{},
    pages: u32 = pages_default,
    report: bool = false,
    json: bool = false,
    /// Nothing printed as it goes: the caller says what was found.
    quiet: bool = false,
    results: []const u8 = "test-results",
    /// Where to start beside the first page, a query kept: the pages drawn per visitor that
    /// no link reaches (`/checkout/thanks?order=5`).
    paths: []const []const u8 = &.{},
    /// People signed in on both sites, each kind of account once: their pages compared too.
    visitors: []const Visitor = &.{},
};

/// A person signed in on both sites with the same session.
pub const Visitor = struct {
    /// What kind of account: `customer`.
    name: []const u8,
    cookies: []const Cookie,

    pub const Cookie = struct {
        name: []const u8,
        value: []const u8,
    };
};

pub const Answer = struct {
    same: u32 = 0,
    changed: u32 = 0,
    broken: u32 = 0,
    /// Pages not looked at.
    left: u32 = 0,
    /// Each broken page, with what is wrong.
    problems: []const Problem = &.{},
    /// The report's page; empty without `--report`.
    page: []const u8 = "",
    /// What was found of each page, as the report's page reads it, and what each side is
    /// called: for a caller that writes the page itself.
    reports: []const []const u8 = &.{},
    sides: ?report_page.Sides = null,

    pub const Problem = struct {
        path: []const u8,
        why: []const u8,
    };
};

const Step = struct {
    words: []const u8,
    status: enum { passed, changed, failed },
    why: ?[]const u8 = null,
};
const Page = struct {
    title: []const u8,
    status: enum { passed, changed, failed },
    steps: []const Step = &.{},
};

const Tally = struct {
    arena: std.mem.Allocator,
    out: *std.Io.Writer,
    quiet: bool,
    reports: std.ArrayList([]const u8) = .empty,
    problems: std.ArrayList(Answer.Problem) = .empty,
    answer: Answer = .{},

    fn take(context: *anyopaque, text: []const u8) anyerror!void {
        std.debug.assert(text.len > 0);

        const tally: *Tally = @ptrCast(@alignCast(context));
        const kept = try tally.arena.dupe(u8, text);
        // JSON at the edge: the script's own words to this side.
        const page = try std.json.parseFromSliceLeaky(Page, tally.arena, kept, .{
            .ignore_unknown_fields = true,
        });

        try tally.reports.append(tally.arena, kept);

        const label = switch (page.status) {
            .passed => "same   ",
            .changed => "changed",
            .failed => "BROKEN ",
        };

        switch (page.status) {
            .passed => tally.answer.same += 1,
            .changed => tally.answer.changed += 1,
            .failed => tally.answer.broken += 1,
        }

        if (!tally.quiet) {
            try tally.out.print("  {s}  {s}\n", .{ label, page.title });
        }

        for (page.steps) |step| {
            if (step.status == .failed) {
                try tally.problems.append(tally.arena, .{
                    .path = page.title,
                    .why = try std.mem.concat(tally.arena, u8, &.{
                        step.words,
                        ". ",
                        step.why orelse "",
                    }),
                });
            }

            if (!tally.quiet and step.status != .passed) {
                try tally.out.print("             {s}", .{step.words});

                if (step.why) |why| {
                    try tally.out.print(": {s}", .{why});
                }

                try tally.out.writeByte('\n');
            }
        }

        try tally.out.flush();
    }
};

/// `args` after `site compare`.
pub fn run(init: std.process.Init, out: *std.Io.Writer, args: []const []const u8) !u8 {
    std.debug.assert(args.len <= 128);

    const asked = parse(args) orelse {
        try out.writeAll(usage);
        try out.flush();
        return 2;
    };
    const answer = look(init, out, asked) catch |err| switch (err) {
        error.NoBrowser, error.ComparisonFailed => return 2,
        else => return err,
    };

    if (!asked.json) {
        try write(out, answer);
    }

    try out.flush();

    if (answer.page.len > 0) {
        report_page.open(init, answer.page);
    }

    return @intFromBool(answer.broken > 0);
}

/// The two sites compared; what is found goes to `out` as it is found, unless `--json`.
pub fn look(init: std.process.Init, out: *std.Io.Writer, asked: Asked) !Answer {
    std.debug.assert(asked.before.len > 0 and asked.after.len > 0);

    const arena = init.arena.allocator();
    const program = browser_module.find(init, false) catch |err| {
        if (err == error.NoBrowser) {
            std.log.err("no browser here. Install Chrome or Chromium, or name one in " ++
                "PUBLR_BROWSER", .{});
        }

        return err;
    };
    const temporary = init.environ_map.get("TMPDIR") orelse "/tmp";
    const profile = try std.fmt.allocPrint(arena, "{s}/publr-compare-{d}", .{
        std.mem.trimEnd(u8, temporary, "/"),
        std.Io.Timestamp.now(init.io, .real).toNanoseconds(),
    });
    var browser: browser_module.Browser = try .start(init, program, profile, false);
    defer browser.stop();

    const dir = try std.fs.path.join(arena, &.{ asked.results, folder });

    try std.Io.Dir.cwd().deleteTree(init.io, dir);

    var tally: Tally = .{
        .arena = arena,
        .out = out,
        .quiet = asked.json or asked.quiet,
    };
    var engine: Engine = undefined;

    try engine.start(init.io, init.gpa, arena, &browser.connection, .{
        .options = try options_of(arena, asked),
        .results_dir = asked.results,
        .report_dir = dir,
        .out = out,
        .context = &tally,
        .report = Tally.take,
    });
    defer engine.deinit();

    engine.compare() catch |err| switch (err) {
        error.TestFile => {
            std.log.err("the comparison ended early: {s}", .{engine.failure});
            return error.ComparisonFailed;
        },
        else => return err,
    };

    var answer = tally.answer;
    const sides: report_page.Sides = .{
        .before = asked.names.before,
        .after = asked.names.after,
        .left = engine.left,
    };
    const reports = tally.reports.items;

    answer.left = engine.left;
    answer.problems = tally.problems.items;
    answer.reports = reports;
    answer.sides = sides;

    if (asked.json) {
        try report_page.write_json(out, asked.after, reports, &.{}, sides, "", init.io);
        try out.writeByte('\n');
    }

    if (asked.report and reports.len > 0) {
        answer.page = try report_page.write(init, dir, asked.after, reports, &.{}, sides, "");
    }

    return answer;
}

pub fn write(out: *std.Io.Writer, answer: Answer) !void {
    try out.print("\n{d} the same, {d} changed, {d} broken", .{
        answer.same,
        answer.changed,
        answer.broken,
    });

    if (answer.left > 0) {
        try out.print("; {d} more not looked at (alike, or past --pages)", .{answer.left});
    }

    try out.writeByte('\n');

    if (answer.page.len > 0) {
        try out.print("\nEvery page, both pictures: {s}\n", .{answer.page});
    }

    std.debug.assert(answer.problems.len >= answer.broken);
}

fn options_of(arena: std.mem.Allocator, asked: Asked) ![]const u8 {
    std.debug.assert(asked.pages > 0);

    const none: []const []const u8 = &.{};

    // JSON at the edge: the run's options, as the script reads them.
    return std.json.Stringify.valueAlloc(arena, .{
        .env = .{},
        .mac = builtin.os.tag == .macos,
        .timeout = 0,
        .repeat = 1,
        .record = false,
        .slow = 0,
        .use = .{},
        .before = none,
        .compare = .{
            .before = asked.before,
            .after = asked.after,
            .paths = asked.paths,
            .visitors = asked.visitors,
            .pages = asked.pages,
        },
    }, .{});
}

fn parse(args: []const []const u8) ?Asked {
    std.debug.assert(args.len <= 128);

    var asked: Asked = .{};
    var at: u32 = 0;

    while (at < args.len) : (at += 1) {
        const arg = args[at];

        if (std.mem.eql(u8, arg, "--report")) {
            asked.report = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            asked.json = true;
        } else if (std.mem.eql(u8, arg, "--pages") and at + 1 < args.len) {
            at += 1;
            // Dropped error: not a number is wrong use, and the usage is what answers it.
            asked.pages = std.fmt.parseInt(u32, args[at], 10) catch return null;
        } else if (std.mem.eql(u8, arg, "--results") and at + 1 < args.len) {
            at += 1;
            asked.results = args[at];
        } else if (std.mem.startsWith(u8, arg, "http") and asked.before.len == 0) {
            asked.before = arg;
        } else if (std.mem.startsWith(u8, arg, "http") and asked.after.len == 0) {
            asked.after = arg;
        } else {
            return null;
        }
    }

    return if (asked.after.len == 0 or asked.pages == 0) null else asked;
}

test "two addresses are needed, before and after" {
    const asked = parse(&.{ "http://a.test", "http://b.test", "--pages", "5", "--report" }).?;

    try std.testing.expectEqualStrings("http://a.test", asked.before);
    try std.testing.expectEqualStrings("http://b.test", asked.after);
    try std.testing.expect(asked.pages == 5 and asked.report);
    try std.testing.expect(parse(&.{"http://a.test"}) == null);
    try std.testing.expect(parse(&.{ "http://a.test", "http://b.test", "--pages", "0" }) == null);
    try std.testing.expect(parse(&.{ "http://a.test", "shop" }) == null);
}
