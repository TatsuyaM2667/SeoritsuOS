// オペレーションスペースの「航空」「船舶」の地図: ame-track(src/cmd/ame-track.zig)を動かして位置を受け取り、地球儀に描く。
// 受け取るのは数分〜10 秒ごとなので、その間は向きと速さで今の位置を推し量って動かす(track.advance)。
// この地図を出している間だけ ame-track を動かす(ニュースの地図に戻す・ワークスペースを離れると止める)。
const std = @import("std");
const c = @import("../c.zig");
const gfx = @import("../gfx/gfx.zig");
const anim = @import("../gfx/anim.zig");
const sys = @import("../platform/sys.zig");
const track = @import("ame_lib").track;
const App = @import("../core/app.zig").App;
const Color = anim.Color;

pub const Mode = enum { news, air, sea };
pub var mode: Mode = .news;

const P = struct { lat: f32, lon: f32, trk: f32, spd: f32 };
const Name = struct {
    b: [24]u8 = undefined,
    n: u8 = 0,
    fn get(s: *const Name) []const u8 {
        return s.b[0..s.n];
    }
};

var air: [12000]P = undefined;
var air_nm: [12000]Name = undefined;
var n_air: usize = 0;
var air_t: i64 = 0;
var near: [1500]P = undefined;
var near_nm: [1500]Name = undefined;
var n_near: usize = 0;
var near_t: i64 = 0;
var sea: [6000]P = undefined;
var sea_ty: [6000]u8 = undefined;
var sea_nm: [6000]Name = undefined;
var n_sea: usize = 0;
var sea_t: i64 = 0;
/// 受け取った時刻の、この画面の時計(推し量りの基準。受け取った時刻 t は数秒ずれることがある)
var air_rx: i64 = 0;
var near_rx: i64 = 0;
var sea_rx: i64 = 0;

var fd: c_int = -1;
var pid: c_int = 0;
/// 世界の全機の行は 200KB ほど
var buf: [1024 * 1024]u8 = undefined;
var blen: usize = 0;
var view_written: [3]f32 = .{ 999, 999, 0 };

/// 地図を切り替える(同じものなら何もしない)
pub fn setMode(app: *App, m: Mode) void {
    if (m == mode and (m == .news or fd >= 0)) return;
    stop(app);
    mode = m;
    n_air = 0;
    n_near = 0;
    n_sea = 0;
    if (m == .news) return;
    const f = sys.spawnReader(&.{ "ame-track", if (m == .air) "air" else "sea" }, &pid) orelse return;
    fd = f;
    app.loop.add(fd, c.EPOLLIN | c.EPOLLHUP, app, onRead) catch {
        _ = c.close(fd);
        fd = -1;
    };
}

/// ame-track を止める(ame-shell は SIGCHLD を無視しているので子は自動で片付く)
pub fn stop(app: *App) void {
    if (fd >= 0) {
        app.loop.remove(fd);
        _ = c.close(fd);
        fd = -1;
    }
    if (pid > 0) _ = c.kill(pid, c.SIGTERM);
    pid = 0;
    blen = 0;
}

/// 見ている場所を ame-track へ(ファイルで。変わったときだけ)
pub fn setView(lat: f32, lon: f32, zoom: f32) void {
    if (mode != .air) return;
    const v = [3]f32{ @round(lat * 4) / 4, @round(lon * 4) / 4, @round(zoom * 2) / 2 };
    if (std.mem.eql(f32, &v, &view_written)) return;
    view_written = v;
    const rd = std.posix.getenv("XDG_RUNTIME_DIR") orelse return;
    var pb: [512]u8 = undefined;
    const p = std.fmt.bufPrint(&pb, "{s}/ame-track.view", .{rd}) catch return;
    var lb: [64]u8 = undefined;
    const s = std.fmt.bufPrint(&lb, "{d:.2} {d:.2} {d:.1}\n", .{ v[0], v[1], v[2] }) catch return;
    std.fs.cwd().writeFile(.{ .sub_path = p, .data = s }) catch {};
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
        handle(app, buf[0..e]);
        std.mem.copyForwards(u8, buf[0 .. blen - e - 1], buf[e + 1 .. blen]);
        blen -= e + 1;
    }
    if (blen == buf.len) blen = 0;
}

const Line = struct { k: []const u8 = "", src: []const u8 = "", t: i64 = 0, p: []const f32 = &.{}, ty: []const u8 = &.{}, nm: []const []const u8 = &.{} };

fn handle(app: *App, line: []const u8) void {
    var ar = std.heap.ArenaAllocator.init(app.alloc);
    defer ar.deinit();
    const v = std.json.parseFromSliceLeaky(Line, ar.allocator(), line, .{ .ignore_unknown_fields = true }) catch return;
    const now = std.time.timestamp();
    const eq = std.mem.eql;
    if (eq(u8, v.k, "air")) {
        n_air = fill(&air, v.p);
        names(&air_nm, v.nm, n_air);
        air_t = v.t;
        air_rx = now;
    } else if (eq(u8, v.k, "near")) {
        n_near = fill(&near, v.p);
        names(&near_nm, v.nm, n_near);
        near_t = v.t;
        near_rx = now;
    } else if (eq(u8, v.k, "sea")) {
        n_sea = fill(&sea, v.p);
        names(&sea_nm, v.nm, n_sea);
        for (0..n_sea) |i| sea_ty[i] = if (i < v.ty.len) v.ty[i] else 0;
        sea_t = v.t;
        sea_rx = now;
    }
}

fn fill(dst: []P, p: []const f32) usize {
    const n = @min(p.len / 4, dst.len);
    for (0..n) |i| dst[i] = .{ .lat = p[i * 4], .lon = p[i * 4 + 1], .trk = p[i * 4 + 2], .spd = p[i * 4 + 3] };
    return n;
}

fn names(dst: []Name, src: []const []const u8, n: usize) void {
    for (0..n) |i| {
        const s = if (i < src.len) src[i] else "";
        const l = @min(s.len, dst[i].b.len);
        @memcpy(dst[i].b[0..l], s[0..l]);
        dst[i].n = @intCast(l);
    }
}

// ---------------- 描く ----------------

/// 地図の色(ニュースは琥珀、航空は夜の管制画面の青、船舶は海図の青緑)
pub fn landColor() Color {
    return landColorOf(mode);
}
pub fn landColorOf(m: Mode) Color {
    return switch (m) {
        .news => Color.hex(0xe0b85a), // 朱鏡の金
        .air => Color.hex(0x4f8fd0),
        .sea => Color.hex(0x3fb8a8),
    };
}
pub fn seaColor() Color {
    return switch (mode) {
        .news => Color.hex(0x120c0c), // 朱鏡の水面
        .air => Color.hex(0x050b18),
        .sea => Color.hex(0x03141a),
    };
}

const AIR = Color.hex(0xffd23a);
const NEAR = Color.hex(0xfff2a0);
/// 船の分類(track.shipClass)ごとの色: その他・貨物・タンカー・旅客・漁船・タグ / 作業船・高速船 / 遊覧
const ship_col = [_]Color{ Color.hex(0x9aa6b2), Color.hex(0x3dd68c), Color.hex(0xff5a5a), Color.hex(0x5aa8ff), Color.hex(0xffa040), Color.hex(0x48d8ff), Color.hex(0xff4fd8) };
pub fn shipColor(i: usize) Color {
    return ship_col[@min(i, ship_col.len - 1)];
}
pub const ship_label = [_][]const u8{ "その他", "貨物", "タンカー", "旅客", "漁船", "作業船", "高速・遊覧" };

/// 進む向きの画面上の単位ベクトル(少し先の点を写して決める)
fn dir(g: anytype, lat: f32, lon: f32, trk: f32, p: [3]f32) [2]f32 {
    const r = std.math.degreesToRadians(trk);
    const cl = @max(@cos(std.math.degreesToRadians(lat)), 0.05);
    const q = g.projDeg(lat + @cos(r) * 0.2, lon + @sin(r) * 0.2 / cl);
    const dx = q[0] - p[0];
    const dy = q[1] - p[1];
    const l = @sqrt(dx * dx + dy * dy);
    return if (l < 1e-4) .{ 0, -1 } else .{ dx / l, dy / l };
}

fn plane(cv: *gfx.Canvas, x: f32, y: f32, d: [2]f32, s: f32, col: Color) void {
    // 胴体(後ろ→鼻先)と主翼(鼻先から 4 割の所で直角に)
    cv.line(x - d[0] * s, y - d[1] * s, x + d[0] * s, y + d[1] * s, s * 0.45, col);
    const wx = x + d[0] * s * 0.2;
    const wy = y + d[1] * s * 0.2;
    cv.line(wx - d[1] * s * 0.85, wy + d[0] * s * 0.85, wx + d[1] * s * 0.85, wy - d[0] * s * 0.85, s * 0.35, col);
}

/// 地球儀の上に描く。g は ops の Globe(projDeg を持つ)、zoom は倍率。描いた数を返す
pub fn draw(cv: *gfx.Canvas, g: anytype, u: f32, zoom: f32) usize {
    const now = std.time.timestamp();
    const zs = @sqrt(zoom);
    var shown: usize = 0;
    switch (mode) {
        .news => return 0,
        .air => {
            const dt: f32 = @floatFromInt(now - air_rx + @max(air_rx - air_t, 0));
            const s = 2.2 * u * zs;
            var labels: usize = 0;
            for (air[0..n_air], 0..) |a, i| {
                // 近くの細かい表にある辺りは、そちらで描く(二重にしない)
                const pos = track.advance(.{ .lat = a.lat, .lon = a.lon, .trk = a.trk, .spd = a.spd }, dt);
                const p = g.projDeg(pos[0], pos[1]);
                if (p[2] <= 0.02) continue;
                if (n_near > 0 and nearCovers(pos[0], pos[1])) continue;
                plane(cv, p[0], p[1], dir(g, pos[0], pos[1], a.trk, p), s, AIR.alpha(0.35 + 0.6 * p[2]));
                shown += 1;
                if (zoom >= 4 and labels < 150 and air_nm[i].n > 0) {
                    _ = cv.text(p[0] + s * 1.4, p[1] - s * 0.5, 9 * u, AIR.alpha(0.7), air_nm[i].get(), .{});
                    labels += 1;
                }
            }
            const dn: f32 = @floatFromInt(now - near_rx + @max(near_rx - near_t, 0));
            for (near[0..n_near], 0..) |a, i| {
                const pos = track.advance(.{ .lat = a.lat, .lon = a.lon, .trk = a.trk, .spd = a.spd }, dn);
                const p = g.projDeg(pos[0], pos[1]);
                if (p[2] <= 0.02) continue;
                plane(cv, p[0], p[1], dir(g, pos[0], pos[1], a.trk, p), s * 1.25, NEAR.alpha(0.5 + 0.5 * p[2]));
                shown += 1;
                // 寄ったら便名
                if (zoom >= 3 and labels < 120 and near_nm[i].n > 0) {
                    _ = cv.text(p[0] + s * 1.6, p[1] - s * 0.6, 9.5 * u, NEAR.alpha(0.85), near_nm[i].get(), .{});
                    labels += 1;
                }
            }
        },
        .sea => {
            const dt: f32 = @floatFromInt(now - sea_rx + @max(sea_rx - sea_t, 0));
            const s = 1.8 * u * zs;
            var labels: usize = 0;
            for (sea[0..n_sea], 0..) |a, i| {
                const pos = track.advance(.{ .lat = a.lat, .lon = a.lon, .trk = a.trk, .spd = a.spd }, dt);
                const p = g.projDeg(pos[0], pos[1]);
                if (p[2] <= 0.02) continue;
                const col = ship_col[@min(sea_ty[i], ship_col.len - 1)].alpha(0.45 + 0.55 * p[2]);
                // 止まっている船は点、動いている船は向きの線つき
                cv.rect(p[0] - s * 0.6, p[1] - s * 0.6, s * 1.2, s * 1.2, s * 0.6, col);
                if (a.spd > 0.5) {
                    const d = dir(g, pos[0], pos[1], a.trk, p);
                    cv.line(p[0], p[1], p[0] + d[0] * s * 2.6, p[1] + d[1] * s * 2.6, s * 0.5, col);
                }
                shown += 1;
                if (zoom >= 5 and labels < 120 and sea_nm[i].n > 0) {
                    _ = cv.text(p[0] + s * 1.8, p[1] - s * 0.4, 9 * u, col, sea_nm[i].get(), .{});
                    labels += 1;
                }
            }
        },
    }
    return shown;
}

/// 近くの細かい表の範囲(受け取った機体の外接箱)に入っているか
fn nearCovers(lat: f32, lon: f32) bool {
    const S = struct {
        var t: i64 = -1;
        var box: [4]f32 = .{ 0, 0, 0, 0 };
    };
    if (S.t != near_rx) {
        S.t = near_rx;
        S.box = .{ 90, -90, 180, -180 };
        for (near[0..n_near]) |a| {
            S.box[0] = @min(S.box[0], a.lat);
            S.box[1] = @max(S.box[1], a.lat);
            S.box[2] = @min(S.box[2], a.lon);
            S.box[3] = @max(S.box[3], a.lon);
        }
    }
    return lat >= S.box[0] and lat <= S.box[1] and lon >= S.box[2] and lon <= S.box[3];
}

/// 下の説明の 1 行
pub fn caption(b: []u8) []const u8 {
    const now = std.time.timestamp();
    return switch (mode) {
        .news => "",
        .air => std.fmt.bufPrint(b, "航空 {d} 機 · OpenSky(世界・{d} 分前){s}", .{ n_air, @divTrunc(now - air_t, 60), if (n_near > 0) " + adsb.lol(見ている辺り・10 秒ごと。寄ると便名)" else " · 寄ると近くを 10 秒ごとに" }) catch "",
        .sea => std.fmt.bufPrint(b, "船舶 {d} 隻 · Digitraffic の AIS(バルト海・1 分ごと)· 寄ると船名", .{n_sea}) catch "",
    };
}

pub fn waiting() bool {
    return switch (mode) {
        .news => false,
        .air => n_air == 0 and n_near == 0,
        .sea => n_sea == 0,
    };
}
