//! A chat encrypted end to end, on the test plugin `chat`: two people make their keys, the
//! first lets both into the conversation's vault, a message sealed with its key is kept as
//! it came and named by its sender; a stranger reads no member's key, lets nobody in and
//! sends nothing there; a second browser's key waits until a member's browser lets it in.
const std = @import("std");
const registry = @import("../registry.zig");
const sdk = @import("../../sdk.zig");
const scenarios = @import("scenarios.zig");
const scenarios_remotes = @import("scenarios_remotes.zig");
const files_module = @import("../../lib/files.zig");
const store = @import("../../store.zig");
const record = @import("../../operations/record.zig");
const user = @import("../../operations/user.zig");
const vault = @import("../../operations/vault_people.zig");
const sealed_file = @import("../../model/sealed_file.zig");
const sealed_record = @import("../../model/sealed_record.zig");

const Scenario = scenarios.Scenario;
const chat = @embedFile("sandboxed_plugin_chat");

fn person(scenario: *Scenario, email: []const u8, name: []const u8) !sdk.Caller {
    std.debug.assert(email.len > 0);
    std.debug.assert(name.len > 0);

    var system = scenario.ctx(.system);
    const made = try registry.SDK.dispatch(&system, user.Create, .{
        .email = email,
        .display_name = name,
        .roles = &.{},
    });

    return .{
        .user = .{
            .id = made.user_id,
            .roles = &.{},
        },
    };
}

/// Keeps a browser's key for the person; its id.
fn key_for(scenario: *Scenario, who: sdk.Caller, public_key: []const u8) ![]const u8 {
    std.debug.assert(public_key.len > 0);

    var ctx = scenario.ctx(who);
    const kept = try registry.SDK.dispatch(&ctx, vault.SetMyKey, .{
        .public_key = public_key,
    });

    return scenario.harness.fixed.allocator().dupe(u8, kept.key);
}

test "two people chat in a vault only they hold; a stranger gets nothing of it" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    _ = try scenarios_remotes.put(&scenario, "chat.wasm", chat);
    try scenarios_remotes.enable(&scenario, "chat");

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
    const ann = try person(&scenario, "ann@example.com", "Ann");
    const ben = try person(&scenario, "ben@example.com", "Ben");
    const eve = try person(&scenario, "eve@example.com", "Eve");

    const anns_key = try key_for(&scenario, ann, "ann-public");
    const bens_key = try key_for(&scenario, ben, "ben-public");
    const eves_key = try key_for(&scenario, eve, "eve-public");

    // Ann starts a conversation with Ben and lets both into its vault.
    var as_ann = scenario.ctx(ann);
    const started_json = try std.fmt.allocPrint(arena, "{{\"with\":\"{s}\"}}", .{ben.user.id});
    const started = try registry.SDK.call_json(&as_ann, "chat.start", started_json);
    const id_at = std.mem.indexOf(u8, started, "\"id\":\"").? + 6;
    const conversation = std.mem.sliceTo(started[id_at..], '"');
    const wraps = [_]@import("../../publr/operations/vault.zig").Wrap{
        .{
            .user = ann.user.id,
            .key = anns_key,
            .wrapped = "key-for-ann",
        },
        .{
            .user = ben.user.id,
            .key = bens_key,
            .wrapped = "key-for-ben",
        },
    };
    const let_in = try registry.SDK.dispatch(&as_ann, vault.LetIn, .{
        .vault = "chat.conversations",
        .instance = conversation,
        .wraps = &wraps,
    });

    try std.testing.expectEqual(@as(u32, 2), let_in.members);

    // Ben gets the key wrapped for him; Eve gets nothing, and lets nobody in.
    var as_ben = scenario.ctx(ben);
    const bens = try registry.SDK.dispatch(&as_ben, vault.Members, .{
        .vault = "chat.conversations",
        .instance = conversation,
    });

    try std.testing.expectEqualStrings("key-for-ben", bens.wrapped);

    var as_eve = scenario.ctx(eve);
    const asked = registry.SDK.dispatch(&as_eve, vault.Members, .{
        .vault = "chat.conversations",
        .instance = conversation,
    });

    try std.testing.expectError(error.NotFound, asked);

    const sneaking = [_]@import("../../publr/operations/vault.zig").Wrap{.{
        .user = eve.user.id,
        .key = eves_key,
        .wrapped = "key-for-eve",
    }};
    const sneaked = registry.SDK.dispatch(&as_eve, vault.LetIn, .{
        .vault = "chat.conversations",
        .instance = conversation,
        .wraps = &sneaking,
    });

    try std.testing.expectError(error.Denied, sneaked);

    // Ben's message, sealed with the conversation's key, is kept as it came and named his.
    const key: sealed_file.Key = @splat(3);
    const nonce: [sealed_record.nonce_bytes]u8 = @splat(4);
    const fields = "{\"text\":\"Hi Ann\"}";
    const bytes = try sealed_record.seal(arena, key, nonce, "chat.message", fields);

    try files.write(.incoming, "cccccccccccccccccccc", bytes);

    var system = scenario.ctx(.system);

    system.files = files;

    const message = try registry.SDK.dispatch(&system, record.TakeSealed, .{
        .operation = "chat.send",
        .field = "message",
        .upload = "cccccccccccccccccccc",
    });

    as_ben.uploads = &.{message.id};

    const send_json = try std.fmt.allocPrint(
        arena,
        "{{\"conversation\":\"{s}\",\"message\":{{\"id\":\"{s}\"}}}}",
        .{ conversation, message.id },
    );

    _ = try registry.SDK.call_json(&as_ben, "chat.send", send_json);

    const got = try registry.SDK.dispatch(&system, record.Get, .{
        .id = message.id,
    });

    try std.testing.expect(std.mem.indexOf(u8, (try got.document.to_text(arena)), "Ben") != null);
    try std.testing.expectEqualStrings(
        "Ben",
        (try store.records.get(system.db, arena, message.id)).?.title,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, (try got.document.to_text(arena)), "Hi Ann") == null,
    );
    try std.testing.expect(try store.sealed_records.of(system.db, arena, message.id) != null);

    // The message names its chat in clear; the chat holds its vault and lists the message.
    try std.testing.expect(
        std.mem.indexOf(u8, (try got.document.to_text(arena)), conversation) != null,
    );

    const chat_record = try registry.SDK.dispatch(&system, record.Get, .{
        .id = conversation,
        .purpose = .delivery,
    });

    try std.testing.expectEqualStrings("chat.chat", chat_record.record.type);
    try std.testing.expect(
        std.mem.indexOf(u8, (try chat_record.document.to_text(arena)), message.id) != null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, (try chat_record.document.to_text(arena)), "Ann and Ben") != null,
    );
    // Live at once: a chat is never left a draft.
    try std.testing.expectEqualStrings("published", chat_record.record.status);

    // Ann reads it: Ben sees it delivered and read; Eve learns nothing.
    const receipt_json = try std.fmt.allocPrint(
        arena,
        "{{\"conversation\":\"{s}\",\"read\":true}}",
        .{conversation},
    );

    _ = try registry.SDK.call_json(&as_ann, "chat.receipt", receipt_json);

    const asked_json = try std.fmt.allocPrint(
        arena,
        "{{\"conversation\":\"{s}\"}}",
        .{conversation},
    );
    const bens_view = try registry.SDK.call_json(&as_ben, "chat.status", asked_json);

    try std.testing.expect(std.mem.indexOf(u8, bens_view, "\"read_at\":null") == null);
    try std.testing.expectError(
        error.NotFound,
        registry.SDK.call_json(&as_eve, "chat.status", asked_json),
    );

    // Eve sends nothing into a conversation she is not in.
    as_eve.uploads = &.{message.id};

    try std.testing.expectError(
        error.NotFound,
        registry.SDK.call_json(&as_eve, "chat.send", send_json),
    );

    // Ben's second browser has a key of its own beside the first: nothing is wrapped for it
    // yet, his first still opens, and Ann's browser lets the second in.
    const bens_second = try key_for(&scenario, ben, "ben-second-public");
    var again = scenario.ctx(ben);
    const waiting = try registry.SDK.dispatch(&again, vault.Members, .{
        .vault = "chat.conversations",
        .instance = conversation,
        .key = bens_second,
    });

    try std.testing.expectEqualStrings("", waiting.wrapped);
    try std.testing.expectEqual(@as(usize, 1), waiting.waiting.len);
    try std.testing.expectEqualStrings(bens_second, waiting.waiting[0].key);

    const first = try registry.SDK.dispatch(&again, vault.Members, .{
        .vault = "chat.conversations",
        .instance = conversation,
        .key = bens_key,
    });

    try std.testing.expectEqualStrings("key-for-ben", first.wrapped);

    const second_in = [_]@import("../../publr/operations/vault.zig").Wrap{.{
        .user = ben.user.id,
        .key = bens_second,
        .wrapped = "key-for-bens-second",
    }};

    _ = try registry.SDK.dispatch(&as_ann, vault.LetIn, .{
        .vault = "chat.conversations",
        .instance = conversation,
        .wraps = &second_in,
    });

    const opened = try registry.SDK.dispatch(&again, vault.Members, .{
        .vault = "chat.conversations",
        .instance = conversation,
        .key = bens_second,
    });

    try std.testing.expectEqualStrings("key-for-bens-second", opened.wrapped);
    try std.testing.expectEqual(@as(usize, 0), opened.waiting.len);
}
