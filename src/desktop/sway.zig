// 揺れ物(髪・ネクタイ・スカート)の骨 1 本ぶんの計算。骨や剛体を集めて呼ぶのは character.zig。
// 画面にも時計にも触れない(時刻と当たり判定は呼ぶ側が渡す)
const std = @import("std");
const ach = @import("ame-character");
const Mat = ach.rot.Mat;
const ident = ach.rot.ident;
const dir3 = ach.rot.dir3;
const cross = ach.rot.cross;
const dot = ach.rot.dot;
const norm = ach.rot.norm;
pub const Collider = ach.spring.Collider;

/// 当たり判定を見る所(根元 0 … 先端 1)
pub const COL_AT = [2]f32{ 1, 0.5 };
/// 当たり判定ごとの、近づいてよい距離(COL_AT の所ごと。0 = 当たらない)
pub const Gap = [COL_AT.len]f32;

/// 当たり判定を N 個ずつ、座標ごとに並べたもの(SIMD でまとめて調べる)
pub const N = 8;
const F = @Vector(N, f32);
pub const Pack = struct { a: [3]F, ab: [3]F, inv: F };
/// 近づいてよい距離を、COL_AT の所ごとに並べたもの(0 = 当たらない)
pub const GapPack = [COL_AT.len]F;

pub fn packs(n: usize) usize {
    return (n + N - 1) / N;
}

pub fn pack(cols: []const Collider, out: []Pack) void {
    for (out, 0..) |*o, k| for (0..N) |j| {
        const i = k * N + j;
        const a = if (i < cols.len) cols[i].a else [3]f32{ 0, 0, 0 };
        const b = if (i < cols.len) cols[i].b else a;
        var l2: f32 = 0;
        for (0..3) |x| {
            o.a[x][j] = a[x];
            o.ab[x][j] = b[x] - a[x];
            l2 += o.ab[x][j] * o.ab[x][j];
        }
        o.inv[j] = if (l2 > 1e-8) 1 / l2 else 0;
    };
}

pub fn packGaps(gaps: []const Gap, out: []GapPack) void {
    for (out, 0..) |*o, k| for (0..COL_AT.len) |u| for (0..N) |j| {
        const i = k * N + j;
        o[u][j] = if (i < gaps.len) @max(gaps[i][u], 0) else 0;
    };
}

/// 体の当たり判定(cols と packs は同じもの)と、この骨の近づいてよい距離
pub const Body = struct { cols: []const Collider = &.{}, gaps: []const Gap = &.{}, packs: []const Pack = &.{}, gap_packs: []const GapPack = &.{} };

/// p に当たっていそうな当たり判定(1 個 1 ビット)。少し広めに拾い、本当に当たったかは touch が決める
inline fn near(p: [3]f32, k: Pack, g: F) u8 {
    var d: [3]F = undefined;
    var u: F = @splat(0);
    inline for (0..3) |x| {
        d[x] = @as(F, @splat(p[x])) - k.a[x];
        u += d[x] * k.ab[x];
    }
    u = @min(@max(u * k.inv, @as(F, @splat(0))), @as(F, @splat(1)));
    var d2: F = @splat(0);
    inline for (0..3) |x| {
        const e = d[x] - k.ab[x] * u;
        d2 += e * e;
    }
    return @bitCast(d2 < g * g * @as(F, @splat(1.0001)) + @as(F, @splat(1e-6)));
}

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
    pub fn step(ph: *Bone, head: [3]f32, base: [3]f32, up: Mat, t: f32, body: Body) [3]f32 {
        const dt = t - ph.t;
        const fresh = ph.t < 0 or dt < 0 or dt > 0.25; // 初めて・時間が飛んだ: 行き先へ置き直す
        ph.t = t;
        if (dt == 0) return ph.tip;
        const k = Decay.at(dt);
        const dw = dir3(up, base);
        var own = ident();
        if (body.gaps.len > 0) {
            const form = add3(head, dw, ph.len);
            // 途中の骨は曲がる角度に限りを付ける(髪の先だけが鋭く折れないように)。根元は脚を高く上げたときのために広く
            const raw = pushOut(head, form, ph.len, body);
            if (!std.meta.eql(raw, form)) {
                const out = if (ph.parent == null) cone(1.7, head, raw, form, ph.len) else cone(0.6, head, raw, form, ph.len);
                if (dist3(out, form) > 1e-5 * ph.len) own = rotFromTo(dw, norm(.{ out[0] - head[0], out[1] - head[1], out[2] - head[2] }));
            }
        }
        ph.own = if (fresh) own else blendRot(ph.own, own, k.push);
        ph.push = if (isIdent(ph.own)) up else mul(ph.own, up);
        const to = add3(head, dir3(ph.push, base), ph.len);
        if (fresh) {
            ph.tip = to;
            ph.vel = .{ 0, 0, 0 };
            return to;
        }
        for (0..3) |x| settleBy(&ph.tip[x], &ph.vel[x], to[x], SWAY_W, dt, k.sway);
        const free = ph.tip;
        ph.tip = cone(SWAY_MAX, head, free, to, ph.len);
        // 角度で止めたら、速さは行き先を通り過ぎない大きさに直す(勢いを残すと、体が止まったときに反対側まで飛ぶ)
        if (dist3(ph.tip, free) > 1e-4 * ph.len) for (0..3) |x| {
            ph.vel[x] = (to[x] - ph.tip[x]) * SWAY_W;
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

/// コマの間隔から決まる係数。1 コマの間は、どの骨も同じ
const Decay = struct {
    dt: f32 = 0,
    sway: f32 = 1,
    push: f32 = 0,
    threadlocal var last = Decay{};
    fn at(dt: f32) Decay {
        if (last.dt != dt) last = .{ .dt = dt, .sway = @exp(-SWAY_W * dt), .push = 1 - @exp(-dt * PUSH_RATE) };
        return last;
    }
};

/// p を、head から target へ向かう軸の、角度 max の円錐の中へ(ach.spring.cone と同じ。角度が決まっているので cos・sin はビルド時に済む)
fn cone(comptime max: f32, head: [3]f32, p: [3]f32, target: [3]f32, len: f32) [3]f32 {
    const cs = comptime @cos(max);
    const sn = comptime @sin(max);
    const d = norm(.{ p[0] - head[0], p[1] - head[1], p[2] - head[2] });
    const td = norm(.{ target[0] - head[0], target[1] - head[1], target[2] - head[2] });
    if (dot(d, td) >= cs) return ach.spring.keepLen(head, p, len);
    const ax = cross(td, d);
    const al = @sqrt(dot(ax, ax));
    if (al < 1e-6) return add3(head, td, len);
    const perp = cross(.{ ax[0] / al, ax[1] / al, ax[2] / al }, td);
    return .{ head[0] + (td[0] * cs + perp[0] * sn) * len, head[1] + (td[1] * cs + perp[1] * sn) * len, head[2] + (td[2] * cs + perp[2] * sn) * len };
}

/// 向き a を向き b へ回す、いちばん小さい回転(どちらも長さ 1)。内積が cos、外積の長さが sin なので、角度に直さない
pub fn rotFromTo(a: [3]f32, b: [3]f32) Mat {
    const ax = cross(a, b);
    const l = @sqrt(dot(ax, ax));
    if (l < 1e-6) return ident(); // 同じ向き(真逆は揺れでは起きない)
    return rodrigues(.{ ax[0] / l, ax[1] / l, ax[2] / l }, std.math.clamp(dot(a, b), -1, 1), l);
}

/// rotFromTo の w 倍だけ回す
pub fn rotPart(a: [3]f32, b: [3]f32, w: f32) Mat {
    const ax = cross(a, b);
    const l = @sqrt(dot(ax, ax));
    if (l < 1e-6) return ident();
    const ang = std.math.atan2(l, dot(a, b)) * w;
    return rodrigues(.{ ax[0] / l, ax[1] / l, ax[2] / l }, @cos(ang), @sin(ang));
}

fn rodrigues(a: [3]f32, cs: f32, sn: f32) Mat {
    const k = 1 - cs;
    return .{
        cs + a[0] * a[0] * k,        a[1] * a[0] * k + a[2] * sn, a[2] * a[0] * k - a[1] * sn, 0,
        a[0] * a[1] * k - a[2] * sn, cs + a[1] * a[1] * k,        a[2] * a[1] * k + a[0] * sn, 0,
        a[0] * a[2] * k + a[1] * sn, a[1] * a[2] * k - a[0] * sn, cs + a[2] * a[2] * k,        0,
        0,                           0,                           0,                           1,
    };
}

/// 回っていないか(回転の部分だけを見る)
pub fn isIdent(m: Mat) bool {
    return m[0] == 1 and m[5] == 1 and m[10] == 1 and m[1] == 0 and m[2] == 0 and m[4] == 0 and m[6] == 0 and m[8] == 0 and m[9] == 0;
}

/// 平行移動を右から掛ける(mul(a, translate(p)) と同じ)
pub fn shifted(a: Mat, p: [3]f32) Mat {
    const V = @Vector(4, f32);
    var r = a;
    r[12..16].* = @as(V, a[0..4].*) * @as(V, @splat(p[0])) + @as(V, a[4..8].*) * @as(V, @splat(p[1])) + @as(V, a[8..12].*) * @as(V, @splat(p[2])) + @as(V, a[12..16].*);
    return r;
}

/// 行き過ぎないばね(臨界減衰)。w: 大きいほど速い。式どおりに解くので、コマの間隔が揺れても同じ動きになる
pub fn settle(v: *f32, speed: *f32, to: f32, w: f32, dt: f32) void {
    settleBy(v, speed, to, w, dt, @exp(-w * dt));
}

/// e: exp(-w * dt)
fn settleBy(v: *f32, speed: *f32, to: f32, w: f32, dt: f32, e: f32) void {
    const x = v.* - to;
    const j = (speed.* + w * x) * dt;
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
fn pushOut(head: [3]f32, tip0: [3]f32, len: f32, body: Body) [3]f32 {
    var tip = tip0;
    for (0..2) |_| { // 2 本の脚の間など、一方から出ると他方に入ることがあるので 2 回
        var moved = false;
        for (body.packs, body.gap_packs, 0..) |k, g, b| {
            if (@reduce(.Max, @max(g[0], g[1])) <= 0) continue; // どれにも当たらない組
            var next: usize = 0; // この組で次に見る所(当たり判定 × 所)。押されたら先端が動くので、残りを調べ直す
            again: while (true) {
                var m: [COL_AT.len]u8 = undefined;
                for (&m, COL_AT, g) |*x, u, gg| x.* = near(lerp3(head, tip, u), k, gg);
                if (m[0] | m[1] == 0) break;
                for (next..N * COL_AT.len) |id| {
                    const j = id / COL_AT.len;
                    const x = id % COL_AT.len;
                    if ((m[x] >> @intCast(j)) & 1 == 0 or b * N + j >= body.cols.len) continue;
                    if (!touch(head, &tip, len, body.cols[b * N + j], body.gaps[b * N + j][x], COL_AT[x])) continue;
                    moved = true;
                    next = id + 1;
                    continue :again;
                }
                break;
            }
        }
        if (!moved) break; // 動かなければ、2 回目も同じ
    }
    return tip;
}

/// 当たっていれば先端を押し出す
fn touch(head: [3]f32, tip: *[3]f32, len: f32, col: Collider, g: f32, u: f32) bool {
    if (g <= 0) return false;
    const p = lerp3(head, tip.*, u);
    const q = nearOn(p, col.a, col.b);
    const d = dist3(p, q);
    if (d >= g or d < 1e-6) return false;
    // 芯に近いほど弱く押す: 芯をまたいだときに、押す向きが急に裏返って跳ねないように(芯ではちょうど 0)
    const k = (g - d) / d / u * @min(1, d / (g * 0.5));
    tip.* = ach.spring.keepLen(head, .{ tip.*[0] + (p[0] - q[0]) * k, tip.*[1] + (p[1] - q[1]) * k, tip.*[2] + (p[2] - q[2]) * k }, len);
    return true;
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
    const V = @Vector(4, f32);
    var r: Mat = undefined;
    inline for (0..4) |col| {
        var s: V = @splat(0);
        inline for (0..4) |k| s += @as(V, a[k * 4 ..][0..4].*) * @as(V, @splat(b[col * 4 + k]));
        r[col * 4 ..][0..4].* = s;
    }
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
    if (isIdent(b)) {
        if (isIdent(a)) return b;
        // 目に見えないほど小さくなった回転は、終わったことにする(掛け算を続けても 0 にはならない)
        if (@abs(a[1]) + @abs(a[2]) + @abs(a[4]) + @abs(a[6]) + @abs(a[8]) + @abs(a[9]) < 1e-5 and a[0] > 0 and a[5] > 0 and a[10] > 0) return b;
    }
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

test "角度に直さない回転・平行移動・円錐は、元の式と同じ" {
    var rng = std.Random.DefaultPrng.init(3);
    const r = rng.random();
    const V = struct {
        fn dir(q: std.Random) [3]f32 {
            return norm(.{ q.float(f32) - 0.5, q.float(f32) - 0.5, q.float(f32) - 0.5 });
        }
    };
    for (0..2000) |_| {
        const a = V.dir(r);
        const b = V.dir(r);
        const w = r.float(f32);
        if (dot(a, b) < -0.99) continue; // 真逆の近くは、どちらの式も軸が決まらない
        const old = ach.rot.rotFromTo(a, b);
        for (rotFromTo(a, b), old) |x, y| try std.testing.expectApproxEqAbs(y, x, 2e-4);
        const d = dir3(rotFromTo(a, b), a);
        for (d, b) |x, y| try std.testing.expectApproxEqAbs(y, x, 1e-5);
        for (rotPart(a, b, w), ach.rot.scaleRot(old, w)) |x, y| try std.testing.expectApproxEqAbs(y, x, 2e-3);
        var t = ident();
        t[12..15].* = b;
        const m = mul(old, blk: {
            var q = ident();
            q[12..15].* = a;
            break :blk q;
        });
        for (shifted(m, b), mul(m, t)) |x, y| try std.testing.expectEqual(y, x);
        const h = V.dir(r);
        const p = add3(h, a, 1.3);
        const q = add3(h, b, 0.8);
        for (cone(0.6, h, p, q, 0.8), ach.spring.cone(h, p, q, 0.6, 0.8)) |x, y| try std.testing.expectApproxEqAbs(y, x, 1e-5);
    }
    // 回っていないものどうしは、そのまま
    try std.testing.expect(isIdent(blendRot(ident(), ident(), 0.3)));
}

/// 試験用: 当たり判定と距離を並べ直す
fn TestBody(comptime n: usize) type {
    return struct {
        p: [packs(n)]Pack = undefined,
        g: [packs(n)]GapPack = undefined,
        fn of(self: *@This(), cols: *const [n]Collider, gaps: *const [n]Gap) Body {
            pack(cols, &self.p);
            packGaps(gaps, &self.g);
            return .{ .cols = cols, .gaps = gaps, .packs = &self.p, .gap_packs = &self.g };
        }
    };
}

test "まとめて調べても、1 個ずつ調べたのと 1 ビットも違わない" {
    var rng = std.Random.DefaultPrng.init(7);
    const r = rng.random();
    var moved: usize = 0;
    for (0..400) |_| {
        var cols: [34]Collider = undefined;
        var gaps: [34]Gap = undefined;
        for (&cols, &gaps) |*q, *g| {
            q.* = .{ .group = 0, .radius = 0.5, .a = undefined, .b = undefined };
            for (&q.a, &q.b) |*a, *b| {
                a.* = (r.float(f32) - 0.5) * 6;
                b.* = a.* + (r.float(f32) - 0.5) * 3;
            }
            for (g) |*x| x.* = if (r.float(f32) < 0.5) 0 else r.float(f32) * 1.2;
        }
        cols[5].b = cols[5].a; // 球
        const head = [3]f32{ (r.float(f32) - 0.5) * 6, (r.float(f32) - 0.5) * 6, (r.float(f32) - 0.5) * 6 };
        const tip0 = ach.spring.keepLen(head, .{ head[0] + r.float(f32) - 0.5, head[1] - 0.5, head[2] + r.float(f32) - 0.5 }, 0.6);
        var want = tip0;
        for (0..2) |_| for (cols, gaps) |col, gap| for (gap, COL_AT) |g, u| {
            _ = touch(head, &want, 0.6, col, g, u);
        };
        var tb = TestBody(34){};
        const got = pushOut(head, tip0, 0.6, tb.of(&cols, &gaps));
        try std.testing.expectEqualSlices(u8, std.mem.asBytes(&want), std.mem.asBytes(&got));
        if (!std.meta.eql(want, tip0)) moved += 1;
    }
    try std.testing.expect(moved > 100); // 押された骨が十分にある
}

test "布は脚に押されて外へ出る・休んだ姿勢の距離までは押さない" {
    const leg = [_]Collider{.{ .group = 0, .radius = 0.5, .a = .{ 0, 0, 0 }, .b = .{ 0, 0, -3 } }}; // 前(−Z)へ上げた脚
    // 脚の上から垂れる布(先端が脚の中): 脚の外まで持ち上がり、長さは変わらない
    const head = [3]f32{ 0.1, 0.6, -1 };
    var tb = TestBody(1){};
    const tip = pushOut(head, .{ 0.1, -0.2, -1 }, 0.8, tb.of(&leg, &.{.{ 0.5, 0.5 }}));
    try std.testing.expect(dist3(tip, nearOn(tip, leg[0].a, leg[0].b)) > 0.45);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), dist3(tip, head), 1e-4);
    const still = pushOut(head, .{ 0.1, -0.2, -1 }, 0.8, tb.of(&leg, &.{.{ 0.2, 0.2 }}));
    try std.testing.expectApproxEqAbs(@as(f32, -0.2), still[1], 1e-4);
}

test "行き先が急に大きく変わっても、揺れ物は行き戻りしない" {
    var p = Bone{ .bone = 0, .rest = .{ 0, -1, 0 }, .len = 1, .radius = 0.1, .mask = 0 };
    var t: f32 = 0;
    var last: f32 = 0;
    for (0..120) |i| {
        t += if (i % 3 == 0) 0.04 else 0.033;
        const a: f32 = if (i < 20) 0 else @min(1.2, @as(f32, @floatFromInt(i - 20)) * 0.15); // 速く振り上げて、ぴたりと止める
        const tip = p.step(.{ 0, 0, 0 }, .{ @sin(a), -@cos(a), 0 }, ident(), t, .{});
        try std.testing.expect(tip[0] > last - 1e-3);
        last = tip[0];
    }
    try std.testing.expectApproxEqAbs(@sin(@as(f32, 1.2)), last, 1e-3);
}

test "揺れ物は挟まれても震えない・止まれば行き先で止まる" {
    // 布が 2 本の脚に挟まれて、どこへ出ても当たる
    const cols = [_]Collider{ .{ .group = 0, .radius = 0.5, .a = .{ -0.3, -1, 0 }, .b = .{ -0.3, -1, 1 } }, .{ .group = 0, .radius = 0.5, .a = .{ 0.3, -1, 0 }, .b = .{ 0.3, -1, 1 } } };
    const gaps = [_]Gap{.{ 0.5, 0.5 }} ** 2;
    var tb = TestBody(2){};
    const body = tb.of(&cols, &gaps);
    var p = Bone{ .bone = 0, .rest = .{ 0, -1, 0 }, .len = 1, .radius = 0.1, .mask = 0xffff };
    var t: f32 = 0;
    var last: [3]f32 = undefined;
    var moved: f32 = 0;
    for (0..240) |i| {
        t += if (i % 3 == 0) 0.021 else 0.0145; // コマの間隔は揺れる
        const tip = p.step(.{ 0, 0, 0 }, .{ 0, -1, 0 }, ident(), t, body);
        if (i > 180) moved = @max(moved, dist3(tip, last));
        last = tip;
    }
    try std.testing.expect(moved < 1e-4);
}
