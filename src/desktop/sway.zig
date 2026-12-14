// 揺れ物(髪・ネクタイ・スカート)の骨 1 本ぶんの計算。骨や剛体を集めて呼ぶのは character.zig。
// 画面にも時計にも触れない(時刻と当たり判定は呼ぶ側が渡す)
const std = @import("std");
const ach = @import("ame-character");
const Mat = ach.rot.Mat;
const ident = ach.rot.ident;
const dir3 = ach.rot.dir3;
const rotFromTo = ach.rot.rotFromTo;
const dot = ach.rot.dot;
const norm = ach.rot.norm;
pub const Collider = ach.spring.Collider;

/// 当たり判定を見る所(根元 0 … 先端 1)
pub const COL_AT = [2]f32{ 1, 0.5 };
/// 当たり判定ごとの、近づいてよい距離(COL_AT の所ごと。0 = 当たらない)
pub const Gap = [COL_AT.len]f32;

pub const Bone = struct {
    bone: usize,
    /// 休んだ姿勢での、根元から先端への向き(モデルの座標、長さ 1)
    rest: [3]f32,
    len: f32,
    radius: f32,
    /// ぶつかる相手のグループ(PMX の「非衝突グループ」の逆)
    mask: u16,
    /// いちばん近い、揺らす親(phys の番号)
    parent: ?usize = null,
    /// 頭や胸が傾いても真下へ垂れる割合(0 = 体に付いて傾く)
    hang: f32 = 0,
    /// 体に押されて曲がったぶん(ワールドの回転。なめらかにしたもの)と、親のぶんも合わせたもの。
    /// 子の骨の「しぐさの形」にも掛ける(布が途中で折れて戻らないように)
    own: Mat = ident(),
    push: Mat = ident(),
    /// 先端の位置と速さ(ワールド)・最後に動かした時刻
    tip: [3]f32 = .{ 0, 0, 0 },
    vel: [3]f32 = .{ 0, 0, 0 },
    t: f32 = -1,

    /// 時刻 t の先端。base: 揺れ物を無しにしたときの向き(ワールド)、up: 親が押されて曲がったぶん。
    /// 押し出しは今の姿勢だけから決め(前のコマの結果を使うと、引く・押すを繰り返して震える)、そこへ行き過ぎないばねで近づく
    pub fn step(ph: *Bone, head: [3]f32, base: [3]f32, up: Mat, t: f32, cols: []const Collider, gaps: []const Gap) [3]f32 {
        const dt = t - ph.t;
        const fresh = ph.t < 0 or dt < 0 or dt > 0.25; // 初めて・時間が飛んだ: 行き先へ置き直す
        ph.t = t;
        if (dt == 0) return ph.tip;
        const dw = dir3(up, base);
        var own = ident();
        if (gaps.len > 0) {
            const form = add3(head, dw, ph.len);
            // 途中の骨は曲がる角度に限りを付ける(髪の先だけが鋭く折れないように)。根元は脚を高く上げたときのために広く
            const out = ach.spring.cone(head, pushOut(head, form, ph.len, cols, gaps), form, if (ph.parent == null) 1.7 else 0.6, ph.len);
            if (dist3(out, form) > 1e-5 * ph.len) own = rotFromTo(dw, norm(.{ out[0] - head[0], out[1] - head[1], out[2] - head[2] }));
        }
        ph.own = if (fresh) own else blendRot(ph.own, own, 1 - @exp(-dt * PUSH_RATE));
        ph.push = mul(ph.own, up);
        const to = add3(head, dir3(ph.push, base), ph.len);
        if (fresh) {
            ph.tip = to;
            ph.vel = .{ 0, 0, 0 };
            return to;
        }
        for (0..3) |k| settle(&ph.tip[k], &ph.vel[k], to[k], SWAY_W, dt);
        const free = ph.tip;
        ph.tip = ach.spring.cone(head, free, to, SWAY_MAX, ph.len);
        // 角度で止めたら、速さは行き先を通り過ぎない大きさに直す(勢いを残すと、体が止まったときに反対側まで飛ぶ)
        if (dist3(ph.tip, free) > 1e-4 * ph.len) for (0..3) |k| {
            ph.vel[k] = (to[k] - ph.tip[k]) * SWAY_W;
        };
        return ph.tip;
    }
};

/// 動きの遅れで、行き先からずれてよい角度(ラジアン)と、追いつく速さ(大きいほど速い)
const SWAY_MAX: f32 = 0.15;
const SWAY_W: f32 = 12;
/// 体に押される・離れるときの速さ(1 秒に)。速くすると、体すれすれの布が細かく揺れる
const PUSH_RATE: f32 = 6;
/// 親の骨が押されたぶんを、子へ伝える割合。1 だと、根元が少し背中に触れただけで長い髪が先まで横へ突き出る
pub const PUSH_KEEP: f32 = 0.8;

/// 行き過ぎないばね(臨界減衰)。w: 大きいほど速い。式どおりに解くので、コマの間隔が揺れても同じ動きになる
pub fn settle(v: *f32, speed: *f32, to: f32, w: f32, dt: f32) void {
    const x = v.* - to;
    const j = (speed.* + w * x) * dt;
    const e = @exp(-w * dt);
    speed.* = (speed.* - w * j) * e;
    v.* = to + (x + j) * e;
}

/// 回転の大きさ(0 = 回っていない。比べるためだけのもの)
pub fn turnOf(m: Mat) f32 {
    return 3 - m[0] - m[5] - m[10];
}

/// 線分 a-b の上で、p にいちばん近い点
pub fn nearOn(p: [3]f32, a: [3]f32, b: [3]f32) [3]f32 {
    const ab = [3]f32{ b[0] - a[0], b[1] - a[1], b[2] - a[2] };
    const l2 = dot(ab, ab);
    const u = if (l2 > 1e-8) std.math.clamp(dot(.{ p[0] - a[0], p[1] - a[1], p[2] - a[2] }, ab) / l2, 0, 1) else 0;
    return lerp3(a, b, u);
}

/// 揺らす骨(根元 head・先端 tip)を、体の当たり判定の外へ出す。gaps: 当たり判定ごとの近づいてよい距離(0 = 当たらない)
fn pushOut(head: [3]f32, tip0: [3]f32, len: f32, cols: []const Collider, gaps: []const Gap) [3]f32 {
    var tip = tip0;
    for (0..2) |_| { // 2 本の脚の間など、一方から出ると他方に入ることがあるので 2 回
        for (cols, gaps) |col, gap| for (gap, COL_AT) |g, u| {
            if (g <= 0) continue;
            const p = lerp3(head, tip, u);
            const q = nearOn(p, col.a, col.b);
            const d = dist3(p, q);
            if (d >= g or d < 1e-6) continue;
            // 芯に近いほど弱く押す: 芯をまたいだときに、押す向きが急に裏返って跳ねないように(芯ではちょうど 0)
            const k = (g - d) / d / u * @min(1, d / (g * 0.5));
            tip = ach.spring.keepLen(head, .{ tip[0] + (p[0] - q[0]) * k, tip[1] + (p[1] - q[1]) * k, tip[2] + (p[2] - q[2]) * k }, len);
        };
    }
    return tip;
}

pub fn lerp3(a: [3]f32, b: [3]f32, u: f32) [3]f32 {
    return .{ a[0] + (b[0] - a[0]) * u, a[1] + (b[1] - a[1]) * u, a[2] + (b[2] - a[2]) * u };
}

pub fn dist3(a: [3]f32, b: [3]f32) f32 {
    return @sqrt((a[0] - b[0]) * (a[0] - b[0]) + (a[1] - b[1]) * (a[1] - b[1]) + (a[2] - b[2]) * (a[2] - b[2]));
}

pub fn add3(a: [3]f32, b: [3]f32, k: f32) [3]f32 {
    return .{ a[0] + b[0] * k, a[1] + b[1] * k, a[2] + b[2] * k };
}

pub fn mul(a: Mat, b: Mat) Mat {
    var r: Mat = undefined;
    for (0..4) |col| for (0..4) |row| {
        var s: f32 = 0;
        for (0..4) |k| s += a[k * 4 + row] * b[col * 4 + k];
        r[col * 4 + row] = s;
    };
    return r;
}

/// 回転の行列 → 四元数(x y z w。ach.vmd.quatMat の逆)
pub fn matQuat(m: Mat) [4]f32 {
    const tr0 = m[0] + m[5] + m[10];
    var q: [4]f32 = undefined;
    if (tr0 > 0) {
        const s = @sqrt(tr0 + 1) * 2;
        q = .{ (m[6] - m[9]) / s, (m[8] - m[2]) / s, (m[1] - m[4]) / s, s / 4 };
    } else if (m[0] > m[5] and m[0] > m[10]) {
        const s = @sqrt(1 + m[0] - m[5] - m[10]) * 2;
        q = .{ s / 4, (m[1] + m[4]) / s, (m[8] + m[2]) / s, (m[6] - m[9]) / s };
    } else if (m[5] > m[10]) {
        const s = @sqrt(1 + m[5] - m[0] - m[10]) * 2;
        q = .{ (m[1] + m[4]) / s, s / 4, (m[6] + m[9]) / s, (m[8] - m[2]) / s };
    } else {
        const s = @sqrt(1 + m[10] - m[0] - m[5]) * 2;
        q = .{ (m[8] + m[2]) / s, (m[6] + m[9]) / s, s / 4, (m[1] - m[4]) / s };
    }
    return q;
}

/// 2 つの回転を w の割合で混ぜる(歩き出し・止まるときに、自前の歩きとモーションをつなぐ)
pub fn blendRot(a: Mat, b: Mat, w: f32) Mat {
    if (w >= 0.999) return b;
    const qa = matQuat(a);
    var qb = matQuat(b);
    if (qa[0] * qb[0] + qa[1] * qb[1] + qa[2] * qb[2] + qa[3] * qb[3] < 0) for (&qb) |*v| {
        v.* = -v.*;
    };
    var q: [4]f32 = undefined;
    var l: f32 = 0;
    for (0..4) |k| {
        q[k] = qa[k] * (1 - w) + qb[k] * w;
        l += q[k] * q[k];
    }
    l = @sqrt(@max(l, 1e-12));
    for (&q) |*v| v.* /= l;
    return ach.vmd.quatMat(q);
}

test "布は脚に押されて外へ出る・休んだ姿勢の距離までは押さない" {
    const leg = [_]Collider{.{ .group = 0, .radius = 0.5, .a = .{ 0, 0, 0 }, .b = .{ 0, 0, -3 } }}; // 前(−Z)へ上げた脚
    // 脚の上から垂れる布(先端が脚の中): 脚の外まで持ち上がり、長さは変わらない
    const head = [3]f32{ 0.1, 0.6, -1 };
    const tip = pushOut(head, .{ 0.1, -0.2, -1 }, 0.8, &leg, &.{.{ 0.5, 0.5 }});
    try std.testing.expect(dist3(tip, nearOn(tip, leg[0].a, leg[0].b)) > 0.45);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), dist3(tip, head), 1e-4);
    const still = pushOut(head, .{ 0.1, -0.2, -1 }, 0.8, &leg, &.{.{ 0.2, 0.2 }});
    try std.testing.expectApproxEqAbs(@as(f32, -0.2), still[1], 1e-4);
}

test "行き先が急に大きく変わっても、揺れ物は行き戻りしない" {
    var p = Bone{ .bone = 0, .rest = .{ 0, -1, 0 }, .len = 1, .radius = 0.1, .mask = 0 };
    var t: f32 = 0;
    var last: f32 = 0;
    for (0..120) |i| {
        t += if (i % 3 == 0) 0.04 else 0.033;
        const a: f32 = if (i < 20) 0 else @min(1.2, @as(f32, @floatFromInt(i - 20)) * 0.15); // 速く振り上げて、ぴたりと止める
        const tip = p.step(.{ 0, 0, 0 }, .{ @sin(a), -@cos(a), 0 }, ident(), t, &.{}, &.{});
        try std.testing.expect(tip[0] > last - 1e-3);
        last = tip[0];
    }
    try std.testing.expectApproxEqAbs(@sin(@as(f32, 1.2)), last, 1e-3);
}

test "揺れ物は挟まれても震えない・止まれば行き先で止まる" {
    // 布が 2 本の脚に挟まれて、どこへ出ても当たる
    const cols = [_]Collider{ .{ .group = 0, .radius = 0.5, .a = .{ -0.3, -1, 0 }, .b = .{ -0.3, -1, 1 } }, .{ .group = 0, .radius = 0.5, .a = .{ 0.3, -1, 0 }, .b = .{ 0.3, -1, 1 } } };
    const gaps = [_]Gap{.{ 0.5, 0.5 }} ** 2;
    var p = Bone{ .bone = 0, .rest = .{ 0, -1, 0 }, .len = 1, .radius = 0.1, .mask = 0xffff };
    var t: f32 = 0;
    var last: [3]f32 = undefined;
    var moved: f32 = 0;
    for (0..240) |i| {
        t += if (i % 3 == 0) 0.021 else 0.0145; // コマの間隔は揺れる
        const tip = p.step(.{ 0, 0, 0 }, .{ 0, -1, 0 }, ident(), t, &cols, &gaps);
        if (i > 180) moved = @max(moved, dist3(tip, last));
        last = tip;
    }
    try std.testing.expect(moved < 1e-4);
}
