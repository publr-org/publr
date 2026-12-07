//! Records visitors seal in their own browser, on the test plugin `jobs`: a letter kept as it
//! came, its name in clear and nothing else here; found again only by the key that sealed it;
//! kept through a rewrite; one in clear, one the caller names itself or a staff edit refused.
const std = @import("std");
const registry = @import("../registry.zig");
const scenarios = @import("scenarios.zig");
const scenarios_remotes = @import("scenarios_remotes.zig");
const files_module = @import("../../lib/files.zig");
const store = @import("../../store.zig");
const record = @import("../../operations/record.zig");
const sealed_file = @import("../../model/sealed_file.zig");
const sealed_record = @import("../../model/sealed_record.zig");
const end_to_end = @import("../../operations/record/end_to_end.zig");

const Scenario = scenarios.Scenario;
const jobs = @embedFile("sandboxed_plugin_jobs");

fn kept(
    scenario: *Scenario,
    files: files_module.Files,
    token: []const u8,
    bytes: []const u8,
) !record.TakeSealed.Out {
    std.debug.assert(token.len > 0);
    std.debug.assert(bytes.len > 0);

    try files.write(.incoming, token, bytes);

    var system = scenario.ctx(.system);

    system.files = files;

    return registry.SDK.dispatch(&system, record.TakeSealed, .{
        .operation = "jobs.write_letter",
        .field = "letter",
        .upload = token,
        .title = "Ann",
    });
}

test "a letter sealed in its sender's browser is kept as it came, for its key alone" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    _ = try scenarios_remotes.put(&scenario, "jobs.wasm", jobs);
    try scenarios_remotes.enable(&scenario, "jobs");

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
    const arena = scenario.harness.fixed.allocator();
    const key: sealed_file.Key = @splat(5);
    const fields = "{\"body\":\"I would like the job.\",\"salary\":\"9000 PLN\"}";
    const nonce: [sealed_record.nonce_bytes]u8 = @splat(2);
    const bytes = try sealed_record.seal(arena, key, nonce, "jobs.letter", fields);
    const letter = try kept(&scenario, files, "aaaaaaaaaaaaaaaaaaaa", bytes);

    // Its name in clear, the rest only as sealed bytes: nothing of the letter is here.
    var system = scenario.ctx(.system);
    const got = try registry.SDK.dispatch(&system, record.Get, .{
        .id = letter.id,
    });

    try std.testing.expectEqualStrings("Ann", letter.title);
    try std.testing.expect(std.mem.indexOf(u8, got.document.text, "Ann") != null);
    try std.testing.expect(std.mem.indexOf(u8, got.document.text, "job") == null);

    for (try store.values.read(system.db, arena, letter.id, store.values.live)) |row| {
        if (row.value == .text) {
            try std.testing.expect(std.mem.indexOf(u8, row.value.text, "9000") == null);
        }
    }

    // The operation gets it by reference; a caller naming a record itself is refused.
    var sender = scenario.ctx(.anonymous);

    sender.uploads = &.{letter.id};

    const input = try std.fmt.allocPrint(arena, "{{\"letter\":{{\"id\":\"{s}\"}}}}", .{letter.id});
    const answer = try registry.SDK.call_json(&sender, "jobs.write_letter", input);

    try std.testing.expect(std.mem.indexOf(u8, answer, letter.id) != null);

    var stranger = scenario.ctx(.anonymous);

    try std.testing.expectError(
        error.Invalid,
        registry.SDK.call_json(&stranger, "jobs.write_letter", input),
    );

    // Its key finds it and opens it; no other key finds it.
    const holder = std.fmt.bytesToHex(sealed_file.holder_of(key), .lower);
    const held = try end_to_end.held_by(&system, &holder);

    try std.testing.expectEqual(@as(usize, 1), held.len);
    try std.testing.expectEqualStrings("jobs.letter", held[0].described.type);

    const sealed_bytes = try std.base64.standard.Decoder.calcSizeForSlice(held[0].sealed);
    const decoded = try arena.alloc(u8, sealed_bytes);

    try std.base64.standard.Decoder.decode(decoded, held[0].sealed);
    try std.testing.expectEqualStrings(
        fields,
        (try sealed_record.open(arena, key, "jobs.letter", decoded)).?,
    );

    const stranger_holder = std.fmt.bytesToHex(sealed_file.holder_of(@splat(6)), .lower);

    const none = try end_to_end.held_by(&system, &stranger_holder);

    try std.testing.expectEqual(@as(usize, 0), none.len);

    // Written again (its title), the sealed letter stays as it came.
    _ = try registry.SDK.dispatch(&system, record.Save, .{
        .id = letter.id,
        .document = .{
            .text = "{\"name\":\"Ann K.\"}",
        },
    });
    _ = try registry.SDK.dispatch(&system, record.Publish, .{
        .id = letter.id,
    });

    const after = (try store.sealed_records.of(system.db, arena, letter.id)).?;

    try std.testing.expectEqualStrings(held[0].sealed, after.sealed);

    // Staff cannot change it: nobody here can read it.
    var staff = scenario.ctx(scenarios.admin);
    const edited = registry.SDK.dispatch(&staff, record.Save, .{
        .id = letter.id,
        .document = .{
            .text = "{\"name\":\"Someone else\"}",
        },
    });

    try std.testing.expectError(error.Failed, edited);

    // A letter in clear is refused beside its field.
    const in_clear = kept(&scenario, files, "bbbbbbbbbbbbbbbbbbbb", fields);

    try std.testing.expectError(error.Invalid, in_clear);
}
