//! A program's QuickJS runtime, kept for as long as the program is loaded. Every render
//! gets a fresh context on it, so no page sees what another left behind, and none pays for
//! a runtime of its own. The program owns it; one thread uses it at a time.
const std = @import("std");
const vm_module = @import("vm.zig");
const api = vm_module.api;
const VM = vm_module.VM;

pub const Engine = struct {
    runtime: *api.JSRuntime,
    /// `runtime.js` as bytecode, compiled once and read into every context.
    prelude: []const u8,
    gpa: std.mem.Allocator,

    pub fn init(gpa: std.mem.Allocator) error{OutOfMemory}!Engine {
        std.debug.assert(vm_module.memory_bytes_max > vm_module.stack_bytes_max);

        const runtime = api.JS_NewRuntime() orelse return error.OutOfMemory;
        errdefer api.JS_FreeRuntime(runtime);

        api.JS_SetMemoryLimit(runtime, vm_module.memory_bytes_max);
        api.JS_SetMaxStackSize(runtime, vm_module.stack_bytes_max);

        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        var vm = try VM.on_runtime(runtime, arena_state.allocator(), "");
        defer vm.deinit();

        // The prelude is Publr's own source: one that does not compile is a broken build.
        const compiled = vm.compile(vm_module.prelude_source, "publr:runtime") catch |err| {
            if (err == error.OutOfMemory) {
                return error.OutOfMemory;
            }

            @panic("runtime.js does not compile");
        };

        const prelude = try gpa.dupe(u8, compiled);

        std.debug.assert(prelude.len > 0);

        return .{
            .runtime = runtime,
            .prelude = prelude,
            .gpa = gpa,
        };
    }

    pub fn deinit(engine: *Engine) void {
        std.debug.assert(engine.prelude.len > 0);

        engine.gpa.free(engine.prelude);
        api.JS_FreeRuntime(engine.runtime);
        engine.* = undefined;
    }
};

test "renders on one engine start fresh: a global one leaves is gone for the next" {
    var engine = try Engine.init(std.testing.allocator);
    defer engine.deinit();

    for (0..3) |_| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var vm = try VM.on(&engine, arena.allocator());
        defer vm.deinit();

        try vm.start();

        const seen = try vm.eval("typeof globalThis.left", "first.publr");
        try std.testing.expectEqualStrings("undefined", try vm.text(seen));
        vm.free(seen);

        const left = try vm.eval("globalThis.left = 1; Array.prototype.x = 2;", "first.publr");
        vm.free(left);
    }
}

test "two contexts alive on one engine each keep their own guard" {
    var engine = try Engine.init(std.testing.allocator);
    defer engine.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var outer = try VM.on(&engine, arena.allocator());
    defer outer.deinit();

    try outer.start();

    {
        var inner = try VM.on(&engine, arena.allocator());
        defer inner.deinit();

        try inner.start();
        try std.testing.expectError(error.JavaScript, inner.eval("for (;;) {}", "inner.publr"));
        try std.testing.expect(inner.interrupts >= vm_module.interrupts_max);
    }

    outer.enter();
    try std.testing.expectError(error.JavaScript, outer.eval("for (;;) {}", "outer.publr"));
    try std.testing.expect(outer.interrupts >= vm_module.interrupts_max);
}
