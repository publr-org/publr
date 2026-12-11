//! An `ai.model` provider, as the agent calls it: its `complete` run here, in the agent's
//! own process with its own connection to the project, so a model taking its time never
//! holds up the server. The plugin calls out through `http.fetch`, which fills in its key.

const std = @import("std");
const server = @import("../../server.zig");
const registry = @import("../registry.zig");
const sdk = @import("../../sdk.zig");
const ai = @import("../../lib/ai.zig");
const sdk_ai = @import("../../publr/ai.zig");
const http_stream = @import("../../operations/http_stream.zig");
const Json = @import("../../publr/operation.zig").Json;

/// What a turn runs as: core's queued work (`ai.ask` starts it, answering at once), in the
/// agent's own process.
const turn_job = "publr.turn";

pub const PluginProvider = struct {
    application: *server.Server,
    io: std.Io,
    /// The provider's name in the `ai.model` contract.
    name: []const u8,
    /// The responses the plugin reads as streams, open across its calls.
    streams: http_stream.Streams = .{},
    /// Where the words go as the plugin streams them.
    progress: ?sdk.context.Progress = null,

    pub fn provider(plugin_provider: *PluginProvider) ai.Provider {
        std.debug.assert(plugin_provider.name.len > 0);

        return .{
            .context = plugin_provider,
            .complete_fn = complete,
        };
    }

    /// A web page as text, read through the provider's `read_page`.
    pub fn read(
        plugin_provider: *PluginProvider,
        arena: std.mem.Allocator,
        url: []const u8,
    ) ![]const u8 {
        std.debug.assert(url.len > 0);
        std.debug.assert(plugin_provider.name.len > 0);

        var ctx = plugin_provider.context_of(arena);
        const operation = try plugin_provider.part(&ctx, "read_page") orelse
            return "This provider does not read pages.";
        const In = struct {
            url: []const u8,
        };
        const Out = struct {
            status: u16,
            text: []const u8,
        };
        const out = registry.SDK.call_named(&ctx, operation, In, Out, .{
            .url = url,
        }) catch |err| {
            if (err == error.OutOfMemory) {
                return error.OutOfMemory;
            }

            const failure = if (ctx.failure) |found| found.message else @errorName(err);

            return std.fmt.allocPrint(arena, "Could not read it: {s}", .{failure});
        };

        if (out.status != 200) {
            const said = .{ out.status, out.text };

            return std.fmt.allocPrint(arena, "The page answered {d}.\n{s}", said);
        }

        return out.text;
    }

    /// Whether the provider says its models look at pictures; one written before pictures
    /// were does not say, and is sent none.
    pub fn reads_pictures(plugin_provider: *PluginProvider, arena: std.mem.Allocator) bool {
        std.debug.assert(plugin_provider.name.len > 0);

        var ctx = plugin_provider.context_of(arena);
        const operation = (plugin_provider.part(&ctx, "describe") catch return false) orelse
            return false;
        const Asked = struct {};
        const Said = struct {
            pictures: bool = false,
        };
        const said = registry.SDK.call_named(&ctx, operation, Asked, Said, .{}) catch
            return false;

        return said.pictures;
    }

    fn context_of(plugin_provider: *PluginProvider, arena: std.mem.Allocator) sdk.Ctx {
        const application = plugin_provider.application;

        std.debug.assert(plugin_provider.name.len > 0);

        var ctx = sdk.Ctx.init(
            &application.connection,
            plugin_provider.io,
            arena,
            &application.auth,
            .system,
            .{
                .now_ms = sdk.context.wall_clock_ms(plugin_provider.io),
            },
        );

        // The turn is queued work, never a request: the provider may call out.
        ctx.job = turn_job;
        ctx.sandboxed_plugins = application.sandboxed();
        ctx.plugin_states = &application.plugin_states;
        ctx.files = application.files_of();
        ctx.streams = &plugin_provider.streams;
        ctx.progress = plugin_provider.progress;

        return ctx;
    }

    /// The provider's operation for `name`, while it is on and has that part.
    fn part(plugin_provider: *PluginProvider, ctx: *sdk.Ctx, name: []const u8) !?[]const u8 {
        std.debug.assert(name.len > 0);

        const providers = @import("../../operations/ai/providers.zig");
        const found = try providers.registered(ctx, plugin_provider.name) orelse return null;

        return found.operation_of(name);
    }

    fn complete(
        context: *anyopaque,
        arena: std.mem.Allocator,
        request: ai.Request,
    ) ai.Error!ai.Response {
        const plugin_provider: *PluginProvider = @ptrCast(@alignCast(context));

        std.debug.assert(request.messages.len > 0);

        var ctx = plugin_provider.context_of(arena);

        const request_text = ai.request_json(arena, request) catch return error.OutOfMemory;
        const in: sdk_ai.Completion.In = .{
            .request = Json.from_text(arena, request_text) catch {
                return error.OutOfMemory;
            },
        };
        const operation = (plugin_provider.part(&ctx, "complete") catch |err| {
            return failure_of(&ctx, err);
        }) orelse return error.Unavailable;
        // The conversation reaches the provider as the value it is, once: never JSON nested
        // in JSON, and the answer comes back the same way.
        const Completion = sdk_ai.Completion;
        const out = registry.SDK.call_named(
            &ctx,
            operation,
            Completion.In,
            Completion.Out,
            in,
        ) catch |err| {
            return failure_of(&ctx, err);
        };
        const response_text = out.response.to_text(arena) catch return error.OutOfMemory;

        return ai.response_of(arena, response_text) catch error.InvalidResponse;
    }
};

/// A provider's refusal in the loop's words: a missing key, a refused one, a limit.
fn failure_of(ctx: *const sdk.Ctx, err: anyerror) ai.Error {
    std.debug.assert(ctx.now_ms >= 0);

    const failure = ctx.failure orelse {
        std.log.warn("provider: {t}", .{err});

        return if (err == error.OutOfMemory) error.OutOfMemory else error.Unavailable;
    };

    std.log.warn("provider: {s}: {s}", .{ failure.name, failure.message });

    if (std.mem.eql(u8, failure.name, "SecretMissing")) {
        return error.KeyMissing;
    }

    if (std.mem.eql(u8, failure.name, "KeyRejected")) {
        return error.KeyRejected;
    }

    if (std.mem.eql(u8, failure.name, "Limited")) {
        return error.Limited;
    }

    return error.Unavailable;
}
