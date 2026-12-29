//! A unit is one thing a merge changes as a whole: a record or a term (its row, its
//! values, its terms; a file in the media library with its `media` row), a content type, a
//! taxonomy, a custom field group or an installed plugin (its row), an app (its folder), a
//! plugin's source, `publr.zon`, the project's tests (their folder). Its state is one
//! canonical JSON text, `{"rows":{...},"files":{...}}`, empty when it is not there; two
//! copies hold the same unit the same when the texts are equal.
const std = @import("std");
const publr = @import("../../publr/root.zig");
const files = @import("files.zig");
const rows = @import("rows.zig");
const project_items = @import("../project_items.zig");

pub const Kind = enum { record, term, content_type, taxonomy, field_group, plugin, app, file };

pub const Unit = struct {
    kind: Kind,
    key: []const u8,

    /// `record:<id>`, `app:<name>`, ...; null for anything else.
    pub fn parse(written: []const u8) ?Unit {
        std.debug.assert(written.len > 0);

        const colon = std.mem.indexOfScalar(u8, written, ':') orelse return null;
        const kind = std.meta.stringToEnum(Kind, written[0..colon]) orelse return null;
        const key = written[colon + 1 ..];

        if (key.len == 0 or std.mem.indexOf(u8, key, "..") != null or key[0] == '/') {
            return null;
        }

        // A unit's key names a folder or a file: one level, and the one file known.
        const folder_kind = kind == .app or kind == .plugin;

        if (folder_kind and std.mem.indexOfScalar(u8, key, '/') != null) {
            return null;
        }

        if (kind == .file and !is_project_file(key)) {
            return null;
        }

        return .{
            .kind = kind,
            .key = key,
        };
    }

    pub fn text(unit: Unit, arena: std.mem.Allocator) ![]const u8 {
        std.debug.assert(unit.key.len > 0);

        return std.fmt.allocPrint(arena, "{t}:{s}", .{ unit.kind, unit.key });
    }

    /// Held in the database: put through core's `project.put`.
    pub fn has_rows(unit: Unit) bool {
        std.debug.assert(unit.key.len > 0);

        return unit.kind != .app and unit.kind != .file;
    }

    /// Held in the copy's folder: an app, a plugin's source and modules, `publr.zon`.
    pub fn has_files(unit: Unit) bool {
        std.debug.assert(unit.key.len > 0);

        return unit.kind == .app or unit.kind == .plugin or unit.kind == .file;
    }

    /// Records and terms are content; everything else is the project's structure.
    pub fn is_content(unit: Unit) bool {
        std.debug.assert(unit.key.len > 0);

        return unit.kind == .record or unit.kind == .term;
    }
};

/// What a `file` unit names: `publr.zon`, or the project's tests, one unit whose parts are
/// their files.
pub const project_files = [_][]const u8{ project_items.manifest, project_items.tests };

fn is_project_file(key: []const u8) bool {
    std.debug.assert(key.len > 0);

    for (project_files) |name| {
        if (std.mem.eql(u8, name, key)) {
            return true;
        }
    }

    return false;
}

/// A copy as units are read from and written to it.
pub const Copy = struct {
    /// Its database, for merging's own tables.
    database: publr.Host.Database,
    /// Calls on it: core's tables read through `project.get` and the definitions'
    /// operations. The call's own ctx for the copy answering, `reach.on` for
    /// another.
    ctx: *publr.Ctx,
    /// Its folder: `apps/`, `plugins/`, `publr.zon`.
    folder: []const u8,
    /// Its database's folder: the plugins' modules in `plugins/`, `media/`. `data/` in its
    /// folder, or the folder itself for a project on Cloud.
    data: []const u8,
    /// Where file contents are kept by hash: the answering copy's `data/merge/files`.
    blobs: []const u8,
};

/// The unit's state in a copy; empty when it is not there.
pub fn capture(io: std.Io, arena: std.mem.Allocator, copy: Copy, unit: Unit) ![]const u8 {
    std.debug.assert(unit.key.len > 0);

    const tables = rows.tables_of(unit.kind);
    const found = try rows.read(copy.ctx, arena, unit.kind, unit.key);

    if (unit.kind == .record) {
        try keep_media(io, arena, copy, found[rows.media_table]);
    }

    return state_of(arena, tables, found, try files_of(io, arena, copy, unit, found));
}

/// Where a copy keeps its media library's files, from its data folder.
const media_folder = "media";
/// How a state names a plugin's module, wherever the copy keeps it (`module_at`).
const modules_prefix = "data/plugins/";

/// A file a record's `media` row names: its key in the media folder and the hash of its
/// bytes, which is what they are kept here by.
pub const MediaFile = struct {
    key: []const u8,
    hash: []const u8,
};

/// The files `media_rows` (a record's `media` rows) name: none for a file whose bytes are
/// still on their way (no hash yet), nor for a key that would leave the media folder.
pub fn media_files(
    arena: std.mem.Allocator,
    media_rows: []const std.json.Value,
) ![]const MediaFile {
    std.debug.assert(media_rows.len <= 1 << 16);

    var found: std.ArrayList(MediaFile) = .empty;

    for (media_rows) |row| {
        const storage_key = text_in(row, "storage_key");
        const hash = text_in(row, "hash");

        if (hash.len != files.hash_len or !media_key(storage_key)) {
            continue;
        }

        try found.append(arena, .{
            .key = storage_key,
            .hash = hash,
        });
    }

    return found.items;
}

/// A row's column when it is text; empty otherwise.
fn text_in(row: std.json.Value, column: []const u8) []const u8 {
    std.debug.assert(column.len > 0);

    if (row != .object) {
        return "";
    }

    const value = row.object.get(column) orelse return "";

    return if (value == .string) value.string else "";
}

/// A key inside the media folder: relative, no step out, no hidden part (its trash, its
/// uploads arriving, its resized copies).
fn media_key(key: []const u8) bool {
    std.debug.assert(key.len <= 1 << 24);

    if (key.len == 0 or key.len > 512 or key[0] == '/') {
        return false;
    }

    var parts = std.mem.splitScalar(u8, key, '/');

    while (parts.next()) |part| {
        if (part.len == 0 or part[0] == '.') {
            return false;
        }
    }

    return true;
}

/// A record's file kept here by the hash of its bytes, linked (or copied where a link
/// cannot be made) from the copy's media folder, so a rollback or a merge can put it back
/// after its copy removed it. Media files are never changed in place, so a link is the
/// bytes as they were. Nothing when it is kept already or the copy lacks it (a branch's
/// base keeps no media).
fn keep_media(io: std.Io, arena: std.mem.Allocator, copy: Copy, media_rows: []const u8) !void {
    std.debug.assert(copy.blobs.len > 0);

    if (std.mem.eql(u8, media_rows, "[]")) {
        return;
    }

    const cwd = std.Io.Dir.cwd();
    const parsed = try std.json.parseFromSliceLeaky([]const std.json.Value, arena, media_rows, .{});

    for (try media_files(arena, parsed)) |file| {
        const kept = try std.fs.path.join(arena, &.{ copy.blobs, file.hash });

        if (cwd.access(io, kept, .{})) |_| continue else |_| {}

        const source = try std.fs.path.join(arena, &.{ copy.data, media_folder, file.key });

        cwd.access(io, source, .{}) catch continue;
        try cwd.createDirPath(io, copy.blobs);
        try link_or_copy(io, arena, source, kept);
    }
}

/// The files a record's `media` rows in `state` name, put in the copy's media folder from
/// what is kept here, where the copy lacks them: what lets its row land whole. A file kept
/// nowhere is left to the copy's media library to mark missing.
pub fn place_media(io: std.Io, arena: std.mem.Allocator, copy: Copy, state: []const u8) !void {
    std.debug.assert(copy.folder.len > 0);

    if (state.len == 0) {
        return;
    }

    // JSON at the edge: the record's canonical state, as merge keeps it in `merge_states`.
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, state, .{});
    const media_rows = rows_in(parsed, "media");

    if (media_rows.len == 0) {
        return;
    }

    const cwd = std.Io.Dir.cwd();

    for (try media_files(arena, media_rows)) |file| {
        const target = try std.fs.path.join(arena, &.{ copy.data, media_folder, file.key });

        if (cwd.access(io, target, .{})) |_| continue else |_| {}

        const kept = try std.fs.path.join(arena, &.{ copy.blobs, file.hash });

        cwd.access(io, kept, .{}) catch {
            std.log.warn("merge: no bytes kept for media {s}", .{file.key});
            continue;
        };
        try cwd.createDirPath(io, std.fs.path.dirname(target).?);
        try link_or_copy(io, arena, kept, target);
    }
}

/// `to` made another name for `from`'s bytes, or a copy of them written beside it and
/// renamed in where a link cannot be made (another drive).
pub fn link_or_copy(io: std.Io, arena: std.mem.Allocator, from: []const u8, to: []const u8) !void {
    std.debug.assert(!std.mem.eql(u8, from, to));

    const cwd = std.Io.Dir.cwd();

    cwd.hardLink(from, cwd, to, io, .{}) catch |err| switch (err) {
        error.PathAlreadyExists => return,
        else => {
            const writing = try std.fmt.allocPrint(arena, "{s}.writing", .{to});

            try cwd.copyFile(from, cwd, writing, io, .{});
            try cwd.rename(writing, cwd, to, io);
        },
    };
}

/// A unit's state from its rows, each table's one JSON array as `rows.tables_of` lists
/// them, and its files; empty when it has neither.
pub fn state_of(
    arena: std.mem.Allocator,
    tables: []const rows.Table,
    found: []const []const u8,
    listed: []const files.Entry,
) ![]const u8 {
    std.debug.assert(tables.len == found.len);

    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    var parts: u32 = 0;

    for (tables, found) |table, table_rows| {
        if (std.mem.eql(u8, table_rows, "[]")) {
            continue;
        }

        try writer.writeAll(if (parts == 0) "{\"rows\":{" else ",");
        try std.json.Stringify.encodeJsonString(table.name, .{}, writer);
        try writer.writeAll(":");
        try writer.writeAll(table_rows);
        parts += 1;
    }

    if (parts == 0 and listed.len == 0) {
        return "";
    }

    try writer.writeAll(if (parts == 0) "{\"rows\":{}" else "}");
    try writer.writeAll(",\"files\":{");

    for (listed, 0..) |entry, index| {
        try writer.writeAll(if (index == 0) "" else ",");
        try std.json.Stringify.encodeJsonString(entry.path, .{}, writer);
        try writer.writeAll(":");
        try std.json.Stringify.encodeJsonString(entry.hash, .{}, writer);
    }

    try writer.writeAll("}}");

    return out.written();
}

/// The files a unit holds in a copy: an app's folder, a plugin's source and the modules its
/// row (`found`, its rows by table) names, `publr.zon`; none for the rest.
fn files_of(
    io: std.Io,
    arena: std.mem.Allocator,
    copy: Copy,
    unit: Unit,
    found: []const []const u8,
) ![]const files.Entry {
    std.debug.assert(copy.folder.len > 0);

    const root = try root_of(arena, unit) orelse return &.{};
    const listed = try files.listing(io, arena, copy.folder, root, copy.blobs);

    if (unit.kind != .plugin) {
        return listed;
    }

    std.debug.assert(found.len == 1);

    var all: std.ArrayList(files.Entry) = .empty;

    try all.appendSlice(arena, listed);

    for (try rows.module_hashes(arena, found[0])) |hash| {
        const path = try std.fmt.allocPrint(arena, modules_prefix ++ "{s}.wasm", .{hash});

        if (files.find(all.items, path) == null) {
            const at = module_at(path);
            const kept = files.keep(io, arena, copy.data, at, copy.blobs) catch |err| {
                if (err != error.FileNotFound) {
                    return err;
                }

                // A copy that keeps no modules (a clone's base) names them all the same: a
                // module is called by the hash of its bytes, the hash its file is kept by, so
                // the plugin reads the same here as where its modules are.
                if (is_module_hash(hash)) {
                    try all.append(arena, .{
                        .path = path,
                        .hash = try arena.dupe(u8, hash),
                    });
                }

                continue;
            };

            try all.append(arena, .{
                .path = path,
                .hash = kept.hash,
            });
        }
    }

    return all.items;
}

/// Where a copy's data folder keeps the module a state names `path`.
fn module_at(path: []const u8) []const u8 {
    std.debug.assert(std.mem.startsWith(u8, path, modules_prefix));

    return path["data/".len..];
}

/// Whether `hash` is a module's name as the plugins' host gives it: its bytes' sha256, in
/// lower-case hex, the same as `files.hash_of`.
fn is_module_hash(hash: []const u8) bool {
    std.debug.assert(files.hash_len == 64);

    if (hash.len != files.hash_len) {
        return false;
    }

    for (hash) |char| {
        if (!std.ascii.isDigit(char) and !(char >= 'a' and char <= 'f')) {
            return false;
        }
    }

    return true;
}

/// Where a unit's files are, from its copy's folder; null when it holds none.
pub fn root_of(arena: std.mem.Allocator, unit: Unit) !?[]const u8 {
    std.debug.assert(unit.key.len > 0);

    return switch (unit.kind) {
        .app => try std.fmt.allocPrint(arena, "apps/{s}", .{unit.key}),
        .plugin => try std.fmt.allocPrint(arena, "plugins/{s}", .{unit.key}),
        .file => unit.key,
        else => null,
    };
}

pub fn hash_of(arena: std.mem.Allocator, state: []const u8) ![]const u8 {
    if (state.len == 0) {
        return "";
    }

    const hash = try arena.dupe(u8, &files.hash_of(state));

    std.debug.assert(hash.len == files.hash_len);

    return hash;
}

/// The unit's files made what `state` keeps in a copy, all gone for an empty state; its
/// rows are core's `project.put`'s to write.
pub fn apply(
    io: std.Io,
    arena: std.mem.Allocator,
    copy: Copy,
    unit: Unit,
    state: []const u8,
) !void {
    std.debug.assert(unit.key.len > 0);
    std.debug.assert(unit.has_files());

    const parsed: ?std.json.Value = if (state.len == 0)
        null
    else
        // JSON at the edge: the unit's canonical state, as merge keeps it in `merge_states`.
        try std.json.parseFromSliceLeaky(std.json.Value, arena, state, .{});

    if (try root_of(arena, unit)) |root| {
        const wanted = try entries_in(arena, parsed);

        if (unit.kind == .plugin) {
            try write_plugin_files(io, arena, copy, root, wanted);
        } else {
            try files.write(io, arena, copy.folder, root, copy.blobs, wanted);
        }
    }
}

/// A plugin's source made what was kept, and the modules its row names written beside the
/// database (never removed: the plugins' host sweeps those nothing names).
fn write_plugin_files(
    io: std.Io,
    arena: std.mem.Allocator,
    copy: Copy,
    root: []const u8,
    wanted: []const files.Entry,
) !void {
    std.debug.assert(root.len > 0);

    var source: std.ArrayList(files.Entry) = .empty;

    for (wanted) |entry| {
        if (std.mem.startsWith(u8, entry.path, modules_prefix)) {
            const path = try std.fs.path.join(arena, &.{ copy.data, module_at(entry.path) });

            try files.restore(io, arena, copy.blobs, entry.hash, path);
        } else {
            try source.append(arena, entry);
        }
    }

    try files.write(io, arena, copy.folder, root, copy.blobs, source.items);
}

pub fn rows_in(state: std.json.Value, table: []const u8) []const std.json.Value {
    std.debug.assert(table.len > 0);

    const all = state.object.get("rows") orelse return &.{};
    const found = all.object.get(table) orelse return &.{};

    return found.array.items;
}

pub fn entries_in(arena: std.mem.Allocator, state: ?std.json.Value) ![]const files.Entry {
    const value = state orelse return &.{};
    const listed = value.object.get("files") orelse return &.{};
    var entries: std.ArrayList(files.Entry) = .empty;
    var iterator = listed.object.iterator();

    while (iterator.next()) |entry| {
        try entries.append(arena, .{
            .path = entry.key_ptr.*,
            .hash = entry.value_ptr.string,
        });
    }

    std.debug.assert(entries.items.len == listed.object.count());

    return entries.items;
}

test "a plugin merged on Cloud has its module beside the database, where it is loaded from" {
    const io = std.testing.io;
    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try scratch.dir.realPathFileAlloc(io, ".", arena);
    const module = "a module";
    const hash = files.hash_of(module);
    const name = try std.fmt.allocPrint(arena, "plugins/{s}.wasm", .{&hash});
    const branch: Copy = .{
        .database = undefined,
        .ctx = undefined,
        .folder = try std.fs.path.join(arena, &.{ root, "branches", "work" }),
        .data = try std.fs.path.join(arena, &.{ root, "branches", "work", "data" }),
        .blobs = try std.fs.path.join(arena, &.{ root, "merge", "files" }),
    };
    // A project on Cloud: its database, its modules and its sources in one folder.
    const production: Copy = .{
        .database = undefined,
        .ctx = undefined,
        .folder = root,
        .data = root,
        .blobs = branch.blobs,
    };
    const unit: Unit = .{
        .kind = .plugin,
        .key = "shop",
    };
    const found = [_][]const u8{
        try std.fmt.allocPrint(arena, "[{{\"name\":\"shop\",\"hash\":\"{s}\"}}]", .{&hash}),
    };

    for ([_][2][]const u8{
        .{ "branches/work/plugins/shop/main.zig", "source" },
        .{ try std.fmt.allocPrint(arena, "branches/work/data/{s}", .{name}), module },
    }) |file| {
        try scratch.dir.createDirPath(io, std.fs.path.dirname(file[0]).?);
        try scratch.dir.writeFile(io, .{
            .sub_path = file[0],
            .data = file[1],
        });
    }

    const held = try files_of(io, arena, branch, unit, &found);

    try write_plugin_files(io, arena, production, "plugins/shop", held);

    var buffer: [64]u8 = undefined;

    try std.testing.expectEqualStrings(module, try scratch.dir.readFile(io, name, &buffer));
    try scratch.dir.access(io, "plugins/shop/main.zig", .{});

    // Named alike from either copy: the same plugin is no change.
    const landed = try files_of(io, arena, production, unit, &found);

    try std.testing.expectEqual(held.len, landed.len);

    for (held, landed) |one, other| {
        try std.testing.expectEqualStrings(one.path, other.path);
        try std.testing.expectEqualStrings(one.hash, other.hash);
    }
}

test "a unit is a kind and a key, never a path out of its place" {
    const unit = Unit.parse("record:abc").?;
    try std.testing.expectEqual(Kind.record, unit.kind);
    try std.testing.expectEqualStrings("abc", unit.key);
    try std.testing.expect(unit.is_content());
    try std.testing.expect(!Unit.parse("app:www").?.is_content());
    try std.testing.expect(!Unit.parse("app:www").?.has_rows());
    try std.testing.expect(Unit.parse("plugin:shelf").?.has_rows());
    try std.testing.expect(Unit.parse("plugin:shelf").?.has_files());
    try std.testing.expect(Unit.parse("nothing") == null);
    try std.testing.expect(Unit.parse("app:../etc") == null);
    try std.testing.expect(Unit.parse("file:/etc/passwd") == null);
    try std.testing.expect(Unit.parse("table:x") == null);
    try std.testing.expect(Unit.parse("app:www/../../x") == null);
    try std.testing.expect(Unit.parse("app:a/b") == null);
    try std.testing.expect(Unit.parse("file:data/publr.db") == null);
    try std.testing.expect(Unit.parse("file:publr.zon") != null);
    try std.testing.expect(Unit.parse("file:tests").?.has_files());
    try std.testing.expect(Unit.parse("file:tests/buy.spec.ts") == null);
}

test "a module is named by the sha256 of its bytes, as its file is kept" {
    const bytes = "\x00asm\x01\x00\x00\x00";
    const hash = files.hash_of(bytes);
    const upper: [64]u8 = @splat('A');

    try std.testing.expect(is_module_hash(&hash));
    try std.testing.expect(!is_module_hash("ab"));
    try std.testing.expect(!is_module_hash(&upper));
}
