const std = @import("std");
const sanitize = @import("../sanitize.zig").sanitize;
const Profile = @import("../sanitize.zig").Profile;

const Case = struct {
    input: []const u8,
    profile: Profile = .content,
    wanted: []const u8,
};

/// A link the sanitizer kept, its address gone: what is left of a dangerous one.
const bare_link = "<a>go</a>";

const hostile = [_]Case{
    .{
        .input = "<script>alert(1)</script>ok",
        .wanted = "ok",
    },
    .{
        .input = "<SCRIPT src=x></SCRIPT>ok",
        .wanted = "ok",
    },
    .{
        .input = "<script>never closed",
        .wanted = "",
    },
    .{
        .input = "<scr<script>ipt>alert(1)</script>",
        .wanted = "&lt;scr",
    },
    .{
        .input = "<img src=x onerror=alert(1)>",
        .wanted = "<img src=\"x\">",
    },
    .{
        .input = "<IMG SRC=x ONERROR=alert(1)>",
        .wanted = "<img src=\"x\">",
    },
    .{
        .input = "<svg onload=alert(1)><circle/></svg>after",
        .wanted = "<svg><circle/></svg>after",
    },
    .{
        .input = "<iframe src=\"https://evil\"></iframe>",
        .wanted = "",
    },
    .{
        .input = "<style>body{}</style>text",
        .wanted = "text",
    },
    .{
        .input = "<!-- <script>x</script> -->text",
        .wanted = "text",
    },
    .{
        .input = "<img src=\"data:image/svg+xml,x\">",
        .wanted = "<img>",
    },
    .{
        .input = "<p style=\"x\" id=\"y\" class=\"c\">t</p>",
        .wanted = "<p id=\"y\" class=\"c\">t</p>",
    },
    .{
        .input = "<a href=\"javascript:alert(1)\" onclick=\"x\">go</a>",
        .wanted = bare_link,
    },
    .{
        .input = "<a href=\"jav&#x61;script:alert(1)\">go</a>",
        .wanted = bare_link,
    },
    .{
        .input = "<a href=\" javascript:alert(1)\">go</a>",
        .wanted = bare_link,
    },
    .{
        .input = "<a href=\"java\tscript:alert(1)\">go</a>",
        .wanted = bare_link,
    },
    .{
        .input = "<a href=\"VBScript:x\">go</a>",
        .wanted = bare_link,
    },
    .{
        .input = "<a href=\"//evil.example\">go</a>",
        .wanted = bare_link,
    },
    .{
        .input = "<b title='a\"onmouseover=\"x'>t</b>",
        .wanted = "<b title=\"a&quot;onmouseover=&quot;x\">t</b>",
    },
};

const drawings = [_]Case{
    .{
        .input = "<svg viewBox=\"0 0 24 24\"><path d=\"M0 0\"/><path d=\"M1 1\"/></svg>",
        .wanted = "<svg viewbox=\"0 0 24 24\"><path d=\"M0 0\"/><path d=\"M1 1\"/></svg>",
    },
    .{
        .input = "<svg><title>Logo</title></svg>",
        .wanted = "<svg><title>Logo</title></svg>",
    },
    .{
        .input = "<svg><a><animate attributeName=\"href\" to=\"javascript:x\"/></a></svg>",
        .wanted = "<svg><a><animate to=\"javascript:x\"/></a></svg>",
    },
    .{
        .input = "<svg><animate attributeName=\"onclick\" to=\"x\"/></svg>",
        .wanted = "<svg><animate to=\"x\"/></svg>",
    },
    .{
        .input = "<svg><animate attributeName=\"opacity\" to=\"0\"/></svg>",
        .wanted = "<svg><animate attributename=\"opacity\" to=\"0\"/></svg>",
    },
    .{
        .input = "<svg><use href=\"https://evil/x.svg#a\"/></svg>",
        .wanted = "<svg><use/></svg>",
    },
    .{
        .input = "<svg><linearGradient id=\"g\"/><rect fill=\"url(#g)\"/><use href=\"#g\"/></svg>",
        .wanted = "<svg><lineargradient id=\"svg-g\"/><rect fill=\"url(#svg-g)\"/>" ++
            "<use href=\"#svg-g\"/></svg>",
    },
    .{
        .input = "<svg><rect fill=\"url(https://evil/p)\"/></svg>",
        .wanted = "<svg><rect/></svg>",
    },
    .{
        .input = "<svg><style>*{}</style><rect style=\"x\"/></svg>",
        .wanted = "<svg><rect/></svg>",
    },
    .{
        .input = "<svg><foreignObject><img src=x onerror=y></foreignObject></svg>",
        .wanted = "<svg></svg>",
    },
    .{
        .input = "<svg><p>hi</p><script>x</script></svg>",
        .wanted = "<svg>hi</svg>",
    },
    .{
        .input = "<svg><rect/></svg>x",
        .profile = .inline_text,
        .wanted = "x",
    },
    .{
        .input = "<svg><image href=\"data:image/svg+xml,x\"/>" ++
            "<image href=\"data:image/png;b\"/></svg>",
        .wanted = "<svg><image/><image href=\"data:image/png;b\"/></svg>",
    },
    .{
        .input = "<svg><a href=\"javascript:x\"><text>t</text></a></svg>",
        .wanted = "<svg><a><text>t</text></a></svg>",
    },
};

const kept = [_]Case{
    .{
        .input = "<b>bold</b> & <i>it</i>",
        .wanted = "<b>bold</b> &amp; <i>it</i>",
    },
    .{
        .input = "<a href='https://example.com/?a=1&amp;b=2'>x</a>",
        .wanted = "<a href=\"https://example.com/?a=1&amp;b=2\">x</a>",
    },
    .{
        .input = "<h2>Title</h2>",
        .profile = .inline_text,
        .wanted = "Title",
    },
    .{
        .input = "<h2>Title</h2>",
        .wanted = "<h2>Title</h2>",
    },
    .{
        .input = "<b>open",
        .wanted = "<b>open</b>",
    },
    .{
        .input = "</b>stray",
        .wanted = "stray",
    },
    .{
        .input = "a < b > c",
        .wanted = "a &lt; b &gt; c",
    },
    .{
        .input = "<b><i>x</b>y",
        .wanted = "<b><i>x</i></b>y",
    },
    .{
        .input = "<unknown>kept text</unknown>",
        .wanted = "kept text",
    },
    .{
        .input = "&copy; &#169; &bogus",
        .wanted = "&copy; &#169; &amp;bogus",
    },
    .{
        .input = "<br/><hr>",
        .wanted = "<br><hr>",
    },
};

/// An author's own markup comes out as it went in: nothing taken, nothing added.
const authored = [_][]const u8{
    "<p><a href=\"tel:+48123456789\">call</a> <a href=\"sms:+48123456789\">text</a></p>",
    "<a href=\"#about\">About</a><h2 id=\"about\">About</h2>",
    "<a href=\"mailto:a@example.com\">write</a>",
    "<a href=\"https://example.com\" target=\"_blank\">x</a>",
    "<a href=\"https://example.com\" rel=\"sponsored\" target=\"_blank\">x</a>",
    "<section aria-labelledby=\"t\" role=\"region\"><h2 id=\"t\">T</h2></section>",
    "<img src=\"/media/a.jpg\" srcset=\"/media/a.jpg?w=400 400w, /media/a.jpg?w=800 800w\" " ++
        "sizes=\"(min-width: 40em) 50vw, 100vw\" alt=\"A\" width=\"800\" height=\"600\" " ++
        "loading=\"lazy\" decoding=\"async\" fetchpriority=\"high\">",
    "<picture><source srcset=\"/a.avif 1x,https://cdn.example/b.avif 2x\" " ++
        "type=\"image/avif\" media=\"(min-width: 40em)\" sizes=\"100vw\" width=\"8\" " ++
        "height=\"6\"><img src=\"/a.jpg\" alt=\"\"></picture>",
    "<video src=\"/media/a.mp4\" poster=\"/media/a.jpg\" controls=\"\" width=\"640\" " ++
        "height=\"360\" preload=\"none\" loop=\"\" muted=\"\" autoplay=\"\" " ++
        "playsinline=\"\"></video>",
    "<video controls=\"\"><source src=\"https://cdn.example/a.webm\" type=\"video/webm\">" ++
        "<track src=\"/a.vtt\" kind=\"captions\" srclang=\"en\" label=\"English\" default=\"\">" ++
        "<p>Watch it <a href=\"/a.mp4\">here</a></p></video>",
    "<audio src=\"/a.mp3\" controls=\"\" preload=\"metadata\" loop=\"\" muted=\"\" " ++
        "autoplay=\"\"></audio>",
    "<main><nav aria-label=\"Main\"><ul><li value=\"3\">x</li></ul></nav></main>",
    "<details open=\"\"><summary>More</summary><p>text</p></details>",
    "<table><colgroup><col span=\"2\"></colgroup><tr><th scope=\"col\">h</th></tr></table>",
    "<p id=\"publr-cloud\">Publr's own ids are only the ones it looks up</p>",
};

/// What the attributes and tags a body keeps could carry against the page.
const hostile_authored = [_]Case{
    .{
        .input = "<img srcset=\"javascript:alert(1) 1x\">",
        .wanted = "<img>",
    },
    .{
        .input = "<img srcset=\"/a.jpg 1x, data:image/svg+xml;base64,PHN2Zz4= 2x\">",
        .wanted = "<img>",
    },
    .{
        .input = "<img srcset=\"/a.jpg 1x,//evil.example/b.jpg 2x\">",
        .wanted = "<img>",
    },
    .{
        .input = "<img srcset=\"/a.jpg 1x, &#106;avascript:alert(1) 2x\">",
        .wanted = "<img>",
    },
    .{
        .input = "<img srcset=\"/a.jpg 1x,\n\tjava&#9;script:x 2x\">",
        .wanted = "<img>",
    },
    // A browser reads the parentheses as one descriptor, so its next address starts later.
    .{
        .input = "<img srcset=\"/a.jpg (,/b),data:text/html,x 1x\">",
        .wanted = "<img>",
    },
    .{
        .input = "<picture><source src=\"/x.mp4\" srcset=\"javascript:x\" onerror=\"x\">" ++
            "</picture>",
        .wanted = "<picture><source src=\"/x.mp4\"></picture>",
    },
    .{
        .input = "<video src=\"javascript:x\" poster=\"data:image/svg+xml,x\" onplay=\"x()\" " ++
            "style=\"top:0\" controls>t</video>",
        .wanted = "<video controls=\"\">t</video>",
    },
    .{
        .input = "<video src=\"//evil.example/a.mp4\" poster=\"//evil.example/a.jpg\"></video>",
        .wanted = "<video></video>",
    },
    .{
        .input = "<video src=\"data:video/mp4;base64,x\" poster=\"java&#9;script:x\"></video>",
        .wanted = "<video></video>",
    },
    .{
        .input = "<audio src=\"&#106;avascript:x\" onerror=\"x\"><source src=\"//evil/a.mp3\">" ++
            "<source src=\"data:audio/mp3,x\" onerror=\"x\"><track src=\"javascript:x\" " ++
            "onload=\"x\" default></audio>",
        .wanted = "<audio><source><source><track default=\"\"></audio>",
    },
    // What stands in for a player that does not run is a body as any other.
    .{
        .input = "<video><script>alert(1)</script><p onclick=\"x\">a</p><iframe src=\"/x\">" ++
            "</iframe><a href=\"javascript:x\">b</a><img src=\"x\" onerror=\"x\"></video>",
        .wanted = "<video><p>a</p><a>b</a><img src=\"x\"></video>",
    },
    .{
        .input = "<video src=\"/a.mp4\"><script>alert(1)",
        .wanted = "<video src=\"/a.mp4\"></video>",
    },
    .{
        .input = "<video src=\"/a.mp4\" controls>a</video><audio src=\"/a.mp3\">b</audio>",
        .wanted = "ab",
        .profile = .admin,
    },
    .{
        .input = "<video src=\"/a.mp4\" controls>a</video><audio src=\"/a.mp3\">b</audio>",
        .wanted = "ab",
        .profile = .inline_text,
    },
    .{
        .input = "<p aria-x\"onclick\"=\"alert(1)\" aria-label\u{0}=\"x\" aria-=\"y\">t</p>",
        .wanted = "<p>t</p>",
    },
    .{
        .input = "<p aria-label='\"><script>alert(1)</script>'>t</p>",
        .wanted = "<p aria-label=\"&quot;&gt;&lt;script&gt;alert(1)&lt;/script&gt;\">t</p>",
    },
    .{
        .input = "<p id='x\" onclick=\"alert(1)' role=\"&quot;>\">t</p>",
        .wanted = "<p id=\"x&quot; onclick=&quot;alert(1)\" role=\"&quot;&gt;\">t</p>",
    },
    .{
        .input = "<a id=\"Publr\">a</a><a id=\"&#80;ublr\">b</a><p id=\"publr-icon-cart\">c</p>",
        .wanted = "<a>a</a><a>b</a><p>c</p>",
    },
    .{
        .input = "<a id=\"x\" name=\"islands\" ping=\"https://evil/\" style=\"top:0\" " ++
            "data-x=\"y\">t</a>",
        .wanted = "<a id=\"x\">t</a>",
    },
    .{
        .input = "<a href=\"&#9;javascript:x\" target=\"_blank\" ONCLICK=x>t</a>",
        .wanted = "<a target=\"_blank\">t</a>",
    },
    .{
        .input = "<details ontoggle=\"x()\" open>t</details>",
        .wanted = "<details open=\"\">t</details>",
    },
    .{
        .input = "<form action=\"https://evil/\"><input name=\"p\"><button>Go</button></form>",
        .wanted = "Go",
    },
};

/// What the block editor stores (its annotations, a block's settings in a script) reaches
/// a page as the plain markup it stands for.
const editor_html = [_]Case{
    .{
        .input = "<p data-pb-block=\"paragraph\" data-pb-rich=\"body\" data-pb-id=\"b_1\">" ++
            "Hi <b>there</b></p>",
        .wanted = "<p>Hi <b>there</b></p>",
    },
    .{
        .input = "<h2 data-pb-block=\"heading\" class=\"text-3xl\">" ++
            "<script type=\"application/json\" data-pb-settings>{\"level\":2}</script>" ++
            "Title</h2>",
        .wanted = "<h2 class=\"text-3xl\">Title</h2>",
    },
};

fn expect_cases(cases: []const Case) !void {
    std.debug.assert(cases.len > 0);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    for (cases) |case| {
        const out = try sanitize(arena_state.allocator(), case.input, case.profile);

        std.testing.expectEqualStrings(case.wanted, out) catch |err| {
            std.debug.print("input: {s}\n", .{case.input});
            return err;
        };
    }
}

test "sanitize: scripts, handlers and dangerous addresses never survive" {
    try expect_cases(&hostile);
}

test "sanitize: inline SVG drawn, never running, loading or styling the page" {
    try expect_cases(&drawings);
}

test "sanitize: allowed markup kept and normalised, the rest as text" {
    try expect_cases(&kept);
}

test "sanitize: an author's own markup is kept as written, with nothing added" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    for (authored) |markup| {
        const out = try sanitize(arena_state.allocator(), markup, .content);

        try std.testing.expectEqualStrings(markup, out);
    }
}

test "sanitize: what an author's attributes carry never runs, loads elsewhere or escapes" {
    try expect_cases(&hostile_authored);
}

test "sanitize: a srcset longer than is read is dropped whole, never kept unread" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var input: std.Io.Writer.Allocating = .init(arena);

    try input.writer.writeAll("<img srcset=\"");

    for (0..64) |_| {
        try input.writer.writeAll("/a.jpg 1x,");
    }

    try input.writer.writeAll("data:text/html,x 2x\">");
    try std.testing.expectEqualStrings("<img>", try sanitize(arena, input.written(), .content));
}

test "sanitize: the block editor's annotations and settings never reach a page" {
    try expect_cases(&editor_html);
}

/// Pieces a hostile input is made of, mixed at random.
const pieces = [_][]const u8{
    "<",           ">",        "/",         "\"",     "'",
    "=",           " ",        "\t",        "&",      "#x6a;",
    "&#106;",      "script",   "SCRIPT",    "img",    "a",
    "svg",         "style",    "iframe",    "b",      "p",
    "onerror",     "onload",   "OnClick",   "href",   "src",
    "javascript:", "jav",      "ascript:",  "data:",  "alert(1)",
    "<!--",        "-->",      "<!",        "?>",     "\x00",
    "</",          "<script>", "</script>", "x",      "https://ok/",
    "srcset",      "source",   "picture",   "id",     "aria-label",
    "target",      ",",        "(",         "2x",     "//evil",
    "video",       "audio",    "track",     "poster", "onplay",
};

test "sanitize: random mixes of hostile pieces never yield a script, handler or bad address" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var prng = std.Random.DefaultPrng.init(0x5a417e);
    const random = prng.random();
    var input: [512]u8 = undefined;

    for (0..20_000) |_| {
        var length: u32 = 0;
        const count = random.intRangeAtMost(u32, 1, 24);

        for (0..count) |_| {
            const piece = pieces[random.uintLessThan(u32, pieces.len)];

            if (length + piece.len > input.len) {
                break;
            }

            @memcpy(input[length..][0..piece.len], piece);
            length += @intCast(piece.len);
        }

        const out = try sanitize(arena_state.allocator(), input[0..length], .content);

        try expect_safe(out, input[0..length]);
        _ = arena_state.reset(.retain_capacity);
    }
}

/// Every tag written is a kept one, with no `on…` attribute and no address that runs.
/// Text outside tags cannot open one: the sanitizer writes every other `<` as `&lt;`.
fn expect_safe(out: []const u8, input: []const u8) !void {
    std.debug.assert(out.len <= 1 << 16);

    var lowered: [4096]u8 = undefined;

    if (out.len > lowered.len) {
        return error.TestUnexpectedResult;
    }

    const text = std.ascii.lowerString(&lowered, out);
    var at: u32 = 0;

    while (std.mem.indexOfScalarPos(u8, text, at, '<')) |start| {
        const end = std.mem.indexOfScalarPos(u8, text, start, '>') orelse text.len;
        const tag = text[start..end];

        at = @intCast(end);

        if (unsafe_tag(tag)) {
            std.debug.print("input: {s}\noutput: {s}\n", .{ input, out });
            return error.TestUnexpectedResult;
        }
    }
}

fn unsafe_tag(tag: []const u8) bool {
    std.debug.assert(tag.len > 0 and tag[0] == '<');

    const banned = [_][]const u8{
        "<script",
        "<style",
        "<iframe",
        "<foreignobject",
        "\"javascript:",
        "\"jav&",
        "<!--",
        "href=\"data:image/svg",
        "href=\"http",
        "attributename=\"h",
        "srcset=\"//",
        "srcset=\"data:",
        " src=\"//",
        " src=\"data:",
        "poster=\"//",
        "poster=\"data:",
        ", //",
        ", javascript:",
    };

    for (banned) |word| {
        if (std.mem.indexOf(u8, tag, word) != null) {
            return true;
        }
    }

    return handler_named(tag);
}

/// Whether an attribute's own name starts with `on`; a value may hold the words.
fn handler_named(tag: []const u8) bool {
    std.debug.assert(tag.len > 0);

    var quoted = false;

    for (tag, 0..) |char, index| {
        if (char == '"') {
            quoted = !quoted;
        } else if (!quoted and std.mem.startsWith(u8, tag[index..], " on")) {
            return true;
        }
    }

    return false;
}

test "sanitize: the admin profile keeps the admin's classes and site images, marks links away" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const input =
        \\<div class="fixed inset-0 z-50 muted" style="top:0" id="x"><p class="warning">Hi</p>
        \\<p role="dialog" aria-label="x">a</p><nav>n</nav>
        \\<picture><source srcset="/a 1x"></picture>
        \\<img src="https://tracker.example/p.gif"><img src="/media/logo.png">
        \\<a href="https://example.com" rel="opener">site</a>
        \\<a href="/admin/plugin/notes/entries">page</a>
        \\<svg><circle r="4"/></svg></div>
    ;
    const out = try sanitize(arena, input, .admin);

    try std.testing.expect(std.mem.indexOf(u8, out, "<div class=\"muted\">") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "<p class=\"warning\">") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "fixed") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "style") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "id=") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "tracker") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "<p>a</p>n\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "<img src=\"/media/logo.png\">") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "rel=\"opener\"") == null);
    const away = "href=\"https://example.com\" target=\"_blank\"";
    const page = "<a href=\"/admin/plugin/notes/entries\" rel=\"nofollow noopener\">";

    try std.testing.expect(std.mem.indexOf(u8, out, away) != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "data-external") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, page) != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "<svg") == null);
}
