//! A file a visitor sends with an operation's input (`publr.Upload`): taken in by the site's
//! form address as it arrives, checked against the field's rule and kept as a private file of
//! the plugin's own media type, before the operation runs with a reference to it.
const operation = @import("../../operation.zig");
const upload = @import("../../model/upload.zig");

pub const Take = struct {
    pub const name = "media.take";
    pub const operator_only = true;
    pub const description = "Keep a file a visitor sent with an operation's input";
    pub const details =
        \\Core only: what an app's form address runs for each file of a `multipart/form-data`
        \\call, before the operation. The file must fit the rule of the operation's field
        \\(`.fields`): one of the kinds it accepts, judged by the file's contents, and no
        \\larger than its `.max_size`. It is kept as a private file of the field's media type,
        \\which the operation's plugin declares; only whoever may read that type opens it until
        \\a published record refers to it. A wrong file is `Invalid`, its problem on the field.
    ;
    pub const kind: operation.Kind = .write;
    pub const In = struct {
        operation: []const u8,
        field: []const u8,
        upload: []const u8,
        filename: []const u8,
    };
    pub const Out = upload.Upload;
    pub const example: In = .{
        .operation = "jobs.apply",
        .field = "cv",
        .upload = "a1b2c3d4e5f6a7b8c9d0",
        .filename = "cv.pdf",
    };
    pub const example_out: Out = .{
        .id = "0190a1b2c3d40001a1b2c3d4",
        .filename = "cv.pdf",
        .mime_type = "application/pdf",
        .size = 48213,
    };
    pub const field_docs: operation.Docs(In) = .{
        .operation = "The operation the file was sent to",
        .field = "Its input field taking the file",
        .upload = "The upload's token: where its bytes wait",
        .filename = "The file's name as the visitor's browser gave it",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .id = "The file's record, of the field's media type",
        .filename = "The file's name",
        .mime_type = "What its contents are",
        .size = "Its size in bytes",
    };
};
