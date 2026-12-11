const std = @import("std");
const core = @import("p");

const db = core.db;
const files = core.lib.files;
const routes = core.routes;
const auth = core.lib.auth;
const http = core.http;
const browser_apps = @import("wasm/apps.zig");
const SandboxHost = core.server.sandboxed_plugins.Host;

/// Where installed plugins' modules live: `plugins/` in the project's files, in OPFS.
const plugins_dir = "plugins";

const heap_bytes: u32 = 16 << 20;
const response_bytes_max: u32 = 8 << 20;
const arena_bytes: u32 = core.model.limits.request_arena_bytes;
/// What one allocation from the worker may hold: a request, or a file it hands over.
const allocation_bytes_max: u32 = files.bytes_max;
/// How many runs a request gets to name the files it needs, one at a time.
const needs_max: u32 = files.kept_elsewhere.attachments_max;
const allocations_max: u32 = 64;
/// The longest address the worker may serve Publr at (`https://publr.app/demo`).
const address_bytes_max: u32 = 256;

const page_bytes: u32 = 64 << 10;

/// A buffer kept for as long as Publr runs (SQLite's heap, the request arena, the scratch,
/// argon2's), grown onto memory by exactly its pages: the general allocator rounds a block
/// up to a power of two, which made a 16 MiB buffer cost 32 and pushed the module past what
/// an iPhone lets a service worker grow to. Never freed: memory never shrinks, and a module
/// started again after a failed start grows by them again.
fn grown(bytes: u32) error{OutOfMemory}![]align(page_bytes) u8 {
    std.debug.assert(bytes > 0);

    const pages = std.math.divCeil(u32, bytes, page_bytes) catch unreachable;
    const before = @wasmMemoryGrow(0, pages);

    if (before < 0) {
        return error.OutOfMemory;
    }

    const start: [*]align(page_bytes) u8 = @ptrFromInt(@as(u32, @intCast(before)) * page_bytes);

    std.debug.assert(pages * page_bytes >= bytes);

    return start[0..bytes];
}

const State = struct {
    gpa: std.mem.Allocator,
    heap: []align(8) u8,
    runtime: db.Runtime,
    connection: db.Db,
    auth: auth.State,
    /// Where `auth` keeps its argon2 scratch: one grown buffer.
    auth_memory: std.heap.FixedBufferAllocator,
    project: routes.Project,
    app: http.App,
    io_backend: std.Io.Threaded,
    arena_buffer: []u8,
    /// The working memory every request's loops share, as `serve`'s server has it.
    scratch_buffer: []u8,
    scratch: core.sdk.Scratch,
    definitions: core.sdk.DefinitionCache,
    response: []u8,
    /// The last response's body, which the worker reads by pointer: it may be bytes.
    body: []const u8,
    allocations: [allocations_max]?[]u8,
    /// The media library's files, which the worker keeps in OPFS.
    deferred: files.Deferred,
    /// What the apps' pages read; it follows `connection` when a database is imported.
    index: core.lib.deps.Index,
    /// The project's apps, from its folder in OPFS or built into the module, rendered on
    /// request.
    apps: browser_apps.Host,
    /// The installed plugins, each run on the browser's own WebAssembly by the worker.
    plugins: SandboxHost,
    /// When the browser next looks at the jobs queued.
    jobs_clock: core.queued_jobs.Clock = .{},
    /// The address the worker serves Publr at; `project.base` and the router read its path.
    address_buffer: [address_bytes_max]u8,
};

// A wasm module is one instance behind a C ABI; the exports below are its only record points.
var state: ?*State = null;

const RequestJson = struct {
    method: []const u8,
    path: []const u8,
    query: []const u8 = "",
    headers: []const Header = &.{},
    body: []const u8 = "",

    const Header = struct {
        name: []const u8,
        value: []const u8,
    };
};

const ResponseJson = struct {
    status: u16,
    headers: []const RequestJson.Header,
    /// A file the request needs and the worker has not handed over: attach it, run again.
    need: ?Wanted = null,
    /// What to do in OPFS once the response is taken, in order; each one's bytes by index.
    effects: []const Effect = &.{},

    const Wanted = struct {
        area: []const u8,
        key: []const u8,
    };
    const Effect = struct {
        kind: []const u8,
        area: []const u8,
        key: []const u8,
        offset: u64,
    };
};

export fn publr_init() i32 {
    if (state != null) {
        return 0;
    }

    const gpa = std.heap.wasm_allocator;
    const instance = gpa.create(State) catch return 1;

    initialize(instance, gpa) catch |err| {
        gpa.destroy(instance);
        return switch (err) {
            error.Heap => 2,
            error.Runtime => 3,
            error.Database => 4,
            error.Arena => 5,
            error.Auth => 6,
            error.Bootstrap => 7,
            error.Apps => 8,
            error.Memory => 9,
            error.Plugins => 10,
        };
    };
    state = instance;
    return 0;
}

const InitError = error{ Heap, Runtime, Database, Arena, Auth, Bootstrap, Apps, Memory, Plugins };

fn initialize(instance: *State, gpa: std.mem.Allocator) InitError!void {
    comptime std.debug.assert(response_bytes_max < arena_bytes);

    instance.gpa = gpa;
    std.debug.assert(heap_bytes >= db.heap_bytes_min);
    instance.heap = grown(heap_bytes) catch return error.Heap;
    instance.runtime = db.Runtime.init(.{
        .heap = instance.heap,
    }) catch return error.Runtime;
    errdefer instance.runtime.deinit();
    instance.connection = db.open(&instance.runtime, ":memory:") catch return error.Database;
    errdefer instance.connection.close();
    db.schema.apply(&instance.connection) catch return error.Database;
    core.registry.SDK.apply_schemas(&instance.connection) catch return error.Database;
    instance.index = open_index(&instance.connection) catch return error.Database;
    instance.io_backend = std.Io.Threaded.init(gpa, .{});
    errdefer instance.io_backend.deinit();
    const argon_bytes = auth.password.scratch_bytes(auth.password.params_default);
    instance.auth_memory = .init(grown(argon_bytes) catch return error.Auth);
    instance.auth.init(instance.auth_memory.allocator(), instance.io_backend.io(), .{
        .dummy_on_first_use = true,
    }) catch {
        return error.Auth;
    };
    errdefer instance.auth.deinit();
    instance.project = .{
        .connection = &instance.connection,
        .auth = &instance.auth,
        .io = instance.io_backend.io(),
    };
    // Only a cap here (nothing is set aside for it): a media file served whole, such as a
    // block's image the editor's canvas loads, within the request arena it is read into.
    instance.app = http.App.offline(.{
        .response_bytes_max = response_bytes_max,
    });
    instance.app.user_data = &instance.project;
    instance.arena_buffer = grown(arena_bytes) catch return error.Arena;
    instance.scratch_buffer = grown(core.sdk.scratch.bytes_default) catch return error.Arena;
    instance.scratch = .{
        .fixed = .init(instance.scratch_buffer),
    };
    instance.project.scratch = &instance.scratch;
    instance.definitions = .{};
    instance.project.definitions = &instance.definitions;
    instance.response = &.{};
    instance.body = &.{};
    instance.allocations = @splat(null);
    instance.jobs_clock = .{};
    instance.deferred = files.Deferred.init(gpa);
    instance.project.files = .{
        .deferred = &instance.deferred,
    };
    routes.register(instance.app.router());
    apply_declared_types(instance) catch |err| {
        return if (err == error.OutOfMemory) error.Memory else error.Bootstrap;
    };
    instance.plugins.init(gpa, instance.io_backend.io(), plugins_dir) catch {
        return error.Plugins;
    };
    errdefer instance.plugins.deinit();
    // Nothing is loaded yet: the database is empty until the worker imports this browser's
    // own (`publr_import`), and loading sweeps away every module no row names.
    instance.project.sandboxed_plugins = instance.plugins.sandboxed_plugins();
    // As `serve` does: apps that will not open answer 503, saying why, and the admin stays up.
    open_apps(instance) catch |err| {
        if (err == error.OutOfMemory) {
            return error.Memory;
        }

        instance.project.apps_failed = true;
        instance.project.apps_reason = instance.apps.failure(err);
    };
    std.debug.assert(instance.app.routes.routes_len > 0);
    std.debug.assert(instance.runtime.open_count == 1);
}

/// The address the worker serves Publr at (its scope, without the trailing slash:
/// `https://publr.app/demo`): the router takes its path off every request, and every address
/// Publr sends back, the apps' links included, carries it.
export fn publr_address(ptr: [*]const u8, len: u32) i32 {
    const instance = state orelse return 1;

    if (len == 0 or len > address_bytes_max or ptr[len - 1] == '/') {
        return 2;
    }

    const address = instance.address_buffer[0..len];

    @memcpy(address, ptr[0..len]);

    const base = core.model.app.path_of(address);

    instance.project.base = base;
    instance.app.path_base = base;
    instance.apps.serve_at(address);

    std.debug.assert(instance.project.base.len < len);
    std.debug.assert(base.len == 0 or base[0] == '/');

    return 0;
}

export fn publr_deinit() void {
    const instance = state orelse return;
    state = null;

    for (instance.allocations) |allocation| {
        if (allocation) |bytes| instance.gpa.free(bytes);
    }

    instance.apps.close();
    instance.plugins.deinit();
    instance.deferred.deinit();
    instance.gpa.free(instance.response);
    instance.auth.deinit();
    instance.io_backend.deinit();
    instance.connection.close();
    instance.runtime.deinit();
    instance.gpa.destroy(instance);
}

export fn publr_alloc(len: u32) ?[*]u8 {
    const instance = state orelse return null;

    if (len == 0 or len > allocation_bytes_max) {
        return null;
    }

    for (&instance.allocations) |*slot| {
        if (slot.* != null) continue;
        const bytes = instance.gpa.alloc(u8, len) catch return null;
        slot.* = bytes;
        return bytes.ptr;
    }

    return null;
}

export fn publr_free(ptr: [*]u8, len: u32) void {
    const instance = state orelse return;

    for (&instance.allocations) |*slot| {
        const bytes = slot.* orelse continue;
        if (bytes.ptr == ptr and bytes.len == len) {
            instance.gpa.free(bytes);
            slot.* = null;
            return;
        }
    }
}

/// Validate C ABI pointers against allocations we own before constructing a slice.
fn owns(instance: *const State, ptr: [*]const u8, len: u32) bool {
    std.debug.assert(instance.runtime.open_count == 1);

    if (len == 0 or len > allocation_bytes_max) {
        return false;
    }

    for (instance.allocations) |allocation| {
        const bytes = allocation orelse continue;
        if (bytes.ptr == ptr and len <= bytes.len) return true;
    }

    return false;
}

/// One request: its head as JSON at `ptr`, its body's bytes as they are at `body_ptr`
/// (`body_len` 0 for none), both from `publr_alloc`.
export fn publr_request(ptr: [*]const u8, len: u32, body_ptr: [*]const u8, body_len: u32) i32 {
    const instance = state orelse return 1;

    if (!owns(instance, ptr, len)) {
        return 2;
    }

    if (body_len > 0 and !owns(instance, body_ptr, body_len)) {
        return 2;
    }

    var arena_state = std.heap.FixedBufferAllocator.init(instance.arena_buffer);
    const arena = arena_state.allocator();

    const json_in = ptr[0..len];
    // JSON at the edge: the request head the browser's JavaScript hands this wasm build.
    const parsed = core.lib.json.parse(RequestJson, arena, json_in, .{}) catch return 3;
    var head = build_request(parsed) catch return 4;

    const body = if (body_len > 0) body_ptr[0..body_len] else parsed.body;

    head.content_length = body.len;

    var request: http.Request = .{
        .inner = &head,
        .body = body,
    };

    instance.deferred.begin();

    var response = instance.app.handle(arena, &request);

    response.set_header("X-Publr-Runtime", "wasm") catch return 5;

    const effects = effects_of(arena, instance.deferred.done()) catch return 6;
    var envelope: ResponseJson = .{
        .status = response.status.code(),
        .headers = @ptrCast(response.headers[0..response.headers_len]),
        .effects = effects,
    };

    if (instance.deferred.needed) |*wanted| {
        envelope.need = .{
            .area = @tagName(wanted.area),
            .key = wanted.key(),
        };
        envelope.effects = &.{};
    }

    // JSON at the edge: the response head handed back to the browser's JavaScript.
    const json = std.json.Stringify.valueAlloc(instance.gpa, envelope, .{}) catch return 6;

    if (instance.response.len > 0) {
        instance.gpa.free(instance.response);
    }

    instance.response = json;
    instance.body = response.body;

    std.debug.assert(instance.response.len > 0);
    std.debug.assert(instance.connection.transaction_depth == 0);

    return 0;
}

fn effects_of(
    arena: std.mem.Allocator,
    done: []const files.kept_elsewhere.Effect,
) error{OutOfMemory}![]const ResponseJson.Effect {
    std.debug.assert(done.len <= files.kept_elsewhere.effects_max);
    std.debug.assert(needs_max > 0);

    const out = try arena.alloc(ResponseJson.Effect, done.len);

    for (done, out) |effect, *entry| {
        entry.* = .{
            .kind = @tagName(effect.kind),
            .area = @tagName(effect.area),
            .key = effect.key,
            .offset = effect.offset,
        };
    }

    return out;
}

/// The last response's body, bytes as they are: an image as much as a page.
export fn publr_body_ptr() [*]const u8 {
    const instance = state orelse return @ptrFromInt(8);
    return if (instance.body.len > 0) instance.body.ptr else @ptrFromInt(8);
}

export fn publr_body_len() u32 {
    const instance = state orelse return 0;
    return @intCast(instance.body.len);
}

/// The bytes of the last response's effect `index`: what a write or a piece writes.
export fn publr_effect_ptr(index: u32) [*]const u8 {
    const instance = state orelse return @ptrFromInt(8);
    const done = instance.deferred.done();

    if (index >= done.len or done[index].bytes.len == 0) {
        return @ptrFromInt(8);
    }

    return done[index].bytes.ptr;
}

export fn publr_effect_len(index: u32) u32 {
    const instance = state orelse return 0;
    const done = instance.deferred.done();

    return if (index < done.len) @intCast(done[index].bytes.len) else 0;
}

/// Hands over a file the last response needed: `area` is 0 for files, 1 for uploads under
/// way; the bytes come from `publr_alloc` and are the module's from now on.
export fn publr_attach(area: u32, key_ptr: [*]const u8, key_len: u32, ptr: [*]u8, len: u32) i32 {
    const instance = state orelse return 1;

    if (area > @backingInt(files.Area.incoming) or !owns(instance, key_ptr, key_len)) {
        return 2;
    }

    const bytes = take(instance, ptr, len) orelse return 3;
    const key = key_ptr[0..key_len];

    instance.deferred.attach(@fromBackingInt(@intCast(area)), key, bytes) catch {
        instance.gpa.free(bytes);
        return 4;
    };

    return 0;
}

/// Once the worker has the response, its effects and its body: the files handed over go.
export fn publr_settle() void {
    const instance = state orelse return;

    instance.deferred.settle();
    instance.body = &.{};

    // The browser has no worker process: queued work runs once an answer is handed over,
    // never while a page waits for it.
    // The site's time, so a moved test clock runs due jobs here as `queue-run` does.
    const now_ms = instance.project.now_ms();

    core.queued_jobs.tick(&instance.project, instance.gpa, &instance.jobs_clock, now_ms);
}

/// An allocation the worker made, out of the table: its owner is whoever takes it.
fn take(instance: *State, ptr: [*]u8, len: u32) ?[]u8 {
    std.debug.assert(allocations_max > 0);

    if (len == 0 or len > allocation_bytes_max) {
        return null;
    }

    for (&instance.allocations) |*slot| {
        const bytes = slot.* orelse continue;

        if (bytes.ptr == ptr and bytes.len == len) {
            slot.* = null;
            return bytes;
        }
    }

    return null;
}

export fn publr_response_ptr() [*]const u8 {
    const instance = state orelse return @ptrFromInt(8);
    return instance.response.ptr;
}

export fn publr_response_len() u32 {
    const instance = state orelse return 0;
    return @intCast(instance.response.len);
}

export fn publr_export() i32 {
    const instance = state orelse return 1;

    var arena_state = std.heap.FixedBufferAllocator.init(instance.arena_buffer);
    const bytes = instance.connection.serialize(arena_state.allocator()) catch return 2;
    const copy = instance.gpa.dupe(u8, bytes) catch return 3;

    if (instance.response.len > 0) {
        instance.gpa.free(instance.response);
    }

    instance.response = copy;

    std.debug.assert(instance.response.len > 0);
    std.debug.assert(instance.connection.transaction_depth == 0);

    return 0;
}

export fn publr_import(ptr: [*]const u8, len: u32) i32 {
    const instance = state orelse return 1;

    if (!owns(instance, ptr, len)) {
        return 2;
    }

    var candidate = db.open(&instance.runtime, ":memory:") catch return 3;
    var accepted = false;
    defer if (!accepted) candidate.close();
    candidate.deserialize(ptr[0..len]) catch return 3;
    db.schema.apply(&candidate) catch return 4;
    core.registry.SDK.apply_schemas(&candidate) catch return 4;
    _ = open_index(&candidate) catch return 4;
    apply_types(instance, &candidate) catch return 7;
    instance.connection.close();
    instance.connection = candidate;
    accepted = true;
    // The plugins this database has installed, from their rows; one that will not load is
    // logged and left out, as `serve` does.
    instance.plugins.load_all(&instance.connection) catch |err| {
        std.log.err("plugins: not loaded: {t}", .{err});
    };

    std.debug.assert(instance.connection.transaction_depth == 0);

    return 0;
}

/// The dependency index's tables, which every record write records into, as the native
/// server opens them.
fn open_index(connection: *db.Db) !core.lib.deps.Index {
    std.debug.assert(connection.transaction_depth == 0);

    const deps = core.lib.deps;
    const index = try deps.Index.open(connection, .{
        .quiet_ms = deps.quiet_ms,
    });

    std.debug.assert(index.db == connection);

    return index;
}

/// The apps from the project's folder, or the module's own, reached by the `apps`
/// operations through the project like `serve`'s.
fn open_apps(instance: *State) !void {
    std.debug.assert(instance.project.apps.len == 0);

    instance.apps = .{
        .gpa = instance.gpa,
        .io = instance.io_backend.io(),
        .project = &instance.project,
        .index = &instance.index,
    };
    instance.project.apps_elsewhere = instance.apps.folder();
    try instance.apps.open();

    std.debug.assert(instance.project.apps_elsewhere != null);
}

fn apply_declared_types(instance: *State) !void {
    try apply_types(instance, &instance.connection);
}

fn apply_types(instance: *State, connection: *db.Db) !void {
    std.debug.assert(instance.connection.transaction_depth == 0);
    std.debug.assert(instance.arena_buffer.len == arena_bytes);

    var arena_state = std.heap.FixedBufferAllocator.init(instance.arena_buffer);
    var ctx = core.sdk.Ctx.init(
        connection,
        instance.io_backend.io(),
        arena_state.allocator(),
        &instance.auth,
        .system,
        .{
            .now_ms = core.sdk.context.wall_clock_ms(instance.io_backend.io()),
        },
    );

    try core.operations.media.bootstrap(&ctx);
    try core.operations.design.bootstrap(&ctx);
    try core.plugin.types.apply_all(&ctx);
    try core.registry.apply_declared_roles(&ctx);
}

fn build_request(parsed: RequestJson) !http.Head {
    if (parsed.path.len == 0 or parsed.path[0] != '/' or
        std.mem.indexOfAny(u8, parsed.path, " \r\n\x00") != null) return error.InvalidPath;

    var request: http.Head = .{
        .method = parse_method(parsed.method) orelse return error.UnknownMethod,
        .path = parsed.path,
        .query = parsed.query,
        .version = .http_1_1,
        .headers = undefined,
        .headers_len = 0,
        .content_length = parsed.body.len,
        .keep_alive = true,
        .head_len = 0,
    };

    if (parsed.headers.len > request.headers.len) {
        return error.TooManyHeaders;
    }

    for (parsed.headers) |header| {
        if (header.name.len == 0 or std.mem.indexOfAny(u8, header.name, " :\r\n\x00") != null or
            std.mem.indexOfAny(u8, header.value, "\r\n\x00") != null) return error.InvalidHeader;
        request.headers[request.headers_len] = .{
            .name = header.name,
            .value = header.value,
        };
        request.headers_len += 1;
    }

    std.debug.assert(request.headers_len == parsed.headers.len);
    std.debug.assert(request.path[0] == '/');

    return request;
}

fn parse_method(text: []const u8) ?http.Method {
    std.debug.assert(@typeInfo(http.Method).@"enum".field_names.len > 0);

    if (text.len == 0 or text.len > 16) {
        return null;
    }

    inline for (comptime std.meta.tags(http.Method)) |method| {
        if (std.ascii.eqlIgnoreCase(@tagName(method), text)) {
            return method;
        }
    }

    return null;
}
