//! A plugin's page by declaration: the admin draws the form itself, the fields of the
//! plugin's save operation filled from its read. No markup of the plugin's reaches the
//! page, so it is an admin page like any other, the same for an installed plugin.
const std = @import("std");
const admin = @import("../../admin.zig");
const registry = @import("../../../server/registry.zig");
const pages = @import("pages.zig");
const model = @import("../../../model/sandboxed_plugin.zig");
const manifest_module = @import("../../../sdk/plugin/manifest.zig");
const contract = @import("../../../model/contract.zig");
const model_decimal = @import("../../../model/decimal.zig");
const Json = @import("../../../publr/operation.zig").Json;

const Session = admin.Session;
const Error = admin.Error;
const PageField = admin.views.PluginFormPage.FieldsItem;

pub fn show(session: *Session, page: pages.Page) Error!void {
    std.debug.assert(session.signed_in());
    std.debug.assert(page.declared());

    const all = try pages.all(session);

    if (pages.parent_of(all, page)) |parent| {
        return show_tab(session, all, page, parent);
    }

    const form = try form_of(session, page, .{}) orelse return;
    const options: admin.chrome.Options = .{
        .settings_path = session.request.path(),
        .section_page = session.request.path(),
    };

    try admin.screen(session, .ok, admin.views.PluginFormPage, .{
        .title = try session.declared_by(page.plugin, page.label),
        .operation = page.save,
        .fields = form.fields,
        .kept = form.kept,
        .preview = page.preview,
    }, options);
}

/// A tab of a tabbed page: that page's title and tab bar over the form, its entry lit in
/// the menu.
fn show_tab(
    session: *Session,
    all: []const pages.Page,
    page: pages.Page,
    parent: []const u8,
) Error!void {
    std.debug.assert(parent.len > 0);

    const form = try form_of(session, page, .{}) orelse return;
    const header = try pages.header_of(Tab, session, all, page, parent);

    try admin.screen(session, .ok, admin.views.PluginFormPage, .{
        .title = try session.declared_by(page.plugin, page.label),
        .operation = page.save,
        .fields = form.fields,
        .kept = form.kept,
        .preview = page.preview,
        .parent = header.title,
        .description = header.description,
        .tabs = header.tabs,
        .action_label = try session.declared_by(page.plugin, page.action_label),
        .action_href = page.action_href,
    }, .{
        .settings_path = header.address,
        .section_page = header.address,
    });
}

const Tab = admin.views.PluginFormPage.TabsItem;

/// A form as it is drawn, and what it saves besides.
pub const Form = struct {
    fields: []const PageField,
    /// What the save takes and the form does not draw, as the read answered it: a JSON object
    /// the form sends back with its fields. The save takes the settings whole, and a field
    /// left out of it would go back to its default.
    kept: []const u8,
};

/// Which of the save's fields are drawn.
pub const Wanted = struct {
    /// By name; every one when empty.
    names: []const []const u8 = &.{},
    /// Whether a list of items is drawn, as rows.
    rows: bool = true,

    fn has(wanted: Wanted, item: PageField) bool {
        std.debug.assert(item.name.len > 0);

        if (!wanted.rows and std.mem.eql(u8, item.kind, "rows")) {
            return false;
        }

        return wanted.names.len == 0 or named_in(wanted.names, item.name);
    }
};

/// The page's form filled from what its read answers; null once a failure is shown.
pub fn form_of(session: *Session, page: pages.Page, wanted: Wanted) Error!?Form {
    std.debug.assert(page.declared());

    const described = try described_of(session, page);
    const values = try answered(session, page.read) orelse return null;
    const suggested: std.json.Value = if (page.suggest.len == 0)
        .null
    else
        try answered(session, page.suggest) orelse return null;

    const blanks = try session.arena.alloc(Blank, page.blank_in_one.len);

    for (page.blank_in_one, blanks) |declared, *blank| {
        blank.* = .{
            .column = declared.column,
            .says = try session.declared(declared.says),
        };
    }

    const all = try items_of(PageField, session.arena, described, values, suggested, .{
        .only_one = page.only_one,
        .blank_in_one = blanks,
    });
    var items: std.ArrayList(PageField) = .empty;
    var names: std.ArrayList([]const u8) = .empty;

    for (all) |item| {
        if (wanted.has(item)) {
            try items.append(session.arena, item);
            try names.append(session.arena, item.name);
        }
    }

    try spoken(PageField, session, items.items);

    return .{
        .fields = items.items,
        .kept = try kept_of(session.arena, described, values, names.items),
    };
}

/// What `values` holds of the fields the save takes, but for those drawn (`names`), as JSON.
fn kept_of(
    arena: std.mem.Allocator,
    described: Described,
    values: std.json.Value,
    names: []const []const u8,
) Error![]const u8 {
    std.debug.assert(names.len <= described.fields.len);

    var kept: std.json.ObjectMap = .empty;

    if (values == .object) {
        for (described.fields) |field| {
            const value = values.object.get(field.name) orelse continue;
            const node = child_of(described.input, 0, field.name);
            const refused = value == .null and !takes_null(described.input, node);

            if (!refused and !named_in(names, field.name)) {
                const taken = try taken_of(arena, described.input, node, value, 0);

                try kept.put(arena, field.name, taken);
            }
        }
    }

    // JSON at the edge: the browser sends it back with the form.
    return std.json.Stringify.valueAlloc(arena, std.json.Value{
        .object = kept,
    }, .{});
}

/// The part of `value` the save takes at `node`: a list's items without what the read adds
/// to them (an example), which the save would refuse.
fn taken_of(
    arena: std.mem.Allocator,
    input: []const contract.Node,
    node: ?i32,
    value: std.json.Value,
    depth: u32,
) Error!std.json.Value {
    std.debug.assert(depth <= contract.depth_max);

    const at = node orelse return value;

    switch (value) {
        .array => |array| {
            const item = child_of(input, at, "[]");
            var items: std.json.Array = try .initCapacity(arena, array.items.len);

            for (array.items) |given| {
                items.appendAssumeCapacity(try taken_of(arena, input, item, given, depth + 1));
            }

            return .{
                .array = items,
            };
        },
        .object => |object| {
            // A record the read answers opened: the save takes its id.
            if (input[@intCast(at)].kind == .reference) {
                return object.get("id") orelse value;
            }

            // One value written as an object of its own: money, by currency.
            if (!has_children(input, at)) {
                return value;
            }

            var taken: std.json.ObjectMap = .empty;

            for (object.keys(), object.values()) |name, given| {
                const child = child_of(input, at, name) orelse continue;

                if (given == .null and !takes_null(input, child)) {
                    continue;
                }

                try taken.put(arena, name, try taken_of(arena, input, child, given, depth + 1));
            }

            return .{
                .object = taken,
            };
        },
        else => return value,
    }
}

/// A node the shape does not name takes what it is given.
fn takes_null(input: []const contract.Node, node: ?i32) bool {
    std.debug.assert(input.len <= contract.nodes_max);

    const at = node orelse return true;

    return input[@intCast(at)].optional;
}

/// Whether the save takes none for the field `name` of `parent`: its box may be left empty.
fn clears(input: []const contract.Node, parent: i32, name: []const u8) bool {
    std.debug.assert(name.len > 0);

    const at = child_of(input, parent, name) orelse return false;

    return input[@intCast(at)].optional;
}

/// The least or the most a whole number may be, as text; empty for none.
fn bound_text(arena: std.mem.Allocator, bound: ?i64) Error![]const u8 {
    std.debug.assert(@sizeOf(i64) == 8);

    const number = bound orelse return "";

    return std.fmt.allocPrint(arena, "{d}", .{number});
}

fn has_children(nodes: []const contract.Node, parent: i32) bool {
    std.debug.assert(parent >= 0);

    for (nodes) |node| {
        if (node.parent == parent) {
            return true;
        }
    }

    return false;
}

fn named_in(names: []const []const u8, name: []const u8) bool {
    std.debug.assert(name.len > 0);

    for (names) |one| {
        if (std.mem.eql(u8, one, name)) {
            return true;
        }
    }

    return false;
}

/// The form's words in the person's language: each field's label and help, and its
/// choices', from the plugin's catalogue as its own pages read them.
fn spoken(comptime Item: type, session: *const Session, items: []Item) Error!void {
    std.debug.assert(items.len <= 256);
    std.debug.assert(session.signed_in());

    for (items) |*item| {
        item.label = try session.declared(item.label);
        item.help = try session.declared(item.help);

        if (comptime @hasField(Item, "choices")) {
            const choices = try session.arena.dupe(Each(Item, "choices"), item.choices);

            for (choices) |*choice| {
                choice.label = try session.declared(choice.label);
            }

            item.choices = choices;
        }

        if (comptime @hasField(Item, "columns")) {
            item.columns = try spoken_columns(Item, session, item.columns);
            item.rows = try spoken_rows(Item, session, item.rows);
        }
    }
}

/// A list's column headings in the person's language.
fn spoken_columns(
    comptime Item: type,
    session: *const Session,
    columns: @FieldType(Item, "columns"),
) Error!@FieldType(Item, "columns") {
    std.debug.assert(columns.len <= 256);

    const out = try session.arena.dupe(Each(Item, "columns"), columns);

    for (out) |*column| {
        column.label = try session.declared(column.label);
    }

    return out;
}

/// Each row's cells, labelled as their columns are.
fn spoken_rows(
    comptime Item: type,
    session: *const Session,
    rows: @FieldType(Item, "rows"),
) Error!@FieldType(Item, "rows") {
    std.debug.assert(rows.len <= 1 << 16);

    const out = try session.arena.dupe(Each(Item, "rows"), rows);

    for (out) |*row| {
        const cells = try session.arena.dupe(Each(Each(Item, "rows"), "cells"), row.cells);

        for (cells) |*cell| {
            cell.label = try session.declared(cell.label);
        }

        row.cells = cells;
    }

    return out;
}

/// What the read `operation` answers, parsed; null once a failure is shown.
fn answered(session: *Session, operation: []const u8) Error!?std.json.Value {
    std.debug.assert(operation.len > 0);

    const read = registry.SDK.call_named(
        &session.ctx,
        operation,
        struct {},
        Json,
        .{},
    ) catch |err| {
        try admin.fail(session, err, "/admin/settings");
        return null;
    };

    return read.tree(session.arena) catch {
        try admin.fail(session, error.Invalid, "/admin/settings");
        return null;
    };
}

/// The save operation's input, field by field and whole, and the shape the read answers in.
const Described = struct {
    fields: []const model.Field,
    input: []const contract.Node = &.{},
    output: []const contract.Node = &.{},
};

/// The form as its plugin describes it: from the build for a compiled-in plugin, from the
/// manifest for an installed one.
fn described_of(session: *const Session, page: pages.Page) Error!Described {
    std.debug.assert(page.save.len > 0);

    inline for (registry.pages) |owned| {
        if (owned.page.form) |declared| {
            const same = std.mem.eql(u8, owned.plugin, page.plugin) and
                std.mem.eql(u8, owned.page.path, page.path);

            if (same) {
                return .{
                    .fields = comptime manifest_module.fields_of(declared.save, owned.docs),
                    .input = comptime contract.describe(declared.save.In),
                    .output = comptime contract.describe(declared.read.Out),
                };
            }
        }
    }

    const sandboxed = session.ctx.sandboxed_plugins orelse return .{
        .fields = &.{},
    };
    var described: Described = .{
        .fields = &.{},
    };

    for (sandboxed.manifests()) |manifest| {
        if (!std.mem.eql(u8, manifest.name, page.plugin)) {
            continue;
        }

        for (manifest.operations) |operation| {
            if (std.mem.eql(u8, operation.name, page.save)) {
                described.fields = operation.fields;
                described.input = operation.input;
            }

            if (std.mem.eql(u8, operation.name, page.read)) {
                described.output = operation.output;
            }
        }
    }

    return described;
}

/// How the page draws some fields: by name, a list's boolean columns true in one row only,
/// and the columns that row leaves empty.
const Drawn = struct {
    only_one: []const []const u8 = &.{},
    blank_in_one: []const Blank = &.{},
};

const Blank = model.Blank;

fn items_of(
    comptime Item: type,
    arena: std.mem.Allocator,
    described: Described,
    values: std.json.Value,
    suggested: std.json.Value,
    drawn: Drawn,
) Error![]Item {
    std.debug.assert(described.fields.len <= 256);

    var items: std.ArrayList(Item) = .empty;

    for (described.fields) |field| {
        const offered = try offered_of(Each(Item, "choices"), arena, field, suggested);
        const own_kind = kind_of(field) orelse continue;
        const kind = if (offered.len > 0) "choice" else own_kind;
        const rows = std.mem.eql(u8, kind, "rows");
        const columns: []const model.Field = if (rows)
            try columns_of(arena, field, described.output)
        else
            &.{};

        try items.append(arena, .{
            .name = field.name,
            .label = try label_of(arena, field.name),
            .kind = kind,
            .required = field.required,
            .help = field.doc,
            .value = if (rows) "" else try drawn_text(arena, field, values),
            .places = field.places orelse 0,
            .least = try bound_text(arena, field.least),
            .most = try bound_text(arena, field.most),
            .clears = clears(described.input, 0, field.name),
            .choices = if (offered.len > 0)
                offered
            else
                try choices_of(Each(Item, "choices"), arena, field),
            .columns = try view_columns_of(Item, arena, field, columns, described.input, drawn),
            .rows = try rows_of(Item, arena, field.name, columns, values, drawn.only_one),
            .suggestions = try suggestions_of(Item, arena, field.name, columns, suggested),
        });
    }

    return items.items;
}

/// How a field is drawn; null for one a form does not draw (a list of text, an object).
fn kind_of(field: model.Field) ?[]const u8 {
    std.debug.assert(field.name.len > 0);

    if (field.places != null) {
        return "decimal";
    }

    return switch (field.shape) {
        .boolean => "boolean",
        .integer => "integer",
        .number => "number",
        .string => if (field.values.len > 0) "choice" else "string",
        .json => if (field.fields.len > 0) "rows" else null,
        .strings => null,
    };
}

fn Each(comptime Item: type, comptime field: []const u8) type {
    return @typeInfo(@FieldType(Item, field)).pointer.child;
}

/// A list's columns: each field of its items `save` takes, then each the read answers that
/// `save` does not take (`example`), shown as written: these have no shape of their own.
fn columns_of(
    arena: std.mem.Allocator,
    field: model.Field,
    output: []const contract.Node,
) Error![]const model.Field {
    std.debug.assert(field.fields.len > 0);
    std.debug.assert(output.len <= contract.nodes_max);

    var columns: std.ArrayList(model.Field) = .empty;

    try columns.appendSlice(arena, field.fields);

    const list = child_of(output, 0, field.name) orelse return columns.items;
    const item = child_of(output, list, "[]") orelse return columns.items;

    for (output, 0..) |node, index| {
        if (node.parent != item or index == 0) {
            continue;
        }

        const taken = for (field.fields) |own| {
            if (std.mem.eql(u8, own.name, node.name)) {
                break true;
            }
        } else false;
        const plain = node.kind == .string or node.kind == .integer or node.kind == .number;

        if (!taken and plain) {
            try columns.append(arena, .{
                .name = node.name,
                .shape = .json,
                .required = false,
            });
        }
    }

    return columns.items;
}

/// The node named `name` inside the node at `parent`.
fn child_of(nodes: []const contract.Node, parent: i32, name: []const u8) ?i32 {
    std.debug.assert(name.len > 0);
    std.debug.assert(nodes.len <= contract.nodes_max);

    for (nodes, 0..) |node, index| {
        if (node.parent == parent and index > 0 and std.mem.eql(u8, node.name, name)) {
            return @intCast(index);
        }
    }

    return null;
}

/// A column the read answers and `save` does not take: shown, never sent.
fn shown(column: model.Field) bool {
    return column.shape == .json;
}

/// `one`: a boolean column true in one row only, a choice between the rows.
fn cell_kind(column: model.Field, only_one: []const []const u8) []const u8 {
    std.debug.assert(column.name.len > 0);

    if (column.shape == .boolean) {
        for (only_one) |name| {
            if (std.mem.eql(u8, name, column.name)) {
                return "one";
            }
        }
    }

    return if (shown(column)) "shown" else kind_of(column) orelse "string";
}

/// The values a one-value text field is picked from: what the form's suggest read answers
/// under its name, each `{ "value": "PLN", "label": "Polish zloty" }`; none for any other
/// field, or when it answers none.
fn offered_of(
    comptime Choice: type,
    arena: std.mem.Allocator,
    field: model.Field,
    suggested: std.json.Value,
) Error![]const Choice {
    std.debug.assert(field.name.len > 0);

    if (field.shape != .string or field.values.len > 0) {
        return &.{};
    }

    const items = list_in(suggested, field.name);
    var choices: std.ArrayList(Choice) = .empty;

    for (items) |item| {
        const value = try text_of(arena, "value", item);

        if (value.len == 0) {
            continue;
        }

        const label = try text_of(arena, "label", item);

        try choices.append(arena, .{
            .value = value,
            .label = if (label.len > 0) label else value,
        });
    }

    return choices.items;
}

/// An enumeration's values, each in its own words (`1,000`), else its name as people
/// read it.
fn choices_of(
    comptime Choice: type,
    arena: std.mem.Allocator,
    field: model.Field,
) Error![]const Choice {
    std.debug.assert(field.values.len <= contract.values_max);
    std.debug.assert(field.words.len == 0 or field.words.len == field.values.len);

    const choices = try arena.alloc(Choice, field.values.len);

    for (field.values, choices, 0..) |value, *choice, at| {
        const words = if (at < field.words.len) field.words[at] else "";

        choice.* = .{
            .value = value,
            .label = if (words.len > 0) words else try label_of(arena, value),
        };
    }

    return choices;
}

fn view_columns_of(
    comptime Item: type,
    arena: std.mem.Allocator,
    field: model.Field,
    columns: []const model.Field,
    input: []const contract.Node,
    drawn: Drawn,
) Error![]const Each(Item, "columns") {
    std.debug.assert(columns.len <= 64);
    std.debug.assert(field.name.len > 0);

    const Column = Each(Item, "columns");
    const listed = try arena.alloc(Column, columns.len);
    const list = child_of(input, 0, field.name);
    const item = if (list) |at| child_of(input, at, "[]") else null;

    for (columns, listed) |column, *one| {
        const blank = for (drawn.blank_in_one) |candidate| {
            if (std.mem.eql(u8, candidate.column, column.name)) {
                break candidate.says;
            }
        } else "";

        one.* = .{
            .name = column.name,
            .label = try label_of(arena, column.name),
            .kind = cell_kind(column, drawn.only_one),
            .places = column.places orelse 0,
            .least = try bound_text(arena, column.least),
            .most = try bound_text(arena, column.most),
            .clears = if (item) |at| clears(input, at, column.name) else false,
            .choices = try choices_of(Each(Column, "choices"), arena, column),
            // A new row's value: the field's default, else a choice's first.
            .initial = if (column.default.len > 0 or column.values.len == 0)
                column.default
            else
                column.values[0],
            .blank = blank,
        };
    }

    return listed;
}

/// Each item the read answered for the list `name`, a cell per column.
fn rows_of(
    comptime Item: type,
    arena: std.mem.Allocator,
    name: []const u8,
    columns: []const model.Field,
    values: std.json.Value,
    only_one: []const []const u8,
) Error![]const Each(Item, "rows") {
    std.debug.assert(name.len > 0);

    const Row = Each(Item, "rows");
    const Cell = Each(Row, "cells");
    const present = list_in(values, name);
    const rows = try arena.alloc(Row, present.len);

    for (present, rows) |item, *row| {
        const cells = try arena.alloc(Cell, columns.len);

        for (columns, cells) |column, *cell| {
            cell.* = .{
                .kind = cell_kind(column, only_one),
                .label = try label_of(arena, column.name),
                .value = try drawn_text(arena, column, item),
                .choices = try choices_of(Each(Cell, "choices"), arena, column),
            };
        }

        row.* = .{
            .cells = cells,
        };
    }

    return rows;
}

/// The items the suggest read offers for the list `name`, each named by its `name` (else
/// its first column) and its values by column.
fn suggestions_of(
    comptime Item: type,
    arena: std.mem.Allocator,
    name: []const u8,
    columns: []const model.Field,
    suggested: std.json.Value,
) Error![]const Each(Item, "suggestions") {
    std.debug.assert(name.len > 0);

    const Suggestion = Each(Item, "suggestions");
    const offered = list_in(suggested, name);
    const suggestions = try arena.alloc(Suggestion, offered.len);

    for (offered, suggestions) |item, *suggestion| {
        const texts = try arena.alloc([]const u8, columns.len);

        for (columns, texts) |column, *text| {
            text.* = try drawn_text(arena, column, item);
        }

        const label = try text_of(arena, "name", item);

        suggestion.* = .{
            .label = if (label.len > 0 or texts.len == 0) label else texts[0],
            .values = texts,
        };
    }

    return suggestions;
}

/// The list `name` in what a read answered; none when it answered no list.
fn list_in(values: std.json.Value, name: []const u8) []const std.json.Value {
    std.debug.assert(name.len > 0);

    if (values != .object) {
        return &.{};
    }

    const present = values.object.get(name) orelse return &.{};

    return if (present == .array) present.array.items else &.{};
}

/// `site_title` as `Site title`.
fn label_of(arena: std.mem.Allocator, name: []const u8) Error![]const u8 {
    std.debug.assert(name.len > 0);

    const label = try arena.dupe(u8, name);

    std.mem.replaceScalar(u8, label, '_', ' ');
    label[0] = std.ascii.toUpper(label[0]);

    return label;
}

/// What the read answered for `field`, as its control starts: a decimal without the zeros
/// after its last digit.
fn drawn_text(
    arena: std.mem.Allocator,
    field: model.Field,
    values: std.json.Value,
) Error![]const u8 {
    std.debug.assert(field.name.len > 0);

    const text = try text_of(arena, field.name, values);
    const fits = text.len <= model_decimal.text_len_max;

    return if (field.places != null and fits) model_decimal.short(text) else text;
}

/// What the read answered for `name`, as the form shows it; empty when it answered none.
fn text_of(arena: std.mem.Allocator, name: []const u8, values: std.json.Value) Error![]const u8 {
    std.debug.assert(name.len > 0);

    if (values != .object) {
        return "";
    }

    const present = values.object.get(name) orelse return "";

    return switch (present) {
        .string => |text| text,
        .bool => |flag| if (flag) "true" else "false",
        .integer => |number| try std.fmt.allocPrint(arena, "{d}", .{number}),
        .float => |number| try std.fmt.allocPrint(arena, "{d}", .{number}),
        else => "",
    };
}

test "a declared form's fields: kinds, labels and values from what the read answers" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const described = [_]model.Field{
        .{
            .name = "site_title",
            .shape = .string,
            .required = true,
        },
        .{
            .name = "description",
            .shape = .string,
            .required = false,
            .doc = "Under the title",
        },
        .{
            .name = "visits",
            .shape = .integer,
            .required = false,
        },
        .{
            .name = "tags",
            .shape = .strings,
            .required = false,
        },
    };
    const values = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"site_title":"Acme","description":"Anvils","visits":3}
    , .{});
    const items = try items_of(PageField, arena, .{
        .fields = &described,
    }, values, .null, .{});

    try std.testing.expectEqual(@as(usize, 3), items.len);
    try std.testing.expectEqualStrings("Site title", items[0].label);
    try std.testing.expectEqualStrings("string", items[1].kind);
    try std.testing.expectEqualStrings("Under the title", items[1].help);
    try std.testing.expectEqualStrings("3", items[2].value);
    try std.testing.expectEqualStrings("integer", items[2].kind);
}

test "a list of plain items is drawn as rows, a cell per item field" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const described = [_]model.Field{.{
        .name = "languages",
        .shape = .json,
        .required = true,
        .fields = &.{
            .{
                .name = "code",
                .shape = .string,
                .required = true,
            },
            .{
                .name = "main",
                .shape = .boolean,
                .required = false,
            },
            .{
                .name = "address",
                .shape = .string,
                .required = false,
                .default = "/",
            },
        },
    }};
    const values = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"languages":[{"code":"en","main":true},{"code":"pl"}]}
    , .{});
    const items = try items_of(PageField, arena, .{
        .fields = &described,
    }, values, .null, .{});
    const one = try items_of(PageField, arena, .{
        .fields = &described,
    }, values, .null, .{
        .only_one = &.{"main"},
        .blank_in_one = &.{.{
            .column = "address",
            .says = "The site's own",
        }},
    });

    try std.testing.expectEqualStrings("rows", items[0].kind);
    try std.testing.expectEqual(@as(usize, 3), items[0].columns.len);
    // A new row starts from the field's default; the one row's address says what it is.
    try std.testing.expectEqualStrings("/", items[0].columns[2].initial);
    try std.testing.expectEqualStrings("", items[0].columns[2].blank);
    try std.testing.expectEqualStrings("The site's own", one[0].columns[2].blank);
    try std.testing.expectEqualStrings("boolean", items[0].columns[1].kind);
    try std.testing.expectEqualStrings("one", one[0].columns[1].kind);
    try std.testing.expectEqualStrings("one", one[0].rows[1].cells[1].kind);
    try std.testing.expectEqual(@as(usize, 2), items[0].rows.len);
    try std.testing.expectEqualStrings("true", items[0].rows[0].cells[1].value);
    try std.testing.expectEqualStrings("pl", items[0].rows[1].cells[0].value);
    try std.testing.expectEqualStrings("", items[0].rows[1].cells[1].value);
}

test "a list's columns: a choice per enumeration, the read's own fields shown, items offered" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Answered = struct {
        currencies: []const struct {
            code: []const u8,
            decimal: enum { period, comma },
            example: []const u8,
        },
    };
    const described = [_]model.Field{.{
        .name = "currencies",
        .shape = .json,
        .required = true,
        .fields = &.{
            .{
                .name = "code",
                .shape = .string,
                .required = true,
            },
            .{
                .name = "decimal",
                .shape = .string,
                .required = false,
                .values = &.{ "period", "comma" },
                .words = &.{ "1.50", "" },
            },
        },
    }};
    const values = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"currencies":[{"code":"GBP","decimal":"period","example":"£1,234.56"}]}
    , .{});
    const suggested = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"currencies":[{"code":"PLN","decimal":"comma"}]}
    , .{});
    const items = try items_of(PageField, arena, .{
        .fields = &described,
        .output = comptime contract.describe(Answered),
    }, values, suggested, .{});
    const columns = items[0].columns;

    try std.testing.expectEqual(@as(usize, 3), columns.len);
    try std.testing.expectEqualStrings("choice", columns[1].kind);
    try std.testing.expectEqualStrings("1.50", columns[1].choices[0].label);
    try std.testing.expectEqualStrings("period", columns[1].initial);
    try std.testing.expectEqualStrings("Comma", columns[1].choices[1].label);
    try std.testing.expectEqualStrings("shown", columns[2].kind);
    try std.testing.expectEqualStrings("£1,234.56", items[0].rows[0].cells[2].value);
    try std.testing.expectEqualStrings("PLN", items[0].suggestions[0].label);
    try std.testing.expectEqualStrings("comma", items[0].suggestions[0].values[1]);
}

test "a one-value text field the suggest read offers values for is a choice among them" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const described = [_]model.Field{.{
        .name = "currency",
        .shape = .string,
        .required = true,
    }};
    const values = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"currency":"PLN"}
    , .{});
    const suggested = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"currency":[{"value":"PLN","label":"Zloty (zł)"},{"value":"EUR"},{"label":"none"}]}
    , .{});
    const items = try items_of(PageField, arena, .{
        .fields = &described,
    }, values, suggested, .{});
    const plain = try items_of(PageField, arena, .{
        .fields = &described,
    }, values, .null, .{});

    try std.testing.expectEqualStrings("choice", items[0].kind);
    try std.testing.expectEqual(@as(usize, 2), items[0].choices.len);
    try std.testing.expectEqualStrings("Zloty (zł)", items[0].choices[0].label);
    try std.testing.expectEqualStrings("EUR", items[0].choices[1].label);
    try std.testing.expectEqualStrings("PLN", items[0].value);
    try std.testing.expectEqualStrings("string", plain[0].kind);
}

test "what a form does not draw is kept as the save takes it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Input = struct {
        title: []const u8 = "",
        words: []const []const u8 = &.{},
        offers: []const struct {
            code: []const u8,
        } = &.{},
        place: struct {
            street: []const u8 = "",
        } = .{},
        until: ?i64 = null,
        size: i64 = 1,
        keeper: ?struct {
            pub const reference = "books";
        } = null,
    };
    const described: Described = .{
        .fields = &.{
            .{
                .name = "title",
                .shape = .string,
                .required = false,
            },
            .{
                .name = "words",
                .shape = .strings,
                .required = false,
            },
            .{
                .name = "offers",
                .shape = .json,
                .required = false,
            },
            .{
                .name = "place",
                .shape = .json,
                .required = false,
            },
            .{
                .name = "until",
                .shape = .integer,
                .required = false,
            },
            .{
                .name = "size",
                .shape = .integer,
                .required = false,
            },
            .{
                .name = "keeper",
                .shape = .string,
                .required = false,
            },
        },
        .input = comptime contract.describe(Input),
    };
    // `example` and `now` are only read, a size is never null, and a record goes by its id.
    const text =
        \\{"title":"A","words":["b"],"offers":[{"code":"PL","example":"1 zl"}],
        \\"place":{"street":"Long","now":"open"},"until":null,"now":3,
        \\"size":null,"keeper":{"id":"k1","title":"Ann"}}
    ;
    const values = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
    const kept = try kept_of(arena, described, values, &.{"title"});

    try std.testing.expectEqualStrings(
        "{\"words\":[\"b\"],\"offers\":[{\"code\":\"PL\"}],\"place\":{\"street\":\"Long\"}," ++
            "\"until\":null,\"keeper\":\"k1\"}",
        kept,
    );
}

test {
    _ = @import("form_script_tests.zig");
}
