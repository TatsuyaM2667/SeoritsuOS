// 腕 1 本の解き方(character.zig の placeArms)。人の関節の動く範囲を守り、体に埋まらないひじの位置を選ぶ。画面にも OS にも触れない。
//  * 肩と手首を決めると、ひじは 2 点を結ぶ線のまわりの円の上にある。その円を探して、体に当たらず関節に無理のない所を選ぶ
//  * 上腕のひねりは、ひじの内側(曲がる側)が前腕の方を向くように決まる。手の向きの残りは、前腕のひねりと手首の曲げで受け持つ
//  * それでも埋まる分は、手首を体の外へ押し出す
const std = @import("std");
const r_ = @import("ame-character").rot;
const Mat = r_.Mat;
const dot = r_.dot;
const cross = r_.cross;
const norm = r_.norm;
const dir3 = r_.dir3;
const dir3T = r_.dir3T;
pub const V = [3]f32;

/// ひじの曲げ(まっすぐが 0)・手首の曲げ・前腕のひねりの限界(ラジアン)
pub const FLEX = [2]f32{ 0.14, 2.45 };
pub const BEND: f32 = 1.05;
pub const ROLL: f32 = 1.4;

pub fn add(a: V, b: V, k: f32) V {
    return .{ a[0] + b[0] * k, a[1] + b[1] * k, a[2] + b[2] * k };
}
pub fn sub(a: V, b: V) V {
    return add(a, b, -1);
}
fn len(a: V) f32 {
    return @sqrt(dot(a, a));
}
/// n に垂直な分だけ(長さ 1)
fn perp(a: V, n: V) V {
    return norm(add(a, n, -dot(a, n)));
}
fn mul3(a: Mat, b: Mat) Mat {
    var o = r_.ident();
    inline for (0..3) |c| {
        const v = dir3(a, .{ b[c * 4], b[c * 4 + 1], b[c * 4 + 2] });
        inline for (0..3) |r| o[c * 4 + r] = v[r];
    }
    return o;
}
fn trans(a: Mat) Mat {
    var o = r_.ident();
    inline for (0..3) |c| inline for (0..3) |r| {
        o[c * 4 + r] = a[r * 4 + c];
    };
    return o;
}

/// 向き a を a2 へ、(a に垂直な)b を b2 へ合わせる回転
pub fn align2(a: V, b: V, a2: V, b2: V) Mat {
    const F = struct {
        fn basis(x: V, y: V) Mat {
            const p = perp(y, x);
            const z = cross(x, p);
            return .{ x[0], x[1], x[2], 0, p[0], p[1], p[2], 0, z[0], z[1], z[2], 0, 0, 0, 0, 1 };
        }
    };
    return mul3(F.basis(a2, b2), trans(F.basis(a, b)));
}

/// 回転のうち、軸 a のまわりのひねりの角度
pub fn twistOf(m: Mat, a: V) f32 {
    const v = V{ m[6] - m[9], m[8] - m[2], m[1] - m[4] };
    return 2 * std.math.atan2(dot(v, a), 1 + m[0] + m[5] + m[10]);
}

/// 休んだ姿勢の腕: 上腕・前腕・手の向き(長さ 1)と長さ、ひじの内側(曲がる側)、手のひらの向き
pub const Rest = struct {
    l1: f32,
    l2: f32,
    v1: V,
    v2: V,
    v3: V,
    front: V,
    palm: V,
    /// 上腕の付け根寄りの点が、休んだ姿勢でもう胴に入っている深さ(わきの下。その分は埋まっていると数えない)
    pit: f32 = 0,

    pub fn init(s: V, e: V, w: V, t: V, palm: V) Rest {
        return .{ .l1 = len(sub(e, s)), .l2 = len(sub(w, e)), .v1 = norm(sub(e, s)), .v2 = norm(sub(w, e)), .v3 = norm(sub(t, w)), .front = .{ 0, 0, -1 }, .palm = palm }; // MMD の前は −Z
    }
    /// 肩から手首までの距離: ひじを flex だけ曲げたとき
    pub fn reach(a: Rest, flex: f32) f32 {
        return @sqrt(a.l1 * a.l1 + a.l2 * a.l2 + 2 * a.l1 * a.l2 * @cos(flex));
    }
    /// 手を hd の向き、手のひらを pd の側へ向けた回転
    pub fn hand(a: Rest, hd: V, pd: V) Mat {
        return align2(a.v3, a.palm, norm(hd), pd);
    }
};

/// 行き先: 手(手首から見て tip の点。休んだ向き)を goal へ、手の回転を hand に、ひじを pole の側へ
pub const Want = struct { goal: V, tip: V = .{ 0, 0, 0 }, hand: Mat, pole: V };

pub const Pose = struct {
    e: V,
    w: V,
    /// 上腕・前腕・手の向き(体の座標)
    gu: Mat,
    ge: Mat,
    gh: Mat,
    flex: f32,
    roll: f32,
    /// 手首の曲げと、限界で切る前の手首の曲げ・ひねり
    bend: f32,
    want_bend: f32,
    want_roll: f32,
};

/// 手首 w・ひじの円の上の角度 phi(0 = pole の側)のときの、腕の形
pub fn shape(a: Rest, s: V, w0: V, phi: f32, pole: V, hand: Mat) Pose {
    const d = sub(w0, s);
    const dl = @max(len(d), 1e-5);
    const n = V{ d[0] / dl, d[1] / dl, d[2] / dl };
    const L = std.math.clamp(dl, a.reach(FLEX[1]), a.reach(FLEX[0]));
    const w = add(s, n, L);
    const q = (a.l1 * a.l1 - a.l2 * a.l2 + L * L) / (2 * L);
    const h = @sqrt(@max(a.l1 * a.l1 - q * q, 0));
    const p0 = perp(pole, n);
    const u = add(.{ p0[0] * @cos(phi), p0[1] * @cos(phi), p0[2] * @cos(phi) }, cross(n, p0), @sin(phi));
    const e = add(add(s, n, q), u, h);
    const d1 = norm(sub(e, s));
    const d2 = norm(sub(w, e));
    // ひじの内側は、前腕の倒れる側(ひじの出ている向きの逆)
    const gu = align2(a.v1, a.front, d1, .{ -u[0], -u[1], -u[2] });
    const ge = mul3(gu, r_.rotFromTo(a.v2, dir3T(gu, d2)));
    const rel = mul3(trans(ge), hand);
    const roll = twistOf(rel, a.v2);
    const sw = mul3(r_.rotAxis(a.v2, -roll), rel);
    const bend = std.math.acos(std.math.clamp((sw[0] + sw[5] + sw[10] - 1) / 2, -1, 1));
    const roll1 = std.math.clamp(roll, -ROLL, ROLL);
    const sw1 = if (bend > BEND) r_.scaleRot(sw, BEND / bend) else sw;
    return .{ .e = e, .w = w, .gu = gu, .ge = ge, .gh = mul3(ge, mul3(r_.rotAxis(a.v2, roll1), sw1)), .flex = std.math.acos(std.math.clamp(dot(d1, d2), -1, 1)), .roll = roll1, .bend = @min(bend, BEND), .want_bend = bend, .want_roll = roll };
}

pub const Hit = struct { d: f32, n: V };

/// 腕の太さ(上腕・前腕・手)と、体の高さ
pub const Size = struct { r: V, H: f32 };

/// 上腕の付け根寄りの点(肩から)
pub const PIT: f32 = 0.45;

/// 腕の上の点: 上腕・ひじ・前腕・手首・手。t = 手首を動かすと、その点がどれだけ動くか
fn samples(p: Pose, s: V, a: Rest, hand_len: f32, sz: Size) [11]struct { p: V, r: f32, t: f32 } {
    const hd = dir3(p.gh, a.v3);
    return .{
        .{ .p = add(s, sub(p.e, s), PIT), .r = sz.r[0] * 0.8 - a.pit, .t = 0.35 },
        .{ .p = add(s, sub(p.e, s), 0.72), .r = sz.r[0] * 0.8, .t = 0.35 },
        .{ .p = p.e, .r = sz.r[1], .t = 0.5 },
        .{ .p = add(p.e, sub(p.w, p.e), 0.3), .r = sz.r[1], .t = 0.65 },
        .{ .p = add(p.e, sub(p.w, p.e), 0.55), .r = sz.r[1], .t = 0.8 },
        .{ .p = add(p.e, sub(p.w, p.e), 0.8), .r = sz.r[1] * 0.85, .t = 0.9 },
        .{ .p = p.w, .r = sz.r[2], .t = 1 },
        .{ .p = add(p.w, hd, hand_len * 0.35), .r = sz.r[2], .t = 1 },
        .{ .p = add(p.w, hd, hand_len * 0.7), .r = sz.r[2] * 0.7, .t = 1 },
        .{ .p = add(p.w, hd, hand_len), .r = sz.r[2] * 0.5, .t = 1 },
        .{ .p = add(add(p.w, hd, hand_len * 0.6), dir3(p.gh, a.palm), hand_len * 0.25), .r = sz.r[2] * 0.6, .t = 1 }, // 曲げた指
    };
}

/// 形の悪さ: 埋まる深さ・関節の無理・好みのひじの位置からの離れ・今の位置からの離れ
fn cost(p: Pose, phi: f32, was: f32, s: V, a: Rest, hand_len: f32, sz: Size, body: anytype) f32 {
    var c: f32 = 0;
    for (samples(p, s, a, hand_len, sz)) |q| if (body.hit(q.p, q.r)) |h| {
        const k = h.d / (sz.H * 0.012);
        c += k * k;
    };
    const over = @max(@abs(p.want_roll) - ROLL * 0.8, 0) + @max(p.want_bend - BEND * 0.8, 0);
    // 腕がまっすぐに近いと、円が小さくてひじはほとんど動かず、上腕だけがねじれる
    const line = sub(p.w, s);
    const h = len(cross(sub(p.e, s), line)) / @max(len(line), 1e-5);
    const k = sz.H * 0.03 / @max(h, sz.H * 0.002);
    return c + 6 * over * over + 0.5 * phi * phi * (1 + k * k) + 0.3 * (phi - was) * (phi - was);
}

/// 覚えておくもの: ひじの円の上の角度と、手首を体の外へ出している量
pub const State = struct { phi: f32 = 0, push: V = .{ 0, 0, 0 } };

/// 腕を解く。body.hit(点, 半径) は、体に埋まっていれば深さと外への向き。rate: ひじが動いてよい割合(0 … 1)
pub fn solve(a: Rest, s: V, want: Want, hand_len: f32, sz: Size, st: *State, rate: f32, body: anytype) Pose {
    const w0 = sub(want.goal, dir3(want.hand, want.tip));
    const w1 = add(w0, st.push, 1);
    // ひじの位置を粗く探し、両隣との放物線で細かく決める
    const N = 13;
    const STEP: f32 = 0.35;
    var cs: [N]f32 = undefined;
    var best: usize = 0;
    for (&cs, 0..) |*c, i| {
        const phi = (@as(f32, @floatFromInt(i)) - (N - 1) / 2) * STEP;
        c.* = cost(shape(a, s, w1, phi, want.pole, want.hand), phi, st.phi, s, a, hand_len, sz, body);
        if (c.* < cs[best]) best = i;
    }
    var at: f32 = @floatFromInt(best);
    if (best > 0 and best < N - 1) {
        const den = cs[best - 1] - 2 * cs[best] + cs[best + 1];
        if (den > 1e-6) at += std.math.clamp(0.5 * (cs[best - 1] - cs[best + 1]) / den, -0.5, 0.5);
    }
    st.phi += ((at - (N - 1) / 2) * STEP - st.phi) * std.math.clamp(rate, 0, 1);
    // 手首と手の向きの限界で切った分を直しながら、埋まる分だけ手首を外へ
    var push = V{ 0, 0, 0 };
    var p = shape(a, s, w0, st.phi, want.pole, want.hand);
    for (0..7) |_| {
        var worst = Hit{ .d = sz.H * 0.001, .n = .{ 0, 0, 0 } };
        var t: f32 = 1;
        for (samples(p, s, a, hand_len, sz)) |q| if (body.hit(q.p, q.r)) |h| if (h.d > worst.d) {
            worst = h;
            t = q.t;
        };
        push = add(push, worst.n, worst.d * 0.9 / t);
        const pl = len(push);
        const max = sz.H * 0.12;
        if (pl > max) push = .{ push[0] * max / pl, push[1] * max / pl, push[2] * max / pl };
        p = shape(a, s, add(sub(want.goal, dir3(p.gh, want.tip)), push, 1), st.phi, want.pole, want.hand);
    }
    st.push = add(st.push, sub(push, st.push), std.math.clamp(rate, 0, 1));
    return p;
}

/// 骨ごとの回転(親から見た回転)。手捩・腕捩の骨が無いモデルは、その分を腕と手首に足す
pub const Bones = struct { arm: Mat, arm_twist: ?Mat, elbow: Mat, hand_twist: ?Mat, wrist: Mat };

pub fn split(a: Rest, parent: Mat, p: Pose, arm_twist: bool, hand_twist: bool) Bones {
    const ra = mul3(trans(parent), p.gu);
    const swing = r_.rotFromTo(a.v1, dir3(ra, a.v1));
    const rel = mul3(trans(p.ge), p.gh);
    const part = p.roll * 0.8; // 残りは手首の付け根で
    return .{
        .arm = if (arm_twist) swing else ra,
        .arm_twist = if (arm_twist) mul3(trans(swing), ra) else null,
        .elbow = mul3(trans(p.gu), p.ge),
        .hand_twist = if (hand_twist) r_.rotAxis(a.v2, part) else null,
        .wrist = if (hand_twist) mul3(r_.rotAxis(a.v2, -part), rel) else rel,
    };
}

/// 体の表面: 軸(休んだ姿勢の骨の向き)に沿った位置と、まわりの角度ごとの、軸からの距離。間はなめらかにつなぐ
pub const Map = struct {
    pub const NB = 20;
    pub const NA = 24;
    o: V = .{ 0, 0, 0 },
    ax: V = .{ 0, 1, 0 },
    u: V = .{ 0, 0, -1 },
    w: V = .{ 1, 0, 0 },
    len: f32 = 0,
    r: [NB][NA]f32 = .{.{0} ** NA} ** NB,
    /// いちばん遠い表面(これより外の点は、角度を求めなくても当たらない)
    far: f32 = std.math.inf(f32),

    const At = struct { h: f32, ang: f32, rho: f32, n: V };
    fn at(s: *const Map, p: V) ?At {
        return s.within(p, std.math.inf(f32));
    }

    /// 軸から max までの所にあるときだけ
    fn within(s: *const Map, p: V, max: f32) ?At {
        const d = sub(p, s.o);
        const h = dot(d, s.ax) / s.len;
        if (h < 0 or h >= 1) return null;
        const x = dot(d, s.u);
        const y = dot(d, s.w);
        const rho = @max(@sqrt(x * x + y * y), 1e-6);
        if (rho >= max) return null;
        return .{ .h = h * NB, .ang = (std.math.atan2(y, x) / std.math.tau + 0.5) * NA, .rho = rho, .n = .{ (s.u[0] * x + s.w[0] * y) / rho, (s.u[1] * x + s.w[1] * y) / rho, (s.u[2] * x + s.w[2] * y) / rho } };
    }

    /// sel の付いた点の、枠ごとに近い方から pct % の所を表面とみなす
    pub fn build(gpa: std.mem.Allocator, pos: []const V, sel: []const bool, o: V, end: V, front: V, pct: usize) !Map {
        const d = sub(end, o);
        var s = Map{ .o = o, .ax = norm(d), .len = len(d) };
        if (s.len < 1e-5) return .{};
        s.u = perp(front, s.ax);
        s.w = cross(s.ax, s.u);
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const al = arena.allocator();
        var ls = [_][NA]std.ArrayListUnmanaged(f32){.{std.ArrayListUnmanaged(f32){}} ** NA} ** NB;
        for (pos, sel) |p, on| if (on) if (s.at(p)) |q| try ls[@intFromFloat(q.h)][@as(usize, @intFromFloat(q.ang)) % NA].append(al, q.rho);
        for (&ls, &s.r) |*row, *out| {
            for (row, out) |l, *v| {
                std.mem.sort(f32, l.items, {}, std.sort.asc(f32));
                v.* = if (l.items.len < 2) 0 else l.items[l.items.len * pct / 100];
            }
            const raw = out.*; // 点の無い枠は、両隣の近い枠から
            for (out, 0..) |*v, i| if (v.* == 0) {
                for (1..NA / 3) |k| {
                    const a = raw[(i + k) % NA];
                    const b = raw[(i + NA - k) % NA];
                    if (a > 0 or b > 0) {
                        v.* = if (a > 0 and b > 0) (a + b) / 2 else @max(a, b);
                        break;
                    }
                }
            };
        }
        s.far = 0;
        for (s.r) |row| for (row) |v| {
            s.far = @max(s.far, v);
        };
        s.far *= 1.0001; // surf の補間の丸めぶん
        return s;
    }

    /// その高さ・角度の表面までの距離(無ければ 0)
    fn surf(s: *const Map, q: At) f32 {
        const x = q.ang - 0.5 + NA;
        const y = std.math.clamp(q.h - 0.5, 0, NB - 1.001);
        const x0: usize = @intFromFloat(x);
        const y0: usize = @intFromFloat(y);
        const fx = x - @floor(x);
        const fy = y - @floor(y);
        var v: f32 = 0;
        for ([_]usize{ y0, y0 + 1 }, [_]f32{ 1 - fy, fy }) |r, wy| for ([_]usize{ x0 % NA, (x0 + 1) % NA }, [_]f32{ 1 - fx, fx }) |c, wx| {
            v += s.r[r][c] * wx * wy;
        };
        return v;
    }

    /// 休んだ姿勢の点 p(半径 r の球)が埋まっていれば、深さと外への向き。side: 腕の側(+X が左、0 = 決めない)。
    /// 体の芯に近い・反対側へ抜けている点は、反対側へ押さずに、前と腕の側へ出す
    pub fn hit(s: *const Map, p: V, r: f32, side: f32) ?Hit {
        if (s.len <= 0) return null;
        const q = s.within(p, s.far + r) orelse return null;
        const f = s.surf(q);
        if (f <= 0) return null;
        const d = f + r - q.rho;
        if (d <= 0) return null;
        var n = q.n;
        if (n[0] * side < 0) n = .{ 0, n[1], n[2] - 0.5 };
        const core = @max(0, 1 - 1.5 * q.rho / f);
        return .{ .d = d, .n = norm(add(add(n, s.u, 2 * core), .{ side, 0, 0 }, core)) };
    }

    /// 高さ h(0 … 1)・前から左(+X の側)へ ang の向きの、表面の点と外への向き
    pub fn point(s: *const Map, h: f32, ang: f32) [2]V {
        const side = perp(.{ 1, 0, 0 }, s.ax);
        const n = norm(add(.{ s.u[0] * @cos(ang), s.u[1] * @cos(ang), s.u[2] * @cos(ang) }, side, @sin(ang)));
        const c = add(s.o, s.ax, h * s.len);
        const q = s.at(add(c, n, 1)) orelse return .{ c, n };
        return .{ add(c, n, s.surf(q)), n };
    }
};

// ---------------------------------------------------------------------------

const t_ = std.testing;
/// 試験の腕: 左腕を斜め下へ下げた、MMD の休んだ姿勢
fn testRest() Rest {
    return Rest.init(.{ 1, 10, 0 }, .{ 2.4, 8.6, 0 }, .{ 3.8, 7.2, -0.1 }, .{ 4.5, 6.5, -0.1 }, norm(.{ -0.7, -0.7, 0 }));
}
const NoBody = struct {
    pub fn hit(_: @This(), _: V, _: f32) ?Hit {
        return null;
    }
};
/// 試験の体: 縦の円柱
const Pillar = struct {
    pub fn hit(_: @This(), p: V, r: f32) ?Hit {
        const rho = @max(@sqrt(p[0] * p[0] + p[2] * p[2]), 1e-5);
        const d = 0.9 + r - rho;
        return if (d > 0) .{ .d = d, .n = .{ p[0] / rho, 0, p[2] / rho } } else null;
    }
};
const SZ = Size{ .r = .{ 0.2, 0.18, 0.15 }, .H = 16 };

test "腕: 届く所なら指先が行き先に着き、骨の回転を順に掛けると同じ形になる" {
    const a = testRest();
    const s = V{ 1, 10, 0 };
    const parent = r_.rotAxis(norm(.{ 0.2, 1, 0.1 }), 0.4);
    const want = Want{ .goal = .{ 1.6, 9.2, -2.9 }, .tip = .{ 0.6, -0.6, 0 }, .hand = a.hand(.{ 0, 0.1, -1 }, .{ 0, -1, 0 }), .pole = .{ 0.5, -1, 0.2 } };
    var st = State{};
    const p = solve(a, s, want, 0.9, SZ, &st, 1, NoBody{});
    const tip = add(p.w, dir3(p.gh, want.tip), 1);
    try t_.expect(len(sub(tip, want.goal)) < 0.05);
    inline for (.{ true, false }) |tw| {
        const b = split(a, parent, p, tw, tw);
        var g = mul3(parent, b.arm);
        if (b.arm_twist) |m| g = mul3(g, m);
        try t_.expect(len(sub(add(s, dir3(g, a.v1), a.l1), p.e)) < 1e-3);
        g = mul3(g, b.elbow);
        try t_.expect(len(sub(add(p.e, dir3(g, a.v2), a.l2), p.w)) < 1e-3);
        if (b.hand_twist) |m| g = mul3(g, m);
        g = mul3(g, b.wrist);
        for (g, p.gh) |x, y| try t_.expectApproxEqAbs(y, x, 1e-3);
    }
}

test "腕: どこへ手をやっても、ひじ・手首・ひねりは人の範囲に収まる" {
    const a = testRest();
    var rng = std.Random.DefaultPrng.init(7);
    const R = rng.random();
    for (0..400) |_| {
        const v = struct {
            fn f(q: std.Random) V {
                return .{ q.float(f32) * 2 - 1, q.float(f32) * 2 - 1, q.float(f32) * 2 - 1 };
            }
        }.f;
        const g = v(R);
        var st = State{};
        const p = solve(a, .{ 1, 10, 0 }, .{ .goal = .{ 1 + g[0] * 4, 10 + g[1] * 4, g[2] * 4 }, .hand = a.hand(v(R), v(R)), .pole = v(R) }, 0.9, SZ, &st, 1, Pillar{});
        try t_.expect(p.flex > FLEX[0] - 0.01 and p.flex < FLEX[1] + 0.01);
        try t_.expect(@abs(p.roll) <= ROLL + 1e-3 and p.bend <= BEND + 1e-3);
        // 前腕は、ひじの内側の方へ曲がる
        const in = dir3T(p.gu, sub(p.w, p.e));
        try t_.expect(dot(in, perp(a.front, a.v1)) > 0);
        for (p.gh) |x| try t_.expect(std.math.isFinite(x));
    }
}

test "腕: 体を突っ切る行き先では、外へ押し出す" {
    const a = testRest();
    // 体の真ん中・体の反対側
    for ([_]V{ .{ 0.1, 8.6, -0.1 }, .{ -0.8, 8.4, -1.2 }, .{ 0.3, 8, -0.5 } }) |goal| {
        var st = State{};
        const want = Want{ .goal = goal, .hand = a.hand(.{ -0.6, 0, -0.8 }, .{ 0, -1, 0 }), .pole = .{ 0.6, -1, 0.2 } };
        for (0..20) |_| _ = solve(a, .{ 1.3, 10, 0 }, want, 0.9, SZ, &st, 0.3, Pillar{}); // 何コマかで落ち着く
        const p = solve(a, .{ 1.3, 10, 0 }, want, 0.9, SZ, &st, 0.3, Pillar{});
        for (samples(p, .{ 1.3, 10, 0 }, a, 0.9, SZ)) |q| if ((Pillar{}).hit(q.p, q.r)) |h| try t_.expect(h.d < 0.25);
    }
}

test "体の表面: 円柱の点から作ると、その半径になる" {
    const gpa = t_.allocator;
    var pos: [4000]V = undefined;
    for (&pos, 0..) |*p, i| {
        const f: f32 = @floatFromInt(i);
        p.* = .{ 2 * @cos(f * 0.7), f * 0.0025, 1 + 2 * @sin(f * 0.7) };
    }
    const m = try Map.build(gpa, &pos, &(.{true} ** 4000), .{ 0, 0, 1 }, .{ 0, 10, 1 }, .{ 0, 0, -1 }, 50);
    const h = m.hit(.{ 1.5, 5, 1 }, 0.1, 0).?;
    try t_.expectApproxEqAbs(@as(f32, 0.6), h.d, 0.02);
    try t_.expectApproxEqAbs(@as(f32, 1), h.n[0], 1e-3);
    try t_.expect(m.hit(.{ 2.2, 5, 1 }, 0.1, 0) == null and m.hit(.{ 0, 11, 1 }, 1, 0) == null);
    const q = m.point(0.5, std.math.pi / 2.0); // 左(+X)
    try t_.expectApproxEqAbs(@as(f32, 2), q[0][0], 0.02);
}
