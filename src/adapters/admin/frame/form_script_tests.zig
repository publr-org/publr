//! The script of a plugin's settings page and of the Set up flow
//! (`ui/components/OperationForm.ptsx`, `PluginSetupFlow.ptsx`), as the admin serves it, run
//! without a browser: what a number typed is sent as, and when it is refused.
const std = @import("std");
const engine = @import("../../../template/javascript/vm.zig");

const stores_js = @embedFile("admin_stores_js");

/// As much of PublrJS as the scripts read when something is typed and saved. `typed` answers
/// what was sent, or what the page says is wrong.
const around =
    \\const made = {};
    \\const Publr = {
    \\  reactive: (value) => value,
    \\  effect: () => {},
    \\  ref: () => ({ current: null }),
    \\  dt: (_, text, values = {}) => text.replace(/\{(\w+)\}/g, (_, name) => values[name]),
    \\  createModuleStore: (name, make) => { made[name] = make({ props: { steps: [] } }); },
    \\};
    \\class Refused {}
    \\let sent = "nothing";
    \\const call = () => (input) => { sent = JSON.stringify(input); };
    \\const send = (_, input) => { sent = JSON.stringify(input); return Promise.resolve({}); };
    \\const field = (kind, more) => ({
    \\  name: "n", label: "Days", kind, value: "", columns: [], rows: [],
    \\  places: 0, least: "", most: "", clears: false, ...more,
    \\});
    \\const type = (actions, name, value) =>
    \\  actions.typed({}, { event: { type: "input", target: { name, value } } });
    \\const on_page = (one, value, name = "n") => {
    \\  const { state, actions } = made["operation-form"];
    \\  sent = "nothing";
    \\  state.fields = [one];
    \\  state.problems = {};
    \\  type(actions, name, value);
    \\  actions.save({}, { event: {} });
    \\  return sent === "nothing" ? `${state.refused}: ${state.problems.n}` : sent;
    \\};
    \\const in_row = (one, value) => {
    \\  const cells = [{ kind: one.kind, value: "1" }];
    \\  return on_page(field("rows", { columns: [one], rows: [{ cells }] }), value, "n[0][0]");
    \\};
    \\// Every name the view reads is in the script: each expression, run.
    \\const unknown_names = (store) => {
    \\  const [one, row] = [field("number"), { cells: [] }];
    \\  const props = {
    \\    field: one, cell: one, choice: one, step: one, row, at: 0, place: 0, index: 0,
    \\  };
    \\  return Object.values(made[store].expressions).flatMap((run) => {
    \\    try {
    \\      run(props);
    \\    } catch (error) {
    \\      if (error instanceof ReferenceError) return [error.message];
    \\    }
    \\    return [];
    \\  }).join(", ");
    \\};
    \\const in_setup = (one, value) => {
    \\  const { state, actions } = made["plugin-setup-flow"];
    \\  sent = "nothing";
    \\  state.steps = [{ key: "a.1", save: "a.save", kept: "{}", fields: [one] }];
    \\  type(actions, "0:n", value);
    \\  actions.next({}, { event: {} });
    \\  return sent === "nothing" ? state.problem : sent;
    \\};
;

/// The part of the admin's script named `name`, up to the next one.
fn script_of(comptime name: []const u8) []const u8 {
    const named = "\n// " ++ name ++ "\n";
    const start = std.mem.indexOf(u8, stores_js, named).? + named.len;
    const end = std.mem.indexOfPos(u8, stores_js, start, "\n// ") orelse stores_js.len;

    std.debug.assert(end > start);

    return stores_js[start..end];
}

test "a number is sent as it is typed, and refused at its field when it is none" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();

    var vm = try engine.VM.init(arena_state.allocator());
    defer vm.deinit();

    vm.free(try vm.eval(around, "around.js"));
    vm.free(try vm.eval(script_of("NumberInput"), "numbers.js"));
    vm.free(try vm.eval(script_of("OperationForm"), "form.js"));
    vm.free(try vm.eval(script_of("PluginSetupFlow"), "setup.js"));

    const byte = "field('integer', { least: '0', most: '255' })";
    const cases = [_][2][]const u8{
        .{ "unknown_names('operation-form')", "" },
        .{ "unknown_names('plugin-setup-flow')", "" },
        .{ "on_page(field('number'), '2.5')", "{\"n\":\"2.5\"}" },
        .{ "on_page(field('number'), '2,5')", "true: A number, as 2.5." },
        .{ "on_page(field('integer'), ' 14 ')", "{\"n\":\"14\"}" },
        // Past what a script's number holds exactly.
        .{ "on_page(field('integer'), '9007199254740993')", "{\"n\":\"9007199254740993\"}" },
        .{ "on_page(field('integer'), '2.5')", "true: A whole number." },
        .{ "on_page(field('integer'), '')", "true: A whole number." },
        .{ "on_page(field('integer', { clears: true }), '')", "{\"n\":null}" },
        .{ "on_page(" ++ byte ++ ", '256')", "true: A whole number from 0 to 255." },
        .{ "on_page(" ++ byte ++ ", '-1')", "true: A whole number from 0 to 255." },
        .{
            "on_page(field('decimal', { places: 2 }), '0.255')",
            "true: A number with up to 2 decimal places, as 0.25.",
        },
        .{
            "in_row(field('number', { name: 'd' }), '2.5')",
            "{\"n\":[{\"d\":\"2.5\"}]}",
        },
        .{
            "in_row(field('integer', { name: 'd' }), '2.5')",
            "true: Row 1, Days: A whole number.",
        },
        // A record picked by its id, or none.
        .{ "on_page(field('string', { clears: true }), '')", "{\"n\":null}" },
        .{ "on_page(field('string'), '')", "{\"n\":\"\"}" },
        .{ "in_setup(field('number'), '2.5')", "{\"n\":\"2.5\"}" },
        .{ "in_setup(field('integer'), '2.5')", "A whole number." },
    };

    for (cases) |case| {
        const said = vm.eval(case[0], "test.js") catch |err| {
            std.debug.print("{s}: {s}\n", .{ case[0], vm.failure });

            return err;
        };
        defer vm.free(said);

        try std.testing.expectEqualStrings(case[1], try vm.text(said));
    }
}
