//! The tools a person builds with, as Build knows them from the devices connected to this
//! site. A device is named `<tool> on <computer>` when it connects (`publr mcp`, Publr
//! Desktop, a project made on this computer), so its name says which tool it is and where.
const std = @import("std");

/// What a device is, by the tool in its name.
pub const Tool = enum {
    claude,
    codex,
    cursor,
    /// Publr Desktop: it opens the agents on its computer, it is none itself.
    desktop,
    /// The publr command signed in by hand or by Build's setup prompt: some agent.
    command,
    other,
};

const known = [_]struct {
    name: []const u8,
    tool: Tool,
}{
    .{
        .name = "Claude Code",
        .tool = .claude,
    },
    .{
        .name = "Codex",
        .tool = .codex,
    },
    .{
        .name = "Cursor",
        .tool = .cursor,
    },
    .{
        .name = "Publr Desktop",
        .tool = .desktop,
    },
    .{
        .name = "The publr command",
        .tool = .command,
    },
};

const separator = " on ";

pub const Named = struct {
    tool: Tool,
    /// The tool's own name: `Claude Code`; the whole name for a device named otherwise.
    label: []const u8,
    /// The computer it runs on, empty when its name does not say.
    computer: []const u8,
};

/// A device's name read: `Claude Code on Dawid's MacBook` is Claude Code on Dawid's MacBook.
pub fn named(name: []const u8) Named {
    std.debug.assert(name.len <= 64 << 10);
    std.debug.assert(known.len > 0);

    const at = std.mem.lastIndexOf(u8, name, separator) orelse return .{
        .tool = .other,
        .label = name,
        .computer = "",
    };
    const label = name[0..at];
    const computer = name[at + separator.len ..];

    for (known) |one| {
        if (std.ascii.eqlIgnoreCase(one.name, label)) {
            return .{
                .tool = one.tool,
                .label = one.name,
                .computer = computer,
            };
        }
    }

    return .{
        .tool = .other,
        .label = label,
        .computer = computer,
    };
}

/// The mark a session started by the device `name` carries; a person's when empty.
pub fn of_device(name: []const u8) []const u8 {
    std.debug.assert(name.len <= 64 << 10);
    std.debug.assert(separator.len > 0);

    if (name.len == 0) {
        return "person";
    }

    return @tagName(named(name).tool);
}

/// Whether two computers' names are the same computer: what Desktop calls it (`Dawid's
/// MacBook Pro`, its settings' name) and what the command does (`Dawids-MacBook-Pro.local`,
/// its host name) compare by their letters and digits alone.
pub fn same_computer(left: []const u8, right: []const u8) bool {
    std.debug.assert(left.len <= 64 << 10);
    std.debug.assert(right.len <= 64 << 10);

    var left_at: u32 = 0;
    var right_at: u32 = 0;
    const left_name = without_local(left);
    const right_name = without_local(right);

    while (true) {
        while (left_at < left_name.len and !std.ascii.isAlphanumeric(left_name[left_at])) {
            left_at += 1;
        }

        while (right_at < right_name.len and !std.ascii.isAlphanumeric(right_name[right_at])) {
            right_at += 1;
        }

        if (left_at == left_name.len or right_at == right_name.len) {
            return left_at == left_name.len and right_at == right_name.len and
                left_name.len > 0;
        }

        if (std.ascii.toLower(left_name[left_at]) != std.ascii.toLower(right_name[right_at])) {
            return false;
        }

        left_at += 1;
        right_at += 1;
    }
}

fn without_local(name: []const u8) []const u8 {
    std.debug.assert(name.len <= 64 << 10);

    return if (std.ascii.endsWithIgnoreCase(name, ".local")) name[0 .. name.len - 6] else name;
}

test "a device's name says its tool and its computer" {
    const claude = named("Claude Code on Dawid's MacBook");

    try std.testing.expectEqual(Tool.claude, claude.tool);
    try std.testing.expectEqualStrings("Dawid's MacBook", claude.computer);
    try std.testing.expectEqual(Tool.desktop, named("Publr Desktop on Ada").tool);
    try std.testing.expectEqual(Tool.command, named("The publr command on box").tool);
    try std.testing.expectEqual(Tool.other, named("My script").tool);
    try std.testing.expectEqualStrings("", named("My script").computer);
    try std.testing.expectEqualStrings("person", of_device(""));
    try std.testing.expectEqualStrings("codex", of_device("Codex on laptop"));
}

test "a computer is the same by its letters and digits" {
    try std.testing.expect(same_computer("Dawid's MacBook Pro", "Dawids-MacBook-Pro.local"));
    try std.testing.expect(!same_computer("Dawid's MacBook", "Dawids-MacBook-Pro"));
    try std.testing.expect(!same_computer("", ""));
}
