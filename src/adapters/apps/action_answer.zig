//! Answers a call whose form brought files: the operation runs with the files kept for it,
//! named by their fields. A script (`Publr-Request: 1`, a `FormData` post) is answered in
//! JSON, problems by their fields; a plain form goes back to its page, or to its `redirect`.
const std = @import("std");
const http = @import("../../lib/http.zig");
const deps = @import("../../lib/deps.zig");
const sdk = @import("../../sdk.zig");
const registry = @import("../../server/registry.zig");
const store = @import("../../store.zig");
const rest_auth = @import("../rest/auth.zig");
const api = @import("api.zig");
const Sent = @import("action_files.zig").Sent;
const Target = @import("../../server/project.zig").Project.Target;

pub const Answering = struct {
    /// A script called: answered in JSON, not sent back to a page.
    json: bool = false,
    /// The app's index, for what the write changed; null from another site.
    index: ?*deps.Index = null,
};

pub fn answer(
    sdk_ctx: *sdk.Ctx,
    name: []const u8,
    request: *http.Request,
    response: *http.Response,
    target: Target,
    sent: *Sent,
    answering: Answering,
) anyerror!void {
    std.debug.assert(name.len > 0);
    std.debug.assert(sent.form.len <= http.Form.pairs_max);

    sdk_ctx.uploads = sent.uploads;

    const before = if (answering.index) |index| index.revision() catch null else null;
    const back = api.back_of(&sent.form, request, target);
    const output = run(sdk_ctx, name, sent) catch |err| {
        if (answering.json) {
            return rest_auth.respond_error(response, err, sdk_ctx);
        }

        // A plugin's refusal in its own words carries its own name: `?error=NotEnoughStock`.
        const own = if (err == error.Failed) sdk_ctx.failure else null;
        const shown = if (own) |failure| failure.name else @errorName(err);

        return response.redirect(.see_other, try api.with_error(sdk_ctx.arena, back, shown));
    };

    sent.kept = true;

    // A signed-in visitor's files are theirs to open again.
    if (sdk_ctx.caller.user_id()) |sender| {
        for (sent.uploads) |id| {
            try store.media.set_sender(sdk_ctx.db, id, sender);
        }
    }

    if (!answering.json) {
        return response.redirect(.see_other, back);
    }

    try rest_auth.rate_headers(response, sdk_ctx);

    if (answering.index) |index| {
        if (before) |revision| {
            try api.changed_header(response, index, sdk_ctx.arena, revision);
        }
    }

    return response.set_body(.ok, "application/json", output);
}

fn run(sdk_ctx: *sdk.Ctx, name: []const u8, sent: *const Sent) sdk.Error![]const u8 {
    std.debug.assert(name.len > 0);
    std.debug.assert(sent.uploads.len <= sdk.operation.problems_max);

    if (sent.refused.len > 0) {
        return sdk_ctx.refuse(sent.refused);
    }

    const input = api.input_of(sdk_ctx, name, &sent.form) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
    } orelse return error.Invalid;

    return registry.SDK.call_json(sdk_ctx, name, input);
}
