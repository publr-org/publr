//! The commands installed plugins bring: flags read into JSON by the field shapes in the
//! plugin's manifest, the output printed as the other commands print theirs.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const sandboxed_plugin = @import("../../model/sandboxed_plugin.zig");
const cli = @import("../cli.zig");
const json_module = @import("../../lib/json.zig");
const model_decimal = @import("../../model/decimal.zig");

const Error = cli.Error;
const Field = sandboxed_plugin.Field;

/// Where flags come from: typed on a command line, where a yes-or-no flag alone says yes
/// and a name's `_` may be written `-`; or made from a query's or a form's pairs, each a
/// field's own name and its value.
pub const From = enum { command, pairs };

/// The flags read into JSON by the manifest's fields, refused with the words a compiled-in
/// operation's are.
pub fn parse(
    arena: std.mem.Allocator,
    found: sdk.sandboxed_plugins.Operation,
    args: []const []const u8,
    from: From,
    problem: *cli.Problem,
) Error![]const u8 {
    std.debug.assert(found.fields.len <= sdk.operation.fields_max);
    std.debug.assert(args.len <= cli.args_max);

    var object: std.json.ObjectMap = .empty;

    try fill(arena, found, args, from, problem, &object);

    return std.json.Stringify.valueAlloc(arena, std.json.Value{
        .object = object,
    }, .{}) catch {
        return error.OutOfMemory;
    };
}

/// The flags read into `object` by the manifest's fields, beside what it holds already (a
/// form's kept files); refused with the words a compiled-in operation's are.
pub fn fill(
    arena: std.mem.Allocator,
    found: sdk.sandboxed_plugins.Operation,
    args: []const []const u8,
    from: From,
    problem: *cli.Problem,
    object: *std.json.ObjectMap,
) Error!void {
    std.debug.assert(found.fields.len <= sdk.operation.fields_max);
    std.debug.assert(args.len <= cli.args_max);

    var index: u32 = 0;

    while (index < args.len) {
        const flag = args[index];

        if (!std.mem.startsWith(u8, flag, "--")) {
            problem.set("unexpected argument \"{s}\"", .{flag});
            return error.UnknownFlag;
        }

        const last = index + 1 == args.len;
        const known = field_named(found.fields, flag[2..], from);
        const alone = from == .command and known != null and is_bool(known.?) and
            (last or std.mem.startsWith(u8, args[index + 1], "--"));

        if (last and !alone) {
            problem.set("flag \"{s}\" needs a value", .{flag});
            return error.MissingValue;
        }

        const text = if (alone) "true" else args[index + 1];

        index += if (alone) 1 else 2;

        const field = known orelse {
            var takes: [sdk.operation.fields_max]cli.Taken = undefined;

            for (found.fields, 0..) |taken, field_index| {
                takes[field_index] = .{
                    .name = taken.name,
                    .names_one = taken.required and taken.shape == .string,
                };
            }

            problem.unknown_flag(flag, takes[0..found.fields.len], args);
            return error.UnknownFlag;
        };
        const value = value_of(arena, field, text) catch {
            problem.invalid_value(text, field.name, field.label);
            return error.Invalid;
        };

        const before = object.getPtr(field.name);

        // A list given again adds to the list, as a comma inside one value does.
        if (before != null and before.?.* == .array and is_word_list(field)) {
            try before.?.array.appendSlice(value.array.items);
        } else {
            try object.put(arena, field.name, value);
        }
    }

    for (found.fields) |field| {
        if (field.required and !object.contains(field.name)) {
            problem.set("missing required --{s} ({s})", .{ field.name, field.label });
            return error.Invalid;
        }
    }
}

fn field_named(fields: []const Field, name: []const u8, from: From) ?Field {
    std.debug.assert(fields.len <= sdk.operation.fields_max);

    for (fields) |field| {
        const named = switch (from) {
            .command => cli.flag_names(name, field.name),
            .pairs => std.mem.eql(u8, field.name, name),
        };

        if (named) {
            return field;
        }
    }

    return null;
}

/// Yes or no and nothing else: one that may be null too is given a value.
fn is_bool(field: Field) bool {
    std.debug.assert(field.name.len > 0);

    return field.shape == .boolean and !std.mem.endsWith(u8, field.label, "|null");
}

/// A list of texts or of a set's names: not one of records, nor one that may be null.
fn is_word_list(field: Field) bool {
    std.debug.assert(field.name.len > 0);

    return field.shape == .strings and std.mem.startsWith(u8, field.label, "list of ") and
        !std.mem.endsWith(u8, field.label, "|null");
}

fn value_of(arena: std.mem.Allocator, field: Field, text: []const u8) !std.json.Value {
    std.debug.assert(field.name.len > 0);
    std.debug.assert(text.len <= cli.value_len_max);

    if (field.values.len > 0 and std.mem.startsWith(u8, field.label, "list of ")) {
        for (try strings_of(arena, text)) |part| {
            try one_of(field.values, part);
        }
    } else if (field.values.len > 0 and !(is_null(field, text))) {
        try one_of(field.values, text);
    }

    if (is_null(field, text)) {
        return .null;
    }

    if (field.places) |places| {
        return .{
            .string = try decimal_of(arena, text, places),
        };
    }

    return switch (field.shape) {
        .string => .{
            .string = text,
        },
        .integer => .{
            .integer = try integer_of(field, text),
        },
        .number => .{
            .float = try std.fmt.parseFloat(f64, text),
        },
        .boolean => .{
            .bool = try parse_bool(text),
        },
        .strings => strings: {
            var list: std.json.Array = .init(arena);

            for (try strings_of(arena, text)) |part| {
                try list.append(.{
                    .string = part,
                });
            }

            break :strings .{
                .array = list,
            };
        },
        // Numbers go on as they were written: a decimal inside is read from its exact text.
        .json => try json_module.parse(std.json.Value, arena, text, .{
            .parse_numbers = false,
        }),
    };
}

/// A decimal as its exact text, given plain (`0.5`) or in quotes (`"0.5"`), as a
/// compiled-in operation reads it: never through a binary fraction.
fn decimal_of(arena: std.mem.Allocator, text: []const u8, places: u8) ![]const u8 {
    std.debug.assert(text.len <= cli.value_len_max);

    // The places come from the plugin's module.
    if (places > model_decimal.places_max) {
        return error.Invalid;
    }

    const read = try json_module.parse(std.json.Value, arena, text, .{
        .parse_numbers = false,
    });
    const written = switch (read) {
        .string, .number_string => |written| written,
        else => return error.Invalid,
    };

    _ = try model_decimal.units_of(written, places);

    return written;
}

/// A whole number its field's type holds: past `least` or `most` it is refused here, where
/// the field can be named, as the plugin's own reading would refuse it.
fn integer_of(field: Field, text: []const u8) !i64 {
    std.debug.assert(field.shape == .integer);
    std.debug.assert(text.len <= cli.value_len_max);

    const number = try std.fmt.parseInt(i64, text, 10);
    const below = if (field.least) |least| number < least else false;
    const above = if (field.most) |most| number > most else false;

    return if (below or above) error.Invalid else number;
}

/// A list of text as given: none for no text, a JSON array (`["a","b"]`), else
/// comma-separated (`a,b`), as a compiled-in operation reads it.
fn strings_of(arena: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    std.debug.assert(text.len <= cli.value_len_max);

    if (text.len == 0) {
        return &.{};
    }

    if (text[0] == '[') {
        return json_module.parse([]const []const u8, arena, text, .{});
    }

    var list: std.ArrayList([]const u8) = .empty;
    var parts = std.mem.splitScalar(u8, text, ',');

    while (parts.next()) |part| {
        try list.append(arena, part);
    }

    std.debug.assert(list.items.len > 0);

    return list.items;
}

/// An optional field given `null`, as a compiled-in operation reads it.
fn is_null(field: Field, text: []const u8) bool {
    std.debug.assert(field.name.len > 0);

    return std.mem.endsWith(u8, field.label, "|null") and std.mem.eql(u8, text, "null");
}

fn one_of(values: []const []const u8, text: []const u8) !void {
    std.debug.assert(values.len > 0);

    for (values) |value| {
        if (std.mem.eql(u8, value, text)) {
            return;
        }
    }

    return error.Invalid;
}

fn parse_bool(text: []const u8) !bool {
    std.debug.assert(text.len <= cli.value_len_max);

    if (std.mem.eql(u8, text, "true")) {
        return true;
    }

    if (std.mem.eql(u8, text, "false")) {
        return false;
    }

    return error.Invalid;
}

pub fn print_json(arena: std.mem.Allocator, text: []const u8, out: *std.Io.Writer) Error!void {
    std.debug.assert(text.len > 0);

    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch {
        return error.Invalid;
    };

    const options: std.json.Stringify.Options = .{
        .whitespace = .indent_2,
    };

    std.json.Stringify.value(value, options, out) catch return error.WriteFailed;
    out.writeByte('\n') catch return error.WriteFailed;
}

/// The `next` an answer names, when it answers a page at a time and there is a page after;
/// null otherwise.
pub fn next_of(arena: std.mem.Allocator, output: []const u8) ?[]const u8 {
    std.debug.assert(output.len > 0);

    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, output, .{}) catch {
        return null;
    };

    if (value != .object) {
        return null;
    }

    const next = value.object.get("next") orelse return null;

    return if (next == .string and next.string.len > 0) next.string else null;
}

/// The input as JSON with `after` set to `after`: the same call for the next page. Null
/// when the caller named a page itself, or the input is no object.
pub fn input_after(
    arena: std.mem.Allocator,
    input: []const u8,
    after: []const u8,
) Error!?[]const u8 {
    std.debug.assert(after.len > 0);

    var value = std.json.parseFromSliceLeaky(std.json.Value, arena, input, .{}) catch {
        return null;
    };

    if (value != .object) {
        return null;
    }

    if (value.object.get("after")) |given| {
        if (given != .string or given.string.len > 0) {
            return null;
        }
    }

    value.object.put(arena, "after", .{
        .string = after,
    }) catch return error.OutOfMemory;

    return std.json.Stringify.valueAlloc(arena, value, .{}) catch error.OutOfMemory;
}

pub fn print_help(found: sdk.sandboxed_plugins.Operation, out: *std.Io.Writer) Error!void {
    std.debug.assert(found.name.len > 0);
    std.debug.assert(found.help.len > 0);

    out.writeAll(found.help) catch return error.WriteFailed;
}

/// `publr <namespace> --help` for a namespace an installed plugin brings: its summary and
/// details, then its commands. False when no loaded plugin declares it.
pub fn print_namespace_help(
    sandboxed: *const sdk.sandboxed_plugins.SandboxedPlugins,
    namespace: []const u8,
    out: *std.Io.Writer,
) Error!bool {
    std.debug.assert(namespace.len > 0);

    for (sandboxed.manifests()) |manifest| {
        for (manifest.namespaces) |documented| {
            if (!std.mem.eql(u8, documented.name, namespace)) {
                continue;
            }

            out.print("Usage: publr {s} <verb> [--field value ...]\n\n{s}\n\n{s}\n", .{
                namespace,
                documented.summary,
                documented.details,
            }) catch return error.WriteFailed;
            try print_commands(manifest, namespace, out);

            return true;
        }
    }

    return false;
}

fn print_commands(
    manifest: sandboxed_plugin.Manifest,
    namespace: []const u8,
    out: *std.Io.Writer,
) Error!void {
    std.debug.assert(namespace.len > 0);
    std.debug.assert(manifest.name.len > 0);

    out.writeAll("\nCommands:\n\n") catch return error.WriteFailed;

    for (manifest.operations) |operation| {
        if (std.mem.eql(u8, sdk.operation.namespace(operation.name), namespace)) {
            out.print("  {s} {s:<20} {s}\n", .{
                namespace,
                sdk.operation.verb(operation.name),
                operation.description,
            }) catch return error.WriteFailed;
        }
    }

    out.print("\nRun `publr {s} <verb> --help` for the fields of a command.\n", .{namespace}) catch
        return error.WriteFailed;
}

test "flags become JSON by the field shapes; unknown and missing flags are named" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const found: sdk.sandboxed_plugins.Operation = .{
        .name = "greeter.greet",
        .kind = .write,
        .sandboxed_plugin = 0,
        .entry = 0,
        .fields = &.{
            .{
                .name = "note",
                .shape = .string,
                .required = true,
                .label = "text",
            },
            .{
                .name = "times",
                .shape = .integer,
                .required = false,
                .label = "integer",
            },
            .{
                .name = "tags",
                .shape = .strings,
                .required = false,
                .label = "list of text",
            },
        },
    };
    var problem: cli.Problem = .{};

    const flags = [_][]const u8{ "--note", "hi", "--times", "3", "--tags", "a,b" };
    const text = try parse(arena, found, &flags, .command, &problem);
    const expected = "{\"note\":\"hi\",\"times\":3,\"tags\":[\"a\",\"b\"]}";

    try std.testing.expectEqualStrings(expected, text);

    // A list of text given as a JSON array arrives as the same list.
    const as_json = [_][]const u8{ "--note", "hi", "--times", "3", "--tags", "[\"a\",\"b\"]" };

    const listed = try parse(arena, found, &as_json, .command, &problem);

    try std.testing.expectEqualStrings(expected, listed);
    try std.testing.expectError(error.Invalid, parse(arena, found, &.{}, .command, &problem));
    try std.testing.expectEqualStrings("missing required --note (text)", problem.text());
    const unknown = parse(arena, found, &.{ "--nope", "x" }, .command, &problem);

    try std.testing.expectError(error.UnknownFlag, unknown);

    const named = parse(arena, found, &.{ "--name", "x" }, .command, &problem);

    try std.testing.expectError(error.UnknownFlag, named);
    try std.testing.expectEqualStrings("unknown flag \"--name\"; use \"--note\" (this command " ++
        "takes --note, --times, --tags)", problem.text());
    const worded_number = parse(arena, found, &.{ "--times", "x" }, .command, &problem);

    try std.testing.expectError(error.Invalid, worded_number);
}

/// Greeter's `greet` with the number fields a test asks about.
const numbered: sdk.sandboxed_plugins.Operation = .{
    .name = "greeter.greet",
    .kind = .write,
    .sandboxed_plugin = 0,
    .entry = 0,
    .fields = &.{
        .{
            .name = "times",
            .shape = .integer,
            .required = false,
            .label = "integer",
            .least = 0,
            .most = 255,
        },
        .{
            .name = "pace",
            .shape = .json,
            .required = false,
            .label = "a decimal|null",
            .places = 1,
        },
    },
};

test "a decimal is given plain or in quotes and arrives as its exact text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problem: cli.Problem = .{};
    const cases = [_][2][]const u8{
        .{ "0.5", "{\"pace\":\"0.5\"}" },
        .{ "\"0.5\"", "{\"pace\":\"0.5\"}" },
        .{ "-2", "{\"pace\":\"-2\"}" },
        .{ "900719925474099.3", "{\"pace\":\"900719925474099.3\"}" },
        .{ "null", "{\"pace\":null}" },
    };

    for (cases) |case| {
        const args = [_][]const u8{ "--pace", case[0] };

        const read = try parse(arena, numbered, &args, .command, &problem);

        try std.testing.expectEqualStrings(case[1], read);
    }

    const refused = [_][]const u8{ "0.55", "\"0.55\"", "1e3", ".5", "abc", "true", "" };

    for (refused) |value| {
        const args = [_][]const u8{ "--pace", value };
        const said = try std.fmt.allocPrint(
            arena,
            "invalid value \"{s}\" for --pace (expected a decimal|null)",
            .{value},
        );

        const read = parse(arena, numbered, &args, .command, &problem);

        try std.testing.expectError(error.Invalid, read);
        try std.testing.expectEqualStrings(said, problem.text());
    }
}

test "a whole number past what its field holds is refused by name" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problem: cli.Problem = .{};

    for ([_][]const u8{ "0", "255" }) |value| {
        const args = [_][]const u8{ "--times", value };
        const want = try std.fmt.allocPrint(arena, "{{\"times\":{s}}}", .{value});

        const read = try parse(arena, numbered, &args, .command, &problem);

        try std.testing.expectEqualStrings(want, read);
    }

    for ([_][]const u8{ "-1", "256", "1.5" }) |value| {
        const args = [_][]const u8{ "--times", value };
        const said = try std.fmt.allocPrint(
            arena,
            "invalid value \"{s}\" for --times (expected integer)",
            .{value},
        );

        const read = parse(arena, numbered, &args, .command, &problem);

        try std.testing.expectError(error.Invalid, read);
        try std.testing.expectEqualStrings(said, problem.text());
    }
}

/// `greet` with the fields a command line may write in more than one way.
const worded: sdk.sandboxed_plugins.Operation = .{
    .name = "greeter.greet",
    .kind = .read,
    .sandboxed_plugin = 0,
    .entry = 0,
    .fields = &.{
        .{
            .name = "user_has_role",
            .shape = .strings,
            .required = false,
            .label = "list of text",
        },
        .{
            .name = "moods",
            .shape = .strings,
            .required = false,
            .label = "list of calm|loud",
            .values = &.{ "calm", "loud" },
        },
        .{
            .name = "loud",
            .shape = .boolean,
            .required = false,
            .label = "true|false",
        },
        .{
            .name = "sure",
            .shape = .boolean,
            .required = false,
            .label = "true|false|null",
        },
    },
};

const Case = struct {
    args: []const []const u8,
    /// The JSON they read as; null when they are refused.
    json: ?[]const u8,
};

fn expect_cases(from: From, cases: []const Case) !void {
    std.debug.assert(cases.len > 0);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problem: cli.Problem = .{};

    for (cases) |case| {
        const read = parse(arena, worded, case.args, from, &problem) catch |err| {
            if (err == error.OutOfMemory or case.json != null) {
                return err;
            }

            continue;
        };

        const want = case.json orelse return error.TestExpectedRefusal;

        try std.testing.expectEqualStrings(want, read);
    }
}

test "a list given again keeps every value" {
    try expect_cases(.command, &.{
        .{
            .args = &.{ "--user_has_role", "a", "--user_has_role", "b" },
            .json = "{\"user_has_role\":[\"a\",\"b\"]}",
        },
        .{
            .args = &.{ "--user_has_role", "a,b", "--user_has_role", "c" },
            .json = "{\"user_has_role\":[\"a\",\"b\",\"c\"]}",
        },
        .{
            .args = &.{ "--user_has_role", "[\"a,b\"]", "--user_has_role", "c" },
            .json = "{\"user_has_role\":[\"a,b\",\"c\"]}",
        },
        .{
            .args = &.{ "--user_has_role", "", "--user_has_role", "a" },
            .json = "{\"user_has_role\":[\"a\"]}",
        },
        .{
            .args = &.{ "--user_has_role", "" },
            .json = "{\"user_has_role\":[]}",
        },
        .{
            .args = &.{ "--moods", "calm", "--moods", "loud" },
            .json = "{\"moods\":[\"calm\",\"loud\"]}",
        },
        .{
            .args = &.{ "--moods", "calm", "--moods", "sad" },
            .json = null,
        },
    });
}

test "a yes-or-no flag alone says yes, unless it may be null" {
    try expect_cases(.command, &.{
        .{
            .args = &.{"--loud"},
            .json = "{\"loud\":true}",
        },
        .{
            .args = &.{ "--loud", "--moods", "calm" },
            .json = "{\"loud\":true,\"moods\":[\"calm\"]}",
        },
        .{
            .args = &.{ "--loud", "false", "--moods", "calm" },
            .json = "{\"loud\":false,\"moods\":[\"calm\"]}",
        },
        .{
            .args = &.{ "--loud", "maybe" },
            .json = null,
        },
        .{
            .args = &.{"--sure"},
            .json = null,
        },
        .{
            .args = &.{ "--sure", "--loud" },
            .json = null,
        },
    });
}

test "a field's _ may be written - on a command line" {
    try expect_cases(.command, &.{
        .{
            .args = &.{ "--user-has-role", "a" },
            .json = "{\"user_has_role\":[\"a\"]}",
        },
        .{
            .args = &.{ "--user-has-role", "a", "--user_has_role", "b" },
            .json = "{\"user_has_role\":[\"a\",\"b\"]}",
        },
        .{
            .args = &.{ "--user-has", "a" },
            .json = null,
        },
    });
}

test "a query's and a form's pairs are each a field's own name and its value" {
    try expect_cases(.pairs, &.{
        .{
            .args = &.{ "--user_has_role", "a", "--user_has_role", "b" },
            .json = "{\"user_has_role\":[\"a\",\"b\"]}",
        },
        .{
            .args = &.{ "--loud", "true" },
            .json = "{\"loud\":true}",
        },
        .{
            .args = &.{ "--loud", "" },
            .json = null,
        },
        .{
            .args = &.{ "--loud", "--moods", "--sure", "--loud" },
            .json = null,
        },
        .{
            .args = &.{ "--loud", "--loud" },
            .json = null,
        },
        .{
            .args = &.{ "--user-has-role", "a" },
            .json = null,
        },
    });
}
