// mp3 の ID3v2(2.2・2.3・2.4)タグから、曲名・アーティスト・アルバムアート(画像のバイト列)を取り出す。
// 文字は UTF-8 にして返す(Latin-1 と書かれた文字は、日本の曲では Shift_JIS のことが多いので、変換は呼ぶ側の legacy に任せる)。
// shortcut: タグ全体の「非同期化(unsynchronisation)」は解かない(付いているファイルはまれ。曲名が化けるファイルが出たら解く)
const std = @import("std");

pub const Tags = struct {
    title: ?[]u8 = null,
    artist: ?[]u8 = null,
    /// アルバムアート(JPEG か PNG のバイト列。data の中を指す)
    picture: ?[]const u8 = null,
};

/// Latin-1(印の 0)と書かれた文字の変換(null なら Latin-1 → UTF-8)
pub const Legacy = ?*const fn (a: std.mem.Allocator, bytes: []const u8) anyerror![]u8;

/// ファイルの先頭からタグの長さ(ヘッダの 10 バイトを含む)。ID3v2 でなければ null
pub fn tagSize(head: []const u8) ?usize {
    if (head.len < 10 or !std.mem.eql(u8, head[0..3], "ID3")) return null;
    return syncsafe(head[6..10]) + 10;
}

fn syncsafe(b: []const u8) usize {
    return (@as(usize, b[0] & 0x7f) << 21) | (@as(usize, b[1] & 0x7f) << 14) | (@as(usize, b[2] & 0x7f) << 7) | (b[3] & 0x7f);
}

fn be(b: []const u8) usize {
    var v: usize = 0;
    for (b) |x| v = (v << 8) | x;
    return v;
}

/// data: タグ全体(tagSize の長さ)。文字は a で確保する
pub fn parse(a: std.mem.Allocator, data: []const u8, legacy: Legacy) Tags {
    var t = Tags{};
    const total = tagSize(data) orelse return t;
    const ver = data[3];
    if (ver < 2 or ver > 4) return t;
    const end = @min(total, data.len);
    var i: usize = 10;
    // 拡張ヘッダ(2.3・2.4)は飛ばす
    if (ver >= 3 and data[5] & 0x40 != 0 and i + 4 <= end) i += if (ver == 4) syncsafe(data[i .. i + 4]) else be(data[i .. i + 4]) + 4;
    const hl: usize = if (ver == 2) 6 else 10;
    while (i + hl <= end) {
        const id = data[i .. i + (if (ver == 2) @as(usize, 3) else 4)];
        if (id[0] == 0) break; // 詰め物
        const size = if (ver == 2) be(data[i + 3 .. i + 6]) else if (ver == 4) syncsafe(data[i + 4 .. i + 8]) else be(data[i + 4 .. i + 8]);
        const body_at = i + hl;
        if (size == 0 or body_at + size > end) break;
        const body = data[body_at .. body_at + size];
        i = body_at + size;
        if (ver == 4 and data[body_at - 1] & 0x03 != 0) continue; // 圧縮・非同期化した枠は読まない
        const is = struct {
            fn f(x: []const u8, v2: []const u8, v3: []const u8) bool {
                return std.mem.eql(u8, x, if (x.len == 3) v2 else v3);
            }
        }.f;
        if (t.title == null and is(id, "TT2", "TIT2")) {
            t.title = text(a, body, legacy);
        } else if (t.artist == null and is(id, "TP1", "TPE1")) {
            t.artist = text(a, body, legacy);
        } else if (is(id, "PIC", "APIC")) {
            // 表紙(種類 3)を優先し、無ければ最初の絵
            const pic = picture(body, ver == 2) orelse continue;
            if (t.picture == null or pic.front) t.picture = pic.bytes;
        }
    }
    return t;
}

const Pic = struct { bytes: []const u8, front: bool };

fn picture(body: []const u8, v2: bool) ?Pic {
    if (body.len < 4) return null;
    const enc = body[0];
    var i: usize = 1;
    if (v2) {
        i += 3; // 形式("JPG" など)
    } else {
        i = (std.mem.indexOfScalarPos(u8, body, 1, 0) orelse return null) + 1; // MIME
    }
    if (i >= body.len) return null;
    const kind = body[i];
    i += 1;
    i = skipString(body, i, enc) orelse return null; // 説明
    if (i >= body.len) return null;
    return .{ .bytes = body[i..], .front = kind == 3 };
}

/// 文字コードの印 enc の、0 で終わる文字の次の位置
fn skipString(b: []const u8, from: usize, enc: u8) ?usize {
    if (enc == 1 or enc == 2) {
        var i = from;
        while (i + 1 < b.len) : (i += 2) if (b[i] == 0 and b[i + 1] == 0) return i + 2;
        return null;
    }
    return (std.mem.indexOfScalarPos(u8, b, from, 0) orelse return null) + 1;
}

/// テキストの枠(先頭 1 バイトが文字コードの印)→ UTF-8。空なら null
fn text(a: std.mem.Allocator, body: []const u8, legacy: Legacy) ?[]u8 {
    if (body.len < 2) return null;
    const enc = body[0];
    var s = body[1..];
    const out: []u8 = switch (enc) {
        1, 2 => blk: {
            var big = enc == 2;
            if (s.len >= 2 and s[0] == 0xff and s[1] == 0xfe) {
                big = false;
                s = s[2..];
            } else if (s.len >= 2 and s[0] == 0xfe and s[1] == 0xff) {
                big = true;
                s = s[2..];
            }
            const n = s.len / 2;
            const u = a.alloc(u16, n) catch return null;
            defer a.free(u);
            var len: usize = 0;
            for (0..n) |k| {
                const v = if (big) (@as(u16, s[2 * k]) << 8) | s[2 * k + 1] else (@as(u16, s[2 * k + 1]) << 8) | s[2 * k];
                if (v == 0) break; // 複数の値の区切り: 最初の値だけ
                u[len] = v;
                len += 1;
            }
            break :blk std.unicode.utf16LeToUtf8Alloc(a, u[0..len]) catch return null;
        },
        3 => a.dupe(u8, s[0 .. std.mem.indexOfScalar(u8, s, 0) orelse s.len]) catch return null,
        else => blk: {
            const raw = s[0 .. std.mem.indexOfScalar(u8, s, 0) orelse s.len];
            // 印は Latin-1 でも、中身が UTF-8 のファイルが多い
            if (std.unicode.utf8ValidateSlice(raw)) break :blk a.dupe(u8, raw) catch return null;
            if (legacy) |f| if (f(a, raw)) |v| break :blk v else |_| {};
            var o = std.ArrayList(u8).init(a);
            for (raw) |ch| {
                var cb: [2]u8 = undefined;
                const l = std.unicode.utf8Encode(ch, &cb) catch 1;
                o.appendSlice(cb[0..l]) catch return null;
            }
            break :blk o.toOwnedSlice() catch return null;
        },
    };
    const trimmed = std.mem.trim(u8, out, " ");
    if (trimmed.len == 0) {
        a.free(out);
        return null;
    }
    return out;
}

test "ID3v2.3 の曲名(UTF-16)・アーティスト(Latin-1)・表紙を読む" {
    const ta = std.testing.allocator;
    var buf = std.ArrayList(u8).init(ta);
    defer buf.deinit();
    const w = buf.writer();
    const frame = struct {
        fn put(wr: anytype, id: []const u8, body: []const u8) !void {
            try wr.writeAll(id);
            try wr.writeInt(u32, @intCast(body.len), .big);
            try wr.writeAll(&.{ 0, 0 });
            try wr.writeAll(body);
        }
    }.put;
    var frames = std.ArrayList(u8).init(ta);
    defer frames.deinit();
    const fw = frames.writer();
    // 「夜」= U+591C を UTF-16LE(BOM 付き)で
    try frame(fw, "TIT2", &.{ 1, 0xff, 0xfe, 0x1c, 0x59, 0, 0 });
    try frame(fw, "TPE1", "\x00Miku");
    try frame(fw, "APIC", "\x00image/png\x00\x00\x00PNGDATA");
    try frame(fw, "APIC", "\x00image/jpeg\x00\x03desc\x00JPGDATA");
    try w.writeAll("ID3\x03\x00\x00");
    const n = frames.items.len + 4;
    try w.writeAll(&.{ @intCast((n >> 21) & 0x7f), @intCast((n >> 14) & 0x7f), @intCast((n >> 7) & 0x7f), @intCast(n & 0x7f) });
    try w.writeAll(frames.items);
    try w.writeAll(&.{ 0, 0, 0, 0 }); // 詰め物
    try std.testing.expectEqual(buf.items.len, tagSize(buf.items).?);
    const t = parse(ta, buf.items, null);
    defer if (t.title) |s| ta.free(s);
    defer if (t.artist) |s| ta.free(s);
    try std.testing.expectEqualStrings("夜", t.title.?);
    try std.testing.expectEqualStrings("Miku", t.artist.?);
    try std.testing.expectEqualStrings("JPGDATA", t.picture.?); // 表紙を優先
}

test "タグの無いファイル・壊れたタグ" {
    try std.testing.expect(tagSize("RIFF....") == null);
    const t = parse(std.testing.allocator, "ID3\x04\x00\x00\x00\x00\x7f\x7fTIT2\x00\x00\x00", null);
    try std.testing.expect(t.title == null and t.picture == null);
}
