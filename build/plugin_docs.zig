const std = @import("std");
const repository = @import("repository.zig");
const doc_reader = @import("../src/sdk/plugin/doc_reader.zig");
const diagnostic = @import("diagnostic.zig");

const files_max = doc_reader.files_max;

/// Every doc comment in the plugin at `dir`, and the secrets its strings write, as the Zig
/// source of its docs module; the build stops on any plugin check's problem.
pub fn source_of(builder: *std.Build, dir: []const u8, name: []const u8) []const u8 {
    std.debug.assert(dir.len > 0);
    std.debug.assert(name.len > 0);
    std.debug.assert(builder.root.sub_path.len == 0);

    const io = builder.graph.io;
    const arena = builder.allocator;
    var root = repository.dir(builder).openDir(io, dir, .{
        .iterate = true,
    }) catch
        diagnostic.fail("{s}: the plugin's folder is missing", .{dir});
    defer root.close(io);

    var walker = root.walk(arena) catch @panic("OOM");
    defer walker.deinit();

    var files: std.ArrayList(doc_reader.File) = .empty;

    const walk_failed = "{s}: walking the plugin failed";

    // Read while configuring, which Zig caches: a changed, added or removed file must run
    // it again, or the docs keep what the files said before.
    repository.read_under(builder, dir, .folder);

    while (walker.next(io) catch diagnostic.fail(walk_failed, .{dir})) |entry| {
        if (entry.kind == .directory) {
            repository.read_under(builder, builder.fmt("{s}/{s}", .{ dir, entry.path }), .folder);
        }

        if (entry.kind != .file or !doc_reader.read_file(entry.path)) {
            continue;
        }

        repository.read_under(builder, builder.fmt("{s}/{s}", .{ dir, entry.path }), .file);

        if (files.items.len == files_max) {
            diagnostic.fail("{s}: more than {d} Zig and GROQ files", .{ dir, files_max });
        }

        const text = root.readFileAllocOptions(
            io,
            entry.path,
            arena,
            .limited(doc_reader.file_bytes_max),
            .of(u8),
            0,
        ) catch diagnostic.fail("{s}/{s}: unreadable or over 1 MiB", .{ dir, entry.path });

        files.append(arena, .{
            .path = builder.dupe(entry.path),
            .text = text,
        }) catch @panic("OOM");
    }

    const read = doc_reader.source_of(arena, files.items) catch |err| {
        diagnostic.fail("{s}: doc comments: {s}", .{ dir, @errorName(err) });
    };

    fail_on(dir, read.problems);
    template_current(builder, &root, dir, name, files.items);

    return read.source;
}

/// Stops the build when the plugin's template (`i18n/<name>.pot`) is out of date with its
/// words, writing it as it is now first, so the next build passes and it can be committed;
/// a plugin without one yet has it written and goes on.
fn template_current(
    builder: *std.Build,
    root: *std.Io.Dir,
    dir: []const u8,
    name: []const u8,
    files: []const doc_reader.File,
) void {
    std.debug.assert(dir.len > 0);
    std.debug.assert(name.len > 0);

    const io = builder.graph.io;
    const checked = doc_reader.template_check(builder.allocator, name, files) catch {
        @panic("OOM");
    };
    const made = checked orelse return;

    if (made.current) {
        return;
    }

    root.createDirPath(io, "i18n") catch diagnostic.fail("{s}/i18n: not made", .{dir});
    root.writeFile(io, .{
        .sub_path = made.path,
        .data = made.text,
    }) catch diagnostic.fail("{s}/{s}: not written", .{ dir, made.path });

    // A plugin's first build writes its template and goes on.
    if (made.missing) {
        return;
    }

    diagnostic.fail("{s}/{s} was out of date with the plugin's words: written now; build " ++
        "again and commit it", .{ dir, made.path });
}

/// Stops the build when a check found problems, each printed where it is.
fn fail_on(dir: []const u8, problems: []const doc_reader.Placed) void {
    std.debug.assert(dir.len > 0);
    std.debug.assert(problems.len <= 1 << 16);

    // Warnings are shown on the plugin's page; only errors stop the build.
    if (!doc_reader.failing(problems)) {
        return;
    }

    for (problems) |found| {
        const where = .{ dir, found.path, found.problem.line, found.problem.message };

        std.log.err("{s}/{s}:{d}: {s}", where);
    }

    diagnostic.fail("{s}: plugin check problem(s)", .{dir});
}
