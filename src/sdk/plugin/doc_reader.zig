//! The words of a plugin are its doc comments, and the compiler cannot see comments, so the
//! build reads them first: every `//!` and `///` in a plugin's files, keyed the way Zig names
//! what they document (`operations.answer.In.page`), so comptime finds a field's words by
//! `@typeName`. The same reader serves the compiled-in build and `publr plugin build`.
const std = @import("std");
const marks = @import("../../model/i18n/marks.zig");
const Ast = std.zig.Ast;
const doc_imports = @import("doc_imports.zig");

pub const Entry = struct {
    key: []const u8,
    text: []const u8,
    /// Words kept under another key, in another file: `generated` takes them from there.
    alias: []const u8 = "",
    /// What the words document, which says whether the admin shows them (`doc_words.zig`).
    member: Member = .other,
};

pub const Member = enum {
    /// A struct's field: a record's, a setting's, an operation's input or output.
    field,
    /// A declaration made by a `define` call (a taxonomy, an event, a field group), or a
    /// struct a record's type is made of.
    defined,
    /// An operation's `define`: its first line is its description.
    operation,
    /// A function, a plain declaration, a file's own `//!`: for whoever reads the code.
    other,
};

pub const entries_max: u32 = 4096;
pub const files_max: u32 = 512;
pub const file_bytes_max: u32 = 1 << 20;
pub const depth_max: u32 = 8;
pub const key_len_max: u32 = 256;

const Pending = struct {
    node: Ast.Node.Index,
    key: []const u8,
    depth: u32,
};

/// One file of a plugin: its path under the plugin's folder and its text.
pub const File = struct {
    path: []const u8,
    text: [:0]const u8,
};

pub const Placed = @import("checks.zig").Failures.Placed;

/// A plugin's docs module and what its checks found.
pub const Source = struct {
    source: []const u8,
    problems: []const Placed,
    /// The GROQ texts it prepares, for the checks that parse them.
    queries: []const prepared_queries.Query,
    /// The fields of its records, by file: what the binary gives hints on.
    record_fields: []const PlacedField = &.{},
};

pub const PlacedField = struct {
    path: []const u8,
    field: @import("checks.zig").RecordField,
};

const prepared_queries = @import("prepared_queries.zig");

/// Whether a file is read: Zig, the GROQ files a query embeds, the views whose marked
/// messages the docs module lists (`.ptsx`, `.ts`, `.publr`), and the template (`.pot`).
pub fn read_file(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".zig") or std.mem.endsWith(u8, path, ".groq") or
        std.mem.endsWith(u8, path, ".pot") or marks.wanted(path);
}

/// Every doc comment in a plugin's files and the secrets its strings write, as the Zig source
/// of its docs module, with every plugin check's problem beside its file: the one reading
/// the compiled-in build and `publr plugin build` both run.
pub fn source_of(arena: std.mem.Allocator, files: []const File) !Source {
    const checks = @import("checks.zig");
    const written_secrets = @import("written_secrets.zig");

    std.debug.assert(files.len <= files_max);

    var entries: std.ArrayList(Entry) = .empty;
    var written: std.ArrayList([]const u8) = .empty;
    var problems: std.ArrayList(Placed) = .empty;
    var failures: checks.Failures = .{};
    var queries: std.ArrayList(prepared_queries.Query) = .empty;
    var missing: std.ArrayList(prepared_queries.Missing) = .empty;
    var fields: std.ArrayList(PlacedField) = .empty;

    for (files) |file| {
        if (!std.mem.endsWith(u8, file.path, ".zig")) {
            continue;
        }

        try prepared_queries.read(arena, file, files, &queries, &missing);

        var found: std.ArrayList(checks.Problem) = .empty;

        try read_among(arena, try file_key(arena, file.path), file.text, files, &entries);
        try written_secrets.read(arena, file.text, &written);
        try checks.check(arena, file.path, file.text, &found);

        var its_fields: std.ArrayList(checks.RecordField) = .empty;

        try checks.record_fields(arena, file.text, &its_fields);

        for (its_fields.items) |field| {
            try fields.append(arena, .{
                .path = file.path,
                .field = field,
            });
        }
        try failures.read(arena, file.path, file.text);

        for (found.items) |problem| {
            try problems.append(arena, .{
                .path = file.path,
                .problem = problem,
            });
        }
    }

    try problems.appendSlice(arena, try failures.problems(arena));

    for (missing.items) |each| {
        try problems.append(arena, .{
            .path = each.path,
            .problem = .{
                .line = each.line,
                .message = try std.fmt.allocPrint(arena, "the query embeds `{s}`, which " ++
                    "is not in the plugin's folder", .{each.embedded}),
            },
        });
    }

    const words = try generated(arena, entries.items);
    const secrets = try written_secrets.source(arena, written.items);
    const prepared = try prepared_queries.source(arena, queries.items);
    const messages = try messages_source(arena, files);
    var warned: std.ArrayList(u8) = .empty;

    // The warnings ride along to the plugin's page: its manifest reads them from here.
    try warned.appendSlice(arena, "\npub const warnings = [_][]const u8{\n");

    for (problems.items) |placed| {
        if (placed.problem.warning) {
            const line = try std.fmt.allocPrint(arena, "{s}:{d}: {s}", .{
                placed.path,
                placed.problem.line,
                placed.problem.message,
            });

            try warned.print(arena, "    \"{f}\",\n", .{std.zig.fmtString(line)});
        }
    }

    try warned.appendSlice(arena, "};\n");

    return .{
        .source = try std.mem.concat(arena, u8, &.{
            words,
            secrets,
            prepared,
            messages,
            warned.items,
        }),
        .problems = problems.items,
        .record_fields = fields.items,
        .queries = queries.items,
    };
}

/// Every message the plugin marks for translators, `[context, id]` each once: what a
/// language's coverage of its words is counted against, the same its template holds.
fn messages_source(arena: std.mem.Allocator, files: []const File) ![]const u8 {
    std.debug.assert(files.len <= files_max);

    const found = try messages_of(arena, files);
    var out: std.ArrayList(u8) = .empty;

    try out.appendSlice(arena, "\npub const messages = [_][2][]const u8{\n");

    for (found) |message| {
        try out.print(arena, "    .{{ \"{f}\", \"{f}\" }},\n", .{
            std.zig.fmtString(message.context),
            std.zig.fmtString(message.id),
        });
    }

    try out.appendSlice(arena, "};\n");

    std.debug.assert(out.items.len > 0);

    return out.items;
}

/// The plugin's words for translators: its name for people (the opening of its `main.zig`'s
/// `//!`), every message it marks, every label, description and noun it declares, and the
/// words the admin shows from its doc comments and its operations' field names
/// (`doc_words.zig`).
pub fn messages_of(arena: std.mem.Allocator, files: []const File) ![]const marks.Message {
    std.debug.assert(files.len <= files_max);

    var found: std.ArrayList(marks.Message) = .empty;
    // By path: the same words in the same order however the folder was walked.
    const sorted = try arena.dupe(File, files);

    std.mem.sort(File, sorted, {}, path_less);

    if (label_in(files)) |label| {
        var named: marks.Message = .{
            .context = "",
            .id = label,
            .plural = "",
        };

        try named.places.append(arena, "main.zig");
        try found.append(arena, named);
    }

    for (sorted) |file| {
        // A plugin in a folder below (a test's probe) has words of its own.
        if (nested(files, file.path)) {
            continue;
        }

        if (marks.wanted(file.path)) {
            try marks.scan(arena, file.path, file.text, "", &found);
        }

        if (std.mem.endsWith(u8, file.path, ".zig")) {
            try marks.scan_declared(arena, file.path, file.text, "", &found);
            try @import("doc_words.zig").scan(arena, file, files, &found);
        }
    }

    return found.items;
}

fn path_less(_: void, left: File, right: File) bool {
    return std.mem.lessThan(u8, left.path, right.path);
}

/// Whether `path` is under a folder below the plugin's own holding a `main.zig`.
fn nested(files: []const File, path: []const u8) bool {
    std.debug.assert(path.len > 0);

    for (files) |file| {
        const parent = std.fs.path.dirname(file.path) orelse continue;
        const plugin = std.mem.endsWith(u8, file.path, "/main.zig");
        const under = path.len > parent.len and std.mem.startsWith(u8, path, parent) and
            path[parent.len] == '/';

        if (plugin and under) {
            return true;
        }
    }

    return false;
}

/// The plugin's template, `i18n/<plugin>.pot`, as its words are now.
pub fn template_of(arena: std.mem.Allocator, files: []const File) ![]const u8 {
    std.debug.assert(files.len <= files_max);

    var out: std.Io.Writer.Allocating = .init(arena);

    try marks.template.write(&out.writer, try messages_of(arena, files), .files);

    return out.written();
}

/// Whether the plugin is a translation plugin (`.translates` in its manifest): it ships a
/// PO file, never a template.
pub fn translates(files: []const File) bool {
    std.debug.assert(files.len <= files_max);

    for (files) |file| {
        if (std.mem.eql(u8, file.path, "main.zig")) {
            return std.mem.indexOf(u8, file.text, ".translates = \"") != null;
        }
    }

    return false;
}

/// A plugin's template as it should be, where it goes, and whether the one in its folder
/// is that.
pub const Template = struct {
    /// `i18n/<plugin>.pot`, in the plugin's folder.
    path: []const u8,
    text: []const u8,
    current: bool,
    /// There is none in the folder yet: the build writes it and goes on.
    missing: bool,
};

/// The template `plugin`'s files make; null for a translation plugin, which has none.
pub fn template_check(
    arena: std.mem.Allocator,
    plugin: []const u8,
    files: []const File,
) !?Template {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(files.len <= files_max);

    if (translates(files)) {
        return null;
    }

    const path = try std.fmt.allocPrint(arena, "i18n/{s}.pot", .{plugin});
    const text = try template_of(arena, files);
    const found: ?File = for (files) |file| {
        if (std.mem.eql(u8, file.path, path)) {
            break file;
        }
    } else null;

    return .{
        .path = path,
        .text = text,
        .current = found != null and std.mem.eql(u8, found.?.text, text),
        .missing = found == null,
    };
}

test "a plugin's template: current, stale, or none for a translation plugin" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const main_zig = "//! Notes: keeps notes\nconst said = ctx.t(\"Saved\");\n";
    const missing = [_]File{.{
        .path = "main.zig",
        .text = main_zig,
    }};
    const made = (try template_check(arena, "notes", &missing)).?;

    try std.testing.expect(!made.current);
    try std.testing.expectEqualStrings("i18n/notes.pot", made.path);
    try std.testing.expect(std.mem.indexOf(u8, made.text, "msgid \"Saved\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, made.text, "msgid \"Notes\"") != null);

    const kept = [_]File{ missing[0], .{
        .path = "i18n/notes.pot",
        .text = try arena.dupeSentinel(u8, made.text, 0),
    } };

    try std.testing.expect((try template_check(arena, "notes", &kept)).?.current);

    const stale = [_]File{ .{
        .path = "main.zig",
        .text = "//! Notes: keeps notes\nconst said = ctx.t(\"Kept\");\n",
    }, kept[1] };

    try std.testing.expect(!(try template_check(arena, "notes", &stale)).?.current);

    const translation = [_]File{.{
        .path = "main.zig",
        .text = "//! Polski\nconst manifest = .{ .translates = \"notes\" };\n",
    }};

    try std.testing.expect(try template_check(arena, "language_notes_pl", &translation) == null);
}

/// The label `main.zig`'s first `//!` line opens with, when it opens with one.
fn label_in(files: []const File) ?[]const u8 {
    std.debug.assert(files.len <= files_max);

    const unnamed = "-";

    for (files) |file| {
        if (!std.mem.eql(u8, file.path, "main.zig")) {
            continue;
        }

        const start = std.mem.indexOf(u8, file.text, "//!") orelse return null;
        const end = std.mem.indexOfScalarPos(u8, file.text, start, '\n') orelse file.text.len;
        const first = std.mem.trim(u8, file.text[start + 3 .. end], " ");
        const label = @import("../../model/plugin_label.zig").of(unnamed, first);

        return if (label.ptr == unnamed.ptr) null else label;
    }

    return null;
}

/// Whether any problem is an error: warnings never stop a build or an install.
pub fn failing(problems: []const Placed) bool {
    std.debug.assert(problems.len <= 1 << 16);

    for (problems) |placed| {
        if (!placed.problem.warning) {
            return true;
        }
    }

    return false;
}

/// `operations/answer.zig` as Zig names it: `operations.answer`.
pub fn file_key(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    std.debug.assert(path.len > 0);
    std.debug.assert(std.mem.endsWith(u8, path, ".zig"));

    const stem = path[0 .. path.len - ".zig".len];
    const key = try arena.dupe(u8, stem);

    for (key) |*byte| {
        if (byte.* == '/' or byte.* == '\\') {
            byte.* = '.';
        }
    }

    return key;
}

/// Every doc comment in one file, appended to `out`: the file's `//!` under its own key, each
/// `///` under the path of the declaration or field it documents. A file that does not parse
/// adds nothing; the compiler reports it.
pub fn read(
    arena: std.mem.Allocator,
    key: []const u8,
    text: [:0]const u8,
    out: *std.ArrayList(Entry),
) !void {
    return read_among(arena, key, text, &.{}, out);
}

/// `read`, with the plugin's other files at hand: a hook list another file holds
/// (`.hooks = place.hooks ++ money.hooks`) is read from there.
pub fn read_among(
    arena: std.mem.Allocator,
    key: []const u8,
    text: [:0]const u8,
    files: []const File,
    out: *std.ArrayList(Entry),
) !void {
    std.debug.assert(key.len > 0 and key.len <= key_len_max);
    std.debug.assert(text.len < std.math.maxInt(u32));

    var tree = try Ast.parse(arena, text, .{});

    if (tree.errors.len > 0) {
        return;
    }

    const file_words = try container_doc(arena, &tree);

    if (file_words) |words| {
        try add(arena, out, key, words);
    }

    try collect(arena, &tree, tree.rootDecls(), key, out);
    try collect_definitions(arena, &tree, file_words, out);
    try collect_hooks(arena, &tree, key, files, out);
}

/// The members' own words, then those of every container nested under them.
fn collect(
    arena: std.mem.Allocator,
    tree: *const Ast,
    roots: []const Ast.Node.Index,
    key: []const u8,
    out: *std.ArrayList(Entry),
) !void {
    std.debug.assert(key.len > 0);
    std.debug.assert(tree.errors.len == 0);

    var pending: std.ArrayList(Pending) = .empty;

    try pending.append(arena, .{
        .node = .root,
        .key = key,
        .depth = 0,
    });

    while (pending.pop()) |item| {
        var buffer: [2]Ast.Node.Index = undefined;
        const members = if (item.node == .root) roots else members: {
            const container = tree.fullContainerDecl(&buffer, item.node) orelse continue;
            break :members container.ast.members;
        };

        for (members) |member| {
            const name = name_of(tree, member) orelse continue;
            const member_key = try std.fmt.allocPrint(arena, "{s}.{s}", .{ item.key, name });

            if (try member_doc(arena, tree, member)) |words| {
                try add(arena, out, member_key, words);
                out.items[out.items.len - 1].member = member_of(tree, member);
            }

            const inner = container_of(tree, member) orelse continue;

            if (item.depth + 1 < depth_max) {
                try pending.append(arena, .{
                    .node = inner,
                    .key = member_key,
                    .depth = item.depth + 1,
                });
            }
        }
    }
}

/// Every `publr.operation.define(In, Out, .{ .name = "answer", ... })` in the file: its words
/// filed under `operation:answer`, from the `///` above it or else the file's `//!`, so the
/// operation finds them wherever it is declared. A `publr.taxonomy.define(.{ .name })` the
/// same, under `taxonomy:<name>`.
fn collect_definitions(
    arena: std.mem.Allocator,
    tree: *const Ast,
    file_words: ?[]const u8,
    out: *std.ArrayList(Entry),
) !void {
    std.debug.assert(tree.errors.len == 0);
    std.debug.assert(tree.nodes.len > 0);

    for (0..tree.nodes.len) |index| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
        const declaration = tree.fullVarDecl(node) orelse continue;
        const init = declaration.ast.init_node.unwrap() orelse continue;

        // A taxonomy's name and description: `taxonomy:<name>`, the same way.
        if (defined_name(tree, init, "taxonomy.define")) |name| {
            const words = try member_doc(arena, tree, node) orelse file_words orelse continue;

            try add(arena, out, try std.fmt.allocPrint(arena, "taxonomy:{s}", .{name}), words);
            continue;
        }

        // A ledger's words and each of its accounts': `ledger`, `ledger.<account>`.
        if (try ledger_words(arena, tree, node, init, file_words, out)) {
            continue;
        }

        const verb = defined_name(tree, init, "operation.define") orelse continue;
        const words = try member_doc(arena, tree, node) orelse file_words orelse continue;
        const key = try std.fmt.allocPrint(arena, "operation:{s}", .{verb});

        try add(arena, out, key, words);

        // Its own `.validate` and `.authorize` functions' `///`: the "Checked" and "Who may
        // call it" lines.
        inline for (.{ "validate", "authorize" }) |part| {
            if (option_of(tree, init, "operation.define", part)) |given| {
                if (try function_doc(arena, tree, given)) |function_words| {
                    const part_key = try std.fmt.allocPrint(arena, "{s}:{s}", .{ key, part });

                    try add(arena, out, part_key, function_words);
                }
            }
        }
    }
}

/// `publr.ledger.define(struct { ... }, ...)`: the declaration's `///` under `ledger`, each
/// account field's under `ledger.<name>`. False for any other call.
fn ledger_words(
    arena: std.mem.Allocator,
    tree: *const Ast,
    node: Ast.Node.Index,
    init: Ast.Node.Index,
    file_words: ?[]const u8,
    out: *std.ArrayList(Entry),
) !bool {
    std.debug.assert(tree.errors.len == 0);
    std.debug.assert(@backingInt(init) < tree.nodes.len);

    var call_buffer: [1]Ast.Node.Index = undefined;
    const call = tree.fullCall(&call_buffer, init) orelse return false;

    if (!std.mem.endsWith(u8, node_source(tree, call.ast.fn_expr), "ledger.define")) {
        return false;
    }

    if (try member_doc(arena, tree, node) orelse file_words) |words| {
        try add(arena, out, "ledger", words);
    }

    if (call.ast.params.len == 0) {
        return true;
    }

    var buffer: [2]Ast.Node.Index = undefined;
    const accounts = declared_value(tree, call.ast.params[0]);
    const container = tree.fullContainerDecl(&buffer, accounts) orelse return true;

    for (container.ast.members) |member| {
        const name = name_of(tree, member) orelse continue;
        const words = try member_doc(arena, tree, member) orelse continue;

        try add(arena, out, try std.fmt.allocPrint(arena, "ledger.{s}", .{name}), words);
    }

    return true;
}

/// The `///` of the file's function a name stands for; null for anything else.
fn function_doc(arena: std.mem.Allocator, tree: *const Ast, node: Ast.Node.Index) !?[]const u8 {
    std.debug.assert(@backingInt(node) < tree.nodes.len);

    if (tree.nodeTag(node) != .identifier) {
        return null;
    }

    const function = root_named(tree, tree.tokenSlice(tree.nodeMainToken(node))) orelse {
        return null;
    };

    if (tree.nodeTag(function) != .fn_decl) {
        return null;
    }

    return member_doc(arena, tree, function);
}

/// One hook in a `.hooks` list, with the file it is written in: its run function's words are
/// found there.
const Listed = struct {
    tree: *const Ast,
    key: []const u8,
    node: Ast.Node.Index,
};

/// A hook's or modifier's reason, its `run` function's `///`, filed under `hook:<position>` in
/// `publr.plugin.define`'s `.hooks`, written there, in a constant it names, or in another
/// file's constant (`place.hooks`).
fn collect_hooks(
    arena: std.mem.Allocator,
    tree: *const Ast,
    key: []const u8,
    files: []const File,
    out: *std.ArrayList(Entry),
) !void {
    std.debug.assert(tree.errors.len == 0);
    std.debug.assert(tree.nodes.len > 0);

    for (0..tree.nodes.len) |index| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
        const hooks = option_of(tree, node, "plugin.define", "hooks") orelse continue;
        var elements: std.ArrayList(Listed) = .empty;
        const at: Listed = .{
            .tree = tree,
            .key = key,
            .node = hooks,
        };

        if (!try hook_elements(arena, files, at, &elements, 0)) {
            return;
        }

        for (elements.items, 0..) |element, position| {
            const hook_key = try std.fmt.allocPrint(arena, "hook:{d}", .{position});

            try hook_words(arena, element, hook_key, out);
        }

        return;
    }
}

/// The words of one listed hook, its run function's, under `hook_key`.
fn hook_words(
    arena: std.mem.Allocator,
    element: Listed,
    hook_key: []const u8,
    out: *std.ArrayList(Entry),
) !void {
    const tree = element.tree;
    const run = run_of(tree, element.node) orelse return;

    std.debug.assert(hook_key.len > 0);

    if (try imported_member(arena, tree, element.key, run)) |target| {
        return out.append(arena, .{
            .key = hook_key,
            .text = "",
            .alias = target,
        });
    }

    if (tree.nodeTag(run) != .identifier) {
        return;
    }

    const function = root_named(tree, tree.tokenSlice(tree.nodeMainToken(run))) orelse return;
    const words = try member_doc(arena, tree, function) orelse return;

    try add(arena, out, hook_key, words);
}

/// `Shout.run`, where the file says `const Shout = @import("hooks/shout.zig")`: the key its
/// words are kept under (`hooks.shout.run`); null for anything else.
fn imported_member(
    arena: std.mem.Allocator,
    tree: *const Ast,
    key: []const u8,
    node: Ast.Node.Index,
) !?[]const u8 {
    std.debug.assert(key.len > 0);

    if (tree.nodeTag(node) != .field_access) {
        return null;
    }

    const written = node_source(tree, node);
    const dot = std.mem.indexOfScalar(u8, written, '.') orelse return null;
    const declared = root_named(tree, written[0..dot]) orelse return null;
    const declaration = tree.fullVarDecl(declared) orelse return null;
    const init = declaration.ast.init_node.unwrap() orelse return null;
    const source = node_source(tree, init);
    const prefix = "@import(\"";

    if (!std.mem.startsWith(u8, source, prefix) or !std.mem.endsWith(u8, source, "\")")) {
        return null;
    }

    const path = source[prefix.len .. source.len - 2];

    return doc_imports.member_key(arena, key, path, written[dot + 1 ..]);
}

/// The function a hook names, its last argument: `publr.before(Target, run)`, `after`, `on`,
/// `publr.modify("name", run)`, `publr.modify_all("name", run)`; and the hook
/// `publr.hook.about("type", hook)` narrows, read through it.
fn run_of(tree: *const Ast, node: Ast.Node.Index) ?Ast.Node.Index {
    std.debug.assert(@backingInt(node) < tree.nodes.len);

    var call_buffer: [1]Ast.Node.Index = undefined;
    var call = tree.fullCall(&call_buffer, node) orelse return null;
    var function = node_source(tree, call.ast.fn_expr);
    const shapes = [_][]const u8{
        "publr.before",
        "publr.after",
        "publr.on",
        "publr.modify",
        "publr.modify_all",
    };

    if (call.ast.params.len != 2) {
        return null;
    }

    // Narrowed to one type: the hook is the call it wraps, written there or named.
    if (std.mem.endsWith(u8, function, "hook.about")) {
        const narrowed = declared_value(tree, call.ast.params[1]);

        call = tree.fullCall(&call_buffer, narrowed) orelse return null;
        function = node_source(tree, call.ast.fn_expr);

        if (call.ast.params.len != 2) {
            return null;
        }
    }

    for (shapes) |shape| {
        if (std.mem.endsWith(u8, function, shape)) {
            return call.ast.params[1];
        }
    }

    return null;
}

/// The value given to `.<field>` in a call to a function whose path ends `callee`.
fn option_of(
    tree: *const Ast,
    node: Ast.Node.Index,
    comptime callee: []const u8,
    comptime field_name: []const u8,
) ?Ast.Node.Index {
    std.debug.assert(@backingInt(node) < tree.nodes.len);

    var call_buffer: [1]Ast.Node.Index = undefined;
    const call = tree.fullCall(&call_buffer, node) orelse return null;
    const function = node_source(tree, call.ast.fn_expr);

    if (!std.mem.endsWith(u8, function, callee) or call.ast.params.len == 0) {
        return null;
    }

    var init_buffer: [2]Ast.Node.Index = undefined;
    const options = call.ast.params[call.ast.params.len - 1];
    const init = tree.fullStructInit(&init_buffer, options) orelse return null;

    for (init.ast.fields) |field| {
        if (std.mem.eql(u8, tree.tokenSlice(tree.firstToken(field) - 2), field_name)) {
            return field;
        }
    }

    return null;
}

/// A name's value when it names a constant of the file; the node itself otherwise.
fn declared_value(tree: *const Ast, node: Ast.Node.Index) Ast.Node.Index {
    std.debug.assert(@backingInt(node) < tree.nodes.len);

    if (tree.nodeTag(node) != .identifier) {
        return node;
    }

    const declared = root_named(tree, tree.tokenSlice(tree.nodeMainToken(node))) orelse {
        return node;
    };
    const declaration = tree.fullVarDecl(declared) orelse return node;

    return declaration.ast.init_node.unwrap() orelse node;
}

/// The hooks a `.hooks` value lists, in order: a list written out, a constant naming one,
/// another file's constant (`place.hooks`), or lists joined with `++`, at any depth. False
/// when part of it cannot be read (a list a function builds): no hook of it is given words
/// then, rather than words at the wrong places, and the sandboxed build fails naming them.
fn hook_elements(
    arena: std.mem.Allocator,
    files: []const File,
    at: Listed,
    out: *std.ArrayList(Listed),
    depth: u32,
) !bool {
    const tree = at.tree;

    std.debug.assert(@backingInt(at.node) < tree.nodes.len);

    if (depth > 16) {
        return false;
    }

    const value = unwrapped(tree, declared_value(tree, at.node));

    if (tree.nodeTag(value) == .array_cat) {
        const sides = tree.nodeData(value).node_and_node;

        inline for (.{ sides[0], sides[1] }) |side| {
            var each = at;

            each.node = side;

            if (!try hook_elements(arena, files, each, out, depth + 1)) {
                return false;
            }
        }

        return true;
    }

    if (tree.nodeTag(value) == .field_access) {
        const elsewhere = try other_file_constant(arena, files, at.key, tree, value) orelse
            return false;

        return hook_elements(arena, files, elsewhere, out, depth + 1);
    }

    var buffer: [2]Ast.Node.Index = undefined;
    const array = tree.fullArrayInit(&buffer, value) orelse return false;

    for (array.ast.elements) |element| {
        var each = at;

        each.node = element;
        try out.append(arena, each);
    }

    return true;
}

/// `place.hooks`, where the file says `const place = @import("place.zig")`: that constant's
/// value in that file; null when it is not one of the plugin's files or has no such constant.
fn other_file_constant(
    arena: std.mem.Allocator,
    files: []const File,
    key: []const u8,
    tree: *const Ast,
    node: Ast.Node.Index,
) !?Listed {
    std.debug.assert(key.len > 0);
    std.debug.assert(tree.nodeTag(node) == .field_access);

    const written = node_source(tree, node);
    const dot = std.mem.lastIndexOfScalar(u8, written, '.') orelse return null;
    const member = written[dot + 1 ..];
    const target = try imported_member(arena, tree, key, node) orelse return null;
    const file_key_of = target[0 .. target.len - member.len - 1];

    for (files) |file| {
        if (!std.mem.endsWith(u8, file.path, ".zig")) {
            continue;
        }

        if (!std.mem.eql(u8, try file_key(arena, file.path), file_key_of)) {
            continue;
        }

        const parsed = try arena.create(Ast);

        parsed.* = try Ast.parse(arena, file.text, .{});

        if (parsed.errors.len > 0) {
            return null;
        }

        const declared = root_named(parsed, member) orelse return null;
        const declaration = parsed.fullVarDecl(declared) orelse return null;

        return .{
            .tree = parsed,
            .key = file_key_of,
            .node = declaration.ast.init_node.unwrap() orelse return null,
        };
    }

    return null;
}

/// `&.{ ... }` as its `.{ ... }`.
fn unwrapped(tree: *const Ast, node: Ast.Node.Index) Ast.Node.Index {
    std.debug.assert(@backingInt(node) < tree.nodes.len);

    if (tree.nodeTag(node) == .address_of) {
        return tree.nodeData(node).node;
    }

    return node;
}

/// The file's top-level declaration called `name`; null when there is none.
fn root_named(tree: *const Ast, name: []const u8) ?Ast.Node.Index {
    std.debug.assert(name.len > 0);

    for (tree.rootDecls()) |member| {
        const found = name_of(tree, member) orelse continue;

        if (std.mem.eql(u8, found, name)) {
            return member;
        }
    }

    return null;
}

fn node_source(tree: *const Ast, node: Ast.Node.Index) []const u8 {
    std.debug.assert(@backingInt(node) < tree.nodes.len);

    const start = tree.tokenStart(tree.firstToken(node));
    const last = tree.lastToken(node);

    return tree.source[start .. tree.tokenStart(last) + tree.tokenSlice(last).len];
}

/// The `.name` a `<callee>(..., .{ .name = "x", ... })` call gives; null for any other node.
fn defined_name(tree: *const Ast, node: Ast.Node.Index, comptime callee: []const u8) ?[]const u8 {
    std.debug.assert(callee.len > 0);

    const field = option_of(tree, node, callee, "name") orelse return null;

    if (tree.nodeTag(field) != .string_literal) {
        return null;
    }

    const literal = tree.tokenSlice(tree.nodeMainToken(field));

    return literal[1 .. literal.len - 1];
}

fn add(
    arena: std.mem.Allocator,
    out: *std.ArrayList(Entry),
    key: []const u8,
    text: []const u8,
) !void {
    std.debug.assert(key.len > 0);
    std.debug.assert(text.len > 0);

    if (out.items.len == entries_max) {
        return error.TooManyDocComments;
    }

    if (key.len > key_len_max) {
        return error.DocKeyTooLong;
    }

    try out.append(arena, .{
        .key = key,
        .text = text,
    });
}

fn member_of(tree: *const Ast, member: Ast.Node.Index) Member {
    std.debug.assert(@backingInt(member) < tree.nodes.len);

    if (tree.fullContainerField(member) != null) {
        return .field;
    }

    const declaration = tree.fullVarDecl(member) orelse return .other;
    const init = declaration.ast.init_node.unwrap() orelse return .other;
    var container_buffer: [2]Ast.Node.Index = undefined;

    if (tree.fullContainerDecl(&container_buffer, init) != null) {
        return .defined;
    }

    var buffer: [1]Ast.Node.Index = undefined;
    const call = tree.fullCall(&buffer, init) orelse return .other;
    const callee = node_source(tree, call.ast.fn_expr);

    if (!std.mem.endsWith(u8, callee, ".define")) {
        return .other;
    }

    return if (std.mem.indexOf(u8, callee, "operation") != null) .operation else .defined;
}

/// A declaration's or field's name; null for anything else (tests, `comptime` blocks).
fn name_of(tree: *const Ast, member: Ast.Node.Index) ?[]const u8 {
    std.debug.assert(tree.nodes.len > 0);
    std.debug.assert(@backingInt(member) < tree.nodes.len);

    if (tree.fullVarDecl(member)) |declaration| {
        return tree.tokenSlice(declaration.ast.mut_token + 1);
    }

    if (tree.fullContainerField(member)) |field| {
        return tree.tokenSlice(field.ast.main_token);
    }

    var buffer: [1]Ast.Node.Index = undefined;

    if (tree.fullFnProto(&buffer, member)) |proto| {
        const token = proto.name_token orelse return null;
        return tree.tokenSlice(token);
    }

    if (tree.nodeTag(member) == .fn_decl) {
        const proto_node = tree.nodeData(member).node_and_node[0];
        const proto = tree.fullFnProto(&buffer, proto_node) orelse return null;
        const token = proto.name_token orelse return null;

        return tree.tokenSlice(token);
    }

    return null;
}

/// The struct, enum or union a member declares inline: `const In = struct { ... }`, or a
/// field typed `struct { ... }`. Null for anything else.
fn container_of(tree: *const Ast, member: Ast.Node.Index) ?Ast.Node.Index {
    std.debug.assert(tree.nodes.len > 0);
    std.debug.assert(@backingInt(member) < tree.nodes.len);

    var buffer: [2]Ast.Node.Index = undefined;

    if (tree.fullVarDecl(member)) |declaration| {
        const init = declaration.ast.init_node.unwrap() orelse return null;
        _ = tree.fullContainerDecl(&buffer, init) orelse return null;

        return init;
    }

    if (tree.fullContainerField(member)) |field| {
        const kind = field.ast.type_expr.unwrap() orelse return null;
        _ = tree.fullContainerDecl(&buffer, kind) orelse return null;

        return kind;
    }

    return null;
}

/// The `///` lines right above a member, joined; null when there are none.
fn member_doc(arena: std.mem.Allocator, tree: *const Ast, member: Ast.Node.Index) !?[]const u8 {
    std.debug.assert(tree.nodes.len > 0);
    std.debug.assert(@backingInt(member) < tree.nodes.len);

    const first = tree.firstToken(member);
    var start = first;

    while (start > 0 and tree.tokenTag(start - 1) == .doc_comment) {
        start -= 1;
    }

    if (start == first) {
        return null;
    }

    return try joined(arena, tree, start, first, "///");
}

/// The `//!` lines at the top of the file, joined; null when there are none.
fn container_doc(arena: std.mem.Allocator, tree: *const Ast) !?[]const u8 {
    std.debug.assert(tree.tokens.len > 0);
    std.debug.assert(tree.errors.len == 0);

    var end: Ast.TokenIndex = 0;

    while (end < tree.tokens.len and tree.tokenTag(end) == .container_doc_comment) {
        end += 1;
    }

    if (end == 0) {
        return null;
    }

    return try joined(arena, tree, 0, end, "//!");
}

fn joined(
    arena: std.mem.Allocator,
    tree: *const Ast,
    start: Ast.TokenIndex,
    end: Ast.TokenIndex,
    marker: []const u8,
) ![]const u8 {
    std.debug.assert(start < end);
    std.debug.assert(marker.len == 3);

    var text: std.ArrayList(u8) = .empty;

    for (start..end) |index| {
        const raw = tree.tokenSlice(@intCast(index));
        const after = raw[marker.len..];
        const line = if (std.mem.startsWith(u8, after, " ")) after[1..] else after;

        if (text.items.len > 0) {
            try text.append(arena, '\n');
        }

        try text.appendSlice(arena, std.mem.trimEnd(u8, line, " \t\r"));
    }

    return text.items;
}

/// The entries as a Zig source file the build adds beside the plugin: each a declaration
/// named by its key, found by name, never by looking through the rest, and split here into
/// its first line and the rest so compiling the plugin reads no text a byte at a time. A key
/// read twice keeps its first words.
pub fn generated(arena: std.mem.Allocator, entries: []const Entry) ![]const u8 {
    std.debug.assert(entries.len <= entries_max);

    var out: std.ArrayList(u8) = .empty;

    try out.appendSlice(arena, "const words = struct {\n");

    for (entries, 0..) |entry, index| {
        if (seen_before(entries[0..index], entry.key)) {
            continue;
        }

        const text = if (entry.alias.len > 0)
            text_of(entries, entry.alias) orelse continue
        else
            entry.text;
        const parts = split(text);

        try out.print(arena, "    pub const @\"{f}\" = .{{ \"{f}\", \"{f}\", \"{f}\" }};\n", .{
            std.zig.fmtString(entry.key),
            std.zig.fmtString(text),
            std.zig.fmtString(parts.first),
            std.zig.fmtString(parts.rest),
        });
    }

    try out.appendSlice(arena, "};\n\n" ++
        "pub fn get(comptime key: []const u8) ?[]const u8 {\n" ++
        "    return if (@hasDecl(words, key)) @field(words, key)[0] else null;\n" ++
        "}\n\n" ++
        "pub fn first(comptime key: []const u8) ?[]const u8 {\n" ++
        "    return if (@hasDecl(words, key)) @field(words, key)[1] else null;\n" ++
        "}\n\n" ++
        "pub fn rest(comptime key: []const u8) ?[]const u8 {\n" ++
        "    return if (@hasDecl(words, key)) @field(words, key)[2] else null;\n" ++
        "}\n");

    return out.items;
}

/// The words kept under `key` itself, never through another alias.
fn text_of(entries: []const Entry, key: []const u8) ?[]const u8 {
    std.debug.assert(key.len > 0);
    std.debug.assert(entries.len <= entries_max);

    for (entries) |entry| {
        if (entry.alias.len == 0 and std.mem.eql(u8, entry.key, key)) {
            return entry.text;
        }
    }

    return null;
}

pub const Parts = struct {
    /// The first line, without the spaces around it.
    first: []const u8,
    /// Everything after it, without the blank lines and spaces around it.
    rest: []const u8,
};

/// Words as the admin and the help show them: a name or summary, then the text under it.
pub fn split(text: []const u8) Parts {
    const end = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    const parts: Parts = .{
        .first = std.mem.trim(u8, text[0..end], " "),
        .rest = std.mem.trim(u8, text[end..], " \n"),
    };

    std.debug.assert(parts.first.len <= text.len);
    std.debug.assert(parts.rest.len <= text.len);

    return parts;
}

fn seen_before(earlier: []const Entry, key: []const u8) bool {
    std.debug.assert(earlier.len <= entries_max);

    for (earlier) |entry| {
        if (std.mem.eql(u8, entry.key, key)) {
            return true;
        }
    }

    return false;
}

test "a file's own words and every declaration's" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\//! Asks visitors whether a page helped.
        \\//!
        \\//! The answers show under Page answers.
        \\const publr = @import("publr");
        \\
        \\pub const In = struct {
        \\    /// The page's address
        \\    page: []const u8,
        \\    /// What the visitor
        \\    ///   answered
        \\    data: struct {
        \\        /// Yes or no
        \\        yes: bool,
        \\    },
        \\    undocumented: u8,
        \\};
        \\
        \\/// Counts the answer.
        \\pub fn run() void {}
        \\
        \\test "not a declaration" {}
        \\
    ;
    var entries: std.ArrayList(Entry) = .empty;

    try read(arena, "operations.answer", text, &entries);

    const expected = [_]Entry{
        .{
            .key = "operations.answer",
            .text = "Asks visitors whether a page helped.\n\nThe answers show under Page answers.",
        },
        .{
            .key = "operations.answer.run",
            .text = "Counts the answer.",
        },
        .{
            .key = "operations.answer.In.page",
            .text = "The page's address",
        },
        .{
            .key = "operations.answer.In.data",
            .text = "What the visitor\n  answered",
        },
        .{
            .key = "operations.answer.In.data.yes",
            .text = "Yes or no",
        },
    };

    try std.testing.expectEqual(expected.len, entries.items.len);

    for (expected) |want| {
        const found = for (entries.items) |entry| {
            if (std.mem.eql(u8, entry.key, want.key)) {
                break entry;
            }
        } else return error.TestExpectedEqual;

        try std.testing.expectEqualStrings(want.text, found.text);
    }
}

test "an operation's words filed under its name" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\//! Records a visitor's answer.
        \\const publr = @import("publr");
        \\
        \\pub const operation = publr.operation.define(In, Out, .{
        \\    .name = "answer",
        \\    .run = run,
        \\});
        \\
        \\/// Counts the answers.
        \\pub const counts = publr.operation.define(CountsIn, CountsOut, .{
        \\    .name = "counts",
        \\    .validate = check,
        \\    .authorize = own,
        \\});
        \\
        \\/// A page of the site.
        \\fn check(in: CountsIn, problems: anytype) void {}
        \\
        \\/// The person who asked.
        \\fn own(ctx: anytype, in: CountsIn) bool {}
        \\
    ;
    var entries: std.ArrayList(Entry) = .empty;

    try read(arena, "operations.answer", text, &entries);

    const expected = [_][2][]const u8{
        .{ "operation:answer", "Records a visitor's answer." },
        .{ "operation:counts", "Counts the answers." },
        .{ "operation:counts:validate", "A page of the site." },
        .{ "operation:counts:authorize", "The person who asked." },
    };

    for (expected) |pair| {
        for (entries.items) |entry| {
            if (std.mem.eql(u8, entry.key, pair[0])) {
                try std.testing.expectEqualStrings(pair[1], entry.text);
                break;
            }
        } else return error.TestUnexpectedResult;
    }
}

test "a hook's reason is its run function's words, by its place in .hooks, lists joined too" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\const publr = @import("publr");
        \\
        \\/// Emits an event for every greeting.
        \\fn announce(ctx: *publr.Ctx, in: *In, out: *const Out) publr.Error!void {}
        \\
        \\fn quiet(ctx: *publr.Ctx, in: *In) publr.Error!void {}
        \\
        \\/// Thanks whoever greeted.
        \\fn thank(ctx: *publr.QueueCtx, payload: Payload) publr.Error!void {}
        \\
        \\const hooks = .{
        \\    publr.after(Record, announce),
        \\    publr.before(Record, quiet),
        \\};
        \\
        \\pub const plugin = publr.plugin.define(manifest, .{
        \\    .hooks = hooks ++ .{publr.on(Recorded, thank)},
        \\});
        \\
    ;
    var entries: std.ArrayList(Entry) = .empty;

    try read(arena, "main", text, &entries);

    var found: [3]?[]const u8 = @splat(null);

    for (entries.items) |entry| {
        if (std.mem.startsWith(u8, entry.key, "hook:")) {
            found[try std.fmt.parseInt(u32, entry.key[5..], 10)] = entry.text;
        }
    }

    try std.testing.expectEqualStrings("Emits an event for every greeting.", found[0].?);
    try std.testing.expect(found[1] == null);
    try std.testing.expectEqualStrings("Thanks whoever greeted.", found[2].?);
}

test "a file without words, one that does not parse, and the generated source" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var entries: std.ArrayList(Entry) = .empty;

    try read(arena, "main", "const answer = 1;\n", &entries);
    try read(arena, "main", "pub const = ;\n", &entries);
    try std.testing.expectEqual(0, entries.items.len);
    const key = try file_key(arena, "operations/answer.zig");

    try std.testing.expectEqualStrings("operations.answer", key);

    const written = try generated(arena, &.{.{
        .key = "main",
        .text = "Say \"hi\"\nthere",
    }});

    try std.testing.expect(std.mem.indexOf(u8, written, "pub const @\"main\" = " ++
        ".{ \"Say \\\"hi\\\"\\nthere\", \"Say \\\"hi\\\"\", \"there\" };") != null);
    try std.testing.expectEqualStrings("Name", split("  Name \n\n Text\n").first);
    try std.testing.expectEqualStrings("Text", split("  Name \n\n Text\n").rest);
    try std.testing.expectEqualStrings("", split("Name").rest);
    try std.testing.expect(std.mem.indexOf(u8, written, "pub fn get(") != null);
}

test "a hook narrowed to a type and a modifier of a whole batch take their functions' words" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\const publr = @import("publr");
        \\
        \\/// Shows a product's stock beside it.
        \\fn stock(ctx: *publr.Ctx, in: *In, out: *const Out) publr.Error!void {}
        \\
        \\/// Prices every charge at once.
        \\fn price_all(ctx: *publr.Ctx, charges: []Charge) publr.Error!void {}
        \\
        \\/// Checks a product before it is kept.
        \\fn check(ctx: *publr.Ctx, in: *In) publr.Error!void {}
        \\
        \\const checked = publr.before(Create, check);
        \\
        \\pub const plugin = publr.plugin.define(manifest, .{
        \\    .hooks = .{
        \\        publr.hook.about("shop.product", publr.after(List, stock)),
        \\        publr.modify_all("orders.charge", price_all),
        \\        publr.hook.about("shop.product", checked),
        \\    },
        \\});
        \\
    ;
    var entries: std.ArrayList(Entry) = .empty;

    try read(arena, "main", text, &entries);

    var found: [3]?[]const u8 = @splat(null);

    for (entries.items) |entry| {
        if (std.mem.startsWith(u8, entry.key, "hook:")) {
            found[try std.fmt.parseInt(u32, entry.key[5..], 10)] = entry.text;
        }
    }

    try std.testing.expectEqualStrings("Shows a product's stock beside it.", found[0].?);
    try std.testing.expectEqualStrings("Prices every charge at once.", found[1].?);
    try std.testing.expectEqualStrings("Checks a product before it is kept.", found[2].?);
}

test "a hook listed in main whose function is in another file takes that function's words" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var entries: std.ArrayList(Entry) = .empty;
    const main =
        \\const Shout = @import("hooks/shout.zig");
        \\pub const plugin = publr.plugin.define(manifest, .{
        \\    .hooks = .{ publr.before(Note, Shout.run) },
        \\});
        \\
    ;
    const shout =
        \\/// Keeps every note in capitals
        \\pub fn run() void {}
        \\
    ;

    try read(arena, "main", main, &entries);
    try read(arena, try file_key(arena, "hooks/shout.zig"), shout, &entries);

    const written = try generated(arena, entries.items);

    try std.testing.expect(std.mem.indexOf(u8, written, "pub const @\"hook:0\" = " ++
        ".{ \"Keeps every note in capitals\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "hooks.shout.run") != null);
}

test "hooks listed from two other files' constants take their run functions' words, in order" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const files = [_]File{
        .{
            .path = "main.zig",
            .text =
            \\const place = @import("place.zig");
            \\const money = @import("parts/money.zig");
            \\pub const plugin = publr.plugin.define(manifest, .{
            \\    .hooks = place.hooks ++ money.hooks ++ .{publr.on(Paid, thank)},
            \\});
            \\/// Thanks the buyer
            \\fn thank() void {}
            \\
            ,
        },
        .{
            .path = "place.zig",
            .text =
            \\pub const hooks = .{ publr.before(Trash, guard), publr.after(Place, note) };
            \\/// Keeps placed orders out of the trash
            \\fn guard() void {}
            \\/// Notes each order placed
            \\fn note() void {}
            \\
            ,
        },
        .{
            .path = "parts/money.zig",
            .text =
            \\const Column = @import("column.zig");
            \\pub const hooks = &.{publr.after(List, Column.run)};
            \\
            ,
        },
        .{
            .path = "parts/column.zig",
            .text =
            \\/// Adds the money column
            \\pub fn run() void {}
            \\
            ,
        },
    };
    const read_source = try source_of(arena, &files);
    const written = read_source.source;
    const expected = [_][]const u8{
        "pub const @\"hook:0\" = .{ \"Keeps placed orders out of the trash\"",
        "pub const @\"hook:1\" = .{ \"Notes each order placed\"",
        "pub const @\"hook:2\" = .{ \"Adds the money column\"",
        "pub const @\"hook:3\" = .{ \"Thanks the buyer\"",
    };

    for (expected) |line| {
        try std.testing.expect(std.mem.indexOf(u8, written, line) != null);
    }
}

test {
    _ = @import("doc_words.zig");
}
