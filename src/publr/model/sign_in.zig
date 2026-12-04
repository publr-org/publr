//! What a sign-in provider's first step asks for (`ask.field`).

/// The page's input type, and how core checks what was typed before `send` sees it: an email
/// in lower case, a phone number of digits, any text.
pub const Field = enum {
    email,
    phone,
    text,
};
