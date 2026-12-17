//! The record editor: `editor.zig` over the record operations, with what only a record
//! has in its aside: its terms (one section per `terms` field of the type) and, under
//! `serve --dev`, the dependency dialog. The drawer's picker of records is here too.
const std = @import("std");
const class_merge = @import("class_merge");
const admin = @import("../../admin.zig");
const fields = @import("../fields.zig");
const registry = @import("../../../server/registry.zig");
const model = @import("../../../model.zig");
const statuses = @import("../../../operations/status.zig");
const types = @import("../../../operations/content_type.zig");
const record_operations = @import("../../../operations/record.zig");
const term_operations = @import("../../../operations/term.zig");
const editor = @import("../editor.zig");
const impact_dialog = @import("impact.zig");
const pick_owner = @import("pick_owner.zig");

const Request = admin.Request;
const Response = admin.Response;
const Context = admin.Context;
const Error = admin.Error;
const Session = admin.Session;
const views = admin.views;
const Def = model.content_type.Def;
const Value = std.json.Value;
const print = fields.print;

const back = "/admin/content";

const Editor = editor.Editor(.{
    .base = back,
    .section = "content",
    .operations = record_operations,
    .key = "type",
    .row = "record",
    .definitions = types,
    .definition_key = "type",
    .crumb = crumb_of,
    .aside = aside_of,
    .live = @import("live.zig").node_of,
    .versions = true,
});

pub const settings_page = Editor.settings_page;
pub const create_url = Editor.create_url;
pub const new_page = Editor.new_page;
pub const new_editor = Editor.new_editor;
pub const preview_node = Editor.preview_node;
pub const edit = Editor.edit;
pub const editor_fragment = Editor.editor;
pub const create = Editor.create;
pub const cells = Editor.cells;
pub const markers = Editor.markers;
pub const save = Editor.save;
pub const action = Editor.action;
pub const wants_fragment = Editor.wants_fragment;
pub const answer_record = Editor.answer_loaded;
pub const answer_gone = Editor.answer_gone;

fn crumb_of(arena: std.mem.Allocator, def: Def) Error![]const u8 {
    std.debug.assert(def.handle.len > 0);
    std.debug.assert(back.len > 0);

    return print(arena, "{s}?type={s}", .{ back, def.handle });
}

/// The record's aside: its app, its terms, then the dependency dialog when the server runs
/// `--dev`.
fn aside_of(
    session: *Session,
    def: Def,
    shape: editor.Shape,
    document: ?Value,
) Error!?admin.render.Node {
    std.debug.assert(def.handle.len > 0);
    std.debug.assert(session.signed_in());

    const row: ?fields.Record = if (shape.loaded) |full| full.row else null;
    const terms_node = try terms_of(session, def, document);
    const impact = try impact_dialog.node_of(session, def, row);
    const panels = if (row) |found| try panels_of(session, def, found.id, document) else null;

    if (panels == null and terms_node == null and impact == null) {
        return null;
    }

    return try admin.render.view(session.arena, views.RecordAside, .{
        .panels = panels,
        .terms = terms_node,
        .impact = impact,
    });
}

/// The boxes plugins add to this type's form, each in the plugin frame, told the record.
fn panels_of(
    session: *Session,
    def: Def,
    id: []const u8,
    document: ?Value,
) Error!?admin.render.Node {
    std.debug.assert(def.handle.len > 0);
    std.debug.assert(id.len > 0);

    const frame_panels = @import("../frame/panels.zig");
    const frame_pages = @import("../frame/pages.zig");
    var found: std.ArrayList(frame_panels.Panel) = .empty;

    // A field's help is drawn under the field, not beside the form.
    for (try frame_panels.for_type(session, def.handle)) |panel| {
        if (panel.field.len == 0 and frame_panels.shows(panel, document)) {
            try found.append(session.arena, panel);
        }
    }

    if (found.items.len == 0) {
        return null;
    }

    const Item = views.RecordPanels.PanelsItem;
    const items = try session.arena.alloc(Item, found.items.len);

    for (found.items, items) |panel, *item| {
        const operations = try frame_pages.operations_of(session, panel.plugin);

        item.* = .{
            .label = panel.label,
            .plugin = panel.plugin,
            .from = try frame_panels.from_of(session, panel.plugin),
            .src = try print(session.arena, "/admin/plugin/{s}/panels/{s}/frame?record={s}", .{
                panel.plugin,
                panel.operation,
                id,
            }),
            .operations = try std.mem.join(session.arena, ",", operations),
        };
    }

    return try admin.render.view(session.arena, views.RecordPanels, .{
        .csrf = session.csrf_token(),
        .panels = items,
    });
}

const TermField = views.RecordTerms.FieldsItem;
const TermNode = views.RecordTerms.NodesItem;
const tokens_bytes_max: u32 = 1 << 20;

/// One section per `terms` field: the taxonomy's terms in tree order, the selected ones
/// marked, and the tokens the script keeps the tree's selection in.
fn terms_of(session: *Session, def: Def, document: ?Value) Error!?admin.render.Node {
    std.debug.assert(def.fields.len <= model.field.fields_max);
    std.debug.assert(session.signed_in());

    var assigned: std.ArrayList(model.field.Def) = .empty;

    for (def.fields) |field| {
        if (model.taxonomy.is_implicit(field)) {
            assigned.append(session.arena, field) catch return error.OutOfMemory;
        }
    }

    if (assigned.items.len == 0) {
        return null;
    }

    const arena = session.arena;
    var items: std.ArrayList(TermField) = .empty;
    var selected_tokens: std.Io.Writer.Allocating = .init(arena);
    var tree_tokens: std.Io.Writer.Allocating = .init(arena);

    for (assigned.items) |field| {
        const tokens: Tokens = .{
            .selected = &selected_tokens,
            .tree = &tree_tokens,
        };
        const item = try term_field_of(session, field, document, tokens) orelse continue;

        items.append(arena, item) catch return error.OutOfMemory;
    }

    std.debug.assert(selected_tokens.written().len <= tokens_bytes_max);

    return try admin.render.view(arena, views.RecordTerms, .{
        .fields = items.items,
        .selected_tokens = std.mem.trimEnd(u8, selected_tokens.written(), " "),
        .tree_tokens = std.mem.trimEnd(u8, tree_tokens.written(), " "),
    });
}

const types_taxonomy = @import("../../../operations/taxonomy.zig");
const display = @import("../display.zig");

/// Where the script's tokens of every field are gathered.
const Tokens = struct {
    selected: *std.Io.Writer.Allocating,
    tree: *std.Io.Writer.Allocating,
};

/// One field's section: its taxonomy's terms in tree order, the selected ones marked;
/// null when the taxonomy cannot be read.
fn term_field_of(
    session: *Session,
    field: model.field.Def,
    document: ?Value,
    tokens: Tokens,
) Error!?TermField {
    std.debug.assert(field.options.taxonomy.len > 0);
    std.debug.assert(session.signed_in());

    const arena = session.arena;
    const got = registry.SDK.dispatch(&session.ctx, types_taxonomy.Get, .{
        .taxonomy = field.options.taxonomy,
    }) catch return null;
    const tree = registry.SDK.dispatch(&session.ctx, term_operations.Tree, .{
        .taxonomy = field.options.taxonomy,
        .limit = terms_shown,
    }) catch return null;
    const chosen = chosen_of(document, field.name);
    var nodes: std.ArrayList(TermNode) = .empty;
    var selected_text: std.Io.Writer.Allocating = .init(arena);

    for (tree.terms) |term| {
        nodes.append(arena, .{
            .id = term.id,
            .title = term.title,
            .depth = term.depth,
            .indent = indent_of(term.depth),
            .selected = holds(chosen, term.id),
            .has_below = false,
            .open = false,
            .hidden = false,
        }) catch return error.OutOfMemory;

        if (term.parent) |parent| {
            tokens.tree.writer.print("{s}>{s} ", .{ term.id, parent }) catch {
                return error.OutOfMemory;
            };
        }
    }

    // Every chosen term is kept, the ones past the first shown too: offered at the end.
    for (chosen) |item| {
        if (item != .string or item.string.len == 0) {
            continue;
        }

        const id = item.string;

        // A chosen id that is no longer a term is dropped, as it would be from the tree.
        if (!in_tree(tree.terms, id)) {
            const term = registry.SDK.dispatch(&session.ctx, term_operations.Get, .{
                .id = id,
                .purpose = .edit,
            }) catch continue;

            nodes.append(arena, .{
                .id = id,
                .title = term.term.title,
                .depth = 0,
                .indent = indent_of(0),
                .selected = true,
                .has_below = false,
                .open = false,
                .hidden = false,
            }) catch return error.OutOfMemory;
        }

        selected_text.writer.print("{s} ", .{id}) catch return error.OutOfMemory;
        tokens.selected.writer.print("{s}:{s} ", .{ field.name, id }) catch {
            return error.OutOfMemory;
        };
    }

    fold(nodes.items);

    return .{
        .name = field.name,
        .label = field.label,
        .help = field.help,
        .hierarchical = got.definition.hierarchical,
        .many = field.many,
        .nodes = nodes.items,
        .selected = std.mem.trimEnd(u8, selected_text.written(), " "),
    };
}

/// Where a tree of terms folds, the nodes in tree order: a term with terms below it starts
/// open only when a term below it is ticked, and every term under a closed one starts hidden.
/// A ticked term itself folds closed when nothing below it is ticked.
fn fold(nodes: []TermNode) void {
    std.debug.assert(nodes.len <= terms_shown + fields.items_max);

    for (nodes, 0..) |*node, index| {
        node.has_below = index + 1 < nodes.len and nodes[index + 1].depth > node.depth;
    }

    // Each ticked term opens the terms above it: walking back, every shallower term met is
    // the next parent up.
    for (nodes, 0..) |node, index| {
        if (!node.selected) {
            continue;
        }

        var depth = node.depth;
        var at = index;

        while (at > 0 and depth > 0) {
            at -= 1;

            if (nodes[at].depth < depth) {
                nodes[at].open = true;
                depth = nodes[at].depth;
            }
        }
    }

    // A closed term hides every deeper term after it, until one as shallow as it comes.
    var closed: ?f64 = null;

    for (nodes) |*node| {
        if (closed) |depth| {
            if (node.depth > depth) {
                node.hidden = true;
                continue;
            }

            closed = null;
        }

        if (node.has_below and !node.open) {
            closed = node.depth;
        }
    }

    std.debug.assert(nodes.len == 0 or !nodes[0].hidden);
}

/// The ids a document holds under a field: one, many, or none.
fn chosen_of(document: ?Value, name: []const u8) []const Value {
    std.debug.assert(name.len > 0);
    std.debug.assert(fields.items_max > 0);

    const object = document orelse return &.{};

    if (object != .object) {
        return &.{};
    }

    const value = object.object.getPtr(name) orelse return &.{};

    return switch (value.*) {
        .array => |items| items.items,
        .string => value[0..1],
        else => &.{},
    };
}

/// The terms a field's picker offers from its taxonomy's tree, the chosen ones aside.
const terms_shown: u32 = 200;

fn in_tree(terms: []const term_operations.Node, id: []const u8) bool {
    std.debug.assert(id.len > 0);
    std.debug.assert(terms.len <= terms_shown);

    for (terms) |term| {
        if (std.mem.eql(u8, term.id, id)) {
            return true;
        }
    }

    return false;
}

fn holds(items: []const Value, id: []const u8) bool {
    std.debug.assert(id.len > 0);
    std.debug.assert(items.len <= fields.items_max);

    for (items) |item| {
        if (item == .string and std.mem.eql(u8, item.string, id)) {
            return true;
        }
    }

    return false;
}

/// The left padding of a term at a depth: layout classes the stylesheet carries.
pub fn indent_of(depth: u32) []const u8 {
    std.debug.assert(model.tree.depth_max == 16);
    std.debug.assert(depth < model.tree.depth_max);

    return switch (@min(depth, 5)) {
        0 => "",
        1 => class_merge.listed("pl-4"),
        2 => class_merge.listed("pl-8"),
        3 => class_merge.listed("pl-12"),
        4 => class_merge.listed("pl-16"),
        else => class_merge.listed("pl-20"),
    };
}

/// The records the drawer's picker shows at a time.
const pick_page: u32 = 50;

/// The drawer's picker: the target type's records, searchable, each with a Link button.
pub fn pick(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const handle = admin.query_param(&session, "type") orelse {
        return admin.fail(&session, error.NotFound, back);
    };
    const field = admin.query_param(&session, "field") orelse "";
    const search = admin.query_param(&session, "q");
    const got = registry.SDK.dispatch(&session.ctx, types.Get, .{
        .type = handle,
    }) catch |err| {
        return admin.fail(&session, err, back);
    };

    session.domain = got.definition.owner;
    const live_only = admin.query_param(&session, "live") != null;
    const via = admin.query_param(&session, "via") orelse "";
    const parent = admin.query_param(&session, "parent") orelse "";
    // The picker steps through its matches by `?offset=`, its Earlier and More: no pages.
    const asked_offset = admin.query_param(&session, "offset") orelse "0";
    // Dropped error: an offset that is not a number starts at the first match.
    const offset = std.fmt.parseInt(u32, asked_offset, 10) catch 0;
    // One past the page: whether there is a next one.
    const listed = registry.SDK.dispatch(&session.ctx, record_operations.List, .{
        .type = handle,
        .filters = if (live_only) &.{"status:is:published"} else &.{},
        .search = search,
        .order = .title_asc,
        .limit = pick_page + 1,
        .offset = offset,
        .documents = via.len > 0 and parent.len > 0,
        .expand = false,
    }) catch |err| return admin.fail(&session, err, back);
    const arena = session.arena;
    const owners: []const pick_owner.Owner = if (listed.documents.len > 0)
        try pick_owner.owners_of(&session, listed.records, listed.documents, field, via, parent)
    else
        &.{};
    var rows: std.ArrayList(views.RecordPick.RowsItem) = .empty;
    const more = listed.records.len > pick_page;
    const shown = listed.records[0..@min(listed.records.len, pick_page)];
    const titles = try display.titles(&session.ctx, shown);

    const site_statuses = statuses.known(&session.ctx) catch |err| {
        return admin.fail(&session, err, back);
    };

    for (shown, titles, 0..) |record, title, index| {
        const status = statuses.find_in(site_statuses, record.status);
        const owner: pick_owner.Owner = if (owners.len > 0) owners[index] else .free;
        if (owner == .here) {
            continue;
        }

        try rows.append(arena, .{
            .id = record.id,
            .title = title,
            .status = if (status) |known| try session.declared(known.label) else record.status,
            .published = if (status) |found| found.live else false,
            .moves_from = if (owner == .elsewhere) owner.elsewhere else "",
        });
    }

    const html = try admin.render.html(arena, views.RecordPick, .{
        .type = handle,
        .type_name = try @import("../nouns.zig").label_of(&session, got.definition),
        .field = field,
        .search = search orelse "",
        .live = live_only,
        .via = via,
        .parent = parent,
        .rows = rows.items,
        .next_offset = if (more) @floatFromInt(offset + pick_page) else 0,
        .previous_offset = if (offset == 0) -1 else @floatFromInt(offset -| pick_page),
    });

    try session.response.set_header("Cache-Control", "private, no-store");
    try session.response.set_header("Vary", "Accept, Publr-Fragment, Publr-Drawer");

    const accept = session.request.header("accept") orelse "";

    if (std.mem.eql(u8, accept, "application/json")) {
        return session.response.json(.ok, .{
            .html = html,
        });
    }

    return session.response.set_body(.ok, "text/html; charset=utf-8", html);
}

test "a tree folds closed where nothing below is ticked" {
    var nodes = [_]TermNode{
        .{
            .id = "a",
            .title = "A",
            .depth = 0,
            .indent = "",
            .selected = false,
            .has_below = false,
            .open = false,
            .hidden = false,
        },
        .{
            .id = "b",
            .title = "B",
            .depth = 1,
            .indent = "",
            .selected = false,
            .has_below = false,
            .open = false,
            .hidden = false,
        },
        .{
            .id = "c",
            .title = "C",
            .depth = 2,
            .indent = "",
            .selected = true,
            .has_below = false,
            .open = false,
            .hidden = false,
        },
        .{
            .id = "d",
            .title = "D",
            .depth = 0,
            .indent = "",
            .selected = false,
            .has_below = false,
            .open = false,
            .hidden = false,
        },
        .{
            .id = "e",
            .title = "E",
            .depth = 1,
            .indent = "",
            .selected = false,
            .has_below = false,
            .open = false,
            .hidden = false,
        },
        .{
            .id = "f",
            .title = "F",
            .depth = 0,
            .indent = "",
            .selected = false,
            .has_below = false,
            .open = false,
            .hidden = false,
        },
    };

    fold(&nodes);

    // A holds the ticked C: A and B open, all shown.
    try std.testing.expect(nodes[0].has_below and nodes[0].open and !nodes[0].hidden);
    try std.testing.expect(nodes[1].has_below and nodes[1].open and !nodes[1].hidden);
    try std.testing.expect(!nodes[2].has_below and !nodes[2].hidden);
    // D holds nothing ticked: closed, E under it hidden, F a root again.
    try std.testing.expect(nodes[3].has_below and !nodes[3].open and !nodes[3].hidden);
    try std.testing.expect(nodes[4].hidden);
    try std.testing.expect(!nodes[5].has_below and !nodes[5].hidden);
}

test "a term's indent follows its depth and stops growing at five levels" {
    try std.testing.expectEqualStrings("", indent_of(0));
    try std.testing.expectEqualStrings("pl-4", indent_of(1));
    try std.testing.expectEqualStrings("pl-20", indent_of(5));
    try std.testing.expectEqualStrings("pl-20", indent_of(15));
}
