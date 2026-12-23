// キャラクターを囲む筒(9 枚の曲がったパネル)の計算と、OS の値の読み取り。画面にも OS にも触れない。
// 角度 θ は体の軸のまわり。0 = 正面(カメラの側、−Z)、+ で画面の右(+X)へ。
const std = @import("std");

pub const N = 9;
pub const STEP: f32 = std.math.tau / @as(f32, N);

pub const Panel = enum(u4) { cpu, proc, mem, files, disk, net, build, shell, kernel };

/// 筒の回り: 指が触れている間は指と一緒に、離すと勢いで滑り、近いパネルが正面に来て止まる
pub const Spin = struct {
    a: f32 = 0,
    v: f32 = 0,
    held: bool = false,

    /// i 番のパネルの角度(−π … π)
    pub fn angle(self: Spin, i: usize) f32 {
        return wrap(@as(f32, @floatFromInt(i)) * STEP + self.a);
    }

    /// 正面のパネル
    pub fn front(self: Spin) usize {
        return @intCast(@mod(-@as(i32, @intFromFloat(@round(self.a / STEP))), N));
    }

    /// 指が触れている間: 筒の角度を指に合わせる
    pub fn hold(self: *Spin, a: f32, dt: f32) void {
        if (dt > 0) self.v = self.v * 0.5 + (a - self.a) / dt * 0.5;
        self.a = a;
        self.held = true;
    }

    /// 離している間。止まる角度は、いまの勢いで滑り切る所にいちばん近いパネルの正面
    pub fn step(self: *Spin, dt: f32) void {
        self.held = false;
        const rate: f32 = 4;
        const goal = @round((self.a + self.v / rate) / STEP) * STEP;
        // 臨界減衰のばね(行き過ぎない)
        const x = self.a - goal;
        const k = @exp(-rate * dt);
        const tmp = (self.v + rate * x) * dt;
        self.a = goal + (x + tmp) * k;
        self.v = (self.v - rate * tmp) * k;
        if (@abs(self.v) < 1e-3 and @abs(self.a - goal) < 1e-3) {
            self.a = wrap(goal);
            self.v = 0;
        }
    }

    pub fn still(self: Spin) bool {
        return !self.held and @abs(self.v) < 0.02;
    }
};

pub fn wrap(a: f32) f32 {
    return a - std.math.tau * @round(a / std.math.tau);
}

pub fn ease(x: f32) f32 {
    const t = std.math.clamp(x, 0, 1);
    return t * t * (3 - 2 * t);
}

/// 筒: 回す・押す・めくる・続けて触る。鍵盤: 打つ。糸: はじく・引く・和音。光の道: 拍を振る・抑える・両腕を広げる
/// spin は画面の右へ、back は左へ払って回す
pub const Op = enum { spin, back, press, flip, tap, type, pluck, pull, chord, beat, calm, open };
pub const Shape = enum { relax, point, pinch, flat, palm, keys };

/// 使うのはいつも右手(画面の左、−)。左手は頬杖をついている
const SIDE: f32 = -1;

// ---------------------------------------------------------------------------
// 出方: 足元の円環が光り、パネルが 1 枚ずつ、らせんで外へ広がりながら上がる。着くとひらき、全部そろうと筒が体の傾きに合わせて傾く。
// しまうときは、同じ道を逆に戻る(最後の 1 枚から)
// ---------------------------------------------------------------------------

const FIRST: f32 = 0.6;
const GAP: f32 = 0.24;
const CLIMB: f32 = 1.2;
const LAST: f32 = FIRST + GAP * (N - 1) + CLIMB;
/// 出終わるまでの秒
pub const RISE: f32 = LAST + 0.55;

/// 1 枚の途中。up: 円環の下 0 … 自分の場所 1、turn: あとどれだけ回るか、open: ひらき具合
pub const Climb = struct { up: f32, turn: f32, open: f32 };

/// k 番目に出るパネルの、出始めてから c 秒の様子
pub fn climb(k: usize, c: f32) Climb {
    const x = std.math.clamp((c - FIRST - GAP * @as(f32, @floatFromInt(k))) / CLIMB, 0, 1);
    const left = (1 - x) * (1 - x) * (1 - x);
    return .{ .up = 1 - left, .turn = -1.8 * std.math.pi * left, .open = ease((x - 0.7) / 0.3) };
}

/// 全部そろった後(筒が傾き、上下の輪と糸が出る)
pub fn settled(c: f32) f32 {
    return ease((c - LAST) / (RISE - LAST));
}

/// 足元の円環の光(パネルが通る間だけ強い)
pub fn portal(c: f32) f32 {
    return ease(c / FIRST) * (1 - ease((c - LAST + 0.6) / 0.8));
}

/// 打つ動きのうち、字を打っている割合(残りは、出た結果を読む間)
pub const TYPED: f32 = 0.75;
/// 鍵盤の高さ(筒の半径を 1、真ん中を原点に)
pub const KEYS_Y: f32 = -0.27;
/// 鍵盤の向き(右手の側へ少し寄せる。真ん中だと腕が体を横切る)
pub const KEYS_TH: f32 = SIDE * 0.3;

/// 糸に触る動きか(行き先が、糸の上の点からの動きになる)
pub fn onString(op: Op) bool {
    return op == .pull or op == .chord;
}

/// 糸の数の上限(タグ 1〜9)
pub const STRINGS = 9;

/// 糸の上の点(筒の半径を 1、筒の真ん中を原点に)。f: 手前(体の側)0 … 奥 1、u: 左右 −1 … 1。奥ほど少し高く広い扇形
pub fn string(f: f32, u: f32) [3]f32 {
    return .{ u * (0.42 + 0.14 * f), -0.37 + 0.12 * f, -(0.44 + 0.26 * f) };
}

/// 手の動き 1 つ分。目 → 頭 → 肩 → 手 の順に始まり、面は指が触れている間(contact)だけ動く
pub const Hand = struct {
    /// 腕を伸ばす強さ・肩を前へ出す強さ・その面を見る強さ(0 … 1)
    reach: f32 = 0,
    shoulder: f32 = 0,
    look: f32 = 0,
    /// 指先の角度(正面から。右手の側が −)と、面からの離れ(筒の内側へ。体の高さに対して)
    th: f32 = 0,
    off: f32 = 0,
    contact: bool = false,
    /// 触れてからの進み(0 … 1)
    drag: f32 = 0,
    shape: Shape = .relax,
    /// 糸と光の道の動き: 指先の行き先(筒の半径を 1、真ん中を原点に。糸の動きは糸の上の点から)と、手の向き・見る高さ
    goal: ?[3]f32 = null,
    dir: [3]f32 = .{ 0, 0, -1 },
    pitch: f32 = -0.32,
    /// ひざの上で人差し指を持ち上げる(はじく)強さ
    flick: f32 = 0,
};

const TOUCH: f32 = 1.05;
const HOVER: f32 = 0.05;

fn dragTime(op: Op) f32 {
    return switch (op) {
        .spin, .back => 0.42,
        .press => 0.34,
        .flip => 0.6,
        .tap => 1.3,
        .type => 3.6,
        .pluck => 0.14,
        .pull => 0.75,
        .chord => 0.5,
        .beat => 0.12,
        .calm => 1.0,
        .open => 1.8,
    };
}

/// 動きごとの速さ
fn speed(op: Op) f32 {
    return switch (op) {
        .spin, .back => 1.4,
        .press, .flip, .tap => 1.2,
        .pluck => 1.5,
        .beat => 1.4,
        .pull, .chord => 1.25,
        else => 1,
    };
}

/// 触れるまでの秒
pub fn touchAt(op: Op) f32 {
    return TOUCH / speed(op);
}

pub fn duration(op: Op) f32 {
    return (TOUCH + dragTime(op) + 0.95) / speed(op);
}

/// 筒を払って回す動きか
pub fn spins(op: Op) bool {
    return op == .spin or op == .back;
}

/// 指先が触れる角度(始まり, 終わり)
fn path(op: Op) [2]f32 {
    return switch (op) {
        .spin => .{ -0.52, 0.12 },
        .back => .{ 0.12, -0.52 },
        .press => .{ -0.12, -0.12 },
        .flip => .{ -0.3, -0.02 },
        else => .{ 0, 0 },
    };
}

/// 糸と光の道の動きの行き先。a: 近づく 0 … 1、k: 触れている間の進み、b: 離れていく 0 … 1
fn move(op: Op, a: f32, k: f32, b: f32) [3]f32 {
    return switch (op) {
        // 正面の画面の 3 か所を続けて触る(k = 0・0.5・1 で触れ、間は少し離れて次の所へ)
        .tap => tp: {
            const at = [3][2]f32{ .{ 0.06, 0.12 }, .{ 0.27, -0.02 }, .{ 0.14, -0.14 } };
            const i: usize = if (k < 0.5) 0 else 1;
            const m = ease(k * 2 - @as(f32, @floatFromInt(i)));
            const lift = 0.07 * @abs(@sin(k * std.math.tau)) + 0.12 * (1 - a) + 0.14 * b;
            break :tp .{ SIDE * (at[i][0] + (at[i + 1][0] - at[i][0]) * m), at[i][1] + (at[i + 1][1] - at[i][1]) * m, -0.99 + lift };
        },
        // 鍵盤の上を、片手で小さく上下しながら左右へ動く
        .type => ty: {
            const on = 1 - ease((k - TYPED) / 0.04);
            const beat = @abs(@sin(k * 38));
            break :ty .{ SIDE * 0.2 + 0.13 * @sin(k * 19) * on, KEYS_Y - 0.05 + 0.035 * beat * on + 0.1 * (1 - a) + 0.12 * b, -0.68 };
        },
        // つまんで手前へ引き、離す(下へ引くと、手がももに入る)
        .pull => .{ 0, 0.1 * (1 - a) + 0.04 * ease(k) + 0.06 * b, 0.16 * ease(k) - 0.04 * b },
        .chord => .{ 0, 0.12 * (1 - a) - 0.05 * ease(k * 4) + 0.18 * b, 0 },
        // 振り上げてから、だんだん速く振り下ろし、少し跳ね返る
        .beat => .{ SIDE * 0.42, 0.6 - 0.5 * a * a + 0.16 * b, -0.55 - 0.17 * a },
        // 手のひらを下へ、ゆっくり押さえる
        .calm => .{ SIDE * 0.42, 0.34 - 0.42 * ease(k) + 0.06 * b, -0.62 },
        .open => .{ SIDE * (0.4 + 0.52 * a), 0.12 + 0.24 * a, -0.62 + 0.26 * a },
        else => .{ 0, 0, 0 },
    };
}

/// d: 始めてからの秒
pub fn hand(op: Op, sec: f32) Hand {
    const d = sec * speed(op);
    const drag = dragTime(op);
    const p = path(op);
    const end = TOUCH + drag;
    const k = std.math.clamp((d - TOUCH) / drag, 0, 1);
    // 払う指は触れたときから動いている(だんだん速く)。めくる・押すは、ゆっくり始めてゆっくり終わる
    const e = if (spins(op)) k * (0.4 + 0.6 * k) else ease(k);
    const contact = d >= TOUCH and d < end;
    const away = ease((d - end) / 0.3);
    var o = Hand{
        .look = ease(d / 0.35) * (1 - ease((d - end - 0.35) / 0.6)),
        .shoulder = ease((d - 0.12) / 0.6) * (1 - ease((d - end - 0.1) / 0.8)),
        .reach = ease((d - 0.22) / 0.72) * (1 - ease((d - end - 0.05) / 0.85)),
        .th = p[0] + (p[1] - p[0]) * e,
        .off = if (contact) 0 else if (d < TOUCH) HOVER * (1 - ease((d - 0.7) / (TOUCH - 0.7))) else HOVER * away,
        .contact = contact,
        .drag = if (d < TOUCH) 0 else e,
        .shape = if (d < 0.3 or d > end + 0.3) .relax else switch (op) {
            .spin, .back => .flat,
            .press, .tap => .point,
            .type => .keys,
            .flip, .pull => .pinch,
            .pluck, .chord, .beat => .point,
            .calm, .open => .palm,
        },
    };
    if (spins(op) or op == .press or op == .flip) return o;
    if (op == .pluck) { // 腕は動かさず、ひざの上で指を持ち上げて、はじく
        o.reach = 0;
        o.shoulder = 0;
        o.shape = .relax;
        o.pitch = -0.4;
        o.flick = ease((d - 0.55) / 0.3) * (1 - ease((d - TOUCH) / 0.1));
        return o;
    }
    const from: f32 = if (op == .open) 0.3 else 0.7;
    const g = move(op, if (op == .beat) std.math.clamp((d - from) / (TOUCH - from), 0, 1) else ease((d - from) / (TOUCH - from)), k, away);
    o.goal = g;
    o.off = 0;
    o.drag = k;
    o.dir = switch (op) {
        .pull, .chord => .{ -SIDE * 0.15, -0.55, -0.85 },
        .beat => .{ 0, 0.7 * g[1] - 0.1, -1 },
        .open => .{ SIDE * 0.75, 0.15, -0.6 },
        .type => .{ -SIDE * 0.12, -0.3, -0.95 },
        else => .{ 0, 0.05, -1 },
    };
    o.pitch = switch (op) {
        .pull, .chord => -0.4,
        .beat => -0.05,
        .open => 0.08,
        .type => if (k > TYPED) -0.3 else -0.4, // 打ち終えたら、出た結果を読む
        else => -0.3,
    };
    return o;
}

/// 2 本の骨の腕: 肩 s から手首 w へ、肘を pole の側へ曲げたときの肘の位置。届かなければ w の方へまっすぐ
pub fn elbow(s: [3]f32, w: [3]f32, l1: f32, l2: f32, pole: [3]f32) [3]f32 {
    const V = @Vector(3, f32);
    const d: V = @as(V, w) - @as(V, s);
    const len = @max(@sqrt(@reduce(.Add, d * d)), 1e-5);
    const n = d / @as(V, @splat(len));
    const L = std.math.clamp(len, @abs(l1 - l2) + 1e-4, (l1 + l2) * 0.999);
    const a = (l1 * l1 - l2 * l2 + L * L) / (2 * L);
    const h = @sqrt(@max(l1 * l1 - a * a, 0));
    const q: V = pole;
    var u = q - n * @as(V, @splat(@reduce(.Add, q * n)));
    u /= @splat(@max(@sqrt(@reduce(.Add, u * u)), 1e-5));
    return @as(V, s) + n * @as(V, @splat(a)) + u * @as(V, @splat(h));
}

// ---- /proc の読み取り ----

/// /proc/<pid>/stat の utime + stime(名前に空白や括弧が入ることがあるので、最後の ')' の後から数える)
pub fn procTicks(stat: []const u8) ?u64 {
    const end = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return null;
    var it = std.mem.tokenizeScalar(u8, stat[end + 1 ..], ' ');
    for (0..11) |_| _ = it.next() orelse return null;
    const u = std.fmt.parseInt(u64, it.next() orelse return null, 10) catch return null;
    const s = std.fmt.parseInt(u64, it.next() orelse return null, 10) catch return null;
    return u + s;
}

/// /proc/<pid>/stat の、最後に動いたコアの番号(39 番目)
pub fn procCore(stat: []const u8) ?u16 {
    const end = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return null;
    var it = std.mem.tokenizeScalar(u8, stat[end + 1 ..], ' ');
    for (0..36) |_| _ = it.next() orelse return null;
    return std.fmt.parseInt(u16, std.mem.trim(u8, it.next() orelse return null, "\n"), 10) catch null;
}

/// /proc/stat のコアごとの (idle, total)
pub fn cores(stat: []const u8, out: [][2]u64) usize {
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, stat, '\n');
    while (lines.next()) |l| {
        if (n >= out.len) break;
        if (l.len < 4 or !std.mem.startsWith(u8, l, "cpu") or !std.ascii.isDigit(l[3])) continue;
        var it = std.mem.tokenizeScalar(u8, l, ' ');
        _ = it.next();
        var v = [2]u64{ 0, 0 };
        for (0..8) |i| {
            const x = std.fmt.parseInt(u64, it.next() orelse break, 10) catch break;
            v[1] += x;
            if (i == 3 or i == 4) v[0] += x; // idle + iowait
        }
        out[n] = v;
        n += 1;
    }
    return n;
}

/// /proc/diskstats の (読んだ, 書いた) バイト。区画と仮想の装置は数えない(同じ読み書きを二重に数えないように)
pub fn disks(s: []const u8) [2]u64 {
    var sum = [2]u64{ 0, 0 };
    var lines = std.mem.splitScalar(u8, s, '\n');
    while (lines.next()) |l| {
        var it = std.mem.tokenizeScalar(u8, l, ' ');
        _ = it.next();
        _ = it.next();
        const name = it.next() orelse continue;
        if (!wholeDisk(name)) continue;
        var f: [7]u64 = undefined;
        for (&f) |*x| x.* = std.fmt.parseInt(u64, it.next() orelse break, 10) catch 0 else {
            sum[0] += f[2] * 512;
            sum[1] += f[6] * 512;
        }
    }
    return sum;
}

fn wholeDisk(n: []const u8) bool {
    if (n.len == 0) return false;
    if (std.mem.startsWith(u8, n, "nvme") or std.mem.startsWith(u8, n, "mmcblk")) return std.mem.indexOfScalar(u8, n[4..], 'p') == null and std.mem.indexOf(u8, n, "boot") == null;
    for ([_][]const u8{ "sd", "vd", "xvd", "hd" }) |p| if (std.mem.startsWith(u8, n, p)) return !std.ascii.isDigit(n[n.len - 1]);
    return false;
}

/// /proc/net/dev の (受けた, 送った) バイト。自分自身と、中継の仮想の口は数えない
pub fn nets(s: []const u8) [2]u64 {
    var sum = [2]u64{ 0, 0 };
    var lines = std.mem.splitScalar(u8, s, '\n');
    next: while (lines.next()) |l| {
        const colon = std.mem.indexOfScalar(u8, l, ':') orelse continue;
        const name = std.mem.trim(u8, l[0..colon], " ");
        for ([_][]const u8{ "lo", "veth", "docker", "podman", "br-", "virbr", "tun", "tap", "wg" }) |p| if (std.mem.startsWith(u8, name, p)) continue :next;
        var it = std.mem.tokenizeScalar(u8, l[colon + 1 ..], ' ');
        for (0..9) |i| {
            const v = std.fmt.parseInt(u64, it.next() orelse break, 10) catch break;
            if (i == 0) sum[0] += v;
            if (i == 8) sum[1] += v;
        }
    }
    return sum;
}

/// ビルドの道具の名前か
pub fn builder(name: []const u8) bool {
    for ([_][]const u8{ "zig", "clang", "clang++", "cc1", "cc1plus", "gcc", "g++", "rustc", "cargo", "ld.lld", "lld", "ninja", "make", "gmake", "odin", "go", "samu", "javac", "kotlinc" }) |b| if (std.mem.eql(u8, name, b)) return true;
    return std.mem.startsWith(u8, name, "clang-");
}

const t_ = std.testing;

test "筒: 離すと、どれかのパネルが正面に来て止まる" {
    var s = Spin{ .a = 0.1, .v = -5 };
    for (0..600) |_| s.step(1.0 / 60.0);
    try t_.expect(s.still());
    try t_.expectApproxEqAbs(@as(f32, 0), s.angle(s.front()), 1e-3);
    try t_.expect(s.front() != 0); // 勢いで次へ回った
}

test "筒: 指で払うと、払った向きへ 1 枚以上回り、行き過ぎて戻らない" {
    for ([_]Op{ .spin, .back }, [_]f32{ 1, -1 }) |op, side| {
        var s = Spin{};
        const dt: f32 = 1.0 / 60.0;
        var d: f32 = 0;
        const th0 = hand(op, touchAt(op)).th;
        while (d < duration(op) + 2) : (d += dt) {
            const h = hand(op, d);
            const was = s.a;
            if (h.contact) s.hold(h.th - th0, dt) else s.step(dt);
            if (d < touchAt(op) - dt) try t_.expectEqual(@as(f32, 0), s.a); // 触れる前は動かない
            if (d > touchAt(op) + 0.05 and !s.still()) try t_.expect(side * (s.a - was) >= -1e-3);
        }
        try t_.expect(s.still() and s.front() != 0 and side * s.a > 0);
    }
}

test "手: 触れている間だけ面の上にあり、離れるときも跳ばない" {
    for ([_]Op{ .spin, .back, .press, .flip }) |op| {
        var prev = hand(op, 0);
        var d: f32 = 0;
        var touched = false;
        while (d <= duration(op)) : (d += 1.0 / 120.0) {
            const h = hand(op, d);
            if (h.contact) {
                touched = true;
                try t_.expectEqual(@as(f32, 0), h.off);
                try t_.expect(h.reach > 0.99);
            }
            try t_.expect(@abs(h.reach - prev.reach) < 0.03 and @abs(h.th - prev.th) < 0.03 and @abs(h.off - prev.off) < 0.01);
            try t_.expect(h.look >= h.shoulder - 1e-4 or d > touchAt(op)); // 目が先、肩が後
            prev = h;
        }
        try t_.expect(touched and prev.reach < 0.01);
    }
}

test "手: 糸と光の道の動きは、触れている間だけ効き、跳ばず、腕の届く所にある" {
    for ([_]Op{ .tap, .type, .pull, .chord, .beat, .calm, .open }) |op| {
        var prev = hand(op, 0);
        var d: f32 = 0;
        var touched = false;
        while (d <= duration(op)) : (d += 1.0 / 120.0) {
            const h = hand(op, d);
            touched = touched or h.contact;
            if (h.contact) try t_.expect(h.reach > 0.99);
            try t_.expect(@abs(h.reach - prev.reach) < 0.03 and h.look >= h.shoulder - 1e-4 or h.drag >= 1);
            var far: f32 = 0;
            for (0..3) |i| {
                const base = if (onString(op)) string(1, SIDE * 0.4) else [3]f32{ 0, 0, 0 };
                try t_.expect(@abs(h.goal.?[i] - prev.goal.?[i]) < 0.05);
                far += std.math.pow(f32, base[i] + h.goal.?[i] - @as(f32, if (i == 1) 0.25 else if (i == 0) SIDE * 0.2 else 0), 2);
            }
            try t_.expect(@sqrt(far) < 1.16); // 筒の半径は腕の長さの 0.86 倍
            prev = h;
        }
        try t_.expect(touched and prev.reach < 0.02);
    }
}

test "手: ひざの上ではじく間は、腕を伸ばさず指だけが動く" {
    var top: f32 = 0;
    var d: f32 = 0;
    while (d <= duration(.pluck)) : (d += 1.0 / 120.0) {
        const h = hand(.pluck, d);
        try t_.expect(h.reach == 0 and h.goal == null);
        top = @max(top, h.flick);
    }
    try t_.expect(top > 0.95 and hand(.pluck, duration(.pluck)).flick < 0.01);
}

test "出方: 1 枚ずつ順に着き、最後は全部が自分の場所でひらいている" {
    for (0..N) |k| {
        try t_.expectEqual(@as(f32, 0), climb(k, 0).up);
        try t_.expectEqual(Climb{ .up = 1, .turn = 0, .open = 1 }, climb(k, LAST + 1e-3));
        if (k > 0) try t_.expect(climb(k, 2).up <= climb(k - 1, 2).up);
    }
    var c: f32 = 0;
    while (c < RISE) : (c += 0.01) try t_.expect(climb(3, c + 0.01).up >= climb(3, c).up);
    try t_.expect(settled(LAST) == 0 and settled(RISE) == 1 and portal(RISE) < 0.01 and portal(2) > 0.95);
}

test "肘: 2 本の骨の長さを保つ" {
    const s = [3]f32{ 0, 0, 0 };
    const e = elbow(s, .{ 1, 0, -1 }, 1, 0.9, .{ 0, -1, 0 });
    try t_.expectApproxEqAbs(@as(f32, 1), @sqrt(e[0] * e[0] + e[1] * e[1] + e[2] * e[2]), 1e-4);
    try t_.expectApproxEqAbs(@as(f32, 0.9), std.math.hypot(std.math.hypot(1 - e[0], e[1]), -1 - e[2]), 1e-4);
    try t_.expect(e[1] < 0);
}

test "/proc の読み取り" {
    try t_.expectEqual(@as(?u64, 30), procTicks("12 (a) b) S 1 2 3 4 5 6 7 8 9 10 10 20 0 0"));
    try t_.expectEqual(@as(?u64, null), procTicks("12 (a"));
    try t_.expectEqual(@as(?u16, 7), procCore("12 (a) S 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32 33 34 35 36 37 38 7 40 41\n"));
    var o: [4][2]u64 = undefined;
    try t_.expectEqual(@as(usize, 2), cores("cpu  9 9 9 9 9 9 9 9\ncpu0 1 2 3 4 5 6 7 8 0 0\ncpu1 1 1 1 1 1 1 1 1 0 0\nintr 5\n", &o));
    try t_.expectEqual([2]u64{ 9, 36 }, o[0]);
    try t_.expectEqual([2]u64{ 1024, 2048 }, disks("259 0 nvme0n1 1 0 2 0 1 0 4 0 0 0 0\n259 1 nvme0n1p1 1 0 9 0 1 0 9 0\n8 1 sda1 1 0 9 0 1 0 9 0\n254 0 zram0 1 0 9 0 1 0 9 0\n"));
    try t_.expectEqual([2]u64{ 7, 8 }, nets("Inter-| x\n    lo: 5 0 0 0 0 0 0 0 5 0\n  wlan0: 7 0 0 0 0 0 0 0 8 0\n"));
    try t_.expect(builder("clang-21") and !builder("zsh"));
}
