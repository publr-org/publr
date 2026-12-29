//! The walk's last steps: the branch's diff compared whole (`merge diff` until none waits),
//! `merge accept` in the site, then the site holding every product the branch made. A
//! release that cannot merge a shop this size fails here.
const std = @import("std");
const steps = @import("steps.zig");
const walk_module = @import("walk.zig");

/// Budgets, for a release build.
pub const budget = struct {
    /// The whole branch compared, batch after batch.
    pub const compared_ms: u64 = 300_000;
    /// The branch written onto the site as one change.
    pub const accept_ms: u64 = 60_000;
};

/// Batches of `merge diff` asked for at most: a branch this size takes about a hundred.
const batches_max: u32 = 2_000;

const products = "count(*[_type == \"products.product\"])";

pub fn merge(run: *steps.Run, branch: []const u8, failures: *walk_module.Failures) !void {
    std.debug.assert(branch.len > 0);
    std.debug.assert(run.open == null);

    const before = run.site.branch;

    run.site.branch = branch;
    defer run.site.branch = before;

    var compared: Compared = .{};

    try walk_module.checked(run, failures, "merge: branch compared", &compared);

    if (compared.products == null) {
        return;
    }

    run.site.branch = null;
    try walk_module.checked(run, failures, "merge accept", Accept{
        .branch = branch,
    });
    try walk_module.checked(run, failures, "merge: products on the site", Landed{
        .expected = compared.products.?,
    });
}

/// `merge diff` in the branch until no unit waits, then the branch's products counted.
const Compared = struct {
    products: ?i64 = null,

    pub fn run(compared: *Compared, walk_run: *steps.Run) !void {
        std.debug.assert(walk_run.open != null);
        std.debug.assert(walk_run.site.branch != null);

        const started = std.Io.Timestamp.now(walk_run.io, .awake);
        var batch: u32 = 0;

        while (batch < batches_max) : (batch += 1) {
            const answer = try walk_run.call(&.{ "merge", "diff" });
            const waiting = number_of(walk_run.arena, answer.stdout, "waiting") orelse {
                return walk_run.fail("merge diff: no `waiting` in its answer");
            };

            if (waiting == 0) {
                break;
            }
        } else return walk_run.fail("merge diff: still waiting after every batch asked");

        compared.products = try counted(walk_run);

        const took = started.durationTo(std.Io.Timestamp.now(walk_run.io, .awake));

        if (took.toMilliseconds() > @as(i64, @intCast(budget.compared_ms))) {
            return walk_run.fail("over the comparing budget");
        }
    }
};

const Accept = struct {
    branch: []const u8,

    pub fn run(accept: Accept, walk_run: *steps.Run) !void {
        std.debug.assert(accept.branch.len > 0);
        std.debug.assert(walk_run.site.branch == null);

        const answer = try walk_run.call(&.{ "merge", "accept", "--branch", accept.branch });
        const state = @import("setup.zig").field_of(walk_run.arena, answer.stdout, "state");

        if (state == null or !std.mem.eql(u8, state.?, "applied")) {
            return walk_run.fail(try std.fmt.allocPrint(walk_run.arena, "merge accept: {s}", .{
                answer.stdout[0..@min(answer.stdout.len, 300)],
            }));
        }

        if (answer.milliseconds > budget.accept_ms) {
            return walk_run.fail(try std.fmt.allocPrint(walk_run.arena, "{d} ms, over {d} ms", .{
                answer.milliseconds,
                budget.accept_ms,
            }));
        }
    }
};

/// The site counts the products the branch had.
const Landed = struct {
    expected: i64,

    pub fn run(landed: Landed, walk_run: *steps.Run) !void {
        std.debug.assert(landed.expected >= 0);
        std.debug.assert(walk_run.site.branch == null);

        const found = try counted(walk_run);

        if (found != landed.expected or found == 0) {
            const why = "{d} products, {d} in the branch";

            return walk_run.fail(try std.fmt.allocPrint(walk_run.arena, why, .{
                found,
                landed.expected,
            }));
        }
    }
};

/// The products where the commands run now (the branch, or the site).
fn counted(walk_run: *steps.Run) !i64 {
    std.debug.assert(walk_run.open != null);
    std.debug.assert(products.len > 0);

    const answer = try walk_run.call(&.{ "record", "query", "--query", products });

    return number_of(walk_run.arena, answer.stdout, "result") orelse {
        return walk_run.fail("record query: no count in its answer");
    };
}

/// A whole number named `name` in a JSON object.
fn number_of(arena: std.mem.Allocator, json: []const u8, name: []const u8) ?i64 {
    std.debug.assert(name.len > 0);
    std.debug.assert(json.len < 1 << 30);

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch {
        return null;
    };

    if (parsed != .object) {
        return null;
    }

    return switch (parsed.object.get(name) orelse return null) {
        .integer => |number| number,
        .float => |number| @intFromFloat(number),
        else => null,
    };
}

test "a count read from an answer" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();

    const arena = state.allocator();

    try std.testing.expectEqual(@as(?i64, 7827), number_of(arena, "{\"result\":7827}", "result"));
    try std.testing.expectEqual(@as(?i64, 0), number_of(arena, "{\"waiting\":0}", "waiting"));
    try std.testing.expectEqual(@as(?i64, null), number_of(arena, "[]", "waiting"));
}
