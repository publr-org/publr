//! An operation's `.fields`: the rule of each `publr.Upload` and `publr.Sealed` field of its
//! input, checked when the plugin is built. Every such field has one; each names the plugin's
//! type the file or the sealed record is kept as and may narrow what it takes (`.accept`, a
//! file's only) and how large (`.max_size`).
const std = @import("std");
const upload = @import("../model/upload.zig");

const Rule = upload.Rule;
const rule_options = [_][]const u8{ "type", "accept", "max_size" };

/// The rules `options.fields` gives the `publr.Upload` fields of `Input`; a field without
/// one, a rule for no such field or a rule out of bounds does not build.
pub fn rules_of(
    comptime name: []const u8,
    comptime Input: type,
    comptime options: anytype,
) []const Rule {
    comptime {
        const given = @hasField(@TypeOf(options), "fields");
        var rules: []const Rule = &.{};

        for (std.meta.fieldNames(Input)) |field| {
            const sealed = is_sealed(@FieldType(Input, field));

            if (!is_upload(@FieldType(Input, field)) and !sealed) {
                continue;
            }

            if (!given or !@hasField(@TypeOf(options.fields), field)) {
                const what = if (sealed) "record sealed end to end" else "file";
                const type_word = if (sealed) "record type" else "media type";

                @compileError("operation " ++ name ++ ": `" ++ field ++ "` takes a " ++
                    what ++ "; give its rule in `.fields = .{ ." ++ field ++
                    " = .{ .type = \"<plugin>.<" ++ type_word ++ ">\" } }`");
            }

            const given_rule = @field(options.fields, field);

            rules = rules ++ &[_]Rule{if (sealed)
                sealed_rule_of(name, field, given_rule)
            else
                rule_of(name, field, given_rule)};
        }

        if (given) {
            for (std.meta.fieldNames(@TypeOf(options.fields))) |field| {
                const held = @hasField(Input, field);
                const known = held and (is_upload(@FieldType(Input, field)) or
                    is_sealed(@FieldType(Input, field)));

                if (!known) {
                    @compileError("operation " ++ name ++ ": `.fields` names `" ++ field ++
                        "`, which is no `publr.Upload` or `publr.Sealed` field of its input");
                }
            }
        }

        if (rules.len > 0 and options.kind != .write) {
            @compileError("operation " ++ name ++ ": an operation taking a file or a " ++
                "sealed record is `.kind = .write`");
        }

        return rules;
    }
}

/// Whether a field of an input takes a file: `publr.Upload`, or `?publr.Upload` when the
/// file is optional.
pub fn is_upload(comptime Field: type) bool {
    comptime {
        std.debug.assert(@sizeOf(upload.Upload) > 0);

        return switch (@typeInfo(Field)) {
            .optional => |optional| optional.child == upload.Upload,
            else => Field == upload.Upload,
        };
    }
}

/// Whether a field of an input takes a record sealed in the sender's browser:
/// `publr.Sealed`, or `?publr.Sealed` when it is optional.
pub fn is_sealed(comptime Field: type) bool {
    comptime {
        std.debug.assert(@sizeOf(upload.Sealed) > 0);

        return switch (@typeInfo(Field)) {
            .optional => |optional| optional.child == upload.Sealed,
            else => Field == upload.Sealed,
        };
    }
}

fn sealed_rule_of(
    comptime name: []const u8,
    comptime field: []const u8,
    comptime given: anytype,
) Rule {
    comptime {
        const Given = @TypeOf(given);
        const at = "operation " ++ name ++ ": `.fields." ++ field ++ "`";

        for (std.meta.fieldNames(Given)) |option| {
            const known = std.mem.eql(u8, option, "type") or std.mem.eql(u8, option, "max_size");

            if (!known) {
                @compileError(at ++ " has no option `" ++ option ++ "`; a sealed record's " ++
                    "rule takes `.type` and `.max_size`");
            }
        }

        if (!@hasField(Given, "type") or given.type.len == 0) {
            @compileError(at ++ " needs `.type`: the plugin's own record type in a vault " ++
                "that is end to end (`publr.record.define(..., .{ .vault })`)");
        }

        const sized = @hasField(Given, "max_size");
        const max_size: u64 = if (sized) given.max_size else upload.sealed_bytes_default;

        if (max_size == 0 or max_size > upload.sealed_bytes_max) {
            @compileError(at ++ ": `.max_size` is from 1 byte to 1 MiB (`1 << 20`)");
        }

        return .{
            .field = field,
            .type = given.type,
            .max_size = max_size,
            .sealed = true,
        };
    }
}

fn rule_of(
    comptime name: []const u8,
    comptime field: []const u8,
    comptime given: anytype,
) Rule {
    comptime {
        const Given = @TypeOf(given);
        const at = "operation " ++ name ++ ": `.fields." ++ field ++ "`";

        for (std.meta.fieldNames(Given)) |option| {
            for (rule_options) |known| {
                if (std.mem.eql(u8, known, option)) {
                    break;
                }
            } else {
                @compileError(at ++ " has no option `" ++ option ++ "`; it takes `.type`, " ++
                    "`.accept` and `.max_size`");
            }
        }

        if (!@hasField(Given, "type") or given.type.len == 0) {
            @compileError(at ++ " needs `.type`: the plugin's own media type the file is " ++
                "kept as (`publr.media.define(..., .{ .name })`)");
        }

        const accept: []const []const u8 = if (@hasField(Given, "accept")) given.accept else &.{};
        const sized = @hasField(Given, "max_size");
        const max_size: u64 = if (sized) given.max_size else upload.bytes_max;

        if (accept.len > upload.accept_max) {
            @compileError(at ++ ": `.accept` names at most 32 kinds");
        }

        for (accept) |kind| {
            if (std.mem.indexOfScalar(u8, kind, '/') == null) {
                @compileError(at ++ ": `.accept` takes content types (`application/pdf`, " ++
                    "`image/*`), not `" ++ kind ++ "`");
            }
        }

        if (max_size == 0 or max_size > upload.bytes_max) {
            @compileError(at ++ std.fmt.comptimePrint(
                ": `.max_size` is from 1 byte to {d} MiB (`{d} << 20`)",
                .{ upload.bytes_max >> 20, upload.bytes_max >> 20 },
            ));
        }

        return .{
            .field = field,
            .type = given.type,
            .accept = accept,
            .max_size = max_size,
        };
    }
}

test "the rules of an input's file fields" {
    const In = struct {
        name: []const u8,
        cv: upload.Upload,
        photo: ?upload.Upload,
    };
    const rules = comptime rules_of("jobs.apply", In, .{
        .kind = .write,
        .fields = .{
            .cv = .{
                .type = "jobs.cv",
                .accept = &.{"application/pdf"},
                .max_size = 5 << 20,
            },
            .photo = .{
                .type = "jobs.photo",
            },
        },
    });

    try std.testing.expectEqual(@as(usize, 2), rules.len);
    try std.testing.expectEqualStrings("cv", rules[0].field);
    try std.testing.expectEqual(@as(u64, 5 << 20), rules[0].max_size);
    try std.testing.expectEqual(upload.bytes_max, rules[1].max_size);
    try std.testing.expect(!comptime is_upload([]const u8));
}

test "the rule of an input's sealed record" {
    const In = struct {
        name: []const u8,
        letter: upload.Sealed,
    };
    const rules = comptime rules_of("jobs.write", In, .{
        .kind = .write,
        .fields = .{
            .letter = .{
                .type = "jobs.letter",
            },
        },
    });

    try std.testing.expectEqual(@as(usize, 1), rules.len);
    try std.testing.expect(rules[0].sealed);
    try std.testing.expectEqual(upload.sealed_bytes_default, rules[0].max_size);
    try std.testing.expect(!comptime is_sealed(upload.Upload));
}
