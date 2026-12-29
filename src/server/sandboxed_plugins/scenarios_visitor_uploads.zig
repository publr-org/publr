//! Files visitors send with an operation's input, on the test plugin `jobs`: a CV checked
//! against its field's rule and kept as a private file of the plugin's media type, handed to
//! `apply` by reference; a file of the wrong kind or too large refused beside its field; a
//! file the caller names itself never taken.
const std = @import("std");
const registry = @import("../registry.zig");
const sdk = @import("../../sdk.zig");
const sealed_value = @import("../../model/sealed_value.zig");
const scenarios = @import("scenarios.zig");
const scenarios_remotes = @import("scenarios_remotes.zig");
const files_module = @import("../../lib/files.zig");
const media = @import("../../operations/media.zig");
const store = @import("../../store.zig");
const record = @import("../../operations/record.zig");

const Scenario = scenarios.Scenario;
const jobs = @embedFile("sandboxed_plugin_jobs");
const Take = media.taken.Take;

const pdf = "%PDF-1.4\n% Ann's CV\n%%EOF\n";

const Sending = struct {
    token: []const u8,
    name: []const u8,
    bytes: []const u8,
    operation: []const u8 = "jobs.apply",
    field: []const u8 = "cv",
};

const sealed_file = @import("../../model/sealed_file.zig");
const vaulted = @import("../../operations/media/vaulted.zig");
const sealed_bodies = @import("../sealed_bodies.zig");
const Json = @import("../../publr/operation.zig").Json;

const Environment = struct {
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
    extern "c" fn unsetenv(name: [*:0]const u8) c_int;
};

fn taken(scenario: *Scenario, files: files_module.Files, sending: Sending) !Take.Out {
    std.debug.assert(sending.token.len > 0);
    std.debug.assert(sending.name.len > 0);

    try files.write(.incoming, sending.token, sending.bytes);

    var system = scenario.ctx(.system);

    system.files = files;

    return registry.SDK.dispatch(&system, Take, .{
        .operation = sending.operation,
        .field = sending.field,
        .upload = sending.token,
        .filename = sending.name,
    });
}

fn problem_of(scenario: *Scenario, files: files_module.Files, sending: Sending) ![]const u8 {
    std.debug.assert(sending.token.len > 0);
    std.debug.assert(sending.name.len > 0);

    try files.write(.incoming, sending.token, sending.bytes);

    var system = scenario.ctx(.system);

    system.files = files;

    const refused = registry.SDK.dispatch(&system, Take, .{
        .operation = sending.operation,
        .field = sending.field,
        .upload = sending.token,
        .filename = sending.name,
    });

    try std.testing.expectError(error.Invalid, refused);
    try std.testing.expectEqualStrings(sending.field, system.problems[0].field);

    return system.problems[0].message;
}

test "a visitor's CV: kept private as the plugin's file, handed to the operation by reference" {
    // The project's key from the environment: the test database has no folder to keep it in.
    const secret_key = "44444444444444444444444444444444" ++ "44444444444444444444444444444444";

    const key_set = Environment.setenv("PUBLR_SECRET_KEY", secret_key, 1);

    try std.testing.expectEqual(@as(c_int, 0), key_set);
    defer _ = Environment.unsetenv("PUBLR_SECRET_KEY");

    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    const root = try scenario.temporary.dir.realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(root);

    var disk = try files_module.Disk.open(std.testing.io, root);
    defer disk.close();

    const files: files_module.Files = .{
        .disk = &disk,
    };

    _ = try scenarios_remotes.put(&scenario, "jobs.wasm", jobs);
    try scenarios_remotes.enable(&scenario, "jobs");

    const arena = scenario.harness.fixed.allocator();
    const cv = try taken(&scenario, files, .{
        .token = "aaaaaaaaaaaaaaaaaaaa",
        .name = "cv.pdf",
        .bytes = pdf,
    });
    const system = scenario.ctx(.system);
    const row = (try store.media.get(system.db, arena, cv.id)).?;

    try std.testing.expect(row.private);
    try std.testing.expectEqualStrings("application/pdf", cv.mime_type);
    try std.testing.expectEqual(@as(u64, pdf.len), cv.size);

    // Encrypted at rest: sealed on disk with the system vault's key, opened for its readers.
    try std.testing.expectEqualStrings("system", row.vault);

    var opener = scenario.ctx(.system);
    const stored = try files.read(arena, .files, row.storage_key, 1 << 20);

    try std.testing.expect(std.mem.indexOf(u8, stored, "%PDF") == null);
    try std.testing.expectEqualStrings(pdf, try vaulted.open(&opener, row.vault, stored));

    // As `/media/<key>` sends it: from disk, each piece opened as it goes out.
    try expect_opened_in_pieces(&opener, files, row.vault, row.storage_key);

    // The visitor's call names the kept file: the application holds it.
    var visitor = scenario.ctx(.anonymous);

    visitor.uploads = &.{cv.id};

    const input = try std.fmt.allocPrint(
        arena,
        "{{\"name\":\"Ann\",\"cv\":{{\"id\":\"{s}\",\"filename\":\"cv.pdf\"," ++
            "\"mime_type\":\"application/pdf\",\"size\":{d}}}}}",
        .{ cv.id, cv.size },
    );
    const answer = try registry.SDK.call_json(&visitor, "jobs.apply", input);

    try std.testing.expect(std.mem.indexOf(u8, answer, "\"size\":") != null);

    const pointing = try store.values.referrers(system.db, arena, cv.id, .editing);

    try std.testing.expectEqual(@as(usize, 1), pointing.len);

    // A caller naming a file itself, even a kept one, is refused beside the field.
    var forging = scenario.ctx(.anonymous);
    const forged = registry.SDK.call_json(&forging, "jobs.apply", input);

    try std.testing.expectError(error.Invalid, forged);
    try std.testing.expectEqualStrings("cv", forging.problems[0].field);

    // Anything but a PDF, or one past 1 MiB, is refused beside the field.
    const large: [(1 << 20) + 1]u8 = @splat('%');
    const exe = try problem_of(&scenario, files, .{
        .token = "bbbbbbbbbbbbbbbbbbbb",
        .name = "cv.exe",
        .bytes = "MZ\x90\x00",
    });
    const zip = try problem_of(&scenario, files, .{
        .token = "cccccccccccccccccccc",
        .name = "cv.zip",
        .bytes = "PK\x03\x04",
    });
    const big = try problem_of(&scenario, files, .{
        .token = "dddddddddddddddddddd",
        .name = "cv.pdf",
        .bytes = &large,
    });
    const lying = try problem_of(&scenario, files, .{
        .token = "eeeeeeeeeeeeeeeeeeee",
        .name = "cv.pdf",
        .bytes = "MZ\x90\x00",
    });

    try std.testing.expect(std.mem.indexOf(u8, exe, "not taken") != null);
    try std.testing.expect(std.mem.indexOf(u8, zip, "not taken") != null);
    try std.testing.expect(std.mem.indexOf(u8, big, "1 MB") != null);
    try std.testing.expect(std.mem.indexOf(u8, lying, "not what its name says") != null);

    // End to end: a document comes sealed from the sender's browser and is kept as it came,
    // for the key that sealed it; one in clear is refused.
    const owned: sealed_file.Key = @splat(9);
    const sealed = try sealed_file.seal(arena, std.testing.io, owned, "{\"name\":\"id.pdf\"}", pdf);
    const document = try taken(&scenario, files, .{
        .token = "gggggggggggggggggggg",
        .name = "sealed-file.sealed",
        .bytes = sealed,
        .operation = "jobs.confide",
        .field = "document",
    });
    const kept = (try store.media.get(system.db, arena, document.id)).?;
    const holder = std.fmt.bytesToHex(sealed_file.holder_of(owned), .lower);

    try std.testing.expectEqualStrings("jobs.confidential", kept.vault);
    try std.testing.expectEqualStrings(&holder, kept.holder);
    try std.testing.expectEqual(@as(u64, pdf.len), document.size);
    const on_disk = try files.read(arena, .files, kept.storage_key, 1 << 20);

    try std.testing.expectEqualSlices(u8, sealed, on_disk);

    // The submission holds it; its field is neither replaceable nor removable, so even an
    // administrator cannot take it out.
    var sender = scenario.ctx(.anonymous);

    sender.uploads = &.{document.id};

    const confided = try std.fmt.allocPrint(
        arena,
        "{{\"name\":\"Ann\",\"document\":{{\"id\":\"{s}\"," ++
            "\"filename\":\"sealed-file.sealed\",\"mime_type\":\"application/octet-stream\"," ++
            "\"size\":{d}}}}}",
        .{ document.id, document.size },
    );
    const submitted = try registry.SDK.call_json(&sender, "jobs.confide", confided);
    const opened_at = std.mem.indexOf(u8, submitted, ":\"").? + 2;
    const submission = std.mem.sliceTo(submitted[opened_at..], '"');
    var staff = scenario.ctx(scenarios.admin);
    const emptied = registry.SDK.dispatch(&staff, record.Save, .{
        .id = submission,
        .document = .example_of("{\"document\":\"\"}"),
    });

    try std.testing.expectError(error.Invalid, emptied);
    try std.testing.expectEqualStrings("document", staff.problems[0].field);

    const other = try taken(&scenario, files, .{
        .token = "iiiiiiiiiiiiiiiiiiii",
        .name = "sealed-file.sealed",
        .bytes = sealed,
        .operation = "jobs.confide",
        .field = "document",
    });
    const swap = try std.fmt.allocPrint(arena, "{{\"document\":\"{s}\"}}", .{other.id});
    var swapping = scenario.ctx(scenarios.admin);
    const swapped = registry.SDK.dispatch(&swapping, record.Save, .{
        .id = submission,
        .document = try Json.from_text(arena, swap),
    });

    try std.testing.expectError(error.Invalid, swapped);
    const refusal = swapping.problems[0].message;

    try std.testing.expect(std.mem.indexOf(u8, refusal, "cannot be replaced") != null);

    const in_clear = try problem_of(&scenario, files, .{
        .token = "hhhhhhhhhhhhhhhhhhhh",
        .name = "id.pdf",
        .bytes = pdf,
        .operation = "jobs.confide",
        .field = "document",
    });

    try std.testing.expect(std.mem.indexOf(u8, in_clear, "sealed in your browser") != null);

    // Only core keeps a visitor's file.
    try files.write(.incoming, "ffffffffffffffffffff", pdf);

    var someone = scenario.ctx(.anonymous);

    someone.files = files;
    try std.testing.expectError(error.Denied, registry.SDK.dispatch(&someone, Take, .{
        .operation = "jobs.apply",
        .field = "cv",
        .upload = "ffffffffffffffffffff",
        .filename = "cv.pdf",
    }));
}

test "an interview goes into the vault its plugin's rule chooses, record by record" {
    // The project's key from the environment: the test database has no folder to keep it in.
    const secret_key = "77777777777777777777777777777777" ++ "77777777777777777777777777777777";
    const key_set = Environment.setenv("PUBLR_SECRET_KEY", secret_key, 1);

    try std.testing.expectEqual(@as(c_int, 0), key_set);
    defer _ = Environment.unsetenv("PUBLR_SECRET_KEY");

    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    _ = try scenarios_remotes.put(&scenario, "jobs.wasm", jobs);
    try scenarios_remotes.enable(&scenario, "jobs");

    const record_operations = record;
    const arena = scenario.harness.fixed.allocator();
    var system = scenario.ctx(.system);
    const secret = try registry.SDK.dispatch(&system, record_operations.Create, .{
        .type = "jobs.interview",
        .document = .example_of("{\"candidate\":\"Ann\",\"notes\":\"Asked about salary\"," ++
            "\"confidential\":true}"),
    });
    const open = try registry.SDK.dispatch(&system, record_operations.Create, .{
        .type = "jobs.interview",
        .document = .example_of(
            "{\"candidate\":\"Ben\",\"notes\":\"Friendly chat\",\"confidential\":false}",
        ),
    });

    // The confidential one is sealed, its candidate in clear; the other stays as it is.
    try std.testing.expect(sealed_value.is_sealed(try notes_of(&system, arena, secret.id)));
    try std.testing.expectEqualStrings("Friendly chat", try notes_of(&system, arena, open.id));

    // Both read back as written.
    const got = try registry.SDK.dispatch(&system, record_operations.Get, .{
        .id = secret.id,
    });

    try std.testing.expect(
        std.mem.indexOf(u8, (try got.document.to_text(arena)), "Asked about salary") != null,
    );
}

/// What the database keeps for an interview's notes, as text.
fn notes_of(ctx: *sdk.Ctx, arena: std.mem.Allocator, id: []const u8) ![]const u8 {
    std.debug.assert(id.len > 0);

    for (try store.values.read(ctx.db, arena, id, store.values.live)) |row| {
        if (std.mem.eql(u8, row.field, "notes") and row.value == .text) {
            return row.value.text;
        }
    }

    return error.TestUnexpectedResult;
}

/// The sealed file `storage_key` sent as the server sends it, a piece at a time, opened
/// with its vault's key: the file's own bytes.
fn expect_opened_in_pieces(
    ctx: *sdk.Ctx,
    files: files_module.Files,
    vault: []const u8,
    storage_key: []const u8,
) !void {
    std.debug.assert(vault.len > 0);
    std.debug.assert(storage_key.len > 0);

    const io = std.testing.io;
    const buffer = try std.testing.allocator.alloc(u8, sealed_bodies.bytes);
    defer std.testing.allocator.free(buffer);
    const pool = try std.testing.allocator.create(sealed_bodies.Pool);
    defer std.testing.allocator.destroy(pool);
    pool.init(io, buffer);

    const file = (try files.open_file(.files, storage_key)).?;
    const key = try media.vaulted.key_of(ctx, vault);
    const body = pool.take(try sealed_bodies.opening_of(io, file.handle, file.size, key)).?;
    defer body.release(body.context);
    var out: [pdf.len]u8 = undefined;

    try std.testing.expectEqual(@as(u64, pdf.len), body.len);
    try std.testing.expectEqual(@as(?u32, pdf.len), body.fill(body.context, &out));
    try std.testing.expectEqualStrings(pdf, &out);
}
