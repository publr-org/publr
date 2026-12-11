//! The files an operation's input takes (`publr.Upload` fields) as core sees them: their
//! rules, whether its plugin is compiled in or installed, and the check that a file the input
//! names is one core kept for this very call, never one a caller picked.
const std = @import("std");
const Ctx = @import("context.zig").Ctx;
const operation = @import("operation.zig");
const upload = @import("../model/upload.zig");

const Error = operation.Error;
const Rule = upload.Rule;

/// The rules of the operation named `name`; empty when it takes no file or is unknown.
pub fn rules_of(comptime SDK: type, ctx: *const Ctx, name: []const u8) []const Rule {
    std.debug.assert(name.len > 0);
    std.debug.assert(ctx.now_ms >= 0);

    inline for (SDK.operations) |Operation| {
        if (comptime @hasDecl(Operation, "uploads")) {
            if (std.mem.eql(u8, Operation.name, name)) {
                return Operation.uploads;
            }
        }
    }

    const sandboxed = ctx.sandboxed_plugins orelse return &.{};
    const found = sandboxed.find(name) orelse return &.{};

    return found.uploads;
}

/// Refuses an input whose file field names a file core did not keep for this call: what a
/// JSON caller, a plain form or another plugin sends there is never taken as a file.
pub fn check(ctx: *Ctx, rules: []const Rule, input: []const u8) Error!void {
    std.debug.assert(rules.len > 0);
    std.debug.assert(ctx.uploads.len <= operation.problems_max);

    // JSON at the edge: the caller's input as `call_json` gets it from REST, the CLI or MCP.
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, input, .{}) catch {
        return error.Invalid;
    };

    return check_value(ctx, rules, parsed);
}

/// `check` on an input already read as a value: each file field names a file this request
/// kept, or nothing.
pub fn check_value(ctx: *Ctx, rules: []const Rule, parsed: std.json.Value) Error!void {
    std.debug.assert(rules.len > 0);
    std.debug.assert(ctx.uploads.len <= operation.problems_max);

    if (parsed != .object) {
        return error.Invalid;
    }

    for (rules) |rule| {
        const given = parsed.object.get(rule.field) orelse continue;

        if (given == .null) {
            continue;
        }

        if (!kept(ctx, given)) {
            const message = if (rule.sealed)
                "Send it with the form, which seals it in your browser."
            else
                "Send the file with the form.";

            return ctx.refuse(try problem(ctx, rule.field, message));
        }
    }
}

/// One problem beside `field`, in the call's arena.
pub fn problem(ctx: *Ctx, field: []const u8, message: []const u8) Error![]const operation.Problem {
    std.debug.assert(field.len > 0);
    std.debug.assert(message.len > 0);

    const problems = try ctx.arena.alloc(operation.Problem, 1);

    problems[0] = .{
        .field = field,
        .message = message,
    };

    return problems;
}

fn kept(ctx: *const Ctx, given: std.json.Value) bool {
    std.debug.assert(given != .null);

    if (given != .object) {
        return false;
    }

    const id = given.object.get("id") orelse return false;

    if (id != .string) {
        return false;
    }

    for (ctx.uploads) |own| {
        if (std.mem.eql(u8, own, id.string)) {
            return true;
        }
    }

    return false;
}
