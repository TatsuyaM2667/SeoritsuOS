// オペレーションスペース: 固定のワークスペース(タグ 22。Super+O・バーの ◈)に、情報の作戦室を描く。
//
// 真ん中に地球儀(陸地は点、ニュースの場所が光って東京へ線が伸びる)、左に脆弱性(CVE・CVSS の点数で色分け)と
// サイバーのニュース、右に動画(ニュースチャンネルの新しい動画を音なしで流す)と国際・国内・IT・市場のニュース、
// 下に 3 つの判定(サイバー・国際・市場の警戒度)と相場。緊急のものが届くと赤い速報の帯を出し、
// 地球儀をその場所へ回し、ほかのワークスペースにいても通知を出す。
// 情報は ame-intel(src/cmd/ame-intel.zig)が集めて JSON の行で送ってくる。ame-shell の起動と一緒に動かす。
// 描くのは壁紙のサーフェス(wallpaper.zig)で、このワークスペースにいる間だけ(窓はその上に並ぶ)。
const std = @import("std");
const c = @import("../c.zig");
const gfx = @import("../gfx/gfx.zig");
const anim = @import("../gfx/anim.zig");
const icons = @import("../gfx/icons.zig");
const loop = @import("../platform/loop.zig");
const sys = @import("../platform/sys.zig");
const video = @import("video.zig");
const surface = @import("../core/surface.zig");
const appmod = @import("../core/app.zig");
const App = appmod.App;
const Output = appmod.Output;
const Color = anim.Color;

/// オペレーションスペースのタグ(1..9 は普通のワークスペース、21 はスクラッチパッド)
pub const TAG: u32 = 1 << 21;
pub const APP_NAME = "オペレーションスペース";

const Cat = enum { cve, cyber, world, jp, it, market };
const cat_label = [_][]const u8{ "脆弱性", "サイバー", "国際", "国内", "IT", "市場" };

const Item = struct {
    id: Str(96) = .{},
    cat: Cat = .world,
    src: Str(32) = .{},
    sev: u8 = 0,
    title: Str(400) = .{},
    url: Str(400) = .{},
    img: Str(300) = .{},
    clip: Str(300) = .{},
    t: i64 = 0,
    geo: bool = false,
    lat: f32 = 0,
    lon: f32 = 0,
    score: f32 = 0,
    /// 届いた時刻(app.timeSec)。地球儀の光り始め
    born: f32 = 0,
    tex: c.GLuint = 0,
    tex_failed: bool = false,
    used: bool = false,
};

fn Str(comptime N: usize) type {
    return struct {
        b: [N]u8 = undefined,
        n: usize = 0,
        fn set(self: *@This(), s: []const u8) void {
            var k = @min(s.len, N);
            while (k > 0 and k < s.len and (s[k] & 0xC0) == 0x80) k -= 1;
            @memcpy(self.b[0..k], s[0..k]);
            self.n = k;
        }
        fn get(self: *const @This()) []const u8 {
            return self.b[0..self.n];
        }
    };
}

const Quote = struct { sym: Str(16) = .{}, name: Str(32) = .{}, price: f32 = 0, chg: f32 = 0, spark: [48]f32 = undefined, n: usize = 0 };

const MAX = 160;
var items: [MAX]Item = [_]Item{.{}} ** MAX;
var quotes: [8]Quote = [_]Quote{.{}} ** 8;
var n_quotes: usize = 0;

// ame-intel
var fd: c_int = -1;
var pid: c_int = 0;
var rbuf: [65536]u8 = undefined;
var rlen: usize = 0;
var retry: ?loop.Timer = null;
/// 起動し直すまでの待ち(失敗が続くと倍にする。入っていない環境で 1 分ごとに起動し続けないように)
var retry_ms: u64 = 60_000;
var the_app: ?*App = null;

// 速報(緊急のもの)の順番待ち。今出しているのは alerts[0]
var alerts: [8]usize = undefined;
var n_alerts: usize = 0;
var alert_t0: f32 = -100;
var last_notify_ms: u64 = 0;

// 動画
var player: ?*video.Player = null;
var player_out: ?*Output = null;
var clip_idx: usize = MAX;
var clip_t0: f32 = 0;

// 地球儀
var lon0: f32 = 120;
var last_t: f32 = 0;
var back_tags: u32 = 1;

// クリックできる所(描くたびに作り直す)
const Hit = struct { x: f32, y: f32, w: f32, h: f32, item: usize };
var hits: [64]Hit = undefined;
var n_hits: usize = 0;

const ORANGE = Color.hex(0xff7a1a);
const AMBER = Color.hex(0xffb340);
const RED = Color.hex(0xff2a36);
const GREEN = Color.hex(0x3dffa0);
const CYAN = Color.hex(0x48d8ff);
const INK = Color.hex(0xffe9d6);
const DIM = Color.hex(0xb08a70);

fn sevColor(s: u8) Color {
    return switch (s) {
        0 => CYAN,
        1 => Color.hex(0xffd23a),
        2 => ORANGE,
        else => RED,
    };
}
const sev_label = [_][]const u8{ "平常", "注意", "警戒", "緊急" };

// ---------------- ame-intel を動かす ----------------

/// ame-shell の起動時に呼ぶ: ame-intel を動かし、送ってくる行を読む
pub fn start(app: *App) void {
    the_app = app;
    if (fd >= 0) return;
    const f = sys.spawnReader(&.{"ame-intel"}, &pid) orelse return scheduleRetry(app);
    fd = f;
    app.loop.add(fd, c.EPOLLIN | c.EPOLLHUP, app, onRead) catch {
        _ = c.close(fd);
        fd = -1;
    };
}

/// ame-intel が終わった・起動できなかった: しばらくしてもう一度
fn scheduleRetry(app: *App) void {
    if (retry == null) {
        retry = loop.Timer.init() catch return;
        app.loop.add(retry.?.fd, c.EPOLLIN, app, onRetry) catch return;
    }
    retry.?.arm(retry_ms, 0);
    retry_ms = @min(retry_ms * 2, 30 * 60_000);
}

fn onRetry(ctx: *anyopaque, tfd: c_int, _: u32) void {
    var x: u64 = 0;
    _ = c.read(tfd, &x, 8);
    start(@ptrCast(@alignCast(ctx)));
}

fn onRead(ctx: *anyopaque, f: c_int, _: u32) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    const n = c.read(f, rbuf[rlen..].ptr, rbuf.len - rlen);
    if (n <= 0) {
        if (n < 0 and std.c._errno().* == @intFromEnum(std.posix.E.AGAIN)) return;
        app.loop.remove(f);
        _ = c.close(f);
        fd = -1;
        rlen = 0;
        scheduleRetry(app);
        return;
    }
    rlen += @intCast(n);
    retry_ms = 60_000;
    var changed = false;
    while (std.mem.indexOfScalar(u8, rbuf[0..rlen], '\n')) |e| {
        changed = handleLine(app, rbuf[0..e]) or changed;
        std.mem.copyForwards(u8, rbuf[0 .. rlen - e - 1], rbuf[e + 1 .. rlen]);
        rlen -= e + 1;
    }
    // 1 行が長すぎる(壊れている): 捨てる
    if (rlen == rbuf.len) rlen = 0;
    if (changed) redraw(app);
}

fn redraw(app: *App) void {
    for (app.outputs.items) |o| if (visibleOn(o)) if (o.wall) |w| w.surf.schedule();
}

fn handleLine(app: *App, ln: []const u8) bool {
    const L = struct {
        k: []const u8 = "",
        id: []const u8 = "",
        cat: []const u8 = "",
        src: []const u8 = "",
        sev: u8 = 0,
        title: []const u8 = "",
        url: []const u8 = "",
        img: []const u8 = "",
        clip: []const u8 = "",
        t: i64 = 0,
        geo: bool = false,
        lat: f32 = 0,
        lon: f32 = 0,
        score: f32 = 0,
        new: bool = false,
        sym: []const u8 = "",
        name: []const u8 = "",
        price: f32 = 0,
        chg: f32 = 0,
        spark: []const f32 = &.{},
    };
    const p = std.json.parseFromSlice(L, std.heap.c_allocator, ln, .{ .ignore_unknown_fields = true }) catch return false;
    defer p.deinit();
    const v = p.value;
    if (std.mem.eql(u8, v.k, "quote")) {
        var q: *Quote = for (quotes[0..n_quotes]) |*x| {
            if (std.mem.eql(u8, x.sym.get(), v.sym)) break x;
        } else blk: {
            if (n_quotes == quotes.len) return false;
            n_quotes += 1;
            break :blk &quotes[n_quotes - 1];
        };
        q.sym.set(v.sym);
        q.name.set(v.name);
        q.price = v.price;
        q.chg = v.chg;
        q.n = @min(v.spark.len, q.spark.len);
        @memcpy(q.spark[0..q.n], v.spark[0..q.n]);
        return true;
    }
    if (!std.mem.eql(u8, v.k, "item")) return false;
    const cat = std.meta.stringToEnum(Cat, v.cat) orelse return false;
    const slot = slotFor(v.id);
    const it = &items[slot];
    if (it.tex != 0) c.glDeleteTextures(1, &it.tex);
    // 速報の順番待ちと動画が古い項目を指さないように
    dropAlert(slot);
    if (clip_idx == slot) clip_idx = MAX;
    it.* = .{ .cat = cat, .sev = v.sev, .t = v.t, .geo = v.geo, .lat = v.lat, .lon = v.lon, .score = v.score, .born = app.timeSec(), .used = true };
    it.id.set(v.id);
    it.src.set(v.src);
    it.title.set(v.title);
    it.url.set(v.url);
    it.img.set(v.img);
    it.clip.set(v.clip);
    if (v.new and v.sev >= 3) breaking(app, slot);
    return true;
}

/// 入れる場所: 同じ ID → 空き → 一番多い分野の一番古いもの(どの分野も消えてしまわないように)
fn slotFor(id: []const u8) usize {
    var free: ?usize = null;
    var counts = [_]usize{0} ** @typeInfo(Cat).Enum.fields.len;
    for (&items, 0..) |*x, i| {
        if (!x.used) {
            if (free == null) free = i;
            continue;
        }
        if (std.mem.eql(u8, x.id.get(), id)) return i;
        counts[@intFromEnum(x.cat)] += 1;
    }
    if (free) |i| return i;
    const big: Cat = @enumFromInt(std.mem.indexOfMax(usize, &counts));
    var slot: usize = 0;
    var oldest: i64 = std.math.maxInt(i64);
    for (&items, 0..) |*x, i| if (x.cat == big and x.t < oldest) {
        oldest = x.t;
        slot = i;
    };
    return slot;
}

/// 緊急のものが届いた:速報の帯の順番待ちに入れ、ほかのワークスペースにいても通知を出す(20 秒に 1 回まで)
fn breaking(app: *App, i: usize) void {
    if (n_alerts < alerts.len) {
        alerts[n_alerts] = i;
        n_alerts += 1;
        if (n_alerts == 1) alert_t0 = app.timeSec();
    }
    // 動画のあるものはすぐ流す
    if (items[i].clip.n > 0) clip_idx = i;
    const now = loop.nowMs();
    if (now -| last_notify_ms < 20_000) return;
    last_notify_ms = now;
    var sb: [96]u8 = undefined;
    const summary = std.fmt.bufPrint(&sb, "緊急速報 · {s} · {s}", .{ cat_label[@intFromEnum(items[i].cat)], items[i].src.get() }) catch "緊急速報";
    _ = app.notifs.postUrgency(APP_NAME, summary, items[i].title.get(), 0, 1);
}

fn dropAlert(i: usize) void {
    var k: usize = 0;
    while (k < n_alerts) {
        if (alerts[k] == i) {
            std.mem.copyForwards(usize, alerts[k .. n_alerts - 1], alerts[k + 1 .. n_alerts]);
            n_alerts -= 1;
        } else k += 1;
    }
}

// ---------------- ワークスペース ----------------

pub fn visibleOn(out: *const Output) bool {
    return out.focused_tags == TAG;
}

/// Super+O・ame-ctl ops: オペレーションスペースへ移る・前のワークスペースへもどる
pub fn command(app: *App, arg: []const u8) []const u8 {
    const o = app.activeOutput() orelse return "error: no output";
    const in = visibleOn(o);
    const eq = std.mem.eql;
    if (eq(u8, arg, "status")) return if (fd >= 0) "running" else "stopped";
    const go = if (eq(u8, arg, "show")) true else if (eq(u8, arg, "hide")) false else !in;
    if (go and !in) {
        if (o.focused_tags != 0) back_tags = o.focused_tags;
        app.focusTags(TAG);
    } else if (!go and in) app.focusTags(back_tags);
    return "ok";
}

/// 通知(APP_NAME)を押した: オペレーションスペースへ
pub fn show(app: *App) void {
    _ = command(app, "show");
}

/// この出力では描かなくなった: 動画を止め、絵を捨てる(メモリを返す)
pub fn leave(app: *App, out: *Output) void {
    if (player_out == out) stopPlayer(app);
    for (app.outputs.items) |o| if (visibleOn(o)) return;
    for (&items) |*it| if (it.tex != 0) {
        c.glDeleteTextures(1, &it.tex);
        it.tex = 0;
    };
}

// ---------------- 動画 ----------------

fn stopPlayer(app: *App) void {
    if (player) |p| {
        app.loop.remove(p.pipe_r);
        p.destroy(app.alloc);
    }
    player = null;
    player_out = null;
}

fn onVideo(ctx: *anyopaque, _: c_int, _: u32) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    const p = player orelse return;
    if (p.pump()) if (player_out) |o| if (o.wall) |w| w.surf.schedule();
    _ = app;
}

/// 流す動画を選ぶ: 速報のもの → 新しいものから順に 45 秒ずつ
fn pickClip(t: f32) ?usize {
    if (clip_idx < MAX and items[clip_idx].used and items[clip_idx].clip.n > 0 and t - clip_t0 < 45) return clip_idx;
    // 今のものより古い中で一番新しいもの(無ければ一番新しいもの)
    const cur_t: i64 = if (clip_idx < MAX and items[clip_idx].used) items[clip_idx].t else std.math.maxInt(i64);
    var best: ?usize = null;
    var newest: ?usize = null;
    for (&items, 0..) |*it, i| {
        if (!it.used or it.clip.n == 0) continue;
        if (newest == null or it.t > items[newest.?].t) newest = i;
        if (it.t < cur_t and (best == null or it.t > items[best.?].t)) best = i;
    }
    return best orelse newest;
}

/// 壁紙を描く前に呼ぶ(GL はこの出力のサーフェスが current): 動画の新しいコマをテクスチャへ
pub fn renderVideo(app: *App, out: *Output) void {
    if (player_out != null and player_out != out) return;
    const t = app.timeSec();
    const want = pickClip(t);
    if (want != clip_idx or player == null) {
        if (want != clip_idx or (want != null and player == null and t - clip_t0 > 2)) {
            stopPlayer(app);
            clip_idx = want orelse MAX;
            clip_t0 = t;
            if (want) |i| {
                var pb: [310]u8 = undefined;
                const path = std.fmt.bufPrint(&pb, "{s}", .{items[i].clip.get()}) catch return;
                if (video.Player.create(app.alloc, path, 640, 360)) |p| {
                    player = p;
                    player_out = out;
                    app.loop.add(p.pipe_r, c.EPOLLIN, app, onVideo) catch {};
                }
            }
        }
    }
    if (player) |p| {
        if (p.failed) {
            // 再生できない動画は飛ばす
            items[clip_idx].clip.n = 0;
            stopPlayer(app);
            return;
        }
        p.render();
    }
}

// ---------------- 地球儀 ----------------

const land_bits = @embedFile("ops_land.bin");
const LW = 240;
const LH = 120;
/// 陸地の点(緯度の sin・cos と経度)。高緯度は横に間引く(点が詰まらないように)
var land: [9000][3]f32 = undefined;
var n_land: usize = 0;

fn buildLand() void {
    for (0..LH) |r| {
        const lat = std.math.degreesToRadians(90 - (@as(f32, @floatFromInt(r)) + 0.5) * 180.0 / LH);
        const step: usize = @intFromFloat(@max(1, @round(1 / @max(@cos(lat), 0.15))));
        var col: usize = r % step;
        while (col < LW) : (col += step) {
            const k = r * LW + col;
            if ((land_bits[k / 8] >> @intCast(k % 8)) & 1 == 0) continue;
            if (n_land == land.len) return;
            land[n_land] = .{ @sin(lat), @cos(lat), std.math.degreesToRadians(-180 + (@as(f32, @floatFromInt(col)) + 0.5) * 360.0 / LW) };
            n_land += 1;
        }
    }
}

const Globe = struct {
    cx: f32,
    cy: f32,
    r: f32,
    lon0: f32,
    /// 北を手前に傾ける角度(日本のあたりが真ん中に見えるように)
    tilt: f32 = 0.42,

    /// 単位球の点 → 画面(z>0 が手前)
    fn proj(g: Globe, sl: f32, cl: f32, lon: f32) [3]f32 {
        const l = lon - g.lon0;
        const x = cl * @sin(l);
        const y = sl;
        const z = cl * @cos(l);
        const y2 = y * @cos(g.tilt) - z * @sin(g.tilt);
        const z2 = y * @sin(g.tilt) + z * @cos(g.tilt);
        return .{ g.cx + g.r * x, g.cy - g.r * y2, z2 };
    }

    fn projDeg(g: Globe, lat: f32, lon: f32) [3]f32 {
        const la = std.math.degreesToRadians(lat);
        return g.proj(@sin(la), @cos(la), std.math.degreesToRadians(lon));
    }

    /// 大円上の点(高さ h: 1 で地表)
    fn arcPoint(g: Globe, a: [3]f32, b: [3]f32, s: f32, h: f32) [3]f32 {
        const d = std.math.clamp(a[0] * b[0] + a[1] * b[1] + a[2] * b[2], -1, 1);
        const w = std.math.acos(d);
        var p: [3]f32 = undefined;
        if (w < 1e-4) p = a else {
            const ka = @sin((1 - s) * w) / @sin(w);
            const kb = @sin(s * w) / @sin(w);
            for (0..3) |k| p[k] = a[k] * ka + b[k] * kb;
        }
        const lat = std.math.asin(std.math.clamp(p[1], -1, 1));
        const lon = std.math.atan2(p[0], p[2]);
        const q = g.proj(@sin(lat), @cos(lat), lon);
        return .{ g.cx + (q[0] - g.cx) * h, g.cy + (q[1] - g.cy) * h, q[2] };
    }
};

fn unit(lat: f32, lon: f32) [3]f32 {
    const la = std.math.degreesToRadians(lat);
    const lo = std.math.degreesToRadians(lon);
    return .{ @cos(la) * @sin(lo), @sin(la), @cos(la) * @cos(lo) };
}

const TOKYO = [2]f32{ 35.68, 139.76 };

fn drawGlobe(cv: *gfx.Canvas, g: Globe, u: f32, t: f32) void {
    if (n_land == 0) buildLand();
    // 球と光の縁
    cv.shadow(g.cx - g.r, g.cy - g.r, g.r * 2, g.r * 2, g.r, 40 * u, ORANGE.alpha(0.28));
    cv.rect(g.cx - g.r, g.cy - g.r, g.r * 2, g.r * 2, g.r, Color.hex(0x120804).alpha(0.92));
    cv.arc(g.cx, g.cy, g.r + 6 * u, 1.6 * u, 1, ORANGE.alpha(0.55), ORANGE.alpha(0));
    // 回る目盛り
    for (0..72) |k| {
        const a = @as(f32, @floatFromInt(k)) / 72 * std.math.tau + t * 0.05;
        const l: f32 = if (k % 6 == 0) 14 * u else 6 * u;
        const r0 = g.r + 14 * u;
        cv.line(g.cx + @cos(a) * r0, g.cy + @sin(a) * r0, g.cx + @cos(a) * (r0 + l), g.cy + @sin(a) * (r0 + l), 1.2 * u, ORANGE.alpha(if (k % 6 == 0) 0.7 else 0.3));
    }
    // 緯線・経線(手前だけ)
    const segs = 48;
    var lat: f32 = -60;
    while (lat <= 60) : (lat += 30) {
        var prev = g.projDeg(lat, 0);
        for (1..segs + 1) |k| {
            const p = g.projDeg(lat, @as(f32, @floatFromInt(k)) * 360.0 / segs);
            if (p[2] > 0 and prev[2] > 0) cv.line(prev[0], prev[1], p[0], p[1], 1 * u, ORANGE.alpha(0.16 * (0.4 + p[2])));
            prev = p;
        }
    }
    var lon: f32 = 0;
    while (lon < 360) : (lon += 30) {
        var prev = g.projDeg(-90, lon);
        for (1..segs + 1) |k| {
            const p = g.projDeg(-90 + @as(f32, @floatFromInt(k)) * 180.0 / segs, lon);
            if (p[2] > 0 and prev[2] > 0) cv.line(prev[0], prev[1], p[0], p[1], 1 * u, ORANGE.alpha(0.16 * (0.4 + p[2])));
            prev = p;
        }
    }
    // 陸地
    for (land[0..n_land]) |pt| {
        const p = g.proj(pt[0], pt[1], pt[2]);
        if (p[2] <= 0.02) continue;
        const d = (1.3 + 1.3 * p[2]) * u;
        cv.rect(p[0] - d / 2, p[1] - d / 2, d, d, d / 2, AMBER.alpha(0.18 + 0.62 * p[2]));
    }
    // 東京(ここに向かって線が来る)
    const tk = g.projDeg(TOKYO[0], TOKYO[1]);
    if (tk[2] > 0) {
        cv.rect(tk[0] - 4 * u, tk[1] - 4 * u, 8 * u, 8 * u, 4 * u, GREEN);
        cv.arc(tk[0], tk[1], (8 + 6 * @mod(t, 1.5)) * u, 1.2 * u, 1, GREEN.alpha(0.8 - 0.5 * @mod(t, 1.5)), GREEN.alpha(0));
    }
    // ニュースの場所: 光の輪と、東京への弧(新しい 40 件)
    const now: i64 = std.time.timestamp();
    const ub = unit(TOKYO[0], TOKYO[1]);
    var shown: usize = 0;
    var order: [MAX]usize = undefined;
    const n = sortedBy(&order, null);
    for (order[0..n]) |i| {
        const it = &items[i];
        if (!it.geo or now - it.t > 36 * 3600) continue;
        if (shown >= 40) break;
        shown += 1;
        const col = sevColor(it.sev);
        const p = g.projDeg(it.lat, it.lon);
        const ph = @mod(t * 0.6 + @as(f32, @floatFromInt(i)) * 0.37, 1);
        if (p[2] > 0) {
            cv.rect(p[0] - 3 * u, p[1] - 3 * u, 6 * u, 6 * u, 3 * u, col);
            const big: f32 = if (it.sev >= 3) 2.2 else 1;
            cv.arc(p[0], p[1], (5 + 22 * ph * big) * u, 1.4 * u, 1, col.alpha(0.9 * (1 - ph)), col.alpha(0));
        }
        if (@abs(it.lat - TOKYO[0]) + @abs(it.lon - TOKYO[1]) < 3) continue;
        const ua = unit(it.lat, it.lon);
        const w = std.math.acos(std.math.clamp(ua[0] * ub[0] + ua[1] * ub[1] + ua[2] * ub[2], -1, 1));
        var prev = g.arcPoint(ua, ub, 0, 1);
        const segn = 28;
        for (1..segn + 1) |k| {
            const s = @as(f32, @floatFromInt(k)) / segn;
            const q = g.arcPoint(ua, ub, s, 1 + 0.22 * w / std.math.pi * @sin(std.math.pi * s));
            if (q[2] > -0.05 and prev[2] > -0.05) {
                // 流れる光: 頭のあたりを明るく
                const near = 1 - @min(@abs(s - ph) * 4, 1);
                cv.line(prev[0], prev[1], q[0], q[1], (1 + 1.5 * near) * u, col.alpha(0.25 + 0.7 * near));
            }
            prev = q;
        }
    }
}

// ---------------- 描く ----------------

/// 項目を新しい順に並べる(cats が null なら全部)。返り値は数
fn sortedBy(out: []usize, cats: ?[]const Cat) usize {
    var n: usize = 0;
    for (&items, 0..) |*it, i| {
        if (!it.used) continue;
        if (cats) |cs| if (std.mem.indexOfScalar(Cat, cs, it.cat) == null) continue;
        out[n] = i;
        n += 1;
    }
    std.mem.sort(usize, out[0..n], {}, struct {
        fn f(_: void, a: usize, b: usize) bool {
            return items[a].t > items[b].t;
        }
    }.f);
    return n;
}

/// 角を切った枠と見出し(作戦室の画面の板)
fn panel(cv: *gfx.Canvas, x: f32, y: f32, w: f32, h: f32, u: f32, title: []const u8, sub: []const u8, col: Color) void {
    const k = 14 * u;
    cv.rect(x, y, w, h, 0, Color.hex(0x0a0503).alpha(0.82));
    const pts = [_][2]f32{ .{ x + k, y }, .{ x + w, y }, .{ x + w, y + h - k }, .{ x + w - k, y + h }, .{ x, y + h }, .{ x, y + k }, .{ x + k, y } };
    for (0..pts.len - 1) |i| cv.line(pts[i][0], pts[i][1], pts[i + 1][0], pts[i + 1][1], 1.5 * u, col.alpha(0.75));
    // 見出しの札
    cv.rect(x + k, y - 1 * u, @min(w * 0.55, 260 * u), 26 * u, 0, col.alpha(0.9));
    _ = cv.text(x + k + 8 * u, y + 18 * u, 16 * u, Color.hex(0x140800), title, .{ .bold = true });
    _ = cv.text(x + w - 10 * u, y + 18 * u, 11 * u, col.alpha(0.8), sub, .{ .alignment = .right });
}

fn ago(t: i64, buf: []u8) []const u8 {
    const d = @max(std.time.timestamp() - t, 0);
    return (if (d < 3600) std.fmt.bufPrint(buf, "{d}分前", .{@divTrunc(d, 60)}) else if (d < 86400) std.fmt.bufPrint(buf, "{d}時間前", .{@divTrunc(d, 3600)}) else std.fmt.bufPrint(buf, "{d}日前", .{@divTrunc(d, 86400)})) catch "";
}

/// 項目の画像のテクスチャ(1 コマに 1 枚だけ読む: JPEG の展開で止まらないように)
var loads_this_frame: usize = 0;
fn texOf(it: *Item) c.GLuint {
    if (it.tex != 0 or it.tex_failed or it.img.n == 0) return it.tex;
    if (loads_this_frame > 0) return 0;
    loads_this_frame += 1;
    var pb: [310]u8 = undefined;
    const p = std.fmt.bufPrintZ(&pb, "{s}", .{it.img.get()}) catch return 0;
    const px = icons.decode(p, 256, 144, true) orelse {
        it.tex_failed = true;
        return 0;
    };
    defer std.c.free(px);
    it.tex = gfx.uploadImage(px, 256, 144);
    return it.tex;
}

fn addHit(x: f32, y: f32, w: f32, h: f32, i: usize) void {
    if (n_hits == hits.len) return;
    hits[n_hits] = .{ .x = x, .y = y, .w = w, .h = h, .item = i };
    n_hits += 1;
}

/// 一行の項目(左: CVE の点数か画像、右: 見出し)
fn row(cv: *gfx.Canvas, i: usize, x: f32, y: f32, w: f32, h: f32, u: f32, t: f32, with_img: bool) void {
    const it = &items[i];
    const col = sevColor(it.sev);
    const fresh = t - it.born < 8;
    const blink: f32 = if (it.sev >= 3) 0.55 + 0.45 * @sin(t * 6) else 1;
    cv.rect(x, y, w, h - 4 * u, 0, col.alpha(if (fresh) 0.16 else 0.05));
    cv.rect(x, y, 3 * u, h - 4 * u, 0, col.alpha(blink));
    var tx = x + 10 * u;
    var tb: [32]u8 = undefined;
    if (it.cat == .cve) {
        const bw = 52 * u;
        cv.rect(tx, y + 6 * u, bw, h - 16 * u, 0, col.alpha(0.85 * blink));
        const lab = if (std.mem.startsWith(u8, it.id.get(), "kev:")) "KEV" else if (it.score > 0) (std.fmt.bufPrint(&tb, "{d:.1}", .{it.score}) catch "") else "?";
        _ = cv.text(tx + bw / 2, y + h / 2 + 4 * u, 17 * u, Color.hex(0x140800), lab, .{ .bold = true, .alignment = .center });
        tx += bw + 10 * u;
        const id = if (std.mem.startsWith(u8, it.id.get(), "kev:")) it.id.get()[4..] else it.id.get();
        _ = cv.text(tx, y + 18 * u, 13 * u, col, id, .{ .bold = true });
        var ab: [24]u8 = undefined;
        _ = cv.text(x + w - 8 * u, y + 18 * u, 11 * u, DIM, ago(it.t, &ab), .{ .alignment = .right });
        _ = cv.text(tx, y + 37 * u, 12 * u, INK.alpha(0.85), it.title.get(), .{ .max_w = x + w - tx - 8 * u });
    } else {
        if (with_img) {
            const iw = (h - 12 * u) * 16 / 9;
            const tex = texOf(it);
            cv.rect(tx, y + 4 * u, iw, h - 12 * u, 0, col.alpha(0.12));
            if (tex != 0) cv.image(tex, tx, y + 4 * u, iw, h - 12 * u, 0) else _ = cv.text(tx + iw / 2, y + h / 2 + 4 * u, 11 * u, col.alpha(0.6), cat_label[@intFromEnum(it.cat)], .{ .alignment = .center });
            if (it.clip.n > 0) _ = cv.text(tx + iw - 6 * u, y + h - 14 * u, 12 * u, INK, "▶", .{ .alignment = .right });
            tx += iw + 10 * u;
        }
        var ab: [24]u8 = undefined;
        var hb: [80]u8 = undefined;
        const head = std.fmt.bufPrint(&hb, "{s} · {s}", .{ cat_label[@intFromEnum(it.cat)], it.src.get() }) catch "";
        _ = cv.text(tx, y + 16 * u, 11 * u, col.alpha(0.95), head, .{ .bold = true, .max_w = x + w - tx - 60 * u });
        _ = cv.text(x + w - 8 * u, y + 16 * u, 11 * u, DIM, ago(it.t, &ab), .{ .alignment = .right });
        cv.textWrap(tx, y + 35 * u, 13.5 * u, INK, it.title.get(), x + w - tx - 8 * u, if (h > 70 * u) 2 else 1, 18 * u);
    }
    addHit(x, y, w, h, i);
}

/// 分野の今の警戒度(3 時間以内の一番高いもの)。NVD の CVSS 9 以上は毎日いくつも出るので「警戒」まで。
/// 緊急は KEV(攻撃に使われている)とニュースの速報だけ
fn level(cats: []const Cat) u8 {
    var lv: u8 = 0;
    const now = std.time.timestamp();
    for (&items) |*it| if (it.used and now - it.t < 3 * 3600 and std.mem.indexOfScalar(Cat, cats, it.cat) != null) {
        lv = @max(lv, if (it.cat == .cve and !std.mem.startsWith(u8, it.id.get(), "kev:")) @min(it.sev, 2) else it.sev);
    };
    return lv;
}

/// 判定の六角形(3 つ並べる)
fn hexNode(cv: *gfx.Canvas, cx: f32, cy: f32, r: f32, u: f32, name: []const u8, lv: u8, t: f32) void {
    const col = sevColor(lv);
    const blink: f32 = if (lv >= 3) 0.7 + 0.3 * @sin(t * 7) else 1;
    var pts: [7][2]f32 = undefined;
    for (0..7) |k| {
        const a = @as(f32, @floatFromInt(k % 6)) * std.math.tau / 6;
        pts[k] = .{ cx + @cos(a) * r * 1.15, cy + @sin(a) * r };
    }
    // 中を塗る(横の帯を重ねる)
    var yy = cy - r;
    while (yy < cy + r) : (yy += 2 * u) {
        const f = 1 - @abs(yy - cy) / r;
        const hw = r * 1.15 * (0.5 + 0.5 * f);
        cv.rect(cx - hw, yy, hw * 2, 2 * u, 0, col.alpha(0.16 * blink));
    }
    for (0..6) |k| cv.line(pts[k][0], pts[k][1], pts[k + 1][0], pts[k + 1][1], 2 * u, col.alpha(0.9 * blink));
    _ = cv.text(cx, cy - 6 * u, 13 * u, col, name, .{ .bold = true, .alignment = .center });
    _ = cv.text(cx, cy + 20 * u, 22 * u, col.alpha(blink), sev_label[lv], .{ .bold = true, .alignment = .center, .glow = 6 * u, .glow_color = col.alpha(0.6) });
}

fn spark(cv: *gfx.Canvas, q: *const Quote, x: f32, y: f32, w: f32, h: f32, u: f32, col: Color) void {
    if (q.n < 2) return;
    var lo: f32 = q.spark[0];
    var hi: f32 = q.spark[0];
    for (q.spark[0..q.n]) |v| {
        lo = @min(lo, v);
        hi = @max(hi, v);
    }
    const span = @max(hi - lo, 1e-6);
    for (1..q.n) |k| {
        const x0 = x + w * @as(f32, @floatFromInt(k - 1)) / @as(f32, @floatFromInt(q.n - 1));
        const x1 = x + w * @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(q.n - 1));
        cv.line(x0, y + h - (q.spark[k - 1] - lo) / span * h, x1, y + h - (q.spark[k] - lo) / span * h, 1.4 * u, col);
    }
}

pub fn draw(app: *App, out: *Output, cv: *gfx.Canvas, W: f32, H: f32) void {
    _ = out;
    const t = app.timeSec();
    const dt = std.math.clamp(t - last_t, 0, 0.25);
    last_t = t;
    loads_this_frame = 0;
    n_hits = 0;
    const u = @min(H / 1000, W / 1700);
    const pad = 22 * u;
    // 左の縦バー(論理 56px)と上の縁・真ん中の島を避ける
    const lx: f32 = 64 + pad;

    // 地を暗く(壁紙はうっすら見える)と走査線
    cv.rect(0, 0, W, H, 0, Color.hex(0x050201).alpha(0.86));
    var sy: f32 = @mod(t * 40 * u, 6 * u);
    while (sy < H) : (sy += 6 * u) cv.rect(0, sy, W, 1 * u, 0, ORANGE.alpha(0.025));

    // 速報: 今のものが 12 秒たったら次へ
    if (n_alerts > 0 and t - alert_t0 > 12) {
        std.mem.copyForwards(usize, alerts[0 .. n_alerts - 1], alerts[1..n_alerts]);
        n_alerts -= 1;
        alert_t0 = t;
    }
    const alert: ?usize = if (n_alerts > 0) alerts[0] else null;

    // ---- 見出しの帯 ----
    const hy = pad + 8;
    _ = cv.text(lx, hy + 34 * u, 34 * u, ORANGE, "作戦空間", .{ .bold = true, .glow = 8 * u, .glow_color = ORANGE.alpha(0.5) });
    _ = cv.text(lx + 160 * u, hy + 20 * u, 12 * u, AMBER.alpha(0.8), "OPERATION SPACE", .{ .bold = true });
    _ = cv.text(lx + 160 * u, hy + 36 * u, 11 * u, DIM, "INTEL MONITOR // CYBER · WORLD · MARKET", .{});
    cv.line(lx, hy + 50 * u, W - pad, hy + 50 * u, 1.2 * u, ORANGE.alpha(0.5));
    {
        const lv = @max(level(&.{ .cve, .cyber }), @max(level(&.{ .world, .jp }), level(&.{ .market, .it })));
        const col = sevColor(lv);
        const blink: f32 = if (lv >= 3) 0.6 + 0.4 * @sin(t * 6) else 1;
        const bw = 300 * u;
        cv.rect(W * 0.36 - bw / 2, hy + 4 * u, bw, 38 * u, 0, col.alpha(0.18 * blink));
        cv.rect(W * 0.36 - bw / 2, hy + 4 * u, 6 * u, 38 * u, 0, col.alpha(blink));
        var lb: [64]u8 = undefined;
        _ = cv.text(W * 0.36, hy + 31 * u, 20 * u, col.alpha(blink), std.fmt.bufPrint(&lb, "総合警戒度 {d} · {s}", .{ lv, sev_label[lv] }) catch "", .{ .bold = true, .alignment = .center });
    }
    {
        const now = std.time.timestamp();
        const es = std.time.epoch.EpochSeconds{ .secs = @intCast(now + 9 * 3600) };
        const ds = es.getDaySeconds();
        const ues = std.time.epoch.EpochSeconds{ .secs = @intCast(now) };
        var cb: [48]u8 = undefined;
        _ = cv.text(W - pad, hy + 32 * u, 28 * u, AMBER, std.fmt.bufPrint(&cb, "{d:0>2}:{d:0>2}:{d:0>2}", .{ ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute() }) catch "", .{ .bold = true, .alignment = .right });
        var ub: [48]u8 = undefined;
        _ = cv.text(W - pad - 150 * u, hy + 32 * u, 11 * u, DIM, std.fmt.bufPrint(&ub, "JST / UTC {d:0>2}:{d:0>2}", .{ ues.getDaySeconds().getHoursIntoDay(), ues.getDaySeconds().getMinutesIntoHour() }) catch "", .{ .alignment = .right });
    }

    const top = hy + 70 * u;
    const bottom = H - pad;
    const side_w = @max((W - lx) * 0.25, 300 * u);
    var order: [MAX]usize = undefined;

    if (fd < 0 and !hasAny()) _ = cv.text(W / 2, top + 30 * u, 14 * u, DIM, "ame-intel を起動できません(ame-shell と一緒に入れてください)", .{ .alignment = .center });

    // ---- 左: 脆弱性・サイバー ----
    {
        const x = lx;
        const h1 = (bottom - top) * 0.58;
        panel(cv, x, top, side_w, h1, u, "脆弱性 VULNERABILITY", "NVD · CISA KEV", ORANGE);
        const n = sortedBy(&order, &.{.cve});
        var y = top + 36 * u;
        for (order[0..n]) |i| {
            if (y + 50 * u > top + h1 - 8 * u) break;
            row(cv, i, x + 10 * u, y, side_w - 20 * u, 50 * u, u, t, false);
            y += 50 * u;
        }
        if (n == 0) _ = cv.text(x + side_w / 2, top + h1 / 2, 13 * u, DIM, "受信待ち…", .{ .alignment = .center });
        const y2 = top + h1 + 22 * u;
        const h2 = bottom - y2;
        panel(cv, x, y2, side_w, h2, u, "サイバー CYBER", "THE HACKER NEWS · JPCERT/CC", ORANGE);
        const n2 = sortedBy(&order, &.{.cyber});
        y = y2 + 36 * u;
        for (order[0..n2]) |i| {
            if (y + 62 * u > y2 + h2 - 8 * u) break;
            row(cv, i, x + 10 * u, y, side_w - 20 * u, 62 * u, u, t, true);
            y += 62 * u;
        }
    }

    // ---- 右: 動画・ニュース ----
    {
        const x = W - pad - side_w;
        const vw = side_w - 20 * u;
        const vh = vw * 9 / 16;
        panel(cv, x, top, side_w, vh + 96 * u, u, "映像 LIVE FEED", "YOUTUBE NEWS", RED);
        const vx = x + 10 * u;
        const vy = top + 34 * u;
        cv.rect(vx, vy, vw, vh, 0, Color.hex(0x000000));
        if (clip_idx < MAX and items[clip_idx].used) {
            const it = &items[clip_idx];
            if (player) |p| if (p.tex != 0) cv.image(p.tex, vx, vy, vw, vh, 0);
            if (player == null or player.?.tex == 0) {
                const tex = texOf(it);
                if (tex != 0) cv.image(tex, vx, vy, vw, vh, 0);
            }
            // 再生中の印と残り
            cv.rect(vx + 8 * u, vy + 8 * u, 64 * u, 20 * u, 0, RED.alpha(0.6 + 0.4 * @sin(t * 4)));
            _ = cv.text(vx + 40 * u, vy + 23 * u, 12 * u, INK, "● REC", .{ .bold = true, .alignment = .center });
            cv.rect(vx, vy + vh - 3 * u, vw * std.math.clamp((t - clip_t0) / 45, 0, 1), 3 * u, 0, RED);
            var hb: [80]u8 = undefined;
            var ab: [24]u8 = undefined;
            _ = cv.text(vx, vy + vh + 18 * u, 11 * u, sevColor(it.sev), std.fmt.bufPrint(&hb, "{s} · {s} · {s}", .{ cat_label[@intFromEnum(it.cat)], it.src.get(), ago(it.t, &ab) }) catch "", .{ .bold = true });
            cv.textWrap(vx, vy + vh + 38 * u, 14 * u, INK, it.title.get(), vw, 2, 18 * u);
            addHit(vx, vy, vw, vh + 72 * u, clip_idx);
        } else _ = cv.text(vx + vw / 2, vy + vh / 2, 13 * u, DIM, "動画の受信待ち…", .{ .alignment = .center });

        const y2 = top + vh + 96 * u + 22 * u;
        const h2 = bottom - y2;
        panel(cv, x, y2, side_w, h2, u, "報道 NEWS", "国際 · 国内 · IT · 市場", ORANGE);
        const n = sortedBy(&order, &.{ .world, .jp, .it, .market });
        var y = y2 + 36 * u;
        for (order[0..n]) |i| {
            if (i == clip_idx) continue;
            if (y + 74 * u > y2 + h2 - 8 * u) break;
            row(cv, i, x + 10 * u, y, side_w - 20 * u, 74 * u, u, t, true);
            y += 74 * u;
        }
    }

    // ---- 真ん中: 地球儀・判定・相場 ----
    const cx0 = lx + side_w + 24 * u;
    const cx1 = W - pad - side_w - 24 * u;
    const cw = cx1 - cx0;
    const tick_h = 150 * u;
    const hex_r = 46 * u;
    const globe_bottom = bottom - tick_h - hex_r * 2 - 40 * u;
    const gr = @min(cw * 0.42, (globe_bottom - top) * 0.46);
    const gcx = (cx0 + cx1) / 2;
    const gcy = top + (globe_bottom - top) / 2 + 10 * u;
    // 速報があればその場所へ回す。無ければゆっくり回る
    const focus: ?usize = if (alert) |ai| (if (items[ai].geo) ai else null) else null;
    if (focus) |ai| {
        const d = @mod(items[ai].lon - lon0 + 540, 360) - 180;
        lon0 += d * @min(dt * 2.5, 1);
    } else lon0 += dt * 4;
    lon0 = @mod(lon0, 360);
    drawGlobe(cv, .{ .cx = gcx, .cy = gcy, .r = gr, .lon0 = std.math.degreesToRadians(lon0) }, u, t);
    _ = cv.text(gcx - gr - 20 * u, gcy - gr + 10 * u, 11 * u, DIM, "GLOBAL SITUATION", .{ .bold = true, .alignment = .right });
    var lb: [64]u8 = undefined;
    _ = cv.text(gcx + gr + 20 * u, gcy + gr - 6 * u, 11 * u, DIM, std.fmt.bufPrint(&lb, "LON {d:.0}°  TRACK {d}", .{ @mod(lon0 + 180, 360) - 180, count() }) catch "", .{});

    // 3 つの判定
    {
        const hy2 = globe_bottom + 20 * u + hex_r;
        const gap = @min(cw / 3, 260 * u);
        hexNode(cv, gcx - gap, hy2, hex_r, u, "壱 CYBER", level(&.{ .cve, .cyber }), t);
        hexNode(cv, gcx, hy2, hex_r, u, "弐 WORLD", level(&.{ .world, .jp }), t);
        hexNode(cv, gcx + gap, hy2, hex_r, u, "参 MARKET", level(&.{ .market, .it }), t);
        // 3 つをつなぐ線
        cv.line(gcx - gap + hex_r * 1.15, hy2, gcx - hex_r * 1.15, hy2, 1.2 * u, ORANGE.alpha(0.4));
        cv.line(gcx + hex_r * 1.15, hy2, gcx + gap - hex_r * 1.15, hy2, 1.2 * u, ORANGE.alpha(0.4));
    }

    // 相場(3 x 2)
    {
        const ty = bottom - tick_h;
        panel(cv, cx0, ty, cw, tick_h, u, "市場 MARKET", "YAHOO FINANCE", AMBER);
        const cols: usize = 3;
        const tw = (cw - 20 * u) / @as(f32, @floatFromInt(cols));
        const th = (tick_h - 40 * u) / 2;
        for (quotes[0..n_quotes], 0..) |*q, k| {
            const qx = cx0 + 10 * u + tw * @as(f32, @floatFromInt(k % cols));
            const qy = ty + 32 * u + th * @as(f32, @floatFromInt(k / cols));
            const col = if (q.chg >= 0) GREEN else RED;
            _ = cv.text(qx + 6 * u, qy + 16 * u, 12 * u, DIM, q.name.get(), .{ .bold = true });
            var pb: [32]u8 = undefined;
            _ = cv.text(qx + 6 * u, qy + 38 * u, 18 * u, INK, std.fmt.bufPrint(&pb, "{d:.2}", .{q.price}) catch "", .{ .bold = true });
            var cb: [24]u8 = undefined;
            _ = cv.text(qx + tw - 10 * u, qy + 16 * u, 13 * u, col, std.fmt.bufPrint(&cb, "{s}{d:.2}%", .{ if (q.chg >= 0) "▲" else "▼", @abs(q.chg) }) catch "", .{ .bold = true, .alignment = .right });
            spark(cv, q, qx + tw * 0.55, qy + 22 * u, tw * 0.42, th - 30 * u, u, col.alpha(0.85));
        }
        if (n_quotes == 0) _ = cv.text(cx0 + cw / 2, ty + tick_h / 2 + 10 * u, 13 * u, DIM, "受信待ち…", .{ .alignment = .center });
    }

    // ---- 速報の帯 ----
    if (alert) |ai| {
        const it = &items[ai];
        const k = std.math.clamp((t - alert_t0) * 3, 0, 1) * std.math.clamp((12 - (t - alert_t0)) * 2, 0, 1);
        const bh = 132 * u;
        const by = top + 20 * u;
        const bx = cx0;
        cv.save();
        cv.opacity(k);
        cv.rect(bx, by, cw, bh, 0, Color.hex(0x200000).alpha(0.94));
        // 斜めの縞(帯の上下)
        var sx: f32 = bx - 40 * u + @mod(t * 60 * u, 40 * u);
        while (sx < bx + cw) : (sx += 40 * u) {
            cv.line(@max(sx, bx), by + 12 * u, @min(sx + 12 * u, bx + cw), by, 8 * u, RED.alpha(0.8));
            cv.line(@max(sx, bx), by + bh, @min(sx + 12 * u, bx + cw), by + bh - 12 * u, 8 * u, RED.alpha(0.8));
        }
        const blink = 0.55 + 0.45 * @sin(t * 9);
        var tx = bx + 20 * u;
        const tex = texOf(it);
        if (tex != 0) {
            cv.image(tex, tx, by + 20 * u, (bh - 40 * u) * 16 / 9, bh - 40 * u, 0);
            tx += (bh - 40 * u) * 16 / 9 + 16 * u;
        }
        _ = cv.text(tx, by + 52 * u, 34 * u, RED.alpha(blink), "緊急速報", .{ .bold = true, .glow = 10 * u, .glow_color = RED.alpha(0.7) });
        var hb: [96]u8 = undefined;
        const cid = if (it.cat != .cve) "" else if (std.mem.startsWith(u8, it.id.get(), "kev:")) it.id.get()[4..] else it.id.get();
        _ = cv.text(tx + 170 * u, by + 50 * u, 13 * u, AMBER, std.fmt.bufPrint(&hb, "{s} · {s}  {s}", .{ cat_label[@intFromEnum(it.cat)], it.src.get(), cid }) catch "", .{ .bold = true });
        cv.textWrap(tx, by + 82 * u, 17 * u, INK, it.title.get(), bx + cw - tx - 20 * u, 2, 22 * u);
        cv.restore();
        // 画面の縁を赤く
        cv.rect(0, 0, W, 4 * u, 0, RED.alpha(blink * k));
        cv.rect(0, H - 4 * u, W, 4 * u, 0, RED.alpha(blink * k));
        addHit(bx, by, cw, bh, ai);
    }
}

fn hasAny() bool {
    for (&items) |*it| if (it.used) return true;
    return n_quotes > 0;
}

fn count() usize {
    var n: usize = 0;
    for (&items) |*it| if (it.used) {
        n += 1;
    };
    return n;
}

/// 壁紙の上のクリック: 押した項目の記事・動画をブラウザで開く(速報の帯なら、その速報を閉じる)
pub fn pointer(app: *App, ev: surface.PointerEvent) void {
    if (ev.kind != .press) return;
    var k = n_hits;
    while (k > 0) {
        k -= 1;
        const h = hits[k];
        if (ev.x < h.x or ev.y < h.y or ev.x > h.x + h.w or ev.y > h.y + h.h) continue;
        const it = &items[h.item];
        if (n_alerts > 0 and alerts[0] == h.item) alert_t0 = app.timeSec() - 11.5;
        var ub: [410]u8 = undefined;
        const url = std.fmt.bufPrintZ(&ub, "{s}", .{it.url.get()}) catch return;
        if (std.mem.startsWith(u8, url, "https://")) sys.spawnDetachedArgs("exec xdg-open \"$1\"", &.{url.ptr});
        return;
    }
}

/// まだ見ていない速報があるか(バーの印)
pub fn alerting() bool {
    return n_alerts > 0;
}
