//! An installed translation plugin's PO file, read from its module's `publr.translations`
//! section as it loads: the same file a compiled-in one embeds, joined to the catalogues the
//! admin and the site look words up in, as the words of the plugin it translates. Only a
//! translation plugin's is taken, and only in its own language.
const std = @import("std");
const wasm = @import("publr_wasm");
const plugin_contract = @import("../../sdk/plugin.zig");
const plugin_manifest = @import("../../sdk/plugin/manifest.zig");

const OwnedTranslation = plugin_contract.OwnedTranslation;
const Translation = plugin_contract.Translation;

/// One plugin brings at most this many PO files.
pub const per_plugin_max: u32 = 256;

/// What a translation plugin's manifest says it translates.
pub const Translates = struct {
    translates: []const u8 = "",
    locale: []const u8 = "",
};

/// The translation `bytes` (a module, before it is loaded) carries for `plugin`, in `arena`,
/// as the words of the plugin `said` names. None for a plugin that translates nothing or a
/// module without the section; a section that does not read, or a file in another language,
/// is logged and left out, the plugin loading all the same.
pub fn of(
    arena: std.mem.Allocator,
    plugin: []const u8,
    said: Translates,
    bytes: []const u8,
) error{OutOfMemory}![]const OwnedTranslation {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(bytes.len > 0);

    if (said.translates.len == 0) {
        return &.{};
    }

    const name = plugin_manifest.translations_section_name;
    const section = wasm.section.find(bytes, name) catch return &.{};
    const text = section orelse return &.{};
    // JSON at the edge: the translations section stored in the plugin's module file.
    const brought = std.json.parseFromSliceLeaky([]const Translation, arena, text, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            std.log.warn("plugin {s}: its translations do not read: {t}", .{ plugin, err });
            return &.{};
        },
    };

    if (brought.len > per_plugin_max) {
        std.log.warn("plugin {s}: more than {d} translations; none taken", .{
            plugin,
            per_plugin_max,
        });
        return &.{};
    }

    const owned = try arena.alloc(OwnedTranslation, brought.len);
    const owner = try arena.dupe(u8, plugin);
    const domain = try arena.dupe(u8, said.translates);

    for (brought, owned) |translation, *slot| {
        if (!std.mem.eql(u8, translation.locale, said.locale)) {
            std.log.warn("plugin {s}: a file in {s}, not its {s}; none taken", .{
                plugin,
                translation.locale,
                said.locale,
            });
            return &.{};
        }

        slot.* = .{
            .plugin = owner,
            .domain = domain,
            .translation = translation,
        };
    }

    return owned;
}

test "a translation plugin's file is read as the words of the plugin it translates" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const json =
        \\[{"locale":"pl","label":"Polski","po":"msgid \"Save\"\nmsgstr \"Zapisz\"\n"}]
    ;
    var module: std.Io.Writer.Allocating = .init(arena);

    try module.writer.writeAll(&.{ 0, 'a', 's', 'm', 1, 0, 0, 0 });
    try wasm.section.write(&module.writer, plugin_manifest.translations_section_name, json);

    const said: Translates = .{
        .translates = "publr",
        .locale = "pl",
    };
    const read = try of(arena, "language_publr_pl", said, module.written());

    try std.testing.expectEqual(@as(usize, 1), read.len);
    try std.testing.expectEqualStrings("language_publr_pl", read[0].plugin);
    try std.testing.expectEqualStrings("publr", read[0].domain);
    try std.testing.expectEqualStrings("pl", read[0].translation.locale);

    // A regular plugin's section, and a file in another language, are never taken.
    const regular = try of(arena, "orders", .{}, module.written());

    try std.testing.expectEqual(@as(usize, 0), regular.len);

    const german: Translates = .{
        .translates = "publr",
        .locale = "de",
    };

    const other = try of(arena, "language_publr_de", german, module.written());

    try std.testing.expectEqual(@as(usize, 0), other.len);

    const plain = [_]u8{ 0, 'a', 's', 'm', 1, 0, 0, 0 };

    try std.testing.expectEqual(@as(usize, 0), (try of(arena, "other", said, &plain)).len);
}
