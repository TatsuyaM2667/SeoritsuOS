// ame-nippon: オペレーションスペースの「日本」(日本列島の 3D 地図)のために、地形と境界を用意して JSON の行で知らせる。
// ame-shell がこの画面を出している間だけ起動し、戻したら止める。どれも鍵の要らない公開データで、使う人の機械が配信元から取る(同梱しない):
//   {"k":"dem","path":…}       地形(国土地理院の標高タイル dem_png を 1 つにまとめたもの。初回だけ取る)
//   {"k":"geo","path":…}       予報区の境の線と地名(気象庁ホームページの class10s.json・area.json を加工。30 日ごとに取り直す)
//   {"k":"load","i":…,"n":…}   地形を取っている間の進み
//   {"k":"err","s":…}          取れなかった(1 分後にやり直す)
// 親が終わる(pipe が閉じる)とすぐ終わる。
const std = @import("std");
const np = @import("ame_lib").nippon;
extern "c" fn stbi_load_from_memory(p: [*]const u8, n: c_int, w: *c_int, h: *c_int, comp: *c_int, want: c_int) ?[*]u8;

const UA = "Mozilla/5.0 (X11; Linux x86_64) ame-intel";
const GSI = "https://cyberjapandata.gsi.go.jp/xyz/dem_png";
const JMA = "https://www.jma.go.jp/bosai/common/const";
const GEO_DAYS = 30;
/// 同時に取る数(配信元に負荷をかけない)
const WORKERS = 4;
const ALL = np.NX * np.NY;
const ca = std.heap.c_allocator;

var out_mu: std.Thread.Mutex = .{};
fn emit(v: anytype) void {
    out_mu.lock();
    defer out_mu.unlock();
    var o = std.ArrayList(u8).init(ca);
    defer o.deinit();
    std.json.stringify(v, .{}, o.writer()) catch return;
    o.append('\n') catch return;
    std.io.getStdOut().writeAll(o.items) catch std.process.exit(0);
}

/// 秒だけ待つ。その間に親が終わったら終わる
fn wait(sec: i32) void {
    var pf = [_]std.posix.pollfd{.{ .fd = 1, .events = 0, .revents = 0 }};
    if ((std.posix.poll(&pf, if (sec < 0) -1 else sec * 1000) catch 0) > 0) std.process.exit(0);
}

/// HTTP の失敗(404 など)でも本文を返す。つながらないときだけ error
fn fetch(a: std.mem.Allocator, url: []const u8, max: usize) ![]u8 {
    const r = try std.process.Child.run(.{ .allocator = a, .argv = &.{ "ame-yatagarasu", "-s", "-L", "--compressed", "--max-time", "60", "-A", UA, url }, .max_output_bytes = max });
    if (r.term != .Exited or r.term.Exited != 0) return error.FetchFailed;
    return r.stdout;
}

pub fn main() !void {
    var db: [512]u8 = undefined;
    const dir = if (std.posix.getenv("XDG_CACHE_HOME")) |x|
        try std.fmt.bufPrint(&db, "{s}/ame-shell/nippon", .{x})
    else
        try std.fmt.bufPrint(&db, "{s}/.cache/ame-shell/nippon", .{std.posix.getenv("HOME") orelse return error.NoHome});
    try std.fs.cwd().makePath(dir);
    // 親が閉じたら、取っている途中でも終わる
    (try std.Thread.spawn(.{}, struct {
        fn f() void {
            wait(-1);
        }
    }.f, .{})).detach();
    const dem = try std.fmt.allocPrint(ca, "{s}/dem.bin", .{dir});
    const geo = try std.fmt.allocPrint(ca, "{s}/geo.bin", .{dir});
    const heights = while (true) {
        if (std.fs.cwd().readFileAlloc(ca, dem, np.demBytes(ALL))) |b| {
            if (np.readDem(b)) |d| break d;
            ca.free(b);
        } else |_| {}
        makeDem(dem) catch |e| {
            emit(.{ .k = "err", .s = @errorName(e) });
            wait(60);
        };
    };
    emit(.{ .k = "dem", .path = dem });
    while (true) {
        const old = if (std.fs.cwd().statFile(geo)) |st| @divFloor(std.time.nanoTimestamp() - st.mtime, std.time.ns_per_day) else |_| 9999;
        if (old >= GEO_DAYS) makeGeo(geo, heights) catch |e| {
            std.log.warn("境界: {s}", .{@errorName(e)});
            // 前のものがあれば、それを使う
            if (old == 9999) {
                emit(.{ .k = "err", .s = @errorName(e) });
                wait(60);
                continue;
            }
        };
        break;
    }
    emit(.{ .k = "geo", .path = geo });
    wait(-1);
}

// ---------------------------------------------------------------------------
// 地形
// ---------------------------------------------------------------------------

const Tiles = struct {
    next: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    done: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// タイルごとの 256 × 256 の標高。海だけの所は null のまま
    h: [ALL]?[]f16 = .{null} ** ALL,

    fn work(s: *Tiles) void {
        while (!s.failed.load(.acquire)) {
            const i = s.next.fetchAdd(1, .monotonic);
            if (i >= ALL) return;
            s.h[i] = tile(np.X0 + i % np.NX, np.Y0 + i / np.NX) catch {
                s.failed.store(true, .release);
                return;
            };
            emit(.{ .k = "load", .i = s.done.fetchAdd(1, .monotonic) + 1, .n = ALL });
        }
    }
};

/// 1 枚。海だけのタイルは配信元に無く、XML の断りが返る(それ以外の返事は失敗にして、海と取り違えない)
fn tile(x: usize, y: usize) !?[]f16 {
    var ub: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&ub, "{s}/{d}/{d}/{d}.png", .{ GSI, np.Z, x, y });
    const b = try fetch(ca, url, 1 << 20);
    defer ca.free(b);
    if (!std.mem.startsWith(u8, b, "\x89PNG")) {
        return if (std.mem.indexOf(u8, b, "<Code>NoSuchKey</Code>") != null or std.mem.indexOf(u8, b, "<Code>AccessDenied</Code>") != null) null else error.BadTile;
    }
    var w: c_int = 0;
    var h: c_int = 0;
    var n: c_int = 0;
    const px = stbi_load_from_memory(b.ptr, @intCast(b.len), &w, &h, &n, 3) orelse return error.BadTile;
    defer std.c.free(px);
    if (w != np.TILE or h != np.TILE) return error.BadTile;
    const out = try ca.alloc(f16, np.TILE * np.TILE);
    for (out, 0..) |*o, i| o.* = np.height(px[i * 3], px[i * 3 + 1], px[i * 3 + 2]);
    return out;
}

fn makeDem(path: []const u8) !void {
    var s = Tiles{};
    defer for (s.h) |t| if (t) |x| ca.free(x);
    var th: [WORKERS]std.Thread = undefined;
    for (&th) |*t| t.* = try std.Thread.spawn(.{}, Tiles.work, .{&s});
    for (th) |t| t.join();
    if (s.failed.load(.acquire)) return error.TerrainUnavailable;
    var n: u32 = 0;
    for (s.h) |t| n += @intFromBool(t != null);
    if (n == 0) return error.TerrainUnavailable;
    var f = std.ArrayList(u8).init(ca);
    defer f.deinit();
    try f.ensureTotalCapacity(np.demBytes(n));
    f.appendSliceAssumeCapacity(std.mem.asBytes(&np.DemHead{ .n = n }));
    for (s.h, 0..) |t, i| if (t != null) {
        const id = [2]u16{ @intCast(np.X0 + i % np.NX), @intCast(np.Y0 + i / np.NX) };
        f.appendSliceAssumeCapacity(std.mem.asBytes(&id));
    };
    for (s.h, 0..) |t, i| if (t != null) for (0..np.RES) |y| for (0..np.RES) |x| {
        // 257 列目・行目は、隣のタイルの最初
        const c = i % np.NX + x / np.TILE;
        const r = i / np.NX + y / np.TILE;
        const v: f16 = if (c >= np.NX or r >= np.NY) np.SEA else if (s.h[r * np.NX + c]) |q| q[(y % np.TILE) * np.TILE + x % np.TILE] else np.SEA;
        f.appendSliceAssumeCapacity(std.mem.asBytes(&v));
    };
    try save(path, f.items);
}

/// 途中で切れたファイルを残さない
fn save(path: []const u8, data: []const u8) !void {
    var tb: [600]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&tb, "{s}.part", .{path});
    try std.fs.cwd().writeFile(.{ .sub_path = tmp, .data = data });
    try std.fs.cwd().rename(tmp, path);
}

// ---------------------------------------------------------------------------
// 境界と地名
// ---------------------------------------------------------------------------

/// 線を地形に沿わせる刻み(km)
const STEP = 2.0;

fn makeGeo(path: []const u8, dem: np.Dem) !void {
    var ar = std.heap.ArenaAllocator.init(ca);
    defer ar.deinit();
    const a = ar.allocator();
    const area = try fetch(a, JMA ++ "/area.json", 4 << 20);
    const regions = try np.parseRegions(a, try fetch(a, JMA ++ "/geojson/class10s.json", 8 << 20), area);
    if (regions.len < 47) return error.BadBorders;
    var at: [ALL]?u32 = .{null} ** ALL;
    for (dem.tiles, 0..) |t, i| at[@as(usize, t[1] - np.Y0) * np.NX + (t[0] - np.X0)] = @intCast(i);
    const land = Land{ .dem = dem, .at = at };

    var verts = std.ArrayList(np.Vert).init(a);
    for (try np.borders(a, regions)) |e| {
        const p = np.world(e.a[0], e.a[1]);
        const q = np.world(e.b[0], e.b[1]);
        const n: usize = @intFromFloat(@max(@ceil(std.math.hypot(q[0] - p[0], q[1] - p[1]) / STEP), 1));
        for (0..n) |i| for ([_]usize{ i, i + 1 }) |j| {
            const k = @as(f32, @floatFromInt(j)) / @as(f32, @floatFromInt(n));
            const x = p[0] + (q[0] - p[0]) * k;
            const z = p[1] + (q[1] - p[1]) * k;
            try verts.append(.{ .x = x, .z = z, .h = land.h(x, z), .pref = if (e.pref) 1 else 0 });
        };
    }

    // 地名: 地域と、その上の予報区(いちばん広い地域の真ん中に置く)
    var names = std.ArrayList(np.Name).init(a);
    var top = std.AutoArrayHashMap(u32, struct { p: [2]f64, area: f64 }).init(a);
    for (regions) |r| {
        const ce = np.center(r);
        try names.append(land.name(ce.p, r.code, false, r.name));
        const e = try top.getOrPut(r.office);
        if (!e.found_existing or e.value_ptr.area < ce.area) e.value_ptr.* = .{ .p = ce.p, .area = ce.area };
    }
    const js = try std.json.parseFromSliceLeaky(std.json.Value, a, area, .{});
    const offices = np.get(js, "offices") orelse return error.BadBorders;
    for (top.keys(), top.values()) |code, v| {
        var cb: [8]u8 = undefined;
        const o = np.get(offices, try std.fmt.bufPrint(&cb, "{d:0>6}", .{code})) orelse continue;
        const s = np.text(np.get(o, "name"));
        // 「鹿児島県(奄美地方除く)」の断りは、地図の札では省く
        try names.append(land.name(v.p, code, true, s[0 .. std.mem.indexOf(u8, s, "（") orelse s.len]));
    }

    var f = std.ArrayList(u8).init(a);
    try f.appendSlice(std.mem.asBytes(&np.GeoHead{ .n_vert = @intCast(verts.items.len), .n_name = @intCast(names.items.len) }));
    try f.appendSlice(std.mem.sliceAsBytes(verts.items));
    try f.appendSlice(std.mem.sliceAsBytes(names.items));
    try save(path, f.items);
}

const Land = struct {
    dem: np.Dem,
    at: [ALL]?u32,

    /// 地図の点(km)の標高(m)。海は 0
    fn h(l: Land, x: f32, z: f32) f32 {
        const c0 = np.corner(np.X0, np.Y0);
        const k = @as(f32, np.TILE) / @as(f32, @floatCast(np.SPAN));
        const px = (x - c0[0]) * k;
        const pz = (z - c0[1]) * k;
        if (px < 0 or pz < 0 or px >= np.NX * np.TILE or pz >= np.NY * np.TILE) return 0;
        const ix: usize = @intFromFloat(px);
        const iz: usize = @intFromFloat(pz);
        const t = l.at[iz / np.TILE * np.NX + ix / np.TILE] orelse return 0;
        return @max(@as(f32, l.dem.data[@as(usize, t) * np.RES * np.RES + (iz % np.TILE) * np.RES + ix % np.TILE]), 0);
    }

    fn name(l: Land, p: [2]f64, code: u32, big: bool, s: []const u8) np.Name {
        const w = np.world(p[0], p[1]);
        var n = np.Name{ .x = w[0], .z = w[1], .h = l.h(w[0], w[1]), .code = code, .big = @intFromBool(big), .n = 0, .s = [_]u8{0} ** 64 };
        // 字の途中で切らない
        var it = (std.unicode.Utf8View.init(s) catch return n).iterator();
        while (it.nextCodepointSlice()) |ch| {
            if (n.n + ch.len > n.s.len) break;
            @memcpy(n.s[n.n..][0..ch.len], ch);
            n.n += @intCast(ch.len);
        }
        return n;
    }
};
