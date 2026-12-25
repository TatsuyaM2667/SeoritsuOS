// CPU で描く小さな画布。座標は画面の倍率を掛ける前の大きさ(論理の px)で渡す。
const std = @import("std");
const builtin = @import("builtin");
pub const Font = switch (builtin.os.tag) {
    .linux, .freebsd => @import("../platform/fumi_font.zig").Font,
    else => @compileError("この OS の字の描き方は、まだありません(src/platform/fumi_font.zig に当たるもの)"),
};

pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    pub fn has(r: Rect, x: f32, y: f32) bool {
        return x >= r.x and y >= r.y and x < r.x + r.w and y < r.y + r.h;
    }
    pub fn inset(r: Rect, dx: f32, dy: f32) Rect {
        return .{ .x = r.x + dx, .y = r.y + dy, .w = @max(0, r.w - 2 * dx), .h = @max(0, r.h - 2 * dy) };
    }
};

/// 行(文字列の中のバイトの範囲)
pub const Line = struct { from: u32, to: u32 };

pub const Canvas = struct {
    px: []u32,
    w: u32,
    h: u32,
    scale: f32,
    font: *Font,
    /// 描いてよい範囲(画素)
    clip: [4]i32,

    pub fn init(px: []u32, w: u32, h: u32, scale: f32, font: *Font) Canvas {
        return .{ .px = px, .w = w, .h = h, .scale = scale, .font = font, .clip = .{ 0, 0, @intCast(w), @intCast(h) } };
    }

    fn at(c: *const Canvas, v: f32) i32 {
        return @intFromFloat(std.math.clamp(@round(v * c.scale), -1e6, 1e6));
    }

    /// 範囲を狭める。返り値(前の範囲)を c.clip に戻すと元どおり
    pub fn within(c: *Canvas, r: Rect) [4]i32 {
        const old = c.clip;
        c.clip = .{ @max(old[0], c.at(r.x)), @max(old[1], c.at(r.y)), @min(old[2], c.at(r.x + r.w)), @min(old[3], c.at(r.y + r.h)) };
        return old;
    }

    pub fn fill(c: *Canvas, r: Rect, radius: f32, col: u32, alpha: f32) void {
        const x0 = c.at(r.x);
        const y0 = c.at(r.y);
        const x1 = c.at(r.x + r.w);
        const y1 = c.at(r.y + r.h);
        const xa = @max(x0, c.clip[0]);
        const xb = @min(x1, c.clip[2]);
        if (xa >= xb) return;
        const rad: f32 = @min(radius * c.scale, @as(f32, @floatFromInt(@min(x1 - x0, y1 - y0))) / 2);
        const ri: i32 = @intFromFloat(@ceil(rad));
        const A: u32 = @intFromFloat(std.math.clamp(alpha, 0, 1) * 255);
        var y = @max(y0, c.clip[1]);
        while (y < @min(y1, c.clip[3])) : (y += 1) {
            const row = c.px[@as(usize, @intCast(y)) * c.w ..][@intCast(xa)..@intCast(xb)];
            // 角の丸い行だけ、端の画素の濃さを計算する
            const dy: f32 = if (y < y0 + ri) rad - (@as(f32, @floatFromInt(y - y0)) + 0.5) else if (y >= y1 - ri) rad - (@as(f32, @floatFromInt(y1 - y)) - 0.5) else 0;
            if (dy <= 0 and A == 255) {
                @memset(row, 0xff000000 | col);
                continue;
            }
            for (row, 0..) |*p, i| {
                const x = xa + @as(i32, @intCast(i));
                var k = A;
                if (dy > 0) {
                    const dx: f32 = if (x < x0 + ri) rad - (@as(f32, @floatFromInt(x - x0)) + 0.5) else if (x >= x1 - ri) rad - (@as(f32, @floatFromInt(x1 - x)) - 0.5) else 0;
                    if (dx > 0) k = @intFromFloat(@as(f32, @floatFromInt(A)) * std.math.clamp(rad - @sqrt(dx * dx + dy * dy) + 0.5, 0, 1));
                }
                p.* = mix(p.*, col, k);
            }
        }
    }

    /// 1 行の文字。y は行の上の端、h は行の高さ(その真ん中に置く)。返り値は右の端
    pub fn text(c: *Canvas, x: f32, y: f32, h: f32, s: []const u8, size: f32, bold: bool, col: u32) f32 {
        const base = c.at(y + h / 2 + size * 0.36);
        var pen = x;
        var it = chars(s);
        while (it.next()) |cp| {
            const adv = c.font.advance(cp, bold) * size;
            const X = c.at(pen);
            pen += adv;
            if (cp == ' ' or cp == 0x3000 or X > c.clip[2] or c.at(pen) + c.at(size) < c.clip[0]) continue;
            c.blit(c.font.glyph(cp, bold, size * c.scale), X, base, col);
        }
        return pen;
    }

    fn blit(c: *Canvas, g: @TypeOf(@as(*Font, undefined).glyph(0, false, 0)), X: i32, base: i32, col: u32) void {
        const gx = X + g.left;
        const gy = base - g.top;
        const xa = @max(gx, c.clip[0]);
        const xb = @min(gx + @as(i32, @intCast(g.w)), c.clip[2]);
        if (xa >= xb) return;
        var y = @max(gy, c.clip[1]);
        while (y < @min(gy + @as(i32, @intCast(g.h)), c.clip[3])) : (y += 1) {
            const row = c.px[@as(usize, @intCast(y)) * c.w ..][@intCast(xa)..@intCast(xb)];
            const at0 = @as(usize, @intCast(y - gy)) * g.w + @as(usize, @intCast(xa - gx));
            if (g.argb.len > 0) {
                for (row, g.argb[at0..][0..row.len]) |*p, v| {
                    const k = 255 - (v >> 24);
                    p.* = 0xff000000 | ch(v, 16) + ch(p.*, 16) * k / 255 << 16 | ch(v, 8) + ch(p.*, 8) * k / 255 << 8 | ch(v, 0) + ch(p.*, 0) * k / 255;
                }
            } else for (row, g.cov[at0..][0..row.len]) |*p, k| {
                if (k != 0) p.* = mix(p.*, col, k);
            }
        }
    }

    pub fn width(c: *const Canvas, s: []const u8, size: f32, bold: bool) f32 {
        return measure(c.font, s, size, bold);
    }

    /// 幅に収まらなければ、終わりを … にする。返り値は右の端
    pub fn textFit(c: *Canvas, x: f32, y: f32, h: f32, w: f32, s: []const u8, size: f32, bold: bool, col: u32) f32 {
        if (c.width(s, size, bold) <= w) return c.text(x, y, h, s, size, bold, col);
        const room = w - c.width("…", size, bold);
        if (room <= 0) return x;
        const n = indexAt(c.font, s, size, bold, room, false);
        return c.text(c.text(x, y, h, s[0..n], size, bold, col), y, h, "…", size, bold, col);
    }
};

fn ch(v: u32, comptime sh: u5) u32 {
    return v >> sh & 0xff;
}

fn mix(p: u32, col: u32, k: u32) u32 {
    if (k == 255) return 0xff000000 | col;
    const n = 255 - k;
    return 0xff000000 | (ch(col, 16) * k + ch(p, 16) * n) / 255 << 16 | (ch(col, 8) * k + ch(p, 8) * n) / 255 << 8 | (ch(col, 0) * k + ch(p, 0) * n) / 255;
}

const Chars = struct {
    s: []const u8,
    i: usize = 0,
    /// 壊れた UTF-8 は 1 バイトずつ U+FFFD
    pub fn next(it: *Chars) ?u21 {
        if (it.i >= it.s.len) return null;
        const n = std.unicode.utf8ByteSequenceLength(it.s[it.i]) catch 1;
        if (it.i + n <= it.s.len) if (std.unicode.utf8Decode(it.s[it.i..][0..n])) |cp| {
            it.i += n;
            return cp;
        } else |_| {};
        it.i += 1;
        return 0xfffd;
    }
};
pub fn chars(s: []const u8) Chars {
    return .{ .s = s };
}

pub fn measure(f: anytype, s: []const u8, size: f32, bold: bool) f32 {
    var w: f32 = 0;
    var it = chars(s);
    while (it.next()) |cp| w += f.advance(cp, bold) * size;
    return w;
}

/// 左から x の所にある字のバイト位置。round = 字の右半分なら次の字(カーソルを置くとき)
pub fn indexAt(f: anytype, s: []const u8, size: f32, bold: bool, x: f32, round: bool) usize {
    var w: f32 = 0;
    var it = chars(s);
    while (true) {
        const i = it.i;
        const cp = it.next() orelse return i;
        const a = f.advance(cp, bold) * size;
        if (w + (if (round) a / 2 else a) > x) return i;
        w += a;
    }
}

/// 幅で折り返す。英単語の途中では、できるだけ切らない。行の間の改行はどの行にも入らない
pub fn wrap(a: std.mem.Allocator, f: anytype, s: []const u8, size: f32, bold: bool, w: f32) ![]Line {
    var out = std.ArrayList(Line).init(a);
    var from: usize = 0;
    var x: f32 = 0;
    var brk: usize = 0; // 切ってよい所(この手前で切る)
    var it = chars(s);
    while (true) {
        const i = it.i;
        const cp = it.next() orelse break;
        if (cp == '\n') {
            try out.append(.{ .from = @intCast(from), .to = @intCast(i) });
            from = it.i;
            brk = from;
            x = 0;
            continue;
        }
        const adv = f.advance(cp, bold) * size;
        // 日本語はどこでも、英単語は空白のあとで
        if (cp >= 0x2e80 and !hang(cp)) brk = i;
        if (x + adv > w and i > from and cp != ' ') {
            const at = if (brk > from) brk else i;
            try out.append(.{ .from = @intCast(from), .to = @intCast(at) });
            from = at;
            brk = at;
            x = measure(f, s[from..i], size, bold);
        }
        x += adv;
        if (cp == ' ' or cp >= 0x2e80) brk = it.i;
        // 次が行の頭に来てはいけない字なら、ここでは切らない
        if (cp >= 0x2e80) {
            var peek = it;
            if (peek.next()) |n| if (hang(n)) {
                brk = @max(from, @min(brk, i));
            };
        }
    }
    try out.append(.{ .from = @intCast(from), .to = @intCast(s.len) });
    return out.items;
}

/// 行の頭に置かない字
fn hang(cp: u21) bool {
    return switch (cp) {
        '、', '。', '」', '』', ')', '】', '〉', '》', ',', '.', '!', '?', 'ー', '・', ':', ';', '〕', 'ッ', 'っ', 'ゃ', 'ゅ', 'ょ' => true,
        else => false,
    };
}

test "折り返し" {
    const F = struct {
        fn advance(_: @This(), cp: u21, _: bool) f32 {
            return if (cp < 0x80) 0.5 else 1;
        }
    };
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const t = struct {
        fn is(al: std.mem.Allocator, s: []const u8, w: f32, want: []const []const u8) !void {
            const l = try wrap(al, F{}, s, 10, false, w);
            try std.testing.expectEqual(want.len, l.len);
            for (l, want) |x, y| try std.testing.expectEqualStrings(y, s[x.from..x.to]);
        }
    };
    try t.is(a, "", 50, &.{""});
    try t.is(a, "a\n\nb\n", 50, &.{ "a", "", "b", "" });
    try t.is(a, "hello world foo", 60, &.{ "hello world ", "foo" });
    try t.is(a, "abcdefghijkl", 50, &.{ "abcdefghij", "kl" });
    try t.is(a, "あいうえおか", 30, &.{ "あいう", "えおか" });
    try t.is(a, "あいう。え", 30, &.{ "あい", "う。え" });
    try std.testing.expectEqual(@as(usize, 3), indexAt(F{}, "あい", 10, false, 6, true));
    try std.testing.expectEqual(@as(usize, 0), indexAt(F{}, "あい", 10, false, 4, true));
}

test "壊れた文字でも止まらない" {
    var it = chars("a\xff\xe3\x81");
    var n: usize = 0;
    while (it.next()) |_| n += 1;
    try std.testing.expectEqual(@as(usize, 4), n);
}
