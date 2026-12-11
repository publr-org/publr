//! A call to `<mount>/_actions/` once its body is in: a JSON or plain form call answered as
//! ever; one with files has each file checked and kept (`media.take`, as the system) first,
//! its field then naming the kept file, and the operation runs with them. A record sealed in
//! the sender's browser comes as a file of its own (`<field>`, its title in `<field>.title`)
//! and is kept the same way (`record.take_sealed`). A file that does
//! not fit its rule refuses the call with the problem on its field; whatever the call kept is
//! removed again unless the operation succeeds.
const std = @import("std");
const http = @import("../../lib/http.zig");
const sdk = @import("../../sdk.zig");
const registry = @import("../../server/registry.zig");
const media = @import("../../operations/media.zig");
const record = @import("../../operations/record.zig");
const uploads = @import("../../sdk/uploads.zig");
const identity = @import("../rest/identity.zig");
const action_stream = @import("action_stream.zig");
const apps = @import("../apps.zig");

const Call = action_stream.Call;
const Form = http.Form;
const Problem = sdk.operation.Problem;
const Rule = @import("../../model.zig").upload.Rule;

/// What a form with files brought, for `api.call`: its fields, the files kept for it and
/// what was wrong with them.
pub const Sent = struct {
    /// Its text fields; until `action_answer.run` calls `api.call_form`, also each kept
    /// file's field naming it as JSON, for `api.input_of`.
    form: Form,
    /// Each kept file and sealed record, by the field it came in.
    files: []const Given = &.{},
    /// The kept files' and sealed records' ids.
    uploads: []const []const u8,
    /// Which of `uploads` are sealed records, not files.
    sealed: []const []const u8 = &.{},
    /// A file that did not fit its rule: the call is refused with these.
    refused: []const Problem = &.{},
    /// Set once the operation succeeded: its files stay.
    kept: bool = false,
};

/// A file or a sealed record core kept for one of a form's fields: what its operation takes
/// there, handed over as it is, never written as JSON.
pub const Given = struct {
    field: []const u8,
    kept: Kept,
};

pub const Kept = union(enum) {
    file: media.taken.Take.Out,
    sealed: record.TakeSealed.Out,

    pub fn id(kept: Kept) []const u8 {
        const own = switch (kept) {
            .file => |file| file.id,
            .sealed => |sealed| sealed.id,
        };

        std.debug.assert(own.len > 0);

        return own;
    }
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
        drop(call, ctx.arena, &sent);
    }
}

/// The call's fields and files: each file kept as its field's rule says, or its problem.
fn sent_of(call: *Call, text: []const u8, arena: std.mem.Allocator) !Sent {
    std.debug.assert(call.reader != null);
    std.debug.assert(call.ranges.items.len % 2 == 0);

    const texts: u32 = @intCast(call.ranges.items.len / 2);
    const pairs = try arena.alloc(Form.Pair, texts);
    const kept = try arena.alloc([]const u8, call.files_len);
    const given = try arena.alloc(Given, call.files_len);
    var problems: std.ArrayList(Problem) = .empty;
    var len: u32 = 0;
    var kept_len: u32 = 0;

    var system = identity.context(call.project, arena, .system);
    const rules = uploads.rules_of(registry.SDK, &system, call.name());
    var title_pairs: std.ArrayList(Form.Pair) = .empty;

    for (0..texts) |index| {
        const name = call.ranges.items[2 * index];
        const value = call.ranges.items[2 * index + 1];
        const pair: Form.Pair = .{
            .name = text[name[0]..name[1]],
            .value = text[value[0]..value[1]],
        };

        // A sealed record's title goes with it, not to the operation on its own.
        if (title_of_sealed(rules, pair.name) == null) {
            pairs[len] = pair;
            len += 1;
        } else {
            try title_pairs.append(arena, pair);
        }
    }

    const titles: Form = .{
        .pairs = title_pairs.items,
        .len = @intCast(title_pairs.items.len),
    };

    var sealed: std.ArrayList([]const u8) = .empty;

    for (call.files[0..call.files_len]) |*file| {
        if (!file.sent) {
            continue;
        }

        const rule = @import("../../model.zig").upload.rule_of(rules, file.field());

        const is_sealed = rule != null and rule.?.sealed;
        const value = kept_value(&system, call, file, is_sealed, &titles) catch |err| {
            try problems.appendSlice(arena, problems_of(&system, err, file.field()));
            continue;
        };

        kept[kept_len] = value.id();
        given[kept_len] = .{
            .field = file.field(),
            .kept = value,
        };
        kept_len += 1;

        if (is_sealed) {
            try sealed.append(arena, value.id());
        }
    }

    std.debug.assert(len <= pairs.len);

    return .{
        .form = .{
            .pairs = pairs,
            .len = len,
        },
        .files = given[0..kept_len],
        .uploads = kept[0..kept_len],
        .sealed = sealed.items,
        .refused = problems.items,
    };
}

/// The sealed record field whose title a text field named `<field>.title` is; null for any
/// other text field.
fn title_of_sealed(rules: []const Rule, name: []const u8) ?[]const u8 {
    std.debug.assert(name.len > 0);
    std.debug.assert(rules.len <= Form.pairs_max);

    const suffix = ".title";

    if (!std.mem.endsWith(u8, name, suffix)) {
        return null;
    }

    const field = name[0 .. name.len - suffix.len];

    for (rules) |rule| {
        if (rule.sealed and std.mem.eql(u8, rule.field, field)) {
            return field;
        }
    }

    return null;
}

/// A file or a sealed record kept, and what its field then holds for the operation.
fn kept_value(
    system: *sdk.Ctx,
    call: *const Call,
    file: *const action_stream.File,
    is_sealed: bool,
    titles: *const Form,
) !Kept {
    std.debug.assert(file.sent);
    std.debug.assert(titles.len <= Form.pairs_max);

    if (!is_sealed) {
        return .{
            .file = try take(system, call, file),
        };
    }

    if (file.too_large) {
        return error.TooLarge;
    }

    if (file.received == 0) {
        return error.Invalid;
    }

    const title_name = try std.fmt.allocPrint(system.arena, "{s}.title", .{file.field()});
    const taken = try registry.SDK.dispatch(system, record.TakeSealed, .{
        .operation = call.name(),
        .field = file.field(),
        .upload = &file.token,
        .title = titles.text(title_name) orelse "",
    });

    std.debug.assert(taken.id.len > 0);

    return .{
        .sealed = taken,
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

/// Removes the files and sealed records the call kept: its operation did not take them.
fn drop(call: *const Call, arena: std.mem.Allocator, sent: *const Sent) void {
    std.debug.assert(sent.uploads.len > 0);
    std.debug.assert(sent.uploads.len <= action_stream.files_max);

    var system = identity.context(call.project, arena, .system);
    var files: std.ArrayList([]const u8) = .empty;

    for (sent.uploads) |id| {
        const is_sealed = for (sent.sealed) |sealed_id| {
            if (std.mem.eql(u8, sealed_id, id)) break true;
        } else false;

        if (is_sealed) {
            _ = registry.SDK.dispatch(&system, record.Purge, .{
                .id = id,
            }) catch |err| {
                std.log.warn("sealed record not removed: {t}", .{err});
            };
        } else {
            files.append(arena, id) catch |err| {
                std.log.warn("visitor files not removed: {t}", .{err});
                return;
            };
        }
    }

    if (files.items.len == 0) {
        return;
    }

    _ = registry.SDK.dispatch(&system, media.Destroy, .{
        .ids = files.items,
    }) catch |err| {
        std.log.warn("visitor files not removed: {t}", .{err});
    };
}
