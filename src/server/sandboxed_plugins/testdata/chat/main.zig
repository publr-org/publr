//! A chat between two people, end-to-end encrypted, for the tests of vaults with members.
//!
//! Each conversation has a vault of its own (`chat.conversations`, opened for the
//! conversation's id): its key is made in the first member's browser and wrapped for both
//! members' public keys (`vault.let_in`). A message is a record sealed in its sender's
//! browser with that key (`app.chat.send`); only the two of them read it, never the site,
//! its staff or this plugin. The site knows who talks to whom and when, nothing more.
const std = @import("std");
const publr = @import("publr");

const manifest: publr.Manifest = .{
    .name = "chat",
    .version = "0.2.0",
};

/// A conversation's own vault: only its members' devices open it.
pub const Conversations = publr.vault.define(.{
    .name = "chat.conversations",
    .encrypted = .end_to_end,
});

/// Message
///
/// What someone wrote: encrypted in their browser with the conversation's key.
pub const Message = struct {
    /// From
    from: []const u8,
    /// Text
    text: []const u8 = "",
};

pub const Messages = publr.record.define(Message, .{
    .name = "chat.message",
    .title_field = .from,
    .vault = Conversations,
});

/// Who talks with whom: its id is what the conversation's vault is opened for.
pub const Conversation = struct {
    /// Who started it
    first: publr.Account,
    /// Their name, as it was then
    first_name: []const u8,
    /// Who they talk with
    second: publr.Account,
    /// Their name, as it was then
    second_name: []const u8,
    /// When the first last typed; none when they are not typing
    first_typing_at: ?publr.Time = null,
    /// When the second last typed; none when they are not typing
    second_typing_at: ?publr.Time = null,
};

pub const Chats = publr.record.define(Conversation, .{
    .name = "chat.conversation",
    .internal = true,
    .indexed = &.{ .first, .second },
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

    var started = Chats.where(ctx, .first, me);

    while (try started.next()) |chat| {
        try listed.append(.{
            .id = chat.id,
            .with = chat.value.second.id,
            .with_name = chat.value.second_name,
        });
    }

    var asked = Chats.where(ctx, .second, me);

    while (try asked.next()) |chat| {
        try listed.append(.{
            .id = chat.id,
            .with = chat.value.first.id,
            .with_name = chat.value.first_name,
        });
    }

    return .{
        .conversations = listed.items(),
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

    const plugin_self = try ctx.as_plugin();
    const names = try plugin_self.call(publr.operations.user.Options, .{});
    const mine = name_of(names.users, me.id) orelse return error.Invalid;
    const theirs = name_of(names.users, in.with) orelse return error.NotFound;
    const id = try Chats.create(ctx, .{
        .first = me,
        .first_name = mine,
        .second = .{
            .id = in.with,
        },
        .second_name = theirs,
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

    const chat = Chats.get(ctx, in.conversation, .{}) catch return error.NotFound;
    const first = std.mem.eql(u8, chat.value.first.id, me.id);
    const second = std.mem.eql(u8, chat.value.second.id, me.id);

    if (!first and !second) {
        return error.NotFound;
    }

    const held = try Messages.get(ctx, in.message.id, .{});

    try Messages.save(ctx, held, .{
        .from = if (first) chat.value.first_name else chat.value.second_name,
    });

    // Sent: no longer typing.
    if (first) {
        try Chats.save(ctx, chat, .{
            .first_typing_at = null,
        });
    } else {
        try Chats.save(ctx, chat, .{
            .second_typing_at = null,
        });
    }

    // Kept published by Publr: the name goes live at once, as the message is.
    _ = try Messages.transition(ctx, try Messages.get(ctx, in.message.id, .{}), .publish);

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

const Own = struct {
    held: Chats.Held,
    first: bool,
};

/// The conversation, and which of its two the caller is; not found for anyone else.
fn own_chat(ctx: *publr.Ctx, conversation: []const u8) publr.Error!Own {
    const me = ctx.caller().account() orelse return error.Denied;
    const chat = Chats.get(ctx, conversation, .{}) catch return error.NotFound;
    const first = std.mem.eql(u8, chat.value.first.id, me.id);

    std.debug.assert(me.id.len > 0);

    if (!first and !std.mem.eql(u8, chat.value.second.id, me.id)) {
        return error.NotFound;
    }

    return .{
        .held = chat,
        .first = first,
    };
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
    const own = try own_chat(ctx, in.conversation);
    const now = ctx.now();

    std.debug.assert(now.ms > 0);

    if (own.first) {
        try Chats.save(ctx, own.held, .{
            .first_typing_at = now,
        });
    } else {
        try Chats.save(ctx, own.held, .{
            .second_typing_at = now,
        });
    }

    return other_typing(own.held.value, own.first, now);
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
    const own = try own_chat(ctx, in.conversation);

    return other_typing(own.held.value, own.first, ctx.now());
}

fn other_typing(chat: Conversation, first: bool, now: publr.Time) TypingOut {
    std.debug.assert(now.ms > 0);

    const at = if (first) chat.second_typing_at else chat.first_typing_at;

    return .{
        .typing = at != null and now.ms - at.?.ms < typing_ms,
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
        Messages,
        Chats,
    },
    .operations = &.{ People, Talks, Start, Send, Typing, IsTyping },
});
