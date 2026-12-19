// PLATEAU(国土交通省の 3D 都市モデル)の建物を、オペレーションスペースの「都市」の 3D 地図のために読む。
// 配信の 3D Tiles は Draco 圧縮(公式の復号は C++ だけ)なので、元の CityGML(地域メッシュ 1km ごとの .gml)から
// 建物の足元(lod0RoofEdge / lod0FootPrint の外周)と高さ(measuredHeight)だけを流し読みし、小さな形にして手元に置く。
const std = @import("std");

// ---------------------------------------------------------------------------
// 地域メッシュ(3 次 = 約 1km 四方。8 桁)
// ---------------------------------------------------------------------------

pub fn meshOf(lat: f64, lon: f64) u32 {
    const p: u32 = @intFromFloat(@floor(lat * 1.5));
    const q: u32 = @intFromFloat(@floor(lon - 100));
    const r: u32 = @intFromFloat(@floor((lat * 1.5 - @as(f64, @floatFromInt(p))) * 8));
    const s: u32 = @intFromFloat(@floor((lon - 100 - @as(f64, @floatFromInt(q))) * 8));
    const t: u32 = @intFromFloat(@floor(((lat * 1.5 - @as(f64, @floatFromInt(p))) * 8 - @as(f64, @floatFromInt(r))) * 10));
    const u: u32 = @intFromFloat(@floor(((lon - 100 - @as(f64, @floatFromInt(q))) * 8 - @as(f64, @floatFromInt(s))) * 10));
    return p * 1000000 + q * 10000 + r * 1000 + s * 100 + t * 10 + u;
}

/// 南西の角(緯度、経度)。1 マスは緯度 30 秒 × 経度 45 秒
pub fn meshSW(m: u32) [2]f64 {
    const p: f64 = @floatFromInt(m / 1000000);
    const q: f64 = @floatFromInt(m / 10000 % 100);
    const r: f64 = @floatFromInt(m / 1000 % 10);
    const s: f64 = @floatFromInt(m / 100 % 10);
    const t: f64 = @floatFromInt(m / 10 % 10);
    const u: f64 = @floatFromInt(m % 10);
    return .{ p / 1.5 + r / 12.0 + t / 120.0, q + 100 + s / 8.0 + u / 80.0 };
}
pub const MESH_DLAT: f64 = 30.0 / 3600.0;
pub const MESH_DLON: f64 = 45.0 / 3600.0;

// ---------------------------------------------------------------------------
// 建物(足元の外周と高さ)
// ---------------------------------------------------------------------------

pub const Building = struct {
    /// 高さ(m)
    h: f32,
    /// 外周(緯度、経度)。最後の点は最初と同じでない
    pts: [][2]f64,
};

/// CityGML を行ごとに読む(1 行に 1 つの要素の書き方。posList は 1 行に収まる)。
/// 高さは建物の中の measuredHeight、無ければ地上階 × 3.2m、それも無ければ 8m
pub const GmlReader = struct {
    a: std.mem.Allocator,
    carry: std.ArrayList(u8),
    out: std.ArrayList(Building),
    h: f32 = -1,
    storeys: f32 = 0,
    want_ring: bool = false,

    pub fn init(a: std.mem.Allocator) GmlReader {
        return .{ .a = a, .carry = std.ArrayList(u8).init(a), .out = std.ArrayList(Building).init(a) };
    }

    pub fn feed(self: *GmlReader, chunk: []const u8) !void {
        var rest = chunk;
        while (std.mem.indexOfScalar(u8, rest, '\n')) |e| {
            if (self.carry.items.len > 0) {
                try self.carry.appendSlice(rest[0..e]);
                try self.line(self.carry.items);
                self.carry.clearRetainingCapacity();
            } else try self.line(rest[0..e]);
            rest = rest[e + 1 ..];
        }
        try self.carry.appendSlice(rest);
    }

    pub fn finish(self: *GmlReader) ![]Building {
        if (self.carry.items.len > 0) try self.line(self.carry.items);
        return self.out.items;
    }

    fn between(l: []const u8, open: []const u8) ?[]const u8 {
        const b = std.mem.indexOf(u8, l, open) orelse return null;
        const s = (std.mem.indexOfScalarPos(u8, l, b, '>') orelse return null) + 1;
        const e = std.mem.indexOfScalarPos(u8, l, s, '<') orelse l.len;
        return l[s..e];
    }

    fn line(self: *GmlReader, l: []const u8) !void {
        if (std.mem.indexOf(u8, l, "<bldg:Building ") != null or std.mem.indexOf(u8, l, "<bldg:Building>") != null) {
            self.h = -1;
            self.storeys = 0;
            return;
        }
        if (between(l, "<bldg:measuredHeight")) |v| {
            const x = std.fmt.parseFloat(f32, std.mem.trim(u8, v, " ")) catch -1;
            // 不明は -9999 などの印で入っている
            if (x > 0 and x < 1000) self.h = x;
            return;
        }
        if (between(l, "<bldg:storeysAboveGround")) |v| {
            const x = std.fmt.parseFloat(f32, std.mem.trim(u8, v, " ")) catch 0;
            // 不明は 9999
            self.storeys = if (x > 0 and x < 200) x else 0;
            return;
        }
        if (std.mem.indexOf(u8, l, "<bldg:lod0RoofEdge>") != null or std.mem.indexOf(u8, l, "<bldg:lod0FootPrint>") != null) {
            self.want_ring = true;
            return;
        }
        if (!self.want_ring) return;
        const pl = between(l, "<gml:posList") orelse return;
        self.want_ring = false;
        // 緯度 経度 高さ の 3 つ組
        var pts = std.ArrayList([2]f64).init(self.a);
        var it = std.mem.tokenizeAny(u8, pl, " \t\r");
        while (true) {
            const la = it.next() orelse break;
            const lo = it.next() orelse break;
            _ = it.next();
            try pts.append(.{ std.fmt.parseFloat(f64, la) catch continue, std.fmt.parseFloat(f64, lo) catch continue });
        }
        if (pts.items.len >= 2 and std.meta.eql(pts.items[0], pts.items[pts.items.len - 1])) _ = pts.pop();
        if (pts.items.len < 3) return;
        const h = if (self.h > 0) self.h else if (self.storeys > 0) self.storeys * 3.2 else 8;
        try self.out.append(.{ .h = h, .pts = pts.items });
    }
};

// ---------------------------------------------------------------------------
// 手元に置く形(.pbl): "PBL1" 南西の緯度・経度(f64 2 つ)、建物の数(u32)、
// 建物ごとに 高さ(u16、0.1m)・点の数(u16)・点(南西からの東・北の距離、i16 の 0.1m)
// ---------------------------------------------------------------------------

pub const M_PER_DEG_LAT: f64 = 110_950;
pub fn mPerDegLon(lat: f64) f64 {
    return 111_320 * @cos(lat * std.math.pi / 180);
}

pub fn encode(a: std.mem.Allocator, mesh: u32, bs: []const Building) ![]u8 {
    const sw = meshSW(mesh);
    const kx = mPerDegLon(sw[0]);
    var out = std.ArrayList(u8).init(a);
    const w = out.writer();
    try w.writeAll("PBL1");
    try w.writeAll(std.mem.asBytes(&sw[0]));
    try w.writeAll(std.mem.asBytes(&sw[1]));
    var n: u32 = 0;
    for (bs) |b| n += @intFromBool(b.pts.len <= 4000);
    try w.writeInt(u32, n, .little);
    for (bs) |b| {
        if (b.pts.len > 4000) continue;
        try w.writeInt(u16, @intFromFloat(std.math.clamp(b.h * 10, 0, 65535)), .little);
        try w.writeInt(u16, @intCast(b.pts.len), .little);
        for (b.pts) |p| {
            // メッシュの外へ少しはみ出す建物もあるので、i16 の範囲(±3.2km)に収める
            const x = std.math.clamp((p[1] - sw[1]) * kx * 10, -32767, 32767);
            const y = std.math.clamp((p[0] - sw[0]) * M_PER_DEG_LAT * 10, -32767, 32767);
            try w.writeInt(i16, @intFromFloat(@round(x)), .little);
            try w.writeInt(i16, @intFromFloat(@round(y)), .little);
        }
    }
    return out.items;
}

/// 読んだ建物を、cb(高さ m、点 = 南西からの東・北 m)で 1 つずつ渡す。南西の緯度・経度を返す
pub fn decode(data: []const u8, ctx: anytype, cb: fn (@TypeOf(ctx), f32, []const [2]f32) void) ![2]f64 {
    if (data.len < 24 or !std.mem.eql(u8, data[0..4], "PBL1")) return error.Bad;
    const lat = std.mem.bytesToValue(f64, data[4..12]);
    const lon = std.mem.bytesToValue(f64, data[12..20]);
    const n = std.mem.readInt(u32, data[20..24], .little);
    var p: usize = 24;
    var buf: [4000][2]f32 = undefined;
    for (0..n) |_| {
        if (p + 4 > data.len) return error.Bad;
        const h: f32 = @as(f32, @floatFromInt(std.mem.readInt(u16, data[p..][0..2], .little))) / 10;
        const k = std.mem.readInt(u16, data[p + 2 ..][0..2], .little);
        p += 4;
        if (k > buf.len or p + @as(usize, k) * 4 > data.len) return error.Bad;
        for (0..k) |i| {
            buf[i] = .{
                @as(f32, @floatFromInt(std.mem.readInt(i16, data[p..][0..2], .little))) / 10,
                @as(f32, @floatFromInt(std.mem.readInt(i16, data[p + 2 ..][0..2], .little))) / 10,
            };
            p += 4;
        }
        cb(ctx, h, buf[0..k]);
    }
    return .{ lat, lon };
}

// ---------------------------------------------------------------------------
// 多角形の三角形分割(耳の切り取り。屋根に使う。向きはどちらでもよい)
// ---------------------------------------------------------------------------

/// pts の添字の三角形を out に足す。分けられない(自己交差など)ときは扇形で埋める
pub fn triangulate(pts: []const [2]f32, out: *std.ArrayList(u32), base: u32) !void {
    const n = pts.len;
    if (n < 3) return;
    var idx_buf: [4000]u32 = undefined;
    if (n > idx_buf.len) return;
    var idx = idx_buf[0..n];
    for (idx, 0..) |*v, i| v.* = @intCast(i);
    var area: f32 = 0;
    for (0..n) |i| {
        const a = pts[i];
        const b = pts[(i + 1) % n];
        area += a[0] * b[1] - b[0] * a[1];
    }
    const ccw = area > 0;
    var m = n;
    var guard: usize = 0;
    var i: usize = 0;
    while (m > 3 and guard < n * n) : (guard += 1) {
        i %= m;
        const ia = idx[(i + m - 1) % m];
        const ib = idx[i];
        const ic = idx[(i + 1) % m];
        const a = pts[ia];
        const b = pts[ib];
        const c = pts[ic];
        const cr = (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0]);
        var ear = (cr > 0) == ccw and cr != 0;
        if (ear) for (0..m) |j| {
            const v = idx[j];
            if (v == ia or v == ib or v == ic) continue;
            if (inTri(pts[v], a, b, c)) {
                ear = false;
                break;
            }
        };
        if (ear) {
            try out.appendSlice(&.{ base + ia, base + ib, base + ic });
            std.mem.copyForwards(u32, idx[i .. m - 1], idx[i + 1 .. m]);
            m -= 1;
            // 切った頂点の 1 つ前が新しく耳になったかもしれないので、そこから
            i = (i + m - 1) % m;
        } else i = (i + 1) % m;
    }
    if (m > 3) {
        for (1..m - 1) |j| try out.appendSlice(&.{ base + idx[0], base + idx[j], base + idx[j + 1] });
    } else if (m == 3) try out.appendSlice(&.{ base + idx[0], base + idx[1], base + idx[2] });
}

fn inTri(p: [2]f32, a: [2]f32, b: [2]f32, c: [2]f32) bool {
    const d1 = (p[0] - b[0]) * (a[1] - b[1]) - (a[0] - b[0]) * (p[1] - b[1]);
    const d2 = (p[0] - c[0]) * (b[1] - c[1]) - (b[0] - c[0]) * (p[1] - c[1]);
    const d3 = (p[0] - a[0]) * (c[1] - a[1]) - (c[0] - a[0]) * (p[1] - a[1]);
    const neg = d1 < 0 or d2 < 0 or d3 < 0;
    const pos = d1 > 0 or d2 > 0 or d3 > 0;
    return !(neg and pos);
}

test "mesh code" {
    // 東京駅の辺り(千代田区の 53394611)
    try std.testing.expectEqual(@as(u32, 53394611), meshOf(35.6812, 139.7671));
    const sw = meshSW(53394611);
    try std.testing.expect(sw[0] <= 35.6812 and sw[0] + MESH_DLAT > 35.6812);
    try std.testing.expect(sw[1] <= 139.7671 and sw[1] + MESH_DLON > 139.7671);
}

test "gml buildings, encode / decode, triangulate" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var r = GmlReader.init(a);
    const g =
        \\<bldg:Building gml:id="b1">
        \\  <bldg:measuredHeight uom="m">12.5</bldg:measuredHeight>
        \\  <bldg:lod0RoofEdge>
        \\   <gml:posList>35.6760 139.7700 0 35.6760 139.7701 0 35.6761 139.7701 0 35.6761 139.7700 0 35.6760 139.7700 0</gml:posList>
        \\  <bldg:lod1Solid>
        \\   <gml:posList>1 2 3 4 5 6 7 8 9</gml:posList>
        \\</bldg:Building>
        \\<bldg:Building gml:id="b2">
        \\  <bldg:measuredHeight uom="m">-9999</bldg:measuredHeight>
        \\  <bldg:storeysAboveGround>3</bldg:storeysAboveGround>
        \\  <bldg:lod0FootPrint>
        \\   <gml:posList>35.677 139.771 0 35.677 139.7711 0 35.6771 139.7711 0</gml:posList>
    ;
    // 行の途中で区切って渡しても同じ
    try r.feed(g[0..100]);
    try r.feed(g[100..]);
    const bs = try r.finish();
    try std.testing.expectEqual(@as(usize, 2), bs.len);
    try std.testing.expectApproxEqAbs(@as(f32, 12.5), bs[0].h, 0.01);
    try std.testing.expectEqual(@as(usize, 4), bs[0].pts.len);
    try std.testing.expectApproxEqAbs(@as(f32, 9.6), bs[1].h, 0.01);
    // 階数の不明(9999)は使わず 8m
    var r2 = GmlReader.init(a);
    try r2.feed("<bldg:Building gml:id=\"b3\">\n<bldg:storeysAboveGround>9999</bldg:storeysAboveGround>\n<bldg:lod0RoofEdge>\n<gml:posList>35 139 0 35 139.0001 0 35.0001 139.0001 0</gml:posList>\n");
    try std.testing.expectApproxEqAbs(@as(f32, 8), (try r2.finish())[0].h, 0.01);

    const bin = try encode(a, 53394611, bs);
    const Ctx = struct { n: usize = 0, h0: f32 = 0, w: f32 = 0 };
    var cx = Ctx{};
    _ = try decode(bin, &cx, struct {
        fn f(c: *Ctx, h: f32, pts: []const [2]f32) void {
            if (c.n == 0) {
                c.h0 = h;
                c.w = pts[1][0] - pts[0][0];
            }
            c.n += 1;
        }
    }.f);
    try std.testing.expectEqual(@as(usize, 2), cx.n);
    try std.testing.expectApproxEqAbs(@as(f32, 12.5), cx.h0, 0.05);
    // 経度 0.0001 度 ≒ 9m
    try std.testing.expectApproxEqAbs(@as(f32, 9.0), cx.w, 0.3);

    // L 字(凹)の 6 角形は 4 つの三角形
    var tri = std.ArrayList(u32).init(a);
    try triangulate(&.{ .{ 0, 0 }, .{ 2, 0 }, .{ 2, 1 }, .{ 1, 1 }, .{ 1, 2 }, .{ 0, 2 } }, &tri, 0);
    try std.testing.expectEqual(@as(usize, 12), tri.items.len);
}
