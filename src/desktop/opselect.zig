// オペレーションスペースの「選挙」: ニュースの開票速報のような画面(地球儀の代わりに真ん中へ)。
//   上: 国(米国の中間選挙 / フランス大統領選)と、上院・下院・知事 / 1 回目・決選の札
//   帯: 議席(過半数の線)や候補者の得票
//   左: 州・県を勝った(数え中は先行の)党・候補者の色で塗った地図。差が大きいほど濃く、数え中は淡く
//   右: 接戦のレース(米国)/ 2027 年の 1 回目の支持率(フランス)と、大統領の支持率
// 集めるのは ame-elect(この画面の間だけ動かす)。地図は tools/regionmap.zig で作った地域の番号の絵(elect_*.bin)を、
// 色を付けたテクスチャにして描く(Canvas に多角形の塗りが無いため)。
const std = @import("std");
const c = @import("../c.zig");
const gfx = @import("../gfx/gfx.zig");
const anim = @import("../gfx/anim.zig");
const Color = anim.Color;
const sys = @import("../platform/sys.zig");
const elect = @import("ame_lib").elect;
const App = @import("../core/app.zig").App;

pub var on: bool = false;
/// 0 = 米国、1 = フランス
var country: u8 = 0;
/// 米国: 0 上院・1 下院・2 知事。フランス: 0 = 1 回目・1 = 決選
var office: u8 = 0;

var fd: c_int = -1;
var pid: c_int = 0;
var buf: [512 * 1024]u8 = undefined;
var blen: usize = 0;

/// 受け取った行(種類ごとに arena を持ち、新しい行が来たら作り直す)
const Slot = struct {
    ar: ?std.heap.ArenaAllocator = null,
    fn alloc(self: *Slot) std.mem.Allocator {
        if (self.ar) |*a| _ = a.reset(.free_all) else self.ar = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        return self.ar.?.allocator();
    }
};
var s_us: Slot = .{};
var s_fr: [2]Slot = .{ .{}, .{} };
var s_pf: Slot = .{};
var s_pu: Slot = .{};
var us: ?elect.Us = null;
var fr: [2]?elect.Fr = .{ null, null };
var poll_fr: ?elect.Poll = null;
var poll_us: ?elect.Poll = null;
var gen: u32 = 0;

pub fn setOn(app: *App, v: bool) void {
    if (v == on) return;
    on = v;
    if (!v) return stop(app);
    const f = sys.spawnReader(&.{"ame-elect"}, &pid) orelse return;
    fd = f;
    app.loop.add(fd, c.EPOLLIN | c.EPOLLHUP, app, onRead) catch {
        _ = c.close(fd);
        fd = -1;
    };
}

fn stop(app: *App) void {
    if (fd >= 0) {
        app.loop.remove(fd);
        _ = c.close(fd);
        fd = -1;
    }
    if (pid > 0) _ = c.kill(pid, c.SIGTERM);
    pid = 0;
    blen = 0;
}

fn onRead(ctx: *anyopaque, f: c_int, _: u32) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    const n = c.read(f, buf[blen..].ptr, buf.len - blen);
    if (n <= 0) {
        if (n < 0 and std.c._errno().* == @intFromEnum(std.posix.E.AGAIN)) return;
        stop(app);
        return;
    }
    blen += @intCast(n);
    while (std.mem.indexOfScalar(u8, buf[0..blen], '\n')) |e| {
        handle(buf[0..e]);
        std.mem.copyForwards(u8, buf[0 .. blen - e - 1], buf[e + 1 .. blen]);
        blen -= e + 1;
    }
    if (blen == buf.len) blen = 0;
}

fn handle(line: []const u8) void {
    const o = std.json.ParseOptions{ .ignore_unknown_fields = true, .allocate = .alloc_always };
    const K = struct { k: []const u8 = "", r: u8 = 0, who: []const u8 = "" };
    var ar = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer ar.deinit();
    const k = std.json.parseFromSliceLeaky(K, ar.allocator(), line, .{ .ignore_unknown_fields = true }) catch return;
    const eq = std.mem.eql;
    if (eq(u8, k.k, "us")) {
        us = std.json.parseFromSliceLeaky(elect.Us, s_us.alloc(), line, o) catch return;
    } else if (eq(u8, k.k, "fr") and k.r >= 1 and k.r <= 2) {
        fr[k.r - 1] = std.json.parseFromSliceLeaky(elect.Fr, s_fr[k.r - 1].alloc(), line, o) catch return;
    } else if (eq(u8, k.k, "poll")) {
        if (eq(u8, k.who, "fr")) poll_fr = std.json.parseFromSliceLeaky(elect.Poll, s_pf.alloc(), line, o) catch return;
        if (eq(u8, k.who, "us")) poll_us = std.json.parseFromSliceLeaky(elect.Poll, s_pu.alloc(), line, o) catch return;
    } else return;
    gen +%= 1;
}

/// 札を押した(0 米国・1 フランス・10 + n 上院/下院/知事・1 回目/決選)
pub fn click(idx: usize) void {
    if (idx < 2) {
        if (country != idx) office = if (idx == 1) 1 else 0;
        country = @intCast(idx);
    } else if (idx >= 10 and idx < 13) office = @intCast(idx - 10);
    gen +%= 1;
}

// ---------------------------------------------------------------------------
// 地図(地域の番号の絵 → 色を付けたテクスチャ)
// ---------------------------------------------------------------------------

const Map = struct {
    raw: []const u8,
    w: usize = 0,
    h: usize = 0,
    n: usize = 0,
    ids: []u8 = &.{},
    /// 地域ごとの重心(州の略号を置く所)
    cen: [128][2]f32 = undefined,
    tex: c.GLuint = 0,
    key: u32 = 0xffffffff,
    fn code(self: *const Map, i: usize) []const u8 {
        const b = self.raw[9 + i * 3 ..][0..3];
        return b[0 .. std.mem.indexOfScalar(u8, b, 0) orelse 3];
    }
    fn load(self: *Map) void {
        if (self.ids.len > 0) return;
        const d = self.raw;
        self.w = std.mem.readInt(u16, d[4..6], .little);
        self.h = std.mem.readInt(u16, d[6..8], .little);
        self.n = d[8];
        self.ids = std.heap.c_allocator.alloc(u8, self.w * self.h) catch return;
        var i: usize = 9 + self.n * 3;
        var p: usize = 0;
        while (i + 3 <= d.len) : (i += 3) {
            const run = std.mem.readInt(u16, d[i + 1 ..][0..2], .little);
            @memset(self.ids[p..@min(p + run, self.ids.len)], d[i]);
            p += run;
        }
        var sum: [128][3]f32 = .{.{ 0, 0, 0 }} ** 128;
        for (self.ids, 0..) |id, k| if (id > 0) {
            sum[id - 1][0] += @floatFromInt(k % self.w);
            sum[id - 1][1] += @floatFromInt(k / self.w);
            sum[id - 1][2] += 1;
        };
        for (0..self.n) |k| self.cen[k] = if (sum[k][2] > 0) .{ sum[k][0] / sum[k][2], sum[k][1] / sum[k][2] } else .{ -1, -1 };
    }
    /// cols[k] = 地域 k の色(a = 0 なら塗らない)。境目は暗い線に
    fn build(self: *Map, cols: []const Color) void {
        const px = std.heap.c_allocator.alloc(u8, self.w * self.h * 4) catch return;
        defer std.heap.c_allocator.free(px);
        const edge = Color.hex(0x060a12);
        for (self.ids, 0..) |id, k| {
            const x = k % self.w;
            const r = if (x + 1 < self.w) self.ids[k + 1] else id;
            const d = if (k + self.w < self.ids.len) self.ids[k + self.w] else id;
            var col: Color = if (id == 0) .{ .a = 0 } else cols[id - 1];
            if (id != 0 and (r != id or d != id)) col = edge;
            if (id == 0 and ((r != 0) or (d != 0))) col = edge;
            px[k * 4 + 0] = @intFromFloat(std.math.clamp(col.r, 0, 1) * 255);
            px[k * 4 + 1] = @intFromFloat(std.math.clamp(col.g, 0, 1) * 255);
            px[k * 4 + 2] = @intFromFloat(std.math.clamp(col.b, 0, 1) * 255);
            px[k * 4 + 3] = @intFromFloat(std.math.clamp(col.a, 0, 1) * 255);
        }
        if (self.tex != 0) c.glDeleteTextures(1, &self.tex);
        self.tex = gfx.uploadImage(px.ptr, @intCast(self.w), @intCast(self.h));
    }
};
var map_us = Map{ .raw = @embedFile("elect_us.bin") };
var map_fr = Map{ .raw = @embedFile("elect_fr.bin") };

// ---------------------------------------------------------------------------
// 色
// ---------------------------------------------------------------------------

const DEM = Color.hex(0x2f6fdb);
const REP = Color.hex(0xd8343f);
const OTH = Color.hex(0xa070d0);
const NONE = Color.hex(0x2a3140);
const INK = Color.hex(0xf4ecdc);
const DIM = Color.hex(0x8a8070);
const GOLD = Color.hex(0xffb340);
const BLACK = Color.hex(0x000000);

fn partyColor(p: []const u8) Color {
    if (std.mem.eql(u8, p, "D")) return DEM;
    if (std.mem.eql(u8, p, "R")) return REP;
    if (p.len == 0) return NONE;
    return OTH;
}

/// 差(ポイント)で濃さを変える。数え中は灰色寄りに淡く
fn shade(base: Color, margin: f32, counting: bool) Color {
    const t = std.math.clamp(margin / 20, 0, 1);
    var col = Color.mix(Color.mix(base, BLACK, 0.45), base.lighten(0.08), 0.25 + 0.75 * t);
    if (counting) col = Color.mix(col, NONE, 0.55);
    return col;
}

/// フランスの候補者の色(党の色。姓で見分ける)
fn frColor(name: []const u8) Color {
    var b: [64]u8 = undefined;
    const n = @min(name.len, b.len);
    const up = std.ascii.upperString(b[0..n], name[0..n]);
    const T = struct { []const u8, u32 };
    for ([_]T{
        .{ "MACRON", 0xf5b700 },   .{ "ATTAL", 0xf5b700 },      .{ "PHILIPPE", 0xe09a00 }, .{ "LE PEN", 0x2448a8 },
        .{ "BARDELLA", 0x2448a8 }, .{ "LENCHON", 0xc9302c },    .{ "ZEMMOUR", 0x6b4e3d },  .{ "PECRESSE", 0x4b9be0 },
        .{ "CRESSE", 0x4b9be0 },   .{ "RETAILLEAU", 0x4b9be0 }, .{ "LISNARD", 0x5aa8f0 },  .{ "BERTRAND", 0x4b9be0 },
        .{ "JADOT", 0x3baa4a },    .{ "TONDELIER", 0x3baa4a },  .{ "HIDALGO", 0xf07aa0 },  .{ "GLUCKSMANN", 0xf07aa0 },
        .{ "HOLLANDE", 0xf07aa0 }, .{ "ROUSSEL", 0xe01020 },    .{ "LASSALLE", 0xa08060 }, .{ "DUPONT-AIGNAN", 0x2c5fa8 },
        .{ "ARTHAUD", 0x8b0000 },  .{ "POUTOU", 0x8b0000 },     .{ "VILLEPIN", 0x9a7fd0 }, .{ "RUFFIN", 0xd05060 },
    }) |e| if (std.mem.indexOf(u8, up, e[0]) != null) return Color.hex(e[1]);
    // 知らない人: 名前から決まる落ち着いた色
    const h = std.hash.Wyhash.hash(0, name);
    return Color.hex(@as(u32, @truncate(h)) & 0x7f7f7f | 0x404040);
}

// ---------------------------------------------------------------------------
// 描く
// ---------------------------------------------------------------------------

pub const HitFn = *const fn (x: f32, y: f32, w: f32, h: f32, idx: usize) void;

fn tab(cv: *gfx.Canvas, x: f32, y: f32, w: f32, u: f32, label: []const u8, sel: bool, col: Color, hit: HitFn, idx: usize) void {
    cv.rect(x, y, w, 24 * u, 0, col.alpha(if (sel) 0.55 else 0.14));
    cv.rectBorder(x, y, w, 24 * u, 0, .{ .a = 0 }, col.alpha(0.7), 1 * u);
    _ = cv.text(x + w / 2, y + 17 * u, 12 * u, if (sel) INK else col.lighten(0.3), label, .{ .bold = true, .alignment = .center });
    hit(x, y, w, 24 * u, idx);
}

pub fn draw(cv: *gfx.Canvas, area: [4]f32, u: f32, t: f32, hit: HitFn) void {
    map_us.load();
    map_fr.load();
    const x0 = area[0];
    const y0 = area[1] + 36 * u;
    const w = area[2];
    const h = area[3] - 36 * u;
    // 国と、見るものの札
    {
        var bx = x0;
        tab(cv, bx, y0, 150 * u, u, "米国 中間選挙 2026", country == 0, GOLD, hit, 0);
        bx += 158 * u;
        tab(cv, bx, y0, 150 * u, u, "フランス 大統領選", country == 1, GOLD, hit, 1);
        bx += 170 * u;
        const labels: []const []const u8 = if (country == 0) &.{ "上院", "下院", "知事" } else &.{ "1 回目", "決選投票" };
        for (labels, 0..) |l, i| {
            tab(cv, bx, y0, 76 * u, u, l, office == i, Color.hex(0x9fb6d8), hit, 10 + i);
            bx += 82 * u;
        }
        // 速報らしく、点滅する印
        const live = if (country == 0) (if (us) |v| anyCounting(v) else false) else (if (fr[office]) |f| f.live else false);
        const lc = if (live) Color.hex(0xff3040) else DIM;
        cv.rect(x0 + w - 92 * u, y0 + 6 * u, 10 * u, 10 * u, 5 * u, lc.alpha(if (live) 0.6 + 0.4 * @sin(t * 5) else 0.8));
        _ = cv.text(x0 + w, y0 + 16 * u, 12 * u, lc, if (live) "開票速報" else "確定", .{ .bold = true, .alignment = .right });
    }
    const band_y = y0 + 34 * u;
    const band_h = 70 * u;
    const body_y = band_y + band_h + 12 * u;
    const body_h = h - (body_y - y0) - 22 * u;
    const map_w = w * 0.62;
    const side_x = x0 + map_w + 16 * u;
    const side_w = w - map_w - 16 * u;
    if (country == 0) {
        const v = us orelse return waiting(cv, x0, y0, w, h, u);
        drawUsBand(cv, v, x0, band_y, w, band_h, u);
        drawUsMap(cv, v, x0, body_y, map_w, body_h, u);
        drawKeyRaces(cv, v, side_x, body_y, side_w, body_h - 96 * u, u);
        drawApproval(cv, side_x, body_y + body_h - 86 * u, side_w, u);
        _ = cv.text(x0, y0 + h - 4 * u, 10 * u, DIM, "数え: Call the Map(CC BY 4.0。州・郡の選挙管理の公式の数え、一部 civicAPI)· 支持率: Wikipedia の集計", .{ .max_w = w });
    } else {
        const f = fr[office] orelse return waiting(cv, x0, y0, w, h, u);
        drawFrBand(cv, f, x0, band_y, w, band_h, u);
        drawFrMap(cv, f, x0, body_y, map_w, body_h, u);
        drawFrPolls(cv, side_x, body_y, side_w, body_h, u);
        _ = cv.text(x0, y0 + h - 4 * u, 10 * u, DIM, if (f.live) "数え: フランス内務省(data.gouv.fr)· 支持率: Wikipedia の調査の表" else "2027 年の結果が出るまでは前回 2022 年(内務省・data.gouv.fr)· 支持率: Wikipedia の調査の表", .{ .max_w = w });
    }
}

fn waiting(cv: *gfx.Canvas, x: f32, y: f32, w: f32, h: f32, u: f32) void {
    _ = cv.text(x + w / 2, y + h / 2, 14 * u, GOLD, "受信中…", .{ .alignment = .center, .bold = true });
}

fn anyCounting(v: elect.Us) bool {
    return v.sen[3] + v.house[3] + v.gov[3] > 0;
}

/// 議席の帯: 左から民主、右から共和、真ん中に過半数の線
fn seatBar(cv: *gfx.Canvas, x: f32, y: f32, w: f32, h: f32, u: f32, d: f32, r: f32, o: f32, total: f32, need: f32, title: []const u8) void {
    var b: [64]u8 = undefined;
    _ = cv.text(x, y + 26 * u, 26 * u, DEM.lighten(0.25), std.fmt.bufPrint(&b, "民主 {d:.0}", .{d}) catch "", .{ .bold = true });
    _ = cv.text(x + w, y + 26 * u, 26 * u, REP.lighten(0.2), std.fmt.bufPrint(&b, "{d:.0} 共和", .{r}) catch "", .{ .bold = true, .alignment = .right });
    _ = cv.text(x + w / 2, y + 14 * u, 12 * u, INK, title, .{ .bold = true, .alignment = .center });
    if (need > 0) _ = cv.text(x + w / 2, y + 30 * u, 11 * u, GOLD, std.fmt.bufPrint(&b, "過半数 {d:.0}", .{need}) catch "", .{ .alignment = .center });
    const by = y + 38 * u;
    const bh = h - 40 * u;
    cv.rect(x, by, w, bh, 0, NONE.alpha(0.7));
    const k = w / total;
    cv.rectGrad(x, by, d * k, bh, 0, DEM.lighten(0.15), Color.mix(DEM, BLACK, 0.2));
    cv.rectGrad(x + w - r * k, by, r * k, bh, 0, REP.lighten(0.15), Color.mix(REP, BLACK, 0.2));
    if (o > 0) cv.rect(x + d * k, by, o * k, bh, 0, OTH);
    if (need > 0) {
        const mx = x + w / 2;
        cv.line(mx, by - 4 * u, mx, by + bh + 4 * u, 2 * u, GOLD);
    }
}

fn drawUsBand(cv: *gfx.Canvas, v: elect.Us, x: f32, y: f32, w: f32, h: f32, u: f32) void {
    var b: [96]u8 = undefined;
    switch (office) {
        0 => {
            const d: f32 = @floatFromInt(v.sen[0] + elect.SEN_HOLD[0]);
            const r: f32 = @floatFromInt(v.sen[1] + elect.SEN_HOLD[1]);
            seatBar(cv, x, y, w, h, u, d, r, @floatFromInt(v.sen[2]), 100, 51, std.fmt.bufPrint(&b, "上院 100 議席(改選 {d}・民主系は無所属 2 を含む)", .{v.sen[0] + v.sen[1] + v.sen[2] + v.sen[3]}) catch "");
        },
        1 => seatBar(cv, x, y, w, h, u, @floatFromInt(v.house[0]), @floatFromInt(v.house[1]), @floatFromInt(v.house[2]), 435, 218, "下院 435 議席(全部改選)"),
        else => seatBar(cv, x, y, w, h, u, @floatFromInt(v.gov[0]), @floatFromInt(v.gov[1]), @floatFromInt(v.gov[2]), @floatFromInt(@max(v.gov[0] + v.gov[1] + v.gov[2] + v.gov[3], 1)), 0, std.fmt.bufPrint(&b, "知事(改選 {d} 州)", .{v.gov[0] + v.gov[1] + v.gov[2] + v.gov[3]}) catch ""),
    }
}

/// 地図の絵を、縦横比を保って矩形の真ん中に
fn fit(m: *const Map, x: f32, y: f32, w: f32, h: f32) [4]f32 {
    const mw: f32 = @floatFromInt(m.w);
    const mh: f32 = @floatFromInt(m.h);
    const s = @min(w / mw, h / mh);
    return .{ x + (w - mw * s) / 2, y + (h - mh * s) / 2, mw * s, mh * s };
}

fn drawUsMap(cv: *gfx.Canvas, v: elect.Us, x: f32, y: f32, w: f32, h: f32, u: f32) void {
    const m = &map_us;
    if (m.ids.len == 0) return;
    const key = gen *% 4 +% office;
    if (m.key != key) {
        var cols: [128]Color = undefined;
        for (0..m.n) |k| {
            cols[k] = NONE.alpha(0.9);
            const code = m.code(k);
            for (v.st) |s| if (std.mem.eql(u8, s.s, code)) {
                cols[k] = switch (office) {
                    0 => if (s.sen.len > 0) shade(partyColor(s.sen), s.sm, s.sc) else NONE.alpha(0.9),
                    1 => blk: {
                        const tot: f32 = @floatFromInt(s.hd + s.hr + s.ho);
                        if (tot == 0) break :blk NONE.alpha(0.9);
                        const dd: f32 = @floatFromInt(s.hd);
                        const rr: f32 = @floatFromInt(s.hr);
                        // 州の議員団の多数の党。差は議席の割合の差(全部取れば濃い)
                        break :blk shade(if (dd > rr) DEM else if (rr > dd) REP else OTH, @abs(dd - rr) / tot * 40, s.hu > 0);
                    },
                    else => if (s.gov.len > 0) shade(partyColor(s.gov), s.gm, s.gc) else NONE.alpha(0.9),
                };
            };
        }
        m.build(cols[0..m.n]);
        m.key = key;
    }
    const r = fit(m, x, y, w, h);
    cv.image(m.tex, r[0], r[1], r[2], r[3], 0);
    // 州の略号(小さい州は重なるので、地図が十分大きいときだけ)
    if (r[2] > 420 * u) {
        const s = r[2] / @as(f32, @floatFromInt(m.w));
        for (0..m.n) |k| {
            const cc = m.cen[k];
            if (cc[0] < 0) continue;
            _ = cv.text(r[0] + cc[0] * s, r[1] + cc[1] * s + 4 * u, 9 * u, INK.alpha(0.75), m.code(k), .{ .alignment = .center, .bold = true });
        }
    }
    // 凡例
    var lx = x;
    const ly = y + h - 6 * u;
    for ([_]struct { []const u8, Color }{ .{ "民主", DEM }, .{ "共和", REP }, .{ if (office == 1) "その他・分け合い" else "その他", OTH }, .{ "改選なし", NONE } }) |e| {
        cv.rect(lx, ly - 9 * u, 10 * u, 10 * u, 2 * u, e[1]);
        lx += 14 * u + cv.text(lx + 14 * u, ly, 10 * u, INK.alpha(0.8), e[0], .{}) + 10 * u;
    }
    _ = cv.text(lx, ly, 10 * u, DIM, "濃いほど差が大きい・淡いのは開票中", .{});
}

fn statusLabel(s: []const u8) struct { []const u8, Color } {
    if (std.mem.eql(u8, s, "final")) return .{ "確定", Color.hex(0x7fc48a) };
    if (std.mem.eql(u8, s, "called")) return .{ "当確", GOLD };
    return .{ "開票中", Color.hex(0xff5060) };
}

fn drawKeyRaces(cv: *gfx.Canvas, v: elect.Us, x: f32, y: f32, w: f32, h: f32, u: f32) void {
    _ = cv.text(x, y + 12 * u, 13 * u, GOLD, "接戦 KEY RACES", .{ .bold = true });
    var yy = y + 24 * u;
    var b: [48]u8 = undefined;
    for (v.key) |r| {
        if (yy + 58 * u > y + h) break;
        // 見ている札に合うレースだけ(上院・知事。下院のときは両方)
        const sen = std.mem.startsWith(u8, r.id, "SEN-");
        if ((office == 0 and !sen) or (office == 2 and sen)) continue;
        const st = statusLabel(r.status);
        cv.rect(x, yy, w, 54 * u, 0, Color.hex(0xffffff).alpha(0.04));
        _ = cv.text(x + 8 * u, yy + 15 * u, 12 * u, INK, r.title, .{ .bold = true, .max_w = w - 70 * u });
        _ = cv.text(x + w - 8 * u, yy + 15 * u, 11 * u, st[1], st[0], .{ .bold = true, .alignment = .right });
        var cy = yy + 22 * u;
        for (r.c[0..@min(r.c.len, 2)]) |cd| {
            const col = partyColor(cd.p);
            cv.rect(x + 8 * u, cy + 2 * u, 4 * u, 12 * u, 0, col);
            _ = cv.text(x + 18 * u, cy + 12 * u, 11 * u, if (cd.won) INK else INK.alpha(0.75), cd.n, .{ .bold = cd.won, .max_w = w * 0.5 });
            const bw = (w * 0.3) * std.math.clamp(cd.pct / 100, 0, 1);
            cv.rect(x + w * 0.6, cy + 3 * u, bw, 9 * u, 0, col.alpha(0.85));
            _ = cv.text(x + w - 8 * u, cy + 12 * u, 11 * u, INK, std.fmt.bufPrint(&b, "{d:.1}%", .{cd.pct}) catch "", .{ .alignment = .right, .bold = true });
            cy += 15 * u;
        }
        yy += 60 * u;
    }
}

fn drawApproval(cv: *gfx.Canvas, x: f32, y: f32, w: f32, u: f32) void {
    const p = poll_us orelse return;
    if (p.c.len == 0 or p.dis.len == 0) return;
    var b: [96]u8 = undefined;
    cv.rect(x, y, w, 80 * u, 0, Color.hex(0xffffff).alpha(0.04));
    _ = cv.text(x + 8 * u, y + 16 * u, 13 * u, GOLD, "大統領の支持率", .{ .bold = true });
    _ = cv.text(x + w - 8 * u, y + 16 * u, 10 * u, DIM, std.fmt.bufPrint(&b, "{d} の集計の平均 · {s}", .{ p.n, p.last }) catch "", .{ .alignment = .right, .max_w = w * 0.55 });
    const ap = p.c[0].pct;
    const dp = p.dis[0];
    _ = cv.text(x + 8 * u, y + 42 * u, 17 * u, Color.hex(0x7fc48a), std.fmt.bufPrint(&b, "支持 {d:.1}%", .{ap}) catch "", .{ .bold = true });
    _ = cv.text(x + w - 8 * u, y + 42 * u, 17 * u, Color.hex(0xe07a50), std.fmt.bufPrint(&b, "{d:.1}% 不支持", .{dp}) catch "", .{ .bold = true, .alignment = .right });
    const bx = x + 8 * u;
    const bw = w - 16 * u;
    cv.rect(bx, y + 56 * u, bw, 12 * u, 0, NONE);
    cv.rect(bx, y + 56 * u, bw * ap / 100, 12 * u, 0, Color.hex(0x7fc48a));
    cv.rect(bx + bw * (1 - dp / 100), y + 56 * u, bw * dp / 100, 12 * u, 0, Color.hex(0xe07a50));
    cv.line(bx + bw / 2, y + 52 * u, bx + bw / 2, y + 72 * u, 1.5 * u, INK.alpha(0.6));
}

fn drawFrBand(cv: *gfx.Canvas, f: elect.Fr, x: f32, y: f32, w: f32, h: f32, u: f32) void {
    var order: [16]usize = undefined;
    const n = @min(f.c.len, order.len);
    for (0..n) |i| order[i] = i;
    std.mem.sort(usize, order[0..n], f.c, struct {
        fn lt(cs: []elect.Cand, a: usize, b: usize) bool {
            return cs[a].pct > cs[b].pct;
        }
    }.lt);
    const show = @min(n, if (f.r == 2) @as(usize, 2) else 4);
    const cw = (w - @as(f32, @floatFromInt(show - 1)) * 10 * u) / @as(f32, @floatFromInt(@max(show, 1)));
    var b: [64]u8 = undefined;
    for (order[0..show], 0..) |ci, k| {
        const cd = f.c[ci];
        const cx = x + @as(f32, @floatFromInt(k)) * (cw + 10 * u);
        const col = frColor(cd.n);
        cv.rect(cx, y, cw, h, 0, col.alpha(0.16));
        cv.rect(cx, y, 5 * u, h, 0, col);
        _ = cv.text(cx + 14 * u, y + 20 * u, 13 * u, INK, cd.n, .{ .bold = true, .max_w = cw - 20 * u });
        _ = cv.text(cx + 14 * u, y + 52 * u, 28 * u, col.lighten(0.35), std.fmt.bufPrint(&b, "{d:.2}%", .{cd.pct}) catch "", .{ .bold = true });
        _ = cv.text(cx + cw - 8 * u, y + 52 * u, 10 * u, DIM, std.fmt.bufPrint(&b, "{d} 票", .{cd.v}) catch "", .{ .alignment = .right });
        cv.rect(cx + 14 * u, y + h - 10 * u, (cw - 22 * u) * cd.pct / 100, 4 * u, 0, col);
    }
}

fn drawFrMap(cv: *gfx.Canvas, f: elect.Fr, x: f32, y: f32, w: f32, h: f32, u: f32) void {
    const m = &map_fr;
    if (m.ids.len == 0) return;
    const key = gen *% 4 +% office +% 100;
    if (m.key != key) {
        var cols: [128]Color = undefined;
        for (0..m.n) |k| {
            cols[k] = NONE.alpha(0.9);
            for (f.dep) |d| if (std.mem.eql(u8, d.c, m.code(k)) and d.w < f.c.len) {
                // 勝った候補者の色、得票率が高いほど濃く(1 回目は 25〜50%、決選は 50〜75%)
                const lo: f32 = if (f.r == 2) 50 else 20;
                cols[k] = shade(frColor(f.c[d.w].n), (d.pct - lo) * 0.8, false);
            };
        }
        m.build(cols[0..m.n]);
        m.key = key;
    }
    const r = fit(m, x, y, w, h - 16 * u);
    cv.image(m.tex, r[0], r[1], r[2], r[3], 0);
    var b: [96]u8 = undefined;
    _ = cv.text(x, y + h - 4 * u, 10 * u, INK.alpha(0.8), std.fmt.bufPrint(&b, "{s} · 投票率 {d:.1}% · 県ごとの首位(濃いほど得票率が高い)", .{ f.title, f.turnout }) catch "", .{ .max_w = w });
}

fn drawFrPolls(cv: *gfx.Canvas, x: f32, y: f32, w: f32, h: f32, u: f32) void {
    _ = cv.text(x, y + 12 * u, 13 * u, GOLD, "2027 年 支持率(1 回目の調査)", .{ .bold = true });
    const p = poll_fr orelse return;
    var b: [96]u8 = undefined;
    _ = cv.text(x, y + 28 * u, 10 * u, DIM, std.fmt.bufPrint(&b, "直近 {d} 件の平均 · 最新 {s}", .{ p.n, p.last }) catch "", .{ .max_w = w });
    var yy = y + 40 * u;
    const top = if (p.c.len > 0) p.c[0].pct else 1;
    for (p.c) |cd| {
        if (yy + 26 * u > y + h) break;
        const col = frColor(cd.n);
        _ = cv.text(x, yy + 11 * u, 11 * u, INK, cd.n, .{ .bold = true, .max_w = w * 0.62 });
        _ = cv.text(x + w, yy + 11 * u, 12 * u, col.lighten(0.35), std.fmt.bufPrint(&b, "{d:.1}%", .{cd.pct}) catch "", .{ .bold = true, .alignment = .right });
        cv.rect(x, yy + 15 * u, w, 6 * u, 0, NONE.alpha(0.6));
        cv.rectGrad(x, yy + 15 * u, w * cd.pct / @max(top, 1) * 0.95, 6 * u, 0, col.lighten(0.2), col);
        yy += 28 * u;
    }
}
