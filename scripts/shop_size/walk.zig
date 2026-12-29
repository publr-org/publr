//! `shop-size walk`: on a loaded shop, every admin page a person reaches by clicking
//! (`crawl.zig`), every `list` and `query` command `publr --commands` names, the preview of
//! a product, a category listing and the newest products, and the branch's `merge review`
//! page by page with its review page in the live admin, then the branch merged onto the site
//! (`merging.zig`). A step fails on out of memory, a 500 or over its time budget; the walk
//! goes on and counts them.
const std = @import("std");
const steps = @import("steps.zig");
const http = @import("http.zig");
const crawl = @import("crawl.zig");
const preview = @import("preview.zig");
const commands = @import("commands.zig");
const merging = @import("merging.zig");

/// Budgets, for a release build (`-Drelease`, or `-Doptimize=ReleaseFast`).
pub const budget = struct {
    pub const admin_page_ms: u64 = 2_000;
    pub const preview_ms: u64 = 2_000;
    pub const review_page_ms: u64 = 10_000;
};

/// Each failure the walk met, one line each.
pub const Failures = std.ArrayList([]const u8);

pub fn walk(run: *steps.Run, failures: *Failures) !void {
    std.debug.assert(run.site.folder.len > 0);
    std.debug.assert(run.open == null);

    try admin(run, failures);
    try commands.walk(run, failures);
    try previews(run, failures);

    if (run.site.branch) |branch| {
        try review(run, branch, failures);
        try merging.merge(run, branch, failures);
    }
}

/// The step `name` with `body` run in it; its failure is counted and the walk goes on.
pub fn checked(
    run: *steps.Run,
    failures: *Failures,
    name: []const u8,
    body: anytype,
) !void {
    std.debug.assert(name.len > 0);
    std.debug.assert(run.open == null);

    run.begin(name);
    body.run(run) catch |err| switch (err) {
        error.StepFailed => {},
        else => |other| return other,
    };

    const step = try run.end();

    if (step.failed.len > 0) {
        try failures.append(run.arena, try std.fmt.allocPrint(run.arena, "{s}: {s}", .{
            name,
            step.failed,
        }));
    }
}

/// `signed_in` as a step of its own; null, and counted, when it failed.
fn sign_in_step(
    run: *steps.Run,
    at: preview.Preview,
    failures: *Failures,
    name: []const u8,
) !?http.Browser {
    std.debug.assert(name.len > 0);
    std.debug.assert(run.open == null);

    run.begin(name);

    const browser = signed_in(run, at) catch |err| switch (err) {
        error.StepFailed => null,
        else => |other| return other,
    };
    const step = try run.end();

    if (step.failed.len > 0) {
        try failures.append(run.arena, step.failed);
        return null;
    }

    return browser;
}

/// Signed in to the copy's admin as its person: the branch by `branch switch`, the site by
/// `open --print`, each a one-time link.
fn signed_in(run: *steps.Run, at: preview.Preview) !http.Browser {
    std.debug.assert(at.port > 0);
    std.debug.assert(run.open != null);

    var browser = http.Browser.init(run.io, run.arena);
    const branch = run.site.branch;

    run.site.branch = null;
    defer run.site.branch = branch;

    const link = if (branch) |name|
        (try run.call(&.{ "branch", "switch", "--name", name })).stdout
    else
        (try run.call(&.{ "open", "--print" })).stdout;
    const url = if (branch != null)
        @import("setup.zig").field_of(run.arena, link, "url") orelse ""
    else
        std.mem.trim(u8, link, " \n");
    const address = http.Address.parse(url) orelse return run.fail("no sign-in link");
    const page = try browser.get(at.port, address.host, address.path);

    if (browser.cookie.len == 0) {
        return run.fail(try std.fmt.allocPrint(run.arena, "sign-in answered {d}, no session", .{
            page.status,
        }));
    }

    return browser;
}

fn admin(run: *steps.Run, failures: *Failures) !void {
    std.debug.assert(run.open == null);
    std.debug.assert(crawl.pages_max > 0);

    const at = try preview.Preview.of(run);

    var browser = try sign_in_step(run, at, failures, "admin sign-in") orelse return;

    const admin_host = try std.fmt.allocPrint(run.arena, "admin.{s}", .{at.host});
    var queue: crawl.Queue = .{
        .arena = run.arena,
        .prefix = at.prefix,
    };

    try queue.offer(try std.fmt.allocPrint(run.arena, "{s}/admin", .{at.prefix}));

    var walked: u32 = 0;

    while (queue.next()) |path| : (walked += 1) {
        const page: AdminPage = .{
            .browser = &browser,
            .queue = &queue,
            .port = at.port,
            .host = admin_host,
            .path = path,
        };
        const name = try std.fmt.allocPrint(run.arena, "admin {s}", .{
            try crawl.route_of(run.arena, path[at.prefix.len..]),
        });

        try checked(run, failures, name, page);
    }

    try checked(run, failures, "admin pages found", Found{
        .pages = walked,
    });
}

/// The admin of a shop links to a couple of hundred pages: a walk that found a handful was
/// sent away from it, and checked nothing.
const Found = struct {
    pages: u32,

    pub fn run(found: Found, walk_run: *steps.Run) !void {
        std.debug.assert(walk_run.open != null);
        std.debug.assert(found.pages <= crawl.pages_max);

        if (found.pages < admin_pages_min) {
            return walk_run.fail(try std.fmt.allocPrint(walk_run.arena, "{d}, under {d}", .{
                found.pages,
                admin_pages_min,
            }));
        }
    }
};

const admin_pages_min: u32 = 100;

const AdminPage = struct {
    browser: *http.Browser,
    queue: *crawl.Queue,
    port: u16,
    host: []const u8,
    path: []const u8,

    pub fn run(page: AdminPage, walk_run: *steps.Run) !void {
        std.debug.assert(page.path.len > 0);
        std.debug.assert(page.port > 0);

        const got = try page.browser.get(page.port, page.host, page.path);

        walk_run.open.?.step.calls += 1;

        if (got.status >= 300 and got.status < 400) {
            if (std.mem.indexOf(u8, got.location, "/login") != null) {
                return walk_run.fail("signed out: sent to the sign-in page");
            }

            if (got.location.len > 0 and got.location[0] == '/') {
                try page.queue.offer(got.location);
            }
        }

        try page.queue.offer_links(got.body);
        try judge(walk_run, page.path, got, budget.admin_page_ms);
    }
};

/// A page fails on a 500, on out of memory said on it (or logged by the server meanwhile,
/// `steps.zig`), or over its budget.
pub fn judge(run: *steps.Run, path: []const u8, page: http.Page, budget_ms: u64) !void {
    std.debug.assert(path.len > 0);
    std.debug.assert(budget_ms > 0);

    const short = page.body[0..@min(page.body.len, 300)];

    if (page.status >= 500) {
        return run.fail(try std.fmt.allocPrint(run.arena, "{s}: {d} {s}", .{
            path,
            page.status,
            short,
        }));
    }
    // The admin's problems page names the error under its heading; a list of past errors
    // (Site health, Errors) names it in a table cell, which is no failure.
    if (std.mem.indexOf(u8, page.body, ">OutOfMemory</p>") != null) {
        return run.fail(try std.fmt.allocPrint(run.arena, "{s}: out of memory", .{path}));
    }

    if (page.milliseconds > budget_ms) {
        return run.fail(try std.fmt.allocPrint(run.arena, "{s}: {d} ms, over {d} ms", .{
            path,
            page.milliseconds,
            budget_ms,
        }));
    }

    if (page.status >= 400) {
        std.debug.print("  {s}: {d} (a link to a page that is not there)\n", .{
            path,
            page.status,
        });
    }
}

const Visit = struct {
    at: preview.Preview,
    path: []const u8,

    pub fn run(visit: Visit, walk_run: *steps.Run) !void {
        std.debug.assert(visit.path.len > 0);
        std.debug.assert(visit.at.port > 0);

        var browser = http.Browser.init(walk_run.io, walk_run.arena);
        const page = try browser.get(visit.at.port, visit.at.host, visit.path);

        walk_run.open.?.step.calls += 1;

        if (page.status != 200) {
            return walk_run.fail(try std.fmt.allocPrint(walk_run.arena, "{s}: {d} {s}", .{
                visit.path,
                page.status,
                page.body[0..@min(page.body.len, 300)],
            }));
        }

        try judge(walk_run, visit.path, page, budget.preview_ms);
    }
};

fn previews(run: *steps.Run, failures: *Failures) !void {
    std.debug.assert(run.open == null);
    std.debug.assert(run.site.folder.len > 0);

    const at = try preview.Preview.of(run);
    const product = try commands.first_slug(run, &.{
        "record", "list", "--type", "products.product", "--limit", "1",
    });
    const category = try commands.first_slug(run, &.{
        "term", "list", "--taxonomy", "category", "--limit", "1",
    });
    const pages = [_][2][]const u8{
        .{ "preview: product", try std.fmt.allocPrint(run.arena, "{s}/sklep/produkty/{s}", .{
            at.prefix,
            product,
        }) },
        .{ "preview: listing", try std.fmt.allocPrint(run.arena, "{s}/sklep/kategorie/{s}", .{
            at.prefix,
            category,
        }) },
        .{ "preview: newest", try std.fmt.allocPrint(run.arena, "{s}/sklep", .{at.prefix}) },
    };

    for (pages) |page| {
        try checked(run, failures, page[0], Visit{
            .at = at,
            .path = page[1],
        });
    }
}

/// `merge review --branch <name>` in the site, every page, then the review page a person
/// opens in the live admin.
fn review(run: *steps.Run, branch: []const u8, failures: *Failures) !void {
    std.debug.assert(branch.len > 0);
    std.debug.assert(run.open == null);

    run.site.branch = null;
    defer run.site.branch = branch;

    try commands.review_pages(run, branch, failures);

    const at = try preview.Preview.of(run);

    var browser = try sign_in_step(run, at, failures, "review page sign-in") orelse return;

    try checked(run, failures, "review page", ReviewPage{
        .browser = &browser,
        .port = at.port,
        .host = try std.fmt.allocPrint(run.arena, "admin.{s}", .{at.host}),
        .path = try std.fmt.allocPrint(run.arena, "/admin/merge/{s}/approve", .{branch}),
    });
}

const ReviewPage = struct {
    browser: *http.Browser,
    port: u16,
    host: []const u8,
    path: []const u8,

    pub fn run(page: ReviewPage, walk_run: *steps.Run) !void {
        std.debug.assert(page.path.len > 0);
        std.debug.assert(page.port > 0);

        var path = page.path;
        var got = try page.browser.get(page.port, page.host, path);
        var hops: u32 = 0;

        // The live admin takes the person into the branch, signed in: its own one-time link.
        while (got.status >= 300 and got.status < 400 and hops < 4) : (hops += 1) {
            const next = http.Address.parse(got.location) orelse http.Address{
                .host = page.host,
                .path = got.location,
            };

            if (next.path.len == 0 or next.path[0] != '/') {
                break;
            }

            path = next.path;
            got = try page.browser.get(page.port, page.host, path);
        }

        walk_run.open.?.step.calls += 1 + hops;

        if (got.status != 200) {
            return walk_run.fail(try std.fmt.allocPrint(walk_run.arena, "{s}: {d} {s}", .{
                page.path,
                got.status,
                got.location,
            }));
        }

        try judge(walk_run, page.path, got, budget.review_page_ms);
    }
};
