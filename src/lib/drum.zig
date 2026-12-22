// キャラクターを囲む筒(8 枚の曲がったパネル)の計算と、OS の値の読み取り。画面にも OS にも触れない。
// 角度 θ は体の軸のまわり。0 = 正面(カメラの側、−Z)、+ で画面の右(+X)へ。
const std = @import("std");

pub const N = 8;
pub const STEP: f32 = std.math.tau / @as(f32, N);

pub const Panel = enum(u3) { cpu, proc, mem, disk, net, build, shell, kernel };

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

pub const Op = enum { spin, press, flip };
pub const Shape = enum { relax, point, pinch, flat };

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
};

pub const TOUCH: f32 = 1.05;
const HOVER: f32 = 0.05;

fn dragTime(op: Op) f32 {
    return switch (op) {
        .spin => 0.42,
        .press => 0.34,
        .flip => 0.6,
    };
}

pub fn duration(op: Op) f32 {
    return TOUCH + dragTime(op) + 0.95;
}

/// 指先が触れる角度(始まり, 終わり)。side: 右手 −1・左手 +1。
/// 回すときは、いつも画面の右へ: 右手は外から中へ、左手は中から外へ払う(手を替えても同じ向きに回り、全部の面が順に来る)
fn path(op: Op, side: f32) [2]f32 {
    return switch (op) {
        .spin => if (side < 0) .{ -0.52, 0.12 } else .{ -0.06, 0.58 },
        .press => .{ side * 0.12, side * 0.12 },
        .flip => .{ side * 0.3, side * 0.02 },
    };
}

/// d: 始めてからの秒
pub fn hand(op: Op, side: f32, d: f32) Hand {
    const drag = dragTime(op);
    const p = path(op, side);
    const end = TOUCH + drag;
    const k = std.math.clamp((d - TOUCH) / drag, 0, 1);
    // 払う指は触れたときから動いている(だんだん速く)。めくる・押すは、ゆっくり始めてゆっくり終わる
    const e = if (op == .spin) k * (0.4 + 0.6 * k) else ease(k);
    const contact = d >= TOUCH and d < end;
    return .{
        .look = ease(d / 0.35) * (1 - ease((d - end - 0.35) / 0.6)),
        .shoulder = ease((d - 0.12) / 0.6) * (1 - ease((d - end - 0.1) / 0.8)),
        .reach = ease((d - 0.22) / 0.72) * (1 - ease((d - end - 0.05) / 0.85)),
        .th = p[0] + (p[1] - p[0]) * e,
        .off = if (contact) 0 else if (d < TOUCH) HOVER * (1 - ease((d - 0.7) / (TOUCH - 0.7))) else HOVER * ease((d - end) / 0.3),
        .contact = contact,
        .drag = if (d < TOUCH) 0 else e,
        .shape = if (d < 0.3 or d > end + 0.3) .relax else switch (op) {
            .spin => .flat,
            .press => .point,
            .flip => .pinch,
        },
    };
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
    var s = Spin{};
    const dt: f32 = 1.0 / 60.0;
    var d: f32 = 0;
    const th0 = hand(.spin, -1, TOUCH).th;
    while (d < duration(.spin) + 2) : (d += dt) {
        const h = hand(.spin, -1, d);
        const was = s.a;
        if (h.contact) s.hold(h.th - th0, dt) else s.step(dt);
        if (d < TOUCH - dt) try t_.expectEqual(@as(f32, 0), s.a); // 触れる前は動かない
        if (d > TOUCH + 0.05 and !s.still()) try t_.expect(s.a >= was - 1e-3);
    }
    try t_.expect(s.still() and s.front() != 0);
    try t_.expect(hand(.spin, 1, TOUCH + 0.4).th > hand(.spin, 1, TOUCH).th); // 左手も同じ向き
}

test "手: 触れている間だけ面の上にあり、離れるときも跳ばない" {
    for ([_]Op{ .spin, .press, .flip }) |op| {
        var prev = hand(op, 1, 0);
        var d: f32 = 0;
        var touched = false;
        while (d <= duration(op)) : (d += 1.0 / 120.0) {
            const h = hand(op, 1, d);
            if (h.contact) {
                touched = true;
                try t_.expectEqual(@as(f32, 0), h.off);
                try t_.expect(h.reach > 0.99);
            }
            try t_.expect(@abs(h.reach - prev.reach) < 0.03 and @abs(h.th - prev.th) < 0.03 and @abs(h.off - prev.off) < 0.01);
            try t_.expect(h.look >= h.shoulder - 1e-4 or d > TOUCH); // 目が先、肩が後
            prev = h;
        }
        try t_.expect(touched and prev.reach < 0.01);
    }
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
    var o: [4][2]u64 = undefined;
    try t_.expectEqual(@as(usize, 2), cores("cpu  9 9 9 9 9 9 9 9\ncpu0 1 2 3 4 5 6 7 8 0 0\ncpu1 1 1 1 1 1 1 1 1 0 0\nintr 5\n", &o));
    try t_.expectEqual([2]u64{ 9, 36 }, o[0]);
    try t_.expectEqual([2]u64{ 1024, 2048 }, disks("259 0 nvme0n1 1 0 2 0 1 0 4 0 0 0 0\n259 1 nvme0n1p1 1 0 9 0 1 0 9 0\n8 1 sda1 1 0 9 0 1 0 9 0\n254 0 zram0 1 0 9 0 1 0 9 0\n"));
    try t_.expectEqual([2]u64{ 7, 8 }, nets("Inter-| x\n    lo: 5 0 0 0 0 0 0 0 5 0\n  wlan0: 7 0 0 0 0 0 0 0 8 0\n"));
    try t_.expect(builder("clang-21") and !builder("zsh"));
}
