// オペレーションスペースの「日本」: 日本列島の立体の地形(黒と橙の夜景)の上を、カメラが順に巡る 3D 地図。
// 地形と境界は ame-nippon が用意したファイルを読む(この画面の間だけ動かす)。計算は lib/nippon.zig。
// 地形はタイルごとに 1 枚の標高のテクスチャで、頂点シェーダが格子を持ち上げる(遠いタイルほど粗い格子)。
// 触るとその視点のまま止まり、15 秒触らないとまた巡る。
// 出来事: 気象庁の警報・地震・津波・噴火(ame-nippon の live)と、緊急地震速報(opshazard の P2P地震情報)。
// 重い順に、まだ見ていないものから巡り、緊急のものは割り込む。文は気象庁のまま出し、輪・柱・噴煙・津波の壁は「イメージ」と断る。
const std = @import("std");
const c = @import("../c.zig");
const gfx = @import("../gfx/gfx.zig");
const Color = @import("../gfx/anim.zig").Color;
const sys = @import("../platform/sys.zig");
const np = @import("ame_lib").nippon;
const jma = @import("ame_lib").jma;
const roads = @import("ame_lib").roads;
const incident = @import("ame_lib").incident;
const hz = @import("opshazard.zig");
const App = @import("../core/app.zig").App;
const surface = @import("../core/surface.zig");
const city = @import("opscity.zig");

pub var on: bool = false;

const ca = std.heap.c_allocator;
const RED = Color.hex(0xff3b28);
const INK = Color.hex(0xf7efe8);
const DIM = Color.hex(0xa08b80);
const AMBER = Color.hex(0xffb340);
const GOLD = Color.hex(0xffe08a);
const ORANGE = Color.hex(0xff6a1f);
const SKY = Color.hex(0x050304);
const SPAN: f32 = @floatCast(np.SPAN);

pub fn setOn(app: *App, v: bool) void {
    if (v == on) return;
    on = v;
    if (v) {
        city.loadCities();
        cam = overview;
        dist_target = cam.dist;
        // まず全体を 5 秒見せてから、出来事へ
        fly = .{ .on = true, .staying = true, .el = STAY - 5 };
        cur = OVERVIEW;
        visits.clearRetainingCapacity();
        first = true;
        next_build = 0;
        user_t = -100;
        note_len = 0;
        load_i = 0;
        fd = sys.spawnReader(&.{"ame-nippon"}, &pid) orelse -1;
        if (fd < 0) return;
        app.loop.add(fd, c.EPOLLIN | c.EPOLLHUP, app, onRead) catch {
            _ = c.close(fd);
            fd = -1;
        };
    } else {
        stopReader(app);
        stopShot(app);
        if (shot.tex != 0) c.glDeleteTextures(1, &shot.tex);
        shot = .{};
        freeAll();
    }
}

// ---------------------------------------------------------------------------
// ame-nippon の行を受け取る
// ---------------------------------------------------------------------------

var fd: c_int = -1;
var pid: c_int = 0;
/// 行の途中まで(live の行は、大きな地震で数十 KB になる)
var inbuf: std.ArrayListUnmanaged(u8) = .{};
/// 地形を取っている間の進み(取り終わったら 0)
var load_i: u32 = 0;
var load_n: u32 = 1;
var note: [64]u8 = undefined;
var note_len: usize = 0;

fn stopReader(app: *App) void {
    if (fd >= 0) {
        app.loop.remove(fd);
        _ = c.close(fd);
        fd = -1;
    }
    if (pid > 0) _ = c.kill(pid, c.SIGTERM);
    pid = 0;
    inbuf.clearAndFree(ca);
}

fn onRead(ctx: *anyopaque, f: c_int, _: u32) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    var tmp: [32768]u8 = undefined;
    const n = c.read(f, &tmp, tmp.len);
    if (n <= 0) {
        if (n < 0 and std.c._errno().* == @intFromEnum(std.posix.E.AGAIN)) return;
        return stopReader(app);
    }
    if (inbuf.items.len > 8 << 20) inbuf.clearRetainingCapacity();
    inbuf.appendSlice(ca, tmp[0..@intCast(n)]) catch return;
    var at: usize = 0;
    while (std.mem.indexOfScalarPos(u8, inbuf.items, at, '\n')) |e| : (at = e + 1) handle(inbuf.items[at..e]);
    std.mem.copyForwards(u8, inbuf.items, inbuf.items[at..]);
    inbuf.shrinkRetainingCapacity(inbuf.items.len - at);
}

fn handle(line: []const u8) void {
    if (std.mem.startsWith(u8, line, "{\"k\":\"live\"")) {
        // 新しいものが読めてから、古いものを捨てる
        var na = std.heap.ArenaAllocator.init(ca);
        const v = std.json.parseFromSliceLeaky(jma.Live, na.allocator(), line, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return na.deinit();
        if (live_ar) |*o| o.deinit();
        live_ar = na;
        live = v;
        live_new = true;
        next_build = 0;
        return;
    }
    if (std.mem.startsWith(u8, line, "{\"k\":\"cams\"")) {
        var na = std.heap.ArenaAllocator.init(ca);
        const v = std.json.parseFromSliceLeaky(jma.Cams, na.allocator(), line, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return na.deinit();
        if (cams_ar) |*o| o.deinit();
        cams_ar = na;
        cams = v.c;
        next_build = 0;
        return;
    }
    if (std.mem.startsWith(u8, line, "{\"k\":\"road\"")) {
        var na = std.heap.ArenaAllocator.init(ca);
        const v = std.json.parseFromSliceLeaky(roads.Roads, na.allocator(), line, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return na.deinit();
        if (road_ar) |*o| o.deinit();
        road_ar = na;
        road = v;
        road_new = true;
        // 巡る所は最初に決めて、あとは台数だけ新しくする(見ている途中で行き先が入れ替わらないように)
        if (road_n == 0) road_n = roads.stops(road.p, 70, &road_stops);
        next_build = 0;
        return;
    }
    if (std.mem.startsWith(u8, line, "{\"k\":\"inc\"")) {
        var na = std.heap.ArenaAllocator.init(ca);
        const v = std.json.parseFromSliceLeaky(incident.Incidents, na.allocator(), line, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return na.deinit();
        if (inc_ar) |*o| o.deinit();
        inc_ar = na;
        inc = v;
        next_build = 0;
        return;
    }
    const Line = struct { k: []const u8, path: []const u8 = "", i: u32 = 0, n: u32 = 1, s: []const u8 = "" };
    const p = std.json.parseFromSlice(Line, ca, line, .{ .ignore_unknown_fields = true }) catch return;
    defer p.deinit();
    const v = p.value;
    if (std.mem.eql(u8, v.k, "dem")) {
        load_i = 0;
        note_len = 0;
        const path = ca.dupe(u8, v.path) catch return;
        const th = std.Thread.spawn(.{}, readDem, .{ path, gen }) catch return ca.free(path);
        th.detach();
    } else if (std.mem.eql(u8, v.k, "geo")) {
        const b = std.fs.cwd().readFileAlloc(ca, v.path, 32 << 20) catch return;
        if (np.readGeo(b)) |_| {
            if (geo) |o| ca.free(o);
            geo = b;
            geo_new = true;
        } else ca.free(b);
        if (reg == null) reg = beside(v.path, "reg.bin");
        if (coast.len == 0) if (beside(v.path, "coast.bin")) |cb| {
            if (cb.len % @sizeOf(np.Coast) == 0) coast = cb else ca.free(cb);
        };
        live_new = true;
        next_build = 0;
    } else if (std.mem.eql(u8, v.k, "load")) {
        load_i = @max(load_i, v.i);
        load_n = @max(v.n, 1);
    } else if (std.mem.eql(u8, v.k, "err")) {
        note_len = (std.fmt.bufPrint(&note, "地形を取れません({s})。1 分後にやり直します", .{v.s[0..@min(v.s.len, 20)]}) catch "").len;
    }
}

// ---------------------------------------------------------------------------
// 火山の監視カメラ: 近づいたら、今の画像を窓に出す(ame-nippon cam <番号> から受け取り、保存しない)
// ---------------------------------------------------------------------------

/// 火災・事故・事件(新しい順)
var inc_ar: ?std.heap.ArenaAllocator = null;
var inc: incident.Incidents = .{};

/// 国道の交通量
var road_ar: ?std.heap.ArenaAllocator = null;
var road: roads.Roads = .{};
var road_new = false;
var road_stops: [12]i32 = undefined;
var road_n: usize = 0;
/// 柱の濃さ(災害を見ている間は薄く)
var road_a: f32 = 0;
/// 昇る光の時刻(動きを減らす設定では止まる)
var road_t: f32 = 0;

/// 同じ火山のカメラは続いて並ぶ
var cams_ar: ?std.heap.ArenaAllocator = null;
var cams: []const jma.Cam = &.{};
const Shot = struct {
    /// 出したいカメラと、その火山の中の何台目か
    v: u32 = 0,
    sel: usize = 0,
    fd: c_int = -1,
    pid: c_int = 0,
    buf: std.ArrayListUnmanaged(u8) = .{},
    done: bool = false,
    asked: f32 = -1000,
    failed: bool = false,
    /// カメラが休止中。tries = この火山で、休止中を飛ばした台数
    off: bool = false,
    tries: usize = 0,
    /// 今貼ってある画像
    tex: c.GLuint = 0,
    tex_v: u32 = 0,
    aspect: f32 = 9.0 / 16.0,
    time: i64 = 0,
    /// 窓の濃さと場所
    a: f32 = 0,
    box: [4]f32 = .{ 0, 0, 0, 0 },
};
var shot: Shot = .{};
/// 配信元の画像は 2 分ごと(取れなかったときは 1 分でやり直す)
const SHOT_EVERY = 120;

fn volcanoOf(cm: jma.Cam) u32 {
    return cm.v / 100;
}

/// その所の火山(12km 以内でいちばん近いもの)のカメラ
fn camsAt(p: [2]f32) []const jma.Cam {
    var best: usize = 0;
    var bd: f32 = 12;
    for (cams, 0..) |cm, i| {
        const d = std.math.hypot(cm.x - p[0], cm.z - p[1]);
        if (d < bd) {
            bd = d;
            best = i;
        }
    }
    if (bd >= 12) return &.{};
    var e = best;
    while (e < cams.len and volcanoOf(cams[e]) == volcanoOf(cams[best])) e += 1;
    return cams[best..e];
}

fn stopShot(app: *App) void {
    if (shot.fd >= 0) {
        app.loop.remove(shot.fd);
        _ = c.close(shot.fd);
        shot.fd = -1;
    }
    if (shot.pid > 0) _ = c.kill(shot.pid, c.SIGTERM);
    shot.pid = 0;
    shot.done = false;
    shot.buf.clearAndFree(ca);
}

fn askShot(app: *App, v: u32, t: f32) void {
    stopShot(app);
    shot.v = v;
    shot.asked = t;
    shot.failed = false;
    shot.off = false;
    var nb: [12:0]u8 = undefined;
    const n = std.fmt.bufPrintZ(&nb, "{d}", .{v}) catch return;
    shot.fd = sys.spawnReader(&.{ "ame-nippon", "cam", n.ptr }, &shot.pid) orelse -1;
    if (shot.fd < 0) return;
    app.loop.add(shot.fd, c.EPOLLIN | c.EPOLLHUP, app, onShot) catch stopShot(app);
}

fn onShot(ctx: *anyopaque, f: c_int, _: u32) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    var tmp: [65536]u8 = undefined;
    while (true) {
        const n = c.read(f, &tmp, tmp.len);
        if (n < 0 and std.c._errno().* == @intFromEnum(std.posix.E.AGAIN)) return;
        if (n <= 0) break;
        if (shot.buf.items.len > 16 << 20) break;
        shot.buf.appendSlice(ca, tmp[0..@intCast(n)]) catch break;
    }
    // 全部届いた(か、失敗して終わった)。貼るのは次に描くとき
    app.loop.remove(f);
    _ = c.close(f);
    shot.fd = -1;
    shot.pid = 0;
    shot.done = true;
}

/// 届いた画像をテクスチャに
fn takeShot() bool {
    const b = shot.buf.items;
    const e = std.mem.indexOfScalar(u8, b, '\n') orelse return false;
    const p = std.json.parseFromSlice(jma.Shot, ca, b[0..e], .{ .ignore_unknown_fields = true }) catch return false;
    defer p.deinit();
    const s = p.value;
    if (s.w == 0 and s.v == shot.v) {
        shot.off = true;
        return true;
    }
    if (s.w == 0 or s.h == 0 or s.w > 1920 or s.h > 1920 or b.len - e - 1 != @as(usize, s.w) * s.h * 4) return false;
    if (shot.tex != 0) c.glDeleteTextures(1, &shot.tex);
    shot.tex = gfx.uploadImage(b[e + 1 ..].ptr, @intCast(s.w), @intCast(s.h));
    shot.tex_v = s.v;
    shot.time = s.t;
    shot.aspect = @as(f32, @floatFromInt(s.h)) / @as(f32, @floatFromInt(s.w));
    return true;
}

/// どのカメラを出すかを決めて、要るときだけ取りに行く。飛んでいる間は、着く先のものを先に
fn stepShot(app: *App, view: [4]f32, u: f32, t: f32, dt: f32) void {
    if (shot.done) {
        shot.failed = !takeShot();
        shot.done = false;
        shot.buf.clearAndFree(ca);
    }
    const there = if (fly.on) switch (cur.kind) {
        .place, .volcano, .erupt => true,
        else => false,
    } else cam.dist < 300;
    const set: []const jma.Cam = if (there) camsAt(if (fly.on) cur.p else cam.p) else &.{};
    const same = set.len > 0 and volcanoOf(set[0]) == shot.v / 100;
    if (set.len > 0 and !same and shot.a < 0.02) {
        // 来るたびに、違うカメラを
        shot.sel = if (fly.on) visits.get(cur.key) orelse 0 else 0;
        shot.tries = 0;
        askShot(app, set[shot.sel % set.len].v, t);
    } else if (same) {
        if (shot.off and fly.on and shot.tries + 1 < set.len) {
            shot.sel += 1;
            shot.tries += 1;
        }
        const v = set[shot.sel % set.len].v;
        if (v != shot.v or (shot.fd < 0 and t - shot.asked > @as(f32, if (shot.failed) 60 else SHOT_EVERY))) askShot(app, v, t);
    }
    const show = same and cam.dist < 300 and std.math.hypot(set[0].x - cam.p[0], set[0].z - cam.p[1]) < 40;
    shot.a = if (app.cfg.reduce_motion) (if (show) 1 else 0) else std.math.clamp(shot.a + (if (show) dt else -dt) * 3.5, 0, 1);
    const w = @min(400 * u, view[2] * 0.3);
    shot.box = .{ view[0] + view[2] - 24 * u - w, view[1] + 172 * u + (1 - np.smooth(shot.a)) * 14 * u, w, w * shot.aspect + 40 * u };
}

fn shotWindow(cv: *gfx.Canvas, vp: city.Mat, view: [4]f32, ex: f32, u: f32, hit: city.HitFn) void {
    if (shot.a < 0.02) return;
    const set = for (cams, 0..) |cm, i| {
        if (cm.v == shot.v) break camsAt(.{ cams[i].x, cams[i].z });
    } else return;
    const i = shot.sel % set.len;
    const cm = set[i];
    const b = shot.box;
    const ih = b[3] - 40 * u;
    cv.save();
    defer cv.restore();
    cv.opacity(np.smooth(shot.a));
    // 山から窓への線
    if (city.project(vp, lift(cm.x, cm.z, ground(cm.x, cm.z), ex), view)) |p| if (p[0] < b[0]) {
        const y = b[1] + ih * 0.5;
        cv.line(p[0], p[1], b[0] - 40 * u, y, 1 * u, ORANGE.alpha(0.5));
        cv.line(b[0] - 40 * u, y, b[0], y, 1 * u, ORANGE.alpha(0.5));
    };
    cv.rect(b[0], b[1], b[2], b[3], 0, Color.hex(0x0a0605).alpha(0.92));
    const have = shot.tex != 0 and shot.tex_v == cm.v and !shot.off;
    if (have) cv.image(shot.tex, b[0], b[1], b[2], ih, 0) else _ = cv.text(b[0] + b[2] / 2, b[1] + ih / 2 + 4 * u, 12 * u, DIM, if (shot.off) "休止中(最新 1 時間の画像はありません)" else if (shot.failed) "画像を受け取れません。1 分後にやり直します" else "画像を受信中", .{ .alignment = .center });
    cv.rectBorder(b[0], b[1], b[2], b[3], 0, .{ .a = 0 }, ORANGE.alpha(0.6), 1 * u);
    var lb: [160]u8 = undefined;
    const y = b[1] + ih;
    _ = cv.text(b[0] + 10 * u, y + 17 * u, 12 * u, INK, std.fmt.bufPrint(&lb, "{s}  {s}", .{ cm.m, cm.name }) catch "", .{ .bold = true, .max_w = b[2] - 130 * u });
    if (have) {
        // 配信はいつも 10〜20 分遅れ。それより古ければ赤で
        const old = std.time.timestamp() - shot.time > 45 * 60;
        const s: u32 = @intCast(@mod(shot.time + 9 * 3600, 86400));
        _ = cv.text(b[0] + b[2] - 10 * u, y + 17 * u, 11 * u, if (old) RED else AMBER, std.fmt.bufPrint(&lb, "{s}{d:0>2}:{d:0>2} の画像", .{ if (old) "古い画像 " else "", s / 3600, s % 3600 / 60 }) catch "", .{ .bold = true, .alignment = .right });
    }
    _ = cv.text(b[0] + 10 * u, y + 32 * u, 9 * u, DIM, "画像: 気象庁 火山監視カメラ · 2 分ごとの静止画", .{});
    if (set.len > 1) _ = cv.text(b[0] + b[2] - 10 * u, y + 32 * u, 9 * u, DIM.lighten(0.25), std.fmt.bufPrint(&lb, "{d} / {d}  押すと次へ", .{ i + 1, set.len }) catch "", .{ .alignment = .right });
    hit(b[0], b[1], b[2], b[3], 500);
}

/// geo.bin の隣のファイル
fn beside(path: []const u8, name: []const u8) ?[]u8 {
    var d = std.fs.cwd().openDir(std.fs.path.dirname(path) orelse return null, .{}) catch return null;
    defer d.close();
    return d.readFileAlloc(ca, name, 32 << 20) catch null;
}

// ---------------------------------------------------------------------------
// 地形のデータ
// ---------------------------------------------------------------------------

/// 読み終えたファイル(別の糸から)。gen は、画面を閉じた後に届いたものを捨てるため
var ready = std.atomic.Value(?*Loaded).init(null);
var gen: u32 = 0;
const Loaded = struct { b: []u8, gen: u32 };

fn readDem(path: []const u8, g: u32) void {
    defer ca.free(path);
    const b = std.fs.cwd().readFileAlloc(ca, path, np.demBytes(np.NX * np.NY)) catch return;
    const l = ca.create(Loaded) catch return ca.free(b);
    l.* = .{ .b = b, .gen = g };
    if (ready.swap(l, .acq_rel)) |o| freeLoaded(o);
}
fn freeLoaded(l: *Loaded) void {
    ca.free(l.b);
    ca.destroy(l);
}

/// GPU へ送っている途中のファイル(送り終えたら手放す)
var dem: ?[]u8 = null;
/// 送り終えた枚数。1 コマに UPLOAD 枚ずつ(画面が止まらないように)
var n_up: usize = 0;
const UPLOAD = 4;
var tiles: [np.NX * np.NY][2]u16 = undefined;
var n_tiles: usize = 0;
var ready_t: f32 = 0;

/// カメラと印の高さを決めるための、粗い標高(タイルごとに LOW × LOW)
const LOW = 65;
var low: []f16 = &.{};
var low_at: [np.NX * np.NY]?u16 = .{null} ** (np.NX * np.NY);

/// 地図の点(km)の標高(m)
fn ground(x: f32, z: f32) f32 {
    const c0 = np.corner(np.X0, np.Y0);
    const px = (x - c0[0]) / SPAN;
    const pz = (z - c0[1]) / SPAN;
    if (!(px >= 0 and pz >= 0 and px < np.NX and pz < np.NY)) return 0;
    const t = low_at[@as(usize, @intFromFloat(pz)) * np.NX + @as(usize, @intFromFloat(px))] orelse return 0;
    const u = (px - @floor(px)) * (LOW - 1);
    const v = (pz - @floor(pz)) * (LOW - 1);
    const i: usize = @min(@as(usize, @intFromFloat(u)), LOW - 2);
    const j: usize = @min(@as(usize, @intFromFloat(v)), LOW - 2);
    const h = low[@as(usize, t) * LOW * LOW ..][0 .. LOW * LOW];
    const fu = u - @as(f32, @floatFromInt(i));
    const fv = v - @as(f32, @floatFromInt(j));
    const a = h[j * LOW + i] * (1 - fu) + h[j * LOW + i + 1] * fu;
    const b = h[(j + 1) * LOW + i] * (1 - fu) + h[(j + 1) * LOW + i + 1] * fu;
    return @max(a * (1 - fv) + b * fv, 0);
}

fn takeDem(t: f32) void {
    if (ready.swap(null, .acq_rel)) |l| {
        defer ca.destroy(l);
        const d = np.readDem(l.b);
        if (l.gen != gen or d == null or tex != 0) {
            ca.free(l.b);
        } else {
            dem = l.b;
            n_tiles = d.?.tiles.len;
            n_up = 0;
            low = ca.alloc(f16, n_tiles * LOW * LOW) catch &.{};
            for (d.?.tiles, 0..) |id, i| {
                tiles[i] = id;
                if (low.len == 0) continue;
                low_at[@as(usize, id[1] - np.Y0) * np.NX + (id[0] - np.X0)] = @intCast(i);
                for (0..LOW) |y| for (0..LOW) |x| {
                    low[(i * LOW + y) * LOW + x] = d.?.data[(i * np.RES + y * np.TILE / (LOW - 1)) * np.RES + x * np.TILE / (LOW - 1)];
                };
            }
            c.glGenTextures(1, &tex);
            c.glBindTexture(c.GL_TEXTURE_2D_ARRAY, tex);
            c.glTexStorage3D(c.GL_TEXTURE_2D_ARRAY, 1, c.GL_R16F, np.RES, np.RES, @intCast(n_tiles));
            c.glTexParameteri(c.GL_TEXTURE_2D_ARRAY, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
            c.glTexParameteri(c.GL_TEXTURE_2D_ARRAY, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
            c.glTexParameteri(c.GL_TEXTURE_2D_ARRAY, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
            c.glTexParameteri(c.GL_TEXTURE_2D_ARRAY, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
            makeLights();
        }
    }
    if (dem) |b| {
        const d = np.readDem(b).?;
        c.glBindTexture(c.GL_TEXTURE_2D_ARRAY, tex);
        c.glPixelStorei(c.GL_UNPACK_ALIGNMENT, 1);
        const end = @min(n_up + UPLOAD, n_tiles);
        while (n_up < end) : (n_up += 1) {
            const one = d.data[n_up * np.RES * np.RES ..][0 .. np.RES * np.RES];
            c.glTexSubImage3D(c.GL_TEXTURE_2D_ARRAY, 0, 0, 0, @intCast(n_up), np.RES, np.RES, 1, c.GL_RED, c.GL_HALF_FLOAT, @ptrCast(one.ptr));
        }
        if (n_up == n_tiles) {
            ca.free(b);
            dem = null;
            ready_t = t;
        }
    }
}

// ---------------------------------------------------------------------------
// GL
// ---------------------------------------------------------------------------

// どのシェーダも、見ている所(u_c)から離れるほど下げて、地球の丸みを付ける(半径 6371km)
const VS_LAND =
    \\#version 300 es
    \\precision highp float; precision highp sampler2DArray;
    \\layout(location=0) in vec3 a_p; // 0 … 1 の格子と、裾(1 = 下げる。粗さの違う隣との隙間をふさぐ)
    \\uniform sampler2DArray u_h; uniform mat4 u_vp; uniform vec4 u_t; uniform vec2 u_c; uniform float u_ex;
    \\out vec2 v_uv; out vec3 v_p;
    \\void main(){
    \\  v_uv = (a_p.xy * 256.0 + 0.5) / 257.0;
    \\  float h = max(textureLod(u_h, vec3(v_uv, u_t.w), 0.0).r, 0.0) * 0.001 * u_ex;
    \\  vec2 w = u_t.xy + a_p.xy * u_t.z, d = w - u_c;
    \\  v_p = vec3(w.x, h - dot(d, d) / 12742.0 - a_p.z * (0.5 + u_ex * 0.3), w.y);
    \\  gl_Position = u_vp * vec4(v_p, 1.0);
    \\}
;
/// 地面と海に沿って広がる輪(地震の波)
const RINGS = "\n" ++
    \\uniform vec4 u_rg[4]; // 中心(km)・半径(km)・強さ
    \\uniform vec3 u_rc[4]; uniform float u_rw;
    \\vec3 rings(vec2 p){
    \\  vec3 c = vec3(0.0);
    \\  for (int i = 0; i < 4; i++) {
    \\    float d = (length(p - u_rg[i].xy) - u_rg[i].z) / u_rw;
    \\    c += u_rc[i] * u_rg[i].w * (exp(-d * d) + 0.22 * step(d, 0.0) * exp(min(d, 0.0) * 0.12));
    \\  }
    \\  return c;
    \\}
++ "\n";

const FS_LAND =
    \\#version 300 es
    \\precision highp float; precision highp sampler2DArray;
    \\in vec2 v_uv; in vec3 v_p;
    \\uniform sampler2DArray u_h; uniform vec4 u_t; uniform vec3 u_eye; uniform vec3 u_sky; uniform float u_fog; uniform float u_iso;
    \\uniform highp usampler2DArray u_r; uniform sampler2D u_pal; uniform float u_time;
    \\out vec4 o;
++ RINGS ++
    \\// 地域の色(格子 4 つをなめらかに混ぜる)
    \\vec4 area(vec2 q){
    \\  ivec2 i = ivec2(floor(q)); vec2 f = fract(q); vec4 s = vec4(0.0);
    \\  for (int k = 0; k < 4; k++) {
    \\    ivec2 d = ivec2(k & 1, k >> 1);
    \\    uint id = texelFetch(u_r, ivec3(clamp(i + d, 0, 255), int(u_t.w)), 0).r;
    \\    s += texelFetch(u_pal, ivec2(int(id), 0), 0) * (d.x == 1 ? f.x : 1.0 - f.x) * (d.y == 1 ? f.y : 1.0 - f.y);
    \\  }
    \\  return s;
    \\}
    \\float H(vec2 d){ return max(texture(u_h, vec3(v_uv + d / 257.0, u_t.w)).r, 0.0); }
    \\void main(){
    \\  float h = texture(u_h, vec3(v_uv, u_t.w)).r;
    \\  float fw = max(fwidth(h), 0.01);
    \\  if (h < 0.0) discard;
    \\  // 傾き(m / m)。陰影は 5 倍に強める
    \\  vec2 s = vec2(H(vec2(1.0, 0.0)) - H(vec2(-1.0, 0.0)), H(vec2(0.0, 1.0)) - H(vec2(0.0, -1.0))) / (u_t.z / 256.0 * 2000.0);
    \\  vec3 n = normalize(vec3(-s.x * 5.0, 1.0, -s.y * 5.0));
    \\  float key = max(dot(n, normalize(vec3(-0.62, 0.42, -0.55))), 0.0);
    \\  float rim = max(dot(n, normalize(vec3(0.75, 0.22, 0.45))), 0.0);
    \\  float k = smoothstep(0.0, 2400.0, h);
    \\  vec3 col = mix(vec3(0.080, 0.042, 0.030), vec3(0.230, 0.105, 0.050), k) * (0.25 + 1.9 * key * key);
    \\  col += vec3(1.0, 0.36, 0.09) * pow(rim, 2.5) * (0.30 + 0.60 * k);
    \\  // 等高線
    \\  float f = h / u_iso, fl = fwidth(f);
    \\  float line = 1.0 - smoothstep(0.4, 1.4, abs(fract(f + 0.5) - 0.5) / max(fl, 1e-4));
    \\  col += vec3(1.0, 0.42, 0.12) * line * 0.16 * (1.0 - smoothstep(0.12, 0.4, fl)) * step(0.5, f);
    \\  // 海岸線。寝かせて見る遠くの低い土地まで線になるので、そこでは弱める
    \\  float face = abs(normalize(v_p - u_eye).y);
    \\  col += vec3(1.0, 0.56, 0.26) * (1.0 - smoothstep(0.6, 1.8, h / fw)) * mix(0.18, 0.85, smoothstep(0.10, 0.42, face));
    \\  // 警報の出ている地域。重いものは明滅
    \\  vec4 w = area(v_uv * 257.0 - 1.0);
    \\  w.a *= w.a > 0.55 ? 0.78 + 0.22 * sin(u_time * 3.0) : 1.0;
    \\  col = mix(col, w.rgb * (0.16 + 0.9 * key + 0.5 * rim + 0.35 * line), w.a) + w.rgb * w.a * 0.05;
    \\  col += rings(v_p.xz);
    \\  o = vec4(mix(col, u_sky, clamp((length(v_p - u_eye) * u_fog - 0.35) * 1.2, 0.0, 1.0)), 1.0);
    \\}
;
const VS_SEA =
    \\#version 300 es
    \\precision highp float;
    \\layout(location=0) in vec3 a_p;
    \\uniform mat4 u_vp; uniform vec2 u_c;
    \\out vec3 v_p;
    \\void main(){
    \\  vec2 a = a_p.xy * 2.0 - 1.0, d = a * abs(a) * 4500.0; // 近くほど細かい
    \\  v_p = vec3(u_c.x + d.x, -dot(d, d) / 12742.0, u_c.y + d.y);
    \\  gl_Position = u_vp * vec4(v_p, 1.0);
    \\}
;
const FS_SEA =
    \\#version 300 es
    \\precision highp float;
    \\in vec3 v_p;
    \\uniform vec4 u_g; // 経度 = x + y * 東、緯度の元 = z + w * 南
    \\uniform vec2 u_c; uniform vec3 u_eye; uniform vec3 u_sky; uniform float u_fog; uniform float u_time; uniform float u_dist;
    \\out vec4 o;
++ RINGS ++
    \\float grid(vec2 g){ vec2 f = max(fwidth(g), 1e-5), a = abs(fract(g + 0.5) - 0.5) / f; return (1.0 - smoothstep(0.3, 1.3, min(a.x, a.y))) * (1.0 - smoothstep(0.1, 0.35, max(f.x, f.y))); }
    \\void main(){
    \\  float m = u_g.z + u_g.w * v_p.z;
    \\  vec2 ll = vec2(u_g.x + u_g.y * v_p.x, degrees(atan(sinh(m))));
    \\  vec3 col = vec3(0.012, 0.010, 0.014);
    \\  col += vec3(0.42, 0.17, 0.06) * grid(ll / 5.0) * 0.55 + vec3(0.30, 0.12, 0.05) * grid(ll) * 0.35;
    \\  // 見ている所から広がる走査の輪
    \\  float r = length(v_p.xz - u_c), w = u_dist * 0.012;
    \\  col += vec3(1.0, 0.25, 0.06) * exp(-abs(r - mod(u_time * 0.16, 1.4) * u_dist) / w) * 0.16;
    \\  col += rings(v_p.xz);
    \\  o = vec4(mix(col, u_sky, clamp((length(v_p - u_eye) * u_fog - 0.35) * 1.2, 0.0, 1.0)), 1.0);
    \\}
;
/// 境の線と街の灯り: 位置(km)・標高(m)・種類
const VS_MARK =
    \\#version 300 es
    \\precision highp float;
    \\layout(location=0) in vec4 a_p;
    \\uniform mat4 u_vp; uniform vec2 u_c; uniform float u_ex; uniform float u_lift; uniform float u_pull; uniform vec3 u_eye; uniform float u_fog; uniform float u_px; uniform vec4 u_a; uniform vec4 u_b;
    \\out vec4 v_c;
    \\void main(){
    \\  vec2 d = a_p.xy - u_c;
    \\  vec3 p = vec3(a_p.x, a_p.z * 0.001 * u_ex + u_lift - dot(d, d) / 12742.0, a_p.y);
    \\  p += normalize(u_eye - p) * u_pull; // 灯りの丸の下半分が地面に隠れないように手前へ
    \\  gl_Position = u_vp * vec4(p, 1.0);
    \\  vec4 k = mix(u_a, u_b, a_p.w);
    \\  v_c = vec4(k.rgb, k.a * (1.0 - clamp((length(p - u_eye) * u_fog - 0.35) * 1.2, 0.0, 1.0)));
    \\  gl_PointSize = clamp(u_px / gl_Position.w, 2.5, 22.0);
    \\}
;
/// 国道の交通量の柱: 位置(km)・標高・±(台数 + 1)。正が上端、負が根元。
/// 線で描けば柱、点で描けば先端の光と、柱を昇る光の粒(車の多い所ほど速い)
const VS_ROAD =
    \\#version 300 es
    \\precision highp float;
    \\layout(location=0) in vec4 a_p;
    \\uniform mat4 u_vp; uniform vec2 u_c; uniform float u_ex; uniform vec3 u_eye; uniform float u_fog; uniform float u_px; uniform float u_time; uniform float u_a; uniform float u_dot;
    \\out vec4 v_c;
    \\void main(){
    \\  float n = abs(a_p.w) - 1.0; float r = clamp(n / 320.0, 0.0, 1.0);
    \\  float up = fract(u_time * (0.12 + r * 0.5) + fract(a_p.x * 7.13 + a_p.y * 3.7));
    \\  float f = a_p.w > 0.0 ? 1.0 : u_dot * up;
    \\  vec2 d = a_p.xy - u_c;
    \\  vec3 p = vec3(a_p.x, (a_p.z + (150.0 + min(n, 600.0) * 15.0) * f) * 0.001 * u_ex - dot(d, d) / 12742.0, a_p.y);
    \\  gl_Position = u_vp * vec4(p, 1.0);
    \\  float a = a_p.w > 0.0 ? 0.55 + 0.45 * r : mix(0.15, (1.0 - up) * (0.3 + 0.6 * r), u_dot);
    \\  v_c = vec4(mix(vec3(1.0, 0.36, 0.08), vec3(1.0, 0.90, 0.62), r), a * u_a * (1.0 - clamp((length(p - u_eye) * u_fog - 0.35) * 1.2, 0.0, 1.0)));
    \\  gl_PointSize = clamp(u_px * (0.5 + r) * (a_p.w > 0.0 ? 1.0 : 0.6) / gl_Position.w, 1.5, 16.0);
    \\}
;
const FS_LINE =
    \\#version 300 es
    \\precision mediump float;
    \\in vec4 v_c; out vec4 o;
    \\void main(){ o = vec4(v_c.rgb * v_c.a, v_c.a); }
;

/// 津波予報の出ている海岸の、光の壁: 位置(km)・上端なら 1・段階
const VS_WALL =
    \\#version 300 es
    \\precision highp float;
    \\layout(location=0) in vec4 a_p;
    \\uniform mat4 u_vp; uniform vec2 u_c; uniform float u_dist; uniform float u_time;
    \\out vec4 v_c;
    \\void main(){
    \\  vec2 d = a_p.xy - u_c;
    \\  float s = 0.75 + 0.25 * sin(u_time * 2.2 - length(d) * 6.0 / u_dist);
    \\  gl_Position = u_vp * vec4(a_p.x, a_p.z * u_dist * (0.018 + 0.014 * a_p.w) * s - dot(d, d) / 12742.0, a_p.y, 1.0);
    \\  // 注意報 = 黄、警報 = 赤、大津波警報 = 紫(気象庁の色分けに合わせる)、若干の海面変動 = 水色
    \\  vec3 k = a_p.w > 2.5 ? vec3(0.85, 0.12, 1.0) : a_p.w > 1.5 ? vec3(1.0, 0.10, 0.08) : a_p.w > 0.5 ? vec3(1.0, 0.80, 0.10) : vec3(0.25, 0.75, 0.95);
    \\  v_c = vec4(k, (1.0 - a_p.z) * (a_p.w > 0.5 ? 0.6 : 0.3));
    \\}
;
/// 噴煙(決まった動きの点。本物の広がりではない)
const VS_PLUME =
    \\#version 300 es
    \\precision highp float;
    \\uniform mat4 u_vp; uniform vec3 u_o; uniform float u_time; uniform float u_px; uniform float u_size;
    \\out vec4 v_c;
    \\void main(){
    \\  float i = float(gl_VertexID), a = i * 2.39996, l = fract(i * 0.61803 + u_time * 0.055);
    \\  float r = (0.05 + 0.34 * l * l + 0.10 * l) * sqrt(fract(i * 0.7548));
    \\  vec3 p = u_o + u_size * vec3(cos(a + l * 2.0) * r + 0.35 * l * l, l, sin(a + l * 2.0) * r);
    \\  gl_Position = u_vp * vec4(p, 1.0);
    \\  v_c = vec4(mix(vec3(1.0, 0.34, 0.08), vec3(0.30, 0.22, 0.19), smoothstep(0.0, 0.40, l)), 0.16 * min(l * 12.0, 1.0) * (1.0 - l));
    \\  gl_PointSize = clamp(u_px * u_size * (0.10 + 0.32 * l) / gl_Position.w, 2.0, 90.0);
    \\}
;

/// 線の柱と、点の光
var prog_road: c.GLuint = 0;
var prog_road_dot: c.GLuint = 0;
var prog_wall: c.GLuint = 0;
var prog_plume: c.GLuint = 0;
var prog_land: c.GLuint = 0;
var prog_sea: c.GLuint = 0;
var prog_line: c.GLuint = 0;
var prog_light: c.GLuint = 0;
var gl_failed = false;
var tex: c.GLuint = 0;

/// 格子(細かい順)
const Grid = struct { n: u32, vao: c.GLuint = 0, vbo: c.GLuint = 0, ibo: c.GLuint = 0, count: c_int = 0 };
var grids = [_]Grid{ .{ .n = 256 }, .{ .n = 128 }, .{ .n = 64 } };
const Buf = struct { vao: c.GLuint = 0, vbo: c.GLuint = 0, n: c_int = 0 };
var lines: Buf = .{};
var lights: Buf = .{};
/// 市区町村の震度(柱と、その先の点)と、津波の壁
var bars: Buf = .{};
var dots: Buf = .{};
var walls: Buf = .{};
var road_buf: Buf = .{};
/// 地域の格子(タイルごとに 1 枚)と、地域の番号 → 色
var reg: ?[]u8 = null;
var reg_tex: c.GLuint = 0;
var pal_tex: c.GLuint = 0;
var coast: []u8 = &.{};
var geo: ?[]u8 = null;
var geo_new = false;

fn initGL() bool {
    if (prog_land != 0) return true;
    if (gl_failed) return false;
    prog_sea = gfx.program(VS_SEA, FS_SEA) catch 0;
    prog_line = gfx.program(VS_MARK, FS_LINE) catch 0;
    prog_light = gfx.program(VS_MARK, city.FS_P) catch 0;
    prog_wall = gfx.program(VS_WALL, FS_LINE) catch 0;
    prog_road = gfx.program(VS_ROAD, FS_LINE) catch 0;
    prog_road_dot = gfx.program(VS_ROAD, city.FS_P) catch 0;
    prog_plume = gfx.program(VS_PLUME, city.FS_P) catch 0;
    prog_land = gfx.program(VS_LAND, FS_LAND) catch 0;
    if (prog_road == 0 or prog_road_dot == 0 or prog_wall == 0 or prog_plume == 0 or prog_sea == 0 or prog_line == 0 or prog_light == 0 or prog_land == 0) {
        gl_failed = true;
        prog_land = 0;
        return false;
    }
    for (&grids) |*g| makeGrid(g) catch {
        gl_failed = true;
        return false;
    };
    return true;
}

/// n × n の升目と、まわりの裾
fn makeGrid(g: *Grid) !void {
    const m = g.n + 1;
    var v = std.ArrayList(f32).init(ca);
    defer v.deinit();
    var ix = std.ArrayList(u32).init(ca);
    defer ix.deinit();
    const k = 1 / @as(f32, @floatFromInt(g.n));
    for (0..m) |y| for (0..m) |x| try v.appendSlice(&.{ @as(f32, @floatFromInt(x)) * k, @as(f32, @floatFromInt(y)) * k, 0 });
    for (0..g.n) |y| for (0..g.n) |x| {
        const a: u32 = @intCast(y * m + x);
        try ix.appendSlice(&.{ a, a + m, a + 1, a + 1, a + m, a + m + 1 });
    };
    for (0..4) |side| for (0..g.n) |i| {
        var q: [2]u32 = undefined;
        for (0..2) |e| {
            const j: u32 = @intCast(i + e);
            q[e] = switch (side) {
                0 => j,
                1 => g.n * m + j,
                2 => j * m,
                else => j * m + g.n,
            };
        }
        const b: u32 = @intCast(v.items.len / 3);
        for (q) |p| try v.appendSlice(&.{ v.items[p * 3], v.items[p * 3 + 1], 1 });
        try ix.appendSlice(&.{ q[0], q[1], b, b, q[1], b + 1 });
    };
    c.glGenVertexArrays(1, &g.vao);
    c.glGenBuffers(1, &g.vbo);
    c.glGenBuffers(1, &g.ibo);
    c.glBindVertexArray(g.vao);
    c.glBindBuffer(c.GL_ARRAY_BUFFER, g.vbo);
    c.glBufferData(c.GL_ARRAY_BUFFER, @intCast(v.items.len * 4), v.items.ptr, c.GL_STATIC_DRAW);
    c.glEnableVertexAttribArray(0);
    c.glVertexAttribPointer(0, 3, c.GL_FLOAT, c.GL_FALSE, 12, null);
    c.glBindBuffer(c.GL_ELEMENT_ARRAY_BUFFER, g.ibo);
    c.glBufferData(c.GL_ELEMENT_ARRAY_BUFFER, @intCast(ix.items.len * 4), ix.items.ptr, c.GL_STATIC_DRAW);
    c.glBindVertexArray(0);
    g.count = @intCast(ix.items.len);
}

/// 4 つ組の点の列を送る
fn setBuf(b: *Buf, data: []const u8) void {
    if (b.vao == 0) {
        c.glGenVertexArrays(1, &b.vao);
        c.glGenBuffers(1, &b.vbo);
        c.glBindVertexArray(b.vao);
        c.glBindBuffer(c.GL_ARRAY_BUFFER, b.vbo);
        c.glEnableVertexAttribArray(0);
        c.glVertexAttribPointer(0, 4, c.GL_FLOAT, c.GL_FALSE, 16, null);
    }
    c.glBindBuffer(c.GL_ARRAY_BUFFER, b.vbo);
    c.glBufferData(c.GL_ARRAY_BUFFER, @intCast(data.len), data.ptr, c.GL_STATIC_DRAW);
    c.glBindVertexArray(0);
    b.n = @intCast(data.len / 16);
}

/// 街の灯り(PLATEAU の 3D 地図のある都市)
fn makeLights() void {
    var v: [city.cities.len][4]f32 = undefined;
    for (city.cities[0..city.n_cities], v[0..city.n_cities]) |*ct, *o| {
        const w = np.world(ct.lat, ct.lon);
        o.* = .{ w[0], w[1], ground(w[0], w[1]), 0 };
    }
    setBuf(&lights, std.mem.sliceAsBytes(v[0..city.n_cities]));
}

fn freeAll() void {
    gen +%= 1;
    if (ready.swap(null, .acq_rel)) |l| freeLoaded(l);
    if (dem) |b| ca.free(b);
    dem = null;
    if (geo) |b| ca.free(b);
    geo = null;
    if (low.len > 0) ca.free(low);
    low = &.{};
    low_at = .{null} ** low_at.len;
    n_tiles = 0;
    n_up = 0;
    for ([_]*c.GLuint{ &tex, &reg_tex, &pal_tex }) |x| {
        if (x.* != 0) c.glDeleteTextures(1, x);
        x.* = 0;
    }
    if (reg) |b| ca.free(b);
    reg = null;
    if (coast.len > 0) ca.free(coast);
    coast = &.{};
    if (live_ar) |*a| a.deinit();
    live_ar = null;
    live = .{};
    if (item_ar) |*a| a.deinit();
    item_ar = null;
    items = &.{};
    if (inc_ar) |*a| a.deinit();
    inc_ar = null;
    inc = .{};
    if (road_ar) |*a| a.deinit();
    road_ar = null;
    road = .{};
    road_n = 0;
    road_a = 0;
    for ([_]*Buf{ &lines, &lights, &bars, &dots, &walls, &road_buf }) |b| {
        if (b.vao != 0) {
            c.glDeleteVertexArrays(1, &b.vao);
            c.glDeleteBuffers(1, &b.vbo);
        }
        b.* = .{};
    }
    for (&grids) |*g| {
        if (g.vao != 0) {
            c.glDeleteVertexArrays(1, &g.vao);
            c.glDeleteBuffers(1, &g.vbo);
            c.glDeleteBuffers(1, &g.ibo);
        }
        g.* = .{ .n = g.n };
    }
    for ([_]*c.GLuint{ &prog_land, &prog_sea, &prog_line, &prog_light, &prog_wall, &prog_plume, &prog_road, &prog_road_dot }) |p| {
        if (p.* != 0) c.glDeleteProgram(p.*);
        p.* = 0;
    }
    city.freeFb();
}

// ---------------------------------------------------------------------------
// 巡る所とカメラ
// ---------------------------------------------------------------------------

/// 出来事の少ないときに巡る所。標高は m
const Place = struct { name: []const u8, lat: f64, lon: f64, h: f32 };
const places = [_]Place{
    .{ .name = "十勝岳", .lat = 43.418, .lon = 142.686, .h = 2077 },
    .{ .name = "有珠山", .lat = 42.544, .lon = 140.839, .h = 733 },
    .{ .name = "岩手山", .lat = 39.853, .lon = 141.001, .h = 2038 },
    .{ .name = "磐梯山", .lat = 37.601, .lon = 140.072, .h = 1816 },
    .{ .name = "浅間山", .lat = 36.406, .lon = 138.523, .h = 2568 },
    .{ .name = "富士山", .lat = 35.361, .lon = 138.727, .h = 3776 },
    .{ .name = "伊豆大島", .lat = 34.724, .lon = 139.394, .h = 758 },
    .{ .name = "御嶽山", .lat = 35.893, .lon = 137.480, .h = 3067 },
    .{ .name = "阿蘇山", .lat = 32.884, .lon = 131.104, .h = 1592 },
    .{ .name = "雲仙岳", .lat = 32.761, .lon = 130.299, .h = 1483 },
    .{ .name = "桜島", .lat = 31.593, .lon = 130.657, .h = 1117 },
    .{ .name = "諏訪之瀬島", .lat = 29.638, .lon = 129.714, .h = 796 },
};
const overview = np.View{ .p = .{ 60, 60 }, .dist = 2300, .yaw = 0.12, .pitch = 0.98 };
/// 1 か所で止まって見せる秒
const STAY = 14;
const MIN_DIST = 40;
const MAX_DIST = 3200;

var cam: np.View = overview;
var dist_target: f32 = overview.dist;
const Fly = struct { on: bool = false, el: f32 = 0, len: f32 = 0, from: np.View = overview, to: np.View = overview, staying: bool = false };
var fly: Fly = .{};
var last_t: f32 = 0;
var user_t: f32 = -100;
var drag: u8 = 0;
var drag_xy: [2]f32 = .{ 0, 0 };
var area_last: [4]f32 = .{ 0, 0, 1, 1 };
var panel: f32 = 1;
var panel_t: f32 = -100;
var panel_step: f32 = 0;

/// 巡る先 1 つ。文は items の arena か live の arena か、決まった文字列
const Kind = enum { all, place, road, fire, accident, crime, volcano, quake, warn, erupt, tsunami, eew };
const Item = struct {
    kind: Kind,
    name: []const u8,
    /// 名前の下の赤い行(気象庁の文のまま)と、その下の細かい行
    sub: []const u8 = "",
    info: []const u8 = "",
    p: [2]f32,
    /// 標高(m。火山だけ)
    h: f32 = 0,
    dist: f32 = 82,
    pitch: f32 = 0.40,
    pri: u8,
    t: i64 = 0,
    key: u64,
    /// 届いたら、巡回に割り込む
    cut: bool = false,
    /// live の中の何番目か(地震・噴火)
    i: u16 = 0,

    fn view(it: Item) np.View {
        // 所ごとに違う向きから見る
        return if (it.kind == .all) overview else .{ .p = it.p, .dist = it.dist, .yaw = @as(f32, @floatFromInt(it.key % 97)) / 97 * 2.2 - 1.1, .pitch = it.pitch };
    }
};
const OVERVIEW = Item{ .kind = .all, .name = "日本列島", .p = overview.p, .pri = 5, .key = 1 };

var live_ar: ?std.heap.ArenaAllocator = null;
var live: jma.Live = .{};
/// 地図の色と柱を作り直す
var live_new = false;
var item_ar: ?std.heap.ArenaAllocator = null;
/// 重い順・新しい順
var items: []Item = &.{};
var cur: Item = OVERVIEW;
/// 見た回数(少ないものから巡る)。割り込んだものは cut_seen
var visits = std.AutoHashMap(u64, u16).init(ca);
var cut_seen = std.AutoHashMap(u64, void).init(ca);
var first = true;
var next_build: f32 = 0;
var hz_rev: u32 = 0;
/// 緊急の知らせの帯を出しておく時刻まで
var banner_t: f32 = -1;
var banner: [200]u8 = undefined;
var banner_len: usize = 0;
var banner_key: u64 = 0;

fn keyOf(kind: Kind, s: []const u8, n: i64) u64 {
    return std.hash.Wyhash.hash(@as(u64, @intFromEnum(kind)) << 32 ^ @as(u64, @bitCast(n)), s) | 2;
}

/// live と緊急地震速報から、巡る先の一覧を作り直す
fn build(app: *App, t: f32) void {
    const now = std.time.timestamp();
    var na = std.heap.ArenaAllocator.init(ca);
    collect(na.allocator(), now) catch {
        na.deinit();
        next_build = t + 5;
        return;
    };
    if (item_ar) |*o| o.deinit();
    item_ar = na;
    next_build = t + 20;
    // 今の所の文も、新しい方へつなぎ替える(無くなっていたら次へ)
    for (items) |it| {
        if (it.key == cur.key) {
            cur = it;
            break;
        }
    } else {
        cur = pick();
        fly.on = false;
    }
    // 割り込み: 初めて見る緊急のもののうち、いちばん重いもの
    var hot: ?Item = null;
    for (items) |it| if (it.cut and !cut_seen.contains(it.key)) {
        cut_seen.put(it.key, {}) catch {};
        if (hot == null) hot = it;
    };
    if (hot) |it| {
        banner_len = (std.fmt.bufPrint(&banner, "{s}  {s}  {s}", .{ kindName(it.kind), it.name, it.sub }) catch banner[0..0]).len;
        banner_t = t + 30;
        banner_key = it.key;
        // 自分で動かしている最中は、帯だけ出して視点は奪わない
        if (!first and !app.cfg.reduce_motion and drag == 0 and t - user_t > 5) goTo(it);
    }
    first = false;
}

fn goTo(it: Item) void {
    cur = it;
    if (calm(it.kind)) quiet_next = (group(it.kind) % 3) + 1;
    fly.on = false;
    user_t = -100;
    live_new = true;
    const v = visits.getOrPut(it.key) catch return;
    v.value_ptr.* = if (v.found_existing) v.value_ptr.* +| 1 else 1;
}

fn calm(k: Kind) bool {
    return group(k) != 0;
}
/// 巡る順のまとまり: 0 = 気象庁の知らせ、1 = 監視カメラのある火山、2 = 火災・事故・事件、3 = 国道
fn group(k: Kind) usize {
    return switch (k) {
        .all, .place => 1,
        .fire, .accident, .crime => 2,
        .road => 3,
        else => 0,
    };
}

var quiet_next: usize = 1;

/// 次に行く所: 出来事とそれ以外を交互に(まだ見ていない出来事が先)。それ以外は、火山・火災や事故・国道の順に。それぞれ、見た回数の少ないもの、その中で重く新しいもの
fn pick() Item {
    var best = [_]?Item{null} ** 4;
    var bv = [_]u32{std.math.maxInt(u32)} ** 4;
    for (items) |it| {
        if (it.key == cur.key and items.len > 1) continue;
        const v: u32 = visits.get(it.key) orelse 0;
        const k = group(it.kind);
        if (v < bv[k]) {
            bv[k] = v;
            best[k] = it;
        }
    }
    const quiet = for (0..3) |i| {
        if (best[(quiet_next - 1 + i) % 3 + 1]) |b| break b;
    } else null;
    const event = best[0] orelse return quiet orelse OVERVIEW;
    const place = quiet orelse return event;
    return if (bv[0] == 0 or calm(cur.kind)) event else place;
}

fn kindName(k: Kind) []const u8 {
    return switch (k) {
        .all, .place => "",
        .road => "交通",
        .fire => "火災",
        .accident => "事故",
        .crime => "事件",
        .volcano => "火山",
        .quake => "地震",
        .warn => "警報",
        .erupt => "噴火",
        .tsunami => "津波",
        .eew => "緊急地震速報",
    };
}
fn incKind(n: incident.Incident) Kind {
    return switch (n.kind) {
        .fire => .fire,
        .accident => .accident,
        else => .crime,
    };
}
fn kindColor(k: Kind) Color {
    return switch (k) {
        .all, .place => DIM,
        .road => GOLD,
        .fire => Color.hex(0xff7a1a),
        .accident => Color.hex(0xffd21a),
        .crime => Color.hex(0xff3355),
        .volcano => AMBER,
        .quake => Color.hex(0xff8a4a),
        .warn, .eew => RED,
        .erupt => ORANGE,
        .tsunami => Color.hex(0x46c8ff),
    };
}

/// "12/24 19:45"(日本時間)
fn when(a: std.mem.Allocator, t: i64) ![]const u8 {
    const e = std.time.epoch.EpochSeconds{ .secs = @intCast(@max(t + 9 * 3600, 0)) };
    const md = e.getEpochDay().calculateYearDay().calculateMonthDay();
    const s = e.getDaySeconds();
    return std.fmt.allocPrint(a, "{d}/{d} {d:0>2}:{d:0>2}", .{ md.month.numeric(), md.day_index + 1, s.getHoursIntoDay(), s.getMinutesIntoHour() });
}

fn collect(a: std.mem.Allocator, now: i64) !void {
    var out = std.ArrayList(Item).init(a);
    // 緊急地震速報(3 分)。続報は同じ時刻なので、同じ 1 つのまま
    for (hz.evs) |e| if (std.mem.eql(u8, e.ty, "EW") and now - e.t < 180) {
        const sub = try std.fmt.allocPrint(a, "予想される最大震度 {s} · M{d:.1}", .{ if (e.note.len > 0) e.note else "不明", e.mag });
        try out.append(.{ .kind = .eew, .name = try a.dupe(u8, e.name), .sub = sub, .info = try std.fmt.allocPrint(a, "{s} 発生 · 輪は P 波と S 波のおよその広がり(イメージ)", .{try when(a, e.t)}), .p = np.world(e.lat, e.lon), .dist = 520, .pitch = 0.85, .pri = 100, .t = e.t, .key = keyOf(.eew, "", e.t), .cut = true });
    };
    if (live.tsunami) |s| if (coastBox(s)) |b| {
        try out.append(.{ .kind = .tsunami, .name = s.text, .sub = try tsunamiText(a, s), .info = try std.fmt.allocPrint(a, "{s} 発表 · 数は予報区 · 壁の高さはイメージ", .{try when(a, s.t)}), .p = .{ b[0], b[1] }, .dist = std.math.clamp(b[2] * 1.5, 260, 1900), .pitch = 0.80, .pri = if (s.lv >= 2) 95 else if (s.lv == 1) 70 else 35, .t = s.t, .key = keyOf(.tsunami, s.id, s.lv), .cut = s.lv >= 1 });
    };
    for (live.erupt, 0..) |e, i| {
        const flash = std.mem.eql(u8, e.text, "噴火速報");
        try out.append(.{ .kind = .erupt, .name = e.name, .sub = e.text, .info = try std.fmt.allocPrint(a, "{s} 発表 · 噴煙はイメージ", .{try when(a, e.t)}), .p = .{ e.x, e.z }, .pri = if (flash) 85 else 60, .t = e.t, .key = keyOf(.erupt, e.name, e.t), .cut = flash and now - e.t < 3600, .i = @intCast(i) });
    }
    for (live.warn) |w| if (w.lv >= 3) {
        var area: []const u8 = "";
        if (geo) |g| {
            const names = np.readGeo(g).?.names;
            var n: usize = 0;
            for (w.at) |r| if (r[1] == w.lv and r[0] >= 1 and r[0] <= names.len) {
                n += 1;
                if (n > 3) continue;
                const nm = &names[r[0] - 1];
                const s = try a.dupe(u8, nm.s[0..nm.n]);
                // 「静岡県 東部」の県名は、上の行にもう出ている
                const short = if (std.mem.indexOfScalar(u8, s, ' ')) |x| s[x + 1 ..] else s;
                area = try std.fmt.allocPrint(a, "{s}{s}{s}", .{ area, if (n > 1) "・" else "", short });
            };
            if (n > 3) area = try std.fmt.allocPrint(a, "{s} ほか", .{area});
        }
        try out.append(.{ .kind = .warn, .name = w.name, .sub = w.text, .info = try std.fmt.allocPrint(a, "{s} · {s} 発表", .{ area, try when(a, w.t) }), .p = .{ w.x, w.z }, .dist = 230, .pitch = 0.72, .pri = ([_]u8{ 45, 65, 90 })[@min(w.lv - 3, 2)], .t = w.t, .key = keyOf(.warn, w.name, w.lv), .cut = w.lv >= 5 });
    };
    var small: usize = 0;
    for (live.quake, 0..) |q, i| {
        // 震度 2 までは、新しいもの 4 つだけ
        if (q.max < 3) {
            small += 1;
            if (small > 4) continue;
        }
        const dep = if (q.dep < 0) "" else if (q.dep == 0) " · ごく浅い" else try std.fmt.allocPrint(a, " · 深さ {d:.0}km", .{q.dep});
        const mag = if (q.mag.len > 0 and std.ascii.isDigit(q.mag[0])) try std.fmt.allocPrint(a, " · M{s}", .{q.mag}) else if (q.mag.len > 0) try std.fmt.allocPrint(a, " · {s}", .{q.mag}) else "";
        try out.append(.{ .kind = .quake, .name = q.name, .sub = try std.fmt.allocPrint(a, "最大震度 {s}{s}{s}", .{ jma.shindoName(q.max), mag, dep }), .info = try std.fmt.allocPrint(a, "{s} 発生 · 柱は市区町村の震度 · 輪はイメージ", .{try when(a, q.t)}), .p = .{ q.x, q.z }, .dist = std.math.clamp(@max(q.dep * 3.2, 150 + @as(f32, @floatFromInt(q.max)) * 30), 150, 900), .pitch = 0.55, .pri = if (q.max >= 5) 75 else if (q.max >= 3) 50 else 20, .t = q.t, .key = keyOf(.quake, q.id, 0), .cut = q.max >= 5 and now - q.t < 3600, .i = @intCast(i) });
    }
    vol: for (live.volcano) |v| {
        // 噴火の知らせが出ていれば、そちらに
        for (live.erupt) |e| if (std.math.hypot(e.x - v.x, e.z - v.z) < 12) continue :vol;
        // 標高は、決まった所にあるものだけ
        const h = for (places) |p| {
            const w = np.world(p.lat, p.lon);
            if (std.math.hypot(w[0] - v.x, w[1] - v.z) < 12) break p.h;
        } else 0;
        try out.append(.{ .kind = .volcano, .name = v.name, .sub = v.text, .info = try std.fmt.allocPrint(a, "{d} 年 {s} から", .{ yearOf(v.t), try when(a, v.t) }), .p = .{ v.x, v.z }, .h = h, .pri = if (v.lv >= 4) 80 else if (v.lv == 3) 40 else 30, .t = v.t, .key = keyOf(.volcano, v.name, v.lv), .cut = v.lv >= 4 and now - v.t < 3600 });
    }
    for (places) |p| {
        const w = np.world(p.lat, p.lon);
        for (out.items) |it| {
            if ((it.kind == .volcano or it.kind == .erupt) and std.math.hypot(w[0] - it.p[0], w[1] - it.p[1]) < 12) break;
        } else try out.append(.{ .kind = .place, .name = p.name, .p = w, .h = p.h, .pri = 10, .key = keyOf(.place, p.name, 0) });
    }
    // 巡るのは新しい 10 件(印は全部)。見出しの文は出さない
    for (inc.c[0..@min(inc.c.len, 10)]) |n| {
        const k = incKind(n);
        try out.append(.{ .kind = k, .name = try std.fmt.allocPrint(a, "{s} {s}", .{ n.pref, n.name }), .sub = kindName(k), .info = try std.fmt.allocPrint(a, "{s} ごろの報道 · 見出し {d} 件から推定 · 光は市区町村の位置(現場ではない)", .{ try when(a, n.t), n.n }), .p = .{ n.x, n.z }, .dist = 70, .pitch = 0.5, .pri = 11, .t = n.t, .key = keyOf(k, "", n.code) });
    }
    for (road_stops[0..road_n]) |code| {
        const q = roads.find(road.p, code) orelse continue;
        const p = roadAt(q);
        const nm = regionAt(p);
        try out.append(.{ .kind = .road, .name = if (nm) |n| try std.fmt.allocPrint(a, "{s}の国道", .{n.s[0..n.n]}) else "国道", .sub = try std.fmt.allocPrint(a, "5 分間に {d} 台", .{roads.total(q)}), .info = try roadText(a, q), .p = p, .dist = 95, .pitch = 0.5, .pri = 9, .key = keyOf(.road, "", code) });
    }
    for (cams, 0..) |cm, i| {
        if (i > 0 and volcanoOf(cams[i - 1]) == volcanoOf(cm)) continue;
        for (out.items) |it| {
            if ((it.kind == .volcano or it.kind == .erupt or it.kind == .place) and std.math.hypot(cm.x - it.p[0], cm.z - it.p[1]) < 12) break;
        } else try out.append(.{ .kind = .place, .name = try a.dupe(u8, cm.m), .p = .{ cm.x, cm.z }, .pri = 8, .key = keyOf(.place, cm.m, 0) });
    }
    try out.append(OVERVIEW);
    std.mem.sort(Item, out.items, {}, struct {
        fn lt(_: void, x: Item, y: Item) bool {
            return if (x.pri != y.pri) x.pri > y.pri else x.t > y.t;
        }
    }.lt);
    items = out.items;
}
fn roadAt(q: roads.Point) [2]f32 {
    return .{ @as(f32, @floatFromInt(q[1])) / 1000, @as(f32, @floatFromInt(q[2])) / 1000 };
}
/// 「上り 230 · 下り 182 · 大型車 12% · 06:50 から 5 分間の参考値」
fn roadText(a: std.mem.Allocator, q: roads.Point) ![]const u8 {
    var b: [2][24]u8 = undefined;
    var s: [2][]const u8 = undefined;
    for (0..2) |i| s[i] = if (q[3 + i] < 0) "欠測" else std.fmt.bufPrint(&b[i], "{d}", .{q[3 + i]}) catch "";
    const m: u32 = @intCast(@mod(@divFloor(road.t, 60) + 9 * 60, 1440));
    return std.fmt.allocPrint(a, "上り {s} · 下り {s} · 大型車 {d}% · {d:0>2}:{d:0>2} から 5 分間の参考値", .{ s[0], s[1], @divTrunc(q[5] * 100, @max(roads.total(q), 1)), m / 60, m % 60 });
}
/// その所にいちばん近い地域
fn regionAt(p: [2]f32) ?*align(1) const np.Name {
    var near: ?*align(1) const np.Name = null;
    var bd: f32 = 1e9;
    for (np.readGeo(geo orelse return null).?.names) |*n| {
        const d = std.math.hypot(n.x - p[0], n.z - p[1]);
        if (n.big == 0 and d < bd) {
            bd = d;
            near = n;
        }
    }
    return near;
}

/// 「宮城県沖の地震 · 大津波警報 1 · 津波警報 2」。数は予報区
fn tsunamiText(a: std.mem.Allocator, s: jma.Tsunami) ![]const u8 {
    var o: []const u8 = try std.fmt.allocPrint(a, "{s}の地震", .{s.name});
    var lv: u16 = 4;
    while (lv > 0) {
        lv -= 1;
        var n: usize = 0;
        for (s.at) |z| n += @intFromBool(z[1] == lv);
        if (n > 0) o = try std.fmt.allocPrint(a, "{s} · {s} {d}", .{ o, ([_][]const u8{ "若干の海面変動", "津波注意報", "津波警報", "大津波警報" })[lv], n });
    }
    return o;
}
fn yearOf(t: i64) u16 {
    const e = std.time.epoch.EpochSeconds{ .secs = @intCast(@max(t + 9 * 3600, 0)) };
    return e.getEpochDay().calculateYearDay().year;
}

fn coasts() []align(1) const np.Coast {
    return std.mem.bytesAsSlice(np.Coast, coast);
}
/// 津波のいちばん重い区分の海岸: 真ん中と、広がり(km)
fn coastBox(s: jma.Tsunami) ?[3]f32 {
    var lo = [2]f32{ 1e9, 1e9 };
    var hi = [2]f32{ -1e9, -1e9 };
    for (coasts()) |x| for (s.at) |z| if (z[0] == x.code and z[1] == s.lv) for (0..2) |i| {
        lo[i] = @min(lo[i], x.a[i]);
        hi[i] = @max(hi[i], x.a[i]);
    };
    if (lo[0] > hi[0]) return null;
    return .{ (lo[0] + hi[0]) / 2, (lo[1] + hi[1]) / 2, std.math.hypot(hi[0] - lo[0], hi[1] - lo[1]) };
}

/// 地域の色・震度の柱・津波の壁を GPU へ
fn makeLive() void {
    var pal = [_][4]u8{.{ 0, 0, 0, 0 }} ** 256;
    for (live.warn) |w| for (w.at) |r| if (r[0] < 256) {
        pal[r[0]] = switch (r[1]) {
            2 => .{ 255, 176, 40, 34 },
            3 => .{ 255, 44, 20, 130 },
            4 => .{ 196, 44, 255, 165 },
            5 => .{ 236, 96, 255, 235 },
            else => continue,
        };
    };
    if (pal_tex == 0) c.glGenTextures(1, &pal_tex);
    c.glBindTexture(c.GL_TEXTURE_2D, pal_tex);
    c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA8, 256, 1, 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, &pal);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_NEAREST);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_NEAREST);

    var v = std.ArrayList([4]f32).init(ca);
    defer v.deinit();
    var top = std.ArrayList([4]f32).init(ca);
    defer top.deinit();
    if (cur.kind == .quake and cur.i < live.quake.len) for (live.quake[cur.i].c) |m| {
        const g = ground(m[0], m[1]);
        const w = (m[2] - 1) / 8;
        const h = g + 700 + m[2] * 1100;
        v.appendSlice(&.{ .{ m[0], m[1], g, w }, .{ m[0], m[1], h, w } }) catch break;
        top.append(.{ m[0], m[1], h, w }) catch break;
    };
    setBuf(&bars, std.mem.sliceAsBytes(v.items));
    setBuf(&dots, std.mem.sliceAsBytes(top.items));

    v.clearRetainingCapacity();
    if (live.tsunami) |s| for (coasts()) |x| for (s.at) |z| if (z[0] == x.code) {
        const l: f32 = @floatFromInt(z[1]);
        const q = [4][4]f32{ .{ x.a[0], x.a[1], 0, l }, .{ x.b[0], x.b[1], 0, l }, .{ x.a[0], x.a[1], 1, l }, .{ x.b[0], x.b[1], 1, l } };
        v.appendSlice(&.{ q[0], q[1], q[2], q[2], q[1], q[3] }) catch break;
    };
    setBuf(&walls, std.mem.sliceAsBytes(v.items));
}

fn makeRoads() void {
    const v = ca.alloc([4]f32, road.p.len * 2) catch return;
    defer ca.free(v);
    for (road.p, 0..) |q, i| {
        const p = roadAt(q);
        const g = ground(p[0], p[1]);
        const n: f32 = @floatFromInt(roads.total(q) + 1);
        v[i * 2] = .{ p[0], p[1], g, -n };
        v[i * 2 + 1] = .{ p[0], p[1], g, n };
    }
    setBuf(&road_buf, std.mem.sliceAsBytes(v));
}

/// 地域の格子(標高と同じ並び)
fn makeRegions() void {
    const b = reg orelse return;
    defer {
        ca.free(b);
        reg = null;
    }
    const d = np.readRegions(b, n_tiles) orelse return;
    c.glGenTextures(1, &reg_tex);
    c.glBindTexture(c.GL_TEXTURE_2D_ARRAY, reg_tex);
    c.glPixelStorei(c.GL_UNPACK_ALIGNMENT, 1);
    c.glTexStorage3D(c.GL_TEXTURE_2D_ARRAY, 1, c.GL_R8UI, np.TILE, np.TILE, @intCast(n_tiles));
    c.glTexSubImage3D(c.GL_TEXTURE_2D_ARRAY, 0, 0, 0, 0, np.TILE, np.TILE, @intCast(n_tiles), c.GL_RED_INTEGER, c.GL_UNSIGNED_BYTE, d.ptr);
    c.glTexParameteri(c.GL_TEXTURE_2D_ARRAY, c.GL_TEXTURE_MIN_FILTER, c.GL_NEAREST);
    c.glTexParameteri(c.GL_TEXTURE_2D_ARRAY, c.GL_TEXTURE_MAG_FILTER, c.GL_NEAREST);
}

/// 地面に沿って広がる輪。緊急地震速報は P 波(約 7km/s)と S 波(約 4km/s)、地震は 3 重の波紋
fn setRings(pr: c.GLuint, t: f32) void {
    var g = [_][4]f32{.{ 0, 0, 0, 0 }} ** 4;
    var k = [_][3]f32{.{ 0, 0, 0 }} ** 4;
    var w: f32 = 1;
    if (cur.kind == .eew) {
        const age = @as(f32, @floatFromInt(std.time.milliTimestamp() - cur.t * 1000)) / 1000;
        g[0] = .{ cur.p[0], cur.p[1], age * 7, 0.7 };
        g[1] = .{ cur.p[0], cur.p[1], age * 4, 1.1 };
        k[0] = .{ 0.20, 0.75, 1.0 };
        k[1] = .{ 1.0, 0.12, 0.06 };
        w = cam.dist * 0.006;
    } else if (cur.kind == .quake and cur.i < live.quake.len) {
        const r = 30 + @as(f32, @floatFromInt(live.quake[cur.i].max)) * 22;
        for (0..3) |i| {
            const f = @mod(t * 0.16 + @as(f32, @floatFromInt(i)) / 3, 1);
            g[i] = .{ cur.p[0], cur.p[1], f * r, (1 - f) * 0.55 };
            k[i] = .{ 1.0, 0.36, 0.12 };
        }
        w = cam.dist * 0.007;
    }
    c.glUniform4fv(c.glGetUniformLocation(pr, "u_rg"), 4, @ptrCast(&g));
    c.glUniform3fv(c.glGetUniformLocation(pr, "u_rc"), 4, @ptrCast(&k));
    c.glUniform1f(c.glGetUniformLocation(pr, "u_rw"), w);
}

fn stepFly(dt: f32) void {
    if (!fly.on) {
        fly = .{ .on = true, .from = cam, .to = cur.view() };
        fly.len = np.flightTime(fly.from, fly.to);
    }
    fly.el += dt;
    if (!fly.staying) {
        cam = np.flight(fly.from, fly.to, fly.el / fly.len);
        if (fly.el < fly.len) return;
        fly.staying = true;
        fly.el = 0;
    }
    // 着いたら、ゆっくり回り込む(着いた直後はなめらかに回り始める)
    cam.yaw += dt * 0.035 * np.smooth(fly.el / 2);
    // 緊急地震速報が出ている間は、そこに留まる
    if (fly.el > STAY and cur.kind != .eew) goTo(pick());
}

/// 高さの強め方: 近くでは控えめ、列島の全体では大きく(そのままだと平らに見える)
fn exag(dist: f32) f32 {
    return 3.0 + 5.0 * np.smooth((dist - 120) / 1300);
}

/// 地図の点 → 3D の点(シェーダと同じ丸み)
fn lift(x: f32, z: f32, h: f32, ex: f32) [3]f32 {
    const d = [2]f32{ x - cam.p[0], z - cam.p[1] };
    return .{ x, h * 0.001 * ex - (d[0] * d[0] + d[1] * d[1]) / 12742, z };
}

// ---------------------------------------------------------------------------
// 描く
// ---------------------------------------------------------------------------

/// 見ている所から 12km 以内にある、いちばん近い PLATEAU の都市
fn cityNear() ?usize {
    if (cam.dist > 300) return null;
    var best: ?usize = null;
    var bd: f32 = 12;
    for (city.cities[0..city.n_cities], 0..) |*ct, i| {
        const w = np.world(ct.lat, ct.lon);
        const d = std.math.hypot(w[0] - cam.p[0], w[1] - cam.p[1]);
        if (d < bd) {
            bd = d;
            best = i;
        }
    }
    return best;
}

/// 札を押した: 0 = 戻る(ops.zig が処理する)、500 = 次のカメラ、600 = 街へ降りる、1000 + n = 一覧の n 番目
pub fn click(app: *App, i: usize) void {
    if (i == 500) {
        shot.sel += 1;
        user_t = last_t;
    }
    if (i == 600) if (cityNear()) |n| {
        setOn(app, false);
        return city.open(app, n);
    };
    if (i < 1000 or i - 1000 >= items.len) return;
    goTo(items[i - 1000]);
    if (app.cfg.reduce_motion) {
        cam = cur.view();
        dist_target = cam.dist;
    }
}

pub fn draw(app: *App, cv: *gfx.Canvas, area: [4]f32, u: f32, t: f32, hit: city.HitFn) void {
    // 電池の間は 30 コマ/秒: 間のコマは前の絵のまま
    const hold = !app.sys.battery.on_ac and city.fb_tex != 0 and t > last_t and t - last_t < 0.030;
    const dt = if (hold) 0 else std.math.clamp(t - last_t, 0, 0.1);
    if (!hold) last_t = t;
    area_last = area;
    if (hz_rev != hz.rev) {
        hz_rev = hz.rev;
        next_build = 0;
    }
    if (t >= next_build) build(app, t);
    const idle = drag == 0 and t - user_t > 15;
    panel += (@as(f32, if (!idle or t - panel_t < 6) 1 else 0) - panel) * @min(std.math.clamp(t - panel_step, 0, 0.1) * 8, 1);
    panel_step = t;
    // 触らなければ巡る。動きを減らす設定では、自分で動かしたときだけ動く
    if (idle and !app.cfg.reduce_motion and tex != 0 and dem == null) {
        stepFly(dt);
        dist_target = cam.dist;
    } else {
        fly.on = false;
        cam.dist += (dist_target - cam.dist) * @min(dt * 6, 1);
    }

    if (tex != 0 and dem == null) stepShot(app, area, u, t, dt);

    road_a += ((if (fly.on and !calm(cur.kind) and cur.kind != .volcano) @as(f32, 0.22) else 1) - road_a) * @min(dt * 2.5, 1);
    if (!app.cfg.reduce_motion) road_t = @mod(road_t + dt, 1000);

    const rise = if (app.cfg.reduce_motion) 1 else np.smooth((t - ready_t) / 2.5);
    const ex = exag(cam.dist) * rise;
    const at = [3]f32{ cam.p[0], ground(cam.p[0], cam.p[1]) * 0.001 * ex, cam.p[1] };
    var eye = [3]f32{ at[0] + @sin(cam.yaw) * @cos(cam.pitch) * cam.dist, at[1] + @sin(cam.pitch) * cam.dist, at[2] + @cos(cam.yaw) * @cos(cam.pitch) * cam.dist };
    // 山にめり込まない
    eye[1] = @max(eye[1], lift(eye[0], eye[2], ground(eye[0], eye[2]), ex)[1] + cam.dist * 0.05);
    const vp = city.mul(city.perspective(0.8, area[2] / @max(area[3], 1), cam.dist * 0.03, cam.dist * 4 + 1500), city.lookAt(eye, at, 0));
    if (initGL()) render(cv, area, vp, eye, ex, t, hold);

    if (tex != 0 and dem == null) {
        city.n_placed = 0;
        if (shot.a > 0.02) _ = city.freeSpot(shot.box[0], shot.box[1], shot.box[2], shot.box[3]);
        marks(cv, vp, area, ex, u, t);
        labels(cv, vp, area, ex, u);
        shotWindow(cv, vp, area, ex, u, hit);
    }
    hud(cv, area, u, t, eye, at, app.cfg.reduce_motion);
    city.scope(cv, area, u);
    if (tex != 0 and dem == null) if (cityNear()) |n| {
        var lb: [96]u8 = undefined;
        const bx = area[0] + area[2] - 214 * u;
        button(cv, bx, area[1] + 114 * u, 190 * u, 24 * u, u, std.fmt.bufPrint(&lb, "▼ {s}の街へ降りる", .{city.cities[n].name}) catch "", false);
        hit(bx, area[1] + 114 * u, 190 * u, 24 * u, 600);
    };
    if (panel < 0.02) return;
    cv.save();
    defer cv.restore();
    cv.opacity(panel);
    const w = 200 * u;
    button(cv, area[0], area[1], w, 26 * u, u, "◀ 作戦空間へ戻る", false);
    hit(area[0], area[1], w, 26 * u, 0);
    var y = area[1] + 32 * u;
    // 一覧: 重い順。色の点が種類
    for (items, 0..) |it, i| {
        if (y + 22 * u > area[1] + area[3] - 40 * u) break;
        button(cv, area[0], y, w, 22 * u, u, it.name, it.key == cur.key);
        if (it.kind != .place and it.kind != .all) cv.rect(area[0] + 8 * u, y + 8 * u, 6 * u, 6 * u, 3 * u, kindColor(it.kind));
        hit(area[0], y, w, 22 * u, 1000 + i);
        y += 25 * u;
    }
}

fn button(cv: *gfx.Canvas, x: f32, y: f32, w: f32, h: f32, u: f32, s: []const u8, sel: bool) void {
    cv.rect(x, y, w, h, 0, Color.hex(0x0a0605).alpha(0.85));
    cv.rectBorder(x, y, w, h, 0, .{ .a = 0 }, if (sel) ORANGE.alpha(0.9) else DIM.alpha(0.4), 1 * u);
    _ = cv.text(x + w / 2, y + h / 2 + 4 * u, 11 * u, if (sel) INK else DIM.lighten(0.25), s, .{ .bold = true, .alignment = .center, .max_w = w - 34 * u });
}

fn render(cv: *gfx.Canvas, view: [4]f32, vp: city.Mat, eye: [3]f32, ex: f32, t: f32, hold: bool) void {
    if (hold) return cv.image(city.fb_tex, view[0], view[1], view[2], view[3], 0);
    takeDem(t);
    if (geo_new) {
        geo_new = false;
        if (geo) |b| setBuf(&lines, std.mem.sliceAsBytes(np.readGeo(b).?.verts));
    }
    if (tex != 0 and dem == null) {
        if (reg != null) makeRegions();
        if (live_new) {
            live_new = false;
            makeLive();
        }
        if (road_new) {
            road_new = false;
            makeRoads();
        }
    }
    const prev = city.beginFb(cv, view, SKY);
    // 霧: 見ている所までの 3 倍ほど先で空に溶ける
    const fog = 1 / (cam.dist * 2.2 + 260);

    // 海(深さは書かない。陸はいつも上に描く)
    c.glDisable(c.GL_DEPTH_TEST);
    const w0 = np.geo(.{ 0, 0 });
    var pr = use(prog_sea, &vp, eye, fog);
    const per: f32 = @floatCast(360.0 / @as(f64, 1 << np.Z) / np.SPAN);
    const m0: f32 = @floatCast(std.math.asinh(@tan(w0[0] * std.math.pi / 180)));
    c.glUniform4f(c.glGetUniformLocation(pr, "u_g"), @floatCast(w0[1]), per, m0, -per * std.math.pi / 180);
    c.glUniform1f(c.glGetUniformLocation(pr, "u_time"), @mod(t, 1000));
    c.glUniform1f(c.glGetUniformLocation(pr, "u_dist"), cam.dist);
    setRings(pr, t);
    c.glBindVertexArray(grids[2].vao);
    c.glDrawElements(c.GL_TRIANGLES, grids[2].count, c.GL_UNSIGNED_INT, null);
    c.glEnable(c.GL_DEPTH_TEST);

    if (tex != 0 and dem == null) {
        pr = use(prog_land, &vp, eye, fog);
        c.glActiveTexture(c.GL_TEXTURE0);
        c.glBindTexture(c.GL_TEXTURE_2D_ARRAY, tex);
        c.glUniform1i(c.glGetUniformLocation(pr, "u_h"), 0);
        c.glUniform1f(c.glGetUniformLocation(pr, "u_ex"), ex);
        c.glUniform1f(c.glGetUniformLocation(pr, "u_iso"), if (cam.dist < 260) 200 else 500);
        c.glActiveTexture(c.GL_TEXTURE1);
        c.glBindTexture(c.GL_TEXTURE_2D_ARRAY, reg_tex);
        c.glUniform1i(c.glGetUniformLocation(pr, "u_r"), 1);
        c.glActiveTexture(c.GL_TEXTURE2);
        c.glBindTexture(c.GL_TEXTURE_2D, pal_tex);
        c.glUniform1i(c.glGetUniformLocation(pr, "u_pal"), 2);
        c.glActiveTexture(c.GL_TEXTURE0);
        c.glUniform1f(c.glGetUniformLocation(pr, "u_time"), @mod(t, 1000));
        setRings(pr, t);
        const ut = c.glGetUniformLocation(pr, "u_t");
        for (tiles[0..n_tiles], 0..) |id, i| {
            const o = np.corner(id[0], id[1]);
            // タイルのいちばん近い所までの距離で、格子の細かさを決める
            const dx = @max(@abs(eye[0] - o[0] - SPAN / 2) - SPAN / 2, 0);
            const dz = @max(@abs(eye[2] - o[1] - SPAN / 2) - SPAN / 2, 0);
            const d = @sqrt(dx * dx + dz * dz + eye[1] * eye[1]);
            if (d * fog > 1.25) continue; // 霧の向こう
            const g = &grids[if (d < 260) 0 else if (d < 900) 1 else 2];
            c.glUniform4f(ut, o[0], o[1], SPAN, @floatFromInt(i));
            c.glBindVertexArray(g.vao);
            c.glDrawElements(c.GL_TRIANGLES, g.count, c.GL_UNSIGNED_INT, null);
        }
        c.glEnable(c.GL_BLEND);
        c.glBlendFunc(c.GL_ONE, c.GL_ONE);
        c.glDepthMask(c.GL_FALSE);
        for ([_]struct { c.GLuint, *Buf, c.GLenum, [4]f32, [4]f32 }{
            .{ prog_line, &lines, c.GL_LINES, .{ 1, 0.40, 0.14, 0.10 }, .{ 1, 0.46, 0.18, 0.42 } },
            .{ prog_light, &lights, c.GL_POINTS, .{ 1, 0.66, 0.30, 0.75 }, .{ 1, 0.66, 0.30, 0.75 } },
            .{ prog_line, &bars, c.GL_LINES, .{ 1, 0.70, 0.25, 0.45 }, .{ 1, 0.05, 0.20, 1.0 } },
            .{ prog_light, &dots, c.GL_POINTS, .{ 1, 0.70, 0.25, 0.80 }, .{ 1, 0.05, 0.20, 1.0 } },
        }) |b| {
            if (b[1].n == 0) continue;
            pr = use(b[0], &vp, eye, fog);
            c.glUniform1f(c.glGetUniformLocation(pr, "u_ex"), ex);
            c.glUniform1f(c.glGetUniformLocation(pr, "u_lift"), cam.dist * 0.003);
            c.glUniform1f(c.glGetUniformLocation(pr, "u_pull"), if (b[2] == c.GL_POINTS) @min(cam.dist * 0.06, 12) else 0);
            // 灯りの大きさ 4km → 画素
            c.glUniform1f(c.glGetUniformLocation(pr, "u_px"), 4 * @as(f32, @floatFromInt(prev.h)) / (2 * @tan(@as(f32, 0.4))));
            c.glUniform4f(c.glGetUniformLocation(pr, "u_a"), b[3][0], b[3][1], b[3][2], b[3][3]);
            c.glUniform4f(c.glGetUniformLocation(pr, "u_b"), b[4][0], b[4][1], b[4][2], b[4][3]);
            c.glBindVertexArray(b[1].vao);
            c.glDrawArrays(b[2], 0, b[1].n);
        }
        if (road_buf.n > 0) for ([_]struct { c.GLuint, c.GLenum, f32 }{ .{ prog_road, c.GL_LINES, 0 }, .{ prog_road_dot, c.GL_POINTS, 1 } }) |b| {
            pr = use(b[0], &vp, eye, fog);
            c.glUniform1f(c.glGetUniformLocation(pr, "u_ex"), ex);
            c.glUniform1f(c.glGetUniformLocation(pr, "u_dot"), b[2]);
            c.glUniform1f(c.glGetUniformLocation(pr, "u_a"), road_a);
            c.glUniform1f(c.glGetUniformLocation(pr, "u_time"), road_t);
            c.glUniform1f(c.glGetUniformLocation(pr, "u_px"), 3 * @as(f32, @floatFromInt(prev.h)) / (2 * @tan(@as(f32, 0.4))));
            c.glBindVertexArray(road_buf.vao);
            c.glDrawArrays(b[1], 0, road_buf.n);
        };
        if (walls.n > 0) {
            pr = use(prog_wall, &vp, eye, fog);
            c.glUniform1f(c.glGetUniformLocation(pr, "u_dist"), cam.dist);
            c.glUniform1f(c.glGetUniformLocation(pr, "u_time"), @mod(t, 1000));
            c.glBindVertexArray(walls.vao);
            c.glDrawArrays(c.GL_TRIANGLES, 0, walls.n);
        }
        for (live.erupt) |e| {
            pr = use(prog_plume, &vp, eye, fog);
            const o = lift(e.x, e.z, ground(e.x, e.z), ex);
            // 煙は重ねても白く飛ばないように、上から塗る
            c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
            c.glUniform3f(c.glGetUniformLocation(pr, "u_o"), o[0], o[1], o[2]);
            c.glUniform1f(c.glGetUniformLocation(pr, "u_size"), 16);
            c.glUniform1f(c.glGetUniformLocation(pr, "u_time"), @mod(t, 1000));
            c.glUniform1f(c.glGetUniformLocation(pr, "u_px"), @as(f32, @floatFromInt(prev.h)) / (2 * @tan(@as(f32, 0.4))));
            c.glBindVertexArray(grids[2].vao);
            c.glDrawArrays(c.GL_POINTS, 0, 420);
        }
    }
    city.endFb(cv, view, prev);
}

fn use(pr: c.GLuint, vp: *const city.Mat, eye: [3]f32, fog: f32) c.GLuint {
    c.glUseProgram(pr);
    c.glUniformMatrix4fv(c.glGetUniformLocation(pr, "u_vp"), 1, c.GL_FALSE, vp);
    c.glUniform2f(c.glGetUniformLocation(pr, "u_c"), cam.p[0], cam.p[1]);
    c.glUniform3f(c.glGetUniformLocation(pr, "u_eye"), eye[0], eye[1], eye[2]);
    c.glUniform3f(c.glGetUniformLocation(pr, "u_sky"), SKY.r, SKY.g, SKY.b);
    c.glUniform1f(c.glGetUniformLocation(pr, "u_fog"), fog);
    return pr;
}

/// 出来事の印: 今の所の旗、震源と深さ、ほかの地震と火山
fn marks(cv: *gfx.Canvas, vp: city.Mat, view: [4]f32, ex: f32, u: f32, t: f32) void {
    const now = std.time.timestamp();
    // 今の所の近くでは、はっきり
    const near = std.math.clamp(1 - (std.math.hypot(cur.p[0] - cam.p[0], cur.p[1] - cam.p[1]) / cam.dist - 0.35) / 0.5, 0, 1) * std.math.clamp(1 - (cam.dist / @max(cur.dist, 1) - 1.8) / 2, 0, 1);
    if (cur.kind == .quake and cur.i < live.quake.len and near > 0.01) {
        const q = live.quake[cur.i];
        const top = lift(q.x, q.z, ground(q.x, q.z), ex);
        // 震源は地面の下。光が地表へ昇る
        const hyp = [3]f32{ top[0], top[1] - ground(q.x, q.z) * 0.001 * ex - @max(q.dep, 0), top[2] };
        if (city.project(vp, top, view)) |a| if (city.project(vp, hyp, view)) |b| {
            cv.line(a[0], a[1], b[0], b[1], 1.5 * u, ORANGE.alpha(0.55 * near));
            for (0..3) |i| {
                const f = @mod(t * 0.45 + @as(f32, @floatFromInt(i)) / 3, 1);
                const x = b[0] + (a[0] - b[0]) * f;
                const y = b[1] + (a[1] - b[1]) * f;
                cv.rect(x - 2.5 * u, y - 2.5 * u, 5 * u, 5 * u, 2.5 * u, AMBER.alpha(near * (0.3 + 0.7 * f)));
            }
            for ([_]f32{ 12, 7, 3.5 }, [_]f32{ 0.18, 0.4, 1 }) |r, al| cv.rect(b[0] - r * u, b[1] - r * u, 2 * r * u, 2 * r * u, r * u, RED.alpha(al * near));
            if (q.dep > 0) {
                var lb: [40]u8 = undefined;
                _ = cv.text(b[0] + 16 * u, b[1] + 4 * u, 11 * u, AMBER.alpha(near), std.fmt.bufPrint(&lb, "震源 深さ {d:.0}km", .{q.dep}) catch "", .{ .bold = true });
                _ = city.freeSpot(b[0] - 12 * u, b[1] - 12 * u, 130 * u, 24 * u);
            }
        };
    } else if (near > 0.01 and cur.kind != .all and cur.kind != .warn and cur.kind != .tsunami) {
        if (city.project(vp, lift(cur.p[0], cur.p[1], ground(cur.p[0], cur.p[1]), ex), view)) |p| {
            const top = p[1] - 64 * u;
            cv.line(p[0], p[1], p[0], top, 1 * u, ORANGE.alpha(near));
            cv.rect(p[0] - 2 * u, p[1] - 2 * u, 4 * u, 4 * u, 2 * u, RED.alpha(near));
            var lb: [32]u8 = undefined;
            const tw = cv.text(p[0] + 7 * u, top + 12 * u, 16 * u, INK.alpha(near), cur.name, .{ .bold = true });
            if (cur.h > 0) _ = cv.text(p[0] + 7 * u, top + 27 * u, 10 * u, AMBER.alpha(near), std.fmt.bufPrint(&lb, "標高 {d:.0} m", .{cur.h}) catch "", .{ .bold = true });
            _ = city.freeSpot(p[0], top, tw + 14 * u, 34 * u);
        }
    }
    for (live.quake, 0..) |q, i| {
        if (cur.kind == .quake and cur.i == i and near > 0.5) continue;
        const p = city.project(vp, lift(q.x, q.z, 0, ex), view) orelse continue;
        if (!within(view, p, 10 * u)) continue;
        const r = (3 + @as(f32, @floatFromInt(q.max)) * 1.8) * u;
        const f = std.math.clamp(1 - @as(f32, @floatFromInt(now - q.t)) / (2 * 86400), 0.25, 1);
        cv.rect(p[0] - r, p[1] - r, 2 * r, 2 * r, r, RED.alpha(0.22 * f));
        cv.rectBorder(p[0] - r, p[1] - r, 2 * r, 2 * r, r, .{ .a = 0 }, kindColor(.quake).alpha(f), 1.2 * u);
        if (q.max >= 3 and city.freeSpot(p[0] + r, p[1] - 8 * u, 52 * u, 14 * u)) {
            var lb: [24]u8 = undefined;
            _ = cv.text(p[0] + r + 3 * u, p[1] + 4 * u, 10 * u, INK.alpha(f), std.fmt.bufPrint(&lb, "震度 {s}", .{jma.shindoName(q.max)}) catch "", .{ .bold = true });
        }
    }
    for (live.volcano) |v| {
        if ((cur.kind == .volcano or cur.kind == .erupt) and std.math.hypot(cur.p[0] - v.x, cur.p[1] - v.z) < 12 and near > 0.5) continue;
        const p = city.project(vp, lift(v.x, v.z, ground(v.x, v.z), ex), view) orelse continue;
        if (!within(view, p, 10 * u)) continue;
        const k = if (v.lv >= 4) Color.hex(0xd84cff) else if (v.lv == 3) RED else AMBER;
        const g = 0.35 + 0.2 * @sin(t * 2.4 + p[0]);
        cv.rect(p[0] - 9 * u, p[1] - 9 * u, 18 * u, 18 * u, 9 * u, k.alpha(g * 0.5));
        _ = cv.text(p[0], p[1] + 4 * u, 11 * u, k, "▲", .{ .bold = true, .alignment = .center });
        _ = city.freeSpot(p[0] - 7 * u, p[1] - 7 * u, 14 * u, 14 * u);
    }
    // 火災・事故・事件: 市区町村の位置に立つ短い光。同じ所に種類が重なったら横にずらす
    for (inc.c) |n| {
        const k = incKind(n);
        var p = city.project(vp, lift(n.x, n.z, ground(n.x, n.z), ex), view) orelse continue;
        p[0] += (@as(f32, @floatFromInt(@intFromEnum(n.kind))) - 1) * 5 * u;
        // 左上の見出しには重ねない
        if (!within(view, p, 26 * u) or (p[1] < view[1] + 150 * u and p[0] < view[0] + view[2] * 0.45)) continue;
        const col = kindColor(k);
        // 新しいほど明るく、6 時間以内は明滅する
        const f = std.math.clamp(1 - @as(f32, @floatFromInt(now - n.t)) / (2 * 86400), 0.35, 1);
        const g = if (now - n.t < 6 * 3600) 0.32 + 0.16 * @sin(t * 2.4 + p[0]) else 0.24;
        const top = p[1] - 18 * u;
        cv.line(p[0], p[1], p[0], top, 1.5 * u, col.alpha(0.75 * f));
        cv.rect(p[0] - 7 * u, top - 7 * u, 14 * u, 14 * u, 7 * u, col.alpha(g * f));
        cv.rect(p[0] - 2.5 * u, top - 2.5 * u, 5 * u, 5 * u, 2.5 * u, col.alpha(f));
        if (cam.dist < 420 and city.freeSpot(p[0] + 7 * u, top - 7 * u, 24 * u, 14 * u)) _ = cv.text(p[0] + 8 * u, top + 4 * u, 10 * u, col.alpha(f), kindName(k), .{ .bold = true });
    }
    // 監視カメラのある火山: 光の点。近づくと名前も
    for (cams, 0..) |cm, i| {
        if (i > 0 and volcanoOf(cams[i - 1]) == volcanoOf(cm)) continue;
        // 今の所には旗が立っている
        if ((calm(cur.kind) or cur.kind == .volcano or cur.kind == .erupt) and near > 0.01 and std.math.hypot(cur.p[0] - cm.x, cur.p[1] - cm.z) < 12) continue;
        const p = city.project(vp, lift(cm.x, cm.z, ground(cm.x, cm.z), ex), view) orelse continue;
        if (!within(view, p, 10 * u) or !city.freeSpot(p[0] - 4 * u, p[1] - 4 * u, 8 * u, 8 * u)) continue;
        cv.rect(p[0] - 6 * u, p[1] - 6 * u, 12 * u, 12 * u, 6 * u, INK.alpha(0.16));
        cv.rect(p[0] - 2 * u, p[1] - 2 * u, 4 * u, 4 * u, 2 * u, INK.alpha(0.95));
        const f = std.math.clamp((700 - cam.dist) / 200, 0, 1) * std.math.clamp(2.2 - std.math.hypot(cm.x - cam.p[0], cm.z - cam.p[1]) / (cam.dist * 0.75), 0, 1);
        if (f < 0.05) continue;
        const w = @as(f32, @floatFromInt(std.unicode.utf8CountCodepoints(cm.m) catch 0)) * 10 * u;
        if (city.freeSpot(p[0] + 7 * u, p[1] - 6 * u, w, 12 * u)) _ = cv.text(p[0] + 8 * u, p[1] + 4 * u, 10 * u, INK.alpha(0.9 * f), cm.m, .{ .bold = true });
    }
}
fn within(v: [4]f32, p: [2]f32, m: f32) bool {
    return p[0] > v[0] + m and p[1] > v[1] + m and p[0] < v[0] + v[2] - m and p[1] < v[1] + v[3] - m;
}

/// 地名: 遠くでは都道府県(予報区)、近くではその中の地域
fn labels(cv: *gfx.Canvas, vp: city.Mat, view: [4]f32, ex: f32, u: f32) void {
    const b = geo orelse return;
    const far = std.math.clamp((cam.dist - 480) / 160, 0, 1);
    for (np.readGeo(b).?.names) |n| {
        const a = if (n.big == 1) far else 1 - far;
        if (a < 0.05) continue;
        const d = std.math.hypot(n.x - cam.p[0], n.z - cam.p[1]);
        const fade = a * std.math.clamp(2.2 - d / (cam.dist * 0.75), 0, 1);
        if (fade < 0.05) continue;
        const p = city.project(vp, lift(n.x, n.z, n.h, ex), view) orelse continue;
        const s = n.s[0..n.n];
        const size = 11 * u;
        const w = @as(f32, @floatFromInt(std.unicode.utf8CountCodepoints(s) catch 0)) * size;
        if (p[0] - w / 2 < view[0] or p[0] + w / 2 > view[0] + view[2] or p[1] < view[1] + 60 * u or p[1] > view[1] + view[3] - 30 * u) continue;
        if (!city.freeSpot(p[0] - w / 2 - 3 * u, p[1] - size, w + 6 * u, size + 5 * u)) continue;
        _ = cv.text(p[0], p[1], size, INK.alpha(0.72 * fade), s, .{ .bold = true, .alignment = .center });
    }
}

/// 計器: 左上 = 今の所、中央上 = 方位、右上 = 時刻・位置・高さ、右下 = 出典
fn hud(cv: *gfx.Canvas, v: [4]f32, u: f32, t: f32, eye: [3]f32, at: [3]f32, still: bool) void {
    const x = v[0] + 24 * u + 200 * u * panel;
    const xr = v[0] + v[2] - 24 * u;
    const mid = v[0] + v[2] / 2;
    const bot = v[1] + v[3];
    var lb: [320]u8 = undefined;
    _ = cv.text(x, v[1] + 30 * u, 10 * u, DIM, if (fly.on) (std.fmt.bufPrint(&lb, "日本 · 巡回{s}{s} · 触ると止まる", .{ if (cur.kind == .place or cur.kind == .all) "" else " · ", kindName(cur.kind) }) catch "") else "日本 · 手動", .{ .bold = true });
    // 巡っている間は出来事の名前と文、手で動かしている間は見ている所にいちばん近い地域
    if (fly.on) {
        _ = cv.text(x, v[1] + 74 * u, 42 * u, INK, cur.name, .{ .bold = true, .max_w = mid - x - 120 * u });
        _ = cv.text(x, v[1] + 98 * u, 15 * u, if (cur.kind == .tsunami or group(cur.kind) > 1) kindColor(cur.kind) else RED, cur.sub, .{ .bold = true, .max_w = mid - x });
        _ = cv.text(x, v[1] + 116 * u, 11 * u, INK.alpha(0.8), cur.info, .{ .max_w = mid - x });
    } else if (cam.dist > 1500) {
        _ = cv.text(x, v[1] + 74 * u, 42 * u, INK, OVERVIEW.name, .{ .bold = true });
    } else {
        if (regionAt(cam.p)) |n| _ = cv.text(x, v[1] + 74 * u, 42 * u, INK, n.s[0..n.n], .{ .bold = true });
    }
    // 手で動かしている間は、見ている所の近くの国道も
    if (!fly.on and cam.dist < 300) {
        var best: ?roads.Point = null;
        var bd: f32 = 15;
        for (road.p) |q| {
            const p = roadAt(q);
            const d = std.math.hypot(p[0] - cam.p[0], p[1] - cam.p[1]);
            if (d < bd) {
                bd = d;
                best = q;
            }
        }
        if (best) |q| {
            var fb = std.heap.FixedBufferAllocator.init(&lb);
            _ = cv.text(x, v[1] + 98 * u, 13 * u, GOLD, std.fmt.allocPrint(fb.allocator(), "近くの国道 · 5 分間に {d} 台", .{roads.total(q)}) catch "", .{ .bold = true });
            fb.reset();
            _ = cv.text(x, v[1] + 116 * u, 11 * u, INK.alpha(0.8), roadText(fb.allocator(), q) catch "", .{ .max_w = mid - x });
        }
    }
    // 緊急の知らせの帯
    if (t < banner_t and (cur.key != banner_key or cur.kind == .eew or !fly.on)) {
        const s = banner[0..banner_len];
        const w = @min(v[2] * 0.6, 760 * u);
        const y = v[1] + 132 * u;
        cv.rect(mid - w / 2, y, w, 30 * u, 0, Color.hex(0x2a0604).alpha(0.92));
        cv.rectBorder(mid - w / 2, y, w, 30 * u, 0, .{ .a = 0 }, RED.alpha(if (still) 1 else 0.65 + 0.35 * @sin(t * 5)), 1.5 * u);
        _ = cv.text(mid, y + 20 * u, 14 * u, INK, s, .{ .bold = true, .alignment = .center, .max_w = w - 20 * u });
    }
    // 地域の色の意味
    var kx = x;
    for ([_]struct { u8, []const u8, Color }{ .{ 2, "注意報", AMBER.alpha(0.55) }, .{ 3, "警報", Color.hex(0xff2c14) }, .{ 4, "危険警報", Color.hex(0xc42cff) }, .{ 5, "特別警報", Color.hex(0xec60ff) } }) |k| {
        for (live.warn) |w| {
            if (for (w.at) |r| {
                if (r[1] == k[0]) break true;
            } else false) break;
        } else continue;
        cv.rect(kx, bot - 30 * u, 9 * u, 9 * u, 0, k[2]);
        kx += 14 * u + cv.text(kx + 13 * u, bot - 22 * u, 10 * u, INK.alpha(0.8), k[1], .{ .bold = true }) + 12 * u;
    }

    if (road.p.len > 0) {
        cv.rect(kx + 3 * u, bot - 32 * u, 2 * u, 11 * u, 0, GOLD);
        kx += 14 * u + cv.text(kx + 13 * u, bot - 22 * u, 10 * u, INK.alpha(0.8), "国道の交通量", .{ .bold = true }) + 12 * u;
    }
    if (cams.len > 0) {
        cv.rect(kx + 2 * u, bot - 28 * u, 5 * u, 5 * u, 2.5 * u, INK);
        kx += 14 * u + cv.text(kx + 13 * u, bot - 22 * u, 10 * u, INK.alpha(0.8), "監視カメラのある火山", .{ .bold = true }) + 12 * u;
    }
    if (inc.c.len > 0) for ([_]Kind{ .fire, .accident, .crime }) |k| {
        cv.rect(kx + 2 * u, bot - 28 * u, 5 * u, 5 * u, 2.5 * u, kindColor(k));
        kx += 14 * u + cv.text(kx + 13 * u, bot - 22 * u, 10 * u, INK.alpha(0.8), kindName(k), .{ .bold = true }) + 8 * u;
    };

    city.compass(cv, mid, v[1] + 24 * u, u, @mod(std.math.atan2(at[0] - eye[0], -(at[2] - eye[2])) * 180 / std.math.pi + 360, 360));

    const s: u32 = @intCast(@mod(std.time.timestamp() + 9 * 3600, 86400));
    const g = np.geo(cam.p);
    _ = cv.text(xr, v[1] + 48 * u, 28 * u, INK, std.fmt.bufPrint(&lb, "{d:0>2}:{d:0>2}:{d:0>2}", .{ s / 3600, s % 3600 / 60, s % 60 }) catch "", .{ .bold = true, .alignment = .right });
    _ = cv.text(xr, v[1] + 68 * u, 11 * u, INK.alpha(0.85), std.fmt.bufPrint(&lb, "{d:.3}N  {d:.3}E", .{ g[0], g[1] }) catch "", .{ .bold = true, .alignment = .right });
    _ = cv.text(xr, v[1] + 84 * u, 11 * u, ORANGE, std.fmt.bufPrint(&lb, "ALT {d:.0}km  標高 ×{d:.1}", .{ eye[1], exag(cam.dist) }) catch "", .{ .bold = true, .alignment = .right });

    // いつの情報か。取れないときは、古い時刻を赤で
    const dead = live.t != 0 and std.time.timestamp() - live.t > 180; // 集める側が止まった
    const old = live.stale != 0 or dead;
    const ls: u32 = @intCast(@mod((if (live.stale != 0) live.stale else live.t) + 9 * 3600, 86400));
    _ = cv.text(xr, v[1] + 100 * u, 10 * u, if (old) RED else DIM, if (live.t == 0) "出来事を受信待ち" else if (live.stale != 0 and live.stale < 1000) "一部の情報を受信できません" else std.fmt.bufPrint(&lb, "{s}{d:0>2}:{d:0>2} 時点", .{ if (old) "一部を更新できません " else "気象庁 ", ls / 3600, ls % 3600 / 60 }) catch "", .{ .bold = old, .alignment = .right });

    if (items.len > 0 and items[0].pri >= 70) _ = cv.text(xr, bot - 51 * u, 11 * u, INK, "避難の判断は、気象庁・自治体の最新の情報で", .{ .bold = true, .alignment = .right });

    if (tex == 0 or dem != null) {
        const my = v[1] + v[3] / 2;
        const msg = if (note_len > 0) note[0..note_len] else if (fd < 0) "ame-nippon を起動できません" else if (load_i > 0) std.fmt.bufPrint(&lb, "地形を受け取り中 {d} / {d}(初回だけ)", .{ load_i, load_n }) catch "" else "地形を読み込み中";
        _ = cv.text(mid, my, 14 * u, DIM.alpha(if (still) 1 else 0.75 + 0.25 * @sin(t * 4)), msg, .{ .alignment = .center });
        if (load_i > 0 and note_len == 0) {
            cv.rect(mid - 120 * u, my + 14 * u, 240 * u, 2 * u, 0, DIM.alpha(0.3));
            cv.rect(mid - 120 * u, my + 14 * u, 240 * u * @as(f32, @floatFromInt(load_i)) / @as(f32, @floatFromInt(load_n)), 2 * u, 0, ORANGE);
        }
    }
    if (panel > 0.02) _ = cv.text(mid, v[1] + 66 * u, 10 * u, DIM.alpha(panel), "ドラッグで移動 · 右ドラッグで回転 · ホイールで寄る", .{ .alignment = .center });
    if (inc.t != 0) {
        const m: u32 = @intCast(@mod(@divFloor(inc.t, 60) + 9 * 60, 1440));
        const late = std.time.timestamp() - inc.t > 3600;
        _ = cv.text(xr, bot - 36 * u, 9 * u, if (late) RED else DIM, std.fmt.bufPrint(&lb, "火災・事故・事件: Google ニュースの見出しから種類と市区町村だけを推定(直近 2 日、{d:0>2}:{d:0>2} 時点)。誤りや漏れがあります{s}", .{ m / 60, m % 60, if (late) "(更新できません)" else "" }) catch "", .{ .alignment = .right });
    }
    if (road.p.len > 0) {
        const m: u32 = @intCast(@mod(@divFloor(road.t, 60) + 9 * 60, 1440));
        const late = std.time.timestamp() - road.t > 3600;
        _ = cv.text(xr, bot - 23 * u, 9 * u, if (late) RED else DIM, std.fmt.bufPrint(&lb, "交通量: 交通量 API(国土交通省)による {d:0>2}:{d:0>2} の参考値を加工して作成。内容は国土交通省が保証したものではありません{s}", .{ m / 60, m % 60, if (late) "(更新できません)" else "" }) catch "", .{ .alignment = .right });
    }
    _ = cv.text(xr, bot - 10 * u, 9 * u, DIM, "地形: 国土地理院 地理院タイル(標高)を加工 maps.gsi.go.jp/development/ichiran.html · 境界・地名・警報・地震・津波・火山: 気象庁ホームページを加工して作成 · 緊急地震速報: P2P地震情報 · 灯り: PLATEAU の都市", .{ .alignment = .right });
}

pub fn pointer(ev: surface.PointerEvent, t: f32) bool {
    if (ev.kind != .leave) panel_t = t;
    const a = area_last;
    const inside = ev.x >= a[0] and ev.y >= a[1] and ev.x < a[0] + a[2] and ev.y < a[1] + a[3];
    switch (ev.kind) {
        .press => if (inside) {
            drag = if (ev.button == city.BTN_RIGHT) 2 else 1;
            drag_xy = .{ ev.x, ev.y };
            user_t = t;
            return true;
        },
        .release, .leave => drag = 0,
        .motion, .enter => if (drag != 0) {
            const dx = ev.x - drag_xy[0];
            const dy = ev.y - drag_xy[1];
            drag_xy = .{ ev.x, ev.y };
            user_t = t;
            if (drag == 2) {
                cam.yaw -= dx * 0.006;
                cam.pitch = std.math.clamp(cam.pitch + dy * 0.004, 0.2, 1.45);
            } else {
                const k = cam.dist / @max(a[3], 1) * 0.9;
                const cy = @cos(cam.yaw);
                const sy = @sin(cam.yaw);
                const up = @max(@sin(cam.pitch), 0.3);
                cam.p[0] = std.math.clamp(cam.p[0] - (dx * cy + dy * sy / up) * k, -1500, 1300);
                cam.p[1] = std.math.clamp(cam.p[1] - (-dx * sy + dy * cy / up) * k, -1300, 1700);
            }
            return true;
        },
        .scroll => if (inside) {
            dist_target = std.math.clamp(dist_target * @exp(ev.scroll * 0.01), MIN_DIST, MAX_DIST);
            user_t = t;
            return true;
        },
    }
    return false;
}
