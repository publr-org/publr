const std = @import("std");
const operation = @import("operation.zig");
const authorize = @import("authorize.zig");
const example_json = @import("help/example_json.zig");
const wrap = @import("help/wrap.zig");

pub const Error = error{WriteFailed};

const text_len_max: u32 = 64 << 10;

/// `publr <namespace> <verb> --help`: what it does, its fields and output, how it fails,
/// an example to paste. The same text whether the operation is compiled in or installed.
pub fn command(comptime Operation: type, out: *std.Io.Writer) Error!void {
    @setEvalBranchQuota(100_000);

    const namespace = comptime operation.namespace(Operation.name);
    const verb = comptime operation.verb(Operation.name);
    const fields = @typeInfo(Operation.In).@"struct".field_names;
    const signature = if (fields.len == 0) "" else " [--field value ...]";

    comptime std.debug.assert(namespace.len > 0);
    comptime std.debug.assert(verb.len > 0);

    out.print("Usage: publr {s} {s}{s}\n\n{s}\n", .{
        namespace,
        verb,
        signature,
        Operation.description,
    }) catch return error.WriteFailed;

    if (comptime operation.deprecation(Operation) != null) {
        out.print("\nDeprecated: {s}.\n", .{comptime operation.deprecation_text(Operation)}) catch
            return error.WriteFailed;
    }

    if (@hasDecl(Operation, "details")) {
        out.print("\n{s}\n", .{Operation.details}) catch return error.WriteFailed;
    }

    if (fields.len > 0) {
        out.writeAll("\nFields:\n") catch return error.WriteFailed;
        try print_field_docs(Operation, Operation.In, "field_docs", true, out);
    }

    out.writeAll("\nOutput:\n") catch return error.WriteFailed;
    try print_field_docs(Operation, Operation.Out, "output_docs", false, out);
    try print_failures(Operation, out);
    try print_rules(Operation, out);
    try print_example(Operation, out);
}

/// What `.validate` checks and who may call, in the plugin's words where it wrote them.
fn print_rules(comptime Operation: type, out: *std.Io.Writer) Error!void {
    const checked = @hasDecl(Operation, "checked") and Operation.checked.len > 0;
    const who = @hasDecl(Operation, "who_may_call");

    comptime std.debug.assert(Operation.name.len > 0);

    if (checked or who) {
        out.writeAll("\n") catch return error.WriteFailed;
    }

    if (checked) {
        out.print("Checked: {s}\n", .{Operation.checked}) catch return error.WriteFailed;
    }

    if (who) {
        out.print("Who may call it: {s}\n", .{Operation.who_may_call}) catch
            return error.WriteFailed;
    }
}

/// The failures the operation declares beyond the core's errors, as REST names them.
fn print_failures(comptime Operation: type, out: *std.Io.Writer) Error!void {
    const failures = comptime @import("../publr/plugin/words.zig").failures_of(Operation);

    comptime std.debug.assert(failures.len <= operation.problems_max);

    if (failures.len == 0) {
        return;
    }

    out.writeAll("\nFails with:\n") catch return error.WriteFailed;

    for (failures) |failure| {
        out.print("\n  {s} ({d})  {s}\n", .{
            failure.name,
            failure.status,
            failure.message,
        }) catch return error.WriteFailed;
    }
}

fn print_field_docs(
    comptime Operation: type,
    comptime Shape: type,
    comptime docs_name: []const u8,
    comptime is_input: bool,
    out: *std.Io.Writer,
) Error!void {
    comptime std.debug.assert(docs_name.len > 0);
    comptime std.debug.assert(@typeInfo(Shape) == .@"struct");

    inline for (
        comptime std.meta.fieldNames(Shape),
        comptime std.meta.fieldTypes(Shape),
        @typeInfo(Shape).@"struct".field_attrs,
    ) |field_name, FieldType, field_attrs| {
        const doc = comptime operation.field_doc(Operation, docs_name, field_name);
        const prefix = if (is_input) "--" else "";
        const presence = comptime if (!is_input)
            ""
        else if (field_attrs.defaultValue(FieldType) == null)
            "  (required)"
        else
            "  (optional)";

        const lead = "  " ++ prefix ++ field_name ++ "  ";

        out.writeAll("\n" ++ lead) catch return error.WriteFailed;
        try wrap.print_wrapped(lead.len, comptime type_label(FieldType) ++ presence, out);

        if (doc.len > 0) {
            out.writeAll(wrap.wrap_indent) catch return error.WriteFailed;
            try wrap.print_wrapped(wrap.wrap_indent.len, doc, out);
        }
    }
}

fn print_example(comptime Operation: type, out: *std.Io.Writer) Error!void {
    @setEvalBranchQuota(100_000);

    const namespace = comptime operation.namespace(Operation.name);
    const verb = comptime operation.verb(Operation.name);
    const signed_in = @hasDecl(Operation, "example_signed_in") and Operation.example_signed_in;
    const declared_open = !signed_in and @hasDecl(Operation, "open") and Operation.open;
    const anonymous_ok = !signed_in and (declared_open or
        (Operation.kind == .read and authorize.is_public_read_namespace(Operation.name)));
    const operator = @hasDecl(Operation, "operator_only") and Operation.operator_only;
    const as: []const u8 = if (operator)
        "--as-admin "
    else if (anonymous_ok)
        ""
    else
        "--as ada@example.com ";

    comptime std.debug.assert(namespace.len > 0);
    comptime std.debug.assert(verb.len > 0);

    out.print("\nExample:\n\n  $ publr {s}{s} {s}", .{ as, namespace, verb }) catch
        return error.WriteFailed;

    inline for (
        comptime std.meta.fieldNames(Operation.In),
        comptime std.meta.fieldTypes(Operation.In),
        @typeInfo(Operation.In).@"struct".field_attrs,
    ) |field_name, FieldType, field_attrs| {
        const value = @field(Operation.example, field_name);
        const is_default = comptime blk: {
            const default = field_attrs.defaultValue(FieldType) orelse break :blk false;
            break :blk std.meta.eql(default, value);
        };

        // Decided as it builds: an empty list's printing is never compiled.
        if (comptime !is_default and !is_null(value)) {
            out.print(" --{s} ", .{field_name}) catch return error.WriteFailed;
            try print_example_value(value, out);
        }
    }

    out.writeAll("\n") catch return error.WriteFailed;

    var buffer: [8 << 10]u8 = undefined;
    var json: std.Io.Writer = .fixed(&buffer);
    const options: std.json.Stringify.Options = .{
        .whitespace = .indent_2,
    };

    // JSON at the edge: the example answer printed in the command line's help.
    std.json.Stringify.value(Operation.example_out, options, &json) catch
        return error.WriteFailed;

    var lines = std.mem.splitScalar(u8, json.buffered(), '\n');

    while (lines.next()) |line| {
        out.print("  {s}\n", .{line}) catch return error.WriteFailed;
    }
}

/// A value as you would type it: JSON and anything with a space or a quote in it
/// goes on one line inside single quotes, so the printed line can be pasted; text
/// with an apostrophe (`Ada's App`) goes inside double quotes instead. An example
/// with both an apostrophe and a character double quotes would expand is refused.
fn print_example_text(text: []const u8, out: *std.Io.Writer) Error!void {
    std.debug.assert(text.len <= text_len_max);

    if (std.mem.indexOfScalar(u8, text, '\'') != null) {
        std.debug.assert(std.mem.indexOfAny(u8, text, "\"$`\\\n") == null);

        out.print("\"{s}\"", .{text}) catch return error.WriteFailed;

        return;
    }

    if (std.mem.indexOfAny(u8, text, " \"\n") == null) {
        out.writeAll(text) catch return error.WriteFailed;

        return;
    }

    out.writeAll("'") catch return error.WriteFailed;

    var lines = std.mem.splitScalar(u8, text, '\n');

    while (lines.next()) |line| {
        out.writeAll(line) catch return error.WriteFailed;
    }

    out.writeAll("'") catch return error.WriteFailed;
}

/// A list as you would type it: its items with commas between, no spaces.
fn print_example_list(comptime items: anytype, out: *std.Io.Writer) Error!void {
    comptime std.debug.assert(items.len <= 64);
    comptime std.debug.assert(items.len > 0);

    inline for (items, 0..) |item, index| {
        if (index > 0) {
            out.writeAll(",") catch return error.WriteFailed;
        }

        try print_example_value(item, out);
    }
}

/// A value as it is typed after its flag: a record named by its id alone, never JSON-quoted.
pub fn print_example_value(comptime value: anytype, out: *std.Io.Writer) Error!void {
    const Value = @TypeOf(value);

    comptime std.debug.assert(@typeInfo(Value) != .void);

    switch (@typeInfo(Value)) {
        .bool => out.writeAll(if (value) "true" else "false") catch return error.WriteFailed,
        .int, .float => out.print("{d}", .{value}) catch return error.WriteFailed,
        .@"enum" => out.writeAll(@tagName(value)) catch return error.WriteFailed,
        .optional => try print_example_value(value.?, out),
        .pointer => |pointer| if (pointer.child == u8)
            try print_example_text(value, out)
        else if (comptime listable(pointer.child))
            try print_example_list(value, out)
        else
            try print_example_json(value, out),
        .@"struct" => if (comptime @hasDecl(Value, "reference"))
            try print_example_text(value.id, out)
        else
            try print_example_json(value, out),
        .@"union" => try print_example_json(value, out),
        else => @compileError("example value: unsupported"),
    }
}

/// JSON on one line inside single quotes: a value whose text holds line breaks (a JSON field
/// handed over as written) is printed without them, so the line can be pasted.
fn print_example_json(comptime value: anytype, out: *std.Io.Writer) Error!void {
    std.debug.assert(out.buffer.len > 0 or out.end == 0);

    var buffer: [text_len_max]u8 = undefined;
    var json: std.Io.Writer = .fixed(&buffer);
    var stringify: std.json.Stringify = .{
        .writer = &json,
    };

    try example_json.write_set(value, &stringify);

    var lines = std.mem.splitScalar(u8, json.buffered(), '\n');

    out.writeAll("'") catch return error.WriteFailed;

    while (lines.next()) |line| {
        out.writeAll(line) catch return error.WriteFailed;
    }

    out.writeAll("'") catch return error.WriteFailed;
}

/// Whether a list of it is written comma-separated (`a,b`): text and names. Any other list,
/// as any structure, is written as JSON.
pub fn listable(comptime Value: type) bool {
    comptime std.debug.assert(@typeInfo(Value) != .@"fn");

    return switch (@typeInfo(Value)) {
        .@"enum" => true,
        .pointer => |pointer| pointer.child == u8,
        else => false,
    };
}

fn is_null(value: anytype) bool {
    const Value = @TypeOf(value);

    comptime std.debug.assert(@typeInfo(Value) != .void);

    return switch (@typeInfo(Value)) {
        .optional => value == null or is_null(value.?),
        // An empty list is typed by leaving the flag out.
        .pointer => |pointer| switch (pointer.size) {
            .slice => pointer.child != u8 and value.len == 0,
            else => false,
        },
        else => false,
    };
}

pub fn type_label(comptime Type: type) []const u8 {
    return type_label_depth(Type, 0);
}

fn type_label_depth(comptime Type: type, comptime depth: u32) []const u8 {
    @setEvalBranchQuota(100_000);

    if (depth > 3) {
        return "object";
    }

    const label: []const u8 = comptime switch (@typeInfo(Type)) {
        .bool => "true|false",
        .int => "integer",
        .float => "number",
        .@"enum" => |info| blk: {
            var joined: []const u8 = "";

            for (info.field_names, 0..) |field_name, index| {
                joined = joined ++ (if (index == 0) "" else "|") ++ field_name;
            }

            break :blk joined;
        },
        .optional => |optional| type_label_depth(optional.child, depth + 1) ++ "|null",
        .pointer => |pointer| if (pointer.child == u8)
            "text"
        else
            "list of " ++ type_label_depth(pointer.child, depth + 1),
        .@"struct" => |info| if (Type == @import("dimension_input.zig").Dimensions)
            "a code per dimension"
        else if (@hasDecl(Type, "json_label"))
            Type.json_label
        else if (@import("../model/contract.zig").is_json_map(Type))
            "an object by key (money as `{ \"PLN\": 12300 }`)"
        else if (@hasDecl(Type, "handle"))
            "id of " ++ Type.handle
        else if (@hasDecl(Type, "reference"))
            "id of any record"
        else blk: {
            var joined: []const u8 = "{ ";

            for (info.field_names, info.field_types, 0..) |field_name, FieldType, index| {
                const separator = if (index == 0) "" else ", ";
                joined = joined ++ separator ++ field_name ++ ": " ++ type_label_depth(
                    FieldType,
                    depth + 1,
                );
            }

            break :blk joined ++ " }";
        },
        else => "value",
    };

    comptime std.debug.assert(label.len > 0);
    comptime std.debug.assert(label.len < 4096);

    return label;
}

test "an example value prints the way a shell reads it, apostrophes inside double quotes" {
    var buffer: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);

    try print_example_text("plain", &out);
    try out.writeByte(' ');
    try print_example_text("two words", &out);
    try out.writeByte(' ');
    try print_example_text("Ada's App", &out);
    try std.testing.expectEqualStrings("plain 'two words' \"Ada's App\"", out.buffered());
}

test {
    _ = example_json;
    _ = wrap;
    _ = @import("help/tests.zig");
}

test "an empty list in an example is typed by leaving its flag out" {
    const none: []const []const u8 = &.{};
    const maybe_none: ?[]const []const u8 = &.{};

    try std.testing.expect(is_null(none));
    try std.testing.expect(is_null(maybe_none));
    try std.testing.expect(!is_null(@as([]const []const u8, &.{"a"})));
}
