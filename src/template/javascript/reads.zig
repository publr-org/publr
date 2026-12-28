//! What a template's reads name, read from its source: the record `getEntry` reads (which
//! records a `[slug]` page is built for, and what the toolbar edits) and the types its reads
//! name by a literal. A type no literal names is "any". What a build records the template
//! reading stays the dependency itself; this is what is known before it runs.
const std = @import("std");
const syntax = @import("pjsx_syntax").template_syntax;
const core = @import("../compile.zig");
const ast = @import("../ast.zig");
const routes = @import("../routes.zig");
const Compiler = core.Compiler;
const Node = syntax.ast.Node;

/// The option of `getEntry` that says which records a `[slug]` route has pages for.
pub const condition = "where";

/// `Publr.<build|request>.<read>(…)`: the read noted on the template.
pub fn note(compiler: *Compiler, call: *Node) core.Error!void {
    std.debug.assert(call.type == .CallExpression);
    std.debug.assert(compiler.template.compiling);

    const method = read_name(call) orelse return;

    if (std.mem.eql(u8, method, "getEntry")) {
        return entry(compiler, call.arguments);
    }

    if (std.mem.eql(u8, method, "getCollection")) {
        const named = try option_type(compiler, call.arguments, "getCollection");
        return list(compiler, named);
    }

    const by_type = std.mem.eql(u8, method, "get") or std.mem.eql(u8, method, "findOne") or
        std.mem.eql(u8, method, "find");

    if (by_type) {
        const named = if (call.arguments.len > 0) call.arguments[0].stringValue() else null;

        if (std.mem.eql(u8, method, "find")) {
            return list(compiler, named);
        }

        return one(compiler, named);
    }

    const follows = std.mem.eql(u8, method, "getReferences") or
        std.mem.eql(u8, method, "getReference") or std.mem.eql(u8, method, "query");

    if (follows) {
        compiler.template.reads.any = true;
    }
}

/// The method of `Publr.build.<method>(…)` or `Publr.request.<method>(…)`; null for any
/// other call.
fn read_name(call: *const Node) ?[]const u8 {
    std.debug.assert(call.type == .CallExpression);

    const callee = call.callee orelse return null;

    if (callee.type != .MemberExpression or callee.computed) {
        return null;
    }

    const scope = callee.object.?;
    const publr = scope.type == .MemberExpression and !scope.computed and
        scope.object.?.isIdentifier("Publr");

    if (!publr) {
        return null;
    }

    const side = scope.property.?.name;
    const known = std.mem.eql(u8, side, "build") or std.mem.eql(u8, side, "request");

    std.debug.assert(side.len > 0);

    return if (known) callee.property.?.name else null;
}

/// `getEntry()` reads the record at the page's slug, of the type its place names;
/// `getEntry({ type })` that type's record there, or its one record off a `[slug]` route;
/// `getEntry({ type, slug })` one record by slug. `where` keeps the route to the records it
/// matches, so the read that names it is the page's.
fn entry(compiler: *Compiler, arguments: []*Node) core.Error!void {
    std.debug.assert(compiler.template.compiling);
    std.debug.assert(arguments.len <= 1 << 16);

    const template = compiler.template;
    const named = try option_type(compiler, arguments, "getEntry");
    const slug = option(arguments, "slug");
    const type_id = named orelse {
        if (option(arguments, condition) != null) {
            return compiler.fail("getEntry({{ where }}) decides which pages are built, before " ++
                "any runs: write its `type` as one text too", .{});
        }

        template.reads.any = true;
        return;
    };
    const at_slug = std.mem.startsWith(u8, template.rel, "content/") and
        std.mem.endsWith(u8, core.stem_of(template.rel), "[slug]");
    const read: ast.EntryRead = .{
        .type_id = type_id,
        .slug = if (slug) |found| found.stringValue() else null,
        .first = !at_slug and slug == null,
        .where = try condition_of(compiler, arguments, at_slug and slug == null),
    };

    if (slug != null and read.slug == null) {
        template.reads.any = true;
    }

    if (template.kind == .module and slug == null) {
        const grown = try std.mem.concat(compiler.arena, ast.EntryRead, &.{
            template.reads.at_slug,
            &.{read},
        });

        template.reads.at_slug = grown;
    }

    if (template.entry == null) {
        template.entry = read;
    } else if (read.where != null and template.kind != .module) {
        template.entry = try narrowed(compiler, template.entry.?, read);
    }

    try one(compiler, type_id);
}

/// The page's read with the condition another read at its slug names: a read of one record
/// by slug gives way to it, and two that say different things are refused.
pub fn narrowed(
    compiler: *Compiler,
    known: ast.EntryRead,
    read: ast.EntryRead,
) core.Error!ast.EntryRead {
    std.debug.assert(read.where != null);
    std.debug.assert(read.slug == null);

    if (known.slug != null) {
        return read;
    }

    const same_type = std.mem.eql(u8, known.type_id, read.type_id);
    const same_where = known.where == null or std.mem.eql(u8, known.where.?, read.where.?);

    if (!same_type or !same_where) {
        return compiler.fail("a [slug] page has one set of records: only one of its " ++
            "getEntry() reads may say `where`, for the type the page is built from", .{});
    }

    return read;
}

/// The text of a read's `where`, checked. It is known before the page runs, as the pages
/// are made from it: a literal, on a read at the page's slug.
fn condition_of(
    compiler: *Compiler,
    arguments: []*Node,
    at_slug: bool,
) core.Error!?[]const u8 {
    std.debug.assert(compiler.template.compiling);

    const found = option(arguments, condition) orelse return null;
    const helper = compiler.template.kind == .module and option(arguments, "slug") == null;

    if (!at_slug and !helper) {
        return compiler.fail("getEntry({{ where }}) says which records a [slug] page is built " ++
            "for: name it in that page's own getEntry(), without `slug`. To read other " ++
            "records by a condition, use Publr.build.query()", .{});
    }

    const text = found.stringValue() orelse return compiler.fail(
        "getEntry()'s `where` decides which pages are built, before any runs: write it as " ++
            "one text, `where: 'layout != \"home\"'`",
        .{},
    );
    const check = compiler.context.options.condition_problem;
    const problem = if (check) |of| try of(compiler.arena, text) else null;

    if (problem) |why| {
        return compiler.fail("getEntry({{ where: '{s}' }}): {s}", .{ text, why });
    }

    try core.use_feature(compiler, "Publr.build.getEntry." ++ condition, null);

    return text;
}

/// The type a read's options name: `{ type: 'post' }`; with no `type`, the type the
/// template's place in `content/` names. Null when the type is computed.
fn option_type(
    compiler: *Compiler,
    arguments: []*Node,
    comptime method: []const u8,
) core.Error!?[]const u8 {
    std.debug.assert(compiler.template.compiling);
    std.debug.assert(method.len > 0);

    const object_given = arguments.len > 0 and arguments[0].type == .ObjectExpression;

    if (arguments.len > 0 and !object_given) {
        return null;
    }

    if (option(arguments, "type")) |found| {
        return found.stringValue();
    }

    return routes.position_type(compiler.template.rel) orelse compiler.fail(
        method ++ "() reads the type its place in content/ names (content/posts/ reads post), " ++
            "and this template has none: name the type, " ++ method ++
            "({{ type: 'post' }})",
        .{},
    );
}

/// The value of `key` in a read's options object, when it is written there.
fn option(arguments: []*Node, key: []const u8) ?*Node {
    std.debug.assert(key.len > 0);

    if (arguments.len == 0 or arguments[0].type != .ObjectExpression) {
        return null;
    }

    for (arguments[0].properties) |property| {
        if (property.type != .Property or property.computed) {
            continue;
        }

        const name_node = property.key orelse continue;
        const name = if (name_node.type == .Identifier) name_node.name else name_node.stringValue();

        if (name != null and std.mem.eql(u8, name.?, key)) {
            return property.value_node;
        }
    }

    return null;
}

fn one(compiler: *Compiler, type_id: ?[]const u8) core.Error!void {
    std.debug.assert(compiler.template.compiling);

    const named = type_id orelse {
        compiler.template.reads.any = true;
        return;
    };
    const reads = &compiler.template.reads;

    reads.entries = try added(compiler.arena, reads.entries, named);
}

fn list(compiler: *Compiler, type_id: ?[]const u8) core.Error!void {
    std.debug.assert(compiler.template.compiling);

    const named = type_id orelse {
        compiler.template.reads.any = true;
        return;
    };
    const reads = &compiler.template.reads;

    reads.lists = try added(compiler.arena, reads.lists, named);
}

/// `names` with `name` in it, once.
fn added(
    arena: std.mem.Allocator,
    names: []const []const u8,
    name: []const u8,
) core.Error![]const []const u8 {
    std.debug.assert(name.len > 0);
    std.debug.assert(names.len < 1 << 16);

    for (names) |existing| {
        if (std.mem.eql(u8, existing, name)) {
            return names;
        }
    }

    const grown = try arena.alloc([]const u8, names.len + 1);

    @memcpy(grown[0..names.len], names);
    grown[names.len] = name;

    return grown;
}
