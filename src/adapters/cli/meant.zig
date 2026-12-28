//! Which of a command's flags was meant by one it does not take: a near name (`--types` for
//! `--type`), one that shares its words (`--content_type`), or, for a word that names a thing
//! (`--name`, `--id`), the one required text that says which thing the command is about. Only
//! for the refusal's words: nothing is ever run on a guess.
const std = @import("std");
const sdk = @import("../../sdk.zig");

/// A flag a command takes.
pub const Taken = struct {
    name: []const u8,
    /// Required, and a plain text: what may say which thing the command is about.
    names_one: bool = false,
};

/// The longest flag looked at; a longer one is no near name of anything.
const name_len_max: u32 = 64;

/// The words people name a thing by, whatever the command calls it.
const naming_words = [_][]const u8{ "name", "id", "handle", "slug", "key", "type" };

/// The flag of `takes` that `flag` (without its dashes) meant, none already in `args`; null
/// when nothing fits, or two fit as well.
pub fn meant(flag: []const u8, takes: []const Taken, args: []const []const u8) ?[]const u8 {
    std.debug.assert(takes.len <= sdk.operation.fields_max);

    if (flag.len == 0 or flag.len > name_len_max) {
        return null;
    }

    if (nearest(flag, takes, args)) |name| {
        return name;
    }

    if (only(flag, takes, args, &shares_words)) |name| {
        return name;
    }

    for (naming_words) |word| {
        if (std.ascii.eqlIgnoreCase(word, flag)) {
            return only(flag, takes, args, &names_one);
        }
    }

    return null;
}

/// The one flag not given yet that `fits`; null for none or for several.
fn only(
    flag: []const u8,
    takes: []const Taken,
    args: []const []const u8,
    fits: *const fn (flag: []const u8, taken: Taken) bool,
) ?[]const u8 {
    std.debug.assert(flag.len > 0);

    var found: ?[]const u8 = null;

    for (takes) |taken| {
        if (given(taken.name, args) or !fits(flag, taken)) {
            continue;
        }

        if (found != null) {
            return null;
        }

        found = taken.name;
    }

    return found;
}

fn names_one(flag: []const u8, taken: Taken) bool {
    std.debug.assert(flag.len > 0);
    std.debug.assert(taken.name.len > 0);

    return taken.names_one;
}

/// Whether one name ends in the other as whole words: `content_type` and `type`.
fn shares_words(flag: []const u8, taken: Taken) bool {
    std.debug.assert(flag.len > 0);
    std.debug.assert(taken.name.len > 0);

    return ends_in_word(flag, taken.name) or ends_in_word(taken.name, flag);
}

fn ends_in_word(long: []const u8, short: []const u8) bool {
    std.debug.assert(short.len > 0);

    if (long.len < short.len + 2) {
        return false;
    }

    const at = long.len - short.len;

    return separator(long[at - 1]) and same_name(long[at..], short);
}

fn same_name(left: []const u8, right: []const u8) bool {
    std.debug.assert(left.len == right.len);

    for (left, right) |one, other| {
        if (!same_letter(one, other)) {
            return false;
        }
    }

    return true;
}

fn same_letter(left: u8, right: u8) bool {
    std.debug.assert(!separator('a'));

    if (separator(left)) {
        return separator(right);
    }

    return std.ascii.toLower(left) == std.ascii.toLower(right);
}

fn separator(letter: u8) bool {
    return letter == '_' or letter == '-';
}

/// Whether the command line names the flag already.
fn given(name: []const u8, args: []const []const u8) bool {
    std.debug.assert(name.len > 0);

    for (args) |arg| {
        const flag = std.mem.startsWith(u8, arg, "--") and arg.len == name.len + 2;

        if (flag and same_name(arg[2..], name)) {
            return true;
        }
    }

    return false;
}

/// The flag fewest typing slips away, within what its length allows; null for a tie.
fn nearest(flag: []const u8, takes: []const Taken, args: []const []const u8) ?[]const u8 {
    std.debug.assert(flag.len > 0 and flag.len <= name_len_max);

    var best: u32 = name_len_max + 1;
    var found: ?[]const u8 = null;

    for (takes) |taken| {
        if (taken.name.len > name_len_max or given(taken.name, args)) {
            continue;
        }

        const slips = distance(flag, taken.name);

        if (slips > slips_max(@max(flag.len, taken.name.len)) or slips > best) {
            continue;
        }

        found = if (slips == best) null else taken.name;
        best = slips;
    }

    return found;
}

/// The slips still read as the same name: none in two letters, one in a short word, two past.
fn slips_max(len: u64) u32 {
    std.debug.assert(len > 0);

    if (len < 3) {
        return 0;
    }

    return if (len < 7) 1 else 2;
}

/// The letters to add, drop or change to make one name the other; two swapped are one slip.
fn distance(left: []const u8, right: []const u8) u32 {
    std.debug.assert(left.len <= name_len_max);
    std.debug.assert(right.len <= name_len_max);

    var rows: [3][name_len_max + 1]u32 = undefined;

    for (0..right.len + 1) |column| {
        rows[0][column] = @intCast(column);
    }

    for (left, 1..) |letter, line| {
        const now = &rows[line % 3];
        const before = &rows[(line - 1) % 3];

        now[0] = @intCast(line);

        for (right, 1..) |other, column| {
            const changed: u32 = if (same_letter(letter, other)) 0 else 1;

            now[column] = @min(
                before[column - 1] + changed,
                @min(before[column], now[column - 1]) + 1,
            );

            const swapped = line > 1 and column > 1 and
                same_letter(letter, right[column - 2]) and same_letter(left[line - 2], other);

            if (swapped) {
                now[column] = @min(now[column], rows[(line + 1) % 3][column - 2] + 1);
            }
        }
    }

    return rows[left.len % 3][right.len];
}

fn expect_meant(expected: ?[]const u8, flag: []const u8, takes: []const Taken) !void {
    std.debug.assert(takes.len <= sdk.operation.fields_max);

    const found = meant(flag, takes, &.{});

    if (expected) |name| {
        try std.testing.expectEqualStrings(name, found orelse return error.NothingMeant);
    } else {
        try std.testing.expect(found == null);
    }
}

test "a flag is named by a near name, its words, or what the command is about" {
    const add_field = [_]Taken{
        .{
            .name = "type",
            .names_one = true,
        },
        .{
            .name = "field",
        },
        .{
            .name = "after_field",
        },
    };

    try expect_meant("type", "name", &add_field);
    try expect_meant("type", "handle", &add_field);
    try expect_meant("type", "content_type", &add_field);
    try expect_meant("type", "content-type", &add_field);
    try expect_meant("type", "tpye", &add_field);
    try expect_meant("type", "Types", &add_field);
    try expect_meant("field", "fields", &add_field);
    try expect_meant("after_field", "afterfield", &add_field);
    try expect_meant(null, "colour", &add_field);
    try expect_meant(null, &@as([200]u8, @splat('a')), &add_field);
    try expect_meant(null, "", &add_field);
}

test "nothing is named when two flags fit, or the one that fits is given" {
    const between = [_]Taken{
        .{
            .name = "from",
            .names_one = true,
        },
        .{
            .name = "to",
            .names_one = true,
        },
    };

    try expect_meant(null, "name", &between);
    try expect_meant(null, "name", &.{});

    const get = [_]Taken{.{
        .name = "type",
        .names_one = true,
    }};
    const args = [_][]const u8{ "--name", "post", "--type", "post" };

    try std.testing.expect(meant("name", &get, &args) == null);
    try std.testing.expectEqualStrings("type", meant("name", &get, args[0..2]).?);
}
