//! A type of files kept to some staff roles (`.roles`): every way to a file of it, for an
//! editor without the role, the nurse who holds it and an administrator.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const model = @import("../../model.zig");
const store = @import("../../store.zig");
const files_module = @import("../../lib/files.zig");
const registry = @import("../../server/registry.zig");
const plugin_types = @import("../../sdk/plugin/types.zig");
const media = @import("../media.zig");
const record = @import("../record.zig");
const access = @import("../access.zig");
const snapshot = @import("../snapshot.zig");
const role = @import("../role.zig");
const trash = @import("../trash.zig");
const large_images = @import("../health/large_images.zig");

const SDK = registry.SDK;
const Ctx = sdk.Ctx;
const expect = std.testing.expect;
const not_found = error.NotFound;

/// A clinic's letters: private files for nurses, one uploaded, and one of the library.
const Clinic = struct {
    harness: sdk.testing.Harness,
    temporary: std.testing.TmpDir,
    root: [:0]u8,
    disk: files_module.Disk,
    letter: media.Item,
    library: media.Item,

    fn init(clinic: *Clinic) !void {
        std.debug.assert(letters.roles.len > 0);

        try clinic.harness.init();
        clinic.temporary = std.testing.tmpDir(.{});
        clinic.root = try clinic.temporary.dir.realPathFileAlloc(
            std.testing.io,
            ".",
            std.testing.allocator,
        );
        clinic.disk = try files_module.Disk.open(std.testing.io, clinic.root);

        var system = clinic.ctx(.system);

        try SDK.bootstrap(&system);
        try plugin_types.apply(&system, &.{.{
            .owner = "clinic",
            .def = letters,
        }});

        clinic.letter = try clinic.upload("upload0001", "Ada.txt", letters.handle);
        clinic.library = try clinic.upload("upload0002", "Notes.txt", "media");
        try store.media.set_private(system.db, clinic.library.id, true);
    }

    fn deinit(clinic: *Clinic) void {
        std.debug.assert(clinic.letter.id.len > 0);

        clinic.disk.close();
        std.testing.allocator.free(clinic.root);
        clinic.temporary.cleanup();
        clinic.harness.deinit();
    }

    fn upload(clinic: *Clinic, token: []const u8, name: []const u8, into: []const u8) !media.Item {
        var system = clinic.ctx(.system);

        try system.files.?.write(.incoming, token, "Peanuts");

        return SDK.dispatch(&system, media.Upload, .{
            .upload = token,
            .filename = name,
            .type = into,
        });
    }

    fn ctx(clinic: *Clinic, caller: sdk.Caller) Ctx {
        var made = clinic.harness.ctx(caller);

        made.files = .{
            .disk = &clinic.disk,
        };

        return made;
    }

    fn person(clinic: *Clinic, id: []const u8, roles: []const []const u8) Ctx {
        std.debug.assert(id.len > 0);

        return clinic.ctx(.{
            .user = .{
                .id = id,
                .roles = roles,
            },
        });
    }

    fn editor(clinic: *Clinic) Ctx {
        return clinic.person("u_ed", &.{"editor"});
    }

    fn nurse(clinic: *Clinic) Ctx {
        return clinic.person("u_nina", &.{ "editor", "nurse" });
    }

    fn administrator(clinic: *Clinic) Ctx {
        return clinic.person("u_ann", &.{"admin"});
    }
};

const letters: model.content_type.Def = .{
    .handle = "letter",
    .name = "Letter",
    .kind = .media,
    .roles = &.{"nurse"},
    .fields = &.{.{
        .name = "title",
        .label = "Title",
        .kind = "string",
    }},
};

test "a file kept to a role opens at its address for whoever holds it, and administrators" {
    var clinic: Clinic = undefined;
    try clinic.init();
    defer clinic.deinit();

    const asked: media.File.In = .{
        .key = clinic.letter.key,
    };
    var editor = clinic.editor();
    var nurse = clinic.nurse();
    var administrator = clinic.administrator();

    _ = try SDK.dispatch(&nurse, media.File, asked);
    _ = try SDK.dispatch(&administrator, media.File, asked);
    _ = try SDK.dispatch(&editor, media.File, .{
        .key = clinic.library.key,
    });
    try std.testing.expectError(not_found, SDK.dispatch(&editor, media.File, asked));
}

test "a file kept to a role still opens for its sender, and for whoever access names" {
    var clinic: Clinic = undefined;
    try clinic.init();
    defer clinic.deinit();

    const asked: media.File.In = .{
        .key = clinic.letter.key,
    };
    var editor = clinic.editor();
    var sender = clinic.person("u_sam", &.{"editor"});
    var nurse = clinic.nurse();

    try store.media.set_sender(nurse.db, clinic.letter.id, "u_sam");
    _ = try SDK.dispatch(&sender, media.File, asked);

    _ = try SDK.dispatch(&nurse, access.Give, .{
        .record = clinic.letter.id,
        .who = "person:u_ed",
    });
    _ = try SDK.dispatch(&editor, media.File, asked);
}

test "a file kept to a role is read, listed and named to nobody else" {
    var clinic: Clinic = undefined;
    try clinic.init();
    defer clinic.deinit();

    var editor = clinic.editor();
    var nurse = clinic.nurse();
    const id = clinic.letter.id;

    _ = try SDK.dispatch(&nurse, media.view.View, .{
        .id = id,
    });
    _ = try SDK.dispatch(&nurse, media.Get, .{
        .id = id,
    });
    try std.testing.expectError(not_found, SDK.dispatch(&editor, media.Read, .{
        .key = clinic.letter.key,
    }));
    try std.testing.expectError(not_found, SDK.dispatch(&editor, media.List, .{
        .type = "letter",
    }));
    try std.testing.expectError(not_found, SDK.dispatch(&editor, media.Get, .{
        .id = id,
    }));
    try std.testing.expectError(not_found, SDK.dispatch(&editor, record.Get, .{
        .id = id,
    }));
    try std.testing.expectError(not_found, SDK.dispatch(&editor, media.view.View, .{
        .id = id,
    }));
}

test "a file kept to a role is in no search, list of records or query of others" {
    var clinic: Clinic = undefined;
    try clinic.init();
    defer clinic.deinit();

    var editor = clinic.editor();

    const found = try SDK.dispatch(&editor, record.List, .{
        .search = "Ada",
    });

    try expect(found.records.len == 0);

    for ([_][]const u8{
        "*[title == \"Ada\"]",
        "*[_type == \"letter\"]",
        "count(*[_type == \"letter\"]) > 0",
    }) |asked| {
        const answer = SDK.dispatch(&editor, record.Query, .{
            .query = asked,
        }) catch |err| {
            try expect(err == error.Denied or err == error.Failed or err == error.Invalid or
                err == not_found);
            continue;
        };
        const text = try answer.result.to_text(editor.arena);

        try expect(std.mem.indexOf(u8, text, "Ada") == null);
        try expect(std.mem.indexOf(u8, text, "true") == null);
    }

    try std.testing.expectError(not_found, SDK.dispatch(&editor, snapshot.List, .{
        .id = clinic.letter.id,
    }));
}

test "a file kept to a role is changed, moved and removed by nobody else" {
    var clinic: Clinic = undefined;
    try clinic.init();
    defer clinic.deinit();

    var editor = clinic.editor();
    const ids: []const []const u8 = &.{clinic.letter.id};

    try std.testing.expectError(not_found, SDK.dispatch(&editor, media.Update, .{
        .id = clinic.letter.id,
        .title = "Bob",
    }));
    try std.testing.expectError(not_found, SDK.dispatch(&editor, media.Update, .{
        .id = clinic.letter.id,
        .private = true,
    }));
    try std.testing.expectError(not_found, SDK.dispatch(&editor, media.Move, .{
        .ids = ids,
        .folder = "",
    }));
    try std.testing.expectError(not_found, SDK.dispatch(&editor, media.Tag, .{
        .ids = ids,
        .tag = "seen",
    }));
    try std.testing.expectError(not_found, SDK.dispatch(&editor, media.Delete, .{
        .ids = ids,
    }));
}

test "a file kept to a role is destroyed by nobody else" {
    var clinic: Clinic = undefined;
    try clinic.init();
    defer clinic.deinit();

    var editor = clinic.editor();

    try std.testing.expectError(not_found, SDK.dispatch(&editor, media.Destroy, .{
        .ids = &.{clinic.letter.id},
    }));
}

test "nobody opens a file kept to a role to themselves" {
    var clinic: Clinic = undefined;
    try clinic.init();
    defer clinic.deinit();

    var editor = clinic.editor();

    try std.testing.expectError(not_found, SDK.dispatch(&editor, access.Give, .{
        .record = clinic.letter.id,
        .who = "person:u_ed",
    }));
}

test "nobody adds a file to a type kept to a role they do not hold" {
    var clinic: Clinic = undefined;
    try clinic.init();
    defer clinic.deinit();

    var editor = clinic.editor();

    try editor.files.?.write(.incoming, "upload0003", "Milk");
    try std.testing.expectError(not_found, SDK.dispatch(&editor, media.Upload, .{
        .upload = "upload0003",
        .filename = "Ben.txt",
        .type = "letter",
    }));
}

/// Somebody with a role of the site's own that grants `grants`, among others.
fn keeper_of(
    clinic: *Clinic,
    grants: []const []const u8,
    id: []const u8,
    roles: []const []const u8,
) !Ctx {
    std.debug.assert(roles.len > 0);
    std.debug.assert(grants.len > 0);

    var administrator = clinic.administrator();

    _ = try SDK.dispatch(&administrator, role.Create, .{
        .name = "keeper",
        .label = "Keeper",
        .grants = grants,
    });

    return clinic.person(id, roles);
}

test "a deleted file kept to a role is not in the trash of others, nor restored by them" {
    var clinic: Clinic = undefined;
    try clinic.init();
    defer clinic.deinit();

    var keeper = try keeper_of(&clinic, &.{"trash.*"}, "u_kay", &.{ "editor", "keeper" });
    var nurse = clinic.person("u_nina", &.{ "editor", "nurse", "keeper" });
    var administrator = clinic.administrator();

    _ = try SDK.dispatch(&administrator, media.Delete, .{
        .ids = &.{ clinic.letter.id, clinic.library.id },
    });

    const whole = try SDK.dispatch(&administrator, trash.List, .{});
    const seen = try SDK.dispatch(&keeper, trash.List, .{});

    try std.testing.expectEqual(2, whole.total);
    try std.testing.expectEqual(2, (try SDK.dispatch(&nurse, trash.List, .{})).total);
    try std.testing.expectEqual(1, seen.total);
    try std.testing.expectEqual(1, seen.entries.len);
    try std.testing.expectEqualStrings(clinic.library.id, seen.entries[0].key);

    var letter: []const u8 = "";

    for (whole.entries) |entry| {
        if (std.mem.eql(u8, entry.key, clinic.letter.id)) {
            letter = entry.id;
        }
    }

    try std.testing.expectError(not_found, SDK.dispatch(&keeper, trash.Restore, .{
        .id = letter,
    }));
    try std.testing.expectError(not_found, SDK.dispatch(&keeper, trash.Remove, .{
        .id = letter,
    }));
    try std.testing.expectEqual(1, (try SDK.dispatch(&keeper, trash.Empty, .{})).removed);
    _ = try SDK.dispatch(&nurse, trash.Restore, .{
        .id = letter,
    });
    _ = try SDK.dispatch(&nurse, media.Get, .{
        .id = clinic.letter.id,
    });
}

test "a large image kept to a role is in the list of Health for whoever holds it alone" {
    var clinic: Clinic = undefined;
    try clinic.init();
    defer clinic.deinit();

    var keeper = try keeper_of(&clinic, &.{"health.*"}, "u_kay", &.{ "editor", "keeper" });
    var nurse = clinic.person("u_nina", &.{ "nurse", "keeper" });
    var administrator = clinic.administrator();

    try large_images.fixture.add(keeper.db, .{
        .record = "m_letter",
        .filename = "ada.png",
        .mime_type = "image/png",
        .size = 20 << 20,
        .type = letters.handle,
    });

    const Large = large_images.LargeImages;

    try std.testing.expectEqual(1, (try SDK.dispatch(&administrator, Large, .{})).images.len);
    try std.testing.expectEqual(1, (try SDK.dispatch(&nurse, Large, .{})).images.len);
    try std.testing.expectEqual(0, (try SDK.dispatch(&keeper, Large, .{})).images.len);
}
