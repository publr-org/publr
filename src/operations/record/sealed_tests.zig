//! A type in a vault, encrypted at rest: what the database holds of its records is sealed,
//! but for the title and the slug; reading a record opens it.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const model = @import("../../model.zig");
const registry = @import("../../server/registry.zig");
const record = @import("../record.zig");
const types = @import("../content_type.zig");
const sealed_value = @import("../../model/sealed_value.zig");
const snapshots = @import("../snapshot.zig");
const store = @import("../../store.zig");

const SDK = registry.SDK;

const Environment = struct {
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
    extern "c" fn unsetenv(name: [*:0]const u8) c_int;
};

const patient: model.content_type.Def = .{
    .handle = "patient",
    .name = "Patient",
    .vault = @import("../../publr/model/vault.zig").system,
    .fields = &.{
        .{
            .name = "title",
            .label = "Case",
            .kind = "string",
        },
        .{
            .name = "diagnosis",
            .label = "Diagnosis",
            .kind = "text",
            .filterable = false,
            .sortable = false,
        },
        .{
            .name = "visits",
            .label = "Visits",
            .kind = "integer",
            .filterable = false,
            .sortable = false,
        },
    },
};

/// What the database keeps for the record's live `field`, as text.
fn stored(ctx: *sdk.Ctx, id: []const u8, field: []const u8) ![]const u8 {
    std.debug.assert(id.len > 0);

    for (try store.values.read(ctx.db, ctx.arena, id, store.values.live)) |row| {
        if (std.mem.eql(u8, row.field, field)) {
            return switch (row.value) {
                .text => |text| text,
                .integer, .real => "a number in clear",
                .value => "a value in clear",
            };
        }
    }

    return error.TestUnexpectedResult;
}

/// How many entries of the activity log hold `text` in their input.
fn logged(ctx: *sdk.Ctx, text: []const u8) !u32 {
    std.debug.assert(text.len > 0);

    var count: u32 = 0;

    for ((try store.activity.list(ctx.db, ctx.arena, .{}, 100)).rows) |entry| {
        count += @intFromBool(std.mem.indexOf(u8, entry.input, text) != null);
    }

    return count;
}

test "a type in a vault keeps its records sealed in the database, opened as they are read" {
    // The project's key from the environment: the test database has no folder to keep it in.
    const key_hex = "55555555555555555555555555555555" ++ "55555555555555555555555555555555";

    const key_set = Environment.setenv("PUBLR_SECRET_KEY", key_hex, 1);

    try std.testing.expectEqual(@as(c_int, 0), key_set);
    defer _ = Environment.unsetenv("PUBLR_SECRET_KEY");

    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);

    try SDK.bootstrap(&system);
    _ = try SDK.dispatch(&system, types.Create, .{
        .definition = patient,
    });

    const made = try SDK.dispatch(&system, record.Create, .{
        .type = "patient",
        .document = .example_of("{\"title\":\"Case 12\",\"diagnosis\":\"Asthma\",\"visits\":3}"),
    });
    const sealed = try stored(&system, made.id, "diagnosis");

    // The database holds sealed bytes, never the value; the title stays as it is.
    try std.testing.expect(sealed_value.is_sealed(sealed));
    try std.testing.expect(std.mem.indexOf(u8, sealed, "Asthma") == null);
    try std.testing.expect(sealed_value.is_sealed(try stored(&system, made.id, "visits")));
    try std.testing.expectEqualStrings("Case 12", try stored(&system, made.id, "title"));
    const found = try SDK.dispatch(&system, record.List, .{
        .type = "patient",
        .search = "Asthma",
    });

    try std.testing.expectEqual(@as(usize, 0), found.records.len);

    // Read back: opened, numbers as numbers.
    const got = try SDK.dispatch(&system, record.Get, .{
        .id = made.id,
    });

    const text = (try got.document.to_text(std.heap.page_allocator));

    try std.testing.expect(std.mem.indexOf(u8, text, "\"diagnosis\":\"Asthma\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"visits\":3") != null);

    // Written again unchanged: the same sealed bytes, so a save shows no change.
    _ = try SDK.dispatch(&system, record.Save, .{
        .id = made.id,
        .document = .example_of("{\"title\":\"Case 12\",\"diagnosis\":\"Asthma\",\"visits\":3}"),
    });

    try std.testing.expectEqualStrings(sealed, try stored(&system, made.id, "diagnosis"));

    // A list with documents opens them too.
    const listed = try SDK.dispatch(&system, record.List, .{
        .type = "patient",
        .documents = true,
    });

    try std.testing.expectEqual(@as(usize, 1), listed.documents.len);
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            (try listed.documents[0].to_text(std.heap.page_allocator)),
            "Asthma",
        ) != null,
    );

    // A snapshot keeps it sealed, its title readable, and opens it again.
    const taken = try SDK.dispatch(&system, snapshots.Take, .{
        .id = made.id,
        .kind = "named",
    });

    const raw = (try store.snapshots.get(system.db, system.arena, made.id, taken.seq)).?;

    try std.testing.expect(std.mem.indexOf(u8, raw.document, "Asthma") == null);
    try std.testing.expect(std.mem.indexOf(u8, raw.document, "Case 12") != null);

    const kept = try SDK.dispatch(&system, snapshots.Get, .{
        .id = made.id,
        .seq = taken.seq,
    });

    const kept_text = try kept.document.?.to_text(std.heap.page_allocator);

    try std.testing.expect(std.mem.indexOf(u8, kept_text, "Asthma") != null);

    // The activity log never holds it.
    try std.testing.expectEqual(@as(u32, 0), try logged(&system, "Asthma"));
}

const applicant: model.content_type.Def = .{
    .handle = "applicant",
    .name = "Applicant",
    .fields = &.{
        .{
            .name = "title",
            .label = "Name",
            .kind = "string",
        },
        .{
            .name = "pesel",
            .label = "PESEL",
            .kind = "string",
            .encrypted = true,
            .lookup = true,
            .sortable = false,
        },
        .{
            .name = "city",
            .label = "City",
            .kind = "string",
        },
    },
};

test "a field sealed on its own, found only by its exact value" {
    const key_hex = "66666666666666666666666666666666" ++ "66666666666666666666666666666666";
    const key_set = Environment.setenv("PUBLR_SECRET_KEY", key_hex, 1);

    try std.testing.expectEqual(@as(c_int, 0), key_set);
    defer _ = Environment.unsetenv("PUBLR_SECRET_KEY");

    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);

    try SDK.bootstrap(&system);
    _ = try SDK.dispatch(&system, types.Create, .{
        .definition = applicant,
    });

    const made = try SDK.dispatch(&system, record.Create, .{
        .type = "applicant",
        .document = .example_of(
            "{\"title\":\"Ann\",\"pesel\":\"90010112345\",\"city\":\"Gdynia\"}",
        ),
    });

    // Only the field asked for is sealed; its fingerprint sits beside it, not the value.
    try std.testing.expect(sealed_value.is_sealed(try stored(&system, made.id, "pesel")));
    try std.testing.expectEqualStrings("Gdynia", try stored(&system, made.id, "city"));

    const print = try stored(&system, made.id, "pesel" ++ sealed_value.lookup_suffix);

    // Hex and nothing else, so any few digits of the value turn up in it by chance.
    try std.testing.expectEqual(@as(usize, 2 * sealed_value.fingerprint_bytes), print.len);
    try std.testing.expect(std.mem.indexOfNone(u8, print, "0123456789abcdef") == null);
    try std.testing.expect(std.mem.indexOf(u8, print, "90010112345") == null);

    // The whole value finds it; part of it finds nothing.
    const whole = try SDK.dispatch(&system, record.List, .{
        .type = "applicant",
        .filter_field = "pesel",
        .filter_value = "90010112345",
    });

    try std.testing.expectEqual(@as(usize, 1), whole.records.len);

    const part = try SDK.dispatch(&system, record.List, .{
        .type = "applicant",
        .filter_field = "pesel",
        .filter_value = "9001011234",
    });

    try std.testing.expectEqual(@as(usize, 0), part.records.len);

    // The admin's search box: the whole number typed finds it too; part of it does not.
    const searched_whole = try SDK.dispatch(&system, record.List, .{
        .type = "applicant",
        .search = "90010112345",
    });

    try std.testing.expectEqual(@as(usize, 1), searched_whole.records.len);

    const searched_part = try SDK.dispatch(&system, record.List, .{
        .type = "applicant",
        .search = "9001011234",
    });

    try std.testing.expectEqual(@as(usize, 0), searched_part.records.len);

    // Read back, opened.
    const got = try SDK.dispatch(&system, record.Get, .{
        .id = made.id,
    });

    try std.testing.expect(
        std.mem.indexOf(
            u8,
            (try got.document.to_text(std.heap.page_allocator)),
            "90010112345",
        ) != null,
    );
}

test "a type moved into a vault seals the records it has, and moved out opens them again" {
    const key_hex = "88888888888888888888888888888888" ++ "88888888888888888888888888888888";
    const key_set = Environment.setenv("PUBLR_SECRET_KEY", key_hex, 1);

    try std.testing.expectEqual(@as(c_int, 0), key_set);
    defer _ = Environment.unsetenv("PUBLR_SECRET_KEY");

    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);
    var in_clear = patient;

    in_clear.vault = null;

    try SDK.bootstrap(&system);
    _ = try SDK.dispatch(&system, types.Create, .{
        .definition = in_clear,
    });

    const made = try SDK.dispatch(&system, record.Create, .{
        .type = "patient",
        .document = .example_of("{\"title\":\"Case 3\",\"diagnosis\":\"Asthma\",\"visits\":2}"),
    });
    const taken = try SDK.dispatch(&system, snapshots.Take, .{
        .id = made.id,
        .kind = "named",
    });

    try std.testing.expectEqualStrings("Asthma", try stored(&system, made.id, "diagnosis"));

    // Into the vault: the record and its snapshot are written again, sealed.
    _ = try SDK.dispatch(&system, types.Update, .{
        .type = "patient",
        .definition = patient,
    });

    try std.testing.expect(sealed_value.is_sealed(try stored(&system, made.id, "diagnosis")));

    const kept = (try store.snapshots.get(system.db, system.arena, made.id, taken.seq)).?;

    try std.testing.expect(std.mem.indexOf(u8, kept.document, "Asthma") == null);

    const got = try SDK.dispatch(&system, record.Get, .{
        .id = made.id,
    });

    try std.testing.expect(
        std.mem.indexOf(u8, (try got.document.to_text(std.heap.page_allocator)), "Asthma") != null,
    );

    // Out of it again: opened, never sealed twice.
    _ = try SDK.dispatch(&system, types.Update, .{
        .type = "patient",
        .definition = in_clear,
    });

    try std.testing.expectEqualStrings("Asthma", try stored(&system, made.id, "diagnosis"));

    const back = (try store.snapshots.get(system.db, system.arena, made.id, taken.seq)).?;

    try std.testing.expect(std.mem.indexOf(u8, back.document, "Asthma") != null);
}

test "a change scheduled for a sealed record is kept sealed, and published opened when due" {
    const key_hex = "99999999999999999999999999999999" ++ "99999999999999999999999999999999";
    const key_set = Environment.setenv("PUBLR_SECRET_KEY", key_hex, 1);

    try std.testing.expectEqual(@as(c_int, 0), key_set);
    defer _ = Environment.unsetenv("PUBLR_SECRET_KEY");

    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);

    try SDK.bootstrap(&system);
    _ = try SDK.dispatch(&system, types.Create, .{
        .definition = patient,
    });

    const made = try SDK.dispatch(&system, record.Create, .{
        .type = "patient",
        .document = .example_of("{\"title\":\"Case 4\",\"diagnosis\":\"Asthma\",\"visits\":1}"),
    });

    _ = try SDK.dispatch(&system, record.Publish, .{
        .id = made.id,
    });
    _ = try SDK.dispatch(&system, record.Save, .{
        .id = made.id,
        .document = .example_of("{\"title\":\"Case 4\",\"diagnosis\":\"Bronchitis\",\"visits\":1}"),
    });

    const person_id = try store.users.insert(system.db, std.testing.io, system.arena, .{
        .email = "ada@example.com",
        .display_name = "Ada",
        .password_hash = null,
        .roles = &.{"admin"},
        .now_ms = system.now_ms,
    });
    var person = harness.ctx(.{
        .user = .{
            .id = person_id,
            .roles = &.{"admin"},
        },
    });
    const scheduled = try SDK.dispatch(&person, record.TransitionAt, .{
        .id = made.id,
        .transition = "publish",
        .at = system.now_ms + 60 * std.time.ms_per_min,
    });

    try std.testing.expect(scheduled.scheduled);

    // Kept sealed: the store holds no value of the change; read through operations, opened.
    const raw = try store.scheduled_changes.of_record(system.db, system.arena, made.id);

    try std.testing.expectEqual(@as(usize, 1), raw.len);
    try std.testing.expect(std.mem.indexOf(u8, raw[0].changes, "Bronchitis") == null);

    const entries = try @import("scheduled.zig").of_record(&system, made.id);

    try std.testing.expect(std.mem.indexOf(u8, entries[0].changes, "Bronchitis") != null);

    // Made now: published opened, sealed again in the record.
    _ = try SDK.dispatch(&system, record.RunScheduled, .{
        .id = made.id,
        .entry = entries[0].id,
    });

    const got = try SDK.dispatch(&system, record.Get, .{
        .id = made.id,
    });

    try std.testing.expect(
        std.mem.indexOf(
            u8,
            (try got.document.to_text(std.heap.page_allocator)),
            "Bronchitis",
        ) != null,
    );
    try std.testing.expect(sealed_value.is_sealed(try stored(&system, made.id, "diagnosis")));
}

/// One visit per patient, beside the patients and applicants.
const visit: model.content_type.Def = .{
    .handle = "visit",
    .name = "Visit",
    .fields = &.{
        .{
            .name = "title",
            .label = "Title",
            .kind = "string",
        },
        .{
            .name = "applicant",
            .label = "Applicant",
            .kind = "reference",
            .options = .{
                .to = &.{"applicant"},
            },
        },
    },
};

test "no query is put in order by a sealed field, however it is reached" {
    const key_hex = "77777777777777777777777777777777" ++ "77777777777777777777777777777777";
    const key_set = Environment.setenv("PUBLR_SECRET_KEY", key_hex, 1);

    try std.testing.expectEqual(@as(c_int, 0), key_set);
    defer _ = Environment.unsetenv("PUBLR_SECRET_KEY");

    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);

    try SDK.bootstrap(&system);

    for ([_]model.content_type.Def{ applicant, visit }) |def| {
        _ = try SDK.dispatch(&system, types.Create, .{
            .definition = def,
        });
    }

    _ = try SDK.dispatch(&system, record.Create, .{
        .type = "applicant",
        .document = .example_of("{\"title\":\"Ann\",\"pesel\":\"90010112345\"}"),
    });

    const refused = [_][]const u8{
        "*[_type == \"applicant\"] | order(pesel)[0...5]",
        "*[_type == \"applicant\"] | order(pesel desc)",
        "*[_type == \"applicant\"] | order(title, lower(pesel))[0...5]",
        "(*[_type == \"applicant\"] | order(title)) | order(pesel)",
        "*[_type == \"applicant\"]{ \"number\": pesel } | order(number)",
        "*[_type == \"visit\"] | order(applicant->pesel)[0...5]",
        "*[_type == \"visit\"].applicant-> | order(pesel)",
        "*[_type == \"visit\"]{ \"who\": applicant-> } | order(who.pesel)",
        "*[_type == \"visit\"]{ \"who\": applicant->{ \"number\": pesel } } | order(who.number)",
        "*[_type == \"applicant\"]{ \"who\": { \"number\": pesel } } | order(who.number)",
        "* | order(pesel)",
    };

    for (refused) |text| {
        errdefer std.debug.print("{s}\n", .{text});

        system.failure = null;
        try std.testing.expectError(error.Failed, SDK.dispatch(&system, record.Query, .{
            .query = text,
        }));
        try std.testing.expectEqualStrings("SealedField", system.failure.?.name);
    }

    const fine = [_][]const u8{
        "*[_type == \"applicant\"] | order(city)[0...5]{ pesel }",
        "*[_type == \"applicant\"]{ \"pesel\": title } | order(pesel)",
        "*[_type == \"visit\"] | order(pesel)",
        "*[_type == \"visit\"]{ \"who\": applicant->{ title, pesel } } | order(who.title)",
        "*[_type == \"applicant\"] | order(1)",
        "*[_type == \"visit\"] | order(applicant->title)[0...5]",
        "*[_type == \"applicant\"] | order(_createdAt desc)",
    };

    for (fine) |text| {
        errdefer std.debug.print("{s}\n", .{text});

        _ = try SDK.dispatch(&system, record.Query, .{
            .query = text,
        });
    }
}
