//! The words the admin shows from a plugin's doc comments, for its template (`.pot`): a
//! field's (a record's, a setting's, an operation's input) name and help (its first line
//! without the full stop, the rest, all of it), what a `define` declares (a type, a
//! taxonomy, an event: its name and description), an operation's description (its first
//! line), the plugin's own words (its `main.zig`'s `//!`), and the label an operation's
//! input field gets from its name (`tax_rate` reads `Tax rate`). Words on functions and
//! plain declarations are for whoever reads the code.
const std = @import("std");
const marks = @import("../../model/i18n/marks.zig");
const doc_reader = @import("doc_reader.zig");

/// What the admin shows of a doc comment, each once, appended to `found` with its file.
pub fn scan(
    arena: std.mem.Allocator,
    file: doc_reader.File,
    files: []const doc_reader.File,
    found: *std.ArrayList(marks.Message),
) !void {
    std.debug.assert(std.mem.endsWith(u8, file.path, ".zig"));
    std.debug.assert(files.len <= doc_reader.files_max);

    var entries: std.ArrayList(doc_reader.Entry) = .empty;
    const key = try doc_reader.file_key(arena, file.path);

    try doc_reader.read_among(arena, key, file.text, files, &entries);

    for (entries.items) |entry| {
        const plugin_words = std.mem.eql(u8, entry.key, key) and
            std.mem.eql(u8, file.path, "main.zig");

        const skipped = entry.alias.len > 0 or (entry.member == .other and !plugin_words) or
            (entry.member == .field and ends_with_name(container_of(entry.key), "Out"));

        if (skipped) {
            continue;
        }

        try words_of(arena, file.path, entry, found);
    }
}

fn words_of(
    arena: std.mem.Allocator,
    path: []const u8,
    entry: doc_reader.Entry,
    found: *std.ArrayList(marks.Message),
) !void {
    std.debug.assert(entry.key.len > 0);
    std.debug.assert(entry.text.len > 0);

    const parts = doc_reader.split(entry.text);
    const operation = entry.member == .operation;

    // A name as the admin shows it: the first line without its full stop.
    const stop = parts.first.len > 0 and parts.first[parts.first.len - 1] == '.';

    try add(arena, found, path, if (stop) parts.first[0 .. parts.first.len - 1] else parts.first);
    try add(arena, found, path, parts.first);

    if (!operation) {
        try add(arena, found, path, parts.rest);
    }

    if (entry.member == .field and parts.rest.len > 0) {
        try add(arena, found, path, entry.text);
    }

    if (entry.member != .field) {
        return;
    }

    if (named_field(entry.key)) |name| {
        try add(arena, found, path, try label_of_name(arena, name));
    }
}

/// The field an operation's input names (`refund.RefundIn.reason`, `answer.In.page`): what
/// the admin labels by its name on a plugin's page.
fn named_field(key: []const u8) ?[]const u8 {
    std.debug.assert(key.len > 0);

    const last = std.mem.lastIndexOfScalar(u8, key, '.') orelse return null;
    const input = ends_with_name(container_of(key), "In");

    return if (input and last + 1 < key.len) key[last + 1 ..] else null;
}

/// The name of the struct a field's key is under: `RefundIn` of `refund.RefundIn.reason`.
fn container_of(key: []const u8) []const u8 {
    std.debug.assert(key.len > 0);

    const last = std.mem.lastIndexOfScalar(u8, key, '.') orelse return "";
    const container = key[0..last];
    const parent_dot = std.mem.lastIndexOfScalar(u8, container, '.');

    return if (parent_dot) |dot| container[dot + 1 ..] else container;
}

/// `In` or `RefundIn` for `In`: a struct named for what it is, alone or after a word.
fn ends_with_name(name: []const u8, suffix: []const u8) bool {
    std.debug.assert(suffix.len > 0);

    if (!std.mem.endsWith(u8, name, suffix)) {
        return false;
    }

    const before = name.len - suffix.len;

    const previous = if (before == 0) 'A' else name[before - 1];

    return before == 0 or std.ascii.isLower(previous) or std.ascii.isDigit(previous);
}

/// A field's name as the admin labels it: `tax_rate` reads `Tax rate`.
pub fn label_of_name(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
    std.debug.assert(name.len > 0);

    const label = try arena.dupe(u8, name);

    std.mem.replaceScalar(u8, label, '_', ' ');
    label[0] = std.ascii.toUpper(label[0]);

    return label;
}

fn add(
    arena: std.mem.Allocator,
    found: *std.ArrayList(marks.Message),
    path: []const u8,
    text: []const u8,
) !void {
    std.debug.assert(path.len > 0);

    const trimmed = std.mem.trim(u8, text, " \n");

    if (trimmed.len == 0) {
        return;
    }

    try marks.add(arena, found, .{
        .context = "",
        .id = trimmed,
        .plural = "",
    }, path);
}

test "a field's name and help, a type's name, an operation's description; never a function's" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text =
        \\const publr = @import("publr");
        \\
        \\pub const RateIn = struct {
        \\    /// How much tax a line pays, in percent.
        \\    tax_rate: u32,
        \\    /// The rate used when a product names none.
        \\    default: bool = false,
        \\};
        \\
        \\/// A tax class.
        \\///
        \\/// Products name one; its rate is what they pay.
        \\pub const Class = struct {
        \\    /// Name.
        \\    name: []const u8,
        \\};
        \\
        \\/// Whether the rate is in range: for whoever reads this.
        \\fn in_range(rate: u32) bool {
        \\    return rate <= 100;
        \\}
    ;
    const file: doc_reader.File = .{
        .path = "rates.zig",
        .text = text,
    };
    var found: std.ArrayList(marks.Message) = .empty;

    try scan(arena, file, &.{file}, &found);

    const expected = [_][]const u8{
        "How much tax a line pays, in percent",
        "Tax rate",
        "The rate used when a product names none.",
        "Default",
        "A tax class",
        "Products name one; its rate is what they pay.",
        "Name",
    };

    for (expected) |id| {
        const held = for (found.items) |message| {
            if (std.mem.eql(u8, message.id, id)) {
                break true;
            }
        } else false;

        try std.testing.expect(held);
    }

    for (found.items) |message| {
        try std.testing.expect(std.mem.indexOf(u8, message.id, "whoever") == null);
    }
}

test "a field's help and its name's label are in the plugin's template, and come out translated" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const catalog = @import("../../model/i18n/catalog.zig");

    const files = [_]doc_reader.File{.{
        .path = "main.zig",
        .text =
        \\//! Tax: rates by class.
        \\pub const SetIn = struct {
        \\    /// The rate used when a product names none.
        \\    default: bool = false,
        \\};
        ,
    }};
    const template = (try doc_reader.template_check(arena, "tax", &files)).?.text;

    try std.testing.expect(std.mem.indexOf(u8, template, "msgid \"Default\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, template, "msgid \"The rate used when a product " ++
        "names none.\"") != null);

    const polish = try catalog.Catalog.init(arena, "pl", &.{ .{
        .domain = "tax",
        .po = "msgid \"Default\"\nmsgstr \"Domyślna\"\n" ++
            "msgid \"The rate used when a product names none.\"\n" ++
            "msgstr \"Stawka, gdy produkt nie wskazuje żadnej.\"\n",
    }, .{
        .domain = "orders",
        .po = "msgid \"Default\"\nmsgstr \"Domyślne\"\n",
    } });

    try std.testing.expectEqualStrings("Domyślna", polish.lookup("tax", "", "Default", null).?);
    try std.testing.expectEqualStrings("Domyślne", polish.lookup("orders", "", "Default", null).?);
    try std.testing.expectEqualStrings(
        "Stawka, gdy produkt nie wskazuje żadnej.",
        polish.lookup("tax", "", "The rate used when a product names none.", null).?,
    );
}
