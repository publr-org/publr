//! One language's messages, each domain's apart: the core's (`publr`), each plugin's, each
//! app's, from the PO file its translation brings. A message is looked up in the domain whose
//! words it is, then in the core's, never in another plugin's: two plugins translating the
//! same English differently each keep their own. A message's plural form for a count is
//! chosen by the language's rule (`plural.zig`). Built once when the server starts; read by
//! every render.
const std = @import("std");
const po = @import("po.zig");
const plural = @import("plural.zig");

pub const Error = po.Error || error{PluralForms};

/// The core's words: where every domain's lookup ends before the source text.
pub const core_domain = "publr";

/// A PO file and whose words it translates.
pub const Source = struct {
    /// A plugin's name, `publr` for the core's, an app's name for its own words.
    domain: []const u8,
    po: []const u8,
};

/// One domain's messages, by key (`context`, `\x04`, the text; the text alone).
pub const Messages = std.StringHashMapUnmanaged([]const []const u8);

pub const Catalog = struct {
    locale: []const u8,
    rule: plural.Rule,
    domains: std.StringArrayHashMapUnmanaged(Messages) = .empty,

    /// The language's messages from `sources`, each under its domain; a message two files of
    /// one domain hold keeps the first's. A file whose header disagrees with the language on
    /// how many plural forms there are is refused: its translations would land on the wrong
    /// counts.
    pub fn init(
        arena: std.mem.Allocator,
        locale: []const u8,
        sources: []const Source,
    ) Error!Catalog {
        std.debug.assert(locale.len > 0);
        std.debug.assert(sources.len <= 1024);

        var catalog: Catalog = .{
            .locale = locale,
            .rule = plural.rule_of(locale),
        };

        for (sources) |source| {
            try catalog.take(arena, source);
        }

        return catalog;
    }

    fn take(catalog: *Catalog, arena: std.mem.Allocator, source: Source) Error!void {
        std.debug.assert(catalog.locale.len > 0);
        std.debug.assert(source.domain.len > 0);

        const file = try po.parse(arena, source.po);

        if (file.plurals) |declared| {
            if (declared != plural.forms(catalog.rule)) {
                return error.PluralForms;
            }
        }

        const domain = catalog.domains.getOrPut(arena, source.domain) catch {
            return error.OutOfMemory;
        };

        if (!domain.found_existing) {
            domain.value_ptr.* = .empty;
        }

        for (file.messages) |message| {
            std.debug.assert(message.id.len > 0);

            const key = try key_of(arena, message.context, message.id);
            const entry = domain.value_ptr.getOrPut(arena, key) catch return error.OutOfMemory;

            if (!entry.found_existing) {
                entry.value_ptr.* = message.forms;
            }
        }
    }

    /// The translated text in `domain`'s words (empty: the core's), else the core's; the
    /// form for `count` when the message has a plural; null when neither has it.
    pub fn lookup(
        catalog: *const Catalog,
        domain: []const u8,
        context: []const u8,
        id: []const u8,
        count: ?f64,
    ) ?[]const u8 {
        std.debug.assert(id.len > 0);

        if (catalog.own(domain, context, id, count)) |found| {
            return found;
        }

        if (domain.len == 0 or std.mem.eql(u8, domain, core_domain)) {
            return null;
        }

        return catalog.own(core_domain, context, id, count);
    }

    /// The translated text in `domain`'s own words only (empty: the core's).
    pub fn own(
        catalog: *const Catalog,
        domain: []const u8,
        context: []const u8,
        id: []const u8,
        count: ?f64,
    ) ?[]const u8 {
        std.debug.assert(id.len > 0);

        const held = catalog.domains.getPtr(if (domain.len > 0) domain else core_domain);
        const found = held orelse return null;
        var buffer: [1024]u8 = undefined;
        const key = key_in(&buffer, context, id) orelse return null;
        const forms = found.get(key) orelse return null;

        return catalog.form_of(forms, count);
    }

    /// Words whose owner the caller cannot name (a label another plugin stored as text): in
    /// `first`'s, then the core's, then the first other domain that has them.
    pub fn anywhere(
        catalog: *const Catalog,
        first: []const u8,
        context: []const u8,
        id: []const u8,
        count: ?f64,
    ) ?[]const u8 {
        std.debug.assert(id.len > 0);

        if (catalog.lookup(first, context, id, count)) |found| {
            return found;
        }

        for (catalog.domains.keys()) |domain| {
            if (catalog.own(domain, context, id, count)) |found| {
                return found;
            }
        }

        return null;
    }

    fn form_of(catalog: *const Catalog, forms: []const []const u8, count: ?f64) ?[]const u8 {
        std.debug.assert(forms.len > 0);

        const form = if (count) |number| plural.index(catalog.rule, number) else 0;

        return if (form < forms.len) forms[form] else null;
    }

    /// How many messages every domain holds together.
    pub fn messages(catalog: *const Catalog) u32 {
        std.debug.assert(catalog.locale.len > 0);

        var total: u32 = 0;

        for (catalog.domains.values()) |domain| {
            total += domain.count();
        }

        return total;
    }
};

const separator = "\x04";

fn key_of(arena: std.mem.Allocator, context: []const u8, id: []const u8) Error![]const u8 {
    std.debug.assert(id.len > 0);

    if (context.len == 0) {
        return id;
    }

    return std.mem.concat(arena, u8, &.{ context, separator, id }) catch error.OutOfMemory;
}

fn key_in(buffer: *[1024]u8, context: []const u8, id: []const u8) ?[]const u8 {
    std.debug.assert(id.len > 0);

    if (context.len == 0) {
        return id;
    }

    return std.fmt.bufPrint(buffer, "{s}" ++ separator ++ "{s}", .{ context, id }) catch null;
}

test "messages looked up by context and text, plural forms by the language's rule" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const pack =
        \\msgid ""
        \\msgstr "Plural-Forms: nplurals=3; plural=...;\n"
        \\
        \\msgid "Save"
        \\msgstr "Zapisz"
        \\
        \\msgctxt "verb"
        \\msgid "Post"
        \\msgstr "Opublikuj"
        \\
        \\msgid "{count} file"
        \\msgid_plural "{count} files"
        \\msgstr[0] "{count} plik"
        \\msgstr[1] "{count} pliki"
        \\msgstr[2] "{count} plików"
    ;
    const catalog = try Catalog.init(arena, "pl", &.{.{
        .domain = "publr",
        .po = pack,
    }});

    try std.testing.expectEqualStrings("Zapisz", catalog.lookup("", "", "Save", null).?);
    try std.testing.expectEqualStrings("Opublikuj", catalog.lookup("", "verb", "Post", null).?);
    try std.testing.expect(catalog.lookup("", "", "Post", null) == null);
    try std.testing.expectEqualStrings("{count} plik", catalog.lookup("", "", "{count} file", 1).?);
    const few = catalog.lookup("", "", "{count} file", 3).?;
    const many = catalog.lookup("", "", "{count} file", 12).?;

    try std.testing.expectEqualStrings("{count} pliki", few);
    try std.testing.expectEqualStrings("{count} plików", many);

    const two_forms = "msgid \"\"\nmsgstr \"Plural-Forms: nplurals=2;\\n\"\n";

    try std.testing.expectError(error.PluralForms, Catalog.init(arena, "pl", &.{.{
        .domain = "odd",
        .po = two_forms,
    }}));
}

test "two plugins' same words, translated differently, each their own; the core's under both" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const catalog = try Catalog.init(arena, "pl", &.{ .{
        .domain = "publr",
        .po = "msgid \"Save\"\nmsgstr \"Zapisz\"\nmsgid \"Default\"\nmsgstr \"Domyślny\"\n",
    }, .{
        .domain = "orders",
        .po = "msgid \"Default\"\nmsgstr \"Domyślne\"\n",
    }, .{
        .domain = "tax",
        .po = "msgid \"Default\"\nmsgstr \"Standardowa\"\nmsgid \"Rate\"\nmsgstr \"Stawka\"\n",
    } });

    const orders = catalog.lookup("orders", "", "Default", null).?;
    const tax = catalog.lookup("tax", "", "Default", null).?;

    try std.testing.expectEqualStrings("Domyślne", orders);
    try std.testing.expectEqualStrings("Standardowa", tax);
    try std.testing.expectEqualStrings("Domyślny", catalog.lookup("publr", "", "Default", null).?);
    // A plugin's words its translation lacks: the core's, never another plugin's.
    try std.testing.expectEqualStrings("Zapisz", catalog.lookup("orders", "", "Save", null).?);
    try std.testing.expect(catalog.lookup("orders", "", "Rate", null) == null);
    try std.testing.expect(catalog.own("orders", "", "Save", null) == null);
    try std.testing.expectEqualStrings("Stawka", catalog.anywhere("orders", "", "Rate", null).?);
    try std.testing.expectEqual(@as(u32, 5), catalog.messages());
}
