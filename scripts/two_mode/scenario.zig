//! The calls the two-mode check makes of both projects: every operation, hook, event,
//! permission, type, field group and role the fixture plugins declare, as each kind of
//! caller, the refusals and failures included.
const admin = "admin@example.com";
const editor = "editor@example.com";
const password = "two mode password";
const points = "[{\"across\":1,\"down\":2}]";
const mottoed = "{\"handle\":\"mottoed\",\"name\":\"Mottoed\",\"kind\":\"component\"," ++
    "\"title_field\":\"\",\"group\":{\"location\":[{\"rules\":[{\"field\":\"destination\"," ++
    "\"value\":\"user\"},{\"field\":\"sampler.has_motto\",\"value\":\"yes\"}]}]}," ++
    "\"fields\":[{\"name\":\"since\",\"label\":\"Since\",\"kind\":\"string\"}]}";

/// A place is kept as its JSON text.
const visit = "{\"note\":\"Lunch\",\"place\":" ++
    "\"{\\\"name\\\":\\\"Warsaw\\\",\\\"lat\\\":52.23,\\\"lng\\\":21.01}\"}";
const lost = "{\"note\":\"Lost\",\"place\":" ++
    "\"{\\\"name\\\":\\\"Nowhere\\\",\\\"lat\\\":95,\\\"lng\\\":0}\"}";

/// A salutation carrying sampler's parcel group, placed on greeter's type.
const weighed = "{\"note\":\"Parcel\",\"sampler_1\":{\"weight\":\"{\\\"grams\\\":120}\"}}";
const negative = "{\"note\":\"Parcel\",\"sampler_1\":{\"weight\":\"{\\\"grams\\\":-1}\"}}";

/// The same in both modes before any step: the first admin and an editor.
pub const setup = [_][]const []const u8{
    &.{ "project", "init", "--email", admin, "--display_name", "Admin", "--password", password },
    &.{
        "--as",           admin,    "user",       "create", "--email", editor,
        "--display_name", "Editor", "--password", password, "--roles", "editor",
    },
};

pub const steps = [_][]const []const u8{
    // greeter: a write and a read an editor's role grants, a permission, an after hook.
    &.{ "--as", admin, "greeter", "greet", "--note", "hello" },
    &.{ "--as", editor, "greeter", "greet", "--note", "hi from the editor" },
    &.{ "--as", editor, "greeter", "count" },
    &.{ "greeter", "count" },
    &.{ "--as", admin, "greeter", "greet", "--note", "nobody" },
    &.{ "--as", admin, "greeter", "greet", "--note", "" },
    &.{ "--as", admin, "greeter", "people" },
    &.{ "--as", editor, "greeter", "people" },
    &.{ "--as-admin", "greeter", "count" },
    &.{ "greeter", "greet", "--help" },
    // farewell: nothing asked for.
    &.{ "--as", admin, "farewell", "say", "--who", "Ada" },
    &.{ "--as", admin, "farewell", "last" },
    &.{ "--as", editor, "farewell", "say" },
    // sampler: an open operation, every field shape, a before hook, an event hook.
    &.{ "sampler", "hello", "--who", "stranger" },
    &.{ "--as", editor, "sampler", "hello" },
    // A deprecated operation: every caller told, the same both ways.
    &.{ "sampler", "hi", "--who", "stranger" },
    // What it reads of visitors' requests: none brought a referral to the command line.
    &.{ "--as", admin, "sampler", "referral" },
    // Its type of user, listed with core's own.
    &.{ "--as", admin, "user_type", "list" },
    // A `define` operation untrusted callers reach, its ready answer letting in the signed in.
    &.{ "sampler", "wave", "--who", "stranger" },
    &.{ "--as", editor, "sampler", "wave", "--who", "Ada" },
    // Its `.validate` refusing: every problem beside its field, the same both ways.
    &.{ "--as", editor, "sampler", "wave", "--who", "" },
    // A type's own flow, moved by name: the same in both builds.
    &.{ "--as", admin, "sampler", "submit", "--text", "Looks good" },
    // The record's own `validate`, run by its plugin's hooks wherever the plugin runs.
    &.{ "--as", admin, "sampler", "submit", "--text", "spam" },
    // A value applied under a name and changed by a `*` modifier: 3 doubled to 6 both ways.
    &.{ "--as", admin, "sampler", "measure", "--text", "abc" },
    // Its ledger: a tip moved once though sent twice, a spend past the floor refused, its
    // accounts read and the books checked, and a person never writing on it.
    &.{ "--as", admin, "sampler", "tip", "--id", "t1", "--points", "5" },
    &.{ "--as", admin, "sampler", "tip", "--id", "t1", "--points", "5" },
    &.{ "--as", admin, "ledger", "accounts", "--plugin", "sampler" },
    &.{ "--as", admin, "ledger", "check" },
    &.{ "--as", admin, "ledger", "open", "--name", "held", "--unit", "PLN" },
    // Its tallies walked back a page at a time, more than two pages of them, every way.
    &.{ "--as", admin, "sampler", "tally", "--word", "pine", "--count", "450" },
    // A computed field: worked out when kept, again when a tally it counted is kept, never
    // taken from a save.
    &.{ "--as", admin, "sampler", "basket", "--word", "fern" },
    // A list of the plugin's own, a few kibibytes held.
    &.{ "--as", admin, "sampler", "hoard", "--count", "300" },
    // A job the plugin's code queues, listed for the operator the same in both builds.
    &.{ "--as", admin, "sampler", "later", "--note", "Remember" },
    &.{ "--as", admin, "job", "list" },
    &.{
        "--as",
        admin,
        "sampler",
        "echo",
        "--text",
        "words",
        "--count",
        "-3",
        "--ratio",
        "2.5",
        "--flag",
        "true",
        "--tags",
        "a,b",
        "--mood",
        "loud",
        "--maybe",
        "7",
        "--points",
        points,
    },
    &.{ "--as", admin, "sampler", "echo" },
    &.{ "--as", admin, "sampler", "echo", "--mood", "angry" },
    &.{ "--as", admin, "sampler", "echo", "--count", "many" },
    &.{ "--as", admin, "sampler", "echo", "--maybe", "null" },
    &.{ "--as", admin, "sampler", "echo", "text" },
    &.{ "--as", admin, "sampler", "echo", "--nope", "x" },
    // A list given again adds to it, as a comma or a JSON array does.
    &.{ "--as", admin, "sampler", "echo", "--tags", "a", "--tags", "b" },
    &.{ "--as", admin, "sampler", "echo", "--tags", "[\"a,b\",\"c\"]", "--tags", "d,e" },
    &.{ "--as", admin, "sampler", "echo", "--tags", "", "--tags", "a" },
    &.{ "--as", admin, "sampler", "echo", "--tags", "" },
    &.{ "--as", admin, "sampler", "echo", "--moods", "calm", "--moods", "loud,calm" },
    // A yes-or-no flag alone says yes, last or before another; any other needs its value.
    &.{ "--as", admin, "sampler", "echo", "--flag" },
    &.{ "--as", admin, "sampler", "echo", "--flag", "--text", "words" },
    &.{ "--as", admin, "sampler", "echo", "--flag", "false", "--text", "words" },
    &.{ "--as", admin, "sampler", "echo", "--flag", "maybe" },
    &.{ "--as", admin, "sampler", "echo", "--maybe" },
    // A name's `_` written `-`, and as it is.
    &.{ "--as", admin, "sampler", "echo", "--last-words", "bye" },
    &.{ "--as", admin, "sampler", "echo", "--last_words", "bye" },
    &.{ "--as", admin, "sampler", "echo", "--last-word", "bye" },
    &.{ "--as", admin, "sampler", "note" },
    &.{ "sampler", "echo", "--help" },
    // Zig's base64 encoder inside the plugin: an installed build must carry it whole.
    &.{ "--as", admin, "sampler", "encode", "--text", "hello, wasm" },
    &.{ "--as", editor, "sampler", "note", "--note", "not mine" },
    &.{ "--as", admin, "sampler", "note", "--note", "quiet words" },
    &.{ "--as", admin, "sampler", "note", "--note", "more" },
    &.{ "--as", admin, "sampler", "logs" },
    // A page of its own: refused the same both ways. What it draws differs until the
    // sandbox gets the admin's layouts through the host.
    &.{ "--as", editor, "sampler", "page" },
    &.{ "--as", admin, "sampler", "reference", "--query", "api=before" },
    // A display hook: how people see the notes, never what is stored.
    &.{ "--as", admin, "record", "shown", "--type", "sampler.sample_note" },
    &.{ "--as", admin, "record", "list", "--type", "sampler.sample_note" },
    &.{ "--as", admin, "sampler", "note", "--help" },
    // What the plugins declared, as the project now holds it.
    &.{ "--as", admin, "record", "list", "--type", "greeter.salutation" },
    &.{ "--as", admin, "record", "list", "--type", "sampler.sample_note" },
    &.{ "--as", admin, "content_type", "get", "--handle", "sampler.sample_note" },
    // The same definition read by the plugin's own code: typed, laid out, both ways alike.
    &.{ "--as", admin, "sampler", "outline" },
    &.{ "--as", admin, "custom_fields", "get", "--group", "sampler" },
    &.{ "--as", admin, "role", "list" },
    // The variant dimension sampler declares, read and chosen through core's own operations.
    &.{ "--as", admin, "record", "list", "--type", "sampler.sample_note", "--edition", "print" },
    &.{ "--as", admin, "record", "list", "--type", "sampler.sample_note", "--edition", "nope" },
    &.{ "--as", admin, "secret", "list" },
    &.{ "--as", admin, "content_type", "get", "--handle", "greeter.salutation" },
    // Its own field group written, and a group its location rule places on accounts with a
    // motto: the rule runs where the plugin runs.
    &.{ "--as", admin, "sampler", "motto", "--user", admin, "--motto", "Keep notes" },
    &.{ "--as", admin, "custom_fields", "create", "--group", "mottoed", "--definition", mottoed },
    &.{ "--as", admin, "user", "get", "--user", admin },
    &.{ "--as", admin, "user", "get", "--user", editor },
    &.{ "--as", admin, "user", "list" },
    // A type whose field is the sampler's own kind: its `.validate` runs where the plugin runs.
    &.{ "--as", admin, "record", "create", "--type", "sampler.sample_visit", "--document", visit },
    &.{ "--as", admin, "record", "create", "--type", "sampler.sample_visit", "--document", lost },
    &.{ "--as", admin, "record", "list", "--type", "sampler.sample_visit" },
    // Its field group on greeter's type: the weight's `.validate` runs where sampler runs.
    &.{ "--as", admin, "record", "create", "--type", "greeter.salutation", "--document", weighed },
    &.{ "--as", admin, "record", "create", "--type", "greeter.salutation", "--document", negative },
    &.{ "--as", admin, "record", "list", "--type", "greeter.salutation" },
    // Its Set up question, asked through its form page's read and save, which refuse what
    // does not fit. Only an installed plugin's steps wait for the Set up flow: a compiled-in
    // one has no install, so `plugin setup_ready` differs by design and is not compared.
    &.{ "--as", admin, "sampler", "greeting" },
    &.{ "--as", admin, "sampler", "save_greeting", "--words", "Welcome" },
    &.{ "--as", admin, "sampler", "save_greeting", "--words", "" },
    // The least and the most its whole number may be, and its decimal, plain and in the
    // quotes `--help` shows; then each past what it holds, refused by the field's name.
    &.{ "--as", admin, "sampler", "save_greeting", "--words", "Hi", "--times", "0" },
    &.{ "--as", admin, "sampler", "save_greeting", "--words", "Hi", "--times", "255" },
    &.{ "--as", admin, "sampler", "save_greeting", "--words", "Hi", "--pace", "\"0.5\"" },
    &.{ "--as", admin, "sampler", "save_greeting", "--words", "Hi", "--pace", "1.5" },
    &.{ "--as", admin, "sampler", "save_greeting", "--words", "Hi", "--times", "256" },
    &.{ "--as", admin, "sampler", "save_greeting", "--words", "Hi", "--times", "-1" },
    &.{ "--as", admin, "sampler", "save_greeting", "--words", "Hi", "--pace", "0.55" },
    &.{ "--as", admin, "sampler", "save_greeting", "--words", "Hi", "--pace", "\"0.55\"" },
    &.{ "--as", admin, "sampler", "save_greeting", "--words", "Hi", "--pace", "slow" },
    &.{ "sampler", "save_greeting", "--help" },
    &.{ "--as", admin, "sampler", "greeting" },
    // A plugin's command list: greeter's; the sampler's also lists `settings`, compiled in
    // only.
    &.{ "greeter", "--help" },
};
