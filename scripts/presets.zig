//! Every preset applied to a fresh site, its plugins installed from the marketplace as a
//! person starting one would get them, and what its words and files assume of them
//! (`preset list`: `types`, `settings`) looked for: a release fails when one is missing.
//!
//!   presets <publr> <work dir>
//!
//! The marketplace is the one `<publr>` asks; `PUBLR_PLUGIN_CATALOG` names another.
const std = @import("std");

const output_bytes_max: u32 = 4 << 20;
/// How long the plugins' install may take, then what they define once loaded, and how
/// often each is looked at.
const install_wait_ms: u32 = 240_000;
const settle_wait_ms: u32 = 60_000;
const look_ms: u32 = 500;

const Setting = struct {
    set: []const u8,
    field: []const u8,
};

const Preset = struct {
    name: []const u8,
    plugins: []const []const u8,
    types: []const []const u8 = &.{},
    settings: []const Setting = &.{},
};

const Listed = struct {
    presets: []const Preset,
};

const Applied = struct {
    asked: []const u8,
};

const Answer = struct {
    state: []const u8,
    problem: []const u8 = "",
};

const Field = struct {
    name: []const u8,
};

const Definition = struct {
    fields: []const Field = &.{},
};

const Type = struct {
    definition: Definition,
};

const Ran = struct {
    ok: bool,
    stdout: []const u8,
    stderr: []const u8,
};

pub fn main(init: std.process.Init) !u8 {
    std.debug.assert(look_ms < settle_wait_ms and settle_wait_ms < install_wait_ms);

    const arena = init.arena.allocator();
    var args = try init.minimal.args.iterateAllocator(arena);

    _ = args.next();

    const publr_arg = args.next() orelse return usage();
    const work_arg = args.next() orelse return usage();

    if (args.next() != null) {
        return usage();
    }

    const cwd = std.Io.Dir.cwd();
    const publr = try cwd.realPathFileAlloc(init.io, publr_arg, arena);

    try cwd.createDirPath(init.io, work_arg);

    const work = try cwd.realPathFileAlloc(init.io, work_arg, arena);
    const listed = try run(init, publr, work, &.{ "--as-admin", "preset", "list" });

    if (!listed.ok) {
        std.debug.print("presets: preset list: {s}\n", .{listed.stderr});

        return 1;
    }

    const presets = (try std.json.parseFromSliceLeaky(Listed, arena, listed.stdout, .{
        .ignore_unknown_fields = true,
    })).presets;
    var missing: u32 = 0;

    for (presets) |preset| {
        missing += try check(init, publr, work, preset);
    }

    std.debug.print("presets: {d} presets, {d} missing\n", .{ presets.len, missing });

    return if (missing == 0) 0 else 1;
}

fn usage() u8 {
    std.debug.print("usage: presets <publr> <work dir>\n", .{});

    return 2;
}

/// How many of what `preset` assumes its plugins lack, on a fresh site it was applied to.
fn check(init: std.process.Init, publr: []const u8, work: []const u8, preset: Preset) !u32 {
    std.debug.assert(preset.name.len > 0);

    const arena = init.arena.allocator();
    const cwd = std.Io.Dir.cwd();
    const site = try std.fs.path.join(arena, &.{ work, preset.name });

    try cwd.deleteTree(init.io, site);
    // An empty `apps` folder: the preset's app is the site's first, at its own place.
    try cwd.createDirPath(init.io, try std.fs.path.join(arena, &.{ site, "apps" }));
    try cwd.writeFile(init.io, .{
        .sub_path = try std.fs.path.join(arena, &.{ site, "publr.zon" }),
        .data = try std.fmt.allocPrint(arena, ".{{\n    .name = \"presets-{s}\",\n}}\n", .{
            preset.name,
        }),
    });

    _ = try expect_ok(init, publr, site, &.{
        "project",        "init",    "--email",    "presets@example.com",
        "--display_name", "Presets", "--password", "presets check pass",
    });

    const applied = try std.json.parseFromSliceLeaky(
        Applied,
        arena,
        try expect_ok(init, publr, site, &.{
            "--as-admin", "preset", "apply", "--preset", preset.name,
        }),
        .{
            .ignore_unknown_fields = true,
        },
    );

    // The queue's worker, as beside `serve`: it installs the plugins, then runs what they
    // do once loaded (a set defined when `PluginsLoaded` is handled).
    var worker = try std.process.spawn(init.io, .{
        .argv = &.{ publr, "queue-run" },
        .cwd = .{
            .path = site,
        },
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer worker.kill(init.io);

    if (applied.asked.len > 0) {
        if (try installed(init, publr, site, applied.asked)) |problem| {
            std.debug.print("presets: {s}: its plugins were not installed: {s}\n", .{
                preset.name,
                problem,
            });

            return 1;
        }
    }

    var waited: u32 = 0;

    while (waited < settle_wait_ms) : (waited += look_ms) {
        if (try missing_of(init, publr, site, preset, false) == 0) {
            std.debug.print("presets: {s}: {d} types and {d} settings fields there\n", .{
                preset.name,
                preset.types.len,
                preset.settings.len,
            });

            return 0;
        }

        try std.Io.sleep(init.io, .fromMilliseconds(look_ms), .awake);
    }

    return missing_of(init, publr, site, preset, true);
}

/// How many of the types and settings fields `preset` assumes are not on `site`; each
/// named when `report`.
fn missing_of(
    init: std.process.Init,
    publr: []const u8,
    site: []const u8,
    preset: Preset,
    report: bool,
) !u32 {
    const arena = init.arena.allocator();
    var missing: u32 = 0;

    for (preset.types) |name| {
        if (try fields_of(init, publr, site, name) == null) {
            missing += 1;

            if (report) {
                std.debug.print("presets: {s}: content type `{s}` is not there; {s}\n", .{
                    preset.name,
                    name,
                    try given_by(arena, preset),
                });
            }
        }
    }

    for (preset.settings) |setting| {
        const fields = try fields_of(init, publr, site, setting.set) orelse &.{};

        if (!has_field(fields, setting.field)) {
            missing += 1;

            if (report) {
                std.debug.print("presets: {s}: settings set `{s}` has no field `{s}`; {s}\n", .{
                    preset.name,
                    setting.set,
                    setting.field,
                    try given_by(arena, preset),
                });
            }
        }
    }

    return missing;
}

/// Null once the install `asked` is done, else why not.
fn installed(
    init: std.process.Init,
    publr: []const u8,
    site: []const u8,
    asked: []const u8,
) !?[]const u8 {
    std.debug.assert(asked.len > 0);

    var waited: u32 = 0;

    while (waited < install_wait_ms) : (waited += look_ms) {
        try std.Io.sleep(init.io, .fromMilliseconds(look_ms), .awake);

        const answer = try std.json.parseFromSliceLeaky(
            Answer,
            init.arena.allocator(),
            try expect_ok(init, publr, site, &.{ "--as-admin", "job", "answer", "--id", asked }),
            .{
                .ignore_unknown_fields = true,
            },
        );

        if (std.mem.eql(u8, answer.state, "done")) {
            return null;
        }

        if (std.mem.eql(u8, answer.state, "failed")) {
            return answer.problem;
        }
    }

    return "still waiting after four minutes";
}

/// The fields of the content type or settings set `name`, or null when there is none.
fn fields_of(
    init: std.process.Init,
    publr: []const u8,
    site: []const u8,
    name: []const u8,
) !?[]const Field {
    std.debug.assert(name.len > 0);

    const ran = try run(init, publr, site, &.{
        "--as-admin", "content_type", "get", "--type", name,
    });

    if (!ran.ok) {
        return null;
    }

    const got = try std.json.parseFromSliceLeaky(Type, init.arena.allocator(), ran.stdout, .{
        .ignore_unknown_fields = true,
    });

    return got.definition.fields;
}

fn has_field(fields: []const Field, name: []const u8) bool {
    std.debug.assert(name.len > 0);

    for (fields) |field| {
        if (std.mem.eql(u8, field.name, name)) {
            return true;
        }
    }

    return false;
}

/// What to do about a missing name: the plugins that should give it.
fn given_by(arena: std.mem.Allocator, preset: Preset) ![]const u8 {
    const names = try std.mem.join(arena, ", ", preset.plugins);

    return std.fmt.allocPrint(arena, "publish the version of {s} that gives it, or change " ++
        "the preset (src/server/presets.zig)", .{names});
}

fn expect_ok(
    init: std.process.Init,
    publr: []const u8,
    site: []const u8,
    args: []const []const u8,
) ![]const u8 {
    const ran = try run(init, publr, site, args);

    if (!ran.ok) {
        std.debug.print("presets: {s} {s}: {s}{s}\n", .{
            args[0],
            args[1],
            ran.stdout,
            ran.stderr,
        });

        return error.StepFailed;
    }

    return ran.stdout;
}

fn run(
    init: std.process.Init,
    publr: []const u8,
    site: []const u8,
    args: []const []const u8,
) !Ran {
    std.debug.assert(args.len < 16);

    var argv: [17][]const u8 = undefined;

    argv[0] = publr;
    @memcpy(argv[1 .. args.len + 1], args);

    const result = try std.process.run(init.arena.allocator(), init.io, .{
        .argv = argv[0 .. args.len + 1],
        .cwd = .{
            .path = site,
        },
        .stdout_limit = .limited(output_bytes_max),
        .stderr_limit = .limited(output_bytes_max),
    });

    return .{
        .ok = result.term == .exited and result.term.exited == 0,
        .stdout = result.stdout,
        .stderr = result.stderr,
    };
}
