// 白黒のにじんだ絵(アンチエイリアスした文字)から、縁までの距離の絵(SDF)を作る。
// FreeType の bsdf と同じ形: まわりを spread だけ広げ、128 が縁、内側ほど大きく、spread 離れると 0 / 255。
// 距離は Felzenszwalb の放物線の下側の包絡(縦と横に 1 回ずつ)。縁の画素は、濃さから縁の位置を 1 画素より細かく見積もる
const std = @import("std");

pub const MAX = 160; // 広げた後の 1 辺の上限
const FAR: f32 = 1e10;

/// 1 列ぶんの距離の 2 乗。f は step おきに n 個
fn edt(f: []f32, start: usize, step: usize, n: usize) void {
    var src: [MAX]f32 = undefined;
    var v: [MAX]usize = undefined;
    var z: [MAX + 1]f32 = undefined;
    for (0..n) |i| src[i] = f[start + i * step];
    var k: usize = 0;
    v[0] = 0;
    z[0] = -FAR;
    z[1] = FAR;
    for (1..n) |q| {
        const fq: f32 = @floatFromInt(q);
        var s: f32 = undefined;
        while (true) {
            const r = v[k];
            const fr: f32 = @floatFromInt(r);
            s = (src[q] - src[r] + fq * fq - fr * fr) / (2 * (fq - fr));
            if (s > z[k] or k == 0) break;
            k -= 1;
        }
        if (s > z[k]) k += 1;
        v[k] = q;
        z[k] = if (k == 0) -FAR else s;
        z[k + 1] = FAR;
    }
    k = 0;
    for (0..n) |q| {
        const fq: f32 = @floatFromInt(q);
        while (z[k + 1] < fq) k += 1;
        const d = fq - @as(f32, @floatFromInt(v[k]));
        f[start + q * step] = src[v[k]] + d * d;
    }
}

/// px(1 行 pitch バイト、w x h)を out((w + 2 spread) x (h + 2 spread))へ。大きすぎれば false
pub fn make(px: [*]const u8, pitch: usize, w: usize, h: usize, spread: usize, out: []u8) bool {
    const W = w + 2 * spread;
    const H = h + 2 * spread;
    if (W > MAX or H > MAX or out.len < W * H) return false;
    var outer: [MAX * MAX]f32 = undefined;
    var inner: [MAX * MAX]f32 = undefined;
    @memset(outer[0 .. W * H], FAR);
    @memset(inner[0 .. W * H], 0);
    for (0..h) |y| for (0..w) |x| {
        const a = @as(f32, @floatFromInt(px[y * pitch + x])) / 255;
        const i = (y + spread) * W + x + spread;
        const d = 0.5 - a;
        outer[i] = if (a >= 1) 0 else if (a <= 0) FAR else @max(d, 0) * @max(d, 0);
        inner[i] = if (a >= 1) FAR else if (a <= 0) 0 else @max(-d, 0) * @max(-d, 0);
    };
    for ([_]*[MAX * MAX]f32{ &outer, &inner }) |g| {
        for (0..W) |x| edt(g[0 .. W * H], x, W, H);
        for (0..H) |y| edt(g[0 .. W * H], y * W, 1, W);
    }
    const k = 128 / @as(f32, @floatFromInt(spread));
    for (out[0 .. W * H], outer[0 .. W * H], inner[0 .. W * H]) |*o, a, b| o.* = @intFromFloat(std.math.clamp(128 - (@sqrt(a) - @sqrt(b)) * k, 0, 255));
    return true;
}

test "四角: 縁は 128、内側は大きく外側は 0 へ。まわりを spread だけ広げる" {
    const px = [_]u8{255} ** (20 * 20);
    var out: [32 * 32]u8 = undefined;
    try std.testing.expect(make(&px, 20, 20, 20, 6, &out));
    const row = out[16 * 32 ..][0..32];
    // 外から中へ、1 画素で 128 / 6 ずつ。縁は x = 5 と 6 の間
    try std.testing.expectEqual(@as(u8, 0), row[0]);
    try std.testing.expect(row[5] < 128 and row[6] >= 128);
    try std.testing.expectApproxEqAbs(@as(f32, 128.0 / 6.0), @as(f32, @floatFromInt(row[4])) - @as(f32, @floatFromInt(row[3])), 1.5);
    try std.testing.expectEqual(@as(u8, 255), row[16]);
    for (0..32) |i| try std.testing.expectEqual(row[i], row[31 - i]);
}

test "うすい縁: 濃さ半分の画素が、ちょうど縁になる" {
    const px = [_]u8{ 128, 255, 255, 255, 128 };
    var out: [17 * 13]u8 = undefined;
    try std.testing.expect(make(&px, 5, 5, 1, 6, &out));
    try std.testing.expectApproxEqAbs(@as(f32, 128), @as(f32, @floatFromInt(out[6 * 17 + 6])), 2);
}

test "大きすぎる絵は作らない" {
    var out: [16]u8 = undefined;
    const px = [_]u8{0};
    try std.testing.expect(!make(&px, 1, MAX, 1, 6, &out));
    try std.testing.expect(!make(&px, 1, 1, 1, 6, &out)); // 出す先が小さい
}
