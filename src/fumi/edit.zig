// 文字を入れる欄(1 行・複数行)と、選べる本文。描くのは view.zig、ここは中身とカーソルの動きだけ。
const std = @import("std");
const canvas = @import("canvas.zig");
const Line = canvas.Line;

pub const Edit = struct {
    buf: std.ArrayList(u8),
    multi: bool = false,
    /// カーソルと、選び始めた所(同じなら選んでいない)
    at: usize = 0,
    anchor: usize = 0,
    scroll: f32 = 0,
    /// 描くとき、カーソルが見える所まで動かす
    follow: bool = true,

    pub fn init(gpa: std.mem.Allocator, multi: bool) Edit {
        return .{ .buf = std.ArrayList(u8).init(gpa), .multi = multi };
    }
    pub fn text(e: *const Edit) []const u8 {
        return e.buf.items;
    }
    pub fn set(e: *Edit, s: []const u8) void {
        e.buf.clearRetainingCapacity();
        e.at = 0;
        e.anchor = 0;
        e.scroll = 0;
        e.insert(s);
        e.at = 0;
        e.anchor = 0;
    }
    pub fn range(e: *const Edit) [2]usize {
        return .{ @min(e.at, e.anchor), @max(e.at, e.anchor) };
    }
    pub fn selected(e: *const Edit) []const u8 {
        const r = e.range();
        return e.buf.items[r[0]..r[1]];
    }
    pub fn all(e: *Edit) void {
        e.anchor = 0;
        e.at = e.buf.items.len;
    }

    /// 選んでいる所を置き換える。1 行の欄では改行を空白に、制御文字は捨てる
    pub fn insert(e: *Edit, s: []const u8) void {
        const r = e.range();
        const old = e.buf.items.len;
        e.buf.ensureUnusedCapacity(s.len) catch return;
        e.buf.replaceRangeAssumeCapacity(r[0], r[1] - r[0], s);
        // 入れた所だけを見直す
        var n = r[0];
        const end = e.buf.items.len - (old - r[1]);
        for (r[0]..end) |i| {
            const ch = e.buf.items[i];
            if (ch == '\r' or ch == 0x7f or (ch < 0x20 and ch != '\n' and ch != '\t')) continue;
            e.buf.items[n] = if (ch == '\t' or (ch == '\n' and !e.multi)) ' ' else ch;
            n += 1;
        }
        if (n < end) e.buf.replaceRangeAssumeCapacity(n, end - n, "");
        e.at = n;
        e.anchor = n;
        e.follow = true;
    }

    pub fn before(e: *const Edit, from: usize) usize {
        var i = from;
        while (i > 0) {
            i -= 1;
            if (e.buf.items[i] & 0xC0 != 0x80) break;
        }
        return i;
    }
    pub fn after(e: *const Edit, from: usize) usize {
        var i = from;
        while (i < e.buf.items.len) {
            i += 1;
            if (i == e.buf.items.len or e.buf.items[i] & 0xC0 != 0x80) break;
        }
        return i;
    }

    pub fn move(e: *Edit, to: usize, keep: bool) void {
        e.at = to;
        if (!keep) e.anchor = to;
        e.follow = true;
    }

    pub fn erase(e: *Edit, forward: bool) void {
        if (e.at == e.anchor) e.anchor = if (forward) e.after(e.at) else e.before(e.at);
        e.insert("");
    }
};

/// at が入っている行の番号
pub fn lineOf(lines: []const Line, at: usize) usize {
    var n: usize = 0;
    // 折り返しの境目では、下の行の頭とみなす
    while (n + 1 < lines.len and lines[n + 1].from <= at) n += 1;
    return n;
}

test "入れる・消す・選ぶ" {
    const eq = std.testing.expectEqualStrings;
    var e = Edit.init(std.testing.allocator, false);
    defer e.buf.deinit();
    e.insert("あい\r\nう\x07");
    try eq("あい う", e.text());
    try std.testing.expectEqual(e.text().len, e.at);
    e.erase(false);
    try eq("あい ", e.text());
    e.move(e.before(e.before(e.at)), false);
    e.move(e.after(e.at), true);
    try eq("い", e.selected());
    e.insert("え");
    try eq("あえ ", e.text());
    try std.testing.expectEqual(@as(usize, 6), e.at);
    e.move(0, false);
    e.erase(true);
    try eq("え ", e.text());
    e.erase(false); // 頭では何も起きない
    try eq("え ", e.text());
    e.all();
    e.insert("");
    try eq("", e.text());
    e.erase(true);
}

test "行の番号" {
    const l = [_]Line{ .{ .from = 0, .to = 3 }, .{ .from = 3, .to = 5 }, .{ .from = 6, .to = 6 } };
    try std.testing.expectEqual(@as(usize, 0), lineOf(&l, 2));
    try std.testing.expectEqual(@as(usize, 1), lineOf(&l, 3));
    try std.testing.expectEqual(@as(usize, 1), lineOf(&l, 5));
    try std.testing.expectEqual(@as(usize, 2), lineOf(&l, 6));
}
