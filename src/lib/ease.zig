// CSS の cubic-bezier(x1, y1, x2, y2) と同じ曲線。デザインの見本(CSS の animation)の動きをそのまま写すのに使う。
// 時間 t(0〜1)から、曲線の x が t になる媒介変数 u を二分法で求め、その y を返す(y1・y2 が 1 を超えると行き過ぎて戻る)。
const std = @import("std");

pub const Bezier = struct {
    x1: f32,
    y1: f32,
    x2: f32,
    y2: f32,

    fn coord(a: f32, b: f32, u: f32) f32 {
        const v = 1 - u;
        return 3 * v * v * u * a + 3 * v * u * u * b + u * u * u;
    }

    pub fn at(self: Bezier, t: f32) f32 {
        if (t <= 0) return 0;
        if (t >= 1) return 1;
        // x(u) は単調増加(x1, x2 は 0〜1)なので二分法で足りる
        var lo: f32 = 0;
        var hi: f32 = 1;
        var u: f32 = t;
        for (0..24) |_| {
            u = (lo + hi) / 2;
            if (coord(self.x1, self.x2, u) < t) lo = u else hi = u;
        }
        return coord(self.y1, self.y2, u);
    }
};

/// 開始 start 秒から dur 秒の間の進み(0〜1)に曲線を掛ける。始まる前は 0、終わった後は 1
pub fn span(now: f32, start: f32, dur: f32, b: Bezier) f32 {
    return b.at((now - start) / dur);
}

/// now が a から b へ進む間の割合(0〜1)
pub fn seg(now: f32, a: f32, b: f32) f32 {
    return std.math.clamp((now - a) / (b - a), 0, 1);
}
pub fn inOut(p: f32) f32 {
    return if (p < 0.5) 2 * p * p else 1 - (2 - 2 * p) * (2 - 2 * p) / 2;
}
pub fn cubicIn(p: f32) f32 {
    return p * p * p;
}
pub fn cubicOut(p: f32) f32 {
    return 1 - cubicIn(1 - p);
}
/// 行き過ぎて戻る
pub fn back(p: f32) f32 {
    const k = 1.70158;
    const q = p - 1;
    return 1 + (k + 1) * q * q * q + k * q * q;
}

test "bezier" {
    const lin = Bezier{ .x1 = 0, .y1 = 0, .x2 = 1, .y2 = 1 };
    try std.testing.expectApproxEqAbs(@as(f32, 0.3), lin.at(0.3), 1e-3);
    try std.testing.expectEqual(@as(f32, 0), lin.at(-1));
    try std.testing.expectEqual(@as(f32, 1), lin.at(2));
    // 行き過ぎて戻る曲線は途中で 1 を超える
    const over = Bezier{ .x1 = 0.2, .y1 = 0.9, .x2 = 0.3, .y2 = 1.15 };
    var peak: f32 = 0;
    var i: f32 = 0;
    while (i <= 1) : (i += 0.01) peak = @max(peak, over.at(i));
    try std.testing.expect(peak > 1.01);
    // ease-out 寄りの曲線は前半で半分を超える
    const out = Bezier{ .x1 = 0.2, .y1 = 0.8, .x2 = 0.3, .y2 = 1 };
    try std.testing.expect(out.at(0.3) > 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), span(1.5, 1.0, 1.0, lin), 1e-3);
}
