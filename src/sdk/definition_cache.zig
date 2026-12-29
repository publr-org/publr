//! Definitions read once per request. A page that reads many records looks their type up
//! many times (each read checks it, lists it, resolves it); decoding the type each time
//! makes a request cost its records times its type's size. Here each type is decoded once
//! for the request and handed back after. Entries live in the request's arena, so the
//! cache answers only while that request runs (`begin` .. `end`) and only to contexts on
//! its arena or its scratch; every write forgets everything, so a type changed is read again.
const std = @import("std");
const Scratch = @import("scratch.zig").Scratch;

const entries_max: u32 = 64;
const key_len_max: u32 = 160;
/// Schema changes one request outlives keeping what it reads: each a generation's memory.
pub const retired_max: u32 = 16;

/// The site's schema generation: raised by the database on every write to a content type,
/// a field group or a taxonomy, whichever process makes it.
pub fn schema_generation(connection: *@import("../lib/db.zig").Db) !i64 {
    std.debug.assert(connection.transaction_depth <= 8);

    var select = try connection.prepare("SELECT n FROM schema_generation WHERE id = 1");
    defer select.finalize();

    if (!try select.step()) {
        return -1;
    }

    return select.read_int();
}

/// Work outside a request (a pass building pages, a build, queued work) read as one call on
/// `arena`, when no call runs already: the cache that began, to end when the work does. A
/// schema change while it runs then frees nothing it may still hold.
pub fn begun(cache: ?*DefinitionCache, arena: std.mem.Allocator) ?*DefinitionCache {
    const running = cache orelse return null;

    std.debug.assert(running.len <= entries_max);

    if (running.arena != null) {
        return null;
    }

    running.begin(arena);

    return running;
}

pub const DefinitionCache = struct {
    entries: [entries_max]Entry = undefined,
    len: u32 = 0,
    /// The arena of the request running; null between requests.
    arena: ?std.mem.Allocator = null,
    /// Definitions kept from one request to the next, in memory of their own, for a
    /// process that keeps a cache (`keep`): read again only when the site's schema changed
    /// (`schema_generation`, raised by the database itself on any definition's write).
    lasting: Lasting = .{},

    pub const Lasting = struct {
        memory: ?std.heap.ArenaAllocator = null,
        entries: [entries_max]Entry = undefined,
        len: u32 = 0,
        /// The schema's generation the entries were read at; -1 before the first.
        generation: i64 = -1,
        /// A write ran since the generation was read: read it again before answering.
        suspect: bool = false,
        /// The memory of generations the schema left while a request ran, which may still
        /// hold rows it read: given back when it ends. The new generation is kept in memory
        /// of its own meanwhile.
        retired: [retired_max]std.heap.ArenaAllocator = undefined,
        retired_len: u32 = 0,
        /// The schema changed more often than `retired` holds while a request ran: nothing
        /// more is kept until it ends.
        stale: bool = false,
        /// Something was decoded into the memory since it was last given back.
        used: bool = false,
        db: ?*@import("../lib/db.zig").Db = null,
    };

    /// Definitions are kept across requests, in memory `gpa` gives, until the schema changes.
    pub fn keep(cache: *DefinitionCache, gpa: std.mem.Allocator) void {
        std.debug.assert(cache.lasting.len == 0);

        std.debug.assert(cache.lasting.memory == null);

        cache.lasting.memory = .init(gpa);
    }

    /// The process stops: what was kept across requests is freed, and nothing is kept after.
    pub fn deinit(cache: *DefinitionCache) void {
        std.debug.assert(cache.arena == null);
        std.debug.assert(cache.lasting.len <= entries_max);

        if (cache.lasting.memory) |*memory| {
            memory.deinit();
        }

        cache.give_back_retired();
        cache.* = .{};
    }

    /// The memory a lasting definition is decoded into; null when none is kept.
    pub fn lasting_memory(cache: *DefinitionCache) ?std.mem.Allocator {
        std.debug.assert(cache.lasting.len <= entries_max);

        const memory = &(cache.lasting.memory orelse return null);

        if (cache.lasting.db == null or cache.lasting.stale) {
            return null;
        }

        cache.lasting.used = true;

        return memory.allocator();
    }

    /// What was kept for `key` across requests, when the schema has not changed since.
    pub fn lasting_get(cache: *DefinitionCache, key: []const u8) ?*const anyopaque {
        std.debug.assert(cache.lasting.len <= entries_max);

        if (cache.lasting.memory == null or key.len > key_len_max) {
            return null;
        }

        if (cache.lasting.suspect) {
            cache.lasting.suspect = false;
            cache.check_generation();
        }

        for (cache.lasting.entries[0..cache.lasting.len]) |*entry| {
            if (std.mem.eql(u8, entry.key[0..entry.key_len], key)) {
                return entry.row;
            }
        }

        return null;
    }

    pub fn lasting_put(cache: *DefinitionCache, key: []const u8, row: *const anyopaque) void {
        std.debug.assert(cache.lasting.len <= entries_max);

        const lasting = &cache.lasting;

        if (lasting.stale) {
            return;
        }

        if (lasting.memory == null or key.len > key_len_max or lasting.len == entries_max) {
            return;
        }

        const entry = &lasting.entries[lasting.len];

        @memcpy(entry.key[0..key.len], key);
        entry.key_len = @intCast(key.len);
        entry.row = row;
        lasting.len += 1;
    }

    /// The schema's generation read again; what was kept goes when it changed.
    fn check_generation(cache: *DefinitionCache) void {
        std.debug.assert(cache.lasting.len <= entries_max);

        const lasting = &cache.lasting;
        const db = lasting.db orelse return;
        // Dropped error: a generation that cannot be read reads as none: what was kept goes.
        const now = schema_generation(db) catch -1;

        if (now == lasting.generation and now >= 0) {
            return;
        }

        lasting.len = 0;
        lasting.generation = now;

        // Inside a request, what was read from the memory may still be in use: it is given
        // back when the request ends, and the new generation kept in memory of its own.
        if (cache.arena != null and lasting.used) {
            cache.retire();
            return;
        }

        cache.renew();
    }

    /// The memory in use set aside until the request ends; a fresh one for what is read next.
    fn retire(cache: *DefinitionCache) void {
        std.debug.assert(cache.arena != null);
        std.debug.assert(cache.lasting.retired_len <= retired_max);

        const lasting = &cache.lasting;
        const memory = &(lasting.memory orelse return);

        if (lasting.retired_len == retired_max) {
            lasting.stale = true;
            return;
        }

        lasting.retired[lasting.retired_len] = memory.*;
        lasting.retired_len += 1;
        memory.* = .init(memory.child_allocator);
        lasting.used = false;
    }

    fn give_back_retired(cache: *DefinitionCache) void {
        std.debug.assert(cache.lasting.retired_len <= retired_max);

        const lasting = &cache.lasting;

        for (lasting.retired[0..lasting.retired_len]) |*memory| {
            memory.deinit();
        }

        lasting.retired_len = 0;
    }

    /// What was kept across requests given back: kept again from the next read on.
    fn renew(cache: *DefinitionCache) void {
        std.debug.assert(cache.arena == null or !cache.lasting.used);
        std.debug.assert(cache.lasting.len <= entries_max);

        const lasting = &cache.lasting;

        if (lasting.memory) |*memory| {
            _ = memory.reset(.retain_capacity);
        }

        lasting.len = 0;
        lasting.stale = false;
        lasting.used = false;
        cache.give_back_retired();
    }

    const Entry = struct {
        key: [key_len_max]u8,
        key_len: u32,
        row: *const anyopaque,
    };

    /// A request starts on `arena`: what an earlier one kept for itself is gone; what lasts
    /// stays while the schema is as it was.
    pub fn begin(cache: *DefinitionCache, arena: std.mem.Allocator) void {
        cache.len = 0;
        cache.arena = arena;
        cache.lasting.suspect = true;

        std.debug.assert(cache.arena != null);
    }

    /// The request ended: nothing answers until the next begins, and what a schema change
    /// left stale while it ran is given back.
    pub fn end(cache: *DefinitionCache) void {
        cache.len = 0;
        cache.arena = null;

        if (cache.lasting.stale) {
            cache.renew();
        }

        cache.give_back_retired();

        std.debug.assert(cache.len == 0);
    }

    /// A write ran: everything is read again; what lasts, once the schema says it changed.
    pub fn forget(cache: *DefinitionCache) void {
        cache.len = 0;
        cache.lasting.suspect = true;

        std.debug.assert(cache.len == 0);
    }

    /// The installed plugins are unloaded: a kept definition names what their manifests hold
    /// (the statuses one adds to another's type), so nothing kept answers again,
    /// though no row changed and the schema's generation is the same.
    pub fn plugins_unloaded(cache: *DefinitionCache) void {
        cache.forget();
        cache.lasting.generation = -1;

        std.debug.assert(cache.lasting.suspect);
    }

    /// The arena the cache answers a context on `arena` on: the request's, for a context on
    /// it or on the request's `scratch` (a page read there, whose definitions the request's
    /// arena keeps); null for any other, or between requests.
    pub fn arena_for(
        cache: *const DefinitionCache,
        arena: std.mem.Allocator,
        scratch: ?*Scratch,
    ) ?std.mem.Allocator {
        std.debug.assert(cache.len <= entries_max);
        std.debug.assert(cache.arena != null or cache.len == 0);

        const request = cache.arena orelse return null;

        if (arena.ptr == request.ptr) {
            return request;
        }

        const set_aside = scratch orelse return null;
        const on_scratch = arena.ptr == @as(*anyopaque, @ptrCast(&set_aside.fixed));

        return if (on_scratch) request else null;
    }

    /// What was kept for `key`; null when nothing was or no request runs. Callers read on
    /// the arena `arena_for` answered.
    pub fn get(cache: *const DefinitionCache, key: []const u8) ?*const anyopaque {
        std.debug.assert(cache.len <= entries_max);

        if (cache.arena == null or key.len > key_len_max) {
            return null;
        }

        for (cache.entries[0..cache.len]) |*entry| {
            if (std.mem.eql(u8, entry.key[0..entry.key_len], key)) {
                return entry.row;
            }
        }

        return null;
    }

    /// `row` (in the request's arena) kept for `key` while there is room; otherwise nothing
    /// is kept and the next read decodes again.
    pub fn put(cache: *DefinitionCache, key: []const u8, row: *const anyopaque) void {
        std.debug.assert(cache.len <= entries_max);

        if (cache.arena == null or key.len > key_len_max or cache.len == entries_max) {
            return;
        }

        const entry = &cache.entries[cache.len];

        @memcpy(entry.key[0..key.len], key);
        entry.key_len = @intCast(key.len);
        entry.row = row;
        cache.len += 1;
    }
};

test "a definition kept for the request answers while it runs, until a write" {
    var buffer: [256]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    var cache: DefinitionCache = .{};
    const row: u32 = 7;

    cache.put("record:post", &row);
    try std.testing.expectEqual(null, cache.get("record:post"));

    cache.begin(fixed.allocator());
    cache.put("record:post", &row);
    const kept = cache.get("record:post");
    try std.testing.expect(kept == @as(*const anyopaque, &row));

    cache.forget();
    try std.testing.expectEqual(null, cache.get("record:post"));

    cache.put("record:post", &row);
    cache.end();
    try std.testing.expectEqual(null, cache.get("record:post"));
}

test "a context on the request's scratch is answered on the request's arena" {
    var buffer: [256]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    var scratch_buffer: [128]u8 = undefined;
    var scratch: Scratch = .{
        .fixed = .init(&scratch_buffer),
    };
    var other_buffer: [128]u8 = undefined;
    var other: Scratch = .{
        .fixed = .init(&other_buffer),
    };
    var cache: DefinitionCache = .{};

    try std.testing.expectEqual(null, cache.arena_for(scratch.allocator(), &scratch));

    cache.begin(fixed.allocator());

    const answered = cache.arena_for(scratch.allocator(), &scratch).?;

    try std.testing.expect(answered.ptr == fixed.allocator().ptr);
    try std.testing.expectEqual(null, cache.arena_for(other.allocator(), &scratch));
    try std.testing.expectEqual(null, cache.arena_for(scratch.allocator(), null));

    cache.end();
    try std.testing.expectEqual(null, cache.arena_for(fixed.allocator(), &scratch));
}

test "what is kept across requests is freed when the process stops" {
    var cache: DefinitionCache = .{};

    cache.keep(std.testing.allocator);
    _ = try cache.lasting.memory.?.allocator().alloc(u8, 512);

    cache.deinit();
    try std.testing.expect(cache.lasting.memory == null);

    // A cache that kept nothing has nothing to free.
    cache.deinit();
}

test {
    _ = @import("definition_cache/generations_tests.zig");
}
