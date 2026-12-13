//! `publr.query.prepare(@embedFile("queries/recent.groq"), .{})`, then
//! `recent.execute(ctx, []const Post, .{ .category = "engineering" })`: GROQ, never a query
//! language of our own. Parameters are the query's `$names`, bound from a struct and never
//! written into the text; a `$name` the struct lacks, or a field the query never names,
//! fails the build. Compiled in, the query is parsed on its first run and kept.
//!
//! The rest of the build check (syntax, field names, `$name` types against their use) can't
//! run at comptime: `lib/groq`'s parser allocates, and an allocator's calls run only at
//! run time.
const queue = @import("../../sdk/plugin/queue.zig");
const groq = @import("../../lib/groq.zig");
const guest = @import("../../sdk/plugin/guest.zig");
const std = @import("std");
const public_operation = @import("../operation.zig");
const behind_of = @import("../../sdk/plugin/context.zig").behind_of;
const host_of = @import("../../sdk/plugin/context.zig").host_of;
const listed_in = @import("define.zig").listed_in;
const sdk = @import("../../sdk.zig");
const Error = @import("../operation.zig").Error;
const record = @import("../../operations/record.zig");

pub const params_max: u32 = 32;

pub const Options = struct {
    /// Read trashed records too; every other query leaves them out.
    trashed: bool = false,
    /// Why this query reads every record its filter lets through, when it has to: "a shop has
    /// a few carriers". A query that reads more as the site grows is refused without it, by
    /// `publr plugin check` and when the plugin is added.
    grows: []const u8 = "",
};

pub fn prepare(comptime text: []const u8, comptime options: Options) type {
    comptime {
        std.debug.assert(text.len > 0);

        const names = param_names(text);

        return struct {
            /// The query as parsed on its first run; null until then.
            var kept: std.atomic.Value(?*const groq.Prepared) = .init(null);

            /// The parsed query, parsed now if this is its first run; null when it does not
            /// parse, so `record.query` reports why.
            fn parsed() ?*const groq.Prepared {
                comptime std.debug.assert(text.len > 0);

                if (kept.load(.acquire)) |held| {
                    return held;
                }

                const made = groq.Prepared.parse(text) orelse return null;

                // Two first runs at once: one parse is kept, the other freed.
                if (kept.cmpxchgStrong(null, made, .acq_rel, .acquire)) |other| {
                    made.free();
                    return other;
                }

                return made;
            }

            /// Runs the query as the caller, its answer read into `Result`.
            pub fn execute(
                any_ctx: anytype,
                comptime Result: type,
                params: anytype,
            ) Error!Result {
                const ctx = queue.base_of(any_ctx);

                comptime check_params(text, names, @TypeOf(params));
                std.debug.assert(text.len > 0);

                const arena = ctx.arena();
                // `.{}` is an empty tuple, which is written as a list: no parameters are `{}`.
                const bound: public_operation.Json = if (comptime std.meta.fieldNames(
                    @TypeOf(params),
                ).len == 0)
                    .object
                else
                    public_operation.Json.of(arena, params) catch return error.OutOfMemory;

                if (comptime guest.mode == .native) {
                    host_of(ctx).inner.prepared = parsed();
                }

                const asked: record.Query.In = .{
                    .query = text,
                    .params = bound,
                    .trashed = options.trashed,
                };

                // An installed plugin gets the answer laid out as its `Result`: no text read
                // there. A modifier's reads are noted and answered together, as JSON.
                if (comptime guest.mode == .sandboxed) laid: {
                    const Got = struct {
                        result: Result,
                    };

                    if (behind_of(ctx).reads != null) {
                        break :laid;
                    }

                    const Query = record.Query;

                    const api = behind_of(ctx);

                    return (try api.read_shaped(Query.In, Got, Query.name, &asked)).result;
                }

                const answer = try ctx.call(record.Query, asked);

                return answer.result.as(Result, arena) catch error.Invalid;
            }
        };
    }
}

/// Every `$name` the query uses, each once, outside strings.
pub fn param_names(comptime text: []const u8) []const []const u8 {
    comptime {
        @setEvalBranchQuota(text.len * 40 + 2_000);

        var names: []const []const u8 = &.{};
        var index: u32 = 0;
        var quote: ?u8 = null;

        while (index < text.len) : (index += 1) {
            const char = text[index];

            if (quote) |open| {
                if (char == '\\') {
                    index += 1;
                } else if (char == open) {
                    quote = null;
                }

                continue;
            }

            if (char == '"' or char == '\'') {
                quote = char;
                continue;
            }

            if (char != '$') {
                continue;
            }

            const start = index + 1;
            var end = start;

            while (end < text.len and (std.ascii.isAlphanumeric(text[end]) or text[end] == '_')) {
                end += 1;
            }

            const name = text[start..end];

            if (name.len > 0 and !listed_in(names, name)) {
                names = names ++ [_][]const u8{name};
            }

            index = end - 1;
        }

        if (names.len > params_max) {
            @compileError("query: more than 32 parameters");
        }

        return names;
    }
}

fn check_params(
    comptime text: []const u8,
    comptime names: []const []const u8,
    comptime Params: type,
) void {
    comptime {
        std.debug.assert(text.len > 0);

        const fields = std.meta.fieldNames(Params);

        for (names) |name| {
            if (!listed_in(fields, name)) {
                @compileError("query uses `$" ++ name ++ "`, which the parameters lack");
            }
        }

        for (fields) |field| {
            if (!listed_in(names, field)) {
                @compileError("query never uses `$" ++ field ++ "`");
            }
        }
    }
}

test "a query's parameters, outside its strings" {
    const names = comptime param_names(
        \\*[_type == "post" && category == $category && title != "$not" && date > $since]
        \\[$from...$to] { "c": $category }
    );

    try std.testing.expectEqual(4, names.len);
    try std.testing.expectEqualStrings("category", names[0]);
    try std.testing.expectEqualStrings("since", names[1]);
    try std.testing.expectEqualStrings("from", names[2]);
    try std.testing.expectEqualStrings("to", names[3]);

    comptime check_params("total == $total", &.{"total"}, struct {
        total: u32,
    });
}
