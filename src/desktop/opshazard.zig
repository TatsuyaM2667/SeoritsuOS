// オペレーションスペースの「災害」: 世界の自然災害を地球儀に重ね、日本の地震は緊急地震速報から数秒で出す。
// 集めるのは ame-hazard(ame-shell と一緒にいつも動かす。どこにいても通知するため)。読み方は src/lib/hazard.zig。
// 地図: 地震は M の大きさの輪(新しいものほど脈打つ)、緊急地震速報は P 波・S 波の広がる輪(今この時の位置)、
// 台風・嵐は進路の線、火山・洪水・山火事・干ばつは印。警戒(橙)・危険(赤)の色。左に新しい順の一覧。
const std = @import("std");
const c = @import("../c.zig");
const gfx = @import("../gfx/gfx.zig");
const anim = @import("../gfx/anim.zig");
const Color = anim.Color;
const sys = @import("../platform/sys.zig");
const loop = @import("../platform/loop.zig");
const hazard = @import("ame_lib").hazard;
const App = @import("../core/app.zig").App;

/// 通知の出し手の名前(押すとこの画面へ)
pub const APP_NAME = "災害情報";

pub var on: bool = false;
/// 通知を押した・緊急のものが届いた: ops がこの場所へ地球儀を向ける(緯度・経度・倍率)
pub var focus: ?[3]f32 = null;
/// 現在地(ame-hazard が天気と同じ決め方で調べる)。都市の 3D 地図もこれを使う
pub var here: ?[2]f32 = null;

var fd: c_int = -1;
var pid: c_int = 0;
var buf: [2 * 1024 * 1024]u8 = undefined;
var blen: usize = 0;
var retry: ?loop.Timer = null;
var retry_ms: u64 = 5000;

var ar: ?std.heap.ArenaAllocator = null;
pub var evs: []hazard.Ev = &.{};
/// 一覧が新しくなるたびに増える(日本の地図が、緊急地震速報に気づくため)
pub var rev: u32 = 0;
/// 一覧の並び(新しい順の添字)
var order: [512]u16 = undefined;
var n_order: usize = 0;
var sel: ?usize = null;
var list_scroll: f32 = 0;
var list_rect: [4]f32 = .{ 0, 0, 0, 0 };
var list_max: f32 = 0;

const AMBER = Color.hex(0xffb340);
const INK = Color.hex(0xf4ecdc);
const DIM = Color.hex(0x8a8070);
const RED = Color.hex(0xff3b30);
const ORANGE = Color.hex(0xff8a1f);
const GREEN = Color.hex(0x5fd38a);
const CYAN = Color.hex(0x48d8ff);

// ---------------- ame-hazard ----------------

/// ame-shell の起動時に呼ぶ
pub fn start(app: *App) void {
    if (fd >= 0) return;
    // 場所は天気と同じ shell { weather-location "…" }(無ければ IP アドレスから)
    var lb: [128]u8 = undefined;
    const loc = std.fmt.bufPrintZ(&lb, "{s}", .{app.cfg.weather_location.get()}) catch "";
    const f = sys.spawnReader(&.{ "ame-hazard", loc.ptr }, &pid) orelse return scheduleRetry(app);
    fd = f;
    app.loop.add(fd, c.EPOLLIN | c.EPOLLHUP, app, onRead) catch {
        _ = c.close(fd);
        fd = -1;
    };
}

fn scheduleRetry(app: *App) void {
    if (retry == null) {
        retry = loop.Timer.init() catch return;
        app.loop.add(retry.?.fd, c.EPOLLIN, app, onRetry) catch return;
    }
    retry.?.arm(retry_ms, 0);
    retry_ms = @min(retry_ms * 2, 10 * 60_000);
}

fn onRetry(ctx: *anyopaque, tfd: c_int, _: u32) void {
    var x: u64 = 0;
    _ = c.read(tfd, &x, 8);
    start(@ptrCast(@alignCast(ctx)));
}

fn onRead(ctx: *anyopaque, f: c_int, _: u32) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    const n = c.read(f, buf[blen..].ptr, buf.len - blen);
    if (n <= 0) {
        if (n < 0 and std.c._errno().* == @intFromEnum(std.posix.E.AGAIN)) return;
        app.loop.remove(fd);
        _ = c.close(fd);
        fd = -1;
        blen = 0;
        return scheduleRetry(app);
    }
    retry_ms = 5000;
    blen += @intCast(n);
    while (std.mem.indexOfScalar(u8, buf[0..blen], '\n')) |e| {
        handle(app, buf[0..e]);
        std.mem.copyForwards(u8, buf[0 .. blen - e - 1], buf[e + 1 .. blen]);
        blen -= e + 1;
    }
    if (blen == buf.len) blen = 0;
}

fn handle(app: *App, line: []const u8) void {
    const o = std.json.ParseOptions{ .ignore_unknown_fields = true, .allocate = .alloc_always };
    if (std.mem.startsWith(u8, line, "{\"k\":\"hz\"")) {
        const L = struct { ev: []hazard.Ev };
        // 新しい一覧が読めてから古いものを捨てる
        var na = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        const v = std.json.parseFromSliceLeaky(L, na.allocator(), line, o) catch {
            na.deinit();
            return;
        };
        if (ar) |*old| old.deinit();
        ar = na;
        evs = v.ev;
        rev +%= 1;
        sortOrder();
        sel = null;
    } else if (std.mem.startsWith(u8, line, "{\"k\":\"here\"")) {
        const H = struct { lat: f32, lon: f32 };
        const v = std.json.parseFromSlice(H, std.heap.c_allocator, line, .{ .ignore_unknown_fields = true }) catch return;
        defer v.deinit();
        here = .{ v.value.lat, v.value.lon };
    } else if (std.mem.startsWith(u8, line, "{\"k\":\"alert\"")) {
        var tmp = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer tmp.deinit();
        const A = struct { lv: u8 = 1, ev: hazard.Ev };
        const v = std.json.parseFromSliceLeaky(A, tmp.allocator(), line, o) catch return;
        notify(app, v.ev, v.lv);
    }
}

fn sortOrder() void {
    n_order = @min(evs.len, order.len);
    for (order[0..n_order], 0..) |*x, i| x.* = @intCast(i);
    std.mem.sort(u16, order[0..n_order], {}, struct {
        fn lt(_: void, a: u16, b: u16) bool {
            return evs[a].t > evs[b].t;
        }
    }.lt);
}

fn levelColor(lv: u8) Color {
    return switch (lv) {
        0 => GREEN,
        1 => ORANGE,
        else => RED,
    };
}

/// 見出し・本文を作って通知する(緊急は消えずに残り、縁が赤く光る)。緊急なら作戦空間の地球儀もそこへ向ける
fn notify(app: *App, e: hazard.Ev, lv: u8) void {
    var sb: [160]u8 = undefined;
    var bb: [320]u8 = undefined;
    const tn = hazard.typeName(e.ty);
    const eq = std.mem.eql;
    const summary = if (eq(u8, e.ty, "EW"))
        std.fmt.bufPrint(&sb, "緊急地震速報 · {s} · 強い揺れに警戒", .{e.name}) catch tn
    else if (eq(u8, e.ty, "TS"))
        std.fmt.bufPrint(&sb, "{s} · {s}", .{ e.note, e.name }) catch tn
    else if (eq(u8, e.ty, "EQ") and e.note.len > 0)
        std.fmt.bufPrint(&sb, "地震 · 最大震度 {s} · {s}", .{ e.note, e.name }) catch tn
    else
        std.fmt.bufPrint(&sb, "{s} · {s}", .{ tn, e.name }) catch tn;
    const body = if (eq(u8, e.ty, "EW"))
        std.fmt.bufPrint(&bb, "予想される最大の震度 {s} · M{d:.1} · {s}", .{ if (e.note.len > 0) e.note else "不明", e.mag, e.src }) catch ""
    else if (eq(u8, e.ty, "EQ"))
        std.fmt.bufPrint(&bb, "M{d:.1} · {s}{s}{s}", .{ e.mag, e.src, if (e.note.len > 0 and !eq(u8, e.src, "気象庁")) " · " else "", if (eq(u8, e.src, "気象庁")) "" else e.note }) catch ""
    else
        std.fmt.bufPrint(&bb, "{s}{s}{s}", .{ e.src, if (e.note.len > 0) " · " else "", e.note }) catch "";
    _ = app.notifs.postUrgency(APP_NAME, summary, body, 0, lv);
    if (lv >= 2) focus = .{ e.lat, e.lon, 4 };
}

/// 災害の札: 開いたら現在地を中心に
pub fn toggle() void {
    on = !on;
    if (on) if (here) |h| {
        focus = .{ h[0], h[1], 3 };
    };
}

/// 通知を押した: 作戦空間の災害の地図で、いちばん新しいものへ
pub fn openFromNotif(app: *App) void {
    on = true;
    if (n_order > 0) {
        const e = evs[order[0]];
        focus = .{ e.lat, e.lon, 4 };
        sel = order[0];
    }
    @import("ops.zig").show(app);
}

// ---------------- 描く ----------------

/// 地球儀の上(g は ops の Globe)
pub fn drawGlobe(cv: *gfx.Canvas, g: anytype, u: f32, zoom: f32, t: f32) void {
    const now = std.time.timestamp();
    const zs = @sqrt(zoom);
    for (evs, 0..) |*e, i| {
        const age: f32 = @floatFromInt(@max(now - e.t, 0));
        const col = levelColor(e.lv);
        // 台風・嵐の進路(古いほど薄く)
        if (e.path.len > 1) {
            var prev: ?[3]f32 = null;
            for (e.path, 0..) |p, k| {
                const q = g.projDeg(p[0], p[1]);
                if (prev) |a| if (a[2] > 0.02 and q[2] > 0.02) {
                    const f = @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(e.path.len));
                    cv.line(a[0], a[1], q[0], q[1], 1.6 * u, CYAN.alpha(0.2 + 0.6 * f));
                };
                prev = q;
            }
        }
        const p = g.projDeg(e.lat, e.lon);
        if (p[2] <= 0.02) continue;
        const vis = 0.35 + 0.65 * p[2];
        const eq = std.mem.eql;
        if (eq(u8, e.ty, "EW")) {
            // 緊急地震速報: P 波(約 7km/s)と S 波(約 4km/s)の今の広がり。10 分たったら消す
            if (age < 600) {
                waveRing(cv, g, e.lat, e.lon, age * 7, u, CYAN.alpha(0.7 * vis));
                waveRing(cv, g, e.lat, e.lon, age * 4, u, RED.alpha(0.9 * vis));
            }
            cross(cv, p[0], p[1], 7 * u * zs, RED.alpha(vis));
        } else if (eq(u8, e.ty, "EQ")) {
            const r = @max(e.mag - 2, 0.6) * 2.2 * u * zs;
            // 1 時間以内は脈打つ
            if (age < 3600) {
                const ph = @mod(t * 0.8 + @as(f32, @floatFromInt(i)) * 0.37, 1);
                const rr = r * (1 + ph * 3);
                cv.rectBorder(p[0] - rr, p[1] - rr, rr * 2, rr * 2, rr, .{ .a = 0 }, col.alpha((1 - ph) * vis), 1.4 * u);
            }
            const fresh = std.math.clamp(1 - age / (7 * 86400), 0.25, 1);
            cv.rect(p[0] - r, p[1] - r, r * 2, r * 2, r, col.alpha(0.35 * fresh * vis));
            cv.rectBorder(p[0] - r, p[1] - r, r * 2, r * 2, r, .{ .a = 0 }, col.alpha(fresh * vis), 1 * u);
        } else if (eq(u8, e.ty, "TS")) {
            const r = 12 * u * zs * (1 + 0.15 * @sin(t * 5));
            cv.rectBorder(p[0] - r, p[1] - r, r * 2, r * 2, r, .{ .a = 0 }, col.alpha(vis), 2.5 * u);
            _ = cv.text(p[0], p[1] - r - 4 * u, 11 * u, col, e.note, .{ .bold = true, .alignment = .center });
        } else {
            // 印: 台風 ◎・火山 ▲・洪水 ≈・山火事 炎・干ばつ ☀
            const glyph: []const u8 = if (eq(u8, e.ty, "TC")) "◎" else if (eq(u8, e.ty, "VO")) "▲" else if (eq(u8, e.ty, "FL")) "≈" else if (eq(u8, e.ty, "WF")) "♨" else "☀";
            const sz = (if (e.lv > 0) @as(f32, 15) else 10) * u * @min(zs, 2);
            _ = cv.text(p[0], p[1] + sz * 0.35, sz, (if (eq(u8, e.ty, "TC")) CYAN else col).alpha(vis), glyph, .{ .bold = true, .alignment = .center });
        }
        // 選んだもの・警戒以上・現在地の近くの名前
        const near = if (here) |h| hazard.distKm(h[0], h[1], e.lat, e.lon) < 300 else false;
        if ((sel != null and sel.? == i) or near or (e.lv >= 1 and zoom >= 2) or (zoom >= 4 and !eq(u8, e.ty, "WF"))) {
            _ = cv.text(p[0] + 9 * u, p[1] - 6 * u, 10 * u, INK.alpha(0.85 * vis), e.name, .{ .max_w = 220 * u });
        }
    }
}

/// 現在地の印と、300km の輪(近くの災害を通知する範囲)
pub fn drawHere(cv: *gfx.Canvas, g: anytype, u: f32, t: f32) void {
    const h = here orelse return;
    const p = g.projDeg(h[0], h[1]);
    if (p[2] <= 0.02) return;
    waveRing(cv, g, h[0], h[1], 300, u * 0.5, CYAN.alpha(0.35));
    const r = 5 * u * (1 + 0.2 * @sin(t * 3));
    cv.rect(p[0] - r, p[1] - r, r * 2, r * 2, r, CYAN);
    cv.rectBorder(p[0] - r * 2, p[1] - r * 2, r * 4, r * 4, r * 2, .{ .a = 0 }, CYAN.alpha(0.8), 1.2 * u);
    _ = cv.text(p[0] + 12 * u, p[1] + 4 * u, 11 * u, CYAN, "現在地", .{ .bold = true });
}

fn cross(cv: *gfx.Canvas, x: f32, y: f32, s: f32, col: Color) void {
    cv.line(x - s, y - s, x + s, y + s, s * 0.35, col);
    cv.line(x - s, y + s, x + s, y - s, s * 0.35, col);
}

/// 地表の上の円(中心から km)を、地球儀に折れ線で
fn waveRing(cv: *gfx.Canvas, g: anytype, lat: f32, lon: f32, km: f32, u: f32, col: Color) void {
    const d = km / 6371;
    const la = std.math.degreesToRadians(lat);
    const lo = std.math.degreesToRadians(lon);
    var prev: ?[3]f32 = null;
    var k: usize = 0;
    while (k <= 64) : (k += 1) {
        const b = @as(f32, @floatFromInt(k)) / 64 * std.math.tau;
        const la2 = std.math.asin(@sin(la) * @cos(d) + @cos(la) * @sin(d) * @cos(b));
        const lo2 = lo + std.math.atan2(@sin(b) * @sin(d) * @cos(la), @cos(d) - @sin(la) * @sin(la2));
        const q = g.projDeg(std.math.radiansToDegrees(la2), std.math.radiansToDegrees(lo2));
        if (prev) |a| if (a[2] > 0.02 and q[2] > 0.02) cv.line(a[0], a[1], q[0], q[1], 2 * u, col);
        prev = q;
    }
}

pub const HitFn = fn (x: f32, y: f32, w: f32, h: f32, i: usize) void;

/// 左の一覧と上の帯(緊急地震速報・津波が出ている間)。area は地球儀の欄
pub fn drawPanel(cv: *gfx.Canvas, area: [4]f32, u: f32, t: f32, hit: HitFn) void {
    const now = std.time.timestamp();
    const eq = std.mem.eql;
    // 帯: 10 分以内の緊急地震速報、6 時間以内の津波(注意報以上)
    var by = area[1] + 34 * u;
    for (order[0..n_order]) |oi| {
        const e = &evs[oi];
        const age = now - e.t;
        const show = (eq(u8, e.ty, "EW") and age < 600) or (eq(u8, e.ty, "TS") and e.lv >= 1 and age < 6 * 3600);
        if (!show) continue;
        const blink = 0.6 + 0.4 * @sin(t * 8);
        const w = @min(area[2] * 0.7, 560 * u);
        const x = area[0] + (area[2] - w) / 2;
        cv.rect(x, by, w, 40 * u, 0, Color.hex(0x2a0000).alpha(0.92));
        cv.rect(x, by, 6 * u, 40 * u, 0, RED.alpha(blink));
        var lb: [200]u8 = undefined;
        const txt = if (eq(u8, e.ty, "EW"))
            std.fmt.bufPrint(&lb, "緊急地震速報 {s} · 予想最大震度 {s} · M{d:.1} · {d} 秒前", .{ e.name, e.note, e.mag, age }) catch ""
        else
            std.fmt.bufPrint(&lb, "{s} 発表中 · {s}", .{ e.note, e.name }) catch "";
        _ = cv.text(x + 16 * u, by + 26 * u, 15 * u, RED.lighten(0.3).alpha(blink), txt, .{ .bold = true, .max_w = w - 24 * u });
        hit(x, by, w, 40 * u, 1000 + oi);
        by += 46 * u;
    }

    // 一覧(新しい順)
    const lw = 250 * u;
    const r = [4]f32{ area[0], area[1] + 34 * u, lw, area[3] - 60 * u };
    list_rect = r;
    cv.rect(r[0], r[1], r[2], r[3], 0, Color.hex(0x0a0402).alpha(0.82));
    cv.rectBorder(r[0], r[1], r[2], r[3], 0, .{ .a = 0 }, AMBER.alpha(0.3), 1);
    var cnt: [3]usize = .{ 0, 0, 0 };
    for (evs) |e| cnt[@min(e.lv, 2)] += 1;
    var hb: [96]u8 = undefined;
    _ = cv.text(r[0] + 8 * u, r[1] + 16 * u, 12 * u, AMBER, std.fmt.bufPrint(&hb, "災害 {d} 件 · 危険 {d} · 警戒 {d}", .{ evs.len, cnt[2], cnt[1] }) catch "", .{ .bold = true });
    const oc = cv.clip;
    cv.setClip(r[0], r[1] + 24 * u, r[2], r[3] - 24 * u);
    defer cv.clip = oc;
    const rh = 34 * u;
    var y = r[1] + 24 * u - list_scroll;
    for (order[0..n_order]) |oi| {
        defer y += rh;
        if (y + rh < r[1] + 24 * u or y > r[1] + r[3]) continue;
        const e = &evs[oi];
        const col = levelColor(e.lv);
        if (sel != null and sel.? == oi) cv.rect(r[0] + 2, y, r[2] - 4, rh - 2, 0, AMBER.alpha(0.18));
        cv.rect(r[0] + 6 * u, y + 6 * u, 4 * u, rh - 14 * u, 0, col);
        var lb: [128]u8 = undefined;
        const head = if (eq(u8, e.ty, "EQ") and e.note.len > 0 and eq(u8, e.src, "気象庁"))
            std.fmt.bufPrint(&lb, "地震 震度{s} M{d:.1}", .{ e.note, e.mag }) catch ""
        else if (eq(u8, e.ty, "EQ"))
            std.fmt.bufPrint(&lb, "地震 M{d:.1}", .{e.mag}) catch ""
        else
            hazard.typeName(e.ty);
        _ = cv.text(r[0] + 16 * u, y + 14 * u, 11 * u, col.lighten(0.2), head, .{ .bold = true });
        var ab: [32]u8 = undefined;
        _ = cv.text(r[0] + r[2] - 8 * u, y + 14 * u, 9.5 * u, DIM, ago(&ab, now - e.t), .{ .alignment = .right });
        if (here) |hh| {
            // 現在地からの距離(右に。近いものは水色)
            const d = hazard.distKm(hh[0], hh[1], e.lat, e.lon);
            var db: [24]u8 = undefined;
            const dw = 58 * u;
            _ = cv.text(r[0] + r[2] - 8 * u, y + 28 * u, 9.5 * u, if (d < 300) CYAN else DIM, std.fmt.bufPrint(&db, "{d:.0}km", .{d}) catch "", .{ .alignment = .right });
            _ = cv.text(r[0] + 16 * u, y + 28 * u, 10 * u, INK.alpha(0.8), e.name, .{ .max_w = r[2] - 24 * u - dw });
        } else _ = cv.text(r[0] + 16 * u, y + 28 * u, 10 * u, INK.alpha(0.8), e.name, .{ .max_w = r[2] - 24 * u });
        hit(r[0], @max(y, r[1] + 24 * u), r[2], rh, 1000 + oi);
    }
    list_max = @max(@as(f32, @floatFromInt(n_order)) * rh - (r[3] - 24 * u), 0);
    cv.clip = oc;
    _ = cv.text(r[0], r[1] + r[3] + 12 * u, 9 * u, DIM, "P2P地震情報(気象庁) · USGS · GDACS · NASA EONET", .{});
}

fn ago(b: []u8, s: i64) []const u8 {
    if (s < 60) return std.fmt.bufPrint(b, "{d} 秒前", .{@max(s, 0)}) catch "";
    if (s < 3600) return std.fmt.bufPrint(b, "{d} 分前", .{@divTrunc(s, 60)}) catch "";
    if (s < 86400) return std.fmt.bufPrint(b, "{d} 時間前", .{@divTrunc(s, 3600)}) catch "";
    return std.fmt.bufPrint(b, "{d} 日前", .{@divTrunc(s, 86400)}) catch "";
}

/// 一覧・帯を押した: そこへ地球儀を向ける
pub fn click(idx: usize) void {
    if (idx < 1000 or idx - 1000 >= evs.len) return;
    sel = idx - 1000;
    const e = evs[sel.?];
    focus = .{ e.lat, e.lon, 4 };
}

/// 一覧の上のホイール。使ったら true
pub fn scroll(x: f32, y: f32, amt: f32) bool {
    if (x < list_rect[0] or y < list_rect[1] or x > list_rect[0] + list_rect[2] or y > list_rect[1] + list_rect[3]) return false;
    list_scroll = std.math.clamp(list_scroll + amt * 4, 0, list_max);
    return true;
}
