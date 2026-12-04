//! Every operation of core's, called by an administrator with its example and one input
//! moved to an edge: a text empty, not UTF-8, holding a NUL or a way up a folder, longer than
//! any name or id, or past 64 KiB; a list of one such text; a number at its largest or
//! smallest. Each call is answered or refused,
//! never an assertion: a caller's input is checked where it arrives.
const std = @import("std");
const sdk = @import("../sdk.zig");
const registry = @import("registry.zig");
const role = @import("../model/role.zig");

const SDK = registry.SDK;

/// What each text and list is set to, besides the empty one: past any name or id, and past
/// what an operation ever reads of one text.
const long_lengths = [_]u32{ 129, 1025, 4097, 70_000 };

/// Texts no name, id or address takes.
const odd_texts = [_][]const u8{ "", "\xff\xfe", "a\x00b", "../../x", " " };

/// Operations whose example reaches past the site (the binary itself, another server).
const skipped = [_][]const u8{
    "update.apply",
    "update.rollback",
    "update.check",
};

test "an administrator's input at an edge is answered or refused, never an assertion" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);

    try SDK.apply_schemas(system.db);
    try SDK.bootstrap(&system);

    const long = try std.testing.allocator.alloc(u8, long_lengths[long_lengths.len - 1]);
    defer std.testing.allocator.free(long);

    @memset(long, 'a');

    var texts: [odd_texts.len + long_lengths.len][]const u8 = undefined;

    @memcpy(texts[0..odd_texts.len], &odd_texts);

    for (long_lengths, odd_texts.len..) |length, index| {
        texts[index] = long[0..length];
    }

    var calls: u32 = 0;

    inline for (comptime called()) |index| {
        calls += call_edges(&harness, SDK.operations[index], &texts);
    }

    try std.testing.expect(calls > SDK.operations.len);
}

/// Where the operations called are in the registry, found once.
fn called() []const u32 {
    comptime {
        // Each operation's name compared with each skipped one, a few branches a byte.
        @setEvalBranchQuota(1000 + SDK.operations.len * skipped.len * 64 * 4);

        var found: []const u32 = &.{};

        for (SDK.operations, 0..) |Operation, index| {
            const skip = for (skipped) |one| {
                if (std.mem.eql(u8, one, Operation.name)) break true;
            } else false;

            if (!skip) {
                found = found ++ .{index};
            }
        }

        std.debug.assert(found.len + skipped.len == SDK.operations.len);

        return found;
    }
}

/// Each field of the example's input at each edge its type has, the rest as the example
/// gives them; answers how many calls were made.
fn call_edges(
    harness: *sdk.testing.Harness,
    comptime Operation: type,
    texts: []const []const u8,
) u32 {
    std.debug.assert(texts.len > 0);

    var calls: u32 = 0;

    const structure = @typeInfo(Operation.In).@"struct";

    inline for (structure.field_names, structure.field_types) |name, Field| {
        if (comptime is_text(Field)) {
            for (texts) |text| {
                var in = Operation.example;

                @field(in, name) = text;
                calls += call(harness, Operation, in);
            }
        } else if (comptime is_text_list(Field)) {
            for (texts) |text| {
                var in = Operation.example;
                const one: []const []const u8 = &.{text};

                @field(in, name) = one;
                calls += call(harness, Operation, in);
            }
        } else if (comptime integer_of(Field)) |Integer| {
            for ([_]Integer{ std.math.maxInt(Integer), std.math.minInt(Integer) }) |number| {
                var in = Operation.example;

                @field(in, name) = number;
                calls += call(harness, Operation, in);
            }
        }
    }

    std.debug.assert(calls <= 64 * texts.len);

    return calls;
}

fn is_text(comptime Field: type) bool {
    return Field == []const u8 or Field == ?[]const u8;
}

fn is_text_list(comptime Field: type) bool {
    return Field == []const []const u8 or Field == ?[]const []const u8;
}

fn integer_of(comptime Field: type) ?type {
    const optional = @typeInfo(Field) == .optional;
    const Inner = if (optional) @typeInfo(Field).optional.child else Field;

    return if (@typeInfo(Inner) == .int) Inner else null;
}

/// One call by an administrator in memory of its own. Any answer or refusal will do: only an
/// assertion, which ends the process, fails.
fn call(harness: *sdk.testing.Harness, comptime Operation: type, in: Operation.In) u32 {
    harness.fixed.reset();

    var admin = harness.ctx(.{
        .user = .{
            .id = "u_edge",
            .roles = &.{role.admin},
        },
    });

    std.debug.assert(admin.caller == .user);

    if (SDK.dispatch(&admin, Operation, in)) |_| {
        return 1;
    } else |_| {
        return 1;
    }
}
