//! Request hooks as the server runs them: each plugin's `publr.hook.request`, on the system's
//! context as the plugin, over what `publr/page_request.zig` says a hook reads and answers.
const std = @import("std");
const public = @import("../publr/page_request.zig");
const context = @import("context.zig");
const operation = @import("operation.zig");

pub const PageRequest = public.PageRequest;
pub const Answered = public.Answered;

pub const hooks_max: u32 = 16;

/// One plugin's hook, as the server runs it: on the system's context, as the plugin.
pub const Hook = struct {
    plugin: []const u8,
    run: *const fn (ctx: *context.Ctx, request: *PageRequest) operation.Error!Answered,
};

/// Every hook in turn until one redirects or refuses. A hook that fails refuses the page with
/// 503: a hook may be what keeps visitors out, and a guard that could not decide never lets
/// anyone through. No later hook runs and the page is not drawn.
pub fn run_all(hooks: []const Hook, ctx: *context.Ctx, request: *PageRequest) void {
    std.debug.assert(hooks.len <= hooks_max);
    std.debug.assert(request.ending == .next);

    for (hooks) |hook| {
        const saved = ctx.plugin;

        ctx.plugin = hook.plugin;
        defer ctx.plugin = saved;

        // Dropped error: logged and answered as a refusal, never as the page.
        const answered = hook.run(ctx, request) catch |err| {
            std.log.warn("a request hook of {s} failed, the page refused: {t}", .{
                hook.plugin,
                err,
            });
            request.headers_len = 0;
            request.ending = .{
                .refuse = 503,
            };

            return;
        };

        if (answered.said == .ended) {
            return;
        }
    }
}

fn failing(ctx: *context.Ctx, request: *PageRequest) operation.Error!Answered {
    _ = ctx;
    request.set_header("x-from-failing", "yes");

    return error.OutOfMemory;
}

fn letting_in(ctx: *context.Ctx, request: *PageRequest) operation.Error!Answered {
    _ = ctx;

    return request.next();
}

fn header_none(source: *const anyopaque, name: []const u8) ?[]const u8 {
    _ = source;
    _ = name;

    return null;
}

test "a request hook that fails refuses the page, never lets the visitor through" {
    var ctx: context.Ctx = undefined;
    var request: PageRequest = .{
        .path_text = "/members/secret",
        .query_text = "",
        .header_of = header_none,
        .source = &ctx,
    };
    const hooks = [_]Hook{
        .{
            .plugin = "gate",
            .run = failing,
        },
        .{
            .plugin = "later",
            .run = letting_in,
        },
    };

    ctx.plugin = "";
    run_all(&hooks, &ctx, &request);

    try std.testing.expectEqual(@as(u16, 503), request.ending.refuse);
    try std.testing.expectEqual(@as(u32, 0), request.headers_len);
    try std.testing.expectEqualStrings("", ctx.plugin);
}
