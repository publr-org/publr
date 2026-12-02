//! Who a record or a file is open to: rows of what, who and a status. Reads check only that
//! a matching row's status is live; time and lifecycle move statuses, never the read.

const std = @import("std");

pub const who_len_max: u32 = 160;
pub const status_len_max: u32 = 64;
/// The rows one record or file may hold: a list of people is one row each.
pub const rows_max: u32 = 256;
/// The entries a type's default may name besides anyone.
pub const default_max: u32 = 64;
/// The statuses rows may take: core's and what plugins add.
pub const statuses_max: u32 = 64;
/// The keys one reader matches: anyone, signed in, themselves and each role they hold.
pub const keys_max: u32 = 3 + 64;

pub const anyone = "anyone";
/// What a page drawn for the built site reads when its answer depends on who reads it: such
/// a page is never written; it is drawn for each visitor.
pub const reader_key = "reader";
pub const signed_in = "signed_in";
const role_prefix = "role:";
const person_prefix = "person:";

/// Who a row opens to, as stored: `anyone`, `signed_in`, `role:<name>`, `person:<user id>`.
pub const Who = union(enum) {
    anyone,
    signed_in,
    role: []const u8,
    person: []const u8,

    pub fn parse(text: []const u8) ?Who {
        std.debug.assert(text.len <= 64 << 10);

        if (text.len == 0 or text.len > who_len_max) {
            return null;
        }

        if (std.mem.eql(u8, text, anyone)) {
            return .anyone;
        }

        if (std.mem.eql(u8, text, signed_in)) {
            return .signed_in;
        }

        if (std.mem.startsWith(u8, text, role_prefix) and text.len > role_prefix.len) {
            return .{
                .role = text[role_prefix.len..],
            };
        }

        if (std.mem.startsWith(u8, text, person_prefix) and text.len > person_prefix.len) {
            return .{
                .person = text[person_prefix.len..],
            };
        }

        return null;
    }

    pub fn key(who: Who, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        const text = switch (who) {
            .anyone => anyone,
            .signed_in => signed_in,
            .role => |name| try std.mem.concat(arena, u8, &.{ role_prefix, name }),
            .person => |id| try std.mem.concat(arena, u8, &.{ person_prefix, id }),
        };

        std.debug.assert(text.len > 0);
        std.debug.assert(text.len <= who_len_max + person_prefix.len);

        return text;
    }
};

/// Whether `text` is a who a row or a type's default may name.
pub fn valid_who(text: []const u8) bool {
    const who = Who.parse(text) orelse return false;

    std.debug.assert(text.len > 0);

    return switch (who) {
        .anyone, .signed_in => true,
        .role, .person => |name| valid_name(name),
    };
}

fn valid_name(name: []const u8) bool {
    std.debug.assert(name.len > 0);

    for (name) |char| {
        const allowed = std.ascii.isAlphanumeric(char) or char == '_' or char == '-' or
            char == '.';

        if (!allowed) {
            return false;
        }
    }

    return name.len <= who_len_max;
}

/// A status rows take, as `access.statuses` answers it: only `live` ones open anything.
pub const Status = struct {
    id: []const u8,
    label: []const u8,
    live: bool = false,
    /// The plugin that added it; empty for core's.
    owner: []const u8 = "",
};

pub const Transition = struct {
    from: []const u8,
    to: []const u8,
    label: []const u8,
};

pub const active = "active";
pub const scheduled = "scheduled";
pub const suspended = "suspended";
pub const expired = "expired";
pub const revoked = "revoked";

pub const core_statuses = [_]Status{
    .{
        .id = scheduled,
        .label = "Scheduled",
    },
    .{
        .id = active,
        .label = "Active",
        .live = true,
    },
    .{
        .id = suspended,
        .label = "Suspended",
    },
    .{
        .id = expired,
        .label = "Expired",
    },
    .{
        .id = revoked,
        .label = "Revoked",
    },
};

pub const core_transitions = [_]Transition{
    .{
        .from = scheduled,
        .to = active,
        .label = "Open now",
    },
    .{
        .from = active,
        .to = suspended,
        .label = "Suspend",
    },
    .{
        .from = suspended,
        .to = active,
        .label = "Resume",
    },
    .{
        .from = active,
        .to = expired,
        .label = "Expire",
    },
    .{
        .from = expired,
        .to = active,
        .label = "Renew",
    },
    .{
        .from = scheduled,
        .to = revoked,
        .label = "Revoke",
    },
    .{
        .from = active,
        .to = revoked,
        .label = "Revoke",
    },
    .{
        .from = suspended,
        .to = revoked,
        .label = "Revoke",
    },
    .{
        .from = revoked,
        .to = active,
        .label = "Give back",
    },
};

pub fn find_status(statuses: []const Status, id: []const u8) ?Status {
    std.debug.assert(statuses.len <= statuses_max);
    std.debug.assert(id.len > 0);

    for (statuses) |status| {
        if (std.mem.eql(u8, status.id, id)) {
            return status;
        }
    }

    return null;
}

/// Whether `statuses` lists a move from `from` to `to`.
pub fn allows_transition(
    transitions: []const Transition,
    from: []const u8,
    to: []const u8,
) bool {
    std.debug.assert(from.len > 0);
    std.debug.assert(to.len > 0);

    for (transitions) |transition| {
        const same_from = std.mem.eql(u8, transition.from, from);

        if (same_from and std.mem.eql(u8, transition.to, to)) {
            return true;
        }
    }

    return false;
}

/// Who is reading, as the access filter matches them: nobody signed in, or an account
/// with the roles it holds.
pub const Reader = struct {
    user_id: []const u8 = "",
    roles: []const []const u8 = &.{},

    /// The who keys this reader matches: anyone; signed in, themselves and each role when
    /// signed in.
    pub fn keys(reader: Reader, arena: std.mem.Allocator) error{OutOfMemory}![]const []const u8 {
        std.debug.assert(reader.roles.len <= keys_max - 3);

        var list: std.ArrayList([]const u8) = .empty;

        try list.append(arena, anyone);

        if (reader.user_id.len > 0) {
            try list.append(arena, signed_in);
            const person: Who = .{
                .person = reader.user_id,
            };

            try list.append(arena, try person.key(arena));

            for (reader.roles) |name| {
                const role: Who = .{
                    .role = name,
                };

                try list.append(arena, try role.key(arena));
            }
        }

        std.debug.assert(list.items.len >= 1);

        return list.items;
    }
};

/// Why a reader may not open a record that is there and live: not signed in, or signed in
/// without access.
pub const Closed = enum { sign_in, access };

pub fn closed_reason(reader: Reader) Closed {
    std.debug.assert(reader.user_id.len <= 128);
    std.debug.assert(reader.roles.len <= keys_max);

    return if (reader.user_id.len == 0) .sign_in else .access;
}

pub const sign_in_message = "Sign in to see this content";
pub const access_message = "You don't have access to see this content";

test "who keys parse back to what they name, and nothing else parses" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{ "anyone", "signed_in", "role:member", "person:u1" }) |text| {
        const who = Who.parse(text) orelse return error.TestUnexpectedResult;

        try std.testing.expectEqualStrings(text, try who.key(arena));
        try std.testing.expect(valid_who(text));
    }

    for ([_][]const u8{ "", "role:", "person:", "everyone", "role:a b", "person:x;y" }) |text| {
        try std.testing.expect(!valid_who(text));
    }
}

test "a reader not signed in matches anyone alone; one signed in, themselves and their roles" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const nobody = try (Reader{}).keys(arena);

    try std.testing.expectEqual(@as(usize, 1), nobody.len);
    try std.testing.expectEqual(Closed.sign_in, closed_reason(.{}));

    const member: Reader = .{
        .user_id = "u1",
        .roles = &.{"member"},
    };
    const keys = try member.keys(arena);

    try std.testing.expectEqual(@as(usize, 4), keys.len);
    try std.testing.expectEqualStrings("person:u1", keys[2]);
    try std.testing.expectEqualStrings("role:member", keys[3]);
    try std.testing.expectEqual(Closed.access, closed_reason(member));
}

test "only active opens; transitions are listed moves" {
    const status = find_status(&core_statuses, active) orelse return error.TestUnexpectedResult;

    try std.testing.expect(status.live);
    try std.testing.expect(!find_status(&core_statuses, scheduled).?.live);
    try std.testing.expect(find_status(&core_statuses, "paused") == null);
    try std.testing.expect(allows_transition(&core_transitions, scheduled, active));
    try std.testing.expect(!allows_transition(&core_transitions, expired, suspended));
}

/// Who may enter a copy of the site at all, before any page, island or file: an
/// environment's setting, never merged with another's.
pub const Site = struct {
    mode: Mode = .open,
    /// For `.roles`: the roles let in, staff always.
    roles: []const []const u8 = &.{},

    pub const Mode = enum { open, signed_in, staff, roles };
};

/// The settings key the site's access is kept under.
pub const site_key = "access.site";

test "a site is open unless set otherwise" {
    const site: Site = .{};

    try std.testing.expectEqual(Site.Mode.open, site.mode);
    try std.testing.expectEqual(@as(usize, 0), site.roles.len);
}
