// オペレーションスペースの「都市」: PLATEAU(国土交通省の 3D 都市モデル)の建物を立ち上げた街の 3D 地図に、
// 今動いているもの(都営の電車・バス、航空機、天気、国道の交通量)を光の点で重ねる。全国の PLATEAU の都市から選べる。
// 集めるのは ame-city(この画面の間だけ動かす)。実データの無いもの(都営以外の電車・車・人)は、
// 線路・道路(OpenStreetMap)の上に、時刻と交通量(JARTIC)から数を推し量って動かし、「推定」と書く。
// 建物・道・点は 3D で FBO に描き、cv.image で作戦空間の画面に貼る。
const std = @import("std");
const c = @import("../c.zig");
const gfx = @import("../gfx/gfx.zig");
const anim = @import("../gfx/anim.zig");
const Color = anim.Color;
const sys = @import("../platform/sys.zig");
const plateau = @import("ame_lib").plateau;
const citydata = @import("ame_lib").citydata;
const icons = @import("../gfx/icons.zig");
const App = @import("../core/app.zig").App;
const surface = @import("../core/surface.zig");
const hz = @import("opshazard.zig");

pub var on: bool = false;

const ACC = Color.hex(0xff8a3c);
const RED = Color.hex(0xff3b28);
const INK = Color.hex(0xf7efe8);
const DIM = Color.hex(0xa08b80);
const AMBER = Color.hex(0xffb340);
const ORANGE = Color.hex(0xff6a1f);

// ---------------------------------------------------------------------------
// 都市の一覧(tools/platcities.zig が作る。番号・県・都市・緯度・経度)
// ---------------------------------------------------------------------------

pub const City = struct { code: []const u8, pref: []const u8, name: []const u8, lat: f64, lon: f64 };
const TSV = @embedFile("plateau_cities.tsv");
pub var cities: [400]City = undefined;
pub var n_cities: usize = 0;
var city_sel: usize = 0;
/// 現在地からいちばん近い都市を選んだ(または自分で選んだ)。一度だけ自動で選ぶ
var auto_done = false;

pub fn loadCities() void {
    if (n_cities > 0) return;
    var it = std.mem.tokenizeScalar(u8, TSV, '\n');
    while (it.next()) |l| {
        if (n_cities == cities.len) break;
        var f = std.mem.splitScalar(u8, l, '\t');
        const code = f.next() orelse continue;
        const pref = f.next() orelse continue;
        const name = f.next() orelse continue;
        const la = std.fmt.parseFloat(f64, f.next() orelse continue) catch continue;
        const lo = std.fmt.parseFloat(f64, f.next() orelse continue) catch continue;
        cities[n_cities] = .{ .code = code, .pref = pref, .name = name, .lat = la, .lon = lo };
        if (std.mem.eql(u8, code, "13101")) city_sel = n_cities;
        n_cities += 1;
    }
}

// ---------------------------------------------------------------------------
// ame-city の行を受け取る
// ---------------------------------------------------------------------------

var fd: c_int = -1;
var pid: c_int = 0;
var buf: [1024 * 1024]u8 = undefined;
var blen: usize = 0;

/// 地図の原点(都市を選んだ所)。x = 東、z = −北(m)
var lat0: f64 = 35.6812;
var lon0: f64 = 139.7671;
var kx0: f64 = 90_000;

fn toXZ(lat: f64, lon: f64) [2]f32 {
    return .{ @floatCast((lon - lon0) * kx0), @floatCast(-(lat - lat0) * plateau.M_PER_DEG_LAT) };
}

pub fn setOn(app: *App, v: bool) void {
    if (v == on) return;
    on = v;
    if (v) {
        loadCities();
        if (!auto_done and hz.here != null) return goHere(app);
        start(app);
    } else {
        stop(app);
        freeAll();
    }
}

fn start(app: *App) void {
    stop(app);
    kx0 = plateau.mPerDegLon(lat0);
    var a: [32:0]u8 = undefined;
    var b: [32:0]u8 = undefined;
    const sa = std.fmt.bufPrintZ(&a, "{d:.5}", .{lat0}) catch return;
    const sb = std.fmt.bufPrintZ(&b, "{d:.5}", .{lon0}) catch return;
    var pc: [64:0]u8 = undefined;
    var nc: [96:0]u8 = undefined;
    const pz = std.fmt.bufPrintZ(&pc, "{s}", .{if (n_cities > 0) cities[city_sel].pref else ""}) catch return;
    const nz = std.fmt.bufPrintZ(&nc, "{s}", .{if (n_cities > 0) cities[city_sel].name else ""}) catch return;
    writeView(lat0, lon0);
    const f = sys.spawnReader(&.{ "ame-city", sa.ptr, sb.ptr, pz.ptr, nz.ptr }, &pid) orelse return;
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

var view_written: [2]f32 = .{ 0, 0 };
fn writeView(lat: f64, lon: f64) void {
    const rd = std.posix.getenv("XDG_RUNTIME_DIR") orelse return;
    var pb: [512]u8 = undefined;
    const p = std.fmt.bufPrint(&pb, "{s}/ame-city.view", .{rd}) catch return;
    var lb: [64]u8 = undefined;
    const s = std.fmt.bufPrint(&lb, "{d:.6} {d:.6}\n", .{ lat, lon }) catch return;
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

// 動くもの(実データ)
const Mover = struct { a: [2]f32, b: [2]f32, label: [24]u8 = .{0} ** 24, ln: u8 = 0, line: u8 = 0, delay: i32 = 0 };
var trains: [256]Mover = undefined;
var n_trains: usize = 0;
var buses: [512]Mover = undefined;
var n_buses: usize = 0;
var movers_t: f32 = 0;
const Plane = struct { p: [2]f32, alt: f32, trk: f32, spd: f32, cs: [10]u8 = .{0} ** 10, cn: u8 = 0 };
var planes: [256]Plane = undefined;
var n_planes: usize = 0;
var planes_t: f32 = 0;
const Obs = struct { p: [2]f32, v: f32 };
var obs: [256]Obs = undefined;
var n_obs: usize = 0;
var traffic_at: [16]u8 = .{0} ** 16;
const Wx = struct { temp: f32 = 0, rain: f32 = 0, cloud: f32 = 0, day: bool = true, code: f32 = 0, wind: f32 = 0, wdir: f32 = 0, ok: bool = false };
var wx: Wx = .{};
var last_t: f32 = 0;

// 名前のある建物・施設、川、ロゴ(OpenStreetMap。ロゴは会社・施設のサイトのアイコン)
const NO_LOGO: u16 = 0xffff;
const Place = struct { p: [2]f32, name: [48]u8 = .{0} ** 48, n: u8 = 0, kind: [24]u8 = .{0} ** 24, kn: u8 = 0, logo: u16 = NO_LOGO };
var places: [800]Place = undefined;
var n_places: usize = 0;
const River = struct { p: [2]f32, name: [36]u8 = .{0} ** 36, n: u8 = 0 };
var rivers: [96]River = undefined;
var n_rivers: usize = 0;
const Logo = struct { dom: [48]u8 = .{0} ** 48, dn: u8 = 0, path: [255]u8 = .{0} ** 255, pn: u8 = 0, tex: c.GLuint = 0, failed: bool = false };
var logos: [192]Logo = [_]Logo{.{}} ** 192;
var n_logos: usize = 0;

/// ドメインのロゴの番号(無ければ作る。PNG は ame-city の "logo" の行で届く)
fn logoFor(dom: []const u8) u16 {
    if (dom.len == 0 or dom.len > 48) return NO_LOGO;
    for (logos[0..n_logos], 0..) |*l, i| if (std.mem.eql(u8, l.dom[0..l.dn], dom)) return @intCast(i);
    if (n_logos == logos.len) return NO_LOGO;
    logos[n_logos] = .{};
    logos[n_logos].dn = setLabel(&logos[n_logos].dom, dom);
    n_logos += 1;
    return @intCast(n_logos - 1);
}

/// ロゴのテクスチャ(1 コマに 2 つまで読み込む。読めなければ 0)
var logo_loads: u8 = 0;
fn logoTex(i: u16) c.GLuint {
    if (i == NO_LOGO) return 0;
    const l = &logos[i];
    if (l.tex != 0 or l.failed or l.pn == 0) return l.tex;
    if (logo_loads >= 2) return 0;
    logo_loads += 1;
    var pb: [260]u8 = undefined;
    const p = std.fmt.bufPrintZ(&pb, "{s}", .{l.path[0..l.pn]}) catch return 0;
    const px = icons.decode(p, 64, 64, false) orelse {
        l.failed = true;
        return 0;
    };
    defer std.c.free(px);
    l.tex = gfx.uploadImage(px, 64, 64);
    return l.tex;
}

// その都市の事件・事故・火事(Google ニュース)。押すとそこへ飛んで再現する
const NewsKind = enum { fire, accident, crime };
const NewsItem = struct { title: [180]u8 = .{0} ** 180, tn: u8 = 0, src: [48]u8 = .{0} ** 48, sn: u8 = 0, place: [48]u8 = .{0} ** 48, pn: u8 = 0, t: i64 = 0, loc: bool = false, p: [2]f32 = .{ 0, 0 }, kind: NewsKind = .crime };
var news: [20]NewsItem = undefined;
var n_news: usize = 0;
/// 再現しているニュースの番号と、始めた時刻
var sim: ?usize = null;
var sim_t0: f32 = 0;

// その地方の鉄道の運行情報(Yahoo!路線情報)
const Delay = struct { line: [64]u8 = .{0} ** 64, ln: u8 = 0, status: [24]u8 = .{0} ** 24, sn: u8 = 0, text: [120]u8 = .{0} ** 120, tn: u8 = 0 };
var delays: [24]Delay = undefined;
var n_delays: usize = 0;

// ライブカメラ(YouTube の生配信)。選んだ 1 つを作戦室の動画で流し、ほかは縮小画像
const Cam = struct { id: [12]u8 = .{0} ** 12, title: [150]u8 = .{0} ** 150, tn: u8 = 0, stream: [2048]u8 = undefined, sn: u16 = 0, thumb: [300]u8 = undefined, thn: u16 = 0, tex: c.GLuint = 0, failed: bool = false };
var cams: [4]Cam = undefined;
var n_cams: usize = 0;
var cam_sel: usize = 0;

fn setLong(dst: []u8, s: []const u8) usize {
    const n = @min(s.len, dst.len);
    @memcpy(dst[0..n], s[0..n]);
    return n;
}

/// 作戦室の動画が流す URL(選んだカメラ。流せなかったものは飛ばす)
pub fn camStream() []const u8 {
    if (panel < 0.02) return ""; // 欄を隠している間は映像も止める
    if (cam_sel >= n_cams) return "";
    const cm = &cams[cam_sel];
    return if (cm.failed) "" else cm.stream[0..cm.sn];
}

pub fn camFailed() void {
    if (cam_sel >= n_cams) return;
    cams[cam_sel].failed = true;
    // 次の流せるものへ
    for (0..n_cams) |k| {
        const i = (cam_sel + 1 + k) % n_cams;
        if (!cams[i].failed) {
            cam_sel = i;
            return;
        }
    }
}

fn camTex(cm: *Cam) c.GLuint {
    if (cm.tex != 0 or cm.thn == 0) return cm.tex;
    var pb: [310]u8 = undefined;
    const p = std.fmt.bufPrintZ(&pb, "{s}", .{cm.thumb[0..cm.thn]}) catch return 0;
    const px = icons.decode(p, 320, 180, true) orelse {
        cm.thn = 0;
        return 0;
    };
    defer std.c.free(px);
    cm.tex = gfx.uploadImage(px, 320, 180);
    return cm.tex;
}

fn setLabel(dst: []u8, s: []const u8) u8 {
    var n = @min(s.len, dst.len);
    // UTF-8 の途中で切らない
    while (n > 0 and n < s.len and (s[n] & 0xc0) == 0x80) n -= 1;
    @memcpy(dst[0..n], s[0..n]);
    return @intCast(n);
}

const LINES = [_]struct { []const u8, u32 }{ .{ "Asakusa", 0xff535f }, .{ "Mita", 0x0079c2 }, .{ "Shinjuku", 0x6cbb5a }, .{ "Oedo", 0xb6007a }, .{ "Arakawa", 0x00a650 }, .{ "NipporiToneri", 0xff80c0 } };

fn handle(app: *App, line: []const u8) void {
    _ = app;
    var ar = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const o = std.json.ParseOptions{ .ignore_unknown_fields = true };
    const K = struct { k: []const u8 = "" };
    const k = (std.json.parseFromSliceLeaky(K, a, line, o) catch return).k;
    const eq = std.mem.eql;
    if (eq(u8, k, "bldg")) {
        const B = struct { m: u32, path: []const u8 };
        const v = std.json.parseFromSliceLeaky(B, a, line, o) catch return;
        queueMesh(v.m, v.path);
    } else if (eq(u8, k, "net")) {
        const D = struct { st: []const std.json.Value = &.{}, pl: []const std.json.Value = &.{}, rv: []const std.json.Value = &.{} };
        const N = struct { path: []const u8, d: D = .{} };
        const v = std.json.parseFromSliceLeaky(N, a, line, o) catch return;
        loadNet(v.path);
        n_stations = 0;
        for (v.d.st) |s| {
            if (s != .array or s.array.items.len < 4 or s.array.items[2] != .string) continue;
            const nm = s.array.items[2].string;
            // 同じ名前の駅(出入口・路線・会社ごと)は 1 つにまとめ、会社を足していく
            const st: *Station = for (stations[0..n_stations]) |*e| {
                if (eq(u8, e.name[0..e.n], nm[0..@min(nm.len, e.name.len)])) break e;
            } else blk: {
                if (n_stations == stations.len) break;
                stations[n_stations] = .{ .p = toXZ(num(s.array.items[0]), num(s.array.items[1])) };
                stations[n_stations].n = setLabel(&stations[n_stations].name, nm);
                n_stations += 1;
                break :blk &stations[n_stations - 1];
            };
            if (s.array.items[3] != .string) continue;
            var it = std.mem.splitScalar(u8, s.array.items[3].string, 0x3b);
            while (it.next()) |opn| if (citydata.opOf(opn)) |op| {
                const oi: u8 = @intCast((@intFromPtr(op) - @intFromPtr(&citydata.ops[0])) / @sizeOf(citydata.Op));
                if (std.mem.indexOfScalar(u8, &st.ops, oi) != null) continue;
                if (std.mem.indexOfScalar(u8, &st.ops, 255)) |free| st.ops[free] = oi;
                _ = logoFor(op.site);
            };
        }
        n_places = 0;
        for (v.d.pl) |s| {
            if (n_places == places.len) break;
            if (s != .array or s.array.items.len < 5 or s.array.items[2] != .string or s.array.items[3] != .string or s.array.items[4] != .string) continue;
            var pl = Place{ .p = toXZ(num(s.array.items[0]), num(s.array.items[1])) };
            pl.n = setLabel(&pl.name, s.array.items[2].string);
            pl.kn = setLabel(&pl.kind, s.array.items[3].string);
            pl.logo = logoFor(s.array.items[4].string);
            places[n_places] = pl;
            n_places += 1;
        }
        n_rivers = 0;
        for (v.d.rv) |s| {
            if (n_rivers == rivers.len) break;
            if (s != .array or s.array.items.len < 3 or s.array.items[0] != .string) continue;
            var rv = River{ .p = toXZ(num(s.array.items[1]), num(s.array.items[2])) };
            rv.n = setLabel(&rv.name, s.array.items[0].string);
            rivers[n_rivers] = rv;
            n_rivers += 1;
        }
        spawnPeople();
    } else if (eq(u8, k, "logo")) {
        const L = struct { d: []const u8, path: []const u8 };
        const v = std.json.parseFromSliceLeaky(L, a, line, o) catch return;
        const i = logoFor(v.d);
        if (i != NO_LOGO) logos[i].pn = setLabel(&logos[i].path, v.path);
    } else if (eq(u8, k, "news")) {
        const T = struct { n: []const struct { title: []const u8 = "", src: []const u8 = "", t: i64 = 0, kind: []const u8 = "", lat: f64 = 0, lon: f64 = 0, loc: bool = false, place: []const u8 = "" } };
        const v = std.json.parseFromSliceLeaky(T, a, line, o) catch return;
        const keep = if (sim) |s| news[s] else null;
        sim = null;
        n_news = 0;
        for (v.n) |x| {
            if (n_news == news.len) break;
            var nw = NewsItem{ .t = x.t, .loc = x.loc, .p = if (x.loc) toXZ(x.lat, x.lon) else .{ 0, 0 }, .kind = if (eq(u8, x.kind, "火災")) .fire else if (eq(u8, x.kind, "事故")) .accident else .crime };
            nw.tn = setLabel(&nw.title, x.title);
            nw.sn = setLabel(&nw.src, x.src);
            nw.pn = setLabel(&nw.place, x.place);
            // 再現している最中のものは、取り直しても続ける
            if (keep) |kp| if (eq(u8, kp.title[0..kp.tn], nw.title[0..nw.tn])) {
                sim = n_news;
            };
            news[n_news] = nw;
            n_news += 1;
        }
    } else if (eq(u8, k, "delay")) {
        const T = struct { d: []const struct { line: []const u8 = "", status: []const u8 = "", text: []const u8 = "" } };
        const v = std.json.parseFromSliceLeaky(T, a, line, o) catch return;
        n_delays = 0;
        for (v.d) |x| {
            if (n_delays == delays.len) break;
            var d = Delay{};
            d.ln = setLabel(&d.line, x.line);
            d.sn = setLabel(&d.status, x.status);
            d.tn = setLabel(&d.text, x.text);
            delays[n_delays] = d;
            n_delays += 1;
        }
    } else if (eq(u8, k, "cam")) {
        const T = struct { v: u32 = 0, c: []const struct { id: []const u8 = "", title: []const u8 = "", stream: []const u8 = "", thumb: []const u8 = "" } };
        const v = std.json.parseFromSliceLeaky(T, a, line, o) catch return;
        const was = if (cam_sel < n_cams) cams[cam_sel].id else [_]u8{0} ** 12;
        for (cams[0..n_cams]) |*cm| if (cm.tex != 0) {
            c.glDeleteTextures(1, &cm.tex);
            cm.tex = 0;
        };
        n_cams = 0;
        for (v.c) |x| {
            if (n_cams == cams.len) break;
            var cm = Cam{};
            _ = setLabel(&cm.id, x.id);
            cm.tn = setLabel(&cm.title, x.title);
            cm.sn = @intCast(setLong(&cm.stream, x.stream));
            cm.thn = @intCast(setLong(&cm.thumb, x.thumb));
            cams[n_cams] = cm;
            if (eq(u8, &cm.id, &was)) cam_sel = n_cams;
            n_cams += 1;
        }
        if (cam_sel >= n_cams) cam_sel = 0;
    } else if (eq(u8, k, "train")) {
        const T = struct { tr: []const struct { id: []const u8 = "", line: []const u8 = "", a: [2]f64, b: [2]f64, dl: i64 = 0, to: []const u8 = "" } };
        const v = std.json.parseFromSliceLeaky(T, a, line, o) catch return;
        n_trains = 0;
        for (v.tr) |t| {
            if (n_trains == trains.len) break;
            var m = Mover{ .a = toXZ(t.a[0], t.a[1]), .b = toXZ(t.b[0], t.b[1]), .delay = @intCast(std.math.clamp(t.dl, 0, 99999)) };
            m.ln = setLabel(&m.label, t.to);
            for (LINES, 0..) |L, i| if (eq(u8, L[0], t.line)) {
                m.line = @intCast(i);
            };
            trains[n_trains] = m;
            n_trains += 1;
        }
        movers_t = last_t;
    } else if (eq(u8, k, "bus")) {
        const T = struct { bs: []const struct { r: []const u8 = "", a: [2]f64, b: [2]f64 } };
        const v = std.json.parseFromSliceLeaky(T, a, line, o) catch return;
        n_buses = 0;
        for (v.bs) |t| {
            if (n_buses == buses.len) break;
            var m = Mover{ .a = toXZ(t.a[0], t.a[1]), .b = toXZ(t.b[0], t.b[1]) };
            m.ln = setLabel(&m.label, t.r);
            buses[n_buses] = m;
            n_buses += 1;
        }
        movers_t = last_t;
    } else if (eq(u8, k, "air")) {
        const T = struct { p: []const struct { lat: f64, lon: f64, alt: f64 = 0, trk: f64 = 0, spd: f64 = 0, cs: []const u8 = "" } };
        const v = std.json.parseFromSliceLeaky(T, a, line, o) catch return;
        n_planes = 0;
        for (v.p) |p| {
            if (n_planes == planes.len) break;
            var q = Plane{ .p = toXZ(p.lat, p.lon), .alt = @floatCast(p.alt), .trk = @floatCast(p.trk), .spd = @floatCast(p.spd) };
            q.cn = setLabel(&q.cs, p.cs);
            planes[n_planes] = q;
            n_planes += 1;
        }
        planes_t = last_t;
    } else if (eq(u8, k, "traffic")) {
        const T = struct { at: []const u8 = "", p: []const struct { lat: f64, lon: f64, v: f64 } };
        const v = std.json.parseFromSliceLeaky(T, a, line, o) catch return;
        n_obs = 0;
        for (v.p) |p| {
            if (n_obs == obs.len) break;
            obs[n_obs] = .{ .p = toXZ(p.lat, p.lon), .v = @floatCast(p.v) };
            n_obs += 1;
        }
        _ = setLabel(&traffic_at, v.at);
        spawnCars();
    } else if (eq(u8, k, "wx")) {
        const v = std.json.parseFromSliceLeaky(Wx, a, line, o) catch return;
        wx = v;
        wx.ok = true;
    }
}

fn num(v: std.json.Value) f64 {
    return switch (v) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => 0,
    };
}

// ---------------------------------------------------------------------------
// 建物(メッシュ 1km ごとに VAO。頂点 = 位置 3・壁の向き 2・建物の高さ・壁の上の長さ)
// ---------------------------------------------------------------------------

/// eibo / ne: 建物の輪郭の線(壁の縦の角・屋上の縁・足元)。頂点は面と同じものを使う
const MeshGL = struct { m: u32 = 0, vao: c.GLuint = 0, vbo: c.GLuint = 0, ibo: c.GLuint = 0, eibo: c.GLuint = 0, n: c.GLsizei = 0, ne: c.GLsizei = 0, center: [2]f32 = .{ 0, 0 }, tall: [3]f32 = .{ 0, 0, 0 } };
var meshes: [25]MeshGL = .{MeshGL{}} ** 25;
var queue: [32]struct { m: u32, path: [400]u8, n: usize } = undefined;
var n_queue: usize = 0;
var n_bldg: usize = 0;

fn queueMesh(m: u32, path: []const u8) void {
    if (n_queue == queue.len or path.len > 400) return;
    for (meshes) |g| if (g.m == m) return;
    queue[n_queue] = .{ .m = m, .path = undefined, .n = path.len };
    @memcpy(queue[n_queue].path[0..path.len], path);
    n_queue += 1;
}

const Build = struct {
    v: std.ArrayList(f32),
    i: std.ArrayList(u32),
    e: std.ArrayList(u32),
    off: [2]f32,
    n: usize = 0,
    /// いちばん高い建物(x・z・高さ)
    tall: [3]f32 = .{ 0, 0, 0 },
    fn add(self: *Build, h: f32, pts: []const [2]f32) void {
        if (pts.len < 3 or pts.len > 2000) return;
        self.n += 1;
        var xz: [2000][2]f32 = undefined;
        // 南西の角からの東・北 → 原点からの x・z
        for (pts, 0..) |p, k| xz[k] = .{ self.off[0] + p[0], self.off[1] - p[1] };
        if (h > self.tall[2]) {
            var m = [2]f32{ 0, 0 };
            for (xz[0..pts.len]) |p| m = .{ m[0] + p[0], m[1] + p[1] };
            const k: f32 = @floatFromInt(pts.len);
            self.tall = .{ m[0] / k, m[1] / k, h };
        }
        // 壁: 辺ごとに 4 頂点(位置・法線 xz・高さ・壁の中の横の位置・壁の幅)
        for (0..pts.len) |k| {
            const p = xz[k];
            const q = xz[(k + 1) % pts.len];
            const dx = q[0] - p[0];
            const dz = q[1] - p[1];
            const l = @sqrt(dx * dx + dz * dz);
            if (l < 0.01) continue;
            const nx = dz / l;
            const nz = -dx / l;
            const b: u32 = @intCast(self.v.items.len / 8);
            self.v.appendSlice(&.{ p[0], 0, p[1], nx, nz, h, 0, l, q[0], 0, q[1], nx, nz, h, l, l, q[0], h, q[1], nx, nz, h, l, l, p[0], h, p[1], nx, nz, h, 0, l }) catch return;
            self.i.appendSlice(&.{ b, b + 1, b + 2, b, b + 2, b + 3 }) catch return;
            // 輪郭: 縦の角・屋上の縁・足元
            self.e.appendSlice(&.{ b, b + 3, b + 3, b + 2, b, b + 1 }) catch return;
        }
        // 屋根
        const b: u32 = @intCast(self.v.items.len / 8);
        for (xz[0..pts.len]) |p| self.v.appendSlice(&.{ p[0], h, p[1], 0, 0, h, 0, 0 }) catch return;
        plateau.triangulate(pts, &self.i, b) catch {};
    }
};

/// 読み込みと三角形分割は別の糸で(大きなメッシュは数百 ms かかり、描画の糸でやると画面が止まる)。
/// できたものを ready に置き、描画の糸が GL に渡す
var worker_busy = std.atomic.Value(bool).init(false);
var ready: ?*Build = null;
var ready_m: u32 = 0;
var ready_gen: u32 = 0;
var gen: u32 = 0;

fn work(path: [400]u8, n: usize, m: u32, g: u32) void {
    defer worker_busy.store(false, .release);
    const data = std.fs.cwd().readFileAlloc(std.heap.c_allocator, path[0..n], 64 << 20) catch return;
    defer std.heap.c_allocator.free(data);
    if (data.len < 24) return;
    const bd = std.heap.c_allocator.create(Build) catch return;
    bd.* = .{ .v = std.ArrayList(f32).init(std.heap.c_allocator), .i = std.ArrayList(u32).init(std.heap.c_allocator), .e = std.ArrayList(u32).init(std.heap.c_allocator), .off = toXZ(std.mem.bytesToValue(f64, data[4..12]), std.mem.bytesToValue(f64, data[12..20])) };
    _ = plateau.decode(data, bd, Build.add) catch {};
    ready_m = m;
    ready_gen = g;
    @atomicStore(?*Build, &ready, bd, .release);
}

fn freeBuild(bd: *Build) void {
    bd.v.deinit();
    bd.i.deinit();
    bd.e.deinit();
    std.heap.c_allocator.destroy(bd);
}

fn loadOneMesh() void {
    if (@atomicLoad(?*Build, &ready, .acquire)) |bd| {
        @atomicStore(?*Build, &ready, null, .release);
        // 都市を替える前に読み始めたものは捨てる(原点が違う)
        if (ready_gen == gen) upload(bd, ready_m);
        freeBuild(bd);
    }
    if (n_queue == 0 or worker_busy.load(.acquire)) return;
    const q = queue[0];
    std.mem.copyForwards(@TypeOf(queue[0]), queue[0 .. n_queue - 1], queue[1..n_queue]);
    n_queue -= 1;
    worker_busy.store(true, .release);
    const th = std.Thread.spawn(.{}, work, .{ q.path, q.n, q.m, gen }) catch {
        worker_busy.store(false, .release);
        return;
    };
    th.detach();
}

fn upload(bd: *Build, m: u32) void {
    // 空いた所、無ければ今いちばん遠いメッシュに入れる
    var slot: usize = 0;
    var far: f32 = -1;
    for (&meshes, 0..) |*g, k| {
        if (g.m == 0) {
            slot = k;
            break;
        }
        const d = std.math.hypot(g.center[0] - cam_t[0], g.center[1] - cam_t[1]);
        if (d > far) {
            far = d;
            slot = k;
        }
    }
    const g = &meshes[slot];
    if (g.vao == 0) {
        c.glGenVertexArrays(1, &g.vao);
        c.glGenBuffers(1, &g.vbo);
        c.glGenBuffers(1, &g.ibo);
        c.glGenBuffers(1, &g.eibo);
    }
    g.m = m;
    g.center = .{ bd.off[0] + 560, bd.off[1] - 460 };
    g.tall = bd.tall;
    g.n = @intCast(bd.i.items.len);
    n_bldg += bd.n;
    c.glBindVertexArray(g.vao);
    c.glBindBuffer(c.GL_ARRAY_BUFFER, g.vbo);
    c.glBufferData(c.GL_ARRAY_BUFFER, @intCast(bd.v.items.len * 4), bd.v.items.ptr, c.GL_STATIC_DRAW);
    c.glBindBuffer(c.GL_ELEMENT_ARRAY_BUFFER, g.ibo);
    c.glBufferData(c.GL_ELEMENT_ARRAY_BUFFER, @intCast(bd.i.items.len * 4), bd.i.items.ptr, c.GL_STATIC_DRAW);
    c.glEnableVertexAttribArray(0);
    c.glVertexAttribPointer(0, 3, c.GL_FLOAT, c.GL_FALSE, 32, null);
    c.glEnableVertexAttribArray(1);
    c.glVertexAttribPointer(1, 4, c.GL_FLOAT, c.GL_FALSE, 32, @ptrFromInt(12));
    c.glEnableVertexAttribArray(2);
    c.glVertexAttribPointer(2, 1, c.GL_FLOAT, c.GL_FALSE, 32, @ptrFromInt(28));
    c.glBindVertexArray(0);
    g.ne = @intCast(bd.e.items.len);
    c.glBindBuffer(c.GL_ELEMENT_ARRAY_BUFFER, g.eibo);
    c.glBufferData(c.GL_ELEMENT_ARRAY_BUFFER, @intCast(bd.e.items.len * 4), bd.e.items.ptr, c.GL_STATIC_DRAW);
}

// ---------------------------------------------------------------------------
// 道路・線路(OpenStreetMap)。描く帯と、車・電車を走らせる線
// ---------------------------------------------------------------------------

const Line = struct { start: u32, n: u32, kind: u8, len: f32 };
var net_pts: std.ArrayList([2]f32) = std.ArrayList([2]f32).init(std.heap.c_allocator);
var net_cum: std.ArrayList(f32) = std.ArrayList(f32).init(std.heap.c_allocator);
var net_lines: std.ArrayList(Line) = std.ArrayList(Line).init(std.heap.c_allocator);
var net_gl: MeshGL = .{};

fn loadNet(path: []const u8) void {
    const data = std.fs.cwd().readFileAlloc(std.heap.c_allocator, path, 64 << 20) catch return;
    defer std.heap.c_allocator.free(data);
    if (data.len < 24 or !std.mem.eql(u8, data[0..4], "PNT1")) return;
    const off = toXZ(std.mem.bytesToValue(f64, data[4..12]), std.mem.bytesToValue(f64, data[12..20]));
    const n = std.mem.readInt(u32, data[20..24], .little);
    net_pts.clearRetainingCapacity();
    net_cum.clearRetainingCapacity();
    net_lines.clearRetainingCapacity();
    fly.road = false; // 線の番号が変わる: 近い道に乗り直す
    var v = std.ArrayList(f32).init(std.heap.c_allocator);
    defer v.deinit();
    var p: usize = 24;
    for (0..n) |_| {
        if (p + 3 > data.len) break;
        const kind = data[p];
        const k = std.mem.readInt(u16, data[p + 1 ..][0..2], .little);
        p += 3;
        if (p + @as(usize, k) * 4 > data.len) break;
        const s: u32 = @intCast(net_pts.items.len);
        var len: f32 = 0;
        for (0..k) |j| {
            const x = off[0] + @as(f32, @floatFromInt(std.mem.readInt(i16, data[p..][0..2], .little))) / 2;
            const z = off[1] - @as(f32, @floatFromInt(std.mem.readInt(i16, data[p + 2 ..][0..2], .little))) / 2;
            p += 4;
            if (j > 0) {
                const q = net_pts.items[net_pts.items.len - 1];
                len += std.math.hypot(x - q[0], z - q[1]);
            }
            net_pts.append(.{ x, z }) catch return;
            net_cum.append(len) catch return;
        }
        net_lines.append(.{ .start = s, .n = k, .kind = kind, .len = len }) catch return;
        // 帯: 線分ごとに 4 頂点(位置 3・種類・道のり・横の位置)。三角形の帯は頂点を重ねずに並べる
        const w: f32 = switch (kind) {
            0 => 9,
            1 => 7,
            2 => 5,
            3 => 2.5,
            20 => 16,
            else => 3,
        };
        for (1..k) |j| {
            const a = net_pts.items[s + j - 1];
            const b = net_pts.items[s + j];
            const dx = b[0] - a[0];
            const dz = b[1] - a[1];
            const l = @max(std.math.hypot(dx, dz), 0.01);
            const nx = -dz / l * w / 2;
            const nz = dx / l * w / 2;
            const kf: f32 = @floatFromInt(kind);
            const y: f32 = if (kind == 11) 0.15 else 0.3;
            const c0 = net_cum.items[s + j - 1];
            const c1 = net_cum.items[s + j];
            v.appendSlice(&.{ a[0] - nx, y, a[1] - nz, kf, c0, -1, b[0] - nx, y, b[1] - nz, kf, c1, -1, b[0] + nx, y, b[1] + nz, kf, c1, 1, a[0] - nx, y, a[1] - nz, kf, c0, -1, b[0] + nx, y, b[1] + nz, kf, c1, 1, a[0] + nx, y, a[1] + nz, kf, c0, 1 }) catch return;
        }
    }
    if (net_gl.vao == 0) {
        c.glGenVertexArrays(1, &net_gl.vao);
        c.glGenBuffers(1, &net_gl.vbo);
    }
    net_gl.n = @intCast(v.items.len / 6);
    c.glBindVertexArray(net_gl.vao);
    c.glBindBuffer(c.GL_ARRAY_BUFFER, net_gl.vbo);
    c.glBufferData(c.GL_ARRAY_BUFFER, @intCast(v.items.len * 4), v.items.ptr, c.GL_STATIC_DRAW);
    c.glEnableVertexAttribArray(0);
    c.glVertexAttribPointer(0, 3, c.GL_FLOAT, c.GL_FALSE, 24, null);
    c.glEnableVertexAttribArray(1);
    c.glVertexAttribPointer(1, 3, c.GL_FLOAT, c.GL_FALSE, 24, @ptrFromInt(12));
    c.glBindVertexArray(0);
    spawnCars();
}

/// 線の上の s m の所
fn along(li: usize, s: f32) [2]f32 {
    const L = net_lines.items[li];
    const cum = net_cum.items[L.start .. L.start + L.n];
    const pts = net_pts.items[L.start .. L.start + L.n];
    var j: usize = 1;
    while (j < L.n - 1 and cum[j] < s) j += 1;
    const seg = @max(cum[j] - cum[j - 1], 0.001);
    const k = std.math.clamp((s - cum[j - 1]) / seg, 0, 1);
    return .{ pts[j - 1][0] + (pts[j][0] - pts[j - 1][0]) * k, pts[j - 1][1] + (pts[j][1] - pts[j - 1][1]) * k };
}

// ---------------------------------------------------------------------------
// 推定で動かすもの: 車(道路の上)・電車(都営以外の線路の上)・人(駅の周り)
// ---------------------------------------------------------------------------

const Agent = struct { li: u32, s: f32, v: f32 };
var cars: [1500]Agent = undefined;
var n_cars: usize = 0;
var etrains: [120]Agent = undefined;
var n_etrains: usize = 0;
/// ops: その駅の鉄道会社(citydata.ops の番号。255 = 無し)
const Station = struct { p: [2]f32, name: [36]u8 = .{0} ** 36, n: u8 = 0, ops: [4]u8 = .{255} ** 4 };
var stations: [160]Station = undefined;
var n_stations: usize = 0;
const Person = struct { home: u16, p: [2]f32, d: [2]f32 };
var people: [900]Person = undefined;
var n_people: usize = 0;
var rng = std.Random.DefaultPrng.init(7);

/// 時刻(日本時間)による人・車の多さ(0.15 夜中 〜 1 朝夕)
fn rush() f32 {
    const now = std.time.timestamp() + 9 * 3600;
    const h: f32 = @as(f32, @floatFromInt(@mod(now, 86400))) / 3600;
    const day = std.math.clamp(@sin((h - 5) / 19 * std.math.pi), 0, 1);
    const peaks = @exp(-std.math.pow(f32, (h - 8.3) / 1.2, 2)) + 0.8 * @exp(-std.math.pow(f32, (h - 18.3) / 1.5, 2));
    return 0.15 + 0.55 * day + 0.3 * peaks;
}

fn pickLine(kinds: []const u8) ?u32 {
    var total: f32 = 0;
    for (net_lines.items) |L| if (std.mem.indexOfScalar(u8, kinds, L.kind) != null and L.n >= 2) {
        total += L.len;
    };
    if (total <= 0) return null;
    var r = rng.random().float(f32) * total;
    for (net_lines.items, 0..) |L, k| if (std.mem.indexOfScalar(u8, kinds, L.kind) != null and L.n >= 2) {
        r -= L.len;
        if (r <= 0) return @intCast(k);
    };
    return null;
}

fn spawnCars() void {
    // 観測点の 5 分間の台数の平均(国道)から、道路 1km あたりの台数を見積もる(平均 40km/h で流れているとして)
    var avg: f32 = 0;
    for (obs[0..n_obs]) |o| avg += o.v;
    avg = if (n_obs > 0) avg / @as(f32, @floatFromInt(n_obs)) else 150 * rush();
    const per_km = std.math.clamp(avg * 12 / 40, 2, 120);
    var road_km: f32 = 0;
    for (net_lines.items) |L| if (L.kind <= 2) {
        road_km += L.len / 1000;
    };
    n_cars = @min(cars.len, @as(usize, @intFromFloat(road_km * per_km * 0.25)));
    for (cars[0..n_cars]) |*a| {
        const li = pickLine(&.{ 0, 1, 2 }) orelse {
            n_cars = 0;
            break;
        };
        const L = net_lines.items[li];
        const fast: f32 = if (L.kind == 0) 22 else 11;
        a.* = .{ .li = li, .s = rng.random().float(f32) * L.len, .v = (fast * (0.7 + 0.6 * rng.random().float(f32))) * if (rng.random().boolean()) @as(f32, 1) else -1 };
    }
    // 都営以外の電車: 線路の長さ 2km に 1 本ほど(地下鉄は都営の実データがある所でも、他社線はこちら)
    var rail_km: f32 = 0;
    for (net_lines.items) |L| if (L.kind == 10 or L.kind == 12) {
        rail_km += L.len / 1000;
    };
    n_etrains = @min(etrains.len, @as(usize, @intFromFloat(rail_km / 2 * std.math.clamp(rush() * 1.3, 0.2, 1))));
    for (etrains[0..n_etrains]) |*a| {
        const li = pickLine(&.{ 10, 12 }) orelse {
            n_etrains = 0;
            break;
        };
        a.* = .{ .li = li, .s = rng.random().float(f32) * net_lines.items[li].len, .v = (14 + 6 * rng.random().float(f32)) * if (rng.random().boolean()) @as(f32, 1) else -1 };
    }
}

fn spawnPeople() void {
    if (n_stations == 0) {
        n_people = 0;
        return;
    }
    n_people = @min(people.len, @as(usize, @intFromFloat(@as(f32, @floatFromInt(n_stations)) * 40 * rush())));
    for (people[0..n_people], 0..) |*p, k| {
        const h: u16 = @intCast(k % n_stations);
        const s = stations[h].p;
        const ang = rng.random().float(f32) * 6.283;
        const r = rng.random().float(f32) * 160;
        p.* = .{ .home = h, .p = .{ s[0] + @cos(ang) * r, s[1] + @sin(ang) * r }, .d = .{ @cos(ang + 1.6) * 1.3, @sin(ang + 1.6) * 1.3 } };
    }
}

fn stepAgents(dt: f32) void {
    for (cars[0..n_cars]) |*a| stepOn(a, dt);
    for (etrains[0..n_etrains]) |*a| stepOn(a, dt);
    for (people[0..n_people]) |*p| {
        p.p[0] += p.d[0] * dt;
        p.p[1] += p.d[1] * dt;
        const s = stations[p.home].p;
        const dx = p.p[0] - s[0];
        const dz = p.p[1] - s[1];
        // 駅から離れすぎたら駅の方へ向きを変える(ゆるく揺らぎながら)
        if (dx * dx + dz * dz > 200 * 200 or rng.random().float(f32) < dt * 0.1) {
            const ang = std.math.atan2(-dz, -dx) + (rng.random().float(f32) - 0.5) * 2.4;
            p.d = .{ @cos(ang) * 1.3, @sin(ang) * 1.3 };
        }
    }
}

fn stepOn(a: *Agent, dt: f32) void {
    const L = net_lines.items[a.li];
    a.s += a.v * dt;
    if (a.s < 0 or a.s > L.len) {
        // 線の端: 向きを返す(つながる道を探すのは省く)
        // shortcut: 道を乗り継がず端で折り返す。交差点の向きの選び方を入れるなら道のつながりの表が要る
        a.v = -a.v;
        a.s = std.math.clamp(a.s, 0, L.len);
    }
}

// ---------------------------------------------------------------------------
// カメラ
// ---------------------------------------------------------------------------

var cam_t: [2]f32 = .{ 0, 0 };
var cam_yaw: f32 = 0.6;
var cam_pitch: f32 = 0.62;
var cam_dist: f32 = 1800;
var dist_target: f32 = 1800;
var drag: u8 = 0;
var drag_xy: [2]f32 = .{ 0, 0 };
var user_t: f32 = -100;
var area_last: [4]f32 = .{ 0, 0, 1, 1 };
var list_rect: [4]f32 = .{ 0, 0, 0, 0 };
var list_scroll: f32 = 0;
var list_target: f32 = 0;

pub const Mat = [16]f32;
pub fn mul(a: Mat, b: Mat) Mat {
    var r: Mat = undefined;
    for (0..4) |col| for (0..4) |row| {
        var s: f32 = 0;
        for (0..4) |k| s += a[k * 4 + row] * b[col * 4 + k];
        r[col * 4 + row] = s;
    };
    return r;
}
pub fn perspective(fovy: f32, aspect: f32, near: f32, far: f32) Mat {
    const f = 1 / @tan(fovy / 2);
    // y を反転: FBO の絵は下から上へ並ぶので、cv.image で貼ったときに上下が合うように
    return .{ f / aspect, 0, 0, 0, 0, -f, 0, 0, 0, 0, (far + near) / (near - far), -1, 0, 0, 2 * far * near / (near - far), 0 };
}
/// roll: 視線のまわりの傾き(正で右側が上がる = 左へ傾く)
pub fn lookAt(eye: [3]f32, at: [3]f32, roll: f32) Mat {
    const f = norm(.{ at[0] - eye[0], at[1] - eye[1], at[2] - eye[2] });
    const rt0 = norm(cross(f, .{ 0, 1, 0 }));
    const up0 = cross(rt0, f);
    const cr = @cos(roll);
    const sr = @sin(roll);
    const s = [3]f32{ rt0[0] * cr + up0[0] * sr, rt0[1] * cr + up0[1] * sr, rt0[2] * cr + up0[2] * sr };
    const u = [3]f32{ up0[0] * cr - rt0[0] * sr, up0[1] * cr - rt0[1] * sr, up0[2] * cr - rt0[2] * sr };
    return .{ s[0], u[0], -f[0], 0, s[1], u[1], -f[1], 0, s[2], u[2], -f[2], 0, -dot(s, eye), -dot(u, eye), dot(f, eye), 1 };
}
fn dot(a: [3]f32, b: [3]f32) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}
fn cross(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}
fn norm(v: [3]f32) [3]f32 {
    const l = @sqrt(dot(v, v));
    return if (l > 0) .{ v[0] / l, v[1] / l, v[2] / l } else v;
}

/// 世界の点 → 画面(論理座標)。後ろなら null
pub fn project(vp: Mat, p: [3]f32, area: [4]f32) ?[2]f32 {
    var r: [4]f32 = undefined;
    for (0..4) |row| r[row] = vp[row] * p[0] + vp[4 + row] * p[1] + vp[8 + row] * p[2] + vp[12 + row];
    if (r[3] <= 1) return null;
    const x = r[0] / r[3];
    const y = r[1] / r[3];
    if (@abs(x) > 1.1 or @abs(y) > 1.1) return null;
    // 射影は上下を反転してあるので、そのまま上から下へ
    return .{ area[0] + (x + 1) / 2 * area[2], area[1] + (y + 1) / 2 * area[3] };
}

// ---------------------------------------------------------------------------
// GL
// ---------------------------------------------------------------------------

// 見た目: いつも夜の街。黒い建物に橙の輪郭と琥珀の窓明かり、街灯に照らされた道、赤い線路。
// 見下ろしているときは街を円く切り取り(u_disc = 真ん中と半径、半径 0 なら切らない)、縁を赤く光らせる
const VS_B =
    \\#version 300 es
    \\layout(location=0) in vec3 a_p;
    \\layout(location=1) in vec4 a_n;
    \\layout(location=2) in float a_w;
    \\uniform mat4 u_vp; uniform float u_up; // 1 = そのまま、-1 = 路面に映る逆さの街
    \\out vec3 v_p; out vec4 v_n; out float v_w;
    \\void main(){ v_p = a_p; v_n = a_n; v_w = a_w; gl_Position = u_vp * vec4(a_p.x, a_p.y * u_up, a_p.z, 1.0); }
;
const FS_B =
    \\#version 300 es
    \\precision highp float;
    \\in vec3 v_p; in vec4 v_n; in float v_w;
    \\uniform vec3 u_eye; uniform vec2 u_center; uniform float u_time; uniform vec3 u_sky; uniform float u_fog;
    \\out vec4 o;
    \\float hash(vec2 p){ p = fract(p * vec2(123.34, 456.21)); p += dot(p, p + 45.32); return fract(p.x * p.y); }
    \\uniform vec3 u_disc;
    \\void main(){
    \\  if (u_disc.z > 0.0 && length(v_p.xz - u_disc.xy) > u_disc.z) discard;
    \\  float h = v_n.z;
    \\  bool roof = abs(v_n.x) + abs(v_n.y) < 0.01;
    \\  float fd = length(v_p - u_eye);
    \\  vec3 col;
    \\  if (roof) col = vec3(0.016, 0.011, 0.010);
    \\  else {
    \\    float lam = 0.5 + 0.5 * dot(vec2(v_n.x, v_n.y), normalize(vec2(-0.4, -0.7)));
    \\    col = vec3(0.012, 0.009, 0.010) + vec3(0.022, 0.012, 0.007) * lam;
    \\    col += vec3(0.34, 0.12, 0.025) * exp(-v_p.y / 7.0);
    \\    vec2 g = vec2(v_n.w / 3.0, v_p.y / 3.5);
    \\    vec2 id = floor(g); vec2 f = fract(g);
    \\    vec2 fw = fwidth(g);
    \\    float seed = floor(v_n.x * 31.0) + floor(v_n.y * 57.0) + floor(h * 7.0);
    \\    float r = hash(id + seed);
    \\    float dens = mix(0.16, 0.42, hash(vec2(seed, id.y * 0.37)));
    \\    float lit = step(1.0 - dens, r);
    \\    vec2 w = smoothstep(vec2(0.16) - fw, vec2(0.16) + fw, f) * smoothstep(vec2(0.16) - fw, vec2(0.16) + fw, 1.0 - f);
    \\    float px = max(fw.x, fw.y);
    \\    float win = mix(lit * w.x * w.y, dens * 0.45, smoothstep(0.35, 1.1, px));
    \\    // 近くでは窓の桟と、天井の灯りから下へ暗くなる部屋の明かり
    \\    float near = 1.0 - smoothstep(0.02, 0.09, px);
    \\    vec2 bar = smoothstep(vec2(0.012), vec2(0.022), abs(f - vec2(0.5, 0.62)));
    \\    win *= mix(1.0, bar.x * bar.y * (0.22 + 0.6 * f.y * f.y), near);
    \\    float k = hash(id * 1.7 + seed + 3.0);
    \\    vec3 wc = k < 0.72 ? vec3(1.0, 0.52, 0.16) : (k < 0.92 ? vec3(1.0, 0.78, 0.48) : vec3(0.35, 0.55, 1.0));
    \\    wc = mix(wc, vec3(1.0, 0.55, 0.2), smoothstep(0.35, 1.1, px));
    \\    col += wc * win * (0.45 + 0.55 * hash(id + seed + 9.0)) * step(3.5, h);
    \\  }
    \\  float d = length(v_p.xz - u_center);
    \\  col += vec3(1.0, 0.25, 0.06) * exp(-abs(d - mod(u_time * 260.0, 3200.0)) / 9.0) * 0.22;
    \\  col = mix(col, vec3(0.035, 0.014, 0.008), clamp(fd * u_fog * 1.3, 0.0, 0.94));
    \\  o = vec4(col, 1.0);
    \\}
;
/// 建物の輪郭の線(足すように重ねる。高い建物ほど明るく、遠いほど霧に消える)
const FS_E =
    \\#version 300 es
    \\precision highp float;
    \\in vec3 v_p; in vec4 v_n; in float v_w;
    \\uniform vec3 u_eye; uniform float u_fog;
    \\out vec4 o;
    \\uniform vec3 u_disc;
    \\void main(){
    \\  if (u_disc.z > 0.0 && length(v_p.xz - u_disc.xy) > u_disc.z) discard;
    \\  float fd = length(v_p - u_eye);
    \\  float top = step(v_n.z - 0.05, v_p.y);
    \\  float tall = smoothstep(20.0, 90.0, v_n.z);
    \\  float a = (0.28 + 0.3 * top + 0.25 * tall) * mix(1.0, 0.34, smoothstep(120.0, 1400.0, fd)) * (1.0 - clamp(fd * u_fog * 1.1, 0.0, 0.93));
    \\  o = vec4(mix(vec3(0.95, 0.36, 0.09), vec3(1.0, 0.62, 0.32), tall) * a, a);
    \\}
;
const VS_N =
    \\#version 300 es
    \\layout(location=0) in vec3 a_p;
    \\layout(location=1) in vec3 a_k;
    \\uniform mat4 u_vp;
    \\out vec3 v_k; out vec3 v_p;
    \\void main(){ v_k = a_k; v_p = a_p; gl_Position = u_vp * vec4(a_p, 1.0); }
;
const FS_N =
    \\#version 300 es
    \\precision highp float;
    \\in vec3 v_k; in vec3 v_p;
    \\uniform float u_time; uniform vec3 u_eye; uniform float u_fog; uniform vec3 u_sky;
    \\out vec4 o;
    \\uniform vec3 u_disc;
    \\void main(){
    \\  if (u_disc.z > 0.0 && length(v_p.xz - u_disc.xy) > u_disc.z) discard;
    \\  float kind = v_k.x;
    \\  float s = abs(v_k.z);
    \\  float fw = max(fwidth(v_k.z), 1e-4);
    \\  float edge = 1.0 - smoothstep(fw * 0.5, fw * 1.6, 1.0 - s);
    \\  vec3 c; float a;
    \\  if (kind < 2.5) {
    \\    float m = (fract(v_k.y / 28.0) - 0.5) * 28.0;
    \\    float fy = fwidth(v_k.y) / 28.0;
    \\    float lamp = mix(exp(-m * m / 60.0), 0.42, smoothstep(0.25, 0.8, fy));
    \\    c = vec3(1.0, 0.42, 0.1);
    \\    a = edge * 0.3 + (0.08 + 0.5 * lamp * (0.45 + 0.55 * s)) * (kind < 0.5 ? 1.0 : 0.62);
    \\  } else if (kind < 3.5) { c = vec3(0.9, 0.35, 0.1); a = edge * 0.14 + 0.04; }
    \\  else if (kind < 19.5) { c = vec3(1.0, 0.16, 0.1); a = (edge * 0.8 + 0.1) * (0.55 + 0.45 * sin(v_k.y * 0.04 - u_time * 3.0)); }
    \\  else { c = vec3(0.12, 0.2, 0.42); a = edge * 0.4 + 0.16; }
    \\  a *= 1.0 - clamp(length(v_p - u_eye) * u_fog, 0.0, 0.93);
    \\  o = vec4(c * a, a);
    \\}
;
pub const VS_P =
    \\#version 300 es
    \\layout(location=0) in vec4 a_p;
    \\layout(location=1) in vec4 a_c;
    \\uniform mat4 u_vp; uniform float u_px;
    \\out vec4 v_c;
    \\void main(){ v_c = a_c; gl_Position = u_vp * vec4(a_p.xyz, 1.0); gl_PointSize = clamp(a_p.w * u_px / gl_Position.w, 2.0, 48.0); }
;
pub const FS_P =
    \\#version 300 es
    \\precision mediump float;
    \\in vec4 v_c;
    \\out vec4 o;
    \\void main(){ vec2 d = gl_PointCoord - 0.5; float r = dot(d, d) * 4.0; float a = v_c.a * (exp(-r * 6.0) + 0.35 * exp(-r * 1.5)); if (r > 1.0) discard; o = vec4(v_c.rgb * a, a); }
;
/// 乗り物の線(位置と色)
const VS_L =
    \\#version 300 es
    \\layout(location=0) in vec3 a_p;
    \\layout(location=1) in vec4 a_c;
    \\uniform mat4 u_vp;
    \\out vec4 v_c;
    \\void main(){ v_c = a_c; gl_Position = u_vp * vec4(a_p, 1.0); }
;
const FS_L =
    \\#version 300 es
    \\precision mediump float;
    \\in vec4 v_c;
    \\out vec4 o;
    \\void main(){ o = vec4(v_c.rgb * v_c.a, v_c.a); }
;
const VS_G =
    \\#version 300 es
    \\layout(location=0) in vec2 a_p;
    \\uniform mat4 u_vp; uniform vec2 u_c;
    \\out vec2 v_w;
    \\void main(){ v_w = u_c + a_p * 6000.0; gl_Position = u_vp * vec4(v_w.x, 0.0, v_w.y, 1.0); }
;
const FS_G =
    \\#version 300 es
    \\precision highp float;
    \\in vec2 v_w;
    \\uniform vec2 u_c; uniform vec3 u_sky; uniform float u_wet;
    \\out vec4 o;
    \\uniform vec3 u_disc;
    \\void main(){
    \\  vec2 g = abs(fract(v_w / 100.0) - 0.5);
    \\  vec2 fw = fwidth(v_w / 100.0);
    \\  float line = 1.0 - smoothstep(0.0, max(fw.x, fw.y) * 1.2, 0.5 - max(g.x, g.y));
    \\  float fade = 1.0 - smoothstep(600.0, 4000.0, length(v_w - u_c));
    \\  vec3 col = mix(u_sky * 1.6, vec3(0.30, 0.10, 0.03), line * 0.6 * fade);
    \\  if (u_disc.z > 0.0) {
    \\    float q = length(v_w - u_disc.xy) - u_disc.z;
    \\    if (q > 0.0) col = vec3(0.012, 0.008, 0.008) + vec3(1.0, 0.2, 0.04) * (exp(-q / 14.0) * 1.1 + exp(-q / 90.0) * 0.35);
    \\  }
    \\  // 雨の日: 下に描いた逆さの街が透ける。水たまりのむらで濃さを変える
    \\  float pud = 0.5 + 0.25 * sin(v_w.x * 0.21 + 1.7 * sin(v_w.y * 0.13)) + 0.25 * sin(v_w.y * 0.17 + 1.3 * sin(v_w.x * 0.11));
    \\  o = vec4(col, 1.0 - u_wet * (0.3 + 0.35 * pud));
    \\}
;

var prog_b: c.GLuint = 0;
var prog_n: c.GLuint = 0;
var prog_p: c.GLuint = 0;
var prog_g: c.GLuint = 0;
var prog_e: c.GLuint = 0;
var prog_l: c.GLuint = 0;
var lines_vao: c.GLuint = 0;
var lines_vbo: c.GLuint = 0;
/// 乗り物の線: 1 頂点 = 位置 3・色 4
var lbuf: std.ArrayList(f32) = std.ArrayList(f32).init(std.heap.c_allocator);
var pts_vao: c.GLuint = 0;
var pts_vbo: c.GLuint = 0;
var quad_vao: c.GLuint = 0;
var quad_vbo: c.GLuint = 0;
var fb: c.GLuint = 0;
pub var fb_tex: c.GLuint = 0;
var fb_depth: c.GLuint = 0;
var fb_w: c_int = 0;
var fb_h: c_int = 0;
var gl_failed = false;
var pbuf: std.ArrayList(f32) = std.ArrayList(f32).init(std.heap.c_allocator);

fn initGL() bool {
    if (prog_b != 0) return true;
    if (gl_failed) return false;
    prog_b = gfx.program(VS_B, FS_B) catch 0;
    prog_n = gfx.program(VS_N, FS_N) catch 0;
    prog_p = gfx.program(VS_P, FS_P) catch 0;
    prog_g = gfx.program(VS_G, FS_G) catch 0;
    prog_e = gfx.program(VS_B, FS_E) catch 0;
    prog_l = gfx.program(VS_L, FS_L) catch 0;
    if (prog_b == 0 or prog_n == 0 or prog_p == 0 or prog_g == 0 or prog_e == 0 or prog_l == 0) {
        gl_failed = true;
        prog_b = 0;
        return false;
    }
    c.glGenVertexArrays(1, &pts_vao);
    c.glGenBuffers(1, &pts_vbo);
    c.glBindVertexArray(pts_vao);
    c.glBindBuffer(c.GL_ARRAY_BUFFER, pts_vbo);
    c.glEnableVertexAttribArray(0);
    c.glVertexAttribPointer(0, 4, c.GL_FLOAT, c.GL_FALSE, 32, null);
    c.glEnableVertexAttribArray(1);
    c.glVertexAttribPointer(1, 4, c.GL_FLOAT, c.GL_FALSE, 32, @ptrFromInt(16));
    c.glGenVertexArrays(1, &lines_vao);
    c.glGenBuffers(1, &lines_vbo);
    c.glBindVertexArray(lines_vao);
    c.glBindBuffer(c.GL_ARRAY_BUFFER, lines_vbo);
    c.glEnableVertexAttribArray(0);
    c.glVertexAttribPointer(0, 3, c.GL_FLOAT, c.GL_FALSE, 28, null);
    c.glEnableVertexAttribArray(1);
    c.glVertexAttribPointer(1, 4, c.GL_FLOAT, c.GL_FALSE, 28, @ptrFromInt(12));
    c.glGenVertexArrays(1, &quad_vao);
    c.glGenBuffers(1, &quad_vbo);
    c.glBindVertexArray(quad_vao);
    c.glBindBuffer(c.GL_ARRAY_BUFFER, quad_vbo);
    const q = [_]f32{ -1, -1, 1, -1, -1, 1, 1, 1 };
    c.glBufferData(c.GL_ARRAY_BUFFER, @sizeOf(@TypeOf(q)), &q, c.GL_STATIC_DRAW);
    c.glEnableVertexAttribArray(0);
    c.glVertexAttribPointer(0, 2, c.GL_FLOAT, c.GL_FALSE, 8, null);
    c.glBindVertexArray(0);
    return true;
}

fn ensureFb(w: c_int, h: c_int) void {
    if (fb != 0 and fb_w == w and fb_h == h) return;
    if (fb == 0) {
        c.glGenFramebuffers(1, &fb);
        c.glGenTextures(1, &fb_tex);
        c.glGenRenderbuffers(1, &fb_depth);
    }
    fb_w = w;
    fb_h = h;
    c.glBindTexture(c.GL_TEXTURE_2D, fb_tex);
    c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA8, w, h, 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, null);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
    c.glBindRenderbuffer(c.GL_RENDERBUFFER, fb_depth);
    c.glRenderbufferStorage(c.GL_RENDERBUFFER, c.GL_DEPTH_COMPONENT24, w, h);
    c.glBindFramebuffer(c.GL_FRAMEBUFFER, fb);
    c.glFramebufferTexture2D(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_TEXTURE_2D, fb_tex, 0);
    c.glFramebufferRenderbuffer(c.GL_FRAMEBUFFER, c.GL_DEPTH_ATTACHMENT, c.GL_RENDERBUFFER, fb_depth);
}

/// 描く先を捨てる
pub fn freeFb() void {
    if (fb == 0) return;
    c.glDeleteFramebuffers(1, &fb);
    c.glDeleteTextures(1, &fb_tex);
    c.glDeleteRenderbuffers(1, &fb_depth);
    fb = 0;
    fb_tex = 0;
    fb_w = 0;
}

fn freeAll() void {
    gen +%= 1;
    for (&meshes) |*g| freeMesh(g);
    freeMesh(&net_gl);
    freeFb();
    net_pts.clearAndFree();
    net_cum.clearAndFree();
    net_lines.clearAndFree();
    pbuf.clearAndFree();
    lbuf.clearAndFree();
    clearData();
    for (logos[0..n_logos]) |*l| if (l.tex != 0) c.glDeleteTextures(1, &l.tex);
    n_logos = 0;
}

fn freeMesh(g: *MeshGL) void {
    if (g.vao != 0) {
        c.glDeleteVertexArrays(1, &g.vao);
        c.glDeleteBuffers(1, &g.vbo);
        if (g.ibo != 0) c.glDeleteBuffers(1, &g.ibo);
        if (g.eibo != 0) c.glDeleteBuffers(1, &g.eibo);
    }
    g.* = .{};
}

fn clearData() void {
    n_areas = 0;
    area_i = 0;
    n_queue = 0;
    n_bldg = 0;
    n_trains = 0;
    n_buses = 0;
    n_planes = 0;
    n_obs = 0;
    n_cars = 0;
    n_etrains = 0;
    n_people = 0;
    n_stations = 0;
    n_places = 0;
    n_rivers = 0;
    n_news = 0;
    n_delays = 0;
    sim = null;
    for (cams[0..n_cams]) |*cm| if (cm.tex != 0) c.glDeleteTextures(1, &cm.tex);
    n_cams = 0;
    cam_sel = 0;
    wx = .{};
}

/// 街の円い切り取り(真ん中と半径。0 = 切らない)
var disc: [3]f32 = .{ 0, 0, 0 };
fn inDisc(p: [2]f32) bool {
    return disc[2] == 0 or std.math.hypot(p[0] - disc[0], p[1] - disc[1]) < disc[2];
}

/// 高く上がるほど、見ている所の周りだけを円く残す。低く飛ぶ間は切らない
fn setDisc(eye: [3]f32, at: [3]f32) void {
    const k = std.math.clamp((eye[1] - 180) / 420, 0, 1);
    const base = std.math.clamp(std.math.hypot(std.math.hypot(eye[0] - at[0], eye[2] - at[2]), eye[1]) * 0.6, 500, 2200);
    disc = .{ at[0], at[2], if (k <= 0) 0 else base * std.math.pow(f32, 9000 / base, 1 - k * k * (3 - 2 * k)) };
}

fn pt(x: f32, y: f32, z: f32, size: f32, col: Color, a: f32) void {
    if (y < 60 and !inDisc(.{ x, z })) return;
    pbuf.appendSlice(&.{ x, y, z, size, col.r, col.g, col.b, a }) catch {};
}

/// 線の上の s の所の進む向き(sg = 進む符号)
fn dirOn(li: u32, s: f32, sg: f32) [2]f32 {
    const a = along(li, s - 2);
    const b = along(li, s + 2);
    const d = norm2(.{ (b[0] - a[0]) * sg, (b[1] - a[1]) * sg });
    return if (d[0] == 0 and d[1] == 0) .{ 1, 0 } else d;
}

/// 車体: 中心 p・向き d の箱の 12 本の辺(長さ len・幅 wid・高さ hgt、底は y0)
fn box(p: [2]f32, d: [2]f32, y0: f32, len: f32, wid: f32, hgt: f32, col: Color, a: f32) void {
    if (!inDisc(p)) return;
    const f = [2]f32{ d[0] * len / 2, d[1] * len / 2 };
    const s = [2]f32{ -d[1] * wid / 2, d[0] * wid / 2 };
    var cn: [8][3]f32 = undefined;
    for (0..8) |k| {
        const sf: f32 = if (k & 1 != 0) 1 else -1;
        const ss: f32 = if (k & 2 != 0) 1 else -1;
        cn[k] = .{ p[0] + f[0] * sf + s[0] * ss, if (k & 4 != 0) y0 + hgt else y0, p[1] + f[1] * sf + s[1] * ss };
    }
    const E = [12][2]u8{ .{ 0, 1 }, .{ 1, 3 }, .{ 3, 2 }, .{ 2, 0 }, .{ 4, 5 }, .{ 5, 7 }, .{ 7, 6 }, .{ 6, 4 }, .{ 0, 4 }, .{ 1, 5 }, .{ 2, 6 }, .{ 3, 7 } };
    for (E) |e| for (e) |k| {
        lbuf.appendSlice(&.{ cn[k][0], cn[k][1], cn[k][2], col.r, col.g, col.b, a }) catch return;
    };
}

// ---------------------------------------------------------------------------
// 描く
// ---------------------------------------------------------------------------

pub const HitFn = fn (x: f32, y: f32, w: f32, h: f32, i: usize) void;

pub fn draw(app: *App, cv: *gfx.Canvas, area: [4]f32, u: f32, t: f32, hit: HitFn) void {
    // 開いた後に現在地が分かった
    if (!auto_done and hz.here != null) goHere(app);
    // 電池の間は 30 コマ/秒: 間のコマは街を進めず、前の絵のまま出す
    const hold = !app.sys.battery.on_ac and fb_tex != 0 and t > last_t and t - last_t < 0.030;
    const dt = if (hold) 0 else std.math.clamp(t - last_t, 0, 0.1);
    if (!hold) last_t = t;
    loadOneMesh();
    stepAgents(dt);
    logo_loads = 0;

    // 街は全面に。都市の一覧と右の欄は、触ったとき(と、手で動かしている間)だけ重ねる
    const view = area;
    area_last = view;
    const idle = drag == 0 and t - user_t > 15;
    const want: f32 = if (!idle or t - panel_t < 6) 1 else 0;
    panel += (want - panel) * @min(std.math.clamp(t - panel_step, 0, 0.1) * 8, 1);
    panel_step = t;
    const list_w = 200 * u;
    const side_w = 300 * u;

    // カメラ: しばらく触らなければ鳥の目で街を巡る。触ればその視点から手で動かせる
    if (!idle) stopFly();
    cam_dist += (dist_target - cam_dist) * @min(dt * 6, 1);
    var eye = [3]f32{ cam_t[0] + @sin(cam_yaw) * @cos(cam_pitch) * cam_dist, @sin(cam_pitch) * cam_dist, cam_t[1] + @cos(cam_yaw) * @cos(cam_pitch) * cam_dist };
    var at = [3]f32{ cam_t[0], 0, cam_t[1] };
    if (idle) {
        stepFly(dt, eye, at, app.cfg.reduce_motion);
        eye = fly.eye;
        at = fly.look;
        // 読み込み・駅の名前は、見下ろすときは見ている所、低い所では目の周りで
        cam_t = if (eye[1] > 150) .{ at[0], at[2] } else .{ eye[0], eye[2] };
        const d = [3]f32{ eye[0] - at[0], eye[1] - at[1], eye[2] - at[2] };
        cam_dist = @max(@sqrt(dot(d, d)), 200);
        // 全国巡回: この都市の区域を全部巡ったら(駅の表が無ければ 2 分たったら)、まだ行っていない近い都市へ
        if (tour and (if (n_areas > 0) area_i >= n_areas else fly.visits >= 4 and t - city_t0 > 120)) return nextCity(app);
    }
    setDisc(eye, at);
    if (dt > 0) {
        const d = [3]f32{ eye[0] - eye_prev[0], eye[1] - eye_prev[1], eye[2] - eye_prev[2] };
        speed += (@min(@sqrt(dot(d, d)) / dt * 3.6, 9999) - speed) * @min(dt * 3, 1);
        eye_prev = eye;
    }
    // 地面すれすれまで寄れるように、近くを切る面は目の高さに合わせる
    const vp = mul(perspective(0.9, view[2] / @max(view[3], 1), std.math.clamp(eye[1] * 0.2, 1, 5), 30000), lookAt(eye, at, 0));
    // 見ている所が動いたら ame-city に知らせる(周りのメッシュ・道を読みに行く)
    if (std.math.hypot(cam_t[0] - view_written[0], cam_t[1] - view_written[1]) > 500) {
        view_written = cam_t;
        writeView(lat0 - cam_t[1] / plateau.M_PER_DEG_LAT, lon0 + cam_t[0] / kx0);
    }

    // 夜(日本時間と、天気の昼夜)・空の色・霧(雲・雨で濃く)
    const jst = @as(f32, @floatFromInt(@mod(std.time.timestamp() + 9 * 3600, 86400))) / 3600;
    const sun = std.math.clamp(@sin((jst - 6) / 12 * std.math.pi) * 2.5, -1, 1);
    const night: f32 = if (wx.ok and !wx.day) 1 else std.math.clamp(0.5 - sun * 0.5, 0, 1);
    const sky = Color.hex(0x050304); // 見た目はいつも夜。本当の昼夜は文字で出す
    const fog: f32 = (0.00012 + wx.cloud / 100 * 0.00006 + @min(wx.rain, 10) * 0.00005) * 0.9;

    if (sim != null and t - sim_t0 > 90) sim = null;
    if (initGL()) render3D(cv, view, vp, eye, t, hold, app.sys.battery.on_ac, sky, fog);

    // 地名: 事件・事故の印、駅(会社つき)、名前のある建物(ロゴつき)、川
    labels(cv, vp, view, eye, u, t);
    for (planes[0..n_planes]) |*p| {
        const q = planePos(p);
        if (project(vp, q, view)) |s| {
            if (p.cn > 0 and eye[1] > 100) _ = cv.text(s[0] + 7 * u, s[1] - 4 * u, 10 * u, AMBER, p.cs[0..p.cn], .{ .bold = true });
        }
    }
    // 欄が出ている間は、計器を内側へ寄せる
    const inner = [4]f32{ view[0] + (list_w + 10 * u) * panel, view[1], view[2] - (list_w + side_w + 20 * u) * panel, view[3] };
    hud(cv, inner, u, t, eye, at, night, app.cfg.reduce_motion);
    scope(cv, inner, u);
    if (sim) |si| simPanel(cv, inner, u, t, &news[si]);
    if (panel < 0.02) return;
    cv.save();
    defer cv.restore();
    cv.opacity(panel);
    // 戻る・全国巡回のオン・オフ・都市の一覧
    cv.rect(area[0], area[1], list_w, 26 * u, 0, Color.hex(0x0a0605).alpha(0.85));
    cv.rect(area[0], area[1], list_w, 26 * u, 0, ACC.alpha(0.18));
    cv.rectBorder(area[0], area[1], list_w, 26 * u, 0, .{ .a = 0 }, ACC.alpha(0.7), 1 * u);
    _ = cv.text(area[0] + list_w / 2, area[1] + 18 * u, 12 * u, INK, "◀ 作戦空間へ戻る", .{ .bold = true, .alignment = .center });
    hit(area[0], area[1], list_w, 26 * u, 0);
    const ty = area[1] + 32 * u;
    cv.rect(area[0], ty, list_w, 24 * u, 0, Color.hex(0x0a0605).alpha(0.85));
    cv.rectBorder(area[0], ty, list_w, 24 * u, 0, .{ .a = 0 }, if (tour) ORANGE.alpha(0.8) else DIM.alpha(0.5), 1 * u);
    _ = cv.text(area[0] + list_w / 2, ty + 16 * u, 11 * u, if (tour) INK else DIM, if (tour) "全国巡回 ON" else "全国巡回 OFF", .{ .bold = true, .alignment = .center });
    hit(area[0], ty, list_w, 24 * u, 4000);
    drawList(cv, .{ area[0], area[1] + 62 * u, list_w, area[3] - 62 * u }, u, hit);
    drawSide(cv, .{ area[0] + area[2] - side_w, area[1], side_w, area[3] }, u, t, hit);
}

/// 都市の一覧と右の欄の出具合(0〜1)と、最後にポインタが動いた時刻
var panel: f32 = 1;
var panel_t: f32 = -100;
var panel_step: f32 = 0;
/// 計器に出す速さ(km/h、目の動きから)
var speed: f32 = 0;
var eye_prev: [3]f32 = .{ 0, 0, 0 };

// ---------------------------------------------------------------------------
// 全国巡回: 現在地の都市から、まだ行っていないいちばん近い都市へ順に。全部行ったら最初から
// ---------------------------------------------------------------------------

var tour = true;
var visited: [400]bool = [_]bool{false} ** 400;
var city_t0: f32 = 0;

fn nextCity(app: *App) void {
    visited[city_sel] = true;
    const here = cities[city_sel];
    var best: ?usize = null;
    var bd: f32 = 1e9;
    for (cities[0..n_cities], 0..) |*ct, i| {
        if (visited[i]) continue;
        const d = @import("ame_lib").hazard.distKm(@floatCast(here.lat), @floatCast(here.lon), @floatCast(ct.lat), @floatCast(ct.lon));
        if (d < bd) {
            bd = d;
            best = i;
        }
    }
    const nx = best orelse blk: {
        @memset(&visited, false);
        break :blk (city_sel + 1) % @max(n_cities, 1);
    };
    selectCity(app, nx);
    // 巡回は止めずに、新しい街の上空から降りていく
    user_t = -100;
}

// ---------------------------------------------------------------------------
// 地名(3D の上に重ねる札)
// ---------------------------------------------------------------------------

/// 札どうしが重ならないように、描いた札の四角を覚えておく
var placed: [64][4]f32 = undefined;
pub var n_placed: usize = 0;
pub fn freeSpot(x: f32, y: f32, w: f32, h: f32) bool {
    for (placed[0..n_placed]) |q| if (x < q[0] + q[2] and x + w > q[0] and y < q[1] + q[3] and y + h > q[1]) return false;
    if (n_placed < placed.len) {
        placed[n_placed] = .{ x, y, w, h };
        n_placed += 1;
    }
    return true;
}

fn kindColor(k: NewsKind) Color {
    return switch (k) {
        .fire => Color.hex(0xff7a1a),
        .accident => Color.hex(0xffd21a),
        .crime => Color.hex(0xff3355),
    };
}

fn labels(cv: *gfx.Canvas, vp: Mat, view: [4]f32, eye: [3]f32, u: f32, t: f32) void {
    n_placed = 0;
    const oc = cv.clip;
    cv.setClip(view[0], view[1], view[2], view[3]);
    defer cv.clip = oc;
    const reach: f32 = if (fly.on and eye[1] < 150) 900 else cam_dist * 1.3;
    const near = struct {
        fn d(p: [2]f32, e: [3]f32) f32 {
            return std.math.hypot(p[0] - e[0], p[1] - e[2]);
        }
    }.d;
    // 事件・事故(いちばん上に。遠くても見える)
    for (news[0..n_news], 0..) |*nw, i| {
        if (!nw.loc) continue;
        const q = project(vp, .{ nw.p[0], 140, nw.p[1] }, view) orelse continue;
        const col = kindColor(nw.kind);
        const blink = 0.6 + 0.4 * @sin(t * 6 + @as(f32, @floatFromInt(i)));
        var lb: [64]u8 = undefined;
        const head = std.fmt.bufPrint(&lb, "⚠ {s}", .{citydata.kindName(@enumFromInt(@intFromEnum(nw.kind)))}) catch "";
        const w = 190 * u;
        if (!freeSpot(q[0] - 4 * u, q[1] - 30 * u, w, 30 * u)) continue;
        cv.rect(q[0] - 4 * u, q[1] - 30 * u, w, 30 * u, 0, Color.hex(0x120206).alpha(0.82));
        cv.rect(q[0] - 4 * u, q[1] - 30 * u, 3 * u, 30 * u, 0, col.alpha(blink));
        _ = cv.text(q[0] + 4 * u, q[1] - 18 * u, 10 * u, col, head, .{ .bold = true });
        _ = cv.text(q[0] + 4 * u, q[1] - 5 * u, 10 * u, INK, nw.title[0..nw.tn], .{ .max_w = w - 12 * u });
    }
    // 駅: 名前と会社の札(会社の色、ロゴ)
    for (stations[0..n_stations]) |*s| {
        if (near(s.p, eye) > reach or !inDisc(s.p)) continue;
        const q = project(vp, .{ s.p[0], 30, s.p[1] }, view) orelse continue;
        var w = 14 * u + cv.measure(s.name[0..s.n], 12 * u, true);
        for (s.ops) |oi| if (oi != 255) {
            w += cv.measure(citydata.ops[oi].short, 9 * u, true) + 24 * u;
        };
        if (!freeSpot(q[0] - 4 * u, q[1] - 12 * u, w, 18 * u)) continue;
        cv.rect(q[0] - 4 * u, q[1] - 12 * u, w, 18 * u, 0, Color.hex(0x0a0605).alpha(0.78));
        cv.rect(q[0] - 4 * u, q[1] - 12 * u, w, 1 * u, 0, RED.alpha(0.8));
        cv.rect(q[0] - 1 * u, q[1] - 6 * u, 5 * u, 5 * u, 2.5 * u, RED);
        var x = q[0] + 8 * u;
        x += cv.text(x, q[1] + 2 * u, 12 * u, INK, s.name[0..s.n], .{ .bold = true }) + 6 * u;
        for (s.ops) |oi| if (oi != 255) {
            const op = citydata.ops[oi];
            const col = Color.hex(op.color);
            const tw = cv.measure(op.short, 9 * u, true);
            const lt = logoTex(logoFor(op.site));
            cv.rect(x, q[1] - 9 * u, tw + (if (lt != 0) 18 * u else 8 * u), 13 * u, 2 * u, col.alpha(0.9));
            var tx = x + 4 * u;
            if (lt != 0) {
                cv.rect(x + 2 * u, q[1] - 8 * u, 11 * u, 11 * u, 2 * u, Color.hex(0xffffff));
                cv.image(lt, x + 2.5 * u, q[1] - 7.5 * u, 10 * u, 10 * u, 0);
                tx += 10 * u;
            }
            _ = cv.text(tx, q[1] + 1 * u, 9 * u, Color.hex(0xffffff), op.short, .{ .bold = true });
            x += tw + (if (lt != 0) 18 * u else 8 * u) + 4 * u;
        };
    }
    // 名前のある建物・施設: 近いもの 16 個まで(ロゴ・名前・種類)
    var pick: [16]u16 = undefined;
    var pd: [16]f32 = undefined;
    var np: usize = 0;
    for (places[0..n_places], 0..) |*pl, i| {
        const d = near(pl.p, eye);
        if (d > reach * 0.7 or !inDisc(pl.p)) continue;
        // 近い順に差し込む
        var k = np;
        if (np < pick.len) np += 1 else if (d >= pd[np - 1]) continue else k = np - 1;
        while (k > 0 and pd[k - 1] > d) : (k -= 1) {
            pick[k] = pick[k - 1];
            pd[k] = pd[k - 1];
        }
        pick[k] = @intCast(i);
        pd[k] = d;
    }
    for (pick[0..np]) |i| {
        const pl = &places[i];
        const top = project(vp, .{ pl.p[0], 45, pl.p[1] }, view) orelse continue;
        const lt = logoTex(pl.logo);
        const nw = cv.measure(pl.name[0..pl.n], 11 * u, true);
        const kw = cv.measure(pl.kind[0..pl.kn], 9 * u, false);
        const w = @max(nw, kw) + (if (lt != 0) 34 * u else 12 * u);
        const x = top[0] + 10 * u;
        const y = top[1] - 34 * u;
        if (!freeSpot(x, y, w, 28 * u)) continue;
        // 引き出し線と、角の括弧(ハッカー風)
        cv.line(top[0], top[1], x, y + 28 * u, 1 * u, ACC.alpha(0.6));
        cv.rect(top[0] - 2 * u, top[1] - 2 * u, 4 * u, 4 * u, 2 * u, ACC);
        cv.rect(x, y, w, 28 * u, 0, Color.hex(0x0a0605).alpha(0.8));
        cv.rect(x, y, 6 * u, 1 * u, 0, ACC);
        cv.rect(x, y, 1 * u, 6 * u, 0, ACC);
        cv.rect(x + w - 6 * u, y + 28 * u - 1 * u, 6 * u, 1 * u, 0, ACC);
        cv.rect(x + w - 1 * u, y + 22 * u, 1 * u, 6 * u, 0, ACC);
        var tx = x + 6 * u;
        if (lt != 0) {
            cv.rect(x + 4 * u, y + 4 * u, 20 * u, 20 * u, 3 * u, Color.hex(0xffffff));
            cv.image(lt, x + 6 * u, y + 6 * u, 16 * u, 16 * u, 0);
            tx = x + 28 * u;
        }
        _ = cv.text(tx, y + 13 * u, 11 * u, INK, pl.name[0..pl.n], .{ .bold = true });
        _ = cv.text(tx, y + 24 * u, 9 * u, if (pl.kn > 0) ACC.alpha(0.85) else DIM, if (pl.kn > 0) pl.kind[0..pl.kn] else "建物", .{});
    }
    // 川
    for (rivers[0..n_rivers]) |*rv| {
        if (near(rv.p, eye) > reach * 1.5 or !inDisc(rv.p)) continue;
        const q = project(vp, .{ rv.p[0], 4, rv.p[1] }, view) orelse continue;
        const w = cv.measure(rv.name[0..rv.n], 11 * u, true) + 22 * u;
        if (!freeSpot(q[0] - w / 2, q[1] - 10 * u, w, 16 * u)) continue;
        _ = cv.text(q[0] - w / 2, q[1] + 2 * u, 11 * u, Color.hex(0x4aa8ff), "〰", .{});
        _ = cv.text(q[0] - w / 2 + 16 * u, q[1] + 2 * u, 11 * u, Color.hex(0x9fd0ff), rv.name[0..rv.n], .{ .bold = true, .glow = 4 * u, .glow_color = Color.hex(0x0050ff).alpha(0.6) });
    }
}

// ---------------------------------------------------------------------------
// 巡回のカメラ: しばらく触らないと、区域(駅の周り)ごとに 俯瞰 → 街路 → 幹線道路 → 高い建物の正面 を見せ、
// 舞い上がって次の区域へ移る(1 区域でおよそ 65 秒)。場面の変わり目は、今の目の所から弧を描いてつなぐ
// ---------------------------------------------------------------------------

const Shot = enum {
    over,
    street,
    artery,
    tower,

    /// 秒(つなぎを含む)
    fn len(s: Shot) f32 {
        return switch (s) {
            .over => 17,
            .street => 18,
            .artery => 15,
            .tower => 15,
        };
    }
    /// 前の場面からのつなぎの秒
    fn blend(s: Shot) f32 {
        return switch (s) {
            .over => 7,
            .street => 6,
            .artery => 5,
            .tower => 6,
        };
    }
    fn name(s: Shot) []const u8 {
        return switch (s) {
            .over => "俯瞰",
            .street => "街路",
            .artery => "幹線道路",
            .tower => "建物の正面",
        };
    }
};

const Fly = struct {
    on: bool = false,
    shot: Shot = .over,
    /// 場面が始まってからの秒と、始まったときの目・見る所
    el: f32 = 0,
    from: [2][3]f32 = .{ .{ 0, 0, 0 }, .{ 0, 0, 0 } },
    /// 回る場面(俯瞰・建物)の、始まりの向き
    a0: f32 = 0,
    tower: [3]f32 = .{ 0, 0, 0 },
    // 道を走る場面: 線の番号・道のり・向きと、なめらかにした位置・見る所
    li: u32 = 0,
    s: f32 = 0,
    dir: f32 = 1,
    road: bool = false,
    p: [2]f32 = .{ 0, 0 },
    ride: [2][3]f32 = .{ .{ 0, 0, 0 }, .{ 0, 0, 0 } },
    goal: [2]f32 = .{ 0, 0 },
    eye: [3]f32 = .{ 0, 0, 0 },
    look: [3]f32 = .{ 0, 0, 0 },
    /// この都市で見た区域の数(駅の表が無いときに、次の都市へ移る目安)
    visits: u32 = 0,
};
var fly: Fly = .{};
/// この都市で順に巡る区域(駅の周り)。area_i より前は済み、area_i がいま向かっている所
const Area = struct { p: [2]f32, name: [36]u8, n: u8 };
var areas: [5]Area = undefined;
var n_areas: usize = 0;
var area_i: usize = 0;

/// 区域を選び直す: 今の所からも、選んだ区域どうしも 600 m より離れた、近い駅へつないでいく
fn pickAreas(from: [2]f32) void {
    n_areas = 0;
    area_i = 0;
    const far = struct {
        fn f(a: [2]f32, b: [2]f32) f32 {
            return std.math.hypot(a[0] - b[0], a[1] - b[1]);
        }
    }.f;
    var at = from;
    while (n_areas < areas.len) {
        var best: ?*const Station = null;
        var bd: f32 = 1e9;
        next: for (stations[0..n_stations]) |*s| {
            if (far(s.p, from) < 600) continue;
            for (areas[0..n_areas]) |*a| if (far(s.p, a.p) < 600) continue :next;
            const d = far(s.p, at);
            if (d < bd) {
                bd = d;
                best = s;
            }
        }
        const s = best orelse break;
        areas[n_areas] = .{ .p = s.p, .name = s.name, .n = s.n };
        n_areas += 1;
        at = s.p;
    }
}
const MIN_DIST: f32 = 30;

/// 飛ぶ道: 幅のある道(種類 0〜2)。細い道はビルが近すぎる
fn isRoad(L: Line) bool {
    return L.kind <= 2 and L.n >= 2 and L.len > 1;
}

fn norm2(v: [2]f32) [2]f32 {
    const l = std.math.hypot(v[0], v[1]);
    return if (l > 0) .{ v[0] / l, v[1] / l } else .{ 0, 0 };
}

const OnRoad = struct { li: u32, s: f32, d: f32 };

fn nearestRoad(p: [2]f32, kinds: [2]u8) ?OnRoad {
    var best: ?OnRoad = null;
    var bd: f32 = 1e12;
    for (net_lines.items, 0..) |L, k| if (isRoad(L) and L.kind >= kinds[0] and L.kind <= kinds[1]) {
        for (0..L.n) |j| {
            const q = net_pts.items[L.start + j];
            const d = (q[0] - p[0]) * (q[0] - p[0]) + (q[1] - p[1]) * (q[1] - p[1]);
            if (d < bd) {
                bd = d;
                best = .{ .li = @intCast(k), .s = net_cum.items[L.start + j], .d = @sqrt(d) };
            }
        }
    };
    return best;
}

/// 次の区域へ(駅の表が無ければ、同じ所のまま)
fn newGoal() void {
    fly.visits += 1;
    if (area_i < n_areas) area_i += 1;
    if (area_i >= n_areas and !(tour and n_areas > 0)) pickAreas(fly.goal); // 全国巡回の間は、済んだら次の都市へ
    if (area_i < n_areas) fly.goal = areas[area_i].p;
}

/// 線の端(交差点)に着いた: そこから出る道のうち、行き先へ向かうものへ乗り換える。来た道へは戻らない。無ければ折り返す
fn turnAtEnd() void {
    const L = net_lines.items[fly.li];
    const e = along(fly.li, if (fly.dir > 0) L.len else 0);
    const prev = along(fly.li, if (fly.dir > 0) @max(L.len - 10, 0) else @min(10, L.len));
    const in = norm2(.{ e[0] - prev[0], e[1] - prev[1] });
    const g = norm2(.{ fly.goal[0] - e[0], fly.goal[1] - e[1] });
    var best: f32 = -1e9;
    var pick: ?struct { li: u32, s: f32, dir: f32 } = null;
    for (net_lines.items, 0..) |M, k| if (k != fly.li and isRoad(M)) {
        for (0..M.n) |j| {
            const q = net_pts.items[M.start + j];
            if (@abs(q[0] - e[0]) > 14 or @abs(q[1] - e[1]) > 14) continue;
            for ([2]f32{ 1, -1 }) |d| {
                if ((d > 0 and j + 1 >= M.n) or (d < 0 and j == 0)) continue;
                const nq = net_pts.items[if (d > 0) M.start + j + 1 else M.start + j - 1];
                const v = norm2(.{ nq[0] - q[0], nq[1] - q[1] });
                const straight = v[0] * in[0] + v[1] * in[1];
                if (straight < -0.7) continue;
                // 行き先の方へ・なるべくまっすぐ・太い道を好み、少しだけ気まぐれに
                const score = (v[0] * g[0] + v[1] * g[1]) + straight * 0.3 + (2 - @as(f32, @floatFromInt(M.kind))) * 0.1 + rng.random().float(f32) * 0.6;
                if (score > best) {
                    best = score;
                    pick = .{ .li = @intCast(k), .s = net_cum.items[M.start + j], .dir = d };
                }
            }
        }
    };
    if (pick) |p| {
        fly.li = p.li;
        fly.s = p.s;
        fly.dir = p.dir;
    } else {
        fly.dir = -fly.dir;
        fly.s = std.math.clamp(fly.s, 0, L.len);
    }
}

/// 区域のそばの道に乗る。幅の種類は kinds、近くに無ければ ほかの幅でも
fn boardRoad(kinds: [2]u8) bool {
    const near = nearestRoad(fly.goal, kinds) orelse nearestRoad(fly.goal, .{ 0, 2 }) orelse return false;
    const r = if (near.d < 600) near else nearestRoad(fly.goal, .{ 0, 2 }) orelse return false;
    if (r.d > 600) return false;
    fly.li = r.li;
    fly.s = r.s;
    // 長く走れる方へ
    fly.dir = if (r.s < net_lines.items[r.li].len / 2) 1 else -1;
    fly.road = true;
    fly.p = along(r.li, r.s);
    fly.ride[0] = .{ fly.p[0], 0, fly.p[1] };
    const q = along(r.li, r.s + fly.dir * 40);
    fly.ride[1] = .{ q[0], 0, q[1] };
    return true;
}

/// 区域の近くの高い建物(30 m 以上)と、道の上から見られる向き
fn pickTower() bool {
    var best: f32 = 30;
    var found = false;
    for (meshes) |g| if (g.m != 0) {
        const d = std.math.hypot(g.tall[0] - fly.goal[0], g.tall[1] - fly.goal[1]);
        const score = g.tall[2] - d * 0.08;
        if (d > 1300 or g.tall[2] < 30 or (found and score <= best)) continue;
        best = score;
        found = true;
        fly.tower = g.tall;
    };
    if (!found) return false;
    var bd: f32 = 1e9;
    for (0..12) |i| {
        const a = @as(f32, @floatFromInt(i)) * std.math.tau / 12;
        const r = towerDist();
        const n = nearestRoad(.{ fly.tower[0] + @sin(a) * r, fly.tower[1] + @cos(a) * r }, .{ 0, 2 }) orelse return true;
        if (n.d < bd) {
            bd = n.d;
            fly.a0 = a;
        }
    }
    return true;
}
fn towerDist() f32 {
    return std.math.clamp(fly.tower[2] * 1.15, 70, 280);
}

/// 次の場面へ。道や高い建物が無い所では、その場面を飛ばす
fn startShot(want: Shot, still: bool) void {
    fly.el = 0;
    fly.from = .{ fly.eye, fly.look };
    fly.shot = if (still) .over else switch (want) {
        .over => .over,
        .street => if (boardRoad(.{ 2, 2 })) .street else return startShot(.tower, still),
        .artery => if (boardRoad(.{ 0, 0 })) .artery else return startShot(.tower, still),
        .tower => if (pickTower()) .tower else blk: {
            newGoal();
            break :blk .over;
        },
    };
    if (fly.shot == .over) fly.a0 = std.math.atan2(fly.eye[0] - fly.goal[0], fly.eye[2] - fly.goal[1]);
}

/// 道を走る: 線に沿って進み、交差点で曲がる。位置と向きはなめらかに追う
fn rideRoad(dt: f32, alt: f32, v: f32) [2][3]f32 {
    if (!fly.road or fly.li >= net_lines.items.len) {
        // 道の表が読み直された: いま居る所の道へ
        const r = nearestRoad(fly.p, .{ 0, 2 }) orelse return fly.ride;
        fly.li = r.li;
        fly.s = r.s;
        fly.road = true;
    }
    fly.s += fly.dir * v * dt;
    if (fly.s < 0 or fly.s > net_lines.items[fly.li].len) turnAtEnd();
    fly.p = along(fly.li, fly.s);
    const q = along(fly.li, std.math.clamp(fly.s + fly.dir * 45, 0, net_lines.items[fly.li].len));
    const d = norm2(.{ q[0] - fly.p[0], q[1] - fly.p[1] });
    const ke = @min(dt * 1.8, 1);
    const kl = @min(dt * 1.3, 1);
    const e = &fly.ride[0];
    const l = &fly.ride[1];
    e.* = .{ e[0] + (fly.p[0] - e[0]) * ke, alt, e[2] + (fly.p[1] - e[2]) * ke };
    // 線の端で先が無いときは今の向きのまま
    if (d[0] != 0 or d[1] != 0) l.* = .{ l[0] + (fly.p[0] + d[0] * 70 - l[0]) * kl, alt + 3, l[2] + (fly.p[1] + d[1] * 70 - l[2]) * kl };
    return fly.ride;
}

/// 1 コマ進める。eye0 / look0 は今のカメラ(そこから始める)。still = 動きを減らす設定: 俯瞰だけをゆっくり回す
fn stepFly(dt: f32, eye0: [3]f32, look0: [3]f32, still: bool) void {
    if (!fly.on) {
        fly = .{ .on = true, .eye = eye0, .look = look0, .goal = .{ look0[0], look0[2] } };
        // 触る前に向かっていた区域があれば、その続き
        if (area_i < n_areas) fly.goal = areas[area_i].p else newGoal();
        startShot(.over, still);
    }
    if (n_areas == 0 and n_stations > 0) { // 駅の表が後から届いた
        newGoal();
        startShot(.over, still);
    }
    fly.el += dt;
    if (fly.el > if (still) 60 else fly.shot.len()) {
        if (still or fly.shot == .tower) newGoal();
        startShot(switch (fly.shot) {
            .over => .street,
            .street => .artery,
            .artery => .tower,
            .tower => .over,
        }, still);
    }
    const want: [2][3]f32 = switch (fly.shot) {
        .over => blk: {
            const a = fly.a0 + fly.el * 0.05;
            break :blk .{ .{ fly.goal[0] + @sin(a) * 1050, 720, fly.goal[1] + @cos(a) * 1050 }, .{ fly.goal[0], 0, fly.goal[1] } };
        },
        .street => rideRoad(dt, 8, 11),
        .artery => rideRoad(dt, 16, 24),
        .tower => blk: {
            const h = fly.tower[2];
            const k = smooth(fly.el / Shot.len(.tower));
            const a = fly.a0 + (k - 0.5) * 0.5;
            const r = towerDist();
            break :blk .{ .{ fly.tower[0] + @sin(a) * r, @max(h * 0.3, 30) + h * 0.6 * k, fly.tower[1] + @cos(a) * r }, .{ fly.tower[0], h * (0.45 + 0.2 * k), fly.tower[1] } };
        },
    };
    const k = if (still) 1 else smooth(fly.el / fly.shot.blend());
    // つなぎの途中は、離れているほど高く弧を描く(建物をよける)
    const arc = @sin(k * std.math.pi) * std.math.clamp(std.math.hypot(want[0][0] - fly.from[0][0], want[0][2] - fly.from[0][2]) * 0.25, 70, 120);
    for (0..3) |i| {
        fly.eye[i] = fly.from[0][i] + (want[0][i] - fly.from[0][i]) * k;
        fly.look[i] = fly.from[1][i] + (want[1][i] - fly.from[1][i]) * k;
    }
    if (fly.shot != .over) fly.eye[1] += arc;
}
fn smooth(x: f32) f32 {
    const k = std.math.clamp(x, 0, 1);
    return k * k * (3 - 2 * k);
}

/// 鳥の目をやめる: 今の視点のまま、ふつうのカメラ(見下ろして回す)に引き継ぐ
fn stopFly() void {
    if (!fly.on) return;
    fly.on = false;
    const d = [3]f32{ fly.eye[0] - fly.look[0], fly.eye[1], fly.eye[2] - fly.look[2] };
    const dist = @sqrt(dot(d, d));
    cam_t = .{ fly.look[0], fly.look[2] };
    cam_dist = std.math.clamp(dist, MIN_DIST, 9000);
    dist_target = cam_dist;
    cam_pitch = std.math.clamp(std.math.asin(std.math.clamp(d[1] / @max(dist, 0.01), -1, 1)), 0.12, 1.45);
    cam_yaw = std.math.atan2(d[0], d[2]);
}

fn planePos(p: *const Plane) [3]f32 {
    const el = last_t - planes_t;
    const r = p.trk * std.math.pi / 180;
    return .{ p.p[0] + @sin(r) * p.spd * el, @max(p.alt, 30), p.p[1] - @cos(r) * p.spd * el };
}

fn moverPos(m: *const Mover, dur: f32) [2]f32 {
    // 駅・停留所の間: 届いてから dur 秒で次へ着く(止まっている間は a = b)
    const k = std.math.clamp((last_t - movers_t) / dur, 0, 0.95);
    return .{ m.a[0] + (m.b[0] - m.a[0]) * k, m.a[1] + (m.b[1] - m.a[1]) * k };
}

fn render3D(cv: *gfx.Canvas, view: [4]f32, vp: Mat, eye: [3]f32, t: f32, hold: bool, mirror: bool, sky: Color, fog: f32) void {
    if (hold) return cv.image(fb_tex, view[0], view[1], view[2], view[3], 0);
    const prev = beginFb(cv, view, sky);
    const h = prev.h;

    for ([_]c.GLuint{ prog_g, prog_b, prog_e, prog_n }) |pr| {
        c.glUseProgram(pr);
        c.glUniform3f(c.glGetUniformLocation(pr, "u_disc"), disc[0], disc[1], disc[2]);
    }
    // 建物を描く(up = -1 は、路面に映る逆さの街)
    const buildings = struct {
        fn f(up: f32) void {
            c.glUseProgram(prog_b);
            c.glUniform1f(c.glGetUniformLocation(prog_b, "u_up"), up);
            for (meshes) |g| if (g.m != 0 and g.n > 0) {
                c.glBindVertexArray(g.vao);
                c.glBindBuffer(c.GL_ELEMENT_ARRAY_BUFFER, g.ibo);
                c.glDrawElements(c.GL_TRIANGLES, g.n, c.GL_UNSIGNED_INT, null);
            };
        }
    }.f;
    c.glUseProgram(prog_b);
    c.glUniformMatrix4fv(c.glGetUniformLocation(prog_b, "u_vp"), 1, c.GL_FALSE, &vp);
    c.glUniform3f(c.glGetUniformLocation(prog_b, "u_eye"), eye[0], eye[1], eye[2]);
    c.glUniform2f(c.glGetUniformLocation(prog_b, "u_center"), cam_t[0], cam_t[1]);
    c.glUniform1f(c.glGetUniformLocation(prog_b, "u_time"), @mod(t, 1000));
    c.glUniform1f(c.glGetUniformLocation(prog_b, "u_fog"), fog);
    // 雨の日の低い所だけ、濡れた路面に街を映す(建物をもう 1 回描くので、電池の間はしない)
    const wet = wx.rain > 0.05 and eye[1] < 150 and mirror;
    if (wet) buildings(-1);

    // 地面の格子
    c.glUseProgram(prog_g);
    c.glUniform1f(c.glGetUniformLocation(prog_g, "u_wet"), if (wet) 1 - eye[1] / 150 else 0);
    if (wet) {
        c.glEnable(c.GL_BLEND);
        c.glBlendFunc(c.GL_SRC_ALPHA, c.GL_ONE_MINUS_SRC_ALPHA);
    }
    c.glUniformMatrix4fv(c.glGetUniformLocation(prog_g, "u_vp"), 1, c.GL_FALSE, &vp);
    c.glUniform2f(c.glGetUniformLocation(prog_g, "u_c"), cam_t[0], cam_t[1]);
    c.glUniform3f(c.glGetUniformLocation(prog_g, "u_sky"), sky.r, sky.g, sky.b);
    c.glBindVertexArray(quad_vao);
    c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);

    c.glDisable(c.GL_BLEND);

    // 建物
    c.glEnable(c.GL_POLYGON_OFFSET_FILL);
    c.glPolygonOffset(1, 2);
    buildings(1);
    c.glDisable(c.GL_POLYGON_OFFSET_FILL);
    // 輪郭の線(深度は見るが書かない。足して白く光らせる)
    c.glEnable(c.GL_BLEND);
    c.glBlendFunc(c.GL_ONE, c.GL_ONE);
    c.glDepthMask(c.GL_FALSE);
    c.glUseProgram(prog_e);
    c.glUniform1f(c.glGetUniformLocation(prog_e, "u_up"), 1);
    c.glUniformMatrix4fv(c.glGetUniformLocation(prog_e, "u_vp"), 1, c.GL_FALSE, &vp);
    c.glUniform3f(c.glGetUniformLocation(prog_e, "u_eye"), eye[0], eye[1], eye[2]);
    c.glUniform1f(c.glGetUniformLocation(prog_e, "u_fog"), fog);
    for (meshes) |g| if (g.m != 0 and g.ne > 0) {
        c.glBindVertexArray(g.vao);
        c.glBindBuffer(c.GL_ELEMENT_ARRAY_BUFFER, g.eibo);
        c.glDrawElements(c.GL_LINES, g.ne, c.GL_UNSIGNED_INT, null);
    };

    // 道・線路(細い線の帯。深度は書かない)
    if (net_gl.n > 0) {
        c.glUseProgram(prog_n);
        c.glUniformMatrix4fv(c.glGetUniformLocation(prog_n, "u_vp"), 1, c.GL_FALSE, &vp);
        c.glUniform1f(c.glGetUniformLocation(prog_n, "u_time"), @mod(t, 1000));
        c.glUniform3f(c.glGetUniformLocation(prog_n, "u_eye"), eye[0], eye[1], eye[2]);
        c.glUniform1f(c.glGetUniformLocation(prog_n, "u_fog"), fog);
        c.glUniform3f(c.glGetUniformLocation(prog_n, "u_sky"), sky.r, sky.g, sky.b);
        c.glBindVertexArray(net_gl.vao);
        c.glDrawArrays(c.GL_TRIANGLES, 0, net_gl.n);
    }

    // 動くもの: 近くは車体の形(線の箱)と灯り、遠くは光の点
    pbuf.clearRetainingCapacity();
    lbuf.clearRetainingCapacity();
    const e2 = [2]f32{ eye[0], eye[2] };
    for (cars[0..n_cars]) |*a| {
        const sg = std.math.sign(a.v);
        const d = dirOn(a.li, a.s, sg);
        // 左側通行: 進む向きの左の車線へ
        const L = net_lines.items[a.li];
        const lane: f32 = switch (L.kind) {
            0 => 2.3,
            1 => 1.8,
            else => 1.2,
        };
        const c0 = along(a.li, a.s);
        const p = [2]f32{ c0[0] + d[1] * lane, c0[1] - d[0] * lane };
        const dist = std.math.hypot(p[0] - e2[0], p[1] - e2[1]);
        if (dist < 650) {
            box(p, d, 0.25, 4.4, 1.8, 1.5, Color.hex(0xf2f4f8), 0.9);
            // 前照灯(白)・尾灯(赤)
            pt(p[0] + d[0] * 2.3, 0.8, p[1] + d[1] * 2.3, 1.6, Color.hex(0xffffff), 1);
            pt(p[0] - d[0] * 2.3, 0.8, p[1] - d[1] * 2.3, 1.3, Color.hex(0xff2a3a), 1);
        } else pt(p[0], 1.5, p[1], 8, Color.hex(0xf2f4f8), 0.8);
    }
    for (etrains[0..n_etrains]) |*a| {
        const sg = std.math.sign(a.v);
        // 6 両: 1 両 19 m、線路に沿って曲がる
        for (0..6) |j| {
            const sc = a.s - sg * (@as(f32, @floatFromInt(j)) * 20 + 10);
            const p = along(a.li, sc);
            if (std.math.hypot(p[0] - e2[0], p[1] - e2[1]) < 1500) {
                box(p, dirOn(a.li, sc, sg), 0.6, 19, 2.9, 3.6, Color.hex(0xffffff), 0.85);
            } else pt(p[0], 3, p[1], 9, Color.hex(0xffffff), 0.7);
        }
        const hp = along(a.li, a.s);
        pt(hp[0], 2, hp[1], 3, Color.hex(0xfff6d0), 1);
    }
    for (trains[0..n_trains]) |*m| {
        // 都営地下鉄(実データ): 路線の色の 6 両。駅の間はまっすぐ
        const p = moverPos(m, 100);
        const col = Color.hex(LINES[m.line][1]);
        const d = norm2(.{ m.b[0] - m.a[0], m.b[1] - m.a[1] });
        const dd = if (d[0] == 0 and d[1] == 0) [2]f32{ 1, 0 } else d;
        for (0..6) |j| {
            const k = @as(f32, @floatFromInt(j)) * 20 + 10;
            box(.{ p[0] - dd[0] * k, p[1] - dd[1] * k }, dd, 0.6, 19, 2.9, 3.6, col, 1);
        }
        pt(p[0], 5, p[1], 30, col, 0.5);
    }
    for (buses[0..n_buses]) |*m| {
        const p = moverPos(m, 60);
        const d = norm2(.{ m.b[0] - m.a[0], m.b[1] - m.a[1] });
        box(p, if (d[0] == 0 and d[1] == 0) .{ 1, 0 } else d, 0.3, 11, 2.5, 3.1, Color.hex(0x30ff80), 1);
        pt(p[0], 2, p[1], 6, Color.hex(0x30ff80), 0.6);
    }
    for (people[0..n_people]) |*p| pt(p.p[0], 1, p.p[1], 2.2, Color.hex(0xe8ecf2), 0.85);
    for (planes[0..n_planes]) |*p| {
        const q = planePos(p);
        pt(q[0], q[1], q[2], 30, AMBER, 1);
        // 地面への細い光の柱(点を並べて)
        var y: f32 = 0;
        while (y < q[1]) : (y += @max(q[1] / 24, 40)) pt(q[0], y, q[2], 3, AMBER, 0.25);
    }
    incidentPoints(t);
    // 雨: 目の周りの箱の中を落ちる筋(高い所ほど箱も筋も大きく)。電池の間は半分
    if (wx.rain > 0.05) {
        const n: usize = @intFromFloat(std.math.clamp(wx.rain * 300, 300, 1400) * @as(f32, if (mirror) 1 else 0.5));
        const b = std.math.clamp(eye[1] * 1.4, 50, 900);
        var r = std.Random.DefaultPrng.init(42);
        const rd = r.random();
        for (0..n) |_| {
            // 世界に固定した筋が、目の動きに合わせて箱を回り込む
            const x = eye[0] + @mod(rd.float(f32) * b * 2 - eye[0], b * 2) - b;
            const z = eye[2] + @mod(rd.float(f32) * b * 2 - eye[2], b * 2) - b;
            const y = eye[1] + @mod(rd.float(f32) * b * 1.2 - t * (14 + b * 0.3) - eye[1], b * 1.2) - b * 0.6;
            if (y < 0) continue;
            const col = Color.hex(0xc9d2e2);
            const v = [7]f32{ x, y, z, col.r, col.g, col.b, 0.05 };
            const top = [7]f32{ x + b * 0.002, y + b * 0.03, z, col.r, col.g, col.b, 0.34 };
            lbuf.appendSlice(&v) catch break;
            lbuf.appendSlice(&top) catch break;
        }
    }
    if (lbuf.items.len > 0) {
        c.glUseProgram(prog_l);
        c.glUniformMatrix4fv(c.glGetUniformLocation(prog_l, "u_vp"), 1, c.GL_FALSE, &vp);
        c.glBindVertexArray(lines_vao);
        c.glBindBuffer(c.GL_ARRAY_BUFFER, lines_vbo);
        c.glBufferData(c.GL_ARRAY_BUFFER, @intCast(lbuf.items.len * 4), lbuf.items.ptr, c.GL_STREAM_DRAW);
        c.glDrawArrays(c.GL_LINES, 0, @intCast(lbuf.items.len / 7));
    }
    if (pbuf.items.len > 0) {
        c.glUseProgram(prog_p);
        c.glUniformMatrix4fv(c.glGetUniformLocation(prog_p, "u_vp"), 1, c.GL_FALSE, &vp);
        // 世界の大きさ(m)→ 画素: 縦の画素数 / (2 tan(fov/2))
        c.glUniform1f(c.glGetUniformLocation(prog_p, "u_px"), @as(f32, @floatFromInt(h)) / (2 * @tan(@as(f32, 0.45))));
        c.glBindVertexArray(pts_vao);
        c.glBindBuffer(c.GL_ARRAY_BUFFER, pts_vbo);
        c.glBufferData(c.GL_ARRAY_BUFFER, @intCast(pbuf.items.len * 4), pbuf.items.ptr, c.GL_STREAM_DRAW);
        c.glDrawArrays(c.GL_POINTS, 0, @intCast(pbuf.items.len / 8));
    }
    endFb(cv, view, prev);
}

const Prev = struct { fb: c.GLint, vp: [4]c.GLint, h: c_int };
/// 3D を描く先(画面の外)に切り替えて、空の色で消す
pub fn beginFb(cv: *gfx.Canvas, view: [4]f32, sky: Color) Prev {
    cv.flush();
    const w: c_int = @intFromFloat(@max(view[2] * cv.scale, 1));
    var p: Prev = .{ .fb = 0, .vp = undefined, .h = @intFromFloat(@max(view[3] * cv.scale, 1)) };
    c.glGetIntegerv(c.GL_FRAMEBUFFER_BINDING, &p.fb);
    c.glGetIntegerv(c.GL_VIEWPORT, &p.vp);
    ensureFb(w, p.h);
    c.glBindFramebuffer(c.GL_FRAMEBUFFER, fb);
    c.glViewport(0, 0, w, p.h);
    c.glClearColor(sky.r, sky.g, sky.b, 1);
    c.glClearDepthf(1);
    c.glClear(c.GL_COLOR_BUFFER_BIT | c.GL_DEPTH_BUFFER_BIT);
    c.glEnable(c.GL_DEPTH_TEST);
    c.glDepthFunc(c.GL_LEQUAL);
    c.glDisable(c.GL_BLEND);
    return p;
}
/// 元の描く先に戻して、描いたものを画面に貼る
pub fn endFb(cv: *gfx.Canvas, view: [4]f32, p: Prev) void {
    c.glDepthMask(c.GL_TRUE);
    c.glDisable(c.GL_DEPTH_TEST);
    c.glBindVertexArray(0);
    c.glBindFramebuffer(c.GL_FRAMEBUFFER, @intCast(p.fb));
    c.glViewport(p.vp[0], p.vp[1], p.vp[2], p.vp[3]);
    c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
    cv.image(fb_tex, view[0], view[1], view[2], view[3], 0);
    cv.rectBorder(view[0], view[1], view[2], view[3], 0, .{ .a = 0 }, Color.hex(0x9aa0a8).alpha(0.3), 1);
}

/// 方位の目盛り(正面 hdg 度が真ん中)
pub fn compass(cv: *gfx.Canvas, mid: f32, cy: f32, u: f32, hdg: f32) void {
    var lb: [8]u8 = undefined;
    var k: f32 = -7;
    while (k <= 7) : (k += 1) {
        const deg = @round(hdg / 10) * 10 + k * 10;
        const off = (deg - hdg) / 70;
        const a = 1 - @abs(off);
        if (a <= 0) continue;
        const cx = mid + off * 220 * u;
        const n: i32 = @intFromFloat(@mod(deg, 360));
        const big = @mod(n, 30) == 0;
        cv.rect(cx, cy, 1 * u, if (big) 9 * u else 5 * u, 0, INK.alpha(0.7 * a));
        if (big) _ = cv.text(cx, cy + 22 * u, 10 * u, (if (n == 0) RED else INK).alpha(a), switch (n) {
            0 => "N",
            90 => "E",
            180 => "S",
            270 => "W",
            else => std.fmt.bufPrint(&lb, "{d:0>3}", .{@as(u32, @intCast(n))}) catch "",
        }, .{ .bold = true, .alignment = .center });
    }
    cv.rect(mid - 1 * u, cy - 8 * u, 2 * u, 14 * u, 0, RED);
}

/// 街に重ねる計器。左上 = 地名、中央上 = 方位、右上 = 時刻と位置、左下 = 巡る区域、中央下 = 字幕、右下 = 建物の数
fn hud(cv: *gfx.Canvas, v: [4]f32, u: f32, t: f32, eye: [3]f32, at: [3]f32, night: f32, still: bool) void {
    const x = v[0] + 24 * u;
    const xr = v[0] + v[2] - 24 * u;
    const mid = v[0] + v[2] / 2;
    const bot = v[1] + v[3];
    const name = if (n_cities > 0) cities[city_sel].name else "";
    const pref = if (n_cities > 0) cities[city_sel].pref else "";
    const here = if (fly.on) [2]f32{ eye[0], eye[2] } else [2]f32{ at[0], at[2] };
    var lb: [256]u8 = undefined;

    // 地名(大きく)と、いちばん近い駅
    _ = cv.text(x, v[1] + 30 * u, 10 * u, DIM, if (!fly.on) "手動" else std.fmt.bufPrint(&lb, "{s} · {s} · 触ると止まる", .{ if (tour) "全国巡回" else "巡回", fly.shot.name() }) catch "", .{ .bold = true });
    _ = cv.text(x, v[1] + 74 * u, 42 * u, INK, name, .{ .bold = true });
    var st: []const u8 = "";
    var bd: f32 = 1200;
    for (stations[0..n_stations]) |*s| {
        const d = std.math.hypot(s.p[0] - here[0], s.p[1] - here[1]);
        if (d < bd) {
            bd = d;
            st = s.name[0..s.n];
        }
    }
    _ = cv.text(x, v[1] + 96 * u, 14 * u, RED, std.fmt.bufPrint(&lb, "{s}{s}{s}{s}", .{ pref, if (st.len > 0) " — " else "", st, if (st.len > 0) "付近" else "" }) catch "", .{ .bold = true });

    const cy = v[1] + 24 * u;
    compass(cv, mid, cy, u, @mod(std.math.atan2(at[0] - eye[0], -(at[2] - eye[2])) * 180 / std.math.pi + 360, 360));

    // 時刻・天気・位置・高さ・速さ
    const jst = std.time.timestamp() + 9 * 3600;
    const day = std.time.epoch.EpochSeconds{ .secs = @intCast(jst) };
    const md = day.getEpochDay().calculateYearDay().calculateMonthDay();
    const s = @mod(jst, 86400);
    _ = cv.text(xr, v[1] + 48 * u, 28 * u, INK, std.fmt.bufPrint(&lb, "{d:0>2}:{d:0>2}:{d:0>2}", .{ @as(u32, @intCast(@divFloor(s, 3600))), @as(u32, @intCast(@divFloor(@mod(s, 3600), 60))), @as(u32, @intCast(@mod(s, 60))) }) catch "", .{ .bold = true, .alignment = .right });
    _ = cv.text(xr, v[1] + 66 * u, 10 * u, DIM, std.fmt.bufPrint(&lb, "{d}月{d}日 · 今は{s}", .{ md.month.numeric(), md.day_index + 1, if (night > 0.5) "夜" else "昼" }) catch "", .{ .bold = true, .alignment = .right });
    if (wx.ok) _ = cv.text(xr, v[1] + 82 * u, 10 * u, DIM, std.fmt.bufPrint(&lb, "{s} {d:.1}℃ · 雨 {d:.1}mm · 風 {d:.0}km/h", .{ wxName(wx.code), wx.temp, wx.rain, wx.wind }) catch "", .{ .alignment = .right });
    _ = cv.text(xr, v[1] + 102 * u, 11 * u, INK.alpha(0.85), std.fmt.bufPrint(&lb, "{d:.4}N  {d:.4}E", .{ lat0 - here[1] / plateau.M_PER_DEG_LAT, lon0 + here[0] / kx0 }) catch "", .{ .bold = true, .alignment = .right });
    _ = cv.text(xr, v[1] + 118 * u, 11 * u, ORANGE, std.fmt.bufPrint(&lb, "ALT {d:.0}m  SPD {d:.0}km/h", .{ eye[1], speed }) catch "", .{ .bold = true, .alignment = .right });

    // 巡る区域(再現を見せている間は、その札の場所)
    if (sim == null and n_areas > 0) {
        var y = bot - 34 * u - @as(f32, @floatFromInt(n_areas - 1)) * 18 * u;
        cv.rect(x - 8 * u, y - 36 * u, 200 * u, bot - 24 * u - (y - 36 * u), 2 * u, Color.hex(0x050304).alpha(0.66));
        _ = cv.text(x, y - 20 * u, 10 * u, RED, "巡回区域", .{ .bold = true });
        for (areas[0..n_areas], 0..) |*a, i| {
            const now = i == area_i and fly.on;
            const col = if (now) ORANGE else if (i < area_i) DIM else INK.alpha(0.6);
            _ = cv.text(x, y, 11 * u, col, std.fmt.bufPrint(&lb, "{d:0>2}", .{i + 1}) catch "", .{ .bold = true });
            _ = cv.text(x + 24 * u, y, 12 * u, col, a.name[0..a.n], .{ .bold = now, .max_w = 110 * u });
            _ = cv.text(x + 184 * u, y, 10 * u, col.alpha(if (now and !still) 0.65 + 0.35 * @sin(t * 5) else 1), if (i < area_i) "CLEAR" else if (now) "SCAN" else "WAIT", .{ .bold = true, .alignment = .right });
            y += 18 * u;
        }
    }

    // 建物の数(数え上げる)と、動いているものの数
    cv.rect(xr - 200 * u, bot - 182 * u, 208 * u, 158 * u, 2 * u, Color.hex(0x050304).alpha(0.66));
    n_shown = if (still) @floatFromInt(n_bldg) else n_shown + (@as(f32, @floatFromInt(n_bldg)) - n_shown) * 0.06;
    _ = cv.text(xr, bot - 34 * u, 40 * u, INK, thousands(@intFromFloat(@round(n_shown)), &lb), .{ .bold = true, .alignment = .right });
    _ = cv.text(xr, bot - 72 * u, 10 * u, RED, "建物 · PLATEAU", .{ .bold = true, .alignment = .right });
    const rows = [_]struct { []const u8, usize, []const u8 }{
        .{ "歩行者", n_people, "推定(時刻)" },
        .{ "車", n_cars, "推定(交通量)" },
        .{ "他の鉄道", n_etrains, "推定" },
        .{ "航空機", n_planes, "実況 ADS-B" },
        .{ "都営バス", n_buses, "実況 ODPT" },
        .{ "都営地下鉄", n_trains, "実況 ODPT" },
    };
    var y = bot - 92 * u;
    for (rows) |r| {
        if (r[1] == 0) continue;
        _ = cv.text(xr - 118 * u, y, 11 * u, INK.alpha(0.8), r[0], .{ .alignment = .right });
        _ = cv.text(xr - 74 * u, y, 11 * u, ORANGE, std.fmt.bufPrint(&lb, "{d}", .{r[1]}) catch "", .{ .bold = true, .alignment = .right });
        _ = cv.text(xr, y, 9 * u, DIM, r[2], .{ .alignment = .right });
        y -= 15 * u;
    }

    subtitle(cv, mid, bot - 46 * u, u, t, still);
    if (n_bldg == 0 and n_queue == 0) _ = cv.text(mid, v[1] + v[3] / 2, 14 * u, DIM, if (pid > 0) "PLATEAU の建物を読み込み中(初回は 1km 四方ごとに数十秒)" else "ame-city を起動できません", .{ .alignment = .center });
    // 操作と出典
    if (panel > 0.02) _ = cv.text(mid, cy + 42 * u, 10 * u, DIM.alpha(panel), "ドラッグで移動 · 右ドラッグで回転 · ホイールで寄る", .{ .alignment = .center });
    _ = cv.text(xr, bot - 10 * u, 9 * u, DIM, "3D都市モデル: 国土交通省 PLATEAU · 道路/線路 © OpenStreetMap contributors · 運行: 公共交通オープンデータセンター · 交通量: 交通量 API(国土交通省)の参考値を加工(内容の保証なし) · 航空機: adsb.lol · 天気: Open-Meteo", .{ .alignment = .right });
}
var n_shown: f32 = 0;

/// 3 桁ごとに区切る
fn thousands(n: usize, out: []u8) []const u8 {
    var d: [24]u8 = undefined;
    const s = std.fmt.bufPrint(&d, "{d}", .{n}) catch return "";
    var k: usize = 0;
    for (s, 0..) |ch, i| {
        if (i > 0 and (s.len - i) % 3 == 0) {
            out[k] = ',';
            k += 1;
        }
        out[k] = ch;
        k += 1;
    }
    return out[0..k];
}

/// 字幕: 街の今を 1 文ずつ、1 文字ずつ打ち出す(9 秒ごとに次の文。無い話は飛ばして地名の文に)
fn subtitle(cv: *gfx.Canvas, mid: f32, y: f32, u: f32, t: f32, still: bool) void {
    if (n_cities == 0 or n_bldg == 0) return;
    const el = @max(t - city_t0, 0);
    var nb: [32]u8 = undefined;
    var lb: [300]u8 = undefined;
    const ct = cities[city_sel];
    const line = switch (@as(u32, @intFromFloat(el / 9)) % 5) {
        1 => if (wx.ok) std.fmt.bufPrint(&lb, "いまの天気は{s}、気温 {d:.0}℃。風は {d:.0}km/h。", .{ wxName(wx.code), wx.temp, wx.wind }) else "",
        2 => if (n_trains > 0) std.fmt.bufPrint(&lb, "都営地下鉄 {d} 本と都営バス {d} 台の、いまの位置を重ねています。", .{ n_trains, n_buses }) else "",
        3 => if (fly.on and area_i < n_areas) std.fmt.bufPrint(&lb, "{s}の周辺を見ています。", .{areas[area_i].name[0..areas[area_i].n]}) else "",
        4 => if (n_obs > 0) blk: {
            var sum: f32 = 0;
            for (obs[0..n_obs]) |o| sum += o.v;
            break :blk std.fmt.bufPrint(&lb, "国道の交通量は 5 分あたり平均 {d:.0} 台(観測 {d} 点)。", .{ sum / @as(f32, @floatFromInt(n_obs)), n_obs });
        } else "",
        else => "",
    } catch "";
    const s = if (line.len > 0) line else std.fmt.bufPrint(&lb, "{s}{s}。このあたりの建物 {s} 棟を描いています。", .{ ct.pref, ct.name, thousands(n_bldg, &nb) }) catch return;
    // 1 秒に 16 文字
    var left: usize = if (still) s.len else @intFromFloat(@mod(el, 9) * 16);
    var n: usize = 0;
    while (n < s.len and left > 0) : (left -= 1) n += std.unicode.utf8ByteSequenceLength(s[n]) catch 1;
    n = @min(n, s.len);
    const w = cv.measure(s, 15 * u, true);
    const x = mid - w / 2;
    cv.rect(x - 14 * u, y - 19 * u, w + 28 * u, 28 * u, 0, Color.hex(0x050304).alpha(0.72));
    cv.rect(x - 14 * u, y - 19 * u, 2 * u, 28 * u, 0, RED);
    const tw = cv.text(x, y, 15 * u, INK, s[0..n], .{ .bold = true });
    if (n < s.len) cv.rect(x + tw + 3 * u, y - 13 * u, 7 * u, 15 * u, 0, ORANGE);
}

fn wxName(code: f32) []const u8 {
    const k: i32 = @intFromFloat(code);
    return switch (k) {
        0 => "快晴",
        1, 2 => "晴れ",
        3 => "くもり",
        45, 48 => "霧",
        51...57 => "霧雨",
        61...67, 80...82 => "雨",
        71...77, 85, 86 => "雪",
        95...99 => "雷雨",
        else => "",
    };
}

fn drawList(cv: *gfx.Canvas, r: [4]f32, u: f32, hit: HitFn) void {
    list_rect = r;
    list_scroll += (list_target - list_scroll) * 0.3;
    cv.rect(r[0], r[1], r[2], r[3], 0, Color.hex(0x0a0605).alpha(0.85));
    cv.rectBorder(r[0], r[1], r[2], r[3], 0, .{ .a = 0 }, ACC.alpha(0.3), 1);
    const oc = cv.clip;
    cv.setClip(r[0], r[1], r[2], r[3]);
    defer cv.clip = oc;
    const rh = 20 * u;
    var y = r[1] + 6 * u - list_scroll;
    var last_pref: []const u8 = "";
    var total: f32 = 0;
    for (cities[0..n_cities], 0..) |*ct, i| {
        if (!std.mem.eql(u8, ct.pref, last_pref)) {
            last_pref = ct.pref;
            if (y > r[1] - rh and y < r[1] + r[3]) _ = cv.text(r[0] + 8 * u, y + 14 * u, 10 * u, AMBER, ct.pref, .{ .bold = true });
            y += rh;
            total += rh;
        }
        if (y > r[1] - rh and y < r[1] + r[3]) {
            const sel = i == city_sel;
            if (sel) cv.rect(r[0] + 2, y, r[2] - 4, rh - 2, 0, ACC.alpha(0.25));
            _ = cv.text(r[0] + 20 * u, y + 14 * u, 12 * u, if (sel) INK else INK.alpha(0.75), ct.name, .{ .bold = sel });
            hit(r[0], y, r[2], rh, 1000 + i);
        }
        y += rh;
        total += rh;
    }
    list_max = @max(total - r[3] + 12 * u, 0);
}
var list_max: f32 = 0;

/// 現在地にいちばん近い都市を選び、現在地が都市の中(15km 以内)ならそこを真ん中に
/// 決まった都市で開く(「日本」の地図から降りる)
pub fn open(app: *App, i: usize) void {
    auto_done = true;
    on = true;
    selectCity(app, i);
}

fn goHere(app: *App) void {
    auto_done = true;
    const h = hz.here orelse return;
    var best: usize = city_sel;
    var bd: f32 = 1e9;
    for (cities[0..n_cities], 0..) |*ct, i| {
        const d = @import("ame_lib").hazard.distKm(h[0], h[1], @floatCast(ct.lat), @floatCast(ct.lon));
        if (d < bd) {
            bd = d;
            best = i;
        }
    }
    selectCity(app, best);
    if (bd < 15) cam_t = toXZ(h[0], h[1]);
}

/// 札・一覧を押した(0 = 戻るは ops.zig が処理する)。1000+ 都市、2000+ ニュース、3000+ カメラ、4000 全国巡回
pub fn click(app: *App, idx: usize) void {
    panel_t = last_t;
    if (idx == 4000) {
        tour = !tour;
        return;
    }
    if (idx >= 3000 and idx < 3000 + n_cams) {
        cam_sel = idx - 3000;
        cams[cam_sel].failed = false;
        return;
    }
    if (idx >= 2000 and idx < 2000 + n_news) return goNews(idx - 2000);
    if (idx < 1000 or idx - 1000 >= n_cities) return;
    auto_done = true;
    selectCity(app, idx - 1000);
}

/// ニュースを押した: その場所へ寄って、起きたことを再現する(1 分半)。場所の分からないものは都市の真ん中
fn goNews(i: usize) void {
    stopFly();
    sim = i;
    sim_t0 = last_t;
    const nw = &news[i];
    cam_t = if (nw.loc) nw.p else .{ 0, 0 };
    dist_target = 420;
    cam_pitch = 0.5;
    // 見ている間は飛び始めない(1 分ほど)
    user_t = last_t + 60;
}

fn selectCity(app: *App, i: usize) void {
    city_sel = i;
    lat0 = cities[city_sel].lat;
    lon0 = cities[city_sel].lon;
    // 原点が変わるので建物・道を作り直し、ame-city も新しい場所で動かし直す
    for (&meshes) |*g| freeMesh(g);
    freeMesh(&net_gl);
    net_pts.clearRetainingCapacity();
    net_cum.clearRetainingCapacity();
    net_lines.clearRetainingCapacity();
    clearData();
    gen +%= 1;
    cam_t = .{ 0, 0 };
    view_written = .{ 0, 0 };
    dist_target = 1800;
    fly.on = false;
    fly.visits = 0;
    city_t0 = last_t;
    user_t = last_t; // 新しい街は、まず上から見せてから飛び始める
    start(app);
}

pub const BTN_RIGHT = 0x111;

pub fn pointer(ev: surface.PointerEvent, t: f32) bool {
    if (ev.kind != .leave) panel_t = t;
    const in_view = ev.x >= area_last[0] and ev.y >= area_last[1] and ev.x < area_last[0] + area_last[2] and ev.y < area_last[1] + area_last[3];
    const in_list = panel > 0.02 and ev.x >= list_rect[0] and ev.y >= list_rect[1] and ev.x < list_rect[0] + list_rect[2] and ev.y < list_rect[1] + list_rect[3];
    switch (ev.kind) {
        .press => if (in_view) {
            drag = if (ev.button == BTN_RIGHT) 2 else 1;
            drag_xy = .{ ev.x, ev.y };
            user_t = t;
            return true;
        },
        .release => {
            drag = 0;
        },
        .leave => drag = 0,
        .motion, .enter => if (drag != 0) {
            const dx = ev.x - drag_xy[0];
            const dy = ev.y - drag_xy[1];
            drag_xy = .{ ev.x, ev.y };
            user_t = t;
            if (drag == 2) {
                cam_yaw -= dx * 0.006;
                cam_pitch = std.math.clamp(cam_pitch + dy * 0.004, 0.12, 1.45);
            } else {
                // 画面の右・奥の向きに、寄り具合に合わせて動かす
                const k = cam_dist / @max(area_last[3], 1) * 1.1;
                const cy = @cos(cam_yaw);
                const sy = @sin(cam_yaw);
                cam_t[0] -= (dx * cy - dy * sy / @max(@sin(cam_pitch), 0.3)) * k;
                cam_t[1] -= (-dx * sy - dy * cy / @max(@sin(cam_pitch), 0.3)) * k;
            }
            return true;
        },
        .scroll => {
            if (in_list) {
                list_target = std.math.clamp(list_target + ev.scroll * 4, 0, list_max);
                return true;
            }
            if (in_view) {
                dist_target = std.math.clamp(dist_target * @exp(ev.scroll * 0.01), MIN_DIST, 9000);
                user_t = t;
                return true;
            }
        },
    }
    return false;
}

// ---------------------------------------------------------------------------
// 事件・事故の印と再現(3D の光の点)
// ---------------------------------------------------------------------------

fn hash01(i: u32) f32 {
    var x = i *% 2654435761;
    x ^= x >> 15;
    x *%= 2246822519;
    x ^= x >> 13;
    return @as(f32, @floatFromInt(x & 0xffff)) / 65535;
}

fn ring(cp: [2]f32, r: f32, y: f32, n: usize, col: Color, a: f32, size: f32) void {
    for (0..n) |k| {
        const ang = @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(n)) * std.math.tau;
        pt(cp[0] + @cos(ang) * r, y, cp[1] + @sin(ang) * r, size, col, a);
    }
}

fn incidentPoints(t: f32) void {
    for (news[0..n_news], 0..) |*nw, i| {
        if (!nw.loc) continue;
        const col = kindColor(nw.kind);
        // 光の柱と、地面に広がる輪
        var y: f32 = 0;
        while (y < 140) : (y += 7) pt(nw.p[0], y, nw.p[1], 7, col, 0.55);
        const k = @mod(t * 0.6 + @as(f32, @floatFromInt(i)) * 0.3, 1);
        ring(nw.p, 15 + 70 * k, 0.6, 28, col, (1 - k) * 0.9, 7);
        if (sim == i) simPoints(nw, t - sim_t0, t);
    }
}

/// 再現(推定): 火事は炎と風に流れる煙、事故・事件は規制線。どれも周りから緊急車両が駆けつける
fn simPoints(nw: *const NewsItem, el: f32, t: f32) void {
    const p = nw.p;
    switch (nw.kind) {
        .fire => {
            const wr = wx.wdir * std.math.pi / 180;
            const wind = [2]f32{ -@sin(wr), @cos(wr) };
            for (0..50) |k| {
                const s = hash01(@intCast(k));
                const ph = @mod(s * 7 + t * (0.9 + s * 0.6), 1);
                const ang = s * std.math.tau * 3;
                pt(p[0] + @cos(ang) * 10 * (1 - ph), ph * 40, p[1] + @sin(ang) * 10 * (1 - ph), 16 * (1 - ph) + 3, Color.mix(Color.hex(0xffe066), Color.hex(0xff2a00), ph), 0.9);
            }
            for (0..70) |k| {
                const s = hash01(@intCast(k + 100));
                const ph = @mod(s * 5 + t * 0.12, 1);
                const spread = 10 + ph * 50;
                const drift = ph * (60 + wx.wind * 8);
                pt(p[0] + wind[0] * drift + (s - 0.5) * spread, 35 + ph * 260, p[1] + wind[1] * drift + (hash01(@intCast(k + 300)) - 0.5) * spread, 30 + ph * 50, Color.hex(0x8a8f99), 0.3 * (1 - ph));
            }
        },
        .accident, .crime => {
            // 規制線(黄と黒の点線)
            for (0..40) |k| {
                const ang = @as(f32, @floatFromInt(k)) / 40 * std.math.tau;
                pt(p[0] + @cos(ang) * 55, 1.2, p[1] + @sin(ang) * 55, 6, if (k % 2 == 0) Color.hex(0xffd21a) else Color.hex(0x202020), 0.95);
            }
        },
    }
    // 緊急車両: 4 方向の 900 m 先から、35 秒かけて駆けつける。赤と青(火事は赤と白)の回転灯
    const k = std.math.clamp(el / 35, 0, 1);
    const e = 1 - (1 - k) * (1 - k) * (1 - k);
    for (0..4) |i| {
        const ang = @as(f32, @floatFromInt(i)) * std.math.pi / 2 + 0.5;
        const d = [2]f32{ @cos(ang), @sin(ang) };
        const from = [2]f32{ p[0] + d[0] * 900, p[1] + d[1] * 900 };
        const to = [2]f32{ p[0] + d[0] * 30, p[1] + d[1] * 30 };
        const q = [2]f32{ from[0] + (to[0] - from[0]) * e, from[1] + (to[1] - from[1]) * e };
        const lit = @mod(@floor(t * 6) + @as(f32, @floatFromInt(i)), 2) == 0;
        const alt = if (nw.kind == .fire) Color.hex(0xffffff) else Color.hex(0x2a6bff);
        const col = if (lit) Color.hex(0xff1830) else alt;
        pt(q[0], 2.5, q[1], 14, col, 1);
        pt(q[0], 2.5, q[1], 50, col, 0.3);
    }
}

/// 再現している間の札(見ている画面の左下)
fn simPanel(cv: *gfx.Canvas, v: [4]f32, u: f32, t: f32, nw: *const NewsItem) void {
    const w = @min(420 * u, v[2] - 24 * u);
    const h = 78 * u;
    const x = v[0] + 12 * u;
    const y = v[1] + v[3] - h - 50 * u;
    const col = kindColor(nw.kind);
    cv.rect(x, y, w, h, 0, Color.hex(0x05020a).alpha(0.88));
    cv.rectBorder(x, y, w, h, 0, .{ .a = 0 }, col.alpha(0.8), 1 * u);
    var lb: [96]u8 = undefined;
    _ = cv.text(x + 10 * u, y + 16 * u, 10 * u, col, std.fmt.bufPrint(&lb, "SIMULATION // {s}の再現(推定)", .{citydata.kindName(@enumFromInt(@intFromEnum(nw.kind)))}) catch "", .{ .bold = true });
    _ = cv.text(x + w - 10 * u, y + 16 * u, 10 * u, col.alpha(0.6 + 0.4 * @sin(t * 5)), "● LIVE", .{ .bold = true, .alignment = .right });
    _ = cv.text(x + 10 * u, y + 36 * u, 13 * u, INK, nw.title[0..nw.tn], .{ .bold = true, .max_w = w - 20 * u });
    var ab: [32]u8 = undefined;
    _ = cv.text(x + 10 * u, y + 54 * u, 10 * u, DIM, std.fmt.bufPrint(&lb, "{s} · {s} · {s}", .{ if (nw.loc) nw.place[0..nw.pn] else "場所不明(都市の中心)", ago(nw.t, &ab), nw.src[0..nw.sn] }) catch "", .{ .max_w = w - 20 * u });
    const k = std.math.clamp((t - sim_t0) / 90, 0, 1);
    cv.rect(x + 10 * u, y + h - 12 * u, (w - 20 * u), 3 * u, 0, col.alpha(0.2));
    cv.rect(x + 10 * u, y + h - 12 * u, (w - 20 * u) * k, 3 * u, 0, col);
}

fn ago(ts: i64, out: []u8) []const u8 {
    if (ts <= 0) return "";
    const s = std.time.timestamp() - ts;
    if (s < 3600) return std.fmt.bufPrint(out, "{d}分前", .{@max(@divFloor(s, 60), 1)}) catch "";
    if (s < 86400) return std.fmt.bufPrint(out, "{d}時間前", .{@divFloor(s, 3600)}) catch "";
    return std.fmt.bufPrint(out, "{d}日前", .{@divFloor(s, 86400)}) catch "";
}

// ---------------------------------------------------------------------------
// 右の欄: ライブカメラ・事件と事故・運行情報・混雑(ハッカーの監視卓のように)
// ---------------------------------------------------------------------------

fn sideHeader(cv: *gfx.Canvas, x: f32, y: f32, w: f32, u: f32, tag: []const u8, title: []const u8, col: Color) void {
    cv.rect(x, y, w, 20 * u, 0, col.alpha(0.12));
    cv.rect(x, y, 3 * u, 20 * u, 0, col);
    const tw = cv.text(x + 8 * u, y + 14 * u, 10 * u, col, tag, .{ .bold = true });
    _ = cv.text(x + 16 * u + tw, y + 14 * u, 10 * u, INK.alpha(0.8), title, .{});
}

fn drawSide(cv: *gfx.Canvas, r: [4]f32, u: f32, t: f32, hit: HitFn) void {
    cv.rect(r[0], r[1], r[2], r[3], 0, Color.hex(0x0a0605).alpha(0.88));
    cv.rectBorder(r[0], r[1], r[2], r[3], 0, .{ .a = 0 }, ACC.alpha(0.3), 1);
    const oc = cv.clip;
    cv.setClip(r[0], r[1], r[2], r[3]);
    defer cv.clip = oc;
    const x = r[0] + 6 * u;
    const w = r[2] - 12 * u;
    const bottom = r[1] + r[3];
    var y = r[1] + 6 * u;
    var lb: [200]u8 = undefined;
    const city = if (n_cities > 0) cities[city_sel].name else "";

    // ---- ライブカメラ ----
    sideHeader(cv, x, y, w, u, "LIVE CAM", std.fmt.bufPrint(&lb, "ライブカメラ · {s}", .{city}) catch "", Color.hex(0xff3355));
    y += 24 * u;
    const vh = w * 9 / 16;
    cv.rect(x, y, w, vh, 0, Color.hex(0x000000));
    const ok_video = if (@import("ops.zig").cityVideo()) |p| blk: {
        if (p.tex == 0 or p.w <= 0 or p.h <= 0) break :blk false;
        const ar = @as(f32, @floatFromInt(p.w)) / @as(f32, @floatFromInt(p.h));
        const dw = @min(w, vh * ar);
        const dh = dw / ar;
        cv.image(p.tex, x + (w - dw) / 2, y + (vh - dh) / 2, dw, dh, 0);
        break :blk true;
    } else false;
    if (!ok_video) {
        if (cam_sel < n_cams and camTex(&cams[cam_sel]) != 0) {
            cv.image(cams[cam_sel].tex, x, y, w, vh, 0);
        } else _ = cv.text(x + w / 2, y + vh / 2, 11 * u, DIM, if (n_cams == 0) "ライブカメラを探しています…" else "映像に接続中…", .{ .alignment = .center });
    }
    // 走査線・角の括弧・REC・時刻・カメラ名
    var sy: f32 = y;
    while (sy < y + vh) : (sy += 3 * u) cv.rect(x, sy, w, 1 * u, 0, Color.hex(0x000000).alpha(0.18));
    for ([_][2]f32{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 }, .{ 1, 1 } }) |cn| {
        const cx = x + cn[0] * (w - 14 * u);
        const cy = y + cn[1] * (vh - 14 * u);
        cv.rect(cx, cy + (if (cn[1] > 0) 13 * u else 0), 14 * u, 1.5 * u, 0, ACC);
        cv.rect(cx + (if (cn[0] > 0) 12.5 * u else 0), cy, 1.5 * u, 14 * u, 0, ACC);
    }
    if (n_cams > 0) {
        cv.rect(x + 10 * u, y + 10 * u, 7 * u, 7 * u, 3.5 * u, Color.hex(0xff2040).alpha(if (@mod(t, 1.2) < 0.7) 1 else 0.2));
        _ = cv.text(x + 22 * u, y + 17 * u, 10 * u, INK, std.fmt.bufPrint(&lb, "REC · CAM-{d:0>2}{s}", .{ cam_sel + 1, if (ok_video) " · LIVE" else " · STILL" }) catch "", .{ .bold = true });
        const now = @mod(std.time.timestamp() + 9 * 3600, 86400);
        _ = cv.text(x + w - 10 * u, y + 17 * u, 10 * u, INK, std.fmt.bufPrint(&lb, "{d:0>2}:{d:0>2}:{d:0>2} JST", .{ @divFloor(now, 3600), @divFloor(@mod(now, 3600), 60), @mod(now, 60) }) catch "", .{ .bold = true, .alignment = .right });
        if (cam_sel < n_cams) {
            cv.rect(x, y + vh - 20 * u, w, 20 * u, 0, Color.hex(0x000000).alpha(0.6));
            _ = cv.text(x + 8 * u, y + vh - 6 * u, 10 * u, INK, cams[cam_sel].title[0..cams[cam_sel].tn], .{ .max_w = w - 16 * u });
        }
        hit(x, y, w, vh, 3000 + (cam_sel + 1) % n_cams);
    }
    y += vh + 4 * u;
    if (n_cams > 1) {
        const tw = (w - 3 * 4 * u) / 4;
        const th = tw * 9 / 16;
        for (cams[0..n_cams], 0..) |*cm, i| {
            const tx = x + @as(f32, @floatFromInt(i)) * (tw + 4 * u);
            cv.rect(tx, y, tw, th, 0, Color.hex(0x000000));
            if (camTex(cm) != 0) cv.image(cm.tex, tx, y, tw, th, 0);
            cv.rectBorder(tx, y, tw, th, 0, .{ .a = 0 }, if (i == cam_sel) ACC else ACC.alpha(0.25), if (i == cam_sel) 1.5 * u else 1 * u);
            _ = cv.text(tx + 3 * u, y + th - 3 * u, 8 * u, INK, std.fmt.bufPrint(&lb, "{d:0>2}", .{i + 1}) catch "", .{ .bold = true });
            hit(tx, y, tw, th, 3000 + i);
        }
        y += th + 4 * u;
    }
    y += 6 * u;

    // ---- 事件・事故 ----
    sideHeader(cv, x, y, w, u, "INCIDENT", std.fmt.bufPrint(&lb, "事件・事故 · {s} · 直近 2 日", .{city}) catch "", Color.hex(0xff7a1a));
    y += 24 * u;
    const inc_end = bottom - 150 * u;
    if (n_news == 0) {
        _ = cv.text(x + 4 * u, y + 12 * u, 10 * u, DIM, "報道はありません(Google ニュース)", .{});
        y += 20 * u;
    }
    for (news[0..n_news], 0..) |*nw, i| {
        if (y + 38 * u > inc_end or i >= 6) break;
        const col = kindColor(nw.kind);
        if (sim == i) cv.rect(x, y, w, 36 * u, 0, col.alpha(0.16));
        cv.rect(x, y, 3 * u, 36 * u, 0, col);
        const kn = citydata.kindName(@enumFromInt(@intFromEnum(nw.kind)));
        const kw = cv.measure(kn, 9 * u, true) + 8 * u;
        cv.rect(x + 7 * u, y + 4 * u, kw, 13 * u, 2 * u, col.alpha(0.9));
        _ = cv.text(x + 11 * u, y + 14 * u, 9 * u, Color.hex(0x000000), kn, .{ .bold = true });
        _ = cv.text(x + 11 * u + kw, y + 14 * u, 10.5 * u, INK, nw.title[0..nw.tn], .{ .bold = true, .max_w = w - kw - 16 * u });
        var ab: [32]u8 = undefined;
        _ = cv.text(x + 11 * u, y + 30 * u, 9 * u, DIM, std.fmt.bufPrint(&lb, "{s}{s} · {s} · {s}", .{ if (nw.loc) "◎ " else "", if (nw.loc) nw.place[0..nw.pn] else "場所不明", ago(nw.t, &ab), nw.src[0..nw.sn] }) catch "", .{ .max_w = w - 16 * u });
        hit(x, y, w, 36 * u, 2000 + i);
        y += 38 * u;
    }
    y += 4 * u;

    // ---- 運行情報 ----
    sideHeader(cv, x, y, w, u, "RAIL", "運行情報 · この地方(Yahoo!路線情報)", Color.hex(0xffd21a));
    y += 24 * u;
    const rail_end = bottom - 86 * u;
    if (n_delays == 0) {
        _ = cv.text(x + 4 * u, y + 12 * u, 10 * u, DIM, "遅れ・運休の情報はありません", .{});
        y += 20 * u;
    }
    for (delays[0..n_delays], 0..) |*d, di| {
        if (y + 26 * u > rail_end or di >= 5) break;
        const st = d.status[0..d.sn];
        const bad = std.mem.indexOf(u8, st, "見合わせ") != null or std.mem.indexOf(u8, st, "運休") != null;
        const col = if (bad) Color.hex(0xff3355) else if (std.mem.indexOf(u8, st, "遅") != null) Color.hex(0xff9a1a) else Color.hex(0xffd21a);
        const sw = cv.measure(st, 9 * u, true) + 8 * u;
        cv.rect(x + 2 * u, y + 2 * u, sw, 13 * u, 2 * u, col.alpha(0.9));
        _ = cv.text(x + 6 * u, y + 12 * u, 9 * u, Color.hex(0x000000), st, .{ .bold = true });
        _ = cv.text(x + 8 * u + sw, y + 12 * u, 10.5 * u, INK, d.line[0..d.ln], .{ .bold = true, .max_w = w - sw - 10 * u });
        _ = cv.text(x + 6 * u, y + 24 * u, 9 * u, DIM, d.text[0..d.tn], .{ .max_w = w - 10 * u });
        y += 28 * u;
    }
    y += 4 * u;

    // ---- 混雑(国道の交通量から推定) ----
    sideHeader(cv, x, y, w, u, "TRAFFIC", "混雑 · 国道の交通量から推定(JARTIC)", ACC);
    y += 24 * u;
    var top: [4]usize = undefined;
    var nt: usize = 0;
    for (obs[0..n_obs], 0..) |o, i| {
        if (o.v < 150) continue;
        var k = nt;
        if (nt < top.len) nt += 1 else if (o.v <= obs[top[nt - 1]].v) continue else k = nt - 1;
        while (k > 0 and obs[top[k - 1]].v < o.v) : (k -= 1) top[k] = top[k - 1];
        top[k] = i;
    }
    if (nt == 0) _ = cv.text(x + 4 * u, y + 12 * u, 10 * u, DIM, if (n_obs == 0) "観測点のデータを待っています" else "目立った混雑はありません", .{});
    for (top[0..nt]) |i| {
        if (y + 14 * u > bottom) break;
        const o = obs[i];
        // いちばん近い駅の名前で場所を示す
        var nm: []const u8 = "国道";
        var bd: f32 = 2500;
        for (stations[0..n_stations]) |*s| {
            const d = std.math.hypot(s.p[0] - o.p[0], s.p[1] - o.p[1]);
            if (d < bd) {
                bd = d;
                nm = s.name[0..s.n];
            }
        }
        const lvl: []const u8 = if (o.v >= 350) "渋滞" else if (o.v >= 250) "混雑" else "やや多い";
        const col = if (o.v >= 350) Color.hex(0xff3355) else if (o.v >= 250) Color.hex(0xff9a1a) else Color.hex(0xffd21a);
        _ = cv.text(x + 4 * u, y + 11 * u, 10 * u, col, lvl, .{ .bold = true });
        _ = cv.text(x + 48 * u, y + 11 * u, 10 * u, INK, std.fmt.bufPrint(&lb, "{s}付近", .{nm}) catch "", .{ .max_w = w - 140 * u });
        cv.rect(x + w - 88 * u, y + 4 * u, 50 * u, 6 * u, 0, col.alpha(0.2));
        cv.rect(x + w - 88 * u, y + 4 * u, 50 * u * std.math.clamp(o.v / 450, 0, 1), 6 * u, 0, col);
        _ = cv.text(x + w - 2 * u, y + 11 * u, 9 * u, DIM, std.fmt.bufPrint(&lb, "{d:.0}台", .{o.v}) catch "", .{ .alignment = .right });
        y += 16 * u;
    }
}

// ---------------------------------------------------------------------------
// 照準の枠: 四隅の括弧
// ---------------------------------------------------------------------------

pub fn scope(cv: *gfx.Canvas, v: [4]f32, u: f32) void {
    const m = 8 * u;
    const L = 22 * u;
    for ([_][2]f32{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 }, .{ 1, 1 } }) |cn| {
        const x = v[0] + m + cn[0] * (v[2] - 2 * m);
        const y = v[1] + m + cn[1] * (v[3] - 2 * m);
        const sx: f32 = if (cn[0] > 0) -1 else 1;
        const sy: f32 = if (cn[1] > 0) -1 else 1;
        cv.rect(@min(x, x + sx * L), y - (if (sy < 0) 1 * u else 0), L, 1 * u, 0, INK.alpha(0.6));
        cv.rect(x - (if (sx < 0) 1 * u else 0), @min(y, y + sy * L), 1 * u, L, 0, INK.alpha(0.6));
    }
}
