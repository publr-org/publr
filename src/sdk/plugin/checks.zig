//! `publr plugin check`: what the rules forbid and the compiler cannot see, read from a
//! plugin's source by name and type together. Money, times and references kept as plain
//! numbers or text, JSON kept in text, an untrusted write taking facts the server owns, an
//! import reaching outside the plugin's folder, a `ctx.fail` name its `Fails:` does not list
//! and a `Fails:` line no `ctx.fail` uses. A `Why:` line in the field's own `///` passes
//! a name check and shows to whoever reviews the plugin. A warning (a content type nothing
//! lists: bookkeeping kept as content) is shown and never stops anything. One implementation
//! for `plugin build`, Publr's `zig build`, and the install gate.
const std = @import("std");
const Ast = std.zig.Ast;

pub const Problem = struct {
    line: u32,
    message: []const u8,
    /// Shown on the plugin's page and in `plugin check`; never stops a build or an install.
    warning: bool = false,
};

pub const problems_max: u32 = 256;

const money_names = [_][]const u8{ "price", "total", "amount", "subtotal", "cost", "fee" };
const fact_names = [_][]const u8{ "price", "total", "discount", "rules", "amount", "subtotal" };
const json_names = [_][]const u8{ "data", "payload", "json", "blob" };
const integer_types = [_][]const u8{
    "i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64", "isize", "usize",
};
const money_suffixes = [_][]const u8{ "_cents", "_amount", "_price" };
const money_message = "`{s}` keeps money as a number: make it a money field " ++
    "(`.kind = \"money\"`), or say `Why:`";
const time_message = "`{s}` keeps a time as a number: make it `publr.Time`, or say `Why:`";
const reference_message = "`{s}` keeps a reference as text: make it a `Ref`, or say `Why:`";
const json_message = "`{s}` keeps JSON in text: make it a struct field, or say `Why:`";
const fact_message = "`{s}`: an untrusted write takes facts the server owns; send a " ++
    "reference and look it up, or say `Why:`";
const bookkeeping_message = "`{s}` is content nothing lists (no menu entry, not " ++
    "public): bookkeeping is an internal record (`.internal = true`), or say `Why:`";
const import_message = "`{s}` reaches outside the plugin's folder: name the gap instead of " ++
    "sharing code";
const unnamed_group_message = "this `.register_fields` group has no `.name`: its values are " ++
    "kept as `<plugin>{s}{s}`, by its place in the list; give it a `.name`, the plugin's " ++
    "name or one starting with it and `_`";

/// Every problem in one file, appended to `out`.
pub fn check(
    arena: std.mem.Allocator,
    path: []const u8,
    text: [:0]const u8,
    out: *std.ArrayList(Problem),
) !void {
    std.debug.assert(path.len > 0);
    std.debug.assert(text.len < std.math.maxInt(u32));

    var tree = try Ast.parse(arena, text, .{});

    // The rest reads the tree: a file that does not parse says so, and nothing else.
    if (tree.errors.len > 0) {
        const first = tree.errors[0];
        var message: std.Io.Writer.Allocating = .init(arena);

        try message.writer.writeAll("does not parse: ");
        try tree.renderError(first, &message.writer);
        try out.append(arena, .{
            .line = line_of(&tree, first.token),
            .message = message.written(),
        });

        return;
    }

    // A reference nothing lists back: a warning, from its own file.
    try @import("back_references.zig").check(arena, text, out);

    const untrusted_inputs = try untrusted_write_inputs(arena, &tree);

    for (0..tree.nodes.len) |index| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(index));

        if (tree.fullContainerField(node)) |field| {
            try check_field(arena, &tree, node, field, untrusted_inputs, out);
        }

        const tag = tree.nodeTag(node);

        if (tag == .builtin_call_two or tag == .builtin_call_two_comma) {
            try check_import(arena, &tree, node, path, out);
        }
    }

    try check_bookkeeping(arena, &tree, out);
    try check_unnamed_groups(arena, &tree, out);
}

/// A field of a struct a file defines as a record (`publr.record.define(Post, ...)`), for
/// the hints `plugin check` gives: the binary matches the names against every operation's.
pub const RecordField = struct {
    line: u32,
    name: []const u8,
};

pub const record_fields_max: u32 = 1024;

/// The fields of each struct the file hands to `record.define` as its first argument and
/// defines itself. A file that does not parse has none.
pub fn record_fields(
    arena: std.mem.Allocator,
    text: [:0]const u8,
    out: *std.ArrayList(RecordField),
) !void {
    var tree = try Ast.parse(arena, text, .{});

    if (tree.errors.len > 0) {
        return;
    }

    for (0..tree.nodes.len) |index| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
        const declaration = tree.fullVarDecl(node) orelse continue;
        const init = declaration.ast.init_node.unwrap() orelse continue;
        var buffer: [1]Ast.Node.Index = undefined;
        const call = tree.fullCall(&buffer, init) orelse continue;

        if (!std.mem.endsWith(u8, node_text(&tree, call.ast.fn_expr), "record.define") or
            call.ast.params.len != 2)
        {
            continue;
        }

        const named = node_text(&tree, call.ast.params[0]);
        const struct_node = struct_named(&tree, named) orelse continue;
        var members: [2]Ast.Node.Index = undefined;
        const container = tree.fullContainerDecl(&members, struct_node) orelse continue;

        for (container.ast.members) |member| {
            const field = tree.fullContainerField(member) orelse continue;

            if (out.items.len == record_fields_max) return;

            try out.append(arena, .{
                .line = line_of(&tree, field.ast.main_token),
                .name = try arena.dupe(u8, tree.tokenSlice(field.ast.main_token)),
            });
        }
    }
}

/// The struct the file declares under `name` (`const Post = struct { ... }`).
fn struct_named(tree: *const Ast, name: []const u8) ?Ast.Node.Index {
    std.debug.assert(tree.errors.len == 0);

    for (0..tree.nodes.len) |index| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
        const declaration = tree.fullVarDecl(node) orelse continue;
        const init = declaration.ast.init_node.unwrap() orelse continue;

        if (!std.mem.eql(u8, tree.tokenSlice(declaration.ast.mut_token + 1), name)) {
            continue;
        }

        var members: [2]Ast.Node.Index = undefined;

        if (tree.fullContainerDecl(&members, init) != null) {
            return init;
        }
    }

    return null;
}

/// Each content type left out of the menu that is neither public nor a settings record: what
/// only operations write is bookkeeping, an internal record. A `Why:` on its declaration
/// passes it.
fn check_bookkeeping(
    arena: std.mem.Allocator,
    tree: *const Ast,
    out: *std.ArrayList(Problem),
) !void {
    std.debug.assert(tree.errors.len == 0);

    for (0..tree.nodes.len) |index| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
        const declaration = tree.fullVarDecl(node) orelse continue;
        const init = declaration.ast.init_node.unwrap() orelse continue;
        var buffer: [1]Ast.Node.Index = undefined;
        const call = tree.fullCall(&buffer, init) orelse continue;

        if (!std.mem.endsWith(u8, node_text(tree, call.ast.fn_expr), "record.define") or
            call.ast.params.len != 2)
        {
            continue;
        }

        const options = node_text(tree, call.ast.params[1]);
        const unlisted = std.mem.indexOf(u8, options, ".menu = .none") != null;
        const kept_apart = std.mem.indexOf(u8, options, ".internal = true") != null or
            std.mem.indexOf(u8, options, ".kind = .settings") != null or
            std.mem.indexOf(u8, options, ".public = true") != null;

        if (!unlisted or kept_apart or has_reason(tree, node)) {
            continue;
        }

        if (out.items.len == problems_max) {
            return;
        }

        const name = tree.tokenSlice(declaration.ast.mut_token + 1);

        try out.append(arena, .{
            .line = line_of(tree, declaration.ast.mut_token),
            .message = try std.fmt.allocPrint(arena, bookkeeping_message, .{name}),
            .warning = true,
        });
    }
}

/// Each `.register_fields` group written without a `.name`: its values are kept under a name
/// made from its place in the list (`<plugin>`, `<plugin>_1`, …), which moves when the list
/// is reordered and differs between types. A warning: the names stay as they were kept.
fn check_unnamed_groups(
    arena: std.mem.Allocator,
    tree: *const Ast,
    out: *std.ArrayList(Problem),
) !void {
    std.debug.assert(tree.errors.len == 0);

    for (0..tree.nodes.len) |index| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
        var init_buffer: [2]Ast.Node.Index = undefined;
        const init = tree.fullStructInit(&init_buffer, node) orelse continue;

        for (init.ast.fields) |field| {
            if (!std.mem.eql(u8, field_name_of(tree, field), "register_fields")) {
                continue;
            }

            var value = field;

            if (tree.nodeTag(value) == .address_of) {
                value = tree.nodeData(value).node;
            }

            var list_buffer: [2]Ast.Node.Index = undefined;
            const list = tree.fullArrayInit(&list_buffer, value) orelse continue;

            for (list.ast.elements, 0..) |element, position| {
                var group_buffer: [2]Ast.Node.Index = undefined;
                const group = tree.fullStructInit(&group_buffer, element) orelse continue;

                if (has_name_field(tree, group.ast.fields) or out.items.len == problems_max) {
                    continue;
                }

                try out.append(arena, .{
                    .line = line_of(tree, tree.firstToken(element)),
                    .message = try std.fmt.allocPrint(arena, unnamed_group_message, .{
                        if (position == 0) "" else "_",
                        if (position == 0) "" else try std.fmt.allocPrint(arena, "{d}", .{
                            position,
                        }),
                    }),
                    .warning = true,
                });
            }
        }
    }
}

/// `.name = …` among a struct literal's fields.
fn has_name_field(tree: *const Ast, fields: []const Ast.Node.Index) bool {
    std.debug.assert(fields.len < 1 << 16);

    for (fields) |field| {
        if (std.mem.eql(u8, field_name_of(tree, field), "name")) {
            return true;
        }
    }

    return false;
}

/// The name a struct literal's field value is given under: `.name = value`.
fn field_name_of(tree: *const Ast, value: Ast.Node.Index) []const u8 {
    std.debug.assert(@backingInt(value) < tree.nodes.len);

    const first = tree.firstToken(value);

    if (first < 2 or tree.tokenTag(first - 1) != .equal) {
        return "";
    }

    return tree.tokenSlice(first - 2);
}
fn check_field(
    arena: std.mem.Allocator,
    tree: *const Ast,
    node: Ast.Node.Index,
    field: Ast.full.ContainerField,
    untrusted_inputs: []const []const u8,
    out: *std.ArrayList(Problem),
) !void {
    std.debug.assert(tree.errors.len == 0);
    std.debug.assert(@backingInt(node) < tree.nodes.len);

    const name = tree.tokenSlice(field.ast.main_token);
    const type_node = field.ast.type_expr.unwrap() orelse return;
    const type_text = node_text(tree, type_node);

    if (has_reason(tree, node)) {
        return;
    }

    const line = line_of(tree, field.ast.main_token);
    const integer = listed(&integer_types, std.mem.trimStart(u8, type_text, "?"));
    const text_field = std.mem.eql(u8, std.mem.trimStart(u8, type_text, "?"), "[]const u8");

    const money = listed(&money_names, name) or ends_with_any(name, &money_suffixes);
    const time = std.mem.eql(u8, name, "at") or std.mem.endsWith(u8, name, "_at") or
        std.mem.startsWith(u8, name, "expires") or std.mem.eql(u8, name, "deadline");
    const json = std.mem.endsWith(u8, name, "_json") or listed(&json_names, name);

    if (integer and money) {
        try add(arena, out, line, money_message, name);
    }

    if (integer and time) {
        try add(arena, out, line, time_message, name);
    }

    if (text_field and std.mem.endsWith(u8, name, "_id")) {
        try add(arena, out, line, reference_message, name);
    }

    if (text_field and json) {
        try add(arena, out, line, json_message, name);
    }

    if (listed(&fact_names, name) or std.mem.indexOf(u8, type_text, "Money") != null) {
        const container = enclosing_container_name(tree, node) orelse return;

        if (listed(untrusted_inputs, container)) {
            try add(arena, out, line, fact_message, name);
        }
    }
}

fn check_import(
    arena: std.mem.Allocator,
    tree: *const Ast,
    node: Ast.Node.Index,
    path: []const u8,
    out: *std.ArrayList(Problem),
) !void {
    std.debug.assert(path.len > 0);
    std.debug.assert(@backingInt(node) < tree.nodes.len);

    const builtin = tree.tokenSlice(tree.nodeMainToken(node));

    if (!std.mem.eql(u8, builtin, "@import")) {
        return;
    }

    const text = node_text(tree, node);
    const open = std.mem.indexOfScalar(u8, text, '"') orelse return;
    const close = std.mem.lastIndexOfScalar(u8, text, '"') orelse return;

    if (close <= open + 1) {
        return;
    }

    const target = text[open + 1 .. close];

    if (!std.mem.endsWith(u8, target, ".zig")) {
        return;
    }

    const depth = std.mem.count(u8, path, "/");
    const ups = std.mem.count(u8, target, "../");

    if (ups > depth) {
        try add(arena, out, line_of(tree, tree.nodeMainToken(node)), import_message, target);
    }
}

/// The names of the structs given as `In` to an operation that writes and takes untrusted
/// callers: `publr.operation.define(SignIn, ..., .{ .kind = .write, .untrusted_callers = true })`.
fn untrusted_write_inputs(arena: std.mem.Allocator, tree: *const Ast) ![]const []const u8 {
    std.debug.assert(tree.errors.len == 0);

    var names: std.ArrayList([]const u8) = .empty;

    for (0..tree.nodes.len) |index| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
        var buffer: [1]Ast.Node.Index = undefined;
        const call = tree.fullCall(&buffer, node) orelse continue;
        const function = node_text(tree, call.ast.fn_expr);

        if (!std.mem.endsWith(u8, function, "operation.define") or call.ast.params.len < 3) {
            continue;
        }

        const options = node_text(tree, call.ast.params[call.ast.params.len - 1]);
        const untrusted = std.mem.indexOf(u8, options, ".untrusted_callers = true") != null;
        const writes = std.mem.indexOf(u8, options, ".kind = .write") != null;

        if (untrusted and writes) {
            const input = node_text(tree, call.ast.params[0]);
            const last_dot = std.mem.lastIndexOfScalar(u8, input, '.');

            try names.append(arena, if (last_dot) |at| input[at + 1 ..] else input);
        }
    }

    return names.items;
}

/// The name of the struct a field sits in, when it is declared as `const Name = struct`.
fn enclosing_container_name(tree: *const Ast, field: Ast.Node.Index) ?[]const u8 {
    std.debug.assert(@backingInt(field) < tree.nodes.len);

    const field_start = tree.tokenStart(tree.firstToken(field));
    var best: ?[]const u8 = null;
    var best_start: u32 = 0;

    for (0..tree.nodes.len) |index| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
        const declaration = tree.fullVarDecl(node) orelse continue;
        const init = declaration.ast.init_node.unwrap() orelse continue;
        var buffer: [2]Ast.Node.Index = undefined;

        _ = tree.fullContainerDecl(&buffer, init) orelse continue;

        const start = tree.tokenStart(tree.firstToken(init));
        const end_token = tree.lastToken(init);
        const end = tree.tokenStart(end_token);

        if (start <= field_start and field_start <= end and start >= best_start) {
            best = tree.tokenSlice(declaration.ast.mut_token + 1);
            best_start = start;
        }
    }

    return best;
}

/// Whether the field's `///` carries a `Why:` line.
fn has_reason(tree: *const Ast, node: Ast.Node.Index) bool {
    std.debug.assert(@backingInt(node) < tree.nodes.len);

    var token = tree.firstToken(node);

    while (token > 0 and tree.tokenTag(token - 1) == .doc_comment) {
        token -= 1;

        const line = std.mem.trim(u8, tree.tokenSlice(token)[3..], " ");

        if (std.mem.startsWith(u8, line, "Why:")) {
            return true;
        }
    }

    return false;
}

/// The refusals of a whole plugin, gathered file by file (`read`), then held against each
/// other (`problems`): a `ctx.fail(.Name, …)` is listed in its own file's `Fails:`, or in some
/// `Fails:` of the plugin when its file has none (a helper failing for its caller); a
/// `Fails:` line is used by some `ctx.fail` of the plugin, or named by an
/// `sdk.operation.Failure` value a built-in plugin hands core's own `ctx.fail`.
pub const Failures = struct {
    listed: std.ArrayList(Mention) = .empty,
    used: std.ArrayList(Mention) = .empty,
    /// Names of `sdk.operation.Failure` values: used, not checked against a list.
    defined: std.ArrayList(Mention) = .empty,
    /// What a middleware's `pub const failures` lists: a `Failure` value by its name
    /// (`ident`) or a literal by its own (`name`). Its `ctx.fail` names need no `Fails:` line.
    declared: std.ArrayList(Mention) = .empty,
    /// A file did not parse (`check` reports it): no `Fails:` line is called unused.
    unparsed: bool = false,

    pub const Mention = struct {
        path: []const u8,
        line: u32,
        name: []const u8,
        /// The constant a `Failure` value is kept in, or a declared list names; empty if none.
        ident: []const u8 = "",
    };

    pub const Placed = struct {
        path: []const u8,
        problem: Problem,
    };

    pub fn read(
        failures: *Failures,
        arena: std.mem.Allocator,
        path: []const u8,
        text: [:0]const u8,
    ) !void {
        std.debug.assert(path.len > 0);
        std.debug.assert(text.len < std.math.maxInt(u32));

        try failures.read_listed(arena, path, text);
        try failures.read_used(arena, path, text);
    }

    /// Each `- Name (status): …` line under a `Fails:` in a doc comment.
    fn read_listed(
        failures: *Failures,
        arena: std.mem.Allocator,
        path: []const u8,
        text: []const u8,
    ) !void {
        std.debug.assert(path.len > 0);

        var lines = std.mem.splitScalar(u8, text, '\n');
        var number: u32 = 0;
        var in_fails = false;

        while (lines.next()) |raw| {
            number += 1;

            const trimmed = std.mem.trim(u8, raw, " \t\r");
            const outer = std.mem.startsWith(u8, trimmed, "///") and
                !std.mem.startsWith(u8, trimmed, "////");
            const doc = std.mem.startsWith(u8, trimmed, "//!") or outer;

            if (!doc) {
                in_fails = false;
                continue;
            }

            const line = std.mem.trim(u8, trimmed[3..], " \t");

            if (std.mem.eql(u8, line, "Fails:")) {
                in_fails = true;
                continue;
            }

            if (std.mem.eql(u8, line, "Example:")) {
                in_fails = false;
                continue;
            }

            if (!in_fails or line.len == 0) {
                continue;
            }

            const body = std.mem.trim(u8, std.mem.trimStart(u8, line, "-"), " ");
            const end = std.mem.indexOfAny(u8, body, "(:") orelse continue;
            const name = std.mem.trim(u8, body[0..end], " ");

            if (name.len == 0) {
                continue;
            }

            try failures.listed.append(arena, .{
                .path = path,
                .line = number,
                .name = name,
            });
        }
    }

    /// Each `.fail(.Name` call, and each `Failure = .{ .name = "Name"` value.
    fn read_used(
        failures: *Failures,
        arena: std.mem.Allocator,
        path: []const u8,
        text: [:0]const u8,
    ) !void {
        std.debug.assert(path.len > 0);

        var tree = try Ast.parse(arena, text, .{});

        // Its `ctx.fail` calls are unknown: the plugin's `Fails:` lines go unchecked.
        if (tree.errors.len > 0) {
            failures.unparsed = true;
            return;
        }

        const tags = tree.tokens.items(.tag);

        for (0..tags.len -| 4) |index| {
            const token: Ast.TokenIndex = @intCast(index);
            const call = tags[index] == .period and tags[index + 1] == .identifier and
                tags[index + 2] == .l_paren and tags[index + 3] == .period and
                tags[index + 4] == .identifier and
                std.mem.eql(u8, tree.tokenSlice(token + 1), "fail");

            if (call) {
                try failures.used.append(arena, .{
                    .path = path,
                    .line = line_of(&tree, token + 1),
                    .name = tree.tokenSlice(token + 4),
                });
            }

            const value = tags[index] == .identifier and
                std.mem.eql(u8, tree.tokenSlice(token), "Failure") and
                index + 7 < tags.len and tags[index + 1] == .equal and
                tags[index + 2] == .period and tags[index + 3] == .l_brace and
                tags[index + 4] == .period and tags[index + 5] == .identifier and
                std.mem.eql(u8, tree.tokenSlice(token + 5), "name") and
                tags[index + 6] == .equal and tags[index + 7] == .string_literal;

            if (value) {
                const quoted = tree.tokenSlice(token + 7);

                const kept = index >= 2 and tags[index - 1] == .colon and
                    tags[index - 2] == .identifier;

                try failures.defined.append(arena, .{
                    .path = path,
                    .line = line_of(&tree, token + 7),
                    .name = quoted[1 .. quoted.len - 1],
                    .ident = if (kept) tree.tokenSlice(token - 2) else "",
                });
            }

            const listing = index > 0 and tags[index - 1] == .keyword_const and
                tags[index] == .identifier and
                (tags[index + 1] == .equal or tags[index + 1] == .colon) and
                std.mem.eql(u8, tree.tokenSlice(token), "failures");

            if (listing) {
                try failures.read_declared(arena, path, &tree, token + 2);
            }
        }
    }

    pub fn problems(failures: *const Failures, arena: std.mem.Allocator) ![]const Placed {
        std.debug.assert(failures.listed.items.len < 1 << 20);

        var out: std.ArrayList(Placed) = .empty;

        for (failures.used.items) |use| {
            const own_list = failures.lists_in(use.path);
            const found = failures.is_declared(use.name, use.path) or if (own_list)
                failures.is_listed(use.name, use.path)
            else
                failures.is_listed(use.name, null);

            if (!found and out.items.len < problems_max) {
                const where = if (own_list) "this file's" else "any";

                try out.append(arena, .{
                    .path = use.path,
                    .problem = .{
                        .line = use.line,
                        .message = try std.fmt.allocPrint(arena, "`ctx.fail(.{s}, …)`: " ++
                            "{s} `Fails:` does not list `{s}`", .{ use.name, where, use.name }),
                    },
                });
            }
        }

        if (failures.unparsed) {
            return out.items;
        }

        for (failures.listed.items) |listed_one| {
            if (!failures.is_used(listed_one.name) and out.items.len < problems_max) {
                try out.append(arena, .{
                    .path = listed_one.path,
                    .problem = .{
                        .line = listed_one.line,
                        .message = try std.fmt.allocPrint(arena, "`Fails:` lists `{s}`, " ++
                            "but no `ctx.fail(.{s}, …)` uses it", .{
                            listed_one.name,
                            listed_one.name,
                        }),
                    },
                });
            }
        }

        return out.items;
    }

    /// Each `Failure` a middleware's `failures = [_]Failure{ ... };` names, from `start` to
    /// its `;`: a constant by its name, a literal by its `.name`.
    fn read_declared(
        failures: *Failures,
        arena: std.mem.Allocator,
        path: []const u8,
        tree: *const Ast,
        start: Ast.TokenIndex,
    ) !void {
        std.debug.assert(path.len > 0);

        const tags = tree.tokens.items(.tag);
        var index: u32 = start;

        std.debug.assert(start <= tags.len);

        while (index + 2 < tags.len and tags[index] != .semicolon) : (index += 1) {
            const before = tags[index - 1];
            const constant = tags[index] == .identifier and before != .period and
                tags[index + 1] != .period and tags[index + 1] != .l_paren and
                !std.mem.eql(u8, tree.tokenSlice(index), "Failure");
            const literal = tags[index] == .identifier and before == .period and
                std.mem.eql(u8, tree.tokenSlice(index), "name") and
                tags[index + 1] == .equal and tags[index + 2] == .string_literal;

            if (constant or literal) {
                const quoted = tree.tokenSlice(index + 2);

                try failures.declared.append(arena, .{
                    .path = path,
                    .line = line_of(tree, index),
                    .name = if (literal) quoted[1 .. quoted.len - 1] else "",
                    .ident = if (constant) tree.tokenSlice(index) else "",
                });
            }
        }
    }

    /// Whether `name` is a refusal `path`'s middleware declares in its `failures`.
    fn is_declared(failures: *const Failures, name: []const u8, path: []const u8) bool {
        std.debug.assert(name.len > 0);
        std.debug.assert(path.len > 0);

        for (failures.declared.items) |declared| {
            if (!std.mem.eql(u8, declared.path, path)) {
                continue;
            }

            if (std.mem.eql(u8, declared.name, name)) {
                return true;
            }

            for (failures.defined.items) |value| {
                const kept = declared.ident.len > 0 and std.mem.eql(u8, value.path, path) and
                    std.mem.eql(u8, value.ident, declared.ident);

                if (kept and std.mem.eql(u8, value.name, name)) {
                    return true;
                }
            }
        }

        return false;
    }

    fn lists_in(failures: *const Failures, path: []const u8) bool {
        std.debug.assert(path.len > 0);

        for (failures.listed.items) |listed_one| {
            if (std.mem.eql(u8, listed_one.path, path)) {
                return true;
            }
        }

        return false;
    }

    /// Whether `name` is listed in `path`'s `Fails:`, or in any when `path` is null.
    fn is_listed(failures: *const Failures, name: []const u8, path: ?[]const u8) bool {
        std.debug.assert(name.len > 0);

        for (failures.listed.items) |listed_one| {
            const here = if (path) |own| std.mem.eql(u8, listed_one.path, own) else true;

            if (here and std.mem.eql(u8, listed_one.name, name)) {
                return true;
            }
        }

        return false;
    }

    fn is_used(failures: *const Failures, name: []const u8) bool {
        std.debug.assert(name.len > 0);

        for (failures.used.items) |use| {
            if (std.mem.eql(u8, use.name, name)) {
                return true;
            }
        }

        for (failures.defined.items) |value| {
            if (std.mem.eql(u8, value.name, name)) {
                return true;
            }
        }

        return false;
    }
};

fn add(
    arena: std.mem.Allocator,
    out: *std.ArrayList(Problem),
    line: u32,
    comptime format: []const u8,
    name: []const u8,
) !void {
    std.debug.assert(line > 0);
    std.debug.assert(name.len > 0);

    if (out.items.len == problems_max) {
        return;
    }

    try out.append(arena, .{
        .line = line,
        .message = try std.fmt.allocPrint(arena, format, .{name}),
    });
}

fn node_text(tree: *const Ast, node: Ast.Node.Index) []const u8 {
    std.debug.assert(@backingInt(node) < tree.nodes.len);

    const start = tree.tokenStart(tree.firstToken(node));
    const last = tree.lastToken(node);
    const end = tree.tokenStart(last) + tree.tokenSlice(last).len;

    return tree.source[start..end];
}

fn line_of(tree: *const Ast, token: Ast.TokenIndex) u32 {
    std.debug.assert(token < tree.tokens.len);

    const offset = tree.tokenStart(token);

    return @intCast(std.mem.count(u8, tree.source[0..offset], "\n") + 1);
}

fn listed(names: []const []const u8, name: []const u8) bool {
    std.debug.assert(names.len < 1024);

    for (names) |candidate| {
        if (std.mem.eql(u8, candidate, name)) {
            return true;
        }
    }

    return false;
}

fn ends_with_any(name: []const u8, suffixes: []const []const u8) bool {
    std.debug.assert(suffixes.len > 0);

    for (suffixes) |suffix| {
        if (std.mem.endsWith(u8, name, suffix)) {
            return true;
        }
    }

    return false;
}

test "plain money, times, references and JSON are caught; a reason passes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\const Order = struct {
        \\    total: u64,
        \\    created_at: i64,
        \\    product_id: []const u8,
        \\    extras_json: []const u8,
        \\    /// What the visitor chose to pay
        \\    ///
        \\    /// Why: pay what you want; the server checks the minimum
        \\    amount: u64,
        \\};
        \\
        \\const Buy = struct {
        \\    variant: Variants.Ref,
        \\    price: publr.Money,
        \\};
        \\
        \\pub const buy = publr.operation.define(Buy, Out, .{
        \\    .name = "buy",
        \\    .kind = .write,
        \\    .untrusted_callers = true,
        \\});
        \\
        \\const shared = @import("../../shared/util.zig");
        \\
    ;
    var problems: std.ArrayList(Problem) = .empty;

    try check(arena, "operations/order.zig", text, &problems);

    var lines: [8]u32 = undefined;

    for (problems.items, 0..) |problem, index| {
        lines[index] = problem.line;
    }

    try std.testing.expectEqual(6, problems.items.len);
    try std.testing.expectEqualSlices(u32, &.{ 2, 3, 4, 5, 14, 23 }, lines[0..problems.items.len]);
}

test "a ctx.fail name and its Fails: line agree both ways" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const operation =
        \\//! Reserve stock.
        \\//!
        \\//! Fails:
        \\//!
        \\//!     - NotEnoughStock (409): fewer left than asked
        \\//!     - OfferEnded (410): the offer is over
        \\//!     - Never: nothing raises this
        \\//!
        \\//! Example:
        \\//!
        \\//!     in:  {}
        \\//!     out: {}
        \\
        \\fn run(ctx: *publr.Ctx, in: In) publr.Error!Out {
        \\    if (in.count > 3) return ctx.fail(.NotEnoughStock, "Only {left} left", .{});
        \\    return ctx.fail(.Unlisted, "No.", .{});
        \\}
        \\
    ;
    const helper =
        \\pub const gone: sdk.operation.Failure = .{
        \\    .name = "Never",
        \\    .status = 410,
        \\    .message = "Gone",
        \\};
        \\
        \\pub fn end(ctx: *publr.Ctx) error{Failed} {
        \\    _ = ctx.fail(.Gone, "Gone.", .{});
        \\    return ctx.fail(.OfferEnded, "The offer is over.", .{});
        \\}
        \\
    ;
    var failures: Failures = .{};

    try failures.read(arena, "operations/reserve.zig", operation);
    try failures.read(arena, "helpers.zig", helper);

    const found = try failures.problems(arena);

    try std.testing.expectEqual(2, found.len);
    try std.testing.expectEqual(16, found[0].problem.line);
    try std.testing.expectEqualStrings("operations/reserve.zig", found[0].path);
    try std.testing.expectEqualStrings("helpers.zig", found[1].path);
    try std.testing.expectEqual(8, found[1].problem.line);

    var bare: Failures = .{};

    try bare.read(arena, "operations/reserve.zig", operation);

    const unused = try bare.problems(arena);

    try std.testing.expectEqual(3, unused.len);
    try std.testing.expectEqual(6, unused[1].problem.line);
    try std.testing.expectEqual(7, unused[2].problem.line);
}

test "a middleware's declared failures stand for its Fails: lines" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const middleware =
        \\const works_on_copies: Failure = .{
        \\    .name = "WorksOnCopies",
        \\    .status = 403,
        \\    .message = "Work on a copy",
        \\};
        \\
        \\pub const OnProduction = struct {
        \\    pub const failures = [_]Failure{ works_on_copies, .{
        \\        .name = "Closed",
        \\        .status = 409,
        \\        .message = "Closed",
        \\    } };
        \\
        \\    pub fn run(ctx: *publr.Ctx) publr.Error!void {
        \\        if (ctx.now() > 0) return ctx.fail(.WorksOnCopies, "Work on a copy", .{});
        \\        if (ctx.now() > 1) return ctx.fail(.Closed, "Closed", .{});
        \\        return ctx.fail(.Undeclared, "No.", .{});
        \\    }
        \\};
        \\
    ;
    var failures: Failures = .{};

    try failures.read(arena, "middleware.zig", middleware);

    const found = try failures.problems(arena);

    try std.testing.expectEqual(1, found.len);
    try std.testing.expectEqual(17, found[0].problem.line);
    try std.testing.expect(std.mem.indexOf(u8, found[0].problem.message, "Undeclared") != null);

    var elsewhere: Failures = .{};

    try elsewhere.read(arena, "middleware.zig", middleware);
    // Another file's `ctx.fail` is not the middleware's own refusal.
    try elsewhere.read(arena, "helper.zig", "fn close(ctx: anytype) void {\n" ++
        "    ctx.fail(.Closed, \"x\", .{});\n}\n");

    try std.testing.expectEqual(2, (try elsewhere.problems(arena)).len);
}

test "a file that does not parse says so, and its Fails: lines are not called unused" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const broken =
        \\//! Fails:
        \\//!     - NotEnoughStock (409): fewer left than asked
        \\
        \\fn run(ctx: *publr.Ctx) publr.Error!void {
        \\    return ctx.fail(.NotEnoughStock, "No.", .{})
        \\}
        \\
    ;
    var problems: std.ArrayList(Problem) = .empty;
    var failures: Failures = .{};

    try check(arena, "reserve.zig", broken, &problems);
    try failures.read(arena, "reserve.zig", broken);

    try std.testing.expectEqual(1, problems.items.len);
    try std.testing.expectEqual(5, problems.items[0].line);
    try std.testing.expect(std.mem.startsWith(u8, problems.items[0].message, "does not parse: "));
    try std.testing.expectEqual(0, (try failures.problems(arena)).len);
}

test "content nothing lists is a warning; internal, settings, public or a Why: pass" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        \\pub const Attempts = publr.record.define(Attempt, .{
        \\    .name = "checkout.attempt",
        \\    .menu = .none,
        \\});
        \\
        \\pub const Kept = publr.record.define(Attempt, .{
        \\    .name = "checkout.kept",
        \\    .internal = true,
        \\    .menu = .none,
        \\});
        \\
        \\pub const Settings = publr.record.define(Options, .{
        \\    .name = "checkout.settings",
        \\    .kind = .settings,
        \\    .menu = .none,
        \\});
        \\
        \\pub const Points = publr.record.define(Point, .{
        \\    .name = "checkout.point",
        \\    .public = true,
        \\    .menu = .none,
        \\});
        \\
        \\/// Why: edited on the plugin's own page.
        \\pub const Notes = publr.record.define(Note, .{
        \\    .name = "checkout.note",
        \\    .menu = .none,
        \\});
        \\
    ;
    var problems: std.ArrayList(Problem) = .empty;

    try check(arena, "main.zig", source, &problems);

    try std.testing.expectEqual(1, problems.items.len);
    try std.testing.expect(problems.items[0].warning);
    try std.testing.expectEqual(1, problems.items[0].line);
    try std.testing.expect(std.mem.startsWith(u8, problems.items[0].message, "`Attempts`"));
}

test "a .register_fields group without .name is a warning naming where it is kept" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        \\pub const plugin = publr.plugin.define(manifest, .{
        \\    .register_fields = &.{
        \\        .{
        \\            .fields = Seo,
        \\            .location = .{},
        \\        },
        \\        .{
        \\            .name = "seo_page",
        \\            .fields = Seo,
        \\            .location = .{},
        \\        },
        \\        .{
        \\            .fields = Seo,
        \\            .location = .{},
        \\        },
        \\    },
        \\});
        \\
    ;
    var problems: std.ArrayList(Problem) = .empty;

    try check(arena, "main.zig", source, &problems);

    try std.testing.expectEqual(2, problems.items.len);
    try std.testing.expect(problems.items[0].warning);
    try std.testing.expectEqual(3, problems.items[0].line);
    try std.testing.expect(std.mem.indexOf(u8, problems.items[0].message, "`<plugin>`") != null);
    try std.testing.expectEqual(12, problems.items[1].line);
    try std.testing.expect(std.mem.indexOf(u8, problems.items[1].message, "`<plugin>_2`") != null);
}
