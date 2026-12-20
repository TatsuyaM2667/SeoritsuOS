// オペレーションスペース: 固定のワークスペース(タグ 22。Super+O・バーの ◈)に、情報の作戦室を描く。
//
// 真ん中に地球儀: ドラッグで回し、ホイールで寄る(離すと惰性で回り、しばらく触らなければ自分で回る)。
//   陸地の細かい粒子・海岸線・国境の上に、ニュースの場所(光の輪と柱)、戦線(DeepStateMap の占領地域・
//   部隊の駒・攻撃の矢印・砲撃。ほかの地域はニュースから推定した交戦地帯)、サイバー攻撃(DShield の攻撃元から
//   観測網へ飛ぶ弧、ボットネットの C2)を重ねる。画像・動画のあるニュースは地球儀から線を伸ばしたカードに出す。
// 左に脆弱性(NVD・KEV・Oracle・Microsoft・Cisco・CISA の勧告)とサイバー(攻撃の統計とニュース)、
// 右に映像(ニュース局のライブ中継・新しい動画)と報道(BBC・CNN を中心に、国際・経済・IT)。
// 一覧はホイールでスクロールでき、ライブ・速報が先頭、日本語の要約と、製品・サービスのロゴの透かしが付く。
// 下に MAGI の 3 つの判定と、株価が横に流れる帯(WASM のウィジェット widgets/ticker.zig)。
// 開くたびに MAGI の起動の演出のあと、各パネルが真ん中から広がる。
// 緊急のものが届くと赤い速報の帯を出し、地球儀をその場所へ回し、ほかのワークスペースにいても通知を出す。
// 情報は ame-intel(src/cmd/ame-intel.zig)が集めて JSON の行で送ってくる。ame-shell の起動と一緒に動かす。
// 描くのは壁紙のサーフェス(wallpaper.zig)で、このワークスペースにいる間だけ(窓はその上に並ぶ)。
// 球の点をまとめて回して写す計算は Odin(anim/geo.odin)。
const std = @import("std");
const c = @import("../c.zig");
const gfx = @import("../gfx/gfx.zig");
const anim = @import("../gfx/anim.zig");
const icons = @import("../gfx/icons.zig");
const loop = @import("../platform/loop.zig");
const sys = @import("../platform/sys.zig");
const video = @import("video.zig");
const trk = @import("opstrack.zig");
const el = @import("opselect.zig");
const city = @import("opscity.zig");
const hz = @import("opshazard.zig");
const surface = @import("../core/surface.zig");
const wasm = @import("../widget/wasm.zig");
const abi = @import("../widget/widget_abi.zig");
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
    cat: Cat = .cve, // 0 にしておく(表がゼロで .bss に入る。使うときは必ず入れる)
    src: Str(32) = .{},
    sev: u8 = 0,
    title: Str(400) = .{},
    sum: Str(600) = .{},
    url: Str(400) = .{},
    img: Str(300) = .{},
    clip: Str(300) = .{},
    logo: Str(300) = .{},
    t: i64 = 0,
    geo: bool = false,
    lat: f32 = 0,
    lon: f32 = 0,
    score: f32 = 0,
    /// 情報源の信用度(0〜100。ame-intel の表)。高いものほど上に長く残る(0 のままにする: 表が .bss に入る)
    cred: u8 = 0,
    /// 見出しがライブ・速報
    live: bool = false,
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

const Quote = struct { sym: Str(16) = .{}, name: Str(40) = .{}, price: f32 = 0, chg: f32 = 0, spark: [48]f32 = undefined, n: usize = 0 };

const MAX = 800;
var items: [MAX]Item = [_]Item{.{}} ** MAX;
var quotes: [32]Quote = [_]Quote{.{}} ** 32;
var n_quotes: usize = 0;

/// ライブ中継(HLS の URL は数時間で切れる。ame-intel が 2 時間ごとに送り直す)
const Live = struct { src: Str(32) = .{}, title: Str(300) = .{}, url: Str(300) = .{}, stream: Str(2048) = .{}, cat: Cat = .world, dead: bool = false };
var lives: [10]Live = [_]Live{.{}} ** 10;
var n_lives: usize = 0;
var live_sel: usize = 0;
var live_sel_t: f32 = -1000;
var live_rot_t: f32 = 0;

// ame-intel
var fd: c_int = -1;
var pid: c_int = 0;
/// 戦線の行は 100KB ほどになる
var rbuf: [256 * 1024]u8 = undefined;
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
/// 今流しているもの(クリップのパスかライブの URL)
var cur_media: Str(2048) = .{};
var clip_idx: usize = MAX;
var clip_t0: f32 = 0;
/// 速報の動画を流している間(この時刻まで)はライブより先
var clip_force_until: f32 = -1;
var media_failed_t: f32 = -100;

// 地球儀の向き(度)と寄り
var view_lon: f32 = 120;
var view_lat: f32 = 24;
var zoom: f32 = 1;
var zoom_target: f32 = 1;
var vel_lon: f32 = 0;
var vel_lat: f32 = 0;
var dragging = false;
var drag_moved = false;
var drag_x: f32 = 0;
var drag_y: f32 = 0;
var user_t: f32 = -1000;
/// ボタン・カードで選んだ所へ向かう(緯度・経度・寄り)
var focus_to: ?[3]f32 = null;
var last_t: f32 = 0;
var boot_t0: f32 = -100;
var back_tags: u32 = 1;
/// 前のコマの地球儀(ポインタの判定用)
var g_last: struct { cx: f32 = 0, cy: f32 = 0, r: f32 = 0, area: [4]f32 = .{ 0, 0, 0, 0 } } = .{};
var last_u: f32 = 1;
var mouse: [2]f32 = .{ -1, -1 };

// スクロールできる一覧: 脆弱性・サイバー・報道
const List = struct { off: f32 = 0, target: f32 = 0, max: f32 = 0, rect: [4]f32 = .{ 0, 0, 0, 0 } };
var lists: [3]List = [_]List{.{}} ** 3;

// クリックできる所(描くたびに作り直す)
const HitKind = enum { item, live, front, home, mode, elect, city, hazard };
const Hit = struct { x: f32, y: f32, w: f32, h: f32, kind: HitKind, idx: usize };
var hits: [192]Hit = undefined;
var n_hits: usize = 0;

// 株価の帯(WASM)
var ticker: ?*wasm.Widget = null;
var ticker_tried = false;
var ticker_rect: [4]f32 = .{ 0, 0, 0, 0 };

const ORANGE = Color.hex(0xff7a1a);
const AMBER = Color.hex(0xffb340);
const RED = Color.hex(0xff2a36);
const GREEN = Color.hex(0x3dffa0);
const CYAN = Color.hex(0x48d8ff);
const MAGENTA = Color.hex(0xff4fd8);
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

const Line = struct {
    k: []const u8 = "",
    id: []const u8 = "",
    cat: []const u8 = "",
    src: []const u8 = "",
    sev: u8 = 0,
    title: []const u8 = "",
    sum: []const u8 = "",
    url: []const u8 = "",
    img: []const u8 = "",
    clip: []const u8 = "",
    logo: []const u8 = "",
    stream: []const u8 = "",
    t: i64 = 0,
    geo: bool = false,
    lat: f32 = 0,
    lon: f32 = 0,
    score: f32 = 0,
    cred: u8 = 60,
    new: bool = false,
    live: bool = false,
    sym: []const u8 = "",
    name: []const u8 = "",
    price: f32 = 0,
    chg: f32 = 0,
    spark: []const f32 = &.{},
    // 戦線
    rings: []const f32 = &.{},
    ring_len: []const u32 = &.{},
    fill: []const f32 = &.{},
    units: []const f32 = &.{},
    arrows: []const f32 = &.{},
    // サイバー攻撃
    srcs: []const f32 = &.{},
    cc: []const []const u8 = &.{},
    ports: []const u32 = &.{},
    c2: []const f32 = &.{},
    c2m: []const []const u8 = &.{},
};

fn handleLine(app: *App, ln: []const u8) bool {
    const p = std.json.parseFromSlice(Line, std.heap.c_allocator, ln, .{ .ignore_unknown_fields = true }) catch return false;
    defer p.deinit();
    const v = p.value;
    const eq = std.mem.eql;
    if (eq(u8, v.k, "quote")) {
        var q: *Quote = for (quotes[0..n_quotes]) |*x| {
            if (eq(u8, x.sym.get(), v.sym)) break x;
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
    if (eq(u8, v.k, "live")) {
        var l: *Live = for (lives[0..n_lives]) |*x| {
            if (eq(u8, x.src.get(), v.src)) break x;
        } else blk: {
            if (n_lives == lives.len) return false;
            n_lives += 1;
            break :blk &lives[n_lives - 1];
        };
        l.* = .{ .cat = std.meta.stringToEnum(Cat, v.cat) orelse .world };
        l.src.set(v.src);
        l.title.set(v.title);
        l.url.set(v.url);
        if (v.stream.len < l.stream.b.len) l.stream.set(v.stream) else l.dead = true;
        return true;
    }
    if (eq(u8, v.k, "front")) {
        setFront(v);
        return true;
    }
    if (eq(u8, v.k, "attacks")) {
        setAttacks(v);
        return true;
    }
    if (!eq(u8, v.k, "item")) return false;
    const cat = std.meta.stringToEnum(Cat, v.cat) orelse return false;
    const slot = slotFor(v.id);
    const it = &items[slot];
    if (it.tex != 0) c.glDeleteTextures(1, &it.tex);
    // 速報の順番待ちと動画が古い項目を指さないように
    dropAlert(slot);
    if (clip_idx == slot) clip_idx = MAX;
    it.* = .{ .cat = cat, .sev = v.sev, .t = v.t, .geo = v.geo, .lat = v.lat, .lon = v.lon, .score = v.score, .cred = v.cred, .live = v.live, .born = app.timeSec(), .used = true };
    it.id.set(v.id);
    it.src.set(v.src);
    it.title.set(v.title);
    it.sum.set(v.sum);
    it.url.set(v.url);
    it.img.set(v.img);
    it.clip.set(v.clip);
    it.logo.set(v.logo);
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
    // 動画のあるものはすぐ流す(ライブより先に 45 秒)
    if (items[i].clip.n > 0) {
        clip_idx = i;
        clip_t0 = app.timeSec();
        clip_force_until = clip_t0 + 45;
    }
    const now = loop.nowMs();
    if (now -| last_notify_ms < 20_000) return;
    last_notify_ms = now;
    var sb: [96]u8 = undefined;
    const summary = std.fmt.bufPrint(&sb, "緊急速報 · {s} · {s}", .{ cat_label[@intFromEnum(items[i].cat)], items[i].src.get() }) catch "緊急速報";
    const body = if (items[i].sum.n > 0) items[i].sum.get() else items[i].title.get();
    _ = app.notifs.postUrgency(APP_NAME, summary, body, 0, 1);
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

// ---------------- 戦線・サイバー攻撃のデータ ----------------

const Vec3 = [3]f32;

fn unit(lat: f32, lon: f32) Vec3 {
    const la = std.math.degreesToRadians(lat);
    const lo = std.math.degreesToRadians(lon);
    return .{ @cos(la) * @sin(lo), @sin(la), @cos(la) * @cos(lo) };
}

const FR_PTS = 6000;
var fr_ring: [FR_PTS]Vec3 = undefined;
var fr_ring_len: [256]u32 = undefined;
var fr_nring: usize = 0;
var fr_npts: usize = 0;
var fr_fill: [2000]Vec3 = undefined;
var fr_nfill: usize = 0;
const Unit = struct { v: Vec3, size: f32 };
var fr_units: [400]Unit = undefined;
var fr_nunits: usize = 0;
var fr_arrows: [100][2]Vec3 = undefined;
var fr_narrows: usize = 0;
/// 戦線の真ん中(ボタンで寄る所)
var fr_center: [2]f32 = .{ 48.5, 37.5 };

fn setFront(v: Line) void {
    fr_nring = 0;
    fr_npts = 0;
    var k: usize = 0;
    for (v.ring_len) |n| {
        if (fr_nring == fr_ring_len.len or fr_npts + n > FR_PTS or (k + n) * 2 > v.rings.len) break;
        for (0..n) |j| fr_ring[fr_npts + j] = unit(v.rings[(k + j) * 2], v.rings[(k + j) * 2 + 1]);
        fr_ring_len[fr_nring] = n;
        fr_nring += 1;
        fr_npts += n;
        k += n;
    }
    fr_nfill = @min(v.fill.len / 2, fr_fill.len);
    var sl: f32 = 0;
    var so: f32 = 0;
    for (0..fr_nfill) |i| {
        fr_fill[i] = unit(v.fill[i * 2], v.fill[i * 2 + 1]);
        sl += v.fill[i * 2];
        so += v.fill[i * 2 + 1];
    }
    if (fr_nfill > 0) fr_center = .{ sl / @as(f32, @floatFromInt(fr_nfill)), so / @as(f32, @floatFromInt(fr_nfill)) };
    fr_nunits = @min(v.units.len / 3, fr_units.len);
    for (0..fr_nunits) |i| fr_units[i] = .{ .v = unit(v.units[i * 3], v.units[i * 3 + 1]), .size = v.units[i * 3 + 2] };
    fr_narrows = @min(v.arrows.len / 4, fr_arrows.len);
    for (0..fr_narrows) |i| fr_arrows[i] = .{ unit(v.arrows[i * 4], v.arrows[i * 4 + 1]), unit(v.arrows[i * 4 + 2], v.arrows[i * 4 + 3]) };
}

const Attacker = struct { v: Vec3, n: f32, hub: u8 };
var at_src: [100]Attacker = undefined;
var at_n: usize = 0;
var at_c2: [100]struct { v: Vec3, name: Str(24) } = undefined;
var at_nc2: usize = 0;
var at_ports: [10][2]u32 = undefined;
var at_nports: usize = 0;
var at_cc: [6]struct { cc: [2]u8, n: f32 } = undefined;
var at_ncc: usize = 0;
var at_total: f32 = 0;

/// 攻撃が飛んでいく先(世界のデータセンターの多い都市。DShield は攻撃先を公開しないので、行き先は表示のためのもの)
const hubs = [_][2]f32{
    .{ 38.9, -77.0 }, .{ 37.4, -122.1 },  .{ 41.9, -87.6 },  .{ -23.5, -46.6 }, .{ 50.1, 8.7 },   .{ 51.5, -0.1 },
    .{ 52.4, 4.9 },   .{ 55.75, 37.6 },   .{ 25.2, 55.3 },   .{ 19.1, 72.9 },   .{ 1.35, 103.8 }, .{ 22.3, 114.2 },
    .{ 37.6, 127.0 }, .{ 35.68, 139.76 }, .{ -33.9, 151.2 }, .{ -26.2, 28.0 },
};
const hub_col = [_]Color{ CYAN, MAGENTA, Color.hex(0xffd23a), GREEN };

fn setAttacks(v: Line) void {
    at_n = @min(v.srcs.len / 3, at_src.len);
    at_total = 0;
    at_ncc = 0;
    for (0..at_n) |i| {
        const n = v.srcs[i * 3 + 2];
        // 行き先は攻撃元から遠い所を選ぶ(地球の反対側まで弧が飛ぶように)
        const sv = unit(v.srcs[i * 3], v.srcs[i * 3 + 1]);
        var hub: usize = (i * 7 + 3) % hubs.len;
        for (0..hubs.len) |k| {
            const hb = unit(hubs[hub][0], hubs[hub][1]);
            if (sv[0] * hb[0] + sv[1] * hb[1] + sv[2] * hb[2] < 0.85) break;
            hub = (hub + k + 1) % hubs.len;
        }
        at_src[i] = .{ .v = sv, .n = n, .hub = @intCast(hub) };
        at_total += n;
        // 国ごとの合計(多い順に 6 つ)
        if (i < v.cc.len and v.cc[i].len == 2) {
            const cc = v.cc[i][0..2].*;
            const slot = for (at_cc[0..at_ncc], 0..) |x, k| {
                if (std.mem.eql(u8, &x.cc, &cc)) break k;
            } else blk: {
                if (at_ncc < at_cc.len) {
                    at_ncc += 1;
                    at_cc[at_ncc - 1] = .{ .cc = cc, .n = 0 };
                    break :blk at_ncc - 1;
                }
                break :blk null;
            };
            if (slot) |k| at_cc[k].n += n;
        }
    }
    std.mem.sort(@TypeOf(at_cc[0]), at_cc[0..at_ncc], {}, struct {
        fn f(_: void, a: @TypeOf(at_cc[0]), b: @TypeOf(at_cc[0])) bool {
            return a.n > b.n;
        }
    }.f);
    at_nc2 = @min(v.c2.len / 2, at_c2.len);
    for (0..at_nc2) |i| {
        at_c2[i] = .{ .v = unit(v.c2[i * 2], v.c2[i * 2 + 1]), .name = .{} };
        if (i < v.c2m.len) at_c2[i].name.set(v.c2m[i]);
    }
    at_nports = @min(v.ports.len / 2, at_ports.len);
    for (0..at_nports) |i| at_ports[i] = .{ v.ports[i * 2], v.ports[i * 2 + 1] };
}

fn portName(p: u32) []const u8 {
    return switch (p) {
        22, 2222 => "SSH",
        23, 2323 => "Telnet",
        80, 8000, 8080, 8888 => "HTTP",
        443, 8443 => "HTTPS",
        445 => "SMB",
        3389 => "RDP",
        5555 => "ADB",
        3306 => "MySQL",
        6379 => "Redis",
        5900 => "VNC",
        25 => "SMTP",
        53 => "DNS",
        else => "",
    };
}

// ---------------- ワークスペース ----------------

pub fn visibleOn(out: *const Output) bool {
    return out.focused_tags == TAG;
}

/// Super+O・ame-ctl ops: オペレーションスペースへ移る・前のワークスペースへもどる
pub fn command(app: *App, arg: []const u8) []const u8 {
    var o = app.activeOutput() orelse return "error: no output";
    // 作戦空間を出したまま、フォーカスが別の画面へ移っていても、もう一度押せば作戦空間の画面を前へもどす
    if (!visibleOn(o)) for (app.outputs.items) |x| if (visibleOn(x)) {
        o = x;
        app.focused_output = x;
        break;
    };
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
    trk.setMode(app, .news);
    el.setOn(app, false);
    city.setOn(app, false);
    for (&items) |*it| if (it.tex != 0) {
        c.glDeleteTextures(1, &it.tex);
        it.tex = 0;
    };
    for (&logo_cache) |*l| if (l.tex != 0) {
        c.glDeleteTextures(1, &l.tex);
        l.tex = 0;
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
    cur_media.n = 0;
}

fn onVideo(ctx: *anyopaque, _: c_int, _: u32) void {
    _ = ctx;
    const p = player orelse return;
    if (p.pump()) if (player_out) |o| if (o.wall) |w| w.surf.schedule();
}

/// 流すクリップを選ぶ: 新しいものから順に 45 秒ずつ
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

/// 流せるライブ(選んだもの → 4 分ごとに次の局へ)
fn pickLive(t: f32) ?usize {
    var alive: usize = 0;
    for (lives[0..n_lives]) |*l| {
        if (!l.dead) alive += 1;
    }
    if (alive == 0) return null;
    // 自分で選んでから 10 分は変えない
    if (t - live_sel_t > 600 and t - live_rot_t > 240) {
        if (live_rot_t > 0) live_sel += 1;
        live_rot_t = t;
    }
    var k: usize = 0;
    while (k < n_lives) : (k += 1) {
        const i = (live_sel + k) % n_lives;
        if (!lives[i].dead) {
            live_sel = i;
            return i;
        }
    }
    return null;
}

/// cam: 都市のページのライブカメラ(都市のページの間はそれだけを流す)
const Media = union(enum) { none, clip: usize, live: usize, cam };

fn wantMedia(t: f32) Media {
    if (city.on) return if (city.camStream().len > 0) .cam else .none;
    if (t < clip_force_until and clip_idx < MAX and items[clip_idx].used and items[clip_idx].clip.n > 0) return .{ .clip = clip_idx };
    if (pickLive(t)) |i| return .{ .live = i };
    if (pickClip(t)) |i| return .{ .clip = i };
    return .none;
}

fn mediaPath(m: Media) []const u8 {
    return switch (m) {
        .none => "",
        .clip => |i| items[i].clip.get(),
        .live => |i| lives[i].stream.get(),
        .cam => city.camStream(),
    };
}

/// 都市のページ: いま流しているライブカメラの映像(まだなら null)
pub fn cityVideo() ?*const video.Player {
    const p = player orelse return null;
    if (!city.on or city.camStream().len == 0 or !std.mem.eql(u8, cur_media.get(), city.camStream()[0..@min(city.camStream().len, cur_media.b.len)])) return null;
    return p;
}

/// 壁紙を描く前に呼ぶ(GL はこの出力のサーフェスが current): 動画の新しいコマをテクスチャへ
pub fn renderVideo(app: *App, out: *Output) void {
    if (player_out != null and player_out != out) return;
    const t = app.timeSec();
    const want = wantMedia(t);
    switch (want) {
        .clip => |i| if (clip_idx != i) {
            clip_idx = i;
            clip_t0 = t;
        },
        else => {},
    }
    const path = mediaPath(want);
    if (!std.mem.eql(u8, path, cur_media.get())) {
        stopPlayer(app);
        // 失敗の直後は少し待つ(つなぎ直しを繰り返さない)
        if (path.len > 0 and t - media_failed_t > 2) {
            if (video.Player.create(app.alloc, path, 640, 360)) |p| {
                player = p;
                player_out = out;
                cur_media.set(path);
                app.loop.add(p.pipe_r, c.EPOLLIN, app, onVideo) catch {};
            }
        }
    }
    if (player) |p| {
        if (p.failed) {
            // 再生できないものは飛ばす
            switch (want) {
                .clip => |i| items[i].clip.n = 0,
                .live => |i| lives[i].dead = true,
                .cam => city.camFailed(),
                .none => {},
            }
            media_failed_t = t;
            stopPlayer(app);
            return;
        }
        p.render();
    }
}

/// 動画のテクスチャを箱に収める(縦横比を保ち、余りは黒)
fn fitVideo(cv: *gfx.Canvas, p: *const video.Player, x: f32, y: f32, w: f32, h: f32) void {
    if (p.tex == 0 or p.w <= 0 or p.h <= 0) return;
    const ar = @as(f32, @floatFromInt(p.w)) / @as(f32, @floatFromInt(p.h));
    var dw = w;
    var dh = w / ar;
    if (dh > h) {
        dh = h;
        dw = h * ar;
    }
    cv.image(p.tex, x + (w - dw) / 2, y + (h - dh) / 2, dw, dh, 0);
}

// ---------------- 地球儀 ----------------

const land_bits = @embedFile("ops_land.bin");
const coast_bin = @embedFile("ops_coast.bin");
const border_bin = @embedFile("ops_borders.bin");
const LW = 720;
const LH = 360;
/// 陸地の点(0.5° ごと。Natural Earth 50m から)。高緯度は横に間引く(点が詰まらないように)
var land: [72000]Vec3 = undefined;
var n_land: usize = 0;
var coast: [5200]Vec3 = undefined;
var coast_len: [200]u16 = undefined;
var n_coast: [2]usize = .{ 0, 0 };
/// 国境(Natural Earth 50m を 0.12° に間引いたもの)
var border: [11000]Vec3 = undefined;
var border_len: [480]u16 = undefined;
var n_border: [2]usize = .{ 0, 0 };
var geo_ready = false;

// 画面に写した点(Odin が書く)
var pr_land: [72000 * 3]f32 = undefined;
var pr_coast: [5200 * 3]f32 = undefined;
var pr_border: [11000 * 3]f32 = undefined;
var pr_ring: [FR_PTS * 3]f32 = undefined;
var pr_fill: [2000 * 3]f32 = undefined;

fn buildGeo() void {
    geo_ready = true;
    for (0..LH) |r| {
        const lat = 90 - (@as(f32, @floatFromInt(r)) + 0.5) * 180.0 / LH;
        const cl = @cos(std.math.degreesToRadians(lat));
        const step: usize = @intFromFloat(@max(1, @round(1 / @max(cl, 0.15))));
        var col: usize = r % step;
        while (col < LW) : (col += step) {
            const k = r * LW + col;
            if ((land_bits[k / 8] >> @intCast(k % 8)) & 1 == 0) continue;
            if (n_land == land.len) break;
            land[n_land] = unit(lat, -180 + (@as(f32, @floatFromInt(col)) + 0.5) * 360.0 / LW);
            n_land += 1;
        }
    }
    n_coast = loadLines(coast_bin, &coast, &coast_len);
    n_border = loadLines(border_bin, &border, &border_len);
}

/// 線のデータ(scripts で Natural Earth 110m から作ったもの): 「u16 点の数、(i16 緯度×100, i16 経度×100) × 点の数」の並び
fn loadLines(bin: []const u8, pts: []Vec3, lens: []u16) [2]usize {
    var p: usize = 0;
    var np: usize = 0;
    var nl: usize = 0;
    while (p + 2 <= bin.len and nl < lens.len) {
        const cnt = std.mem.readInt(u16, bin[p..][0..2], .little);
        p += 2;
        if (np + cnt > pts.len or p + @as(usize, cnt) * 4 > bin.len) break;
        for (0..cnt) |k| {
            const la: f32 = @floatFromInt(std.mem.readInt(i16, bin[p + k * 4 ..][0..2], .little));
            const lo: f32 = @floatFromInt(std.mem.readInt(i16, bin[p + k * 4 + 2 ..][0..2], .little));
            pts[np + k] = unit(la / 100, lo / 100);
        }
        p += @as(usize, cnt) * 4;
        np += cnt;
        lens[nl] = cnt;
        nl += 1;
    }
    return .{ np, nl };
}

test "ops: coast and border data parse" {
    const nc = loadLines(coast_bin, &coast, &coast_len);
    try std.testing.expect(nc[0] > 4000 and nc[1] > 100);
    const nb = loadLines(border_bin, &border, &border_len);
    try std.testing.expect(nb[0] > 2000 and nb[1] > 200);
}

const Globe = struct {
    cx: f32,
    cy: f32,
    r: f32,
    /// 回す行列(経度で回してから、緯度の分だけ北を手前に倒す)
    m: [9]f32,

    fn init(cx: f32, cy: f32, r: f32, lon: f32, lat: f32) Globe {
        const l0 = std.math.degreesToRadians(lon);
        const tl = std.math.degreesToRadians(lat);
        const c0 = @cos(l0);
        const s0 = @sin(l0);
        const ct = @cos(tl);
        const st = @sin(tl);
        return .{ .cx = cx, .cy = cy, .r = r, .m = .{ c0, 0, -s0, -st * s0, ct, -st * c0, ct * s0, st, ct * c0 } };
    }

    fn proj(g: *const Globe, v: Vec3) [3]f32 {
        const m = g.m;
        const x = m[0] * v[0] + m[1] * v[1] + m[2] * v[2];
        const y = m[3] * v[0] + m[4] * v[1] + m[5] * v[2];
        const z = m[6] * v[0] + m[7] * v[1] + m[8] * v[2];
        return .{ g.cx + g.r * x, g.cy - g.r * y, z };
    }

    pub fn projDeg(g: *const Globe, lat: f32, lon: f32) [3]f32 {
        return g.proj(unit(lat, lon));
    }

    /// まとめて写す(Odin)
    fn projAll(g: *const Globe, pts: []const Vec3, out: []f32) void {
        if (pts.len == 0) return;
        anim.ame_geo_project(@ptrCast(pts.ptr), @intCast(pts.len), &g.m, g.cx, g.cy, g.r, out.ptr);
    }

    /// a → b の弧(n 点まで)。返り値は点の数(反対側どうしは 0)
    fn arc(g: *const Globe, a: Vec3, b: Vec3, lift: f32, out: [][3]f32) usize {
        const n = anim.ame_geo_arc(&a, &b, lift, @intCast(out.len), &g.m, g.cx, g.cy, g.r, @ptrCast(out.ptr));
        return @intCast(n);
    }
};

fn hash(a: u32, b: u32) u32 {
    var h = a *% 0x9E3779B1 ^ b *% 0x85EBCA77;
    h ^= h >> 15;
    h *%= 0x2C1B3C6D;
    h ^= h >> 12;
    return h;
}

fn polylines(cv: *gfx.Canvas, pr: []const f32, lens: []const u16, thick: f32, col: Color) void {
    var k: usize = 0;
    for (lens) |n| {
        for (1..n) |j| {
            const a = pr[(k + j - 1) * 3 ..][0..3];
            const b = pr[(k + j) * 3 ..][0..3];
            if (a[2] > 0 and b[2] > 0) cv.line(a[0], a[1], b[0], b[1], thick, col.alpha(col.a * (0.35 + 0.65 * b[2])));
        }
        k += n;
    }
}

/// 砲撃: 点の上で、ぱっと光って広がる輪と煙
fn blast(cv: *gfx.Canvas, x: f32, y: f32, f: f32, s: f32) void {
    if (f < 0.12) {
        const fl = 1 - f / 0.12;
        cv.rect(x - 5 * s, y - 5 * s, 10 * s, 10 * s, 5 * s, Color.hex(0xfff4d0).alpha(fl));
    }
    cv.arc(x, y, (2 + 16 * f) * s, 1.6 * s, 1, Color.hex(0xffa040).alpha(0.9 * (1 - f)), Color.hex(0xffa040).alpha(0));
    const sm = (3 + 8 * f) * s;
    cv.rect(x - sm, y - sm - 6 * f * s, sm * 2, sm * 2, sm, Color.hex(0x3a2a20).alpha(0.45 * (1 - f)));
}

fn drawGlobe(cv: *gfx.Canvas, g: *const Globe, u: f32, t: f32) void {
    if (!geo_ready) buildGeo();
    const zs = @sqrt(zoom);
    // 球と光の縁
    const LC = trk.landColor();
    cv.shadow(g.cx - g.r, g.cy - g.r, g.r * 2, g.r * 2, g.r, 40 * u, (if (trk.mode == .news) ORANGE else LC).alpha(0.28));
    cv.rect(g.cx - g.r, g.cy - g.r, g.r * 2, g.r * 2, g.r, trk.seaColor().alpha(0.92));
    cv.arc(g.cx, g.cy, g.r + 6 * u, 1.6 * u, 1, ORANGE.alpha(0.55), ORANGE.alpha(0));
    // 回る目盛り(寄っていないときだけ)
    if (zoom < 1.3) for (0..72) |k| {
        const a = @as(f32, @floatFromInt(k)) / 72 * std.math.tau + t * 0.05;
        const l: f32 = if (k % 6 == 0) 14 * u else 6 * u;
        const r0 = g.r + 14 * u;
        cv.line(g.cx + @cos(a) * r0, g.cy + @sin(a) * r0, g.cx + @cos(a) * (r0 + l), g.cy + @sin(a) * (r0 + l), 1.2 * u, ORANGE.alpha(if (k % 6 == 0) 0.7 else 0.3));
    };
    // 緯線・経線(手前だけ)
    const segs = 48;
    var lat: f32 = -60;
    while (lat <= 60) : (lat += 30) {
        var prev = g.projDeg(lat, 0);
        for (1..segs + 1) |k| {
            const p = g.projDeg(lat, @as(f32, @floatFromInt(k)) * 360.0 / segs);
            if (p[2] > 0 and prev[2] > 0) cv.line(prev[0], prev[1], p[0], p[1], 1 * u, ORANGE.alpha(0.14 * (0.4 + p[2])));
            prev = p;
        }
    }
    var lon: f32 = 0;
    while (lon < 360) : (lon += 30) {
        var prev = g.projDeg(-90, lon);
        for (1..segs + 1) |k| {
            const p = g.projDeg(-90 + @as(f32, @floatFromInt(k)) * 180.0 / segs, lon);
            if (p[2] > 0 and prev[2] > 0) cv.line(prev[0], prev[1], p[0], p[1], 1 * u, ORANGE.alpha(0.14 * (0.4 + p[2])));
            prev = p;
        }
    }
    // 陸地の点・海岸線・国境
    g.projAll(land[0..n_land], &pr_land);
    for (0..n_land) |i| {
        const p = pr_land[i * 3 ..][0..3];
        if (p[2] <= 0.02) continue;
        // 細かい粒子: 寄るほど粒は大きく、薄く
        const d = (0.7 + 0.7 * p[2]) * u * zs;
        cv.rect(p[0] - d / 2, p[1] - d / 2, d, d, 0, if (trk.mode == .news) LC.alpha((0.16 + 0.6 * p[2]) / zs) else LC.alpha((0.14 + 0.4 * p[2]) / @sqrt(zs)));
    }
    g.projAll(coast[0..n_coast[0]], &pr_coast);
    polylines(cv, &pr_coast, coast_len[0..n_coast[1]], 1.3 * u, LC.alpha(0.75));
    g.projAll(border[0..n_border[0]], &pr_border);
    // 国境は陸の粒(琥珀)と見分けられるよう、明るい白っぽい線を光らせて重ねる
    polylines(cv, &pr_border, border_len[0..n_border[1]], 2.6 * u, Color.hex(0xfff0d0).alpha(0.10));
    polylines(cv, &pr_border, border_len[0..n_border[1]], 1.0 * u, Color.hex(0xfff4e0).alpha(if (trk.mode == .news) 0.8 else 0.45));

    // 航空・船舶の地図: ニュースの印の代わりに機体・船を描く
    if (hz.on) {
        hz.drawGlobe(cv, g, u, zoom, t);
        hz.drawHere(cv, g, u, t);
    }
    if (trk.mode != .news) {
        _ = trk.draw(cv, g, u, zoom);
        if (trk.waiting()) _ = cv.text(g.cx, g.cy, 14 * u, LC, "受信中…", .{ .alignment = .center, .bold = true });
        return;
    }

    drawFront(cv, g, u, t);
    drawConflicts(cv, g, u, t);
    drawAttacks(cv, g, u, t);

    // ニュースの場所: 光の輪(新しい 40 件。緊急は大きく)。どこか 1 か所へ集めず、世界のそれぞれの場所で光らせる
    const now: i64 = std.time.timestamp();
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
        if (p[2] <= 0) continue;
        const ph = @mod(t * 0.6 + @as(f32, @floatFromInt(i)) * 0.37, 1);
        cv.rect(p[0] - 3 * u, p[1] - 3 * u, 6 * u, 6 * u, 3 * u, col);
        const big: f32 = if (it.sev >= 3) 2.2 else 1;
        cv.arc(p[0], p[1], (5 + 22 * ph * big) * u, 1.4 * u, 1, col.alpha(0.9 * (1 - ph)), col.alpha(0));
        // 地表から立ち上がる光の柱(新しいほど高い)
        const age = @as(f32, @floatFromInt(@max(now - it.t, 0))) / 3600;
        const hgt = (10 + 30 * @max(0, 1 - age / 12)) * u * @as(f32, if (it.sev >= 3) 1.6 else 1);
        cv.line(p[0], p[1], p[0], p[1] - hgt * p[2], 1.6 * u, col.alpha(0.7));
    }
}

/// 戦線(DeepStateMap): 占領地域を赤い点で塗り、境を光る線で、寄ったら部隊の駒・攻撃の矢印・砲撃を描く
fn drawFront(cv: *gfx.Canvas, g: *const Globe, u: f32, t: f32) void {
    if (fr_npts == 0) return;
    const zs = @sqrt(zoom);
    g.projAll(fr_fill[0..fr_nfill], &pr_fill);
    const fd_ = @max(1.2 * u, g.r * 0.0035 * 1.2);
    for (0..fr_nfill) |i| {
        const p = pr_fill[i * 3 ..][0..3];
        if (p[2] <= 0) continue;
        cv.rect(p[0] - fd_ / 2, p[1] - fd_ / 2, fd_, fd_, 0, RED.alpha(0.32));
    }
    g.projAll(fr_ring[0..fr_npts], &pr_ring);
    // 境: 太い赤のにじみ + 明るい芯。芯は流れる光
    var k: usize = 0;
    for (fr_ring_len[0..fr_nring]) |n| {
        for (1..n) |j| {
            const a = pr_ring[(k + j - 1) * 3 ..][0..3];
            const b = pr_ring[(k + j) * 3 ..][0..3];
            if (a[2] <= 0 or b[2] <= 0) continue;
            const flow = 0.5 + 0.5 * @sin(@as(f32, @floatFromInt(k + j)) * 0.35 - t * 4);
            cv.line(a[0], a[1], b[0], b[1], 4 * u * zs, RED.alpha(0.18));
            cv.line(a[0], a[1], b[0], b[1], 1.3 * u * zs, Color.hex(0xff6a50).alpha(0.55 + 0.45 * flow));
        }
        k += n;
    }
    // 砲撃: 境の上のあちこちで(場所は時刻から決まる。毎回同じ並びにならないように)
    if (zoom >= 1.6) {
        for (0..18) |e| {
            const cyc = 1.4 + @as(f32, @floatFromInt(e % 5)) * 0.35;
            const ph = (t + @as(f32, @floatFromInt(e)) * 0.71) / cyc;
            const idx = hash(@intCast(e), @intFromFloat(@floor(ph))) % @as(u32, @intCast(fr_npts));
            const p = pr_ring[idx * 3 ..][0..3];
            if (p[2] <= 0) continue;
            blast(cv, p[0] + @as(f32, @floatFromInt(hash(@intCast(e), 7) % 9)) * u - 4 * u, p[1], ph - @floor(ph), u * zs * 0.8);
        }
    }
    // 攻撃の矢印(流れる破線と矢じり)
    var buf: [14][3]f32 = undefined;
    for (fr_arrows[0..fr_narrows]) |ar| {
        const m = g.arc(ar[0], ar[1], 0.002, &buf);
        if (m < 2 or buf[m - 1][2] <= 0) continue;
        for (1..m) |j| {
            const on = @mod(@as(f32, @floatFromInt(j)) - t * 6, 3) < 1.8;
            if (on) cv.line(buf[j - 1][0], buf[j - 1][1], buf[j][0], buf[j][1], 2.2 * u * zs, Color.hex(0xff3a2a).alpha(0.9));
        }
        const e = buf[m - 1];
        const d = buf[m - 2];
        const dx = e[0] - d[0];
        const dy = e[1] - d[1];
        const l = @max(@sqrt(dx * dx + dy * dy), 1e-3);
        const hx = dx / l * 9 * u * zs;
        const hy = dy / l * 9 * u * zs;
        cv.line(e[0], e[1], e[0] - hx - hy * 0.6, e[1] - hy + hx * 0.6, 2.2 * u * zs, Color.hex(0xff3a2a));
        cv.line(e[0], e[1], e[0] - hx + hy * 0.6, e[1] - hy - hx * 0.6, 2.2 * u * zs, Color.hex(0xff3a2a));
    }
    // 部隊の駒(寄ったときだけ): 奥行きのある箱 + 歩兵の印(×)
    if (zoom >= 2.5) {
        for (fr_units[0..fr_nunits], 0..) |un, i| {
            const p = g.proj(un.v);
            if (p[2] <= 0.05) continue;
            const s = u * (0.7 + 0.18 * un.size) * @min(zoom / 3, 2);
            const bob = @sin(t * 2 + @as(f32, @floatFromInt(i))) * 1.2 * s;
            const w = 16 * s;
            const h = 10 * s;
            const dep = 4 * s;
            const x = p[0] - w / 2;
            const y = p[1] - h - 6 * s + bob;
            cv.rect(x + dep, y - dep, w, h, 0, Color.hex(0x5a0a10).alpha(0.9));
            cv.line(x, y, x + dep, y - dep, 1 * s, Color.hex(0x2a0306));
            cv.line(x + w, y, x + w + dep, y - dep, 1 * s, Color.hex(0x2a0306));
            cv.rect(x, y, w, h, 0, Color.hex(0xc81e2a).alpha(0.95));
            cv.line(x + 2 * s, y + 2 * s, x + w - 2 * s, y + h - 2 * s, 1 * s, INK.alpha(0.9));
            cv.line(x + 2 * s, y + h - 2 * s, x + w - 2 * s, y + 2 * s, 1 * s, INK.alpha(0.9));
            // 地面の影と、駒から地面への棒
            cv.line(p[0], y + h, p[0], p[1], 1 * s, Color.hex(0xc81e2a).alpha(0.6));
            cv.rect(p[0] - 5 * s, p[1] - 1.5 * s, 10 * s, 3 * s, 1.5 * s, Color.hex(0x000000).alpha(0.5));
        }
    }
    // 名札
    const cp = g.projDeg(fr_center[0], fr_center[1]);
    if (cp[2] > 0) _ = cv.text(cp[0], cp[1] - 18 * u * zs, 12 * u, RED, "戦線 ウクライナ · DeepStateMap", .{ .bold = true, .alignment = .center, .glow = 4 * u, .glow_color = Color.hex(0x000000).alpha(0.8) });
}

/// ほかの地域の交戦(ニュースの見出しから推定): 地名ごとに数え、脈打つ輪と砲撃で示す
fn drawConflicts(cv: *gfx.Canvas, g: *const Globe, u: f32, t: f32) void {
    const words = [_][]const u8{ "空爆", "砲撃", "戦闘", "交戦", "攻撃", "ミサイル", "侵攻", "戦争", "airstrike", "strike", "shelling", "clashes", "fighting", "missile", "drone", "offensive", "war ", "killed" };
    const Zone = struct { lat: f32, lon: f32, n: u32 };
    var zones: [16]Zone = undefined;
    var nz: usize = 0;
    const now = std.time.timestamp();
    for (&items) |*it| {
        if (!it.used or !it.geo or it.cat != .world or now - it.t > 36 * 3600) continue;
        // DeepStateMap が描いている所は除く
        if (fr_npts > 0 and @abs(it.lat - fr_center[0]) + @abs(it.lon - fr_center[1]) < 10) continue;
        const title = it.title.get();
        const hit = for (words) |w| {
            if (std.mem.indexOf(u8, title, w) != null) break true;
        } else false;
        if (!hit) continue;
        const z = for (zones[0..nz]) |*x| {
            if (@abs(x.lat - it.lat) + @abs(x.lon - it.lon) < 2) break x;
        } else blk: {
            if (nz == zones.len) break :blk null;
            zones[nz] = .{ .lat = it.lat, .lon = it.lon, .n = 0 };
            nz += 1;
            break :blk &zones[nz - 1];
        };
        if (z) |x| x.n += 1;
    }
    for (zones[0..nz], 0..) |z, zi| {
        const p = g.projDeg(z.lat, z.lon);
        if (p[2] <= 0.05) continue;
        const rad = g.r * std.math.degreesToRadians(1.2 + @min(@as(f32, @floatFromInt(z.n)), 6) * 0.5) * p[2];
        const pulse = 0.5 + 0.5 * @sin(t * 3 + @as(f32, @floatFromInt(zi)));
        cv.rect(p[0] - rad, p[1] - rad, rad * 2, rad * 2, rad, RED.alpha(0.10 + 0.08 * pulse));
        cv.arc(p[0], p[1], rad, 1.4 * u, 1, RED.alpha(0.5 + 0.4 * pulse), RED.alpha(0));
        // 輪の中の砲撃
        for (0..3) |e| {
            const ph = (t + @as(f32, @floatFromInt(e)) * 0.53 + @as(f32, @floatFromInt(zi))) / 1.7;
            const hsh = hash(@intCast(zi * 7 + e), @intFromFloat(@floor(ph)));
            const ox = (@as(f32, @floatFromInt(hsh % 100)) / 50 - 1) * rad * 0.7;
            const oy = (@as(f32, @floatFromInt((hsh / 100) % 100)) / 50 - 1) * rad * 0.7;
            blast(cv, p[0] + ox, p[1] + oy, ph - @floor(ph), u * 0.7 * @sqrt(zoom));
        }
        var lb: [48]u8 = undefined;
        _ = cv.text(p[0], p[1] - rad - 6 * u, 11 * u, RED, std.fmt.bufPrint(&lb, "交戦(推定)· {d} 件", .{z.n}) catch "", .{ .bold = true, .alignment = .center, .glow = 3 * u, .glow_color = Color.hex(0x000000).alpha(0.8) });
    }
}

/// サイバー攻撃: 攻撃元から観測網へ飛ぶ光(件数が多いほど頻繁に)と、ボットネットの C2
fn drawAttacks(cv: *gfx.Canvas, g: *const Globe, u: f32, t: f32) void {
    var buf: [22][3]f32 = undefined;
    for (at_src[0..at_n], 0..) |a, i| {
        const hb = unit(hubs[a.hub][0], hubs[a.hub][1]);
        const d = a.v[0] * hb[0] + a.v[1] * hb[1] + a.v[2] * hb[2];
        const m = g.arc(a.v, hb, 0.08 + 0.22 * (1 - d) / 2, &buf);
        if (m < 2) continue;
        const col = hub_col[a.hub % hub_col.len];
        const period = 5 / (1 + @log10(@max(a.n, 1)));
        const ph = @mod(t / period + @as(f32, @floatFromInt(i)) * 0.137, 1) * 1.3;
        // 薄い道筋と、光の頭(尾を引く)
        for (1..m) |k| {
            const p0 = buf[k - 1];
            const p1 = buf[k];
            if (p0[2] < -0.05 or p1[2] < -0.05) continue;
            const s = @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(m - 1));
            const tail = ph - s;
            const on: f32 = if (tail >= 0 and tail < 0.3) 1 - tail / 0.3 else 0;
            cv.line(p0[0], p0[1], p1[0], p1[1], (0.8 + 2 * on) * u, col.alpha(0.06 + 0.85 * on));
        }
        const src = buf[0];
        if (src[2] > 0) cv.rect(src[0] - 2 * u, src[1] - 2 * u, 4 * u, 4 * u, 2 * u, col.alpha(0.8));
        // 着いた所の輪
        if (ph > 1 and ph < 1.3) {
            const e = buf[m - 1];
            if (e[2] > 0) {
                const f = (ph - 1) / 0.3;
                cv.arc(e[0], e[1], (3 + 14 * f) * u, 1.4 * u, 1, col.alpha(1 - f), col.alpha(0));
            }
        }
    }
    for (at_c2[0..at_nc2]) |c2| {
        const p = g.proj(c2.v);
        if (p[2] <= 0) continue;
        const s = (4 + 1.5 * @sin(t * 5)) * u;
        cv.line(p[0], p[1] - s, p[0] + s, p[1], 1.4 * u, RED);
        cv.line(p[0] + s, p[1], p[0], p[1] + s, 1.4 * u, RED);
        cv.line(p[0], p[1] + s, p[0] - s, p[1], 1.4 * u, RED);
        cv.line(p[0] - s, p[1], p[0], p[1] - s, 1.4 * u, RED);
        if (zoom >= 2.5) _ = cv.text(p[0] + 8 * u, p[1] + 4 * u, 10 * u, RED, c2.name.get(), .{ .bold = true });
    }
}

// ---------------- 描く ----------------

/// 並べる順: ライブ → 3 時間以内の緊急 → 新しい順
fn prio(it: *const Item, now: i64) u8 {
    if (it.live and now - it.t < 12 * 3600) return 2;
    if (it.sev >= 3 and now - it.t < 3 * 3600) return 1;
    return 0;
}

/// 項目を並べる(cats が null なら全部)。返り値は数
/// 並べる時刻: 信用度の高い情報源ほど新しい扱い(信用度 90 なら 2 時間 40 分、50 以下はそのまま)
fn rankTime(it: *const Item) i64 {
    return it.t + @as(i64, @max(@as(i64, it.cred) - 50, 0)) * 240;
}

fn sortedBy(out: []usize, cats: ?[]const Cat) usize {
    var n: usize = 0;
    for (&items, 0..) |*it, i| {
        if (!it.used) continue;
        if (cats) |cs| if (std.mem.indexOfScalar(Cat, cs, it.cat) == null) continue;
        out[n] = i;
        n += 1;
    }
    std.mem.sort(usize, out[0..n], std.time.timestamp(), struct {
        fn f(now: i64, a: usize, b: usize) bool {
            const pa = prio(&items[a], now);
            const pb = prio(&items[b], now);
            if (pa != pb) return pa > pb;
            return rankTime(&items[a]) > rankTime(&items[b]);
        }
    }.f);
    return n;
}

/// 見出しを極太の明朝で(MAGI の画面のように。明朝が入っていなければゴシックのまま)
fn display(cv: *gfx.Canvas, on: bool) void {
    cv.fonts.display = on;
}

/// 角を切った枠と見出し(作戦室の画面の板)
fn panel(cv: *gfx.Canvas, x: f32, y: f32, w: f32, h: f32, u: f32, title: []const u8, sub: []const u8, col: Color) void {
    const k = 14 * u;
    cv.rect(x, y, w, h, 0, Color.hex(0x0a0503).alpha(0.82));
    const pts = [_][2]f32{ .{ x + k, y }, .{ x + w, y }, .{ x + w, y + h - k }, .{ x + w - k, y + h }, .{ x, y + h }, .{ x, y + k }, .{ x + k, y } };
    for (0..pts.len - 1) |i| cv.line(pts[i][0], pts[i][1], pts[i + 1][0], pts[i + 1][1], 1.5 * u, col.alpha(0.75));
    // 見出しの札
    cv.rect(x + k, y - 1 * u, @min(w * 0.55, 260 * u), 26 * u, 0, col.alpha(0.9));
    display(cv, true);
    _ = cv.text(x + k + 8 * u, y + 19 * u, 17 * u, Color.hex(0x140800), title, .{ .bold = true });
    display(cv, false);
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

/// ロゴ(白一色の SVG)のテクスチャ。同じロゴは使い回す
const LogoTex = struct { path: Str(300) = .{}, tex: c.GLuint = 0, failed: bool = false };
var logo_cache: [48]LogoTex = [_]LogoTex{.{}} ** 48;
var logo_next: usize = 0;
fn logoTex(it: *const Item) c.GLuint {
    if (it.logo.n == 0) return 0;
    for (&logo_cache) |*l| if (std.mem.eql(u8, l.path.get(), it.logo.get())) {
        if (l.tex != 0 or l.failed) return l.tex;
        break;
    };
    if (loads_this_frame > 0) return 0;
    loads_this_frame += 1;
    const l = for (&logo_cache) |*x| {
        if (std.mem.eql(u8, x.path.get(), it.logo.get())) break x;
    } else blk: {
        const x = &logo_cache[logo_next];
        logo_next = (logo_next + 1) % logo_cache.len;
        if (x.tex != 0) c.glDeleteTextures(1, &x.tex);
        x.* = .{};
        x.path.set(it.logo.get());
        break :blk x;
    };
    var pb: [310]u8 = undefined;
    const p = std.fmt.bufPrintZ(&pb, "{s}", .{it.logo.get()}) catch return 0;
    const px = icons.decode(p, 128, 128, false) orelse {
        l.failed = true;
        return 0;
    };
    defer std.c.free(px);
    l.tex = gfx.uploadImage(px, 128, 128);
    return l.tex;
}

var clip_rect: [4]f32 = .{ 0, 0, 1e9, 1e9 };

fn addHit(x: f32, y: f32, w: f32, h: f32, kind: HitKind, i: usize) void {
    if (n_hits == hits.len) return;
    // 一覧の見えている所だけ
    const x0 = @max(x, clip_rect[0]);
    const y0 = @max(y, clip_rect[1]);
    const x1 = @min(x + w, clip_rect[0] + clip_rect[2]);
    const y1 = @min(y + h, clip_rect[1] + clip_rect[3]);
    if (x1 <= x0 or y1 <= y0) return;
    hits[n_hits] = .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0, .kind = kind, .idx = i };
    n_hits += 1;
}

/// 一行の項目。CVE: 点数の箱・ID・本文・要約。ニュース: 画像・見出し・要約。製品やサービスのロゴを右にうっすら
fn row(cv: *gfx.Canvas, i: usize, x: f32, y: f32, w: f32, h: f32, u: f32, t: f32) void {
    const it = &items[i];
    const col = sevColor(it.sev);
    const fresh = t - it.born < 8;
    const blink: f32 = if (it.sev >= 3) 0.55 + 0.45 * @sin(t * 6) else 1;
    cv.rect(x, y, w, h - 4 * u, 0, col.alpha(if (fresh) 0.16 else 0.05));
    cv.rect(x, y, 3 * u, h - 4 * u, 0, col.alpha(blink));
    const lt = logoTex(it);
    if (lt != 0) {
        const ls = h - 14 * u;
        cv.save();
        cv.opacity(0.11);
        cv.image(lt, x + w - ls - 10 * u, y + 5 * u, ls, ls, 0);
        cv.restore();
    }
    var tx = x + 10 * u;
    var tb: [32]u8 = undefined;
    var ab: [24]u8 = undefined;
    if (it.cat == .cve) {
        const bw = 52 * u;
        const kev = std.mem.startsWith(u8, it.id.get(), "kev:");
        cv.rect(tx, y + 6 * u, bw, 40 * u, 0, col.alpha(0.85 * blink));
        const lab = if (kev) "KEV" else if (it.score > 0) (std.fmt.bufPrint(&tb, "{d:.1}", .{it.score}) catch "") else sev_label[it.sev];
        _ = cv.text(tx + bw / 2, y + 32 * u, if (lab.len > 4) 13 * u else 17 * u, Color.hex(0x140800), lab, .{ .bold = true, .alignment = .center });
        tx += bw + 10 * u;
        const id = if (kev) it.id.get()[4..] else if (std.mem.startsWith(u8, it.id.get(), "CVE-")) it.id.get() else it.src.get();
        _ = cv.text(tx, y + 18 * u, 13 * u, col, id, .{ .bold = true, .max_w = x + w - tx - 70 * u });
        _ = cv.text(x + w - 8 * u, y + 18 * u, 11 * u, DIM, ago(it.t, &ab), .{ .alignment = .right });
        _ = cv.text(tx, y + 36 * u, 12 * u, INK.alpha(0.8), it.title.get(), .{ .max_w = x + w - tx - 8 * u });
        if (it.sum.n > 0) cv.textWrap(x + 10 * u, y + 58 * u, 12.5 * u, AMBER.alpha(0.95), it.sum.get(), w - 20 * u, 2, 17 * u);
    } else {
        const iw = (h - 14 * u) * 16 / 9;
        const tex = texOf(it);
        cv.rect(tx, y + 5 * u, iw, h - 14 * u, 0, col.alpha(0.12));
        if (tex != 0) cv.image(tex, tx, y + 5 * u, iw, h - 14 * u, 0) else _ = cv.text(tx + iw / 2, y + h / 2 + 4 * u, 11 * u, col.alpha(0.6), cat_label[@intFromEnum(it.cat)], .{ .alignment = .center });
        if (it.clip.n > 0) _ = cv.text(tx + iw - 6 * u, y + h - 16 * u, 13 * u, INK, "▶", .{ .alignment = .right });
        tx += iw + 10 * u;
        var hx = tx;
        if (it.live) {
            cv.rect(hx, y + 5 * u, 40 * u, 15 * u, 0, RED.alpha(0.6 + 0.4 * @sin(t * 5)));
            _ = cv.text(hx + 20 * u, y + 16 * u, 10 * u, INK, "LIVE", .{ .bold = true, .alignment = .center });
            hx += 46 * u;
        }
        var hb: [80]u8 = undefined;
        const head = std.fmt.bufPrint(&hb, "{s} · {s}", .{ cat_label[@intFromEnum(it.cat)], it.src.get() }) catch "";
        _ = cv.text(hx, y + 16 * u, 11 * u, col.alpha(0.95), head, .{ .bold = true, .max_w = x + w - hx - 60 * u });
        _ = cv.text(x + w - 8 * u, y + 16 * u, 11 * u, DIM, ago(it.t, &ab), .{ .alignment = .right });
        cv.textWrap(tx, y + 35 * u, 13.5 * u, INK, it.title.get(), x + w - tx - 8 * u, 2, 18 * u);
        if (it.sum.n > 0) cv.textWrap(tx, y + 73 * u, 12 * u, AMBER.alpha(0.9), it.sum.get(), x + w - tx - 8 * u, 2, 16 * u);
    }
    addHit(x, y, w, h, .item, i);
}

/// スクロールできる一覧(パネルの中)。見えている行だけ描く
fn list(cv: *gfx.Canvas, li: usize, x: f32, y: f32, w: f32, h: f32, cats: []const Cat, rh: f32, u: f32, t: f32, dt: f32, skip: usize) void {
    var order: [MAX]usize = undefined;
    const n = sortedBy(&order, cats);
    const L = &lists[li];
    L.rect = .{ x, y, w, h };
    L.max = @max(@as(f32, @floatFromInt(n)) * rh - h, 0);
    L.target = std.math.clamp(L.target, 0, L.max);
    L.off += (L.target - L.off) * @min(dt * 12, 1);
    const oc = cv.clip;
    defer cv.clip = oc;
    cv.setClip(x, y, w, h);
    clip_rect = .{ x, y, w, h };
    defer clip_rect = .{ 0, 0, 1e9, 1e9 };
    var yy = y - L.off;
    for (order[0..n]) |i| {
        if (i == skip) continue;
        if (yy + rh >= y and yy <= y + h) row(cv, i, x, yy, w - 8 * u, rh, u, t);
        yy += rh;
    }
    if (n == 0) _ = cv.text(x + w / 2, y + h / 2, 13 * u, DIM, "受信待ち…", .{ .alignment = .center });
    // スクロールバー
    if (L.max > 0) {
        const bh = @max(h * h / (h + L.max), 24 * u);
        cv.rect(x + w - 3 * u, y + (h - bh) * (L.off / L.max), 3 * u, bh, 1.5 * u, ORANGE.alpha(0.6));
    }
}

/// 分野の今の警戒度(3 時間以内の一番高いもの)。NVD の CVSS 9 以上は毎日いくつも出るので「警戒」まで。
/// 緊急は KEV(攻撃に使われている)・会社の緊急の勧告・ニュースの速報だけ
fn level(cats: []const Cat) u8 {
    var lv: u8 = 0;
    const now = std.time.timestamp();
    for (&items) |*it| if (it.used and now - it.t < 3 * 3600 and std.mem.indexOfScalar(Cat, cats, it.cat) != null) {
        const nvd = it.cat == .cve and std.mem.startsWith(u8, it.id.get(), "CVE-");
        lv = @max(lv, if (nvd) @min(it.sev, 2) else it.sev);
    };
    return lv;
}

/// MAGI の判定(六角形。3 つ並べる)
fn hexNode(cv: *gfx.Canvas, cx: f32, cy: f32, r: f32, u: f32, name: []const u8, sub: []const u8, lv: u8, t: f32) void {
    const col = sevColor(lv);
    const blink: f32 = if (lv >= 3) 0.7 + 0.3 * @sin(t * 7) else 1;
    display(cv, true);
    defer display(cv, false);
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
    _ = cv.text(cx, cy - 14 * u, 11 * u, col.alpha(0.8), sub, .{ .bold = true, .alignment = .center });
    _ = cv.text(cx, cy + 2 * u, 12 * u, col, name, .{ .bold = true, .alignment = .center });
    _ = cv.text(cx, cy + 24 * u, 20 * u, col.alpha(blink), sev_label[lv], .{ .bold = true, .alignment = .center, .glow = 6 * u, .glow_color = col.alpha(0.6) });
}

/// 地球儀から線を伸ばしたカード(画像・動画のあるニュース)。四隅に 1 枚ずつ。見えている間は同じものを出し続ける
var callouts: [4]?usize = .{ null, null, null, null };
var callout_t0: [4]f32 = .{ 0, 0, 0, 0 };

fn drawCallouts(cv: *gfx.Canvas, g: *const Globe, area: [4]f32, u: f32, t: f32) void {
    const cw = @min(220 * u, area[2] * 0.2);
    const ih = cw * 9 / 16;
    const ch = ih + 50 * u;
    const corners = [4][2]f32{
        .{ area[0] + 8 * u, area[1] + 40 * u },
        .{ area[0] + area[2] - cw - 8 * u, area[1] + 40 * u },
        .{ area[0] + 8 * u, area[1] + area[3] - ch - 8 * u },
        .{ area[0] + area[2] - cw - 8 * u, area[1] + area[3] - ch - 8 * u },
    };
    // 見えなくなったものを外す
    for (&callouts) |*cs| if (cs.*) |i| {
        const p = g.projDeg(items[i].lat, items[i].lon);
        if (!items[i].used or !items[i].geo or p[2] < 0.05) cs.* = null;
    };
    // 空いた隅へ: 手前にある、画像か動画のある新しいもの(その隅の側にあるもの)
    var order: [MAX]usize = undefined;
    const n = sortedBy(&order, &.{ .world, .market, .it, .cyber, .jp });
    const now = std.time.timestamp();
    for (order[0..n]) |i| {
        const it = &items[i];
        if (!it.geo or (it.img.n == 0 and it.clip.n == 0) or it.tex_failed or now - it.t > 48 * 3600) continue;
        if (std.mem.indexOfScalar(?usize, &callouts, i) != null) continue;
        const p = g.projDeg(it.lat, it.lon);
        if (p[2] < 0.3) continue;
        const q: usize = @as(usize, @intFromBool(p[0] > g.cx)) + 2 * @as(usize, @intFromBool(p[1] > g.cy));
        if (callouts[q] == null) {
            callouts[q] = i;
            callout_t0[q] = t;
        }
    }
    for (callouts, 0..) |ci, q| {
        const i = ci orelse continue;
        const it = &items[i];
        const p = g.projDeg(it.lat, it.lon);
        const a = std.math.clamp((t - callout_t0[q]) * 2.5, 0, 1);
        const x = corners[q][0];
        const y = corners[q][1];
        const col = sevColor(it.sev);
        // 引き出し線: 場所 → 肘 → カードの角(線は伸びていく)
        const ax = if (q % 2 == 0) x + cw else x;
        const ay = if (q < 2) y + ch else y;
        const ex = ax + (p[0] - ax) * 0.35;
        cv.save();
        cv.opacity(a * @min(p[2] * 3, 1));
        const l1 = std.math.clamp(a * 2, 0, 1);
        cv.line(p[0], p[1], p[0] + (ex - p[0]) * l1, p[1] + (ay - p[1]) * l1, 1.4 * u, col.alpha(0.85));
        if (a > 0.5) cv.line(ex, ay, ex + (ax - ex) * (a - 0.5) * 2, ay, 1.4 * u, col.alpha(0.85));
        cv.arc(p[0], p[1], 7 * u, 1.6 * u, 1, col, col.alpha(0));
        // 流れる点
        const f = @mod(t * 0.8 + @as(f32, @floatFromInt(q)) * 0.25, 1);
        const fx = if (f < 0.5) p[0] + (ex - p[0]) * f * 2 else ex + (ax - ex) * (f - 0.5) * 2;
        const fy = if (f < 0.5) p[1] + (ay - p[1]) * f * 2 else ay;
        cv.rect(fx - 2.5 * u, fy - 2.5 * u, 5 * u, 5 * u, 2.5 * u, col);
        // カード
        cv.rect(x, y, cw, ch, 0, Color.hex(0x0a0503).alpha(0.9));
        cv.rectBorder(x, y, cw, ch, 0, .{ .a = 0 }, col.alpha(0.8), 1.2 * u);
        const showing_video = clip_idx == i and player != null and player.?.tex != 0 and cur_media.n > 0 and std.mem.eql(u8, cur_media.get(), it.clip.get());
        cv.rect(x + 4 * u, y + 4 * u, cw - 8 * u, ih - 8 * u, 0, Color.hex(0x000000));
        if (showing_video) fitVideo(cv, player.?, x + 4 * u, y + 4 * u, cw - 8 * u, ih - 8 * u) else {
            const tex = texOf(it);
            if (tex != 0) cv.image(tex, x + 4 * u, y + 4 * u, cw - 8 * u, ih - 8 * u, 0);
        }
        if (it.clip.n > 0) _ = cv.text(x + cw - 10 * u, y + ih - 12 * u, 14 * u, INK, "▶", .{ .alignment = .right });
        var hb: [80]u8 = undefined;
        var ab: [24]u8 = undefined;
        _ = cv.text(x + 6 * u, y + ih + 10 * u, 10 * u, col, std.fmt.bufPrint(&hb, "{s} · {s}", .{ it.src.get(), ago(it.t, &ab) }) catch "", .{ .bold = true, .max_w = cw - 12 * u });
        cv.textWrap(x + 6 * u, y + ih + 26 * u, 11.5 * u, INK, if (it.sum.n > 0) it.sum.get() else it.title.get(), cw - 12 * u, 2, 15 * u);
        cv.restore();
        if (a >= 1) addHit(x, y, cw, ch, .item, i);
    }
}

/// 六角形のタイルが裏返り始める時刻と、全部が裏返り終える時刻(起動の演出の始まりから秒)
const HEX_FLIP: f32 = 1.75;
const HEX_SPAN: f32 = 0.9;
const HEX_TURN: f32 = 0.38;
const BOOT_END: f32 = HEX_FLIP + HEX_SPAN + HEX_TURN;

/// 起動の演出: MAGI の 3 つの計算機が順に承認し、全会一致になると画面が正六角形のタイルに変わり、
/// 画面の端から順に裏返って作戦空間が現れる。返り値は 0..1(作戦空間を描く濃さ)
fn boot(cv: *gfx.Canvas, W: f32, H: f32, u: f32, bt: f32) f32 {
    if (bt >= BOOT_END) return 1;
    const e: f32 = if (bt >= HEX_FLIP) 1 else 0;
    if (bt < HEX_FLIP) cv.rect(0, 0, W, H, 0, Color.hex(0x030100));
    // MAGI の画面は、タイルが出てくるのと入れ替わりに消える
    const fade = 1 - std.math.clamp((bt - 1.5) / 0.25, 0, 1);
    if (fade > 0) {
        display(cv, true);
        defer display(cv, false);
        cv.save();
        cv.opacity(fade);
        // 左右に流れる符号
        var col_x: f32 = 30 * u;
        var ci: u32 = 0;
        while (col_x < W) : (col_x += 110 * u) {
            if (col_x > W * 0.22 and col_x < W * 0.78) {
                ci += 1;
                continue;
            }
            var ly: f32 = 0;
            var li: u32 = 0;
            while (ly < H) : (ly += 18 * u) {
                const hsh = hash(ci, li + @as(u32, @intFromFloat(bt * 14)));
                var hb: [16]u8 = undefined;
                _ = cv.text(col_x, ly + 14 * u, 11 * u, ORANGE.alpha(0.18 + @as(f32, @floatFromInt(hsh % 50)) / 100), std.fmt.bufPrint(&hb, "{X:0>8}", .{hsh}) catch "", .{});
                li += 1;
            }
            ci += 1;
        }
        const cx = W / 2;
        const cy = H / 2 + 10 * u;
        const bw = 300 * u;
        const bh = 130 * u;
        const blocks = [3]struct { name: []const u8, x: f32, y: f32, at: f32 }{
            .{ .name = "BALTHASAR · 2", .x = cx - bw / 2, .y = cy - bh - 120 * u, .at = 0.35 },
            .{ .name = "CASPER · 3", .x = cx - bw - 60 * u, .y = cy + 40 * u, .at = 0.65 },
            .{ .name = "MELCHIOR · 1", .x = cx + 60 * u, .y = cy + 40 * u, .at = 0.95 },
        };
        // 3 つをつなぐ線(真ん中の MAGI へ)
        for (blocks) |b| cv.line(b.x + bw / 2, b.y + bh / 2, cx, cy - 20 * u, 2 * u, ORANGE.alpha(0.35));
        for (blocks) |b| {
            const on = bt >= b.at;
            const flash = if (on) std.math.clamp(1 - (bt - b.at) * 4, 0, 1) else 0;
            const col = if (on) GREEN else ORANGE;
            const k = 26 * u;
            // 角を落とした箱
            const pts = [_][2]f32{ .{ b.x + k, b.y }, .{ b.x + bw - k, b.y }, .{ b.x + bw, b.y + k }, .{ b.x + bw, b.y + bh - k }, .{ b.x + bw - k, b.y + bh }, .{ b.x + k, b.y + bh }, .{ b.x, b.y + bh - k }, .{ b.x, b.y + k }, .{ b.x + k, b.y } };
            cv.rect(b.x + 4 * u, b.y + 4 * u, bw - 8 * u, bh - 8 * u, 0, col.alpha(if (on) 0.22 + 0.5 * flash else 0.06));
            for (0..pts.len - 1) |i| cv.line(pts[i][0], pts[i][1], pts[i + 1][0], pts[i + 1][1], 2.5 * u, col.alpha(0.9));
            _ = cv.text(b.x + bw / 2, b.y + 48 * u, 22 * u, col, b.name, .{ .bold = true, .alignment = .center, .glow = 6 * u, .glow_color = col.alpha(0.5) });
            _ = cv.text(b.x + bw / 2, b.y + 96 * u, 30 * u, col, if (on) "承 認" else "審議中", .{ .bold = true, .alignment = .center, .glow = 8 * u, .glow_color = col.alpha(0.6) });
        }
        _ = cv.text(cx, cy - 4 * u, 34 * u, ORANGE, "MAGI", .{ .bold = true, .alignment = .center, .glow = 10 * u, .glow_color = ORANGE.alpha(0.6) });
        _ = cv.text(cx, 90 * u, 16 * u, AMBER, "作戦空間 起動シーケンス  —  OPERATION SPACE BOOT", .{ .bold = true, .alignment = .center });
        if (bt > 1.15) {
            const bl = 0.6 + 0.4 * @sin(bt * 20);
            _ = cv.text(cx, H - 150 * u, 30 * u, GREEN.alpha(bl), "決議: 全会一致  —  起動承認", .{ .bold = true, .alignment = .center, .glow = 10 * u, .glow_color = GREEN.alpha(0.6) });
        }
        // 進み具合と受信の数
        const pw = 600 * u;
        const pr = std.math.clamp(bt / 1.6, 0, 1);
        cv.rect(cx - pw / 2, H - 100 * u, pw, 6 * u, 0, ORANGE.alpha(0.2));
        cv.rect(cx - pw / 2, H - 100 * u, pw * pr, 6 * u, 0, ORANGE);
        var sb: [96]u8 = undefined;
        _ = cv.text(cx, H - 76 * u, 12 * u, DIM, std.fmt.bufPrint(&sb, "情報源に接続 · 受信 {d} 件 · 相場 {d} · ライブ {d}", .{ count(), n_quotes, n_lives }) catch "", .{ .alignment = .center });
        cv.restore();
    }
    hexTiles(cv, W, H, u, bt);
    return e;
}

/// 画面いっぱいの正六角形のタイル。全会一致の少し前に現れて画面を覆い、HEX_FLIP から画面の端に近いものから順に
/// 縦の軸で裏返る(前半は暗い表が縮みながら縁が明るくなり、後半は光る裏が広がりながら消えて、下の作戦空間が見える)
fn hexTiles(cv: *gfx.Canvas, W: f32, H: f32, u: f32, bt: f32) void {
    const appear = std.math.clamp((bt - 1.45) / 0.2, 0, 1);
    if (appear <= 0) return;
    const R = 40 * u;
    const dx = R * 1.5;
    const dy = R * 1.7320508;
    const far = @min(W, H) / 2;
    const front = Color.hex(0x050201);
    var i: i32 = -1;
    while (@as(f32, @floatFromInt(i)) * dx < W + R) : (i += 1) {
        const x = @as(f32, @floatFromInt(i)) * dx;
        var j: i32 = -1;
        while (@as(f32, @floatFromInt(j)) * dy < H + dy) : (j += 1) {
            const y = @as(f32, @floatFromInt(j)) * dy + (if (@mod(i, 2) == 1) dy / 2 else 0);
            // 端に近いほど早く。少しだけばらつかせて、波が揃いすぎないように
            const edge = std.math.clamp(@min(@min(x, W - x), @min(y, H - y)) / far, 0, 1);
            const jitter = @as(f32, @floatFromInt(hash(@bitCast(i), @bitCast(j)) % 100)) / 100 * 0.08;
            const k = std.math.clamp((bt - HEX_FLIP - (edge * (HEX_SPAN - 0.08) + jitter)) / HEX_TURN, 0, 1);
            if (k >= 1) continue;
            const sq = @abs(@cos(k * std.math.pi));
            if (k < 0.5) {
                // 表: 暗いタイル。裏返り始めると縁が明るく
                const glow = std.math.clamp(k * 2, 0, 1);
                cv.hexagon(x, y, R * 1.02, sq, front.alpha(appear), Color.mix(ORANGE.alpha(0.35), AMBER, glow).alpha(appear * (0.35 + 0.65 * glow)), 1.2 * u);
            } else {
                // 裏: 光る面が広がりながら消える
                const a = (1 - k) * 2;
                cv.hexagon(x, y, R * 1.02, sq, ORANGE.alpha(0.45 * a), AMBER.alpha(a), 1.5 * u);
            }
        }
    }
}

/// パネルを真ん中から広げる(起動の演出)
fn spreadBegin(cv: *gfx.Canvas, e: f32, bx: f32, W: f32) void {
    cv.save();
    cv.translate((W / 2 - bx) * (1 - e), 0);
    cv.opacity(e);
}

fn drawTicker(app: *App, cv: *gfx.Canvas, x: f32, y: f32, w: f32, h: f32, dt: f32) void {
    ticker_rect = .{ x, y, w, h };
    if (ticker == null and !ticker_tried) {
        ticker_tried = true;
        var buf: [600]u8 = undefined;
        if (app.dashboard.widgetPath("ticker", &buf)) |p| ticker = wasm.Widget.load(app.alloc, p, "ticker", app, noAction) catch null;
    }
    const wd = ticker orelse {
        // WASM のウィジェットが無い: 動かない一行で
        var lb: [512]u8 = undefined;
        var n: usize = 0;
        for (quotes[0..n_quotes]) |*q| n += (std.fmt.bufPrint(lb[n..], "{s} {d:.2} {s}{d:.2}%   ", .{ q.name.get(), q.price, if (q.chg >= 0) "▲" else "▼", @abs(q.chg) }) catch break).len;
        cv.rect(x, y, w, h, 0, Color.hex(0x0a0502).alpha(0.9));
        _ = cv.text(x + 10, y + h * 0.68, h * 0.42, AMBER, lb[0..n], .{ .max_w = w - 20 });
        return;
    };
    if (wd.exportSlice("ame_ticker", @sizeOf(abi.Ticker))) |mem| {
        var tk: abi.Ticker = .{};
        tk.n = @intCast(n_quotes);
        for (quotes[0..n_quotes], 0..) |*q, i| {
            const d = &tk.q[i];
            d.sym_len = @intCast(q.sym.n);
            @memcpy(d.sym[0..q.sym.n], q.sym.get());
            const nm = q.name.get();
            const nl = @min(nm.len, d.name.len);
            d.name_len = @intCast(nl);
            @memcpy(d.name[0..nl], nm[0..nl]);
            d.price = q.price;
            d.chg = q.chg;
        }
        @memcpy(mem, std.mem.asBytes(&tk));
    }
    // ウィジェットのクリップは外側のクリップと重ねられる: 外側を外しておく(帯は自分で幅に切る)
    const oc = cv.clip;
    defer cv.clip = oc;
    cv.setClip(0, 0, 0, 0);
    cv.save();
    cv.translate(x, y);
    const res = wd.frame(dt, w, h);
    app.dashboard.runCmdsPub(cv, wd, res.cmds, h);
    cv.restore();
}

fn noAction(_: *anyopaque, _: abi.Action, _: f32) void {}

pub fn draw(app: *App, out: *Output, cv: *gfx.Canvas, W: f32, H: f32) void {
    _ = out;
    defer display(cv, false);
    const t = app.timeSec();
    // しばらく描いていなかった(ここへ来た): 起動の演出から
    if (t - last_t > 1.0) boot_t0 = t;
    const dt = std.math.clamp(t - last_t, 0, 0.25);
    last_t = t;
    loads_this_frame = 0;
    n_hits = 0;
    const u = @min(H / 1000, W / 1700);
    last_u = u;
    const pad = 22 * u;
    // 左の縦バー(論理 56px)と上の縁・真ん中の島を避ける
    const lx: f32 = 64 + pad;
    const bt = t - boot_t0;
    // 作戦空間は六角形のタイルの下に、裏返り始める時からそのまま描く(タイルが外れて見えてくる)
    const e: f32 = if (bt >= HEX_FLIP) 1 else 0;
    const ease = 1 - (1 - e) * (1 - e) * (1 - e);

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
    cv.save();
    cv.opacity(ease);
    display(cv, true);
    _ = cv.text(lx, hy + 36 * u, 38 * u, ORANGE, "作戦空間", .{ .bold = true, .glow = 8 * u, .glow_color = ORANGE.alpha(0.5) });
    _ = cv.text(lx + 160 * u, hy + 20 * u, 12 * u, AMBER.alpha(0.8), "OPERATION SPACE · MAGI", .{ .bold = true });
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
    display(cv, false);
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
    cv.restore();

    const top = hy + 70 * u;
    const tick_h = 40 * u;
    const bottom = H - pad - tick_h - 12 * u;
    const side_w = @max((W - lx) * 0.25, 300 * u);

    // 都市(PLATEAU の 3D 地図): 見出しと株価の帯の間を全部使う別のページ
    if (city.on) {
        cv.save();
        cv.opacity(ease);
        city.draw(app, cv, .{ lx, top, W - pad - lx, bottom - top }, u, t, cityHit);
        drawTicker(app, cv, lx, H - pad - tick_h, W - pad - lx, tick_h, dt);
        cv.restore();
        _ = boot(cv, W, H, u, bt);
        return;
    }

    if (fd < 0 and !hasAny()) _ = cv.text(W / 2, top + 30 * u, 14 * u, DIM, "ame-intel を起動できません(ame-shell と一緒に入れてください)", .{ .alignment = .center });

    // 災害: 都市と同じく、左右の欄を出さずに見出しと株価の帯の間を全部使う
    const full = hz.on and !el.on;
    // ---- 左: 脆弱性・サイバー ----
    if (!full) {
        const x = lx;
        spreadBegin(cv, ease, x + side_w / 2, W);
        defer cv.restore();
        const h1 = (bottom - top) * 0.56;
        panel(cv, x, top, side_w, h1, u, "脆弱性 VULNERABILITY", "NVD · KEV · ORACLE · MSRC · CISCO · CISA", ORANGE);
        list(cv, 0, x + 10 * u, top + 34 * u, side_w - 20 * u, h1 - 42 * u, &.{.cve}, 96 * u, u, t, dt, MAX);
        const y2 = top + h1 + 22 * u;
        const h2 = bottom - y2;
        panel(cv, x, y2, side_w, h2, u, "サイバー CYBER", "DSHIELD · FEODO · THN · JPCERT", ORANGE);
        // 攻撃の統計(DShield の上位の攻撃元・前日に狙われたポート)
        const sx = x + 14 * u;
        var syy = y2 + 44 * u;
        const half = (side_w - 28 * u) / 2;
        var sb: [96]u8 = undefined;
        _ = cv.text(sx, syy, 11 * u, AMBER, std.fmt.bufPrint(&sb, "攻撃元 上位 {d} · C2 {d}", .{ at_n, at_nc2 }) catch "", .{ .bold = true });
        _ = cv.text(sx + half, syy, 11 * u, AMBER, "狙われたポート(前日)", .{ .bold = true });
        syy += 6 * u;
        for (0..5) |k| {
            const ry = syy + @as(f32, @floatFromInt(k)) * 15 * u;
            if (k < at_ncc and at_total > 0) {
                const f = at_cc[k].n / at_cc[0].n;
                cv.rect(sx + 30 * u, ry + 3 * u, (half - 40 * u) * f, 9 * u, 0, hub_col[k % hub_col.len].alpha(0.7));
                _ = cv.text(sx, ry + 12 * u, 11 * u, INK, &at_cc[k].cc, .{ .bold = true });
            }
            if (k < at_nports and at_nports > 0) {
                const f = @as(f32, @floatFromInt(at_ports[k][1])) / @as(f32, @floatFromInt(@max(at_ports[0][1], 1)));
                cv.rect(sx + half + 86 * u, ry + 3 * u, (half - 96 * u) * f, 9 * u, 0, RED.alpha(0.7));
                var pb: [32]u8 = undefined;
                _ = cv.text(sx + half, ry + 12 * u, 11 * u, INK, std.fmt.bufPrint(&pb, "{d} {s}", .{ at_ports[k][0], portName(at_ports[k][0]) }) catch "", .{});
            }
        }
        const ly = syy + 80 * u;
        list(cv, 1, x + 10 * u, ly, side_w - 20 * u, y2 + h2 - ly - 8 * u, &.{.cyber}, 112 * u, u, t, dt, MAX);
    }

    // ---- 右: 映像・報道 ----
    if (!full) {
        const x = W - pad - side_w;
        spreadBegin(cv, ease, x + side_w / 2, W);
        defer cv.restore();
        const vw = side_w - 20 * u;
        const vh = vw * 9 / 16;
        const vph = vh + 104 * u;
        panel(cv, x, top, side_w, vph, u, "映像 LIVE FEED", "BBC · CNN · SKY · AL JAZEERA · DW", RED);
        const vx = x + 10 * u;
        const vy = top + 34 * u;
        cv.rect(vx, vy, vw, vh, 0, Color.hex(0x000000));
        const m = wantMedia(t);
        if (player) |p| fitVideo(cv, p, vx, vy, vw, vh);
        switch (m) {
            .live => |li| {
                const l = &lives[li];
                if (player == null or player.?.tex == 0) _ = cv.text(vx + vw / 2, vy + vh / 2, 13 * u, DIM, "ライブに接続中…", .{ .alignment = .center });
                cv.rect(vx + 8 * u, vy + 8 * u, 64 * u, 20 * u, 0, RED.alpha(0.6 + 0.4 * @sin(t * 4)));
                _ = cv.text(vx + 40 * u, vy + 23 * u, 12 * u, INK, "● LIVE", .{ .bold = true, .alignment = .center });
                _ = cv.text(vx, vy + vh + 18 * u, 11 * u, RED, l.src.get(), .{ .bold = true });
                cv.textWrap(vx, vy + vh + 38 * u, 13 * u, INK, l.title.get(), vw, 1, 18 * u);
            },
            .clip => |ci| {
                const it = &items[ci];
                if (player == null or player.?.tex == 0) {
                    const tex = texOf(it);
                    if (tex != 0) cv.image(tex, vx, vy, vw, vh, 0);
                }
                cv.rect(vx + 8 * u, vy + 8 * u, 64 * u, 20 * u, 0, ORANGE.alpha(0.8));
                _ = cv.text(vx + 40 * u, vy + 23 * u, 12 * u, INK, "▶ CLIP", .{ .bold = true, .alignment = .center });
                cv.rect(vx, vy + vh - 3 * u, vw * std.math.clamp((t - clip_t0) / 45, 0, 1), 3 * u, 0, RED);
                var hb: [80]u8 = undefined;
                var ab: [24]u8 = undefined;
                _ = cv.text(vx, vy + vh + 18 * u, 11 * u, sevColor(it.sev), std.fmt.bufPrint(&hb, "{s} · {s} · {s}", .{ cat_label[@intFromEnum(it.cat)], it.src.get(), ago(it.t, &ab) }) catch "", .{ .bold = true });
                cv.textWrap(vx, vy + vh + 38 * u, 13 * u, INK, if (it.sum.n > 0) it.sum.get() else it.title.get(), vw, 1, 18 * u);
                addHit(vx, vy, vw, vh, .item, ci);
            },
            .none, .cam => _ = cv.text(vx + vw / 2, vy + vh / 2, 13 * u, DIM, "映像の受信待ち…", .{ .alignment = .center }),
        }
        // ライブの局の札(押すと切り替え)
        var cx_ = vx;
        const cy_ = vy + vh + 54 * u;
        for (lives[0..n_lives], 0..) |*l, li| {
            if (l.dead) continue;
            const lw = cv.measure(l.src.get(), 11 * u, true) + 22 * u;
            if (cx_ + lw > vx + vw) break;
            const sel = switch (m) {
                .live => |s| s == li,
                else => false,
            };
            cv.rect(cx_, cy_, lw, 22 * u, 0, if (sel) RED.alpha(0.75) else RED.alpha(0.15));
            _ = cv.text(cx_ + lw / 2, cy_ + 15 * u, 11 * u, INK, l.src.get(), .{ .bold = true, .alignment = .center });
            addHit(cx_, cy_, lw, 22 * u, .live, li);
            cx_ += lw + 6 * u;
        }
        if (switch (m) {
            .live => true,
            else => false,
        }) addHit(vx, vy, vw, vh, .live, live_sel + 100);

        const y2 = top + vph + 22 * u;
        const h2 = bottom - y2;
        panel(cv, x, y2, side_w, h2, u, "報道 NEWS", "BBC · CNN · NHK 国際/経済 · ITmedia", ORANGE);
        list(cv, 2, x + 10 * u, y2 + 34 * u, side_w - 20 * u, h2 - 42 * u, &.{ .world, .jp, .it, .market }, 112 * u, u, t, dt, MAX);
    }

    // ---- 真ん中: 地球儀・判定 ----
    const cx0 = if (full) lx else lx + side_w + 24 * u;
    const cx1 = if (full) W - pad else W - pad - side_w - 24 * u;
    const cw = cx1 - cx0;
    const hex_r = 44 * u;
    const globe_bottom = bottom - hex_r * 2 - 30 * u;
    const base_r = @min(cw * 0.36, (globe_bottom - top) * 0.44);
    const gcx = (cx0 + cx1) / 2;
    const gcy = top + (globe_bottom - top) / 2 + 10 * u;
    // 災害: 緊急のものが届いた・一覧を押した所へ向ける
    if (hz.focus) |f| {
        focus_to = .{ f[0], f[1], f[2] };
        user_t = t;
        hz.focus = null;
    }
    updateView(t, dt, alert);
    const g = Globe.init(gcx, gcy, base_r * zoom * (0.4 + 0.6 * ease), view_lon, view_lat);
    g_last = .{ .cx = gcx, .cy = gcy, .r = g.r, .area = .{ cx0, top, cw, globe_bottom - top } };
    if (el.on) {
        // 選挙: 地球儀の代わりに開票速報の画面
        cv.save();
        cv.opacity(ease);
        el.draw(cv, .{ cx0, top, cw, globe_bottom - top }, u, t, electHit);
        cv.restore();
    } else {
        const oc = cv.clip;
        cv.setClip(cx0, top - 10 * u, cw, globe_bottom - top + 10 * u);
        cv.save();
        cv.opacity(ease);
        drawGlobe(cv, &g, u, t);
        cv.restore();
        cv.clip = oc;
    }
    if (ease >= 1 and trk.mode == .news and !el.on and !hz.on) drawCallouts(cv, &g, .{ cx0, top, cw, globe_bottom - top }, u, t);
    if (hz.on and !el.on) {
        cv.save();
        cv.opacity(ease);
        hz.drawPanel(cv, .{ cx0, top, cw, globe_bottom - top }, u, t, hazHit);
        cv.restore();
    }
    trk.setView(view_lat, @mod(view_lon + 180, 360) - 180, zoom);
    cv.save();
    cv.opacity(ease);
    // 操作の札(全体・戦線)と、今の向き
    {
        // 全体・戦線はニュースの地図へ、航空・船舶はその地図へ(もう一度押すとニュースへ)
        const bw = 84 * u;
        var bx = gcx - 3.5 * 94 * u;
        const by = top + 4 * u;
        for ([_]struct { []const u8, HitKind, usize }{ .{ "全体", .home, 0 }, .{ "戦線", .front, 0 }, .{ "航空", .mode, 1 }, .{ "船舶", .mode, 2 }, .{ "災害", .hazard, 99 }, .{ "選挙", .elect, 99 }, .{ "都市", .city, 99 } }) |b| {
            if (b[1] == .front and fr_npts == 0) continue;
            const on = (b[1] == .mode and @intFromEnum(trk.mode) == b[2] and !el.on) or (b[1] == .elect and el.on) or (b[1] == .hazard and hz.on);
            const bc = if (b[1] == .mode) trk.landColorOf(@enumFromInt(b[2])) else if (b[1] == .elect) Color.hex(0xd8343f) else if (b[1] == .city) Color.hex(0x22e0ff) else if (b[1] == .hazard) Color.hex(0xff6a3d) else ORANGE;
            cv.rect(bx, by, bw, 24 * u, 0, bc.alpha(if (on) 0.55 else 0.18));
            cv.rectBorder(bx, by, bw, 24 * u, 0, .{ .a = 0 }, bc.alpha(0.7), 1 * u);
            _ = cv.text(bx + bw / 2, by + 17 * u, 12 * u, if (on) INK else if (b[1] == .mode or b[1] == .elect or b[1] == .city or b[1] == .hazard) bc.lighten(0.3) else AMBER, b[0], .{ .bold = true, .alignment = .center });
            addHit(bx, by, bw, 24 * u, b[1], b[2]);
            bx += 94 * u;
        }
        var lb: [96]u8 = undefined;
        if (!el.on) _ = cv.text(cx1, globe_bottom - 4 * u, 11 * u, DIM, std.fmt.bufPrint(&lb, "LAT {d:.0}° LON {d:.0}° ×{d:.1}  TRACK {d}  ドラッグで回す · ホイールで寄る", .{ view_lat, @mod(view_lon + 180, 360) - 180, zoom, count() }) catch "", .{ .alignment = .right });
        if (el.on) {} else if (trk.mode != .news) {
            var tb: [200]u8 = undefined;
            _ = cv.text(cx0, globe_bottom - 4 * u, 10 * u, trk.landColor().lighten(0.3), trk.caption(&tb), .{});
            // 船の色の凡例
            if (trk.mode == .sea) {
                var gx = cx0;
                for (trk.ship_label, 0..) |l, i| {
                    cv.rect(gx, globe_bottom - 30 * u, 8 * u, 8 * u, 4 * u, trk.shipColor(i));
                    gx += 12 * u + cv.text(gx + 12 * u, globe_bottom - 22 * u, 10 * u, INK.alpha(0.8), l, .{}) + 10 * u;
                }
            }
        } else if (at_n > 0 and !hz.on) _ = cv.text(cx0, globe_bottom - 4 * u, 10 * u, DIM, "攻撃の弧: DShield の攻撃元 → 観測網(行き先は表示用)", .{});
    }

    // MAGI の 3 つの判定
    {
        const hy2 = globe_bottom + 18 * u + hex_r;
        const gap = @min(cw / 3, 260 * u);
        hexNode(cv, gcx - gap, hy2, hex_r, u, "MELCHIOR·1", "CYBER", level(&.{ .cve, .cyber }), t);
        hexNode(cv, gcx, hy2, hex_r, u, "BALTHASAR·2", "WORLD", level(&.{ .world, .jp }), t);
        hexNode(cv, gcx + gap, hy2, hex_r, u, "CASPER·3", "MARKET", level(&.{ .market, .it }), t);
        cv.line(gcx - gap + hex_r * 1.15, hy2, gcx - hex_r * 1.15, hy2, 1.2 * u, ORANGE.alpha(0.4));
        cv.line(gcx + hex_r * 1.15, hy2, gcx + gap - hex_r * 1.15, hy2, 1.2 * u, ORANGE.alpha(0.4));
    }
    cv.restore();

    // ---- 株価の帯(画面の幅いっぱい) ----
    {
        cv.save();
        cv.opacity(ease);
        drawTicker(app, cv, lx, H - pad - tick_h, W - pad - lx, tick_h, dt);
        cv.restore();
    }

    // ---- 速報の帯(開票速報を見ている間は出さない。帯が札と議席の帯に重なるため)----
    if (alert) |ai| if (ease >= 1 and !el.on and !hz.on) {
        const it = &items[ai];
        const k = std.math.clamp((t - alert_t0) * 3, 0, 1) * std.math.clamp((12 - (t - alert_t0)) * 2, 0, 1);
        const bh = 140 * u;
        const by = top + 34 * u;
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
        display(cv, true);
        _ = cv.text(tx, by + 48 * u, 34 * u, RED.alpha(blink), "緊急速報", .{ .bold = true, .glow = 10 * u, .glow_color = RED.alpha(0.7) });
        display(cv, false);
        var hb: [96]u8 = undefined;
        const cid = if (it.cat != .cve) "" else if (std.mem.startsWith(u8, it.id.get(), "kev:")) it.id.get()[4..] else it.id.get();
        _ = cv.text(tx + 160 * u, by + 46 * u, 13 * u, AMBER, std.fmt.bufPrint(&hb, "{s} · {s}  {s}", .{ cat_label[@intFromEnum(it.cat)], it.src.get(), cid }) catch "", .{ .bold = true });
        cv.textWrap(tx, by + 76 * u, 16 * u, INK, it.title.get(), bx + cw - tx - 20 * u, 1, 20 * u);
        if (it.sum.n > 0) cv.textWrap(tx, by + 102 * u, 14 * u, AMBER, it.sum.get(), bx + cw - tx - 20 * u, 2, 18 * u);
        cv.restore();
        // 画面の縁を赤く
        cv.rect(0, 0, W, 4 * u, 0, RED.alpha(blink * k));
        cv.rect(0, H - 4 * u, W, 4 * u, 0, RED.alpha(blink * k));
        addHit(bx, by, cw, bh, .item, ai);
    };

    // ---- 起動の演出(いちばん上) ----
    _ = boot(cv, W, H, u, bt);
}

/// 地球儀の向きを進める: ドラッグ中はそのまま、離したら惰性、選んだ所・速報の場所へ回る、しばらく触らなければ自分で回る
fn updateView(t: f32, dt: f32, alert: ?usize) void {
    const idle = t - user_t;
    if (!dragging) {
        if (@abs(vel_lon) + @abs(vel_lat) > 0.5) {
            view_lon += vel_lon * dt;
            view_lat += vel_lat * dt;
            const k = @exp(-3 * dt);
            vel_lon *= k;
            vel_lat *= k;
        } else if (focus_to) |f| {
            const d = @mod(f[1] - view_lon + 540, 360) - 180;
            view_lon += d * @min(dt * 3, 1);
            view_lat += (f[0] - view_lat) * @min(dt * 3, 1);
            zoom_target = f[2];
            if (@abs(d) < 0.05 and @abs(f[0] - view_lat) < 0.05) focus_to = null;
        } else if (trk.mode != .news) {
            // 航空・船舶の地図では、見ている所をそのままにする(速報へ回らない・寄りを戻さない)
        } else if (alert != null and items[alert.?].geo and idle > 10) {
            const it = &items[alert.?];
            const d = @mod(it.lon - view_lon + 540, 360) - 180;
            view_lon += d * @min(dt * 2.5, 1);
            view_lat += (it.lat - view_lat) * @min(dt * 2.5, 1);
        } else if (idle > 10) {
            view_lon += dt * 4 / @max(zoom, 1);
            if (idle > 40) {
                view_lat += (24 - view_lat) * @min(dt * 0.8, 1);
                zoom_target = 1;
            }
        }
    }
    view_lon = @mod(view_lon, 360);
    view_lat = std.math.clamp(view_lat, -80, 80);
    zoom += (zoom_target - zoom) * @min(dt * 6, 1);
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

fn inRect(x: f32, y: f32, r: [4]f32) bool {
    return x >= r[0] and y >= r[1] and x < r[0] + r[2] and y < r[1] + r[3];
}

/// 壁紙の上のポインタ: 項目を押すと記事・動画をブラウザで、地球儀はドラッグで回しホイールで寄る、一覧はホイールでスクロール
pub fn pointer(app: *App, ev: surface.PointerEvent) void {
    const t = app.timeSec();
    if (city.on and ev.kind != .press and city.pointer(ev, t)) return;
    const on_globe = !city.on and inRect(ev.x, ev.y, g_last.area) and std.math.hypot(ev.x - g_last.cx, ev.y - g_last.cy) < g_last.r * 1.05;
    switch (ev.kind) {
        .motion, .enter => {
            if (dragging) {
                const dx = ev.x - drag_x;
                const dy = ev.y - drag_y;
                if (@abs(dx) + @abs(dy) > 2) drag_moved = true;
                const k = std.math.radiansToDegrees(@as(f32, 1)) / @max(g_last.r, 1);
                view_lon -= dx * k;
                view_lat += dy * k;
                const fdt = @max(t - user_t, 1.0 / 120.0);
                vel_lon = -dx * k / fdt;
                vel_lat = dy * k / fdt;
                drag_x = ev.x;
                drag_y = ev.y;
                user_t = t;
                focus_to = null;
            }
            mouse = .{ ev.x, ev.y };
            if (ticker) |w| _ = w.pointer(if (inRect(ev.x, ev.y, ticker_rect)) .motion else .leave, ev.x - ticker_rect[0], ev.y - ticker_rect[1]);
        },
        .leave => {
            dragging = false;
            if (ticker) |w| _ = w.pointer(.leave, 0, 0);
        },
        .press => {
            // 押せる所が先(カード・一覧・ボタン)。地球儀の上の何もない所はドラッグ
            var k = n_hits;
            while (k > 0) {
                k -= 1;
                const h = hits[k];
                if (ev.x < h.x or ev.y < h.y or ev.x > h.x + h.w or ev.y > h.y + h.h) continue;
                activate(app, h);
                return;
            }
            if (city.on) {
                _ = city.pointer(ev, t);
                return;
            }
            if (on_globe) {
                dragging = true;
                drag_moved = false;
                drag_x = ev.x;
                drag_y = ev.y;
                vel_lon = 0;
                vel_lat = 0;
                user_t = t;
                focus_to = null;
            }
        },
        .release => {
            dragging = false;
            // ゆっくり離したら惰性は付けない
            if (t - user_t > 0.08) {
                vel_lon = 0;
                vel_lat = 0;
            }
        },
        .scroll => {
            if (hz.on and hz.scroll(ev.x, ev.y, ev.scroll)) return;
            if (on_globe) {
                zoom_target = std.math.clamp(zoom_target * @exp(-ev.scroll * 0.02), 1, 10);
                user_t = t;
                return;
            }
            for (&lists) |*L| if (inRect(ev.x, ev.y, L.rect)) {
                L.target = std.math.clamp(L.target + ev.scroll * 6 * last_u, 0, L.max);
                return;
            };
        },
    }
}

fn hazHit(x: f32, y: f32, w: f32, h: f32, i: usize) void {
    addHit(x, y, w, h, .hazard, i);
}

fn cityHit(x: f32, y: f32, w: f32, h: f32, i: usize) void {
    addHit(x, y, w, h, .city, i);
}

fn electHit(x: f32, y: f32, w: f32, h: f32, i: usize) void {
    addHit(x, y, w, h, .elect, i);
}

fn activate(app: *App, h: Hit) void {
    const t = app.timeSec();
    // 災害以外の地図の札を押したら災害の重ねを消す
    if (h.kind == .home or h.kind == .mode or h.kind == .front or (h.kind == .elect and h.idx == 99) or (h.kind == .city and h.idx == 99)) hz.on = false;
    switch (h.kind) {
        .hazard => {
            if (h.idx == 99) {
                el.setOn(app, false);
                trk.setMode(app, .news);
                hz.toggle();
            } else hz.click(h.idx);
        },
        .city => {
            // 99 = 都市の札(開く)、0 = 戻る、1000 + n = 都市を選ぶ
            if (h.idx == 99 or h.idx == 0) {
                el.setOn(app, false);
                trk.setMode(app, .news);
                city.setOn(app, h.idx == 99);
            } else city.click(app, h.idx);
        },
        .elect => {
            if (h.idx == 99) {
                trk.setMode(app, .news);
                el.setOn(app, !el.on);
            } else el.click(h.idx);
        },
        .home => {
            el.setOn(app, false);
            trk.setMode(app, .news);
            focus_to = .{ 24, view_lon, 1 };
            user_t = t;
        },
        .mode => {
            el.setOn(app, false);
            const m: trk.Mode = @enumFromInt(h.idx);
            trk.setMode(app, if (trk.mode == m) .news else m);
            // 船舶はバルト海へ向ける(データのある所)
            if (trk.mode == .sea) focus_to = .{ 59, 21, 5 };
            user_t = t;
        },
        .front => {
            el.setOn(app, false);
            trk.setMode(app, .news);
            focus_to = .{ fr_center[0], fr_center[1], 6 };
            user_t = t;
        },
        .live => {
            // 動画の上を押した: 中継のページを開く。札を押した: その局に切り替える
            if (h.idx >= 100) return openUrl(lives[h.idx - 100].url.get());
            live_sel = h.idx;
            live_sel_t = t;
            clip_force_until = -1;
        },
        .item => {
            const it = &items[h.idx];
            if (n_alerts > 0 and alerts[0] == h.idx) alert_t0 = t - 11.5;
            // 場所のあるものは地球儀もそこへ向ける
            if (it.geo) {
                focus_to = .{ it.lat, it.lon, @max(zoom_target, 2) };
                user_t = t;
            }
            openUrl(it.url.get());
        },
    }
}

fn openUrl(u: []const u8) void {
    var ub: [410]u8 = undefined;
    const url = std.fmt.bufPrintZ(&ub, "{s}", .{u}) catch return;
    if (std.mem.startsWith(u8, url, "https://")) sys.spawnDetachedArgs("exec xdg-open \"$1\"", &.{url.ptr});
}

/// まだ見ていない速報があるか(バーの印)
pub fn alerting() bool {
    return n_alerts > 0;
}
