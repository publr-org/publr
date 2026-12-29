//! Every `list` and `query` command the copy offers, as `publr --commands` names them, each
//! run with what it needs to answer for the shop (a type, the taxonomy, a product), and the
//! branch's `merge review`, page by page. A command whose input the walk cannot give is
//! named and left out.
const std = @import("std");
const steps = @import("steps.zig");
const walk_module = @import("walk.zig");

const Allocator = std.mem.Allocator;

/// A list command's own budget: the slowest a page of 200 may take.
pub const command_ms: u64 = 5_000;
/// Pages of `merge review` read at most, 200 changes each.
const review_pages_max: u32 = 500;

pub fn walk(run: *steps.Run, failures: *walk_module.Failures) !void {
    std.debug.assert(run.open == null);
    std.debug.assert(command_ms > 0);

    run.begin("commands");
    const listed = try run.call(&.{"--commands"});
    _ = try run.end();

    const product = try first_id(run, &.{
        "record", "list", "--type", "products.product", "--limit", "1",
    });
    var lines = std.mem.tokenizeScalar(u8, listed.stdout, '\n');

    while (lines.next()) |line| {
        const words = try command_of(run.arena, line, product) orelse continue;

        for (words) |one| {
            try walk_module.checked(run, failures, try std.mem.join(run.arena, " ", one), Listing{
                .words = one,
            });
        }
    }
}

const Listing = struct {
    words: []const []const u8,

    pub fn run(listing: Listing, walk_run: *steps.Run) !void {
        std.debug.assert(listing.words.len >= 2);
        std.debug.assert(walk_run.open != null);

        const answer = try walk_run.call_as_is(listing.words);

        // What the caller may not ask (an agent's device is not its person) is no failure.
        const denied = answer.code != 0 and !answer.out_of_memory() and
            std.mem.indexOf(u8, answer.stderr, "denied for this caller") != null;

        if (denied) {
            std.debug.print("  {s}: denied for this caller, left out\n", .{listing.words[0]});
            return;
        }

        if (!answer.ok()) {
            return walk_run.refused(listing.words, answer);
        }

        if (answer.milliseconds > command_ms) {
            return walk_run.fail(try std.fmt.allocPrint(walk_run.arena, "{d} ms, over {d} ms", .{
                answer.milliseconds,
                command_ms,
            }));
        }
    }
};

/// The runs of the command a `--commands` line names, when it is a `list` or `query`: each
/// with the input it requires filled in; null for any other line, and for one whose input
/// the walk has none of (said once).
fn command_of(
    arena: Allocator,
    line: []const u8,
    product: []const u8,
) !?[]const []const []const u8 {
    std.debug.assert(product.len > 0);
    std.debug.assert(line.len < 1 << 16);

    const text = std.mem.trim(u8, line, " ");
    var words = std.mem.tokenizeScalar(u8, text, ' ');
    const namespace = words.next() orelse return null;
    const verb = words.next() orelse return null;

    if (!std.mem.eql(u8, verb, "list") and !std.mem.eql(u8, verb, "query")) {
        return null;
    }

    const head: []const []const u8 = &.{ namespace, verb };

    return try runs_of(arena, head, text, product);
}

fn runs_of(
    arena: Allocator,
    head: []const []const u8,
    text: []const u8,
    product: []const u8,
) !?[]const []const []const u8 {
    std.debug.assert(head.len == 2);
    std.debug.assert(text.len > 0);

    const one = joined;
    const name = try std.mem.join(arena, " ", head);
    var runs: std.ArrayList([]const []const u8) = .empty;

    if (std.mem.eql(u8, name, "record list")) {
        try runs.append(arena, try one(arena, head, &.{ "--limit", "200" }));

        for ([_][]const u8{ "products.product", "products.variant", "pages.page" }) |kind| {
            try runs.append(arena, try one(arena, head, &.{ "--type", kind, "--limit", "200" }));
        }
    } else if (std.mem.eql(u8, name, "record query")) {
        try runs.append(arena, try one(arena, head, &.{
            "--query", "*[_type == \"products.product\"]",
        }));
        try runs.append(arena, try one(arena, head, &.{
            "--query", "*[_type == \"products.product\"][0...200]{title, slug, category[]->{name}}",
        }));
    } else if (std.mem.eql(u8, name, "term list")) {
        const words = [_][]const u8{ "--taxonomy", "category", "--limit", "200" };

        try runs.append(arena, try one(arena, head, &words));
    } else if (required_flag(text)) |flag| {
        const value = value_for(flag, product) orelse {
            std.debug.print("  {s}: needs {s}, left out\n", .{ name, flag });
            return null;
        };

        try runs.append(arena, try one(arena, head, &.{ flag, value }));
    } else {
        try runs.append(arena, try one(arena, head, &.{}));
    }

    return runs.items;
}

/// `base` then `more`, as one command's words.
fn joined(
    arena: Allocator,
    base: []const []const u8,
    more: []const []const u8,
) ![]const []const u8 {
    std.debug.assert(base.len > 0);
    std.debug.assert(more.len < 16);

    return std.mem.concat(arena, []const u8, &.{ base, more });
}

/// The first flag the command requires (one not in brackets), or null.
fn required_flag(text: []const u8) ?[]const u8 {
    std.debug.assert(text.len > 0);
    std.debug.assert(text.len < 1 << 16);

    const before_comment = text[0 .. std.mem.indexOf(u8, text, "  #") orelse text.len];
    var words = std.mem.tokenizeScalar(u8, before_comment, ' ');

    while (words.next()) |word| {
        if (std.mem.startsWith(u8, word, "--")) {
            return word;
        }
    }

    return null;
}

fn value_for(flag: []const u8, product: []const u8) ?[]const u8 {
    std.debug.assert(flag.len > 2);
    std.debug.assert(product.len > 0);

    if (std.mem.eql(u8, flag, "--plugin")) {
        return "products";
    }

    if (std.mem.eql(u8, flag, "--record") or std.mem.eql(u8, flag, "--id")) {
        return product;
    }

    return null;
}

/// The first `"<name>": "<text>"` in any object of a list's answer.
fn first_text(arena: Allocator, json: []const u8, name: []const u8) ?[]const u8 {
    std.debug.assert(name.len > 0);
    std.debug.assert(json.len < 1 << 30);

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch {
        return null;
    };

    return find(parsed, name);
}

fn find(value: std.json.Value, name: []const u8) ?[]const u8 {
    std.debug.assert(name.len > 0);
    std.debug.assert(name.len < 256);

    switch (value) {
        .object => |object| {
            if (object.get(name)) |found| {
                if (found == .string) {
                    return found.string;
                }
            }

            for (object.values()) |inner| if (find(inner, name)) |text| return text;
        },
        .array => |array| for (array.items) |inner| {
            if (find(inner, name)) |text| {
                return text;
            }
        },
        else => {},
    }

    return null;
}

pub fn first_slug(run: *steps.Run, words: []const []const u8) ![]const u8 {
    std.debug.assert(words.len > 0);
    std.debug.assert(run.open == null);

    run.begin("first of a list");
    defer run.open = null;

    const answer = try run.call(words);

    return first_text(run.arena, answer.stdout, "slug") orelse error.NothingListed;
}

fn first_id(run: *steps.Run, words: []const []const u8) ![]const u8 {
    std.debug.assert(words.len > 0);
    std.debug.assert(run.open == null);

    run.begin("first of a list");
    defer run.open = null;

    const answer = try run.call(words);

    return first_text(run.arena, answer.stdout, "id") orelse error.NothingListed;
}

/// `merge review --branch <name>`, every page (`--after <next>`), each its own step.
pub fn review_pages(run: *steps.Run, branch: []const u8, failures: *walk_module.Failures) !void {
    std.debug.assert(branch.len > 0);
    std.debug.assert(run.site.branch == null);

    var after: ?[]const u8 = null;
    var page: u32 = 1;

    while (page <= review_pages_max) : (page += 1) {
        var words: std.ArrayList([]const u8) = .empty;

        try words.appendSlice(run.arena, &.{ "merge", "review", "--branch", branch });

        if (after) |unit| {
            try words.appendSlice(run.arena, &.{ "--after", unit });
        }

        const name = try std.fmt.allocPrint(run.arena, "merge review page {d}", .{page});
        var listing: Review = .{
            .words = words.items,
        };

        try walk_module.checked(run, failures, name, &listing);
        after = listing.next orelse return;
    }
}

const Review = struct {
    words: []const []const u8,
    next: ?[]const u8 = null,

    pub fn run(review: *Review, walk_run: *steps.Run) !void {
        std.debug.assert(review.words.len >= 4);
        std.debug.assert(walk_run.open != null);

        const answer = try walk_run.call(review.words);
        const next = @import("setup.zig").field_of(walk_run.arena, answer.stdout, "next");

        review.next = if (next) |unit| (if (unit.len > 0) unit else null) else null;

        if (answer.milliseconds > walk_module.budget.review_page_ms) {
            return walk_run.fail("over the review page's budget");
        }
    }
};
