// regionmap: 選挙の地図(src/desktop/elect_*.bin)を Natural Earth の州・県の境界から作る(ビルドには使わない。作り直すときだけ手で動かす)
//   zig run tools/regionmap.zig -- ne_10m_admin_1_states_provinces.geojson US src/desktop/elect_us.bin 640 400
//   zig run tools/regionmap.zig -- ne_10m_admin_1_states_provinces.geojson FR src/desktop/elect_fr.bin 400 420
// 出力: "RMAP" w:u16 h:u16 n:u8 コード n×3 バイト(足りない所は 0)、続けて (番号:u8, 長さ:u16) の連長圧縮。番号 0 = 地域の外、k = コードの k-1 番目
// 米国はアルベルス正積円錐図法(本土 48 州 + DC)、アラスカ・ハワイは左下の囲みに別の図法で。フランスは本土とコルシカ(海外県は入れない)
const std = @import("std");
const V = std.json.Value;

fn num(v: V) f64 {
    return switch (v) {
        .float => |f| f,
        .integer => |n| @floatFromInt(n),
        else => 0,
    };
}

const Albers = struct {
    n: f64,
    c: f64,
    r0: f64,
    lon0: f64,
    fn init(p1: f64, p2: f64, p0: f64, lon0: f64) Albers {
        const r = std.math.pi / 180.0;
        const n = (@sin(p1 * r) + @sin(p2 * r)) / 2;
        const c = @cos(p1 * r) * @cos(p1 * r) + 2 * n * @sin(p1 * r);
        return .{ .n = n, .c = c, .r0 = @sqrt(c - 2 * n * @sin(p0 * r)) / n, .lon0 = lon0 };
    }
    fn proj(a: Albers, lat: f64, lon: f64) [2]f64 {
        const r = std.math.pi / 180.0;
        const rho = @sqrt(a.c - 2 * a.n * @sin(lat * r)) / a.n;
        const th = a.n * (lon - a.lon0) * r;
        return .{ rho * @sin(th), -(a.r0 - rho * @cos(th)) }; // y は下向き
    }
};

const Group = enum { main, ak, hi };
const Ring = struct { id: u8, g: Group, pts: [][2]f64 };

fn project(country: []const u8, g: Group, lat: f64, lon0: f64) [2]f64 {
    if (std.mem.eql(u8, country, "FR")) return .{ lon0 * @cos(46.5 * std.math.pi / 180.0), -lat };
    return switch (g) {
        .main => Albers.init(29.5, 45.5, 23, -96).proj(lat, lon0),
        .ak => Albers.init(55, 65, 50, -154).proj(lat, if (lon0 > 0) lon0 - 360 else lon0),
        .hi => Albers.init(8, 18, 3, -157).proj(lat, lon0),
    };
}

pub fn main() !void {
    const a = std.heap.page_allocator;
    const args = try std.process.argsAlloc(a);
    const country = args[2];
    const W = try std.fmt.parseInt(usize, args[4], 10);
    const H = try std.fmt.parseInt(usize, args[5], 10);
    const src = try std.fs.cwd().readFileAlloc(a, args[1], 1 << 27);
    const p = try std.json.parseFromSlice(V, a, src, .{});

    var codes = std.ArrayList([3]u8).init(a);
    var rings = std.ArrayList(Ring).init(a);
    for (p.value.object.get("features").?.array.items) |f| {
        const iso = (f.object.get("properties").?.object.get("iso_3166_2") orelse continue);
        if (iso != .string) continue;
        const s = iso.string;
        if (s.len < 4 or !std.mem.startsWith(u8, s, country) or s[2] != '-') continue;
        const code = s[3..];
        if (std.mem.eql(u8, country, "FR") and !(std.ascii.isDigit(code[0]) and code.len == 2)) continue; // 海外県は外す
        if (std.mem.eql(u8, country, "US") and std.mem.eql(u8, code, "PR")) continue;
        var cb = [3]u8{ 0, 0, 0 };
        @memcpy(cb[0..@min(code.len, 3)], code[0..@min(code.len, 3)]);
        try codes.append(cb);
        const id: u8 = @intCast(codes.items.len);
        const grp: Group = if (std.mem.eql(u8, code, "AK")) .ak else if (std.mem.eql(u8, code, "HI")) .hi else .main;
        const g = f.object.get("geometry").?.object;
        const co = g.get("coordinates").?.array.items;
        const multi = std.mem.eql(u8, g.get("type").?.string, "MultiPolygon");
        const polys: []const V = if (multi) co else &[_]V{.{ .array = .{ .items = co, .capacity = co.len, .allocator = a } }};
        for (polys) |poly| for (poly.array.items) |ring| {
            // ハワイは主な 8 島だけ(北西ハワイ諸島まで入れると囲みの中で小さくなりすぎる)
            if (grp == .hi and num(ring.array.items[0].array.items[0]) < -161) continue;
            const pts = try a.alloc([2]f64, ring.array.items.len);
            for (ring.array.items, 0..) |pt, i| pts[i] = project(country, grp, num(pt.array.items[1]), num(pt.array.items[0]));
            try rings.append(.{ .id = id, .g = grp, .pts = pts });
        };
    }

    // それぞれの組の範囲を、画像の中の囲みへ合わせる(縦横比は保つ)
    const boxes = if (std.mem.eql(u8, country, "FR"))
        [3][4]f64{ .{ 0.02, 0.02, 0.96, 0.96 }, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 } }
    else
        [3][4]f64{ .{ 0.02, 0.02, 0.96, 0.84 }, .{ 0.0, 0.70, 0.24, 0.29 }, .{ 0.25, 0.82, 0.14, 0.16 } };
    var bb: [3][4]f64 = .{.{ 1e30, 1e30, -1e30, -1e30 }} ** 3;
    for (rings.items) |r| for (r.pts) |q| {
        const b = &bb[@intFromEnum(r.g)];
        b[0] = @min(b[0], q[0]);
        b[1] = @min(b[1], q[1]);
        b[2] = @max(b[2], q[0]);
        b[3] = @max(b[3], q[1]);
    };
    const fw: f64 = @floatFromInt(W);
    const fh: f64 = @floatFromInt(H);
    for (rings.items) |r| {
        const gi = @intFromEnum(r.g);
        const b = bb[gi];
        const bx = boxes[gi];
        const s = @min(bx[2] * fw / (b[2] - b[0]), bx[3] * fh / (b[3] - b[1]));
        const ox = bx[0] * fw + (bx[2] * fw - (b[2] - b[0]) * s) / 2;
        const oy = bx[1] * fh + (bx[3] * fh - (b[3] - b[1]) * s) / 2;
        for (r.pts) |*q| q.* = .{ ox + (q[0] - b[0]) * s, oy + (q[1] - b[1]) * s };
    }

    // 走査線で塗る(地域ごとに、その地域の全部の輪の交点を偶奇で。穴も抜ける)
    const img = try a.alloc(u8, W * H);
    @memset(img, 0);
    var xs = std.ArrayList(f64).init(a);
    for (1..codes.items.len + 1) |idn| {
        const id: u8 = @intCast(idn);
        for (0..H) |yi| {
            const y = @as(f64, @floatFromInt(yi)) + 0.5;
            xs.clearRetainingCapacity();
            for (rings.items) |r| {
                if (r.id != id) continue;
                for (r.pts, 0..) |q0, i| {
                    const q1 = r.pts[(i + 1) % r.pts.len];
                    if ((q0[1] <= y) == (q1[1] <= y)) continue;
                    try xs.append(q0[0] + (y - q0[1]) / (q1[1] - q0[1]) * (q1[0] - q0[0]));
                }
            }
            std.mem.sort(f64, xs.items, {}, std.sort.asc(f64));
            var k: usize = 0;
            while (k + 1 < xs.items.len) : (k += 2) {
                const x0: usize = @intFromFloat(std.math.clamp(@round(xs.items[k]), 0, fw));
                const x1: usize = @intFromFloat(std.math.clamp(@round(xs.items[k + 1]), 0, fw));
                for (x0..x1) |x| img[yi * W + x] = id;
            }
        }
    }

    var out = std.ArrayList(u8).init(a);
    const wr = out.writer();
    try wr.writeAll("RMAP");
    try wr.writeInt(u16, @intCast(W), .little);
    try wr.writeInt(u16, @intCast(H), .little);
    try wr.writeByte(@intCast(codes.items.len));
    for (codes.items) |cb| try wr.writeAll(&cb);
    var i: usize = 0;
    while (i < img.len) {
        var j = i;
        while (j < img.len and img[j] == img[i] and j - i < 65535) j += 1;
        try wr.writeByte(img[i]);
        try wr.writeInt(u16, @intCast(j - i), .little);
        i = j;
    }
    try std.fs.cwd().writeFile(.{ .sub_path = args[3], .data = out.items });
    std.debug.print("{s}: {d} 地域 {d} 輪 {d} バイト\n", .{ args[3], codes.items.len, rings.items.len, out.items.len });
}
