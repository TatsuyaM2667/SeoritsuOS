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
    /// 取り消しの記録。done より後ろは、取り消したもの(やり直せる)
    ops: std.ArrayListUnmanaged(Op) = .{},
    done: usize = 0,

    /// at の del を ins に置き換えた
    const Op = struct { at: usize, del: []u8, ins: std.ArrayListUnmanaged(u8), typed: bool };
    const MAX_OPS = 500;

    pub fn init(gpa: std.mem.Allocator, multi: bool) Edit {
        return .{ .buf = std.ArrayList(u8).init(gpa), .multi = multi };
    }
    pub fn deinit(e: *Edit) void {
        e.forget(0);
        e.ops.deinit(e.buf.allocator);
        e.buf.deinit();
    }
    /// n 番目から後ろの記録を捨てる
    fn forget(e: *Edit, n: usize) void {
        for (e.ops.items[n..]) |*o| e.free(o);
        e.ops.shrinkRetainingCapacity(n);
        e.done = @min(e.done, n);
    }
    fn free(e: *Edit, o: *Op) void {
        e.buf.allocator.free(o.del);
        o.ins.deinit(e.buf.allocator);
    }
    /// 続けて打った字は、空白か改行まで 1 つにまとめる
    fn note(e: *Edit, at: usize, del: []u8, ins: []const u8) void {
        const g = e.buf.allocator;
        e.forget(e.done);
        const one = del.len == 0 and ins.len > 0 and ins.len <= 4 and e.after(at) == at + ins.len;
        if (one and e.done > 0) {
            const o = &e.ops.items[e.done - 1];
            const end = o.ins.items[o.ins.items.len -| 1..];
            if (o.typed and o.at + o.ins.items.len == at and end.len > 0 and end[0] != ' ' and end[0] != '\n') {
                if (o.ins.appendSlice(g, ins)) |_| return else |_| {}
            }
        }
        if (e.ops.items.len >= MAX_OPS) {
            var old = e.ops.orderedRemove(0);
            e.free(&old);
        }
        var o = Op{ .at = at, .del = del, .ins = .{}, .typed = one };
        o.ins.appendSlice(g, ins) catch return e.lost(&o);
        e.ops.append(g, o) catch return e.lost(&o);
        e.done = e.ops.items.len;
    }
    /// 1 つでも記録できなければ、それより前の位置も合わなくなるので全部捨てる
    fn lost(e: *Edit, o: *Op) void {
        e.free(o);
        e.forget(0);
    }

    /// 取り消す(back)・やり直す。何も無ければ false
    pub fn step(e: *Edit, back: bool) bool {
        if (if (back) e.done == 0 else e.done == e.ops.items.len) return false;
        const o = &e.ops.items[if (back) e.done - 1 else e.done];
        const out = if (back) o.ins.items.len else o.del.len;
        const in = if (back) o.del else o.ins.items;
        e.buf.replaceRange(o.at, out, in) catch return false;
        if (back) e.done -= 1 else e.done += 1;
        o.typed = false;
        e.move(o.at + in.len, false);
        return true;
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
        e.forget(0);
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
        const del = e.buf.allocator.dupe(u8, e.selected()) catch return;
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
        if (del.len > 0 or n > r[0]) e.note(r[0], del, e.buf.items[r[0]..n]) else e.buf.allocator.free(del);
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
    defer e.deinit();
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

test "取り消す・やり直す" {
    const eq = std.testing.expectEqualStrings;
    var e = Edit.init(std.testing.allocator, true);
    defer e.deinit();
    e.set("引用");
    try std.testing.expect(!e.step(true)); // 初めから入っているものは消えない
    for ([_][]const u8{ "あ", "い", " ", "う" }) |s| e.insert(s);
    try eq("あい う引用", e.text());
    e.move(0, false);
    e.move(6, true);
    e.insert("貼り付け");
    try eq("貼り付け う引用", e.text());
    try std.testing.expect(e.step(true));
    try eq("あい う引用", e.text());
    try std.testing.expect(e.step(true));
    try eq("あい 引用", e.text());
    try std.testing.expect(e.step(true));
    try eq("引用", e.text());
    try std.testing.expect(!e.step(true));
    while (e.step(false)) {}
    try eq("貼り付け う引用", e.text());
    // 取り消してから打つと、その先はやり直せない
    _ = e.step(true);
    e.insert("x");
    try std.testing.expect(!e.step(false));
    // でたらめに動かしても、全部取り消せば元に戻る
    var rnd = std.Random.DefaultPrng.init(7);
    const r = rnd.random();
    e.set("はじめ\nの文");
    for (0..400) |_| {
        var p = r.uintLessThan(usize, e.text().len + 1);
        while (p > 0 and p < e.text().len and e.text()[p] & 0xC0 == 0x80) p -= 1;
        e.move(p, r.boolean());
        switch (r.uintLessThan(u8, 4)) {
            0 => e.erase(r.boolean()),
            1 => e.insert("漢\r\n字"),
            else => e.insert("k"),
        }
    }
    const last = try std.testing.allocator.dupe(u8, e.text());
    defer std.testing.allocator.free(last);
    while (e.step(true)) {}
    try eq("はじめ\nの文", e.text());
    while (e.step(false)) {}
    try eq(last, e.text());
}

test "行の番号" {
    const l = [_]Line{ .{ .from = 0, .to = 3 }, .{ .from = 3, .to = 5 }, .{ .from = 6, .to = 6 } };
    try std.testing.expectEqual(@as(usize, 0), lineOf(&l, 2));
    try std.testing.expectEqual(@as(usize, 1), lineOf(&l, 3));
    try std.testing.expectEqual(@as(usize, 1), lineOf(&l, 5));
    try std.testing.expectEqual(@as(usize, 2), lineOf(&l, 6));
}
