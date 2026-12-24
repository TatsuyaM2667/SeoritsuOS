//! 国道の交通量(交通量 API、国土交通省・JARTIC)の CSV を読む。5 分間の台数の参考値で、約 20 分遅れ。
//! 表は 2 つ: 路上の感知器(t_travospublic_measure_5m)と、道路のカメラの映像から数えるもの(…_5m_img)
const std = @import("std");

/// 1 か所: 観測点の番号・x・z(m、nippon.world の 1000 倍)・上り・下り(台、欠測は -1)・そのうち大型
pub const Point = [6]i32;
/// 画面へ送る 1 行。t = 数えた 5 分間の始まり
pub const Roads = struct { k: []const u8 = "road", t: i64 = 0, p: []const Point = &.{} };

pub fn total(p: Point) i32 {
    return @max(p[3], 0) + @max(p[4], 0);
}

const MARK = "t_travospublic_measure_5m";

/// 行の区切りが本物の改行でも、文字の \r\n でも読めるように、各行の頭の印で切る。out に足す
pub fn parse(csv: []const u8, out: *std.ArrayList(Point), world: fn (f64, f64) [2]f32) !void {
    const first = std.mem.indexOf(u8, csv, MARK) orelse return;
    // 列の場所は名前で探す: 向きごとに、合計・小型・大型・判別不能
    var col = [2][4]?usize{ .{null} ** 4, .{null} ** 4 };
    var lost = [2]?usize{ null, null };
    var code: ?usize = null;
    var hi = std.mem.splitScalar(u8, csv[0..first], ',');
    var i: usize = 0;
    while (hi.next()) |h| : (i += 1) {
        if (std.mem.eql(u8, h, "常時観測点コード")) code = i;
        for ([_][]const u8{ "上り・", "下り・" }, 0..) |d, k| if (std.mem.startsWith(u8, h, d)) {
            const n = h[d.len..];
            if (std.mem.eql(u8, n, "欠測")) lost[k] = i;
            if (std.mem.indexOf(u8, n, "交通量") == null) continue;
            const kind: usize = if (std.mem.startsWith(u8, n, "自動車")) 0 else if (std.mem.indexOf(u8, n, "判別不能") != null) 3 else if (std.mem.startsWith(u8, n, "小型")) 1 else if (std.mem.startsWith(u8, n, "大型")) 2 else continue;
            col[k][kind] = i;
        };
    }
    var it = std.mem.splitSequence(u8, csv[first..], MARK);
    while (it.next()) |line| {
        var f: [40][]const u8 = undefined;
        var n: usize = 0;
        var li = std.mem.splitScalar(u8, line, ',');
        while (li.next()) |x| {
            if (n == f.len) break;
            f[n] = x;
            n += 1;
        }
        if (n < 3) continue;
        // 最後の列: MULTIPOINT ((140.64 41.93))
        const g = f[n - 1];
        const b = (std.mem.lastIndexOfScalar(u8, g, '(') orelse continue) + 1;
        const e = std.mem.indexOfScalarPos(u8, g, b, ')') orelse continue;
        var xy = std.mem.splitScalar(u8, g[b..e], ' ');
        const lon = std.fmt.parseFloat(f64, xy.next() orelse continue) catch continue;
        const lat = std.fmt.parseFloat(f64, xy.next() orelse continue) catch continue;
        if (!(lat > 20 and lat < 46 and lon > 122 and lon < 154)) continue;

        var v = [2]i32{ -1, -1 };
        var big: i32 = 0;
        for (0..2) |k| {
            if (lost[k]) |c| if (c < n and std.mem.eql(u8, f[c], "1")) continue;
            var sum: i32 = -1;
            for (col[k][1..]) |c| if (num(f[0..n], c)) |x| {
                sum = @max(sum, 0) + x;
            };
            v[k] = num(f[0..n], col[k][0]) orelse sum;
            big += num(f[0..n], col[k][2]) orelse 0;
        }
        if (v[0] < 0 and v[1] < 0) continue;
        const w = world(lat, lon);
        try out.append(.{ if (num(f[0..n], code)) |x| x else 0, @intFromFloat(w[0] * 1000), @intFromFloat(w[1] * 1000), v[0], v[1], big });
    }
}

/// 空・null・ありえない数は null
fn num(f: []const []const u8, c: ?usize) ?i32 {
    const i = c orelse return null;
    if (i >= f.len) return null;
    const x = std.fmt.parseInt(i32, f[i], 10) catch return null;
    return if (x < 0 or x > 99_999_999) null else x;
}

/// 巡る所: 台数の多い順に、互いに km より離れたもの。選んだ数を返す
pub fn stops(p: []const Point, km: f32, out: []i32) usize {
    var n: usize = 0;
    while (n < out.len) {
        var best: ?Point = null;
        next: for (p) |q| {
            if (total(q) == 0 or (best != null and total(q) <= total(best.?))) continue;
            for (out[0..n]) |c| {
                const o = find(p, c) orelse continue;
                if (std.math.hypot(@as(f32, @floatFromInt(q[1] - o[1])), @as(f32, @floatFromInt(q[2] - o[2]))) < km * 1000) continue :next;
            }
            best = q;
        }
        out[n] = (best orelse break)[0];
        n += 1;
    }
    return n;
}

pub fn find(p: []const Point, code: i32) ?Point {
    for (p) |q| if (q[0] == code) return q;
    return null;
}

const T = std.testing;

fn flat(lat: f64, lon: f64) [2]f32 {
    return .{ @floatCast(lon - 135), @floatCast(lat - 35) };
}

test "交通量の CSV: 感知器とカメラの 2 つの形、欠測、文字の改行" {
    var o = std.ArrayList(Point).init(T.allocator);
    defer o.deinit();
    try parse("\"FID,常時観測点コード,上り・小型交通量,上り・大型交通量,上り・車種判別不能交通量,上り・欠測,下り・小型交通量,下り・大型交通量,下り・車種判別不能交通量,下り・欠測,ジオメトリ\\r\\n" ++
        "t_travospublic_measure_5m.1.2,1110010,8,6,1,0,8,7,0,0,MULTIPOINT ((136 36))\\r\\n" ++
        "t_travospublic_measure_5m.2.2,1110020,,,,1,2,3,0,0,MULTIPOINT ((137 36))\\r\\n" ++
        "t_travospublic_measure_5m.3.2,1110030,,,,1,,,,1,MULTIPOINT ((137 36))\\r\\n" ++
        "t_travospublic_measure_5m.4.2,1110040,1,1,1,0,1,1,1,0,MULTIPOINT ((x 36))\"", &o, flat);
    try T.expectEqual(@as(usize, 2), o.items.len);
    try T.expectEqual(Point{ 1110010, 1000, 1000, 15, 15, 13 }, o.items[0]);
    try T.expectEqual(Point{ 1110020, 2000, 1000, -1, 5, 3 }, o.items[1]);
    try T.expectEqual(@as(i32, 5), total(o.items[1]));
    // カメラの方は合計の列がある。改行は本物でもよい
    try parse("FID,常時観測点コード,上り・自動車交通量（集計値）,上り・小型交通量（集計値）,上り・大型交通量（集計値）,上り・小型大型判別不能交通量（集計値）,下り・自動車交通量（集計値）,下り・小型交通量（集計値）,下り・大型交通量（集計値）,下り・小型大型判別不能交通量（集計値）,ジオメトリ\r\n" ++
        "t_travospublic_measure_5m_img.1.2,5810700,6,6,0,,49,18,31,,MULTIPOINT ((136 36))\r\n" ++
        "t_travospublic_measure_5m_img.2.2,5810730,,,,,,,,,MULTIPOINT ((136 36))\r\n", &o, flat);
    try T.expectEqual(@as(usize, 3), o.items.len);
    try T.expectEqual(Point{ 5810700, 1000, 1000, 6, 49, 31 }, o.items[2]);
    // 取れなかったときの本文では、何も足さない
    try parse("<html>", &o, flat);
    try T.expectEqual(@as(usize, 3), o.items.len);
}

test "交通量: 巡る所は、多い順で離れたもの" {
    const p = [_]Point{ .{ 1, 0, 0, 100, 100, 0 }, .{ 2, 5000, 0, 300, 0, 0 }, .{ 3, 90_000, 0, 50, -1, 0 }, .{ 4, 200_000, 0, 0, 0, 0 } };
    var o: [4]i32 = undefined;
    const n = stops(&p, 60, &o);
    try T.expectEqualSlices(i32, &.{ 2, 3 }, o[0..n]);
}
