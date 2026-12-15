//! Typed assertions for the linear bytes source bridge.
pub const Kind = enum {
    start_text,
    end_text,
    start_line,
    end_line,
    start_crlf,
    end_crlf,
    word_boundary_ascii,
    not_word_boundary_ascii,
    word_boundary_unicode,
    not_word_boundary_unicode,
    word_start_half_ascii,
    word_end_half_ascii,
    word_start_half_unicode,
    word_end_half_unicode,
};

pub const Assertion = struct {
    kind: Kind,
    terminator: u8 = '\n',
};
