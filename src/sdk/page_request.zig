//! Request hooks as the server runs them: each plugin's `publr.hook.request`, on the system's
//! context as the plugin, over what `publr/page_request.zig` says a hook reads and sets.
const std = @import("std");
const public = @import("../publr/page_request.zig");
const context = @import("context.zig");
const operation = @import("operation.zig");

pub const PageRequest = public.PageRequest;
pub const Choice = public.Choice;
pub const Cookie = public.Cookie;
pub const owned_by = public.owned_by;

pub const hooks_max: u32 = 16;

/// One plugin's hook, as the server runs it: on the system's context, as the plugin.
pub const Hook = struct {
    plugin: []const u8,
    run: *const fn (ctx: *context.Ctx, request: *PageRequest) operation.Error!void,
};

/// Every hook in turn, each as its plugin. A hook that fails is logged and leaves nothing
/// behind: what it chose and set is taken back, and the page is read as if it had not run.
/// A hook decides only how the page is read, never whether it opens, so a failure here
/// cannot let anyone in; who may open a page is a path gate, which fails closed.
pub fn run_all(hooks: []const Hook, ctx: *context.Ctx, request: *PageRequest) void {
    std.debug.assert(hooks.len <= hooks_max);

    for (hooks) |hook| {
        run_one(hook, ctx, request);
    }
}

/// One hook, as its plugin: undone when it fails.
pub fn run_one(hook: Hook, ctx: *context.Ctx, request: *PageRequest) void {
    const saved = ctx.plugin;
    const chosen_len = request.chosen_len;
    const cookies_len = request.cookies_len;

    std.debug.assert(hook.plugin.len > 0);

    ctx.plugin = hook.plugin;
    request.plugin = hook.plugin;
    defer ctx.plugin = saved;
    defer request.plugin = "";

    // Dropped error: logged, and the hook's choices and cookies taken back.
    hook.run(ctx, request) catch |err| {
        std.log.warn("a request hook of {s} failed, left out of the page: {t}", .{
            hook.plugin,
            err,
        });
        request.undo_to(chosen_len, cookies_len);
    };
}

fn failing(ctx: *context.Ctx, request: *PageRequest) operation.Error!void {
    std.debug.assert(request.plugin.len > 0);
    _ = ctx;
    request.choose("gate-variation", "b");
    try request.set_cookie("gate", "kept", 60);

    return error.OutOfMemory;
}

fn choosing(ctx: *context.Ctx, request: *PageRequest) operation.Error!void {
    std.debug.assert(request.plugin.len > 0);
    _ = ctx;
    request.choose("later-variation", "b");
}

fn header_none(source: *const anyopaque, name: []const u8) ?[]const u8 {
    _ = source;
    _ = name;

    return null;
}

test "a request hook that fails leaves nothing behind; the next one still runs" {
    // What it refuses or fails is said on the log, as expected here.
    std.testing.log_level = .err;

    var ctx: context.Ctx = undefined;
    var request: PageRequest = .{
        .path_text = "/members/secret",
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
            .run = choosing,
        },
    };

    ctx.plugin = "";
    run_all(&hooks, &ctx, &request);

    try std.testing.expectEqual(@as(u32, 0), request.cookies_len);
    try std.testing.expectEqual(@as(u32, 1), request.chosen_len);
    try std.testing.expectEqualStrings("later", request.chosen_list()[0].plugin);
    try std.testing.expectEqualStrings("", ctx.plugin);
}
