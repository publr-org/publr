//! How much of each domain's messages each language covers: the core's (`publr`), as the
//! build embedded them, each compiled-in plugin's, as its docs module lists them, and each
//! installed plugin's, as its manifest does: the words its template holds, against its
//! translation plugins.
const std = @import("std");
const model = @import("../../model.zig");
const OwnedTranslation = @import("../../sdk/plugin.zig").OwnedTranslation;
const languages = @import("../languages.zig");

const Language = languages.Language;
const Coverage = @import("../../sdk/context.zig").Coverage;
const Message = @import("../../sdk/context.zig").MessageId;
/// Every message the core marks, `domain\tcontext\tid` a line.
const messages_lines = @import("i18n_messages").lines;
const registry = @import("../registry.zig");

/// An installed plugin's marked messages, `[context, id]` each.
pub const Marked = struct {
    plugin: []const u8,
    messages: []const [2][]const u8,
};

const Domain = struct {
    name: []const u8,
    messages: std.ArrayList(Message) = .empty,
};

/// Each compiled-in plugin's words, as its docs module lists them; a translation plugin has
/// none of its own.
const compiled: []const Marked = listed: {
    var list: []const Marked = &.{};

    for (registry.bound_plugins) |Plugin| {
        const docs = @import("../../sdk/plugin/manifest.zig").docs_of(Plugin);
        const own = Plugin.manifest.translates.len == 0 and @hasDecl(docs, "messages");

        if (own) {
            list = list ++ &[_]Marked{.{
                .plugin = Plugin.manifest.name,
                .messages = &docs.messages,
            }};
        }
    }

    break :listed list;
};

/// The embedded messages by domain, in the order the build listed them, then each
/// compiled-in plugin's, then each installed plugin's not compiled in.
fn domains_of(arena: std.mem.Allocator, installed: []const Marked) ![]Domain {
    std.debug.assert(messages_lines.len <= 64 << 20);

    var domains: std.ArrayList(Domain) = .empty;
    var lines = std.mem.splitScalar(u8, messages_lines, '\n');

    while (lines.next()) |line| {
        var parts = std.mem.splitScalar(u8, line, '\t');
        const name = parts.next() orelse continue;
        const context = parts.next() orelse continue;
        const id = parts.next() orelse continue;

        if (name.len == 0 or id.len == 0) {
            continue;
        }

        const domain = try domain_in(arena, &domains, name);

        try domain.messages.append(arena, .{
            .context = try unescaped(arena, context),
            .id = try unescaped(arena, id),
        });
    }

    const marked = try std.mem.concat(arena, Marked, &.{ compiled, installed });

    for (marked) |one| {
        if (one.plugin.len == 0 or listed(domains.items, one.plugin)) {
            continue;
        }

        const domain = try domain_in(arena, &domains, one.plugin);

        for (one.messages) |message| {
            if (message[1].len > 0) {
                try domain.messages.append(arena, .{
                    .context = message[0],
                    .id = message[1],
                });
            }
        }
    }

    return domains.items;
}

fn listed(domains: []const Domain, name: []const u8) bool {
    std.debug.assert(name.len > 0);

    for (domains) |domain| {
        if (std.mem.eql(u8, domain.name, name)) {
            return true;
        }
    }

    return false;
}

fn domain_in(arena: std.mem.Allocator, domains: *std.ArrayList(Domain), name: []const u8) !*Domain {
    std.debug.assert(name.len > 0);

    for (domains.items) |*domain| {
        if (std.mem.eql(u8, domain.name, name)) {
            return domain;
        }
    }

    try domains.append(arena, .{
        .name = name,
    });

    return &domains.items[domains.items.len - 1];
}

fn unescaped(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    std.debug.assert(text.len <= 1 << 20);

    if (std.mem.indexOfScalar(u8, text, '\\') == null) {
        return text;
    }

    var out: std.ArrayList(u8) = .empty;
    var index: usize = 0;

    while (index < text.len) : (index += 1) {
        if (text[index] == '\\' and index + 1 < text.len) {
            index += 1;
            try out.append(arena, switch (text[index]) {
                't' => '\t',
                'n' => '\n',
                else => text[index],
            });
        } else {
            try out.append(arena, text[index]);
        }
    }

    return out.items;
}

/// Each language over each domain: how many of the domain's messages its translation
/// plugins translate (the domain's own, `.translates` naming it), which they do not, and
/// those plugins.
pub fn of(
    arena: std.mem.Allocator,
    list: []const Language,
    translations: []const OwnedTranslation,
    marked: []const Marked,
) ![]const Coverage {
    std.debug.assert(list.len <= languages.languages_max);
    std.debug.assert(marked.len <= 1024);

    const domains = try domains_of(arena, marked);
    var out: std.ArrayList(Coverage) = .empty;

    for (list) |language| {
        const translated = try translated_by(arena, translations, language.locale);

        for (domains) |domain| {
            var missing: std.ArrayList(Message) = .empty;

            for (domain.messages.items) |message| {
                if (!covered(translated, domain.name, message)) {
                    try missing.append(arena, message);
                }
            }

            const total: u32 = @intCast(domain.messages.items.len);

            try out.append(arena, .{
                .locale = language.locale,
                .label = language.label,
                .domain = domain.name,
                .translated = total - @as(u32, @intCast(missing.items.len)),
                .total = total,
                .missing = missing.items,
                .providers = try providers_of(arena, translated, domain.name),
            });
        }
    }

    return out.items;
}

/// One plugin's translation in a language, as the catalogue's keys, and whose words.
const Translated = struct {
    provider: []const u8,
    domain: []const u8,
    catalog: model.i18n.Catalog,
};

fn translated_by(
    arena: std.mem.Allocator,
    translations: []const OwnedTranslation,
    locale: []const u8,
) ![]const Translated {
    std.debug.assert(locale.len > 0);

    var out: std.ArrayList(Translated) = .empty;

    for (translations) |owned| {
        if (!std.mem.eql(u8, owned.translation.locale, locale)) {
            continue;
        }

        const source: model.i18n.catalog.Source = .{
            .provider = owned.plugin,
            .po = owned.translation.po,
        };

        try out.append(arena, .{
            .provider = owned.plugin,
            .domain = owned.domain,
            .catalog = try model.i18n.Catalog.init(arena, locale, &.{source}, &.{}),
        });
    }

    return out.items;
}

/// Whether one of `domain`'s own translations translates `message`.
fn covered(translated: []const Translated, domain: []const u8, message: Message) bool {
    std.debug.assert(domain.len > 0);

    for (translated) |one| {
        const own = std.mem.eql(u8, one.domain, domain);

        if (own and one.catalog.lookup(message.context, message.id, null) != null) {
            return true;
        }
    }

    return false;
}

/// The plugins translating `domain`'s words.
fn providers_of(
    arena: std.mem.Allocator,
    translated: []const Translated,
    domain: []const u8,
) ![]const []const u8 {
    std.debug.assert(translated.len <= 1024);

    var out: std.ArrayList([]const u8) = .empty;

    for (translated) |one| {
        if (std.mem.eql(u8, one.domain, domain)) {
            try out.append(arena, one.provider);
        }
    }

    return out.items;
}
