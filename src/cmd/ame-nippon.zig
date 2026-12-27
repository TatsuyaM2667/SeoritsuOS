// ame-nippon: オペレーションスペースの「日本」(日本列島の 3D 地図)のために、地形と境界と、今出ている警報・地震・津波・噴火を集めて JSON の行で知らせる。
// ame-shell がこの画面を出している間だけ起動し、戻したら止める。どれも鍵の要らない公開データで、使う人の機械が配信元から取る(同梱しない):
//   {"k":"dem","path":…}       地形(国土地理院の標高タイル dem_png を 1 つにまとめたもの。初回だけ取る)
//   {"k":"geo","path":…}       予報区の境の線と地名(気象庁ホームページの class10s.json・area.json を加工。30 日ごとに取り直す)
//                              隣に reg.bin(地域を塗る格子)と coast.bin(津波予報区の海岸線)
//   {"k":"live",…}            今の状態(lib/jma.zig の Live。気象庁ホームページから 1 分ごと)
//   {"k":"cams",…}            火山の監視カメラの一覧
//   {"k":"road",…}            国道の交通量(lib/roads.zig の Roads。10 分ごと)
//   {"k":"inc",…}             火災・事故・事件の種類と市区町村(lib/incident.zig の Incidents。15 分ごと)
//   {"k":"load","i":…,"n":…}   地形を取っている間の進み
//   {"k":"err","s":…}          取れなかった(1 分後にやり直す)
// 親が終わる(pipe が閉じる)とすぐ終わる。
const std = @import("std");
const np = @import("ame_lib").nippon;
const jma = @import("ame_lib").jma;
const roads = @import("ame_lib").roads;
const incident = @import("ame_lib").incident;
const citydata = @import("ame_lib").citydata;
extern "c" fn stbi_load_from_memory(p: [*]const u8, n: c_int, w: *c_int, h: *c_int, comp: *c_int, want: c_int) ?[*]u8;

const UA = "Mozilla/5.0 (X11; Linux x86_64) ame-intel";
const GSI = "https://cyberjapandata.gsi.go.jp/xyz/dem_png";
const BOSAI = "https://www.jma.go.jp/bosai";
const JMA = BOSAI ++ "/common/const";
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
    // c_allocator はそのまま渡さない: Child.run は中でアロケータの ptr を比べるが、c_allocator の ptr は未定義
    var ar = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer ar.deinit();
    const r = try @import("ame_lib").run.run(.{ .allocator = ar.allocator(), .argv = &.{ "ame-yatagarasu", "-s", "-L", "--compressed", "--max-time", "60", "-A", UA, url }, .max_output_bytes = max });
    if (r.term != .Exited or r.term.Exited != 0) return error.FetchFailed;
    return a.dupe(u8, r.stdout);
}

pub fn main() !void {
    var args = std.process.args();
    _ = args.next();
    if (args.next()) |x| {
        if (!std.mem.eql(u8, x, "cam")) return error.BadArgument;
        return shot(try std.fmt.parseInt(u32, args.next() orelse return error.BadArgument, 10));
    }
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
        const old = if (geoReady(dir, heights.tiles.len)) if (std.fs.cwd().statFile(geo)) |st| @divFloor(std.time.nanoTimestamp() - st.mtime, std.time.ns_per_day) else |_| 9999 else 9999;
        if (old >= GEO_DAYS) makeGeo(dir, heights) catch |e| {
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
    (try std.Thread.spawn(.{}, traffic, .{})).detach();
    (try std.Thread.spawn(.{}, news, .{dir})).detach();
    const place = try Place.load(dir);
    var have_cams = false;
    while (true) {
        live(place) catch |e| std.log.warn("今の状態: {s}", .{@errorName(e)});
        if (!have_cams) {
            if (cams(dir, place)) have_cams = true else |e| std.log.warn("カメラの一覧: {s}", .{@errorName(e)});
        }
        wait(60);
    }
}

/// 境界の 5 つのファイルがそろっていて、読める形か
fn geoReady(dir: []const u8, n: usize) bool {
    var d = std.fs.cwd().openDir(dir, .{}) catch return false;
    defer d.close();
    for ([_][]const u8{ "coast.bin", "city.json", "quake.json", "volcano.json" }) |f| d.access(f, .{}) catch return false;
    const r = d.statFile("reg.bin") catch return false;
    const b = d.readFileAlloc(ca, "geo.bin", 32 << 20) catch return false;
    defer ca.free(b);
    return r.size == np.regBytes(n) and np.readGeo(b) != null;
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

fn makeGeo(dir: []const u8, dem: np.Dem) !void {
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
        try names.append(land.name(ce.p, r.code, r.office, false, r.name));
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
        try names.append(land.name(v.p, code, code, true, s[0 .. std.mem.indexOf(u8, s, "（") orelse s.len]));
    }

    if (regions.len > 255) return error.BadBorders;
    var reg = std.ArrayList(u8).init(a);
    try reg.appendSlice(std.mem.asBytes(&np.RegHead{ .n = @intCast(dem.tiles.len) }));
    for (dem.tiles) |t| try np.paint(a, regions, t, (try reg.addManyAsArray(np.TILE * np.TILE)));
    try save(try std.fmt.allocPrint(a, "{s}/reg.bin", .{dir}), reg.items);

    // 津波予報区の海岸線
    var coast = std.ArrayList(np.Coast).init(a);
    const tj = try std.json.parseFromSliceLeaky(std.json.Value, a, try fetch(a, JMA ++ "/geojson/tsunami.json", 8 << 20), .{});
    for ((np.get(tj, "features") orelse return error.BadCoast).array.items) |ft| {
        const code = std.fmt.parseInt(u32, np.text(np.get(np.get(ft, "properties") orelse continue, "code")), 10) catch continue;
        const g = np.get(ft, "geometry") orelse continue;
        if (!std.mem.eql(u8, np.text(np.get(g, "type")), "MultiLineString")) continue;
        for ((np.get(g, "coordinates") orelse continue).array.items) |ln| {
            const ps = ln.array.items;
            for (ps[0..ps.len -| 1], ps[@min(1, ps.len)..]) |p, q| try coast.append(.{ .code = code, .a = point(p) orelse continue, .b = point(q) orelse continue });
        }
    }
    if (coast.items.len == 0) return error.BadCoast;
    try save(try std.fmt.allocPrint(a, "{s}/coast.bin", .{dir}), std.mem.sliceAsBytes(coast.items));
    // 市区町村の範囲・地震の市区町村の番号・火山の一覧は、そのまま置いて Place が読む
    for ([_][2][]const u8{ .{ "city.json", JMA ++ "/class20relm.json" }, .{ "quake.json", JMA ++ "/earthquake_area.json" }, .{ "volcano.json", BOSAI ++ "/volcano/const/volcano_list.json" } }) |s| {
        const b = try fetch(a, s[1], 4 << 20);
        if (b.len == 0 or (b[0] != '{' and b[0] != '[')) return error.BadList;
        try save(try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, s[0] }), b);
    }

    var f = std.ArrayList(u8).init(a);
    try f.appendSlice(std.mem.asBytes(&np.GeoHead{ .n_vert = @intCast(verts.items.len), .n_name = @intCast(names.items.len) }));
    try f.appendSlice(std.mem.sliceAsBytes(verts.items));
    try f.appendSlice(std.mem.sliceAsBytes(names.items));
    try save(try std.fmt.allocPrint(a, "{s}/geo.bin", .{dir}), f.items);
}

/// [経度, 緯度] → km
fn point(v: std.json.Value) ?[2]f32 {
    if (v != .array or v.array.items.len < 2) return null;
    const lo = number(v.array.items[0]) orelse return null;
    return np.world(number(v.array.items[1]) orelse return null, lo);
}
/// city.json の 1 つ(北東と南西の角)の真ん中(km)
fn middle(b: std.json.Value) ?[2]f32 {
    const ne = np.get(b, "ne") orelse return null;
    const sw = np.get(b, "sw") orelse return null;
    if (ne != .array or sw != .array or ne.array.items.len < 2 or sw.array.items.len < 2) return null;
    const la = (number(ne.array.items[0]) orelse return null) + (number(sw.array.items[0]) orelse return null);
    const lo = (number(ne.array.items[1]) orelse return null) + (number(sw.array.items[1]) orelse return null);
    return np.world(la / 2, lo / 2);
}
fn number(v: std.json.Value) ?f64 {
    return switch (v) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => null,
    };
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

    fn name(l: Land, p: [2]f64, code: u32, up: u32, big: bool, s: []const u8) np.Name {
        const w = np.world(p[0], p[1]);
        var n = np.Name{ .x = w[0], .z = w[1], .h = l.h(w[0], w[1]), .code = code, .up = up, .big = @intFromBool(big), .n = 0, .s = [_]u8{0} ** 64 };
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

// ---------------------------------------------------------------------------
// 今の状態
// ---------------------------------------------------------------------------

/// 番号から場所を引く表(起動の間ずっと持つ)
const Place = struct {
    names: []align(1) const np.Name,
    mounts: []const jma.Mount,
    /// 地震の電文の市区町村の番号 → 真ん中(km)
    city: std.AutoHashMap(u32, [2]f32),

    fn load(dir: []const u8) !Place {
        var d = try std.fs.cwd().openDir(dir, .{});
        defer d.close();
        const V = std.json.Value;
        var ar = std.heap.ArenaAllocator.init(ca);
        defer ar.deinit();
        const a = ar.allocator();
        var p = Place{
            .names = (np.readGeo(try d.readFileAlloc(ca, "geo.bin", 32 << 20)) orelse return error.BadBorders).names,
            .mounts = try jma.parseMounts(ca, try d.readFileAlloc(ca, "volcano.json", 4 << 20)),
            .city = std.AutoHashMap(u32, [2]f32).init(ca),
        };
        const box = try std.json.parseFromSliceLeaky(V, a, try d.readFileAlloc(a, "city.json", 4 << 20), .{});
        const q = try std.json.parseFromSliceLeaky(V, a, try d.readFileAlloc(a, "quake.json", 4 << 20), .{});
        const to = np.get(q, "to_class20") orelse return error.BadList;
        if (to != .object) return error.BadList;
        var it = to.object.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.* != .array or e.value_ptr.array.items.len == 0) continue;
            const b = np.get(box, np.text(e.value_ptr.array.items[0])) orelse continue;
            try p.city.put(std.fmt.parseInt(u32, e.key_ptr.*, 10) catch continue, middle(b) orelse continue);
        }
        return p;
    }
};

/// 情報源。取れなかったときは前のものを使い、いつのものかを画面に出す
const Src = struct { url: []const u8, file: []const u8, body: []u8 = &.{}, t: i64 = 0 };
var srcs = [_]Src{
    .{ .url = BOSAI ++ "/warning/data/r8/map.json", .file = "warn.json" },
    .{ .url = BOSAI ++ "/quake/data/list.json", .file = "quake.json" },
    .{ .url = BOSAI ++ "/tsunami/data/list.json", .file = "tsunami.json" },
    .{ .url = BOSAI ++ "/volcano/data/warning.json", .file = "volcano.json" },
    .{ .url = "https://www.data.jma.go.jp/developer/xml/feed/eqvol.xml", .file = "eqvol.xml" },
};

fn live(pl: Place) !void {
    var ar = std.heap.ArenaAllocator.init(ca);
    defer ar.deinit();
    const a = ar.allocator();
    const now = std.time.timestamp();
    var stale: i64 = 0;
    for (&srcs) |*s| {
        // AME_NIPPON_DIR: 配信元の代わりに、手元のファイルを読む(試験用)
        const b: []u8 = if (std.posix.getenv("AME_NIPPON_DIR")) |dir|
            std.fs.cwd().readFileAlloc(ca, try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, s.file }), 16 << 20) catch &.{}
        else
            fetch(ca, s.url, 16 << 20) catch &.{};
        // 断りのページ(HTML)で、前の正しいものを上書きしない
        if (b.len > 0 and (b[0] == '[' or std.mem.startsWith(u8, b, "<?xml"))) {
            ca.free(s.body);
            s.body = b;
            s.t = now;
        } else {
            ca.free(b);
            if (s.t == 0) s.t = 1;
            stale = if (stale == 0) s.t else @min(stale, s.t);
        }
    }
    emit(jma.Live{
        .t = now,
        .stale = stale,
        .warn = try warns(a, pl, srcs[0].body),
        .quake = try quakes(a, pl, srcs[1].body, now),
        .tsunami = if (srcs[2].body.len > 0) try jma.parseTsunami(a, srcs[2].body, now) else null,
        .volcano = try volcanoes(a, pl, srcs[3].body),
        .erupt = try erupts(a, pl, srcs[4].body, now),
    });
}

/// 地域ごとの警報を、府県予報区ごとにまとめる
fn warns(a: std.mem.Allocator, pl: Place, js: []const u8) ![]jma.Warn {
    if (js.len == 0) return &.{};
    const act = try jma.parseWarnings(a, js);
    const G = struct { lv: u8 = 0, kinds: u64 = 0, t: i64 = 0, at: std.ArrayList([2]u16), sum: [2]f32 = .{ 0, 0 }, n: f32 = 0 };
    var by = std.AutoArrayHashMap(u32, G).init(a);
    for (pl.names, 1..) |n, id| {
        if (n.big == 1) break;
        const w = for (act) |x| {
            if (x.area == n.code) break x;
        } else continue;
        const e = try by.getOrPut(n.up);
        if (!e.found_existing) e.value_ptr.* = .{ .at = std.ArrayList([2]u16).init(a) };
        const g = e.value_ptr;
        try g.at.append(.{ @intCast(id), w.lv });
        // 名前・時刻・場所は、いちばん重い段階の地域のもの
        if (w.lv > g.lv) {
            g.lv = w.lv;
            g.sum = .{ 0, 0 };
            g.n = 0;
            g.t = 0;
        }
        g.kinds |= w.kinds;
        if (w.lv == g.lv) {
            g.sum = .{ g.sum[0] + n.x, g.sum[1] + n.z };
            g.n += 1;
            g.t = @max(g.t, w.t);
        }
    }
    var out = std.ArrayList(jma.Warn).init(a);
    for (by.keys(), by.values()) |up, g| {
        var name: []const u8 = "";
        for (pl.names) |*n| if (n.big == 1 and n.code == up) {
            name = n.s[0..n.n];
        };
        try out.append(.{ .name = name, .text = try jma.warnText(a, g.kinds), .lv = g.lv, .t = g.t, .x = g.sum[0] / g.n, .z = g.sum[1] / g.n, .at = g.at.items });
    }
    return out.items;
}

fn quakes(a: std.mem.Allocator, pl: Place, js: []const u8, now: i64) ![]jma.Quake {
    if (js.len == 0) return &.{};
    var out = std.ArrayList(jma.Quake).init(a);
    for (try jma.parseQuakes(a, js, now - 2 * 86400)) |q| {
        const w = np.world(q.at[0], q.at[1]);
        var c = std.ArrayList([3]f32).init(a);
        // 政令市の区は同じ所になるので、いちばん強いもの 1 つに
        for (q.c) |m| if (pl.city.get(m.code)) |p| {
            const v: f32 = @floatFromInt(m.v);
            for (c.items) |*o| {
                if (o[0] != p[0] or o[1] != p[1]) continue;
                o[2] = @max(o[2], v);
                break;
            } else try c.append(.{ p[0], p[1], v });
        };
        try out.append(.{ .id = q.id, .name = q.name, .t = q.t, .x = w[0], .z = w[1], .dep = q.at[2], .mag = q.mag, .max = q.max, .c = c.items });
    }
    return out.items;
}

fn volcanoes(a: std.mem.Allocator, pl: Place, js: []const u8) ![]jma.Volcano {
    if (js.len == 0) return &.{};
    var out = std.ArrayList(jma.Volcano).init(a);
    for (try jma.parseVolcanoes(a, js, pl.mounts)) |v| {
        const w = np.world(v.m.lat, v.m.lon);
        try out.append(.{ .name = v.m.name, .text = v.text, .lv = v.lv, .t = v.t, .x = w[0], .z = w[1] });
    }
    return out.items;
}

fn erupts(a: std.mem.Allocator, pl: Place, xml: []const u8, now: i64) ![]jma.Erupt {
    var out = std.ArrayList(jma.Erupt).init(a);
    for (try jma.parseErupts(a, xml, pl.mounts, now - 86400)) |e| {
        const w = np.world(e.m.lat, e.m.lon);
        try out.append(.{ .name = e.m.name, .text = e.text, .t = e.t, .x = w[0], .z = w[1] });
    }
    return out.items;
}

// ---------------------------------------------------------------------------
// 火山の監視カメラ
// ---------------------------------------------------------------------------

const VOLCAM = "https://www.data.jma.go.jp/vois/data/obs";

/// カメラの一覧(境界と同じく 30 日ごとに取り直す)
fn cams(dir: []const u8, pl: Place) !void {
    var ar = std.heap.ArenaAllocator.init(ca);
    defer ar.deinit();
    const a = ar.allocator();
    const path = try std.fmt.allocPrint(a, "{s}/volcam.html", .{dir});
    const new = if (std.fs.cwd().statFile(path)) |s| @divFloor(std.time.nanoTimestamp() - s.mtime, std.time.ns_per_day) < GEO_DAYS else |_| false;
    var list: []jma.Cam = if (new) try jma.parseCams(a, try std.fs.cwd().readFileAlloc(a, path, 4 << 20)) else &.{};
    if (list.len == 0) {
        const b = try fetch(a, VOLCAM ++ "/volcam/volcam.php", 4 << 20);
        list = try jma.parseCams(a, b);
        if (list.len == 0) return error.BadCams;
        try save(path, b);
    }
    var out = std.ArrayList(jma.Cam).init(a);
    for (list) |c| for (pl.mounts) |m| {
        if ((std.fmt.parseInt(u32, m.code, 10) catch continue) != c.v / 100) continue;
        const w = np.world(m.lat, m.lon);
        try out.append(.{ .v = c.v, .name = c.name, .m = c.m, .x = w[0], .z = w[1] });
        break;
    };
    emit(jma.Cams{ .c = out.items });
}

/// カメラ 1 台の今の画像を、標準出力へ(1 行の JSON と、そのままの RGBA)。どこにも保存しない
fn shot(v: u32) !void {
    const page = try fetch(ca, try std.fmt.allocPrint(ca, VOLCAM ++ "/volcam/volcam.php?VC={d}", .{v}), 1 << 20);
    // 休止中のカメラは「最新１時間の画像はありません」のページになる: 大きさ 0 で知らせる
    const p = jma.newestShot(page) orelse return if (std.mem.indexOf(u8, page, "画像はありません") != null) emit(jma.Shot{ .v = v }) else error.NoPicture;
    const b = try fetch(ca, try std.fmt.allocPrint(ca, VOLCAM ++ "/camera/{s}", .{p}), 4 << 20);
    var w: c_int = 0;
    var h: c_int = 0;
    var n: c_int = 0;
    const px = stbi_load_from_memory(b.ptr, @intCast(b.len), &w, &h, &n, 4) orelse return error.BadPicture;
    if (w > 1920 or h > 1920) return error.BadPicture;
    emit(jma.Shot{ .v = v, .w = @intCast(w), .h = @intCast(h), .t = jma.shotTime(p) });
    try std.io.getStdOut().writeAll(px[0 .. @as(usize, @intCast(w * h)) * 4]);
}

// ---------------------------------------------------------------------------
// 国道の交通量(交通量 API。約 20 分遅れの 5 分間値)
// ---------------------------------------------------------------------------

/// 規約が短時間の大量アクセスを禁じている。2 回で約 320KB なので、10 分ごとに 1 度だけ
const ROAD_EVERY = 600;

fn traffic() void {
    while (true) {
        const ok = if (traffic1()) |_| true else |e| blk: {
            std.log.warn("交通量: {s}", .{@errorName(e)});
            break :blk false;
        };
        wait(if (ok) ROAD_EVERY else 120);
    }
}

fn traffic1() !void {
    var ar = std.heap.ArenaAllocator.init(ca);
    defer ar.deinit();
    const a = ar.allocator();
    const t = @divFloor(std.time.timestamp() - 25 * 60, 300) * 300;
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(t + 9 * 3600) };
    const day = es.getEpochDay().calculateYearDay();
    const md = day.calculateMonthDay();
    const ds = es.getDaySeconds();
    const filter = try std.fmt.allocPrint(a, "道路種別='3' AND 時間コード={d:0>4}{d:0>2}{d:0>2}{d:0>2}{d:0>2} AND BBOX(ジオメトリ,122,20,154,46,'EPSG:4326')", .{ day.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour() });
    var out = std.ArrayList(roads.Point).init(a);
    for ([_][]const u8{ "t_travospublic_measure_5m", "t_travospublic_measure_5m_img" }) |table| {
        const b = if (std.posix.getenv("AME_NIPPON_DIR")) |dir|
            std.fs.cwd().readFileAlloc(a, try std.fmt.allocPrint(a, "{s}/{s}.csv", .{ dir, table }), 8 << 20) catch continue
        else
            try fetch(a, try std.fmt.allocPrint(a, "https://api.jartic-open-traffic.org/geoserver?service=WFS&version=2.0.0&request=GetFeature&typeNames={s}&srsName=EPSG:4326&outputFormat=csv&exceptions=application/json&cql_filter={%}", .{ table, std.Uri.Component{ .raw = filter } }), 8 << 20);
        try roads.parse(b, &out, np.world);
    }
    if (out.items.len == 0) return error.NoTraffic;
    emit(roads.Roads{ .t = t, .p = out.items });
}

// ---------------------------------------------------------------------------
// 火災・事故・事件(Google ニュースの RSS の見出し。種類・市区町村・時刻だけを画面へ送る)
// ---------------------------------------------------------------------------

/// 3 回で約 70KB
const NEWS_EVERY = 900;

fn news(dir: []const u8) void {
    while (true) {
        const ok = if (news1(dir)) |_| true else |e| blk: {
            std.log.warn("火災・事故・事件: {s}", .{@errorName(e)});
            break :blk false;
        };
        wait(if (ok) NEWS_EVERY else 120);
    }
}

fn news1(dir: []const u8) !void {
    var ar = std.heap.ArenaAllocator.init(ca);
    defer ar.deinit();
    const a = ar.allocator();
    var munis = std.ArrayList(incident.Muni).init(a);
    const box = try std.json.parseFromSliceLeaky(std.json.Value, a, try std.fs.cwd().readFileAlloc(a, try std.fmt.allocPrint(a, "{s}/city.json", .{dir}), 4 << 20), .{});
    if (box != .object) return error.BadList;
    var it = box.object.iterator();
    while (it.next()) |e| {
        const code = std.fmt.parseInt(u32, e.key_ptr.*, 10) catch continue;
        const p = middle(e.value_ptr.*) orelse continue;
        const name = incident.trimName(np.text(np.get(e.value_ptr.*, "name")));
        // 分かれている市は、最初の区分(たいてい市街のある側)を市の位置に
        if (munis.items.len > 0) {
            const last = munis.items[munis.items.len - 1];
            if (last.code / 100000 == code / 100000 and std.mem.eql(u8, last.name, name)) continue;
        }
        try munis.append(.{ .code = code, .name = name, .x = p[0], .z = p[1] });
    }
    var all = std.ArrayList(citydata.News).init(a);
    for ([_][2][]const u8{
        .{ "fire", "(火事 OR 火災 OR 全焼) when:2d" },
        .{ "accident", "(衝突 OR 交通事故 OR はねられ OR 横転) when:2d" },
        .{ "crime", "(逮捕 OR 強盗 OR 刺され OR 窃盗) when:2d" },
    }) |q| {
        const xml = if (std.posix.getenv("AME_NIPPON_DIR")) |x|
            std.fs.cwd().readFileAlloc(a, try std.fmt.allocPrint(a, "{s}/{s}.xml", .{ x, q[0] }), 4 << 20) catch continue
        else
            try fetch(a, try std.fmt.allocPrint(a, "https://news.google.com/rss/search?q={%}&hl=ja&gl=JP&ceid=JP:ja", .{std.Uri.Component{ .raw = q[1] }}), 4 << 20);
        try all.appendSlice(try citydata.parseRss(a, xml));
    }
    if (all.items.len == 0) return error.NoNews;
    const now = std.time.timestamp();
    emit(incident.Incidents{ .t = now, .c = try incident.collect(a, all.items, munis.items, now - 2 * 86400, 80) });
}
