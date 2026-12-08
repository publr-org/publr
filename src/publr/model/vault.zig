//! A vault: a place for sensitive data, sealed with a key of its own. Data is put into one
//! by naming it (`publr.media.define(..., .{ .vault = Applicants })`); who
//! holds a key that opens the vault is not the vault's concern.
//!
//! A vault never decides who reads: grants, roles, access and a file's sender do, as for
//! anything else. `.encrypted` says who holds its keys, and so who can let anyone in:
//! - `.at_rest` (the default): Publr holds its key, sealed with the project's key, and works
//!   with the data as usual, opening it for whoever may read it. The data is sealed on disk
//!   and in backups. `publr.vault.system` is the vault every site has, for data that only
//!   wants sealing; a plugin's own has a key of its own (rotated or destroyed on its own).
//! - `.end_to_end`: each person who puts data in makes their own vault as they do (their
//!   browser makes the key, seals a file before it is sent and offers the key to keep).
//!   Only they, and those they let in from their own device, open it; never Publr, its staff
//!   or the plugin. A lost key loses the data.
const std = @import("std");

pub const Encrypted = enum { at_rest, end_to_end };

pub const Vault = struct {
    /// `<plugin>.<name>`, or `system`.
    name: []const u8,
    encrypted: Encrypted = .at_rest,
    /// End to end: the roles let into each such vault besides its members, as a field's
    /// `.visibility` names who sees it (`publr.visibility.role("jobs.recruiter")`), and
    /// administrators with them. Each role has a key pair of its own, its private half
    /// wrapped for each person holding the role; the vault's key is wrapped for the role.
    visibility: Visibility = .{},

    /// The roles holding such a vault besides its members; none for one held by its
    /// members alone (`.plugin_only`, or no rule).
    pub fn roles(vault: Vault) []const []const u8 {
        std.debug.assert(vault.name.len > 0);

        if (vault.encrypted != .end_to_end or vault.visibility.plugin_only) {
            return &.{};
        }

        return vault.visibility.roles;
    }
};

const Visibility = @import("../field_options.zig").Visibility;

/// Publr's own vault, opened on the server with the project's key: for data that only wants
/// to be sealed and handled as ever.
pub const system: Vault = .{
    .name = "system",
};

pub const name_len_max: u32 = 96;

/// One vault a plugin opened for something (a chat), as a record holds it: `vault:
/// publr.vault.Held`. Kept as the vault's id, a field of kind `vault`; its members and their
/// keys are core's (`vault members`), its data whatever is sealed with its key.
pub const Held = struct {
    id: []const u8,

    pub const json_scalar: @import("contract.zig").Kind = .string;
    pub const json_label = "a vault's id";
    pub const vault_ref = "vault";
    /// Handed over as it lies; JSON writes its id alone, and reads `{ "id": … }` too.
    pub const publr_form = .lone;

    pub fn jsonParse(
        allocator: std.mem.Allocator,
        source: anytype,
        parse_options: std.json.ParseOptions,
    ) std.json.ParseError(@TypeOf(source.*))!Held {
        const value = try std.json.innerParse(std.json.Value, allocator, source, parse_options);

        return jsonParseFromValue(allocator, value, parse_options) catch error.UnexpectedToken;
    }

    pub fn jsonParseFromValue(
        _: std.mem.Allocator,
        source: std.json.Value,
        _: std.json.ParseOptions,
    ) std.json.ParseFromValueError!Held {
        const id = switch (source) {
            .string => |text| text,
            .object => |object| if (object.get("id")) |found| switch (found) {
                .string => |text| text,
                else => return error.UnexpectedToken,
            } else return error.UnexpectedToken,
            else => return error.UnexpectedToken,
        };

        if (id.len == 0 or id.len > instance_len_max) {
            return error.UnexpectedToken;
        }

        return .{
            .id = id,
        };
    }

    pub fn jsonStringify(self: Held, writer: anytype) !void {
        std.debug.assert(self.id.len > 0);

        return writer.write(self.id);
    }
};

/// The longest id of a vault opened for something.
pub const instance_len_max: u32 = 128;

/// Whether a field's type is a vault held as a value: `publr.vault.Held`.
pub fn is_held(comptime Type: type) bool {
    comptime {
        return @typeInfo(Type) == .@"struct" and @hasDecl(Type, "vault_ref");
    }
}

/// What a type's vault rule (`.vault_rule`) is asked as a record is written: the type, and
/// the record's document as it will be stored.
pub const Asked = struct {
    /// The record's type
    type: []const u8,
    /// The record's document, as it will be stored
    document: @import("../operation.zig").Json,
};

/// The rule's answer: the name of one of the type's `.vaults` to seal the record in, or empty
/// to keep it in clear.
pub const Chosen = struct {
    /// The vault to seal it in, one of the type's; empty to keep it in clear
    vault: []const u8 = "",
};

const option_names = [_][]const u8{ "name", "encrypted", "visibility" };

/// A vault of the plugin's own:
///
///     pub const Applicants = publr.vault.define(.{
///         .name = "jobs.applicants",
///         .encrypted = .end_to_end,
///     });
pub fn define(comptime options: anytype) Vault {
    comptime {
        for (std.meta.fieldNames(@TypeOf(options))) |option| {
            for (option_names) |known| {
                if (std.mem.eql(u8, known, option)) {
                    break;
                }
            } else {
                @compileError("publr.vault.define has no option `." ++ option ++
                    "`; it takes `.name`, `.encrypted` and `.visibility`");
            }
        }

        if (!@hasField(@TypeOf(options), "name")) {
            @compileError("publr.vault.define needs `.name`: `<plugin>.<vault>`");
        }

        if (!valid_name(options.name) or std.mem.eql(u8, options.name, system.name)) {
            @compileError("publr.vault.define: `" ++ options.name ++ "` is no vault name; " ++
                "it is `<plugin>.<vault>`, lowercase letters, digits and underscores");
        }

        const encrypted: Encrypted = if (@hasField(@TypeOf(options), "encrypted"))
            options.encrypted
        else
            .at_rest;
        const visibility: Visibility = if (@hasField(@TypeOf(options), "visibility"))
            options.visibility
        else
            .{};

        if (visibility.roles.len > 0 and encrypted != .end_to_end) {
            @compileError("publr.vault.define `" ++ options.name ++ "`: `.visibility` names " ++
                "who holds an end-to-end vault; one kept at rest is opened by Publr for " ++
                "whoever may read the data, so it takes none");
        }

        if (visibility.rule.len > 0) {
            @compileError("publr.vault.define `" ++ options.name ++ "`: a vault's " ++
                "`.visibility` names roles (`publr.visibility.role(...)`, `.roles(...)`) or " ++
                "`.plugin_only`; a rule asked per record opens no key");
        }

        return .{
            .name = options.name,
            .encrypted = encrypted,
            .visibility = visibility,
        };
    }
}

/// `system`, or `<plugin>.<vault>` in lowercase letters, digits and underscores.
pub fn valid_name(name: []const u8) bool {
    std.debug.assert(name_len_max > 0);
    std.debug.assert(system.name.len > 0);

    if (std.mem.eql(u8, name, system.name)) {
        return true;
    }

    if (name.len == 0 or name.len > name_len_max) {
        return false;
    }

    const dot = std.mem.indexOfScalar(u8, name, '.') orelse return false;

    if (dot == 0 or dot == name.len - 1) {
        return false;
    }

    for (name, 0..) |byte, index| {
        const word = std.ascii.isLower(byte) or std.ascii.isDigit(byte) or byte == '_';

        if (!word and index != dot) {
            return false;
        }
    }

    return true;
}

test "vault names" {
    try std.testing.expect(valid_name("system"));
    try std.testing.expect(valid_name("jobs.applicants"));
    try std.testing.expect(!valid_name("jobs"));
    try std.testing.expect(!valid_name("jobs.Applicants"));
    try std.testing.expect(!valid_name("jobs.a.b"));

    const applicants = comptime define(.{
        .name = "jobs.applicants",
        .encrypted = .end_to_end,
    });

    try std.testing.expectEqual(Encrypted.end_to_end, applicants.encrypted);
    try std.testing.expectEqual(@as(usize, 0), applicants.roles().len);

    const applications = comptime define(.{
        .name = "jobs.applications",
        .encrypted = .end_to_end,
        .visibility = @import("visibility.zig").role("jobs.recruiter"),
    });

    try std.testing.expectEqualStrings("jobs.recruiter", applications.roles()[0]);
    try std.testing.expectEqual(Encrypted.at_rest, system.encrypted);
}
