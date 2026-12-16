//! What a test asks of the copy it runs against (`publr` beside `page` in a test,
//! `site_tests/runtime.js`), answered here from the copy's own database: the messages it kept
//! instead of sending, its clock moved, whether its due work has run, and a person signed in
//! with a role. Only for a copy made for a site's tests (`test_copy.zig`): it is thrown away
//! after, and nothing here could reach the site itself.

const std = @import("std");
const db = @import("../lib/db.zig");
const store = @import("../store.zig");
const clock = @import("../operations/clock.zig");
const delivery = @import("../sdk/messaging/delivery.zig");
const identity = @import("../adapters/rest/identity.zig");
const setup_key = @import("../operations/project.zig").setup_key;

/// The most messages one answer lists: the newest.
const messages_max: u32 = 200;
/// The most failed jobs one answer names.
const failed_max: u32 = 20;
/// Where the people a test signs in get their addresses: a name no mail reaches.
const people_domain = "test.publr.localhost";

pub const Helpers = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    /// Memory kept for the whole run.
    keep: std.mem.Allocator,
    database: [:0]const u8,
    /// The copy's project folder: its `apps` and its built pages (`output`).
    folder: []const u8,
    /// People signed in so far, for their addresses.
    people: u32 = 0,
    /// The roles they were signed in with, for what no test reached.
    roles: std.ArrayList([]const u8) = .empty,

    /// The answer to `said` (`{ "do": ..., ... }`), as JSON, in `arena`.
    pub fn answer(helpers: *Helpers, arena: std.mem.Allocator, said: []const u8) ![]const u8 {
        std.debug.assert(said.len > 0);

        const Asked = struct {
            do: enum { messages, clock, jobs, sign_in, untested },
            channel: []const u8 = "",
            to: []const u8 = "",
            at_ms: ?i64 = null,
            ahead_ms: ?i64 = null,
            reset: bool = false,
            role: []const u8 = "",
            type: []const u8 = "",
            email: []const u8 = "",
            reached: []const []const u8 = &.{},
            since_ms: i64 = 0,
        };
        // JSON at the edge: the test's question, as the runner passed it on.
        const asked = try std.json.parseFromSliceLeaky(Asked, arena, said, .{
            .ignore_unknown_fields = true,
        });

        var runtime = try db.Runtime.init(.{});
        defer runtime.deinit();
        var connection = try db.Db.open(&runtime, helpers.database, .{
            .busy_timeout_ms = db.busy_timeout_ms,
        });
        defer connection.close();

        const said_back = switch (asked.do) {
            .messages => try messages(&connection, arena, asked.channel, asked.to),
            .clock => try move_clock(
                helpers,
                &connection,
                arena,
                asked.at_ms,
                asked.ahead_ms,
                asked.reset,
            ),
            .jobs => try jobs(helpers, &connection, arena),
            .sign_in => try sign_in(
                helpers,
                &connection,
                arena,
                asked.role,
                asked.type,
                asked.email,
            ),
            .untested => try @import("test_copy_untested.zig").list(
                helpers,
                &connection,
                arena,
                asked.reached,
                asked.since_ms,
            ),
        };

        return said_back;
    }

    fn wall_ms(helpers: *const Helpers) i64 {
        return std.Io.Timestamp.now(helpers.io, .real).toMilliseconds();
    }
};

/// The messages the copy kept, oldest first, those to `to` on `channel` when named.
fn messages(
    connection: *db.Db,
    arena: std.mem.Allocator,
    channel: []const u8,
    to: []const u8,
) ![]const u8 {
    std.debug.assert(messages_max > 0);

    var rows = try connection.prepare(
        "SELECT id, document FROM (SELECT id, document, created_at FROM internal_records " ++
            "WHERE plugin = ?1 AND app = '' AND kind = ?2 ORDER BY created_at DESC, id DESC " ++
            "LIMIT ?3) ORDER BY created_at, id",
    );
    defer rows.finalize();

    try rows.bind_text(1, delivery.kept_scope.plugin);
    try rows.bind_text(2, delivery.kept_scope.kind);
    try rows.bind_int(3, messages_max);

    var out: std.Io.Writer.Allocating = .init(arena);
    var first = true;

    try out.writer.writeByte('[');

    while (try rows.step()) {
        const Row = struct {
            id: []const u8,
            document: []const u8,
        };
        const row = try rows.read(Row, arena);
        // JSON at the edge: the message as `delivery.keep_for_test` kept it.
        const kept = try std.json.parseFromSliceLeaky(delivery.Kept, arena, row.document, .{
            .ignore_unknown_fields = true,
        });

        if (channel.len > 0 and !std.mem.eql(u8, kept.channel, channel)) {
            continue;
        }

        if (to.len > 0 and !std.ascii.eqlIgnoreCase(kept.to, to)) {
            continue;
        }

        if (!first) {
            try out.writer.writeByte(',');
        }

        first = false;
        try out.writer.print("{{\"id\":{f},\"message\":{s}}}", .{
            std.json.fmt(row.id, .{}),
            row.document,
        });
    }

    try out.writer.writeByte(']');

    return out.written();
}

/// The copy's clock set as `project.set_clock` sets a test site's.
fn move_clock(
    helpers: *Helpers,
    connection: *db.Db,
    arena: std.mem.Allocator,
    at_ms: ?i64,
    ahead_ms: ?i64,
    reset: bool,
) ![]const u8 {
    const wall = helpers.wall_ms();
    const now = clock.site_ms(connection, wall);

    std.debug.assert(wall >= 0);

    if (reset) {
        try store.settings.delete(connection, clock.offset_key);
    } else {
        const target = if (at_ms) |at| at else now +| (ahead_ms orelse 0);

        if (target < 0 or target > clock.site_ms_max) {
            return error.OutOfTime;
        }

        const text = try std.fmt.allocPrint(arena, "{d}", .{target - wall});

        try store.settings.set(connection, clock.offset_key, text, wall);
    }

    return std.fmt.allocPrint(arena, "{{\"now_ms\":{d}}}", .{clock.site_ms(connection, wall)});
}

/// What waits to run by the copy's time now, and what failed.
fn jobs(helpers: *Helpers, connection: *db.Db, arena: std.mem.Allocator) ![]const u8 {
    const now = clock.site_ms(connection, helpers.wall_ms());

    var due = try connection.prepare(
        "SELECT COUNT(*) FROM job_queue WHERE state = 'waiting' AND due_at <= ?1",
    );
    defer due.finalize();

    try due.bind_int(1, now);
    _ = try due.step();

    const waiting = due.read_int();

    std.debug.assert(waiting >= 0);

    var working = try connection.prepare(
        "SELECT COUNT(*) FROM background_work WHERE state = 'running'",
    );
    defer working.finalize();

    _ = try working.step();

    const running = working.read_int();

    std.debug.assert(running >= 0);

    var failures = try connection.prepare(
        "SELECT plugin || '.' || name, problem FROM job_queue WHERE state = 'failed' " ++
            "ORDER BY id LIMIT ?1",
    );
    defer failures.finalize();

    try failures.bind_int(1, failed_max);

    const Failed = struct {
        job: []const u8,
        problem: []const u8,
    };
    var failed: std.ArrayList(Failed) = .empty;

    while (try failures.step()) {
        try failed.append(arena, try failures.read(Failed, arena));
    }

    // JSON at the edge: what the test reads.
    return std.json.Stringify.valueAlloc(arena, .{
        .now_ms = now,
        .waiting = waiting,
        .running = running,
        .failed = failed.items,
    }, .{});
}

/// A session for a new person holding `role` (or of `type`), or for the account at `email`:
/// the cookies a browser signs in with.
fn sign_in(
    helpers: *Helpers,
    connection: *db.Db,
    arena: std.mem.Allocator,
    role: []const u8,
    user_type: []const u8,
    email: []const u8,
) ![]const u8 {
    const wall = helpers.wall_ms();
    var said_email = email;
    var user_id: []const u8 = "";

    if (email.len > 0) {
        const normal = try store.users.normalize_email(arena, email);
        const found = try store.users.find_by_email(connection, arena, normal) orelse {
            return refusal(arena, "No account here has the address {s}", .{email});
        };

        user_id = found.user.id;
    } else {
        if (role.len > 0 and try store.roles.get(connection, arena, role) == null) {
            const roles = try store.roles.list(connection, arena);
            var names: std.ArrayList([]const u8) = .empty;

            for (roles) |one| {
                try names.append(arena, one.name);
            }

            return refusal(arena, "The site has no role \"{s}\"; it has {s}", .{
                role,
                try std.mem.join(arena, ", ", names.items),
            });
        }

        helpers.people += 1;
        if (role.len > 0) {
            try helpers.roles.append(helpers.keep, try helpers.keep.dupe(u8, role));
        }

        const name = if (role.len > 0) role else if (user_type.len > 0) user_type else "person";

        said_email = try std.fmt.allocPrint(arena, "{s}-{d}-{d}@{s}", .{
            name,
            std.c.getpid(),
            helpers.people,
            people_domain,
        });

        const roles: []const []const u8 = if (role.len > 0) &.{role} else &.{};

        user_id = try store.users.insert(connection, helpers.io, arena, .{
            .email = said_email,
            .display_name = try std.fmt.allocPrint(arena, "Test {s} {d}", .{
                name,
                helpers.people,
            }),
            .password_hash = null,
            .roles = roles,
            .now_ms = wall,
        });

        if (user_type.len > 0) {
            _ = try store.user_types.add(connection, user_id, user_type);
        }
    }

    const session = try store.sessions.create(connection, helpers.io, arena, user_id, wall);
    const set_up = try store.settings.get(connection, arena, setup_key);
    const names: identity.CookieNames = if (set_up) |secret|
        try identity.cookie_names(arena, secret)
    else
        .{
            .session = identity.cookie_name,
            .hint = identity.hint_cookie_name,
            .visitor = "",
            .staff = identity.staff_cookie_name,
        };

    // JSON at the edge: what the test's browser takes.
    return std.json.Stringify.valueAlloc(arena, .{
        .email = said_email,
        .cookies = .{
            .{
                .name = names.session,
                .value = session.token_text(),
            },
            .{
                .name = names.hint,
                .value = "1",
            },
        },
    }, .{});
}

fn refusal(arena: std.mem.Allocator, comptime words: []const u8, args: anytype) ![]const u8 {
    const message = try std.fmt.allocPrint(arena, words, args);

    std.debug.assert(message.len > 0);

    // JSON at the edge: the refusal, as the test throws it.
    return std.json.Stringify.valueAlloc(arena, .{
        .refused = message,
    }, .{});
}
