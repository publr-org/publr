//! Files of a type kept to some staff roles, over HTTP: the Media page says neither how many it
//! holds nor which type an id is of, and `/media/<key>` answers "not found" whole, cut and
//! resized; a file sealed in a vault goes out opened, never resized or kept in clear.
const std = @import("std");
const admin = @import("../../admin.zig");
const sdk = @import("../../../sdk.zig");
const model = @import("../../../model.zig");
const routes = @import("../../../server/routes.zig");
const registry = @import("../../../server/registry.zig");
const http = @import("../../../lib/http.zig");
const encode = @import("../../../lib/image/encode.zig");
const samples = @import("../../../lib/image/samples.zig");
const sealed_file = @import("../../../model/sealed_file.zig");
const sealed_bodies = @import("../../../server/sealed_bodies.zig");
const files_module = @import("../../../lib/files.zig");
const plugin_types = @import("../../../sdk/plugin/types.zig");
const media = @import("../../../operations/media.zig");
const roles = @import("../../../operations/role.zig");
const users = @import("../../../operations/user.zig");

const SDK = registry.SDK;
const Response = http.Response;
const title: model.field.Def = .{
    .name = "title",
    .label = "Title",
    .kind = "string",
};
const letters: model.content_type.Def = .{
    .handle = "letter",
    .name = "Letter",
    .kind = .media,
    .roles = &.{"nurse"},
    .fields = &.{title},
};
const scans: model.content_type.Def = .{
    .handle = "scan",
    .name = "Scan",
    .kind = .media,
    .roles = &.{"nurse"},
    .vault = .{
        .name = "system",
    },
    .fields = &.{title},
};
/// Sealed on its sender's device: nobody here opens it.
const notes: model.content_type.Def = .{
    .handle = "note",
    .name = "Note",
    .kind = .media,
    .vault = .{
        .name = "clinic.notes",
        .encrypted = .end_to_end,
    },
    .fields = &.{title},
};

// The project's key from the environment: the test database has no folder to keep it in.
const Environment = struct {
    extern "c" fn setenv(name: [*:0]const u8, text: [*:0]const u8, over: c_int) c_int;
    extern "c" fn unsetenv(name: [*:0]const u8) c_int;
};
const secret_key = "44444444444444444444444444444444" ++ "44444444444444444444444444444444";

const login = "email={s}%40example.com&password=correct+horse+battery";

const Answer = struct {
    status: admin.Status,
    location: []const u8,
    body: []const u8,
};

/// A site with one letter and one sealed scan, both kept to nurses, its administrator signed
/// in, an editor and a nurse to sign in as.
const Ward = struct {
    harness: sdk.testing.Harness,
    arena: std.heap.ArenaAllocator,
    temporary: std.testing.TmpDir,
    disk: files_module.Disk,
    flow: admin.Flow,
    letter: media.Item,
    scan: media.Item,
    /// Letters of the other types that are resized: still, moving, and AVIF.
    pictures: [3]media.Item,
    /// The scan's bytes, as they were before they were sealed.
    scanned: []const u8,
    sealed_buffer: []u8,
    pool: *sealed_bodies.Pool,

    fn init(ward: *Ward) !void {
        try std.testing.expectEqual(0, Environment.setenv("PUBLR_SECRET_KEY", secret_key, 1));
        try ward.harness.init();
        ward.arena = .init(std.testing.allocator);
        ward.temporary = std.testing.tmpDir(.{});

        const arena = ward.arena.allocator();
        const root = try ward.temporary.dir.realPathFileAlloc(std.testing.io, ".", arena);

        ward.disk = try files_module.Disk.open(std.testing.io, root);

        var project: routes.Project = .{
            .connection = &ward.harness.fixture.connection,
            .auth = &ward.harness.auth,
            .io = std.testing.io,
        };

        ward.sealed_buffer = try std.testing.allocator.alloc(u8, sealed_bodies.bytes);
        ward.pool = try std.testing.allocator.create(sealed_bodies.Pool);
        ward.pool.init(std.testing.io, ward.sealed_buffer);
        project.sealed_bodies = ward.pool;
        project.files = .{
            .disk = &ward.disk,
        };
        ward.flow = .{
            .inner = undefined,
        };
        ward.flow.inner.init(project, arena);
        _ = try ward.flow.call(
            "POST",
            "/admin/setup",
            "email=ada%40example.com&display_name=Ada&password=correct+horse+battery",
        );

        var system = ward.harness.ctx(.system);

        system.files = project.files;
        try ward.fill(&system);

        std.debug.assert(ward.letter.id.len > 0);
        std.debug.assert(ward.scan.id.len > 0);
    }

    fn fill(ward: *Ward, system: *sdk.Ctx) !void {
        std.debug.assert(system.files != null);

        try SDK.bootstrap(system);
        try plugin_types.apply(system, &.{ .{
            .owner = "clinic",
            .def = letters,
        }, .{
            .owner = "clinic",
            .def = scans,
        }, .{
            .owner = "clinic",
            .def = notes,
        } });

        _ = try SDK.dispatch(system, roles.Create, .{
            .name = "nurse",
            .label = "Nurse",
        });

        const png = try encode.sample_png(ward.arena.allocator(), 8, 4);

        ward.scanned = png;
        ward.letter = try upload(system, "upload0001", "letter", "kept.png", png);
        ward.scan = try upload(system, "upload0002", "scan", "kept.png", png);
        ward.pictures = .{
            try upload(system, "upload0003", "letter", "still.webp", samples.webp_transparent),
            try upload(system, "upload0004", "letter", "moving.webp", samples.webp_moving),
            try upload(system, "upload0005", "letter", "photo.avif", samples.avif),
        };
        _ = try SDK.dispatch(system, users.Create, .{
            .email = "writer@example.com",
            .display_name = "Writer",
            .password = "correct horse battery",
            .roles = &.{"editor"},
        });
        _ = try SDK.dispatch(system, users.Create, .{
            .email = "nurse@example.com",
            .display_name = "Nurse",
            .password = "correct horse battery",
            .roles = &.{ "editor", "nurse" },
        });
    }

    fn deinit(ward: *Ward) void {
        std.debug.assert(ward.letter.id.len > 0);

        ward.disk.close();
        ward.temporary.cleanup();
        ward.arena.deinit();
        ward.harness.deinit();
        std.testing.allocator.destroy(ward.pool);
        std.testing.allocator.free(ward.sealed_buffer);
        _ = Environment.unsetenv("PUBLR_SECRET_KEY");
    }

    fn upload(
        ctx: *sdk.Ctx,
        token: []const u8,
        into: []const u8,
        filename: []const u8,
        bytes: []const u8,
    ) !media.Item {
        std.debug.assert(token.len > 0);
        std.debug.assert(into.len > 0);

        try ctx.files.?.write(.incoming, token, bytes);

        return SDK.dispatch(ctx, media.Upload, .{
            .upload = token,
            .filename = filename,
            .type = into,
        });
    }

    /// Whoever was signed in out, somebody else in.
    fn change_person(ward: *Ward, email: []const u8) !void {
        std.debug.assert(ward.flow.cookie.len > 0);

        const before = ward.flow.cookie;

        ward.flow.cookie = "";
        _ = try ward.flow.call("POST", "/admin/login", try ward.print(login, .{email}));
        try std.testing.expect(ward.flow.cookie.len > 0);
        try std.testing.expect(!std.mem.eql(u8, before, ward.flow.cookie));
    }

    fn print(ward: *Ward, comptime template: []const u8, args: anytype) ![]const u8 {
        std.debug.assert(template.len > 0);

        return std.fmt.allocPrint(ward.arena.allocator(), template, args);
    }

    /// `/media/<key>` as whoever is signed in asks for it, `more` its other headers.
    fn served(ward: *Ward, item: media.Item, query: []const u8, more: []const u8) !Response {
        std.debug.assert(item.key.len > 0);

        const head = try ward.print(
            "GET /media/{s}{s} HTTP/1.1\r\nHost: h\r\nCookie: {s}\r\n{s}\r\n",
            .{ item.key, query, ward.flow.cookie, more },
        );

        return ward.flow.inner.call(head, "");
    }

    /// Publr itself, its answers in the test's own memory: a file of 8 MiB is more than the
    /// harness gives a call.
    fn system_ctx(ward: *Ward) sdk.Ctx {
        std.debug.assert(ward.letter.id.len > 0);

        var system = ward.harness.ctx(.system);

        system.arena = ward.arena.allocator();
        system.files = .{
            .disk = &ward.disk,
        };

        return system;
    }

    /// Whether a copy of the file is kept beside it.
    fn has_copy(ward: *Ward, item: media.Item) !bool {
        std.debug.assert(item.key.len > 0);

        var cache = ward.temporary.dir.openDir(std.testing.io, ".cache", .{
            .iterate = true,
        }) catch |err| return if (err == error.FileNotFound) false else err;
        defer cache.close(std.testing.io);

        const stem = std.fs.path.stem(item.key);
        var walk = try cache.walk(std.testing.allocator);
        defer walk.deinit();

        while (try walk.next(std.testing.io)) |entry| {
            if (std.mem.indexOf(u8, entry.path, stem) != null) {
                return true;
            }
        }

        return false;
    }

    /// The Media page, with the data its script starts from.
    fn library(ward: *Ward) ![]const u8 {
        std.debug.assert(ward.flow.cookie.len > 0);

        const page = try ward.flow.call("GET", "/admin/media", "");

        try std.testing.expectEqual(.ok, page.status);

        return page.body;
    }

    /// What a file's address answers, the id taken out of where it leads.
    fn file(ward: *Ward, id: []const u8) !Answer {
        std.debug.assert(id.len > 0);

        const arena = ward.arena.allocator();
        const path = try std.fmt.allocPrint(arena, "/admin/media/{s}", .{id});
        const response = try ward.flow.call("GET", path, "");
        const location = response.header("Location") orelse "";

        return .{
            .status = response.status,
            .location = try std.mem.replaceOwned(u8, arena, location, id, "ID"),
            .body = response.body,
        };
    }
};

fn has(body: []const u8, text: []const u8) bool {
    std.debug.assert(text.len > 0);

    return std.mem.indexOf(u8, body, text) != null;
}

/// Ways to ask for a file's address: its query, and the request's other headers.
const Ask = struct {
    query: []const u8 = "",
    more: []const u8 = "",
};
const none_match = "If-None-Match: *\r\n";
const asks = [_]Ask{
    .{},
    .{
        .query = "?download=1",
    },
    .{
        .query = "?w=4",
    },
    .{
        .query = "?w=99999999",
    },
    .{
        .more = "Range: bytes=0-7\r\n",
    },
    .{
        .more = "Range: bytes=900000-\r\n",
    },
    .{
        .more = none_match,
    },
    .{
        .query = "?w=4",
        .more = none_match,
    },
};

test "a file kept to a role is not there for others: whole, cut, resized, or already in a copy" {
    var ward: Ward = undefined;
    try ward.init();
    defer ward.deinit();

    try ward.change_person("nurse");
    try std.testing.expectEqual(.ok, (try ward.served(ward.letter, "", "")).status);

    const cut = try ward.served(ward.letter, "", "Range: bytes=0-7\r\n");

    try std.testing.expectEqual(.partial_content, cut.status);

    // The nurse's asking leaves a copy: it answers nobody else.
    const small = try ward.served(ward.letter, "?w=4", "");

    try std.testing.expectEqual(.ok, small.status);
    try std.testing.expectEqualStrings("private, no-store", small.header("Cache-Control").?);
    try std.testing.expect(try ward.has_copy(ward.letter));

    for (ward.pictures) |picture| {
        const copy = try ward.served(picture, "?w=4", "");

        try std.testing.expectEqual(.ok, copy.status);
        try std.testing.expectEqualStrings("private, no-store", copy.header("Cache-Control").?);
        try std.testing.expect(try ward.has_copy(picture));
    }

    try ward.change_person("writer");
    try expect_closed(&ward);

    ward.flow.cookie = "";
    try expect_closed(&ward);
}

fn expect_closed(ward: *Ward) !void {
    std.debug.assert(ward.letter.key.len > 0);
    std.debug.assert(ward.scan.key.len > 0);

    for ([_]media.Item{ ward.letter, ward.scan } ++ ward.pictures) |item| {
        for (asks) |ask| {
            const response = try ward.served(item, ask.query, ask.more);

            try std.testing.expectEqual(.not_found, response.status);
            try std.testing.expectEqualStrings("Not Found", response.body);
            try std.testing.expect(response.header("ETag") == null);
        }
    }
}

test "a sealed picture goes out opened and whole however it is asked, no copy of it kept" {
    var ward: Ward = undefined;
    try ward.init();
    defer ward.deinit();

    try ward.change_person("nurse");

    for (asks) |ask| {
        const response = try ward.served(ward.scan, ask.query, ask.more);

        try std.testing.expectEqual(.ok, response.status);
        try std.testing.expectEqualStrings("image/png", response.header("Content-Type").?);
        try std.testing.expectEqualSlices(u8, ward.scanned, response.body);
    }

    var system = ward.harness.ctx(.system);

    system.files = .{
        .disk = &ward.disk,
    };

    const read = try SDK.dispatch(&system, media.Read, .{
        .key = ward.scan.key,
        .width = 4,
    });

    try std.testing.expectEqual(ward.scanned.len, read.size);
    try std.testing.expect(!try ward.has_copy(ward.scan));
}

test "the media page leaves out the types kept to roles somebody does not hold" {
    var ward: Ward = undefined;
    try ward.init();
    defer ward.deinit();

    const whole = try ward.library();
    const count = "&quot;,&quot;count&quot;:";

    try std.testing.expect(has(whole, "/admin/media/types/letter" ++ count ++ "4"));
    try std.testing.expect(has(whole, "/admin/media/types/scan" ++ count ++ "1"));

    try ward.change_person("writer");

    const seen = try ward.library();

    try std.testing.expect(!has(seen, "/admin/media/types/letter"));
    try std.testing.expect(!has(seen, "/admin/media/types/scan"));
}

test "a kept file's address in the admin answers as one of no file, its type unsaid" {
    var ward: Ward = undefined;
    try ward.init();
    defer ward.deinit();

    const opened = try ward.file(ward.scan.id);

    try std.testing.expectEqualStrings("/admin/media/types/scan/ID", opened.location);

    try ward.change_person("writer");

    const none = try ward.file("0190a1b2c3d40001a1b2c3d4");

    try std.testing.expectEqual(.not_found, none.status);

    for ([_][]const u8{ ward.letter.id, ward.scan.id }) |id| {
        const kept = try ward.file(id);

        try std.testing.expectEqual(none.status, kept.status);
        try std.testing.expectEqualStrings(none.location, kept.location);
        try std.testing.expect(!has(kept.body, "kept.png"));
    }
}

fn expect_refused(system: *sdk.Ctx, key: []const u8, status: u16) !void {
    std.debug.assert(key.len > 0);
    std.debug.assert(status >= 400);

    system.failure = null;

    try std.testing.expectError(error.Failed, SDK.dispatch(system, media.Read, .{
        .key = key,
    }));
    try std.testing.expectEqual(status, system.failure.?.status);

    system.failure = null;
}

test "media.read: a sealed file of 8 MiB answers, a larger one says where to fetch it" {
    var ward: Ward = undefined;
    try ward.init();
    defer ward.deinit();

    var system = ward.system_ctx();
    const most = media.read.read_bytes_max;
    const bytes = try system.arena.alloc(u8, 2 * most);

    @memset(bytes, 'a');
    @memcpy(bytes[0..5], "%PDF-");

    // 1,000 more still fits what is read of a sealed file; twice as large does not.
    for ([_]usize{ most + 1, most + 500, most + 1000, 2 * most }) |size| {
        const item = try Ward.upload(&system, "upload0006", "scan", "large.pdf", bytes[0..size]);

        try expect_refused(&system, item.key, 413);
    }

    const whole = try Ward.upload(&system, "upload0006", "scan", "large.pdf", bytes[0..most]);
    const read = try SDK.dispatch(&system, media.Read, .{
        .key = whole.key,
    });

    try std.testing.expectEqual(@as(u64, most), read.size);
}

test "media.read: a file sealed on a device answers as it is kept, up to 8 MiB" {
    var ward: Ward = undefined;
    try ward.init();
    defer ward.deinit();

    var system = ward.system_ctx();
    const files = system.files.?;
    const most = media.read.read_bytes_max;
    const bytes = try system.arena.alloc(u8, most);

    @memset(bytes, 'a');

    // As many bytes as sealed are the most one answer carries.
    const fits = most - (sealed_file.sealed_size(most, 0) - most);

    for ([_]u64{ fits, fits + 1 }) |size| {
        const plain = bytes[0..@intCast(size)];
        const sealed = try sealed_file.seal(system.arena, system.io, @splat(5), "", plain);
        const item = try media.upload.keep_sealed(&system, files, notes, sealed);

        if (size > fits) {
            try expect_refused(&system, item.key, 413);
            continue;
        }

        const read = try SDK.dispatch(&system, media.Read, .{
            .key = item.key,
        });

        try std.testing.expectEqual(@as(u64, most), read.size);
        try std.testing.expectEqualStrings("application/octet-stream", read.mime_type);
    }
}

test "a sealed file emptied, cut or changed on disk is refused, never a crash" {
    var ward: Ward = undefined;
    try ward.init();
    defer ward.deinit();

    try ward.change_person("nurse");

    var system = ward.system_ctx();
    const files = system.files.?;
    const key = ward.scan.key;
    const sealed = try files.read(system.arena, .files, key, 1 << 20);

    for (0..sealed.len) |cut| {
        try files.write(.files, key, sealed[0..cut]);
        try expect_refused(&system, key, 503);

        const served = try ward.served(ward.scan, "", "");

        // Cut past its head it starts to open, then stops: never as a whole file.
        try std.testing.expect(served.status != .ok);
        try std.testing.expect(!has(served.body, ward.scanned[0..8]));
    }

    sealed[sealed.len - 1] ^= 1;
    try files.write(.files, key, sealed);
    try expect_refused(&system, key, 503);

    sealed[sealed.len - 1] ^= 1;
    try files.write(.files, key, sealed);

    const again = try ward.served(ward.scan, "", "");

    try std.testing.expectEqualSlices(u8, ward.scanned, again.body);
}
