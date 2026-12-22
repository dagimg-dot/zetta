//! Just enough SQL reading to find a statement's first word, which the adapters need before or
//! after the database itself has parsed it.

const std = @import("std");
const mem = std.mem;

/// Where the databases disagree about comments.
pub const Comments = struct {
    /// Whether `/* /* */ */` is one comment.
    nested: bool,
    /// The characters that end a `--` comment.
    line_end: []const u8,

    pub const postgres: Comments = .{ .nested = true, .line_end = "\r\n" };
    pub const sqlite: Comments = .{ .nested = false, .line_end = "\n" };
};

/// The first word, past whitespace, empty statements and comments, or "" when there is none.
pub fn leadingWord(text: []const u8, comments: Comments) []const u8 {
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == ';') i += 1 else i = skipBlank(text, i, comments) orelse break;
    }
    return text[i..wordEnd(text, i)];
}

/// The end of the whitespace or comment that starts at `i`, or null when neither does.
pub fn skipBlank(text: []const u8, i: usize, comments: Comments) ?usize {
    if (std.ascii.isWhitespace(text[i])) return i + 1;
    if (mem.startsWith(u8, text[i..], "--")) return mem.indexOfAnyPos(u8, text, i, comments.line_end) orelse text.len;
    if (!mem.startsWith(u8, text[i..], "/*")) return null;
    var depth: usize = 1;
    var k = i + 2;
    while (k < text.len) {
        if (mem.startsWith(u8, text[k..], "*/")) {
            depth -= 1;
            k += 2;
            if (depth == 0) return k;
        } else if (comments.nested and mem.startsWith(u8, text[k..], "/*")) {
            depth += 1;
            k += 2;
        } else k += 1;
    }
    return text.len;
}

pub fn wordEnd(text: []const u8, start: usize) usize {
    var end = start;
    while (end < text.len and (std.ascii.isAlphanumeric(text[end]) or text[end] == '_' or text[end] == '$')) end += 1;
    return end;
}

const testing = std.testing;

test "the first word is found past whitespace, empty statements and comments" {
    try testing.expectEqualStrings("update", leadingWord("\n  update t set x = 1", .sqlite));
    try testing.expectEqualStrings("CALL", leadingWord("  ;\n-- note\n/* a */ CALL p()", .postgres));
    for ([_][]const u8{ "", "  ;; ", "-- do", "/* do", "(select 1)" }) |text| {
        try testing.expectEqualStrings("", leadingWord(text, .postgres));
        try testing.expectEqualStrings("", leadingWord(text, .sqlite));
    }
}

test "comments end where each database ends them" {
    try testing.expectEqualStrings("c", leadingWord("/* a /* b */ c */ d", .sqlite));
    try testing.expectEqualStrings("d", leadingWord("/* a /* b */ c */ d", .postgres));
    try testing.expectEqualStrings("a", leadingWord("-- x\ra\nb", .postgres));
    try testing.expectEqualStrings("b", leadingWord("-- x\ra\nb", .sqlite));
}
