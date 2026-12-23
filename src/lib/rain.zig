// 終了のアニメ「雨を巻き戻す」(desktop/intro.zig)の動き: 雨が下から昇り、真ん中に集まってロゴの線になり、
// ロゴは雨粒になって上へ消える。時刻は 0 〜 DUR 秒(見本と同じ。実際に流す速さは呼ぶ側が決める)。
// ロゴの座標は、真ん中が原点で 64 x 64(data/logo/seoritsu-logo.svg と同じ線)。
const std = @import("std");
const ease = @import("ease.zig");
const seg = ease.seg;
const inOut = ease.inOut;
const cubicIn = ease.cubicIn;

pub const DUR: f32 = 1.6;
pub const DROPS = 64;
pub const SPARKS = 16;

/// 縦の線 1 本: 上の端の場所・長さ・濃さ(0 なら描かない)
pub const Line = struct { x: f32, y: f32, len: f32, a: f32 };

const outer = [_][2]f32{ .{ -24.25, -2.2 }, .{ -24.25, -14 }, .{ 0, -28 }, .{ 24.25, -14 }, .{ 24.25, -2.2 } };
const inner = [_][2]f32{ .{ -15.59, -2.2 }, .{ -15.59, -9 }, .{ 0, -18 }, .{ 15.59, -9 }, .{ 15.59, -2.2 } };

/// ロゴの線の上に、同じ間隔で並べた点
const targets: [DROPS][2]f32 = blk: {
    @setEvalBranchQuota(20_000);
    var segs: [16][4]f32 = undefined;
    var n: usize = 0;
    var total: f32 = 0;
    for ([_][5][2]f32{ outer, inner }) |path| for ([_]f32{ 1, -1 }) |sign| for (path[0..4], path[1..5]) |a, b| {
        segs[n] = .{ a[0], a[1] * sign, b[0], b[1] * sign };
        total += dist(segs[n]);
        n += 1;
    };
    var pts: [DROPS][2]f32 = undefined;
    for (&pts, 0..) |*p, i| {
        var left = (@as(f32, @floatFromInt(i)) + 0.5) / DROPS * total;
        for (segs) |s| {
            const l = dist(s);
            if (left <= l) {
                p.* = .{ s[0] + (s[2] - s[0]) * left / l, s[1] + (s[3] - s[1]) * left / l };
                break;
            }
            left -= l;
        }
    }
    break :blk pts;
};

fn dist(s: [4]f32) f32 {
    return @sqrt((s[2] - s[0]) * (s[2] - s[0]) + (s[3] - s[1]) * (s[3] - s[1]));
}

/// 雨粒の生まれ(画面に対する割合): 横の場所・縦の場所・昇る速さ・長さ・遅れ(秒)
const Seed = struct { x: f32, y: f32, v: f32, len: f32, delay: f32 };
const seeds: [DROPS]Seed = blk: {
    @setEvalBranchQuota(20_000);
    var s: u64 = 7;
    var out: [DROPS]Seed = undefined;
    for (&out) |*d| {
        var r: [5]f32 = undefined;
        for (&r) |*v| {
            s = s * 16807 % 2147483647;
            v.* = @as(f32, @floatFromInt(s)) / 2147483647.0;
        }
        d.* = .{ .x = 0.06 + r[0] * 0.9, .y = 0.7 + r[1] * 0.7, .v = 0.6 + r[2] * 0.3, .len = 0.05 + r[3] * 0.07, .delay = r[4] * 0.3 };
    }
    break :blk out;
};

/// 昇る雨粒 i。w, h は画面の大きさ、s はロゴの 1 目盛りの大きさ
pub fn drop(t: f32, i: usize, w: f32, h: f32, s: f32) Line {
    const d = seeds[i];
    const to = targets[(i * 37) % DROPS];
    const k = inOut(seg(t, 0.55 + d.delay * 0.5, 1.1));
    const y = (d.y - d.v * std.math.clamp(t - d.delay, 0, 0.75)) * h;
    return .{
        .x = d.x * w + (w / 2 + to[0] * s - d.x * w) * k,
        .y = y + (h / 2 + to[1] * s - y) * k,
        .len = d.len * h * (1 - k),
        .a = seg(t, d.delay, d.delay + 0.12) * (1 - seg(t, 1, 1.12)) * 0.85,
    };
}

/// ロゴが消えるときに、線から離れて上へ昇る雨粒 i
pub fn spark(t: f32, i: usize, w: f32, h: f32, s: f32) Line {
    const to = targets[(i * 9) % DROPS];
    const q = seg(t, 1.18 + @as(f32, @floatFromInt(i)) * 0.012, 1.56);
    return .{
        .x = w / 2 + to[0] * s,
        .y = h / 2 + to[1] * s - rise(t, h) - cubicIn(q) * h * 0.6,
        .len = h * 0.06 * (1 - q * 0.5),
        .a = if (q <= 0) 0 else (1 - q) * 0.8,
    };
}

/// ロゴが昇った高さ
pub fn rise(t: f32, h: f32) f32 {
    return cubicIn(seg(t, 1.18, DUR)) * h * 0.35;
}

test "rain" {
    const eq = std.testing.expectApproxEqAbs;
    const w = 1920;
    const h = 1080;
    const s = h * 0.26 / 64.0;
    for (0..DROPS) |i| {
        // 始まりは見えず、下から上へ昇る
        try eq(@as(f32, 0), drop(0, i, w, h, s).a, 1e-6);
        try std.testing.expect(drop(0.5, i, w, h, s).y < drop(0.35, i, w, h, s).y);
        // 集まり終わると、全部がロゴの大きさの中にいて、長さの無い点になる。そのあとは消えている
        const at = drop(1.1, i, w, h, s);
        try std.testing.expect(@abs(at.x - w / 2) <= 24.3 * s and @abs(at.y - h / 2) <= 28.1 * s);
        try eq(@as(f32, 0), at.len, 1e-2);
        try eq(@as(f32, 0), drop(1.12, i, w, h, s).a, 1e-6);
    }
    // 最後は何も残らない(真っ黒)
    for (0..SPARKS) |i| {
        try eq(@as(f32, 0), spark(1.1, i, w, h, s).a, 1e-6);
        try eq(@as(f32, 0), spark(DUR, i, w, h, s).a, 1e-6);
    }
}
