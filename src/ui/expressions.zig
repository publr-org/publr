//! What runs the admin views' compiled expressions while a page renders: the same
//! JavaScript the browser runs after hydration, so the first render and the live page
//! agree. One QuickJS heap per render, made when the first expression needs it, its
//! memory bounded by the engine (`vm.zig`), not taken from the request's arena.
const std = @import("std");
const runtime = @import("runtime");
const engine = @import("../template/javascript/vm.zig");
const values = @import("expressions/values.zig");

const api = engine.api;
const Raw = runtime.Raw;

pub const Runner = struct {
    arena: std.mem.Allocator,
    /// The views' compiled expressions as bytecode (`scripts/expressions_bytecode.zig`).
    bytecode: []const u8,
    /// The path the project is served under, for `Publr.url` in an expression.
    base: []const u8 = "",
    /// The person's catalogue as a script, for `Publr.t` in an expression; empty: English.
    catalogue: []const u8 = "",
    vm: ?*engine.VM = null,
    make_table: engine.Value = undefined,
    read: engine.Value = undefined,
    /// The render's own values: its instances, their tables, the lists and objects its
    /// expressions answered. Freed together when the render ends.
    kept: std.ArrayList(engine.Value) = .empty,
    /// Values written as JSON: only what the page itself carries.
    json_written: u32 = 0,
    quiet: bool = false,
    expressions: runtime.Expressions,

    /// A runner whose `expressions` the render hands down in the request.
    pub fn create(arena: std.mem.Allocator, bytecode: []const u8) error{OutOfMemory}!*Runner {
        std.debug.assert(bytecode.len <= 64 << 20);

        const runner = try arena.create(Runner);

        runner.* = .{
            .arena = arena,
            .bytecode = bytecode,
            .expressions = .{
                .context = runner,
                .make = make,
                .set_field = set_field,
                .set_item = set_item,
                .share = share,
                .free = free,
                .keep = keep,
                .table = table,
                .run = run,
                .length = length,
                .item = item,
                .field = field,
                .write_json = write_json,
            },
        };

        std.debug.assert(runner.expressions.context == @as(*anyopaque, runner));

        return runner;
    }

    pub fn deinit(runner: *Runner) void {
        std.debug.assert(runner.expressions.context == @as(*anyopaque, runner));

        if (runner.vm) |vm| {
            for (runner.kept.items) |value| {
                vm.free(value);
            }

            vm.free(runner.make_table);
            vm.free(runner.read);
            vm.deinit();
            runner.vm = null;
        }
    }

    fn start(runner: *Runner) !*engine.VM {
        std.debug.assert(runner.vm == null);

        // Views without compiled expressions never call; the empty program says so.
        if (runner.bytecode.len == 0) {
            return error.NoExpressions;
        }

        const vm = try runner.arena.create(engine.VM);

        vm.* = try engine.VM.init(runner.arena);
        errdefer vm.deinit();
        vm.guard();

        const loaded = try vm.load(runner.bytecode);

        vm.free(loaded);

        const global = api.JS_GetGlobalObject(vm.context);
        defer vm.free(global);

        try vm.set(global, "__publr_base", try vm.string(runner.base));

        if (runner.catalogue.len > 0) {
            vm.free(try vm.eval(runner.catalogue, "publr:messages"));
        }

        const make_table = try vm.get(global, "__publr_table");
        errdefer vm.free(make_table);

        runner.read = try vm.get(global, "__publr_read");
        runner.make_table = make_table;
        runner.vm = vm;

        std.debug.assert(api.JS_IsFunction(vm.context, runner.make_table));
        std.debug.assert(api.JS_IsFunction(vm.context, runner.read));

        return vm;
    }

    fn of(context: *anyopaque) *Runner {
        const runner: *Runner = @ptrCast(@alignCast(context));

        std.debug.assert(runner.expressions.context == context);

        return runner;
    }

    /// The heap a value in hand came from.
    fn heap(context: *anyopaque) *engine.VM {
        return of(context).vm.?;
    }

    /// The first value a render makes starts its heap.
    fn make(context: *anyopaque, made: runtime.Made) anyerror!Raw {
        const runner = of(context);
        const vm = runner.vm orelse try runner.start();

        return values.raw_of(try values.make(vm, made));
    }

    fn set_field(
        context: *anyopaque,
        object: Raw,
        name: [:0]const u8,
        value: Raw,
    ) anyerror!void {
        const held = values.value_of(object);

        return values.set_field(heap(context), held, name, values.value_of(value));
    }

    fn set_item(context: *anyopaque, list: Raw, index: u32, value: Raw) anyerror!void {
        const held = values.value_of(list);

        return values.set_item(heap(context), held, index, values.value_of(value));
    }

    fn share(context: *anyopaque, value: Raw) Raw {
        return values.raw_of(heap(context).dup(values.value_of(value)));
    }

    fn free(context: *anyopaque, value: Raw) void {
        heap(context).free(values.value_of(value));
    }

    fn keep(context: *anyopaque, value: Raw) anyerror!void {
        return of(context).hold(values.value_of(value));
    }

    /// Takes `value`, freed when the render ends (here, when it cannot be noted).
    fn hold(runner: *Runner, value: engine.Value) error{OutOfMemory}!void {
        std.debug.assert(!api.JS_IsException(value));

        runner.kept.append(runner.arena, value) catch {
            runner.vm.?.free(value);

            return error.OutOfMemory;
        };
    }

    fn table(context: *anyopaque, module: []const u8, state: Raw) anyerror!Raw {
        const runner = of(context);
        const vm = heap(context);

        std.debug.assert(module.len > 0);

        const name = try vm.string(module);
        defer vm.free(name);

        const made = vm.call(runner.make_table, &.{ name, values.value_of(state) }) catch |err| {
            runner.failed(module, "state", vm.failure);

            return err;
        };

        try runner.hold(made);

        return values.raw_of(made);
    }

    fn run(
        context: *anyopaque,
        arena: std.mem.Allocator,
        slots: Raw,
        module: []const u8,
        slot: [:0]const u8,
        scope: Raw,
    ) anyerror!runtime.Value {
        const runner = of(context);
        const vm = heap(context);

        std.debug.assert(module.len > 0 and slot.len > 0);

        return answered(runner, arena, slots, slot, scope) catch |err| {
            const why = if (err == error.JavaScript) vm.failure else @errorName(err);

            runner.failed(module, slot, why);

            return err;
        };
    }

    fn answered(
        runner: *Runner,
        arena: std.mem.Allocator,
        slots: Raw,
        slot: [:0]const u8,
        scope: Raw,
    ) anyerror!runtime.Value {
        const vm = runner.vm.?;
        const function = try vm.get(values.value_of(slots), slot);
        defer vm.free(function);

        return runner.told(arena, try vm.call(function, &.{values.value_of(scope)}));
    }

    /// An expression that failed, for whoever runs the server; a test that fails one on
    /// purpose says so with `quiet`.
    fn failed(runner: *const Runner, module: []const u8, slot: []const u8, why: []const u8) void {
        std.debug.assert(module.len > 0);

        if (!runner.quiet) {
            std.log.scoped(.expressions).err("{s}.{s}: {s}", .{ module, slot, why });
        }
    }

    /// Takes `value`, and answers it as the render reads it: a list or an object is kept.
    fn told(
        runner: *Runner,
        arena: std.mem.Allocator,
        value: engine.Value,
    ) anyerror!runtime.Value {
        std.debug.assert(!api.JS_IsException(value));

        switch (try values.read(runner.vm.?, arena, runner.read, value)) {
            .scalar => |found| return found,
            .object => |object| {
                try runner.hold(object);

                return .{
                    .held = .{
                        .engine = &runner.expressions,
                        .raw = values.raw_of(object),
                    },
                };
            },
        }
    }

    fn length(context: *anyopaque, value: Raw) anyerror!?u32 {
        return values.length(heap(context), values.value_of(value));
    }

    /// What JSON leaves out of an object is null in a list.
    fn item(
        context: *anyopaque,
        arena: std.mem.Allocator,
        list: Raw,
        index: u32,
    ) anyerror!runtime.Value {
        const found = try of(context).told(
            arena,
            try heap(context).item(values.value_of(list), index),
        );

        return if (found == .undefined) .null else found;
    }

    fn field(
        context: *anyopaque,
        arena: std.mem.Allocator,
        object: Raw,
        name: [:0]const u8,
    ) anyerror!runtime.Value {
        const found = try values.own_field(heap(context), values.value_of(object), name) orelse {
            return .undefined;
        };

        return of(context).told(arena, found);
    }

    fn write_json(
        context: *anyopaque,
        value: Raw,
        writer: *std.Io.Writer,
        escape: runtime.Escape,
    ) anyerror!void {
        const vm = heap(context);
        const none = api.publr_js_undefined();
        // JSON at the edge: an attribute or a row's key the page carries to the browser.
        const text = api.JS_JSONStringify(vm.context, values.value_of(value), none, none);
        const written = try vm.check(text);
        defer vm.free(written);

        of(context).json_written += 1;

        const borrowed = try vm.borrow(written);
        defer vm.release(borrowed);

        try escape(writer, borrowed);
    }
};

/// A module as pjsx writes one, its slots each answering what JSON has a rule for; in its
/// program whatever writes or reads JSON fails.
const test_module =
    \\JSON.parse = JSON.stringify = () => { throw new Error("JSON"); };
    \\(module, state) => ({
    \\  absent: () => undefined,
    \\  nothing: () => null,
    \\  function_: () => () => 1,
    \\  symbol: () => Symbol("a"),
    \\  not_a_number: () => 0 / 0,
    \\  endless: () => 1 / 0,
    \\  below_zero: () => -0,
    \\  large: () => 9007199254740993,
    \\  tenth: () => 0.1 + 0.2,
    \\  tiny: () => 1e-7,
    \\  boxed: () => new String("in a box"),
    \\  date: () => new Date(0),
    \\  half_pair: () => "\ud800",
    \\  pair: () => "😀 \u0000 \u007f <&>",
    \\  big: () => 10n,
    \\  thrown: () => { throw new TypeError("no such thing"); },
    \\  rows: () => [
    \\    1, undefined, () => 1, NaN, { no: undefined, at: new Date(0), in: [2.5] }, , "x",
    \\  ],
    \\  map: () => new Map([["a", 1]]),
    \\  getter: () => ({ get own() { return state.name; }, __proto__: { up: 1 } }),
    \\  cycle: () => { const held = { name: "held" }; held.self = held; return held; },
    \\  state_name: () => state.name,
    \\  kinds: ({ value }) =>
    \\    Array.isArray(value) ? "list" : value === null ? "null" : typeof value,
    \\  same: ({ value }) => value,
    \\  label: ({ label }) => label,
    \\  held: (scope) => "label" in scope && !Object.hasOwn(scope, "label"),
    \\  owner: ({ value }) => Object.keys(value).join(","),
    \\  bits: ({ value }) => (value | 0) + 1,
    \\  next: ({ rows }) => rows.map((row) => ({ ...row, count: row.count + 1 })),
    \\});
;

/// A render of the admin's own program, its module the test's.
const TestRender = struct {
    arena_state: std.heap.ArenaAllocator,
    runner: *Runner = undefined,

    fn init(render: *TestRender) !void {
        render.arena_state = .init(std.testing.allocator);
        errdefer render.arena_state.deinit();

        const arena = render.arena_state.allocator();

        render.runner = try Runner.create(arena, @embedFile("admin_expressions"));
        render.runner.quiet = true;

        const vm = try render.runner.start();

        vm.free(render.runner.make_table);
        render.runner.make_table = api.publr_js_undefined();
        render.runner.make_table = try vm.eval(test_module, "test:module");
        std.debug.assert(api.JS_IsFunction(vm.context, render.runner.make_table));
    }

    fn deinit(render: *TestRender) void {
        std.debug.assert(render.runner.vm != null);

        // A value never freed stops the engine here, in a build with its checks on.
        render.runner.deinit();
        render.arena_state.deinit();
    }

    fn ask(render: *TestRender, comptime slot: [:0]const u8, fields: anytype) !runtime.Value {
        const arena = render.arena_state.allocator();

        comptime std.debug.assert(slot.len > 0);

        const held = runtime.instance(.{
            .name = "Ann",
        }, .{
            .label = "Save",
        });

        return runtime.evaluate(&render.runner.expressions, arena, "Cases", slot, held, fields);
    }

    fn json(render: *TestRender, value: runtime.Value) ![]const u8 {
        const before = render.runner.json_written;
        const text = try runtime.value_json(render.arena_state.allocator(), value);

        std.debug.assert(render.runner.json_written == before + 1);

        return text;
    }
};

test "an answer reads as JSON has it, with no JSON written or read" {
    var render: TestRender = undefined;
    try render.init();
    defer render.deinit();

    inline for (.{ "absent", "function_", "symbol" }) |slot| {
        try std.testing.expect(try render.ask(slot, .{}) == .undefined);
    }

    inline for (.{ "nothing", "not_a_number", "endless" }) |slot| {
        try std.testing.expect(try render.ask(slot, .{}) == .null);
    }

    const zero = (try render.ask("below_zero", .{})).number;

    try std.testing.expect(zero == 0 and !std.math.signbit(zero));
    try std.testing.expectEqual(9007199254740992, (try render.ask("large", .{})).number);
    try std.testing.expectEqual(0.30000000000000004, (try render.ask("tenth", .{})).number);
    try std.testing.expectEqual(1e-7, (try render.ask("tiny", .{})).number);
    try std.testing.expectEqualStrings("in a box", (try render.ask("boxed", .{})).string);
    try std.testing.expectEqualStrings(
        "1970-01-01T00:00:00.000Z",
        (try render.ask("date", .{})).string,
    );
    try std.testing.expectEqualStrings("😀 \x00 \x7f <&>", (try render.ask("pair", .{})).string);
    try std.testing.expectEqualStrings("Ann", (try render.ask("state_name", .{})).string);
    try std.testing.expectError(error.InvalidText, render.ask("half_pair", .{}));
    try std.testing.expectError(error.JavaScript, render.ask("big", .{}));
    try std.testing.expectError(error.JavaScript, render.ask("thrown", .{}));
    try std.testing.expectError(error.JavaScript, render.ask("unknown", .{}));
    // The render goes on after an expression that failed.
    try std.testing.expectEqualStrings("Save", (try render.ask("label", .{})).string);
    try std.testing.expectEqual(0, render.runner.json_written);
}

test "a list or an object answered is read where it lies, its JSON only for the page" {
    var render: TestRender = undefined;
    try render.init();
    defer render.deinit();

    const arena = render.arena_state.allocator();
    const rows = try runtime.value_rows(arena, try render.ask("rows", .{}));

    try std.testing.expectEqual(7, rows.len);
    try std.testing.expectEqual(1, rows[0].number);

    for ([_]u32{ 1, 2, 3, 5 }) |index| {
        try std.testing.expect(rows[index] == .null);
    }

    try std.testing.expect(try runtime.value_member(arena, rows[4], "no") == .undefined);
    try std.testing.expect(try runtime.value_member(arena, rows[4], "toString") == .undefined);
    try std.testing.expectEqualStrings(
        "1970-01-01T00:00:00.000Z",
        (try runtime.value_member(arena, rows[4], "at")).string,
    );

    const getter = try render.ask("getter", .{});

    const own = try runtime.value_member(arena, getter, "own");

    try std.testing.expectEqualStrings("Ann", own.string);
    try std.testing.expect(try runtime.value_member(arena, getter, "up") == .undefined);

    const cycle = try render.ask("cycle", .{});
    const inner = try runtime.value_member(arena, cycle, "self");

    try std.testing.expectEqualStrings(
        "held",
        (try runtime.value_member(arena, inner, "name")).string,
    );
    try std.testing.expect(try render.ask("map", .{}) == .held);
    try std.testing.expectEqual(0, render.runner.json_written);
}

test "a scope reaches an expression as JSON would have written it" {
    var render: TestRender = undefined;
    try render.init();
    defer render.deinit();

    const arena = render.arena_state.allocator();
    const Row = struct {
        id: []const u8,
        count: i64 = 1,
        note: ?[]const u8 = null,
        tags: []const []const u8 = &.{},
    };
    const kinds = .{
        .{ "list", @as([]const Row, &.{}) },         .{ "list", runtime.no_items },
        .{ "object", runtime.no_fields },            .{ "null", runtime.null_value },
        .{ "null", @as(runtime.Value, .undefined) }, .{ "number", @as(i64, 1) << 60 },
        .{ "string", @as([]const u8, "a\x00b") },    .{ "list", @as([]const u8, "A\xff") },
        .{ "string", std.math.nan(f64) },            .{ "undefined", @as(?bool, null) },
    };

    inline for (kinds) |kind| {
        const told = try render.ask("kinds", .{
            .value = kind[1],
        });

        try std.testing.expectEqualStrings(kind[0], told.string);
    }

    // Whole numbers stay whole in the engine, and the props stand behind the scope.
    try std.testing.expectEqual(8, (try render.ask("bits", .{
        .value = @as(f64, 7),
    })).number);
    try std.testing.expect((try render.ask("held", .{})).boolean);
    try std.testing.expectEqualStrings("Own", (try render.ask("label", .{
        .label = "Own",
    })).string);
    try std.testing.expectEqualStrings("id,count,note,tags", (try render.ask("owner", .{
        .value = Row{
            .id = "a",
        },
    })).string);

    // An answer's rows go back in as they are, and fill a typed prop.
    const next = try render.ask("next", .{
        .rows = @as([]const Row, &.{.{
            .id = "a",
            .tags = &.{"x"},
        }}),
    });
    const again = try render.ask("next", .{
        .rows = next,
    });
    const typed = try runtime.value_into([]const Row, arena, again);

    try std.testing.expectEqual(3, typed[0].count);
    try std.testing.expectEqualStrings("x", typed[0].tags[0]);
    try std.testing.expectEqual(null, typed[0].note);
    try std.testing.expectEqual(0, render.runner.json_written);
}

test "the page's own JSON is written once each, and a render with no program says so" {
    var render: TestRender = undefined;
    try render.init();
    defer render.deinit();

    try std.testing.expectEqualStrings(
        "[1,null,null,null,{\"at\":\"1970-01-01T00:00:00.000Z\",\"in\":[2.5]},null,\"x\"]",
        try render.json(try render.ask("rows", .{})),
    );
    try std.testing.expectEqual(1, render.runner.json_written);
    try std.testing.expectError(error.JavaScript, render.json(try render.ask("cycle", .{})));

    const arena = render.arena_state.allocator();
    const empty = try Runner.create(arena, "");
    defer empty.deinit();
    const held = runtime.instance(.{}, .{});

    try std.testing.expectError(
        error.NoExpressions,
        runtime.evaluate(&empty.expressions, arena, "Cases", "label", held, .{}),
    );
}

test "what a call makes is freed with it, but for the lists and objects it answered" {
    var render: TestRender = undefined;
    try render.init();
    defer render.deinit();

    const vm = render.runner.vm.?;
    var counts: [2]api.JSMemoryUsage = undefined;

    for (&counts) |*count| {
        for (0..64) |_| {
            _ = try render.ask("owner", .{
                .value = .{
                    .list = @as([]const u32, &.{ 1, 2 }),
                    .text = @as([]const u8, "a text of its own"),
                },
            });
            _ = try render.ask("date", .{});
            try std.testing.expectError(error.JavaScript, render.ask("thrown", .{}));
            try std.testing.expectError(error.InvalidText, render.ask("half_pair", .{}));
        }

        // The instances each call made are the render's own, freed here as its end does.
        for (render.runner.kept.items) |value| {
            vm.free(value);
        }

        render.runner.kept.clearRetainingCapacity();
        api.JS_RunGC(vm.runtime);
        api.JS_ComputeMemoryUsage(vm.runtime, count);
    }

    try std.testing.expectEqual(counts[0].obj_count, counts[1].obj_count);
    try std.testing.expectEqual(counts[0].str_count, counts[1].str_count);
}

test "a full heap is out of memory, and what was made is freed" {
    var render: TestRender = undefined;
    try render.init();
    defer render.deinit();

    const arena = render.arena_state.allocator();

    _ = try render.ask("label", .{});
    api.JS_SetMemoryLimit(render.runner.vm.?.runtime, 1);

    const long: []const u8 = try arena.alloc(u8, 64 << 10);

    @memset(@constCast(long), 'a');
    try std.testing.expectError(error.OutOfMemory, render.ask("same", .{
        .value = long,
    }));
    api.JS_SetMemoryLimit(render.runner.vm.?.runtime, engine.memory_bytes_max);
    try std.testing.expectEqual(long.len, (try render.ask("same", .{
        .value = long,
    })).string.len);
}
