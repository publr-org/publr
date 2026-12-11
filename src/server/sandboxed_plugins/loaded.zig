//! One installed plugin as the host holds it: its module, its manifest, what it is granted,
//! and, once something calls it, its instance. While a request is open on the host
//! (`request.zig`) the instance serves every call into the plugin and is dropped when the
//! request ends: it never serves two requests. Outside a request it lasts one outermost call.
//! A trap, an exhausted budget or its memory full spoils it: it takes no further call, and the
//! next one gets a fresh instance.
const std = @import("std");
const wasm = @import("publr_wasm");
const model = @import("../../model.zig");
const sdk = @import("../../sdk.zig");
const json = @import("../../lib/json.zig");
const store = @import("../../store.zig");

const sandboxed_plugin = model.sandboxed_plugin;
const described_module = @import("described.zig");
const wire = @import("../../sdk/plugin/wire.zig");
const counted_module = @import("counted.zig");

/// Instructions the fast interpreter runs in a millisecond: about 490,000 on an M-series core
/// in a release build (a tight loop), rounded down. What turns a CPU limit into the budget
/// WAMR enforces; a debug build runs about eight times slower against the same budget.
pub const instructions_per_ms: u32 = 400_000;
pub const stack_bytes: u32 = 64 << 10;
/// Requests open at once on one host: an HTTP request, the top-level call inside it and the
/// calls a hook of that one makes on a context of its own.
pub const requests_open_max: u32 = 1 << 16;

pub const Loaded = struct {
    arena_state: std.heap.ArenaAllocator,
    gpa: std.mem.Allocator,
    bytes: []u8,
    manifest: sandboxed_plugin.Manifest,
    /// Its module, compiled from `bytes` the first time an instance is made: a command
    /// that never calls the plugin never compiles it.
    module: ?wasm.Module = null,
    runtime: *wasm.Runtime,
    instance: ?wasm.Instance = null,
    result_offset: u32 = 0,
    /// Calls running on the instance now: more than one while a call nests (the plugin's
    /// write runs its own hook).
    running: u32 = 0,
    /// A call on the instance trapped, ran out of its budget or filled its memory: what it
    /// holds is not trusted again. No call enters it; the outermost call's end drops it.
    spoiled: bool = false,
    /// How many calls entered the plugin's module since it was loaded.
    entered: u64 = 0,
    /// What it cost in the request open on the host now (`counted.zig`).
    counted: counted_module.Plugin = .{},
    /// The largest of its SDK collections in the request, as it told (`publr_held`).
    largest: counted_module.Largest = .{},
    /// How many requests are open on the host (`Host.requests`); null for a plugin loaded
    /// apart from one, whose instance lasts one outermost call.
    requests: ?*const u32 = null,
    /// How it lays out each entry's envelope, read from the module once (`shaped_entry.zig`).
    described: []?described_module.Described = &.{},
    granted: []const []const u8,
    /// The permissions it holds now, each with its flags as an administrator left them.
    held: []const model.permission.Held,
    own_types: []const []const u8,
    limits: sandboxed_plugin.Effective,
    /// Given to this server alone (`serve --plugin`): its records live in this memory.
    transient: ?*@import("transient.zig").Transient = null,

    /// What a plugin loads from: an installed one's stored row, or one given to this server
    /// alone, what it is granted already values (`Given`).
    pub const From = union(enum) {
        stored: store.sandboxed_plugins.Row,
        given: Given,

        pub fn name(from: From) []const u8 {
            const named = switch (from) {
                .stored => |row| row.name,
                .given => |given| given.name,
            };

            std.debug.assert(named.len <= sandboxed_plugin.name_len_max);

            return named;
        }

        /// Its manifest, JSON: as stored, or as its module carries it.
        pub fn manifest(from: From) []const u8 {
            const text = switch (from) {
                .stored => |row| row.manifest,
                .given => |given| given.manifest,
            };

            std.debug.assert(text.len > 0);

            return text;
        }
    };

    /// A plugin not stored (`transient.zig`): what it is granted as values, which outlive it.
    pub const Given = struct {
        name: []const u8,
        manifest: []const u8,
        granted: []const []const u8,
        grants: []const model.permission.Held,
    };

    /// Loads a plugin and its module. `bytes` become the plugin's; on error, freed.
    pub fn init(
        loaded: *Loaded,
        gpa: std.mem.Allocator,
        runtime: *wasm.Runtime,
        from: From,
        bytes: []u8,
    ) !void {
        std.debug.assert(from.name().len > 0);
        std.debug.assert(bytes.len > 0);

        loaded.* = .{
            .arena_state = std.heap.ArenaAllocator.init(gpa),
            .gpa = gpa,
            .bytes = bytes,
            .manifest = undefined,
            .runtime = runtime,
            .granted = &.{},
            .held = &.{},
            .own_types = &.{},
            .limits = sandboxed_plugin.limits_default,
        };
        errdefer loaded.arena_state.deinit();
        errdefer gpa.free(bytes);

        const arena = loaded.arena_state.allocator();
        const options: std.json.ParseOptions = .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
        };
        const manifest_text = try arena.dupe(u8, from.manifest());

        // The manifest, stored in the plugin's `sandboxed_plugins` row or in its module file.
        // JSON at the edge: the manifest as stored or as the module carries it.
        loaded.manifest = try json.parse(sandboxed_plugin.Manifest, arena, manifest_text, options);
        try sandboxed_plugin.resolve_shapes(arena, &loaded.manifest);

        if (model.connections.declared_problem(loaded.manifest.secrets)) |wrong| {
            std.log.err("plugin {s}: {s}", .{ from.name(), wrong });

            return error.InvalidManifest;
        }

        const given = switch (from) {
            .stored => |row| try granted_of(arena, row),
            .given => |values| values,
        };

        loaded.granted = given.granted;
        loaded.held = try sandboxed_plugin.held_now(
            arena,
            loaded.manifest.permissions,
            loaded.granted,
            given.grants,
        );
        loaded.limits = sandboxed_plugin.effective_limits(loaded.manifest.limits, loaded.granted);
        loaded.own_types = try own_types_of(arena, &loaded.manifest);
    }

    /// What a stored row says was granted, read in `arena`.
    fn granted_of(arena: std.mem.Allocator, row: store.sandboxed_plugins.Row) !Given {
        const options: std.json.ParseOptions = .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
        };

        std.debug.assert(row.name.len > 0);

        return .{
            .name = row.name,
            .manifest = row.manifest,
            // JSON at the edge: what was granted, stored in the plugin's row.
            .granted = try json.parse([]const []const u8, arena, row.granted, options),
            // JSON at the edge: the grants held, stored in the plugin's row.
            .grants = try json.parse([]const model.permission.Held, arena, row.grants, options),
        };
    }

    pub fn deinit(loaded: *Loaded) void {
        std.debug.assert(loaded.bytes.len > 0);
        std.debug.assert(loaded.manifest.name.len > 0);

        loaded.drop_instance();

        if (loaded.module) |*module| {
            module.unload();
        }

        loaded.gpa.free(loaded.bytes);
        loaded.arena_state.deinit();
    }

    pub fn name(loaded: *const Loaded) []const u8 {
        std.debug.assert(loaded.manifest.name.len > 0);
        std.debug.assert(loaded.manifest.name.len <= sandboxed_plugin.name_len_max);

        return loaded.manifest.name;
    }

    pub fn holds(loaded: *const Loaded, key: []const u8) bool {
        std.debug.assert(key.len > 0);
        std.debug.assert(loaded.granted.len <= sandboxed_plugin.requests_max);

        return model.permission.contains(loaded.granted, key);
    }

    /// The instance, made on first use and again after one was dropped.
    pub fn ensure_instance(loaded: *Loaded) !*wasm.Instance {
        std.debug.assert(loaded.limits.memory_mib > 0);
        std.debug.assert(loaded.bytes.len > 0);

        if (loaded.instance) |*instance| {
            return instance;
        }

        var problem: wasm.Problem = .{};

        if (loaded.module == null) {
            loaded.module = wasm.Module.load(loaded.runtime, loaded.bytes, &problem) catch |err| {
                std.log.err("plugin {s}: {s}", .{ loaded.name(), problem.text() });
                return err;
            };
        }

        var instance = wasm.Instance.init(
            &loaded.module.?,
            loaded.limits.memory_mib * 16,
            &problem,
            .{
                .stack_bytes = stack_bytes,
            },
        ) catch |err| {
            std.log.err("plugin {s}: {s}", .{ loaded.name(), problem.text() });
            return err;
        };
        errdefer instance.deinit();

        const offset = try instance.call(
            "publr_alloc",
            &.{wire.result_bytes},
            100_000,
            &problem,
            .{},
        );

        if (offset == 0) {
            return error.OutOfMemory;
        }

        loaded.instance = instance;
        loaded.result_offset = offset;
        loaded.counted.instances += 1;

        return &loaded.instance.?;
    }

    /// A call begins on the instance.
    pub fn enter(loaded: *Loaded) void {
        std.debug.assert(loaded.bytes.len > 0);
        std.debug.assert(loaded.running < std.math.maxInt(u32));

        loaded.running += 1;
        loaded.entered += 1;
        loaded.counted.invocations += 1;
    }

    /// A call ends. Inside a request the instance stays for the plugin's next call, each
    /// call's own memory given back by the plugin as it returned; a spoiled one, and any
    /// outside a request, is dropped with the outermost call.
    pub fn leave(loaded: *Loaded) void {
        std.debug.assert(loaded.running > 0);
        std.debug.assert(loaded.bytes.len > 0);

        loaded.running -= 1;

        if (loaded.running == 0 and (loaded.spoiled or !loaded.in_request())) {
            loaded.drop_instance();
        }
    }

    /// Whether a request is open on the host: only then an instance outlasts a call.
    pub fn in_request(loaded: *const Loaded) bool {
        std.debug.assert(loaded.bytes.len > 0);

        const open = loaded.requests orelse return false;

        std.debug.assert(open.* <= requests_open_max);

        return open.* > 0;
    }

    /// The call running on the instance ended in a way that leaves its memory untrusted.
    pub fn spoil(loaded: *Loaded) void {
        std.debug.assert(loaded.running > 0);
        std.debug.assert(loaded.bytes.len > 0);

        loaded.spoiled = true;
    }

    pub fn drop_instance(loaded: *Loaded) void {
        std.debug.assert(loaded.bytes.len > 0);
        // An instance a call still runs on is never freed under it.
        std.debug.assert(loaded.running == 0);

        if (loaded.instance) |*instance| {
            loaded.counted.instructions += instance.instructions_used;
            loaded.counted.memory_pages = @max(
                loaded.counted.memory_pages,
                instance.memory_pages(),
            );
            instance.deinit();
        }

        loaded.instance = null;
        loaded.result_offset = 0;
        loaded.spoiled = false;

        std.debug.assert(loaded.instance == null);
    }

    /// The budget one call gets.
    pub fn instructions_max(loaded: *const Loaded) u31 {
        std.debug.assert(loaded.limits.cpu_ms > 0);
        std.debug.assert(instructions_per_ms > 0);

        const budget = @as(u64, loaded.limits.cpu_ms) * instructions_per_ms;

        return @intCast(@min(budget, std.math.maxInt(u31)));
    }
};

fn own_types_of(
    arena: std.mem.Allocator,
    manifest: *const sandboxed_plugin.Manifest,
) ![]const []const u8 {
    std.debug.assert(manifest.name.len > 0);
    std.debug.assert(manifest.content_types.len <= 64);

    const types = manifest.content_types;
    const taxonomies = manifest.taxonomies;
    const handles = try arena.alloc([]const u8, types.len + taxonomies.len);

    // Its taxonomies are its own as its types are: their terms need no permission.
    for (types, handles[0..types.len]) |def, *handle| {
        handle.* = def.handle;
    }

    for (taxonomies, handles[types.len..]) |def, *handle| {
        handle.* = def.handle;
    }

    return handles;
}
