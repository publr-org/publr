//! The pages of a paged `record query`, read one after another: each in memory given back,
//! its items written out at once. A page whose answer is too large, or does not fit its
//! memory, is read again at half the size, down to one record; one record too large alone
//! is refused, by its id.

const std = @import("std");
const sdk = @import("../../../../sdk.zig");
const groq = @import("../../../../lib/groq.zig");
const free_value = @import("../../../../publr/free_value.zig");
const free_json = @import("../../../../sdk/free_json.zig");
const query_module = @import("../../query.zig");
const pages = @import("../pages.zig");

const tree = groq.tree;
const Ctx = sdk.Ctx;
const Query = query_module.Query;
const Problem = query_module.Problem;
const Error = pages.Error;

/// Reads at most: every page, and each page halved down to one record.
const turns_max: u32 = 1 << 23;

/// Every page of `parsed` onto `out`, after the `[` already written; their problems kept in
/// the call's own memory.
pub fn all(
    ctx: *Ctx,
    in: Query.In,
    parsed: *const tree.Query,
    memory: []u8,
    out: *std.Io.Writer,
    problems: *std.ArrayList(Problem),
) Error!void {
    std.debug.assert(memory.len == pages.page_bytes);
    std.debug.assert(problems.items.len == 0);

    const kept = ctx.arena;
    const kept_prepared = ctx.prepared;
    var start: u32 = 0;
    var size: u32 = pages.page_records;
    var written: u32 = 0;
    var turns: u32 = 0;

    defer {
        ctx.arena = kept;
        ctx.prepared = kept_prepared;
    }

    while (turns < turns_max) : (turns += 1) {
        var fixed = std.heap.FixedBufferAllocator.init(memory);

        ctx.arena = fixed.allocator();

        const sliced = try pages.cut(ctx.arena, parsed, start, start + size);
        // A page too large, or out of its memory, is read again smaller: an answer to go
        // on with, never a failure to keep.
        const answer = page(ctx, in, sliced, true) catch |err| switch (err) {
            error.OutOfMemory => null,
            else => return err,
        };
        const fits = answer != null and
            answer.?.result.bytes.len <= query_module.answer_bytes_max;

        if (!fits and size == 1) {
            return refused_alone(ctx, in, parsed, start, memory, kept);
        }

        if (!fits) {
            size /= 2;
            continue;
        }

        const count = try items_onto(out, .{
            .bytes = answer.?.result.bytes,
        }, written);

        written += count;

        for (answer.?.problems) |each| {
            try problems.append(kept, try copied(kept, each));
        }

        if (count < size) {
            break;
        }

        start += count;
        size = @min(pages.page_records, size * 2);
    }
}

/// One page's answer: `record.query` run on the query cut to it; `weighed`, its size is
/// weighed here, not refused by the call.
fn page(ctx: *Ctx, in: Query.In, sliced: ?tree.Query, weighed: bool) sdk.Error!Query.Out {
    std.debug.assert(in.query.len > 0);

    const cut = sliced orelse return error.Invalid;
    const prepared: groq.Prepared = .{
        .text = in.query,
        .query = cut,
        .kept = .init(std.heap.page_allocator),
    };

    std.debug.assert(cut.root < cut.nodes.len);

    ctx.prepared = &prepared;
    ctx.answer_paged = weighed;

    defer {
        ctx.prepared = null;
        ctx.answer_paged = false;
    }

    return @import("../../../../server/registry.zig").SDK.dispatch(ctx, Query, in);
}

/// The record at `start` is too large to answer alone: refused by the call itself, as any
/// answer too large is (its entry in `errors list`), saying which record and the limit.
fn refused_alone(
    ctx: *Ctx,
    in: Query.In,
    parsed: *const tree.Query,
    start: u32,
    memory: []u8,
    kept: std.mem.Allocator,
) Error {
    std.debug.assert(memory.len == pages.page_bytes);
    std.debug.assert(start < std.math.maxInt(u32));

    var fixed = std.heap.FixedBufferAllocator.init(memory);

    ctx.arena = fixed.allocator();

    const asked = try pages.cut_to_id(ctx.arena, parsed, start);
    const answer = try page(ctx, in, asked, true);
    const id = (free_value.Value{
        .bytes = answer.result.bytes,
    }).at(0);
    const named = try kept.dupe(u8, if (id) |value| value.text() orelse "" else "");
    const message = try std.fmt.allocPrint(kept, "the record {s} alone answers more than " ++
        "{d} MiB, the most one answer holds: ask for fewer of its fields, `{{ title, slug }}`", .{
        named,
        query_module.answer_bytes_max >> 20,
    });

    fixed = .init(memory);
    ctx.arena = fixed.allocator();

    const alone = try pages.cut(ctx.arena, parsed, start, start + 1);
    const refusal = if (page(ctx, in, alone, false)) |_| error.Failed else |err| err;

    ctx.arena = kept;

    // Out of memory alone, it says so; refused for its size, it says which record.
    if (refusal != error.Failed) {
        return refusal;
    }

    return ctx.fail(.{
        .name = "TooLarge",
        .status = 413,
        .message = message,
    });
}

/// A page's items written after the `written` before them; how many.
fn items_onto(out: *std.Io.Writer, items: free_value.Value, written: u32) Error!u32 {
    std.debug.assert(written < std.math.maxInt(u32) - pages.page_records);

    if (items.kind() != .list) {
        return error.Invalid;
    }

    var walk = items.items();
    var count: u32 = 0;

    while (walk.next()) |item| : (count += 1) {
        if (written + count > 0) {
            try out.writeByte(',');
        }

        free_json.write(out, item) catch |err| switch (err) {
            error.WriteFailed => return error.WriteFailed,
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => return error.Invalid,
        };
    }

    std.debug.assert(count == items.count());

    return count;
}

fn copied(arena: std.mem.Allocator, problem: Problem) error{OutOfMemory}!Problem {
    std.debug.assert(problem.id.len > 0);
    std.debug.assert(problem.reason.len > 0);

    return .{
        .id = try arena.dupe(u8, problem.id),
        .reason = try arena.dupe(u8, problem.reason),
        .message = try arena.dupe(u8, problem.message),
    };
}
