//! Query syntax: turns "report ext:pdf,docx size:>1mb in:Documents \"final draft\" -backup"
//! into the fuzzy text ("report") plus structured constraints. Pure and allocation-free.
//!
//!   ext:pdf,docx     extension is one of these (leading dots ignored)
//!   size:>1mb        size:<10k  size:=0  size:5m  (b, k, m, g; >= and <= also accepted)
//!   in:Documents     path contains this text (case-insensitive)
//!   "final draft"    the file name contains this exact text (case-insensitive)
//!   -backup          the path must not contain this text
//!   kind:images      documents, images, audio, video, code or archives
//!   is:file|folder   restrict to files or folders
//! Anything unrecognized (including a lone "-" or "ext:") is treated as plain text.

const std = @import("std");
const ascii = std.ascii;

pub const max_items = 8;

pub const Kind = enum { any, documents, images, audio, video, code, archives };
pub const Scope = enum { all, files, folders };

pub const Parsed = struct {
    buf: [1024]u8 = undefined,
    text_len: usize = 0, // fuzzy text, a prefix of buf
    exts: [max_items][]const u8 = undefined,
    n_exts: usize = 0,
    ins: [max_items][]const u8 = undefined,
    n_ins: usize = 0,
    phrases: [max_items][]const u8 = undefined,
    n_phrases: usize = 0,
    nots: [max_items][]const u8 = undefined,
    n_nots: usize = 0,
    min_size: u64 = 0,
    max_size: u64 = std.math.maxInt(u64),
    kind: Kind = .any,
    scope: Scope = .all,

    pub fn text(p: *const Parsed) []const u8 {
        return p.buf[0..p.text_len];
    }

    /// True when only plain text was given.
    pub fn isPlain(p: *const Parsed) bool {
        return p.n_exts == 0 and p.n_ins == 0 and p.n_phrases == 0 and p.n_nots == 0 and
            p.min_size == 0 and p.max_size == std.math.maxInt(u64) and p.kind == .any and p.scope == .all;
    }
};

/// Parses `raw`. Input beyond the internal buffer, and operators beyond `max_items` of a
/// kind, are ignored. Slices point into the returned value's `buf`, so don't move it
/// after calling `parse`: pass it by pointer (`parseInto`).
pub fn parseInto(p: *Parsed, raw: []const u8) void {
    p.* = .{};
    // Lowercased copy lives in the second half of buf; the fuzzy text is built in the first.
    const half = p.buf.len / 2;
    const n = @min(raw.len, half);
    const lower = p.buf[half..][0..n];
    for (raw[0..n], lower) |c, *d| d.* = ascii.toLower(c);

    var out: usize = 0;
    var i: usize = 0;
    while (i < n) {
        while (i < n and ascii.isWhitespace(lower[i])) i += 1;
        if (i >= n) break;
        var tok: []const u8 = undefined;
        var quoted = false;
        if (lower[i] == '"') {
            const close = std.mem.indexOfScalarPos(u8, lower, i + 1, '"') orelse n;
            tok = lower[i + 1 .. close];
            i = @min(close + 1, n);
            quoted = true;
        } else {
            const s = i;
            while (i < n and !ascii.isWhitespace(lower[i])) i += 1;
            tok = lower[s..i];
        }
        if (tok.len == 0) continue;
        if (!quoted and apply(p, tok)) continue;
        if (quoted) {
            if (p.n_phrases < max_items) {
                p.phrases[p.n_phrases] = tok;
                p.n_phrases += 1;
            }
            continue;
        }
        if (out > 0) {
            p.buf[out] = ' ';
            out += 1;
        }
        @memcpy(p.buf[out..][0..tok.len], tok);
        out += tok.len;
    }
    p.text_len = out;
}

fn apply(p: *Parsed, tok: []const u8) bool {
    if (tok[0] == '-' and tok.len > 1) {
        if (p.n_nots < max_items) {
            p.nots[p.n_nots] = tok[1..];
            p.n_nots += 1;
        }
        return true;
    }
    const colon = std.mem.indexOfScalar(u8, tok, ':') orelse return false;
    const key = tok[0..colon];
    const val = tok[colon + 1 ..];
    if (val.len == 0) return false;
    if (std.mem.eql(u8, key, "ext")) {
        var it = std.mem.tokenizeScalar(u8, val, ',');
        while (it.next()) |e| {
            const clean = std.mem.trimStart(u8, e, ".");
            if (clean.len == 0 or p.n_exts == max_items) continue;
            p.exts[p.n_exts] = clean;
            p.n_exts += 1;
        }
        return true;
    }
    if (std.mem.eql(u8, key, "in")) {
        if (p.n_ins < max_items) {
            p.ins[p.n_ins] = val;
            p.n_ins += 1;
        }
        return true;
    }
    if (std.mem.eql(u8, key, "size")) return applySize(p, val);
    if (std.mem.eql(u8, key, "kind")) {
        const names = [_]struct { []const u8, Kind }{
            .{ "documents", .documents }, .{ "document", .documents }, .{ "doc", .documents },
            .{ "images", .images },       .{ "image", .images },       .{ "audio", .audio },
            .{ "video", .video },         .{ "videos", .video },       .{ "code", .code },
            .{ "archives", .archives },   .{ "archive", .archives },
        };
        for (names) |n| if (std.mem.eql(u8, val, n[0])) {
            p.kind = n[1];
            return true;
        };
        return false;
    }
    if (std.mem.eql(u8, key, "is")) {
        if (std.mem.eql(u8, val, "file") or std.mem.eql(u8, val, "files")) p.scope = .files else if (std.mem.eql(u8, val, "folder") or std.mem.eql(u8, val, "folders") or std.mem.eql(u8, val, "dir")) p.scope = .folders else return false;
        return true;
    }
    return false;
}

fn applySize(p: *Parsed, val_in: []const u8) bool {
    var val = val_in;
    var op: u8 = '=';
    var or_equal = false;
    if (val[0] == '>' or val[0] == '<' or val[0] == '=') {
        op = val[0];
        val = val[1..];
        if (val.len > 0 and val[0] == '=') {
            or_equal = true;
            val = val[1..];
        }
    }
    const bytes = parseBytes(val) orelse return false;
    switch (op) {
        '>' => p.min_size = if (or_equal) bytes else bytes +| 1,
        '<' => p.max_size = if (or_equal) bytes else (if (bytes == 0) return false else bytes - 1),
        else => {
            p.min_size = bytes;
            p.max_size = bytes;
        },
    }
    return true;
}

/// "10", "10b", "4k", "1.5mb", "2gb" → bytes (binary multiples). Null if malformed.
pub fn parseBytes(s: []const u8) ?u64 {
    var end: usize = 0;
    while (end < s.len and (ascii.isDigit(s[end]) or s[end] == '.')) end += 1;
    if (end == 0) return null;
    const num = std.fmt.parseFloat(f64, s[0..end]) catch return null;
    var unit = s[end..];
    if (unit.len > 1 and unit[unit.len - 1] == 'b') unit = unit[0 .. unit.len - 1];
    const mult: f64 = if (unit.len == 0 or std.mem.eql(u8, unit, "b")) 1 else if (std.mem.eql(u8, unit, "k")) 1 << 10 else if (std.mem.eql(u8, unit, "m")) 1 << 20 else if (std.mem.eql(u8, unit, "g")) 1 << 30 else if (std.mem.eql(u8, unit, "t")) 1 << 40 else return null;
    const v = num * mult;
    if (!(v >= 0) or v >= 1.8e19) return null;
    return @intFromFloat(v);
}

/// Case-insensitive substring test; `needle` must already be lowercase.
pub fn containsLower(hay: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > hay.len) return false;
    const first = needle[0];
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (ascii.toLower(hay[i]) != first) continue;
        var j: usize = 1;
        while (j < needle.len and ascii.toLower(hay[i + j]) == needle[j]) j += 1;
        if (j == needle.len) return true;
    }
    return false;
}

/// Checks the structured constraints that Index.Filter doesn't cover.
pub fn matchesExtras(p: *const Parsed, path: []const u8, name_off: usize, is_dir: bool, size: u64) bool {
    if (p.max_size != std.math.maxInt(u64) and (is_dir or size > p.max_size)) return false;
    if (p.n_exts > 0) {
        if (is_dir) return false;
        const name = path[name_off..];
        const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return false;
        const ext = name[dot + 1 ..];
        var ok = false;
        for (p.exts[0..p.n_exts]) |e| {
            if (ascii.eqlIgnoreCase(ext, e)) {
                ok = true;
                break;
            }
        }
        if (!ok) return false;
    }
    for (p.ins[0..p.n_ins]) |s| if (!containsLower(path[0..name_off], s)) return false;
    for (p.phrases[0..p.n_phrases]) |s| if (!containsLower(path[name_off..], s)) return false;
    for (p.nots[0..p.n_nots]) |s| if (containsLower(path, s)) return false;
    return true;
}

test "plain text passes through" {
    var p: Parsed = undefined;
    parseInto(&p, "  hello   world ");
    try std.testing.expectEqualStrings("hello world", p.text());
    try std.testing.expect(p.isPlain());
}

test "operators are extracted and the rest stays fuzzy text" {
    var p: Parsed = undefined;
    parseInto(&p, "Report ext:PDF,.docx size:>1mb in:Documents \"Final Draft\" -backup");
    try std.testing.expectEqualStrings("report", p.text());
    try std.testing.expectEqual(@as(usize, 2), p.n_exts);
    try std.testing.expectEqualStrings("docx", p.exts[1]);
    try std.testing.expectEqual(@as(u64, (1 << 20) + 1), p.min_size);
    try std.testing.expectEqualStrings("documents", p.ins[0]);
    try std.testing.expectEqualStrings("final draft", p.phrases[0]);
    try std.testing.expectEqualStrings("backup", p.nots[0]);
    try std.testing.expect(!p.isPlain());
}

test "malformed operators are plain text" {
    var p: Parsed = undefined;
    parseInto(&p, "ext: - size:big kind:nope a:b");
    try std.testing.expectEqualStrings("ext: - size:big kind:nope a:b", p.text());
    try std.testing.expect(p.isPlain());
}

test "size forms" {
    try std.testing.expectEqual(@as(?u64, 1536), parseBytes("1.5k"));
    try std.testing.expectEqual(@as(?u64, 10), parseBytes("10b"));
    try std.testing.expectEqual(@as(?u64, 2 << 30), parseBytes("2gb"));
    try std.testing.expectEqual(@as(?u64, null), parseBytes("k"));
    try std.testing.expectEqual(@as(?u64, null), parseBytes("5x"));
    var p: Parsed = undefined;
    parseInto(&p, "size:<=10k");
    try std.testing.expectEqual(@as(u64, 10240), p.max_size);
    parseInto(&p, "size:<0");
    try std.testing.expectEqualStrings("size:<0", p.text());
}

test "an unterminated quote takes the rest of the input" {
    var p: Parsed = undefined;
    parseInto(&p, "a \"b c");
    try std.testing.expectEqualStrings("b c", p.phrases[0]);
    try std.testing.expectEqualStrings("a", p.text());
}

test "matchesExtras" {
    var p: Parsed = undefined;
    parseInto(&p, "ext:pdf in:docs -old size:<1k");
    const path = "/home/Docs/Report.PDF";
    try std.testing.expect(matchesExtras(&p, path, 11, false, 10));
    try std.testing.expect(!matchesExtras(&p, path, 11, false, 5000));
    try std.testing.expect(!matchesExtras(&p, "/home/Docs/old/Report.PDF", 15, false, 10));
    try std.testing.expect(!matchesExtras(&p, "/home/other/Report.PDF", 12, false, 10));
    try std.testing.expect(!matchesExtras(&p, path, 11, true, 0));
}
