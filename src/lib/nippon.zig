// 日本列島の 3D 地図(desktop/opsjapan.zig と ame-nippon が使う)の、画面にも OS にも依存しない計算。
//   * 座標: 緯度・経度 ⇔ 地図の km(x = 東、z = 南。メルカトルを北緯 36.5 度で 1km = 1 に合わせる)
//   * 標高: 国土地理院の標高タイル(dem_png)の色 → m
//   * 境界: 気象庁の一次細分区域の多角形から、隣り合う地域の境の線だけを取り出す
//   * カメラ: 2 つの眺めの間を、離れているほど高く上がって飛ぶ
const std = @import("std");

/// 標高タイルの細かさ(1 画素が約 1km)と、日本の入る範囲
pub const Z = 7;
pub const TILE = 256;
pub const X0 = 107;
pub const Y0 = 44;
pub const NX = 10;
pub const NY = 12;
/// 1 枚を 257 × 257 で持つ(右と下の端は隣の最初の列・行。つなぎ目に隙間ができない)
pub const RES = TILE + 1;
/// 海の印(m)。陸は 1m 以上にそろえるので、0 の等高線が海岸線になる
pub const SEA: f16 = -20;

const LAT0 = 36.5;
const LON0 = 137.0;
/// タイル 1 枚の幅(km)
pub const SPAN: f64 = 40075.017 / @as(f64, 1 << Z) * @cos(LAT0 * std.math.pi / 180.0);

fn tileY(lat: f64) f64 {
    const r = lat * std.math.pi / 180.0;
    return (1 - @log(@tan(r) + 1 / @cos(r)) / std.math.pi) / 2 * (1 << Z);
}
fn tileX(lon: f64) f64 {
    return (lon + 180) / 360 * (1 << Z);
}

pub fn world(lat: f64, lon: f64) [2]f32 {
    return .{ @floatCast((tileX(lon) - tileX(LON0)) * SPAN), @floatCast((tileY(lat) - tileY(LAT0)) * SPAN) };
}
/// 地図の km → 緯度・経度
pub fn geo(p: [2]f32) [2]f64 {
    const ty = tileY(LAT0) + @as(f64, p[1]) / SPAN;
    const n = std.math.pi * (1 - 2 * ty / (1 << Z));
    return .{ std.math.atan(std.math.sinh(n)) * 180 / std.math.pi, (tileX(LON0) + @as(f64, p[0]) / SPAN) / (1 << Z) * 360 - 180 };
}
/// タイルの左上の角(km)
pub fn corner(tx: u16, ty: u16) [2]f32 {
    return .{ @floatCast((@as(f64, @floatFromInt(tx)) - tileX(LON0)) * SPAN), @floatCast((@as(f64, @floatFromInt(ty)) - tileY(LAT0)) * SPAN) };
}

/// 標高タイルの色 → m。海・データの無い所は SEA
pub fn height(r: u8, g: u8, b: u8) f16 {
    const x = @as(i32, r) << 16 | @as(i32, g) << 8 | b;
    if (x == 1 << 23) return SEA;
    const cm = if (x > 1 << 23) x - (1 << 24) else x;
    return @floatCast(@max(@as(f32, @floatFromInt(cm)) / 100, 1));
}

// ---------------------------------------------------------------------------
// ファイルの形(ame-nippon が書き、ame-shell が読む。どちらも同じ機械なので、数はそのままの並び)
// ---------------------------------------------------------------------------

/// 標高: Head、続けて n 個の [2]u16(タイルの番号)、n 枚の RES × RES の f16
pub const DemHead = extern struct { magic: [8]u8 = "NIPDEM1\n".*, n: u32, res: u32 = RES };
/// 境界と地名: Head、続けて n_vert 個の Vert(2 つで 1 本の線)、n_name 個の Name
pub const GeoHead = extern struct { magic: [8]u8 = "NIPGEO2\n".*, n_vert: u32, n_name: u32 };
/// 位置(km)と標高(m)。pref = 1 なら都道府県(予報区)の境
pub const Vert = extern struct { x: f32, z: f32, h: f32, pref: f32 };
/// 地名。big = 1 なら都道府県(予報区)の名前。code は気象庁の地域の番号、up はその上の予報区の番号。
/// 地域(big = 0)が先に並び、その順番 + 1 が Regions の格子の値
pub const Name = extern struct { x: f32, z: f32, h: f32, code: u32, up: u32, big: u32, n: u32, s: [64]u8 };

/// 地域の格子: Head、続けて標高のタイルと同じ順に n 枚の TILE × TILE の u8(0 = 地域の外)
pub const RegHead = extern struct { magic: [8]u8 = "NIPREG1\n".*, n: u32, pad: u32 = 0 };
/// 津波予報区の海岸線 1 本(両端の km)
pub const Coast = extern struct { code: u32, a: [2]f32, b: [2]f32 };
pub fn regBytes(n: usize) usize {
    return @sizeOf(RegHead) + n * TILE * TILE;
}
pub fn readRegions(b: []const u8, n: usize) ?[]const u8 {
    if (b.len != regBytes(n) or !std.mem.eql(u8, b[0..8], "NIPREG1\n")) return null;
    return b[@sizeOf(RegHead)..];
}
pub fn demBytes(n: usize) usize {
    return @sizeOf(DemHead) + n * 4 + n * RES * RES * 2;
}

pub const Dem = struct { tiles: []align(1) const [2]u16, data: []align(1) const f16 };
/// 標高のファイルを読む。大きさや番号のおかしいものは null
pub fn readDem(b: []const u8) ?Dem {
    if (b.len < @sizeOf(DemHead)) return null;
    const hd = std.mem.bytesToValue(DemHead, b[0..@sizeOf(DemHead)]);
    if (!std.mem.eql(u8, &hd.magic, "NIPDEM1\n") or hd.res != RES or hd.n == 0 or hd.n > NX * NY or b.len != demBytes(hd.n)) return null;
    const at = @sizeOf(DemHead) + hd.n * 4;
    const tiles = std.mem.bytesAsSlice([2]u16, b[@sizeOf(DemHead)..at]);
    for (tiles) |t| if (t[0] < X0 or t[0] >= X0 + NX or t[1] < Y0 or t[1] >= Y0 + NY) return null;
    return .{ .tiles = tiles, .data = std.mem.bytesAsSlice(f16, b[at..]) };
}

pub const Geo = struct { verts: []align(1) const Vert, names: []align(1) const Name };
pub fn readGeo(b: []const u8) ?Geo {
    if (b.len < @sizeOf(GeoHead)) return null;
    const hd = std.mem.bytesToValue(GeoHead, b[0..@sizeOf(GeoHead)]);
    if (!std.mem.eql(u8, &hd.magic, "NIPGEO2\n") or hd.n_vert > 1 << 20 or hd.n_name > 4096) return null;
    const at = @sizeOf(GeoHead) + @as(usize, hd.n_vert) * @sizeOf(Vert);
    if (b.len != at + @as(usize, hd.n_name) * @sizeOf(Name)) return null;
    const names = std.mem.bytesAsSlice(Name, b[at..]);
    for (names) |n| if (n.n > n.s.len) return null;
    return .{ .verts = std.mem.bytesAsSlice(Vert, b[@sizeOf(GeoHead)..at]), .names = names };
}

// ---------------------------------------------------------------------------
// 境界
// ---------------------------------------------------------------------------

/// 地域 1 つ。office = 上の予報区(都道府県)の番号
pub const Region = struct { code: u32, office: u32, name: []const u8, rings: []const []const [2]f64 };
/// 境の線 1 本(緯度・経度)
pub const Edge = struct { a: [2]f64, b: [2]f64, pref: bool };

/// 気象庁の class10s.json(多角形)と area.json(上下の関係)を読む
pub fn parseRegions(a: std.mem.Allocator, geojson: []const u8, area: []const u8) ![]Region {
    const V = std.json.Value;
    const g = try std.json.parseFromSliceLeaky(V, a, geojson, .{});
    const ar = try std.json.parseFromSliceLeaky(V, a, area, .{});
    const cls = get(ar, "class10s") orelse return error.BadArea;
    var out = std.ArrayList(Region).init(a);
    const fs = get(g, "features") orelse return error.BadGeo;
    if (fs != .array) return error.BadGeo;
    for (fs.array.items) |f| {
        const p = get(f, "properties") orelse continue;
        const code = text(get(p, "code"));
        const geom = get(f, "geometry") orelse continue;
        const co = get(geom, "coordinates") orelse continue;
        if (co != .array) continue;
        var rings = std.ArrayList([]const [2]f64).init(a);
        const multi = std.mem.eql(u8, text(get(geom, "type")), "MultiPolygon");
        if (multi) {
            for (co.array.items) |poly| if (poly == .array) for (poly.array.items) |r| try ring(a, r, &rings);
        } else for (co.array.items) |r| try ring(a, r, &rings);
        const up = if (get(cls, code)) |x| text(get(x, "parent")) else "";
        // 境界の名前は「静岡県」、上下の関係の名前は「東部」。つないで「静岡県 東部」に(北海道などは同じ名前)
        const whole = text(get(p, "name"));
        const pref = whole[0 .. std.mem.indexOf(u8, whole, "（") orelse whole.len];
        const part = if (get(cls, code)) |x| text(get(x, "name")) else "";
        const name = if (part.len == 0 or std.mem.eql(u8, part, pref)) pref else if (std.mem.endsWith(u8, pref, "地方")) part else try std.fmt.allocPrint(a, "{s} {s}", .{ pref, part });
        const id = std.fmt.parseInt(u32, code, 10) catch continue;
        // 島などが別の図形に分かれている地域は 1 つにまとめる
        for (out.items) |*o| {
            if (o.code == id) {
                o.rings = try std.mem.concat(a, []const [2]f64, &.{ o.rings, rings.items });
                break;
            }
        } else try out.append(.{
            .code = id,
            .office = std.fmt.parseInt(u32, up, 10) catch 0,
            .name = name,
            .rings = rings.items,
        });
    }
    return out.items;
}

fn ring(a: std.mem.Allocator, v: std.json.Value, out: *std.ArrayList([]const [2]f64)) !void {
    if (v != .array) return;
    var pts = std.ArrayList([2]f64).init(a);
    for (v.array.items) |q| {
        if (q != .array or q.array.items.len < 2) continue;
        try pts.append(.{ num(q.array.items[1]), num(q.array.items[0]) });
    }
    if (pts.items.len >= 4) try out.append(pts.items);
}
pub fn get(v: std.json.Value, k: []const u8) ?std.json.Value {
    return if (v == .object) v.object.get(k) else null;
}
pub fn text(v: ?std.json.Value) []const u8 {
    return if (v) |x| (if (x == .string) x.string else "") else "";
}
fn num(v: std.json.Value) f64 {
    return switch (v) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => 0,
    };
}

/// 2 つの地域が分け合う辺だけを返す(1 つしか持たない辺は海岸。海岸線は標高から描く)
pub fn borders(a: std.mem.Allocator, regions: []const Region) ![]Edge {
    const Half = struct { office: u32, code: u32 };
    var seen = std.AutoHashMap([4]i32, Half).init(a);
    defer seen.deinit();
    var out = std.ArrayList(Edge).init(a);
    for (regions) |r| for (r.rings) |rg| for (rg[0 .. rg.len - 1], rg[1..]) |p, q| {
        const x = [2]i32{ grid(p[0]), grid(p[1]) };
        const y = [2]i32{ grid(q[0]), grid(q[1]) };
        if (x[0] == y[0] and x[1] == y[1]) continue;
        const key: [4]i32 = if (x[0] < y[0] or (x[0] == y[0] and x[1] < y[1])) .{ x[0], x[1], y[0], y[1] } else .{ y[0], y[1], x[0], x[1] };
        const e = try seen.getOrPut(key);
        if (!e.found_existing) {
            e.value_ptr.* = .{ .office = r.office, .code = r.code };
        } else if (e.value_ptr.code != r.code) try out.append(.{ .a = p, .b = q, .pref = e.value_ptr.office != r.office });
    };
    return out.items;
}
fn grid(x: f64) i32 {
    return @intFromFloat(@round(x * 1e4));
}

/// 名前を置く所: いちばん大きな輪の重心(緯度・経度)と、その広さ
pub fn center(r: Region) struct { p: [2]f64, area: f64 } {
    var best: f64 = 0;
    var at = [2]f64{ 0, 0 };
    for (r.rings) |rg| {
        // 引き算の桁落ちを避けて、最初の点からの差で足す
        var s: f64 = 0;
        var c = [2]f64{ 0, 0 };
        for (rg[0 .. rg.len - 1], rg[1..]) |p, q| {
            const u = [2]f64{ p[0] - rg[0][0], p[1] - rg[0][1] };
            const v = [2]f64{ q[0] - rg[0][0], q[1] - rg[0][1] };
            const k = u[0] * v[1] - u[1] * v[0];
            s += k;
            c[0] += (u[0] + v[0]) * k;
            c[1] += (u[1] + v[1]) * k;
        }
        if (@abs(s) > best) {
            best = @abs(s);
            at = .{ rg[0][0] + c[0] / (3 * s), rg[0][1] + c[1] / (3 * s) };
        }
    }
    return .{ .p = at, .area = best / 2 };
}

/// 多角形をタイル 1 枚の格子に塗る(偶奇の決まり。画素の真ん中で調べる)。値は regions の順番 + 1
pub fn paint(a: std.mem.Allocator, regions: []const Region, t: [2]u16, out: *[TILE * TILE]u8) !void {
    @memset(out, 0);
    const o = corner(t[0], t[1]);
    const k = @as(f32, TILE) / @as(f32, @floatCast(SPAN));
    var xs = std.ArrayList(f32).init(a);
    defer xs.deinit();
    for (regions, 1..) |r, id| {
        // かからない地域は飛ばす
        var lo = [2]f32{ 1e9, 1e9 };
        var hi = [2]f32{ -1e9, -1e9 };
        for (r.rings) |rg| for (rg) |p| {
            const w = world(p[0], p[1]);
            for (0..2) |i| {
                const v = (w[i] - o[i]) * k;
                lo[i] = @min(lo[i], v);
                hi[i] = @max(hi[i], v);
            }
        };
        if (hi[0] < 0 or hi[1] < 0 or lo[0] > TILE or lo[1] > TILE) continue;
        for (0..TILE) |y| {
            const cy = @as(f32, @floatFromInt(y)) + 0.5;
            if (cy < lo[1] or cy > hi[1]) continue;
            xs.clearRetainingCapacity();
            for (r.rings) |rg| for (rg[0 .. rg.len - 1], rg[1..]) |p, q| {
                const w = world(p[0], p[1]);
                const v = world(q[0], q[1]);
                const y0 = (w[1] - o[1]) * k;
                const y1 = (v[1] - o[1]) * k;
                if ((y0 <= cy) == (y1 <= cy)) continue;
                try xs.append((w[0] - o[0]) * k + (v[0] - w[0]) * k * (cy - y0) / (y1 - y0));
            };
            std.mem.sort(f32, xs.items, {}, std.sort.asc(f32));
            var i: usize = 0;
            while (i + 1 < xs.items.len) : (i += 2) {
                const s: usize = @intFromFloat(std.math.clamp(@ceil(xs.items[i] - 0.5), 0, TILE));
                const e: usize = @intFromFloat(std.math.clamp(@ceil(xs.items[i + 1] - 0.5), 0, TILE));
                @memset(out[y * TILE + s .. y * TILE + @max(s, e)], @intCast(id));
            }
        }
    }
}

// ---------------------------------------------------------------------------
// カメラ
// ---------------------------------------------------------------------------

/// 眺め: 見ている所(km)・そこまでの距離(km)・向き・見下ろす角度(ラジアン)
pub const View = struct { p: [2]f32, dist: f32, yaw: f32, pitch: f32 };

pub fn smooth(x: f32) f32 {
    const k = std.math.clamp(x, 0, 1);
    return k * k * k * (k * (k * 6 - 15) + 10);
}

/// a から b へ k(0 … 1)だけ飛んだ所。離れているほど高く上がり、上がっている間に横へ動く
pub fn flight(a: View, b: View, k0: f32) View {
    const k = std.math.clamp(k0, 0, 1);
    const far = std.math.hypot(b.p[0] - a.p[0], b.p[1] - a.p[1]);
    const e = smooth(k);
    const hop = @sin(k * std.math.pi);
    // 横の動きは真ん中に寄せる(低い所を横切らない)
    const m = smooth((k - 0.12) / 0.76);
    var turn = @mod(b.yaw - a.yaw + std.math.pi, std.math.tau) - std.math.pi;
    if (turn < -std.math.pi) turn += std.math.tau;
    return .{
        .p = .{ a.p[0] + (b.p[0] - a.p[0]) * m, a.p[1] + (b.p[1] - a.p[1]) * m },
        .dist = @exp(@log(a.dist) + (@log(b.dist) - @log(a.dist)) * e) + hop * hop * far * 0.45,
        .yaw = a.yaw + turn * e,
        .pitch = a.pitch + (b.pitch - a.pitch) * e + hop * hop * @min(far / 1500, 1) * 0.25,
    };
}

/// 飛ぶ秒
pub fn flightTime(a: View, b: View) f32 {
    const far = std.math.hypot(b.p[0] - a.p[0], b.p[1] - a.p[1]);
    return std.math.clamp(4.5 + far / 220 + @abs(@log(b.dist / a.dist)) * 0.8, 5, 9);
}

// ---------------------------------------------------------------------------
// 試験
// ---------------------------------------------------------------------------

const T = std.testing;

test "座標: 行って戻ると同じ。北緯 36.5 度の近くで 1 が 1km" {
    for ([_][2]f64{ .{ 45.52, 141.94 }, .{ 24.3, 123.0 }, .{ 35.36, 138.73 } }) |p| {
        const q = geo(world(p[0], p[1]));
        try T.expectApproxEqAbs(p[0], q[0], 1e-3);
        try T.expectApproxEqAbs(p[1], q[1], 1e-3);
    }
    const a = world(36.45, 137);
    const b = world(36.55, 137);
    try T.expectApproxEqAbs(@as(f32, 11.1), a[1] - b[1], 0.1);
    // 東が +x、北が -z。日本の端はタイルの範囲に入る
    try T.expect(world(36.5, 140)[0] > 0 and world(43, 137)[1] < 0);
    for ([_][2]f64{ .{ 45.6, 148.9 }, .{ 24.0, 122.9 } }) |p| {
        try T.expect(tileX(p[1]) >= X0 and tileX(p[1]) < X0 + NX);
        try T.expect(tileY(p[0]) >= Y0 and tileY(p[0]) < Y0 + NY);
    }
}

test "標高タイルの色: 陸・海・海より低い陸" {
    try T.expectApproxEqAbs(@as(f16, 3776), height(0x05, 0xc3, 0x00), 2);
    try T.expectEqual(SEA, height(0x80, 0, 0));
    try T.expectEqual(@as(f16, 1), height(0xff, 0xff, 0x00));
}

test "境界: 分け合う辺だけ。予報区の境と、その中の境を分ける" {
    var ar = std.heap.ArenaAllocator.init(T.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const gj =
        \\{"features":[
        \\{"geometry":{"type":"Polygon","coordinates":[[[0,0],[1,0],[1,1],[0,1],[0,0]]]},"properties":{"code":"130010","name":"甲"}},
        \\{"geometry":{"type":"MultiPolygon","coordinates":[[[[1,0],[2,0],[2,1],[1,1],[1,0]]]]},"properties":{"code":"130020","name":"乙"}},
        \\{"geometry":{"type":"Polygon","coordinates":[[[2,0],[4,0],[4,1],[2,1],[2,0]]]},"properties":{"code":"140010","name":"丙"}},
        \\{"geometry":{"type":"Polygon","coordinates":[[[9,9],[10,9],[10,10],[9,9]]]},"properties":{"code":"140010","name":"丙"}}]}
    ;
    const aj =
        \\{"class10s":{"130010":{"parent":"130000","name":"東部"},"130020":{"parent":"130000"},"140010":{"parent":"140000"}}}
    ;
    const rs = try parseRegions(a, gj, aj);
    try T.expectEqual(@as(usize, 3), rs.len);
    try T.expectEqual(@as(usize, 2), rs[2].rings.len); // 離れた島は同じ地域にまとまる
    try T.expectEqualStrings("甲 東部", rs[0].name);
    try T.expectEqualStrings("乙", rs[1].name);
    const es = try borders(a, rs);
    try T.expectEqual(@as(usize, 2), es.len);
    try T.expect(!es[0].pref and es[1].pref);
    const ce = center(rs[2]);
    try T.expectApproxEqAbs(@as(f64, 0.5), ce.p[0], 1e-9);
    try T.expectApproxEqAbs(@as(f64, 3), ce.p[1], 1e-9);
}

test "地域の格子: 中は番号、穴と外は 0。隣り合う地域に隙間も重なりも無い" {
    var ar = std.heap.ArenaAllocator.init(T.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const sq = struct {
        fn f(al: std.mem.Allocator, la0: f64, lo0: f64, la1: f64, lo1: f64) ![]const [2]f64 {
            return al.dupe([2]f64, &.{ .{ la0, lo0 }, .{ la0, lo1 }, .{ la1, lo1 }, .{ la1, lo0 }, .{ la0, lo0 } });
        }
    }.f;
    const rs = [_]Region{
        .{ .code = 1, .office = 1, .name = "", .rings = &.{ try sq(a, 35, 138.5, 36, 139), try sq(a, 35.4, 138.7, 35.6, 138.8) } },
        .{ .code = 2, .office = 1, .name = "", .rings = &.{try sq(a, 35, 139, 36, 139.5)} },
    };
    // 北緯 35.5・東経 139 のタイル
    const t = [2]u16{ 113, 50 };
    var g: [TILE * TILE]u8 = undefined;
    try paint(a, &rs, t, &g);
    const at = struct {
        fn f(b: *const [TILE * TILE]u8, tt: [2]u16, la: f64, lo: f64) u8 {
            const w = world(la, lo);
            const o = corner(tt[0], tt[1]);
            const s: f32 = @floatCast(SPAN / TILE);
            return b[@as(usize, @intFromFloat((w[1] - o[1]) / s)) * TILE + @as(usize, @intFromFloat((w[0] - o[0]) / s))];
        }
    }.f;
    try T.expectEqual(@as(u8, 1), at(&g, t, 35.2, 138.9));
    try T.expectEqual(@as(u8, 2), at(&g, t, 35.2, 139.1));
    try T.expectEqual(@as(u8, 0), at(&g, t, 35.5, 138.75)); // 穴
    try T.expectEqual(@as(u8, 0), at(&g, t, 36.1, 139.1));
    for (0..TILE) |y| {
        const row = g[y * TILE ..][0..TILE];
        const i = std.mem.indexOfScalar(u8, row, 2) orelse continue;
        if (i > 0) try T.expectEqual(@as(u8, 1), row[i - 1]);
    }
}

test "飛び方: 端は元の眺めのまま、途中は高く、回るのは近い方へ" {
    const a = View{ .p = .{ 0, 0 }, .dist = 100, .yaw = 3, .pitch = 0.6 };
    const b = View{ .p = .{ 800, 0 }, .dist = 150, .yaw = -3, .pitch = 0.6 };
    try T.expectApproxEqAbs(a.dist, flight(a, b, 0).dist, 1e-2);
    const z = flight(a, b, 1);
    try T.expectApproxEqAbs(b.dist, z.dist, 1e-1);
    try T.expectApproxEqAbs(b.p[0], z.p[0], 1e-2);
    try T.expectApproxEqAbs(@as(f32, std.math.tau - 3), z.yaw, 1e-3);
    try T.expect(flight(a, b, 0.5).dist > 400);
}

test "ファイル: 大きさや番号の合わないものは読まない" {
    try T.expect(readDem("NIPDEM1\n") == null);
    const b = try T.allocator.alloc(u8, demBytes(1));
    defer T.allocator.free(b);
    @memset(b, 0);
    @memcpy(b[0..@sizeOf(DemHead)], std.mem.asBytes(&DemHead{ .n = 1 }));
    try T.expect(readDem(b) == null); // タイルの番号が範囲の外
    std.mem.writeInt(u16, b[@sizeOf(DemHead)..][0..2], X0, .little);
    std.mem.writeInt(u16, b[@sizeOf(DemHead)..][2..4], Y0, .little);
    try T.expectEqual(@as(usize, RES * RES), readDem(b).?.data.len);
    try T.expect(readDem(b[0 .. b.len - 2]) == null);
    try T.expect(readGeo("NIPGEO2\n\x01\x00\x00\x00\x00\x00\x00\x00") == null);
}
