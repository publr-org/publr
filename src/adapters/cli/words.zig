//! What a command line's words are before any of them reaches the site: the global flags in
//! front, and whether the command they name could be an operation at all. The words are the
//! caller's, so a word that cannot be one is refused here, never asserted on later.
const std = @import("std");
const sdk = @import("../../sdk.zig");

/// The words in front of the command: `--help` or `--commands` asked, an unknown flag, or
/// where the command starts (`at`, `args.len` when there is none) and who it is to run as.
pub const Front = union(enum) {
    help,
    commands,
    unknown_flag: []const u8,
    command: Command,

    pub const Command = struct {
        at: u32,
        acting: Acting = .anonymous,
    };
};

/// Who the flags in front ask to run as: nobody, `--as-admin`, `--as <account>` or
/// `--device <id>`.
pub const Acting = enum { anonymous, admin, account, device };

/// The `publr` command's own words (`../cli`), which a site's Publr never answers.
const publr_command_words = [_][]const u8{
    "new",    "init",   "ls",      "start",   "stop",   "restart",  "open",  "logs",
    "rm",     "rename", "upgrade", "desktop", "config", "versions", "login", "logout",
    "whoami", "cloud",  "mcp",     "setup",   "skill",  "zig",      "pack",  "unpack",
    "clone",  "pull",   "push",    "deploy",  "report",
};

pub fn front(args: []const []const u8) Front {
    std.debug.assert(args.len <= 1 << 16);

    var index: u32 = 0;
    var acting: Acting = .anonymous;

    while (index < args.len and std.mem.startsWith(u8, args[index], "-")) : (index += 1) {
        const flag = args[index];
        const valued = std.mem.eql(u8, flag, "--as") or std.mem.eql(u8, flag, "--api") or
            std.mem.eql(u8, flag, "--device");

        if (std.mem.eql(u8, flag, "--help") or std.mem.eql(u8, flag, "-h")) {
            return .help;
        }

        if (std.mem.eql(u8, flag, "--commands")) {
            return .commands;
        }

        if (std.mem.eql(u8, flag, "--device")) {
            acting = .device;
        } else if (std.mem.eql(u8, flag, "--as")) {
            acting = .account;
        } else if (std.mem.eql(u8, flag, "--as-admin")) {
            acting = .admin;
        }

        if (valued) {
            index += 1;
        } else if (!std.mem.eql(u8, flag, "--as-admin")) {
            return .{
                .unknown_flag = flag,
            };
        }
    }

    const at: u32 = @intCast(@min(index, args.len));

    std.debug.assert(at <= args.len);

    return .{
        .command = .{
            .at = at,
            .acting = acting,
        },
    };
}

/// Whether `name`, as a caller asked for it, could name an operation: `namespace.verb`, no
/// longer than an operation's name may be, in letters, digits, `_`, `-` and dots, with no
/// dot first, last or twice in a row. Any other is an unknown command.
pub fn operation_name_valid(name: []const u8) bool {
    std.debug.assert(sdk.operation.name_len_max > 0);

    if (name.len == 0 or name.len > sdk.operation.name_len_max) {
        return false;
    }

    std.debug.assert(name.len > 0);

    for (name) |byte| {
        const fine = std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-' or
            byte == '.';

        if (!fine) {
            return false;
        }
    }

    const dotted = std.mem.indexOfScalar(u8, name, '.') != null;
    const ends = name[0] == '.' or name[name.len - 1] == '.';

    return dotted and !ends and std.mem.indexOf(u8, name, "..") == null;
}

/// Whether `word` is one of the `publr` command's own, which reaches a site's Publr only when
/// someone runs a site's binary by itself.
pub fn publr_command(word: []const u8) bool {
    std.debug.assert(publr_command_words.len > 0);

    if (word.len == 0) {
        return false;
    }

    for (publr_command_words) |own| {
        if (std.mem.eql(u8, own, word)) {
            return true;
        }
    }

    return false;
}

test "front: the global flags, then where the command starts" {
    try std.testing.expectEqual(Front.help, front(&.{ "--as-admin", "--help" }));
    try std.testing.expectEqual(Front.commands, front(&.{"--commands"}));
    try std.testing.expectEqualStrings("--nope", front(&.{ "--nope", "x" }).unknown_flag);

    const command = front(&.{ "--device", "d1", "--api", "2026-01-01", "user", "list" }).command;

    try std.testing.expectEqual(@as(u32, 4), command.at);
    try std.testing.expectEqual(Acting.device, command.acting);

    const account = front(&.{ "--as", "a@b.c" }).command;

    try std.testing.expectEqual(@as(u32, 2), account.at);
    try std.testing.expectEqual(Acting.account, account.acting);
    try std.testing.expectEqual(Acting.anonymous, front(&.{"user"}).command.acting);
}

test "operation_name_valid: only what could name an operation" {
    try std.testing.expect(operation_name_valid("user.list"));
    try std.testing.expect(operation_name_valid("my-shop.order_list"));
    try std.testing.expect(!operation_name_valid(""));
    try std.testing.expect(!operation_name_valid(".x"));
    try std.testing.expect(!operation_name_valid("x."));
    try std.testing.expect(!operation_name_valid("a..b"));
    try std.testing.expect(!operation_name_valid("user"));
    try std.testing.expect(!operation_name_valid("report.A sentence, with spaces"));

    var long: [sdk.operation.name_len_max + 1]u8 = @splat('b');

    long[1] = '.';

    try std.testing.expect(!operation_name_valid(&long));
    try std.testing.expect(operation_name_valid(long[0..sdk.operation.name_len_max]));
}

test "publr_command: the publr command's words, never Publr's" {
    try std.testing.expect(publr_command("report"));
    try std.testing.expect(publr_command("deploy"));
    try std.testing.expect(!publr_command("user"));
    try std.testing.expect(!publr_command(""));
}
