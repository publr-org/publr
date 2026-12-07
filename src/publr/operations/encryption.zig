//! Sensitive data while `secret.key` is encrypted: `encryption.decrypt` opens the key with a
//! passkey so the server can decrypt sensitive data, `encryption.encrypt` makes it forget the
//! key again. The data itself is always encrypted where it is kept; these decide only whether
//! the server holds the key to decrypt it. The admin calls them Reveal and Encrypt.
const operation = @import("../operation.zig");

pub const namespace: operation.Namespace = .{
    .name = "encryption",
    .label = "Encryption",
    .area = .system,
    .summary = "Decrypt sensitive data with a passkey or recovery code, or encrypt it again",
    .details =
    \\While `secret.key` is encrypted with passkeys, the server starts without the key:
    \\sensitive data stays encrypted and reads as encrypted until someone allowed to decrypt
    \\it opens the key with a passkey. From then on every record decrypts for whoever may
    \\read it, until the server stops or someone encrypts it again. Managing the key itself
    \\(encrypting `secret.key`, its passkeys) belongs to Secrets.
    ,
};

/// One passkey's answer, or the recovery code, opens the key: sensitive data decrypts until
/// the server stops.
pub const Decrypt = struct {
    pub const name = "encryption.decrypt";
    pub const description = "Decrypt sensitive data with a passkey or the recovery code";
    pub const details =
        \\The passkey's PRF answer for its own salt unwraps the key kept encrypted in
        \\`secret.key`; the server keeps it in memory only. When every passkey is lost, the
        \\recovery code shown as `secret.key` was encrypted opens it instead. Refused when no
        \\passkey of the site gave that answer, or the code is not the site's newest. Site-wide:
        \\every record then decrypts for whoever may read it.
    ;
    pub const kind: operation.Kind = .write;
    /// Never written to the activity log: the passkey's answer and the code open the key.
    pub const secret = .{ "credential_id", "prf", "recovery_code" };
    pub const In = struct {
        credential_id: []const u8 = "",
        prf: []const u8 = "",
        recovery_code: []const u8 = "",
    };
    pub const Out = struct {
        decrypted: bool,
    };
    pub const example: In = .{
        .credential_id = "c_HS-FItshV0xxg3t--ZBC",
        .prf = "q1w2e3r4t5y6u7i8o9p0a1s2d3f4g5h6j7k8l9z0x1c",
    };
    pub const example_out: Out = .{
        .decrypted = true,
    };
    pub const field_docs: operation.Docs(In) = .{
        .credential_id = "The passkey's credential id, base64url",
        .prf = "The passkey's PRF answer for its salt, base64url",
        .recovery_code = "Instead of a passkey: the recovery code, `7KQ2-M4XD-…`, case and " ++
            "dashes as you like",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .decrypted = "True once the key is open: sensitive data decrypts until the server stops",
    };
};

/// The server forgets the key: sensitive data reads as encrypted until it is decrypted again.
pub const Encrypt = struct {
    pub const name = "encryption.encrypt";
    pub const description = "Encrypt sensitive data again";
    pub const details =
        \\The server forgets the key a passkey opened, as at a start: sensitive data reads as
        \\encrypted until someone decrypts it again with a passkey. Nothing kept changes.
    ;
    pub const kind: operation.Kind = .write;
    pub const In = struct {};
    pub const Out = struct {
        encrypted: bool,
    };
    pub const example: In = .{};
    pub const example_out: Out = .{
        .encrypted = true,
    };
    pub const field_docs: operation.Docs(In) = .{};
    pub const output_docs: operation.Docs(Out) = .{
        .encrypted = "True once the server forgot the key",
    };
};
