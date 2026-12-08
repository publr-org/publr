//! A chat between two people, end-to-end encrypted, for the tests of vaults with members.
//!
//! A chat (`chat.chat`) is a record like any other: its title says who talks, it holds its own
//! vault (`chat.conversations`, opened for it) as a value, and its `messages` are every
//! message pointing at it. The vault's key is made in the first member's browser and wrapped
//! for both members' public keys (`vault.let_in`). A message is a record sealed in its
//! sender's browser with that key (`app.chat.send`), its chat and sender in clear; only the
//! two of them read its text, never the site, its staff or this plugin. Who is typing, and
//! up to when each has had and read the messages, is kept per member (`chat.member`).
const std = @import("std");
const publr = @import("publr");

const manifest: publr.Manifest = .{
    .name = "chat",
    .version = "0.6.0",
};

/// A chat's own vault: only its members' devices open it.
pub const Conversations = publr.vault.define(.{
    .name = "chat.conversations",
    .encrypted = .end_to_end,
});

/// Chat
///
/// Two people talking: what they write is in the chat's vault, never here in clear.
pub const Chat = struct {
    /// Title
    title: []const u8,
    /// First
    first: publr.Account,
    /// Second
    second: publr.Account,
    /// Vault
    vault: ?publr.vault.Held = null,
    /// Messages
    messages: []const publr.record.AnyRef = &.{},
};

pub const Chats = publr.record.define(Chat, .{
    .name = "chat.chat",
    .title_field = .title,
    // Who is in a chat is the plugin's to say: people see it, never change it.
    .fields = .{
        .title = .{
            .read_only = true,
        },
        .first = .{
            .read_only = true,
        },
        .second = .{
            .read_only = true,
        },
        .messages = .{
            .read_only = true,
            .kind = "virtual",
            .options = .{
                .virtual = "referenced_by",
                .to = &.{"chat.message"},
                .via = "chat",
            },
        },
    },
});

/// Message
///
/// What someone wrote: encrypted in their browser with the chat's key; its chat and sender
/// in clear.
pub const Message = struct {
    /// From
    from: []const u8,
    /// Text
    text: []const u8 = "",
    /// Chat
    chat: ?Chats.Ref = null,
};

pub const Messages = publr.record.define(Message, .{
    .name = "chat.message",
    .title_field = .from,
    .vault = Conversations,
});

/// Where one member of a chat is: their name, whether they are typing, and up to when they
/// have had and read its messages.
pub const Member = struct {
    /// Chat
    chat: Chats.Ref,
    /// Person
    person: publr.Account,
    /// Name
    name: []const u8,
    /// When they last typed; none when they are not typing
    typing_at: ?publr.Time = null,
    /// When their page last had the messages: everything sent before is delivered
    delivered_at: ?publr.Time = null,
    /// When they last looked at the chat: everything sent before is read
    read_at: ?publr.Time = null,
    /// When the chat's newest message was sent, by either of them
    last_at: ?publr.Time = null,
};

pub const Members = publr.record.define(Member, .{
    .name = "chat.member",
    .internal = true,
    .indexed = &.{ .chat, .person },
});

const Nothing = struct {};

/// Someone to talk with.
pub const Person = struct {
    /// Their account
    id: []const u8,
    /// Their name
    name: []const u8,
};

pub const PeopleOut = struct {
    /// Everyone else on the site
    people: []const Person,
};

/// List the people to talk with
///
/// Anyone signed in: everyone else with an account.
///
/// Example:
///   in: {}
///   out: { "people": [ { "id": "0190a1b2c3d40001a1b2c3d4", "name": "Ben" } ] }
pub const People = publr.operation.define(Nothing, PeopleOut, .{
    .name = "people",
    .kind = .read,
    .untrusted_callers = true,
    .run = people,
});

fn people(ctx: *publr.Ctx, _: Nothing) publr.Error!PeopleOut {
    const me = ctx.caller().account() orelse return error.Denied;
    // Its own grant to see names, not the member's: members see no list of accounts.
    const plugin_self = try ctx.as_plugin();
    const everyone = try plugin_self.call(publr.operations.user.Options, .{});
    var listed = publr.List(Person).init(ctx);

    std.debug.assert(me.id.len > 0);

    for (everyone.users) |user| {
        if (!std.mem.eql(u8, user.id, me.id)) {
            try listed.append(.{
                .id = user.id,
                .name = user.label,
            });
        }
    }

    return .{
        .people = listed.items(),
    };
}

/// One conversation, as its member sees it.
pub const Talk = struct {
    /// The conversation: what its vault is opened for
    id: []const u8,
    /// Who it is with
    with: []const u8,
    /// Their name
    with_name: []const u8,
    /// When its newest message was sent; none before the first
    last_at: ?publr.Time = null,
    /// Up to when the caller has read it; none yet
    read_at: ?publr.Time = null,
};

pub const TalksOut = struct {
    /// The caller's conversations
    conversations: []const Talk,
};

/// List your conversations
///
/// Anyone signed in: the conversations they are in.
///
/// Example:
///   in: {}
///   out: { "conversations": [ { "id": "0190a1b2c3d40002a1b2c3d4",
///     "with": "0190a1b2c3d40001a1b2c3d4", "with_name": "Ben" } ] }
pub const Talks = publr.operation.define(Nothing, TalksOut, .{
    .name = "conversations",
    .kind = .read,
    .untrusted_callers = true,
    .run = talks,
});

fn talks(ctx: *publr.Ctx, _: Nothing) publr.Error!TalksOut {
    const me = ctx.caller().account() orelse return error.Denied;
    var listed = publr.List(Talk).init(ctx);

    std.debug.assert(me.id.len > 0);

    var mine = Members.where(ctx, .person, me);

    while (try mine.next()) |member| {
        const pair = try pair_of(ctx, member.value.chat.id, me.id);

        try listed.append(.{
            .id = member.value.chat.id,
            .with = pair.theirs.value.person.id,
            .with_name = pair.theirs.value.name,
            .last_at = pair.mine.value.last_at,
            .read_at = pair.mine.value.read_at,
        });
    }

    return .{
        .conversations = listed.items(),
    };
}

/// A chat's two members, the caller's first; not found for anyone else.
const Pair = struct {
    mine: Members.Held,
    theirs: Members.Held,
};

fn pair_of(ctx: *publr.Ctx, chat: []const u8, me: []const u8) publr.Error!Pair {
    std.debug.assert(me.len > 0);

    if (chat.len == 0) {
        return error.NotFound;
    }

    var mine: ?[]const u8 = null;
    var theirs: ?[]const u8 = null;
    var both = Members.where(ctx, .chat, chat);

    while (try both.next()) |member| {
        const id = try ctx.print("{s}", .{member.id});

        if (std.mem.eql(u8, member.value.person.id, me)) {
            mine = id;
        } else {
            theirs = id;
        }
    }

    return .{
        .mine = try Members.get(ctx, mine orelse return error.NotFound, .{}),
        .theirs = try Members.get(ctx, theirs orelse return error.NotFound, .{}),
    };
}

pub const StartIn = struct {
    /// Who to talk with
    with: []const u8,
};

/// Start a conversation
///
/// Anyone signed in, with someone else: the conversation the two have, made the first time.
/// Their browser then makes its vault and lets both in.
///
/// Example:
///   in: { "with": "0190a1b2c3d40001a1b2c3d4" }
///   out: { "id": "0190a1b2c3d40002a1b2c3d4", "with": "0190a1b2c3d40001a1b2c3d4",
///     "with_name": "Ben" }
pub const Start = publr.operation.define(StartIn, Talk, .{
    .name = "start",
    .kind = .write,
    .untrusted_callers = true,
    .run = start,
});

fn start(ctx: *publr.Ctx, in: StartIn) publr.Error!Talk {
    const me = ctx.caller().account() orelse return error.Denied;

    std.debug.assert(me.id.len > 0);

    if (in.with.len == 0 or std.mem.eql(u8, in.with, me.id)) {
        return error.Invalid;
    }

    for ((try talks(ctx, .{})).conversations) |talk| {
        if (std.mem.eql(u8, talk.with, in.with)) {
            return talk;
        }
    }

    // Its own grant to see names and keep chats, not the member's.
    const plugin_self = try ctx.as_plugin();
    const names = try plugin_self.call(publr.operations.user.Options, .{});
    const mine = name_of(names.users, me.id) orelse return error.Invalid;
    const theirs = name_of(names.users, in.with) orelse return error.NotFound;
    const title = try ctx.print("{s} and {s}", .{ mine, theirs });
    const id = try Chats.create(plugin_self, .{
        .title = title,
        .first = me,
        .second = .{
            .id = in.with,
        },
    });
    const made = try Chats.get(plugin_self, id, .{});

    // The chat's vault is opened for the chat itself: its id is the vault's.
    try Chats.save(plugin_self, made, .{
        .vault = publr.vault.Held{
            .id = id,
        },
    });
    // Live at once, as its messages are: a chat is never a draft to finish.
    _ = try Chats.transition(plugin_self, try Chats.get(plugin_self, id, .{}), .publish);
    _ = try Members.create(ctx, .{
        .chat = .{
            .id = id,
        },
        .person = me,
        .name = mine,
    });
    _ = try Members.create(ctx, .{
        .chat = .{
            .id = id,
        },
        .person = .{
            .id = in.with,
        },
        .name = theirs,
    });

    return .{
        .id = id,
        .with = in.with,
        .with_name = theirs,
    };
}

fn name_of(users: anytype, id: []const u8) ?[]const u8 {
    std.debug.assert(id.len > 0);

    for (users) |user| {
        if (std.mem.eql(u8, user.id, id)) {
            return user.label;
        }
    }

    return null;
}

pub const SendIn = struct {
    /// The conversation
    conversation: []const u8,
    /// The message, sealed in the sender's browser with the conversation's key
    message: publr.Sealed,
};

pub const SendOut = struct {
    /// The message kept
    message: []const u8,
};

/// Send a message
///
/// A member of the conversation, from a page that includes Publr's sealing script
/// (`/_app/vault.js`) with the form marked for the conversation's vault: the browser seals
/// the message with the conversation's key. Its sender's name is written as its title.
///
/// Example:
///   in: { "conversation": "0190a1b2c3d40002a1b2c3d4",
///     "message": { "id": "0190a1b2c3d40003a1b2c3d4", "title": "" } }
///   out: { "message": "0190a1b2c3d40003a1b2c3d4" }
pub const Send = publr.operation.define(SendIn, SendOut, .{
    .name = "send",
    .kind = .write,
    .untrusted_callers = true,
    .fields = .{
        .message = .{
            .type = "chat.message",
            .max_size = 16 << 10,
        },
    },
    .run = send,
});

fn send(ctx: *publr.Ctx, in: SendIn) publr.Error!SendOut {
    const me = ctx.caller().account() orelse return error.Denied;

    std.debug.assert(in.message.sealed.len == 0);

    const pair = try pair_of(ctx, in.conversation, me.id);
    const held = try Messages.get(ctx, in.message.id, .{});

    // Its sender and its chat, in clear: the text stays sealed.
    try Messages.save(ctx, held, .{
        .from = pair.mine.value.name,
        .chat = Chats.Ref{
            .id = in.conversation,
        },
    });

    // Kept published by Publr: the name goes live at once, as the message is.
    _ = try Messages.transition(ctx, try Messages.get(ctx, in.message.id, .{}), .publish);

    // Sent: no longer typing; the chat's newest message for both, and read by its sender.
    const now = ctx.now();

    try Members.save(ctx, pair.mine, .{
        .typing_at = null,
        .last_at = now,
        .read_at = now,
    });
    try Members.save(ctx, pair.theirs, .{
        .last_at = now,
    });

    return .{
        .message = in.message.id,
    };
}

/// How long a keystroke counts as typing, in milliseconds.
const typing_ms: i64 = 5000;

pub const ConversationIn = struct {
    /// The conversation
    conversation: []const u8,
};

pub const TypingOut = struct {
    /// Whether the other one typed in the last few seconds
    typing: bool,
};

fn own_pair(ctx: *publr.Ctx, conversation: []const u8) publr.Error!Pair {
    const me = ctx.caller().account() orelse return error.Denied;

    std.debug.assert(me.id.len > 0);

    return pair_of(ctx, conversation, me.id);
}

/// Say you are typing
///
/// A member of the conversation, as they type: the other sees it for a few seconds. Nothing
/// of what they write is sent.
///
/// Example:
///   in: { "conversation": "0190a1b2c3d40002a1b2c3d4" }
///   out: { "typing": false }
pub const Typing = publr.operation.define(ConversationIn, TypingOut, .{
    .name = "typing",
    .kind = .write,
    .untrusted_callers = true,
    .run = typing,
});

fn typing(ctx: *publr.Ctx, in: ConversationIn) publr.Error!TypingOut {
    const pair = try own_pair(ctx, in.conversation);
    const now = ctx.now();

    std.debug.assert(now.ms > 0);

    try Members.save(ctx, pair.mine, .{
        .typing_at = now,
    });

    return .{
        .typing = typing_now(pair.theirs.value, now),
    };
}

/// Whether the other one is typing
///
/// A member of the conversation: whether the other typed in the last few seconds.
///
/// Example:
///   in: { "conversation": "0190a1b2c3d40002a1b2c3d4" }
///   out: { "typing": true }
pub const IsTyping = publr.operation.define(ConversationIn, TypingOut, .{
    .name = "is_typing",
    .kind = .read,
    .untrusted_callers = true,
    .run = is_typing,
});

fn is_typing(ctx: *publr.Ctx, in: ConversationIn) publr.Error!TypingOut {
    const pair = try own_pair(ctx, in.conversation);

    return .{
        .typing = typing_now(pair.theirs.value, ctx.now()),
    };
}

fn typing_now(member: Member, now: publr.Time) bool {
    std.debug.assert(now.ms > 0);

    const at = member.typing_at orelse return false;

    return now.ms - at.ms < typing_ms;
}

pub const ReceiptIn = struct {
    /// The conversation
    conversation: []const u8,
    /// Whether the person looked at it, not only had it
    read: bool = false,
};

pub const ReceiptOut = struct {
    /// Always true
    kept: bool,
};

/// Say your page has the messages, or that you read them
///
/// A member of the conversation: everything sent in it so far is delivered to them, and with
/// `read`, read by them.
///
/// Example:
///   in: { "conversation": "0190a1b2c3d40002a1b2c3d4", "read": true }
///   out: { "kept": true }
pub const Receipt = publr.operation.define(ReceiptIn, ReceiptOut, .{
    .name = "receipt",
    .kind = .write,
    .untrusted_callers = true,
    .run = receipt,
});

fn receipt(ctx: *publr.Ctx, in: ReceiptIn) publr.Error!ReceiptOut {
    const pair = try own_pair(ctx, in.conversation);
    const now = ctx.now();

    std.debug.assert(now.ms > 0);

    try Members.save(ctx, pair.mine, .{
        .delivered_at = now,
        .read_at = if (in.read) now else pair.mine.value.read_at,
    });

    return .{
        .kept = true,
    };
}

pub const StatusOut = struct {
    /// Whether the other one typed in the last few seconds
    typing: bool,
    /// What the other's page has: everything sent before it is delivered; none yet
    delivered_at: ?publr.Time = null,
    /// What the other has looked at: everything sent before it is read; none yet
    read_at: ?publr.Time = null,
};

/// Where the other one is
///
/// A member of the conversation: whether the other is typing, and up to when your messages
/// are delivered to them and read.
///
/// Example:
///   in: { "conversation": "0190a1b2c3d40002a1b2c3d4" }
///   out: { "typing": false, "delivered_at": 1796680200000, "read_at": 1796680140000 }
pub const Status = publr.operation.define(ConversationIn, StatusOut, .{
    .name = "status",
    .kind = .read,
    .untrusted_callers = true,
    .run = status,
});

fn status(ctx: *publr.Ctx, in: ConversationIn) publr.Error!StatusOut {
    const pair = try own_pair(ctx, in.conversation);
    const theirs = pair.theirs.value;

    return .{
        .typing = typing_now(theirs, ctx.now()),
        .delivered_at = theirs.delivered_at,
        .read_at = theirs.read_at,
    };
}

const permissions = .{
    .{
        .key = "users.names",
        .reason = "Shows who you can talk with, and who wrote each message",
    },
};

pub const plugin = publr.plugin.define(manifest, .{
    .permissions = permissions,
    .records = &.{
        Chats,
        Messages,
        Members,
    },
    .operations = &.{ People, Talks, Start, Send, Typing, IsTyping, Receipt, Status },
});
