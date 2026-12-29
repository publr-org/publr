const std = @import("std");
const sdk = @import("../../sdk.zig");
const registry = @import("../../server/registry.zig");
const store = @import("../../store.zig");
const record = @import("../record.zig");
const term = @import("../term.zig");
const taxonomy = @import("../taxonomy.zig");
const content_type = @import("../content_type.zig");
const model_content_type = @import("../../model/content_type.zig");
const custom_fields = @import("../custom_fields.zig");
const role = @import("../role.zig");
const user = @import("../user.zig");
const snapshot = @import("../snapshot.zig");
const Put = @import("put.zig").Put;
const deps = @import("../../lib/deps.zig");
const Json = @import("../../publr/operation.zig").Json;

const SDK = registry.SDK;
const stored_rows = store.stored_rows;

fn rows_of(ctx: *sdk.Ctx, kind: stored_rows.Kind, id: []const u8) ![]const u8 {
    std.debug.assert(id.len > 0);

    return stored_rows.read(ctx.db, ctx.arena, stored_rows.shape_of(kind), id);
}

fn put_one(ctx: *sdk.Ctx, kind: stored_rows.Kind, id: []const u8, rows: []const u8) ![]const u8 {
    std.debug.assert(id.len > 0);

    const out = try SDK.dispatch(ctx, Put, .{
        .units = &.{.{
            .kind = @tagName(kind),
            .id = id,
            .rows = try Json.from_text(std.heap.page_allocator, rows),
        }},
    });

    std.debug.assert(out.put.len == 1);

    return out.put[0].outcome;
}

/// Removed, put back with its id, and put again changing nothing.
fn round_trip(ctx: *sdk.Ctx, kind: stored_rows.Kind, id: []const u8) !void {
    std.debug.assert(id.len > 0);

    const kept = try rows_of(ctx, kind, id);

    try std.testing.expect(!std.mem.eql(u8, kept, "{}"));
    try std.testing.expectEqualStrings("removed", try put_one(ctx, kind, id, "{}"));
    try std.testing.expectEqualStrings("{}", try rows_of(ctx, kind, id));
    try std.testing.expectEqualStrings("unchanged", try put_one(ctx, kind, id, "{}"));
    try std.testing.expectEqualStrings("added", try put_one(ctx, kind, id, kept));
    try std.testing.expectEqualStrings(kept, try rows_of(ctx, kind, id));
    try std.testing.expectEqualStrings("unchanged", try put_one(ctx, kind, id, kept));
}

fn index_revision(ctx: *sdk.Ctx) !u64 {
    std.debug.assert(ctx.db.transaction_depth == 0);

    var index: deps.Index = .{
        .db = ctx.db,
        .options = .{
            .quiet_ms = deps.quiet_ms,
        },
    };

    return index.revision();
}

fn changes_since(ctx: *sdk.Ctx, after: u64) ![]const []const u8 {
    std.debug.assert(ctx.db.transaction_depth == 0);

    var index: deps.Index = .{
        .db = ctx.db,
        .options = .{
            .quiet_ms = deps.quiet_ms,
        },
    };

    return (try index.changes_since(ctx.arena, after)).keys;
}

fn has(keys: []const []const u8, key: []const u8) bool {
    std.debug.assert(key.len > 0);

    for (keys) |each| {
        if (std.mem.eql(u8, each, key)) {
            return true;
        }
    }

    return false;
}

fn title_of(ctx: *sdk.Ctx, id: []const u8) ![]const u8 {
    const got = try SDK.dispatch(ctx, record.Get, .{
        .id = id,
    });

    return got.record.title;
}

test "project.put puts a record as kept elsewhere: a person's change, plugins and admins only" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);
    try SDK.bootstrap(&system);
    try record.fixture.post_type(&system);

    var admin = harness.ctx(.{
        .user = .{
            .id = "u_admin",
            .roles = &.{"admin"},
        },
    });
    var editor = harness.ctx(.{
        .user = .{
            .id = "u_ed",
            .roles = &.{"editor"},
        },
    });
    const created = try SDK.dispatch(&admin, record.Create, .{
        .type = "post",
        .document = .example_of("{\"title\":\"Hello\",\"body\":\"x\"}"),
    });
    _ = try SDK.dispatch(&admin, record.Publish, .{
        .id = created.id,
    });
    const kept = try rows_of(&admin, .record, created.id);

    _ = try SDK.dispatch(&admin, record.Save, .{
        .id = created.id,
        .document = .example_of("{\"title\":\"Hi\",\"body\":\"x\"}"),
    });
    _ = try SDK.dispatch(&admin, record.Publish, .{
        .id = created.id,
    });

    try std.testing.expectError(error.Denied, put_one(&editor, .record, created.id, kept));
    try std.testing.expectEqualStrings("replaced", try put_one(&admin, .record, created.id, kept));

    const revisions = try SDK.dispatch(&admin, snapshot.List, .{
        .id = created.id,
        .kind = "revision",
        .documents = true,
    });

    try std.testing.expectEqualStrings("Hello", try title_of(&admin, created.id));
    // The live "Hi" it replaced is kept, as a publish would keep it.
    try std.testing.expectEqualStrings("Hi", revisions.snapshots[0].title);
    try std.testing.expectEqualStrings("unchanged", try put_one(&admin, .record, created.id, kept));
    const foreign = put_one(&admin, .record, created.id, "{\"users\":[]}");

    try std.testing.expectError(error.Invalid, foreign);
    try std.testing.expectError(error.Invalid, SDK.dispatch(&admin, Put, .{
        .units = &.{.{
            .kind = "media",
            .id = created.id,
            .rows = .example_of("{}"),
        }},
    }));

    try round_trip(&admin, .record, created.id);
    try std.testing.expectEqualStrings("Hello", try title_of(&admin, created.id));
}

test "project.put puts every kind with its id: removed, back, and unchanged when run again" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);
    try SDK.bootstrap(&system);

    var admin = harness.ctx(.{
        .user = .{
            .id = "u_admin",
            .roles = &.{"admin"},
        },
    });
    var editor = harness.ctx(.{
        .user = .{
            .id = "u_ed",
            .roles = &.{"editor"},
        },
    });
    const note = try SDK.dispatch(&admin, content_type.Create, .{
        .definition = try model_content_type.read(
            admin.arena,
            "{\"handle\":\"note\",\"name\":\"Note\",\"fields\":[{\"name\":" ++
                "\"title\",\"label\":\"Title\",\"kind\":\"string\"}]}",
        ),
    });
    const topics = try SDK.dispatch(&admin, taxonomy.Create, .{
        .definition = try model_content_type.read(
            admin.arena,
            "{\"handle\":\"topic\",\"name\":\"Topic\",\"title_field\":\"name\"," ++
                "\"fields\":[{\"name\":\"name\",\"label\":\"Name\",\"kind\":\"string\"}]}",
        ),
    });
    const filed = try SDK.dispatch(&admin, term.Create, .{
        .taxonomy = "topic",
        .document = .example_of("{\"name\":\"Zig\"}"),
    });

    _ = try SDK.dispatch(&admin, custom_fields.Update, .{
        .group = "user",
        .definition = try model_content_type.read(
            admin.arena,
            "{\"handle\":\"user\",\"name\":\"User fields\",\"kind\":\"component\"," ++
                "\"title_field\":\"\",\"fields\":[{\"name\":\"bio\",\"label\":\"Bio\"," ++
                "\"kind\":\"text\"}]}",
        ),
    });
    _ = try SDK.dispatch(&admin, role.Create, .{
        .name = "reviewer",
        .label = "Reviewer",
    });

    const person = try SDK.dispatch(&admin, user.Create, .{
        .email = "ada@example.com",
        .display_name = "Ada",
        .roles = &.{"editor"},
    });

    // A member's user type travels with the account.
    try std.testing.expect(try store.user_types.add(admin.db, person.user_id, "member"));
    try std.testing.expect(std.mem.indexOf(
        u8,
        try rows_of(&admin, .user, person.user_id),
        "\"user_types\":[{\"user_id\":",
    ) != null);

    try round_trip(&admin, .term, filed.id);
    try round_trip(&admin, .taxonomy, topics.id);
    try round_trip(&admin, .content_type, note.id);
    try round_trip(&admin, .field_group, "user");
    try round_trip(&admin, .role, "reviewer");
    try round_trip(&admin, .user, person.user_id);

    const internal =
        \\{"internal_records":[{"id":"i1","plugin":"shelf","app":"","kind":"bin","document":"{}",
        \\ "version":1,"created_at":1,"updated_at":2}],
        \\ "internal_record_values":[{"record":"i1","field":"sku","value":"A1"}]}
    ;
    const plugin =
        \\{"sandboxed_plugins":[{"name":"shelf","version":"0.1.0","hash":"ab","manifest":"{}",
        \\ "enabled":0,"granted":"[]","denied":"[]","grants":"{}","next_version":null,
        \\ "next_hash":null,"next_manifest":null,"previous_version":null,"previous_hash":null,
        \\ "previous_manifest":null,"installed_at":1,"updated_at":2}]}
    ;

    const before_internal = try index_revision(&admin);

    try std.testing.expectEqualStrings("added", try put_one(&admin, .internal, "i1", internal));

    // A page that showed what is worked out from it rebuilds.
    const raised = try changes_since(&admin, before_internal);

    try std.testing.expect(has(raised, "internal:shelf/bin/i1"));
    try std.testing.expect(has(raised, "internal:shelf/bin"));
    try round_trip(&admin, .internal, "i1");
    try std.testing.expectEqualStrings("added", try put_one(&admin, .plugin, "shelf", plugin));

    // Its manifest follows from its module: never read, kept by a put that leaves it out.
    const kept = try admin.arena.dupe(u8, try rows_of(&admin, .plugin, "shelf"));

    try std.testing.expect(std.mem.indexOf(u8, kept, "manifest") == null);
    try std.testing.expectEqualStrings("unchanged", try put_one(&admin, .plugin, "shelf", kept));
    try std.testing.expectEqualStrings("removed", try put_one(&admin, .plugin, "shelf", "{}"));
    // Gone, its module's manifest must come with it.
    try std.testing.expectError(error.Sqlite, put_one(&admin, .plugin, "shelf", kept));
    try std.testing.expectEqualStrings("added", try put_one(&admin, .plugin, "shelf", plugin));
    try std.testing.expectEqualStrings(kept, try rows_of(&admin, .plugin, "shelf"));
    try std.testing.expectError(error.Denied, put_one(&editor, .plugin, "shelf", "{}"));
}

test "project.put carries a file's row with its record; removing it keeps it in the trash" {
    const files_module = @import("../../lib/files.zig");
    const upload = @import("../media/upload.zig");
    const media_edit = @import("../media/edit.zig");
    const trash = @import("../trash.zig");
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();

    const root = try temporary.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);

    var disk = try files_module.Disk.open(std.testing.io, root);
    defer disk.close();

    var system = harness.ctx(.system);
    system.files = .{
        .disk = &disk,
    };
    try SDK.bootstrap(&system);
    try system.files.?.write(.incoming, "upload0001", "plain words");

    const notes = try SDK.dispatch(&system, upload.Upload, .{
        .upload = "upload0001",
        .filename = "notes.txt",
    });
    const kept = try system.arena.dupe(u8, try rows_of(&system, .record, notes.id));

    try std.testing.expect(std.mem.indexOf(u8, kept, "\"media\":[{\"record\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, kept, "\"filename\":\"notes.txt\"") != null);

    // Rows that leave the file's row out leave it as it is.
    const end = std.mem.indexOf(u8, kept, ",\"media\":").?;
    const without = try std.fmt.allocPrint(system.arena, "{s}}}", .{kept[0..end]});

    const left_out = try put_one(&system, .record, notes.id, without);

    try std.testing.expectEqualStrings("unchanged", left_out);

    // Removed: into the trash with its file set aside, as `media.delete` leaves it.
    try std.testing.expectEqualStrings("removed", try put_one(&system, .record, notes.id, "{}"));

    const listed = try SDK.dispatch(&system, trash.List, .{});

    try std.testing.expectEqual(@as(usize, 1), listed.entries.len);
    try std.testing.expectEqualStrings("File notes.txt", listed.entries[0].label);
    try std.testing.expectError(
        error.NotFound,
        system.files.?.read(std.testing.allocator, .files, notes.key, 1024),
    );

    const trashed = try system.files.?.read(std.testing.allocator, .trash, notes.key, 1024);
    defer std.testing.allocator.free(trashed);

    try std.testing.expectEqualStrings("plain words", trashed);

    // Put back, its row is back with it, the file where the caller put it.
    try system.files.?.write(.files, notes.key, "plain words");
    try std.testing.expectEqualStrings("added", try put_one(&system, .record, notes.id, kept));
    try std.testing.expectEqualStrings(kept, try rows_of(&system, .record, notes.id));

    // Back in the library, so what the trash kept of it goes.
    const emptied = try SDK.dispatch(&system, trash.List, .{});

    try std.testing.expectEqual(@as(usize, 0), emptied.entries.len);
    try std.testing.expectError(
        error.NotFound,
        system.files.?.read(std.testing.allocator, .trash, notes.key, 1024),
    );

    const got = try SDK.dispatch(&system, media_edit.Get, .{
        .id = notes.id,
    });

    try std.testing.expectEqualStrings("notes.txt", got.media.filename);

    // Put naming another file: the one it no longer names goes.
    const other = "2026/11/other-ab12.txt";
    const moved = try std.mem.replaceOwned(u8, system.arena, kept, notes.key, other);

    try system.files.?.write(.files, other, "plain words");
    try std.testing.expectEqualStrings("replaced", try put_one(&system, .record, notes.id, moved));
    try std.testing.expectError(
        error.NotFound,
        system.files.?.read(std.testing.allocator, .files, notes.key, 1024),
    );
}

test "project.put lands many records in one call within one request's memory" {
    const count = 500;
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);
    try SDK.bootstrap(&system);
    try record.fixture.post_type(&system);

    // The definitions read once per request, as a server keeps them.
    var definitions: sdk.DefinitionCache = .{};
    definitions.begin(harness.fixed.allocator());
    defer definitions.end();

    var admin = harness.ctx(.{
        .user = .{
            .id = "u_admin",
            .roles = &.{"admin"},
        },
    });
    admin.definitions = &definitions;

    const units = try std.testing.allocator.alloc(@import("put.zig").Unit, count);
    defer std.testing.allocator.free(units);

    var made: u32 = 0;
    defer for (units[0..made]) |unit| {
        std.testing.allocator.free(unit.id);
    };

    // Each record made live, its rows kept as another copy keeps them, then changed and made
    // live again here: putting the kept rows replaces each live document. Every step runs in
    // a request of its own.
    for (units, 0..) |*unit, index| {
        const begun = harness.fixed.end_index;
        defer harness.fixed.end_index = begun;

        const first = try std.fmt.allocPrint(admin.arena, "{{\"title\":\"Post {d}\"," ++
            "\"body\":\"<p>Words of post {d}, as a person wrote them.</p>\",\"views\":{d}}}", .{
            index,
            index,
            index,
        });
        const created = try record.fixture.published(&admin, "post", first);
        const rows = try rows_of(&admin, .record, created.id);

        unit.* = .{
            .kind = "record",
            .id = try std.testing.allocator.dupe(u8, created.id),
            .rows = try Json.from_text(std.heap.page_allocator, rows),
        };
        made += 1;

        const second = try std.fmt.allocPrint(admin.arena, "{{\"title\":\"Post {d} again\"," ++
            "\"body\":\"<p>Changed here.</p>\"}}", .{index});

        _ = try SDK.dispatch(&admin, record.Save, .{
            .id = created.id,
            .document = try Json.from_text(std.heap.page_allocator, second),
        });
        _ = try SDK.dispatch(&admin, record.Publish, .{
            .id = created.id,
        });
    }

    // The merge's one call, in a request's memory, inside the plugin's own operation as a
    // merge calls it (the activity entry is that operation's): every record lands.
    harness.fixed.reset();
    definitions.begin(harness.fixed.allocator());

    var merging: sdk.trail.Trail = .{
        .root = 1,
        .arena = harness.fixed.allocator(),
    };

    admin.trail = &merging;

    const out = try SDK.dispatch(&admin, Put, .{
        .units = units,
    });

    try std.testing.expectEqual(@as(usize, count), out.put.len);

    for (out.put) |done| {
        try std.testing.expectEqualStrings("replaced", done.outcome);
    }

    // What the call keeps is its answer and what each record was, never what each landing
    // read: about half a kilobyte a record, where each kept some 30 before.
    try std.testing.expect(harness.fixed.end_index < sdk.testing.harness_arena_bytes / 4);

    admin.trail = null;

    try std.testing.expectEqualStrings("Post 0", try title_of(&admin, units[0].id));
    try std.testing.expectEqualStrings("Post 499", try title_of(&admin, units[count - 1].id));
}

/// A published post, its rows kept, then changed and published again here: putting the kept
/// rows replaces the live "Hi" with "Hello".
const Post = struct {
    id: []const u8,
    kept: []const u8,
};

fn changed_post(admin: *sdk.Ctx) !Post {
    std.debug.assert(admin.db.transaction_depth == 0);

    const hello = "{\"title\":\"Hello\",\"body\":\"x\"}";
    const created = try record.fixture.published(admin, "post", hello);
    const kept = try rows_of(admin, .record, created.id);

    _ = try SDK.dispatch(admin, record.Save, .{
        .id = created.id,
        .document = .example_of("{\"title\":\"Hi\",\"body\":\"x\"}"),
    });
    _ = try SDK.dispatch(admin, record.Publish, .{
        .id = created.id,
    });

    std.debug.assert(kept.len > 2);

    return .{
        .id = created.id,
        .kept = kept,
    };
}

fn revisions_of(admin: *sdk.Ctx, id: []const u8) !u32 {
    std.debug.assert(id.len > 0);

    const listed = try SDK.dispatch(admin, snapshot.List, .{
        .id = id,
        .kind = "revision",
    });

    return @intCast(listed.snapshots.len);
}

fn put_more(admin: *sdk.Ctx, id: []const u8, kept: []const u8) !void {
    std.debug.assert(id.len > 0);

    const out = try SDK.dispatch(admin, Put, .{
        .units = &.{.{
            .kind = "record",
            .id = id,
            .rows = try Json.from_text(std.heap.page_allocator, kept),
        }},
        .more = true,
    });

    try std.testing.expectEqualStrings("replaced", out.put[0].outcome);
}

test "project.put with more: the rows put at once, the units landing with the last call" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);
    try SDK.bootstrap(&system);
    try record.fixture.post_type(&system);

    var admin = harness.ctx(.{
        .user = .{
            .id = "u_admin",
            .roles = &.{"admin"},
        },
    });
    const post = try changed_post(&admin);
    const before = try revisions_of(&admin, post.id);

    // One write of two calls, as a merge makes it.
    var write = try admin.db.transaction();
    errdefer write.rollback();

    try put_more(&admin, post.id, post.kept);
    // Put, not landed yet: the live "Hi" it replaced is kept only once the write ends.
    try std.testing.expectEqualStrings("Hello", try title_of(&admin, post.id));
    try std.testing.expectEqual(before, try revisions_of(&admin, post.id));

    const last = try SDK.dispatch(&admin, Put, .{
        .units = &.{},
    });

    try std.testing.expectEqual(@as(usize, 0), last.put.len);
    try write.commit();

    const revisions = try SDK.dispatch(&admin, snapshot.List, .{
        .id = post.id,
        .kind = "revision",
        .documents = true,
    });

    try std.testing.expectEqual(before + 1, @as(u32, @intCast(revisions.snapshots.len)));
    try std.testing.expectEqualStrings("Hi", revisions.snapshots[0].title);
}

test "project.put with more never lands without the last call: refused, or rolled back" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);
    try SDK.bootstrap(&system);
    try record.fixture.post_type(&system);

    var admin = harness.ctx(.{
        .user = .{
            .id = "u_admin",
            .roles = &.{"admin"},
        },
    });
    const post = try changed_post(&admin);
    const before = try revisions_of(&admin, post.id);

    // A write that would commit with units still waiting fails whole: nothing is kept.
    try std.testing.expectError(error.Invalid, put_more(&admin, post.id, post.kept));
    try std.testing.expectEqualStrings("Hi", try title_of(&admin, post.id));

    // A write that fails takes what waits with it: a later write lands none of it.
    var failed = try admin.db.transaction();

    try put_more(&admin, post.id, post.kept);
    failed.rollback();
    try std.testing.expectEqualStrings("Hi", try title_of(&admin, post.id));

    _ = try SDK.dispatch(&admin, Put, .{
        .units = &.{},
    });
    try std.testing.expectEqual(before, try revisions_of(&admin, post.id));
    try std.testing.expectEqualStrings("Hi", try title_of(&admin, post.id));
}
