//! A warning for a reference between two of a plugin's content types that the type pointed at
//! lists nothing back for: a message naming its chat, the chat with no virtual
//! `referenced_by` field of messages. The admin's page of the chat then shows no messages at
//! all, and the list people want is one field away. Only a warning: some references are
//! never listed back (an order's customer), and nothing is ever refused for one.
const std = @import("std");
const Ast = std.zig.Ast;
const checks = @import("checks.zig");

/// The record definitions one file reads at most.
pub const defines_max: u32 = 64;

/// One `const Handle = publr.record.define(Struct, .{ ... })` of the file.
const Define = struct {
    handle: []const u8,
    structure: []const u8,
    /// Its `.name`, `chat.chat`; empty when it is not a plain string.
    name: []const u8,
    /// The options' text: whether it is internal, and the virtual fields it lists.
    options: []const u8,
};

/// Adds a warning to `out` for each field of a content type holding another content type's
/// `Ref` in the same file when that type has no `referenced_by` field naming this one.
pub fn check(
    arena: std.mem.Allocator,
    text: [:0]const u8,
    out: *std.ArrayList(checks.Problem),
) !void {
    std.debug.assert(text.len < std.math.maxInt(u32));

    var tree = try Ast.parse(arena, text, .{});

    if (tree.errors.len > 0) {
        return;
    }

    const defines = try defines_of(arena, &tree);

    for (defines) |from| {
        if (internal(from)) {
            continue;
        }

        const struct_node = struct_named(&tree, from.structure) orelse continue;
        var members: [2]Ast.Node.Index = undefined;
        const container = tree.fullContainerDecl(&members, struct_node) orelse continue;

        for (container.ast.members) |member| {
            const field = tree.fullContainerField(member) orelse continue;
            const type_node = field.ast.type_expr.unwrap() orelse continue;
            const written = node_text(&tree, type_node);

            for (defines) |to| {
                if (internal(to) or to.name.len == 0 or from.name.len == 0) {
                    continue;
                }

                if (!refers(written, to.handle) or lists_back(to, from.name)) {
                    continue;
                }

                try out.append(arena, .{
                    .line = line_of(&tree, field.ast.main_token),
                    .message = try std.fmt.allocPrint(
                        arena,
                        "`{s}` points at {s}, which lists nothing back: to show them on its " ++
                            "page, give {s} a virtual field (`.kind = \"virtual\", .options = " ++
                            ".{{ .virtual = \"referenced_by\", .to = &.{{\"{s}\"}}, .via = " ++
                            "\"{s}\" }}`); see Records in docs/plugins.md",
                        .{
                            tree.tokenSlice(field.ast.main_token),
                            to.name,
                            to.name,
                            from.name,
                            tree.tokenSlice(field.ast.main_token),
                        },
                    ),
                    .warning = true,
                });
            }
        }
    }
}

fn defines_of(arena: std.mem.Allocator, tree: *const Ast) ![]const Define {
    std.debug.assert(tree.errors.len == 0);

    var found: std.ArrayList(Define) = .empty;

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

        if (found.items.len == defines_max) {
            break;
        }

        const options = node_text(tree, call.ast.params[1]);

        try found.append(arena, .{
            .handle = tree.tokenSlice(declaration.ast.mut_token + 1),
            .structure = node_text(tree, call.ast.params[0]),
            .name = name_in(options),
            .options = options,
        });
    }

    return found.items;
}

fn internal(define: Define) bool {
    std.debug.assert(define.handle.len > 0);

    return std.mem.indexOf(u8, define.options, ".internal = true") != null;
}

/// Whether a field's type holds `handle`'s `Ref`: `Chats.Ref`, `?Chats.Ref`, `[]const Chats.Ref`.
fn refers(written: []const u8, handle: []const u8) bool {
    std.debug.assert(handle.len > 0);

    var at: usize = 0;

    while (std.mem.indexOfPos(u8, written, at, handle)) |start| {
        const end = start + handle.len;
        const before_ok = start == 0 or !word_byte(written[start - 1]);

        if (before_ok and std.mem.startsWith(u8, written[end..], ".Ref")) {
            const after = end + ".Ref".len;

            if (after == written.len or !word_byte(written[after])) {
                return true;
            }
        }

        at = end;
    }

    return false;
}

/// Whether `to` has a `referenced_by` field naming `from_name` among the types it lists.
fn lists_back(to: Define, from_name: []const u8) bool {
    std.debug.assert(from_name.len > 0);

    if (std.mem.indexOf(u8, to.options, "\"referenced_by\"") == null) {
        return false;
    }

    var quoted: [160]u8 = undefined;
    const wanted = std.fmt.bufPrint(&quoted, "\"{s}\"", .{from_name}) catch return true;

    return std.mem.indexOf(u8, to.options, wanted) != null;
}

/// The `.name = "…"` of a define's options; empty when it is not a plain string.
fn name_in(options: []const u8) []const u8 {
    std.debug.assert(options.len < std.math.maxInt(u32));

    const key = ".name = \"";
    const start = (std.mem.indexOf(u8, options, key) orelse return "") + key.len;
    const end = std.mem.indexOfScalarPos(u8, options, start, '"') orelse return "";

    return options[start..end];
}

fn word_byte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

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

test "a reference its target lists nothing back for is pointed out, once listed it is not" {
    const arena_state = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(arena_state);
    defer arena.deinit();

    const bare =
        \\const Chat = struct { title: []const u8 };
        \\pub const Chats = publr.record.define(Chat, .{ .name = "chat.chat" });
        \\const Message = struct { text: []const u8, chat: ?Chats.Ref = null };
        \\pub const Messages = publr.record.define(Message, .{ .name = "chat.message" });
        \\const Member = struct { chat: Chats.Ref };
        \\pub const Members = publr.record.define(Member, .{ .name = "chat.member",
        \\    .internal = true });
    ;
    var found: std.ArrayList(checks.Problem) = .empty;

    try check(arena.allocator(), bare, &found);
    try std.testing.expectEqual(@as(usize, 1), found.items.len);
    try std.testing.expect(found.items[0].warning);
    try std.testing.expectEqual(@as(u32, 3), found.items[0].line);

    const listed =
        \\const Chat = struct { title: []const u8, messages: []const publr.record.AnyRef };
        \\pub const Chats = publr.record.define(Chat, .{ .name = "chat.chat", .fields = .{
        \\    .messages = .{ .kind = "virtual", .options = .{ .virtual = "referenced_by",
        \\    .to = &.{"chat.message"}, .via = "chat" } } } });
        \\const Message = struct { text: []const u8, chat: ?Chats.Ref = null };
        \\pub const Messages = publr.record.define(Message, .{ .name = "chat.message" });
    ;
    var none: std.ArrayList(checks.Problem) = .empty;

    try check(arena.allocator(), listed, &none);
    try std.testing.expectEqual(@as(usize, 0), none.items.len);
}
