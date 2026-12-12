//! AviUtl の編集プロジェクト(.aup、拡張編集 0.92)から、動画・画像・塗りつぶしの時刻表を読む(PV キットを踊りに重ねるため)。
//! 圧縮は連続するバイトをまとめるだけのもの。スクリプトの演出(画面の揺れ・色ずれなど)や文字のオブジェクトは読まない
const std = @import("std");

pub const Item = struct {
    kind: enum { video, image, fill },
    /// 重なりの順(大きいほど手前)
    layer: u32,
    /// 出ているフレーム(end も含む)
    begin: u32,
    end: u32,
    /// ファイルの名前(Shift-JIS のまま。フォルダは除く)
    name: []const u8 = "",
    /// 真ん中からのずれ(画素)。始まりと終わり
    x: [2]f32 = .{ 0, 0 },
    y: [2]f32 = .{ 0, 0 },
    /// 大きさ(1 = そのまま)・不透明度(0 … 1。始まりと終わり)
    zoom: f32 = 1,
    alpha: [2]f32 = .{ 1, 1 },
    /// 塗りつぶしの色(0xRRGGBB)
    color: u32 = 0,
    /// 動画の何フレーム目から
    from: u32 = 0,
};

pub const Project = struct {
    w: u32,
    h: u32,
    rate: u32,
    scale: u32,
    /// 奥から手前の順
    items: []Item,

    pub fn frames(self: Project) u32 {
        var n: u32 = 0;
        for (self.items) |i| n = @max(n, i.end + 1);
        return n;
    }
};

const HEADER = 560; // 見出し・大きさ・出力とプロジェクトの名前
const OBJ = 1480;
/// 部品の区切り: 名前の長さ(u32)と「拡張編集」
const EXEDIT = "\x09\x00\x00\x00\x8a\x67\x92\xa3\x95\xd2\x8f\x57\x00";
const MAX_OUT = 64 << 20;

// 拡張編集の部品の番号
const F_VIDEO = 0;
const F_IMAGE = 1;
const F_FIGURE = 4;
const F_DRAW = 10;
const F_SCRIPT = 79;

/// a には arena を渡す
pub fn parse(a: std.mem.Allocator, data: []const u8) !Project {
    if (data.len < HEADER or !std.mem.startsWith(u8, data, "AviUtl ProjectFile")) return error.NotAup;
    const head = try unpack(a, data[HEADER..], 528);
    const at = (std.mem.lastIndexOf(u8, data, EXEDIT) orelse return error.NoExedit) + EXEDIT.len;
    if (data.len < at + 4) return error.Truncated;
    const size = rd(data, at);
    if (size > MAX_OUT) return error.Truncated;
    const ex = try unpack(a, data[at + 4 ..], size);
    var p = Project{ .w = rd(head, 260), .h = rd(head, 264), .rate = rd(head, 520), .scale = rd(head, 524), .items = &.{} };
    if (p.w == 0 or p.h == 0 or p.w > 8192 or p.h > 8192 or p.rate == 0 or p.scale == 0 or p.rate / p.scale > 240 or p.rate < p.scale) return error.BadHeader;
    if (ex.len < 112 or rd(ex, 28) != OBJ) return error.BadVersion;
    const n = rd(ex, 8);
    if (n == 0 or n > 100_000) return error.NoObjects;
    // オブジェクトの前の表は長さが決まっていないので、n 個たどってちょうど終わりに着く所を探す
    const objs = try a.alloc(Obj, n);
    var s: usize = 112;
    const ok = while (s + n * OBJ <= ex.len) : (s += 4) {
        if (walk(ex, s, objs)) break true;
    } else false;
    if (!ok) return error.NoObjects;

    var out = std.ArrayListUnmanaged(Item){};
    for (objs) |o| if (readItem(ex, o)) |it| try out.append(a, it);
    std.mem.sort(Item, out.items, {}, struct {
        fn lt(_: void, x: Item, y: Item) bool {
            return if (x.layer != y.layer) x.layer < y.layer else x.begin < y.begin;
        }
    }.lt);
    p.items = out.items;
    return p;
}

/// pos: オブジェクトの場所。lead: 追加のデータ(ファイル名など)を持つ先頭のオブジェクトの場所(中間点で区切ると、先頭だけが持つ)
const Obj = struct { pos: usize, lead: usize };

fn walk(ex: []const u8, start: usize, objs: []Obj) bool {
    var p = start;
    var lead_id: i32 = -1;
    var lead: usize = 0;
    for (objs) |*o| {
        if (p + OBJ > ex.len) return false;
        const q = ex[p..][0..OBJ];
        const begin = ri(q, 8);
        const end = ri(q, 12);
        const extra = ri(q, 244);
        const id = ri(q, 80);
        if (begin < 0 or end < begin or extra < 0 or id < -1 or ri(q, 84) < 0 or ri(q, 1472) < 0 or ri(q, 1472) > 1000) return false;
        const head = id < 0 or id != lead_id;
        if (head) lead = p;
        lead_id = id;
        o.* = .{ .pos = p, .lead = lead };
        p += OBJ + (if (head) @as(usize, @intCast(extra)) else 0);
    }
    return p == ex.len;
}

fn readItem(ex: []const u8, o: Obj) ?Item {
    const q = ex[o.pos..][0..OBJ];
    if (ri(q, 1476) != 0) return null; // 別のシーンの中身
    const first = filter(q, 0) orelse return null;
    var it = Item{ .kind = undefined, .layer = rd(q, 1472), .begin = rd(q, 8), .end = rd(q, 12) };
    const extra = o.lead + OBJ + first.extra;
    switch (first.id) {
        F_VIDEO, F_IMAGE => {
            it.kind = if (first.id == F_VIDEO) .video else .image;
            const at = extra + @as(usize, if (first.id == F_IMAGE) 4 else 0);
            if (at + 260 > ex.len) return null;
            const path = std.mem.sliceTo(ex[at..][0..260], 0);
            it.name = baseName(path);
            if (it.name.len == 0) return null;
            if (first.id == F_VIDEO) it.from = @as(u32, @intCast(@max(ri(q, TRACK + first.track * 4), 1) - 1)) + (it.begin - rd(ex, o.lead + 8));
        },
        F_FIGURE => {
            if (extra + 8 > ex.len or rd(ex, extra) != 0) return null; // 0 = 背景(画面いっぱい)。丸・四角などの図形は読まない
            it.kind = .fill;
            it.color = @as(u32, ex[extra + 4]) << 16 | @as(u32, ex[extra + 5]) << 8 | ex[extra + 6];
        },
        else => return null,
    }
    for (1..12) |k| {
        const f = filter(q, k) orelse break;
        if (f.id == F_SCRIPT) {
            // 粒子のスクリプトは絵を粒にばらまくもので、元の絵を 1 枚出すと違う見た目になる
            const x = o.lead + OBJ + f.extra;
            if (x + 260 <= ex.len and std.mem.indexOf(u8, std.mem.sliceTo(ex[x + 4 ..][0..256], 0), "particle") != null) return null;
        }
        if (f.id != F_DRAW) continue;
        if (f.track + 6 > 64) return null;
        it.x = range(q, f.track, 10);
        it.y = range(q, f.track + 1, 10);
        it.zoom = range(q, f.track + 3, 10000)[0];
        const t = range(q, f.track + 4, 1000);
        it.alpha = .{ 1 - std.math.clamp(t[0], 0, 1), 1 - std.math.clamp(t[1], 0, 1) };
        return if (it.zoom > 0 and it.zoom <= 100) it else null;
    }
    return null;
}

const TRACK = 248;

fn filter(q: *const [OBJ]u8, k: usize) ?struct { id: i32, track: usize, extra: usize } {
    const r = 84 + k * 12;
    const id = ri(q, r);
    const x = ri(q, r + 8);
    const track = std.mem.readInt(u16, q[r + 4 ..][0..2], .little);
    if (id < 0 or x < 0 or x > MAX_OUT or track >= 64) return null;
    return .{ .id = id, .track = track, .extra = @intCast(x) };
}

/// 始まりと終わりの値。動かし方が「移動無し」(0)・「瞬間移動」(3)なら、始まりのまま
fn range(q: *const [OBJ]u8, t: usize, unit: f32) [2]f32 {
    const a = @as(f32, @floatFromInt(ri(q, TRACK + t * 4))) / unit;
    const mode = rd(q, TRACK + 512 + t * 4) & 0xf;
    return .{ a, if (mode == 0 or mode == 3) a else @as(f32, @floatFromInt(ri(q, TRACK + 256 + t * 4))) / unit };
}

/// Windows の道の最後の部分。Shift-JIS の 2 バイト目が「\」(0x5c)の文字(表・ソなど)で切らない
fn baseName(p: []const u8) []const u8 {
    var s: usize = 0;
    var i: usize = 0;
    while (i < p.len) : (i += 1) {
        const b = p[i];
        if ((b >= 0x81 and b <= 0x9f) or b >= 0xe0) i += 1 else if (b == '\\' or b == '/') s = i + 1;
    }
    return p[s..];
}

/// 先頭のビットが 1 なら次の 1 バイトの繰り返し、0 なら続くバイトをそのまま。長さが 0 なら、後ろの 3 バイトが長さ
fn unpack(a: std.mem.Allocator, d: []const u8, size: usize) ![]u8 {
    var out = try std.ArrayList(u8).initCapacity(a, size);
    var p: usize = 0;
    while (out.items.len < size) {
        if (p >= d.len) return error.Truncated;
        const c = d[p];
        p += 1;
        var n: usize = c & 0x7f;
        if (n == 0) {
            if (p + 3 > d.len) return error.Truncated;
            n = std.mem.readInt(u24, d[p..][0..3], .little);
            p += 3;
        }
        n = @min(n, size - out.items.len);
        const used = if (c & 0x80 != 0) 1 else n;
        if (p + used > d.len) return error.Truncated;
        if (c & 0x80 != 0) out.appendNTimesAssumeCapacity(d[p], n) else out.appendSliceAssumeCapacity(d[p..][0..n]);
        p += used;
    }
    return out.items;
}

fn rd(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}

fn ri(b: []const u8, at: usize) i32 {
    return @bitCast(rd(b, at));
}

/// フォルダの中のいちばん大きい .aup(短い版や予備が並んでいることがある)
pub fn find(dir: std.fs.Dir, buf: []u8) ?[]const u8 {
    var best: u64 = 0;
    var len: usize = 0;
    var it = dir.iterate();
    while (it.next() catch null) |e| {
        if (e.kind != .file or !std.ascii.endsWithIgnoreCase(e.name, ".aup") or e.name.len > buf.len) continue;
        const size = (dir.statFile(e.name) catch continue).size;
        if (size <= best) continue;
        best = size;
        len = e.name.len;
        @memcpy(buf[0..len], e.name);
    }
    return if (len > 0) buf[0..len] else null;
}

test "AviUtl のプロジェクト: 時刻表・中間点・壊れたファイル" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const put = struct {
        fn f(b: []u8, at: usize, v: i32) void {
            std.mem.writeInt(i32, b[at..][0..4], v, .little);
        }
    }.f;
    // 動画(中間点で 2 つに分かれ、追加のデータは先頭だけ)と、消えていく白い塗りつぶし
    const ex = try a.alloc(u8, 120 + 3 * OBJ + 260 + 8);
    @memset(ex, 0);
    put(ex, 8, 3);
    put(ex, 28, OBJ);
    var p: usize = 120;
    for (0..3) |k| {
        const q = ex[p..];
        put(q, 8, ([_]i32{ 10, 20, 5 })[k]);
        put(q, 12, ([_]i32{ 19, 29, 8 })[k]);
        put(q, 80, if (k < 2) 7 else -1);
        for (0..12) |f| put(q, 84 + f * 12, -1);
        put(q, 84, if (k < 2) F_VIDEO else F_FIGURE);
        put(q, 96, F_DRAW);
        std.mem.writeInt(u16, q[100..102], 2, .little);
        put(q, TRACK, 1); // 再生位置
        put(q, TRACK + 3 * 4, -4800); // Y(移動無しなので、終わりの値は使わない)
        put(q, TRACK + 5 * 4, 10000); // 拡大率
        const extra: usize = if (k == 0) 260 else if (k == 2) 8 else 0;
        put(q, 244, if (k < 2) 260 else 8);
        put(q, 1472, if (k < 2) 4 else 1);
        if (k == 0) @memcpy(q[OBJ..][0..11], "C:\\a\\\x83\x5c.avi"); // 「ソ」の 2 バイト目は「\」
        if (k == 2) {
            put(q, TRACK + 6 * 4 + 256, 1000);
            put(q, TRACK + 6 * 4 + 512, 1);
            @memset(q[OBJ + 4 ..][0..3], 0xff);
        }
        p += OBJ + extra;
    }
    var f = std.ArrayList(u8).init(a);
    try f.appendSlice("AviUtl ProjectFile version 0.18");
    try f.appendNTimes(0, HEADER - f.items.len);
    const pack = struct {
        fn run(o: *std.ArrayList(u8), d: []const u8) !void { // そのまま(長い形)と繰り返しの両方を通す
            try o.append(0);
            try o.writer().writeInt(u24, @intCast(d.len - 1), .little);
            try o.appendSlice(d[0 .. d.len - 1]);
            try o.appendSlice(&.{ 0x81, d[d.len - 1] });
        }
    }.run;
    var head = [_]u8{0} ** 528;
    for ([_]usize{ 260, 264, 520, 524 }, [_]i32{ 1920, 1080, 24, 1 }) |at, v| put(&head, at, v);
    try pack(&f, &head);
    try f.appendSlice(EXEDIT);
    try f.writer().writeInt(u32, @intCast(ex.len), .little);
    try pack(&f, ex);

    const pr = try parse(a, f.items);
    try t.expectEqual(@as(usize, 3), pr.items.len);
    try t.expect(pr.w == 1920 and pr.rate == 24 and pr.frames() == 30);
    const fill = pr.items[0]; // 奥のレイヤーから
    try t.expect(fill.kind == .fill and fill.color == 0xffffff and fill.alpha[0] == 1 and fill.alpha[1] == 0);
    try t.expectEqualStrings("\x83\x5c.avi", pr.items[2].name);
    try t.expect(pr.items[1].from == 0 and pr.items[2].from == 10 and pr.items[2].y[1] == -480);
    for (0..f.items.len) |n| if (parse(a, f.items[0..n])) |_| return error.TestUnexpectedResult else |_| {}; // どこで切れていても落ちない
}
