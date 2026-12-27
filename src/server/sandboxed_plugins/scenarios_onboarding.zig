//! An installed plugin's settings, saved whole by its form page and by its first questions:
//! what a form does not draw, and a question does not ask, stays as it was.
const std = @import("std");
const admin_adapter = @import("../../adapters/admin.zig");
const scenarios = @import("scenarios.zig");
const scenarios_remotes = @import("scenarios_remotes.zig");

const Scenario = scenarios.Scenario;
const Value = std.json.Value;
const admin = scenarios.admin;

/// One set of the plugin's settings: its page, the first question over it, its operations.
const Kept = struct {
    page: []const u8,
    step: u32,
    read: []const u8,
    save: []const u8,
    /// Every setting filled, `days` as 9; `BOOK` is a record's id.
    filled: []const u8,
};

/// Kept in a settings record.
const loans: Kept = .{
    .page = "/admin/plugin/library/loans",
    .step = 0,
    .read = "library.loans",
    .save = "library.save_loans",
    .filled =
    \\{"days":9,"slip":"Bring it back","holidays":[{"name":"Easter","days":2}],
    \\"fees":[{"currency":"EUR","rate":"0.23450000"}],
    \\"visits":[{"name":"Ann","at":1700000000000}],"words":["Read","Return"],
    \\"address":{"street":"Long Street 1","floor":2},"counted":1700000000000,
    \\"deposit":{"PLN":2000},"fine":"0.25","book":"BOOK","free":3}
    ,
};

/// Kept in an internal record.
const room: Kept = .{
    .page = "/admin/plugin/library/room",
    .step = 2,
    .read = "library.room",
    .save = "library.save_room",
    .filled =
    \\{"days":9,"words":["Quiet"],"opened":1700000000000,"entry":{"PLN":500}}
    ,
};

/// A person signed in to the admin of a site with the library plugin.
const Desk = struct {
    scenario: Scenario,
    flow: admin_adapter.Flow,
    arena_state: std.heap.ArenaAllocator,

    fn open(desk: *Desk) !void {
        try desk.scenario.init();
        errdefer desk.scenario.deinit();

        _ = try scenarios_remotes.put(
            &desk.scenario,
            "library.wasm",
            @embedFile("sandboxed_plugin_library"),
        );
        try scenarios_remotes.enable(&desk.scenario, "library");

        desk.arena_state = .init(std.testing.allocator);
        errdefer desk.arena_state.deinit();

        desk.flow = .{
            .inner = undefined,
        };
        desk.flow.inner.init(.{
            .connection = &desk.scenario.harness.fixture.connection,
            .auth = &desk.scenario.harness.auth,
            .io = std.testing.io,
            .sandboxed_plugins = desk.scenario.host.sandboxed_plugins(),
        }, desk.arena_state.allocator());

        const credentials = "email=admin%40example.com&password=correct+horse+battery";
        const signed = try desk.flow.call("POST", "/admin/login", credentials);

        try std.testing.expectEqual(@as(u16, 303), signed.status.code());
        std.debug.assert(desk.flow.cookie.len > 0);
    }

    fn close(desk: *Desk) void {
        std.debug.assert(desk.flow.cookie.len > 0);

        desk.arena_state.deinit();
        desk.scenario.deinit();
    }

    /// The settings as they are kept, as text.
    fn read(desk: *Desk, kept: Kept) ![]const u8 {
        std.debug.assert(kept.read.len > 0);

        const answer = try desk.scenario.call(admin, kept.read, "{}");

        return desk.arena_state.allocator().dupe(u8, answer);
    }

    /// Fills every setting, and answers them as they are kept.
    fn fill(desk: *Desk, kept: Kept) ![]const u8 {
        std.debug.assert(kept.filled.len > 0);

        const arena = desk.arena_state.allocator();
        const book = try desk.scenario.call(
            admin,
            "record.create",
            "{\"type\":\"library.book\",\"document\":{\"title\":\"Rivers\"}}",
        );
        // JSON at the edge: the scenario reads the answer as an outside caller does.
        const made = try std.json.parseFromSliceLeaky(Value, arena, book, .{});
        const id = made.object.get("id").?.string;
        const input = try std.mem.replaceOwned(u8, arena, kept.filled, "BOOK", id);

        _ = try desk.scenario.call(admin, kept.save, input);

        return desk.read(kept);
    }

    /// What the page at `path` hands the browser to draw `store` from.
    fn page(desk: *Desk, path: []const u8, store: []const u8) !std.json.ObjectMap {
        std.debug.assert(path.len > 0);
        std.debug.assert(store.len > 0);

        const got = try desk.flow.call("GET", path, "");

        try std.testing.expectEqual(.ok, got.status);

        const arena = desk.arena_state.allocator();
        const opening = try std.fmt.allocPrint(arena, "data-p-store=\"{s}\" data-p=\"", .{store});
        const from = (std.mem.indexOf(u8, got.body, opening) orelse {
            return error.TestUnexpectedResult;
        }) + opening.len;
        const until = std.mem.indexOfScalarPos(u8, got.body, from, '"').?;
        var text: []const u8 = got.body[from..until];

        // `&amp;` last: what it leaves is not read again.
        for ([_][2][]const u8{
            .{ "&quot;", "\"" },
            .{ "&lt;", "<" },
            .{ "&gt;", ">" },
            .{ "&#39;", "'" },
            .{ "&amp;", "&" },
        }) |pair| {
            text = try std.mem.replaceOwned(u8, arena, text, pair[0], pair[1]);
        }

        // JSON at the edge: the page's own data, as the browser reads it.
        return (try std.json.parseFromSliceLeaky(Value, arena, text, .{})).object;
    }

    fn question(desk: *Desk, kept: Kept) !std.json.ObjectMap {
        const setup = try desk.page("/admin/plugin-setup", "plugin-setup-flow");
        const steps = setup.get("steps").?.array.items;

        std.debug.assert(steps.len == 3);

        return steps[kept.step].object;
    }

    /// Saves a form as the browser does (`PluginSetupFlow.ptsx`, `OperationForm.ptsx`): what
    /// the page kept aside, and over it each field drawn, `days` as `days` says.
    fn save(desk: *Desk, kept: Kept, form: std.json.ObjectMap, days: []const u8) !void {
        std.debug.assert(days.len > 0);

        const arena = desk.arena_state.allocator();
        const aside = if (form.get("kept")) |text| text.string else "{}";
        // JSON at the edge: the form's script reads and sends it.
        const start = try std.json.parseFromSliceLeaky(Value, arena, aside, .{});
        var input = start.object;

        for (form.get("fields").?.array.items) |item| {
            const field = item.object;
            const name = field.get("name").?.string;
            const given = field.get("value").?.string;
            const kind = field.get("kind").?.string;
            const text = if (std.mem.eql(u8, name, "days")) days else given;

            if (left_out(kind, text)) {
                continue;
            }

            try input.put(arena, name, if (std.mem.eql(u8, kind, "rows"))
                try rows_of(arena, field)
            else
                try sent_of(kind, text));
        }

        // JSON at the edge: what the browser sends.
        const sent = try std.json.Stringify.valueAlloc(arena, Value{
            .object = input,
        }, .{});

        _ = try desk.scenario.call(admin, kept.save, sent);
    }
};

/// A value as the browser sends it: numbers and switches typed, an empty number as 0.
fn sent_of(kind: []const u8, text: []const u8) !Value {
    std.debug.assert(kind.len > 0);

    if (std.mem.eql(u8, kind, "boolean")) {
        return .{
            .bool = std.mem.eql(u8, text, "true"),
        };
    }

    if (std.mem.eql(u8, kind, "number")) {
        return .{
            .integer = if (text.len == 0) 0 else try std.fmt.parseInt(i64, text, 10),
        };
    }

    return .{
        .string = text,
    };
}

/// An empty decimal is left out, so the save uses its default.
fn left_out(kind: []const u8, text: []const u8) bool {
    std.debug.assert(kind.len > 0);

    return text.len == 0 and std.mem.eql(u8, kind, "decimal");
}

/// A list's rows as items.
fn rows_of(arena: std.mem.Allocator, field: std.json.ObjectMap) !Value {
    std.debug.assert(field.count() > 0);

    const columns = field.get("columns").?.array.items;
    var items: std.json.Array = .init(arena);

    for (field.get("rows").?.array.items) |row| {
        var item: std.json.ObjectMap = .empty;

        for (columns, row.object.get("cells").?.array.items) |column, cell| {
            const kind = column.object.get("kind").?.string;
            const text = cell.object.get("value").?.string;

            if (left_out(kind, text)) {
                continue;
            }

            try item.put(arena, column.object.get("name").?.string, try sent_of(kind, text));
        }

        try items.append(.{
            .object = item,
        });
    }

    return .{
        .array = items,
    };
}

fn with_days(desk: *Desk, before: []const u8, days: []const u8) ![]const u8 {
    std.debug.assert(days.len > 0);

    const arena = desk.arena_state.allocator();
    const now = try std.fmt.allocPrint(arena, "{{\"days\":{s},", .{days});

    try std.testing.expect(std.mem.startsWith(u8, before, "{\"days\":9,"));

    return std.mem.replaceOwned(u8, arena, before, "{\"days\":9,", now);
}

test "answering a question leaves the settings it does not ask as they were" {
    var desk: Desk = undefined;
    try desk.open();
    defer desk.close();

    for ([_]Kept{ loans, room }) |kept| {
        const before = try desk.fill(kept);

        try desk.save(kept, try desk.question(kept), "30");

        const after = try with_days(&desk, before, "30");

        try std.testing.expectEqualStrings(after, try desk.read(kept));
    }
}

test "a question is answered while settings it does not ask are empty" {
    var desk: Desk = undefined;
    try desk.open();
    defer desk.close();

    for ([_]Kept{ loans, room }) |kept| {
        const before = try desk.read(kept);

        try desk.save(kept, try desk.question(kept), "14");
        try std.testing.expectEqualStrings(before, try desk.read(kept));
    }
}

test "saving a page's form leaves the settings it does not draw as they were" {
    var desk: Desk = undefined;
    try desk.open();
    defer desk.close();

    for ([_]Kept{ loans, room }) |kept| {
        const before = try desk.fill(kept);

        try desk.save(kept, try desk.page(kept.page, "operation-form"), "30");

        const after = try with_days(&desk, before, "30");

        try std.testing.expectEqualStrings(after, try desk.read(kept));
    }
}

test "a list with a decimal among its columns is drawn, the number as it was written" {
    var desk: Desk = undefined;
    try desk.open();
    defer desk.close();

    _ = try desk.fill(loans);

    const form = try desk.page(loans.page, "operation-form");
    var listed: ?std.json.ObjectMap = null;

    for (form.get("fields").?.array.items) |field| {
        if (std.mem.eql(u8, field.object.get("name").?.string, "fees")) {
            listed = field.object;
        }
    }

    const fees = listed orelse return error.ListNotDrawn;
    const rate = fees.get("columns").?.array.items[1].object;
    const rows = fees.get("rows").?.array.items;

    try std.testing.expectEqualStrings("decimal", rate.get("kind").?.string);
    try std.testing.expectEqual(@as(i64, 8), rate.get("places").?.integer);
    try std.testing.expectEqualStrings("0", rate.get("initial").?.string);
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqualStrings(
        "0.2345",
        rows[0].object.get("cells").?.array.items[1].object.get("value").?.string,
    );
}
