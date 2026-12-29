const std = @import("std");
const db = @import("lib/db.zig");
const auth = @import("lib/auth.zig");
const deps = @import("lib/deps.zig");
const registry = @import("server/registry.zig");
const sdk = @import("sdk.zig");
const builtin = @import("builtin");
const files = @import("lib/files.zig");
const hold = @import("lib/hold.zig");
const reserved = @import("server/reserved.zig");
const sealed_bodies = @import("server/sealed_bodies.zig");

pub const sandboxed_plugins = @import("server/sandboxed_plugins.zig");
const SandboxHost = sandboxed_plugins.Host;
const counted = @import("server/sandboxed_plugins/counted.zig");
/// The browser build's side of its service worker (`server/wasm.zig`), tested natively.
pub const browser_heads = @import("server/wasm/heads.zig");
const PluginStates = @import("server/plugin_states.zig").States;
const Languages = @import("server/languages.zig").Languages;
pub const gate = if (builtin.os.tag == .wasi) void else @import("server/gate.zig");

pub const db_heap_bytes: u32 = 64 << 20;
pub const request_arena_bytes: u32 = @import("model/limits.zig").request_arena_bytes;

pub const Server = struct {
    gpa: std.mem.Allocator,
    heap: []align(8) u8,
    runtime: db.Runtime,
    connection: db.Db,
    auth: auth.State,
    index: deps.Index,
    sandboxed_plugins: SandboxHost,
    /// Every compiled-in plugin's `State`.
    plugin_states: PluginStates,
    /// The media library's folder, beside the database.
    media: files.Disk,
    /// The working memory every request's loops share (`sdk/scratch.zig`), made here once:
    /// requests run one at a time, and each loop gives back what it took.
    scratch_buffer: []u8,
    scratch: sdk.Scratch,
    /// Nested installed calls' working memory, made here once as the loops' is.
    call_scratch_buffer: []u8,
    call_scratch: sdk.Scratch,
    /// Compiled-in plugins' working memory (`sdk/plugin_memory.zig`), made here once.
    plugin_buffer: sdk.plugin_memory.Buffer,
    plugin_memory: sdk.plugin_memory.Memory,
    /// The readers that open a vault's files as they are sent (`server/sealed_bodies.zig`),
    /// made here once.
    sealed_bodies_buffer: []u8,
    sealed_bodies: sealed_bodies.Pool,
    definitions: sdk.DefinitionCache,
    /// The admin's languages: a catalogue per language the plugins translate it into.
    languages: Languages,
    /// The rate limits every request's calls count against (`sdk/limits.zig`).
    limits: sdk.limits.Limits,
    /// What this process goes through to write, so the site can be held; null where its
    /// files cannot be locked, and no site can be.
    latch: ?hold.Latch,

    /// The working memory every request shares, made once: the loops' scratch, the nested
    /// calls' and the compiled-in plugins' own.
    fn reserve_working(server: *Server, gpa: std.mem.Allocator, io: std.Io) !void {
        std.debug.assert(sdk.scratch.bytes_default > 0);
        std.debug.assert(sdk.plugin_memory.bytes % sdk.plugin_memory.page_bytes == 0);

        server.scratch_buffer = try reserved.reserve(gpa, .@"1", sdk.scratch.bytes_default);
        errdefer reserved.release(gpa, .@"1", server.scratch_buffer);

        server.scratch = .{
            .fixed = .init(server.scratch_buffer),
        };

        server.call_scratch_buffer = try reserved.reserve(gpa, .@"1", sdk.scratch.call_bytes);
        errdefer reserved.release(gpa, .@"1", server.call_scratch_buffer);

        server.call_scratch = .{
            .fixed = .init(server.call_scratch_buffer),
        };

        server.plugin_buffer = try reserved.reserve(
            gpa,
            sdk.plugin_memory.alignment,
            sdk.plugin_memory.bytes,
        );
        server.plugin_memory.init(server.plugin_buffer);
        errdefer reserved.release(gpa, sdk.plugin_memory.alignment, server.plugin_buffer);

        server.sealed_bodies_buffer = try reserved.reserve(gpa, .@"1", sealed_bodies.bytes);
        server.sealed_bodies.init(io, server.sealed_bodies_buffer);
    }

    fn release_working(server: *Server) void {
        std.debug.assert(server.scratch_buffer.len == sdk.scratch.bytes_default);
        std.debug.assert(server.plugin_buffer.len == sdk.plugin_memory.bytes);

        reserved.release(server.gpa, .@"1", server.scratch_buffer);
        reserved.release(server.gpa, .@"1", server.call_scratch_buffer);
        reserved.release(server.gpa, sdk.plugin_memory.alignment, server.plugin_buffer);
        reserved.release(server.gpa, .@"1", server.sealed_bodies_buffer);
    }

    pub fn init(server: *Server, process: std.process.Init, db_path: [:0]const u8) !void {
        std.debug.assert(db_path.len > 0);

        return server.init_with(process, db_path, .{});
    }

    pub const InitOptions = struct {
        /// Back the site up before an update; off for a copy made to be thrown away.
        backup: bool = true,
        /// Whether the process is one piece of work from here to its end, as a command is: the
        /// site is not held before it has ended. Off for one that goes on, which begins and
        /// ends each piece itself.
        whole: bool = true,
    };

    pub fn init_with(
        server: *Server,
        process: std.process.Init,
        db_path: [:0]const u8,
        options: InitOptions,
    ) !void {
        std.debug.assert(db_path.len > 0);
        std.debug.assert(db_heap_bytes >= db.heap_bytes_min);

        try ensure_parent_dir(process.io, db_path);

        // Opening a site writes to it: what this release brings, what its plugins declare.
        server.latch = if (builtin.os.tag == .wasi)
            null
        else
            try hold.Latch.begun(process.io, db_path);
        errdefer if (server.latch) |*latch| latch.close();

        server.gpa = process.gpa;
        server.heap = try reserve_heap(process.gpa);
        errdefer release_heap(process.gpa, server.heap);

        try server.reserve_working(process.gpa, process.io);
        errdefer server.release_working();
        server.definitions = .{};

        try server.languages.init(process.gpa);
        errdefer server.languages.deinit();

        server.runtime = try db.Runtime.init(.{
            .heap = server.heap,
            // SQLite's memory counted only for an operator reading the counters.
            .count_memory = counted.asked(process.environ_map.get(counted.variable)),
        });
        errdefer server.runtime.deinit();

        // A project's first database: Publr sets the project up (`starter.zig`).
        const first = builtin.os.tag != .wasi and !exists(process.io, db_path);

        server.connection = try db.open(&server.runtime, db_path);
        errdefer server.connection.close();

        // The dummy hash waits for the first sign-in (`operations/sign_in.zig` asks for it
        // first): a command that signs nobody in spends no hash on it.
        try server.auth.init(process.gpa, process.io, .{
            .dummy_on_first_use = true,
            // The browser build has one page, which a restart takes with it.
            .secret = if (builtin.os.tag == .wasi)
                null
            else
                @import("server/signing_key.zig").of(process.io, db_path),
        });
        errdefer server.auth.deinit();

        // Keyed like the sign-in throttle: from the same secret.
        server.limits = .{};
        @memcpy(&server.limits.secret, server.auth.secret[0..server.limits.secret.len]);

        try server.open_gate(process, db_path, options);

        if (first) {
            _ = try @import("server/starter.zig").set_up(process.io, process.arena.allocator());
        }

        server.index = try deps.Index.open(&server.connection, .{
            .quiet_ms = deps.quiet_ms,
        });

        try server.put_back_misplaced(process, db_path);

        server.media = try files.Disk.open(process.io, try sibling_dir(
            process.arena.allocator(),
            db_path,
            "media",
        ));
        errdefer server.media.close();

        try server.apply_declared_types(process);

        const plugins_dir = try sandboxed_plugins_dir(process.arena.allocator(), db_path);

        try server.sandboxed_plugins.init(process.gpa, process.io, plugins_dir);
        errdefer server.sandboxed_plugins.deinit();

        // Their translations join the catalogues each time they load.
        server.sandboxed_plugins.languages = &server.languages;
        server.sandboxed_plugins.counted.on = counted.asked(
            process.environ_map.get(counted.variable),
        );

        try server.sandboxed_plugins.load_all(&server.connection);

        // Definitions decoded once and kept from request to request while the schema stays.
        server.definitions.keep(process.gpa);
        errdefer server.definitions.deinit();

        server.definitions.lasting.db = &server.connection;
        server.sandboxed_plugins.definitions = &server.definitions;

        try server.plugin_states.init(.{
            .io = process.io,
            .gpa = process.gpa,
            .arena = process.arena.allocator(),
            .db_path = db_path,
            .runtime = &server.runtime,
        });

        if (!options.whole) {
            if (server.latch) |*latch| {
                latch.leave();
            }
        }

        std.debug.assert(server.runtime.open_count == 1);
    }

    /// The latch, for whoever serves this site.
    pub fn latched(server: *Server) ?*hold.Latch {
        return if (server.latch) |*latch| latch else null;
    }

    /// The database brought up to this release, or refused (`gate.zig`); the browser build
    /// has no files to back up, so its database is only brought up to date.
    fn open_gate(
        server: *Server,
        process: std.process.Init,
        db_path: [:0]const u8,
        options: InitOptions,
    ) !void {
        std.debug.assert(server.connection.transaction_depth == 0);
        std.debug.assert(db_path.len > 0);

        if (builtin.os.tag == .wasi) {
            try db.schema.apply(&server.connection);
            try registry.SDK.apply_schemas(&server.connection);
            return;
        }

        _ = try gate.open(
            &server.connection,
            process.io,
            process.gpa,
            &server.runtime,
            &server.auth,
            db_path,
            @import("publr/version.zig").version,
            sdk.context.wall_clock_ms(process.io),
            .{
                .backup = options.backup,
            },
        );
    }

    /// Files an earlier release's merge put where nothing looks (`server/misplaced.zig`), back
    /// in place before the library and the plugins read them.
    fn put_back_misplaced(
        server: *Server,
        process: std.process.Init,
        db_path: [:0]const u8,
    ) !void {
        std.debug.assert(server.connection.transaction_depth == 0);
        std.debug.assert(db_path.len > 0);

        if (builtin.os.tag == .wasi or db_path[0] == ':') {
            return;
        }

        const parent = std.fs.path.dirname(db_path) orelse ".";

        _ = @import("server/misplaced.zig").put_back(
            process.io,
            process.gpa,
            &server.connection,
            &server.index,
            if (parent.len == 0) "." else parent,
        ) catch |err| switch (err) {
            error.OutOfMemory => return err,
            // Dropped error: said; the site opens as it did before, and the next opening tries
            // again.
            else => std.log.warn("files a merge misplaced were not put back: {t}", .{err}),
        };
    }

    /// Where the media library's files are, for every context this server makes.
    pub fn files_of(server: *Server) files.Files {
        std.debug.assert(server.runtime.open_count == 1);
        std.debug.assert(server.connection.transaction_depth == 0);

        return .{
            .disk = &server.media,
        };
    }

    /// What every context this server makes carries: the installed plugins, or none.
    pub fn sandboxed(server: *Server) ?*const sdk.sandboxed_plugins.SandboxedPlugins {
        std.debug.assert(server.runtime.open_count == 1);
        std.debug.assert(server.sandboxed_plugins.heap.len >= sandboxed_plugins.heap_bytes);

        return server.sandboxed_plugins.sandboxed_plugins();
    }

    fn apply_declared_types(server: *Server, process: std.process.Init) !void {
        std.debug.assert(server.connection.transaction_depth == 0);
        std.debug.assert(request_arena_bytes > 0);

        var arena_state = std.heap.ArenaAllocator.init(process.gpa);
        defer arena_state.deinit();

        var ctx = sdk.Ctx.init(
            &server.connection,
            process.io,
            arena_state.allocator(),
            &server.auth,
            .system,
            .{
                .now_ms = sdk.context.wall_clock_ms(process.io),
            },
        );

        try registry.SDK.bootstrap(&ctx);
    }

    pub fn deinit(server: *Server) void {
        std.debug.assert(server.runtime.open_count == 1);
        std.debug.assert(server.connection.transaction_depth == 0);

        server.plugin_states.deinit();

        // The plugins this server was started with, held in memory for it alone.
        if (server.sandboxed_plugins.transient) |transient| {
            transient.close();
        }

        server.sandboxed_plugins.deinit();

        server.definitions.deinit();
        server.media.close();
        server.languages.deinit();
        server.release_working();
        server.auth.deinit();
        server.connection.close();
        server.runtime.deinit();
        release_heap(server.gpa, server.heap);

        if (server.latch) |*latch| {
            latch.close();
        }

        server.* = undefined;
    }
};

/// SQLite's heap, reserved but not written: the generic `alloc` fills new memory with
/// `undefined`, which safe builds write out, and 64 MiB would be resident from the first
/// second whatever the database needs. The raw path commits pages as SQLite touches them.
fn reserve_heap(gpa: std.mem.Allocator) error{OutOfMemory}![]align(8) u8 {
    std.debug.assert(db_heap_bytes >= db.heap_bytes_min);
    std.debug.assert(std.math.isPowerOfTwo(db_heap_bytes));

    const ptr = gpa.rawAlloc(db_heap_bytes, heap_alignment, @returnAddress()) orelse
        return error.OutOfMemory;

    return @alignCast(ptr[0..db_heap_bytes]);
}

fn release_heap(gpa: std.mem.Allocator, heap: []align(8) u8) void {
    std.debug.assert(heap.len == db_heap_bytes);
    std.debug.assert(db_heap_bytes > 0);

    gpa.rawFree(heap, heap_alignment, @returnAddress());
}

const heap_alignment: std.mem.Alignment = .@"8";

/// `plugins/` beside the database file.
fn sandboxed_plugins_dir(arena: std.mem.Allocator, db_path: []const u8) ![]const u8 {
    std.debug.assert(db_path.len > 0);

    return sibling_dir(arena, db_path, "plugins");
}

/// A folder beside the database: `data/publr.db` keeps its plugins in `data/plugins`.
fn sibling_dir(arena: std.mem.Allocator, db_path: []const u8, name: []const u8) ![]const u8 {
    std.debug.assert(db_path.len > 0);
    std.debug.assert(name.len > 0);

    const parent = std.fs.path.dirname(db_path) orelse ".";

    return std.fs.path.join(arena, &.{ if (parent.len == 0) "." else parent, name });
}

pub fn exists(io: std.Io, path: []const u8) bool {
    std.debug.assert(path.len > 0);

    std.Io.Dir.cwd().access(io, path, .{}) catch return false;

    return true;
}

fn ensure_parent_dir(io: std.Io, path: []const u8) !void {
    std.debug.assert(path.len > 0);

    const parent = std.fs.path.dirname(path) orelse return;

    if (parent.len == 0) {
        return;
    }

    std.debug.assert(parent.len < path.len);

    try std.Io.Dir.cwd().createDirPath(io, parent);
}

test {
    _ = sandboxed_plugins;

    if (builtin.os.tag != .wasi) {
        _ = browser_heads;
        _ = gate;
        _ = @import("server/find_queries.zig");
        _ = @import("server/misplaced.zig");
        _ = @import("server/edge_inputs.zig");
        _ = @import("server/mcp.zig");
        _ = sealed_bodies;
    }
}
