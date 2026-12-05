//! A call to `<mount>/_actions/` once its body is in: a JSON or plain form call answered as
//! ever; one with files has each file checked and kept (`media.take`, as the system) first,
//! its field then naming the kept file, and the operation runs with them. A file that does
//! not fit its rule refuses the call with the problem on its field; whatever the call kept is
//! removed again unless the operation succeeds.
const std = @import("std");
const http = @import("../../lib/http.zig");
const sdk = @import("../../sdk.zig");
const registry = @import("../../server/registry.zig");
const media = @import("../../operations/media.zig");
const identity = @import("../rest/identity.zig");
const action_stream = @import("action_stream.zig");
const apps = @import("../apps.zig");

const Call = action_stream.Call;
const Form = http.Form;
const Problem = sdk.operation.Problem;

/// What a form with files brought, for `api.call`: its fields, the files kept for it and
/// what was wrong with them.
pub const Sent = struct {
    /// Its text fields, and each kept file's field naming it as JSON.
    form: Form,
    /// The kept files' records.
    uploads: []const []const u8,
    /// A file that did not fit its rule: the call is refused with these.
    refused: []const Problem = &.{},
    /// Set once the operation succeeded: its files stay.
    kept: bool = false,
};

pub fn answer(call: *Call, response: *http.Response, ctx: *http.Context) anyerror!void {
    std.debug.assert(call.head_len > 0);
    std.debug.assert(call.files_len <= action_stream.files_max);

    // The answer is written after the call is given back: whatever it points at (a
    // `redirect` field, the referer) lives in the request's arena.
    const head = try ctx.arena.dupe(u8, call.head());
    const text = try ctx.arena.dupe(u8, call.text.items);
    var parsed = try http.parse(head);

    parsed.complete.peer = call.peer;

    var request: http.Request = .{
        .inner = &parsed.complete,
        .body = if (call.reader == null) text else "",
    };

    if (call.reader == null) {
        return apps.dispatch_sent(&request, response, ctx, null);
    }

    var sent = try sent_of(call, text, ctx.arena);

    try apps.dispatch_sent(&request, response, ctx, &sent);

    if (!sent.kept and sent.uploads.len > 0) {
        drop(call, ctx.arena, sent.uploads);
    }
}

/// The call's fields and files: each file kept as its field's rule says, or its problem.
fn sent_of(call: *Call, text: []const u8, arena: std.mem.Allocator) !Sent {
    std.debug.assert(call.reader != null);
    std.debug.assert(call.ranges.items.len % 2 == 0);

    const texts: u32 = @intCast(call.ranges.items.len / 2);
    const pairs = try arena.alloc(Form.Pair, texts + call.files_len);
    const kept = try arena.alloc([]const u8, call.files_len);
    var problems: std.ArrayList(Problem) = .empty;
    var len: u32 = 0;
    var kept_len: u32 = 0;

    for (0..texts) |index| {
        const name = call.ranges.items[2 * index];
        const value = call.ranges.items[2 * index + 1];

        pairs[len] = .{
            .name = text[name[0]..name[1]],
            .value = text[value[0]..value[1]],
        };
        len += 1;
    }

    var system = identity.context(call.project, arena, .system);

    for (call.files[0..call.files_len]) |*file| {
        if (!file.sent) {
            continue;
        }

        const taken = take(&system, call, file) catch |err| {
            try problems.appendSlice(arena, problems_of(&system, err, file.field()));
            continue;
        };

        kept[kept_len] = taken.id;
        kept_len += 1;
        pairs[len] = .{
            .name = file.field(),
            .value = try sdk.stringify(arena, taken),
        };
        len += 1;
    }

    return .{
        .form = .{
            .pairs = pairs,
            .len = len,
        },
        .uploads = kept[0..kept_len],
        .refused = problems.items,
    };
}

fn take(
    system: *sdk.Ctx,
    call: *const Call,
    file: *const action_stream.File,
) !media.taken.Take.Out {
    std.debug.assert(file.sent);
    std.debug.assert(call.name_len > 0);

    if (file.too_large) {
        return error.TooLarge;
    }

    if (file.filename_len == 0 or file.received == 0) {
        return error.Invalid;
    }

    return registry.SDK.dispatch(system, media.taken.Take, .{
        .operation = call.name(),
        .field = file.field(),
        .upload = &file.token,
        .filename = file.filename(),
    });
}

/// What to tell the visitor of a file that was not kept, beside its field.
fn problems_of(system: *const sdk.Ctx, err: anyerror, field: []const u8) []const Problem {
    std.debug.assert(field.len > 0);
    std.debug.assert(@intFromError(err) != 0);

    if (err == error.Invalid and system.problems.len > 0) {
        return system.problems;
    }

    const message = switch (err) {
        error.TooLarge => "The file is too large; send a smaller one.",
        error.Invalid => "The file could not be read; send it again.",
        else => "The file could not be kept; send it again.",
    };
    const one = system.arena.alloc(Problem, 1) catch return &.{};

    one[0] = .{
        .field = field,
        .message = message,
    };

    return one;
}

/// Removes the files the call kept: its operation did not take them.
fn drop(call: *const Call, arena: std.mem.Allocator, kept: []const []const u8) void {
    std.debug.assert(kept.len > 0);
    std.debug.assert(kept.len <= action_stream.files_max);

    var system = identity.context(call.project, arena, .system);

    _ = registry.SDK.dispatch(&system, media.Destroy, .{
        .ids = kept,
    }) catch |err| {
        std.log.warn("visitor files not removed: {t}", .{err});
    };
}
