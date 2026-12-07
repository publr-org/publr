//! A record a visitor's browser sealed before sending it with an operation's input
//! (`publr.Sealed`): its layout and size checked, kept as a record of the plugin's own type
//! with its title in clear, before the operation runs with a reference to it.
const operation = @import("../../operation.zig");
const upload = @import("../../model/upload.zig");

pub const TakeSealed = struct {
    pub const name = "record.take_sealed";
    pub const operator_only = true;
    pub const description = "Keep a record a visitor's browser sealed with an operation's input";
    pub const details =
        \\Core only: what an app's form address runs for each sealed record of a
        \\`multipart/form-data` call, before the operation. The field's rule (`.fields`) names a
        \\record type of the operation's plugin in a vault that is end to end. Only the sealed
        \\record's layout and size are checked: nobody here can read it. It is kept as a record
        \\of that type holding the title in clear and the sealed fields as they came, opened only
        \\with the sender's key. A wrong one is `Invalid`, its problem on the field.
    ;
    pub const kind: operation.Kind = .write;
    pub const In = struct {
        operation: []const u8,
        field: []const u8,
        upload: []const u8,
        title: []const u8 = "",
    };
    pub const Out = upload.Sealed;
    pub const example: In = .{
        .operation = "jobs.write_letter",
        .field = "letter",
        .upload = "a1b2c3d4e5f6a7b8c9d0",
        .title = "Ann Kowalska",
    };
    pub const example_out: Out = .{
        .id = "0190a1b2c3d40001a1b2c3d4",
        .title = "Ann Kowalska",
    };
    pub const field_docs: operation.Docs(In) = .{
        .operation = "The operation the record was sent to",
        .field = "Its input field taking the sealed record",
        .upload = "The upload's token: where its sealed bytes wait",
        .title = "Its title, in clear; the type's name when none was given",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .id = "The record kept, of the field's type",
        .title = "Its title",
        .sealed = "Always empty: what was sealed stays with the record",
    };
};
